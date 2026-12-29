import Foundation

/// Counts the notifications posted under one name by one object, for as long as it lives.
final class NotificationCounter {
    private(set) var count = 0
    private let center: NotificationCenter
    private var observer: NSObjectProtocol?

    init(_ name: Notification.Name, from object: AnyObject, in center: NotificationCenter = .default) {
        self.center = center
        observer = center.addObserver(forName: name, object: object, queue: nil) { [weak self] _ in self?.count += 1 }
    }

    deinit { if let observer { center.removeObserver(observer) } }
}
