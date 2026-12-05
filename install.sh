#!/bin/bash
# Build AgentRecord.app into ~/Applications, put `agentrecord` on your PATH and start the menu bar item.
#   ./install.sh               build, install, start the menu bar item at login
#   ./install.sh --no-menubar  same, without the menu bar item
#   ./install.sh --no-restart  install, but leave a running menu bar item alone (it picks up the new build at next login)
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release
BIN="$(swift build -c release --show-bin-path)/agentrecord"

app="build/AgentRecord.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp "$BIN" "$app/Contents/MacOS/agentrecord"
cp Resources/Info.plist "$app/Contents/Info.plist"
# A real signing identity keeps the Screen Recording permission across rebuilds; ad-hoc signing loses it.
identity=$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development|Developer ID Application/ {print $2; exit}')
codesign --force --sign "${identity:--}" "$app" >/dev/null
[ -n "$identity" ] || echo "note: no Apple Development identity found, signed ad-hoc (macOS asks for Screen Recording again after each rebuild)"

APPS="$HOME/Applications"
mkdir -p "$APPS"
if [ "${1:-}" != "--no-restart" ]; then "$APPS/AgentRecord.app/Contents/MacOS/agentrecord" menubar --uninstall >/dev/null 2>&1 || true; fi
rm -rf "$APPS/AgentRecord.app"
cp -R "$app" "$APPS/"
echo "installed $APPS/AgentRecord.app"

if [ -w /usr/local/bin ]; then DEST=/usr/local/bin; else DEST="$HOME/.local/bin"; mkdir -p "$DEST"; fi
rm -f "$DEST/agentrecord"
ln -s "$APPS/AgentRecord.app/Contents/MacOS/agentrecord" "$DEST/agentrecord"
echo "linked $DEST/agentrecord"
case ":$PATH:" in *":$DEST:"*) ;; *) echo "note: add $DEST to your PATH";; esac

case "${1:-}" in
  --no-menubar|--no-restart) ;;
  *) "$DEST/agentrecord" menubar --install ;;
esac
"$DEST/agentrecord" version
