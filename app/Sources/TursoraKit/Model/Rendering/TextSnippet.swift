import Darwin
import Foundation

/// The beginning of a text file: what its icon draws and what the preview pane
/// renders as Markdown. A content search shares the decoding.
struct TextSnippet {
    let text: String
    let bytesRead: Int

    static let smallestRead = 65_536

    /// The first `limit` characters, without the white space around them; nil
    /// for anything but a regular file that holds clean text.
    static func read(from url: URL, limit: Int) -> TextSnippet? {
        guard url.isFileURL else { return nil }
        // Opening a FIFO normally blocks before a file handle can inspect it.
        // Nonblocking open followed by fstat also rejects replacement devices.
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_CLOEXEC | O_NONBLOCK) } ?? -1
        }
        guard descriptor >= 0 else { return nil }
        defer { Darwin.close(descriptor) }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0,
              metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { return nil }
        var bytes = [UInt8](repeating: 0, count: max(smallestRead, min(limit * 4, 2_097_152)))
        let count = bytes.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
        guard count > 0 else { return nil }
        let data = Data(bytes.prefix(count))
        guard let text = decode(data, isTruncated: metadata.st_size > off_t(count)) else { return nil }
        let excerpt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !excerpt.isEmpty else { return nil }
        return TextSnippet(text: String(excerpt.prefix(limit)), bytesRead: count)
    }

    static func decode(_ data: Data, isTruncated: Bool = false) -> String? {
        var bytes = Array(data)
        let text: String?
        if bytes.starts(with: [0xff, 0xfe]) || bytes.starts(with: [0xfe, 0xff]) {
            let littleEndian = bytes[0] == 0xff
            bytes.removeFirst(2)
            if bytes.count % 2 != 0 {
                guard isTruncated else { return nil }
                bytes.removeLast()
            }
            var units = stride(from: 0, to: bytes.count, by: 2).map { index -> UInt16 in
                let first = UInt16(bytes[index]), second = UInt16(bytes[index + 1])
                return littleEndian ? first | second << 8 : first << 8 | second
            }
            if isTruncated, let last = units.last, (0xd800...0xdbff).contains(last) { units.removeLast() }
            var index = 0
            while index < units.count {
                let unit = units[index]
                if (0xd800...0xdbff).contains(unit) {
                    guard index + 1 < units.count, (0xdc00...0xdfff).contains(units[index + 1]) else { return nil }
                    index += 2
                } else {
                    guard !(0xdc00...0xdfff).contains(unit) else { return nil }
                    index += 1
                }
            }
            text = String(decoding: units, as: UTF16.self)
        } else {
            if bytes.starts(with: [0xef, 0xbb, 0xbf]) { bytes.removeFirst(3) }
            var decoded = String(bytes: bytes, encoding: .utf8)
            // A bounded read can split the final Unicode scalar. Only repair
            // an incomplete suffix; invalid bytes in the body remain rejected.
            if decoded == nil, isTruncated {
                for removed in 1...min(3, bytes.count) {
                    let prefix = bytes.dropLast(removed)
                    let suffix = bytes.suffix(removed)
                    guard let lead = suffix.first,
                          (0xc2...0xf4).contains(lead),
                          suffix.dropFirst().allSatisfy({ (0x80...0xbf).contains($0) }) else { continue }
                    if suffix.count > 1 {
                        let second = suffix[suffix.index(after: suffix.startIndex)]
                        if (lead == 0xe0 && second < 0xa0) || (lead == 0xed && second > 0x9f)
                            || (lead == 0xf0 && second < 0x90) || (lead == 0xf4 && second > 0x8f) { continue }
                    }
                    let expected = lead < 0xe0 ? 2 : (lead < 0xf0 ? 3 : 4)
                    if removed < expected, let valid = String(bytes: prefix, encoding: .utf8) {
                        decoded = valid
                        break
                    }
                }
            }
            text = decoded
        }
        guard let text, !text.unicodeScalars.contains(where: {
            ($0.value < 0x20 && ![9, 10, 13].contains($0.value)) || $0.value == 0x7f
        }) else { return nil }
        return text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }
}
