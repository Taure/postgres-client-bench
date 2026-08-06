#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
[ -d _build/default/lib/minato ] || rebar3 compile >/dev/null 2>&1
exec erl -noshell -pa _build/default/checkouts/*/ebin -pa _build/default/lib/*/ebin -eval "bench_erlang:main([\"$1\"]), init:stop()."
