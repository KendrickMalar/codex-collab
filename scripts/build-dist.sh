#!/bin/sh
# release ビルド → dist/collab-mcp と dist/CodexCollab.app → ad-hoc 署名（ハードン済みランタイム付き）→ 署名の検査
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
# arm64 でビルドできる Mac かを先に確かめる（Intel Mac や Rosetta 下では止める）
if [ "$(uname -s)" != "Darwin" ] || [ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" != "1" ]; then
  echo "build-dist.sh: arm64 の Mac（Apple Silicon）でだけ流せます" >&2
  exit 1
fi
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

# BUILD_INFO（commit・swift の版・ビルド日時 UTC。パス・ホスト名・ユーザー名は入れない）
{
  echo "commit: $(git -C "$ROOT" rev-parse HEAD)"
  echo "swift: $(swift --version 2>&1 | head -n 1)"
  echo "built: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
} > "$ROOT/dist/BUILD_INFO"
cat "$ROOT/dist/BUILD_INFO"
