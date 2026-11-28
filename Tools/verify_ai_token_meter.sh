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

for test in verify_ai_token_meter verify_gemini_receipts verify_codex_source; do
    xcrun clang -fobjc-arc -I "$build/XRG.hmap" -I "$build/XRG-project-headers.hmap" \
        "$sources/$test.m" -filelist "$work/objects" \
        -framework Cocoa -framework CoreServices -framework IOKit -framework Accelerate -lsqlite3 -o "$work/$test"
done
mkdir "$work/renderer-home"
HOME="$work/renderer-home" CFFIXED_USER_HOME="$work/renderer-home" "$work/verify_ai_token_meter"
mkdir "$work/gemini-home"
HOME="$work/gemini-home" CFFIXED_USER_HOME="$work/gemini-home" "$work/verify_gemini_receipts" "$work/gemini-home"
mkdir "$work/codex-home"
HOME="$work/codex-home" CFFIXED_USER_HOME="$work/codex-home" "$work/verify_codex_source" "$work/codex-home"
