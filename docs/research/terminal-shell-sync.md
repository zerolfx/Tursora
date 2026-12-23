# Two-way sync between the terminal and the browsed directory, plus bash / fish support

2026-09-13. Two things are added on top of [the one-way following in 0.2.1](terminal-navigation-0.2.1.md): first, reverse sync, so that when the shell changes directory on its own the window's current pane follows it; and second, extending the automatic sync, until now zsh-only, to bash and fish, with all three shells reporting their own directory through OSC 7.

All of 0.2.1's hard limits stay in force: **no characters are typed into the shell, no signals are sent, and the user's startup files are not modified**; the panel neither reads nor writes the filesystem, navigation still goes through `MainWindowController → BrowserViewController.navigate`, and a directory change towards the shell happens only at a safe prompt.

## Evidence and sources

- Finder's resources contain no switch wording of the "directory following" kind. `plutil -convert json -o - /System/Library/CoreServices/Finder.app/Contents/Resources/en.lproj/LocalizableMerged.strings` has 2,129 entries, of which only `N67 = "Open in Terminal"` relates to the terminal; a `strings` scan of `Base.lproj/*.nib` found no match. **The wording of the two checkboxes, "Terminal follows the browser folder" and "Browser follows the shell folder", is this project's own neutral phrasing, not Finder's**, and is recorded as inferred.
- The Dolphin evidence carries over from [the 0.2.1 record](terminal-navigation-0.2.1.md): `urlChanged()` in `terminalpanel.cpp` requires the panel to be visible. There is no `upstream/dolphin` checkout in this working tree, so **Dolphin's implementation of reverse sync was not re-checked**; the rule "sync only while the panel is visible" carries over the visibility precondition already recorded, while Dolphin's actual code for the reverse direction was not verified in this stage and is recorded as unchecked.
- The receiving side of OSC 7 comes from SwiftTerm 1.15.0: `EscapeSequenceParser.swift:530` hands OSC 7 to `Terminal.oscSetCurrentDirectory`, which passes the raw string to `hostCurrentDirectoryUpdated` when `isProcessTrusted` is true, and `AppleTerminalView` then turns it into `hostCurrentDirectoryUpdate(source:directory:)`. On macOS, `MacTerminalView.isProcessTrusted` is always `true`, and `LocalProcess` delivers on the main queue by default, so the callback arrives on the main thread.
- fish 4.0.2 also emits OSC 7 by itself whenever PWD changes: in a controlled session, a single `cd` produced two completely identical reports (see "an unchanged directory is not news" below). This stage also observed fish sending OSC 133, which SwiftTerm logs as `Unknown OSC code: 133`; it does not affect behaviour.

## Design

### Reverse sync (shell → browser)

When `TerminalPanelController.hostCurrentDirectoryUpdate` receives a local OSC 7, it updates the title hint and also hands the directory to the window through the new `onShellDirectoryChanged`; `MainWindowController.followShellDirectory` calls `browser.navigate(to:)`, that is, the current pane of the current tab. Split panes, multiple tabs and both file views all follow naturally, because this is the same navigation path as everything else. The panel itself performs no filesystem access.

Four gates guard against feedback loops and noise:

1. **An invisible panel does not drive the browser.** This matches Dolphin's visibility precondition; a hidden panel still keeps its shell, its channel and its directory display, it just no longer changes the file view.
2. **A directory equal to the one this panel has just requested is ignored.** `requestedDirectory` records the last browser → shell request. Since 2026-12-22 the first report after a request was replaced is also compared with the replaced ones: a shell can read a request just before the browser moves on, and its report then arrives late.
3. **A directory equal to the browser's current directory is ignored.** `pendingDirectory` always tracks the browsed directory; this is the strongest gate of the four.
4. **An unchanged directory is not news.** `reportedShellDirectory` separately records the directory OSC 7 reported last time. bash reports at every prompt, and fish reports twice because of its own built-in hook; the window is notified only when the directory has really changed. It has to be kept separate from `presentation.reportedDirectory`, because that one is also written by zsh's response file. Since 2026-12-22 it starts as the launch folder, and a browser request that zsh confirms counts as the last known folder too; see below.

