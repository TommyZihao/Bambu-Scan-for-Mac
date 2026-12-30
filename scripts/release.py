"""Build and check the macOS release without opening the application or a Wine prefix."""
import hashlib
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parent.parent
INFO = ROOT / "src/Info.plist"
COMPONENTS = {"cudart64_12.so": "S1BridgeDigest", "wineusb.so": "S1USBDigest", "ntdll.so": "S1MemoryDigest"}
WINE_ARCHIVE = "wine-11.0.tar.xz"
WINE_SHA = "c07a6857933c1fc60dff5448d79f39c92481c1e9db5aa628db9d0358446e0701"
NOTES = "使用说明.txt"
APP_ID = "io.github.tommyzihao.s1scanhelper"


def require(ok, message):
    if not ok:
        raise ValueError(message)


def names(info):
    title = info.get("CFBundleDisplayName")
    version = info.get("CFBundleShortVersionString")
    build = info.get("CFBundleVersion")
    identifier = info.get("CFBundleIdentifier")
    require(isinstance(title, str) and title and title == title.strip() and title.isprintable()
            and not title.startswith((".", "-")) and not title.endswith((".", ".app"))
            and not any(c in title for c in "/:\\") and len(title.encode()) <= 251,
            "Invalid CFBundleDisplayName")
    for field in (version, build):
        require(isinstance(field, str) and re.fullmatch(r"[0-9]+(?:\.[0-9]+){0,2}", field),
                "Invalid release version or build")
    require(identifier in (APP_ID, APP_ID + ".preview"), "Unexpected bundle identifier")
    require(info.get("CFBundleName") == "S1 扫描助手" and info.get("CFBundleExecutable") == "S1ScanHelper",
            "Unexpected helper name or executable")
    preview = identifier.endswith(".preview")
    if preview:
        require(title != info.get("CFBundleName"), "The preview must have a distinct name")
    else:
        require(title == info["CFBundleName"], "Keep the installed release name on upgrade")
    suffix = "-preview" + build if preview else ""
    return title + ".app", f"S1-Scan-for-Mac-{version}{suffix}-arm64.dmg"


def digest(path):
    hasher = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            hasher.update(block)
    return hasher.hexdigest()


def files(root):
    require(root.is_dir() and not root.is_symlink(), f"Invalid directory: {root.name}")
    results = set()
    for path in root.rglob("*"):
        require(not path.is_symlink() and (path.is_dir() or path.is_file()), f"Unexpected link or special file: {path.name}")
        if path.is_file():
            results.add(path.relative_to(root).as_posix())
    return results


HOST = "Contents/Helpers/S1 Wireless Lab.app"


def host_files(app, actual):
    if "S1WirelessLabHash" not in actual:
        require(not actual.get("S1WirelessHostRequired"), "Missing wireless host pin")
        return set()
    pinned = actual["S1WirelessLabHash"]
    require(isinstance(pinned, str) and re.fullmatch("[0-9a-f]{40}", pinned), "Invalid wireless host pin")
    host = app / HOST
    executable = host / "Contents/MacOS/BambuScanLauncher"
    data = plistlib.loads((host / "Contents/Info.plist").read_bytes())
    expected = plistlib.loads((ROOT / "bridge/wireless/host/Info.plist").read_bytes())
    for key in COMPONENTS.values():
        expected[key] = actual[key]
    require(data == expected and not data.get("CFBundleURLTypes"), "Unexpected wireless host metadata")
    require((host / "Contents/Resources/Macport-LICENSE.txt").read_bytes() == (ROOT / "bridge/LICENSE").read_bytes(),
            "Wrong wireless host license")
    require(os.access(executable, os.X_OK) and
            subprocess.check_output(["/usr/bin/lipo", "-archs", executable], text=True).strip() == "arm64",
            "Invalid wireless executable")
    rule = f'identifier "{APP_ID}.wlanlab.host" and cdhash H"{pinned}"'
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", "-R=" + rule, host], check=True)
    return {HOST + "/Contents/" + path for path in
            ("Info.plist", "_CodeSignature/CodeResources", "MacOS/BambuScanLauncher", "Resources/Macport-LICENSE.txt")}


