"""Native Vim marks and the marked passage shown on a desk."""

import tempfile
import unittest
from pathlib import Path

from desk_engine import EmbeddedEditor


class VimMarkTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        (self.root / "first.md").write_text("Opening\n  Café 日本 now\nAnother thought\n")
        (self.root / "second.md").write_text("Next idea\nQuestion\n")
        self.editor = EmbeddedEditor(self.root)
        self.addCleanup(self.editor.close)
        self.editor.focus("one", "first.md")

    def snapshot(self):
        return self.editor.lua("return Desk.snapshot()")

    def wait_feature(self, name):
        self.editor.until(lambda: self.snapshot().get("featuredMark"), name)
        return self.snapshot()

    def wait_for_published(self, ids, mark, line):
        def published():
            self.editor.call("nvim_get_mode")  # Service pending notifications without requesting a new snapshot.
            return {event["id"] for name, event in self.editor.events if name == "snapshot"
                    and event.get("featuredMark") == mark and event.get("markedLine") == line}

        self.editor.until(published, set(ids))

    def test_mark_publishes_without_typing_or_moving_and_reselects_existing_mark(self):
        e = self.editor
        # Drain the initial focus snapshot. Each mark below is set on the same character.
        e.event("snapshot")
        for key in ["z", "a", "z"]:
            e.events.clear()
            e.keys("m" + key)
            self.wait_for_published(["one"], key, "Opening")
        self.assertEqual(self.snapshot()["marks"], {"a": [1, 0], "z": [1, 0]})
        self.assertEqual(e.lines(), ["Opening", "  Café 日本 now", "Another thought"])

    def test_linewise_and_exact_jumps_remain_native_with_unicode_byte_columns(self):
        e = self.editor
        e.keys("2G0f本ma")
        column = len("  Café 日".encode())
        self.assertEqual(self.wait_feature("a")["marks"]["a"], [2, column])
        e.keys("G$'a")
        e.until(lambda: e.call("nvim_win_get_cursor", 0), [2, 2])
        e.keys("G$`a")
        e.until(lambda: e.call("nvim_win_get_cursor", 0), [2, column])
        e.keys("mb")
        self.wait_feature("b")
        e.keys("mA")
        e.until(lambda: e.lua("return vim.fn.getpos(\"'A\")[2]"), 2)
        self.assertEqual(self.snapshot()["featuredMark"], "b")
        self.assertNotIn("A", self.snapshot()["marks"])

    def test_recorded_mark_command_still_replays_in_a_macro(self):
        e = self.editor
        e.keys("gg0qqmzqjma")
        self.wait_feature("a")
        e.keys("@q")
        self.assertEqual(self.wait_feature("z")["marks"]["z"], [2, 0])
        self.assertEqual(e.lua("return vim.fn.getreg('q')"), "mz")

    def test_marks_follow_edits_and_can_be_deleted_by_vim(self):
        e = self.editor
        e.keys("ggma2Gmb")
        self.wait_feature("b")
        e.keys("ggOHeading<Esc>")
        e.until(lambda: self.snapshot()["marks"]["b"], [3, 0])
        self.assertEqual(self.snapshot()["markedLine"], "  Café 日本 now")
        e.keys("3Gdd")
        self.assertEqual(self.wait_feature("a")["markedLine"], "Opening")
        self.assertNotIn("b", self.snapshot()["marks"])
        e.keys(":delmarks a<CR>")
        self.wait_feature(None)
        self.assertFalse(self.snapshot().get("marks"))
        self.assertFalse(self.snapshot().get("markedLine"))

    def test_shared_buffer_views_receive_marks_and_other_files_do_not(self):
        e = self.editor
        e.focus("duplicate", "first.md")
        e.keys("3G0mc")
        self.wait_for_published(["duplicate", "one"], "c", "Another thought")
        other = e.focus("other", "second.md")
        self.assertFalse(other.get("marks"))
        e.keys("2Gmc")
        self.assertEqual(self.wait_feature("c")["markedLine"], "Question")
        returned = e.focus("one", "first.md")
        self.assertEqual(returned["marks"]["c"], [3, 0])
        self.assertEqual(returned["markedLine"], "Another thought")

    def test_snapshot_reopens_native_marks_and_remembers_featured_mark(self):
        e = self.editor
        e.keys("G$ma2G0f本mzgg")
        self.wait_feature("z")
        saved = e.lua("return Desk.flush()")
        restarted = EmbeddedEditor(self.root)
        self.addCleanup(restarted.close)
        restored = restarted.focus("one", "first.md", restore=saved)
        self.assertEqual(restored["marks"], saved["marks"])
        self.assertEqual(restored["featuredMark"], "z")
        restarted.keys("`z")
        restarted.until(lambda: restarted.call("nvim_win_get_cursor", 0), saved["marks"]["z"])
        restarted.keys("'a")
        restarted.until(lambda: restarted.call("nvim_win_get_cursor", 0), [3, 0])

    def test_reopening_preserves_feature_order_when_the_latest_is_deleted(self):
        e = self.editor
        e.keys("ggmz2Gmc3Gma")
        self.wait_feature("a")
        saved = e.lua("return Desk.flush()")
        restarted = EmbeddedEditor(self.root)
        self.addCleanup(restarted.close)
        restarted.focus("one", "first.md", restore=saved)
        restarted.keys(":delmarks a<CR>")
        restarted.until(lambda: restarted.lua("return Desk.snapshot().featuredMark"), "c")
        restarted.keys(":delmarks c<CR>")
        restarted.until(lambda: restarted.lua("return Desk.snapshot().featuredMark"), "z")

    def test_restoring_stale_duplicate_cannot_resurrect_a_deleted_mark(self):
        e = self.editor
        e.keys("2Gma")
        self.wait_feature("a")
        prior = e.lua("return Desk.flush()")
        e.keys(":delmarks a<CR>")
        self.wait_feature(None)
        copy = e.lua("return Desk.restore(...)", "copy", "first.md", prior)
        self.assertFalse(copy.get("marks"))
        self.assertEqual(e.call("nvim_buf_get_mark", 0, "a"), [0, 0])

    def test_map_selection_jumps_to_feature_without_changing_ordinary_focus(self):
        e = self.editor
        e.keys("2G0f本maG0")
        mark = self.wait_feature("a")["marks"]["a"]
        e.focus("other", "second.md")
        self.assertEqual(e.focus("one", "first.md")["line"], 3)
        e.focus("other", "second.md")
        e.lua("return Desk.focus(...)", "one", "first.md", {}, False, True, True)
        self.assertEqual(e.call("nvim_win_get_cursor", 0), mark)
        e.keys("G0i")
        e.until(e.mode, "i")
        e.lua("return Desk.focus(...)", "one", "first.md", {}, False, True, True)
        e.until(e.mode, "n")
        self.assertEqual(e.call("nvim_win_get_cursor", 0), mark)
        e.keys("h")
        expected = [2, len("  Café ".encode())]
        e.until(lambda: e.call("nvim_win_get_cursor", 0), expected)
        self.assertEqual(e.lines()[1], "  Café 日本 now")

    def test_reloading_external_edits_keeps_only_marks_on_unchanged_passages(self):
        e = self.editor
        e.keys("gg$ma2G0f本mb")
        saved = self.wait_feature("b")
        source = self.root / "first.md"
        source.write_text("Opening\nReplacement section from Git\nAnother thought\n")
        e.lua("Desk.checktime()")
        self.assertEqual(e.lines()[1], "Replacement section from Git")
        fresh = self.snapshot()
        self.assertEqual(fresh["marks"], {"a": saved["marks"]["a"]})
        self.assertEqual(fresh["featuredMark"], "a")
        self.assertEqual(fresh["markedLine"], "Opening")
        self.assertEqual(e.call("nvim_buf_get_mark", 0, "b"), [0, 0])

    def test_closed_file_replaced_externally_drops_stale_marks(self):
        e = self.editor
        e.keys("2Gma")
        self.wait_feature("a")
        saved = e.lua("return Desk.flush()")
        self.assertTrue(saved.get("markFileStamp"))
        (self.root / "first.md").write_text("Entirely different\nReplacement section\n")
        restarted = EmbeddedEditor(self.root)
        self.addCleanup(restarted.close)
        snapshot = restarted.lua("return Desk.restore(...)", "old", "first.md", saved)
        self.assertFalse(snapshot.get("featuredMark"))
        self.assertFalse(snapshot.get("marks"))

    def test_out_of_range_saved_mark_cannot_jump_to_a_different_passage(self):
        e = self.editor
        e.keys("ma")
        self.wait_feature("a")
        stale = e.lua("return Desk.flush()")
        stale["marks"]["a"] = [100, 0]
        restarted = EmbeddedEditor(self.root)
        self.addCleanup(restarted.close)
        restored = restarted.lua("return Desk.restore(...)", "old", "first.md", stale)
        self.assertFalse(restored.get("featuredMark"))
        self.assertFalse(restored.get("marks"))


if __name__ == "__main__":
    unittest.main(verbosity=2)
