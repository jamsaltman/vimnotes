"""Exercise the app's Lua interface in a real, embedded Neovim.

Run: NVIM=/path/to/nvim python3 Tests/Integration/desk_engine.py
"""

import os
import queue
import re
import shutil
import subprocess
import tempfile
import threading
import time
import unittest
from pathlib import Path

try:
    import msgpack
except ImportError:
    # macOS developer tools ship pip with its own copy of MessagePack.
    from pip._vendor import msgpack


ROOT = Path(__file__).resolve().parents[2]
DESK = ROOT / "Sources/Vimnotes/Resources/desk.lua"


class EmbeddedEditor:
    def __init__(self, workspace, *, swap=False):
        vendor = ROOT / ".build/vendor"
        executable = (os.environ.get("NVIM")
                      or next(vendor.glob("nvim-*-macos-*/bin/nvim"), None)
                      or shutil.which("nvim"))
        if not executable:
            raise RuntimeError("Set NVIM to the bundled Neovim executable")
        environment = os.environ.copy()
        for key in ["XDG_STATE_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME", "XDG_CONFIG_HOME"]:
            environment[key] = str(Path(workspace) / ".test-state" / key.lower())
        self.process = subprocess.Popen(
            [Path(executable).resolve(), "--embed", "--clean", *([] if swap else ["-n"]), "-i", "NONE"],
            cwd=workspace, env=environment, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, bufsize=0,
        )
        self.messages = queue.Queue()
        self.events = []
        self.sequence = 0
        self.reader = threading.Thread(target=self._read, daemon=True)
        self.reader.start()
        try:
            self.call("nvim_ui_attach", 80, 24, {"rgb": True, "ext_linegrid": True})
            self.lua(DESK.read_text())
        except BaseException:
            self.close()
            raise

    def _read(self):
        decoder = msgpack.Unpacker(raw=False, strict_map_key=False)
        try:
            while chunk := self.process.stdout.read(16384):
                decoder.feed(chunk)
                for packet in decoder:
                    self.messages.put(packet)
        finally:
            self.messages.put(None)

    def call(self, method, *args):
        self.sequence += 1
        request = [0, self.sequence, method, args]
        self.process.stdin.write(msgpack.packb(request, use_bin_type=True))
        deadline = time.monotonic() + 4
        while time.monotonic() < deadline:
            packet = self.messages.get(timeout=max(0.01, deadline - time.monotonic()))
            if packet is None:
                raise RuntimeError("Neovim exited during " + method)
            if packet[0] == 2:
                if packet[1] == "desk":
                    self.events.append(packet[2])
                continue
            kind, sequence, error, result = packet
            assert (kind, sequence) == (1, self.sequence), packet
            if error is not None:
                raise RuntimeError(str(error))
            return result
        raise TimeoutError(method)

    def lua(self, source, *args):
        return self.call("nvim_exec_lua", source, args)

    def focus(self, id_, path="", restore=None, insert=False):
        return self.lua("return Desk.focus(...)", id_, path, restore or {}, insert)

    def keys(self, keys):
        self.call("nvim_input", keys)

    def until(self, probe, expected, timeout=2):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            actual = probe()
            if actual == expected:
                return
            time.sleep(0.005)
        raise AssertionError(f"Expected {expected!r}, got {actual!r}")

    def event(self, name):
        deadline = time.monotonic() + 2
        while time.monotonic() < deadline:
            self.call("nvim_get_mode")
            for idx, event in enumerate(self.events):
                if event[0] == name:
                    return self.events.pop(idx)[1]
            time.sleep(0.005)
        raise AssertionError(f"Missing {name} notification")

    def mode(self):
        return self.call("nvim_get_mode")["mode"]

    def lines(self):
        return self.call("nvim_buf_get_lines", 0, 0, -1, False)

    def close(self):
        self.process.terminate()
        try:
            self.process.wait(timeout=1)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait()
        self.reader.join(timeout=1)
        self.process.stdin.close()
        self.process.stdout.close()
        self.process.stderr.close()


class DeskIntegrationTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.workspace = Path(directory.name)
        self.editor = EmbeddedEditor(self.workspace)
        self.addCleanup(self.editor.close)

    def note(self, name, text):
        result = self.workspace / name
        result.parent.mkdir(parents=True, exist_ok=True)
        result.write_text(text)
        return result

    def test_mid_sentence_jot_restores_insert_caret_and_writes_files(self):
        note = self.note("Main.md", "café日本 tea\n")
        e = self.editor
        e.focus("main", "Main.md")
        e.keys("gg05liX")
        e.until(e.lines, ["café日X本 tea"])
        position = e.call("nvim_win_get_cursor", 0)
        e.focus("jot", insert=True)
        e.until(e.mode, "i")
        e.keys("Which Mac did Maya use?")
        e.until(e.lines, ["Which Mac did Maya use?"])
        e.focus("main", "Main.md")
        e.until(e.mode, "i")
        self.assertEqual(e.call("nvim_win_get_cursor", 0), position)
        e.keys("Y<Esc>")
        e.until(e.lines, ["café日XY本 tea"])
        e.lua("return Desk.flush()")
        self.assertEqual(note.read_text(), "café日XY本 tea\n")
        files = list((self.workspace / "notes").glob("*.md"))
        self.assertEqual(len(files), 1)
        self.assertEqual(files[0].read_text(), "Which Mac did Maya use?\n")
        self.assertIn("maya", files[0].name.lower())

    def test_large_internal_whitespace_does_not_stall_the_editor(self):
        # A padded first line (pasted fixed-width data, for example) used to
        # backtrack in title extraction until the editor RPC timed out.
        first = "  #  Reading" + " " * 98304 + "日本  "
        note = self.note("table.md", first + "\nEnd\n")
        self.note("other.md", "Other\n")
        e = self.editor
        snapshot = e.focus("table", "table.md")
        self.assertEqual(snapshot["title"], "Reading" + " " * 153)
        e.keys("G0")
        e.until(lambda: e.call("nvim_win_get_cursor", 0), [2, 0])
        e.focus("other", "other.md")
        self.assertEqual(note.read_text(), first + "\nEnd\n")

    def test_unmodified_shared_views_only_publish_the_moving_cursor(self):
        self.note("shared.md", "line one\nline two\n")
        e = self.editor
        e.focus("active", "shared.md")
        for i in range(20):
            e.lua("return Desk.restore(...)", f"other-{i}", "shared.md", {})
        e.lua("return Desk.flush()")
        e.events.clear()
        e.keys("j")
        e.until(lambda: e.call("nvim_win_get_cursor", 0), [2, 0])
        def received_cursor():
            e.call("nvim_get_mode")
            return any(event == "snapshot" and p["id"] == "active" and p["line"] == 2
                       for event, p in e.events)
        e.until(received_cursor, True)
        self.assertEqual({payload["id"] for event, payload in e.events if event == "snapshot"}, {"active"})

        # A shared text edit still refreshes every linked card.
        e.events.clear()
        e.keys("A!<Esc>")
        e.until(lambda: e.lines()[1], "line two!")
        def received_all():
            e.call("nvim_get_mode")
            return len({p["id"] for event, p in e.events if event == "snapshot" and "line two!" in p["lines"]})
        e.until(received_all, 21)

    def test_end_of_line_exact_return_and_duplicate_titles(self):
        self.note("Main.md", "because…\n")
        e = self.editor
        e.focus("main", "Main.md")
        e.keys("A")
        e.until(e.mode, "i")
        for index, id_ in enumerate(["first", "second"], start=1):
            e.focus(id_, insert=True)
            e.until(e.mode, "i")
            e.keys("Remember this<Esc>:w<CR>")
            e.until(e.lines, ["Remember this"])
            e.until(lambda: len(list((self.workspace / "notes").glob("*.md"))), index)
            e.focus("main", "Main.md")
            e.until(e.mode, "i")
        e.keys(" yes<Esc>")
        e.until(e.lines, ["because… yes"])
        e.lua("return Desk.flush()")
        files = sorted((self.workspace / "notes").glob("*.md"))
        self.assertEqual(len(files), 2)
        self.assertTrue(all(f.read_text() == "Remember this\n" for f in files))

    def test_jot_returns_to_normal_mode_without_shifting_the_cursor(self):
        self.note("Main.md", "0123456789\n")
        e = self.editor
        e.focus("main", "Main.md")
        e.keys("6l")
        e.until(lambda: e.call("nvim_win_get_cursor", 0), [1, 6])
        e.focus("jot", insert=True)
        e.until(e.mode, "i")
        e.keys("parking this")
        e.until(e.lines, ["parking this"])
        e.focus("main", "Main.md")
        e.until(e.mode, "n")
        self.assertEqual(e.call("nvim_win_get_cursor", 0), [1, 6])

    def test_heading_link_navigation_and_standard_return(self):
        parent = self.note("project/Index.md", "# Latency experiments\nSome text\nThird line\n")
        e = self.editor
        e.focus("parent", "project/Index.md")
        e.keys("<CR>")
        child_path = e.event("open")["path"]
        self.assertTrue((self.workspace / child_path).is_file())
        e.focus("child", child_path)
        e.until(e.mode, "i")
        self.assertEqual(e.call("nvim_win_get_cursor", 0), [2, 0])
        e.keys("Test the first prototype.<Esc>")
        e.until(e.lines, ["# Latency experiments", "Test the first prototype."])
        e.focus("parent", "project/Index.md")
        e.lua("return Desk.flush()")
        heading = parent.read_text().splitlines()[0]
        match = re.search(r"\[Latency experiments\]\(([^)]+)\)", heading)
        self.assertIsNotNone(match, heading)
        self.assertEqual((parent.parent / match.group(1)).resolve(),
                         (self.workspace / child_path).resolve())
        e.keys("<CR>")
        self.assertEqual(e.event("open")["path"], child_path)
        e.keys("j0<CR>")
        e.until(lambda: e.call("nvim_win_get_cursor", 0)[0], 3)
        e.keys("<C-w>l")
        self.assertEqual(e.event("navigate")["direction"], "l")
        e.keys("<Space><Space>")
        e.event("overview")

    def test_real_vim_ops_register_macro_search_and_shared_buffer(self):
        self.note("List.md", "alpha beta\nbeta again\nthird\n")
        e = self.editor
        e.focus("first", "List.md")
        e.keys('gg0"ayw')
        e.until(lambda: e.lua("return vim.fn.getreg('a')"), "alpha ")
        e.keys("qzA!<Esc>jq@z")
        e.until(e.lines, ["alpha beta!", "beta again!", "third"])
        e.keys("u")
        e.until(e.lines, ["alpha beta!", "beta again", "third"])
        e.keys("/again<CR>")
        e.until(lambda: e.call("nvim_win_get_cursor", 0), [2, 5])
        buf = e.lua("return vim.api.nvim_get_current_buf()")
        e.focus("second", "List.md")
        self.assertEqual(e.lua("return vim.api.nvim_get_current_buf()"), buf)
        e.keys("gg0dw")
        e.until(e.lines, ["beta!", "beta again", "third"])
        e.focus("first", "List.md")
        self.assertEqual(e.call("nvim_win_get_cursor", 0), [2, 5])
        self.assertEqual(e.lines()[0], "beta!")

    def test_reopen_retains_cursor_and_viewport(self):
        self.note("Long.md", "".join(f"Line {i}\n" for i in range(100)))
        e = self.editor
        e.focus("long", "Long.md")
        e.keys("70Gzt3l")
        e.until(lambda: e.call("nvim_win_get_cursor", 0), [70, 3])
        previous = e.lua("return Desk.flush()")
        fresh = EmbeddedEditor(self.workspace)
        self.addCleanup(fresh.close)
        fresh.focus("long", "Long.md", restore=previous)
        self.assertEqual(fresh.call("nvim_win_get_cursor", 0), [70, 3])
        self.assertEqual(fresh.lua("return vim.fn.winsaveview().topline"),
                         previous["topline"])

    def test_external_change_does_not_get_overwritten(self):
        path = self.note("Shared.md", "disk version\n")
        e = self.editor
        e.focus("shared", "Shared.md")
        e.keys("Alocal<Esc>")
        e.until(e.lines, ["disk versionlocal"])
        path.write_text("changed in a separate editor\n")
        with self.assertRaises(RuntimeError):
            e.lua("return Desk.flush()")
        self.assertEqual(path.read_text(), "changed in a separate editor\n")
        self.assertEqual(e.lines(), ["disk versionlocal"])
        e.keys(":edit!<CR>")
        e.until(e.lines, ["changed in a separate editor"])
        e.keys("A plus my edit<Esc>:w<CR>")
        e.until(path.read_text, "changed in a separate editor plus my edit\n")

    def test_vim_edit_switches_card_and_flushes_hidden_modified_buffer(self):
        first = self.note("First.md", "A first\n")
        second = self.note("Second.md", "B second\n")
        e = self.editor
        e.focus("card", "First.md")
        e.keys("A draft<Esc>:edit Second.md<CR>")
        e.until(e.lines, ["B second"])
        self.assertEqual(e.lua("return Desk.snapshot().path"), "Second.md")
        e.keys("A draft<Esc>")
        e.until(e.lines, ["B second draft"])
        view = e.lua("return Desk.flush()")
        self.assertEqual((view["id"], view["path"]), ("card", "Second.md"))
        self.assertEqual(first.read_text(), "A first draft\n")
        self.assertEqual(second.read_text(), "B second draft\n")
        e.keys(":b First.md<CR>")
        e.until(e.lines, ["A first draft"])
        self.assertEqual(e.lua("return Desk.snapshot().path"), "First.md")

    def test_external_refresh_updates_shared_passages_and_preserves_insert_caret(self):
        main = self.note("Main.md", "wording A\n")
        side = self.note("Side.md", "something else\n")
        e = self.editor
        e.focus("side", "Side.md")
        e.focus("main", "Main.md")
        e.keys("A")
        e.until(e.mode, "i")
        position = e.call("nvim_win_get_cursor", 0)
        side.write_text("updated in git\n")
        main.write_text("wording B\n")
        e.lua("Desk.checktime()")
        self.assertEqual(e.lines(), ["wording B"])
        self.assertEqual(e.mode(), "i")
        self.assertEqual(e.call("nvim_win_get_cursor", 0), position)
        e.focus("side", "Side.md")
        self.assertEqual(e.lines(), ["updated in git"])

    def test_idle_jot_reaches_disk_in_insert_mode(self):
        e = self.editor
        e.focus("jot", insert=True)
        e.until(e.mode, "i")
        e.keys("Look this up tomorrow")
        e.until(lambda: len(list((self.workspace / "notes").glob("*.md"))), 1, timeout=5)
        path, = (self.workspace / "notes").glob("*.md")
        self.assertEqual(path.read_text(), "Look this up tomorrow\n")
        self.assertEqual(e.mode(), "i")

    def test_unloaded_note_reopens_at_remembered_passage(self):
        self.note("Long.md", "first line\nsecond line\nthird line\n")
        self.note("Aside.md", "aside\n")
        e = self.editor
        e.focus("long", "Long.md")
        e.keys("2G4l")
        e.until(lambda: e.call("nvim_win_get_cursor", 0), [2, 4])
        for command in ["bdelete", "bwipeout"]:
            with self.subTest(command=command):
                old_buffer = e.lua("return vim.api.nvim_get_current_buf()")
                e.focus("aside", "Aside.md")
                e.keys(f":{command} {old_buffer}<CR>")
                e.until(lambda: e.lua("return vim.api.nvim_buf_is_loaded(...)", old_buffer), False)
                self.assertEqual(e.lua("return Desk.flush().path"), "Aside.md")
                e.focus("long", "Long.md")
                self.assertEqual(e.call("nvim_win_get_cursor", 0), [2, 4])
                self.assertEqual(e.lines()[1], "second line")

    def test_saveas_updates_all_cards_for_that_buffer(self):
        original = self.note("First.md", "first pass\n")
        e = self.editor
        e.focus("left", "First.md")
        e.focus("right", "First.md")
        e.events.clear()
        e.keys("A revised<Esc>:saveas Revised.md<CR>")
        e.until(lambda: e.lua("return Desk.snapshot().path"), "Revised.md")
        notified = {payload["id"] for event, payload in e.events
                    if event == "snapshot" and payload["path"] == "Revised.md"}
        self.assertEqual(notified, {"left", "right"})
        e.focus("left", "Revised.md")
        self.assertEqual(e.lines(), ["first pass revised"])
        self.assertEqual(original.read_text(), "first pass\n")
        self.assertEqual((self.workspace / "Revised.md").read_text(), "first pass revised\n")

    def test_close_note_and_close_workspace_commands(self):
        active = self.note("Original.md", "original\n")
        e = self.editor
        e.focus("active", "Original.md")
        expected = "original"
        for keys, event in [(":q<CR>", "closeNote"), (":wq<CR>", "closeNote"),
                            ("ZZ", "closeNote"), (":qa<CR>", "quit"), (":wqa<CR>", "quit")]:
            with self.subTest(keys=keys):
                expected += "!"
                e.keys("A!<Esc>")
                e.until(e.lines, [expected])
                e.keys(keys)
                payload = e.event(event)
                if event == "closeNote":
                    self.assertEqual(payload["id"], "active")
                e.lua("Desk.flush()")
                self.assertEqual(active.read_text(), expected + "\n")

    def test_force_closing_note_discards_only_its_buffer(self):
        original = self.note("Original.md", "original\n")
        side = self.note("Side.md", "side\n")
        e = self.editor
        e.focus("side", "Side.md")
        side_buffer = e.lua("return vim.api.nvim_get_current_buf()")
        e.focus("active", "Original.md")
        for keys in [":q!<CR>", "ZQ"]:
            with self.subTest(keys=keys):
                e.call("nvim_buf_set_lines", side_buffer, 0, -1, False, ["also edited " + keys])
                e.keys("A discarded<Esc>")
                e.until(e.lines, ["original discarded"])
                e.keys(keys)
                self.assertEqual(e.event("closeNote")["id"], "active")
                e.lua("Desk.flush()")
                self.assertEqual(original.read_text(), "original\n")
                self.assertEqual(side.read_text(), "also edited " + keys + "\n")

    def test_force_closing_one_of_two_views_keeps_shared_edits(self):
        path = self.note("Shared.md", "shared\n")
        e = self.editor
        e.focus("left", "Shared.md")
        e.focus("right", "Shared.md")
        e.keys("A addition<Esc>:q!<CR>")
        self.assertEqual(e.event("closeNote")["id"], "right")
        e.focus("left", "Shared.md")
        self.assertEqual(e.lines(), ["shared addition"])
        e.lua("Desk.forget(...)", "right")
        e.keys("A discarded<Esc>:q!<CR>")
        self.assertEqual(e.event("closeNote")["id"], "left")
        e.lua("Desk.flush()")
        self.assertEqual(path.read_text(), "shared addition\n")

    def test_force_closing_workspace_discards_dirty_buffers(self):
        original = self.note("Original.md", "original\n")
        side = self.note("Side.md", "side\n")
        e = self.editor
        e.focus("side", "Side.md")
        side_buffer = e.lua("return vim.api.nvim_get_current_buf()")
        e.focus("active", "Original.md")
        e.call("nvim_buf_set_lines", side_buffer, 0, -1, False, ["side changes"])
        e.keys("A discarded<Esc>:qa!<CR>")
        e.event("quit")
        e.lua("Desk.flush()")
        self.assertEqual(original.read_text(), "original\n")
        self.assertEqual(side.read_text(), "side\n")

    def test_explicit_focus_enters_normal_even_when_passage_was_in_insert(self):
        e = self.editor
        self.note("Left.md", "left\n")
        self.note("Right.md", "right\n")
        e.focus("left", "Left.md")
        e.keys("A text")
        e.until(e.lines, ["left text"])
        e.focus("right", "Right.md")
        e.keys("A more")
        e.until(e.lines, ["right more"])
        e.lua("return Desk.focus(...)", "left", "Left.md", {}, False, True)
        e.until(e.mode, "n")
        self.assertEqual(e.lines(), ["left text"])
        for keys, mode in [("i", "i"), (":q", "c"), ("d", "no"), ("v", "v")]:
            with self.subTest(mode=mode):
                e.keys(keys)
                e.until(e.mode, mode)
                e.lua("return Desk.focus(...)", "left", "Left.md", {}, False, True)
                e.until(e.mode, "n")
                self.assertEqual(e.lines(), ["left text"])

    def test_pointer_focus_on_active_note_cancels_insert_before_next_motion(self):
        self.note("Active.md", "日本語 word\n")
        e = self.editor
        e.focus("active", "Active.md")
        e.keys("A now")
        e.until(e.lines, ["日本語 word now"])
        e.lua("Desk.pointerNormal()")
        e.until(e.mode, "n")
        e.keys("0")
        e.until(lambda: e.call("nvim_win_get_cursor", 0), [1, 0])
        self.assertEqual(e.lines(), ["日本語 word now"])

    def test_incomplete_commands_keep_their_original_context(self):
        self.note("Original.md", "original\n")
        e = self.editor
        e.focus("active", "Original.md")
        for keys, mode in [(":edit ", "c"), ("d", "no")]:
            with self.subTest(keys=keys):
                e.keys(keys)
                e.until(e.mode, mode)
                with self.assertRaisesRegex(RuntimeError, "current Vim command"):
                    e.focus("jot", insert=True)
                self.assertEqual(e.mode(), mode)
                e.keys("<Esc>")
                e.until(e.mode, "n")
                self.assertEqual(e.lua("return Desk.snapshot().id"), "active")
                self.assertEqual(e.lines(), ["original"])

    def test_wrapped_paragraph_keeps_visible_rows_and_cursor_excerpt(self):
        paragraph = ("アヤ abc " * 1000) + "ENDING"
        self.note("Paragraph.md", paragraph + "\n")
        self.note("Side.md", "side note\n")
        e = self.editor
        e.call("nvim_ui_try_resize", 55, 2)
        e.focus("paragraph", "Paragraph.md")
        e.keys("$")
        e.until(lambda: e.call("nvim_win_get_cursor", 0), [1, len(paragraph.encode()) - 1])
        e.events.clear()
        e.focus("side", "Side.md")
        matches = [p for event, p in e.events if event == "snapshot" and p["id"] == "paragraph"]
        self.assertTrue(matches)
        snapshot = matches[-1]
        self.assertEqual(snapshot["wrappedRows"], 16)
        rows = snapshot["screenLines"]
        self.assertGreater(len(rows), 0)
        self.assertLessEqual(len(rows), 2)
        self.assertIn("ENDING", "".join(line.rstrip() for line in rows))
        self.assertIn("ENDING", " ".join(snapshot["excerpt"]))
        self.assertLess(len(msgpack.packb(snapshot, use_bin_type=True)), 8192)

    def test_maximized_view_projects_open_card_at_its_desk_width(self):
        self.note("Side.md", "other file\n")
        width = 55
        mark = "日本END"
        text = ["line " + str(i) for i in range(30)] + ["w" * 75 + mark, "after"]
        self.note("Writing.md", "\n".join(text) + "\n")
        e = self.editor
        e.call("nvim_ui_try_resize", 90, 44)
        e.lua("Desk.setPreviewWidth(...)", width)
        e.focus("writing", "Writing.md")
        e.keys("31G$A")
        e.until(e.mode, "i")
        before = e.lua("return vim.fn.winsaveview()")
        self.assertGreater(before["lnum"] - before["topline"], 16)
        active = e.lua("return Desk.snapshot()")
        self.assertEqual(e.lua("return vim.fn.winsaveview()"), before)
        self.assertEqual(e.mode(), "i")
        e.focus("side", "Side.md")
        hidden = e.lua("return Desk.restore(...)", "writing", "Writing.md", {})
        for view in [active, hidden]:
            rows = view["screenLines"]
            self.assertLessEqual(len(rows), 16)
            self.assertTrue(all(e.lua("return vim.fn.strdisplaywidth(...)", row) <= width for row in rows))
            self.assertIn("w" * 75 + mark, "".join(rows))
            self.assertIn(mark, "".join(view["excerpt"]))
            self.assertEqual(view["topline"], before["topline"])
            self.assertEqual(view["column"], before["col"])

    def test_restore_reads_inactive_passage_without_interrupting_the_active_note(self):
        e = self.editor
        self.note("Active.md", "still writing\n")
        side = self.note("Side.md", "heading\nold passage\nlast\n")
        e.focus("active", "Active.md")
        e.keys("A")
        e.until(e.mode, "i")
        position = e.call("nvim_win_get_cursor", 0)
        side.write_text("heading\nrevised in git\nlast\n")
        restore = {"line": 2, "column": 3, "topline": 2, "leftcol": 0, "mode": "n"}
        snapshot = e.lua("return Desk.restore(...)", "side", "Side.md", restore)
        self.assertEqual((snapshot["id"], snapshot["line"], snapshot["column"]), ("side", 2, 3))
        self.assertIn("revised in git", " ".join(snapshot["excerpt"]))
        active = e.lua("return Desk.snapshot()")
        self.assertEqual((active["id"], active["path"]), ("active", "Active.md"))
        self.assertEqual(e.mode(), "i")
        self.assertEqual(e.call("nvim_win_get_cursor", 0), position)
        e.focus("jot", insert=True)
        e.keys("Aside")
        e.until(e.lines, ["Aside"])
        e.focus("active", "Active.md")
        self.assertEqual(e.lines(), ["still writing"])
        e.keys(" again<Esc>")
        e.until(e.lines, ["still writing again"])
        e.lua("return Desk.flush()")
        self.assertEqual((self.workspace / "Active.md").read_text(), "still writing again\n")
        self.assertEqual(side.read_text(), "heading\nrevised in git\nlast\n")
        e.focus("side", "Side.md")
        self.assertEqual(e.call("nvim_win_get_cursor", 0), [2, 3])


if __name__ == "__main__":
    unittest.main(verbosity=2)
