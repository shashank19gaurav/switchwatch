#!/usr/bin/env bash
# Builds the single app bundle and runs every synthetic suite headlessly.
# No DDC write, HID host change, GUI launch, login registration or TCC change.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

./build.sh
# The sample config is resolved from Bundle.main, so this also works when the
# bundle is run outside the checkout. SWITCHWATCH_ROOT exists only as a
# fallback for standalone swiftc test builds.
"build/SwitchWatch.app/Contents/MacOS/SwitchWatch" --run-tests
