import Foundation
import Darwin

/// Where a shell says it is. A launch directory is not evidence of the shell's
/// current working directory; only what it reports is.
enum TerminalFolderReport {
    /// OSC 7 may use the machine's hostname. Accept only this host's names,
    /// localhost, or no host; never interpret a remote file URL as local state.
    static func localDirectory(_ value: String?, localHostNames: Set<String>) -> URL? {
        // Parse before constructing a file URL: Foundation can normalize a
        // relative file: path against the process cwd and discard decorations.
        guard let value, let components = URLComponents(string: value),
              components.scheme?.lowercased() == "file",
              components.user == nil, components.password == nil, components.port == nil,
              components.query == nil, components.fragment == nil, components.path.hasPrefix("/"),
              // Foundation on macOS 27.2 leaves `%00` encoded in `path` instead
              // of decoding it to NUL, so the encoded form is refused as well.
              !components.path.contains("\0"), !components.percentEncodedPath.lowercased().contains("%00"),
              components.path.utf8.count <= 32_768 else { return nil }
        let host = components.host?.lowercased() ?? ""
        let names = Set(localHostNames.map { $0.lowercased() })
        guard host.isEmpty || host == "localhost" || names.contains(host) else { return nil }
        // `standardized` only resolves "." and ".."; `standardizedFileURL` also
        // drops a leading /private, which would rename the folder the shell
        // actually reported. Loop protection compares both spellings instead.
        return URL(fileURLWithPath: components.path, isDirectory: true).standardized
    }

    /// Folder identity for sync decisions. A browsed URL and one rebuilt from
    /// an OSC 7 path describe the same place with different URL spellings, so
    /// loop protection compares standardized paths rather than URL values.
    static func isSameDirectory(_ first: URL?, _ second: URL?) -> Bool {
        guard let first, let second else { return false }
        return first.itemPath == second.itemPath
    }

    static var localHostNames: Set<String> {
        // The shell hooks report `gethostname()` (zsh's $HOST) in their OSC 7
        // URLs, while ProcessInfo.hostName is a reverse-DNS lookup that can
        // return the router's or ISP's name for this machine instead. Accept
        // both, or every report of a session is dropped as remote.
        var names: Set<String> = [ProcessInfo.processInfo.hostName.lowercased()]
        if let kernelName = kernelHostName { names.insert(kernelName) }
        for name in names where name.hasSuffix(".local") {
            names.insert(String(name.dropLast(6)))
        }
        return names
    }

    /// The name the kernel holds for this machine, which shells report.
    static var kernelHostName: String? {
        var buffer = [CChar](repeating: 0, count: 256)
        guard gethostname(&buffer, buffer.count) == 0 else { return nil }
        let name = String(cString: buffer).lowercased()
        return name.isEmpty ? nil : name
    }
}
