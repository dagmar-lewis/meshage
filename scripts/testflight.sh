#!/usr/bin/env bash
# Archive Meshage (Release) and upload the build to TestFlight.
#
# Signing + upload credentials (either):
#   1. App Store Connect API key (recommended for automation):
#        export ASC_KEY_PATH=/path/to/AuthKey_XXXXXXXXXX.p8
#        export ASC_KEY_ID=XXXXXXXXXX
#        export ASC_ISSUER_ID=xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx
#   2. A signed-in Xcode account with App Store Connect access (Account Holder
#      or Admin on team 93NWY94FP5) — leave the ASC_* variables unset and
#      Xcode's managed signing + uploader are used.
#
# Usage:
#   scripts/testflight.sh              # archive + export + upload to TestFlight
#   EXPORT_DESTINATION=export scripts/testflight.sh   # stop after exporting the .ipa
#   EXPORT_DESTINATION=validate scripts/testflight.sh # validate only, no upload
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/app"
OUT="${BUILD_DIR:-$ROOT/build/testflight}"
DEST="${EXPORT_DESTINATION:-upload}"
mkdir -p "$OUT"

cd "$APP"
xcodegen generate

AUTH_ARGS=()
if [[ -n "${ASC_KEY_PATH:-}" && -n "${ASC_KEY_ID:-}" && -n "${ASC_ISSUER_ID:-}" ]]; then
  AUTH_ARGS=(
    -authenticationKeyPath "$ASC_KEY_PATH"
    -authenticationKeyID "$ASC_KEY_ID"
    -authenticationKeyIssuerID "$ASC_ISSUER_ID"
  )
fi

echo "==> Archiving (Release, generic iOS device)…"
xcodebuild archive \
  -project Meshage.xcodeproj \
  -scheme Meshage \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -archivePath "$OUT/Meshage.xcarchive" \
  -allowProvisioningUpdates \
  "${AUTH_ARGS[@]}"

echo "==> Exporting ($DEST)…"
cat > "$OUT/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>method</key>
	<string>app-store-connect</string>
	<key>destination</key>
	<string>${DEST}</string>
	<key>teamID</key>
	<string>93NWY94FP5</string>
	<key>signingStyle</key>
	<string>automatic</string>
	<key>uploadSymbols</key>
	<true/>
	<key>manageAppVersionAndBuildNumber</key>
	<false/>
</dict>
</plist>
EOF

rm -rf "$OUT/export"
xcodebuild -exportArchive \
  -archivePath "$OUT/Meshage.xcarchive" \
  -exportPath "$OUT/export" \
  -exportOptionsPlist "$OUT/ExportOptions.plist" \
  -allowProvisioningUpdates \
  "${AUTH_ARGS[@]}"

echo "==> Done ($DEST). Archive: $OUT/Meshage.xcarchive"
