#!/usr/bin/env bash
# Build a hardened Gentoo aarch64 image for the NVIDIA Jetson Orin family
# (Tegra234 — Orin Nano / Orin NX developer kits) using the same crossdev
# toolchain + shared mesh/provisioning plumbing as the Pi5/Frite/x86 images.
#
# ############################################################################
# ##  STATUS: EXPERIMENTAL — HARDWARE VALIDATION PENDING                    ##
# ##  The build flow mirrors the PROVEN RPi5/Frite cross path and passes    ##
# ##  every static/dry-run check (--print-plan, bash -n, arg matrix), but   ##
# ##  no physical Orin has booted an image from this builder yet. See       ##
# ##  specs-jetson/README.md before treating any artifact as shippable.    ##
# ############################################################################
#
# WHY a separate builder (not a flag on build-rpi5-stage4.sh): the Orin boots a
# fundamentally different chain — NVIDIA UEFI (edk2-nvidia) in QSPI-NOR distro-
# booting /boot/extlinux/extlinux.conf off the root filesystem. There is NO
# raspberrypi-firmware, NO config.txt, and NO u-boot to vendor (the Frite's
# problem); the QSPI firmware is updated out-of-band (recovery-mode tegraflash —
# see specs-jetson/installer/TEGRAFLASH.md). It is also a different PURPOSE mix:
# an arm64 EDGE-AI node family (plus a desktop variant), not a lean GXL desktop.
#
# ROLES (--role):
#   edge-ai  (DEFAULT, the headline) — GPU inference k8s worker: joins the mesh
#            + cluster and hosts the arch-portable `edge-ai` service (Ollama,
#            OpenAI-compatible /v1) exactly like the x86 RTX host.
#   backend-gpu — GPU k8s worker WITHOUT the inference service. The SAME role x86
#            builds under the same name (it was `gpu-host` here, `be+gpu` there).
#   omnibus  — full-stack single node (pki+backend+frontend+gpu on one Orin:
#            headscale control plane + kubeadm init). Was `full` here, `omnibus`
#            on x86; one role, one name.
#   desktop  — arm64 client desktop (lean LXDE; mesh client, no k8s).
#
# KERNEL DECISION (--kernel-flavor, see specs-jetson/kernel/README.md):
#   mainline (DEFAULT, the buildable route): gentoo-sources arm64 + the Tegra234
#            DT fragments. Boots headless-node hardware; NO CUDA (the GA10B iGPU
#            needs NVIDIA's nvgpu) — the edge-ai service runs CPU-only until the
#            node moves to the L4T stack.
#   l4t      (STUBBED): NVIDIA's L4T/BSP kernel + CUDA userspace. EULA-gated
#            downloads — documented, not automated; the builder exits with a
#            hard error pointing at specs-jetson/installer/TEGRAFLASH.md.
#
# This image JOINS THE TAILSCALE MESH exactly like the other node images: same
# shared specs/ provisioning engine (keys-provision), same headscale/tailscale
# static arm64 binaries, same hardened key-only sshd, same device-license
# registry posture. Cluster roles bake the SAME shared specs/cluster GitOps
# tree the rpi5/x86 node builders bake (the edge-ai manifests are arch-portable).
#
# Run as root (sudo): the cross-emerge merges into the sysroot's vdb and writes
# the host emerge log/cache (fakeroot is NOT enough). --print-plan needs NO root.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SPECS_DIR="${SCRIPT_DIR}/specs-jetson"   # aarch64/Tegra-specific specs
SHARED_SPECS="${SCRIPT_DIR}/specs"       # arch-agnostic specs (mesh, provisioning, sshd, cluster)

# Supply-chain download verification (OWASP) — same shared helper as the other
# builders so the stage3/headscale/tailscale fetches are GPG/checksum-verified.
# shellcheck source=scripts/_download-lib.sh
source "${SCRIPT_DIR}/scripts/_download-lib.sh"
# Shared /etc/shadow password-KDF helper (ph_crypt_hash): yescrypt ($y$) where
# the build host's libcrypt provably supports it, SHA-512 crypt ($6$) fallback.
# shellcheck source=scripts/_passhash-lib.sh
source "${SCRIPT_DIR}/scripts/_passhash-lib.sh"
# shellcheck source=scripts/_domain-idp-lib.sh
source "${SCRIPT_DIR}/scripts/_domain-idp-lib.sh"
# shellcheck source=scripts/_tor-domains-lib.sh
source "${SCRIPT_DIR}/scripts/_tor-domains-lib.sh"
# Greeter SSO login path (desktop_sso_bake / desktop_sso_verify): the same
# /etc/pam.d/lightdm stack and helper every desktop image bakes. See
# scripts/_desktop-sso-lib.sh and docs/DESKTOP-LOGIN-SSO.md.
# shellcheck source=scripts/_desktop-sso-lib.sh
source "${SCRIPT_DIR}/scripts/_desktop-sso-lib.sh"
# THE role vocabulary (scripts/_roles-lib.sh). This builder's own comments already
# said `gpu-host` was "the be+gpu analogue" and `full` "the omnibus analogue" — they
# were the SAME logical roles under two more names. They are now spelled the same as
# on x86 (backend-gpu / omnibus); gpu-host / gpu_host / full stay accepted forever.
# shellcheck source=scripts/_roles-lib.sh
source "${SCRIPT_DIR}/scripts/_roles-lib.sh"

# Cross-dracut helper: qemu-aarch64 binfmt registration + the availability
# predicate the --encrypt-root fail-fast preflight and the qemu-chroot initramfs
# strategy rely on. Sourced for consistency with the other ARM boards; note that
# Jetson currently hard-errors on --encrypt-root earlier (single boot+root
# partition), so the preflight/register below are inert TODAY and "just work" if
# Jetson gains a separate boot partition. See scripts/_dracut-cross-lib.sh.
# Host-safety guard: the container predicate gating every HOST-mutating step
# (the /etc/portage seeds + the host emerge below, and _dracut-cross-lib.sh's
# kernel-global binfmt registration). Fail-safe: an unproven runtime is treated
# as the operator's real machine and nothing is written. See
# scripts/_host-guard-lib.sh.
# shellcheck source=scripts/_host-guard-lib.sh
source "${SCRIPT_DIR}/scripts/_host-guard-lib.sh"
# Per-board binpkg-pool fingerprint guard (shared-binpkg track): the load-bearing
# SIGILL safety net — REFUSES --usepkg reuse of a pool whose (CHOST + exact
# CFLAGS/-mcpu + profile) fingerprint != this build's. All aarch64 boards share
# CHOST but differ in -mcpu, and portage's --binpkg-respect-use ignores CFLAGS.
# shellcheck source=scripts/_binpkg-pool-lib.sh
source "${SCRIPT_DIR}/scripts/_binpkg-pool-lib.sh"
# Shared build-asset root (stage3 seed cache + fleet distfiles + per-BOARD binpkg
# pool) and its flock discipline — the ONE resolver every builder uses, so the path
# logic is not duplicated across ten scripts. See scripts/_shared-assets-lib.sh and
# docs/SHARED-BINPKG.md.
# shellcheck source=scripts/_shared-assets-lib.sh
source "${SCRIPT_DIR}/scripts/_shared-assets-lib.sh"
# Mounts left under the build system by a crashed run are listed and refused
# before the stage3 is extracted over them or a second bind is stacked on them
# (#659). This cross builder shares only THAT part of the resume library with
# the x86 builder. Its static-library restore does not apply: no clean step
# deletes *.a here, and the aarch64 cross toolchain links against its own
# /usr/aarch64-unknown-linux-gnu (`aarch64-unknown-linux-gnu-gcc -print-sysroot`),
# never ${SYSROOT}. The owner gate applies to a ROOT build only: a non-root build
# owns this sysroot by design (the stage3 is extracted with --no-same-owner
# below), while a root build's user-owned tree would reach the image, because
# the media this builder makes straight from the sysroot keep its owners (see
# the resume branch of the Extract phase).
# shellcheck source=scripts/_builder-resume-lib.sh
source "${SCRIPT_DIR}/scripts/_builder-resume-lib.sh"
# Seed-derived PYTHON_TARGETS/PYTHON_SINGLE_TARGET (pt_apply_seed_targets).
# A frozen python3_NN literal is a BUG — see docs/PYTHON-TARGETS-SEED-DRIFT.md.
# shellcheck source=scripts/_python-targets-lib.sh
source "${SCRIPT_DIR}/scripts/_python-targets-lib.sh"
# The Studio Desktop step (default session, extra local accounts, Flatpak apps,
# Python targets, portage overlay). Every DC_* knob defaults to "emit nothing".
# shellcheck source=scripts/_desktop-config-lib.sh
source "${SCRIPT_DIR}/scripts/_desktop-config-lib.sh"
# shellcheck source=scripts/_extra-drivers-lib.sh
source "${SCRIPT_DIR}/scripts/_extra-drivers-lib.sh"
# shellcheck source=scripts/_portage-config-lib.sh
source "${SCRIPT_DIR}/scripts/_portage-config-lib.sh"
# ── BEGIN shared block: SELinux node-policy lib ───────────────────────────────
# shellcheck source=scripts/_selinux-policy-lib.sh
source "${SCRIPT_DIR}/scripts/_selinux-policy-lib.sh"
# Whether this image carries SELinux, worded the same in every build summary and
# in publish-manifest.json (riscv64 ships "no SELinux"; hugmesh-generator#1059).
source "${SCRIPT_DIR}/scripts/_selinux-posture-lib.sh"
# ── END shared block: SELinux node-policy lib ─────────────────────────────────
# Requested-atom completeness gate (cross-build twin of build-x86-host-stage4.sh's
# in-chroot gate, PR #461/#465): after the --keep-going payload emerge, every
# requested atom must be in the TARGET sysroot's vdb or the build fails listing
# the gaps — the binary assert below it misses anything without a probed binary
# (the exact hole that shipped firewalld-less rpi5 images, see the lib header).
# The kernel tier also closes THIS builder's worst degradation: a failed
# sys-kernel/gentoo-sources emerge used to warn-skip Phase 3 and exit 0 with a
# kernel-less stage4 and NO .img ("stage4 is still usable via TEGRAFLASH.md
# layering" — true only when the operator CHOSE that with --skip-kernel).
# shellcheck source=scripts/_payload-gate-lib.sh
source "${SCRIPT_DIR}/scripts/_payload-gate-lib.sh"
# ── BEGIN shared block: emerge-plan preview (lib) ─────────────────────────────
# Read-only --pretend plan preview emitted immediately before the multi-package
# emerge sections (system + image) so the Studio can list what WILL be
# installed up front — portage prints no resolved plan during a normal merge,
# so the list must come from a deliberate pretend pass. Host-side source (the
# cross lane emerges from the host; x86 stages the same lib into its chroot).
# Opt out with --no-emerge-plan; every failure path inside the lib WARNs and
# returns 0 — a cosmetic preview never costs an image. See
# docs/EMERGE-PLAN-PREVIEW.md for the honest cost discussion.
# shellcheck source=scripts/_emerge-plan-lib.sh
source "${SCRIPT_DIR}/scripts/_emerge-plan-lib.sh"
# ── END shared block: emerge-plan preview (lib) ───────────────────────────────
# shellcheck source=scripts/_dracut-cross-lib.sh
source "${SCRIPT_DIR}/scripts/_dracut-cross-lib.sh"

# NODE-STORAGE bake: bake_node_storage() — ONE definition of the four-file bake for
# every builder, so tests/node-storage/test-bake-coverage.sh can EXECUTE it against a
# sandbox sysroot instead of grepping this file for strings that a comment, a wrong
# destination or a dead branch all leave untouched.
# shellcheck source=scripts/_node-storage-bake-lib.sh
source "${SCRIPT_DIR}/scripts/_node-storage-bake-lib.sh"
# NODE-REPORT bake: bake_node_report() — the two node report helpers (the enrollment
# self-report and the ROLE_NODE_REPORT token), one definition every builder runs, so
# tests/scripts/test-node-report-bake.sh can execute it against a sandbox sysroot.
# shellcheck source=scripts/_node-report-bake-lib.sh
source "${SCRIPT_DIR}/scripts/_node-report-bake-lib.sh"
# OPTIONAL-SERVICE gate: gate_optional_services() + every _opt_* helper/renderer,
# the ONE definition build-rpi5-stage4.sh and build-x86-host-stage4.sh source too.
# Until 2026-11-12 this builder baked the WHOLE specs/cluster tree ungated, so a
# Jetson cluster image applied every optional service's Application whatever was
# selected (tests/scripts/test-selected-services-only.sh A4).
# shellcheck source=scripts/_optional-services-lib.sh
source "${SCRIPT_DIR}/scripts/_optional-services-lib.sh"
# The Tor onion node service's agent files (hugmesh-generator#579).
# shellcheck source=scripts/_tor-node-bake-lib.sh
source "${SCRIPT_DIR}/scripts/_tor-node-bake-lib.sh"

WORK_DIR=""
BUILD_SUBDIR="${BUILD_SUBDIR:-snap-build-jetson}"  # per-arch isolation (never shares the Pi/Frite/x86 sysroot)
DISTDIR_SRC="${SNAP_DISTDIR_SRC:-}"   # --distdir DIR / SNAP_DISTDIR_SRC env: shared READ-ONLY distfiles cache (arch-independent sources → safe fleet-wide). Empty = private per-build DISTDIR only.
# --shared-assets DIR / --no-shared-assets (env: HUGMESH_SHARED_ASSETS): the fleet's
# SHARED build-asset root — stage3 seed cache, distfiles, and the per-BOARD binpkg
# pool. Empty ⇒ "${WORK_DIR}/shared", which the Makefile's `-v $(WORK_DIR):/out`
# docker mount already covers (no new mount). --no-shared-assets restores the legacy
# per-BUILD_ROOT seed/distfiles/pkgdir paths byte-for-byte.
SHARED_ASSETS_DIR="${HUGMESH_SHARED_ASSETS:-}"
SHARED_ASSETS_ENABLED=true
PACKAGES_ONLY=false   # --packages-only: prebuild the per-board binpkg pool then exit BEFORE image assembly (kernel/img/iso/tar). Host/CI build-phase flag, NOT a Studio ImageConfig field.
# --allow-missing-packages : accept a KNOWINGLY degraded image. The payload emerge
# runs --keep-going; the requested-atom completeness gate after it then FAILS the
# build when any requested atom did not actually install. Escape hatch only —
# never a Studio field. NB: it can NOT bypass the kernel tier (a kernel-less
# image is unbootable, not degraded; --skip-kernel is the only kernel opt-out).
ALLOW_MISSING_PACKAGES=false
# --linux-firmware / --no-linux-firmware (DEFAULT ON) and --extra-drivers LIST: the DESKTOP
# role's firmware package and "Additional drivers" (scripts/_extra-drivers-lib.sh). Cluster
# node roles ignore both.
LINUX_FIRMWARE=true
EXTRA_DRIVERS=""
# --no-emerge-plan : skip the read-only `--pretend` plan-preview pass that runs
# before the system and image emerges (scripts/_emerge-plan-lib.sh). The pass
# is a SECOND full dependency resolution per planned section — real, unmeasured
# cost, see docs/EMERGE-PLAN-PREVIEW.md — whose only product is the Studio's
# up-front "packages that WILL be installed" list. Build-phase opt-out in the
# --allow-missing-packages class (never a Studio field); the emission itself is
# failure-tolerant either way (WARN + no plan, never an aborted build).
EMERGE_PLAN_ENABLED=true
CROSS_TARGET="aarch64-unknown-linux-gnu"
REL_VERSION="2026.0"

# ── BOARD TABLE ────────────────────────────────────────────────────
# Selected by --board. Fills the GCC CPU + the mainline board DTB. The Orin Nano
# Super Developer Kit (the target hardware) is the default; the NX modules share
# the same carrier + flow and are listed for completeness (untested).
JETSON_BOARD="orin-nano"                 # orin-nano | orin-nano-4gb | orin-nx-8gb | orin-nx-16gb
JETSON_DEFCONFIG="defconfig"             # generic arm64 mainline defconfig
JETSON_KERNEL_IMG="Image"
KERNEL_FLAVOR="mainline"                 # mainline (buildable) | l4t (stubbed; documented)
# Board-derived values. Empty here; select_board() fills any the operator did
# NOT override on the CLI (explicit --cpu/--dtb always wins regardless of order).
RPI_CPU=""                               # Orin CPUs are Cortex-A78AE
JETSON_DTB=""
JETSON_BOARD_DESC=""

JOBS="$(nproc)"
SKIP_KERNEL=false
SKIP_CLEAN=false
RESUME=false
IMAGE_ONLY=false          # skip Phase 1-3 entirely; go straight to image assembly

ROLE="edge-ai"                           # edge-ai (DEFAULT) | backend-gpu | omnibus | desktop
                                         # RE-SPELLED, never re-pointed: the same image
                                         # the old `edge_ai` default built. edge_ai /
                                         # gpu-host / gpu_host / full still accepted.
DESKTOP="none"                           # derived: 'light' for --role desktop, else none
BUILD_IMG=true                           # produce the flashable raw .img (SD/NVMe); stage4 always emitted
ROOT_MiB=0                               # 0 = role default (set below); --img-size overrides
IMG_SIZE_SET=false
GROW_POLICY="fill"
COMPRESS_IMG=false
COMPRESS_LEVEL=9        # xz preset --compress uses (0-9); --compress-level N
EXTRA_PACKAGES=""
PACKAGES_ADD=""          # --packages-add : atoms to add on top of the derived set
PACKAGES_DROP=""         # --packages-drop: default-set atoms to remove (mandatory floor honored)
TIMEZONE="UTC"
HOSTNAME=""
CLUSTER_DOMAIN="hugmesh.net"
# Orchestration superdomain (WS-SUPER-B): the mesh control plane's MagicDNS suffix every
# node joins. "" = builder default (legacy byte-identical). The Studio emits --superdomain
# <effective> only for MESH builds; permanently internal, never the go-live apex.
SUPERDOMAIN=""
BRAND="hugmesh"
BRAND_TITLE="HugMesh Systems"
ORG="hugmesh"
# ENV (test|prod) selector — same semantics as the cluster builders: it shapes
# branding/creds and gates the baked cluster tree's env apps posture.
ENV="test"
# OPTIONAL services baked into a cluster role's GitOps tree. The same selection
# model and built-in default as build-rpi5-stage4.sh: the user-level set, the
# DEFAULT-ON set (akkoma tuwunel phpbb; ghcr.io/hugmesh/hugmesh-akkoma is published
# for linux/arm64 as well as amd64), `all` for the whole user-level set, and
# EXCLUDE_SERVICES subtracting last. The edge-ai and omnibus roles fold `edge-ai`
# in (the role's own service). brand.conf narrows; --optional-services overrides
# both. Every unselected slug is pruned from the baked tree by gate_optional_services.
USER_LEVEL_SERVICES="akkoma tuwunel phpbb games owncast tube character-studio character-forge"
OPTIONAL_SERVICES="${OPTIONAL_SERVICES:-akkoma tuwunel phpbb}"
EXCLUDE_SERVICES="${EXCLUDE_SERVICES:-}"
CONFIG_FILE=""
DEFAULT_USER="jetson"
# NO baked default password (fleet OWASP posture): real creds come from the KEYS
# USB; a keyless first boot mints a random one-time password + locks root.
#
# ── Standalone posture (mirrors build-x86-host-stage4.sh) ──────────
# --standalone composes onto --role desktop: no mesh, a normal local user logs
# in with a password set at build time instead of the KEYS-USB-provisioned
# account, and forces --encrypt-root (LUKS2-encrypted root).
STANDALONE=false        # --standalone : local user, no mesh, LUKS2-encrypted root
LOCAL_USER=""           # --local-user NAME : the standalone local login account
LOCAL_USER_PASS=""      # --local-pass PASS : plaintext; hashed at build, never baked raw
LOCAL_PASS_FILE=""      # --local-pass-file FILE : the same password read from a file (keeps it off argv)
LOCAL_ADMIN=false       # --local-admin : the local login account is an administrator (sudo); without it, it is not, on ANY image
# ── LUKS2 root encryption — BAKE-TIME, unlike x86/Frite/RPi5's install-time
# model: the Orin has no separate installer step (build_img() IS the only
# artifact, a single ext4 root written directly by the cross-build host), so
# the LUKS2 container is formatted as part of THIS build, not a later install
# run on/against the target. Independently triggerable from --standalone, same
# as the other platforms — encrypts whatever --role is being built today, not
# just --role desktop.
ENCRYPT_ROOT=false      # --encrypt-root : LUKS2-encrypt the root (bake-time)
LUKS_PASS=""            # --luks-pass PASS : plaintext; used directly by cryptsetup at
LUKS_PASS_FILE=""      # --luks-pass-file FILE : the same passphrase read from a file (keeps it off argv)
                        # bake time. Omit it and a random passphrase is generated and
                        # printed ONCE at the end of the build (first-boot-changeable
                        # via `cryptsetup luksChangeKey` — there is no first-boot mint
                        # step here the way there is for LOCAL_PASSHASH, since the
                        # passphrase must already exist before the LUKS container can
                        # be formatted at build time).

# ── Radio attack surface (DISABLED BY DEFAULT — hardened posture) ──
ENABLE_WIFI="${ENABLE_WIFI:-auto}"   # auto = ON for a desktop (person-device) image, OFF for every other role; true/false force it (brand.conf / Studio lock)
ENABLE_BLUETOOTH="${ENABLE_BLUETOOTH:-false}"
# Root SSH login DISABLED by default (hardened); opt back in with --permit-root-login.
PERMIT_ROOT_LOGIN="${PERMIT_ROOT_LOGIN:-no}"
# glibc arm64 stage3 seed ON PURPOSE (not musl): the CUDA-on-Tegra userspace —
# the whole point of the L4T flavor this platform is headed for — links glibc.
SEED_STAGE3_URL="https://distfiles.gentoo.org/releases/arm64/autobuilds/latest-stage3-arm64-openrc.txt"
DLV_OFFLINE_KEYRING="${DLV_OFFLINE_KEYRING:-${SCRIPT_DIR}/scripts/gentoo-release-key.asc}"

# Mesh VPN (installed as upstream static arm64 binaries, not emerged) — IDENTICAL
# to the Pi5/Frite images so the Orin joins the same headscale/tailscale mesh.
HEADSCALE_VERSION="0.23.0"
# Opt-in: ALSO list Tailscale's public DERP map in headscale. Default OFF: the pki
# node's headscale runs its embedded relay only, so the mesh starts and relays
# offline (docs/HEADSCALE-DERP.md). --headscale-public-derp or env/brand.conf
# HEADSCALE_PUBLIC_DERP=true bakes /etc/hugmesh/headscale-public-derp.
HEADSCALE_PUBLIC_DERP="${HEADSCALE_PUBLIC_DERP:-false}"
TAILSCALE_VERSION="1.78.1"
SKIP_MESH=false
SKIP_TAILSCALE=false
# --with-tailscale keeps the tailnet client on a --standalone desktop (situation 2
# of docs/DESKTOP-LOGIN-SSO.md: on a tailnet, never mesh-associated); --skip-mesh
# drops it. "" = the posture default (mesh desktop ON, --standalone OFF).
MESH_FORCED=""
# Greeter SSO (the Casdoor/OIDC device-flow sign-in at lightdm). ON for a mesh
# desktop; --standalone turns it OFF unless --with-sso / --sso-issuer.
SKIP_SSO=false
SSO_FORCED=""
SSO_ISSUER=""

# --print-plan: resolve + validate everything, print the machine-greppable build
# plan (one PLAN_KEY=VALUE per line) and exit 0 BEFORE any mutation (no root, no
# disk writes, no network). The CLI/make/menu/Studio channels + the build-matrix
# harness (tests/build-matrix/check.sh) verify every role/flag combo through it.
PRINT_PLAN=false

RED='\033[0;31m'; GREEN='\033[0;32m'; CYAN='\033[0;36m'; YELLOW='\033[0;33m'
BOLD='\033[1m'; RESET='\033[0m'
banner() { echo -e "\n${CYAN}${BOLD}==> $1${RESET}"; }
info()   { echo -e "${GREEN}    $1${RESET}"; }
warn()   { echo -e "${YELLOW}    WARNING: $1${RESET}"; }
err()    { echo -e "${RED}    ERROR: $1${RESET}" >&2; }

