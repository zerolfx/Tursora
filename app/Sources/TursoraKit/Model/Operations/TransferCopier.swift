import Foundation
import Darwin

/// Writes a copy of a scanned item, with all its metadata, where nobody sees it yet.
struct TransferCopier {
    let task: TransferTask
    let options: TransferOptions
    let scan: TransferScan

    func copy(_ source: URL, to destination: URL) throws {
        try scan.validate(source)
        guard let identity = scan.identity(of: source) else { throw TransferError.sourceChanged(source) }
        switch identity.type {
        case S_IFDIR:
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            for child in try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil).sorted(by: { $0.path < $1.path }) {
                try task.checkpoint()
                try copy(child, to: destination.appendingPathComponent(child.lastPathComponent))
            }
            try metadata(source, to: destination)
        case S_IFREG: try copyRegular(source, to: destination)
        case S_IFLNK:
            let link = try FileManager.default.destinationOfSymbolicLink(atPath: source.path)
            try FileManager.default.createSymbolicLink(atPath: destination.path, withDestinationPath: link)
            try metadata(source, to: destination)
        default: throw TransferError.unsupported(source)
        }
    }

    private func copyRegular(_ source: URL, to destination: URL) throws {
        task.setPhase(.running, item: source, detail: "Transferring file data…")
        let input = open(source.path, O_RDONLY | O_NOFOLLOW)
        guard input >= 0 else { throw posixError(source) }
        defer { close(input) }
        let output = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard output >= 0 else { throw posixError(destination) }
        defer { close(output) }
        var initial = stat()
        guard fstat(input, &initial) == 0 else { throw posixError(source) }
        guard TransferIdentity(initial) == scan.identity(of: source) else { throw TransferError.sourceChanged(source) }
        var buffer = [UInt8](repeating: 0, count: max(4096, min(options.blockSize, 4 * 1024 * 1024)))
        while true {
            try task.checkpoint()
            let count = read(input, &buffer, buffer.count)
            if count == 0 { break }
            if count < 0 { if errno == EINTR { continue }; throw posixError(source) }
            try buffer.withUnsafeBytes { raw in
                var offset = 0
                while offset < count {
                    try task.checkpoint()
                    let written = write(output, raw.baseAddress!.advanced(by: offset), count - offset)
                    if written < 0 { if errno == EINTR { continue }; throw posixError(destination) }
                    guard written > 0 else { throw CocoaError(.fileWriteUnknown) }
                    offset += written
                    task.addBytes(Int64(written))
                }
            }
            try options.boundary(.chunk, source, of: task)
            if options.chunkDelay > 0 {
                let end = ProcessInfo.processInfo.systemUptime + options.chunkDelay
                while ProcessInfo.processInfo.systemUptime < end {
                    try task.checkpoint()
                    Thread.sleep(forTimeInterval: min(0.01, max(0, end - ProcessInfo.processInfo.systemUptime)))
                }
            }
        }
        task.setPhase(.finishing, item: source, detail: "Preserving permissions and extended metadata…")
        try task.checkpoint()
        guard fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0 else { throw posixError(destination) }
        try preserveQuarantine(source, to: destination, input: input, output: output)
        guard fsync(output) == 0 else { throw posixError(destination) }
        try task.checkpoint()
        var final = stat()
        guard fstat(input, &final) == 0, TransferIdentity(initial) == TransferIdentity(final) else { throw TransferError.sourceChanged(source) }
    }

    private func metadata(_ source: URL, to destination: URL) throws {
        try task.checkpoint()
        task.setPhase(.finishing, item: source, detail: "Preserving permissions and extended metadata…")
        guard copyfile(source.path, destination.path, nil, copyfile_flags_t(COPYFILE_METADATA | COPYFILE_NOFOLLOW)) == 0 else { throw posixError(destination) }
        try preserveQuarantine(source, to: destination)
        try task.checkpoint()
    }

    /// copyfile preserves quarantine enforcement but synthesizes a new origin
    /// and timestamp. Retain the source's complete quarantine record as well.
    private func preserveQuarantine(_ source: URL, to destination: URL, input: Int32? = nil, output: Int32? = nil) throws {
        let name = "com.apple.quarantine"
        func readAttribute(_ buffer: UnsafeMutableRawPointer?, _ size: Int) -> Int {
            if let input { return fgetxattr(input, name, buffer, size, 0, 0) }
            return getxattr(source.path, name, buffer, size, 0, XATTR_NOFOLLOW)
        }
        let size = readAttribute(nil, 0)
        if size < 0 {
            if errno == ENOATTR || errno == ENOTSUP { return }
            throw posixError(source)
        }
        var bytes = [UInt8](repeating: 0, count: max(1, size))
        let count = bytes.withUnsafeMutableBytes { readAttribute($0.baseAddress, size) }
        guard count == size else { throw TransferError.sourceChanged(source) }
        let flags: UInt32, mode: mode_t
        if let output {
            var info = stat()
            guard fstat(output, &info) == 0 else { throw posixError(destination) }
            flags = info.st_flags; mode = info.st_mode & 0o7777
        } else {
            let item = try TransferIdentity.read(destination)
            flags = item.flags; mode = item.mode & 0o7777
        }
        func setFlags(_ value: UInt32) -> Int32 {
            if let output { return fchflags(output, value) }
            return lchflags(destination.path, value)
        }
        func setMode(_ value: mode_t) -> Int32 {
            if let output { return fchmod(output, value) }
            return lchmod(destination.path, value)
        }
        let adjusted = flags & TransferIdentity.lockingFlags != 0
        if adjusted && setFlags(flags & ~TransferIdentity.lockingFlags) != 0 { throw posixError(destination) }
        // A read-only item refuses the attribute just as a locked one does.
        let readOnly = mode & 0o200 == 0
        if readOnly && setMode(mode | 0o200) != 0 { throw posixError(destination) }
        let status = bytes.withUnsafeBytes { raw -> Int32 in
            if let output { return fsetxattr(output, name, raw.baseAddress, size, 0, 0) }
            return setxattr(destination.path, name, raw.baseAddress, size, 0, XATTR_NOFOLLOW)
        }
        let error = status == 0 ? nil : posixError(destination)
        if readOnly && setMode(mode) != 0 { throw posixError(destination) }
        if adjusted && setFlags(flags) != 0 { throw posixError(destination) }
        if let error { throw error }
    }
}
