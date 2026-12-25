#!/usr/bin/env bash
# Prints extra `swift build` / `swift test` flags needed on a Mac that only has the
# Command Line Tools (no Xcode.app), and prints nothing when Xcode is the active developer dir.
#
# Why: the KeyboardShortcuts dependency uses SwiftUI's #Preview macro. Its compiler plugin
# (PreviewsMacros) ships with Xcode only, so a CLT-only build stops with
# "plugin for module 'PreviewsMacros' not found". We build a tiny stand-in plugin from
# Scripts/PreviewsMacrosStub (once, cached in its .build folder) that expands #Preview to
# nothing, and point the compiler at it.
#
# Usage: swift build $(./Scripts/swiftpm_clt_flags.sh)
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STUB_DIR="${ROOT_DIR}/Scripts/PreviewsMacrosStub"

developer_dir="${DEVELOPER_DIR:-$(xcode-select -p 2>/dev/null || true)}"

# Xcode has a Platforms folder; the Command Line Tools do not.
if [[ -d "${developer_dir}/Platforms/MacOSX.platform" ]]; then
  exit 0
fi

# Build output goes to stderr so stdout only carries the flags.
swift build --package-path "${STUB_DIR}" -c release --product PreviewsMacros >&2
stub_bin="$(swift build --package-path "${STUB_DIR}" -c release --show-bin-path)/PreviewsMacros"

if [[ ! -x "${stub_bin}" ]]; then
  echo "ERROR: PreviewsMacros stub missing at ${stub_bin}" >&2
  exit 1
fi

printf -- '-Xswiftc -load-plugin-executable -Xswiftc %s#PreviewsMacros\n' "${stub_bin}"
