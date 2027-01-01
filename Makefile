# hugmesh image build / flash / emulate / test orchestrator.
#
# Front door over the build scripts and tooling. Every target just invokes the
# underlying script with the right flags, so the flags remain the engine and
# `make` is the friendly interface.
#
#   build-rpi5-stage4.sh      aarch64 (RPi5/RPi4/RPi3, RPI_BOARD=rpi5|rpi4|rpi3 — rpi3 desktop-only) cross-build -> .img + .fs.tar.xz
#                             (rpi-omnibus = every cluster role on one 16 GB Pi 5; needs RAM_GB=16)
#   build-x86-host-stage4.sh  amd64 multi-role build      -> .img + live ISO + .fs.tar.xz
#   build-frite-stage4.sh     aarch64 (Amlogic) light desktop -> live/installer ISO
#   build-jetson-stage4.sh    aarch64 (Tegra234 Orin) edge-AI node -> .img (EXPERIMENTAL)
#   build-orangepi5-stage4.sh aarch64 (Rockchip RK3588/RK3588S) light desktop -> live/installer ISO (EXPERIMENTAL)
#                             or a cluster node: orangepi5-pki|-backend|-frontend|-omnibus -> installer ISO
#   build-orangepi-zero2-stage4.sh aarch64 (Allwinner H616) HEADLESS APPLIANCE -> live/installer ISO (EXPERIMENTAL)
#   build-orangepi-zero2w-stage4.sh aarch64 (Allwinner H618) HEADLESS APPLIANCE -> live/installer ISO (EXPERIMENTAL)
#   build-orangepi-zero3-stage4.sh aarch64 (Allwinner H618) HEADLESS APPLIANCE -> live/installer ISO (EXPERIMENTAL)
#   build-orangepi3-lts-stage4.sh  aarch64 (Allwinner H6) HEADLESS APPLIANCE -> live/installer ISO (EXPERIMENTAL)
#   build-orangepi4-lts-stage4.sh  aarch64 (Rockchip RK3399) LIGHT DESKTOP -> live/installer ISO (EXPERIMENTAL)
#                                  or the frontend cluster node: orangepi4-lts-frontend -> installer ISO
#   scripts/build-all-roles.sh   the default fleet (3 Pi + x86 pki/backend/frontend/backend-gpu)
#                                (+ FRITE=1 / JETSON=1 / build-everything for the full matrix)
#   scripts/flash-disk.sh        write a role image (.img preferred, else .iso) to a disk
#   tests/qemu/launch-pi.sh      boot a Pi   image in QEMU (aarch64 -M virt)
#   tests/qemu/launch-x86.sh     boot an x86 image in QEMU (q35 + OVMF + KVM)
#   tests/qemu/run-qemu-e2e.sh   boot a role VM + run the Playwright e2e with the e2e accounts
#
# ── BUILD PATH (Phase 5) ──────────────────────────────────────────────────────
# DEFAULT  = Docker: the build runs INSIDE the self-contained Gentoo builder
#            image (Dockerfile.build). The HOST needs NO build toolchain and NO
#            sudo. Run `make docker-image` once (LONG: it compiles the aarch64
#            cross-toolchain), then `make build-all` / `make rebuild` / etc.
# NATIVE=1 = local Gentoo: run the scripts directly on the host (or inside the
#            container, where this is the path taken). Uses sudo ONLY when not
#            already root — inside the container (root) no sudo is used.
#
# Common overrides:  WORK_DIR=$(CURDIR)/out  JOBS=$(nproc)  ROLE=backend-gpu  ARCH=x86  DEV=/dev/sdX
# Image format:      pass IMG_FLAGS='--no-iso' (img only) or '--no-img' (iso only) etc.
# Branding:          make build-all BRAND=acme DOMAIN=acme.example  (-> brands/acme.conf)
#
# Products land in a local, gitignored ./out by default (WORK_DIR=$(CURDIR)/out).
# Each arch's heavy build tree (sysroot/distfiles/pkgdir) lives in a PER-ARCH
# subdir under WORK_DIR — snap-build-pi5 (aarch64) and snap-build-x86 (amd64) —
# so the Pi and x86 builds never share a sysroot. Products (.img/.iso/keys-*)
# still land in WORK_DIR itself. `make clean` wipes WORK_DIR (subdirs included).

SHELL    := /bin/bash
WORK_DIR ?= $(CURDIR)/out
JOBS     ?= $(shell nproc)
# RE-SPELLED, never re-pointed: the same role the old `be+gpu` default named.
# Every old spelling still works (the builders normalize at parse time — see
# scripts/_roles-lib.sh), so `make flash-disk ROLE=be+gpu` keeps working.
ROLE     ?= backend-gpu
ARCH     ?= x86
DEV      ?=
IMG_FLAGS ?=
# Root SSH login: empty/no => DISABLED by default (hardened) on every image; set
# PERMIT_ROOT_LOGIN=yes|prohibit-password to opt in. Threaded to the builders via BRAND_ENV.
PERMIT_ROOT_LOGIN ?=

# ── Pen-test build OPTION (DEV / CI-pipeline only) ─────────────────────────────
# PENTEST=1 runs the OWASP pen-test harness as part of a build (NOT a deployed
# runner; public images via tests/pentest/run-pentest.sh). PENTEST_ONLY=1 runs ONLY
# the pen-test (no image builds). Knobs map onto run-pentest.sh:
#   PENTEST_ENV=compose|local|cluster  PENTEST_SCAN=baseline|full  PENTEST_PIPELINE=main|games
#   make build-all PENTEST=1            # build the fleet THEN pen-test it
#   make pentest                        # pen-test only (no image build)
#   make pentest PENTEST_SCAN=full PENTEST_ENV=local
PENTEST          ?=
PENTEST_ONLY     ?=
PENTEST_ENV      ?= compose
PENTEST_SCAN     ?= baseline
PENTEST_PIPELINE ?= main
# Threaded into scripts/build-all-roles.sh (which reads these from the env) on the
# native leg, and forwarded into the in-container `make` re-invoke on the Docker leg.
PENTEST_ENVVARS := PENTEST='$(PENTEST)' PENTEST_ONLY='$(PENTEST_ONLY)' \
                   PENTEST_ENV='$(PENTEST_ENV)' PENTEST_SCAN='$(PENTEST_SCAN)' \
                   PENTEST_PIPELINE='$(PENTEST_PIPELINE)'
# The pen-test's SCA step (OWASP Dependency-Check) NEEDS an activated NVD API key
# (docs/NVD-API-KEY.md; request one at https://nvd.nist.gov/developers/request-an-api-key).
# Pass it as a FILE: NVD_API_KEY_FILE=/path/to/0600-file make pentest. Only the PATH
# travels — after $(SUDO) (sudo's env_reset would drop it before) and, on the Docker
# leg, as a read-only mount at /run/secrets/nvd_api_key. The key itself never goes on
# a command line.
NVD_API_KEY_FILE ?=
NVD_ENV    := $(if $(strip $(NVD_API_KEY_FILE)),env NVD_API_KEY_FILE='$(abspath $(NVD_API_KEY_FILE))')
NVD_DOCKER := $(if $(strip $(NVD_API_KEY_FILE)),-v '$(abspath $(NVD_API_KEY_FILE))':/run/secrets/nvd_api_key:ro -e NVD_API_KEY_FILE=/run/secrets/nvd_api_key)

# ── build-all-roles.sh ROLE-SELECTOR env knobs ─────────────────────────────────
# build-all-roles.sh reads these from the ENVIRONMENT to pick the fleet
# (FRITE/FRITE_ONLY add the Frite; X86_OMNIBUS/X86_ALL/X86_ROLES pick the x86 set;
# X86_STANDALONE appends the 3 standalone desktops, X86_STANDALONE_ONLY builds
# JUST them; SKIP_X86/SKIP_KEYS drop work). They default EMPTY so a plain build keeps the
# script's own defaults; `?=` lets `X86_OMNIBUS=1 make build-all` (env) and
# `make build-all X86_OMNIBUS=1` (CLI) both set them. Threaded onto the native
# leg via $(ALL) and forwarded into the in-container `make` re-invoke (Docker leg)
# exactly like PENTEST_ENVVARS — otherwise the Docker path silently drops them and
# builds only the default fleet while echoing the requested roles past.
FRITE       ?=
FRITE_ONLY  ?=
JETSON      ?=
JETSON_ONLY ?=
JETSON_ROLES ?=
ORANGEPI5      ?=
ORANGEPI5_ONLY ?=
# Orange Pi cluster NODE roles (EXPERIMENTAL) for build-all/build-everything:
# ORANGEPI5_ROLES="pki backend frontend omnibus" / ORANGEPI4LTS_ROLES=frontend
# (default "desktop" = the light desktop, unchanged).
ORANGEPI5_ROLES    ?=
ORANGEPI4LTS_ROLES ?=
# RAM_GB=N — GB of RAM on the Raspberry Pi / Orange Pi board a NODE image is for
# (--ram-gb). REQUIRED for omnibus (16 GB minimum): make rpi-omnibus RAM_GB=16.
# Floors (scripts/_roles-lib.sh): omnibus 16, backend 8, pki 4, frontend 4.
RAM_GB ?=
ORANGEPIZERO2      ?=
ORANGEPIZERO2_ONLY ?=
ORANGEPIZERO2W      ?=
ORANGEPIZERO2W_ONLY ?=
ORANGEPIZERO3      ?=
ORANGEPIZERO3_ONLY ?=
X86_OMNIBUS ?=
X86_ALL     ?=
X86_ROLES   ?=
X86_STANDALONE ?=
X86_STANDALONE_ONLY ?=
SKIP_X86    ?=
SKIP_RPI    ?=
SKIP_KEYS   ?=
# NOTE: this is `:=` and expands here, BEFORE the FRITE_*/JETSON_*/ORANGEPI5_*
# `?=` defaults below — so a value reaches build-all-roles.sh only when the
# caller sets it (CLI/env); an empty assignment is fine (the script's own
# `${VAR:-default}` fallbacks catch empty exactly like unset). RPI_BOARD/
# RPI_ROLES/SKIP_RPI and ORANGEPIZERO2* MUST be here too — a prior version of
# this list omitted them, so `make build-everything RPI_BOARD=rpi4 ...` (or
# ORANGEPIZERO2=1) silently built only the default rpi5/pki+backend+frontend
# Pi set and dropped Orange Pi Zero 2 entirely, on BOTH the native leg ($(ALL)
# invoking build-all-roles.sh directly) and the Docker leg (the value never
# survives the docker-run process boundary since only what's listed here is
# baked as literal args into the in-container `make` re-invoke).
ROLESET_ENVVARS := FRITE='$(FRITE)' FRITE_ONLY='$(FRITE_ONLY)' \
                   FRITE_BOARD='$(FRITE_BOARD)' FRITE_FLAVOR='$(FRITE_FLAVOR)' \
                   FRITE_DESKTOP='$(FRITE_DESKTOP)' \
                   JETSON='$(JETSON)' JETSON_ONLY='$(JETSON_ONLY)' JETSON_ROLES='$(JETSON_ROLES)' \
                   JETSON_BOARD='$(JETSON_BOARD)' JETSON_KERNEL_FLAVOR='$(JETSON_KERNEL_FLAVOR)' \
                   ORANGEPI5='$(ORANGEPI5)' ORANGEPI5_ONLY='$(ORANGEPI5_ONLY)' \
                   ORANGEPI5_BOARD='$(ORANGEPI5_BOARD)' ORANGEPI5_FLAVOR='$(ORANGEPI5_FLAVOR)' \
                   ORANGEPI5_ROLES='$(ORANGEPI5_ROLES)' RAM_GB='$(RAM_GB)' \
                   ORANGEPIZERO2='$(ORANGEPIZERO2)' ORANGEPIZERO2_ONLY='$(ORANGEPIZERO2_ONLY)' \
                   ORANGEPIZERO2_FLAVOR='$(ORANGEPIZERO2_FLAVOR)' \
                   ORANGEPIZERO2W='$(ORANGEPIZERO2W)' ORANGEPIZERO2W_ONLY='$(ORANGEPIZERO2W_ONLY)' \
                   ORANGEPIZERO2W_FLAVOR='$(ORANGEPIZERO2W_FLAVOR)' \
                   ORANGEPIZERO3='$(ORANGEPIZERO3)' ORANGEPIZERO3_ONLY='$(ORANGEPIZERO3_ONLY)' \
                   ORANGEPIZERO3_FLAVOR='$(ORANGEPIZERO3_FLAVOR)' \
                   ORANGEPI3LTS='$(ORANGEPI3LTS)' ORANGEPI3LTS_ONLY='$(ORANGEPI3LTS_ONLY)' \
                   ORANGEPI3LTS_FLAVOR='$(ORANGEPI3LTS_FLAVOR)' \
                   ORANGEPI4LTS='$(ORANGEPI4LTS)' ORANGEPI4LTS_ONLY='$(ORANGEPI4LTS_ONLY)' \
                   ORANGEPI4LTS_FLAVOR='$(ORANGEPI4LTS_FLAVOR)' ORANGEPI4LTS_ROLES='$(ORANGEPI4LTS_ROLES)' \
                   RPI_BOARD='$(RPI_BOARD)' RPI_ROLES='$(RPI_ROLES)' SKIP_RPI='$(SKIP_RPI)' \
                   X86_OMNIBUS='$(X86_OMNIBUS)' X86_ALL='$(X86_ALL)' X86_ROLES='$(X86_ROLES)' \
                   X86_STANDALONE='$(X86_STANDALONE)' X86_STANDALONE_ONLY='$(X86_STANDALONE_ONLY)' \
                   SKIP_X86='$(SKIP_X86)' SKIP_KEYS='$(SKIP_KEYS)'

# ── Build ENV selector (BAKED at image creation) ───────────────────────────────
# ENV=test (DEFAULT, local-first/safe): LAN-only — cluster wildcard DNS app kept,
#          cloudflared/ACME go-live app pruned from the baked tree, no public
#          internet / OAuth / SMTP needed.
# ENV=prod: bakes the REAL public domain (Cloudflare/ACME kept, creds from the
#          keys USB). The builders print a LOUD announced banner for prod.
# Convenience: `make local` (ENV=test, BRAND=local) / `make prod` (ENV=prod).
ENV      ?= test

# ── Branding (different brand + domain + its own mesh) ─────────────────────────
# BRAND=<name>   select the committed brand profile brands/<name>.conf (sourced by
#                the builders via --config). See brands/README.md + brands/example.conf.
# DOMAIN=<dom>   override the brand's CLUSTER_DOMAIN (threaded as --cluster-domain;
#                an explicit flag overrides the profile).
# HEADSCALE_URL= override the brand's own headscale control server (its own mesh).
#                Passed through as an env var the brand/mesh setup honors.
# PKI_LAN_IP=    the pki node's STATIC (or DHCP-reserved) LAN IPv4. Stamped on every
#                KEYS folder (gen-provision-keys.sh --pki-ip), so a worker dials the pki
#                on the LAN before go-live instead of a public HEADSCALE_URL that cannot
#                answer yet. Unset: the keys step warns and workers fall back to it.
# Usage:  make build-all BRAND=acme DOMAIN=acme.example PKI_LAN_IP=192.168.1.10
# HEADSCALE_PUBLIC_DERP=true  ALSO list Tailscale's public DERP map in the pki node's
#                headscale. Default OFF: headscale's embedded relay only, so the mesh
#                starts and relays offline (docs/HEADSCALE-DERP.md). Same knob as the
#                builders' --headscale-public-derp and gen-provision-keys.sh's.
# Usage:  make build-all BRAND=acme DOMAIN=acme.example
BRAND     ?=
DOMAIN    ?=
HEADSCALE_URL ?=
HEADSCALE_PUBLIC_DERP ?=
PKI_LAN_IP ?=
# MESH_CONTROL_TRANSPORT=lan+onion|onion  OPT-IN mesh control over Tor
#                (docs/MESH-CONTROL-OVER-TOR.md): the x86/rpi5 builders bake tor + the
#                node-local relay; the keys step stamps the sticks. With MESH_CONTROL_
#                ONION_MINT=1 the control onion key is minted at KEYS time into
#                $(WORK_DIR)/mesh-control-onion (pki stick only; its secret key is
#                removed once the pki stick of the run holds it). Default lan:
#                nothing changes.
MESH_CONTROL_TRANSPORT ?=
MESH_CONTROL_ONION_MINT ?=
# The builder image carries no tor, so the docker leg of build-all/rebuild mints the
# control onion on THIS computer before it starts the container (tor on PATH, or
# MESH_CONTROL_TOR_IMAGE=<an image with tor> and docker), into the directory the
# container sees as /out/mesh-control-onion (build-all-roles.sh's default). ":" when
# there is nothing to mint.
MESH_CONTROL_HOST_MINT = $(if $(filter lan+onion onion,$(strip $(MESH_CONTROL_TRANSPORT))),$(if $(filter 1 true yes on,$(strip $(MESH_CONTROL_ONION_MINT))),bash ./scripts/mint-control-onion.sh "$(WORK_DIR)/mesh-control-onion",:),:)



# ── External CA (optional) ─────────────────────────────────────────────────────
# Point the cert generators at an EXISTING CA (cert + key) to use it as the
# issuer for every generated leaf/service cert instead of minting a fresh
# self-signed root. The generators (scripts/gen-provision-keys.sh /
# gen-keystores.sh) read these from the ENVIRONMENT, so they are exported below
# and forwarded into the Docker-dispatch re-invoke. Unset = self-signed root.
#   make ... CA_CERT=/path/ca.crt CA_KEY=/path/ca.key [CA_KEY_PASS=...]
# CA_KEY / CA_KEY_PASS are secrets — pass them on the command line / env, never
# commit them. They are forwarded but NEVER echoed by the build.
CA_CERT     ?=
CA_KEY      ?=
CA_KEY_PASS ?=
export CA_CERT CA_KEY CA_KEY_PASS

# BRAND_FLAGS — threaded into every builder invocation when BRAND is set.
# --config selects the profile; --cluster-domain (a real builder flag, so it
# overrides the sourced profile) applies the DOMAIN override.
BRAND_FLAGS :=
ifneq ($(strip $(BRAND)),)
BRAND_FLAGS += --config brands/$(BRAND).conf
endif
ifneq ($(strip $(DOMAIN)),)
BRAND_FLAGS += --cluster-domain $(DOMAIN)
endif

# ENV_FLAGS — the baked build ENV (test|prod), threaded into every builder
# invocation. --env is a real builder flag, so it overrides any profile default.
ENV_FLAGS := --env $(ENV)

# RELEASE_TAG — the published release (e.g. 0.5.0-beta.1) an ENV=prod build pins
# every first-party image to (#530). No default: `make prod RELEASE_TAG=...`. Threaded
# as --release-tag to the x86 and Pi builders, the two cluster-tree builders here.
RELEASE_TAG ?=
RELEASE_FLAGS := $(if $(strip $(RELEASE_TAG)),--release-tag $(RELEASE_TAG))

# BRAND_ENV — leading VAR=val env assignments for things the builders read from
# the profile/env rather than a CLI flag (the brand's own mesh control server).
BRAND_ENV :=
ifneq ($(strip $(HEADSCALE_URL)),)
BRAND_ENV += HEADSCALE_URL=$(HEADSCALE_URL)
endif
ifneq ($(strip $(PKI_LAN_IP)),)
BRAND_ENV += PKI_LAN_IP=$(PKI_LAN_IP)
endif
ifneq ($(strip $(HEADSCALE_PUBLIC_DERP)),)
BRAND_ENV += HEADSCALE_PUBLIC_DERP=$(HEADSCALE_PUBLIC_DERP)
endif
ifneq ($(strip $(MESH_CONTROL_TRANSPORT)),)
BRAND_ENV += MESH_CONTROL_TRANSPORT=$(MESH_CONTROL_TRANSPORT)
endif
ifneq ($(strip $(MESH_CONTROL_ONION_MINT)),)
BRAND_ENV += MESH_CONTROL_ONION_MINT=$(MESH_CONTROL_ONION_MINT)
endif
# Root SSH login toggle (empty => builder default 'no' = DISABLED). Only threaded when
# explicitly set, so every image stays hardened-by-default unless opted in.
ifneq ($(strip $(PERMIT_ROOT_LOGIN)),)
BRAND_ENV += PERMIT_ROOT_LOGIN=$(PERMIT_ROOT_LOGIN)
endif

# BRAND_PASS — brand make-vars forwarded into the in-container `make` re-invoke
# (the Docker dispatch path) so BRAND_FLAGS/BRAND_ENV are rebuilt identically
# inside the builder image. brands/ is mounted at /src/brands via -v $(CURDIR):/src.
BRAND_PASS := BRAND='$(BRAND)' DOMAIN='$(DOMAIN)' HEADSCALE_URL='$(HEADSCALE_URL)' HEADSCALE_PUBLIC_DERP='$(HEADSCALE_PUBLIC_DERP)' PKI_LAN_IP='$(PKI_LAN_IP)' MESH_CONTROL_TRANSPORT='$(MESH_CONTROL_TRANSPORT)' MESH_CONTROL_ONION_MINT='$(MESH_CONTROL_ONION_MINT)' HEADSCALE_PUBLIC_DERP='$(HEADSCALE_PUBLIC_DERP)' ENV='$(ENV)' RELEASE_TAG='$(RELEASE_TAG)' PERMIT_ROOT_LOGIN='$(PERMIT_ROOT_LOGIN)'

# ── Docker-vs-native dispatch ─────────────────────────────────────────────────
# IMAGE        the builder image tag (build it with `make docker-image`).
# HOST_UID/GID the invoking user — passed into the container so a NATIVE build
#              can chown the root-created artifacts back to them. A value that
#              arrives from the ENVIRONMENT (DOCKER_RUN's `-e HOST_UID=...`) or the
#              command line (build-menu.sh's sudo'd native run) wins; only an
#              unset/empty one falls back to `id -u`. It used to be a plain
#              `HOST_UID := $(shell id -u)`, which overrides the environment, so
#              inside the container the forwarded uid was replaced by root's 0 and
#              every Docker-dispatched build left its images, logs and work dirs
#              root:root (the reown chowned them to 0:0). `$(or)` keeps it
#              simply-expanded, so `id -u` runs once.
# SUDO         only `sudo` when NOT already root. Inside the container (root)
#              SUDO is empty, so the native scripts run sudo-free.
IMAGE    ?= hugmesh-builder
HOST_UID := $(or $(HOST_UID),$(shell id -u))
HOST_GID := $(or $(HOST_GID),$(shell id -g))
SUDO     := $(shell [ "$$(id -u)" = 0 ] || echo sudo)

# External-CA mount (Docker leg). CA_CERT/CA_KEY are HOST paths; only $(CURDIR)
# and $(WORK_DIR) are bind-mounted, so a CA outside the repo tree does NOT exist
# in-container — gen-keystores.sh validate_external_ca then exits 'CA not readable'
# and (pre-fix) build-all-roles.sh swallowed it into a warn, shipping keys WITHOUT
# the requested external CA. Mount each set CA file read-only at a fixed in-container
# path and pass THAT path as the env var, so external-CA builds work from any path.
# Unset = self-signed root: forward the (empty) env vars as before.
CA_DOCKER_MOUNTS :=
CA_DOCKER_ENV    := -e CA_CERT -e CA_KEY -e CA_KEY_PASS
ifneq ($(strip $(CA_CERT)),)
CA_DOCKER_MOUNTS += -v $(abspath $(CA_CERT)):/ca/ca.crt:ro
CA_DOCKER_ENV    := -e CA_CERT=/ca/ca.crt -e CA_KEY_PASS
ifneq ($(strip $(CA_KEY)),)
CA_DOCKER_MOUNTS += -v $(abspath $(CA_KEY)):/ca/ca.key:ro
CA_DOCKER_ENV    := -e CA_CERT=/ca/ca.crt -e CA_KEY=/ca/ca.key -e CA_KEY_PASS
endif
endif

# Launch the builder image: privileged (build_img needs /dev/loop + mount),
# repo at /src, output at /out, and the invoking uid/gid forwarded so the
# in-container NATIVE build can chown artifacts back to the host user.
# The four HUGMESH_SELINUX_* knobs (scripts/_selinux-policy-lib.sh) are forwarded by
# NAME: `-e VAR` passes the host value when set and nothing when unset, so the lib's
# defaults (permissive, modules on, type autodetected, gate inert) still apply.
# Without these, `HUGMESH_SELINUX_MODE=enforcing make x86-...` silently built permissive.
# SOURCE FREEZE + LATEST: a build runs for hours (a thick desktop took ~24 h) while other
# sessions switch branches in the live checkout, so /src is NOT the checkout: it is a private
# snapshot (scripts/snapshot-src.sh) made when the build starts, in $(WORK_DIR)/src-snapshots.
#   SRC_REF=origin/main   (default) the LATEST main, fetched first — newly generated images
#                         always track the newest source. Local edits are NOT included.
#   SRC_REF=worktree      freeze the CURRENT working tree instead (to build local changes).
#   SRC_REF=<any ref>     freeze that branch/tag/sha.
#   SRC_SNAPSHOT=0        old behaviour: mount the live checkout (the race comes back).
# SRC_MOUNT is RECURSIVE (=) so the copy is made when a build recipe expands DOCKER_RUN, never
# at parse time and never for a target that does not launch the builder.
SRC_SNAPSHOT ?= 1
SRC_REF      ?= origin/main
SRC_MOUNT     = $(if $(filter 1,$(SRC_SNAPSHOT)),$(shell '$(CURDIR)/scripts/snapshot-src.sh' '$(CURDIR)' '$(WORK_DIR)' '$(SRC_REF)'),$(CURDIR))
# HUGMESH_PORTAGE_SYNC=0 / HUGMESH_PORTAGE_MAX_AGE_H are read by scripts/sync-portage-tree.sh in
# the builder: every image refreshes the Gentoo tree in its chroot before emerging anything.
# SHARED_ASSETS_DIR=<host dir>  ONE persistent shared asset root for every build (stage3 seed cache, fleet
# distfiles, per-BOARD binpkg pools: docs/SHARED-BINPKG.md). Without it the builder's root is
# <WORK_DIR>/shared, so a loop that gives each target a fresh WORK_DIR starts every image from an EMPTY
# pool and recompiles the whole system. The dir is created here (never by docker, which would make it
# root-owned), mounted read-write at /shared and handed to the builder through HUGMESH_SHARED_ASSETS,
# which every builder already honours (scripts/_shared-assets-lib.sh). Unset = unchanged behaviour.
# One build at a time may write a pool (sa_pool_hold); a second concurrent build waits on that lock.
SHARED_ASSETS_DIR ?=
SHARED_DOCKER = $(if $(SHARED_ASSETS_DIR),$(shell mkdir -p '$(abspath $(SHARED_ASSETS_DIR))') -v '$(abspath $(SHARED_ASSETS_DIR))':/shared -e HUGMESH_SHARED_ASSETS=/shared,)
DOCKER_RUN = docker run --rm --privileged \
  -v $(SRC_MOUNT):/src -v $(WORK_DIR):/out -w /src \
  $(SHARED_DOCKER) \
  -e HUGMESH_PORTAGE_SYNC -e HUGMESH_PORTAGE_MAX_AGE_H \
  -e HOST_UID=$(HOST_UID) -e HOST_GID=$(HOST_GID) \
  -e STANDALONE_FLAGS -e STANDALONE_THIN_FLAGS -e STANDALONE_THICK_FLAGS \
  -e HUGMESH_SELINUX_MODE -e HUGMESH_SELINUX_MODULES -e HUGMESH_SELINUX_TYPE -e HUGMESH_SELINUX_ENFORCE_GATE \
  $(NVD_DOCKER) $(CA_DOCKER_MOUNTS) $(CA_DOCKER_ENV) $(IMAGE)

# ensure-image — build the builder image when it is missing OR stale (#854). docker-image
# stamps the image with a hash of Dockerfile.build and the files it COPYs; an image without
# that stamp, or with another recipe's, is rebuilt (Docker's layer cache keeps every layer
# before the first changed line). See scripts/ensure-builder-image.sh. The recipe line
# carries $(MAKE), so under `make -n` the check runs and the build is only printed.
ensure-image: ## build the builder image if it is missing or was built from another Dockerfile.build
	@'$(CURDIR)/scripts/ensure-builder-image.sh' '$(IMAGE)' -- $(MAKE) --no-print-directory docker-image

# chown-artifacts — after a NATIVE (root) build, hand the artifacts back to the
# invoking host user so host-side qemu/flash/read need no sudo. HOST_UID is set
# by DOCKER_RUN (the default path); on a bare host run it is the caller's own
# uid, so the chown is a harmless no-op.
#
# It is a shell FRAGMENT, not a recipe line: every NATIVE build recipe runs it
# through build-then-reown below, in the SAME shell as the build, so it runs
# whether the build succeeded or failed. As its own recipe line it ran only on
# success — make stops at the first failing line — so a failed build left
# everything it had made root-owned.
#
# It must NOT descend into a build system (<work dir>/snap-build-*/sysroot). It
# did (`chown -R ... "$(WORK_DIR)"`), and the next `--resume` built an image out
# of a tree the operator owned: every directory in it uid 1002, sshd and tor
# refusing to start, the build green (hugmesh-generator#659). The artifacts
# (.img/.iso/.fs.tar.xz/stage4, logs, keys, sessions/, shared/, isoroot, the
# locks) still go to the user; any directory named `sysroot` is pruned, at any
# depth, so a custom --build-subdir is covered too. `chown -h` changes a
# symlink itself rather than following it into the sysroot.
define chown-artifacts
[ -n "$(HOST_UID)" ] && $(SUDO) find "$(WORK_DIR)" -type d -name sysroot -prune -o -exec chown -h $(HOST_UID):$(HOST_GID) {} + 2>/dev/null || true
endef

# build-then-reown — one recipe line: run the build command $(1) in a subshell
# (so a loop's `|| exit 1` ends only the subshell), then reown the artifacts
# whatever its status was, then exit with that status. Use it as
# `@$(call build-then-reown,<build command>)`; a literal comma in the command
# would split the argument, so keep commas inside variables.
define build-then-reown
rc=0; ( $(1) ) || rc=$$?; $(chown-artifacts); exit $$rc
endef

# RPi5/RPi4/RPi3 board axis (--board rpi5|rpi4|rpi3 on build-rpi5-stage4.sh; ONE
# builder, extended with a board table rather than a separate script — all
# three share the Raspberry Pi Foundation boot model closely enough). Default
# rpi5 keeps every existing `make rpi` / `make rpi-<role>` invocation 100%
# unaffected. RPI_BOARD=rpi3 is DESKTOP-ONLY (1GB RAM) — the builder
# hard-errors if combined with any role but desktop, so `make rpi-desktop
# RPI_BOARD=rpi3` is the only valid rpi3 single-role invocation (the bare
# `rpi` 3-role fleet target, which never includes desktop, would hard-error on
# its very first role with RPI_BOARD=rpi3 — use rpi-desktop instead).
RPI_BOARD ?= rpi5

# Native build commands (run as-is inside the container or on local Gentoo).
# BRAND_ENV prefixes the brand's own-mesh env (HEADSCALE_URL); BRAND_FLAGS adds
# --config brands/<BRAND>.conf (+ --cluster-domain DOMAIN). build-all-roles.sh
# passes BRAND_FLAGS through to BOTH builders via its "$@" passthrough.
RPI := $(BRAND_ENV) $(SUDO) ./build-rpi5-stage4.sh -w $(WORK_DIR) -j $(JOBS) --board $(RPI_BOARD) $(IMG_FLAGS) $(ENV_FLAGS) $(RELEASE_FLAGS) $(BRAND_FLAGS)
X86 := $(BRAND_ENV) $(SUDO) ./build-x86-host-stage4.sh -w $(WORK_DIR) -j $(JOBS) $(IMG_FLAGS) $(ENV_FLAGS) $(RELEASE_FLAGS) $(BRAND_FLAGS)
FRITE_BUILD := $(BRAND_ENV) $(SUDO) ./build-frite-stage4.sh -w $(WORK_DIR) -j $(JOBS) $(IMG_FLAGS) $(ENV_FLAGS) $(BRAND_FLAGS)
JETSON_BUILD := $(BRAND_ENV) $(SUDO) ./build-jetson-stage4.sh -w $(WORK_DIR) -j $(JOBS) $(IMG_FLAGS) $(ENV_FLAGS) $(BRAND_FLAGS)
ORANGEPI5_BUILD := $(BRAND_ENV) $(SUDO) ./build-orangepi5-stage4.sh -w $(WORK_DIR) -j $(JOBS) $(IMG_FLAGS) $(ENV_FLAGS) $(BRAND_FLAGS)
ORANGEPIZERO2_BUILD := $(BRAND_ENV) $(SUDO) ./build-orangepi-zero2-stage4.sh -w $(WORK_DIR) -j $(JOBS) $(IMG_FLAGS) $(ENV_FLAGS) $(BRAND_FLAGS)
ORANGEPIZERO2W_BUILD := $(BRAND_ENV) $(SUDO) ./build-orangepi-zero2w-stage4.sh -w $(WORK_DIR) -j $(JOBS) $(IMG_FLAGS) $(ENV_FLAGS) $(BRAND_FLAGS)
ORANGEPIZERO3_BUILD := $(BRAND_ENV) $(SUDO) ./build-orangepi-zero3-stage4.sh -w $(WORK_DIR) -j $(JOBS) $(IMG_FLAGS) $(ENV_FLAGS) $(BRAND_FLAGS)
ORANGEPI3LTS_BUILD := $(BRAND_ENV) $(SUDO) ./build-orangepi3-lts-stage4.sh -w $(WORK_DIR) -j $(JOBS) $(IMG_FLAGS) $(ENV_FLAGS) $(BRAND_FLAGS)
ORANGEPI4LTS_BUILD := $(BRAND_ENV) $(SUDO) ./build-orangepi4-lts-stage4.sh -w $(WORK_DIR) -j $(JOBS) $(IMG_FLAGS) $(ENV_FLAGS) $(BRAND_FLAGS)
ALL := $(ROLESET_ENVVARS) $(PENTEST_ENVVARS) $(BRAND_ENV) $(SUDO) $(NVD_ENV) ./scripts/build-all-roles.sh -j $(JOBS) -w $(WORK_DIR) $(ENV_FLAGS) $(BRAND_FLAGS)

RPI_ROLES := pki backend frontend
# --ram-gb for a Pi / Orange Pi NODE target, only when RAM_GB is set.
RAM_FLAGS = $(if $(RAM_GB),--ram-gb $(RAM_GB))
# X86_ROLE_LIST: the role list the local `x86` target loops over. Deliberately NOT
# named X86_ROLES: that is a build-all-roles.sh ENV KNOB (see ROLESET_ENVVARS) and
# a same-named := make-var would shadow a user's `X86_ROLES=... make build-all`.
X86_ROLE_LIST := pki backend frontend backend-gpu
# X86_EVERY_ROLE: the FULL documented x86 matrix (nodes + omnibus + edge-ai +
# the client devices + the standalone desktops, incl. the UNAFFILIATED plain
# Gentoo one) — what `make build-everything` threads through
# build-all-roles.sh's X86_ROLES knob. omnibus is listed FIRST on purpose
# (issue #46): X86_ROLES is consumed in order, every x86 role shares the
# snap-build-x86 binpkg pool, and the most package-complete image must fill
# that pool before the roles that reuse it are queued.
X86_EVERY_ROLE := omnibus pki backend frontend backend-gpu edge-ai laptop chromebook desktop standalone-thin standalone-thick standalone-unaffiliated

# Libre Computer Le/La Frite LIGHT-DESKTOP client image (Amlogic arm64).
#   FRITE_BOARD   = la-frite (DEFAULT) | le-potato | sweet-potato
#   FRITE_FLAVOR  = both (DEFAULT) | live | installer
#   FRITE_DESKTOP = light (DEFAULT, the lean LXDE set) | none (headless)
FRITE_BOARD   ?= la-frite
FRITE_FLAVOR  ?= both
FRITE_DESKTOP ?= light
FRITE_PASS    := FRITE_BOARD='$(FRITE_BOARD)' FRITE_FLAVOR='$(FRITE_FLAVOR)' FRITE_DESKTOP='$(FRITE_DESKTOP)'

