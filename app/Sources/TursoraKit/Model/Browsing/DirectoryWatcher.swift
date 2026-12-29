import Foundation
import CoreServices

/// Watches a directory with FSEvents and reports changed paths on the main
/// queue. Per-file events for the subtree are delivered; the owner filters
/// them down to the folders it actually displays. Dolphin does the same
/// job with KDirWatch.
final class DirectoryWatcher {

    let directory: URL
    private let handler: ([String]) -> Void
    private var stream: FSEventStreamRef?

    init(directory: URL, handler: @escaping ([String]) -> Void) {
        self.directory = directory
        self.handler = handler
        start()
    }

    deinit { stop() }

    private func start() {
        var context = FSEventStreamContext(version: 0,
                                           info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, eventPaths, _, _ in
            guard let info else { return }
            let watcher = Unmanaged<DirectoryWatcher>.fromOpaque(info).takeUnretainedValue()
            let paths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue() as NSArray as? [String] ?? []
            watcher.handler(paths)
        }
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer)
        let realPath = directory.resolvingSymlinksInPath().path
        guard let s = FSEventStreamCreate(nil, callback, &context, [realPath] as CFArray,
                                          FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.25, flags) else { return }
        FSEventStreamSetDispatchQueue(s, .main)
        FSEventStreamStart(s)
        stream = s
    }

    private func stop() {
        guard let s = stream else { return }
        FSEventStreamStop(s)
        FSEventStreamInvalidate(s)
        FSEventStreamRelease(s)
        stream = nil
    }
}