Directories are compared with `TerminalPanelPresentation.isSameDirectory`, which compares `standardizedFileURL.path`, so that the two spellings `/tmp` and `/private/tmp` count as the same place.

### What the browser asks for, and what it takes back (2026-12-22)

The first version sent a request for every location the window announced. That broke the rule this record states below, that a manual `cd` is not dragged back:

- **The echo of the shell's own `cd`.** The shell reports B, the browser navigates to B, and the window hands B back as a request. bash and fish read it only at the *next* prompt, which is the one after the user's following `cd ../C`, and went back to B. fish, which also reports from its own PWD hook, undid every further `cd`. The checks of the first version hid this by sending an empty line after each navigation.
- **Announcements that are not navigations.** Showing, starting, clearing or closing a search, and navigating to the folder already on screen, announce the same location again to refresh the window's controls, and each one pulled the shell back.

The rules now are:

- `MainWindowController.locationChanged` hands a folder over only when it differs from the panel's `pendingDirectory`. Since 2026-12-23 it hands over nothing while the pane has not shown a location yet; see below.
- `followDirectory` sends nothing when the shell is already there. `directorySyncUpdate.state == .synchronized` means that nothing is outstanding, so a bash or fish session that has answered its request stays synchronised when the user moves on, instead of showing a wait that nothing would ever end.
- When the browser comes back to where the shell is while a request is still unread, bash and fish have it withdrawn (`withdrawRequest()` removes the file; the hooks treat a missing file as nothing to do). An idle zsh may be applying the old request at that moment, so it gets a newer request instead.
- With "Terminal follows the browser folder" off, no request is written at all, including the launch request, and `requestedDirectory` is empty. Before, gate 2 went on rejecting the launch folder for the whole session, so the browser could not follow the shell back there. Turning the switch off withdraws an unread request, and the title hint follows both switches at once.
- zsh and bash skip the `cd` when the shell already is in the requested folder. Since 2026-12-23 that is more than an equal `$PWD`; see below. Running it would set `OLDPWD` to that same folder and make `cd -` go nowhere.
- zsh's ZLE path confirms a request without an OSC 7 report, so the confirmed folder is recorded as the last known one. Otherwise `cd ..` back to the folder of the last report looked like a repeat and the browser stayed behind.
- An answer from zsh that was sent before the browser's last request was taken up says only where the shell was. It cannot settle that request, or browsing away, back and away again could leave the shell behind. It cannot reopen one that needed no answer either: when several `cd`s are pasted, the browser would then really ask for the second, and the prompt after it would undo the third.
- The launch folder counts as already reported. Without that, a first prompt that appears after the user has browsed on would take the browser back when no request is outstanding.

The replaced request in gate 2 was found by a check that navigated twice while a command was finishing: zsh had read the first request, and its report moved the browser back to a folder the user had already left.

### The same path is not the same folder (2026-12-23)

The rules above took an equal path for the same folder. A folder can be replaced while the shell sits in it: a build deletes and recreates `dist`, an archive is extracted again, or the folder goes to the Trash and a new one gets its name. `$PWD` keeps the path, so bash and fish were asked for nothing and the zsh and bash hooks skipped the `cd`. Every later command ran in the old folder while the header named the new one. The version before those rules had entered the new folder, because it always sent a request and always ran the `cd`.

- The hooks also compare the folders themselves, with `-ef`. fish always runs the `cd` and needed no change.
- Going to the new folder must not make it the folder that `cd -` returns to. bash gets its old `OLDPWD` assigned back. zsh ignores an assignment to `OLDPWD` for `cd -` (checked in 5.9), so its hook goes to the previous folder and back with `cd -q`, which runs no `chpwd` hooks.
- `TerminalDirectorySync` looks up device and inode when the shell reports a new path, and looks the path up again when the browser goes there. If they are the same, nothing is asked for. If not, the shell may still have entered the new folder by a `cd` of its own that left the path unchanged, so the working directory the kernel holds for the shell's process (`proc_pidinfo` with `PROC_PIDVNODEPATHINFO`) is compared too. Only when neither matches is a request sent, and the header says that it is pending.
- The working directory alone would not do. When two `cd`s are pasted, the shell is in the second folder while the browser still handles the report of the first, and comparing would send it back. That is the fault the rules of 2026-12-22 removed.
- For a shell whose folder was on a volume that has been ejected, `proc_pidinfo` fails with `ENOENT`. A volume mounted again at the same place can have the same device and inode numbers (measured with a disk image), so that error counts as "not there".

