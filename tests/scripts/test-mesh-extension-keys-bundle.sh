#!/usr/bin/env bash
# test-mesh-extension-keys-bundle.sh — the sealed KEYS bundle of the Docker extension
# node (clients/docker-mesh-extension/lib/keys-bundle.sh, scripts/seal-mesh-extension-keys.sh).
#
# OFFLINE: bash, GNU tar, OpenSSL 3, python3 (only to craft a hostile archive).
# The tmpfs probe is replaced through HM_FSTYPE_CMD (a test seam the container never sets).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/../.." && pwd)"
LIB="${REPO}/clients/docker-mesh-extension/lib/keys-bundle.sh"
SEAL="${REPO}/scripts/seal-mesh-extension-keys.sh"

for t in openssl tar python3; do
  command -v "$t" >/dev/null 2>&1 || { echo "  FAIL ${t} is required (refusing to skip: a skipping gate never guards)"; exit 2; }
done
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT
P=0; F=0
ok()  { P=$((P+1)); echo "  PASS $*"; }
bad() { F=$((F+1)); echo "  FAIL $*"; }

AUTHKEY="tskey-auth-kTESTONLYdoNotUse0123456789abcdef"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "${WORK}/ca.key" -out "${WORK}/ca.crt" \
  -days 30 -subj "/CN=test mesh CA" -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" >/dev/null 2>&1
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "${WORK}/ca2.key" -out "${WORK}/ca2.crt" \
  -days 30 -subj "/CN=another CA" -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" >/dev/null 2>&1
CA=("${WORK}/ca.crt" "${WORK}/ca.key" ext-node-1)
fixture() { # <dir>: a mesh-extension KEYS folder, as gen-provision-keys.sh -r mesh-extension leaves it
  local d="$1"
  mkdir -p "${d}/tailscale" "${d}/certs" "${d}/device-registry" "${d}/kubernetes"
  printf '%s\n' "${AUTHKEY}" > "${d}/tailscale/authkey"
  printf '{"kubernetes":{"role":"worker","join":{"token":"abcdef.0123456789abcdef","ca_cert_hash":"sha256:00"}}}\n' > "${d}/provision.json"
  cp "${WORK}/ca.crt" "${d}/certs/cluster-ca.crt"
  printf 'placeholder\n' > "${d}/device-registry/registry.pub"
}
fs_is() { printf '#!/bin/sh\necho %s\n' "$1" > "${WORK}/fstype"; chmod +x "${WORK}/fstype"; export HM_FSTYPE_CMD="${WORK}/fstype"; }
# run <lib> <function> <args...> in a subshell, so a mutated library copy can stand in
run() { local lib="$1"; shift; ( . "${lib}"; "$@" ) > "${WORK}/run.out" 2>&1; RC=$?; }

