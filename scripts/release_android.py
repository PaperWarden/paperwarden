#!/usr/bin/env python3
"""Build and sign the Android APK of a release (docs/project/RELEASE_CHECKLIST.md).

    python scripts/release_android.py build
    python scripts/release_android.py sign --keystore <path outside the repository>

`build` makes the APK from a clean checkout and refuses one that lacks an
engine, asks for a permission it should not, or carries a library for an ABI
the app was not built for. `sign` signs it with Android's `apksigner`, which
asks for the password itself: this script never reads, stores or passes it on.
Standard library only.
"""

from __future__ import annotations

import argparse
import hashlib
import os
import re
import shutil
import subprocess
import sys
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
APP = ROOT / "apps" / "mobile"
OUT = APP / "build" / "release"
BUILT = APP / "build/app/outputs/flutter-apk/app-release.apk"
MANIFEST = (
    APP / "build/app/intermediates/merged_manifest/release"
    "/processReleaseMainManifest/AndroidManifest.xml"
)
PLATFORMS = {"arm64-v8a": "android-arm64", "armeabi-v7a": "android-arm"}
LIBRARIES = {
    "libapp.so",
    "libflutter.so",
    "libpaperwarden_bridge.so",
    "libpaperwarden_pdfium.so",
}
# Text that only each engine's own code holds. Without its fetched sources the
# bridge still builds, and the engine is merely "unavailable" in the app.
ENGINES = {"qpdf": b"QPDFWriter", "Tesseract": b"tessedit_pageseg_mode"}
MODEL = "assets/tessdata/eng.traineddata"
DEBUG_NAME = "CN=Android Debug"


class ReleaseError(Exception):
    """Why this must not be released."""


def version(pubspec: str) -> str:
    """The version name in `pubspec`, without the build number."""
    found = re.search(r"^version:\s*(\d+\.\d+\.\d+)\+\d+\s*$", pubspec, re.MULTILINE)
    if not found:
        raise ReleaseError("pubspec.yaml has no version like 1.2.3+4")
    return found.group(1)


def check_apk(apk: Path) -> None:
    """Refuses an APK that is not whole."""
    with zipfile.ZipFile(apk) as archive:
        libraries: dict[str, set[str]] = {}
        for name in archive.namelist():
            parts = name.split("/")
            if parts[0] == "lib" and len(parts) == 3:
                libraries.setdefault(parts[1], set()).add(parts[2])
        if set(libraries) != set(PLATFORMS):
            raise ReleaseError(
                f"the APK is for {sorted(libraries)}, not {sorted(PLATFORMS)}"
            )
        for abi, names in sorted(libraries.items()):
            missing = LIBRARIES - names
            if missing:
                raise ReleaseError(f"{abi} lacks {sorted(missing)}")
            bridge = archive.read(f"lib/{abi}/libpaperwarden_bridge.so")
            for engine, text in ENGINES.items():
                if text not in bridge:
                    raise ReleaseError(f"{abi} was built without {engine}")
        try:
            model = archive.getinfo(MODEL)
        except KeyError:
            raise ReleaseError("the APK has no OCR model") from None
        if model.compress_type != zipfile.ZIP_STORED:
            raise ReleaseError("the OCR model is compressed: the service can't read it")


def check_certificate(report: str) -> str:
    """The signing certificate's SHA-256 in `apksigner verify --print-certs`
    output; refuses the debug key and more than one signer."""
    names = re.findall(r"certificate DN: (.+)", report)
    digests = set(re.findall(r"certificate SHA-256 digest: ([0-9a-f]{64})", report))
    if not names or len(digests) != 1:
        raise ReleaseError("the APK does not have exactly one signer")
    if any(DEBUG_NAME in name for name in names):
        raise ReleaseError("the APK is signed with the debug key")
    return digests.pop()


def run(command: list[str], cwd: Path = ROOT) -> None:
    if subprocess.run(command, cwd=cwd, check=False).returncode != 0:
        raise ReleaseError(f"failed: {Path(command[0]).name} {' '.join(command[1:3])}")


def output(command: list[str]) -> str:
    done = subprocess.run(
        command, cwd=ROOT, check=False, capture_output=True, text=True
    )
    if done.returncode != 0:
        raise ReleaseError(f"failed: {Path(command[0]).name}: {done.stderr.strip()}")
    return done.stdout


