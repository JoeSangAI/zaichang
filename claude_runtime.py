"""Claude Code as the assistant's model, through its ACP adapter, for a user who names it in connectors.json.

Never found, offered or picked by itself: the app ships with Codex, and a user's own Claude login is only
used when that user's own `model_routes` says so. `ClaudeAcpRuntime` offers the part of `CodexRuntime` the
assistant uses (threads, turns, their events, interrupt), so `CodexPool` runs it unchanged: one adapter
process per thread, ended with the thread. The assistant's tools reach the model as an MCP server
(`claude_tools_mcp.py`) that asks back over a private socket; Claude Code's own tools are limited per lane.
Sessions are not persisted, so meeting text leaves nothing behind in Claude Code's own records.
"""
from __future__ import annotations

import asyncio
import contextlib
import json
import os
import re
import secrets
import shutil
import subprocess
import sys
import tempfile
import time
import uuid
from collections import defaultdict, deque
from pathlib import Path
from typing import Awaitable, Callable

from codex_runtime import RuntimeErrorCode
from runtime_config import ASSISTANT_EFFORTS, data_root

HERE = Path(__file__).resolve().parent
ADAPTER_ENTRY = "node_modules/@agentclientprotocol/claude-agent-acp/dist/index.js"
# Anything that would move a turn off the user's own `claude` login: a key, a relay, or what a Claude Code above passed down.
UNSET = ("ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL", "CLAUDECODE",
         "MEMORY_ENGINE_TOKEN", "MEMORY_ENGINE_TOKEN_FILE")
READ_TOOLS = ["Read", "Glob", "Grep", "WebSearch", "WebFetch"]
WRITE_TOOLS = ["Write", "Edit", "MultiEdit", "NotebookEdit"]
SERVER = "zaichang"


def default_adapter() -> Path:
    """Where `npm install --prefix <data>/claude-agent @agentclientprotocol/claude-agent-acp` puts it."""
    return data_root() / "claude-agent" / ADAPTER_ENTRY


def claude_cli(home: Path | None = None) -> str | None:
    """The user's `claude` command: on the PATH or its usual homes, else the newest copy the Claude app keeps."""
    home = home or Path.home()
    found = shutil.which("claude") or next((str(p) for p in (home / ".local/bin/claude", home / ".claude/local/claude",
                                                               Path("/opt/homebrew/bin/claude"), Path("/usr/local/bin/claude"))
                                              if os.access(p, os.X_OK)), None)
    if found:
        return found
    kept = [p for p in (home / "Library/Application Support/Claude/claude-code").glob("*/*/claude.app/Contents/MacOS/claude")
            if os.access(p, os.X_OK)]
    version = lambda p: [int(n) for n in re.findall(r"\d+", p.parents[4].name)] or [0]
    return str(max(kept, key=version)) if kept else None


def node() -> str | None:
    return shutil.which("node") or next((p for p in ("/opt/homebrew/bin/node", "/usr/local/bin/node") if os.access(p, os.X_OK)), None)


def clean_environment(extra: dict | None = None) -> dict:
    env = {k: v for k, v in os.environ.items() if k not in UNSET and not k.startswith("CLAUDE_CODE_")}
    return {**env, **(extra or {})}


def tool_name(update: dict) -> str:
    for value in (update.get("_meta") or {}).values():
        if isinstance(value, dict) and value.get("toolName"):
            return str(value["toolName"])
    return ""


def mcp_content(result: dict | None) -> dict:
    """The assistant's tool answer (Codex dynamic-tool shape) as MCP content."""
    content = [{"type": "text", "text": str(i.get("text") or "")} for i in (result or {}).get("contentItems") or []
               if i.get("type") == "inputText"]
    return {"content": content or [{"type": "text", "text": ""}], "isError": not (result or {}).get("success", True)}


def inside(path, root) -> bool:
    try:
        return Path(os.path.realpath(path)).is_relative_to(os.path.realpath(root))
    except (TypeError, ValueError, OSError):
        return False


