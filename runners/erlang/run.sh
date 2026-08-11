#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
[ -f _build/default/lib/bench_erlang/ebin/bench_erlang.beam ] || rebar3 compile >/dev/null 2>&1
exec erl -noshell -pa _build/default/lib/*/ebin -eval "bench_erlang:main([\"$1\"]), init:stop()."
