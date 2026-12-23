import Foundation

/// Where the application keeps the files it owns.
enum AppStorageLocation {
    static var supportFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Tursora", isDirectory: true)
    }

    /// `name` in Application Support; the file named by the environment
    /// `variable` instead, for checks of the packaged application that must
    /// leave the user's own file alone; and a private temporary file on a
    /// headless run.
    static func file(_ name: String, overriddenBy variable: String) -> URL {
        if RunMode.isHeadless {
            let folder = "tursora-\((name as NSString).deletingPathExtension)-smoke-"
                + "\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)"
            return FileManager.default.temporaryDirectory
                .appendingPathComponent(folder, isDirectory: true).appendingPathComponent(name)
        }
        if let path = ProcessInfo.processInfo.environment[variable], path.hasPrefix("/"), !path.contains("\0") {
            return URL(fileURLWithPath: path)
        }
        return supportFolder.appendingPathComponent(name)
    }
}
