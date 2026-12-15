"""File management through the live Neovim desk, using a disposable workspace."""

import tempfile
import unittest
from pathlib import Path

from desk_engine import EmbeddedEditor


class NoteFileActionsTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.editor = EmbeddedEditor(self.root)
        self.addCleanup(self.editor.close)

    def note(self, path, text):
        file = self.root / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text)
        return file

    def rename(self, id_, basename):
        return self.editor.lua("return Desk.rename(...)", id_, basename)

    def prepare_trash(self, id_):
        return self.editor.lua("return Desk.prepareTrash(...)", id_)

    def did_trash(self, id_, path):
        return self.editor.lua("return Desk.didTrash(...)", id_, path)

    def test_rename_keeps_both_views_of_a_dirty_buffer(self):
        source = self.note("writing/First.md", "idea\n")
        self.editor.focus("left", "writing/First.md")
        self.editor.focus("right", "writing/First.md")
        original_buffer = self.editor.call("nvim_get_current_buf")
        self.editor.keys("A today<Esc>")
        self.editor.until(self.editor.lines, ["idea today"])

        renamed = self.rename("right", "Next draft.md")
        self.assertEqual(renamed["path"], "writing/Next draft.md")
        destination = self.root / renamed["path"]
        self.assertFalse(source.exists())
        self.assertEqual(destination.read_text(), "idea today\n")
        for id_ in ("left", "right"):
            snapshot = self.editor.focus(id_, renamed["path"])
            self.assertEqual(snapshot["path"], renamed["path"])
            self.assertEqual(self.editor.call("nvim_get_current_buf"), original_buffer)
        self.editor.keys("A!<Esc>")
        self.editor.until(self.editor.lines, ["idea today!"])
        self.editor.lua("Desk.flush()")
        self.assertEqual(destination.read_text(), "idea today!\n")
        self.assertFalse(source.exists())

    def test_rename_can_repair_only_open_topic_headings(self):
        parent = self.note("index.md", "# Chapter\n\n```md\n# [Chapter](notes/chapter.md)\n```\n")
        other = self.note("closed.md", "# [Chapter](notes/chapter.md)\n")
        e = self.editor
        e.focus("parent", "index.md")
        e.keys("<CR>")
        original = e.event("open")["path"]
        e.focus("child", original)
        e.keys("<Esc>")
        e.until(e.mode, "n")
        renamed = e.lua("return Desk.rename(...)", "child", "New name", True)
        self.assertNotIn("linkWarning", renamed)
        self.assertEqual(parent.read_text(), "# [Chapter](notes/New%20name.md)\n\n```md\n# [Chapter](notes/chapter.md)\n```\n")
        self.assertEqual(other.read_text(), "# [Chapter](notes/chapter.md)\n")
        e.focus("parent", "index.md")
        e.keys("gg<CR>")
        self.assertEqual(e.event("open")["path"], renamed["path"])

    def test_rename_refuses_to_edit_an_externally_changed_parent(self):
        parent = self.note("index.md", "# [Draft](draft.md)\n")
        child = self.note("draft.md", "Original\n")
        e = self.editor
        e.focus("parent", "index.md")
        e.focus("child", "draft.md")
        parent.write_text("New version elsewhere\n")
        with self.assertRaisesRegex(RuntimeError, "changed on disk"):
            e.lua("return Desk.rename(...)", "child", "Revised", True)
        self.assertEqual(parent.read_text(), "New version elsewhere\n")
        self.assertEqual(child.read_text(), "Original\n")

    def test_case_only_rename_preserves_the_first_undo(self):
        self.note("meeting.md", "Hello\n")
        self.editor.focus("meeting", "meeting.md")
        self.editor.keys("A edited<Esc>")
        self.editor.until(self.editor.lines, ["Hello edited"])
        self.assertEqual(self.rename("meeting", "Meeting.md")["path"], "Meeting.md")
        self.assertEqual([file.name for file in self.root.glob("*.md")], ["Meeting.md"])
        self.editor.keys("u")
        self.editor.until(self.editor.lines, ["Hello"])
        self.editor.lua("Desk.flush()")
        self.assertEqual((self.root / "Meeting.md").read_text(), "Hello\n")

    def test_name_an_empty_jot_then_keep_writing(self):
        self.editor.focus("jot", insert=True)
        renamed = self.rename("jot", "読みもの.md")
        self.assertEqual(renamed["path"], "notes/読みもの.md")
        destination = self.root / renamed["path"]
        self.assertTrue(destination.exists())
        self.assertEqual(destination.read_text().strip(), "")
        self.editor.keys("<Esc>iabc<Esc>")
        self.editor.until(self.editor.lines, ["abc"])
        self.editor.lua("Desk.flush()")
        self.assertEqual(destination.read_text(), "abc\n")
        self.assertEqual(list(destination.parent.iterdir()), [destination])

    def test_name_an_unsaved_jot_without_leaving_a_slug_file(self):
        self.editor.focus("jot", insert=True)
        self.editor.keys("Catch this thought<Esc>")
        self.editor.until(self.editor.lines, ["Catch this thought"])
        renamed = self.rename("jot", "Tomorrow.md")
        self.assertEqual(renamed["path"], "notes/Tomorrow.md")
        destination = self.root / renamed["path"]
        self.assertEqual(destination.read_text(), "Catch this thought\n")
        self.assertEqual(list(destination.parent.iterdir()), [destination])

    def test_rename_preserves_exact_bytes_and_file_metadata(self):
        source = self.root / "original.md"
        content = b"A note with no trailing newline"
        source.write_bytes(content)
        old = source.stat()
        self.editor.focus("one", "original.md")
        self.rename("one", "renamed.md")
        destination = self.root / "renamed.md"
        self.assertEqual(destination.read_bytes(), content)
        self.assertEqual(destination.stat().st_ino, old.st_ino)
        self.assertEqual(destination.stat().st_mtime_ns, old.st_mtime_ns)

    def test_collision_and_invalid_names_preserve_files(self):
        source = self.note("notes/Source.md", "source\n")
        destination = self.note("notes/Taken.md", "keep me\n")
        self.editor.focus("jot", "notes/Source.md")
        for name in ("Taken.md", "../Escape.md", "slash/path.md", "", "."):
            with self.subTest(name=name), self.assertRaises(RuntimeError):
                self.rename("jot", name)
            self.assertEqual(self.editor.lua("return Desk.snapshot().path"), "notes/Source.md")
            self.assertEqual(source.read_text(), "source\n")
            self.assertEqual(destination.read_text(), "keep me\n")
        self.assertFalse((self.root / "Escape.md").exists())

    def test_collision_with_dangling_symlink_preserves_link(self):
        self.note("jot.md", "source\n")
        destination = self.root / "taken.md"
        destination.symlink_to("absent.md")
        self.editor.focus("jot", "jot.md")
        with self.assertRaises(RuntimeError):
            self.rename("jot", "taken.md")
        self.assertTrue(destination.is_symlink())
        self.assertEqual((self.root / "jot.md").read_text(), "source\n")

    def test_external_edits_survive_rename_and_trash_conflicts(self):
        source = self.note("Original.md", "original\n")
        self.editor.focus("source", "Original.md")
        self.editor.keys("A local<Esc>")
        self.editor.until(self.editor.lines, ["original local"])
        source.write_text("external version\n")
        with self.assertRaises(RuntimeError):
            self.rename("source", "Other.md")
        with self.assertRaises(RuntimeError):
            self.prepare_trash("source")
        self.assertEqual(source.read_text(), "external version\n")
        self.assertFalse((self.root / "Other.md").exists())
        self.assertEqual(self.editor.lines(), ["original local"])

    def test_trash_closes_all_shared_views_without_recreating_the_file(self):
        source = self.note("aside.md", "aside\n")
        survivor = self.note("main.md", "main\n")
        self.editor.focus("main", "main.md")
        self.editor.focus("one", "aside.md")
        self.editor.focus("two", "aside.md")
        self.editor.keys("A!<Esc>")
        self.editor.until(self.editor.lines, ["aside!"])
        prepared = self.prepare_trash("two")
        self.assertEqual(prepared["path"], "aside.md")
        self.assertEqual(source.read_text(), "aside!\n")

        # Host-side successful Trash move, confined to this disposable fixture.
        trash = self.root / ".test-trash"
        trash.mkdir()
        source.rename(trash / source.name)
        removed = self.did_trash("two", prepared["path"])
        self.assertEqual(set(removed), {"one", "two"})
        self.editor.focus("main", "main.md")
        self.editor.lua("Desk.flush()")
        self.assertFalse(source.exists())
        self.assertEqual((trash / source.name).read_text(), "aside!\n")
        self.assertEqual(survivor.read_text(), "main\n")

    def test_trash_prepare_leaves_file_available_if_host_move_fails(self):
        source = self.note("original.md", "original\n")
        self.editor.focus("source", "original.md")
        self.assertEqual(self.prepare_trash("source")["path"], "original.md")
        # A failed host operation never calls didTrash.
        self.editor.keys("A kept<Esc>")
        self.editor.until(self.editor.lines, ["original kept"])
        self.editor.lua("Desk.flush()")
        self.assertEqual(source.read_text(), "original kept\n")

    def test_trash_unwritten_empty_jot_needs_no_disk_file(self):
        self.note("main.md", "main\n")
        self.editor.focus("main", "main.md")
        self.editor.focus("empty", insert=True)
        prepared = self.prepare_trash("empty")
        self.assertEqual(prepared["path"], "")
        self.assertEqual(self.did_trash("empty", ""), ["empty"])
        self.editor.focus("main", "main.md")
        self.editor.lua("Desk.flush()")
        self.assertEqual(list(self.root.glob("notes/*.md")), [])


if __name__ == "__main__":
    unittest.main(verbosity=2)
