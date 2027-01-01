#!/usr/bin/env bash
# gen-provision-keys.sh — populate a KEYS provisioning directory with real
# secrets (SSH keypair + crypt(3) password hashes — yescrypt where the host
# supports it, SHA-512 crypt fallback) by editing copies of the templates.
# Output is a ready-to-write directory you hand to make-keys-usb.sh.
#
# In-UI SSH-terminal key model (default ON; GEN_DEVICE_SSH=false to skip), it ALSO
# mints, per device, the two keypairs the BFF-dialed in-UI SSH terminal needs:
#   keys-out/ssh/host/ssh_host_ecdsa_key{,.pub}  device sshd HOST keypair, BAKED
#       into the image by provision_ssh_host_keys() (stable host id the BFF PINS).
#   keys-out/ssh/<dial_user>.authorized_keys       BFF DIAL PUBLIC key (baked into
#       the dial user's authorized_keys so the BFF can auth) — PUBLIC only.
#   keys-out/vault-seed/device/<id>/ssh/dial_private_key   BFF DIAL PRIVATE key —
#       ⇒ VAULT ONLY. NEVER baked into an image, NEVER bundled onto the KEYS stick
#       (make-keys-usb.sh strips vault-seed/), NEVER logged. The per-device
#       ExternalSecret (specs/cluster/.../device-ssh-externalsecret.tpl.yaml)
#       mounts it into the BFF.
#   keys-out/vault-seed/device/<id>/ingest.json    NON-secret metadata (host_key_fp,
#       dial_pub_fp, dial_user, public keys) the image-gen Job POSTs to the BFF.
#
# No root required. Requires: jq, openssl, ssh-keygen, python3.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

# Shared /etc/shadow password-KDF helper (ph_crypt_hash): yescrypt ($y$) where
# the host libcrypt provably supports it, SHA-512 crypt ($6$) fallback.
# shellcheck source=scripts/_passhash-lib.sh
source "${SCRIPT_DIR}/_passhash-lib.sh"
# THE role vocabulary (scripts/_roles-lib.sh). -r here names a KEYS PROFILE, which is
# a different (smaller) axis than a node ROLE — but an operator reads a role off a
# builder banner and types it here, so a role token now folds to its profile through
# the ONE HUGMESH_ROLE_KEYPROFILE table instead of being rejected.
# shellcheck source=scripts/_roles-lib.sh
source "${SCRIPT_DIR}/_roles-lib.sh"

# brand.conf / brands/<BRAND>.conf may set CA_CERT/CA_KEY/CA_KEY_PASS (and BRAND).
# Source them so the pki-role kubeadm-CA seeding decision below sees a CA set via
# a profile; env + CLI flags (parsed later) still take precedence.
# A MISSING brand.conf is fine (it is optional); a PRESENT one that fails to
# source is FATAL — silently continuing would bake the wrong brand/CA.
if [ -f "${REPO_DIR}/brand.conf" ]; then
  # shellcheck disable=SC1091
  . "${REPO_DIR}/brand.conf" \
    || { echo "ERROR: failed to source ${REPO_DIR}/brand.conf — fix or remove it (refusing to bake the wrong brand/CA)" >&2; exit 1; }
fi
if [ -n "${BRAND:-}" ] && [ -f "${REPO_DIR}/brands/${BRAND}.conf" ]; then
  # shellcheck disable=SC1090
  . "${REPO_DIR}/brands/${BRAND}.conf" \
    || { echo "ERROR: failed to source ${REPO_DIR}/brands/${BRAND}.conf" >&2; exit 1; }
fi

OUT_DIR="${REPO_DIR}/keys-out"
TEMPLATE="${REPO_DIR}/keys-template"
ADMIN="admin"
ROLE="pki"
RANDOM_PW=false

# ── Root password (OPTIONAL, default OFF — hardened posture) ────────
# By DEFAULT no root password is generated: root login is LOCKED on the image
# (the pki users.json carries .root.locked=true -> provision.sh runs `passwd -l
# root`, no hash) and the worker break-glass key is the only path in. Only when
# GEN_ROOT_PASSWORD=true (env / brand.conf) or --root-password is passed do we
# generate a root password and store it SALTED+HASHED in users.json — NEVER
# echoed in plaintext. Precedence: built-in (false) < brand.conf < CLI flag.
GEN_ROOT_PASSWORD="${GEN_ROOT_PASSWORD:-false}"

# ── Superadmin sudo (ALWAYS on for the privileged user; password-gated) ─────
# The privileged login/SSH user on the PRIMARY images is the SUPERADMIN, and
# with root login LOCKED by default sudo is its ONLY escalation path — so the
# generated users.json ALWAYS grants that user sudo (provision.sh writes
# /etc/sudoers.d/10-<user>). By DEFAULT sudo is PASSWORD-GATED (the device/
# superadmin password), NOT NOPASSWD. Set SUDO_NOPASSWD=true (env/brand.conf) or
# pass --sudo-nopasswd to opt into NOPASSWD. Precedence: built-in (false) <
# brand.conf < CLI flag.
# TODO(admin-mesh-extension): when the image_builder admin mesh-extension build
# path lands, that flow likewise grants the building ADMIN host-scoped sudo
# (same users.json .sudo=true mechanism, scoped to the admin's domain).
SUDO_NOPASSWD="${SUDO_NOPASSWD:-false}"
CLUSTER_SECRETS="${CLUSTER_SECRETS:-false}"   # --cluster-secrets: mint this mesh's application secrets onto the pki stick
TEST_ADMIN="${TEST_ADMIN:-}"            # NAME:PUBKEY_FILE (--test-admin): key-only admin for test images

# ── Optional mail + OAuth creds (ABSENT BY DEFAULT) ─────────────────
# Source, in order: an existing keys USB (KEYS/secrets/mail.json + an optional
# KEYS/secrets/dkim-private.key) pointed at by KEYS_SRC; else an interactive
# prompt (the same 10s `read -t 10` pattern as the password hashes); else EMPTY
# (mail/providers disabled). Set NONINTERACTIVE=1 (or pass --random) to skip the
# prompt and leave them empty. The brand's MAIL_PROVIDER (brand.conf) supplies
# the default provider name. These end up in keys-out/secrets/{mail.json,
# dkim-private.key} + a combined cluster-creds.json that gen-cluster-secrets.sh
# reads (KEYS_FILE) — so the keys USB can CARRY the mail/OAuth creds.
KEYS_SRC="${KEYS_SRC:-}"            # path to an existing KEYS tree to copy creds FROM
NONINTERACTIVE="${NONINTERACTIVE:-}"
MAIL_PROVIDER="${MAIL_PROVIDER:-protonmail}"

# Optional egress-VPN provider configs to stage onto KEYS/vpn/<domain>/. Secrets
# (a WireGuard .conf / OpenVPN .ovpn carries the private key) — NEVER generated,
# only COPIED from an out-of-band source dir. VPN_SRC may hold the configs flat
# (copied under the node's own domain) or already laid out as <domain>/<file>.
# VPN_DOMAIN is the node's own brand domain (else CLUSTER_DOMAIN / brand.conf).
VPN_SRC="${VPN_SRC:-}"              # dir of provider .conf/.ovpn to stage (own domain)
VPN_DOMAIN="${VPN_DOMAIN:-${CLUSTER_DOMAIN:-}}"

# ── Phase 7: foreign-mesh trust store (cross-mesh base admission, PUBKEYS ONLY) ─
# Dir of <mesh-id>.ed25519.pub PUBLIC verifying halves to stage onto the KEYS
# bundle so scripts/ingest-foreign-base.sh can admit those meshes' bases (no TOFU).
FOREIGN_MESH_TRUST_SRC="${FOREIGN_MESH_TRUST_SRC:-}"

# ── Orchestration superdomain (permanently INTERNAL; distinct from CLUSTER_DOMAIN) ──
# The MagicDNS base_domain every mesh node joins. Written into the GENERATED
# provision.json's .mesh.magic_dns_domain (+ derived .mesh.cp_dns_name); provision.sh
# (specs/etc/keys-provision/provision.sh) consumes it as headscale dns.base_domain and
# the kubeadm controlPlaneEndpoint — so ALL mesh nodes really join it, with ZERO
# image-side / builder-flag changes (the KEYS channel, design §2.7).
# PERMANENTLY INTERNAL (invariant I7): unlike CLUSTER_DOMAIN (the PUBLIC apex the
# go-live wizard flips to a real domain), the superdomain is NEVER go-live-flipped and
# never public. Default: <BRAND>.internal (matches the Studio's effective_superdomain()
# = superdomain or f"{brand}.internal"; brand default 'hugmesh' => hugmesh.internal).
# Override with SUPERDOMAIN (env/brand.conf) or --superdomain to pin an explicit
# internal zone. Precedence: built-in (<brand>.internal) < env/brand.conf < CLI flag.
SUPERDOMAIN="${SUPERDOMAIN:-}"

# ── The pki node's LAN address (LAN-first control plane, before go-live) ────────
# A worker's first boot happens before any public name exists, so it dials the pki
# node's headscale on the LAN (provision.sh resolve_control_endpoint). That only
# works when the address is REAL and does not move: give the pki a static IP or a
# DHCP reservation and pass it here. It is stamped on EVERY stick as
# provision.json .mesh.pki_lan_ip (the confirmed address the worker dials before
# go-live) and as the pki row of .nodes[] (/etc/hosts, the control-plane name).
# No mDNS: a name that only resolves on some LANs is not an address a worker can
# rely on at first boot. Unset, nothing is stamped and the template's example pki
# row (10.0.0.10) is left as it is — with a warning. (env: PKI_LAN_IP)
PKI_LAN_IP="${PKI_LAN_IP:-}"
# ── headscale DERP relay: public Tailscale map OPT-IN (default OFF) ─────────────
# The pki node's headscale runs its EMBEDDED DERP relay with no public map, so the
# mesh starts and relays offline (docs/HEADSCALE-DERP.md). HEADSCALE_PUBLIC_DERP=true
# (env/brand.conf) or --headscale-public-derp stamps provision.json
# .headscale.public_derp=true, and keys-provision then ALSO lists Tailscale's public
# map. Left unset, the key is not written, so an image baked with the builders'
# --headscale-public-derp keeps its own choice. Precedence: built-in (off) <
# env/brand.conf < CLI flag.
HEADSCALE_PUBLIC_DERP="${HEADSCALE_PUBLIC_DERP:-false}"

# ── Mesh control over Tor (OPT-IN, default lan; docs/MESH-CONTROL-OVER-TOR.md) ───
# lan (default) writes nothing new. lan+onion | onion stamp provision.json .mesh
# control_transport / control_name / control_onion on every stick, and put the pki's
# dedicated CONTROL onion key on the PKI STICK ONLY
# (headscale/control-onion/, 0600). Operator decision 2026-11-11: the key is minted
# HERE, at KEYS time, on the build host — workers can only know the onion before their
# first boot that way. Every role's run takes the SAME --mesh-control-onion-dir: the
# first run mints into it (only with the explicit --mesh-control-onion-mint consent),
# every later run reuses it, a run never mints over an existing address. Delete the
# secret key from that directory once every stick is made (this script says so).
# The control name defaults to hs.<first superdomain label>-control.<rest>
# (hugmesh.internal -> hs.hugmesh-control.internal) and must lie OUTSIDE the superdomain:
# headscale 0.23.0 refuses to START when its server_url contains dns.base_domain (the
# superdomain) as a substring — measured on the pinned image, e.g. hs.hugmesh.internal
# under hugmesh.internal, and even hs.hugmesh.internal under mesh.internal.
MESH_CONTROL_TRANSPORT="${MESH_CONTROL_TRANSPORT:-lan}"
MESH_CONTROL_NAME="${MESH_CONTROL_NAME:-}"
MESH_CONTROL_ONION_DIR="${MESH_CONTROL_ONION_DIR:-}"
MESH_CONTROL_ONION_MINT="${MESH_CONTROL_ONION_MINT:-false}"
# Optional: a container image that carries tor, used when this computer has no tor.
MESH_CONTROL_TOR_IMAGE="${MESH_CONTROL_TOR_IMAGE:-}"

# ── In-UI SSH-terminal key model: per-device sshd HOST + BFF DIAL keypairs ──────
# The in-UI SSH terminal lets the BFF dial a device over the tailnet to drive an
# operator console. That needs TWO per-device keypairs minted here, off-image-build:
#   * a device sshd HOST keypair — baked into the image (the protected
#     provision_ssh_host_keys() installs it at /etc/ssh/), so the device presents a
#     STABLE host identity the BFF can PIN (closing TOFU).
#   * a BFF DIAL keypair — its PUBLIC half goes into the device's authorized_keys
#     (so the BFF can auth as the dial user); its PRIVATE half goes to Vault ONLY,
#     mounted into the BFF per device. The private half is NEVER baked into an image
#     and NEVER bundled onto a downloadable key-USB image leg.
# Default ON for every role (each image is one device). Set GEN_DEVICE_SSH=false to
# skip (e.g. a non-device keys bundle). DEVICE_ID names the Vault-seed/ingest path
# (default: a random short id). DIAL_USER is the unprivileged login the BFF dials as.
# Precedence: built-in < env/brand.conf < CLI flag.
GEN_DEVICE_SSH="${GEN_DEVICE_SSH:-true}"
DEVICE_ID="${DEVICE_ID:-}"          # stable per-device id (Vault path segment); auto if empty
DIAL_USER="${DIAL_USER:-bff-dial}"  # unprivileged login the BFF dials in AS

# Optional EXISTING CA to use as the issuer for the generated mTLS certs (passed
# through to gen-keystores.sh). May also be set via env or brand.conf / brands/.
CA_CERT="${CA_CERT:-}"
CA_KEY="${CA_KEY:-}"
CA_KEY_PASS="${CA_KEY_PASS:-}"
# Domain CA keys (Studio step "Domain CA keys"): write the CA key onto the pki stick
# for Vault, keep kubeadm on its own CA, and add PUBLIC trust certificates to every
# stick. All three default OFF, so a run without the flags is unchanged.
CA_KEY_TO_STICK="${CA_KEY_TO_STICK:-false}"
KUBEADM_CA="${KUBEADM_CA:-true}"
TRUST_CERTS=()

