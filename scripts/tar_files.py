"""Extract one regular file from a tar archive, for the fetch_*.py scripts.

The Python in Apple's command-line tools (3.9.6) has neither tarfile's
`filter` argument nor `TarInfo.replace()`. This uses neither, so every Python
runs the same code. Like the "data" filter, it never writes outside the
target directory, never creates a link, and drops the bits that let others
write or change the owner.
"""

from __future__ import annotations

import pathlib
import shutil
import tarfile


def extract_file(archive: tarfile.TarFile, member: tarfile.TarInfo, target: pathlib.Path, name: str) -> None:
    """Writes the regular file `member` to `target`/`name`."""
    root = target.resolve()
    path = (root / name).resolve()
    if root not in path.parents:
        raise SystemExit(f"unsafe path in archive: {name!r}")
    source = archive.extractfile(member) if member.isfile() else None
    if source is None:
        raise SystemExit(f"not a regular file in archive: {name!r}")
    path.parent.mkdir(parents=True, exist_ok=True)
    with source, path.open("wb") as output:
        shutil.copyfileobj(source, output)
    path.chmod((member.mode & 0o755) | 0o600)
