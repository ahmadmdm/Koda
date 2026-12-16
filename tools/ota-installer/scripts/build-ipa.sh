#!/bin/bash
# Builds the base IPA of A! on this Mac (Release, generic iOS device), for the OTA installer server.
#
#   tools/ota-installer/scripts/build-ipa.sh                 archive + export Ad Hoc IPA (release-testing)
#   tools/ota-installer/scripts/build-ipa.sh --archive-only  archive only, then package the archived .app as an IPA
#
# The server re-signs whatever it receives, so the signing of this IPA does not matter.
# Output: build/ota/A.ipa (inside the repo's ignored build/ folder).
#
# Safety: project.pbxproj is copied to /tmp/pbx-keep.bak before xcodebuild runs and put back
# afterwards if xcodebuild changed it.
set -euo pipefail

ARCHIVE_ONLY=0
[[ "${1:-}" == "--archive-only" ]] && ARCHIVE_ONLY=1

REPO="$(cd "$(dirname "$0")/../../.." && pwd)"
cd "$REPO"
PBX="Koda.xcodeproj/project.pbxproj"
KEEP=/tmp/pbx-keep.bak
OUT="$REPO/build/ota"
ARCHIVE="$OUT/Koda.xcarchive"
EXPORT="$OUT/export"
TEAM_ID="${TEAM_ID:-45N44SDC38}"
# The alternate app icons (Settings > Appearance > App icon) are only compiled in when named here; the
# project file isn't edited for it, so every distributed build passes this. Keep in sync with
# install-on-iphone.sh and AppIconChoice.
ALT_ICONS="AppIcon-Gold AppIcon-Dark AppIcon-Vivid"

cp "$PBX" "$KEEP"
restore_pbx() {
  if ! cmp -s "$PBX" "$KEEP"; then
    cp "$KEEP" "$PBX"
    echo "note: xcodebuild changed project.pbxproj; restored the original." >&2
  fi
}
trap restore_pbx EXIT

mkdir -p "$OUT"
rm -rf "$ARCHIVE" "$EXPORT"

echo "-> Archiving (Release, generic/platform=iOS)... log: $OUT/archive.log"
if ! xcodebuild archive \
    -project Koda.xcodeproj -scheme Koda -configuration Release \
    -destination generic/platform=iOS \
    -archivePath "$ARCHIVE" \
    ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES="$ALT_ICONS" \
    -allowProvisioningUpdates ${OTA_XCODE_SETTINGS:-} > "$OUT/archive.log" 2>&1; then
  grep -E "error:" "$OUT/archive.log" | sort -u | head -20 || true
  echo "Archive failed. Full log: $OUT/archive.log" >&2
  exit 1
fi

package_archived_app() {
  local tmp
  tmp="$(mktemp -d)"
  mkdir -p "$tmp/Payload"
  ditto --norsrc --noextattr "$ARCHIVE/Products/Applications/Koda.app" "$tmp/Payload/Koda.app"
  rm -f "$OUT/A.ipa"
  (cd "$tmp" && ditto -c -k --norsrc --noextattr --keepParent Payload "$OUT/A.ipa")
  rm -rf "$tmp"
}

if [[ $ARCHIVE_ONLY == 1 ]]; then
  package_archived_app
  echo "OK (archive only): $OUT/A.ipa"
  exit 0
fi

cat > "$OUT/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>method</key>
	<string>release-testing</string>
	<key>signingStyle</key>
	<string>automatic</string>
	<key>teamID</key>
	<string>${TEAM_ID}</string>
	<key>thinning</key>
	<string>&lt;none&gt;</string>
	<key>stripSwiftSymbols</key>
	<true/>
	<key>compileBitcode</key>
	<false/>
</dict>
</plist>
EOF

echo "-> Exporting (release-testing / Ad Hoc)... log: $OUT/export.log"
if ! xcodebuild -exportArchive \
    -archivePath "$ARCHIVE" -exportPath "$EXPORT" \
    -exportOptionsPlist "$OUT/ExportOptions.plist" \
    -allowProvisioningUpdates > "$OUT/export.log" 2>&1; then
  grep -E "error:" "$OUT/export.log" | sort -u | head -20 || true
  echo "Export failed (log: $OUT/export.log). Packaging the archived .app instead; the server re-signs it anyway." >&2
  package_archived_app
  echo "OK (from archive): $OUT/A.ipa"
  exit 0
fi

IPA="$(ls "$EXPORT"/*.ipa | head -1)"
cp "$IPA" "$OUT/A.ipa"
echo "OK: $OUT/A.ipa"