# NVIDIA Jetson Orin (Tegra234 arm64) edge-AI platform — EXPERIMENTAL (hardware
# validation pending; see specs-jetson/README.md). FRITE-style vars:
#   JETSON_ROLE          = edge-ai (DEFAULT, headline) | backend-gpu | omnibus | desktop
#   JETSON_BOARD         = orin-nano (DEFAULT) | orin-nano-4gb | orin-nx-8gb | orin-nx-16gb
#   JETSON_KERNEL_FLAVOR = mainline (DEFAULT, the only one that builds — NO CUDA);
#                          l4t is parsed but the builder exits 1 on it by design
JETSON_ROLE          ?= edge-ai
JETSON_BOARD         ?= orin-nano
JETSON_KERNEL_FLAVOR ?= mainline
JETSON_PASS := JETSON_ROLE='$(JETSON_ROLE)' JETSON_BOARD='$(JETSON_BOARD)' \
               JETSON_KERNEL_FLAVOR='$(JETSON_KERNEL_FLAVOR)'

# Orange Pi 5 / Orange Pi 5 Plus (Rockchip RK3588/RK3588S arm64) — EXPERIMENTAL
# (hardware validation pending; see specs-orangepi5/README.md). FRITE-style
# vars: a single dedicated platform, ONE role (a client desktop — no cluster-
# node concept), so just --board and --flavor, no --role/--desktop knob.
#   ORANGEPI5_BOARD  = orange-pi-5-plus (DEFAULT) | orange-pi-5 | rock-5b | nanopc-t6
#   ORANGEPI5_FLAVOR = both (DEFAULT) | live | installer
ORANGEPI5_BOARD  ?= orange-pi-5-plus
ORANGEPI5_FLAVOR ?= both
ORANGEPI5_PASS   := ORANGEPI5_BOARD='$(ORANGEPI5_BOARD)' ORANGEPI5_FLAVOR='$(ORANGEPI5_FLAVOR)'

# Orange Pi Zero 2 (Allwinner H616 arm64) — EXPERIMENTAL (hardware validation
# pending; see specs-orangepi-zero2/README.md). A HEADLESS APPLIANCE, not a
# desktop client — no --board axis (one board), no --role/--desktop knob (one
# role: "appliance"), just --flavor. Mirrors the frite/orangepi5 single-
# dedicated-platform pattern.
#   ORANGEPIZERO2_FLAVOR = both (DEFAULT) | live | installer
ORANGEPIZERO2_FLAVOR ?= both
ORANGEPIZERO2_PASS    := ORANGEPIZERO2_FLAVOR='$(ORANGEPIZERO2_FLAVOR)'

# Orange Pi Zero 2W (Allwinner H618 arm64) — EXPERIMENTAL (hardware validation
# pending; see specs-orangepi-zero2w/README.md). A HEADLESS APPLIANCE, not a
# desktop client — no --board axis (one board), no --role/--desktop knob (one
# role: "appliance"), just --flavor. Mirrors the orangepizero2 single-
# dedicated-platform pattern (its H616 template sibling).
#   ORANGEPIZERO2W_FLAVOR = both (DEFAULT) | live | installer
ORANGEPIZERO2W_FLAVOR ?= both
ORANGEPIZERO2W_PASS    := ORANGEPIZERO2W_FLAVOR='$(ORANGEPIZERO2W_FLAVOR)'

# Orange Pi Zero 3 (Allwinner H618 arm64) — EXPERIMENTAL (hardware validation
# pending; see specs-orangepi-zero3/README.md). A HEADLESS APPLIANCE, not a
# desktop client — no --board axis (one board), no --role/--desktop knob (one
# role: "appliance"), just --flavor. Mirrors the orangepizero2/orangepizero2w
# single-dedicated-platform pattern (the Zero 2W is its same-SoC H618 template).
#   ORANGEPIZERO3_FLAVOR = both (DEFAULT) | live | installer
ORANGEPIZERO3_FLAVOR ?= both
ORANGEPIZERO3_PASS    := ORANGEPIZERO3_FLAVOR='$(ORANGEPIZERO3_FLAVOR)'

# Orange Pi 3 LTS (Allwinner H6 arm64) — EXPERIMENTAL (hardware validation
# pending; see specs-orangepi3-lts/README.md). A HEADLESS APPLIANCE, not a
# desktop client — no --board axis (one board), no --role/--desktop knob (one
# role: "appliance"), just --flavor. Mirrors the orangepizero2
# single-dedicated-platform pattern (the Zero 2 is its sunxi template; note
# this board boots the PLAIN Orange Pi 3's mainline DTB/defconfig — mainline
# has no -lts variant, see the README).
#   ORANGEPI3LTS_FLAVOR = both (DEFAULT) | live | installer
ORANGEPI3LTS_FLAVOR ?= both
ORANGEPI3LTS_PASS    := ORANGEPI3LTS_FLAVOR='$(ORANGEPI3LTS_FLAVOR)'

# Orange Pi 4 LTS (Rockchip RK3399 arm64) — EXPERIMENTAL (hardware validation
# pending; see specs-orangepi4-lts/README.md). A LIGHT DESKTOP client, NOT an
# appliance: the mainline DTB it boots has an enabled Mali-T860 GPU + HDMI, so
# this follows the orangepi5 desktop taxonomy. But like the appliances it has
# NO --board axis (mainline ships one Orange Pi RK3399 DTB/defconfig for the
# whole 4/4B/4 LTS family), and like orangepi5 it has no --desktop toggle (one
# role, no headless variant). So: just --flavor.
#   ORANGEPI4LTS_FLAVOR = both (DEFAULT) | live | installer
ORANGEPI4LTS_FLAVOR ?= both
ORANGEPI4LTS_PASS    := ORANGEPI4LTS_FLAVOR='$(ORANGEPI4LTS_FLAVOR)'

.DEFAULT_GOAL := help
.PHONY: help menu kind-doctor kind-doctor-test mesh-node-up mesh-node-down mesh-node-status mesh-node-logs go-live go-live-menu clean build-all build-everything matrix-check inventory-check template-drift-check image-inventory pentest pentest-seed rebuild \
        rpi x86 omnibus prebuild-binaries frite frite-live frite-installer jetson orangepi5 orangepi5-live orangepi5-installer \
        orangepizero2 orangepizero2-live orangepizero2-installer \
        orangepizero2w orangepizero2w-live orangepizero2w-installer \
        orangepizero3 orangepizero3-live orangepizero3-installer \
        orangepi3-lts orangepi3-lts-live orangepi3-lts-installer \
        orangepi4-lts orangepi4-lts-live orangepi4-lts-installer \
        phone-plan phone-detect phone-fetch phone-flash phone-mdm-enroll phone-attest phone-enroll phone-profile phone-rotate-profile-pass phone-remove-profile phone-ingest phone-status phone-wizard \
        quest-plan quest-detect quest-mdm-enroll quest-enroll quest-ingest quest-status quest-wizard \
        deploy-plan deploy-apply deploy-status deploy-destroy \
        flash qemu qemu-rpi qemu-x86 qemu-matrix qemu-matrix-enumerate qemu-mesh qemu-mesh-enumerate \
        qemu-mirror qemu-mirror-list qemu-mirror-down \
        playwright-deps e2e e2e-list ci ci-quick docker-image ensure-image image-gen-docker-image \
        docker docker-build local prod \
        stack-clone stack-mastodon-env stack-m2-bootstrap stack-certs stack-phpbb-config stack-build stack-up stack-halt stack-down stack-logs stack-ps stack-route-access-reconcile stack-e2e stack-e2e-list \
        stack-onion stack-e2e-tor stack-e2e-tor-domains stack-tor-mechanism-check \
        kind-images kind-up kind-e2e kind-e2e-mfa kind-mfa-posture kind-down kind-honesty \
        kind-metrics-check kind-addon-check node-network-check kind-tor kind-tor-down kind-tor-status kind-e2e-tor kind-tor-check \
        view view-list view-stop view-trust view-untrust view-honesty \
        scan-hardware sessions-list sessions-show sessions-artifacts sessions-delete

help: ## list targets
	@grep -hE '^[a-zA-Z0-9_.+-]+:.*?## ' $(MAKEFILE_LIST) \
	  | awk 'BEGIN{FS=":.*?## "}{printf "  \033[36m%-20s\033[0m %s\n",$$1,$$2}'
	@echo
	@echo "  Build path: DEFAULT = Docker (no host sudo, no host toolchain)."
	@echo "              NATIVE=1 = local Gentoo (sudo only when not root)."
	@echo "  Run 'make docker-image' once before the first Docker build (LONG)."
	@echo
	@echo "  Branding:   make build-all BRAND=acme DOMAIN=acme.example"
	@echo "              (-> --config brands/acme.conf; its own domain + mesh;"
	@echo "               optional HEADSCALE_URL=https://hs.acme.example). See brands/README.md."
	@echo "  Build ENV:  ENV=test (DEFAULT, baked) = LAN-only (cluster wildcard DNS; no"
	@echo "              Cloudflare/OAuth/SMTP). ENV=prod = real public domain (announced)."
	@echo "              Shortcuts:  make local   (ENV=test BRAND=local -> hugmesh.test)"
	@echo "                          make prod RELEASE_TAG=0.5.0-beta.1   (ENV=prod, real domain — creds from keys USB)"
	@echo "  Output:     products land in ./out (WORK_DIR=$(CURDIR)/out; local + gitignored)."
	@echo "              Per-arch build trees: ./out/snap-build-pi5 + ./out/snap-build-x86"
	@echo "              + ./out/snap-build-frite + ./out/snap-build-jetson + ./out/snap-build-orangepi5"
	@echo "              + ./out/snap-build-orangepizero2 + ./out/snap-build-orangepizero2w"
	@echo "              + ./out/snap-build-orangepizero3 + ./out/snap-build-orangepi3-lts"
	@echo "              + ./out/snap-build-orangepi4-lts"
	@echo "              (never share a sysroot)."
	@echo "  Platforms:  rpi (3 cluster roles + rpi-desktop client; RPI_BOARD=rpi5 [DEFAULT] | rpi4 | rpi3 [desktop-only];"
	@echo "              rpi-omnibus RAM_GB=16 = every cluster role on ONE 16 GB Pi 5) |"
	@echo "              x86 (nodes+omnibus+edge-ai+clients+standalone) |"
	@echo "              frite (arm64 light desktop) | jetson (arm64 Tegra edge-AI — EXPERIMENTAL,"
	@echo "              JETSON_ROLE=edge-ai|backend-gpu|omnibus|desktop, hardware validation pending) |"
	@echo "              orangepi5 (arm64 Rockchip RK3588/RK3588S light desktop — EXPERIMENTAL,"
	@echo "              ORANGEPI5_BOARD=orange-pi-5-plus|orange-pi-5|rock-5b|nanopc-t6, hardware validation pending;"
	@echo "              cluster nodes: orangepi5-pki|-backend|-frontend|-omnibus RAM_GB=4|8|16|32,"
	@echo "              installer only — EXPERIMENTAL) |"
	@echo "              orangepizero2 (arm64 Allwinner H616 HEADLESS APPLIANCE — EXPERIMENTAL,"
	@echo "              no desktop mode ever — see specs-orangepi-zero2/README.md, hardware validation pending) |"
	@echo "              orangepizero2w (arm64 Allwinner H618 HEADLESS APPLIANCE — EXPERIMENTAL,"
	@echo "              no desktop mode ever, NO onboard Ethernet — see specs-orangepi-zero2w/README.md,"
	@echo "              hardware validation pending) |"
	@echo "              orangepizero3 (arm64 Allwinner H618 HEADLESS APPLIANCE — EXPERIMENTAL,"
	@echo "              no desktop mode ever, onboard GbE back — see specs-orangepi-zero3/README.md,"
	@echo "              hardware validation pending) |"
	@echo "              orangepi3-lts (arm64 Allwinner H6 HEADLESS APPLIANCE — EXPERIMENTAL,"
	@echo "              no desktop mode, boots the PLAIN OPi3 mainline DTB/defconfig, USB-Ethernet-"
	@echo "              first — see specs-orangepi3-lts/README.md, hardware validation pending) |"
	@echo "              orangepi4-lts (arm64 Rockchip RK3399 LIGHT DESKTOP — EXPERIMENTAL,"
	@echo "              single board, Mali-T860/panfrost, boots the shared mainline Orange Pi"
	@echo "              RK3399 DTB — see specs-orangepi4-lts/README.md, hardware validation pending;"
	@echo "              orangepi4-lts-frontend = its one cluster node role — 4 GB RAM, no omnibus)."
	@echo "  Omnibus:    make omnibus [OMNIBUS_PLATFORM=x86 (DEFAULT) | rpi | orangepi5] RAM_GB=N"
	@echo "              (one node running every cluster role; Pi 5/Orange Pi 5 need RAM_GB=16 or more)."
	@echo "  Matrix:     make build-everything = the FULL documented matrix (honors ENV);"
	@echo "              make matrix-check = dry-run validate every role/flag combo via the"
	@echo "              builders' --print-plan (no root, no writes; tests/build-matrix/check.sh)."
	@echo "              make inventory-check = prove the committed FULL image inventory"
	@echo "              (docs/IMAGE-INVENTORY.md — every advertised image x which channels"
	@echo "              can express it) still matches all six channels (dry-run;"
	@echo "              tests/build-matrix/inventory-check.sh)."

menu: ## interactive console menu to build images (progress + quit-without-stopping)
	@bash scripts/build-menu.sh

# ── Local Docker mesh (the wizard's fourth choice — builds NO image) ────────────
# A first-class NON-BUILD face for the fourth choice: run a mesh node on THIS machine
# in Docker via the SAME Qt-free entrypoint the Studio wizard/tray drive
# (core/local_mesh.py), reusing the shipped docker-compose.mesh.yml overlay. No image
# is emitted. AUTHKEY_FILE holds the tailnet/headscale auth key (keeps it off the argv).
mesh-node-up: ## run a Local Docker mesh node on THIS machine (AUTHKEY_FILE=… [NODE_NAME=…] [LOGIN_SERVER=…])
	@PYTHONPATH=studio python3 -m hugmesh_studio.core.local_mesh up --authkey-file "$(AUTHKEY_FILE)" $(if $(NODE_NAME),--node-name "$(NODE_NAME)") $(if $(LOGIN_SERVER),--login-server "$(LOGIN_SERVER)") --generator-dir .

mesh-node-down: ## stop the Local Docker mesh node on THIS machine
	@PYTHONPATH=studio python3 -m hugmesh_studio.core.local_mesh down --generator-dir .

mesh-node-status: ## show whether the Local Docker mesh node is running
	@PYTHONPATH=studio python3 -m hugmesh_studio.core.local_mesh status --generator-dir .

mesh-node-logs: ## tail the Local Docker mesh node's container logs
	@PYTHONPATH=studio python3 -m hugmesh_studio.core.local_mesh logs --generator-dir .

# ── Studio headless faces (Qt-free — the GUI is a thin face over these) ─────────
# The wizard HardwarePage's probe and the Welcome page's build-session history,
# via the same `python -m hugmesh_studio` flag channel as --print-command (#49).
scan-hardware: ## probe THIS machine (CPU/GPU/Wi-Fi/BT) + recommended build settings (JSON=1)
	@PYTHONPATH=studio python3 -m hugmesh_studio --scan-hardware $(if $(JSON),--json)

sessions-list: ## recorded build sessions, one line each: id, date, roles, status, artifacts (JSON=1)
	@PYTHONPATH=studio python3 -m hugmesh_studio --list-sessions $(if $(JSON),--json)

sessions-show: ## one build session's full record (ID=… [JSON=1])
	@PYTHONPATH=studio python3 -m hugmesh_studio --show-session "$(ID)" $(if $(JSON),--json)

sessions-artifacts: ## one build session's artifact files (ID=… [JSON=1])
	@PYTHONPATH=studio python3 -m hugmesh_studio --session-artifacts "$(ID)" $(if $(JSON),--json)

sessions-delete: ## delete a session record — refuses without YES=1 (ID=… YES=1 [ARTIFACTS=1])
	@PYTHONPATH=studio python3 -m hugmesh_studio --delete-session "$(ID)" $(if $(YES),--yes) $(if $(ARTIFACTS),--delete-artifacts)

# ── Local Docker mesh FROM SCRATCH (generate creds + start a superadmin mesh) ────
# The "generate & start a NEW local mesh from scratch" path: mint ALL credentials
# (gen-cluster-secrets.sh + gen-provision-keys.sh) then bring up the FULL platform
# stack (make stack-up) seeded with a fresh superadmin, plus the mesh overlay in prod.
# Drives the SAME Qt-free object graph the Studio dialog + ncurses menu use
# (core/local_mesh_bootstrap.py) — it composes the gen scripts + LocalStackNode +
# LocalMeshNode and adds NO new compose invocation. Builds NO image. NON-destructive:
# `plan` only previews; `up` is the explicit action (prod TTY-confirms, no bypass).
# Knobs: ENV=test|prod, SOCIAL=1, SUPERADMIN=…, CLUSTER_DOMAIN=…, AUTHKEY_FILE=…,
# OWN_CASDOOR_DOMAINS="team.example shop.example" (#47 — each named domain runs its
# OWN Casdoor; unnamed domains keep the superdomain default, nothing threads).
_MESH_BOOTSTRAP_ARGS = --env "$(ENV)" $(if $(strip $(SOCIAL)),--social) \
  $(if $(SUPERADMIN),--superadmin-username "$(SUPERADMIN)") \
  $(if $(CLUSTER_DOMAIN),--cluster-domain "$(CLUSTER_DOMAIN)") \
  $(foreach d,$(OWN_CASDOOR_DOMAINS),--own-casdoor-domain "$(d)") \
  $(if $(OUT_DIR),--out "$(OUT_DIR)") \
  $(if $(AUTHKEY_FILE),--authkey-file "$(AUTHKEY_FILE)") \
  $(if $(NODE_NAME),--node-name "$(NODE_NAME)") \
  $(if $(LOGIN_SERVER),--login-server "$(LOGIN_SERVER)") \
  --generator-dir .

mesh-bootstrap-plan: ## preview a from-scratch local mesh (creds + stack it WOULD start; no side effects)
	@PYTHONPATH=studio python3 -m hugmesh_studio.core.local_mesh_bootstrap plan $(_MESH_BOOTSTRAP_ARGS)

mesh-bootstrap-up: ## GENERATE creds + START a NEW superadmin local mesh from scratch (explicit; prod TTY-confirms)
	@PYTHONPATH=studio python3 -m hugmesh_studio.core.local_mesh_bootstrap up $(_MESH_BOOTSTRAP_ARGS)

mesh-bootstrap-down: ## stop the from-scratch local mesh (stack + overlay)
	@PYTHONPATH=studio python3 -m hugmesh_studio.core.local_mesh_bootstrap down $(_MESH_BOOTSTRAP_ARGS)

mesh-bootstrap-status: ## show whether the from-scratch local mesh (stack + overlay) is running
	@PYTHONPATH=studio python3 -m hugmesh_studio.core.local_mesh_bootstrap status $(_MESH_BOOTSTRAP_ARGS)

## ── build ─────────────────────────────────────────────────────────────
# Every build target dispatches: NATIVE unset -> re-invoke inside the builder
# container (which sets NATIVE=1, WORK_DIR=/out); NATIVE set -> run the scripts
# directly (the container's root path, or an explicit local-Gentoo run).

clean: ## wipe the work dir (forces a from-scratch rebuild)
	$(SUDO) rm -rf "$(WORK_DIR)"

build-all: ## build the DEFAULT fleet: 3 Pi + x86 pki/backend/frontend/backend-gpu (--resume reuses sysroots)
ifndef NATIVE
	$(MAKE) ensure-image
	$(MESH_CONTROL_HOST_MINT)
	$(DOCKER_RUN) make build-all NATIVE=1 WORK_DIR=/out RESUME='$(RESUME)' IMG_FLAGS='$(IMG_FLAGS)' JOBS=$(JOBS) $(BRAND_PASS) $(PENTEST_ENVVARS) $(ROLESET_ENVVARS)
else
	$(call build-then-reown,$(ALL) $(RESUME))
endif

pentest: ## run the OWASP pen-test harness only (no image build); PENTEST_SCAN/ENV/PIPELINE knobs; SCA needs NVD_API_KEY_FILE
	@echo "==> Pen-test (build option): env=$(PENTEST_ENV) scan=$(PENTEST_SCAN) pipeline=$(PENTEST_PIPELINE)"
	@[ -n "$(strip $(NVD_API_KEY_FILE))" ] || echo "==> NOTE: no NVD_API_KEY_FILE — the SCA step (OWASP Dependency-Check) needs an activated NVD API key; see docs/NVD-API-KEY.md"
	PENTEST_ONLY=1 PENTEST=1 PENTEST_ENV='$(PENTEST_ENV)' PENTEST_SCAN='$(PENTEST_SCAN)' \
	  PENTEST_PIPELINE='$(PENTEST_PIPELINE)' SKIP_KEYS=1 SKIP_X86=1 \
	  $(SUDO) $(NVD_ENV) ./scripts/build-all-roles.sh -w $(WORK_DIR)

# pentest-seed is the SEED_CMD target env/compose.env + env/local.env invoke
# (`make -C '$(GEN_DIR)' pentest-seed ...`) from run-pentest.sh's step_seed(). It
# is a thin delegate to the real seeder, tests/pentest/seed-personas.sh, which
# wraps tests/qemu/seed-accounts.sh to mint the ATTACKER + LOAD personas and
# write their bearer tokens to the seed-tokens file ZAP/k6 read. Casdoor admin
# creds (CASDOOR_ADMIN_USER/_PASS) and the throwaway pool password
# (PENTEST_SEED_PASSWORD) are inherited straight from the calling environment
# (CI variables / key-USB) — never pass secrets as make command-line vars.
pentest-seed: ## seed pen-test ATTACKER + LOAD personas (delegates to tests/pentest/seed-personas.sh)
	@echo "==> Pen-test seed: CASDOOR_URL=$(CASDOOR_URL)$(if $(strip $(CASDOOR_BRAND_B_URL)), CASDOOR_BRAND_B_URL=$(CASDOOR_BRAND_B_URL),)"
	$(if $(strip $(CASDOOR_URL)),CASDOOR_URL='$(CASDOOR_URL)') \
	$(if $(strip $(CASDOOR_BRAND_B_URL)),CASDOOR_BRAND_B_URL='$(CASDOOR_BRAND_B_URL)') \
	$(if $(strip $(PENTEST_TOKENS_ENV)),PENTEST_TOKENS_ENV='$(PENTEST_TOKENS_ENV)') \
	  bash tests/pentest/seed-personas.sh

local: ## build the LAN .test fleet (ENV=test, BRAND=local -> hugmesh.test; no internet)
	@echo "==> LOCAL build: ENV=test, brand=local (hugmesh.test). LAN-only — no public"
	@echo "    internet, no Cloudflare, no OAuth/SMTP. Cluster wildcard DNS serves *.hugmesh.test."
	@echo "    After boot, point your router/clients DNS at the backend node:53 (see docs/LOCAL-TESTING.md)."
	$(MAKE) build-all ENV=test BRAND=local

prod: ## build the PROD fleet (ENV=prod, REAL domain; RELEASE_TAG=<release> required) — announced; creds from the keys USB
	@echo -e "\033[1;31m==> PROD build: ENV=prod. This bakes the REAL public domain and expects"
	@echo -e "    Cloudflare/OAuth/SMTP creds from the keys USB. For a LAN test use 'make local'.\033[0m"
	@[ -n "$(strip $(RELEASE_TAG))" ] || { echo "ERROR: make prod needs RELEASE_TAG=<published release>, e.g. make prod RELEASE_TAG=0.5.0-beta.1 (#530: every first-party image is pinned to it)" >&2; exit 1; }
	$(MAKE) build-all ENV=prod RELEASE_TAG='$(RELEASE_TAG)'

# go-live wizard — DEV PREVIEW of the on-device superadmin go-live wizard. This
# is the repo-side CLI op (the thin front-end pattern in Makefile form) over the
# SHARED driver at specs/usr/sbin/hugmesh-go-live. It runs the driver's
# `plan` (a DRY-RUN — it NEVER flips posture) against the repo copies, sandboxed
# with GL_ETC_HUGMESH pointing at a scratch dir so it can NEVER read/write the
# host's /etc/hugmesh. On a real node you run `hugmesh-go-live` directly;
# the marker/posture switch is on-device only (see docs/GO-LIVE-WIZARD.md).
#   make go-live                                  # preview byo-domain for DOMAIN
#   make go-live PROVIDER=byo-domain DOMAIN=acme.example INGRESS_IP=203.0.113.10
GOLIVE_PROVIDER ?= $(if $(strip $(PROVIDER)),$(PROVIDER),byo-domain)
GOLIVE_DOMAIN   ?= $(if $(strip $(DOMAIN)),$(DOMAIN),hugmesh.net)
GOLIVE_OUT      ?= $(WORK_DIR)/go-live
go-live: ## preview the on-device go-live wizard (DRY-RUN plan; PROVIDER=/DOMAIN=/INGRESS_IP= knobs)
	@echo "==> go-live wizard PREVIEW (dry-run; posture is NEVER touched here)"
	@mkdir -p '$(GOLIVE_OUT)/etc' '$(GOLIVE_OUT)/out'
	GL_ETC_HUGMESH='$(GOLIVE_OUT)/etc' \
	GL_PROVIDERS_LIB='$(CURDIR)/specs/usr/lib/hugmesh/go-live-providers.sh' \
	  bash specs/usr/sbin/hugmesh-go-live plan \
	    --provider '$(GOLIVE_PROVIDER)' --domain '$(GOLIVE_DOMAIN)' \
	    --out-dir '$(GOLIVE_OUT)/out' \
	    $(if $(strip $(INGRESS_IP)),--ingress-ip '$(INGRESS_IP)') \
	    $(if $(strip $(TUNNEL_CNAME)),--tunnel-cname '$(TUNNEL_CNAME)')
	@echo "==> emitted under $(GOLIVE_OUT)/out (preview only). Real go-live is on-device."

# go-live-menu — DEV PREVIEW of the on-device ncurses/whiptail CONSOLE front-end
# (specs/usr/sbin/hugmesh-go-live-menu), the thin successor of the removed
# #286 whiptail UX. It carries NO wizard logic: every action is a subcommand of
# the SAME shared driver `make go-live` previews. It runs under the identical
# GL_ETC_HUGMESH sandbox so it can NEVER read/write the host's
# /etc/hugmesh. On a real node you run `hugmesh-go-live-menu` directly.
go-live-menu: ## preview the on-device go-live CONSOLE menu (ncurses front-end; sandboxed)
	@echo "==> go-live console menu PREVIEW (dry-run sandbox; host posture is NEVER touched)"
	@mkdir -p '$(GOLIVE_OUT)/etc' '$(GOLIVE_OUT)/out'
	GL_ETC_HUGMESH='$(GOLIVE_OUT)/etc' \
	GL_DRIVER='$(CURDIR)/specs/usr/sbin/hugmesh-go-live' \
	GL_PROVIDERS_LIB='$(CURDIR)/specs/usr/lib/hugmesh/go-live-providers.sh' \
	GL_OUT_DIR='$(GOLIVE_OUT)/out' \
	  bash specs/usr/sbin/hugmesh-go-live-menu

# ── MDM phone wizard (onboarding form — builds NO image) ──────────────
# Thin delegates to the ONE driver, scripts/phone-wizard.sh: flash a USB-
# connected Google Pixel with VERIFIED GrapheneOS, enroll it in the brand's
# tailnet, provision the escrowed enterprise profile, emit the device-registry
# ingest record. HOST-SIDE ONLY — deliberately NEVER dispatched into the
# builder container: the driver needs the host's USB bus (adb/fastboot) and a
# real TTY for its typed-serial destructive gates. Default posture is dry-run/
# read-only (plan/detect/status); the state-changing verbs stay gated INSIDE
# the driver (flash: typed-serial confirm on a TTY; non-TTY needs BOTH YES=1
# AND SERIAL=). Secrets follow the mesh-node-up custody pattern: AUTHKEY_FILE=
# and PASS_FILE= forward file PATHS only — no secret ever rides argv.
# Knobs (forwarded only when set; PHONE_ROLE, because ROLE is the build knob):
#   SERIAL= CODENAME= CHANNEL= GRAPHENE_VERSION= OUT_DIR= KEYS_DIR=
#   LOGIN_SERVER= AUTHKEY_FILE= PASS_FILE= DEVICE_ID= SUPERDOMAIN= PHONE_ROLE=
#   PROFILE_NAME= TAILSCALE_APK= APK_SIGNER_SHA256= INGEST_URL= CLIENT_CERT=
#   CLIENT_KEY= CA= INTERNAL_TOKEN_FILE= HEADWIND_APK= HEADWIND_SIGNER_SHA256=
#   HEADWIND_URL= AUDITOR_APK= AUDITOR_SIGNER_SHA256= ATTESTATION_URL=
#   YES=1 FORCE=1 FORCE_FWUPD=1 RESOLVE=1 SHOW_AUTHKEY=1
PHONE_WORK_DIR ?= $(WORK_DIR)/phone-wizard
# Exported so bash — not Make — performs the substitution below: a value with
# an embedded ", `, or $(...) (e.g. a spoofed USB device serial) is inserted
# by the shell as an inert string via "$$VAR", instead of being spliced by
# Make as literal recipe text that /bin/sh would re-parse as shell syntax.
# This custody applies to the BOOLEAN flags and PLAN_VERB too: they are read
# via the shell ($${YES:+--yes}, $${PLAN_VERB}, and the phone-flash SERIAL
# guard's [ -n "$$SERIAL" ]) rather than Make's $(if $(strip $(YES))) / $(error)
# — those forms expand the value at MAKE time, so a $(shell …) payload in YES/
# FORCE/RESOLVE/SHOW_AUTHKEY/FORCE_FWUPD/SERIAL/PLAN_VERB would EXECUTE during
# recipe expansion (a real command-injection; reproduced + fixed). A recursive
# (=) variable never re-runs command substitution once it holds a shell string,
# so the shell forms are inert.
export PHONE_WORK_DIR SERIAL CODENAME CHANNEL GRAPHENE_VERSION OUT_DIR \
  KEYS_DIR LOGIN_SERVER AUTHKEY_FILE PASS_FILE DEVICE_ID SUPERDOMAIN \
  PHONE_ROLE PROFILE_NAME TAILSCALE_APK APK_SIGNER_SHA256 INGEST_URL \
  CLIENT_CERT CLIENT_KEY CA INTERNAL_TOKEN_FILE HEADWIND_APK \
  HEADWIND_SIGNER_SHA256 HEADWIND_URL HEADWIND_CONFIG XR_CHAT_URL \
  AUDITOR_APK AUDITOR_SIGNER_SHA256 ATTESTATION_URL \
  YES FORCE FORCE_FWUPD RESOLVE SHOW_AUTHKEY PLAN_VERB
_PHONE_ARGS = --work-dir "$$PHONE_WORK_DIR" \
  $${SERIAL:+--serial "$$SERIAL"} \
  $${CODENAME:+--codename "$$CODENAME"} \
  $${CHANNEL:+--channel "$$CHANNEL"} \
  $${GRAPHENE_VERSION:+--graphene-version "$$GRAPHENE_VERSION"} \
  $${OUT_DIR:+--out "$$OUT_DIR"} \
  $${KEYS_DIR:+--keys-dir "$$KEYS_DIR"} \
  $${LOGIN_SERVER:+--login-server "$$LOGIN_SERVER"} \
  $${AUTHKEY_FILE:+--authkey-file "$$AUTHKEY_FILE"} \
  $${PASS_FILE:+--pass-file "$$PASS_FILE"} \
  $${DEVICE_ID:+--device-id "$$DEVICE_ID"} \
  $${SUPERDOMAIN:+--superdomain "$$SUPERDOMAIN"} \
  $${PHONE_ROLE:+--role "$$PHONE_ROLE"} \
  $${PROFILE_NAME:+--profile-name "$$PROFILE_NAME"} \
  $${TAILSCALE_APK:+--tailscale-apk "$$TAILSCALE_APK"} \
  $${APK_SIGNER_SHA256:+--apk-signer-sha256 "$$APK_SIGNER_SHA256"} \
  $${INGEST_URL:+--ingest-url "$$INGEST_URL"} \
  $${CLIENT_CERT:+--client-cert "$$CLIENT_CERT"} \
  $${CLIENT_KEY:+--client-key "$$CLIENT_KEY"} \
  $${CA:+--ca "$$CA"} \
  $${INTERNAL_TOKEN_FILE:+--internal-token-file "$$INTERNAL_TOKEN_FILE"} \
  $${HEADWIND_APK:+--headwind-apk "$$HEADWIND_APK"} \
  $${HEADWIND_SIGNER_SHA256:+--headwind-signer-sha256 "$$HEADWIND_SIGNER_SHA256"} \
  $${HEADWIND_URL:+--headwind-url "$$HEADWIND_URL"} \
  $${HEADWIND_CONFIG:+--headwind-config "$$HEADWIND_CONFIG"} \
  $${XR_CHAT_URL:+--xr-chat-url "$$XR_CHAT_URL"} \
  $${THIN_DESKTOP:+--thin-desktop} \
  $${MOONLIGHT_APK:+--moonlight-apk "$$MOONLIGHT_APK"} \
  $${MOONLIGHT_SIGNER_SHA256:+--moonlight-signer-sha256 "$$MOONLIGHT_SIGNER_SHA256"} \
  $${THIN_DESKTOP_HOSTS:+--thin-desktop-hosts "$$THIN_DESKTOP_HOSTS"} \
  $${AUDITOR_APK:+--auditor-apk "$$AUDITOR_APK"} \
  $${AUDITOR_SIGNER_SHA256:+--auditor-signer-sha256 "$$AUDITOR_SIGNER_SHA256"} \
  $${ATTESTATION_URL:+--attestation-url "$$ATTESTATION_URL"} \
  $${YES:+--yes} \
  $${FORCE:+--force} \
  $${FORCE_FWUPD:+--force-fwupd} \
  $${RESOLVE:+--resolve} \
  $${SHOW_AUTHKEY:+--show-authkey}

phone-plan: ## dry-run the MDM phone wizard: validate knobs + catalog, print PLAN_* lines ([PLAN_VERB=flash] plans one verb)
	@bash scripts/phone-wizard.sh plan $${PLAN_VERB} $(_PHONE_ARGS)

phone-detect: ## read-only probe of the USB-connected Pixel (serial, codename, current OS)
	@bash scripts/phone-wizard.sh detect $(_PHONE_ARGS)

phone-fetch: ## download + sshsig-VERIFY the GrapheneOS install zip (CODENAME=… [CHANNEL=stable])
	@bash scripts/phone-wizard.sh fetch $(_PHONE_ARGS)

phone-flash: ## DESTRUCTIVE: wipe + flash the VERIFIED artifact (SERIAL=… required; non-TTY also YES=1)
	@[ -n "$$SERIAL" ] || { echo 'phone-flash: refusing — SERIAL= is required (make phone-detect lists connected devices)' >&2; exit 2; }
	@bash scripts/phone-wizard.sh flash $(_PHONE_ARGS)

phone-enroll: ## join the flashed phone to the mesh tailnet (KEYS_DIR=… or LOGIN_SERVER=…+AUTHKEY_FILE=…)
	@bash scripts/phone-wizard.sh enroll $(_PHONE_ARGS)

phone-profile: ## create + escrow the enterprise secondary user (vault-seed custody; operator sets the credential)
	@bash scripts/phone-wizard.sh profile $(_PHONE_ARGS)

phone-rotate-profile-pass: ## rotate + re-escrow the enterprise-profile passphrase (previous kept as .prev-<ts>)
	@bash scripts/phone-wizard.sh rotate-profile-pass $(_PHONE_ARGS)

phone-remove-profile: ## DESTRUCTIVE: remove the enterprise profile (typed confirm on a TTY; non-TTY needs YES=1)
	@bash scripts/phone-wizard.sh remove-profile $(_PHONE_ARGS)

