#!/bin/bash
# Publishes A! to the install server whenever the `ios` branch on GitHub moves.
#
#   auto-publish.sh            build + upload if the branch has a new commit
#   auto-publish.sh --force    build + upload the branch's current commit anyway
#
# launchd runs a copy of this script (installed by install-autopublish.sh) at login, every 15 minutes
# and after a push. macOS keeps background jobs out of ~/Documents, so everything it needs lives in
# ~/Library: its own clone of the GitHub repo (only pushed commits are ever shipped, and work in
# progress in your checkout is never touched), the state file and the log. The upload goes over SSH
# with your usual key. The build number is the commit count, so each release is newer than the last
# and the app's update prompt can tell them apart.
set -euo pipefail

HOME_DIR="$HOME/Library/Application Support/a-autopublish"
CLONE="$HOME/Library/Caches/a-autopublish/repo"
REPO_URL="${OTA_REPO_URL:-https://github.com/ahmadmdm/Koda.git}"
BRANCH="${OTA_BRANCH:-ios}"
TARGET="${OTA_SSH_TARGET:-dev@206.168.214.225}"
STATE="$HOME_DIR/last-published"
LOCK="$HOME_DIR/lock"
export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export GIT_TERMINAL_PROMPT=0

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*"; }
notify() { osascript -e "display notification \"$2\" with title \"$1\"" >/dev/null 2>&1 || true; }

mkdir -p "$HOME_DIR" "$(dirname "$CLONE")"
# One run at a time; a lock older than 2 hours is stale.
if ! mkdir "$LOCK" 2>/dev/null; then
  if [[ -n "$(find "$LOCK" -maxdepth 0 -mmin +120 2>/dev/null)" ]]; then rm -rf "$LOCK"; mkdir "$LOCK"; else exit 0; fi
fi
trap 'rm -rf "$LOCK"' EXIT

if [[ ! -d "$CLONE/.git" ]]; then
  rm -rf "$CLONE"
  git clone -q --branch "$BRANCH" "$REPO_URL" "$CLONE" || { log "clone failed (offline?)"; exit 0; }
fi
cd "$CLONE"
git fetch -q origin "$BRANCH" || { log "fetch failed (offline?)"; exit 0; }
SHA="$(git rev-parse "origin/$BRANCH")"
LAST="$(cat "$STATE" 2>/dev/null || true)"
if [[ "${1:-}" != "--force" && "$SHA" == "$LAST" ]]; then exit 0; fi

BUILD="$(git rev-list --count "$SHA")"
SUBJECT="$(git log -1 --format=%s "$SHA")"
log "publishing ${SHA:0:8} (build $BUILD): $SUBJECT"
git checkout -q --detach "$SHA"
git reset -q --hard "$SHA"
git clean -qfdx -e build/

if ! OTA_XCODE_SETTINGS="CURRENT_PROJECT_VERSION=$BUILD" tools/ota-installer/scripts/build-ipa.sh --archive-only; then
  log "build failed for ${SHA:0:8}; see $CLONE/build/ota/archive.log"
  notify "A! – فشل البناء" "البناء $BUILD لم ينجح. السجل: Library/Logs/A-autopublish.log"
  exit 1
fi
if ! OTA_NOTES="$SUBJECT" tools/ota-installer/scripts/upload-ipa.sh --ssh "$TARGET" "$CLONE/build/ota/A.ipa"; then
  log "upload failed for ${SHA:0:8}"
  notify "A! – فشل الرفع" "تعذّر رفع البناء $BUILD إلى الخادم"
  exit 1
fi

echo "$SHA" > "$STATE"
log "published build $BUILD (${SHA:0:8})"
notify "A! – نُشر تحديث" "البناء $BUILD متاح الآن على tube.clo0.net"
