import Foundation
import Darwin

/// A private request file carries paths as NUL-delimited data. A FIFO wakes
/// zsh's line editor, never the terminal's input stream or a running command.
/// All ongoing file access lives on the serial queue, outside AppKit.
final class TerminalDirectorySync {
    enum State: Equatable { case waiting, synchronized, failed }
    struct Update: Equatable {
        /// How the last request stands. Nil if this was sent before that
        /// request was taken up, and only says where the shell was.
        let state: State?
        let directory: URL?
    }

    let directory: URL
    let kind: TerminalShellIntegration.Kind
    /// Interactive arguments the shell needs to load its integration.
    let shellArguments: [String]
    let environment: [String: String]
    var onChange: ((Update) -> Void)?
    private let token: String
    private let queue = DispatchQueue(label: "tursora-terminal-directory-sync", qos: .utility)
    private var watcher: DispatchSourceFileSystemObject?
    private var wakeFD: Int32 = -1
    private var sequence: UInt64 = 0
    private var withdrawnSequence: UInt64 = 0
    private var responseSequence: UInt64 = 0
    private var enteredPath: String?
    private var enteredFolder: FolderIdentity?
    private var closed = false // queue confined
    private var invalidated = false // main thread confined
    /// Requests made so far, on the main thread, and taken up, on the queue.
    private var requestsMade = 0, requestsTaken = 0

    static func make(shell: String, environment: [String: String]) throws -> TerminalDirectorySync? {
        guard let kind = TerminalShellIntegration.kind(forShell: shell) else { return nil }
        return try TerminalDirectorySync(kind: kind, environment: environment)
    }

