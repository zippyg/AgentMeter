#!/usr/bin/env bash
set -euo pipefail

archive_only=false
case "${1:-}" in
  --archive-only) archive_only=true; shift ;;
  "") ;;
esac
if (( $# != 0 )); then
  echo "Usage: $0 [--archive-only]" >&2
  exit 2
fi

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
project="$repo_root/AgentMeteriOS"
team="C8596ZA4MH"
build_number="$(date -u +%Y%m%d%H%M)"
output="$repo_root/.agentmeter-artifacts/testflight"
archive="$output/AgentMeter-$build_number.xcarchive"

mkdir -p "$output"
xcodegen generate --spec "$project/project.yml"
xcodebuild -project "$project/AgentMeteriOS.xcodeproj" -scheme AgentMeteriOS \
  -configuration Release -destination 'generic/platform=iOS' -archivePath "$archive" \
  -allowProvisioningUpdates DEVELOPMENT_TEAM="$team" CURRENT_PROJECT_VERSION="$build_number" archive

if "$archive_only"; then
  exit 0
fi

options="$(mktemp "${TMPDIR:-$(getconf DARWIN_USER_TEMP_DIR)}/agentmeter-export.XXXXXX")"
trap 'unlink "$options"' EXIT
cat > "$options" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key>
  <string>app-store-connect</string>
  <key>destination</key>
  <string>upload</string>
  <key>signingStyle</key>
  <string>automatic</string>
  <key>teamID</key>
  <string>$team</string>
  <key>manageAppVersionAndBuildNumber</key>
  <false/>
</dict>
</plist>
PLIST

xcodebuild -exportArchive -archivePath "$archive" -exportPath "$output" \
  -exportOptionsPlist "$options" -allowProvisioningUpdates
