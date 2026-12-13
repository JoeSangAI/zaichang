"""Transport contract checks; synthetic transcripts only, no capture or cloud."""
import importlib.util
import contextlib
import json
import os
import select
import shlex
import shutil
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock
from tests import test_meeting_context as fixture_module

ROOT = Path(__file__).resolve().parents[1]
SERVER = ROOT / "agent-plugin/zaichang/scripts/mcp_server.py"
spec = importlib.util.spec_from_file_location("zaichang_mcp", SERVER)
mcp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mcp)


class MeetingMCPTests(unittest.TestCase):
    def setUp(self):
        self.protocol = mcp.Protocol()
        self.request("initialize", {"protocolVersion": "2025-11-25"})

    def request(self, method, params=None):
        return self.protocol.handle({"jsonrpc": "2.0", "id": 1, "method": method, "params": params or {}})

    def test_tool_discovery_and_read_only_scope(self):
        tools = self.request("tools/list")["result"]["tools"]
        self.assertEqual({t["name"] for t in tools},
                         {"current_meeting", "read_meeting", "search_meeting", "meeting_changes"})
        for tool in tools:
            self.assertTrue(tool["annotations"]["readOnlyHint"])
            self.assertFalse(tool["annotations"]["openWorldHint"])
            self.assertFalse(tool["inputSchema"]["additionalProperties"])

    def test_initialization_and_notification(self):
        value = self.request("initialize", {"protocolVersion": "2025-03-26"})["result"]
        self.assertEqual(value["protocolVersion"], "2025-03-26")
        self.assertEqual(value["serverInfo"]["version"], "0.2.3")
        self.assertIsNone(mcp.handle({"jsonrpc": "2.0", "method": "notifications/initialized"}))

    def test_invalid_arguments_cannot_select_files_or_commands(self):
        for name, args in [("stop", {}), ("current_meeting", {"database": "/private/x"}),
                           ("read_meeting", {"session": "../../x"}),
                           ("read_meeting", {"session": "s", "limit": True}),
                           ("read_meeting", {"session": "s", "limit": 121}),
                           ("meeting_changes", {"session": "s"}),
                           ("search_meeting", {"session": "s", "query": ""})]:
            self.assertEqual(self.request("tools/call", {"name": name, "arguments": args})["error"]["code"], -32602)
        self.assertEqual(mcp.arguments("current_meeting", {"query": "--database=/x"}),
                         ["current", "--query=--database=/x"])

    def test_failure_and_timeout_do_not_claim_idle(self):
        for failure in [subprocess.TimeoutExpired("reader", 4), OSError("unavailable")]:
            with mock.patch.object(mcp.subprocess, "run", side_effect=failure):
                result = mcp.call_tool("current_meeting", {})
                self.assertTrue(result["isError"])
                self.assertEqual(result["structuredContent"]["status"], "error")

    def test_real_stdio_transport(self):
        messages = ["not json", json.dumps({"jsonrpc": "2.0", "id": 1, "method": "initialize",
                                           "params": {"protocolVersion": "2025-11-25"}}),
                    json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}),
                    json.dumps({"jsonrpc": "2.0", "id": 2, "method": "tools/list"}),
                    json.dumps({"jsonrpc": "2.0", "id": 3, "method": "ping"})]
        result = subprocess.run([sys.executable, str(SERVER)], input="\n".join(messages)+"\n",
                                text=True, capture_output=True, timeout=5, check=True)
        rows = [json.loads(line) for line in result.stdout.splitlines()]
        self.assertEqual(len(rows), 4)
        self.assertEqual(rows[0]["error"]["code"], -32700)
        self.assertEqual(len(rows[2]["result"]["tools"]), 4)
        self.assertEqual(result.stderr, "")

    def test_reader_end_to_end_states_and_all_tools(self):
        fixture = fixture_module.MeetingContextTests()
        fixture.setUp()
        try:
            # A private test launcher pins only this synthetic database. The
            # shipped launcher cannot accept a database from MCP arguments.
            wrapper = Path(fixture.temp.name) / "reader.sh"
            wrapper.write_text("#!/bin/sh\nexec " + " ".join(map(shlex.quote,
                [sys.executable, str(ROOT / "meeting_context.py"), "--database", str(fixture.db)])) + ' "$@"\n')
            with mock.patch.object(mcp, "READER", wrapper):
                idle = mcp.call_tool("current_meeting", {})["structuredContent"]
                self.assertEqual(idle["status"], "no_current_meeting")
                fixture.meeting("s-live", revision=3)
                fixture.state()
                fixture.segment("s-live", "one", start=1, updated_revision=3,
                                payload=[fixture_module.turn("合成测试：讨论财报", speaker="测试人物", start=1)])
                for name, args in [("current_meeting", {}), ("read_meeting", {"session": "s-live"}),
                                   ("search_meeting", {"session": "s-live", "query": "财报"}),
                                   ("meeting_changes", {"session": "s-live", "after_revision": 1})]:
                    response = mcp.call_tool(name, args)
                    self.assertFalse(response["isError"], response)
                    self.assertIn("合成测试", json.dumps(response, ensure_ascii=False))
                    self.assertNotIn("/private/audio.wav", json.dumps(response))
                    self.assertNotIn("embedding", json.dumps(response))
                fixture.meeting("s-live", local_only=True)
                self.assertTrue(mcp.call_tool("current_meeting", {})["structuredContent"]["meeting"]["local_only"])
                fixture.state(heartbeat=time.time()-60)
                stale = mcp.call_tool("current_meeting", {})["structuredContent"]
                self.assertEqual(stale["reason"], "writer_unreachable_or_stale")
        finally:
            fixture.tearDown()