suite() { # <lib>  -> runs every case against that library copy
  local lib="$1" k="${WORK}/case"; rm -rf "${k}"; mkdir -p "${k}"
  fixture "${k}/keys"

  # 1. seal: two files, the unlock key private, no plaintext in the bundle
  run "${lib}" hm_seal_keys "${k}/keys" "${k}/sealed" "${CA[@]}"
  [ "${RC}" -eq 0 ] && [ -s "${k}/sealed/keys.hmkeys" ] && [ -s "${k}/sealed/unlock.pem" ] \
    && ok "seal writes keys.hmkeys and unlock.pem" || bad "seal failed (rc=${RC}): $(cat "${WORK}/run.out")"
  case "$(stat -c %a "${k}/sealed/unlock.pem" 2>/dev/null)" in
    600) ok "unlock.pem is mode 0600";; *) [ "$(uname -o 2>/dev/null)" = Msys ] && ok "unlock.pem mode (not checkable on this host's filesystem)" || bad "unlock.pem is mode $(stat -c %a "${k}/sealed/unlock.pem")";; esac
  grep -a -q "${AUTHKEY}" "${k}/sealed/keys.hmkeys" && bad "the pre-auth key is readable in the sealed bundle" || ok "the pre-auth key is not readable in the bundle"
  openssl cms -cmsout -print -inform DER -in "${k}/sealed/keys.hmkeys" 2>/dev/null | grep 'id-smime-ct-authEnvelopedData' >/dev/null \
    && ok "the bundle is CMS AuthEnvelopedData (authenticated encryption)" || bad "the bundle is not AuthEnvelopedData"
  [ ! -e "${k}/keys/state/volume.key" ] && ok "sealing did not write into the source KEYS folder" || bad "sealing changed the source folder"

  # 2. unseal into tmpfs: byte-identical, plus a volume key
  fs_is tmpfs; mkdir -p "${k}/ram"
  run "${lib}" hm_unseal_keys "${k}/sealed/keys.hmkeys" "${k}/sealed/unlock.pem" "${k}/ram"
  if [ "${RC}" -eq 0 ] && cmp -s "${k}/keys/tailscale/authkey" "${k}/ram/tailscale/authkey" \
     && cmp -s "${k}/keys/provision.json" "${k}/ram/provision.json"; then ok "unseal into tmpfs restores the folder byte for byte"
  else bad "unseal failed (rc=${RC}): $(cat "${WORK}/run.out")"; fi
  grep -Eq '^[0-9a-f]{64}$' "${k}/ram/state/volume.key" 2>/dev/null && ok "the bundle carries a 256-bit state volume key" || bad "no usable state/volume.key"
  [ ! -e "${k}/ram/.bundle.tar" ] && ok "the decrypted archive is removed after extraction" || bad "the decrypted archive was left behind"

  # 3. a wrong unlock key: refused, nothing extracted
  mkdir -p "${k}/other" "${k}/ram2"; fixture "${k}/otherkeys"
  run "${lib}" hm_seal_keys "${k}/otherkeys" "${k}/other" "${CA[@]}"
  run "${lib}" hm_unseal_keys "${k}/sealed/keys.hmkeys" "${k}/other/unlock.pem" "${k}/ram2"
  [ "${RC}" -ne 0 ] && [ -z "$(ls -A "${k}/ram2")" ] && ok "another bundle's unlock key does not open it, and nothing is written" \
    || bad "wrong key: rc=${RC}, left: $(ls -A "${k}/ram2" | tr '\n' ' ')"

  # 4. a changed byte: refused, nothing extracted (the tag is checked before extraction)
  for where in head middle tail; do
    cp "${k}/sealed/keys.hmkeys" "${k}/t.hmkeys"; local sz off; sz=$(stat -c %s "${k}/t.hmkeys")
    case "${where}" in head) off=400;; middle) off=$((sz / 2));; tail) off=$((sz - 40));; esac
    # Flip the byte (xor 0xff), never overwrite it with a constant: a constant equals the
    # original about 1 time in 256, which leaves the bundle intact and the unseal succeeds.
    local orig; orig=$(dd if="${k}/t.hmkeys" bs=1 skip="${off}" count=1 2>/dev/null | od -An -tu1 | tr -d ' ')
    printf "\\x$(printf '%02x' $(( orig ^ 255 )))" | dd of="${k}/t.hmkeys" bs=1 seek="${off}" conv=notrunc 2>/dev/null
    rm -rf "${k}/ram3"; mkdir -p "${k}/ram3"
    run "${lib}" hm_unseal_keys "${k}/t.hmkeys" "${k}/sealed/unlock.pem" "${k}/ram3"
    [ "${RC}" -ne 0 ] && [ -z "$(ls -A "${k}/ram3")" ] && ok "a byte changed near the ${where} is refused and nothing is extracted" \
      || bad "tampered (${where}): rc=${RC}, left: $(ls -A "${k}/ram3" | tr '\n' ' ')"
  done

  # 5. not tmpfs: refused before decrypting
  fs_is ext4; rm -rf "${k}/disk"; mkdir -p "${k}/disk"
  run "${lib}" hm_unseal_keys "${k}/sealed/keys.hmkeys" "${k}/sealed/unlock.pem" "${k}/disk"
  [ "${RC}" -ne 0 ] && [ -z "$(ls -A "${k}/disk")" ] && grep -q tmpfs "${WORK}/run.out" \
    && ok "a destination on a disk filesystem is refused, naming tmpfs" || bad "disk destination: rc=${RC}: $(cat "${WORK}/run.out")"
  fs_is tmpfs

  # 6. a CA private key in the folder: refused at seal
  fixture "${k}/withca"; cp "${WORK}/ca.key" "${k}/withca/certs/cluster-ca.key"
  run "${lib}" hm_seal_keys "${k}/withca" "${k}/sealedca" "${CA[@]}"
  [ "${RC}" -ne 0 ] && [ ! -e "${k}/sealedca/keys.hmkeys" ] && grep -q 'cluster-ca.key' "${WORK}/run.out" \
    && ok "a CA private key in the KEYS folder is refused by name" || bad "CA key sealed: rc=${RC}: $(cat "${WORK}/run.out")"

  # 7. missing join material: refused at seal
  fixture "${k}/noauth"; rm -f "${k}/noauth/tailscale/authkey"
  run "${lib}" hm_seal_keys "${k}/noauth" "${k}/sealednoauth" "${CA[@]}"
  [ "${RC}" -ne 0 ] && grep -q 'tailscale/authkey' "${WORK}/run.out" && ok "a folder without the pre-auth key is refused at seal" || bad "no authkey: rc=${RC}"

  # 8. an existing bundle is never overwritten
  run "${lib}" hm_seal_keys "${k}/keys" "${k}/sealed" "${CA[@]}"
  [ "${RC}" -ne 0 ] && ok "sealing into a non-empty folder is refused (no overwrite)" || bad "overwrote an existing bundle"

  # 9. hostile archives, sealed with a real unlock key: '..', absolute, symlink
  for kind in dotdot absolute symlink; do
    python3 - "${k}/evil-${kind}.tar" "${kind}" "${k}/ram" <<'PY'
