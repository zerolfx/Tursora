# Roadmap

The v1 feature set (purely local) is complete: address bar, tabs, split panes, three views with zoom preview, file operations with undo, filtering, grouping, Get Info.
Newer work extends that to ZIP compression / extraction, system sharing, mounting system servers with the matching settings, plus per-directory view memory / a unified default, controllable file-operation tasks, and recursive and saved search; the terminal panel and read-only ZIP browsing in the current pane are enabled by default and can be turned off in Settings. The combined verification status of the three new features is in the [PR integration record](research/pr-integration-2026-09-12.md). What follows is ordered by "what users hit most often, at the lowest cost". The cost scale (S ≤ half a day / M 1–2 days / L 3–5 days / XL > 1 week) and the basis for each item are in the two gap lists:

Implementation and verification status for per-pane address bars, tab titles on both sides and tab context-menu actions are in a [dedicated record](research/pane-paths-and-tab-actions.md); merging windows and popping a pane out on its own are still left for later.

- [gaps/GAP-vs-FINDER.md](gaps/GAP-vs-FINDER.md) — item by item against Finder's menu nib
- [gaps/GAP-vs-DOLPHIN.md](gaps/GAP-vs-DOLPHIN.md) — against the actions / panels / settings Dolphin registers

## Completed stage: 0.2.1 directory following and a simplified interface

- [x] Through a private request / FIFO, zsh follows the currently active pane at an empty primary prompt; a running program, read, a line continuation and uncommitted input are never interrupted, and hiding the panel keeps both the session and the sync channel. Other shells still need a manual Restart, and there is no reverse sync.
- [x] The top of the terminal became a single-row action bar; every terminal status, icon, animation, timer and poll at the bottom was removed, along with the status bar's available capacity and the query behind it, keeping the item / selection counts, filtering, search, ZIP, zoom and file-operation progress.
- [x] The website defaults to English, with a separate Chinese page reached through an ordinary link; the two pages share screenshots, installation steps and interactions, and the app's interface is still English.
- [x] 102 source files passed 3,435 checks on three consecutive runs, and the packaged app, directory following, hidden tasks and cancelling a quit were verified hands-on; 0.2.1 is released, and the actually downloaded files plus the production update check are in the [release verification](research/release-0.2.1.md).
- The ticks above mark implementation scope; this round's full smoke run, hands-on testing of the package, screenshots and release progress are in the [0.2.1 record](research/terminal-navigation-0.2.1.md), and the static / browser / deployment scope of the bilingual site is in the [site notes](../site/README.md); check counts from older versions are not reused.

## Completed stage: terminal sessions and the 0.2.0 release

