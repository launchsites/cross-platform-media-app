"""Sign a prepared private Windows payload for public distribution.

The manifest still pins the app registration. The updater must restore it
from the previous installation before validating the complete release tree.
Run only against a reviewed, unconfigured build from a trusted build host.
"""
import argparse
import base64
import hashlib
import json
import re
import stat
import subprocess
import tempfile
import zipfile
from pathlib import Path

REGISTRATION = "tools/tdlib/studio-registration.json"
MANIFEST = "RELEASE.psd1"
REQUIRED = {
    REGISTRATION, "studio_app.exe", "media_workspace_launcher.exe",
    "tools/tdlib/tdjson.dll", "BUILD_RECEIPT.json", "data/app.so",
    "flutter_windows.dll", "tools/recording_engine_probe.exe",
    "tools/engine-maintenance/bin/engine_maintenance.exe", "tools/windows-engine-policy.ps1",
    "tools/windows-segment-watchdog.lua", "LICENSE", "THIRD_PARTY_NOTICES.md",
    "tools/windows-media-tools.ps1", "tools/windows-media-tools.json",
    "msvcp140.dll", "msvcp140_1.dll", "msvcp140_2.dll", "vcruntime140.dll",
    "vcruntime140_1.dll",
}
# Narrow public layout. Review new assets and binaries before adding them.
ALLOWED = re.compile(r"""(?x)
    IMPLEMENTATION_STATUS\.md|LLVM-LICENSE\.TXT|SECURITY\.md|USER_GUIDE\.md|VOICE-NOTICES\.txt
    |(?:cnativeapi|dartjni|file_selector_windows_plugin|flutter_timezone_plugin|libunwind
       |sqlite3|studio_voice|url_launcher_windows_plugin|video_player_win_plugin)\.dll
    |tools/(?:engine-maintenance/bin/)?(?:msvcp140(?:_[12])?|vcruntime140(?:_1)?)\.dll
    |tools/windows-(?:engine|firewall)\.ps1
    |tools/tdlib/(?:Build[ ]Receipt\.json|TDLib-LICENSE\.txt|dependency-notices/(?:openssl|zlib)\.txt
       |include/td/telegram/(?:td_json_client|td_log|tdjson_export)\.h)
    |THIRD_PARTY_LICENSES/(?:RESOLVED_PACKAGES\.json|[A-Za-z0-9_]+/(?:LICENSE|license|GPL-3\.0\.txt)
       |native/(?:HaishinKit|Logboard)-[0-9.]+\.txt)
    |data/icudtl\.dat|data/flutter_assets/(?:AssetManifest\.bin|(?:Font|NativeAssets)Manifest\.json
       |NOTICES\.Z|assets/brand/mark\.png|fonts/MaterialIcons-Regular\.otf
       |(?:packages/material_ui/)?shaders/(?:ink_sparkle|stretch_effect)\.frag)
""")
HEADER = re.compile(
    r"@\{\nSchemaVersion = 1\nProductId = 'media\.workspace\.desktop'\n"
    r"Version = '((?:0|[1-9]\d{0,3})(?:\.(?:0|[1-9]\d{0,3})){3})'\n"
    r"MinimumDatabaseSchema = ([1-9]\d*)\nMaximumDatabaseSchema = ([1-9]\d*)\n"
    r"MediaDelivery = 'upstream-download-v1'\nMaintenanceLibraries = @\(\n\)\nFiles = @\(\n",
    re.ASCII,
)
ENTRY = re.compile(r"@\{ Path = '([a-zA-Z0-9_. /-]+)'; Size = ([0-9]+); Sha256 = '([0-9a-fA-F]{64})' \}")
SECRET = re.compile(
    rb'-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY-----|'
    rb'(?i:"(?:TELEGRAM_API_HASH|DISCORD_BOT_TOKEN|bot_token|access_token|refresh_token|api_hash)"\s*:\s*"[^"]+)'
)


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def ordinary(path):
    info = path.lstat()
    require(not stat.S_ISLNK(info.st_mode) and not getattr(info, "st_file_attributes", 0) & 1024,
            "Links and reparse points are forbidden")
    return info


def parse_manifest(raw):
    require(len(raw) < 8_000_000, "Oversized manifest")
    text = raw.decode("utf-8-sig").replace("\r\n", "\n").removesuffix("\n")
    header = HEADER.match(text)
    require(header and text.endswith("\n)\n}"), "Unexpected release manifest format")
    version, low, high = header.groups()
    require(int(low) <= int(high), "Invalid database schema range")
    files = {}
    seen = set()
    for line in text[header.end():-4].split("\n"):
        entry = ENTRY.fullmatch(line)
        require(entry, "Invalid release entry")
        name, length, sha = entry.groups()
        require(name.lower() not in seen and len(name) <= 450, "Invalid or duplicate path")
        seen.add(name.lower())
        require(all(p and not p.endswith((".", " ")) and not
                    re.fullmatch(r"(?i:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\..*)?", p)
                    for p in name.split("/")), "Unsafe release path")
        files[name] = (int(length), sha.lower())
    require(REQUIRED <= files.keys() and len(files) <= 20000, "Incomplete release")
    return version, files


