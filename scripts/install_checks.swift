
// Appended to an unmodified copy of src/Install.swift by test_release.py.
// All packages and destinations here are tiny synthetic local fixtures.
private extension S1Transfer {
    func checkRedirects() {
        func permits(_ path: String) -> Bool { allowed(URL(string: path)) }
        precondition(permits("https://release-assets.githubusercontent.com/test"))
        precondition(!permits("http://github.com/test"))
        precondition(!permits("https://github.com.example.invalid/test"))
        precondition(!permits("https://example.invalid@github.com/test"))
        precondition(!permits("https://github.com:8080/test"))
    }
}

private extension S1Install {
    static func offlineChecks(root: URL) throws {
        func reject<T>(_ body: () throws -> T) {
            do { _ = try body(); fatalError("Accepted invalid installer input") }
            catch { precondition(error is S1SetupFailure) }
        }
        let local = root.appendingPathComponent("任意 文件名.dmg")
        let alias = root.appendingPathComponent("alias.dmg")
        let spec = S1Package(title: "fixture", source: URL(string: "https://example.invalid/fixture.dmg")!,
                             size: 3, sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
                             hosts: [])
        precondition(macPackage.size == 182861530 && winPackage.size == 1166013976)
        precondition(macPackage.sha256 == "c4a70991dd701e9b1e9ee2ee33ba2ff759e4a4e41c6584487dbf258d6c006c98")
        precondition(winPackage.sha256 == "fb4f9f0d15bfd5a819b118d2b567a25596da520d1fab309056dcfa9e2f7c0013")
        S1Transfer(macPackage, to: local) { _ in }.checkRedirects()
        func verify(_ candidate: URL) throws -> Data {
            let staging = try temporaryFolder(in: root)
            defer { try? fm.removeItem(at: staging) }
            let result = try prepare(spec, local: candidate, in: staging) { _ in }
            return try Data(contentsOf: result)
        }
        let good = Data("abc".utf8)
        try good.write(to: local)
        let result = try verify(local)
        precondition(result == good)
        try fm.createSymbolicLink(at: alias, withDestinationURL: local)
        reject { try verify(alias) }
        try Data("aba".utf8).write(to: local)
        reject { try verify(local) }
        try Data("ab".utf8).write(to: local)
        reject { try verify(local) }
        let src = try temporaryFolder(in: root)
        let dst = try temporaryFolder(in: root)
        let sentinel = dst.appendingPathComponent("existing")
        try good.write(to: sentinel)
        try good.write(to: src.appendingPathComponent("fixture"))
        reject { try installFolder(src, to: dst) }
        reject { try publish(local, at: sentinel) }
        let preserved = try Data(contentsOf: sentinel)
        precondition(preserved == good)
        try fm.removeItem(at: sentinel)
        try installFolder(src, to: dst)
        let bytes = try Data(contentsOf: dst.appendingPathComponent("fixture"))
        precondition(bytes == good)
        precondition(!verifiedMac(dst))
        print("PASS local hash, size, link, redirect, invalid bundle and no-overwrite checks")
    }
}

@main private enum LocalChecks {
    static func main() throws {
        try S1Install.offlineChecks(root: URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true))
    }
}
