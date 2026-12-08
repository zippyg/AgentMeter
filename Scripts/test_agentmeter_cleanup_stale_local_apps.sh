#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_ROOT="$(mktemp -d "${TMPDIR:?}/agentmeter-cleanup-test.XXXXXX")"
ARTIFACTS="${TEST_ROOT}/.agentmeter-artifacts"
APP="${ARTIFACTS}/AgentMeter-test.app"
mkdir -p "${TEST_ROOT}/Scripts" "${APP}/Contents" "${APP}.dSYM"
printf 'app payload\n' > "${APP}/Contents/fixture"
printf 'debug symbols\n' > "${APP}.dSYM/fixture"

# Exercise the real archive and manifest writes without changing LaunchServices on the host.
sed 's#^LSREGISTER=.*#LSREGISTER=/usr/bin/true#' \
  "${ROOT_DIR}/Scripts/agentmeter_cleanup_stale_local_apps.sh" > "${TEST_ROOT}/Scripts/cleanup.sh"
grep -Fxq 'LSREGISTER=/usr/bin/true' "${TEST_ROOT}/Scripts/cleanup.sh"
bash "${TEST_ROOT}/Scripts/cleanup.sh" > /dev/null
test -d "${APP}"
test -d "${APP}.dSYM"
test ! -e "${ARTIFACTS}/archived-app-bundles"

bash "${TEST_ROOT}/Scripts/cleanup.sh" --apply > /dev/null
archives=("${ARTIFACTS}"/archived-app-bundles/*)
test "${#archives[@]}" -eq 1
archive="${archives[0]}"
test "$(/usr/bin/unzip -p "${archive}/AgentMeter-test-bundle.zip" AgentMeter-test.app/Contents/fixture)" = 'app payload'
test "$(/usr/bin/unzip -p "${archive}/AgentMeter-test-bundle-dSYM.zip" AgentMeter-test.app.dSYM/fixture)" = 'debug symbols'
grep -Fq "${archive}/AgentMeter-test-bundle-dSYM.zip" "${archive}/manifest.tsv"
test ! -e "${APP}"
test ! -e "${APP}.dSYM"
echo "AgentMeter cleanup archived the app and its symbols."
