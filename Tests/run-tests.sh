#!/usr/bin/env bash
# Builds the single app bundle and runs every synthetic suite headlessly.
# No DDC write, HID host change, GUI launch, login registration or TCC change.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

./build.sh
DESK_HANDOFF_ROOT="$ROOT" "build/Desk Handoff.app/Contents/MacOS/DeskHandoff" --run-tests
