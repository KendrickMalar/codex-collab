#!/bin/bash
# codex の代わり（MCP の道具の試験用）。CODEX_COLLAB_CODEX をこのファイルに向けて使う。
# --version → 0.171.0、login status → 0、app-server → fake-app-server.sh "$FAKE_FIXTURE" job
case "$1" in
--version) echo "codex-cli 0.171.0" ;;
login) exit 0 ;;
app-server) exec /bin/bash "$(dirname "$0")/fake-app-server.sh" "${FAKE_FIXTURE:-/dev/null}" job ;;
*) echo "fake-codex: unknown $*" >&2; exit 2 ;;
esac
