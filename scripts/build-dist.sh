#!/bin/sh
# release ビルド → dist/collab-mcp → ad-hoc 署名（ハードン済みランタイム付き）
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
cd "$ROOT/swift"
swift build -c release --arch arm64 --product collab-mcp -Xswiftc -file-prefix-map -Xswiftc "$ROOT=/src" -Xswiftc -debug-prefix-map -Xswiftc "$ROOT=/src" -Xswiftc -file-prefix-map -Xswiftc "$HOME=/home"
BIN="$(swift build -c release --arch arm64 --product collab-mcp --show-bin-path)/collab-mcp"
mkdir -p "$ROOT/dist"
cp "$BIN" "$ROOT/dist/collab-mcp"
strip -x "$ROOT/dist/collab-mcp"
codesign -s - --force --options runtime "$ROOT/dist/collab-mcp"
codesign -dv "$ROOT/dist/collab-mcp" 2>&1
