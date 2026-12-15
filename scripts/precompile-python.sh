#!/bin/bash
#
# Compile every Python file of the bundled runtime before the app is signed, so
# running it never writes inside the app. (#130)
#
# Python keeps compiled files beside its sources, in __pycache__, and writes
# the ones it finds missing or out of date. Inside a signed app that breaks the
# seal: macOS then reports "a sealed resource is missing or invalid". Until
# 0.6.21 each first launch wrote or rewrote over 200 of them.
#
# "unchecked-hash" compiled files are used as they are: Python doesn't compare
# them with their source, so copying the app (which changes the sources' dates)
# never makes them stale. This covers everything that uses the runtime, in
# whatever environment: the app's setup, the server and its workers, the
# virtual environment's own python, and a tool started from outside the app.
#
# Usage: ./scripts/precompile-python.sh <runtime folder>
set -euo pipefail

RUNTIME="${1:?usage: precompile-python.sh <runtime folder>}"
cd "$RUNTIME"

# -B: this run must not write its own, checked, compiled files first.
# -f: replace the few the download carries, which are the checked kind.
./bin/python3 -B -m compileall -q -f -j 0 --invalidation-mode unchecked-hash lib

./bin/python3 -B - <<'PY'
import importlib.util, pathlib, sys
missing, checked = [], []
for source in pathlib.Path("lib").rglob("*.py"):
    compiled = pathlib.Path(importlib.util.cache_from_source(str(source)))
    if not compiled.exists():
        missing.append(str(source))
    elif compiled.read_bytes()[4:8] != b"\x01\0\0\0":
        checked.append(str(source))
if missing or checked:
    sys.exit(f"Python would still write inside the app: {len(missing)} files not compiled, "
             f"{len(checked)} that it checks, e.g. {(missing + checked)[:3]}")
print("  ✓ every Python file of the runtime is compiled")
PY
