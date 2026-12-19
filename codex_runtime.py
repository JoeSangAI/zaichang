"""Local Codex app-server transport. Codex owns reasoning and native tools; the app owns durable chat history.

No credential files are read, no provider fallback is selected, and reconnecting
never replays turns. Callers route approval requests to the appropriate task.
"""
from __future__ import annotations

import asyncio
import contextlib
import json
import logging
import os
import resource
import signal
import subprocess
import time
from collections import defaultdict, deque
from typing import Any, Awaitable, Callable

# A task with no tools needs none of the user's MCP servers, plugins or hooks.
NO_TOOLS_ARGS = ("-c", "mcp_servers={}", "-c", "features.plugins=false", "-c", "features.apps=false",
                 "-c", "features.skills=false", "-c", "notify=[]", "-c", "project_doc_max_bytes=0",
                 "-c", "features.shell_snapshot=false", "-c", 'web_search="disabled"',
                 "-c", "include_apps_instructions=false", "-c", "include_environment_context=false",
                 "-c", "include_permissions_instructions=false")
# Listening, 4 requests, 2 background jobs and one warm spare.
MAX_PROCESSES = 8


class RuntimeErrorCode(Exception):
    def __init__(self, code: str):
        super().__init__(code)
        self.code = code


def process_headroom() -> int:
    """Free process slots for this user; 0 when the machine cannot even fork."""
    limit = resource.getrlimit(resource.RLIMIT_NPROC)[0]
    try:
        if limit == resource.RLIM_INFINITY:
            limit = int(subprocess.run(["sysctl", "-n", "kern.maxprocperuid"], capture_output=True, timeout=5).stdout)
        listing = subprocess.run(["ps", "-U", str(os.getuid()), "-o", "pid="], capture_output=True, timeout=5).stdout
    except (OSError, ValueError, subprocess.SubprocessError):
        return 0
    return max(0, limit - len(listing.splitlines()))