def apksigner() -> list[str]:
    """The newest installed apksigner, run through Java directly."""
    sdk = os.environ.get("ANDROID_HOME") or os.environ.get("ANDROID_SDK_ROOT")
    if not sdk:
        raise ReleaseError("set ANDROID_HOME to the Android SDK")
    jars = sorted(
        Path(sdk).glob("build-tools/*/lib/apksigner.jar"),
        key=lambda jar: [int(n) for n in re.findall(r"\d+", jar.parts[-3])],
    )
    if not jars:
        raise ReleaseError("the Android SDK has no build-tools")
    home = os.environ.get("JAVA_HOME")
    java = str(Path(home) / "bin" / "java") if home else shutil.which("java")
    if not java:
        raise ReleaseError("set JAVA_HOME to a JDK")
    return [java, "-jar", str(jars[-1])]


def names() -> tuple[Path, Path]:
    name = version((APP / "pubspec.yaml").read_text(encoding="utf-8"))
    return OUT / f"unsigned-{name}.apk", OUT / f"PaperWarden-{name}.apk"


def build() -> None:
    if output(["git", "status", "--porcelain"]).strip():
        raise ReleaseError("the checkout has changes; commit them first")
    commit = output(["git", "rev-parse", "HEAD"]).strip()
    flutter = shutil.which("flutter")
    if not flutter:
        raise ReleaseError("flutter is not on the PATH")
    # Every fetch checks digests; one already in place is quick.
    for platform in PLATFORMS.values():
        run([sys.executable, "scripts/fetch_pdfium.py", platform])
    run([sys.executable, "scripts/fetch_qpdf.py"])
    run([sys.executable, "scripts/fetch_tesseract.py"])
    run([flutter, "clean"], APP)
    targets = ",".join(PLATFORMS.values())
    run([flutter, "build", "apk", "--release", "--target-platform", targets], APP)

    check_apk(BUILT)
    run(
        [
            sys.executable,
            "scripts/check_invariants.py",
            "--android-merged-manifest",
            str(MANIFEST),
        ]
    )
    abis = [part for abi in PLATFORMS for part in ("--abi", abi)]
    run(
        [
            sys.executable,
            "scripts/check_render_service.py",
            "--manifest",
            str(MANIFEST),
            "--apk",
            str(BUILT),
            *abis,
        ]
    )
    unsigned, _ = names()
    OUT.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(BUILT, unsigned)
    (OUT / "commit.txt").write_text(commit + "\n", encoding="utf-8")
    print(f"\nBuilt {unsigned} from {commit}.\nNot for publishing until it is signed.")


def sign(keystore: Path) -> None:
    keystore = keystore.resolve()
    if keystore.is_relative_to(ROOT):
        raise ReleaseError("keep the keystore outside the repository")
    if not keystore.is_file():
        raise ReleaseError(f"no keystore at {keystore}")
    unsigned, signed = names()
    if not unsigned.is_file():
        raise ReleaseError("nothing to sign; run `build` first")
    check_apk(unsigned)
    signed.unlink(missing_ok=True)
    partial = OUT / "partial.apk"
    partial.unlink(missing_ok=True)
    tool = apksigner()
    # apksigner asks for the password on the terminal.
    run([*tool, "sign", "--ks", str(keystore), "--out", str(partial), str(unsigned)])
    check_apk(partial)
    certificate = check_certificate(
        output([*tool, "verify", "--print-certs", str(partial)])
    )
    partial.replace(signed)
    (OUT / "partial.apk.idsig").unlink(missing_ok=True)
    digest = hashlib.sha256(signed.read_bytes()).hexdigest()
    (OUT / "SHA256SUMS").write_text(
        f"{digest}  {signed.name}\n", encoding="utf-8", newline="\n"
    )
    print(f"\nSigned {signed}\nSHA-256 of the file:        {digest}")
    print(f"SHA-256 of the certificate: {certificate}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("build", help="build and check the APK")
    signing = commands.add_parser("sign", help="sign the built APK")
    signing.add_argument("--keystore", type=Path, required=True)
    arguments = parser.parse_args()
    try:
        if arguments.command == "build":
            build()
        else:
            sign(arguments.keystore)
    except ReleaseError as error:
        print(f"Not released: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
