# Issue #40 and what was adopted from two forks, 2026-12-16

Issue [#40](https://github.com/zerolfx/Tursora/issues/40) reported that every window opens too small and that no default size can be set. Two forks of the repository carried changes beyond `main` (`1f4a484`, one commit behind `6254332`); a third, `xb-forks/Tursora`, had none. This record covers what was measured for #40, which fork changes were adopted and how they were adapted, which were left and why, and how each was verified.

Fork commits were read with `git fetch https://github.com/<fork>/Tursora.git main` and `git log 1f4a484..FETCH_HEAD`. Nothing was cherry-picked: each adopted change was re-implemented on `main`, reviewed against the decisions it touches, and given its own checks.

## Issue #40: windows opened at the minimum

### What was measured

The debug build, launched with its own `Tursora` defaults domain backed up and restored around each run, with the window's bounds read through `CGWindowListCopyWindowInfo` (title bar and toolbar included, so 52 pt taller than the saved descriptor):

| Build | Case | Window on screen | Saved afterwards |
|---|---|---|---|
| `main` | `100 50 1500 950 …` saved, session restore on, a saved session | 560 × 412 | `210 687 560 360 …` |
| `main` | `100 50 1500 950 …` saved, session restore on, no saved session | 560 × 412 | `210 687 560 360 …` |
| `main` | nothing saved, session restore off | 560 × 412 | `460 618 560 360 …` |
| `main`, isolated domain (no autosave name) | — | 1065 × 680 | — |
| fixed | `100 50 1500 950 …` saved | 1500 × 960 (fitted to the screen) | `100 142 1500 908 …` |
| fixed | nothing saved | 1000 × 692 | `460 343 1000 640 …` |
| fixed | `210 687 560 360 …` saved (what `main` wrote) | 1000 × 692 | `460 343 1000 640 …` |
| fixed, relaunched | as left by the row above | 1000 × 692 | unchanged |
| fixed | `300 100 1300 820 …` saved, then relaunched | 1300 × 872 both times | `300 166 1300 820 …` both times |
| fixed | `300 100 1400 900 …` saved, session restore on | 1400 × 952 | `300 146 1400 900 …` |

The owner's packaged-app domain (`com.tursora.Tursora`) held `680 540 560 360 0 0 1920 1050`: the minimum, centred, exactly what `main` writes.

### Cause

`MainWindowController.init` set the autosave name and centred the window, and only then attached the content controller and the toolbar. With an autosave name already set, attaching the content collapsed the window to its 560 × 360 minimum, and AppKit saved that frame. Every new window therefore opened at the minimum, and a size the user chose was overwritten on the next launch. The same ordering was found independently in `larssteenhoff/Tursora` `0742081`.

### Fix (D116)

`applyInitialFrame` runs after the content and toolbar are attached: it applies the 1000 × 640 default content size, centres it, then lets AppKit restore the remembered frame. A remembered frame no larger than the minimum in both directions is the one the bug wrote and is replaced by the default. It is judged by the window's `frameDescriptor`, the form AppKit saves, which leaves the toolbar out; comparing `frame.size` missed it (the first attempt did: the poisoned row still opened at 560 × 412 until the check was corrected). A second window reads the remembered frame without owning the autosave name.

The fork's own policy (`1244e6a`) — every new window at a fixed 1013 × 594, whatever size the last one was given; restored workspaces keep their frames — was not adopted: #40 asks for a chosen size to stick, and a fixed size forgets it.

### Not covered

- Smoke windows have no autosave name (it would write the production domain), so the suite checks the default size, the restore-over-default ordering through an injected restore step, and the discarding of a collapsed descriptor. The autosave path itself is covered only by the measurements above.
- A setting for an explicit default size, which #40 also asks for, was not added: new windows now open at the last size given, which is how Finder behaves.

## Terminal: the shell's own hostname (adopted)

From `phausterlove/Tursora` `21783aa`. The shell hooks put `gethostname()` (zsh's `$HOST`) into their OSC 7 reports, while `ProcessInfo.hostName` is a reverse-DNS lookup that can return a router's or ISP's name for the machine. Where the two differ, every report was dropped as remote and the browser never followed the shell. `TerminalPanelPresentation.localHostNames` now holds both names, each with and without `.local`. On this Mac the two names agree, so the bug cannot be reproduced here; the new checks assert the contract — the kernel hostname is always local, and a report from it resolves to a folder.

## Smoke-suite stability (adopted)

From `phausterlove/Tursora` `21d8c5a`, `9162ce9`, `4b36bf2` and `6e6a48d`. The second fork's commit messages list the same checks as known failures on its machine (the Aqua strip redraw, the native-menu key window), which is independent evidence that these are environment-dependent rather than product bugs.

- **Tab strip redraw**: the cached bitmap can be tagged calibrated RGB while holding the sRGB components the view filled; the sampled pixel is compared as sRGB components.
- **Search typing helper**: setting the field's value can end its editing session; the helper re-focuses the field before writing through the field editor.
- **Native menu checks**: resolution and dispatch are polled, re-asserting the fixture window while another application holds focus. The adaptation keeps the assertion that `performKeyEquivalent` reported the event handled, which the fork's version dropped.
- **`TURSORA_SMOKE_ONLY`**: runs named suites only. Adapted so that a name matching no suite fails instead of producing an empty green run, Preferences isolation always runs (later suites verify the production domain against its snapshot), and a filtered run ends with `SMOKE TEST FILTERED RUN PASSED`, never with the full run's `SMOKE TEST PASSED`.

## Files and apps in Favourites (adopted, D118)

From `larssteenhoff/Tursora` `7c37de0`, with three changes found by reading every reader of a place's URL:

- The fork opened a file favourite from the selection change, so moving through the sidebar with the arrow keys would launch every app passed over. Such a row is now never selected; a click (the outline view's action) or Open opens it.
- An app is a directory on disk, so sidebar spring loading would have sprung *into* an app favourite's bundle. It now asks the place.
- The command palette navigated to every favourite; a file favourite now reads "Open …" and opens.
- The fork removed the "all folders" test on drops between favourites, which was also what kept D101's archive entries out. Dropped items must now exist on disk and lie outside an open archive.

**On screen, 2026-12-16** (packaged build, isolated defaults): dragging a scratch folder and then a text file from the list view into Favourites showed an insertion line and added both, the file with a document symbol; the file stayed where it was. Clicking the file favourite opened it in TextEdit (its window was titled with the file's name), left the row unselected and did not move the pane.

**Inferred, not evidence**: that Finder shows a document or app symbol and hides ".app" for such sidebar items. Adding items to the owner's real Finder sidebar to look was not done, because it changes their Finder settings.

## Apple's apps in Applications and Utilities (adopted, D117)

From `larssteenhoff/Tursora` `1433970`, adapted.

**Evidence**: `strings -a /System/Library/CoreServices/Finder.app/Contents/MacOS/Finder` contains `/System/Applications` and `/System/Applications/Mail.app` (macOS 27.2.1). On screen, 2026-12-16: Finder's window on `/Applications` lists Apple's apps (App Store, Automator, Books, Calculator, Calendar, Chess…) among the third-party ones, and the packaged Tursora's `/Applications` now does the same — 89 items, against 90 distinct names in the two folders.

The missing one is Safari. `/Applications/Safari.app` is a symlink into the Safari cryptex carrying the `hidden` flag; Finder lists it, and Tursora hides it as it hides every hidden file. Tursora's sidebar Applications favourite also opens `~/Applications`, while Finder's opens `/Applications`. Neither comes from this change or from the fork; both are recorded in [GAP-vs-FINDER](../gaps/GAP-vs-FINDER.md).

**What the fork missed**: merged items keep their real URL, so "the item's parent is the listed folder" no longer holds for them. `FileOperations.dropOperation` compared parents, so dragging an Apple app onto empty space in Applications was treated as a drop from another volume — a copy of the app into `/Applications`. The drop rule and the spring-loading rule now ask `FolderMerge.lists`. The other readers of an item's parent were checked: slow-click rename skips merged rows (correct for a read-only item), and column selection only uses it to filter after the root moved. Writes to a merged item fail where the system volume refuses them, through the ordinary error paths.

## Left in the forks

- `larssteenhoff/Tursora`: the "Files" name and new icon; hiding the tab strip with one tab (contradicts D34); a fixed window size; tab styles, a row-stripe slider, a path-bar selection trail, per-sidebar-item folder views, a custom drag image, Control-scroll zoom (Control-scroll is macOS's accessibility zoom modifier) and toolbar spacing — owner's taste, not adopted without the owner asking. Its column view rebuilt on tables (`2915290`) reverses D84 and is not adopted; whether dragging out of the `NSBrowser` column view works is recorded in [column-view.md](column-view.md).
- `phausterlove/Tursora`: its notes system (`Ledger/`, `Threads/`, `_context/`, `bootup.md`) and `.gitignore` entries are personal.

## Verification

- **Automated**: the full suite passed three consecutive runs on the final source — 59 suites, 5,508 assertions, 226–238 s each. Before the changes a run on `main` gave 58 suites and 5,461 assertions. A first full run of the final source failed once in Archive open (a double Open reported two archive-tool runs instead of one, in the column view); the suite then passed five filtered runs and three full runs in a row. Nothing in this change touches that path, and the second fork's notes list Archive open as flaky with and without its changes, so it is recorded here as a pre-existing intermittent failure, not fixed.
- **Filtered runs while iterating**: Workspace session UI, Drag and drop, Terminal shell sync, Tab appearance, Shortcuts, Search entry and Command palette (1,317 assertions); Merged folders, Drag and drop, Column view and Folder tree (395 assertions). `TURSORA_SMOKE_ONLY="No such suite"` fails as intended.
- **Mutation tests**, each caught by the suite and then reverted: removing the `applyInitialFrame` call (the window opened at 560 × 360); keeping a collapsed remembered frame; letting a file favourite be selected; letting the sidebar spring into an app favourite.
- **Computer use, packaged build**: a new window opened at 1000 × 640 content (1000 × 692 with the title bar and toolbar) under the isolated defaults domain, which has no frame autosave. The favourites and Applications observations above. The column-view drag check in [column-view.md](column-view.md#dragging-out-of-the-column-view-does-not-start-2026-12-16).
- **Not covered**: a second window (⌘N) taking the remembered size, and the remembered size surviving a relaunch of the packaged app — the isolated test domain disables autosave, and the debug-build measurements above stand in for it. The terminal hostname fix on a Mac whose reverse-DNS name differs from its kernel name.
