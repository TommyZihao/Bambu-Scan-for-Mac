"""Generate a small wireless host from a private prepare.py staging tree."""
from pathlib import Path
import ctypes
import os
import plistlib
import re
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent


def once(s, old, new):
    if s.count(old) != 1:
        raise ValueError(f"Unexpected upstream context {old!r}")
    return s.replace(old, new)


def region(s, start, end, replacement=""):
    left = s.index(start)
    right = s.index(end, left + len(start))
    return once(s, s[left:right], replacement)


def adapt(folder):
    paths = folder / "AppPaths.swift"
    s = region(paths.read_text(), "    func bundledEngineURL()", "    func wineBinaryURL()", """\
    func bundledEngineURL() -> URL? { Stock.shared?.engine }
    func bundledPtxCompileURL() -> URL? { Stock.shared?.compiler }
    func bundledWineRootURL() -> URL? { Stock.shared?.wine }

""")
    paths.write_text(s[:s.index("    private func hasWineBinary")] + "}\n")

    manager = folder / "WineManager.swift"
    s = once(manager.read_text(), 'Bundle.main.url(forResource: "bambu-scan-open-studio", withExtension: nil)',
             'Stock.shared?.studio')
    s = region(s, "    /// Forwards a", "    /// Cleanly terminates Wine")
    s = region(s, "    /// Shuts down runtime processes", "    func pingEngineSocket(")
    s = region(s, "    private func engineSocketPID(", "    private func connectUnixSocket(")
    s = region(s, "    private func readLE32(", "    private func writeFull(")
    s = once(s, "func launchBambuScan(initialURL: URL? = nil, onTermination:", "func launchBambuScan(onTermination:")
    s = region(s, '        var arguments = ["C:', "        proc.arguments = arguments",
               r'        let arguments = ["C:\\BambuScan\\Bambu Scan.exe"]' + "\n")
    # Never adopt another launcher's services or signal a process from a shared PID file.
    for name in ("engine", "wlan"):
        s = once(s, "if pingEngineSocket(path: paths." + name + "SocketPath) {\n            return\n        }",
                 "if pingEngineSocket(path: paths." + name + 'SocketPath) {\n'
                 '            throw WineManagerError.launchFailed("请先退出正在运行的 Bambu Scan。")\n        }')
    s = region(s, "        } else if let pidStr", "        try? FileManager.default.removeItem(at: paths.wlanSocketURL)",
               "        }\n\n")
    s = once(s, "        if let activeWine, activeWine.isRunning {",
             "        guard activeEngine != nil else { return }\n        if let activeWine, activeWine.isRunning {")
    s = once(s, "        if let wineserverURL = paths.wineserverBinaryURL(),",
             "        if ownsWineSession, let wineserverURL = paths.wineserverBinaryURL(),")
    s = once(s, "    private var wineProcess: Process?", "    private var wineProcess: Process?\n"
             "    private var ownsWineSession = false")
    s = once(s, "        try startWlanServerIfNeeded()\n        try preparePrefix()",
             "        try startWlanServerIfNeeded()\n        ownsWineSession = true\n        try preparePrefix()")
    s = once(s, "        bs_wlan_server_stop()", "        if ownsWineSession { bs_wlan_server_stop() }")
    s = once(s, "        try? FileManager.default.removeItem(at: paths.wlanSocketURL)",
             "        if ownsWineSession { try? FileManager.default.removeItem(at: paths.wlanSocketURL) }")
    manager.write_text(s)
    preflight = folder / "Preflight.swift"
    s = preflight.read_text()
    preflight.write_text(s[:s.index("    /// Launches ")] + "}\n")


def write_info(destination, helper):
    template = plistlib.loads((HERE / "Info.plist").read_bytes())
    reference = plistlib.loads(helper.read_bytes()) if helper else template
    for key in ("S1BridgeDigest", "S1USBDigest", "S1MemoryDigest"):
        if not re.fullmatch("[a-f0-9]{64}", reference[key]):
            raise ValueError(f"Invalid component digest: {key}")
        template[key] = reference[key]
    with destination.open("xb") as stream:
        plistlib.dump(template, stream)


def build(upstream, output, helper=None):
    if not output.is_absolute() or output.suffix != ".app" or os.path.lexists(output):
        raise ValueError("Expected a new absolute .app path")
    with tempfile.TemporaryDirectory(prefix=".host.", dir=output.parent) as work:
        src = Path(work) / "src"
        app = Path(work) / "S1 Wireless Lab.app"
        contents = app / "Contents"
        (contents / "MacOS").mkdir(parents=True)
        (contents / "Resources").mkdir()
        write_info(contents / "Info.plist", helper)
        subprocess.run([sys.executable, "-B", HERE.parent / "prepare.py", upstream, src], check=True)
        adapt(src / "macos-app")
        subprocess.run([HERE / "compile.sh", work, contents], check=True)
        subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", app], check=True)
        details = subprocess.check_output(["/usr/bin/codesign", "-dvvv", app],
                                          stderr=subprocess.STDOUT, text=True)
        digest = re.search(r"(?m)^CDHash=([a-f0-9]{40})$", details).group(1)
        # Exclusive publish on the same volume (Darwin RENAME_EXCL).
        rename = ctypes.CDLL(None, use_errno=True).renamex_np
        if rename(os.fsencode(app), os.fsencode(output), 4):
            error = ctypes.get_errno()
            raise OSError(error, os.strerror(error))
        print("CDHash=" + digest)


if __name__ == "__main__":
    build(*(Path(arg) for arg in sys.argv[1:]))
