import Darwin
import Foundation
import SystemConfiguration

/// Passive, system-wide Wi-Fi receive counters. No search, probes, network
/// names, addresses or location access. No attribution to an app or device.
final class WirelessTraffic: @unchecked Sendable {
    enum State: String, Sendable {
        case unavailable = "未见可用的 Wi-Fi 接口"
        case linkDown = "Wi-Fi 接口未就绪"
        case unknown = "Wi-Fi 接收变化待确认"
        case silent = "Wi-Fi 接口未观察到接收"
        case low = "Wi-Fi 接口少量接收"
        case active = "Wi-Fi 接口有接收流量"
        case receiveErrors = "Wi-Fi 接口接收错误计数增加"
    }

    struct Sample: Equatable, Sendable {
        let state: State
        let receivedBytes: UInt64?
        let receiveErrors: UInt64?
        let elapsed: Double?
        var summary: String { state.rawValue }
        var receivedBytesPerSecond: Double? {
            guard let receivedBytes, let elapsed else { return nil }
            return Double(receivedBytes) / elapsed
        }

        fileprivate init(_ state: State, bytes: UInt64? = nil, errors: UInt64? = nil, elapsed: Double? = nil) {
            self.state = state
            receivedBytes = bytes
            receiveErrors = errors
            self.elapsed = elapsed
        }
    }

    // Darwin getifaddrs exposes if_data, with 32-bit counters. The interface
    // index and administrative-change marker only identify a sampling span.
    struct Counters {
        let generation: Int64
        let bytes, packets, errors: UInt32
    }

    struct Interface {
        let index: UInt32
        let up, running: Bool
        let counters: Counters?
    }

    private let lock = NSLock()
    private var inventory = Inventory()
    private var previous: (index: UInt32, counters: Counters, time: Double)?

    /// Call from the background polling queue, normally every three seconds.
    func sample() -> Sample {
        lock.lock()
        defer { lock.unlock() }
        let interfaces = inventory.read(now: Self.clock())
        return observe(interfaces, now: Self.clock())
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        previous = nil
        inventory = Inventory()
    }

    private static func clock() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000
    }

    /// Synthetic readings use the same state machine without querying macOS.
    func sample(_ interfaces: [Interface]?, now: Double) -> Sample {
        lock.lock()
        defer { lock.unlock() }
        return observe(interfaces, now: now)
    }

    private func observe(_ interfaces: [Interface]?, now: Double) -> Sample {
        let old = previous
        previous = nil
        guard let interfaces, !interfaces.isEmpty else { return Sample(.unavailable) }
        let ready = interfaces.filter { $0.up && $0.running }
        guard let current = ready.first else { return Sample(.linkDown) }
        guard ready.count == 1, current.index != 0, let c = current.counters,
              now.isFinite, now >= 0 else { return Sample(.unknown) }
        previous = (current.index, c, now)
        guard let old, old.index == current.index, old.counters.generation == c.generation else {
            return Sample(.unknown)
        }
        let elapsed = now - old.time
        // An unusually long poll, a reset and a counter wrap all defeat a
        // reliable delta. Never invent traffic by doing modular subtraction.
        guard (1...6).contains(elapsed), c.bytes >= old.counters.bytes,
              c.packets >= old.counters.packets, c.errors >= old.counters.errors else {
            return Sample(.unknown)
        }
        let bytes = UInt64(c.bytes - old.counters.bytes)
        let errors = UInt64(c.errors - old.counters.errors)
        if (bytes == 0) != (c.packets == old.counters.packets) {
            // Inconsistent counters cannot establish silence or a valid rate.
            // An independently observed error increase is still meaningful.
            return errors > 0 ? Sample(.receiveErrors, errors: errors, elapsed: elapsed) : Sample(.unknown)
        }
        let state: State
        if errors > 0 {
            state = .receiveErrors
        } else if bytes == 0 {
            state = .silent
        } else {
            // A display band only. Even sustained background traffic from
            // another app can exceed this threshold.
            state = Double(bytes) / elapsed < 64 * 1024 ? .low : .active
        }
        return Sample(state, bytes: bytes, errors: errors, elapsed: elapsed)
    }

    /// Cache only local BSD interface labels. Re-enumerate on topology
    /// changes, periodically, and on reset. Never assume Wi-Fi is en0.
    struct Inventory {
        private var topology: Set<String> = []
        private var wifi: Set<String> = []
        private var refreshed: Double?

        mutating func names(_ labels: Set<String>, now: Double, discover: () -> Set<String>) -> Set<String> {
            if labels == topology, let refreshed, (0..<30).contains(now - refreshed) { return wifi }
            topology = labels
            wifi = discover().intersection(labels)
            refreshed = now
            return wifi
        }

        private static func discover() -> Set<String> {
            guard let interfaces = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else { return [] }
            return Set(interfaces.compactMap { interface in
                guard SCNetworkInterfaceGetInterfaceType(interface) == kSCNetworkInterfaceTypeIEEE80211,
                      let name = SCNetworkInterfaceGetBSDName(interface) else { return nil }
                return name as String
            })
        }

        mutating func read(now: Double) -> [Interface]? {
            var first: UnsafeMutablePointer<ifaddrs>?
            guard getifaddrs(&first) == 0, let first else { return nil }
            defer { freeifaddrs(first) }
            var links: [(String, ifaddrs)] = []
            var node: UnsafeMutablePointer<ifaddrs>? = first
            while let pointer = node {
                let entry = pointer.pointee
                node = entry.ifa_next
                // Inspect the address family only. IPv4/IPv6 rows must not
                // duplicate link statistics, and no address bytes are used.
                guard entry.ifa_addr?.pointee.sa_family == UInt8(AF_LINK),
                      let label = entry.ifa_name else { continue }
                links.append((String(cString: label), entry))
            }
            let wifi = names(Set(links.map(\.0)), now: now, discover: Self.discover)
            return links.compactMap { label, entry in
                guard wifi.contains(label) else { return nil }
                let counters = entry.ifa_data.map { data -> Counters in
                    let stats = data.assumingMemoryBound(to: if_data.self).pointee
                    let change = stats.ifi_lastchange
                    return Counters(generation: Int64(change.tv_sec) * 1_000_000 + Int64(change.tv_usec),
                                    bytes: stats.ifi_ibytes, packets: stats.ifi_ipackets, errors: stats.ifi_ierrors)
                }
                return Interface(index: if_nametoindex(entry.ifa_name), up: entry.ifa_flags & UInt32(IFF_UP) != 0,
                                 running: entry.ifa_flags & UInt32(IFF_RUNNING) != 0, counters: counters)
            }
        }
    }
}
