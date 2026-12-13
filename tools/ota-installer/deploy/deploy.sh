#!/bin/bash
# One-command deploy / update from this Mac (Docker on the server, behind its existing Caddy):
#
#   tools/ota-installer/deploy/deploy.sh                       # defaults below
#   tools/ota-installer/deploy/deploy.sh dev@206.168.214.225 tube.clo0.net
#   OTA_KEYLESS_UNTIL=2027-01-10 tools/ota-installer/deploy/deploy.sh   # optional: end of the keyless
#                                       # update grace period (default: 21 days after the first start)
#
# 1. rsync the code to <dir>/app and docker-compose.yml to <dir>
# 2. copy secrets from ../installer-secrets (asc.env, server.env, AuthKey_*.p8) to <dir>/secrets (700/600);
#    server.env (ADMIN_PASSWORD) is generated locally first if missing
# 3. sudo docker compose up -d --build
# 4. health check on 127.0.0.1:8197 over ssh
#
# The app binds 127.0.0.1:8197 only; HTTPS is Cloudflare + the host's Caddy
# (see deploy/tube.clo0.net.caddy.example).
set -euo pipefail
TARGET="${1:-dev@206.168.214.225}"
DOMAIN="${2:-tube.clo0.net}"
REMOTE_DIR="${OTA_REMOTE_DIR:-/home/dev/a-installer}"
HERE="$(cd "$(dirname "$0")/.." && pwd)"
SECRETS="${OTA_SECRETS_DIR:-$(cd "$HERE/../../.." && pwd)/installer-secrets}"

# --- local checks / secrets ---------------------------------------------------------------------
[[ -f "$SECRETS/asc.env" ]] || { echo "missing $SECRETS/asc.env" >&2; exit 1; }
if [[ ! -f "$SECRETS/server.env" ]]; then
  ( umask 077
    printf '# A! OTA installer server settings (secret; never commit)\nADMIN_PASSWORD=%s\nTELEGRAM_BOT_TOKEN=\nTELEGRAM_CHAT_ID=\n' \
      "$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 32)" > "$SECRETS/server.env" )
  echo "generated $SECRETS/server.env (admin password inside)"
fi
grep -qE '^ADMIN_PASSWORD=.{12,}' "$SECRETS/server.env" || { echo "ADMIN_PASSWORD (12+ chars) missing in server.env" >&2; exit 1; }
P8_LOCAL="$(grep -E '^ASC_KEY_PATH=' "$SECRETS/asc.env" | cut -d= -f2- | tr -d "\"'" || true)"
[[ -n "$P8_LOCAL" && -f "$P8_LOCAL" ]] || P8_LOCAL="$(ls "$SECRETS"/AuthKey_*.p8 2>/dev/null | head -1)"
[[ -f "$P8_LOCAL" ]] || { echo "no AuthKey_*.p8 found (ASC_KEY_PATH in asc.env)" >&2; exit 1; }
P8_NAME="$(basename "$P8_LOCAL")"

# --- code ---------------------------------------------------------------------------------------
echo "== code -> $TARGET:$REMOTE_DIR"
ssh "$TARGET" "mkdir -p '$REMOTE_DIR/app' '$REMOTE_DIR/data' && chmod 700 '$REMOTE_DIR/data'"
rsync -az --delete --exclude .venv --exclude data --exclude __pycache__ --exclude .pytest_cache \
  "$HERE/" "$TARGET:$REMOTE_DIR/app/"
rsync -az "$HERE/deploy/docker-compose.yml" "$TARGET:$REMOTE_DIR/docker-compose.yml"

# --- secrets ------------------------------------------------------------------------------------
echo "== secrets -> $TARGET:$REMOTE_DIR/secrets"
STAGE="$(mktemp -d)"; trap 'rm -rf "$STAGE"' EXIT
chmod 700 "$STAGE"
cp "$SECRETS/asc.env" "$SECRETS/server.env" "$STAGE/"
cp "$P8_LOCAL" "$STAGE/$P8_NAME"
chmod 600 "$STAGE"/*
COPYFILE_DISABLE=1 tar -C "$STAGE" -cf - asc.env server.env "$P8_NAME" | ssh "$TARGET" \
  "umask 077; mkdir -p '$REMOTE_DIR/secrets' && chmod 700 '$REMOTE_DIR/secrets' && tar -C '$REMOTE_DIR/secrets' -xf - && chmod 600 '$REMOTE_DIR/secrets'/*"

# non-secret compose variables; the container runs as the ssh user's uid so it can read ./secrets
KEYLESS_UNTIL="${OTA_KEYLESS_UNTIL:-}"
[[ "$KEYLESS_UNTIL" =~ ^[0-9T:.+Z-]*$ ]] || { echo "OTA_KEYLESS_UNTIL must be an ISO date like 2027-01-10" >&2; exit 1; }
ssh "$TARGET" "printf 'OTA_PUBLIC_HOST=%s\nASC_P8_NAME=%s\nAPP_UID=%s\nAPP_GID=%s\nOTA_KEYLESS_UNTIL=%s\n' '$DOMAIN' '$P8_NAME' \"\$(id -u)\" \"\$(id -g)\" '$KEYLESS_UNTIL' > '$REMOTE_DIR/.env'"

# --- build & start ------------------------------------------------------------------------------
echo "== docker compose up -d --build"
ssh -t "$TARGET" "cd '$REMOTE_DIR' && sudo docker compose up -d --build"

echo "== health check"
for _ in $(seq 1 20); do
  if ssh "$TARGET" "curl -fsS http://127.0.0.1:8197/healthz" 2>/dev/null; then
    echo
    echo "OK: the app answers on 127.0.0.1:8197. Public: https://$DOMAIN  (admin: https://$DOMAIN/admin)"
    echo "Next: tools/ota-installer/scripts/build-ipa.sh && tools/ota-installer/scripts/upload-ipa.sh"
    exit 0
  fi
  sleep 3
done
echo "Health check failed. Logs: ssh $TARGET 'cd $REMOTE_DIR && sudo docker compose logs --tail 80'" >&2
exit 1
