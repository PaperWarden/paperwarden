"""Tests for scripts/fetch_tesseract.py, offline: no test touches the network.

The fetch reuses fetch_qpdf.py's HTTPS-only opener and safe extraction
(tested in test_fetch_qpdf.py); these tests check its own pins, its URL
allowlist, its digest checks, and that only the files the build uses are
extracted.
"""

from __future__ import annotations

import hashlib
import io
import pathlib
import sys
import tarfile
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))

import fetch_qpdf  # noqa: E402
import fetch_tesseract  # noqa: E402


def archive(entries: dict[str, bytes]) -> bytes:
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w:gz") as tar:
        for name, data in entries.items():
            info = tarfile.TarInfo(name)
            info.size = len(data)
            tar.addfile(info, io.BytesIO(data))
    return buffer.getvalue()


class Pins(unittest.TestCase):
    def test_every_download_is_pinned_to_an_allowed_https_url(self) -> None:
        self.assertEqual(
            [source.name for source in fetch_tesseract.SOURCES], ["zlib", "leptonica", "tesseract"]
        )
        self.assertEqual([model.name for model in fetch_tesseract.MODELS], ["eng.traineddata"])
        for entry in (*fetch_tesseract.SOURCES, *fetch_tesseract.MODELS):
            with self.subTest(entry.name):
                self.assertTrue(entry.url.startswith("https://"))
                self.assertTrue(entry.url.startswith(fetch_tesseract.ALLOWED_PREFIXES))
                self.assertRegex(entry.sha256, r"^[0-9a-f]{64}$")

    def test_zlib_is_the_same_pin_as_qpdf(self) -> None:
        qpdf_zlib = next(source for source in fetch_qpdf.SOURCES if source.name == "zlib")
        self.assertEqual(fetch_tesseract.ZLIB, qpdf_zlib)

    def test_a_url_outside_the_pins_is_refused(self) -> None:
        for url in (
            "https://example.com/tesseract.tar.gz",
            "http://github.com/tesseract-ocr/tesseract/archive/refs/tags/5.5.5.tar.gz",
            "https://raw.githubusercontent.com/tesseract-ocr/tessdata_best/4.1.0/eng.traineddata",
        ):
            with self.subTest(url), self.assertRaises(SystemExit):
                fetch_tesseract.download(url)


class Verification(unittest.TestCase):
    def test_a_download_with_another_digest_is_refused(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            archives = pathlib.Path(tmp)
            model = fetch_tesseract.MODELS[0]
            (archives / "eng.traineddata").write_bytes(b"not the model")
            with self.assertRaises(SystemExit):
                fetch_tesseract.fetch_model(model, archives / "out", archives)
            self.assertFalse((archives / "out").exists())

    def test_only_the_files_the_build_uses_are_extracted(self) -> None:
        data = archive(
            {
                "tesseract-5.5.5/src/api/baseapi.cpp": b"api",
                "tesseract-5.5.5/src/training/unicharset_extractor.cpp": b"training",
                "tesseract-5.5.5/include/tesseract/capi.h": b"capi",
                "tesseract-5.5.5/cmake/SourceLists.cmake": b"lists",
                "tesseract-5.5.5/cmake/Configure.cmake": b"configure",
                "tesseract-5.5.5/LICENSE": b"license",
                "tesseract-5.5.5/unittest/baseapi_test.cc": b"test",
            }
        )
        source = fetch_qpdf.Source(
            name="tesseract",
            version="5.5.5",
            url="https://github.com/tesseract-ocr/tesseract/archive/refs/tags/5.5.5.tar.gz",
            sha256=hashlib.sha256(data).hexdigest(),
            root="tesseract-5.5.5",
            keep=next(s.keep for s in fetch_tesseract.SOURCES if s.name == "tesseract"),
        )
        with tempfile.TemporaryDirectory() as tmp:
            archives = pathlib.Path(tmp)
            (archives / "5.5.5.tar.gz").write_bytes(data)
            dest = archives / "out"
            fetch_tesseract.fetch_source(source, dest, archives)
            kept = sorted(
                str(path.relative_to(dest / "src" / "tesseract")).replace("\\", "/")
                for path in (dest / "src" / "tesseract").rglob("*")
                if path.is_file()
            )
        self.assertEqual(
            kept,
            [
                "LICENSE",
                "PAPERWARDEN_SOURCE",
                "cmake/SourceLists.cmake",
                "include/tesseract/capi.h",
                "src/api/baseapi.cpp",
            ],
        )


if __name__ == "__main__":
    unittest.main()
