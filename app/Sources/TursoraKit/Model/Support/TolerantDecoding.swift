import Foundation

// A saved file outlives the version that wrote it, and its values may be
// anything. What can still be used is kept; the rest falls back to a default.

extension KeyedDecodingContainer {
    /// Replaces `value`, which starts at its default, if `key` holds one that decodes.
    func read<T: Decodable>(_ key: Key, into value: inout T) {
        if let decoded = try? decode(T.self, forKey: key) { value = decoded }
    }
}

/// Decodes to nil instead of failing, so one malformed entry in a saved
/// array or dictionary drops only itself (workspace and directory-view files).
struct LossyDecoded<Value: Decodable>: Decodable {
    let value: Value?
    init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
}
