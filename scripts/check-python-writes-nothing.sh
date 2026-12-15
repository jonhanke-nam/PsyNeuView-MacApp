#!/bin/bash
#
# Using the bundled Python writes nothing into it. (#130)
#
# Copies the staged runtime the way the app is assembled, then does what the
# app does with it: creates a virtual environment and runs that environment's
# python. Any file added or changed in the copy would break the installed app's
# signature. Takes seconds; the release also checks the real app's signature
# after it has really launched.
set -euo pipefail

cd "$(dirname "$0")/.."
RUNTIME="$(ls -d Resources/python-*/ | head -1)"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
cp -R "${RUNTIME%/}" "${WORK}/python"

files() { (cd "${WORK}/python" && find . -type f -print0 | sort -z | xargs -0 shasum); }
files > "${WORK}/before"
"${WORK}/python/bin/python3" -m venv "${WORK}/venv"
"${WORK}/venv/bin/python" -c "import asyncio, email, http.server, multiprocessing, sqlite3, ssl, unittest"
"${WORK}/venv/bin/python" -m pip --version > /dev/null
files > "${WORK}/after"

if ! diff "${WORK}/before" "${WORK}/after" > "${WORK}/diff"; then
    echo "✗ the bundled Python wrote $(grep -c '^>' "${WORK}/diff") files inside itself; inside the app that breaks its signature:" >&2
    grep '^>' "${WORK}/diff" | awk '{print "    " $3}' | sed -n 1,5p >&2
    exit 1
fi
echo "✓ using the bundled Python writes nothing into it"
