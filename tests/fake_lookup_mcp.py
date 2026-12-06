"""A stand-in for an owner's read-only MCP server in tests: one `find` tool that names what it was asked."""
import json
import sys

for line in sys.stdin:
    message = json.loads(line)
    method, ident = message.get("method"), message.get("id")
    if ident is None:
        continue
    if method == "initialize":
        result = {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "lookup", "version": "1"}}
    elif method == "tools/list":
        result = {"tools": [{"name": "find", "description": "Find a name", "inputSchema": {
            "type": "object", "properties": {"name": {"type": "string"}}, "required": ["name"]}}]}
    elif method == "tools/call":
        asked = (message.get("params") or {}).get("arguments", {}).get("name", "")
        result = {"content": [{"type": "text", "text": f"found:{asked}"}], "isError": False}
    else:
        result = {}
    sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": ident, "result": result}, ensure_ascii=False) + "\n")
    sys.stdout.flush()
