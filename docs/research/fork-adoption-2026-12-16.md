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

`applyInitialFrame` runs after the content and toolbar are attached: it applies the 1000 × 640 default content size, centres it, then lets AppKit restore the remembered frame. A remembered frame no larger than the minimum in both directions is the one the bug wrote and is replaced by the default. It is judged by the window's `frameDescriptor`, the form AppKit saves, which leaves the toolbar out; comparing `frame.size` missed it (the first attempt did: the poisoned row still opened at 560 × 412 until the check was corrected). A second window reads the remembered frame without owning the autosave name. The application cascades it from the last window, and asks the new window for the cascade step: `cascadeTopLeft(from:)` positions its receiver, and the code on `main` asked the last window, which moved that window to where it already was. For a tiled window that move untiled it (below).

### The packaged app's autosave path, 2026-12-17

The packaged app on the owner's real `com.tursora.Tursora` domain, backed up before and restored after, with the session, view-properties and trash-origins files redirected into a scratch folder and the shared verification lock held. Windows were moved with the Window menu (Move & Resize ▸ Top Left, Return to Previous Size, Zoom) and File ▸ New Window; bounds as above.

Four builds were measured. **A** is D116 as first committed. **B** gave a second window only the remembered size, with no `setFrameUsingName`, and cascaded it with two `cascadeTopLeft` calls in `MainWindowController`, leaving the application's cascade as it was. **C** reverted B and moved the application's cascade to the new window, still with two calls. **D**, the release source, asks the new window for one step and sets it.

| Build | Steps | Windows on screen | Saved afterwards |
|---|---|---|---|
| A | the owner's `680 540 560 360 …`, launch | 1000 × 692 at (460, 97) | — |
| A | Top Left | 960 × 480 at (0, 30) | `0 622 960 428 …` with a `tilingState` |
| A | New Window | new: 960 × 480 at (29, 59); **first: 1000 × 692 at (0, 30), its untiled size** | `0 410 1000 640 …`, the untiled size |
| A | Return to Previous Size, Zoom | 1920 × 960 at (0, 30) | `0 142 1920 908 …` |
| A | New Window | both 1920 × 960 at (0, 30) | unchanged |
| A | quit, relaunch | 1920 × 960 at (0, 30) | unchanged |
| TextEdit (control) | a document tiled Top Left, File ▸ New | tiled: 960 × 480 at (0, 30), unchanged; new: 586 × 488 at (242, 106) | — |
| B | the owner's frame, launch, Top Left, New Window | as A: the first window untiled to 1000 × 692 | the untiled size |
| C | the owner's frame, launch | 1000 × 692 at (460, 97) | — |
| C | Top Left, New Window | new: 1000 × 692 at (29, 59); first: 960 × 480 at (0, 30), still tiled | the tiled descriptor, unchanged |
| C | `300 100 1300 820 …` saved, launch, New Window | first: 1300 × 872 at (300, 94); **new: 1300 × 872 at (329, 44), above the first** | unchanged |
| D | `300 166 1300 820 …` saved, launch, New Window | first: 1300 × 872 at (300, 94), unchanged; new: 1300 × 872 at (329, 118) | unchanged |
| D | Zoom, New Window | both 1920 × 960 at (0, 30): no room to step | `0 142 1920 908 …` |
| D | Top Left, New Window | first: 960 × 480 at (0, 30), still tiled; new: 1920 × 960 at (0, 30), the tile's untiled (zoomed) size, over it | the tiled descriptor, unchanged |
| D | quit with both windows open, relaunch | 960 × 480 at (0, 30) | unchanged |

The first-window resize predates this branch: the cascade on `main` asked the last window for the step. B did not change it, so `setFrameUsingName` was not the cause, and B was reverted. C fixed it, but its second `cascadeTopLeft` call lifted a window that reached into the Dock 50 pt *above* the first instead of stepping down. D takes the step the last window would have given and sets it; AppKit then raises the window 5 pt off the Dock (the 24 pt step in D's 1300 × 872 row). A window opened from a tiled one takes the tile's untiled size, as the `tilingState` in the descriptor records it — 1000 × 692 in C, the zoomed 1920 × 960 in D.

The fork's own policy (`1244e6a`) — every new window at a fixed 1013 × 594, whatever size the last one was given; restored workspaces keep their frames — was not adopted: #40 asks for a chosen size to stick, and a fixed size forgets it.

### Not covered

- Smoke windows have no autosave name (it would write the production domain), so the suite checks the default size, the restore-over-default ordering through an injected restore step, and the discarding of a collapsed descriptor. The autosave path itself is covered only by the measurements above.
- Tiling cannot be reached headlessly. The suite checks the cascade helper with a window that counts every frame change, so asking the last window for the step fails even when the move is to where the window already is; it calls the helper directly, not through `AppDelegate.newWindow`.
- Restoring a saved workspace whose window was tiled.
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

The missing one is Safari. It lives in the App cryptex, `/System/Cryptexes/App/System/Applications/Safari.app`, and `/Applications/Safari.app` is a symlink to it carrying the `hidden` flag, which Tursora hides as it hides every hidden file. Finder lists Safari with the cryptex copy's date (Oct 13, not the link's Nov 6), and its binary carries an Applications node that observes `/System/Cryptexes/App` (`strings`: "switching cryptex Applications node"), so Finder appears to list the cryptex's apps rather than the link; that reading is inferred from strings, not traced. Tursora's sidebar Applications favourite also opens `~/Applications`, while Finder's opens `/Applications`. Neither comes from this change or from the fork; both are recorded in [GAP-vs-FINDER](../gaps/GAP-vs-FINDER.md).