    private init(kind: TerminalShellIntegration.Kind, environment original: [String: String]) throws {
        self.kind = kind
        token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("tursora-shell-sync-" + token, isDirectory: true)
        // Every stored property is settled before the first throwing call, so
        // a failed channel still deinitializes cleanly.
        let setup = TerminalShellIntegration.setup(kind, directory: directory, token: token, environment: original)
        shellArguments = setup.arguments
        environment = setup.environment
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            for (name, contents) in setup.files { try write(Data(contents.utf8), to: name) }
            if kind.appliesRequestsWhileIdle { try openIdleChannel() }
        } catch {
            // deinit still runs, and must not close the number a second time.
            if wakeFD >= 0 { Darwin.close(wakeFD); wakeFD = -1 }
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    /// The wakeup for an idle zsh, and the watch for its answers. Only zsh
    /// acknowledges through a response file; bash and fish report their
    /// directory with OSC 7 instead.
    private func openIdleChannel() throws {
        let fifo = directory.appendingPathComponent("wake")
        guard mkfifo(fifo.path, 0o600) == 0 else { throw posixError(fifo) }
        wakeFD = open(fifo.path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
        guard wakeFD >= 0 else { throw posixError(fifo) }
        let fd = open(directory.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { throw posixError(directory) }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: queue)
        source.setEventHandler { [weak self] in self?.readResponse() }
        source.setCancelHandler { Darwin.close(fd) }
        watcher = source
        source.resume()
    }

    private func write(_ data: Data, to name: String) throws {
        let url = directory.appendingPathComponent(name)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// `shell` is passed when that process last reported this same path. It is
    /// then asked for nothing, unless another folder has taken the place of the
    /// one it is in.
    func request(_ url: URL, unlessEnteredBy shell: pid_t? = nil) {
        guard !invalidated, url.isFileURL, url.path.hasPrefix("/"), !url.path.contains("\0") else { return }
        requestsMade += 1
        queue.async { [weak self] in
            guard let self, !self.closed else { return }
            self.requestsTaken += 1
            if let shell {
                if self.isEntered(url, by: shell) { return }
                self.enteredPath = nil // The next report is of the new folder.
            }
            // Only zsh answers on this channel. For the others the panel owns
            // the state, from what the shell reports over OSC 7. It learns only
            // here that a folder was replaced, and before the shell can read
            // the request: a later notice could overwrite a fresh answer.
            if self.kind.appliesRequestsWhileIdle || shell != nil { self.publish(.waiting) }
            self.sequence &+= 1
            do {
                try self.write(Data("\(self.sequence)\0\(url.path)\0".utf8), to: "request")
                // One nonblocking byte is enough. A full pipe already contains
                // a wakeup; the latest atomic request replaces all older ones.
                // bash and fish have no wakeup: they read at their next prompt.
                if self.wakeFD >= 0 {
                    var byte: UInt8 = 1
                    _ = Darwin.write(self.wakeFD, &byte, 1)
                }
            } catch { self.publish(.failed) }
        }
    }

    /// Takes back a request no shell has read yet. The hooks treat a missing
    /// file as nothing to do; one that was already applied is not undone.
    func withdrawRequest() {
        guard !invalidated else { return }
        queue.async { [weak self] in
            guard let self, !self.closed else { return }
            self.withdrawnSequence = self.sequence
            try? FileManager.default.removeItem(at: self.directory.appendingPathComponent("request"))
        }
    }

    /// Tells folders apart that have the same path one after the other.
    private struct FolderIdentity: Equatable {
        let device: dev_t
        let inode: UInt64
    }

    private static func folder(at path: String) -> FolderIdentity? {
        var value = stat()
        return stat(path, &value) == 0 ? FolderIdentity(device: value.st_dev, inode: value.st_ino) : nil
    }

    /// The shell said where it is. The folder is looked up once, because a
    /// shell goes on naming a path after another folder was made there.
    func shellReported(_ url: URL) {
        guard !invalidated else { return }
        queue.async { [weak self] in self?.note(url) }
    }

    private func note(_ url: URL) {
        guard url.path != enteredPath else { return }
        enteredPath = url.path
        enteredFolder = Self.folder(at: url.path)
    }

    /// Whether the last reported path still leads to the folder the shell
    /// reported. A shell that has left it since, by a `cd` not reported yet, is
    /// not sent back, so where the process is now only confirms, never denies.
    private func isEntered(_ url: URL, by shell: pid_t) -> Bool {
        // A shell with two `cd`s typed ahead can answer from the second while
        // the browser is still following the first. What is known of the folder
        // it is in then says nothing about `url`, which it has already left.
        if let enteredPath, !TerminalFolderReport.isSameDirectory(URL(fileURLWithPath: enteredPath), url) { return true }
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        let isKnown = proc_pidinfo(shell, PROC_PIDVNODEPATHINFO, 0, &info, size) == size
        // Its volume is gone; one mounted there again has the same identities.
        if !isKnown, errno == ENOENT { return false }
        let folder = Self.folder(at: url.path)
        let current = info.pvi_cdir.vip_vi.vi_stat
        return folder == enteredFolder
            || isKnown && folder == FolderIdentity(device: dev_t(bitPattern: current.vst_dev), inode: current.vst_ino)
    }

    func invalidate() {
        guard !invalidated else { return }
        invalidated = true
        onChange = nil
        queue.async { [self] in cleanup() }
    }

    deinit {
        // Normal panel teardown calls invalidate and the queue retains self
        // through cleanup. Also cover a prepared integration never installed.
        watcher?.cancel()
        if wakeFD >= 0 { Darwin.close(wakeFD) }
        try? FileManager.default.removeItem(at: directory)
    }

    private func cleanup() {
        guard !closed else { return }
        closed = true
        watcher?.cancel()
        watcher = nil
        if wakeFD >= 0 { Darwin.close(wakeFD); wakeFD = -1 }
        try? FileManager.default.removeItem(at: directory)
    }

    private func readResponse() {
        guard !closed, let data = try? Data(contentsOf: directory.appendingPathComponent("response")),
              let response = Self.parseResponse(data, token: token), response.sequence <= sequence,
              response.sequence >= responseSequence else { return }
        responseSequence = response.sequence
        note(response.directory)
        let state: State
        if sequence == withdrawnSequence { state = .synchronized } // Nothing is asked for.
        else if response.sequence == sequence { state = response.succeeded ? .synchronized : .failed }
        else { state = .waiting }
        publish(state, in: response.directory)
    }

    private func publish(_ state: State, in directory: URL? = nil) {
        let taken = requestsTaken
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.invalidated else { return }
            self.onChange?(Update(state: taken == self.requestsMade ? state : nil, directory: directory))
        }
    }

    struct Response: Equatable {
        let sequence: UInt64
        let succeeded: Bool
        let directory: URL
    }
    static func parseResponse(_ data: Data, token: String) -> Response? {
        guard data.count <= 40_000, data.last == 0 else { return nil }
        let fields = data.split(separator: 0, omittingEmptySubsequences: false)
        guard fields.count == 5, String(data: fields[0], encoding: .utf8) == token,
              let number = String(data: fields[1], encoding: .utf8), let sequence = UInt64(number),
              fields[2] == Data("ok".utf8) || fields[2] == Data("failed".utf8),
              let path = String(data: fields[3], encoding: .utf8), path.hasPrefix("/"), path.utf8.count <= 32_768 else { return nil }
        return Response(sequence: sequence, succeeded: fields[2] == Data("ok".utf8), directory: URL(fileURLWithPath: path, isDirectory: true))
    }
}
