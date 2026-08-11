#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

# The orchestrator spawns a runner without a login shell, so a version manager
# that works by shims in an interactive PATH is not there. Fall back to asking
# mise for the toolchain .tool-versions pins.
if command -v go >/dev/null 2>&1; then
  GO=(go)
else
  GO=(mise exec -- go)
fi

[ -x ./bench ] || "${GO[@]}" build -o bench . >/dev/null
exec ./bench