phone-ingest: ## emit the phone-ingest/v1 device-registry record (INGEST_URL=+mTLS flags to POST it)
	@bash scripts/phone-wizard.sh ingest $(_PHONE_ARGS)

phone-status: ## read-only: tools, device, tailnet, profile + escrow PRESENCE (never contents)
	@bash scripts/phone-wizard.sh status $(_PHONE_ARGS)

phone-mdm-enroll: ## Headwind MDM device-owner enrollment (fresh device only; HEADWIND_APK=+HEADWIND_SIGNER_SHA256= pin, HEADWIND_URL= into init.json)
	@bash scripts/phone-wizard.sh mdm-enroll $(_PHONE_ARGS)

phone-attest: ## install the pinned HugMesh Auditor fork + guided AttestationServer pairing (AUDITOR_APK=+AUDITOR_SIGNER_SHA256=, ATTESTATION_URL=)
	@bash scripts/phone-wizard.sh attest $(_PHONE_ARGS)

phone-wizard: ## interactive guided full phone flow (TTY): detect->fetch->flash->attest->mdm-enroll->enroll->profile->ingest
	@bash scripts/phone-wizard.sh wizard $(_PHONE_ARGS)

# ── MDM Quest / Oculus headset (same driver, --device-class quest) ─────
# A Meta Quest 3/3S as another MDM-managed Android device on the mesh. SAME
# thin-delegate pattern and knobs as the phone-* targets above; the quest
# surface is the 4-verb subset that exists for the class (fetch/flash/attest/
# profile are UNSUPPORTED for quest and the driver refuses them with the
# rationale — see docs/MDM.md). Extra knobs: HEADWIND_CONFIG= (the Headwind
# configuration the headset self-selects into, i.e. the app-push lever),
# XR_CHAT_URL= (the https XR-chat entry URL provisioned during mdm-enroll)
# and the opt-in thin-desktop set — THIN_DESKTOP=1 MOONLIGHT_APK=
# MOONLIGHT_SIGNER_SHA256= THIN_DESKTOP_HOSTS= (Moonlight sideload + managed
# thin-client host list; the node side is the x86 builder's --with-sunshine).
_QUEST_ARGS = --device-class quest $(_PHONE_ARGS)

quest-plan: ## dry-run the Quest MDM wizard: validate knobs + quest catalog, print PLAN_* lines ([PLAN_VERB=mdm-enroll] plans one verb)
	@bash scripts/phone-wizard.sh plan $(PLAN_VERB) $(_QUEST_ARGS)

quest-detect: ## read-only probe of the USB-connected Quest (Developer Mode must be ON; prints the runbook when it is not)
	@bash scripts/phone-wizard.sh detect $(_QUEST_ARGS)

quest-mdm-enroll: ## Headwind MDM device-owner enrollment + XR-chat URL + opt-in thin desktop (HEADWIND_APK= HEADWIND_URL= [HEADWIND_CONFIG= XR_CHAT_URL= THIN_DESKTOP=1 MOONLIGHT_APK= MOONLIGHT_SIGNER_SHA256= THIN_DESKTOP_HOSTS=])
	@bash scripts/phone-wizard.sh mdm-enroll $(_QUEST_ARGS)

quest-enroll: ## join the headset to the mesh tailnet (TAILSCALE_APK= sideload; KEYS_DIR= or LOGIN_SERVER=+AUTHKEY_FILE=)
	@bash scripts/phone-wizard.sh enroll $(_QUEST_ARGS)

quest-ingest: ## emit the device-registry record (device_class=quest; registry POST is a documented cross-repo gap)
	@bash scripts/phone-wizard.sh ingest $(_QUEST_ARGS)

quest-status: ## read-only: tools, headset, tailnet presence
	@bash scripts/phone-wizard.sh status $(_QUEST_ARGS)

quest-wizard: ## interactive guided quest flow (TTY): detect->mdm-enroll->enroll->ingest
	@bash scripts/phone-wizard.sh wizard $(_QUEST_ARGS)

# ── Cloud deploy (publishes a PACKAGED image — builds NO image) ───────
# Thin delegates to the shared Qt-free entrypoint
# hugmesh_studio.core.cloud_deploy, which fronts the ONE canonical driver
# specs/usr/sbin/hugmesh-cloud-deploy — the exact same face the Studio
# DeployPage and the ncurses deploy_screen drive. `plan` renders the provider
# artifacts OFFLINE into OUT_DIR (readable scripts/policies/checklists; no
# cloud API is touched); only apply/destroy mutate anything, and BOTH stay
# TTY-confirmed INSIDE the driver (deliberately no YES= bypass knob here —
# the entrypoint runs them terminal-attached so the prompts reach you).
# Secrets follow the phone-wizard custody pattern: CREDS_FILE= forwards a
# file PATH only — no secret ever rides argv or this Makefile.
# Knobs (forwarded only when set; DEPLOY_IMAGE, because IMAGE is the builder-
# container knob at the top of this file):
#   PROVIDER= DEPLOY_IMAGE= DOMAIN= REGION= CREDS_FILE= OUT_DIR= KEYS_DIR=
#   IDP= IDP_ISSUER= IDP_CLIENT_ID= IDP_JWKS=   (IdP passthrough; casdoor default)
# The values are read by BASH ($${VAR:+…}), not spliced by Make — the
# _PHONE_ARGS injection custody: an ENVIRONMENT-supplied $(shell …) payload
# stays an inert string instead of executing at recipe-expansion time. (A
# command-line assignment `make deploy-plan 'PROVIDER=$(shell …)'` still
# expands at Make's own assignment step — identical to the phone-* precedent
# and to every Make CLI variable; invoking make already implies shell access,
# so the custody line here is the env/recipe path, not the CLI assignment.)
# All of these knobs are command-line/environment supplied (no Makefile-side
# defaults), and both sources are auto-exported to the recipe shell, so no
# export line is needed.
_CLOUD_DEPLOY_ARGS = $${PROVIDER:+--provider "$$PROVIDER"} \
  $${DEPLOY_IMAGE:+--image "$$DEPLOY_IMAGE"} \
  $${DOMAIN:+--domain "$$DOMAIN"} \
  $${REGION:+--region "$$REGION"} \
  $${CREDS_FILE:+--creds-file "$$CREDS_FILE"} \
  $${OUT_DIR:+--out-dir "$$OUT_DIR"} \
  $${KEYS_DIR:+--keys-dir "$$KEYS_DIR"} \
  $${IDP:+--idp "$$IDP"} \
  $${IDP_ISSUER:+--idp-issuer "$$IDP_ISSUER"} \
  $${IDP_CLIENT_ID:+--idp-client-id "$$IDP_CLIENT_ID"} \
  $${IDP_JWKS:+--idp-jwks "$$IDP_JWKS"} \
  --generator-dir .

deploy-plan: ## render the cloud-deploy provider artifacts OFFLINE (PROVIDER= DEPLOY_IMAGE= [DOMAIN= REGION= CREDS_FILE= OUT_DIR= KEYS_DIR=])
	@PYTHONPATH=studio python3 -m hugmesh_studio.core.cloud_deploy plan $(_CLOUD_DEPLOY_ARGS)

deploy-apply: ## EXECUTE the rendered plan's apply.sh (driver TTY-confirms; REAL cloud resources + cost)
	@PYTHONPATH=studio python3 -m hugmesh_studio.core.cloud_deploy apply $(_CLOUD_DEPLOY_ARGS)

deploy-status: ## read the emitted state hints / print the provider check commands (never calls a cloud API)
	@PYTHONPATH=studio python3 -m hugmesh_studio.core.cloud_deploy status $(_CLOUD_DEPLOY_ARGS)

deploy-destroy: ## run the rendered plan's destroy.sh (driver TTY-confirms)
	@PYTHONPATH=studio python3 -m hugmesh_studio.core.cloud_deploy destroy $(_CLOUD_DEPLOY_ARGS)

rebuild: ## from-scratch: wipe the work dir, then build the whole default fleet
ifndef NATIVE
	$(MAKE) ensure-image
ifeq ($(MESH_CONTROL_HOST_MINT),:)
	$(DOCKER_RUN) make rebuild NATIVE=1 WORK_DIR=/out IMG_FLAGS='$(IMG_FLAGS)' JOBS=$(JOBS) $(BRAND_PASS) $(PENTEST_ENVVARS) $(ROLESET_ENVVARS)
else
# Mesh control over Tor: wipe first, THEN mint on this computer (a mint before the
# wipe would be wiped with it), then build the whole fleet from scratch. WORK_DIR is
# made here first: a bind source docker creates is root's, and the mint runs as you.
	mkdir -p "$(WORK_DIR)"
	$(DOCKER_RUN) make clean NATIVE=1 WORK_DIR=/out
	$(MESH_CONTROL_HOST_MINT)
	$(DOCKER_RUN) make build-all NATIVE=1 WORK_DIR=/out RESUME= IMG_FLAGS='$(IMG_FLAGS)' JOBS=$(JOBS) $(BRAND_PASS) $(PENTEST_ENVVARS) $(ROLESET_ENVVARS)
endif
else
	$(MAKE) clean NATIVE=1
	$(call build-then-reown,$(ALL))
endif

rpi: ## build all 3 Pi cluster roles (.img + .fs.tar.xz each; RPI_BOARD=rpi5 [DEFAULT] | rpi4 — rpi3 is desktop-only, use rpi-desktop instead)
ifndef NATIVE
	$(MAKE) ensure-image
	$(DOCKER_RUN) make rpi NATIVE=1 WORK_DIR=/out IMG_FLAGS='$(IMG_FLAGS)' JOBS=$(JOBS) RPI_BOARD='$(RPI_BOARD)' RPI_ROLES='$(RPI_ROLES)' $(BRAND_PASS)
else
	@$(call build-then-reown,for r in $(RPI_ROLES); do echo "==> Pi $$r ($(RPI_BOARD))"; $(RPI) --role $$r || exit 1; done)
endif

x86: ## build the 4 default x86 roles (.img + live ISO + .fs.tar.xz each)
ifndef NATIVE
	$(MAKE) ensure-image
	$(DOCKER_RUN) make x86 NATIVE=1 WORK_DIR=/out IMG_FLAGS='$(IMG_FLAGS)' JOBS=$(JOBS) X86_ROLE_LIST='$(X86_ROLE_LIST)' $(BRAND_PASS)
else
	@$(call build-then-reown,for r in $(X86_ROLE_LIST); do echo "==> x86 $$r"; $(X86) --role $$r || exit 1; done)
endif

# OMNIBUS_PLATFORM picks the device: x86 (DEFAULT, unchanged), rpi (Raspberry Pi
# 4/5 — RPI_BOARD), orangepi5 (Orange Pi 5 / 5 Plus — ORANGEPI5_BOARD; EXPERIMENTAL).
# The ARM ones need RAM_GB=16 or more (the builder refuses below that; a Pi 4 is never an omnibus). The package
# set is the same rule everywhere: the node base + the k8s node set, no omnibus list.
OMNIBUS_PLATFORM ?= x86
omnibus: ## build the omnibus — all namespaces on one node (OMNIBUS_PLATFORM=x86 [DEFAULT] | rpi | orangepi5; ARM needs RAM_GB=16+)
ifeq ($(OMNIBUS_PLATFORM),x86)
ifndef NATIVE
	$(MAKE) ensure-image
	$(DOCKER_RUN) make omnibus NATIVE=1 WORK_DIR=/out IMG_FLAGS='$(IMG_FLAGS)' JOBS=$(JOBS) $(BRAND_PASS)
else
	$(call build-then-reown,$(X86) --role omnibus)
endif
else ifneq ($(filter rpi rpi5,$(OMNIBUS_PLATFORM)),)
	$(MAKE) rpi-omnibus RAM_GB='$(RAM_GB)' RPI_BOARD='$(RPI_BOARD)'
else ifeq ($(OMNIBUS_PLATFORM),orangepi5)
	$(MAKE) orangepi5-omnibus RAM_GB='$(RAM_GB)' ORANGEPI5_BOARD='$(ORANGEPI5_BOARD)'
else
	@echo "OMNIBUS_PLATFORM must be x86, rpi or orangepi5 (got '$(OMNIBUS_PLATFORM)'). The Orange Pi 4 LTS (4 GB) cannot run omnibus." >&2; exit 2
endif

# ── prebuild-binaries: compile a platform's role-UNION binpkg pool ONCE ─────────
# (shared-binpkg track, Lane 4c)  ARCH=<platform> [BOARD=<board>]
# Computes the role-union atom list via the Qt-free Studio module, then invokes the
# platform's builder ONE time with --packages-only (populate PKGDIR under
# FEATURES=buildpkg, then exit BEFORE any image assembly — emits nothing
# image-shaped) + the union via --packages-add, into the PER-BOARD pkgdir. Later
# per-role image builds reuse it via --usepkg (guarded by the pool fingerprint).
# PER-BOARD: the pi builder's --board selects the Lane-2 snap-build-pi5/-pi4/-pi3
# subdir; a BOARD= override is threaded to the pi family (its -mcpu split is the one
# that needs distinct pools — see docs/SHARED-BINPKG.md). USE note: the pool is
# built under the chosen prebuild role's USE; a later role whose USE differs rebuilds
# just those atoms (--binpkg-respect-use=y + --newuse) — SAFE, never a wrong reuse.
PREBUILD_ROLE_X86     ?= omnibus
PREBUILD_ROLE_RPI     ?= backend
PREBUILD_JETSON_BOARD ?= orin-nano
prebuild-binaries: ## prebuild a platform's role-union binpkg pool (ARCH=x86|rpi5|frite|jetson|orangepi5|orangepizero2|orangepizero2w|orangepizero3|orangepi3-lts|orangepi4-lts [BOARD=]); compile once, reuse via --usepkg
	@_pl='$(ARCH)'; _list=$$(mktemp); \
	 echo "==> computing $$_pl role-union package set (prebuild_union)"; \
	 PYTHONPATH=studio python3 -m hugmesh_studio.core.prebuild_union "$$_pl" > "$$_list" \
	   || { echo "prebuild_union failed for '$$_pl'"; rm -f "$$_list"; exit 1; }; \
	 _atoms="$$(tr '\n' ' ' < "$$_list")"; \
	 echo "==> $$_pl: $$(wc -l < "$$_list") atoms -> per-board binpkg pool (--packages-only, no image)"; \
	 case "$$_pl" in \
	   x86)           $(X86) --role $(PREBUILD_ROLE_X86) --packages-only --packages-add "$$_atoms" ;; \
	   rpi5)          $(RPI) $(if $(BOARD),--board $(BOARD),) --role $(PREBUILD_ROLE_RPI) --packages-only --packages-add "$$_atoms" ;; \
	   frite)         $(FRITE_BUILD) --board $(FRITE_BOARD) --flavor installer --desktop light --packages-only --packages-add "$$_atoms" ;; \
	   jetson)        $(JETSON_BUILD) --board $(PREBUILD_JETSON_BOARD) --role $(JETSON_ROLE) --packages-only --packages-add "$$_atoms" ;; \
	   orangepi5)     $(ORANGEPI5_BUILD) --board $(ORANGEPI5_BOARD) --flavor installer --packages-only --packages-add "$$_atoms" ;; \
	   orangepizero2) $(ORANGEPIZERO2_BUILD) --flavor installer --packages-only --packages-add "$$_atoms" ;; \
	   orangepizero2w) $(ORANGEPIZERO2W_BUILD) --flavor installer --packages-only --packages-add "$$_atoms" ;; \
	   orangepizero3) $(ORANGEPIZERO3_BUILD) --flavor installer --packages-only --packages-add "$$_atoms" ;; \
	   orangepi3-lts) $(ORANGEPI3LTS_BUILD) --flavor installer --packages-only --packages-add "$$_atoms" ;; \
	   orangepi4-lts) $(ORANGEPI4LTS_BUILD) --flavor installer --packages-only --packages-add "$$_atoms" ;; \
	   *) echo "prebuild-binaries: ARCH must be x86|rpi5|frite|jetson|orangepi5|orangepizero2|orangepizero2w|orangepizero3|orangepi3-lts|orangepi4-lts (got '$$_pl')"; rm -f "$$_list"; exit 1 ;; \
	 esac; \
	 rm -f "$$_list"

# Extra builder flags threaded to the standalone-desktop targets (the menu / CLI
# passes e.g. STANDALONE_FLAGS='--local-user alice --local-pass-file .hugmesh-secrets/pw --nvidia-driver proprietary').
# A standalone DESKTOP build (x86-standalone*, rpi-desktop/jetson-desktop/frite/
# orangepi5/orangepi4-lts with --standalone) REFUSES to start without a login
# password: --local-pass-file FILE (preferred — a 0600 file under this checkout,
# readable by the builder natively and in the container at /src; keeps the
# password off every process argv) or --local-pass PASS (lands in `ps` output).
# Exported (mirrors CA_KEY_PASS above) so the Docker-dispatch recipes below can
# forward it via DOCKER_RUN's `-e STANDALONE_FLAGS` instead of re-splicing
# '$(STANDALONE_FLAGS)' as literal recipe text: a value containing an embedded
# single quote (a realistic diceware/strong password character) would close
# that quote early and let the remainder of the string execute as separate
# shell commands on the HOST, before docker even starts. `export` here makes
# this safe regardless of whether STANDALONE_FLAGS arrived as a command-line
# var (`make ... STANDALONE_FLAGS=...`) or from the environment — either way
# each recipe's OWN unquoted `$(STANDALONE_FLAGS)` splice (native execution,
# e.g. `$(RPI) --role $* $(STANDALONE_FLAGS)`) still requires any secret VALUE
# folded into it to be shell-quoted by whoever composed it (see
# scripts/build-menu.sh's _shell_quote()) — this export only closes the
# Docker-dispatch hop's OWN additional, buggier re-quoting.
STANDALONE_FLAGS ?=
export STANDALONE_FLAGS
# x86-standalone builds TWO images from one invocation, thin (LXDE) and thick
# (Plasma). STANDALONE_FLAGS goes to both, so a Desktop-step flag that is right for
# one only (--default-session LXDE, picom without i3/openbox, --capable) would be
# refused on the other. These two go to ONE leg each, after STANDALONE_FLAGS:
#   make x86-standalone STANDALONE_FLAGS='--local-user ann --local-pass-file F' \
#        STANDALONE_THIN_FLAGS='--default-session LXDE' STANDALONE_THICK_FLAGS='--desktop-sessions i3'
# (Same quoting rule as STANDALONE_FLAGS; exported and forwarded with -e alike.)
STANDALONE_THIN_FLAGS ?=
STANDALONE_THICK_FLAGS ?=
export STANDALONE_THIN_FLAGS STANDALONE_THICK_FLAGS

x86-standalone: ## build BOTH hardened standalone NVIDIA desktops (thin+thick; LUKS FDE installer + all 4 artifacts; REQUIRES STANDALONE_FLAGS='--local-user NAME --local-pass-file FILE'; STANDALONE_THIN_FLAGS / STANDALONE_THICK_FLAGS go to one leg each)
ifndef NATIVE
	$(MAKE) ensure-image
	$(DOCKER_RUN) make x86-standalone NATIVE=1 WORK_DIR=/out IMG_FLAGS='$(IMG_FLAGS)' JOBS=$(JOBS) $(BRAND_PASS)
else
	@$(call build-then-reown,echo "==> x86 standalone-thin"; $(X86) --role standalone-thin $(STANDALONE_FLAGS) $(STANDALONE_THIN_FLAGS) || exit 1; echo "==> x86 standalone-thick"; $(X86) --role standalone-thick $(STANDALONE_FLAGS) $(STANDALONE_THICK_FLAGS) || exit 1)
endif

rpi-%: ## build ONE Pi role: make rpi-frontend | rpi-desktop | rpi-omnibus RAM_GB=16  (same vocabulary as x86 now; add IMG_FLAGS='--no-iso' etc.; RPI_BOARD=rpi5 [DEFAULT] | rpi4 | rpi3 [desktop-only]; RAM_GB=N passes --ram-gb (REQUIRED for omnibus); STANDALONE_FLAGS='--standalone --local-user … --local-pass-file FILE' for rpi-desktop; a standalone desktop refuses to build without a login password)
ifndef NATIVE
	$(MAKE) ensure-image
	$(DOCKER_RUN) make rpi-$* NATIVE=1 WORK_DIR=/out IMG_FLAGS='$(IMG_FLAGS)' JOBS=$(JOBS) RPI_BOARD='$(RPI_BOARD)' RAM_GB='$(RAM_GB)' $(BRAND_PASS)
else
	@$(call build-then-reown,$(RPI) --role $* $(RAM_FLAGS) $(STANDALONE_FLAGS))
endif

x86-%: ## build ONE x86 role: make x86-backend-gpu | x86-pki | x86-standalone-thin (old spellings still work: x86-be, x86-fe, x86-be+gpu)
ifndef NATIVE
	$(MAKE) ensure-image
	$(DOCKER_RUN) make x86-$* NATIVE=1 WORK_DIR=/out IMG_FLAGS='$(IMG_FLAGS)' JOBS=$(JOBS) $(BRAND_PASS)
else
	@$(call build-then-reown,$(X86) --role $* $(STANDALONE_FLAGS))
endif

frite: ## build the Frite light desktop (FRITE_BOARD=la-frite|le-potato, FRITE_FLAVOR=both|live|installer, FRITE_DESKTOP=light|none; STANDALONE_FLAGS='--enable-wifi …' appended verbatim)
ifndef NATIVE
	$(MAKE) ensure-image
	$(DOCKER_RUN) make frite NATIVE=1 WORK_DIR=/out JOBS=$(JOBS) IMG_FLAGS='$(IMG_FLAGS)' $(BRAND_PASS) $(FRITE_PASS)
else
	@$(call build-then-reown,$(FRITE_BUILD) --board $(FRITE_BOARD) --flavor $(FRITE_FLAVOR) --desktop $(FRITE_DESKTOP) $(STANDALONE_FLAGS))
endif

frite-live: ## build the Frite light desktop LIVE image only (boots ephemerally off USB/SD)
	$(MAKE) frite FRITE_FLAVOR=live

frite-installer: ## build the Frite light desktop INSTALLER image only (writes to eMMC/SD)
	$(MAKE) frite FRITE_FLAVOR=installer

jetson: ## build the Jetson Orin edge-AI image (JETSON_ROLE=edge-ai|backend-gpu|omnibus|desktop; EXPERIMENTAL; STANDALONE_FLAGS='--enable-wifi …')
ifndef NATIVE
	$(MAKE) ensure-image
	$(DOCKER_RUN) make jetson NATIVE=1 WORK_DIR=/out JOBS=$(JOBS) IMG_FLAGS='$(IMG_FLAGS)' $(BRAND_PASS) $(JETSON_PASS)
else
	@$(call build-then-reown,$(JETSON_BUILD) --role $(JETSON_ROLE) --board $(JETSON_BOARD) --kernel-flavor $(JETSON_KERNEL_FLAVOR) $(STANDALONE_FLAGS))
endif

jetson-%: ## build ONE Jetson role: make jetson-edge-ai | jetson-backend-gpu | jetson-omnibus | jetson-desktop (STANDALONE_FLAGS appended verbatim)
ifndef NATIVE
	$(MAKE) ensure-image
	$(DOCKER_RUN) make jetson-$* NATIVE=1 WORK_DIR=/out JOBS=$(JOBS) IMG_FLAGS='$(IMG_FLAGS)' $(BRAND_PASS) $(JETSON_PASS)
else
	@$(call build-then-reown,$(JETSON_BUILD) --role $* --board $(JETSON_BOARD) --kernel-flavor $(JETSON_KERNEL_FLAVOR) $(STANDALONE_FLAGS))
endif

orangepi5: ## build the Orange Pi 5 light desktop (EXPERIMENTAL; ORANGEPI5_BOARD=orange-pi-5-plus|orange-pi-5|rock-5b|nanopc-t6, ORANGEPI5_FLAVOR=both|live|installer; STANDALONE_FLAGS='--standalone …' appended verbatim)
ifndef NATIVE
	$(MAKE) ensure-image
	$(DOCKER_RUN) make orangepi5 NATIVE=1 WORK_DIR=/out JOBS=$(JOBS) IMG_FLAGS='$(IMG_FLAGS)' $(BRAND_PASS) $(ORANGEPI5_PASS)
else
	@$(call build-then-reown,$(ORANGEPI5_BUILD) --board $(ORANGEPI5_BOARD) --flavor $(ORANGEPI5_FLAVOR) $(STANDALONE_FLAGS))
endif

orangepi5-live: ## build the Orange Pi 5 light desktop LIVE image only (boots ephemerally off USB/microSD)
	$(MAKE) orangepi5 ORANGEPI5_FLAVOR=live

orangepi5-installer: ## build the Orange Pi 5 light desktop INSTALLER image only (writes to eMMC/microSD/NVMe)
	$(MAKE) orangepi5 ORANGEPI5_FLAVOR=installer

orangepi5-%: ## build an Orange Pi 5 / 5 Plus CLUSTER NODE: make orangepi5-pki | -backend | -frontend | -omnibus RAM_GB=16 (EXPERIMENTAL, hardware validation pending; installer flavor only; ORANGEPI5_BOARD=orange-pi-5-plus|orange-pi-5|rock-5b|nanopc-t6)
ifndef NATIVE
	@. scripts/_roles-lib.sh; hugmesh_role_board_node_role orangepi5 '$*' >/dev/null || { [ $$? -eq 2 ] && echo "ERROR: make orangepi5-$* is not a target: the Orange Pi 5 / 5 Plus node targets are orangepi5-pki | -backend | -frontend | -omnibus (the desktop is make orangepi5)." >&2; exit 1; }
	$(MAKE) ensure-image
	$(DOCKER_RUN) make orangepi5-$* NATIVE=1 WORK_DIR=/out JOBS=$(JOBS) IMG_FLAGS='$(IMG_FLAGS)' RAM_GB='$(RAM_GB)' $(BRAND_PASS) $(ORANGEPI5_PASS)
else
	@. scripts/_roles-lib.sh; hugmesh_role_board_node_role orangepi5 '$*' >/dev/null || { [ $$? -eq 2 ] && echo "ERROR: make orangepi5-$* is not a target: the Orange Pi 5 / 5 Plus node targets are orangepi5-pki | -backend | -frontend | -omnibus (the desktop is make orangepi5)." >&2; exit 1; }
	@$(call build-then-reown,$(ORANGEPI5_BUILD) --board $(ORANGEPI5_BOARD) --flavor installer --role $* $(RAM_FLAGS) $(STANDALONE_FLAGS))
endif

orangepizero2: ## build the Orange Pi Zero 2 HEADLESS APPLIANCE (EXPERIMENTAL; no desktop mode ever; ORANGEPIZERO2_FLAVOR=both|live|installer; STANDALONE_FLAGS='--standalone …' appended verbatim)
ifndef NATIVE
	$(MAKE) ensure-image
	$(DOCKER_RUN) make orangepizero2 NATIVE=1 WORK_DIR=/out JOBS=$(JOBS) IMG_FLAGS='$(IMG_FLAGS)' $(BRAND_PASS) $(ORANGEPIZERO2_PASS)
else
	@$(call build-then-reown,$(ORANGEPIZERO2_BUILD) --flavor $(ORANGEPIZERO2_FLAVOR) $(STANDALONE_FLAGS))
endif

orangepizero2-live: ## build the Orange Pi Zero 2 headless appliance LIVE image only (boots ephemerally off microSD/USB)
	$(MAKE) orangepizero2 ORANGEPIZERO2_FLAVOR=live

orangepizero2-installer: ## build the Orange Pi Zero 2 headless appliance INSTALLER image only (writes to microSD/USB)
	$(MAKE) orangepizero2 ORANGEPIZERO2_FLAVOR=installer

orangepizero2w: ## build the Orange Pi Zero 2W HEADLESS APPLIANCE (EXPERIMENTAL; no desktop mode ever; ORANGEPIZERO2W_FLAVOR=both|live|installer; STANDALONE_FLAGS='--standalone …' appended verbatim)
ifndef NATIVE
	$(MAKE) ensure-image
	$(DOCKER_RUN) make orangepizero2w NATIVE=1 WORK_DIR=/out JOBS=$(JOBS) IMG_FLAGS='$(IMG_FLAGS)' $(BRAND_PASS) $(ORANGEPIZERO2W_PASS)
else
	@$(call build-then-reown,$(ORANGEPIZERO2W_BUILD) --flavor $(ORANGEPIZERO2W_FLAVOR) $(STANDALONE_FLAGS))
endif

orangepizero2w-live: ## build the Orange Pi Zero 2W headless appliance LIVE image only (boots ephemerally off microSD/USB)
	$(MAKE) orangepizero2w ORANGEPIZERO2W_FLAVOR=live

orangepizero2w-installer: ## build the Orange Pi Zero 2W headless appliance INSTALLER image only (writes to microSD/USB)
	$(MAKE) orangepizero2w ORANGEPIZERO2W_FLAVOR=installer

orangepizero3: ## build the Orange Pi Zero 3 HEADLESS APPLIANCE (EXPERIMENTAL; no desktop mode ever; ORANGEPIZERO3_FLAVOR=both|live|installer; STANDALONE_FLAGS='--standalone …' appended verbatim)
ifndef NATIVE
	$(MAKE) ensure-image
	$(DOCKER_RUN) make orangepizero3 NATIVE=1 WORK_DIR=/out JOBS=$(JOBS) IMG_FLAGS='$(IMG_FLAGS)' $(BRAND_PASS) $(ORANGEPIZERO3_PASS)
else
	@$(call build-then-reown,$(ORANGEPIZERO3_BUILD) --flavor $(ORANGEPIZERO3_FLAVOR) $(STANDALONE_FLAGS))
endif

orangepizero3-live: ## build the Orange Pi Zero 3 headless appliance LIVE image only (boots ephemerally off microSD/USB)
	$(MAKE) orangepizero3 ORANGEPIZERO3_FLAVOR=live

orangepizero3-installer: ## build the Orange Pi Zero 3 headless appliance INSTALLER image only (writes to microSD/USB)
	$(MAKE) orangepizero3 ORANGEPIZERO3_FLAVOR=installer

orangepi3-lts: ## build the Orange Pi 3 LTS HEADLESS APPLIANCE (EXPERIMENTAL; no desktop mode; ORANGEPI3LTS_FLAVOR=both|live|installer; STANDALONE_FLAGS='--standalone …' appended verbatim)
ifndef NATIVE
	$(MAKE) ensure-image
	$(DOCKER_RUN) make orangepi3-lts NATIVE=1 WORK_DIR=/out JOBS=$(JOBS) IMG_FLAGS='$(IMG_FLAGS)' $(BRAND_PASS) $(ORANGEPI3LTS_PASS)
else
	@$(call build-then-reown,$(ORANGEPI3LTS_BUILD) --flavor $(ORANGEPI3LTS_FLAVOR) $(STANDALONE_FLAGS))
endif

orangepi3-lts-live: ## build the Orange Pi 3 LTS headless appliance LIVE image only (boots ephemerally off microSD/USB)
	$(MAKE) orangepi3-lts ORANGEPI3LTS_FLAVOR=live

orangepi3-lts-installer: ## build the Orange Pi 3 LTS headless appliance INSTALLER image only (writes to microSD/eMMC/USB)
	$(MAKE) orangepi3-lts ORANGEPI3LTS_FLAVOR=installer

orangepi4-lts: ## build the Orange Pi 4 LTS LIGHT DESKTOP (EXPERIMENTAL; single board; ORANGEPI4LTS_FLAVOR=both|live|installer; STANDALONE_FLAGS='--standalone …' appended verbatim)
ifndef NATIVE
	$(MAKE) ensure-image
	$(DOCKER_RUN) make orangepi4-lts NATIVE=1 WORK_DIR=/out JOBS=$(JOBS) IMG_FLAGS='$(IMG_FLAGS)' $(BRAND_PASS) $(ORANGEPI4LTS_PASS)
else
	@$(call build-then-reown,$(ORANGEPI4LTS_BUILD) --flavor $(ORANGEPI4LTS_FLAVOR) $(STANDALONE_FLAGS))
endif

orangepi4-lts-live: ## build the Orange Pi 4 LTS light desktop LIVE image only (boots ephemerally off microSD/USB)
	$(MAKE) orangepi4-lts ORANGEPI4LTS_FLAVOR=live

orangepi4-lts-installer: ## build the Orange Pi 4 LTS light desktop INSTALLER image only (writes to onboard eMMC/microSD)
	$(MAKE) orangepi4-lts ORANGEPI4LTS_FLAVOR=installer

orangepi4-lts-%: ## build the Orange Pi 4 LTS CLUSTER NODE: make orangepi4-lts-frontend (its only node role — 4 GB RAM / 16 GB eMMC; EXPERIMENTAL, installer flavor only)
ifndef NATIVE
	@. scripts/_roles-lib.sh; hugmesh_role_board_node_role orangepi4-lts '$*' >/dev/null || { [ $$? -eq 2 ] && echo "ERROR: make orangepi4-lts-$* is not a target: the Orange Pi 4 LTS node target is orangepi4-lts-frontend (the desktop is make orangepi4-lts)." >&2; exit 1; }
	$(MAKE) ensure-image
	$(DOCKER_RUN) make orangepi4-lts-$* NATIVE=1 WORK_DIR=/out JOBS=$(JOBS) IMG_FLAGS='$(IMG_FLAGS)' RAM_GB='$(RAM_GB)' $(BRAND_PASS) $(ORANGEPI4LTS_PASS)
else
	@. scripts/_roles-lib.sh; hugmesh_role_board_node_role orangepi4-lts '$*' >/dev/null || { [ $$? -eq 2 ] && echo "ERROR: make orangepi4-lts-$* is not a target: the Orange Pi 4 LTS node target is orangepi4-lts-frontend (the desktop is make orangepi4-lts)." >&2; exit 1; }
	@$(call build-then-reown,$(ORANGEPI4LTS_BUILD) --flavor installer --role $* $(RAM_FLAGS) $(STANDALONE_FLAGS))
endif

# build-everything delegates to build-all with the ROLE-SELECTOR knobs set on the
# sub-make COMMAND LINE (not as env prefixes: $(ALL)'s own ROLESET_ENVVARS would
# re-assign the empty defaults AFTER an env prefix and clobber it). Command-line
# make vars override the `?=` defaults inside the sub-make, so ROLESET_ENVVARS is
# rebuilt there with the full-matrix values; ENV/BRAND/IMG_FLAGS pass through.
build-everything: ## build the FULL documented matrix: 3 Pi + all 12 x86 (nodes+omnibus+edge-ai+clients+standalone incl. unaffiliated) + Frite + Jetson + Orange Pi 5 + Orange Pi Zero 2 + Orange Pi Zero 2W + Orange Pi Zero 3 + Orange Pi 3 LTS + Orange Pi 4 LTS (honors ENV=test|prod)
	$(MAKE) build-all \
	  X86_ROLES='$(X86_EVERY_ROLE)' \
	  FRITE=1 FRITE_BOARD='$(FRITE_BOARD)' FRITE_FLAVOR='$(FRITE_FLAVOR)' \
	  FRITE_DESKTOP='$(FRITE_DESKTOP)' \
	  JETSON=1 JETSON_ROLES='edge-ai backend-gpu omnibus desktop' \
	  JETSON_BOARD='$(JETSON_BOARD)' JETSON_KERNEL_FLAVOR='$(JETSON_KERNEL_FLAVOR)' \
	  ORANGEPI5=1 ORANGEPI5_BOARD='$(ORANGEPI5_BOARD)' ORANGEPI5_FLAVOR='$(ORANGEPI5_FLAVOR)' \
	  ORANGEPIZERO2=1 ORANGEPIZERO2_FLAVOR='$(ORANGEPIZERO2_FLAVOR)' \
	  ORANGEPIZERO2W=1 ORANGEPIZERO2W_FLAVOR='$(ORANGEPIZERO2W_FLAVOR)' \
	  ORANGEPIZERO3=1 ORANGEPIZERO3_FLAVOR='$(ORANGEPIZERO3_FLAVOR)' \
	  ORANGEPI3LTS=1 ORANGEPI3LTS_FLAVOR='$(ORANGEPI3LTS_FLAVOR)' \
	  ORANGEPI4LTS=1 ORANGEPI4LTS_FLAVOR='$(ORANGEPI4LTS_FLAVOR)'