MODERN = "2026-07-28"
LEGACY = ("2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05")
VERSION = "io.modelcontextprotocol/protocolVersion"
CAPABILITIES = "io.modelcontextprotocol/clientCapabilities"
CLIENT = "io.modelcontextprotocol/clientInfo"
SERVER_INFO = "io.modelcontextprotocol/serverInfo"
META = {VERSION: MODERN, CAPABILITIES: {}}
BRIDGE = ROOT / "claude_tools_mcp.py"


class MCPWireTests(unittest.TestCase):
    """Each executable runs alone under -I. Only a fixture reader and a local test socket exist."""

    @contextlib.contextmanager
    def running(self, entry):
        with contextlib.ExitStack() as stack:
            root = Path(stack.enter_context(tempfile.TemporaryDirectory()))
            environment = {"HOME": str(root), "PATH": "/usr/bin:/bin"}
            audit = root / "invocations"
            self.called = lambda: len(audit.read_bytes()) if audit.exists() else 0
            if entry == SERVER:
                program = root / "scripts/mcp_server.py"
                program.parent.mkdir()
                fixture = fixture_module.MeetingContextTests()
                fixture.setUp()
                stack.callback(fixture.tearDown)
                launcher = root / "skills/meeting-context/scripts/meeting-context"
                launcher.parent.mkdir(parents=True)
                reader = [sys.executable, "-EsB", str(ROOT / "meeting_context.py"), "--database", str(fixture.db)]
                launcher.write_text("printf x >> invocations\nexec " + shlex.join(reader) + ' "$@"\n')
                self.valid = {"name": "current_meeting", "arguments": {"query": "预算"}}
            else:
                from assistant_runtime import AssistantRuntime
                program = root / "claude_tools_mcp.py"
                self.valid = {"name": "say", "arguments": {"text": "收到"}}
                self.release = threading.Event()
                self.entered = threading.Event()
                release, entered = self.release, self.entered

                class Session(socketserver.StreamRequestHandler):
                    def handle(self):
                        request = json.loads(self.rfile.readline())
                        if request["token"] != "fixture":
                            reply = {"error": "no_tools"}
                        elif request["op"] == "list":
                            reply = {"tools": AssistantRuntime._dynamic_tools()}
                        else:
                            with audit.open("ab") as log:
                                log.write(b"x")
                            if request["arguments"].get("text") == "hold":
                                entered.set()
                                release.wait(5)
                            reply = {"content": [{"type": "text", "text": "ok"}]}
                        self.wfile.write(json.dumps(reply).encode() + b"\n")

                # A relative address stays below the Unix socket limit even in long QA paths.
                with contextlib.chdir(root):
                    server = stack.enter_context(socketserver.ThreadingUnixStreamServer("bridge.sock", Session))
                thread = threading.Thread(target=server.serve_forever, args=(.02,))
                thread.start()
                stack.callback(thread.join, 2)
                stack.callback(server.shutdown)
                stack.callback(release.set)
                environment.update(ZAICHANG_TOOLS_SOCKET="bridge.sock", ZAICHANG_TOOLS_TOKEN="fixture")
            shutil.copy2(entry, program)
            child = stack.enter_context(subprocess.Popen([sys.executable, "-IB", str(program)], cwd=root,
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=environment, bufsize=0))
            self.child = child
            try:
                yield
            finally:
                child.stdin.close()
                if entry == BRIDGE:
                    self.release.set()
                if child.wait(timeout=5) != 0:
                    self.fail(child.stderr.read().decode())
                self.assertEqual(child.stderr.read(), b"")

    def write(self, method, params, ident=1):
        row = {"jsonrpc": "2.0", "method": method, "params": params}
        if ident is not ...:
            row["id"] = ident
        self.child.stdin.write(json.dumps(row).encode() + b"\n")

    def read(self):
        self.assertTrue(select.select([self.child.stdout], [], [], 6)[0], "stdio reply timed out")
        return json.loads(self.child.stdout.readline())

    def request(self, method, params, ident=1):
        self.write(method, params, ident)
        return self.read()

    def complete(self, method, params):
        response = self.request(method, {"_meta": META, **params}, "modern")
        self.assertEqual(response["id"], "modern")
        body = response["result"]
        self.assertEqual(body["resultType"], "complete")
        self.assertEqual(body["_meta"][SERVER_INFO]["name"], "zaichang")
        return body

    def test_one_shot_call_discovery_and_legacy_handshakes_on_both_entries(self):
        for entry in (SERVER, BRIDGE):
            with self.subTest(entry=entry.name), self.running(entry):
                self.assertFalse(self.complete("tools/call", self.valid).get("isError"))
                self.assertEqual(self.called(), 1)
                discovery = self.complete("server/discover", {})
                self.assertEqual(discovery["supportedVersions"], [MODERN, *LEGACY])
                self.assertEqual(discovery["capabilities"], {"tools": {}})
                catalog = self.complete("tools/list", {})
                self.assertIn(self.valid["name"], [t["name"] for t in catalog["tools"]])
                self.complete("ping", {"_meta":{**META, CLIENT:{"name":"client","version":"1"}}})
                self.assertIn("error", self.request("tools/call", self.valid))
                for index, version in enumerate(LEGACY):
                    init = self.request("initialize", {"protocolVersion": version}, index)["result"]
                    self.assertEqual(init["protocolVersion"], version)
                    self.assertNotIn("resultType", init)
                    self.write("notifications/initialized", {}, ...)
                    self.assertEqual(self.request("tools/list", {})["result"]["tools"], catalog["tools"])
                    self.assertNotIn("resultType", self.request("tools/call", self.valid)["result"])
                self.assertEqual(self.called(), 5)
                unknown = self.request("initialize", {"protocolVersion": "2099-01-01"})
                self.assertEqual(unknown["result"]["protocolVersion"], LEGACY[0])
                self.assertIn("error", self.request("tools/call", self.valid))
                self.assertEqual(self.called(), 5)
                self.write("notifications/initialized", {"_meta": META}, ...)
                self.assertIn("error", self.request("tools/call", self.valid))
                self.write("notifications/initialized", {}, ...)
                self.complete("server/discover", {})
                self.assertNotIn("resultType", self.request("tools/call", self.valid)["result"])
                self.assertEqual(self.called(), 6)

    def test_malformed_and_mismatched_calls_never_execute_or_downgrade(self):
        for entry in (SERVER, BRIDGE):
            with self.subTest(entry=entry.name), self.running(entry):
                valid = {"_meta": META, **self.valid}
                self.assertIn("error", self.request("tools/call", self.valid))
                self.request("initialize", {"protocolVersion": LEGACY[0]})
                self.write("tools/call", valid, ...)
                for ident in (None, True, False, [], {}, 1.5):
                    self.assertEqual(self.request("tools/call", valid, ident)["error"]["code"], -32600)
                for meta in (None, [], {CAPABILITIES:{}}, {VERSION:MODERN},
                             {**META, CAPABILITIES:None}, {**META, CAPABILITIES:[]},
                             {**META, CLIENT:[]}, {**META, "progressToken": True}):
                    reply = self.request("tools/call", {**valid, "_meta":meta})
                    self.assertEqual(reply["error"]["code"], -32602)
                for version in ("2099-01-01", LEGACY[0]):
                    for method in ("server/discover", "tools/call"):
                        params = self.valid if method == "tools/call" else {}
                        response = self.request(method, {**params, "_meta":{**META, VERSION:version}})
                        self.assertEqual(response["error"]["code"], -32022)
                        self.assertEqual(response["error"]["data"], {"requested":version, "supported":[MODERN, *LEGACY]})
                for params in ({**valid,"name":"not_a_tool"}, {**valid,"arguments":None},
                               {**valid,"arguments":[]}, {**valid,"extra":True}, [], None):
                    self.assertEqual(self.request("tools/call", params)["error"]["code"], -32602)
                bad = [{**self.valid,"arguments":{"path":"/private/recording"}}]
                if entry == BRIDGE:
                    bad.extend([{"name":"meeting_read","arguments":{"offset":0,"limit":True}},
                                {"name":"meeting_wait","arguments":{"after_revision":0,"max_wait_seconds":-1}},
                                {"name":"start_task","arguments":{"goal":"missing title"}}])
                for params in bad:
                    self.assertTrue(self.complete("tools/call", params)["isError"])
                self.child.stdin.write(b'{"jsonrpc":"2.0","id":1,"id":2,"method":"ping"}\n')
                self.assertEqual(self.read()["error"]["code"], -32700)
                self.assertEqual(self.called(), 0)
                self.assertFalse(self.complete("tools/call", self.valid).get("isError"))
                self.assertEqual(self.called(), 1)
                self.assertNotIn("resultType", self.request("tools/call", self.valid)["result"])
                self.assertEqual(self.called(), 2)

    def test_pending_bridge_call_cannot_be_duplicated_or_block_another_request(self):
        with self.running(BRIDGE):
            self.write("tools/call", {"_meta":META,"name":"say","arguments":{"text":"hold"}}, 5)
            self.assertTrue(self.entered.wait(3))
            duplicate = self.request("tools/call", {"_meta":META,**self.valid}, 5)
            self.assertEqual(duplicate["error"]["code"], -32600)
            self.complete("ping", {})
            self.release.set()
            self.assertEqual(self.read()["id"], 5)
            self.assertEqual(self.called(), 1)


if __name__ == "__main__":
    unittest.main()
