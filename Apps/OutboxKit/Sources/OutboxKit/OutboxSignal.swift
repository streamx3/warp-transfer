// SPDX-License-Identifier: MPL-2.0

import Dispatch
import Foundation
import notify
import Synchronization

/// The Darwin notification that says "the outbox changed; drain it".
///
/// It carries no payload, and it reaches only a running process: a suspended app gets it when it
/// resumes and a terminated one never does. So the app also drains at launch and on every
/// foreground, and the signal only makes that sooner.
public enum OutboxSignal {
    public static let name = "com.streamx3.warpcore.outbox.changed"

    /// Posts the signal to every process observing it. `name` exists for tests.
    @discardableResult
    public static func post(name: String = OutboxSignal.name) -> Bool {
        notify_post(name) == UInt32(NOTIFY_STATUS_OK)
    }
}

/// Calls a handler on the caller's queue each time the signal is posted, until `cancel()` or
/// deinit.
public final class OutboxSignalObserver: Sendable {
    /// The notify token, or nil once cancelled. A token number is reused after `notify_cancel`,
    /// so it must be cancelled exactly once.
    private let token: Mutex<Int32?>

    public init(name: String = OutboxSignal.name, queue: DispatchQueue,
                handler: @escaping @Sendable () -> Void) throws(OutboxSignalError) {
        var token: Int32 = 0
        let status = notify_register_dispatch(name, &token, queue) { _ in handler() }
        guard status == UInt32(NOTIFY_STATUS_OK) else { throw OutboxSignalError(status: status) }
        self.token = Mutex(token)
    }

    public func cancel() {
        guard let token = token.withLock({ value in defer { value = nil }; return value }) else { return }
        notify_cancel(token)
    }

    deinit { cancel() }
}

public struct OutboxSignalError: Error, Equatable, CustomStringConvertible {
    /// A `NOTIFY_STATUS_*` value from notify.h.
    public let status: UInt32

    public var description: String { "could not observe the outbox signal (notify status \(status))" }
}
