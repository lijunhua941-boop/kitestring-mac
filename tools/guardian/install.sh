#!/bin/bash
set -eu
cd "$(dirname "$0")"
cli=/Applications/Tailscale.app/Contents/MacOS/tailscale
if [ ! -x "$cli" ]; then cli="$(command -v tailscale)"; fi
node --test engine.test.mjs
node setup.mjs "$cli" "${@}"
node guardian.mjs check
node service.mjs install
node guardian.mjs status