usage() {
cat <<'MANEOF'
NAME
    build-jetson-stage4.sh - Build a hardened Gentoo aarch64 image for the
    NVIDIA Jetson Orin family (Tegra234) — the arm64 edge-AI node platform —
    joined to the HugMesh Tailscale mesh. EXPERIMENTAL (hardware validation
    pending; see specs-jetson/README.md).

SYNOPSIS
    build-jetson-stage4.sh [OPTIONS]

DESCRIPTION
    Cross-compiles a hardened Gentoo image for the Jetson Orin Nano/NX devkits,
    reusing the aarch64 cross path, the SHARED mesh + KEYS-USB provisioning
    engine, and (for cluster roles) the SHARED specs/cluster GitOps tree — the
    edge-ai inference service manifests are arch-portable, so the same `edge-ai`
    role that runs on the x86 RTX host runs here.

OPTIONS
  Role
    -r, --role ROLE     edge-ai (DEFAULT, the headline: GPU inference k8s worker
                        + the edge-ai service) | backend-gpu (GPU k8s worker, no
                        inference service) | omnibus (full-stack single node:
                        headscale control plane + kubeadm init + all namespaces)
                        | desktop (arm64 client desktop; mesh, no k8s).
                        Old spellings are STILL ACCEPTED, forever, and normalized
                        at parse time: edge_ai=edge-ai, gpu-host/gpu_host=backend-gpu,
                        full=omnibus (scripts/_roles-lib.sh).

  Board / kernel
    --board NAME        orin-nano (DEFAULT: Orin Nano [Super] Developer Kit,
                        8GB, module p3767-0005) | orin-nano-4gb | orin-nx-8gb |
                        orin-nx-16gb (same carrier; UNTESTED).
    --kernel-flavor F   mainline (DEFAULT, the buildable route: gentoo-sources
                        arm64 + the Tegra234 fragments; NO CUDA — the edge-ai
                        service runs CPU-only) | l4t (STUB: NVIDIA's L4T/BSP
                        kernel + CUDA userspace — requires NVIDIA L4T downloads;
                        documented in specs-jetson/, not automated: hard error).
    -c, --cpu CPU       GCC -mcpu/-mtune (default cortex-a78ae — all Orins).
    -d, --defconfig N   Kernel base defconfig (default: defconfig, mainline arm64).
    --dtb PATH          Override the in-tree DTB (e.g.
                        nvidia/tegra234-p3768-0000+p3767-0003.dtb).

  Branding / env / system  (same knobs as the other builders)
    --brand / --brand-title / --org / --cluster-domain / --env test|prod
    --domain-idp DOMAIN=own|superdomain   (repeatable) Casdoor for DOMAIN's sign-in:
        own = a dedicated instance, superdomain = the mesh's (default; bakes
        nothing). Only `own` is baked: /etc/hugmesh/domain-idp. DOMAIN must be
        a lowercase DNS name and not --cluster-domain. See docs/DOMAIN-IDP.md.
    --tor-domain SLUG   (repeatable) A Tor domain's onion key directory name
        (#582), e.g. shop-example. With tor on a node role it is baked into
        /etc/hugmesh/tor/domains and the node mints that domain's onion at first
        boot. Dropped with a warning otherwise.
    --tor-device SLUG   This device's own onion, registered to the domain SLUG
        (#1642 part c). Its key is minted on the device at first boot and never
        leaves it. Needs tor on a node role, like --tor-domain.
    -H hostname / -T timezone / -u user
    -C, --config FILE   drop-in brand.conf profile (sourced; CLI overrides it).

  Optional cluster services  (cluster roles; specs/cluster/optional-services.yaml)
    --optional-services "<slugs>"
                        Space- or comma-separated slugs to bake: akkoma tuwunel
                        phpbb games owncast tube character-studio character-forge
                        (plus edge-ai, tor, ... as on the other builders), or
                        "all". Unlisted slugs are pruned from the baked GitOps tree
                        by gate_optional_services. Built-in DEFAULT is "akkoma
                        tuwunel phpbb"; --role edge-ai and --role omnibus add
                        edge-ai.
                        (env/brand.conf: OPTIONAL_SERVICES)
    --all-services      The whole user-level set (= --optional-services all).
    --exclude-services "<slugs>"
                        Remove these slugs last, however they were selected.
                        (env/brand.conf: EXCLUDE_SERVICES)

  Image
    --img / --no-img    build / skip the flashable raw .img (default: build).
    --img-size MiB      ext4 root size in the .img (default per role; growroot
                        expands it to the medium on first boot).
    --grow fill|none|<size>   first-boot grow policy (default fill).
    --compress          xz-compress the finished image(s) (preset: --compress-level).
    --compress-level N  xz preset 0-9 used by --compress (default 9).
                        Lower is faster and larger; 9 is smallest and has
                        the longest build tail.
    -p PKGS             extra packages appended to the stage4.

  Mesh / radios  (same as the Pi5/Frite builders)
    --headscale-version / --tailscale-version / --skip-mesh / --skip-tailscale
    --mesh-control-transport lan
        Only lan here: this builder cannot bake Tor, so a Tor transport is
        refused (docs/MESH-CONTROL-OVER-TOR.md). (env: MESH_CONTROL_TRANSPORT)
    --headscale-public-derp  Also list Tailscale's public DERP map (default: the
                            embedded relay only — offline-first, docs/HEADSCALE-DERP.md).
    --with-tailscale      Keep the tailnet client on a --standalone desktop (dropped
                          by default) so the greeter SSO can reach an IdP over a
                          tailnet; the image stays standalone (ungoverned).
    --with-sso | --no-sso | --skip-sso   Greeter SSO sign-in (Casdoor/OIDC) ON/OFF.
                          Default ON; --standalone turns it off unless --with-sso.
                          The local password login is always kept.
    --sso-issuer URL      The IdP for the greeter SSO sign-in (https://HOST[/PATH];
                          default https://id.<domain>). Implies --with-sso.
    --permit-root-login no|yes|prohibit-password  (default no)
    --enable-wifi / --enable-bluetooth   (off by default)

  Standalone (local user, no mesh, LUKS2-encrypted root; composes onto
              --role desktop only)
    --standalone         No mesh; a local user logs in with a build-time
                          password instead of the KEYS-USB-provisioned account.
                          Forces --encrypt-root.
    --local-user NAME    The standalone local login account (default: --user).
    --local-pass PASS    Plaintext; hashed at build (yescrypt, $6$ fallback), never
                          baked raw. Omit it and a random one-time password is
                          minted + printed once at first boot instead.
    --local-admin         Make the local login account an administrator (sudo).
                          Without it the account is NOT one on any image, and
                          root stays locked.

  Root disk encryption (LUKS2; bake-time — there is no separate install step
              on this platform, so encryption happens as part of THIS build)
    --encrypt-root       LUKS2-encrypt the root partition. Automatically
                          forced on by --standalone. Requires cryptsetup on
                          the BUILD HOST (not just the target sysroot).
    --luks-pass PASS     Plaintext passphrase for the encrypted root; used
                          directly by cryptsetup at build time. Omit it and a
                          random passphrase is generated and printed ONCE at
                          the end of the build — change it after first boot
                          via `cryptsetup luksChangeKey`.

  Phases
    --skip-kernel / --skip-clean / --resume / --image-only
    --allow-missing-packages
                        Ship the image even if some requested packages failed to
                        merge: the completeness gate warns instead of failing.
                        Cannot bypass the kernel check (a kernel-less image
                        cannot boot; use --skip-kernel to deliberately build
                        without one). Read the missing-atom list first.

    --linux-firmware | --no-linux-firmware

        DESKTOP role: include sys-kernel/linux-firmware (Wi-Fi/Bluetooth/camera blobs). DEFAULT ON.

    --extra-drivers LIST

        DESKTOP role "Additional drivers": comma list of ids from scripts/_extra-drivers-lib.sh.

    --no-emerge-plan
                        Skip the read-only --pretend plan preview emitted
                        before the system and image emerges (the Studio's
                        up-front resolved-package list). Saves one extra
                        dependency resolution per planned section; the
                        build itself is identical with or without it.

  General
    -w, --work-dir DIR  products land here (default ./out).
    --distdir DIR       reuse a shared READ-ONLY distfiles cache (or SNAP_DISTDIR_SRC
                        env); arch-independent sources, safe fleet-wide. New fetches
                        still land in the private build tree. Empty = private only.
    --shared-assets DIR ONE fleet-wide asset root: stage3 seed cache
                        (<DIR>/seed/<arch>), distfiles (<DIR>/distfiles) and the
                        per-BOARD binpkg pool (<DIR>/pkgdir/<board-key>). Default
                        <work-dir>/shared; env HUGMESH_SHARED_ASSETS. The cached seed
                        is RE-VERIFIED (signed DIGESTS) on every reuse.
    --no-shared-assets  opt out — private seed/distfiles/pkgdir under the build tree.
    -j, --jobs N        parallel jobs (default nproc).
    --print-plan        resolve + validate all flags, print the build plan
                        (PLAN_KEY=VALUE lines) and exit 0 — no root, no writes,
                        no network. Invalid combinations exit non-zero.
    -h, --help

EXAMPLES
    # The headline: Orin Nano edge-AI inference node (mainline kernel, CPU-only
    # inference until the L4T flavor lands)
    ./build-jetson-stage4.sh --role edge-ai

    # Full single-node stack on one Orin, prod domain
    ./build-jetson-stage4.sh --role omnibus --env prod

    # Plan-only validation across the matrix (no root, no writes)
    ./build-jetson-stage4.sh --role desktop --env prod --print-plan

NOTES
    FLASHING: write the .img to microSD/NVMe and boot — a current Orin devkit
    UEFI distro-boots /boot/extlinux/extlinux.conf directly. The QSPI firmware
    itself (and the future L4T/CUDA stack) is flashed OUT-OF-BAND in recovery
    mode — see specs-jetson/installer/TEGRAFLASH.md.

    CUDA: NOT available on the default mainline kernel flavor. The GA10B iGPU
    needs NVIDIA's nvgpu driver + L4T userspace (--kernel-flavor l4t, stubbed).
MANEOF
exit 0
}

# ── Drop-in brand profile (sourced before CLI; CLI flags override it) ──
for ((_i = 1; _i <= $#; _i++)); do
    case "${!_i}" in -C|--config) _j=$((_i + 1)); CONFIG_FILE="${!_j}" ;; esac
done
if [ -z "${CONFIG_FILE}" ] && [ -f "$(pwd)/brand.conf" ]; then CONFIG_FILE="$(pwd)/brand.conf"; fi
if [ -n "${CONFIG_FILE}" ]; then
    [ -f "${CONFIG_FILE}" ] || { err "config file not found: ${CONFIG_FILE}"; exit 1; }
    # shellcheck disable=SC1090
    . "${CONFIG_FILE}"
    echo "Loaded brand profile: ${CONFIG_FILE} (brand=${BRAND}, domain=${CLUSTER_DOMAIN})"
fi

while [[ $# -gt 0 ]]; do
    case "$1" in
        -w|--work-dir)        WORK_DIR="$2";              shift 2 ;;
        --distdir)            DISTDIR_SRC="$2";           shift 2 ;;
        --shared-assets)      SHARED_ASSETS_DIR="$2";  shift 2 ;;
        --no-shared-assets)   SHARED_ASSETS_ENABLED=false;      shift   ;;
        --packages-only)      PACKAGES_ONLY=true;         shift ;;
        # Accept an image whose requested package set did not fully merge (the
        # completeness gate warns instead of failing; kernel tier stays fatal).
        --allow-missing-packages) ALLOW_MISSING_PACKAGES=true; shift ;;
        # Skip the read-only --pretend plan preview (see EMERGE_PLAN_ENABLED).
        --no-emerge-plan) EMERGE_PLAN_ENABLED=false; shift ;;
        --linux-firmware|--no-linux-firmware)
            [ "$1" = "--linux-firmware" ] && LINUX_FIRMWARE=true || LINUX_FIRMWARE=false; shift ;;
        --extra-drivers)     EXTRA_DRIVERS="$2"; shift 2 ;;
        --build-subdir)       BUILD_SUBDIR="$2";          shift 2 ;;
        -s|--specs-dir)       SPECS_DIR="$2";             shift 2 ;;
        -t|--target)          CROSS_TARGET="$2";          shift 2 ;;
        -j|--jobs)            JOBS="$2";                  shift 2 ;;
        -r|--role)            ROLE="$2";                  shift 2 ;;
        --board)              JETSON_BOARD="$2";          shift 2 ;;
        --kernel-flavor)      KERNEL_FLAVOR="$2";         shift 2 ;;
        -c|--cpu)             RPI_CPU="$2";               shift 2 ;;
        -d|--defconfig)       JETSON_DEFCONFIG="$2";      shift 2 ;;
        --dtb)                JETSON_DTB="$2";            shift 2 ;;
        -v|--version)         REL_VERSION="$2";           shift 2 ;;
        --seed-url)           SEED_STAGE3_URL="$2";       shift 2 ;;
        -H|--hostname)        HOSTNAME="$2";              shift 2 ;;
        -C|--config)          CONFIG_FILE="$2";           shift 2 ;;  # sourced above
        --env)                ENV="$2";                   shift 2 ;;
        --optional-services)  OPTIONAL_SERVICES="$2";     shift 2 ;;
        --all-services)       OPTIONAL_SERVICES="all";    shift   ;;
        --exclude-services)   EXCLUDE_SERVICES="$2";      shift 2 ;;
        --cluster-domain|--domain) CLUSTER_DOMAIN="$2";   shift 2 ;;
        --superdomain) SUPERDOMAIN="$2"; shift 2 ;;
        --domain-idp) domain_idp_add "${2:-}"; shift 2 ;;   # repeatable <domain>=own|superdomain (#509)
        --tor-domain) tor_domain_add "${2:-}"; shift 2 ;;   # repeatable <onion key directory name> (#582)
        --tor-device) tor_device_set "${2:-}"; shift 2 ;;   # this device's own onion, registered to <domain slug> (#1642 part c)
        --brand)              BRAND="$2";                 shift 2 ;;
        --brand-title)        BRAND_TITLE="$2";           shift 2 ;;
        --org)                ORG="$2";                   shift 2 ;;
        -T|--timezone)        TIMEZONE="$2";              shift 2 ;;
        -u|--user)            DEFAULT_USER="$2";          shift 2 ;;
        --standalone)         STANDALONE=true;            shift   ;;
        --local-user)         LOCAL_USER="$2";             shift 2 ;;
        --local-pass|--local-user-password) LOCAL_USER_PASS="$2"; shift 2 ;;
        --local-pass-file)    LOCAL_PASS_FILE="$2"; case "$2" in /*) ;; *) LOCAL_PASS_FILE="${PWD}/$2" ;; esac; shift 2 ;;
        --local-admin)        LOCAL_ADMIN=true; shift ;;
        --encrypt-root)       ENCRYPT_ROOT=true;          shift   ;;
        --luks-pass|--root-unlock-pass) LUKS_PASS="$2";   shift 2 ;;
        --luks-pass-file|--root-unlock-pass-file) LUKS_PASS_FILE="$2"; case "$2" in /*) ;; *) LUKS_PASS_FILE="${PWD}/$2" ;; esac; shift 2 ;;
        # DEPRECATED no-ops (fleet posture): no password is baked into images.
        --user-password)      warn "--user-password is ignored: no password is baked into the image (random first-boot fallback + KEYS provisioning)"; shift 2 ;;
        --root-password)      warn "--root-password is ignored: root is locked on keyless boot; set root via the KEYS USB users.json hash"; shift 2 ;;
        -p|--extra-packages)  EXTRA_PACKAGES="$2";        shift 2 ;;
        # User package deltas (validated + mandatory-floor-checked below); -p stays
        # the frozen legacy extra-packages spelling, --packages-add is the new one.
        --packages-add)       PACKAGES_ADD="$2";          shift 2 ;;
        # ── Studio Desktop step (scripts/_desktop-config-lib.sh) ──
        --default-session)       DC_DEFAULT_SESSION="$2"; shift 2 ;;
        --extra-local-users)     DC_EXTRA_USERS="$2";     shift 2 ;;
        --extra-local-pass-file) DC_EXTRA_PASS_FILE="$2"; case "$2" in /*) ;; *) DC_EXTRA_PASS_FILE="${PWD}/$2" ;; esac; shift 2 ;;
        --flatpak-apps)          DC_FLATPAK_APPS="$2";    shift 2 ;;
        --flatpak-remotes)       DC_FLATPAK_REMOTES="$2"; shift 2 ;;
        --python-extra-targets)  PT_EXTRA_TARGETS="$2";   shift 2 ;;
        --python-single-target)  PT_SINGLE_TARGET="$2";   shift 2 ;;
        --package-use)           DC_PACKAGE_USE="$2";     shift 2 ;;
        --accept-keywords)       DC_ACCEPT_KEYWORDS="$2"; shift 2 ;;
        --packages-drop)      PACKAGES_DROP="$2";         shift 2 ;;
        --headscale-version)  HEADSCALE_VERSION="$2";     shift 2 ;;
        --headscale-public-derp) HEADSCALE_PUBLIC_DERP=true; shift ;;
        --mesh-control-transport) MESH_CONTROL_TRANSPORT="$2"; shift 2 ;;
        --tailscale-version)  TAILSCALE_VERSION="$2";     shift 2 ;;
        --enable-wifi)        ENABLE_WIFI=true;           shift   ;;
        --disable-wifi) ENABLE_WIFI=false;           shift   ;;
        --enable-bluetooth)   ENABLE_BLUETOOTH=true;      shift   ;;
        --permit-root-login)  PERMIT_ROOT_LOGIN="$2";     shift 2 ;;
        --skip-mesh)          SKIP_MESH=true; MESH_FORCED=off; shift   ;;
        --skip-tailscale)     SKIP_TAILSCALE=true;        shift   ;;
        --with-tailscale)     SKIP_MESH=false; SKIP_TAILSCALE=false; MESH_FORCED=on; shift ;;
        --skip-sso|--no-sso)  SKIP_SSO=true;  SSO_FORCED=off; shift ;;
        --with-sso)           SKIP_SSO=false; SSO_FORCED=on;  shift ;;
        --sso-issuer)         SSO_ISSUER="${2:-}";        shift 2 ;;
        --skip-kernel)        SKIP_KERNEL=true;           shift   ;;
        --image-only)         IMAGE_ONLY=true; SKIP_KERNEL=true; shift ;;
        --img)                BUILD_IMG=true;             shift   ;;
        --no-img)             BUILD_IMG=false;            shift   ;;
        --img-size)           ROOT_MiB="$2"; IMG_SIZE_SET=true; shift 2 ;;
        --grow)               GROW_POLICY="$2";           shift 2 ;;
        --no-grow)            GROW_POLICY="none";         shift   ;;
        --compress)           COMPRESS_IMG=true;          shift   ;;
        --compress-level)
            case "${2:-}" in [0-9]) ;; *) err "--compress-level must be a single digit 0-9 (got '${2:-}')"; exit 1 ;; esac
            COMPRESS_LEVEL="$2"; shift 2 ;;
        --skip-clean)         SKIP_CLEAN=true;            shift   ;;
        --resume)             RESUME=true;                shift   ;;
        --print-plan)         PRINT_PLAN=true;            shift   ;;
        -h|--help)            usage                               ;;
        --)                   shift; break                        ;;
        -*) err "Unknown option: $1"; echo "    Run with --help for usage." >&2; exit 1 ;;
        *)  err "Unexpected argument: $1"; echo "    Run with --help for usage." >&2; exit 1 ;;
    esac
done
# --headscale-public-derp / HEADSCALE_PUBLIC_DERP: one spelling, checked before any work.
case "${HEADSCALE_PUBLIC_DERP}" in
    true|1|yes|on)   HEADSCALE_PUBLIC_DERP=true ;;
    false|0|no|off|"") HEADSCALE_PUBLIC_DERP=false ;;
    *) err "HEADSCALE_PUBLIC_DERP must be true or false (got '${HEADSCALE_PUBLIC_DERP}')"; exit 1 ;;
esac
# --mesh-control-transport / MESH_CONTROL_TRANSPORT (OPT-IN; docs/MESH-CONTROL-OVER-TOR.md):
# lan (the default) changes nothing; a Tor transport needs tor + the relay on the image.
MESH_CONTROL_TRANSPORT="${MESH_CONTROL_TRANSPORT:-lan}"
case "${MESH_CONTROL_TRANSPORT}" in
    lan) ;;
    lan+onion|onion) err "--mesh-control-transport ${MESH_CONTROL_TRANSPORT}: this builder cannot bake Tor (only the x86 and rpi5 builders can) — use lan here (docs/MESH-CONTROL-OVER-TOR.md)"; exit 1 ;;
    *) err "MESH_CONTROL_TRANSPORT must be lan, lan+onion or onion (got '${MESH_CONTROL_TRANSPORT}')"; exit 1 ;;
esac

# Default work directory: ./out under CWD (local + gitignored)
[ -z "${WORK_DIR}" ] && WORK_DIR="$(pwd)/out"

# ── select_board: map --board to its CPU / mainline DTB ────────────
# Only fills values the operator did NOT set on the CLI, so an explicit
# --cpu/--dtb always wins. All Orin modules are Cortex-A78AE; the DTB names the
# carrier (p3768) + module (p3767-000N) — see specs-jetson/boot/README.md.
select_board() {
    local cpu dtb desc
    case "${JETSON_BOARD}" in
        orin-nano)
            cpu="cortex-a78ae"; dtb="nvidia/tegra234-p3768-0000+p3767-0005.dtb"
            desc="NVIDIA Jetson Orin Nano [Super] Developer Kit (Tegra234, 8GB, p3767-0005)"
            ;;
        orin-nano-4gb)
            cpu="cortex-a78ae"; dtb="nvidia/tegra234-p3768-0000+p3767-0004.dtb"
            desc="NVIDIA Jetson Orin Nano 4GB on devkit carrier (Tegra234, p3767-0004) — UNTESTED"
            ;;
        orin-nx-8gb)
            cpu="cortex-a78ae"; dtb="nvidia/tegra234-p3768-0000+p3767-0001.dtb"
            desc="NVIDIA Jetson Orin NX 8GB on devkit carrier (Tegra234, p3767-0001) — UNTESTED"
            ;;
        orin-nx-16gb)
            cpu="cortex-a78ae"; dtb="nvidia/tegra234-p3768-0000+p3767-0000.dtb"
            desc="NVIDIA Jetson Orin NX 16GB on devkit carrier (Tegra234, p3767-0000) — UNTESTED"
            ;;
        *) err "--board must be one of: orin-nano | orin-nano-4gb | orin-nx-8gb | orin-nx-16gb (got '${JETSON_BOARD}')"; exit 1 ;;
    esac
    [ -z "${RPI_CPU}" ]    && RPI_CPU="${cpu}"
    [ -z "${JETSON_DTB}" ] && JETSON_DTB="${dtb}"
    JETSON_BOARD_DESC="${desc}"
}
select_board

# ── Validate role; derive k8s intent, desktop weight, hostname, sizing ──
ROLE_K8S="none"; ROLE_HEADSCALE=false; ROLE_CLIENT=false; EDGE_AI=false
# ONE normalization point: every accepted spelling folds to its canonical token here.
ROLE="$(hugmesh_role_validate "${ROLE}" jetson)" || exit 1
case "${ROLE}" in
    edge-ai)
        # The headline: GPU inference k8s worker + the edge-ai service.
        ROLE_K8S="worker"; EDGE_AI=true
        [ -z "${HOSTNAME}" ] && HOSTNAME="$(hugmesh_role_hostname jetson "${ROLE}" "${BRAND}")"
        ${IMG_SIZE_SET} || ROOT_MiB=16384 ;;
    backend-gpu)
        # GPU k8s worker without the inference service — the SAME role x86 builds
        # under the same name now (it was `gpu-host` here and `be+gpu` there).
        ROLE_K8S="worker"
        [ -z "${HOSTNAME}" ] && HOSTNAME="$(hugmesh_role_hostname jetson "${ROLE}" "${BRAND}")"
        ${IMG_SIZE_SET} || ROOT_MiB=14336 ;;
    omnibus)
        # Full-stack single node: headscale control plane + kubeadm init + every
        # namespace on one Orin. Was `full` here, `omnibus` on x86 — one role, one
        # name. The hostname keeps its existing "-jetson-full" literal on purpose:
        # a rename must not re-point a default (scripts/_roles-lib.sh).
        ROLE_K8S="single-node"; ROLE_HEADSCALE=true; EDGE_AI=true
        [ -z "${HOSTNAME}" ] && HOSTNAME="$(hugmesh_role_hostname jetson "${ROLE}" "${BRAND}")"
        ${IMG_SIZE_SET} || ROOT_MiB=20480 ;;
    desktop)
        # arm64 client desktop: mesh client + lean LXDE, no k8s/cluster tree.
        ROLE_CLIENT=true; DESKTOP="light"
        [ -z "${HOSTNAME}" ] && HOSTNAME="$(hugmesh_role_hostname jetson "${ROLE}" "${BRAND}")"
        ${IMG_SIZE_SET} || ROOT_MiB=16384 ;;
    *)
        # UNREACHABLE via the CLI (validate ran first); fail-closed net for drift
        # between this block and HUGMESH_ROLES_JETSON in scripts/_roles-lib.sh.
        err "internal: role '${ROLE}' passed validation but has no arm here — the case block has drifted from HUGMESH_ROLES_JETSON"
        exit 1 ;;
esac

# ── OPTIONAL-SERVICE selection: resolve it here, after the role (edge-ai folds
# in) and before --print-plan, so the plan states what the gate will keep. The
# same order as build-rpi5-stage4.sh: commas -> negative-only veto -> `all` ->
# role fold -> EXCLUDE_SERVICES last. The rules shared with the other builders
# (_opt_negative_only_keeps_defaults, _opt_negative_tokens) come from
# scripts/_optional-services-lib.sh.
OPTIONAL_SERVICES="${OPTIONAL_SERVICES//,/ }"
_opt_negative_only_keeps_defaults
case " ${OPTIONAL_SERVICES} " in
    *" all "*)
        _opt_neg="$(_opt_negative_tokens)"
        OPTIONAL_SERVICES="${USER_LEVEL_SERVICES}${_opt_neg}"
        unset _opt_neg
        info "OPTIONAL_SERVICES: 'all' sentinel expanded to every user-level slug: ${OPTIONAL_SERVICES}"
        ;;
esac
# The edge-ai and omnibus roles exist to run the edge-ai service, so the role
# selects it. An operator who does not want it builds --role backend-gpu, or
# lists it in EXCLUDE_SERVICES.
if ${EDGE_AI}; then
    case " ${OPTIONAL_SERVICES} " in
        *" edge-ai "*) ;;
        *) OPTIONAL_SERVICES="${OPTIONAL_SERVICES:+${OPTIONAL_SERVICES} }edge-ai" ;;
    esac
fi
if [ -n "${EXCLUDE_SERVICES//[[:space:],]/}" ]; then
    _excl_x=""
    for _x in ${EXCLUDE_SERVICES//,/ }; do
        _kept=""
        for _s in ${OPTIONAL_SERVICES}; do
            [ "${_s}" = "${_x}" ] || _kept="${_kept} ${_s}"
        done
        OPTIONAL_SERVICES="${_kept# }"
        _excl_x="${_excl_x} ${_x}"
    done
    info "OPTIONAL_SERVICES: EXCLUDE_SERVICES removed:${_excl_x} (final selection: ${OPTIONAL_SERVICES:-none})"
    unset _excl_x _x _s _kept
fi

# ── Tor NODE service (hugmesh-generator#579) ─────────────────────────────────
# The SAME contract as build-rpi5-stage4.sh: net-vpn/tor + the DISTRO tor service and
# hugmesh-tor-reconcile, baked on a k8s role when the `tor` slug is selected. Before
# #579 this builder kept a tor selection in the baked cluster tree (the tor
# NetworkPolicy Application) and baked no daemon behind it. _tor_node_selected is the
# single predicate every tor gate below (package set, runlevel, PLAN_TOR_ONION) calls.
# TOR_NODE_PACKAGES / TOR_NODE_SERVICES must equal the tor entry's nodePackages /
# nodeServices in specs/cluster/optional-services.yaml (pinned by
# tests/scripts/test-tor-node-contract.sh). The desktop role never carries it.
TOR_NODE_PACKAGES=(net-vpn/tor)
TOR_NODE_SERVICES=(tor hugmesh-tor-reconcile)
_tor_node_selected() { ! ${ROLE_CLIENT} && _opt_selected tor; }
if ${ROLE_CLIENT} && _opt_selected tor; then
    warn "tor selected on CLIENT role '${ROLE}' — dropped: the Tor onion service is a k8s NODE service (no cluster to front on a desktop); nothing Tor-related is baked."
    _tor_kept=""
    for _tor_s in ${OPTIONAL_SERVICES}; do [ "${_tor_s}" = tor ] || _tor_kept="${_tor_kept} ${_tor_s}"; done
    OPTIONAL_SERVICES="${_tor_kept# }"
    unset _tor_kept _tor_s
fi

# ── STANDALONE posture (composable onto --role desktop only — a k8s cluster
# role can't be a standalone appliance) ─────────────────────────────────────
# --sso-issuer names the IdP, so it means SSO ON (also on a standalone desktop,
# whose default is off); with --no-sso/--skip-sso it is a contradiction.
if [ -n "${SSO_ISSUER}" ]; then
    [ "${SSO_FORCED}" = off ] && { err "--sso-issuer conflicts with --no-sso/--skip-sso"; exit 1; }
    [[ "${SSO_ISSUER}" =~ ^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[A-Za-z0-9._~/-]*)?$ ]] \
        || { err "--sso-issuer must be https://HOST[:PORT][/PATH] (got '${SSO_ISSUER}')"; exit 1; }
    SSO_FORCED=on; SKIP_SSO=false
fi
if ${STANDALONE}; then
    ${ROLE_CLIENT} || { err "--standalone only composes onto --role desktop (got --role ${ROLE})"; exit 1; }
    # Default posture is mesh-OFF. --with-tailscale keeps the tailnet client
    # (the mesh binaries + tailscaled) so the greeter SSO can reach an IdP over a
    # tailnet. It does NOT associate the device with a mesh: the SSO posture stays
    # standalone (ungoverned), and the device joins a tailnet only when an admin
    # runs `tailscale up --login-server=...` (or a KEYS stick provisions it).
    if [ "${MESH_FORCED}" = on ]; then
        ${SKIP_TAILSCALE} && { err "--with-tailscale conflicts with --skip-tailscale"; exit 1; }
    else
        SKIP_MESH=true
        SKIP_TAILSCALE=true
    fi
    # SSO off by default on a standalone box; --with-sso / --sso-issuer keeps the
    # greeter sign-in (it then needs the IdP reachable, e.g. over a tailnet).
    [ "${SSO_FORCED}" = on ] || SKIP_SSO=true
    ENCRYPT_ROOT=true
    [ -z "${LOCAL_USER}" ] && LOCAL_USER="${DEFAULT_USER}"
    info "STANDALONE desktop: $([ "${MESH_FORCED}" = on ] && echo 'tailnet client kept (--with-tailscale), no mesh association' || echo 'no mesh'); local user '${LOCAL_USER}'; LUKS2-encrypted root"
fi

# tailscaled version floor (scripts/_download-lib.sh): the shared init script passes
# --no-logs-no-support, which tailscaled only accepts from 1.32.0 on. Refuse an older
# --tailscale-version HERE, after the --standalone posture above has settled whether
# tailscale ships at all and before any download, instead of shipping a mesh client
# that exits on an unknown flag.
${SKIP_MESH} || ${SKIP_TAILSCALE} || dlv_tailscale_version_ok "${TAILSCALE_VERSION}" || exit 1

# ── --encrypt-root on a headless k8s role: this platform's disk-boot
# initramfs only supports an interactive passphrase prompt (no keyfile/
# Clevis/TPM factor yet — see the crypttab comment in Phase 4), so an
# encrypted edge-ai/backend-gpu/omnibus node cannot rejoin the cluster after an
# unattended reboot/power-cycle/panic without someone at a physical console.
# STANDALONE (desktop-only, forced above) doesn't need this warning. ────────
if ${ENCRYPT_ROOT} && ! ${ROLE_CLIENT}; then
    warn "--encrypt-root on a headless --role ${ROLE} node: no unattended-unlock factor exists on this platform yet (passphrase-only prompt) — this node will hang at the LUKS prompt on any reboot/power-cycle with nobody at a physical console to unlock it. Make sure you have out-of-band console access to this fleet node, or hold off on --encrypt-root for cluster roles until a keyfile/Clevis/TPM factor ships."
fi

# ── --encrypt-root is currently a CONFIRMED-BROKEN combination on this
# platform, not just an unverified-on-hardware risk — block it outright.
# specs-jetson/boot/README.md documents the Orin's actual boot chain: the
# NVIDIA UEFI L4TLauncher distro-boots /boot/extlinux/extlinux.conf directly
# off the SAME single ext4 partition (JETSON_ROOT) that holds the whole
# rootfs — there is no separate ESP/boot partition at all, unlike every other
# platform in this repo (RPi5/Frite/Orange-Pi-5/Orange-Pi-Zero-2 all keep an
# UNENCRYPTED boot partition split from the LUKS2 root specifically so the
# firmware/bootloader can still read the kernel/initrd/extlinux.conf).
# build_img() below has only ONE partition, so --encrypt-root LUKS2-encrypts
# extlinux.conf/the kernel/the DTB/disk-initrd.img right along with the rest
# of the root filesystem — the UEFI firmware (no LUKS2 support) can no longer
# parse a filesystem there at all, so it can never even find something to
# boot, regardless of dracut's own disk-initrd.img being otherwise correct.
# This is a real, architectural boot-chain break (confirmed against this
# platform's own boot documentation), not a hypothetical hardware risk — so
# it is blocked here the same way rpi3+non-desktop is blocked on build-rpi5-
# stage4.sh, rather than silently shipping an image that cannot boot. Fixing
# this for real needs a separate unencrypted boot partition (mirroring RPi5's
# split) — a distinct, larger undertaking of its own, deliberately NOT
# attempted in this pass; see docs/STANDALONE-DESKTOP.md's Jetson section.
if ${ENCRYPT_ROOT}; then
    err "--encrypt-root is not supported on this platform yet: build_img() writes a SINGLE ext4 partition (JETSON_ROOT) that holds both /boot/extlinux/extlinux.conf AND the root filesystem, and the Orin's UEFI L4TLauncher reads that boot config directly off the raw partition before Linux/dracut ever runs — LUKS2-encrypting that single partition makes the firmware unable to find a kernel to boot at all. This needs a separate unencrypted boot partition (like RPi5/Frite/Orange-Pi-5) before it can work; see docs/STANDALONE-DESKTOP.md. (--standalone forces --encrypt-root and is blocked for the same reason.)"
    exit 1
fi

# ── Standalone local-user password → build-time hash (never baked in plaintext,
# mirrors build-x86-host-stage4.sh) ─────────────────────────────────────────
# --local-pass-file: the login password arrives in a 0600 file (Studio/TUI), never
# on argv. Read it here, before hashing; the file itself is the caller's to remove.
if [ -n "${LOCAL_PASS_FILE}" ]; then
    LOCAL_USER_PASS="$(ph_read_pass_file "${LOCAL_PASS_FILE}")" \
        || { err "--local-pass-file ${LOCAL_PASS_FILE}: missing, unreadable or larger than 4096 bytes"; exit 1; }
fi
# --luks-pass-file: the unattended LUKS passphrase arrives the same way (Studio/TUI),
# never on argv, where /proc/<pid>/cmdline and `docker inspect` show it for the
# whole build. The file itself is the caller's to remove.
if [ -n "${LUKS_PASS_FILE}" ]; then
    LUKS_PASS="$(ph_read_pass_file "${LUKS_PASS_FILE}")" \
        || { err "--luks-pass-file ${LUKS_PASS_FILE}: missing, unreadable or larger than 4096 bytes"; exit 1; }
fi
LOCAL_PASSHASH=""
if ${STANDALONE} || [ -n "${LOCAL_USER}" ] || [ -n "${LOCAL_USER_PASS}" ]; then
    [ -n "${LOCAL_USER}" ] && DEFAULT_USER="${LOCAL_USER}"
    if [ -n "${LOCAL_USER_PASS}" ]; then
        command -v openssl >/dev/null 2>&1 || { err "--local-pass needs openssl on the build host (app-crypt/... / dev-libs/openssl)"; exit 1; }
        # ph_crypt_hash (scripts/_passhash-lib.sh): yescrypt ($y$) when the build
        # host's libcrypt round-trips it, else SHA-512 crypt ($6$). This hash is
        # what a stolen-device attacker cracks offline — docs/CRYPTO-AUDIT.md row 12.
        LOCAL_PASSHASH="$(ph_crypt_hash "${LOCAL_USER_PASS}")"
        LOCAL_USER_PASS=""   # scrub the plaintext from the environment immediately
        case "${LOCAL_PASSHASH}" in
            '$y$'*) info "Standalone local user '${DEFAULT_USER}': password hashed at build time (yescrypt; plaintext not baked)." ;;
            *)      info "Standalone local user '${DEFAULT_USER}': password hashed at build time (SHA-512 crypt fallback — build-host libcrypt lacks yescrypt; plaintext not baked)." ;;
        esac
    else
        ${STANDALONE} && warn "Standalone build with no --local-pass: a real build refuses this on a desktop (no login would exist behind the greeter)."
    fi
fi

# ── Validate kernel flavor / env / grow ────────────────────────────
case "${KERNEL_FLAVOR}" in
    mainline|l4t) ;;
    *) err "--kernel-flavor must be: mainline | l4t (got '${KERNEL_FLAVOR}')"; exit 1 ;;
esac
case "${ENV}" in
    test|prod) ;;
    *) err "--env must be one of: test | prod (got '${ENV}')"; exit 1 ;;
esac
GROW_POLICY="$(printf '%s' "${GROW_POLICY}" | tr '[:upper:]' '[:lower:]')"
case "${GROW_POLICY}" in
    fill|none|off|no|false|0) ;;
    *[0-9]g|*[0-9]m|*[0-9]k|*[0-9]t|*[0-9]gib|*[0-9]mib|*[0-9]kib|*[0-9]%|*[0-9]) ;;
    *) err "--grow must be: fill | none | <size> (e.g. 16G, 12000M, 50%)  (got '${GROW_POLICY}')"; exit 1 ;;
esac

# ── Charset allowlists for brand/identity/kernel/toolchain fields (fail-closed) ──
# (mirrors build-frite-stage4.sh / build-rpi5-stage4.sh — same sinks, same threat:
# these values reach render_template's sed program and root-run first-boot code.)
_require_match() {  # <human-name> <value> <regex>
    [[ "$2" =~ $3 ]] || { err "invalid $1: '$2' (must match ${3})"; exit 1; }
}
_RE_SLUG='^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$'
_RE_ORG='^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$'
_RE_DNS='^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$'
_RE_USER='^[a-z_][a-z0-9_-]{0,31}$'
_RE_TITLE='^[A-Za-z0-9 ._-]{1,64}$'
_RE_CPU='^[A-Za-z0-9._+-]+$'
_RE_TRIPLET='^[A-Za-z0-9_.-]+$'

_require_match "--brand"          "${BRAND}"          "${_RE_SLUG}"
_require_match "--org"            "${ORG}"            "${_RE_ORG}"
_require_match "--cluster-domain" "${CLUSTER_DOMAIN}" "${_RE_DNS}"
[ -n "${SUPERDOMAIN}" ] && _require_match "--superdomain" "${SUPERDOMAIN}" "${_RE_DNS}"
# --domain-idp (#509): vocabulary + DNS shape were checked as each flag was read; this is
# the cross-check against --cluster-domain.
domain_idp_check "${CLUSTER_DOMAIN}" ""
_require_match "--hostname"       "${HOSTNAME}"       "${_RE_DNS}"
_require_match "--user"           "${DEFAULT_USER}"   "${_RE_USER}"
_require_match "--brand-title"    "${BRAND_TITLE}"    "${_RE_TITLE}"
_require_match "--cpu"            "${RPI_CPU}"        "${_RE_CPU}"
_require_match "--target"         "${CROSS_TARGET}"   "${_RE_TRIPLET}"

BUILD_ROOT="${WORK_DIR}/${BUILD_SUBDIR}"

# ── Shared build assets (one root for seed + distfiles + binpkg pool) ─────
# The three genuinely shareable assets move OUT of the per-entry build tree; the
# tree itself (sysroot/staging/log under BUILD_ROOT) stays isolated exactly as before,
# which is the invariant the Studio's wl-<entry-id> subdir encodes.
#   seed      <root>/seed/<arch>/        re-verified on EVERY reuse (never trusted)
#   distfiles <root>/distfiles/          arch-independent sources, safe fleet-wide
#   pkgdir    <root>/pkgdir/<board-key>  per-BOARD — the SIGILL-safe pool key
# The pool key is the BOARD's default subdir, NOT ${BUILD_SUBDIR}: the Studio passes
# --build-subdir wl-<entry-id> per worklist entry, so keying the pool on the subdir is
# precisely what made every GUI build start from an EMPTY pool and recompile the world.
# Widening reuse is safe only because every pool access still goes through the #439
# fingerprint guard (sa_pool_guard): a board whose ABI fingerprint differs is REFUSED.
BOARD_POOL_KEY="snap-build-jetson"
SHARED_ROOT="$(sa_root "${WORK_DIR}" "${SHARED_ASSETS_DIR}")"
if [ -n "${SHARED_ROOT}" ]; then
    POOL_DIR="$(sa_pool_dir "${SHARED_ROOT}" "${BOARD_POOL_KEY}")" \
        || { echo "ERROR: cannot resolve a shared binpkg pool for '${BOARD_POOL_KEY}'" >&2; exit 1; }
    SHARED_DISTDIR="$(sa_distfiles_dir "${SHARED_ROOT}")"
    SHARED_SEED_DIR="$(sa_seed_dir "${SHARED_ROOT}" "arm64")" \
        || { echo "ERROR: cannot resolve the shared stage3 seed dir" >&2; exit 1; }
    # Host-side BDEPEND pool leg (#72 §4): ONE leg shared by EVERY arm board —
    # host bdeps are amd64 tools run by the builder itself, so the target's
    # -mcpu is irrelevant to them (the fingerprint is the HOST's, never the
    # board's). Resolved here so --print-plan can state it; ACTIVATED only
    # inside the disposable builder container (host-mutation site below).
    HOST_BDEP_POOL_DIR="$(sa_host_bdep_pool_dir "${SHARED_ROOT}")" || HOST_BDEP_POOL_DIR=""
else
    POOL_DIR="${BUILD_ROOT}/pkgdir"   # legacy private pool (--no-shared-assets)
    SHARED_DISTDIR=""
    SHARED_SEED_DIR="${BUILD_ROOT}"
    HOST_BDEP_POOL_DIR=""             # host bdeps stay in the host's own default PKGDIR
fi
SYSROOT="${BUILD_ROOT}/sysroot"
STAGE_DIR="${BUILD_ROOT}/staging"
LOG_FILE="${WORK_DIR}/build.log"
# Per-image log (fix D, session 20260716-160638-f8c153): the session-shared
# build.log above is tee -a APPENDED by every builder of a multi-image
# worklist, and a builder that dies before its redirect leaves nothing at all
# — 8 of that session's 9 images left no usable on-disk log. Each run ALSO
# tees to its own per-image file, derived from the EXISTING --build-subdir
# argv (Studio worklist runs pass wl-<entry-id> -> /out/build-<entry-id>.log;
# standalone CLI runs get build-snap-build-<board>.log). No new flags, no
# argv change; uniqueness is the worklist's own entry-id collision invariant.
IMAGE_LOG_FILE="${WORK_DIR}/build-${BUILD_SUBDIR#wl-}.log"
BUILD_TS="$(date -u +%Y%m%dT%H%M%SZ)"

# Image / artifact name prefix (board in the name so flash-disk autodetect works).
ART_PREFIX="${BRAND}-jetson-${JETSON_BOARD}-arm64-${ROLE}-${ENV}-${BUILD_TS}"

# ── --print-plan: emit the resolved plan and exit BEFORE ANY mutation ──────────
# Runs AFTER full arg parsing / board+role+env+kernel-flavor validation /
# allowlist checks / artifact resolution, but BEFORE the EXPERIMENTAL banner,
# the l4t stub gate, the prereq probes, mkdir, network fetches or any sysroot
# write. No root required. One stable KEY=VALUE per line (grep '^PLAN_'); exit
# 0. Invalid role/flag combos never reach this point — the validation above
# already exited non-zero, which is exactly what the tests/build-matrix harness
# relies on. NO secrets are echoed here. NOTE: --kernel-flavor l4t IS a valid
# plan (it validates + resolves); only the BUILD is stubbed (hard error below).

# ── user package deltas: validate + enforce the tier-1 mandatory floor ─────────
# Before --print-plan and any mutation, so a malformed atom or an illegal drop
# fails LOUDLY at the boundary. Atom charset mirrors core/validate.py exactly.
_PKG_ATOM_RE='^[a-z0-9][a-z0-9+._-]*/[A-Za-z0-9+._-]+$'
_validate_pkg_atoms() { # LABEL VALUE
    local _lbl="$1" _a; local -a _arr
    read -ra _arr <<< "$2"
    for _a in "${_arr[@]}"; do
        [[ "${_a}" =~ ${_PKG_ATOM_RE} ]] || { err "invalid ${_lbl} atom: '${_a}' — want a category/name atom (e.g. app-editors/vim)"; exit 1; }
    done
}
# ── Studio Desktop step: validate every DC_* flag at ARGV time; fold its
# Flatpak dependency into --packages-add (last-wins: folded ONCE, here).
dc_validate "build-jetson" arm64 "${ROLE_CLIENT}" false "LXDE" "" "${LOCAL_USER:-${DEFAULT_USER}}" \
    || { err "Desktop-step flags rejected (see above)"; exit 1; }
