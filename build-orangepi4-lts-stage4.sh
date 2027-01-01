#!/usr/bin/env bash
# Build a hardened Gentoo aarch64 LIGHT-DESKTOP image for the Orange Pi 4 LTS
# (Rockchip RK3399) using the same crossdev toolchain + shared mesh/provisioning
# plumbing as the Frite/Pi5/Orange-Pi-5/x86 client images.
#
# ── EXPERIMENTAL PLATFORM — READ THIS FIRST (see specs-orangepi4-lts/README.md) ──
# No physical Orange Pi 4 LTS has ever booted an image from this repo. Every
# RK3399-specific fact below (boot chain, DTB/U-Boot-defconfig names, driver
# maturity) is RESEARCHED (direct fetch of the live mainline Linux / U-Boot /
# TF-A upstream source trees, not just secondary claims about them), NOT
# hardware-verified in this environment — there is no RK3399 hardware, and this
# sandbox may also lack the network access needed for a real cross-emerge (check
# before assuming otherwise). Treat this with the SAME EXPERIMENTAL posture
# build-jetson-stage4.sh / build-orangepi5-stage4.sh carry: buildable and
# internally consistent (--print-plan clean across the whole flag matrix), NOT
# proven to boot.
#
# ── WHY THIS IS A DESKTOP PLATFORM (unlike the Zero 2W/Zero 3/3 LTS appliances) ──
# The Allwinner Orange Pi appliance platforms in this repo are headless because
# of a driver reality (H616/H618: no working mainline DE display pipeline) or a
# deliberate scope call on borrowed wiring (H6/3 LTS). The RK3399 is in NEITHER
# situation: the mainline rk3399-orangepi.dts ships an ENABLED &gpu node
# (compatible = "rockchip,rk3399-mali", "arm,mali-t860" — a Midgard T860 the
# in-tree `panfrost` DRM driver and Mesa's `panfrost` Gallium driver both
# support), an ENABLED &hdmi node ("rockchip,rk3399-dw-hdmi"), and BOTH
# display controllers enabled (&vopb "rockchip,rk3399-vop-big" + &vopl
# "rockchip,rk3399-vop-lit") — ALL CONFIRMED by direct fetch of the upstream
# DTS/DTSI for this port. So this board gets the FULL light-desktop taxonomy
# (build-orangepi5-stage4.sh's shape: ROLE="desktop", packages-desktop.list,
# hardened-desktop.config, LXDE + lightdm), NOT the appliance shape.
#
# ── WHY a separate builder (not a --board on build-orangepi5-stage4.sh) ────────
# Same SoC vendor as Orange Pi 5 (Rockchip) but a DIFFERENT SoC GENERATION with
# a materially different boot chain, GPU architecture, and blob posture:
#   * GPU: Mali-T860 (Midgard, `panfrost` kernel driver) vs the RK3588's
#     Mali-G610 (CSF, `panthor` kernel driver) — different kernel drivers, and
#     the RK3588's fragment would enable the wrong one.
#   * BLOBS: RK3588 needs Rockchip's PROPRIETARY rkbin DDR-init blob and (per
#     that builder's own header) a non-mainline TF-A. RK3399 needs NEITHER:
#     mainline U-Boot ships a native TPL DRAM-init driver for this SoC
#     (drivers/ram/rockchip/sdram_rk3399.c — CONFIRMED present upstream) and
#     mainline ARM Trusted Firmware carries a real rk3399 platform port
#     (plat/rockchip/rk3399/platform.mk — CONFIRMED present upstream), so BL31
#     is open source. This board's whole boot chain is BLOB-FREE.
#   * CPU: 2x Cortex-A72 + 4x Cortex-A53 (6 cores) vs the RK3588's 4x A76 +
#     4x A55 — a different -mcpu tuple.
# Forking keeps this genuinely new, unvalidated platform isolated from the
# proven ones, exactly as the Orange Pi 5 builder was forked from Frite.
#
# ── BOOT CHAIN (all four legs fetched from upstream for this port) ─────────────
#   Rockchip BootROM
#     -> U-Boot TPL      (mainline NATIVE DRAM init: drivers/ram/rockchip/
#                         sdram_rk3399.c — NO rkbin DDR blob, unlike RK3588)
#     -> U-Boot SPL      (loads BL31; the defconfig sets
#                         CONFIG_SPL_ATF_NO_PLATFORM_PARAM=y)
#     -> TF-A BL31       (MAINLINE ARM Trusted Firmware, plat/rockchip/rk3399 —
#                         open source, NOT a vendor blob)
#     -> U-Boot proper
#     -> distro-boot scanning the first partition of whatever block device it
#        finds (microSD / eMMC / USB) for /extlinux/extlinux.conf — the SAME
#        mechanism build-frite-stage4.sh / build-orangepi5-stage4.sh use, NOT
#        RPi5's config.txt model and NOT UEFI/GRUB.
#
# ── THE PORT'S CENTRAL BET: there is NO "-4-lts" board support upstream ───────
# Exactly like the Orange Pi 3 LTS port, this image boots the PLAIN board's
# mainline support, because mainline has no LTS-revision variant at all:
#   * Linux: arch/arm64/boot/dts/rockchip/ has rk3399-orangepi.dts (model
#     "Orange Pi RK3399 Board", compatible "xunlong,rk3399-orangepi") and NO
#     rk3399-orangepi-4-lts.dts — CONFIRMED (the Makefile lists exactly one
#     rk3399 orangepi dtb, and the -4-lts path is a hard 404).
#   * U-Boot: configs/ has orangepi-rk3399_defconfig and NO
#     orangepi-4-lts-rk3399_defconfig / orangepi-4-rk3399_defconfig /
#     orangepi4-rk3399_defconfig — all three are hard 404s, CONFIRMED.
# So every board-specific value below is the PLAIN Orange Pi 4's, and the bet is
# that the LTS revision is close enough. Two honest consequences:
#   (a) UNLIKE the 3 LTS port, the onboard GIGABIT ETHERNET is genuinely wired in
#       the DTB we ship: &gmac is status="okay", phy-mode="rgmii", phy-handle
#       -> an RTL8211E at MDIO address 1 (CONFIRMED by direct fetch). This
#       platform is NOT USB-Ethernet-first — the onboard jack is the primary
#       path, IF the LTS revision kept the same PHY wiring.
#   (b) The vendor sheet advertises a mini-PCIE connector ("SATA and SSD
#       expansion"), but the mainline rk3399-orangepi.dts has NO &pcie0 node at
#       all (CONFIRMED). PCIe is therefore DEAD on the DTB this image boots, so
#       there is NO NVMe install target here (unlike Orange Pi 5 Plus). The
#       installer writes microSD, the onboard eMMC, or USB only.
#
# The default role is a client desktop (like Frite / Orange Pi 5); --role
# frontend builds the one cluster NODE role this 4 GB board can hold (any other
# --role token is a hostname/marker for the desktop) and — like the 3 LTS port
# and UNLIKE Orange Pi 5 / Frite —
# NO --board axis at all: this is one specific board, not a family. Full
# --standalone (local user, no mesh, LUKS2 FDE on install) and --encrypt-root
# support from day one, following the Frite/Orange-Pi-5 LUKS2 patterns (see the
# ON-DEVICE LUKS FORMAT note below).
#
# Two image FLAVORS, both produced by this one generation option (toggle):
#   live      — boots-and-runs ephemerally off microSD/USB: squashfs rootfs in
#               RAM, no persistence.
#   installer — a LIVE image that ALSO carries install-orangepi4-lts.sh + the
#               stage4, to write the light desktop to the onboard 16GB eMMC, a
#               microSD card, or a USB stick (NO NVMe — see the PCIe note
#               above). The default below builds BOTH (--flavor both).
#
# ── ON-DEVICE LUKS FORMAT MODEL (mirrors Frite/Orange-Pi-5, NOT RPi5/Jetson) ──
# install-orangepi4-lts.sh runs FROM WITHIN the booted LIVE/INSTALLER session, ON
# THE ACTUAL Orange Pi 4 LTS board that will later unlock the root at every boot
# — because this board's boot chain (U-Boot + extlinux distro-boot scanning a
# microSD/USB stick directly, same mechanism as Frite) makes the produced ISO
# genuinely bootable on real hardware, unlike RPi5's installer ISO (explicitly
# documented as NOT bootable on the Pi 5 itself — a human runs it from a
# separate PC with an SD-card reader instead). Because format-time and
# unlock-time hardware are the SAME machine here, cryptsetup's argon2id PBKDF
# auto-benchmark is TRUSTWORTHY and install-orangepi4-lts.sh deliberately does
# NOT pin --pbkdf-memory/--iter-time/--pbkdf-parallel (unlike install.sh (RPi5) /
# build-jetson-stage4.sh, which must pin those params because their format-host
# != their unlock-host). This is the SAME genuine architectural judgment call
# Orange Pi 5 / Orange Pi 3 LTS made for the same underlying reason — see
# specs-orangepi4-lts/README.md if it ever needs revisiting.
#
# Run as root (sudo): the cross-emerge merges into the sysroot's vdb and writes
# the host emerge log/cache, so real root is required (fakeroot is NOT enough).
#
# ── VERIFIED vs NEEDS-HARDWARE (read this) ─────────────────────────────────────
# VERIFIED HERE: bash -n syntax; option parsing; the DTB/U-Boot-defconfig values
#   (researched against upstream U-Boot/Linux/TF-A naming, including a direct
#   fetch of the actual defconfig/devicetree files and 404-probes of every
#   plausible "-4-lts" spelling); that it reuses the shared specs/ provisioning +
#   mesh exactly like every other client image; template rendering (LIVE emits
#   `INITRD /initrd.img`, plaintext INSTALLER does not, `--encrypt-root`
#   INSTALLER emits the disk-boot initramfs line); that the Frite/Pi5/x86/Jetson/
#   Orange-Pi-5/Orange-Pi-Zero/Orange-Pi-3-LTS paths are untouched.
# NEEDS REAL HARDWARE / A FULL GENTOO CROSS-BUILD TO VERIFY: the actual aarch64
#   cross-emerge of the LXDE stack; the mainline kernel build + whether the
#   in-tree RK3399 DTB name still matches whatever gentoo-sources version is
#   checked out; whether the PLAIN Orange Pi 4's U-Boot defconfig + DTB actually
#   boot the LTS revision at all (the port's central bet — see the README);
#   whether panfrost + the VOP/HDMI pipeline actually light a display on this
#   board revision; the cross-generated dmsquash-live initramfs actually
#   mounting the squashfs and booting on a real board; the eMMC/microSD/USB
#   install; WiFi associating at all (the mainline DTB's SDIO radio node is the
#   PLAIN board's brcmfmac binding and needs non-free linux-firmware). These
#   steps MIRROR the proven Frite flow but cannot be end-to-end tested here.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SPECS_DIR="${SCRIPT_DIR}/specs-orangepi4-lts"    # aarch64/Orange Pi 4 LTS-specific specs
SHARED_SPECS="${SCRIPT_DIR}/specs"           # arch-agnostic specs (mesh, provisioning, sshd)

# Supply-chain download verification (OWASP). Shared helper so the stage3 seed,
# headscale, and tailscale fetches are GPG/checksum-verified by ONE audited
# implementation instead of trusting a bare `curl`. See scripts/_download-lib.sh.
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
# shellcheck source=scripts/_domain-favicon-lib.sh
source "${SCRIPT_DIR}/scripts/_domain-favicon-lib.sh"
# shellcheck source=scripts/_page-editors-lib.sh
source "${SCRIPT_DIR}/scripts/_page-editors-lib.sh"
# Greeter SSO login path (desktop_sso_bake / desktop_sso_verify): the same
# /etc/pam.d/lightdm stack and helper every desktop image bakes. See
# scripts/_desktop-sso-lib.sh and docs/DESKTOP-LOGIN-SSO.md.
# shellcheck source=scripts/_desktop-sso-lib.sh
source "${SCRIPT_DIR}/scripts/_desktop-sso-lib.sh"
# THE role vocabulary (scripts/_roles-lib.sh). This board has a NODE axis: a
# --role that names a node role in its platform set builds a cluster node
# (hugmesh_role_board_node_role), one it does not build is refused with the reason,
# and any other token keeps the old meaning — a hostname/marker for the desktop,
# validated by a slug regex. The RAM floors (hugmesh_role_ram_check) come from here.
# shellcheck source=scripts/_roles-lib.sh
source "${SCRIPT_DIR}/scripts/_roles-lib.sh"

# Cross-dracut helper: qemu-aarch64 binfmt registration + the availability
# predicate the --encrypt-root fail-fast preflight and the qemu-chroot initramfs
# strategy rely on. Shared so the ARM boards do not drift on the load-bearing
# bit. See scripts/_dracut-cross-lib.sh.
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
# sys-kernel/gentoo-sources emerge used to warn-skip Phase 3 and exit 0 with an
# UNBOOTABLE kernel-less artifact.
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
# Cluster NODE roles (EXPERIMENTAL, hardware validation pending): the optional-
# service gate and the node plumbing an Orange Pi node build shares with the
# Raspberry Pi node path (scripts/_node-role-lib.sh loads the Pi builder's own
# gate functions only when a node role is selected — the desktop path never
# calls anything from either file).
# shellcheck source=scripts/_optional-services-lib.sh
source "${SCRIPT_DIR}/scripts/_optional-services-lib.sh"
# prod_gate_cluster_tree, called by the Pi builder's gate_env_apps for ENV=prod.
# shellcheck source=scripts/_prod-gate-lib.sh
source "${SCRIPT_DIR}/scripts/_prod-gate-lib.sh"
# shellcheck source=scripts/_node-role-lib.sh
source "${SCRIPT_DIR}/scripts/_node-role-lib.sh"
# The Tor onion node service's agent files (hugmesh-generator#579).
# shellcheck source=scripts/_tor-node-bake-lib.sh
source "${SCRIPT_DIR}/scripts/_tor-node-bake-lib.sh"

WORK_DIR=""
BUILD_SUBDIR="${BUILD_SUBDIR:-snap-build-orangepi4-lts}"   # per-arch isolation (never shares another sysroot)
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
# SINGLE-BOARD PLATFORM (deliberately — unlike build-orangepi5-stage4.sh's
# two-board --board axis). Mainline carries exactly ONE Orange Pi RK3399
# device tree, rk3399-orangepi.dtb (model "Orange Pi RK3399 Board"), and
# exactly ONE U-Boot defconfig, orangepi-rk3399_defconfig — BOTH confirmed by
# direct fetch of the upstream trees, and NEITHER has a "-4-lts" variant. The
# whole Orange Pi 4 / 4B / 4 LTS family therefore boots the SAME pair, so a
# --board axis here would map every choice onto IDENTICAL cpu/dtb/uboot
# values: a fake axis that suggests a hardware distinction the build cannot
# actually express. matrix.tsv models this the same way it models the other
# single-board platforms — a literal "-" in the board column.
#
# The variant differences ARE real, they are just not build-visible: the LTS
# adds 16GB onboard eMMC + SPI-NOR flash over the base Orange Pi 4, and the 4B
# adds an RK1808 AI accelerator. None of that changes the DTB, the U-Boot
# defconfig or the -mcpu tuple; the eMMC/SD choice is an INSTALL-time target,
# which install-orangepi4-lts.sh already handles by device path.
OPI4LTS_BOARD="orange-pi-4-lts"                    # the only supported value (see above)
OPI4LTS_DEFCONFIG="defconfig"                      # generic arm64 mainline kernel defconfig (KERNEL, not U-Boot)
OPI4LTS_KERNEL_IMG="Image"
# Board-derived values. Left EMPTY here; select_board() fills any the operator
# did NOT override on the CLI. An explicit --cpu/--dtb/--uboot-defconfig sets
# these non-empty BEFORE select_board runs, and select_board only fills
# empties — so an explicit flag always wins regardless of flag order vs --board.
OPI4LTS_CPU=""                                      # cortex-a72.cortex-a53 (RK3399 big.LITTLE)
OPI4LTS_DTB=""
OPI4LTS_UBOOT_DEFCONFIG=""
OPI4LTS_BOARD_DESC=""
OPI4LTS_HAS_SD=true                                 # microSD slot present on every RK3399 Orange Pi variant

JOBS="$(nproc)"
SKIP_KERNEL=false
SKIP_CLEAN=false
RESUME=false
IMAGE_ONLY=false          # skip Phase 1-3 entirely; go straight to Phase 4 image assembly

# ── Image flavors (the LIVE / INSTALLER toggle) ────────────────────
# both (DEFAULT) = produce the LIVE squashfs image AND the INSTALLER image.
OPI4LTS_FLAVOR="both"                              # live | installer | both
ROOT_MiB=3072                                   # ext4 root size for the installer's persistent build
IMG_SIZE_SET=false                              # true once --img-size is given (node roles raise the default only when it was not)
FLAVOR_SET=false                                # true once --flavor/--live/--installer is given (node roles refuse live)
RAM_GB=""                                       # --ram-gb N : GB of RAM on the board (REQUIRED for --role omnibus)
NODE_ROLE=false                                 # true for a cluster NODE role (frontend); false for the desktop
ROLE_CLIENT=true                                # the Pi gate functions read this: false on a node role
CLUSTER_ARGS_GIVEN=""                           # cluster-choice flags given (--release-state, --idp, ...); a desktop refuses them
# Pinned first-party release tag for an ENV=prod NODE role (--release-tag): the Pi
# gate_env_apps pins the baked tree's floating `:dev` images to it, and
# prod_gate_pin_served_images the images the live cluster serves from git. Same
# check as build-rpi5-stage4.sh / build-x86-host-stage4.sh, and no default: an
# ENV=prod node role must name one (#530).
RELEASE_TAG="${RELEASE_TAG:-}"
GROW_POLICY="fill"
COMPRESS_IMG=false
COMPRESS_LEVEL=9        # xz preset --compress uses (0-9); --compress-level N
EXTRA_PACKAGES=""
PACKAGES_ADD=""          # --packages-add : atoms to add on top of the derived set
PACKAGES_DROP=""         # --packages-drop: default-set atoms to remove (mandatory floor honored)
TIMEZONE="UTC"
HOSTNAME=""
ROLE="desktop"                                  # the desktop by default; a node role from --role (scripts/_roles-lib.sh)
CLUSTER_DOMAIN="hugmesh.net"
# Orchestration superdomain (WS-SUPER-B): the mesh control plane's MagicDNS suffix every
# node joins. "" = builder default (legacy byte-identical). The Studio emits --superdomain
# <effective> only for MESH builds; permanently internal, never the go-live apex.
SUPERDOMAIN=""
BRAND="hugmesh"
BRAND_TITLE="HugMesh Systems"
ORG="hugmesh"
# ENV (test|prod) selector — kept for parity with the cluster builders (it
# shapes the same branding/creds knobs), BUT this image is a LEAN DESKTOP
# CLIENT, NOT a K8s cluster node: it bakes NO specs/cluster GitOps tree and
# therefore has NO installed-services ConfigMap, NO optional-services gate, NO
# public ingress. Mirrors build-frite-stage4.sh's identical ENV rationale.
ENV="test"
CONFIG_FILE=""
DEFAULT_USER="orangepi4-lts"
# NO baked default password. Real creds come from the KEYS USB ($6$ hashes in
# users.json via keys-provision). On a keyless boot the first-boot finaliser
# mints a RANDOM one-time password and locks root — see the OWASP "default
# creds baked into image" fix.
#
# ── Standalone posture (mirrors build-x86-host-stage4.sh / build-frite-stage4.sh) ──
# --standalone composes onto this image: no mesh, a normal local user logs in
# with a password set at build time instead of the KEYS-USB-provisioned
# account, and (via --encrypt-root, auto-on for --standalone) the INSTALLED
# root is LUKS2 full-disk encrypted — install-orangepi4-lts.sh does the actual
# partition/format/unlock at install time, never baked into the build
# artifact. See docs/STANDALONE-DESKTOP.md.
STANDALONE=false        # --standalone : local user, no mesh, LUKS2 FDE on install
LOCAL_USER=""           # --local-user NAME : the standalone local login account
LOCAL_USER_PASS=""      # --local-pass PASS : plaintext; hashed at build, never baked raw
LOCAL_PASS_FILE=""      # --local-pass-file FILE : the same password read from a file (keeps it off argv)
LOCAL_ADMIN=false       # --local-admin : the local login account is an administrator (sudo); without it, it is not, on ANY image
ENCRYPT_ROOT=false      # --encrypt-root : installer LUKS2-encrypts the target root; auto-on for --standalone
LUKS_PASS=""            # --luks-pass : OPTIONAL unattended passphrase (lands on the installer ISO — warned)
LUKS_PASS_FILE=""      # --luks-pass-file FILE : the same passphrase read from a file (keeps it off argv)

