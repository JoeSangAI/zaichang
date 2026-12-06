"""Claude Code lanes against a stand-in ACP agent (tests/fake_acp_agent.py): no model, no login, no network."""
import asyncio
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import runtime_config as rc
from assistant_runtime import AssistantRuntime, AssistantStore
from claude_runtime import READ_TOOLS, ClaudeAcpRuntime, claude_cli
from codex_runtime import RuntimeErrorCode

FAKE = str(Path(__file__).resolve().parent / "fake_acp_agent.py")
LOOKUP = {"command": sys.executable, "args": ["-I", str(Path(__file__).resolve().parent / "fake_lookup_mcp.py")]}
TOOL = {"name": "say", "description": "speak", "inputSchema": {"type": "object", "properties": {"text": {"type": "string"}},
        "required": ["text"], "additionalProperties": False}}


class Isolated(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.log = self.root / "acp.jsonl"
        self.env = mock.patch.dict(os.environ, {"ZAICHANG_DATA_ROOT": str(self.root / "data"), "FAKE_ACP_LOG": str(self.log)})
        self.env.start()

    async def asyncTearDown(self):
        self.env.stop()
        self.tmp.cleanup()

    def sessions(self):
        return [json.loads(line) for line in self.log.read_text().splitlines()] if self.log.exists() else []


class RuntimeContract(Isolated):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.calls = []

        async def on_request(method, params):
            self.calls.append((method, params))
            return {"success": True, "contentItems": [{"type": "inputText", "text": "said:" + params["arguments"]["text"]}]}
        self.runtime = ClaudeAcpRuntime(on_request=on_request, command=[sys.executable, FAKE])
        await self.runtime.start()

    async def asyncTearDown(self):
        await self.runtime.close()
        await super().asyncTearDown()

    async def until_done(self, thread):
        events = []
        while True:
            event = await self.runtime.event(thread, timeout=10)
            events.append(event)
            if event["method"] == "turn/completed":
                return events

    async def test_listener_thread_gets_only_read_tools_its_role_and_the_alias(self):
        result = await self.runtime.start_thread("/unused", lane="listener", dynamic_tools=[TOOL],
                                                 developer_instructions="role", model="sonnet", sandbox="read-only", effort="medium")
        self.assertEqual(result["model"], "sonnet")
        [session] = self.sessions()
        options = session["meta"]["claudeCode"]["options"]
        self.assertEqual(options["tools"], READ_TOOLS)
        self.assertEqual(options["allowedTools"], READ_TOOLS + ["mcp__zaichang"])
        self.assertEqual((options["model"], options["persistSession"], options["settingSources"]), ("sonnet", False, []))
        self.assertFalse(options["allowDangerouslySkipPermissions"])
        self.assertEqual(session["meta"]["systemPrompt"], "role")
        self.assertEqual(session["tools"], ["mcp__zaichang__say"])
        self.assertEqual(session["cwd"], os.path.realpath(self.root / "data/claude-sessions"))

    async def test_tool_call_goes_back_to_the_assistant_and_the_answer_returns(self):
        thread = (await self.runtime.start_thread("/unused", lane="listener", dynamic_tools=[TOOL]))["thread"]["id"]
        turn = (await self.runtime.start_turn(thread, 'CALL say {"text": "收到"}'))["turn"]["id"]
        events = await self.until_done(thread)
        [(method, params)] = self.calls
        self.assertEqual((method, params["tool"], params["arguments"], params["threadId"], params["turnId"]),
                         ("item/tool/call", "say", {"text": "收到"}, thread, turn))
        methods = [e["method"] for e in events]
        self.assertIn("item/started", methods)
        completed = [e["params"]["item"] for e in events if e["method"] == "item/completed" and e["params"]["item"]["type"] == "agentMessage"]
        self.assertEqual(completed[0]["phase"], "commentary")
        self.assertIn("said:收到", completed[-1]["text"])
        self.assertNotIn("phase", completed[-1])
        self.assertIn("thread/tokenUsage/updated", methods)
        self.assertEqual(events[-1]["params"]["turn"], {"id": turn, "status": "completed", "error": None})

    async def test_interrupt_ends_the_running_turn(self):
        thread = (await self.runtime.start_thread("/unused", lane="work"))["thread"]["id"]
        turn = (await self.runtime.start_turn(thread, "WAIT"))["turn"]["id"]
        while (await self.runtime.event(thread, timeout=10))["method"] != "item/agentMessage/delta":
            pass
        with self.assertRaises(RuntimeErrorCode):
            await self.runtime.start_turn(thread, "second")
        await self.runtime.interrupt(thread, turn)
        events = await self.until_done(thread)
        self.assertEqual(events[-1]["params"]["turn"]["status"], "interrupted")

    async def permit(self, thread, text, **turn):
        await self.runtime.start_turn(thread, text, **turn)
        events = await self.until_done(thread)
        return next(e["params"]["item"]["text"] for e in events if e["method"] == "item/completed"
                    and e["params"]["item"].get("type") == "agentMessage" and "phase" not in e["params"]["item"])

    async def test_writes_stay_in_the_work_folder_and_shell_needs_the_users_own_request(self):
        out = self.root / "out"; out.mkdir()
        work = (await self.runtime.start_thread("/unused", lane="work"))["thread"]["id"]
        self.assertIn("permission yes", await self.permit(work, f"PERMIT Write {out}/a.md", execution_directory=str(out)))
        self.assertIn("permission no", await self.permit(work, f"PERMIT Write {self.root}/b.md", execution_directory=str(out)))
        self.assertIn("permission no", await self.permit(work, "PERMIT Bash ls", execution_directory=str(out)))
        self.assertIn("permission yes", await self.permit(work, "PERMIT Bash ls", execution_directory=str(out), full_access=True))
        self.assertIn("permission no", await self.permit(work, "PERMIT Agent x", execution_directory=str(out), full_access=True))
        listener = (await self.runtime.start_thread("/unused", lane="listener"))["thread"]["id"]
        self.assertIn("permission no", await self.permit(listener, "PERMIT Bash ls", full_access=True))
        self.assertIn("permission yes", await self.permit(listener, "PERMIT Read /x"))

    async def test_owners_read_only_servers_reach_every_lane_and_only_they_are_allowed(self):
        runtime = ClaudeAcpRuntime(command=[sys.executable, FAKE], read_only_servers={"lookup": LOOKUP, "zaichang": LOOKUP})
        await runtime.start()
        try:
            for lane in ("listener", "work"):
                thread = (await runtime.start_thread("/unused", lane=lane))["thread"]["id"]
                session = self.sessions()[-1]
                self.assertEqual(session["tools"], ["mcp__lookup__find"])
                self.assertIn("mcp__lookup", session["meta"]["claudeCode"]["options"]["allowedTools"])
                await runtime.start_turn(thread, 'CALL lookup:find {"name": "张三"}')
                said = []
                while (event := await runtime.event(thread, timeout=10))["method"] != "turn/completed":
                    if event["method"] == "item/completed" and event["params"]["item"]["type"] == "agentMessage":
                        said.append(event["params"]["item"]["text"])
                self.assertEqual(event["params"]["turn"]["status"], "completed")
                self.assertIn("found:张三", said[-1])
            ask = lambda name: runtime.permission({"sessionId": thread, "toolCall": {"_meta": {"claudeCode": {"toolName": name}}},
                "options": [{"optionId": "yes", "kind": "allow_once"}, {"optionId": "no", "kind": "reject_once"}]})
            self.assertEqual(ask("mcp__lookup__find")["outcome"]["optionId"], "yes")
            self.assertEqual(ask("mcp__lookupx__find")["outcome"]["optionId"], "no")
            self.assertEqual(ask("mcp__other__write")["outcome"]["optionId"], "no")
        finally:
            await runtime.close()
        # Unconfigured: nothing extra is offered or allowed.
        thread = (await self.runtime.start_thread("/unused", lane="work"))["thread"]["id"]
        self.assertEqual(self.sessions()[-1]["tools"], [])
        self.assertNotIn("permission yes", await self.permit(thread, "PERMIT mcp__lookup__find x"))

    async def test_a_closed_process_is_reported_and_leaves_nothing(self):
        thread = (await self.runtime.start_thread("/unused", lane="work"))["thread"]["id"]
        process, folder = self.runtime.process, self.runtime.socket_dir
        await self.runtime.close()
        self.assertIsNotNone(process.returncode)
        self.assertFalse(os.path.exists(folder))
        with self.assertRaises(RuntimeErrorCode):
            await self.runtime.event(thread, timeout=2)

    def test_missing_adapter_is_a_setup_problem_not_a_crash(self):
        runtime = ClaudeAcpRuntime(adapter=str(self.root / "missing.js"), cli="/bin/echo")
        with self.assertRaises(RuntimeErrorCode) as caught:
            runtime._argv()
        self.assertEqual(caught.exception.code, "claude_not_installed")

    def test_claude_cli_prefers_the_newest_copy_the_app_keeps(self):
        home = self.root / "home"
        for version in ("2.1.9", "2.1.335"):
            binary = home / f"Library/Application Support/Claude/claude-code/{version}/x/claude.app/Contents/MacOS/claude"
            binary.parent.mkdir(parents=True); binary.write_text("#!/bin/sh\n"); binary.chmod(0o755)
        with mock.patch("shutil.which", return_value=None):
            self.assertIn("/2.1.335/", claude_cli(home))


class ConfiguredRoutes(Isolated):
    def write(self, value):
        (self.root / "data").mkdir(exist_ok=True)
        (self.root / "data/connectors.json").write_text(json.dumps({"schema": 1, **value}))

    def test_without_the_users_own_choice_both_lanes_stay_on_codex(self):
        self.assertEqual(rc.assistant_route("listener")["provider"], "codex")
        self.assertEqual(rc.assistant_route("work")["provider"], "codex")

    def test_model_routes_are_validated(self):
        self.write({"codex_work_model": "gpt-6.2-sol", "model_routes": {
            "listener": {"provider": "claude", "model": "sonnet", "adapter": "/opt/acp/index.js"},
            "work": {"provider": "openai", "model": "x"}, "overview": {"provider": "claude", "model": "sonnet"}}})
        self.assertEqual(rc.connectors()["model_routes"], {"listener": {"provider": "claude", "model": "sonnet", "adapter": "/opt/acp/index.js"}})
        self.assertEqual(rc.assistant_route("listener")["provider"], "claude")
        self.assertEqual(rc.assistant_route("work"), {"provider": "codex", "model": "gpt-6.2-sol"})
        self.write({"model_routes": {"work": {"provider": "claude", "model": "sonnet\n"}}})
        self.assertNotIn("model_routes", rc.connectors())

    def test_read_only_mcp_servers_are_validated_and_off_by_default(self):
        self.write({})
        self.assertNotIn("read_only_mcp_servers", rc.connectors())
        self.write({"read_only_mcp_servers": {
            "lookup": {"command": "/usr/bin/python3", "args": ["~/tools/lookup.py", "--read-only"]},
            "relative": {"command": "python3"}, "Bad Name": {"command": "/bin/x"}, "zaichang": {"command": "/bin/x"},
            "newline": {"command": "/bin/x", "args": ["a\nb"]}, "noargs": {"command": "/bin/y"},
            "dotdot": {"command": "/bin/../x"}}})
        self.assertEqual(rc.connectors()["read_only_mcp_servers"], {
            "lookup": {"command": "/usr/bin/python3", "args": [str(Path("~/tools/lookup.py").expanduser()), "--read-only"]},
            "noargs": {"command": "/bin/y", "args": []}})
        self.write({"read_only_mcp_servers": {f"s{i}": {"command": "/bin/x"} for i in range(9)}})
        self.assertEqual(len(rc.connectors()["read_only_mcp_servers"]), rc.MAX_READ_ONLY_MCP_SERVERS)

    def test_the_native_panel_offers_no_claude_choice(self):
        native = Path(rc.__file__).resolve().parent / "native"
        self.assertFalse([p.name for p in native.glob("*.swift") if "claude" in p.read_text(encoding="utf-8").lower()])


class AssistantOnClaude(Isolated):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        (self.root / "data").mkdir()
        (self.root / "data/connectors.json").write_text(json.dumps({"schema": 1, "model_routes": {
            "listener": {"provider": "claude", "model": "sonnet"}, "work": {"provider": "claude", "model": "haiku"}},
            "read_only_mcp_servers": {"lookup": LOOKUP}}))
        self.store = AssistantStore(self.root / "store")

        def codex(**_options):
            raise AssertionError("Codex must not start when both lanes are on Claude")
        self.service = AssistantRuntime(self.store, self.root, output_root=self.root / "outputs", runtime_factory=codex,
                                        claude_factory=lambda **o: ClaudeAcpRuntime(command=[sys.executable, FAKE], **o))
        self.service._schedule_overview = lambda *a, **kw: None
        self.service.wait_batch_seconds = .03
        await self.service.bind("w", {"cache_id": "local-test"})
        await self.service.cmd_context("w", {"meeting_state": "recording", "segments": [
            {"id": "s1", "text": "预算下周定", "final": True, "revision": 1}]})

    async def asyncTearDown(self):
        await self.service.shutdown()
        self.store.close()
        await super().asyncTearDown()

    async def wait(self, predicate, seconds=10):
        for _ in range(int(seconds / .02)):
            if predicate():
                return
            await asyncio.sleep(.02)
        self.fail("condition not reached")

    async def test_a_request_runs_on_claude_and_its_meeting_tool_comes_back(self):
        await self.service.cmd_send("w", {"text": 'CALL meeting_search {"query": "预算"}'})
        requests = lambda: [r for r in self.store.tasks("w") if r["kind"] == "work" and r["lane"] == "request"]
        await self.wait(lambda: requests() and requests()[-1]["status"] == "completed")
        self.assertEqual(self.service.runtime.lanes, {"listener": "claude", "work": "claude"})
        self.assertEqual(self.service.runtime_message, "Claude Code 已连接")
        work = self.sessions()[-1]["meta"]["claudeCode"]["options"]
        self.assertEqual(work["model"], "haiku")
        self.assertIn("Bash", work["tools"])
        answer = [m["text"] for m in self.store.messages("w") if m["role"] == "assistant"][-1]
        self.assertIn("预算下周定", answer)
        self.assertIn("mcp__lookup__find", self.sessions()[-1]["tools"])

    async def test_a_request_can_look_a_name_up_in_the_owners_read_only_server(self):
        await self.service.cmd_send("w", {"text": 'CALL lookup:find {"name": "合成人物"}'})
        requests = lambda: [r for r in self.store.tasks("w") if r["kind"] == "work" and r["lane"] == "request"]
        await self.wait(lambda: requests() and requests()[-1]["status"] == "completed")
        answer = [m["text"] for m in self.store.messages("w") if m["role"] == "assistant"][-1]
        self.assertIn("found:合成人物", answer)

    async def test_listening_runs_on_claude_with_its_own_role(self):
        await self.service.cmd_proactive("w", {"enabled": True})
        await self.wait(lambda: any(s["meta"].get("systemPrompt") for s in self.sessions()))
        listener = next(s for s in self.sessions() if isinstance(s["meta"].get("systemPrompt"), str))
        self.assertIn("旁听", listener["meta"]["systemPrompt"])
        self.assertEqual(listener["meta"]["claudeCode"]["options"]["tools"], READ_TOOLS)
        self.assertEqual(listener["meta"]["claudeCode"]["options"]["model"], "sonnet")
        self.assertIn("mcp__zaichang__say", listener["tools"])
        self.assertIn("mcp__lookup__find", listener["tools"])


if __name__ == "__main__":
    unittest.main()
