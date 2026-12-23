# Column view: Finder evidence and what is inferred

Extracted read-only from macOS 26.3 (25D125) Finder resources on 2026-09-15, plus the defaults domain on this machine. Nothing here was taken from memory; anything not traceable to a resource is listed under *inferred*.

## Evidence from Finder's resources

| Claim | Source | Value |
|---|---|---|
| Menu label | `Base.lproj/MenuBar.nib` | `as Columns`, action `cmdViewAsColumns:` |
| Menu key | `MenuBar.nib` | key `3` with the Command-only mask, so **⌘3** |
| Menu symbol | `MenuBar.nib` | `rectangle.split.3x1` (already recorded in [finder-menu-icons](finder-menu-icons.md)) |
| Toolbar | `Toolbar.nib` | On this OS the view switcher is a menu (`_viewSwitcherMenu`), not a segmented control; its `as Columns` item carries the same symbol |
| View class | `ColumnView.nib` | `TColumnView : NSBrowser`, accessibility description `column view` |
| Geometry | `ColumnView.nib` | minimum column width 100, six visible columns, row height 24 |
| Preview column | `ColumnPreview.nib` | a Quick Look preview above an icon, name and "Size and Kind" header, then information rows |
| View Options labels | `ViewOptionsWindow.nib` | `Text size:`, `Show icons`, `Show icon preview`, `Show preview column`, `Resize columns to fit filenames` |
| Defaults | `defaults read com.apple.finder` → `StandardViewOptions.ColumnViewOptions` | `ColumnWidth = 245`, `ShowPreview = 1`, `ShowIconThumbnails = 1`, `ColumnShowIcons = 1`, `ColumnShowFolderArrow = 1`, `FontSize = 13`, `ArrangeBy = dnam` |

## How Tursora uses it

- The view is `NSBrowser` in item mode (`ColumnViewController`), matching Finder's class. Minimum width 100, default width 245 and six visible columns are taken from the resources above; the default zoom step gives a 24 pt row.
- The binding is **⌥⌘3**, not Finder's ⌘3: ⌘3 selects tab 3 in Tursora, and ⌥⌘1 / ⌥⌘2 already select the other two views. Finder's ⌥⌘3 is `Clean Up By ▸ Last Opened`, which Tursora does not have, so nothing collides.
- The preview column reuses the docked preview pane's renderer, so Markdown is rendered there too; Finder's preview column shows Quick Look plus an information block, which is not reproduced.

## Measured on this machine, 2026-09-15

The preview column releases its Quick Look item in `viewDidDisappear` and re-shows the selected file in `viewDidAppear`. `TabsController` switches tabs by toggling `isHidden` on the page views rather than adding and removing them, so whether those callbacks fire at all was checked with a standalone AppKit program: a view controller's view under a container whose ancestor is hidden receives `viewDidDisappear` (1 → 1 call), and unhiding it receives `viewWillAppear` and `viewDidAppear` again (1 → 2), exactly as removing and re-adding the view does (2 → 3). So the tab-switch path is real, not assumed.

### Two AppKit contracts found after the first release, 2026-09-16

Both bugs were reported against 0.4.0 and both were invisible to the existing checks, which asserted the model behind the columns rather than what a column draws.

- **Rows drew no icon.** An `NSBrowser` in *item* mode draws its rows with `NSTextFieldCell`, not `NSBrowserCell`; `setCellClass:` and `cellPrototype` are ignored in that mode. `willDisplayCell:` was casting to `NSBrowserCell`, so the `guard` failed on every row and the whole body — the icon, the display name and the dimming of a cut item — never ran, with no error. The cast is now to `NSCell` and the icon is an `NSTextAttachment` at the head of the attributed title, because a text cell has no `image`. A check reads a drawn row back and asserts the attachment character is there. Repairing the cast had a knock-on effect worth recording: `beginRename` used to seed the cell with the real filename and rely on nothing overwriting it, which held only because `willDisplayCell:` had never run. With the delegate working, `editItem` redraws the row and the drawn title — attachment character and hidden extension — became what the rename editor showed. The field editor is now seeded again after `editItem`. The suite already had a check for this (`rename retains the full extension`, run for all three view modes); it sits late in the asynchronous chain, which is why the bug survived several rounds that stopped earlier.
- **The preview column was blank for anything Quick Look renders — a PDF, an image, a video.** `NSBrowser` sizes a preview column's view through the **autoresizing mask**, not through constraints, so a view laid out purely with Auto Layout is handed a frame 0 pt high: correct content, nothing visible. `PreviewPanelController` now takes a non-zero frame and `[.width, .height]` when it is used inside a column, and not when it is the docked pane, which its split view item lays out. A check creates a real PDF with `CGContext` and asserts the preview column holds it, and a second check pins the sizing path.