These lookups can wait for a slow volume, so they run on the channel's serial queue and never on the main thread.

A new tab or split pane is announced before it has a folder: its first navigation is deferred by one pass of the main queue. `MainWindowController` used the home folder in the meantime, so the shell was sent home and then on to the pane's folder. After that zsh's `cd -` went home, and a shell the user had moved was pulled back even when the new pane showed the folder already on screen. The window now hands over nothing until the pane has a location, which also covers a pane that is still preparing a ZIP.

The bash rcfile read `PROMPT_COMMAND` and its own request counter without a default. With `set -u` in the user's startup file bash gave up on the rest of the rcfile, printed `PROMPT_COMMAND: unbound variable`, and neither direction worked. Both have a default now, as does `OLDPWD`. zsh resets the option inside its hook functions with `emulate -L zsh`, and the lines of its two files outside functions read only variables that are set or have a default. fish has no such option.

### The directory-path normalisation trap

`URL.standardizedFileURL` (equivalent to `NSString.standardizingPath`) **strips a leading `/private`** on macOS. Over OSC 7 the shell reports its real `$PWD`, and the old `localDirectory` used `standardizedFileURL`, rewriting `/private/tmp/x` into `/tmp/x`, so the directory the shell said and the directory that was requested no longer matched. It now uses only `URL.standardized` (purely lexical resolution of `.` and `..`), preserving the shell's own spelling; equality across spellings is left to `isSameDirectory`. This is now covered by an automated check.

### The two switches

`TerminalPreferences.Configuration` gains `terminalFollowsBrowser` and `browserFollowsShell`, both defaulting to true, and with `browserFollowsShell` true the existing behaviour of 0.2.1 is unchanged. `Configuration` now decodes field by field with `decodeIfPresent`: JSON saved by 0.2.1 has neither of these keys, and the synthesised decoder would fail the whole decode and reset the user's shell, font and colours along with it. Settings → Terminal gets two checkboxes; turning the forward sync off still updates the Restart target, and the title hint explains why.

### Integrating the three shells

`TerminalShellIntegration` recognises zsh, bash and fish by executable name; `/bin/sh` (which on macOS is really bash) and anything else still gets a plain interactive terminal. Launching still goes through argv: `TerminalLaunchConfiguration` gains `shellArguments`, and the wrapper script becomes `cd -- "$1" || exit 1; tursora_shell="$2"; shift 2; exec "$tursora_shell" "$@"`, so the directory, the shell path and the integration file path are all separate argv entries and never enter executable text.