PACKAGES_ADD="$(dc_fold_packages_add "${PACKAGES_ADD}")"
_validate_pkg_atoms --packages-add  "${PACKAGES_ADD}"
_validate_pkg_atoms --packages-drop "${PACKAGES_DROP}"
# Tier-1 mandatory atoms (base + role class). Dropping one is rejected (Decision #5).
SNAP_MANDATORY_ATOMS="sys-block/parted app-misc/jq net-misc/networkmanager"
if ${ROLE_CLIENT}; then
    SNAP_MANDATORY_ATOMS="${SNAP_MANDATORY_ATOMS} x11-base/xorg-server x11-wm/openbox x11-misc/lightdm"
else
    SNAP_MANDATORY_ATOMS="${SNAP_MANDATORY_ATOMS} sys-cluster/kubelet sys-cluster/kubeadm app-containers/containerd"
fi
if [ -n "${PACKAGES_DROP}" ]; then
    read -ra _drop_check <<< "${PACKAGES_DROP}"
    for _d in "${_drop_check[@]}"; do
        for _m in ${SNAP_MANDATORY_ATOMS}; do
            [ "${_d}" = "${_m}" ] && { err "refusing to --packages-drop mandatory-payload atom '${_d}' — tier-1 essential"; exit 1; }
        done
    done
fi

if ${PRINT_PLAN}; then
    _plan() { printf 'PLAN_%s=%s\n' "$1" "$2"; }
    _plan BUILDER            "build-jetson-stage4.sh"
    _plan PLATFORM           "jetson"
    _plan ARCH               "arm64"
    _plan ROLE               "${ROLE}"
    _plan ENV                "${ENV}"
    _plan BOARD              "${JETSON_BOARD}"
    _plan BOARD_DESC         "${JETSON_BOARD_DESC}"
    _plan DTB                "${JETSON_DTB}"
    _plan KERNEL_FLAVOR      "${KERNEL_FLAVOR}"
    _plan KERNEL             "$([ "${KERNEL_FLAVOR}" = "l4t" ] && echo 'l4t-bsp (STUB: requires NVIDIA L4T downloads — build exits non-zero)' || echo "mainline-arm64 (defconfig=${JETSON_DEFCONFIG} + hardened-node.config + tegra234.config)")"
    _plan DESKTOP            "${DESKTOP}"
    _plan GPU_DRIVER         "$([ "${KERNEL_FLAVOR}" = "l4t" ] && echo nvgpu-l4t || echo tegra-mainline-nocuda)"
    _plan CUDA               "$([ "${KERNEL_FLAVOR}" = "l4t" ] && echo l4t-userspace || echo none-mainline)"
    _plan K8S                "${ROLE_K8S}"
    _plan EDGE_AI_SERVICE    "${EDGE_AI}"
    _ARTS="stage4.tar.xz"
    ${BUILD_IMG} && _ARTS="${_ARTS},img"
    _plan ARTIFACTS          "${_ARTS}"
    _plan ARTIFACT_PREFIX    "${BRAND}-jetson-${JETSON_BOARD}-arm64-${ROLE}-${ENV}-<timestamp>"
    _plan WORK_DIR           "${WORK_DIR}"
    # Per-board binpkg pool + prebuild mode (shared-binpkg). Additive PLAN_ keys.
    _plan PKGDIR             "${POOL_DIR}"
    # Shared build assets: the root, the per-arch seed cache, the fleet distfiles and
    # the per-BOARD pool key — so EVERY channel's plan states exactly what is reused
    # (the Studio's command preview included). Additive PLAN_ keys.
    _plan SHARED_ASSETS      "${SHARED_ROOT:-off}"
    _plan SHARED_SEED_DIR    "${SHARED_SEED_DIR}"
    _plan SHARED_DISTDIR     "${SHARED_DISTDIR:-none}"
    _plan POOL_KEY           "${BOARD_POOL_KEY}"
    # Host-side BDEPEND pool (#72 §4): the amd64 build tools the cross emerge
    # merges "to /", pooled across ALL arm boards (keyed by HOST identity, not
    # the board). Additive PLAN_ key; wired only inside the builder container.
    _plan HOST_BDEP_POOL     "${HOST_BDEP_POOL_DIR:-no (host bdeps not pooled)}"
    _plan PACKAGES_ONLY      "$(${PACKAGES_ONLY} && echo 1 || echo 0)"
    _plan JOBS               "${JOBS}"
    _plan BRAND              "${BRAND}"
    _plan CLUSTER_DOMAIN     "${CLUSTER_DOMAIN}"
    _plan SUPERDOMAIN        "${SUPERDOMAIN}"
    domain_idp_plan_line   # PLAN_DOMAIN_IDP=<own domains>; prints nothing when none (#509)
    _plan HOSTNAME           "${HOSTNAME}"
    _plan OPTIONAL_SERVICES  "$(${ROLE_CLIENT} && echo "n/a (role=desktop; no cluster GitOps tree baked)" || echo "${OPTIONAL_SERVICES:-none}")"
    _plan TOR_ONION          "$(_tor_node_selected && echo "on packages=${TOR_NODE_PACKAGES[*]} services=${TOR_NODE_SERVICES[*]}" || echo off)"
    tor_domains_plan_line "$(_tor_node_selected && echo on || echo off)"   # PLAN_TOR_DOMAINS=<slugs>, PLAN_TOR_DEVICE=<slug>; nothing without --tor-domain/--tor-device (#582, #1642)
    _plan MESH               "$(${SKIP_MESH} && echo skip || echo "headscale=${HEADSCALE_VERSION},tailscale=$(${SKIP_TAILSCALE} && echo skip || echo "${TAILSCALE_VERSION}")")"
    _plan STANDALONE         "${STANDALONE}"
    _plan SSO                "$(${SKIP_SSO} && echo off || echo casdoor-oidc)"
    _plan SSO_ISSUER         "$(${SKIP_SSO} && echo none || echo "${SSO_ISSUER:-https://id.${CLUSTER_DOMAIN}}")"
    _plan LOCAL_USER         "${LOCAL_USER:-$DEFAULT_USER}"
    _plan LOCAL_PASS         "$([ -n "${LOCAL_PASSHASH}" ] && echo REDACTED || echo none)"
    _plan ENCRYPT_ROOT       "${ENCRYPT_ROOT}"
    _plan LUKS_PASS          "$([ -n "${LUKS_PASS}" ] && echo REDACTED || echo none)"
    _plan STATUS             "EXPERIMENTAL (hardware validation pending — specs-jetson/README.md)"
    _plan FLAGS_EFFECTIVE    "env=${ENV} role=${ROLE} board=${JETSON_BOARD} kernel_flavor=${KERNEL_FLAVOR} desktop=${DESKTOP} img=${BUILD_IMG} img_size=${ROOT_MiB} grow=${GROW_POLICY} compress=${COMPRESS_IMG} compress_level=${COMPRESS_LEVEL} resume=${RESUME} skip_kernel=${SKIP_KERNEL} skip_mesh=${SKIP_MESH} skip_tailscale=${SKIP_TAILSCALE} permit_root_login=${PERMIT_ROOT_LOGIN} enable_wifi=${ENABLE_WIFI} enable_bluetooth=${ENABLE_BLUETOOTH} standalone=${STANDALONE} encrypt_root=${ENCRYPT_ROOT}"
    while read -r _dck _dcv; do _plan "${_dck}" "${_dcv}"; done < <(dc_plan_lines)
    exit 0
fi

# ── A standalone DESKTOP needs its login password (real builds only) ──────────
# Root is locked and there is no KEYS stick or SSO, so the --local-pass account is
# the only way in, and its first-boot random one-time password goes to a console
# that sits behind the graphical greeter. The Studio and the TUI refuse this
# before dispatch; this is the same refusal for the CLI/Makefile path. After
# --print-plan, so the plan channel (and matrix.tsv) still describe the config.
if ${STANDALONE} && ${ROLE_CLIENT} && [ -z "${LOCAL_PASSHASH}" ]; then
    err "--standalone desktop build with no --local-pass/--local-pass-file: the image would boot to a greeter nobody can log in to (root is locked; no KEYS stick, no SSO). Pass --local-pass-file FILE (preferred: keeps the password off the process list) or --local-pass PASS."
    exit 1
fi

# ── Admin is opt-in (operator rule: the local login account is not admin unless asked) ──
# Without --local-admin the local account (or the keyless fallback account) is NOT in
# wheel and has no sudoers grant; root stays locked. Say so at build time so a box
# nobody can administer is never a surprise (first boot says it on the console too).
if ! ${LOCAL_ADMIN}; then
    warn "No --local-admin: the local login account will NOT be an administrator. On a standalone or keyless (no KEYS stick) boot root is locked, so nobody on the device can use sudo; pass --local-admin to make the local account the administrator (docs/STANDALONE-DESKTOP.md)."
fi

# ── LOUD EXPERIMENTAL banner (every real build; --print-plan exits above) ──────
echo -e "${YELLOW}${BOLD}"
echo "############################################################################"
echo "##  EXPERIMENTAL: Jetson Orin platform — HARDWARE VALIDATION PENDING     ##"
echo "##  This build mirrors the proven RPi5/Frite cross flow but has NOT been ##"
echo "##  booted on a physical Orin from this repo. Mainline kernel flavor has ##"
echo "##  NO CUDA (edge-ai runs CPU-only). See specs-jetson/README.md.         ##"
echo "############################################################################"
echo -e "${RESET}"

# ── --kernel-flavor l4t: STUB (documented, not automated) ──────────────────────
# The L4T/BSP kernel + CUDA userspace are EULA-gated NVIDIA developer downloads
# and the flash flow is recovery-mode tegraflash — neither can be fetched or run
# from this builder. Hard error HERE (after --print-plan, before any mutation).
if [ "${KERNEL_FLAVOR}" = "l4t" ]; then
    err "--kernel-flavor l4t is a documented STUB: the L4T/BSP kernel + CUDA-on-Tegra"
    err "userspace require NVIDIA L4T downloads (EULA-gated) — documented, not automated."
    err "Follow specs-jetson/kernel/README.md + specs-jetson/installer/TEGRAFLASH.md to"
    err "flash the L4T stack out-of-band, then layer this builder's stage4 over it."
    err "The buildable route today is the default: --kernel-flavor mainline (no CUDA)."
    exit 1
fi

if [ "${ENV}" = "prod" ]; then
    echo -e "${RED}${BOLD}"
    echo "############################################################################"
    echo "##   BUILDING PROD Jetson image for ${CLUSTER_DOMAIN}"
    echo "##   - bakes the REAL public domain; mesh/Casdoor creds from the keys USB ##"
    echo "############################################################################"
    echo -e "${RESET}"
else
    info "Build ENV: test (LAN-first; mesh + Casdoor login provisioned from the KEYS USB)"
fi
info "Board:  ${JETSON_BOARD_DESC}"
info "DTB:    ${JETSON_DTB}   kernel flavor: ${KERNEL_FLAVOR}"
info "Role:   ${ROLE}  (k8s=${ROLE_K8S} edge-ai=${EDGE_AI} desktop=${DESKTOP})"
info "Build stamp: ${BUILD_TS} (brand=${BRAND})"

# ── _sed_rep_escape + render_template (same contract as the other builders) ──
_sed_rep_escape() {
    local v="$1"
    v="${v//\\/\\\\}"   # backslash -> \\
    v="${v//&/\\&}"     # & (whole-match ref) -> \&
    v="${v//|/\\|}"     # | (delimiter)       -> \|
    case "${v}" in
        *$'\n'*) err "sed replacement contains a newline (refusing to render): '${1}'"; exit 1 ;;
    esac
    printf '%s' "${v}"
}

