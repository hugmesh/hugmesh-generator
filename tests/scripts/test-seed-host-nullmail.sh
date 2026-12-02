#!/usr/bin/env bash
# test-seed-host-nullmail.sh — hermetic test of pcs_seed_host_nullmail_acct
# (scripts/_portage-config-lib.sh): the cross builders seed a host nullmail 88:88
# so mail-mta/nullmailer's postinst `chown nullmail:nullmail` resolves (otherwise
# "chown: invalid user" kills the payload batch and forces the per-package retry).
# getent/groupadd/useradd are shims on PATH that record calls; nothing real runs.
set -u
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
LIB="${REPO}/scripts/_portage-config-lib.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"
cat > "$T/bin/getent" <<'SH'
#!/usr/bin/env bash
# state: $STATE_PASSWD / $STATE_GROUP hold "name:id" lines
case "$1" in
  passwd) grep -qE "^($2|[^:]*:$2)\$" "$STATE_PASSWD" ;;
  group)  grep -qE "^($2|[^:]*:$2)\$" "$STATE_GROUP" ;;
esac
SH
cat > "$T/bin/groupadd" <<'SH'
#!/usr/bin/env bash
echo "groupadd $*" >> "$CALLS"; [ "${FAIL_GROUPADD:-0}" = 1 ] && exit 9; echo "nullmail:88" >> "$STATE_GROUP"
SH
cat > "$T/bin/useradd" <<'SH'
#!/usr/bin/env bash
echo "useradd $*" >> "$CALLS"; echo "nullmail:88" >> "$STATE_PASSWD"
SH
chmod +x "$T/bin/"*
fail=0
run() { # name, passwd-lines, group-lines, expect-calls-regex, expect-stderr-regex [env...]
  local name="$1" pw="$2" gr="$3" ecalls="$4" eerr="$5"; shift 5
  : > "$T/calls"; printf '%s' "$pw" > "$T/pw"; printf '%s' "$gr" > "$T/gr"
  out="$(env PATH="$T/bin:$PATH" CALLS="$T/calls" STATE_PASSWD="$T/pw" STATE_GROUP="$T/gr" "$@" \
         bash -c 'source "$1"; pcs_seed_host_nullmail_acct; echo "rc=$?"' _ "$LIB" 2>&1)"
  calls="$(cat "$T/calls")"
  if echo "$out" | grep -q '^rc=0$' && { [ -z "$ecalls" ] && [ -z "$calls" ] || echo "$calls" | grep -qE "$ecalls"; } \
     && { [ -z "$eerr" ] || echo "$out" | grep -qE "$eerr"; }; then echo "  PASS $name"
  else echo "  FAIL $name"; echo "$out" | sed 's/^/      /'; echo "      calls: $calls"; fail=1; fi
}
echo "=== pcs_seed_host_nullmail_acct ==="
run "A. absent -> groupadd+useradd with 88:88" "" "" 'useradd -u 88 -g 88' 'seeded host nullmail'
run "B. already present -> no-op"              $'nullmail:88\n' "" "" ""
run "C. uid/gid 88 taken by another -> warn, no seed, rc 0" $'other:88\n' $'other:88\n' "" 'already taken'
run "D. groupadd fails -> warn, rc 0, no useradd" "" "" '^groupadd' 'could not seed' FAIL_GROUPADD=1
if grep -q 'useradd' "$T/calls"; then echo "  FAIL D2 useradd ran after groupadd failed"; fail=1; else echo "  PASS D2 no useradd after groupadd failure"; fi
echo "=== E. every cross builder calls it behind the host guard, before the payload emerge ==="
for f in "$REPO"/build-*-stage4.sh; do
  case "$f" in *x86*) continue;; esac
  b="$(basename "$f")"
  if awk '/pcs_seed_host_nullmail_acct/{c=NR} /hostguard_mutation_allowed && \[ "\$\(id -u\)" -eq 0 \]/{g=NR} /BEGIN shared block: emerge-plan preview \(image\)/{p=NR}
          END{exit !(c && g && g<c && c<p)}' "$f"; then echo "  PASS $b"; else echo "  FAIL $b (missing/unguarded/after payload emerge)"; fail=1; fi
done
[ "$fail" = 0 ] && echo "ALL PASS" || { echo "FAILED"; exit 1; }
