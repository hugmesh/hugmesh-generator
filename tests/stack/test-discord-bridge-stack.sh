#!/usr/bin/env bash
# Guard: DISCORD=1 makes the bridge's keys once, registers it with tuwunel, hands both BFFs its address, and
# changes nothing on a stack without it or on one whose bridge was registered by hand.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; ROOT="$(cd "${HERE}/../.." && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "${tmp}"' EXIT
gen="${HERE}/gen-discord-bridge-env.sh"; fail=0
unset DISCORD DISCORD_BOT_TOKEN DISCORD_BOT_TOKEN_FILE DISCORD_BRIDGE_AS_TOKEN DISCORD_BRIDGE_HS_TOKEN DISCORD_BRIDGE_ADMIN_TOKEN DISCORD_BRIDGE_BASE_URL SOCIAL
export MEDIA_KEYS_ENV_FILE="${tmp}/.env"
check() { if eval "$2"; then echo "ok: $1"; else echo "FAIL: $1"; fail=1; fi; }
printf ' bot-token-value\n' > "${tmp}/tok"

check "no Matrix chat is refused" "! DISCORD_BOT_TOKEN_FILE='${tmp}/tok' bash '${gen}' 2>/dev/null"
check "no bot token is refused" "! SOCIAL=1 bash '${gen}' 2>/dev/null"
check "a missing token file is refused" "! SOCIAL=1 DISCORD_BOT_TOKEN_FILE='${tmp}/none' bash '${gen}' 2>/dev/null"
check "a refusal writes no keys" "[ ! -e '${tmp}/.env' ]"
SOCIAL=1 DISCORD_BOT_TOKEN_FILE="${tmp}/tok" bash "${gen}" > "${tmp}/out" 2>&1
check "three different keys are added" "[ \$(grep -E '^DISCORD_BRIDGE_(AS|HS|ADMIN)_TOKEN=.{43}\$' '${tmp}/.env' | cut -d= -f2 | sort -u | wc -l) -eq 3 ]"
check "the bot token is not copied into .env, and no value is printed" \
  "! grep -q bot-token-value '${tmp}/.env' '${tmp}/out' && ! grep -qF \"\$(bash '${gen}' --read DISCORD_BRIDGE_AS_TOKEN)\" '${tmp}/out'"
before="$(cat "${tmp}/.env")"; SOCIAL=1 DISCORD_BOT_TOKEN_FILE="${tmp}/tok" bash "${gen}" > /dev/null
check "a second run changes nothing" "[ \"\$(cat '${tmp}/.env')\" = \"\${before}\" ]"
check "the bot token is read from its file, trimmed" "[ \"\$(DISCORD_BOT_TOKEN_FILE='${tmp}/tok' bash '${gen}' --read DISCORD_BOT_TOKEN)\" = bot-token-value ]"

up() { env "$@" make -n -C "${ROOT}" --no-print-directory stack-up DOMAIN=x.test 2>/dev/null; }
up SOCIAL=1 > "${tmp}/plain"; up SOCIAL=1 DISCORD=1 DISCORD_BOT_TOKEN_FILE="${tmp}/tok" > "${tmp}/on"
up SOCIAL=1 DISCORD=1 DISCORD_BOT_TOKEN=x DISCORD_BRIDGE_AS_TOKEN=y > "${tmp}/byhand"
check "a stack without DISCORD=1 never sees any of it" "! grep -qE 'compose.discord.yaml|gen-discord-bridge-env|--profile discord' '${tmp}/plain'"
check "DISCORD=1 adds the registration to build and up" "[ \$(grep -c -- '-f tests/stack/compose.discord.yaml .*--profile discord' '${tmp}/on') -eq 2 ]"
check "DISCORD=1 checks and makes the keys before compose" "awk '/gen-discord-bridge-env.sh\$/{k=NR} /compose.discord.yaml/&&!c{c=NR} END{exit !(k && k<c)}' '${tmp}/on'"
check "a bridge registered by hand is not registered again" "grep -q -- '--profile discord' '${tmp}/byhand' && ! grep -q 'compose.discord.yaml' '${tmp}/byhand'"

if docker compose version > /dev/null 2>&1; then
  keys="$(sed 's/=.*//' "${HERE}/stack-db-passwords.tsv" 2>/dev/null | awk '!/^#/{print $1}')"
  for k in ${keys} $(grep -ohE '\$\{[A-Z0-9_]+:\?' "${HERE}"/compose*.yaml | tr -d '${:?' | sort -u); do export "${k}=x"; done
  export DISCORD_BRIDGE_AS_TOKEN='as$token' DISCORD_BRIDGE_HS_TOKEN=hs DISCORD_BRIDGE_ADMIN_TOKEN=adm DISCORD_BRIDGE_BASE_URL=http://b DISCORD_BOT_TOKEN=bot
  docker compose -f "${HERE}/compose.local.yaml" -f "${HERE}/compose.discord.yaml" --profile social --profile discord config --no-env-resolution --format json tuwunel hugmesh-discord-bridge hugmesh-mod-bff-api hugmesh-admin-bff-api > "${tmp}/c.json" 2> "${tmp}/c.err" || cat "${tmp}/c.err"
  check "compose gives tuwunel the registration and both BFFs the bridge" "python3 -I - '${tmp}/c.json' <<'P'
import json,sys
c=json.load(open(sys.argv[1])); s=c['services']; r=c['configs']['discord_bridge_registration']['content'].replace('\$\$','\$')
assert s['tuwunel']['environment']['TUWUNEL_APPSERVICE_DIR']=='/etc/tuwunel-appservices'
assert s['tuwunel']['configs'][0]['target'].startswith('/etc/tuwunel-appservices/')
assert 'as_token: \"as\$token\"' in r and 'hs_token: \"hs\"' in r and 'id: hugmesh-discord-bridge-mesh' in r
assert 'regex: \"@discord_[0-9]+:.*\"' in r, 'people on Discord have no Matrix users'
assert s['hugmesh-discord-bridge']['environment']['BRIDGE_DISCORD_TOKEN']=='bot'
for b in ('hugmesh-mod-bff-api','hugmesh-admin-bff-api'):
    e=s[b]['environment']; assert (e['DISCORD_BRIDGE_BASE_URL'],e['DISCORD_BRIDGE_ADMIN_TOKEN'])==('http://b','adm'),b
P"
else
  echo "skip: no docker compose here"
fi
exit "${fail}"