render_template() {
    local src="$1" dst="$2"
    local cbuild
    cbuild="$(portageq envvar CHOST 2>/dev/null || gcc -dumpmachine)"
    sed \
        -e "s|@@CBUILD@@|$(_sed_rep_escape "${cbuild}")|g" \
        -e "s|@@CROSS_TARGET@@|$(_sed_rep_escape "${CROSS_TARGET}")|g" \
        -e "s|@@RPI_CPU@@|$(_sed_rep_escape "${RPI_CPU}")|g" \
        -e "s|@@JOBS@@|$(_sed_rep_escape "${JOBS}")|g" \
        -e "s|@@WORK_DIR@@|$(_sed_rep_escape "${BUILD_ROOT}")|g" \
        -e "s|@@JETSON_KERNEL_IMG@@|$(_sed_rep_escape "${JETSON_KERNEL_IMG}")|g" \
        -e "s|@@JETSON_DTB@@|$(_sed_rep_escape "${JETSON_DTB}")|g" \
        -e "s|@@JETSON_INITRD_LINE@@|$(_sed_rep_escape "${JETSON_INITRD_LINE:-    # (initrd-less: boot-critical Tegra drivers are built in)}")|g" \
        -e "s|@@JETSON_APPEND@@|$(_sed_rep_escape "${JETSON_APPEND:-}")|g" \
        -e "s|@@HOSTNAME@@|$(_sed_rep_escape "${HOSTNAME}")|g" \
        -e "s|@@TIMEZONE@@|$(_sed_rep_escape "${TIMEZONE}")|g" \
        -e "s|@@DEFAULT_USER@@|$(_sed_rep_escape "${DEFAULT_USER}")|g" \
        -e "s|@@STANDALONE@@|$(_sed_rep_escape "${STANDALONE}")|g" \
        -e "s|@@LOCAL_PASSHASH@@|$(_sed_rep_escape "${LOCAL_PASSHASH}")|g" \
        -e "s|@@LOCAL_ADMIN@@|$(_sed_rep_escape "${LOCAL_ADMIN}")|g" \
        -e "s|@@BRAND@@|$(_sed_rep_escape "${BRAND}")|g" \
        -e "s|@@BRAND_TITLE@@|$(_sed_rep_escape "${BRAND_TITLE}")|g" \
        -e "s|@@DOMAIN@@|$(_sed_rep_escape "${CLUSTER_DOMAIN}")|g" \
        -e "s|@@ORG@@|$(_sed_rep_escape "${ORG}")|g" \
        -e "s|@@ENV@@|$(_sed_rep_escape "${ENV}")|g" \
        "${src}" > "${dst}"
}

# ── harden_radios (identical posture to the Pi5/Frite builders) ────
harden_radios() {
    local sysroot="$1"
    mkdir -p "${sysroot}/etc/modprobe.d" "${sysroot}/etc/local.d" \
             "${sysroot}/etc/NetworkManager/conf.d"
    local bl="${sysroot}/etc/modprobe.d/hugmesh-radio-blacklist.conf"; : > "${bl}"
    local act="${sysroot}/etc/local.d/02-radio-hardening.start"
    {
        echo "#!/bin/sh"
        echo "# Radio hardening (build-jetson-stage4.sh). WiFi/Bluetooth OFF by default."
        echo "command -v rfkill >/dev/null 2>&1 || exit 0"
    } > "${act}"
    # ENABLE_WIFI=auto: a desktop user must be able to join Wi-Fi from the tray; only an explicit
    # ENABLE_WIFI=false (brand.conf / Studio "lock radios") keeps it hardened-off on a desktop.
    local _wifi="${ENABLE_WIFI}"
    if [ "${_wifi}" = "auto" ]; then case "${ROLE:-}" in desktop) _wifi=true;; *) _wifi=false;; esac; fi
    if [ "${_wifi}" != "true" ]; then
        { echo "blacklist cfg80211"; echo "blacklist mac80211"; } >> "${bl}"
        { echo "rfkill block wifi 2>/dev/null || true"
          echo "command -v nmcli >/dev/null 2>&1 && nmcli radio wifi off 2>/dev/null || true"; } >> "${act}"
        printf '[main]\n# WiFi off by default; managed=ethernet only.\n' \
            > "${sysroot}/etc/NetworkManager/conf.d/10-no-wifi.conf"
        info "WiFi DISABLED by default. Re-enable: --enable-wifi."
    fi
    if [ "${ENABLE_BLUETOOTH}" != "true" ]; then
        { echo "blacklist bluetooth"; echo "blacklist btusb"; } >> "${bl}"
        echo "rfkill block bluetooth 2>/dev/null || true" >> "${act}"
    fi
    echo "rm -f /etc/local.d/02-radio-hardening.start" >> "${act}"
    chmod +x "${act}"
    [ -s "${bl}" ] || echo "# (no radios blacklisted)" > "${bl}"
}

write_growfs_conf() {
    local dest="$1"; mkdir -p "$(dirname "${dest}")"
    cat > "${dest}" <<GROWFS_EOF
# growfs.conf — first-boot root-grow policy (read by the growroot service).
#   GROW=fill | none | <size>  (e.g. 16G, 12000M, 50%)
GROW=${GROW_POLICY}
GROWFS_EOF
}

# zram swap at first boot: sized to half of RAM, capped at 2G (an 8 GB Orin
# running a 7B model CPU-only benefits; harmless otherwise). Idempotent.
write_zram_firstboot() {
    local sysroot="$1"
    mkdir -p "${sysroot}/etc/local.d"
    cat > "${sysroot}/etc/local.d/03-zram-swap.start" <<'ZRAM_EOF'
#!/bin/sh
# zram swap — half of RAM, capped at 2G. Best-effort (no zram = skip).
[ -e /sys/class/zram-control ] || modprobe zram 2>/dev/null || exit 0
grep -q '/dev/zram0' /proc/swaps 2>/dev/null && exit 0
mem_kb=$(awk '/MemTotal/{print $2}' /proc/meminfo 2>/dev/null || echo 0)
half=$(( mem_kb / 2 )); cap=$(( 2048 * 1024 ))
[ "${half}" -gt "${cap}" ] && half="${cap}"
[ "${half}" -gt 0 ] || exit 0
echo "${half}K" > /sys/block/zram0/disksize 2>/dev/null || exit 0
mkswap /dev/zram0 >/dev/null 2>&1 && swapon -p 100 /dev/zram0 2>/dev/null || true
ZRAM_EOF
    chmod +x "${sysroot}/etc/local.d/03-zram-swap.start"
}

# ── rebrand_sysroot (covers the baked cluster tree too, like rpi5/x86) ──
rebrand_sysroot() {
    [ "${BRAND}" = "hugmesh" ] && [ "${CLUSTER_DOMAIN}" = "hugmesh.net" ] && return 0
    banner "Rebranding baked config -> brand=${BRAND} domain=${CLUSTER_DOMAIN} org=${ORG}"
    local _btitle _org _domain _brand _hproj
    _btitle="$(_sed_rep_escape "${BRAND_TITLE}")"
    _org="$(_sed_rep_escape "${ORG}")"
    _domain="$(_sed_rep_escape "${CLUSTER_DOMAIN}")"
    _brand="$(_sed_rep_escape "${BRAND}")"
    # Harbor image-project segment (registry.<host>/<project>/<svc>). Defaults to the
    # brand; the HARBOR_PROJECT env is a first-class seam for a differently-named project.
    _hproj="$(_sed_rep_escape "${HARBOR_PROJECT:-${BRAND}}")"
    local f
    while IFS= read -r -d '' f; do
        # The Akkoma image ref ghcr.io/hugmesh/hugmesh-akkoma must NOT rebrand either:
        # every brand pulls the one HugMesh-published, signed image (there is no
        # <org>/<brand>-akkoma), and on a branded device ArgoCD reads the akkoma
        # manifests from the brand's own generator repo, which carries this ref
        # verbatim. Hidden behind @@SDSYSAKKOMAIMG@@ first, restored last
        # (images/akkoma/README.md, "Branded meshes"; tests/scripts/
        # test-akkoma-image-pin.sh drives this function in all three builders).
        # FROZEN protocol identity must NOT rebrand (scripts/tooling/tokens.json
        # frozen_protocol_constants; tests/scripts/test-rebrand-frozen-label-keys.sh
        # drives this exact function over every builder):
        #   * the k8s label-KEY / annotation-key namespace `hugmesh.net/<suffix>` —
        #     node/pod selectors, compiled into operators/JVM;
        #   * the CRD API group `platform.hugmesh.net` — compiled into
        #     hugmesh-admin-bff-api (Fabric8 .withGroup("platform.hugmesh.net")), so a
        #     rebranded CRD/RBAC would 404 the optional-services client on every fork.
        # KEY forms are preceded by a structural boundary — line-start, space, {, (,
        # comma, EQUALS, quote, backtick — or spelt with an escaped dot (a kubectl
        # jsonpath `hugmesh\.net/seam-probe`); HOST/URL forms are preceded by a dot or
        # slash and DO rebrand. The `=` is the KEY=VALUE shape of
        # specs/cluster/egress-vpn-secret-contract.env: without it every non-default
        # build rebranded that contract while the manifests' nodeSelector stayed
        # literal, so the two halves disagreed on a frozen key (2026-08-27). Pinned
        # consequence: `=hugmesh.net/<anything>` reads as a KEY — a bare host WITH a
        # path after `=` must be written as a URL (scheme://). Deliberately NOT in the
        # class (0 instances under either rebrand root, census 2026-08-27): tab, `[`,
        # `:`, `/`, `;`, `>`, `!`, `|`, `*` and `-` (`${VAR:-hugmesh.net/x}`) — a file
        # under /etc/hugmesh or /var/lib/hugmesh/cluster using one of those shapes
        # WILL rebrand its key; widen the class when one appears.
        # ORDER: sentinels first; then the EXPLICIT knobs (title, games, domain,
        # registry project, brand); the catch-all `hugmesh -> ORG` runs LAST. It used
        # to run first, so with a non-default --org every `hugmesh.net` host became
        # <org>.net and CLUSTER_DOMAIN, HARBOR_PROJECT and BRAND were silently ignored
        # (Studio passes --org from the profile). A CLUSTER_DOMAIN/BRAND/title that
        # itself contains the literal `hugmesh`, combined with a non-default --org, is
        # still rewritten by that catch-all: unsupported. The sentinels contain neither
        # `hugmesh` nor `hugmesh-`, so the middle rules skip them; the last -e rules
        # restore them verbatim.
        # VAULT KV BASE — issue #285, decision 38 = B on #347 ("the reader follows
        # the writer"). An ExternalSecret's remoteRef is `key: <base>/<doc>` and <base>
        # must equal the segment the WRITER uses (scripts/gen-cluster-secrets.sh writes
        # under BASE="${BRAND:-hugmesh}"; the in-cluster harbor-provision Job writes
        # <base>/harbor-robots). MEASURED 2026-09-17, and it is the whole reason this
        # rule is shaped the way it is: ArgoCD does NOT read the manifests under
        # ${SYSROOT}/var/lib/hugmesh/cluster/manifests. specs/cluster/apps/04-external-
        # secrets-config.yaml (and 03b, and 12) are Applications whose source is a git
        # repoURL + path, and specs/cluster/bootstrap/bootstrap.sh applies from the baked
        # tree ONLY namespaces/, manifests/local-path and apps/*.yaml. So a sed over the
        # baked manifests/ subtree is INERT — the live cluster on this build host was read
        # to confirm it (external-secrets-config: repoURL github.com/hugmesh/hugmesh-
        # generator.git @ main, path specs/cluster/manifests/external-secrets).
        # What IS live is apps/*.yaml, so that is where the brand is carried: each of
        # those three Applications holds a one-line kustomize JSON-6902 op setting the
        # platform.hugmesh.net/vault-base annotation, a `replacements` block in the
        # git-served kustomization.yaml copies that annotation into every remoteRef base
        # (and onto harbor's VAULT_KV_BASE env), and the two rules below are what make
        # that one value follow BRAND instead of being eaten by the catch-all
        # `hugmesh -> ORG`. Captured FIRST, restored LAST, so the middle knobs cannot
        # touch it. The second rule keeps the baked (unserved) annotation defaults in
        # agreement with what the served render produces. Default brand: the whole
        # function early-returns, so this is a byte no-op.
        # Pinned by tests/scripts/test-eso-remoteref-brand.sh.
        # Filesystem paths on the IMAGE (/etc/hugmesh, /usr/sbin/hugmesh-*,
        # /var/log/hugmesh-*, ...) are never renamed by a rebrand, so a path
        # literal must not be either: hidden behind @@SDSYSFSPATH@@ first,
        # restored last (bootstrap.sh read /etc/<org>/release-state and a cron
        # ran /usr/sbin/<brand>-node-storage-reconcile, neither of which exists).
        sed -i \
            -e "s#/etc/hugmesh#/etc/@@SDSYSFSPATH@@#g" \
            -e "s#/var/lib/hugmesh#/var/lib/@@SDSYSFSPATH@@#g" \
            -e "s#/var/log/hugmesh#/var/log/@@SDSYSFSPATH@@#g" \
            -e "s#/var/cache/hugmesh#/var/cache/@@SDSYSFSPATH@@#g" \
            -e "s#/usr/lib/hugmesh#/usr/lib/@@SDSYSFSPATH@@#g" \
            -e "s#/usr/libexec/hugmesh#/usr/libexec/@@SDSYSFSPATH@@#g" \
            -e "s#/usr/sbin/hugmesh#/usr/sbin/@@SDSYSFSPATH@@#g" \
            -e "s#/usr/bin/hugmesh#/usr/bin/@@SDSYSFSPATH@@#g" \
            -e "s#/usr/local/sbin/hugmesh#/usr/local/sbin/@@SDSYSFSPATH@@#g" \
            -e "s#/usr/local/bin/hugmesh#/usr/local/bin/@@SDSYSFSPATH@@#g" \
            -e "s#/usr/share/hugmesh#/usr/share/@@SDSYSFSPATH@@#g" \
            -e "s#/run/hugmesh#/run/@@SDSYSFSPATH@@#g" \
            -e "s#/opt/hugmesh#/opt/@@SDSYSFSPATH@@#g" \
            -e "s|\(~1vault-base, value: \"\)hugmesh\(\"\)|\1@@SDSYSVAULTBASE@@\2|g" \
            -e "s|\(vault-base: \"\)hugmesh\(\"\)|\1@@SDSYSVAULTBASE@@\2|g" \
            -e "s|^hugmesh\.net/|@@SDSYSKEY@@/|g" \
            -e "s|\([ {(,=\"'\`]\)hugmesh\.net/|\1@@SDSYSKEY@@/|g" \
            -e "s|hugmesh\\\\\.net/|@@SDSYSKEYESC@@/|g" \
            -e "s|platform\.hugmesh\.net|@@SDSYSAPIGRP@@|g" \
            -e "s|ghcr\.io/hugmesh/hugmesh-akkoma|@@SDSYSAKKOMAIMG@@|g" \
            -e "s|HugMesh Systems|${_btitle}|g" \
            -e "s|hugmesh\.net|${_domain}|g" \
            -e "s|\(registry\.[A-Za-z0-9.-]*\)/hugmesh/|\1/${_hproj}/|g" \
            -e "s|hugmesh-|${_brand}-|g" \
            -e "s|hugmesh|${_org}|g" \
            -e "s|@@SDSYSAPIGRP@@|platform.hugmesh.net|g" \
            -e "s|@@SDSYSAKKOMAIMG@@|ghcr.io/hugmesh/hugmesh-akkoma|g" \
            -e "s|@@SDSYSKEYESC@@/|hugmesh\\\\.net/|g" \
            -e "s|@@SDSYSKEY@@/|hugmesh.net/|g" \
            -e "s|@@SDSYSVAULTBASE@@|${_brand}|g" \
            -e "s#@@SDSYSFSPATH@@#hugmesh#g" \
            "${f}"
    done < <(find "${SYSROOT}/etc/hugmesh" "${SYSROOT}/var/lib/hugmesh/cluster" -type f -print0 2>/dev/null)
}

# ── Stage4 package-set resolver (single source of truth) ──────────────────────
# Factored VERBATIM from the former inline Phase-2 assembly so the
# prerequisites-time qemu preflight and Phase 2 resolve the IDENTICAL package
# set — ONE assembly, no drift. Atoms are printed one per line on stdout;
# the informational lines go to stderr (suppressed with arg "quiet", which
# the preflight uses). All inputs (role/flavor flags, EXTRA_PACKAGES,
# PACKAGES_ADD/PACKAGES_DROP — validated up front) are resolved before the
# "Verifying prerequisites" banner, so this is callable at t=0.
resolve_stage4_packages() {
    local _rsp_quiet="${1:-}"
    _rsp_info() { [ "${_rsp_quiet}" = "quiet" ] || info "$1" >&2; }
    local STAGE4_PACKAGES _extras _padd _pdrop _kept _p _d _skip _pkg
    STAGE4_PACKAGES=()
    mapfile -t STAGE4_PACKAGES < <(grep -v '^\s*#' "${SPECS_DIR}/portage/packages.list" | grep -v '^\s*$')
    if [ "${ROLE_K8S}" != "none" ]; then
        _rsp_info "Cluster role — appending packages-k8s.list (containerd + kubeadm node set)"
        mapfile -t -O "${#STAGE4_PACKAGES[@]}" STAGE4_PACKAGES < <(
            grep -v '^\s*#' "${SPECS_DIR}/portage/packages-k8s.list" | grep -v '^\s*$')
    fi
    if ${EDGE_AI}; then
        _rsp_info "Edge-AI role — appending packages-edge-ai.list (inference-node extras)"
        mapfile -t -O "${#STAGE4_PACKAGES[@]}" STAGE4_PACKAGES < <(
            grep -v '^\s*#' "${SPECS_DIR}/portage/packages-edge-ai.list" | grep -v '^\s*$')
    fi
    # Tor v3 onion (hidden) service (DEFAULT-OFF optional service, #579): net-vpn/tor is
    # ADDED only when tor is selected on a k8s role, as on the Pi. It inherits
    # USE=selinux from make.conf, which pulls sec-policy/selinux-tor for hugmesh_tor.te.
    if _tor_node_selected; then
        STAGE4_PACKAGES+=("${TOR_NODE_PACKAGES[@]}")
        _rsp_info "OPTIONAL_SERVICES: tor selected — added ${TOR_NODE_PACKAGES[*]} to the node packages (v3 onion daemon; keypair off-git, minted first-boot)"
    fi
    if [ "${DESKTOP}" = "light" ]; then
        _rsp_info "Desktop role — appending packages-desktop.list (lean LXDE client set)"
        mapfile -t -O "${#STAGE4_PACKAGES[@]}" STAGE4_PACKAGES < <(
            grep -v '^\s*#' "${SPECS_DIR}/portage/packages-desktop.list" | grep -v '^\s*$')
    fi
    if ${ENCRYPT_ROOT}; then
        # sys-fs/lvm2 is NOT listed explicitly: sys-fs/cryptsetup unconditionally
        # RDEPENDs on it (libdevmapper), so it is already pulled in transitively —
        # same minimal-conditional-package convention as build-rpi5-stage4.sh /
        # build-frite-stage4.sh's --encrypt-root package blocks.
        _rsp_info "--encrypt-root — appending cryptsetup/dracut (LUKS2 root + disk-boot initramfs; lvm2 pulled in transitively via cryptsetup)"
        STAGE4_PACKAGES+=(sys-fs/cryptsetup sys-kernel/dracut)
    fi
    if [ -n "${EXTRA_PACKAGES}" ]; then
        read -ra _extras <<< "${EXTRA_PACKAGES}"
        STAGE4_PACKAGES+=("${_extras[@]}")
        _rsp_info "Extra packages: ${EXTRA_PACKAGES}"
    fi
    # User package deltas (--packages-add / --packages-drop): adds appended, drops
    # filtered from the resolved set (validated + mandatory-floor-checked up front).
    if [ -n "${PACKAGES_ADD}" ]; then
        read -ra _padd <<< "${PACKAGES_ADD}"
        STAGE4_PACKAGES+=("${_padd[@]}")
        _rsp_info "Added packages (--packages-add): ${PACKAGES_ADD}"
    fi
    if [ -n "${PACKAGES_DROP}" ]; then
        read -ra _pdrop <<< "${PACKAGES_DROP}"
        _kept=()
        for _p in "${STAGE4_PACKAGES[@]}"; do
            _skip=false
            for _d in "${_pdrop[@]}"; do [ "${_p}" = "${_d}" ] && { _skip=true; break; }; done
            ${_skip} || _kept+=("${_p}")
        done
        STAGE4_PACKAGES=("${_kept[@]}")
        _rsp_info "Dropped packages (--packages-drop): ${PACKAGES_DROP}"
    fi
    [ "${#STAGE4_PACKAGES[@]}" -eq 0 ] || printf '%s\n' "${STAGE4_PACKAGES[@]}"
}

banner "Verifying prerequisites"
[ -d "${SPECS_DIR}" ]    || { err "Jetson specs directory not found: ${SPECS_DIR}"; exit 1; }
[ -d "${SHARED_SPECS}" ] || { err "Shared specs directory not found: ${SHARED_SPECS}"; exit 1; }
info "Jetson specs: ${SPECS_DIR}"
info "Shared specs: ${SHARED_SPECS}"
for tool in "${CROSS_TARGET}-gcc" "${CROSS_TARGET}-strip" curl tar file; do
    command -v "${tool}" &>/dev/null || { err "${tool} not found in PATH."; exit 1; }
done

# ── Cross-dracut (--encrypt-root) fail-FAST preflight ───────────────
# Mirror of the other ARM boards for consistency. NOTE: Jetson hard-errors on
# --encrypt-root much earlier (a single boot+root partition the Orin UEFI reads
# raw cannot be LUKS-encrypted), so this block is UNREACHABLE today; it is here
# so that if/when Jetson gains a separate unencrypted boot partition, the same
# fail-FAST guard applies. Runs only on a real build (after --print-plan).
if ${ENCRYPT_ROOT}; then
    dracut_cross_register_qemu || true
    if ! dracut_cross_preflight_ok; then
        err "--encrypt-root on ${BRAND}-${JETSON_BOARD}-${ROLE} (if this build came from a multi-image mesh worklist, THIS node image is the affected one) needs the arm64 disk-boot initramfs, but no usable cross-dracut strategy is available: ${DRACUT_CROSS_BINFMT_NODE} is not registered and/or $(dracut_cross_qemu_interp) is missing/not executable."
        err "Fix: rebuild the builder image so it ships a static qemu-aarch64 (make docker-image — Dockerfile.build FINAL stage now emerges app-emulation/qemu[static-user] QEMU_USER_TARGETS=aarch64) AND run the build in a --privileged container so binfmt_misc can be mounted/registered. Refusing now BEFORE the multi-hour @stage4/kernel build rather than after."
        exit 1
    fi
    info "cross-dracut preflight OK: qemu-${DRACUT_CROSS_QEMU_ARCH} registered ($(dracut_cross_qemu_interp)); the arm64 disk-boot initramfs is buildable via qemu-chroot."
fi

# ── General missing-qemu preflight (t=0 instead of t=40min) ─────────
# tdb/talloc/samba/cifs-utils configure with waf, which EXECUTES cross-built
# test binaries via the kernel's binfmt_misc qemu-aarch64 interpreter. When
# that interpreter is unusable in THIS container they fail ~40min into Phase 2
# ("Checking simple C program: not found") and silently DROP from the payload,
# surfacing only as the payload-incomplete assert hours later (real jetson
# edge_ai failure, session 20260716-160638-f8c153). Refuse up front IFF the
# resolved package set actually contains one of the pinned waf-family atoms
# (see DRACUT_CROSS_TARGET_EXEC_ATOMS in scripts/_dracut-cross-lib.sh);
# a missing qemu must NEVER block a build that would succeed, so a waf-free
# set only WARNs. Runs only on a real build (after --print-plan), same as the
# --encrypt-root fail-fast above.
dracut_cross_register_qemu || true   # idempotent; the same attempt the real build makes
if ! dracut_cross_preflight_ok; then
    _exec_blockers="$(resolve_stage4_packages quiet | dracut_cross_target_exec_blockers | tr '\n' ' ')"
    _exec_blockers="${_exec_blockers% }"
    if [ -n "${_exec_blockers}" ]; then
        err "${_exec_blockers} build by EXECUTING cross-compiled test binaries (waf configure — the tdb/talloc/samba/cifs-utils family) but qemu-aarch64 is unusable in THIS container: ${DRACUT_CROSS_BINFMT_NODE} is not registered and/or $(dracut_cross_qemu_interp) is missing/not executable. They would fail ~40min in and be silently dropped from the payload (payload-incomplete assert)."
        err "Fix: rebuild the builder image so it ships a static qemu-aarch64 (make docker-image — Dockerfile.build FINAL stage emerges app-emulation/qemu[static-user] QEMU_USER_TARGETS=aarch64) AND run the build in a --privileged container so binfmt_misc can be mounted/registered. Refusing now BEFORE the multi-hour cross build rather than after."
        exit 1
    fi
    warn "qemu-aarch64 unusable in this container — no target-exec (waf-family) packages in the resolved set; continuing."
fi
unset _exec_blockers

# Host-side (container /) build-backend keyword acceptance. The cross-emerge
# resolves build-time deps (BDEPEND) against the CONTAINER's own /etc/portage —
# an amd64 root — so the sysroot's specs-*/portage/package.accept_keywords
# files CANNOT cover the host-side installs (the emerge.log "to /" batch).
# dev-python/vcs-versioning (setuptools-scm's backend, pulled transitively by
# the fleet SELinux toolchain) is keyworded amd64-first upstream: in the tree
# window before amd64 stabilization the host half of the chain dies with
# "masked by: ~amd64 keyword" even though the sysroot side is accepted (the
# post-#352 frite failure). Accept it host-side too (** — pure python,
# arch-independent), mirroring the HOSTSELINUX package.use pre-seed precedent.
# HOST-MUTATION SITE. The seed below rewrites /etc/portage on whatever root this
# runs as — including "*/* PYTHON_TARGETS: python3_12 python3_13", a WILDCARD,
# system-wide python-target change. That is correct in the throwaway builder
# container (it is why the fleet builds work) and WRONG on the operator's real
# machine, so the container proof — not merely root+/etc/portage — gates it.
if hostguard_mutation_allowed; then
    mkdir -p /etc/portage/package.accept_keywords
    cat > /etc/portage/package.accept_keywords/hugmesh-host-build-backends <<'HOSTKW'
# setuptools-scm's vcs-versioning backend: pure-python/arch-independent, often
# keyworded amd64-first upstream. HOST-side twin of the sysroot's
# package.accept_keywords/setuptools-scm-backend (see that file's rationale).
dev-python/vcs-versioning **
# setuptools-scm itself: the container-stable 10.0.5 fails its own wheel
# REBUILD once vcs-versioning-2 is installed ("unable to detect version",
# real jetson host-side failure 2026-07-16); the working 10.2.x is ~amd64.
dev-python/setuptools-scm **
# HOST twins of the sysroot's SELinux userspace toolchain: libselinux-3.11's
# and policycoreutils-3.11's pkg_postinst invoke HOST sefcontext_compile /
# semodule against the ROOT!=/ merge ("sefcontext_compile: command not found"
# -> die "Failed to recompile contexts"; "semodule: command not found" ->
# die "Failed to rebuild policy store mcs" — real jetson edge-ai cross-build
# failure, session 20260716-160638-f8c153). The build container ships neither
# tool, and the 3.11 SELinux userspace is still ~amd64, so accept the window
# host-side; host tool versions should be >= the target's 3.11 policy
# toolchain (exact 3.11 parity preferred).
sys-libs/libsepol ~amd64
sys-libs/libselinux ~amd64
# policycoreutils-3.11 RDEPENDs >=sys-libs/libsemanage-3.11 (pretend-resolve
# proven in the throwaway builder container; 3.10 stays masked otherwise).
sys-libs/libsemanage ~amd64
sys-apps/policycoreutils ~amd64
HOSTKW
    info "Pre-seeded HOST /etc/portage/package.accept_keywords: vcs-versioning (build-backend)"
    # The tree's default PYTHON_TARGETS has moved past the container's
    # dev-lang/python:3.12 — the same host-side BDEPEND batch then aborts on
    # "The following USE changes are necessary to proceed:
    #  >=dev-python/…  python_targets_python3_12" (empirically reproduced against
    # the failed 2026-07-16 jetson sysroot). HOST twin of the sysroot's
    # package.use/python-targets seed — see that file's full rationale.
    mkdir -p /etc/portage/package.use
    cat > /etc/portage/package.use/hugmesh-host-build-backends <<'HOSTPYUSE'
