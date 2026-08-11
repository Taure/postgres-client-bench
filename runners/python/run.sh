#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

# Debian's python3 cannot bootstrap pip into a venv without root, so the
# environment is uv's. `uv sync` is a no-op once .venv matches the lock.
uv sync --quiet
exec .venv/bin/python run.py "$1"
