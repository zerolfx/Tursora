import Foundation
import Darwin

/// Directory paths are argv values, never interpolated into executable shell text.
struct TerminalLaunchConfiguration {
    let directory: URL
    let shell: String
    /// Interactive arguments for the chosen shell, including any integration
    /// file. They stay separate argv values and are never quoted into text.
    let shellArguments: [String]
    let environment: [String]

    var executable: String { "/bin/sh" }
    var arguments: [String] {
        // SwiftTerm's currentDirectory chdir is best effort. Check it again in
        // the child so an unmounted directory cannot silently open another cwd.
        ["-c", "cd -- \"$1\" || exit 1; tursora_shell=\"$2\"; shift 2; exec \"$tursora_shell\" \"$@\"",
         "tursora-terminal", directory.path, shell] + shellArguments
    }

    static func make(directory: URL, shell: String,
                     shellArguments: [String] = TerminalShellIntegration.plainArguments,
                     environment: [String: String]) -> Self {
        var values = environment
        values["TERM"] = "xterm-256color"
        values["COLORTERM"] = "truecolor"
        values["TERM_PROGRAM"] = "Tursora"
        values["SHELL"] = shell
        values["PATH"] = values["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        return Self(directory: directory, shell: shell, shellArguments: shellArguments,
                    environment: values.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" })
    }

    static var userShell: String {
        if let value = getpwuid(getuid())?.pointee.pw_shell {
            let path = String(cString: value)
            if path.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return "/bin/zsh"
    }
}
