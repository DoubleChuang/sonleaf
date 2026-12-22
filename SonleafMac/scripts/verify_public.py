#!/usr/bin/env python3
"""Fail closed for unexpected files, private build markers, personal data, or extra privileges."""
from pathlib import Path
import argparse
import os
import plistlib
import re
import subprocess
import sys

PAYLOAD = {
    "Info.plist", "PkgInfo", "MacOS/MeetingRecorderMac", "_CodeSignature/CodeResources",
    "Resources/PrivacyInfo.xcprivacy", "Resources/AppIcon.icns",
    "Resources/zh_TW.lproj/InfoPlist.strings", "Resources/zh-Hant.lproj/InfoPlist.strings",
    "Resources/en.lproj/InfoPlist.strings", "Resources/zh-Hans.lproj/InfoPlist.strings",
}
RIGHTS = {"com.apple.security." + name for name in (
    "app-sandbox", "network.client", "device.audio-input",
    "files.user-selected.read-write", "files.bookmarks.app-scope")}
FORBIDDEN_CI = re.compile(
    rb"(?i)(PERSONAL_EDITION|MMPPersonalEdition|MacCompanion|iphone-companion|"
    rb"/bin/launchctl|/usr/bin/tccutil|meeting-minutes-pipeline|"
    rb"BEGIN (?:RSA |EC )?PRIVATE KEY|@gmail\.com)"
)
FORBIDDEN_CS = re.compile(
    rb"(AIza[0-9A-Za-z_-]{32,}|sk-[a-zA-Z0-9_-]{24,}|gsk_[a-zA-Z0-9_-]{24,}|"
    rb"gh[pousr]_[0-9a-zA-Z]{28,}|hooks\.slack\.com/services/[A-Za-z0-9]{6,}/)"
)


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def verify(app, preview=False):
    root = app / "Contents"
    require(not app.is_symlink() and {e.name for e in app.iterdir()} == {"Contents"}, "unexpected app root")
    paths = list(app.rglob("*"))
    require(not any(e.is_symlink() for e in paths), "symbolic link in app")
    permitted = {root / name for name in PAYLOAD}
    directories = {p for e in permitted for p in e.parents if p.is_relative_to(root)}
    require(set(paths) == permitted | directories, "unexpected or missing bundle entry")
    require(all(e.is_file() and e.stat().st_nlink == 1 for e in permitted), "non-regular payload")
    info = plistlib.loads((root / "Info.plist").read_bytes())
    require(
        info.get("CFBundleIdentifier") == "dev.olk.sonleaf.mac"
        and info.get("CFBundleExecutable") == "MeetingRecorderMac"
        and info.get("SonleafPublicBuild") is True
        and all(
            k not in info
            for k in (
                "MMPPersonalEdition",
                "CFBundleURLTypes",
                "SMPrivilegedExecutables",
                "SMAuthorizedClients",
                "LSEnvironment",
                "NSPrincipalClass",
            )
        ),
        "public identity or execution policy mismatch",
    )
    for path in permitted:
        blob = path.read_bytes()
        require(
            FORBIDDEN_CI.search(blob) is None and FORBIDDEN_CS.search(blob) is None,
            "forbidden private or credential pattern present",
        )
    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(app)], check=True)
    entitlements = plistlib.loads(
        subprocess.check_output(
            ["codesign", "-d", "--entitlements", "-", "--xml", str(app)], stderr=subprocess.DEVNULL
        )
    )
    require(
        set(entitlements) == RIGHTS and all(x is True for x in entitlements.values()),
        "application rights differ from the public allowlist",
    )
    signature = subprocess.check_output(["codesign", "-dv", "--verbose=4", str(app)], stderr=subprocess.STDOUT)
    require(
        re.search(rb"(?m)^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*\bruntime\b", signature),
        "hardened runtime missing",
    )
    if not preview:
        require(
            b"Authority=Developer ID Application:" in signature and b"Signature=adhoc" not in signature,
            "distribution requires Developer ID signing",
        )
        team = os.environ.get("SONLEAF_RELEASE_TEAM", "")
        require(
            re.fullmatch(r"[A-Z0-9]{10}", team) is not None
            and ("TeamIdentifier=" + team).encode() in signature.splitlines(),
            "distribution team mismatch",
        )
        subprocess.run(["xcrun", "stapler", "validate", str(app)], check=True)
        subprocess.run(["spctl", "--assess", "--type", "execute", str(app)], check=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("app", type=Path)
    parser.add_argument("--preview", action="store_true")
    args = parser.parse_args()
    try:
        verify(args.app, args.preview)
    except (OSError, ValueError, subprocess.CalledProcessError, plistlib.InvalidFileException) as exc:
        sys.exit("Public verification blocked: " + (str(exc) if type(exc) is ValueError else type(exc).__name__))
    print("Preview payload verified" if args.preview else "Signed, notarized public app verified")