# ── Radio attack surface (DISABLED BY DEFAULT — hardened posture) ──
# UNLIKE Frite (which has NO onboard radio at all), the Orange Pi 4 LTS ships an
# onboard Broadcom-family WiFi+BT module, and — UNLIKE the Orange Pi 5, whose
# M.2 AP6275P support this repo researched as ROUGH — that radio is DESCRIBED
# AND ENABLED IN THE MAINLINE DEVICE TREE this image boots: rk3399-orangepi.dts
# carries an enabled &sdio0 with a `brcm,bcm4329-fmac` wifi@1 child (brcmfmac)
# and an enabled &uart0 with a `brcm,bcm43438-bt` bluetooth child (hci_uart) —
# BOTH confirmed by direct fetch of the upstream DTS.
# So here the OFF default is PURELY the fleet-wide hardened-posture default, NOT
# a workaround for a driver gap: --enable-wifi is expected to actually work.
# CAVEAT (EXPERIMENTAL, unverified): brcmfmac needs a matching per-board
# firmware+NVRAM blob from linux-firmware at runtime; whether the file the LTS's
# specific module wants is present has NOT been checked on hardware.
ENABLE_WIFI="${ENABLE_WIFI:-auto}"   # auto = ON for a desktop (person-device) image, OFF for every other role; true/false force it (brand.conf / Studio lock)
ENABLE_BLUETOOTH="${ENABLE_BLUETOOTH:-false}"
# Root SSH login DISABLED by default (hardened); opt back in with --permit-root-login.
PERMIT_ROOT_LOGIN="${PERMIT_ROOT_LOGIN:-no}"
SEED_STAGE3_URL="https://distfiles.gentoo.org/releases/arm64/autobuilds/latest-stage3-arm64-openrc.txt"
# Default to the shipped Gentoo release-eng key so builds work without network
# access to a keyserver (keys.openpgp.org can be unreachable). Override with
# DLV_OFFLINE_KEYRING=<file> or DLV_KEYSERVER=<url> to use a different source.
DLV_OFFLINE_KEYRING="${DLV_OFFLINE_KEYRING:-${SCRIPT_DIR}/scripts/gentoo-release-key.asc}"

# Mesh VPN (installed as upstream static arm64 binaries, not emerged) — IDENTICAL
# to the Frite/Pi5 client images so this board joins the same headscale/tailscale mesh.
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

# U-Boot: UNLIKE the RK3588 boards, this board needs NO proprietary blob to be
# flashable — mainline U-Boot's TPL initialises RK3399 DRAM natively
# (drivers/ram/rockchip/sdram_rk3399.c) and mainline ARM Trusted Firmware
# carries a real rk3399 BL31 platform port (plat/rockchip/rk3399), BOTH
# confirmed present upstream for this port. --uboot-url therefore stays
# OPTIONAL convenience rather than a hard requirement: when a URL is given the
# builder vendors that prebuilt image, otherwise it WARNS and leaves the slot
# for an operator-supplied (or self-built mainline) u-boot.
# NOTE: this builder does not itself compile U-Boot yet — the blob-free boot
# chain makes that possible, but it is NOT implemented here.
OPI4LTS_UBOOT_URL="${OPI4LTS_UBOOT_URL:-}"            # optional: prebuilt board u-boot.bin URL
SKIP_UBOOT=false

RED='\033[0;31m'; GREEN='\033[0;32m'; CYAN='\033[0;36m'; YELLOW='\033[0;33m'
BOLD='\033[1m'; RESET='\033[0m'
banner() { echo -e "\n${CYAN}${BOLD}==> $1${RESET}"; }
info()   { echo -e "${GREEN}    $1${RESET}"; }
warn()   { echo -e "${YELLOW}    WARNING: $1${RESET}"; }
err()    { echo -e "${RED}    ERROR: $1${RESET}" >&2; }

usage() {
cat <<'MANEOF'
NAME
    build-orangepi4-lts-stage4.sh - Build a hardened Gentoo aarch64 LIGHT-DESKTOP
    image for the Orange Pi 4 LTS (Rockchip RK3399), with LIVE + INSTALLER
    flavors, joined to the HugMesh Tailscale mesh. EXPERIMENTAL — hardware
    validation pending (see specs-orangepi4-lts/README.md).

SYNOPSIS
    build-orangepi4-lts-stage4.sh [OPTIONS]

DESCRIPTION
    Cross-compiles a lean Gentoo desktop (LXDE-class, NOT Plasma+gaming) for
    the Rockchip RK3399 (Orange Pi 4 LTS) SBC, reusing
    the aarch64 cross path and the SHARED mesh + KEYS-USB provisioning engine.
    The image joins headscale/tailscale and honors the hardened, key-only SSH
    posture exactly like the Frite/Pi5/x86 client images. The default role is
    that client desktop; --role frontend builds a cluster NODE instead
    (EXPERIMENTAL, installer flavor only). pki, backend and omnibus are
    refused: this is a single 4 GB board with 16 GB of eMMC (backend needs
    8 GB of RAM, omnibus 16 GB).

OPTIONS
  Board
    --board NAME        orange-pi-4-lts (the ONLY accepted value — mainline
                        ships one Orange Pi RK3399 DTB and one U-Boot
                        defconfig for the whole 4 / 4B / 4 LTS family, so
                        there is no build-visible board axis to offer).
    -c, --cpu CPU       GCC -mcpu/-mtune (default cortex-a72.cortex-a53 — the
                        RK3399 big.LITTLE core mix: 2x A72 + 4x A53).
    -d, --defconfig N   Kernel base defconfig (default: defconfig, mainline arm64).
    --dtb PATH          Override the in-tree DTB (default
                        rockchip/rk3399-orangepi.dtb).
    --uboot-defconfig N U-Boot defconfig (default orangepi-rk3399_defconfig).
    --uboot-url URL     OPTIONAL prebuilt board u-boot.bin to vendor into the
                        image. UNLIKE the RK3588 builder this is NOT required:
                        the RK3399 boot chain is fully open (mainline U-Boot
                        TPL does its own DRAM init, mainline TF-A provides
                        BL31), so a self-built mainline U-Boot is flashable.
    --skip-uboot        Do not fetch/stage u-boot (you provide it separately).

  Flavor (the LIVE / INSTALLER toggle)
    --flavor F          live | installer | both (DEFAULT both).
                        live      = boots ephemerally off USB/microSD.
                        installer = live image + install-orangepi4-lts.sh to write
                                    the desktop to onboard eMMC/microSD (or, on
                                    the Plus, the M.2 NVMe slot).
    --live              shorthand for --flavor live.
    --installer         shorthand for --flavor installer.

  Branding / env / system  (same knobs as the other builders)
    --brand / --brand-title / --org / --cluster-domain / --env test|prod
    --release-tag TAG   NODE roles only, required by --env prod: the tag every
        floating first-party image is pinned to (baked :dev tags and the images
        the live cluster serves from git), e.g. 0.5.0-beta.1; it must be a
        published tag. Letters, digits, . _ - only, and not dev/main/latest/beta; a
        missing or bad tag is refused before the build starts. No default.
    --domain-idp DOMAIN=own|superdomain   (repeatable) Casdoor for DOMAIN's sign-in:
        own = a dedicated instance, superdomain = the mesh's (default; bakes
        nothing). Only `own` is baked: /etc/hugmesh/domain-idp. DOMAIN must be
        a lowercase DNS name and not --cluster-domain. On a node role each own
        domain also becomes a casdoor-domains ApplicationSet element (its own
        Casdoor in <id>-pki); own:<id> sets the id. See docs/DOMAIN-IDP.md.
    --domain-favicon DOMAIN=data:image/png;base64,...   (repeatable) DOMAIN's tab
        icon (PNG, ICO, GIF or WebP, at most 64 KiB). On a node role the admin
        service puts it on DOMAIN once, when DOMAIN is first registered (#1587).
    --tor-domain SLUG   (repeatable) A Tor domain's onion key directory name
        (#582), e.g. shop-example. With tor on a node role it is baked into
        /etc/hugmesh/tor/domains and the node mints that domain's onion at first
        boot. Dropped with a warning otherwise.
    --tor-device SLUG   This device's own onion, registered to the domain SLUG
        (#1642 part c). Its key is minted on the device at first boot and never
        leaves it. Needs tor on a node role, like --tor-domain.
    --page-editors ORG/PAGES[,ORG/SETTINGS]   The GitHub repositories the admin
        console's page and app settings editors open pull requests on (#1609).
        {domain} in PAGES is each domain. No token rides it (the
        admin-bff-contentedit-token secret holds it). Node roles only.
    -H hostname / -T timezone / -u user
    (--user-password / --root-password are DEPRECATED no-ops: no password is
     baked in; keyless boot mints a random one-time password + locks root)
    -C, --config FILE   drop-in brand.conf profile (sourced; CLI overrides it).

  Image
    --img-size MiB      ext4 root size baked into the installer's stage4 (default 3072).
    --grow fill|none|<size>   first-boot grow policy (default fill).
    --compress          xz-compress the finished image(s) (preset: --compress-level).
    --compress-level N  xz preset 0-9 used by --compress (default 9).
                        Lower is faster and larger; 9 is smallest and has
                        the longest build tail.
    -p PKGS             extra packages appended to the stage4.

  Mesh / radios  (same as the Frite/Pi5 builders)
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
    --enable-wifi / --enable-bluetooth   (off by default; see the header note
                                          on WiFi's rough mainline status here)

  Standalone (local user, no mesh, LUKS2 FDE on install)
    --standalone         No mesh; a local user logs in with a build-time
                          password instead of the KEYS-USB-provisioned account.
                          Auto-enables --encrypt-root and forces the INSTALLER
                          flavor on (--flavor live alone has no install step).
    --local-user NAME    The standalone local login account (default: --user).
    --local-pass PASS    Plaintext; hashed at build (yescrypt, $6$ fallback), never
                          baked raw. Omit it and a random one-time password is
                          minted + printed once at first boot instead.
    --local-admin         Make the local login account an administrator (sudo).
                          Without it the account is NOT one on any image, and
                          root stays locked.
    --encrypt-root        install-orangepi4-lts.sh LUKS2-encrypts the target root
                          and prompts for a passphrase at install time
                          (ON-DEVICE format — see the header note); auto-on
                          for --standalone. Composable onto a plain (non
                          --standalone) build too.
    --luks-pass PASS      OPTIONAL unattended install-time passphrase — lands
                          on the installer ISO in plaintext (0600); prefer the
                          interactive install-time prompt.

  Phases
    --skip-kernel / --skip-clean / --resume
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
    # Default: Orange Pi 4 LTS, BOTH live + installer
    ./build-orangepi4-lts-stage4.sh

    # Live image only
    ./build-orangepi4-lts-stage4.sh --flavor live

    # Standalone hardened desktop: local user, LUKS2 FDE on install
    ./build-orangepi4-lts-stage4.sh --standalone --local-user alice

    # Brand it, and vendor a prebuilt board U-Boot instead of building one
    ./build-orangepi4-lts-stage4.sh --brand acme --cluster-domain acme.example \
        --uboot-url https://example/u-boot-orangepi4-lts.bin

NOTES
    EXPERIMENTAL — this platform has never booted on real hardware from this
    repo. See specs-orangepi4-lts/README.md for the full research-confidence
    breakdown (boot chain, eMMC/SD install targets, WiFi/BT, GPU/display)
    before trusting any image this builder produces.

    The image boots the SHARED mainline Orange Pi RK3399 device tree
    (rockchip/rk3399-orangepi.dtb) and U-Boot's orangepi-rk3399_defconfig —
    mainline has NO Orange Pi 4 LTS-specific variant of either. Any LTS-only
    peripheral that the base Orange Pi 4 device tree does not describe is
    therefore NOT configured by this image.

    U-Boot on RK3399 is BLOB-FREE, unlike the RK3588 boards: mainline U-Boot's
    TPL initialises DRAM natively and mainline ARM Trusted Firmware supplies
    BL31, so no Rockchip rkbin blob is required. --uboot-url stays available
    for operators who prefer to vendor a prebuilt image anyway.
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
        --board)              OPI4LTS_BOARD="$2";            shift 2 ;;
        -c|--cpu)             OPI4LTS_CPU="$2";               shift 2 ;;
        -d|--defconfig)       OPI4LTS_DEFCONFIG="$2";        shift 2 ;;
        --dtb)                OPI4LTS_DTB="$2";              shift 2 ;;
        --uboot-defconfig)    OPI4LTS_UBOOT_DEFCONFIG="$2";  shift 2 ;;
        --uboot-url)          OPI4LTS_UBOOT_URL="$2";        shift 2 ;;
        --skip-uboot)         SKIP_UBOOT=true;            shift   ;;
        --flavor)             FLAVOR_SET=true; OPI4LTS_FLAVOR="$2";           shift 2 ;;
        --live)               FLAVOR_SET=true; OPI4LTS_FLAVOR="live";         shift   ;;
        --installer)          FLAVOR_SET=true; OPI4LTS_FLAVOR="installer";    shift   ;;
        -v|--version)         REL_VERSION="$2";           shift 2 ;;
        --seed-url)           SEED_STAGE3_URL="$2";       shift 2 ;;
        -H|--hostname)        HOSTNAME="$2";              shift 2 ;;
        -r|--role)            ROLE="$2";                  shift 2 ;;
        -C|--config)          CONFIG_FILE="$2";           shift 2 ;;  # sourced above
        --env)                ENV="$2";                   shift 2 ;;
        --cluster-domain|--domain) CLUSTER_DOMAIN="$2";   shift 2 ;;
        --superdomain) SUPERDOMAIN="$2"; shift 2 ;;
        --domain-idp) domain_idp_add "${2:-}"; shift 2 ;;   # repeatable <domain>=own|superdomain (#509)
        --tor-domain) tor_domain_add "${2:-}"; shift 2 ;;   # repeatable <onion key directory name> (#582)
        --tor-device) tor_device_set "${2:-}"; shift 2 ;;   # this device's own onion, registered to <domain slug> (#1642 part c)
        --domain-favicon) domain_favicon_add "${2:-}"; shift 2 ;;   # repeatable <domain>=data:image/...;base64,... (#1587)
        --page-editors) page_editors_add "${2:-}"; shift 2 ;;   # <org>/<pages-repo>[,<org>/<settings-repo>] (#1609)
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
        # DEPRECATED no-ops: images no longer bake a fallback password (random
        # one-time password is minted at first boot; real creds come from KEYS).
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
        --img-size)           ROOT_MiB="$2"; IMG_SIZE_SET=true; shift 2 ;;
        --ram-gb)             RAM_GB="$2";                shift 2 ;;
        # Cluster choices (NODE roles only; a desktop build refuses them below). The
        # same spellings the Raspberry Pi builder parses; validated after the role is
        # known by node_role_resolve_cluster_choices (scripts/_node-role-lib.sh).
        --release-state)      RELEASE_STATE="$2";      CLUSTER_ARGS_GIVEN+=" $1"; shift 2 ;;
        --release-tag)        RELEASE_TAG="$2";        CLUSTER_ARGS_GIVEN+=" $1"; shift 2 ;;
        --games-domain)       GAMES_DOMAIN="$2";       CLUSTER_ARGS_GIVEN+=" $1"; shift 2 ;;
        --optional-services)  OPTIONAL_SERVICES="$2";  CLUSTER_ARGS_GIVEN+=" $1"; shift 2 ;;
        --all-services)       OPTIONAL_SERVICES="all"; CLUSTER_ARGS_GIVEN+=" $1"; shift   ;;
        --exclude-services)   EXCLUDE_SERVICES="$2";   CLUSTER_ARGS_GIVEN+=" $1"; shift 2 ;;
        --enable-games)       ENABLE_GAMES=true;       CLUSTER_ARGS_GIVEN+=" $1"; shift   ;;
        --idp)                IDP="$2";                CLUSTER_ARGS_GIVEN+=" $1"; shift 2 ;;
        --idp-issuer)         IDP_ISSUER="$2";         CLUSTER_ARGS_GIVEN+=" $1"; shift 2 ;;
        --idp-client-id)      IDP_CLIENT_ID="$2";      CLUSTER_ARGS_GIVEN+=" $1"; shift 2 ;;
        --idp-jwks)           IDP_JWKS="$2";           CLUSTER_ARGS_GIVEN+=" $1"; shift 2 ;;
        --vault-addr)         VAULT_ADDR="$2";         CLUSTER_ARGS_GIVEN+=" $1"; shift 2 ;;
        --vault-external-addr) VAULT_EXTERNAL_ADDR="$2"; CLUSTER_ARGS_GIVEN+=" $1"; shift 2 ;;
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

