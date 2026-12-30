import Foundation

enum WirelessLab {
    static let host = Bundle.main.bundleURL.deletingLastPathComponent()
        .appendingPathComponent("S1 Wireless Lab.app", isDirectory: true)

    static func verifiedHost() -> URL? {
        guard let digest = Bundle.main.object(forInfoDictionaryKey: "S1WirelessLabHash") as? String,
              digest.count == 40, digest.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              host.path == host.resolvingSymlinksInPath().path else { return nil }
        let requirement = #"identifier "io.github.tommyzihao.s1scanhelper.wlanlab.host" and cdhash H"\#(digest)""#
        return Runtime.command("/usr/bin/codesign", ["--verify", "--deep", "--strict", "-R=" + requirement,
                                                      host.path]) ? host : nil
    }
}
