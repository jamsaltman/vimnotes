"""Exercise real Neovim swap-file contention between two isolated desks."""
import tempfile
import unittest
from pathlib import Path

from desk_engine import EmbeddedEditor


class SwapConflictTests(unittest.TestCase):
    def test_conflicting_file_stays_closed_and_original_note_remains_editable(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            shared = root / "shared.md"
            shared.write_text("original\n")
            (root / "mine.md").write_text("mine\n")
            owner = EmbeddedEditor(root, swap=True)
            contender = EmbeddedEditor(root, swap=True)
            try:
                owner.focus("shared", "shared.md")
                owner.keys("A unsaved")
                owner.until(owner.lines, ["original unsaved"])
                owner.lua("vim.cmd.preserve()")
                swap = Path(owner.lua("return vim.fn.swapname(vim.api.nvim_get_current_buf())"))
                self.assertTrue(swap.is_file())
                contender.focus("mine", "mine.md")
                contender.keys("A before")
                contender.until(contender.lines, ["mine before"])

                contender.call("nvim_ui_try_resize", 55, 2)
                # Two rows are typical for a jot; E325 is long enough to open
                # Neovim's interactive pager during the load itself.
                for expected_mode in ["i", "n"]:
                    if expected_mode == "n":
                        contender.keys("<Esc>")
                        contender.until(contender.mode, "n")
                    with self.assertRaisesRegex(RuntimeError, "E325|[Ss]wap"):
                        contender.focus("shared", "shared.md")
                    self.assertEqual(contender.call("nvim_get_mode"), {"mode": expected_mode, "blocking": False})
                    self.assertEqual(contender.lua("return vim.fn.bufloaded('shared.md')"), 0)
                    self.assertEqual(Path(contender.lua("return vim.api.nvim_buf_get_name(0)")).name, "mine.md")
                    self.assertEqual(contender.lines(), ["mine before"])
                    self.assertEqual(owner.lines(), ["original unsaved"])
                    self.assertTrue(swap.is_file())
                    self.assertFalse(swap.with_suffix(".swo").exists())
                    self.assertTrue(contender.lua("return vim.o.more"))
                contender.keys("A after<Esc>")
                contender.until(contender.lines, ["mine before after"])
                owner.lua("return Desk.flush()")
                owner.lua("vim.schedule(function() vim.cmd('qall!') end)")
                self.assertEqual(owner.process.wait(timeout=3), 0)
                self.assertFalse(swap.exists())
                self.assertEqual(contender.focus("shared", "shared.md")["path"], "shared.md")
                self.assertEqual(contender.lines(), ["original unsaved"])
                self.assertEqual(shared.read_text(), "original unsaved\n")
            finally:
                owner.close()
                contender.close()


if __name__ == "__main__":
    unittest.main(verbosity=2)
