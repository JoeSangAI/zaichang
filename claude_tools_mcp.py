"""The assistant's tools (meeting_*, say, start_task) as a stdio MCP server for Claude Code (`claude_runtime.py`).

Started by the agent once per session. It knows nothing itself: every list and call goes back to the assistant
through a socket only this user can open, with the token that session was given. Standard library only.
"""
import json
import os
import socket
import sys
import threading

SOCKET, TOKEN = os.environ.get("ZAICHANG_TOOLS_SOCKET", ""), os.environ.get("ZAICHANG_TOOLS_TOKEN", "")
writing = threading.RLock()


def send(message):
    with writing:
        sys.stdout.write(json.dumps({"jsonrpc": "2.0", **message}, ensure_ascii=False) + "\n")
        sys.stdout.flush()


def ask(question):
    """One question; a call such as meeting_wait may take minutes."""
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
        connection.connect(SOCKET)
        connection.sendall(json.dumps({"token": TOKEN, **question}, ensure_ascii=False).encode() + b"\n")
        received = bytearray()
        while not received.endswith(b"\n"):
            chunk = connection.recv(1 << 20)
            if not chunk:
                break
            received += chunk
    return json.loads(received or b"{}")


VERSION = "1"
DESCRIPTION = {"capabilities": {"tools": {}}}
PRIVATE_CATALOG = True
pending = set()

# This entry point also ships on its own. Both stdio servers share the same wire tests.
MODERN = "2026-07-28"
LEGACY = ("2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05")
PREFIX = "io.modelcontextprotocol/"
PROTOCOL = PREFIX + "protocolVersion"
CAPABILITIES = PREFIX + "clientCapabilities"
CLIENT = PREFIX + "clientInfo"
SERVER = PREFIX + "serverInfo"
INFO = {"name": "zaichang", "version": VERSION}


def error(ident, code, message, **data):
    detail = {"code": code, "message": message}
    if data:
        detail["data"] = data
    return {"jsonrpc": "2.0", "id": ident, "error": detail}


def result(ident, modern, body):
    if modern:
        body = {**body, "resultType": "complete", "_meta": {SERVER: INFO}}
    return {"jsonrpc": "2.0", "id": ident, "result": body}


def tool_error(ident, modern, message):
    return result(ident, modern, {"content": [{"type": "text", "text": message}], "isError": True})


def unique_keys(pairs):
    values = dict(pairs)
    if len(values) != len(pairs):
        raise ValueError("duplicate_key")
    return values


def valid_info(value):
    return isinstance(value, dict) and all(isinstance(value.get(k), str) and value[k] for k in ("name", "version"))


class Protocol:
    def __init__(self):
        self.legacy = False
        self.awaiting_confirmation = False

    def handle(self, request):
        if not isinstance(request, dict):
            return error(None, -32600, "Invalid Request")
        if "id" not in request:
            # A legacy client may accept our counteroffer. No other notification
            # can negotiate a version or reach a tool.
            if (self.awaiting_confirmation and request.get("jsonrpc") == "2.0"
                    and request.get("method") == "notifications/initialized"
                    and request.get("params", {}) == {}
                    and not set(request) - {"jsonrpc", "method", "params"}):
                self.legacy, self.awaiting_confirmation = True, False
            return None
        ident, method = request["id"], request.get("method")
        if (type(ident) not in (str, int) or request.get("jsonrpc") != "2.0"
                or not isinstance(method, str) or not method or set(request) - {"jsonrpc", "id", "method", "params"}):
            return error(None, -32600, "Invalid Request")
        with writing:
            if ident in pending:
                return error(None, -32600, "Duplicate request id")
        params = request.get("params", {})
        if not isinstance(params, dict) or not isinstance(params.get("_meta", {}), dict):
            return error(ident, -32602, "Invalid params")
        meta = params.get("_meta", {})
        modern = method == "server/discover" or any(k.startswith(PREFIX) for k in meta)
        if ("progressToken" in meta and type(meta["progressToken"]) not in (str, int)
                or set(meta) & {"protocolVersion", "clientCapabilities", "clientInfo"}):
            return error(ident, -32602, "Invalid metadata")
        if modern:
            # Modern requests neither use nor change the legacy handshake.
            version = meta.get(PROTOCOL)
            if not isinstance(version, str) or not version:
                return error(ident, -32602, "Missing protocol version")
            if version != MODERN:
                return error(ident, -32022, "Unsupported protocol version", supported=[MODERN, *LEGACY], requested=version)
            if (not isinstance(meta.get(CAPABILITIES), dict) or CLIENT in meta and not valid_info(meta[CLIENT])
                    or PREFIX + "logLevel" in meta and meta[PREFIX + "logLevel"] not in
                    ("debug", "info", "notice", "warning", "error", "critical", "alert", "emergency")):
                return error(ident, -32602, "Invalid metadata")
        if method == "initialize" and not modern:
            self.legacy = self.awaiting_confirmation = False
            version = params.get("protocolVersion")
            if (not isinstance(version, str) or not version or not isinstance(params.get("capabilities", {}), dict)
                    or "clientInfo" in params and not valid_info(params["clientInfo"])):
                return error(ident, -32602, "Invalid initialize params")
            self.legacy = version in LEGACY
            self.awaiting_confirmation = not self.legacy
            return result(ident, False, {"protocolVersion": version if self.legacy else LEGACY[0],
                                         "serverInfo": INFO, **DESCRIPTION})
        if method not in ("server/discover", "ping", "tools/list", "tools/call"):
            return error(ident, -32601, "Method not found")
        fields = set(params) - {"_meta"}
        if method == "tools/call":
            if (fields - {"name", "arguments"} or not isinstance(params.get("name"), str)
                    or not params["name"] or not isinstance(params.get("arguments", {}), dict)):
                return error(ident, -32602, "Invalid tool call")
        elif fields and not (method == "tools/list" and fields == {"cursor"} and isinstance(params["cursor"], str)):
            return error(ident, -32602, "Invalid params")
        if method == "server/discover":
            return result(ident, True, {"supportedVersions": [MODERN, *LEGACY], **DESCRIPTION})
        if method == "ping":
            return result(ident, modern, {})
        if not modern and not self.legacy and (method == "tools/call" or PRIVATE_CATALOG):
            return error(ident, -32602, "Initialize first or provide request metadata")
        return dispatch(ident, method, params, modern)