import io, os, sys, tarfile
path, kind, good = sys.argv[1], sys.argv[2], sys.argv[3]
with tarfile.open(path, "w") as t:
    for rel in ("provision.json", "tailscale/authkey", "certs/cluster-ca.crt", "state/volume.key",
                "tls/node.crt", "tls/node.key"):
        data = open(os.path.join(good, rel), "rb").read()
        i = tarfile.TarInfo("./" + rel); i.size = len(data); t.addfile(i, io.BytesIO(data))
    if kind == "dotdot":
        i = tarfile.TarInfo("./../escaped"); i.size = 1; t.addfile(i, io.BytesIO(b"x"))
    elif kind == "absolute":
        i = tarfile.TarInfo("/tmp/escaped"); i.size = 1; t.addfile(i, io.BytesIO(b"x"))
    else:
        i = tarfile.TarInfo("./link"); i.type = tarfile.SYMTYPE; i.linkname = "/etc"; t.addfile(i)
PY
    [ -s "${k}/evil-${kind}.tar" ] || { bad "could not craft the ${kind} archive (the case proves nothing)"; continue; }
    openssl x509 -in "${k}/sealed/unlock.pem" -out "${k}/unlock.crt" 2>/dev/null
    openssl cms -encrypt -binary -aes-256-gcm -in "${k}/evil-${kind}.tar" -outform DER -out "${k}/evil.hmkeys" "${k}/unlock.crt"
    rm -rf "${k}/ram4"; mkdir -p "${k}/ram4"
    run "${lib}" hm_unseal_keys "${k}/evil.hmkeys" "${k}/sealed/unlock.pem" "${k}/ram4"
    [ "${RC}" -ne 0 ] && [ -z "$(ls -A "${k}/ram4")" ] && [ ! -e "${k}/escaped" ] \
      && ok "an archive with a ${kind} entry is refused and nothing is extracted" || bad "${kind}: rc=${RC}, left: $(ls -A "${k}/ram4" | tr '\n' ' '): $(cat "${WORK}/run.out")"
  done

  # 11. the node's mTLS certificate
  if openssl verify -purpose sslclient -CAfile "${WORK}/ca.crt" "${k}/ram/tls/node.crt" >/dev/null 2>&1 \
     && openssl x509 -in "${k}/ram/tls/node.crt" -noout -ext subjectAltName 2>/dev/null | grep 'DNS:ext-node-1' >/dev/null; then
    ok "the bundle carries a client certificate for ext-node-1 that verifies against the mesh CA"
  else bad "no valid node certificate in the bundle"; fi
  if openssl verify -purpose sslserver -CAfile "${WORK}/ca.crt" "${k}/ram/tls/node.crt" >/dev/null 2>&1 \
     && openssl x509 -in "${k}/ram/tls/node.crt" -noout -ext subjectAltName 2>/dev/null | grep 'DNS:hugmesh-agent-gpu-pool.hugmesh-inference.svc' >/dev/null; then
    ok "the node certificate also serves the agent-GPU pool proxy (server auth, the pool Service's name)"
  else bad "the node certificate cannot serve the pool proxy"; fi
  grep -rqF "$(sed -n 2p "${WORK}/ca.key")" "${k}/ram" && bad "the CA private key is inside the unsealed bundle" || ok "the CA private key is not in the bundle"
  run "${lib}" hm_seal_keys "${k}/keys" "${k}/s-wrongca" "${WORK}/ca2.crt" "${WORK}/ca2.key" ext-node-1
  [ "${RC}" -ne 0 ] && [ ! -e "${k}/s-wrongca/keys.hmkeys" ] && grep -q 'not the mesh CA' "${WORK}/run.out" \
    && ok "a CA other than the folder's certs/cluster-ca.crt is refused" || bad "wrong CA: rc=${RC}: $(cat "${WORK}/run.out")"
  run "${lib}" hm_seal_keys "${k}/keys" "${k}/s-wrongkey" "${WORK}/ca.crt" "${WORK}/ca2.key" ext-node-1
  [ "${RC}" -ne 0 ] && grep -q 'not the private key' "${WORK}/run.out" && ok "a CA key that does not match the CA certificate is refused" || bad "wrong CA key: rc=${RC}"
  run "${lib}" hm_seal_keys "${k}/keys" "${k}/s-badname" "${WORK}/ca.crt" "${WORK}/ca.key" 'Ext Node;rm'
  [ "${RC}" -ne 0 ] && grep -q 'not a DNS label' "${WORK}/run.out" && ok "a node name that is not a DNS label is refused" || bad "bad node name: rc=${RC}"
  rm -rf "${k}/forge"; mkdir -p "${k}/forge"; cp -R "${k}/ram/." "${k}/forge/"
  openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "${k}/forge/tls/node.key" -out "${k}/f.csr" -subj "/CN=ext-node-1" >/dev/null 2>&1
  openssl x509 -req -in "${k}/f.csr" -CA "${WORK}/ca2.crt" -CAkey "${WORK}/ca2.key" -CAcreateserial -CAserial "${k}/f.srl" -days 30 -out "${k}/forge/tls/node.crt" >/dev/null 2>&1
  (cd "${k}/forge" && tar -cf - . > "${k}/forge.tar")
  openssl x509 -in "${k}/sealed/unlock.pem" -out "${k}/unlock.crt" 2>/dev/null
  openssl cms -encrypt -binary -aes-256-gcm -in "${k}/forge.tar" -outform DER -out "${k}/forge.hmkeys" "${k}/unlock.crt"
  rm -rf "${k}/ram6"; mkdir -p "${k}/ram6"
  run "${lib}" hm_unseal_keys "${k}/forge.hmkeys" "${k}/sealed/unlock.pem" "${k}/ram6"
  [ "${RC}" -ne 0 ] && [ -z "$(ls -A "${k}/ram6")" ] && grep -q 'does not verify' "${WORK}/run.out" \
    && ok "a node certificate from another CA is refused at unseal and nothing is kept" || bad "forged node cert: rc=${RC}: $(cat "${WORK}/run.out")"

  # 12. the token's options travel inside the bundle
  rm -rf "${k}/s-ai" "${k}/ram7"; mkdir -p "${k}/ram7"
  run "${lib}" hm_seal_keys "${k}/keys" "${k}/s-ai" "${CA[@]}" --edge-ai --gpu all --gpu-share 30 --memory 12g
  run "${lib}" hm_unseal_keys "${k}/s-ai/keys.hmkeys" "${k}/s-ai/unlock.pem" "${k}/ram7"
  if [ "${RC}" -eq 0 ] && python3 -c 'import json,sys; o=json.load(open(sys.argv[1])); sys.exit(0 if o["edge_ai"]["enabled"] and o["gpu"]["share_percent"]==30 and o["limits"]["memory"]=="12g" else 1)' "${k}/ram7/extension.json"; then
    ok "the options chosen at mint (edge AI, a 30% GPU share, 12g) are inside the bundle"
  else bad "options did not reach the bundle: rc=${RC}: $(cat "${WORK}/run.out")"; fi
  cmp -s "${k}/s-ai/extension.public.json" "${k}/ram7/extension.json" \
    && ok "the seal writes the options in the clear too (extension.public.json), equal to the sealed copy" || bad "no or different extension.public.json"
  run "${lib}" hm_seal_keys "${k}/keys" "${k}/s-badopt" "${CA[@]}" --edge-ai
  [ "${RC}" -ne 0 ] && [ ! -e "${k}/s-badopt/keys.hmkeys" ] && grep -q 'needs a GPU' "${WORK}/run.out" \
    && ok "an invalid option (edge AI without a GPU) stops the seal; no bundle is written" || bad "bad option sealed: rc=${RC}: $(cat "${WORK}/run.out")"
  # a bundle whose extension.json was edited to an invalid share is refused at unseal
  rm -rf "${k}/edit"; mkdir -p "${k}/edit"; cp -R "${k}/ram7/." "${k}/edit/"
  python3 -c 'import json,sys; p=sys.argv[1]; o=json.load(open(p)); o["gpu"]["share_percent"]=250; json.dump(o,open(p,"w"))' "${k}/edit/extension.json"
  (cd "${k}/edit" && tar -cf - . > "${k}/edit.tar")
  openssl x509 -in "${k}/s-ai/unlock.pem" -out "${k}/unlock-ai.crt" 2>/dev/null
  openssl cms -encrypt -binary -aes-256-gcm -in "${k}/edit.tar" -outform DER -out "${k}/edit.hmkeys" "${k}/unlock-ai.crt"
  rm -rf "${k}/ram8"; mkdir -p "${k}/ram8"
  run "${lib}" hm_unseal_keys "${k}/edit.hmkeys" "${k}/s-ai/unlock.pem" "${k}/ram8"
  [ "${RC}" -ne 0 ] && [ -z "$(ls -A "${k}/ram8")" ] \
    && ok "a bundle with an invalid extension.json is refused at unseal and nothing is kept" || bad "edited options accepted: rc=${RC}"

  # 10. two seals of one folder get different volume keys
  rm -rf "${k}/s2" "${k}/ram5"; mkdir -p "${k}/ram5"
  run "${lib}" hm_seal_keys "${k}/keys" "${k}/s2" "${CA[@]}"
  run "${lib}" hm_unseal_keys "${k}/s2/keys.hmkeys" "${k}/s2/unlock.pem" "${k}/ram5"
  [ "${RC}" -eq 0 ] && ! cmp -s "${k}/ram/state/volume.key" "${k}/ram5/state/volume.key" \
    && ok "each seal makes a new volume key" || bad "two seals share a volume key (rc=${RC})"
}