usage() {
cat <<EOF
Usage: $0 [OPTIONS]

  Builds a filled-in KEYS directory (default: ${OUT_DIR}) from the template,
  generating an SSH keypair and salted crypt(3) password hashes (yescrypt
  where the host supports it, SHA-512 crypt fallback).

Options:
  -o, --out DIR       Output directory. Default: ${OUT_DIR}
  -t, --template DIR  Template to copy. Default: ${TEMPLATE}
  -u, --admin NAME    Admin username. Default: admin
  -r, --role ROLE     A KEYS PROFILE: pki | backend | frontend | host |
                      control-plane-additional | mesh-extension. Default: pki
                      A node ROLE token is also accepted and folded to its profile
                      (backend-gpu->backend, omnibus->pki, edge-ai->host, generic->
                      host, and every old spelling of those) — one vocabulary, see
                      scripts/_roles-lib.sh. The six profile names above always mean
                      the PROFILE: "-r host" is still the plain worker profile, never
                      the backend-gpu role that spells itself "host" on the CLI.
                      (control-plane-additional = a 2nd/3rd HA control-plane that
                       kubeadm join --control-plane's the existing cluster)
                      (mesh-extension = an ADMIN-owned Layer-B registry-ENFORCED
                       node — the ONLY role that emits KEYS/device-registry/ and
                       selects owner_type=ADMIN sshd enforcement)
                      pki = FULL config + default user accounts; workers = KEYS ONLY (no users.json).
      --registry-pub FILE  Layer-B (mesh-extension role): the BAKED public verifying
                      half of the BFF device-registry signing key (PEM or base64
                      X.509 SPKI DER). NEVER a private key. Absent => a PLACEHOLDER
                      is written that fails CLOSED until replaced on the key-USB.
                      (env: REGISTRY_PUB / REGISTRY_PUB_FILE)
      --registry-pub-pq FILE  Layer-B (mesh-extension role): the ML-DSA-87 public half
                      of the same signer (PEM or base64 SPKI DER; needs OpenSSL 3.5).
                      A node that gets it accepts only exports carrying BOTH
                      signatures, so admin-bff must already sign with it. Absent =>
                      Ed25519 alone. (env: REGISTRY_PUB_PQ_FILE)
      --random        Generate random passwords instead of prompting (hashes are
                      written to the key-USB config; NOT echoed in plaintext).
      --cluster-secrets
                      pki only: ALSO make this mesh's application secrets (sign-in,
                      databases) and put them on this stick as vault/secrets.json.
                      Without it they come from keys-out/vault, if you made them there
                      with gen-cluster-secrets.sh. (env: CLUSTER_SECRETS=true)
      --test-admin NAME:PUBKEY_FILE
                      ALSO write a second administrator that logs in by this SSH
                      public key only (no password; sudo without one), on any role.
                      For automated testing: only images built with --env test
                      create it, a prod image refuses. (env: TEST_ADMIN)
      --root-password Generate a ROOT password too (default: NO root password —
                      root login is LOCKED on the image). When set, the root
                      password is stored SALTED+HASHED in users.json (key-USB),
                      never printed. (env/brand.conf: GEN_ROOT_PASSWORD=true)
      --sudo-nopasswd The privileged (superadmin/admin) user ALWAYS gets sudo —
                      with root login locked, sudo is its escalation path. By
                      default sudo is PASSWORD-GATED; this flag makes it NOPASSWD.
                      (env/brand.conf: SUDO_NOPASSWD=true)
      --ca-cert FILE  Use an EXISTING CA cert (PEM) as the issuer for the mTLS
                      certs (forwarded to gen-keystores.sh). Default: self-signed.
      --ca-key FILE   Private key for --ca-cert (PEM; may be encrypted).
      --ca-key-pass V Passphrase for --ca-key (prefer CA_KEY_PASS env over this).
                      On a NON-pki profile --ca-cert is written to the stick as
                      certs/cluster-ca.crt (the certificate only, re-encoded by
                      openssl x509, so a combined cert+key file never carries its
                      key there); --ca-key is ignored there.
      --ca-key-to-stick  pki profile only: ALSO write the CA private key to
                      certs/cluster-ca.key (unencrypted, 0600) so first boot hands
                      the pair to Vault pki_int as its signing CA. Without it Vault
                      makes a DEV root. (env: CA_KEY_TO_STICK=true)
      --no-kubeadm-ca Do NOT seed the CA as kubeadm's CA (kubernetes/pki/ca.*):
                      kubeadm keeps its own CA and the CA key is not copied there.
                      (env: KUBEADM_CA=false)
      --trust-cert NAME=FILE  Add a PUBLIC CA certificate to the stick as
                      certs/NAME.crt (any profile; repeatable). keys-provision puts
                      every certs/*.crt into the node's trust store. A FILE holding
                      a private key is refused. NAME: lower-case letters, digits,
                      '.', '-'; "cluster-ca" is reserved for --ca-cert.
      --keys-src DIR  Existing KEYS tree to copy OPTIONAL mail/OAuth creds FROM
                      (DIR/secrets/mail.json + DIR/secrets/dkim-private.key). If
                      absent, the pki role PROMPTS for mail creds (10s timeout);
                      decline/empty => mail stays disabled. (env: KEYS_SRC)
      --vpn-src DIR   Egress-VPN: stage provider .conf/.ovpn configs onto
                      KEYS/vpn/<domain>/ (own domain ONLY). The configs are
                      SECRETS (private VPN key) — COPIED verbatim 0600, NEVER
                      generated. DIR may hold the files flat or under a <domain>/
                      subdir. (env: VPN_SRC)
      --vpn-domain D  Egress-VPN: the node's OWN brand domain for --vpn-src
                      (else CLUSTER_DOMAIN). (env: VPN_DOMAIN)
      --foreign-mesh-trust DIR  Phase 7 cross-mesh: stage the foreign-mesh trust
                      store from DIR/<mesh-id>.ed25519.pub (PUBLIC verifying halves
                      ONLY) onto KEYS/mesh-trust/<mesh-id>/foreign-provenance-pub.ed25519
                      — the EXACT path + base64-SPKI-DER form scripts/ingest-foreign-
                      base.sh resolves a pinned pubkey from (MESH_TRUST_STORE /
                      --trust-store, default keys-template/mesh-trust). Every file is
                      validated as an Ed25519 PUBLIC key and NORMALISED to base64 SPKI
                      DER; a private key or garbage ABORTS. Admitting a new foreign
                      mesh is exactly this deliberate out-of-band pubkey add (explicit
                      trust, never TOFU). Absent => nothing staged and foreign-base
                      ingestion stays impossible (fail-closed).
                      (env: FOREIGN_MESH_TRUST_SRC)
      --superdomain D Orchestration superdomain: the mesh MagicDNS base_domain every
                      node joins, written into provision.json .mesh.magic_dns_domain
                      (+ derived .mesh.cp_dns_name). PERMANENTLY INTERNAL — never
                      go-live-flipped, distinct from CLUSTER_DOMAIN (the public apex).
                      Default: <BRAND>.internal. (env/brand.conf: SUPERDOMAIN)
      --device-id ID  In-UI SSH terminal: stable per-device id used as the Vault
                      path / ingest-metadata segment for this device's host + dial
                      key material. Default: a random short id. (env: DEVICE_ID)
      --dial-user U   In-UI SSH terminal: the unprivileged login the BFF dials in
                      AS (its authorized_keys gets the dial PUBLIC key). Default:
                      bff-dial. (env: DIAL_USER)
      --no-device-ssh In-UI SSH terminal: skip generating the per-device sshd HOST
                      keypair + BFF DIAL keypair + ingest metadata (default: ON —
                      each image is one device). (env: GEN_DEVICE_SSH=false)
      --pki-ip ADDR   The pki node's LAN IPv4 address — a STATIC IP or a DHCP
                      reservation (RFC1918: 10/8, 172.16/12, 192.168/16). Stamped as
                      provision.json .mesh.pki_lan_ip and the pki row of .nodes[] on
                      every stick, so a worker dials the pki on the LAN before go-live
                      instead of a public HEADSCALE_URL that cannot answer yet.
                      (env: PKI_LAN_IP)
      --headscale-public-derp  ALSO list Tailscale's public DERP map in the pki
                      node's headscale (provision.json .headscale.public_derp=true).
                      Default OFF: headscale's embedded relay only, so the mesh starts
                      and relays offline. (env/brand.conf: HEADSCALE_PUBLIC_DERP=true)
      --mesh-control-transport lan|lan+onion|onion
                      How a node reaches the control plane on first boot (OPT-IN,
                      default lan). lan+onion / onion: every node dials one stable
                      name (--mesh-control-name) through a node-local relay that
                      prefers the pki on the LAN (lan+onion; needs --pki-ip) and falls
                      back to the pki's control onion. Needs --mesh-control-onion-dir.
                      (env: MESH_CONTROL_TRANSPORT)
      --mesh-control-name NAME   The stable control name. Default
                      hs.<first superdomain label>-control.<rest>, e.g.
                      hs.hugmesh-control.internal. It must NOT contain the superdomain
                      (headscale refuses to start with such a server_url).
      --mesh-control-onion-dir DIR   The control onion key directory, the SAME for
                      every role's run; its key goes onto the pki stick only.
      --mesh-control-onion-mint  Consent to create the control onion key on THIS
                      computer when DIR has none (needs tor here, or
                      MESH_CONTROL_TOR_IMAGE). Never re-mints an existing key.
  -h, --help          Show this help.

  Mail/OAuth creds are OPTIONAL and ABSENT BY DEFAULT. NONINTERACTIVE=1 (or
  --random) skips the prompt and leaves them empty (no SMTP / providers wired).

  CA_CERT / CA_KEY / CA_KEY_PASS may also come from the env or brand.conf /
  brands/<BRAND>.conf. When a CA is provided, the pki role also seeds it as the
  kubeadm CA (kubernetes/pki/ca.{crt,key}) so the control plane shares it.

Then write the stick:  sudo ./scripts/make-keys-usb.sh /dev/sdX ${OUT_DIR}
EOF
exit "${1:-0}"
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -o|--out)      OUT_DIR="$2"; shift 2 ;;
        -t|--template) TEMPLATE="$2"; shift 2 ;;
        -u|--admin)    ADMIN="$2"; shift 2 ;;
        --test-admin)  TEST_ADMIN="$2"; shift 2 ;;
        --cluster-secrets) CLUSTER_SECRETS=true; shift ;;
        -r|--role)     ROLE="$2"; shift 2 ;;
        --random)      RANDOM_PW=true; shift ;;
        --root-password) GEN_ROOT_PASSWORD=true; shift ;;
        --sudo-nopasswd) SUDO_NOPASSWD=true; shift ;;
        --ca-cert)     CA_CERT="$2"; shift 2 ;;
        --ca-key)      CA_KEY="$2"; shift 2 ;;
        --ca-key-pass) CA_KEY_PASS="$2"; shift 2 ;;
        --ca-key-to-stick) CA_KEY_TO_STICK=true; shift ;;
        --no-kubeadm-ca) KUBEADM_CA=false; shift ;;
        --trust-cert)  TRUST_CERTS+=("$2"); shift 2 ;;
        --keys-src)    KEYS_SRC="$2"; shift 2 ;;
        --registry-pub-pq) REGISTRY_PUB_PQ_FILE="$2"; shift 2 ;;
        --registry-pub) REGISTRY_PUB_FILE="$2"; shift 2 ;;   # Layer-B: baked verifying key (mesh-extension role)
        --vpn-src)     VPN_SRC="$2"; shift 2 ;;               # egress-VPN: provider .conf/.ovpn to stage (own domain)
        --vpn-domain)  VPN_DOMAIN="$2"; shift 2 ;;            # egress-VPN: the node's own brand domain
        --foreign-mesh-trust) FOREIGN_MESH_TRUST_SRC="$2"; shift 2 ;;  # Phase 7: foreign-mesh PUBLIC verifying keys to stage
        --headscale-public-derp) HEADSCALE_PUBLIC_DERP=true; shift ;;  # ALSO list the public Tailscale DERP map (default: embedded relay only)
        --superdomain) SUPERDOMAIN="$2"; shift 2 ;;          # mesh MagicDNS base_domain (permanently internal); default <BRAND>.internal
        --pki-ip)      PKI_LAN_IP="$2"; shift 2 ;;           # the pki node's static/reserved LAN IPv4 (LAN-first control plane)
        --mesh-control-transport) MESH_CONTROL_TRANSPORT="$2"; shift 2 ;;   # lan (default) | lan+onion | onion
        --mesh-control-name) MESH_CONTROL_NAME="$2"; shift 2 ;;             # stable control name (default hs.<first superdomain label>-control.<rest>)
        --mesh-control-onion-dir) MESH_CONTROL_ONION_DIR="$2"; shift 2 ;;   # shared control-onion key dir (one per mesh)
        --mesh-control-onion-mint) MESH_CONTROL_ONION_MINT=true; shift ;;   # consent: mint the control onion key here
        --device-id)   DEVICE_ID="$2"; shift 2 ;;            # in-UI SSH terminal: per-device Vault-seed path segment
        --dial-user)   DIAL_USER="$2"; shift 2 ;;            # in-UI SSH terminal: unprivileged login the BFF dials as
        --no-device-ssh) GEN_DEVICE_SSH=false; shift ;;      # in-UI SSH terminal: skip host+dial keypair generation
        -h|--help)     usage 0 ;;
        *)             echo "Unknown arg: $1" >&2; usage 1 ;;
    esac
done

# --pki-ip: checked BEFORE anything is built. A dotted-quad IPv4 in an RFC1918 range
# — the tailnet's own 100.64/10, loopback, link-local and public addresses are not a
# LAN address a worker can dial for the control plane.
if [ -n "${PKI_LAN_IP}" ]; then
    _pki_ok=false
    if [[ "${PKI_LAN_IP}" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
        _o1=$((10#${BASH_REMATCH[1]})); _o2=$((10#${BASH_REMATCH[2]}))
        _o3=$((10#${BASH_REMATCH[3]})); _o4=$((10#${BASH_REMATCH[4]}))
        if [ "${_o1}" -le 255 ] && [ "${_o2}" -le 255 ] && [ "${_o3}" -le 255 ] && [ "${_o4}" -le 255 ]; then
            if [ "${_o1}" -eq 10 ] || { [ "${_o1}" -eq 172 ] && [ "${_o2}" -ge 16 ] && [ "${_o2}" -le 31 ]; } \
               || { [ "${_o1}" -eq 192 ] && [ "${_o2}" -eq 168 ]; }; then
                PKI_LAN_IP="${_o1}.${_o2}.${_o3}.${_o4}"   # canonical: no leading zeros
                _pki_ok=true
            fi
        fi
    fi
    if [ "${_pki_ok}" != true ]; then
        echo "ERROR: --pki-ip '${PKI_LAN_IP}' is not a private LAN IPv4 address (10.x, 172.16-31.x or 192.168.x) — give the pki node a static IP or a DHCP reservation on the LAN and pass that" >&2
        exit 1
    fi
    unset _pki_ok _o1 _o2 _o3 _o4
fi
case "${HEADSCALE_PUBLIC_DERP}" in
    true|1|yes|on)     HEADSCALE_PUBLIC_DERP=true ;;
    false|0|no|off|"") HEADSCALE_PUBLIC_DERP=false ;;
    *) echo "ERROR: HEADSCALE_PUBLIC_DERP must be true or false (got '${HEADSCALE_PUBLIC_DERP}')" >&2; exit 1 ;;
esac

# --test-admin: checked BEFORE anything is built. A private key must never land on a stick here.
if [ -n "${TEST_ADMIN}" ]; then
    if ! [[ "${TEST_ADMIN}" =~ ^[a-z_][a-z0-9_-]{0,31}:.+$ ]] || [ "${TEST_ADMIN%%:*}" = root ] || [ "${TEST_ADMIN%%:*}" = "${ADMIN}" ]; then
        echo "ERROR: --test-admin wants NAME:PUBKEY_FILE, with a NAME that is not root or the admin '${ADMIN}'" >&2; exit 1
    fi
    if [ "$(grep -c . "${TEST_ADMIN#*:}" 2>/dev/null)" != 1 ] || ! grep -qE '^(ssh-|ecdsa-|sk-)[^ ]+ [A-Za-z0-9+/=]+' "${TEST_ADMIN#*:}"; then
        echo "ERROR: --test-admin: '${TEST_ADMIN#*:}' is not a file with one SSH PUBLIC key" >&2; exit 1
    fi
fi

# --mesh-control-*: checked BEFORE anything is built.
case "${MESH_CONTROL_TRANSPORT}" in
    lan|lan+onion|onion) ;;
    *) echo "ERROR: --mesh-control-transport must be lan, lan+onion or onion (got '${MESH_CONTROL_TRANSPORT}')" >&2; exit 1 ;;
esac
case "${MESH_CONTROL_ONION_MINT}" in
    true|1|yes|on) MESH_CONTROL_ONION_MINT=true ;;
    *) MESH_CONTROL_ONION_MINT=false ;;
esac
MESH_CONTROL_ONION=""
# The control port every node dials (provision.sh MESH_CONTROL_PORT_DEFAULT): it is in
# the server_url headscale checks against the superdomain.
MESH_CONTROL_PORT=7443
if [ "${MESH_CONTROL_TRANSPORT}" != lan ]; then
    _mc_sd="${SUPERDOMAIN:-${BRAND:-hugmesh}.internal}"; _mc_sd="${_mc_sd,,}"
    if [ -z "${MESH_CONTROL_NAME}" ]; then
        if [[ "${_mc_sd}" == *.* ]]; then MESH_CONTROL_NAME="hs.${_mc_sd%%.*}-control.${_mc_sd#*.}"
        else MESH_CONTROL_NAME="hs.${_mc_sd}-control"; fi
        _mc_named=derived
    else
        _mc_named=given
    fi
    MESH_CONTROL_NAME="${MESH_CONTROL_NAME,,}"
    if ! [[ "${MESH_CONTROL_NAME}" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$ ]] \
       || [[ "${MESH_CONTROL_NAME}" == *.onion ]]; then
        echo "ERROR: --mesh-control-name '${MESH_CONTROL_NAME}' is not a dotted DNS name (and never an .onion)" >&2; exit 1
    fi
    if [[ "https://${MESH_CONTROL_NAME}:${MESH_CONTROL_PORT}" == *"${_mc_sd}"* ]]; then
        if [ "${_mc_named}" = derived ]; then
            echo "ERROR: the default control name '${MESH_CONTROL_NAME}' still contains the superdomain '${_mc_sd}', and headscale refuses to start when its server_url contains the MagicDNS domain — pass --mesh-control-name with a name outside ${_mc_sd} (for example hs.mesh-control.internal)" >&2
        else
            echo "ERROR: --mesh-control-name '${MESH_CONTROL_NAME}' contains the superdomain '${_mc_sd}', and headscale refuses to start when its server_url contains the MagicDNS domain — choose a control name outside ${_mc_sd} (the default is hs.<first label>-control.<rest>)" >&2
        fi
        exit 1
    fi
    unset _mc_sd _mc_named
    if [ "${MESH_CONTROL_TRANSPORT}" = "lan+onion" ] && [ -z "${PKI_LAN_IP}" ]; then
        echo "ERROR: --mesh-control-transport lan+onion needs --pki-ip (the LAN path the relay prefers)" >&2; exit 1
    fi
    [ -n "${MESH_CONTROL_ONION_DIR}" ] || { echo "ERROR: --mesh-control-transport ${MESH_CONTROL_TRANSPORT} needs --mesh-control-onion-dir (the SAME directory for every role's run)" >&2; exit 1; }
    if [ ! -s "${MESH_CONTROL_ONION_DIR}/hostname" ]; then
        if [ "${MESH_CONTROL_ONION_MINT}" != true ]; then
            echo "ERROR: ${MESH_CONTROL_ONION_DIR} holds no control onion yet. Pass --mesh-control-onion-mint to create its key on THIS computer (it goes onto the pki stick only — a change from minting it on the node), or point --mesh-control-onion-dir at the directory the first run used." >&2
            exit 1
        fi
        if [ -e "${MESH_CONTROL_ONION_DIR}/hs_ed25519_secret_key" ]; then
            echo "ERROR: ${MESH_CONTROL_ONION_DIR} has a secret key but no hostname — refusing to mint over it" >&2; exit 1
        fi
        # The mint itself (tor DisableNetwork, or MESH_CONTROL_TOR_IMAGE in docker) is
        # scripts/mint-control-onion.sh, which build-all-roles.sh and the Makefile's
        # docker leg also run BEFORE any image is built.
        MESH_CONTROL_PORT="${MESH_CONTROL_PORT}" MESH_CONTROL_TOR_IMAGE="${MESH_CONTROL_TOR_IMAGE}" \
            bash "${SCRIPT_DIR}/mint-control-onion.sh" "${MESH_CONTROL_ONION_DIR}" || exit 1
    fi
    MESH_CONTROL_ONION="$(tr -d '[:space:]' < "${MESH_CONTROL_ONION_DIR}/hostname")"
    [[ "${MESH_CONTROL_ONION}" =~ ^[a-z2-7]{56}\.onion$ ]] \
        || { echo "ERROR: ${MESH_CONTROL_ONION_DIR}/hostname is not a v3 onion hostname" >&2; exit 1; }
fi

for t in openssl ssh-keygen python3; do
    command -v "$t" >/dev/null || { echo "ERROR: missing tool: $t" >&2; exit 1; }
done

# ── Domain CA trust certificates: check BEFORE anything is built ───────────────
# Each --trust-cert NAME=FILE must name a public certificate and nothing else.
_TRUST_NAME_RE='^[a-z0-9]([a-z0-9.-]{0,120}[a-z0-9])?$'
for _tc in "${TRUST_CERTS[@]}"; do
    _tn="${_tc%%=*}"; _tf="${_tc#*=}"
    if [ "${_tn}" = "${_tc}" ] || [ -z "${_tf}" ]; then
        echo "ERROR: --trust-cert takes NAME=FILE (got '${_tc}')" >&2; exit 1
    fi
    [[ "${_tn}" =~ ${_TRUST_NAME_RE} ]] \
        || { echo "ERROR: --trust-cert name '${_tn}' must be lower-case letters, digits, '.' and '-'" >&2; exit 1; }
    [ "${_tn}" != "cluster-ca" ] \
        || { echo "ERROR: --trust-cert name 'cluster-ca' is reserved (use --ca-cert)" >&2; exit 1; }
    [ -r "${_tf}" ] || { echo "ERROR: --trust-cert file not readable: ${_tf}" >&2; exit 1; }
    # grep -a: a NUL byte must not make grep skip the file and report "no match".
    if grep -a -- 'PRIVATE KEY-----' "${_tf}" >/dev/null; then
        echo "ERROR: --trust-cert ${_tn}: ${_tf} holds a PRIVATE KEY; only public certificates go on every stick" >&2
        exit 1
    fi
    openssl x509 -in "${_tf}" -noout 2>/dev/null \
        || { echo "ERROR: --trust-cert ${_tn}: ${_tf} is not a PEM X.509 certificate" >&2; exit 1; }
done
if [ "${CA_KEY_TO_STICK}" = true ] && { [ -z "${CA_CERT}" ] || [ -z "${CA_KEY}" ]; }; then
    echo "ERROR: --ca-key-to-stick needs --ca-cert and --ca-key" >&2; exit 1
fi
[ -d "${TEMPLATE}" ] || { echo "ERROR: template not found: ${TEMPLATE}" >&2; exit 1; }

# ── Escrow-clobber guard (defense-in-depth) ─────────────────────────────────────
# The `rm -rf ${OUT_DIR}` below rebuilds the bundle from the template — safe for
# everything THIS script mints (all of it regenerates), but OTHER tools escrow
# NON-regenerable secrets under <out>/vault-seed/device/<id>/ too: the MDM
# phone-wizard's enterprise-profile.pass is the passphrase of an already-created
# on-device work profile, and destroying it locks that profile forever. The
# wizard's default --out was moved off keys-out after a real near-collision, but
# an operator can still point both tools at one directory. So: before deleting,
# scan the existing tree for vault-seed/device files this script did NOT create
# (ours are exactly <id>/ssh/dial_private_key{,.pub}, <id>/node-report/client_secret
# and <id>/ingest.json) and
# REFUSE if any exist. Deliberately NO --force override: the escape hatch is the
# operator moving the escrow (or deleting the directory themselves), so the
# destructive step can never happen as a flag-typo side effect.
#
# SCOPE: this guards non-regenerable SECRETS only (the escrow tree), NOT the
# wizard's device *records* (enrollment/mdm/attestation.json) — those regenerate
# by re-running the corresponding verbs, so their loss is recoverable, unlike an
# escrowed profile passphrase. The whitelist patterns are ANCHORED to the exact
# layout our files occupy (device/<id>/ingest.json and device/<id>/ssh/…), so a
# foreign file that merely reuses one of those basenames at some OTHER depth is
# treated as foreign (refused), not silently excused.
# The `[^/]+` in the -regex patterns pins <id> to a SINGLE path component, so
# (unlike a -path glob, whose * spans slashes) a file at some deeper path that
# merely reuses one of our basenames is NOT excused.
if [ -d "${OUT_DIR}/vault-seed/device" ]; then
    FOREIGN_ESCROW="$(find "${OUT_DIR}/vault-seed/device" -mindepth 1 -type f \
        ! -regex '.*/device/[^/]+/ingest\.json' \
        ! -regex '.*/device/[^/]+/ssh/dial_private_key' \
        ! -regex '.*/device/[^/]+/ssh/dial_private_key\.pub' \
        ! -regex '.*/device/[^/]+/node-report/client_secret' \
        2>/dev/null)"
    if [ -n "${FOREIGN_ESCROW}" ]; then
        {
            echo "ERROR: refusing to delete ${OUT_DIR} — vault-seed/device holds escrowed"
            echo "files this script did not create (they do NOT regenerate; e.g. an MDM"
            echo "enterprise-profile passphrase is the ONLY copy that can unlock its"
            echo "on-device profile):"
            printf '%s\n' "${FOREIGN_ESCROW}" | sed 's/^/    /'
            echo "Move them to their owning tool's --out directory (phone-wizard defaults"
            echo "to out/phone-wizard/keys-out/), or pick a different -o/--out for this"
            echo "run. If you truly mean to destroy them, delete ${OUT_DIR} yourself first."
        } >&2
        exit 1
    fi
fi

# Fold a node ROLE onto its KEYS PROFILE. The six profile names are matched FIRST
# and pass through untouched: `host` is a profile here (provision.host.json, the
# plain worker) and must not be re-pointed at `backend` just because the x86 CLI also
# accepts `host` as a spelling of the backend-gpu role. Only a token that is NOT a
# profile is looked up in HUGMESH_ROLE_KEYPROFILE.
case "${ROLE}" in
    pki|backend|frontend|host|control-plane-additional|mesh-extension) : ;;
    *)
        _kp="$(hugmesh_role_keyprofile "$(hugmesh_role_canonicalize "${ROLE}" || echo "${ROLE}")" || true)"
        if [ -n "${_kp}" ]; then
            echo "==> --role '${ROLE}' is a node role; using its KEYS profile '${_kp}'" >&2
            ROLE="${_kp}"
        fi ;;
