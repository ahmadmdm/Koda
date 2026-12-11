#!/bin/bash
# Uploads a base IPA to the installer; the server then re-signs and publishes it.
#
#   scripts/upload-ipa.sh                     # over SSH to the default server (recommended)
#   scripts/upload-ipa.sh --ssh dev@host [ipa]
#   scripts/upload-ipa.sh --https https://tube.clo0.net [ipa]
#
# --ssh streams the IPA into the container (`python -m ota.cli upload -`), which posts it to the
#   app on 127.0.0.1 inside the container: no Cloudflare body-size limit (100 MB on free plans).
# --https posts to /admin/api/upload with the admin password from installer-secrets/server.env,
#   sent in a header file (never on the command line).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../../.." && pwd)"
SECRETS="${OTA_SECRETS_DIR:-$(cd "$REPO/.." && pwd)/installer-secrets}"
REMOTE_DIR="${OTA_REMOTE_DIR:-/home/dev/a-installer}"

MODE="${1:---ssh}"
case "$MODE" in
  --ssh)   DEST="${2:-dev@206.168.214.225}" ;;
  --https) DEST="${2:-https://tube.clo0.net}"; DEST="${DEST%/}" ;;
  *) echo "usage: upload-ipa.sh [--ssh user@host | --https https://host] [ipa]" >&2; exit 2 ;;
esac
IPA="${3:-$REPO/build/ota/A.ipa}"
[[ -f "$IPA" ]] || { echo "No IPA at $IPA (run scripts/build-ipa.sh first)" >&2; exit 1; }
echo "-> Uploading $(du -h "$IPA" | cut -f1) ($IPA) via ${MODE#--} to $DEST"

if [[ "$MODE" == "--ssh" ]]; then
  NOTES_B64="$(printf '%s' "${OTA_NOTES:-}" | base64 | tr -d '\n')"
  ssh "$DEST" "cd '$REMOTE_DIR' && sudo docker compose exec -T -e OTA_NOTES=\"\$(echo '$NOTES_B64' | base64 -d)\" app python -m ota.cli upload -" < "$IPA"
  exit $?
fi

PW="$(grep -E '^ADMIN_PASSWORD=' "$SECRETS/server.env" | head -1 | cut -d= -f2-)"
[[ -n "$PW" ]] || { echo "ADMIN_PASSWORD missing in $SECRETS/server.env" >&2; exit 1; }
HDR="$(mktemp)"; chmod 600 "$HDR"; trap 'rm -f "$HDR"' EXIT
printf 'Authorization: Bearer %s\n' "$PW" > "$HDR"
curl -fsS --header @"$HDR" -H 'Content-Type: application/octet-stream' --data-binary @"$IPA" "$DEST/admin/api/upload"
echo
echo "-> Waiting for the build..."
for _ in $(seq 1 120); do
  sleep 5
  S="$(curl -fsS --header @"$HDR" "$DEST/admin/api/status")"
  if [[ "$S" == *'"busy":false'* ]]; then
    echo "$S"
    [[ "$S" == *'"state":"ok"'* ]] && { echo "OK"; exit 0; }
    echo "The build failed; see $DEST/admin" >&2; exit 1
  fi
done
echo "Still building; check $DEST/admin" >&2
exit 1