# Keep the python3.12 target enabled for host-side (BDEPEND "to /") installs —
# twin of the sysroot's package.use/python-targets (see that file's rationale).
# python3_13 is enabled ALONGSIDE 3_12: the builder image's installed python
# ecosystem (setuptools/jaraco-*/hatch-vcs) was built with the 3_13 target, and
# a 3_12-only seed flips -python3_13 on every rebuild, wedging the resolver in
# a setuptools-scm slot conflict (empirically hit by the host SELinux-3.11
# tools emerge below; additive 3_12+3_13 resolves cleanly).
*/* PYTHON_TARGETS: python3_12 python3_13
# The 3.12 tooling cascade pulls host dev-lang/python:3.12 → util-linux[pam] →
# pam-1.7.2, whose pambase→passwdqc chain requires pam[audit] (twin of the
# sysroot's package.use/pam-audit; harmless in the ephemeral build container).
sys-libs/pam audit
# Host emerge of sys-apps/policycoreutils-3.11 (HOST_POLICY_TOOLS below) needs
# the python-bindings halves of its dep chain: policycoreutils ->
# libselinux[python] and selinux-python -> audit[python] (autounmask output of
# the pretend resolve in the throwaway builder container; same two lines the
# k8s-only hugmesh-cross-host-selinux seed carries, but the host policy
# tools are needed for EVERY SELinux cross build, not just k8s roles).
sys-libs/libselinux python
sys-process/audit python
HOSTPYUSE
    info "Pre-seeded HOST /etc/portage/package.use: PYTHON_TARGETS python3_12 (build-backend chain)"

    # ── gettext-0.23.x empty-$(DOMAIN) .mo-collision dodge (HOST side) ──────────
    # Full write-up in build-rpi5-stage4.sh's copy of this block; short form:
    # gettext-0.23.2 miscomputes $(DOMAIN), so every autotools-NLS package installs
    # a file literally named /usr/share/locale/<lang>/LC_MESSAGES/.mo. Two packages
    # claiming one path is a file collision and collision-protect refuses the WHOLE
    # merge, so gettext, sed and util-linux all fail — and as BDEPENDs of nearly
    # everything they warn-skip every following atom, so the build grinds on for
    # hours and dies at the requested-atom gate (a 2026-08-14 rpi5/pki run burned
    # ~2h that way; build-x86-host-stage4.sh:2010 has carried the dodge since a
    # 2026-07-08 build lost 143 packages to it). This builder never had a copy.
    #
    # HOST side is the whole fix: those are BDEPENDs portage merges to "/", so the
    # collision happens on the BUILD CONTAINER's root, not the target sysroot — a
    # mask added to specs-jetson/portage/make.conf.tmpl renders to
    # ${SYSROOT}/etc/portage/make.conf (the render_template call below), masking the
    # TARGET root instead. That half is real too and is covered separately by that
    # file's own INSTALL_MASK line; it just cannot see THIS collision. It also has to be seeded HERE, in the unconditional
    # host-mutation branch, and not next to the hugmesh-cross-host-selinux seed
    # further down: that one is additionally gated on ROLE_K8S != none, so a
    # non-k8s jetson build would never reach it and the dodge would be inert.
    # Masking only the empty-basename catalogs keeps real ones (NetworkManager.mo
    # etc.) intact; the marker makes a re-run a no-op, since this appends to a
    # make.conf the container may reuse.
    if ! grep -q 'hugmesh-mo-collision' /etc/portage/make.conf 2>/dev/null; then
        {
            printf '\n# hugmesh-mo-collision: gettext-0.23.x empty-$(DOMAIN) catalogs\n'
            printf 'INSTALL_MASK="${INSTALL_MASK} /usr/share/locale/*/LC_MESSAGES/.mo"\n'
        } >> /etc/portage/make.conf
        info "Pre-seeded HOST INSTALL_MASK: gettext empty-\$(DOMAIN) .mo collision dodge"
    fi
elif [ "$(id -u)" -eq 0 ] && [ -d /etc/portage ]; then
    # Native root on a real host: VERIFY read-only, never write. Proceeds when the
    # host already satisfies the config; else fails fast with a reviewable command.
    hostguard_require_host_portage || exit 1
else
    info "Not root / no /etc/portage — HOST portage seed skipped (the cross emerge will use the existing config)."
fi

# ── ARM host-side BDEPEND binpkg pool (#72 §4) ────────────────────────────────
# Full write-up in build-rpi5-stage4.sh's copy of this block; short form: the
# cross emerge merges every BDEPEND "to /" (this container's root, crossdev's
# --root-deps=rdeps) and wave 1 (#46) measured 33–49 such host tools recompiled
# per arm image because the container's default PKGDIR dies with it. Wire the
# HOST config at the shared host-amd64-bdep leg (HOST make.conf ONLY — the
# sysroot's rendered make.conf keeps its per-board POOL_DIR, so target binpkgs
# never mix into the host leg). Gated like every other host-mutation site; on
# any unavailability the build proceeds UNPOOLED, loudly, never aborts.
if [ -n "${HOST_BDEP_POOL_DIR}" ] && hostguard_mutation_allowed && [ "$(id -u)" -eq 0 ]; then
    if sa_host_bdep_pool_wire "${HOST_BDEP_POOL_DIR}" /etc/portage/make.conf; then
        info "Host bdep binpkg pool: ${HOST_BDEP_POOL_DIR} (HOST PKGDIR + FEATURES=buildpkg binpkg-multi-instance; shared by all arm boards)"
    else
        warn "host bdep pool unavailable (see above) — host-side BDEPENDs will build unpooled"
        HOST_BDEP_POOL_DIR=""
    fi
elif [ -n "${HOST_BDEP_POOL_DIR}" ]; then
    info "Host bdep pool resolved (${HOST_BDEP_POOL_DIR}) but NOT wired — host mutation not allowed on this root (container-only feature)"
    HOST_BDEP_POOL_DIR=""
fi

# Host SELinux policy build tools (same rationale as the Pi5/Frite builders).
HOST_POLICY_TOOLS=()
command -v checkpolicy      &>/dev/null || HOST_POLICY_TOOLS+=(sys-apps/checkpolicy)
# checkmodule (same package as checkpolicy) is what compiles specs/selinux/*.te
# in scripts/_selinux-policy-lib.sh — probe it by NAME so a host that somehow has
# one binary and not the other is caught here, not mid-compile.
command -v checkmodule      &>/dev/null || HOST_POLICY_TOOLS+=(sys-apps/checkpolicy)
command -v semodule_package &>/dev/null || HOST_POLICY_TOOLS+=(sys-apps/semodule-utils)
command -v m4               &>/dev/null || HOST_POLICY_TOOLS+=(sys-devel/m4)
# HOST tool halves of the sysroot's SELinux 3.11 userspace (see the HOSTKW
# ~amd64 window above): the libselinux/policycoreutils pkg_postinst phases run
# these on the ROOT!=/ merge (session 20260716-160638-f8c153).
command -v sefcontext_compile &>/dev/null || HOST_POLICY_TOOLS+=(sys-libs/libselinux)
command -v semodule           &>/dev/null || HOST_POLICY_TOOLS+=(sys-apps/policycoreutils)
# Refresh the Gentoo tree before ANY emerge of this image (host tools, @system, payload): a build
# must resolve against the newest tree, not the one frozen into the builder image.
pcs_sync_portage_tree
if [ "${#HOST_POLICY_TOOLS[@]}" -ne 0 ]; then
    readarray -t HOST_POLICY_TOOLS < <(printf '%s\n' "${HOST_POLICY_TOOLS[@]}" | sort -u)
    if hostguard_mutation_allowed && [ "$(id -u)" -eq 0 ] && command -v emerge &>/dev/null; then
        warn "Missing host SELinux build tools: ${HOST_POLICY_TOOLS[*]} — emerging natively"
        # EMERGE-GROUP BANNER (tools): checkpolicy/semodule-utils/m4/libselinux/
        # policycoreutils are BUILD-HOST helpers the sysroot's SELinux merges shell
        # out to — they never ship in the image — so they are the 'tools' group, not
        # 'system'. Conditional (only when a tool is missing AND we may mutate the
        # host), which the Studio's forward-only phase matcher steps over cleanly.
        banner "Emerge group: tools"
        # --usepkg=y --binpkg-respect-use=y: reuse the shared host-bdep leg when
        # wired (HOST make.conf PKGDIR above); respect-use still rejects any
        # USE-mismatched binpkg per-package. Unwired: the host's own (empty)
        # default PKGDIR — a no-op, byte-identical install behavior.
        emerge --noreplace --quiet --usepkg=y --binpkg-respect-use=y "${HOST_POLICY_TOOLS[@]}" \
            || { err "Failed to install host SELinux build tools (${HOST_POLICY_TOOLS[*]})."; exit 1; }
    else
        err "Missing host SELinux build tools: ${HOST_POLICY_TOOLS[*]}"
        err "Install on the BUILD host: emerge sys-apps/checkpolicy sys-apps/semodule-utils sys-devel/m4 sys-libs/libselinux sys-apps/policycoreutils (accept ~amd64 for the SELinux 3.11 window: libsepol/libselinux/policycoreutils)"
        exit 1
    fi
fi

# ── HOST gpep517 floor (cross-built python C extensions) ──────────────────────
# Every python wheel in this cross build is built by the HOST gpep517 with
# --sysroot. gpep517 < 23 breaks every python C extension against setuptools-84
# ("patched_config_vars() takes 0 positional arguments but 9 were given", shown
# by portage only as "Wheel build failed"), so libselinux[python] and pypax fail
# in @system and the whole payload is skipped (rpi5 run 2026-10-21). The
# 2026-09-24 builder image ships gpep517-20 as its only stable version, and
# --with-bdeps=n means the cross emerge never upgrades it. Full rationale in
# scripts/_host-guard-lib.sh. Must run before the first cross_emerge.
hostguard_ensure_cross_gpep517 || exit 1
# containerd[selinux] host toolchain pre-seed (k8s roles; same as the rpi5 cross
# build): the HOST selinux-python/policycoreutils chain needs python bindings or
# the cross_emerge silently skips containerd and trips the payload assert.
if [ "${ROLE_K8S}" != "none" ] && hostguard_mutation_allowed && [ "$(id -u)" -eq 0 ]; then
    mkdir -p /etc/portage/package.use
    cat > /etc/portage/package.use/hugmesh-cross-host-selinux <<'HOSTSELINUX'
# Auto-written by build-jetson-stage4.sh (Jetson CROSS build; same rationale as
# the rpi5 builder). Safe to delete on a non-build host.
sys-libs/libselinux python
sys-process/audit    python
HOSTSELINUX
    info "Pre-seeded HOST /etc/portage/package.use: libselinux[python]+audit[python]"
fi
# .img assembly tools (best-effort: missing tools disable the .img, not the
# build) — UNLESS --encrypt-root, since build_img() is the ONLY artifact that
# can carry the LUKS2 root on this platform (no separate installer to fall
# back to, unlike x86/Frite/RPi5); silently disabling it there would silently
# ship a build with no encrypted artifact at all. cryptsetup is likewise a
# HARD requirement (not best-effort) for --encrypt-root specifically.
if ${BUILD_IMG}; then
    for t in parted losetup mkfs.ext4 blkid; do
        if ! command -v "$t" >/dev/null; then
            if ${ENCRYPT_ROOT}; then
                err "missing ${t} on the build host — required to build the --encrypt-root .img (the only artifact this platform produces)"
                exit 1
            fi
            # Non-encrypt NATIVE build: fail fast with the emerge rather than
            # silently dropping the .img the operator asked for. In the builder
            # container this returns non-zero and today's warn+disable below runs
            # verbatim (all four tools measured present in the image).
            hostguard_require_host_tools "the .img build" \
                    "sys-block/parted sys-apps/util-linux sys-fs/e2fsprogs" \
                    --hint "Or pass --no-img to build without the flashable .img." \
                    -- parted losetup mkfs.ext4 blkid || true
            warn "missing ${t}; disabling .img build"; BUILD_IMG=false; break
        fi
    done
fi
if ${ENCRYPT_ROOT}; then
    ${BUILD_IMG} || { err "--encrypt-root requires the .img (see warnings above) — refusing to run a build that cannot produce an encrypted artifact."; exit 1; }
    command -v cryptsetup >/dev/null || { err "missing cryptsetup on the BUILD HOST — required by --encrypt-root to format the LUKS2 root at build time (emerge sys-fs/cryptsetup on the host running this script, not just the target sysroot)"; exit 1; }
    # Fail fast on the UUID source too — checked again (defense in depth) right
    # before use in Phase 4, but that's hours of cross-compilation away.
    { command -v uuidgen >/dev/null 2>&1 || [ -r /proc/sys/kernel/random/uuid ]; } \
        || { err "missing uuidgen (sys-apps/util-linux) AND /proc/sys/kernel/random/uuid on the BUILD HOST — required by --encrypt-root to mint the LUKS UUID at build time"; exit 1; }
fi
info "Cross-compiler: $(${CROSS_TARGET}-gcc --version | head -1)"
info "Jobs: ${JOBS}"

banner "Preparing build directories"
mkdir -p "${WORK_DIR}" "${BUILD_ROOT}"/{distfiles,pkgdir,log} "${SYSROOT}" "${STAGE_DIR}"
# Shared asset root: create the pool + distfiles dirs and take the pool's LONG-LIVED
# single-writer lock before anything can populate them. sa_pool_hold is what makes
# docs/SHARED-BINPKG.md invalidation rule #3 enforceable now that one pool serves many
# worklist entries: the tree has no binpkg-multi-instance, so two concurrent writers
# into one pkgdir overwrite each other's package instances.
if [ -n "${SHARED_ROOT}" ]; then
    mkdir -p "${POOL_DIR}" "${SHARED_DISTDIR}" "${SHARED_SEED_DIR}" \
        || { err "cannot create the shared asset root ${SHARED_ROOT}"; exit 1; }
    sa_pool_hold "${POOL_DIR}" || { err "shared binpkg pool busy (see above) — aborting."; exit 1; }
    info "$(sa_describe "${SHARED_ROOT}" "arm64" "${POOL_DIR}")"
fi
# Preserve the pre-log fds so secrets that must NOT be persisted (e.g. the
# generated LUKS passphrase, printed once near the end of this script) can
# still reach the operator's terminal without also landing in build.log.
exec 3>&1 4>&2
exec > >(tee -a "${LOG_FILE}" "${IMAGE_LOG_FILE}") 2>&1
info "Logging to ${LOG_FILE} (session-shared) + ${IMAGE_LOG_FILE} (this image)"
# Run banner: the shared log interleaves runs (append) and a RESTART appends to
# the per-image log too — keep every chunk attributable to its run.
echo "==== ${BUILD_SUBDIR#wl-} (${BUILD_SUBDIR}) start ${BUILD_TS} brand=${BRAND} role=${ROLE} env=${ENV} ===="

banner "Fetching stage3 seed (arm64 glibc — CUDA needs glibc)"
STAGE3_FILE=$(dlv_fetch_retry "${SEED_STAGE3_URL}" - -s | awk '/stage3-.*\.tar\.xz/{print $1; exit}')
STAGE3_BASENAME=$(basename "${STAGE3_FILE}")
STAGE3_FULL_URL="https://distfiles.gentoo.org/releases/arm64/autobuilds/${STAGE3_FILE}"
# Stage3 seed: ONE per-arch cache under the shared root instead of a fresh ~250 MB
# download for every BUILD_SUBDIR (a Studio wl-<id> tree re-fetched it EVERY time).
# sa_seed_acquire re-runs the FULL supply-chain verification (dlv_verify_stage3:
# GPG-signed DIGESTS + SHA512/SHA256) on the file it hands back — cache HIT or fresh
# download — so a poisoned cache is caught by exactly the code that catches a poisoned
# mirror. Caching must never turn "verified once" into "trusted forever". Fail-closed:
# an unverifiable seed is discarded, re-fetched ONCE, and a second failure aborts.
# Per-arch keying (dir AND basename) makes an amd64 seed unusable by this arm64 build.
STAGE3_PRIVATE="${BUILD_ROOT}/${STAGE3_BASENAME}"
banner "Verifying stage3 seed signature + checksum"
if ! STAGE3_LOCAL="$(sa_seed_acquire "${SHARED_ROOT}" "arm64" "${STAGE3_BASENAME}" \
        "${STAGE3_FULL_URL}" "${STAGE3_PRIVATE}")"; then
    err "stage3 seed unavailable or failed verification (bad signature or checksum) — aborting."
    err "If Gentoo rotated its signing key, set DLV_GENTOO_KEY=<fingerprint>; for an"
    err "air-gapped build set DLV_OFFLINE_KEYRING=<keyfile>. Refusing unverified seed."
    exit 1
fi
info "stage3 seed verified: ${STAGE3_LOCAL}"

banner "Extracting stage3 into sysroot"

# NEVER touch a sysroot that still has mounts under it, on EITHER branch: the
# initramfs steps below bind host /proc, /sys and /dev under it for the qemu
# chroot, and a build killed there leaves them attached (a failed dracut
# unmounts them itself; a kill does not). A non-resume run would then extract
# the stage3 OVER those binds — its ./proc, ./sys and ./dev entries land on the
# HOST's directories — and a --resume run would stack a second bind on each for
# the next dracut. Same check and the same refusal as the x86 builder (#659):
# the listing comes from the kernel's own mount table (symlinks resolved,
# escapes undone), and the refusal prints every mount as the umount command
# that removes it, once per stacked layer.
if [ -d "${SYSROOT}" ]; then
    _stale_mounts="$(hmr_stale_mounts "${SYSROOT}")"
    if [ -n "${_stale_mounts}" ]; then
        hmr_stale_mount_refuse "${SYSROOT}" "${_stale_mounts}"
        exit 1
    fi
fi
if [ -f "${SYSROOT}/etc/gentoo-release" ] && ${RESUME}; then
    # A ROOT build may only reuse a build system that is still root's: the .img root is
    # filled by a `tar --numeric-owner` pipe from the sysroot, which keeps its owners,
    # so a tree that a finished `make` run had handed to the invoking user would
    # bake that user into the image — on x86 such an image booted with sshd and
    # tor refusing to start (#659). A non-root build owns its sysroot by design
    # (the stage3 is extracted with --no-same-owner below) and is exempt. Checked
    # here, before any write to the tree. This builder extracts the stage3 OVER an
    # existing tree rather than wiping it, so the remedy is to remove the tree.
    if [ "$(id -u)" -eq 0 ]; then
        hmr_owner_gate "${SYSROOT}" "remove ${SYSROOT} (this builder extracts the stage3 over an existing tree; it does not wipe it) and rebuild WITHOUT --resume as root" || exit 1
    fi
    info "Sysroot already populated and --resume set, skipping extraction"
else
    TAR_X=(--exclude='./dev/*')
    [ "$(id -u)" -ne 0 ] && TAR_X+=(--no-same-owner)
    tar -C "${SYSROOT}" --xattrs-include='*.*' "${TAR_X[@]}" -xpf "${STAGE3_LOCAL}" 2>/dev/null || \
    tar -C "${SYSROOT}" "${TAR_X[@]}" -xpf "${STAGE3_LOCAL}"
    mkdir -p "${SYSROOT}/dev"
    info "Extracted into ${SYSROOT} (device nodes skipped; devtmpfs at boot)"
fi

banner "Installing spec files into sysroot (hardened profile)"
mkdir -p "${SYSROOT}/etc/portage/"{package.use,package.accept_keywords,package.mask,profile,env,package.env,patches,repos.conf}
GENTOO_REPO="$(portageq get_repo_path / gentoo 2>/dev/null || echo /var/db/repos/gentoo)"
cat > "${SYSROOT}/etc/portage/repos.conf/gentoo.conf" <<EOF
[DEFAULT]
main-repo = gentoo
[gentoo]
location = ${GENTOO_REPO}
EOF
PROFILE_PATH="$(sed 's/^gentoo://' "${SPECS_DIR}/portage/profile/parent" | tr -d '[:space:]')"
[ -d "${GENTOO_REPO}/profiles/${PROFILE_PATH}" ] || { err "profile not found: ${GENTOO_REPO}/profiles/${PROFILE_PATH}"; exit 1; }
ln -sfn "${GENTOO_REPO}/profiles/${PROFILE_PATH}" "${SYSROOT}/etc/portage/make.profile"
cp "${SPECS_DIR}/portage/profile/use.mask"          "${SYSROOT}/etc/portage/profile/use.mask"
# Un-force the LLVM backends an ARM image never uses (see specs-*/portage/profile/package.use.force).
mkdir -p "${SYSROOT}/etc/portage/profile/package.use.force"
cp "${SPECS_DIR}/portage/profile/package.use.force" "${SYSROOT}/etc/portage/profile/package.use.force/llvm-targets"
[ -f "${SPECS_DIR}/portage/profile/package.provided" ] && \
    cp "${SPECS_DIR}/portage/profile/package.provided" "${SYSROOT}/etc/portage/profile/package.provided"
pcs_sync_dir "${SPECS_DIR}/portage/package.accept_keywords" "${SYSROOT}/etc/portage/package.accept_keywords"
# package.use: role-independent files always; 'desktop' (the client X/GTK USE
# closure — issue #60 item 5) ONLY for --role desktop (ROLE_CLIENT). Staged into
# a temp dir then pcs_sync_dir'd so a resumed HEADLESS sysroot PRUNES a stale
# desktop file instead of keeping it (mirrors build-x86-host-stage4.sh's
# role-conditional package.use copies; see scripts/_portage-config-lib.sh).
PCS_STAGE_PU="$(mktemp -d)"
for puf in "${SPECS_DIR}/portage/package.use/"*; do
    [ -e "${puf}" ] || continue
    case "$(basename "${puf}")" in
        desktop) ${ROLE_CLIENT} || continue ;;
    esac
    cp "${puf}" "${PCS_STAGE_PU}/"
done
pcs_sync_dir "${PCS_STAGE_PU}" "${SYSROOT}/etc/portage/package.use"
rm -rf "${PCS_STAGE_PU}"
pcs_sync_dir "${SPECS_DIR}/portage/package.env" "${SYSROOT}/etc/portage/package.env"
pcs_sync_dir "${SPECS_DIR}/portage/package.mask" "${SYSROOT}/etc/portage/package.mask"
# Quiet portage's per-file sendfile WARNING-traceback spam before the first
# merge into this sysroot (sendfile(2) EINVALs for EVERY file merged onto the
# eCryptfs-backed work dir; the copy always succeeded via portage's shutil
# fallback — pure log noise, ~300k traceback lines per build). Also re-patches
# the container's own portage (host-guard gated) for builder images older than
# the Dockerfile.build twin. Never fatal. Root cause, refs and the patch:
# scripts/patch-portage-file-copy.py.
pcs_quiet_sendfile_noise "${SYSROOT}"
cp "${SPECS_DIR}/portage/env/"*.conf                "${SYSROOT}/etc/portage/env/" 2>/dev/null || true
cp -R "${SPECS_DIR}/portage/env/gnome-base" "${SYSROOT}/etc/portage/env/" 2>/dev/null || true
# Per-package user patches auto-applied by eapply_user (called from each ebuild's
# default src_prepare). cross_emerge runs with PORTAGE_CONFIGROOT=${SYSROOT}, so
# portage reads them from ${SYSROOT}/etc/portage/patches/<cat>/<pkg>/.
# The sysroot copy is REBUILT from specs every run, never added to: a --resume
# sysroot otherwise keeps a patch the specs have dropped, and portage applies a
# patch in an unversioned <pkg>/ dir to EVERY future version of that package.
# That is how the old net-misc/networkmanager cross jansson-SONAME patch killed
# NetworkManager 1.58.1 in src_prepare ("Hunk #1 FAILED at 296"): 1.58.1's own
# meson.build already prefixes the cross sys_root, so the patch was removed.
# A new patch here goes in a VERSIONED dir (<cat>/<pkg>-<ver>/), which
# studio/tests/test_portage_user_patches.py enforces.
rm -rf "${SYSROOT}/etc/portage/patches"
mkdir -p "${SYSROOT}/etc/portage/patches"
if [ -d "${SPECS_DIR}/portage/patches" ]; then
    cp -a "${SPECS_DIR}/portage/patches/."             "${SYSROOT}/etc/portage/patches/"
fi
render_template "${SPECS_DIR}/portage/make.conf.tmpl" "${SYSROOT}/etc/portage/make.conf"
# ── PYTHON_TARGETS: derived from the STAGE3 SEED, never a literal ─────────────
# make.conf.tmpl deliberately ships no PYTHON_TARGETS/PYTHON_SINGLE_TARGET
# assignment: a USE_EXPAND variable ASSIGNED in make.conf REPLACES the profile
# default (portage's config.regenerate() wipes every accumulated
# python_targets_* flag for a non-incremental USE_EXPAND that a config layer
# sets), so a frozen python3_NN there silently narrows every image to one
# interpreter — whichever one happened to be right for the seed of the day. The
# seed floats: amd64 20260726 ships 3.13+3.14 with NO 3.12, arm64 ships 3.14
# only, the 2026-07 jetson seed shipped 3.12+3.14. Getting it wrong is fatal in
# both directions (2026-07-29 dev-python slot conflict / 2026-07-16 "USE changes
# are necessary: python_targets_python3_12" wall). Derive it from the seed
# instead, HERE — after the specs land and BEFORE the first emerge touches the
# sysroot, because an emerge run under a wrong pin installs the wrong
# interpreter and the probe would then read its own effect back in. Fails the
# build rather than guessing. Analysis: docs/PYTHON-TARGETS-SEED-DRIFT.md.
# The Studio Desktop step's portage overlay: AFTER the last pcs_sync_dir of
# package.use / package.accept_keywords (they prune unknown files).
dc_apply_portage_overlay "${SYSROOT}" "build-jetson"
pt_apply_seed_targets "${SYSROOT}" "build-jetson" \
    || { err "could not derive PYTHON_TARGETS from the stage3 seed (see above)"; exit 1; }
# ── Shared build assets in the rendered make.conf — SB-SHARED-ASSETS-BEGIN ───
# PKGDIR/DISTDIR are rendered from @@WORK_DIR@@ (= ${BUILD_ROOT}), which is PER-ENTRY
# under the Studio (wl-<id>) — that is the whole G2 bug. Re-assign both to the shared
# root here: make.conf is bash-sourced by portage, so the LAST assignment wins (the
# same idiom the PORTAGE_RO_DISTDIRS append below already uses), and no new @@MARKER@@
# has to be threaded through nine spec trees.
#   * PKGDIR  -> the per-BOARD pool; still gated by the #439 fingerprint preflight.
#   * DISTDIR -> the fleet-wide distfiles dir. Distfiles are arch-independent SOURCE
#     tarballs and portage verifies every one against the ebuild Manifest, so a single
#     writable fleet cache is safe (portage takes its own per-file fetch lock).
if [ -n "${SHARED_ROOT}" ]; then
    {
        printf '\n# --- hugmesh shared build assets (scripts/_shared-assets-lib.sh) ---\n'
        printf 'PKGDIR="%s"\n'  "${POOL_DIR}"
        printf 'DISTDIR="%s"\n' "${SHARED_DISTDIR}"
    } >> "${SYSROOT}/etc/portage/make.conf"
    info "Shared assets: PKGDIR=${POOL_DIR} DISTDIR=${SHARED_DISTDIR}"