echo "== mesh-extension sealed KEYS bundle =="
suite "${LIB}"

echo "-- OpenSSL releases no plaintext before the GCM tag verifies --"
# The library decrypts the whole bundle into a file and checks it before extracting, but it
# also relies on OpenSSL 3 writing NOTHING when the tag fails (measured: rc 4, 0 bytes, for a
# 3 MB bundle changed in the middle or at the end). If an OpenSSL ever streams unverified
# plaintext, this goes red.
head -c 3000000 /dev/urandom > "${WORK}/big.bin"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-384 -nodes -keyout "${WORK}/u.key" -out "${WORK}/u.crt" \
  -days 1 -subj "/CN=probe" >/dev/null 2>&1
openssl cms -encrypt -binary -aes-256-gcm -in "${WORK}/big.bin" -outform DER -out "${WORK}/big.cms" "${WORK}/u.crt"
sz=$(stat -c %s "${WORK}/big.cms")
for off in $((sz / 2)) $((sz - 40)); do
  # Flip the byte, never write a fixed one: the ciphertext is random, so a fixed value is
  # already there once in 256 runs and nothing changes.
  python3 -c 'import sys; b=bytearray(open(sys.argv[1],"rb").read()); b[int(sys.argv[3])]^=0xFF; open(sys.argv[2],"wb").write(b)' \
    "${WORK}/big.cms" "${WORK}/t.cms" "${off}"
  cmp -s "${WORK}/big.cms" "${WORK}/t.cms" && bad "byte ${off} was not changed, so this case proves nothing"
  rm -f "${WORK}/t.out"
  openssl cms -decrypt -binary -inform DER -in "${WORK}/t.cms" -inkey "${WORK}/u.key" -recip "${WORK}/u.crt" -out "${WORK}/t.out" 2>/dev/null; orc=$?
  [ "${orc}" -ne 0 ] && [ ! -s "${WORK}/t.out" ] && ok "changed at byte ${off} of ${sz}: OpenSSL fails and writes no plaintext"     || bad "changed at byte ${off}: rc=${orc}, $(stat -c %s "${WORK}/t.out" 2>/dev/null || echo 0) bytes written"
