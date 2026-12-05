#!/usr/bin/env bash
# Build, sign and upload the iOS app to TestFlight (team C8596ZA4MH).
#
# Signing is manual: an "Apple Distribution" identity in the login keychain and the App Store
# profiles "AgentMeter App Store" and "AgentMeter Widget App Store" installed on this Mac.
# Xcode's automatic signing with an App Store Connect key failed with "Authentication failed"
# on 5 Dec 2026, while the same key worked for the API and for altool.
#
# Upload uses an App Store Connect API key read by altool from ~/.appstoreconnect/private_keys.
# Set ASC_KEY_ID and ASC_ISSUER_ID (not secret), or pass --archive-only / --no-upload.
set -euo pipefail

mode=upload
case "${1:-}" in
  --archive-only) mode=archive; shift ;;
  --no-upload) mode=export; shift ;;
  "") ;;
esac
if (( $# != 0 )); then
  echo "Usage: $0 [--archive-only | --no-upload]" >&2
  exit 2
fi

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
project="$repo_root/AgentMeteriOS"
team="C8596ZA4MH"
app_profile="AgentMeter App Store"
widget_profile="AgentMeter Widget App Store"
build_number="$(date -u +%Y%m%d%H%M)"
output="$repo_root/.agentmeter-artifacts/testflight/$build_number"
archive="$output/AgentMeter.xcarchive"

if [[ "$mode" == upload && ( -z "${ASC_KEY_ID:-}" || -z "${ASC_ISSUER_ID:-}" ) ]]; then
  echo "Set ASC_KEY_ID and ASC_ISSUER_ID, or use --no-upload." >&2
  exit 2
fi

mkdir -p "$output"
xcodegen generate --spec "$project/project.yml"
xcodebuild -project "$project/AgentMeteriOS.xcodeproj" -scheme AgentMeteriOS \
  -configuration Release -destination 'generic/platform=iOS' -archivePath "$archive" \
  -derivedDataPath "$output/DerivedData" \
  DEVELOPMENT_TEAM="$team" CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="Apple Distribution" \
  'PROVISIONING_PROFILE_SPECIFIER=$(AGENTMETER_APP_STORE_PROFILE)' \
  CURRENT_PROJECT_VERSION="$build_number" archive
rm -rf "$output/DerivedData"
[[ "$mode" == archive ]] && { echo "$archive"; exit 0; }

options="$output/ExportOptions.plist"
cat > "$options" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>export</string>
  <key>signingStyle</key><string>manual</string>
  <key>teamID</key><string>$team</string>
  <key>signingCertificate</key><string>Apple Distribution</string>
  <key>provisioningProfiles</key><dict>
    <key>com.saintyhird.agentmeter</key><string>$app_profile</string>
    <key>com.saintyhird.agentmeter.widget</key><string>$widget_profile</string>
  </dict>
  <key>manageAppVersionAndBuildNumber</key><false/>
  <key>uploadSymbols</key><true/>
</dict></plist>
PLIST
xcodebuild -exportArchive -archivePath "$archive" -exportPath "$output" -exportOptionsPlist "$options"
ipa="$output/AgentMeter.ipa"
[[ "$mode" == export ]] && { echo "$ipa"; exit 0; }

xcrun altool --upload-app -f "$ipa" -t ios --apiKey "$ASC_KEY_ID" --apiIssuer "$ASC_ISSUER_ID"
echo "Uploaded build $build_number"
