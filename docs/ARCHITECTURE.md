# Architecture

This is the map of the code: what the parts are, what each one owns, how they talk, and the rules that hold everywhere. The intended behaviour is in [SPEC.md](SPEC.md), the reasons in [DECISIONS.md](DECISIONS.md), and how to build and test in [DEVELOPMENT.md](DEVELOPMENT.md). What a type does in detail is written at its declaration; this document does not repeat signatures.

## 1. Modules

| Target | What it is |
|---|---|
| `TursoraKit` | The whole application as a library. Its only public API is `TursoraApp.run()`. |
| `Tursora` | The executable that ships: one line that runs it. |
| `TursoraSmokeTests` | The same application run headless and driven by its suites (§8). |

Dependencies: SwiftTerm (the terminal) and Sparkle (updates), both pinned to an exact version. The interface is built in code, without nibs or storyboards.

`TursoraKit` has four parts; the two large ones are split into feature folders:

```
App/        launching, the application delegate, saving the workspace
Commands/   the menu bar, shortcuts, the command palette
Model/      Browsing  Operations  Archive  Search  Terminal  Rendering  Workspace  Settings  Support
UI/         Window  Tabs  Browser  FileViews  Location  Panels  Info  Tasks  Settings  Shared
```

**`Model/` never refers to the other three,** and creates no view: everything in it can be tested without a window. `UI/` changes files only through it. It leaves listing and reading contents to it, but asks the system itself for small facts about one item: a display name, an icon, a type, whether it exists. `Commands/` says which commands there are and what key each has; what a command does is written in `UI/`.

## 2. Objects at runtime

```
AppDelegate                               windows, session, quitting
├─ MainWindowController ×N                one window; answers for its active pane (BrowserHost)
│  ├─ WindowToolbar, FilterField          toolbar items; the search field
│  ├─ SidebarPane → SidebarViewController Places, and the Folders panel below them
│  ├─ PreviewPane, TerminalPane           parts that come and go around the tabs
│  └─ TabsController                      tab bar, open tabs, recently closed tabs
│     └─ TabPage ×tabs                    one or two panes, which one is active
│        └─ BrowserViewController ×pane   one browsing pane
│           ├─ DirectoryModel             the rows: listing, sorting, grouping, filtering
│           ├─ PaneNavigator              where the pane is, its history, opening ZIPs
│           ├─ PaneViewSettings           how it shows a folder, and saving that
│           ├─ ViewRestorer               selection and scroll position when rows are replaced
│           ├─ ListingRefresher           when to list again
│           ├─ SearchSession              its search
│           ├─ ArchiveReader              bytes out of a ZIP
│           ├─ BreadcrumbBar, SearchPanelController, PaneNoticeArea, StatusBarView
│           └─ fileView: FileViewController  list, icons or columns
├─ InfoWindowController ×open             Get Info, Summary, Inspector
├─ TransferTasksWindowController.shared   shows TransferTaskCenter's operations, asks about conflicts
└─ SettingsWindowController

Shared services: ArchiveWorkspace (mounted ZIPs), TransferTaskCenter (running operations),
DirectoryViewPropertiesStore, WorkspaceSessionStore, AppPreferences, TerminalPreferences, TrashOrigins,
ThumbnailProvider, AppUpdater
```

- **A part owns what it remembers.** `MainWindowController` and `BrowserViewController` put their parts together and carry the menu commands; state lives in the part it is about. A part holds its owner `unowned` or `weak` and calls it directly; a view knows nothing of its owner and reports through closures.
- **The active pane** is `tabs.currentPage.active`. The toolbar, the sidebar's selection, the window title, the preview, the terminal and the Inspector follow it. Each pane has its own address bar, search and status bar, so both sides of a split stay usable.
- **`BrowserHost`** is all a pane knows about its window.
- **`FileViewController`** is what a pane knows about a file view, but for the list's header, open folders and sideways scroll position: the base class of the list, the grid and the columns, which holds what the three share. The list is always there; icons and columns are created on first use and only the current one is mounted.
- **The terminal belongs to the window,** not to a tab. Hiding it detaches the view and keeps the session.

## 3. Where things are