done

echo "-- the CLI --"
fixture "${WORK}/cli-keys"
out="$(bash "${SEAL}" "${WORK}/cli-keys" "${WORK}/cli-out" "${CA[@]}" 2>&1)"; rc=$?
[ "${rc}" -eq 0 ] && [ -s "${WORK}/cli-out/keys.hmkeys" ] && ok "scripts/seal-mesh-extension-keys.sh seals a folder" || bad "CLI: rc=${rc}: ${out}"
grep -q "${AUTHKEY}" <<<"${out}" && bad "the CLI printed the pre-auth key" || ok "the CLI prints no key material"
bash "${SEAL}" >/dev/null 2>&1; [ "$?" -eq 2 ] && ok "the CLI without arguments prints usage and exits 2" || bad "CLI usage exit"

# ── negative controls: each guard removed from a COPY must turn the suite red ──
echo "-- negative controls --"
control() { # <label> <python replace: old> <new>
  local label="$1" old="$2" new="$3" m="${WORK}/mut-${1}/keys-bundle.sh"
  mkdir -p "${WORK}/mut-${1}" && cp "$(dirname "${LIB}")/extension_options.py" "${WORK}/mut-${1}/"
  python3 - "${LIB}" "${m}" "${old}" "${new}" <<'PY' || { bad "CONTROL ${label}: anchor not found (the control proves nothing)"; return; }
import sys
src, dst, old, new = sys.argv[1:5]
s = open(src, encoding="utf-8").read()
if old not in s: sys.exit(1)
open(dst, "w", encoding="utf-8").write(s.replace(old, new, 1))
PY
  local before="${F}"; P0="${P}"
  suite "${m}" > "${WORK}/mut.out" 2>&1
  local reds; reds="$(grep -c '  FAIL ' "${WORK}/mut.out")"
  F="${before}"; P="${P0}"
  [ "${reds}" -gt 0 ] && ok "CONTROL ${label}: caught (${reds} red)" || bad "CONTROL ${label}: SURVIVED"
}
control tmpfs-check '        tmpfs|ramfs) : ;;' '        *) : ;;'
control path-check 'if [ -n "${bad}" ]; then' 'if false; then'
control ca-match 'if [ -z "${have}" ] || [ "${have}" != "${want}" ]; then' 'if false; then'
control node-cert-check 'if ! hm_check_node_cert "${dest}" || ! hm_check_extension "${dest}"; then' 'if ! hm_check_extension "${dest}"; then'
control options-check 'if ! hm_check_node_cert "${dest}" || ! hm_check_extension "${dest}"; then' 'if ! hm_check_node_cert "${dest}"; then'
control ca-key-refusal 'if [ -n "${ca_key}" ]; then' 'if false; then'

echo
echo "${P} passed, ${F} failed"
[ "${F}" -eq 0 ]