matrix-check: ## dry-run validate the whole build matrix via --print-plan (tests/build-matrix/check.sh)
	@test -f tests/build-matrix/check.sh \
	  || { echo "tests/build-matrix/check.sh not found — the build-matrix harness is not in this checkout yet."; exit 1; }
	bash tests/build-matrix/check.sh

# matrix-check proves the CURATED matrix.tsv cells; inventory-check proves the
# other half — that the committed FULL inventory (every image the catalog grammar
# advertises, x which of the six channels can express it) still matches reality.
# Both are dry-run: --print-plan / make -n / command printing, no root, no docker.
inventory-check: ## prove docs/IMAGE-INVENTORY.md still matches all six build channels (tests/build-matrix/inventory-check.sh)
	@test -f tests/build-matrix/inventory-check.sh \
	  || { echo "tests/build-matrix/inventory-check.sh not found — the inventory gate is not in this checkout yet."; exit 1; }
	bash tests/build-matrix/inventory-check.sh

# TEMPLATE-DRIFT gate over EVERY archetype (scripts/validate-repo-templates-all.sh).
# scripts/validate-repo-templates.sh grades ONE archetype per run and was wired into
# no pipeline at all — its only automated caller was case B8 of tests/domain-registry/
# test-templating-rename-pr.sh, `--archetype generator`. Three of the six overlays
# rotted behind that. These are class-A templates (the generator overwrites them
# wholesale in every rendered tenant), so a stale one strips content from every tenant
# on the next render. Needs node + scripts/tooling/node_modules (npm ci) and a base per
# archetype: exemplar clones come from pull-repo-base.sh, or point <NAME>_BASE_DIR at a
# local read-only clone to run it offline. Build host only, no root.
template-drift-check: ## prove every archetype template still matches its exemplar repo (scripts/validate-repo-templates-all.sh)
	@test -f scripts/validate-repo-templates-all.sh \
	  || { echo "scripts/validate-repo-templates-all.sh not found — the archetype drift gate is not in this checkout yet."; exit 1; }
	bash scripts/validate-repo-templates-all.sh

image-inventory: ## regenerate docs/catalog/image-inventory.json + docs/IMAGE-INVENTORY.md from the live channels
	python3 scripts/emit-image-inventory.py

## ── docker (cross-platform builder; Phase 5) ──────────────────────────
# CROSSDEV=0 builds the x86-only image variant (skips the slow, several-GB
# aarch64 cross-toolchain stage; ARM targets then fail their prerequisite
# check inside it — see Dockerfile.build). Default 1 = the full image.
CROSSDEV ?= 1
# The recipe-sha256 label is what ensure-image compares (#854); keep it on every build. A
# recipe that cannot be hashed stops the build: an unstamped image would be rebuilt every run.
docker-image: ## build the self-contained Gentoo builder image (LONG first time: cross-toolchain; CROSSDEV=0 = x86-only)
	recipe="$$('$(CURDIR)/scripts/ensure-builder-image.sh' --hash)" && \
	  docker build -f Dockerfile.build --build-arg CROSSDEV=$(CROSSDEV) \
	  --label org.hugmesh.builder.recipe-sha256="$$recipe" -t $(IMAGE) .

# admin-bff-api's image-gen k8s Job worker (docker/Dockerfile.image-gen +
# docker/build-image.sh). Layers on top of $(IMAGE) (run `make docker-image`
# first) since the Job has no bind-mount of this repo — the checkout has to be
# baked in. IMAGE_GEN_TAG defaults to the registry ref the Job manifest
# expects; an operator still has to `docker push` it and flip
# admin-bff-api's imagegen.launch.enabled for any of this to go live.
# GIT_SHA is baked into the image as GENERATOR_REV (see Dockerfile.image-gen)
# purely for the build-image.sh terminal ingest message to report which
# generator revision produced the image; falls back to empty (not a fake
# placeholder) outside a git checkout so the message suffix just stays absent.
IMAGE_GEN_TAG ?= registry.hugmesh.net/hugmesh/image-gen:latest
GIT_SHA ?= $(shell git rev-parse --short HEAD 2>/dev/null)
image-gen-docker-image: ## build the admin-bff-api image-gen Job worker (needs $(IMAGE) built first)
	docker build -f docker/Dockerfile.image-gen --build-arg GIT_SHA=$(GIT_SHA) --build-arg RELEASE_TAG=$(RELEASE_TAG) -t $(IMAGE_GEN_TAG) .

## ── flash / emulate / test ────────────────────────────────────────────
# These run HOST-side. flash writes /dev/sdX (inherently privileged -> SUDO).
# qemu/e2e read the (now user-owned) artifacts: no sudo needed to READ them,
# but $(SUDO) is kept defensively where a root-owned path is still possible
# (loop-mount in --kernel-from-img, KVM device access on a locked-down host).

flash: ## write a role image to a disk: make flash DEV=/dev/sdX ROLE=frontend ARCH=arm64
	@test -n "$(DEV)" || { echo "set DEV=/dev/sdX (the target disk)"; exit 1; }
	$(SUDO) scripts/flash-disk.sh --arch $(ARCH) --role $(ROLE) -w "$(WORK_DIR)" "$(DEV)"

qemu-rpi: ## boot a Pi role image in QEMU: make qemu-rpi ROLE=frontend
	$(SUDO) tests/qemu/launch-pi.sh -w "$(WORK_DIR)" -r $(ROLE) --foreground

qemu-x86: ## boot an x86 role image in QEMU: make qemu-x86 ROLE=backend-gpu
	$(SUDO) tests/qemu/launch-x86.sh -w "$(WORK_DIR)" -r $(ROLE) --foreground

qemu: qemu-$(if $(filter arm64,$(ARCH)),rpi,x86) ## boot ROLE/ARCH in QEMU (ARCH=x86|arm64)

qemu-matrix: ## boot+assert size/load for matrix rows (opt-in; HUGMESH_QEMU_E2E=1; MATRIX_FILTER=x86/backend-gpu)
	HUGMESH_QEMU_E2E=$(if $(HUGMESH_QEMU_E2E),$(HUGMESH_QEMU_E2E),1) \
	  $(SUDO) tests/qemu/run-matrix-e2e.sh -w "$(WORK_DIR)" $(if $(MATRIX_FILTER),--only $(MATRIX_FILTER),)

qemu-matrix-enumerate: ## dry-run enumerate every matrix row + its launcher/size/RAM (no boot, no build)
	tests/qemu/run-matrix-e2e.sh --dry-run $(if $(MATRIX_FILTER),--only $(MATRIX_FILTER),)

# 3-node emulated k8s cluster (issue #48 PR B): control-plane kubeadm init +
# two pinned-token joins over a shared QEMU mcast L2 (launch-x86.sh --mesh-net),
# every node behind its own per-run qcow2 overlay — the golden images are NEVER
# written (and overlays are never committed back: `qemu-img commit` against a
# live device silently rewrites the golden artifact). Opt-in like qemu-matrix.
qemu-mesh: ## boot a 3-node emulated k8s cluster (opt-in; HUGMESH_QEMU_MESH=1; CP_ROLE=pki WORKER_ROLE=be IMG=…; mixed: ARCHES=pi,pi,x86 ROLES=pki,backend,backend-gpu PI_WORK_DIR=…)
	HUGMESH_QEMU_MESH=$(if $(HUGMESH_QEMU_MESH),$(HUGMESH_QEMU_MESH),1) \
	  $(SUDO) tests/qemu/mesh-cluster.sh -w "$(WORK_DIR)" \
	  $(if $(CP_ROLE),--cp-role $(CP_ROLE),) $(if $(WORKER_ROLE),--worker-role $(WORKER_ROLE),) \
	  $(if $(ARCHES),--arches $(ARCHES),) $(if $(ROLES),--roles $(ROLES),) \
	  $(if $(PI_WORK_DIR),--pi-work-dir "$(PI_WORK_DIR)",) \
	  $(if $(IMG),--img "$(IMG)",)

qemu-mesh-enumerate: ## plan the 3-node emulated cluster (L2 spec, MACs/IPs, ports, launcher argv; nothing boots)
	tests/qemu/mesh-cluster.sh --dry-run \
	  $(if $(CP_ROLE),--cp-role $(CP_ROLE),) $(if $(WORKER_ROLE),--worker-role $(WORKER_ROLE),) \
	  $(if $(ARCHES),--arches $(ARCHES),) $(if $(ROLES),--roles $(ROLES),)

# Host-side registry mirror for the emulated cluster's CNI (issue #516): Calico
# (pinned by specs/cluster/apps/01-calico.yaml) + the Tigera operator chart +
# ArgoCD's images, served on 127.0.0.1:$(MIRROR_PORT) = 10.0.2.2 to the guests'
# user-mode NIC. Fill it before `MESH_CLUSTER_GATE_READY=1 make qemu-mesh`.
MIRROR_PORT ?= 5000
qemu-mirror: ## start + fill the host registry mirror for emulated-cluster CNI images (docker, helm)
	tests/qemu/registry-mirror.sh up --port $(MIRROR_PORT)

qemu-mirror-list: ## list the image set the host registry mirror serves (pulls nothing)
	tests/qemu/registry-mirror.sh --dry-run --port $(MIRROR_PORT)

qemu-mirror-down: ## remove the host registry mirror container (only if it is the mirror's own)
	tests/qemu/registry-mirror.sh down

# SELinux AVC workout (issue #45): boot ONE image, drive the workloads
# specs/selinux/*.te confine, harvest AVCs, and emit the narrowing report
# (denials grouped by source type -> owning .te). Run once per image type.
# ENFORCING=1 runs the workload under `setenforce 1` (the enforcing campaign);
# the boot itself always provisions permissive, like the enforce-gate posture.
.PHONY: avc-workout
PLATFORM ?= x86
avc-workout: ## SELinux AVC workout for ONE image: make avc-workout PLATFORM=x86 ROLE=pki [IMG=…] [ENFORCING=1]
	$(SUDO) tests/qemu/avc-workout.sh --platform $(PLATFORM) --role $(ROLE) -w "$(WORK_DIR)" \
	  $(if $(IMG),--img "$(IMG)",) $(if $(BOARD),--board "$(BOARD)",) \
	  $(if $(KERNEL),--kernel "$(KERNEL)",) $(if $(filter 1,$(ENFORCING)),--enforcing,)

# Containerized emulated-device tests (tests/qemu/run-qemu-docker.sh): one
# --privileged container per platform/role row, against a build session's
# artifacts. NO $(SUDO) on purpose — the whole point of the container is that
# `docker` group membership replaces the interactive sudo password the loop
# mounts would otherwise demand (see docker/Dockerfile.qemu-runner).
.PHONY: qemu-docker qemu-docker-image qemu-docker-list
# NOT $(JOBS): that defaults to nproc for compiles — nproc CONCURRENT emulated
# devices would hold nproc x 2GB of guest RAM. Two is the deliberate default
# (one slow TCG ARM row + one KVM x86 row).
QEMU_JOBS ?= 2
qemu-docker-image: ## build the containerized QEMU runner image (hugmesh-qemu-runner:latest)
	docker build -f docker/Dockerfile.qemu-runner -t hugmesh-qemu-runner:latest .

qemu-docker: ## containerized device tests, Pi rows first (SESSION=out/sessions/<id>; MATRIX_FILTER=rpi5/pki; QEMU_JOBS=2)
	tests/qemu/run-qemu-docker.sh $(if $(SESSION),--session "$(SESSION)",) \
	  $(if $(MATRIX_FILTER),--only "$(MATRIX_FILTER)",) --jobs $(QEMU_JOBS)

qemu-docker-list: ## enumerate the device rows a session's artifacts can boot (nothing runs)
	tests/qemu/run-qemu-docker.sh $(if $(SESSION),--session "$(SESSION)",) --list

# Whole-mesh save (#50 item 10): every LIVE emulated device's disk + its KEYS
# stick payload into ONE flashable save-set under out/qemu-runs/saves/. Drives
# the SAME Qt-free core the Studio uses (core/emulation_save.py), which in turn
# drives the landed run-qemu-docker.sh --save-device per device — no new copy
# mechanism. `-plan` previews (nothing pauses); `save` acts. Knobs:
# SAVE_SESSION=name, SAVE_ONLY=rpi5 (label substring), SAVE_OVERWRITE=1,
# QEMU_WORK=dir (the runner --work the mesh is running in).
.PHONY: qemu-save-mesh qemu-save-mesh-plan
_EMU_SAVE_ARGS = $(if $(QEMU_WORK),--work "$(QEMU_WORK)") \
  $(if $(SAVE_SESSION),--session "$(SAVE_SESSION)") \
  $(if $(SAVE_ONLY),--only "$(SAVE_ONLY)") \
  $(if $(filter 1,$(SAVE_OVERWRITE)),--overwrite) \
  --generator-dir .

qemu-save-mesh-plan: ## preview saving the WHOLE emulated mesh (disk budget + KEYS sticks; nothing runs)
	@PYTHONPATH=studio python3 -m hugmesh_studio.core.emulation_save plan $(_EMU_SAVE_ARGS)

qemu-save-mesh: ## save EVERY live emulated device's disk + KEYS stick to a flashable set (SAVE_ONLY=… SAVE_SESSION=…)
	@PYTHONPATH=studio python3 -m hugmesh_studio.core.emulation_save save $(_EMU_SAVE_ARGS)

# Whole-mesh emulation, one lane end to end: boot/inspect/stop the emulated mesh
# through the SAME Qt-free facade the Studio pages and the TUI drive
# (core/emulation.py), which composes qemu_tests + qemu_devices + mesh_emulation +
# emulation_save — no argv is spelled here that a core does not author. Knobs:
# SESSION=<name|path> (default: the newest COMPLETE session — a partial, aborted
# session is skipped, not silently half-booted), QEMU_WORK=dir, QEMU_JOBS=N (the
# keep-alive boot-admission gate; 0 = ungated), JSON=1 on status.
.PHONY: mesh-emu-up mesh-emu-status mesh-emu-down
_MESH_EMU_ARGS = $(if $(SESSION),--session "$(SESSION)") \
  $(if $(QEMU_WORK),--work "$(QEMU_WORK)") \
  $(if $(QEMU_JOBS),--jobs $(QEMU_JOBS)) \
  --generator-dir .

# FROM_SAVE=<mesh-stamp|dir> boots the saved rows from a mesh save-set instead of
# the goldens (the saves are never written; see tests/qemu/README.md).
mesh-emu-up: ## boot the WHOLE mesh emulated: --keep-alive fan-out over the session, device registry, web front door (FROM_SAVE=mesh-<stamp> resumes a save)
	@PYTHONPATH=studio python3 -m hugmesh_studio.core.emulation up $(_MESH_EMU_ARGS) $(if $(FROM_SAVE),--from-save "$(FROM_SAVE)")

mesh-emu-status: ## reconciled per-device state + verdicts for the emulated mesh (JSON=1 for machine-readable)
	@PYTHONPATH=studio python3 -m hugmesh_studio.core.emulation status $(_MESH_EMU_ARGS) $(if $(filter 1,$(JSON)),--json)

mesh-emu-down: ## stop every emulated device the harness started (sweeps stale port claims too)
	@PYTHONPATH=studio python3 -m hugmesh_studio.core.emulation down $(_MESH_EMU_ARGS)

# ── kind SSO e2e — the same native-login proof the compose stack runs
# (tests/e2e/specs/27-native-login.spec.ts), against a REAL kind cluster
# running the GitOps payload (ArgoCD + Vault/ESO/Casdoor + fe-gateway + BFFs).
# Flow: kind-images builds the first-party images from ./.stack-src and
# `kind load`s them under the exact rendered refs; kind-up brings up
# bootstrap-kind.sh KIND_PROFILE=sso (apps + Vault KV + e2e identity seed);
# kind-e2e resolver-maps hugmesh.net -> 127.0.0.1 (kind-local.yaml maps
# the internal ingress out on :8443) and runs spec 27. No /etc/hosts edits,
# no sudo. See specs/cluster/bootstrap/kind-local/README.md.
# ONLY=<repo>[,<repo>...] rebuilds a SUBSET rather than every image — the
# difference between a one-image UI iteration and a full rebuild that includes
# three unrelated Java builds. Unknown names FAIL rather than filtering to
# nothing, because a typo that loads no image while exiting 0 leaves the cluster
# serving the old code and looks exactly like "my fix did not work":
#   make kind-images ONLY=hugmesh-host-shell
#   make kind-images ONLY=hugmesh-host-shell,hugmesh-login-ui
kind-images: stack-clone stack-m2-bootstrap ## build + `kind load` the SSO-slice first-party images (ONLY=repo[,repo] for a subset)
	ONLY='$(ONLY)' bash scripts/kind-load-images.sh

# KIND_ADDONS — the infra add-on SELECTION channel (operator ask 2026-08-26).
# `make kind-up` used to pass KIND_PROFILE and MFA and nothing else, so the only
# way to add an infra Application to the curated set was to edit
# bootstrap-kind.sh. That is why apps/01-metrics-server.yaml sat in no profile
# while the sso profile deployed seven HPAs with no resource-metrics API to read.
#
#   make kind-up                              # default: KIND_ADDONS=metrics-server
#   make kind-up KIND_ADDONS=metrics-server,keda
#   make kind-up KIND_ADDONS=none             # opt OUT (the HPAs go inert again)
#
# PASSED ONLY WHEN NON-EMPTY, and that is load-bearing rather than tidy. make
# expands an unset variable to the empty string, so an unconditional
# `KIND_ADDONS='$(KIND_ADDONS)'` would hand the script an EMPTY value on every
# plain `make kind-up`. The script reads empty as UNSET (falling back to its own
# default) for exactly that reason — but relying on that would put the default in
# two places, and the one in the Makefile would be the silent one. Leaving the
# assignment out entirely keeps bootstrap-kind.sh the single authority on what
# "no selection" means. `none` is the spelling for "none of them".
_KIND_ADDONS_ENV := $(if $(strip $(KIND_ADDONS)),KIND_ADDONS='$(strip $(KIND_ADDONS))',)

# KIND_DOMAINS=0 skips the per-domain look door (scripts/kind-local-domains.sh) that
# `make kind-up` adds once the bootstrap succeeds. A failure there is REPORTED and
# does not fail the bring-up (the mesh is up without it); `make kind-domains` retries.
KIND_DOMAINS ?= 1

kind-up: ## bring up the kind SSO slice (KIND_PROFILE=sso bootstrap: apps + Vault KV + e2e seeds; MFA=1 flips gateway mfa.enabled; KIND_ADDONS=<slug,...>|none selects infra add-ons; SKIP_EGRESS_PREFLIGHT=1 for an air-gapped host; KIND_DOMAINS=0 skips the sample domains)
	KIND_PROFILE=sso MFA='$(MFA)' $(_KIND_ADDONS_ENV) bash specs/cluster/bootstrap/kind-local/bootstrap-kind.sh
	$(if $(filter 0,$(KIND_DOMAINS)),@echo "==> KIND_DOMAINS=0: the per-domain look door is skipped",bash scripts/kind-local-domains.sh up || echo "WARN: the per-domain look door did not come up (the mesh itself is up): see the message above, then run \`make kind-domains\`")
	@KIND_ADDONS='$(KIND_ADDONS)' bash scripts/kind-extras.sh post || echo "WARN: the add-on follow-up steps (images, lean replicas, headscale keys, domain) did not all run: make kind-extras"
	@case ",$(KIND_ADDONS)," in *,media,*|*,all,*) bash scripts/kind-poisoner.sh up || echo "WARN: the AI media cloak did not come up (the mesh itself is up): run 'make kind-poisoner-status'" ;; esac

kind-extras: ## forum + moderation apps, and (HS_HOST=hs.<domain>) a headscale pod with its Vault keys seeded
	bash scripts/kind-extras.sh all

kind-lean: ## HPA minReplicas 1 on every kind Application (saves ~1 GB on a one-node lane; bootstrap does it unless KIND_LEAN=0)
	python3 specs/cluster/bootstrap/kind-local/kind-lean.py

kind-domains: ## give the kind lane the Docker lane's domains: a per-Host look door + /hug-domains.json, with sample domains acme.localhost and example.localhost when none are recorded (idempotent; run after kind-up)
	bash scripts/kind-local-domains.sh up

kind-domains-down: ## remove the kind lane's look door and domain Ingresses (only the objects labelled hugmesh.net/local-domains)
	bash scripts/kind-local-domains.sh down

kind-domains-status: ## read-only: is the look door there, and does it answer for every domain? (non-zero when not)
	bash scripts/kind-local-domains.sh status

kind-e2e: playwright-deps ## run the native-login e2e (spec 27) against the kind cluster
	cd tests/e2e && \
	  SNAP_BASE_URL='https://hugmesh.net:8443' \
	  NODE_OPTIONS="--require $$PWD/tools/host-map.cjs" \
	  SNAP_HOST_RESOLVER='MAP hugmesh.net 127.0.0.1, MAP *.hugmesh.net 127.0.0.1' \
	  npx playwright test specs/27-native-login.spec.ts

# ── kind MFA e2e — spec 29 against the REAL kind cluster, at whatever posture that
# cluster is ACTUALLY holding.
#
# `make kind-up MFA=1` exists so the kind lane can carry live route-level MFA
# enforcement (§8 of docs/MFA-ROLLOUT.md), but until this target there was no way to
# RUN the MFA spec against either kind lane: kind-e2e runs spec 27 only. The two lanes
# needed different coverage and got none.
#
# The posture is READ BACK off the running gateway pod (scripts/kind-mfa-posture.sh),
# never taken from the caller's shell and never inferred from the repo. It cannot be
# inferred from the repo: kind-up flips MFA through an ArgoCD helm PARAMETER, so the
# committed chart says `mfa.enabled: false` on a cluster that is enforcing. Spec 29
# SELECTS between its OFF-posture block and its per-row enforcement block on that
# value, so reading it live means either lane is self-describing and neither can run
# the wrong block. The helper is fail-closed: no cluster, no reading, no run.
kind-e2e-mfa: playwright-deps ## run the MFA e2e (spec 29) against the kind cluster at its LIVE posture
	@posture="$$(bash scripts/kind-mfa-posture.sh --value)" || exit 1; \
	  echo "==> kind gateway APP_MFA_ENABLED=$${posture} (read from the running pod; flip with 'make kind-up MFA=1')"; \
	  cd tests/e2e && \
	    SNAP_BASE_URL='https://hugmesh.net:8443' \
	    SNAP_HOST_RESOLVER='MAP hugmesh.net 127.0.0.1, MAP *.hugmesh.net 127.0.0.1' \
	    APP_MFA_ENABLED="$${posture}" \
	    npx playwright test specs/29-mfa-privileged-floor.spec.ts

kind-mfa-posture: ## print the kind gateway's LIVE APP_MFA_ENABLED (fail-closed; never guesses)
	@bash scripts/kind-mfa-posture.sh

# ── kind .onion front door (hugmesh-generator#577, operator decision 67 = B) ──
# A HOST tor, run as YOU (no sudo, no system service, no /etc/tor), publishes the
# kind node's host ports as a v3 onion: HiddenServicePort 443 -> 127.0.0.1:8443
# (kind-local.yaml's TLS door, the same shape as the node contract in
# specs/usr/sbin/hugmesh-tor-reconcile) and 80 -> 127.0.0.1:8080 (force-ssl-
# redirected to https by the fe-gateway Ingress). The minted onion is admitted on
# that Ingress by ONE appended helm parameter, ingress.extraHosts[N], written
# read-modify-write so kind-up's className / force-ssl-redirect / MFA=1
# parameters survive. State (keys, torrc, pid, log) lives in the gitignored
# tests/stack/.run/kind-tor/; the keys are kept across kind-tor-down, so the
# address is stable. A `make kind-up` re-run rewrites the gateway's helm
# parameters and drops the onion rule — `make kind-tor` again restores it, and
# kind-tor-status says when it is missing. Full notes: docs/TOR-HIDDEN-SERVICE.md.
#
#   make kind-up && make kind-images && make kind-tor && make kind-e2e-tor
#
# KIND_TOR_SOCKS_PORT (default 9052, NOT 9050, which a system tor or the compose
# lane's tor client may hold) is the client-side SOCKS port; a busy port is refused.
kind-tor: ## publish the kind front door as a v3 .onion via a HOST tor run as you (no sudo); run after kind-up
	bash scripts/kind-tor.sh up

kind-tor-down: ## stop the kind lane's host tor and drop its onion from the Ingress (onion keys are KEPT)
	bash scripts/kind-tor.sh down

kind-tor-status: ## is the kind lane's tor alive, and does the Ingress admit its onion? (non-zero when not)
	bash scripts/kind-tor.sh status

# The @env:kind @via:onion scenario (tests/e2e/features/platform/tor-onion-kind.feature).
# The onion is read from the LIVE tor (`kind-tor.sh onion` refuses a leftover
# hostname) and travels as SNAP_ONION_BASE_URL with SNAP_PROXY = that tor's SOCKS
# port; the steps build their own proxied browser context from the two
# (specs/helpers.ts onionContext, the compose lane's seam from #576). The @env:kind
# baseURL stays the LOCAL kind door, because world.ts's availability probe is an
# unproxied Node request that could never reach an onion. run.sh --via onion runs
# ONLY @via:onion @env:kind scenarios and FAILS unless one passed and none skipped.
kind-e2e-tor: ## run the @env:kind @via:onion e2e through the kind onion (needs kind-up + kind-tor)
	@$(E2E_READY) || exit 2
	@onion="$$(bash scripts/kind-tor.sh onion)" || exit 1; \
	  bash scripts/kind-tor.sh status || exit 1; \
	  socks="$$(bash scripts/kind-tor.sh socks)"; \
	  echo "==> kind onion door: https://$${onion}/ via $${socks}"; \
	  SNAP_ONION_BASE_URL="https://$${onion}" SNAP_PROXY="$${socks}" \
	    bash tests/e2e/run.sh --bdd --env kind --via onion

# kind-tunnel — the go-live "cloudflare-tunnel" door on the kind lane. A pinned cloudflared on the
# host network dials 127.0.0.1:8443 (the kind node's TLS door); the public hostname's origin is set in
# the Cloudflare dashboard (Service https://127.0.0.1:8443, No TLS Verify). Fails closed: it needs
# KIND_TUNNEL_ACCESS_CONFIRMED=1 (an access policy gates the hostname), KIND_TUNNEL_DOMAINS (each must
# answer 200 through the local door; `make kind-domains` first) and a mode-600 token file
# (KIND_TUNNEL_TOKEN_FILE, default tests/stack/.run/kind-tunnel/tunnel-token). Full notes:
# docs/KIND-TUNNEL.md.
#
#   make kind-up && make kind-images && make kind-domains && make kind-tunnel
kind-tunnel: ## publish the kind front door through a Cloudflare tunnel (needs KIND_TUNNEL_DOMAINS, KIND_TUNNEL_ACCESS_CONFIRMED=1, a token file); run after kind-up
	bash scripts/kind-tunnel.sh up

kind-tunnel-down: ## stop the kind lane's tunnel container (the token file is KEPT)
	bash scripts/kind-tunnel.sh down

kind-tunnel-status: ## is the kind lane's tunnel running AND connected to the Cloudflare edge? (non-zero when not)
	bash scripts/kind-tunnel.sh status

# stack-tunnel — the same Cloudflare-tunnel door for the DOCKER mesh (`make stack-up`, the Studio's
# Docker route): cloudflared dials https://127.0.0.1:$(PUBLIC_HTTPS_PORT). Needs STACK_TUNNEL_DOMAINS,
# STACK_TUNNEL_ACCESS_CONFIRMED=1 and a token file (STACK_TUNNEL_TOKEN_FILE, default
# tests/stack/.run/stack-tunnel/tunnel-token), and refuses while a Casdoor still takes the factory admin
# login (run make stack-seed). Notes: the header of scripts/kind-tunnel.sh (TUNNEL_LANE=stack).
stack-tunnel: ## publish the Docker mesh's front door through a Cloudflare tunnel (STACK_TUNNEL_DOMAINS, STACK_TUNNEL_ACCESS_CONFIRMED=1, a token file)
	TUNNEL_LANE=stack PUBLIC_HTTPS_PORT='$(PUBLIC_HTTPS_PORT)' bash scripts/kind-tunnel.sh up

stack-tunnel-down: ## take the Docker mesh's tunnel down (the token file is KEPT)
	TUNNEL_LANE=stack bash scripts/kind-tunnel.sh down

stack-tunnel-status: ## is the Docker mesh's tunnel running AND connected, and which domains went live? (non-zero when not)
	TUNNEL_LANE=stack PUBLIC_HTTPS_PORT='$(PUBLIC_HTTPS_PORT)' bash scripts/kind-tunnel.sh status

kind-tunnel-check: ## offline: pin the kind tunnel's refusals, argv and secret handling (stubbed docker/curl; no cluster, no network)
	bash tests/scripts/test-kind-tunnel.sh

kind-anubis: ## put the Anubis proof-of-work gate in front of the kind lane's domain door (run before make kind-tunnel)
	bash scripts/kind-anubis.sh up

kind-anubis-down: ## send the domain door back to the look door and remove Anubis
	bash scripts/kind-anubis.sh down

kind-anubis-status: ## read-only: is the gate there, and does a browser request get the challenge? (non-zero when not)
	bash scripts/kind-anubis.sh status

kind-poisoner: ## run the AI media cloak on the kind lane, CPU-only: build+load the worker, deploy it, turn the user-bff flag on (idempotent; run after kind-up)
	bash scripts/kind-poisoner.sh up

kind-poisoner-down: ## remove the cloak worker and turn the user-bff flag off
	bash scripts/kind-poisoner.sh down

kind-poisoner-status: ## read-only: is the cloak worker up and the BFF flag on? (non-zero when not)
	bash scripts/kind-poisoner.sh status

kind-poisoner-check: ## offline: pin the kind-lane adaptation of the media-poisoner manifests (no cluster, no network)
	bash tests/scripts/test-kind-poisoner.sh

kind-anubis-check: ## offline: pin kind-anubis (stubbed kubectl/curl; no cluster, no network)
	bash tests/scripts/test-kind-anubis.sh

kind-tor-check: ## offline: pin the kind onion door (torrc 443 -> 127.0.0.1:8443, the Ingress extraHost render, no sudo)
	bash tests/scripts/test-kind-tor.sh

# The BEHAVIOURAL half of the metrics-server add-on. Asserting that
# 01-metrics-server.yaml is in an array proves the string is in the array and
# nothing else; this asks the CLUSTER whether metrics.k8s.io answers and whether a
# named HPA has stopped reporting <unknown>. SKIPS LOUDLY (exit 0, with the reason
# and the words "nothing was measured") when there is no cluster, and never
# creates one — a bring-up is minutes of image pulls and is the operator's call.
# NOT in the pre-merge shell-suite gate for exactly that reason: on a hosted
# runner it could only ever skip. Run it after `make kind-up`.
kind-metrics-check: ## ask the LIVE kind cluster whether the metrics API answers and the HPAs read real numbers
	bash tests/scripts/test-kind-metrics-api.sh

# The kind lane's service-selection channel, offline (Studio -> Makefile ->
# bootstrap-kind.sh). Also gated pre-merge in .github/workflows/shell-suites.yml.
kind-addon-check: ## offline: prove a KIND_ADDONS selection reaches bootstrap-kind.sh
	bash tests/scripts/test-kind-addon-channel.sh

# Per-node Wi-Fi, VPN and PKI discovery (#1554), offline: the builders' flag library
# and the on-node provision/discover scripts. Also gated pre-merge in
# .github/workflows/shell-suites.yml.
node-network-check: ## offline: the per-node Wi-Fi/VPN/PKI-discovery flags, bake and on-node scripts
	bash tests/scripts/test-node-network-lib.sh
	bash tests/scripts/test-net-provision-discover.sh

kind-down: ## delete the kind cluster
	kind delete cluster --name $${KIND_CLUSTER_NAME:-hugmesh-local}

# The NON-destructive stop, and its resume (hugmesh-generator#356, decision 44 = a).
#
# `kind-down` above is the destructive one and stays that way: it deletes the
# cluster, its Vault KV, its Casdoor identities and every seeded account, and the
# next `kind-up` is a full cold bring-up that comes back EMPTY until reseeded.
# `kind-halt` is the other half the lane never had — stop WITHOUT destroying.
#
# It is a matched PAIR and both halves must exist for either to be honest:
#   * halt alone would be a lie if it only scaled, because every live Application
#     here carries syncPolicy.automated {prune, selfHeal} and would scale the
#     workloads straight back up. So halt suspends auto-sync too.
#   * a suspend that is never undone is WORSE than no halt, because the cluster
#     then silently stops tracking git. So resume exists, and it restores exactly
#     what halt recorded — never "everything", which would undo a deliberate
#     suspend someone else made.
#
# The record lives in a ConfigMap INSIDE the cluster, which is what makes these
# three targets work with no Studio running: a halted cluster whose only resume
# path was a GUI would be a trap.
#
# AND IT IS WRITTEN BEFORE THE FIRST MUTATION, which is the line the whole pair
# hangs on. The Studio runs `kind-halt` with a Cancel button that terminates the
# process group, so the halt can stop between any two API calls; written last, a
# cancelled halt left the cluster halted with NO record of how to undo it, and the
# only way out was `kind-down && kind-up` — destroying the cluster, the one outcome
# #356 exists to prevent. Written first, a cancelled halt is fully undoable by
# `kind-resume` and can be finished by running `kind-halt` again. If the record
# cannot be written, NOTHING is halted (exit 5).
kind-halt: ## stop the DevOps lane WITHOUT deleting it (scale mesh workloads to 0 + suspend ArgoCD auto-sync; `kind-down` is the destructive one)
	bash scripts/kind-halt.sh halt

kind-resume: ## undo `kind-halt`: restore exactly the replica counts and the auto-sync it recorded
	bash scripts/kind-halt.sh resume

kind-halt-status: ## read-only: is the DevOps lane halted, and what did the halt suspend?
	bash scripts/kind-halt.sh status

# Offline guard for the pair above. Stubs kind/docker/kubectl on PATH and proves
# every refusal actually bites — above all that a census which ERRORS is never
# read as "no cluster".
kind-halt-check: ## offline: prove kind-halt's refusals bite (stubbed kind/docker/kubectl; touches no cluster)
	bash tests/scripts/test-kind-halt.sh

# Offline guard for bootstrap-kind.sh's halt-record read (#529): `make kind-up`
# over a halted cluster must refuse and name `make kind-resume`, an unreadable
# record must refuse too, and only NotFound may take the reuse path.
kind-up-halt-check: ## offline: prove kind-up refuses a HALTED cluster (stubbed kind/kubectl/docker; touches no cluster)
	bash tests/scripts/test-kind-up-halted-refusal.sh

# kind-doctor — the standing "can this cluster actually run the mesh?" check.
#
# hugmesh-generator#349: on 2026-09-10 this lane had been dead for two days
# while `kind get clusters` listed the cluster and `kubectl get nodes` said
# Ready. Nineteen pods were in ImagePullBackOff and the failed-pull counter had
# passed thirteen thousand. Two causes, neither detected anywhere: the host had
# lost docker's netfilter rules (so nothing could leave the bridge, while the
# error text said "lookup ... i/o timeout" and read like DNS), and `make
# kind-images` had never run so no first-party image existed in the node at all.
# This target reports; it never repairs.
# KIND_DOCTOR_WARN_ONLY is pinned to 0 here on purpose. The script reads it
# from the AMBIENT environment (bootstrap-kind.sh's closing summary sets it per
# command, which is legitimate), so without this pin an exported value in the
# operator's shell would silently disarm the standing check and make this target
# exit 0 through a cluster that cannot run.
kind-doctor: ## is the kind cluster capable of running the mesh? (egress, images, pods, ArgoCD)
	KIND_DOCTOR_WARN_ONLY=0 bash scripts/kind-doctor.sh

