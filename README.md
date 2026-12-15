# Vimnotes Margins

Vimnotes is a local-first personal notes app for macOS. Put related Markdown notes side by side on a canvas and move between them with Vim keys.

Keep this week’s plans next to a trip itinerary. Jot down a question about a class, start a list of things to bring, or follow a link into another note. The next time you open the folder, each note is where you left it.

[Download for Apple silicon](https://github.com/jamsaltman/vimnotes/releases/download/v0.7.1/Vimnotes-Margins-0.7.1-macOS-arm64.zip) · [Download for Intel](https://github.com/jamsaltman/vimnotes/releases/download/v0.7.1/Vimnotes-Margins-0.7.1-macOS-x86_64.zip)

![A weekly note linked to a Kamakura trip plan, with tasks and questions in the margin](docs/desk.png)

## Install

Requires macOS 14 or later. Neovim 0.12.6 is included. Check **Apple menu → About This Mac** and choose Apple silicon for an M-series chip or Intel for an Intel processor. Unzip the download and drag **Vimnotes Margins** to Applications.

These preview builds are ad hoc signed and have not been notarized by Apple. If macOS asks you to verify the developer, review [Apple’s guidance on opening downloaded apps](https://support.apple.com/en-us/102445).

## Start with your notes

Use **File → Open Workspace** to open a folder of Markdown files or a Git checkout. **⌘P** brings an existing note onto the canvas. **⌘D** opens today’s note in `daily/YYYY-MM-DD.md`. Press `i` to edit and Esc to return to Normal mode.

To explore first, choose **File → Open Example Desk**. The **My notes** example is editable. Try these three things.

1. **Follow a connection.** In *This week*, press Return on the Kamakura heading. The trip note gets focus and the weekly plan stays in view. On a new `# Topic` heading, Return creates a separate Markdown note and links it from the heading.
2. **Capture a thought.** Put the cursor on the pottery class and press **⌘J**. Type a question and press **⌘J** again. Hover over the new jot to see its source, or press **⌥Return** from the jot to jump back. Drag the dot beside a jot to give it a full page.
3. **Pick up where you left off.** Press **⌘1** and type a card’s letter to jump to it. If you remember a word but forget the filename, **⌘K** searches the folder and previews matching lines.

## Keep track of things

- **Tasks.** Press **⇧⌘J** to capture a task. **Space x** in Normal mode turns a line into a Markdown task or toggles its checkbox. **⌘2** gathers open tasks across the folder. Click a checkbox or press `x` in the list to complete it. Changes go back to the original note.
- **Marks.** Use `ma` in Normal mode to mark a line. The map shows the most recent lowercase mark for each open note. Choosing the card takes you there. In the note, `'a` jumps to the line and backtick followed by `a` jumps to the exact character.
- **Index.** Browse filenames, text, headings, open and completed tasks, and marks. Tab moves focus from search to the list, where `j` and `k` move, Return opens the result, `/` resumes searching and Esc returns to the desk.

## Keyboard shortcuts

| Gesture | Action |
| --- | --- |
| `⌘N` or `Space n` | Start a new note. |
| `⌘J` | Capture a thought in the margin. Press again to return to your previous note and mode. |
| `⌥Return` | Jump from a jot to its source. |
| `⌘D` or `Space d` | Open today’s note. |
| `⌘P` | Place an existing Markdown file on the desk. |
| `⌘K` or `Space /` | Search your notes. |
| `⌘2` | Review open tasks. |
| `⇧⌘J` or `Space t` | Capture a task. |
| Return on a `# Topic` heading | Create or follow a linked note in Normal mode. |
| Hold Space and press `h/j/k/l` | Move between neighboring notes in Normal mode. `⌥h/j/k/l` and `Ctrl-W` then `h/j/k/l` also work. |
| `Ctrl-Tab` or `Space .` | Switch back to the last note. |
| `⌘]` / `⌘[` | Cycle through open notes. |
| `⌘1` or `Space Space` | Open the map. Select with `h/j/k/l` and Return, type a label, or press Esc to go back. |
| `⌘Return` or `Space f` | Focus on one note in full screen or return to the desk. |
| `⌘+` / `⌘−` / `⌘0` | Adjust or reset canvas zoom. In full screen these controls change the saved text size. |
| Hold Space and Shift, then `h/j/k/l` | Move a page. On a jot, `j/k` reorder the margin and `h/l` detach it. |
| `⌘W` or `:q` | Close the view and keep the Markdown file. |
| `⇧⌘W` or `:qa` | Close the entire desk. |
| `:w` or `⌘S` | Save the active buffer or all notes, respectively. |

Scroll to pan the canvas and pinch to zoom. Drag a page title to move the page and its margin. Use Vim motions such as `Ctrl-D` and `Ctrl-U` inside a note. Choose **View → Appearance** for Ink, Paper or Follow System.

## Where things live

Your notes are ordinary Markdown files. Jots go in `notes/` with filenames derived from the first line. Edits save after a short pause, on switching notes, and on closing the window. Use **File → Show Workspace in Finder** to see the files. The personal desk uses `~/Documents/Vimnotes`. You can use your usual Git workflow with any checkout.

A note’s **•••** menu lets you rename its file, close its view or move it to the Mac Trash. When renaming, you can opt in to updating topic links in open notes. Closed files and ordinary inline links keep their original text.

Desk layouts, cursors, marks, cover paths, draft recovery records and jot origins are stored locally under `~/Library/Application Support/Vimnotes Margins/`. While a note is open, a Neovim extmark tracks the source of a jot as you edit. On reopening, Vimnotes looks for the original text near its saved position and falls back to the saved line.

The index is built locally on demand. It reads up to 48 MiB of text and 400,000 lines in total. Files above 2 MiB, unavailable cloud files and unreadable files are listed by name. Results are limited to 500 at a time. Marks come from notes on the current desk.

Choose **Add Cover…** from a page menu to display a local photo. The example uses an original AI-generated night-train image.

## Build and verify

Requires macOS 14 or newer and a Swift 5.10-compatible toolchain or newer. The first build downloads the official architecture-specific Neovim distribution and verifies its checksum. Later builds reuse the local cache.

```sh
scripts/build-app.sh
open "dist/Vimnotes Margins.app"
```

The test suite covers editor input and rendering, the embedded RPC transport, navigation, and persisted state. Engine integration tests exercise real Neovim editing and file changes. The release benchmark opens a temporary 10,000-file Git workspace, measures native event-to-draw latency with six notes visible, and checks the capture and return between notes.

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
