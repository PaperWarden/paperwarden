#!/usr/bin/env bash
# Packs the pinned, verified PDFium builds for iOS into the XCFramework the
# app embeds (#91, ADR-0007).
#
# Fetches the device and simulator builds with scripts/fetch_pdfium.py if they
# are missing (each checked against its pinned SHA-256 there), then combines
# them into apps/mobile/rust_builder/ios/Frameworks/pdfium.xcframework, where
# paperwarden_bridge.podspec vendors it. CocoaPods then embeds and signs it in
# Runner.app/Frameworks. The output is git-ignored; never commit binaries.
#
# Without it the app still builds, but has no PDFium: the iOS viewer then
# answers that it cannot show the file.
#
# Usage (macOS with Xcode): scripts/make_pdfium_xcframework.sh

set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
out="$root/apps/mobile/rust_builder/ios/Frameworks/pdfium.xcframework"

framework() {
  local platform="$1"
  local path="$root/third_party/pdfium/$platform/lib/pdfium.framework"
  if [ ! -f "$path/pdfium" ]; then
    python3 "$root/scripts/fetch_pdfium.py" "$platform" >&2
  fi
  echo "$path"
}

device="$(framework ios-device-arm64)"
simulator="$(framework ios-simulator-arm64)"

rm -rf "$out"
mkdir -p "$(dirname "$out")"
xcodebuild -create-xcframework \
  -framework "$device" \
  -framework "$simulator" \
  -output "$out"
echo "PDFium XCFramework: $out"