def verify_app(app, info):
    require(app.name == names(info)[0], "The application filename must match CFBundleDisplayName")
    contents = app / "Contents"
    resources = contents / "Resources"
    main = contents / "MacOS/S1ScanHelper"
    expected = {"Contents/Info.plist", "Contents/_CodeSignature/CodeResources", "Contents/MacOS/S1ScanHelper"}
    required = {*COMPONENTS, NOTES, "S1.icns", "Macport-LICENSE.txt", "Wine-LICENSE.txt", "Wine-LGPL.txt", "LICENSE.txt"}
    expected.update("Contents/Resources/" + name for name in required)
    actual = plistlib.loads((contents / "Info.plist").read_bytes())
    expected.update(host_files(app, actual))
    require(files(app) == expected, "Unexpected or missing application files")
    for key in info:
        if key not in COMPONENTS.values():
            require(info[key] == actual.get(key), "Packaged Info.plist mismatch: " + key)
    require(actual["CFBundleExecutable"] == main.name and os.access(main, os.X_OK), "Missing executable")
    require(actual["CFBundleIconFile"] == "S1.icns" and (resources / "S1.icns").stat().st_size, "Missing icon")
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", app], check=True)
    for binary in [main] + [resources / f for f in COMPONENTS]:
        expected_arch = "arm64" if binary == main else "x86_64"
        arch = subprocess.check_output(["/usr/bin/lipo", "-archs", binary], text=True).strip()
        require(arch == expected_arch, "Unexpected architecture: " + binary.name)
        if binary != main:
            require(digest(binary) == actual[COMPONENTS[binary.name]], "Digest mismatch: " + binary.name)
            subprocess.run(["/usr/bin/codesign", "--verify", "--strict", binary], check=True)
    forbidden = [b"S1_TRIAL_EVENT", b"S1_TRIAL_OBSERVE", b"S1_USB_TRACE",
                 os.fsencode(ROOT) + b"/", os.fsencode(Path.home()) + b"/"]
    for rel in expected:
        blob = (app / rel).read_bytes()
        require(not any(marker in blob for marker in forbidden), "Local path or test hook: " + rel)


def verify_layout(root, info, mounted=False):
    app = root / names(info)[0]
    allowed = {app.name, "Wine-Source", NOTES, "Applications"}
    if mounted:
        allowed.update({".fseventsd", ".Trashes", ".TemporaryItems", ".Spotlight-V100"})
    require(all(path.name in allowed for path in root.iterdir()), "Unexpected disk image contents")
    dest = root / "Applications"
    require(dest.is_symlink() and os.readlink(dest) == "/Applications", "Missing Applications shortcut")
    verify_app(app, info)
    guide = root / NOTES
    require(not guide.is_symlink() and guide.is_file()
            and guide.read_bytes() == (app / "Contents/Resources" / NOTES).read_bytes() == (ROOT / NOTES).read_bytes(),
            "Installation guide missing or inconsistent")
    source = root / "Wine-Source"
    inputs = {"LICENSE", "COPYING.LIB", "physical-budget.patch", "build.sh", "test.c", "README.md"}
    require(files(source) == inputs | {"SHA256SUMS", WINE_ARCHIVE}, "Wine source files missing or unexpected")
    for name in inputs:
        require(digest(source / name) == digest(ROOT / "bridge/memory" / name), "Wine source differs: " + name)
    require(digest(source / WINE_ARCHIVE) == WINE_SHA, "Wrong Wine 11.0 source archive")
    manifest = {digest(source / f) + "  " + f for f in inputs | {WINE_ARCHIVE}}
    require(set((source / "SHA256SUMS").read_text().splitlines()) == manifest, "Wine source manifest mismatch")
    return app


