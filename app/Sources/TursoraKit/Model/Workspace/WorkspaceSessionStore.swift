import Foundation
import Darwin

enum WorkspaceSessionLoadResult: Equatable {
    case missing
    case loaded(WorkspaceSessionState)
    case unsupported(version: Int)
    case corrupt
    case readError(String)
}

/// Small, synchronous snapshots. The application owns capture/debouncing so a
/// final save on quit cannot be overtaken by an older queued write. A read or
/// flush without an explicit save never repairs or replaces the user's file.
final class WorkspaceSessionStore {
    static let maximumFileSize = 2 * 1_024 * 1_024
    static let didChange = Notification.Name("Tursora.workspaceSessionChanged")
    /// Nothing is written on a headless run.
    static let shared = WorkspaceSessionStore(fileURL: RunMode.isHeadless ? nil : AppStorageLocation.file(
        "WorkspaceSession.json", overriddenBy: "TURSORA_UI_TEST_SESSION_FILE"))

    let fileURL: URL?
    private(set) var lastError: String? {
        didSet {
            guard lastError != oldValue else { return }
            if Thread.isMainThread { NotificationCenter.default.post(name: Self.didChange, object: self) }
            else {
                DispatchQueue.main.async { NotificationCenter.default.post(name: Self.didChange, object: self) }
            }
        }
    }
    private var memoryState: WorkspaceSessionState?
    private var pendingState: WorkspaceSessionState?
    private var pendingClear = false

    init(fileURL: URL?) { self.fileURL = fileURL }

    func load() -> WorkspaceSessionLoadResult {
        guard let fileURL else {
            return recordLoad(memoryState.map(WorkspaceSessionLoadResult.loaded) ?? .missing)
        }
        let data: Data
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                return recordLoad(.readError("The workspace session is not a regular file."))
            }
            let handle = try FileHandle(forReadingFrom: fileURL)
            defer { try? handle.close() }
            var bytes = Data()
            while bytes.count <= Self.maximumFileSize {
                guard let chunk = try handle.read(upToCount: min(65_536, Self.maximumFileSize + 1 - bytes.count)),
                      !chunk.isEmpty else { break }
                bytes.append(chunk)
            }
            guard bytes.count <= Self.maximumFileSize else { return recordLoad(.corrupt) }
            data = bytes
        } catch {
            let failure = error as NSError
            if failure.domain == NSCocoaErrorDomain
                && [NSFileReadNoSuchFileError, NSFileNoSuchFileError].contains(failure.code) {
                return recordLoad(.missing)
            }
            return recordLoad(.readError(error.localizedDescription))
        }
        let decoder = JSONDecoder()
        guard let header = try? decoder.decode(Version.self, from: data) else { return recordLoad(.corrupt) }
        guard header.version == WorkspaceSessionState.currentVersion else {
            return recordLoad(.unsupported(version: header.version))
        }
        guard let state = try? decoder.decode(WorkspaceSessionState.self, from: data) else { return recordLoad(.corrupt) }
        return recordLoad(.loaded(state))
    }

    private func recordLoad(_ result: WorkspaceSessionLoadResult) -> WorkspaceSessionLoadResult {
        switch result {
        case .missing, .loaded: lastError = nil
        case .unsupported: lastError = "This workspace session was saved by an unsupported app version."
        case .corrupt: lastError = "The saved workspace session could not be read."
        case .readError(let message): lastError = message
        }
        return result
    }

    @discardableResult
    func save(_ state: WorkspaceSessionState) -> Bool {
        // The latest explicit request supersedes an earlier failed mutation,
        // including when it cannot be saved. A later flush must never publish
        // the old workspace after rejecting the user's newer one.
        pendingState = nil
        pendingClear = false
        guard state.version == WorkspaceSessionState.currentVersion else {
            lastError = "Cannot save an unsupported workspace session version."
            return false
        }
        guard state.windows.count <= WorkspaceSessionState.maximumWindows else {
            lastError = "The workspace has more than \(WorkspaceSessionState.maximumWindows) windows. Close some windows to resume saving the workspace."
            return false
        }
        guard state.windows.allSatisfy({ $0.tabs.count <= WorkspaceSessionState.maximumTabsPerWindow }) else {
            lastError = "A window has more than \(WorkspaceSessionState.maximumTabsPerWindow) tabs. Close some tabs to resume saving the workspace."
            return false
        }
        pendingState = state.sanitized()
        return flush()
    }

    @discardableResult
    func clear() -> Bool {
        pendingState = nil
        pendingClear = true
        return flush()
    }

    /// Failed mutations remain pending, allowing a later explicit retry.
    @discardableResult
    func flush() -> Bool {
        guard pendingState != nil || pendingClear else { return true }
        do {
            if let fileURL {
                if pendingClear {
                    // Unlink only the owned file. A directory in its place is
                    // an error, never permission to recursively delete it.
                    let result = fileURL.path.withCString { Darwin.unlink($0) }
                    if result != 0 && errno != ENOENT { throw posixError(fileURL) }
                } else if let pendingState {
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.sortedKeys]
                    let data = try encoder.encode(pendingState)
                    guard data.count <= Self.maximumFileSize else {
                        throw NSError(domain: "Tursora.WorkspaceSession", code: 1,
                                      userInfo: [NSLocalizedDescriptionKey: "The workspace session is too large to save."])
                    }
                    try Self.writeAtomically(data, to: fileURL)
                }
            } else { memoryState = pendingClear ? nil : pendingState }
            pendingState = nil
            pendingClear = false
            lastError = nil
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    private struct Version: Decodable { var version: Int }

    private static func writeAtomically(_ data: Data, to destination: URL) throws {
        let manager = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try manager.createDirectory(at: parent, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        let temporary = parent.appendingPathComponent(".workspace-session-\(UUID().uuidString).tmp")
        // Open with the final permissions before writing any potentially
        // private path or search text; chmod after publication is too late.
        let descriptor = temporary.path.withCString { Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL, 0o600) }
        guard descriptor >= 0 else { throw posixError(temporary) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close(); try? manager.removeItem(at: temporary) }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        let result = temporary.path.withCString { source in
            destination.path.withCString { target in Darwin.rename(source, target) }
        }
        guard result == 0 else { throw posixError(destination) }
    }
}
