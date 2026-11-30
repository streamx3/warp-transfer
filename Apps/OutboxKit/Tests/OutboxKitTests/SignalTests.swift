// SPDX-License-Identifier: MPL-2.0

import Dispatch
import Foundation
import Synchronization
import Testing
@testable import OutboxKit

@Suite struct OutboxSignalTests {
    /// A name of its own per test, so parallel tests and a running app cannot interfere.
    func uniqueName() -> String { "\(OutboxSignal.name).test.\(UUID().uuidString)" }

    /// Polls `condition` for up to `timeout` seconds.
    func eventually(timeout: Double = 5, _ condition: () -> Bool) async throws -> Bool {
        let deadline = Date.now + timeout
        while Date.now < deadline {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    @Test func aPostReachesAnObserverInTheSameProcess() async throws {
        let name = uniqueName()
        let count = Mutex(0)
        let observer = try OutboxSignalObserver(name: name, queue: DispatchQueue(label: "test.signal")) {
            count.withLock { $0 += 1 }
        }
        #expect(OutboxSignal.post(name: name))
        #expect(try await eventually { count.withLock { $0 } >= 1 })
        observer.cancel()
    }

    @Test func cancelStopsDelivery() async throws {
        let name = uniqueName()
        let count = Mutex(0)
        let queue = DispatchQueue(label: "test.signal")
        let observer = try OutboxSignalObserver(name: name, queue: queue) { count.withLock { $0 += 1 } }
        OutboxSignal.post(name: name)
        #expect(try await eventually { count.withLock { $0 } == 1 })

        observer.cancel()
        observer.cancel()   // a second cancel does nothing
        OutboxSignal.post(name: name)
        try await Task.sleep(for: .milliseconds(300))
        queue.sync {}
        #expect(count.withLock { $0 } == 1)
    }

    @Test func releasingTheObserverCancelsIt() async throws {
        let name = uniqueName()
        let count = Mutex(0)
        let queue = DispatchQueue(label: "test.signal")
        var observer: OutboxSignalObserver? = try OutboxSignalObserver(name: name, queue: queue) {
            count.withLock { $0 += 1 }
        }
        OutboxSignal.post(name: name)
        #expect(try await eventually { count.withLock { $0 } == 1 })
        _ = observer
        observer = nil
        OutboxSignal.post(name: name)
        try await Task.sleep(for: .milliseconds(300))
        queue.sync {}
        #expect(count.withLock { $0 } == 1)
    }

    @Test func everyObserverHearsThePost() async throws {
        let name = uniqueName()
        let first = Mutex(0)
        let second = Mutex(0)
        let a = try OutboxSignalObserver(name: name, queue: DispatchQueue(label: "test.a")) { first.withLock { $0 += 1 } }
        let b = try OutboxSignalObserver(name: name, queue: DispatchQueue(label: "test.b")) { second.withLock { $0 += 1 } }
        OutboxSignal.post(name: name)
        #expect(try await eventually { first.withLock { $0 } == 1 && second.withLock { $0 } == 1 })
        a.cancel()
        b.cancel()
    }
}