fi
# SB-SHARED-ASSETS-END
# Shared READ-ONLY distfiles (Lane 3) — SB-RO-DISTFILES-BEGIN
# distfiles are arch-independent SOURCE tarballs, so ONE fleet-wide cache is safe
# across every board (NO ABI/-mcpu risk — mirrors the x86 builder's
# PORTAGE_RO_DISTDIRS reuse). --distdir DIR (or SNAP_DISTDIR_SRC in the env)
# exposes that cache READ-ONLY: new fetches still land in this build's PRIVATE
# ${BUILD_ROOT}/distfiles (DISTDIR), so the shared pool is never written. Unlike
# x86 (which emerges INSIDE a chroot and bind-mounts the dir under the sysroot),
# this builder emerges on the HOST with PORTAGE_CONFIGROOT=${SYSROOT}, so
# PORTAGE_RO_DISTDIRS points straight at the host path. A set-but-bad path WARNs
# and is ignored (correct artifact, just re-downloads) — mirrors x86's shape-check.
# A --distdir that resolves to the SHARED distfiles dir is ALREADY this build's DISTDIR
# (see the SB-SHARED-ASSETS block above); listing it again as PORTAGE_RO_DISTDIRS would
# name one directory twice. Drop the duplicate rather than emit it.
if [ -n "${SHARED_DISTDIR}" ] && [ "${DISTDIR_SRC%/}" = "${SHARED_DISTDIR%/}" ]; then
    DISTDIR_SRC=""
fi
if [ -n "${DISTDIR_SRC}" ] && [ ! -d "${DISTDIR_SRC}" ]; then
    warn "--distdir: not a directory: ${DISTDIR_SRC} — IGNORING it (sources re-download into ${BUILD_ROOT}/distfiles)."
elif [ -n "${DISTDIR_SRC}" ]; then
    grep -q 'PORTAGE_RO_DISTDIRS' "${SYSROOT}/etc/portage/make.conf" 2>/dev/null \
        || printf 'PORTAGE_RO_DISTDIRS="%s"\n' "${DISTDIR_SRC}" >> "${SYSROOT}/etc/portage/make.conf"
    info "Distfiles: reusing shared cache ${DISTDIR_SRC} via PORTAGE_RO_DISTDIRS (read-only; new fetches -> ${BUILD_ROOT}/distfiles)"
fi
# SB-RO-DISTFILES-END

cp "${SPECS_DIR}/etc/fstab" "${SYSROOT}/etc/fstab"
mkdir -p "${SYSROOT}/etc/modules-load.d"
cp "${SPECS_DIR}/etc/modules-load.d/jetson.conf" "${SYSROOT}/etc/modules-load.d/jetson.conf"

# LUKS2 root (--encrypt-root): persist crypt-module support into any FUTURE
# dracut regeneration on the installed system (e.g. a post-install kernel
# rebuild), not just the disk-boot initramfs this build generates directly.
if ${ENCRYPT_ROOT}; then
    mkdir -p "${SYSROOT}/etc/dracut.conf.d"
    cp "${SPECS_DIR}/etc/dracut.conf.d/60-hugmesh-crypt.conf" "${SYSROOT}/etc/dracut.conf.d/"
else
    # Belt-and-suspenders for --resume sysroots: remove a stale dracut crypt
    # fragment left behind by a prior --encrypt-root build of this same sysroot.
    rm -f "${SYSROOT}/etc/dracut.conf.d/60-hugmesh-crypt.conf"
fi

# ── Shared (arch-agnostic) mesh + provisioning + sshd — the SAME plumbing every
# other node/client image bakes, so the Orin joins the SAME mesh with the SAME
# key-only SSH + device-license posture. ────────────────────────────
mkdir -p "${SYSROOT}/etc/init.d"
JETSON_SVCS=(growroot headscale tailscaled keys-provision)
if [ "${ROLE_K8S}" != "none" ]; then
    JETSON_SVCS+=(containerd kubelet)
fi
# Losing the network for a moment must not stop the services that need it (see the file).
install -Dm0755 "${SHARED_SPECS}/etc/NetworkManager/dispatcher.d/10-openrc-status" \
    "${SYSROOT}/etc/NetworkManager/dispatcher.d/10-openrc-status"
for svc in "${JETSON_SVCS[@]}"; do
    cp "${SHARED_SPECS}/etc/init.d/${svc}" "${SYSROOT}/etc/init.d/${svc}"
    chmod +x "${SYSROOT}/etc/init.d/${svc}"
done
write_growfs_conf "${SYSROOT}/etc/growfs.conf"

mkdir -p "${SYSROOT}/etc/headscale"
cp "${SHARED_SPECS}/etc/headscale/config.yaml"   "${SYSROOT}/etc/headscale/config.yaml"
# WS-SUPER-B: template the node's headscale MagicDNS suffix to the orchestration
# superdomain so the baked config agrees with the KEYS/provision channel. "" = the
# checked-in default (headnet.internal); provision.json stays authoritative at first boot.
if [ -n "${SUPERDOMAIN}" ] && [ -f "${SYSROOT}/etc/headscale/config.yaml" ]; then
    sed -i "s|^  base_domain: .*|  base_domain: ${SUPERDOMAIN}|" "${SYSROOT}/etc/headscale/config.yaml"
    info "Templated headscale base_domain -> ${SUPERDOMAIN} (orchestration superdomain)"
fi
# Layer-A: bake the BOOTSTRAP policy AS the initial policy.hujson (same as
# rpi5/x86/frite; the first verified Layer-A sync re-renders it).
cp "${SHARED_SPECS}/etc/headscale/policy.bootstrap.hujson" "${SYSROOT}/etc/headscale/policy.hujson"

mkdir -p "${SYSROOT}/usr/sbin" "${SYSROOT}/var/lib/keys-provision"
cp "${SHARED_SPECS}/etc/keys-provision/provision.sh" "${SYSROOT}/usr/sbin/keys-provision"
chmod +x "${SYSROOT}/usr/sbin/keys-provision"

# Hardened, key-only sshd (NO broad SSH access baked in).
mkdir -p "${SYSROOT}/etc/ssh/sshd_config.d"
cp "${SHARED_SPECS}/etc/ssh/sshd_config.d/hardened.conf" "${SYSROOT}/etc/ssh/sshd_config.d/hardened.conf"

# ── Layer-B device-license-registry sshd enforcement (INERT-on-core) ──
mkdir -p "${SYSROOT}/usr/sbin" "${SYSROOT}/usr/lib/hugmesh" \
         "${SYSROOT}/etc/hugmesh/registry" "${SYSROOT}/var/lib/hugmesh/device-registry"
cp "${SHARED_SPECS}/usr/sbin/hugmesh-authorized-keys-lookup" "${SYSROOT}/usr/sbin/hugmesh-authorized-keys-lookup"
cp "${SHARED_SPECS}/usr/sbin/hugmesh-device-registry-sync"   "${SYSROOT}/usr/sbin/hugmesh-device-registry-sync"
chmod +x "${SYSROOT}/usr/sbin/hugmesh-authorized-keys-lookup" "${SYSROOT}/usr/sbin/hugmesh-device-registry-sync"
cp "${SHARED_SPECS}/usr/lib/hugmesh/registry-verify.sh"      "${SYSROOT}/usr/lib/hugmesh/registry-verify.sh"
cp "${SHARED_SPECS}/etc/init.d/hugmesh-device-registry-sync" "${SYSROOT}/etc/init.d/hugmesh-device-registry-sync"
chmod +x "${SYSROOT}/etc/init.d/hugmesh-device-registry-sync"
cp "${SHARED_SPECS}/etc/ssh/sshd_config.d/device-registry.conf" "${SYSROOT}/etc/hugmesh/registry/device-registry.conf"
cp "${SHARED_SPECS}/etc/ssh/sshd_config.d/break-glass.conf"     "${SYSROOT}/etc/hugmesh/registry/break-glass.conf"
cp "${SHARED_SPECS}/etc/cron.d/hugmesh-device-registry-sync" "${SYSROOT}/etc/hugmesh/registry/cron-device-registry-sync"
# The node half of the admin Network page's Local view (hugmesh-generator#1575): a
# 60 s cron, staged like the sync cron and installed by provision_device_registry().
cp "${SHARED_SPECS}/usr/sbin/hugmesh-network-report" "${SYSROOT}/usr/sbin/hugmesh-network-report"; chmod +x "${SYSROOT}/usr/sbin/hugmesh-network-report"
cp "${SHARED_SPECS}/etc/cron.d/hugmesh-network-report" "${SYSROOT}/etc/hugmesh/registry/cron-network-report"

# ── Layer-A device-license-registry headscale policy (control node only) ──
cp "${SHARED_SPECS}/usr/sbin/gen-headscale-policy.sh"          "${SYSROOT}/usr/sbin/gen-headscale-policy.sh"
install -Dm0755 "${SHARED_SPECS}/usr/sbin/hugmesh-mesh-enroll" "${SYSROOT}/usr/sbin/hugmesh-mesh-enroll"
install -Dm0755 "${SHARED_SPECS}/usr/sbin/hugmesh-vault-init" "${SYSROOT}/usr/sbin/hugmesh-vault-init"
install -Dm0755 "${SHARED_SPECS}/usr/sbin/hugmesh-extension-keys" "${SYSROOT}/usr/sbin/hugmesh-extension-keys"
install -Dm0755 "${SHARED_SPECS}/usr/sbin/hugmesh-dial-shell" "${SYSROOT}/usr/sbin/hugmesh-dial-shell"
install -Dm0755 "${SHARED_SPECS}/etc/init.d/hugmesh-mesh-enroll" "${SYSROOT}/etc/init.d/hugmesh-mesh-enroll"
cp "${SHARED_SPECS}/usr/sbin/hugmesh-headscale-forcetags"   "${SYSROOT}/usr/sbin/hugmesh-headscale-forcetags"
chmod +x "${SYSROOT}/usr/sbin/gen-headscale-policy.sh" "${SYSROOT}/usr/sbin/hugmesh-headscale-forcetags"
cp "${SHARED_SPECS}/etc/init.d/hugmesh-policy-sync"         "${SYSROOT}/etc/init.d/hugmesh-policy-sync"
chmod +x "${SYSROOT}/etc/init.d/hugmesh-policy-sync"
cp "${SHARED_SPECS}/etc/headscale/policy.bootstrap.hujson"     "${SYSROOT}/etc/headscale/policy.bootstrap.hujson"
cp "${SHARED_SPECS}/etc/headscale/policy.hujson.tmpl"          "${SYSROOT}/etc/headscale/policy.hujson.tmpl"
cp "${SHARED_SPECS}/etc/cron.d/hugmesh-policy-sync"         "${SYSROOT}/etc/hugmesh/registry/cron-policy-sync"

# ── Node-agent log rotation (#752) ─────────────────────────────────────────────
# The cron-run agents append to /var/log/hugmesh-<agent>.log, several every minute.
# app-admin/logrotate is in this platform's packages.list; this installs its config for
# those logs and the hourly cron that runs it (own state file, own config only).
# tests/scripts/test-node-agent-logrotate.sh executes these lines.
mkdir -p "${SYSROOT}/etc/logrotate.d" "${SYSROOT}/etc/cron.d" "${SYSROOT}/var/lib/hugmesh"
cp "${SHARED_SPECS}/etc/logrotate.d/hugmesh-node-agents" "${SYSROOT}/etc/logrotate.d/hugmesh-node-agents"; chmod 0644 "${SYSROOT}/etc/logrotate.d/hugmesh-node-agents"
cp "${SHARED_SPECS}/etc/cron.d/hugmesh-logrotate" "${SYSROOT}/etc/cron.d/hugmesh-logrotate"; chmod 0644 "${SYSROOT}/etc/cron.d/hugmesh-logrotate"

# ── NODE-STORAGE reconcile (signed per-node export consumer) — enabled by keys-provision ──
# The pull-half twin of hugmesh-device-registry-sync (boot oneshot + 60s cron
# convergence floor). storage-verify.sh SOURCES Layer-B's registry-verify.sh (the
# IDENTICAL detached-Ed25519 verify + strict-monotonic rollback guard; REUSES the
# baked registry-pub.ed25519 — never re-bake). INERT with no registered pool: the
# signed per-node export is the EMPTY body, so the agent provisions NOTHING. The
# cron drop-in is STAGED at /etc/hugmesh/registry (keys-provision rc-update adds
# the boot oneshot + places the cron into /etc/cron.d on every mesh node).
# The bake itself lives in scripts/_node-storage-bake-lib.sh — see its header for
# why it is a function and not seven pasted lines.
bake_node_storage "${SYSROOT}" "${SHARED_SPECS}" \
    || { err "node-storage bake failed (see above)"; exit 1; }

# ── Node report helpers (#748, #1575) — inert until provisioned ──────────────────
# hugmesh-device-enrollment-report (provision_device_registry runs it once on a
# registry-enrolled node) and hugmesh-node-report-token (the node's own ROLE_NODE_REPORT
# token, used by the self-report, the Tor export sync and the network link report).
# Without node.env and the KEYS/node-report/ credential both do nothing, and the
# reports keep their legacy credential. See scripts/_node-report-bake-lib.sh.
bake_node_report "${SYSROOT}" "${SHARED_SPECS}" \
    || { err "node report bake failed (see above)"; exit 1; }

# ── Egress VPN (split-tunnel, fail-closed) — baked-but-INERT (default-off) ──
cp "${SHARED_SPECS}/etc/init.d/hugmesh-egress-vpn" "${SYSROOT}/etc/init.d/hugmesh-egress-vpn"
chmod +x "${SYSROOT}/etc/init.d/hugmesh-egress-vpn"
cp "${SHARED_SPECS}/usr/sbin/hugmesh-vpn-runner"   "${SYSROOT}/usr/sbin/hugmesh-vpn-runner"
chmod +x "${SYSROOT}/usr/sbin/hugmesh-vpn-runner"
cp "${SHARED_SPECS}/usr/sbin/hugmesh-vpn-mark"     "${SYSROOT}/usr/sbin/hugmesh-vpn-mark"
chmod +x "${SYSROOT}/usr/sbin/hugmesh-vpn-mark"
mkdir -p "${SYSROOT}/etc/hugmesh/vpn"; chmod 0700 "${SYSROOT}/etc/hugmesh/vpn"
cp "${SHARED_SPECS}/usr/sbin/hugmesh-vpn-reconcile" "${SYSROOT}/usr/sbin/hugmesh-vpn-reconcile"
chmod +x "${SYSROOT}/usr/sbin/hugmesh-vpn-reconcile"
cp "${SHARED_SPECS}/usr/lib/hugmesh/vpn-verify.sh" "${SYSROOT}/usr/lib/hugmesh/vpn-verify.sh"
cp "${SHARED_SPECS}/etc/init.d/hugmesh-vpn-reconcile" "${SYSROOT}/etc/init.d/hugmesh-vpn-reconcile"
chmod +x "${SYSROOT}/etc/init.d/hugmesh-vpn-reconcile"
cp "${SHARED_SPECS}/etc/cron.d/hugmesh-vpn-reconcile" "${SYSROOT}/etc/hugmesh/registry/cron-vpn-reconcile"

# ── Tor v3 onion (hidden) service agents (#579) — baked-but-INERT on a k8s role ──
# scripts/_tor-node-bake-lib.sh: the reconcile agent, its ingress and signed-export
# halves, the OpenRC oneshot and the STAGED cron. The tor runlevel block below links
# them only when tor is selected; a desktop image carries none of them.
if [ "${ROLE_K8S}" != "none" ]; then
    bake_tor_node_agent "${SYSROOT}" "${SHARED_SPECS}" \
        || { err "Tor onion agent bake failed (see above)"; exit 1; }
fi

# ── Opt-in host-binary auto-update (baked plumbing; poller DEFAULT-OFF) ──
mkdir -p "${SYSROOT}/usr/local/sbin"
cp "${SHARED_SPECS}/usr/local/sbin/hugmesh-update"     "${SYSROOT}/usr/local/sbin/hugmesh-update"
chmod +x "${SYSROOT}/usr/local/sbin/hugmesh-update"
cp "${SHARED_SPECS}/etc/init.d/hugmesh-update"         "${SYSROOT}/etc/init.d/hugmesh-update"
chmod +x "${SYSROOT}/etc/init.d/hugmesh-update"

# ── Domain-registry -> brand-repo bridge — baked-but-INERT (default-off) ──
cp "${SHARED_SPECS}/usr/sbin/hugmesh-domain-reconcile" "${SYSROOT}/usr/sbin/hugmesh-domain-reconcile"
chmod +x "${SYSROOT}/usr/sbin/hugmesh-domain-reconcile"
cp "${SHARED_SPECS}/usr/lib/hugmesh/domain-verify.sh" "${SYSROOT}/usr/lib/hugmesh/domain-verify.sh"
cp "${SHARED_SPECS}/etc/init.d/hugmesh-domain-reconcile" "${SYSROOT}/etc/init.d/hugmesh-domain-reconcile"
chmod +x "${SYSROOT}/etc/init.d/hugmesh-domain-reconcile"
cp "${SHARED_SPECS}/etc/cron.d/hugmesh-domain-reconcile" "${SYSROOT}/etc/hugmesh/registry/cron-domain-reconcile"
mkdir -p "${SYSROOT}/usr/share/hugmesh/generator/scripts" "${SYSROOT}/usr/share/hugmesh/generator/templates"
cp "${SCRIPT_DIR}/scripts/gen-keystores.sh"  "${SYSROOT}/usr/share/hugmesh/generator/scripts/gen-keystores.sh"
cp "${SCRIPT_DIR}/generate-brand-repos.sh"   "${SYSROOT}/usr/share/hugmesh/generator/generate-brand-repos.sh"
cp -r "${SCRIPT_DIR}/templates/."            "${SYSROOT}/usr/share/hugmesh/generator/templates/"
chmod +x "${SYSROOT}/usr/share/hugmesh/generator/scripts/gen-keystores.sh" "${SYSROOT}/usr/share/hugmesh/generator/generate-brand-repos.sh"

# ── Cluster GitOps tree (k8s roles only) — the SAME shared specs/cluster tree
# the rpi5/x86 node builders bake; the edge-ai manifests are arch-portable
# (Ollama ships arm64 + Jetson images; nvidia-device-plugin/RuntimeClass apply
# on arm64 GPU nodes). gate_optional_services then prunes every optional
# service not in OPTIONAL_SERVICES and renders the install-state artefacts
# (installed-services ConfigMap, 13a ApplicationSet flags, seed OptionalService
# CRs, federation gate.sql) from the same selection, exactly as on rpi5/x86.
# bootstrap.sh applies the baked apps/ tree, so this prune IS the deployed set. ──
if [ "${ROLE_K8S}" != "none" ]; then
    if [ -d "${SHARED_SPECS}/cluster" ]; then
        mkdir -p "${SYSROOT}/var/lib/hugmesh"
        rm -rf "${SYSROOT}/var/lib/hugmesh/cluster"
        cp -r "${SHARED_SPECS}/cluster" "${SYSROOT}/var/lib/hugmesh/cluster"
        info "Baked shared cluster GitOps tree -> /var/lib/hugmesh/cluster (role=${ROLE})"
        gate_optional_services     # prune OPTIONAL services not in OPTIONAL_SERVICES
    else
        warn "shared specs/cluster tree not found — k8s role '${ROLE}' will have no baked GitOps tree"
    fi
fi

# Node role + domain + env + board + kernel-flavor markers (read by
# keys-provision / first-boot / the fleet inventory).
mkdir -p "${SYSROOT}/etc/hugmesh"
echo "${ROLE}"           > "${SYSROOT}/etc/hugmesh/role"
echo "${CLUSTER_DOMAIN}" > "${SYSROOT}/etc/hugmesh/cluster-domain"
# Orchestration superdomain (WS-SUPER-B): record the mesh plane the image joins.
if [ -n "${SUPERDOMAIN}" ]; then
    echo "${SUPERDOMAIN}" > "${SYSROOT}/etc/hugmesh/superdomain"
    info "Baked orchestration superdomain -> /etc/hugmesh/superdomain (${SUPERDOMAIN})"
fi
# Per-domain IdP choice (#509): /etc/hugmesh/domain-idp, own domains only; absent otherwise.
domain_idp_bake "${SYSROOT}/etc/hugmesh"
echo "${ENV}"            > "${SYSROOT}/etc/hugmesh/env"
echo "jetson:${JETSON_BOARD}" > "${SYSROOT}/etc/hugmesh/board"
echo "${KERNEL_FLAVOR}"  > "${SYSROOT}/etc/hugmesh/kernel-flavor"
if [ -n "${HEADSCALE_URL:-}" ]; then
    echo "${HEADSCALE_URL}" > "${SYSROOT}/etc/hugmesh/headscale-url"
    info "Baked HEADSCALE_URL=${HEADSCALE_URL} -> /etc/hugmesh/headscale-url"
fi
# Public Tailscale DERP map opt-in (default OFF: headscale's embedded relay only).
# keys-provision reads the marker at first boot; provision.json .headscale.public_derp
# outranks it either way.
if [ "${HEADSCALE_PUBLIC_DERP}" = true ]; then
    mkdir -p "${SYSROOT}/etc/hugmesh"
    echo true > "${SYSROOT}/etc/hugmesh/headscale-public-derp"
    info "Baked HEADSCALE_PUBLIC_DERP=true -> /etc/hugmesh/headscale-public-derp (public Tailscale DERP map opted in)"
else
    rm -f "${SYSROOT}/etc/hugmesh/headscale-public-derp"
fi
if ${STANDALONE}; then
    # STANDALONE desktop: bake the marker so keys-provision skips all
    # mesh-seeking no-ops and a normal LOCAL USER logs in with the build-set
    # password (mirrors build-x86-host-stage4.sh).
    echo "true" > "${SYSROOT}/etc/hugmesh/standalone"
    info "Standalone desktop: local user '${DEFAULT_USER}', no mesh."
fi
rebrand_sysroot

# First-boot finaliser (shared template) + radio hardening + zram swap.
mkdir -p "${SYSROOT}/etc/local.d"
[ -f "${SHARED_SPECS}/etc/local.d/01-firstboot.start.tmpl" ] || {
    err "missing first-boot finaliser template: ${SHARED_SPECS}/etc/local.d/01-firstboot.start.tmpl"; exit 1; }
render_template "${SHARED_SPECS}/etc/local.d/01-firstboot.start.tmpl" "${SYSROOT}/etc/local.d/01-firstboot.start"
chmod +x "${SYSROOT}/etc/local.d/01-firstboot.start"
# Root-only: the finaliser carries the crypt(3) hash of --local-pass, and a
# world-readable copy in the image (and on the live ISO) is an offline-crack target.
chmod go-rwx "${SYSROOT}/etc/local.d/01-firstboot.start"
harden_radios "${SYSROOT}"

# Root SSH login DISABLED by default (authoritative 00- drop-in; same contract
# as the other builders).
configure_root_login() {
    local sysroot="$1"
    local val="${PERMIT_ROOT_LOGIN:-no}"
    case "${val}" in no|yes|prohibit-password) ;; *) val=no ;; esac
    mkdir -p "${sysroot}/etc/ssh/sshd_config.d"
    {
        echo "# Generated by build-*-stage4.sh from PERMIT_ROOT_LOGIN. Root SSH login is"
        echo "# DISABLED by default; re-enable with --permit-root-login yes. 00- => authoritative."
        echo "PermitRootLogin ${val}"
    } > "${sysroot}/etc/ssh/sshd_config.d/00-root-login.conf"
    if [ "${val}" = "no" ]; then
        info "Root SSH login DISABLED by default. Admin via the non-root KEYS user; re-enable with --permit-root-login yes."
    else
        info "Root SSH login set to '${val}' (--permit-root-login / PERMIT_ROOT_LOGIN=${val})."
    fi
}
configure_root_login "${SYSROOT}"
write_zram_firstboot "${SYSROOT}"

echo "${HOSTNAME}" > "${SYSROOT}/etc/hostname"
mkdir -p "${SYSROOT}/etc/conf.d"
echo "hostname=\"${HOSTNAME}\"" > "${SYSROOT}/etc/conf.d/hostname"
echo "${TIMEZONE}" > "${SYSROOT}/etc/timezone"
ln -sf "/usr/share/zoneinfo/${TIMEZONE}" "${SYSROOT}/etc/localtime"
echo "en_US.UTF-8 UTF-8" > "${SYSROOT}/etc/locale.gen"
# Compile it into the image now, with the target's own localedef under qemu
# (#866) — the first-boot locale-gen runs after the greeter has started.
# Best-effort: never fails the build (scripts/_dracut-cross-lib.sh).
dracut_cross_compile_locales "${SYSROOT}"

# ── OpenRC service links ───────────────────────────────────────────
mkdir -p "${SYSROOT}/etc/runlevels/default"
DEFAULT_SVCS=(sshd NetworkManager cronie haveged growroot keys-provision local chronyd)
# Auto-update boot oneshot: baked plumbing, poller DEFAULT-OFF (see the shared note).
DEFAULT_SVCS+=(hugmesh-update)
if [ "${ROLE_K8S}" != "none" ]; then
    DEFAULT_SVCS+=(containerd kubelet)
fi
# Tor v3 onion (hidden) service (#579): when _tor_node_selected (tor selected on a k8s
# role; net-vpn/tor is added to the package set then), link BOTH TOR_NODE_SERVICES (the
# DISTRO tor service + hugmesh-tor-reconcile) and place the staged cron, exactly as
# build-rpi5-stage4.sh does. Unselected => neither linked, no cron, no net-vpn/tor.
if _tor_node_selected; then
    DEFAULT_SVCS+=("${TOR_NODE_SERVICES[@]}")
    tor_node_place_cron "${SYSROOT}"
    info "OPTIONAL_SERVICES: tor selected — linked ${TOR_NODE_SERVICES[*]} + @reboot/24h cron (reconcile converges the running daemon)"
fi
# #582: the Tor domains of --tor-domain become this node's /etc/hugmesh/tor/domains
# (one onion key directory name per line; hugmesh-tor-reconcile mints each domain's
# onion at first boot). Nothing without the flag; dropped with a warning when tor
# is not selected on a node role.
tor_domains_render "${SYSROOT}" "$(_tor_node_selected && echo on || echo off)"
# headscale control plane runs ONLY on the 'omnibus' single-node role; every other
# role is a mesh CLIENT (tailscaled only).
if ${ROLE_HEADSCALE}; then
    DEFAULT_SVCS+=(headscale)
fi
if ! ${SKIP_MESH} && ! ${SKIP_TAILSCALE}; then
    DEFAULT_SVCS+=(tailscaled)
fi
if [ "${DESKTOP}" = "light" ]; then
    DEFAULT_SVCS+=(dbus elogind display-manager)
    mkdir -p "${SYSROOT}/etc/conf.d"
    echo 'DISPLAYMANAGER="lightdm"' > "${SYSROOT}/etc/conf.d/display-manager"
    mkdir -p "${SYSROOT}/etc/lightdm"
    cat > "${SYSROOT}/etc/lightdm/lightdm.conf" <<'LIGHTDM'
[LightDM]
[Seat:*]
greeter-session=lightdm-gtk-greeter
# lightdm falls back to a compiled-in "lightdm-session" wrapper that Gentoo does not ship;
# without this line every login authenticates and then the session exits (rc 1) back to the greeter.
session-wrapper=/etc/lightdm/Xsession
user-session=LXDE
LIGHTDM
    # Studio Desktop step: default session, extra local accounts, Flatpak apps.
    dc_bake_desktop "${SYSROOT}" "build-jetson" || { err "Desktop-step bake failed (see above)"; exit 1; }
    # Greeter SSO login path (scripts/_desktop-sso-lib.sh): /etc/pam.d/lightdm with
    # the device-flow helper in front of the local password path, the greeter hint
    # and (SSO on, mesh posture) the baked desktop-governance templates. Staged
    # pre-emerge so CONFIG_PROTECT keeps the stack; asserted after the emerge.
    desktop_sso_bake "${SYSROOT}" "${SHARED_SPECS}" \
        "$(${SKIP_SSO} && echo false || echo true)" "${CLUSTER_DOMAIN}" "${BRAND_TITLE}" \
        "$(${STANDALONE} && echo standalone || echo mesh)" "${SSO_ISSUER}" \
        || { err "greeter SSO bake failed (see above)"; exit 1; }
