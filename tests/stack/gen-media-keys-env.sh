#!/usr/bin/env bash
# gen-media-keys-env.sh [--read KEY] — this stack's own keys for My Tube and the streaming server.
#
#   TUBE_*     what tube-bff seals YouTube permissions and media links with. compose.local.yaml
#              spells a published sample value for each, good enough to start the service and for
#              nothing else: once a member allows YouTube access, a real Google token is stored
#              under TUBE_GOOGLE_DEK.
#   OWNCAST_*  the stream key and the admin password of the streaming server, whose own defaults
#              are public. Without them it does not start.
#   MATRIX_REGISTRATION_TOKEN  what the BFFs show the Matrix server to create a member's account.
#              Without it the server creates none.
#
# `make stack-up` runs this first.
#
#   (no argument)  add each missing key to the gitignored tests/stack/.env; a key that is there is
#                  never changed (changing the DEK makes every stored YouTube permission unreadable)
#   --read KEY     print the key's value, or nothing
#
# Each value is base64 of 32 random bytes, without padding and without `+` or `/`.
# Guard: tests/stack/test-gen-media-keys-env.sh.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${MEDIA_KEYS_ENV_FILE:-${HERE}/.env}"
# gen-discord-bridge-env.sh keeps its keys the same way: it names them in STACK_KEYS.
KEYS="${STACK_KEYS:-TUBE_GOOGLE_DEK TUBE_GOOGLE_STATE_HMAC_KEY TUBE_MEDIA_KEY OWNCAST_STREAM_KEY OWNCAST_ADMIN_PASSWORD MATRIX_BLOCKS_CLIENT_SECRET MATRIX_REGISTRATION_TOKEN}"

read_key() {
  [ -f "${ENV_FILE}" ] || return 0
  sed -n -E "s/^[[:space:]]*(export[[:space:]]+)?$1[[:space:]]*=[[:space:]]*//p" "${ENV_FILE}" \
    | tail -1 | sed -E -e 's/[[:space:]]+$//' -e "s/^\"(.*)\"\$/\\1/" -e "s/^'(.*)'\$/\\1/"
}

mint() {
  local v=+
  while case "${v}" in *[+/]*) true ;; *) false ;; esac; do
    v="$(head -c 32 /dev/urandom | base64 | tr -d '=\n')"
  done
  [ "${#v}" -eq 43 ] || { echo "gen-media-keys-env.sh: could not make a key" >&2; return 1; }
  printf '%s' "${v}"
}

case "${1:-}" in
  --read)
    case " ${KEYS} " in *" ${2:-} "*) read_key "$2"; exit 0 ;; esac
    echo "gen-media-keys-env.sh: --read takes one of: ${KEYS}" >&2; exit 2 ;;
  --google-app)   # the app members sign in with, or My Tube's own, as written in .env
    case "${2:-}" in ID|SECRET) ;; *) echo "gen-media-keys-env.sh: --google-app takes ID or SECRET" >&2; exit 2 ;; esac
    v="$(read_key "TUBE_GOOGLE_CLIENT_$2")"; printf '%s' "${v:-$(read_key "OAUTH_GOOGLE_CLIENT_$2")}"; exit 0 ;;
  "") ;;
  *) echo "gen-media-keys-env.sh: unknown argument: $1" >&2; exit 2 ;;
esac

umask 077
new=""
for key in ${KEYS}; do
  [ -n "$(read_key "${key}")" ] && continue
  value="$(mint)"
  new="${new}${key}=${value}"$'\n'
done
[ -n "${new}" ] || exit 0
# A last line without a newline must not swallow the first key.
if [ -s "${ENV_FILE}" ] && [ -n "$(tail -c 1 "${ENV_FILE}")" ]; then new=$'\n'"${new}"; fi
printf '%s' "${new}" >> "${ENV_FILE}"
chmod 600 "${ENV_FILE}"
echo "gen-media-keys-env.sh: added this stack's own keys to ${ENV_FILE##*/}"
