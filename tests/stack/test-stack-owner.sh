#!/usr/bin/env bash
# test-stack-owner.sh: which tree may drive the shared local compose project, what
# `stack-clean` sweeps that compose cannot see, and the one-service data reset.
# Suites covered: stack-owner.sh, stack-strays.sh, stack-reset-volume.sh and the
# Makefile wiring. Offline: docker and compose are stubs, state lives in a temp dir.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; REPO="$(cd "${HERE}/../.." && pwd)"
W="$(mktemp -d "${TMPDIR:-/tmp}/test-stack-owner.XXXXXX")"; trap 'rm -rf "${W}"' EXIT
pass=0; fail=0
ok()  { pass=$((pass + 1)); echo "  ok   $*"; }
bad() { fail=$((fail + 1)); echo "  FAIL $*"; }
want() { # want <rc> <text or -> <label>: checks the last run
  if [ "${rc}" = "$1" ] && { [ "$2" = - ] || [[ "${out}" == *"$2"* ]]; }; then ok "$3"
  else bad "$3 (rc=${rc}, wanted $1 and '$2'): ${out:0:300}"; fi; }

# docker stub: rows come from files, every removal is logged.
cat > "${W}/docker" <<'EOF'
#!/usr/bin/env bash
[ ! -e "${D}/down" ] || { echo "Cannot connect to the Docker daemon" >&2; exit 1; }
a="$*"
case "$1 $2" in
  "ps -a")
    case "${a}" in
      *"volume="*) cat "${D}/users" 2>/dev/null ;;
      *"compose.service="*) cat "${D}/ids" 2>/dev/null ;;
      *".Names"*) cat "${D}/strays" 2>/dev/null ;;
      *) cat "${D}/ctrs" 2>/dev/null ;;
    esac ;;
  "volume ls") cat "${D}/vols" 2>/dev/null ;;
  "volume rm"|"rm -f") echo "${a}" >> "${D}/log" ;;
  "inspect -f") case "${a}" in *Mounts*) cat "${D}/mounts" 2>/dev/null ;; *) echo /other ;; esac ;;
  *) exit 99 ;;
esac
exit 0
EOF
printf '#!/usr/bin/env bash\necho "compose $*" >> "${D}/log"\n' > "${W}/compose"
chmod +x "${W}/docker" "${W}/compose"
export D="${W}/d" DOCKER="${W}/docker"
mkdir -p "${W}/mine/tests/stack" "${W}/theirs/tests/stack"
reset() { rm -rf "${D}" "${W}/state"; mkdir -p "${D}"; }
own() { out="$(env STACK_OWNER_TREE="${W}/mine" STACK_OWNER_STATE_DIR="${W}/state" "${E[@]}" bash "${HERE}/stack-owner.sh" "$@" 2>&1)"; rc=$?; }
ctr() { printf '%s/tests/stack\x1f%s\x1f%s\x1fcompose.local.yaml\n' "$1" "$2" "$3" >> "${D}/ctrs"; }
E=(A=1)

echo "-- ownership"
reset; own check up; want 0 - "an empty project is free to use"
ctr "${W}/mine" 1 casdoor; own check up; want 0 - "the owning tree is allowed"
reset; ctr "${W}/theirs" 1 casdoor; own check up; want 3 "${W}/theirs" "another tree's live containers refuse, naming that tree"
E=(STACK_ADOPT_FOREIGN=1); own check up; want 0 WARNING "STACK_ADOPT_FOREIGN=1 takes over, with a warning"; E=(A=1)
reset; ctr "${W}/theirs" "" casdoor; own check up; want 0 - "a stray container (no container-number) does not make its tree the owner"
reset; own record; echo hugmesh-local_pg > "${D}/vols"; own check up; want 0 - "a halted stack is still its recorded owner's"
sed -i "s#^tree=.*#tree=${W}/theirs#" "${W}/state/hugmesh-local"; own check up; want 3 "${W}/theirs" "a halted stack's data refuses another tree"
own forget; own check up; want 0 - "forget releases it"
reset; own record; own check up; [ ! -e "${W}/state/hugmesh-local" ] && ok "a record with no data left is dropped" || bad "stale record kept"
reset; touch "${D}/down"; own check up; want 1 "docker could not list" "docker down is a failure, never 'nobody owns it'"
reset; E=(HUGMESH_AGENT=1); own check up; want 3 HUGMESH_AGENT "HUGMESH_AGENT=1 is refused on hugmesh-local"
E=(HUGMESH_AGENT=1 COMPOSE_PROJECT_NAME=hugmesh-agent-x); own check up; want 0 - "HUGMESH_AGENT=1 may run its own project"; E=(A=1)
git init -q "${W}/repo" && git -C "${W}/repo" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -q --allow-empty -m x && git -C "${W}/repo" worktree add -q "${W}/wt" 2>/dev/null
E=(STACK_OWNER_TREE="${W}/wt"); own check up; want 0 - "a linked worktree is not refused for being one"; E=(A=1)