**What the fork missed**: merged items keep their real URL, so "the item's parent is the listed folder" no longer holds for them. `FileOperations.dropOperation` compared parents, so dragging an Apple app onto empty space in Applications was treated as a drop from another volume — a copy of the app into `/Applications`. The drop rule and the spring-loading rule now ask `FolderMerge.lists`. The other readers of an item's parent were checked: slow-click rename skips merged rows (correct for a read-only item), and column selection only uses it to filter after the root moved. Writes to a merged item fail where the system volume refuses them, through the ordinary error paths.

## Left in the forks

- `larssteenhoff/Tursora`: the "Files" name and new icon; hiding the tab strip with one tab (contradicts D34); a fixed window size; tab styles, a row-stripe slider, a path-bar selection trail, per-sidebar-item folder views, a custom drag image, Control-scroll zoom (Control-scroll is macOS's accessibility zoom modifier) and toolbar spacing — owner's taste, not adopted without the owner asking. Its column view rebuilt on tables (`2915290`) reverses D84 and is not adopted; whether dragging out of the `NSBrowser` column view works is recorded in [column-view.md](column-view.md).
- `phausterlove/Tursora`: its notes system (`Ledger/`, `Threads/`, `_context/`, `bootup.md`) and `.gitignore` entries are personal.

## Verification

- **Automated**: the full suite passed three consecutive runs on the final source — 59 suites, 5,510 assertions, about 220 s each. Before the changes a run on `main` gave 58 suites and 5,461 assertions. It took a while to get there: across 2026-12-16 and 2026-12-17, 5 of 10 full runs of this branch failed in Archive open before the fix below, and `main` itself failed 1 of 2 on the same machine.
- **The Archive open flake**, which the second fork's notes also report. Four failures were in the column view (three Opens not all arriving within 15 s; a double Open reporting two archive-tool runs) and one in the icon view (two tool runs before anything asked for bytes). The column failures had one cause, in the test: setting the `*.txt` filter left `a.txt` selected alone, and the column view's preview column extracts a single selected file by itself. When that finished before the Opens, each Open launched `a.txt` at once (seen once instrumented: `opened=["a.txt", "a.txt", "b.txt", "c.txt"]`, the one run asking only for `b.txt` and `c.txt`); when it was still running, its run was counted with Open's. The test now clears the selection before filtering. The icon-view failure, also seen on `main`, was not reproduced again and is not traced; the archive tool now records what each run asked for while the suite runs, and the check prints it on failure ([roadmap](../ROADMAP.md#known-small-gaps)).
- **Filtered runs while iterating**: Workspace session UI, Drag and drop, Terminal shell sync, Tab appearance, Shortcuts, Search entry and Command palette (1,317 assertions); Merged folders, Drag and drop, Column view and Folder tree (395 assertions). `TURSORA_SMOKE_ONLY="No such suite"` fails as intended.
- **Mutation tests**, each caught by the suite and then reverted: removing the `applyInitialFrame` call (the window opened at 560 × 360); keeping a collapsed remembered frame; letting a file favourite be selected; letting the sidebar spring into an app favourite; asking the last window for the cascade step, as `main` did (one frame change on the last window).
- **Computer use, packaged build**: a new window opened at 1000 × 640 content (1000 × 692 with the title bar and toolbar) under the isolated defaults domain, which has no frame autosave. The autosave path on the real domain, New Window and relaunch, in [the table above](#the-packaged-apps-autosave-path-2026-12-17). The favourites and Applications observations above. The column-view drag check in [column-view.md](column-view.md#dragging-out-of-the-column-view-does-not-start-2026-12-16).
- **Not covered**: resizing by dragging a window edge (only the Window menu moved and resized windows); a second display; restoring a tiled window from a saved workspace. The terminal hostname fix on a Mac whose reverse-DNS name differs from its kernel name.
