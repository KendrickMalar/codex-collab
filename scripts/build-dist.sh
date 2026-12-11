#!/bin/sh
# release ビルド → dist/collab-mcp と dist/CodexCollab.app → ad-hoc 署名（ハードン済みランタイム付き）→ 署名の検査
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
cd "$ROOT/swift"
FLAGS="-Xswiftc -file-prefix-map -Xswiftc $ROOT=/src -Xswiftc -debug-prefix-map -Xswiftc $ROOT=/src -Xswiftc -file-prefix-map -Xswiftc $HOME=/home"
mkdir -p "$ROOT/dist"

# collab-mcp（MCP サーバー）
# shellcheck disable=SC2086
swift build -c release --arch arm64 --product collab-mcp $FLAGS
BIN_DIR="$(swift build -c release --arch arm64 --product collab-mcp --show-bin-path)"
cp "$BIN_DIR/collab-mcp" "$ROOT/dist/collab-mcp"
strip -x "$ROOT/dist/collab-mcp"
codesign -s - --force --options runtime "$ROOT/dist/collab-mcp"
codesign --verify --strict "$ROOT/dist/collab-mcp"
codesign -dv "$ROOT/dist/collab-mcp" 2>&1

# CodexCollab.app（窓）
# shellcheck disable=SC2086
swift build -c release --arch arm64 --product CodexCollab $FLAGS
APP="$ROOT/dist/CodexCollab.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$BIN_DIR/CodexCollab" "$APP/Contents/MacOS/CodexCollab"
cp "$ROOT/swift/Sources/CodexCollab/Info.plist" "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist"
strip -x "$APP/Contents/MacOS/CodexCollab"
codesign -s - --force --options runtime "$APP"
codesign --verify --strict --deep "$APP"
codesign -dv "$APP" 2>&1
