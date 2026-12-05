#!/usr/bin/env bash
set -euo pipefail

# SwiftPM native builds look beside the executable or at an absolute build path.
# Add the signed app's Resources directory before the regular development paths.
for argument in "$@"; do
  [[ "${argument}" == @*/sources && -f "${argument#@}" ]] || continue
  while IFS= read -r source || [[ -n "${source}" ]]; do
    [[ "${source}" == */DerivedSources/resource_bundle_accessor.swift ]] || continue
    if ! grep -Fq 'let resourceBundle =' "${source}"; then
      /usr/bin/perl -pi -e '
        if (/let mainPath = Bundle\.main\.bundleURL\.appendingPathComponent\(("[^"]+\.bundle")\)\.path/) {
          $_ .= "        let resourceBundle = Bundle.main.resourceURL.flatMap { Bundle(url: \$0.appendingPathComponent($1)) }\n";
        }
        s/let preferredBundle = Bundle\(path: mainPath\)/let preferredBundle = resourceBundle ?? Bundle(path: mainPath)/;
      ' "${source}"
    fi
  done < "${argument#@}"
done
exec "${AGENTMETER_REAL_SWIFTC:?}" "$@"