# the stubs hand back the scripts' own separator: hold the real --format strings to it
for f in stack-owner.sh stack-strays.sh; do
  [ "$(grep -c -- '--format.*SEP' "${HERE}/$f")" -ge 1 ] && ! grep -q "IFS=\$'.t' read" "${HERE}/$f" && ok "$f asks docker for the separator it reads" || bad "$f: --format and read disagree"
done

echo "-- strays"
stray() { out="$(STACK_STRAYS_COMPOSE_DIR="${W}/c" bash "${HERE}/stack-strays.sh" "$@" 2>&1)"; rc=$?; }
mkdir -p "${W}/c"; printf 'services: {}\nvolumes:\n  pg:\n  casdoor-db: {}\nnetworks: {}\n' > "${W}/c/compose.local.yaml"
reset; printf 'c1\x1fstray-one\x1f\x1f\x1ffe\x1fUp\nc2\x1fmember\x1f1\x1fFalse\x1ffe\x1fUp\n' > "${D}/strays"
printf 'hugmesh-local_pg\x1fpg\nhugmesh-local_synapse\x1fsynapse\n' > "${D}/vols"
stray --list; want 0 stray-one "--list names the stray container"
[[ "${out}" == *synapse* && "${out}" != *member* && "${out}" != *_pg* ]] && ok "--list names only the undeclared volume and the stray" || bad "--list: ${out}"
[ ! -e "${D}/log" ] && ok "--list removes nothing" || bad "--list removed: $(cat "${D}/log")"
stray --remove
[ "$(sort "${D}/log")" = $'rm -f c1\nvolume rm hugmesh-local_synapse' ] && ok "--remove takes exactly the stray and the undeclared volume" || bad "--remove did: $(cat "${D}/log")"
reset; touch "${D}/down"; stray --remove; want 0 "not checked" "docker down: says so, does not fail a stop"

echo "-- one-service reset"
rv() { out="$(bash "${HERE}/stack-reset-volume.sh" "$@" 2>&1)"; rc=$?; }
reset; rv tuwunel -- "${W}/compose"; want 3 "no 'tuwunel' container" "no container: refused"
echo cid1 > "${D}/ids"; printf 'someanonymous\n' > "${D}/mounts"; rv tuwunel -- "${W}/compose"; want 3 "no named volume" "no named volume: refused"
printf 'hugmesh-local_tuwunel\n' > "${D}/mounts"; printf 'cid1\ncid2\n' > "${D}/users"; rv tuwunel -- "${W}/compose"; want 3 "ALSO mounted" "a volume another container uses: refused"
[ ! -e "${D}/log" ] && ok "a refusal touches nothing" || bad "refusal ran: $(cat "${D}/log")"
echo cid1 > "${D}/users"; rv tuwunel -- "${W}/compose"; want 0 "EMPTY data" "reset succeeds"
[ "$(cat "${D}/log")" = $'compose stop tuwunel\ncompose rm -f tuwunel\nvolume rm hugmesh-local_tuwunel\ncompose up -d --no-deps tuwunel' ] && ok "it stops, removes, drops that one volume and restarts, in that order" || bad "order: $(cat "${D}/log")"
rv 'a;b' -- "${W}/compose"; want 2 "not a compose service" "a hostile service name is refused"

echo "-- Makefile"
if command -v make >/dev/null; then
  for t in stack-build stack-up stack-seed stack-halt stack-down stack-clean stack-reset-volume; do
    n="$(cd "${REPO}" && timeout 60 make -n "${t}" SVC=x 2>/dev/null | grep -nE 'stack-owner\.sh check|gen-stack-db-env\.sh|gen-route-access-env\.sh|down |up -d' | head -1)"
    [[ "${n}" == *"stack-owner.sh check"* ]] && ok "${t} checks ownership before anything else" || bad "${t}: first step is '${n}'"
  done
  for t in stack-ps stack-logs; do
    (cd "${REPO}" && timeout 60 make -n "${t}" 2>/dev/null) | grep -c 'stack-owner' >"${W}/n"; [ "$(cat "${W}/n")" = 0 ] && ok "${t} (read-only) is never refused" || bad "${t} is gated"
  done
else echo "FATAL: make is missing"; exit 2; fi
echo "== ${pass} passed, ${fail} failed =="
[ "${fail}" -eq 0 ] || exit 1
