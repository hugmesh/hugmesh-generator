#!/usr/bin/env bash
# test-mesh-extension-state-volume.sh — the extension node's encrypted state volume
# (clients/docker-mesh-extension/lib/state-volume.sh).
#
# OFFLINE: bash + python3 (controls). gocryptfs, /dev/fuse and mountpoint are replaced by
# stubs through the library's test seams; the stub gocryptfs records its argv and keeps
# the key it was initialised with, so "the wrong key" is a real mismatch.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/../.." && pwd)"
LIB="${REPO}/clients/docker-mesh-extension/lib/state-volume.sh"
command -v python3 >/dev/null 2>&1 || { echo "  FAIL python3 is required"; exit 2; }
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT
P=0; F=0
ok()  { P=$((P+1)); echo "  PASS $*"; }
bad() { F=$((F+1)); echo "  FAIL $*"; }

KEY1="$(printf 'a%.0s' $(seq 1 64))"; KEY2="$(printf 'b%.0s' $(seq 1 64))"
mkdir -p "${WORK}/bin"
# gocryptfs stub: -init writes gocryptfs.conf holding the key; a mount compares keys,
# exits 12 on a mismatch (gocryptfs's "password incorrect"), else marks the plain dir mounted.
cat > "${WORK}/bin/gocryptfs" <<'SH'
#!/bin/sh
echo "$*" >> "${GCF_LOG}"
init=0; pf=""; args=""
while [ $# -gt 0 ]; do
  case "$1" in -init) init=1;; -q) ;; -passfile) pf="$2"; shift;; *) args="${args} $1";; esac; shift
done
set -- ${args}
if [ "${init}" = 1 ]; then cp "${pf}" "$1/gocryptfs.conf"; exit 0; fi
[ "$(cat "$1/gocryptfs.conf")" = "$(cat "${pf}")" ] || exit 12
[ "${GCF_MOUNT_NOOP:-0}" = 1 ] && exit 0
touch "$2/.mounted"; exit 0
SH
printf '#!/bin/sh\n[ -e "$1/.mounted" ]\n' > "${WORK}/bin/is-mounted"
chmod +x "${WORK}/bin/gocryptfs" "${WORK}/bin/is-mounted"
touch "${WORK}/fuse"
export HM_GOCRYPTFS="${WORK}/bin/gocryptfs" HM_FUSE_DEV="${WORK}/fuse" HM_MOUNTPOINT_CMD="${WORK}/bin/is-mounted" GCF_LOG="${WORK}/gcf.log"

# can this host make real symlinks? (Git Bash without developer mode copies instead)
mkdir -p "${WORK}/lp"; ln -s "${WORK}/lp" "${WORK}/lq" 2>/dev/null; SYMLINKS=0; [ -L "${WORK}/lq" ] && SYMLINKS=1
run() { local lib="$1"; shift; ( . "${lib}"; "$@" ) > "${WORK}/run.out" 2>&1; RC=$?; }
fresh() { rm -rf "${WORK}/c" "${WORK}/p" "${WORK}/root"; mkdir -p "${WORK}/c"; : > "${GCF_LOG}"; }