### What the icon fix cost, found by review before merge, 2026-09-16

Making `willDisplayCell:` run for the first time changed three things that had been dead code, and each had a consequence the feature's own checks did not see. All were found by an adversarial review of the branch (7 lenses, 3 skeptics per finding) and fixed before merge; each now has a check that was verified to fail when the fix is reverted.

- **Type-select stopped working.** `NSBrowser.allowsTypeSelect` defaults to true and, with no delegate method, matches against the cell's own string — which now begins with the attachment's U+FFFC, so no typed letter could match any row. Measured on a standalone item-mode browser: "z" over Apple/Notes/Zebra selected nothing with the attachment title and `[[2]]` once `browser(_:typeSelectStringForRow:inColumn:)` supplied the plain name. `docs/SHORTCUTS.md` had claimed column-view type-select all along, and D84 gives it as a reason for choosing `NSBrowser`; the claim is true again.
- **VoiceOver read the attachment character.** An `NSCell` derives both its accessibility label and its value from the attributed string. Measured: setting only `setAccessibilityLabel` leaves U+FFFC in the value, and setting only `setAccessibilityValue` leaves the label nil, so the row sets both.
- **Rename showed the drawn title, and preselected the whole filename.** The first half is described above. The second half only became reachable once the editor was seeded at all: `SPEC.md` requires the base name to be preselected, as Finder does, and selecting the whole string turned `photo.jpg` plus a typed word into a file with no extension. The column view now applies the list view's rule.

One claim in the first round of comments was itself wrong and has been corrected: `NSWorkspace.icon(forFile:)` returns a **fresh image on every call**, not a shared cached one — measured, `a === b` is false and resizing one does not change the next. The code no longer claims otherwise.

### The 0.4.1 icon fix did not work, found by looking at the packaged app, 2026-09-17

0.4.1 shipped with column rows still drawing no icons — the very defect it claimed to fix. Three consecutive green rounds of 4,369 checks, an adversarial review and mutation testing all passed over it. Opening the released build and looking at it took about a minute.

The cause was the accessibility repair made during that same round. `setAccessibilityValue` on a cell owned by an `NSBrowser` **writes through to the cell's own value**, replacing the attributed string — and the icon is an attachment inside that string. Isolated on a real item-mode browser, same code, one variable:

| what the delegate sets | attachment survives | AX label |
|---|---|---|
| neither | yes | nil |
| `setAccessibilityLabel` only | yes | correct |
| `setAccessibilityValue` | **no** | nil |
| both | **no** | correct |

The earlier measurement that led to setting both was not wrong — label-alone does leave U+FFFC in the AX value — but it only measured what setting the value *gained*, never what it *cost*. The value is now left alone and documented as a deliberate trade: a stray character in the AX value is worth far less than every icon on screen.

Why every automated layer missed it: the check built its own `NSTextFieldCell`, called the delegate on it, and read it back. On a detached cell all the writes stick. On the cell the browser actually draws, the accessibility write clobbers the string. The check now reads `browser.loadedCell(atRow:inColumn:)` as well, and that check was verified to fail against the shipped code while the probe-based one still passed.

### A narrow column lost the name entirely, 2026-09-17

Reported by the owner as more serious than the missing icons, and rightly: a file manager that stops showing filenames is not usable at that width.

A filename is one unbreakable word. With no line-break mode set the cell wraps, so at a column narrower than the name the line breaks after the icon attachment and the cell draws only its first line — the icon, and nothing else. Three things were tried and measured at a 70 pt column before one worked:

| what was set | name drawn |
|---|---|
| a paragraph style with `.byTruncatingMiddle` inside the attributed string | no |
| `cell.lineBreakMode = .byTruncatingMiddle` | no |
| `cell.wraps = false` | no |
| **`cell.usesSingleLineMode = true`** | **yes** |

`lineBreakMode` is kept alongside it because it chooses *where* the truncation falls — the middle, matching the list view and Finder — but a pixel count cannot tell middle from tail, so nothing asserts it and the comment says so.

The first version of the check used the fixture's existing `top.txt`, which fits at 70 pt, and passed with the fix reverted. It was caught by mutation-testing the check rather than trusting it, and the fixture now carries a name no narrow column can fit.

Confirmed in a packaged build before release: with the column dragged to its 100 pt minimum, folder and file rows keep both their icons and their names, long names included.

### An unchanged rename ends without a word, 2026-12-22

