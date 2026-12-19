"""A stand-in for the Claude Code ACP adapter in tests: no model, no network, no login.

It starts the MCP servers a session names (the real claude_tools_mcp.py), as Claude Code does, and acts on
the prompt text: "CALL [server:]<tool> <json>" calls one tool and says the answer; "WAIT" holds the turn until
session/cancel; "PERMIT <tool> <path>" asks the client's permission and says the outcome; anything else is
echoed. Every session/new is appended to $FAKE_ACP_LOG so tests can read what the client asked for.
"""
import asyncio
import json
import os
import sys

sessions, cancels, pending = {}, {}, {}
next_id = 0


def write(message):
    sys.stdout.write(json.dumps({"jsonrpc": "2.0", **message}, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def update(session, body):
    write({"method": "session/update", "params": {"sessionId": session, "update": body}})


def say(session, text):
    update(session, {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}})


async def ask_client(method, params):
    global next_id
    next_id += 1
    future = pending[next_id] = asyncio.get_running_loop().create_future()
    write({"id": next_id, "method": method, "params": params})
    return await future


class Mcp:
    def __init__(self, server):
        self.server, self.ident, self.process = server, 0, None

    async def start(self):
        env = {**os.environ, **{e["name"]: e["value"] for e in self.server.get("env", [])}}
        self.process = await asyncio.create_subprocess_exec(self.server["command"], *self.server.get("args", []), env=env,
                                                            stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE)
        await self.call("initialize", {"protocolVersion": "2025-06-18"})
        return (await self.call("tools/list", {}))["tools"]

    async def call(self, method, params):
        self.ident += 1
        self.process.stdin.write(json.dumps({"jsonrpc": "2.0", "id": self.ident, "method": method, "params": params}).encode() + b"\n")
        await self.process.stdin.drain()
        return json.loads(await self.process.stdout.readline())["result"]


async def new_session(ident, params):
    session = f"fake-session-{len(sessions) + 1}"
    servers = {}
    tools = []
    for server in params.get("mcpServers") or []:
        servers[server["name"]] = Mcp(server)
        tools += [f"mcp__{server['name']}__{t['name']}" for t in await servers[server["name"]].start()]
    sessions[session] = servers
    if os.environ.get("FAKE_ACP_LOG"):
        with open(os.environ["FAKE_ACP_LOG"], "a") as log:
            log.write(json.dumps({"session": session, "cwd": params.get("cwd"), "meta": params.get("_meta"), "tools": tools}) + "\n")
    write({"id": ident, "result": {"sessionId": session}})


async def prompt(ident, params):
    session = params["sessionId"]
    full = "".join(p.get("text", "") for p in params.get("prompt", []))
    # The instruction may sit after the assistant's history and context: it is the rest of its own line.
    at = min((full.find(w) for w in ("CALL ", "WAIT", "PERMIT ") if w in full), default=-1)
    text = full[at:].split("\n", 1)[0] if at >= 0 else full
    stop = "end_turn"
    update(session, {"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "private"}})
    if text.startswith("CALL "):
        _, tool, arguments = text.split(" ", 2)
        server, _, tool = tool.rpartition(":")  # "server:tool" reaches another server the session named
        server = server or "zaichang"
        say(session, "before the tool. ")
        call_id = f"call-{tool}"
        update(session, {"sessionUpdate": "tool_call", "toolCallId": call_id, "title": tool,
                         "_meta": {"claudeCode": {"toolName": f"mcp__{server}__{tool}"}}})
        result = await sessions[session][server].call("tools/call", {"name": tool, "arguments": json.loads(arguments)})
        update(session, {"sessionUpdate": "tool_call_update", "toolCallId": call_id, "status": "completed"})
        say(session, "tool said " + json.dumps(result, ensure_ascii=False))
    elif text.startswith("WAIT"):
        say(session, "waiting")
        cancels[session] = asyncio.get_running_loop().create_future()
        await cancels[session]
        cancels.pop(session, None)
        stop = "cancelled"
    elif text.startswith("PERMIT "):
        _, tool, path = text.split(" ", 2)
        call_id = f"permit-{tool}"
        update(session, {"sessionUpdate": "tool_call", "toolCallId": call_id, "title": tool,
                         "_meta": {"claudeCode": {"toolName": tool}}})
        answer = await ask_client("session/request_permission", {"sessionId": session, "toolCall": {
            "toolCallId": call_id, "title": tool, "rawInput": {"file_path": path, "command": path}},
            "options": [{"optionId": "yes", "kind": "allow_once", "name": "Allow"},
                        {"optionId": "no", "kind": "reject_once", "name": "Reject"}]})
        say(session, "permission " + answer["outcome"].get("optionId", answer["outcome"]["outcome"]))
    else:
        say(session, "echo: " + text[-40:])
    update(session, {"sessionUpdate": "usage_update", "used": 42, "size": 200000})
    write({"id": ident, "result": {"stopReason": stop}})


async def main():
    loop = asyncio.get_running_loop()
    reader = asyncio.StreamReader(limit=1 << 24)
    await loop.connect_read_pipe(lambda: asyncio.StreamReaderProtocol(reader), sys.stdin)
    while line := await reader.readline():
        message = json.loads(line)
        method, ident, params = message.get("method"), message.get("id"), message.get("params") or {}
        if method is None and ident in pending:
            pending.pop(ident).set_result(message.get("result"))
        elif method == "initialize":
            write({"id": ident, "result": {"protocolVersion": 1, "agentCapabilities": {}}})
        elif method == "session/new":
            loop.create_task(new_session(ident, params))
        elif method == "session/prompt":
            loop.create_task(prompt(ident, params))
        elif method == "session/cancel":
            future = cancels.get(params.get("sessionId"))
            if future and not future.done():
                future.set_result(None)
        elif ident is not None:
            write({"id": ident, "error": {"code": -32601, "message": "not offered"}})


if __name__ == "__main__":
    asyncio.run(main())
