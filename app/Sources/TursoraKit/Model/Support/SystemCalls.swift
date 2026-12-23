import Foundation
import Darwin

/// What `errno` says about the call that just failed on `url`. Pass a URL made
/// before the call: making one asks the disk and may change `errno`.
func posixError(_ url: URL) -> Error {
    NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: url.path])
}

extension URL {
    /// The bytes of an extended attribute, or nil when the item has none or an
    /// empty one, or its volume keeps none. A link is followed.
    func extendedAttribute(_ name: String) throws -> Data? {
        let length = getxattr(path, name, nil, 0, 0, 0)
        if length < 0, errno != ENOATTR, errno != ENOTSUP { throw posixError(self) }
        guard length > 0 else { return nil }
        var data = Data(count: length)
        let read = data.withUnsafeMutableBytes { getxattr(path, name, $0.baseAddress, length, 0, 0) }
        guard read == length else { throw POSIXError(.EIO) }
        return data
    }
}