esac
echo "==> Building ${OUT_DIR} from ${TEMPLATE} (role=${ROLE})"
rm -rf "${OUT_DIR}"
cp -r "${TEMPLATE}" "${OUT_DIR}"
find "${OUT_DIR}" -name 'README.md' -delete 2>/dev/null || true

case "${ROLE}" in
    pki) : ;;  # provision.json is already the pki example (full config + users)
    backend|frontend|host)
        cp "${OUT_DIR}/examples/provision.${ROLE}.json" "${OUT_DIR}/provision.json" ;;
    control-plane-additional)
        # Additional HA control-plane: kubeadm join --control-plane (needs the
        # first CP's token + ca_cert_hash + certificate_key + shared kubernetes/pki).
        cp "${OUT_DIR}/examples/provision.control-plane-additional.json" "${OUT_DIR}/provision.json" ;;
    mesh-extension)
        # ADMIN-owned mesh-extension node (Layer-B registry-ENFORCED). Today the
        # admin image_builder path is the documented TODO, so we reuse the `host`
        # worker manifest as the base (KEYS-only, joins the mesh) and stamp the
        # device_registry block below so provision_device_registry() selects
        # owner_type=ADMIN. This is the ONLY role that emits KEYS/device-registry/.
        cp "${OUT_DIR}/examples/provision.host.json" "${OUT_DIR}/provision.json" ;;
    *) echo "ERROR: --role must be a KEYS profile (pki|backend|frontend|host|control-plane-additional|mesh-extension) or a node role that maps to one (${HUGMESH_ROLES_CANONICAL}); got '${ROLE}'" >&2; exit 1 ;;
esac
rm -rf "${OUT_DIR}/examples"

# The keys-template ships a device-registry/ doc dir (its README is deleted with
# the others above). Remove the now-empty dir for EVERY role except the ADMIN
# mesh-extension role (which repopulates it below) so SUPERADMIN/primary keys-out
# carry NO device-registry material at all.
[ "${ROLE}" = "mesh-extension" ] || rm -rf "${OUT_DIR}/device-registry"
# The desktop sign-in templates make a node a governed DESKTOP: sudo then comes only from an
# SSO group claim, and keys-provision drops every sudo grant in users.json. A cluster node
# has no desktop session to carry that claim, so with them nobody could administer it.
# (A desktop image brings its own copy, whatever stick it boots from.)
case "${ROLE}" in
    pki|backend|frontend|control-plane-additional) rm -rf "${OUT_DIR}/desktop-governance" ;;
esac

