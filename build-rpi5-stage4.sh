#!/usr/bin/env bash
# build-rpi5-stage4.sh
# Build a hardened Gentoo aarch64 stage4 ISO with Kubernetes for a Raspberry
# Pi Foundation board (--board rpi5 [DEFAULT, BCM2712/Cortex-A76] | rpi4
# [BCM2711/Cortex-A72] | rpi3 [BCM2837/Cortex-A53, DESKTOP-ONLY]) using
# crossdev toolchain on x86_64.
#
# WHY one script, not a separate builder (Phase 6): Pi 4 and Pi 5 share the
# Raspberry Pi Foundation's EEPROM/config.txt/device-tree-overlay boot model
# closely enough (same firmware family, same raspberrypi-sources kernel tree,
# same installer/LUKS2/desktop-role machinery) that a --board axis is the right
# call, mirroring how build-jetson-stage4.sh's --board picks an Orin SKU. Only
# genuinely board-DIFFERENT values (defconfig, DTB prefix, CPU tuning, a few
# RP1-vs-BCM2711 hardware Kconfig lines, the serial console device, the
# rpi-eeprom USE flag) are gated on --board; everything else — the desktop
# role (Phase 3), --encrypt-root LUKS2 (Phase 2b), the mesh/provisioning
# plumbing — is shared, board-agnostic machinery reused as-is.
#
# --board rpi3 (Phase 8) is MORE architecturally different than Pi 4 was from
# Pi 5: no flashable EEPROM at all (boots via bootcode.bin+start.elf read
# straight off the FAT boot partition by the GPU boot ROM — see the
# dev-embedded/rpi-eeprom exclusion below), no PCIe/xHCI/NVMe at all (USB +
# USB-attached Ethernet ride the SoC's Synopsys DWC2 controller instead — see
# specs-rpi5/kernel/bcm2837-pi3.config), and VideoCore IV instead of VI/VII
# (same vc4/v3d DRM driver pair as Pi 4/5, but needs an explicit
# dtoverlay=vc4-kms-v3d — see config.txt.tmpl's VC4_OVERLAY_LINE). Only 1GB of
# RAM is not enough headroom for this repo's hardened SELinux/containerd/
# kubelet k8s stack, so --board rpi3 is DESKTOP-ONLY: it hard-errors on every
# --role except desktop (see the BOARD-gate check right after role validation
# below) instead of silently building a Pi 3 k8s node that fails mysteriously
# at runtime from OOM.
#
# Run as root (sudo): the cross-emerge merges into the sysroot's vdb and writes
# the host emerge log/cache, so real root is required (fakeroot is NOT enough).
# The bundled install.sh (inside the ISO) also requires root on the target.
set -euo pipefail

# Mirrors the x86 host builder's split: SPECS_DIR holds the aarch64/RPi5-specific
# specs (portage, boot, kernel, installer, fstab), SHARED_SPECS holds the
# arch-agnostic specs shared with the x86 build (etc/, cluster/, usr/).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SPECS_DIR="${SCRIPT_DIR}/specs-rpi5"     # aarch64/RPi5-specific specs
SHARED_SPECS="${SCRIPT_DIR}/specs"       # arch-agnostic specs (etc/, cluster/, usr/)

# Supply-chain download verification (OWASP). Shared helper so the stage3 seed,
# headscale, and tailscale fetches are GPG/checksum-verified by ONE audited
# implementation instead of trusting a bare `curl`. See scripts/_download-lib.sh.
# shellcheck source=scripts/_download-lib.sh
source "${SCRIPT_DIR}/scripts/_download-lib.sh"
# shellcheck source=scripts/_node-network-lib.sh
source "${SCRIPT_DIR}/scripts/_node-network-lib.sh"
# Shared /etc/shadow password-KDF helper (ph_crypt_hash): yescrypt ($y$) where
# the build host's libcrypt provably supports it, SHA-512 crypt ($6$) fallback.
# shellcheck source=scripts/_passhash-lib.sh
source "${SCRIPT_DIR}/scripts/_passhash-lib.sh"
# shellcheck source=scripts/_domain-idp-lib.sh
source "${SCRIPT_DIR}/scripts/_domain-idp-lib.sh"
# shellcheck source=scripts/_tor-domains-lib.sh
source "${SCRIPT_DIR}/scripts/_tor-domains-lib.sh"
# shellcheck source=scripts/_domain-favicon-lib.sh
source "${SCRIPT_DIR}/scripts/_domain-favicon-lib.sh"
# shellcheck source=scripts/_home-domain-lib.sh
source "${SCRIPT_DIR}/scripts/_home-domain-lib.sh"
# shellcheck source=scripts/_page-editors-lib.sh
source "${SCRIPT_DIR}/scripts/_page-editors-lib.sh"
# shellcheck source=scripts/_trust-ca-lib.sh
source "${SCRIPT_DIR}/scripts/_trust-ca-lib.sh"
# shellcheck source=scripts/_domain-golive-lib.sh
source "${SCRIPT_DIR}/scripts/_domain-golive-lib.sh"
# Greeter SSO login path (desktop_sso_bake / desktop_sso_verify): the same
# /etc/pam.d/lightdm stack and helper every desktop image bakes. See
# scripts/_desktop-sso-lib.sh and docs/DESKTOP-LOGIN-SSO.md.
# shellcheck source=scripts/_desktop-sso-lib.sh
source "${SCRIPT_DIR}/scripts/_desktop-sso-lib.sh"
# THE role vocabulary (scripts/_roles-lib.sh) — the SAME declaration the x86, jetson
# and Studio channels read. rpi5 already spelled the node roles long; what it gains
# here is accepting `be`/`fe` (the Studio persisted `be/rpi5` and `fe/rpi5` entry ids,
# so an old worklist only replays if this builder tolerates the short spelling).
# shellcheck source=scripts/_roles-lib.sh
source "${SCRIPT_DIR}/scripts/_roles-lib.sh"

# Cross-dracut helper: qemu-aarch64 binfmt registration + the availability
# predicate the --encrypt-root fail-fast preflight and build_disk_initramfs()'s
# Strategy 1 (qemu-chroot) rely on. Shared so rpi5/frite/opi5/opi-zero2/jetson do
# not drift on the load-bearing bit. See scripts/_dracut-cross-lib.sh.
# Host-safety guard: the container predicate gating every HOST-mutating step
# (the /etc/portage seeds + the host emerge below, and _dracut-cross-lib.sh's
# kernel-global binfmt registration). Fail-safe: an unproven runtime is treated
# as the operator's real machine and nothing is written. See
# scripts/_host-guard-lib.sh.
# shellcheck source=scripts/_host-guard-lib.sh
source "${SCRIPT_DIR}/scripts/_host-guard-lib.sh"
# Per-board binpkg-pool fingerprint guard (shared-binpkg track): the load-bearing
# SIGILL safety net — REFUSES --usepkg reuse of a pool whose (CHOST + exact
# CFLAGS/-mcpu + profile) fingerprint != this build's. rpi5/rpi4/rpi3 share this
# builder + CHOST but differ in -mcpu, and portage's --binpkg-respect-use ignores CFLAGS.
# shellcheck source=scripts/_binpkg-pool-lib.sh
source "${SCRIPT_DIR}/scripts/_binpkg-pool-lib.sh"
# Shared build-asset root (stage3 seed cache + fleet distfiles + per-BOARD binpkg
# pool) and its flock discipline — the ONE resolver every builder uses, so the path
# logic is not duplicated across ten scripts. See scripts/_shared-assets-lib.sh and
# docs/SHARED-BINPKG.md.
# shellcheck source=scripts/_shared-assets-lib.sh
source "${SCRIPT_DIR}/scripts/_shared-assets-lib.sh"
# Mounts left under the build system by a crashed run are listed and refused
# before rm -rf can go through them (#659). This builder shares only THAT part
# of the resume library with the x86 builder: its static-library restore and
# link test do not apply here, because the aarch64 cross-compiler links
# against its own built-in sysroot (/usr/aarch64-unknown-linux-gnu, measured
# with `aarch64-unknown-linux-gnu-gcc -print-sysroot` on the host and in the
# builder image), never against ${SYSROOT}, whose stripped *.a files are
# therefore never on the link path; and its image is filled from a tarball
# packed by hmr_pack_owner_args, which forces every owner to root on a sysroot
# that is not root-owned at its top and maps every uid/gid the target does not
# define to root otherwise, so a user-owned sysroot cannot leak into it.
# shellcheck source=scripts/_builder-resume-lib.sh
source "${SCRIPT_DIR}/scripts/_builder-resume-lib.sh"
# Signed-kernel artifact cache (G4): a cross-compiled kernel + module tree + DTBs is
# reusable across images of the SAME board when board + kernel version + kernel config
# + SIGNING KEY FINGERPRINT all match. See scripts/_kernel-cache-lib.sh.
# shellcheck source=scripts/_kernel-cache-lib.sh
source "${SCRIPT_DIR}/scripts/_kernel-cache-lib.sh"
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
# shellcheck source=scripts/_dracut-cross-lib.sh
source "${SCRIPT_DIR}/scripts/_dracut-cross-lib.sh"
# Requested-atom completeness gate (cross-build twin of build-x86-host-stage4.sh's
# in-chroot gate, PR #461/#465): after the --keep-going payload emerge, every
# requested atom must be in the TARGET sysroot's vdb or the build fails listing
# the gaps — the binary probe below it misses anything without a probed binary
# (session 20260719-103006-a775c2 shipped three rpi5 images with firewalld
# skipped and a dangling 'firewall' runlevel service; see the lib header).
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
# OPTIONAL-SERVICE gate: gate_optional_services() + every _opt_* helper/renderer
# (prune, ConfigMap + 13a ApplicationSet install flags, OptionalService CR seed,
# the anubis ENV decision and the public-ingress PoW reroute). ONE definition
# shared with build-x86-host-stage4.sh — they were separate copies until
# 2026-08-26 and three divergences shipped in x86 images (missing 13a flag
# render, no anubis handling at all, dependsOn guard running BEFORE
# EXCLUDE_SERVICES). See the lib header for the observed symptoms.
# shellcheck source=scripts/_optional-services-lib.sh
source "${SCRIPT_DIR}/scripts/_optional-services-lib.sh"
# The ENV=prod clean-up of the baked cluster tree (test-harness prune, :dev pin,
# static prod-hygiene self-check), shared with build-x86-host-stage4.sh.
# shellcheck source=scripts/_prod-gate-lib.sh
source "${SCRIPT_DIR}/scripts/_prod-gate-lib.sh"
# Cluster NODE plumbing shared with the Orange Pi node builders: here only the
# headscale-host rule (pki/omnibus/generic) and the k8s topology word, so the two
# builders cannot disagree about which roles run the mesh control server.
# shellcheck source=scripts/_node-role-lib.sh
source "${SCRIPT_DIR}/scripts/_node-role-lib.sh"

WORK_DIR=""
# Per-BOARD build subdirectory under WORK_DIR. The heavy, ARCH-SPECIFIC build
# tree (sysroot, ISO staging, distfiles, pkgdir, seed/binary downloads) lives
# under WORK_DIR/${BUILD_SUBDIR} so the aarch64 (Pi) and amd64 (x86) builds NEVER
# share a sysroot when they run against the same WORK_DIR (e.g. build-all-roles).
#
# CRITICAL — the default is PER-BOARD, not per-arch (SIGILL safety): this ONE
# builder builds rpi5/rpi4/rpi3, all CHOST=aarch64-unknown-linux-gnu but DIFFERENT
# -mcpu (cortex-a76 / -a72 / -a53). cortex-a76 is ARMv8.2-A (LSE atomics, dotprod);
# a53/a72 are ARMv8.0-A. A binpkg (--usepkg) or object tuned for a76 SIGILLs when
# run on an a53/a72. portage's --binpkg-respect-use checks USE ONLY, never
# -mcpu/CFLAGS, so the ONLY guard against cross-board binpkg reuse is keeping each
# board's pkgdir in its OWN directory. The default subdir is therefore
# snap-build-pi5 / -pi4 / -pi3, resolved from --board AFTER arg-parse (see the
# per-board resolution just after select_board), NOT a single shared snap-build-pi5.
# Override with --build-subdir NAME or BUILD_SUBDIR=NAME in the env (an explicit
# override — e.g. a worklist wl-<id> — always wins over the per-board default).
# The finished PRODUCTS (.img/.iso/.fs.tar.xz/stage4/keys-*) still land in WORK_DIR.
BUILD_SUBDIR="${BUILD_SUBDIR:-}"   # empty sentinel ⇒ per-board default resolved after --board (SIGILL isolation); env/--build-subdir override wins
DISTDIR_SRC="${SNAP_DISTDIR_SRC:-}"   # --distdir DIR / SNAP_DISTDIR_SRC env: shared READ-ONLY distfiles cache (arch-independent sources → safe fleet-wide). Empty = private per-build DISTDIR only.
# --shared-assets DIR / --no-shared-assets (env: HUGMESH_SHARED_ASSETS): the fleet's
# SHARED build-asset root — stage3 seed cache, distfiles, and the per-BOARD binpkg
# pool. Empty ⇒ "${WORK_DIR}/shared", which the Makefile's `-v $(WORK_DIR):/out`
# docker mount already covers (no new mount). --no-shared-assets restores the legacy
# per-BUILD_ROOT seed/distfiles/pkgdir paths byte-for-byte.
SHARED_ASSETS_DIR="${HUGMESH_SHARED_ASSETS:-}"
SHARED_ASSETS_ENABLED=true
# --no-kernel-cache (env: HUGMESH_KERNEL_CACHE=off): opt out of the signed-kernel
# artifact cache under <shared-root>/kernel. Build-phase escape hatch, same class as
# --no-shared-assets. See scripts/_kernel-cache-lib.sh.
KERNEL_CACHE_ENABLED=true
PACKAGES_ONLY=false   # --packages-only: prebuild the per-board binpkg pool then exit BEFORE image assembly (kernel/img/iso/tar). Host/CI build-phase flag, NOT a Studio ImageConfig field.
# --allow-missing-packages : accept a KNOWINGLY degraded image. The payload emerge
# runs --keep-going so one unbuildable optional package can't throw away hours of
# work; the requested-atom completeness gate after it then FAILS the build when any
# requested atom did not actually install (before this gate, such a build emitted
# artifacts silently missing packages — session 20260719-103006-a775c2 shipped
# pki/be/fe rpi5 images with NO firewall). Escape hatch only — never a Studio
# field. NB: it can NOT bypass the kernel tier (a kernel-less image is unbootable,
# not degraded; --skip-kernel is the only sanctioned kernel opt-out).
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
# ── BOARD TABLE (--board rpi5 [DEFAULT] | rpi4 | rpi3 [desktop-only]) ──────
# Selected by --board. Fills the GCC CPU + kernel defconfig + DTB prefix + boot
# kernel-image filename. Mirrors build-jetson-stage4.sh's JETSON_BOARD/
# select_board() pattern: RPI_CPU/RPI_DEFCONFIG/RPI_DTB_PREFIX/RPI_KERNEL_IMG
# start EMPTY here and are filled by select_board() (called right after arg
# parsing) ONLY when the operator did NOT already set them explicitly via
# -c/-d/--dtb-prefix/--kernel-img — an explicit override always wins, board or
# no board. rpi5 stays the DEFAULT so every existing invocation (no --board
# flag at all) resolves to EXACTLY the same values as before this axis existed.
BOARD="rpi5"                              # rpi5 (DEFAULT, BCM2712/Cortex-A76) | rpi4 (BCM2711/Cortex-A72) | rpi3 (BCM2837/Cortex-A53, desktop-only)
BOARD_DESC=""                             # derived by select_board() (--print-plan/banner display only)
RPI_CPU=""
RPI_DEFCONFIG=""
RPI_DTB_PREFIX=""
RPI_KERNEL_IMG=""
JOBS="$(nproc)"
SKIP_KERNEL=false
RPI_KVER=""              # captured from `make kernelrelease` in the kernel phase
SKIP_ISO=false
SKIP_CLEAN=false
RESUME=false

# Output artifact: the raw partitioned .img is the ONLY default Pi artifact — it
# is the Pi's bootable, read-write, run-off-USB live system (RPi firmware boots
# the FAT partition; a Pi cannot boot a 9660 ISO, and there is no installer for
# the Pi). The installer ISO remains available as an opt-in transport via --iso.
BUILD_IMG=true          # produce the flashable raw .img (the Pi live USB)
BUILD_ISO=false         # no installer/ISO by default for the Pi (--iso to force)
BUILD_TAR=true          # also emit the mounted-filesystem tarball (.fs.tar.xz)
ROOT_MiB=9216           # ext4 root partition size in the .img (growroot expands it on first boot)
IMG_SIZE_SET=false      # true once --img-size is given (omnibus raises the default only when it was not)
RAM_GB=""               # --ram-gb N : GB of RAM on the board to be flashed (REQUIRED for --role omnibus)
GROW_POLICY="fill"      # first-boot grow policy baked into /etc/growfs.conf: fill|none|<size> (see growroot)
SD_ONLY=false           # use literal /dev/mmcblk0p2 instead of PARTUUID/LABEL identity
COMPRESS_IMG=false      # xz-compress the finished .img (preset: COMPRESS_LEVEL)
COMPRESS_LEVEL=9        # xz preset --compress uses (0-9); --compress-level N
EXTRA_PACKAGES=""
PACKAGES_ADD=""          # --packages-add : atoms to add on top of the derived set
PACKAGES_DROP=""         # --packages-drop: default-set atoms to remove (mandatory floor honored)
TIMEZONE="UTC"
HOSTNAME=""
ROLE="generic"          # generic | pki | backend | frontend | omnibus | desktop  (unchanged;
                        # be/fe are accepted aliases — see scripts/_roles-lib.sh)
DESKTOP="none"          # derived: 'light' for --role desktop, else none (--print-plan/banner display only)
CLUSTER_DOMAIN="hugmesh.net"
CLUSTER_DOMAIN_SET=false   # true once --cluster-domain is given (an explicit value is never re-derived)
# Orchestration superdomain (WS-SUPER-B): the mesh control plane's MagicDNS suffix every
# node joins. "" = builder default (legacy byte-identical). The Studio emits --superdomain
# <effective> only for MESH builds; permanently internal, never the go-live apex.
SUPERDOMAIN=""
BRAND="hugmesh"                  # name slug (namespaces, gateways, hostnames)
BRAND_TITLE="HugMesh Systems"    # human-readable title
ORG="hugmesh"            # GitHub org / image namespace
# Games portal domain. DEFAULT = SUBDOMAIN of the primary (games.<CLUSTER_DOMAIN>)
# until the real .games TLD is obtained; flip with GAMES_DOMAIN=<brand>.games. The
# default literal composes with rebrand_sysroot (hugmesh.net->CLUSTER_DOMAIN).
# Drives the games host + OIDC issuer/redirects via parameterize_games_domain().
GAMES_DOMAIN="games.hugmesh.net"
# ── DEFAULT-INCLUSION POLICY (user 2026-06-17) ───────────────────────
# USER_LEVEL_SERVICES is the SINGLE source-of-truth set of user-level OPTIONAL
# slugs (matches specs/cluster/optional-services.yaml; excludes the non-user-level
# infra slugs egress-vpn / tor / workloadConsole / anubis). It is what
# OPTIONAL_SERVICES=all / --all-services expands to.
USER_LEVEL_SERVICES="akkoma tuwunel phpbb games owncast tube character-studio character-forge home"
# OPTIONAL services selected on this image (subset of USER_LEVEL_SERVICES).
#   DEFAULT-ON  (the built-in default when NO selection is given): akkoma tuwunel phpbb.
#   DEFAULT-OFF (must be specifically added): games owncast tube (and any future
#               user-level service) — pruned unless explicitly selected.
# FULL-SET sentinel: OPTIONAL_SERVICES=all (or --all-services) expands to EVERY
# user-level slug (USER_LEVEL_SERVICES) just before EXCLUDE_SERVICES subtracts, so
# `all` + EXCLUDE_SERVICES="games" still drops games. GAMES IS OPT-IN / OFF BY
# DEFAULT — the games subdomain (games.<CLUSTER_DOMAIN>) + casdoor-games + games
# app-store are baked only when games is explicitly selected (--enable-games /
# ENABLE_GAMES=true, by listing 'games' in --optional-services, or via 'all').
# brand.conf narrows; --optional-services overrides both (built-in < brand.conf <
# flag). Unselected slugs are pruned by gate_optional_services.
OPTIONAL_SERVICES="${OPTIONAL_SERVICES:-akkoma tuwunel phpbb}"
# EXCLUDE_SERVICES — the SUBTRACTIVE build-time exclusion knob (brand.conf /
# --exclude-services). Any user-level slug listed here is REMOVED from the final
# selection AFTER all positive sources (built-in default, brand.conf
# OPTIONAL_SERVICES, --optional-services, the games opt-in) are resolved, so it is
# pruned from the baked tree by gate_optional_services no matter how it got
# selected. This is the one knob that can turn OFF an on-by-default service
# (akkoma/tuwunel/phpbb) without having to re-enumerate the whole positive list.
# Example (brand.conf): EXCLUDE_SERVICES="phpbb tuwunel"  (forum-less + Matrix-less).
# Equivalent to listing the slug as a "-<slug>"/"no-<slug>" negative token in
# OPTIONAL_SERVICES; EXCLUDE_SERVICES is just the readable, dedicated list form.
EXCLUDE_SERVICES="${EXCLUDE_SERVICES:-}"
# MANAGED_SERVICES — the MANAGED BACKING SERVICES selection (brand.conf / env), a
# WHITESPACE-separated list of `id=endpoint` tokens (commas are literal — a kafka
# endpoint is a comma-list of brokers) (e.g. "kafka=msk-broker:9098
# postgres-admin-bff=my.rds.amazonaws.com:5432"). Each id names a backing service
# (see specs/cluster/backing-services.yaml) whose in-mesh workload is pruned and
# whose consumer endpoint is repointed at <endpoint> by gate_backing_services().
# EMPTY (default) = SELF-HOSTED, byte-identical mainline (the #1 invariant). CLI
# --managed-service id=endpoint APPENDS to this. Tier-3 (docs-only) ids are
# fail-closed refused; creds are operator-supplied via gen-cluster-secrets, never
# argv/git. See docs/MANAGED-SERVICES.md.
MANAGED_SERVICES="${MANAGED_SERVICES:-}"
# Games opt-in toggle. --enable-games / ENABLE_GAMES=true folds 'games' into
# OPTIONAL_SERVICES (post-arg-parse, idempotent), baking the games subdomain.
ENABLE_GAMES="${ENABLE_GAMES:-false}"
# ── Build ENV selector (BAKED into the image) ──────────────────────
# test (DEFAULT, local-first/safe): LAN-only — cluster wildcard DNS ON, the
#   go-live cloudflared/external-dns/ACME app is PRUNED from the baked apps/,
#   OAuth/SMTP/Cloudflare optional/absent. Internal cluster-CA TLS only.
# prod: bakes the REAL public domain — public DNS / Cloudflare, ACME ALLOWED on
#   top of the internal CA, OAuth/SMTP/Cloudflare from the keys USB. A LOUD
#   announced banner prints before the build because it bakes the real domain.
ENV="test"
# ── Release-state selector (BAKED into the image, gates gate_env_apps()/
# bake_host_firewall() ingress+firewall posture) ────────────────────
# internal (DEFAULT, safe): public ingress-nginx pruned, gateways forced to
#   the nginx-internal class, tier-ingress NetworkPolicy admits only
#   ingress-nginx-internal, host nftables firewall drops inbound 80/443 from
#   outside the tailnet unless /etc/hugmesh/go-live exists.
# public: the above restrictions are lifted (rebuild-time go-live).
RELEASE_STATE="internal"
# Pinned first-party release tag for ENV=prod: gate_env_apps replaces every
# floating `:dev` first-party image tag in the baked tree with it, so the static
# prod-hygiene gate finds none. Same flag as build-x86-host-stage4.sh, and no
# default: an ENV=prod build must name one (#530).
RELEASE_TAG="${RELEASE_TAG:-}"
CONFIG_FILE=""                      # optional drop-in brand profile (sourced)
DEFAULT_USER="pi"
# NO baked default password. Real creds come from the KEYS USB ($6$ hashes in
# users.json via keys-provision). On a keyless boot the first-boot finaliser
# (specs/etc/local.d/01-firstboot.start.tmpl) mints a RANDOM one-time password
# and locks root — see the OWASP "default creds baked into image" fix.
#
# ── Standalone posture (mirrors build-x86-host-stage4.sh) ──────────
# --standalone composes onto --role desktop (the only client role): no mesh, a
# normal local user logs in with a password set at build time instead of the
# KEYS-USB-provisioned account. Every OTHER --role (generic/pki/backend/
# frontend) is a k8s cluster node, so --standalone hard-errors on those.
STANDALONE=false        # --standalone : local user, no mesh, LUKS2-encrypted root
LOCAL_USER=""           # --local-user NAME : the standalone local login account
LOCAL_USER_PASS=""      # --local-pass PASS : plaintext; hashed at build, never baked raw
LOCAL_PASS_FILE=""      # --local-pass-file FILE : the same password read from a file (keeps it off argv)
LOCAL_ADMIN=false       # --local-admin : the local login account is an administrator (sudo); without it, it is not, on ANY image
ROLE_CLIENT=false       # true for --role desktop; false for the k8s cluster-node roles
# ── LUKS2 root encryption — independently triggerable from --standalone,
# same as build-x86-host-stage4.sh/build-frite-stage4.sh: encrypts the ROOT of
# whatever --role is being built today (generic/pki/backend/frontend/desktop).
# Install-time only (parted+luksFormat+ mkfs+extract, see
# specs-rpi5/installer/install.sh) — the DEFAULT .img stays
# plaintext (it is written directly by build_img(), no install step), so
# --encrypt-root forces the installer ISO (--iso) which DOES encrypt.
ENCRYPT_ROOT=false      # --encrypt-root : LUKS2-encrypt the root partition (installer path only)
LUKS_PASS=""            # --luks-pass PASS : plaintext; never baked, seeded into the ISO 0600 if given
LUKS_PASS_FILE=""      # --luks-pass-file FILE : the same passphrase read from a file (keeps it off argv)
PCIE_GEN3=false
# ── Radio attack surface (DISABLED BY DEFAULT — hardened posture) ───
# WiFi + Bluetooth are OFF by default to shrink the attack surface: at first boot
# rfkill blocks both radios, their kernel modules are blacklisted, and no wifi/
# bluetooth service is enabled. ETHERNET + the Tailscale tailnet are UNAFFECTED.
# Re-enable per build with ENABLE_WIFI=true / ENABLE_BLUETOOTH=true (env/brand.conf)
# or --enable-wifi / --enable-bluetooth. Precedence: built-in (false) < brand.conf
# < CLI flag. (On the Pi 5 the onboard radio is the brcmfmac/Cypress chip.)
ENABLE_WIFI="${ENABLE_WIFI:-auto}"   # auto = ON for a desktop (person-device) image, OFF for every other role; true/false force it (brand.conf / Studio lock)
ENABLE_BLUETOOTH="${ENABLE_BLUETOOTH:-false}"
# Root SSH login DISABLED by default (hardened); opt back in with --permit-root-login.
PERMIT_ROOT_LOGIN="${PERMIT_ROOT_LOGIN:-no}"
# ── Mesh-node identity provider (I6; docs/IDENTITY-PROVIDERS.md) ─────────────
# casdoor (the NATIVE DEFAULT) changes NOTHING — every sysroot byte is identical
# to before the axis existed. --idp entra|aws|oidc (+ --idp-issuer/--idp-client-id
# [--idp-jwks]) switches token VALIDATION to an external OIDC provider: idp.conf
# bake + post-rebrand issuer/JWKS rewrite + Casdoor-app gating + README-IDP.md
# (mirrors build-x86-host-stage4.sh byte-for-byte).
IDP="${IDP:-casdoor}"
IDP_ISSUER="${IDP_ISSUER:-}"
IDP_CLIENT_ID="${IDP_CLIENT_ID:-}"
IDP_JWKS="${IDP_JWKS:-}"
# ── Mesh secrets store (issue #224) ───────────────────────────────────────────
# "" (the DEFAULT) changes NOTHING — offline/USB-only secret delivery, every
# sysroot byte identical to before the axis existed. --vault-addr https://… bakes
# /etc/hugmesh/vault.conf (address + the DERIVED KV mount and base path: PUBLIC
# connection facts, never a token) on cluster-NODE roles so keys-provision's
# provision_vault() seeds the External Secrets Operator from it at first boot even
# when the KEYS manifest carries no .vault block. The same VAULT_ADDR a brand.conf
# hands scripts/gen-cluster-secrets.sh seeds this one (CLI wins), so one profile
# drives both the secret push and the image. The token/unseal key ride the KEYS
# stick (vault/token, vault/unseal-key) — custody material is never baked.
VAULT_ADDR="${VAULT_ADDR:-}"
# The EXTERNAL address (issue #335): the SAME Vault reached from outside the mesh.
# "" (the DEFAULT) writes no line at all, so a pre-#335 vault.conf is byte-identical.
# RECORDED, NOT YET READ: keys-provision seeds from VAULT_ADDR and has no reader for
# this key — it is baked for operators and out-of-cluster tooling, and the Studio's
# tooltip says exactly that rather than implying it changes what the node does.
VAULT_EXTERNAL_ADDR="${VAULT_EXTERNAL_ADDR:-}"
# The KV mount and the base path are DESIGN-FIXED, not knobs (issue #285; decision 22
# on #347, operator 2026-09-16 "A: drop both controls"). NEITHER IS BRAND-DERIVED ON
# THE READER SIDE, which is why there is nothing to configure:
#   * the MOUNT is pinned by the shipped ClusterSecretStore — specs/cluster/manifests/
#     external-secrets/secretstore.yaml `path: "secret"` at the in-cluster
#     vault.vault.svc server — which apps/04-external-secrets-config.yaml serves with
#     automated { prune: true, selfHeal: true }, so it is re-applied FROM GIT on every
#     reconcile and no sysroot edit or kubectl patch survives;
#   * the KEY PREFIX the cluster reads is the LITERAL "hugmesh/<service>". All 143
#     remoteRef keys under specs/cluster spell it out and NOTHING templates the brand
#     into them (measured 2026-09-16:
#     grep -rhao "key: *[A-Za-z0-9_.-]*/" specs/cluster --include="*.yaml" | sort -u
#     -> "key: hugmesh/" only). So the read prefix is fixed too.
#   * the base path we BAKE is the brand slug, because that is the WRITER side —
#     BASE="${BRAND:-hugmesh}" in scripts/gen-cluster-secrets.sh is what the writer
#     writes under. For a brand other than "hugmesh" the writer and the reader
#     therefore DISAGREE: the generator writes secret/<brand>/... and ESO still reads
#     secret/hugmesh/... . That gap PRE-DATES #285, which only removed two controls
#     that changed nothing; closing it (re-point the ~143 remoteRefs, or template the
#     brand into them) is its own call and is not made here.
# --vault-kv-mount / --vault-base-path used to exist here: validated, baked into
# /etc/hugmesh/vault.conf and logged at first boot, and read by NOTHING. They are
# gone. The two lines are still WRITTEN to vault.conf so keys-provision's
# provision_vault() log stays truthful for any brand, but they are now derived facts,
# not operator input. Making the mount real would mean stamping a kustomize patch into
# the payload's apps/04-external-secrets-config.yaml (issue #285 option B).
VAULT_KV_MOUNT_FIXED="secret"
SEED_STAGE3_URL="https://distfiles.gentoo.org/releases/arm64/autobuilds/latest-stage3-arm64-openrc.txt"

# Mesh VPN (installed as upstream static arm64 binaries, not emerged)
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

RED='\033[0;31m'
GREEN='\033[0;32m'
CYAN='\033[0;36m'
YELLOW='\033[0;33m'
BOLD='\033[1m'
RESET='\033[0m'

banner() { echo -e "\n${CYAN}${BOLD}==> $1${RESET}"; }
info()   { echo -e "${GREEN}    $1${RESET}"; }
warn()   { echo -e "${YELLOW}    WARNING: $1${RESET}"; }
err()    { echo -e "${RED}    ERROR: $1${RESET}" >&2; }

usage() {
cat <<'MANEOF'
NAME
    build-rpi5-stage4.sh - Build a hardened Gentoo aarch64 stage4 ISO
    with Kubernetes for a Raspberry Pi Foundation board (--board rpi5
    [DEFAULT] | rpi4 | rpi3 [desktop-only]), using a crossdev toolchain
    on an x86_64 host.

SYNOPSIS
    build-rpi5-stage4.sh [OPTIONS]

DESCRIPTION
    Cross-compiles a complete Gentoo Linux stage4 image targeting
    Raspberry Pi 5 (BCM2712 / Cortex-A76, the DEFAULT), Raspberry Pi 4
    (BCM2711 / Cortex-A72, --board rpi4), or Raspberry Pi 3 (BCM2837 /
    Cortex-A53, --board rpi3).  The resulting image ships with a
    hardened kernel, SELinux, auditing, and — on Pi 5/Pi 4 cluster-node
    roles — a full Kubernetes stack (containerd, kubelet, kubeadm,
    kubectl, CNI plugins).

    --board rpi3 is DESKTOP-ONLY (1GB RAM is not enough headroom for
    this repo's hardened SELinux/containerd/kubelet k8s stack on top of
    it): it must be combined with --role desktop, and hard-errors on
    every other --role (generic/pki/backend/frontend/omnibus).

    Run as root (sudo).  The cross-emerge merges into the sysroot's
    package database and writes the host emerge log/cache, so real root
    is required (fakeroot is not sufficient).  Most output files are
    written under the work directory.  The bundled install.sh inside the
    ISO also requires root on the machine that writes the image.

    Configuration lives in two spec trees next to this script, mirroring
    the x86 host builder's layout: specs-rpi5/ holds the aarch64/RPi5-
    specific specs and specs/ holds the arch-agnostic specs shared with
    the x86 build.  Edit them before building to customise the image
    without touching the build script itself.

    specs-rpi5/                     aarch64/RPi5-specific (this build only)
    ├── portage/                    Portage configuration
    │   ├── make.conf.tmpl              Main portage config (templated)
    │   ├── packages.list               Stage4 package list
    │   ├── profile/
    │   │   ├── parent                  Gentoo profile selection
    │   │   └── use.mask                Global USE mask
    │   ├── package.accept_keywords/
    │   │   ├── rpi                     RPi firmware keywords
    │   │   └── kubernetes              K8s stack keywords
    │   ├── package.use/
    │   │   ├── rpi5                    RPi USE flags (rpi-eeprom pi4|pi5 board-flipped;
    │   │   │                           EXCLUDED entirely for --board rpi3, no EEPROM at all)
    │   │   └── kubernetes              K8s USE flags
    │   ├── env/
    │   │   └── cross-go.conf.tmpl      Go cross-compile env (templated)
    │   └── package.env/
    │       └── kubernetes              Package-to-env mapping
    ├── boot/
    │   ├── config.txt.tmpl             RPi boot config (templated)
    │   └── cmdline.txt.tmpl            Kernel command line (templated: console UART)
    ├── etc/
    │   └── fstab                       Filesystem table (RPi /boot firmware)
    ├── kernel/
    │   ├── hardened-k8s.config         Universal base fragment (all 3 boards)
    │   ├── rp1-pi5.config              Additive: RP1-only hw (--board rpi5)
    │   ├── bcm2711-pi4.config          Additive: BCM2711-native hw (--board rpi4)
    │   ├── bcm2837-pi3.config          Additive: DWC2 USB/USB-Ethernet/BCM2835
    │   │                               GPIO-header hw (--board rpi3)
    │   └── desktop.config              Additive: --role desktop (all 3 boards)
    └── installer/
        └── install.sh                  SD/NVMe installer (ships in ISO)

    specs/                          arch-agnostic (shared with the x86 build)
    ├── etc/
    │   ├── modules-load.d/
    │   │   └── kubernetes.conf         K8s kernel modules
    │   ├── sysctl.d/
    │   │   ├── 10-hardened.conf        Hardened sysctl
    │   │   └── 99-kubernetes.conf      K8s sysctl
    │   ├── containerd/
    │   │   └── config.toml             containerd config
    │   ├── kubernetes/
    │   │   ├── kubeadm-config.yaml     kubeadm defaults
    │   │   └── kubelet-config.yaml     Hardened kubelet config
    │   ├── init.d/
    │   │   ├── containerd              OpenRC init script
    │   │   ├── kubelet                 OpenRC init script
    │   │   ├── headscale               OpenRC init script
    │   │   ├── tailscaled              OpenRC init script
    │   │   └── keys-provision          OpenRC first-boot service
    │   ├── headscale/
    │   │   └── config.yaml             Default headscale config
    │   ├── keys-provision/
    │   │   └── provision.sh            USB KEYS provisioning engine
    │   ├── ssh/sshd_config.d/
    │   │   └── hardened.conf           Hardened SSH config
    │   └── local.d/
    │       └── 01-firstboot.start.tmpl First-boot finaliser (templated)
    ├── usr/local/sbin/
    │   └── hugmesh-backup           etcd + PostgreSQL backup engine
    └── cluster/                    ArgoCD app-of-apps + GitOps payload

OPTIONS
  Directories
    -w, --work-dir DIR
        Base directory for the finished PRODUCTS (.img, .iso,
        .fs.tar.xz, stage4, keys-*).  Default: ./out (created under
        the current working directory; local + gitignored).

    --build-subdir NAME
        Per-BOARD subdirectory under --work-dir that holds the heavy,
        ARCH-SPECIFIC build tree (sysroot, ISO staging, distfiles,
        pkgdir, seed tarball, emerge caches).  Default: snap-build-pi5
        for --board rpi5, snap-build-pi4 for rpi4, snap-build-pi3 for
        rpi3 (also settable via BUILD_SUBDIR=NAME; an explicit value
        always wins over the per-board default).  This keeps the aarch64
        (Pi) and amd64 (x86) builds from ever sharing a sysroot when they
        run against the same --work-dir (e.g. build-all-roles.sh), AND —
        critically — keeps each Pi board's binpkg pool (pkgdir) separate:
        rpi5/rpi4/rpi3 share one CHOST but differ in -mcpu (cortex-a76 /
        -a72 / -a53), so a cortex-a76 binpkg reused (--usepkg) into an
        a53/a72 image would SIGILL at runtime.  portage's
        --binpkg-respect-use checks USE only, never -mcpu, so this
        directory split is the guard.

    -s, --specs-dir DIR
        Path to the aarch64/RPi5-specific specs directory.  Default:
        specs-rpi5/ next to this script.  Use this to point at a
        customised copy.  (The arch-agnostic specs/ tree is always read
        from next to this script.)

    --distdir DIR
    --shared-assets DIR ONE fleet-wide asset root: stage3 seed cache
                        (<DIR>/seed/<arch>), distfiles (<DIR>/distfiles) and the
                        per-BOARD binpkg pool (<DIR>/pkgdir/<board-key>). Default
                        <work-dir>/shared; env HUGMESH_SHARED_ASSETS. The cached seed
                        is RE-VERIFIED (signed DIGESTS) on every reuse.
    --no-shared-assets  opt out — private seed/distfiles/pkgdir under the build tree.
    --no-kernel-cache   opt out of the signed-kernel artifact cache
                        (<shared-root>/kernel): always recompile the kernel. Env:
                        HUGMESH_KERNEL_CACHE=off. Entries are keyed on board +
                        kernel version + config digest + the SIGNING KEY
                        FINGERPRINT, so a re-keyed fleet misses by design.
        Reuse a shared READ-ONLY distfiles (source-tarball) cache instead
        of re-downloading sources (also settable via SNAP_DISTDIR_SRC in
        the env).  distfiles are arch-independent, so ONE fleet-wide cache
        is safe across every board — no ABI/-mcpu risk (mirrors the x86
        builder's PORTAGE_RO_DISTDIRS reuse).  Exposed read-only: new
        fetches still land in this build's private BUILD_ROOT/distfiles,
        so the shared pool is never written.  A set-but-nonexistent path
        WARNs and is ignored (sources re-download).  Empty = private only.

  Toolchain
    -t, --target TUPLE
        Cross-compilation target triplet.
        Default: aarch64-unknown-linux-gnu

    -j, --jobs N
        Number of parallel make/emerge jobs.
        Default: $(nproc)  (all available cores)

  Board / CPU
    --board rpi5|rpi4|rpi3
        Selects the board table that derives --cpu/--defconfig/--dtb-prefix/
        --kernel-img (and the board-appropriate kernel Kconfig fragment +
        serial console) all at once. An explicit -c/-d/--dtb-prefix/
        --kernel-img still overrides whatever --board would have picked.
        Default: rpi5  (every invocation with no --board flag is 100%
        unaffected by this axis)
          rpi5  Raspberry Pi 5 (BCM2712, Cortex-A76) — the historical default.
          rpi4  Raspberry Pi 4 (BCM2711, Cortex-A72). No RP1 southbridge (its
                GPIO/I2C/SPI are native BCM2711 silicon instead — see
                specs-rpi5/kernel/bcm2711-pi4.config), no user-facing PCIe/NVMe
                on the standard Model B, VideoCore VI (shares the DRM_V3D/
                DRM_VC4 driver pair with Pi 5's VideoCore VII).
          rpi3  Raspberry Pi 3 (BCM2837, Cortex-A53, 1GB RAM). DESKTOP-ONLY —
                must be combined with --role desktop; hard-errors on every
                other role (1GB RAM is not enough headroom for this repo's
                hardened SELinux/containerd/kubelet k8s stack). No flashable
                EEPROM at all (boots via bootcode.bin+start.elf; dev-embedded/
                rpi-eeprom is excluded entirely, not just left unflashed — see
                specs-rpi5/kernel/bcm2837-pi3.config), no PCIe/xHCI/NVMe (USB +
                USB-attached Ethernet ride the SoC's Synopsys DWC2 controller
                instead), VideoCore IV (same DRM_V3D/DRM_VC4 driver pair as
                Pi 4/5, but needs an explicit dtoverlay=vc4-kms-v3d — HIGH
                UNCERTAINTY, not verified against real Pi 3 hardware in this
                sandbox; see bcm2837-pi3.config's header).

    -c, --cpu CPU
        GCC -mcpu / -mtune value.
        Default: derived from --board (cortex-a76 for rpi5, cortex-a72 for
                 rpi4, cortex-a53 for rpi3)
        Common values: cortex-a53 (RPi 3), cortex-a72 (RPi 4), cortex-a76 (RPi 5)

    -d, --defconfig NAME
        Kernel defconfig to use.
        Default: derived from --board (bcm2712_defconfig for rpi5,
                 bcm2711_defconfig for rpi4, bcmrpi3_defconfig for rpi3)
        Common values: bcmrpi3_defconfig (RPi 3),
                       bcm2711_defconfig (RPi 4)

    --dtb-prefix PREFIX
        Device-tree blob filename prefix.
        Default: derived from --board (bcm2712 for rpi5, bcm2711 for rpi4,
                 bcm2837 for rpi3)

    --kernel-img NAME
        Output kernel image filename for /boot.
        Default: derived from --board (kernel_2712.img for rpi5, kernel8.img
                 for rpi4/rpi3 — the standard 64-bit RPi kernel image name
                 shared by every 64-bit-capable board before Pi 5)

    --pcie-gen3
        Uncomment dtparam=pciex1_gen=3 in config.txt to force
        PCIe Gen 3 for NVMe.  Not all drives are stable at Gen 3;
        test yours first. Meaningful on --board rpi5 ONLY — the standard Pi 4
        Model B has no user-facing PCIe slot (a --board rpi4 build warns and
        ignores this flag) and Pi 3 (BCM2837) has no PCIe controller at all
        (a --board rpi3 build likewise warns and ignores this flag).

  Image
    -v, --version STRING
        Release version stamp used in filenames and the ISO volume ID.
        Default: 2026.0

  Artifacts
        By default the build produces a raw, partitioned, flashable .img
        (a FAT32 /boot + ext4 root, ready for `dd`/Imager).  The installer
        ISO is no longer built unless explicitly requested.

    --img
        Produce the raw .img.  This is the DEFAULT.

    --no-img
        Do not produce the .img (e.g. when you only want the ISO).

    --iso
        ALSO produce the bootable installer ISO (in addition to the .img).

    --both
        Produce both the .img and the installer ISO.

    --img-size MiB
        Size (in MiB) of the ext4 root partition baked into the .img. The
        .img is built COMPACT — only as large as this root plus the 512MiB
        boot partition and alignment — so it flashes fast and is NOT padded
        to the size of the target USB. growroot then expands the root to fill
        the medium (or the --grow cap) on first boot, so this only needs to
        fit the stage4 plus a little headroom. A stage4 that does not fit is
        not an error: the root is grown to the payload plus ~15%.
        Default: 9216 (omnibus: 20480)

    --grow fill|none|<size>
        First-boot grow policy baked into the image (/etc/growfs.conf, read
        by the growroot service). The LAST partition is the growable one.
          fill    (DEFAULT) expand the root to fill the WHOLE USB/SD/NVMe.
          none    do not grow — keep the compact flashed layout (use as
                  little of the medium as needed).
          <size>  cap the root filesystem at an absolute size, e.g. 16G,
                  12000M or 50% (percent of the device); the remaining tail
                  is left free for a separate data partition.
        Override per-device WITHOUT rebuilding: edit GROW= in growfs.conf on
        the FAT /boot partition, or add a growfs=<value> token to the kernel
        cmdline (cmdline.txt). Precedence: cmdline > /boot/growfs.conf >
        /etc/growfs.conf > built-in fill.
        Default: fill

    --sd-only
        Bake a fixed root=/dev/mmcblk0p2 (and device-path fstab) into the
        .img instead of resolving the root by PARTUUID/LABEL.  Use only for
        SD-card-only images; the PARTUUID default also boots from USB/NVMe.

    --compress
        xz-compress the finished .img (produces <img>.xz); the preset
        is --compress-level.

    --compress-level N
        xz preset 0-9 used by --compress (default 9). Lower is faster
        and larger; 9 is smallest and has the longest build tail.

    --seed-url URL
        URL to the latest-stage3 index file used to locate the seed
        tarball.
        Default: (Gentoo arm64 OpenRC autobuilds)

  System
    -r, --role ROLE
        Node role. One of: generic | pki | backend | frontend | omnibus |
        desktop. omnibus is ONE node running every cluster role (the
        control plane plus the backend and frontend tiers) — the same role
        x86 builds; it needs --ram-gb 16 (a 16 GB Pi 5) and is refused
        on --board rpi4 (8 GB at most) and --board rpi3. The old short x86 spellings are ACCEPTED here too,
        forever, and are normalized at parse time: be=backend, fe=frontend,
        full=omnibus. (One vocabulary across every platform —
        scripts/_roles-lib.sh.)
        Default: generic

    --ram-gb N
        GB of RAM on the board you will flash (Pi 4: 1/2/4/8, Pi 5:
        1/2/4/8/16). The image is the same for every RAM size, so the build
        cannot see it. REQUIRED for --role omnibus, which needs at least
        16 GB (the whole stack asks the scheduler for about 8.3 GiB before
        the OS, measured); optional for the others, refused below their
        floor when given: backend 8 GB (its tier alone asks for 4 GiB),
        pki 4 GB, frontend 4 GB. Ignored (with a warning) for --role desktop/generic.

    -H, --hostname NAME
        Target system hostname.
        Default: gentoo-<board>  (gentoo-rpi5 for --board rpi5 [DEFAULT],
                 gentoo-rpi4 for --board rpi4) — --role generic only; every
                 other --role defaults to <brand>-<role>. (--board rpi3 is
                 desktop-only, so its hostname always follows the
                 <brand>-<role> default; "gentoo-rpi3" is unreachable since
                 --role generic + --board rpi3 hard-errors before this default
                 is ever computed.)

    -T, --timezone ZONE
        Target system timezone (e.g. America/New_York).
        Default: UTC

    -u, --user NAME
        Default non-root user created on first boot.
        Default: pi

    --user-password PASS   (DEPRECATED, ignored)
    --root-password PASS   (DEPRECATED, ignored)
        No password is baked into the image. Real credentials come from the
        KEYS USB ($6$ hashes in users.json via keys-provision). On a keyless
        boot the first-boot finaliser mints a RANDOM one-time password for the
        default user (printed to the console) and LOCKS root. These flags are
        accepted but ignored so old call sites do not break.

  Packages
    -p, --extra-packages "PKG1 PKG2 ..."
        Space-separated list of additional Gentoo packages to
        cross-emerge into the stage4 image.  These are appended
        to specs-rpi5/portage/packages.list at build time.

  Mesh VPN (headscale + tailscale)
        Headscale (the self-hosted Tailscale control server) and the
        tailscale client are installed as upstream static aarch64
        binaries rather than emerged, so no overlay is required.

    --mesh-control-transport lan|lan+onion|onion
        How nodes reach the control plane on first boot. Default lan. A Tor
        transport bakes tor + the node-local control relay (OPT-IN fallback
        behind a stable control name; docs/MESH-CONTROL-OVER-TOR.md).
        (env/brand.conf: MESH_CONTROL_TRANSPORT)
    --wifi-ssid NAME / --wifi-psk-file FILE | --wifi-open / --wifi-hidden / --wifi-country CC
        Join this Wi-Fi (turns Wi-Fi on). The passphrase is read from a file (8-63
        characters), never the command line.
    --wifi-delivery bake|usb, --vpn-delivery bake|usb
        bake: the file goes into the image; usb: into --network-stage-dir, for the KEYS
        stick (network/). Both are supported per device.
    --vpn-conf-file FILE
        A WireGuard/OpenVPN config for THIS image only (default: no VPN).
    --discovery-methods mdns,addr,onion / --discovery-addr HOST[:PORT] / --discovery-onion NAME.onion
        How nodes find the PKI, in the order tried (default all three), always over
        TLS 1.3 against the mesh CA. --network-stage-dir DIR is where usb files go.
    --headscale-public-derp
        Also list Tailscale's public DERP map in the pki node's headscale.
        Default: OFF — the embedded relay only, so the mesh starts and relays
        offline (docs/HEADSCALE-DERP.md). env/brand.conf: HEADSCALE_PUBLIC_DERP=true

    --headscale-version VER
        Headscale release to install (from GitHub releases).
        Default: 0.23.0

    --tailscale-version VER
        Tailscale client release to install (from pkgs.tailscale.com).
        Default: 1.78.1

    --skip-tailscale
        Install headscale only; omit the tailscale client.

    --with-tailscale
        Keep the tailnet client on a --standalone desktop (which drops it
        by default), so the greeter SSO can reach an IdP over a tailnet.
        The image stays standalone: no mesh association, ungoverned.

    --with-sso | --no-sso | --skip-sso
        Greeter SSO sign-in (Casdoor/OIDC device flow) ON/OFF for --role desktop.
        Default ON; --standalone turns it off unless --with-sso. The local
        password login is always kept; with SSO off the greeter says so.

    --sso-issuer URL
        The IdP for the greeter SSO sign-in (https://HOST[/PATH]; default
        https://id.<domain>). Implies --with-sso. Changeable later by an
        admin: sso-greeter configure.

    --skip-mesh
        Do not install headscale or tailscale at all.

    --standalone
        Standalone posture: no mesh; a local user logs in with a build-time
        password instead of the KEYS-USB-provisioned account. Forces
        --encrypt-root (LUKS2-encrypted root via the installer ISO). Composes
        onto --role desktop (the only client role) — every OTHER --role
        (generic/pki/backend/frontend) is a k8s cluster node, so
        --standalone hard-errors on those.

    --local-user NAME
        The standalone local login account (default: --user).

    --local-pass PASS
        Plaintext; hashed at build (yescrypt, $6$ fallback), never baked raw. Omit
        it and a random one-time password is minted + printed once at first
        boot instead.
    --local-admin
        Make the local login account an administrator (sudo). Without it the
        account is NOT one on any image, and root stays locked.

    --encrypt-root
        LUKS2-encrypt the root partition (installer ISO path only; the
        default .img stays plaintext). Automatically forced on by
        --standalone.

    --luks-pass PASS
        Plaintext passphrase for the encrypted root; seeded 0600 into the ISO
        if given. Omit it and install.sh prompts interactively on the target
        (or the install host — see specs-rpi5/installer/install.sh's header).

    --enable-wifi
        Re-enable WiFi. DISABLED by default (rfkill block + blacklisted modules
        + no service); Ethernet + the tailnet are unaffected.
        (env/brand.conf: ENABLE_WIFI=true)

    --enable-bluetooth
        Re-enable Bluetooth. DISABLED by default (rfkill block + blacklisted
        modules + no bluetooth service). (env/brand.conf: ENABLE_BLUETOOTH=true)

    --enable-games
        Bake the HugMesh Game Studio optional service + games.<CLUSTER_DOMAIN>
        subdomain. OPT-IN; OFF by default. Equivalent to adding 'games' to
        --optional-services. (env/brand.conf: ENABLE_GAMES=true)

    --optional-services "<slugs>"
        The SUBSET of user-level OPTIONAL services to bake (allow-list). Choose from
        akkoma tuwunel phpbb games owncast tube character-studio character-forge home,
        or the literal "all" (every user-level slug). Unlisted slugs are pruned from the
        baked GitOps tree by gate_optional_services. Built-in DEFAULT (no selection
        given) is "akkoma tuwunel phpbb"; games/owncast/tube/character-studio/
        character-forge are DEFAULT-OFF (opt-in).
        (env/brand.conf: OPTIONAL_SERVICES; OPTIONAL_SERVICES=all = the full set)

    --all-services
        Bake EVERY user-level OPTIONAL service (akkoma tuwunel phpbb games owncast
        tube) — the FULL-SET shortcut, equivalent to --optional-services all.
        EXCLUDE_SERVICES still subtracts (e.g. --all-services with
        --exclude-services "games" bakes everything but games).
        NOTE: the INFRA-level slugs (egress-vpn, tor, workloadConsole,
        catalogFrontDoor, anubis) are NOT included by "all" — add them explicitly
        via OPTIONAL_SERVICES / brand.conf.

    Tor v3 onion (hidden) service — add the slug "tor" to OPTIONAL_SERVICES (or
        brand.conf) to bake the node-level Tor onion service: net-vpn/tor + a reconcile
        agent that exposes the in-cluster fe-gateway as a v3 .onion (INBOUND reach with
        no public IP / DDNS). The v3 onion keypair is minted + persisted OFF-GIT under
        /var/lib/tor/hugmesh-onion on first boot. DEFAULT-OFF; node-scoped (no effect
        on CLIENT roles). Exclude with --exclude-services tor.

    --with-edge-ai-tts / --no-edge-ai-tts
        Bake the edge-ai-tts voice-synthesis API (Piper TTS + an even-split viseme
        timeline for the VN voice feature, consumed by matrix-ui). CPU-only,
        self-contained — NO edge-ai dependency (unlike edge-ai-analysis), so it
        schedules with or without the GPU model server. Equivalent to adding
        'edge-ai-tts' to --optional-services. A SEPARATE container image
        (DEFAULT-OFF; keep off until it is built+pushed).

    --exclude-services "<slugs>"
        The SUBTRACTIVE build-time exclusion list: force-OFF these user-level slugs
        no matter how they were selected (default / brand.conf / --optional-services
        / --enable-games). Applied LAST. Each excluded slug's Application + manifests
        + gateway routes + route-access rows are pruned and its installed-services
        ConfigMap + 13a ApplicationSet flag is rendered "false" (graceful degrade).
        Example: --exclude-services "phpbb tuwunel". (env/brand.conf: EXCLUDE_SERVICES)

    --idp P
        Identity provider the baked services TRUST: casdoor (DEFAULT — the
        built-in IdP, zero change) | entra (Azure Entra ID) | aws (AWS Cognito) |
        oidc (any other OIDC provider). External mode bakes /etc/hugmesh/
        idp.conf, rewrites the baked tree's issuer/JWKS pins, gates the Casdoor
        apps out and drops README-IDP.md stating what does NOT work externally
        (native /bff/login, MFA stamping, roles/groups, signup-gate — see
        docs/IDENTITY-PROVIDERS.md). Fail-closed validation.

    --idp-issuer URL
        External OIDC issuer (https:// — REQUIRED unless --idp casdoor; must
        byte-match the token `iss` claim).

    --idp-client-id ID
        External OIDC client id (a PUBLIC identifier; REQUIRED unless --idp
        casdoor. Client SECRETS are never flags — they ride KEYS/Vault).

    --idp-jwks URL
        External JWKS override. Empty derives per provider: entra
        <issuer>/discovery/v2.0/keys, aws <issuer>/.well-known/jwks.json,
        oidc <issuer>/.well-known/jwks.

    --vault-addr URL
        HashiCorp Vault this mesh's nodes fetch cluster secrets from (https://).
        Bakes /etc/hugmesh/vault.conf (address, KV mount, base path — never a
        token) into cluster-NODE images so keys-provision seeds the External
        Secrets Operator from it at first boot when the KEYS manifest has no
        .vault block. Empty (DEFAULT) = offline/USB-only delivery, zero change;
        the desktop role warns + ignores it. The token/unseal key ride the KEYS
        stick, never the image. (env/brand.conf: VAULT_ADDR)
        WHERE the cluster reads is NOT configurable and there is no flag for it.
        The MOUNT is pinned in the shipped ClusterSecretStore (manifests/
        external-secrets/secretstore.yaml path "secret"), which ArgoCD self-heals
        from git; the KEY PREFIX the ExternalSecrets read is the LITERAL
        hugmesh/<service> (all 143 remoteRef keys under specs/cluster, none
        brand-templated). vault.conf still carries both lines as DERIVED facts for
        the first-boot log, with VAULT_BASE_PATH set to the --brand slug because
        that is the WRITER side (gen-cluster-secrets.sh writes secret/<brand>/...).
        For a non-hugmesh brand writer and reader therefore DISAGREE — a
        pre-existing gap #285 did not create and does not close.

    --vault-external-addr URL
        The SAME Vault reached from OUTSIDE the mesh (an operator laptop, a CI
        runner, a second site). Appends VAULT_EXTERNAL_ADDR to
        /etc/hugmesh/vault.conf beside the internal one. Needs --vault-addr and
        must differ from it. RECORDED ONLY: keys-provision seeds from
        --vault-addr and reads no such key. Empty (DEFAULT) writes no line.
        (env/brand.conf: VAULT_EXTERNAL_ADDR)

    --trust-ca FILE
        (repeatable) A PEM file of one or more CA certificates this image must
        trust. Copied to /usr/local/share/ca-certificates/hugmesh-trust-NN-
        <name>.crt and added to /etc/ssl/certs/ca-certificates.crt, so the image
        trusts it from first boot with or without a KEYS stick. Any role; the
        Studio emits it for desktop client builds (#588). A file holding a
        private key is refused.


  Phases
    --skip-kernel
        Skip kernel compilation.  Useful when iterating on userspace
        packages only.

    --allow-missing-packages
        Ship the image even if some requested packages failed to merge.
        The payload emerge uses --keep-going, and the completeness gate
        after it normally FAILS the build listing every atom that did not
        install — this downgrades that to a warning.  Cannot bypass the
        kernel check (a kernel-less image cannot boot; use --skip-kernel
        to deliberately build without one).  Use only when you have read
        the missing-atom list and accept a degraded image.

    --linux-firmware | --no-linux-firmware

        DESKTOP role: include sys-kernel/linux-firmware (Wi-Fi/Bluetooth/camera blobs). DEFAULT ON.

    --extra-drivers LIST

        DESKTOP role "Additional drivers": comma list of ids from scripts/_extra-drivers-lib.sh.

    --no-emerge-plan
        Skip the read-only --pretend plan preview emitted before the system
        and image emerges (the Studio's up-front resolved-package list).
        Saves one extra dependency resolution per planned section; the build
        itself is identical with or without it.

    --skip-iso
        Alias for --no-iso: do not build the installer ISO (the default).
        Retained for backwards compatibility; with the .img default this
        means "img only".

    --skip-clean
        Do not strip binaries or remove docs/headers from the
        sysroot.  Useful for development images.

    --resume
        Resume a previous build.  Skips seed tarball extraction if
        the sysroot is already populated and passes --update to
        cross-emerge.

  Build ENV (baked into the image)
    --env test|prod
        Select the build ENV, BAKED into the image at /etc/hugmesh/env.
        Default: test.
        test = LAN-only: the cluster wildcard-DNS app (09-lan-dns.yaml) is kept
               and authoritative; the go-live cloudflared/ACME app is pruned;
               OAuth/SMTP/Cloudflare optional/absent. Internal cluster-CA only.
        prod = bakes the REAL public domain: the cloudflared/external-dns/ACME
               go-live app is kept (creds from the keys USB) and the LAN wildcard
               DNS app is pruned. ACME is ADDITIVE to the internal cluster CA.
               Prints a LOUD announced banner before building.
               Also prunes the ENV=test e2e harness (apps/99-test-runner.yaml,
               manifests/test-runner), pins first-party :dev image tags to
               --release-tag, and fails the build if the static prod-hygiene
               check (scripts/validate-prod-hygiene.sh) finds anything left.
    --release-tag TAG
        The tag ENV=prod pins every floating first-party image to (baked :dev
        tags and the images the live cluster serves from git), e.g.
        0.5.0-beta.1; it must be a published tag. Letters, digits, . _ - only,
        and not dev/main/latest/beta. Required with --env prod: a missing or bad tag
        is refused before the build starts. No default.

  Per-domain identity provider (issue #47)
    --domain-idp DOMAIN=own|superdomain
        Repeatable. Which Casdoor serves DOMAIN's sign-in: own = a dedicated
        instance, superdomain = the mesh's (the default; bakes nothing). Only
        `own` is recorded, as DOMAIN=own in /etc/hugmesh/domain-idp. DOMAIN
        must be a lowercase DNS name and cannot be --cluster-domain. On a node
        role each own domain also becomes a casdoor-domains ApplicationSet
        element (its own Casdoor in <id>-pki); own:<id> sets the id, default =
        the name with '.' as '-'. See docs/DOMAIN-IDP.md.

  Per-domain tab icon (issue #1587)
    --domain-favicon DOMAIN=data:image/png;base64,...
        Repeatable. DOMAIN's browser tab icon (PNG, ICO, GIF or WebP, at most
        64 KiB), the Studio's stored shape. On a node role the admin service
        puts it on DOMAIN once, when DOMAIN is first registered. Without a
        cluster tree it does nothing.

  Per-domain Tor front door (issue #582)
    --tor-domain SLUG
        Repeatable. A Tor domain's onion key directory name: the domain with
        its dots as dashes, e.g. shop-example. With tor on a node role the slug
        is baked into /etc/hugmesh/tor/domains and the node mints that domain's
        own onion at first boot. Dropped with a warning otherwise.
    --tor-device SLUG
        Give this device an onion of its own, registered to the domain SLUG
        (#1642 part c; default for the mesh's brand). Its key is minted on the
        device at first boot and never leaves it. Needs tor on a node role.
  Page editors (issue #1609)
    --page-editors ORG/PAGES[,ORG/SETTINGS]
        The GitHub repositories the admin console's page and app settings
        editors open pull requests on. {domain} in PAGES is each domain, dots
        as dashes. No token rides it: put one in the admin-bff-contentedit-token
        secret. Without a cluster tree it does nothing.

  Home and building management for one domain (issue #1643)
    --home-domain DOMAIN
        The domain the building app belongs to; needs the home service
        (--optional-services home). On a node role the home BFF answers on
        DOMAIN's addresses only, until a superadmin picks another domain in the
        admin console. A desktop image drops it with a warning.

  Go live when ready (issue #1201)
    --domain-go-live DOMAIN=PROVIDER
        Repeatable. DOMAIN goes public on its own once the node has booted and
        the mesh's pods are ready (on the public-edge node only), through the
        go-live PROVIDER: cloudflare-tunnel | byo-domain | duckdns |
        tailscale-funnel | router-portforward. Baked as /etc/hugmesh/domain-go-live
        and acted on by hugmesh-go-live-at-ready. Provider API keys never go here:
        they ride the KEYS stick. Node roles only. See docs/GO-LIVE-WHEN-READY.md.

  General
    --print-plan
        Resolve + validate all flags, print the build plan (PLAN_KEY=VALUE
        lines) and exit 0 — no root, no writes, no network. Invalid
        role/flag combinations exit non-zero.

    -h, --help
        Show this help and exit.

EXAMPLES
    # Minimal invocation — build everything with defaults
    ./build-rpi5-stage4.sh

    # Specify a work directory on a fast NVMe scratch disk
    ./build-rpi5-stage4.sh -w /mnt/nvme/rpi-build

    # Use a customised RPi5-specific specs directory
    ./build-rpi5-stage4.sh -s ~/my-specs-rpi5

    # Use 8 jobs, set hostname, add packages, force PCIe Gen 3
    ./build-rpi5-stage4.sh \
        -j 8 \
        -H k8s-node-01 \
        -T America/New_York \
        --pcie-gen3 \
        -p "app-misc/tmux sys-fs/btrfs-progs net-misc/chrony"

    # Build for RPi 4 instead of RPi 5 (--board derives cpu/defconfig/dtb-prefix/
    # kernel-img all at once; any of -c/-d/--dtb-prefix/--kernel-img still overrides)
    ./build-rpi5-stage4.sh --board rpi4

    # RPi 4 desktop client, --standalone (LUKS2 FDE, no mesh) — reuses the SAME
    # Phase 3 desktop role + Phase 2b LUKS2 machinery Pi 5 already has
    ./build-rpi5-stage4.sh --board rpi4 --role desktop --standalone --local-user alice

    # RPi 3 desktop client (1GB RAM; DESKTOP-ONLY — --role anything else hard-errors)
    ./build-rpi5-stage4.sh --board rpi3 --role desktop --standalone --local-user alice

    # Resume a failed build, skip ISO, keep debug symbols
    ./build-rpi5-stage4.sh \
        -w ~/rpi5-stage4-build \
        --resume \
        --skip-iso \
        --skip-clean

    # Full production build with all options
    ./build-rpi5-stage4.sh \
        -w /var/tmp/rpi5-build \
        -s ./specs-rpi5 \
        -t aarch64-unknown-linux-gnu \
        -j 16 \
        -c cortex-a76 \
        -d bcm2712_defconfig \
        --dtb-prefix bcm2712 \
        --kernel-img kernel_2712.img \
        --pcie-gen3 \
        -v 2026.1 \
        -H k8s-master \
        -T Europe/London \
        -u admin \
        -p "app-misc/tmux net-misc/chrony sys-fs/btrfs-progs dev-vcs/git"

EXIT STATUS
    0   Build completed successfully.
    1   Missing dependency, invalid option, or build failure.

FILES
    <work-dir>/                     finished products (shared with the x86 build)
        <brand>-<board>-arm64-<role>-<env>-<stamp>.img         Flashable raw image (default)
        <brand>-<board>-arm64-<role>-<env>-<stamp>.iso         Bootable ISO with installer (opt-in)
        <brand>-<board>-arm64-<role>-<env>-<stamp>.fs.tar.xz   Exact root filesystem tarball
        <brand>-<board>-arm64-<role>-<env>-<stamp>.stage4.tar.xz   Final stage4 tarball
        keys-<role>/                Per-role provisioning keys (build-all-roles)
        build.log                   Full build log
    <work-dir>/snap-build-pi5/      per-BOARD heavy build tree (--build-subdir; the default
                                     is snap-build-pi5/-pi4/-pi3 by --board, NEVER shared
                                     across boards — different -mcpu ⇒ SIGILL if binpkgs cross)
        sysroot/                    Cross-compiled aarch64 root filesystem
        distfiles/                  Portage source archives
        pkgdir/                     Binary packages
        isoroot/                    ISO staging area
        log/  edb/                  emerge log + dep-metadata cache

    <board> is "rpi5" (DEFAULT), "rpi4" (--board rpi4), or "rpi3" (--board rpi3,
    desktop-only). Output artifacts are named (all share one UTC build stamp):
        <brand>-<board>-arm64-<role>-<env>-<UTC-stamp>.img            Flashable disk image (default)
        <brand>-<board>-arm64-<role>-<env>-<UTC-stamp>.stage4.tar.xz  Final stage4 tarball
        <brand>-<board>-arm64-<role>-<env>-<UTC-stamp>.fs.tar.xz      Mounted-tree filesystem tarball
        <brand>-<board>-arm64-<role>-<env>-<UTC-stamp>.iso           Bootable ISO with installer (--iso)
    e.g. hugmesh-rpi5-arm64-frontend-test-20260610T193045Z.img (--board rpi5, DEFAULT)
         hugmesh-rpi4-arm64-frontend-test-20260610T193045Z.img (--board rpi4)
         hugmesh-rpi3-arm64-desktop-test-20260610T193045Z.img  (--board rpi3, desktop-only)
    The <brand> prefix + <board>/<role>/<env> tokens keep the QEMU launchers and
    flash-disk.sh autodetect globs matching.

NOTES
    The cross-toolchain (crossdev) must already be installed and
    built for the target triplet before running this script.

    All host tools (xorrisofs, curl, tar, file, etc.) must be
    present in PATH.

    Configuration lives in two trees: specs-rpi5/ (aarch64/RPi5-
    specific) and specs/ (arch-agnostic, shared with the x86 build).
    Copy specs-rpi5/, edit the files you need, and pass --specs-dir to
    use your version.  Files ending in .tmpl contain @@VARIABLE@@
    markers that are replaced at build time.  Plain files are copied
    as-is.

    The bundled install.sh inside the ISO requires root privileges
    to partition, format, and mount block devices.

SEE ALSO
    crossdev(1), emerge(1), catalyst(1), kubeadm(1)

MANEOF
exit 0
}

# ── Drop-in brand profile (sourced before CLI; CLI flags override it) ──
# Pre-scan for --config/-C; otherwise auto-detect ./brand.conf in the CWD.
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
        -w|--work-dir)        WORK_DIR="$2";           shift 2 ;;
        --distdir)            DISTDIR_SRC="$2";        shift 2 ;;
        --shared-assets)      SHARED_ASSETS_DIR="$2";  shift 2 ;;
        --no-shared-assets)   SHARED_ASSETS_ENABLED=false;      shift   ;;
        --no-kernel-cache)    KERNEL_CACHE_ENABLED=false;       shift   ;;
        --packages-only)      PACKAGES_ONLY=true;      shift   ;;
        # Accept an image whose requested package set did not fully merge (the
        # completeness gate warns instead of failing; kernel tier stays fatal).
        --allow-missing-packages) ALLOW_MISSING_PACKAGES=true; shift ;;
        # Skip the read-only --pretend plan preview (see EMERGE_PLAN_ENABLED).
        --no-emerge-plan) EMERGE_PLAN_ENABLED=false; shift ;;
        --linux-firmware|--no-linux-firmware)
            [ "$1" = "--linux-firmware" ] && LINUX_FIRMWARE=true || LINUX_FIRMWARE=false; shift ;;
        --extra-drivers)     EXTRA_DRIVERS="$2"; shift 2 ;;
        --build-subdir)       BUILD_SUBDIR="$2";       shift 2 ;;
        -s|--specs-dir)       SPECS_DIR="$2";          shift 2 ;;
        -t|--target)          CROSS_TARGET="$2";       shift 2 ;;
        -j|--jobs)            JOBS="$2";               shift 2 ;;
        --board)              BOARD="$2";              shift 2 ;;
        -c|--cpu)             RPI_CPU="$2";            shift 2 ;;
        -d|--defconfig)       RPI_DEFCONFIG="$2";      shift 2 ;;
        --dtb-prefix)         RPI_DTB_PREFIX="$2";     shift 2 ;;
        --kernel-img)         RPI_KERNEL_IMG="$2";     shift 2 ;;
        --pcie-gen3)          PCIE_GEN3=true;          shift   ;;
        -v|--version)         REL_VERSION="$2";        shift 2 ;;
        --seed-url)           SEED_STAGE3_URL="$2";    shift 2 ;;
        -H|--hostname)        HOSTNAME="$2";           shift 2 ;;
        -r|--role)            ROLE="$2";               shift 2 ;;
        -C|--config)          CONFIG_FILE="$2";        shift 2 ;;  # sourced above
        --env)                ENV="$2";                shift 2 ;;
        --release-tag)        RELEASE_TAG="$2";        shift 2 ;;
        --cluster-domain|--domain) CLUSTER_DOMAIN="$2"; CLUSTER_DOMAIN_SET=true; shift 2 ;;
        --superdomain) SUPERDOMAIN="$2"; shift 2 ;;
        --domain-idp) domain_idp_add "${2:-}"; shift 2 ;;   # repeatable <domain>=own|superdomain (#509)
        --tor-domain) tor_domain_add "${2:-}"; shift 2 ;;   # repeatable <onion key directory name> (#582)
        --tor-device) tor_device_set "${2:-}"; shift 2 ;;   # this device's own onion, registered to <domain slug> (#1642 part c)
        --domain-favicon) domain_favicon_add "${2:-}"; shift 2 ;;   # repeatable <domain>=data:image/...;base64,... (#1587)
        --home-domain) home_domain_add "${2:-}"; shift 2 ;;   # the one domain home and building management is for (#1643)
        --page-editors) page_editors_add "${2:-}"; shift 2 ;;   # <org>/<pages-repo>[,<org>/<settings-repo>] (#1609)
        --domain-go-live) domain_golive_add "${2:-}"; shift 2 ;;   # repeatable <domain>=<provider> (#1201)
        --release-state)      RELEASE_STATE="$2";      shift 2 ;;
        --brand)              BRAND="$2";              shift 2 ;;
        --brand-title)        BRAND_TITLE="$2";        shift 2 ;;
        --org)                ORG="$2";                shift 2 ;;
        --games-domain)       GAMES_DOMAIN="$2";       shift 2 ;;
        --optional-services)  OPTIONAL_SERVICES="$2";  shift 2 ;;
        --all-services)       OPTIONAL_SERVICES="all"; shift   ;;
        --exclude-services)   EXCLUDE_SERVICES="$2";   shift 2 ;;
        # Managed backing service (repeatable): --managed-service id=endpoint APPENDS
        # to MANAGED_SERVICES. Point one in-mesh datastore at a hosted cloud endpoint
        # (see specs/cluster/backing-services.yaml + docs/MANAGED-SERVICES.md).
        --managed-service)    MANAGED_SERVICES="${MANAGED_SERVICES:+${MANAGED_SERVICES} }$2"; shift 2 ;;
        -T|--timezone)        TIMEZONE="$2";           shift 2 ;;
        -u|--user)            DEFAULT_USER="$2";       shift 2 ;;
        --standalone)         STANDALONE=true;         shift   ;;
        --local-user)         LOCAL_USER="$2";          shift 2 ;;
        --local-pass|--local-user-password) LOCAL_USER_PASS="$2"; shift 2 ;;
        --local-pass-file)    LOCAL_PASS_FILE="$2"; case "$2" in /*) ;; *) LOCAL_PASS_FILE="${PWD}/$2" ;; esac; shift 2 ;;
        --local-admin)        LOCAL_ADMIN=true; shift ;;
        --encrypt-root)       ENCRYPT_ROOT=true;       shift   ;;
        --luks-pass|--root-unlock-pass) LUKS_PASS="$2"; shift 2 ;;
        --luks-pass-file|--root-unlock-pass-file) LUKS_PASS_FILE="$2"; case "$2" in /*) ;; *) LUKS_PASS_FILE="${PWD}/$2" ;; esac; shift 2 ;;
        # DEPRECATED no-ops: images no longer bake a fallback password (random
        # one-time password is minted at first boot; real creds come from KEYS).
        # Accepted-and-ignored so existing callers/CI do not break.
        --user-password)      warn "--user-password is ignored: no password is baked into the image (random first-boot fallback + KEYS provisioning)"; shift 2 ;;
        --root-password)      warn "--root-password is ignored: root is locked on keyless boot; set root via the KEYS USB users.json hash"; shift 2 ;;
        -p|--extra-packages)  EXTRA_PACKAGES="$2";     shift 2 ;;
        # User package deltas (validated + mandatory-floor-checked below); -p stays
        # the frozen legacy extra-packages spelling, --packages-add is the new one.
        --packages-add)       PACKAGES_ADD="$2";       shift 2 ;;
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
        --packages-drop)      PACKAGES_DROP="$2";      shift 2 ;;
        --headscale-version)  HEADSCALE_VERSION="$2";  shift 2 ;;
        --headscale-public-derp) HEADSCALE_PUBLIC_DERP=true; shift ;;
        --wifi-open|--wifi-hidden) nn_set "$1"; shift ;;
        --wifi-ssid|--wifi-psk-file|--wifi-country|--wifi-delivery|--vpn-conf-file|--vpn-delivery|--discovery-methods|--discovery-addr|--discovery-onion|--network-stage-dir) nn_set "$1" "${2:-}"; shift 2 ;;
        --mesh-control-transport) MESH_CONTROL_TRANSPORT="$2"; shift 2 ;;
        --tailscale-version)  TAILSCALE_VERSION="$2";  shift 2 ;;
        --enable-wifi)        ENABLE_WIFI=true;        shift   ;;
        --disable-wifi) ENABLE_WIFI=false;        shift   ;;
        --enable-bluetooth)   ENABLE_BLUETOOTH=true;   shift   ;;
        --permit-root-login)  PERMIT_ROOT_LOGIN="$2";  shift 2 ;;
        --enable-games)       ENABLE_GAMES=true;       shift   ;;
        # Character Studio (VN) frontend remote — OPTIONAL, DEFAULT-OFF (admin gate).
        # Folds 'character-studio' into OPTIONAL_SERVICES (idempotent).
        --with-character-studio) WANT_CHARACTER_STUDIO=true;  shift ;;
        --no-character-studio)   WANT_CHARACTER_STUDIO=false; shift ;;
        # Character Forge (3D) — OPTIONAL multi-app slug (DEFAULT-OFF, admin gate):
        # BFF db + BFF api + UI remote. Folds 'character-forge' into
        # OPTIONAL_SERVICES (idempotent). See docs/XR-CHAT.md.
        --with-character-forge) WANT_CHARACTER_FORGE=true;  shift ;;
        --no-character-forge)   WANT_CHARACTER_FORGE=false; shift ;;
        # edge-ai-tts (VN voice synthesis, B3) — OPTIONAL, DEFAULT-OFF. CPU-only,
        # self-contained (NO edge-ai dependency, unlike edge-ai-analysis). Folds
        # 'edge-ai-tts' into OPTIONAL_SERVICES (idempotent).
        --with-edge-ai-tts)   WANT_EDGE_AI_TTS=true;  shift ;;
        --no-edge-ai-tts)     WANT_EDGE_AI_TTS=false; shift ;;
        # Mesh-node identity provider (I6) — casdoor DEFAULT = zero change; external
        # providers validated fail-closed below (see _validate_idp).
        --idp)                IDP="$2";               shift 2 ;;
        --idp-issuer)         IDP_ISSUER="$2";        shift 2 ;;
        --idp-client-id)      IDP_CLIENT_ID="$2";     shift 2 ;;
        --idp-jwks)           IDP_JWKS="$2";          shift 2 ;;
        # Mesh secrets store (#224) — "" = offline default, zero change; validated
        # fail-closed below (_validate_vault), baked by bake_vault_conf on node roles.
        --vault-addr)         VAULT_ADDR="$2";        shift 2 ;;
        --vault-external-addr) VAULT_EXTERNAL_ADDR="$2"; shift 2 ;;
        --trust-ca)           trust_ca_add "${2:-}"; shift 2 ;;   # repeatable PEM file (#588)
        --skip-mesh)          SKIP_MESH=true; MESH_FORCED=off; shift   ;;
        --skip-tailscale)     SKIP_TAILSCALE=true;     shift   ;;
        --with-tailscale)     SKIP_MESH=false; SKIP_TAILSCALE=false; MESH_FORCED=on; shift ;;
        --skip-sso|--no-sso)  SKIP_SSO=true;  SSO_FORCED=off; shift ;;
        --with-sso)           SKIP_SSO=false; SSO_FORCED=on;  shift ;;
        --sso-issuer)         SSO_ISSUER="${2:-}";        shift 2 ;;
        --skip-kernel)        SKIP_KERNEL=true;        shift   ;;
        --img)                BUILD_IMG=true;          shift   ;;
        --no-img)             BUILD_IMG=false;         shift   ;;
        --iso)                BUILD_ISO=true;          shift   ;;
        --both)               BUILD_IMG=true; BUILD_ISO=true; shift ;;
        --img-size)           ROOT_MiB="$2"; IMG_SIZE_SET=true; shift 2 ;;
        --ram-gb)             RAM_GB="$2";             shift 2 ;;
        --grow)               GROW_POLICY="$2";        shift 2 ;;
        --no-grow)            GROW_POLICY="none";      shift   ;;
        --sd-only)            SD_ONLY=true;            shift   ;;
        --compress)           COMPRESS_IMG=true;       shift   ;;
        --compress-level)
            case "${2:-}" in [0-9]) ;; *) err "--compress-level must be a single digit 0-9 (got '${2:-}')"; exit 1 ;; esac
            COMPRESS_LEVEL="$2"; shift 2 ;;
        --tar)                BUILD_TAR=true;          shift   ;;
        --no-tar)             BUILD_TAR=false;         shift   ;;
        # --skip-iso / --no-iso: don't build the installer ISO (now the default).
        --skip-iso|--no-iso)  BUILD_ISO=false;         shift   ;;
        --skip-clean)         SKIP_CLEAN=true;         shift   ;;
        --resume)             RESUME=true;             shift   ;;
        --print-plan)         PRINT_PLAN=true;         shift   ;;
        -h|--help)            usage                           ;;
        --)                   shift; break                    ;;
        -*)
            err "Unknown option: $1"
            echo "    Run with --help for usage." >&2
            exit 1
            ;;
        *)
            err "Unexpected argument: $1"
            echo "    Run with --help for usage." >&2
            exit 1
            ;;
    esac
done
# The default domain follows the brand NAME (operator decision 30, hugmesh-generator#347):
# a brand "acme" given no --cluster-domain (and no brand.conf CLUSTER_DOMAIN) is acme.net,
# never hugmesh.net. Only the testing brand "hugmesh" keeps hugmesh.net. An explicit
# --cluster-domain (even hugmesh.net) is never changed.
if [ "${CLUSTER_DOMAIN_SET}" != true ] && [ "${CLUSTER_DOMAIN}" = "hugmesh.net" ] \
   && [ -n "${BRAND}" ] && [ "${BRAND}" != "hugmesh" ]; then
    CLUSTER_DOMAIN="${BRAND}.net"
fi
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
    lan+onion|onion) info "mesh control transport ${MESH_CONTROL_TRANSPORT}: baking tor + the node-local control relay" ;;
    *) err "MESH_CONTROL_TRANSPORT must be lan, lan+onion or onion (got '${MESH_CONTROL_TRANSPORT}')"; exit 1 ;;
esac
nn_validate || exit 1
PKGS_NN_EXTRA="$(nn_packages)"

# Comma tolerance: accept "akkoma,tuwunel" (the CSV spelling GUIs/configs tend to
# emit) as well as the native space-separated list — normalized HERE, right after
# arg parse, so every downstream word-split (`for s in ${OPTIONAL_SERVICES}`,
# `case " ${OPTIONAL_SERVICES} "`) sees clean slugs. Mirrors EXCLUDE_SERVICES.
OPTIONAL_SERVICES="${OPTIONAL_SERVICES//,/ }"

# A list of ONLY explicit-deselect tokens ("-anubis") is a veto, not a selection: it
# keeps the built-in default instead of replacing it (hugmesh-generator#384). Runs
# AFTER the comma normalisation (so "-anubis,-foo" is seen as tokens) and BEFORE the
# `all` expansion below (a list holding `all` is not negative-only, so that arm is
# untouched). The rule lives in scripts/_optional-services-lib.sh, once, for both builders.
_opt_negative_only_keeps_defaults

# FULL-SET sentinel: OPTIONAL_SERVICES=all (or --all-services, which sets the same
# token) expands to EVERY user-level slug. Done HERE — after arg parse, before the
# games opt-in fold and BEFORE EXCLUDE_SERVICES subtracts — so `all` is just a
# positive allow-list of the whole set and EXCLUDE_SERVICES still removes from it
# (e.g. OPTIONAL_SERVICES=all + EXCLUDE_SERVICES="games owncast" => everything but
# games/owncast). A bare `all` anywhere in the list expands the whole token to the
# full set (operators write `all`, not `all akkoma`).
case " ${OPTIONAL_SERVICES} " in
    *" all "*)
        # Carry the EXPLICIT-DESELECT tokens across the expansion. `all` is a
        # positive allow-list; "-anubis"/"no-anubis" is not a member of that set,
        # and replacing the whole token list used to DROP it — so `all -anubis`
        # shipped a prod image with the PoW shield up and said nothing. The rule
        # for what counts as a negative token lives in _opt_negative_tokens()
        # (scripts/_optional-services-lib.sh) so both builders cannot drift on it.
        _opt_neg="$(_opt_negative_tokens)"
        OPTIONAL_SERVICES="${USER_LEVEL_SERVICES}"
        OPTIONAL_SERVICES="${OPTIONAL_SERVICES}${_opt_neg}"
        unset _opt_neg
        info "OPTIONAL_SERVICES: 'all' sentinel expanded to every user-level slug: ${OPTIONAL_SERVICES}"
        ;;
esac

# Games is OPT-IN (off by default): fold it into the selection when --enable-games
# / ENABLE_GAMES=true. Idempotent — a no-op when 'games' is already listed (e.g. via
# --optional-services). When games stays unselected, gate_optional_services() prunes
# the games apps + the games.<domain> subdomain extrahost from the baked tree.
if [ "${ENABLE_GAMES}" = "true" ]; then
    case " ${OPTIONAL_SERVICES} " in
        *" games "*) ;;
        *) OPTIONAL_SERVICES="${OPTIONAL_SERVICES} games" ;;
    esac
fi

# Character Studio (VN) opt-in fold: --with-character-studio folds 'character-studio'
# into OPTIONAL_SERVICES (idempotent). DEFAULT-OFF; never auto-selected. When it stays
# unselected, gate_optional_services() prunes the slug's app/manifests/route/row.
if [ "${WANT_CHARACTER_STUDIO:-}" = "true" ]; then
    case " ${OPTIONAL_SERVICES} " in
        *" character-studio "*) ;;
        *) OPTIONAL_SERVICES="${OPTIONAL_SERVICES} character-studio" ;;
    esac
fi

# Character Forge (3D) opt-in fold: --with-character-forge folds 'character-forge'
# into OPTIONAL_SERVICES (idempotent). DEFAULT-OFF; never auto-selected. When it
# stays unselected, gate_optional_services() prunes the slug's three apps/manifest
# dirs + its two fe-gateway routes + its two route-access rows.
if [ "${WANT_CHARACTER_FORGE:-}" = "true" ]; then
    case " ${OPTIONAL_SERVICES} " in
        *" character-forge "*) ;;
        *) OPTIONAL_SERVICES="${OPTIONAL_SERVICES} character-forge" ;;
    esac
fi

# edge-ai-tts (VN voice synthesis) opt-in fold: --with-edge-ai-tts folds
# 'edge-ai-tts' into OPTIONAL_SERVICES (idempotent). DEFAULT-OFF; never
# auto-selected. UNLIKE edge-ai-analysis it has NO edge-ai dependency (CPU-only,
# self-contained) — no dependency-drop guard needed. When it stays unselected,
# gate_optional_services() prunes the slug's app/manifests/route/row.
if [ "${WANT_EDGE_AI_TTS:-}" = "true" ]; then
    case " ${OPTIONAL_SERVICES} " in
        *" edge-ai-tts "*) ;;
        *) OPTIONAL_SERVICES="${OPTIONAL_SERVICES} edge-ai-tts" ;;
    esac
fi

# EXCLUDE_SERVICES — apply the SUBTRACTIVE build-time exclusion LAST, so a slug
# listed here is force-OFF regardless of how it became selected (built-in default,
# brand.conf, --optional-services, or the games opt-in). gate_optional_services
# then prunes every excluded slug's Application/manifests/routes/rows from the
# baked tree and _opt_render_installed_services renders it installed:"false" in
# BOTH the ConfigMap and the 13a ApplicationSet, so the rest of the stack degrades
# gracefully. A slug may legitimately appear in EXCLUDE_SERVICES even if it was
# never selected (idempotent no-op). Whitespace/comma separated.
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

# Default work directory: ./out under CWD (local + gitignored)
if [ -z "${WORK_DIR}" ]; then
    WORK_DIR="$(pwd)/out"
fi

# ── select_board: map --board to its defconfig / DTB prefix / CPU / kernel-img ──
# Only fills values the operator did NOT set on the CLI (mirrors
# build-jetson-stage4.sh's select_board()), so an explicit -c/-d/--dtb-prefix/
# --kernel-img always wins regardless of --board. rpi5 is the DEFAULT, so a run
# with no --board flag at all resolves to EXACTLY the same RPI_CPU/RPI_DEFCONFIG/
# RPI_DTB_PREFIX/RPI_KERNEL_IMG this script hardcoded before this axis existed —
# every existing invocation stays 100% unaffected.
select_board() {
    local cpu defconfig dtb kimg desc
    case "${BOARD}" in
        rpi5)
            cpu="cortex-a76"; defconfig="bcm2712_defconfig"; dtb="bcm2712"; kimg="kernel_2712.img"
            desc="Raspberry Pi 5 (BCM2712, Cortex-A76)"
            ;;
        rpi4)
            cpu="cortex-a72"; defconfig="bcm2711_defconfig"; dtb="bcm2711"; kimg="kernel8.img"
            desc="Raspberry Pi 4 (BCM2711, Cortex-A72)"
            ;;
        rpi3)
            # kernel8.img: the same "any 64-bit-capable Pi" image name Pi 4 uses
            # (Pi 5 is the only board that needs its own kernel_2712.img) — Pi 3
            # (BCM2837) is 64-bit-CAPABLE (Cortex-A53), unlike the EOL'd/skipped
            # Pi 2, so this build stays arm64/aarch64 throughout, same cross
            # toolchain as rpi4/rpi5, no 32-bit ARMv7 branch.
            cpu="cortex-a53"; defconfig="bcmrpi3_defconfig"; dtb="bcm2837"; kimg="kernel8.img"
            desc="Raspberry Pi 3 (BCM2837, Cortex-A53, 1GB RAM) — DESKTOP-ONLY"
            ;;
        *) err "--board must be one of: rpi5 | rpi4 | rpi3 (got '${BOARD}')"; exit 1 ;;
    esac
    [ -z "${RPI_CPU}" ]        && RPI_CPU="${cpu}"
    [ -z "${RPI_DEFCONFIG}" ]  && RPI_DEFCONFIG="${defconfig}"
    [ -z "${RPI_DTB_PREFIX}" ] && RPI_DTB_PREFIX="${dtb}"
    [ -z "${RPI_KERNEL_IMG}" ] && RPI_KERNEL_IMG="${kimg}"
    BOARD_DESC="${desc}"
}
select_board

# ── Per-board pkgdir isolation (SIGILL safety net) ─────────────────────────────
# Now that --board is parsed + validated by select_board (and BEFORE BUILD_ROOT is
# derived), fill the DEFAULT heavy-tree subdir from the board. rpi5/rpi4/rpi3 share
# this ONE builder + CHOST but differ in -mcpu (a76/a72/a53); a cortex-a76 binpkg
# run on an a53/a72 SIGILLs, and --usepkg/--binpkg-respect-use NEVER checks -mcpu.
# Keeping each board's pkgdir (${POOL_DIR}) in its OWN directory is the
# only guard — so before this fix the single shared snap-build-pi5 default let a
# later `--board rpi4` build --usepkg cortex-a76 binaries into an a72 image. An
# explicit --build-subdir / env BUILD_SUBDIR (worklist wl-<id>, or a deliberately
# shared custom pool) is a non-empty sentinel and ALWAYS wins; we only fill the
# default when it was left unset.
if [ -z "${BUILD_SUBDIR}" ]; then
    case "${BOARD}" in
        rpi5) BUILD_SUBDIR="snap-build-pi5" ;;
        rpi4) BUILD_SUBDIR="snap-build-pi4" ;;
        rpi3) BUILD_SUBDIR="snap-build-pi3" ;;
        *)    BUILD_SUBDIR="snap-build-${BOARD}" ;;  # unreachable: select_board already validated BOARD
    esac
fi

# Reconcile the legacy SKIP_ISO switch with the new BUILD_ISO design. The ISO is
# now opt-in: SKIP_ISO is simply the negation of BUILD_ISO so the existing
# prerequisite check (xorrisofs) and the Phase 5 gate keep working unchanged.
if ${BUILD_ISO}; then SKIP_ISO=false; else SKIP_ISO=true; fi

# Validate role and derive a default hostname from it. ONE normalization point:
# every accepted spelling folds to its canonical token here, so nothing downstream
# (the case block, the artifact name, /etc/hugmesh/role) sees two spellings.
ROLE="$(hugmesh_role_validate "${ROLE}" rpi5)" || exit 1
case "${ROLE}" in
    generic|pki|backend|frontend|omnibus) ;;
    desktop) ROLE_CLIENT=true; DESKTOP="light" ;;
    # UNREACHABLE via the CLI (validate ran first); fail-closed net for drift between
    # this block and HUGMESH_ROLES_RPI5 in scripts/_roles-lib.sh.
    *) echo "ERROR: internal: role '${ROLE}' passed validation but has no arm here — the case block has drifted from HUGMESH_ROLES_RPI5" >&2; exit 1 ;;
esac

# ── Tor NODE service: CLIENT roles never carry it (hugmesh-generator#583) ─────────
# The onion is a k8s NODE service fronting the cluster's fe-gateway; --role desktop
# has no cluster to front. ROLE_CLIENT is known only from here on, so this is the ONE
# place a desktop tor selection (--optional-services tor or brand.conf) is dropped,
# with a warning. _tor_node_selected is the single predicate every tor gate below
# (package set, runlevel, PLAN_TOR_ONION) calls — before this, both gates tested bare
# `_opt_selected tor` and a desktop image got net-vpn/tor + a linked reconcile agent.
# TOR_NODE_PACKAGES / TOR_NODE_SERVICES must equal the tor entry's nodePackages /
# nodeServices in specs/cluster/optional-services.yaml (pinned by
# tests/scripts/test-tor-node-contract.sh). Decision 70 = B on #347: the DISTRO tor
# service is linked TOO, and hugmesh-tor-reconcile converges it idempotently.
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

# ── --home-domain (#1643): the role and the selection are final here ──────────────
home_domain_check

# ── --board rpi3 is DESKTOP-ONLY (Phase 8) ─────────────────────────────────
# Every other --role (generic/pki/backend/frontend) is a k8s cluster node —
# containerd+kubelet+kubeadm+the hardened SELinux/audit stack on top of only
# 1GB of RAM is not a build this script will produce quietly. Hard-error here,
# BEFORE any prereq probe/mkdir/network fetch/sysroot write, so a Pi 3 k8s
# node can never be built and then fail mysteriously at runtime from OOM.
if [ "${BOARD}" = "rpi3" ] && ! ${ROLE_CLIENT}; then
    err "--board rpi3 only composes onto --role desktop (got --role ${ROLE}) — 1GB RAM is not enough headroom for this repo's hardened SELinux/containerd/kubelet k8s stack on a cluster-node role."
    echo "    Build --board rpi3 --role desktop, or pick --board rpi4/rpi5 for a cluster-node role." >&2
    exit 1
fi

# ── RAM floor (scripts/_roles-lib.sh HUGMESH_ROLE_MIN_RAM_GB) ───────────────────
# The image is the same for a 1 GB and an 8 GB board, so the RAM is DECLARED with
# --ram-gb. omnibus (every cluster role on one node) requires it and needs 16 GB;
# the other node roles are checked only when it is given. Before --print-plan, so a
# refusal is a plain non-zero exit with no plan (tests/build-matrix/check.sh).
if ${ROLE_CLIENT} || [ "${ROLE}" = "generic" ]; then
    [ -z "${RAM_GB}" ] || warn "--ram-gb ${RAM_GB} is ignored for --role ${ROLE} (no RAM floor on this role)."
else
    hugmesh_role_ram_check "${ROLE}" "${RAM_GB}" "${BOARD}" || exit 1
fi
# omnibus carries every tier's images and volumes on one root: raise the compact
# .img root to the x86/Jetson omnibus size unless --img-size was given.
if [ "${ROLE}" = "omnibus" ] && ! ${IMG_SIZE_SET}; then
    ROOT_MiB=20480
fi

# Client-desktop make.conf USE (appended LAST in make.conf.tmpl so it overrides
# the hardened headless -X/-gtk posture for --role desktop only; mirrors
# build-x86-host-stage4.sh's CLIENT_USE mechanism). k8s cluster-node roles
# leave both empty — headless nodes run no X server.
if ${ROLE_CLIENT}; then
    CLIENT_USE="X gtk dbus elogind udev"
    INPUT_DEVICES="libinput"   # Xorg keyboard/mouse/touchpad (via x11-base/xorg-drivers)
else
    CLIENT_USE=""
    INPUT_DEVICES=""
fi

if [ -z "${HOSTNAME}" ]; then
    # "gentoo-${BOARD}" for `generic` (the ONE role whose default drops the brand
    # entirely), "${BRAND}-${ROLE}" otherwise — both declared in _roles-lib.sh.
    HOSTNAME="$(hugmesh_role_hostname rpi5 "${ROLE}" "${BRAND}" "${BOARD}")"
fi

# ── STANDALONE posture (composable onto --role desktop only — every OTHER
# --role is a k8s cluster node, so this hard-errors on those) ──────────────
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
    ENCRYPT_ROOT=true        # guarantee the installer artifact (the FDE path)
    [ -z "${LOCAL_USER}" ] && LOCAL_USER="${DEFAULT_USER}"
    info "STANDALONE desktop: $([ "${MESH_FORCED}" = on ] && echo 'tailnet client kept (--with-tailscale), no mesh association' || echo 'no mesh'); local user '${LOCAL_USER}'; LUKS2-encrypted root (installer ISO)"
fi

# tailscaled version floor (scripts/_download-lib.sh): the shared init script passes
# --no-logs-no-support, which tailscaled only accepts from 1.32.0 on. Refuse an older
# --tailscale-version HERE, after the --standalone posture above has settled whether
# tailscale ships at all and before any download, instead of shipping a mesh client
# that exits on an unknown flag.
${SKIP_MESH} || ${SKIP_TAILSCALE} || dlv_tailscale_version_ok "${TAILSCALE_VERSION}" || exit 1

# --encrypt-root independent of --standalone: forces the installer ISO, since
# encryption happens at INSTALL time (specs-rpi5/installer/install.sh), not by
# writing the default .img directly. The plaintext .img (if also produced)
# remains a quick-flash, UNENCRYPTED option — --encrypt-root does not affect it.
if ${ENCRYPT_ROOT}; then
    if ! ${BUILD_ISO}; then
        warn "--encrypt-root forces the installer ISO on (encryption only happens via the installer path) — overriding --skip-iso/default."
    fi
    BUILD_ISO=true
    SKIP_ISO=false
    if ${BUILD_IMG}; then
        warn "--encrypt-root only encrypts the INSTALLER ISO's target — the default .img (if built) stays PLAINTEXT. Pass --no-img to build the ISO only."
    fi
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

# ── Charset allowlists for brand/identity/kernel/toolchain fields (fail-closed) ──
# These values come from CLI flags or a sourced brand.conf and flow into
# render_template's sed program (build of make.conf, cross-go.conf, config.txt,
# 01-firstboot.start) — and RPI_CPU/CROSS_TARGET land in make.conf, which portage
# SOURCES as shell on the (root) build host. Reject anything outside a strict
# charset at this earliest boundary so a value carrying sed/shell metacharacters,
# a quote, or a newline can never reach a render sink or a sourced KEY=VALUE file.
# Escaping at the render sink (_sed_rep_escape) is defense-in-depth on top of this.
# Each regex below ACCEPTS every legitimate default (brand=hugmesh,
# org=hugmesh, domain=hugmesh.net, user=pi, cpu=cortex-a76,
# target=aarch64-unknown-linux-gnu, kernel_2712.img, title "HugMesh Systems").
_require_match() {  # <human-name> <value> <regex>
    [[ "$2" =~ $3 ]] || { err "invalid $1: '$2' (must match ${3})"; exit 1; }
}
# DNS label (slug): lowercase alnum, internal hyphens, 1..63 chars.
_RE_SLUG='^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$'
# Org slug: like a slug but allow upper-case (e.g. HugMesh-Systems).
_RE_ORG='^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$'
# DNS name: dot-joined labels (case-insensitive), no trailing dot.
_RE_DNS='^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$'
# POSIX-ish username: leading [a-z_], then [a-z0-9_-], <=32 chars.
_RE_USER='^[a-z_][a-z0-9_-]{0,31}$'
# Brand title: printable, allow space + a small safe punctuation set; NO quote,
# backslash, dollar, backtick, pipe, ampersand, semicolon, angle/paren/newline.
_RE_TITLE='^[A-Za-z0-9 ._-]{1,64}$'
# GCC -mcpu/-mtune value (finding #11): alnum + . _ + - (e.g. cortex-a76, native).
_RE_CPU='^[A-Za-z0-9._+-]+$'
# GNU target triplet (finding #11): alnum + _ . - (e.g. aarch64-unknown-linux-gnu).
_RE_TRIPLET='^[A-Za-z0-9_.-]+$'
# Kernel image filename: a single path-free filename component.
_RE_KIMG='^[A-Za-z0-9._-]+$'

_require_match "--brand"         "${BRAND}"          "${_RE_SLUG}"
_require_match "--org"           "${ORG}"            "${_RE_ORG}"
_require_match "--cluster-domain" "${CLUSTER_DOMAIN}" "${_RE_DNS}"
# Orchestration superdomain: DNS-validated like --cluster-domain, only when set.
[ -n "${SUPERDOMAIN}" ] && _require_match "--superdomain" "${SUPERDOMAIN}" "${_RE_DNS}"
# --domain-idp (#509): vocabulary + DNS shape were checked as each flag was read; this is
# the cross-check against --cluster-domain.
domain_idp_check "${CLUSTER_DOMAIN}" ""
domain_golive_check "${ROLE}" "${ROLE_CLIENT}"   # #1201: node images only
trust_ca_check   # --trust-ca (#588): every file is a CA certificate PEM, no private key
_require_match "--games-domain"  "${GAMES_DOMAIN}"   "${_RE_DNS}"
_require_match "--hostname"      "${HOSTNAME}"       "${_RE_DNS}"
_require_match "--user"          "${DEFAULT_USER}"   "${_RE_USER}"
_require_match "--brand-title"   "${BRAND_TITLE}"    "${_RE_TITLE}"
_require_match "--cpu"           "${RPI_CPU}"        "${_RE_CPU}"
_require_match "--target"        "${CROSS_TARGET}"   "${_RE_TRIPLET}"
_require_match "--kernel-img"    "${RPI_KERNEL_IMG}" "${_RE_KIMG}"

# ── Mesh-node IdP (I6): fail-closed validation + per-provider JWKS derivation ──
# Mirrors build-x86-host-stage4.sh / studio core/config.validate_identity
# byte-for-byte: unknown provider dies; casdoor (the default) with ANY external
# field dies (byte-identity invariant); external without an https issuer + client
# id dies. Charset allowlists exclude everything shell/sed-meaningful — the values
# land in the root-baked idp.conf AND the replacement side of the issuer rewrite.
_IDP_URL_RE='^https://[A-Za-z0-9][A-Za-z0-9._:/%=+-]*$'
_IDP_CLIENT_ID_RE='^[A-Za-z0-9][A-Za-z0-9._:/-]{0,127}$'
_validate_idp() {
    case "${IDP}" in
        casdoor)
            [ -n "${IDP_ISSUER}" ]    && { err "--idp-issuer is set but --idp is 'casdoor' (the built-in default) — clear it or pick --idp entra|aws|oidc"; exit 1; }
            [ -n "${IDP_CLIENT_ID}" ] && { err "--idp-client-id is set but --idp is 'casdoor' (the built-in default) — clear it or pick --idp entra|aws|oidc"; exit 1; }
            [ -n "${IDP_JWKS}" ]      && { err "--idp-jwks is set but --idp is 'casdoor' (the built-in default) — clear it or pick --idp entra|aws|oidc"; exit 1; }
            ;;
        entra|aws|oidc)
            [[ "${IDP_ISSUER}" =~ ${_IDP_URL_RE} ]] \
                || { err "--idp ${IDP} requires an https:// --idp-issuer (got '${IDP_ISSUER}') — the issuer is the token-validation trust anchor and must be TLS"; exit 1; }
            [[ "${IDP_CLIENT_ID}" =~ ${_IDP_CLIENT_ID_RE} ]] \
                || { err "--idp ${IDP} requires --idp-client-id (allowlist [A-Za-z0-9._:/-], max 128; got '${IDP_CLIENT_ID}')"; exit 1; }
            if [ -n "${IDP_JWKS}" ]; then
                [[ "${IDP_JWKS}" =~ ${_IDP_URL_RE} ]] \
                    || { err "--idp-jwks must be an https:// URL (got '${IDP_JWKS}') — leave empty to derive the provider default"; exit 1; }
            fi
            ;;
        *)
            err "unknown --idp '${IDP}' (known: casdoor entra aws oidc)"
            exit 1
            ;;
    esac
    # Explicit success: the casdoor arm's last `[ -n … ]` legitimately evaluates
    # false, and under `set -e` a rc=1 falling out of the function would abort the
    # whole build for the DEFAULT provider.
    return 0
}
_idp_default_jwks() {
    # The documented per-provider JWKS derivation off the issuer (used when
    # --idp-jwks is empty): entra publishes at /discovery/v2.0/keys, Cognito at
    # /.well-known/jwks.json; a generic OIDC provider gets the Casdoor-shaped
    # /.well-known/jwks the baked tree already pins (override if yours differs).
    case "${IDP}" in
        entra) printf '%s/discovery/v2.0/keys' "${IDP_ISSUER%/}" ;;
        aws)   printf '%s/.well-known/jwks.json' "${IDP_ISSUER%/}" ;;
        oidc)  printf '%s/.well-known/jwks' "${IDP_ISSUER%/}" ;;
        *)     printf '' ;;
    esac
}
_validate_idp
if [ "${IDP}" != "casdoor" ] && [ -z "${IDP_JWKS}" ]; then
    IDP_JWKS="$(_idp_default_jwks)"
    info "IdP: --idp-jwks empty — derived the ${IDP} default: ${IDP_JWKS}"
fi

# ── Mesh secrets store (#224): fail-closed validation ─────────────────────────
# Mirrors studio core/config.vault_field_error byte-for-byte: a set address must
# be https:// (the secrets channel's trust anchor), and so must an external one,
# which must also differ from it. Empty address = the offline default: nothing is
# checked and nothing is baked. Explicit `return 0` at the end for the same set -e
# reason _validate_idp gives.
# The KV mount / base path arms are GONE (issue #285, decision 22): there are no
# such flags any more, so there is no operator input to check. _VAULT_PATH_RE
# survives because bake_vault_conf still re-checks the BRAND-derived base path,
# which is the one value that reaches the file without passing through a flag.
_VAULT_PATH_RE='^[A-Za-z0-9][A-Za-z0-9._/-]{0,127}$'
_validate_vault() {
    if [ -z "${VAULT_ADDR}" ]; then
        # The external address is the SAME Vault reached from OUTSIDE the mesh, so it
        # is meaningless alone — and bake_vault_conf writes nothing without an internal
        # address, so accepting it here would ACCEPT-AND-DROP: exactly the silent
        # no-op this repo names as its failure mode, and exactly what the usage text
        # ("Needs --vault-addr and must differ from it") promises will not happen.
        # Mirrors config.vault_field_error's stray-residue arm. It is now the ONLY
        # stray-residue check there is: the two path flags it used to sit beside are
        # gone (#285, decision 22), so nothing else can be set without an address.
        [ -z "${VAULT_EXTERNAL_ADDR:-}" ] \
            || { err "--vault-external-addr was given without --vault-addr — it is the same Vault reached from outside the mesh, so it needs the internal address; add --vault-addr, or drop the external one"; exit 1; }
        return 0
    fi
    [[ "${VAULT_ADDR}" =~ ${_IDP_URL_RE} ]] \
        || { err "--vault-addr must be an https:// URL (got '${VAULT_ADDR}') — it is the secrets channel's trust anchor and must be TLS"; exit 1; }
    # ${VAULT_EXTERNAL_ADDR:-} rather than a bare expansion: this function is
    # EXTRACTED VERBATIM and re-run by two harnesses (studio test_vault_config.py and
    # tests/scripts/test-idp-builder-functions.sh), and one written before #335 sets
    # only the pre-#335 three under `set -u`. Defaulting here makes an older harness
    # degrade to "no external address" — the native default — instead of dying with
    # an unbound-variable error that looks like a builder bug.
    if [ -n "${VAULT_EXTERNAL_ADDR:-}" ]; then
        # mirrors config.vault_field_error's external arm: same trust anchor, and it
        # must DIFFER from the internal one (identical addresses are a copy/paste —
        # one address reached from everywhere needs no split).
        [[ "${VAULT_EXTERNAL_ADDR}" =~ ${_IDP_URL_RE} ]] \
            || { err "--vault-external-addr must be an https:// URL (got '${VAULT_EXTERNAL_ADDR}') — it is the same secrets channel"; exit 1; }
        [ "${VAULT_EXTERNAL_ADDR}" != "${VAULT_ADDR}" ] \
            || { err "--vault-external-addr is the same as --vault-addr ('${VAULT_ADDR}') — drop it; one address reached from everywhere needs no split"; exit 1; }
    fi
    return 0
}
_validate_vault

# ── Validate/normalize the first-boot grow policy (baked into /etc/growfs.conf) ──
# fill (DEFAULT, fill the whole medium) | none/off/0 (keep compact) | a concrete
# size (16G, 12000M, 50% ...). Concrete sizes are passed through to resize2fs on
# the node at first boot, so we only sanity-check the shape here.
GROW_POLICY="$(printf '%s' "${GROW_POLICY}" | tr '[:upper:]' '[:lower:]')"
case "${GROW_POLICY}" in
    fill|none|off|no|false|0) ;;
    *[0-9]g|*[0-9]m|*[0-9]k|*[0-9]t|*[0-9]gib|*[0-9]mib|*[0-9]kib|*[0-9]%|*[0-9]) ;;
    *) err "--grow must be: fill | none | <size> (e.g. 16G, 12000M, 50%)  (got '${GROW_POLICY}')"; exit 1 ;;
esac

# ── Validate + announce the build ENV (baked into the image) ──────────────
case "${ENV}" in
    test|prod) ;;
    *) err "--env must be one of: test | prod  (got '${ENV}')"; exit 1 ;;
esac
# ENV=prod pins first-party :dev image tags to RELEASE_TAG at bake time; refuse a
# floating or malformed tag NOW, not after the emerge phase (scripts/_prod-gate-lib.sh).
if [ "${ENV}" = "prod" ]; then
    prod_gate_validate_release_tag "${RELEASE_TAG}" || exit 1
fi

# ── Validate the release-state posture (baked into the image) ─────────────
case "${RELEASE_STATE}" in
    internal|public) ;;
    *) err "--release-state must be one of: internal | public  (got '${RELEASE_STATE}')"; exit 1 ;;
esac
if [ "${ENV}" = "prod" ]; then
    # LOUD announced banner — a prod image bakes the REAL public domain and
    # expects Cloudflare/OAuth/SMTP creds from the keys USB.
    echo -e "${RED}${BOLD}"
    echo "############################################################################"
    echo "##                                                                        ##"
    echo "##   BUILDING PROD IMAGE for ${CLUSTER_DOMAIN}"
    echo "##                                                                        ##"
    echo "##   - bakes the REAL public domain (no .test wildcard DNS authority)     ##"
    echo "##   - Cloudflare / external-dns / ACME go-live app is KEPT (creds: USB)  ##"
    echo "##   - OAuth / SMTP expected from the keys USB                            ##"
    echo "##   - internal cluster-CA TLS still applies (ACME is additive)           ##"
    echo "##                                                                        ##"
    echo "##   For a LAN test image use:  --env test  (or 'make local')             ##"
    echo "##                                                                        ##"
    echo "############################################################################"
    echo -e "${RESET}"
else
    info "Build ENV: test (LAN-first; cluster wildcard DNS; cloudflared/ACME pruned)"
fi

# Derived paths
# BUILD_ROOT = the per-arch heavy build tree under WORK_DIR (default
# WORK_DIR/snap-build-pi5). The sysroot, ISO staging, distfiles, pkgdir, seed
# tarball and emerge caches all live here so the aarch64 build never collides
# with the amd64 build that shares the same WORK_DIR. Finished PRODUCTS
# (.img/.iso/.fs.tar.xz/stage4) still go to WORK_DIR (see STAGE4_TARBALL/IMG_PATH
# below) so build-all-roles.sh + the Makefile + make-keys-usb keep finding them.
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
# The rpi5 builder serves THREE boards that differ only in -mcpu (a76/a72/a53), so
# its pool key follows --board, exactly like the per-board BUILD_SUBDIR default above.
case "${BOARD}" in
    rpi5) BOARD_POOL_KEY="snap-build-pi5" ;;
    rpi4) BOARD_POOL_KEY="snap-build-pi4" ;;
    rpi3) BOARD_POOL_KEY="snap-build-pi3" ;;
    *)    BOARD_POOL_KEY="snap-build-${BOARD}" ;;   # unreachable: select_board validated BOARD
esac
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
# Signed-kernel artifact cache root. Empty (⇒ every lookup MISSES, nothing stored) when
# --no-kernel-cache, HUGMESH_KERNEL_CACHE=off, or the shared root itself is off.
KERNEL_CACHE_ROOT="$(kc_root "${SHARED_ROOT}")"
SYSROOT="${BUILD_ROOT}/sysroot"
ISO_DIR="${BUILD_ROOT}/isoroot"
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

# Single, sortable UTC build stamp shared by EVERY artifact of this run, so the
# .img / .iso / stage4 / fs tarball all carry the same identifier. Computed once
# here at build start. Artifacts are named:
#   ${BRAND}-${BOARD}-arm64-${ROLE}-${ENV}-${BUILD_TS}.<ext>
# (${BOARD} is "rpi5" [DEFAULT], "rpi4", or "rpi3" [desktop-only] — the
#  ${BRAND}- prefix + role token keep the QEMU launchers' and flash-disk.sh's
#  generic 'hugmesh-*-<role>-*' autodetect glob matching regardless of
#  board; only launch-pi.sh's FIRST-preference rpi5-specific glob is
#  board-specific, and it falls through to that same generic pattern for a
#  --board rpi4/rpi3 artifact.)
BUILD_TS="$(date -u +%Y%m%dT%H%M%SZ)"
info "Build stamp: ${BUILD_TS} (UTC; brand=${BRAND}, env=${ENV})"

# Escape a value so it is safe to place on the REPLACEMENT (right-hand) side of a
# sed `s|LHS|RHS|` command that uses `|` as the delimiter. Without this a value
# containing the delimiter `|`, the match-reference metachar `&`, a backslash, or a
# newline can terminate the s-command, append an extra sed command, or inject a new
# line into the rendered artifact (config.txt/make.conf/01-firstboot.start, which
# are sourced/executed as root). Order matters: escape backslash FIRST, then `&`
# and the `|` delimiter, then forbid embedded newlines (defense-in-depth at the sink
# — the identity/brand vars are also allowlist-validated up front).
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

# Copies a file, replacing @@VAR@@ markers with shell variable values.
# Usage: render_template <src> <dst>
# All brand/domain/identity/kernel substitutions go through _sed_rep_escape so a
# value carrying sed metacharacters cannot corrupt or inject into the s-program.
# ── rpi_selinux_boot_variants <bootdir> ───────────────────────────────────────
# The Pi firmware has NO boot menu, so the SELinux entries the GRUB/extlinux images
# carry (#863 refute, blockers 3 and 4) are files on the FAT boot partition here:
#   cmdline-enforcing-test.txt  cmdline.txt + enforcing=1, used by tryboot.txt;
#   tryboot.txt                 config.txt + 'cmdline=cmdline-enforcing-test.txt'.
#                               Pi 4/5 firmware reads tryboot.txt INSTEAD of config.txt
#                               for ONE boot while its tryboot flag is set, then falls
#                               back on its own (a hang is cleared by a power cycle).
#                               The kernel sets that flag on a restart whose argument
#                               contains "tryboot". This image runs sysvinit, NOT systemd:
#                               `reboot "0 tryboot"` is a usage error there (halt.c:
#                               leftover args -> usage(), exit 1); the sysvinit spelling
#                               is `reboot -m "0 tryboot"` (LINUX_REBOOT_CMD_RESTART2 with
#                               that message). -m implies -f: it syncs and restarts
#                               WITHOUT running the shutdown runlevel.
#                               Pi 3 firmware has no tryboot and ignores the file;
#   cmdline-rescue.txt          cmdline.txt + enforcing=0. The permissive rescue: from
#                               any computer, add 'cmdline=cmdline-rescue.txt' as the
#                               last line of config.txt (see the note there).
# DERIVED from the FINAL cmdline.txt/config.txt, never templated separately, so a
# root= rewrite (build_img's PARTUUID, the installer's NVMe/LUKS seds) or a config
# edit can never leave them pointing at another root. Every writer that changes
# cmdline.txt or config.txt calls this again afterwards; the installer carries the
# same function (specs-rpi5/installer/install.sh) and the shell-suite pins both.
rpi_selinux_boot_variants() {
    local b="${1:?rpi_selinux_boot_variants: boot dir required}" base
    [ -s "${b}/cmdline.txt" ] && [ -s "${b}/config.txt" ] \
        || { err "rpi_selinux_boot_variants: ${b} has no cmdline.txt/config.txt"; return 1; }
    base="$(tr -d '\n' < "${b}/cmdline.txt")"
    case " ${base} " in
        *" enforcing="*) err "rpi_selinux_boot_variants: ${b}/cmdline.txt already carries enforcing= ('${base}')"; return 1 ;;
    esac
    printf '%s enforcing=0\n' "${base}" > "${b}/cmdline-rescue.txt" || return 1
    printf '%s enforcing=1\n' "${base}" > "${b}/cmdline-enforcing-test.txt" || return 1
    { cat "${b}/config.txt" \
      && printf '\n# tryboot.txt: config.txt for ONE boot while the firmware tryboot flag is set (SELinux\n# enforcing trial). Start it with: reboot -m "0 tryboot" (sysvinit; plain reboot takes no\n# argument). Regenerated from config.txt at build/install time.\n[all]\ncmdline=cmdline-enforcing-test.txt\n'; } \
        > "${b}/tryboot.txt" || return 1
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
        -e "s|@@RPI_KERNEL_IMG@@|$(_sed_rep_escape "${RPI_KERNEL_IMG}")|g" \
        -e "s|@@PCIE_LINE@@|$(_sed_rep_escape "${PCIE_LINE}")|g" \
        -e "s|@@VC4_OVERLAY_LINE@@|$(_sed_rep_escape "${VC4_OVERLAY_LINE}")|g" \
        -e "s|@@INITRAMFS_LINE@@|$(_sed_rep_escape "${INITRAMFS_LINE}")|g" \
        -e "s|@@BOARD_DESC@@|$(_sed_rep_escape "${BOARD_DESC}")|g" \
        -e "s|@@CONSOLE_UART@@|$(_sed_rep_escape "${CONSOLE_UART}")|g" \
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
        -e "s|@@CLIENT_USE@@|$(_sed_rep_escape "${CLIENT_USE}")|g" \
        -e "s|@@INPUT_DEVICES@@|$(_sed_rep_escape "${INPUT_DEVICES}")|g" \
        "${src}" > "${dst}"
}

# WiFi + Bluetooth are DISABLED BY DEFAULT (hardened posture). For each radio
# left OFF (ENABLE_WIFI / ENABLE_BLUETOOTH = false) we (a) blacklist its kernel
# modules in /etc/modprobe.d/ so they don't autoload (on the Pi 5 the onboard
# radio is the brcmfmac/Cypress chip + btbcm), and (b) drop a first-boot
# /etc/local.d action that rfkill-blocks it and (for WiFi) tells NetworkManager
# to leave wlan unmanaged. ETHERNET + the Tailscale tailnet are NEVER touched.
# Idempotent + best-effort at runtime (missing rfkill/nmcli = skipped).
harden_radios() {
    local sysroot="$1"
    mkdir -p "${sysroot}/etc/modprobe.d" "${sysroot}/etc/local.d" \
             "${sysroot}/etc/NetworkManager/conf.d"
    local bl="${sysroot}/etc/modprobe.d/hugmesh-radio-blacklist.conf"
    : > "${bl}"
    local act="${sysroot}/etc/local.d/02-radio-hardening.start"

    {
        echo "#!/bin/sh"
        echo "# Radio hardening (generated by build-rpi5-stage4.sh). WiFi/Bluetooth are"
        echo "# OFF by default; rfkill-block them at boot. Ethernet + tailnet untouched."
        echo "command -v rfkill >/dev/null 2>&1 || exit 0"
    } > "${act}"

    # ENABLE_WIFI=auto: a desktop user must be able to join Wi-Fi from the tray; only an explicit
    # ENABLE_WIFI=false (brand.conf / Studio "lock radios") keeps it hardened-off on a desktop.
    local _wifi="${ENABLE_WIFI}"
    if [ "${_wifi}" = "auto" ]; then case "${ROLE:-}" in desktop) _wifi=true;; *) _wifi=false;; esac; fi
    if [ "${_wifi}" != "true" ]; then
        {
            echo "# WiFi disabled by default (ENABLE_WIFI=false) — hardened posture."
            echo "blacklist cfg80211"
            echo "blacklist mac80211"
            echo "blacklist brcmfmac"
            echo "blacklist brcmutil"
        } >> "${bl}"
        {
            echo "rfkill block wifi 2>/dev/null || true"
            echo "command -v nmcli >/dev/null 2>&1 && nmcli radio wifi off 2>/dev/null || true"
        } >> "${act}"
        printf '[main]\n# WiFi disabled by default; managed=ethernet only.\n' \
            > "${sysroot}/etc/NetworkManager/conf.d/10-no-wifi.conf"
        info "WiFi DISABLED by default (rfkill block + blacklist + NM no-wifi). Re-enable with --enable-wifi."
    else
        info "WiFi ENABLED (--enable-wifi / ENABLE_WIFI=true)."
    fi

    if [ "${ENABLE_BLUETOOTH}" != "true" ]; then
        {
            echo "# Bluetooth disabled by default (ENABLE_BLUETOOTH=false) — hardened posture."
            echo "blacklist bluetooth"
            echo "blacklist btusb"
            echo "blacklist btbcm"
            echo "blacklist hci_uart"
        } >> "${bl}"
        echo "rfkill block bluetooth 2>/dev/null || true" >> "${act}"
        info "Bluetooth DISABLED by default (rfkill block + blacklist + no service). Re-enable with --enable-bluetooth."
    else
        info "Bluetooth ENABLED (--enable-bluetooth / ENABLE_BLUETOOTH=true)."
    fi

    echo "rm -f /etc/local.d/02-radio-hardening.start" >> "${act}"
    chmod +x "${act}"
    [ -s "${bl}" ] || echo "# (no radios blacklisted — both WiFi and Bluetooth enabled)" > "${bl}"
}

# Emit the first-boot grow policy file consumed by the growroot service. GROW=
# carries fill|none|<size>; the comment header documents the per-device overrides
# so an operator editing the copy on the FAT /boot needs no external docs.
write_growfs_conf() {
    local dest="$1"
    mkdir -p "$(dirname "${dest}")"
    cat > "${dest}" <<GROWFS_EOF
# growfs.conf — first-boot root-grow policy (read by the growroot service).
#   GROW=fill    grow the root to fill the WHOLE USB/SD/NVMe (DEFAULT)
#   GROW=none    do not grow; keep the compact flashed layout
#   GROW=<size>  cap the root filesystem, e.g. 16G, 12000M, 50% (% of device)
# Precedence (first wins): kernel cmdline growfs=<v> > this file on /boot >
#   /etc/growfs.conf (baked) > built-in fill. Edit this copy on the FAT /boot
#   partition to retune a single flashed medium without rebuilding the image.
GROW=${GROW_POLICY}
GROWFS_EOF
}

# ── ENV app-gate (deterministic prune of the BAKED apps/ tree) ─────────────
# Physically removing a YAML from the baked copy is the gate (no live-cluster
# conditional needed) — because specs/cluster/bootstrap/bootstrap.sh applies the
# BAKED ${CLUSTER_DIR}/apps tree one file at a time.
#
# ⚠ THAT WAS NOT TRUE BEFORE 2026-08-26, and this comment used to assert the
# opposite of the truth: it said ArgoCD "recurses specs/cluster/apps with
# recurse:true", which it did — from GITHUB, via app-of-apps.yaml, the only thing
# bootstrap.sh ever applied. Nothing read the baked tree, so every `rm -f` below
# edited a directory ArgoCD never looked at and the whole gate was INERT on a
# real device. Do not re-point bootstrap.sh at the repo-recursing root without
# reading specs/cluster/README.md "What the device syncs".
# Operates ONLY on ${SYSROOT}/var/lib/hugmesh/cluster/apps — never the repo.
#   prod => prune the LAN wildcard-DNS app (public DNS is authoritative instead).
#   test => prune the go-live cloudflared app (no Cloudflare/ACME on a LAN). The
#           LAN wildcard-DNS app is kept ONLY for a `.test` domain, so it can
#           never become authoritative for a real public domain (e.g. a default
#           ENV=test build still on hugmesh.net keeps neither edge).
# ── OPTIONAL-SERVICE gate ───────────────────────────────────────────────────
# gate_optional_services() and its _opt_* helpers/renderers (including the
# anubis ENV decision + public-ingress PoW reroute) now live in the SHARED
# scripts/_optional-services-lib.sh, sourced at the top of this file. They used
# to be duplicated here and in build-x86-host-stage4.sh; three divergences
# shipped in x86 images before the copies were merged (see the lib header).

# ============================================================================
# MANAGED BACKING SERVICES — gate_backing_services() + helpers. See
# specs/cluster/backing-services.yaml (the DECLARED contract; this is its
# executable twin — keep the case arms in sync). Applied AFTER
# gate_optional_services(). SELF-HOSTED IS THE DEFAULT: an EMPTY MANAGED_SERVICES
# selection returns immediately and the baked tree is byte-identical mainline
# (the #1 invariant). Managed mode, per selected id: prune the in-mesh workload
# app+manifests, repoint the consumer endpoint env value(s) at the operator-
# supplied endpoint, keep the ESO Secret names/Vault paths (creds ride the KEYS
# USB via gen-cluster-secrets, never argv/git). Fail-closed: unknown id / tier-3
# (docs-only) id / malformed endpoint => FATAL.
# ============================================================================
# Tier 1-2 ids (managed IS implemented). Tier 3 ids are mode-locked self-hosted.
_MGD_TIER12_IDS="velero-objectstore smtp kafka clickhouse federation-bundles postgres-admin-bff postgres-user-bff postgres-mod-bff postgres-forum-bff postgres-wiki-bff postgres-casdoor"
_MGD_TIER3_IDS="cassandra harbor vault-kv vault-pki"
_mgd_die() { echo "FATAL(managed-services): $1" >&2; exit 1; }
# The tier-3 blocker one-liner (WHY --managed-service <id> is refused in v1).
_mgd_tier3_blocker() {
    case "$1" in
        cassandra) echo "auth/TLS live only in the dark cassandra-hardening overlay; Keyspaces/Cosmos need TLS+SigV4 on 9142 with no live-path driver wiring";;
        harbor)    echo "registry host literal in ~30 kustomizations + dockerconfigjson + kaniko; robot-account Job has no ECR/ACR analog; 12h ECR tokens break static pull secrets; loses air-gap";;
        vault-kv)  echo "mechanical but broad: 1 ClusterSecretStore + ~90 remoteRef renames + writer re-point + drop vault-token seeding for IRSA — deferred wave";;
        vault-pki) echo "hardest: VaultDynamicSecret is Vault-only; needs a cert-manager re-architecture keeping <app>-mtls names; USB CA-custody has no managed analog";;
        *)         echo "tier-3 managed swap not implemented in v1";;
    esac
}
# Endpoint (RHS of id=endpoint) for a selected id; exit 1 if not selected.
_mgd_endpoint() {
    local want="$1" tok id
    for tok in ${MANAGED_SERVICES}; do
        id="${tok%%=*}"
        [ "${id}" = "${want}" ] && { printf '%s' "${tok#*=}"; return 0; }
    done
    return 1
}
# Rewrite a one-line JSON-6902 op's `value: "…"` in a BAKED apps/<n>.yaml, anchored
# on the LITERAL annotation-key segment of its `path`. Mirrors rewrite_idp_sysroot's
# approach for the idp-trust ops below, but anchored instead of swept-whole-tree,
# because the pg/kafka/clickhouse/velero/fed-bundles endpoints are per-service, not
# one global literal. Same single-line-op shape as the idp-issuer/idp-jwks ops.
_mgd_rewrite_op() {  # file annotation_key new_value
    local f="$1" key="$2" val="$3" val_e q
    [ -f "${f}" ] || return 0
    # Preserve whichever quote char the op's value already uses (single, so an
    # embedded literal `"` in the new value -- e.g. observability's ch.dsn
    # line, which IS itself `dsn: "clickhouse://..."` -- cannot collide; or
    # double, the common case). Matched GREEDILY to the LAST such quote on the
    # line (each op is one line ending `<quote> }`), so an embedded quote in
    # the NEW value never truncates the match early either.
    q="$(sed -nE "s#.*platform\\.hugmesh\\.net~1${key}, value: (.).*#\\1#p" "${f}" | head -1)"
    [ -n "${q}" ] || return 0
    val_e="$(_sed_rep_escape "${val}")"
    if [ "${q}" = "'" ]; then
        sed -i -E "s#(platform\\.hugmesh\\.net~1${key}, value: ').*('[[:space:]]*\\})#\\1${val_e}\\2#" "${f}"
    else
        sed -i -E "s#(platform\\.hugmesh\\.net~1${key}, value: \").*(\"[[:space:]]*\\})#\\1${val_e}\\2#" "${f}"
    fi
}
_mgd_selected()  { _mgd_endpoint "$1" >/dev/null 2>&1; }
_mgd_is_tier12() { case " ${_MGD_TIER12_IDS} " in *" $1 "*) return 0;; esac; return 1; }
_mgd_is_tier3()  { case " ${_MGD_TIER3_IDS} "  in *" $1 "*) return 0;; esac; return 1; }
# Fail-closed validation of the whole MANAGED_SERVICES selection.
validate_managed_services() {
    local tok id ep
    for tok in ${MANAGED_SERVICES}; do
        case "${tok}" in *=*) : ;; *) _mgd_die "'${tok}' is malformed — expected id=endpoint";; esac
        id="${tok%%=*}"; ep="${tok#*=}"
        [ -n "${id}" ] || _mgd_die "empty id in token '${tok}'"
        # Endpoint shape: non-empty and must carry a host (not a bare `:port`). Note
        # whitespace can't reach here — word-splitting already tokenises on it.
        [ -n "${ep}" ] || _mgd_die "'${id}' has an empty endpoint (id=endpoint required)"
        case "${ep}" in :*) _mgd_die "'${id}' endpoint '${ep}' has no host (bare :port)";; esac
        if _mgd_is_tier3 "${id}"; then
            _mgd_die "'${id}' is TIER-3 (mode-locked self-hosted, docs-only in v1) — $(_mgd_tier3_blocker "${id}"). See docs/MANAGED-SERVICES.md."
        fi
        _mgd_is_tier12 "${id}" || _mgd_die "unknown backing-service id '${id}'. Known tier-1/2: ${_MGD_TIER12_IDS}. Tier-3 (docs-only): ${_MGD_TIER3_IDS}."
    done
}
# Rewrite the `value: "…"` line immediately following `- name: <ENV>` in a k8s
# container env list (exact-name anchored so SPRING_R2DBC_URL != _USERNAME; FIRST
# occurrence only; a valueFrom block is left untouched).
_mgd_rewrite_env() {
    local f="$1" env="$2" val="$3"
    [ -f "${f}" ] || return 0
    awk -v env="${env}" -v val="${val}" '
        BEGIN{done=0}
        {
            if (!done && $0 ~ ("^[[:space:]]*- name: " env "[[:space:]]*$")) {
                print
                if ((getline nl) > 0) {
                    if (nl ~ /^[[:space:]]*value:[[:space:]]*/) {
                        match(nl, /^[[:space:]]*/); ind=substr(nl,1,RLENGTH)
                        print ind "value: \"" val "\""; done=1; next
                    } else { print nl; next }
                }
                next
            }
            print
        }' "${f}" > "${f}.tmp" && mv "${f}.tmp" "${f}"
}
# Per-service Postgres: repoint BOTH URLs (R2DBC + Liquibase), delete the DB app +
# manifests. Guarded on the consumer file existing (phpbb may have pruned it first).
# ALSO rewrites the pg-r2dbc-url/pg-liquibase-url ops in the consumer's OWN baked
# Application (apps/<n>-<svc>-api.yaml) — that Application IS applied from the
# baked tree (specs/cluster/bootstrap/bootstrap.sh), and its git-served
# kustomization.yaml carries a `replacements` block that copies those two
# idp-trust-carrier annotations onto SPRING_R2DBC_URL / SPRING_LIQUIBASE_URL at
# render time (same value-surface mechanism as the idp-issuer/idp-jwks ops; see
# issue #530 / #1070). The sed on the consumer MANIFEST below is kept (harmless,
# matches docs/README-MANAGED.md's honesty notes) but is NOT what ArgoCD serves —
# see PR #1070's body and docs/MANAGED-SERVICES.md.
_mgd_pg() {  # tree endpoint dbname consumer_manifest db_app db_manifest consumer_app
    local tree="$1" ep="$2" db="$3" cons="$4" dbapp="$5" dbman="$6" consapp="$7"
    _mgd_rewrite_env "${tree}/${cons}" SPRING_R2DBC_URL    "r2dbc:postgresql://${ep}/${db}"
    _mgd_rewrite_env "${tree}/${cons}" SPRING_LIQUIBASE_URL "jdbc:postgresql://${ep}/${db}"
    [ -n "${consapp}" ] && {
        _mgd_rewrite_op "${tree}/${consapp}" pg-r2dbc-url     "r2dbc:postgresql://${ep}/${db}"
        _mgd_rewrite_op "${tree}/${consapp}" pg-liquibase-url "jdbc:postgresql://${ep}/${db}"
    }
    rm -f  "${tree}/${dbapp}"
    rm -rf "${tree}/${dbman}"
}
# Casdoor PG: NO app prune (05-casdoor IS the IdP). Flip host+port+sslmode inside
# the single dataSourceName postgres:// URL (user:password@HOST:PORT/casdoor?sslmode=;
# the credentials are __TOKEN__ placeholders the initContainer renders), drop the bundled
# pg.yaml manifest + its kustomization line. Managed PG enforces TLS -> require.
# ALSO rewrites the pg-datasource op in the baked apps/05-casdoor.yaml — the
# git-served manifests/casdoor/kustomization.yaml copies that idp-trust-carrier
# annotation onto casdoor-app-conf's app.conf.template at the SAME delimiter='"'
# single-field slot the origin replacement uses (dataSourceName is the FIRST
# quoted string in the template, so index 1), the way #1070 did for `origin`.
_mgd_pg_casdoor() {  # tree endpoint(host[:port])
    local tree="$1" ep="$2" h p ds
    h="${ep%%:*}"; p="5432"; case "${ep}" in *:*) p="${ep##*:}";; esac
    local cm="${tree}/manifests/casdoor/app-conf-configmap.yaml"
    [ -f "${cm}" ] && sed -i -E "/dataSourceName/ { s#@[^@:/]+:[0-9]+/#@${h}:${p}/#; s#sslmode=[a-z-]+#sslmode=require#; }" "${cm}"
    ds="postgres://__CASDOOR_DB_USER__:__CASDOOR_DB_PASSWORD__@${h}:${p}/casdoor?sslmode=require"
    _mgd_rewrite_op "${tree}/apps/05-casdoor.yaml" pg-datasource "${ds}"
    rm -f "${tree}/manifests/casdoor/pg.yaml"
    _opt_drop_kustomize_line "${tree}/manifests/casdoor/kustomization.yaml" pg.yaml
}
# Velero BSL: rewrite bucket/region/s3Url in the FIRST YAML doc only (the VSL doc
# after '---' has its own region). endpoint=aws => real S3 (drop s3Url); else the
# S3-compatible URL. bucket/region from MANAGED_VELERO_{BUCKET,REGION} env.
_mgd_velero() {  # tree endpoint(aws|url)
    local tree="$1" ep="$2"
    local bsl="${tree}/manifests/velero/backupstoragelocation.yaml"
    local bucket="${MANAGED_VELERO_BUCKET:-hugmesh-backups}"
    local region="${MANAGED_VELERO_REGION:-us-east-1}"
    local s3url="${ep}"; [ "${ep}" = "aws" ] && s3url=""
    # ALSO the git-served reach (#1070 follow-up): velero-config's OWN baked
    # Application carries velero-bucket/velero-region/velero-s3-url carrier ops.
    # An empty s3url (endpoint=aws) is written as an empty string -- kustomize
    # replacements cannot DELETE the key the way the baked-copy sed below drops
    # the line, and an empty string is falsy to the aws plugin, same as absent.
    _mgd_rewrite_op "${tree}/apps/56-velero-config.yaml" velero-bucket   "${bucket}"
    _mgd_rewrite_op "${tree}/apps/56-velero-config.yaml" velero-region   "${region}"
    _mgd_rewrite_op "${tree}/apps/56-velero-config.yaml" velero-s3-url   "${s3url}"
    [ -f "${bsl}" ] || return 0
    awk -v bucket="${bucket}" -v region="${region}" -v s3url="${s3url}" '
        BEGIN{doc=0}
        /^---/ { doc++ }
        {
            if (doc==0) {
                if ($0 ~ /^[[:space:]]*bucket:[[:space:]]/) { match($0,/^[[:space:]]*/); print substr($0,1,RLENGTH) "bucket: " bucket; next }
                if ($0 ~ /^[[:space:]]*region:[[:space:]]/) { match($0,/^[[:space:]]*/); print substr($0,1,RLENGTH) "region: " region; next }
                if ($0 ~ /^[[:space:]]*s3Url:[[:space:]]/)  {
                    if (s3url=="") next
                    match($0,/^[[:space:]]*/); print substr($0,1,RLENGTH) "s3Url: " s3url; next
                }
            }
            print
        }' "${bsl}" > "${bsl}.tmp" && mv "${bsl}.tmp" "${bsl}"
}
# Insert a WHOLE new entry at the top of the spec.source.kustomize.patches list of
# a BAKED apps/<n>.yaml (#1478). _mgd_rewrite_op can only move an existing op's
# value, and a git-served `replacements` block can only overwrite a field that
# already exists; this is for a managed selection that must ADD fields the
# git-served manifest does not carry. Only called when that service is selected,
# so the default Application (and its render) stays byte-identical. Idempotent on
# the marker line. The block arrives on stdin, already indented for the list.
_mgd_insert_patch() {  # file marker < block
    local f="$1" marker="$2" blk
    blk="$(cat)"
    [ -f "${f}" ] || return 0
    grep -qF -- "${marker}" "${f}" && return 0
    grep -qE '^      patches:[[:space:]]*$' "${f}" \
        || _mgd_die "${f}: no spec.source.kustomize.patches list to insert into (${marker})"
    BLK="${blk}" awk '
        !done && /^      patches:[[:space:]]*$/ { print; print ENVIRON["BLK"]; done=1; next }
        { print }' "${f}" > "${f}.tmp" && mv "${f}.tmp" "${f}"
}
# Federation bundles: flip APP_BUNDLES_STORAGE=s3 + inject APP_BUNDLES_S3_* env
# after APP_BUNDLES_DIR (idempotent). endpoint = bucket | bucket@https://endpoint.
# Creds ride the AWS default chain (IRSA/env) — no static-key Secret.
_mgd_fed_bundles() {  # tree endpoint
    local tree="$1" ep="$2"
    local dep="${tree}/manifests/federation-api/deployment.yaml"
    local bucket="${ep%%@*}" endpoint=""
    case "${ep}" in *@*) endpoint="${ep#*@}";; esac
    local region="${MANAGED_FEDERATION_BUNDLES_REGION:-us-east-1}"
    # ALSO the git-served reach (#1478): ArgoCD renders federation-api from GIT,
    # where APP_BUNDLES_S3_* do not exist, so no replacements carrier can move
    # them. Insert a strategic-merge patch on the Deployment into the baked
    # Application (which IS applied from this tree), only for this selection.
    local q_b q_e q_r
    q_b="${bucket//\\/\\\\}";   q_b="${q_b//\"/\\\"}"
    q_e="${endpoint//\\/\\\\}"; q_e="${q_e//\"/\\\"}"
    q_r="${region//\\/\\\\}";   q_r="${q_r//\"/\\\"}"
    _mgd_insert_patch "${tree}/apps/29-federation-api.yaml" "MANAGED FEDERATION BUNDLES" <<EOF
        # MANAGED FEDERATION BUNDLES (_mgd_fed_bundles, #1478): inserted at build
        # time only when federation-bundles is selected; the default has no entry.
        - target: { group: apps, version: v1, kind: Deployment, name: hugmesh-federation-api }
          patch: |-
            apiVersion: apps/v1
            kind: Deployment
            metadata:
              name: hugmesh-federation-api
            spec:
              template:
                spec:
                  containers:
                    - name: hugmesh-federation-api
                      env:
                        - { name: APP_BUNDLES_STORAGE, value: "s3" }
                        - { name: APP_BUNDLES_S3_BUCKET, value: "${q_b}" }
                        - { name: APP_BUNDLES_S3_ENDPOINT, value: "${q_e}" }
                        - { name: APP_BUNDLES_S3_REGION, value: "${q_r}" }
EOF
    [ -f "${dep}" ] || return 0
    _mgd_rewrite_env "${dep}" APP_BUNDLES_STORAGE "s3"
    grep -q 'APP_BUNDLES_S3_BUCKET' "${dep}" && return 0
    awk -v bkt="${bucket}" -v ep="${endpoint}" -v rgn="${region}" '
        { print }
        /^[[:space:]]*- name: APP_BUNDLES_DIR[[:space:]]*$/ { match($0,/^[[:space:]]*/); nind=substr($0,1,RLENGTH); pend=1; next }
        pend==1 && /^[[:space:]]*value:/ {
            print nind "- name: APP_BUNDLES_S3_BUCKET";   print nind "  value: \"" bkt "\""
            print nind "- name: APP_BUNDLES_S3_ENDPOINT"; print nind "  value: \"" ep "\""
            print nind "- name: APP_BUNDLES_S3_REGION";   print nind "  value: \"" rgn "\""
            pend=0
        }' "${dep}" > "${dep}.tmp" && mv "${dep}.tmp" "${dep}"
}
# Bake /etc/hugmesh/backing-services.conf (id=endpoint list; NO creds) +
# README-MANAGED.md (the standing honesty notes) into the baked tree.
_mgd_bake_readme() {  # tree
    local tree="$1"; local rd="${tree}/README-MANAGED.md"
    { echo "# Managed backing services (this image)"; echo
      echo "This image points one or more in-mesh backing services at a hosted cloud"
      echo "endpoint. Self-hosted is the platform default; only the ids listed in"
      echo "\`/etc/hugmesh/backing-services.conf\` were repointed. Full runbooks:"
      echo "docs/MANAGED-SERVICES.md."; echo
      echo "## Selected"; echo
      local id ep
      for id in ${_MGD_TIER12_IDS}; do _mgd_selected "${id}" || continue; ep="$(_mgd_endpoint "${id}")"; echo "- \`${id}\` -> \`${ep}\`"; done
      echo
      echo "## Honesty notes (READ before relying on this image)"; echo
      echo "- **TLS delta:** in-mesh Postgres/ClickHouse run plaintext. Managed RDS /"
      echo "  Azure-PG / ClickHouse-Cloud enforce TLS — add \`?ssl=true&sslMode=require\`"
      echo "  to the URLs and the managed CA to each app's truststore OUT OF BAND. The"
      echo "  build repoints the HOST only; it does not invent TLS params (except the"
      echo "  Casdoor DSN sslmode, flipped to \`require\`)."
      echo "- **Role-split SQL:** each DB's \`initdb/10-roles.sh\` (owner + least-priv app"
      echo "  role) runs via docker-entrypoint-initdb.d and NEVER runs on RDS. Run that"
      echo "  role-split SQL against the managed DB by hand."
      echo "- **Citus:** federation-db + route-access-db need Citus (initdb/90-citus.sh)"
      echo "  which vanilla RDS lacks — they are NOT managed ids in v1 (Azure Cosmos DB"
      echo "  for PostgreSQL does have Citus)."
      echo "- **Creds:** operator-supplied only, delivered via ESO/Vault on the KEYS USB"
      echo "  (gen-cluster-secrets managed block). Never minted, never in this image."
    } > "${rd}"
}
gate_backing_services() {
    local tree="${SYSROOT}/var/lib/hugmesh/cluster"
    local apps="${tree}/apps"
    [ -d "${apps}" ] || return 0
    # #1 INVARIANT: empty selection => zero change. Tokens are WHITESPACE-separated
    # (all whitespace: space/tab/newline) — commas are LITERAL (a kafka endpoint is itself a comma-list of brokers).
    [ -z "${MANAGED_SERVICES//[[:space:]]/}" ] && return 0
    validate_managed_services
    local id ep churl hostport
    for id in ${_MGD_TIER12_IDS}; do
        _mgd_selected "${id}" || continue
        ep="$(_mgd_endpoint "${id}")"
        info "MANAGED_SERVICES: '${id}' -> '${ep}' — pruning in-mesh workload + repointing consumers"
        case "${id}" in
            postgres-admin-bff) _mgd_pg "${tree}" "${ep}" adminbff manifests/admin-bff-api/deployment.yaml apps/30-admin-bff-db.yaml manifests/admin-bff-db apps/31-admin-bff-api.yaml ;;
            postgres-user-bff)  _mgd_pg "${tree}" "${ep}" userbff  manifests/user-bff-api/deployment.yaml  apps/34-user-bff-db.yaml  manifests/user-bff-db  apps/37-user-bff-api.yaml ;;
            postgres-mod-bff)   _mgd_pg "${tree}" "${ep}" modbff   manifests/mod-bff-api/deployment.yaml   apps/32-mod-bff-db.yaml   manifests/mod-bff-db   apps/33-mod-bff-api.yaml ;;
            postgres-forum-bff) _mgd_pg "${tree}" "${ep}" forumbff manifests/forum-bff-api/deployment.yaml apps/38-forum-bff-db.yaml manifests/forum-bff-db apps/39-forum-bff-api.yaml ;;
            postgres-wiki-bff)  _mgd_pg "${tree}" "${ep}" wikibff  manifests/wiki-bff-api/deployment.yaml  apps/34a-wiki-bff-db.yaml manifests/wiki-bff-db apps/34b-wiki-bff-api.yaml ;;
            postgres-casdoor)   _mgd_pg_casdoor "${tree}" "${ep}" ;;
            kafka)
                _mgd_rewrite_env "${tree}/manifests/admin-bff-api/deployment.yaml" SPRING_KAFKA_BOOTSTRAP_SERVERS "${ep}"
                # ALSO the git-served reach (#1070 follow-up): admin-bff-api's OWN
                # baked Application carries a kafka-bootstrap carrier op.
                _mgd_rewrite_op "${tree}/apps/31-admin-bff-api.yaml" kafka-bootstrap "${ep}"
                rm -f "${apps}/35-analytics-kafka.yaml"; rm -rf "${tree}/manifests/analytics/kafka"
                ;;
            clickhouse)
                churl="${ep}"; case "${ep}" in *"://"*) ;; *) churl="https://${ep}";; esac
                _mgd_rewrite_env "${tree}/manifests/admin-bff-api/deployment.yaml" CLICKHOUSE_URL "${churl}"
                hostport="${ep#*://}"
                [ -f "${tree}/manifests/observability/deployment.yaml" ] && \
                    sed -i -E "s#(clickhouse://[^@]+@)[^/]+#\\1${hostport}#" "${tree}/manifests/observability/deployment.yaml"
                # ALSO the git-served reach (#1070 follow-up): admin-bff-api's OWN
                # baked Application carries a clickhouse-url carrier op, and
                # observability's OWN baked Application carries the FULL ch.dsn
                # line (uptrace-config's uptrace.yml blob is not a plain env var,
                # so the carrier holds the whole line, not just the hostport).
                _mgd_rewrite_op "${tree}/apps/31-admin-bff-api.yaml" clickhouse-url "${churl}"
                _mgd_rewrite_op "${tree}/apps/36-observability.yaml" clickhouse-dsn-line \
                    "  dsn: \"clickhouse://snap:\${CLICKHOUSE_PASSWORD}@${hostport}/uptrace?sslmode=disable\""
                rm -f "${apps}/35-analytics-clickhouse.yaml"; rm -rf "${tree}/manifests/analytics/clickhouse"
                ;;
            velero-objectstore) _mgd_velero "${tree}" "${ep}" ;;
            federation-bundles) _mgd_fed_bundles "${tree}" "${ep}" ;;
            smtp) : ;;  # pure creds/host via gen-cluster-secrets MAIL_*; recorded in the conf only
        esac
    done
    mkdir -p "${SYSROOT}/etc/hugmesh"
    { echo "# Managed backing services baked into this image (see docs/MANAGED-SERVICES.md)."
      echo "# Self-hosted is the default; only the ids below were repointed at a hosted endpoint."
      echo "# Format: <id>=<endpoint>  (creds are NOT here — they ride ESO/Vault via the KEYS USB)."
      for id in ${_MGD_TIER12_IDS}; do _mgd_selected "${id}" || continue; echo "${id}=$(_mgd_endpoint "${id}")"; done
    } > "${SYSROOT}/etc/hugmesh/backing-services.conf"
    chmod 644 "${SYSROOT}/etc/hugmesh/backing-services.conf"
    _mgd_bake_readme "${tree}"
    info "MANAGED_SERVICES: baked /etc/hugmesh/backing-services.conf + README-MANAGED.md"
}

# Parameterize the games-realm OIDC identity on GAMES_DOMAIN (rebrand_sysroot does
# not touch .games). Runs UNCONDITIONALLY and BEFORE rebrand so the default literal
# games.hugmesh.net composes with hugmesh.net->CLUSTER_DOMAIN; a custom
# GAMES_DOMAIN is rebrand-neutral. Fixes iss-strict games login on the subdomain default.
parameterize_games_domain() {
    local tree="${SYSROOT}/var/lib/hugmesh/cluster"
    [ -d "${tree}" ] || return 0
    local f n=0
    # The games-realm issuer host. A GAMES_DOMAIN in its own zone gets id.<GAMES_DOMAIN>.
    # The default games.<primary> gets the single-label games-id.<primary>, because
    # id.games.<primary> is two labels deep: the *.<primary> wildcard certificate does
    # not cover it and no wildcard route or tunnel rule matches it.
    local gid
    case "${GAMES_DOMAIN}" in
        games.hugmesh.net|"games.${CLUSTER_DOMAIN:-hugmesh.net}") gid="games-id.${GAMES_DOMAIN#games.}" ;;
        *) gid="id.${GAMES_DOMAIN}" ;;
    esac
    # URL-SCHEME-ANCHORED: only rewrite hugmesh.games when it is a HOST (right
    # after the // of https://...), so the games-realm origin/issuer/redirect/website
    # URLs flip to ${GAMES_DOMAIN} while the canonical IMAGE repo paths
    # (hugmesh/hugmesh.games-backend, .../hugmesh.games/backend) are
    # left untouched.
    while IFS= read -r -d '' f; do
        if grep -q '//id\.hugmesh\.games\|//hugmesh\.games\|: id\.hugmesh\.games$' "${f}" 2>/dev/null; then
            sed -i -E \
                -e "s|//id\\.hugmesh\\.games|//${gid}|g" \
                -e "s#^([[:space:]-]*(host|hostname): )id\\.hugmesh\\.games\$#\\1${gid}#" \
                -e "s|//hugmesh\\.games|//${GAMES_DOMAIN}|g" \
                "${f}"
            n=$((n+1))
        fi
    done < <(find "${tree}" -type f \( -name '*.yaml' -o -name '*.yml' -o -name '*.sql' \) -print0 2>/dev/null)
    info "Games domain: parameterized games host URLs -> ${GAMES_DOMAIN} in ${n} file(s)"
    # The host-only values ArgoCD reads (#530): the games issuer host in the
    # apps/06-casdoor-games.yaml op (and its carrier default in the baked
    # kustomization, so the baked copy agrees). The URL-shaped values carry a `//` and
    # were rewritten by the loop above; the portal host follows a custom GAMES_DOMAIN
    # below and rebrand_sysroot on the default.
    local ga
    for ga in "${tree}/apps/06-casdoor-games.yaml" "${tree}/manifests/casdoor-games/kustomization.yaml"; do
        [ -f "${ga}" ] && sed -i -E \
            "s#(games-issuer-host(, value)?: \")id\\.hugmesh\\.games\"#\\1${gid}\"#" "${ga}"
    done
    # If the operator set a CUSTOM GAMES_DOMAIN (e.g. the real <brand>.games TLD),
    # the games PUBLIC host (the portal Ingress + the tunnel rule) must follow
    # it; the default "games.hugmesh.net" otherwise composes with rebrand.
    if [ "${GAMES_DOMAIN}" != "games.hugmesh.net" ]; then
        local hf
        for hf in "${tree}/manifests/games-portal/ingress.yaml" "${tree}/manifests/cloudflared/configmap.yaml" \
                  "${tree}/apps/50-games.yaml" "${tree}/manifests/games/kustomization.yaml" \
                  "${tree}/apps/40-frontend.yaml" "${tree}/manifests/frontend/kustomization.yaml"; do
            if [ -f "${hf}" ]; then
                sed -i -E "s#games\\.hugmesh\\.net#${GAMES_DOMAIN}#g" "${hf}"
            fi
        done
        info "Games domain: custom GAMES_DOMAIN — games host rewritten to ${GAMES_DOMAIN}"
    fi
}

gate_env_apps() {
    local apps="${SYSROOT}/var/lib/hugmesh/cluster/apps"
    [ -d "${apps}" ] || return 0
    if [ "${ENV}" = "prod" ]; then
        rm -f "${apps}/09-lan-dns.yaml" && \
            info "ENV=prod: pruned LAN wildcard-DNS app 09-lan-dns.yaml from the baked tree"
        # Prune the ENV=test e2e harness, pin :dev tags and run the static
        # prod-hygiene self-check (scripts/_prod-gate-lib.sh). This used to exist
        # on x86 only, so ENV=prod Pi and Orange Pi node images shipped the
        # tier:test test-runner Application. RELEASE_TAG was checked right
        # after argument parsing (every builder that loads this function).
        prod_gate_cluster_tree "${SYSROOT}/var/lib/hugmesh/cluster" \
            "${RELEASE_TAG}" \
            "${SCRIPT_DIR}/scripts/validate-prod-hygiene.sh" \
            || { err "ENV=prod: the baked cluster tree is not clean for prod (see above); refusing to build a prod image"; exit 1; }
    else
        # ENV=test
        rm -f "${apps}/12-cloudflared.yaml" && \
            info "ENV=test: pruned go-live app 12-cloudflared.yaml from the baked tree"
        case "${CLUSTER_DOMAIN}" in
            *.test) info "ENV=test: LAN wildcard DNS authoritative for ${CLUSTER_DOMAIN}" ;;
            *) rm -f "${apps}/09-lan-dns.yaml" && \
                   warn "ENV=test but domain '${CLUSTER_DOMAIN}' is not .test — pruned 09-lan-dns.yaml so it cannot hijack a real domain (use brands/local.conf / 'make local' for a .test LAN build)" ;;
        esac
    fi

    # ── RELEASE_STATE gate (K8s-manifest enforcement — Layer 2 / the PRIMARY
    # mechanism; INDEPENDENT of the ENV=prod/test split above). RELEASE_STATE
    # is threaded from brand.conf like CLUSTER_DOMAIN (default "internal";
    # validated against CLUSTER_DOMAIN in generate-brand-repos.sh). A
    # RELEASE_STATE=internal build stays LAN/tailnet-only regardless of ENV,
    # so this block runs for BOTH branches above — which is why the prod
    # branch no longer `return`s early.
    #
    # This GENERALIZES the existing tailnet-only superadmin-gateway pattern
    # (apps/22-gateway-superadmin.yaml + tier-ingress.yaml's superadmin
    # carve-out) to the WHOLE brand: when not public, the public ingress
    # controller never ships at all, both public-facing gateways serve ONLY
    # the internal ingress class, and the tier-ingress NetworkPolicy admits
    # from the internal facade instead of the (now-absent) public one.
    #
    # Layer 3 (bake_host_firewall(), the host nftables backstop) is called
    # right after gate_env_apps() in the main build flow and enforces the
    # SAME posture independently, at the netfilter layer.
    if [ "${RELEASE_STATE:-internal}" != "public" ]; then
        local cluster="${SYSROOT}/var/lib/hugmesh/cluster"
        local netpol="${cluster}/manifests/networkpolicy/tier-ingress.yaml"

        # a) The public ingress controller Application never ships — nothing
        #    for a public IngressClass to bind to.
        rm -f "${apps}/10-ingress-nginx.yaml" && \
            info "RELEASE_STATE=internal: pruned the public ingress controller 10-ingress-nginx.yaml from the baked tree"

        # b) Both public-facing gateways (be/fe) are repointed to serve ONLY
        #    the internal ingress class (11-ingress-nginx-internal.yaml,
        #    pinned to the pki node) instead of the now-absent public class.
        local gw
        for gw in "${apps}/20-gateway-be.yaml" "${apps}/20-gateway-fe.yaml"; do
            [ -f "${gw}" ] && sed -i -E 's/^([[:space:]]*className: )nginx$/\1nginx-internal/' "${gw}"
        done
        info "RELEASE_STATE=internal: be/fe gateways repointed className nginx -> nginx-internal"
        # The games portal and the games-realm issuer have their own Ingresses.
        # ArgoCD renders them from git, so the live change is the one-line op in
        # each baked Application (#530); the manifest edit below only keeps the
        # baked copy honest for anything that applies it directly.
        local ga
        for ga in "${apps}/50-games.yaml" "${apps}/06-casdoor-games.yaml" "${apps}/57-assistant.yaml"; do
            [ -f "${ga}" ] && sed -i -E \
                's/(op: replace, path: \/spec\/ingressClassName, value: )nginx( \})/\1nginx-internal\2/' "${ga}"
        done
        local gi
        for gi in "${cluster}/manifests/games-portal/ingress.yaml" "${cluster}/manifests/casdoor-games/ingress.yaml" "${cluster}/manifests/assistant/ingress.yaml"; do
            if [ -f "${gi}" ]; then
                sed -i -E 's/^([[:space:]]*ingressClassName: )nginx$/\1nginx-internal/' "${gi}"
            fi
        done

        # c) tier-ingress.yaml's backend/frontend admit-lists currently let
        #    the PUBLIC ingress-nginx namespace in; with the public
        #    controller gone, admit from ingress-nginx-internal instead (the
        #    pki namespace already carries this exact carve-out — see (a)/(b)
        #    above and 22-gateway-superadmin.yaml).
        #    ArgoCD renders these policies from git, so the live change is the
        #    `replace` ops in the baked apps/08-networkpolicy.yaml (#530); the
        #    `test` ops beside them keep asserting the public name's position.
        [ -f "${apps}/08-networkpolicy.yaml" ] && sed -i -E \
            's/(op: replace, path: [^,]*kubernetes\.io~1metadata\.name, value: )ingress-nginx( \})/\1ingress-nginx-internal\2/' \
            "${apps}/08-networkpolicy.yaml"
        [ -f "${netpol}" ] && sed -i -E \
            -e 's/(kubernetes\.io\/metadata\.name: )ingress-nginx( \} \})/\1ingress-nginx-internal\2/' \
            -e 's/# public facade/# internal facade (RELEASE_STATE=internal)/' \
            "${netpol}" && \
            info "RELEASE_STATE=internal: tier-ingress.yaml admits ingress-nginx-internal instead of the public ingress-nginx"
    fi
}

# Layer 3 (defense-in-depth): host-level nftables backstop for RELEASE_STATE,
# INDEPENDENT of the K8s ingress-class/NetworkPolicy split in gate_env_apps()
# above and of firewalld (/etc/firewalld) — even if either is ever
# misconfigured, an internal-only device still refuses public 80/443 at the
# netfilter layer. Ships the reconcile agent (owns render + `nft -f` load,
# scoped to its OWN nftables table so firewalld's tables are untouched) + its
# OpenRC oneshot (ordered before containerd/kubelet/tailscaled — see the
# init.d depend()) + its 60s convergence cron UNCONDITIONALLY (core
# hardening, not opt-in — unlike the STAGED vpn/tor/domain reconciles). Also
# bakes /etc/hugmesh/release-state, parallel to the existing
# /etc/hugmesh/cluster-domain bake below. The FIRST-EVER ruleset load
# happens at first boot (the oneshot), rendered from this baked value + the
# (absent-by-default) go-live marker, so there is no separate build-time
# nftables.conf to keep in sync.
bake_host_firewall() {
    mkdir -p "${SYSROOT}/usr/sbin" "${SYSROOT}/usr/lib/hugmesh" "${SYSROOT}/etc/init.d" "${SYSROOT}/etc/cron.d" "${SYSROOT}/etc/hugmesh"
    cp "${SHARED_SPECS}/usr/sbin/hugmesh-firewall-reconcile"   "${SYSROOT}/usr/sbin/hugmesh-firewall-reconcile"
    chmod +x "${SYSROOT}/usr/sbin/hugmesh-firewall-reconcile"
    cp "${SHARED_SPECS}/etc/init.d/hugmesh-firewall-reconcile" "${SYSROOT}/etc/init.d/hugmesh-firewall-reconcile"
    chmod +x "${SYSROOT}/etc/init.d/hugmesh-firewall-reconcile"
    cp "${SHARED_SPECS}/etc/cron.d/hugmesh-firewall-reconcile" "${SYSROOT}/etc/cron.d/hugmesh-firewall-reconcile"
    # ── coturn public-TURN node firewall: the marker-gated opener/backstop for the
    #    OPT-IN coturn-public overlay (docs/COTURN.md §5). Baked unconditionally
    #    alongside the release-gate reconcile — inert-closed until an operator
    #    touches /etc/hugmesh/coturn-public on the relay node (then it lifts its
    #    own nftables backstop off 3478/5349 UDP+TCP + the 49152-49200/udp relay
    #    window; converges <=60s).
    #    ARM SPECIFIC: net-firewall/firewalld is a DELIBERATE EXCLUSION on this
    #    cross-compiled platform (specs-rpi5/portage/packages.list — the glib
    #    introspection bootstrap does not cross-compile), so the script's
    #    firewalld half self-skips on `command -v firewall-cmd` and the nftables
    #    table it owns is the WHOLE gate here — exactly as for the release gate.
    cp "${SHARED_SPECS}/usr/sbin/hugmesh-coturn-firewall"      "${SYSROOT}/usr/sbin/hugmesh-coturn-firewall"
    chmod +x "${SYSROOT}/usr/sbin/hugmesh-coturn-firewall"
    cp "${SHARED_SPECS}/etc/init.d/hugmesh-coturn-firewall"    "${SYSROOT}/etc/init.d/hugmesh-coturn-firewall"
    chmod +x "${SYSROOT}/etc/init.d/hugmesh-coturn-firewall"
    cp "${SHARED_SPECS}/etc/cron.d/hugmesh-coturn-firewall"    "${SYSROOT}/etc/cron.d/hugmesh-coturn-firewall"
    # ── Go-Live wizard: the human-facing effector of this same firewall-reconcile /
    #    release-state mechanism (driver writes /etc/hugmesh/go-live; reconcile
    #    converges <=60s). Baked unconditionally alongside reconcile — inert until the
    #    marker is written. Front-ends: -cli (thin CLI) and -menu (thin ncurses console).
    cp "${SHARED_SPECS}/usr/sbin/hugmesh-go-live"              "${SYSROOT}/usr/sbin/hugmesh-go-live"
    chmod +x "${SYSROOT}/usr/sbin/hugmesh-go-live"
    cp "${SHARED_SPECS}/usr/sbin/hugmesh-go-live-cli"          "${SYSROOT}/usr/sbin/hugmesh-go-live-cli"
    chmod +x "${SYSROOT}/usr/sbin/hugmesh-go-live-cli"
    cp "${SHARED_SPECS}/usr/sbin/hugmesh-go-live-menu"         "${SYSROOT}/usr/sbin/hugmesh-go-live-menu"
    chmod +x "${SYSROOT}/usr/sbin/hugmesh-go-live-menu"
    # The on-node mesh console (#1200): every node of this mesh, and ssh to one, from the
    # node's own provisioning (no Studio session folder).
    cp "${SHARED_SPECS}/usr/sbin/hugmesh-mesh-menu"            "${SYSROOT}/usr/sbin/hugmesh-mesh-menu"
    chmod +x "${SYSROOT}/usr/sbin/hugmesh-mesh-menu"
    cp "${SHARED_SPECS}/usr/lib/hugmesh/go-live-providers.sh"  "${SYSROOT}/usr/lib/hugmesh/go-live-providers.sh"
    # ── Cloud-deploy wizard: go-live's SIBLING driver+registry (plan/apply/status/
    #    destroy of a PACKAGED x86 image onto aws-ec2/azure-image/openshift-cnv/
    #    generic-qcow2). Baked beside the go-live set — inert until an operator runs
    #    it: plan is a pure offline render, apply/destroy are TTY-gated (no --yes).
    cp "${SHARED_SPECS}/usr/sbin/hugmesh-cloud-deploy"         "${SYSROOT}/usr/sbin/hugmesh-cloud-deploy"
    chmod +x "${SYSROOT}/usr/sbin/hugmesh-cloud-deploy"
    cp "${SHARED_SPECS}/usr/lib/hugmesh/cloud-deploy-providers.sh" "${SYSROOT}/usr/lib/hugmesh/cloud-deploy-providers.sh"
    echo "${RELEASE_STATE:-internal}" > "${SYSROOT}/etc/hugmesh/release-state"
    # ── Go-Live web-UI effector: the 4th front-end (admin-bff's web console) can only
    #    RECORD a signed intent (it runs in a pod, can't touch this host's filesystem);
    #    this agent is what actually drives the SAME driver's commit/rollback for a
    #    web-originated intent. Baked alongside the driver it depends on (harmlessly
    #    inert without it — same fail-closed gate as every reconcile agent: missing
    #    verify lib / node.env / baked pubkey -> keep cache, exit 0, apply nothing).
    cp "${SHARED_SPECS}/usr/sbin/hugmesh-go-live-reconcile"     "${SYSROOT}/usr/sbin/hugmesh-go-live-reconcile"
    chmod +x "${SYSROOT}/usr/sbin/hugmesh-go-live-reconcile"
    cp "${SHARED_SPECS}/usr/lib/hugmesh/golive-verify.sh"       "${SYSROOT}/usr/lib/hugmesh/golive-verify.sh"
    cp "${SHARED_SPECS}/etc/init.d/hugmesh-go-live-reconcile"   "${SYSROOT}/etc/init.d/hugmesh-go-live-reconcile"
    chmod +x "${SYSROOT}/etc/init.d/hugmesh-go-live-reconcile"
    cp "${SHARED_SPECS}/etc/cron.d/hugmesh-go-live-reconcile"   "${SYSROOT}/etc/cron.d/hugmesh-go-live-reconcile"
    # "Go live when ready" (#1201): inert without /etc/hugmesh/domain-go-live; acts only
    # on the public-edge node (hugmesh.net/backend=true), once per opted-in domain.
    cp "${SHARED_SPECS}/usr/sbin/hugmesh-go-live-at-ready"     "${SYSROOT}/usr/sbin/hugmesh-go-live-at-ready"
    chmod +x "${SYSROOT}/usr/sbin/hugmesh-go-live-at-ready"
    cp "${SHARED_SPECS}/etc/init.d/hugmesh-go-live-at-ready"   "${SYSROOT}/etc/init.d/hugmesh-go-live-at-ready"
    chmod +x "${SYSROOT}/etc/init.d/hugmesh-go-live-at-ready"
    cp "${SHARED_SPECS}/etc/cron.d/hugmesh-go-live-at-ready"   "${SYSROOT}/etc/cron.d/hugmesh-go-live-at-ready"
    info "RELEASE_STATE=${RELEASE_STATE:-internal}: baked the host nftables backstop (hugmesh-firewall-reconcile renders + loads the live ruleset at boot + every 60s) + the go-live wizard (driver/registry/CLI/ncurses front-ends) + the web-UI go-live effector (hugmesh-go-live-reconcile)"
}

# Rewrites the cluster GitOps payload + role markers from the default
# "hugmesh"/"hugmesh.net" naming to ${BRAND}/${CLUSTER_DOMAIN}/${ORG}.
# Internal install paths (/var/lib/hugmesh, /etc/hugmesh) and the
# provisioning JSON key are intentionally NOT touched (tool vendor namespace).
rebrand_sysroot() {
    if [ "${BRAND}" = "hugmesh" ] && [ "${CLUSTER_DOMAIN}" = "hugmesh.net" ] \
       && [ "${ORG}" = "hugmesh" ] && [ "${BRAND_TITLE}" = "HugMesh Systems" ]; then
        info "Branding: default (hugmesh) — no rebrand"
        return 0
    fi
    banner "Rebranding baked config -> brand=${BRAND} domain=${CLUSTER_DOMAIN} org=${ORG}"
    local org_lc; org_lc="$(echo "${ORG}" | tr '[:upper:]' '[:lower:]')"
    # Harbor image-project segment (registry.<host>/<project>/<svc>). Defaults to the
    # brand; the HARBOR_PROJECT env is a first-class seam for a differently-named project.
    local _hproj; _hproj="$(_sed_rep_escape "${HARBOR_PROJECT:-${BRAND}}")"
    # All of these land on the REPLACEMENT side of `sed s|..|VALUE|` across the baked
    # cluster tree (configs that later execute on the device); escape sed metacharacters
    # so a tainted brand/domain/org/title/games-domain cannot inject a second sed
    # command or corrupt output — matches every other build-*-stage4.sh builder (issue
    # #491; this builder previously interpolated these five raw).
    local _btitle _org _games _domain _brand
    _btitle="$(_sed_rep_escape "${BRAND_TITLE}")"
    _org="$(_sed_rep_escape "${ORG}")"
    _games="$(_sed_rep_escape "${GAMES_DOMAIN}")"
    _domain="$(_sed_rep_escape "${CLUSTER_DOMAIN}")"
    _brand="$(_sed_rep_escape "${BRAND}")"
    local roots=("${SYSROOT}/var/lib/hugmesh/cluster" "${SYSROOT}/etc/hugmesh")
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
            -e "s|//id\.hugmesh\.games|//id.${_games}|g" \
            -e "s|//hugmesh\.games|//${_games}|g" \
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
    done < <(find "${roots[@]}" -type f -print0 2>/dev/null)
    info "Rebrand complete (compound names like '${BRAND}-host-shell' may want review)."
}

# ── Mesh-node IdP external mode (I6.3) — the baked-tree passes ────────────────
# Byte-identical mirrors of build-x86-host-stage4.sh's four functions: all are
# self-guarding no-ops for the casdoor default (byte-identity) and for absent
# trees; the ONE call site (apply_idp_external) runs AFTER rebrand_sysroot so the
# issuer literals already read id.<CLUSTER_DOMAIN>. Extracted + fixture-tested by
# tests/scripts/test-idp-builder-functions.sh — never a real build.
bake_idp_conf() {
    [ "${IDP}" = "casdoor" ] && return 0
    mkdir -p "${SYSROOT}/etc/hugmesh"
    cat > "${SYSROOT}/etc/hugmesh/idp.conf" <<EOF
# Identity provider this image's services TRUST (--idp; docs/IDENTITY-PROVIDERS.md).
# PUBLIC identifiers only — client SECRETS ride KEYS/Vault provisioning, never here.
provider=${IDP}
issuer=${IDP_ISSUER}
client_id=${IDP_CLIENT_ID}
jwks_uri=${IDP_JWKS}
EOF
    chmod 0644 "${SYSROOT}/etc/hugmesh/idp.conf"
    info "IdP: baked /etc/hugmesh/idp.conf (provider=${IDP}, 0644, no secrets)"
}

# ── Mesh secrets store (issue #224): bake the Vault connection facts ──────────
# "" (the default) = offline/USB-only delivery: a byte no-op. A set --vault-addr
# writes /etc/hugmesh/vault.conf (0644; address + KV mount + base path — NEVER a
# token: the token and unseal key ride the KEYS stick) so keys-provision's
# provision_vault() has a Vault to seed the External Secrets Operator from even
# when the stick's provision.json carries no .vault block (a manifest block still
# wins). Cluster-NODE only: a client desktop runs no ESO, so the flag is warn-
# dropped there (the loud-harmless-no-op convention). Small + dependency-light on
# purpose (the bake_idp_conf idiom): studio/tests/test_vault_config.py extracts
# this function and the --vault-* parser arms verbatim, drives them with the
# Studio's own emitted argv against a fixture sysroot, and reads the address
# back out of the baked file — never a real build. It also pins that the two
# path lines are DERIVED: no argv and no brand profile can move them (#285).
bake_vault_conf() {
    [ -n "${VAULT_ADDR}" ] || return 0
    if ${ROLE_CLIENT}; then
        warn "--vault-addr given for a client role (${ROLE}); Vault/ESO seeding is a cluster-NODE first-boot step — ignoring."
        return 0
    fi
    # DERIVED, never operator input (#285, decision 22 on #347). The mount is the
    # literal the shipped ClusterSecretStore pins; the base path is the brand slug,
    # which is what the WRITER (BASE="${BRAND:-hugmesh}" in
    # scripts/gen-cluster-secrets.sh) writes under. The cluster's ExternalSecrets
    # read the literal hugmesh/<service> regardless — see the header note.
    local _mount="${VAULT_KV_MOUNT_FIXED}"
    local _base="${BRAND}"
    # _validate_vault now only ever sees --vault-addr / --vault-external-addr, so the
    # brand-derived base path is the ONE value that reaches this file without passing
    # through a flag check. Re-check it here against the same allowlist: a brand slug
    # is already path-shaped everywhere else, so this is fail-closed belt-and-braces,
    # not a new constraint. There is no --vault-base-path to recommend any more — a
    # brand slug that is not path-shaped is a --brand problem.
    [[ "${_base}" =~ ${_VAULT_PATH_RE} ]] \
        || { err "vault base path '${_base}' (derived from --brand) is not a plain Vault path (allowlist [A-Za-z0-9._/-], max 128) — fix --brand"; exit 1; }
    mkdir -p "${SYSROOT}/etc/hugmesh"
    cat > "${SYSROOT}/etc/hugmesh/vault.conf" <<EOF
# HashiCorp Vault this node seeds its External Secrets Operator from at first boot
# (--vault-addr; keys-provision provision_vault). CONNECTION FACTS ONLY — the token
# and unseal key come off the KEYS stick (vault/token, vault/unseal-key), never the
# image. A .vault block in the stick's provision.json overrides every value here.
# VAULT_KV_MOUNT / VAULT_BASE_PATH are DERIVED facts, not settings. The MOUNT is
# pinned in the shipped ClusterSecretStore (manifests/external-secrets/
# secretstore.yaml), which ArgoCD re-applies from git on every reconcile. The BASE
# PATH is the brand slug, i.e. the WRITER side that scripts/gen-cluster-secrets.sh
# writes under; the cluster's ExternalSecrets read the LITERAL hugmesh/<service>, so
# for a brand other than "hugmesh" these two sides DISAGREE (a gap that pre-dates
# #285). Editing these lines on the node re-points NOTHING; they are written so the
# first-boot log names the paths this image was built for.
VAULT_ADDR=${VAULT_ADDR}
VAULT_KV_MOUNT=${_mount}
VAULT_BASE_PATH=${_base}
EOF
    # OMIT-WHEN-EMPTY (issue #335): the external address appends a line only when the
    # operator set one, so a build that never named it produces the pre-#335 file byte
    # for byte — the same rule the flag itself follows on the argv.
    [ -z "${VAULT_EXTERNAL_ADDR:-}" ] || cat >> "${SYSROOT}/etc/hugmesh/vault.conf" <<EOF
# The SAME Vault reached from OUTSIDE the mesh (--vault-external-addr). RECORDED for
# operators and out-of-cluster tooling: keys-provision seeds from VAULT_ADDR and does
# not read this key.
VAULT_EXTERNAL_ADDR=${VAULT_EXTERNAL_ADDR}
EOF
    chmod 0644 "${SYSROOT}/etc/hugmesh/vault.conf"
    info "Vault: baked /etc/hugmesh/vault.conf (address=${VAULT_ADDR} mount=${_mount} base=${_base}; 0644, no secrets)"
}

rewrite_idp_sysroot() {
    # The idp-aware pass AFTER rebrand_sysroot: re-point every issuer literal
    # (https://id.<CLUSTER_DOMAIN>, incl. the @@CLUSTER_DOMAIN@@ first-boot
    # template form) at the external issuer, and every in-cluster/derived JWKS pin
    # at the external JWKS. JWKS rules run FIRST so the issuer rule cannot
    # half-rewrite a jwks URL into <external-issuer>/.well-known/jwks.
    [ "${IDP}" = "casdoor" ] && return 0
    local iss_e jwks_e dom_re f n=0
    iss_e="$(_sed_rep_escape "${IDP_ISSUER}")"
    jwks_e="$(_sed_rep_escape "${IDP_JWKS}")"
    dom_re="${CLUSTER_DOMAIN//./\\.}"
    while IFS= read -r -d '' f; do
        if grep -qE "https://id\.(${dom_re}|@@CLUSTER_DOMAIN@@)|/\.well-known/jwks" "${f}" 2>/dev/null; then
            sed -i -E \
                -e "s|https?://casdoor[A-Za-z0-9.:_-]*/\.well-known/jwks|${jwks_e}|g" \
                -e "s|https://id\.${dom_re}/\.well-known/jwks|${jwks_e}|g" \
                -e "s|https://id\.@@CLUSTER_DOMAIN@@/\.well-known/jwks|${jwks_e}|g" \
                -e "s|https://id\.${dom_re}|${iss_e}|g" \
                -e "s|https://id\.@@CLUSTER_DOMAIN@@|${iss_e}|g" \
                "${f}"
            n=$((n+1))
        fi
    done < <(find "${SYSROOT}/var/lib/hugmesh/cluster" "${SYSROOT}/etc/hugmesh" -type f -print0 2>/dev/null)
    info "IdP: rewrote issuer -> ${IDP_ISSUER} + JWKS pins -> ${IDP_JWKS} in ${n} file(s)"
}

gate_casdoor_apps() {
    # External provider: the built-in Casdoor deployment must NOT ride along —
    # prune its ArgoCD apps + manifest trees from the baked GitOps payload
    # (same rm-from-the-baked-copy design as gate_env_apps/gate_optional_services;
    # the repo itself is never touched).
    [ "${IDP}" = "casdoor" ] && return 0
    local tree="${SYSROOT}/var/lib/hugmesh/cluster"
    [ -d "${tree}" ] || return 0
    rm -f "${tree}/apps/05-casdoor.yaml" "${tree}/apps/06-casdoor-games.yaml"
    rm -rf "${tree}/manifests/casdoor" "${tree}/manifests/casdoor-games"
    info "IdP: external provider — gated the built-in Casdoor apps/manifests out of the baked tree"
}

write_idp_readme() {
    [ "${IDP}" = "casdoor" ] && return 0
    mkdir -p "${SYSROOT}/etc/hugmesh"
    cat > "${SYSROOT}/etc/hugmesh/README-IDP.md" <<EOF
# External identity provider (--idp ${IDP})

This image was built to TRUST an external OIDC provider:

  provider:  ${IDP}
  issuer:    ${IDP_ISSUER}
  client id: ${IDP_CLIENT_ID}
  jwks:      ${IDP_JWKS}

What that changed in this image:
  * /etc/hugmesh/idp.conf carries provider/issuer/client_id/jwks_uri (no secrets).
  * The baked cluster tree's issuer literals (https://id.<cluster-domain>) and
    in-cluster JWKS pins were rewritten to the values above, so resource servers
    VALIDATE tokens minted by your provider.
  * The built-in Casdoor applications/manifests were removed from the GitOps tree.

What does NOT work with an external provider (Casdoor-only until the service
repos grow provider support — full table: docs/IDENTITY-PROVIDERS.md in the
generator repo):
  * The native first-party /bff/login leg (user-bff drives Casdoor's proprietary
    POST /api/login; an external provider needs a browser front-channel).
  * MFA step-up stamping (mfa_satisfied is written via the Casdoor API).
  * The roles/permissions/groups token model — headscale allowed_groups, Harbor
    oidc_group_claim, the desktop-sudo mapper all read Casdoor-shaped claims.
  * signup-gate and the role-membership sync jobs (Casdoor REST API callers).
  * JWKS egress: the pki-namespace NetworkPolicy only allows in-cluster JWKS —
    HTTPS egress to your provider needs an egress-policy change on the cluster.
EOF
    chmod 0644 "${SYSROOT}/etc/hugmesh/README-IDP.md"
    info "IdP: dropped /etc/hugmesh/README-IDP.md (the honest external-mode limits note)"
}

apply_idp_external() {
    [ "${IDP}" = "casdoor" ] && return 0
    bake_idp_conf
    rewrite_idp_sysroot
    gate_casdoor_apps
    write_idp_readme
}

# ── --print-plan: emit the resolved plan and exit BEFORE ANY mutation ──────────
# Runs AFTER full arg parsing / role+env+grow validation / the optional-services
# resolution (all/exclude/opt-in folds) / allowlist checks, but BEFORE the prereq
# probes, the host package.use pre-seed, mkdir, the tee-redirect, network fetches
# or any sysroot write. No root required. One stable KEY=VALUE per line (grep
# '^PLAN_'); exit 0. Invalid role/flag combos never reach this point — the
# validation above already exited non-zero, which is exactly what the
# tests/build-matrix harness relies on. NO secrets are echoed here.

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
dc_validate "build-rpi5" arm64 "${ROLE_CLIENT}" false "LXDE" "" "${LOCAL_USER:-${DEFAULT_USER}}" \
    || { err "Desktop-step flags rejected (see above)"; exit 1; }
PACKAGES_ADD="$(dc_fold_packages_add "${PACKAGES_ADD}")"
_validate_pkg_atoms --packages-add  "${PACKAGES_ADD}"
_validate_pkg_atoms --packages-drop "${PACKAGES_DROP}"
# Tier-1 mandatory atoms (base + role class). Dropping one is rejected (Decision #5:
# tier-2 defaults are droppable; tier-1 essentials are hard-locked).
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
    _plan BUILDER            "build-rpi5-stage4.sh"
    # PLATFORM doubles as the board id (rpi5 [DEFAULT] | rpi4 | rpi3) — reusing
    # this existing key (rather than adding a new PLAN_BOARD key) keeps
    # --print-plan output for the DEFAULT board (no --board flag) BYTE-IDENTICAL
    # to before this axis existed: BOARD defaults to the literal string "rpi5",
    # so this line's value is unchanged unless --board rpi4/rpi3 is explicitly
    # passed.
    _plan PLATFORM           "${BOARD}"
    _plan ARCH               "arm64"
    _plan ROLE               "${ROLE}"
    _plan ENV                "${ENV}"
    _plan DESKTOP            "${DESKTOP}"   # 'light' for --role desktop, else headless
    _plan GPU_DRIVER         "none"   # VideoCore (V3D/VC4); no discrete-GPU driver matrix on any RPi board
    _ARTS="stage4.tar.xz"
    ${BUILD_IMG} && _ARTS="${_ARTS},img"
    ${BUILD_ISO} && _ARTS="${_ARTS},iso"
    ${BUILD_TAR} && _ARTS="${_ARTS},fs.tar.xz"
    _plan ARTIFACTS          "${_ARTS}"
    _plan ARTIFACT_PREFIX    "${BRAND}-${BOARD}-arm64-${ROLE}-${ENV}-<timestamp>"
    _plan WORK_DIR           "${WORK_DIR}"
    # Per-board heavy-tree dir + binpkg pool (SIGILL isolation): rpi5/rpi4/rpi3
    # resolve to snap-build-pi5/-pi4/-pi3 so their -mcpu-specific binpkgs NEVER
    # cross. Additive PLAN_ keys (grep -qx consumers unaffected); also the
    # machine-greppable seam the Lane-2 board-distinctness test probes.
    _plan BUILD_SUBDIR       "${BUILD_SUBDIR}"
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
    _plan KERNEL_CACHE       "${KERNEL_CACHE_ROOT:-off}"
    # Prebuild mode (shared-binpkg): 1 ⇒ populate PKGDIR then exit before image
    # assembly. Additive PLAN_ key.
    _plan PACKAGES_ONLY      "$(${PACKAGES_ONLY} && echo 1 || echo 0)"
    _plan JOBS               "${JOBS}"
    _plan BRAND              "${BRAND}"
    _plan CLUSTER_DOMAIN     "${CLUSTER_DOMAIN}"
    _plan SUPERDOMAIN        "${SUPERDOMAIN}"
    domain_idp_plan_line   # PLAN_DOMAIN_IDP=<own domains>; prints nothing when none (#509)
    domain_favicon_plan_line   # PLAN_DOMAIN_FAVICON=<domains>; prints nothing when none (#1587)
    home_domain_plan_line   # PLAN_HOME_DOMAIN=<domain>; prints nothing without --home-domain (#1643)
    page_editors_plan_line   # PLAN_PAGE_EDITORS=<repos>; prints nothing when none (#1609)
    domain_golive_plan_line   # PLAN_DOMAIN_GO_LIVE=<domain>:<provider>,...; nothing when none (#1201)
    trust_ca_plan_line   # PLAN_TRUST_CA=<in-image names>; nothing without --trust-ca (#588)
    _plan HOSTNAME           "${HOSTNAME}"
    _plan K8S                "$(${ROLE_CLIENT} && echo none || node_role_k8s_topology "${ROLE}")"
    # Additive keys, printed only when --ram-gb was given (every pre-existing plan
    # stays byte-identical): the declared RAM and this role's floor.
    if [ -n "${RAM_GB}" ] && ! ${ROLE_CLIENT} && [ "${ROLE}" != "generic" ]; then
        _plan RAM_GB             "${RAM_GB}"
        _plan RAM_FLOOR_GB       "$(hugmesh_role_min_ram_gb "${ROLE}")"
    fi
    _plan OPTIONAL_SERVICES  "$(${ROLE_CLIENT} && echo "n/a (role=desktop; no cluster GitOps tree baked)" || echo "${OPTIONAL_SERVICES:-none}")"
    # Additive PLAN_ key (grep -qx consumers unaffected): what the tor NODE gates will
    # do, from the SAME predicate + arrays they call — `off`, or the packages and
    # runlevel services a tor-selected node image carries.
    _plan TOR_ONION          "$(_tor_node_selected && echo "on packages=${TOR_NODE_PACKAGES[*]} services=${TOR_NODE_SERVICES[*]}" || echo off)"
    tor_domains_plan_line "$(_tor_node_selected && echo on || echo off)"   # PLAN_TOR_DOMAINS=<slugs>, PLAN_TOR_DEVICE=<slug>; nothing without --tor-domain/--tor-device (#582, #1642)
    _plan MESH               "$(${SKIP_MESH} && echo skip || echo "headscale=${HEADSCALE_VERSION},tailscale=$(${SKIP_TAILSCALE} && echo skip || echo "${TAILSCALE_VERSION}")")"
    _plan IDP                "${IDP}"
    _plan IDP_ISSUER         "${IDP_ISSUER:-none}"
    _plan IDP_CLIENT_ID      "${IDP_CLIENT_ID:-none}"
    _plan IDP_JWKS           "${IDP_JWKS:-none}"
    _plan STANDALONE         "${STANDALONE}"
    _plan SSO                "$(${SKIP_SSO} && echo off || echo casdoor-oidc)"
    _plan SSO_ISSUER         "$(${SKIP_SSO} && echo none || echo "${SSO_ISSUER:-https://id.${CLUSTER_DOMAIN}}")"
    _plan LOCAL_USER         "${LOCAL_USER:-$DEFAULT_USER}"
    _plan LOCAL_PASS         "$([ -n "${LOCAL_PASSHASH}" ] && echo REDACTED || echo none)"
    _plan ENCRYPT_ROOT       "${ENCRYPT_ROOT}"
    _plan LUKS_PASS          "$([ -n "${LUKS_PASS}" ] && echo REDACTED || echo none)"
    # KERNEL fragment enumeration: rp1-pi5.config's split-out from
    # hardened-k8s.config is deliberately NOT named here for --board rpi5 (the
    # DEFAULT) — this exact string must stay byte-identical to the pre-Phase-6
    # output. It IS genuinely applied at kernel-build time (see the
    # _kernel_fragments array below) and IS named in the final build summary
    # banner, which has no such constraint. bcm2711-pi4.config IS named here for
    # --board rpi4, and bcm2837-pi3.config for --board rpi3 (both non-default
    # invocations, free to look different/board-aware).
    _kernel_plan_desc="hardened-k8s.config"
    [ "${BOARD}" = "rpi4" ] && _kernel_plan_desc="${_kernel_plan_desc} + bcm2711-pi4.config"
    [ "${BOARD}" = "rpi3" ] && _kernel_plan_desc="${_kernel_plan_desc} + bcm2837-pi3.config"
    ${ROLE_CLIENT} && _kernel_plan_desc="${_kernel_plan_desc} + desktop.config"
    _plan KERNEL             "raspberrypi-arm64 (defconfig=${RPI_DEFCONFIG} + ${_kernel_plan_desc})"
    _plan FLAGS_EFFECTIVE    "env=${ENV} img=${BUILD_IMG} iso=${BUILD_ISO} tar=${BUILD_TAR} img_size=${ROOT_MiB} grow=${GROW_POLICY} sd_only=${SD_ONLY} compress=${COMPRESS_IMG} compress_level=${COMPRESS_LEVEL} resume=${RESUME} skip_kernel=${SKIP_KERNEL} skip_mesh=${SKIP_MESH} skip_tailscale=${SKIP_TAILSCALE} pcie_gen3=${PCIE_GEN3} permit_root_login=${PERMIT_ROOT_LOGIN} enable_wifi=${ENABLE_WIFI} enable_bluetooth=${ENABLE_BLUETOOTH} enable_games=${ENABLE_GAMES} standalone=${STANDALONE} encrypt_root=${ENCRYPT_ROOT}"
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
    # Read package list from spec file, stripping comments and blanks
    mapfile -t STAGE4_PACKAGES < <(
        grep -v '^\s*#' "${SPECS_DIR}/portage/packages.list" | grep -v '^\s*$'
    )

    # k8s cluster-node roles get the containerd/kubelet/kubeadm stack; --role desktop
    # (ROLE_CLIENT) gets the lean LXDE client stack instead — never both.
    if ! ${ROLE_CLIENT}; then
        _rsp_info "K8s cluster role — appending packages-k8s.list (containerd + kubeadm node set)"
        mapfile -t -O "${#STAGE4_PACKAGES[@]}" STAGE4_PACKAGES < <(
            grep -v '^\s*#' "${SPECS_DIR}/portage/packages-k8s.list" | grep -v '^\s*$')
    else
        _rsp_info "Desktop role — appending packages-desktop.list (lean LXDE client set)"
        mapfile -t -O "${#STAGE4_PACKAGES[@]}" STAGE4_PACKAGES < <(
            grep -v '^\s*#' "${SPECS_DIR}/portage/packages-desktop.list" | grep -v '^\s*$')
    fi

    # Egress VPN (DEFAULT-OFF optional service): the node packages.list always lists
    # net-vpn/wireguard-tools + net-vpn/openvpn, but they are ONLY needed when the
    # egress-vpn service is selected. PRUNE them from the install set otherwise so an
    # image that does not use the VPN does not carry wg-quick/openvpn (parity with the
    # gate that prunes the cluster apps of an unselected slug).
    if ! _opt_selected egress-vpn; then
        _kept=()
        for _pkg in "${STAGE4_PACKAGES[@]}"; do
            case "${_pkg}" in
                net-vpn/wireguard-tools|net-vpn/openvpn) ;;   # drop (egress-vpn not selected)
                *) _kept+=("${_pkg}") ;;
            esac
        done
        STAGE4_PACKAGES=("${_kept[@]}")
        _rsp_info "OPTIONAL_SERVICES: egress-vpn NOT selected — pruned net-vpn/wireguard-tools + net-vpn/openvpn from the node packages"
    fi

    # BOARD-gated package: sys-apps/nvme-cli is only meaningful on --board rpi5,
    # which exposes a user-facing PCIe/NVMe path (the FFC/M.2 HAT connector); the
    # standard Pi 4 Model B has none (its one PCIe lane is fully internal, wired to
    # the VL805 USB3 bridge), and Pi 3 (BCM2837) has no PCIe controller at all —
    # see specs-rpi5/kernel/hardened-k8s.config. Prune it for --board rpi4/rpi3 so
    # the image doesn't carry NVMe tooling for hardware it cannot have.
    # sys-apps/pciutils/usbutils/i2c-tools stay unconditional — every board
    # genuinely has USB/I2C topology worth diagnosing (rpi3's USB is DWC2-based
    # rather than PCIe-attached xHCI, so usbutils/i2c-tools remain useful there;
    # pciutils is harmless dead weight on a board with no PCIe bus at all, matching
    # this codebase's existing "inert-but-harmless" tolerance elsewhere).
    if [ "${BOARD}" != "rpi5" ]; then
        _kept=()
        for _pkg in "${STAGE4_PACKAGES[@]}"; do
            case "${_pkg}" in
                sys-apps/nvme-cli) ;;   # drop (--board rpi4/rpi3: no user-facing NVMe path)
                *) _kept+=("${_pkg}") ;;
            esac
        done
        STAGE4_PACKAGES=("${_kept[@]}")
        _rsp_info "BOARD=${BOARD}: pruned sys-apps/nvme-cli (no user-facing NVMe path on this board)"
    fi

    # BOARD-gated package: dev-embedded/rpi-eeprom (the Pi 4/5 bootloader EEPROM
    # updater) has NO --board rpi3 value at all — its REQUIRED_USE is a hard
    # exactly-one-of ( pi4 pi5 ), verified against the live Gentoo ebuild (see the
    # comment on the package.use/rpi5 sed-flip above). Pi 3 has no flashable boot
    # EEPROM in the first place: it boots via bootcode.bin + start.elf read
    # directly off the FAT boot partition by the GPU's on-chip boot ROM, so there
    # is nothing for rpi-eeprom to manage even if its REQUIRED_USE could somehow be
    # satisfied. EXCLUDE it entirely for --board rpi3 (not just leave it
    # unflashed) — sys-apps/flashrom is dropped too since it is rpi-eeprom's only
    # puller in this packages.list (an UNCONDITIONAL RDEPEND; nothing else here
    # wants flashrom — see package.use/rpi5's own comment on it).
    if [ "${BOARD}" = "rpi3" ]; then
        _kept=()
        for _pkg in "${STAGE4_PACKAGES[@]}"; do
            case "${_pkg}" in
                dev-embedded/rpi-eeprom) ;;   # drop (--board rpi3: no EEPROM at all)
                *) _kept+=("${_pkg}") ;;
            esac
        done
        STAGE4_PACKAGES=("${_kept[@]}")
        _rsp_info "BOARD=rpi3: pruned dev-embedded/rpi-eeprom (no flashable boot EEPROM on this board; boots via bootcode.bin/start.elf instead)"
    fi

    # Tor v3 onion (hidden) service (DEFAULT-OFF optional service): net-vpn/tor (the v3
    # onion daemon, ships /etc/init.d/tor + /etc/tor/torrc + the tor:tor user) is NOT in
    # the base packages.list, so it is ADDED to the install set ONLY when 'tor' is selected
    # — an image without tor never carries it (parity with the egress-vpn package gate, just
    # inverted: ADD-when-selected vs prune-when-not). net-vpn/tor inherits USE=selinux from a
    # SELinux node profile, giving the upstream tor_t confinement hugmesh_tor.te references.
    # _tor_node_selected (not bare _opt_selected): a --role desktop image never carries it.
    if _tor_node_selected; then
        STAGE4_PACKAGES+=("${TOR_NODE_PACKAGES[@]}")
        _rsp_info "OPTIONAL_SERVICES: tor selected — added ${TOR_NODE_PACKAGES[*]} to the node packages (v3 onion daemon; keypair off-git, minted first-boot)"
    fi
    # Mesh control over Tor (OPT-IN): the same net-vpn/tor as a control-plane client.
    if [ "${MESH_CONTROL_TRANSPORT:-lan}" != lan ] && ! _tor_node_selected; then
        STAGE4_PACKAGES+=("${TOR_NODE_PACKAGES[@]}")
        _rsp_info "MESH_CONTROL_TRANSPORT ${MESH_CONTROL_TRANSPORT}: added ${TOR_NODE_PACKAGES[*]} (control-plane Tor client)"
    fi
    # Per-node network options (Wi-Fi, VPN, PKI discovery): avahi for the mDNS announce/browse.
    if [ -n "${PKGS_NN_EXTRA:-}" ]; then
        STAGE4_PACKAGES+=(${PKGS_NN_EXTRA})
        _rsp_info "node network: added ${PKGS_NN_EXTRA}"
    fi

    # LUKS2 root (--encrypt-root): dracut generates the disk-boot initramfs that
    # unlocks it. cryptsetup/lvm2 are already unconditional in packages.list (used
    # today for the LUKS2 DATA partition on an attached NVMe/USB); dracut is new
    # and only needed for the root-encryption path, so it stays conditional.
    if ${ENCRYPT_ROOT}; then
        STAGE4_PACKAGES+=(sys-kernel/dracut)
    fi

    # Append user-specified extra packages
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

# Check spec directories (arch-specific + shared)
if [ ! -d "${SPECS_DIR}" ]; then
    err "RPi specs directory not found: ${SPECS_DIR}"
    err "Expected to find it next to this script, or pass --specs-dir."
    exit 1
fi
if [ ! -d "${SHARED_SPECS}" ]; then
    err "Shared specs directory not found: ${SHARED_SPECS}"
    err "Expected to find specs/ next to this script."
    exit 1
fi
info "Board:        ${BOARD_DESC}"
info "RPi specs:    ${SPECS_DIR}"
info "Shared specs: ${SHARED_SPECS}"

# Check toolchain
for tool in "${CROSS_TARGET}-gcc" "${CROSS_TARGET}-strip" curl tar file; do
    if ! command -v "${tool}" &>/dev/null; then
        err "${tool} not found in PATH."
        exit 1
    fi
done

# ── Kernel BTF needs pahole on THIS host (t=0 instead of after @stage4) ──
# The Pi kernel is cross-linked here, on the build host, and hardened-k8s.config
# enables CONFIG_DEBUG_INFO_BTF. Kconfig reads PAHOLE_VERSION when it resolves, so
# without dev-util/pahole on PATH olddefconfig drops BTF with no message and the
# post-olddefconfig guard in the kernel phase only catches it after the whole
# cross @stage4 (hours). Dockerfile.build's final stage emerges dev-util/pahole;
# a builder image built before that line (a stale `hugmesh-builder`) lacks it,
# and `make` only rebuilds the image when it is missing, not when it is old.
# Checked again right before the kernel is configured.
rpi_require_btf_pahole() {
    if command -v pahole >/dev/null 2>&1; then
        return 0
    fi
    err "pahole not found on the build host, but ${SPECS_DIR}/kernel/hardened-k8s.config enables CONFIG_DEBUG_INFO_BTF: make olddefconfig would drop BTF silently and the bpf LSM could not attach a program."
    err "Fix: rebuild the builder image (make docker-image); Dockerfile.build's final stage emerges dev-util/pahole, so a builder image without it is older than that line. On a bare host: emerge dev-util/pahole. --skip-kernel skips this check."
    return 1
}
if ! ${SKIP_KERNEL}; then
    rpi_require_btf_pahole || exit 1
    info "pahole:       $(pahole --version 2>/dev/null || echo present) (kernel BTF)"
fi

# ── Cross-dracut (--encrypt-root) fail-FAST preflight ───────────────
# An --encrypt-root RPi5 installer (ISO) needs an arm64 disk-boot initramfs,
# generated by chrooting into the target sysroot under qemu-aarch64 (Strategy 1
# in build_disk_initramfs). That path is otherwise only DISCOVERED to be missing
# hours later, AFTER the @stage4 + kernel build (the live pki.rpi5 failure).
# Detect it NOW: attempt the (idempotent, non-fatal) qemu binfmt registration and
# require a usable qemu-aarch64; if absent, die BEFORE the multi-hour build with
# a scope-explicit, actionable message. This runs only on a real build (after the
# `--print-plan` exit above), so matrix.tsv / PLAN_* output stays byte-identical.
# The late post-build refusal (build_disk_initramfs || true -> err/exit) stays as
# the fail-SAFE backstop for cases this fail-FAST check cannot foresee.
if ${ENCRYPT_ROOT} && ${BUILD_ISO}; then
    dracut_cross_register_qemu || true
    if ! dracut_cross_preflight_ok; then
        err "--encrypt-root on ${BRAND}-${BOARD}-${ROLE} (if this build came from a multi-image mesh worklist, THIS node image is the affected one) needs the arm64 disk-boot initramfs, but no usable cross-dracut strategy is available: ${DRACUT_CROSS_BINFMT_NODE} is not registered and/or $(dracut_cross_qemu_interp) is missing/not executable."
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
# die "Failed to rebuild policy store mcs" — real jetson edge_ai cross-build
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
    # gettext-0.23.2 miscomputes $(DOMAIN), so autotools-NLS packages each install
    # a file literally named /usr/share/locale/<lang>/LC_MESSAGES/.mo. Two packages
    # claiming one path is a file collision, and collision-protect refuses the
    # WHOLE merge — so gettext, sed and util-linux all fail, and because they are
    # BDEPENDs of nearly everything, every subsequent atom is warn-skipped too.
    #
    # This half MUST be seeded host-side. The target half is masked separately in
    # specs-rpi5/portage/make.conf.tmpl, which renders to
    # ${SYSROOT}/etc/portage/make.conf and cannot see this collision: these are
    # BDEPENDs that portage merges to "/" — the collision happens on the BUILD
    # CONTAINER's root, against its own bash-5.3_p9-r2 which already owns 41 such
    # empty-stem catalogs (and ships no bash.mo).
    #
    # build-x86-host-stage4.sh:2010/2019 has carried this dodge since the
    # 2026-07-08 proof build "lost 143 packages to this"; the Pi builder never got
    # it, and a 2026-08-14 rpi5/pki run burned ~2h before the requested-atom gate
    # failed on the warn-skipped sys-kernel/raspberrypi-sources. Masking ONLY the
    # empty-basename catalogs keeps real ones (NetworkManager.mo etc.) intact.
    # Idempotent: the marker makes a re-run a no-op (twin of the PORTAGE_RO_DISTDIRS
    # guard below), since this block appends to a make.conf the container may reuse.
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
# Wave 1 (#46) measured 33–49 host-side BDEPEND tools source-compiled per arm
# image with no pool at all: the cross emerge merges BDEPENDs "to /" (this
# container's root) under the crossdev wrapper's --root-deps=rdeps, and that
# root's default PKGDIR dies with the container. Wire the HOST config at the
# shared host-amd64-bdep leg so those tools are packed once (FEATURES=buildpkg)
# and reused (--usepkg=y, already global on cross_emerge; --binpkg-respect-use=y
# still prunes any USE mismatch per-package) by every arm build. HOST make.conf
# ONLY — the sysroot's rendered make.conf keeps its per-board POOL_DIR, so a
# target binpkg can never land in (or be taken from) the host leg. Gated exactly
# like every other host-mutation site (a real machine is never rewired), and the
# build proceeds UNPOOLED — legacy behavior, loudly — rather than aborting when
# the leg is unavailable: sa_host_bdep_pool_wire flushes-and-restamps the leg on
# a builder-identity change instead of refusing (a stale HOST tool is a
# build-time hazard on the builder, not a shipped-image SIGILL).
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

# ── Host SELinux policy build tools ────────────────────────────────
# sec-policy/selinux-base's src_compile runs refpolicy's `emake base`, which
# assembles base.pp with the HOST binaries checkpolicy/checkmodule (sys-apps/
# checkpolicy) AND semodule_package (sys-apps/semodule-utils). refpolicy
# hardcodes their absolute /usr/bin paths (Makefile SEMOD_PKG ?= $(BINDIR)/
# semodule_package), so they must exist on the x86 BUILD host — a cross/target
# copy is aarch64 and can't run here, and --with-bdeps=n means portage won't
# pull the ebuild BDEPEND anyway (selinux-base's BDEPEND even omits semodule-
# utils). Without semodule_package, `emake base` dies and selinux-base fails
# src_compile, so NO .pp ships and keys-provision has nothing to load at first
# boot. Provision them natively here. Building base.pp at compile time loads
# nothing into a kernel (selinux-base has no pkg_postinst); the policy-store
# load stays deferred to first boot (provision_selinux). Build runs as root.
#
# containerd[selinux] (selinux is profile-FORCED on the hardened/selinux profile) pulls
# the docker/container SELinux policy, whose resolution drags in a HOST selinux-python/
# policycoreutils toolchain to compile + manage the .pp modules. Those are CBUILD/x86
# packages — note the ABI_X86 + host PYTHON_TARGETS=3.12/3.13/3.14 in the emerge plan —
# so they read the HOST's /etc/portage, NOT the cross sysroot's (PORTAGE_CONFIGROOT only
# governs the aarch64 ROOT). That toolchain needs libselinux[python]+audit[python], but
# the host config carries no such pre-seed and cross_emerge runs WITHOUT --autounmask, so
# the whole chain (and thus app-containers/containerd, a payload-MANDATORY binary) is
# silently SKIPPED and trips the stage4 assert. Pre-seed the HOST config so the host
# selinux toolchain can build with python. (specs-rpi5/portage/package.use/selinux covers
# the TARGET libselinux/audit; this covers the HOST x86 build tools — distinct configs.)
if hostguard_mutation_allowed && [ "$(id -u)" -eq 0 ]; then
    mkdir -p /etc/portage/package.use
    cat > /etc/portage/package.use/hugmesh-cross-host-selinux <<'HOSTSELINUX'
# Auto-written by build-rpi5-stage4.sh (RPi CROSS build, --board rpi5|rpi4). The HOST x86 selinux-python/
# policycoreutils toolchain — pulled to compile the docker/container policy that
# containerd[selinux] requires — needs python bindings. Without this the cross_emerge
# (no --autounmask) silently skips containerd. Safe to delete on a non-build host.
sys-libs/libselinux python
sys-process/audit    python
HOSTSELINUX
    info "Pre-seeded HOST /etc/portage/package.use: libselinux[python]+audit[python] (containerd selinux toolchain)"
fi

# ── HOST package.use pre-seed 3: the desktop role's HOST GTK icon toolchain ──
# --role desktop only. x11-themes/adwaita-icon-theme (RDEPEND of the target
# gtk+/lightdm-gtk-greeter stack) BDEPENDs x11-libs/gtk+:3 for its
# gtk-encode-symbolic-svg build tool. BDEPENDs are HOST/x86 packages under this
# cross layout (the crossdev wrapper's --root-deps=rdeps sends only runtime deps
# to the sysroot), so that gtk+ resolves against the HOST's /etc/portage — where
# gtk+'s IUSE-default +X meets the container's cairo/libglvnd defaults of -X and
# freetype's -harfbuzz, and resolution DIES with the famously misleading
#     emerge: there are no ebuilds built with USE flags to satisfy
#     ">=x11-libs/cairo-1.14[...X?...]"     (NO "for <sysroot>" suffix = HOST)
# killing @system itself (2026-08-15 fleet run, build-rpi5-desktop.rpi5.log;
# issue #60 item 2 — the TARGET half of that fix is package.use/desktop). The
# set below was converged by replaying the exact cross pretend resolution in
# hugmesh-builder until rc=0. Mirrors the HOSTSELINUX pre-seed precedent above;
# jetson does NOT need this twin: its profile/package.provided excludes adwaita
# (librsvg rust-cross exclusion), so no host gtk+ is ever pulled there.
if ${ROLE_CLIENT} && hostguard_mutation_allowed && [ "$(id -u)" -eq 0 ]; then
    mkdir -p /etc/portage/package.use
    cat > /etc/portage/package.use/hugmesh-cross-host-desktop-gtk <<'HOSTDESKTOPGTK'
# Auto-written by build-rpi5-stage4.sh (--role desktop cross build). The HOST x86 gtk+:3
# build tool (adwaita-icon-theme BDEPEND: gtk-encode-symbolic-svg) needs its X leg
# satisfiable on the host. Safe to delete on a non-build host.
x11-libs/cairo X
media-libs/libglvnd X
media-libs/freetype harfbuzz
HOSTDESKTOPGTK
    info "Pre-seeded HOST /etc/portage/package.use: cairo[X]+libglvnd[X]+freetype[harfbuzz] (desktop-role host gtk+ icon toolchain)"
fi

HOST_POLICY_TOOLS=()
command -v checkpolicy       &>/dev/null || HOST_POLICY_TOOLS+=(sys-apps/checkpolicy)
command -v checkmodule       &>/dev/null || HOST_POLICY_TOOLS+=(sys-apps/checkpolicy)
command -v semodule_package  &>/dev/null || HOST_POLICY_TOOLS+=(sys-apps/semodule-utils)
command -v m4                &>/dev/null || HOST_POLICY_TOOLS+=(sys-devel/m4)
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
        # NATIVE host emerge (no ROOT/SYSROOT/PORTAGE_CONFIGROOT overrides):
        # these are x86 build tools, NOT part of the aarch64 sysroot.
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
            || { err "Failed to install host SELinux build tools (${HOST_POLICY_TOOLS[*]})."; \
                 err "selinux-base src_compile (emake base) needs host checkpolicy + semodule_package."; exit 1; }
    else
        err "Missing host SELinux build tools: ${HOST_POLICY_TOOLS[*]}"
        err "Install on the BUILD host (NOT the sysroot): emerge sys-apps/checkpolicy sys-apps/semodule-utils sys-devel/m4 sys-libs/libselinux sys-apps/policycoreutils (accept ~amd64 for the SELinux 3.11 window: libsepol/libselinux/policycoreutils)"
        err "selinux-base's 'emake base' assembles base.pp with the host checkpolicy/checkmodule/semodule_package."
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
# --role desktop cross-builds gnome-base/librsvg (a Rust crate: gtk+:3, the adwaita icon
# themes and, behind them, dbus/elogind/polkit/pam in the same --keep-going graph). The
# build container's rustc ships the HOST std only, so its configure died with
# "error[E0463]: can't find crate for std" (2026-11-12 rpi5 desktop run: 13 packages
# failed and the payload gate refused the image). The node roles cross-build no Rust
# crate. Full rationale: hostguard_ensure_cross_rust_std in scripts/_host-guard-lib.sh.
# Must run before the first cross_emerge.
if ${ROLE_CLIENT}; then
    hostguard_ensure_cross_rust_std aarch64-unknown-linux-gnu "${SHARED_DISTDIR:-}" || exit 1
fi
info "Host SELinux policy build tools present (checkpolicy, checkmodule, semodule_package, m4)"

if ! ${SKIP_ISO} && ! command -v xorrisofs &>/dev/null; then
    err "xorrisofs not found in PATH (needed for ISO generation)."
    err "Pass --skip-iso to skip, or install dev-libs/libisoburn."
    exit 1
fi

info "Cross-compiler: $(${CROSS_TARGET}-gcc --version | head -1)"
info "Jobs: ${JOBS}"

banner "Preparing build directories"

mkdir -p "${WORK_DIR}"
mkdir -p "${BUILD_ROOT}"/{distfiles,pkgdir,log}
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
mkdir -p "${SYSROOT}"
# The isoroot is per-run OUTPUT staging, never an input: a stale tree from a
# previous run used to poison build_img with an old kernel/config.txt and
# accumulate timestamped stage4 tarballs the installer then picked arbitrarily
# (unsorted find | head -1). Start every run clean.
rm -rf "${ISO_DIR}"
mkdir -p "${ISO_DIR}"

info "Work directory: ${WORK_DIR}  (products land here)"
info "Build root:     ${BUILD_ROOT}  (per-arch sysroot/distfiles/pkgdir)"
info "Sysroot:        ${SYSROOT}"

# Start build log
exec > >(tee -a "${LOG_FILE}" "${IMAGE_LOG_FILE}") 2>&1
info "Logging to ${LOG_FILE} (session-shared) + ${IMAGE_LOG_FILE} (this image)"
# Run banner: the shared log interleaves runs (append) and a RESTART appends to
# the per-image log too — keep every chunk attributable to its run.
echo "==== ${BUILD_SUBDIR#wl-} (${BUILD_SUBDIR}) start ${BUILD_TS} brand=${BRAND} role=${ROLE} env=${ENV} ===="

banner "Fetching stage3 seed (arm64)"

# The index is PGP-signed; select the stage3 tarball line, ignoring armor/comments.
STAGE3_FILE=$(dlv_fetch_retry "${SEED_STAGE3_URL}" - -s | awk '/stage3-.*\.tar\.xz/{print $1; exit}')
STAGE3_BASENAME=$(basename "${STAGE3_FILE}")
STAGE3_BASE_URL="https://distfiles.gentoo.org/releases/arm64/autobuilds"
STAGE3_FULL_URL="${STAGE3_BASE_URL}/${STAGE3_FILE}"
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
# disk-initramfs step below binds host /proc, /sys and /dev under it, and a
# build killed in that step leaves them attached — the non-resume `rm -rf`
# would then delete straight through host /dev. Same check and the same
# refusal as the x86 builder (#659): the listing comes from the kernel's own
# mount table (symlinks resolved, escapes undone), and the refusal prints every
# mount as the umount command that removes it, once per stacked layer.
if [ -d "${SYSROOT}" ]; then
    _stale_mounts="$(hmr_stale_mounts "${SYSROOT}")"
    if [ -n "${_stale_mounts}" ]; then
        hmr_stale_mount_refuse "${SYSROOT}" "${_stale_mounts}"
        exit 1
    fi
fi
if [ -f "${SYSROOT}/etc/gentoo-release" ] && ${RESUME}; then
    info "Sysroot already populated and --resume set, skipping extraction"
else
    # A non-resume build over an ALREADY-POPULATED sysroot must start CLEAN.
    # `tar -xpf` only OVERLAYS the stage3 — it never deletes the leftovers of a
    # prior attempt. Stacking attempts leaves a HYBRID sysroot whose libraries
    # carry stale, DANGLING .so dev symlinks: once a rebuild bumps a soname,
    # libgpg-error.so still points at the gone libgpg-error.so.0.41.2 and
    # libunistring.so.5 at the gone 5.2.0, so the cross-linker dies
    # "cannot find -lgpg-error" / "libunistring.so.5 not found" on @system
    # packages (pinentry, elfutils via libpsl, gnutls...). Wipe first so every
    # library is installed exactly once with a symlink that matches its soname.
    # (Mirrors the x86 builder's 894584e wipe-before-extract.)
    if [ -f "${SYSROOT}/etc/gentoo-release" ]; then
        warn "Sysroot already populated and NOT --resume: wiping for a clean stage3 extract (stale dangling .so symlinks otherwise break the cross-link of pinentry/elfutils/gnutls)"
        rm -rf "${SYSROOT:?}"
        mkdir -p "${SYSROOT}"
    fi
    # The stage3 carries /dev device nodes (mknod) + root ownership. A non-root
    # cross-build can't create those, so skip device nodes on extract (the
    # target populates /dev via devtmpfs at boot) and don't try to chown. The
    # final stage4 tarball is forced to root ownership below, so the on-disk
    # build-user ownership here doesn't matter. (Harmless when run as root too.)
    TAR_X=(--exclude='./dev/*')
    [ "$(id -u)" -ne 0 ] && TAR_X+=(--no-same-owner)
    tar -C "${SYSROOT}" --xattrs-include='*.*' "${TAR_X[@]}" -xpf "${STAGE3_LOCAL}" 2>/dev/null || \
    tar -C "${SYSROOT}" "${TAR_X[@]}" -xpf "${STAGE3_LOCAL}"
    mkdir -p "${SYSROOT}/dev"
    info "Extracted into ${SYSROOT} (device nodes skipped; devtmpfs at boot)"
fi

banner "Installing spec files into sysroot (hardened profile)"

# Compute PCIE_LINE for templates. --pcie-gen3 only means anything on --board
# rpi5: that dtparam forces Gen 3 link speed on Pi 5's user-facing NVMe FFC/M.2
# HAT PCIe link. The standard Pi 4 Model B has NO user-facing PCIe slot at all
# (its one PCIe lane is fully consumed internally by the VL805 USB3 bridge — see
# specs-rpi5/kernel/hardened-k8s.config), and Pi 3 (BCM2837) has NO PCIe
# controller of any kind — so force the line off (commented/no-op) for
# --board rpi4/rpi3 regardless of the flag, with a loud warning instead of
# silently doing nothing.
if ${PCIE_GEN3} && [ "${BOARD}" != "rpi5" ]; then
    case "${BOARD}" in
        rpi4) warn "--pcie-gen3 has no effect on --board rpi4 (the standard Pi 4 Model B has no user-facing PCIe slot; its one PCIe lane is internal-only, wired to the VL805 USB3 bridge) — ignoring." ;;
        rpi3) warn "--pcie-gen3 has no effect on --board rpi3 (BCM2837 has no PCIe controller at all — its USB/Ethernet ride the SoC's Synopsys DWC2 controller instead, see specs-rpi5/kernel/bcm2837-pi3.config) — ignoring." ;;
    esac
    PCIE_LINE="# dtparam=pciex1_gen=3"
elif ${PCIE_GEN3}; then
    PCIE_LINE="dtparam=pciex1_gen=3"
else
    PCIE_LINE="# dtparam=pciex1_gen=3"
fi

# Compute CONSOLE_UART for cmdline.txt.tmpl: each board exposes its serial
# console on a DIFFERENT UART device node. Pi 5 has a DEDICATED debug UART on a
# 3-pin JST connector (not the GPIO header), enumerated as ttyAMA10 by the
# mainline/raspberrypi kernel — the historical hardcoded value here, unchanged
# for --board rpi5. Pi 4 has no such dedicated debug port; its serial console is
# the GPIO-header UART, ttyAMA0 (dtparam=uart0=on in config.txt, unchanged
# board-agnostic already). NOT verified against a real Pi 4 boot in this
# sandbox — cross-checked against Raspberry Pi's own forum/docs guidance only.
# Pi 3 has an onboard Bluetooth module that, by default, claims the full PL011
# UART (ttyAMA0) for itself, leaving only the clock-derived mini-UART (ttyS0)
# on the GPIO header — the mini-UART's baud rate depends on the core clock,
# which config.txt's already-unconditional enable_uart=1 stabilizes, so ttyS0
# works out of the box with NO extra dtoverlay needed. Deliberately NOT
# ttyAMA0+dtoverlay=disable-bt: that would coincidentally work with
# ENABLE_BLUETOOTH's default (false) but silently contradict --enable-bluetooth
# (BT would have no UART left) — ttyS0 is correct in EITHER radio state. NOT
# verified against a real Pi 3 boot in this sandbox — cross-checked against
# Raspberry Pi's own forum/docs guidance only, same confidence level as the
# rpi4 line above.
case "${BOARD}" in
    rpi4) CONSOLE_UART="ttyAMA0" ;;
    rpi3) CONSOLE_UART="ttyS0" ;;
    *)    CONSOLE_UART="ttyAMA10" ;;
esac

# Compute VC4_OVERLAY_LINE for config.txt.tmpl. Pi 4/5's firmware already
# defaults straight to the KMS-capable vc4/v3d device-tree binding with NO
# explicit dtoverlay needed — this line stays a harmless, always-commented
# no-op on those boards (byte-for-byte what config.txt already did before this
# token existed, just spelled out instead of omitted). Pi 3's older firmware/
# DTB does NOT default to KMS: without an explicit dtoverlay, the boot ROM
# leaves the legacy, non-KMS firmware-managed framebuffer path active, which
# this repo's modern Xorg/LXDE desktop stack cannot drive. HIGH UNCERTAINTY
# (flagged explicitly): vc4-kms-v3d (full KMS, not the older vc4-fkms-v3d
# Fake-KMS overlay) is Raspberry Pi OS's own current default for Pi 3 on a
# recent kernel — chosen here on that basis — but NOT verified against a real
# Pi 3 boot in this sandbox (no aarch64 hardware available); see
# specs-rpi5/kernel/bcm2837-pi3.config's header for the full research trail.
case "${BOARD}" in
    rpi3) VC4_OVERLAY_LINE="dtoverlay=vc4-kms-v3d" ;;
    *)    VC4_OVERLAY_LINE="# dtoverlay=vc4-kms-v3d (n/a — ${BOARD} firmware already defaults to KMS)" ;;
esac

# Compute INITRAMFS_LINE for config.txt.tmpl: the RPi firmware bootloader
# normally goes straight from kernel to root= on cmdline.txt (no initramfs at
# all). --encrypt-root needs one — a disk-boot dracut initramfs (built after
# the kernel phase, see build_disk_initramfs() below) that unlocks the LUKS2
# root before the real root= is mounted. 'followkernel' places it directly
# after the kernel in memory, the RPi firmware's documented convention.
if ${ENCRYPT_ROOT}; then
    INITRAMFS_LINE="initramfs disk-initrd.img followkernel"
else
    INITRAMFS_LINE="# initramfs disk-initrd.img followkernel"
fi

# Portage directories
mkdir -p "${SYSROOT}/etc/portage/"{package.use,package.accept_keywords,package.mask,profile,env,package.env,patches,repos.conf}

# Point the sysroot at the HOST's gentoo ebuild repo (absolute path) so the
# cross-emerge — run with PORTAGE_CONFIGROOT=${SYSROOT} — can resolve the
# profile + ebuilds. The stage3 ships a *relative* make.profile symlink that
# resolves inside the (repo-less) sysroot and yields "profile is invalid".
GENTOO_REPO="$(portageq get_repo_path / gentoo 2>/dev/null || echo /var/db/repos/gentoo)"
cat > "${SYSROOT}/etc/portage/repos.conf/gentoo.conf" <<EOF
[DEFAULT]
main-repo = gentoo
[gentoo]
location = ${GENTOO_REPO}
EOF
# Select the profile via an ABSOLUTE make.profile symlink derived from
# profile/parent (strip the "gentoo:" repo prefix). use.mask is layered on top
# as a local override (NOT a base-profile selector).
PROFILE_PATH="$(sed 's/^gentoo://' "${SPECS_DIR}/portage/profile/parent" | tr -d '[:space:]')"
[ -d "${GENTOO_REPO}/profiles/${PROFILE_PATH}" ] || { err "profile not found: ${GENTOO_REPO}/profiles/${PROFILE_PATH}"; exit 1; }
ln -sfn "${GENTOO_REPO}/profiles/${PROFILE_PATH}" "${SYSROOT}/etc/portage/make.profile"
cp "${SPECS_DIR}/portage/profile/use.mask"                "${SYSROOT}/etc/portage/profile/use.mask"
# Un-force the LLVM backends an ARM image never uses (see specs-*/portage/profile/package.use.force).
mkdir -p "${SYSROOT}/etc/portage/profile/package.use.force"
cp "${SPECS_DIR}/portage/profile/package.use.force" "${SYSROOT}/etc/portage/profile/package.use.force/llvm-targets"
# Copy every file in these portage config dirs (so added spec files always land).
pcs_sync_dir "${SPECS_DIR}/portage/package.accept_keywords" "${SYSROOT}/etc/portage/package.accept_keywords"
# package.use: role-independent files always; 'desktop' (the client X/GTK USE
# closure — issue #60 item 2) ONLY for --role desktop (ROLE_CLIENT). Staged into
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
# dev-embedded/rpi-eeprom REQUIRED_USE is exactly-one-of ( pi4 pi5 ) — verified
# against the live Gentoo ebuild (dev-embedded/rpi-eeprom's IUSE/REQUIRED_USE;
# its DESCRIPTION is literally "Updater for Raspberry Pi 4/5 bootloader and the
# VL805 USB controller" — there is no "pi3" value and never will be, this
# package is Pi 4/5-only). The package.use/rpi5 file bakes "pi5" as its static
# default (unchanged for --board rpi5). Flip it to "pi4" for --board rpi4 so
# the installed EEPROM updater actually matches the board it is running on,
# instead of silently building a Pi 5-flavored rpi-eeprom for a Pi 4 image.
# --board rpi3 does NOT get a flip here — see the STAGE4_PACKAGES-level
# EXCLUSION below instead (there is no "pi3" USE value to flip TO, and Pi 3 has
# no flashable EEPROM at all to update in the first place).
if [ "${BOARD}" = "rpi4" ]; then
    sed -i -E 's/^(dev-embedded\/rpi-eeprom)[[:space:]]+pi5$/\1 pi4/' \
        "${SYSROOT}/etc/portage/package.use/rpi5"
    info "BOARD=rpi4: flipped dev-embedded/rpi-eeprom USE pi5 -> pi4"
fi
# Plain (non-templated) per-package env files, e.g. python-cross.conf. The .tmpl
# env files (cross-go.conf) are rendered separately just below.
cp "${SPECS_DIR}/portage/env/"*.conf                      "${SYSROOT}/etc/portage/env/" 2>/dev/null || true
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

# Templated portage specs
render_template "${SPECS_DIR}/portage/make.conf.tmpl"     "${SYSROOT}/etc/portage/make.conf"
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
dc_apply_portage_overlay "${SYSROOT}" "build-rpi5"
pt_apply_seed_targets "${SYSROOT}" "build-rpi5" \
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
render_template "${SPECS_DIR}/portage/env/cross-go.conf.tmpl" "${SYSROOT}/etc/portage/env/cross-go.conf"


# Boot files: config.txt + cmdline.txt are written AFTER Phase 2 (see below),
# NOT here. sys-boot/raspberrypi-firmware's pkg_preinst hard-dies if it finds a
# pre-existing /boot/config.txt or /boot/cmdline.txt (it owns those paths), so
# pre-placing them made the firmware fail to merge — leaving the image with no
# boot firmware (start4.elf, fixup4.dat, …) and therefore unbootable on a Pi 5.
mkdir -p "${SYSROOT}/boot"
# Clear any stale copies left by a previous interrupted/broken run, so the
# firmware preinst can merge cleanly even on --resume of a dirty sysroot. Our
# templated versions are (re)written after Phase 2.
rm -f "${SYSROOT}/boot/config.txt" "${SYSROOT}/boot/cmdline.txt"

# /etc config files
# fstab is RPi-specific (mounts the /boot firmware partition) -> SPECS_DIR.
cp "${SPECS_DIR}/etc/fstab"                               "${SYSROOT}/etc/fstab"

# LUKS2 root (--encrypt-root): persist crypt-module support into any FUTURE
# dracut regeneration on the installed system (e.g. a post-install kernel
# rebuild), not just the disk-boot initramfs this build generates directly.
if ${ENCRYPT_ROOT}; then
    mkdir -p "${SYSROOT}/etc/dracut.conf.d"
    cp "${SPECS_DIR}/etc/dracut.conf.d/60-hugmesh-crypt.conf" "${SYSROOT}/etc/dracut.conf.d/"
fi

# Everything below is arch-agnostic and shared with the x86 build -> SHARED_SPECS.
mkdir -p "${SYSROOT}/etc/sysctl.d"
cp "${SHARED_SPECS}/etc/sysctl.d/10-hardened.conf"        "${SYSROOT}/etc/sysctl.d/10-hardened.conf"

# k8s modules/sysctl + containerd/kubelet/kubeadm config + init scripts:
# cluster-node roles only — meaningless (and the binaries won't exist) on
# --role desktop (ROLE_CLIENT). Auto-loading ip_vs/vxlan/br_netfilter and
# forcing net.ipv4.ip_forward=1 etc. has no business on a personal desktop.
if ! ${ROLE_CLIENT}; then
    mkdir -p "${SYSROOT}/etc/modules-load.d"
    cp "${SHARED_SPECS}/etc/modules-load.d/kubernetes.conf"   "${SYSROOT}/etc/modules-load.d/kubernetes.conf"

    cp "${SHARED_SPECS}/etc/sysctl.d/99-kubernetes.conf"      "${SYSROOT}/etc/sysctl.d/99-kubernetes.conf"

    mkdir -p "${SYSROOT}/etc/containerd"
    cp "${SHARED_SPECS}/etc/containerd/config.toml"           "${SYSROOT}/etc/containerd/config.toml"
    # Where the site's own images come from: the mesh's registry, else GitHub.
    mkdir -p "${SYSROOT}/etc/containerd/certs.d/registry.hugmesh.net"
    cp "${SHARED_SPECS}/etc/containerd/certs.d/registry.hugmesh.net/hosts.toml" "${SYSROOT}/etc/containerd/certs.d/registry.hugmesh.net/hosts.toml"
    # A site with its own domain asks registry.<its domain>: the same rule under that name.
    if [ "${CLUSTER_DOMAIN:-hugmesh.net}" != hugmesh.net ]; then
        mkdir -p "${SYSROOT}/etc/containerd/certs.d/registry.${CLUSTER_DOMAIN}"
        sed "s|registry\.hugmesh\.net|registry.${CLUSTER_DOMAIN}|g" "${SYSROOT}/etc/containerd/certs.d/registry.hugmesh.net/hosts.toml" \
            > "${SYSROOT}/etc/containerd/certs.d/registry.${CLUSTER_DOMAIN}/hosts.toml"
    fi

    mkdir -p "${SYSROOT}/var/lib/kubelet"
    cp "${SHARED_SPECS}/etc/kubernetes/kubelet-config.yaml"   "${SYSROOT}/var/lib/kubelet/config.yaml"

    mkdir -p "${SYSROOT}/etc/kubernetes"
    cp "${SHARED_SPECS}/etc/kubernetes/kubeadm-config.yaml"   "${SYSROOT}/etc/kubernetes/kubeadm-config.yaml"
fi

mkdir -p "${SYSROOT}/etc/init.d" "${SYSROOT}/etc/firewalld/zones"
# Losing the network for a moment must not stop the services that need it (see the file).
install -Dm0755 "${SHARED_SPECS}/etc/NetworkManager/dispatcher.d/10-openrc-status" \
    "${SYSROOT}/etc/NetworkManager/dispatcher.d/10-openrc-status"
for svc in growroot headscale tailscaled keys-provision; do
    cp "${SHARED_SPECS}/etc/init.d/${svc}" "${SYSROOT}/etc/init.d/${svc}"
    chmod +x "${SYSROOT}/etc/init.d/${svc}"
done
if ! ${ROLE_CLIENT}; then
    for svc in containerd kubelet; do
        cp "${SHARED_SPECS}/etc/init.d/${svc}" "${SYSROOT}/etc/init.d/${svc}"
        chmod +x "${SYSROOT}/etc/init.d/${svc}"
    done
fi
# NO 'firewall' alias for firewalld. 'firewall' is an OpenRC VIRTUAL; a real
# /etc/init.d/firewall symlink on top of it made first boot print "Error:
# firewall is the name of a real and virtual service." and corrupted
# dependency-cache generation (see build-x86-host-stage4.sh for the full story).
# On THIS builder the old alias was additionally DANGLING: net-firewall/firewalld
# is a deliberate exclusion on ARM (tests/requested-atoms-resolvable.sh) — the
# nftables backstop (hugmesh-firewall-reconcile) owns the host firewall. The
# `after firewall` deps in the specs init scripts target the virtual and are
# soft edges, so they need no alias. Never symlink a real service onto a
# virtual name (gate: tests/no-openrc-virtual-shadow.sh).
# Bake ENV-appropriate firewalld config: prod = hardened (DefaultZone=drop, tailscale0-only
# via trusted.xml), test = permissive (DefaultZone=trusted) so CI harnesses can connect
# without a tailnet.
if [ "${ENV}" = "prod" ]; then
    cp "${SHARED_SPECS}/etc/firewalld/firewalld-prod.conf" "${SYSROOT}/etc/firewalld/firewalld.conf"
else
    cp "${SHARED_SPECS}/etc/firewalld/firewalld-test.conf" "${SYSROOT}/etc/firewalld/firewalld.conf"
fi
cp "${SHARED_SPECS}/etc/firewalld/zones/trusted.xml" "${SYSROOT}/etc/firewalld/zones/trusted.xml"

# First-boot grow policy (read by the growroot service). Default "fill" => the
# root expands to fill the whole USB/SD/NVMe on first boot; --grow none keeps the
# compact flashed layout; --grow <size> caps the root filesystem. A copy is also
# dropped on the FAT /boot in build_img so it can be edited per-device after a
# flash without rebuilding. Precedence at boot: kernel cmdline growfs= >
# /boot/growfs.conf > /etc/growfs.conf > built-in fill.
write_growfs_conf "${SYSROOT}/etc/growfs.conf"

# Headscale default config + fleet full-mesh ACL (overridable from KEYS USB).
# policy.hujson is referenced by config.yaml (policy.mode: file) and applied by
# keys-provision via `headscale policy set`.
mkdir -p "${SYSROOT}/etc/headscale"
cp "${SHARED_SPECS}/etc/headscale/config.yaml"            "${SYSROOT}/etc/headscale/config.yaml"
# WS-SUPER-B: template the node's headscale MagicDNS suffix to the orchestration
# superdomain so the baked config agrees with the KEYS/provision channel. "" = the
# checked-in default (headnet.internal); provision.json stays authoritative at first boot.
if [ -n "${SUPERDOMAIN}" ] && [ -f "${SYSROOT}/etc/headscale/config.yaml" ]; then
    sed -i "s|^  base_domain: .*|  base_domain: ${SUPERDOMAIN}|" "${SYSROOT}/etc/headscale/config.yaml"
    info "Templated headscale base_domain -> ${SUPERDOMAIN} (orchestration superdomain)"
fi
# Layer-A: bake the BOOTSTRAP policy AS the initial policy.hujson (NO any-to-any
# :22 hole; KEEPS the k8s CIDR data-plane rule). First verified Layer-A sync
# re-renders it from policy.hujson.tmpl. (See build-x86-host-stage4.sh rationale.)
cp "${SHARED_SPECS}/etc/headscale/policy.bootstrap.hujson" "${SYSROOT}/etc/headscale/policy.hujson"

# KEYS-USB provisioning engine
mkdir -p "${SYSROOT}/usr/sbin" "${SYSROOT}/var/lib/keys-provision"
cp "${SHARED_SPECS}/etc/keys-provision/provision.sh"      "${SYSROOT}/usr/sbin/keys-provision"
chmod +x "${SYSROOT}/usr/sbin/keys-provision"

# Backup engine (etcd + PostgreSQL -> attached storage / network share)
mkdir -p "${SYSROOT}/usr/local/sbin"
cp "${SHARED_SPECS}/usr/local/sbin/hugmesh-backup"     "${SYSROOT}/usr/local/sbin/hugmesh-backup"
chmod +x "${SYSROOT}/usr/local/sbin/hugmesh-backup"

# Opt-in host-binary auto-update poller + OpenRC boot oneshot (baked as PLUMBING).
# The poller pulls changed binpkgs (deltas) from the node's PORTAGE_BINHOST and
# kured-safe-reboots, but is DEFAULT-OFF: provision_update() bakes the /etc/cron.d
# cadence timer + the boot oneshot is linked below, yet each poll SKIPS until a
# superadmin sets enabled:true in the hugmesh-update-policy ConfigMap (fail-safe
# to off). cronie + OpenRC (not systemd).
cp "${SHARED_SPECS}/usr/local/sbin/hugmesh-update"     "${SYSROOT}/usr/local/sbin/hugmesh-update"
chmod +x "${SYSROOT}/usr/local/sbin/hugmesh-update"
cp "${SHARED_SPECS}/etc/init.d/hugmesh-update"         "${SYSROOT}/etc/init.d/hugmesh-update"
chmod +x "${SYSROOT}/etc/init.d/hugmesh-update"

mkdir -p "${SYSROOT}/etc/ssh/sshd_config.d"
cp "${SHARED_SPECS}/etc/ssh/sshd_config.d/hardened.conf"  "${SYSROOT}/etc/ssh/sshd_config.d/hardened.conf"

# ── Layer-B device-license-registry sshd enforcement (ADMIN/mesh-extension) ─────
# Bake the SOLE-key-source plumbing into the rootfs. These files are INERT on a
# SUPERADMIN/core node: provision_device_registry() only ACTIVATES them (installs
# the conf into sshd_config.d, enables the service+cron) when owner_type=ADMIN, so
# baking them unconditionally does NOT alter the #66 owner-key path on core nodes.
# The enforcement drop-in (device-registry.conf) + break-glass.conf + the cron are
# STAGED under /etc/hugmesh/registry so provision installs them on ADMIN nodes
# only (device-registry.conf is gate-flipped on the first verified sync).
mkdir -p "${SYSROOT}/usr/sbin" "${SYSROOT}/usr/lib/hugmesh" \
         "${SYSROOT}/etc/hugmesh/registry" "${SYSROOT}/var/lib/hugmesh/device-registry"
cp "${SHARED_SPECS}/usr/sbin/hugmesh-authorized-keys-lookup" "${SYSROOT}/usr/sbin/hugmesh-authorized-keys-lookup"
cp "${SHARED_SPECS}/usr/sbin/hugmesh-device-registry-sync"   "${SYSROOT}/usr/sbin/hugmesh-device-registry-sync"
chmod +x "${SYSROOT}/usr/sbin/hugmesh-authorized-keys-lookup" "${SYSROOT}/usr/sbin/hugmesh-device-registry-sync"
cp "${SHARED_SPECS}/usr/lib/hugmesh/registry-verify.sh"      "${SYSROOT}/usr/lib/hugmesh/registry-verify.sh"
cp "${SHARED_SPECS}/etc/init.d/hugmesh-device-registry-sync" "${SYSROOT}/etc/init.d/hugmesh-device-registry-sync"
chmod +x "${SYSROOT}/etc/init.d/hugmesh-device-registry-sync"
# Staged (NOT placed into sshd_config.d / cron.d here — provision installs them on
# ADMIN nodes only; device-registry.conf is gate-flipped on first verified sync).
cp "${SHARED_SPECS}/etc/ssh/sshd_config.d/device-registry.conf" "${SYSROOT}/etc/hugmesh/registry/device-registry.conf"
cp "${SHARED_SPECS}/etc/ssh/sshd_config.d/break-glass.conf"     "${SYSROOT}/etc/hugmesh/registry/break-glass.conf"
cp "${SHARED_SPECS}/etc/cron.d/hugmesh-device-registry-sync" "${SYSROOT}/etc/hugmesh/registry/cron-device-registry-sync"
# The node half of the admin Network page's Local view (hugmesh-generator#1575): a
# 60 s cron, staged like the sync cron and installed by provision_device_registry().
cp "${SHARED_SPECS}/usr/sbin/hugmesh-network-report" "${SYSROOT}/usr/sbin/hugmesh-network-report"; chmod +x "${SYSROOT}/usr/sbin/hugmesh-network-report"
cp "${SHARED_SPECS}/etc/cron.d/hugmesh-network-report" "${SYSROOT}/etc/hugmesh/registry/cron-network-report"

# ── Layer-A device-license-registry headscale policy (CONTROL/pki node only) ────
# provision_headscale_policy_sync() ACTIVATES these only when headscale.enabled
# (the control node). Inert on a non-control node. REUSES Layer-B's registry-verify.sh
# + baked registry-pub.ed25519 (no duplication).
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

# ── Egress VPN (split-tunnel, fail-closed) — node-level, DEFAULT-OFF ────────────
# Bake the OpenRC service + the split-tunnel runner + the packet marker
# (hugmesh-vpn-mark: marked-services -> fwmark 0x76 nft rules + vpn-egress pod
# labels) into every node image. They are INERT until enabled: the service is
# NOT linked into a runlevel here (the optional-services gate / signed
# reconcile enables it), with no /etc/hugmesh/vpn/active.conf the runner is a
# no-op, and the marker only ever runs from the reconcile/runner flows. Baking
# unconditionally does NOT alter egress on a node that never selects the VPN.
cp "${SHARED_SPECS}/etc/init.d/hugmesh-egress-vpn" "${SYSROOT}/etc/init.d/hugmesh-egress-vpn"
chmod +x "${SYSROOT}/etc/init.d/hugmesh-egress-vpn"
cp "${SHARED_SPECS}/usr/sbin/hugmesh-vpn-runner"   "${SYSROOT}/usr/sbin/hugmesh-vpn-runner"
chmod +x "${SYSROOT}/usr/sbin/hugmesh-vpn-runner"
cp "${SHARED_SPECS}/usr/sbin/hugmesh-vpn-mark"     "${SYSROOT}/usr/sbin/hugmesh-vpn-mark"
chmod +x "${SYSROOT}/usr/sbin/hugmesh-vpn-mark"
mkdir -p "${SYSROOT}/etc/hugmesh/vpn"; chmod 0700 "${SYSROOT}/etc/hugmesh/vpn"

# ── Egress-VPN reconcile bridge (signed per-node export consumer) — DEFAULT-OFF ─
# Bake the reconcile agent + its verify lib + the OpenRC service into every node
# image. INERT until enabled (the optional-services gate enables the service + cron
# when the egress-VPN service is selected; with no transport/assignment it is a
# verified no-op). REUSES the baked registry-pub.ed25519 (Layer-B's key — never
# re-bake). The cron drop-in is STAGED at /etc/hugmesh/registry (the gate places
# it into /etc/cron.d on selection), mirroring the device-registry-sync staging.
cp "${SHARED_SPECS}/usr/sbin/hugmesh-vpn-reconcile" "${SYSROOT}/usr/sbin/hugmesh-vpn-reconcile"
chmod +x "${SYSROOT}/usr/sbin/hugmesh-vpn-reconcile"
cp "${SHARED_SPECS}/usr/lib/hugmesh/vpn-verify.sh" "${SYSROOT}/usr/lib/hugmesh/vpn-verify.sh"
cp "${SHARED_SPECS}/etc/init.d/hugmesh-vpn-reconcile" "${SYSROOT}/etc/init.d/hugmesh-vpn-reconcile"
chmod +x "${SYSROOT}/etc/init.d/hugmesh-vpn-reconcile"
cp "${SHARED_SPECS}/etc/cron.d/hugmesh-vpn-reconcile" "${SYSROOT}/etc/hugmesh/registry/cron-vpn-reconcile"

# ── Tor v3 onion (hidden) service (signed-export-free; keypair minted first-boot) — DEFAULT-OFF ─
# Bake the onion-service reconcile agent + its OpenRC oneshot + the 24h cron into every
# rpi5 image (unconditionally — unlike x86, whose bake skips --unaffiliated). INERT
# until enabled: the runlevel gate below links the DISTRO `tor` service + this
# reconcile agent ONLY when _tor_node_selected (net-vpn/tor is added then).
# The agent (ordered `before tor`) writes the managed /etc/tor/torrc + mints/persists the
# v3 onion keypair OFF-GIT under /var/lib/tor/hugmesh-onion. The cron drop-in is STAGED
# at /etc/hugmesh/registry (the gate places it into /etc/cron.d on selection).
cp "${SHARED_SPECS}/usr/sbin/hugmesh-tor-reconcile"   "${SYSROOT}/usr/sbin/hugmesh-tor-reconcile";   chmod +x "${SYSROOT}/usr/sbin/hugmesh-tor-reconcile"
# Its ingress half (#614): admits the exported onions as fe-gateway Ingress hosts from a
# control-plane node; run by the same cron drop-in (*/5), inert without a hostname.
cp "${SHARED_SPECS}/usr/sbin/hugmesh-tor-ingress-admit" "${SYSROOT}/usr/sbin/hugmesh-tor-ingress-admit"; chmod +x "${SYSROOT}/usr/sbin/hugmesh-tor-ingress-admit"
# Its export half (#629, the node side of hugmesh-admin-bff-api#108): fetches admin-bff's
# SIGNED per-node Tor export over the node's mTLS identity, verifies it against the baked
# key-USB public half (tor-verify.sh sources the SAME registry-verify.sh baked above),
# applies the managed upstream / domain-list files atomically, re-runs the reconcile, and
# reports the exported onions back. Run every minute by the same cron drop-in, so it is
# inert unless tor is selected; a node without node.env does nothing.
cp "${SHARED_SPECS}/usr/sbin/hugmesh-tor-export-sync" "${SYSROOT}/usr/sbin/hugmesh-tor-export-sync"; chmod +x "${SYSROOT}/usr/sbin/hugmesh-tor-export-sync"
# Its person-facing half (#1642 step b): `hugmesh-tor-rotate <slug>` gives ONE Tor domain
# a new random onion address now (two confirmations; the reconcile does the key work).
cp "${SHARED_SPECS}/usr/sbin/hugmesh-tor-rotate"      "${SYSROOT}/usr/sbin/hugmesh-tor-rotate";      chmod +x "${SYSROOT}/usr/sbin/hugmesh-tor-rotate"
cp "${SHARED_SPECS}/usr/lib/hugmesh/tor-verify.sh"    "${SYSROOT}/usr/lib/hugmesh/tor-verify.sh"
cp "${SHARED_SPECS}/etc/init.d/hugmesh-tor-reconcile" "${SYSROOT}/etc/init.d/hugmesh-tor-reconcile"; chmod +x "${SYSROOT}/etc/init.d/hugmesh-tor-reconcile"
cp "${SHARED_SPECS}/etc/cron.d/hugmesh-tor-reconcile"  "${SYSROOT}/etc/hugmesh/registry/cron-tor-reconcile"

# ── Domain-registry -> brand-repo bridge (#4) — DEFAULT-OFF optional service ─────
# Bake the reconcile agent + its source-and-extend verify lib (domain-verify.sh) +
# the OpenRC service into every node image. INERT until enabled: the gate below
# links the service + cron ONLY when `domain-registry-bridge` is selected; absent a
# real key the verify fail-closes; absent transport it keeps cache + emits nothing.
# REUSES the baked registry-pub.ed25519 (Layer-B's key — never re-bake). The agent
# drives the EXISTING gen-keystores.sh + generate-brand-repos.sh, so those two
# generators are baked under /usr/share/hugmesh/generator for the agent to exec.
# The cron drop-in is STAGED at /etc/hugmesh/registry (gate places it on select),
# mirroring the device-registry-sync / vpn-reconcile staging.
cp "${SHARED_SPECS}/usr/sbin/hugmesh-domain-reconcile" "${SYSROOT}/usr/sbin/hugmesh-domain-reconcile"
chmod +x "${SYSROOT}/usr/sbin/hugmesh-domain-reconcile"
cp "${SHARED_SPECS}/usr/lib/hugmesh/domain-verify.sh" "${SYSROOT}/usr/lib/hugmesh/domain-verify.sh"
cp "${SHARED_SPECS}/etc/init.d/hugmesh-domain-reconcile" "${SYSROOT}/etc/init.d/hugmesh-domain-reconcile"
chmod +x "${SYSROOT}/etc/init.d/hugmesh-domain-reconcile"
cp "${SHARED_SPECS}/etc/cron.d/hugmesh-domain-reconcile" "${SYSROOT}/etc/hugmesh/registry/cron-domain-reconcile"
# The two build-time generators the bridge drives at runtime (read-only payload).
mkdir -p "${SYSROOT}/usr/share/hugmesh/generator/scripts" "${SYSROOT}/usr/share/hugmesh/generator/templates"
cp "${SCRIPT_DIR}/scripts/gen-keystores.sh"     "${SYSROOT}/usr/share/hugmesh/generator/scripts/gen-keystores.sh"
cp "${SCRIPT_DIR}/generate-brand-repos.sh"      "${SYSROOT}/usr/share/hugmesh/generator/generate-brand-repos.sh"
cp -r "${SCRIPT_DIR}/templates/."               "${SYSROOT}/usr/share/hugmesh/generator/templates/"
chmod +x "${SYSROOT}/usr/share/hugmesh/generator/scripts/gen-keystores.sh" "${SYSROOT}/usr/share/hugmesh/generator/generate-brand-repos.sh"

mkdir -p "${SYSROOT}/etc/hugmesh"
echo "${ROLE}"           > "${SYSROOT}/etc/hugmesh/role"
echo "${CLUSTER_DOMAIN}" > "${SYSROOT}/etc/hugmesh/cluster-domain"
# omnibus only: record its RAM floor (/etc/hugmesh/min-ram-mb) on the image.
if [ "${ROLE}" = "omnibus" ]; then
    node_role_bake_min_ram "${SYSROOT}" "${ROLE}"
fi
# Orchestration superdomain (WS-SUPER-B): record the mesh plane the image joins.
if [ -n "${SUPERDOMAIN}" ]; then
    echo "${SUPERDOMAIN}" > "${SYSROOT}/etc/hugmesh/superdomain"
    info "Baked orchestration superdomain -> /etc/hugmesh/superdomain (${SUPERDOMAIN})"
fi
# Per-domain IdP choice (#509): /etc/hugmesh/domain-idp, own domains only; absent otherwise.
domain_idp_bake "${SYSROOT}/etc/hugmesh"
# Go live when ready (#1201): /etc/hugmesh/domain-go-live; absent without --domain-go-live.
domain_golive_bake "${SYSROOT}/etc/hugmesh"
# Extra trust anchors (#588): /usr/local/share/ca-certificates + the current bundle.
trust_ca_bake "${SYSROOT}"
# Runtime ENV marker (test|prod). Read by bootstrap/provision; also documents
# the image's posture. test => LAN wildcard DNS authoritative; prod => public.
echo "${ENV}"            > "${SYSROOT}/etc/hugmesh/env"
# Bake the brand's mesh control-server URL so keys-provision can read it at
# first boot (env does not survive to first boot). Empty = local-first: the
# control node defaults server_url to its own LAN IP (resolve_endpoint).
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
# Mesh control over Tor (OPT-IN; docs/MESH-CONTROL-OVER-TOR.md): the node-local control
# relay + keeper and the transport default keys-provision falls back to. lan bakes none
# of it. (In a Tor mode headscale runs without OIDC: keys-provision removes the block.)
if [ "${MESH_CONTROL_TRANSPORT:-lan}" != lan ]; then
    mkdir -p "${SYSROOT}/usr/sbin" "${SYSROOT}/etc/init.d"
    cp "${SHARED_SPECS}/usr/sbin/hugmesh-mesh-control-relay" "${SYSROOT}/usr/sbin/hugmesh-mesh-control-relay"
    chmod +x "${SYSROOT}/usr/sbin/hugmesh-mesh-control-relay"
    for _mc in hugmesh-mesh-control-relay hugmesh-mesh-control-keeper; do
        cp "${SHARED_SPECS}/etc/init.d/${_mc}" "${SYSROOT}/etc/init.d/${_mc}"; chmod +x "${SYSROOT}/etc/init.d/${_mc}"
    done
    echo "${MESH_CONTROL_TRANSPORT}" > "${SYSROOT}/etc/hugmesh/mesh-control-transport"
    info "Baked mesh control over Tor (${MESH_CONTROL_TRANSPORT}): relay + keeper; keys-provision links them from the KEYS stick"
else
    rm -f "${SYSROOT}/etc/hugmesh/mesh-control-transport"
fi
# Per-node network options (Wi-Fi, VPN, PKI discovery): scripts/_node-network-lib.sh.
nn_bake "${SYSROOT}" "${SHARED_SPECS}" "${ROLE}" "${MESH_CONTROL_NAME:-}"
# Mesh secrets store (#224): the Vault connection facts keys-provision seeds ESO
# from when the KEYS manifest has no .vault block. "" = byte no-op; desktop = warn.
bake_vault_conf
if ${STANDALONE}; then
    # STANDALONE desktop: bake the marker so keys-provision skips all
    # mesh-seeking no-ops and a normal LOCAL USER logs in with the build-set
    # password (mirrors build-x86-host-stage4.sh). Only --role desktop can set
    # STANDALONE (guarded above).
    #
    # NOTE: a --role desktop build WITHOUT --standalone deliberately does NOT
    # write this marker (it wants headscale/tailscale mesh join). That means
    # provision.sh's non-standalone k8s block (provision_kubernetes/_calico/
    # _vault/_backup/_update/_hugmesh) still runs on a ROLE_CLIENT sysroot
    # with no containerd/kubeadm/kubelet binaries and no cluster tree — this
    # is safe ONLY because each of those functions self-guards on binary/
    # kubeconfig/manifest-key presence; keep that guard when touching them.
    echo "true" > "${SYSROOT}/etc/hugmesh/standalone"
    info "Standalone desktop: local user '${DEFAULT_USER}', no mesh."
fi
# The cluster GitOps tree (ArgoCD/Casdoor apps) is meaningless on a client
# desktop — it never runs kubeadm/joins the cluster — so skip it for
# --role desktop (ROLE_CLIENT), same as the containerd/kubelet config above.
if ! ${ROLE_CLIENT} && [ -d "${SHARED_SPECS}/cluster" ]; then
    mkdir -p "${SYSROOT}/var/lib/hugmesh"
    cp -r "${SHARED_SPECS}/cluster" "${SYSROOT}/var/lib/hugmesh/cluster"
    info "Installed cluster GitOps payload (role=${ROLE})"
    # Only parameterize the games host URLs when games is actually selected; when
    # games is opt-out (default) gate_optional_services prunes it below anyway.
    case " ${OPTIONAL_SERVICES} " in
        *" games "*) parameterize_games_domain ;;  # rewrite .games -> ${GAMES_DOMAIN} (BEFORE rebrand; fixes games OIDC iss on the subdomain default)
    esac
    gate_env_apps              # prune ENV-specific ArgoCD apps from the baked copy
    bake_host_firewall         # Layer 3: host nftables backstop for RELEASE_STATE (independent of gate_env_apps' K8s-manifest layer)
    gate_optional_services     # prune OPTIONAL services (akkoma/tuwunel/phpbb/games) not in OPTIONAL_SERVICES
    gate_backing_services      # MANAGED backing services: prune in-mesh datastore + repoint consumer at hosted endpoint (empty selection = no-op)
fi

# Apply the configured brand/domain to the baked tree (no-op for defaults).
# Runs AFTER gate_env_apps so the surviving lan-dns/cloudflared manifests get
# their hugmesh.net -> ${CLUSTER_DOMAIN} rewrite too.
rebrand_sysroot
# I6.3: AFTER rebrand — idp.conf bake + issuer/JWKS rewrite + Casdoor-app gating +
# README-IDP.md. casdoor default = guaranteed no-op (byte-identity).
apply_idp_external
# #266: the own-Casdoor domains of --domain-idp become the baked casdoor-domains
# ApplicationSet elements (AFTER rebrand_sysroot, so nothing rewrites them).
domain_idp_render_appset "${SYSROOT}/var/lib/hugmesh/cluster" "${BRAND}"
# #1587: each domain's --domain-favicon becomes the admin-bff's icon seed (also AFTER
# rebrand_sysroot: nothing may rewrite the encoded bytes).
domain_favicon_render "${SYSROOT}/var/lib/hugmesh/cluster"
# #1643: --home-domain becomes the home BFF's host-domain (also AFTER rebrand_sysroot).
home_domain_render "${SYSROOT}/var/lib/hugmesh/cluster"
# #1609: --page-editors becomes the admin-bff's page editor seed (also AFTER
# rebrand_sysroot, which would rewrite a repository name holding "hugmesh-").
page_editors_render "${SYSROOT}/var/lib/hugmesh/cluster"
# ENV=prod: pin every served first-party image to the release tag in the baked
# Applications, which ArgoCD reads (the manifests it serves come from git). AFTER
# rebrand_sysroot: the names come from the unbaked git copy (scripts/_prod-gate-lib.sh).
if [ "${ENV}" = "prod" ]; then
    prod_gate_pin_served_images "${SYSROOT}/var/lib/hugmesh/cluster" "${SHARED_SPECS}/cluster" "${RELEASE_TAG}" \
        || { err "ENV=prod: a served first-party image could not be pinned to ${RELEASE_TAG} (see above); refusing to build a prod image"; exit 1; }
fi

mkdir -p "${SYSROOT}/etc/local.d"
[ -f "${SHARED_SPECS}/etc/local.d/01-firstboot.start.tmpl" ] || {
    err "missing first-boot finaliser template: ${SHARED_SPECS}/etc/local.d/01-firstboot.start.tmpl"; exit 1; }
render_template "${SHARED_SPECS}/etc/local.d/01-firstboot.start.tmpl" "${SYSROOT}/etc/local.d/01-firstboot.start"
chmod +x "${SYSROOT}/etc/local.d/01-firstboot.start"
# Root-only: the finaliser carries the crypt(3) hash of --local-pass, and a
# world-readable copy in the image (and on the live ISO) is an offline-crack target.
chmod go-rwx "${SYSROOT}/etc/local.d/01-firstboot.start"

# Hostname, timezone, locale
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

# CNI / containerd directories — cluster-node roles only.
if ! ${ROLE_CLIENT}; then
    mkdir -p "${SYSROOT}/opt/cni/bin"
    mkdir -p "${SYSROOT}/etc/cni/net.d"
    mkdir -p "${SYSROOT}/etc/containerd/certs.d"
fi

# OpenRC service links
mkdir -p "${SYSROOT}/etc/runlevels/default"
# growroot expands the root fs to fill the medium on first boot; it orders itself
# before keys-provision so provisioning sees the full disk (no-op in containers).
# NOTE: no 'firewall' entry — that name is an OpenRC virtual and firewalld is a
# deliberate ARM exclusion anyway (the old unconditional entry was DANGLING);
# hugmesh-firewall-reconcile (nftables, cluster roles below) owns the firewall.
DEFAULT_SVCS=(sshd NetworkManager cronie haveged growroot keys-provision auditd local chronyd)
if ! ${ROLE_CLIENT}; then
    # hugmesh-firewall-reconcile's files are only ever baked for cluster-node
    # roles (bake_host_firewall() is called from inside the `! ROLE_CLIENT &&
    # -d cluster` block above) — enabling the service here too, never on the
    # desktop branch below, mirrors build-x86-host-stage4.sh's own SVCS split.
    DEFAULT_SVCS+=(hugmesh-firewall-reconcile hugmesh-coturn-firewall hugmesh-go-live-reconcile hugmesh-go-live-at-ready containerd kubelet)
else
    # Desktop session bring-up: dbus + elogind (seat/login manager) + the
    # display-manager OpenRC service (provided by gui-libs/display-manager-init,
    # configured via /etc/conf.d/display-manager below). Mirrors
    # build-frite-stage4.sh/build-jetson-stage4.sh's DESKTOP=light wiring.
    DEFAULT_SVCS+=(dbus elogind display-manager)
    mkdir -p "${SYSROOT}/etc/conf.d"
    echo 'DISPLAYMANAGER="lightdm"' > "${SYSROOT}/etc/conf.d/display-manager"
    # Wire the greeter + default session explicitly: with only lightdm-gtk-greeter
    # installed the stock greeter-session (example-gtk-gnome) is absent -> blank
    # greeter. Mirrors build-frite-stage4.sh/build-jetson-stage4.sh's identical fix.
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
    dc_bake_desktop "${SYSROOT}" "build-rpi5" || { err "Desktop-step bake failed (see above)"; exit 1; }
    # Emulated-desktop display (QEMU runner --display spice): the session-side
    # autofit applier (xrandr --auto on a virtio-gpu/qxl preferred-mode change) and
    # the boot-time spice-vdagentd starter (only when the SPICE virtio port exists,
    # so a physical board never shows a failed service). Packages come from the
    # desktop list (spice-vdagent + its policy module). No DRM_VIRTIO_GPU in this
    # board's kernel yet, so the applier is dormant until that lands; the files
    # are staged now so the five desktop images stay 1:1.
    mkdir -p "${SYSROOT}/usr/libexec/hugmesh" "${SYSROOT}/etc/xdg/autostart" "${SYSROOT}/etc/local.d"
    cp "${SHARED_SPECS}/usr/libexec/hugmesh/vm-autofit"               "${SYSROOT}/usr/libexec/hugmesh/vm-autofit"
    cp "${SHARED_SPECS}/etc/xdg/autostart/hugmesh-vm-autofit.desktop" "${SYSROOT}/etc/xdg/autostart/hugmesh-vm-autofit.desktop"
    cp "${SHARED_SPECS}/etc/local.d/20-spice-vdagent.start"          "${SYSROOT}/etc/local.d/20-spice-vdagent.start"
    chmod 0755 "${SYSROOT}/usr/libexec/hugmesh/vm-autofit" "${SYSROOT}/etc/local.d/20-spice-vdagent.start"
    # Greeter SSO login path (scripts/_desktop-sso-lib.sh): /etc/pam.d/lightdm with
    # the device-flow helper in front of the local password path, the greeter hint
    # and (SSO on, mesh posture) the baked desktop-governance templates. Staged
    # pre-emerge so CONFIG_PROTECT keeps the stack; asserted after the emerge.
    desktop_sso_bake "${SYSROOT}" "${SHARED_SPECS}" \
        "$(${SKIP_SSO} && echo false || echo true)" "${CLUSTER_DOMAIN}" "${BRAND_TITLE}" \
        "$(${STANDALONE} && echo standalone || echo mesh)" "${SSO_ISSUER}" \
        || { err "greeter SSO bake failed (see above)"; exit 1; }
fi
# Opt-in host-binary auto-update: link the boot oneshot + cadence cron into the
# default runlevel as PLUMBING (every node), but the poller is DEFAULT-OFF / INERT —
# it pulls nothing until a superadmin sets enabled:true in the hugmesh-update-policy
# ConfigMap (fail-safe-to-OFF: an absent/unreachable policy => NO pull).
DEFAULT_SVCS+=(hugmesh-update)
# headscale runs on the PKI/identity node, the one-node omnibus cluster and a
# generic all-in-one image (node_role_runs_headscale, scripts/_node-role-lib.sh).
if node_role_runs_headscale "${ROLE}"; then
    DEFAULT_SVCS+=(headscale)
fi
# tailscale client everywhere unless the mesh / client is skipped
if ! ${SKIP_MESH} && ! ${SKIP_TAILSCALE}; then
    DEFAULT_SVCS+=(tailscaled)
fi
# Egress VPN (DEFAULT-OFF optional service): link the signed-export RECONCILE
# agent into the default runlevel ONLY when egress-vpn is selected. The
# hugmesh-egress-vpn service itself is NOT linked here — the reconcile agent
# enables it (rc-update add) once a verified assignment lands, so a selected-but-
# unassigned node carries the agent + an inert service (no tunnel, no leak). The
# 60s reconcile cron drop-in (staged at /etc/hugmesh/registry/cron-vpn-reconcile)
# is installed alongside.
if _opt_selected egress-vpn; then
    DEFAULT_SVCS+=(hugmesh-vpn-reconcile)
    if [ -f "${SYSROOT}/etc/hugmesh/registry/cron-vpn-reconcile" ]; then
        mkdir -p "${SYSROOT}/etc/cron.d"
        cp -f "${SYSROOT}/etc/hugmesh/registry/cron-vpn-reconcile" \
              "${SYSROOT}/etc/cron.d/hugmesh-vpn-reconcile"
        info "OPTIONAL_SERVICES: egress-vpn selected — linked hugmesh-vpn-reconcile + 60s cron"
    fi
fi
# Tor v3 onion (hidden) service (DEFAULT-OFF optional service): when _tor_node_selected
# (tor selected on a cluster-node role; net-vpn/tor is added to the package set then),
# link BOTH TOR_NODE_SERVICES into the default runlevel: the DISTRO `tor` service
# (OpenRC supervises the daemon) and hugmesh-tor-reconcile (decision 70 = B on #347).
# The reconcile agent is ordered `before tor`, owns only the managed torrc + the
# off-git onion keypairs, and converges an ALREADY-RUNNING tor idempotently (reload on
# a torrc change, nothing otherwise). As the boot oneshot it never starts tor (OpenRC
# does, right after it — a nested start would stall the boot on the oneshot's lock);
# only its cron (@reboot + 24h) starts a stopped one — never a second daemon.
# The 24h refresh cron (staged at /etc/hugmesh/registry/cron-tor-reconcile) is
# installed alongside. Unselected => neither linked + net-vpn/tor absent.
if _tor_node_selected; then
    DEFAULT_SVCS+=("${TOR_NODE_SERVICES[@]}")
    if [ -f "${SYSROOT}/etc/hugmesh/registry/cron-tor-reconcile" ]; then
        mkdir -p "${SYSROOT}/etc/cron.d"
        cp -f "${SYSROOT}/etc/hugmesh/registry/cron-tor-reconcile" \
              "${SYSROOT}/etc/cron.d/hugmesh-tor-reconcile"
        info "OPTIONAL_SERVICES: tor selected — linked ${TOR_NODE_SERVICES[*]} + @reboot/24h cron (reconcile converges the running daemon)"
    fi
fi
# #582: the Tor domains of --tor-domain become this node's /etc/hugmesh/tor/domains
# (one onion key directory name per line; hugmesh-tor-reconcile mints each domain's
# onion at first boot). Nothing without the flag; dropped with a warning when tor
# is not selected on a node role.
tor_domains_render "${SYSROOT}" "$(_tor_node_selected && echo on || echo off)"
# Domain-registry -> brand-repo bridge (#4, DEFAULT-OFF optional service): link the
# signed-export RECONCILE agent into the default runlevel ONLY when the
# `domain-registry-bridge` service is selected. When unselected the OpenRC service
# is never linked and no cron drop-in exists -> ZERO boot/cron execution (gate 1 of
# 3; the placeholder-key + no-transport gates fail-close the rest). The 60s cron
# (staged at /etc/hugmesh/registry/cron-domain-reconcile) is installed alongside.
if _opt_selected domain-registry-bridge; then
    DEFAULT_SVCS+=(hugmesh-domain-reconcile)
    if [ -f "${SYSROOT}/etc/hugmesh/registry/cron-domain-reconcile" ]; then
        mkdir -p "${SYSROOT}/etc/cron.d"
        cp -f "${SYSROOT}/etc/hugmesh/registry/cron-domain-reconcile" \
              "${SYSROOT}/etc/cron.d/hugmesh-domain-reconcile"
        info "OPTIONAL_SERVICES: domain-registry-bridge selected — linked hugmesh-domain-reconcile + 60s cron"
    fi
fi
for svc in "${DEFAULT_SVCS[@]}"; do
    ln -sf "/etc/init.d/${svc}" "${SYSROOT}/etc/runlevels/default/${svc}" 2>/dev/null || true
done
# Belt-and-suspenders for shared / --resume sysroots: `ln -sf` only ADDS, so a prior
# role's run (the cross-build does pki first) can leave a headscale runlevel symlink
# behind that a worker image would then background-start. Remove it for any role that
# must NOT run the control server. (Pi audit finding, 2026-06-13.)
if ! node_role_runs_headscale "${ROLE}"; then
    rm -f "${SYSROOT}/etc/runlevels/default/headscale"
fi

# ── Radio hardening: WiFi + Bluetooth DISABLED BY DEFAULT ──────────────────
# Shrink the attack surface — by default neither radio comes up (modprobe.d
# blacklist + first-boot rfkill block + NM leaves WiFi unmanaged). ETHERNET +
# the Tailscale tailnet are UNTOUCHED. ENABLE_WIFI / ENABLE_BLUETOOTH re-enable.
harden_radios "${SYSROOT}"

# Root SSH login DISABLED by default (hardened). Write an AUTHORITATIVE sshd drop-in
# (00- prefix => sshd takes the FIRST PermitRootLogin value) from PERMIT_ROOT_LOGIN
# (no | prohibit-password | yes; default no). hardened.conf 'PermitRootLogin no' stays
# a fail-safe backstop; the non-root KEYS admin user is the entry point, so this never
# bricks a node. Re-enable with --permit-root-login yes.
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

info "Profile: ${PROFILE_PATH}"

cross_emerge() {
    # The builder image exports MAKEOPTS=-j4 (Dockerfile.build). An exported MAKEOPTS beats
    # package.env, so the per-package caps (env/lowmem-jobs.conf for llvm/clang) never applied
    # and cc1plus was OOM-killed. Unset it: make.conf's MAKEOPTS (rendered from JOBS) stays the
    # default and package.env can override it. Same rule as the x86 builder.
    unset MAKEOPTS
    # Keep emerge's log + dependency-metadata cache inside the work dir instead
    # of the host's /var/log + /var/cache/edb (which are root-owned). Still needs
    # to run as root: portage merges into the sysroot vdb and writes host caches.
    mkdir -p "${BUILD_ROOT}/log" "${BUILD_ROOT}/edb"
    # LANG/LC_ALL: a working locale (stage3 has none) or btrfs-progs etc. die with
    # "locale.Error: unsupported locale setting". --jobs=1: SERIALIZE package
    # builds — the payload's Go packages (kubelet/runc/cni-plugins...) were
    # OOM-killed at high concurrency on x86; one cross-Go build at a time keeps
    # RAM bounded (override with CROSS_EMERGE_JOBS). (Mirrors the x86 builder.)
    LANG=C.UTF-8 LC_ALL=C.UTF-8 \
    ROOT="${SYSROOT}" \
    SYSROOT="${SYSROOT}" \
    PORTAGE_CONFIGROOT="${SYSROOT}" \
    EMERGE_LOG_DIR="${BUILD_ROOT}/log" \
    PORTAGE_DEPCACHEDIR="${BUILD_ROOT}/edb" \
    "${CROSS_TARGET}-emerge" \
        --jobs="${CROSS_EMERGE_JOBS:-1}" \
        --load-average="${JOBS}" \
        --with-bdeps=n \
        --usepkg=y --binpkg-respect-use=y \
        "$@"
}

banner "Emerging @system (hardened, cross-compiled)"

# A cross-built stage4 must NOT (cross-)rebuild the toolchain. Cross-building a
# target gcc/glibc/binutils and their target libs fails under crossdev with
# "configure: error: C compiler cannot create executables" (the build can't run
# freshly-built target binaries on the x86 host). The crossdev cross-compiler
# already provides the toolchain and the seed stage3 provides the target libc,
# so keep them as-is. Opt back in (rarely works) with REBUILD_TOOLCHAIN=true.
REBUILD_TOOLCHAIN="${REBUILD_TOOLCHAIN:-false}"
if ${REBUILD_TOOLCHAIN}; then
    CROSS_EXCLUDE=()
    warn "Toolchain rebuild ENABLED — cross-building gcc/glibc/binutils (usually fails)"
else
    CROSS_EXCLUDE=(--exclude sys-devel/gcc --exclude sys-devel/gcc-config
                   --exclude sys-libs/glibc --exclude sys-devel/binutils)
    info "Keeping crossdev/seed toolchain (set REBUILD_TOOLCHAIN=true to cross-rebuild it)"
fi

# ── binpkg-pool fingerprint preflight (shared-binpkg SIGILL guard) ─────────────
# Before the FIRST --usepkg cross_emerge consumes ${POOL_DIR}, verify the
# pool's fingerprint (CHOST + exact CFLAGS/-mcpu + CXXFLAGS + profile, read from the
# rendered make.conf) matches THIS build. rpi5/rpi4/rpi3 differ only in -mcpu, and
# portage's --binpkg-respect-use checks USE only, never CFLAGS — so this is the ONLY
# check that catches a cortex-a76 pool being reused for an a72/a53 build (SIGILL).
# Fresh pool ⇒ stamped; mismatch ⇒ abort. Belt-and-suspenders over the per-board
# BUILD_SUBDIR isolation (Lane 2).
# sa_pool_guard runs that SAME preflight under the pool lock (two builds must not
# race the stamp file) — the guard itself is never bypassed.
sa_pool_guard "${POOL_DIR}" "${SYSROOT}/etc/portage/make.conf" "${PROFILE_PATH:-}" \
    || { err "binpkg pool ABI mismatch (see above) — refusing --usepkg reuse."; exit 1; }

# A single unsatisfiable atom (bad name, REQUIRED_USE, masked dep) fails the
# WHOLE batch dependency calc — and --keep-going can't rescue a calc failure,
# so nothing installs (incl. raspberrypi-sources → no kernel). If the batch
# fails, fall back to per-package emerges so one bad atom can't sink the rest.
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
# packages under the right group. This builder serves BOTH the mesh/node roles
# (generic|pki|backend|frontend, the case arm above) and the standalone/client
# posture (--role desktop [+ --standalone]) — the role only changes which atoms
# resolve_stage4_packages() returns, never WHICH emerges run — so instrumenting
# here covers mesh AND standalone builds on this platform with one change.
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

banner "Emerging role payload (stage4, cross-compiled)"

# Resolved via resolve_stage4_packages() (defined above "Verifying
# prerequisites") — the SAME single-sourced resolver the qemu preflight
# consulted at t=0, so the two can never drift.
mapfile -t STAGE4_PACKAGES < <(resolve_stage4_packages)
xd_validate "${EXTRA_DRIVERS}" || { err "--extra-drivers: see the list above"; exit 1; }
xd_apply_packages STAGE4_PACKAGES ${ROLE_CLIENT} "${LINUX_FIRMWARE}" "${EXTRA_DRIVERS}"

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

# The packages.list payload is MANDATORY for a usable role image — fail LOUDLY
# if the core set is missing rather than ship a payload-less stage4. The
# '|| warn' emerges above are allowed to continue (so one bad atom can't sink
# the whole list), which means THIS is the gate: the exact silent-failure
# class that shipped hollow x86 images for weeks (see build-x86-host-stage4.sh's
# matching "stage4 payload incomplete" assert). Binaries are aarch64, so test
# for file presence in the sysroot rather than command -v.
_payload_missing=""
_payload_bins=(NetworkManager nmcli sshd auditd crond jq parted)
# flashrom + rpi-eeprom-update only exist on --board rpi4/rpi5 — --board rpi3
# excludes dev-embedded/rpi-eeprom entirely (see the STAGE4_PACKAGES prune
# above), so neither binary is ever emerged on that board; asserting their
# presence there would fail this gate on a perfectly correct rpi3 image.
if [ "${BOARD}" != "rpi3" ]; then
    _payload_bins+=(flashrom rpi-eeprom-update)
fi
if ! ${ROLE_CLIENT}; then
    _payload_bins+=(kubelet kubeadm kubectl containerd)
else
    _payload_bins+=(Xorg openbox lxsession pcmanfm lightdm)
fi
# LUKS2 root (--encrypt-root): cryptsetup formats/opens the root at install time,
# dracut generates the disk-boot initramfs that unlocks it at boot — both are
# only conditionally emerged (cryptsetup is unconditional today, but assert it
# here too now that it's load-bearing for a NEW use case: the root, not just an
# attached data disk), so assert them explicitly rather than discovering a
# silent emerge failure only on real hardware.
${ENCRYPT_ROOT} && _payload_bins+=(cryptsetup dracut)
for _b in "${_payload_bins[@]}"; do
    _found=false
    for _d in usr/bin usr/sbin bin sbin; do
        if [ -e "${SYSROOT}/${_d}/${_b}" ]; then _found=true; break; fi
    done
    ${_found} || _payload_missing="${_payload_missing} ${_b}"
done
if [ -n "${_payload_missing}" ]; then
    err "stage4 payload incomplete — missing:${_payload_missing}"
    err "packages.list did not fully merge; review the emerge output above."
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
info "Stage4 payload verified (${_payload_bins[*]})"

# ── REQUESTED-ATOM COMPLETENESS GATE (scripts/_payload-gate-lib.sh) ───────────
# The binary probe above only covers a HANDFUL of well-known commands, so a
# package that fails under --keep-going ships a SILENTLY DEGRADED image that
# still looks like a clean build. Not theoretical on THIS builder: session
# 20260719-103006-a775c2's pki/be/fe rpi5 logs all carry "WARNING:   skipped
# net-firewall/firewalld" (a glib[introspection] USE conflict), the very next
# assert printed "Stage4 payload verified (...)" (pki log line 3817), and all
# three .img.xz artifacts shipped with NO firewall plus a dangling 'firewall'
# runlevel entry (DEFAULT_SVCS enabled that alias unconditionally back then;
# the alias itself is gone now — it shadowed the OpenRC virtual). So: every
# atom we asked for must be in the TARGET sysroot's vdb — cross_emerge() merges
# with ROOT="${SYSROOT}", so that is the vdb the gate queries (never the
# host's). The kernel tier (sys-kernel/raspberrypi-sources) fails the build
# even under --allow-missing-packages: without it Phase 3 warn-skips and the
# default .img artifact hard-fails HOURS later at Phase 5 — fail here, before
# the mesh fetch and the multi-minute kernel phase, while the emerge output is
# still on screen. --skip-kernel is the only sanctioned kernel opt-out.
_kernel_gate_atom="sys-kernel/raspberrypi-sources"
${SKIP_KERNEL} && _kernel_gate_atom=""
requested_atom_gate "${SYSROOT}" "${BUILD_ROOT}" "build-rpi5" \
    "${ALLOW_MISSING_PACKAGES}" "${_kernel_gate_atom}" "${STAGE4_PACKAGES[@]}" \
    || { err "requested-atom completeness gate failed (see the missing-atom list above)."; exit 1; }

# ── --packages-only: prebuild the binpkg pool, then STOP before image assembly ──
# The cross_emerge above populated PKGDIR (${POOL_DIR}) under
# FEATURES=buildpkg, and the payload assert just confirmed the pool built the role
# set. In --packages-only mode we exit NOW — before boot config, mesh, the kernel,
# and img/tar assembly — so the ONLY output is the PER-BOARD binpkg pool a later
# per-role image build reuses via --usepkg (guarded by the fingerprint preflight).
# The pool lives in ${POOL_DIR} (outside the sysroot, per-board via the
# Lane-2 subdir), so it is never stripped. We emit NOTHING image-shaped.
if ${PACKAGES_ONLY}; then
    info "--packages-only: per-board binpkg pool prebuilt at ${POOL_DIR} — skipping image assembly (PLAN_PACKAGES_ONLY=1)"
    exit 0
fi

# ── 7a. Boot config (AFTER firmware is merged) ─────────────────────
# Written now — not in the spec-install phase — so raspberrypi-firmware's
# pkg_preinst didn't die on a pre-existing /boot/config.txt|cmdline.txt. Our
# templated versions are authoritative and overlay the firmware's defaults.
if [ -d "${SYSROOT}/boot" ]; then
    render_template "${SPECS_DIR}/boot/config.txt.tmpl"   "${SYSROOT}/boot/config.txt"
    render_template "${SPECS_DIR}/boot/cmdline.txt.tmpl"  "${SYSROOT}/boot/cmdline.txt"
    rpi_selinux_boot_variants "${SYSROOT}/boot" \
        || { err "could not derive the SELinux boot files (cmdline-rescue.txt, cmdline-enforcing-test.txt, tryboot.txt)"; exit 1; }
    info "Boot config written (config.txt + cmdline.txt + SELinux rescue/trial files) over the firmware defaults"
fi

if ${SKIP_MESH}; then
    banner "SKIPPED mesh VPN (--skip-mesh)"
else
    banner "Installing mesh VPN (headscale + tailscale, arm64)"

    # Pinned versions (HEADSCALE_VERSION / TAILSCALE_VERSION) + publisher checksum
    # verification: headscale releases ship checksums.txt; tailscale ships a
    # <tgz>.sha256 sidecar. We fetch the manifest, verify sha256, and ABORT on any
    # mismatch — a tampered binary can no longer reach the mesh runlevel. The
    # file(1) ELF-arch check is kept as cheap defense-in-depth.
    HS_REL="https://github.com/juanfont/headscale/releases/download/v${HEADSCALE_VERSION}"
    HS_URL="${HS_REL}/headscale_${HEADSCALE_VERSION}_linux_arm64"
    HS_BIN="${SYSROOT}/usr/bin/headscale"
    info "Fetching headscale ${HEADSCALE_VERSION}..."
    if dlv_fetch_retry "${HS_URL}" "${HS_BIN}"; then
        # Verify sha256 against the release checksums.txt BEFORE trusting it.
        HS_SUMS="${BUILD_ROOT}/headscale_${HEADSCALE_VERSION}_checksums.txt"
        if ! dlv_fetch "${HS_REL}/checksums.txt" "${HS_SUMS}" \
           || ! dlv_verify_from_sumsfile "${HS_BIN}" "headscale_${HEADSCALE_VERSION}_linux_arm64" "${HS_SUMS}" sha256; then
            rm -f "${HS_BIN}"
            err "headscale ${HEADSCALE_VERSION} checksum verification FAILED — refusing to ship an unverified control-plane binary."
            exit 1
        fi
        chmod +x "${HS_BIN}"
        file "${HS_BIN}" | grep -q 'ELF.*aarch64' || {
            rm -f "${HS_BIN}"
            err "headscale binary is not aarch64 — check --headscale-version"
            exit 1
        }
        info "headscale installed + sha256-verified: /usr/bin/headscale"
    else
        rm -f "${HS_BIN}"   # curl -o may leave a truncated file behind
        err "headscale ${HEADSCALE_VERSION} fetch failed — the image enables the headscale"
        err "service in the default runlevel, so this would ship an inert mesh control plane."
        err "Retry, or pass --skip-mesh to opt out of the mesh VPN entirely."
        exit 1
    fi

    if ${SKIP_TAILSCALE}; then
        info "Skipping tailscale client (--skip-tailscale)"
    else
        TS_URL="https://pkgs.tailscale.com/stable/tailscale_${TAILSCALE_VERSION}_arm64.tgz"
        TS_TGZ="${BUILD_ROOT}/tailscale_${TAILSCALE_VERSION}_arm64.tgz"
        info "Fetching tailscale ${TAILSCALE_VERSION}..."
        if dlv_fetch_retry "${TS_URL}" "${TS_TGZ}"; then
            # Verify sha256 against the published <tgz>.sha256 sidecar BEFORE extracting.
            TS_SHA="${TS_TGZ}.sha256"
            if ! dlv_fetch "${TS_URL}.sha256" "${TS_SHA}" \
               || ! dlv_verify_sha256_sidecar "${TS_TGZ}" "${TS_SHA}"; then
                rm -f "${TS_TGZ}"
                err "tailscale ${TAILSCALE_VERSION} checksum verification FAILED — refusing to ship an unverified mesh client."
                exit 1
            fi
            TS_TMP="$(mktemp -d)"
            tar -C "${TS_TMP}" -xzf "${TS_TGZ}"
            TS_SUB="$(find "${TS_TMP}" -maxdepth 1 -type d -name 'tailscale_*' | head -1)"
            install -Dm0755 "${TS_SUB}/tailscale"  "${SYSROOT}/usr/bin/tailscale"
            install -Dm0755 "${TS_SUB}/tailscaled" "${SYSROOT}/usr/sbin/tailscaled"
            rm -rf "${TS_TMP}"
            info "tailscale installed + sha256-verified: /usr/bin/tailscale, /usr/sbin/tailscaled"
        else
            err "tailscale ${TAILSCALE_VERSION} fetch failed — the image enables tailscaled"
            err "in the default runlevel, so this would ship an inert mesh client."
            err "Retry, or pass --skip-tailscale (or --skip-mesh) to opt out."
            exit 1
        fi
    fi
fi

# ── SIGNED-KERNEL ARTIFACT CACHE (G4) ─────────────────────────────────────────
# Cross-compiling this kernel is the single longest step of an ARM image build, and
# it produces the SAME Image/DTBs/modules for every image of a board whose kernel
# version, config and signing identity have not moved. Those four things ARE the
# cache key (kc_cache_key) — the signing-key fingerprint included, so that a fleet
# re-key misses instead of silently reusing artifacts tied to a retired key.
#
# A HIT REPLACES THE COMPILE, NEVER A CHECK. The requested-atom payload gate (the
# #470 ARM completeness gate) runs BEFORE this phase and is untouched by it; the
# disk-initramfs build and every downstream artifact check run identically on a hit
# and on a miss. The in-tree KSPP/SELinux/k8s/LUKS config assertions are the only
# thing a hit skips, and they are safe to skip because they are a pure function of
# (kernel source tree, defconfig, fragments) — exactly what components 2 and 3 pin.
#
# WHAT IS CACHED: the kernel image, the DTBs/overlays this phase copies into /boot,
# and the /lib/modules/<kver> tree. The LUKS disk-initramfs is NOT cached: it is
# built later by build_disk_initramfs() from the assembled sysroot, so its inputs
# are not all known here (see docs/SHARED-BINPKG.md "Honest limits").
KCACHE_KEY=""; KCACHE_KVER=""; KCACHE_CFG=""; KCACHE_FP=""; KCACHE_HIT=false
KCACHE_TMP="${BUILD_ROOT}/kernel-cache-work"
KCACHE_BOOT_GLOBS=("${RPI_KERNEL_IMG}" "${RPI_DTB_PREFIX}*.dtb" overlays)

# kernel_release_fix <srctree> — Gentoo names this kernel 6.18.65_p20261127-raspberrypi. Programs
# that read `uname -r` as a version number cannot parse the underscore, and Cassandra then refuses
# to start. Same name with a dash; fails if the Makefile has no such line to read.
kernel_release_fix() {
    sed -i -E '/^EXTRAVERSION[[:space:]]*=/s/_/-/g' "$1/Makefile" \
        && grep -qE '^EXTRAVERSION[[:space:]]*=[[:space:]]*([-+].*)?$' "$1/Makefile"
}

# kernel_cache_inputs — the key inputs that are NOT config fragment files but still
# decide the produced artifacts (board defconfig name, cross toolchain + -mcpu,
# kernel image filename, DTB prefix).
kernel_cache_inputs() {
    local f="${BUILD_ROOT}/k.cache-inputs"
    mkdir -p "${BUILD_ROOT}" 2>/dev/null || return 1
    {
        printf 'board=%s\n'        "${BOARD}"
        printf 'defconfig=%s\n'    "${RPI_DEFCONFIG}"
        printf 'cpu=%s\n'          "${RPI_CPU}"
        printf 'cross-target=%s\n' "${CROSS_TARGET}"
        printf 'kernel-img=%s\n'   "${RPI_KERNEL_IMG}"
        printf 'dtb-prefix=%s\n'   "${RPI_DTB_PREFIX}"
        printf 'release-name=dashes\n'   # kernel_release_fix: do not reuse the older ones
    } > "${f}" 2>/dev/null || return 1
    [ -s "${f}" ] || return 1
    printf '%s' "${f}"
}

# kernel_cache_derive <fragment>... — set KCACHE_KEY, or leave it EMPTY (permanent
# MISS for this build). Every "component unavailable" path lands there on purpose.
kernel_cache_derive() {
    KCACHE_KEY=""; KCACHE_KVER=""; KCACHE_CFG=""; KCACHE_FP=""
    [ -n "${KERNEL_CACHE_ROOT}" ] || return 1
    local inputs
    KCACHE_KVER="$(kc_kver_from_srctree "${KERNEL_SRC}" 2>/dev/null || true)"
    [ -n "${KCACHE_KVER}" ] || { kc_info "kernel version unknown — cache MISS"; return 1; }
    inputs="$(kernel_cache_inputs || true)"
    [ -n "${inputs}" ] || { kc_info "cannot record the kernel cache inputs — MISS"; return 1; }
    KCACHE_CFG="$(kc_config_digest "$@" "${inputs}" || true)"
    [ -n "${KCACHE_CFG}" ] || { kc_info "cannot digest the kernel config fragments — MISS"; return 1; }
    # The fleet signing identity. These builders do not themselves sign the kernel
    # (see docs/SHARED-BINPKG.md "Honest limits"), so the identity comes from the
    # fleet cert the x86 builder persists under WORK_DIR, or from an explicit
    # HUGMESH_KERNEL_SIGNING_CERT. No identity ⇒ MISS, never a 3-component key.
    KCACHE_FP="$(kc_signing_fingerprint "${WORK_DIR}/secureboot/sb.crt" || true)"
    if [ -z "${KCACHE_FP}" ]; then
        kc_info "no fleet signing identity available — cache MISS (set"
        kc_info "HUGMESH_KERNEL_SIGNING_CERT to the fleet cert to enable kernel reuse)."
        return 1
    fi
    KCACHE_KEY="$(kc_cache_key "${BOARD}" "${KCACHE_KVER}" "${KCACHE_CFG}" "${KCACHE_FP}" || true)"
    [ -n "${KCACHE_KEY}" ] || return 1
    return 0
}

# kernel_cache_try_restore — rc 0 (KCACHE_HIT=true, RPI_KVER set) only on a
# VALIDATED hit whose payload actually unpacked. Anything else prunes and compiles.
kernel_cache_try_restore() {
    KCACHE_HIT=false
    [ -n "${KCACHE_KEY}" ] || return 1
    local entry kver
    entry="$(kc_lookup "${KERNEL_CACHE_ROOT}" "${BOARD}" "${KCACHE_KEY}" \
                "${KCACHE_KVER}" "${KCACHE_CFG}" "${KCACHE_FP}" || true)"
    [ -n "${entry}" ] || return 1
    rm -rf "${KCACHE_TMP}"; mkdir -p "${KCACHE_TMP}" || return 1
    if ! kc_restore "${entry}" "boot.tar=${KCACHE_TMP}/boot.tar" "modules.tar=${KCACHE_TMP}/modules.tar"; then
        kc_prune "${entry}" "payload could not be read back"; rm -rf "${KCACHE_TMP}"; return 1
    fi
    if ! kc_unpack "${KCACHE_TMP}/boot.tar" "${SYSROOT}/boot" \
       || ! kc_unpack "${KCACHE_TMP}/modules.tar" "${SYSROOT}/lib/modules"; then
        kc_prune "${entry}" "payload failed to unpack into the sysroot"
        rm -rf "${KCACHE_TMP}"; return 1
    fi
    rm -rf "${KCACHE_TMP}"
    # The restored module tree names the kernel release; build_disk_initramfs()
    # needs it for dracut --kver, exactly as the compile path's `make kernelrelease`
    # would have supplied it. No module tree ⇒ this is not a usable hit.
    kver="$(ls -1 "${SYSROOT}/lib/modules" 2>/dev/null | sort -V | tail -1 || true)"
    if [ -z "${kver}" ] || [ ! -d "${SYSROOT}/lib/modules/${kver}" ]; then
        kc_prune "${entry}" "restored payload carries no /lib/modules tree"
        return 1
    fi
    if [ ! -s "${SYSROOT}/boot/${RPI_KERNEL_IMG}" ]; then
        kc_prune "${entry}" "restored payload carries no ${RPI_KERNEL_IMG}"
        return 1
    fi
    # Entries stored before the config travelled with the modules: kubeadm would refuse
    # to start on a node built from one.
    if [ ! -s "${SYSROOT}/lib/modules/${kver}/config" ]; then
        kc_prune "${entry}" "stored before the kernel config was kept with the modules"
        rm -rf "${SYSROOT}/lib/modules/${kver}"
        return 1
    fi
    RPI_KVER="${kver}"
    KCACHE_HIT=true
    return 0
}

# kernel_cache_store — publish what the compile produced. Best-effort: a cache that
# cannot be written must never fail a build that otherwise succeeded.
kernel_cache_store() {
    [ -n "${KCACHE_KEY}" ] || return 0
    local names kver
    mapfile -t names < <(kc_names_matching "${SYSROOT}/boot" "${KCACHE_BOOT_GLOBS[@]}")
    if [ "${#names[@]}" -eq 0 ]; then
        kc_warn "kernel phase produced no /boot artifacts — nothing cached"; return 0
    fi
    kver="${RPI_KVER:-$(ls -1 "${SYSROOT}/lib/modules" 2>/dev/null | sort -V | tail -1 || true)}"
    [ -n "${kver}" ] && [ -d "${SYSROOT}/lib/modules/${kver}" ] || {
        kc_warn "no module tree under ${SYSROOT}/lib/modules — nothing cached"; return 0; }
    rm -rf "${KCACHE_TMP}"; mkdir -p "${KCACHE_TMP}" || return 0
    if kc_pack "${KCACHE_TMP}/boot.tar" "${SYSROOT}/boot" "${names[@]}" \
       && kc_pack "${KCACHE_TMP}/modules.tar" "${SYSROOT}/lib/modules" "${kver}"; then
        kc_store "${KERNEL_CACHE_ROOT}" "${BOARD}" "${KCACHE_KEY}" "${KCACHE_KVER}" \
            "${KCACHE_CFG}" "${KCACHE_FP}" "build-rpi5-stage4.sh" \
            "boot.tar=${KCACHE_TMP}/boot.tar" "modules.tar=${KCACHE_TMP}/modules.tar" \
            && kc_info "cached this kernel for reuse (board=${BOARD} key=${KCACHE_KEY})" \
            || kc_warn "could not publish the kernel cache entry (build unaffected)"
    else
        kc_warn "could not pack the kernel artifacts (build unaffected)"
    fi
    rm -rf "${KCACHE_TMP}"
}

if ${SKIP_KERNEL}; then
    banner "SKIPPED kernel (--skip-kernel)"
else
    banner "Building hardened kernel (cross-compiled: raspberrypi-sources)"

    KERNEL_SRC=$(find "${SYSROOT}/usr/src/" -maxdepth 1 -name 'linux-*raspberrypi*' -type d 2>/dev/null | sort -V | tail -1)
    if [ -z "${KERNEL_SRC}" ]; then
        # No source tree despite the completeness gate proving raspberrypi-sources
        # is in the vdb (or the gate being bypassed). ONE legitimate shape: a
        # --resume onto a sysroot whose Phase-8 clean already removed /usr/src/*
        # but whose /boot still carries the previously-built kernel — reuse it.
        # Anything else means the artifact would have NOTHING to boot: before
        # this check the build warn-skipped here and only failed at Phase 5
        # (.img), hours later — or NOT AT ALL with --no-img, exiting 0 with a
        # kernel-less stage4 tarball ("provide a kernel separately" was the
        # whole handling). Fail now, loudly.
        if [ -f "${SYSROOT}/boot/${RPI_KERNEL_IMG}" ]; then
            warn "No raspberrypi-sources tree under ${SYSROOT}/usr/src — but a previously-built"
            warn "kernel exists at /boot/${RPI_KERNEL_IMG} (cleaned --resume sysroot); reusing it."
        else
            err "No raspberrypi-sources tree under ${SYSROOT}/usr/src AND no previously-built"
            err "kernel at ${SYSROOT}/boot/${RPI_KERNEL_IMG} — nothing to boot. The kernel phase"
            err "cannot run; refusing to continue toward a kernel-less artifact."
            err "(sys-kernel/raspberrypi-sources must merge, or pass --skip-kernel to a sysroot"
            err "that already carries a kernel.)"
            exit 1
        fi
    else
        info "Building kernel from ${KERNEL_SRC}..."
        info "Board: ${BOARD_DESC}  Defconfig: ${RPI_DEFCONFIG}  CPU: ${RPI_CPU}"
        # hardened-k8s.config is the UNIVERSAL base fragment (applied to every
        # role AND board, cluster node or desktop, Pi 3/4/5 — same pattern
        # build-x86-host-stage4.sh's own identically-misnamed "hardened-k8s.config"
        # and build-jetson-stage4.sh's hardened-node.config already use). It still
        # carries the Pi 4/5-only PCIE_BRCMSTB/USB_XHCI_* lines UNCONDITIONALLY —
        # on --board rpi3 these are deliberately left as harmless dead Kconfig
        # weight (no matching hardware to bind to) rather than restructured out,
        # matching this codebase's existing tolerance for "compiles but never
        # binds" config elsewhere; see bcm2837-pi3.config's header for the
        # reasoning. The BOARD-specific hardware fragment (rp1-pi5.config's
        # RP1-exclusive NVMe/pinctrl/I2C-SPI/camera-ADC bits for --board rpi5,
        # bcm2711-pi4.config's native Broadcom I2C/SPI/pinctrl for --board rpi4,
        # or bcm2837-pi3.config's DWC2 USB/USB-Ethernet/BCM2835 GPIO-header bits
        # for --board rpi3) is applied next — additive, NEVER more than one
        # board's fragment (the boards' southbridge/USB hardware is mutually
        # exclusive). desktop.config is purely ADDITIVE (input/HID/sound),
        # applied LAST, ONLY for --role desktop, on ANY board.
        _kernel_fragments=("${SPECS_DIR}/kernel/hardened-k8s.config")
        case "${BOARD}" in
            rpi5) _kernel_fragments+=("${SPECS_DIR}/kernel/rp1-pi5.config") ;;
            rpi4) _kernel_fragments+=("${SPECS_DIR}/kernel/bcm2711-pi4.config") ;;
            rpi3) _kernel_fragments+=("${SPECS_DIR}/kernel/bcm2837-pi3.config") ;;
        esac
        ${ROLE_CLIENT} && _kernel_fragments+=("${SPECS_DIR}/kernel/desktop.config")
        # Touchpads/Logitech/UVC cameras/Wi-Fi/Bluetooth defaults + --extra-drivers, generated from
        # scripts/_extra-drivers-lib.sh so every ARM desktop board shares one list. The file is a
        # fragment like the others, so kernel_cache_derive below keys on its content.
        if ${ROLE_CLIENT}; then
            _xd_frag="${BUILD_ROOT}/desktop-hw.config"
            { xd_default_fragment config; xd_kernel_fragment config "${EXTRA_DRIVERS}"; } > "${_xd_frag}"
            _kernel_fragments+=("${_xd_frag}")
        fi
        info "Config fragments: ${_kernel_fragments[*]}"

        # Consult the signed-kernel cache now that the fragment set is decided (the
        # fragments ARE component 3 of the key). A hit unpacks Image/DTBs/modules
        # straight into the sysroot and skips the cross-compile below; everything
        # after this block runs identically on a hit and on a miss.
        kernel_cache_derive "${_kernel_fragments[@]}" || true
        if kernel_cache_try_restore; then
            # info, NOT banner: the kernel PHASE banner is already emitted above and a
            # cache hit is not a new phase — a second banner would be a rung the
            # Studio progress table has no row for.
            info "Kernel: RESTORED from the signed-kernel artifact cache — compile skipped."
            info "Kernel: cache key ${KCACHE_KEY} (board=${BOARD} ${KCACHE_KVER}, release ${RPI_KVER})"
            info "Kernel: every artifact-integrity gate below still runs against the restored sysroot."
        else
        pushd "${KERNEL_SRC}" >/dev/null

        # pahole must be on PATH BEFORE the first Kconfig run (PAHOLE_VERSION is
        # read while it resolves); the same check as the t=0 preflight above.
        rpi_require_btf_pahole || exit 1

        # Start from board defconfig
        make ARCH=arm64 CROSS_COMPILE="${CROSS_TARGET}-" "${RPI_DEFCONFIG}"

        # Apply each config fragment from spec file, in order
        for _frag in "${_kernel_fragments[@]}"; do
            while IFS= read -r line; do
                # Skip comments and blank lines
                [[ "${line}" =~ ^[[:space:]]*# ]] && continue
                [[ -z "${line// }" ]] && continue

                # Parse: "enable CONFIG_FOO" / "module CONFIG_FOO" / etc.
                read -r action rest <<< "${line}"
                eval "scripts/config --${action} ${rest}"
            done < "${_frag}"
        done

        make ARCH=arm64 CROSS_COMPILE="${CROSS_TARGET}-" olddefconfig

        # Refuse to ship a kernel that silently lost SELinux or its KSPP
        # hardening (e.g. a defconfig bump dropping a dep that olddefconfig
        # then prunes), mirroring the x86 build's guard — stable, long-standing
        # KSPP/LSM symbols only. A malformed CONFIG_LSM == SELinux disabled.
        for must in CONFIG_SECURITY_SELINUX CONFIG_SECURITY_SELINUX_BOOTPARAM CONFIG_SECURITY_SELINUX_DEVELOP \
                    CONFIG_STACKPROTECTOR_STRONG CONFIG_FORTIFY_SOURCE \
                    CONFIG_HARDENED_USERCOPY; do
            grep -q "^${must}=y" .config || { err "hardened kernel option ${must} not enabled after olddefconfig"; exit 1; }
        done
        # Mirror the x86 build's k8s node-kernel guard: refuse to ship a Pi kernel
        # that silently lost a netfilter/NAT/eBPF/container-IPC symbol to an
        # olddefconfig prune (unmet dep on a board-defconfig bump). This is the
        # FULL load-bearing set the fragment adds, NOT a subset — olddefconfig
        # prunes per-LEAF, so a surviving parent does not protect a dropped leaf.
        # Kept IDENTICAL (modulo ${must}/\${must} escaping) to the
        # build-x86-host-stage4.sh guard + tests/scripts/test-x86-kernel-net-symbols.sh.
        for must in CONFIG_NETFILTER_XTABLES \
                    CONFIG_NETFILTER_XT_MATCH_ADDRTYPE CONFIG_NETFILTER_XT_MATCH_COMMENT \
                    CONFIG_NETFILTER_XT_MATCH_CONNTRACK CONFIG_NETFILTER_XT_MATCH_MARK \
                    CONFIG_NETFILTER_XT_MATCH_MULTIPORT CONFIG_NETFILTER_XT_MATCH_STATISTIC \
                    CONFIG_NETFILTER_XT_TARGET_MARK CONFIG_NETFILTER_XT_TARGET_MASQUERADE \
                    CONFIG_NETFILTER_XT_TARGET_REDIRECT \
                    CONFIG_NETFILTER_XTABLES_LEGACY CONFIG_IP_NF_IPTABLES_LEGACY \
                    CONFIG_IP6_NF_IPTABLES_LEGACY \
                    CONFIG_IP_NF_MANGLE CONFIG_NF_NAT CONFIG_NF_NAT_MASQUERADE \
                    CONFIG_NF_TABLES CONFIG_NF_TABLES_IPV4 CONFIG_NF_TABLES_IPV6 \
                    CONFIG_NF_TABLES_INET \
                    CONFIG_NFT_NAT CONFIG_NFT_MASQ CONFIG_NFT_CT \
                    CONFIG_IP6_NF_IPTABLES CONFIG_IP6_NF_FILTER CONFIG_IP6_NF_NAT \
                    CONFIG_IP6_NF_MANGLE CONFIG_IP_NF_RAW CONFIG_IP6_NF_RAW \
                    CONFIG_VLAN_8021Q CONFIG_NET_L3_MASTER_DEV CONFIG_NET_SCH_HTB \
                    CONFIG_NET_CLS_CGROUP \
                    CONFIG_IP_VS CONFIG_VXLAN CONFIG_VETH CONFIG_BRIDGE \
                    CONFIG_OVERLAY_FS CONFIG_OVERLAY_FS_REDIRECT_DIR CONFIG_OVERLAY_FS_INDEX \
                    CONFIG_CGROUP_NET_CLASSID CONFIG_CGROUP_NET_PRIO CONFIG_CGROUP_HUGETLB \
                    CONFIG_CGROUP_PERF CONFIG_CGROUP_WRITEBACK \
                    CONFIG_FAIR_GROUP_SCHED \
                    CONFIG_BPF_SYSCALL CONFIG_BPF_EVENTS \
                    CONFIG_POSIX_MQUEUE; do
            grep -q "^${must}=y" .config || { err "k8s node kernel option ${must} not enabled after olddefconfig (Service/kube-proxy/CNI/container-runtime would be impaired)"; exit 1; }
        done
        grep -q '^CONFIG_LSM="lockdown,yama,selinux,bpf"$' .config || { err "CONFIG_LSM malformed (expected lockdown,yama,selinux,bpf); lockdown/SELinux would not activate"; exit 1; }
        # ...and every NAME in that string must have its module COMPILED IN. The
        # string-only assert above is structurally blind to the failure that
        # actually shipped: the kernel does not diagnose an LSM name it cannot
        # resolve, it initializes a SHORTER stack and boots on. The Pi pki image
        # asked for lsm=lockdown,yama,selinux,bpf and dmesg answered
        # "LSM: initializing lsm=lockdown,capability,selinux"
        # (out/qemu-runs/runs/rpi5_pki/launch/console.log:79) because neither
        # CONFIG_SECURITY_YAMA nor CONFIG_BPF_LSM was set. Derive the required
        # symbols FROM the string so a name can never outlive its module again.
        # Kept IDENTICAL to the build-x86-host-stage4.sh mirror.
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
        # BTF is what lets a BPF_PROG_TYPE_LSM program attach to the bpf LSM that
        # CONFIG_LSM names. olddefconfig drops CONFIG_DEBUG_INFO_BTF silently when
        # dev-util/pahole is missing on the BUILD HOST (Dockerfile.build installs it
        # in its final stage; a stale builder image lacks it) or when a struct
        # randomisation choice is on, so assert it survived.
        for must in CONFIG_DEBUG_INFO_BTF CONFIG_DEBUG_INFO_BTF_MODULES; do
            grep -q "^${must}=y$" .config || { err "${must} not enabled after olddefconfig — dev-util/pahole missing on the build host (rebuild the builder image) or struct layout randomisation is on (BTF depends on it being off); a BPF_PROG_TYPE_LSM program could not attach"; exit 1; }
        done
        # LUKS2/dm-crypt (hardened-k8s.config enables this unconditionally, for
        # BOTH the existing attached-disk data-partition use case and the
        # --encrypt-root path): refuse to ship a kernel that silently lost it,
        # mirroring the SELinux/KSPP guards above.
        for must in CONFIG_MD CONFIG_BLK_DEV_DM CONFIG_DM_CRYPT; do
            grep -q "^${must}=y" .config || { err "LUKS2 kernel option ${must} not enabled after olddefconfig (a LUKS2 root/data-partition would not unlock)"; exit 1; }
        done

        # Build
        kernel_release_fix . || { err "the kernel Makefile's EXTRAVERSION is not a version suffix: Cassandra would not start on this kernel"; exit 1; }
        make ARCH=arm64 CROSS_COMPILE="${CROSS_TARGET}-" -j"${JOBS}" \
            Image modules dtbs

        # Install
        make ARCH=arm64 CROSS_COMPILE="${CROSS_TARGET}-" \
            INSTALL_MOD_PATH="${SYSROOT}" modules_install

        # Captured here (from `make kernelrelease`) so build_disk_initramfs() can
        # point dracut --kver at the EXACT module tree this build just installed
        # under ${SYSROOT}/lib/modules/. Empty if the kernel is skipped/unbuilt.
        RPI_KVER="$(make -s ARCH=arm64 CROSS_COMPILE="${CROSS_TARGET}-" kernelrelease 2>/dev/null | tail -1)"

        # kubeadm's preflight reads the kernel's config and refuses to start without it.
        # The running kernel does not publish it (IKCONFIG is off, hardening), so ship it
        # root-only at a path kubeadm looks in. It sits in the module tree, so the kernel
        # cache keeps it too.
        [ -n "${RPI_KVER}" ] || { err "make kernelrelease gave no version: the kernel config cannot be installed"; exit 1; }
        install -m 0600 .config "${SYSROOT}/lib/modules/${RPI_KVER}/config"

        mkdir -p "${SYSROOT}/boot/overlays"
        cp arch/arm64/boot/Image "${SYSROOT}/boot/${RPI_KERNEL_IMG}"
        cp arch/arm64/boot/dts/broadcom/${RPI_DTB_PREFIX}*.dtb "${SYSROOT}/boot/"
        cp arch/arm64/boot/dts/overlays/*.dtb* "${SYSROOT}/boot/overlays/" 2>/dev/null || true
        cp arch/arm64/boot/dts/overlays/README "${SYSROOT}/boot/overlays/" 2>/dev/null || true

        popd >/dev/null
        kernel_cache_store
        info "Kernel build complete."
        fi
    fi
fi

# ── LUKS2 root disk-boot initramfs (--encrypt-root) ─────────────────────────
# The RPi firmware bootloader normally goes straight from kernel to root= on
# cmdline.txt — no initramfs at all. --encrypt-root needs one to unlock the
# LUKS2 root before that root= is mounted. Generic (--no-hostonly) with the
# dracut "crypt" module, staged at ${SYSROOT}/boot/disk-initrd.img (the exact
# filename config.txt's INITRAMFS_LINE references). Same proven 3-strategy
# cross-build fallback as build-frite-stage4.sh's build_disk_initramfs()
# (qemu-chroot / host-sh dracut / host dracut binary) — ported here since this
# is the FIRST time this board needs a dracut initramfs at all (the RPi
# firmware boots the kernel directly otherwise).
RPI_DISK_INITRD=""        # set non-empty once the disk-boot initramfs is staged
build_disk_initramfs() {
    [ -f "${SYSROOT}/boot/${RPI_KERNEL_IMG}" ] || {
        warn "no kernel in sysroot boot — cannot build the disk-boot initramfs; an --encrypt-root install would NOT boot."
        return 1; }
    local kver="${RPI_KVER}"
    if [ -z "${kver}" ] || [ ! -d "${SYSROOT}/lib/modules/${kver}" ]; then
        kver="$(find "${SYSROOT}/lib/modules" -maxdepth 1 -mindepth 1 -type d -printf '%f\n' 2>/dev/null | sort -V | tail -1)"
    fi
    [ -n "${kver}" ] && [ -d "${SYSROOT}/lib/modules/${kver}" ] || {
        warn "no module tree under ${SYSROOT}/lib/modules — cannot build the disk-boot initramfs; an --encrypt-root install would NOT boot."
        return 1; }

    local out="${SYSROOT}/boot/disk-initrd.img"
    info "Generating disk-boot initramfs (dracut --add crypt, kver=${kver}) ..."

    local sysroot_dracut="${SYSROOT}/usr/bin/dracut"

    # Ensure qemu-aarch64 is registered in binfmt_misc (idempotent, non-fatal).
    # binfmt_misc is kernel-global and does NOT survive `docker build` into a
    # fresh `docker run`, so the registration must happen here at run time (in a
    # --privileged container). Without this, Strategy 1's guard below is empty and
    # only the unusable host fallbacks (S2/S3) remain. See _dracut-cross-lib.sh.
    dracut_cross_register_qemu || true

    # ── Strategy 1: qemu-chroot (correct for cross-builds) ─────────────────────
    local _qemu_interp
    _qemu_interp="$(grep '^interpreter' /proc/sys/fs/binfmt_misc/qemu-aarch64 2>/dev/null | awk '{print $2}')"
    if [ -n "${_qemu_interp}" ] && [ -x "${_qemu_interp}" ] && [ -x "${sysroot_dracut}" ]; then
        local _mounts=() _qemu_staged=false
        _rpi_disk_umount() {
            local m
            for m in "${_mounts[@]}"; do umount -l "${m}" 2>/dev/null || true; done
            ${_qemu_staged} && rm -f "${SYSROOT}${_qemu_interp}" 2>/dev/null || true
        }
        trap '_rpi_disk_umount' RETURN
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
            RPI_DISK_INITRD="${out}"
            _rpi_disk_umount; trap - RETURN
            info "Disk-boot initramfs staged (qemu-chroot): ${out} ($(du -h "${out}" | cut -f1))"
            return 0
        fi
        warn "qemu-chroot dracut did not produce a disk-boot initramfs; falling back."
        _rpi_disk_umount; trap - RETURN
    fi

    # ── Strategy 2: run the sysroot dracut script on the host sh ───────────────
    if [ -x "${sysroot_dracut}" ] && command -v sh >/dev/null; then
        sh "${sysroot_dracut}" --force --no-hostonly \
            --add crypt --kver "${kver}" --kmoddir "${SYSROOT}/lib/modules/${kver}" \
            "${out}" 2>/dev/null && [ -s "${out}" ] && {
                RPI_DISK_INITRD="${out}"
                info "Disk-boot initramfs staged (host-sh dracut): ${out} ($(du -h "${out}" | cut -f1))"
                return 0; }
        warn "sysroot dracut (host-sh) did not produce a disk-boot initramfs; trying host dracut."
    fi
    if command -v dracut >/dev/null; then
        dracut --force --no-hostonly \
            --add crypt --kver "${kver}" --kmoddir "${SYSROOT}/lib/modules/${kver}" \
            "${out}" 2>/dev/null && [ -s "${out}" ] && {
                RPI_DISK_INITRD="${out}"
                info "Disk-boot initramfs staged (host dracut): ${out} ($(du -h "${out}" | cut -f1))"
                return 0; }
    fi
    warn "Could not generate the disk-boot initramfs (no usable dracut). An"
    warn "--encrypt-root install would be UNBOOTABLE without it."
    return 1
}
if ${ENCRYPT_ROOT} && ${BUILD_ISO}; then
    build_disk_initramfs || true
    if [ -z "${RPI_DISK_INITRD}" ] || [ ! -s "${RPI_DISK_INITRD}" ]; then
        err "--encrypt-root requires the disk-boot initramfs (see warnings above) — refusing to build a payload that cannot boot an encrypted root."
        exit 1
    fi
fi

if ${SKIP_CLEAN}; then
    banner "SKIPPED sysroot clean (--skip-clean)"
else
    banner "Cleaning sysroot"

    rm -rf "${SYSROOT}"/usr/share/doc/*
    rm -rf "${SYSROOT}"/usr/share/man/*
    rm -rf "${SYSROOT}"/usr/share/info/*
    rm -rf "${SYSROOT}"/usr/include/*
    rm -rf "${SYSROOT}"/usr/src/*
    rm -rf "${SYSROOT}"/var/cache/distfiles/*
    rm -rf "${SYSROOT}"/var/tmp/*
    rm -rf "${SYSROOT}"/tmp/*

    # Locale data: keep en/en_US/POSIX, prune the rest (~50 MiB of LC archives).
    find "${SYSROOT}"/usr/share/locale -maxdepth 1 -mindepth 1 -type d \
         ! -name 'en' ! -name 'en_US' ! -name 'POSIX' \
         -exec rm -rf {} + 2>/dev/null || true
    find "${SYSROOT}"/usr/lib/locale -maxdepth 1 -mindepth 1 -type d \
         ! -name 'en_US.utf8' ! -name 'C.utf8' \
         -exec rm -rf {} + 2>/dev/null || true

    # Static libraries: already linked into binaries; not needed at runtime.
    find "${SYSROOT}"/usr/lib{,64} -name '*.a' -delete 2>/dev/null || true

    # Python bytecode cache: reproducible from source; not needed at runtime.
    find "${SYSROOT}" -name '*.pyc' -delete 2>/dev/null || true
    find "${SYSROOT}" -type d -name '__pycache__' -exec rm -rf {} + 2>/dev/null || true

    # Strip debug symbols from kernel modules (~30-60% size reduction per .ko).
    find "${SYSROOT}"/lib/modules -name '*.ko' \
         -exec "${CROSS_TARGET}-strip" --strip-debug {} \; 2>/dev/null || true

    # Strip ELF binaries (cross-strip for aarch64 target).
    find "${SYSROOT}"/{usr/bin,usr/sbin,usr/lib64,lib64} \
        -type f -executable 2>/dev/null | while read -r f; do
        file "$f" | grep -q 'ELF.*aarch64' && "${CROSS_TARGET}-strip" --strip-unneeded "$f" 2>/dev/null || true
    done

    info "Sysroot cleaned: locale/static-libs/pyc/ko-dbg/elf stripped."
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
# rpi5:${ROLE}; HUGMESH_SELINUX_ENFORCE_GATE=0|1 overrides it for one build.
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
HUGMESH_SELINUX_IMAGE_TYPE="rpi5:${ROLE}" \
slx_stage_node_policy "${SYSROOT}" "${SHARED_SPECS}" \
    || { err "SELinux node-policy staging failed (see above) — refusing to ship an image whose policy modules did not build."; exit 1; }
# ── END shared block: SELinux node-policy modules ─────────────────────────────

# ── NetworkManager: wait for the link before handing over `net` (cluster nodes) ──
# Written HERE, after every emerge, so net-misc/networkmanager's own conf.d (which
# ships INACTIVE_TIMEOUT=1) cannot overwrite it. With a 1s `nm-online` window a slow
# boot (an emulated TCG node; a loaded or cold board) marks NetworkManager INACTIVE,
# and the dispatcher hook that should flip it to started later did not (observed on
# the 2026-11-04 QEMU rpi5 runs: nmcli `connected/full`, OpenRC still `inactive`
# minutes later). Every `need net` service — containerd, kubelet, the host-firewall
# reconcile, hugmesh-tor-reconcile — then silently never starts that boot. A cluster
# node is useless without its network, so it waits for it; a client desktop keeps
# the stock 1s (an offline laptop must not stall its boot).
if ! ${ROLE_CLIENT}; then
    mkdir -p "${SYSROOT}/etc/conf.d"
    printf '%s\n' \
        '# Written by the HugMesh builder (cluster-node roles): wait up to 60s for a' \
        '# connection before marking NetworkManager started, so every `need net` service' \
        '# (containerd, kubelet, the host firewall, tor) starts on a slow boot too.' \
        'INACTIVE_TIMEOUT=60' > "${SYSROOT}/etc/conf.d/NetworkManager"
    info "NetworkManager: INACTIVE_TIMEOUT=60 (cluster node — need-net services wait for the link)"
    # No connectivity check on a cluster node. NetworkManager's default probe
    # fetches a fixed public URL (nmcheck.gnome.org) every few minutes, on every
    # node, forever: an unsolicited phone-home from a self-hosted mesh, and DNS
    # noise on an offline or egress-filtered LAN. A server has no captive portal
    # to detect. 90- so it sorts after the package's own conf.d files.
    mkdir -p "${SYSROOT}/etc/NetworkManager/conf.d"
    printf '%s\n' \
        '# Written by the HugMesh builder (cluster-node roles): no connectivity probe' \
        '# to a public URL. Delete this file to restore the package default.' \
        '[connectivity]' \
        'enabled=false' > "${SYSROOT}/etc/NetworkManager/conf.d/90-hugmesh-no-connectivity-check.conf"
    info "NetworkManager: connectivity check OFF (cluster node — no public probe URL)"
fi

banner "Packaging stage4 tarball"

STAGE4_TARBALL="${WORK_DIR}/${BRAND}-${BOARD}-arm64-${ROLE}-${ENV}-${BUILD_TS}.stage4.tar.xz"

# Owners in the archive: the TARGET's own accounts are preserved (tor:tor
# /var/lib/tor, portage, shadow, ...) and any uid/gid the target does not define
# (a build user) is mapped to root; a build system that is not root-owned at its
# top falls back to forcing everything to root:root. hmr_pack_owner_args in
# scripts/_builder-resume-lib.sh has the measurement behind this — the old
# unconditional owner-0 flatten shipped a root:root /var/lib/tor that tor
# refuses, so tor never started on a tor-selected node.
#
# What the stage4 does NOT carry: ONE list, read by both pack commands below AND by
# build_img's pre-flight, which must measure what the .img root will actually hold.
# The pre-flight used to `du` the whole sysroot. Under --skip-clean that counted the
# kernel build tree in usr/src, which is never packed: the 2026-11-11 pki.rpi5 build
# measured 15450 MiB and aborted, while its stage4 held 2786 MiB (xz --list).
# The patterns are relative to the sysroot ('./...'), so measure from inside it.
STAGE4_PACK_EXCLUDES=(--exclude='./usr/src' --exclude='./var/cache' --exclude='./tmp/*')
hmr_pack_owner_args "${SYSROOT}"
tar -C "${SYSROOT}" \
    --xattrs-include='*.*' \
    "${HMR_PACK_OWNER_ARGS[@]}" \
    "${STAGE4_PACK_EXCLUDES[@]}" \
    -cJf "${STAGE4_TARBALL}" . 2>/dev/null || \
tar -C "${SYSROOT}" \
    "${HMR_PACK_OWNER_ARGS[@]}" \
    "${STAGE4_PACK_EXCLUDES[@]}" \
    -cJf "${STAGE4_TARBALL}" .
hmr_pack_owner_cleanup

info "Stage4 tarball: ${STAGE4_TARBALL}"
info "Size: $(du -sh "${STAGE4_TARBALL}" | cut -f1)"

# ── 10b. Build a raw, flashable .img (DEFAULT artifact) ────────────
# Produces a partitioned disk image (FAT32 /boot + ext4 root) that boots a Pi 5
# directly — no installer step. Same naming as the ISO so the flasher/launchers
# autodetect it. growroot expands the (last) ext4 partition to fill the medium
# on first boot, so ROOT_MiB only needs to fit the stage4 plus headroom.
#
# Runs entirely as root (the build is already privileged): losetup, mkfs, mount
# and xattr-preserving extraction all require it. A cleanup trap tears down the
# mounts and the loop device on ANY failure or early return.
IMG_PATH="(not built)"
FS_TAR_PATH="(not built)"
build_img() {
    local img_size_mib loop boot_part root_part
    local root_mnt
    local p2_uuid p1_uuid
    loop=""; root_mnt=""

    IMG_PATH="${WORK_DIR}/${BRAND}-${BOARD}-arm64-${ROLE}-${ENV}-${BUILD_TS}.img"

    # 1MiB alignment gap + 512MiB FAT boot + ROOT_MiB ext4 root + 1MiB slack.
    img_size_mib=$(( 1 + 512 + ROOT_MiB + 1 ))

    # Pre-flight (before any loop device or extraction): does the payload fit the
    # ROOT_MiB root partition? The payload is what the stage4 CARRIES, measured with
    # the pack's own exclude list (STAGE4_PACK_EXCLUDES) from inside the sysroot, so
    # a kernel build tree kept by --skip-clean is not counted (it is never packed).
    local payload_mib cap_mib
    payload_mib="$(cd "${SYSROOT}" && du -sxBM "${STAGE4_PACK_EXCLUDES[@]}" . 2>/dev/null | cut -f1 | tr -dc '0-9')"
    cap_mib=$(( ROOT_MiB * 93 / 100 ))   # ext4 metadata + 5% reserved ≈ 7% overhead
    if [ -n "${payload_mib}" ] && [ "${payload_mib}" -gt "${cap_mib}" ]; then
        # AUTO-GROW (was a fatal error, after hours of emerge), as the x86 builder
        # does: size the compact root to the payload + ~15% headroom, rounded up to
        # a GiB. growroot still expands it to the medium on first boot, so a larger
        # compact .img costs only flash time. An explicit --img-size is grown too.
        # img_size_mib was computed above from the old ROOT_MiB, so recompute it.
        local new_root=$(( (payload_mib * 115 / 100 / 1024 + 1) * 1024 ))
        warn "Payload ${payload_mib} MiB exceeds the ${ROOT_MiB} MiB root (usable ~${cap_mib} MiB) — auto-growing the .img root to ${new_root} MiB (growroot still resizes on boot)."
        ROOT_MiB="${new_root}"
        cap_mib=$(( ROOT_MiB * 93 / 100 ))
        img_size_mib=$(( 1 + 512 + ROOT_MiB + 1 ))
    fi
    info "Pre-flight: payload ${payload_mib:-?} MiB fits the ${ROOT_MiB} MiB root (usable ~${cap_mib} MiB)"

    # Teardown helper — registered on ERR/EXIT so a failure mid-build never leaks
    # a mounted filesystem or an orphaned loop device.
    _img_cleanup() {
        local rc=$?
        set +e
        [ -n "${root_mnt}" ] && mountpoint -q "${root_mnt}/boot" && umount "${root_mnt}/boot"
        [ -n "${root_mnt}" ] && mountpoint -q "${root_mnt}" && umount "${root_mnt}"
        [ -n "${loop}" ] && { losetup "${loop}" &>/dev/null && losetup -d "${loop}"; rm -f "${loop}p1" "${loop}p2" 2>/dev/null; }
        [ -n "${root_mnt}" ] && rmdir "${root_mnt}" 2>/dev/null
        return "${rc}"
    }
    trap '_img_cleanup' ERR EXIT

    info "Image size: ${img_size_mib} MiB (1 gap + 512 FAT + ${ROOT_MiB} ext4 + 1 slack)"
    rm -f "${IMG_PATH}"
    truncate -s "${img_size_mib}MiB" "${IMG_PATH}"

    # msdos table: p1 FAT32 boot (1..513MiB, boot flag), p2 ext4 root (513..100%).
    # p2 is LAST so growroot can expand it to the end of the medium on first boot.
    parted -s "${IMG_PATH}" mklabel msdos
    parted -s "${IMG_PATH}" mkpart primary fat32 1MiB 513MiB
    parted -s "${IMG_PATH}" set 1 boot on
    parted -s "${IMG_PATH}" mkpart primary ext4 513MiB 100%

    # Pre-create a pool of loop nodes — the container ships only /dev/loop0 and has
    # no udev, so `losetup --find` for additional images fails "device node lost".
    local _ln
    for _ln in $(seq 0 31); do
        [ -e "/dev/loop${_ln}" ] || mknod "/dev/loop${_ln}" b 7 "${_ln}" 2>/dev/null || true
    done

    loop="$(losetup --show -fP "${IMG_PATH}")"
    boot_part="${loop}p1"
    root_part="${loop}p2"
    # losetup -P scans the partition table into /sys, but with no udev in the
    # container it never creates the /dev/loopNp1/p2 CHILD nodes — mkfs/mount then
    # fail on a missing node and a HOLLOW image is shipped with exit 0. Materialise
    # the child nodes from /sys using the kernel-assigned major:minor.
    local _lbn _pn _pdev _pmaj _pmin
    _lbn="$(basename "${loop}")"
    for _pn in 1 2; do
        _pdev="$(cat "/sys/block/${_lbn}/${_lbn}p${_pn}/dev" 2>/dev/null)"   # "MAJ:MIN"
        if [ -n "${_pdev}" ]; then
            _pmaj="${_pdev%%:*}"; _pmin="${_pdev##*:}"
            [ -e "${loop}p${_pn}" ] || mknod "${loop}p${_pn}" b "${_pmaj}" "${_pmin}"
        fi
    done
    udevadm settle &>/dev/null || true
    [ -b "${boot_part}" ] && [ -b "${root_part}" ] \
        || { err "loop partition nodes not created (${boot_part}/${root_part}) — refusing to image"; exit 1; }

    info "Formatting ${boot_part} (FAT32 RPI_BOOT) and ${root_part} (ext4 RPI_ROOT)"
    mkfs.vfat -F 32 -n RPI_BOOT "${boot_part}"
    mkfs.ext4 -q -L RPI_ROOT -F "${root_part}"

    root_mnt="$(mktemp -d "${BUILD_ROOT}/img-root.XXXXXX")"
    mount "${root_part}" "${root_mnt}"

    # Extract the stage4 into the ext4 root. Mirror install.sh's xattr fallback:
    # try xattr-preserving extraction, fall back to a plain one if the FS/tar
    # can't carry the security.* attrs.
    info "Extracting stage4 into ${root_mnt}"
    tar -C "${root_mnt}" --xattrs-include='*.*' -xpf "${STAGE4_TARBALL}" 2>/dev/null || \
    tar -C "${root_mnt}" -xpf "${STAGE4_TARBALL}"

    # Anti-hollow assert: the extraction must have produced a real rootfs (the
    # container-loop bug class silently shipped EMPTY images with exit 0). Require
    # kernel modules + an init. (The Pi kernel itself lives on the FAT /boot, not
    # in the rootfs, and is asserted separately by the DTB/firmware checks below.)
    { [ -d "${root_mnt}/usr/lib/modules" ] && [ -n "$(ls -A "${root_mnt}/usr/lib/modules" 2>/dev/null)" ] \
        && { [ -x "${root_mnt}/sbin/init" ] || [ -L "${root_mnt}/sbin/init" ]; }; } \
        || { err "rootfs empty/incomplete after stage4 extraction (no modules/init) — refusing to ship a HOLLOW .img"; exit 1; }

    # The /boot firmware lives on the FAT partition. Mount the FAT over the root's
    # /boot mountpoint and move the firmware there, so the ext4 /boot is just a
    # mountpoint (no duplicate firmware burning ext4 space).
    rm -rf "${root_mnt:?}/boot"
    mkdir -p "${root_mnt}/boot"
    mount "${boot_part}" "${root_mnt}/boot"

    # Populate /boot from the sysroot's boot tree (kernel_2712.img, config.txt,
    # cmdline.txt, bcm2712*.dtb, overlays/, firmware) — the same files the ISO
    # stages. ${SYSROOT}/boot is ALWAYS the authoritative, freshly-built source.
    # (The isoroot is staged AFTER this phase and is wiped at run start — a
    # leftover tree from a previous run once silently shipped a stale kernel.)
    local boot_src="${SYSROOT}/boot"
    info "Staging boot files from ${boot_src}"
    cp "${boot_src}/${RPI_KERNEL_IMG}"        "${root_mnt}/boot/"
    cp "${boot_src}/config.txt"               "${root_mnt}/boot/"
    cp "${boot_src}/cmdline.txt"              "${root_mnt}/boot/"
    cp "${boot_src}/"${RPI_DTB_PREFIX}*.dtb   "${root_mnt}/boot/" 2>/dev/null || true
    cp -r "${boot_src}/overlays"              "${root_mnt}/boot/" 2>/dev/null || true
    for fw in bootcode.bin fixup*.dat start*.elf; do
        cp "${SYSROOT}/boot/${fw}"            "${root_mnt}/boot/" 2>/dev/null || true
    done
    # The .img's root is ALWAYS plaintext (written directly, no install step —
    # see the --encrypt-root warning above), so it must never reference the
    # disk-boot dracut initramfs even if this run also built the encrypted
    # installer ISO: that initramfs isn't staged onto this boot partition at
    # all, and referencing a missing file is needless boot-console noise.
    sed -i -E 's/^initramfs .* followkernel$/# &/' "${root_mnt}/boot/config.txt"

    # The copies above are failure-tolerant (some files are board-optional),
    # but a boot partition without a device tree is UNBOOTABLE — the Pi
    # firmware needs a matching DTB to even start the kernel. Pi 3/4 boards
    # additionally need the GPU firmware (start*.elf/fixup*.dat); the Pi 5
    # boots from EEPROM. Assert the boot-mandatory payload landed instead of
    # shipping a brickable .img with exit 0.
    if ! ls "${root_mnt}/boot/"${RPI_DTB_PREFIX}*.dtb >/dev/null 2>&1; then
        err "no ${RPI_DTB_PREFIX}*.dtb on the .img boot partition — the image would be unbootable"
        err "(kernel-phase DTB install failed or the sysroot boot tree is incomplete)"
        exit 1
    fi
    if [ "${RPI_DTB_PREFIX}" != "bcm2712" ]; then
        if ! ls "${root_mnt}/boot/"start*.elf  >/dev/null 2>&1 || \
           ! ls "${root_mnt}/boot/"fixup*.dat >/dev/null 2>&1; then
            err "GPU firmware (start*.elf / fixup*.dat) missing from the .img boot partition —"
            err "${RPI_DTB_PREFIX} boards cannot boot without it (did sys-boot/raspberrypi-firmware merge?)"
            exit 1
        fi
    fi

    # Drop a per-device-editable growfs.conf on the FAT /boot so an operator can
    # retune the first-boot grow (fill|none|<size>) on a flashed card WITHOUT a
    # rebuild. growroot reads /boot/growfs.conf ahead of the baked /etc copy.
    write_growfs_conf "${root_mnt}/boot/growfs.conf"

    # ── Root identity ─────────────────────────────────────────────────
    # Default: address the root (and /boot) by PARTUUID/LABEL so the image boots
    # unchanged from SD, USB or NVMe. --sd-only bakes the fixed mmcblk0p2 path.
    if ${SD_ONLY}; then
        info "Root identity: /dev/mmcblk0p2 (--sd-only; device-path fstab)"
        # cmdline.txt already ships root=/dev/mmcblk0p2; fstab already mounts the
        # mmcblk0p1/p2 device paths — nothing to rewrite.
    else
        p2_uuid="$(blkid -s PARTUUID -o value "${root_part}")"
        p1_uuid="$(blkid -s PARTUUID -o value "${boot_part}")"
        info "Root identity: PARTUUID=${p2_uuid} (boot PARTUUID=${p1_uuid})"

        # Rewrite root= in the cmdline.txt that landed on the FAT partition,
        # preserving every other token on the line.
        sed -i -E \
            "s#root=[^ ]+#root=PARTUUID=${p2_uuid}#; s#rootfstype=[^ ]+#rootfstype=ext4#" \
            "${root_mnt}/boot/cmdline.txt"
        grep -q 'rootfstype=' "${root_mnt}/boot/cmdline.txt" || \
            sed -i -E "s#(root=PARTUUID=${p2_uuid})#\1 rootfstype=ext4#" "${root_mnt}/boot/cmdline.txt"
        grep -q 'rootwait'    "${root_mnt}/boot/cmdline.txt" || \
            sed -i -E "s#(root=PARTUUID=${p2_uuid})#\1 rootwait#" "${root_mnt}/boot/cmdline.txt"

        # Rewrite the ext4 root's /etc/fstab to mount /boot and / by identity.
        sed -i -E \
            -e "s#^/dev/mmcblk0p1#PARTUUID=${p1_uuid}#" \
            -e "s#^/dev/mmcblk0p2#PARTUUID=${p2_uuid}#" \
            "${root_mnt}/etc/fstab"
    fi
    # The SELinux rescue/trial files, derived AFTER every cmdline.txt/config.txt edit
    # above (root=PARTUUID, the initramfs comment-out), so they boot this image's root.
    rpi_selinux_boot_variants "${root_mnt}/boot" \
        || { err "could not derive the SELinux boot files on the .img boot partition"; exit 1; }

    # ── Filesystem tarball ────────────────────────────────────────────
    # Capture the FULLY-MOUNTED tree (ext4 root with the FAT /boot mounted in
    # place) as one tar, so it can be untarred onto pre-mounted partitions (mount
    # the boot/EFI partition at /boot first) to provision a disk without dd. tar
    # crosses the /boot mountpoint by default, so the firmware is captured at
    # /boot/*. This is the .img's exact final filesystem (PARTUUID fstab + cmdline
    # baked in) — the rootfs "as if mounted".
    if ${BUILD_TAR}; then
        local fs_tar="${WORK_DIR}/${BRAND}-${BOARD}-arm64-${ROLE}-${ENV}-${BUILD_TS}.fs.tar.xz"
        info "Filesystem tarball (mounted tree) -> ${fs_tar}"
        tar -C "${root_mnt}" --xattrs --xattrs-include='*.*' --numeric-owner -cpf - . 2>/dev/null \
            | xz -T0 -6 > "${fs_tar}" \
          || tar -C "${root_mnt}" --numeric-owner -cpf - . | xz -T0 -6 > "${fs_tar}"
        FS_TAR_PATH="${fs_tar}"
    fi

    sync
    umount "${root_mnt}/boot"
    umount "${root_mnt}"
    rmdir  "${root_mnt}"; root_mnt=""
    rm -f "${loop}p1" "${loop}p2" 2>/dev/null; losetup -d "${loop}"; loop=""

    # Disarm the trap — the happy path tore everything down cleanly.
    trap - ERR EXIT

    if ${COMPRESS_IMG}; then
        info "Compressing image (xz -T0 -${COMPRESS_LEVEL})..."
        xz -T0 "-${COMPRESS_LEVEL}" -f "${IMG_PATH}"
        IMG_PATH="${IMG_PATH}.xz"
    fi

    info "Image created: ${IMG_PATH}"
    info "Size: $(du -sh "${IMG_PATH}" | cut -f1)"
}

if ${BUILD_IMG}; then
    banner "Building raw .img"
    # The .img is the DEFAULT artifact — the only directly bootable Pi
    # deliverable, and the .fs.tar.xz is produced inside build_img too. A
    # missing kernel means the build already failed (raspberrypi-sources
    # didn't merge or the kernel phase didn't run): fail LOUDLY instead of
    # printing the success banner over a deliverable-less run.
    if [ ! -f "${SYSROOT}/boot/${RPI_KERNEL_IMG}" ]; then
        err "Kernel ${RPI_KERNEL_IMG} not in sysroot — cannot build the .img (the default artifact)."
        err "Ensure sys-kernel/raspberrypi-sources installed and the kernel phase ran"
        err "(don't pass --skip-kernel). Pass --no-img for a stage4-tarball-only build."
        exit 1
    fi
    build_img
else
    banner "SKIPPED raw .img (--no-img)"
fi

if ${SKIP_ISO}; then
    banner "SKIPPED INSTALLER image (default; pass --iso to build it)"
    ISO_PATH="(not built)"
else
    banner "Building INSTALLER image (bootable installer ISO)"

    # A bootable ISO needs the kernel. The ISO is opt-in (--iso), so if it was
    # requested and the kernel is absent (kernel build skipped or
    # raspberrypi-sources failed to install) the run cannot deliver what was
    # asked for — fail loudly rather than warn-and-skip.
    if [ ! -f "${SYSROOT}/boot/${RPI_KERNEL_IMG}" ]; then
        err "Kernel ${RPI_KERNEL_IMG} not in sysroot — cannot build the requested ISO."
        err "Ensure sys-kernel/raspberrypi-sources installed and the kernel phase ran"
        err "(don't pass --skip-kernel), or drop --iso for a tarball/.img-only build."
        exit 1
    else

    mkdir -p "${ISO_DIR}"/{boot,stage4,EFI/BOOT}

    # Boot files from sysroot
    cp "${SYSROOT}/boot/${RPI_KERNEL_IMG}" "${ISO_DIR}/boot/"
    cp "${SYSROOT}/boot/config.txt"        "${ISO_DIR}/boot/"
    cp "${SYSROOT}/boot/cmdline.txt"       "${ISO_DIR}/boot/"
    cp "${SYSROOT}/boot/"${RPI_DTB_PREFIX}*.dtb "${ISO_DIR}/boot/" 2>/dev/null || true
    cp -r "${SYSROOT}/boot/overlays"       "${ISO_DIR}/boot/" 2>/dev/null || true

    for fw in bootcode.bin fixup*.dat start*.elf; do
        cp "${SYSROOT}/boot/${fw}" "${ISO_DIR}/boot/" 2>/dev/null || true
    done

    # Same boot-mandatory assert as the .img: no DTB on the ISO boot tree means
    # the installed system can't boot, and the copies above are '|| true'.
    if ! ls "${ISO_DIR}/boot/"${RPI_DTB_PREFIX}*.dtb >/dev/null 2>&1; then
        err "no ${RPI_DTB_PREFIX}*.dtb in the ISO boot tree — the installed image would be unbootable"
        exit 1
    fi

    # LUKS2 root (--encrypt-root): stage the disk-boot dracut initramfs + the
    # encrypt-root marker (install.sh reads it to default --encrypt on) + an
    # optional seeded passphrase (0600; unattended installs only — omit it for
    # an interactive on-target prompt, mirrors install-frite.sh/install-x86.sh).
    if ${ENCRYPT_ROOT}; then
        [ -n "${RPI_DISK_INITRD}" ] && [ -s "${RPI_DISK_INITRD}" ] || {
            err "--encrypt-root requires the disk-boot initramfs but none was staged — refusing to ship an installer that cannot boot an encrypted root."
            exit 1
        }
        cp "${RPI_DISK_INITRD}" "${ISO_DIR}/boot/disk-initrd.img"
        touch "${ISO_DIR}/encrypt-root"
        if [ -n "${LUKS_PASS}" ]; then
            printf '%s' "${LUKS_PASS}" > "${ISO_DIR}/luks-passphrase"
            chmod 0600 "${ISO_DIR}/luks-passphrase"
            LUKS_PASS=""   # scrub the plaintext from the environment once seeded
            warn "Seeded LUKS passphrase written into the ISO — the 0600 mode is Rock-Ridge metadata only, NOT an access-control boundary: anyone who obtains this .iso can read the plaintext passphrase with tools that ignore POSIX modes (7z, isoinfo) or by extracting it as themselves. Treat this ISO as a secret artifact: restrict distribution and delete after provisioning."
        else
            info "No --luks-pass given: install.sh will prompt interactively on the target."
        fi
    fi

    # Stage4 tarball — the staging dir must hold EXACTLY this run's tarball:
    # names embed BUILD_TS, and the bundled installer picks one with an
    # unsorted `find | head -1`. Belt-and-braces with the run-start isoroot
    # wipe (covers a future code path that repopulates within one run).
    rm -f "${ISO_DIR}/stage4/"*.tar.xz
    cp "${STAGE4_TARBALL}" "${ISO_DIR}/stage4/"

    # Installer script from spec file
    cp "${SPECS_DIR}/installer/install.sh" "${ISO_DIR}/install.sh"
    chmod +x "${ISO_DIR}/install.sh"
    # install.sh is a plain (non-templated) spec file with a few "RPi 5"/"Pi 5"
    # banner/comment mentions baked in for the historical single-board script;
    # rewrite them on the STAGED ISO copy only (never the source spec file) for
    # --board rpi4/rpi3 so the on-target installer banner ("Insert into RPi 5
    # and boot.") doesn't lie about the hardware it just installed onto.
    case "${BOARD}" in
        rpi4) sed -i -e 's/RPi 5/RPi 4/g' -e 's/Pi 5/Pi 4/g' "${ISO_DIR}/install.sh" ;;
        rpi3) sed -i -e 's/RPi 5/RPi 3/g' -e 's/Pi 5/Pi 3/g' "${ISO_DIR}/install.sh" ;;
    esac

    # Client-role marker (install.sh reads it, same pattern as encrypt-root
    # above, to skip the kubeadm-init hint in its final banner): a --role
    # desktop sysroot never gets kubeadm/kubelet/kubectl or kubeadm-config.yaml
    # (see packages-desktop.list / the ROLE_CLIENT guards above), so that
    # advice is actively wrong on this image.
    ${ROLE_CLIENT} && touch "${ISO_DIR}/client-role"

    ISO_PATH="${WORK_DIR}/${BRAND}-${BOARD}-arm64-${ROLE}-${ENV}-${BUILD_TS}.iso"
    VOLID="$(echo "GENTOO_${BOARD}_${ROLE}_$(${ROLE_CLIENT} && echo CLIENT || echo K8S)" | tr '[:lower:]' '[:upper:]' | cut -c1-32)"

    xorrisofs \
        -o "${ISO_PATH}" \
        -volid "${VOLID}" \
        -joliet -rock \
        "${ISO_DIR}"

    info "ISO created: ${ISO_PATH}"
    info "Size: $(du -sh "${ISO_PATH}" | cut -f1)"
    fi   # end kernel-present check
fi

echo ""
echo -e "${CYAN}${BOLD}=============================================="
echo "  ${BOARD_DESC} Hardened $(${ROLE_CLIENT} && echo Desktop || echo "+ Kubernetes") Stage4 Complete"
echo "==============================================${RESET}"
echo ""
echo "  Board:            ${BOARD_DESC} (dtb=${RPI_DTB_PREFIX})"
echo "  Profile:          ${PROFILE_PATH}"
_kernel_banner_desc="specs-rpi5/kernel/hardened-k8s.config"
case "${BOARD}" in
    rpi5) _kernel_banner_desc="${_kernel_banner_desc} + rp1-pi5.config" ;;
    rpi4) _kernel_banner_desc="${_kernel_banner_desc} + bcm2711-pi4.config" ;;
    rpi3) _kernel_banner_desc="${_kernel_banner_desc} + bcm2837-pi3.config" ;;
esac
${ROLE_CLIENT} && _kernel_banner_desc="${_kernel_banner_desc} + desktop.config"
echo "  Kernel:           ${RPI_DEFCONFIG} + ${_kernel_banner_desc}"
echo "  Role:             ${ROLE}$(${ROLE_CLIENT} || echo "   (cluster domain: ${CLUSTER_DOMAIN})")"
echo "  ENV:              ${ENV}   $([ "${ENV}" = test ] && echo '(LAN-first: cluster wildcard DNS; cloudflared/ACME pruned)' || echo '(PROD: public domain; Cloudflare/ACME; creds from keys USB)')"
echo "  Brand:            ${BRAND} / \"${BRAND_TITLE}\" / ${ORG}${CONFIG_FILE:+   (profile: ${CONFIG_FILE})}"
echo "  Hostname:         ${HOSTNAME}"
selinux_summary_line arm64 "${SPECS_DIR}"
echo "  Timezone:         ${TIMEZONE}"
_console_desc="GPIO-header UART"
case "${BOARD}" in
    rpi5) _console_desc="RP1 UART, dedicated debug connector" ;;
    rpi3) _console_desc="GPIO-header mini-UART, shared core clock" ;;
esac
echo "  Serial console:   ${CONSOLE_UART} (${_console_desc})"
_pcie_na=""
case "${BOARD}" in
    rpi4) _pcie_na="   (n/a — no user-facing PCIe slot on the standard Pi 4 Model B)" ;;
    rpi3) _pcie_na="   (n/a — BCM2837 has no PCIe controller at all)" ;;
esac
echo "  PCIe Gen 3:       ${PCIE_GEN3}${_pcie_na}"
echo ""
echo "  Hardening:"
echo "    - PIE/SSP/FORTIFY_SOURCE compiler flags"
echo "    - SELinux LSM (kernel + userspace; per-pod MCS container isolation)"
echo "    - ASLR / KASLR / stack protector / slab hardening"
echo "    - Hardened sysctl (ptrace, dmesg, kptr restricted)"
echo "    - SSH: key-only, no root password login"
echo "    - /boot nosuid,nodev,noexec  /tmp tmpfs restricted"
echo "    - Audit subsystem enabled"
echo ""
if ! ${ROLE_CLIENT}; then
echo "  Kubernetes:"
echo "    - containerd + runc (CRI runtime)"
echo "    - kubelet + kubeadm + kubectl"
echo "    - CNI plugins in /opt/cni/bin"
echo "    - Cgroup v2 + full netfilter/IPVS/eBPF stack"
echo "    - OverlayFS for container layers"
echo "    - Kubelet: anon-auth off, webhook auth, seccomp default"
echo ""
else
echo "  Desktop:"
echo "    - X11 + Openbox + LXpanel + PCManFM (lean LXDE session)"
echo "    - LightDM login manager"
echo ""
fi
# NOTE: this SKIPPED branch is new — --skip-mesh (a pre-existing, role-independent
# flag) previously still printed the full headscale/tailscale block below even
# when neither was actually installed. Deliberate behavior change/fix, not a
# regression: the banner now truthfully reflects --skip-mesh for every role.
if ${SKIP_MESH}; then
echo "  Mesh VPN + provisioning: SKIPPED (--skip-mesh$(${STANDALONE} && echo " / --standalone"))"
else
echo "  Mesh VPN + provisioning:"
echo "    - headscale ${HEADSCALE_VERSION} (control server) + tailscale ${TAILSCALE_VERSION}"
echo "    - First-boot provisioning from a USB FAT32 'KEYS' partition"
echo "      (users, ssh keys, passwords, certs, headscale/k8s config)"
echo "    - keys-provision engine: /usr/sbin/keys-provision"
fi
echo ""
echo "  Artifacts:"
echo "    Work directory:  ${WORK_DIR}  (products land here)"
echo "    Build root:      ${BUILD_ROOT}  (per-arch sysroot/distfiles/pkgdir)"
echo "    Sysroot:         ${SYSROOT}"
echo "    Stage4 tarball:  ${STAGE4_TARBALL}"
echo "    Image (.img):    ${IMG_PATH}"
echo "    ISO:             ${ISO_PATH}"
echo "    Binary packages: ${POOL_DIR}"
echo "    Build log:       ${LOG_FILE}"
echo ""
echo "  Credentials:"
if ${STANDALONE}; then
echo "    Local user '${LOCAL_USER:-$DEFAULT_USER}' logs in with the password set"
echo "    at build time (--local-pass). No mesh/KEYS-USB provisioning runs."
else
echo "    No default password is baked in. With a KEYS USB, users come from"
echo "    users.json (\$6\$ hashes). Without one, first boot mints a RANDOM"
echo "    one-time password for '${DEFAULT_USER}' (printed to the boot console)"
echo "    and LOCKS root — change it immediately."
fi
echo ""
echo "  Spec files used:"
echo "    ${SPECS_DIR}/   (aarch64/RPi-specific: ${BOARD_DESC})"
echo "    ${SHARED_SPECS}/   (arch-agnostic, shared with x86)"
echo ""
echo "  === Post-install ==="
echo "  1. Boot the ${BOARD_DESC}, change all default passwords"
echo "  2. Add SSH pubkeys to ${DEFAULT_USER} and root"
if ! ${ROLE_CLIENT}; then
echo "  3. kubeadm init --config /etc/kubernetes/kubeadm-config.yaml"
echo "  4. Install CNI (Flannel, Cilium, Calico, etc.)"
echo "  5. Join workers: kubeadm join <cp>:6443 --token <t> --discovery-token-ca-cert-hash <h>"
else
echo "  3. Log in at the LightDM greeter as '${LOCAL_USER:-$DEFAULT_USER}'"
fi
echo ""
