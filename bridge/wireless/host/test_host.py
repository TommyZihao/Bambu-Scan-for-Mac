"""No host, Wine, engine, TCC, or network operations. All fixtures are disposable."""
from pathlib import Path
import os
import plistlib
import re
import subprocess
import sys
import tempfile

from prepare_host import HERE


def run(*args, success=True):
    result = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if (result.returncode == 0) != success:
        raise RuntimeError(f"Unexpected command result {args[0]}: {result.stderr.decode(errors='replace')}")
    return result.stdout


def test(up, work):
    original = work / "S1 Wireless Lab.app"
    helper = work / "移至 另一个目录/S1 扫描助手.app/Contents/Helpers/S1 Wireless Lab.app"
    helper.parent.mkdir(parents=True)
    host_id = "io.github.tommyzihao.s1scanhelper.wlanlab.host"
    template = plistlib.loads((HERE / "Info.plist").read_bytes())
    pins = work / "helper.plist"
    template["S1MemoryDigest"] = "a" * 64
    pins.write_bytes(plistlib.dumps(template))
    build = run(HERE / "build.sh", up, original, pins).decode()
    digest = re.fullmatch(r"CDHash=([a-f0-9]{40})\n", build).group(1)
    run(HERE / "build.sh", up, original, success=False)
    link = work / "dangling.app"
    link.symlink_to(work / "not present")
    run(HERE / "build.sh", up, link, success=False)
    assert link.is_symlink()
    pins.write_bytes(plistlib.dumps({"S1BridgeDigest": "SET_AT_BUILD"}))
    run(HERE / "build.sh", up, work / "invalid.app", pins, success=False)
    assert not (work / "invalid.app").exists()
    run("/usr/bin/ditto", original, helper)
    verify = ["/usr/bin/codesign", "--verify", "--deep", "--strict",
              f'-R=identifier "{host_id}" and cdhash H"{digest}"']
    for app in (original, helper):
        run(*verify, app)
        expected = {"Info.plist", "MacOS/BambuScanLauncher", "_CodeSignature/CodeResources",
                    "Resources/Macport-LICENSE.txt"}
        contents = app / "Contents"
        assert {str(p.relative_to(contents)) for p in contents.rglob("*") if p.is_file()} == expected
        assert not any(p.is_symlink() for p in app.rglob("*"))
        info = plistlib.loads((contents / "Info.plist").read_bytes())
        assert info == template and info["CFBundleIdentifier"] == host_id
        assert not any(k in info for k in ["CFBundleURLTypes", "CFBundleDocumentTypes"])
        assert all(info.get(k) for k in ["NSLocationUsageDescription", "NSLocationWhenInUseUsageDescription",
                                         "NSLocationAlwaysAndWhenInUseUsageDescription", "NSLocalNetworkUsageDescription"])
        entitlement = run("/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", app)
        assert plistlib.loads(entitlement) == plistlib.loads((HERE.parent / "Location.entitlements").read_bytes())
        binary = contents / "MacOS" / info["CFBundleExecutable"]
        assert run("/usr/bin/lipo", "-archs", binary).strip() == b"arm64"
        payload = binary.read_bytes()
        for marker in [os.fsencode(work), os.fsencode(HERE), os.fsencode(Path.home()) + b"/",
                       b"--reset-app-data", b"--headless-smoke", b"bambu-scan://", b"--import-installer"]:
            assert marker not in payload, "Local path or upstream CLI exposed"
    (helper / "Contents/Resources/Macport-LICENSE.txt").write_bytes(b"changed")
    run(*verify, helper, success=False)
    print("Independent host signature, relocation, privacy, entitlements and tampering tests passed.")
    fixtures = work / "fixtures"
    fixtures.mkdir()
    test_exe = work / "stock-tests"
    run("/usr/bin/xcrun", "swiftc", "-swift-version", "5", "-parse-as-library",
        HERE / "Stock.swift", HERE / "StockTests.swift", "-o", test_exe)
    print(run(test_exe, fixtures).decode().strip())


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="s1-host-") as directory:
        test(Path(sys.argv[1]).resolve(), Path(directory))