# ── select_board: map --board to its DTB / defconfigs / description ──
# Only fills values the operator did NOT set on the CLI (they are empty unless a
# flag set them), so an explicit --cpu/--dtb/--uboot-defconfig always wins.
select_board() {
    local cpu dtb uboot desc has_sd
    case "${OPI4LTS_BOARD}" in
        orange-pi-4-lts)
            # -mcpu: RK3399 is 2x Cortex-A72 + 4x Cortex-A53 (both compatibles
            # confirmed in the upstream rk3399-base.dtsi). GCC's big.LITTLE
            # tuple names the BIG core first, mirroring how the Orange Pi 5
            # builder spells its A76/A55 pair.
            cpu="cortex-a72.cortex-a53"; dtb="rockchip/rk3399-orangepi.dtb"
            uboot="orangepi-rk3399_defconfig"; has_sd=true
            desc="Orange Pi 4 LTS (RK3399: 2x Cortex-A72 + 4x Cortex-A53, Mali-T860 MP4, 4GB LPDDR4, 16GB eMMC, GbE, WiFi/BT) — boots the shared mainline Orange Pi RK3399 DTB"
            ;;
        *) err "--board must be: orange-pi-4-lts (the only mainline-supported RK3399 Orange Pi target; got '${OPI4LTS_BOARD}')"; exit 1 ;;
    esac
    [ -z "${OPI4LTS_CPU}" ]              && OPI4LTS_CPU="${cpu}"
    [ -z "${OPI4LTS_DTB}" ]             && OPI4LTS_DTB="${dtb}"
    [ -z "${OPI4LTS_UBOOT_DEFCONFIG}" ] && OPI4LTS_UBOOT_DEFCONFIG="${uboot}"
    OPI4LTS_BOARD_DESC="${desc}"
    OPI4LTS_HAS_SD="${has_sd}"
}
select_board

# ── Cluster NODE role (EXPERIMENTAL — hardware validation pending) ───────────
# --role here is EITHER a node role this board builds (frontend, see
# HUGMESH_ROLES_ORANGEPI4LTS in scripts/_roles-lib.sh) OR, as before, a free-form
# hostname/marker for the light desktop (default `desktop`). A node role this board
# refuses stops here with the reason. Everything below that is node-only is
# guarded by NODE_ROLE, so a desktop build is byte-for-byte what it was.
_nr_rc=0
_nr="$(hugmesh_role_board_node_role orangepi4-lts "${ROLE}")" || _nr_rc=$?
if [ "${_nr_rc}" -eq 0 ]; then
    ROLE="${_nr}"
    NODE_ROLE=true
    ROLE_CLIENT=false
elif [ "${_nr_rc}" -eq 1 ]; then
    exit 1
fi
unset _nr _nr_rc

# ── Tor NODE service (hugmesh-generator#579) ─────────────────────────────────
# The SAME contract as build-rpi5-stage4.sh: net-vpn/tor + the DISTRO tor service and
# hugmesh-tor-reconcile, baked on a cluster NODE role when the `tor` slug is selected.
# _tor_node_selected is the single predicate every tor gate below (package set,
# runlevel, PLAN_TOR_ONION) calls. TOR_NODE_PACKAGES / TOR_NODE_SERVICES must equal the
# tor entry's nodePackages / nodeServices in specs/cluster/optional-services.yaml
# (pinned by tests/scripts/test-tor-node-contract.sh). The agent files come from
# scripts/_tor-node-bake-lib.sh. A desktop never carries it.
TOR_NODE_PACKAGES=(net-vpn/tor)
TOR_NODE_SERVICES=(tor hugmesh-tor-reconcile)
_tor_node_selected() { ! ${ROLE_CLIENT} && _opt_selected tor; }
# (The desktop path loads no service settings, so OPTIONAL_SERVICES may be unset there.)
if ${ROLE_CLIENT} && [ -n "${OPTIONAL_SERVICES:-}" ] && _opt_selected tor; then
    warn "tor selected on CLIENT role '${ROLE}' — dropped: the Tor onion service is a k8s NODE service (no cluster to front on a desktop); nothing Tor-related is baked."
    _tor_kept=""
    for _tor_s in ${OPTIONAL_SERVICES}; do [ "${_tor_s}" = tor ] || _tor_kept="${_tor_kept} ${_tor_s}"; done
    OPTIONAL_SERVICES="${_tor_kept# }"
    unset _tor_kept _tor_s
fi
if ${NODE_ROLE}; then
    if ${STANDALONE}; then
        err "--standalone only composes onto the desktop (got --role ${ROLE}): a cluster node joins the mesh and the cluster."
        exit 1
    fi
    # A node needs a persistent root: the LIVE flavor runs from RAM and forgets
    # everything on reboot. Node images are INSTALLER-only (the installer writes
    # the node to eMMC / microSD / NVMe on the board itself).
    if ${FLAVOR_SET} && [ "${OPI4LTS_FLAVOR}" != "installer" ]; then
        err "--flavor ${OPI4LTS_FLAVOR} runs from RAM with no persistence; a cluster node (--role ${ROLE}) needs --flavor installer."
        exit 1
    fi
    OPI4LTS_FLAVOR="installer"
    hugmesh_role_ram_check "${ROLE}" "${RAM_GB}" "${OPI4LTS_BOARD}" || exit 1
    # Node root size: the Pi node default, or the x86/Jetson omnibus size for
    # omnibus, unless --img-size was given.
    if ! ${IMG_SIZE_SET}; then
        ROOT_MiB=9216
        [ "${ROLE}" = "omnibus" ] && ROOT_MiB=20480
    fi
    node_role_load_pi_settings || exit 1
    node_role_load_pi_functions || exit 1
    # The mesh's cluster choices (release state, IdP, Vault, optional services),
    # validated and resolved exactly as the Pi does; a host-daemon slug this board
    # does not carry (egress-vpn, domain-registry-bridge) is refused.
    node_role_resolve_cluster_choices orangepi4-lts || exit 1
    # ENV=prod pins the baked tree's first-party :dev image tags to RELEASE_TAG
    # (--release-tag, required: no default); refuse a missing, floating or
    # malformed tag now, not after the emerge phase (scripts/_prod-gate-lib.sh).
    if [ "${ENV}" = "prod" ]; then
        prod_gate_validate_release_tag "${RELEASE_TAG}" || exit 1
    fi
else
    if [ -n "${RAM_GB}" ]; then
        warn "--ram-gb ${RAM_GB} is ignored for the desktop (no RAM floor on it)."
    fi
    if [ -n "${CLUSTER_ARGS_GIVEN}" ]; then
        err "${CLUSTER_ARGS_GIVEN# }: cluster choices only apply to a cluster node role (pki backend frontend omnibus); the desktop bakes no cluster tree. Drop them, or pick a node role with --role."
        exit 1
    fi
fi

# ── Validate flavor / env / grow ───────────────────────────────────
case "${OPI4LTS_FLAVOR}" in
    live|installer|both) ;;
    *) err "--flavor must be: live | installer | both (got '${OPI4LTS_FLAVOR}')"; exit 1 ;;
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

BUILD_LIVE=false; BUILD_INSTALLER=false
case "${OPI4LTS_FLAVOR}" in
    live)      BUILD_LIVE=true ;;
    installer) BUILD_INSTALLER=true ;;
    both)      BUILD_LIVE=true; BUILD_INSTALLER=true ;;
esac

if [ -z "${HOSTNAME}" ]; then
    HOSTNAME="$(hugmesh_role_hostname orangepi4-lts "${ROLE}" "${BRAND}")"
fi

# ── STANDALONE posture (composable — this image already never bakes a k8s/
# cluster tree, so --standalone only needs to turn mesh off, set up a local
# user, and force disk encryption + the installer flavor — mirrors
# build-frite-stage4.sh's STANDALONE posture block exactly) ─────────────
# --sso-issuer names the IdP, so it means SSO ON (also on a standalone desktop,
# whose default is off); with --no-sso/--skip-sso it is a contradiction.
if [ -n "${SSO_ISSUER}" ]; then
    [ "${SSO_FORCED}" = off ] && { err "--sso-issuer conflicts with --no-sso/--skip-sso"; exit 1; }
    [[ "${SSO_ISSUER}" =~ ^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[A-Za-z0-9._~/-]*)?$ ]] \
        || { err "--sso-issuer must be https://HOST[:PORT][/PATH] (got '${SSO_ISSUER}')"; exit 1; }
    SSO_FORCED=on; SKIP_SSO=false
fi
if ${STANDALONE}; then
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
    [ -z "${LOCAL_USER}" ] && LOCAL_USER="${DEFAULT_USER}"
    ENCRYPT_ROOT=true           # the INSTALLED system is LUKS2 full-disk encrypted
    BUILD_INSTALLER=true        # guarantee the installer artifact (the FDE path)
    info "STANDALONE desktop: $([ "${MESH_FORCED}" = on ] && echo 'tailnet client kept (--with-tailscale), no mesh association' || echo 'no mesh'); local user '${LOCAL_USER}'; LUKS2 FDE on install"
fi

# tailscaled version floor (scripts/_download-lib.sh): the shared init script passes
# --no-logs-no-support, which tailscaled only accepts from 1.32.0 on. Refuse an older
# --tailscale-version HERE, after the --standalone posture above has settled whether
# tailscale ships at all and before any download, instead of shipping a mesh client
# that exits on an unknown flag.
${SKIP_MESH} || ${SKIP_TAILSCALE} || dlv_tailscale_version_ok "${TAILSCALE_VERSION}" || exit 1
# --encrypt-root composed onto a plain (non-standalone) build also needs the
# installer flavor — LUKS is laid down by install-orangepi4-lts.sh, not the live medium.
${ENCRYPT_ROOT} && BUILD_INSTALLER=true

# ── Standalone local-user password → build-time hash (never baked in plaintext,
# mirrors build-x86-host-stage4.sh / build-frite-stage4.sh) ─────────────────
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
# (mirrors build-frite-stage4.sh / build-rpi5-stage4.sh) These values come from
# CLI flags or a sourced brand.conf and flow into render_template's sed program
# (build of make.conf, 01-firstboot.start, extlinux.conf) and into
# rebrand_sysroot's `sed -i` over the baked /etc/hugmesh tree — and
# OPI4LTS_CPU/CROSS_TARGET land in make.conf, which portage SOURCES as shell on the
# (root) build host. The rendered first-boot script runs useradd/chpasswd with
# DEFAULT_USER as ROOT on the device. Reject anything outside a strict charset
# at this earliest boundary so a value carrying sed/shell metacharacters, a
# quote, or a newline can never reach a render sink or a sourced KEY=VALUE
# file. Escaping at the render sink (_sed_rep_escape) is defense-in-depth on
# top of this. Each regex below ACCEPTS every legitimate default (brand=
# hugmesh, org=hugmesh, domain=hugmesh.net,
# user=orangepi4-lts, cpu=cortex-a72.cortex-a53, target=aarch64-unknown-linux-gnu,
# title "HugMesh Systems"); HOSTNAME is derived from the validated brand above.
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
# GCC -mcpu/-mtune value: alnum + . _ + - (e.g. cortex-a72.cortex-a53, native).
_RE_CPU='^[A-Za-z0-9._+-]+$'
# GNU target triplet: alnum + _ . - (e.g. aarch64-unknown-linux-gnu).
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
_require_match "--cpu"            "${OPI4LTS_CPU}"        "${_RE_CPU}"
_require_match "--target"         "${CROSS_TARGET}"   "${_RE_TRIPLET}"
# ROLE is a hostname/marker only (see its declaration above) — undocumented in
# usage() and never set by any supported caller (Makefile/menu/Studio/
# docker/build-image.sh always leave it at the "desktop" default), but the
# -r/--role parser entry still exists and feeds ART_PREFIX/STAGE4_TARBALL/
# LIVE_PATH/INSTALLER_PATH unescaped, unlike every other identity input above
# — allow-list it the same way, fail-closed like the rest of this block.
_require_match "--role"           "${ROLE}"           "${_RE_SLUG}"
# --role on this board is a free-form marker, NOT a vocabulary — but a token that
# names a cluster NODE role (or an alias of one) is a mistake, not a marker: it asks
# for an image this board does not build. Custom markers stay available via
# --hostname. See scripts/_roles-lib.sh.
if ! ${NODE_ROLE}; then
    hugmesh_role_reject_node_role "${ROLE}" orangepi4-lts || exit 1
fi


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
BOARD_POOL_KEY="snap-build-orangepi4-lts"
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
STAGE_DIR="${BUILD_ROOT}/staging"     # boot tree + ISO/installer staging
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
ART_PREFIX="${BRAND}-orangepi4-lts-${OPI4LTS_BOARD}-arm64-${ROLE}-${ENV}-${BUILD_TS}"

if [ "${ENV}" = "prod" ]; then
    echo -e "${RED}${BOLD}"
    echo "############################################################################"
    echo "##   BUILDING PROD Orange Pi 4 LTS image for ${CLUSTER_DOMAIN}"
    echo "##   - bakes the REAL public domain; mesh/Casdoor creds from the keys USB ##"
    echo "############################################################################"
    echo -e "${RESET}"
else
    info "Build ENV: test (LAN-first; mesh + Casdoor login provisioned from the KEYS USB)"
fi
echo -e "${YELLOW}${BOLD}    EXPERIMENTAL PLATFORM: this board has never been booted with an image"
echo -e "    from this repo. See specs-orangepi4-lts/README.md before trusting this build.${RESET}"
info "Board: ${OPI4LTS_BOARD_DESC}"
info "DTB:   ${OPI4LTS_DTB}   u-boot: ${OPI4LTS_UBOOT_DEFCONFIG}"
info "Flavor: ${OPI4LTS_FLAVOR}  (live=${BUILD_LIVE} installer=${BUILD_INSTALLER})"
info "Build stamp: ${BUILD_TS} (brand=${BRAND})"

# Escape a value so it is safe to place on the REPLACEMENT (right-hand) side of a
# sed `s|LHS|RHS|` command that uses `|` as the delimiter. Without this a value
# containing the delimiter `|`, the match-reference metachar `&`, a backslash, or a
# newline can terminate the s-command, append an extra sed command, or inject a new
# line into the rendered artifact (make.conf/extlinux.conf/01-firstboot.start, which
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