# ── Orchestration superdomain -> generated KEYS bundle (KEYS channel, design §2.7) ──
# EVERY role's node joins the SAME orchestration superdomain, so stamp the effective
# value into the GENERATED bundle here (the template's fixed default is replaced):
#   * provision.json .mesh.magic_dns_domain  — authoritative; provision.sh's
#     resolve_magic_dns_domain() sed-rewrites headscale dns.base_domain from it.
#   * provision.json .mesh.cp_dns_name        — re-derived kube-api.<superdomain> only
#     when it still tracked the old domain, so an operator override is preserved;
#     provision.sh's resolve_cp_dns_name() feeds it to workers/additional CPs as the
#     kubeadm join target.
#   * kubernetes/kubeadm-config.yaml controlPlaneEndpoint + certSANs — the FIRST
#     control-plane runs `kubeadm init --config` on this file VERBATIM (it is NOT
#     re-derived at boot), so its base_domain MUST track the superdomain or the CP's
#     apiserver cert SANs won't match kube-api.<superdomain> and TLS joins fail. This
#     file's own header demands "keep in sync with .mesh.cp_dns_name/.magic_dns_domain";
#     we honour that on the generated copy. (The static keys-template default + the
#     image-baked specs/etc/{kubernetes/kubeadm-config,headscale/config}.yaml fallbacks
#     are only used when KEYS lacks these files — flagged for follow-up alignment.)
# PERMANENTLY INTERNAL (invariant I7): distinct from .hugmesh.cluster_domain (the
# PUBLIC apex the go-live wizard flips), NEVER go-live-flipped. ZERO builder flags.
EFFECTIVE_SUPERDOMAIN="${SUPERDOMAIN:-${BRAND:-hugmesh}.internal}"
PROV="${OUT_DIR}/provision.json"
if [ -f "${PROV}" ]; then
    SD="${EFFECTIVE_SUPERDOMAIN}" python3 - "${PROV}" "${OUT_DIR}/kubernetes/kubeadm-config.yaml" <<'PY'
import json, os, re, sys
prov, kubeadm = sys.argv[1], sys.argv[2]
sd = os.environ["SD"]

# provision.json .mesh — authoritative magic_dns_domain + derived cp_dns_name.
d = json.load(open(prov))
mesh = d.setdefault("mesh", {})
old = mesh.get("magic_dns_domain") or "headnet.internal"
mesh["magic_dns_domain"] = sd
cp = mesh.get("cp_dns_name") or ""
if not cp or cp == "kube-api.%s" % old:      # preserve an explicit operator override
    mesh["cp_dns_name"] = "kube-api.%s" % sd
# The template's NFS and CIFS shares are examples; a real stick must not go looking for them.
bk = d.get("backup") or {}
if (bk.get("nfs") or {}).get("server") == "10.0.0.5" and bk["nfs"].get("export") == "/exports/hugmesh":
    del bk["nfs"]
    bk["targets"] = [t for t in bk.get("targets") or [] if t != "nfs"]
if (bk.get("cifs") or {}).get("unc", "").startswith("//nas/"):
    del bk["cifs"]
    bk["targets"] = [t for t in bk.get("targets") or [] if t != "cifs"]
json.dump(d, open(prov, "w"), indent=2)
open(prov, "a").write("\n")

# kubeadm-config.yaml — rewrite its OWN base_domain (read from controlPlaneEndpoint,
# NOT assumed equal to provision.json's) to the superdomain, everywhere it appears
# (controlPlaneEndpoint + every certSAN suffix). No-op when absent / already custom.
if os.path.isfile(kubeadm):
    txt = open(kubeadm).read()
    m = re.search(r'controlPlaneEndpoint:\s*"?kube-api\.([A-Za-z0-9.-]+?):6443"?', txt)
    if m and m.group(1) != sd:
        open(kubeadm, "w").write(txt.replace(m.group(1), sd))
PY
    echo "==> Orchestration superdomain: ${EFFECTIVE_SUPERDOMAIN}"
    echo "    -> ${PROV} (.mesh.magic_dns_domain + .mesh.cp_dns_name)"
    echo "    -> ${OUT_DIR}/kubernetes/kubeadm-config.yaml (controlPlaneEndpoint + certSANs)"
    echo "    permanently internal — never go-live-flipped (distinct from cluster_domain)"
fi

# ── Brand, public domain and organization -> generated KEYS bundle ─────────────
# The image is rebranded at build time (rebrand_sysroot: namespaces <brand>-*, the public
# domain, the Casdoor organization), and what is on the stick REPLACES the image's own
# config at first boot. With the template's names left in, a branded node renamed itself
# hugmesh-*, headscale's sign-in dialled a namespace that is not there, and the facade
# name in /etc/hosts was another site's. Only values that still are the template default
# change, so an operator's own template keeps its values. The frozen names stay as they
# are: tag:hugmesh, the headscale user "hugmesh", and the provision.json .hugmesh key.
KEYS_BRAND="${BRAND:-hugmesh}"; KEYS_DOMAIN="${CLUSTER_DOMAIN:-hugmesh.net}"; KEYS_ORG="${ORG:-hugmesh}"
if [ -f "${PROV}" ] && [ "${KEYS_BRAND} ${KEYS_DOMAIN} ${KEYS_ORG}" != "hugmesh hugmesh.net hugmesh" ]; then
    KEYS_BRAND="${KEYS_BRAND}" KEYS_DOMAIN="${KEYS_DOMAIN}" KEYS_ORG="${KEYS_ORG}" python3 - "${OUT_DIR}" <<'PY'
import json, os, re, sys
out = sys.argv[1]
brand, dom, org = (os.environ[k] for k in ("KEYS_BRAND", "KEYS_DOMAIN", "KEYS_ORG"))
label = r"[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?"
for name, value, rule in (("BRAND", brand, label), ("ORG", org, r"[A-Za-z0-9][A-Za-z0-9._-]*"),
                          ("CLUSTER_DOMAIN", dom, label + r"(\." + label + r")+")):
    if not re.fullmatch(rule, value):
        sys.exit(f"ERROR: {name}={value!r} is not a plain name; refusing to write it into the KEYS bundle")

def named(v):
    return re.sub(r"^hugmesh-", lambda _: brand + "-", v) if isinstance(v, str) else v

path = os.path.join(out, "provision.json")
d = json.load(open(path))
def swap(block, key, old, new):
    b = d.get(block)
    if isinstance(b, dict) and b.get(key) == old:
        b[key] = new
d["hostname"] = named(d.get("hostname", ""))
for n in d.get("nodes") or []:
    n["name"] = named(n.get("name", ""))
swap("hugmesh", "cluster_domain", "hugmesh.net", dom)
swap("hugmesh", "facade_host", "scale.hugmesh.net", "scale." + dom)
swap("vault", "address", "https://vault.hugmesh.net", "https://vault." + dom)
swap("vault", "base_path", "hugmesh", brand)          # gen-cluster-secrets.sh writes under the brand
for pg in (d.get("backup") or {}).get("postgres") or []:
    pg["namespace"] = named(pg.get("namespace", ""))
with open(path, "w") as fh:
    json.dump(d, fh, indent=2)
    fh.write("\n")

def lines(rel, rules):
    p = os.path.join(out, rel)
    if not os.path.isfile(p):
        return
    t = open(p).read()
    for old, new in rules:
        t = re.sub(old, lambda m, new=new: m.group(1) + new, t, flags=re.M)
    open(p, "w").write(t)
lines("kubernetes/kubeadm-config.yaml", [(r"^(\s*- )hugmesh-(?=pki(\.|\s*$))", brand + "-")])
lines("headscale/config.yaml", [
    (r"^(server_url: https://scale\.)hugmesh\.net(?=\s*$)", dom),
    (r'^(\s+issuer: "http://casdoor\.)hugmesh-(?=pki\.svc)', brand + "-"),
    (r"^(\s+domain_hint: )hugmesh\.net(?=\s*$)", dom),
    (r"^(\s+- )hugmesh(?=/headscale\s*$)", org),
])
PY
    echo "==> Brand ${KEYS_BRAND}, domain ${KEYS_DOMAIN}, organization ${KEYS_ORG} -> ${PROV}, headscale/ and kubernetes/ config"
fi

# ── The pki node's LAN address -> provision.json (every stick) ─────────────────
if [ -f "${PROV}" ]; then
    if [ -n "${PKI_LAN_IP}" ]; then
        PKI_IP="${PKI_LAN_IP}" KEYS_BRAND="${KEYS_BRAND}" python3 - "${PROV}" <<'PY'
import json, os, sys
p = sys.argv[1]
ip = os.environ["PKI_IP"]
d = json.load(open(p))
d.setdefault("mesh", {})["pki_lan_ip"] = ip
nodes = d.get("nodes")
if not isinstance(nodes, list):
    nodes = d["nodes"] = []
row = next((n for n in nodes if isinstance(n, dict) and n.get("role") == "pki"), None)
if row is None:
    nodes.insert(0, {"name": os.environ["KEYS_BRAND"] + "-pki", "ip": ip, "role": "pki"})
else:
    row["ip"] = ip
json.dump(d, open(p, "w"), indent=2)
open(p, "a").write("\n")
PY
        echo "==> pki LAN address: ${PKI_LAN_IP} -> ${PROV} (.mesh.pki_lan_ip + the pki row of .nodes[])"
        echo "    workers dial http://${PKI_LAN_IP}:8080 before go-live — keep this address fixed (static IP or DHCP reservation)"
    else
        _tmpl_pki="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(next((n.get("ip","") for n in d.get("nodes") or [] if isinstance(n,dict) and n.get("role")=="pki"), ""))' "${PROV}" 2>/dev/null)"
        echo "WARNING: no --pki-ip: the pki row of .nodes[] is still '${_tmpl_pki:-none}' (the template's example unless you edited it)." >&2
        echo "         A worker then dials the baked HEADSCALE_URL (which cannot answer before go-live) or, with none" >&2
        echo "         baked, that row. Pass --pki-ip with the pki node's static IP or DHCP reservation (env PKI_LAN_IP)" >&2
        echo "         so workers find it on the LAN before go-live." >&2
        unset _tmpl_pki
    fi
fi

# ── headscale DERP: public Tailscale map opt-in -> provision.json ──────────────
# Only an opt-in is stamped (see HEADSCALE_PUBLIC_DERP above): an absent key lets a
# builder-baked /etc/hugmesh/headscale-public-derp marker decide at first boot.
if [ "${HEADSCALE_PUBLIC_DERP}" = true ] && [ -f "${PROV}" ]; then
    python3 - "${PROV}" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d.setdefault("headscale", {})["public_derp"] = True
json.dump(d, open(p, "w"), indent=2)
open(p, "a").write("\n")
PY
    echo "==> headscale DERP: public Tailscale DERP map OPTED IN -> ${PROV} (.headscale.public_derp=true)"
fi

# ── Mesh control over Tor -> provision.json (+ the pki stick's onion key) ───────
# lan stamps only .mesh.control_transport = "lan": the stick's explicit choice must
# beat the transport an x86/rpi5 image was baked with (/etc/hugmesh/mesh-control-
# transport), or a lan stick on a Tor-baked image would fail closed and never join.
if [ "${MESH_CONTROL_TRANSPORT}" = lan ] && [ -f "${PROV}" ]; then
    python3 - "${PROV}" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d.setdefault("mesh", {})["control_transport"] = "lan"
json.dump(d, open(p, "w"), indent=2)
open(p, "a").write("\n")
PY
fi
if [ "${MESH_CONTROL_TRANSPORT}" != lan ] && [ -f "${PROV}" ]; then
    MC_T="${MESH_CONTROL_TRANSPORT}" MC_N="${MESH_CONTROL_NAME}" MC_O="${MESH_CONTROL_ONION}" \
        python3 - "${PROV}" <<'PY'
import json, os, sys
p = sys.argv[1]
d = json.load(open(p))
m = d.setdefault("mesh", {})
m["control_transport"] = os.environ["MC_T"]
m["control_name"] = os.environ["MC_N"]
m["control_onion"] = os.environ["MC_O"]
json.dump(d, open(p, "w"), indent=2)
open(p, "a").write("\n")
PY
    echo "==> mesh control over Tor: ${MESH_CONTROL_TRANSPORT}, name ${MESH_CONTROL_NAME} (port ${MESH_CONTROL_PORT}), onion ${MESH_CONTROL_ONION:0:8}… -> ${PROV}"
    if [ "${ROLE}" = pki ]; then
        mkdir -p "${OUT_DIR}/headscale/control-onion" && chmod 0700 "${OUT_DIR}/headscale/control-onion"
        for _f in hs_ed25519_secret_key hs_ed25519_public_key hostname; do
            [ -f "${MESH_CONTROL_ONION_DIR}/${_f}" ] || { [ "${_f}" = hs_ed25519_public_key ] && continue; echo "ERROR: ${MESH_CONTROL_ONION_DIR}/${_f} is missing — the pki stick cannot publish the control onion (its secret key was deleted: re-mint into an empty directory and re-make EVERY stick)" >&2; exit 1; }
            install -m 0600 "${MESH_CONTROL_ONION_DIR}/${_f}" "${OUT_DIR}/headscale/control-onion/${_f}"
        done
        echo "    pki stick: the control onion key -> ${OUT_DIR}/headscale/control-onion/ (0600; this stick ONLY)"
    fi
    echo "    once EVERY stick of this mesh is made: delete ${MESH_CONTROL_ONION_DIR}/hs_ed25519_secret_key from this computer"
fi

# ── Layer-B device-license registry: per-node identity + verifying key ─────────
# ONLY the ADMIN-owned `mesh-extension` role emits this. SUPERADMIN/primary roles
# (pki|backend|frontend|host|control-plane-additional) emit NOTHING new — they keep
# the #66 owner-key sshd path; provision_device_registry() no-ops on them.
#
# Emitted under KEYS/device-registry/ (consumed by provision_device_registry):
#   * registry-pub.ed25519  — the BAKED public verifying half of the BFF signing
#       key (base64 X.509 SPKI DER == RegistrySigner.publicKeyBase64()). Sourced
#       OUT-OF-BAND: --registry-pub FILE, else REGISTRY_PUB env/brand.conf, else a
#       PLACEHOLDER is written (the operator MUST replace it on the key-USB — a
#       placeholder fails CLOSED, never authorises). NEVER a real signing PRIVATE
#       key, NEVER committed to git.
#   * machine_key_fp        — the node's headscale machine-key fp; if minted only
#       at `tailscale up`, left EMPTY here and pinned POST-join by provision.
#   * mesh_id               — the node's mesh id (also stamped into provision.json
#       .device_registry.mesh_id).
# stage_mldsa87_pub SRC DEST — an ML-DSA-87 PUBLIC key (PEM or base64 SPKI DER) as the base64
# one-liner the verifiers read. Anything else, a private key included, is a hard error.
stage_mldsa87_pub() {
    local src="$1" dest="$2"
    if grep -q 'BEGIN PUBLIC KEY' "${src}" 2>/dev/null; then
        openssl pkey -pubin -in "${src}" -outform DER 2>/dev/null | base64 -w0 > "${dest}"
    else
        tr -d '[:space:]' < "${src}" > "${dest}"
    fi
    if ! base64 -d "${dest}" 2>/dev/null | openssl pkey -pubin -inform DER -noout -text 2>/dev/null \
            | grep -i 'ML-DSA-87' >/dev/null; then
        echo "ERROR: ${src} does not parse as an ML-DSA-87 PUBLIC key (needs OpenSSL 3.5 or newer; NEVER a private key)" >&2
        rm -f "${dest}"
        return 1
    fi
}

if [ "${ROLE}" = "mesh-extension" ]; then
    DR_DIR="${OUT_DIR}/device-registry"
    mkdir -p "${DR_DIR}"

    # Stamp the manifest so provision_device_registry() selects owner_type=ADMIN.
    PROV="${OUT_DIR}/provision.json"
    DR_MESH_ID="${REGISTRY_MESH_ID:-${MESH_ID:-}}"
    [ -f "${PROV}" ] && DR_MESH_ID="${DR_MESH_ID}" python3 - "${PROV}" <<'PY'
