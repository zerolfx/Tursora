import Foundation
@testable import TursoraKit

/// Stands in front of the real archive tool for a whole run: it counts every
/// extraction from a mounted ZIP, remembers what each asked for, and can hold
/// one mid-flight.
final class ArchiveToolRecorder: @unchecked Sendable {
    static let shared = ArchiveToolRecorder()

    private let tool = ArchiveTool.runner
    private let lock = NSLock()
    private var count = 0
    private var mainThreadCount = 0
    private var gate: (() -> Void)?
    /// The members the most recent runs asked for, numbered from 1 like `invocations`.
    private var history: [(number: Int, members: [String])] = []

    /// Every run started, and those started on the main thread, of which there must be none (D102).
    var invocations: Int { lock.withLock { count } }
    var mainThreadInvocations: Int { lock.withLock { mainThreadCount } }

    /// Runs on the worker before each run starts, so a real pane's request can be held mid-flight.
    var beforeRun: (() -> Void)? {
        get { lock.withLock { gate } }
        set { lock.withLock { gate = newValue } }
    }

    /// What every remembered run after the first `invocations` asked for, so
    /// a failing check can say which members something requested.
    func members(after invocations: Int) -> [[String]] {
        lock.withLock { history.filter { $0.number > invocations }.map(\.members) }
    }

    /// Every session mounted from now on extracts through this.
    func install() { ArchiveTool.runner = run }

    private func run(_ arguments: [String], scratch: URL, cancellation: ArchiveCancellation) throws -> ArchiveToolRun {
        let members = Self.members(of: arguments)
        let gate = lock.withLock {
            count += 1
            if Thread.isMainThread { mainThreadCount += 1 }
            history.append((count, members))
            if history.count > 200 { history.removeFirst(history.count - 200) }
            return self.gate
        }
        gate?()
        return try tool(arguments, scratch, cancellation)
    }

    /// The names after `--`, the lines of a `-T` list (read now, since the list
    /// is deleted after the run) and `--exclude` patterns.
    private static func members(of arguments: [String]) -> [String] {
        var members: [String] = []
        for (index, argument) in arguments.enumerated() where index + 1 < arguments.count {
            if argument == "-T", let list = try? String(contentsOfFile: arguments[index + 1], encoding: .utf8) {
                members += list.split(separator: "\n").map(String.init)
            } else if argument == "--exclude" {
                members.append("exclude " + arguments[index + 1])
            }
        }
        if let end = arguments.firstIndex(of: "--") { members += arguments[(end + 1)...] }
        return members
    }
}