class CodexRuntime:
    def __init__(self, executable: str = "codex", *,
                 on_request: Callable[[str, dict], Awaitable[dict]] | None = None,
                 experimental_api: bool = True, args: tuple[str, ...] = ()):
        self.executable = executable
        self.on_request = on_request
        self.experimental_api = experimental_api
        self.args = tuple(args)
        self.process = None
        self._next_id = 0
        self._pending: dict[int, asyncio.Future] = {}
        self._events: dict[str, deque] = defaultdict(deque)
        self._event_failures: dict[str, str] = {}
        self._changed = asyncio.Condition()
        self._write_lock = asyncio.Lock()
        self._workers: set[asyncio.Task] = set()
        self._reader = None
        self._stderr = None
        self.closed = True
        self.failure: str | None = None
        self.uncertain_starts: set[str] = set()

    async def start(self):
        if self.process is not None:
            raise RuntimeErrorCode("already_started")
        try:
            # Its own session, so close() can take every MCP server down with it.
            self.process = await asyncio.create_subprocess_exec(
                self.executable, "app-server", "--listen", "stdio://", *self.args,
                env={k: v for k, v in os.environ.items() if k not in ("MEMORY_ENGINE_TOKEN", "MEMORY_ENGINE_TOKEN_FILE")},
                stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE, limit=8 * 1024 * 1024, start_new_session=True)
        except BlockingIOError as exc:
            raise RuntimeErrorCode("machine_process_limit") from exc
        except FileNotFoundError as exc:
            raise RuntimeErrorCode("codex_not_installed") from exc
        self.closed = False
        self._reader = asyncio.create_task(self._read())
        self._stderr = asyncio.create_task(self._drain_stderr())
        try:
            params = {"clientInfo": {"name": "zaichang", "title": "在场", "version": "0.1.0"}}
            if self.experimental_api:
                params["capabilities"] = {"experimentalApi": True}
            result = await self.request("initialize", params)
            await self._send({"method": "initialized", "params": {}})
            return result
        except BaseException:
            await self.close()
            raise

    async def _drain_stderr(self):
        # Diagnostic output may contain paths/context; drain without persisting.
        while await self.process.stderr.read(8192):
            pass

    async def _send(self, message):
        if self.closed:
            raise RuntimeErrorCode(self.failure or "runtime_closed")
        async with self._write_lock:
            self.process.stdin.write(json.dumps(message, ensure_ascii=False).encode() + b"\n")
            try:
                await self.process.stdin.drain()
            except (BrokenPipeError, ConnectionResetError) as exc:
                raise RuntimeErrorCode("runtime_disconnected") from exc

    async def request(self, method: str, params: dict | None = None, *, timeout: float = 30):
        self._next_id += 1
        request_id = self._next_id
        future = asyncio.get_running_loop().create_future()
        self._pending[request_id] = future
        try:
            await self._send({"id": request_id, "method": method, "params": params or {}})
            return await asyncio.wait_for(future, timeout)
        except (asyncio.TimeoutError, asyncio.CancelledError) as exc:
            # A lost response is not evidence that the server did nothing.
            # Keep the thread blocked against another start in this connection;
            # callers must report interruption, never replay the prompt.
            if method == "turn/start" and params and params.get("threadId"):
                self.uncertain_starts.add(params["threadId"])
            if isinstance(exc, asyncio.CancelledError):
                raise
            raise RuntimeErrorCode("rpc_outcome_unknown") from exc
        finally:
            self._pending.pop(request_id, None)

    async def _answer(self, message):
        try:
            if self.on_request is None:
                raise RuntimeErrorCode("approval_ui_unavailable")
            params = dict(message.get("params", {}))
            params["_serverRequestId"] = message["id"]
            result = await self.on_request(message["method"], params)
            await self._send({"id": message["id"], "result": result})
        except asyncio.CancelledError:
            raise
        except Exception as exc:
            # Never silently grant permissions when no approval UI is attached.
            with contextlib.suppress(Exception):
                await self._send({"id": message["id"], "error": {
                    "code": -32000, "message": exc.code if isinstance(exc, RuntimeErrorCode) else "approval_ui_unavailable"}})

    async def _read(self):
        try:
            while line := await self.process.stdout.readline():
                message = json.loads(line)
                if not isinstance(message, dict):
                    raise ValueError("invalid_message")
                if "method" in message and "id" in message:
                    task = asyncio.create_task(self._answer(message))
                    self._workers.add(task)
                    task.add_done_callback(self._workers.discard)
                elif "id" in message:
                    future = self._pending.get(message["id"])
                    if future is not None and not future.done():
                        if "error" in message:
                            error = message["error"]
                            detail = str(error.get("message", "")).lower()
                            missing_thread = "thread" in detail and ("not found" in detail or "no such thread" in detail)
                            future.set_exception(RuntimeErrorCode("thread_not_found" if missing_thread else
                                "rpc_error_" + str(error.get("code", "unknown"))))
                        else:
                            future.set_result(message.get("result"))
                else:
                    params = message.get("params", {})
                    thread = params.get("threadId") or (params.get("thread") or {}).get("id") or ""
                    if not thread:
                        # Global notifications have no consumer; retaining them
                        # would eventually take down every task in this runtime.
                        continue
                    async with self._changed:
                        if thread in self._event_failures:
                            continue
                        queue = self._events[thread]
                        # A slow consumer must not cause unlimited memory growth.
                        # Drop deltas first; item/completed carries the full text.
                        if len(queue) >= 2048:
                            delta = next((i for i, v in enumerate(queue)
                                          if v.get("method", "").endswith("/delta")), None)
                            if delta is None:
                                self._event_failures[thread] = "event_consumer_overflow"
                                queue.clear()
                                self._changed.notify_all()
                                continue
                            del queue[delta]
                        queue.append(message)
                        self._changed.notify_all()
        except asyncio.CancelledError:
            raise
        except Exception as exc:
            self.failure = exc.code if isinstance(exc, RuntimeErrorCode) else "protocol_error"
        finally:
            self.closed = True
            for future in list(self._pending.values()):
                if not future.done():
                    future.set_exception(RuntimeErrorCode(self.failure or "runtime_disconnected"))
            async with self._changed:
                self._changed.notify_all()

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

    async def start_thread(self, cwd: str, *, ephemeral: bool = True,
                           sandbox: str = "read-only", approval_policy: str = "on-request",
                           dynamic_tools: list[dict] | None = None,
                           developer_instructions: str | None = None,
                           base_instructions: str | None = None,
                           model: str | None = None, effort: str | None = None):
        # Explicit per-purpose defaults apply only to new threads; existing turns retain their settings.
        params = {"cwd": cwd, "approvalPolicy": approval_policy,
                  "sandbox": sandbox, "ephemeral": True,
                  "config": {"features.multi_agent": False, "features.multi_agent_v2": False}}
        if model is not None:
            params['model'] = model
        if effort is not None:
            params['config']['model_reasoning_effort'] = effort
        # Inheriting a model or effort must not opt work into a different billing tier.
        params['config']['service_tier'] = 'default'
        if dynamic_tools:
            if not self.experimental_api:
                raise RuntimeErrorCode("dynamic_tools_require_experimental_api")
            params["dynamicTools"] = dynamic_tools
        if developer_instructions:
            params["developerInstructions"] = developer_instructions
        if base_instructions:
            params["baseInstructions"] = base_instructions
        result = await self.request("thread/start", params)
        return result

    async def start_turn(self, thread_id: str, text: str, *, output_schema: dict | None = None,
                         execution_directory: str | None = None, full_access: bool = False):
        if thread_id in self.uncertain_starts:
            raise RuntimeErrorCode("turn_start_requires_reconciliation")
        params = {"threadId": thread_id, "input": [{"type": "text", "text": text}],
                  "approvalPolicy": "never", "sandboxPolicy": {"type": "readOnly", "networkAccess": output_schema is None}}
        if execution_directory and output_schema is None:
            # Nobody can approve mid-meeting, so execution never asks. Work the
            # user handed over runs with full access; work the listener started
            # from meeting speech may only write its own output directory.
            sandbox = {"type": "dangerFullAccess"} if full_access else {
                "type": "workspaceWrite", "writableRoots": [execution_directory], "networkAccess": True}
            params.update(cwd=execution_directory, approvalPolicy="never", sandboxPolicy=sandbox)
        if output_schema:
            params["outputSchema"] = output_schema
        return await self.request("turn/start", params)

    async def steer(self, thread_id: str, turn_id: str, text: str):
        return await self.request("turn/steer", {"threadId": thread_id, "expectedTurnId": turn_id,
            "input": [{"type": "text", "text": text}]})

    async def interrupt(self, thread_id: str, turn_id: str):
        return await self.request("turn/interrupt", {"threadId": thread_id, "turnId": turn_id})

    async def close(self):
        if self.process is None:
            return
        if self.process.returncode is None:
            self.process.stdin.close()
            try:
                await asyncio.wait_for(self.process.wait(), 5)
            except asyncio.TimeoutError:
                self.process.terminate()
                try:
                    await asyncio.wait_for(self.process.wait(), 3)
                except asyncio.TimeoutError:
                    self.process.kill()
                    await self.process.wait()
        await self._end_session()
        for task in [self._reader, self._stderr, *self._workers]:
            if task is not None:
                task.cancel()
        await asyncio.gather(*(t for t in [self._reader, self._stderr, *self._workers]
                               if t is not None), return_exceptions=True)
        self.closed = True

    async def _end_session(self):
        """Nothing this process started may outlive it."""
        for sig in (signal.SIGTERM, signal.SIGKILL):
            for check in range(10):
                try:
                    os.killpg(self.process.pid, 0 if check else sig)
                except (ProcessLookupError, PermissionError):
                    return
                await asyncio.sleep(.1)

    async def __aenter__(self):
        await self.start()
        return self

    async def __aexit__(self, *_):
        await self.close()


