#!/bin/bash
# Installs (or removes) the launchd agent that publishes A! automatically on this Mac.
#
#   tools/ota-installer/scripts/install-autopublish.sh            install / update and start
#   tools/ota-installer/scripts/install-autopublish.sh --remove   stop and remove
#
# The agent runs a copy of auto-publish.sh from ~/Library (macOS keeps background jobs out of
# ~/Documents) at login and every 15 minutes. To publish right after a push:
#   launchctl kickstart gui/$(id -u)/com.koda.a.autopublish
set -euo pipefail
LABEL=com.koda.a.autopublish
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
HERE="$(cd "$(dirname "$0")" && pwd)"
HOME_DIR="$HOME/Library/Application Support/a-autopublish"
SCRIPT="$HOME_DIR/auto-publish.sh"
LOG="$HOME/Library/Logs/A-autopublish.log"

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
if [[ "${1:-}" == "--remove" ]]; then rm -f "$PLIST" "$SCRIPT"; echo "removed"; exit 0; fi

mkdir -p "$HOME/Library/LaunchAgents" "$HOME_DIR" "$(dirname "$LOG")"
install -m 755 "$HERE/auto-publish.sh" "$SCRIPT"
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key><string>$LABEL</string>
	<key>ProgramArguments</key>
	<array><string>/bin/bash</string><string>$SCRIPT</string></array>
	<key>RunAtLoad</key><true/>
	<key>StartInterval</key><integer>900</integer>
	<key>ThrottleInterval</key><integer>60</integer>
	<key>LowPriorityIO</key><true/>
	<key>ProcessType</key><string>Background</string>
	<key>StandardOutPath</key><string>$LOG</string>
	<key>StandardErrorPath</key><string>$LOG</string>
</dict>
</plist>
EOF
launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "installed $LABEL (log: $LOG)"
