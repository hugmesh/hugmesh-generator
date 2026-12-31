#!/hug/busybox sh
# Runs tuwunel and keeps its list of blocked Matrix servers current (compose.real.yaml; the cluster's twin is
# specs/cluster/manifests/tuwunel/instance-block-sync-job.yaml). Every BLOCKS_INTERVAL seconds it reads
#   * the blocks moderators asked for and an admin approved (federation-api), and
#   * the blocks admins set on the console's Federation page (admin-bff),
# writes both into the config file tuwunel reads, and has tuwunel reload it (SIGUSR1: no restart). Then it tells
# admin-bff which of its rules are live. A source that cannot be read keeps its last known list, so an outage
# never lifts a block. The tuwunel image has no shell: busybox comes from the volume /hug (service tuwunel-tools).
# Guard: tests/stack/test-matrix-blocks.sh.
HUG="${MATRIX_BLOCKS_HOME:-/hug}"   # another folder only in the guard
export PATH="$HUG/bin:/usr/bin${MATRIX_BLOCKS_HOME:+:$PATH}"
S="$HUG/state"; CONF="$S/blocks.toml"
OWN="$(echo "${TUWUNEL_SERVER_NAME:-}" | tr A-Z a-z | sed 's/:[0-9]*$//')"
say() { echo "matrix-blocks: $*"; }

# names ANSWER: the "server" values of a JSON list, one per line; fails when it is not a list
names() {
  case "$(tr -d ' \n\r\t' < "$1" | cut -c1)" in "[") ;; *) return 1 ;; esac
  grep -o '"server" *: *"[^"]*"' "$1" | sed 's/^"server" *: *"//; s/"$//' | sort -u; return 0
}
why_not() {  # why a name cannot be blocked; nothing when it can
  n="$(echo "$1" | tr A-Z a-z)"
  if [ "$n" = "$OWN" ]; then echo "this mesh's own server"
  elif [ "${#n}" -gt 253 ] || ! echo "$n" | grep -qE '^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$'
  then echo "not a server name"; fi
}
get() { wget -q -T 15 -O "$2" ${TOKEN:+--header "Authorization: Bearer $TOKEN"} "$1" 2> /dev/null; }

token() {
  TOKEN=""
  [ -n "${BLOCKS_CLIENT_SECRET:-}" ] || return 1
  wget -q -T 15 -O "$S/token" --post-data \
    "grant_type=client_credentials&client_id=${BLOCKS_CLIENT_ID}&client_secret=${BLOCKS_CLIENT_SECRET}" "$BLOCKS_TOKEN_URL" 2> /dev/null
  TOKEN="$(sed -n 's/.*"access_token" *: *"\([^"]*\)".*/\1/p' "$S/token" 2> /dev/null | head -1)"; rm -f "$S/token"
  [ -n "$TOKEN" ]
}

read_source() {  # read_source NAME URL: refresh the list $S/NAME, or keep it
  if get "$2" "$S/answer" && names "$S/answer" > "$S/new"; then mv "$S/new" "$S/$1"; rm -f "$S/$1.down"; return 0; fi
  [ -e "$S/$1.down" ] || say "cannot read the $1 blocks; keeping the last known list ($(wc -l < "$S/$1" 2> /dev/null || echo 0))"
  : > "$S/$1.down"; return 1
}

sync_blocks() {
  # SIGUSR1 ends a tuwunel that is still starting, so wait until it answers
  wget -q -T 5 -O /dev/null "${BLOCKS_SELF_URL:-http://127.0.0.1:8008}/_matrix/client/versions" 2> /dev/null || return 0
  if token; then read_source approved "$BLOCKS_FEDERATION_URL/api/federation/moderation/instance-blocks"
  elif [ ! -e "$S/approved.down" ]; then say "no service sign-in (make stack-seed creates it); keeping the last known approved blocks"; : > "$S/approved.down"; fi
  admin=no; read_source admin "$BLOCKS_ADMIN_URL/bff/internal/federation-policy/matrix" && admin=yes
  : > "$S/good"; applied=""; refused=""
  touch "$S/approved" "$S/admin"
  while read -r d; do
    r="$(why_not "$d")"; [ -z "$r" ] && echo "$d" >> "$S/good" || say "approved block left out: $r"
  done < "$S/approved"
  while read -r d; do
    r="$(why_not "$d")"
    if [ -z "$r" ]; then echo "$d" >> "$S/good"; applied="$applied,\"$d\""
    else refused="$refused,{\"server\":\"$(echo "$d" | tr -d '\\')\",\"reason\":\"$r\"}"; fi
  done < "$S/admin"
  list="$(tr A-Z a-z < "$S/good" | sort -u | sed 's/\./[.]/g; s/.*/"^&$"/' | tr '\n' ',' | sed 's/,$//')"
  printf '[global]\nforbidden_remote_server_names = [%s]\n' "$list" > "$CONF.new"
  if ! cmp -s "$CONF.new" "$CONF"; then
    mv "$CONF.new" "$CONF"; kill -USR1 "$1" || return 1; sleep 2
    say "tuwunel now blocks $(sort -u "$S/good" | wc -l) server(s)"
  fi
  [ "$admin" = yes ] && [ -n "$applied$refused" ] || return 0
  wget -q -T 15 -O /dev/null --header 'Content-Type: application/json' ${TOKEN:+--header "Authorization: Bearer $TOKEN"} \
    --post-data "{\"applied\":[${applied#,}],\"refused\":[${refused#,}]}" \
    "$BLOCKS_ADMIN_URL/bff/internal/federation-policy/matrix/report" 2> /dev/null || say "could not report to admin-bff"
}

mkdir -p "$S"; rm -f "$S"/*.down
[ -s "$CONF" ] || printf '[global]\nforbidden_remote_server_names = []\n' > "$CONF"
export TUWUNEL_CONFIG="$CONF"
# Never open to strangers: no registration token, no registration (tuwunel refuses to start on an empty one).
if [ -z "${TUWUNEL_REGISTRATION_TOKEN:-}" ]; then
  unset TUWUNEL_REGISTRATION_TOKEN; export TUWUNEL_ALLOW_REGISTRATION=false
  say "no registration token (tests/stack/gen-media-keys-env.sh makes one): new members get no Matrix account"
fi
( unset BLOCKS_CLIENT_SECRET; exec tuwunel "$@" ) &
pid=$!
trap 'kill -TERM "$pid"' TERM INT
( trap - TERM INT; while sleep "${BLOCKS_INTERVAL:-60}"; do sync_blocks "$pid"; done ) &
loop=$!
wait "$pid"; rc=$?
while kill -0 "$pid" 2> /dev/null; do wait "$pid"; rc=$?; done
kill "$loop" 2> /dev/null
exit "$rc"