import json, os, sys
f = sys.argv[1]
d = json.load(open(f))
dr = d.setdefault("device_registry", {})
dr["owner_type"] = "ADMIN"
dr["image_type"] = "mesh-extension"
mesh = os.environ.get("DR_MESH_ID", "")
if mesh:
    dr["mesh_id"] = mesh
# BFF /export transport (the SUPERADMIN-equivalent in-cluster mTLS identity). Left
# as overridable placeholders; a missing URL/cert makes the sync agent a verified
# no-op (bootstrap/offline) — the node fail-closes to break-glass + the baked key.
dr.setdefault("bff_export_url", os.environ.get("REGISTRY_BFF_URL", ""))
dr.setdefault("bff_client_cert", os.environ.get("REGISTRY_BFF_CLIENT_CERT", ""))
dr.setdefault("bff_client_key", os.environ.get("REGISTRY_BFF_CLIENT_KEY", ""))
json.dump(d, open(f, "w"), indent=2)
PY

    # mesh_id file (provision also reads .device_registry.mesh_id / .mesh.id).
    printf '%s\n' "${DR_MESH_ID}" > "${DR_DIR}/mesh_id"

    # machine_key_fp: baked if known up-front (REGISTRY_MACHINE_KEY_FP), else EMPTY
    # so provision pins it POST-`tailscale up` (write-once). It MUST equal the fp
    # the admin-bff stored in device_registry.machine_key_fp — alignment is the
    # highest-risk integration point (see device-registry README).
    printf '%s\n' "${REGISTRY_MACHINE_KEY_FP:-}" > "${DR_DIR}/machine_key_fp"

    # registry-pub.ed25519: the BAKED public verifying half. NEVER a private key.
    # validate_registry_pub FILE SRC — the written one-liner MUST round-trip as
    # an Ed25519 PUBLIC key (base64 X.509 SPKI DER == RegistrySigner.
    # publicKeyBase64()). openssl -pubin also REJECTS private-key input, so a
    # mistakenly-supplied signing key can never be baked. Anything else (raw
    # garbage, wrong algorithm, truncated base64) is a hard error: baking
    # unverifiable bytes as the Layer-B verifying key would brick (or worse,
    # corrupt) the node's registry verification while announcing success.
    validate_registry_pub() {
        local f="$1" src="$2"
        if ! base64 -d "${f}" 2>/dev/null \
                | openssl pkey -pubin -inform DER -noout -text 2>/dev/null \
                | grep -i 'ED25519' >/dev/null; then
            echo "ERROR: ${src} does not parse as an Ed25519 PUBLIC key" >&2
            echo "       (expected PEM 'BEGIN PUBLIC KEY' or base64 X.509 SPKI DER; NEVER a private key)" >&2
            rm -f "${f}"
            exit 1
        fi
    }
    REGISTRY_PUB_FILE="${REGISTRY_PUB_FILE:-}"
    if [ -n "${REGISTRY_PUB_FILE}" ] && [ -f "${REGISTRY_PUB_FILE}" ]; then
        # Accept either a PEM (-----BEGIN PUBLIC KEY-----) or raw base64 SPKI DER;
        # normalise to the base64-SPKI-DER one-liner the node verifies with.
        if grep -q 'BEGIN PUBLIC KEY' "${REGISTRY_PUB_FILE}" 2>/dev/null; then
            openssl pkey -pubin -in "${REGISTRY_PUB_FILE}" -outform DER \
                | base64 -w0 > "${DR_DIR}/registry-pub.ed25519"
        else
            tr -d '[:space:]' < "${REGISTRY_PUB_FILE}" > "${DR_DIR}/registry-pub.ed25519"
        fi
        validate_registry_pub "${DR_DIR}/registry-pub.ed25519" "--registry-pub ${REGISTRY_PUB_FILE}"
        echo "  ${DR_DIR}/registry-pub.ed25519  (BAKED registry verifying key from ${REGISTRY_PUB_FILE})"
    elif [ -n "${REGISTRY_PUB:-}" ]; then
        printf '%s' "${REGISTRY_PUB}" | tr -d '[:space:]' > "${DR_DIR}/registry-pub.ed25519"
        validate_registry_pub "${DR_DIR}/registry-pub.ed25519" "REGISTRY_PUB env"
        echo "  ${DR_DIR}/registry-pub.ed25519  (BAKED registry verifying key from REGISTRY_PUB env)"
    else
        # PLACEHOLDER — fails CLOSED. The operator MUST replace this on the key-USB
        # with the brand's real public half before the node can verify any export.
        cat > "${DR_DIR}/registry-pub.ed25519" <<'PLACEHOLDER'
# PLACEHOLDER — NOT A REAL KEY. Replace with the base64 X.509 SPKI DER of the
# brand's device-registry signing public half (RegistrySigner.publicKeyBase64()).
# Until replaced, Layer-B fail-closes: the node denies ALL ssh except the
# console break-glass. NEVER place a PRIVATE key here.
PLACEHOLDER
        echo "  ${DR_DIR}/registry-pub.ed25519  (PLACEHOLDER — replace on the key-USB with the real public half; fails CLOSED until then)"
        echo "    -> set --registry-pub FILE / REGISTRY_PUB env, or drop the real key onto the USB."
    fi
    if [ -n "${REGISTRY_PUB_PQ_FILE:-}" ]; then
        [ -f "${REGISTRY_PUB_PQ_FILE}" ] || { echo "ERROR: --registry-pub-pq ${REGISTRY_PUB_PQ_FILE}: no such file" >&2; exit 1; }
        stage_mldsa87_pub "${REGISTRY_PUB_PQ_FILE}" "${DR_DIR}/registry-pub.mldsa87" || exit 1
        echo "  ${DR_DIR}/registry-pub.mldsa87  (BAKED ML-DSA-87 key: this node requires both signatures)"
    fi
    chmod 0644 "${DR_DIR}/"* 2>/dev/null || true
    echo "  ${DR_DIR}/  (Layer-B ADMIN mesh-extension node identity + verifying key)"
fi

