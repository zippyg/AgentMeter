#!/usr/bin/env bash
# Checks Scripts/swiftpm_clt_flags.sh: no flags with Xcode, plugin flags with the
# Command Line Tools. The CLT case builds the stub plugin on first run.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT="${ROOT}/Scripts/swiftpm_clt_flags.sh"
TEMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/agentmeter-clt-flags.XXXXXX")
trap 'rm -rf "${TEMP_DIR}"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# A developer dir with a macOS platform folder looks like Xcode, so no flags.
fake_xcode="${TEMP_DIR}/Xcode.app/Contents/Developer"
mkdir -p "${fake_xcode}/Platforms/MacOSX.platform"
output="$(DEVELOPER_DIR="${fake_xcode}" "${SCRIPT}" 2>/dev/null)"
[[ -z "${output}" ]] || fail "expected no flags for Xcode, got: ${output}"

# The real CLT developer dir, when present, gets the stub plugin flags.
clt_dir="/Library/Developer/CommandLineTools"
if [[ -d "${clt_dir}" ]]; then
  output="$(DEVELOPER_DIR="${clt_dir}" "${SCRIPT}" 2>/dev/null)"
  [[ "${output}" == "-Xswiftc -load-plugin-executable -Xswiftc "*"/PreviewsMacros#PreviewsMacros" ]] \
    || fail "unexpected CLT flags: ${output}"
  plugin="${output#-Xswiftc -load-plugin-executable -Xswiftc }"
  plugin="${plugin%#PreviewsMacros}"
  [[ -x "${plugin}" ]] || fail "stub plugin not executable at ${plugin}"
else
  echo "SKIP: ${clt_dir} not found, CLT case not checked"
fi

echo "OK: swiftpm_clt_flags.sh"