# ── Template helper (mirrors the Frite/Pi5 render_template) ────────
# All brand/domain/identity/kernel substitutions go through _sed_rep_escape so a
# value carrying sed metacharacters cannot corrupt or inject into the s-program.
render_template() {
    local src="$1" dst="$2"
    local cbuild
    cbuild="$(portageq envvar CHOST 2>/dev/null || gcc -dumpmachine)"
    sed \
        -e "s|@@CBUILD@@|$(_sed_rep_escape "${cbuild}")|g" \
        -e "s|@@CROSS_TARGET@@|$(_sed_rep_escape "${CROSS_TARGET}")|g" \
        -e "s|@@OPI4LTS_CPU@@|$(_sed_rep_escape "${OPI4LTS_CPU}")|g" \
        -e "s|@@JOBS@@|$(_sed_rep_escape "${JOBS}")|g" \
        -e "s|@@WORK_DIR@@|$(_sed_rep_escape "${BUILD_ROOT}")|g" \
        -e "s|@@OPI4LTS_KERNEL_IMG@@|$(_sed_rep_escape "${OPI4LTS_KERNEL_IMG}")|g" \
        -e "s|@@OPI4LTS_DTB@@|$(_sed_rep_escape "${OPI4LTS_DTB}")|g" \
        -e "s|@@OPI4LTS_INITRD_LINE@@|$(_sed_rep_escape "${OPI4LTS_INITRD_LINE:-#}")|g" \
        -e "s|@@OPI4LTS_APPEND@@|$(_sed_rep_escape "${OPI4LTS_APPEND:-}")|g" \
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

# ── harden_radios (same posture as every other platform) ───────────
# WiFi + Bluetooth OFF by default. UNLIKE Frite (no radio hardware at all),
# these boards commonly have an M.2/onboard WiFi module whose mainline support
# is researched as ROUGH (see the header + specs-orangepi4-lts/README.md) — off by
# default for BOTH the hardened-posture reason AND that maturity gap.
harden_radios() {
    local sysroot="$1"
    mkdir -p "${sysroot}/etc/modprobe.d" "${sysroot}/etc/local.d" \
             "${sysroot}/etc/NetworkManager/conf.d"
    local bl="${sysroot}/etc/modprobe.d/hugmesh-radio-blacklist.conf"; : > "${bl}"
    local act="${sysroot}/etc/local.d/02-radio-hardening.start"
    {
        echo "#!/bin/sh"
        echo "# Radio hardening (build-orangepi4-lts-stage4.sh). WiFi/Bluetooth OFF by default."
        echo "command -v rfkill >/dev/null 2>&1 || exit 0"
    } > "${act}"
    # ENABLE_WIFI=auto: a desktop user must be able to join Wi-Fi from the tray; only an explicit
    # ENABLE_WIFI=false (brand.conf / Studio "lock radios") keeps it hardened-off on a desktop.
    local _wifi="${ENABLE_WIFI}"
    if [ "${_wifi}" = "auto" ]; then case "${ROLE:-}" in desktop) _wifi=true;; *) _wifi=false;; esac; fi
    if [ "${_wifi}" != "true" ]; then
        { echo "blacklist cfg80211"; echo "blacklist mac80211"; echo "blacklist brcmfmac"; } >> "${bl}"
        { echo "rfkill block wifi 2>/dev/null || true"
          echo "command -v nmcli >/dev/null 2>&1 && nmcli radio wifi off 2>/dev/null || true"; } >> "${act}"
        printf '[main]\n# WiFi off by default; managed=ethernet only.\n' \
            > "${sysroot}/etc/NetworkManager/conf.d/10-no-wifi.conf"
        info "WiFi DISABLED by default (hardened posture; the mainline DTB does describe an enabled brcmfmac radio). Re-enable: --enable-wifi."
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

# ── rebrand_sysroot (lightweight: this image has no cluster GitOps tree) ──
rebrand_sysroot() {
    [ "${BRAND}" = "hugmesh" ] && [ "${CLUSTER_DOMAIN}" = "hugmesh.net" ] && return 0
    banner "Rebranding baked config -> brand=${BRAND} domain=${CLUSTER_DOMAIN} org=${ORG}"
    local org_lc; org_lc="$(echo "${ORG}" | tr '[:upper:]' '[:lower:]')"
    # All of these land on the REPLACEMENT side of `sed s|..|VALUE|` across the baked
    # /etc/hugmesh tree (config the device reads as root); escape sed metacharacters
    # so a tainted brand/domain/org/title cannot inject a second sed command or corrupt
    # the output. Up-front allowlists already forbid the worst chars; this is the
    # sink-side second layer (matches build-x86-host-stage4.sh's rebrand_sysroot).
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
            -e "s|HugMesh Systems|${_btitle}|g" \
            -e "s|hugmesh\.net|${_domain}|g" \
            -e "s|\(registry\.[A-Za-z0-9.-]*\)/hugmesh/|\1/${_hproj}/|g" \
            -e "s|hugmesh-|${_brand}-|g" \
            -e "s|hugmesh|${_org}|g" \
            -e "s|@@SDSYSAPIGRP@@|platform.hugmesh.net|g" \
            -e "s|@@SDSYSKEYESC@@/|hugmesh\\\\.net/|g" \
            -e "s|@@SDSYSKEY@@/|hugmesh.net/|g" \
            -e "s|@@SDSYSVAULTBASE@@|${_brand}|g" \
            -e "s#@@SDSYSFSPATH@@#hugmesh#g" \
            "${f}"
    done < <(find "${SYSROOT}/etc/hugmesh" -type f -print0 2>/dev/null)
}

# ── --print-plan: emit the resolved plan and exit BEFORE ANY mutation ──────────
# Runs AFTER full arg parsing / board+flavor+env validation / allowlist checks /
# artifact resolution, but BEFORE the prereq probes, mkdir, tee-redirect, network
# fetches or any sysroot write. No root required. One stable KEY=VALUE per line
# (grep '^PLAN_'); exit 0. Invalid role/flag combos never reach this point — the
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
dc_validate "build-orangepi4-lts" arm64 "${ROLE_CLIENT}" false "LXDE" "" "${LOCAL_USER:-${DEFAULT_USER}}" \
    || { err "Desktop-step flags rejected (see above)"; exit 1; }
PACKAGES_ADD="$(dc_fold_packages_add "${PACKAGES_ADD}")"
_validate_pkg_atoms --packages-add  "${PACKAGES_ADD}"
_validate_pkg_atoms --packages-drop "${PACKAGES_DROP}"
# Tier-1 mandatory atoms (the payload essentials this appliance builder always
# ships). Dropping one is rejected (Decision #5: tier-2 defaults are droppable;
# tier-1 essentials are hard-locked).
SNAP_MANDATORY_ATOMS="sys-block/parted app-misc/jq net-misc/networkmanager"
# A cluster node cannot drop its k8s runtime (the Pi node floor).
${NODE_ROLE} && SNAP_MANDATORY_ATOMS="${SNAP_MANDATORY_ATOMS} sys-cluster/kubelet sys-cluster/kubeadm app-containers/containerd"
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
    _plan BUILDER            "build-orangepi4-lts-stage4.sh"
    _plan PLATFORM           "orangepi4-lts"
    _plan ARCH               "arm64"
    _plan ROLE               "${ROLE}"
    _plan ENV                "${ENV}"
    _plan BOARD              "${OPI4LTS_BOARD}"
    _plan BOARD_DESC         "${OPI4LTS_BOARD_DESC}"
    _plan DTB                "${OPI4LTS_DTB}"
    _plan UBOOT_DEFCONFIG    "${OPI4LTS_UBOOT_DEFCONFIG}"
    # Effective flavor derived from the post-cascade BUILD_LIVE/BUILD_INSTALLER
    # booleans, NOT the raw --flavor enum: --standalone/--encrypt-root force
    # BUILD_INSTALLER=true regardless of what --flavor was passed, so echoing the
    # raw OPI4LTS_FLAVOR here would misreport (e.g. --flavor live --encrypt-root
    # actually builds live+installer, not live-only).
    if ${BUILD_LIVE} && ${BUILD_INSTALLER}; then _EFF_FLAVOR="both"
    elif ${BUILD_INSTALLER}; then _EFF_FLAVOR="installer"
    else _EFF_FLAVOR="live"
    fi
    _plan FLAVOR             "${_EFF_FLAVOR}"
    _plan GPU_DRIVER         "panfrost"   # Mali-T860 (Midgard) -> panfrost kernel DRM driver + Mesa "panfrost" Gallium driver (fixed for this platform)
    _ARTS="stage4.tar.xz"
    ${BUILD_LIVE}      && _ARTS="${_ARTS},live.iso"
    ${BUILD_INSTALLER} && _ARTS="${_ARTS},installer.iso"
    _plan ARTIFACTS          "${_ARTS}"
    _plan ARTIFACT_PREFIX    "${BRAND}-orangepi4-lts-${OPI4LTS_BOARD}-arm64-${ROLE}-${ENV}-<timestamp>"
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
    _plan PACKAGES_ONLY      "$(${PACKAGES_ONLY} && echo 1 || echo 0)"
    _plan JOBS               "${JOBS}"
    _plan BRAND              "${BRAND}"
    _plan CLUSTER_DOMAIN     "${CLUSTER_DOMAIN}"
    _plan SUPERDOMAIN        "${SUPERDOMAIN}"
    domain_idp_plan_line   # PLAN_DOMAIN_IDP=<own domains>; prints nothing when none (#509)
    domain_favicon_plan_line   # PLAN_DOMAIN_FAVICON=<domains>; prints nothing when none (#1587)
    page_editors_plan_line   # PLAN_PAGE_EDITORS=<repos>; prints nothing when none (#1609)
    _plan HOSTNAME           "${HOSTNAME}"
    if ${NODE_ROLE}; then
        # Node-only keys: a desktop plan is byte-identical to before the node axis.
        _plan K8S                "$(node_role_k8s_topology "${ROLE}")"
        _plan OPTIONAL_SERVICES  "${OPTIONAL_SERVICES:-none}"
        _plan TOR_ONION          "$(_tor_node_selected && echo "on packages=${TOR_NODE_PACKAGES[*]} services=${TOR_NODE_SERVICES[*]}" || echo off)"
        tor_domains_plan_line "$(_tor_node_selected && echo on || echo off)"   # PLAN_TOR_DOMAINS=<slugs>, PLAN_TOR_DEVICE=<slug>; nothing without --tor-domain/--tor-device (#582, #1642)
        _plan RELEASE_STATE      "${RELEASE_STATE}"
        _plan GAMES_DOMAIN       "${GAMES_DOMAIN:-none}"
        _plan IDP                "${IDP}"
        _plan IDP_ISSUER         "${IDP_ISSUER:-none}"
        _plan IDP_CLIENT_ID      "${IDP_CLIENT_ID:-none}"
        _plan IDP_JWKS           "${IDP_JWKS:-none}"
        _plan VAULT_ADDR         "${VAULT_ADDR:-none}"
        _plan VAULT_EXTERNAL_ADDR "${VAULT_EXTERNAL_ADDR:-none}"
        _plan RAM_GB             "${RAM_GB:-unspecified}"
        _plan RAM_FLOOR_GB       "$(hugmesh_role_min_ram_gb "${ROLE}")"
        _plan NODE_PACKAGES      "specs-rpi5/portage/packages-k8s.list + ${NODE_ROLE_HOST_PACKAGES_LIST} (the Raspberry Pi node set)"
        _plan NODE_USE           "${NODE_ROLE_MAKE_CONF_USE} + package.use ${NODE_ROLE_PI_PACKAGE_USE} (from specs-rpi5)"
        _plan EXPERIMENTAL       "yes (no Orange Pi has booted an image from this repo; hardware validation pending)"
    else
    _plan OPTIONAL_SERVICES  "none"   # lean desktop client: no baked cluster tree
    fi
    _plan MESH               "$(${SKIP_MESH} && echo skip || echo "headscale=${HEADSCALE_VERSION},tailscale=$(${SKIP_TAILSCALE} && echo skip || echo "${TAILSCALE_VERSION}")")"
    _plan STANDALONE         "${STANDALONE}"
    _plan SSO                "$(${SKIP_SSO} && echo off || echo casdoor-oidc)"
    _plan SSO_ISSUER         "$(${SKIP_SSO} && echo none || echo "${SSO_ISSUER:-https://id.${CLUSTER_DOMAIN}}")"
    _plan ENCRYPT_ROOT       "${ENCRYPT_ROOT}"
    _plan LUKS_PASS          "$([ -n "${LUKS_PASS}" ] && echo REDACTED || echo none)"
    _plan LOCAL_USER         "${LOCAL_USER:-$DEFAULT_USER}"
    _plan LOCAL_PASS         "$([ -n "${LOCAL_PASSHASH}" ] && echo REDACTED || echo none)"
    _plan KERNEL             "mainline-arm64 (defconfig=${OPI4LTS_DEFCONFIG} + hardened-desktop.config$(${NODE_ROLE} && echo " + specs/kernel/k8s-node.config"))"
    _plan FLAGS_EFFECTIVE    "env=${ENV} board=${OPI4LTS_BOARD} flavor=${_EFF_FLAVOR} img_size=${ROOT_MiB} grow=${GROW_POLICY} compress=${COMPRESS_IMG} compress_level=${COMPRESS_LEVEL} resume=${RESUME} skip_kernel=${SKIP_KERNEL} skip_uboot=${SKIP_UBOOT} skip_mesh=${SKIP_MESH} skip_tailscale=${SKIP_TAILSCALE} permit_root_login=${PERMIT_ROOT_LOGIN} enable_wifi=${ENABLE_WIFI} enable_bluetooth=${ENABLE_BLUETOOTH} standalone=${STANDALONE} encrypt_root=${ENCRYPT_ROOT}"
    while read -r _dck _dcv; do _plan "${_dck}" "${_dcv}"; done < <(dc_plan_lines)
    exit 0
fi

# ── A standalone DESKTOP needs its login password (real builds only) ──────────
# Root is locked and there is no KEYS stick or SSO, so the --local-pass account is
# the only way in, and its first-boot random one-time password goes to a console
# that sits behind the graphical greeter. The Studio and the TUI refuse this
# before dispatch; this is the same refusal for the CLI/Makefile path. After
# --print-plan, so the plan channel (and matrix.tsv) still describe the config.
if ${STANDALONE} && ! ${NODE_ROLE} && [ -z "${LOCAL_PASSHASH}" ]; then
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
    mapfile -t STAGE4_PACKAGES < <(grep -v '^\s*#' "${SPECS_DIR}/portage/packages.list" | grep -v '^\s*$')
    # The DESKTOP role appends the desktop packages unconditionally (unlike
    # Frite's --desktop light|none there is no headless desktop variant); the
    # frontend node role takes the k8s node set instead (below).
    if ${NODE_ROLE}; then
        # Cluster NODE role: the SAME k8s node set the Raspberry Pi nodes install
        # (read from specs-rpi5, not copied), and no desktop.
        _rsp_info "Cluster node role ${ROLE} — appending specs-rpi5/portage/packages-k8s.list (the Pi node set)"
        mapfile -t -O "${#STAGE4_PACKAGES[@]}" STAGE4_PACKAGES < <(
            grep -v '^\s*#' "${SCRIPT_DIR}/specs-rpi5/portage/packages-k8s.list" | grep -v '^\s*$')
        # ...plus the node host packages the Pi carries in its BASE list (nftables,
        # conntrack-tools, iproute2, ethtool, cryptsetup, lvm2, nvme-cli, the SELinux
        # container/virt policy, setools) — scripts/_node-role-lib.sh names the file.
        _rsp_info "Cluster node role ${ROLE} — appending ${NODE_ROLE_HOST_PACKAGES_LIST} (the node host packages)"
        mapfile -t -O "${#STAGE4_PACKAGES[@]}" STAGE4_PACKAGES < <(
            grep -v '^\s*#' "${SCRIPT_DIR}/${NODE_ROLE_HOST_PACKAGES_LIST}" | grep -v '^\s*$')
        # Tor v3 onion (hidden) service (DEFAULT-OFF optional service, #579): net-vpn/tor
        # is ADDED only when tor is selected, as on the Pi. It inherits USE=selinux from
        # the node make.conf, which pulls sec-policy/selinux-tor for hugmesh_tor.te.
        if _tor_node_selected; then
            STAGE4_PACKAGES+=("${TOR_NODE_PACKAGES[@]}")
            _rsp_info "OPTIONAL_SERVICES: tor selected — added ${TOR_NODE_PACKAGES[*]} to the node packages (v3 onion daemon; keypair off-git, minted first-boot)"
        fi
    else
    _rsp_info "Appending packages-desktop.list (the lean LXDE desktop set)"
    mapfile -t -O "${#STAGE4_PACKAGES[@]}" STAGE4_PACKAGES < <(
        grep -v '^\s*#' "${SPECS_DIR}/portage/packages-desktop.list" | grep -v '^\s*$')
    fi
    # LIVE *and* INSTALLER flavors: pull in sys-kernel/dracut so the builder can
    # generate a dmsquash-live initramfs (the bare kernel cannot mount
    # root=live:/rd.live.* — that is a dracut job). The INSTALLER medium is itself a
    # LIVE boot (it must come up so the operator can run install-orangepi4-lts.sh — see
    # install-orangepi4-lts.sh's own header), so it needs the same initramfs. dracut
    # stays out of the always-installed base set and is added here for both
    # bootable flavors.
    if ${BUILD_LIVE} || ${BUILD_INSTALLER}; then
        _rsp_info "Bootable flavor selected — appending packages-live.list (dracut for the live initramfs)"
        mapfile -t -O "${#STAGE4_PACKAGES[@]}" STAGE4_PACKAGES < <(
            grep -v '^\s*#' "${SPECS_DIR}/portage/packages-live.list" | grep -v '^\s*$')
    fi
    if ${ENCRYPT_ROOT}; then
        # --encrypt-root: cryptsetup is what install-orangepi4-lts.sh runs (luksFormat/
        # open/close) on the TARGET hardware at install time — needed in the
        # installed stage4 payload itself, not just the build host. dracut (for the
        # disk-boot initramfs that unlocks the LUKS root) is already pulled in
        # above via packages-live.list whenever BUILD_INSTALLER is true, which
        # --encrypt-root forces on below.
        _rsp_info "--encrypt-root selected — appending sys-fs/cryptsetup"
        STAGE4_PACKAGES+=("sys-fs/cryptsetup")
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
[ -d "${SPECS_DIR}" ]    || { err "Orange Pi 4 LTS specs directory not found: ${SPECS_DIR}"; exit 1; }
[ -d "${SHARED_SPECS}" ] || { err "Shared specs directory not found: ${SHARED_SPECS}"; exit 1; }
info "Orange Pi 4 LTS specs: ${SPECS_DIR}"
info "Shared specs:      ${SHARED_SPECS}"
for tool in "${CROSS_TARGET}-gcc" "${CROSS_TARGET}-strip" curl tar file; do
    command -v "${tool}" &>/dev/null || { err "${tool} not found in PATH."; exit 1; }
done

# ── Cross-dracut (--encrypt-root) fail-FAST preflight ───────────────
# An --encrypt-root Orange Pi 4 LTS installer needs an arm64 disk-boot initramfs,
# generated by chrooting into the target sysroot under qemu-aarch64. Detect a
# usable qemu-aarch64 NOW rather than after the multi-hour @stage4/kernel build.
# Runs only on a real build (after --print-plan), so matrix.tsv stays
# byte-identical. The post-build refusal remains the fail-SAFE backstop.
if ${ENCRYPT_ROOT} && ${BUILD_INSTALLER} && { ! ${SKIP_KERNEL} || ${IMAGE_ONLY}; }; then
    dracut_cross_register_qemu || true
    if ! dracut_cross_preflight_ok; then
        err "--encrypt-root on ${BRAND}-${OPI4LTS_BOARD}-${ROLE} (if this build came from a multi-image mesh worklist, THIS node image is the affected one) needs the arm64 disk-boot initramfs, but no usable cross-dracut strategy is available: ${DRACUT_CROSS_BINFMT_NODE} is not registered and/or $(dracut_cross_qemu_interp) is missing/not executable."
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
    # a file literally named /usr/share/locale/<lang>/LC_MESSAGES/.mo; collision-
    # protect refuses the WHOLE merge, so gettext, sed and util-linux fail, and as
    # BDEPENDs of nearly everything they warn-skip every atom after them (a
    # 2026-08-14 rpi5/pki run burned ~2h before the requested-atom gate fired).
    #
    # MUST be seeded HOST-side: these are BDEPENDs portage merges to "/", so the
    # collision lands on the BUILD CONTAINER's root, not the target sysroot — a
    # mask in specs-orangepi4-lts/portage/make.conf.tmpl renders to
    # ${SYSROOT}/etc/portage/make.conf does not help HERE (that file masks the TARGET root, which is
    # masked separately; see its own INSTALL_MASK line). Masking only the
    # empty-basename catalogs keeps real ones (NetworkManager.mo etc.) intact.
    # Full incident writeup: the same-marked block in build-rpi5-stage4.sh.
    # Idempotent: the marker makes a re-run a no-op on a reused make.conf.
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

# Host SELinux policy build tools (same rationale as the Frite/Pi5 builders:
# selinux-base src_compile uses the HOST checkpolicy/semodule_package; cross
# copies can't run).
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
        emerge --noreplace --quiet "${HOST_POLICY_TOOLS[@]}" \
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
# The LIVE/INSTALLER images need a squasher (mksquashfs, or tar2sqfs from
# squashfs-tools-ng) + xorriso to wrap the squashfs ISO.
# NATIVE HOST-TOOL PREFLIGHT: in the builder container this keeps TODAY'S
# behavior verbatim (warn now, skip the image later — both tools were measured
# present in hugmesh-builder:latest, so the hard path is unreachable during
# fleet builds). On a real host, warning up front and then silently skipping a
# requested image hours later is dishonest — fail fast with the exact emerge.
# xorriso is asymmetric and the preflight must not flatten that: --flavor installer
# hard-errors later without it ("cannot build the INSTALLER ISO"), so failing fast
# is strictly better; a LIVE-only build instead leaves a supported LIVE TREE it
# reports as "(tree; no xorriso to wrap an ISO)", so that site is --soft. Failing
# fast there would turn a build that SUCCEEDS today into exit 1.
if ${BUILD_INSTALLER}; then
    hostguard_require_host_tools "the installer ISO (--flavor installer)" "dev-libs/libisoburn" \
            -- xorriso \
        || warn "missing xorriso — the installer image step will warn + skip"
elif ${BUILD_LIVE}; then
    hostguard_require_host_tools "the LIVE ISO" "dev-libs/libisoburn" --soft \
            --hint "Without it the LIVE medium is left as an unwrapped tree." \
            -- xorriso \
        || warn "missing xorriso — the LIVE image will be left as a tree"
fi
# The squasher is NOT soft: without it the live rootfs cannot be built at all
# (installer hard-errors; LIVE dies mid-squash), so the artifact is genuinely lost.
if ${BUILD_LIVE} || ${BUILD_INSTALLER}; then
    hostguard_require_host_tools "the live/installer image" \
            "sys-fs/squashfs-tools" \
            --hint "Or emerge sys-fs/squashfs-tools-ng instead (its tar2sqfs also works)." \
            -- "mksquashfs|tar2sqfs" \
        || warn "missing mksquashfs AND tar2sqfs — the live/installer image step will warn + skip"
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
exec > >(tee -a "${LOG_FILE}" "${IMAGE_LOG_FILE}") 2>&1
info "Logging to ${LOG_FILE} (session-shared) + ${IMAGE_LOG_FILE} (this image)"
# Run banner: the shared log interleaves runs (append) and a RESTART appends to
# the per-image log too — keep every chunk attributable to its run.
echo "==== ${BUILD_SUBDIR#wl-} (${BUILD_SUBDIR}) start ${BUILD_TS} brand=${BRAND} role=${ROLE} env=${ENV} ===="

banner "Fetching stage3 seed (arm64)"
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
# ONE sysroot per board serves EVERY role (desktop, pki, backend, frontend,
# omnibus share ${BUILD_SUBDIR} unless --build-subdir says otherwise), and every
# runlevel link and baked file below is only ever ADDED. So a sysroot that last
# built another role would leak it into this image: a desktop built after pki kept
# kubelet, containerd and headscale linked; a node built after the desktop kept the
# display manager (skeptic, 2026-10-22). The role a sysroot was built for is
# recorded next to it; a run that REUSES the tree (--resume, --image-only) must be
# for the same role, and a fresh run wipes a populated tree first (as the Raspberry
# Pi and x86 builders already do), which also removes stale .so symlinks.
SYSROOT_ROLE_MARK="${SYSROOT%/*}/sysroot.role"     # next to the tree: ${BUILD_ROOT}/sysroot.role
if ${NODE_ROLE:-false}; then SYSROOT_ROLE="node:${ROLE}"; else SYSROOT_ROLE="desktop"; fi
if [ -f "${SYSROOT}/etc/gentoo-release" ] && { ${RESUME} || ${IMAGE_ONLY:-false}; }; then
    _prev_sysroot_role="$(cat "${SYSROOT_ROLE_MARK}" 2>/dev/null || true)"
    if [ -z "${_prev_sysroot_role}" ]; then
        warn "Sysroot ${SYSROOT} has no role record (built before roles were recorded); reusing it as ${SYSROOT_ROLE}. If it was built for another role, rebuild WITHOUT --resume/--image-only."
    elif [ "${_prev_sysroot_role}" != "${SYSROOT_ROLE}" ]; then
        err "Sysroot ${SYSROOT} was built for ${_prev_sysroot_role}, and this run is ${SYSROOT_ROLE}."
        err "Reusing it (--resume / --image-only) would carry that role's services and files into this image."
        err "Rebuild WITHOUT --resume/--image-only (the tree is wiped and rebuilt), or pass --build-subdir to keep a separate tree per role."
        exit 1
    fi
fi
if [ -f "${SYSROOT}/etc/gentoo-release" ] && ${RESUME}; then
    # A ROOT build may only reuse a build system that is still root's: the live and
    # installer squashfs are made from the sysroot (mksquashfs without -all-root, or
    # a `tar --numeric-owner` pipe), which keeps its owners,
    # so a tree that a finished `make` run had handed to the invoking user would
    # bake that user into the image — on x86 such an image booted with sshd and
    # tor refusing to start (#659). A non-root build owns its sysroot by design
    # (the stage3 is extracted with --no-same-owner below) and is exempt. Checked
    # here, before any write to the tree. A run WITHOUT --resume wipes the tree
    # first, so that is the remedy.
    if [ "$(id -u)" -eq 0 ]; then
        hmr_owner_gate "${SYSROOT}" "rebuild WITHOUT --resume as root (that wipes ${SYSROOT} and extracts a fresh stage3)" || exit 1
    fi
    info "Sysroot already populated and --resume set, skipping extraction"
else
    # A fresh run over an ALREADY-POPULATED sysroot starts CLEAN (see above).
    # --image-only keeps the tree: it skips the package phases and only assembles
    # the image from what is there.
    if [ -f "${SYSROOT}/etc/gentoo-release" ] && ! ${IMAGE_ONLY:-false}; then
        warn "Sysroot already populated and NOT --resume: wiping it for a clean stage3 extract (it may hold another role's services, and stale .so symlinks)"
        rm -rf "${SYSROOT:?}"
        mkdir -p "${SYSROOT}"
    fi
    TAR_X=(--exclude='./dev/*')
    [ "$(id -u)" -ne 0 ] && TAR_X+=(--no-same-owner)
    tar -C "${SYSROOT}" --xattrs-include='*.*' "${TAR_X[@]}" -xpf "${STAGE3_LOCAL}" 2>/dev/null || \
    tar -C "${SYSROOT}" "${TAR_X[@]}" -xpf "${STAGE3_LOCAL}"
    mkdir -p "${SYSROOT}/dev"
    info "Extracted into ${SYSROOT} (device nodes skipped; devtmpfs at boot)"
fi
printf '%s\n' "${SYSROOT_ROLE}" > "${SYSROOT_ROLE_MARK}"

banner "Installing spec files into sysroot (hardened profile)"
mkdir -p "${SYSROOT}/etc/portage/"{package.use,package.accept_keywords,package.mask,profile,env,package.env,repos.conf}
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
# package.provided: skip Rust-based packages that can't cross-compile to aarch64
# without the aarch64-unknown-linux-gnu stdlib target (absent from system rust).
[ -f "${SPECS_DIR}/portage/profile/package.provided" ] && \
    cp "${SPECS_DIR}/portage/profile/package.provided" "${SYSROOT}/etc/portage/profile/package.provided"
pcs_sync_dir "${SPECS_DIR}/portage/package.accept_keywords" "${SYSROOT}/etc/portage/package.accept_keywords"
pcs_sync_dir "${SPECS_DIR}/portage/package.use" "${SYSROOT}/etc/portage/package.use"
# Cluster NODE role: lay the Pi node package.use files over the board's own
# (containerd/runc selinux+seccomp, iptables nftables, nftables json+xtables, the
# SELinux python bindings). Read from specs-rpi5, not copied into this tree; a later
# desktop build's pcs_sync_dir above prunes them again (not in the board's specs).
if ${NODE_ROLE}; then
    for _pu in ${NODE_ROLE_PI_PACKAGE_USE}; do
        cp "${SCRIPT_DIR}/specs-rpi5/portage/package.use/${_pu}" \
            "${SYSROOT}/etc/portage/package.use/hugmesh-node-${_pu}"
    done
    unset _pu
fi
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
cp "${SPECS_DIR}/portage/env/"*.conf               "${SYSROOT}/etc/portage/env/" 2>/dev/null || true
cp -R "${SPECS_DIR}/portage/env/gnome-base" "${SYSROOT}/etc/portage/env/" 2>/dev/null || true
render_template "${SPECS_DIR}/portage/make.conf.tmpl" "${SYSROOT}/etc/portage/make.conf"
# Cluster NODE role: the board make.conf is the DESKTOP's (USE X gtk alsa ...). A
# node takes the Pi node USE instead: no X/gtk/alsa, plus the container flags
# (specs-rpi5/portage/make.conf.tmpl renders @@CLIENT_USE@@ to nothing on a node and
# always sets "cgroup cgroup2 seccomp selinux containers netlink"). make.conf is
# shell-sourced, so this appended line wins.
if ${NODE_ROLE}; then
    {
        echo ''
        echo '# hugmesh cluster NODE role: the Pi node USE (no desktop stack, container flags)'
        echo "USE=\"\${USE} ${NODE_ROLE_MAKE_CONF_USE}\""
    } >> "${SYSROOT}/etc/portage/make.conf"
fi
# Derive PYTHON_TARGETS/PYTHON_SINGLE_TARGET from the seed's own installed
# interpreter set (superset invariant — never a frozen literal). Fails the
# build rather than guessing. Analysis: docs/PYTHON-TARGETS-SEED-DRIFT.md.
# The Studio Desktop step's portage overlay: AFTER the last pcs_sync_dir of
# package.use / package.accept_keywords (they prune unknown files).
dc_apply_portage_overlay "${SYSROOT}" "build-orangepi4-lts"
pt_apply_seed_targets "${SYSROOT}" "build-orangepi4-lts" \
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

# LUKS2 root (--encrypt-root): persist crypt-module support into any FUTURE
# dracut regeneration on the installed system (e.g. a post-install kernel
# rebuild), not just the disk-boot initramfs this build generates directly.
if ${ENCRYPT_ROOT}; then
    mkdir -p "${SYSROOT}/etc/dracut.conf.d"
    cp "${SPECS_DIR}/etc/dracut.conf.d/60-hugmesh-crypt.conf" "${SYSROOT}/etc/dracut.conf.d/"
fi

# ── Shared (arch-agnostic) mesh + provisioning + sshd — the SAME plumbing the
# Frite/Pi5/x86 client images use, so this board joins the SAME mesh with the
# SAME key-only SSH + device-license posture. ────────────────────────
mkdir -p "${SYSROOT}/etc/init.d"
# Losing the network for a moment must not stop the services that need it (see the file).
install -Dm0755 "${SHARED_SPECS}/etc/NetworkManager/dispatcher.d/10-openrc-status" \
    "${SYSROOT}/etc/NetworkManager/dispatcher.d/10-openrc-status"
for svc in growroot headscale tailscaled keys-provision; do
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
# Layer-A: bake the BOOTSTRAP policy AS the initial policy.hujson (NO any-to-any
# :22 hole; KEEPS the k8s CIDR data-plane rule). First verified Layer-A sync
# re-renders it from policy.hujson.tmpl. (See build-x86-host-stage4.sh rationale.)
cp "${SHARED_SPECS}/etc/headscale/policy.bootstrap.hujson" "${SYSROOT}/etc/headscale/policy.hujson"

mkdir -p "${SYSROOT}/usr/sbin" "${SYSROOT}/var/lib/keys-provision"
cp "${SHARED_SPECS}/etc/keys-provision/provision.sh" "${SYSROOT}/usr/sbin/keys-provision"
chmod +x "${SYSROOT}/usr/sbin/keys-provision"

# Hardened, key-only sshd (NO broad SSH access; PermitRootLogin prohibit-password,
# PasswordAuthentication no). The device-license registry is enforced via the
# per-node principals provisioned from the KEYS USB by keys-provision.
mkdir -p "${SYSROOT}/etc/ssh/sshd_config.d"
cp "${SHARED_SPECS}/etc/ssh/sshd_config.d/hardened.conf" "${SYSROOT}/etc/ssh/sshd_config.d/hardened.conf"

# ── Layer-B device-license-registry sshd enforcement (ADMIN/mesh-extension) ─────
# Same INERT-on-core plumbing the Frite/Pi5/x86 images bake: provision_device_registry()
# ACTIVATES it only when owner_type=ADMIN, so a SUPERADMIN/core node keeps the #66
# owner-key path. Enforcement conf + break-glass + cron are STAGED under
# /etc/hugmesh/registry (installed on ADMIN nodes only; the conf gate-flips on
# the first verified sync).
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
# Bake the OpenRC service + the split-tunnel runner into every node image; INERT
# until enabled (not linked into a runlevel here; no active.conf => runner no-op).
cp "${SHARED_SPECS}/etc/init.d/hugmesh-egress-vpn" "${SYSROOT}/etc/init.d/hugmesh-egress-vpn"
chmod +x "${SYSROOT}/etc/init.d/hugmesh-egress-vpn"
cp "${SHARED_SPECS}/usr/sbin/hugmesh-vpn-runner"   "${SYSROOT}/usr/sbin/hugmesh-vpn-runner"
chmod +x "${SYSROOT}/usr/sbin/hugmesh-vpn-runner"
cp "${SHARED_SPECS}/usr/sbin/hugmesh-vpn-mark"     "${SYSROOT}/usr/sbin/hugmesh-vpn-mark"
chmod +x "${SYSROOT}/usr/sbin/hugmesh-vpn-mark"
mkdir -p "${SYSROOT}/etc/hugmesh/vpn"; chmod 0700 "${SYSROOT}/etc/hugmesh/vpn"

# ── Egress-VPN reconcile bridge (signed per-node export consumer) — DEFAULT-OFF ─
# Bake the reconcile agent + verify lib + OpenRC service; INERT until enabled
# (REUSES the baked registry-pub.ed25519; the cron is staged for the gate).
cp "${SHARED_SPECS}/usr/sbin/hugmesh-vpn-reconcile" "${SYSROOT}/usr/sbin/hugmesh-vpn-reconcile"
chmod +x "${SYSROOT}/usr/sbin/hugmesh-vpn-reconcile"
cp "${SHARED_SPECS}/usr/lib/hugmesh/vpn-verify.sh" "${SYSROOT}/usr/lib/hugmesh/vpn-verify.sh"
cp "${SHARED_SPECS}/etc/init.d/hugmesh-vpn-reconcile" "${SYSROOT}/etc/init.d/hugmesh-vpn-reconcile"
chmod +x "${SYSROOT}/etc/init.d/hugmesh-vpn-reconcile"
cp "${SHARED_SPECS}/etc/cron.d/hugmesh-vpn-reconcile" "${SYSROOT}/etc/hugmesh/registry/cron-vpn-reconcile"

# ── Opt-in host-binary auto-update (binpkg deltas from the binhost) ─────────────
# The SAME poller the Frite/Pi5/x86 images bake: keeps a client device's binaries
# fresh from the tailnet binhost over the VPN. provision_update() bakes the
# /etc/cron.d cadence timer + the boot oneshot is linked into the default
# runlevel below, but the poller is DEFAULT-OFF / INERT: it does NOTHING until
# a superadmin opts in by setting enabled:true in the
# hugmesh-update-policy ConfigMap (fail-safe-to-OFF — an absent/unreachable
# policy means NO pull). cronie + OpenRC (not systemd).
mkdir -p "${SYSROOT}/usr/local/sbin"
cp "${SHARED_SPECS}/usr/local/sbin/hugmesh-update"     "${SYSROOT}/usr/local/sbin/hugmesh-update"
chmod +x "${SYSROOT}/usr/local/sbin/hugmesh-update"
cp "${SHARED_SPECS}/etc/init.d/hugmesh-update"         "${SYSROOT}/etc/init.d/hugmesh-update"
chmod +x "${SYSROOT}/etc/init.d/hugmesh-update"
# ── Domain-registry -> brand-repo bridge (#4) — DEFAULT-OFF, baked-but-INERT ─────
# Bake the reconcile agent + its verify lib (domain-verify.sh) + the OpenRC service
# + the two generators for PARITY with the Frite/Pi5/x86 host images. This
# platform is a single-board appliance, NOT a k8s cluster node (it bakes no
# cluster GitOps tree) and has no _opt_selected gate, so — exactly like the
# egress-VPN reconcile above — the agent is NEVER linked into a runlevel here
# (inert-by-omission). REUSES the baked registry-pub.ed25519 (never re-bake).
# Even if hand-enabled it fail-closes without a real key + transport, and with
# no cluster there is nothing to drive.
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

# Node role + domain + env markers (read by keys-provision / first-boot).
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
echo "orangepi4-lts:${OPI4LTS_BOARD}" > "${SYSROOT}/etc/hugmesh/board"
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
    # password (mirrors build-x86-host-stage4.sh / build-frite-stage4.sh).
    echo "true" > "${SYSROOT}/etc/hugmesh/standalone"
    info "Standalone desktop: local user '${DEFAULT_USER}', no mesh."
fi
if ${NODE_ROLE}; then
    # Cluster NODE role: the k8s configuration + init scripts, the etcd/PostgreSQL
    # backup engine (hugmesh-backup, as on the Pi), the cluster GitOps
    # tree with the Pi's env / firewall / optional-service / backing-service gates
    # (scripts/_node-role-lib.sh), and omnibus's RAM floor marker.
    node_role_bake_k8s_payload "${SYSROOT}" "${SHARED_SPECS}"
    node_role_bake_backup_engine "${SYSROOT}" "${SHARED_SPECS}"
    node_role_bake_cluster_tree "${SYSROOT}" "${SHARED_SPECS}"
    # The Tor onion agents, INERT until the tor runlevel block links them (#579).
    bake_tor_node_agent "${SYSROOT}" "${SHARED_SPECS}" \
        || { err "Tor onion agent bake failed (see above)"; exit 1; }
    info "Installed cluster GitOps payload (role=${ROLE})"
    if [ "${ROLE}" = "omnibus" ]; then
        node_role_bake_min_ram "${SYSROOT}" "${ROLE}"
    fi
fi
# On a node role this is the Raspberry Pi builder's rebrand_sysroot (loaded by
# node_role_load_pi_functions), which also rewrites the baked cluster tree.
rebrand_sysroot
if ${NODE_ROLE}; then
    apply_idp_external
    # #266: the own-Casdoor domains of --domain-idp become the baked casdoor-domains
    # ApplicationSet elements (AFTER rebrand_sysroot, so nothing rewrites them).
    domain_idp_render_appset "${SYSROOT}/var/lib/hugmesh/cluster" "${BRAND}"
    # #1587: each domain's --domain-favicon becomes the admin-bff's icon seed (also AFTER
    # rebrand_sysroot: nothing may rewrite the encoded bytes).
    domain_favicon_render "${SYSROOT}/var/lib/hugmesh/cluster"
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
    bake_vault_conf
fi

# First-boot finaliser (shared template) + radio hardening.
# Rendered UNCONDITIONALLY (like the frite/rpi5/x86 siblings): the finaliser is
# what wires up first-boot provisioning, so a missing template is a hard error
# rather than a silently-skipped image that never finalises.
mkdir -p "${SYSROOT}/etc/local.d"
[ -f "${SHARED_SPECS}/etc/local.d/01-firstboot.start.tmpl" ] || {
    err "missing first-boot finaliser template: ${SHARED_SPECS}/etc/local.d/01-firstboot.start.tmpl"; exit 1; }
render_template "${SHARED_SPECS}/etc/local.d/01-firstboot.start.tmpl" "${SYSROOT}/etc/local.d/01-firstboot.start"
chmod +x "${SYSROOT}/etc/local.d/01-firstboot.start"
# Root-only: the finaliser carries the crypt(3) hash of --local-pass, and a
# world-readable copy in the image (and on the live ISO) is an offline-crack target.
chmod go-rwx "${SYSROOT}/etc/local.d/01-firstboot.start"
harden_radios "${SYSROOT}"

# Root SSH login DISABLED by default (hardened). Authoritative sshd drop-in (00- prefix
# => sshd takes the FIRST PermitRootLogin) from PERMIT_ROOT_LOGIN (no | prohibit-password |
# yes; default no). hardened.conf 'PermitRootLogin no' stays a fail-safe backstop; the
# non-root KEYS admin user is the entry point, so this never bricks a node.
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

# OpenRC service links — mesh + provisioning everywhere; the desktop session is
# ALWAYS started by the display manager (lightdm) — this platform has ONE
# role, so (unlike Frite's --desktop light|none) the desktop wiring below is
# unconditional.
mkdir -p "${SYSROOT}/etc/runlevels/default"
DEFAULT_SVCS=(sshd NetworkManager cronie haveged growroot keys-provision local chronyd)
# Opt-in host-binary auto-update: link the boot oneshot into the default runlevel
# UNCONDITIONALLY (every client image) as PLUMBING. The cadence cron is baked by
# provision_update() at first boot, but the poller is DEFAULT-OFF — inert until a
# superadmin sets enabled:true in the hugmesh-update-policy ConfigMap.
DEFAULT_SVCS+=(hugmesh-update)
# headscale on this node is a CLIENT of the fleet control server (it does NOT host
# the control plane — that lives on the pki node), so we do NOT add headscale to
# the default runlevel here; only the tailscale CLIENT runs.
if ! ${SKIP_MESH} && ! ${SKIP_TAILSCALE}; then
    DEFAULT_SVCS+=(tailscaled)
fi
# lightdm + its greeter + a modern X session need a running system bus (dbus)
# and a seat/login manager (elogind), plus the display-manager OpenRC service.
# Without dbus+elogind the greeter/session bring-up is unreliable.
# Tor v3 onion (hidden) service (#579): when _tor_node_selected (tor selected on a
# cluster-node role; net-vpn/tor is added to the package set then), link BOTH
# TOR_NODE_SERVICES (the DISTRO tor service + hugmesh-tor-reconcile) and place the
# staged cron, exactly as build-rpi5-stage4.sh does. Unselected => neither linked,
# no cron, no net-vpn/tor.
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
if ${NODE_ROLE}; then
    # Cluster NODE role: auditd + the Pi node services (firewall reconcile,
    # coturn firewall, go-live reconcile, containerd, kubelet) and, on the
    # roles that host the mesh control server (pki / omnibus), headscale.
    DEFAULT_SVCS+=(auditd ${NODE_ROLE_RUNLEVEL_SVCS})
    if node_role_runs_headscale "${ROLE}"; then
        DEFAULT_SVCS+=(headscale)
    fi
else
DEFAULT_SVCS+=(dbus elogind display-manager)
# gui-libs/display-manager-init's /etc/init.d/display-manager reads this conf to
# decide WHICH DM to launch; lightdm ships no OpenRC service of its own. Without
# it the service falls back to xdm and the image boots to a bare console / wrong
# greeter.
mkdir -p "${SYSROOT}/etc/conf.d"
echo 'DISPLAYMANAGER="lightdm"' > "${SYSROOT}/etc/conf.d/display-manager"
# Wire the greeter + default session explicitly: with only lightdm-gtk-greeter
# installed the stock greeter-session (example-gtk-gnome) is absent -> blank
# greeter (the EXACT bug RPi5's Phase 3 review caught — see build-rpi5-stage4.sh
# commit 06b352a). openbox is the light session. (CONFIG_PROTECT keeps this
# pre-emerge.) Written UNCONDITIONALLY (this platform has no headless variant).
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
dc_bake_desktop "${SYSROOT}" "build-orangepi4-lts" || { err "Desktop-step bake failed (see above)"; exit 1; }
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
for svc in "${DEFAULT_SVCS[@]}"; do
    ln -sf "/etc/init.d/${svc}" "${SYSROOT}/etc/runlevels/default/${svc}" 2>/dev/null || true
done
# A worker must never background-start the control server, even on a reused sysroot.
if ${NODE_ROLE} && ! node_role_runs_headscale "${ROLE}"; then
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
    # board's OWN BUILD_SUBDIR (snap-build-orangepi4-lts) — reuse is same-board only,
    # never across boards (different -mcpu ⇒ SIGILL). --binpkg-respect-use=y
    # rejects a binpkg whose recorded USE ≠ the current config (rebuilds it).
}

# Don't cross-rebuild the toolchain (fails under crossdev). Same as the Frite/Pi5 build.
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
# packages under the right group. This builder produces CLIENT images only (it
# has no node-role axis — -r/--role is a marker-only escape hatch): they are
# mesh-affiliated by default and standalone with --standalone (which flips
# SKIP_MESH/SKIP_TAILSCALE, see the STANDALONE posture block above). The posture
# only changes which atoms resolve_stage4_packages() returns and whether the
# LATER Phase 2.5 mesh-VPN step runs — never WHICH emerge invocations exist —
# so this one banner set covers the platform's mesh AND standalone builds alike.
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
# The package set is MANDATORY: an empty list means the grep/specs path is broken
# and we would emerge nothing and emit a payload-less stage4.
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

# ── Post-emerge payload assert (mirrors the x86 "stage4 payload incomplete"
# guard) ──────────────────────────────────────────────────────────────────
# The @system/packages.list emerges above are warn-only (--keep-going + the
# per-package retry), so a broken package set would otherwise silently produce a
# HOLLOW stage4. Assert the role-defining binaries actually landed in the sysroot
# and fail LOUDLY listing any that are missing. CROSS-COMPILE: these are aarch64
# target binaries, so we use FILE-EXISTENCE checks across the usual bindirs (NOT
# `command -v`, which would test the host).
have_in_sysroot() {
    # $1 = binary basename; true if it exists in any of the target's bindirs.
    local b="$1" d
    for d in usr/bin usr/sbin bin sbin usr/local/bin usr/local/sbin; do
        [ -e "${SYSROOT}/${d}/${b}" ] && return 0
    done
    return 1
}
# opi_assert_stage4_payload — the post-emerge payload assert as ONE function, so
# tests/scripts/test-role-key-spelling.sh (section E) extracts and RUNS it against
# scratch roots instead of re-typing its steps. The desktop arm is the original
# assert, unchanged. A cluster NODE role installs no desktop (packages-desktop.list
# is skipped), so it asserts the k8s node floor instead (scripts/_node-role-lib.sh
# NODE_ROLE_REQUIRED_BINS: the Pi node floor plus nft, without which
# hugmesh-firewall-reconcile exits 0 and the release-state backstop fails open).
opi_assert_stage4_payload() {
    local _b
    local payload_missing=""
    if ${NODE_ROLE}; then
        # shellcheck disable=SC2206  # word-split on purpose: a space-separated list
        REQUIRED_BINS=(NetworkManager nmcli sshd nano ${NODE_ROLE_REQUIRED_BINS})
    else
        # Base payload: networking + login + base utils + the desktop stack.
        REQUIRED_BINS=(NetworkManager nmcli sshd nano Xorg openbox lxsession pcmanfm lightdm)
    fi
    # Bootable flavors (LIVE or INSTALLER): dracut must be present to GENERATE the
    # dmsquash-live initramfs that both media boot from.
    if ${BUILD_LIVE} || ${BUILD_INSTALLER}; then
        REQUIRED_BINS+=(dracut)
    fi
    # LUKS2 root (--encrypt-root): cryptsetup must be present in the LIVE environment
    # for install-orangepi4-lts.sh's ENCRYPT branch to format/open the encrypted root.
    if ${ENCRYPT_ROOT}; then
        REQUIRED_BINS+=(cryptsetup)
    fi
    for _b in "${REQUIRED_BINS[@]}"; do
        have_in_sysroot "${_b}" || payload_missing="${payload_missing} ${_b}"
    done
    if [ -n "${payload_missing}" ]; then
        err "stage4 payload incomplete — missing role-defining binaries in ${SYSROOT}:${payload_missing}"
        if ${NODE_ROLE}; then
            err "       the packages.list/node package emerge did not complete; review the emerge output above."
        else
            err "       the packages.list/packages-desktop.list emerge did not complete; review the emerge output above."
        fi
        exit 1
    fi
    # display-manager OpenRC service: the DESKTOP enables it in the runlevel, so the
    # init script (from gui-libs/display-manager-init) MUST exist or the image boots
    # to a console with a dead service link. A node links no display manager.
    if ! ${NODE_ROLE} && [ ! -e "${SYSROOT}/etc/init.d/display-manager" ]; then
        err "The 'display-manager' service is enabled in the runlevel but ${SYSROOT}/etc/init.d/display-manager is missing"
        err "       (gui-libs/display-manager-init did not emerge) — the desktop would boot to a console. Aborting."
        exit 1
    fi
    # Greeter SSO stack: x11-misc/lightdm's own /etc/pam.d/lightdm must have been
    # parked by CONFIG_PROTECT, not swapped in (scripts/_desktop-sso-lib.sh).
    if ! ${NODE_ROLE}; then
        desktop_sso_verify "${SYSROOT}" || { err "greeter SSO stack did not survive the payload emerge — refusing to ship a greeter with no SSO path"; exit 1; }
    fi
    info "stage4 payload assert OK (${#REQUIRED_BINS[@]} role binaries present)."
}
opi_assert_stage4_payload

# ── REQUESTED-ATOM COMPLETENESS GATE (scripts/_payload-gate-lib.sh) ───────────
# The binary assert above only covers a HANDFUL of role-defining commands, so a
# package that fails under --keep-going ships a SILENTLY DEGRADED image that
# still looks like a clean build (the class that shipped firewalld-less rpi5
# images in session 20260719-103006-a775c2 — see the lib header). Every atom we
# asked for must be in the TARGET sysroot's vdb — cross_emerge() merges with
# ROOT="${SYSROOT}", so that is the vdb the gate queries (never the host's).
# The kernel tier (sys-kernel/gentoo-sources) fails the build even under
# --allow-missing-packages: without it Phase 3 warn-skipped and this builder
# exited 0 with an UNBOOTABLE kernel-less artifact (the LIVE flavor silently
# skipped, only the stage4 tarball emitted). Fail HERE, before the mesh fetch
# and the multi-minute kernel phase, while the emerge output is still on
# screen. --skip-kernel is the only sanctioned kernel opt-out.
_kernel_gate_atom="sys-kernel/gentoo-sources"
${SKIP_KERNEL} && _kernel_gate_atom=""
requested_atom_gate "${SYSROOT}" "${BUILD_ROOT}" "build-orangepi4-lts" \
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

# ── 7. Install mesh VPN (headscale + tailscale) — same as Frite/Pi5 ─────
if ${SKIP_MESH}; then
    banner "SKIPPED mesh VPN (--skip-mesh)"
else
    banner "Installing mesh VPN (headscale + tailscale, arm64)"
    # Pinned versions + publisher checksum verification (headscale checksums.txt /
    # tailscale <tgz>.sha256): ABORT on any sha256 mismatch so a tampered binary
    # cannot reach the mesh runlevel. file(1) ELF-arch check kept as defense-in-depth.
    HS_REL="https://github.com/juanfont/headscale/releases/download/v${HEADSCALE_VERSION}"
    HS_URL="${HS_REL}/headscale_${HEADSCALE_VERSION}_linux_arm64"
    HS_BIN="${SYSROOT}/usr/bin/headscale"
    # Fetch failure is FATAL (mirrors x86/frite/rpi5): the image bakes mesh plumbing
    # and this is the only place the binary is staged — a network blip must NOT
    # silently ship a mesh-less image. Opt out explicitly with --skip-mesh.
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
        # Fetch failure is FATAL: tailscaled is enabled in the default runlevel, so a
        # missing binary = a dead service on a mesh-less node. Opt out with
        # --skip-tailscale (or --skip-mesh).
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
        # Both binaries MUST be aarch64 (mirrors x86/frite/rpi5) — only after this is
        # the tailscaled runlevel link backed by a real, correct-arch binary.
        file "${SYSROOT}/usr/bin/tailscale"   | grep -q 'ELF.*aarch64' || { err "tailscale binary is NOT aarch64 (wrong/corrupt download) — refusing to ship it."; exit 1; }
        file "${SYSROOT}/usr/sbin/tailscaled" | grep -q 'ELF.*aarch64' || { err "tailscaled binary is NOT aarch64 (wrong/corrupt download) — refusing to ship it."; exit 1; }
        info "tailscale installed + sha256-verified: /usr/bin/tailscale, /usr/sbin/tailscaled"
    fi
fi

fi  # IMAGE_ONLY skip of Phase 1+2

# ── 8. Cross-compile the kernel (mainline; ship the Rockchip DTB) ──
# OPI4LTS_KVER is captured here (from `make kernelrelease`) so Phase 4 can point
# dracut --kver at the EXACT module tree this build installs under
# ${SYSROOT}/lib/modules/. Empty if the kernel is skipped/unbuilt.
OPI4LTS_KVER=""
if ${SKIP_KERNEL}; then
    banner "SKIPPED kernel (--skip-kernel)"
else
    banner "Building hardened kernel (cross-compiled)"
    KERNEL_SRC=$(find "${SYSROOT}/usr/src/" -maxdepth 1 -name 'linux-*' -type d 2>/dev/null | sort -V | tail -1)
    if [ -z "${KERNEL_SRC}" ]; then
        # No source tree despite the completeness gate proving gentoo-sources is
        # in the vdb (or the gate being bypassed). ONE legitimate shape: a
        # --resume onto a sysroot whose clean phase already removed /usr/src/*
        # but whose /boot still carries the previously-built kernel — reuse it.
        # Anything else used to warn-skip here and exit 0 with an UNBOOTABLE
        # kernel-less artifact (LIVE silently skipped, stage4-only output).
        if [ -f "${SYSROOT}/boot/${OPI4LTS_KERNEL_IMG}" ]; then
            warn "No kernel source tree under ${SYSROOT}/usr/src — but a previously-built kernel"
            warn "exists at /boot/${OPI4LTS_KERNEL_IMG} (cleaned --resume sysroot); reusing it."
        else
            err "No kernel source tree under ${SYSROOT}/usr/src AND no previously-built kernel at"
            err "${SYSROOT}/boot/${OPI4LTS_KERNEL_IMG} — nothing to boot; refusing to continue toward"
            err "a kernel-less artifact. (sys-kernel/gentoo-sources must merge, or pass"
            err "--skip-kernel to a sysroot that already carries a kernel.)"
            exit 1
        fi
    else
        info "Building kernel from ${KERNEL_SRC} (defconfig: ${OPI4LTS_DEFCONFIG}, CPU: ${OPI4LTS_CPU})"
        pushd "${KERNEL_SRC}" >/dev/null
        make ARCH=arm64 CROSS_COMPILE="${CROSS_TARGET}-" "${OPI4LTS_DEFCONFIG}"
        # merge_config.sh properly handles Kconfig dependency resolution when
        # adding options absent from the base defconfig (unlike scripts/config +
        # olddefconfig which silently drops symbols whose selections/selects
        # haven't been evaluated yet in the defconfig ordering).
        ARCH=arm64 CROSS_COMPILE="${CROSS_TARGET}-" \
            bash scripts/kconfig/merge_config.sh -m .config "${SPECS_DIR}/kernel/hardened-desktop.config"
        # Touchpads/Logitech/UVC cameras/Wi-Fi/Bluetooth defaults + --extra-drivers, generated from
        # scripts/_extra-drivers-lib.sh (one list for every ARM desktop board).
        if ${ROLE_CLIENT}; then
            _xd_frag="${BUILD_ROOT:-/tmp}/desktop-hw.kconfig"
            { xd_default_fragment kconfig; xd_kernel_fragment kconfig "${EXTRA_DRIVERS}"; } > "${_xd_frag}"
            ARCH=arm64 CROSS_COMPILE="${CROSS_TARGET}-" \
                bash scripts/kconfig/merge_config.sh -m .config "${_xd_frag}"
        fi
        # Cluster NODE role: the shared container/k8s data-plane fragment on top.
        if ${NODE_ROLE}; then
            ARCH=arm64 CROSS_COMPILE="${CROSS_TARGET}-" \
                bash scripts/kconfig/merge_config.sh -m .config "${SCRIPT_DIR}/specs/kernel/k8s-node.config"
        fi
        make ARCH=arm64 CROSS_COMPILE="${CROSS_TARGET}-" olddefconfig
        # Refuse to ship a kernel that silently lost SELinux (fleet posture guard).
        for must in CONFIG_SECURITY_SELINUX CONFIG_SECURITY_SELINUX_BOOTPARAM CONFIG_SECURITY_SELINUX_DEVELOP; do
            grep -q "^${must}=y" .config || { err "SELinux kernel option ${must} not enabled after olddefconfig"; exit 1; }
        done
        if ${NODE_ROLE}; then
            # The Pi node guard's FULL symbol list (scripts/_node-role-lib.sh
            # NODE_ROLE_KERNEL_MUST), each =y: olddefconfig prunes per leaf, so a
            # surviving parent proves nothing about IP_NF_FILTER / IP_NF_NAT.
            if ! _kmiss="$(node_role_kernel_guard .config)"; then
                err "cluster node role ${ROLE}: kernel options not =y after olddefconfig (kube-proxy / CNI / container runtime would be impaired):" $_kmiss
                exit 1
            fi
        fi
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
        # --encrypt-root builds (CONFIG_MD/BLK_DEV_DM/DM_CRYPT depend on each other
        # transitively — a --defconfig override lacking CONFIG_MD would otherwise
        # drop them with no build-time signal, producing an unbootable/non-
        # unlocking encrypted root only discoverable on real hardware).
        if ${ENCRYPT_ROOT}; then
            for must in CONFIG_MD CONFIG_BLK_DEV_DM CONFIG_DM_CRYPT; do
                grep -q "^${must}=y" .config || { err "--encrypt-root requires ${must}=y but it did not survive olddefconfig (check --defconfig)"; exit 1; }
            done
        fi
        # The kernelrelease string is the module-tree dir name (lib/modules/<kver>),
        # which dracut needs as --kver for the live initramfs.
        OPI4LTS_KVER="$(make -s ARCH=arm64 CROSS_COMPILE="${CROSS_TARGET}-" kernelrelease 2>/dev/null | tail -1)"
        make ARCH=arm64 CROSS_COMPILE="${CROSS_TARGET}-" -j"${JOBS}" Image modules dtbs
        make ARCH=arm64 CROSS_COMPILE="${CROSS_TARGET}-" INSTALL_MOD_PATH="${SYSROOT}" modules_install
        # kubeadm's preflight reads the kernel's config and refuses to start without it.
        # The running kernel does not publish it (IKCONFIG is off, hardening), so ship it
        # root-only at a path kubeadm looks in.
        install -m 0600 .config "${SYSROOT}/lib/modules/${OPI4LTS_KVER}/config"
        mkdir -p "${SYSROOT}/boot/dtb/rockchip"
        cp arch/arm64/boot/Image "${SYSROOT}/boot/${OPI4LTS_KERNEL_IMG}"
        # Ship the FULL Rockchip DTB tree (the board DTB is selected by extlinux's
        # FDT line).
        cp -r arch/arm64/boot/dts/rockchip "${SYSROOT}/boot/dtb/" 2>/dev/null || \
            cp arch/arm64/boot/dts/rockchip/*.dtb "${SYSROOT}/boot/dtb/rockchip/" 2>/dev/null || true
        # The board FDT is MANDATORY: extlinux's FDT line points at it and the
        # board will NOT boot without it. We just built the kernel, so a missing
        # DTB is a hard error, not a warning.
        if [ ! -f "${SYSROOT}/boot/dtb/${OPI4LTS_DTB}" ]; then
            err "Selected DTB ${OPI4LTS_DTB} not found under ${SYSROOT}/boot/dtb after the kernel build — the board would not boot. Verify the in-tree DTB name for this kernel (mainline ships ONE Orange Pi RK3399 DTB, rk3399-orangepi.dtb, and no -4-lts variant — see specs-orangepi4-lts/README.md)."
            exit 1
        fi
        popd >/dev/null
        info "Kernel build complete (Image + Rockchip DTBs staged under /boot)."
    fi
fi

# ── 9. U-Boot for the board (needs Rockchip rkbin DDR-init + TF-A BL31) ──
if ${SKIP_UBOOT}; then
    banner "SKIPPED bootloader (--skip-uboot)"
else
    banner "Staging bootloader (u-boot ${OPI4LTS_UBOOT_DEFCONFIG})"
    mkdir -p "${STAGE_DIR}/uboot"
    if [ -n "${OPI4LTS_UBOOT_URL}" ]; then
        if dlv_fetch_retry "${OPI4LTS_UBOOT_URL}" "${STAGE_DIR}/uboot/u-boot.bin"; then
            info "u-boot staged from ${OPI4LTS_UBOOT_URL} -> ${STAGE_DIR}/uboot/u-boot.bin"
        else
            warn "Could not fetch u-boot from ${OPI4LTS_UBOOT_URL}; image will have no bootloader staged."
        fi
    else
        warn "No --uboot-url given, and this builder does not compile U-Boot itself, so"
        warn "NO bootloader is staged. RK3399 needs no proprietary blob (mainline U-Boot"
        warn "TPL does its own DRAM init and mainline TF-A supplies BL31), so a"
        warn "self-built mainline orangepi-rk3399_defconfig image is a valid source."
        warn "Supply one for ${OPI4LTS_BOARD} via --uboot-url, or drop it into"
        warn "${STAGE_DIR}/uboot/ before flashing."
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

banner "Staging the boot tree"
BOOT_STAGE="${STAGE_DIR}/boot"
rm -rf "${BOOT_STAGE}"; mkdir -p "${BOOT_STAGE}/extlinux" "${BOOT_STAGE}/dtb"
APPEND_BASE="$(cat "${SPECS_DIR}/boot/cmdline.base")"
if [ -f "${SYSROOT}/boot/${OPI4LTS_KERNEL_IMG}" ]; then
    cp "${SYSROOT}/boot/${OPI4LTS_KERNEL_IMG}" "${BOOT_STAGE}/"
    cp -r "${SYSROOT}/boot/dtb/." "${BOOT_STAGE}/dtb/" 2>/dev/null || true
else
    # Kernel-less at boot staging with the kernel phase ENABLED means Phase 3
    # was supposed to stage /boot/${OPI4LTS_KERNEL_IMG} this run and did not —
    # everything downstream (extlinux, LIVE, INSTALLER) is dead weight. Only
    # --skip-kernel makes a kernel-less boot tree a deliberate operator choice
    # (stage4-tarball-only build).
    if ${SKIP_KERNEL}; then
        warn "Kernel ${OPI4LTS_KERNEL_IMG} not in sysroot (--skip-kernel) — the boot tree will be incomplete."
    else
        err "Kernel ${OPI4LTS_KERNEL_IMG} not in sysroot after the kernel phase — the boot tree"
        err "would be incomplete and every bootable artifact dead. Review Phase 3 above."
        exit 1
    fi
fi

# ── 11b. Build the LIVE dmsquash-live initramfs (mirrors build-frite-stage4.sh) ─
# WHY: the LIVE flavor's cmdline uses dracut directives — root=live:/rd.live.*.
# Those are interpreted by a dracut dmsquash-live initramfs, NOT by a bare
# kernel. Without an INITRD the kernel would never find/mount the squashfs as
# the ephemeral overlay root and the LIVE image would be UNBOOTABLE. So for the
# LIVE flavor we GENERATE a real initramfs here (dmsquash-live module) and
# stage it next to the kernel; the extlinux render then emits the matching
# `INITRD /initrd.img` line. The INSTALLER flavor's DISK-boot tree boots a real
# partitioned root and gets NO live initramfs UNLESS --encrypt-root (see
# build_disk_initramfs below) — see build_installer_iso.
#
# Cross-build note (NEEDS-HARDWARE to fully confirm): dracut is a POSIX-sh/python
# generator, so we run it as a HOST tool pointed at the aarch64 SYSROOT's module
# tree (the tools it packs INTO the initramfs are the target's own aarch64
# binaries, which is correct). We prefer the sysroot's own dracut script, falling
# back to a host dracut with --kmoddir. This is structurally validated here
# (bash -n, arg shape) but the actual cross-generated initramfs can only be
# proven to boot on a real Orange Pi 4 LTS board with a full Gentoo cross-build.
OPI4LTS_LIVE_INITRD=""        # set non-empty once the live initramfs is staged
build_live_initramfs() {
    [ -f "${BOOT_STAGE}/${OPI4LTS_KERNEL_IMG}" ] || {
        warn "no kernel in boot stage — cannot build the live initramfs; LIVE image will NOT boot."
        return 1; }
    # Resolve the kernel module dir to target. Prefer the captured kernelrelease;
    # otherwise fall back to the single module tree modules_install just created.
    local kver="${OPI4LTS_KVER}"
    if [ -z "${kver}" ] || [ ! -d "${SYSROOT}/lib/modules/${kver}" ]; then
        kver="$(find "${SYSROOT}/lib/modules" -maxdepth 1 -mindepth 1 -type d -printf '%f\n' 2>/dev/null | sort -V | tail -1)"
    fi
    [ -n "${kver}" ] && [ -d "${SYSROOT}/lib/modules/${kver}" ] || {
        warn "no module tree under ${SYSROOT}/lib/modules — cannot build the live initramfs; LIVE image will NOT boot."
        return 1; }

    local out="${BOOT_STAGE}/initrd.img"
    local mods="dmsquash-live base udev-rules rootfs-block"
    info "Generating live initramfs (dracut dmsquash-live, kver=${kver}) ..."

    local sysroot_dracut="${SYSROOT}/usr/bin/dracut"

    # Ensure qemu-aarch64 is registered in binfmt_misc (idempotent, non-fatal;
    # kernel-global, so it must be (re)done at run time — see _dracut-cross-lib.sh).
    dracut_cross_register_qemu || true

    # ── Strategy 1: qemu-chroot (correct for cross-builds) ─────────────────────
    # binfmt_misc + qemu-aarch64 lets us chroot into the aarch64 sysroot and run
    # dracut natively — the result is a correct aarch64 initramfs without a real
    # board. Requires qemu-user registered in binfmt_misc for aarch64.
    local _qemu_interp
    _qemu_interp="$(grep '^interpreter' /proc/sys/fs/binfmt_misc/qemu-aarch64 2>/dev/null | awk '{print $2}')"
    if [ -n "${_qemu_interp}" ] && [ -x "${_qemu_interp}" ] && [ -x "${sysroot_dracut}" ]; then
        local _mounts=() _qemu_staged=false
        _opi5_umount() {
            local m
            for m in "${_mounts[@]}"; do umount -l "${m}" 2>/dev/null || true; done
            # Remove the host qemu binary we staged inside the sysroot (if any).
            ${_qemu_staged} && rm -f "${SYSROOT}${_qemu_interp}" 2>/dev/null || true
        }
        trap '_opi5_umount' RETURN
        mkdir -p "${SYSROOT}/proc" "${SYSROOT}/sys" "${SYSROOT}/dev"
        mount --bind /proc "${SYSROOT}/proc" && _mounts+=("${SYSROOT}/proc") || true
        mount --bind /sys  "${SYSROOT}/sys"  && _mounts+=("${SYSROOT}/sys")  || true
        mount --bind /dev  "${SYSROOT}/dev"  && _mounts+=("${SYSROOT}/dev")  || true
        # The kernel resolves the binfmt_misc interpreter RELATIVE TO THE CHROOT ROOT.
        # dracut is a bash script → kernel execs aarch64 /bin/bash → binfmt_misc
        # intercepts → looks for /usr/bin/qemu-aarch64 INSIDE the sysroot, not on
        # the host. Copy the host static binary in so the kernel can find it.
        mkdir -p "${SYSROOT}$(dirname "${_qemu_interp}")"
        if cp "${_qemu_interp}" "${SYSROOT}${_qemu_interp}" 2>/dev/null; then
            _qemu_staged=true
        else
            warn "Could not stage qemu interpreter into sysroot; chroot may fail."
        fi
        info "Running dracut via qemu-chroot (kver=${kver}) ..."
        # Capture into a var first, THEN head — piping the chroot directly into
        # `head -60` under pipefail risks SIGPIPE-killing dracut mid-generation
        # if it logs more than 60 lines, truncating a run that would otherwise
        # have succeeded.
        _dracut_out="$(chroot "${SYSROOT}" /usr/bin/dracut --force --no-hostonly \
            --kver "${kver}" --modules "${mods}" /boot/initrd.img 2>&1)"
        printf '%s\n' "${_dracut_out}" | head -60
        if [ -s "${SYSROOT}/boot/initrd.img" ]; then
            cp "${SYSROOT}/boot/initrd.img" "${out}"
            OPI4LTS_LIVE_INITRD="${out}"
            _opi5_umount; trap - RETURN
            info "Live initramfs staged (qemu-chroot): ${out} ($(du -h "${out}" | cut -f1))"
            return 0
        fi
        warn "qemu-chroot dracut did not produce an initramfs; falling back."
        _opi5_umount; trap - RETURN
    fi

    # ── Strategy 2: run the sysroot dracut script on the host sh ───────────────
    # Dracut is a bash script; running it on the host works only if it doesn't
    # need to exec aarch64 binaries from the sysroot. Usually fails silently.
    if [ -x "${sysroot_dracut}" ] && command -v sh >/dev/null; then
        sh "${sysroot_dracut}" --force --no-hostonly \
            --kver "${kver}" --kmoddir "${SYSROOT}/lib/modules/${kver}" \
            --modules "${mods}" "${out}" 2>/dev/null && [ -s "${out}" ] && {
                OPI4LTS_LIVE_INITRD="${out}"
                info "Live initramfs staged (host-sh dracut): ${out} ($(du -h "${out}" | cut -f1))"
                return 0; }
        warn "sysroot dracut (host-sh) did not produce an initramfs; trying host dracut."
    fi
    if command -v dracut >/dev/null; then
        dracut --force --no-hostonly \
            --kver "${kver}" --kmoddir "${SYSROOT}/lib/modules/${kver}" \
            --modules "${mods}" "${out}" 2>/dev/null && [ -s "${out}" ] && {
                OPI4LTS_LIVE_INITRD="${out}"
                info "Live initramfs staged (host dracut): ${out} ($(du -h "${out}" | cut -f1))"
                return 0; }
    fi
    warn "Could not generate the live initramfs (no usable dracut). The LIVE image"
    warn "would be UNBOOTABLE without it — ensure sys-kernel/dracut is in the live"
    warn "package set and the kernel module tree exists. (Needs the full cross-build.)"
    return 1
}
# Both bootable flavors need the dmsquash-live initramfs (the INSTALLER medium is
# itself a live boot — see build_installer_iso).
if { ${BUILD_LIVE} || ${BUILD_INSTALLER}; } && { ! ${SKIP_KERNEL} || ${IMAGE_ONLY}; }; then
    build_live_initramfs || warn "Live initramfs not built — see warnings above."
fi

# ── DISK-BOOT initramfs (--encrypt-root only) — unlocks the LUKS2 root ────────
# The installed system boots WITHOUT any initramfs today (bare kernel mounts
# root= directly) — fine for a plaintext root, but a LUKS2 root must be
# unlocked BEFORE mount, which needs an initramfs stage. Reuses the exact same
# cross-build strategies as build_live_initramfs() (same script, same proven
# qemu-chroot/host-sh/host-dracut fallback chain) but non-hostonly with the
# dracut "crypt" module (device-mapper + cryptsetup's crypt hook) instead of
# dmsquash-live — this initramfs is generic (--no-hostonly), NOT the live
# medium's ephemeral squashfs-boot initramfs, and is staged separately so the
# two are never confused. install-orangepi4-lts.sh copies it into place; the
# ACTUAL root=/rd.luks.uuid= cmdline is filled in there too (the LUKS UUID does
# not exist until install-orangepi4-lts.sh formats the target partition). Mirrors
# build-frite-stage4.sh's identical Phase 3.5 exactly.
OPI4LTS_DISK_INITRD=""        # set non-empty once the disk-boot initramfs is staged
build_disk_initramfs() {
    [ -f "${BOOT_STAGE}/${OPI4LTS_KERNEL_IMG}" ] || {
        warn "no kernel in boot stage — cannot build the disk-boot initramfs; an --encrypt-root install would NOT boot."
        return 1; }
    local kver="${OPI4LTS_KVER}"
    if [ -z "${kver}" ] || [ ! -d "${SYSROOT}/lib/modules/${kver}" ]; then
        kver="$(find "${SYSROOT}/lib/modules" -maxdepth 1 -mindepth 1 -type d -printf '%f\n' 2>/dev/null | sort -V | tail -1)"
    fi
    [ -n "${kver}" ] && [ -d "${SYSROOT}/lib/modules/${kver}" ] || {
        warn "no module tree under ${SYSROOT}/lib/modules — cannot build the disk-boot initramfs; an --encrypt-root install would NOT boot."
        return 1; }

    local out="${BOOT_STAGE}/disk-initrd.img"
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
        _opi5_disk_umount() {
            local m
            for m in "${_mounts[@]}"; do umount -l "${m}" 2>/dev/null || true; done
            ${_qemu_staged} && rm -f "${SYSROOT}${_qemu_interp}" 2>/dev/null || true
        }
        trap '_opi5_disk_umount' RETURN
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
        _dracut_out="$(chroot "${SYSROOT}" /usr/bin/dracut --force --no-hostonly \
            --add crypt --kver "${kver}" /boot/disk-initrd.img 2>&1)"
        printf '%s\n' "${_dracut_out}" | head -60
        if [ -s "${SYSROOT}/boot/disk-initrd.img" ]; then
            cp "${SYSROOT}/boot/disk-initrd.img" "${out}"
            OPI4LTS_DISK_INITRD="${out}"
            _opi5_disk_umount; trap - RETURN
            info "Disk-boot initramfs staged (qemu-chroot): ${out} ($(du -h "${out}" | cut -f1))"
            return 0
        fi
        warn "qemu-chroot dracut did not produce a disk-boot initramfs; falling back."
        _opi5_disk_umount; trap - RETURN
    fi

    # ── Strategy 2: run the sysroot dracut script on the host sh ───────────────
    if [ -x "${sysroot_dracut}" ] && command -v sh >/dev/null; then
        sh "${sysroot_dracut}" --force --no-hostonly \
            --add crypt --kver "${kver}" --kmoddir "${SYSROOT}/lib/modules/${kver}" \
            "${out}" 2>/dev/null && [ -s "${out}" ] && {
                OPI4LTS_DISK_INITRD="${out}"
                info "Disk-boot initramfs staged (host-sh dracut): ${out} ($(du -h "${out}" | cut -f1))"
                return 0; }
        warn "sysroot dracut (host-sh) did not produce a disk-boot initramfs; trying host dracut."
    fi
    if command -v dracut >/dev/null; then
        dracut --force --no-hostonly \
            --add crypt --kver "${kver}" --kmoddir "${SYSROOT}/lib/modules/${kver}" \
            "${out}" 2>/dev/null && [ -s "${out}" ] && {
                OPI4LTS_DISK_INITRD="${out}"
                info "Disk-boot initramfs staged (host dracut): ${out} ($(du -h "${out}" | cut -f1))"
                return 0; }
    fi
    warn "Could not generate the disk-boot initramfs (no usable dracut). An"
    warn "--encrypt-root install would be UNBOOTABLE without it."
    return 1
}
if ${ENCRYPT_ROOT} && ${BUILD_INSTALLER} && { ! ${SKIP_KERNEL} || ${IMAGE_ONLY}; }; then
    build_disk_initramfs || true
    if [ -z "${OPI4LTS_DISK_INITRD}" ] || [ ! -s "${OPI4LTS_DISK_INITRD}" ]; then
        err "--encrypt-root requires the disk-boot initramfs (see warnings above) — refusing to build a payload that cannot boot an encrypted root."
        exit 1
    fi
fi

# ── NetworkManager: no connectivity probe (cluster-node roles) ──
# The networkmanager package ships /usr/lib/NetworkManager/conf.d/20-connectivity.conf,
# which polls a fixed public URL (nmcheck.gnome.org) every few minutes, forever: an
# unsolicited phone-home from a self-hosted mesh, and DNS noise on an offline or
# egress-filtered LAN. A server has no captive portal to detect; the desktop keeps the package
# default, because captive-portal detection is useful on a person's desktop. 90- so it sorts after the package's
# own conf.d files. Pinned by tests/scripts/test-node-telemetry-off.sh.
if ! ${ROLE_CLIENT}; then
    mkdir -p "${SYSROOT}/etc/NetworkManager/conf.d"
    printf '%s\n' \
        '# Written by the HugMesh builder (cluster-node role): no connectivity probe' \
        '# to a public URL. Delete this file to restore the package default.' \
        '[connectivity]' \
        'enabled=false' > "${SYSROOT}/etc/NetworkManager/conf.d/90-hugmesh-no-connectivity-check.conf"
    info "NetworkManager: connectivity check OFF (cluster-node role — no public probe URL)"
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
# orangepi4-lts:${ROLE}; HUGMESH_SELINUX_ENFORCE_GATE=0|1 overrides it for one build.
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
HUGMESH_SELINUX_IMAGE_TYPE="orangepi4-lts:${ROLE}" \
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

LIVE_PATH="(not built)"
INSTALLER_PATH="(not built)"

build_live_iso() {
    # The LIVE flavor: a bootable medium (USB/microSD) that runs the rootfs
    # ephemerally from a squashfs in RAM. We stage:
    #   /  Image, /dtb/..., /extlinux/extlinux.conf  (boot tree)
    #   /  LiveOS/squashfs.img                        (the rootfs)
    # U-Boot (SD/eMMC/USB) + extlinux find squashfs.img and the kernel mounts it
    # read-only with an overlay (kernel has SQUASHFS + OVERLAY_FS + LOOP).
    if ! command -v mksquashfs >/dev/null && ! command -v tar2sqfs >/dev/null; then
        warn "mksquashfs/tar2sqfs missing — skipping LIVE image."; return 0
    fi
    if [ ! -f "${BOOT_STAGE}/${OPI4LTS_KERNEL_IMG}" ]; then
        # The LIVE flavor was REQUESTED (we are only called under BUILD_LIVE).
        # Skipping it with exit 0 is exactly the silent-degradation class this
        # file keeps re-shipping: the run ends "complete" with LIVE "(not
        # built)". Only --skip-kernel makes that a deliberate operator choice —
        # the INSTALLER twin of this check (build_installer_iso) already errs.
        ${SKIP_KERNEL} || { err "no kernel in boot stage — the requested LIVE image cannot boot. The kernel phase was enabled; review it above."; exit 1; }
        warn "no kernel in boot stage (--skip-kernel) — skipping LIVE image."; return 0
    fi

    # The LIVE flavor is unbootable without the dmsquash-live initramfs (the
    # cmdline below is all dracut directives). Refuse to package a LIVE image that
    # has no initramfs rather than ship a known-dead boot.
    if [ -z "${OPI4LTS_LIVE_INITRD}" ] || [ ! -s "${OPI4LTS_LIVE_INITRD}" ]; then
        # The LIVE cmdline is ALL dracut directives (root=live:/rd.live.*) — no
        # initramfs means no bootable LIVE medium, period. This used to skip
        # with exit 0 ("LIVE image: (not built)") while the INSTALLER twin of
        # this exact check errs — same posture now, unless --skip-kernel made
        # the whole boot half a deliberate non-goal.
        if ! ${SKIP_KERNEL}; then
            err "No live initramfs was generated (Phase 4 §11b). The requested LIVE image"
            err "would NOT boot (root=live:/rd.live.* need a dracut dmsquash-live initramfs)."
            err "Ensure the dracut cross-generation above succeeded (qemu-user binfmt on the"
            err "build host), or use --flavor installer / --skip-kernel deliberately."
            exit 1
        fi
        warn "No live initramfs was generated (--skip-kernel). Skipping the LIVE image."
        return 0
    fi

    local live_root="${STAGE_DIR}/live"
    rm -rf "${live_root}"; mkdir -p "${live_root}/LiveOS" "${live_root}/extlinux" "${live_root}/dtb"
    cp "${BOOT_STAGE}/${OPI4LTS_KERNEL_IMG}" "${live_root}/"
    cp -r "${BOOT_STAGE}/dtb/." "${live_root}/dtb/" 2>/dev/null || true
    # The board FDT MUST be on the medium — extlinux's FDT line references it and the
    # board will not boot without it. Refuse to package a DTB-less LIVE image.
    [ -f "${live_root}/dtb/${OPI4LTS_DTB}" ] || { err "LIVE image: board DTB ${OPI4LTS_DTB} missing from ${live_root}/dtb — refusing to package a non-booting medium."; exit 1; }
    # Stage the dmsquash-live initramfs next to the kernel (extlinux INITRD line).
    cp "${OPI4LTS_LIVE_INITRD}" "${live_root}/initrd.img"

    info "Squashing the rootfs (LIVE) ..."
    if command -v mksquashfs >/dev/null; then
        mksquashfs "${SYSROOT}" "${live_root}/LiveOS/squashfs.img" \
            -noappend -comp xz -e boot/dtb 2>/dev/null \
            || mksquashfs "${SYSROOT}" "${live_root}/LiveOS/squashfs.img" -noappend
    else
        # squashfs-tools-ng fallback: tar stream with the same boot/dtb exclude.
        # --xattrs: mksquashfs keeps xattrs (security.selinux) by default, GNU tar
        # stores NONE unless told to — same flags at both fallback sites (live +
        # installer), matching the stage4/fs.tar packs.
        tar -C "${SYSROOT}" --xattrs --xattrs-include='*.*' --numeric-owner --exclude='./boot/dtb' -cpf - . \
            | tar2sqfs -q -c xz -j "${JOBS}" "${live_root}/LiveOS/squashfs.img"
    fi

    # extlinux for the LIVE boot: emit the INITRD line so u-boot loads the
    # dmsquash-live initramfs, which then mounts LiveOS/squashfs.img as the
    # read-only base and stacks a tmpfs overlay = the ephemeral root.
    OPI4LTS_INITRD_LINE="    INITRD /initrd.img"
    OPI4LTS_APPEND="${APPEND_BASE} root=live:LABEL=OPI4LTS_LIVE rd.live.dir=/LiveOS rd.live.squashimg=squashfs.img rd.live.overlay.overlayfs=1"
    render_template "${SPECS_DIR}/boot/extlinux.conf.tmpl" "${live_root}/extlinux/extlinux.conf"

    if command -v xorriso >/dev/null; then
        LIVE_PATH="${WORK_DIR}/${ART_PREFIX}.live.iso"
        xorriso -as mkisofs -o "${LIVE_PATH}" -volid OPI4LTS_LIVE -joliet -rock "${live_root}" \
            && info "LIVE image: ${LIVE_PATH} ($(du -sh "${LIVE_PATH}" | cut -f1))" \
            || { warn "xorriso failed; leaving the LIVE tree at ${live_root}"; LIVE_PATH="${live_root} (tree)"; }
    else
        LIVE_PATH="${live_root} (tree; no xorriso to wrap an ISO)"
        warn "no xorriso — LIVE tree left at ${live_root}"
    fi
    # if-form (NOT a trailing &&-chain): the &&-chain returns 1 when COMPRESS_IMG is
    # false (the default), which under `set -e` would abort the script right here —
    # killing the INSTALLER phase and the summary. Return 0 explicitly on success.
    if ${COMPRESS_IMG} && [ -f "${LIVE_PATH}" ]; then
        xz -T0 "-${COMPRESS_LEVEL}" -f "${LIVE_PATH}"; LIVE_PATH="${LIVE_PATH}.xz"
    fi
    return 0
}

build_installer_iso() {
    # The INSTALLER flavor: a LIVE-booting medium (the operator boots it off
    # USB/microSD, gets a running system, then runs install-orangepi4-lts.sh to
    # write the light desktop to onboard eMMC/microSD/NVMe — see
    # install-orangepi4-lts.sh's own header, including the ON-DEVICE LUKS format
    # rationale).
    #
    # WHY THIS IS A LIVE BOOT, not a bare kernel: the medium's extlinux boots
    # ephemerally from a squashfs (exactly like the LIVE flavor) so the
    # installer can actually run; the disk's `root=LABEL=OPI4L_ROOT` cmdline
    # belongs on the PAYLOAD boot tree we stage for install-orangepi4-lts.sh to
    # copy onto the target, NOT on the medium itself (mirrors
    # build-frite-stage4.sh's build_installer_iso exactly).
    command -v xorriso >/dev/null || { err "xorriso missing — cannot build the INSTALLER ISO. Install xorriso or drop --flavor installer."; exit 1; }
    [ -f "${BOOT_STAGE}/${OPI4LTS_KERNEL_IMG}" ] || { err "no kernel in boot stage — the INSTALLER medium cannot boot. Build the kernel (drop --skip-kernel)."; exit 1; }
    if ! command -v mksquashfs >/dev/null && ! command -v tar2sqfs >/dev/null; then
        err "mksquashfs/tar2sqfs missing — cannot build the INSTALLER medium's live rootfs. Install squashfs-tools (or squashfs-tools-ng)."; exit 1
    fi
    # The medium boots root=live:/rd.live.* — those are dracut directives, so the
    # dmsquash-live initramfs is MANDATORY. Refuse to emit a known-dead installer
    # rather than a silent, unbootable one (mirrors the LIVE gate).
    if [ -z "${OPI4LTS_LIVE_INITRD}" ] || [ ! -s "${OPI4LTS_LIVE_INITRD}" ]; then
        err "No live initramfs was generated (Phase 4 §11b). The INSTALLER medium boots"
        err "from a squashfs (root=live:/rd.live.*) and is UNBOOTABLE without a dracut"
        err "dmsquash-live initramfs. Ensure sys-kernel/dracut emerged and the kernel"
        err "module tree exists (do not pass --skip-kernel for the installer flavor)."
        exit 1
    fi

    local inst_root="${STAGE_DIR}/installer"
    rm -rf "${inst_root}"; mkdir -p "${inst_root}"/{LiveOS,extlinux,dtb,stage4,boot,uboot}

    # ── The medium's OWN live boot (kernel + DTB + dmsquash-live initramfs) ──
    cp "${BOOT_STAGE}/${OPI4LTS_KERNEL_IMG}" "${inst_root}/"
    cp -r "${BOOT_STAGE}/dtb/." "${inst_root}/dtb/" 2>/dev/null || true
    [ -f "${inst_root}/dtb/${OPI4LTS_DTB}" ] || { err "INSTALLER medium: board DTB ${OPI4LTS_DTB} missing from ${inst_root}/dtb — refusing to package a non-booting medium."; exit 1; }
    cp "${OPI4LTS_LIVE_INITRD}" "${inst_root}/initrd.img"

    info "Squashing the rootfs (INSTALLER live medium) ..."
    if command -v mksquashfs >/dev/null; then
        mksquashfs "${SYSROOT}" "${inst_root}/LiveOS/squashfs.img" \
            -noappend -comp xz -e boot/dtb 2>/dev/null \
            || mksquashfs "${SYSROOT}" "${inst_root}/LiveOS/squashfs.img" -noappend
    else
        tar -C "${SYSROOT}" --xattrs --xattrs-include='*.*' --numeric-owner --exclude='./boot/dtb' -cpf - . \
            | tar2sqfs -q -c xz -j "${JOBS}" "${inst_root}/LiveOS/squashfs.img"
    fi
    [ -s "${inst_root}/LiveOS/squashfs.img" ] || { err "INSTALLER medium: squashfs.img was not produced — aborting."; exit 1; }

    # The medium's extlinux boots the squashfs ephemerally (OPI4LTS_INSTALL volid).
    OPI4LTS_INITRD_LINE="    INITRD /initrd.img"
    OPI4LTS_APPEND="${APPEND_BASE} root=live:LABEL=OPI4LTS_INSTALL rd.live.dir=/LiveOS rd.live.squashimg=squashfs.img rd.live.overlay.overlayfs=1"
    render_template "${SPECS_DIR}/boot/extlinux.conf.tmpl" "${inst_root}/extlinux/extlinux.conf"

    # ── The INSTALL PAYLOAD that install-orangepi4-lts.sh consumes from its own dir ──
    # install-orangepi4-lts.sh reads ${SCRIPT_DIR}/stage4/*.tar.xz and copies
    # ${SCRIPT_DIR}/boot/ (the DISK boot tree) onto the target's FAT.
    # dmsquash-live mounts the medium at /run/initramfs/live, so the operator
    # runs /run/initramfs/live/install-orangepi4-lts.sh.
    cp "${STAGE4_TARBALL}" "${inst_root}/stage4/"
    # The disk boot tree: kernel + DTB + extlinux with the INSTALLED root cmdline
    # (root=LABEL=OPI4L_ROOT, no live initramfs unless --encrypt-root).
    # install-orangepi4-lts.sh re-points root= at the target's PARTUUID/LUKS UUID
    # after partitioning.
    mkdir -p "${inst_root}/boot/extlinux" "${inst_root}/boot/dtb"
    cp "${BOOT_STAGE}/${OPI4LTS_KERNEL_IMG}" "${inst_root}/boot/"
    cp -r "${BOOT_STAGE}/dtb/." "${inst_root}/boot/dtb/" 2>/dev/null || true
    [ -f "${inst_root}/boot/dtb/${OPI4LTS_DTB}" ] || { err "INSTALLER payload: disk-boot DTB ${OPI4LTS_DTB} missing from ${inst_root}/boot/dtb — the installed system would not boot. Aborting."; exit 1; }
    # --encrypt-root: ship the crypt-capable disk-boot initramfs so
    # install-orangepi4-lts.sh's LUKS branch has something to unlock a LUKS root
    # with. root=LABEL=OPI4L_ROOT stays the baked default either way —
    # install-orangepi4-lts.sh rewrites it to root=/dev/mapper/cryptroot
    # rd.luks.uuid=<uuid> ONLY when it actually formats an encrypted root.
    if ${ENCRYPT_ROOT}; then
        [ -n "${OPI4LTS_DISK_INITRD}" ] && [ -s "${OPI4LTS_DISK_INITRD}" ] || {
            err "--encrypt-root: no disk-boot initramfs was generated (Phase 3.5) — refusing to package an installer that cannot boot an encrypted root."; exit 1; }
        cp "${OPI4LTS_DISK_INITRD}" "${inst_root}/boot/initrd.img"
        OPI4LTS_INITRD_LINE="    INITRD /initrd.img"
    else
        OPI4LTS_INITRD_LINE="    # (installed system boots a real partitioned rootfs)"
    fi
    OPI4LTS_APPEND="${APPEND_BASE} root=LABEL=OPI4L_ROOT"
    render_template "${SPECS_DIR}/boot/extlinux.conf.tmpl" "${inst_root}/boot/extlinux/extlinux.conf"
    cp "${SPECS_DIR}/installer/install-orangepi4-lts.sh" "${inst_root}/install-orangepi4-lts.sh"
    chmod +x "${inst_root}/install-orangepi4-lts.sh"
    [ -f "${STAGE_DIR}/uboot/u-boot.bin" ] && cp "${STAGE_DIR}/uboot/u-boot.bin" "${inst_root}/uboot/" 2>/dev/null || true
    # ── LUKS2 FDE marker + OPTIONAL seeded passphrase for install-orangepi4-lts.sh ──
    # Mirrors build-frite-stage4.sh's / build-x86-host-stage4.sh's installer-
    # marker convention exactly.
    if ${ENCRYPT_ROOT}; then
        : > "${inst_root}/encrypt-root"   # marker: installer LUKS2-encrypts the target root
        info "INSTALLER image: encrypt-root marker set (install-orangepi4-lts.sh prompts for the root-unlock passphrase)."
        if [ -n "${LUKS_PASS}" ]; then
            printf '%s' "${LUKS_PASS}" > "${inst_root}/luks-passphrase"; chmod 600 "${inst_root}/luks-passphrase"
            warn "INSTALLER image carries an unattended LUKS passphrase (luks-passphrase, 0600) — anyone with the ISO can read it. Prefer the interactive install-time prompt."
        fi
    fi

    INSTALLER_PATH="${WORK_DIR}/${ART_PREFIX}.installer.iso"
    xorriso -as mkisofs -o "${INSTALLER_PATH}" -volid OPI4LTS_INSTALL -joliet -rock "${inst_root}" \
        && info "INSTALLER image: ${INSTALLER_PATH} ($(du -sh "${INSTALLER_PATH}" | cut -f1))" \
        || { warn "xorriso failed; leaving the installer tree at ${inst_root}"; INSTALLER_PATH="${inst_root} (tree)"; }
    # if-form (NOT a trailing &&-chain): see build_live_iso — the &&-chain returns 1
    # under the default COMPRESS_IMG=false and would abort the caller under set -e.
    if ${COMPRESS_IMG} && [ -f "${INSTALLER_PATH}" ]; then
        xz -T0 "-${COMPRESS_LEVEL}" -f "${INSTALLER_PATH}"; INSTALLER_PATH="${INSTALLER_PATH}.xz"
    fi
    return 0
}

if ${BUILD_LIVE}; then
    banner "Building LIVE image (boots-and-runs ephemerally off USB/microSD)"
    build_live_iso
fi
if ${BUILD_INSTALLER}; then
    banner "Building INSTALLER image (writes the light desktop to eMMC/microSD/NVMe)"
    build_installer_iso
fi

echo ""
echo -e "${CYAN}${BOLD}=============================================="
echo "  Orange Pi 4 LTS — Light Desktop Complete (EXPERIMENTAL)"
echo "==============================================${RESET}"
echo ""
echo -e "${YELLOW}  EXPERIMENTAL: never booted on real hardware from this repo.${RESET}"
echo "  See specs-orangepi4-lts/README.md before trusting this image."
echo ""
echo "  Board:            ${OPI4LTS_BOARD_DESC}"
echo "  DTB:              ${OPI4LTS_DTB}"
echo "  u-boot defconfig: ${OPI4LTS_UBOOT_DEFCONFIG}"
echo "  Desktop:          LEAN LXDE-class (NOT Plasma+gaming) — this platform's only role"
echo "  Flavor:           ${OPI4LTS_FLAVOR}"
echo "  Role:             ${ROLE}   (cluster domain: ${CLUSTER_DOMAIN})"
echo "  ENV:              ${ENV}"
echo "  Brand:            ${BRAND} / \"${BRAND_TITLE}\" / ${ORG}"
echo "  Hostname:         ${HOSTNAME}"
selinux_summary_line arm64 "${SPECS_DIR}"
echo "  Standalone:       ${STANDALONE}   Encrypt-root (LUKS2): ${ENCRYPT_ROOT}"
echo ""
echo "  Mesh + provisioning (SAME as the other client images):"
echo "    - headscale ${HEADSCALE_VERSION} + tailscale ${TAILSCALE_VERSION} (joins the fleet tailnet)"
echo "    - First-boot KEYS-USB provisioning (users, ssh keys, Casdoor login, certs)"
echo "    - Hardened sshd: key-only, prohibit-password (NO broad SSH baked in;"
echo "      device-license registry enforced via per-node principals)"
echo ""
echo "  Artifacts:"
echo "    Work directory:   ${WORK_DIR}"
echo "    Stage4 tarball:   ${STAGE4_TARBALL}"
echo "    LIVE image:       ${LIVE_PATH}"
echo "    INSTALLER image:  ${INSTALLER_PATH}"
echo ""
echo "  === Post-build ==="
echo "  LIVE:      write ${LIVE_PATH##*/} to a USB stick/microSD and boot."
echo "  INSTALLER: write ${INSTALLER_PATH##*/} to USB/microSD and boot it (it boots LIVE"
echo "             off the squashfs); the medium auto-mounts at /run/initramfs/live, then run"
echo "               sudo /run/initramfs/live/install-orangepi4-lts.sh /dev/mmcblk0"
echo "             to write the light desktop to the onboard 16GB eMMC or a microSD card."
echo "             There is NO NVMe/M.2 target on this board — see specs-orangepi4-lts/README.md."
echo "  u-boot:    RK3399 needs NO proprietary blob (mainline U-Boot TPL inits DRAM,"
echo "             mainline TF-A supplies BL31) — but this builder does not compile it,"
echo "             so provide an image via --uboot-url if one is not already flashed."
