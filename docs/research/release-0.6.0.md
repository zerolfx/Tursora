# 0.6.0 release preparation and verification

2026-12-17. What has actually been done for 0.6.0 and what is still outstanding.

**Status: prepared, not yet published.**

## Why this release exists

Everything merged since 0.5.0:

| Change | Record |
|---|---|
| View Options (⌘J), Move Items Here, Deselect All, Invert Selection, New Folder with Selection, Show Package Contents, Recently Closed Tabs, restored selections and scroll positions, and Compress as a cancellable File Operations task | [everyday-commands-2026-09-26.md](everyday-commands-2026-09-26.md), [view-options-2026-09-26.md](view-options-2026-09-26.md), [workspace-continuity-2026-09-26.md](workspace-continuity-2026-09-26.md), [compression-tasks-2026-09-26.md](compression-tasks-2026-09-26.md) |
| File-operation hardening — undo for New Folder, renames that refuse to overwrite, Trash keeping Undo for what succeeded, ZIP exports that report unreadable members — and a leaner smoke suite | [reliability-2026-09-26.md](reliability-2026-09-26.md), [smoke-suite-review-2026-09-26.md](smoke-suite-review-2026-09-26.md) |
| **Set Tursora as Default** on macOS 26 and later explains the system's refusal, and Show in Finder reaches Tursora where it can | [default-folder-handler-macos-26.md](default-folder-handler-macos-26.md) |
| Issue #40: new windows opened at the 560 × 360 minimum; files and apps in Favourites; Apple's apps in `/Applications`; the terminal's hostname match; smoke-suite stability — the last four adopted from the two forks | [fork-adoption-2026-12-16.md](fork-adoption-2026-12-16.md) |

The minor version moves because the round adds commands and behaviour, not only fixes.

**Shipped with a known gap:** dragging out of the column view does not start; list and icon views drag out. Seen on screen and recorded in [column-view.md](column-view.md#dragging-out-of-the-column-view-does-not-start-2026-12-16); it is listed in the [roadmap](../ROADMAP.md) and [GAP-vs-FINDER](../gaps/GAP-vs-FINDER.md).

## Local verification performed

| Check | Result |
|---|---|
| Debug build | clean |
| Full smoke suite | three consecutive runs on the release source, **5,510 assertions in 59 suites each**, exit 0, each printing `SMOKE TEST PASSED`. Before that, Archive open failed intermittently on this machine, on `main` too; the column-view cause was in the test and is fixed, an icon-view failure is not traced — [details](fork-adoption-2026-12-16.md#verification) |
| Release tool tests | 90 tests, OK |
| **Packaged application** | release bundles built by `make-app.sh` during the round and used — see below. The last one differs from the release source only in the smoke suite and an archive-tool record that only the suite turns on |

### What the packaged application was seen to do

All on this machine (one 1920 × 1080 display, macOS 27.2), 2026-12-16 and 2026-12-17; details in the linked records.

- **Window size (#40)**, on the real `com.tursora.Tursora` domain, backed up and restored around the check: the owner's saved `560 × 360` frame was discarded for 1000 × 640; a size given with the Window menu, tiled or zoomed, was remembered across a relaunch; File ▸ New Window left the first window where it was, tiled or not. The new window opened one step down and to the right of an untiled window, on top of a zoomed one (no room to step), and from a tiled one at the tile's untiled size. The first build of the fix untiled the first window on New Window — an older bug, fixed in the release source. [Measurements](fork-adoption-2026-12-16.md#the-packaged-apps-autosave-path-2026-12-17).
- **Favourites**: a file and a folder dragged between favourites were added, the file with a document icon; clicking the file favourite opened it in TextEdit and the pane stayed where it was.
- **`/Applications`** listed Apple's apps beside the user's (89 items); Safari, which macOS keeps in a cryptex, is not among them, where Finder lists it — recorded as a gap.
- **Column view**: a drag never started, from a file, a folder, a row three columns deep or an unextracted ZIP member, to Finder, the other pane or a sidebar favourite; the same drags from list view all landed.

## Verification of the published artifacts

Not yet done: the release has not been published.

## Not done

- The window checks moved and resized windows only through the Window menu, on one display.
- The terminal hostname fix was not tried on a Mac whose network name differs from its kernel name.
- No production-feed update from an installed 0.5.0 to 0.6.0 was exercised.
