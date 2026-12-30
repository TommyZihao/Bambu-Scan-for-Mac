import Foundation

@main enum WiFiActivityTests {
    static func main() {
        var events = WiFiActivity()
        precondition(!events.repeated(at: 0))
        for t in [0.0, 0.04, 2.42, 4.9, -2.0, Double.nan, .infinity] { events.record(at: t) }
        precondition(!events.repeated(at: 10))
        events.record(at: 13)
        precondition(events.repeated(at: 13))
        events.record(at: 15.4)
        precondition(!events.repeated(at: 12))
        precondition(events.repeated(at: 33))
        precondition(!events.repeated(at: 33.1))
        events.record(at: 34)
        precondition(!events.repeated(at: 35))
        events.record(at: 47)
        precondition(events.repeated(at: 48))
        precondition(!events.repeated(at: 68))
        let observer = WiFiObserver()
        precondition(observer.update(enabled:false) == .off)
        print("Wi-Fi activity tests passed")
    }
}