class CodexPool:
    """One Codex process per task: a loaded thread cannot be released, a process can.

    Codex keeps every thread's MCP servers until its process exits, and
    thread/unsubscribe, delete and archive do not free them. So the process is
    the unit of ownership: releasing a thread ends its process and everything
    it started, and at most MAX_PROCESSES can exist. Offers CodexRuntime's
    surface, routed by thread.
    """

    def __init__(self, factory: Callable[..., CodexRuntime], *,
                 on_request: Callable[[str, dict], Awaitable[dict]] | None = None,
                 capacity: int = MAX_PROCESSES):
        self.factory = factory
        self.on_request = on_request
        self.capacity = capacity
        self.closed = True
        self.failure: str | None = None
        self.members: dict[str, CodexRuntime] = {}
        self.spare: tuple[str, CodexRuntime, dict] | None = None
        self._warming: asyncio.Task | None = None

    async def start(self):
        # Proves Codex can start now; each task still gets its own process.
        probe = self.factory(on_request=self.on_request, args=NO_TOOLS_ARGS)
        try:
            await probe.start()
            try:
                account = await probe.request("account/read", {"refreshToken": False}, timeout=10)
            except (RuntimeErrorCode, asyncio.TimeoutError):
                account = {}  # A Codex without this call: the first turn reports the login state.
            if account.get("account") is None and account.get("requiresOpenaiAuth"):
                raise RuntimeErrorCode("auth_required")
        finally:
            with contextlib.suppress(Exception):
                await probe.close()
        self.closed = False

    def threads(self) -> set[str]:
        return set(self.members)

    def _log(self, event: str, thread_id: str | None = None):
        logging.getLogger(__name__).warning("zaichang-runtime %s", json.dumps(
            {"event": event, "thread_id": thread_id, "processes": len(self.members) + bool(self.spare)}))

    async def _open(self, cwd: str, tools: bool, options: dict) -> tuple[CodexRuntime, dict]:
        if len(self.members) + bool(self.spare) >= self.capacity:
            await self.discard_spare()
        if len(self.members) >= self.capacity:
            raise RuntimeErrorCode("runtime_capacity")
        member = self.factory(on_request=self.on_request, args=() if tools else NO_TOOLS_ARGS)
        try:
            await member.start()
            return member, await member.start_thread(cwd, **options)
        except BaseException:
            with contextlib.suppress(Exception):
                await member.close()
            raise

    @staticmethod
    def _key(cwd: str, tools: bool, options: dict) -> str:
        return json.dumps([cwd, tools, options], sort_keys=True, ensure_ascii=False)

    async def start_thread(self, cwd: str, *, tools: bool = True, **options) -> dict:
        if self.closed:
            raise RuntimeErrorCode("runtime_closed")
        waited = time.monotonic()
        if self._warming is not None:
            await asyncio.wait({self._warming})
        waited = time.monotonic() - waited
        key = self._key(cwd, tools, options)
        warm = bool(self.spare and self.spare[0] == key and not self.spare[1].closed)
        if warm:
            _, member, result = self.spare
            self.spare = None
        else:
            member, result = await self._open(cwd, tools, options)
        self.members[result["thread"]["id"]] = member
        self._log("open", result["thread"]["id"])
        # For the caller's timing log only: whether a warm spare answered, and any wait for one being made.
        return {**result, "pool": {"warm": warm, "waited_for_warming_seconds": round(waited, 2)}}

    async def warm(self, cwd: str, *, tools: bool = True, **options):
        """Hold one ready thread: its tools are loaded before anyone asks."""
        key = self._key(cwd, tools, options)
        if self.closed or self._warming is not None or (self.spare and self.spare[0] == key and not self.spare[1].closed):
            return
        await self.discard_spare()
        self._warming = asyncio.current_task()
        try:
            member, result = await self._open(cwd, tools, options)
            if self.closed:
                await member.close()
                return
            self.spare = (key, member, result)
            self._log("warm", result["thread"]["id"])
        finally:
            self._warming = None

    async def discard_spare(self):
        spare, self.spare = self.spare, None
        if spare:
            await spare[1].close()

    async def release(self, thread_id: str):
        member = self.members.pop(thread_id, None)
        if member is not None:
            await member.close()
            self._log("release", thread_id)

    def _member(self, thread_id: str) -> CodexRuntime:
        try:
            return self.members[thread_id]
        except KeyError:
            raise RuntimeErrorCode("thread_not_found") from None

    async def start_turn(self, thread_id: str, text: str, **options):
        return await self._member(thread_id).start_turn(thread_id, text, **options)

    async def event(self, thread_id: str, *, timeout: float = 120):
        return await self._member(thread_id).event(thread_id, timeout=timeout)

    async def steer(self, thread_id: str, turn_id: str, text: str):
        return await self._member(thread_id).steer(thread_id, turn_id, text)

    async def interrupt(self, thread_id: str, turn_id: str):
        return await self._member(thread_id).interrupt(thread_id, turn_id)

    async def close(self):
        self.closed = True
        if self._warming is not None:
            self._warming.cancel()
            await asyncio.wait({self._warming})
        members = list(self.members.values())
        self.members.clear()
        await self.discard_spare()
        await asyncio.gather(*(member.close() for member in members), return_exceptions=True)


