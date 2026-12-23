#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
# Do not put credentials in arguments, files, environment variables or logs.
if [[ -t 0 ]]; then
  IFS= read -rs -p 'Discord bot token (hidden): ' token
  printf '\n'
  printf '%s\n' "$token" | "${STUDIO_NODE:-node}" bot.mjs
else
  exec "${STUDIO_NODE:-node}" bot.mjs
fi