| shell | How it is loaded | When a request takes effect | How it reports |
| --- | --- | --- | --- |
| zsh | a temporary `ZDOTDIR` (restores the original value before reading the user's `.zshenv`) | a FIFO wakes ZLE, so it takes effect immediately at an empty prompt | a response file plus OSC 7 from precmd |
| bash | a temporary `--rcfile` | the next prompt the user draws | OSC 7 from `PROMPT_COMMAND` |
| fish | `--init-command`, with `-il` so that it stays a login shell | the next prompt the user draws | OSC 7 from `--on-variable PWD` |

- **zsh**: `_ts_<token>_prompt` calls the new `_ts_<token>_osc7` after `_ts_<token>_apply`. Encoding runs byte by byte under `emulate -L zsh -o no_multibyte`, with `printf -v hex '%%%02X' "'$char"` taking the byte value, so a non-ASCII path is percent-encoded as UTF-8 bytes. The ZLE wake-up path does not emit OSC 7, to avoid writing to the terminal from inside a widget.
- **bash**: bash does not read `--rcfile` for a login shell, so the session is now an interactive non-login shell, and the generated rcfile itself reads, in login order, `/etc/profile` and then the first readable of `~/.bash_profile` → `~/.bash_login` → `~/.profile` → `~/.bashrc`. **Another trap: bash parses long options only before the first short option**, so `-i --rcfile x` makes bash report `--: invalid option` and print its usage; the argument order therefore has to be `--rcfile <file> -i`. The encoding function uses `local LC_ALL=C` so that `${#s}` and `${s:i:1}` slice by bytes. **macOS's bash 3.2 sign-extends a byte above 7F** in `printf '%02X' "'$char"`, which printed `FFFFFFFFFFFFFFE9` for `E9` and made the panel drop every report from a non-ASCII folder; the function keeps only the last two digits (2026-12-22). `PROMPT_COMMAND` is appended to rather than overwritten, and the hook saves `$?` before it returns, so the exit code shown in the prompt is unaffected.
- **fish**: `--init-command` is evaluated after `config.fish`, so the user's configuration still has the last word. Percent-encoding uses `string escape --style=url` and then turns `%2F` back into `/`, which gives the right result whether or not fish escapes the separator. The first version started fish with `-i` only, so an `if status is-login` block in the user's `config.fish` and the login `PATH` were skipped; it is started with `-il` since 2026-12-22. Requests are consumed in an `--on-event fish_prompt` hook, and the NUL-separated fields are read with `read --null --local`.

All three scripts put only the generated channel directory and the hexadecimal token into executable text; paths are read as data. None of them use `trap`, `kill` or `eval`. A request is recorded as consumed only after it has been applied successfully, so a manual `cd` by the user afterwards is not dragged back at the next prompt.

## Limits and known restrictions

- **Forward sync for bash and fish takes effect only when the user draws the next prompt**; nothing happens while the shell sits idle. Only zsh has the immediate FIFO/ZLE path. That sentence is written into the panel's title hint and into the tooltip of the forward checkbox in Settings.
- bash and fish have no acknowledgement channel: a failed `cd` (into a directory that does not exist, for example) is not reported as `failed` the way zsh does; the request is retried at every subsequent prompt and the interface keeps showing a wait.
- The bash session is no longer a login shell: `shopt login_shell` is off and `$0` is not `-bash`; user configurations that depend on either will see a difference. A user who later overwrites `PROMPT_COMMAND` themselves also removes the hook.
- Output from `_ts_<token>_osc7` inside fish's `fish_prompt` event hook was not observed reaching the terminal on this machine (the `cd` from apply did run), so the case where the browser requests the directory the shell is already in does not rely on it. The panel now records that case as synced directly, and `TerminalDirectorySync` no longer publishes `waiting` for bash and fish (there is no acknowledgement channel, and a late `waiting` would overwrite an OSC 7 result that had just arrived). **Why the fish event hook's output does not arrive was not investigated further** and is recorded as unexplained.
- bash's rcfile path and fish's entire init-command (including the channel directory and the token) are in argv, visible through `ps` to other users on the same machine. The channel directory itself is still 0700 and its files 0600; the token is used only to validate the format of zsh's responses, and fish uses no response file.
- fish is verified only when `/opt/homebrew/bin/fish` exists; when it is missing, the corresponding checks print a single `ok … skipped` line. Other install locations (MacPorts, `/usr/local`) are not verified.
- Non-ASCII folders are checked with a folder named `雪 é unicode` in real zsh, bash 3.2 and fish sessions, in both directions; zsh's existing `雪` and newline directories remain.
- A bash or fish session that has already read a request when the browser returns to the shell's previous folder still reports it, and the browser follows that report: nothing is outstanding then, so it cannot be told from a `cd` the user typed. The same holds for a zsh report that arrives only after zsh has confirmed a newer request. Both need a prompt to be drawn within the moment between two navigations.
- The kernel's host name can follow the network. The panel adds the current one each time a session starts, so a restarted shell is not taken for a remote one; a running shell keeps reporting the name it started with. Seeing the name change with a real network switch was not attempted.
- A shell enters a replaced folder only when the browser goes to that path again. While the browser simply stays there, nothing is asked for, and the header keeps showing the path. A command that enters a folder and replaces it before the next prompt goes unnoticed as well: the path is looked up when the prompt reports it, and by then it already leads to the new folder.
- Reverse sync changes only the current pane of the current tab, not the other half of a split and not other windows. A directory the shell moved to while the panel was hidden is not reported retroactively when the panel is shown again; that waits for the shell's next directory change.
- Multiple terminal sessions in one window are still not implemented, and are explicitly out of scope this time.

## Verification

`cd app && swift build` is clean, with no new warnings. The full smoke run passed on the first attempt once the implementation was complete: `exit=0 ok=3509 fail=0`, taking 176 seconds (the baseline at e202c2e was 3,432 checks). The 77 new checks cover:

- Pure functions: recognising the three shells and not recognising `/bin/sh`; argv assembly and bash's long-option ordering; content constraints on all three scripts (reading the user's startup files, preserving `PROMPT_COMMAND`, reading requests NUL-separated, containing no `eval`, `kill` or `trap`); and preserving the `/private` spelling while resolving `..`.
- Preferences: both directions on by default; migrating older JSON keeps the shell and the appearance; the two settings pages stay in sync with each other; storage round-trips; Restore Defaults; and the layout fitting inside a 540-point page.
- The panel (with no process): only a directory the shell knows is handed to the browser; a report from a remote host is ignored; the panel's own request coming back does not form a loop; a different spelling of the same directory does not count as a move; a report repeated at every prompt does not navigate repeatedly; nothing is driven while hidden; behaviour resumes once the panel is shown again; with reverse sync off nothing is reported; and with forward sync off the Restart target still changes and the reason is explained.
- The window: the current pane follows in both the details view and the icon view; in a split only the active pane follows; switching the active pane moves what follows along with it; a new tab follows once it becomes current; and the window stops following once the terminal is hidden.
- A real PTY: in zsh, a hand-typed `cd` reaches the panel as a directory over OSC 7, a browser request takes effect at an idle prompt without bouncing back, a hidden panel only updates the directory without navigating, nothing navigates once the reverse switch is off, and a prompt drawn after the browser has caught up produces no new report; in bash, a request does nothing while the shell is idle and is applied only at the next prompt, the temporary rcfile did read the user's `.bash_profile`, a hand-typed `cd` is reported over OSC 7, and a consumed request does not undo the user's `cd`; fish gets the same set of checks, skipped when it is missing.

