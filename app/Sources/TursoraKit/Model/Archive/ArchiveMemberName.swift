import Foundation

/// Where bsdtar puts an entry of a given name: its own rewrites, reproduced so
/// a row resolves to the path extraction will really write. A leading `/` is
/// removed, an `X:` drive prefix is removed, `.` components are dropped and
/// repeated separators collapse. All measured against bsdtar itself.
struct ArchiveMemberName {
    let components: [String]
    /// Whether the name has a `..` component.
    let escapesRoot: Bool
    var path: String { components.joined(separator: "/") }

    /// Nil for a name that stands for nothing, such as `/` or `./`.
    init?(_ raw: String) {
        // `C:/win.txt` extracts to `win.txt`: the whole drive prefix goes.
        let text = Self.hasDrivePrefix(raw) ? raw.dropFirst(2) : raw[...]
        let pieces = text.split(separator: "/", omittingEmptySubsequences: true).map(String.init).filter { $0 != "." }
        escapesRoot = pieces.contains("..")
        components = pieces.filter { $0 != ".." }
        if components.isEmpty { return nil }
    }

    /// Only an ASCII letter makes a drive prefix, as in libarchive: `上:下册.txt`
    /// extracts under its whole name (measured).
    static func hasDrivePrefix(_ raw: String) -> Bool {
        let start = Array(raw.prefix(2))
        return start.count == 2 && start[1] == ":" && start[0].isASCII && start[0].isLetter
    }

    /// A name the listing itself had to escape cannot be addressed back to
    /// bsdtar: a control character comes through as `\t`, and the escaped
    /// spelling does not match on extraction. For ZIP this test is exact —
    /// libarchive folds a literal backslash in an entry name to `/`, so a
    /// backslash surviving into a listing is always an escape.
    static func isAddressable(_ raw: String) -> Bool { !raw.contains("\\") }

    /// The pattern that names exactly this member. Escaping is mandatory:
    /// unescaped `star*.txt` takes three files, escaped takes one (measured).
    /// A `^` anchors a pattern's start and a `$` its end, so those name another
    /// entry or none. Over-escaping is harmless.
    static func escape(_ raw: String) -> String {
        var escaped = ""
        for character in raw {
            if #"\*?[]^$"#.contains(character) { escaped.append("\\") }
            escaped.append(character)
        }
        return escaped
    }
}
