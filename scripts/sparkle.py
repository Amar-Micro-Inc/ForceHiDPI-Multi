"""Prepare the pinned Sparkle distribution and embed it in an app bundle."""
import base64
import hashlib
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile
from urllib.parse import urlsplit

VERSION = "2.11.0"
SHA256 = "34940e60a4f8a0b1c3bcbb8a6ecc15a0708b55d0b667e9a3bfc732df354bb89e"
URL = f"https://github.com/sparkle-project/Sparkle/releases/download/{VERSION}/Sparkle-{VERSION}.tar.xz"

# Cloud sync can strip framework symlinks and tool execute bits.
SDK = Path.home() / "Library/Caches/ForceHiDPI/SDKs" / f"Sparkle-{VERSION}"


def settings(feed, key):
    url = urlsplit(feed)
    if (url.scheme != "https" or not url.hostname or url.netloc != url.hostname
            or not re.fullmatch(r"(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+[a-z]+", url.hostname)
            or not re.fullmatch(r"/(?:[A-Za-z0-9_-]+/)*appcast\.xml", url.path) or url.query or url.fragment
            or any(c.isspace() for c in feed)):
        raise ValueError("Set UPDATE_FEED to a permanent HTTPS URL ending in /appcast.xml")
    if not re.fullmatch(r"[A-Za-z0-9+/]{43}=", key) or base64.b64encode(base64.b64decode(key)).decode() != key:
        raise ValueError("Set UPDATE_PUBLIC_KEY to Sparkle’s base64 Ed25519 public key")
    return dict(SUFeedURL=feed, SUPublicEDKey=key, SUAllowsAutomaticUpdates=False,
                SUVerifyUpdateBeforeExtraction=True, SURequireSignedFeed=True,
                SURequireFeedBundleIdentifier=True)


def fetch():
    if SDK.is_dir():
        return
    SDK.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=SDK.parent) as stage:
        archive = Path(stage) / "release.tar.xz"
        subprocess.run(["/usr/bin/curl", "--proto", "=https", "-fsSL", URL, "-o", archive], check=True)
        if hashlib.sha256(archive.read_bytes()).hexdigest() != SHA256:
            raise SystemExit("Unexpected Sparkle archive checksum")
        unpacked = Path(stage) / "sdk"
        unpacked.mkdir()
        subprocess.run(["/usr/bin/tar", "-xf", archive, "-C", unpacked], check=True)
        unpacked.rename(SDK)


def embed(app, identity, config):
    contents = app / "Contents"
    info = contents / "Info.plist"
    info.write_bytes(plistlib.dumps({**plistlib.loads(info.read_bytes()), **config}))
    framework = contents / "Frameworks/Sparkle.framework"
    subprocess.run(["/usr/bin/ditto", SDK / framework.name, framework], check=True)
    subprocess.run(["/usr/bin/ditto", SDK / "LICENSE", contents / "Resources/Sparkle-LICENSE"], check=True)
    version = framework / "Versions/B"
    # Sign nested code inside out before the outer app enables library validation.
    for item in ("XPCServices/Downloader.xpc", "XPCServices/Installer.xpc",
                 "Autoupdate", "Updater.app", "."):
        flags = [] if identity == "-" else ["--options", "runtime", "--timestamp"]
        subprocess.run(["/usr/bin/codesign", "--force", *flags, "--sign", identity,
                        version / item], check=True)


if __name__ == "__main__":
    if sys.argv[1] == "path":
        print(SDK)
    elif sys.argv[1] == "fetch":
        fetch()
    else:
        try:
            config = settings(os.getenv("UPDATE_FEED", ""), os.getenv("UPDATE_PUBLIC_KEY", ""))
        except ValueError as error:
            raise SystemExit(str(error))
        if sys.argv[1] == "prepare":
            fetch()
        elif sys.argv[1] == "embed":
            embed(Path(sys.argv[2]), sys.argv[3], config)
