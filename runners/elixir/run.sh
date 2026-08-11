#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

# The orchestrator spawns a runner without a login shell, so a version manager
# that works by shims in an interactive PATH is not there. Fall back to asking
# mise for the toolchain .tool-versions pins.
if command -v mix >/dev/null 2>&1; then
  MIX=(mix)
else
  MIX=(mise exec -- mix)
fi

if [ ! -x ./bench_elixir ]; then
  "${MIX[@]}" deps.get >/dev/null
  "${MIX[@]}" escript.build >/dev/null
fi
exec ./bench_elixir