`NSBrowser` sends `browser(_:setObjectValue:forItem:)` only when an edit changed the text. Return, or a click elsewhere, on an untouched name ends the edit with no delegate call at all, so a controller that clears its renaming state there stays in it. The end is read from the field editor instead (`NSText.didEndEditingNotification`), which is sent either way. Measured with the control in a headless window; the *Column view* suite holds both endings.

In the same session, `doubleAction` was seen to be sent for a double-click in the space below a column's rows too, with `clickedRow` −1 and, past the first column, the folder that column shows still selected.

### Dragging out of the column view does not start, 2026-12-16

Computer-use evidence from a packaged build of `main` plus the [fork adoption](fork-adoption-2026-12-16.md) changes, none of which touch the column view. The app ran with an isolated defaults domain, session file and view-properties file; every fixture and destination was a scratch folder, never the real Desktop. Input was synthetic: a mouse down, a 0.3 s hold, six moves 0.1–0.3 s apart, a 0.5–0.8 s hover over the target, a mouse up. The same input was used on the list view as the control.

| Dragged | Dropped on | Column view (⌥⌘3) | List view (⌥⌘2), same input |
|---|---|---|---|
| a file in the first column, not selected | the other split pane | no drag image, no drop highlight, nothing moved; the row was not even selected | drag image, drop highlight on the pane, file moved into it |
| the same file, already selected | the other split pane | nothing | — |
| a file in the first column, split and single pane | a Finder window | nothing | drag image, Finder's highlight, file moved into the folder |
| a folder | a Finder window | nothing | — |
| a file three columns deep (column index 3) | a Finder window | nothing | — |
| a ZIP entry not yet extracted (D101) | a Finder window | nothing | drag image; Finder received a copy holding the entry's bytes, the archive unchanged |
| a file | a sidebar favourite (a scratch folder) | nothing | — |

A background drag through the computer-use tool, delivered in well under a second, gave the same split: from the list view the file landed in a Finder window, and from the column view a drag to the same point did nothing. A plain click in the column view does select the row and open the preview column, so the pointer reaches the browser; only the drag never begins.

The controller implements `browser(_:writeRowsWith:inColumn:to:)` and sets both source operation masks. Why the drag does not start was not traced here. The fork `larssteenhoff/Tursora` reports the same symptom in `2915290`: the browser's item-mode column tables accept the drag, never ask for the rows' data or for a drag image, and turn a vertical drag into a multi-selection. That fork rebuilt the column view on its own tables, which reverses D84 and was not adopted. Recorded as a gap in [GAP-vs-FINDER](../gaps/GAP-vs-FINDER.md) and the [roadmap](../ROADMAP.md).

Not covered: a drag with a real mouse or trackpad by a person (the list-view control rules out the synthetic input as the cause, but nobody has dragged by hand); Finder's Desktop as a target; modifier keys during the drag; dropping *into* the column view from elsewhere, which this pass did not test.

## Inferred, not evidence

- **Selection does not navigate.** Finder makes the deepest selected folder the window's location. Tursora keeps the location on the first column's folder and moves it only when a folder is opened. This is a design choice (D84), driven by per-folder view properties being re-applied on navigation; it is not a claim about Finder.
- Grouping is not drawn in columns. Finder's column view supports Arrange By; Tursora applies the pane's filter and sort to every column and leaves grouping to the list and icon views.
- The column zoom ladder reuses the list's sizes. Finder exposes a `Text size:` option instead; the mapping from a zoom step to a row height is Tursora's.

## Verification status

- Automated: `ColumnViewSmokeTests` — mode plumbing, per-folder persistence including a file written before the mode existed, the column chain through a three-level fixture, selection through the pane's generic API, the location staying put, change-broadcast reporting for open columns, read-only rename refusal, zoom, mode round trips. Three consecutive green runs are required before commit.
- Automated, added 2026-09-16 with the fixes above: a drawn row carries an icon attachment; hides the extension when the preference says so; answers type-select with the real name; reads its own name to assistive clients rather than U+FFFC; is dimmed in both text and icon when cut (icon fade measured by alpha coverage, 0.576 → 0.260); a selected PDF is held by the preview column; the preview column takes the autoresizing path **and** starts from a non-zero frame; rename preselects the base name in all three views; and the preview pane, hidden and reopened on the same file, shows it again.
- Each of those checks was mutation-tested: the fix it covers was reverted one at a time and the check was confirmed to fail. Eight of eight. Two checks failed that test on the first attempt and were rewritten — one asserted state the test had seeded itself, one went through a path that cleared the pane before the reopen.
- Computer-use, 2026-12-16: dragging out of the column view does not start (section above).
- **Not yet done:** column widths, the preview column's appearance and keyboard movement between columns are unverified by eye in a packaged build. The two bugs above are what that gap costs: both were plainly visible on screen and neither was visible to the suite.