def parse(protocol, line):
    try:
        request = json.loads(line, object_pairs_hook=unique_keys)
        # Reject non-JSON numbers and unpaired surrogates before any backend access.
        json.dumps(request, ensure_ascii=False, allow_nan=False).encode("utf-8")
    except (ValueError, UnicodeError, RecursionError):
        return error(None, -32700, "Parse error")
    return protocol.handle(request)


def valid_arguments(schema, args):
    # The assistant currently publishes flat schemas. Reject unrecognized fields
    # and types here; the assistant still owns live thread and approval checks.
    if not isinstance(schema, dict) or schema.get("type") != "object":
        return False
    fields = schema.get("properties", {})
    if set(args) - set(fields) or set(schema.get("required", [])) - set(args):
        return False
    for key, value in args.items():
        rule = fields[key]
        kind = rule.get("type")
        if kind == "string":
            if not isinstance(value, str) or not value.strip() or "\x00" in value:
                return False
        elif kind in ("integer", "number"):
            if type(value) is not int and not (kind == "number" and type(value) is float):
                return False
            if not rule.get("minimum", float("-inf")) <= value <= rule.get("maximum", float("inf")):
                return False
        else:
            return False
    return True


def call(ident, modern, name, arguments):
    try:
        answer = ask({"op": "call", "tool": name, "arguments": arguments})
        if not isinstance(answer, dict) or "error" in answer:
            response = tool_error(ident, modern, "tool_unavailable")
        else:
            response = result(ident, modern, answer)
    except (OSError, ValueError):
        response = tool_error(ident, modern, "assistant_unreachable")
    with writing:
        pending.discard(ident)
        send(response)


def dispatch(ident, method, params, modern):
    # Read the current session's scope even when tools/call is the first RPC.
    try:
        tools = ask({"op": "list"}).get("tools") or []
    except (OSError, ValueError):
        tools = []
    if method == "tools/list":
        return result(ident, modern, {"tools": tools})
    name, arguments = params["name"], params.get("arguments", {})
    tool = next((t for t in tools if t.get("name") == name), None)
    if tool is None:
        return error(ident, -32602, "Unknown tool")
    if not valid_arguments(tool.get("inputSchema"), arguments):
        if modern:
            return tool_error(ident, modern, "Arguments do not match the tool inputSchema")
        return error(ident, -32602, "Invalid tool arguments")
    with writing:
        pending.add(ident)
    threading.Thread(target=call, args=(ident, modern, name, arguments), daemon=True).start()


def main():
    protocol = Protocol()
    for line in sys.stdin.buffer:
        response = parse(protocol, line)
        if response is not None:
            send(response)


if __name__ == "__main__":
    main()
