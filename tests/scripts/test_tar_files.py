"""Tests for scripts/tar_files.py, which extracts what the fetches keep."""

from __future__ import annotations

import io
import os
import pathlib
import shutil
import sys
import tarfile
import tempfile
import unittest
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))

import tar_files  # noqa: E402


def archive(info: tarfile.TarInfo, data: bytes = b"") -> tarfile.TarFile:
    buffer = io.BytesIO()
    info.size = len(data)
    with tarfile.open(fileobj=buffer, mode="w:gz") as tar:
        tar.addfile(info, io.BytesIO(data))
    buffer.seek(0)
    return tarfile.open(fileobj=buffer, mode="r:gz")


class ExtractFile(unittest.TestCase):
    def setUp(self) -> None:
        self.dir = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.dir, True)
        self.target = self.dir / "out"

    def extract(self, info: tarfile.TarInfo, name: str, data: bytes = b"") -> None:
        with archive(info, data) as tar:
            tar_files.extract_file(tar, tar.getmembers()[0], self.target, name)

    def test_it_works_without_what_apples_python_lacks(self) -> None:
        # Python 3.9.6 has no `filter` argument and no TarInfo.replace().
        gone = mock.Mock(side_effect=AssertionError("not in Python 3.9.6"))
        with (
            mock.patch.object(tarfile.TarFile, "extractall", gone),
            mock.patch.object(tarfile.TarFile, "extract", gone),
            mock.patch.object(tarfile.TarInfo, "replace", gone, create=True),
        ):
            self.extract(tarfile.TarInfo("qpdf-1/lib/a.cc"), "lib/a.cc", b"code")
        self.assertEqual((self.target / "lib" / "a.cc").read_bytes(), b"code")

    def test_nothing_is_written_outside_the_target(self) -> None:
        for name in ("../escape", "lib/../../escape", str(self.dir / "escape"), "", "."):
            with self.subTest(name=name), self.assertRaises(SystemExit):
                self.extract(tarfile.TarInfo("x"), name, b"x")
        self.assertFalse((self.dir / "escape").exists())

    def test_links_and_directories_are_refused(self) -> None:
        for kind in (tarfile.SYMTYPE, tarfile.LNKTYPE, tarfile.DIRTYPE):
            info = tarfile.TarInfo("x")
            info.type = kind
            info.linkname = "/etc/passwd"
            with self.subTest(kind=kind), self.assertRaises(SystemExit):
                self.extract(info, "x")
        self.assertFalse((self.target / "x").exists())

    @unittest.skipIf(os.name == "nt", "Windows has no mode bits")
    def test_modes_keep_execute_but_not_write_for_others_or_setuid(self) -> None:
        for mode, kept in ((0o755, 0o755), (0o4777, 0o755), (0o644, 0o644), (0o000, 0o600)):
            info = tarfile.TarInfo("x")
            info.mode = mode
            with self.subTest(mode=oct(mode)):
                self.extract(info, "x", b"x")
                self.assertEqual((self.target / "x").stat().st_mode & 0o7777, kept)


if __name__ == "__main__":
    unittest.main()
