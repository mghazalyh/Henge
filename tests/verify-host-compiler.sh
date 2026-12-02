#!/bin/bash
# Fixed CI regression fixture, not a user project or a distributed Apple toolchain.
set -euo pipefail
test "$(uname -m)" = arm64
root="$(mktemp -d)"
trap 'rm -rf "$root"' EXIT
projects="$root/Projects"
tools="$projects/Toolchain"
project="$projects/CompilerSmoke"
mkdir -p "$tools/bin" "$tools/lib" "$tools/sdk" "$project"
xcode="$(xcode-select -p)"
usr="$xcode/Toolchains/XcodeDefault.xctoolchain/usr"
sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
resource="$("$usr/bin/clang" -print-resource-dir)"
for binary in clang ld; do cp -L "$usr/bin/$binary" "$tools/bin/$binary"; done
for library in libtapi libcodedirectory libLTO libswiftDemangle; do
  if [ -f "$usr/lib/$library.dylib" ]; then cp -L "$usr/lib/$library.dylib" "$tools/lib/"; fi
done
mkdir -p "$tools/lib/clang"
ln -s "$resource" "$tools/lib/clang/$(basename "$resource")"
ln -s "$sdk" "$tools/sdk/iPhoneOS.sdk"
xcrun --sdk iphoneos clang -w -O1 -target arm64-apple-ios17.0 -isysroot "$sdk" tools/phone-kit/sh.c -o "$tools/bin/sh"
cat > "$project/henge-project.json" <<'JSON'
{"name":"CompilerSmoke","kind":"tool","sources":["main.c"]}
JSON
cat > "$project/main.c" <<'C'
#include <stdio.h>
int main(void) { puts("FOUNDRY_REAL_COMPILER_SMOKE"); return 0; }
C
cat > "$root/calls.jsonl" <<'JSON'
{"tool":"run_command","folder":"CompilerSmoke","command":"clang --version","timeout_seconds":120}
{"tool":"build","project":"CompilerSmoke"}
{"tool":"run_command","folder":"CompilerSmoke","command":"./build/CompilerSmoke","timeout_seconds":120}
JSON
make build/test_project
CALLS="$root/calls.jsonl" build/test_project "$projects" build "$root/terminal.txt" - 2>&1 | tee "$root/result.txt"
test "$(grep -c '^== run_command true ' "$root/result.txt")" -eq 2
grep -q '^== build true ' "$root/result.txt"
grep -q 'BUILD OK' "$root/result.txt"
grep -q '^FOUNDRY_REAL_COMPILER_SMOKE$' "$root/result.txt"
test -f "$project/build/CompilerSmoke"
xcrun vtool -show-build "$project/build/CompilerSmoke"
echo "PASS: translated clang, linker and compiled ARM64 iOS program through Foundry's bridge on macOS"
