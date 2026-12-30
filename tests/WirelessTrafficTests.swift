// swiftc -swift-version 5 -O src/WirelessTraffic.swift tests/WirelessTrafficTests.swift -o "$TMPDIR/wifi-tests"
// Synthetic data only. These tests never call the system interface reader.
import Foundation

@main private enum WirelessTrafficTests {
    typealias Interface = WirelessTraffic.Interface
    typealias Sample = WirelessTraffic.Sample

    static func link(_ bytes: UInt32 = 1000, packets: UInt32 = 10, errors: UInt32 = 0,
                     index: UInt32 = 1, generation: Int64 = 0,
                     up: Bool = true, running: Bool = true) -> Interface {
        .init(index: index, up: up, running: running,
              counters: .init(generation: generation, bytes: bytes, packets: packets, errors: errors))
    }

    static func empty(_ sample: Sample, _ state: WirelessTraffic.State, line: UInt = #line) {
        precondition(sample.state == state && sample.receivedBytes == nil && sample.elapsed == nil &&
                     sample.receiveErrors == nil && sample.receivedBytesPerSecond == nil,
                     "Ambiguous reading leaked a rate or delta", line: line)
    }

    static func main() {
        let monitor = WirelessTraffic()
        let down = link(index: 2, up: false), stopped = link(index: 3, running: false)
        let live = link()
        empty(monitor.sample(nil, now: 0), .unavailable)
        empty(monitor.sample([], now: 1), .unavailable)
        empty(monitor.sample([down, stopped], now: 2), .linkDown)
        empty(monitor.sample([live], now: 3), .unknown)
        let silent = monitor.sample([down, live], now: 6)
        precondition(silent.state == .silent && silent.receivedBytes == 0 && silent.elapsed == 3 &&
                     silent.receiveErrors == 0 && silent.receivedBytesPerSecond == 0)
        let low = monitor.sample([link(4000, packets: 14), stopped], now: 9)
        precondition(low.state == .low && low.receivedBytes == 3000 && low.receivedBytesPerSecond == 1000)
        let boundary: UInt32 = 4000 + 3 * 64 * 1024
        let active = monitor.sample([link(boundary, packets: 200)], now: 12)
        precondition(active.state == .active && active.receivedBytesPerSecond == 64 * 1024)
        let errors = monitor.sample([link(boundary, packets: 200, errors: 4)], now: 15)
        precondition(errors.state == .receiveErrors && errors.receiveErrors == 4 && errors.receivedBytes == 0)
        let busyErrors = monitor.sample([link(800000, packets: 800, errors: 5)], now: 18)
        precondition(busyErrors.state == .receiveErrors && busyErrors.receiveErrors == 1)
        let inconsistent = monitor.sample([link(800000, packets: 801, errors: 6)], now: 21)
        precondition(inconsistent.state == .receiveErrors && inconsistent.receiveErrors == 1 &&
                     inconsistent.receivedBytesPerSecond == nil)
        for sample in [silent, low, active, errors] {
            precondition(sample.summary.contains("Wi-Fi") && !sample.summary.contains("S1"))
        }
        print("PASS unavailable, not ready, first sample, receive bands and errors")

        let missing = Interface(index: 1, up: true, running: true, counters: nil)
        for (invalid, state): ([Interface]?, WirelessTraffic.State) in [
            (nil, .unavailable), ([], .unavailable), ([down], .linkDown),
            ([live, link(index: 2)], .unknown), ([live, live], .unknown),
            ([missing], .unknown), ([link(index: 0)], .unknown)
        ] {
            monitor.reset()
            empty(monitor.sample([live], now: 1), .unknown)
            empty(monitor.sample(invalid, now: 4), state)
            empty(monitor.sample([live], now: 7), .unknown)
        }
        empty(monitor.sample([link(index: 2)], now: 10), .unknown)
        empty(monitor.sample([link(index: 2, generation: 10)], now: 13), .unknown)
        monitor.reset()
        empty(monitor.sample([link(index: 2, generation: 10)], now: 16), .unknown)
        print("PASS missing data, multiple or changed interfaces, administrative changes and reset")

        for (before, after) in [
            (link(3000), live),
            (link(.max - 100, packets: 9), live),
            (link(900, packets: .max), live),
            (link(900, packets: 8, errors: .max), live),
            (link(1000, packets: 8), live),
            (link(900), live)
        ] {
            monitor.reset()
            empty(monitor.sample([before], now: 10), .unknown)
            empty(monitor.sample([after], now: 13), .unknown)
            precondition(monitor.sample([after], now: 16).state == .silent)
        }
        for now: Double in [-1, .nan, .infinity, 9, 10, 10.999, 16.001, 300] {
            monitor.reset()
            empty(monitor.sample([live], now: 10), .unknown)
            empty(monitor.sample([link(1500, packets: 15)], now: now), .unknown)
        }
        monitor.reset()
        empty(monitor.sample([live], now: 0), .unknown)
        precondition(monitor.sample([live], now: 1).state == .silent)
        precondition(monitor.sample([live], now: 7).state == .silent)
        print("PASS counter decreases, wrap, inconsistent deltas and abnormal sample intervals")

        var inventory = WirelessTraffic.Inventory()
        var calls = 0
        func discover() -> Set<String> {
            calls += 1
            return ["radio1", "radio2"]
        }
        let labels: Set<String> = ["radio1", "other"]
        for i in 0..<10 {
            precondition(inventory.names(labels, now: Double(i * 3), discover: discover) == ["radio1"])
        }
        precondition(calls == 1)
        precondition(inventory.names(labels, now: 30, discover: discover) == ["radio1"])
        precondition(calls == 2)
        precondition(inventory.names(["other", "radio2"], now: 33, discover: discover) == ["radio2"])
        precondition(calls == 3)
        precondition(inventory.names(["other", "radio2"], now: 2, discover: discover) == ["radio2"])
        precondition(calls == 4)
        print("PASS bounded adapter discovery cache and topology invalidation")
    }
}
