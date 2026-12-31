"""Package the LiveContainer changes on top of the original v1.0.1 IPA."""
from copy import copy
import hashlib
import plistlib
import sys
from pathlib import Path
from zipfile import ZipFile

APP = "Payload/LiveContainer.app/"
BASE_SHA256 = "427ccd50a12c3d7207db3de4f4a1b3f2557cdc1d70e2cdb5cd1ab04d60c1d665"
BINARIES = {
    "Frameworks/LiveContainerSwiftUI.framework/LiveContainerSwiftUI",
    "Frameworks/TweakLoader.dylib",
    "PlugIns/LaunchAppExtension.appex/LaunchAppExtension",
    "PlugIns/LiveProcess.appex/LiveProcess",
}

base, archive, output = map(Path, sys.argv[1:])
if hashlib.sha256(base.read_bytes()).hexdigest() != BASE_SHA256:
    raise SystemExit("Original IPA failed its published SHA-256 check")
with ZipFile(base) as original:
    files = set(original.namelist())
    updates = {APP + name: (archive / name).read_bytes() for name in BINARIES}

    for extension in ("LaunchAppExtension", "LiveProcess"):
        name = f"PlugIns/{extension}.appex/Info.plist"
        old = plistlib.loads(original.read(APP + name))
        new = plistlib.loads((archive / name).read_bytes())
        for key in ("CFBundleIdentifier", "CFBundleExecutable", "NSExtension"):
            if old[key] != new[key]:
                raise ValueError(f"{extension} changed {key}")
        if extension == "LiveProcess":
            old["NSMicrophoneUsageDescription"] = new["NSMicrophoneUsageDescription"]
            updates[APP + name] = plistlib.dumps(old, fmt=plistlib.FMT_BINARY)

    for locale in ("en", "es"):
        name = f"{locale}.lproj/Localizable.strings"
        localizations = plistlib.loads(original.read(APP + name))
        compiled = plistlib.loads((archive / name).read_bytes())
        for key in ("lc.sessionMenu.title", "lc.sessionMenu.empty"):
            localizations[key] = compiled[key]
        updates[APP + name] = plistlib.dumps(localizations, fmt=plistlib.FMT_BINARY)

    if not updates.keys() <= files:
        raise ValueError("LiveContainer overlay contains unexpected files")
    with ZipFile(output, "w") as package:
        for entry in original.infolist():
            data = updates[entry.filename] if entry.filename in updates else original.read(entry)
            package.writestr(copy(entry), data)

    with ZipFile(output) as package:
        if package.testzip() is not None or set(package.namelist()) != files:
            raise ValueError("Unexpected package contents")
        for name in files - updates.keys():
            if original.read(name) != package.read(name):
                raise ValueError(f"Original component changed: {name}")
        for name, markers in {
            "Frameworks/LiveContainerSwiftUI.framework/LiveContainerSwiftUI": (
                b"GuestSessionManager", b"PasteButton", b"NSFileCoordinator", b"refreshForegroundGuest"
            ),
            "Frameworks/TweakLoader.dylib": (b"LCPendingShortcutAfterNormalGuest",),
            "PlugIns/LiveProcess.appex/LiveProcess": (b"showSessionMenuNotification",),
        }.items():
            binary = package.read(APP + name)
            if not all(marker in binary for marker in markers):
                raise ValueError(f"Missing feature in {name}")
    print("Verified LiveContainer features and every unchanged entry, including SideStore.")
