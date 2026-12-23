import Foundation

/// Who moved last, the browser or the shell. The browser asks the shell for its
/// folder, and a folder the shell changes to by itself moves the browser, so
/// each has to recognise the answer to its own move: a missed one is a loop, a
/// wrong one undoes a navigation. The panel carries out the request returned
/// here; nothing in this type reaches the shell.
struct TerminalFolderFollowing {
    enum Request: Equatable {
        case go(URL)
        /// The shell is said to be there already, so it is asked for nothing
        /// unless another folder has taken the place of the one it is in.
        case stay(URL, withdrawing: Bool)
        case withdraw
    }

    private enum Channel {
        case none, unavailable(reason: String)
        case open(TerminalShellIntegration.Kind, TerminalDirectorySync.State)
    }

    /// Where the browser is, and where the next shell starts.
    private(set) var destination: URL
    /// The last folder the shell named, in an OSC 7 report or a zsh response.
    private var reported: URL?
    /// The launch folder, then the last folder OSC 7 carried or zsh confirmed.
    /// Tracked apart from `reported`, which every zsh response writes, so a
    /// repeated report is still recognised as a repeat.
    private var lastNews: URL?
    /// The folders asked of the shell, the current one last. A report that
    /// matches it is this panel's own request coming back and must not navigate
    /// again. The ones before it are not known to be answered: a shell that read
    /// such a request just in time reports it only after the browser has moved
    /// on, and that late answer must not take the browser back.
    private var requests: [URL] = []
    private var channel = Channel.none

    init(destination: URL) { self.destination = destination }

    /// Where the shell is, as far as anybody knows.
    var shellFolder: URL? { reported ?? lastNews }

    /// How the last request stands; nil when the shell takes none.
    var state: TerminalDirectorySync.State? {
        if case .open(_, let state) = channel { return state }
        return nil
    }

    // MARK: - The session

    /// The first prompt in the launch folder is no change of folder, even if
    /// the browser has moved on while the shell was starting.
    mutating func reset(launchedIn folder: URL? = nil) {
        self = Self(destination: destination)
        lastNews = folder
    }

    mutating func channelOpened(_ kind: TerminalShellIntegration.Kind, followsBrowser: Bool) -> Request? {
        // With nothing outstanding, bash and fish do not start out waiting.
        channel = .open(kind, followsBrowser ? .waiting : .synchronized)
        guard followsBrowser else { return nil }
        requests = [destination]
        return .go(destination)
    }

    mutating func channelFailed(_ error: Error) {
        channel = .unavailable(reason: "Folder sync is unavailable: \(error.localizedDescription)")
    }

    /// The folders stay for the header of the ended session.
    mutating func channelClosed() { channel = .none }

    // MARK: - The browser moves

    /// The restart target always follows browsing; only the request to the
    /// running shell is what the preference turns off.
    mutating func browserMoved(to url: URL, followsBrowser: Bool) -> Request? {
        destination = url
        guard followsBrowser else {
            // With nothing asked for, no later report can be an answer.
            requests = []
            return nil
        }
        guard case .open(let kind, let state) = channel else { requests = [url]; return nil }
        // A shell that already is where the browser went is asked for
        // nothing. Above all this covers the browser following a typed
        // cd: a request left behind would undo the user's next cd.
        let settled = state == .synchronized
        let isThere = TerminalFolderReport.isSameDirectory(url, reported)
            // An idle zsh may be applying the outstanding request right
            // now, so only a newer one can override it. bash and fish
            // have not read theirs, so it can be taken back.
            && (settled || !kind.appliesRequestsWhileIdle)
        requests = isThere || settled ? [url] : requests + [url]
        channel = .open(kind, isThere ? .synchronized : .waiting)
        return isThere ? .stay(url, withdrawing: !settled) : .go(url)
    }

    /// Turning the direction off also takes back a request the shell has not
    /// applied yet.
    mutating func stopFollowingBrowser() -> Request? {
        guard !requests.isEmpty else { return nil }
        requests = []
        guard case .open(let kind, _) = channel else { return nil }
        channel = .open(kind, .synchronized)
        return .withdraw
    }

    // MARK: - The shell answers

    mutating func channelUpdated(_ update: TerminalDirectorySync.Update) {
        guard case .open(let kind, let state) = channel else { return }
        channel = .open(kind, update.state ?? state)
        guard let folder = update.directory else { return }
        reported = folder
        // zsh confirms a request at an idle prompt without an OSC 7 report,
        // so a cd back to the last reported folder would look like a repeat.
        if update.state == .synchronized, TerminalFolderReport.isSameDirectory(folder, requests.last) {
            lastNews = folder
            requests = requests.suffix(1)
        }
    }

    /// Takes an OSC 7 report. Returns whether the shell went there by itself,
    /// so that the browser may follow: neither the browser nor this panel's
    /// requests had asked for it.
    mutating func shellReported(_ url: URL) -> Bool {
        // Shells report at every prompt, and fish reports twice because it has
        // its own OSC 7 hook. Only an actual change is news for the browser.
        let isNews = !([lastNews, destination] + requests).contains { TerminalFolderReport.isSameDirectory($0, url) }
        reported = url
        lastNews = url
        // Only the first report can still be a late answer: every prompt after
        // it reads the newest request.
        requests = requests.suffix(1)
        // bash and fish acknowledge a request by reporting where they ended up
        // rather than through the zsh response file. An answered request stays
        // answered: a later cd elsewhere is not waiting for anything.
        if case .open(let kind, let state) = channel, !kind.appliesRequestsWhileIdle {
            let arrived = state == .synchronized || TerminalFolderReport.isSameDirectory(url, requests.last)
            channel = .open(kind, arrived ? .synchronized : .waiting)
        }
        return isNews
    }

    // MARK: - What the header says of a running session

    func status(_ preferences: TerminalPreferences.Configuration) -> String {
        let text: String
        switch channel {
        case .unavailable(let reason): text = reason
        case _ where !preferences.terminalFollowsBrowser:
            // The user's own choice explains the behaviour better than the
            // shell's capabilities, so it is said first.
            text = "This shell does not follow browsing folders. Turn on \"Terminal follows the browser folder\" in Settings \u{2192} Terminal, or restart to open \(destination.path)."
        case .none: text = "Automatic folder sync needs zsh, bash or fish. Restart to open \(destination.path)."
        case .open(_, .synchronized):
            // The reverse direction only runs while the panel is on screen, so
            // the header says so where it explains the forward one.
            text = "Follows browsing folders, including while hidden."
                + (preferences.browserFollowsShell ? " A folder you change in the shell moves the active pane while this panel is visible." : "")
        case .open(_, .failed): text = "Could not synchronize to \(destination.path). The request is kept for the next prompt."
        case .open(let kind, .waiting):
            let when = kind.appliesRequestsWhileIdle ? "Waiting for an empty zsh prompt" : "bash and fish apply it at the next prompt you draw"
            text = "Folder sync pending: \(destination.path). \(when); commands and unfinished input are preserved."
        }
        return (reported.map { "Shell folder: \($0.path). " } ?? "") + text
    }
}
