#!/usr/bin/env bash
# test-tor-node-rotate-command.sh — a person gives ONE Tor domain of a node a new random
# onion address, now (hugmesh-generator#1642 step b).
#
# specs/usr/sbin/hugmesh-tor-rotate and specs/usr/sbin/hugmesh-tor-reconcile are EXECUTED
# in a sandbox node root (HUGMESH_TOR_ROOT) with rc-service / tor / id / chown / sleep
# and the two publish helpers stubbed on a hermetic PATH (the seams
# tests/scripts/test-tor-node-rotation.sh uses). The stub `rc-service tor reload` does
# what real tor does on a reload: it mints a key, and a NEW name, for every
# HiddenServiceDir left without one.
#
# Pinned:
#   A. --yes on a listed domain: ROTATED <slug> <old> -> <new>, exit 0; only that
#      domain's key folder moves aside (kept, not deleted) and its export is the new
#      name; the other domain and the primary are untouched; exactly one reload; no
#      request count is recorded, so a later signed-export request still rotates; the
#      two publish helpers ran, after the new name was exported;
#   B. refusals change nothing: not a key directory name, not a listed domain, no
#      terminal and no --yes, the name typed wrong, "n" at the second question, not
#      root; a usage error exits 1;
#   C. the two questions answered right rotate it;
#   D. tor not running: exit 5, nothing changed; a domain tor has not minted yet:
#      exit 4; a reload that mints nothing: exit 5, the old key is back and exported;
#      another rotation running: exit 3; a lock left by a killed run is taken over;
#   E. --list names each Tor domain and its address;
#   F. the reconcile's normal runs are unchanged: its exit status is 0 and it prints
#      nothing to stdout; a cron run never rotates;
#   G. the command is baked wherever the Tor node agent is (x86 and rpi5 inline, the
#      shared bake list for jetson and the Orange Pi boards) and labelled bin_t;
#   H. this device's own onion (#1642 part c): /etc/hugmesh/tor/device gives the device
#      one more onion, in its own key folder, in the torrc and exported with its domain;
#      `--device --yes` rotates only it (ROTATED device <old> -> <new>, the old key kept
#      aside, the domain file unchanged, the domain onions untouched, published after);
#      --list shows it; refusals: no device onion, an invalid slug; tor not running and
#      nothing minted yet as for a domain; removing the file withdraws the export but
#      keeps the key, and putting it back restores the same address; a mesh-control-only
#      node publishes none; the onion report carries it and the Ingress admits it.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
AGENT="${REPO}/specs/usr/sbin/hugmesh-tor-reconcile"
CMD="${REPO}/specs/usr/sbin/hugmesh-tor-rotate"
P=0; F=0
ok()  { echo "  PASS $*"; P=$((P + 1)); }
bad() { echo "  FAIL $*"; F=$((F + 1)); }
WORK="$(mktemp -d "${TMPDIR:-/tmp}/tor-rotcmd.XXXXXX")"
trap '[ -n "${KEEP_WORK:-}" ] || rm -rf "${WORK}"' EXIT

for t in bash grep; do command -v "${t}" >/dev/null || { echo "FAIL host lacks ${t}"; exit 1; }; done

# ── the hermetic PATH ─────────────────────────────────────────────────────────────
TOOLS="${WORK}/tools"; mkdir -p "${TOOLS}"
for t in basename cat chmod cmp cp cut date dirname env find grep install mkdir mktemp mv rm rmdir sort tr touch head; do
    p="$(command -v "${t}")" || { echo "FAIL host lacks ${t}"; exit 1; }
    ln -s "${p}" "${TOOLS}/${t}"
