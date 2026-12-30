import CoreWLAN
import Foundation

/// One search can deliver multiple cache updates a couple of seconds apart.
/// Only retain the times of two distinct bursts. They identify neither a
/// network nor the application that caused the updates.
struct WiFiActivity {
    enum Status { case off, unavailable, observing, repeated }

    private var previous, latest: TimeInterval?
    private static let lifetime: TimeInterval = 20

    mutating func record(at time: TimeInterval) {
        guard time.isFinite else { return }
        if let latest {
            guard time >= latest else { return }
            guard time - latest >= 5 else { return }
        }
        previous = latest
        latest = time
    }

    func repeated(at time: TimeInterval) -> Bool {
        guard let latest, let previous else { return false }
        return latest - previous <= Self.lifetime && (0...Self.lifetime).contains(time - latest)
    }
}

/// Subscription is independent from the scanner, and never calls an interface
/// query, a network scan or a location service. Keep the same client while
/// enabled. A new listener per subscription isolates late callbacks.
final class WiFiObserver {
    private final class Listener: NSObject, CWEventDelegate {
        private let lock = NSLock()
        private var activity = WiFiActivity()
        private var failed = false
        func scanCacheUpdatedForWiFiInterface(withName _: String) {
            lock.lock()
            defer { lock.unlock() }
            activity.record(at: Date.timeIntervalSinceReferenceDate)
        }
        func clientConnectionInterrupted() { markFailed() }
        func clientConnectionInvalidated() { markFailed() }
        func markFailed() {
            lock.lock()
            defer { lock.unlock() }
            failed = true
        }
        var status: WiFiActivity.Status {
            lock.lock()
            defer { lock.unlock() }
            if failed { return .unavailable }
            return activity.repeated(at: Date.timeIntervalSinceReferenceDate) ? .repeated : .observing
        }
    }

    private var listener: Listener?
    private var client: CWWiFiClient?

    // The dashboard owns this observer and polls it on the main thread.
    func update(enabled: Bool) -> WiFiActivity.Status {
        guard enabled else { stop(); return .off }
        if let listener { return listener.status }
        let client = CWWiFiClient.shared()
        guard client.delegate == nil else { return .unavailable }
        let listener = Listener()
        self.listener = listener
        self.client = client
        client.delegate = listener
        do { try client.startMonitoringEvent(with: .scanCacheUpdated) }
        catch { listener.markFailed() }
        return listener.status
    }

    private func stop() {
        if let client, client.delegate === listener {
            client.delegate = nil
            try? client.stopMonitoringEvent(with: .scanCacheUpdated)
        }
        client = nil
        listener = nil
    }
    deinit { stop() }
}