class LanePools:
    """The assistant's lanes (listener, work) each on its own agent's pool, by the lane's provider.

    Offers CodexPool's surface: a new thread goes to its lane's pool, everything after that to the
    pool that holds the thread. Claude's pool is told the lane, so it can limit Claude Code's own tools.
    """

    def __init__(self, pools: dict[str, CodexPool], routes: dict[str, dict]):
        self.pools = pools
        self.routes = routes  # as they were when this connection started; a changed provider applies on the next one
        self.lanes = {lane: route["provider"] for lane, route in routes.items()}

    @property
    def closed(self) -> bool:
        return self.pools[self.lanes["work"]].closed

    @property
    def listener_ready(self) -> bool:
        return not self.pools[self.lanes["listener"]].closed

    @property
    def failure(self) -> str | None:
        return self.pools[self.lanes["work"]].failure

    async def start(self):
        # Work determines whether answers need the existing fallback. A separate
        # listener cannot take that healthy route down or borrow its provider.
        try:
            await self.pools[self.lanes["work"]].start()
            await self.start_listener()
        except BaseException:
            await self.close()
            raise

    async def start_listener(self):
        if not self.closed and not self.listener_ready:
            pool = self.pools[self.lanes["listener"]]
            try:
                await pool.start()
            except Exception:
                # A failed probe leaves no session. A later explicit enable can
                # retry this pool without replacing active work threads.
                await pool.close()

    def threads(self) -> set[str]:
        return set().union(*(pool.threads() for pool in self.pools.values()))

    def _for_lane(self, lane: str, options: dict) -> CodexPool:
        provider = self.lanes[lane]
        if provider == "claude":
            options["lane"] = lane
        return self.pools[provider]

    def _holding(self, thread_id: str) -> CodexPool:
        for pool in self.pools.values():
            if thread_id in pool.members:
                return pool
        raise RuntimeErrorCode("thread_not_found")

    async def start_thread(self, cwd: str, *, lane: str = "work", **options) -> dict:
        return await self._for_lane(lane, options).start_thread(cwd, **options)

    async def warm(self, cwd: str, *, lane: str = "work", **options):
        return await self._for_lane(lane, options).warm(cwd, **options)

    async def discard_spare(self):
        for pool in self.pools.values():
            await pool.discard_spare()

    async def release(self, thread_id: str):
        for pool in self.pools.values():
            await pool.release(thread_id)

    async def start_turn(self, thread_id: str, text: str, **options):
        return await self._holding(thread_id).start_turn(thread_id, text, **options)

    async def event(self, thread_id: str, *, timeout: float = 120):
        return await self._holding(thread_id).event(thread_id, timeout=timeout)

    async def steer(self, thread_id: str, turn_id: str, text: str):
        return await self._holding(thread_id).steer(thread_id, turn_id, text)

    async def interrupt(self, thread_id: str, turn_id: str):
        return await self._holding(thread_id).interrupt(thread_id, turn_id)

    async def close(self):
        await asyncio.gather(*(pool.close() for pool in self.pools.values()), return_exceptions=True)