class ClaudeAcpRuntime:
    """One adapter process. `command` replaces node + adapter (tests use a stand-in agent)."""

    def __init__(self, *, on_request: Callable[[str, dict], Awaitable[dict]] | None = None, args=(),
                 model: str = "sonnet", adapter: str | None = None, command: list[str] | None = None,
                 cli: str | None = None, check_login: bool | None = None, read_only_servers: dict | None = None):
        self.on_request = on_request
        # The owner's own read-only MCP servers (connectors.json `read_only_mcp_servers`): offered to every
        # lane and allowed without asking, since nothing they do changes anything. Off unless configured.
        self.read_only_servers = {n: s for n, s in (read_only_servers or {}).items() if n != SERVER}
        self.model = model
        self.adapter = Path(adapter) if adapter else default_adapter()
        self.command = command
        self.cli = cli
        self.check_login = command is None if check_login is None else check_login
        self.process = None
        self._next_id = 0
        self._pending: dict[int, asyncio.Future] = {}
        self._write_lock = asyncio.Lock()
        self._events: dict[str, deque] = defaultdict(deque)
        self._event_failures: dict[str, str] = {}
        self._changed = asyncio.Condition()
        self._workers: set[asyncio.Task] = set()
        self._reader = self._stderr = None
        self.turns: dict[str, dict] = {}
        self.lanes: dict[str, str] = {}
        self.tools_of: dict[str, list] = {}
        self.tokens: dict[str, str] = {}
        self.tool_names: dict[str, str] = {}
        self.socket_dir = self.socket = self.server = None
        self.closed = True
        self.failure: str | None = None

    # ---- process ----
    def _argv(self) -> tuple[list[str], dict]:
        if self.command:
            return list(self.command), clean_environment()
        cli, runner = self.cli or claude_cli(), node()
        if not (cli and runner and self.adapter.is_file()):
            raise RuntimeErrorCode("claude_not_installed")
        return [runner, str(self.adapter)], clean_environment({"CLAUDE_CODE_EXECUTABLE": cli, "CLAUDE_AGENT_ACP_PROTOCOL": "v1"})

    async def start(self):
        if self.process is not None:
            raise RuntimeErrorCode("already_started")
        argv, env = self._argv()
        self.socket_dir = tempfile.mkdtemp(prefix="zc-")
        os.chmod(self.socket_dir, 0o700)
        self.socket = os.path.join(self.socket_dir, "tools.sock")
        self.server = await asyncio.start_unix_server(self._serve_tools, path=self.socket, limit=16 * 1024 * 1024)
        cwd = self.sessions_folder()
        try:
            self.process = await asyncio.create_subprocess_exec(
                *argv, cwd=cwd, env=env, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE, limit=32 * 1024 * 1024, start_new_session=True)
        except BlockingIOError as exc:
            await self._close_server()
            raise RuntimeErrorCode("machine_process_limit") from exc
        except OSError as exc:
            await self._close_server()
            raise RuntimeErrorCode("claude_not_installed") from exc
        self.closed = False
        self._reader = asyncio.create_task(self._read())
        self._stderr = asyncio.create_task(self._drain_stderr())
        try:
            return await self.request("initialize", {"protocolVersion": 1,
                "clientInfo": {"name": "zaichang", "title": "在场", "version": "1"},
                "clientCapabilities": {"fs": {"readTextFile": False, "writeTextFile": False}, "terminal": False}}, timeout=90)
        except BaseException:
            await self.close()
            raise

    @staticmethod
    def sessions_folder() -> str:
        folder = data_root() / "claude-sessions"
        folder.mkdir(parents=True, exist_ok=True)
        return os.path.realpath(folder)

    async def _drain_stderr(self):
        # May name files or people: drained, never kept.
        while await self.process.stderr.read(8192):
            pass

    async def _send(self, message):
        if self.closed:
            raise RuntimeErrorCode(self.failure or "runtime_closed")
        async with self._write_lock:
            self.process.stdin.write(json.dumps({"jsonrpc": "2.0", **message}, ensure_ascii=False).encode() + b"\n")
            try:
                await self.process.stdin.drain()
            except (BrokenPipeError, ConnectionResetError) as exc:
                raise RuntimeErrorCode("runtime_disconnected") from exc

    async def request(self, method: str, params: dict | None = None, *, timeout: float | None = 30):
        if method == "account/read":
            return await asyncio.to_thread(self._account)
        if method not in ("initialize", "session/new", "session/prompt"):
            raise RuntimeErrorCode("unsupported")
        self._next_id += 1
        ident = self._next_id
        future = self._pending[ident] = asyncio.get_running_loop().create_future()
        try:
            await self._send({"id": ident, "method": method, "params": params or {}})
            return await (asyncio.wait_for(future, timeout) if timeout else future)
        except asyncio.TimeoutError as exc:
            raise RuntimeErrorCode("rpc_outcome_unknown") from exc
        finally:
            self._pending.pop(ident, None)

    def _account(self) -> dict:
        """Read from disk by `claude` itself; nothing is sent anywhere and no turn is spent."""
        if not self.check_login:
            return {"account": {"type": "claude"}}
        try:
            said = subprocess.run([self.cli or claude_cli() or "claude", "auth", "status"], stdin=subprocess.DEVNULL,
                                  capture_output=True, text=True, timeout=20, env=clean_environment()).stdout
            logged_in = json.loads(said).get("loggedIn")
        except (OSError, subprocess.SubprocessError, ValueError, AttributeError):
            return {}  # No answer is no evidence of a missing login; the first turn will say.
        return {"account": {"type": "claude"}} if logged_in else {"account": None, "requiresOpenaiAuth": True}

    async def _read(self):
        try:
            while line := await self.process.stdout.readline():
                try:
                    message = json.loads(line)
                except ValueError:
                    continue
                if not isinstance(message, dict):
                    continue
                if "method" in message and "id" in message:
                    self._later(self._answer(message))
                elif "id" in message:
                    future = self._pending.get(message["id"])
                    if future is not None and not future.done():
                        if "error" in message:
                            future.set_exception(RuntimeErrorCode(self._failure_code((message["error"] or {}).get("message"))))
                        else:
                            future.set_result(message.get("result"))
                elif message.get("method") == "session/update":
                    self._update(message.get("params") or {})
        except asyncio.CancelledError:
            raise
        except Exception:
            self.failure = "protocol_error"
        finally:
            self.closed = True
            for future in list(self._pending.values()):
                if not future.done():
                    future.set_exception(RuntimeErrorCode(self.failure or "runtime_disconnected"))
            async with self._changed:
                self._changed.notify_all()

    @staticmethod
    def _failure_code(message) -> str:
        said = str(message or "").lower()
        if any(w in said for w in ("authentication", "unauthorized", "401", "not logged in", "login")):
            return "auth_required"
        if any(w in said for w in ("quota", "rate limit", "usage limit", "429", "too many requests")):
            return "usage_limit"
        return "agent_error"

    async def _answer(self, message):
        if message.get("method") == "session/request_permission":
            result = self.permission(message.get("params") or {})
            with contextlib.suppress(RuntimeErrorCode):
                await self._send({"id": message["id"], "result": result})
        else:
            # It was told this client reads no files and runs no terminal.
            with contextlib.suppress(RuntimeErrorCode):
                await self._send({"id": message["id"], "error": {"code": -32601, "message": "not offered"}})

    # ---- threads and turns ----
    async def start_thread(self, cwd: str, *, lane: str = "work", dynamic_tools: list[dict] | None = None,
                           developer_instructions: str | None = None, model: str | None = None,
                           effort: str | None = None, **_ignored):
        """The lane decides Claude Code's own tools independently of Codex's sandbox and approval options."""
        token = secrets.token_urlsafe(18)
        servers = []
        if dynamic_tools:
            self.tools_of[token] = [{"name": t["name"], "description": t["description"], "inputSchema": t["inputSchema"]}
                                    for t in dynamic_tools]
            servers = [{"name": SERVER, "command": sys.executable, "args": ["-I", str(HERE / "claude_tools_mcp.py")],
                        "env": [{"name": "ZAICHANG_TOOLS_SOCKET", "value": self.socket},
                                {"name": "ZAICHANG_TOOLS_TOKEN", "value": token}]}]
        servers += [{"name": name, "command": s["command"], "args": list(s.get("args") or []), "env": []}
                    for name, s in self.read_only_servers.items()]
        listening = lane == "listener"
        tools = READ_TOOLS if listening else READ_TOOLS + WRITE_TOOLS + ["Bash"]
        allowed = READ_TOOLS + ([f"mcp__{SERVER}"] if dynamic_tools else []) + [f"mcp__{n}" for n in self.read_only_servers]
        options = {"tools": tools, "allowedTools": allowed,
                   "settingSources": [], "extraArgs": {"strict-mcp-config": None}, "persistSession": False,
                   "allowDangerouslySkipPermissions": False, "model": model or self.model}
        if effort in ASSISTANT_EFFORTS["claude"]:
            options["effort"] = effort
        meta = {"claudeCode": {"options": options}}
        if developer_instructions:
            # The listener needs only its own role; work keeps Claude Code's guidance for its file and shell tools.
            meta["systemPrompt"] = developer_instructions if listening else {"append": developer_instructions}
        try:
            result = await self.request("session/new", {"cwd": self.sessions_folder(), "mcpServers": servers, "_meta": meta}, timeout=120)
        except BaseException:
            self.tools_of.pop(token, None)
            raise
        session = result["sessionId"]
        if dynamic_tools:
            self.tokens[token] = session
        self.lanes[session] = lane
        # Some ACP versions only acknowledge a session ID. Never echo a requested
        # setting as a confirmed one, or log free text from the agent.
        reported = {"thread": {"id": session}}
        configs = result.get("configOptions")
        if isinstance(configs, list):
            for entry in configs:
                if not isinstance(entry, dict):
                    continue
                value = entry.get("currentValue")
                if entry.get("category") == "model" and isinstance(value, str) and re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9._-]{0,127}", value):
                    reported["model"] = value
                if entry.get("category") == "thought_level" and value in ASSISTANT_EFFORTS["claude"]:
                    reported["reasoningEffort"] = value
        models = result.get("models")
        current = models.get("currentModelId") if isinstance(models, dict) else None
        if isinstance(current, str) and re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9._-]{0,127}", current):
            reported.setdefault("model", current)
        return reported

    async def start_turn(self, thread_id: str, text: str, *, execution_directory: str | None = None,
                         full_access: bool = False, **_ignored):
        if thread_id not in self.lanes:
            raise RuntimeErrorCode("thread_not_found")
        if thread_id in self.turns:
            raise RuntimeErrorCode("turn_start_requires_reconciliation")
        turn = str(uuid.uuid4())
        self.turns[thread_id] = {"id": turn, "text": "", "writable": execution_directory,
                                 "full_access": bool(full_access) and self.lanes[thread_id] != "listener",
                                 "sent": False, "cancelled": False,
                                 # Timing only: how long Claude Code's tool calls took, never what they were.
                                 "tool_started": {}, "tool_seconds": 0.0, "tool_calls": 0}
        self._emit(thread_id, "turn/started", turn={"id": turn, "status": "inProgress"})
        self._later(self._prompt(thread_id, turn, text))
        return {"turn": {"id": turn, "status": "inProgress"}}

    async def _prompt(self, thread, turn, text):
        status, error = "completed", None
        timing = None
        try:
            if self.turns[thread]["cancelled"]:
                status = "interrupted"
            else:
                self.turns[thread]["sent"] = True
                result = await self.request("session/prompt", {"sessionId": thread, "prompt": [{"type": "text", "text": text}]},
                                            timeout=None)
                if (result or {}).get("stopReason") == "cancelled":
                    status = "interrupted"
                said = (self.turns.get(thread) or {}).get("text", "")
                if said.strip():
                    self._emit(thread, "item/completed", turnId=turn, item={"type": "agentMessage", "id": str(uuid.uuid4()), "text": said})
        except RuntimeErrorCode as exc:
            if exc.code in ("runtime_disconnected", "protocol_error"):
                return  # `event` already reports the closed process to whoever waits.
            error = exc.code
        finally:
            if (self.turns.get(thread) or {}).get("id") == turn:
                ended = self.turns.pop(thread, None)
                timing = {"tool_calls": ended["tool_calls"], "tool_seconds": round(ended["tool_seconds"], 2)}
        self._emit(thread, "turn/completed", turn={"id": turn, "status": "failed" if error else status, "error": error},
                   **({"timing": timing} if timing else {}))

    async def interrupt(self, thread_id: str, turn_id: str):
        turn = self.turns.get(thread_id)
        if turn and turn["id"] == turn_id and not turn["sent"]:
            turn["cancelled"] = True
        elif turn and turn["id"] == turn_id:
            await self._send({"method": "session/cancel", "params": {"sessionId": thread_id}})
        return {}

    async def steer(self, *_args):
        raise RuntimeErrorCode("unsupported")  # ACP has no words for a running turn.

    async def event(self, thread_id: str, *, timeout: float = 120):
        async def take():
            async with self._changed:
                while not self._events[thread_id]:
                    if thread_id in self._event_failures:
                        raise RuntimeErrorCode(self._event_failures[thread_id])
                    if self.closed:
                        raise RuntimeErrorCode(self.failure or "runtime_disconnected")
                    await self._changed.wait()
                return self._events[thread_id].popleft()
        return await asyncio.wait_for(take(), timeout)

    # ---- what the agent says ----
    def _update(self, params):
        thread, update = params.get("sessionId"), params.get("update") or {}
        turn = self.turns.get(thread)
        if not turn:
            return
        kind = update.get("sessionUpdate")
        if kind == "agent_message_chunk" and (update.get("content") or {}).get("type") == "text":
            delta = update["content"].get("text") or ""
            turn["text"] += delta
            self._emit(thread, "item/agentMessage/delta", turnId=turn["id"], delta=delta)
        elif kind == "agent_thought_chunk":
            self._emit(thread, "item/reasoning/delta", turnId=turn["id"])  # progress, never its content
        elif kind == "tool_call_update" and update.get("status") in ("completed", "failed"):
            began = turn["tool_started"].pop(update.get("toolCallId"), None)
            if began is not None:
                turn["tool_seconds"] += time.monotonic() - began
                turn["tool_calls"] += 1
        elif kind == "tool_call":
            name = tool_name(update)
            if update.get("toolCallId"):
                self.tool_names[update["toolCallId"]] = name
                turn["tool_started"].setdefault(update["toolCallId"], time.monotonic())
            if name.startswith(f"mcp__{SERVER}__"):
                return  # the assistant's own tools report themselves (`_call`)
            item = {"Bash": "commandExecution", "WebSearch": "webSearch", "WebFetch": "webSearch"}.get(
                name, "fileChange" if name in WRITE_TOOLS else "mcpToolCall")
            self._emit(thread, "item/started", turnId=turn["id"], item={"type": item, "id": update.get("toolCallId")})
        elif kind == "usage_update" and update.get("used"):
            self._emit(thread, "thread/tokenUsage/updated", turnId=turn["id"],
                       tokenUsage={"last": {"inputTokens": update["used"]}, "total": {"totalTokens": update["used"]}})

    def permission(self, params) -> dict:
        """No one is asked mid-meeting, as with Codex's approval policy `never`: allowed or refused here."""
        call = params.get("toolCall") or {}
        name = tool_name(call) or self.tool_names.get(call.get("toolCallId"), "")
        turn = self.turns.get(params.get("sessionId")) or {}
        raw = call.get("rawInput") or {}
        if name.startswith(f"mcp__{SERVER}__") or name in READ_TOOLS or any(
                name.startswith(f"mcp__{n}__") for n in self.read_only_servers):
            allow = True
        elif name in WRITE_TOOLS:
            target = raw.get("file_path") or raw.get("notebook_path")
            allow = bool(turn.get("full_access")) or bool(turn.get("writable") and target and inside(target, turn["writable"]))
        elif name == "Bash":
            allow = bool(turn.get("full_access"))  # the user's own request, as Codex's full access
        else:
            allow = False
        options = params.get("options") or []
        if allow:
            pick = next((o for o in options if o.get("kind") == "allow_once"), None) or \
                   next((o for o in options if str(o.get("kind", "")).startswith("allow")), None)
        else:
            pick = next((o for o in options if str(o.get("kind", "")).startswith("reject")), None)
        return {"outcome": {"outcome": "selected", "optionId": pick["optionId"]}} if pick else {"outcome": {"outcome": "cancelled"}}

    def _emit(self, thread, method, **params):
        turn = self.turns.get(thread)
        if method == "item/started" and turn and turn["text"].strip():
            # Words before a step are an aside, as Codex marks them: only the words after the last step answer.
            aside, turn["text"] = turn["text"], ""
            self._events[thread].append({"method": "item/completed", "params": {"threadId": thread, "turnId": turn["id"],
                "item": {"type": "agentMessage", "id": str(uuid.uuid4()), "text": aside, "phase": "commentary"}}})
        self._events[thread].append({"method": method, "params": {"threadId": thread, **params}})
        self._later(self._wake())

    async def _wake(self):
        async with self._changed:
            self._changed.notify_all()

    def _later(self, coro):
        task = asyncio.get_running_loop().create_task(coro)
        self._workers.add(task)
        task.add_done_callback(self._workers.discard)
        return task

    # ---- the assistant's tools ----
    async def _call(self, thread, name, args):
        turn = (self.turns.get(thread) or {}).get("id")
        item = str(uuid.uuid4())
        self._emit(thread, "item/started", turnId=turn, item={"type": "dynamicToolCall", "id": item, "tool": name})
        try:
            if self.on_request is None:
                raise RuntimeErrorCode("approval_ui_unavailable")
            result = await self.on_request("item/tool/call", {"threadId": thread, "turnId": turn, "callId": item,
                                                              "tool": name, "arguments": args})
        except Exception:
            result = {"success": False, "contentItems": [{"type": "inputText", "text": "tool_unavailable"}]}
        self._emit(thread, "item/completed", turnId=turn, item={"type": "dynamicToolCall", "id": item, "tool": name})
        return mcp_content(result)

    async def _serve_tools(self, reader, writer):
        """One question a connection from `claude_tools_mcp.py`; only a session's own token gets an answer."""
        try:
            asked = json.loads(await reader.readline())
            token = str(asked.get("token") or "")
            thread = self.tokens.get(token)
            if asked.get("op") == "list" and token in self.tools_of:
                answer = {"tools": self.tools_of[token]}
            elif not thread:
                answer = {"error": "no_tools"}
            else:
                answer = await self._call(thread, str(asked.get("tool") or ""), asked.get("arguments") or {})
            writer.write(json.dumps(answer, ensure_ascii=False).encode() + b"\n")
            await writer.drain()
        except (OSError, ValueError, asyncio.IncompleteReadError):
            pass
        finally:
            writer.close()

    # ---- end ----
    async def _close_server(self):
        if self.server:
            self.server.close()
            with contextlib.suppress(Exception):
                await self.server.wait_closed()
            self.server = None
        if self.socket_dir:
            shutil.rmtree(self.socket_dir, ignore_errors=True)
            self.socket_dir = None

    async def close(self):
        self.closed = True
        if self.process is not None and self.process.returncode is None:
            # Its own session: the agent, `claude` and the tool servers go together.
            for sig, wait in ((15, 3), (9, 3)):
                with contextlib.suppress(ProcessLookupError, PermissionError, OSError):
                    os.killpg(self.process.pid, sig)
                try:
                    await asyncio.wait_for(self.process.wait(), wait)
                    break
                except asyncio.TimeoutError:
                    continue
        await self._close_server()
        tasks = [t for t in [self._reader, self._stderr, *self._workers] if t is not None and t is not asyncio.current_task()]
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
        async with self._changed:
            self._changed.notify_all()
