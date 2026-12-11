#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
if [[ "$(uname -s)" != Darwin ]]; then
  echo 'Run this build on macOS with Xcode Command Line Tools.' >&2
  exit 1
fi
out="$PWD/../dist/macos"
app="$out/Codex Quota.app"
mkdir -p "$app/Contents/MacOS"
work="$(mktemp -d)"
trap 'rm -f "$work/arm64" "$work/x86_64"; rmdir "$work"' EXIT
sdk="$(xcrun --sdk macosx --show-sdk-path)"
for cpu in arm64 x86_64; do
  xcrun swiftc -sdk "$sdk" -target "$cpu-apple-macosx11.0" -O main.swift -o "$work/$cpu"
done
binary="$app/Contents/MacOS/GPTQuota"
xcrun lipo -create "$work/arm64" "$work/x86_64" -output "$binary"
xcrun lipo -verify_arch arm64 x86_64 "$binary"
cp Info.plist "$app/Contents/"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
"$binary" --check
ditto -c -k --keepParent "$app" "$out/Codex-Quota-macOS-universal.zip"
printf 'Built %s\n' "$out/Codex-Quota-macOS-universal.zip"
