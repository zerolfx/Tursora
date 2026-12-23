import Foundation
@testable import TursoraKit

/// Who follows whom, decided without a shell.
enum TerminalFolderFollowingSmokeTests: SmokeSuite {
    static let name = "Terminal folder following"
    static let checkPrefix = "terminal folders: "

    private static let launch = URL(fileURLWithPath: "/launch", isDirectory: true)
    private static let one = URL(fileURLWithPath: "/one", isDirectory: true)
    private static let two = URL(fileURLWithPath: "/two", isDirectory: true)
    private static let three = URL(fileURLWithPath: "/three", isDirectory: true)

    static func run() {
        requestChecks()
        reportChecks()
        zshChecks()
        preferenceChecks()
        statusChecks()
    }

    /// A shell that has started in the launch folder and answered.
    private static func settled(_ kind: TerminalShellIntegration.Kind, followsBrowser: Bool = true) -> TerminalFolderFollowing {
        var folders = TerminalFolderFollowing(destination: launch)
        folders.reset(launchedIn: launch)
        _ = folders.channelOpened(kind, followsBrowser: followsBrowser)
        if kind.appliesRequestsWhileIdle { folders.channelUpdated(.init(state: .synchronized, directory: launch)) }
        _ = folders.shellReported(launch)
        return folders
    }

    private static func requestChecks() {
        var folders = TerminalFolderFollowing(destination: launch)
        check("without a channel nothing is asked, and the destination is kept",
              folders.browserMoved(to: one, followsBrowser: true) == nil && folders.destination == one && folders.state == nil)
        folders.reset(launchedIn: launch)
        check("a new channel asks for the folder the browser is in", folders.channelOpened(.bash, followsBrowser: true) == .go(one) && folders.state == .waiting)
        check("the launch folder's first prompt is no news", !folders.shellReported(launch) && folders.state == .waiting)
        check("the answer settles the request without moving the browser", !folders.shellReported(one) && folders.state == .synchronized && folders.shellFolder == one)
        folders.channelClosed()
        check("a closed channel keeps the last folders", folders.state == nil && folders.shellFolder == one && folders.destination == one)
    }

    private static func reportChecks() {
        for kind in [TerminalShellIntegration.Kind.bash, .fish] {
            var folders = settled(kind)
            check("\(kind): a typed cd is news once", folders.shellReported(one) && !folders.shellReported(one) && folders.state == .synchronized)
            check("\(kind): the browser following it leaves no request behind", folders.browserMoved(to: one, followsBrowser: true) == .stay(one, withdrawing: false))
            check("\(kind): a browser move asks", folders.browserMoved(to: two, followsBrowser: true) == .go(two) && folders.state == .waiting)
            check("\(kind): going back before the prompt takes the request back", folders.browserMoved(to: one, followsBrowser: true) == .stay(one, withdrawing: true) && folders.state == .synchronized)

            folders = settled(kind)
            _ = folders.browserMoved(to: one, followsBrowser: true)
            _ = folders.browserMoved(to: two, followsBrowser: true)
            check("\(kind): a late answer to an overtaken request does not take the browser back", !folders.shellReported(one) && folders.state == .waiting)
            check("\(kind): the newest request is still answered", !folders.shellReported(two) && folders.state == .synchronized)
            check("\(kind): after that the overtaken folder is an ordinary cd", folders.shellReported(one))
        }
    }