# ── Phase 7: foreign-mesh trust store (PUBKEYS ONLY, staged out-of-band) ───────
# Cross-mesh base admission (scripts/ingest-foreign-base.sh) is NO-TOFU: it admits
# a foreign base ONLY when the base's PROVENANCE signature verifies against a PINNED
# pubkey resolved from the trust store at <mesh-id>/foreign-provenance-pub.ed25519
# (base64 X.509 SPKI DER — the EXACT bytes the gate feeds to
# `base64 -d | openssl pkey -pubin -inform DER`). This mode stages those pubkeys onto
# the KEYS bundle at keys-out/mesh-trust/<mesh-id>/foreign-provenance-pub.ed25519 so
# an operator can carry them to the build host's trust store (MESH_TRUST_STORE /
# --trust-store, default keys-template/mesh-trust). Admitting a new foreign mesh IS
# this deliberate out-of-band pubkey add — never TOFU. Each source file
# <mesh-id>.ed25519.pub is validated as an Ed25519 PUBLIC key (PEM or base64 SPKI DER)
# and NORMALISED to the base64-SPKI-DER one-liner the gate reads — the SAME
# validate_registry_pub posture: openssl `-pubin` also REJECTS a mistakenly-supplied
# PRIVATE key, and unverifiable bytes ABORT the whole run rather than staging a broken
# verifier. No --foreign-mesh-trust => nothing staged => foreign-base ingestion on this
# identity stays impossible (fail-closed default).
if [ -n "${FOREIGN_MESH_TRUST_SRC}" ]; then
    if [ ! -d "${FOREIGN_MESH_TRUST_SRC}" ]; then
        echo "ERROR: --foreign-mesh-trust given (${FOREIGN_MESH_TRUST_SRC}) but it is not a directory" >&2
        exit 1
    fi
    FMT_DIR="${OUT_DIR}/mesh-trust"
    mkdir -p "${FMT_DIR}"
    fmt_count=0
    for fmt_key in "${FOREIGN_MESH_TRUST_SRC}"/*.ed25519.pub; do
        [ -f "${fmt_key}" ] || continue
        fmt_name="$(basename "${fmt_key}")"
        fmt_mesh="${fmt_name%.ed25519.pub}"
        if ! printf '%s' "${fmt_mesh}" | grep -E '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$' >/dev/null; then
            echo "ERROR: foreign-mesh trust key '${fmt_name}': mesh id '${fmt_mesh}' is not a DNS label" >&2
            rm -rf "${FMT_DIR}"
            exit 1
        fi
        fmt_dest_dir="${FMT_DIR}/${fmt_mesh}"
        mkdir -p "${fmt_dest_dir}"
        fmt_dest="${fmt_dest_dir}/foreign-provenance-pub.ed25519"
        # NORMALISE to the base64-SPKI-DER one-liner the gate reads: a PEM PUBLIC KEY
        # is re-encoded (DER | base64 -w0); anything else is assumed base64 SPKI DER
        # and only whitespace-stripped. The round-trip validation below is the real
        # gate — a private key / garbage never survives it.
        if grep -q 'BEGIN PUBLIC KEY' "${fmt_key}" 2>/dev/null; then
            openssl pkey -pubin -in "${fmt_key}" -outform DER 2>/dev/null | base64 -w0 > "${fmt_dest}"
        else
            tr -d '[:space:]' < "${fmt_key}" > "${fmt_dest}"
        fi
        # Validate the STAGED one-liner round-trips as an Ed25519 PUBLIC key (base64
        # SPKI DER). openssl -pubin REJECTS a private key; a non-Ed25519 / truncated /
        # garbage key fails here too — ABORT rather than stage a broken verifier.
        if ! base64 -d "${fmt_dest}" 2>/dev/null \
                | openssl pkey -pubin -inform DER -noout -text 2>/dev/null \
                | grep -i 'ED25519' >/dev/null; then
            echo "ERROR: foreign-mesh trust key '${fmt_name}' does not parse as an Ed25519 PUBLIC key" >&2
            echo "       (expected PEM 'BEGIN PUBLIC KEY' or base64 X.509 SPKI DER; NEVER a private key)" >&2
            rm -rf "${FMT_DIR}"
            exit 1
        fi
        chmod 0644 "${fmt_dest}"
        # <mesh-id>.mldsa87.pub beside it: the gate then requires that signature as well.
        if [ -f "${FOREIGN_MESH_TRUST_SRC}/${fmt_mesh}.mldsa87.pub" ]; then
            stage_mldsa87_pub "${FOREIGN_MESH_TRUST_SRC}/${fmt_mesh}.mldsa87.pub" \
                "${fmt_dest_dir}/foreign-provenance-pub.mldsa87" || { rm -rf "${FMT_DIR}"; exit 1; }
            chmod 0644 "${fmt_dest_dir}/foreign-provenance-pub.mldsa87"
        fi
        fmt_count=$((fmt_count + 1))
        echo "  ${fmt_dest}  (foreign-mesh '${fmt_mesh}' PROVENANCE verifying key — deliberate trust add, base64 SPKI DER)"
    done
    if [ "${fmt_count}" -eq 0 ]; then
        echo "WARNING: --foreign-mesh-trust ${FOREIGN_MESH_TRUST_SRC} carried no *.ed25519.pub — trust store staged EMPTY (foreign ingestion stays impossible)" >&2
    fi
    echo "  ${FMT_DIR}/  (Phase 7 foreign-mesh trust store: ${fmt_count} pubkey(s), pubkeys ONLY, <mesh-id>/foreign-provenance-pub.ed25519)"
fi

# ── Egress VPN: stage provider configs onto KEYS/vpn/<domain>/ (secrets) ───────
# The keys-template ships a vpn/ doc dir (README deleted above) + a placeholder
# vpn/example.com/.gitkeep tree. Strip the placeholder from keys-out so a real
# stick carries ONLY the node's own-domain configs. If --vpn-src DIR is given,
# copy its .conf/.ovpn under vpn/<VPN_DOMAIN>/ (own domain only); the configs are
# secrets (private VPN key) — copied verbatim 0600, NEVER generated. With no
# --vpn-src the dir stays empty and provision_vpn() no-ops (service default-off).
rm -rf "${OUT_DIR}/vpn/example.com"
if [ -n "${VPN_SRC}" ]; then
    if [ ! -d "${VPN_SRC}" ]; then
        echo "ERROR: --vpn-src given (${VPN_SRC}) but it is not a directory" >&2
        exit 1
    fi
    if [ -z "${VPN_DOMAIN}" ]; then
        echo "ERROR: --vpn-src given but no --vpn-domain / CLUSTER_DOMAIN — refusing to stage VPN configs without a target domain" >&2
        echo "       (provision_vpn() installs ONLY the node's OWN domain's configs; the staging dir MUST be domain-scoped)" >&2
        exit 1
    fi
    VPN_DIR="${OUT_DIR}/vpn/${VPN_DOMAIN}"
    mkdir -p "${VPN_DIR}"
    vpn_staged=0
    # Accept either flat (DIR/*.conf|*.ovpn) or already domain-laid-out
    # (DIR/<VPN_DOMAIN>/*). Prefer the domain subdir if it exists.
    vpn_from="${VPN_SRC}"
    [ -d "${VPN_SRC}/${VPN_DOMAIN}" ] && vpn_from="${VPN_SRC}/${VPN_DOMAIN}"
    for ext in conf ovpn; do
        for vf in "${vpn_from}/"*."${ext}"; do
            [ -f "${vf}" ] || continue
            cp -f "${vf}" "${VPN_DIR}/"
            chmod 0600 "${VPN_DIR}/$(basename "${vf}")" 2>/dev/null || true
            vpn_staged=$((vpn_staged + 1))
        done
    done
    if [ "${vpn_staged}" -eq 0 ]; then
        echo "WARNING: --vpn-src ${vpn_from} carried no *.conf / *.ovpn — KEYS/vpn/${VPN_DOMAIN}/ staged empty (service stays off)" >&2
    else
        echo "  ${VPN_DIR}/  (${vpn_staged} egress-VPN config(s) for domain ${VPN_DOMAIN}, mode 0600 — SECRET)"
    fi
fi

mkdir -p "${OUT_DIR}/ssh"
# SSH keys are ECDSA P-384 (NIST disallows Ed25519 after 2027-12-31). A re-run over a tree that
# already holds an Ed25519 key keeps it, so a stick is never given a second key by surprise.
KEYFILE="${OUT_DIR}/ssh/${ADMIN}_ecdsa"
[ -f "${OUT_DIR}/ssh/${ADMIN}_ed25519" ] && KEYFILE="${OUT_DIR}/ssh/${ADMIN}_ed25519"
[ -f "${KEYFILE}" ] || { echo "==> Generating ECDSA P-384 keypair for ${ADMIN}"; ssh-keygen -t ecdsa -b 384 -N '' -C "${ADMIN}@hugmesh" -f "${KEYFILE}" >/dev/null; }
PUBKEY="$(cat "${KEYFILE}.pub")"

# ── In-UI SSH-terminal key model: per-device HOST + BFF DIAL keypairs ───────────
# Mints, into ${OUT_DIR} (the key-USB tree), the two keypairs the in-UI SSH
# terminal needs and emits non-secret ingest metadata. The split below is the
# whole point — three DISTINCT destinations, only one of which is ever baked:
#
#   keys-out/ssh/host/ssh_host_ecdsa_key{,.pub}   -> BAKED into the image by the
#       protected provision_ssh_host_keys() (installs to /etc/ssh/). Gives the
#       device a STABLE host identity; host_key_fp is what the BFF PINS (closes
#       TOFU). The PRIVATE host key is baked (it is the device's own identity) —
#       this is the established host-key path, unchanged here.
#
#   keys-out/ssh/${DIAL_USER}.authorized_keys       -> the DIAL PUBLIC key, in the
#       existing `ssh/<user>.authorized_keys` convention. The client-image session
#       bakes it into the dial user's authorized_keys so the BFF can auth. PUBLIC
#       key only — safe to bake/bundle.
#
#   keys-out/vault-seed/device/<id>/ssh/dial_private_key  -> the DIAL PRIVATE key.
#       ⇒ VAULT ONLY. NEVER bake into an image. NEVER bundle into a downloadable
#       artifact. NEVER log. It lives under vault-seed/ (a sibling of, NOT inside,
#       the image-baked ssh/ tree) precisely so make-keys-usb.sh / the build never
#       picks it up. It is pushed to Vault (secret/<brand>/device/<id>/ssh) and the
#       per-device ExternalSecret mounts it into the BFF.
#
#   keys-out/vault-seed/device/<id>/ingest.json     -> NON-secret metadata
#       (host_key_fp, dial_pub_fp, dial_user, dial_pub) the image-gen Job POSTs
#       back to the BFF ingest so the BFF can register + PIN the device.
#
# Idempotent (regenerates nothing already present); guarded by GEN_DEVICE_SSH.
if [ "${GEN_DEVICE_SSH}" = true ]; then
    # Resolve a stable device id (Vault path / ingest segment). Default: a short
    # random hex id; an operator-supplied --device-id / DEVICE_ID is sanitised to
    # the [a-z0-9-] charset a k8s object name / Vault path segment allows.
    if [ -z "${DEVICE_ID}" ]; then
        DEVICE_ID="dev-$(openssl rand -hex 4)"
    else
        DEVICE_ID="$(printf '%s' "${DEVICE_ID}" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9-' '-' | tr -s '-' | sed -e 's/^-*//' -e 's/-*$//')"
        [ -n "${DEVICE_ID}" ] || { echo "ERROR: --device-id / DEVICE_ID reduced to empty after sanitising (use [a-z0-9-])" >&2; exit 1; }
    fi

    echo "==> In-UI SSH terminal: per-device key material (device_id=${DEVICE_ID}, dial_user=${DIAL_USER})"

    # (1) Device sshd HOST keypair -> keys-out/ssh/host/ (BAKED at provision time).
    HOST_DIR="${OUT_DIR}/ssh/host"
    mkdir -p "${HOST_DIR}"
    HOST_KEY="${HOST_DIR}/ssh_host_ecdsa_key"
    [ -f "${HOST_DIR}/ssh_host_ed25519_key" ] && HOST_KEY="${HOST_DIR}/ssh_host_ed25519_key"   # already pinned
    if [ ! -f "${HOST_KEY}" ]; then
        ssh-keygen -t ecdsa -b 384 -N '' -C "host@${DEVICE_ID}" -f "${HOST_KEY}" >/dev/null
    fi
    chmod 0600 "${HOST_KEY}" 2>/dev/null || true
    chmod 0644 "${HOST_KEY}.pub" 2>/dev/null || true
    # SHA256 host-key fingerprint the BFF pins (matches `ssh-keygen -lf`, base64 form).
    HOST_KEY_FP="$(ssh-keygen -lf "${HOST_KEY}.pub" | awk '{print $2}')"

    # (2) BFF DIAL keypair. The PRIVATE half is written DIRECTLY under vault-seed/
    # (NEVER under the baked ssh/ tree); the PUBLIC half is copied into the
    # ssh/<dial_user>.authorized_keys baked-key convention.
    VSEED_DIR="${OUT_DIR}/vault-seed/device/${DEVICE_ID}/ssh"
    mkdir -p "${VSEED_DIR}"
    DIAL_KEY="${VSEED_DIR}/dial_private_key"   # ⇒ Vault only — NEVER baked/bundled/logged
    if [ ! -f "${DIAL_KEY}" ]; then
        # -C carries the dial user so the authorized_keys entry is self-describing.
        ssh-keygen -t ecdsa -b 384 -N '' -C "${DIAL_USER}@${DEVICE_ID}" -f "${DIAL_KEY}" >/dev/null
    fi
    chmod 0600 "${DIAL_KEY}" 2>/dev/null || true
    DIAL_PUB_FP="$(ssh-keygen -lf "${DIAL_KEY}.pub" | awk '{print $2}')"
    DIAL_PUB="$(cat "${DIAL_KEY}.pub")"
    # Stage the dial PUBLIC key for the BFF dial user via the existing
    # install_authorized_keys ssh/<name>.authorized_keys convention. PUBLIC only.
    printf '%s\n' "${DIAL_PUB}" > "${OUT_DIR}/ssh/${DIAL_USER}.authorized_keys"
    chmod 0644 "${OUT_DIR}/ssh/${DIAL_USER}.authorized_keys" 2>/dev/null || true
    # Name the dial account for provision.sh's provision_dial_user (it creates it); the
    # default bff-dial needs no marker but a --dial-user override does. Not secret.
    printf '%s\n' "${DIAL_USER}" > "${OUT_DIR}/ssh/dial_user"
    chmod 0644 "${OUT_DIR}/ssh/dial_user" 2>/dev/null || true
    # The dial PUBLIC key never belongs in the Vault-seed dir's pub sibling being
    # mistaken for the image-baked one; keep the .pub next to the private key for
    # the ingest step but DO NOT leave it where the image bake globs ssh/host/.

    # (2b) NODE REPORT client (#748, operator decision 2026-12-10: option A; "Yes,
    # build it" 2026-12-14). The node reports to admin-bff (enrollment self-report,
    # Tor onion report) with ITS OWN Casdoor client-credentials token, which carries
    # only ROLE_NODE_REPORT (hugmesh-admin-bff-api#232), never the mesh-wide
    # X-Internal-Token. Minted here, per device, with every key stick:
    #   KEYS/node-report/client_id      non-secret: node-report-<device id>
    #   KEYS/node-report/client_secret  0600: the stick carries it, provision.sh puts it
    #                                   at /etc/hugmesh/registry/node-report-secret 0600
    #   KEYS/node-report/token_url      Casdoor's token endpoint on the mesh's own
    #                                   issuer (empty without a CLUSTER_DOMAIN: the node
    #                                   then keeps the legacy credential)
    #   vault-seed/device/<id>/node-report/client_secret   VAULT ONLY: admin-bff creates
    #                                   the Casdoor client from it and binds it to the
    #                                   device on its first report
    # A new stick is a new secret (the whole bundle regenerates), so re-keying a device
    # rotates its report credential; the old client stops working once admin-bff
    # replaces it. The secret is never printed.
    NR_DIR="${OUT_DIR}/node-report"
    NR_VSEED="${OUT_DIR}/vault-seed/device/${DEVICE_ID}/node-report"
    NR_CLIENT_ID="node-report-${DEVICE_ID}"
    mkdir -p "${NR_DIR}" "${NR_VSEED}"
    if [ ! -s "${NR_VSEED}/client_secret" ]; then
        ( umask 077; openssl rand -hex 32 > "${NR_VSEED}/client_secret" )
    fi
    chmod 0600 "${NR_VSEED}/client_secret" 2>/dev/null || true
    ( umask 077; cp -f "${NR_VSEED}/client_secret" "${NR_DIR}/client_secret" )
    chmod 0600 "${NR_DIR}/client_secret" 2>/dev/null || true
    printf '%s\n' "${NR_CLIENT_ID}" > "${NR_DIR}/client_id"
    NR_TOKEN_URL=""
    if [ -n "${CLUSTER_DOMAIN:-}" ]; then
        NR_TOKEN_URL="https://id.${CLUSTER_DOMAIN}/api/login/oauth/access_token"
    fi
    printf '%s\n' "${NR_TOKEN_URL}" > "${NR_DIR}/token_url"
    chmod 0644 "${NR_DIR}/client_id" "${NR_DIR}/token_url" 2>/dev/null || true

    # (3) Non-secret ingest metadata the image-gen Job POSTs to the BFF. Contains
    # ONLY fingerprints + dial_user + dial PUBLIC key — NO private material.
    INGEST="${OUT_DIR}/vault-seed/device/${DEVICE_ID}/ingest.json"
    DEVICE_ID="${DEVICE_ID}" DIAL_USER="${DIAL_USER}" NR_CLIENT_ID="${NR_CLIENT_ID}" \
    HOST_KEY_FP="${HOST_KEY_FP}" DIAL_PUB_FP="${DIAL_PUB_FP}" \
    HOST_KEY_PUB="$(cat "${HOST_KEY}.pub")" DIAL_PUB="${DIAL_PUB}" \
    python3 - "${INGEST}" <<'PY'
import json, os, sys
meta = {
    "device_id":   os.environ["DEVICE_ID"],
    "dial_user":   os.environ["DIAL_USER"],
    "host_key_fp": os.environ["HOST_KEY_FP"],   # SHA256:... — the BFF PINS this
    "host_key_pub": os.environ["HOST_KEY_PUB"], # device sshd HOST public key (non-secret)
    "dial_pub_fp": os.environ["DIAL_PUB_FP"],   # SHA256:... of the dial PUBLIC key
    "dial_pub":    os.environ["DIAL_PUB"],      # dial PUBLIC key (non-secret)
    # #748: the Casdoor client this device reports with (its secret is Vault-only)
    "node_report_client_id": os.environ["NR_CLIENT_ID"],
}
with open(sys.argv[1], "w") as fh:
    json.dump(meta, fh, indent=2)
    fh.write("\n")
PY
    chmod 0644 "${INGEST}" 2>/dev/null || true

    echo "  ${HOST_KEY}{,.pub}        (device sshd HOST keypair -> BAKED to /etc/ssh by provision_ssh_host_keys; fp ${HOST_KEY_FP})"
    echo "  ${OUT_DIR}/ssh/${DIAL_USER}.authorized_keys   (dial PUBLIC key -> baked into ${DIAL_USER} authorized_keys; PUBLIC only)"
    echo "  ${DIAL_KEY}   (dial PRIVATE key -> VAULT ONLY: never baked, never bundled, never logged)"
    echo "  ${NR_DIR}/{client_id,client_secret,token_url}   (node report client ${NR_CLIENT_ID}: secret 0600 on the stick, never printed)"
    echo "  ${NR_VSEED}/client_secret   (node report secret -> VAULT ONLY: admin-bff creates the Casdoor client from it)"
    echo "  ${INGEST}     (non-secret ingest metadata the image-gen Job POSTs to the BFF: fingerprints + dial_user + public keys)"
fi

# ── Optional mail + OAuth creds (ABSENT BY DEFAULT) ─────────────────
# Populates ${OUT_DIR}/secrets/{mail.json,dkim-private.key} + a combined
# cluster-creds.json (what gen-cluster-secrets.sh reads via KEYS_FILE) so the
# keys USB can carry the SMTP + GitHub/Discord OAuth creds. Source order:
#   1. an existing keys USB (--keys-src DIR): copy DIR/secrets/mail.json +
#      DIR/secrets/dkim-private.key verbatim if present;
#   2. else interactive prompt (10s `read -t 10`, like the password hashes);
#   3. else leave EMPTY — mail + providers stay disabled.
# Empty/declined inputs are written as "" so the generator/manifests fall through
# to native login + admin-approval (no SMTP, no federation providers wired).
provision_mail_oauth() {
    local sdir="${OUT_DIR}/secrets"
    mkdir -p "${sdir}"
    local mail_json="${sdir}/mail.json"
    local dkim_out="${sdir}/dkim-private.key"
    local creds_out="${sdir}/cluster-creds.json"

    # 1) Copy from an existing KEYS tree if asked and present.
    # If --keys-src was EXPLICITLY given it MUST carry secrets/mail.json — a wrong
    # or unmounted path silently falling through to empty creds would ship a prod
    # keys USB with SMTP + OAuth quietly absent. Hard-error instead of degrading.
    if [ -n "${KEYS_SRC}" ] && [ ! -f "${KEYS_SRC}/secrets/mail.json" ]; then
        echo "ERROR: --keys-src given (${KEYS_SRC}) but ${KEYS_SRC}/secrets/mail.json not found" >&2
        echo "       (wrong path, USB not mounted, or no carried creds — refusing to fall through to empty mail/OAuth)" >&2
        exit 1
    fi
    if [ -n "${KEYS_SRC}" ] && [ -f "${KEYS_SRC}/secrets/mail.json" ]; then
        echo "==> Mail/OAuth: copying creds from ${KEYS_SRC}/secrets/"
        cp "${KEYS_SRC}/secrets/mail.json" "${mail_json}"
        [ -f "${KEYS_SRC}/secrets/dkim-private.key" ] && cp "${KEYS_SRC}/secrets/dkim-private.key" "${dkim_out}"
        [ -f "${KEYS_SRC}/secrets/cluster-creds.json" ] && cp "${KEYS_SRC}/secrets/cluster-creds.json" "${creds_out}"
        chmod 600 "${mail_json}" "${dkim_out}" "${creds_out}" 2>/dev/null || true
        return 0
    fi

    # Resolve fields: env wins; else prompt (unless non-interactive); else empty.
    local m_provider="${MAIL_PROVIDER}"
    local m_host="${MAIL_HOST:-}" m_port="${MAIL_PORT:-}" m_tls="${MAIL_TLS:-}"
    local m_user="${MAIL_USER:-}" m_pass="${MAIL_PASSWORD:-}" m_from="${MAIL_FROM:-}"
    local m_dkim="${MAIL_DKIM_KEY:-}"
    local gh_id="${GITHUB_CLIENT_ID:-}"  gh_sec="${GITHUB_CLIENT_SECRET:-}"
    local dc_id="${DISCORD_CLIENT_ID:-}" dc_sec="${DISCORD_CLIENT_SECRET:-}"

    # ask VAR "Prompt" [silent] — fills VAR via env, else 10s prompt, else "".
    ask() {
        local __var="$1" __prompt="$2" __silent="${3:-}" __cur="${!1:-}" __v=""
        [ -n "${__cur}" ] && { printf -v "${__var}" '%s' "${__cur}"; return 0; }
        if [ "${RANDOM_PW}" = true ] || [ -n "${NONINTERACTIVE}" ] || [ ! -t 0 ]; then
            printf -v "${__var}" '%s' ""; return 0
        fi
        if [ -n "${__silent}" ]; then
            read -t 10 -rsp "${__prompt} (10s, blank=skip): " __v || __v=""; echo >&2
        else
            read -t 10 -rp  "${__prompt} (10s, blank=skip): " __v || __v=""
        fi
        printf -v "${__var}" '%s' "${__v}"
    }

    if [ "${RANDOM_PW}" = true ] || [ -n "${NONINTERACTIVE}" ] || [ ! -t 0 ]; then
        echo "==> Mail/OAuth: non-interactive — leaving creds empty unless set via env (mail/providers disabled)"
    else
        echo "==> Mail/OAuth (OPTIONAL — press Enter / wait 10s at any prompt to skip)"
        echo "    Provider presets: gmail/outlook/protonmail set host/port/tls automatically."
    fi
    # Only prompt for the SMTP login; host/port/tls come from the provider preset
    # in gen-cluster-secrets.sh (so a user need only supply user+password+from).
    ask m_user "SMTP username (mail user)"
    ask m_pass "SMTP password / app-password" silent
    ask m_from "From: address (blank=noreply@<domain>)"
    ask gh_id  "GitHub OAuth client id"
    ask gh_sec "GitHub OAuth client secret" silent
    ask dc_id  "Discord OAuth client id"
    ask dc_sec "Discord OAuth client secret" silent

    # Optional DKIM private key: accept a PATH, copy it out if it exists.
    if [ -n "${m_dkim}" ] && [ -f "${m_dkim}" ]; then
        cp "${m_dkim}" "${dkim_out}"; chmod 600 "${dkim_out}" 2>/dev/null || true
        echo "    copied DKIM private key -> ${dkim_out}"
    fi

    # Write secrets/mail.json (always — empty user/password = disabled) and the
    # combined cluster-creds.json gen-cluster-secrets.sh consumes via KEYS_FILE.
    M_PROVIDER="${m_provider}" M_HOST="${m_host}" M_PORT="${m_port}" M_TLS="${m_tls}" \
    M_USER="${m_user}" M_PASS="${m_pass}" M_FROM="${m_from}" \
    M_DKIM_PATH="$([ -f "${dkim_out}" ] && echo "secrets/dkim-private.key" || echo "")" \
    GH_ID="${gh_id}" GH_SEC="${gh_sec}" DC_ID="${dc_id}" DC_SEC="${dc_sec}" \
    python3 - "${mail_json}" "${creds_out}" <<'PY'
import json, os, sys
mail = {
    "provider": os.environ.get("M_PROVIDER", ""),
    "host":     os.environ.get("M_HOST", ""),
    "port":     os.environ.get("M_PORT", ""),
    "tls":      os.environ.get("M_TLS", ""),
    "user":     os.environ.get("M_USER", ""),
    "password": os.environ.get("M_PASS", ""),
    "from":     os.environ.get("M_FROM", ""),
    "dkim_key": os.environ.get("M_DKIM_PATH", ""),
}
json.dump(mail, open(sys.argv[1], "w"), indent=2)
open(sys.argv[1], "a").write("\n")
creds = {
    "github":  {"client_id": os.environ.get("GH_ID", ""), "client_secret": os.environ.get("GH_SEC", "")},
    "discord": {"client_id": os.environ.get("DC_ID", ""), "client_secret": os.environ.get("DC_SEC", "")},
    "mail":    mail,
}
json.dump(creds, open(sys.argv[2], "w"), indent=2)
open(sys.argv[2], "a").write("\n")
PY
    chmod 600 "${mail_json}" "${creds_out}" 2>/dev/null || true
    if [ -n "${m_user}" ] && [ -n "${m_pass}" ]; then
        echo "    mail ENABLED (provider=${m_provider}, user=${m_user}) -> ${mail_json}"
    else
        echo "    mail DISABLED (no user/password) -> ${mail_json} (empty; native login + admin-approval)"
    fi
}