# Offline honesty gate for the two ways kind-up used to report work it had not
# done: an identity seed that exits 0 through Casdoor's HTTP-200 denials, and a
# "idempotent" KV seed that re-minted every password onto Postgres volumes that
# keep the first run's. Runs the REAL seed hook + helpers against stubs — no
# cluster, no kind, no docker, no network. Also runs in CI (lint:kind-bootstrap-honesty).
kind-honesty: ## offline: prove the kind SSO harness cannot report an unperformed seed
	bash tests/scripts/test-kind-bootstrap-honesty.sh

# The doctor's own guard. Offline: stubs docker and kubectl and replays both
# halves of the 2026-09-10 outage (no egress; no first-party image) to prove the
# check actually goes red on each — plus the negative-tooling cases, because a
# guard that goes green when its OWN tooling breaks is worse than no guard.
# It also extracts and EXECUTES bootstrap-kind.sh's egress preflight, the half
# of #350 that can hard-abort a bring-up.
#
# Mutation-tested: 13 mutations of scripts/kind-doctor.sh and
# bootstrap-kind.sh's preflight, all 13 killed, each verified to have actually
# changed the file and each restored to its exact sha256 afterwards. The number
# here is what was measured, not a round claim — an earlier round asserted
# "seven mutations, all seven killed" while three trivial ones survived, every
# one of them in a code path no scenario exercised. Five of these thirteen
# survived here too, until the tests they answer to stopped asking the easy
# question. The battery, and what each survivor taught, is in the header of
# tests/scripts/test-kind-doctor.sh.
kind-doctor-test: ## offline: prove kind-doctor detects the outage it was written for
	bash tests/scripts/test-kind-doctor.sh

# ── local browsing — put ANY front door in THIS machine's browser
# Sits here because the kind lane is its first consumer, but it covers all
# local lanes (LANE=kind|kind-svc|compose|device). The problem it solves is that
# every front door routes by HOST HEADER, the names do not resolve without an
# /etc/hosts entry (root), and the https door pairs a self-signed cert with
# HSTS — which Chrome refuses to let you click through and then remembers for a
# year. hugmesh-view serves the doors as HTTPS on 127.0.0.1 under a
# loopback-only CA and speaks the right Host upstream. NO root, NO /etc/hosts
# edit, and — after one `make view-trust` — no cert prompt either. The domain ->
# port mapping is scripts/hugmesh-view.tsv; every row's port has an env override
# (HUGMESH_VIEW_PORT_<NAME>) so a collision is a one-line fix.
#
# LANE=kind (the default) is ONE door: the host shell. Everything a user
# reaches, they reach THROUGH it as a federated remote, so exposing each service
# on its own side port is how a broken federated route stays invisible.
# LANE=kind-svc opts into the platform's own UIs when you are debugging it.
# See docs/LOCAL-TESTING.md "Browsing the mesh from THIS machine".
# LANE unset: the first of kind, compose whose front door ANSWERS (2026-11-12: the
# hardcoded kind default served 502 on a compose-only machine and still said
# "serving"); none answering is a refusal that names both. An explicit LANE whose
# door is down is served with a warning that names the lane that is up.
view: ## serve the local front doors in the browser (LANE=kind|kind-svc|compose|device, default: whichever is up; OPEN=1 launches it)
	python3 scripts/hugmesh-view.py up $(if $(strip $(LANE)),--lane '$(strip $(LANE))',) --background \
	  $(if $(OPEN),--open,) $(VIEW_ARGS)

# One-time, per workstation. Installs the loopback-only CA into THIS user's own
# NSS stores (~/.pki/nssdb for Chrome, each Firefox profile) — user-writable, no
# root. The CA is name-constrained to localhost/127.0.0.0/8/::1, so it cannot
# vouch for anything but the loopback doors; `make view-untrust` removes it.
view-trust: ## trust the local CA so the doors open with no warning (once per machine)
	python3 scripts/hugmesh-view.py trust $(VIEW_ARGS)

view-untrust: ## remove the local CA from this user's browser trust stores
	python3 scripts/hugmesh-view.py untrust $(VIEW_ARGS)

view-list: ## show the domain -> loopback-port map (no side effects)
	python3 scripts/hugmesh-view.py list $(VIEW_ARGS)

# ALL=1 also stops every OTHER hugmesh-view session of this user (another clone's
# or worktree's, which keep their own state dir and so are invisible to a plain stop).
view-stop: ## stop the background view session (and sweep any stale port-forwards; ALL=1: every tree's)
	python3 scripts/hugmesh-view.py stop $(if $(strip $(ALL)),--all,) $(VIEW_ARGS)

# Offline gate for the above: a fake kubectl and a fake certutil on PATH, HOME
# redirected into a temp dir so no real browser trust store is reachable, a
# loopback stand-in for the upstream, and a NEGATIVE CONTROL per behaviour so
# the gate is proven to bite. No cluster, no network, no root.
view-honesty: ## offline: prove the view tool's rewrites, CA constraints, collisions and cleanup
	bash tests/scripts/test-hugmesh-view.sh

# ── THE e2e TOOLCHAIN PROBE ──────────────────────────────────────────────────
# ONE readiness check, tests/e2e/check-toolchain.sh, and every e2e target below
# runs it in place of the `[ -d tests/e2e/node_modules ]` it used to carry.
#
# WHY. MEASURED 2026-08-27 on origin/main f1c41bb3: `[ -d node_modules ]` is
# satisfied by ANY node_modules, however stale. This box's install predated the
# Gherkin lane, so every e2e target passed its own precondition and then died on
# "Error: Cannot find module 'playwright-bdd'" (playwright.config.ts:2) or "To get
# bddgen CLI please install playwright-bdd" — the OFFLINE guards could not even
# start. The browser half was worse: a Studio-driven run
# (tests/e2e/test-results/studio-20260827-062152/report.json) had 36 of its 38
# failures as "browserType.launch: Executable doesn't exist at
# .../chromium_headless_shell-1228/..." — the pinned @playwright/test wanted
# headless-shell r1228, only r1234 was in ~/.cache/ms-playwright, every browser
# test failed for the TOOLCHAIN and nothing before the run said so.
#
# The probe verifies, offline and in ~0.2s: package.json agrees with the COMMITTED
# package-lock.json; node_modules was written by npm and matches the lock (hidden
# lockfile AND the files on disk); every declared dep require.resolve()s; and the
# chromium + chromium-headless-shell revision the INSTALLED playwright-core's
# browsers.json names is present (INSTALLATION_COMPLETE) under the Playwright
# browsers path (PLAYWRIGHT_BROWSERS_PATH honoured). It prints every missing
# thing and the one command that fixes it. tests/scripts/test-e2e-toolchain-
# readiness.sh is its guard: it breaks synthesised trees each of those ways and
# requires the probe to go red, and renders every target below to prove the
# probe is what they run.
E2E_READY = bash tests/e2e/check-toolchain.sh

# INSTALL, and only when the probe says something is missing. A READY tree is
# left alone (kind-e2e / kind-e2e-mfa / e2e depend on this target, so it has to
# be free when there is nothing to do) — but the skip is decided by the PROBE,
# never by the directory existing.
#
# `npm ci`, with NO `|| npm install` fallback. The old recipe's fallback is how a
# lock that had drifted from package.json (playwright-bdd declared, never locked)
# installed "successfully" for weeks while `npm ci` on the same tree could not
# succeed at all. package-lock.json is now COMMITTED; drift between it and
# package.json is a repo defect, and this target says so and stops.
#
# `--with-deps` is OPT-IN (PLAYWRIGHT_WITH_DEPS=1): it runs the distro package
# manager under sudo, wants a Debian-ish root, and this box has NO sudo, so the
# default is the plain `npx playwright install chromium` that works anywhere the
# system libraries are already present. Set it once on a fresh Debian/Ubuntu CI
# image. The probe runs again at the end so the target cannot exit 0 with the
# toolchain still broken.
playwright-deps: ## install the e2e toolchain (npm ci + chromium) unless tests/e2e/check-toolchain.sh already says READY (PLAYWRIGHT_WITH_DEPS=1 adds --with-deps; needs sudo)
	@if $(E2E_READY); then exit 0; fi; \
	  cd tests/e2e && \
	  { npm ci || { echo "==> npm ci FAILED. If it reported package.json and package-lock.json out of sync: run 'npm install' in tests/e2e and COMMIT tests/e2e/package-lock.json (it is tracked; the old fallback to a plain install, which hid exactly this, is gone on purpose)."; exit 2; }; } && \
	  npx playwright install $(if $(PLAYWRIGHT_WITH_DEPS),--with-deps ,)chromium && \
	  cd ../.. && $(E2E_READY)

# E2E_ARGS here is NOT the same shape as stack-e2e's. There, `npx playwright test`
# is the DIRECT consumer and bare argv is correct. This lane interposes a shell
# script whose parser ends in `*) echo "Unknown arg: $1"; usage 1`, so an
# unseparated `--grep @smoke` (or a bare spec path) is a HARD ERROR, not a
# passthrough — which is exactly how this target shipped broken on 2026-08-26.
# The `--` is therefore load-bearing, and the $(if ...) keeps an unset E2E_ARGS
# from emitting a dangling separator. e2e-list below must stay identical, and
# tests/qemu/qemu-e2e-lane_test.sh asserts BOTH by rendering `make -n` and feeding
# the result to the real parser.
e2e: playwright-deps ## boot ROLE/ARCH in QEMU and run the Playwright e2e (default: x86 backend-gpu)
	$(SUDO) tests/qemu/run-qemu-e2e.sh -w "$(WORK_DIR)" --target $(if $(filter arm64,$(ARCH)),pi,x86) --role $(ROLE) $(if $(E2E_ARGS),-- $(E2E_ARGS))

# Enumerate what the QEMU Playwright lane WOULD run — the boot plan plus the spec
# tree — as one JSON document. NO root, no image, no network, no boot: `--list`
# runs before run-qemu-e2e.sh's artifact-autodetect, so a tree that has built
# nothing yet still describes the lane (missing artifacts come back as nulls).
# Deliberately NOT gated on playwright-deps: the spec half degrades to a LOUD,
# named skip inside the JSON when tests/e2e/node_modules is absent, and the boot
# plan is still worth answering. tests/qemu/qemu-e2e-lane_test.sh pins both halves.
e2e-list: ## enumerate the QEMU Playwright lane (boot plan + specs) as JSON; boots nothing, needs no root
	@tests/qemu/run-qemu-e2e.sh -w "$(WORK_DIR)" --target $(if $(filter arm64,$(ARCH)),pi,x86) --role $(ROLE) --list $(if $(E2E_ARGS),-- $(E2E_ARGS))

ci: ## FULL pipeline: wipe -> build the whole fleet (Docker) -> QEMU-emulate + e2e (long; hours)
	$(MAKE) rebuild
	$(MAKE) e2e

ci-quick: ## fast pipeline: build only x86 backend-gpu (Docker) -> emulate + e2e (host KVM)
	$(MAKE) clean
	$(MAKE) x86-backend-gpu
	$(MAKE) e2e ARCH=x86 ROLE=backend-gpu

## ── deprecated aliases (kept for muscle memory) ───────────────────────
docker: docker-image ## alias for docker-image (build the builder image)

docker-build: ## DEPRECATED: builds now default to Docker — just run `make build-all`
	@echo "Builds default to Docker now: run 'make build-all' (or 'make <target>')."
	@echo "Use NATIVE=1 for a local-Gentoo (host/in-container) build."

## ── LOCAL STACK (docker-compose; clone+build+run the whole platform) ──────────
# Runs the ENTIRE HugMesh platform on x86_64 via docker-compose, building every
# service from its cloned repo. Linux: `make stack-up`. Windows (Docker Desktop):
# scripts/stack-up.ps1. See docs/LOCAL-STACK.md.
#
# ENV selector (same test|prod knob as the image build): test = local placeholder
# Casdoor issuer (http://localhost:8000); prod = the REAL issuer (CASDOOR_ISSUER
# or https://id.<DOMAIN>; prod creds come from your env / keys USB, NOT committed).
# SOCIAL=1 also brings up the heavy tuwunel/Mastodon tier (the `social` profile).
#
# STACK_BIND_ADDR (NEW-15): the host address the identity provider and the social
# servers are published on: Casdoor :8000 (and BRAND_B's :8001, the Studio's per-domain
# Casdoors :8001+), tuwunel :8008, Mastodon :3000/:4000, phpBB :8081, Akkoma :4001.
# UNSET = 127.0.0.1, this machine only. The compose files read
# ${STACK_BIND_ADDR:-127.0.0.1} themselves, so `make stack-up STACK_BIND_ADDR=0.0.0.0`
# (a command-line variable reaches the recipe's environment) is the explicit opt-in
# for LAN exposure; run `make stack-seed` first, which moves Casdoor's built-in admin
# off the upstream factory-default password onto this checkout's generated
# CASDOOR_ADMIN_PASSWORD (tests/stack/.env, tests/stack/gen-casdoor-admin-env.sh).
# The front door (PUBLIC_HOST_PORT / PUBLIC_HTTPS_PORT / ANUBIS_HOST_PORT) is not
# affected (it has its own PUBLIC_BIND_ADDR below). A non-loopback STACK_BIND_ADDR is REFUSED by `make stack-up` while any Casdoor still
# accepts the factory admin (tests/stack/lan-bind-preflight.sh): stack-up on loopback, stack-seed, then
# the bind. Guards: tests/scripts/test-stack-idp-exposure.sh (static + stub) and
# tests/stack/test-stack-idp-exposure-live.sh (a throwaway Casdoor).
STACK_COMPOSE   := tests/stack/compose.local.yaml