suite() {
  local lib="$1"
  printf '%s\n' "${KEY1}" > "${WORK}/k1"; printf '%s\n' "${KEY2}" > "${WORK}/k2"; printf 'short\n' > "${WORK}/kbad"

  fresh; run "${lib}" hm_state_open "${WORK}/k1" "${WORK}/c" "${WORK}/p"
  [ "${RC}" -eq 0 ] && grep -q -- '-init' "${GCF_LOG}" && [ -e "${WORK}/p/.mounted" ] \
    && ok "a fresh volume is initialised and mounted" || bad "fresh volume: rc=${RC}: $(cat "${WORK}/run.out")"
  grep -q "${KEY1}" "${GCF_LOG}" && bad "the state key appeared on gocryptfs's command line" || ok "the key goes in by -passfile, never on the command line"
  for d in tailscale kubernetes kubelet-pki tls; do [ -d "${WORK}/p/${d}" ] || bad "no ${d} folder in the encrypted state"; done; ok "the identity folders are made inside the encrypted state"

  # remount the same volume: mount only, never -init again
  rm -f "${WORK}/p/.mounted"; find "${WORK}/p" -mindepth 1 -delete; : > "${GCF_LOG}"
  run "${lib}" hm_state_open "${WORK}/k1" "${WORK}/c" "${WORK}/p"
  [ "${RC}" -eq 0 ] && ! grep -q -- '-init' "${GCF_LOG}" && ok "an existing volume is mounted and never re-initialised" || bad "remount: rc=${RC}, log: $(cat "${GCF_LOG}")"

  # the other bundle's key: refused, never re-initialised, the conf untouched
  rm -f "${WORK}/p/.mounted"; find "${WORK}/p" -mindepth 1 -delete; : > "${GCF_LOG}"
  run "${lib}" hm_state_open "${WORK}/k2" "${WORK}/c" "${WORK}/p"
  [ "${RC}" -ne 0 ] && ! grep -q -- '-init' "${GCF_LOG}" && [ "$(cat "${WORK}/c/gocryptfs.conf")" = "${KEY1}" ] && grep -q 'another bundle' "${WORK}/run.out" \
    && ok "another bundle's key is refused; the volume is not re-initialised" || bad "wrong key: rc=${RC}: $(cat "${WORK}/run.out") log: $(cat "${GCF_LOG}")"

  fresh; HM_GOCRYPTFS="${WORK}/bin/no-such-gocryptfs" run "${lib}" hm_state_open "${WORK}/k1" "${WORK}/c" "${WORK}/p"
  [ "${RC}" -ne 0 ] && grep -q 'no unencrypted fallback' "${WORK}/run.out" && ok "no gocryptfs: refused, no unencrypted fallback" || bad "no gocryptfs: rc=${RC}"

  fresh; HM_FUSE_DEV="${WORK}/no-fuse" run "${lib}" hm_state_open "${WORK}/k1" "${WORK}/c" "${WORK}/p"
  [ "${RC}" -ne 0 ] && grep -q -- '--device /dev/fuse' "${WORK}/run.out" && ok "no /dev/fuse: refused, naming --device /dev/fuse" || bad "no fuse: rc=${RC}"

  fresh; run "${lib}" hm_state_open "${WORK}/kbad" "${WORK}/c" "${WORK}/p"
  [ "${RC}" -ne 0 ] && [ ! -e "${WORK}/c/gocryptfs.conf" ] && ok "a malformed key is refused before anything is initialised" || bad "bad key: rc=${RC}"

  fresh; echo plain > "${WORK}/c/node.state"
  run "${lib}" hm_state_open "${WORK}/k1" "${WORK}/c" "${WORK}/p"
  [ "${RC}" -ne 0 ] && [ ! -e "${WORK}/c/gocryptfs.conf" ] && ok "a non-empty volume without gocryptfs.conf is refused, not initialised over" || bad "foreign volume: rc=${RC}"

  fresh; mkdir -p "${WORK}/p"; echo leak > "${WORK}/p/x"
  run "${lib}" hm_state_open "${WORK}/k1" "${WORK}/c" "${WORK}/p"
  [ "${RC}" -ne 0 ] && ok "a mount point that already holds files is refused" || bad "non-empty plain dir: rc=${RC}"

  fresh; GCF_MOUNT_NOOP=1 run "${lib}" hm_state_open "${WORK}/k1" "${WORK}/c" "${WORK}/p"
  [ "${RC}" -ne 0 ] && grep -q 'not a mount' "${WORK}/run.out" && [ ! -d "${WORK}/p/tailscale" ] \
    && ok "a mount that did not take is refused before any state is written" || bad "silent mount failure: rc=${RC}: $(cat "${WORK}/run.out")"

  # links: identity paths point into the encrypted folder; an existing real folder is refused
  fresh; run "${lib}" hm_state_open "${WORK}/k1" "${WORK}/c" "${WORK}/p"
  HM_STATE_ROOT="${WORK}/root" run "${lib}" hm_state_link "${WORK}/p"
  if [ "${SYMLINKS}" = 0 ]; then ok "identity links (not checkable: this host's ln -s does not make symlinks)"
  elif [ "${RC}" -eq 0 ] && [ "$(readlink "${WORK}/root/var/lib/tailscale")" = "${WORK}/p/tailscale" ] \
     && [ "$(readlink "${WORK}/root/etc/kubernetes")" = "${WORK}/p/kubernetes" ] \
     && [ "$(readlink "${WORK}/root/var/lib/kubelet/pki")" = "${WORK}/p/kubelet-pki" ] \
     && [ "$(readlink "${WORK}/root/etc/hugmesh/tls")" = "${WORK}/p/tls" ]; then ok "the four identity paths link into the encrypted state"
  else bad "links: rc=${RC}: $(cat "${WORK}/run.out")"; fi
  rm -rf "${WORK}/root"; mkdir -p "${WORK}/root/etc/kubernetes"; echo old > "${WORK}/root/etc/kubernetes/kubelet.conf"
  HM_STATE_ROOT="${WORK}/root" run "${lib}" hm_state_link "${WORK}/p"
  [ "${RC}" -ne 0 ] && [ -f "${WORK}/root/etc/kubernetes/kubelet.conf" ] && ok "an existing /etc/kubernetes with files is refused, not shadowed" || bad "existing dir: rc=${RC}"
}

echo "== mesh-extension encrypted state volume =="
suite "${LIB}"

echo "-- negative controls --"
control() {
  local label="$1" old="$2" new="$3" m="${WORK}/mut-${1}.sh"
  python3 - "${LIB}" "${m}" "${old}" "${new}" <<'PY' || { bad "CONTROL ${label}: anchor not found (the control proves nothing)"; return; }
import sys
src, dst, old, new = sys.argv[1:5]
s = open(src, encoding="utf-8").read()
if old not in s: sys.exit(1)
open(dst, "w", encoding="utf-8").write(s.replace(old, new, 1))
PY
  local p0="${P}" f0="${F}"
  suite "${m}" > "${WORK}/mut.out" 2>&1
  local reds; reds="$(grep -c '  FAIL ' "${WORK}/mut.out")"; P="${p0}"; F="${f0}"
  [ "${reds}" -gt 0 ] && ok "CONTROL ${label}: caught (${reds} red)" || bad "CONTROL ${label}: SURVIVED"
}
control wrong-key-reinit 'if [ "${rc}" -eq 12 ]; then' 'if [ "${rc}" -eq 12 ]; then "${gcf}" -init -q -passfile "${key}" "${cipher}" >/dev/null 2>&1; rm -f "${cipher}/gocryptfs.conf"; "${gcf}" -init -q -passfile "${key}" "${cipher}"; return 0; fi; if false; then'
control mount-check '_hm_is_mountpoint "${plain}" \' 'true \'
control foreign-volume 'if [ -n "$(ls -A "${cipher}" 2>/dev/null)" ]; then' 'if false; then'
control no-fallback 'command -v "${gcf}" >/dev/null 2>&1 \' 'true \'

echo
echo "${P} passed, ${F} failed"
[ "${F}" -eq 0 ]
