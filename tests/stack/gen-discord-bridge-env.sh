#!/usr/bin/env bash
# gen-discord-bridge-env.sh [--read KEY]: the Discord bridge's own keys on this stack (DISCORD=1).
#   (no argument)  check the bot token, then add each missing key to the gitignored tests/stack/.env
#   --read KEY     print a key, or nothing. DISCORD_BOT_TOKEN comes from the file DISCORD_BOT_TOKEN_FILE names.
# `make stack-up DISCORD=1` runs this first. Nothing here prints a value except --read.
# Guard: tests/stack/test-discord-bridge-stack.sh.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export STACK_KEYS="DISCORD_BRIDGE_AS_TOKEN DISCORD_BRIDGE_HS_TOKEN DISCORD_BRIDGE_ADMIN_TOKEN"
case "${1:-}" in
  "") ;;
  --read)
    if [ "${2:-}" = DISCORD_BOT_TOKEN ]; then
      [ ! -r "${DISCORD_BOT_TOKEN_FILE:-}" ] || tr -d '[:space:]' < "${DISCORD_BOT_TOKEN_FILE}"
      exit 0
    fi
    exec bash "${HERE}/gen-media-keys-env.sh" "$@" ;;
  *) echo "gen-discord-bridge-env.sh: unknown argument: $1" >&2; exit 2 ;;
esac
if [ -z "${SOCIAL:-}" ]; then
  echo "DISCORD=1 needs SOCIAL=1: the bridge links Discord to the mesh's Matrix chat." >&2; exit 1
fi
if [ -z "${DISCORD_BOT_TOKEN:-}" ] && [ -z "$(bash "$0" --read DISCORD_BOT_TOKEN)" ]; then
  echo "DISCORD=1 needs a Discord bot token: put it in a file and set DISCORD_BOT_TOKEN_FILE to its path" >&2
  echo "(or set DISCORD_BOT_TOKEN). docs/DISCORD-BRIDGE.md says where to get one." >&2; exit 1
fi
exec bash "${HERE}/gen-media-keys-env.sh"
