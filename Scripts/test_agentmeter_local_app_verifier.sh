#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
VERIFIER="${ROOT}/Scripts/agentmeter_verify_local_app.sh"
TEMP_DIR=$(mktemp -d "${TMPDIR:?}/agentmeter-local-app-verifier.XXXXXX")

make_fixture() {
  local app="$1"
  local contents="${app}/Contents"
  local macos="${contents}/MacOS"
  local resources="${contents}/Resources"
  local frameworks="${contents}/Frameworks"
  mkdir -p "${macos}" "${frameworks}/Sparkle.framework" "${resources}"
  for bundle in AgentMeter_AgentMeter KeyboardShortcuts_KeyboardShortcuts Vortex_Vortex swift-crypto_Crypto; do
    mkdir "${resources}/${bundle}.bundle"
    echo "${bundle}.bundle" >> "${resources}/AgentMeterResourceBundles.txt"
  done
  touch "${macos}/AgentMeter"
  chmod +x "${macos}/AgentMeter"
  for asset in \
    Icon-classic.icns \
    AgentMeterMascot-claude-creature.svg \
    AgentMeterMenuBarIcon.svg \
    ProviderIcon-claude.svg \
    ProviderIcon-codex.svg \
    ProviderIcon-codex-dark.svg \
    ProviderWordmark-claude.svg \
    ProviderWordmark-claude-dark.svg \
    ProviderWordmark-codex.svg \
    ProviderWordmark-codex-dark.svg
  do
    touch "${resources}/${asset}"
  done
  cat > "${contents}/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>AgentMeter</string>
    <key>CFBundleDisplayName</key><string>AgentMeter</string>
    <key>CFBundleIdentifier</key><string>com.zain.agentmeter.menu</string>
    <key>CFBundleExecutable</key><string>AgentMeter</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>AgentMeterAppGroupIdentifier</key><string>group.com.zain.agentmeter</string>
    <key>NSLocalNetworkUsageDescription</key><string>AgentMeter shares your sanitized AI usage snapshot with your paired iPhone and iPad on your local network.</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_agentmeter._tcp</string>
    </array>
    <key>LSEnvironment</key>
    <dict>
        <key>MallocSpaceEfficient</key><string>1</string>
    </dict>
    <key>AgentMeterLocalBuild</key><true/>
</dict>
</plist>
PLIST
  /bin/chmod -R u+rwX "${app}"
  /usr/bin/xattr -cr "${app}"
}

GOOD_APP="${TEMP_DIR}/AgentMeter.app"
make_fixture "${GOOD_APP}"
if "${VERIFIER}" "${GOOD_APP}" >"${TEMP_DIR}/unsigned.out" 2>"${TEMP_DIR}/unsigned.err"; then
  echo "ERROR: Verifier accepted an unsigned app by default." >&2
  exit 1
fi
grep -Fq "codesign strict verification failed" "${TEMP_DIR}/unsigned.err"
export AGENTMETER_SKIP_CODESIGN_VERIFY=1
"${VERIFIER}" "${GOOD_APP}" >/dev/null

WRONG_PATH_APP="${TEMP_DIR}/WrongResourcePath.app"
make_fixture "${WRONG_PATH_APP}"
mv "${WRONG_PATH_APP}/Contents/Resources/Vortex_Vortex.bundle" "${WRONG_PATH_APP}/"
if "${VERIFIER}" "${WRONG_PATH_APP}" >"${TEMP_DIR}/wrong-path.out" 2>"${TEMP_DIR}/wrong-path.err"; then
  echo "ERROR: Verifier accepted a resource bundle at the app root." >&2
  exit 1
fi
grep -Fq "Contents/Resources/Vortex_Vortex.bundle" "${TEMP_DIR}/wrong-path.err"

BAD_ID_APP="${TEMP_DIR}/BadIdentifier.app"
make_fixture "${BAD_ID_APP}"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier com.steipete.codexbar" "${BAD_ID_APP}/Contents/Info.plist"
if "${VERIFIER}" "${BAD_ID_APP}" >"${TEMP_DIR}/bad-id.out" 2>"${TEMP_DIR}/bad-id.err"; then
  echo "ERROR: Verifier accepted upstream bundle identifier." >&2
  exit 1
fi
grep -Fq "CFBundleIdentifier expected" "${TEMP_DIR}/bad-id.err"

BAD_GROUP_APP="${TEMP_DIR}/BadGroup.app"
make_fixture "${BAD_GROUP_APP}"
/usr/libexec/PlistBuddy -c "Set :AgentMeterAppGroupIdentifier TEAMID.com.zain.agentmeter" "${BAD_GROUP_APP}/Contents/Info.plist"
if "${VERIFIER}" "${BAD_GROUP_APP}" >"${TEMP_DIR}/bad-group.out" 2>"${TEMP_DIR}/bad-group.err"; then
  echo "ERROR: Verifier accepted Team-ID style app group." >&2
  exit 1
fi
grep -Fq "AgentMeterAppGroupIdentifier expected" "${TEMP_DIR}/bad-group.err"

BAD_KEY_APP="${TEMP_DIR}/BadKey.app"
make_fixture "${BAD_KEY_APP}"
/usr/libexec/PlistBuddy -c "Add :CodexBuildTimestamp string 2026-06-14T00:00:00Z" "${BAD_KEY_APP}/Contents/Info.plist"
if "${VERIFIER}" "${BAD_KEY_APP}" >"${TEMP_DIR}/bad-key.out" 2>"${TEMP_DIR}/bad-key.err"; then
  echo "ERROR: Verifier accepted upstream build key." >&2
  exit 1
fi
grep -Fq "must not contain upstream key" "${TEMP_DIR}/bad-key.err"