# Stage headscale's Casdoor OIDC application client-secret onto the pki node's
# KEYS bundle, at the exact path keys-template/headscale/config.yaml's
# client_secret_path expects (/var/lib/headscale/oidc_client_secret once copied
# by provision_headscale() in specs/etc/keys-provision/provision.sh).
#
# WHY THIS IS SEPARATE FROM provision_mail_oauth's pattern: mail/OAuth creds are
# OPERATOR-SUPPLIED (prompted interactively, no canonical source elsewhere).
# headscale's OIDC secret is NOT operator-supplied — it is DETERMINISTICALLY
# MINTED by gen-cluster-secrets.sh's CASDOOR_APPS loop (the SAME value the
# casdoor-init Job registers as the Casdoor Application's clientSecret, so this
# script and that Job MUST agree byte-for-byte or the OIDC handshake fails).
# gen-cluster-secrets.sh ALWAYS writes it to keys-out/vault/secrets.json (its own
# header comment: "OFFLINE — ALWAYS write a USB bundle under <out>/vault") — this
# function's ONLY job is carrying that ALREADY-MINTED value forward into the
# per-role KEYS bundle gen-provision-keys.sh is building, matching the
# documented run order (docs/RUNNING.md: "gen-cluster-secrets - gen-provision-
# keys - make-keys-usb"). It never mints or prompts for a value itself.
#
# Soft-fails (warn, do not exit 1) when the vault bundle is absent: an operator
# may legitimately run gen-provision-keys.sh before gen-cluster-secrets.sh while
# iterating on non-headscale parts of a role's bundle. A pki bundle assembled
# without this file simply ships with headscale's OIDC app un-provisioned,
# exactly the pre-existing (now-explicit-instead-of-silent) failure mode.
provision_headscale_oidc_secret() {
    local vault_json="${REPO_DIR}/keys-out/vault/secrets.json"
    if [ "${CLUSTER_SECRETS}" = true ]; then
        # Made for THIS stick and only here: keys-out/ belongs to the mesh that runs from
        # this checkout, and a live Vault (VAULT_ADDR) is never written. Its output holds
        # a password, so none of it is shown. The Vault token file is a placeholder.
        vault_json="${OUT_DIR}/vault/secrets.json"
        echo "==> Cluster secrets: making this mesh's own -> ${vault_json}"
        if ! ( umask 077
               KEYS_FILE="${KEYS_FILE:-${OUT_DIR}/secrets/cluster-creds.json}" BRAND="${KEYS_BRAND}" \
                   env -u VAULT_ADDR -u VAULT_TOKEN bash "${SCRIPT_DIR}/gen-cluster-secrets.sh" --out "${OUT_DIR}/vault" ) >/dev/null \
           || [ ! -s "${vault_json}" ]; then
            echo "ERROR: could not make the cluster secrets" >&2; exit 1
        fi
        rm -f "${OUT_DIR}/vault/token"
    fi
    if [ ! -f "${vault_json}" ]; then
        echo "==> Headscale OIDC secret: SKIPPED — ${vault_json} not found (run gen-cluster-secrets.sh first; headscale's Casdoor app will be un-provisioned without this)" >&2
        return 0
    fi
    # gen-cluster-secrets.sh writes an IDENTICAL casdoor-app-secrets object into
    # TWO namespaces ("<brand>-pki" AND "<brand>-forum", both from the same
    # app_secrets dict) — this is not unique to pki. secrets.json is written
    # with sort_keys=True, so "<brand>-forum" actually sorts (and matches)
    # BEFORE "<brand>-pki" — "first match by shape" only works because both
    # namespaces are guaranteed identical today. Find it by shape (rather than
    # requiring this script to independently resolve BRAND) so it works
    # regardless of brand.conf; if pki/forum secrets ever diverge, this needs
    # to target "<brand>-pki" explicitly instead of "first match".
    local secret
    secret="$(python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
for ns in d.values():
    apps = ns.get("casdoor-app-secrets")
    if isinstance(apps, dict) and "headscale" in apps:
        sys.stdout.write(apps["headscale"])
        break
' "${vault_json}" 2>/dev/null)"
    if [ -z "${secret}" ]; then
        echo "==> Headscale OIDC secret: SKIPPED — ${vault_json} has no casdoor-app-secrets.headscale entry (stale bundle? re-run gen-cluster-secrets.sh)" >&2
        return 0
    fi
    local dest_dir="${OUT_DIR}/headscale"
    mkdir -p "${dest_dir}"
    local dest="${dest_dir}/oidc_client_secret"
    printf '%s' "${secret}" > "${dest}"
    chmod 600 "${dest}"
    echo "==> Headscale OIDC secret: staged -> ${dest} (from ${vault_json})"
}

if [ "${ROLE}" = "pki" ]; then
    # ── pki node: FULL config — default user accounts + hashed passwords ──
    cp "${KEYFILE}.pub" "${OUT_DIR}/ssh/${ADMIN}.authorized_keys"
    # gen_hash WHO — prompts (or --random mints) a password, prints only a
    # NON-SECRET note (never the cleartext), and emits the crypt(3) hash on
    # stdout for storage in the key-USB users.json. The plaintext NEVER reaches
    # the console (was: `echo "${who} password: ${pw}"` — removed for hardening).
    # KDF: ph_crypt_hash (scripts/_passhash-lib.sh) — yescrypt ($y$, memory-hard)
    # when the host libcrypt round-trips it, else SHA-512 crypt ($6$, the
    # pre-2026-07 behavior). The hash lands VERBATIM in the image's real
    # /etc/shadow via provision.sh's `chpasswd -e`, so this KDF is exactly what
    # a stolen-device attacker cracks offline (docs/CRYPTO-AUDIT.md row 12).
    gen_hash() {
        local who="$1" pw h
        if ${RANDOM_PW}; then
            pw="$(openssl rand -base64 18)"
            echo "  ${who}: random password generated (stored salted+hashed in users.json — not printed)" >&2
        else
            if ! read -t 10 -rsp "Password for ${who} (10s, default=random): " pw || [ -z "${pw}" ]; then
                pw="$(openssl rand -base64 18)"
                echo >&2
                echo "  ${who}: timeout/empty -> random password generated (stored salted+hashed in users.json — not printed)" >&2
            else
                echo >&2
            fi
        fi
        h="$(ph_crypt_hash "${pw}")"
        case "${h}" in
            '$y$'*) echo "  ${who}: KDF yescrypt (\$y\$ — memory-hard)" >&2 ;;
            *)      echo "  ${who}: KDF sha512crypt (\$6\$ fallback — host libcrypt lacks yescrypt)" >&2 ;;
        esac
        printf '%s\n' "${h}"
    }
    echo "==> Setting password hashes (pki node)"
    ADMIN_HASH="$(gen_hash "${ADMIN}")"
    # ROOT password is OPTIONAL (default OFF). Without it root login is LOCKED on
    # the image (users.json .root.locked=true; no hash). With --root-password /
    # GEN_ROOT_PASSWORD=true we generate one and store ONLY its salted+hashed form.
    ROOT_HASH=""
    if [ "${GEN_ROOT_PASSWORD}" = true ]; then
        ROOT_HASH="$(gen_hash root)"
        echo "  root login: ENABLED (password salted+hashed in users.json — not printed)"
    else
        echo "  root login: LOCKED (no root password generated — default hardened posture; use --root-password to enable)"
    fi
    USERS="${OUT_DIR}/users.json"
    if [ "${SUDO_NOPASSWD}" = true ]; then
        echo "  sudo: GRANTED to '${ADMIN}' (NOPASSWD — escalates without re-entering the password)"
    else
        echo "  sudo: GRANTED to '${ADMIN}' (password-gated by the device/superadmin password; root login is locked)"
    fi
    SUDO_NOPASSWD="${SUDO_NOPASSWD}" python3 - "${USERS}" "${ADMIN}" "${ADMIN_HASH}" "${PUBKEY}" "${ROOT_HASH}" <<'PY'
import json, os, sys
f, name, h, key, rh = sys.argv[1:6]
d = json.load(open(f))
d.setdefault("users", [{}])
# The privileged user (the SUPERADMIN on primary images) ALWAYS gets sudo: with
# root login locked by default, sudo is its only escalation path. password-gated
# by default; NOPASSWD only when SUDO_NOPASSWD=true. Default groups include wheel.
nopw = os.environ.get("SUDO_NOPASSWD", "false") == "true"
d["users"][0].setdefault("groups", ["wheel", "audio", "video", "usb"])
d["users"][0].update({"name": name, "password_hash": h, "ssh_authorized_keys": [key],
                      "sudo": True, "sudo_nopasswd": nopw})
root = d.setdefault("root", {})
if rh:
    # Root login enabled: store ONLY the salted+hashed password, clear any lock.
    root["password_hash"] = rh
    root["locked"] = False
else:
    # Default hardened posture: no root password; provision.sh locks the account.
    root["password_hash"] = ""
    root["locked"] = True
json.dump(d, open(f, "w"), indent=2)
PY
    # Pin the privileged Tailscale-SSH user to this admin (the superadmin for the
    # primary core/cluster-node images). The headscale SSH ACL (policy.hujson)
    # then admits ONLY this user over the tailnet; root + others are denied.
    PROV="${OUT_DIR}/provision.json"
    [ -f "${PROV}" ] && python3 - "${PROV}" "${ADMIN}" <<'PY'
import json, sys
f, name = sys.argv[1:3]
d = json.load(open(f))
ts = d.setdefault("tailscale", {})
ts["ssh_user"] = name          # the operator/superadmin SSH login over the tailnet
ts.setdefault("ssh", True)     # expose Tailscale SSH (ACL-scoped to ssh_user)
ua = ts.get("up_args", "")
if "--ssh" not in ua.split():
    ts["up_args"] = (ua + " --ssh").strip()
json.dump(d, open(f, "w"), indent=2)
PY
    # Optional outbound-mail + GitHub/Discord OAuth creds for the cluster (pki
    # node carries the cluster config + secrets). Absent by default.
    provision_mail_oauth
    # headscale's OIDC app client-secret (deterministically minted by
    # gen-cluster-secrets.sh, carried forward here — never re-generated).
    provision_headscale_oidc_secret
    echo; echo "Done (pki — config node). Generated:"
    if [ "${GEN_ROOT_PASSWORD}" = true ]; then
        echo "  ${OUT_DIR}/users.json            (default accounts: admin '${ADMIN}' hashed + root login ENABLED, hashed)"
    else
        echo "  ${OUT_DIR}/users.json            (default account: admin '${ADMIN}' hashed; root login LOCKED — no password)"
    fi
    echo "  ${OUT_DIR}/provision.json        (all-services config for the cluster)"
    echo "  ${OUT_DIR}/secrets/mail.json     (OPTIONAL SMTP creds; empty = mail disabled)"
    echo "  ${OUT_DIR}/secrets/cluster-creds.json  (OPTIONAL mail+OAuth; read by gen-cluster-secrets.sh)"
    echo "  ${OUT_DIR}/ssh/${ADMIN}.authorized_keys  (operator PUBLIC key -> baked into '${ADMIN}' authorized_keys)"
    echo "  ${KEYFILE}       (operator PRIVATE SSH key — stays on the key-USB, off-image;"
    echo "                                          SSH into the node AS '${ADMIN}' over Tailscale: ssh -i ssh/${KEYFILE##*/} ${ADMIN}@<tailnet-ip>)"
