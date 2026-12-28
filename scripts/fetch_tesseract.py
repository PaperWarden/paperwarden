"""Fetch the pinned, verified sources and model that the OCR prototype uses (PW-015).

Tesseract and Leptonica are built from upstream source. The English model is
the "fast" integer LSTM model from tessdata_fast. Each file is downloaded over
HTTPS only, checked against the SHA-256 pinned here, and, for archives, only
the files the build uses are extracted (no symlinks, no paths outside the
destination). The download and extraction rules are fetch_qpdf.py's.

Where each digest comes from:
- zlib: fetch_qpdf.py's entry, unchanged.
- Leptonica: the digest GitHub records for the release asset.
- Tesseract: GitHub's tag archive, for which no digest is published; pinned on
  first download (2026-11-30).
- eng.traineddata: pinned on first download (2026-11-30); its git blob ID
  (bbef4675053b5b468cdb477053e28b1c698ba08e) matches the one GitHub records
  for tessdata_fast at tag 4.1.0.

The legacy engine is not built, so the legacy orientation model
(osd.traineddata) is not fetched; orientation comes from the LSTM model.

Updating a source means changing its entry below in one reviewed change.

The result goes to third_party/tesseract/ (ignored by git): src/<name>/ for
the sources, which core/crates/ocr/build.rs compiles when present, and
tessdata/ for the model.

Usage:
    python scripts/fetch_tesseract.py [--dest DIR] [--archives DIR]

--archives reads the downloads from DIR (named as in their URLs) instead of
downloading them; they are verified the same way.
"""

from __future__ import annotations

import argparse
import dataclasses
import hashlib
import io
import pathlib
import sys
import tarfile
import urllib.parse
import urllib.request

import fetch_qpdf
from tar_files import extract_file

ROOT = pathlib.Path(__file__).resolve().parents[1]
MAX_DOWNLOAD_BYTES = 64 * 1024 * 1024

# zlib for Leptonica's Flate encoding (Tesseract's PDF text layer): the same
# pinned release as qpdf's, built again with Z_PREFIX so the two never clash.
ZLIB = next(source for source in fetch_qpdf.SOURCES if source.name == "zlib")

SOURCES = (
    ZLIB,
    fetch_qpdf.Source(
        name="leptonica",
        version="1.87.0",
        url="https://github.com/DanBloomberg/leptonica/releases/download/1.87.0/leptonica-1.87.0.tar.gz",
        sha256="c73363397f96eb1295602bf44d708a994ad42046c791bf03ea0505d829bdb6a7",
        root="leptonica-1.87.0",
        keep=("src/", "leptonica-license.txt"),
    ),
    fetch_qpdf.Source(
        name="tesseract",
        version="5.5.5",
        url="https://github.com/tesseract-ocr/tesseract/archive/refs/tags/5.5.5.tar.gz",
        sha256="b02cf6f37cfc95be5bf7e4b2d39e51997b1ac41f7beb4e2bd16777bb67561c79",
        root="tesseract-5.5.5",
        keep=(
            "src/api/",
            "src/arch/",
            "src/ccmain/",
            "src/ccstruct/",
            "src/ccutil/",
            "src/classify/",
            "src/cutil/",
            "src/dict/",
            "src/lstm/",
            "src/textord/",
            "src/viewer/",
            "src/wordrec/",
            "include/",
            "cmake/SourceLists.cmake",
            "LICENSE",
            "VERSION",
        ),
    ),
)


@dataclasses.dataclass(frozen=True)
class Model:
    name: str
    url: str
    sha256: str


MODELS = (
    Model(
        name="eng.traineddata",
        url="https://raw.githubusercontent.com/tesseract-ocr/tessdata_fast/4.1.0/eng.traineddata",
        sha256="7d4322bd2a7749724879683fc3912cb542f19906c83bcc1a52132556427170b2",
    ),
)

ALLOWED_PREFIXES = (
    "https://github.com/madler/zlib/releases/download/",
    "https://github.com/DanBloomberg/leptonica/releases/download/",
    "https://github.com/tesseract-ocr/tesseract/archive/refs/tags/",
    "https://raw.githubusercontent.com/tesseract-ocr/tessdata_fast/4.1.0/",
)


def download(url: str) -> bytes:
    if not url.startswith(ALLOWED_PREFIXES):
        raise SystemExit(f"refusing a URL outside the pinned sources: {url}")
    request = urllib.request.Request(url, headers={"User-Agent": "paperwarden-fetch"})
    # The URL is one of the pinned entries and the opener only speaks HTTPS,
    # so no caller can choose the scheme or host.
    with fetch_qpdf.https_opener().open(request, timeout=120) as response:  # nosemgrep: python.lang.security.audit.dynamic-urllib-use-detected.dynamic-urllib-use-detected
        data = response.read(MAX_DOWNLOAD_BYTES + 1)
    if len(data) > MAX_DOWNLOAD_BYTES:
        raise SystemExit(f"download exceeds {MAX_DOWNLOAD_BYTES} bytes")
    return data


def read(url: str, sha256: str, archives: pathlib.Path | None) -> bytes:
    if archives is None:
        data = download(url)
    else:
        local = archives / urllib.parse.urlsplit(url).path.rsplit("/", 1)[-1]
        if local.stat().st_size > MAX_DOWNLOAD_BYTES:
            raise SystemExit(f"{local} exceeds {MAX_DOWNLOAD_BYTES} bytes")
        data = local.read_bytes()
    actual = hashlib.sha256(data).hexdigest()
    if actual != sha256:
        raise SystemExit(f"digest mismatch for {url}: {actual}")
    return data


def fetch_source(source: fetch_qpdf.Source, dest: pathlib.Path, archives: pathlib.Path | None) -> int:
    data = read(source.url, source.sha256, archives)
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as archive:
        members = fetch_qpdf.safe_members(archive, source)
        if not members:
            raise SystemExit(f"nothing to extract from {source.url}")
        target = dest / "src" / source.name
        target.mkdir(parents=True, exist_ok=True)
        for member in members:
            relative = "/".join(pathlib.PurePosixPath(member.name).parts[1:])
            extract_file(archive, member, target, relative)
    (target / "PAPERWARDEN_SOURCE").write_text(
        f"{source.name} {source.version}\n{source.url}\nsha256 {source.sha256}\n",
        encoding="utf-8",
    )
    return len(members)


def fetch_model(model: Model, dest: pathlib.Path, archives: pathlib.Path | None) -> None:
    data = read(model.url, model.sha256, archives)
    target = dest / "tessdata"
    target.mkdir(parents=True, exist_ok=True)
    (target / model.name).write_bytes(data)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Fetch the pinned Tesseract, Leptonica and model.")
    parser.add_argument("--dest", type=pathlib.Path, default=ROOT / "third_party" / "tesseract")
    parser.add_argument("--archives", type=pathlib.Path, help="read the downloads from here instead")
    arguments = parser.parse_args(argv)
    for source in SOURCES:
        count = fetch_source(source, arguments.dest, arguments.archives)
        print(f"{source.name} {source.version} verified; {count} files extracted")
    for model in MODELS:
        fetch_model(model, arguments.dest, arguments.archives)
        print(f"{model.name} verified")
    return 0


if __name__ == "__main__":
    sys.exit(main())