BAD_EXEC_APP="${TEMP_DIR}/BadExecutable.app"
make_fixture "${BAD_EXEC_APP}"
touch "${BAD_EXEC_APP}/Contents/MacOS/CodexBar"
if "${VERIFIER}" "${BAD_EXEC_APP}" >"${TEMP_DIR}/bad-exec.out" 2>"${TEMP_DIR}/bad-exec.err"; then
  echo "ERROR: Verifier accepted CodexBar executable." >&2
  exit 1
fi
grep -Fq "must not contain CodexBar executable" "${TEMP_DIR}/bad-exec.err"

ADHOC_APP="${TEMP_DIR}/AdHoc.app"
make_fixture "${ADHOC_APP}"
cp /usr/bin/true "${TEMP_DIR}/signing-fixture"
/usr/bin/codesign --force --timestamp=none --options runtime --sign - \
  "${TEMP_DIR}/signing-fixture" >"${TEMP_DIR}/adhoc-sign.out" 2>"${TEMP_DIR}/adhoc-sign.err"
cp "${TEMP_DIR}/signing-fixture" "${ADHOC_APP}/Contents/MacOS/AgentMeter"
if "${VERIFIER}" "${ADHOC_APP}" >"${TEMP_DIR}/adhoc-runtime.out" 2>"${TEMP_DIR}/adhoc-runtime.err"; then
  echo "ERROR: Verifier accepted ad-hoc hardened runtime, which prevents Sparkle loading." >&2
  exit 1
fi
grep -Fq "Ad-hoc local app must not enable hardened runtime" "${TEMP_DIR}/adhoc-runtime.err"
cp /usr/bin/true "${TEMP_DIR}/signing-fixture"
/usr/bin/codesign --force --timestamp=none --sign - \
  "${TEMP_DIR}/signing-fixture" >"${TEMP_DIR}/adhoc-resign.out" 2>"${TEMP_DIR}/adhoc-resign.err"
cp "${TEMP_DIR}/signing-fixture" "${ADHOC_APP}/Contents/MacOS/AgentMeter"
"${VERIFIER}" "${ADHOC_APP}" >/dev/null

GUARD_REPO="${TEMP_DIR}/guard-repo"
mkdir -p "${GUARD_REPO}/Scripts" "${GUARD_REPO}/Sources/CodexBar/Resources" \
  "${GUARD_REPO}/.build/release/Sparkle.framework" "${GUARD_REPO}/.agentmeter-artifacts"
cp "${ROOT}/Scripts/"{agentmeter_install_local_artifact.sh,agentmeter_package_local_app.sh,sparkle_signing_paths.sh} \
  "${GUARD_REPO}/Scripts/"
printf '/.build/\n/.agentmeter-artifacts/\n' > "${GUARD_REPO}/.gitignore"
printf 'fixture\n' > "${GUARD_REPO}/Sources/CodexBar/Resources/fixture"
git -C "${GUARD_REPO}" init -q
git -C "${GUARD_REPO}" add .
git -C "${GUARD_REPO}" -c user.name=Fixture -c user.email=fixture@example.invalid \
  -c commit.gpgsign=false -c core.hooksPath=/dev/null commit -qm fixture

expect_rejection() {
  local message="$1"
  shift
  if "$@" >"${TEMP_DIR}/guard.out" 2>"${TEMP_DIR}/guard.err"; then
    echo "ERROR: Expected rejection: ${message}" >&2
    exit 1
  fi
  grep -Fq "${message}" "${TEMP_DIR}/guard.err" || { cat "${TEMP_DIR}/guard.err" >&2; exit 1; }
}

PACKAGE="${GUARD_REPO}/Scripts/agentmeter_package_local_app.sh"
INSTALL="${GUARD_REPO}/Scripts/agentmeter_install_local_artifact.sh"
touch "${GUARD_REPO}/dirty"
expect_rejection "dirty working tree" env AGENTMETER_SKIP_RELEASE_BUILD=1 "${PACKAGE}"
mv "${GUARD_REPO}/dirty" "${TEMP_DIR}/dirty"
mkdir -p "${TEMP_DIR}/fake-bin"
cat > "${TEMP_DIR}/fake-bin/swift" <<'SWIFT'
#!/usr/bin/env bash
[[ "$*" == "build -j 3 --build-system native -c release --product AgentMeter -Xlinker -dead_strip" ]] || exit 2
echo "fixture release build invoked" >&2
exit 1
SWIFT
chmod +x "${TEMP_DIR}/fake-bin/swift"
expect_rejection "fixture release build invoked" env PATH="${TEMP_DIR}/fake-bin:${PATH}" \
  AGENTMETER_SKIP_RELEASE_BUILD=0 "${PACKAGE}"
touch -t 200001010000 "${GUARD_REPO}/.build/release/AgentMeter"
chmod +x "${GUARD_REPO}/.build/release/AgentMeter"
expect_rejection "Release binary is older" env AGENTMETER_SKIP_RELEASE_BUILD=1 "${PACKAGE}"

STALE_APP="${GUARD_REPO}/.agentmeter-artifacts/AgentMeter-release-fixture.app"
mkdir -p "${STALE_APP}/Contents"
cp "${GOOD_APP}/Contents/Info.plist" "${STALE_APP}/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :AgentMeterGitCommit string stale-fixture" "${STALE_APP}/Contents/Info.plist"
expect_rejection "AgentMeterGitCommit (stale-fixture) differs from repo HEAD" \
  env AGENTMETER_ALLOW_STALE_ARTIFACT=0 "${INSTALL}" "${STALE_APP}"
expect_rejection "missing Contents/MacOS/AgentMeter" \
  env AGENTMETER_ALLOW_STALE_ARTIFACT=1 "${INSTALL}" "${STALE_APP}"

echo "AgentMeter local app verifier tests passed."
