"""Offline packaging checks. All keys and registrations here are disposable."""
import base64
import hashlib
import json
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import unittest
import zipfile

SCRIPT = Path(__file__).with_name("sign-windows-update.py")
module = runpy.run_path(str(SCRIPT))
REG = module["REGISTRATION"]


class UpdateTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.temp.cleanup)
        cls.key = Path(cls.temp.name) / "test.pem"
        subprocess.run(["openssl", "genrsa", "-out", cls.key, "3072"],
                       capture_output=True, check=True)

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name) / "payload"
        self.output = Path(tmp.name) / "public"
        self.files = {p: b"example" for p in module["REQUIRED"]}
        self.files[REG] = json.dumps(dict(TELEGRAM_API_ID=12345, TELEGRAM_API_HASH="a1" * 16)).encode()
        self.files["BUILD_RECEIPT.json"] = b'{"accountFeatures":{"telegram":false}}'
        self.populate()

    def populate(self):
        rows = ["@{", "SchemaVersion = 1", "ProductId = 'media.workspace.desktop'",
                "Version = '1.5.6.123'", "MinimumDatabaseSchema = 1", "MaximumDatabaseSchema = 3",
                "MediaDelivery = 'upstream-download-v1'", "MaintenanceLibraries = @(", ")", "Files = @("]
        for name, data in self.files.items():
            p = self.root / name
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_bytes(data)
            digest = hashlib.sha256(data).hexdigest()
            rows.append(f"@{{ Path = '{name}'; Size = {len(data)}; Sha256 = '{digest}' }}")
        (self.root / "RELEASE.psd1").write_bytes(("\r\n".join(rows + [")", "}", ""])).encode("utf-8-sig"))

    def test_cli_signature_and_registration(self):
        subprocess.run([sys.executable, SCRIPT, self.root, self.key, self.output], check=True)
        meta = json.loads((self.output / "studio-windows.json").read_text())
        self.assertEqual(meta["version"], "1.5.6.123")
        archive = self.output / "studio-windows-1.5.6.123.zip"
        self.assertEqual(meta["size"], archive.stat().st_size)
        self.assertEqual(meta["sha256"], hashlib.sha256(archive.read_bytes()).hexdigest())
        with zipfile.ZipFile(archive) as z:
            self.assertEqual(set(z.namelist()), (set(self.files) - {REG}) | {"RELEASE.psd1"})
            self.assertEqual(z.read("RELEASE.psd1"), (self.root / "RELEASE.psd1").read_bytes())
            self.assertNotIn(b"a1" * 16, b"".join(z.read(p) for p in z.namelist()))
        public, sig = self.root.parent / "test.pub", self.root.parent / "test.sig"
        subprocess.run(["openssl", "rsa", "-in", self.key, "-pubout", "-out", public],
                       capture_output=True, check=True)
        sig.write_bytes(base64.b64decode(meta["signature"], validate=True))
        message = f"studio.windows.x64.v1|1.5.6.123|{meta['size']}|{meta['sha256']}".encode()
        for data, ok in [(message, True), (message + b"\n", False)]:
            result = subprocess.run(["openssl", "dgst", "-sha256", "-verify", public,
                                     "-signature", sig], input=data, capture_output=True)
            self.assertEqual(result.returncode == 0, ok)

    def reject(self):
        with self.assertRaises(ValueError):
            module["sign"](self.root, self.key, self.output)
        self.assertFalse(self.output.exists())

    def test_corrupted_files(self):
        for name in ("studio_app.exe", REG):
            with self.subTest(name=name):
                self.populate()
                (self.root / name).write_bytes(b"tampered")
                self.reject()

    def test_undeclared_file(self):
        (self.root / "data/telegram.session").write_bytes(b"private")
        self.reject()

    def test_declared_private_files(self):
        for name in ("game.mp4", "tools/tdlib/studio-Registration.json", "setup.exe",
                     "data/telegram.session", "private.key", "data/flutter_assets/assets/guide/private.webp"):
            with self.subTest(name=name):
                self.files[name] = b"private"
                self.populate()
                self.reject()
                (self.root / name).unlink()
                del self.files[name]

    def test_embedded_secrets(self):
        for data in (b"a1" * 16, b'{"bot_token":"private"}', b"-----BEGIN PRIVATE KEY-----"):
            with self.subTest():
                self.files["data/app.so"] = data
                self.populate()
                self.reject()

    def test_build_configuration(self):
        self.files["BUILD_RECEIPT.json"] = b'{"accountFeatures":{"telegram":true}}'
        self.populate()
        self.reject()

    def test_manifest_injection(self):
        p = self.root / "RELEASE.psd1"
        p.write_bytes(p.read_bytes() + b"extra")
        self.reject()


if __name__ == "__main__":
    unittest.main()