fi
for svc in "${DEFAULT_SVCS[@]}"; do
    ln -sf "/etc/init.d/${svc}" "${SYSROOT}/etc/runlevels/default/${svc}" 2>/dev/null || true
done
# Belt-and-suspenders for --resume sysroots (rpi5 audit finding): remove a
# stale headscale runlevel link on non-control roles.
if ! ${ROLE_HEADSCALE}; then
    rm -f "${SYSROOT}/etc/runlevels/default/headscale"
fi

info "Profile: ${PROFILE_PATH}"

cross_emerge() {
    # The builder image exports MAKEOPTS=-j4 (Dockerfile.build). An exported MAKEOPTS beats
    # package.env, so the per-package caps (env/lowmem-jobs.conf for llvm/clang) never applied
    # and cc1plus was OOM-killed. Unset it: make.conf's MAKEOPTS (rendered from JOBS) stays the
    # default and package.env can override it. Same rule as the x86 builder.
    unset MAKEOPTS
    mkdir -p "${BUILD_ROOT}/log" "${BUILD_ROOT}/edb" "${BUILD_ROOT}/tmp"
    ROOT="${SYSROOT}" SYSROOT="${SYSROOT}" PORTAGE_CONFIGROOT="${SYSROOT}" \
    EMERGE_LOG_DIR="${BUILD_ROOT}/log" PORTAGE_DEPCACHEDIR="${BUILD_ROOT}/edb" \
    PORTAGE_TMPDIR="${BUILD_ROOT}/tmp" \
    "${CROSS_TARGET}-emerge" --jobs="${JOBS}" --load-average="${JOBS}" --with-bdeps=n \
        --usepkg=y --binpkg-respect-use=y "$@"
    # --usepkg=y: CONSUME the binpkgs FEATURES=buildpkg already produces, so
    # re-runs / multi-role builds don't recompile the arm64 world from source
    # (mirrors the Pi5 builder). SAFE: PKGDIR is ${POOL_DIR} under this
    # board's OWN BUILD_SUBDIR (snap-build-jetson) — reuse is same-board only,
    # never across boards (different -mcpu ⇒ SIGILL). --binpkg-respect-use=y
    # rejects a binpkg whose recorded USE ≠ the current config (rebuilds it).
}

# Don't cross-rebuild the toolchain (fails under crossdev). Same as Pi5/Frite.
REBUILD_TOOLCHAIN="${REBUILD_TOOLCHAIN:-false}"
if ${REBUILD_TOOLCHAIN}; then
    CROSS_EXCLUDE=()
else
    CROSS_EXCLUDE=(--exclude sys-devel/gcc --exclude sys-devel/gcc-config
                   --exclude sys-libs/glibc --exclude sys-devel/binutils)
fi

mkdir -p "${SYSROOT}/dev"
for _devspec in "null c 1 3" "zero c 1 5" "random c 1 8" "urandom c 1 9" "tty c 5 0"; do
    _devname="${_devspec%% *}"; _devargs="${_devspec#* }"
    [[ -e "${SYSROOT}/dev/${_devname}" ]] || mknod -m 666 "${SYSROOT}/dev/${_devname}" ${_devargs}
done
unset _devspec _devname _devargs

if ${IMAGE_ONLY}; then
    banner "SKIPPED @system (--image-only)"
    banner "SKIPPED role payload (--image-only)"
else

banner "Emerging @system (hardened, cross-compiled)"
# ── binpkg-pool fingerprint preflight (shared-binpkg SIGILL guard) ─────────────
# Before the FIRST --usepkg cross_emerge consumes ${POOL_DIR}, verify the
# pool's fingerprint (CHOST + exact CFLAGS/-mcpu + CXXFLAGS + profile, read from the
# rendered make.conf) matches THIS build. portage's --binpkg-respect-use checks USE
# only, never CFLAGS — so this is the ONLY check that catches a cross-board (different
# -mcpu) pool being reused, which would SIGILL at runtime. Fresh pool ⇒ stamped;
# mismatch ⇒ abort. Belt-and-suspenders over the per-board BUILD_SUBDIR isolation.
# sa_pool_guard runs that SAME preflight under the pool lock (two builds must not
# race the stamp file) — the guard itself is never bypassed.
sa_pool_guard "${POOL_DIR}" "${SYSROOT}/etc/portage/make.conf" "${PROFILE_PATH:-}" \
    || { err "binpkg pool ABI mismatch (see above) — refusing --usepkg reuse."; exit 1; }

# ── HOST nullmail account seed: nullmailer's postinst chowns by NAME on the host ──
# (see pcs_seed_host_nullmail_acct). Without it the payload batch fails and retries.
if hostguard_mutation_allowed && [ "$(id -u)" -eq 0 ]; then
    pcs_seed_host_nullmail_acct
    pcs_seed_host_selinux_base
    pcs_seed_host_samba_bdeps
    pcs_seed_host_mesa_clc
    pcs_seed_host_intltool
    pcs_seed_host_gawk_nonls
fi
# ── EMERGE-GROUP BANNER (system) ──────────────────────────────────────────────
# Tells the Studio which of image|tools|dependencies|system|world the FOLLOWING
# ">>> Emerging (N of M) cat/pn-ver" stream belongs to, so the GUI sub-lists
# packages under the right group. This builder serves the mesh/node roles AND the
# client desktop role with the SAME emerges — the role only changes which atoms
# resolve_stage4_packages() returns, never WHICH emerges run — so one banner set
# covers every image this builder can produce. (--standalone parses here but is
# currently hard-blocked on this platform: it forces --encrypt-root, which the
# Orin's single-partition extlinux layout can't support — see the --encrypt-root
# err above. If that lands, it inherits these banners unchanged, exactly BECAUSE
# the grouping is role-independent.)
# ONE banner per contiguous run of the same group (a group is a SECTION of the
# stream; the parser holds it until the next transition), so baselayout and
# @system share this one rather than emitting a meaningless second step.
# baselayout + @system are the base layer/profile set — 'system', not payload.
# ── BEGIN shared block: emerge-plan preview (system) ──────────────────────────
# Read-only --pretend pass with the SAME argument vector as the @system merge
# below (check.sh's EPL bucket pins the textual parity), emitted BEFORE the
# banner so the Studio knows the resolved list up front. The baselayout oneshot
# shares the banner but is ONE known atom — the @system resolution is the list
# worth previewing. Never fatal: every failure path inside emerge_plan_emit
# prints an honest unavailable line and returns 0.
emerge_plan_emit system cross_emerge --update --deep --newuse --keep-going "${CROSS_EXCLUDE[@]}" @system
# ── END shared block: emerge-plan preview (system) ────────────────────────────
banner "Emerge group: system"
cross_emerge --oneshot --update sys-apps/baselayout
cross_emerge --update --deep --newuse --keep-going "${CROSS_EXCLUDE[@]}" @system \
    || warn "@system had package failures (--keep-going); continuing"

banner "Emerging role payload (stage4, cross-compiled, role=${ROLE})"
# Resolved via resolve_stage4_packages() (defined above "Verifying
# prerequisites") — the SAME single-sourced resolver the qemu preflight
# consulted at t=0, so the two can never drift.
mapfile -t STAGE4_PACKAGES < <(resolve_stage4_packages)
xd_validate "${EXTRA_DRIVERS}" || { err "--extra-drivers: see the list above"; exit 1; }
xd_apply_packages STAGE4_PACKAGES ${ROLE_CLIENT} "${LINUX_FIRMWARE}" "${EXTRA_DRIVERS}"
[ -s "${SPECS_DIR}/portage/packages.list" ] || { err "packages.list is empty/missing: ${SPECS_DIR}/portage/packages.list"; exit 1; }
[ "${#STAGE4_PACKAGES[@]}" -gt 0 ] || { err "no stage4 packages resolved from the package lists — refusing to build a payload-less image."; exit 1; }
info "Package count: ${#STAGE4_PACKAGES[@]}"
# EMERGE-GROUP BANNER (image): STAGE4_PACKAGES IS the role package set — the image
# payload. The per-package retry loop below is the SAME group (it re-runs the very
# atoms this batch just failed on), so it deliberately does NOT re-announce.
# ── BEGIN shared block: emerge-plan preview (image) ───────────────────────────
# Same-argument --pretend preview of the payload batch merge below (EPL-pinned
# parity, one line vs the batch line's if-wrapper). Runs AFTER @system so the
# plan is resolved against the same sysroot state the payload merge will see.
# Never fatal — unavailable line + return 0 on any failure. The per-package
# retry loop below re-runs atoms from this same list, so it gets no second
# preview.
emerge_plan_emit image cross_emerge --update --deep --newuse --keep-going "${CROSS_EXCLUDE[@]}" "${STAGE4_PACKAGES[@]}"
# ── END shared block: emerge-plan preview (image) ─────────────────────────────
banner "Emerge group: image"
if ! cross_emerge --update --deep --newuse --keep-going "${CROSS_EXCLUDE[@]}" "${STAGE4_PACKAGES[@]}"; then
    warn "Batch emerge failed (unsatisfiable atom?); retrying per-package so the rest still install"
    pcs_keep_portage_logs "${BUILD_ROOT:-/out}/log/portage-build"
    for _pkg in "${STAGE4_PACKAGES[@]}"; do
        # A package whose binpkg step dies ("Failed to create binpkg file": portage 3.0.83's
        # gpkg-helper loses ROOT for some packages — parted, noto) installs fine without
        # FEATURES=buildpkg. Retry once without it so one packing failure cannot drop a payload atom.
        cross_emerge --update --deep --newuse --keep-going "${CROSS_EXCLUDE[@]}" "${_pkg}" \
            || FEATURES="${FEATURES:-} -buildpkg" cross_emerge --update --deep --newuse --keep-going "${CROSS_EXCLUDE[@]}" "${_pkg}" \
            || warn "  skipped ${_pkg}"
    done
fi

# ── Post-emerge payload assert (mirrors the x86/Frite "hollow stage4" guard) ──
have_in_sysroot() {
    local b="$1" d
    for d in usr/bin usr/sbin bin sbin usr/local/bin usr/local/sbin opt/bin; do
        [ -e "${SYSROOT}/${d}/${b}" ] && return 0
    done
    return 1
}
REQUIRED_BINS=(NetworkManager nmcli sshd nano)
if [ "${ROLE_K8S}" != "none" ]; then
    REQUIRED_BINS+=(containerd runc crictl kubelet kubeadm kubectl)
fi
if [ "${DESKTOP}" = "light" ]; then
    REQUIRED_BINS+=(Xorg openbox lxsession pcmanfm lightdm)
fi
if ${ENCRYPT_ROOT}; then
    REQUIRED_BINS+=(cryptsetup dracut)
fi
payload_missing=""
for _b in "${REQUIRED_BINS[@]}"; do
    have_in_sysroot "${_b}" || payload_missing="${payload_missing} ${_b}"
done
if [ -n "${payload_missing}" ]; then
    err "stage4 payload incomplete — missing role-defining binaries in ${SYSROOT}:${payload_missing}"
    err "       the package-list emerge did not complete; review the emerge output above."
    exit 1
fi
if [ "${DESKTOP}" = "light" ] && [ ! -e "${SYSROOT}/etc/init.d/display-manager" ]; then
    err "DESKTOP=light enables the 'display-manager' service but ${SYSROOT}/etc/init.d/display-manager is missing"
    err "       (gui-libs/display-manager-init did not emerge) — the desktop would boot to a console. Aborting."
    exit 1
fi
# Greeter SSO stack: x11-misc/lightdm's own /etc/pam.d/lightdm must have been
# parked by CONFIG_PROTECT, not swapped in (scripts/_desktop-sso-lib.sh).
if [ "${DESKTOP}" = "light" ]; then
    desktop_sso_verify "${SYSROOT}" || { err "greeter SSO stack did not survive the payload emerge — refusing to ship a greeter with no SSO path"; exit 1; }
fi
info "stage4 payload assert OK (${#REQUIRED_BINS[@]} role binaries present)."

# ── REQUESTED-ATOM COMPLETENESS GATE (scripts/_payload-gate-lib.sh) ───────────
# The binary assert above only covers a HANDFUL of role-defining commands, so a
# package that fails under --keep-going ships a SILENTLY DEGRADED image that
# still looks like a clean build (the class that shipped firewalld-less rpi5
# images in session 20260719-103006-a775c2 — see the lib header). Every atom we
# asked for must be in the TARGET sysroot's vdb — cross_emerge() merges with
# ROOT="${SYSROOT}", so that is the vdb the gate queries (never the host's).
# The kernel tier (sys-kernel/gentoo-sources) fails the build even under
# --allow-missing-packages: without it Phase 3 warn-skipped and the run ended
# exit 0 with a kernel-less stage4 and no .img. Fail HERE, before the mesh
# fetch and the multi-minute kernel phase, while the emerge output is still on
# screen. --skip-kernel is the only sanctioned kernel opt-out.
_kernel_gate_atom="sys-kernel/gentoo-sources"
${SKIP_KERNEL} && _kernel_gate_atom=""
requested_atom_gate "${SYSROOT}" "${BUILD_ROOT}" "build-jetson" \
    "${ALLOW_MISSING_PACKAGES}" "${_kernel_gate_atom}" "${STAGE4_PACKAGES[@]}" \
    || { err "requested-atom completeness gate failed (see the missing-atom list above)."; exit 1; }

# ── --packages-only: prebuild the binpkg pool, then STOP before image assembly ──
# The cross_emerge above populated PKGDIR (${POOL_DIR}) under
# FEATURES=buildpkg, and the payload assert just confirmed the pool built the role
# set. In --packages-only mode we exit NOW — before mesh, the kernel, the boot tree
# and the stage4 tarball — so the ONLY output is the per-board binpkg pool a later
# per-role image build reuses via --usepkg (guarded by the fingerprint preflight).
# The pool lives in ${POOL_DIR} (outside the sysroot), so it is never
# stripped. We emit NOTHING image-shaped.
if ${PACKAGES_ONLY}; then
    info "--packages-only: per-board binpkg pool prebuilt at ${POOL_DIR} — skipping image assembly (PLAN_PACKAGES_ONLY=1)"
    exit 0
fi

# ── Phase 2.5: mesh VPN (headscale + tailscale) — same as Pi5/Frite ─
if ${SKIP_MESH}; then
    banner "SKIPPED mesh VPN (--skip-mesh)"
else
    banner "Installing mesh VPN (headscale + tailscale, arm64)"
    HS_REL="https://github.com/juanfont/headscale/releases/download/v${HEADSCALE_VERSION}"
    HS_URL="${HS_REL}/headscale_${HEADSCALE_VERSION}_linux_arm64"
    HS_BIN="${SYSROOT}/usr/bin/headscale"
    if ! dlv_fetch_retry "${HS_URL}" "${HS_BIN}"; then
        err "headscale ${HEADSCALE_VERSION} fetch failed (${HS_URL}) — the image bakes the mesh; aborting (use --skip-mesh to opt out)."; exit 1
    fi
    HS_SUMS="${BUILD_ROOT}/headscale_${HEADSCALE_VERSION}_checksums.txt"
    if ! dlv_fetch "${HS_REL}/checksums.txt" "${HS_SUMS}" \
       || ! dlv_verify_from_sumsfile "${HS_BIN}" "headscale_${HEADSCALE_VERSION}_linux_arm64" "${HS_SUMS}" sha256; then
        rm -f "${HS_BIN}"
        err "headscale ${HEADSCALE_VERSION} checksum verification FAILED — refusing to ship an unverified control-plane binary."; exit 1
    fi
    chmod +x "${HS_BIN}"
    file "${HS_BIN}" | grep -q 'ELF.*aarch64' || { err "headscale binary is NOT aarch64 (wrong/corrupt download) — refusing to ship it."; exit 1; }
    info "headscale installed + sha256-verified: /usr/bin/headscale"
    if ${SKIP_TAILSCALE}; then
        info "Skipping tailscale client (--skip-tailscale)"
    else
        TS_URL="https://pkgs.tailscale.com/stable/tailscale_${TAILSCALE_VERSION}_arm64.tgz"
        TS_TGZ="${BUILD_ROOT}/tailscale_${TAILSCALE_VERSION}_arm64.tgz"
        if ! dlv_fetch_retry "${TS_URL}" "${TS_TGZ}"; then
            err "tailscale ${TAILSCALE_VERSION} fetch failed (${TS_URL}) — tailscaled is enabled in the runlevel; aborting (use --skip-tailscale to opt out)."; exit 1
        fi
        TS_SHA="${TS_TGZ}.sha256"
        if ! dlv_fetch "${TS_URL}.sha256" "${TS_SHA}" \
           || ! dlv_verify_sha256_sidecar "${TS_TGZ}" "${TS_SHA}"; then
            rm -f "${TS_TGZ}"
            err "tailscale ${TAILSCALE_VERSION} checksum verification FAILED — refusing to ship an unverified mesh client."; exit 1
        fi
        TS_TMP="$(mktemp -d)"
        tar -C "${TS_TMP}" -xzf "${TS_TGZ}"
        TS_SUB="$(find "${TS_TMP}" -maxdepth 1 -type d -name 'tailscale_*' | head -1)"
        install -Dm0755 "${TS_SUB}/tailscale"  "${SYSROOT}/usr/bin/tailscale"
        install -Dm0755 "${TS_SUB}/tailscaled" "${SYSROOT}/usr/sbin/tailscaled"
        rm -rf "${TS_TMP}"
        file "${SYSROOT}/usr/bin/tailscale"   | grep -q 'ELF.*aarch64' || { err "tailscale binary is NOT aarch64 (wrong/corrupt download) — refusing to ship it."; exit 1; }
        file "${SYSROOT}/usr/sbin/tailscaled" | grep -q 'ELF.*aarch64' || { err "tailscaled binary is NOT aarch64 (wrong/corrupt download) — refusing to ship it."; exit 1; }
        info "tailscale installed + sha256-verified: /usr/bin/tailscale, /usr/sbin/tailscaled"
    fi
fi

fi  # IMAGE_ONLY skip of Phase 1+2

# ── Phase 3: Cross-compile the kernel (MAINLINE arm64 + Tegra234 DT) ──
# The l4t flavor exited above; this is the mainline route only. JETSON_KVER is
# captured for potential future initramfs use (the boot is initrd-less today —
# the boot-critical Tegra drivers are =y in the fragments).
JETSON_KVER=""
if ${SKIP_KERNEL}; then
    banner "SKIPPED kernel (--skip-kernel)"
