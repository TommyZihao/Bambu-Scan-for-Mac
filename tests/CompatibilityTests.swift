import Foundation

@main enum CompatibilityTests {
    static func main() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let log = base.appendingPathComponent("Logs/wine.log")
        try fm.createDirectory(at:log.deletingLastPathComponent(),withIntermediateDirectories:true)
        defer { try? fm.removeItem(at:base) }
        let raw = """
        [2026-01-01 12:00:00.123] [info] [36] [KernelDevice.cpp:LogDeviceOnline:105]\u{20}
        >>> connected=true
        >>> blocked=false
        >>> device_model=Bambu Lite
        >>> license_valid=true
        >>> firmware_version=01.01.00.00
        >>> firmware_valid=true
        >>> firmware_below_minimum=false
        \(String(repeating:"=",count:72))

        """
        func check(_ text:String, _ link:LinkState = .online, client:Bool = true, port:Bool = true) throws -> Compatibility {
            try Data(text.utf8).write(to:log)
            let evidence = LinkEvidence.read(base:base,since:Date(timeIntervalSince1970:1),now:Date(timeIntervalSince1970:2_000_000_000))
            let snapshot = ConnectionSnapshot(device:"S1",link:link,evidence:evidence,hints:.init())
            return Compatibility(snapshot:snapshot,clientOK:client,portOK:port)
        }
        func expect(_ result:Compatibility, _ state:Compatibility.State) {
            precondition(result.state == state,result.summary)
        }
        try expect(check(raw),.known)
        try expect(check(raw,.offline),.pending)
        try expect(check(raw,client:false),.software)
        try expect(check(raw,port:false),.software)
        try expect(check(raw.replacingOccurrences(of:"01.01.",with:"01.02.")),.untested)
        try expect(check(raw.replacingOccurrences(of:"Bambu Lite",with:"Other")),.unknown)
        try expect(check(raw.replacingOccurrences(of:"minimum=false",with:"minimum=true")),.blocked)
        try expect(check(raw.replacingOccurrences(of:"license_valid=true",with:"license_valid=false")),.blocked)
        try expect(check(raw.replacingOccurrences(of:"01.01.00.00",with:"00.00.00.00\n>>> firmware_version=01.01.00.00")),.pending)
        try expect(check(String(raw.dropLast())),.pending)
        let bad = try check(raw.replacingOccurrences(of:"01.01.00.00",with:"private@example.com"))
        expect(bad,.unknown)
        precondition(!bad.summary.contains("private"))
        print("PASS current handshake, known and future firmware, minimum, model, permission, mismatch, redaction and offline")
        let active = base.appendingPathComponent("BambuScan")
        let root = base.appendingPathComponent("Versions")
        try fm.createDirectory(at:active,withIntermediateDirectories:true)
        let exe = active.appendingPathComponent("Bambu Scan.exe")
        let resource = active.appendingPathComponent("model.dat")
        try Data("model".utf8).write(to:resource)
        func setVersion(_ text:String) throws -> String {
            try Data(text.utf8).write(to:exe)
            return try Runtime.checksum(exe)
        }
        let b = try setVersion("B"), a = try setVersion("A")
        let shelf = ClientShelf(active:active,root:root,versions:[a:"1",b:"2"])
        let idle = { true }
        _ = try shelf.perform(select:nil,idle:idle)
        _ = try shelf.perform(select:nil,idle:idle)
        let first = shelf.list()[0]
        precondition(shelf.list().count == 1)
        _ = try setVersion("B")
        var calls = 0
        do {
            _ = try shelf.perform(select:first,idle:{ calls += 1; return calls == 1 })
            fatalError("late running guard")
        } catch {}
        let second = try shelf.inspect(active)
        precondition(second.version == "2")
        _ = try shelf.perform(select:first,idle:idle)
        let changed = try shelf.inspect(active)
        precondition(changed == first && shelf.list().contains(second))
        _ = try shelf.perform(select:second,idle:idle)
        let restored = try shelf.inspect(active)
        precondition(restored == second)
        let saved = root.appendingPathComponent(first.id).appendingPathComponent("model.dat")
        try Data("changed".utf8).write(to:saved)
        do { _ = try shelf.perform(select:first,idle:idle); fatalError("accepted changed resource") } catch {}
        try fm.removeItem(at:saved)
        try fm.createSymbolicLink(at:saved,withDestinationURL:resource)
        do { _ = try shelf.perform(select:first,idle:idle); fatalError("accepted symlink") } catch {}
        _ = try setVersion("unknown")
        do { _ = try shelf.perform(select:nil,idle:idle); fatalError("accepted unknown version") } catch {}
        print("PASS synthetic client copy, dedup, late busy veto, atomic exchange, rollback and file tamper refusal")
    }
}
