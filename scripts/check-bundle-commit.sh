#!/bin/bash
#
# The staged PsyNeuView must record the commit it was built from
# (jonhanke-nam/PsyNeuView#854), and it must be the commit its tag names.
#
# The bundled copy has no git history, so PsyNeuView's About can say which
# commit it runs only from what fetch-psyneuview.sh writes: `commit=` in
# BUNDLED_VERSION, and the same commit handed to the page build. Without
# this check a broken lookup ships "Server commit: unknown" again.
#
# Usage: scripts/check-bundle-commit.sh   (after `make psyneuview-bundle`)
set -euo pipefail

cd "$(dirname "$0")/.."
source scripts/psyneuview-pin.conf

ARCHIVE="Resources/psyneuview-${PSYNEUVIEW_VERSION}.tar.gz"
[ -f "${ARCHIVE}" ] || { echo "✗ no ${ARCHIVE}: run make psyneuview-bundle first"; exit 1; }

stamp="$(tar -xzOf "${ARCHIVE}" "psyneuview-${PSYNEUVIEW_VERSION}/BUNDLED_VERSION")"
recorded="$(printf '%s\n' "${stamp}" | sed -n 's/^commit=//p' | head -1)"
if ! [[ "${recorded}" =~ ^[0-9a-f]{7,40}$ ]]; then
  echo "✗ BUNDLED_VERSION records no commit (commit='${recorded}'); About would say 'Server commit: unknown'."
  exit 1
fi

# What the tag names, from GitHub. Skipped (with a notice) when GitHub can't
# be asked; the recorded commit is still checked above.
AUTH=()
[ -n "${GH_TOKEN:-}" ] && AUTH=(-H "Authorization: Bearer ${GH_TOKEN}")
expected="$(curl -fsSL "${AUTH[@]+"${AUTH[@]}"}" \
    "https://api.github.com/repos/${PSYNEUVIEW_REPO}/commits/${PSYNEUVIEW_REF}" 2>/dev/null \
    | python3 -c 'import json, sys; print(json.load(sys.stdin)["sha"])' 2>/dev/null || true)"
if [ -z "${expected}" ]; then
  echo "::notice::couldn't ask GitHub which commit ${PSYNEUVIEW_REF} is; recorded ${recorded}"
elif [[ "${expected}" != "${recorded}"* ]]; then
  echo "✗ BUNDLED_VERSION records ${recorded}, but ${PSYNEUVIEW_REF} is ${expected}"
  exit 1
fi
echo "✓ bundled PsyNeuView ${PSYNEUVIEW_VERSION} records commit ${recorded}"
