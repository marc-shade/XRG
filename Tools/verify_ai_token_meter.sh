#!/bin/sh
# Build XRG for the current Mac first, for example:
# xcodebuild -project XRG.xcodeproj -scheme XRG -configuration Release -derivedDataPath /tmp/xrg-build ARCHS="$(uname -m)" MACOSX_DEPLOYMENT_TARGET=12.0 CODE_SIGNING_ALLOWED=NO build
# Tools/verify_ai_token_meter.sh /tmp/xrg-build
set -eu

build="${1:?Pass the DerivedData directory of a native XRG Release build}/Build/Intermediates.noindex/XRG.build/Release/XRG.build"
sources=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/xrg-meter.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
awk '!/\/main\.o$/' "$build/Objects-normal/$(uname -m)/XRG.LinkFileList" > "$work/objects"

xcrun clang -fobjc-arc -I "$build/XRG.hmap" -I "$build/XRG-project-headers.hmap" \
    "$sources/verify_ai_token_meter.m" -filelist "$work/objects" \
    -framework Cocoa -framework CoreServices -framework IOKit -framework Accelerate -lsqlite3 -o "$work/verify-meter"
"$work/verify-meter"