def verify_image(image, info):
    require(image.name == names(info)[1] and image.is_file() and not image.is_symlink(), "Unexpected DMG name or type")
    subprocess.run(["/usr/bin/hdiutil", "verify", "-quiet", image], check=True)
    # The mount point is separate from the disposable drag-copy directory. Never
    # recursively clean a mount point if detach fails.
    mount = Path(tempfile.mkdtemp(prefix="mount.", dir=ROOT / "build"))
    attached = False
    try:
        subprocess.run(["/usr/bin/hdiutil", "attach", "-readonly", "-nobrowse", "-noautoopen",
                        "-quiet", "-mountpoint", mount, image], check=True)
        attached = True
        app = verify_layout(mount, info, mounted=True)
        with tempfile.TemporaryDirectory(prefix="copy.", dir=ROOT / "build") as work:
            copy = Path(work) / app.name
            subprocess.run(["/usr/bin/ditto", app, copy], check=True)
            verify_app(copy, info)
    finally:
        if attached:
            subprocess.run(["/usr/bin/hdiutil", "detach", "-quiet", mount], check=True)
        if mount.exists():
            mount.rmdir()
    print("Verified read-only disk image, copied app, signatures, component hashes and Wine sources.")


def package(info):
    app_name, image_name = names(info)
    dist = ROOT / "dist"
    dist.mkdir(exist_ok=True)
    require(not dist.is_symlink(), "Refusing a redirected output directory")
    target = dist / image_name
    checksum = dist / (image_name + ".sha256")
    for path in (target, checksum):
        require(not os.path.lexists(path), f"Output already exists: {path.name}")
    # Use only the path returned by this invocation, not a previous build/app-path.
    with subprocess.Popen(["./build.sh"], cwd=ROOT, stdout=subprocess.PIPE, text=True) as proc:
        last = ""
        for line in proc.stdout:
            print(line, end="", flush=True)
            last = line.rstrip("\n")
        require(proc.wait() == 0, "Application build failed")
    app = Path(last)
    stage = app.parent
    require(app.name == app_name and stage.parent == ROOT / "build" and stage.name.startswith("package.")
            and not stage.is_symlink(), "Unexpected build output")
    shutil.copyfile(ROOT / NOTES, stage / NOTES)
    (stage / "Applications").symlink_to("/Applications")
    verify_layout(stage, info)
    with tempfile.TemporaryDirectory(prefix=".release.", dir=dist) as scratch:
        image = Path(scratch) / target.name
        subprocess.run(["/usr/bin/hdiutil", "create", "-fs", "HFS+", "-volname", info["CFBundleDisplayName"],
                        "-srcfolder", stage, "-format", "UDZO", image], check=True)
        verify_image(image, info)
        sidecar = Path(scratch) / checksum.name
        sidecar.write_text(f"{digest(image)}  {image.name}\n")
        subprocess.run(["/usr/bin/shasum", "-a", "256", "-c", sidecar.name], cwd=scratch, check=True)
        # Exclusive creation also protects an existing checksum or dangling link.
        os.link(sidecar, checksum)
        try:
            os.link(image, target)
        except OSError:
            if checksum.is_file() and os.path.samefile(checksum, sidecar):
                checksum.unlink()
            raise
    print(target)
    print(checksum)


def main():
    info = plistlib.loads(INFO.read_bytes())
    if sys.argv[1:] == ["app-name"]:
        print(names(info)[0])
    elif sys.argv[1:] == ["package"]:
        package(info)
    elif len(sys.argv) == 3 and sys.argv[1] == "verify":
        (ROOT / "build").mkdir(exist_ok=True)
        verify_image(Path(sys.argv[2]).absolute(), info)
    else:
        raise ValueError("Usage: release.py app-name | package | verify IMAGE")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as exc:
        sys.exit("Release check failed: " + str(exc))
