#!/bin/bash
# Prepare your own Apple C/Objective-C toolchain for personal on-device use.
# Run on a Mac (physical or Henge guest) with your own Xcode installed.
# This does NOT publish or distribute Apple SDKs or Xcode binaries.
set -euo pipefail
if [[ $# != 1 ]]; then echo "Usage: $0 /path/to/new/Toolchain" >&2; exit 2; fi
dest="$1"
if [[ -e "$dest" ]]; then echo "Destination already exists: $dest" >&2; exit 2; fi
clang="$(xcrun --find clang)"
usr="$(cd "$(dirname "$clang")/.." && pwd -P)"
sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
mkdir -p "$dest/bin" "$dest/lib" "$dest/sdk"
dest="$(cd "$dest" && pwd -P)"
for name in clang ld; do
  tool="$(xcrun --find "$name")"
  if ! lipo -verify_arch arm64 "$tool"; then echo "$tool lacks arm64" >&2; exit 1; fi
  ditto "$tool" "$dest/bin/$name"
done
ln -s clang "$dest/bin/clang++"
# Preserve resources and toolchain-relative dependencies. The size depends on Xcode.
for item in "$usr"/lib/clang "$usr"/lib/*.dylib "$usr"/lib/*.framework; do
  [[ -e "$item" ]] || continue
  ditto "$item" "$dest/lib/$(basename "$item")"
done
ditto "$sdk" "$dest/sdk/iPhoneOS.sdk"
printf 'Prepared from %s\nSDK: %s\n' "$usr" "$sdk" > "$dest/README.txt"
echo "Imported toolchain candidate (not device-verified):"
du -sh "$dest"
echo "Transfer this folder to Files and import it in Workshop. Keep it private."