    private static func zshChecks() {
        var folders = settled(.zsh)
        _ = folders.browserMoved(to: one, followsBrowser: true)
        check("zsh: only a newer request overrides one it may be applying", folders.browserMoved(to: launch, followsBrowser: true) == .go(launch) && folders.state == .waiting)
        folders.channelUpdated(.init(state: .synchronized, directory: launch))
        check("zsh: its response settles the request", folders.state == .synchronized && folders.shellFolder == launch)
        check("zsh: a confirmed request ends the overtaken ones", folders.shellReported(one))

        folders = settled(.zsh)
        check("zsh: a typed cd is news", folders.shellReported(one))
        _ = folders.browserMoved(to: one, followsBrowser: true)
        folders.channelUpdated(.init(state: nil, directory: one))
        check("zsh: an answer from before a settled request leaves it settled", folders.state == .synchronized)
        check("zsh: so the next typed cd is not asked for", folders.shellReported(two) && folders.browserMoved(to: two, followsBrowser: true) == .stay(two, withdrawing: false))
        _ = folders.browserMoved(to: three, followsBrowser: true)
        folders.channelUpdated(.init(state: nil, directory: two))
        check("zsh: an answer from before an open request leaves it open", folders.state == .waiting)

        folders = settled(.zsh)
        _ = folders.shellReported(one)
        _ = folders.browserMoved(to: two, followsBrowser: true)
        folders.channelUpdated(.init(state: .synchronized, directory: two))
        check("zsh: a cd back to the last reported folder is news after an idle move", folders.shellReported(one))
        _ = folders.browserMoved(to: three, followsBrowser: true)
        folders.channelUpdated(.init(state: .failed, directory: one))
        check("zsh: a refused request stays failed through a report", !folders.shellReported(one) && folders.state == .failed)
        folders.reset(launchedIn: two)
        check("a new session starts from its launch folder", folders.state == nil && folders.shellFolder == two && folders.destination == three)
    }

    private static func preferenceChecks() {
        var folders = settled(.bash, followsBrowser: false)
        check("a shell that does not follow is not waiting", folders.state == .synchronized)
        check("and is asked for nothing", folders.browserMoved(to: one, followsBrowser: false) == nil && folders.destination == one)
        check("turning the direction off twice withdraws nothing", folders.stopFollowingBrowser() == nil)
        folders = settled(.bash)
        _ = folders.browserMoved(to: one, followsBrowser: true)
        check("turning it off takes back an unapplied request", folders.stopFollowingBrowser() == .withdraw && folders.state == .synchronized && folders.stopFollowingBrowser() == nil)
        _ = folders.browserMoved(to: two, followsBrowser: false)
        check("with nothing asked for, no report is an answer", folders.shellReported(one))
        check("the folder on screen is never news", !folders.shellReported(two))
    }

    private static func statusChecks() {
        var preferences = TerminalPreferences.Configuration()
        preferences.terminalFollowsBrowser = true
        preferences.browserFollowsShell = false
        var folders = TerminalFolderFollowing(destination: one)
        check("status: no integration", folders.status(preferences) == "Automatic folder sync needs zsh, bash or fish. Restart to open /one.")
        folders.channelFailed(SmokeFailure("no channel"))
        check("status: a failed channel says so before anything else", folders.status(preferences).hasPrefix("Folder sync is unavailable: ") && !folders.status(preferences).contains("needs zsh"))
        _ = folders.channelOpened(.bash, followsBrowser: true)
        check("status: bash waits for a prompt", folders.status(preferences) == "Folder sync pending: /one. bash and fish apply it at the next prompt you draw; commands and unfinished input are preserved.")
        _ = folders.shellReported(one)
        check("status: following", folders.status(preferences) == "Shell folder: /one. Follows browsing folders, including while hidden.")
        preferences.browserFollowsShell = true
        check("status: following both ways", folders.status(preferences) == "Shell folder: /one. Follows browsing folders, including while hidden. A folder you change in the shell moves the active pane while this panel is visible.")
        _ = folders.channelOpened(.zsh, followsBrowser: true)
        check("status: zsh waits for an empty prompt", folders.status(preferences).hasSuffix("Folder sync pending: /one. Waiting for an empty zsh prompt; commands and unfinished input are preserved."))
        folders.channelUpdated(.init(state: .failed, directory: nil))
        check("status: a refused folder", folders.status(preferences).hasSuffix("Could not synchronize to /one. The request is kept for the next prompt."))
        preferences.terminalFollowsBrowser = false
        check("status: the user's choice comes before the shell's state", folders.status(preferences).hasSuffix("This shell does not follow browsing folders. Turn on \"Terminal follows the browser folder\" in Settings \u{2192} Terminal, or restart to open /one."))
    }
}
