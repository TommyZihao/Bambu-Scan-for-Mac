"""Offline tests. Run python3 -B scripts/test_release.py from a source checkout."""
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import release


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        self.info = plistlib.loads(release.INFO.read_bytes())
        self.info.update(CFBundleShortVersionString="1.4.0", CFBundleVersion="9",
                         CFBundleDisplayName="S1 扫描助手 1.4 预览",
                         CFBundleIdentifier="io.github.tommyzihao.s1scanhelper.preview")
        build = release.ROOT / "build"
        build.mkdir(exist_ok=True)
        temp = tempfile.TemporaryDirectory(dir=build)
        self.addCleanup(temp.cleanup)
        self.work = Path(temp.name)

    def test_wireless_host(self):
        self.assertEqual(release.host_files(self.work, {}), set())
        with self.assertRaisesRegex(ValueError, "Missing wireless host"):
            release.host_files(self.work, {"S1WirelessHostRequired": True})
        for digest in ("", "0" * 39, "Z" * 40, 1):
            with self.assertRaises(ValueError):
                release.host_files(self.work, dict(self.info, S1WirelessLabHash=digest))
        content = self.work / release.HOST / "Contents"
        content.mkdir(parents=True)
        original = plistlib.loads((release.ROOT / "bridge/wireless/host/Info.plist").read_bytes())
        stamp = dict(self.info, S1WirelessLabHash="1" * 40)
        for key in release.COMPONENTS.values():
            stamp[key] = original[key]
        for field in ("CFBundleURLTypes", "S1USBDigest", "CFBundleIdentifier"):
            (content / "Info.plist").write_bytes(plistlib.dumps(dict(original, **{field: "wrong"})))
            with self.assertRaisesRegex(ValueError, "metadata"):
                release.host_files(self.work, stamp)

    def test_names(self):
        self.assertEqual(release.names(self.info),
                         ("S1 扫描助手 1.4 预览.app", "S1-Scan-for-Mac-1.4.0-preview9-arm64.dmg"))
        self.info.update(CFBundleDisplayName="S1 扫描助手", CFBundleIdentifier="io.github.tommyzihao.s1scanhelper")
        self.assertEqual(release.names(self.info), ("S1 扫描助手.app", "S1-Scan-for-Mac-1.4.0-arm64.dmg"))

    def test_reject_unsafe_metadata(self):
        for title in ("", " S1", "S1.app", ".", "..", "../stage", "one:two", "a\\b", "x\ny", "S1 扫描助手"):
            with self.subTest(title=title), self.assertRaises(ValueError):
                release.names(dict(self.info, CFBundleDisplayName=title))
        for key in ("CFBundleShortVersionString", "CFBundleVersion"):
            with self.assertRaises(ValueError):
                release.names(dict(self.info, **{key: "../../out"}))

    def test_release_upgrade_identity(self):
        stable = dict(self.info, CFBundleIdentifier="io.github.tommyzihao.s1scanhelper",
                      CFBundleDisplayName="S1 扫描助手", CFBundleVersion="10")
        self.assertEqual(release.names(stable), ("S1 扫描助手.app", "S1-Scan-for-Mac-1.4.0-arm64.dmg"))
        for key, value in (("CFBundleIdentifier", "io.github.tommyzihao.s1scanhelper.release"),
                           ("CFBundleIdentifier", "local.test.preview"),
                           ("CFBundleDisplayName", self.info["CFBundleDisplayName"]),
                           ("CFBundleExecutable", "S1ScanHelper2"),
                           ("CFBundleName", "S1")):
            with self.subTest(key=key, value=value), self.assertRaises(ValueError):
                release.names(dict(stable, **{key: value}))

    def test_no_overwrite(self):
        with patch.object(release, "ROOT", self.work), patch.object(subprocess, "Popen") as build:
            target = self.work / "dist" / release.names(self.info)[1]
            target.parent.mkdir()
            for file in (target, target.with_suffix(".dmg.sha256")):
                file.write_bytes(b"keep")
                with self.assertRaises(ValueError):
                    release.package(self.info)
                self.assertEqual(file.read_bytes(), b"keep")
                file.unlink()
                file.symlink_to("missing")
                with self.assertRaises(ValueError):
                    release.package(self.info)
                self.assertTrue(file.is_symlink())
                file.unlink()
            build.assert_not_called()

    def test_install_checks(self):
        swift = self.work / "LocalChecks.swift"
        exe = self.work / "checks"
        swift.write_bytes((release.ROOT / "src/Install.swift").read_bytes() +
                          (release.ROOT / "scripts/install_checks.swift").read_bytes())
        subprocess.run(["/usr/bin/xcrun", "swiftc", "-swift-version", "5", "-warnings-as-errors",
                        "-parse-as-library", swift, "-o", exe], check=True)
        subprocess.run([exe, self.work], check=True)


if __name__ == "__main__":
    unittest.main()
