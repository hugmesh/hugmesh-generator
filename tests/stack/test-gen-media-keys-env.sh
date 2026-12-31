#!/usr/bin/env bash
# Guard for gen-media-keys-env.sh and its wiring: every stack gets its own media keys, once, and Google's
# app id reaches tube-bff only together with them.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; ROOT="$(cd "${HERE}/../.." && pwd)"
gen="${HERE}/gen-media-keys-env.sh"; fail=0
check() { if eval "$2"; then echo "ok: $1"; else echo "FAIL: $1"; fail=1; fi; }
tmp="$(mktemp -d)"; trap 'rm -rf "${tmp}"' EXIT
export MEDIA_KEYS_ENV_FILE="${tmp}/.env"
printf 'KEEP=me' > "${tmp}/.env"
bash "${gen}" > "${tmp}/out"
first="$(cat "${tmp}/.env")"
check "the operator's own line survives, on its own line" "grep -qx 'KEEP=me' '${tmp}/.env'"
check "five keys are added" "[ \$(grep -cE '^(TUBE_(GOOGLE_DEK|GOOGLE_STATE_HMAC_KEY|MEDIA_KEY)|OWNCAST_(STREAM_KEY|ADMIN_PASSWORD))=' '${tmp}/.env') -eq 5 ]"
check "the file is private" "[ \"\$(stat -c %a '${tmp}/.env')\" = 600 ]"
dek="$(bash "${gen}" --read TUBE_GOOGLE_DEK)"
check "a key is 32 bytes" "[ \$(printf '%s=' '${dek}' | base64 -d | wc -c) -eq 32 ]"
check "keys differ from each other" "[ \$(grep -E '^(TUBE|OWNCAST)_' '${tmp}/.env' | cut -d= -f2 | sort -u | wc -l) -eq 5 ]"
check "no value is printed" "! grep -qF '${dek}' '${tmp}/out'"
bash "${gen}" > /dev/null
check "a second run changes nothing" "[ \"\$(cat '${tmp}/.env')\" = \"\${first}\" ]"
check "an unknown key is refused" "! bash '${gen}' --read OTHER 2> /dev/null"

line="$(make -s -C "${ROOT}" --no-print-directory --eval 'show-media-env: ; $(info $(value STACK_MEDIA_ENV))' show-media-env 2> /dev/null)"
check "make passes the keys and the app id together" \
  "case \"\${line}\" in *gen-media-keys-env.sh*OAUTH_GOOGLE_CLIENT_ID*) true ;; *) false ;; esac"
printf 'OAUTH_GOOGLE_CLIENT_ID=sign-in-app\n' >> "${tmp}/.env"
check "a Google app written in .env survives a restart" "[ \"\$(bash '${gen}' --google-app ID)\" = sign-in-app ]"
printf 'TUBE_GOOGLE_CLIENT_ID=own-app\n' >> "${tmp}/.env"
check "My Tube's own app wins over the sign-in one" "[ \"\$(bash '${gen}' --google-app ID)\" = own-app ]"
check "stack-up makes the keys first" "grep -qE '^stack-up:.*stack-media-env' '${ROOT}/Makefile'"
check "compose alone never takes the sign-in app without the keys" \
  "! grep -E 'TUBE_GOOGLE_CLIENT_(ID|SECRET):.*OAUTH' '${HERE}/compose.local.yaml'"
check "the streaming server gets the stack's key, never the published one" \
  "[ \$(grep -c 'OWNCAST_STREAM_KEY: \${OWNCAST_STREAM_KEY:-}\$' '${HERE}/compose.local.yaml') -eq 2 ]"
check "the converter does not start without a key" "! OWNCAST_STREAM_KEY= sh '${HERE}/../../specs/cluster/manifests/owncast/owncast-ingest.sh' 2> /dev/null"
check "a playlist posing as a recording cannot open files or addresses" \
  "grep -q -- '-protocol_whitelist http,tcp -format_whitelist matroska,webm,mov,mp4 -listen' '${HERE}/../../specs/cluster/manifests/owncast/owncast-ingest.sh'"
check "viewers reach the stream before the page's own route takes the path" \
  "awk '/id: owncast-hls/{h=NR} /id: owncast-ui/{u=NR} END{exit !(h && h<u)}' '${HERE}/gateway-routes/fe/application-routes.yml'"
check "the Matrix server gets this stack's own registration token, and no published secret" \
  "grep -qF 'TUWUNEL_REGISTRATION_TOKEN: \${MATRIX_REGISTRATION_TOKEN:-}' '${HERE}/compose.real.yaml' && ! grep -qE '^ +TUWUNEL_(YES_I_AM|REGISTRATION_SHARED_SECRET)' '${HERE}/compose.real.yaml'"
check "both BFFs and make pass the same registration token" \
  "[ \$(grep -cE '^ +(APP_HS_TOKEN_)?MATRIX_REGISTRATION_TOKEN: [$][{]MATRIX_REGISTRATION_TOKEN:-[}]' '${HERE}/compose.local.yaml') -eq 2 ] && grep -q '^STACK_MEDIA_KEYS .*MATRIX_REGISTRATION_TOKEN' '${ROOT}/Makefile'"
check "the token is made here and on Windows" "[ -n \"\$(bash '${gen}' --read MATRIX_REGISTRATION_TOKEN)\" ] && grep -q \"'MATRIX_REGISTRATION_TOKEN')\" '${ROOT}/scripts/stack-up.ps1'"
exit "${fail}"
