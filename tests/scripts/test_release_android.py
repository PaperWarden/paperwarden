"""Tests for scripts/release_android.py: what it refuses to release."""

from __future__ import annotations

import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))

import release_android as release  # noqa: E402

BRIDGE = b"..QPDFWriter..tessedit_pageseg_mode.."


class CheckApk(unittest.TestCase):
    def check(self, change=None, compress=zipfile.ZIP_STORED):
        files = {
            f"lib/{abi}/{name}": BRIDGE if "bridge" in name else b"x"
            for abi in release.PLATFORMS
            for name in release.LIBRARIES
        }
        files[release.MODEL] = b"model"
        if change:
            change(files)
        with tempfile.TemporaryDirectory() as folder:
            apk = Path(folder) / "app.apk"
            with zipfile.ZipFile(apk, "w") as archive:
                for name, data in files.items():
                    archive.writestr(name, data, compress)
            release.check_apk(apk)

    def refused(self, reason, change=None, **options):
        with self.assertRaisesRegex(release.ReleaseError, reason):
            self.check(change, **options)

    def test_a_whole_apk_is_accepted(self):
        self.check()

    def test_a_missing_library_is_refused(self):
        self.refused("lacks", lambda f: f.pop("lib/arm64-v8a/libpaperwarden_pdfium.so"))

    def test_an_abi_without_the_app_is_refused(self):
        self.refused(
            "x86_64", lambda f: f.update({"lib/x86_64/libpaperwarden_pdfium.so": b"x"})
        )

    def test_a_bridge_without_an_engine_is_refused(self):
        name = "lib/armeabi-v7a/libpaperwarden_bridge.so"
        self.refused("without qpdf", lambda f: f.update({name: b"tessedit_pageseg_mode"}))
        self.refused("without Tesseract", lambda f: f.update({name: b"QPDFWriter"}))

    def test_a_missing_or_compressed_model_is_refused(self):
        self.refused("no OCR model", lambda f: f.pop(release.MODEL))
        self.refused("compressed", compress=zipfile.ZIP_DEFLATED)


class CheckCertificate(unittest.TestCase):
    def report(self, name, digest="ab" * 32):
        return (
            f"Signer #1 certificate DN: {name}\n"
            f"Signer #1 certificate SHA-256 digest: {digest}\n"
        )

    def test_a_release_key_is_accepted(self):
        self.assertEqual(
            release.check_certificate(self.report("CN=PaperWarden")), "ab" * 32
        )

    def test_the_debug_key_no_signer_and_two_signers_are_refused(self):
        two = self.report("CN=A") + self.report("CN=B", "cd" * 32)
        for report in (self.report("C=US, O=Android, CN=Android Debug"), "", two):
            with self.assertRaises(release.ReleaseError):
                release.check_certificate(report)


class Version(unittest.TestCase):
    def test_reads_the_name_without_the_build_number(self):
        self.assertEqual(release.version("name: x\nversion: 1.2.3+4\n"), "1.2.3")

    def test_a_version_without_a_build_number_is_refused(self):
        with self.assertRaises(release.ReleaseError):
            release.version("version: 1.2.3\n")


class Sign(unittest.TestCase):
    def test_a_keystore_inside_the_repository_is_refused(self):
        with self.assertRaisesRegex(release.ReleaseError, "outside"):
            release.sign(release.ROOT / "release.jks")


if __name__ == "__main__":
    unittest.main()
