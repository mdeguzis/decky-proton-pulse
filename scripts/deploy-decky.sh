#!/usr/bin/env bash
# Install on the device through Decky Loader's own installer (no sudo, no
# rsync into the root-owned plugins dir). See scripts/decky_install.py.
#
#   scripts/deploy-decky.sh <user@host>            package this build and install it
#   URL=<zip url> scripts/deploy-decky.sh <host>   install a published zip instead
#   FORCE=1 ...                                    install even while a game runs
set -euo pipefail

HOST="${1:?usage: deploy-decky.sh <user@host>}"
FORCE_ARG=()
[[ -n "${FORCE:-}" ]] && FORCE_ARG=(--force)

if [[ -n "${URL:-}" ]]; then
  exec uv run python scripts/decky_install.py --host "$HOST" --url "$URL" "${FORCE_ARG[@]}"
fi

# Package the build without publishing anything (dist/ is already built).
bash scripts/deploy.sh --skip-build >/dev/null
ZIP="$(ls -t decky-proton-pulse-v*.zip | head -1)"
COMMIT="$(cat .build-commit)"
uv run python scripts/decky_install.py --host "$HOST" --zip "$ZIP" --expect-commit "$COMMIT" "${FORCE_ARG[@]}"
rm -f "$ZIP"