# BRAND=<name> on a stack-* goal: run the Docker stack AS that brand. `make stack-up BRAND=acme`
# used to ignore the brand (only the image builders read brands/<name>.{yaml,conf}), so a
# brand's mesh still called itself HugMesh on hugmesh.net. studio core/brand_profile.py reads
# the profile with a strict allowlist (never `source`s it); on stack-up it writes the stack's
# OWN look, tests/stack/.theme.css, with the brand's title as the header text and its login
# colours/font (what the shell and sign-in page say), and it supplies DOMAIN from the
# profile's first domain when the caller named none (DOMAIN=... on the command line wins).
# Every other stack-* goal only READS the profile, so stack-seed / stack-down see the same
# DOMAIN (in ENV=prod it sets the Casdoor issuer) and never rewrite the look. A profile that
# cannot be used STOPS make, naming why. The look file persists like any other: delete
# tests/stack/.theme.css to go back to the shipped look. Guard: studio/tests/test_brand_profile.py.
STACK_BRAND_GOAL := $(if $(filter stack-%,$(MAKECMDGOALS)),1,)
ifneq ($(and $(strip $(BRAND)),$(STACK_BRAND_GOAL)),)
STACK_BRAND_OUT := $(shell cd studio && python3 -m hugmesh_studio.core.brand_profile $(if $(filter stack-up,$(MAKECMDGOALS)),apply,show) --brand '$(BRAND)' --generator-dir '$(CURDIR)')
ifeq ($(strip $(STACK_BRAND_OUT)),)
$(error BRAND=$(BRAND) cannot be used for the stack: see the brand_profile message above (profiles live in brands/<name>.yaml or brands/<name>.conf))
endif
ifeq ($(strip $(DOMAIN)),)
DOMAIN := $(patsubst DOMAIN=%,%,$(filter DOMAIN=%,$(STACK_BRAND_OUT)))
endif
endif
STACK_SRC       ?= $(CURDIR)/.stack-src
# tests/stack/.local.mk: this machine's own stack knobs (gitignored), e.g. `PUBLIC_BIND_ADDR := 127.0.0.1`
# or `GAMES_SRC := $(HOME)/Github/hugmesh-games`. A `make stack-up` the Studio runs passes no command-line
# variables, so a knob that must survive it lives here. Included BEFORE the `?=` defaults below.
-include tests/stack/.local.mk
PUBLIC_HOST_PORT ?= 8088
# HTTPS twin of the front door (the https-front TLS terminator in the compose
# file proxies it to the same fe-gateway). 8488 pairs with 8088; 8443 is NOT
# the default because dev boxes commonly have something else on it already.
PUBLIC_HTTPS_PORT ?= 8488
# PUBLIC_BIND_ADDR: the host address the front door (fe-gateway $(PUBLIC_HOST_PORT), https-front
# $(PUBLIC_HTTPS_PORT), the Anubis gate) is published on. UNSET = every interface, as always
# (a LAN test and the Studio's other machines rely on it). `make stack-up PUBLIC_BIND_ADDR=127.0.0.1`
# keeps it on this machine, the setting for a stack whose only public doors are a tunnel running
# on this host (a cloudflared reaching https://127.0.0.1:$(PUBLIC_HTTPS_PORT)) and a Tor onion.
PUBLIC_BIND_ADDR ?=
# Per-machine TLS material for the https front door — minted by `make
# stack-certs` (gen-certs.sh), gitignored. NOT tests/stack/certs: those are
# committed mock-stack fixtures whose leaf key is public in the repo.
STACK_TLS_DIR   := tests/stack/.tls-front
GIT_BASE        ?= https://github.com/hugmesh
GIT_REF         ?= main
SOCIAL          ?=
# ALTERNATIVE third-party social backends (tests/stack/compose.alt-social.yaml),
# each behind its own compose profile and independent of SOCIAL. phpBB is on by default
# (the forum keeps its categories, topics and posts there; PHPBB= turns it off), Akkoma off:
#   PHPBB=1   phpBB       — alternative FORUM to the first-party forum-ui/-bff
#   AKKOMA=1  Akkoma      — alternative FEDIVERSE server to Mastodon
# They compose with each other and with SOCIAL, e.g.
#   make stack-up SOCIAL=1 AKKOMA=1     (Mastodon AND Akkoma side by side)
PHPBB           ?= 1
AKKOMA          ?=
# WIKI_OFFLINE — the offline wiki reader (tests/stack/compose.wiki-offline.yaml, #1607): the
# snapshot job and kiwix-serve, read at /wiki/offline/. ON by default (operator decision
# 2026-12-30); WIKI_OFFLINE=0 (or empty) leaves its three containers out.
WIKI_OFFLINE    ?= 1
# ...and the mesh's three settings for it (#1607 item 4, the Studio's Offline wiki reader box):
# WIKI_OFFLINE_HOUR / WIKI_OFFLINE_KEEP, the default nightly rebuild hour (UTC, 0-23) and
# snapshots kept (1-10) that every domain follows until its admin saves its own schedule on
# the admin console; WIKI_OFFLINE_MAX_BYTES, the snapshots volume's size cap (all domains
# together, 0 = none; the Studio's default is 5 GiB). Handed to the snapshot job and to the
# wiki BFF (compose.wiki-offline.yaml, compose.local.yaml); both ignore a value out of range.
WIKI_OFFLINE_HOUR      ?= 3
WIKI_OFFLINE_KEEP      ?= 3
WIKI_OFFLINE_MAX_BYTES ?= 5368709120
# ANUBIS=1 — the Techaro Anubis proof-of-work anti-scraper gate in front of the
# web routes (compose.local.yaml's `anubis` profile; the cluster's
# specs/cluster/manifests/anubis). The gate publishes on ANUBIS_HOST_PORT (8923)
# and forwards to the fe-gateway, so 8088/8488 stay the DIRECT doors and 8923 is
# the PoW-gated one. STACK_EGRESS_FLAGS already consumed $(ANUBIS) to select the
# profile, but the knob was never DECLARED here and threaded no env, so
# admin-bff's Anubis console stayed dark even with the gate up;
# STACK_ANUBIS_ENV below is what lights it.
#   make stack-up ANUBIS=1
ANUBIS          ?=
# TOR=1 — publish the local mesh as a Tor v3 .onion (compose.local.yaml's `tor`
# profile; docs/TOR-HIDDEN-SERVICE.md "The local docker mesh"). Starts TWO
# containers: hugmesh-tor serves the onion (:443 -> the TLS front, :80 -> the
# fe-gateway) and hugmesh-tor-client is a SOCKS5 proxy on
# 127.0.0.1:$(TOR_SOCKS_HOST_PORT) that the e2e lane dials the onion through.
# The knob was CONSUMED (STACK_TOR_PROFILE below) long before it was declared
# here — the ANUBIS shape again (hugmesh-generator#586); STACK_TOR_ENV below is
# what threads its two settings, and tests/stack/test-tor-flip-wiring.sh gates
# the whole switch.
#   make stack-up TOR=1        then  make stack-onion   (prints https://<onion>/)
#   make stack-e2e-tor         the @via:onion sign-in, over the real Tor network
# ANUBIS=1 TOR=1: the onion's plain :80 port is sent through the PoW gate instead
# of straight to the fe-gateway. Its :443 port still goes to the TLS front, which
# proxies to the fe-gateway directly, so the https onion door is NOT PoW-gated —
# a recorded residual (#586), not a guarantee this knob makes.
TOR             ?=
TOR_SOCKS_HOST_PORT ?= 9050
# TOR_ONION_DOMAINS="<slug>=<tenant> ..." — per-DOMAIN onions (hugmesh-generator#582,
# decision 68 = A): one more HiddenService per entry, fronting the SAME gateway, each
# registered in the fe-gateway's host map (hugmesh-gateway#38) so its onion Host
# serves <tenant>'s brand. The Studio sets it from the Domain services step's ‘Tor
# front door’ rows; BRAND_B=1 TOR=1 adds `brandb=brandb` on its own, so
#   make stack-up TOR=1 BRAND_B=1   mints TWO onions: the mesh's (default) and brand B's
# (`ls tests/stack/tor-onion/` -> hostname + brandb.hostname). Does nothing without
# TOR=1, and a TOR=1 stack with no Tor domain is the one-onion stack it always was.
TOR_ONION_DOMAINS ?=
# HEADSCALE=1 — a tailnet control server for the LOCAL docker mesh, so it can mint
# pre-auth keys and issue HugMesh tokens (docs/HUGMESH-TOKEN.md) from the web admin
# UI and the Studio (docs/LOCAL-MESH-HEADSCALE.md). Adds compose.local.yaml's
# `headscale` profile (hugmesh-headscale: headscale 0.23.0, policy mode file from
# the DEVICE template, login server https://hs.<domain>:$(PUBLIC_HTTPS_PORT) through
# the HTTPS front door, no new port) and the tests/stack/compose.headscale.yaml
# overlay that hands admin-bff the API key + the issuer key and turns its
# mesh-token endpoint on. Off by default, the tor/anubis shape: a plain stack-up's
# env and compose argv are byte-identical to before. stack-up mints the issuer key
# first (stack-mesh-token-key). Guard: tests/stack/test-headscale-local.sh.
#   make stack-up HEADSCALE=1        then  make stack-mesh-token-key  (prints the fingerprint)
# HEADSCALE_MESH_ID is the mesh id the tokens name and the policy's superadmin ssh
# rule targets (tag:mesh_<id>); ^[a-z0-9][a-z0-9-]{0,62}$.
HEADSCALE       ?=
HEADSCALE_MESH_ID ?= hugmesh-local
# HEADSCALE_SERVER_URL — the login server headscale advertises and tokens carry, when
# the mesh is reached on ANOTHER port than PUBLIC_HTTPS_PORT: a mesh published
# through a tunnel answers on https://hs.<domain> (443), and :$(PUBLIC_HTTPS_PORT) is a
# port on this host only. https://<host>[:<port>], the host inside DOMAIN. Empty =
# https://hs.<domain>:$(PUBLIC_HTTPS_PORT), as before. A node behind Cloudflare's proxy
# still cannot register (it does not pass tailscale's Upgrade request): give hs. a
# DNS-only record, or join over Tor (TOR=1, docs/LOCAL-MESH-HEADSCALE.md).
HEADSCALE_SERVER_URL ?=
# TTS=1 — edge-ai-tts (Piper TTS + visemes; compose.edge-ai-tts.yaml, DEFAULT-OFF)
TTS             ?=
# POISONER=1 — the AI MEDIA CLOAK worker (hugmesh-media-poisoner;
# compose.media-poisoner.yaml, DEFAULT-OFF). Turning this on does BOTH halves,
# which is the whole point of the knob: it starts the worker AND flips the
# user-bff's media.poisoning.enabled, which ships DARK (application.yml
# MEDIA_POISONING_ENABLED:false). With only one half the "AI media cloak" control
# in the user preferences stays greyed out — exactly the state the operator hit
# after enabling every AI service (report 2026-08-14).
#
# Runs CPU-only here: the worker's default image is the lean Pillow+numpy baseline
# with no torch (its Dockerfile is explicit that it "runs on any node, including a
# CPU-only test node"). /health then reports device `cpu`, and the cloak is the
# reduced-strength tier rather than the GPU PGD one — real, and honestly labelled.
#   make stack-up POISONER=1
POISONER        ?=
# The cloak mode applied to an opted-in upload, and what happens when the heavy
# tier is unavailable. Defaults match the BFF's own (glaze / skip); with the
# worker up, `light` is the useful fallback because there IS a CPU tier to fall
# back TO — `skip` would forward the image UNCLOAKED.
POISON_MODE     ?= glaze
POISON_FALLBACK ?= light
# Egress VPN for the local mesh (tests/stack/compose.egress-vpn.yaml): EGRESS_VPN=1
# brings up a fail-closed WireGuard CLIENT container and attaches mastodon-sidekiq's
# netns to it, so Mastodon's outbound federation egresses via the tunnel — the local
# translation of the builder's --egress-vpn FILE lane (build-x86-host-stage4.sh:4258,
# `if ${ROLE_CLIENT} && [ -n "${EGRESS_VPN_FILE}" ]` — the line number drifts, the anchor does not).
# EGRESS_VPN_CONF must point at a provider wg-quick .conf (WireGuard ONLY — .ovpn is
# not supported locally). DEFAULT-OFF; without the conf the VPN container refuses to
# start and the attached service stays down (fail-closed, never a direct leak).
#   make stack-up SOCIAL=1 EGRESS_VPN=1 EGRESS_VPN_CONF=$$HOME/proton-wg0.conf
EGRESS_VPN      ?=
EGRESS_VPN_CONF ?=
# ENV -> Casdoor issuer URI used by every service (overridable via CASDOOR_ISSUER).
ifeq ($(ENV),prod)
CASDOOR_ISSUER ?= https://id.$(if $(strip $(DOMAIN)),$(DOMAIN),hugmesh.net)
else
CASDOOR_ISSUER ?= http://localhost:8000
endif
# External-IdP seam (Entra ID et al — see the azure-image provider's entra/ emit
# from hugmesh-cloud-deploy): OIDC_ISSUER, when set NON-EMPTY, overrides the
# derived CASDOOR_ISSUER above and rides the SAME CASDOOR_ISSUER_URI threading
# below — the CASDOOR_* env NAMES are cross-repo bindings and are deliberately
# NOT renamed. Default/empty = today's Casdoor-derived behavior, byte-for-byte.
#   make stack-up OIDC_ISSUER=https://login.microsoftonline.com/<tenant>/v2.0
OIDC_ISSUER ?=
ifneq ($(strip $(OIDC_ISSUER)),)
CASDOOR_ISSUER := $(OIDC_ISSUER)
endif
# The OTHER HALF of the same seam (the Studio's local-mesh bootstrap exports all
# three vars together — studio core/local_stack_node.py): the external client id
# and JWKS URL, threaded on the SAME frozen CASDOOR_* compose names (cross-repo
# bindings — extend, never rename, exactly like CASDOOR_ISSUER_URI above):
#   OIDC_CLIENT_ID -> CASDOOR_APP_CLIENT_ID  (the BFF login/exchange client id
#                     admin-bff/user-bff read via APP_BFF_OIDC_CLIENT_ID)
#   OIDC_JWKS_URI  -> CASDOOR_JWKS_URI       (where every gateway + resource
#                     server fetches signing keys for JWT validation)
# EMPTY (the default) expands to NOTHING — not to an empty assignment — so the
# compose-side `${CASDOOR_APP_CLIENT_ID:-app-user-bff}` /
# `${CASDOOR_JWKS_URI:-http://casdoor:8000/.well-known/jwks}` defaults apply
# byte-identically AND an operator's own exported override still reaches the
# containers (the STACK_MFA_FLOOR_ENV rule). No JWKS derivation happens here:
# set OIDC_JWKS_URI alongside OIDC_ISSUER (providers differ — Entra serves
# /discovery/v2.0/keys, not /.well-known/jwks; the Studio always derives and
# exports it). NOTE the seam re-points token VALIDATION only: native
# /bff/login, MFA step-up and role claims stay Casdoor-coupled
# (docs/IDENTITY-PROVIDERS.md "Honest limits"), and `make stack-seed` still
# seeds the in-stack Casdoor with its own app-user-bff client, untouched by
# these vars.
#   make stack-up OIDC_ISSUER=https://login.microsoftonline.com/<t>/v2.0 \
#     OIDC_CLIENT_ID=app-mesh OIDC_JWKS_URI=https://login.microsoftonline.com/<t>/discovery/v2.0/keys
OIDC_CLIENT_ID ?=
OIDC_JWKS_URI ?=
STACK_OIDC_ENV := $(if $(strip $(OIDC_CLIENT_ID)),CASDOOR_APP_CLIENT_ID='$(OIDC_CLIENT_ID)' ,)$(if $(strip $(OIDC_JWKS_URI)),CASDOOR_JWKS_URI='$(OIDC_JWKS_URI)' ,)
# Env exported into every compose invocation (build contexts + service env).
# DOCKER_BUILDKIT=1 belt-and-braces: several service Dockerfiles use BuildKit
# syntax (`# syntax=docker/dockerfile:1.7` + RUN --mount=type=secret), which a
# legacy-builder fallback (e.g. an env where the user-scoped buildx plugin in
# ~/.docker/cli-plugins is not visible) fails on with opaque parse errors.
# Translation catalogs the login-ui image ships (comma-separated locale tags).
# EMPTY (default) = English-only: zero catalog files in the image, zero catalog
# requests in the browser. English is the login-ui's source language, so it needs
# no catalog and the default is the smallest artifact. Threaded into the compose
# build arg (tests/stack/compose.local.yaml -> the login-ui Dockerfile's
# ARG HUG_WEB_LOCALES); the Studio sets it via LocalMeshBootstrapConfig.web_locales.
#   make stack-up HUG_WEB_LOCALES=de,fr
#
# RENAME PHASE 3c — DUAL WRITE, new name primary. HUG_WEB_LOCALES is the live
# spelling; SNAP_WEB_LOCALES is the retired one, still ACCEPTED here and still
# EMITTED below. Both halves of that are load-bearing and neither is decoration:
#
#   accepted (input): the Studio that invokes `make stack-up` is a SEPARATELY
#     INSTALLED app pointed at whatever generator checkout the operator has
#     (LocalStackNode.generator_dir), so an older Studio — and every operator
#     habit, script and shell history that says `make stack-up SNAP_WEB_LOCALES=`
#     — can hand this Makefile the old name. A Makefile that read only the new
#     one would take that as "unset", ship English-only, and exit 0. Nothing
#     would print. That silent-empty is the exact failure this rename ladder
#     exists to avoid, so the old name keeps working until phase 4 removes it.
#
#   emitted (output): the value crosses into ANOTHER REPO's image build (the
#     login-ui Dockerfile). That Dockerfile dual-reads today (ARG HUG_WEB_LOCALES
#     + ARG SNAP_WEB_LOCALES, tools/i18n/emit-shipped-locales.mjs prefers the new
#     name when NON-EMPTY), but STACK_SRC is cloned from pinned branches, so the
#     checkout being built is not necessarily new enough to declare the new ARG.
#     Emitting both means the worst case is docker's VISIBLE "build-args were not
#     consumed" warning instead of a silently un-translated UI.
#
# Precedence is NON-EMPTY-wins, not `?=`-style defined-wins, and it has to be:
# the Studio and the Makefile both materialise the new name unconditionally, so
# "defined" carries no information — only emptiness does. Same rule the consumer
# applies (tools/i18n/emit-shipped-locales.mjs webLocalesEnv()); the two ends
# disagreeing about what counts as "set" would put the locale list back in play.
HUG_WEB_LOCALES  ?=
SNAP_WEB_LOCALES ?=
# The one effective value both names carry downstream. `:=` (immediate) and
# defined ABOVE STACK_ENV on purpose — STACK_ENV is itself `:=`, so a variable
# referenced there but assigned later expands to EMPTY and the knob goes dark,
# the same trap STACK_POISONER_ENV's comment pins.
STACK_WEB_LOCALES := $(if $(strip $(HUG_WEB_LOCALES)),$(HUG_WEB_LOCALES),$(SNAP_WEB_LOCALES))
# MANAGED backing services (local-stack validation of managed mode; see
# specs/cluster/backing-services.yaml + docs/MANAGED-SERVICES.md). EMPTY by default
# so compose falls back to the in-stack containers BYTE-IDENTICALLY (the compose
# consumers read `$${MANAGED_*:-in-stack-default}`). Set one to a hosted endpoint to
# point the local stack at an external RDS/Azure-PG, e.g.
#   make stack-up MANAGED_ADMIN_BFF_R2DBC_URL='r2dbc:postgresql://my.rds:5432/adminbff'
# NOTE: the compose stack has no Kafka/ClickHouse/MinIO to replace — those managed
# ids are image-time only; local managed mode is DB-endpoint validation.
MANAGED_ADMIN_BFF_R2DBC_URL    ?=
MANAGED_ADMIN_BFF_LIQUIBASE_URL ?=
MANAGED_FORUM_BFF_R2DBC_URL    ?=
MANAGED_FORUM_BFF_LIQUIBASE_URL ?=
MANAGED_WIKI_BFF_R2DBC_URL     ?=
MANAGED_WIKI_BFF_LIQUIBASE_URL  ?=
# MFA PRIVILEGED FLOOR, opt-in per run — the compose rehearsal of
# docs/MFA-ROLLOUT.md §3 step 7 (the runbook's single most dangerous flag; §2).
# MFA_FLOOR=1 threads APP_MFA_ENFORCE_PRIVILEGED_FLOOR=true into every compose
# gateway, so SUPERADMIN/ADMIN/GAME-MASTER need a FRESH second factor on the
# seeded mfa_required rows and privileged requests answer 503 + Retry-After
# during route-access cold-start priming. tests/e2e/specs/29-mfa-privileged-floor.spec.ts
# gates its floor legs on the SAME variable name, so one spelling drives both.
# EMPTY (the default) expands to NOTHING — not to an empty assignment — so the
# compose-side `${APP_MFA_ENFORCE_PRIVILEGED_FLOOR:-false}` default applies AND
# an operator's own exported override still reaches the containers. The leading
# space lives inside the $(if) then-part so the default STACK_ENV is
# byte-identical, not merely equivalent.
#   make stack-up MFA_FLOOR=1
MFA_FLOOR ?=
STACK_MFA_FLOOR_ENV := $(if $(strip $(MFA_FLOOR)), APP_MFA_ENFORCE_PRIVILEGED_FLOOR='true',)
# ANUBIS=1 also flips admin-bff's Anubis console on (compose defaults it false so
# an untouched bring-up stays byte-identical — the STACK_MFA_FLOOR_ENV rule).
STACK_ANUBIS_ENV := $(if $(strip $(ANUBIS)), ANUBIS_ENABLED='true',)
# TOR=1 threads the client's host port and — with ANUBIS=1 too — points the
# onion's :80 at the PoW gate (hugmesh-anubis BIND :8923). A caller's own
# TOR_ONION_UPSTREAM (command line or environment) always wins. Empty with TOR
# unset, so a plain bring-up's STACK_ENV is byte-identical to before.
STACK_TOR_ANUBIS_UPSTREAM := hugmesh-anubis-onion:8923
# ANUBIS=1 TOR=1 also turns the gate's Secure cookie flag OFF (#627). Anubis
# defaults to `Secure; SameSite=None`, and the onion's :80 door is plain http on
# an origin Chromium does not treat as trustworthy (.onion is not localhost), so
# Chromium drops both cookies, comes back to pass-challenge without them, and
# Anubis answers 500 "Oh noes!" (measured live 2026-09-24). With the flag off
# Anubis sends `SameSite=Lax` and no Secure. The localhost door (8923) works
# either way, since Chromium treats localhost as secure. A caller's own
# ANUBIS_COOKIE_SECURE wins, like TOR_ONION_UPSTREAM.
STACK_TOR_ANUBIS_COOKIE_ENV := $(if $(strip $(ANUBIS_COOKIE_SECURE)),, ANUBIS_COOKIE_SECURE='false')
# HEADSCALE=1 TOR=1: headscale gets a door on the mesh's onion (onion port 8080,
# tests/stack/tor/entrypoint.sh), so a node can join with the login server
# http://<onion>:8080 through Tor (`make stack-onion` prints it). A caller's own
# TOR_ONION_HEADSCALE_UPSTREAM wins, like TOR_ONION_UPSTREAM.
STACK_TOR_HEADSCALE_ENV := $(if $(strip $(HEADSCALE)),$(if $(strip $(TOR_ONION_HEADSCALE_UPSTREAM)),, TOR_ONION_HEADSCALE_UPSTREAM='hugmesh-headscale:8080'),)
STACK_TOR_ENV := $(if $(strip $(TOR)), TOR_SOCKS_HOST_PORT='$(TOR_SOCKS_HOST_PORT)'$(if $(strip $(ANUBIS)),$(if $(strip $(TOR_ONION_UPSTREAM)),, TOR_ONION_UPSTREAM='$(STACK_TOR_ANUBIS_UPSTREAM)')$(STACK_TOR_ANUBIS_COOKIE_ENV),)$(STACK_TOR_HEADSCALE_ENV),)
# SAMPLE DOMAINS — a local lane always has a second name to sign in on. When `make stack-up`
# runs and nobody recorded a domain (the Studio writes tests/stack/.looks/by-host/ only for
# domains it recorded), studio/hugmesh_studio/core/look_serving.py seeds two,
# acme.localhost and example.localhost: each with its OWN look (colour and wordmark, served
# by Host through the HTTPS door) and a `make view` row, both on the superbrand's tenant
# (`default`: same people, same admins). `.localhost` names resolve to this machine in a
# browser with no /etc/hosts edit and no root, and the door's certificate covers
# *.localhost (tests/stack/gen-certs.sh). STACK_SAMPLE_DOMAINS=0 turns it off and removes
# the samples an earlier start left; domains the Studio recorded are never touched.
#
# It is a $(shell) at PARSE time, and only when stack-up is a goal, because the looks gate
# below (STACK_LOOKS_FLAGS) is a parse-time $(wildcard): a prerequisite target would run
# after that line was already expanded and the first start would come up without the
# mount. Every other goal (and `make -n`/`-p` of any other target) writes nothing; a
# `make -n stack-up` parses the Makefile like any run, so it seeds too (the files are
# gitignored generated state, the same the Studio writes). The
# ids it prints are also the per-domain Tor list (STACK_TOR_DOMAINS below), so TOR=1 gives
# each sample its own .onion exactly as it does a recorded domain.
STACK_SAMPLE_DOMAINS ?= 1
STACK_SAMPLES := $(if $(filter stack-up,$(MAKECMDGOALS)),$(strip $(shell cd studio && python3 -m hugmesh_studio.core.look_serving seed-samples --generator-dir $(CURDIR) $(if $(filter 0,$(STACK_SAMPLE_DOMAINS)),--off,))),)
# #582 — per-domain onions. STACK_TOR_DOMAINS is the list a TOR=1 stack mints: the
# caller's TOR_ONION_DOMAINS (or, when it names none, the sample domains above, each on
# the `default` tenant) plus brand B's when BRAND_B=1; EMPTY without TOR=1. When
# it is non-empty — and only then — two things are added, together:
#   * TOR_ONION_DOMAINS='<the list>' in the stack env (STACK_TOR_DOMAINS_ENV);
#   * `-f tests/stack/compose.tor-domains.yaml` on the `up` (STACK_TOR_DOMAINS_FLAGS),
#     the overlay that gives hugmesh-tor the per-domain key volume and hands the
#     fe-gateway the onion host map (APP_TENANCY_HOSTS_FILE). With the map set the
#     gateway REFUSES an onion the map does not name, so hugmesh-tor registers the
#     mesh's own onion as `default` first (the hugmesh-gateway#39 writer contract).
# Both are empty for a stack with no Tor domain, so its env and its compose argv are
# byte-identical to before (TOR=1 alone included). Its own variable, joined into
# STACK_ENV on its first line, so STACK_TOR_ENV above and the STACK_ENV tail keep the
# exact spelling tests/stack/test-tor-flip-wiring.sh's mutators anchor on.
STACK_TOR_DOMAINS_COMPOSE := tests/stack/compose.tor-domains.yaml
STACK_TOR_DOMAINS := $(if $(strip $(TOR)),$(strip $(TOR_ONION_DOMAINS) $(if $(strip $(TOR_ONION_DOMAINS)),,$(foreach s,$(STACK_SAMPLES),$(s)=default)) $(if $(strip $(BRAND_B)),brandb=brandb,)),)
STACK_TOR_DOMAINS_ENV := $(if $(STACK_TOR_DOMAINS), TOR_ONION_DOMAINS='$(STACK_TOR_DOMAINS)',)
STACK_TOR_DOMAINS_FLAGS := $(if $(STACK_TOR_DOMAINS), -f $(STACK_TOR_DOMAINS_COMPOSE),)
# MFA OPERATIONAL FLIP, opt-in per run — issue #47, following the PHPBB=1/AKKOMA=1
# knob precedent. ONE switch, three lanes, and it flips ONLY app.mfa.enabled — the
# freshness window keeps its default (600000) and the privileged floor stays on its
# OWN deliberate switch (MFA_FLOOR=1 above; never coupled to this one):
#   * compose lane (make stack-up MFA=1): threads an EXPLICIT APP_MFA_ENABLED='true'
#     so the run is ON even when the operator's shell exports APP_MFA_ENABLED=false.
#     EMPTY (the default) expands to NOTHING, so the compose-side
#     `${APP_MFA_ENABLED:-true}` dev default applies AND an exported override still
#     reaches the containers — a plain `make stack-up` stays byte-identical.
#   * kind SSO lane (make kind-up MFA=1): threaded into bootstrap-kind.sh, which
#     adds a `mfa.enabled=true` HELM PARAMETER to every gateway Application it
#     applies (a runtime patch, same mechanism as its ingress.className override —
#     the committed chart and specs/cluster/apps stay untouched and default-OFF,
#     which tests/stack/test-gateway-mfa-env.sh and
#     tests/scripts/test-mfa-required-rules.sh keep enforcing).
#   * per-domain/tenant lane: NOT this variable — set MFA=1 in the brand profile
#     (brands/<brand>.conf) and generate-brand-repos.sh renders mfa.enabled: true
#     into that ONE brand's gateway Applications ({{MFA_ENABLED}} token).
# Wiring for all three lanes is gated by tests/stack/test-mfa-flip-wiring.sh.
# ⚠ Enforcement preconditions (enroll BEFORE you enforce, machine-caller census)
# are unchanged: docs/MFA-ROLLOUT.md §2/§3 still apply to every lane.
#   make stack-up MFA=1        /  make kind-up MFA=1
MFA ?=
STACK_MFA_ENV := $(if $(strip $(MFA)), APP_MFA_ENABLED='true',)
# Runtime web-login THEME persistence (tests/stack/.theme.css, gitignored).
# The Studio's theme choice used to travel ONLY as an env var on the GUI's own
# `make` invocation — so any TERMINAL `make stack-up` (a restore, a rebuild, a
# peer's bring-up) silently reverted the login page to the shipped default
# brand, which reads as "my theme choices are not applied". The Studio now also
# WRITES the composed token CSS to this file, and whenever it exists the recipe
# shell threads its text as HUG_THEME_CSS (login-ui's 50-snap-theme.sh writes it
# verbatim at container start — env is the transport BY DESIGN, no image
# rebuild). Delete the file to return to the shipped brand.
#
# ONE spelling is exported here, deliberately, and it is the NEW one. The old
# SNAP_THEME_CSS is not ALSO set because this Makefile and the compose file it
# invokes ($(STACK_COMPOSE), a pinned in-tree path) are always the same checkout
# and cannot version-skew — so a second export would buy no coverage while
# threading a multi-kilobyte CSS blob through argv twice, and running $(cat) a
# second time. The legacy spelling is honoured ONE layer down instead, in
# compose.local.yaml's `${HUG_THEME_CSS:-${SNAP_THEME_CSS:-}}` value, which is
# where a host env set by someone OTHER than this Makefile actually arrives.
STACK_THEME_FILE := tests/stack/.theme.css
STACK_THEME_ENV := $(if $(wildcard $(STACK_THEME_FILE)),HUG_THEME_CSS="$$(cat $(STACK_THEME_FILE))",)
BRANDB_CASDOOR := http://casdoor-brandb.localtest.me:8001
comma := ,
# BRAND_B=1 -> the opt-in per-brand issuer registry (DomainRegistry /
# TenancyResourceServerConfig). Empty otherwise: every service stays
# byte-identical single-issuer (the '=' ConditionalOnExpression never fires).
STACK_BRAND_B_ENV := $(if $(strip $(BRAND_B)),APP_TENANCY_ISSUERS='$(CASDOOR_ISSUER)=default$(comma)$(BRANDB_CASDOOR)=brandb' APP_TENANCY_HOSTS='brandb.localtest.me=brandb' ,)
# AI-cloak env threaded into the user-bff (see the POISONER knob above). Empty
# unless POISONER=1, so the BFF keeps its shipped-dark defaults otherwise. The
# worker URL is the compose service name — the same in-network dial the cluster
# Deployment does via its Service name. MUST be defined ABOVE STACK_ENV: that is
# a `:=` immediate assignment, so a variable referenced there but defined later
# expands to EMPTY and the knob silently does nothing.
STACK_POISONER_ENV := $(if $(strip $(POISONER)),MEDIA_POISONING_ENABLED='true' MEDIA_POISONING_WORKER_URL='http://hugmesh-media-poisoner:8080' MEDIA_POISONING_DEFAULT_MODE='$(POISON_MODE)' MEDIA_POISONING_FALLBACK_MODE='$(POISON_FALLBACK)' ,)
# route-access-db OWNER password: the ROUTE_ACCESS_DB_PASSWORD key in the gitignored
# tests/stack/.env (compose's own auto-loaded env file, so a hand-run compose or the
# Studio's scale button gets it too). compose.local.yaml no longer spells it:
# POSTGRES_PASSWORD and all four gateways' ROUTE_ACCESS_R2DBC_URL read
# ${ROUTE_ACCESS_DB_PASSWORD:-}. Two steps, so a generator failure STOPS make:
#   1. stack-up, the one target that CREATES containers, has the
#      stack-route-access-env prerequisite below, which runs the generator
#      (create-if-missing, never rotate, adopt an existing volume's value) as its own
#      recipe line, so make checks its exit status. A bare `VAR="$(gen)" compose …`
#      would not: the shell ignores the exit status of a substitution inside an
#      assignment prefix, and compose would create containers with an empty password.
#   2. STACK_ENV then passes the value explicitly, because .env is NOT loaded when an
#      --env-file is given (STACK_M2_FLAGS adds one) or when the shell exports the
#      variable, even empty. Its --read is READ ONLY (no docker probe, no write): for
#      stack-up it reads the file step 1 validated a moment earlier; for the targets
#      that create nothing (ps, logs, halt, down, onion, reconcile's exec) an absent
#      key is harmless and must not be minted or adopted just to look. make echoes
#      only the substitution, never the value (the Studio persists this output).
# stack-down/stack-clean strip the key (--remove, which keeps any other line an
# operator keeps in tests/stack/.env) AFTER `down -v` drops the volume, so the next
# stack-up initialises both afresh. Guard: tests/stack/test-gen-route-access-env.sh.
# HEADSCALE=1 wiring (the knob is documented above). The domain is the SAME
# expression stack-certs mints the leaf for, so hs.<domain> is always a name the
# front door's certificate covers. Everything is EMPTY without HEADSCALE=1, so a
# plain bring-up's STACK_ENV and compose argv do not change (each non-empty value
# carries its own leading space and is spliced in with none, the
# STACK_TOR_DOMAINS_FLAGS spelling, so the empty case adds no byte). They sit after
# $(STACK_BRAND_B_PROFILE), not next to the tor profile: the tor guards and the Studio's
# tests anchor on the exact spelling around $(STACK_TOR_PROFILE) and $(STACK_EGRESS_FLAGS). The overlay -f goes on
# build/up/logs/ps only: down/halt/clean reap with `--profile headscale` alone (the
# overlay adds no container or volume of its own, and it names the issuer key file,
# which a down must not require).
STACK_HUGMESH_DOMAIN := $(if $(strip $(DOMAIN)),$(DOMAIN),$(if $(strip $(BRAND)),$(strip $(BRAND)).net,hugmesh.net))
STACK_MESH_TOKEN_DIR := tests/stack/.mesh-token
STACK_HEADSCALE_COMPOSE := tests/stack/compose.headscale.yaml
STACK_HEADSCALE_PROFILE := $(if $(strip $(HEADSCALE)), --profile headscale,)
STACK_HEADSCALE_FLAGS := $(if $(strip $(HEADSCALE)), -f $(STACK_HEADSCALE_COMPOSE),)
STACK_HEADSCALE_ENV := $(if $(strip $(HEADSCALE)), HUGMESH_DOMAIN='$(STACK_HUGMESH_DOMAIN)' HEADSCALE_MESH_ID='$(HEADSCALE_MESH_ID)' HEADSCALE_PUBLIC_DERP='$(HEADSCALE_PUBLIC_DERP)'$(if $(strip $(HEADSCALE_SERVER_URL)), HEADSCALE_SERVER_URL='$(HEADSCALE_SERVER_URL)',),)
# The login server headscale advertises and tokens carry, for the stack-up summary.
STACK_HEADSCALE_LOGIN := $(if $(strip $(HEADSCALE_SERVER_URL)),$(HEADSCALE_SERVER_URL),https://hs.$(STACK_HUGMESH_DOMAIN):$(PUBLIC_HTTPS_PORT))
STACK_HEADSCALE_DEP := $(if $(strip $(HEADSCALE)),stack-mesh-token-key,)
STACK_ROUTE_ACCESS_ENV := ROUTE_ACCESS_DB_PASSWORD="$$(bash tests/stack/gen-route-access-env.sh --read)" 
# The local stack's per-role passwords (hugmesh-generator#857): every Postgres role
# (federation, adminbff, forumbff, ..., casdoor, mastodon, phpbb, akkoma, games) and
# the brokers' SVC_PASSWORD, one key each in the same gitignored tests/stack/.env.
# The compose files read ${KEY:?...} and spell no value, so a missing key stops ANY
# compose command on them with a message naming tests/stack/gen-stack-db-env.sh.
# Same two steps as the route-access key above:
#   1. stack-db-env (a prerequisite of every target that builds, creates, stops or
#      writes to the stack: build, up, halt, down, clean, route-access-reconcile)
#      runs the resolver: create-if-missing, never rotate, and for a volume that
#      already exists ADOPT the value its container was created with (or the
#      pre-#857 literal), so an existing stack keeps working unchanged. Halt/down
#      need it too: compose interpolates the whole file before it applies
#      profiles, so even a teardown needs every key. The READ-ONLY targets
#      (stack-ps, stack-logs, stack-onion) do not run it, as with the route-access
#      key: looking at a stack never mints or adopts a password (see 3).
#   2. STACK_DB_ENV passes each key explicitly (an --env-file disables .env), READ
#      ONLY. A value the operator EXPORTED wins, exactly as it would for compose.
#   3. The READ-ONLY targets run compose with STACK_READ_ENV instead: the same env,
#      except that a DB key neither exported nor in the file is passed as a fixed
#      placeholder (STACK_DB_READ_ENV). `ps`/`logs` interpolate the whole file but
#      create nothing, so the value goes nowhere; it only gets past ${KEY:?}, and
#      looking at a stack works before any ensuring target has run (the operator's
#      state the day #857 lands). Never used by a target that can create, stop or
#      write; the Studio's status/logs reads do the same (stack_db_read_env).
# stack-down/stack-clean strip the keys (--remove) AFTER `down -v` drops the volumes.
# Keys: tests/stack/stack-db-passwords.tsv. Guards: tests/stack/test-gen-stack-db-env.sh,
# tests/scripts/test-compose-no-literal-passwords.sh.
STACK_DB_KEYS := $(shell bash tests/stack/gen-stack-db-env.sh --keys 2>/dev/null)
STACK_DB_ENV  := $(foreach k,$(STACK_DB_KEYS),$(k)="$${$(k):-$$(bash tests/stack/gen-stack-db-env.sh --read $(k))}" )
STACK_DB_READ_PLACEHOLDER := read-only-placeholder-not-a-password
STACK_DB_READ_ENV := $(foreach k,$(STACK_DB_KEYS),$(k)="$${$(k):-$$(bash tests/stack/gen-stack-db-env.sh --read $(k) | grep . || echo $(STACK_DB_READ_PLACEHOLDER))}" )
# My Tube reads YouTube through the Google app members sign in with, unless TUBE_GOOGLE_CLIENT_ID/_SECRET
# name another one. The app id travels only with this stack's own keys (tests/stack/gen-media-keys-env.sh),
# so a Google token is never sealed with the sample key compose.local.yaml spells.
STACK_MEDIA_KEYS := TUBE_GOOGLE_DEK TUBE_GOOGLE_STATE_HMAC_KEY TUBE_MEDIA_KEY OWNCAST_STREAM_KEY OWNCAST_ADMIN_PASSWORD MATRIX_BLOCKS_CLIENT_SECRET MATRIX_REGISTRATION_TOKEN
STACK_MEDIA_ENV := $(foreach k,$(STACK_MEDIA_KEYS),$(k)="$${$(k):-$$(bash tests/stack/gen-media-keys-env.sh --read $(k))}" )TUBE_GOOGLE_CLIENT_ID="$${TUBE_GOOGLE_CLIENT_ID:-$${OAUTH_GOOGLE_CLIENT_ID:-$$(bash tests/stack/gen-media-keys-env.sh --google-app ID)}}" TUBE_GOOGLE_CLIENT_SECRET="$${TUBE_GOOGLE_CLIENT_SECRET:-$${OAUTH_GOOGLE_CLIENT_SECRET:-$$(bash tests/stack/gen-media-keys-env.sh --google-app SECRET)}}" 
STACK_DISCORD_KEYS := DISCORD_BOT_TOKEN DISCORD_BRIDGE_AS_TOKEN DISCORD_BRIDGE_HS_TOKEN DISCORD_BRIDGE_ADMIN_TOKEN
STACK_DISCORD_ENV := $(if $(strip $(DISCORD)),$(foreach k,$(STACK_DISCORD_KEYS),$(k)="$${$(k):-$$(bash tests/stack/gen-discord-bridge-env.sh --read $(k))}" )DISCORD_BRIDGE_BASE_URL="$${DISCORD_BRIDGE_BASE_URL:-http://hugmesh-discord-bridge:8080}" ,)
STACK_ENV := $(STACK_ROUTE_ACCESS_ENV)$(STACK_DB_ENV)$(STACK_MEDIA_ENV)$(STACK_DISCORD_ENV)$(STACK_BRAND_B_ENV)$(STACK_POISONER_ENV)$(STACK_OIDC_ENV)$(STACK_THEME_ENV)$(STACK_TOR_DOMAINS_ENV)$(STACK_HEADSCALE_ENV) \
             STACK_SRC='$(STACK_SRC)' CASDOOR_ISSUER_URI='$(CASDOOR_ISSUER)' \
             PUBLIC_HOST_PORT='$(PUBLIC_HOST_PORT)' \
             PUBLIC_HTTPS_PORT='$(PUBLIC_HTTPS_PORT)' \
             PUBLIC_BIND_ADDR='$(PUBLIC_BIND_ADDR)' \
             $(if $(GAMES_SRC),GAMES_SRC='$(GAMES_SRC)',) \
             HUG_WEB_LOCALES='$(STACK_WEB_LOCALES)' \
             SNAP_WEB_LOCALES='$(STACK_WEB_LOCALES)' \
             MANAGED_ADMIN_BFF_R2DBC_URL='$(MANAGED_ADMIN_BFF_R2DBC_URL)' \
             MANAGED_ADMIN_BFF_LIQUIBASE_URL='$(MANAGED_ADMIN_BFF_LIQUIBASE_URL)' \
             MANAGED_FORUM_BFF_R2DBC_URL='$(MANAGED_FORUM_BFF_R2DBC_URL)' \
             MANAGED_FORUM_BFF_LIQUIBASE_URL='$(MANAGED_FORUM_BFF_LIQUIBASE_URL)' \
             MANAGED_WIKI_BFF_R2DBC_URL='$(MANAGED_WIKI_BFF_R2DBC_URL)' \
             MANAGED_WIKI_BFF_LIQUIBASE_URL='$(MANAGED_WIKI_BFF_LIQUIBASE_URL)'$(STACK_MFA_FLOOR_ENV)$(STACK_MFA_ENV)$(STACK_ANUBIS_ENV)$(STACK_TOR_ENV) \
             EGRESS_VPN_CONF='$(abspath $(EGRESS_VPN_CONF))' \
             WIKI_OFFLINE_HOUR='$(WIKI_OFFLINE_HOUR)' WIKI_OFFLINE_KEEP='$(WIKI_OFFLINE_KEEP)' \
             WIKI_OFFLINE_MAX_BYTES='$(WIKI_OFFLINE_MAX_BYTES)' \
             DOCKER_BUILDKIT=1 COMPOSE_DOCKER_CLI_BUILD=1
# STACK_ENV with the DB keys' read-only spelling (see STACK_DB_READ_ENV above).
STACK_READ_ENV := $(subst $(STACK_DB_ENV),$(STACK_DB_READ_ENV),$(STACK_ENV))
STACK_PROFILE := $(if $(strip $(SOCIAL)),--profile social,)
STACK_TOR_PROFILE := $(if $(strip $(TOR)),--profile tor,)
# Alternative-backend profiles (phpBB / Akkoma). Separate from STACK_PROFILE so
# they stack additively: SOCIAL=1 AKKOMA=1 passes BOTH --profile flags. These
# must be threaded into every compose call that STACK_PROFILE is, or the service
# is invisible to it — a `down` that omits the profile silently leaves the
# containers running, and `ps`/`logs` show nothing.
STACK_ALT_PROFILE := $(if $(strip $(PHPBB)),--profile phpbb,) $(if $(strip $(AKKOMA)),--profile akkoma,)
# Second-brand Casdoor (BRAND_B=1) — tests/stack/compose.brand-b.yaml. Also see
# STACK_BRAND_B_ENV above: the same knob threads the multi-issuer registry.
STACK_BRAND_B_PROFILE := $(if $(strip $(BRAND_B)),--profile brandb,) $(if $(strip $(TTS)),--profile edge-ai-tts,) $(if $(strip $(POISONER)),--profile media-poisoner,)
# Games WASM asset tier (compose.games.yaml). GAMES=1 -> `--profile games`.
# Builds from the SIBLING ../hugmesh-games clone (GAMES_SRC overrides) — NOT
# cloned by stack-clone. Threaded everywhere STACK_PROFILE is (see the
# STACK_ALT_PROFILE note above for why a missed `down` strands containers).
# DISCORD=1 adds the Discord bridge (needs SOCIAL=1 and a bot token: DISCORD_BOT_TOKEN_FILE=<path>). The stack makes
# the bridge's other keys and registers it with tuwunel (compose.discord.yaml), unless DISCORD_BRIDGE_AS_TOKEN is
# set already: then the bridge was registered by hand and its values are used as they are.
STACK_DISCORD_FLAGS := $(if $(strip $(DISCORD)),$(if $(strip $(DISCORD_BRIDGE_AS_TOKEN)),,-f tests/stack/compose.discord.yaml) --profile discord,)
STACK_WIKI_OFFLINE_PROFILE := $(if $(filter-out 0,$(strip $(WIKI_OFFLINE))),--profile wiki-offline,)
STACK_GAMES_PROFILE := $(if $(strip $(GAMES)),--profile games,) $(STACK_DISCORD_FLAGS) $(STACK_WIKI_OFFLINE_PROFILE)
# Per-domain OWN Casdoor (issue #47): the Studio writes the (gitignored)
# $(STACK_OWN_CASDOOR_COMPOSE) overlay — one Casdoor (+ postgres) per Domains-table
# row whose sign-in says 'own', mirroring the proven compose.brand-b.yaml wiring on
# host ports 8001+ — and threads OWN_CASDOOR=1 plus the multi-issuer APP_TENANCY_*
# registry env (studio core/own_casdoor.py + core/local_stack_node.py). The -f is
# wildcard-gated (the .theme.css persistence rule: a terminal `make stack-up` keeps
# honouring what the Studio wrote; absent on every untouched checkout), and every
# generated service sits behind the `own-casdoor` profile, so a stale overlay with
# OWN_CASDOOR unset changes nothing. Down/halt/clean carry the -f + profile via
# $(STACK_OWN_CASDOOR_DOWN_FLAGS) (the reap rule — the profile is listed there
# unconditionally like every other profile; --profile with no matching service is
# harmless).
STACK_OWN_CASDOOR_COMPOSE := tests/stack/.compose.own-domains.yaml
STACK_OWN_CASDOOR_FLAGS := $(if $(wildcard $(STACK_OWN_CASDOOR_COMPOSE)),-f $(STACK_OWN_CASDOOR_COMPOSE),) $(if $(strip $(OWN_CASDOOR)),--profile own-casdoor,)
STACK_OWN_CASDOOR_DOWN_FLAGS := $(if $(wildcard $(STACK_OWN_CASDOOR_COMPOSE)),-f $(STACK_OWN_CASDOOR_COMPOSE),) --profile own-casdoor
# Egress-VPN overlay: a conditional -f (NOT just a profile) because the overlay also
# sets network_mode: service:hugmesh-egress-vpn on mastodon-sidekiq, which must not
# be in the model at all unless EGRESS_VPN=1. The down targets pass the -f + profile
# UNCONDITIONALLY (same reap rule as the alt profiles above).
# Resource-limit overlay (CPU / memory ceilings for the whole local stack).
# GENERATED by the Studio (hugmesh_studio/core/stack_limits.py) on every bring-up
# from the operator's "Resource limits" setting, and DELETED again when limits are
# turned off. Included through $(wildcard) exactly like the own-casdoor overlay, for
# the same reason: a terminal `make stack-up` must honour a setting the operator made
# in the GUI, and with no file present the compose invocation is byte-identical to
# what it was before the feature existed. Dot-prefixed and gitignored — never commit
# a machine-specific core count.
STACK_LIMITS_COMPOSE := tests/stack/.compose.limits.yaml
STACK_LIMITS_FLAGS := $(if $(wildcard $(STACK_LIMITS_COMPOSE)),-f $(STACK_LIMITS_COMPOSE),)
# The page editors' GitHub connection (hugmesh-generator#1609): GENERATED by the Studio
# (hugmesh_studio/core/page_editors.py) on every bring-up from the operator's page editors
# setting, and DELETED when it is off. It turns the admin console's page and app settings
# editors on (pull requests to the operator's repositories) and mounts the operator's own
# token file as a compose secret; no token is ever in it. Included through $(wildcard) like
# the limits overlay, so with no file the compose invocation is byte-identical. Gitignored.
STACK_PAGE_EDITORS_COMPOSE := tests/stack/.compose.page-editors.yaml
STACK_PAGE_EDITORS_FLAGS := $(if $(wildcard $(STACK_PAGE_EDITORS_COMPOSE)),-f $(STACK_PAGE_EDITORS_COMPOSE),)
# A domain's own look, served by Host at the HTTPS front door. The Studio writes
# tests/stack/.looks/ (gitignored: per-domain hug-theme.css folders, a by-host/
# folder per domain with its own look, and the extra `make view` rows) when it
# starts a mesh with added domains, and removes it when there are none (studio
# core/look_serving.py). While by-host/ exists the committed overlay mounts that
# folder read-only into hugmesh-https-front, whose tls-front/default.conf answers
# the stylesheet from by-host/<Host>/ (looked up per request, so no reload). Gated on the FILE, never on a
# bare mount in compose.local.yaml: Docker creates a missing bind-mount folder as
# root, which the Studio could then never write again. Absent on every untouched
# checkout, so the compose invocation stays byte-identical there.
STACK_LOOKS_GATE := tests/stack/.looks/by-host
STACK_LOOKS_COMPOSE := tests/stack/compose.looks.yaml
STACK_LOOKS_FLAGS := $(if $(wildcard $(STACK_LOOKS_GATE)),-f $(STACK_LOOKS_COMPOSE),)

STACK_EGRESS_COMPOSE := tests/stack/compose.egress-vpn.yaml
# ANUBIS=1 also puts the HTTPS front door behind the gate (compose.anubis-front.yaml): the cluster
# design is public ingress -> Anubis -> fe-gateway, and without this the TLS door (what a Cloudflare
# tunnel points at) stayed ungated even with ANUBIS=1.
STACK_ANUBIS_FRONT_COMPOSE := tests/stack/compose.anubis-front.yaml
STACK_ANUBIS_FRONT_FLAGS := $(if $(strip $(ANUBIS)),-f $(STACK_ANUBIS_FRONT_COMPOSE),)
STACK_EGRESS_FLAGS := $(if $(strip $(EGRESS_VPN)),-f $(STACK_EGRESS_COMPOSE) --profile egress-vpn,) $(if $(strip $(ANUBIS)),--profile anubis,) $(STACK_ANUBIS_FRONT_FLAGS)
COMPOSE_CMD   ?= docker compose
# ── private-maven cold-build wiring (see tests/stack/m2-bootstrap.sh) ──
# The Java services (every *-bff-api, federation-api, hugmesh-api and the gateway
# trio; tests/stack/compose.m2-local.yaml lists them) resolve org-PRIVATE
# net.hugmesh:* maven artifacts at image-build time. `make
# stack-m2-bootstrap` builds those artifacts FROM SOURCE into a persistent
# cache and serves them from a local registry container, writing
# $(STACK_M2_ENV) (gitignored). Whenever that env file exists, every
# build-capable stack call auto-includes the committed override
# $(STACK_M2_COMPOSE), threading CI_API_V4_URL/GITLAB_GROUP_ID as build args.
# Without it, builds still work IF the images/artifacts are already local.
# The registry container name m2-bootstrap.sh creates (its own REGISTRY_NAME
# default). Declared here so `stack-clean` can remove it.
M2_REGISTRY_NAME ?= hugmesh-m2-registry
STACK_M2_ENV     := tests/stack/.m2-registry.env
STACK_M2_COMPOSE := tests/stack/compose.m2-local.yaml
# JAVA_LIBS: where the Java services get net.hugmesh:* libraries at image-build time
# (operator decision 27, hugmesh-generator#347).
#   packages (DEFAULT) - from the published GitHub Packages, with PACKAGES_READ_TOKEN
#   source             - built from source into the local registry (make stack-m2-bootstrap)
JAVA_LIBS        ?= packages
STACK_PACKAGES_COMPOSE := tests/stack/compose.packages.yaml
STACK_M2_FLAGS    = $(if $(wildcard $(STACK_M2_ENV)),--env-file $(STACK_M2_ENV) -f $(STACK_M2_COMPOSE),)
# packages (the default) never uses the local registry: the packages override replaces the flags
ifneq ($(JAVA_LIBS),source)
STACK_M2_FLAGS    = $(if $(filter packages,$(JAVA_LIBS)),-f $(STACK_PACKAGES_COMPOSE),)
endif

.PHONY: stack-java-libs-check
stack-java-libs-check: ## refuse a bad JAVA_LIBS, and (packages) a missing PACKAGES_READ_TOKEN, before any image builds
	@case '$(JAVA_LIBS)' in \
	  source) exit 0 ;; \
	  packages) \
	    if [ -z "$${PACKAGES_READ_TOKEN:-}" ]; then \
	      echo "stack-java-libs-check: JAVA_LIBS=packages (the default) needs PACKAGES_READ_TOKEN, a classic read:packages token, in the environment." >&2; \
	      echo "  Export it, or build the libraries from source instead:  make <target> JAVA_LIBS=source  (after: make stack-m2-bootstrap)" >&2; \
	      exit 1; \
	    fi ;; \
	  *) echo "stack-java-libs-check: JAVA_LIBS must be 'packages' or 'source', got '$(JAVA_LIBS)'" >&2; exit 1 ;; \
	esac

# stack-m2-check — the env file records the registry container's BRIDGE IP, which
# docker reassigns whenever the daemon restarts or the container is recreated. The
# file has always SAID so in a comment ("Re-run 'make stack-m2-bootstrap' if docker
# restarted"), but nothing enforced it: stack-up/stack-build happily fed a stale IP
# to every Maven build, which then failed deep inside a Dockerfile with
#   Could not transfer artifact ... Connect to <old-ip>:8080 failed: Connection refused
# — a message that names Maven, not the registry, and sends you hunting the wrong
# thing. (2026-08-05: the daemon restart SIGKILLed the registry (exit 137); the file
# still pointed at .3 while the restarted container came back on .4.)
# This target re-derives the truth and SELF-HEALS by re-running the bootstrap, which
# is idempotent and skips every already-cached artifact (seconds, not a rebuild).
.PHONY: stack-m2-check
# #1034: STACK_BIND_ADDR other than loopback is refused while any Casdoor (the central :8000, the Studio's
# per-domain :8001+, brand-b's :8001) still accepts the factory admin login. A no-op for the default bind.
.PHONY: stack-lan-bind-check
stack-lan-bind-check: ## refuse a non-loopback STACK_BIND_ADDR while a Casdoor still has the factory admin (stack-up runs it first)
	@bash tests/stack/lan-bind-preflight.sh

stack-m2-check: ## verify the private maven registry container is live and self-heal it
	@[ '$(JAVA_LIBS)' = source ] || exit 0
	@[ -f $(STACK_M2_ENV) ] || exit 0
	@live=$$(docker inspect -f '{{.State.Running}}' $(M2_REGISTRY_NAME) 2>/dev/null || echo false); \
	 ip=$$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' $(M2_REGISTRY_NAME) 2>/dev/null || true); \
	 want=$$(sed -n 's|^CI_API_V4_URL=http://\([^:]*\):.*|\1|p' $(STACK_M2_ENV)); \
	 if [ "$$live" != "true" ] || [ -z "$$ip" ] || [ "$$ip" != "$$want" ]; then \
	   echo "==> m2 registry stale (running=$$live ip=$${ip:-none} env=$${want:-none}) — re-running stack-m2-bootstrap"; \
	   $(MAKE) --no-print-directory stack-m2-bootstrap; \
	 elif pinmiss=$$(M2_CHECK_PINS=1 bash tests/stack/m2-bootstrap.sh 2>&1); [ $$? -ne 0 ]; then \
	   echo "==> m2 cache is missing pinned artifact(s) (a PINS bump?) — re-running stack-m2-bootstrap"; \
	   printf '%s\n' "$$pinmiss" | sed 's/^/    /'; \
	   $(MAKE) --no-print-directory stack-m2-bootstrap; \
	 fi

# When SOCIAL=1, the included compose.real.yaml mastodon services need an
# env_file (tests/stack/.mastodon.env). Ensure it exists before any social
# compose call so the profile renders/runs (NOT needed for the core stack).
STACK_SOCIAL_DEP := $(if $(strip $(SOCIAL)),stack-mastodon-env,)