else
    # ── worker node: KEYS ONLY — no default users; break-glass root key only ──
    # Default user accounts live ONLY on the pki node's USB. A worker carries
    # keys (cluster join + CA + mesh authkey + break-glass SSH), joins the pki
    # control-plane, and receives all config + secrets from there.
    rm -f "${OUT_DIR}/users.json"
    cp "${KEYFILE}.pub" "${OUT_DIR}/ssh/root.authorized_keys"
    echo; echo "Done (worker '${ROLE}' — keys only, no users.json). Generated:"
    echo "  ${OUT_DIR}/provision.json        (join/mesh/CA keys only — fill in the join token + CA hash)"
    echo "  ${OUT_DIR}/ssh/root.authorized_keys   (break-glass SSH; ${KEYFILE##*/} is the private key)"
    echo "    NOTE: root SSH needs an image built with a root-login setting of prohibit-password;"
    echo "          with the default (no) the key is installed but sshd refuses root, and"
    echo "          keys-provision logs a WARNING saying so."
    echo "  Add: kubernetes/pki/ca.crt, kubernetes join token, tailscale/authkey, certs/cluster-ca.crt"
fi

# ── Optional test-image administrator (any role) ───────────────────
if [ -n "${TEST_ADMIN}" ]; then
    python3 - "${OUT_DIR}/users.json" "${TEST_ADMIN%%:*}" "${TEST_ADMIN#*:}" <<'PY'
import json, os, sys
f, name, keyfile = sys.argv[1:4]
d = json.load(open(f)) if os.path.exists(f) else {}
# "*" = no password can ever match, yet the account is not locked, so sshd takes the key.
d.setdefault("users", []).append({
    "name": name, "comment": "Test-image administrator (key only)",
    "groups": ["wheel"], "shell": "/bin/bash", "sudo": True, "sudo_nopasswd": True,
    "password_hash": "*", "test_only": True,
    "ssh_authorized_keys": [open(keyfile).read().strip()]})
json.dump(d, open(f, "w"), indent=2)
PY
    chmod 0600 "${OUT_DIR}/users.json"
    echo "  test administrator '${TEST_ADMIN%%:*}': key only; created on --env test images, refused on prod"
fi

# ── Per-API JKS keystores + cluster truststore ─────────────────────
# The cluster CA + per-service mTLS keystores + the Java truststore are
# generated on the pki/config node. Workers receive only the CA cert +
# truststore (copy keystores/truststore.* and certs/cluster-ca.crt from the
# pki node's output); the per-service keystores are pushed to Vault by
# scripts/gen-cluster-secrets.sh and synced into the namespaces.
if [ "${ROLE}" = "pki" ]; then
    echo; echo "==> Generating per-API JKS keystores + truststore (cluster CA)"
    # Forward an EXISTING CA, if one was provided, so every minted mTLS leaf is
    # signed by it (and the truststore bundles it). Passed as flags; CA_KEY_PASS
    # is exported (read via `-passin env:` downstream) so it never hits argv.
    KS_CA_ARGS=()
    if [ -n "${CA_CERT}" ] || [ -n "${CA_KEY}" ]; then
        KS_CA_ARGS=(--ca-cert "${CA_CERT}" --ca-key "${CA_KEY}")
        [ -n "${CA_KEY_PASS}" ] && export CA_KEY_PASS
    fi
    bash "${SCRIPT_DIR}/gen-keystores.sh" "${OUT_DIR}" "${KS_CA_ARGS[@]}"
    echo "  keystores in ${OUT_DIR}/keystores (push to Vault: ./scripts/gen-cluster-secrets.sh)"

    # Optional: feed the SAME external CA to kubeadm so the k8s control-plane CA
    # equals the cluster mTLS CA. kubeadm uses an external CA when ca.crt+ca.key
    # are present in /etc/kubernetes/pki BEFORE `kubeadm init`; keys-provision
    # copies kubernetes/pki/* there at first boot. Guarded behind CA-provided;
    # without it the operator-generated kubeadm certs path is unchanged.
    if [ "${CA_KEY_TO_STICK}" = true ]; then
        # Vault pki_int's signing CA: provision_vault (keys-provision) imports
        # certs/cluster-ca.{crt,key} only when BOTH are on the stick. Written
        # decrypted (Vault's TLS Secret needs it so), never via argv, 0600.
        echo "==> Writing the provided CA key to the pki stick for Vault (certs/cluster-ca.key)"
        ( umask 077
          openssl pkey -in "${CA_KEY}" ${CA_KEY_PASS:+-passin env:CA_KEY_PASS} \
              -out "${OUT_DIR}/certs/cluster-ca.key" 2>/dev/null ) \
            || { echo "ERROR: failed to read the CA key for the pki stick" >&2; exit 1; }
        chmod 0600 "${OUT_DIR}/certs/cluster-ca.key" 2>/dev/null || true
        _ca_pub="$(openssl x509 -in "${OUT_DIR}/certs/cluster-ca.crt" -noout -pubkey 2>/dev/null | openssl dgst -sha256 2>/dev/null)"
        _key_pub="$(openssl pkey -in "${OUT_DIR}/certs/cluster-ca.key" -pubout 2>/dev/null | openssl dgst -sha256 2>/dev/null)"
        if [ -z "${_ca_pub}" ] || [ "${_ca_pub}" != "${_key_pub}" ]; then
            rm -f "${OUT_DIR}/certs/cluster-ca.key"
            echo "ERROR: the CA key does not match certs/cluster-ca.crt; removed it from the stick" >&2
            exit 1
        fi
    fi
    # headscale's serving certificate. keys-provision issues it at first boot from
    # the mesh CA key on this stick (certs/cluster-ca.key), naming the node's real
    # addresses, because headscale serves HTTPS itself by default (the embedded DERP
    # relay needs TLS; docs/HEADSCALE-DERP.md). A stick that will NOT carry that key
    # (an external CA without --ca-key-to-stick) gets the certificate here instead,
    # for every address this manifest already names plus HEADSCALE_TLS_SANS
    # (space/comma-separated IPs and names, e.g. the pki node's LAN address);
    # keys-provision uses it when it names the server_url host.
    if [ ! -f "${OUT_DIR}/certs/cluster-ca.key" ] && [ -n "${CA_CERT}" ] && [ -n "${CA_KEY}" ]; then
        _hs_sans="$(
            {
                printf '%s\n' 127.0.0.1 ::1 localhost "headscale.${KEYS_BRAND}-pki.svc.cluster.local" "headscale.${KEYS_BRAND}-pki.svc"
                [ -f "${PROV}" ] && jq -r '[.headscale.server_url, .mesh.endpoint] | .[] | strings' "${PROV}" 2>/dev/null
                # In a Tor mode every node, the pki too, dials https://<control name>:<port>
                # (keys-provision's server_url), so the certificate must name it.
                [ "${MESH_CONTROL_TRANSPORT}" != lan ] && printf '%s\n' "${MESH_CONTROL_NAME}"
                printf '%s\n' "${HEADSCALE_URL:-}"
                [ -f "${PROV}" ] && jq -r '.nodes // [] | .[] | select(.role == "pki") | .ip, .name | strings' "${PROV}" 2>/dev/null
                printf '%s\n' "${HEADSCALE_TLS_SANS:-}" | tr ' ,' '\n\n'
            } | sed -E 's#^https?://##; s#[/?].*$##; s#^\[([^]]+)\](:[0-9]+)?$#\1#; s#^([^:]+):[0-9]+$#\1#' \
              | while IFS= read -r _h; do
                    if [[ "${_h}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || { [[ "${_h}" == *:* ]] && [[ "${_h}" =~ ^[0-9A-Fa-f:.]+$ ]]; }; then
                        echo "IP:${_h}"
                    elif [[ "${_h}" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] && [[ "${_h}" =~ [A-Za-z] ]]; then
                        echo "DNS:${_h,,}"
                    fi
                done | awk '!seen[$0]++' | paste -sd, -
        )"
        _hs_tmp="$(mktemp -d)"
        mkdir -p "${OUT_DIR}/headscale"
        printf 'subjectAltName=%s\nbasicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\n' \
            "${_hs_sans}" > "${_hs_tmp}/ext"
        if ( umask 077
             openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-384 -nodes -subj "/CN=headscale" \
                 -keyout "${OUT_DIR}/headscale/tls.key" -out "${_hs_tmp}/tls.csr" \
             && openssl x509 -req -in "${_hs_tmp}/tls.csr" -CA "${CA_CERT}" -CAkey "${CA_KEY}" \
                 ${CA_KEY_PASS:+-passin env:CA_KEY_PASS} -set_serial "0x$(openssl rand -hex 16)" -days 825 -sha384 \
                 -extfile "${_hs_tmp}/ext" -out "${_hs_tmp}/leaf.crt" ) >/dev/null 2>&1 \
           && cat "${_hs_tmp}/leaf.crt" "${OUT_DIR}/certs/cluster-ca.crt" > "${OUT_DIR}/headscale/tls.crt"; then
            chmod 0600 "${OUT_DIR}/headscale/tls.key"
            echo "==> headscale TLS: the CA key stays off this stick, so its serving certificate is issued here"
            echo "    (headscale/tls.{crt,key}, 825 days) for ${_hs_sans}"
            echo "    Set HEADSCALE_TLS_SANS to the pki node's LAN address(es) if it is not listed: keys-provision"
            echo "    serves plain HTTP (no relay for peers without a direct path) when the certificate does not name it."
        else
            rm -f "${OUT_DIR}/headscale/tls.key" "${OUT_DIR}/headscale/tls.crt"
            echo "ERROR: could not issue headscale's serving certificate from ${CA_CERT}" >&2
            rm -rf "${_hs_tmp}"; exit 1
        fi
        rm -rf "${_hs_tmp}"
    fi
    if [ "${KUBEADM_CA}" = false ] && [ -n "${CA_CERT}" ] && [ -n "${CA_KEY}" ]; then
        echo "==> kubeadm keeps its own CA (--no-kubeadm-ca): kubernetes/pki/ca.* not seeded"
    elif [ -n "${CA_CERT}" ] && [ -n "${CA_KEY}" ]; then
        echo "==> Seeding the provided CA as the kubeadm control-plane CA (kubernetes/pki/ca.{crt,key})"
        mkdir -p "${OUT_DIR}/kubernetes/pki"
        cat "${CA_CERT}" > "${OUT_DIR}/kubernetes/pki/ca.crt"
        if [ -n "${CA_KEY_PASS}" ]; then
            # Decrypt to the unencrypted ca.key kubeadm needs; the key never
            # appears on argv (env: passin) and is locked to 0600.
            openssl pkey -in "${CA_KEY}" -passin env:CA_KEY_PASS \
                -out "${OUT_DIR}/kubernetes/pki/ca.key" 2>/dev/null \
                || { echo "ERROR: failed to decrypt CA key for kubeadm seeding" >&2; exit 1; }
        else
            cat "${CA_KEY}" > "${OUT_DIR}/kubernetes/pki/ca.key"
        fi
        chmod 0600 "${OUT_DIR}/kubernetes/pki/ca.key" 2>/dev/null || true
        echo "    kubeadm will sign control-plane certs off this CA (external-CA mode)."
    fi
else
    if [ "${CA_KEY_TO_STICK}" = true ]; then
        echo "ERROR: --ca-key-to-stick is for --role pki only (a ${ROLE} stick never carries the CA key)" >&2
        exit 1
    fi
    if [ -n "${CA_CERT}" ]; then
        # The cluster CA CERTIFICATE on a worker stick: openssl x509 re-encodes the
        # certificate alone, so nothing else in CA_CERT can reach this stick.
        mkdir -p "${OUT_DIR}/certs"
        openssl x509 -in "${CA_CERT}" -out "${OUT_DIR}/certs/cluster-ca.crt" 2>/dev/null \
            || { echo "ERROR: CA cert is not a valid PEM X.509 certificate: ${CA_CERT}" >&2; exit 1; }
        echo "  (worker) certs/cluster-ca.crt written from the provided CA certificate"
        [ -z "${CA_KEY}" ] || echo "  (worker) the CA key is NOT written to a ${ROLE} stick (pki only)" >&2
        echo "  (worker) copy the truststore from the pki node if this node runs Java services:"
        echo "    pki:${OUT_DIR}/keystores/truststore.jks    -> keystores/truststore.jks"
    else
        echo "  (worker) copy the cluster CA + truststore from the pki node:"
        echo "    pki:${OUT_DIR}/certs/cluster-ca.crt        -> certs/cluster-ca.crt"
        echo "    pki:${OUT_DIR}/keystores/truststore.jks    -> keystores/truststore.jks"
        echo "  (worker) certs/cluster-ca.crt is REQUIRED to join the mesh: the pki node's headscale"
        echo "    serves HTTPS with a certificate from that CA (docs/HEADSCALE-DERP.md), and this node"
        echo "    trusts it only once keys-provision installs the stick's certs/*.crt. Or pass --ca-cert."
    fi
fi

# ── Domain CA trust certificates (PUBLIC; every profile) ───────────────────────
for _tc in "${TRUST_CERTS[@]}"; do
    _tn="${_tc%%=*}"; _tf="${_tc#*=}"
    mkdir -p "${OUT_DIR}/certs"
    openssl x509 -in "${_tf}" -out "${OUT_DIR}/certs/${_tn}.crt" 2>/dev/null \
        || { echo "ERROR: --trust-cert ${_tn}: cannot write certs/${_tn}.crt" >&2; exit 1; }
    echo "  certs/${_tn}.crt (trusted on this node)"
done

# ── Placement guard: only the pki stick may carry a CA private key ─────────────
# certs/ and kubernetes/pki/ are copied onto the node (/etc/ssl/keys,
# /etc/kubernetes/pki); a worker needs no private key in either. Nor may a worker
# stick carry the control onion key (mesh control over Tor): its address, yes.
if [ "${ROLE}" != "pki" ]; then
    if [ -n "$(find "${OUT_DIR}" -name 'hs_ed25519_secret_key' -print -quit 2>/dev/null)" ]; then
        echo "ERROR: an onion secret key landed on a ${ROLE} stick; only the pki stick may carry the control onion key:" >&2
        find "${OUT_DIR}" -name 'hs_ed25519_secret_key' >&2
        exit 1
    fi
    for _d in certs kubernetes/pki; do
        [ -d "${OUT_DIR}/${_d}" ] || continue
        if grep -rla -- 'PRIVATE KEY-----' "${OUT_DIR}/${_d}" >/dev/null; then
            echo "ERROR: a private key landed in ${_d}/ on a ${ROLE} stick; only the pki stick may carry a CA key:" >&2
            grep -rla -- 'PRIVATE KEY-----' "${OUT_DIR}/${_d}" >&2 || true
            exit 1
        fi
    done
fi

echo
echo "Next:"
echo "  1. Review ${OUT_DIR}/provision.json"
echo "  2. sudo ./scripts/make-keys-usb.sh /dev/sdX ${OUT_DIR}"
echo "  3. ssh -i ${KEYFILE} <user>@<node-address>"