else
    banner "Building hardened kernel (cross-compiled: mainline Tegra234)"
    KERNEL_SRC=$(find "${SYSROOT}/usr/src/" -maxdepth 1 -name 'linux-*' -type d 2>/dev/null | sort -V | tail -1)
    if [ -z "${KERNEL_SRC}" ]; then
        # No source tree despite the completeness gate proving gentoo-sources is
        # in the vdb (or the gate being bypassed). ONE legitimate shape: a
        # --resume onto a sysroot whose clean phase already removed /usr/src/*
        # but whose /boot still carries the previously-built kernel — reuse it.
        # Anything else used to warn-skip here and exit 0 with a kernel-less
        # stage4 and no .img.
        if [ -f "${SYSROOT}/boot/${JETSON_KERNEL_IMG}" ]; then
            warn "No kernel source tree under ${SYSROOT}/usr/src — but a previously-built kernel"
            warn "exists at /boot/${JETSON_KERNEL_IMG} (cleaned --resume sysroot); reusing it."
        else
            err "No kernel source tree under ${SYSROOT}/usr/src AND no previously-built kernel at"
            err "${SYSROOT}/boot/${JETSON_KERNEL_IMG} — nothing to boot; refusing to continue toward"
            err "a kernel-less artifact. (sys-kernel/gentoo-sources must merge, or pass"
            err "--skip-kernel to a sysroot that already carries a kernel.)"
            exit 1
        fi
    else
        info "Building kernel from ${KERNEL_SRC} (defconfig: ${JETSON_DEFCONFIG}, CPU: ${RPI_CPU})"
        pushd "${KERNEL_SRC}" >/dev/null
        make ARCH=arm64 CROSS_COMPILE="${CROSS_TARGET}-" "${JETSON_DEFCONFIG}"
        # merge_config.sh handles Kconfig dependency resolution (same mechanism
        # as the Frite builder). Two fragments always; a third (LUKS2 crypt)
        # ONLY for --encrypt-root, so a plain build never carries the extra
        # kernel-config surface.
        _kernel_fragments=("${SPECS_DIR}/kernel/hardened-node.config" "${SPECS_DIR}/kernel/tegra234.config")
        ${ENCRYPT_ROOT} && _kernel_fragments+=("${SPECS_DIR}/kernel/luks-crypt.config")
        ARCH=arm64 CROSS_COMPILE="${CROSS_TARGET}-" \
            bash scripts/kconfig/merge_config.sh -m .config "${_kernel_fragments[@]}"
        # Touchpads/Logitech/UVC cameras/Wi-Fi/Bluetooth defaults + --extra-drivers, generated from
        # scripts/_extra-drivers-lib.sh (one list for every ARM desktop board).
        if ${ROLE_CLIENT}; then
            _xd_frag="${BUILD_ROOT:-/tmp}/desktop-hw.kconfig"
            { xd_default_fragment kconfig; xd_kernel_fragment kconfig "${EXTRA_DRIVERS}"; } > "${_xd_frag}"
            ARCH=arm64 CROSS_COMPILE="${CROSS_TARGET}-" \
                bash scripts/kconfig/merge_config.sh -m .config "${_xd_frag}"
        fi
        make ARCH=arm64 CROSS_COMPILE="${CROSS_TARGET}-" olddefconfig
        # Refuse to ship a kernel that silently lost SELinux (fleet posture guard).
        for must in CONFIG_SECURITY_SELINUX CONFIG_SECURITY_SELINUX_BOOTPARAM CONFIG_SECURITY_SELINUX_DEVELOP; do
            grep -q "^${must}=y" .config || { err "SELinux kernel option ${must} not enabled after olddefconfig"; exit 1; }
        done
        grep -q '^CONFIG_LSM="lockdown,yama,selinux"$' .config || { err "CONFIG_LSM malformed (expected lockdown,yama,selinux); lockdown/SELinux would not activate"; exit 1; }
        # ...and every NAME in that string must have its module COMPILED IN. The
        # string-only assert above is structurally blind to how this actually
        # failed on the fleet: the kernel does not diagnose an LSM name it cannot
        # resolve, it initializes a SHORTER stack and boots on. x86 and the Pi
        # both shipped lsm=lockdown,yama,selinux,bpf while dmesg reported
        # "LSM: initializing lsm=lockdown,capability,selinux". Derive the required
        # symbols FROM the string, so a name can never outlive its module here
        # either. Kept IDENTICAL to the x86/rpi5 mirrors.
        for _l in $(sed -n 's/^CONFIG_LSM="\(.*\)"$/\1/p' .config | tr ',' ' '); do
            case "${_l}" in
                capability) continue ;;                      # always built in with CONFIG_SECURITY
                lockdown)   _sym=CONFIG_SECURITY_LOCKDOWN_LSM ;;
                yama)       _sym=CONFIG_SECURITY_YAMA ;;
                selinux)    _sym=CONFIG_SECURITY_SELINUX ;;
                bpf)        _sym=CONFIG_BPF_LSM ;;
                apparmor)   _sym=CONFIG_SECURITY_APPARMOR ;;
                loadpin)    _sym=CONFIG_SECURITY_LOADPIN ;;
                safesetid)  _sym=CONFIG_SECURITY_SAFESETID ;;
                landlock)   _sym=CONFIG_SECURITY_LANDLOCK ;;
                integrity)  _sym=CONFIG_INTEGRITY ;;
                *) err "CONFIG_LSM names '${_l}', which this guard cannot verify — add its enabling CONFIG_* symbol to the case above"; exit 1 ;;
            esac
            grep -q "^${_sym}=y$" .config || { err "CONFIG_LSM names '${_l}' but ${_sym} is not =y after olddefconfig — the kernel would SILENTLY DROP it from the LSM stack"; exit 1; }
        done
        # Refuse to ship a kernel that silently lost LUKS2/dm-crypt support for
        # --encrypt-root builds (CONFIG_MD/BLK_DEV_DM/DM_CRYPT depend on each
        # other transitively — a --defconfig override lacking CONFIG_MD would
        # otherwise drop them with no build-time signal).
        if ${ENCRYPT_ROOT}; then
            for must in CONFIG_MD CONFIG_BLK_DEV_DM CONFIG_DM_CRYPT; do
                grep -q "^${must}=y" .config || { err "--encrypt-root requires ${must}=y but it did not survive olddefconfig (check --defconfig)"; exit 1; }
            done
        fi
        JETSON_KVER="$(make -s ARCH=arm64 CROSS_COMPILE="${CROSS_TARGET}-" kernelrelease 2>/dev/null | tail -1)"
        make ARCH=arm64 CROSS_COMPILE="${CROSS_TARGET}-" -j"${JOBS}" Image modules dtbs
        make ARCH=arm64 CROSS_COMPILE="${CROSS_TARGET}-" INSTALL_MOD_PATH="${SYSROOT}" modules_install
        # kubeadm's preflight reads the kernel's config and refuses to start without it.
        # The running kernel does not publish it (IKCONFIG is off, hardening), so ship it
        # root-only at a path kubeadm looks in.
        install -m 0600 .config "${SYSROOT}/lib/modules/${JETSON_KVER}/config"
        mkdir -p "${SYSROOT}/boot/dtb/nvidia"
        cp arch/arm64/boot/Image "${SYSROOT}/boot/${JETSON_KERNEL_IMG}"
        # Ship the FULL nvidia DTB dir (the board DTB is selected by extlinux's
        # FDT line) — kernel-owns-the-DTB, same policy as the Frite.
        cp -r arch/arm64/boot/dts/nvidia "${SYSROOT}/boot/dtb/" 2>/dev/null || \
            cp arch/arm64/boot/dts/nvidia/*.dtb "${SYSROOT}/boot/dtb/nvidia/" 2>/dev/null || true
        if [ ! -f "${SYSROOT}/boot/dtb/${JETSON_DTB}" ]; then
            err "Selected DTB ${JETSON_DTB} not found under ${SYSROOT}/boot/dtb after the kernel build — the board would not boot. Verify the in-tree DTB name for this kernel."
            exit 1
        fi
        popd >/dev/null
        info "Kernel build complete (Image + nvidia/tegra234 DTBs staged under /boot)."
    fi
fi

# ── LUKS2 root disk-boot initramfs (--encrypt-root) ─────────────────────────
# The Orin boots initrd-less today (boot-critical Tegra drivers are =y in the
# fragments) — --encrypt-root needs one to unlock the LUKS2 root before that
# root= is mounted. Generic (--no-hostonly) with the dracut "crypt" module,
# staged at ${SYSROOT}/boot/disk-initrd.img. Same proven 3-strategy cross-build
# fallback as build-frite-stage4.sh/build-rpi5-stage4.sh's
# build_disk_initramfs() (qemu-chroot / host-sh dracut / host dracut binary) —
# ported here since this is the FIRST time this board needs an initramfs at all.
JETSON_DISK_INITRD=""        # set non-empty once the disk-boot initramfs is staged
build_disk_initramfs() {
    [ -f "${SYSROOT}/boot/${JETSON_KERNEL_IMG}" ] || {
        warn "no kernel in sysroot boot — cannot build the disk-boot initramfs; an --encrypt-root build would NOT boot."
        return 1; }
    local kver="${JETSON_KVER}"
    if [ -z "${kver}" ] || [ ! -d "${SYSROOT}/lib/modules/${kver}" ]; then
        kver="$(find "${SYSROOT}/lib/modules" -maxdepth 1 -mindepth 1 -type d -printf '%f\n' 2>/dev/null | sort -V | tail -1)"
    fi
    [ -n "${kver}" ] && [ -d "${SYSROOT}/lib/modules/${kver}" ] || {
        warn "no module tree under ${SYSROOT}/lib/modules — cannot build the disk-boot initramfs; an --encrypt-root build would NOT boot."
        return 1; }

    local out="${SYSROOT}/boot/disk-initrd.img"
    info "Generating disk-boot initramfs (dracut --add crypt, kver=${kver}) ..."

    local sysroot_dracut="${SYSROOT}/usr/bin/dracut"

    # Ensure qemu-aarch64 is registered in binfmt_misc (idempotent, non-fatal;
    # kernel-global, so it must be (re)done at run time — see _dracut-cross-lib.sh).
    dracut_cross_register_qemu || true

    # ── Strategy 1: qemu-chroot (correct for cross-builds) ─────────────────────
    local _qemu_interp
    _qemu_interp="$(grep '^interpreter' /proc/sys/fs/binfmt_misc/qemu-aarch64 2>/dev/null | awk '{print $2}')"
    if [ -n "${_qemu_interp}" ] && [ -x "${_qemu_interp}" ] && [ -x "${sysroot_dracut}" ]; then
        local _mounts=() _qemu_staged=false
        _jetson_disk_umount() {
            local m
            for m in "${_mounts[@]}"; do umount -l "${m}" 2>/dev/null || true; done
            ${_qemu_staged} && rm -f "${SYSROOT}${_qemu_interp}" 2>/dev/null || true
        }
        trap '_jetson_disk_umount' RETURN
        mkdir -p "${SYSROOT}/proc" "${SYSROOT}/sys" "${SYSROOT}/dev"
        mount --bind /proc "${SYSROOT}/proc" && _mounts+=("${SYSROOT}/proc") || true
        mount --bind /sys  "${SYSROOT}/sys"  && _mounts+=("${SYSROOT}/sys")  || true
        mount --bind /dev  "${SYSROOT}/dev"  && _mounts+=("${SYSROOT}/dev")  || true
        mkdir -p "${SYSROOT}$(dirname "${_qemu_interp}")"
        if cp "${_qemu_interp}" "${SYSROOT}${_qemu_interp}" 2>/dev/null; then
            _qemu_staged=true
        else
            warn "Could not stage qemu interpreter into sysroot; chroot may fail."
        fi
        info "Running dracut via qemu-chroot (kver=${kver}) ..."
        # Capture into a var first, THEN head — piping the chroot directly into
        # `head -60` under pipefail risks SIGPIPE-killing dracut mid-generation
        # if it logs more than 60 lines (routine in a minimal cross-arch
        # sysroot), truncating a run that would otherwise have succeeded.
        _dracut_out="$(chroot "${SYSROOT}" /usr/bin/dracut --force --no-hostonly \
            --add crypt --kver "${kver}" /boot/disk-initrd.img 2>&1)"
        printf '%s\n' "${_dracut_out}" | head -60
        if [ -s "${SYSROOT}/boot/disk-initrd.img" ]; then
            JETSON_DISK_INITRD="${out}"
            _jetson_disk_umount; trap - RETURN
            info "Disk-boot initramfs staged (qemu-chroot): ${out} ($(du -h "${out}" | cut -f1))"
            return 0
        fi
        warn "qemu-chroot dracut did not produce a disk-boot initramfs; falling back."
        _jetson_disk_umount; trap - RETURN
    fi

    # ── Strategy 2: run the sysroot dracut script on the host sh ───────────────
    if [ -x "${sysroot_dracut}" ] && command -v sh >/dev/null; then
        sh "${sysroot_dracut}" --force --no-hostonly \
            --add crypt --kver "${kver}" --kmoddir "${SYSROOT}/lib/modules/${kver}" \
            "${out}" 2>/dev/null && [ -s "${out}" ] && {
                JETSON_DISK_INITRD="${out}"
                info "Disk-boot initramfs staged (host-sh dracut): ${out} ($(du -h "${out}" | cut -f1))"
                return 0; }
        warn "sysroot dracut (host-sh) did not produce a disk-boot initramfs; trying host dracut."
    fi
    if command -v dracut >/dev/null; then
        dracut --force --no-hostonly \
            --add crypt --kver "${kver}" --kmoddir "${SYSROOT}/lib/modules/${kver}" \
            "${out}" 2>/dev/null && [ -s "${out}" ] && {
                JETSON_DISK_INITRD="${out}"
                info "Disk-boot initramfs staged (host dracut): ${out} ($(du -h "${out}" | cut -f1))"
                return 0; }
    fi
    warn "Could not generate the disk-boot initramfs (no usable dracut). An"
    warn "--encrypt-root build would be UNBOOTABLE without it."
    return 1
}
if ${ENCRYPT_ROOT}; then
    if ${SKIP_KERNEL}; then
        # --skip-kernel/--image-only doesn't regenerate the initramfs, but an
        # existing disk-initrd.img from a prior run of this same sysroot still
        # counts — the HARD REQUIREMENT below must still be enforced either way
        # (previously this whole block, including the fail-closed assert, was
        # skipped under --skip-kernel — silently shipping an unbootable image).
        [ -s "${SYSROOT}/boot/disk-initrd.img" ] && JETSON_DISK_INITRD="${SYSROOT}/boot/disk-initrd.img"
    else
        build_disk_initramfs || true
    fi
    if [ -z "${JETSON_DISK_INITRD}" ] || [ ! -s "${JETSON_DISK_INITRD}" ]; then
        err "--encrypt-root requires the disk-boot initramfs at ${SYSROOT}/boot/disk-initrd.img (see warnings above) — refusing to build a payload that cannot boot an encrypted root. (--skip-kernel/--image-only do not regenerate it; run once without --skip-kernel first, or --resume onto a sysroot that already has it.)"
        exit 1
    fi
fi

if ${SKIP_CLEAN}; then
    banner "SKIPPED sysroot clean (--skip-clean)"
else
    banner "Cleaning sysroot"
    rm -rf "${SYSROOT}"/usr/share/doc/* "${SYSROOT}"/usr/share/man/* \
           "${SYSROOT}"/usr/share/info/* "${SYSROOT}"/usr/src/* \
           "${SYSROOT}"/var/cache/distfiles/* "${SYSROOT}"/var/tmp/* "${SYSROOT}"/tmp/*
    find "${SYSROOT}"/{usr/bin,usr/sbin,usr/lib64,lib64} -type f -executable 2>/dev/null | while read -r f; do
        file "$f" | grep -q 'ELF.*aarch64' && "${CROSS_TARGET}-strip" --strip-unneeded "$f" 2>/dev/null || true
    done
    info "Sysroot cleaned and binaries stripped."
fi

banner "Staging the boot tree (extlinux boot config)"
# The Orin's UEFI distro-boots /boot/extlinux/extlinux.conf FROM THE ROOT
# FILESYSTEM (no separate boot partition, no u-boot) — see specs-jetson/boot/.
APPEND_BASE="$(cat "${SPECS_DIR}/boot/cmdline.base")"
mkdir -p "${SYSROOT}/boot/extlinux"
JETSON_INITRD_LINE="    # (initrd-less: boot-critical Tegra drivers are built in)"
JETSON_APPEND="${APPEND_BASE} root=LABEL=JETSON_ROOT"

# ── LUKS2 root (--encrypt-root): unlike x86/Frite/RPi5's install-time model,
# the LUKS UUID is CHOSEN HERE (not discovered from a formatted partition
# afterward) — build_img() below formats the container with --uuid="${LUKS_UUID}"
# later, so the extlinux cmdline and /etc/crypttab are correct on first render;
# no post-hoc sed rewrite of a baked file is needed at all. ────────────────
LUKS_UUID=""
LUKS_PASS_GENERATED=false
if ${ENCRYPT_ROOT}; then
    if command -v uuidgen >/dev/null 2>&1; then
        LUKS_UUID="$(uuidgen)"
    elif [ -r /proc/sys/kernel/random/uuid ]; then
        LUKS_UUID="$(cat /proc/sys/kernel/random/uuid)"
    else
        err "--encrypt-root needs uuidgen (sys-apps/util-linux) or /proc/sys/kernel/random/uuid on the build host"
        exit 1
    fi
    # Guard against a broken/shimmed uuidgen (or truncated /proc read) that
    # exits 0 but yields an empty or malformed string — this UUID gets baked
    # into the cmdline, /etc/crypttab, AND cryptsetup's --uuid= with no other
    # checkpoint before it's used.
    if [[ ! "${LUKS_UUID}" =~ ^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$ ]]; then
        err "generated LUKS UUID is empty or malformed: '${LUKS_UUID}'"
        exit 1
    fi
    if [ -z "${LUKS_PASS}" ]; then
        # Bake-time passphrase generation (unlike LOCAL_PASSHASH's first-boot
        # mint): the LUKS container must be formatted with a real passphrase
        # NOW, so there is no later boot-time point to defer this to. Printed
        # ONCE at the end of the build; change it on the target via
        # `cryptsetup luksChangeKey` at first real login.
        if command -v openssl >/dev/null 2>&1; then
            LUKS_PASS="$(openssl rand -base64 18)"
        else
            LUKS_PASS="$(head -c 18 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24)"
        fi
        LUKS_PASS_GENERATED=true
    fi
    # rd.luks.name=<uuid>=cryptroot is REQUIRED alongside rd.luks.uuid=: with
    # no /etc/crypttab baked into the disk-boot initramfs itself (dracut is
    # run --no-hostonly, before this SYSROOT's own /etc/crypttab write below is
    # even relevant to it), dracut's crypt module would otherwise default the
    # mapper name to 'luks-<uuid>', not 'cryptroot' — root= would never resolve.
    JETSON_APPEND="${APPEND_BASE} root=/dev/mapper/cryptroot rd.luks.uuid=${LUKS_UUID} rd.luks.name=${LUKS_UUID}=cryptroot"
    # Belt-and-suspenders: the ONLY place that generates/validates this file is
    # the SKIP_KERNEL-gated block above — re-check its existence right here so
    # a reused/--image-only sysroot that never actually built one still fails
    # loudly instead of rendering a boot config that points at nothing.
    [ -s "${SYSROOT}/boot/disk-initrd.img" ] || {
        err "--encrypt-root: ${SYSROOT}/boot/disk-initrd.img is missing — the sysroot was never built/validated with the disk-boot initramfs (e.g. --image-only reusing a pre-encrypt-root sysroot). Rebuild without --image-only/--skip-kernel first."
        exit 1
    }
    JETSON_INITRD_LINE="    INITRD /boot/disk-initrd.img"
    # crypttab: unlock 'cryptroot' from the LUKS partition at boot (passphrase
    # prompt via the disk-boot initramfs — no keyfile factor on this platform
    # yet). Written here (not after mkfs/extraction in build_img()) since the
    # UUID is already known — it flows into the image via build_img()'s own
    # tar-pipe of this SYSROOT, same as every other file under /etc.
    printf 'cryptroot UUID=%s none luks\n' "${LUKS_UUID}" > "${SYSROOT}/etc/crypttab"
    chmod 0600 "${SYSROOT}/etc/crypttab"
else
    # Belt-and-suspenders for --resume sysroots: remove a stale /etc/crypttab
    # left behind by a prior --encrypt-root build of this same sysroot.
    rm -f "${SYSROOT}/etc/crypttab"
fi
render_template "${SPECS_DIR}/boot/extlinux.conf.tmpl" "${SYSROOT}/boot/extlinux/extlinux.conf"
if [ ! -f "${SYSROOT}/boot/${JETSON_KERNEL_IMG}" ]; then
    # Kernel-less here with the kernel phase ENABLED means Phase 3 was supposed
    # to stage /boot/${JETSON_KERNEL_IMG} this run and did not. Only
    # --skip-kernel makes a kernel-less stage4 a deliberate operator choice
    # (the documented TEGRAFLASH.md layering flow, where NVIDIA's L4T kernel is
    # layered on afterwards).
    if ${SKIP_KERNEL}; then
        warn "Kernel ${JETSON_KERNEL_IMG} not in sysroot /boot (--skip-kernel) — the image will not boot until one is added (TEGRAFLASH.md layering)."
    else
        err "Kernel ${JETSON_KERNEL_IMG} not in sysroot /boot after the kernel phase — the"
        err "artifact cannot boot. Review Phase 3 above."
        exit 1
    fi
fi

# ── NetworkManager: no connectivity probe (non-desktop roles) ──
# The networkmanager package ships /usr/lib/NetworkManager/conf.d/20-connectivity.conf,
# which polls a fixed public URL (nmcheck.gnome.org) every few minutes, forever: an
# unsolicited phone-home from a self-hosted mesh, and DNS noise on an offline or
# egress-filtered LAN. A node or edge-AI box has no captive portal to detect; --role desktop keeps
# the package default, because captive-portal detection is useful on a person's desktop. 90- so it sorts after the package's
# own conf.d files. Pinned by tests/scripts/test-node-telemetry-off.sh.
if ! ${ROLE_CLIENT}; then
    mkdir -p "${SYSROOT}/etc/NetworkManager/conf.d"
    printf '%s\n' \
        '# Written by the HugMesh builder (non-desktop role): no connectivity probe' \
        '# to a public URL. Delete this file to restore the package default.' \
        '[connectivity]' \
        'enabled=false' > "${SYSROOT}/etc/NetworkManager/conf.d/90-hugmesh-no-connectivity-check.conf"
    info "NetworkManager: connectivity check OFF (non-desktop role — no public probe URL)"
fi

# ── BEGIN shared block: SELinux node-policy modules ───────────────────────────
# Compile specs/selinux/*.te into .pp ON THE X86 BUILD HOST and install them into
# ${SYSROOT}/usr/share/selinux/<type>/ — the exact directory provision_selinux()
# already globs at first boot (`semodule -s "${type}" -i /usr/share/selinux/
# "${type}"/*.pp`, specs/etc/keys-provision/provision.sh:2563), so this needs NO
# provision.sh change. NEVER compiled on the target: checkmodule/semodule_package/
# m4 are x86 BUILD-host binaries, the same reason selinux-base builds base.pp here
# and defers only the load. Placed at this point because the sysroot is complete
# (payload emerged, kernel/bootloader staged, both arms of the sysroot clean done)
# and nothing has been packaged or imaged yet.
# The image still boots PERMISSIVE. Whether the enforce-gate ships ARMED is
# decided per image type in specs/selinux/enforce-gate.image-types, looked up as
# jetson:${ROLE}; HUGMESH_SELINUX_ENFORCE_GATE=0|1 overrides it for one build.
# An armed gate flips to enforcing on a later boot, only once its checks pass.
# /srv + the portage-tmpdir.conf mask: systemd-tmpfiles-setup otherwise creates both
# in "/" at every boot and is denied under enforcing (see the lib; #863 refute,
# blocker 3: this used to ship on x86 only).
slx_ship_bootpath_files "${SYSROOT}" "${SHARED_SPECS}" \
    || { err "could not ship the SELinux boot-path files (/srv, portage-tmpdir.conf mask)"; exit 1; }
# Cross-built python extensions can carry the build host's x86_64 suffix, and the
# target python then cannot import them: semanage died with "No module named
# '_semanage'" on the #944 rpi5 image, so the root login mapping failed (see the lib).
slx_fix_cross_python_ext "${SYSROOT}" aarch64 \
    || { err "could not give the cross-built python extensions the target's suffix (semanage would not import on the node)"; exit 1; }
HUGMESH_SELINUX_IMAGE_TYPE="jetson:${ROLE}" \
slx_stage_node_policy "${SYSROOT}" "${SHARED_SPECS}" \
    || { err "SELinux node-policy staging failed (see above) — refusing to ship an image whose policy modules did not build."; exit 1; }
# ── END shared block: SELinux node-policy modules ─────────────────────────────

banner "Packaging stage4 tarball"
STAGE4_TARBALL="${WORK_DIR}/${ART_PREFIX}.stage4.tar.xz"
# Target accounts keep their owners; ids the target does not define map to root
# (see hmr_pack_owner_args in scripts/_builder-resume-lib.sh).
hmr_pack_owner_args "${SYSROOT}"
tar -C "${SYSROOT}" --xattrs-include='*.*' "${HMR_PACK_OWNER_ARGS[@]}" \
    --exclude='./usr/src' --exclude='./var/cache' --exclude='./tmp/*' \
    -cJf "${STAGE4_TARBALL}" . 2>/dev/null || \
tar -C "${SYSROOT}" "${HMR_PACK_OWNER_ARGS[@]}" \
    --exclude='./usr/src' --exclude='./var/cache' --exclude='./tmp/*' \
    -cJf "${STAGE4_TARBALL}" .
hmr_pack_owner_cleanup
info "Stage4 tarball: ${STAGE4_TARBALL} ($(du -sh "${STAGE4_TARBALL}" | cut -f1))"

IMG_PATH="(not built)"

build_img() {
    # Raw flashable image: GPT with a single ext4 root labeled JETSON_ROOT
    # containing /boot/extlinux/extlinux.conf — the Orin UEFI's L4TLauncher
    # scans exactly this layout on microSD/NVMe/USB. growroot expands the root
    # to the medium on first boot.
    [ -f "${SYSROOT}/boot/${JETSON_KERNEL_IMG}" ] || {
        ${ENCRYPT_ROOT} && { err "no kernel in sysroot /boot — cannot build the .img required by --encrypt-root (the only artifact this platform produces)"; exit 1; }
        # The .img is this platform's only directly bootable artifact. Skipping
        # it with exit 0 is the silent-degradation class the completeness gate
        # exists to end; only --skip-kernel makes the kernel-less stage4 (the
        # documented TEGRAFLASH.md layering flow) a deliberate operator choice.
        if ! ${SKIP_KERNEL}; then
            err "no kernel in sysroot /boot — cannot build the .img. The kernel phase was"
            err "enabled and produced nothing; review Phase 3 above. (Pass --skip-kernel +"
            err "--no-img for a deliberate TEGRAFLASH-layering stage4-only build.)"
            exit 1
        fi
        warn "no kernel in sysroot /boot (--skip-kernel) — skipping the .img (stage4 is still usable via TEGRAFLASH.md layering)."
        IMG_PATH="(not built — kernel missing)"; return 0; }

    IMG_PATH="${WORK_DIR}/${ART_PREFIX}.img"
    local total_mib=$(( ROOT_MiB + 16 ))   # GPT headroom
    info "Creating ${IMG_PATH} (${total_mib} MiB: ext4 root ${ROOT_MiB} MiB, label JETSON_ROOT)"
    rm -f "${IMG_PATH}"
    truncate -s "${total_mib}M" "${IMG_PATH}"
    parted -s "${IMG_PATH}" mklabel gpt \
        mkpart JETSON_ROOT ext4 4MiB "$(( ROOT_MiB + 4 ))MiB" \
        set 1 boot off

    local loopdev
    loopdev="$(losetup -Pf --show "${IMG_PATH}")" || {
        ${ENCRYPT_ROOT} && { err "losetup failed — cannot build the .img required by --encrypt-root"; exit 1; }
        warn "losetup failed — leaving the .img unpopulated"; IMG_PATH="(not built — losetup failed)"; return 0; }
    # Ensure the loop device (and, for --encrypt-root, the LUKS mapping) are
    # torn down on every exit path from here on. RETURN alone is NOT enough:
    # bash's RETURN trap only fires on an explicit `return`/normal fallthrough,
    # NOT when a later unguarded command in this function (mkfs.ext4, mount,
    # the tar-pipe, ...) trips `set -e` — ERR is required to actually catch
    # that case and close the LUKS mapping / detach the loop device instead of
    # leaking both on the build host.
    _jetson_img_cleanup() {
        # Disarm first so this can only ever run once, whether we get here via
        # a normal return, an early `return 0`, or an errexit-triggered abort —
        # traps are not function-scoped in bash, so leaving it armed would let
        # an unrelated later failure re-invoke this with out-of-scope locals.
        trap - RETURN ERR
        mountpoint -q "${STAGE_DIR}/imgroot" 2>/dev/null && umount "${STAGE_DIR}/imgroot" 2>/dev/null || true
        ${ENCRYPT_ROOT} && { cryptsetup close cryptroot 2>/dev/null || true; }
        [ -n "${loopdev}" ] && losetup -d "${loopdev}" 2>/dev/null || true
    }
    trap '_jetson_img_cleanup' RETURN ERR

    local part="${loopdev}p1"
    [ -b "${part}" ] || { sleep 1; partprobe "${loopdev}" 2>/dev/null || true; }
    [ -b "${part}" ] || {
        ${ENCRYPT_ROOT} && { err "partition ${part} did not appear — cannot build the .img required by --encrypt-root"; exit 1; }
        warn "partition ${part} did not appear — leaving the .img unpopulated"; IMG_PATH="(not built — no loop partition)"; return 0; }

    local root_dev="${part}"
    if ${ENCRYPT_ROOT}; then
        info "Creating LUKS2 container on ${part} (uuid=${LUKS_UUID})"
        # cryptsetup's argon2id PBKDF auto-benchmark calibrates cost to whatever
        # host runs THIS builder — but that is never the machine that unlocks
        # the root (the Orin itself, at every future boot). Pin explicit,
        # bounded cost parameters instead of inheriting a cost tuned to a fast
        # cross-build host and paid at every boot by the weaker target.
        printf '%s' "${LUKS_PASS}" | cryptsetup luksFormat --type luks2 --uuid="${LUKS_UUID}" \
            --cipher aes-xts-plain64 --key-size 512 --hash sha512 --pbkdf argon2id \
            --pbkdf-memory 262144 --iter-time 2000 --pbkdf-parallel 4 \
            --batch-mode "${part}" -
        # Clear a stale 'cryptroot' mapping left by a prior interrupted run —
        # otherwise this open fails with cryptsetup's native "Device cryptroot
        # already exists."
        cryptsetup close cryptroot 2>/dev/null || true
        printf '%s' "${LUKS_PASS}" | cryptsetup open "${part}" cryptroot -
        root_dev="/dev/mapper/cryptroot"
    fi
    mkfs.ext4 -q -L JETSON_ROOT "${root_dev}"
    mkdir -p "${STAGE_DIR}/imgroot"
    mount "${root_dev}" "${STAGE_DIR}/imgroot"
    info "Populating the root filesystem from the sysroot ..."
    tar -C "${SYSROOT}" --xattrs-include='*.*' --numeric-owner -cpf - \
        --exclude='./usr/src' --exclude='./var/cache/distfiles' --exclude='./tmp/*' . \
        | tar -C "${STAGE_DIR}/imgroot" --xattrs-include='*.*' --numeric-owner -xpf - 2>/dev/null || \
    tar -C "${SYSROOT}" --numeric-owner -cpf - \
        --exclude='./usr/src' --exclude='./var/cache/distfiles' --exclude='./tmp/*' . \
        | tar -C "${STAGE_DIR}/imgroot" --numeric-owner -xpf -
    sync
    umount "${STAGE_DIR}/imgroot"
    # Close the LUKS mapping only AFTER unmounting — cryptsetup close fails (and
    # would leave the mapper device dangling) if the filesystem on top is still
    # mounted. Suppressed/non-fatal: a transient 'device busy' right after
    # umount (dm-crypt holders/udev not yet released) shouldn't abort a
    # successful build.
    ${ENCRYPT_ROOT} && { cryptsetup close cryptroot 2>/dev/null || true; }
    losetup -d "${loopdev}"; loopdev=""
    trap - RETURN ERR
    info "Raw image: ${IMG_PATH} ($(du -sh "${IMG_PATH}" | cut -f1))"
    if ${COMPRESS_IMG}; then
        xz -T0 "-${COMPRESS_LEVEL}" -f "${IMG_PATH}"; IMG_PATH="${IMG_PATH}.xz"
    fi
    return 0
}

if ${BUILD_IMG}; then
    banner "Building raw .img (flashable SD/NVMe)"
    build_img
    # Belt-and-suspenders: catches ANY degrade-to-warn path inside build_img()
    # (present and future) that lets IMG_PATH end up as a "(not built — ...)"
    # placeholder instead of a real artifact — without this, a build could
    # exit 0 and print a full success banner (including the LUKS passphrase
    # disclosure below) while producing no image at all.
    if ${ENCRYPT_ROOT} && [[ "${IMG_PATH}" != *.img && "${IMG_PATH}" != *.img.xz ]]; then
        err "--encrypt-root requires a built .img but none was produced (IMG_PATH=${IMG_PATH}) — refusing to report success."
        exit 1
    fi
else
    banner "SKIPPED raw .img (--no-img)"
fi

echo ""
echo -e "${CYAN}${BOLD}=============================================="
echo "  Jetson Orin (Tegra234) build complete — EXPERIMENTAL"
echo "==============================================${RESET}"
echo ""
echo "  Board:          ${JETSON_BOARD_DESC}"
echo "  DTB:            ${JETSON_DTB}"
echo "  Kernel flavor:  ${KERNEL_FLAVOR} (mainline = NO CUDA; see specs-jetson/kernel/README.md)"
echo "  Role:           ${ROLE}   (k8s=${ROLE_K8S}, edge-ai service=${EDGE_AI}, desktop=${DESKTOP})"
echo "  ENV:            ${ENV}"
echo "  Brand:          ${BRAND} / \"${BRAND_TITLE}\" / ${ORG}"
echo "  Hostname:       ${HOSTNAME}"
selinux_summary_line arm64 "${SPECS_DIR}"
echo ""
echo "  Mesh + provisioning (SAME as the other node images):"
echo "    - headscale ${HEADSCALE_VERSION} + tailscale ${TAILSCALE_VERSION} (joins the fleet tailnet)"
echo "    - First-boot KEYS-USB provisioning (users, ssh keys, Casdoor login, certs)"
echo "    - Hardened sshd: key-only, prohibit-password"
echo ""
echo "  Artifacts:"
echo "    Work directory:  ${WORK_DIR}"
echo "    Stage4 tarball:  ${STAGE4_TARBALL}"
echo "    Raw image:       ${IMG_PATH}"
echo ""
echo "  === Post-build ==="
echo "  FLASH: write the .img to microSD/NVMe (dd / scripts/flash-disk.sh) and boot —"
echo "         a current Orin devkit UEFI distro-boots /boot/extlinux/extlinux.conf."
echo "  QSPI / L4T+CUDA: out-of-band recovery-mode tegraflash — see"
echo "         specs-jetson/installer/TEGRAFLASH.md."
echo ""
if ${ENCRYPT_ROOT}; then
    echo -e "  ${YELLOW}${BOLD}Root is LUKS2-encrypted — boot will prompt for the passphrase.${RESET}"
    if ${LUKS_PASS_GENERATED}; then
        # Written to fd 3 (the pre-tee terminal fd saved before "exec >
        # >(tee -a "${LOG_FILE}")" was installed), NOT the tee'd stdout every
        # other echo/info in this script goes through — a plain echo here
        # would also land in build.log, directly contradicting "does not
        # persist it anywhere".
        echo -e "  ${RED}${BOLD}Generated LUKS passphrase (shown ONCE — this build does not persist it" >&3
        echo -e "  anywhere): ${LUKS_PASS}${RESET}" >&3
        echo "  Record it now. Change it after first boot: cryptsetup luksChangeKey <root-partition>." >&3
        echo -e "  ${RED}${BOLD}(passphrase redacted from build.log; see terminal scrollback only)${RESET}"
    fi
    echo ""
fi
unset LUKS_PASS
echo -e "  ${YELLOW}${BOLD}REMINDER: EXPERIMENTAL — no physical Orin has booted this image yet."
echo -e "  Validate on hardware before shipping (specs-jetson/README.md).${RESET}"
echo ""