# GAMES=1 builds from a hugmesh-games clone that stack-clone does NOT make: the sibling
# ../hugmesh-games next to this checkout, or GAMES_SRC. Say so BEFORE the images build, not as a
# `unable to prepare context` an hour in (a worktree has no sibling, so it always hit this).
# BUILD_NETWORK=host: build every image on the host network (the docker bridge's MTU/DNS trap drops
# name lookups inside builds). Compose only has a per-service build.network, so
# tests/stack/gen-build-network.sh writes the gitignored overlay for exactly this run's file list.
STACK_BUILD_NET_FLAGS := $(if $(strip $(BUILD_NETWORK)),-f tests/stack/.compose.build-network.yaml,)
STACK_BUILD_NET_GEN = $(if $(strip $(BUILD_NETWORK)),BUILD_NETWORK='$(BUILD_NETWORK)' bash tests/stack/gen-build-network.sh tests/stack/.compose.build-network.yaml -f $(STACK_COMPOSE) $(STACK_M2_FLAGS) $(STACK_HEADSCALE_FLAGS) $(STACK_OWN_CASDOOR_FLAGS) $(STACK_PAGE_EDITORS_FLAGS) $(STACK_LIMITS_FLAGS) $(STACK_LOOKS_FLAGS) $(STACK_EGRESS_FLAGS)$(STACK_TOR_DOMAINS_FLAGS),@:)
STACK_GAMES_DEP := $(if $(strip $(GAMES)),stack-games-src-check,)
.PHONY: stack-games-src-check
stack-games-src-check: ## refuse GAMES=1 early when no hugmesh-games checkout exists (sibling or GAMES_SRC); stack-up runs it first
	@src='$(if $(GAMES_SRC),$(GAMES_SRC),$(abspath $(CURDIR)/../hugmesh-games))'; \
	for d in games-ui backend docker; do \
	  [ -d "$$src/$$d" ] || { echo "stack-up GAMES=1: no games checkout at $$src (missing $$d/)." >&2; \
	    echo "  clone hugmesh/hugmesh-games there, or point GAMES_SRC at an existing checkout (read-only use is fine):" >&2; \
	    echo "  make stack-up GAMES=1 GAMES_SRC=\$$HOME/Github/hugmesh-games" >&2; exit 2; }; \
	done; \
	echo "==> games source: $$src"

stack-clone: ## clone/update all hugmesh repos into ./.stack-src (idempotent; STACK_NO_CLONE=1 skips)
	@if [ -n "$(STACK_NO_CLONE)" ]; then \
	  echo "==> stack-clone: SKIPPED (STACK_NO_CLONE=1) — building from $(STACK_SRC) as-is"; \
	else \
	  STACK_SRC='$(STACK_SRC)' GIT_BASE='$(GIT_BASE)' GIT_REF='$(GIT_REF)' \
	    bash scripts/clone-all-repos.sh; \
	fi

# Guarantee tests/stack/.mastodon.env exists with non-empty dev secrets (only the
# SOCIAL=1 path needs it). tuwunel needs no first-run step: it is configured
# entirely declaratively via TUWUNEL_* env on its service (compose.real.yaml),
# same as tests/stack/up-real.sh; for Mastodon's db:prepare too, use
# tests/stack/up-real.sh instead — see docs/LOCAL-STACK.md.
#
# ALTERNATE_DOMAINS=mastodon-web:3000 is REQUIRED, not cosmetic: Mastodon's
# config/initializers/1_hosts.rb builds Rails' config.hosts from LOCAL_DOMAIN +
# WEB_DOMAIN + ALTERNATE_DOMAINS, and ActionDispatch::HostAuthorization 403s any
# request whose Host header isn't in that list. Spring Cloud Gateway's default
# HTTP client REWRITES the Host header to the proxied target's authority
# (mastodon-web:3000 — the be-gateway route to mastodon-web in
# gateway-routes/be/application-routes.yml), not the original client Host. Without
# this, LOCAL_DOMAIN=localhost alone never matches "mastodon-web:3000", so Rails
# blocks every be-gateway-proxied request with "Blocked hosts: mastodon-web:3000"
# — a 403 for EVERY role (mod/admin/user alike), independent of any Casdoor
# role/route-access decision. Reproduced + fixed live against the running compose
# stack (docker logs hugmesh-local-mastodon-web-1 showed the exact
# HostAuthorization block on every /api/v1/**, /api/v2/**, /oauth/** call proxied
# through the be-gateway).
# Delegated to tests/stack/gen-mastodon-env.sh (shared with up-real.sh) so a
# FRESH checkout gets a COMPLETE env: the old inline recipe only ran when the
# file was absent and never wrote ACTIVE_RECORD_ENCRYPTION_* (Mastodon v4.3 /
# Rails 7.1 refuses to boot without them) or EMAIL_DOMAIN_ALLOWLIST (required
# by seed-e2e.sh's @e2e.local personas). The script also self-heals an
# existing file: only missing/empty keys are generated, nothing is clobbered.
stack-mastodon-env: ## generate or self-heal the Mastodon env file (idempotent; never clobbers set keys)
	@bash tests/stack/gen-mastodon-env.sh

stack-m2-bootstrap: ## COLD-BUILD prereq: build the private net.hugmesh maven artifacts FROM SOURCE + serve them from a local registry container
	bash tests/stack/m2-bootstrap.sh

# Idempotent: mints only when the leaf is absent, so an existing CA (one the
# operator may have imported into a browser trust store) is never silently
# rotated out from under them. ENV=prod with DOMAIN set also puts the real
# domain in the SANs; localhost/127.0.0.1 are ALWAYS included (gen-certs.sh).
# The host names the sample domains answer on (studio look_serving.SAMPLE_DOMAINS; a test
# pins the two lists together). A leaf minted before they existed lacks them: stack-certs
# re-issues it under the SAME CA (what a browser was told to trust does not change).
STACK_CERT_SAN_HOSTS := acme.localhost example.localhost
stack-phpbb-config: stack-db-env stack-clone ## render the phpBB install config with the generated DB password (PHPBB=1; no-op otherwise)
	@if [ -n '$(strip $(PHPBB))' ]; then \
	  bash tests/stack/phpbb-install-config.sh '$(STACK_SRC)/hugmesh-forum-api/docker/install-config.compose.yml' tests/stack/.phpbb-install.yml "$$(bash tests/stack/gen-stack-db-env.sh --read PHPBB_DB_PASSWORD)"; \
	fi

stack-certs: ## mint the per-machine TLS CA + leaf for the https front door (idempotent; rm -rf tests/stack/.tls-front to re-mint)
	@if [ ! -f '$(STACK_TLS_DIR)/server.crt' ]; then \
	  SNAP_DOMAIN='$(if $(strip $(DOMAIN)),$(DOMAIN),hugmesh.net)' \
	    bash tests/stack/gen-certs.sh '$(STACK_TLS_DIR)'; \
	else \
	  miss=""; san="$$(openssl x509 -in '$(STACK_TLS_DIR)/server.crt' -noout -ext subjectAltName 2>/dev/null || true)"; \
	  for h in $(STACK_CERT_SAN_HOSTS); do printf '%s' "$$san" | grep -q "DNS:$$h" || miss="$$miss $$h"; done; \
	  if [ -n "$$miss" ] && [ -f '$(STACK_TLS_DIR)/ca.key' ] && [ -f '$(STACK_TLS_DIR)/ca.crt' ]; then \
	    echo "==> stack-certs: the leaf in $(STACK_TLS_DIR) lacks$$miss - re-issuing it under the same CA (trust unchanged)"; \
	    LEAF_ONLY=1 SNAP_DOMAIN='$(if $(strip $(DOMAIN)),$(DOMAIN),hugmesh.net)' \
	      bash tests/stack/gen-certs.sh '$(STACK_TLS_DIR)'; \
	  else \
	    echo "==> stack-certs: $(STACK_TLS_DIR)/server.crt present - keeping it (rm -rf $(STACK_TLS_DIR) to re-mint)"; \
	  fi; \
	fi

.PHONY: stack-mesh-token-key
# The local mesh's HugMesh-token ISSUER key (docs/HUGMESH-TOKEN.md "Trust"): an
# ECDSA P-384 OpenSSH key in tests/stack/.mesh-token/issuer, gitignored, 0600, mounted
# read-only into admin-bff ONLY (tests/stack/compose.headscale.yaml). The stack-certs
# shape: minted once, kept after that, so the fingerprint the trays were told to
# trust stays the same across stack-down (down -v drops volumes, never this file);
# `rm -rf tests/stack/.mesh-token` rotates it. Prints the fingerprint and nothing
# else about the key. ssh-keygen runs ONLY when the file is absent, with stdin
# closed: an existing file would make it ask "Overwrite (y/n)?" and hang.
stack-mesh-token-key: ## mint the local mesh's HugMesh-token issuer key (ECDSA P-384, idempotent; prints only its SHA256 fingerprint)
	@d='$(STACK_MESH_TOKEN_DIR)'; k="$$d/issuer"; \
	if [ -d "$$k" ]; then \
	  echo "stack-mesh-token-key: $$k is a DIRECTORY (Docker creates one for a bind mount whose file is missing); remove it and re-run" >&2; exit 1; \
	fi; \
	if [ ! -f "$$k" ]; then \
	  command -v ssh-keygen >/dev/null 2>&1 || { echo "stack-mesh-token-key: ssh-keygen not found (install openssh-client)" >&2; exit 1; }; \
	  mkdir -p "$$d" && chmod 0700 "$$d" || exit 1; \
	  ( umask 077 && ssh-keygen -q -t ecdsa -b 384 -N '' -C '' -f "$$k" </dev/null >/dev/null ) || { echo "stack-mesh-token-key: ssh-keygen failed" >&2; exit 1; }; \
	  echo "==> stack-mesh-token-key: minted $$k"; \
	fi; \
	chmod 0600 "$$k" || exit 1; \
	fp="$$(ssh-keygen -lf "$$k" </dev/null 2>/dev/null | awk '{print $$2}')"; \
	case "$$fp" in SHA256:?*) ;; *) echo "stack-mesh-token-key: $$k is not a readable ssh key" >&2; exit 1 ;; esac; \
	echo "==> mesh-token issuer fingerprint: $$fp"

.PHONY: stack-route-access-env
# Ensure tests/stack/.env holds ROUTE_ACCESS_DB_PASSWORD (see STACK_ROUTE_ACCESS_ENV).
# A prerequisite of stack-up, the target that creates containers: its exit status is
# what stops compose from creating them with an empty route-access-db password.
stack-route-access-env: ## ensure tests/stack/.env holds ROUTE_ACCESS_DB_PASSWORD (create-if-missing; stack-up runs it first)
	@bash tests/stack/gen-route-access-env.sh

.PHONY: stack-db-env
# Ensure tests/stack/.env holds every local-stack DB password (see STACK_DB_ENV).
# Its exit status stops make before compose runs: docker that cannot say whether a
# volume exists writes nothing and fails, rather than mint a value that would lock
# that volume out.
stack-db-env: ## ensure tests/stack/.env holds the local stack's per-role DB passwords (create-if-missing, adopts existing volumes)
	@bash tests/stack/gen-stack-db-env.sh

.PHONY: stack-media-env
stack-discord-env: ## DISCORD=1: check the bot token and make the Discord bridge's own keys (create-if-missing)
	$(if $(strip $(DISCORD)),@SOCIAL='$(SOCIAL)' bash tests/stack/gen-discord-bridge-env.sh,@:)
.PHONY: stack-discord-env

stack-media-env: ## ensure tests/stack/.env holds this stack's own keys for My Tube and the streaming server (create-if-missing; stack-up runs it first)
	@bash tests/stack/gen-media-keys-env.sh

# ── who OWNS the compose project (2026-11-12) ──
# compose.local.yaml pins `name: hugmesh-local`, so every clone or worktree of this
# repo drives the SAME containers and volumes, while the credentials those volumes
# were seeded with live per tree (.e2e-credentials, tests/stack/.env). A second
# clone's stack-up + stack-seed left the operator's checkout unable to seed Matrix,
# and the only button left was a full clean. tests/stack/stack-owner.sh refuses a
# tree that is not the one the project's containers (or, after stack-halt, its
# recorded owner) came from, and refuses HUGMESH_AGENT=1 on hugmesh-local outright;
# STACK_ADOPT_FOREIGN=1 overrides (read its header). It is the
# FIRST prerequisite of every target that creates, seeds or removes the project's
# data, so it runs before stack-route-access-env / stack-db-env write .env.
# Guard: tests/stack/test-stack-owner.sh.
STACK_OWNER := bash tests/stack/stack-owner.sh
.PHONY: stack-owner-check stack-db-verify
stack-owner-check: ## refuse to drive the local stack from a tree that does not own it (names the owner)
	@$(STACK_OWNER) check '$(MAKECMDGOALS)'

# Every DB password in tests/stack/.env must be what the project's EXISTING data
# holds (gen-stack-db-env.sh --verify: a running Postgres is asked over TCP, a
# stopped container's env or a volume's age is compared otherwise). Fails before
# compose runs, naming the key and the owning tree, never a value — instead of a
# service crash-looping on "password authentication failed".
stack-db-verify: stack-db-env ## check every tests/stack/.env DB password against the project's existing data
	@bash tests/stack/gen-stack-db-env.sh --verify

stack-build: stack-java-libs-check stack-owner-check stack-db-env stack-clone stack-certs stack-phpbb-config stack-m2-check $(STACK_SOCIAL_DEP) $(STACK_HEADSCALE_DEP) ## build every service from its cloned repo (no run)
	$(STACK_BUILD_NET_GEN)
	$(STACK_ENV) $(COMPOSE_CMD) -f $(STACK_COMPOSE) $(STACK_M2_FLAGS) $(STACK_PROFILE) $(STACK_ALT_PROFILE) $(STACK_TOR_PROFILE) $(STACK_GAMES_PROFILE) $(STACK_BRAND_B_PROFILE)$(STACK_HEADSCALE_PROFILE)$(STACK_HEADSCALE_FLAGS) $(STACK_OWN_CASDOOR_FLAGS) $(STACK_BUILD_NET_FLAGS) $(STACK_PAGE_EDITORS_FLAGS) $(STACK_LIMITS_FLAGS) $(STACK_LOOKS_FLAGS) $(STACK_EGRESS_FLAGS) build

# stack-up's LAST step reconciles gateway_route_access (the line right after
# `up -d`, see stack-route-access-reconcile below): the volume's initdb seeds the
# table ONCE, so an existing stack never saw a route row added since — 2026-10-29:
# 1 of 8 fe /games rows present, every games member 403 until a hand re-apply.
# The reconcile fails the target loudly on a SQL error and prints counts only.
# POSTGRES_HOST= ROUTE_ACCESS_CONTAINER= pin it to THIS stack's compose service:
# the script honours both as target overrides (for its guard and CI), and a
# POSTGRES_HOST the operator exported for a seed replay (docs/MFA-ROLLOUT.md)
# would otherwise send the seed to that server and leave this table stale.
# stack-halt -> stack-up is the resume path, so this covers it (and the Studio,
# which shells out to `make stack-up`). Guard: tests/stack/test-route-access-reconcile.sh.
stack-up: stack-owner-check stack-lan-bind-check stack-route-access-env stack-db-env stack-db-verify stack-media-env stack-discord-env stack-clone stack-certs stack-phpbb-config stack-m2-check $(STACK_GAMES_DEP) $(STACK_SOCIAL_DEP) $(STACK_HEADSCALE_DEP) ## clone -> build -> run the FULL stack (ENV=test|prod; SOCIAL=1 adds matrix/mastodon)
	@echo "==> Local stack: ENV=$(ENV), issuer=$(CASDOOR_ISSUER), host port=$(PUBLIC_HOST_PORT), social=$(if $(strip $(SOCIAL)),on,off)$(if $(strip $(MFA)), mfa=ON(explicit),)$(if $(strip $(MFA_FLOOR)), mfa-floor=ON,)$(if $(wildcard $(STACK_M2_ENV)), m2-registry=on,)"
	$(STACK_BUILD_NET_GEN)
	$(STACK_ENV) $(COMPOSE_CMD) -f $(STACK_COMPOSE) $(STACK_M2_FLAGS) $(STACK_PROFILE) $(STACK_ALT_PROFILE) $(STACK_TOR_PROFILE) $(STACK_GAMES_PROFILE) $(STACK_BRAND_B_PROFILE)$(STACK_HEADSCALE_PROFILE)$(STACK_HEADSCALE_FLAGS) $(STACK_OWN_CASDOOR_FLAGS) $(STACK_BUILD_NET_FLAGS) $(STACK_PAGE_EDITORS_FLAGS) $(STACK_LIMITS_FLAGS) $(STACK_LOOKS_FLAGS) $(STACK_EGRESS_FLAGS) build
	$(STACK_ENV) $(COMPOSE_CMD) -f $(STACK_COMPOSE) $(STACK_M2_FLAGS) $(STACK_PROFILE) $(STACK_ALT_PROFILE) $(STACK_TOR_PROFILE)$(STACK_TOR_DOMAINS_FLAGS) $(STACK_GAMES_PROFILE) $(STACK_BRAND_B_PROFILE)$(STACK_HEADSCALE_PROFILE)$(STACK_HEADSCALE_FLAGS) $(STACK_OWN_CASDOOR_FLAGS) $(STACK_BUILD_NET_FLAGS) $(STACK_PAGE_EDITORS_FLAGS) $(STACK_LIMITS_FLAGS) $(STACK_LOOKS_FLAGS) $(STACK_EGRESS_FLAGS) up -d
	@$(STACK_OWNER) record
	$(STACK_ENV) POSTGRES_HOST= ROUTE_ACCESS_CONTAINER= COMPOSE_CMD='$(COMPOSE_CMD)' STACK_COMPOSE='$(STACK_COMPOSE)' bash tests/stack/route-access-reconcile.sh
	@echo "==> Up. Front door: http://localhost:$(PUBLIC_HOST_PORT)  |  https://localhost:$(PUBLIC_HTTPS_PORT)  | Casdoor: http://localhost:8000"
	@echo "    (Casdoor, tuwunel and Mastodon listen on $${STACK_BIND_ADDR:-127.0.0.1} only; Casdoor's admin password is CASDOOR_ADMIN_PASSWORD in tests/stack/.env once make stack-seed has run)"
	@echo "    (https uses the per-machine CA $(STACK_TLS_DIR)/ca.crt - import it to trust, or accept the browser warning)"
	@echo "    Logs: make stack-logs   Down: make stack-down"
	$(if $(strip $(HEADSCALE)),@echo "    Tailnet control server (HEADSCALE=1): $(STACK_HEADSCALE_LOGIN)  |  token issuer fingerprint: make stack-mesh-token-key$(if $(strip $(TOR)),  |  over Tor: make stack-onion,)",)

# The post-seed registration note, chosen at PARSE time by
# SEED_COMPLETE_REGISTRATION (a command-line assignment and an environment
# export both reach make's variable space, so either spelling flips it). The
# old block printed the "Re-run with SEED_COMPLETE_REGISTRATION=1" hint
# UNCONDITIONALLY — a static @echo, not a report — so a run where the flag WAS
# set (and leg 1c had just run, or just failed loudly) still ended by implying
# the flag had not been passed. reference: the 2026-08-27 recreated-stack
# incident, where that hint sent the diagnosis toward "make does not forward
# the variable" (it does — leg 1c running at all proves it).
# `make -n stack-seed [SEED_COMPLETE_REGISTRATION=1]` shows only the live
# variant, which is how tests/scripts/test-seed-password-reconcile.sh pins this
# without running a stack.
ifeq ($(SEED_COMPLETE_REGISTRATION),1)
define STACK_SEED_STAGE2_NOTE
@echo "    Registration STAGE 2 ran in this seed (SEED_COMPLETE_REGISTRATION=1): the personas are"
@echo "    onboarded — minus the deliberately-gated set (e2e-pending, rbac-pending-gmail-com,"
@echo "    e2e-banned, plus every email-shaped invite fixture; the seed log's 'left gated on"
@echo "    purpose' count is the exact tally) — and mesh-operator can navigate every app."
@echo "    Verify by outcome, not by this banner:"
@echo "    GET /bff/session must report registrationComplete=true for an onboarded persona."
endef
else
define STACK_SEED_STAGE2_NOTE
@echo "    NOTE: this seeds registration STAGE 1 (the Casdoor identity) only. Until stage 2"
@echo "    (POST /bff/register/complete) runs, GET /bff/session reports registrationComplete=false,"
@echo "    the gateway grants only a bare ROLE_USER, and every service route 403s — you can sign in"
@echo "    but not navigate. Re-run with SEED_COMPLETE_REGISTRATION=1 to onboard the personas too"
@echo "    (the Studio's local-mesh bring-up passes it; the e2e suite deliberately does not)."
endef
endif

stack-seed: stack-owner-check ## seed Casdoor identity (org+roles+app-user-bff+personas) for real SSO login; SOCIAL=1 also seeds Matrix/Mastodon
	@echo "==> Seeding the running stack (Casdoor$(if $(strip $(SOCIAL)), + social,) tier)"
	$(if $(strip $(SOCIAL)),,SEED_CASDOOR_ONLY=1 )$(if $(strip $(BRAND_B)),CASDOOR_BRAND_B_URL='$(BRANDB_CASDOOR)' )bash tests/stack/seed-e2e.sh
	@echo "==> Seeded. Real SSO web login: open http://localhost:$(PUBLIC_HOST_PORT)/login and sign in with an e2e persona (e.g. e2e-admin); the shared password is in .e2e-credentials at the repo root (minted NEW by every stack-seed; E2E_PASSWORD_KEEP=1 keeps the previous one) (not printed here: this output is persisted by the Studio run log)."
	$(STACK_SEED_STAGE2_NOTE)

stack-halt: stack-owner-check stack-db-env  ## stop the local stack but KEEP its data (identity, rooms, accounts, DBs)
	# The NON-DESTRUCTIVE stop. `stack-down` below passes -v, which drops every
	# named volume — Casdoor identity, Matrix rooms, Mastodon accounts, the phpBB
	# board and all the BFF databases. That is the right default for a throwaway
	# test lane, but it is NOT what an operator means by "stop my mesh": the
	# Studio's Stop button called stack-down and silently wiped the operator's
	# whole mesh, so restarting left them unable to log in, post, or open the
	# forum until a full re-seed. Containers and images still go; only the data
	# survives, so `make stack-up` brings the same mesh back.
	$(STACK_ENV) $(COMPOSE_CMD) -f $(STACK_COMPOSE) -f $(STACK_EGRESS_COMPOSE) --profile social --profile discord --profile tor --profile anubis --profile phpbb --profile akkoma --profile games --profile wiki-offline --profile brandb --profile edge-ai-tts --profile media-poisoner --profile egress-vpn --profile headscale $(STACK_OWN_CASDOOR_DOWN_FLAGS) down
	@bash tests/stack/stack-strays.sh --list

stack-down: stack-owner-check stack-db-env  ## stop the local stack and DROP ITS VOLUMES (destroys identity/rooms/accounts — use stack-halt to keep them)
	# Every profile is listed UNCONDITIONALLY (not via the PHPBB=1/AKKOMA=1
	# knobs): `down` must reap containers started by an EARLIER `up` whose knobs
	# this invocation does not repeat, or `make stack-down` leaves the phpbb/
	# akkoma containers and volumes orphaned while reporting success.
	$(STACK_ENV) $(COMPOSE_CMD) -f $(STACK_COMPOSE) -f $(STACK_EGRESS_COMPOSE) -f $(STACK_TOR_DOMAINS_COMPOSE) --profile social --profile discord --profile tor --profile anubis --profile phpbb --profile akkoma --profile games --profile wiki-offline --profile brandb --profile edge-ai-tts --profile media-poisoner --profile egress-vpn --profile headscale $(STACK_OWN_CASDOOR_DOWN_FLAGS) down -v
	@$(STACK_OWNER) forget
	@bash tests/stack/stack-strays.sh --list
	bash tests/stack/gen-route-access-env.sh --remove
	bash tests/stack/gen-stack-db-env.sh --remove

# stack-down PLUS the disk: the ~28 images this stack BUILT (`--rmi local` — only
# images with no registry name, i.e. ours; never the pulled postgres/cassandra/
# mastodon bases other projects may share), any orphaned containers, and the
# private-maven registry container + its cache. Scoped to THIS compose project on
# purpose: no `docker system prune`, so nothing outside the local mesh is touched.
# The m2 cache is a rebuildable artifact (`make stack-m2-bootstrap` re-creates it
# from source), which is why it goes with the images rather than surviving.
# STACK_CLEAN_KEEP_M2=1 keeps the registry container and its env file: the
# container is ONE per host (m2-bootstrap.sh's fixed name), so a clean of a SECOND
# mesh's compose project (the Studio's node-image lane runs hugmesh-img-<id> from
# its own worktree, core/images_mesh.py) must not remove the registry the
# checkout's hugmesh-local builds from. LocalStackNode.clean passes it for any
# project other than the checkout's own, and for hugmesh-local itself while any
# hugmesh-img-* project is up. Only 1/true/yes keep it; 0/false/no/empty remove it.
STACK_CLEAN_KEEP_M2_ON = $(filter 1 true yes TRUE YES True Yes,$(strip $(STACK_CLEAN_KEEP_M2)))
stack-clean: stack-owner-check stack-db-env  ## stop the local stack AND remove the images it built + the m2 registry/cache
	@echo "==> Removing the local stack: containers, volumes, and the images IT built."
	@echo "    Pulled base images (postgres/cassandra/mastodon/...) are KEPT."
	$(STACK_ENV) $(COMPOSE_CMD) -f $(STACK_COMPOSE) -f $(STACK_EGRESS_COMPOSE) -f $(STACK_TOR_DOMAINS_COMPOSE) --profile social --profile discord --profile tor --profile anubis --profile phpbb --profile akkoma --profile games --profile wiki-offline --profile brandb --profile edge-ai-tts --profile media-poisoner --profile egress-vpn --profile headscale $(STACK_OWN_CASDOOR_DOWN_FLAGS) down -v --rmi local --remove-orphans
	@$(STACK_OWNER) forget
	@# What down cannot see: containers `docker run` from this stack's images (the
	@# project label is inherited, compose never created them) and volumes no compose
	@# file declares any more. tests/stack/stack-strays.sh.
	bash tests/stack/stack-strays.sh --remove
	bash tests/stack/gen-route-access-env.sh --remove
	bash tests/stack/gen-stack-db-env.sh --remove
	$(if $(STACK_CLEAN_KEEP_M2_ON),@echo "==> The private-maven registry $(M2_REGISTRY_NAME) is KEPT (STACK_CLEAN_KEEP_M2: another mesh shares it).",@docker rm -f $(M2_REGISTRY_NAME) >/dev/null 2>&1 || true)
	$(if $(STACK_CLEAN_KEEP_M2_ON),,@rm -f $(STACK_M2_ENV))
	@echo '==> Clean. Next bring-up is a COLD build: run "make stack-m2-bootstrap", then "make stack-up".'

# Drop ONE service's data and bring it back empty, keeping every other volume, every
# image and the maven registry (2026-11-12). The seed's Matrix-lockout message used
# to say "recreate the tuwunel volume" with no action behind it; the closest Studio
# button was stack-clean, i.e. a cold build of more than an hour. Pass the SAME knobs
# you started the stack with (SOCIAL=1 for tuwunel, PHPBB=1 for phpbb-db, ...): the
# compose flags below are stack-up's, so `up --no-deps SVC` recreates it exactly as
# stack-up would. RESEED=1 (the default) then runs stack-seed with
# E2E_PASSWORD_KEEP=1, so the reset service is seeded with the CURRENT
# .e2e-credentials value and nothing else is rotated; RESEED=0 skips it.
# stack-reset-matrix is the one the seed message names. Guard:
# tests/stack/test-stack-owner.sh.
RESEED ?= 1
.PHONY: stack-reset-volume stack-reset-matrix
stack-reset-volume: stack-owner-check stack-db-env ## drop ONE service's data volume(s) and re-seed (SVC=tuwunel|casdoor-db|...; pass your stack-up knobs)
	@[ -n "$(strip $(SVC))" ] || { echo "usage: make stack-reset-volume SVC=<compose service> [SOCIAL=1 ...the knobs you started it with] [RESEED=0]"; exit 2; }
	$(STACK_ENV) bash tests/stack/stack-reset-volume.sh '$(strip $(SVC))' -- $(COMPOSE_CMD) -f $(STACK_COMPOSE) $(STACK_M2_FLAGS) $(STACK_PROFILE) $(STACK_ALT_PROFILE) $(STACK_TOR_PROFILE)$(STACK_TOR_DOMAINS_FLAGS) $(STACK_GAMES_PROFILE) $(STACK_BRAND_B_PROFILE)$(STACK_HEADSCALE_PROFILE)$(STACK_HEADSCALE_FLAGS) $(STACK_OWN_CASDOOR_FLAGS) $(STACK_LIMITS_FLAGS) $(STACK_LOOKS_FLAGS) $(STACK_EGRESS_FLAGS)
	$(if $(filter 1,$(RESEED)),$(MAKE) --no-print-directory stack-seed E2E_PASSWORD_KEEP=1,@echo "==> RESEED=0: not seeded. Run make stack-seed E2E_PASSWORD_KEEP=1 when ready.")

stack-reset-matrix: ## drop ONLY the Matrix (tuwunel) data and re-seed it — the seed's lockout remedy
	$(MAKE) --no-print-directory stack-reset-volume SVC=tuwunel SOCIAL=1

# Run the Playwright e2e suite (tests/e2e) against the RUNNING local stack's TLS
# front door. Preconditions: `make stack-up` + `make stack-seed` (stack-seed's
# SEED_REGISTRATION_SKIP keeps the pending/banned personas gated even under
# SEED_COMPLETE_REGISTRATION=1, so a Studio-seeded stack still satisfies specs
# 17/28/29). The toolchain is CHECKED, not auto-installed: every e2e target runs
# tests/e2e/check-toolchain.sh (see E2E_READY above playwright-deps), which
# names what is missing and stops, and `make playwright-deps` stays an explicit
# once-per-box step. SNAP_REPORT_DIR (optional, tests/e2e-
# relative, inherited from the environment) redirects the junit/json/summary
# artifacts; the hugmesh reporter's summary.json there is the durable result.
#
# E2E_ARGS — EXTRA ARGV HANDED STRAIGHT TO `playwright test`. Until 2026-08-26 this
# target was the only way to drive the suite against the compose stack and it took
# NO arguments at all, so there was no way to run one spec, one --grep or one
# --repeat-each: every iteration on a single failing spec paid for all 33 files /
# 221 tests. kind-e2e and kind-e2e-mfa had always named their single spec inline
# (specs/27-…, specs/29-…), so the capability existed everywhere except the lane
# people actually use.
#
# It is deliberately a VARIABLE, not a `%`-target or an argv trick, because make
# imports the environment as make variables: `E2E_ARGS='specs/01-frontpage.spec.ts'
# make stack-e2e` and `make stack-e2e E2E_ARGS=...` are then the same thing. That
# matters for the Studio, whose LocalStackNode._make(extra_env=...) can add an env
# var but cannot change the argv it builds.
#
# UNQUOTED on purpose — the shell word-splits it, so `E2E_ARGS='--grep @smoke -x'`
# passes two arguments. The cost is that a spec path with a space in it needs the
# caller's own quoting; no spec in tests/e2e/specs has one, and the alternative
# (quoting here) would break multi-argument use, which is the common case.
# Unset it expands to nothing and the recipe is byte-identical to the old one, so
# the DEFAULT is still the full suite. tests/scripts/test-stack-e2e-argv.sh asserts
# exactly that in both directions, by rendering and by running.
#
# WHY THIS DOES NOT DELEGATE TO tests/e2e/run.sh, which already forwards "$@".
# Because they are not the same invocation and never were:
#   * run.sh hardcodes `--reporter=list`, and a CLI --reporter REPLACES the config's
#     reporter array. Delegating would silently drop junit.xml, report.json and the
#     hugmesh reporter's summary.json — the artifacts the paragraph above calls the
#     durable result, and the ones the admin-bff TestReportsController serves.
#   * run.sh picks its ENGINE from whether the image named by PW_IMAGE
#     (default hugmeshgames-e2e:latest) happens to exist on the box, falling back to
#     host npx. Whether `make stack-e2e` runs in a container would then depend on an
#     unrelated `docker image ls`, and the container path passes neither
#     SNAP_REPORT_DIR nor SNAP_HOST_RESOLVER through.
#   * run.sh's job is "run these specs from a machine that may not have browsers" —
#     its callers are run-all.sh (mock stack) and tests/qemu/run-qemu-e2e.sh (a VM's
#     front door). This target's job is "run them against THIS repo's compose stack
#     with the durable reporters on."
# Collapsing the two is a real cleanup, but it means changing run.sh's reporter
# handling, which the QEMU lane depends on and which cannot be verified from here.
# So: two callers, one documented reason, and the divergence is now written down
# instead of merely existing.
# E2E_SPECS (optional) narrows the run to named spec FILES, as Playwright positional
# filters relative to tests/e2e — e.g.
#     make stack-e2e E2E_SPECS='specs/01-frontpage.spec.ts specs/04-five-users.spec.ts'
# This is what the Studio's e2e feature tree passes for a checked selection. UNSET
# runs the WHOLE suite, which is the historical behaviour and stays the default: an
# empty value must never be able to mean "run nothing" silently, and here it cannot,
# because an empty variable expands to no arguments at all.
#
# TWO VARIABLES, ONE RECIPE, AND THEY ARE NOT REDUNDANT. E2E_ARGS is FREE ARGV
# (flags: --grep, --repeat-each, -x) and is word-split by the shell; E2E_SPECS is
# the STUDIO's channel and carries spec PATHS ONLY, every one of which
# core.e2e_catalogue.safe_spec_args has matched against SPEC_ARG_RE before it is
# allowed near this unquoted expansion. Collapsing the two would either give the
# Studio's checkbox tree a door to arbitrary flags, or take --grep away from the
# command line. They are expanded in this order because Playwright reads flags
# first and positional filters last, and BOTH default to empty, so an unset pair
# renders the historical full-suite command byte for byte.
E2E_SPECS ?=
stack-e2e: ## run the Playwright e2e suite against the RUNNING local stack (E2E_ARGS='--grep …' / E2E_SPECS='specs/NN-….spec.ts' narrow it; needs stack-up + stack-seed)
	@$(E2E_READY) || exit 2
	cd tests/e2e && SNAP_BASE_URL='https://localhost:$(PUBLIC_HTTPS_PORT)' \
	  npx playwright test -c playwright.config.ts $(E2E_ARGS) $(E2E_SPECS)

# Enumerate the suite WITHOUT running it: `playwright test --list` resolves and
# loads every spec file and prints the test tree, then exits. Nothing is launched —
# no browser, no request — so this is the one e2e target that needs neither
# `stack-up` nor a network. MEASURED, not assumed, on 2026-08-26: run under
# `unshare -rn` (no network interfaces at all) with the stack down it exits 0 in
# ~1.1s and enumerates 33 spec files / 221 tests.
#
# --reporter=json is FORCED rather than left to the caller, and that is not cosmetic.
# MEASURED on 2026-08-26: a bare `--list` under the config's own reporter array
# still fires every FILE writer — SNAP_REPORT_DIR/ came out holding junit.xml,
# report.json AND the hugmesh reporter's summary.json, all describing zero tests. A
# mere enumeration would therefore CLOBBER the durable artifacts of the last real
# run. With `--reporter=json` the same directory stays empty (also measured). A CLI
# --reporter replaces the whole array, so one flag both makes the output
# machine-readable for a feature tree and disarms the writers.
#
# E2E_ARGS narrows the listing the same way it narrows a run, so
# `make stack-e2e-list E2E_ARGS=--grep=@smoke` answers "what WOULD that run?"
# without running it.
stack-e2e-list: ## enumerate the e2e specs as JSON without running them (no stack, no network; E2E_ARGS narrows)
	@$(E2E_READY) || exit 2
	@cd tests/e2e && npx playwright test -c playwright.config.ts --list --reporter=json $(E2E_ARGS) $(E2E_SPECS)

