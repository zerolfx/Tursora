import Foundation

/// An observer that stops observing when it is released, so its owner needs no `deinit`.
final class NotificationToken {
    private let center: NotificationCenter
    private let observer: NSObjectProtocol

    fileprivate init(center: NotificationCenter, observer: NSObjectProtocol) {
        self.center = center
        self.observer = observer
    }

    deinit { center.removeObserver(observer) }
}

extension NotificationCenter {
    /// Without a queue the handler runs on the posting thread, before `post` returns.
    func observe(_ name: Notification.Name, object: Any? = nil, queue: OperationQueue? = nil,
                 using handler: @escaping (Notification) -> Void) -> NotificationToken {
        NotificationToken(center: self, observer: addObserver(forName: name, object: object, queue: queue, using: handler))
    }
}
