# Default folder handler on macOS 26 (issue #38)

2026-12-14. Why **Set Tursora as Default** fails on macOS 26 and later for a correctly installed copy, which routes were measured, and what Settings does now. It recognises the refusal (D114) and claims the role macOS still honours, the file viewer (D115).

**Outcome in one line:** folders still open in Finder — no route measured lets any application take `public.folder` — but every application's Show in Finder, Reveal in Finder and `open -R` now come to Tursora once the user accepts.

## The report

[Issue #38](https://github.com/zerolfx/Tursora/issues/38), Tursora 0.5.0 on macOS Tahoe, Apple Silicon. The copy in `/Applications` (with an identical second copy in `~/Applications`) showed "Folders open in Finder.app." with the button enabled. Pressing it raised "Tursora could not become the default." over "The file couldn't be opened." `open -b com.tursora.Tursora ~` opened the folder in Tursora.

The button was enabled, so `DefaultFileManager.locationProblem()` returned nil. This is not the translocated or read-only case that 0.4.3 diagnoses ([0.4.3 record](release-0.4.3.md)), and another location heuristic would not have caught it.

The reporter also wrote `NSFileViewer` and a `public.folder` `LSHandlers` entry by hand and saw Finder keep opening folders after a restart. They do not say how they tested it. Double-clicking a folder in Finder never consults the handler, so that result is not used as evidence here.

## First round: the supported call

macOS 26.7.2 (25G332), Apple Silicon. A command-line probe called `NSWorkspace.setDefaultApplication(at:toOpen:)` and printed the whole `NSError`, including its underlying error.

| Target | Type | Result |
|---|---|---|
| `Finder.app`, which already holds the role | `public.folder` | `NSCocoaErrorDomain` 256, "The file couldn’t be opened.", with `NSUnderlyingError` = `NSOSStatusErrorDomain` **-50** (`paramErr`); handler unchanged |
| Ad-hoc-signed stub, Editor role, already the handler | an exported, made-up type | success, no prompt |
| Ad-hoc-signed stub, Viewer role, not the handler | the same made-up type | macOS put up its own confirmation; the probe stopped waiting after 20 s without an answer |

What this shows:

- **The call works on this system for an ordinary type.** It succeeded outright for an ad-hoc-signed bundle in an ordinary location. For a different bundle that claims the type only as a Viewer, it got as far as the user's confirmation instead of failing.
- **It refuses `public.folder` with a parameter error even when the target is Finder**, which already holds the role. So the refusal is about the type, and no change to how Tursora is signed, declared or installed can avoid it.

**Inferred in this round:** that Tursora's own request fails with the same underlying `paramErr`. The reporter's message is identical, but only its top-level text is known. The packaged build later confirmed it indirectly: it took the refusal path, which only that error shape reaches (see [Computer-use verification](#computer-use-verification)). The error itself was never logged. The probe ran as a command-line tool, not inside an application bundle; the ordinary-type rows show that this context can set handlers.

## Another file manager

QSpace Pro 6.3.2, installed on the same machine, declares `public.folder` with role Editor and `LSHandlerRank` Alternate. `strings` on its binary shows both `setDefaultApplicationAtURL:toOpenContentType:completionHandler:` and `defaults write` commands that set `NSFileViewer` and add a `public.folder` `LSHandlers` entry. Shipping the manual route next to the supported call suggests QSpace met the same refusal. The second round below measured both halves of that manual route: the `LSHandlers` entry has no effect for folders, and `NSFileViewer` works for reveals only.

## Second round: every route

macOS 27.2.1 (26B131), Apple Silicon, the owner's machine, with the owner's permission to change and restore its settings. Every change below was undone and read back; the end state matched the baseline: Finder holds `public.folder`, there is no `NSFileViewer` key, and no folder entry in `LSHandlers`.

The probes were command-line tools, plus a stub application `me.probe.FolderStub`. The stub was ad-hoc signed, built for macOS 14, and installed in `~/Applications`; it logged every Apple event it received with all its parameters. A stub built without `-target …macos14.0` was registered as "launch-disabled", because this toolchain's default deployment target is macOS 28.

Two observables per row: what `LSCopyDefaultRoleHandlerForContentType` and `NSWorkspace.urlForApplication(toOpen: .folder)` report, and which application actually received a plain `open <dir>`.

| Route | Target | Result |
|---|---|---|
| `setDefaultApplication(at:toOpen: .folder)` | Finder | 256 over `paramErr` (-50); handler unchanged |
| the same | the stub, Viewer | 256 over -50 |
| the same | the stub, Editor, `LSHandlerRank` Owner | 256 over -50 |
| `LSSetDefaultRoleHandlerForContentType(public.folder, all, …)`, deprecated | Finder, Tursora, the stub (Viewer, and Editor + Owner) | **-50** every time; handler unchanged |
| `LSHandlers` entry for `public.folder`, bare as `defaults write -array-add` writes it, and fully formed with modification date and preferred versions | the stub, Viewer, and Editor + Owner | ignored: both reads say Finder, and `open <dir>` goes to Finder, before and after the per-user `lsd` is restarted |
| control: the same fully formed `LSHandlers` entry for `public.plain-text` | the stub | **honoured at once**, without restarting `lsd`; removed again |
| `NSFileViewer` = the stub (global domain) | `NSWorkspace.activateFileViewerSelecting([file])` | the stub received `aevt/odoc` with the file |
| the same | `NSWorkspace.selectFile(_:inFileViewerRootedAtPath:)` | the stub, `odoc` with the file |
| the same | `open -R <file>` and `open -R <dir>` | the stub, `odoc` with the item |
| the same | `NSWorkspace.open(<dir>)` and `open <dir>` | **Finder**; the stub received nothing |

What this shows:

- **The folder role is closed to every route.** LaunchServices refuses `public.folder` in both setters and ignores a stored `LSHandlers` entry for it. The same entry for an ordinary type takes effect immediately, so the system does read the preference; it treats folders as a special case. Declaring the type as Editor with rank Owner, which the reporter pointed at by quoting `roles: Viewer`, changes nothing. This matches the reporter's own result after a restart.
- **The file viewer still works.** AppKit names the replacement in its own strings (`Finder replacement %@ not found; "defaults delete -g NSFileViewer" to remove`, found with `strings` on the shared cache). Every reveal call reached the stub. It covers the reveal family only, never a folder being opened.
- **A reveal is an ordinary open.** It arrives as `aevt/odoc` with a bookmark of the item and `'aapd':1`. That is the same event, byte for byte in its parameters, as `open -b <id> <dir>` or a Dock drop. A revealed folder therefore cannot be told apart from an opened one, while a revealed file can be shown selected in its parent.

**Not observed:** whether a system confirmation was left on screen by the plain-text control. `LSSetDefaultRoleHandlerForContentType(public.plain-text, …)` aimed at the stub returned 0, but the handler did not change. `CoreServicesUIAgent`, which shows such prompts, was running, and computer use is not allowed to look at it.

## What changed

- **Refusal recognition (D114).** `DefaultFileManager.isSystemRefusal(_:)` recognises the measured shape: `NSCocoaErrorDomain` 256 with `paramErr` underneath. `failure(from:)` turns it into `Failure.refusedBySystem`. Any other error passes through untouched, so an unexpected failure still shows the system's own words.
- **The file viewer (D115).** After a refusal, Settings asks whether Tursora should be where other applications show a file. Tursora asks itself, because macOS asks nothing here. The alert names what changes — Show in Finder, Reveal in Finder, `open -R` — and what does not: folders opened any other way. On "Use Tursora for Show in Finder" it writes `NSFileViewer` = its bundle identifier into the global domain through CFPreferences, then reads it back. On a system that grants the folder role, holding it brings the file viewer along without a second question.
- **Use Finder Again** appears while Tursora holds either role. It removes `NSFileViewer` only when the key names Tursora; another file manager's claim is left alone. Where Tursora holds the folder role, which macOS 26 never grants, it also asks macOS to give that role to Finder.
- **The settings line** reports both roles. Before a refusal it reads "Folders open in Finder." After one it reads "Folders open in Finder. macOS does not let any application change that." It ends with either "Show in Finder in other applications opens Tursora." or the Dock-icon and `open -a` advice. After a refusal the button reads "Use Tursora for Show in Finder" and goes straight to Tursora's question without asking macOS again. It rests once there is nothing left to claim. The state is still a pure function, `DefaultFileManager.settingsLine(holdsFolderRole:isFileViewer:...)`.
- **Incoming items.** `AppDelegate.application(_:open:)` groups what arrives with the pure `IncomingOpen.targets(for:)`. A folder is browsed. A file, package, symbolic link or ZIP is shown selected in the folder that holds it, and items sharing a folder share one window. `BrowserViewController.reveal(_:in:)` navigates at once and selects the items when that listing arrives. A later navigation cancels the pending selection. A Dock drop of a file benefits as well: it used to open the folder with nothing selected, and an application dropped on the icon used to be entered like a folder.
- Tursora itself has no Show in Finder command, so becoming the file viewer cannot send a reveal back into Tursora in a loop. A future one must address Finder explicitly rather than call `activateFileViewerSelecting`.

## Automated verification

- Debug build clean with Swift 6.2.4 and the Command Line Tools, using a plain `swift build`. The Swift 6.4 note in [DEVELOPMENT.md](../DEVELOPMENT.md) comes from the first round's machine.
- `SettingsSmokeTests`, `== default folder handler: system refusal ==`:
  - the measured error is recognised; near misses are not; the mapped message names both workarounds;
  - every combination of the line: refused or not, file viewer or not, folder role or not, a location problem, a request outstanding;
  - the file viewer setting in memory: claim, read-back, case-insensitive identity, hand-back, another file manager's claim left alone, and a write that does not stick;
  - the real setting is only ever read, and it agrees with `UserDefaults`' global search list;
  - the UI path:
    - an unrecognised failure asks nothing;
    - a refusal asks, and declining changes nothing;
    - pressing again asks without a second LaunchServices request;
    - accepting makes Tursora the file viewer and shows Use Finder Again;
    - a press with nothing left to claim only explains;
    - Use Finder Again removes Tursora's key but not another application's;
    - an accepted system request brings the file viewer with it, and a declined one does not.
  - A headless controller keeps the file viewer in memory, so the suite never writes the real key.
  - The row of buttons sits directly under the line. This check was added after the packaged build showed the opposite. It fails without the fix (row 128 pt tall for a 24 pt button) and passes with it.
- `DockMenuSmokeTests`, incoming items:
  - the pure grouping: order, duplicates, a folder next to its own item; packages, links and missing paths are not browsed;
  - the open path end to end in Details, Icons and Columns: one window per folder, the folder's own view mode, the files selected, a browsed folder with nothing selected, and a later navigation cancelling a pending selection.
- Full suite: three consecutive runs green on this machine (results in the commit message). The runner kept the test process frontmost and the display awake. One unrelated check had to be fixed first: `terminal: remote, decorated and malformed OSC paths are ignored`. This macOS's Foundation leaves `%00` encoded in `URLComponents.path` instead of decoding it to NUL, so the terminal now refuses the encoded form too.

## Computer-use verification

The packaged build (`app/tools/make-app.sh`, 0.5.0) on macOS 27.2.1, driven through the accessibility interface. Shell commands stood in for other applications.

- **Layout.** The first look found a defect the suite had not caught: the row holding the two buttons took the window's spare height, so the button floated about 100 pt below the line it acts on. The row now hugs its buttons. A smoke check measures it (see above), and the rebuilt bundle shows the button directly under the line.
- **The refusal on the real system.** Pressing **Set Tursora as Default** showed no macOS prompt. It went straight to Tursora's own sheet, titled "macOS keeps opening folders in Finder.", with the explanation and the offer and the buttons "Use Tursora for Show in Finder" and "Cancel". Settings offers this only for `Failure.refusedBySystem`, so the packaged build received the measured error (256 over `paramErr`). Any other error would have shown "Tursora could not become the default." with the system's words. The error itself was not logged.
- **Accepting.** `defaults read -g NSFileViewer` printed `com.tursora.Tursora`. The line read "Folders open in Finder. macOS does not let any application change that. Show in Finder in other applications opens Tursora." The button was disabled and read "Use Tursora for Show in Finder", with **Use Finder Again** beside it.
- **A process started before the write.** A small AppKit probe was started before Tursora was accepted, then made to call `activateFileViewerSelecting`. It read the new value and its reveal launched Tursora without a restart. LaunchServices launched `/Applications/Tursora.app` (0.4.3), one of five other copies registered under the same bundle identifier. For the rest of the session those copies were unregistered and then re-registered (see [DEVELOPMENT.md](../DEVELOPMENT.md) § AppKit pitfalls).
- **Reveals into the running build.**
  - `open -R alpha.txt`: a new window on the fixture folder with `alpha.txt` selected ("1 of 4 selected").
  - `activateFileViewerSelecting` with `beta.md` and `gamma.txt`: one window with both selected ("2 of 4 selected").
  - `open -R /System/Applications/Calculator.app`: a window on `/System/Applications` with `Calculator.app` selected, not entered.
- **Links to folders on the open path.** `open -a Tursora /tmp` and `open -a Tursora` with a user-made symbolic link to a folder both browsed the folder. The path arrives already resolved. `IncomingOpen` shows an unresolved link selected in its parent, which only matters if an event ever carries one. The previous code checked `isDirectoryKey` too, which is false for a link, so it would have opened the parent.
- **Cold launch.** With Tursora quit, `open -R gamma.txt` launched the build. It restored its saved workspace and put a front window on the fixture folder with `gamma.txt` selected.
- **After a relaunch** Settings read "Folders open in Finder. Show in Finder in other applications opens Tursora.", with **Set Tursora as Default** enabled and **Use Finder Again** shown. A refusal is not remembered across launches. Pressing the button asked macOS again and was refused. Tursora then only explained, in an alert with a single OK button, and asked nothing a second time. The line returned to the refused state with the button disabled.
- **Use Finder Again.** The key was gone (`defaults read -g NSFileViewer`: "Could not find key"). The line read "Folders open in Finder. macOS does not let any application change that. To open a folder in Tursora, drop it on Tursora's Dock icon, or run “open -a Tursora” followed by the folder in Terminal." **Use Tursora for Show in Finder** was enabled, and Use Finder Again was hidden. A following `open -R beta.md` opened no Tursora window. Finder was not captured, because this session had no grant for it.
- **Afterwards** the machine was back at its baseline: no `NSFileViewer` key, `LSHandlers` identical to the backup taken before the second round, and the same Tursora copies registered as before.

Not exercised: a Dock drop with the mouse, because the Dock is not a granted application. Also not exercised: a Show in Finder menu item in a real third-party application. That such items call `activateFileViewerSelecting` or send the same event as `open -R` is inferred, not observed.

## Not done

- **macOS 14 and 15 were not measured.** The code reacts to the error rather than to the OS version, so a system that accepts the request still gets macOS's own confirmation, and the file viewer then follows.
- **Finder's own windows are out of reach.** Double-clicking a folder in Finder, a Dock stack's "Open in Finder" and the Desktop never consult either role.
- **A revealed folder is browsed, not selected in its parent.** The event carries nothing that tells it apart from an open.
- **A revealed hidden file** is not selected while the folder hides hidden files.
- **Every reveal opens a new window,** and workspace restoration brings those windows back on the next launch (observed in the cold launch above). Reusing a window that already shows the folder is in the [roadmap](../ROADMAP.md).
- **The README settings screenshot** predates the Opening folders section. It could not be regenerated here: `screencapture` has no screen-recording permission in this session, and the accessibility captures above are not at README quality.