- [x] Collapsing or disabling the entry point keeps the window's terminal alive; quitting, closing the window and Restart all confirm running tasks, and cancelling a quit preserves transfers and the workspace. The bottom-right status and its polling from that stage were removed in 0.2.1; session retention and the confirmations remain in effect. 101 source files passed 3,329 smoke checks on three consecutive runs plus hands-on verification, see the [lifecycle record](research/terminal-session-lifecycle.md).
- [x] Three smoke runs over the new sources, hands-on testing of the package and real General / Terminal screenshots are done; 0.2.0 is released, and re-downloading the assets plus the signature and layout verification passed, see the [release record](research/release-0.2.0.md).
- [x] The 0.2.0 cask and the installation-copy follow-up are prepared, and isolated install / uninstall, the site build and the reference check all passed. This tick covers the local scope before merging; the state of the upstream submissions is in [Homebrew runs](https://github.com/zerolfx/Tursora/actions/workflows/homebrew.yml), [Pages runs](https://github.com/zerolfx/Tursora/actions/workflows/pages.yml) and the matching PRs; downloading, installing and restarting the older version from the production feed is still recorded separately.

- [x] The terminal entry point and ZIP browsing are enabled by default, with the switches kept; ZIP preparation can be cancelled and a failure retried, and the terminal's directory / exit status were filled in during that stage, see the [historical record](research/default-features-polish.md); today's compact title bar and directory sync are covered by the 0.2.1 scope at the top of this page.

## Completed stage: action customization and directory navigation

- [x] Shortcuts for every app command can be searched, recorded, cleared and reset, while the native text / shell controls are preserved; [scope and verification](research/custom-shortcuts.md).
- [x] Terminal shell, monospaced font / size, appearance and custom text / background colors; expanding and collapsing straight from the toolbar; [implementation and limits](research/terminal-customization.md).
- [x] A separate Folders directory tree below Places, following the active pane, reading a single level in the background and remembering the session's layout; [Dolphin evidence](research/folder-tree.md).
- [x] The MIT license and the free, open-source wording, our own Homebrew cask, and local install / uninstall verification; the original 0.1.0 cask shipped with main, and the 0.2.0 follow-up is above.
- [x] The final 95 Swift source files passed 3,194 smoke checks on three consecutive runs, and the delivered app / DMG checks, hands-on use of the packaged app and the transparency pass over all 29 screenshots passed; the [customization integration record](research/customization-integration.md) records the scope, while remote CI / release are still handled separately.

## Completed: work continuity

Following user feedback, session restore was moved ahead of filling in the smaller features. This round restores windows, multiple tabs and two-pane workspaces by default, preserving the active location, names, split ratio, sidebar and window layout; Settings can turn it off and clear what was saved. An executed search is re-run, a missing directory keeps its original path, and terminals, transfers and undo operations are not replayed. **This round's build, 2,418 smoke checks on three consecutive runs and a real quit / restart of the packaged app are all verified**, and the exact scope is collected in the [session restore record](research/workspace-sessions.md). That historical stage did not restore selection or scroll positions; the 2026-09-26 extension below adds them. Navigation history and the recently closed-tab pool still remain session-local.

## Implemented extension: everyday commands and continuity, 2026-09-26

- [x] New Folder has its own Undo/Redo. New Folder with Selection groups folder creation and successful moves into one undoable operation; unexpected later folder contents are never removed silently.
- [x] Batch rename rejects sequence-number overflow and overlapping ancestor/descendant targets before filesystem staging.
- [x] Successful directory reloads clear prior errors; external content changes refresh the selected docked preview; shared ZIP reads observe each waiting subscriber's cancellation independently.
- [x] Move Items Here (⌥⌘V), Deselect All (⌥⌘A), Invert Selection, New Folder with Selection (⌃⌘N), and Show Package Contents are available with their native focus and location guards.
- [x] Show View Options (⌘J) gathers presentation controls, folder/default policy and width reset. List and column-view widths follow the existing folder policy.
- [x] Compress is a cancellable File Operations task, covering input staging and ZIP creation; the final creation phase is indeterminate.
- [x] File > Recently Closed Tabs selects from the existing ten-tab session pool. Launch restoration adds selection and view scroll positions, including selected descendants and column scroll positions, after the real listing arrives.

This extension is implemented and remains unreleased. The final frozen source passed the debug build and three consecutive full smoke runs: 5,400 assertions, 4,926 result lines and 58 named suites per run, in 250.5, 256.5 and 255.0 seconds. The final release build and strict deep signature verification passed. Source fingerprints remained unchanged, no new fixture directories remained after each run, and production preferences and stores retained their prior hashes. Packaged debug and final release interactions are recorded separately: New Folder undo/redo, choosing a recent tab, launch-restored selection/scroll, View Options preview changes and cancelling compression were observed. Native width dragging and canonical screenshot export were not performed in this pass. See [everyday commands](research/everyday-commands-2026-09-26.md), [View Options](research/view-options-2026-09-26.md), [compression](research/compression-tasks-2026-09-26.md) and [workspace continuity](research/workspace-continuity-2026-09-26.md) for the precise observed scope.

## Next batch (S, under half a day each)

Aligning the Copy as Pathname shortcut, Always Open With, Print, Slideshow, Eject All, the standard folder shortcuts in the Go menu, Cycle Through Windows, the Services menu, Finder alias resolution, open in Terminal.

## After that (M)

Make Alias / Show Original, Recent Folders, Customize Toolbar, Toolbar / Path Bar / Status Bar / Tab Bar switches, Show All Tabs, Merge Windows, the warning when changing an extension, Paste Exactly, Show Clipboard, Add to Dock, a preset of Finder's default shortcuts (individual commands can already be customized one by one), additional metadata columns.

## Completed owner priorities from 2026-09-15

All four priorities below shipped by 0.4.0. Their original order is retained for context:

1. **Done: batch rename with the `#` placeholder (D80, 0.4.0).** KIO's Enumerate semantics — one run of `#` is replaced in place by the index and its length sets the zero padding, so `Photo ###.jpg` gives `Photo 001.jpg`. It subsumes Name and Index (`name #`) and Name and Counter (`name #####`) and adds free placement and padding, so Format collapses from three kinds to two: Number and Date. Date stays because `#` cannot express a timestamp and dropping it would regress a shipped 0.3.0 feature. The existing full-list live preview is kept — KIO shows only one read-only line, so this is a place Tursora is already ahead. Closes the deviation recorded in [GAP-vs-DOLPHIN](gaps/GAP-vs-DOLPHIN.md) line 36.
2. ~~**A docked preview pane, with Markdown rendered.**~~ **Done, 2026-09-15** (D81–D83). Markdown rendering is a condition of the pane, not a follow-up: Quick Look shows Markdown as plain text. Syntax highlighting for code is explicitly excluded. The pane must dock beside the file view rather than float like the Inspector, survive navigation, and persist in `WorkspaceSession`; ⇧⌘P is taken by Show Previews and has to move first.
3. ~~**Column view.**~~ **Done, 2026-09-15** (D84). A third file view, with the per-mode zoom ladder and a store migration it drags along. ⌘3 is taken by tab selection, so the binding is ⌥⌘3.
4. **Done: content search without an index (D85, 0.4.0).** `Using: Scan Files` searches file bytes where Spotlight has no index; the documented size and traversal bounds still apply.

## Big items (L)

Fuller preferences (confirmation policy and so on), free icon placement, per-volume Trash, Quick Actions, Chinese localization, docking / floating panels anywhere, server history / discovery / reconnect, multiple terminal sessions and terminal session restore. The core persistence of per-directory view attributes is implemented; View Options and column-width memory are implemented in the 2026-09-26 extension; applying properties recursively remains to do.

## Not doing / waiting for a public API

Tags, Import from iPhone (explicitly excluded by the product design); Customize Folder (private storage), Finder `.savedSearch` interchange (in-app saved searches already exist), FinderSync badges (only iCloud is public), the desktop, selection mode.

Excluded by the product design, 2026-09-15: **git in any form** — branch state, staging, commits, or a diff review pane; and **developer-only remote access** — SFTP and SSHFS mounts, SCP transfers, S3 buckets, and "mount as root". Tursora is a file manager for everyday use, not a development console, and these carry credential handling and background-daemon problems out of proportion to their audience. Ordinary remote volumes stay supported and are unaffected: `ServerConnection` already mounts `smb://`, `nfs://`, `afp://` and `http(s)://` WebDAV through macOS itself. Comparing two arbitrary files or folders was left open by that exclusion; the owner closed it on 2026-09-16 — **no file or folder comparison**, and **no gallery view** — so both leave the competitor comparison for good. Gallery view is therefore no longer a Big item; it is a non-goal.

Also excluded, 2026-09-15, after comparing against Iruka: **Intel support** — Tursora ships Apple Silicon only and a Universal binary is a deliberate non-goal, so the arm64-only build in `app/tools/make-app.sh` and the `lipo -archs` assertion in CI are correct rather than a limitation to fix; **in-place text and code editing** — Tursora browses and manages files, it does not edit their contents; and **syntax highlighting** for code previews. Markdown rendering is *not* excluded: it is a condition of the preview pane below.

## Follow-up verification for the new features

- Per-task progress and pause / resume / cancel for copy / move / Duplicate are implemented; the dedicated automation and hands-on records are in [file operation tasks](research/file-operation-tasks.md). The cross-volume failure branch can be verified by injection, while dedicated hands-on tests on a real separate volume and a real server should each be recorded separately; ZIP extraction is now a task with determinate progress and Cancel (D90); ZIP compression now also has a cancellable task, with measured input staging followed by indeterminate ZIP creation. `ditto -c -k` still provides no verified compressed-output percentage. Recovering tasks after a crash and turning Trash / delete into tasks remain unimplemented; see the [compression record](research/compression-tasks-2026-09-26.md) for this extension's verification status.
- Per-directory view attributes use an app-private, path-keyed store; the three smoke runs, the package signing and the hands-on evidence produced after the standalone branch synced `ae5e47a` are in the [directory view verification record](research/computer-use-2026-09-12-directory-views.md), and the combination of the three features cannot reuse that check count. Later items include applying recursively to subdirectories, column ordering and attributes specific to logical pages; following a directory after a rename / move, or restoring across mount points, would require volume identity and bookmarks to be assessed separately, rather than quietly turning this path-keyed behaviour into inode following. Session restore uses its own store, and this round's verification is at the top of this page.

- When a user provides a server, verify authentication, read / write and disconnection for SMB / NFS / WebDAV / legacy AFP; so far only the system mount interface and the state transitions without a network have been verified.
- [0.1.0](https://github.com/zerolfx/Tursora/releases/tag/v0.1.0) is released; its ZIP checksum, signature, version, architecture and isolated-install verification are in the [Homebrew history](research/homebrew.md#local-verification-of-the-initial-010-cask-historical). A first install / launch of the downloaded artifact on another machine is still unverified; hands-on testing of a locally built package from the same source does not replace that check.
- GitHub Actions succeeded this round, but the v4 versions of checkout / upload-artifact produced a Node 20 runtime deprecation notice; upgrading those actions and verifying the build and release flow is a separate follow-up.
- The terminal's shell / font / color settings are implemented; further coverage of more third-party shells, full-screen programs, real multi-display layouts and long-running use is still to come. zsh, bash and fish support navigation following, and shell-to-browser following shipped in 0.3.0; the implementation and limits are in the [shell sync record](research/terminal-shell-sync.md). Retention while hidden and the Restart task confirmation are in the [lifecycle record](research/terminal-session-lifecycle.md).
- Ghostty has been investigated from its official source and is left as a separate prototype for after 0.2.0: comparing Chinese input, complex TUIs, scrolling / redraw, and CPU / memory against the current SwiftTerm (and its optional experimental Metal path). The public VT library does not include drawing, the full Metal interface is still marked internal, and it cannot be dropped in as a stable Swift control; [evidence and scope](research/ghostty-embedding.md).
- Use the [documentation index](README.md) to find the verification record for a given version and feature; the early ZIP interaction evidence is in the [historical hands-on record](research/computer-use-2026-09-12-inline-zip.md); historical results do not replace the checks after this merge. Dedicated CUA passes for the drag-out-of-archive gesture, Quick Look / Share inside an archive, and existing pages after the switch is turned off can still be added.
- ZIP browsing no longer stages the whole archive: opening one mounts its table of contents ([measurements](research/lazy-zip-browsing.md)); the original directory-at-a-time extraction in D92 has been superseded by the per-entry behavior below. Per-entry deferral (Stage 2) is implemented: bytes arrive through private staging with per-member attribution (D95), from a private clone of the archive (D96), and rows are built from the table of contents alone (D97). Open, Open With, Quick Look, the preview column, Copy and Copy to Other Pane extract what they need first, in the background, and thumbnails come from a transient extraction (D98–D100). Drag and Share hand out file promises and item providers for entries not yet extracted (D101), and listing a folder extracts nothing — the folder on screen fetches its small files in the background (D102). A ZIP's private copy is let go a minute after no pane shows it, and files handed to other applications are separate copies kept until quit (D103). What is left: the computer-use pass recorded as pending in the research record; browsing a ZIP nested inside another, which still opens in the default application; and quitting still removes the hand-off copies an application may be editing — the lifetime every extracted file always had — which could move to a longer-lived location with its own cleanup policy. Dates come from the archive's own central directory (D93). Password-protected archives are refused by name (D91); other formats, writing back into an archive, and automatic reloading after the original ZIP changes externally are not implemented.

## Reliability and maintenance, 2026-09-26

The current change addresses collision-safe single rename and undo, partial Trash recovery, complete external ZIP exports, Unicode listing boundaries, failed-directory row invalidation, isolated smoke preferences and asynchronous address completion. The browser now separates file commands/undo from archive reads. Implementation and verification are tracked separately in the [reliability record](research/reliability-2026-09-26.md); pending checks are not release evidence.

Smoke-suite consolidation is implemented: status geometry, common IME/model rules and archive fixtures are deduplicated, sorting checks read all three native views, and grouped output retains actual assertion totals. Named suite timings and bounded thumbnail/FSEvents readiness waits are in place. Further runtime work should follow those measurements; see the [consolidation and verification record](research/smoke-suite-review-2026-09-26.md).

## Known small gaps

- **Becoming the folder handler on macOS 26 and later.** Closed to every route measured on 27.2.1: the supported call and the deprecated `LSSetDefaultRoleHandlerForContentType` return `paramErr`, and a stored `LSHandlers` entry for `public.folder` is ignored, whatever role and rank the bundle declares (D115, [record](research/default-folder-handler-macos-26.md)). What remains claimable, the file viewer, is shipped. Re-measure on each major macOS release, and on macOS 14 and 15, which have not been measured at all. Two gaps remain. A revealed folder is browsed rather than selected in its parent, because the event carries nothing to tell it from an open. Finder's own windows, the Desktop and Dock stacks never consult either role.

- **Reveals pile up windows.** With Tursora as the file viewer, every Show in Finder opens a new window. Workspace restoration brings those windows back on the next launch. A reveal into a folder that an open window already shows could reuse that window instead. Whether Finder does exactly that is inferred and still unmeasured. Measured on the packaged build ([record](research/default-folder-handler-macos-26.md)).

- **Dragging out of the column view never starts** (seen on screen 2026-12-16, [record](research/column-view.md#dragging-out-of-the-column-view-does-not-start-2026-12-16)). The cause inside `NSBrowser` was not traced; the first step is to find whether AppKit ever calls `browser(_:writeRowsWith:inColumn:to:)`, before considering replacing the browser (which reverses D84).
- The sidebar's Applications favourite opens `~/Applications` rather than Finder's `/Applications`, and Tursora does not list Safari, which Finder lists from the App cryptex (`/Applications/Safari.app` is only a hidden-flagged link to it) ([GAP-vs-FINDER](gaps/GAP-vs-FINDER.md)).

- **Archive open's icon-view check can fail in a full smoke run**: "enabling, the context menu and path resolution never run the archive tool" once saw two tool runs before anything asked for bytes, on this branch and on `main` (2026-12-17). Not traced. The check now prints what those runs asked for. The suite's column-view failures had a different cause, fixed in the test ([record](research/fork-adoption-2026-12-16.md#verification)).

- Info windows cascade the way main windows did before D116's fix: `InfoWindowController.present` asks the last Info window for the cascade step, which moves that window to where it already is and, if it is tiled, untiles it. Not measured for Info windows.

- ⌘W does not close the Settings window; a window-level close command and a matching regression check still need to be added; found during this round's CUA pass on 2026-09-12.


- Preference changes are process-local. `.tursoraPreferencesChanged` is a plain `Notification.Name` posted only by `AppPreferences`, and nothing observes `UserDefaults.didChangeNotification`, so a `defaults write` against a running app — or a write by a second Tursora process sharing the domain — never reaches the running window: its toolbar self-corrects on the next navigation, while the View menu item and its shortcut stay stale until the preference is toggled in Settings (found 2026-09-19).

- With a very narrow split or the largest icon size, the smoke test emits a layout warning that the collection-view item width exceeds the available width; a dedicated visual check and a layout regression check still need to be added (2026-09-12).

- Whether Duplicate, Extract and Compress should also open the new item's name for editing is open. Finder's `selectNodesForTask:startEditing:` suggests the flag is general, but nothing in its symbol table says which tasks pass `YES`, so there is no evidence either way (2026-09-22).
- A browser pane loses the selection after an **external** rename (the Info window can follow by inode, a pane cannot yet).
- Folder size in the Info window does not update live as the contents change (to avoid an FSEvents storm).
- The Size bucket boundaries and the Kind group order used by grouping are still inferred.

Found by the bug sweep of 2026-12-22 and left alone ([record](research/bug-sweep-2026-12-22.md)):

- A streamed Move of many files to another volume takes time that grows with the square of the count: 1,000 files took 12 s and 4,000 took 175 s in a debug build. The journal check that runs per file is the likely place to start.
- The result count in the search panel goes stale when hidden files are toggled or a name filter is typed after a search; the status bar's count is right.
- Emptying the Trash in Finder leaves Tursora's own record of where those items came from until the next Empty Trash in Tursora.
- Batch rename refuses a selection in which a name that would not change contains `:`.
- An empty row at the end of a Markdown table is not drawn in the preview.
- `FolderMerge.lists` compares URLs including the trailing slash, and `ArchiveTree.packageBytes` adds member sizes without an overflow check. Both were seen by reading only; no failing input is known.
- A bash or fish shell that reads a folder request in the instant before the request is withdrawn still moves the browser (D125).
- After another application replaces the clipboard, panes already open keep showing a cut item dimmed until the next Cut or Copy in Tursora. Paste already moves nothing by then.
- Return in the address bar checks the typed path on the main thread, so a path on a volume that no longer answers can block the window.
- A ZIP that carries an access control list cannot be extracted onto exFAT or FAT, because the archive tool refuses, and nothing can be extracted into a folder that hands “deny delete” down to new items ([record](research/finder-archives.md)).
- Thumbnails of ZIP entries that deny deletion keep their temporary bytes until the ZIP's session closes, not only until the thumbnail is made (D100) (by reading).

Found by the refactor of 2026-12-23 and left alone ([record](research/refactor-2026-12-23.md)):

- Delete Immediately inside the Trash leaves Tursora's record of where the item came from until the record is next cleaned up.
- A folder can appear twice among the favourites when it is added under two spellings of its path (by reading).
- With an extracted folder or package inside a ZIP selected, the toolbar makes a new copy of it for Share each time it checks which buttons are enabled, whether or not Share is used. The copies stay until Tursora quits. Handing Share a provider that copies when it is read would avoid it.
- A batch that reads files out of a ZIP reports them only after waiting for the files other batches were already fetching, so a reader can wait longer than needed. Three overlapping batches, one of them failing, could wait for each other until one is cancelled (by reading, `ArchiveMaterializer.claimAndRun`).
- Rename stays enabled for the results of a search started in the Trash: one item does nothing, but several open the batch sheet, which can rename them.
- Batch rename refuses `a.txt` beside `A.txt` on a case-sensitive volume too.
- In a pane that is not the active one, the column view does not act on Return and Space, which the list and the icons do (by reading).
- Reopening a closed tab inside a ZIP whose private copy was already let go briefly asks the terminal for a folder inside the ZIP; the shell does not move, and is asked for the right folder once the ZIP is open (by reading).
- A `cd` typed in the same few milliseconds in which zsh takes up a request can leave the terminal and the browser in different folders. It needs another protocol, in which the shell says which request it answers.
- The two columns of checkboxes under Show Columns in View Options are not always the same distance apart: nothing says which of them takes the spare width.
- A run of the smoke tests leaves more than a dozen small files in `~/Library/Preferences`, one for each private preferences domain (`com.tursora.*smoke*`, `Tursora.*Smoke*`): `removePersistentDomain` empties a domain, and the preferences daemon writes the empty file back. Runs since September left some 6,800. Volatile preferences for the suites would avoid them.

## Search limits and follow-ups

- Standalone recursive name search, Spotlight content search, AND conditions on type / date, and persisted saved searches are implemented. See [research and verification](research/search.md).
- Broader scopes and incremental live results will be assessed later; Finder `.savedSearch` interchange, searching inside ZIPs, and ratings / tags are out of scope for this round. Unindexed content is searched by reading the files (`Using: Scan Files`, D85) rather than by building a full-text index. Both a single result set and the Spotlight candidates are capped at 50,000 items; a real positive Spotlight content-search hit is still to be verified separately; Scan Files has real-file smoke coverage.

- Still to assess: the order of the sources when moving / deleting with a symbolic link and `link/child` both explicitly selected, since moving the link first invalidates the descendant path. Search does not traverse links, so this round's search results cannot produce that combination; an ordinary expanded view or the clipboard still can.

- Folders locates entries under the Home root by a directory's actual spelling; when a valid path is typed in with different casing, file browsing works, but making the tree selection follow still requires handling the volume's real file identity, and cannot simply lower-case every path.
