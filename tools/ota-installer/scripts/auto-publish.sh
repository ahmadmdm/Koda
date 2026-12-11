#!/bin/bash
# Publishes A! to the install server whenever the `ios` branch on GitHub moves.
#
#   tools/ota-installer/scripts/auto-publish.sh            build + upload if origin/ios has a new commit
#   tools/ota-installer/scripts/auto-publish.sh --force    build + upload the current origin/ios anyway
#
# Run by launchd (scripts/install-autopublish.sh) every 15 minutes and whenever the repo's refs change.
# It builds in a separate clean checkout of origin/ios, so work in progress in the main checkout is never
# shipped and never disturbed. The build number is the commit count, so every release is newer than the
# last and the in-app update prompt can tell them apart.
#
# State and logs live outside the repo:
#   ~/Documents/koda/installer-secrets/last-published   commit last published
#   ~/Library/Logs/A-autopublish.log                     log
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../../.." && pwd)"
SECRETS="${OTA_SECRETS_DIR:-$(cd "$REPO/.." && pwd)/installer-secrets}"
TARGET="${OTA_SSH_TARGET:-dev@206.168.214.225}"
BRANCH="${OTA_BRANCH:-ios}"
STATE="$SECRETS/last-published"
WORK="${OTA_WORKTREE:-$HOME/Library/Caches/a-autopublish/worktree}"
LOCK="${TMPDIR:-/tmp}/a-autopublish.lock"
export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*"; }
notify() { osascript -e "display notification \"$2\" with title \"$1\"" >/dev/null 2>&1 || true; }

# One run at a time; a lock older than 2 hours is stale.
if ! mkdir "$LOCK" 2>/dev/null; then
  if [[ -n "$(find "$LOCK" -maxdepth 0 -mmin +120 2>/dev/null)" ]]; then rm -rf "$LOCK"; mkdir "$LOCK"; else exit 0; fi
fi
trap 'rm -rf "$LOCK"' EXIT

cd "$REPO"
GIT_TERMINAL_PROMPT=0 git fetch -q origin "$BRANCH" || { log "fetch failed (offline?)"; exit 0; }
SHA="$(git rev-parse "origin/$BRANCH")"
LAST="$(cat "$STATE" 2>/dev/null || true)"
if [[ "${1:-}" != "--force" && "$SHA" == "$LAST" ]]; then exit 0; fi

BUILD="$(git rev-list --count "$SHA")"
SUBJECT="$(git log -1 --format=%s "$SHA")"
log "publishing ${SHA:0:8} (build $BUILD): $SUBJECT"

# A clean checkout of exactly that commit.
if [[ -d "$WORK/.git" || -f "$WORK/.git" ]]; then
  git -C "$WORK" checkout -q --detach "$SHA" && git -C "$WORK" reset -q --hard "$SHA" && git -C "$WORK" clean -qfdx -e build/
else
  rm -rf "$WORK"; mkdir -p "$(dirname "$WORK")"
  git worktree prune
  git worktree add -q --detach "$WORK" "$SHA"
fi

if ! OTA_XCODE_SETTINGS="CURRENT_PROJECT_VERSION=$BUILD" "$WORK/tools/ota-installer/scripts/build-ipa.sh" --archive-only; then
  log "build failed for ${SHA:0:8}; see $WORK/build/ota/archive.log"
  notify "A! – فشل البناء" "البناء $BUILD لم ينجح. السجل في Library/Logs/A-autopublish.log"
  exit 1
fi

if ! "$WORK/tools/ota-installer/scripts/upload-ipa.sh" --ssh "$TARGET" "$WORK/build/ota/A.ipa"; then
  log "upload failed for ${SHA:0:8}"
  notify "A! – فشل الرفع" "تعذّر رفع البناء $BUILD إلى الخادم"
  exit 1
fi

echo "$SHA" > "$STATE"
log "published build $BUILD (${SHA:0:8})"
notify "A! – نُشر تحديث" "البناء $BUILD متاح الآن على tube.clo0.net"