# ── The Tor front door (TOR=1) ───────────────────────────────────────────────
# stack-onion: the CURRENT onion, or a non-zero exit saying why there is none.
# tests/stack/tor/entrypoint.sh removes tests/stack/tor-onion/hostname when the
# hugmesh-tor container starts and when it stops (#581), so an absent file means
# "not serving". A file can still be left by a container that died without a
# SIGTERM (kill -9, host crash), so when the docker CLI is present this ALSO asks
# compose whether hugmesh-tor is running and refuses a file it is not serving.
# Prints the https:// URL, the door a person uses: a secure context (Chromium does
# not treat an http .onion as one), the node's :443, and a Secure session cookie
# on a production-configured mesh (docs/TOR-HIDDEN-SERVICE.md "Why :443"). NOT
# because of CSP upgrade-insecure-requests: the SPA document never carries it
# (measured live 2026-09-24, #628).
# Studio (core/local_mesh_bootstrap.py) and docs/SERVE-YOUR-MESH.md already cite
# this target by name; it did not exist until now.
STACK_ONION_FILE := tests/stack/tor-onion/hostname
stack-onion: ## print the local mesh's Tor .onion address (needs `make stack-up TOR=1`)
	@f='$(STACK_ONION_FILE)'; \
	if [ ! -s "$$f" ]; then \
	  echo "stack-onion: no onion is published ($$f is absent or empty) — hugmesh-tor is not running. Start it: make stack-up TOR=1" >&2; exit 1; \
	fi; \
	onion="$$(tr -d '[:space:]' < "$$f")"; base="$${onion%.onion}"; \
	case "$$base" in *[!a-z2-7]*|'') base=bad ;; esac; \
	if [ "$$base" = "$$onion" ] || [ "$${#base}" -ne 56 ]; then \
	  echo "stack-onion: $$f does not hold a v3 onion hostname (56 base32 chars + .onion): '$$onion'" >&2; exit 1; \
	fi; \
	if command -v docker >/dev/null 2>&1; then \
	  running="$$($(STACK_READ_ENV) $(COMPOSE_CMD) -f $(STACK_COMPOSE) --profile tor ps -q --status running hugmesh-tor 2>/dev/null)"; \
	  if [ -z "$$running" ]; then \
	    echo "stack-onion: $$f names $$onion but hugmesh-tor is NOT running — a stale readout from a container that died without cleaning up. Start it: make stack-up TOR=1" >&2; exit 1; \
	  fi; \
	else \
	  echo "stack-onion: (docker CLI absent — cannot confirm hugmesh-tor is running; the address below is only as current as $$f)" >&2; \
	fi; \
	echo "https://$$onion/"; \
	if command -v docker >/dev/null 2>&1 && [ -n "$$($(STACK_READ_ENV) $(COMPOSE_CMD) -f $(STACK_COMPOSE) --profile headscale ps -q --status running hugmesh-headscale 2>/dev/null)" ]; then \
	  echo "stack-onion: tailnet login server over Tor (HEADSCALE=1): http://$$onion:$${TOR_ONION_HEADSCALE_PORT:-8080}" >&2; \
	fi

# stack-e2e-tor: the @via:onion Gherkin scenario(s), driven THROUGH TOR. The
# browser dials the onion via hugmesh-tor-client's SOCKS5 port, so the request
# crosses the real Tor network exactly as a Tor Browser user's would. Starts
# nothing: needs `make stack-up TOR=1` + `make stack-seed`. SNAP_BASE_URL stays
# the local https door ON PURPOSE: the @env:docker availability probe is a plain
# Node request (no proxy), so it must knock on a door it can reach; the onion
# URL travels separately as SNAP_ONION_BASE_URL (tests/e2e/run.sh --via onion).
stack-e2e-tor: ## run the @via:onion sign-in over the stack's Tor .onion (needs stack-up TOR=1 + stack-seed)
	@$(E2E_READY) || exit 2
	SNAP_BASE_URL='https://localhost:$(PUBLIC_HTTPS_PORT)' TOR_SOCKS_HOST_PORT='$(TOR_SOCKS_HOST_PORT)' \
	  bash tests/e2e/run.sh --bdd --env docker --via onion $(if $(strip $(BDD_TAGS)),--tags '$(BDD_TAGS)',) $(BDD_ARGS)

# stack-e2e-tor-domains: the PER-DOMAIN onions (hugmesh-generator#582): the
# @via:onion-domains Gherkin scenario(s), through Tor, on a stack that has a Tor
# domain — `make stack-up TOR=1 BRAND_B=1` mints brand B's onion beside the mesh's
# own, and `make stack-seed` seeds brand B's persona. Its own target and tag, not
# a variant of stack-e2e-tor: a skip fails an onion lane, so the scenario that
# needs a second onion must never be collected by the lane that has one.
stack-e2e-tor-domains: ## run the per-domain onion sign-in (#582) over brand B's .onion (needs stack-up TOR=1 BRAND_B=1 + stack-seed)
	@$(E2E_READY) || exit 2
	SNAP_BASE_URL='https://localhost:$(PUBLIC_HTTPS_PORT)' TOR_SOCKS_HOST_PORT='$(TOR_SOCKS_HOST_PORT)' \
	  bash tests/e2e/run.sh --bdd --via onion-domains --env docker $(if $(strip $(BDD_TAGS)),--tags '$(BDD_TAGS)',) $(BDD_ARGS)

# stack-tor-mechanism-check: the host-Tor MECHANISM proof (tests/stack/tor-onion-
# e2e.sh via its census-named wrapper) — mint a real v3 onion for a loopback
# backend and fetch it back over the PUBLIC Tor network. No docker, no root, no
# stack. Running this target IS the opt-in (HUGMESH_TOR_E2E=1); the wrapper exits
# 2 (SKIPPED, checked nothing) when the host has no tor binary.
stack-tor-mechanism-check: ## OPT-IN, needs the public Tor network + a host tor binary: prove a v3 onion round-trips over Tor (no docker)
	HUGMESH_TOR_E2E=1 bash tests/stack/test-tor-onion-mechanism.sh

stack-logs: ## tail logs from the running local stack
	$(STACK_READ_ENV) $(COMPOSE_CMD) -f $(STACK_COMPOSE) $(STACK_PROFILE) $(STACK_ALT_PROFILE) $(STACK_TOR_PROFILE) $(STACK_GAMES_PROFILE) $(STACK_BRAND_B_PROFILE)$(STACK_HEADSCALE_PROFILE)$(STACK_HEADSCALE_FLAGS) $(STACK_OWN_CASDOOR_FLAGS) $(STACK_PAGE_EDITORS_FLAGS) $(STACK_LIMITS_FLAGS) $(STACK_LOOKS_FLAGS) $(STACK_EGRESS_FLAGS) logs -f --tail=100

stack-ps: ## list the local stack's containers + status
	$(STACK_READ_ENV) $(COMPOSE_CMD) -f $(STACK_COMPOSE) $(STACK_PROFILE) $(STACK_ALT_PROFILE) $(STACK_TOR_PROFILE) $(STACK_GAMES_PROFILE) $(STACK_BRAND_B_PROFILE)$(STACK_HEADSCALE_PROFILE)$(STACK_HEADSCALE_FLAGS) $(STACK_OWN_CASDOOR_FLAGS) $(STACK_PAGE_EDITORS_FLAGS) $(STACK_LIMITS_FLAGS) $(STACK_LOOKS_FLAGS) $(STACK_EGRESS_FLAGS) ps

# Re-apply the canonical route-access seed (specs/cluster/manifests/route-access/
# initdb/20-schema.sql) to the RUNNING stack's route-access-db, in one transaction
# with ON_ERROR_STOP, printing counts only. compose.local.yaml mounts that file
# into /docker-entrypoint-initdb.d, which the postgres image runs ONLY on the
# volume's first init — so a stack brought back with stack-up after a route
# change (a new fe /games row, a renamed pattern) silently kept the OLD table,
# and the gateways treat the table as authoritative (they replace their baked
# CanonicalSeed with the DB rows on every refresh). The file is designed for
# in-place re-apply: additive INSERT … ON CONFLICT DO NOTHING (an admin's edits
# to an existing row survive; a seed row an admin DELETED comes back — seed is
# the floor), plus its documented mfa_required convergence under /bff/admin and
# /bff/superadmin. stack-up runs this automatically; it is exposed for a stack
# that is already up; like stack-up it blanks POSTGRES_HOST/ROUTE_ACCESS_CONTAINER
# so a shell export cannot redirect it. Guard: tests/stack/test-route-access-reconcile.sh.
stack-route-access-reconcile: stack-db-env ## re-apply the route-access seed to the running stack's route-access-db (stack-up does this itself)
	$(STACK_ENV) POSTGRES_HOST= ROUTE_ACCESS_CONTAINER= COMPOSE_CMD='$(COMPOSE_CMD)' STACK_COMPOSE='$(STACK_COMPOSE)' bash tests/stack/route-access-reconcile.sh

# ── The Gherkin (BDD) e2e lane ───────────────────────────────────────────────
# SEPARATE targets on purpose: the `stack-e2e` recipe above is edited by other
# work in flight, so the BDD lane adds its own targets rather than growing that
# recipe. Its own .PHONY line, for the same reason.
#
# tests/e2e/features/**/*.feature is compiled by `npx bddgen` into the GITIGNORED
# tests/e2e/.features-gen/, which playwright.config.ts's `bdd` project runs.
# Conventions every feature author follows: tests/e2e/features/README.md.
#
# EVERY TARGET BELOW DELEGATES TO tests/e2e/run.sh. That script is the single
# CLI entry point for this suite; when these recipes spelled the invocation
# themselves there were two divergent ways to run one lane, and they drifted.
# Anything you can do here you can do by hand with the same flags, which is the
# point -- `make stack-e2e-bdd BDD_ENV=qemu` is exactly
# `bash tests/e2e/run.sh --bdd --env qemu`.
#
# KNOBS (all optional):
#   BDD_ENV=docker|kind|qemu  which mesh (default docker; NOTHING is started)
#   BDD_TAGS='@interface:cli' Gherkin tag expression, forwarded to bddgen
#   BDD_FEATURES='cli/'       feature path(s), forwarded to playwright
#   BDD_ARGS='--reporter=line' extra playwright arguments, verbatim
#   SNAP_PLATFORM=rpi5|x86    narrows the PLATFORM axis to the image running
#   SNAP_REPORT_DIR / SNAP_RUN_ID   where junit/json/summary + bdd-steps/ land
.PHONY: stack-e2e-bdd stack-e2e-bdd-gen stack-e2e-bdd-check stack-e2e-bdd-evidence \
        stack-e2e-bdd-env stack-e2e-bdd-guards

BDD_ENV ?= docker
BDD_RUN  = bash tests/e2e/run.sh --bdd --env $(BDD_ENV) \
             $(if $(strip $(BDD_TAGS)),--tags '$(BDD_TAGS)',) \
             $(if $(strip $(BDD_FEATURES)),--features '$(BDD_FEATURES)',)

stack-e2e-bdd-gen: ## compile tests/e2e/features/*.feature into runnable Playwright specs (bddgen)
	@$(E2E_READY) || exit 2
	$(BDD_RUN) --gen

# OFFLINE gate. No stack, no network. Proves every .feature compiles, every step
# is bound (bddgen is missingSteps:fail-on-gen, so an undefined step FAILS here),
# Playwright collects the generated tests, and no generated artefact is tracked.
# This is the one to run before committing a feature.
# The three AXIS guards belong here and NOT in .github/workflows/shell-suites.yml:
# both need tests/e2e/node_modules (playwright + a chromium), which the shell-suite
# runner image does not carry, so a CI listing would turn their honest
# "SKIPPED-LOUDLY ... checked NOTHING" exit 2 into a red pipeline. Wired at the
# Makefile gate instead, exactly as the anti-decoration guard above is.
#   env x interface — was UNWIRED on arrival (tests/scripts/test-guard-integrity.sh
#   check 3 listed it as "suite(s) nothing runs" on this very tree); wired here.
stack-e2e-bdd-check: ## STARTS NOTHING (the media/games guard uses a live stack only with E2E_LIVE_MESH=1): verify every .feature generates, binds and is collected (+ the anti-decoration guards)
	@$(E2E_READY) || exit 2
	$(BDD_RUN) --list --reporter=line
	bash tests/scripts/test-e2e-gherkin-harness.sh
	bash tests/scripts/test-e2e-env-interface-dimensions.sh
	bash tests/scripts/test-e2e-social-function-matrix.sh
	bash tests/scripts/test-e2e-cli-lane.sh
#   The media/games and governance FUNCTION guards arrived UNWIRED: their author
#   branches added the scripts and never called them from anywhere, which
#   tests/scripts/test-guard-integrity.sh check 2 reports as "suite(s) nothing
#   runs" on the merged tree. A drift guard nothing executes is the decorative
#   artefact this repo keeps re-learning about, so they are wired here.
	bash tests/scripts/test-e2e-func-media-games.sh
	bash tests/scripts/test-e2e-governance-function-matrix.sh

# The Gherkin lane's TWO deeper guards, each with its own mutation battery. Split
# out of stack-e2e-bdd-check because they are minutes rather than seconds: each
# breaks production several ways on purpose, re-runs the lane against every
# mutant, and restores the tree.
#
# THEY ARE A MAKE TARGET AND NOT A CI JOB, deliberately, and the reason is
# written here so nobody "fixes" it by gating them: both need `npx playwright`
# AND a Qt6 binding (they build the REAL PyQt wizard offscreen), and no image the
# shell-suites workflow runs carries either. On such a host both exit 2 with a
# SKIPPED-LOUDLY line naming the missing prerequisite — never 0, so they can
# never be mistaken for a pass. Gating a suite that can only skip would train
# everyone to ignore the job.
#
# NOTHING IS STARTED. Both are designed to be green with the compose stack, the
# kind cluster and every emulator DOWN: they test the vocabulary, the chooser and
# the evidence, not the meshes.
stack-e2e-bdd-guards: ## OFFLINE: the Gherkin lane's axis + Studio-GUI guards (mutation batteries; minutes)
	bash tests/scripts/test-e2e-env-interface-dimensions.sh
	bash tests/scripts/test-e2e-studio-gui-lane.sh

# ── The e2e REPORT's shape ───────────────────────────────────────────────────
# Its own target and its own .PHONY line, for the same reason the BDD lane has
# them: the stack-e2e recipe above is edited by other work in flight.
#
# What it gates: reporters/hugmesh-reporter.ts must keep emitting a report a
# feature tree can render - pivoted BY SPEC FILE, one record per test, with
# attachment paths and a skip REASON on every skipped test - while still writing
# the legacy role/layer pivot the admin-ui console and hugmesh_studio's
# parse_summary() read. The shape is pinned in tests/e2e/reporters/summary.schema.json,
# checked against a REPLAY of a recorded run (no suite, no stack, no browser, no
# node_modules: bare node + python3, ~4s).
.PHONY: e2e-reporter-check

e2e-reporter-check: ## OFFLINE: verify the e2e reporter emits a per-spec/per-test/attachment/skip-reason summary.json AND streams its live events to admin-bff's ingest (route, contract, bearer, mTLS)
	bash tests/scripts/test-e2e-reporter-shape.sh
	bash tests/scripts/test-e2e-reporter-ingest.sh

# LIVE lane. Same preconditions as stack-e2e (stack-up + stack-seed; once:
# make playwright-deps) when BDD_ENV=docker. SNAP_PLATFORM=rpi5|x86 narrows the
# PLATFORM axis to the image target actually running; unset runs every platform
# row. SNAP_REPORT_DIR redirects junit/json/summary AND the per-step evidence
# under bdd-steps/, which `make stack-e2e-bdd-evidence` then summarises.
#
# SNAP_BASE_URL is passed for BDD_ENV=docker only: run.sh reads it as the docker
# mesh's address (PUBLIC_HTTPS_PORT is this repo's front door, not 8443), and
# for kind/qemu run.sh resolves the address itself.
stack-e2e-bdd: ## run the GHERKIN e2e lane (BDD_ENV=docker|kind|qemu; docker needs stack-up + stack-seed)
	@$(E2E_READY) || exit 2
	$(if $(filter docker,$(BDD_ENV)),SNAP_BASE_URL='https://localhost:$(PUBLIC_HTTPS_PORT)' ,)$(BDD_RUN) $(BDD_ARGS)

# Where did this run's screenshots / transcripts / widget grabs go, and what is
# in them? Reads the manifest the lane wrote and breaks it down per environment
# and per interface. Exits non-zero when there is nothing there -- an empty
# summary reported as success is how a lane that ran NOTHING passes for one that
# ran everything.
stack-e2e-bdd-evidence: ## summarise the Gherkin lane's evidence manifest (per env / per interface)
	bash tests/e2e/run.sh --evidence

# ── SNAP_ENV alias: the STUDIO's entry point ─────────────────────────────────
# studio/hugmesh_studio/core/e2e_environments.py pins RUN_TARGET = this name and
# studio/tests/test_e2e_environments.py asserts the target exists in this file,
# so the name is load-bearing. It is deliberately a THIN ALIAS and not a second
# implementation: the GUI lane and the CLI lane arrived independently, each with
# its own way to select an environment (SNAP_ENV inline here / BDD_ENV through
# run.sh), which is precisely the two-divergent-invocations drift the comment at
# the top of this block warns about. One implementation, two spellings of the
# knob. Nothing is started; a scenario whose mesh is down SKIPS with a reason.
#
#   make stack-e2e-bdd-env                       # docker (default)
#   SNAP_ENV=kind make stack-e2e-bdd-env         # the kind cluster
#   SNAP_ENV=qemu make stack-e2e-bdd-env         # a device somebody already booted
stack-e2e-bdd-env: ## run the GHERKIN lane against the mesh SNAP_ENV names (docker|kind|qemu; nothing is started)
	@$(MAKE) --no-print-directory stack-e2e-bdd \
	  BDD_ENV='$(or $(SNAP_ENV),docker)' BDD_ARGS='$(BDD_ARGS) $(E2E_ARGS)'

# ── THE GENERATIVE COVERAGE MATRIX ───────────────────────────────────────────
# tests/e2e/features/coverage/ is EMITTED, not hand-written: every seeded
# persona x every catalogued function x every service, with the expected
# admitted/refused outcome computed from the COMMITTED gateway route-access seed.
# Adding a persona to tests/e2e-extra-personas.sh, a service to
# tests/e2e/steps/dimensions.ts SERVICES, or a function to
# tests/e2e/steps/coverage-catalogue.ts FUNCTIONS expands the matrix
# automatically — and the drift guard goes RED until it is re-emitted.
.PHONY: stack-e2e-coverage-gen stack-e2e-coverage-check

stack-e2e-coverage-gen: ## re-emit tests/e2e/features/coverage/ from the persona/service/function catalogues
	@$(E2E_READY) || exit 2
	bash tests/e2e/gen-coverage-matrix.sh

# OFFLINE gate. Starts nothing. Re-emits into a scratch dir and DIFFS against the
# committed tree, derives the expected persona/service/function/pair sets from the
# catalogues and compares them with what `playwright test --list` actually
# generates, runs the whole coverage lane, then breaks production six ways and
# requires every break to turn it red.
#
# RUNTIME, MEASURED 2026-08-27 (warm node_modules, chromium in ~/.cache):
# 8m33s end-to-end = 24s harness + 5s checks 1-3 + 4m22s the full 2105-test
# lane + ~3m40s the six-mutation battery (a FAILING 124-cell lane costs ~88s —
# the failure path is ~6x the pass path). A browser store that cannot launch is
# refused in ~1s (exit 2, SKIPPED-LOUDLY) instead of the ~29 minutes of
# per-cell launch failures it used to burn before the timeout killed it.
# COVERAGE_MATRIX_FULL=0 runs a representative subset instead while iterating.
# The harness runs FIRST: it is the guard's own kill/refusal battery (stub
# playwright, ~25s) and it also gates every PR from shell-suites.yml's node job.
stack-e2e-coverage-check: stack-e2e-bdd-gen ## OFFLINE: the coverage matrix is complete, pinned and drift-guarded (measured ~9 min)
	bash tests/scripts/test-e2e-coverage-matrix-harness.sh
	bash tests/scripts/test-e2e-coverage-matrix.sh

# ── THE UNGATED LANE ─────────────────────────────────────────────────────────
# hugmesh-generator#246: the PREMERGE_UNGATED suites had no routinely-executed
# home. They are exempt from the pre-merge gate for a real reason — they need
# node_modules + chromium + Qt6, or a live cluster, that no shell-suites CI image
# carries, so gating them would gate a job that always skips — and the price of
# that exemption was that they ran only when somebody remembered.
#
# Operator decision, 2026-09-10 on #246: "yes, make it a make target."
# NO cron entry. NO systemd timer. NO CI job. This target runs when a human asks
# and at no other time, and it is deliberately reachable ONLY by typing its name:
#   * it is not a prerequisite of any other target;
#   * .DEFAULT_GOAL is `help`, so a bare `make` never reaches it;
#   * `ci` and `ci-quick` do not call it, and no .github/workflows or
#     .gitlab-ci.yml job invokes `make e2e-ungated`.
# If you are about to wire it into a pipeline, read the paragraph above first:
# on a runner without the toolchain every suite in it exits 2 (SKIPPED-LOUDLY),
# and a job that can only skip is the decorative artefact this repo keeps
# re-learning about.
#
# Its own target and its own .PHONY line, for the same reason the BDD lane has
# them: the recipes above are edited by other work in flight.
#
#   make e2e-ungated                          EVERY PREMERGE_UNGATED suite — 22
#                                             of 22 today; the runner prints the
#                                             live count every run and hardcodes
#                                             no number. Operator decision 32c on
#                                             #347 (2026-09-17): the default is
#                                             22, NOT the 8 that shipped. It
#                                             therefore includes the stack, kind,
#                                             casdoor, pentest, eso and liquibase
#                                             suites that are ungated for their
#                                             OWN reasons — see WHAT THIS DEFAULT
#                                             COSTS below.
#   E2E_UNGATED_SET=e2e make e2e-ungated      only the tests/scripts/test-e2e-*.sh
#                                             suites #246 was written about, 8 of
#                                             22 today. The old default, now an
#                                             explicit opt-in.
#   E2E_UNGATED_STRICT=1 make e2e-ungated     treat a SKIPPED-LOUDLY exit 2 as red
#                                             (use on a box you believe is fully
#                                             equipped: it turns "the toolchain
#                                             vanished" from silence into a red)
#   E2E_UNGATED_SUITE_TIMEOUT=<sec> ...       kill a suite that outlives this many
#                                             seconds (exit 124 -> ERROR); unset
#                                             or 0 = no limit
#   E2E_UNGATED_LOG_DIR=... make e2e-ungated  put the dated evidence dir elsewhere
#   SNAP_STUDIO_PYTHON=studio/.venv/bin/python make e2e-ungated
#                                             NOT the runner's variable, but the
#                                             one that decides whether the default
#                                             set can be green on this box: the
#                                             Studio GUI lane drives its unit tests
#                                             with SNAP_STUDIO_PYTHON (default
#                                             python3) and goes RED, not SKIP, when
#                                             that interpreter lacks pytest.
#                                             MEASURED 2026-09-16 on the operator's
#                                             box, against the then-default 8-suite
#                                             e2e subset: 7 of 8 green without it,
#                                             8 of 8 with it. That subset takes
#                                             ~21 min; the 22-suite default has
#                                             never been timed end to end.
#   E2E_UNGATED_DRY_RUN=1 make e2e-ungated    print WHICH suites the selection
#                                             resolves to and whether a real run
#                                             would be allowed beside whatever is
#                                             currently up, then stop having
#                                             executed nothing. Verified here on
#                                             2026-09-10, when the default was
#                                             still 8: 8 of 22 by default, 22 of
#                                             22 with E2E_UNGATED_SET=all. Since
#                                             decision 32c the default IS 22 of
#                                             22 and E2E_UNGATED_SET=e2e is the
#                                             8.
#
# Neither set is hardcoded here. tests/scripts/run-ungated-lane.sh DERIVES both
# from the PREMERGE_UNGATED array in tests/scripts/test-guard-integrity.sh, so a
# suite that is exempted or gated tomorrow changes this lane the same day. A
# second copy of the list in this file would drift, and would drift silently.
#
# THE LIVE STACK. #246's third bullet says the lane must never disturb the
# operator's live hugmesh-local stack. Operator decision 32a on #347 (2026-09-17)
# widened that to BOTH live shapes: the watch list is `hugmesh-local
# hugmesh-real`, because tests/stack/compose.real.yaml is its own compose project
# (`name: hugmesh-real`) with a standalone bring-up path, so its containers are
# hugmesh-real-* and a hugmesh-local-only census could not see them
# (hugmesh-generator#397). E2E_UNGATED_LIVE_PREFIX replaces the list and is
# refused when empty. The runner REFUSES TO START (exit 3) when
# it sees a container or kind cluster under either prefix, REFUSES (exit 5) when docker
# or kind is installed but its census command fails (an erroring census is not
# an empty one, and the override cannot police itself without a before/after),
# tears nothing down in any mode, and HAS NO OVERRIDE — operator decision 32b on
# #347 (2026-09-17) removed E2E_UNGATED_ALLOW_LIVE_STACK entirely, because #246
# asked for a Make target and not an escape hatch. The before/after census
# outlived it and exits 4 if the footprint moved, which now means a suite BROUGHT
# one up (the before-census is always empty when the lane proceeds). What the
# suites THEMSELVES start, measured
# 2026-09-16 (correcting a 2026-09-10 claim that none did):
# test-e2e-env-interface-dimensions.sh runs a throwaway python:3.12-slim
# http.server container named e2eguard-m7-* and removes only that name, and
# tests/casdoor/test-jwt-custom-token.sh starts casdoor-pg and
# casdoor-jwtcustom-test on a private network and removes both in an EXIT trap
# (FIXED names, so concurrent runs collide and a killed run leaves them behind).
# Every other verb in the 22 is a read. The runner header carries the inventory,
# and tests/scripts/test-run-ungated-lane.sh (pre-merge gated) pins every
# refusal above against mutated copies of the runner.
#
# WHAT THIS DEFAULT COSTS (decision 32c, recorded rather than worked around).
# Widening the default from the 8 browser/Qt suites to all 22 pulls in suites
# that were ungated for reasons of their OWN, not for a missing toolchain.
#   * THE LANE IS NOW RED BY DEFAULT ON A HEALTHY TREE. RE-MEASURED 2026-09-17:
#     of the fourteen newly-defaulted suites, FIVE exit 1 and ONE exits 3
#     (INCOMPLETE, which is also red) — not the "three" an earlier draft of this
#     paragraph claimed. That first number came from three suites run inside a
#     git worktree, and half of these suites change verdict with their
#     checkout's POSITION: they look for a sibling checkout at ../ or for
#     .stack-src, neither of which a worktree has.
#     tests/stack/test-gateway-auth-flag-parity.sh was named as one of the three
#     and is GREEN in the real tree. DO NOT RE-MEASURE THIS LIST FROM A WORKTREE.
#         tests/scripts/test-selected-services-only.sh         rc=1
#         (tests/scripts/test-optional-service-slug-closure.sh was rc=1 here until
#           hugmesh-admin-bff-api#106 landed. RE-MEASURED 2026-12-10: rc=0, all 84
#           assertions, against admin-bff main and against the layer-a pin; it is
#           now gated pre-merge in shell-suites.yml's layer-a job, #584.)
#         tests/scripts/test-liquibase-grant-roles.sh          rc=1
#         tests/egress-vpn/test-secret-contract.sh             rc=1
#         tests/scripts/test-eso-target-collisions.sh          rc=1
#         tests/device-registry/test-layer-a-headscale-acl.sh  rc=3 INCOMPLETE
#     Green in the real tree: test-federation-module-slugs, test-service-env-contract,
#     test-gateway-auth-flag-parity, test-m2-bootstrap, test-web-locales-wiring.
#     tests/pentest/nuclei/test-templates.sh SKIPs (no nuclei v3.9.0 here).
#     tests/scripts/test-kind-metrics-api.sh is rc=0 only when run DIRECTLY
#     beside a live kind cluster; inside this lane that state is refused, so it
#     can only ever SKIP. tests/casdoor/test-jwt-custom-token.sh was NOT run by
#     anybody measuring this (it starts two containers) — its lane verdict is
#     still unknown. The runner header carries the full table with one-line
#     reasons.
#     These are EXPECTED REDS naming real platform defects, not suite bugs —
#     .gitlab-ci.yml says so of the selected-services job ("RED on today's main
#     … five checks, each naming a live defect") and the others say so in their
#     own headers. A suite that exits non-zero makes the LANE exit 1, so
#     `make e2e-ungated` cannot be green until those defects are fixed, and its
#     red no longer distinguishes "something broke" from "the known six".
#   * a verdict the runner could not previously express. At least three of the
#     newcomers use exit 3 as a documented INCOMPLETE; the runner used to print
#     "ERROR … (exit 3)" for it, which reads as a crash and collides with the
#     lane's OWN exit 3 (refused beside a live stack). It now has an INCOMPLETE
#     bucket, still red.
#   * one more container-starting suite (casdoor, above), with fixed names.
#   * an untimed runtime: ~21 min plus fourteen more suites.
# None of that is a reason to narrow the default back — it is the cost the
# operator accepted. It is written here so the next person does not read the
# red as a broken lane. If the lane must be actionable before those six defects
# land, the honest shapes are an expected-red allowlist in the runner or fixing
# them; both are decisions nobody has made.
#
# EXIT: 0 all green (skips tolerated unless STRICT), 1 a suite was red, errored
# or INCOMPLETE, 3 refused beside a live stack, 4 a suite brought a watched
# footprint up while the lane ran, 5 the
# footprint could not be censused, 6 VACUOUS — suites were selected and not one
# passed (every one skipped; a lane that asserted nothing is not green),
# 7 INTERRUPTED — SIGINT/SIGTERM/SIGHUP reached the lane, which prints the
# verdicts it had reached and marks the evidence dir PARTIAL (#397 item 2).
# Evidence: one dated dir per run under tests/.ungated-lane/ (gitignored),
# never under out/.
.PHONY: e2e-ungated

e2e-ungated: ## MANUAL ONLY: run ALL the PREMERGE_UNGATED suites (24 of 24 by default since #347 decision 32c; E2E_UNGATED_SET=e2e for just the 8 test-e2e-* ones, ~21 min)
	bash tests/scripts/run-ungated-lane.sh

# builder-unmount-real-check: the x86 builder's own umount_chroot, its
# stale-mount listing and the umount commands its refusal prints, driven against
# REAL stacked bind mounts in a private user+mount namespace, with the build
# system reached through eight spellings (a symlink, a space, a non-ASCII name,
# a relative path, ...) and thirty awkward directory names decoded back from the
# kernel's table (tests/scripts/test-builder-unmount-real.sh,
# hugmesh-generator#659). No root, no build, no docker — but it needs
# `unshare -Urm`, which docker's default seccomp profile blocks, so no
# shell-suites CI container can run it: there it exits 2 SKIPPED-LOUDLY, and it
# is listed in PREMERGE_UNGATED with that reason. Run it on a developer host.
# The fixture-driven half of the same proof is gated pre-merge
# (tests/scripts/test-builder-resume-safety.sh).
.PHONY: builder-unmount-real-check
builder-unmount-real-check: ## OPT-IN, needs unshare -Urm (a developer host, not a CI container): the builder's unmount and stale-mount refusal against real stacked binds, through awkward path spellings
	bash tests/scripts/test-builder-unmount-real.sh

# mesh-node-launcher-parity-check: the Windows launcher (clients/docker-mesh-node/
# mesh-node.ps1) hands docker the same arguments as the Linux one (mesh-node.sh),
# except the TUN pair Linux adds when the host has /dev/net/tun. Pester 5.6.1 runs
# both real launchers against an argv-recording docker stub; uses pwsh if it is on
# PATH, else the pinned PowerShell image in docker (--network none). Exit 2 =
# SKIPPED (neither available). Gated post-merge by .gitlab-ci.yml's
# lint:mesh-node-launcher-parity.
.PHONY: mesh-node-launcher-parity-check
mesh-node-launcher-parity-check: ## Windows vs Linux mesh-node launchers pass docker identical arguments (bar the TUN pair); Pester in pwsh or the PowerShell image
	bash tests/docker-mesh-node/test-launcher-parity.sh

# mesh-control-onion-live-check: OPT-IN live proof of mesh control over Tor on the REAL
# Tor network (docs/MESH-CONTROL-OVER-TOR.md): publishes one THROWAWAY onion for a few
# minutes, mints it with gen-provision-keys.sh, deletes every key after. Never in CI.
.PHONY: mesh-control-onion-live-check
mesh-control-onion-live-check: ## Mesh control over Tor, live on the real Tor network (docker, throwaway onion; opt-in)
	bash tests/scripts/test-mesh-control-onion-live.sh

# casdoor-render-boot-check: every Casdoor (systems, games, domain) rendered by its OWN
# initContainer script inside casbin/casdoor:3.80.0 on a hostile DB password (| & / \ ' " $ %
# # ; ? @ tab, and a newline via ALTER USER), then booted against postgres:16-alpine:
# /api/health ok, the password in no stream, the seeded catalog present (hugmesh-generator#848).
# Throwaway containers with unique names, removed on exit. Needs docker; exits 2 without it.
.PHONY: casdoor-render-boot-check
casdoor-render-boot-check: ## Every Casdoor boots on the conf its initContainer renders from a hostile Vault password (docker, throwaway)
	bash tests/casdoor/test-casdoor-render-boot.sh

# build-image-dial-identity-check: the image-gen worker (docker/build-image.sh) run end to end
# against fake builders and a capturing curl; asserts the ingest body reports the DEVICE_ID /
# VAULT_REF the BFF handed the Job, sends no k8sSecretName and no host key
# (hugmesh-generator#368). No root, no network, no docker.
.PHONY: build-image-dial-identity-check
build-image-dial-identity-check: ## The image-gen worker's ingest body carries the BFF-minted DEVICE_ID / VAULT_REF and no k8sSecretName (offline, no root)
	bash tests/build-image-dial-identity.sh

# binpkg-reuse-report: the compile-once measurement. Reads TWO builder logs (a COLD
# run from an empty pool, a WARM run of the same board+role after it) and prints how
# many packages portage compiled versus merged from the shared binpkg pool, plus the
# whole-run speedup when COLD_WALL / WARM_WALL (seconds, h:mm:ss or 1h2m3s) are given.
# Protocol that produces the two logs: docs/BINPKG-MEASUREMENT-PLAN.md. Reads logs
# only; touches no pool, no build tree, no network.
#   make binpkg-reuse-report COLD=cold.log WARM=warm.log COLD_WALL=3h WARM_WALL=40m
# _binpkg_shq: single-quote a value for the shell, so a value holding a double quote, a
# single quote, a backtick or a $(...) cannot break out of the command line. EVERY value the
# recipe reads goes through it, and the usage check is make-level (no shell sees the raw
# value). make's own variable expansion still applies to a command-line value ($(VAR) in it is
# expanded, a $(shell ...) in it is run by make itself): that is make, not this target.
_binpkg_shq = '$(subst ','\'',$(1))'
_binpkg_opt = $(if $($(2)),$(1) $(call _binpkg_shq,$($(2))))
.PHONY: binpkg-reuse-report
binpkg-reuse-report: ## compile-once speedup from two build logs (COLD=<log> WARM=<log> [COLD_WALL= WARM_WALL= MIN_REUSE= MIN_HIT_RATE=]); see docs/BINPKG-MEASUREMENT-PLAN.md
	$(if $(and $(COLD),$(WARM)),,$(error usage: make binpkg-reuse-report COLD=<cold build log> WARM=<warm build log> [COLD_WALL=3h WARM_WALL=40m MIN_REUSE=90 MIN_HIT_RATE=95]))
	python3 -I scripts/binpkg-reuse-report.py $(call _binpkg_opt,--cold,COLD) $(call _binpkg_opt,--warm,WARM) \
	  $(call _binpkg_opt,--cold-wall,COLD_WALL) $(call _binpkg_opt,--warm-wall,WARM_WALL) \
	  $(call _binpkg_opt,--min-reuse,MIN_REUSE) $(call _binpkg_opt,--min-hit-rate,MIN_HIT_RATE)

# binpkg-reuse-report-check: the harness's own hermetic test (synthetic fixture logs and real-log excerpts).
.PHONY: binpkg-reuse-report-check
binpkg-reuse-report-check: ## test the compile-once measurement harness against synthetic fixture logs and real-log excerpts
	bash tests/scripts/test-binpkg-reuse-report.sh

# btf-kconfig-resolve-check: resolve the x86 kernel fragment against a REAL kernel source tree and read BTF back
# out of .config (needs gcc, make, flex, bison, pahole; exits 2 rather than skipping when KERNEL_TREE is empty, not a tree, or already configured in place).
KERNEL_TREE ?=
.PHONY: btf-kconfig-resolve-check
btf-kconfig-resolve-check: ## resolve the x86 kernel fragment against a real kernel tree (KERNEL_TREE=<clean tree>) and prove BTF survives olddefconfig
	bash tests/scripts/test-btf-kconfig-resolve.sh "$(KERNEL_TREE)"
