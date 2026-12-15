# Vimnotes Margins

A native Mac desk for writing in Vim. Keep several Markdown files in sight, capture a thought beside the sentence that prompted it, and jump back to that exact spot.

[Download for Apple silicon](https://github.com/jamsaltman/vimnotes/releases/download/v0.7.0/Vimnotes-Margins-0.7.0-macOS-arm64.zip) · [Download for Intel](https://github.com/jamsaltman/vimnotes/releases/download/v0.7.0/Vimnotes-Margins-0.7.0-macOS-x86_64.zip)

![Vimnotes showing a jot connected to the line that inspired it](docs/desk.png)

## Install

Requires macOS 14 or later. Neovim 0.12.6 is included. Check **Apple menu → About This Mac** and choose Apple silicon for an M-series chip or Intel for an Intel processor. Unzip the download and drag **Vimnotes Margins** to Applications.

These preview builds are ad hoc signed and have not been notarized by Apple. If macOS asks you to verify the developer, review [Apple’s guidance on opening downloaded apps](https://support.apple.com/en-us/102445).

## Try the desk

This preview opens **After midnight**, an editable example with two pages and six margin notes. Press `i` to write. Mid-sentence, press **⌘J**, type a question and press **⌘J** again. The question stays beside the page and your cursor returns to the same character and mode.

Each jot is an ordinary Markdown file. The newest appears at the top of the margin. Drag a jot by its dot to give it a page, or use **Desk → Make Jot a Page**. Hold Space to see which Vim direction leads to each nearby note. Press **⌘1** to see the map with letter shortcuts.

Hover over a jot to see its source highlighted on the page. **⌥Return** jumps from a jot to that passage. While the editor is open, a Neovim extmark tracks the character as you edit. On reopening, Vimnotes looks for the saved line text near the previous position. If the text has changed it falls back to the saved line.

The default **Ink** appearance pairs a near-black desk with charcoal notes. Choose **View → Appearance** for Paper or Follow System.

## Find and review

**⌘K** searches filenames, headings and text, including unsaved buffers. Choose a result with the arrows and press Return to open the matching line. Tab moves focus to the list, where `j` and `k` move, `/` resumes searching and Esc returns to the desk.

**⌘2** shows open Markdown tasks. Click a checkbox or press `x` in the list to complete a task. The Completed tab lets you reopen it. **⇧⌘J** starts a task beside your current thought. Press **⌘J** to return. **Space x** in Normal mode turns a line into a task or toggles its checkbox. These changes are written to the Markdown file. Fenced examples are excluded.

The index is built locally on demand. It reads up to 48 MiB of text and 400,000 lines in total. Files above 2 MiB, unavailable cloud files and unreadable files are listed by name. Results are limited to 500 at a time. Marks come from notes on the current desk.

Open **Today’s Note** with **⌘D**. The file lives at `daily/YYYY-MM-DD.md` in the current workspace. Choose **Add Cover…** from a page menu to show a photo. Local image paths and source-line references live in the desk layout. The bundled example uses an original AI-generated night-train photograph.

## Open a desk

Use **File → Open Workspace** for a folder or Git checkout, or **File → Open Example Desk** to revisit the example. The preview stores its preferences, example and desk layouts separately from 0.5. Opening your own folder edits the actual files there. **Open Personal Desk** uses `~/Documents/Vimnotes`. The Workspaces window lists recent desks. **File → Show Workspace in Finder** reveals the actual files.

Press **⌘Return** to write in macOS full screen. Press it again to return to your desk at its previous window size. If your desk was already full screen, it stays there. In a maximized note, **⌘+** and **⌘−** change the font by one point. This size is shared across notes and desks and remembered the next time you open Vimnotes. **⌘0** resets it to 18 pt.

To find a note by location, press **⌘1** for the map. Use **h/j/k/l** to move left, down, up, or right, then press **Return**. You can also type the label displayed on a card. The selected note opens in the view you came from. **Ctrl-Tab** switches back to the last note you used.

To leave a passage on the map, use a local Vim mark such as **ma** in Normal mode. The map shows the line of the most recently set lowercase mark for that file. Open its card to return to the marked position. Inside the file, `'a` jumps to the marked line and backtick followed by `a` jumps to its exact position.

| Gesture | Action |
| --- | --- |
| Click a note | Focus it in Normal mode. Press `i` to start writing. |
| `⌘J` | Start a jot beside the current note. Press again to return to your original character and mode. |
| `⌘K` or `Space /` | Search the folder and jump to a passage. |
| `⌘2` | Review open tasks. |
| `⇧⌘J` or `Space t` | Jot a task in the margin. |
| `⌥Return` | Return to the source of a jot. |
| `⌘D` or `Space d` | Open today’s note. |
| `⌘P` | Find a Markdown file in this workspace and place it on the desk. |
| `Return` on a `# Topic` line in Normal mode | Create a topic note or follow its link. |
| `⌘]` / `⌘[` | Focus the next or previous note. The arrows in the bottom bar do the same. |
| `Space` then `h`, `j`, `k`, or `l` | In Normal mode, focus a neighboring note by direction. You can also hold Space and press several direction keys before releasing it. `⌥h/j/k/l` and `Ctrl-W` then `h/j/k/l` also work. Plain `h/j/k/l` still move the text cursor. |
| `⌘1` (or `Space Space` in Normal mode) | Open the map. Select with `h/j/k/l` and `Return`, type a card label to jump, or press `Esc` to return. |
| Pinch or `⌘+` / `⌘−` on the canvas | Zoom the desk. Click the percentage or press `⌘0` to reset it to 100%. Pinch zoom is available on the map and canvas only. |
| Scroll on the desk | Pan the canvas. Use Vim keys such as `Ctrl-D` and `Ctrl-U` to scroll inside a note. |
| Drag a page title | Move the page and its attached margin. |
| Hold `Space` and `Shift`, then `h/j/k/l` | Move a page. On a jot, `j/k` reorder the margin and `h/l` detach the jot as a page. |
| `⌘N` or `Space n` | Start a new page. |
| `Space f` / `Space .` | Toggle full-screen writing or switch to the last note. |
| `⌘W` or `:q` | Close this view and keep its Markdown file. Closing the last note closes the desk. |
| `⇧⌘W`, `:qa`, or the red window button | Close the whole desk and keep its arrangement. Use the Window menu or Command–backtick to switch desk windows. |
| `:w` or `⌘S` | Save the active buffer or all notes, respectively. |

Use a note’s **•••** menu to close it, rename its file, or move it to the Mac Trash. When renaming a topic you can opt in to updating matching Markdown heading links in open notes. Closed files and ordinary inline links keep their original text. Moving a file to the Trash asks for confirmation and closes all its views. A closed file can be placed again with **⌘P**.

Jots are saved under `notes/` in the workspace. The first line supplies the initial filename. Typing saves after a short idle period, and changing notes or closing the window also saves edits. The map has independent zoom. Layouts, cursors and local draft recovery records live under `~/Library/Application Support/Vimnotes Margins/Desks/`. Git manages the Markdown files through your usual workflow.

## Build and verify

Requires macOS 14 or newer and a Swift 5.10-compatible toolchain or newer. The first build downloads the official architecture-specific Neovim distribution and verifies its checksum. Later builds reuse the local cache.

```sh
scripts/build-app.sh
open "dist/Vimnotes Margins.app"
```

The test suite covers editor input and rendering, the embedded RPC transport, navigation, and persisted state. Engine integration tests exercise real Neovim editing and file changes. The release benchmark opens a temporary 10,000-file Git workspace, measures native event-to-draw latency with six notes visible, and checks the mid-sentence jot round trip.

```sh
scripts/build-app.sh --runtime-only
swift test
python3 -B Tests/Integration/desk_engine.py
python3 -B Tests/Integration/test_note_file_actions.py
python3 -B Tests/Integration/test_vim_marks.py
python3 -B Tests/Integration/test_swap_conflict.py
python3 -B Tests/Integration/test_index.py
python3 scripts/benchmark.py --output /tmp/vimnotes-benchmark.json
```
