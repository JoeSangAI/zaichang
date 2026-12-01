"""The archive snapshot carries the meeting's assistant conversation; isolated fixtures only."""
import json
import os
from pathlib import Path
import unittest
from unittest import mock

import meeting_context as mc
from assistant_runtime import AssistantStore
from tests import test_meeting_context_notes as notes_fixture

# 2026-11-30 10:00:00 Asia/Shanghai
NOON = 1796004000.0


class MeetingContextAssistantTests(unittest.TestCase):
    def setUp(self):
        self.base = notes_fixture.MeetingContextNotesTests()
        self.base.setUp()
        self.addCleanup(self.base.doCleanups)
        self.root = self.base.db.resolve().parent.parent
        self.store = None

    def tearDown(self):
        if self.store is not None:
            self.store.db.close()

    def open_store(self):
        self.store = AssistantStore(self.root / "Assistant")
        db = self.store.db
        db.execute("INSERT INTO workspace(id,session_id,updated) VALUES('w1','s-live',0)")
        db.execute("INSERT INTO workspace(id,session_id,updated) VALUES('w2','another',0)")
        for task, workspace, kind, origin in [("chat", "w1", "chat", "user"), ("ask", "w1", "work", "user"),
                                              ("scout", "w1", "work", "proactive"), ("ov", "w1", "overview", "user"),
                                              ("other", "w2", "work", "user")]:
            db.execute("INSERT INTO task(id,workspace_id,title,origin,status,created,updated,kind) "
                       "VALUES(?,?,?,?,'completed',0,0,?)", (task, workspace, task, origin, kind))
        return db

    def message(self, id, task, role, text, *, origin="user", status="completed", at=NOON):
        self.store.db.execute("INSERT INTO message VALUES(?,?,?,?,?,?,?,?)",
                              (id, task, role, text, status, origin, at, at))

    def snapshot(self):
        return self.base.snapshot()

    def test_no_assistant_database_keeps_snapshot_unchanged(self):
        before = self.snapshot()
        self.assertNotIn("assistant", before)
        self.open_store()
        self.message("other-q", "other", "user", "别的会议")
        self.message("overview", "ov", "user", "概览提示词")
        self.assertEqual(before, self.snapshot())

    def test_conversation_in_order_with_roles_origins_and_shanghai_clock(self):
        self.open_store()
        self.message("q1", "ask", "user", "GEO 主讲是蔡某，归档时改一下", at=NOON + 60)
        self.message("a1", "ask", "assistant", "收到，已记下。", at=NOON + 90)
        self.message("say1", "chat", "assistant", "刚才的 77% 需要看统计口径。", origin="say", at=NOON + 30)
        self.message("p1", "scout", "assistant", "核对结果：返现条款在第 3 页。", origin="proactive", at=NOON + 120)
        self.message("partial", "ask", "assistant", "半截回答", status="streaming", at=NOON + 130)
        self.message("failed", "ask", "assistant", "失败", status="failed", at=NOON + 140)
        self.message("blank", "ask", "user", "   ", at=NOON + 150)
        with mock.patch.object(mc, "assistant_name", return_value="小满"):
            snap = self.snapshot()
        self.assertEqual(snap["assistant_name"], "小满")
        self.assertEqual([m["id"] for m in snap["assistant"]], ["say1", "q1", "a1", "p1"])
        self.assertEqual(snap["assistant"][1], {
            "id": "q1", "role": "user", "origin": "user", "at": "2026-11-30T10:01:00+08:00",
            "clock_text": "10:01:00", "text": "GEO 主讲是蔡某，归档时改一下"})
        self.assertEqual([m["origin"] for m in snap["assistant"]], ["say", "user", "user", "proactive"])

    def test_assistant_history_is_read_only_and_symlink_rejected(self):
        self.open_store()
        self.message("q1", "ask", "user", "问题")
        path = self.root / "Assistant/assistant.sqlite3"
        before = path.read_bytes()
        self.snapshot()
        self.assertEqual(before, path.read_bytes())
        self.store.db.close()
        self.store = None
        moved = self.root / "elsewhere.sqlite3"
        for suffix in ("", "-wal", "-shm"):
            if Path(str(path) + suffix).exists():
                os.replace(Path(str(path) + suffix), Path(str(moved) + suffix))
        path.symlink_to(moved)
        with self.assertRaisesRegex(mc.ContextError, "database_path_rejected"):
            self.snapshot()

    def test_oversized_message_is_an_error_not_a_silent_truncation(self):
        self.open_store()
        self.message("big", "ask", "assistant", "长" * (mc.MAX_ASSISTANT_MESSAGE_CHARS + 1))
        with self.assertRaisesRegex(mc.ContextError, "invalid_assistant_message"):
            self.snapshot()

    def test_conversation_tools_never_expose_assistant_history(self):
        self.open_store()
        self.message("q1", "ask", "user", "只在归档里出现的问题")
        reader = mc.Reader(self.base.db)
        try:
            for result in (reader.read("s-live"), reader.search("s-live", "问题"), reader.changes("s-live", 0)):
                self.assertNotIn("只在归档里出现的问题", json.dumps(result, ensure_ascii=False))
        finally:
            reader.close()


if __name__ == "__main__":
    unittest.main()