def build_zip(root, dest):
    require(stat.S_ISDIR(ordinary(root).st_mode), "Missing payload")
    actual = set()
    for path in root.rglob("*"):
        info = ordinary(path)
        if stat.S_ISDIR(info.st_mode):
            continue
        require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1, "Unsafe file")
        actual.add(path.relative_to(root).as_posix())
    raw = (root / MANIFEST).read_bytes()
    version, files = parse_manifest(raw)
    require(actual == set(files) | {MANIFEST}, "Unexpected or missing files")
    registration = (root / REGISTRATION).read_bytes()
    require(0 < len(registration) <= 1024, "Invalid app registration")
    config = json.loads(registration)
    require(set(config) == {"TELEGRAM_API_ID", "TELEGRAM_API_HASH"}
            and re.fullmatch(r"[1-9][0-9]{0,9}", str(config["TELEGRAM_API_ID"]))
            and re.fullmatch(r"[0-9a-fA-F]{32}", config["TELEGRAM_API_HASH"]),
            "Invalid app registration")
    marker = config["TELEGRAM_API_HASH"].encode("ascii")
    require(marker.lower() not in raw.lower(), "Private data in release manifest")
    archive = dest / f"studio-windows-{version}.zip"
    with zipfile.ZipFile(archive, "x", compression=zipfile.ZIP_DEFLATED) as z:
        z.writestr(MANIFEST, raw)
        for name, expected in sorted(files.items()):
            guide = "data/flutter_assets/assets/guide/"
            asset = name.startswith(guide) and "/" not in name[len(guide):]
            require(name in REQUIRED or ALLOWED.fullmatch(name) or asset, "Unexpected release file")
            data = registration if name == REGISTRATION else (root / name).read_bytes()
            require((len(data), hashlib.sha256(data).hexdigest()) == expected, "File integrity mismatch")
            if name == REGISTRATION:
                continue
            if asset:
                source = Path(__file__).resolve().parents[1] / "apps/studio/assets/guide" / name[len(guide):]
                require(source.is_file() and not source.is_symlink(), "Unreviewed guide asset")
                require((source.suffix == ".webp" and source.read_bytes() == data) or
                        (source.name == "credits.txt" and source.read_bytes().replace(b"\r\n", b"\n") == data.replace(b"\r\n", b"\n")),
                        "Unreviewed guide asset")
            if name == "BUILD_RECEIPT.json":
                flags = json.loads(data)["accountFeatures"]
                require(flags.get("telegram") is False and all(v is False for v in flags.values()),
                        "Use an unconfigured build")
            require(marker.lower() not in data.lower() and not SECRET.search(data),
                    "Possible private data in payload")
            z.writestr(name, data)
    return version, archive


def sign(payload, key, output):
    require(not output.resolve().is_relative_to(payload.resolve()), "Output must be outside payload")
    require(not output.exists() or (stat.S_ISDIR(ordinary(output).st_mode) and not any(output.iterdir())),
            "Use an empty output directory")
    require(stat.S_ISREG(ordinary(key).st_mode), "Invalid key file")
    def openssl(*args, data=b""):
        return subprocess.run(["openssl", *args], input=data, capture_output=True, check=True).stdout
    pub = openssl("rsa", "-in", str(key), "-passin", "pass:", "-pubout")
    details = openssl("rsa", "-pubin", "-text", "-noout", data=pub)
    require(b"3072 bit" in details, "Expected RSA 3072")
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent) as temp:
        version, archive = build_zip(payload, Path(temp))
        with archive.open("rb") as handle:
            sha = hashlib.file_digest(handle, "sha256").hexdigest()
        size = archive.stat().st_size
        body = f"studio.windows.x64.v1|{version}|{size}|{sha}".encode("ascii")
        signature = openssl("dgst", "-sha256", "-sign", str(key), "-passin", "pass:", data=body)
        require(len(signature) == 384, "Unexpected signature length")
        release = dict(version=version, size=size, sha256=sha,
                       signature=base64.b64encode(signature).decode("ascii"))
        metadata = Path(temp) / "studio-windows.json"
        metadata.write_text(json.dumps(release, indent=2) + "\n", encoding="ascii")
        output.mkdir(exist_ok=True)
        archive.rename(output / archive.name)
        metadata.rename(output / metadata.name)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("payload", "key", "output"):
        parser.add_argument(arg, type=Path)
    args = parser.parse_args()
    try:
        sign(args.payload, args.key, args.output)
    except (OSError, KeyError, TypeError, ValueError, subprocess.CalledProcessError):
        parser.exit(1, "Update packaging failed\n")
