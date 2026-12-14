# Default folder handler on macOS 26 (issue #38)

2026-12-14. Why **Set Tursora as Default** fails on macOS 26 for a correctly installed copy, and what Settings does about it now (D114).

## The report

[Issue #38](https://github.com/zerolfx/Tursora/issues/38), Tursora 0.5.0 on macOS Tahoe, Apple Silicon. The copy in `/Applications` (with an identical second copy in `~/Applications`) showed "Folders open in Finder.app." with the button enabled. Pressing it raised "Tursora could not become the default." over "The file couldn't be opened." `open -b com.tursora.Tursora ~` opened the folder in Tursora.

The button was enabled, so `DefaultFileManager.locationProblem()` returned nil. This is not the translocated or read-only case that 0.4.3 diagnoses ([0.4.3 record](release-0.4.3.md)), and another location heuristic would not have caught it.

The reporter also wrote `NSFileViewer` and a `public.folder` `LSHandlers` entry by hand and saw Finder keep opening folders after a restart. They do not say how they tested it. Double-clicking a folder in Finder never consults the handler, so that result is not used as evidence here.

## Measured

macOS 26.7.2 (25G332), Apple Silicon. A command-line probe called `NSWorkspace.setDefaultApplication(at:toOpen:)` and printed the whole `NSError`, including its underlying error.

| Target | Type | Result |
|---|---|---|
| `Finder.app`, which already holds the role | `public.folder` | `NSCocoaErrorDomain` 256, "The file couldn’t be opened.", with `NSUnderlyingError` = `NSOSStatusErrorDomain` **-50** (`paramErr`); handler unchanged |
| Ad-hoc-signed stub, Editor role, already the handler | an exported, made-up type | success, no prompt |
| Ad-hoc-signed stub, Viewer role, not the handler | the same made-up type | macOS put up its own confirmation; the probe stopped waiting after 20 s without an answer |

What this shows:

- **The call works on this system for an ordinary type.** It succeeded outright for an ad-hoc-signed bundle in an ordinary location. For a different bundle that claims the type only as a Viewer, it got as far as the user's confirmation instead of failing.
- **It refuses `public.folder` with a parameter error even when the target is Finder**, which already holds the role. So the refusal is about the type, and no change to how Tursora is signed, declared or installed can avoid it.

**Inferred, not measured:** that Tursora's own request fails with the same underlying `paramErr`. The reporter's message is identical, but only its top-level text is known. The probe ran as a command-line tool, not inside an application bundle; the ordinary-type rows show that this context can set handlers.

## Another file manager

QSpace Pro 6.3.2, installed on the same machine, declares `public.folder` with role Editor and `LSHandlerRank` Alternate. `strings` on its binary shows both `setDefaultApplicationAtURL:toOpenContentType:completionHandler:` and `defaults write` commands that set `NSFileViewer` and add a `public.folder` `LSHandlers` entry. Shipping the manual route next to the supported call suggests QSpace met the same refusal. Whether the manual route takes effect on macOS 26 was **not measured**.

## What changed

- `DefaultFileManager.isSystemRefusal(_:)` recognises the measured shape: `NSCocoaErrorDomain` 256 with `paramErr` underneath. `failure(from:)` turns it into `Failure.refusedBySystem`. Any other error passes through untouched, so an unexpected failure still shows the system's own words.
- The alert now says that this version of macOS does not let any application change which application opens folders, Finder included. It also says what still opens a folder in Tursora: dropping it on the Dock icon, or `open -a Tursora` followed by the folder. Both routes reach `application(_:open:)`, and the reporter confirmed the Terminal one on the system that refused.
- The settings line keeps naming the handler and adds the reason: "Folders open in Finder. macOS does not let Tursora change that. …". The button stays off for the rest of the run, because every later request would be refused the same way. A location problem is still reported first, and holding the role still wins over everything.
- The line's state is now the pure `DefaultFileManager.settingsLine(...)`. `SettingsWindowController.finishClaimingFolderRole(_:)` is split from the request, so the suite can hand it a refusal without asking LaunchServices for anything.

## Automated verification

- Debug build clean. With Swift 6.4 and the Command Line Tools, a plain `swift build` stops at SwiftTerm's `Shaders.metal`, because the Command Line Tools ship no Metal compiler. `swift build --build-system native` builds; see [DEVELOPMENT.md](../DEVELOPMENT.md).
- New checks under `== default folder handler: system refusal ==` in `SettingsSmokeTests`:
  - the measured error is recognised;
  - near misses are not: no underlying error, a different underlying code, a bare `paramErr`;
  - the mapped message no longer reads only "The file couldn't be opened." and names both workarounds;
  - unrecognised errors pass through;
  - every combination of the line's state;
  - the UI path: an ordinary failure leaves the button offered, and a refusal survives the window coming forward again;
  - a new controller starts without the refusal.
- **The full suite was not green on this machine, with or without this change.** The runner stops at the first failing suite.
  - Three runs with this change: the Settings suite passed 68 of 68 assertions each time, including all 17 new checks. Each run then stopped on a different, unrelated check:
    - `archive open: icons … never run the archive tool`;
    - `details: failed ZIP preserves the previous writable listing and selection`;
    - `transfer: transfer smoke fixtures and async operations succeed`, with EPERM on a fixture file.
  - An earlier run stopped at `shortcuts: native menu resolves the owned active pane`, where the application could not become active.
  - Two runs of unchanged `main` (1f4a484) on the same machine both stopped at the same `archive open: icons` check.
  - After clearing the `tursora-*` temporary directories, three more runs with this change still stopped on unrelated checks: `shortcuts: native menu resolves the owned active pane` twice, and `compression task: details: compression completes as a task` once. Settings again passed 68 of 68 each time.
  - So these failures come from the machine and session, not from this change. The suite still needs three green runs on a machine where it passes before this can be called verified per AGENTS rule 1.

## Not done

- **Tursora's button was not pressed on a packaged build**, and no screenshot shows the new line or alert. The refusal is driven in the suite with a constructed error of the measured shape.
- **The unsupported routes were not tried.** These are the deprecated `LSSetDefaultRoleHandlerForContentType`, and writing `NSFileViewer` with an `LSHandlers` entry, which D86 rejected. Either changes how the test machine opens folders. Whether either still works on macOS 26 is unknown; the roadmap records it as an owner decision.
- **macOS 14 and 15 were not measured.** The code reacts to the error rather than to the OS version, so a system that accepts the request still gets the confirmation path.