| Folder | What is there |
|---|---|
| `App/` | `TursoraApp` starts it. `AppDelegate` opens windows, takes files from the Finder and the Dock, and asks before quitting. `WorkspaceAutosave` captures and saves the session. |
| `Commands/` | `MainMenu` is the menu bar, in the order it is shown. `KeyCommand` lists the commands that only have a key. `ShortcutCatalog` reads both; `ShortcutStore` holds what the user has bound, `ShortcutDispatcher` sends a key to its command, `CommandPalette…` searches them. |
| `Model/Browsing` | `FileItem` and `FileProvider` (one item, one listing), `DirectoryModel` with `Arrangement`, `Grouping` and `FolderSizes` (the rows of a pane), `ViewMode`, `ListColumn`, `ZoomLevel`, `NavigationHistory`, `PlacesModel`, `FileInfo` (Get Info), path completion, the directory watcher. |
| `Model/Operations` | `FileOperations` changes files; what the Info window edits of one item (lock, hidden extension, comment, permissions) `FileInfo` writes at once, without undo. `FileChange` is what an operation did and how to undo it. `TransferEngine` and the `Transfer…` files copy and move; `TransferTask` and `TransferTaskCenter` run them. `DirectoryChanges`, `DragAndDrop` (the drop rules), `BatchRename`, `TrashLocation`, `TrashOrigins`. |
| `Model/Archive` | `ArchiveWorkspace` says where a location is (`locate`) and keeps ZIPs mounted. `ArchiveListing` reads the table of contents with the archive tool, `ZIPCentralDirectory` adds dates and encryption, and `ArchiveTree` is the folder tree made of both. `ArchiveWorkspaceRequests` asks for bytes when they are wanted, and the `ArchiveMaterializer` of each ZIP brings them. `ArchiveExtraction` and `ArchiveCompression` are the two operations, `ArchiveTool` runs `bsdtar` and `ditto` and reads what they say. |
| `Model/Search` | `SearchRequest` (what is asked, and saved), `SearchSession` (one pane's running search), `SearchBackend` and `ContentScanner`. |
| `Model/Terminal` | `TerminalShellIntegration` (the prompt hooks), `TerminalDirectorySync` (the private channel), `TerminalFolderFollowing` (who follows whom, as a value), the process and its activity, the preferences. |
| `Model/Rendering` | Thumbnails, text excerpts and Markdown. |
| `Model/Workspace` | `WorkspaceSession` and its store, tab titles and the layout of the tab strip. |
| `Model/Settings` | `AppPreferences`, the view settings per folder, the default file manager, updates. |
| `Model/Support` | What everything else uses: where preferences and files are kept, `RunMode`, when two URLs are the same item (`ItemPath`), cancellation, tolerant decoding, system calls. |
| `UI/Window` | `MainWindowController`, its commands (`WindowCommands`) and its parts. `WindowPlacement` decides position and size. |
| `UI/Tabs` | `TabsController`, `TabPage`, the tab bar, and `TabSnapshot`, which is what a tab takes along to a new window. A closed tab is kept whole, for Reopen Closed Tab. |
| `UI/Browser` | `BrowserViewController`, its parts, its menu commands with their validation (`BrowserCommands`), and what they do by subject (`BrowserNavigation`, `BrowserFileOperations`, `BrowserTransfers`, `BrowserUndo`, `BrowserRename`, `BrowserSelection`, `BrowserSearch`, `TrashBrowser`). `FileCommand` and `FileContextMenu`. |
| `UI/FileViews` | The three file views and the inline rename each of them has. |
| `UI/Location` | The address bar, its path field and completion, the search panel. |
| `UI/Panels` | Sidebar, Folders panel, preview, terminal. |
| `UI/Info`, `UI/Tasks`, `UI/Settings` | The Info windows, the File Operations window and the server prompt, the Settings window. |
| `UI/Shared` | `Alerts`, and the views and helpers more than one feature uses. |

## 4. Where to make a change

The compiler points at most of what is missing, because the enumerations below are switched over without a `default`. What it does not see is said in each entry.

- **A command on files** is a case of `FileCommand` with its wording, symbol, when it applies, what it does and the action of its menu row. Put it in each list of `FileContextMenu` it belongs to (items, items in a ZIP, items in the Trash), and in `MainMenu` if it belongs there. The `@objc` method that runs the case is on the pane, or on the window if the command must work while the sidebar has the focus. The toolbar's More menu lists its cases in `MainMenu.actionsMenu`. The command palette and the Shortcuts settings read the menu bar.
- **A command of the window** is an `@objc` method of `MainWindowController` in `WindowCommands`, a row in `MainMenu`, and a line in `validateMenuItem` if it is not always available.
- **A command with a key and no menu row** is a `KeyCommand`, listed in `KeyCommand.all`.
- **Every command's name is saved** with the user's shortcut: the name of a menu command's method, the `id` of a `KeyCommand`. A new one joins `publishedCommands` in the smoke tests, which fail until it does.
- **A sort key or a list column** is a case of `DirectoryModel.SortKey` and of `ListColumn`, a comparison in `Arrangement` and the text in `ListColumn.text`. The header, its menu, the View menu, View Options and the saved settings follow from the cases. The checks in "Sort columns and sizes", "View options and column widths" and `publishedCommands` spell the lists out and take the new title. A **group** is a case of `GroupKey` and its buckets in `Grouping`.
- **A file view** is a subclass of `FileViewController`, a case of `ViewMode` with its `@objc` command, its zoom steps in `ZoomLevel`, a zoom field in `DirectoryViewProperties` and a line in `BrowserViewController.view(for:)`. Every member of the base class that stops with `isAbstract` is its to write; one that is missing stops the app, not the compiler. Its native view passes on the wheel, pinch, keys, focus and changes of backing scale (`handleScroll`, `handleMagnify`, `handleKey`, `onFocus`, `backingScaleMayHaveChanged`), and the controller reports the selection, double and middle clicks, drops and the start and end of a drag; `FileOutlineView` and `FileListViewController` show all of it. "View modes and groups", "Everyday commands", "Drag and drop" and "Column view" check every mode.
- **Something remembered per folder** is a property of `DirectoryViewProperties` with a default for older files, and a line in its `init(from:)`: without one it is saved and never read back. Add it to the complete document in the suite's saved-format check. It is changed through `PaneViewSettings.change` and applied by `syncFileView`.
- **Something remembered with the window** is a field with a default in the `Workspace…State` it belongs to, again with a line in that type's `init(from:)`. A pane's and a tab's are captured and restored in `WorkspaceSessionUI`, the window's in `MainWindowController`.
- **A preference** is a property of `AppPreferences`, for an on/off setting backed by a `Flag`, which starts on, and a control in the settings page it belongs to, added to the page's rows. What depends on it observes `.tursoraPreferencesChanged` itself: a pane does so in its own `observers`, because a closed tab keeps its panes and the window no longer reaches them.
- **An operation that changes files** is a function of `FileOperations`. What it did becomes a `FileOutcome`, which the pane passes to `finish(_:actionName:)`; that registers the undo, tells the other panes, selects the result and reports what failed. A new kind of change is a case of `FileChange` with its inverse in `FileOperations.undo`.
- **A check** goes into the suite of its feature, or a new `SmokeSuite` listed in `SmokeRunner` ([DEVELOPMENT.md](DEVELOPMENT.md)).

## 5. How things happen

**Going to a folder.** `PaneNavigator.navigate(to:)` saves the view state of the history entry on screen, makes the location logical, pushes it and *arrives*: `BrowserViewController.list` picks up the folder's view settings, starts a watcher and asks `DirectoryModel` to load. The listing runs off the main thread, and a newer one makes an older one's result worthless. When it lands, `ViewRestorer` decides what is selected and where the view is scrolled: what an operation asked for (`selectWhenListed`) comes first, then a saved session's state, then what the history entry remembers. If the rows are of the folder already on screen and nothing was asked for, what the user has selected and scrolled to stays. The location change travels up by closure, pane → page → tabs → window, and the window brings toolbar, sidebar, preview and terminal along.

A new pane goes to its first location one run-loop pass after it is made, so that its owner can connect the closures first. A navigation asked for in between wins.

**Going into a ZIP.** A location inside a ZIP has to be mounted first. `ArchiveWorkspace.prepare` reads the table of contents off the main thread; several panes may wait for the same one, each with its own subscription, and the last to cancel stops the work. The pane keeps its rows and shows a notice with Cancel until then. Nothing is pushed to the history before the ZIP is open. When the location comes from the history, the cursor has already moved, and every way out but success puts it back. Closing a tab suspends the pane, reopening it resumes. A ZIP stays mounted while a pane shows it or work holds it and is let go a minute later ([DECISIONS.md](DECISIONS.md) D103).

**The rows change underneath.** FSEvents and `DirectoryChanges` both end in `ListingRefresher`, which asks whether the folder is on screen, waits for the burst to be over and lists again. A refresh never replaces a navigation's own listing. Selection is read when the new rows arrive rather than when the refresh was asked for, so nothing the user does meanwhile is undone. A search runs its query again instead.

**A file operation.** The command goes to `FileOperations` with the files it was about when it was chosen, not with whatever is selected later. Copying, moving, compressing and extracting run as tasks in the File Operations window on their own worker; conflicts are asked there without blocking the other tasks. On success the pane registers one undo group on the undo manager it captured at the start, selects the result once it is listed, and posts `DirectoryChanges`, which refreshes every other pane and Info window that shows one of the folders.

**Copying and moving, underneath.** The engine scans, copies in bounded blocks into a private folder on the destination's volume, applies the metadata and then publishes each item with one exclusive rename, so a half-copied file is never visible under its name. A move on one volume is a rename. Across volumes the source is retired in the same step that publishes the copy. Every step is recorded in a journal, which undo and redo replay; the journal remembers size and date of what it published and refuses to take away something edited since. What it displaced stays in a recovery folder as long as undo needs it.

**Sorting, grouping and filtering** change what `DirectoryModel` makes of the items it already has; a **search** gives it other items. All end in one `onChange`, on which the view reloads. Folder counts and sizes arrive the same way but leave the scroll position alone.

**The terminal and the browser** follow each other through a hook at the shell's own prompt: it reads the folder to go to from a private file, and reports where it is over OSC 7. Nothing is ever typed into the shell. A folder the shell is already in is not asked for ([DECISIONS.md](DECISIONS.md) D125).

**Quitting** asks first if a terminal task is running; Cancel leaves everything as it was. Then the session is captured once, the transfers are cancelled, and transfer workers, archive workers and shells are waited for before the process ends.

## 6. Rules that hold everywhere

**Locations are logical.** A path into a ZIP leads through the ZIP itself (`…/Photos.zip/2024/a.jpg`), never through the private copy its bytes are read from. `PaneNavigator` makes a location logical on the way in, `ArchiveFileProvider` lists logical rows, and so the model, history, tabs, sessions and views need not ask. Only code about to read bytes asks `ArchiveWorkspace` for a readable file.

**The same item** is judged by path (`URL.isSameItem(as:)`, and `URL.itemPath` as a key), not by `URL ==`: the same folder comes with and without a trailing slash.

**Closures inside, notifications across.** A parent hears of its child by closure. What concerns several panes or windows is a notification:

| Notification | Says |
|---|---|
| `.tursoraDirectoriesChanged` | an operation changed files in these folders, and renamed these items; posted by `DirectoryChanges` only |
| `.tursoraSelectionChanged` | a pane selects something else, or shows another folder |
| `FileClipboard.cutDidChange` | other items are marked by Cut |
| `PaneViewSettings.didChange` | a pane's view settings changed |
| `DirectoryViewPropertiesStore.didChange` | a folder was reset to the default, the default or the policy changed, or saving failed or works again |
| `.tursoraPreferencesChanged`, `.tursoraShortcutsChanged`, `.tursoraTerminalPreferencesChanged` | the user changed a setting |
| `WorkspaceSessionStore.didChange`, `.tursoraWorkspaceSaveRequested` | saving the session failed or works again; the user asked to retry |
| `PlacesModel.didChange`, `SavedSearchStore.didChange`, `AppUpdater.didChange` | the sidebar's places, the saved searches, the state of an update |

**Commands** of the menu bar are found on the responder chain; its rows have no target. A command of the window (tabs, navigation, panels) is a method of `MainWindowController`, so it works wherever the focus is. A command on files is a row of `FileCommand`, which holds its wording, when it applies and what it does for every place that offers it. The names of the `@objc` methods are the keys under which shortcuts are stored: renaming one loses the user's shortcut.

**A menu keeps its targets.** What a context menu is about is fixed when it opens. The clicked item is the target unless it belongs to the selection.

**One operation, one undo.** `BrowserViewController.finish` registers one group per operation; undoing it is an operation in turn, which registers its own inverse and tells the other panes. The entry keeps its pane alive, because the window's undo manager outlives a closed tab; closing the window clears it.

**No dialog on a headless run.** Alerts, and the panel that chooses an application, go through `Alerts`. Errors that belong to a place are shown in that place: in the pane's notice, in the settings page, in the task's row.

**What outlives its request is checked when it returns.** Every asynchronous result carries a generation, a token or an identity, and is dropped when something newer has taken its place.

**Appearance.** A layer stores resolved colours. A view that gives its layer a colour derives from `AdaptiveLayerView`, which resolves it again when Light or Dark changes.

## 7. What is stored, and which thread does what

| Where | What |
|---|---|
| `~/Library/Application Support/Tursora/DirectoryViewProperties.json` | view settings by folder path, the default and the policy |
| `~/Library/Application Support/Tursora/WorkspaceSession.json` | windows, tabs, panes, their searches, selection and scroll positions |
| `~/Library/Application Support/Tursora/TrashOrigins.json` | where the items Tursora trashed came from |
| UserDefaults | everything in Settings, `keyboardShortcutOverrides.v1`, `terminalPreferences.v1`, saved searches, the order of the favourites, which Info sections are open, the window frame (`TursoraMainWindow`) |
| the browsed folders | nothing but what the user asks for |

These names and the raw values in them are read by the next version, so they never change. A store takes from a damaged file what can still be used. A file it cannot read, or one of a later version, stays untouched until there is something new to save; the session's stays until the user retries in Settings or turns restoring off and on. A folder is remembered under its canonical path, without inode or bookmark: a moved folder starts from the default.

AppKit, the models' state and every callback belong to the main thread. Off it run listings, folder sizes, thumbnails, searches, path completion, the archive tool and one worker per file operation; each delivers on main and is checked against what is wanted by then (§6). The view settings are written a moment later by a serial queue and flushed before the process ends; the Trash origins and the session are written at once. A subfolder that is opened in the list or the columns, moving to the Trash, renaming, and the Info window's own edits are done on the main thread.

## 8. The smoke test

`TursoraSmokeTests` is the application itself, started headless with preferences and files of its own, and driven through real windows. Every suite makes the windows it needs and closes them, so it can run alone, in any order. Most model types are also checked as plain values. How to run, write and debug suites is in [DEVELOPMENT.md](DEVELOPMENT.md).

## 9. Outside the application

### Application icon export

`app/Resources/AppIcon-artwork.png` retains the original square two-pane tail-fin artwork. `app/tools/render-icon.swift` draws it at the same canvas-relative scale and position into a cleared 1024 × 1024 CoreGraphics bitmap, clipped to a rounded rectangle at `(80, 80)` with size `864 × 864` and corner radii `192`. The exporter produces an antialiased transparent exterior without adding shadows, strokes or another background tile. The geometry is application-owned and is not described as Apple's exact mask.

`app/tools/make-icon.sh` runs that exporter to write `AppIcon.png`, then resizes with `sips` and creates the ICNS family with `iconutil`. `make-app.sh` invokes it before the Swift build so each package regenerates the PNG and ICNS from the retained artwork, then includes `AppIcon.icns` in `Contents/Resources` through `CFBundleIconFile`. README and the product page use the same transparent PNG. This is the existing manual SPM bundle pipeline; it does not use an Xcode icon catalog or Icon Composer. Historical generation prompts are labeled in `app/Resources/icon-prompt.txt`; diagnosis and verification are recorded in [the icon evidence](research/app-icon-edges.md).

The product page's brand, hero and download icons use CSS `drop-shadow` following the PNG alpha. They do not add rectangular borders, `box-shadow` or CSS corner clipping that would reintroduce an outer square around the exported silhouette.

### Product page

`site/` is a separate bilingual static product site for editable paths, split panes and read-only ZIP browsing. `index.html` is the English default and `zh.html` is Chinese; visible language links work without JavaScript or automatic language detection. It does not participate in the Swift executable or application packaging.

| File | Responsibility |
|---|---|
| `site/index.html` / `site/zh.html` | English and Chinese product copy, matching section IDs, three workflow panels, installation steps and screenshot references. All workflows and language links remain accessible without JavaScript. |
| `site/styles.css` | Responsive layout, focus states and reduced-motion presentation. |
| `site/main.js` | Shared progressive enhancement for the workflow selector and screenshot dialog, with localized labels from each page, keyboard controls and focus restoration. |
| `site/build.py` | Python 3.9+ standard-library build, canonical asset copying and validation of both pages, matching IDs, language links, localized viewer/accessibility labels and local references; recreates only `site/dist/` and rejects a symlink at that output path. |
| `.github/workflows/pages.yml` | Builds and validates relevant PRs; publishes `site/dist/` from `main` through GitHub's official Pages artifact/deployment actions. Only the deployment job receives Pages write and OIDC permissions. |

The icon comes from `app/Resources/AppIcon.png`; three workflow screenshots and the installer image come from `docs/images/features/`. The split screenshot serves both the hero and its feature panel. Build output contains both HTML pages, shared CSS/JavaScript, the unchanged English `install.md` guide and one copy of each asset, with relative references for subpath hosting. No Node packages, remote fonts, tracking, embedded external libraries or build-time network requests are required. External links point to GitHub; the builder does not validate live access or artifact availability. Build and browser-review instructions are in [site/README.md](../site/README.md); bilingual validation is recorded in [the site guide](../site/README.md), while earlier deployment stages remain in [the Pages research record](research/github-pages.md).

### Software update service and release feed

The production driver uses Sparkle's main-thread APIs and KVO for scheduling, user defaults, download/install UI and relaunch. Initial defaults live in `Info.plist`: automatic checks on, automatic downloads off, optional system profile off, and signature verification before extraction on. Sparkle's default interval is one day. The app does not set these preferences at startup or keep duplicate keys in `AppPreferences`. Turning off automatic checks disables automatic-download eligibility; the stored download choice survives and takes effect again when checks resume. Existing downloaded or deferred-install updates follow Sparkle's lifecycle.

`make-app.sh` copies the complete `Sparkle.framework` to `Contents/Frameworks` with `ditto`, preserving symlinks, executability, signed helpers and XPC services. The executable has an `@executable_path/../Frameworks` runtime search path; packaging removes SwiftPM's development-directory paths before signing. The script signs only the outer app with its existing ad-hoc signature, then validates the fixed feed URL, public key, defaults, runtime paths and embedded components through `update-metadata.py`. It does not re-sign nested helpers with `--deep`.

`make-dmg.sh` converts the complete app into a compressed HFS+ DMG with a Tursora-to-Applications arrow layout. `dmg-settings.py` writes a 640 × 280 icon window, 128 px icons at `(140, 120)` and `(500, 120)`, and the `/Applications` symlink. The background license lives at the volume root so the signed app remains unchanged. Python 3.10+ runs the hash-pinned wheels from `dmg-requirements.txt` in `.build/dmg-tools`; CI sets up Python 3.13. The script mounts the image read-only and validates the app and saved layout without controlling Finder.

Stable releases include the DMG directly and `appcast.xml` as release assets. `SUFeedURL` points to `https://github.com/zerolfx/Tursora/releases/latest/download/appcast.xml`; each feed contains one current stable item with embedded notes, an immutable versioned DMG URL, minimum macOS and arm64 requirements, size and Ed25519 image signature. `make-appcast.sh` invokes Sparkle's tools, passes signing material through stdin, verifies the output metadata and image signature, and copies the feed into release assets. The XML itself is not signed (`SURequireSignedFeed` is unset). No delta updates or prerelease channel are generated. The historical 0.1.0 ZIP asset is not rewritten.

`CFBundleVersion` defaults to the source commit's Unix committer timestamp, avoiding unrelated Build/Release workflow run-number sequences. Stable publication rejects a non-increasing semantic version and, when the previous release has an appcast, a non-increasing build. Public key material is versioned in `app/Resources/SparklePublicKey.txt`; private material belongs in the maintainer's Keychain and the repository's `SPARKLE_PRIVATE_KEY` Actions secret. Configuration and actual release status are recorded separately in [the update research](research/app-updates.md) and [release instructions](RELEASING.md).

### Homebrew tap and screenshot gate

`Casks/tursora.rb` installs a pinned, checksum-verified public application asset through Homebrew's ordinary `app` artifact. It preserves quarantine and does not modify security settings or delete user state on uninstall. `update-homebrew.py` generates the cask from saved published-release JSON, the release checksum file and the actual downloaded archive; it requires stable immutable URLs and byte/size/digest agreement. The Homebrew workflow tests this checkout as a tap on a disposable macOS runner. See [the distribution record](research/homebrew.md).

The site builder runs the standard-library `screenshot_alpha.py` gate over every canonical screenshot before copying its three displayed images. PNG signature/CRC/decoded-size and RGBA corner/antialias checks reject flattened captures; existing CSS stays transparent. `prepare-screenshots.swift` remains the deterministic macOS preparation path with protected-pixel equality. Its measured-edge fallback only tries a corner's already measured top/side foreground when a nearby colored badge defeats diagonal sampling; the residual/contrast limits and editable geometry remain unchanged. See [the screenshot audit](research/screenshot-audit-2026-09-13.md).