Every problem fixed while diagnosing appears above under "Limits and known restrictions" and "Design": bash's long-option ordering, the fish event hook's output, `/private` normalisation, and deduplicating repeated reports. The `/private` fix also repaired the mismatch that appeared in the existing `TerminalDirectorySyncSmokeTests` once OSC 7 was added, and that suite's failure details now also include the actual directory and the expected directory.

### Follow-up of 2026-12-22

`TerminalShellSyncSmokeTests` gained checks that fail without the fixes above. At panel level: which reports, navigations and preference changes leave a request in the channel, the late answer to a replaced request, the first prompt in the launch folder, and a renamed machine. In the window: a search or the same folder again writes no request. In real zsh, bash and fish sessions with the browser following, and with no empty line between the steps: `cd ..`, two typed `cd`s in a row, `cd -`, browsing away and back, and a non-ASCII folder both ways; fish also reports that it is a login shell. The double close of the wake-up FIFO's descriptor after a failed channel setup was confirmed and its fix verified only with a probe outside the app that forces a write to fail and logs `close`; the suite has no check for it, because provoking it needs a process-wide file-size limit.

This follow-up has automated verification only; the packaged app was not observed.

### Follow-up of 2026-12-23

The typed-folder sessions in real zsh, bash and fish now also replace a folder under the shell, once by moving it away and once by deleting it, and check by a relative path that the next command runs in the new one, that the header of bash and fish says that the request is pending before that, and that `cd -` still knows the folder before. A report handled after the shell has moved on must send no request. The same session runs a second time in zsh with `no_unset` and in bash with `set -u`. In the window, the check that a search or the same folder again sends nothing now runs with a shell that has left the browsed folder: before, it passed even with the guard in `locationChanged` removed. A new tab and a split at the folder on screen must send nothing, and a new tab elsewhere exactly one request.

The checks were seen to fail without the fixes, or with the part they protect taken out; only the zsh session with `no_unset` found nothing to fix. Sending a folder to the real Trash was not tried, since for the shell it is the same move. The ejected volume was measured with a disk image outside the suite. This follow-up has automated verification only as well.

**This stage has automated verification only.** There is no release package, no hands-on GUI or computer-use observation, no screenshot update, and no trial under a real user's shell configuration; none of these may be treated as done.
