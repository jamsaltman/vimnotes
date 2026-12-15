"""Native buffers and real files behind the desk index."""

import tempfile
import unittest
from pathlib import Path

from desk_engine import EmbeddedEditor


class IndexTests(unittest.TestCase):
    def setUp(self):
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        self.root = Path(root.name)
        self.editor = EmbeddedEditor(self.root)
        self.addCleanup(self.editor.close)
        (self.root / "Draft.md").write_text("A first line\n日本語 and a phrase\nThree\n")
        self.editor.focus("draft", "Draft.md")

    def test_late_resize_does_not_undo_new_input(self):
        e = self.editor
        e.keys("G0wi")
        e.until(e.mode, "i")
        position = e.call("nvim_win_get_cursor", 0)
        self.assertGreater(position[0], 1)
        e.lua("Desk.didResizeView(...)", "draft")
        self.assertEqual(e.call("nvim_win_get_cursor", 0), position)

    def test_jump_to_utf8_result_and_repeat_in_same_view(self):
        e = self.editor
        e.keys("Ai")
        e.until(e.mode, "i")
        for row, col in [(2, len("日本語 and a ".encode())), (3, 0)]:
            e.lua("return Desk.focus(...)", "draft", "Draft.md", {}, False, True, False, 55, {"row": row, "column": col})
            e.until(e.mode, "n")
            e.until(lambda: e.call("nvim_win_get_cursor", 0), [row, col])

    def test_update_closed_task_without_leaving_sentence_or_touching_other_lines(self):
        e = self.editor
        path = self.root / "Tasks.md"
        text = "  - [ ] Ask Ren"
        path.write_text("# A list\n" + text + "\n")
        e.keys("0wi")
        e.until(e.mode, "i")
        before = e.call("nvim_win_get_cursor", 0)
        result = e.lua("return Desk.toggleTask(...)", "", "Tasks.md", 2, text)
        self.assertEqual(result, "  - [x] Ask Ren")
        self.assertEqual(path.read_text(), "# A list\n  - [x] Ask Ren\n")
        self.assertEqual(e.mode(), "i")
        self.assertEqual(e.call("nvim_win_get_cursor", 0), before)
        self.assertEqual(e.lua("return Desk.snapshot().id"), "draft")
        with self.assertRaisesRegex(RuntimeError, "changed"):
            e.lua("return Desk.toggleTask(...)", "", "Tasks.md", 2, text)

    def test_live_edits_task_capture_toggle_and_undo(self):
        e = self.editor
        e.lua("return Desk.focus(...)", "task", "", {}, True, False, False, 33, {"task": True})
        e.until(e.mode, "i")
        e.keys("Record the rain")
        e.until(e.lines, ["- [ ] Record the rain"])
        self.assertEqual(e.lua("return Desk.liveEdits()[1].lines[1]"), "- [ ] Record the rain")
        e.keys("<Esc> x")
        e.until(e.lines, ["- [x] Record the rain"])
        e.keys("u")
        e.until(e.lines, ["- [ ] Record the rain"])
        e.focus("draft", "Draft.md")
        self.assertEqual((self.root / "notes/record-the-rain.md").read_text(), "- [ ] Record the rain\n")

    def test_empty_capture_does_not_create_an_empty_task(self):
        e = self.editor
        e.lua("return Desk.focus(...)", "task", "", {}, True, False, False, 33, {"task": True})
        e.until(e.mode, "i")
        e.focus("draft", "Draft.md")
        self.assertFalse((self.root / "notes").exists())

    def test_day_is_idempotent_and_preserves_existing_files(self):
        e = self.editor
        result = e.lua("return Desk.daily(...)", "2026-12-13")
        self.assertTrue(result["created"])
        path = self.root / result["path"]
        path.write_text("existing\n")
        second = e.lua("return Desk.daily(...)", "2026-12-13")
        self.assertFalse(second["created"])
        self.assertEqual(path.read_text(), "existing\n")

    def test_jot_origin_follows_edits_and_preserves_the_byte_column(self):
        e = self.editor
        e.call("nvim_win_set_cursor", 0, [2, 10])
        e.lua("return Desk.focus(...)", "aside", "", {}, True, False, False, 33, {"jot": True})
        source = e.event("source")
        self.assertEqual(source["quote"], "日本語 and a phrase")
        self.assertEqual(source["column"], 10)
        e.keys("Check this passage<Esc>")
        e.until(e.mode, "n")
        e.focus("draft", "Draft.md")
        e.keys("ggOAdded line<Esc>")
        e.until(lambda: len(e.lines()), 4)
        e.focus("aside", "notes/check-this-passage.md")
        e.lua("return Desk.focus(...)", "draft", "Draft.md", {}, False, True, False, 55,
              {"jotID": "aside", "quote": source["quote"], "row": 2, "column": 10})
        self.assertEqual(e.call("nvim_win_get_cursor", 0), [3, 10])
        # A restored desk has the quote but no live extmark yet.
        e.lua("return Desk.focus(...)", "draft", "Draft.md", {}, False, True, False, 55,
              {"jotID": "restored", "quote": source["quote"], "row": 2, "column": 10})
        self.assertEqual(e.call("nvim_win_get_cursor", 0), [3, 10])

    def test_task_change_rejects_an_external_edit_even_when_label_is_unchanged(self):
        path = self.root / "Other.md"
        path.write_text("- [ ] Film\nA\n")
        e = self.editor
        e.focus("other", "Other.md")
        e.focus("draft", "Draft.md")
        path.write_text("- [ ] Film\nChanged elsewhere\n")
        with self.assertRaisesRegex(RuntimeError, "changed on disk"):
            e.lua("return Desk.toggleTask(...)", "other", "Other.md", 1, "- [ ] Film")
        self.assertEqual(path.read_text(), "- [ ] Film\nChanged elsewhere\n")

    def test_task_like_text_in_examples_is_not_modified(self):
        path = self.root / "Code.md"
        path.write_text("```md\n- [ ] sample\n```\n")
        with self.assertRaisesRegex(RuntimeError, "changed"):
            self.editor.lua("return Desk.toggleTask(...)", "", "Code.md", 2, "- [ ] sample")
        self.assertEqual(path.read_text(), "```md\n- [ ] sample\n```\n")


if __name__ == "__main__":
    unittest.main(verbosity=2)
