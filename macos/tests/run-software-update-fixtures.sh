#!/bin/bash
# Versioned release metadata, bounded package validation, preferences, and safe install handoff.
# The fixture only writes a temporary cache and uses injected services; no DB/model/network.
set -euo pipefail
TASK_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
. "$TASK_ROOT/scripts/require_actions.sh"
TASK_FIXTURE_OUTPUT="${KANPILOT_UPDATE_FIXTURE_OUTPUT:-}"
if [ -n "$TASK_FIXTURE_OUTPUT" ]; then
  case "$TASK_FIXTURE_OUTPUT" in
    /*) ;;
    *) printf '%s\n' 'KANPILOT_UPDATE_FIXTURE_OUTPUT must be an absolute directory' >&2; exit 1 ;;
  esac
fi
# The version grammar, ordering and update rule are shared with the Python tools and the Android client.
KANPILOT_UPDATE_VECTORS="$TASK_ROOT/scripts/tests/fixtures/update-version-vectors.json"
[ -f "$KANPILOT_UPDATE_VECTORS" ] || { printf '%s\n' "missing shared version vectors: $KANPILOT_UPDATE_VECTORS" >&2; exit 1; }
export KANPILOT_UPDATE_VECTORS
# The static update index fixture is shared with the Python feed tests; the fixture reads it by absolute path.
KANPILOT_UPDATE_FEED="$TASK_ROOT/scripts/tests/fixtures/update-feed-v1.json"
[ -f "$KANPILOT_UPDATE_FEED" ] || { printf '%s\n' "missing shared update feed fixture: $KANPILOT_UPDATE_FEED" >&2; exit 1; }
export KANPILOT_UPDATE_FEED
TASK_FIXTURE="$(mktemp -d "${TMPDIR:-/tmp}/kp-software-update.XXXXXX")"
trap 'rm -rf "$TASK_FIXTURE"' EXIT
swiftc -target "$(uname -m)-apple-macos14" -parse-as-library \
  "$TASK_ROOT/macos/KaneoPilot/Core/CoreLocator.swift" \
  "$TASK_ROOT/macos/KaneoPilot/Core/SoftwareUpdate.swift" \
  "$TASK_ROOT/macos/KaneoPilot/Core/SoftwareUpdateManager.swift" \
  "$TASK_ROOT/macos/tests/software_update_main.swift" \
  -o "$TASK_FIXTURE/fixture"
"$TASK_FIXTURE/fixture"
if [ -n "$TASK_FIXTURE_OUTPUT" ]; then
  mkdir -p "$TASK_FIXTURE_OUTPUT"
  cp -p "$TASK_FIXTURE/fixture" "$TASK_FIXTURE_OUTPUT/software-update-fixture"
  hash_file() { shasum -a 256 "$1" | awk '{print $1}'; }
  source_sha="$(git -C "$TASK_ROOT" rev-parse HEAD)"
  executable_sha="$(hash_file "$TASK_FIXTURE_OUTPUT/software-update-fixture")"
  cat > "$TASK_FIXTURE_OUTPUT/software-update-fixture-source.json" <<EOF
{
  "source_sha": "$source_sha",
  "run_id": "${GITHUB_RUN_ID:-}",
  "run_attempt": "${GITHUB_RUN_ATTEMPT:-}",
  "executable_sha256": "$executable_sha",
  "inputs": {
    "update-version-vectors.json": "$(hash_file "$KANPILOT_UPDATE_VECTORS")",
    "update-feed-v1.json": "$(hash_file "$KANPILOT_UPDATE_FEED")"
  }
}
EOF
fi