done
STUB="${WORK}/stub"; mkdir -p "${STUB}"
cat > "${STUB}/rc-service" <<'EOF'
#!/bin/bash
echo "$*" >> "${STATE_DIR}/rc.log"
case "$2" in
    status) exit "$(cat "${STATE_DIR}/status" 2>/dev/null || echo 0)" ;;
    reload)
        [ -f "${STATE_DIR}/no-remint" ] && exit 0
        n=$(( $(cat "${STATE_DIR}/reloads" 2>/dev/null || echo 0) + 1 )); echo "${n}" > "${STATE_DIR}/reloads"
        c="$(printf 'nopqrstuvw' | cut -c"${n}")"
        for d in "${HUGMESH_TOR_ROOT}/var/lib/tor/hugmesh-onion.d"/*/ "${HUGMESH_TOR_ROOT}/var/lib/tor/hugmesh-device/onion/"; do
            [ -d "${d}" ] || continue
            [ -s "${d}hostname" ] && continue
            printf '%s.onion\n' "$(printf "%056d" 0 | tr 0 "${c}")" > "${d}hostname"
            : > "${d}hs_ed25519_secret_key"
        done
        exit 0 ;;
    start|restart) exit 1 ;;
esac
exit 0
EOF
printf '#!/bin/bash\nexit 0\n' > "${STUB}/tor"
printf '#!/bin/bash\n[ "$1" = -u ] && { echo "${FAKE_UID:-0}"; exit 0; }\nexit 0\n' > "${STUB}/id"
printf '#!/bin/bash\nexit 0\n' > "${STUB}/chown"
printf '#!/bin/bash\nexit 0\n' > "${STUB}/sleep"
# the two publish helpers: record that they ran and what was exported at that moment
for h in hugmesh-tor-ingress-admit hugmesh-tor-export-sync; do
    printf '#!/bin/bash\necho "%s $(cat "${HUGMESH_TOR_ROOT}/var/lib/hugmesh/tor/shop.hostname" 2>/dev/null)" >> "${STATE_DIR}/published"\necho "%s $(cat "${HUGMESH_TOR_ROOT}/var/lib/hugmesh/tor/device/hostname" 2>/dev/null)" >> "${STATE_DIR}/published-device"\nexit 0\n' "${h}" "${h}" > "${STUB}/${h}"
done
# the agent as the node runs it (0755 there; the checkout may carry it without +x)
printf '#!/bin/bash\nexec /bin/bash "%s" "$@"\n' "${AGENT}" > "${STUB}/reconcile"
chmod +x "${STUB}"/*

on() { printf '%s.onion' "$(printf "%056d" 0 | tr 0 "$1")"; }
ONION_A="$(on a)"; ONION_S="$(on s)"; ONION_B="$(on b)"; NEW1="$(on n)"

node() {
    R="${WORK}/node-$1"; STATE_DIR="${WORK}/state-$1"; export STATE_DIR
    mkdir -p "${R}/var/lib/tor/hugmesh-onion" "${R}/var/lib/tor/hugmesh-onion.d/shop" \
             "${R}/var/lib/tor/hugmesh-onion.d/brandb" "${R}/etc/hugmesh/tor" "${R}/var/log" "${STATE_DIR}"
    echo "${ONION_A}" > "${R}/var/lib/tor/hugmesh-onion/hostname"
    echo "${ONION_S}" > "${R}/var/lib/tor/hugmesh-onion.d/shop/hostname"
    : > "${R}/var/lib/tor/hugmesh-onion.d/shop/hs_ed25519_secret_key"
    echo "${ONION_B}" > "${R}/var/lib/tor/hugmesh-onion.d/brandb/hostname"
    printf 'shop\nbrandb\n' > "${R}/etc/hugmesh/tor/domains"
    run_agent
    : > "${STATE_DIR}/rc.log"; rm -f "${STATE_DIR}/reloads" "${STATE_DIR}/published"
}
run_agent() {  # a cron run of the agent
    AGENT_OUT="$(env -u RC_SVCNAME HUGMESH_TOR_ROOT="${R}" HUGMESH_TOR_WAIT_TRIES=3 STATE_DIR="${STATE_DIR}" \
        PATH="${STUB}:${TOOLS}" /bin/bash "${AGENT}" 2>/dev/null)"
    AGENT_RC=$?
}
rot() {  # rot ARGS... -> OUT (stdout+stderr), RC; answers on stdin when given via ANSWERS
    OUT="$(printf '%s' "${ANSWERS:-}" | env HUGMESH_TOR_ROOT="${R}" HUGMESH_TOR_RECONCILE="${STUB}/reconcile" \
        HUGMESH_TOR_WAIT_TRIES=3 STATE_DIR="${STATE_DIR}" FAKE_UID="${FAKE_UID:-0}" \
        ${TTY:+HUGMESH_TOR_ROTATE_TTY=1} PATH="${STUB}:${TOOLS}" /bin/bash "${CMD}" "$@" 2>&1)"
    RC=$?
}
exported() { tr -d '[:space:]' < "${R}/var/lib/hugmesh/tor/$1.hostname" 2>/dev/null; }
keyname()  { tr -d '[:space:]' < "${R}/var/lib/tor/hugmesh-onion.d/$1/hostname" 2>/dev/null; }
retired()  { ls -1 "${R}/var/lib/tor/hugmesh-onion.d/.retired" 2>/dev/null; }
reloads()  { grep -c -F 'tor reload' "${STATE_DIR}/rc.log" 2>/dev/null; }
unchanged() {  # the node is exactly as node() left it
    [ "$(exported shop)" = "${ONION_S}" ] && [ "$(keyname shop)" = "${ONION_S}" ] \
        && [ -z "$(retired)" ] && [ "$(reloads)" -eq 0 ] && [ ! -e "${STATE_DIR}/published" ]
}

echo "== hugmesh-tor-rotate: a new address for one domain, on a node (#1642 step b)"

# ── A ─────────────────────────────────────────────────────────────────────────────
node a
[ "$(exported shop)" = "${ONION_S}" ] && ok "A0 the setup exported shop's address" || bad "A0 setup: '$(exported shop)'"
rot --yes shop
[ "${RC}" -eq 0 ] && ok "A1 exit 0" || bad "A1 exit ${RC}: ${OUT}"
grep -qxF "ROTATED shop ${ONION_S} -> ${NEW1}" <<< "${OUT}" \
    && ok "A1 prints ROTATED shop <old> -> <new>" || bad "A1 output: ${OUT}"
grep -qF "The old address ${ONION_S} no longer works" <<< "${OUT}" \
    && ok "A1 says the old address no longer works" || bad "A1 no old-address sentence"
[ "$(exported shop)" = "${NEW1}" ] && [ "$(keyname shop)" = "${NEW1}" ] \
    && ok "A1 shop's key and export are the new address" || bad "A1 shop exports '$(exported shop)'"
r="$(retired)"
{ [ "$(printf '%s\n' "${r}" | grep -c '^shop-')" -eq 1 ] \
  && [ "$(tr -d '[:space:]' < "${R}/var/lib/tor/hugmesh-onion.d/.retired/${r}/hostname")" = "${ONION_S}" ] \
  && [ -e "${R}/var/lib/tor/hugmesh-onion.d/.retired/${r}/hs_ed25519_secret_key" ]; } \
    && ok "A1 the old key is kept aside, not deleted" || bad "A1 retired: '${r}'"
{ [ "$(exported brandb)" = "${ONION_B}" ] && [ "$(keyname brandb)" = "${ONION_B}" ] \
  && [ "$(tr -d '[:space:]' < "${R}/var/lib/hugmesh/tor/hostname")" = "${ONION_A}" ]; } \
    && ok "A1 the other domain and the primary are untouched" || bad "A1 another onion changed"
[ "$(reloads)" -eq 1 ] && ok "A1 exactly one reload" || bad "A1 reloads: $(reloads)"
[ ! -e "${R}/var/lib/hugmesh/tor-rotations/shop" ] && ok "A1 no request count is recorded" \
    || bad "A1 recorded '$(cat "${R}/var/lib/hugmesh/tor-rotations/shop")'"
[ "$(cat "${STATE_DIR}/published" 2>/dev/null)" = "$(printf 'hugmesh-tor-ingress-admit %s\nhugmesh-tor-export-sync %s' "${NEW1}" "${NEW1}")" ] \
    && ok "A1 the Ingress admission and the onion report ran, after the new name was exported" \
    || bad "A1 published: $(cat "${STATE_DIR}/published" 2>/dev/null)"
[ ! -e "${R}/var/lib/hugmesh/tor/.rotate.lock" ] && ok "A1 the rotation lock is released" || bad "A1 lock left behind"
echo "shop 1" > "${R}/etc/hugmesh/tor/rotations"; : > "${STATE_DIR}/rc.log"; run_agent
[ "$(exported shop)" = "$(on o)" ] && [ "$(cat "${R}/var/lib/hugmesh/tor-rotations/shop" 2>/dev/null)" = 1 ] \
    && ok "A2 a later signed-export request still rotates on top" || bad "A2 shop '$(exported shop)'"

# ── B ─────────────────────────────────────────────────────────────────────────────
refused() {  # refused LABEL WANT_RC ARGS...
    local label="$1" want="$2"; shift 2
    node "b-${label// /-}"
    rot "$@"
    { [ "${RC}" -eq "${want}" ] && unchanged; } && ok "B refused (exit ${want}), nothing changed: ${label}" \
        || bad "B ${label}: exit ${RC}, shop '$(exported shop)', retired '$(retired)': ${OUT}"
}
refused "not a key directory name" 2 --yes shop.example
refused "not a listed domain" 2 --yes other
refused "the primary is not a domain" 2 --yes hugmesh-onion
TTY="" refused "no terminal and no --yes" 2 shop
TTY=1 ANSWERS=$'shp\ny\n' refused "the name typed wrong" 2 shop
TTY=1 ANSWERS=$'shop\nn\n' refused "no at the second question" 2 shop
node b-root; OUT="$(env HUGMESH_TOR_RECONCILE="${STUB}/reconcile" FAKE_UID=1000 PATH="${STUB}:${TOOLS}" /bin/bash "${CMD}" --yes shop 2>&1)"; RC=$?
{ [ "${RC}" -eq 2 ] && grep -qF "run hugmesh-tor-rotate as root" <<< "${OUT}"; } \
    && ok "B refused (exit 2): not root" || bad "B not root: exit ${RC}: ${OUT}"
node b-usage; rot; [ "${RC}" -eq 1 ] && unchanged && ok "B no argument: usage, exit 1" || bad "B usage: exit ${RC}"
rot --bogus shop; [ "${RC}" -eq 1 ] && unchanged && ok "B an unknown option: usage, exit 1" || bad "B unknown option: exit ${RC}"

# ── C ─────────────────────────────────────────────────────────────────────────────
node c; TTY=1 ANSWERS=$'shop\ny\n' rot shop
{ [ "${RC}" -eq 0 ] && [ "$(exported shop)" = "${NEW1}" ] && grep -qF "Current address: ${ONION_S}" <<< "${OUT}" \
  && grep -qF "stops working at once" <<< "${OUT}"; } \
    && ok "C the two questions answered right rotate it, after showing the address and the warning" \
    || bad "C exit ${RC}: ${OUT}"

# ── D ─────────────────────────────────────────────────────────────────────────────
node d1; echo 3 > "${STATE_DIR}/status"; rot --yes shop
{ [ "${RC}" -eq 5 ] && [ "$(exported shop)" = "${ONION_S}" ] && [ "$(keyname shop)" = "${ONION_S}" ] && [ -z "$(retired)" ] \
  && grep -qF "tor is not running" <<< "${OUT}"; } \
    && ok "D1 tor not running: exit 5, nothing changed" || bad "D1 exit ${RC}: ${OUT}"
node d2; rm -f "${R}/var/lib/tor/hugmesh-onion.d/brandb/hostname" "${R}/var/lib/hugmesh/tor/brandb.hostname"; rot --yes brandb
[ "${RC}" -eq 4 ] && [ -z "$(retired)" ] && ok "D2 a domain with no address yet: exit 4, nothing changed" || bad "D2 exit ${RC}: ${OUT}"
node d3; touch "${STATE_DIR}/no-remint"; rot --yes shop
{ [ "${RC}" -eq 5 ] && [ "$(exported shop)" = "${ONION_S}" ] && [ "$(keyname shop)" = "${ONION_S}" ] && [ -z "$(retired)" ] \
  && grep -qF "the old address is served again" <<< "${OUT}" && [ ! -e "${STATE_DIR}/published" ]; } \
    && ok "D3 a reload that mints nothing: exit 5, the old key is back and exported, nothing published" \
    || bad "D3 exit ${RC}, shop '$(exported shop)', retired '$(retired)': ${OUT}"
node d4; mkdir -p "${R}/var/lib/hugmesh/tor/.rotate.lock"; rot --yes shop
{ [ "${RC}" -eq 3 ] && unchanged; } && ok "D4 another rotation running: exit 3, nothing changed" || bad "D4 exit ${RC}: ${OUT}"
touch -d '2020-01-01 00:00' "${R}/var/lib/hugmesh/tor/.rotate.lock" 2>/dev/null \
    || touch -t 202001010000 "${R}/var/lib/hugmesh/tor/.rotate.lock"
rot --yes shop
[ "${RC}" -eq 0 ] && [ "$(exported shop)" = "${NEW1}" ] && ok "D5 a lock left by a killed run is taken over" || bad "D5 exit ${RC}: ${OUT}"

# ── E ─────────────────────────────────────────────────────────────────────────────
node e; rot --list
{ [ "${RC}" -eq 0 ] && grep -qE "^shop +${ONION_S}$" <<< "${OUT}" \
  && grep -qE "^brandb +${ONION_B}$" <<< "${OUT}" && unchanged; } \
    && ok "E --list names each Tor domain and its address" || bad "E --list: ${OUT}"

# ── F ─────────────────────────────────────────────────────────────────────────────
node f; run_agent
{ [ "${AGENT_RC}" -eq 0 ] && [ -z "${AGENT_OUT}" ] && unchanged; } \
    && ok "F a cron run: exit 0, nothing on stdout, nothing rotated" || bad "F cron run: rc ${AGENT_RC}, out '${AGENT_OUT}'"
env -u RC_SVCNAME HUGMESH_TOR_ROOT="${R}" HUGMESH_TOR_WAIT_TRIES=3 STATE_DIR="${STATE_DIR}" \
    PATH="${STUB}:${TOOLS}" /bin/bash "${AGENT}" --rotate other >/dev/null 2>&1; rc=$?
[ "${rc}" -eq 2 ] && unchanged && ok "F the agent's own --rotate refuses an unlisted domain (exit 2)" || bad "F agent --rotate other: ${rc}"

# ── G ─────────────────────────────────────────────────────────────────────────────
for b in build-x86-host-stage4.sh build-rpi5-stage4.sh; do
    grep -qE '^cp "\$\{SHARED_SPECS\}/usr/sbin/hugmesh-tor-rotate" +"\$\{SYSROOT\}/usr/sbin/hugmesh-tor-rotate"; +chmod \+x' "${REPO}/${b}" \
        && ok "G ${b} bakes /usr/sbin/hugmesh-tor-rotate next to the agent" || bad "G ${b} does not bake hugmesh-tor-rotate"
done
grep -qx 'usr/sbin/hugmesh-tor-rotate /usr/sbin/hugmesh-tor-rotate 0755' "${REPO}/scripts/_tor-node-bake-lib.sh" \
    && ok "G the shared bake list (jetson, Orange Pi) carries it, 0755" || bad "G not in TOR_NODE_BAKE_FILES"
grep -qE '^/usr/sbin/hugmesh-tor-rotate +-- +gen_context\(system_u:object_r:bin_t,s0\)' "${REPO}/specs/selinux/hugmesh_tor.fc" \
    && ok "G labelled bin_t, like the other helpers" || bad "G no .fc label"
[ -x "${CMD}" ] && bash -n "${CMD}" && ok "G the command is executable and parses" || bad "G not executable or does not parse"

# ── H ─────────────────────────────────────────────────────────────────────────────
echo "== this device's own onion (#1642 part c)"
dnode() {  # a node with two Tor domains and a device onion registered to shop, minted
    node "$1"
    printf '# a comment first\nshop\n' > "${R}/etc/hugmesh/tor/device"
    run_agent   # the torrc gains the device stanza; the stub mints on the next reload
    rc_reload_mint
    run_agent   # exports it
    # The stub names each reload's key by its reload count: keep the count, so the
    # rotation's reload mints a name the device has not had.
    : > "${STATE_DIR}/rc.log"; rm -f "${STATE_DIR}/published" "${STATE_DIR}/published-device"
}
rc_reload_mint() { HUGMESH_TOR_ROOT="${R}" STATE_DIR="${STATE_DIR}" "${STUB}/rc-service" tor reload; }
dkey()  { tr -d '[:space:]' < "${R}/var/lib/tor/hugmesh-device/onion/hostname" 2>/dev/null; }
dexp()  { tr -d '[:space:]' < "${R}/var/lib/hugmesh/tor/device/hostname" 2>/dev/null; }
ddom()  { tr -d '[:space:]' < "${R}/var/lib/hugmesh/tor/device/domain" 2>/dev/null; }
dret()  { ls -1 "${R}/var/lib/tor/hugmesh-device/.retired" 2>/dev/null; }

dnode h1
D0="$(dkey)"
{ [[ "${D0}" =~ ^[a-z2-7]{56}\.onion$ ]] && [ "$(dexp)" = "${D0}" ] && [ "$(ddom)" = shop ] \
  && [ "${D0}" != "${ONION_S}" ] && [ "${D0}" != "${ONION_A}" ]; } \
    && ok "H1 the device gets an onion of its own, exported with the domain it is registered to" \
    || bad "H1 key '${D0}', export '$(dexp)', domain '$(ddom)'"
grep -qxF 'HiddenServiceDir /var/lib/tor/hugmesh-device/onion' "${R}/etc/tor/torrc" \
  && [ "$(grep -A2 -xF 'HiddenServiceDir /var/lib/tor/hugmesh-device/onion' "${R}/etc/tor/torrc" | tail -1)" = "HiddenServicePort 443 127.0.0.1:443" ] \
    && ok "H1 the torrc publishes it, 443 to the same upstream" || bad "H1 torrc: $(grep -A2 hugmesh-device "${R}/etc/tor/torrc")"
[ ! -e "${R}/var/lib/hugmesh/tor/device.hostname" ] && [ "$(exported shop)" = "${ONION_S}" ] \
    && ok "H1 it is not a domain export, and shop's own onion is unchanged" || bad "H1 export layout"
run_agent; { [ "${AGENT_RC}" -eq 0 ] && [ -z "${AGENT_OUT}" ] && [ "$(dkey)" = "${D0}" ] && [ -z "$(dret)" ]; } \
    && ok "H1 a cron run keeps the same address and prints nothing" || bad "H1 cron run changed it: '$(dkey)'"

rot --list
grep -qE "^device \(shop\) +${D0}$" <<< "${OUT}" && ok "H2 --list shows the device's own onion and its domain" || bad "H2 --list: ${OUT}"

rot --device --yes
{ [ "${RC}" -eq 0 ] && grep -qE "^ROTATED device ${D0} -> [a-z2-7]{56}\.onion$" <<< "${OUT}" \
  && grep -qF "This device now answers at" <<< "${OUT}"; } \
    && ok "H3 --device --yes: ROTATED device <old> -> <new>, exit 0" || bad "H3 exit ${RC}: ${OUT}"
D1="$(dkey)"
{ [ "${D1}" != "${D0}" ] && [ "$(dexp)" = "${D1}" ] && [ "$(ddom)" = shop ]; } \
    && ok "H3 the key and the export are the new address; the domain is still shop" || bad "H3 key '${D1}' export '$(dexp)' domain '$(ddom)'"
r="$(dret)"
{ [ "$(printf '%s\n' "${r}" | grep -c '^onion-')" -eq 1 ] \
  && [ "$(tr -d '[:space:]' < "${R}/var/lib/tor/hugmesh-device/.retired/${r}/hostname")" = "${D0}" ]; } \
    && ok "H3 the old key is kept aside on the device, not deleted" || bad "H3 retired '${r}'"
{ [ "$(exported shop)" = "${ONION_S}" ] && [ "$(keyname shop)" = "${ONION_S}" ] && [ -z "$(retired)" ] \
  && [ "$(exported brandb)" = "${ONION_B}" ]; } \
    && ok "H3 the Tor domains' onions are untouched" || bad "H3 a domain onion changed"
[ "$(reloads)" -eq 1 ] && ok "H3 exactly one reload" || bad "H3 reloads: $(reloads)"
[ "$(cat "${STATE_DIR}/published-device" 2>/dev/null)" = "$(printf 'hugmesh-tor-ingress-admit %s\nhugmesh-tor-export-sync %s' "${D1}" "${D1}")" ] \
    && ok "H3 the Ingress admission and the onion report ran, after the new name was exported" \
    || bad "H3 published: $(cat "${STATE_DIR}/published-device" 2>/dev/null)"
[ ! -e "${R}/var/lib/hugmesh/tor/.rotate.lock" ] && ok "H3 the rotation lock is released" || bad "H3 lock left"

dnode h4; D0="$(dkey)"; TTY=1 ANSWERS=$'device\ny\n' rot --device
{ [ "${RC}" -eq 0 ] && [ "$(dkey)" != "${D0}" ] && grep -qF "this device's own onion (registered to domain 'shop')" <<< "${OUT}" \
  && grep -qF "Current address: ${D0}" <<< "${OUT}"; } \
    && ok "H4 the two questions answered right rotate it, after naming the device and its domain" || bad "H4 exit ${RC}: ${OUT}"
dnode h5; D0="$(dkey)"; TTY=1 ANSWERS=$'shop\ny\n' rot --device
{ [ "${RC}" -eq 2 ] && [ "$(dkey)" = "${D0}" ] && [ -z "$(dret)" ]; } \
    && ok "H5 the wrong name typed: refused, nothing changed" || bad "H5 exit ${RC}: ${OUT}"

node h6; rot --device --yes
{ [ "${RC}" -eq 2 ] && grep -qF "no onion of its own" <<< "${OUT}" && unchanged; } \
    && ok "H6 no device onion: refused (exit 2), nothing changed" || bad "H6 exit ${RC}: ${OUT}"
env -u RC_SVCNAME HUGMESH_TOR_ROOT="${R}" HUGMESH_TOR_WAIT_TRIES=3 STATE_DIR="${STATE_DIR}" \
    PATH="${STUB}:${TOOLS}" /bin/bash "${AGENT}" --rotate-device >/dev/null 2>&1; rc=$?
[ "${rc}" -eq 2 ] && unchanged && ok "H6 the agent's own --rotate-device refuses too (exit 2)" || bad "H6 agent: ${rc}"
rot --device --yes shop; [ "${RC}" -eq 1 ] && ok "H6 --device with a slug: usage, exit 1" || bad "H6 usage: exit ${RC}"

node h7; echo 'Shop.Example' > "${R}/etc/hugmesh/tor/device"; run_agent
{ ! grep -q hugmesh-device "${R}/etc/tor/torrc" && [ ! -e "${R}/var/lib/hugmesh/tor/device" ] \
  && grep -qF "ignoring invalid domain slug 'Shop.Example'" "${R}/var/log/hugmesh-tor-reconcile.log"; } \
    && ok "H7 an invalid slug: no device onion, and the log says why" || bad "H7 torrc/export for an invalid slug"

dnode h8; D0="$(dkey)"; echo 3 > "${STATE_DIR}/status"; rot --device --yes
{ [ "${RC}" -eq 5 ] && [ "$(dkey)" = "${D0}" ] && [ -z "$(dret)" ]; } \
    && ok "H8 tor not running: exit 5, nothing changed" || bad "H8 exit ${RC}: ${OUT}"
dnode h9; rm -f "${R}/var/lib/tor/hugmesh-device/onion/hostname" "${R}/var/lib/hugmesh/tor/device/hostname"; rot --device --yes
[ "${RC}" -eq 4 ] && [ -z "$(dret)" ] && ok "H9 nothing minted yet: exit 4" || bad "H9 exit ${RC}: ${OUT}"

dnode h10; D0="$(dkey)"; rm -f "${R}/etc/hugmesh/tor/device"; run_agent
{ [ ! -e "${R}/var/lib/hugmesh/tor/device" ] && [ "$(dkey)" = "${D0}" ] && ! grep -q hugmesh-device "${R}/etc/tor/torrc"; } \
    && ok "H10 the file removed: the export is withdrawn, the key is kept" || bad "H10 export left or key gone"
echo shop > "${R}/etc/hugmesh/tor/device"; run_agent
[ "$(dexp)" = "${D0}" ] && ok "H10 the file back: the same address again" || bad "H10 restored '$(dexp)'"

dnode h11; D0="$(dkey)"; echo client > "${R}/etc/hugmesh/tor/mesh-control"; : > "${R}/etc/hugmesh/tor/mesh-control-only"; run_agent
{ ! grep -q hugmesh-device "${R}/etc/tor/torrc" && [ ! -e "${R}/var/lib/hugmesh/tor/device" ]; } \
    && ok "H11 a mesh-control-only node publishes no device onion" || bad "H11 device onion on a mesh-control-only node"

# The report and the Ingress admission read the export (the real agents, sourced
# functions only where they print their inputs).
dnode h12; D0="$(dkey)"
EXPORT_SYNC="${REPO}/specs/usr/sbin/hugmesh-tor-export-sync"
grep -qF '"${EXPORT_DIR}/device/hostname"' "${EXPORT_SYNC}" && grep -qF '{device: {domain: $ddom, onion: $donion}}' "${EXPORT_SYNC}" \
    && ok "H12 the onion report carries the device's onion and its domain" || bad "H12 the report does not read the device export"
grep -qF '"${R}${EXPORT_DIR}/device/hostname"' "${REPO}/specs/usr/sbin/hugmesh-tor-ingress-admit" \
    && ok "H12 the Ingress admission reads the device's onion" || bad "H12 ingress-admit does not read the device export"

echo "== ${P} passed, ${F} failed =="
[ "${F}" -eq 0 ]
