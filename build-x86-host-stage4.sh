#!/usr/bin/env bash
# build-x86-host-stage4.sh
# Build a hardened Gentoo amd64 stage4 + bootable ISO for the "hugmesh-host"
# node: a headless Kubernetes worker that joins the pki Pi control-plane and
# hosts ArgoCD + the hugmesh.games namespace + backend workloads, using a
# vendor-agnostic open GPU stack (Mesa/Vulkan) exposed to containers.
#
# NATIVE build — run on an amd64 Gentoo host (no crossdev). It chroots into the
# sysroot to emerge, so it needs root. Reuses the arch-agnostic specs/ (KEYS
# provisioning engine, OpenRC services, k8s config, GitOps payload) plus the
# amd64-specific specs-x86/.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SPECS_DIR="${SCRIPT_DIR}/specs-x86"      # amd64-specific specs
SHARED_SPECS="${SCRIPT_DIR}/specs"       # arch-agnostic specs (etc/, cluster/)

# SUPPLY-CHAIN: every remote artifact (Gentoo stage3 seed, headscale, tailscale)
# is checksum/signature-verified through the SHARED, audited download-verification
# implementation instead of trusting a bare `curl`. See scripts/_download-lib.sh.
# (Same wiring as build-rpi5/frite/jetson-stage4.sh — the x86 builder was the last
# one still trusting unverified downloads; CRYPTO-AUDIT.md supply-chain section.)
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
# THE role vocabulary — canonical tokens, the permanent input aliases, the hostname
# defaults and the keys profiles, declared ONCE for every builder and for the Studio.
# See scripts/_roles-lib.sh for why the long spelling won and why `+`/`_` are gone.
# shellcheck source=scripts/_roles-lib.sh
source "${SCRIPT_DIR}/scripts/_roles-lib.sh"
# Host-safety guard. Unlike the ARM builders this script seeds NO host
# /etc/portage and runs no host emerge (its emerge/dracut calls are inside
# `chroot "${SYSROOT}"` heredocs, so they mutate the sysroot, not /). It is here
# ONLY for hostguard_require_host_tools: a native run must not warn-and-silently
# drop a requested artifact hours in. See scripts/_host-guard-lib.sh.
# shellcheck source=scripts/_host-guard-lib.sh
source "${SCRIPT_DIR}/scripts/_host-guard-lib.sh"
# Greeter SSO login path for the client roles (desktop_sso_bake / desktop_sso_verify):
# the lightdm PAM stack with the device-flow helper, the greeter hint, and the baked
# desktop-governance templates. --skip-sso / --no-sso bake it OFF (the greeter says
# so); this is what makes SKIP_SSO do something. See scripts/_desktop-sso-lib.sh.
# shellcheck source=scripts/_desktop-sso-lib.sh
source "${SCRIPT_DIR}/scripts/_desktop-sso-lib.sh"
# Per-board binpkg-pool fingerprint guard (shared-binpkg track): the load-bearing
# SIGILL safety net over directory isolation — REFUSES --usepkg reuse of a pool
# whose (CHOST + exact CFLAGS/-mcpu + profile) fingerprint != this build's.
# shellcheck source=scripts/_binpkg-pool-lib.sh
source "${SCRIPT_DIR}/scripts/_binpkg-pool-lib.sh"
# Shared build-asset root (stage3 seed cache + fleet distfiles + per-BOARD binpkg
# pool) and its flock discipline — the ONE resolver every builder uses. See
# scripts/_shared-assets-lib.sh and docs/SHARED-BINPKG.md.
# shellcheck source=scripts/_shared-assets-lib.sh
source "${SCRIPT_DIR}/scripts/_shared-assets-lib.sh"
# What a --resume must check before it reuses a build system (ownership, the
# seed it came from, its stripped static libraries, a link test) and how mounts
# under the build system are listed and cleared (#659). Shared with the rpi5
# builder. See scripts/_builder-resume-lib.sh.
# shellcheck source=scripts/_builder-resume-lib.sh
source "${SCRIPT_DIR}/scripts/_builder-resume-lib.sh"
# Signed-kernel artifact cache (G4): a kernel+modules+initramfs+UKI set is reusable
# across images of the SAME board when board+kernel version+config digest+SIGNING KEY
# FINGERPRINT all match. The key fingerprint is in the cache key so a re-keyed fleet
# misses instead of silently reusing artifacts signed by a retired key.
# shellcheck source=scripts/_kernel-cache-lib.sh
source "${SCRIPT_DIR}/scripts/_kernel-cache-lib.sh"
# OPTIONAL-SERVICE gate: gate_optional_services() + every _opt_* helper/renderer
# (prune, ConfigMap + 13a ApplicationSet install flags, OptionalService CR seed,
# the anubis ENV decision and the public-ingress PoW reroute). ONE definition
# shared with build-rpi5-stage4.sh. This file previously carried its own copy,
# which was MISSING the 13a flag render and the anubis handling entirely, and ran
# the edge-ai-analysis dependsOn guard BEFORE EXCLUDE_SERVICES subtracted. See
# the lib header for the observed symptoms of all three.
# shellcheck source=scripts/_optional-services-lib.sh
source "${SCRIPT_DIR}/scripts/_optional-services-lib.sh"
# shellcheck source=scripts/_prod-gate-lib.sh
source "${SCRIPT_DIR}/scripts/_prod-gate-lib.sh"
# Seed-derived PYTHON_TARGETS/PYTHON_SINGLE_TARGET (pt_apply_seed_targets).
# A frozen python3_NN literal is a BUG — see docs/PYTHON-TARGETS-SEED-DRIFT.md.
# shellcheck source=scripts/_python-targets-lib.sh
source "${SCRIPT_DIR}/scripts/_python-targets-lib.sh"
# shellcheck source=scripts/_portage-config-lib.sh
source "${SCRIPT_DIR}/scripts/_portage-config-lib.sh"
# The Studio Desktop step (sessions, default session, VIDEO_CARDS override, extra
# local accounts, Flatpak apps, Python targets, portage overlay). Every DC_* knob
# defaults to "emit nothing". shellcheck source=scripts/_desktop-config-lib.sh
source "${SCRIPT_DIR}/scripts/_desktop-config-lib.sh"
# shellcheck source=scripts/_extra-drivers-lib.sh
source "${SCRIPT_DIR}/scripts/_extra-drivers-lib.sh"
# ── BEGIN shared block: SELinux node-policy lib ───────────────────────────────
# shellcheck source=scripts/_selinux-policy-lib.sh
source "${SCRIPT_DIR}/scripts/_selinux-policy-lib.sh"
# Whether this image carries SELinux, worded the same in every build summary and
# in publish-manifest.json (riscv64 ships "no SELinux"; hugmesh-generator#1059).
source "${SCRIPT_DIR}/scripts/_selinux-posture-lib.sh"
# ── END shared block: SELinux node-policy lib ─────────────────────────────────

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

# ── Defaults ───────────────────────────────────────────────────────
WORK_DIR=""
# Per-arch build subdirectory under WORK_DIR. The heavy, ARCH-SPECIFIC build
# tree (sysroot, ISO staging, distfiles, pkgdir, seed/binary downloads) lives
# under WORK_DIR/${BUILD_SUBDIR} so the amd64 (x86) and aarch64 (Pi) builds NEVER
# share a sysroot when they run against the same WORK_DIR (e.g. build-all-roles).
# Override with --build-subdir NAME or BUILD_SUBDIR=NAME in the env. The finished
# PRODUCTS (.img/.iso/.fs.tar.xz/stage4/keys-*) still land in WORK_DIR itself.
BUILD_SUBDIR="${BUILD_SUBDIR:-snap-build-x86}"
JOBS="$(nproc)"
REL_VERSION="2026.0"
HOSTNAME=""
HOSTNAME_SET=false      # true once -H/--hostname is given (role defaults defer to it)
ROLE="backend-gpu"     # default role. RE-SPELLED, never re-pointed: this is the same
                       # image the old `be+gpu` default built. `be+gpu` and the older
                       # `host` are still accepted (scripts/_roles-lib.sh aliases).
GPU=true               # derived from ROLE below; gates Mesa/Vulkan + DRM kernel + VIDEO_CARDS
# EARLY default (bug fix): the real value is derived from ROLE much further down
# (the "Validate role" section), but the opt-in guards for --with-tor /
# --with-character-studio / --with-edge-ai-tts run BEFORE that derivation and test
# ${ROLE_CLIENT} under `set -u` — leaving it undeclared here made any of those three
# flags hard-crash with "ROLE_CLIENT: unbound variable" on every role. The
# derivation below still runs and is still authoritative; this is just the bound
# default so the early guards can read it.
ROLE_CLIENT=false
# ── CLIENT (person-device) image config — see docs/CLIENT-IMAGES.md (FD-04..09) ──
# A client is a person's DESKTOP that joins the mesh + runs the platform UI, NOT a
# k8s node. The device-class role arms (laptop|chromebook|desktop) set ROLE_CLIENT.
PERSON_ROLE=""         # FD-08 identity role for client images: user|mod|admin|superadmin
DOMAINS=""             # FD-08 domain tie (comma/space separated; first = primary domain)
DESKTOP="thin"         # client desktop weight: thin (LXDE/openbox) | full (heavier DE)
DESKTOP_SET=false      # true once --desktop is given — role arms may default the weight
                       # ONLY when the operator said nothing (mirrors HOSTNAME_SET); an
                       # explicit flag is never silently overridden (it either wins, or
                       # a weight-pinning role name hard-errors on the contradiction)
CLUSTER_DOMAIN="hugmesh.net"
CLUSTER_DOMAIN_SET=false   # true once --cluster-domain is given (an explicit value is never re-derived)
# Orchestration superdomain (WS-SUPER-B): the mesh control plane's MagicDNS suffix that
# every node joins. "" = builder default (legacy byte-identical: no marker, headscale keeps
# its checked-in headnet.internal base_domain). The Studio emits --superdomain <effective>
# only for MESH builds. PERMANENTLY INTERNAL — never the go-live public apex (that stays
# CLUSTER_DOMAIN); this flag is the authoritative on-image bake, the KEYS/provision channel
# handles the secret side.
SUPERDOMAIN=""
BRAND="hugmesh"
BRAND_TITLE="HugMesh Systems"
ORG="hugmesh"
# Games portal domain. DEFAULT serves games as a SUBDOMAIN of the primary domain
# (games.<CLUSTER_DOMAIN>) until the real .games TLD is obtained; flip to the TLD
# later with GAMES_DOMAIN=<brand>.games. The default literal "games.hugmesh.net"
# composes with rebrand_sysroot (its hugmesh.net->CLUSTER_DOMAIN rule turns
# it into games.<CLUSTER_DOMAIN>); a custom value is rebrand-neutral. Drives the
# games host + OIDC issuer/redirects via parameterize_games_domain(). See
# docs/OPTIONAL-SERVICES.md.
GAMES_DOMAIN="games.hugmesh.net"
# ── DEFAULT-INCLUSION POLICY (user 2026-06-17) — mirrors build-rpi5-stage4.sh ──
# USER_LEVEL_SERVICES is the SINGLE source-of-truth set of user-level OPTIONAL
# slugs (matches specs/cluster/optional-services.yaml; excludes the non-user-level
# infra slugs egress-vpn / tor / workloadConsole / anubis). It is what
# OPTIONAL_SERVICES=all / --all-services expands to.
USER_LEVEL_SERVICES="akkoma tuwunel phpbb games owncast tube character-studio character-forge home"
# ── The FULL registry mirror, for FAIL-CLOSED slug validation (2026-08-26) ────
# Until this landed, --optional-services took ANY string. The selection is only
# ever consumed by `_opt_selected` (a bare string compare inside
# gate_optional_services' hardcoded slug loop), so a slug that is not in that loop
# simply never matches anything: `--optional-services akoma` (one k) built an image
# with NO Akkoma and printed nothing, and `--optional-services metrics-server`
# looked accepted while gating nothing at all. Its sibling knob MANAGED_SERVICES
# has failed closed on an unknown id since it shipped (validate_managed_services /
# _mgd_die); this is that same treatment for the optional-services path.
#
# All THREE lists MIRROR specs/cluster/optional-services.yaml and are asserted
# set-equal against it by tests/stack/test-optional-services-exclude.sh, so they
# cannot rot into a comment:
#   KNOWN_OPTIONAL_SERVICES      = every `slug:` in the registry (spec.services).
#   GATED_OPTIONAL_SERVICES      = the subset whose registry row has `gate:` != none,
#                                  i.e. the ones something reads SOMEWHERE.
#   SELECTABLE_OPTIONAL_SERVICES = the subset whose registry row lists x86 in its
#                                  `buildGate:` column — the ones THIS builder
#                                  actually reads out of OPTIONAL_SERVICES.
#
# SELECTABLE, not GATED, is what --optional-services must gate on, and the gap
# between the two is not academic. `gate: runtime` says IN AS MANY WORDS that a
# row has no build-time consumer: coturn/meshbridge are turned on by flipping
# their key in the installed-services ConfigMap + the 13a element on a LIVE
# cluster, and no builder can bake them. anubis USED to be worse — it had a
# build-time consumer in build-rpi5-stage4.sh (_opt_anubis_installed) and NONE
# here, so a consumer set unioned over both builders reported it as gated when
# this builder would silently drop it. The shared-gate extraction closed that:
# _opt_anubis_installed now resolves here from scripts/_optional-services-lib.sh,
# anubis IS in this column, and the registry's buildGate: says [rpi5, x86].
# Gating on `gate: != none` still accepts coturn/meshbridge, which this script
# honours nowhere, so SELECTABLE stays strictly narrower than GATED. Each refusal
# below names the reason and the lever that DOES work.
KNOWN_OPTIONAL_SERVICES="akkoma tuwunel phpbb games tube owncast character-studio character-forge edge-ai edge-ai-analysis edge-ai-tts assistant coturn meshbridge egress-vpn tor workloadConsole catalogFrontDoor headwind attestation-server anubis metrics-server keda kyverno observability service-catalog-builder optional-services-operator home"
GATED_OPTIONAL_SERVICES="akkoma tuwunel phpbb games tube owncast character-studio character-forge home edge-ai edge-ai-analysis edge-ai-tts assistant coturn meshbridge egress-vpn tor workloadConsole catalogFrontDoor headwind attestation-server anubis"
SELECTABLE_OPTIONAL_SERVICES="akkoma tuwunel phpbb games tube owncast character-studio character-forge home edge-ai edge-ai-analysis edge-ai-tts assistant egress-vpn tor workloadConsole catalogFrontDoor headwind attestation-server anubis"
# DESELECTABLE_OPTIONAL_SERVICES = the subset for which the `-<slug>`/`no-<slug>`
# EXPLICIT-DESELECT spelling has a real consumer. Exactly one slug does, and the
# reason is structural rather than historical: the spelling is read ONLY by
# _opt_anubis_installed(), because anubis is the ONLY slug whose install decision
# is ENV-conditional (prod-on/test-off) instead of plain presence. For every other
# slug, absence from OPTIONAL_SERVICES already means "off", so `-games` matches no
# arm and is dropped on the floor — on BOTH builders, not just this one.
# Asserted set-equal to the slugs scripts/_optional-services-lib.sh really passes
# to _opt_explicitly_deselected, so it cannot rot into a comment.
DESELECTABLE_OPTIONAL_SERVICES="anubis"
# OPTIONAL services selected on this image (subset of USER_LEVEL_SERVICES).
#   DEFAULT-ON  (the built-in default when NO selection is given): akkoma tuwunel phpbb.
#   DEFAULT-OFF (must be specifically added): games owncast tube character-studio
#   character-forge.
# FULL-SET sentinel: OPTIONAL_SERVICES=all (or --all-services) expands to EVERY
# user-level slug (USER_LEVEL_SERVICES) just before EXCLUDE_SERVICES subtracts, so
# `all` + EXCLUDE_SERVICES="games" still drops games. GAMES IS OPT-IN / OFF BY
# DEFAULT — the games subdomain (games.<CLUSTER_DOMAIN>), casdoor-games and the
# games app-store are baked ONLY when games is explicitly selected (--enable-games
# / ENABLE_GAMES=true, by listing 'games' in --optional-services, or via 'all').
# brand.conf narrows; --optional-services overrides both (built-in < brand.conf <
# flag). Each unselected slug is pruned from the baked GitOps tree by
# gate_optional_services(). See specs/cluster/optional-services.yaml.
OPTIONAL_SERVICES="${OPTIONAL_SERVICES:-akkoma tuwunel phpbb}"
# EXCLUDE_SERVICES — the SUBTRACTIVE build-time exclusion knob (brand.conf /
# --exclude-services). Any user-level slug listed here is REMOVED from the final
# selection AFTER all positive sources (built-in default, brand.conf
# OPTIONAL_SERVICES, --optional-services, the games/edge-ai/tor/character-studio
# opt-ins) are resolved, so it is pruned from the baked tree by
# gate_optional_services no matter how it got selected. This is the one knob that
# can turn OFF an on-by-default service (akkoma/tuwunel/phpbb) without having to
# re-enumerate the whole positive list. Whitespace/comma separated.
# Example (brand.conf): EXCLUDE_SERVICES="phpbb tuwunel"  (forum-less + Matrix-less).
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
# Games opt-in toggle. --enable-games or ENABLE_GAMES=true folds 'games' into
# OPTIONAL_SERVICES (post-arg-parse, idempotent), baking the games subdomain.
ENABLE_GAMES="${ENABLE_GAMES:-false}"
# ── Build ENV selector (BAKED into the image) ──────────────────────
# test (DEFAULT, local-first/safe): LAN-only — cluster wildcard DNS ON, the
#   go-live cloudflared/external-dns/ACME app is PRUNED from the baked apps/,
#   OAuth/SMTP/Cloudflare optional/absent. Internal cluster-CA TLS only.
# prod: bakes the REAL public domain — public DNS / Cloudflare, ACME ALLOWED on
#   top of the internal CA, OAuth/SMTP/Cloudflare expected from the keys USB. The
#   build prints a LOUD announced banner because it bakes the real domain.
# The chosen ENV is written to /etc/hugmesh/env and gates which ArgoCD apps
# survive in the baked /var/lib/hugmesh/cluster/apps tree (gate_env_apps).
ENV="test"
# ── Release-state selector (BAKED into the image, gates gate_env_apps()/
# bake_host_firewall() ingress+firewall posture) ────────────────────
# internal (DEFAULT, safe): public ingress-nginx pruned, gateways forced to
#   the nginx-internal class, tier-ingress NetworkPolicy admits only
#   ingress-nginx-internal, host nftables firewall drops inbound 80/443 from
#   outside the tailnet unless /etc/hugmesh/go-live exists.
# public: the above restrictions are lifted (rebuild-time go-live).
RELEASE_STATE="internal"
# Pinned first-party release tag for ENV=prod. The prod tag-rewrite in
# gate_env_apps replaces every floating `:dev` first-party image tag with this,
# and prod_gate_pin_served_images pins every floating first-party image the live
# cluster serves from git (newTag main/beta/latest, chart image.tag) to it (#530).
# No default: an ENV=prod build must name one (--release-tag), e.g. 0.5.0-beta.1.
RELEASE_TAG="${RELEASE_TAG:-}"
CONFIG_FILE=""
TIMEZONE="UTC"
DEFAULT_USER="snap"
DEFAULT_USER_PASS="hugmesh"
ROOT_PASS="hugmesh"
SEED_STAGE3_URL="https://distfiles.gentoo.org/releases/amd64/autobuilds/latest-stage3-amd64-hardened-openrc.txt"
HEADSCALE_VERSION="0.23.0"
# Opt-in: ALSO list Tailscale's public DERP map in headscale. Default OFF: the pki
# node's headscale runs its embedded relay only, so the mesh starts and relays
# offline (docs/HEADSCALE-DERP.md). --headscale-public-derp or env/brand.conf
# HEADSCALE_PUBLIC_DERP=true bakes /etc/hugmesh/headscale-public-derp.
HEADSCALE_PUBLIC_DERP="${HEADSCALE_PUBLIC_DERP:-false}"
TAILSCALE_VERSION="1.78.1"
SKIP_MESH=false
SKIP_TAILSCALE=false
# --with-tailscale / --no-tailscale and --with-sso / --no-sso are EXPLICIT user
# overrides that win over a role's default posture (e.g. a standalone desktop
# defaults mesh+SSO OFF, but --with-tailscale/--with-sso force them back ON).
# Empty = "use the role default"; 'on'/'off' = the user chose explicitly.
MESH_FORCED=""
SSO_FORCED=""
# --sso-issuer URL: the IdP the greeter SSO sign-in uses (https only). Default
# https://id.<cluster domain>. Implies --with-sso; conflicts with --no-sso.
SSO_ISSUER=""
SKIP_KERNEL=false
SKIP_CLEAN=false
RESUME=false
FROM_STEP=""          # --from-step: rerun from a late step (X86_LATE_STEPS)
# ── Radio attack surface (hardened posture; Wi-Fi is ON for a desktop) ───
# ENABLE_WIFI=auto (default): ON for a person-device desktop (a user has to join Wi-Fi from the
# tray), OFF for every node role. ENABLE_WIFI=false locks it off (brand.conf / Studio) on a desktop too.
# Bluetooth stays OFF unless enabled. For an OFF radio, at first boot
# rfkill blocks both radios, their kernel modules are blacklisted, and no wifi/
# bluetooth service is enabled. ETHERNET + the Tailscale tailnet are UNAFFECTED
# (NetworkManager still manages wired; tailscaled still runs). Re-enable per build
# with ENABLE_WIFI=true / ENABLE_BLUETOOTH=true (env/brand.conf) or the
# --enable-wifi / --enable-bluetooth flags. Precedence: built-in (false) <
# brand.conf < CLI flag.
ENABLE_WIFI="${ENABLE_WIFI:-auto}"   # auto = ON for a desktop (person-device) image, OFF for every other role; true/false force it (brand.conf / Studio lock)
ENABLE_BLUETOOTH="${ENABLE_BLUETOOTH:-false}"
# Root SSH login is DISABLED by default (hardened posture: PermitRootLogin no +
# locked root). Opt back in per build with --permit-root-login yes|prohibit-password
# (env/brand.conf: PERMIT_ROOT_LOGIN). The non-root KEYS admin user stays the entry point.
PERMIT_ROOT_LOGIN="${PERMIT_ROOT_LOGIN:-no}"
# ── Mesh-node identity provider (I6; docs/IDENTITY-PROVIDERS.md) ─────────────
# casdoor (the NATIVE DEFAULT) changes NOTHING — every sysroot byte is identical
# to before the axis existed. --idp entra|aws|oidc (+ --idp-issuer/--idp-client-id
# [--idp-jwks]) switches token VALIDATION to an external OIDC provider:
#   (a) bake /etc/hugmesh/idp.conf (provider/issuer/client_id/jwks_uri, 0644,
#       PUBLIC identifiers only — never a secret),
#   (b) an idp-aware pass AFTER rebrand_sysroot rewrites the baked tree's
#       https://id.<CLUSTER_DOMAIN> issuer literals + in-cluster JWKS pins,
#   (c) the built-in Casdoor ArgoCD apps/manifests are gated OUT of the tree,
#   (d) README-IDP.md states honestly what does NOT work externally (native
#       /bff/login, MFA stamping, roles/groups model, signup-gate, role-sync).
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
# ── Artifact selection (mirrors rpi5): .img is now the DEFAULT deliverable ──
BUILD_IMG=true          # produce the flashable raw .img (DEFAULT)
ROOT_MiB=8192           # ext4 root partition size in the .img (growroot expands it on first boot)
IMG_SIZE_SET=false      # true once --img-size is given, so the client auto-bump below defers to it
GROW_POLICY="fill"      # first-boot grow policy baked into /etc/growfs.conf: fill|none|<size>
COMPRESS_IMG=false      # xz-compress the finished .img (preset: COMPRESS_LEVEL)
COMPRESS_LEVEL=9        # xz preset --compress uses (0-9); --compress-level N
LIVE_ISO=true           # self-booting live squashfs ISO (DEFAULT; --no-live-iso to skip)
INSTALLER_ISO=false     # stage4 + install-x86.sh data ISO (opt-in: --installer-iso)
BUILD_TAR=true          # also emit the mounted-filesystem tarball (.fs.tar.xz)
# --print-plan: resolve + validate everything, print the machine-greppable build
# plan (one PLAN_KEY=VALUE per line) and exit 0 BEFORE any mutation (no root, no
# disk writes, no network — it runs BEFORE the run-as-root gate). The CLI/make/
# menu/Studio channels + the build-matrix harness (tests/build-matrix/check.sh)
# verify every role/flag combo through it. Secrets are printed as REDACTED.
PRINT_PLAN=false

# ── STANDALONE hardened desktop (no mesh / no SSO / local login) ─────────────
# A STANDALONE desktop is a self-contained personal workstation, NOT a mesh
# client and NOT a k8s node: NO headscale/tailscale, NO Casdoor/OIDC SSO login,
# NO cluster GitOps tree. It boots straight to a lightdm greeter where a NORMAL
# LOCAL USER logs in with a password set at build time (--local-pass, hashed
# here with a salted crypt(3) KDF and never baked in plaintext). The two named
# role arms `standalone-thin` (LXDE) and `standalone-thick` (the most-capable
# Plasma workstation) preset this posture; the flags below also compose onto the
# laptop/chromebook/desktop client roles. See docs/STANDALONE-DESKTOP.md.
STANDALONE=false        # --standalone : self-contained desktop (no mesh/SSO/k8s)
SKIP_SSO=false          # --skip-sso   : drop the Casdoor/OIDC desktop SSO login
                        #   (orthogonal — works on any client role; auto-on for standalone)
CAPABLE=false           # --capable : pull the "most capable" Plasma desktop set
                        #   (packages-desktop-capable.list); auto-on for standalone-thick
HEAVY_FROM_SOURCE=false # --compile-heavy-apps : compile firefox/thunderbird/libreoffice from
                        #   source instead of the default prebuilt -bin twins
                        #   (specs-x86/portage/heavy-apps-bin.map)
LOCAL_USER=""           # --local-user NAME : the standalone local login account
LOCAL_USER_PASS=""      # --local-pass PASS : plaintext; hashed at build, never baked raw
LOCAL_PASS_FILE=""      # --local-pass-file FILE : the same password read from a file (keeps it off argv)
LOCAL_ADMIN=false       # --local-admin : the local login account is an administrator (sudo); without it, it is not, on ANY image
# ── UNAFFILIATED plain desktop (a standalone with ZERO HugMesh affiliation) ──
# Everything --standalone drops, PLUS: neutral identity strings through the whole
# boot/installer chain (GRUB titles, ISO volids, UKI name, installer text — all
# derived from a forced neutral brand), NO hugmesh-* helper tools/services, NO
# /etc/hugmesh marker tree (the functional home.conf moves to a neutral path),
# NO bundled generator source or brand-repo templates, and NO k8s/mesh package
# payload or config remnants. The result is a plain hardened Gentoo desktop.
# Preset by the `standalone-unaffiliated` role arm; composable onto any client/
# standalone role with --unaffiliated. Brand-IDENTITY (--brand/--brand-title/--org/
# --brand-logo/--brand-locked), seed-code, mesh and SSO flags CONFLICT with it (hard
# error). The LOOK flags (--theme/--branding-dir/--wallpaper/--grub-background/
# --grub-theme/--login-background/--accent-color/--color-scheme) do NOT: since the
# 2026-08-26 "split identity from look" decision they are allowed and are baked under
# neutral names — unaffiliated means no brand IDENTITY, not no wallpaper.
UNAFFILIATED=false      # --unaffiliated : plain Gentoo desktop, no HugMesh affiliation
MEDIA_DATA_FORCED=""    # ''|on|off — tracks an explicit --media-data/--no-media-data
                        #   (unaffiliated defaults media-data OFF unless forced on)
# ── user package deltas (--packages-add / --packages-drop) ─────────────────────
# Space-separated Portage atoms threaded from the Studio/worklist on top of the
# role's derived default set. Adds are appended to the resolved set; drops are a
# final grep -vE over it (NEVER emerge --exclude / INSTALL_MASK, which also strip
# transitive deps). Atom charset is validated up front and a tier-1 mandatory atom
# may never be dropped (Decision #5).
PACKAGES_ADD=""
PACKAGES_DROP=""
# --pretend-only : the Studio Desktop step's "Check with emerge --pretend". Runs
# everything up to the payload emerge (seed, specs, overlay, make.conf, Python
# targets), asks the resolver once (scripts/_pretend-lib.sh) and exits 0 clean /
# 3 needs changes / 1 error. Merges, writes and packages NOTHING. Use its own
# --build-subdir: the sysroot is a throwaway and is never an image.
PRETEND_ONLY=false
# ── GPU driver matrix (--gpu-driver) — all common cards, FREE drivers default ──
# FREE drivers (open, no EULA, hardened) are the default. Only NVIDIA has a
# proprietary DISPLAY driver; AMD/Intel "pro" = the open display driver + the
# vendor's proprietary/closed compute + Vulkan stack. Values:
#   all-free    : open Mesa for ALL vendors (amdgpu radeonsi radeon intel iris nouveau) —
#                 works on any GPU. DEFAULT. (Includes the FREE NVIDIA driver, nouveau.)
#   nvidia-free : open NVIDIA only (nouveau).
#   nvidia      : NVIDIA proprietary (x11-drivers/nvidia-drivers, NVIDIA-r2 EULA;
#                 nouveau blacklisted). CUDA optional (--nvidia-cuda).
#   amd-free    : open AMD (amdgpu/radeonsi/radeon).            (alias: ati-free)
#   amd-pro     : open AMD display + amdgpu-pro Vulkan + OpenCL. (alias: ati-pro; EULA)
#   intel-free  : open Intel (i915/iris).
#   intel-pro   : open Intel display + intel-compute-runtime + media stack.
#   none        : no GPU stack (headless).
GPU_DRIVER=""           # --gpu-driver VALUE (default resolves to all-free on a GPU role)
NVIDIA_CUDA=false       # --nvidia-cuda : also bake dev-util/nvidia-cuda-toolkit (nvidia proprietary only)
# ── Edge-AI inference node (GPU model API served to the mesh) ────────────────
# The edge-ai role bakes a GPU inference node and AUTO-SELECTS the edge-ai cluster
# service (Ollama, OpenAI-compatible /v1 API on :11434, scheduled via the nvidia
# device plugin). --with-edge-ai folds the service onto any GPU k8s role (backend-gpu /
# omnibus); --no-edge-ai strips it. The model LIBRARY (catalog/preload/runtime/
# serving knobs) is the edge-ai-models ConfigMap, retunable per-domain.
EDGE_AI=false           # the edge-ai NODE role (GPU + CUDA + inference service auto-on)
WANT_EDGE_AI=""         # tri-state: ""=role-default, true=--with-edge-ai, false=--no-edge-ai
EDGE_AI_RUNTIME="ollama"   # --edge-ai-runtime : ollama | vllm
EDGE_AI_MODELS=""          # --edge-ai-models  : comma list of models to PRELOAD (patches the ConfigMap)
EDGE_AI_MODEL_DEFAULT=""   # --edge-ai-model-default : default model when an OpenAI request omits one
WANT_EDGE_AI_ANALYSIS=""   # --with-edge-ai-analysis : also bake the analysis API (separate image; dependsOn edge-ai)
WANT_ASSISTANT=""          # --with-assistant : also bake the AI chat web app (dependsOn edge-ai)
# edge-ai-tts is CPU-only + self-contained (baked-in voice model, no upstream call),
# so — UNLIKE edge-ai-analysis — it has NO dependsOn edge-ai and is NOT folded by
# --with-edge-ai; it is its own independent tri-state (--with-edge-ai-tts / --no-edge-ai-tts).
WANT_EDGE_AI_TTS=""        # tri-state: ""=off (DEFAULT-OFF), true=--with-edge-ai-tts, false=--no-edge-ai-tts
# ── Root full-disk encryption (LUKS2) for the INSTALLED system ───────────────
# The installer (install-x86.sh) LUKS2-encrypts the target root and PROMPTS for
# a system root-unlock passphrase at install time (distinct from the user login
# password). The passphrase is NEVER baked into any artifact. --luks-pass is an
# OPTIONAL unattended-install convenience that writes a 0600 passphrase file into
# the installer tree only (loudly warned). Live ISO / .img / .fs.tar.xz stay
# plaintext (ephemeral / flashed); FDE is applied at INSTALL.
ENCRYPT_ROOT=false      # --encrypt-root : installer LUKS2-encrypts the target root
LUKS_PASS=""            # --luks-pass / --root-unlock-pass : optional unattended passphrase
LUKS_PASS_FILE=""      # --luks-pass-file FILE : the same passphrase read from a file (keeps it off argv)
# ── Optional extra unlock factor (keyfile or FIDO2/YubiKey) ──────────────────
# Either may unlock BOOT (an extra LUKS2 keyslot) or LOGIN (a PAM factor). The
# heavy enrollment that needs the physical device happens at install/first boot;
# the build just generates the keyfile artifact + wires the installer hooks.
UNLOCK_KEYFILE=""       # --unlock-keyfile boot|login : generate a keyfile unlock factor
UNLOCK_YUBIKEY=""       # --unlock-yubikey boot|login : enroll a FIDO2/YubiKey factor
# ── Seed-from-running-system + home-directory archive (optional) ─────────────
SEED_PACKAGES_FROM=""   # --seed-packages-from FILE : extra package list appended to PKG_LISTS
INCLUDE_HOME_ARCHIVE="" # --include-home-archive FILE : bundle a $HOME tarball into the installer ISO
# ── Home directory: provisioning mode + optional per-user ecryptfs + stack code ─
# --home-mode create : firstboot makes a fresh home for the local user (default
#                      when no archive is given).
# --home-mode adopt  : the installed system USES an existing home that already
#                      lives on a device (this host's separate /home partition,
#                      or an attached USB) — the installer mounts it at /home and
#                      does NOT format it, so an existing ecryptfs Private survives.
#                      Requires --home-device LABEL=…|UUID=…|/dev/….
# --home-mode archive: the installer unpacks a bundled $HOME tarball
#                      (--include-home-archive) into the user's home (default when
#                      an archive IS given). Good for a laptop with no data disk.
# --home-mode restore: the installer/firstboot decrypts + unpacks an ENCRYPTED,
#                      compressed FULL-home backup (config + documents + media —
#                      everything but build/cache cruft) from a USB or path. Make
#                      the backup with scripts/archive-home.sh --full --encrypt;
#                      point at it with --home-backup FILE|auto (auto = detect the
#                      marker file on any attached USB). Restores onto the same host
#                      or a separate one.
# --home-encrypted   : layer per-user ecryptfs (login-password-unwrapped) ON TOP of
#                      the LUKS2 full-disk root — the same posture as this host.
HOME_MODE=""
HOME_DEVICE=""
HOME_BACKUP=""          # --home-backup FILE|auto : for --home-mode restore, the
                        # encrypted full-home backup (auto = detect on attached USB)
HOME_ENCRYPTED=false
# --home-seed-code none|repos|stack|mesh : drop the whole HugMesh source tree +
# a docker-compose runner into ~/hugmesh-stack so the box can run the entire
# stack dockerized (stack) or join an existing tailnet as a dockerized mesh node
# (mesh); 'repos' is just the code. --home-seed-code-from is where to source it
# (a dir like this host's GitHub checkout, or a .tar.* — default: clone at runtime).
HOME_SEED_CODE="none"
HOME_SEED_CODE_FROM=""
# --distdir DIR : reuse a Gentoo distfiles cache from a mounted drive instead of
# re-downloading sources. Empty = auto-detect (top level of /media/*, common
# portage dirs); set explicitly to force one. Speeds rebuilds / enables offline.
DISTDIR_SRC=""
# --shared-assets DIR / --no-shared-assets (env: HUGMESH_SHARED_ASSETS): the fleet's
# SHARED build-asset root. On x86 it supplies the stage3 SEED cache (one amd64
# tarball for every build instead of one per BUILD_SUBDIR), a read-only view of
# the fleet distfiles the cross builders populate, AND — issue #46 — the shared
# per-arch binpkg POOL (<root>/pkgdir/snap-build-x86). The chroot's PKGDIR is
# /var/cache/binpkgs (make.conf.tmpl); mount_chroot BIND-MOUNTS the shared pool
# there so every amd64 role reads/writes ONE pool (wave-1 measured 0% x86 reuse
# and 2,042 duplicate compiles because each wl-<id> sysroot held its own pool and
# was discarded). The two carve-outs that sharing needed are implemented, not
# waived: the Phase-8 clean re-checks the bind is DETACHED before touching
# var/cache/binpkgs (an rm -rf through it would empty the fleet's pool), and a
# --cached image COPIES the pool back in after the unmount so the embedded-cache
# promise still holds. Safety: same-arch sharing is fingerprint-guarded
# (sa_pool_guard: CHOST+CFLAGS+profile) and USE differences between roles are
# pruned per-package by --binpkg-respect-use=y (see docs/SHARED-BINPKG.md).
# Empty ⇒ "${WORK_DIR}/shared", already covered by the Makefile's -v $(WORK_DIR):/out.
SHARED_ASSETS_DIR="${HUGMESH_SHARED_ASSETS:-}"
SHARED_ASSETS_ENABLED=true
# --no-kernel-cache (env: HUGMESH_KERNEL_CACHE=off): opt out of the signed-kernel
# artifact cache under <shared-root>/kernel. Build-phase escape hatch, same class as
# --no-shared-assets: it never changes the ARTIFACT, only whether an identical kernel
# is recompiled and re-signed. See scripts/_kernel-cache-lib.sh.
KERNEL_CACHE_ENABLED=true
# --live-toram / --no-live-toram : the live ISO gets a "Copy to RAM (removable)"
# GRUB entry (rd.live.ram=1) so the whole live system caches into memory and the
# USB/DVD can be pulled after boot. Default ON.
LIVE_TORAM=true
# --installer-ui cli|ncurses|calamares|all : which installer front-ends the live/
# installer ISO offers as boot entries. 'calamares' = graphical Qt installer (like
# Ubuntu); 'ncurses' = whiptail menu; 'cli' = unattended/manual install-x86.sh.
# Empty = role default (standalone => all). Adds app-admin/calamares when graphical.
INSTALLER_UI=""
# --cached / --uncached : a CACHED ISO embeds the binpkg cache (+ distfiles) so the
# installed system can rebuild/extend packages OFFLINE and reinstall fast; UNCACHED
# is lean (no caches). Empty = uncached (default).
ISO_CACHED=false
# --packages-only : PREBUILD mode. Run the chroot payload emerge (populating PKGDIR
# under FEATURES=buildpkg) then exit 0 BEFORE Phase 6 (mesh) / kernel / image
# assembly. Emits NOTHING image-shaped — the only output is the binpkg pool a later
# per-role image build reuses via --usepkg (--resume into this same sysroot). This
# is a host/CI build-phase flag, NOT a Studio ImageConfig field (like --specs-dir).
PACKAGES_ONLY=false
# --allow-missing-packages : accept a KNOWINGLY degraded image. The payload emerge
# runs --keep-going so one unbuildable optional package can't throw away hours of
# work; the completeness gate after it then FAILS the build when any requested atom
# did not actually install (before this gate, such a build emitted a full set of
# "prod" artifacts silently missing packages — see the gate's comment). This flag
# downgrades that hard failure to a warning for the operator who genuinely wants
# the image anyway. Default OFF: a silent hole is the thing being fixed.
ALLOW_MISSING_PACKAGES=false
# --no-emerge-plan : skip the read-only `--pretend` plan-preview pass that runs
# before the @world and payload emerges (scripts/_emerge-plan-lib.sh). The pass
# is a SECOND full dependency resolution per planned group — real, unmeasured
# cost, see docs/EMERGE-PLAN-PREVIEW.md — whose only product is the Studio's
# up-front "packages that WILL be installed" list. Build-phase opt-out in the
# --allow-missing-packages class (never a Studio field); the emission itself is
# failure-tolerant either way (WARN + no plan, never an aborted build).
EMERGE_PLAN_ENABLED=true
# --bundle-source : ship the generator source in the image (BUNDLE_SOURCE_DIR) + a
# --bundle-source : ship the generator's TRACKED source in the image (BUNDLE_SOURCE_DIR) + a
# regenerate helper, so you can build a fresh customized ISO from the running desktop.
# Default ON for standalone (self-hosting appliance).
BUNDLE_SOURCE=""
# NOT under /usr/src: every artifact drops usr/src whole (it holds the built kernel tree
# and its module-signing PRIVATE key, see live_squash_excludes), so a bundle there
# reached no artifact at all. Not /usr/share/hugmesh/generator either: every host image
# already stages domain-reconcile's scripts there, which would make an unbundled image
# look bundled. specs/usr/sbin/hugmesh-regenerate reads this same path (pinned by
# tests/scripts/test-x86-live-root-pack.sh).
BUNDLE_SOURCE_DIR=/usr/share/hugmesh/generator-src
# ── Bundle-source helpers (tests/scripts/test-x86-live-root-pack.sh executes this block) ──
# --bundle-source ships the generator's TRACKED source, never "whatever sits in the
# checkout". A checkout in use holds gitignored secrets: keys-out/ (cluster CA key,
# vault token + secrets.json, keystore passwords.json, headscale OIDC secret),
# tests/stack/.tls-front/ca.key, .e2e-credentials, tests/stack/.mastodon.env,
# .stack-src/, local tool state, and a -w inside the checkout puts secureboot/sb.key there.
# The old `tar -C SCRIPT_DIR --exclude=./.git --exclude=./out .` copied all of them
# into every artifact built with the bundle (the Studio always asks for it).
#
# The file list is `git ls-files` (safe.directory pinned on the command line: the
# builder runs as root over a checkout another uid owns, and the docker backend mounts
# it at /src), or — in a tree that was itself bundled, where hugmesh-regenerate runs the
# builder and there is no .git — the manifest the previous bundle wrote. With neither,
# nothing is bundled (the preflight warns and drops it): no fallback ever tars the tree. Tracked files shaped like a key
# or credential (BUNDLE_DENY_RE, or a PEM private-key header under any name) are left
# out, and bundle_source_gate re-checks the STAGED tree, failing the build on a hit.
BUNDLE_MANIFEST=.hugmesh-bundle-files
BUNDLE_DENY_RE='(^|/)(\.git|keys-out|keys-(pki|backend|frontend|host)|vault-seed|\.stack-src|\.claude|\.tls-front|\.mesh-token|\.seed-e2e|tor-onion|secureboot)(/|$)|^out(/|$)|(^|/)\.e2e-credentials[^/]*$|(^|/)\.[^/]*env$|\.(key|pem|p12|pfx|jks|keystore|srl|csr)$|(^|/)signing_key[^/]*$|(^|/)(secrets|passwords|credentials)\.json$|(^|/)(keystore\.properties|dial_private_key|unseal-key|encryption-key|tunnel-token|cifs\.cred)$|(^|/)(ddns|vault)/token$|_(ed25519|ecdsa|rsa)$|(^|/)ssh_host_[^/]*_key(\.pub)?$'
BUNDLE_PEM_RE='^-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----'

# bundle_source_list <generator-dir> <out-file> — write the files to bundle (paths
# relative to the generator dir, NUL-separated) to <out-file>. Returns 1, saying why,
# when there is no trustworthy list or it does not carry the builder.
bundle_source_list() {
    local src="$1" out="$2" raw top f from n_drop=0
    local -a files=() keep=() pem=()
    local -A is_pem=()
    raw="$(mktemp)" || return 1
    top="$(git -c safe.directory="${src}" -C "${src}" rev-parse --show-toplevel 2>/dev/null)" || top=""
    if [ -n "${top}" ] && [ "$(cd "${top}" && pwd -P)" = "$(cd "${src}" && pwd -P)" ] \
        && git -c safe.directory="${src}" -C "${src}" ls-files -z > "${raw}" 2>/dev/null && [ -s "${raw}" ]; then
        from="git ls-files"
    elif [ -s "${src}/${BUNDLE_MANIFEST}" ] && [ ! -L "${src}/${BUNDLE_MANIFEST}" ]; then
        cp "${src}/${BUNDLE_MANIFEST}" "${raw}" || { rm -f "${raw}"; return 1; }
        from="${BUNDLE_MANIFEST}"
    else
        rm -f "${raw}"
        err "bundle-source: ${src} is neither a git checkout git can read (as $(id -un 2>/dev/null || id -u)) nor a bundled tree (${BUNDLE_MANIFEST}) — cannot tell its source from local secrets"
        return 1
    fi
    mapfile -d '' files < "${raw}"; rm -f "${raw}"
    for f in "${files[@]}"; do
        case "${f}" in ''|/*|..|../*|*/..|*/../*) continue ;; esac
        [ -L "${src}/${f}" ] || [ -f "${src}/${f}" ] || continue     # deleted in the tree, or a gitlink dir
        if [[ "${f}" =~ ${BUNDLE_DENY_RE} ]]; then n_drop=$((n_drop + 1)); continue; fi
        keep+=("${f}")
    done
    # A PEM private key under any name. Regular files only (-L skipped: a link's
    # target is not what ships); grep -a so a NUL byte cannot make grep skip a file.
    if [ "${#keep[@]}" -gt 0 ]; then
        raw="$(mktemp)" || return 1
        (cd "${src}" && for f in "${keep[@]}"; do [ -L "${f}" ] || printf '%s\0' "${f}"; done \
            | xargs -0 -r grep -a -l -Z -E -e "${BUNDLE_PEM_RE}" -- > "${raw}" 2>/dev/null) || true   # 123 = no file matched
        mapfile -d '' pem < "${raw}"; rm -f "${raw}"
        for f in "${pem[@]}"; do is_pem["${f}"]=1; done
    fi
    : > "${out}" || return 1
    for f in "${keep[@]}"; do
        [ -n "${is_pem[${f}]:-}" ] && { n_drop=$((n_drop + 1)); continue; }
        printf '%s\0' "${f}" >> "${out}"
    done
    grep -a -qzx 'build-x86-host-stage4.sh' "${out}" >/dev/null \
        || { err "bundle-source: the file list from ${from} does not carry build-x86-host-stage4.sh"; return 1; }
    info "bundle-source: $(tr -cd '\0' < "${out}" | wc -c) files from ${from}; ${n_drop} key/credential-shaped file(s) left out"
}

# bundle_source_gate <staged-dir> — fail-closed check of what ACTUALLY ships: no path
# matching BUNDLE_DENY_RE and no PEM private key under any name.
bundle_source_gate() {
    local dir="$1" lst rc=0 hits="" pemhits="" f
    [ -d "${dir}" ] || { err "bundle-source gate: ${dir} is missing"; return 1; }
    lst="$(cd "${dir}" && find . -mindepth 1 \( -type f -o -type l \) -print)" \
        || { err "bundle-source gate: cannot list ${dir}"; return 1; }
    while IFS= read -r f; do
        f="${f#./}"; [ -n "${f}" ] || continue
        [[ "${f}" =~ ${BUNDLE_DENY_RE} ]] && hits+="${f}"$'\n'
    done <<<"${lst}"
    pemhits="$(cd "${dir}" && grep -r -a -l -E -e "${BUNDLE_PEM_RE}" . 2>&1)" || rc=$?
    [ "${rc}" -le 1 ] || { err "bundle-source gate: could not read ${dir}: ${pemhits}"; return 1; }
    [ "${rc}" -eq 0 ] && hits+="${pemhits}"$'\n'
    hits="$(sed '/^$/d' <<<"${hits}")"
    if [ -n "${hits}" ]; then
        err "bundle-source gate: ${dir} carries key/credential files — refusing to ship them:"
        err "  ${hits//$'\n'/$'\n'  }"
        return 1
    fi
}
# ── end bundle-source helpers ──
# ── Desktop branding (boot screen / login / wallpaper / colours) ─────────────
# Composable across ALL desktop generations (standalone or tailnet client; cli,
# ncurses or graphical install). A --theme NAME pulls a bundled preset from
# specs-x86/branding/themes/NAME/ (light | dark | purple | grey — the four premade
# themes scripts/gen-branding-themes.py renders); --branding-dir DIR supplies a
# whole brand dir; the individual --wallpaper/--grub-background/--login-background/
# --brand-logo/--accent-color/--color-scheme flags override single pieces on top.
# Everything is baked by hugmesh-branding at build time and stays user-changeable
# afterwards UNLESS --brand-locked is set (managed image). Empty => stock look.
# UNAFFILIATED: these flags are ALLOWED (2026-08-26 decision) except --brand-logo and
# --brand-locked, and the whole lane is renamed on the way into the image — the applier
# ships as /usr/sbin/branding, the assets as /etc/gentoo/branding. See the naming table
# beside BRAND_GRUB_BG_STAGED for the full old->new map.
BRANDING_THEME=""        # --theme NAME (bundled preset dir name)
BRANDING_DIR=""          # --branding-dir DIR (full brand dir)
BRAND_WALLPAPER=""       # --wallpaper FILE
BRAND_GRUB_BG=""         # --grub-background FILE
BRAND_GRUB_THEME=""      # --grub-theme DIR (full GRUB theme.txt dir; else one is generated)
BRAND_LOGIN_BG=""        # --login-background FILE
BRAND_LOGO=""            # --brand-logo FILE
BRAND_ACCENT=""          # --accent-color '#RRGGBB'
BRAND_COLOR_SCHEME=""    # --color-scheme FILE.colors
BRAND_LOCKED=false       # --brand-locked : user cannot re-theme (admin/managed image)
# ── Egress VPN (outbound) wired into NetworkManager ──────────────────────────
# --egress-vpn FILE drops a WireGuard (.conf) / OpenVPN (.ovpn) / NM keyfile
# (.nmconnection) into the desktop; first boot imports it into NetworkManager so the
# user can add/remove/toggle it. Split-tunnel keeps the tailnet + LAN direct.
# --egress-vpn-locked = managed tailscale node: it autoconnects and the user cannot
# remove it (an NM dispatcher re-asserts it). See hugmesh-egress-vpn.
EGRESS_VPN_FILE=""       # --egress-vpn FILE
EGRESS_VPN_LOCKED=false  # --egress-vpn-locked
# --kernel-builtin : compile most in-tree config as built-in (=y) instead of modules,
# EXCEPT symbols in specs-x86/kernel/keep-as-module.list (out-of-tree / firmware /
# load-order cases). CONFIG_MODULES stays on so out-of-tree nvidia.ko still loads.
# A smaller attack surface (no on-demand module loading) — fits the hardened posture.
KERNEL_BUILTIN=false
# ── Network/host security stack ──────────────────────────────────────────────
# --proxy-stack / --no-proxy-stack : Squid (cache) + Privoxy (filter) chained, wired
#   into Firefox. DEFAULT ON for desktops (ROLE_CLIENT), N/A on servers.
# --snort / --no-snort : Snort IDS. DEFAULT ON for ALL images.
# --with-aide : AIDE file-integrity IDS, OPT-IN (off by default); when on it is fully
#   configured (DB initialized at first boot + daily check cron).
PROXY_STACK=auto         # auto => on for ROLE_CLIENT desktops; or true/false
SNORT_IDS=true           # --no-snort to disable
WANT_AIDE=false          # --with-aide to enable
# --linux-firmware / --no-linux-firmware : sys-kernel/linux-firmware on the DESKTOP roles
#   (laptop/chromebook/desktop + standalone). DEFAULT ON: Wi-Fi, Bluetooth, webcam/IPU,
#   touchpad-controller and GPU blobs all load from it. Server/node roles are unaffected.
# --extra-drivers LIST : "Additional drivers" (scripts/_extra-drivers-lib.sh): rarer Wi-Fi,
#   Bluetooth, camera and input families built as modules, plus their userland.
LINUX_FIRMWARE=true
EXTRA_DRIVERS=""
# ── External media data device (Vaults + Steam) — DEFAULT ON, configurable ───
# A SEPARATE data disk (kept across reinstalls) holds Steam/ and a gocryptfs
# Vaults/ at /media. The installed system auto-detects it (by LABEL if set, else
# by scanning attached non-root partitions for the marker dirs) and mounts it
# nofail at /media, installs gocryptfs for the vault, and points Steam's library
# at /media/Steam. All knobs are baked to /etc/hugmesh/media.conf.
MEDIA_DATA=true         # --no-media-data disables the whole feature
MEDIA_MOUNT="/media"    # where the data device mounts
MEDIA_LABEL=""          # --media-label : match the data device by FS LABEL (else content-scan)
MEDIA_MARKERS="Steam Vaults"   # marker dir names that identify the data device by content
STEAM_DIR="/media/Steam"
STEAM_DELIVERY="native"   # --steam : native (DEFAULT; steam-overlay + multilib) | flatpak | none
# ── Thin-desktop stream host (§8b) — CLIENT desktops on the tailnet, opt-in ──
# --with-sunshine bakes Sunshine (games-util/sunshine) + the mesh-scoped
# nftables fence (hugmesh-sunshine-firewall: stream ports tailnet-only, pairing
# web UI loopback-only) + the in-session XDG-autostart launcher, so a
# mesh-enrolled Quest running Moonlight (the quest wizard's --thin-desktop leg)
# can open this node's desktop OVER THE TAILNET ONLY. DEFAULT-OFF; a no-op
# with a warning on non-client roles and on desktops without a tailnet
# (standalone/unaffiliated/--skip-tailscale). See docs/MDM.md 'Thin desktop'.
WANT_SUNSHINE=false
VAULTS_DIR="/media/Vaults"
VAULTS_ENABLED=true     # --no-vaults disables gocryptfs / the /media/Vaults wiring
# ── Secure Boot + KEYS USB (mirror the model this host already uses) ──────────
# Secure Boot is ON by default: the kernel ships as a signed UKI + Microsoft shim.
# By default a throwaway org key is generated under WORK_DIR/secureboot. Point
# --secureboot-key/--secureboot-cert (or --keys-usb DIR, which uses
# DIR/Keys/kernel_key.{pem,der}) at the KEYS USB's existing signing key so the
# installed host boots under the Secure Boot key already enrolled in its firmware.
SECURE_BOOT=true        # --no-secure-boot to skip UKI signing/shim
KEYS_USB=""             # --keys-usb DIR : a KEYS USB providing SB keys (Keys/kernel_key.*) + provisioning
SECUREBOOT_KEY=""       # --secureboot-key FILE : SB signing private key (PEM); overrides the generated org key
SECUREBOOT_CERT=""      # --secureboot-cert FILE : SB signing cert (PEM/DER)

RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; CYAN=$'\033[0;36m'; YEL=$'\033[0;33m'; BOLD=$'\033[1m'; RST=$'\033[0m'
banner(){ echo -e "\n${CYAN}${BOLD}==> $1${RST}"; }
info(){ echo -e "${GREEN}    $1${RST}"; }
warn(){ echo -e "${YEL}    WARNING: $1${RST}"; }
err(){ echo -e "${RED}    ERROR: $1${RST}" >&2; }

usage() {
cat <<EOF
build-x86-host-stage4.sh — hardened Gentoo amd64 k8s/GPU worker image.

  -w, --work-dir DIR        Products dir (.img/.iso/.fs.tar.xz/stage4/keys-*).
                            Default: ./out  (local + gitignored)
  --build-subdir NAME       Per-arch subdir under --work-dir for the heavy build
                            tree (sysroot/distfiles/pkgdir/ISO staging). Default:
                            snap-build-x86 (or BUILD_SUBDIR=NAME). Keeps the amd64
                            build from sharing a sysroot with the Pi (aarch64)
                            build under a shared --work-dir (build-all-roles.sh).
  -j, --jobs N              Parallel jobs. Default: $(nproc)
  -v, --version STR         Version stamp. Default: ${REL_VERSION}
  -r, --role ROLE           NODE: pki | backend | frontend | backend-gpu | edge-ai | omnibus.
                            Old spellings are STILL ACCEPTED, forever, and normalized at
                            parse time: be=backend, fe=frontend, be+gpu/be-gpu/host/
                            gpu-host=backend-gpu, full=omnibus, edge_ai=edge-ai,
                            standalone-full=standalone-thick.
                            edge-ai = GPU inference node serving an OpenAI-compatible
                              model API to the mesh (NVIDIA + CUDA + edge-ai service).
                            CLIENT (person device, see docs/CLIENT-IMAGES.md):
                              laptop | chromebook | desktop  (desktop = full/thick).
                            Default: ${ROLE}. Gates GPU/desktop stack, services, k8s.
  --person-role ROLE        CLIENT only — FD-08 identity: user|mod|admin|superadmin
                            (default user). Baked to /etc/hugmesh/identity-role.
  --domains LIST            CLIENT only — domain tie (space/comma separated; first =
                            primary). Baked to /etc/hugmesh/domains + filename tag.
  --domain-idp D=own|superdomain  (repeatable) Casdoor for domain D: own = a dedicated
                            instance, superdomain = the mesh's (default; bakes nothing).
                            Only 'own' is baked: /etc/hugmesh/domain-idp. D must be in
                            --domains when given. On a node role each own domain also
                            becomes a casdoor-domains ApplicationSet element (its own
                            Casdoor in <id>-pki); own:<id> sets the id, default = the
                            name with '.' as '-'. See docs/DOMAIN-IDP.md.
  --domain-favicon D=data:image/png;base64,...  (repeatable) Tab icon for domain D
                            (PNG, ICO, GIF or WebP, at most 64 KiB). Node roles: the
                            admin service puts it on D once, when D is first
                            registered (#1587). A client image ignores it.
  --tor-domain SLUG         (repeatable) A Tor domain's onion key directory name (#582):
                            the domain with its dots as dashes, e.g. shop-example. With
                            tor on a node role the slug is baked into
                            /etc/hugmesh/tor/domains and the node mints that domain's
                            own onion at first boot. Dropped with a warning otherwise.
  --tor-device SLUG         Give this device an onion of its own, registered to the
                            domain SLUG (#1642 part c; default for the mesh's brand).
                            Its key is minted on the device at first boot and never
                            leaves it. Needs tor on a node role, like --tor-domain.
  --page-editors O/PAGES[,O/SETTINGS]  The page editors' GitHub repositories (#1609):
                            node roles hand them to the admin service, so the admin
                            console's editors open pull requests there. {domain} in
                            PAGES is each domain, dots as dashes. No token rides it:
                            put one in the admin-bff-contentedit-token secret. A
                            client image ignores it.
  --home-domain D           The one domain home and building management is for (#1643):
                            needs the home service. Node roles: the home BFF answers on
                            D's addresses only, until a superadmin picks another in the
                            admin console. A client image drops it with a warning.
  --domain-go-live D=PROVIDER  (repeatable) Go live when ready (#1201): D goes public on
                            its own once the mesh's pods are ready (public-edge node
                            only) via PROVIDER (cloudflare-tunnel | byo-domain | duckdns
                            | tailscale-funnel | router-portforward). Bakes
                            /etc/hugmesh/domain-go-live. Node roles only; API keys ride
                            the KEYS stick. See docs/GO-LIVE-WHEN-READY.md.
  --desktop WEIGHT          CLIENT only — thin (LXDE/openbox, default) | full (XFCE+).
  --linux-firmware          DESKTOP roles: include sys-kernel/linux-firmware (Wi-Fi, Bluetooth,
                            webcam/IPU, touchpad-controller, GPU blobs). DEFAULT ON.
  --no-linux-firmware       Leave the firmware package out (smaller image; most radios and
                            cameras will not initialise).
  --extra-drivers LIST      DESKTOP roles: "Additional drivers", comma-separated ids from
                            scripts/_extra-drivers-lib.sh (e.g. wifi-usb-legacy,bt-uart,
                            camera-mipi). Built as modules; userland packages added.
  -H, --hostname NAME       Hostname. Default: derived from --role.
  -T, --timezone ZONE       Timezone. Default: ${TIMEZONE}
      --env test|prod       Build ENV, BAKED into the image. Default: ${ENV}.
                            test = LAN-only (cluster wildcard DNS; cloudflared/ACME
                            pruned; OAuth/SMTP optional). prod = real public domain
                            (Cloudflare/ACME allowed; creds from keys USB) — prints
                            a LOUD announced banner before building.
      --release-tag TAG     The tag --env prod pins every floating first-party
                            image to (baked :dev tags and the images the live
                            cluster serves from git), e.g. 0.5.0-beta.1. Must be
                            a published tag. Letters, digits, . _ - only, and not
                            dev/main/latest/beta (since #964 '+', '/' and other
                            characters are refused; none is valid in an image
                            tag). Required with --env prod: a missing or bad tag
                            is refused before the build starts. No default.
      --cluster-domain D    Default: ${CLUSTER_DOMAIN}
      --superdomain D       Orchestration superdomain (mesh MagicDNS suffix) baked to
                            /etc/<brand>/superdomain + headscale base_domain. Mesh only;
                            permanently internal (never the go-live apex). Default: derived
  -u, --user NAME           Fallback user (random one-time password at first boot;
                            not an administrator without --local-admin).
                            Default: ${DEFAULT_USER}
      --user-password PASS  Ignored: no password is baked into the image.
      --root-password PASS  Ignored: root is locked; set it via the KEYS USB
                            users.json hash.
      --headscale-version V Default: ${HEADSCALE_VERSION}
      --mesh-control-transport lan|lan+onion|onion
          How nodes reach the control plane on first boot. Default lan. A Tor
          transport bakes tor + the node-local control relay (OPT-IN fallback
          behind a stable control name; docs/MESH-CONTROL-OVER-TOR.md).
          (env/brand.conf: MESH_CONTROL_TRANSPORT)
      --wifi-ssid NAME      Join this Wi-Fi (turns Wi-Fi on). Needs --wifi-psk-file FILE or --wifi-open.
      --wifi-psk-file FILE  Passphrase file (8-63 chars; never on the command line).
      --wifi-open           The network has no passphrase.
      --wifi-hidden         The network does not broadcast its name.
      --wifi-country CC     Regulatory domain, e.g. GB.
      --wifi-delivery bake|usb   bake: into the image; usb: to --network-stage-dir for the KEYS stick (network/).
      --vpn-conf-file FILE  A WireGuard/OpenVPN config for THIS image only (default: no VPN).
      --vpn-delivery bake|usb    As --wifi-delivery.
      --discovery-methods L How nodes find the PKI, in order: mdns,addr,onion (default all three; TLS 1.3 + mesh CA).
      --discovery-addr H    Known PKI host[:port] for the addr method.
      --discovery-onion N   The PKI control onion for the onion method.
      --network-stage-dir D Where usb-delivered files are written.
      --headscale-public-derp  Also list Tailscale's public DERP map in headscale.
                            Default OFF: the embedded relay only, offline-first
                            (docs/HEADSCALE-DERP.md). (env/brand.conf: HEADSCALE_PUBLIC_DERP=true)
      --tailscale-version V Default: ${TAILSCALE_VERSION}
      --seed-url URL        amd64 stage3 index URL.
      --enable-wifi         Re-enable WiFi (auto: ON for a desktop, else DISABLED: rfkill block +
                            blacklisted modules + no service). Ethernet + the
                            tailnet are unaffected. (env/brand.conf: ENABLE_WIFI=true)
      --disable-wifi        Lock Wi-Fi OFF even on a desktop image (the default is auto: on for a desktop).
      --enable-bluetooth    Re-enable Bluetooth (DISABLED by default: rfkill block
                            + blacklisted modules + no bluetooth service).
                            (env/brand.conf: ENABLE_BLUETOOTH=true)
      --permit-root-login V Root SSH login. V = no (DEFAULT, hardened) |
                            prohibit-password (key-only root) | yes. Disabled by
                            default; admin via the non-root KEYS user.
                            (env/brand.conf: PERMIT_ROOT_LOGIN=yes)
      --enable-games        Bake the HugMesh Game Studio optional service +
                            games.<CLUSTER_DOMAIN> subdomain (OPT-IN; OFF by
                            default). Equivalent to adding 'games' to
                            --optional-services. (env/brand.conf: ENABLE_GAMES=true)
      --optional-services "<slugs>"
                            The SUBSET of user-level OPTIONAL services to bake
                            (allow-list). Choose from akkoma tuwunel phpbb games
                            owncast tube character-studio character-forge home, or the
                            literal "all" (every user-level slug). Unlisted slugs
                            are pruned from the baked GitOps tree by
                            gate_optional_services.
                            Built-in DEFAULT (no selection) = "akkoma tuwunel phpbb";
                            games/owncast/tube/character-studio/character-forge are
                            DEFAULT-OFF.
                            (env/brand.conf: OPTIONAL_SERVICES; =all = the full set)
                            FAIL-CLOSED since 2026-08-26: a slug this builder
                            cannot honour ABORTS the build instead of being
                            silently ignored. Three refusals, each with its own
                            reason and next step: (1) an UNKNOWN slug (a typo);
                            (2) a slug the registry marks "gate: none" —
                            registered, read by nothing anywhere; (3) a slug whose
                            registry 'buildGate:' omits x86 — coturn, meshbridge
                            and anubis are RUNTIME-ONLY here (anubis is baked by
                            build-rpi5-stage4.sh only), so they are flipped on a
                            LIVE cluster via the installed-services ConfigMap +
                            apps/13a element, never by --optional-services. The
                            '-<slug>'/'no-<slug>' deselect spelling is rpi5-only
                            and is refused too — use --exclude-services. Same
                            rules for --exclude-services' own tokens.
      --all-services        Bake EVERY user-level OPTIONAL service — the FULL-SET
                            shortcut, equivalent to --optional-services all.
                            EXCLUDE_SERVICES still subtracts (e.g. --all-services
                            --exclude-services "games" bakes everything but games).
                            NOTE: the INFRA-level slugs (egress-vpn, tor,
                            workloadConsole, catalogFrontDoor, anubis) are NOT
                            included by "all".
                            anubis/coturn/meshbridge are not selectable here at
                            all — see the fail-closed note above.
      --exclude-services "<slugs>"
                            The SUBTRACTIVE build-time exclusion list: force-OFF
                            these user-level slugs no matter how they were selected
                            (default / brand.conf / --optional-services /
                            --enable-games / 'all'). Applied LAST. Each excluded
                            slug's Application + manifests + gateway routes +
                            route-access rows are pruned and its installed-services
                            ConfigMap + 13a ApplicationSet flag renders "false".
                            Example: --exclude-services "phpbb tuwunel".
                            (env/brand.conf: EXCLUDE_SERVICES)
      --with-edge-ai        Bake the edge-AI inference service (Ollama OpenAI /v1 API,
                            GPU-scheduled) onto a GPU k8s role; auto-on for --role
                            edge-ai. Other mesh nodes consume it over k8s + tailnet.
      --no-edge-ai          Do NOT bake the edge-AI service (overrides the edge-ai default).
      --edge-ai-runtime R   Inference runtime: ollama (default) | vllm.
      --edge-ai-models LIST Comma list of models to PRELOAD (patches the edge-ai-models
                            ConfigMap; e.g. 'llama3.2:3b,nomic-embed-text').
      --edge-ai-model-default M  Default model when an OpenAI request omits one.
      --with-edge-ai-analysis  Also bake the edge-ai-analysis task API (image NSFW/abuse
                            classify + perceptual-hash, log triage verdicts to the mesh).
                            Needs edge-ai + a SEPARATE container image (DEFAULT-OFF).
      --with-assistant      Also bake the AI assistant: Open WebUI, a chat web app for people at
                            assistant.<domain>. Brings edge-ai with it (DEFAULT-OFF).
      --with-edge-ai-tts     Bake the edge-ai-tts voice-synthesis API (Piper TTS +
                            viseme timeline for the VN voice feature). CPU-only,
                            self-contained — NO edge-ai dependency. A SEPARATE
                            container image (DEFAULT-OFF). --no-edge-ai-tts to keep off.
      --with-character-studio  Bake the Character Studio (VN) frontend remote at
                            /character-studio (ROLE_USER). OPTIONAL, DEFAULT-OFF (admin
                            gate). Equivalent to adding 'character-studio' to
                            --optional-services. --no-character-studio to keep it off.
      --with-character-forge  Bake the Character Forge (3D character maker) slug —
                            BFF db + BFF api (/bff/character-forge) + frontend
                            remote at /character-forge (ROLE_USER). OPTIONAL,
                            DEFAULT-OFF (admin gate). Equivalent to adding
                            'character-forge' to --optional-services.
                            --no-character-forge to keep it off. See docs/XR-CHAT.md.
      --idp P               Identity provider the baked services TRUST: casdoor
                            (DEFAULT — the built-in IdP, zero change) | entra
                            (Azure Entra ID) | aws (AWS Cognito) | oidc (any other
                            OIDC provider). External mode bakes /etc/hugmesh/
                            idp.conf, rewrites the baked tree's issuer/JWKS pins,
                            gates the Casdoor apps out, and drops README-IDP.md
                            stating what does NOT work externally (native
                            /bff/login, MFA stamping, roles/groups, signup-gate —
                            docs/IDENTITY-PROVIDERS.md). Fail-closed validation.
      --idp-issuer URL      External OIDC issuer (https:// — REQUIRED unless
                            --idp casdoor; must byte-match the token 'iss').
      --idp-client-id ID    External OIDC client id (public identifier; REQUIRED
                            unless --idp casdoor. Client SECRETS are never flags).
      --idp-jwks URL        External JWKS override. Empty derives per provider:
                            entra <issuer>/discovery/v2.0/keys, aws
                            <issuer>/.well-known/jwks.json, oidc
                            <issuer>/.well-known/jwks.
      --vault-addr URL      HashiCorp Vault this mesh's nodes fetch cluster secrets
                            from (https://). Bakes /etc/hugmesh/vault.conf (address,
                            KV mount, base path — never a token) into cluster-NODE
                            images so keys-provision seeds the External Secrets
                            Operator from it at first boot when the KEYS manifest
                            has no .vault block. Empty (DEFAULT) = offline/USB-only
                            delivery, zero change; client roles warn + ignore it.
                            The token/unseal key ride the KEYS stick, never the
                            image. (env/brand.conf: VAULT_ADDR)
                            WHERE the cluster reads is NOT configurable and there is
                            no flag for it. The MOUNT is pinned in the shipped
                            ClusterSecretStore (manifests/external-secrets/
                            secretstore.yaml path "secret"), which ArgoCD self-heals
                            from git; the KEY PREFIX the ExternalSecrets read is the
                            LITERAL hugmesh/<service> (all 143 remoteRef keys under
                            specs/cluster, none brand-templated). vault.conf still
                            carries both lines as DERIVED facts for the first-boot
                            log, with VAULT_BASE_PATH set to the --brand slug because
                            that is the WRITER side (gen-cluster-secrets.sh writes
                            secret/<brand>/...). For a non-hugmesh brand writer and
                            reader therefore DISAGREE — a pre-existing gap #285 did
                            not create and does not close.
      --vault-external-addr URL
                            The SAME Vault reached from OUTSIDE the mesh (an operator
                            laptop, a CI runner, a second site). Appends
                            VAULT_EXTERNAL_ADDR to /etc/hugmesh/vault.conf beside the
                            internal one. Needs --vault-addr and must differ from it.
                            RECORDED ONLY: keys-provision seeds from --vault-addr and
                            reads no such key. Empty (DEFAULT) writes no line.
                            (env/brand.conf: VAULT_EXTERNAL_ADDR)
      --trust-ca FILE       (repeatable) A PEM file of one or more CA certificates
                            this image must trust. Copied to /usr/local/share/
                            ca-certificates/hugmesh-trust-NN-<name>.crt and added to
                            /etc/ssl/certs/ca-certificates.crt, so the image trusts
                            it from first boot with or without a KEYS stick. Any
                            role; the Studio emits it for client builds (#588). A
                            file holding a private key is refused.
      --skip-mesh           Don't install headscale/tailscale.
      --skip-tailscale      headscale only.
      --skip-kernel         Don't build the kernel.
      --skip-clean          Skip the sysroot size clean: keep docs/man/info,
                            locales, static libraries, .pyc, debug symbols,
                            all firmware and (uncached) the binpkg/distfiles
                            cache. The build-only sudoers grant is removed
                            and verified on every build regardless.
  Artifacts (.img + live ISO are the DEFAULT; installer ISO is opt-in):
      --no-img              Don't build the raw .img.
      --img-size MiB        ext4 root size in the .img (built COMPACT, not
                            padded to the USB). Default: ${ROOT_MiB}.
      --grow V              First-boot grow policy baked in (/etc/growfs.conf):
                            fill (DEFAULT, fill the whole USB/SD/NVMe) | none
                            (keep compact) | <size> e.g. 16G, 12000M, 50%.
                            Override per-device via growfs.conf on the ESP or a
                            growfs=<v> kernel cmdline token (no rebuild).
      --no-grow             Shorthand for --grow none.
      --compress            xz-compress the finished .img; the preset
                            is --compress-level.
      --compress-level N    xz preset 0-9 used by --compress (default 9).
                            Lower is faster and larger; 9 is smallest and
                            has the longest build tail.
      --live-iso            Force-build the self-booting live squashfs ISO (DEFAULT).
      --no-live-iso         Skip the live ISO (clean disable; no installer ISO implied).
      --installer-iso       Also build a stage4 + install-x86.sh data ISO.
      --no-tar              Don't emit the mounted-filesystem tarball (.fs.tar.xz).
      --resume              Reuse an existing sysroot. Refused, in one sentence,
                            when that sysroot is not root's, when its stripped
                            static libraries cannot be restored from the seed
                            it came from, when that cached seed no longer
                            verifies against its signed DIGESTS, or when it
                            cannot link a C program; then rebuild without
                            --resume (#659).
      --from-step STEP      With --resume: rerun a build that already got past
                            its last sysroot change from one of its late steps
                            (package-stage4, image-raw, image-live,
                            image-installer). The steps before STEP are kept,
                            not repeated, and every artifact keeps the earlier
                            run's build stamp. Refused when this build tree
                            holds no run that got that far.
      --print-plan          Resolve + validate all flags, print the build plan
                            (PLAN_KEY=VALUE lines) and exit 0 — no root, no
                            writes, no network. Secrets print as REDACTED.
                            Invalid role/flag combinations exit non-zero.
  DESKTOP STEP (Studio; client/standalone desktops only; scripts/_desktop-config-lib.sh):
      --desktop-sessions "i3 picom sway"   Extra window managers / compositors
                            (openbox i3 picom sway wayfire labwc). A Wayland one
                            adds USE=wayland; picom needs an X11 WM without a
                            compositor of its own.
      --default-session NAME  The greeter's default session (must be installed:
                            LXDE|xfce|plasmax11|openbox|i3|sway|wayfire|labwc).
      --video-cards "LIST"  Override the --gpu-driver VIDEO_CARDS list (intel i915
                            amdgpu radeonsi radeon nouveau nvidia virgl vmware
                            lavapipe zink); radeonsi adds radeon+amdgpu.
      --extra-local-users "ann bob:admin"  Extra local accounts, created at first
                            boot; administrator ONLY with ':admin'. Each must
                            change its password at first login.
      --extra-local-pass-file FILE  NAME:PASSWORD lines for those accounts
                            (hashed at build time; never on argv).
      --flatpak-apps "flathub:org.mozilla.firefox ..."  Flatpak apps installed
                            system-wide once the machine is online.
      --flatpak-remotes "name=https://.../x.flatpakrepo ..."  Extra remotes.
      --python-extra-targets "python3_13"  Widen PYTHON_TARGETS beyond the seed's
                            (never narrows it).
      --python-single-target python3_13  PYTHON_SINGLE_TARGET (must be in the set; default: the seed's own).
      --package-use "ATOM FLAG...;..."     package.use lines (zz-hugmesh-studio).
      --accept-keywords "ATOM [~amd64];..." package.accept_keywords lines.
      --pretend-only        Resolve @world + the payload with emerge --pretend
                            --autounmask=y, print "==> Pretend result/needs" lines
                            and exit 0 clean / 3 needs changes / 1 error. Nothing
                            is merged or packaged; use a throwaway --build-subdir.
  STANDALONE hardened desktop (self-contained; no mesh / no SSO / local login):
      --standalone          Self-contained desktop: NO headscale/tailscale, NO
                            Casdoor/OIDC SSO, NO k8s/cluster tree. Boots to a
                            lightdm greeter with a NORMAL LOCAL USER. Implies
                            --skip-mesh + --skip-sso. (roles standalone-thin /
                            standalone-thick preset this.)
      --skip-sso            Drop the Casdoor/OIDC desktop SSO login from ANY
                            client image (orthogonal; auto-on for --standalone).
      --unaffiliated        UNAFFILIATED plain desktop: everything --standalone
                            drops, PLUS no HugMesh identity anywhere (neutral
                            GRUB titles/ISO volids/UKI/installer text derived
                            from a forced neutral brand), no hugmesh-* tools
                            or /etc/hugmesh markers, no bundled generator
                            source, no k8s/mesh payload. Brand-IDENTITY
                            (--brand/--brand-title/--org/--brand-logo/
                            --brand-locked), seed-code, mesh and SSO flags
                            HARD-CONFLICT with it. The LOOK flags (--theme/
                            --branding-dir/--wallpaper/--grub-background/
                            --grub-theme/--login-background/--accent-color/
                            --color-scheme) are ALLOWED and are baked under
                            neutral names (/usr/sbin/branding,
                            /etc/gentoo/branding).
                            (role standalone-unaffiliated presets this at the
                            thick/Plasma weight.)
      --capable             Pull the "most capable" Plasma workstation package
                            set (packages-desktop-capable.list). Auto-on for the
                            standalone-thick role.
      --compile-heavy-apps  Compile firefox, thunderbird and libreoffice from source.
                            Default: use the prebuilt -bin packages (firefox-bin,
                            thunderbird-bin, libreoffice-bin), which saves many hours
                            and ~16 GB of build RAM per image (see
                            specs-x86/portage/heavy-apps-bin.map).
      --local-user NAME     Standalone local login account (default: ${DEFAULT_USER}).
      --local-pass PASS     Password for the local user. Hashed at build time
                            (yescrypt, \$6\$ fallback); the plaintext is NEVER baked.
      --local-admin         Make the local user an administrator (sudo). Without
                            it the account is NOT one on any image; root stays locked.
  GPU driver — all common cards; FREE (open) drivers are the default (GPU roles):
      --gpu-driver VALUE    all-free (DEFAULT — open Mesa for every vendor; any GPU;
                            NVIDIA=nouveau) | nvidia-free (nouveau) | nvidia
                            (proprietary x11-drivers/nvidia-drivers, NVIDIA-r2 EULA,
                            nouveau blacklisted) | amd-free (amdgpu/radeonsi/radeon; alias
                            ati-free) | amd-pro (+ AMDGPU-PRO Vulkan/OpenCL, EULA) |
                            intel-free (i915/iris) | intel-pro (+ Intel compute/media
                            stack) | none. Only NVIDIA has a proprietary DISPLAY
                            driver; AMD/Intel "pro" add closed compute/Vulkan on top
                            of the OPEN display driver.
      --nvidia              Alias for --gpu-driver nvidia.
      --nvidia-cuda         Also bake dev-util/nvidia-cuda-toolkit (--gpu-driver nvidia).
      (Client desktops also bake mainline e-ink/e-paper display drivers as modules.)
  Root full-disk encryption (LUKS2) for the INSTALLED system (installer ISO):
      --encrypt-root        The installer LUKS2-encrypts the target root and
                            PROMPTS for a system root-unlock passphrase at install
                            time (distinct from the login password; never baked).
                            Auto-on for standalone roles. Implies --installer-iso.
      --luks-pass PASS      OPTIONAL unattended passphrase (alias --root-unlock-pass).
                            Written 0600 into the installer tree ONLY — loudly
                            warned; prefer the interactive install-time prompt.
      --unlock-keyfile WHERE  Generate a keyfile unlock factor: boot (extra LUKS2
                            keyslot, keyfile on ESP) | login (PAM factor).
      --unlock-yubikey WHERE  Enroll a FIDO2/YubiKey factor: boot (LUKS2 FIDO2) |
                            login (pam_u2f). Device must be present at install.
  External media data device (Vaults + Steam) — DEFAULT ON, optional:
      --no-media-data       Disable the media-data auto-detect (default ON).
      --media-label LABEL   Match the data device by filesystem LABEL (default:
                            content-scan for the Steam/Vaults marker dirs).
      --steam DELIVERY      native (DEFAULT; steam-overlay + multilib, gaming
                            desktops only) | flatpak | none. Library → /media/Steam.
      --with-sunshine       Thin-desktop stream host (CLIENT desktops on the
                            tailnet only; DEFAULT-OFF): bake Sunshine + the
                            mesh-scoped nftables fence (stream ports admitted
                            ONLY on the tailscale iface from 100.64/10; pairing
                            web UI 47990 loopback-only) + an in-session XDG
                            autostart. Pairs with the Quest wizard's
                            --thin-desktop Moonlight leg (docs/MDM.md).
      --no-sunshine         Force it off (override a brand.conf default).
      --no-vaults           Don't install gocryptfs / wire /media/Vaults.
      --allow-missing-packages  Ship the image even if some requested packages
                            failed to merge. The payload emerge uses --keep-going,
                            and the completeness gate after it normally FAILS the
                            build listing every atom that did not install — this
                            downgrades that to a warning. Use only when you have
                            read the list and genuinely want a degraded image.
      --no-emerge-plan      Skip the read-only --pretend plan preview emitted
                            before the @world and payload emerges (the Studio's
                            up-front resolved-package list). Saves one extra
                            dependency resolution per planned group; the build
                            itself is identical with or without it.
  Seed from a running system + bake a home directory:
      --seed-packages-from FILE  Append a package list (e.g. produced by
                            scripts/seed-packages-from-running-system.sh) to the
                            emerge set — "copy all installed programs".
      --include-home-archive FILE  Bundle a \$HOME archive (scripts/archive-home.sh)
                            into the installer ISO; unpacked into the new user's
                            home, leaving the rest of the system unchanged.
      --home-mode MODE      How the installed user's home is provisioned:
                              create  - fresh home (default w/o an archive)
                              adopt   - USE an existing home already on a device
                                        (this host's /home partition, or a USB) in
                                        place; needs --home-device. Never formats it.
                              archive - unpack --include-home-archive (default w/ one)
                              restore - decrypt+unpack an encrypted full-home backup;
                                        needs --home-backup FILE|auto
      --home-device SPEC    adopt: LABEL=…|UUID=…|/dev/… of the existing home.
      --home-backup F|auto  restore: the encrypted backup (auto = find on a USB).
      --home-encrypted      Layer per-user eCryptfs on top of the LUKS2 root
                            (encrypted home, login-password unwrapped).
      --home-seed-code MODE  none|repos|stack|mesh — drop the whole HugMesh
                            source + a docker-compose runner into ~/hugmesh-stack
                            so the box can run the stack dockerized (stack) or join
                            a tailnet as a dockerized mesh node (mesh).
      --home-seed-code-from PATH  Source the repos from a dir/tar (else clone at runtime).
      --with-tailscale | --no-tailscale   Force the tailnet agent ON/OFF (any role).
      --with-sso | --no-sso               Force the Casdoor/OIDC login ON/OFF (any role).
      --sso-issuer URL      The IdP for the greeter SSO sign-in (https://HOST[/PATH];
                            default https://id.<domain>). Implies --with-sso. An
                            admin can change it later: sso-greeter configure.
      --distdir DIR         Reuse a Gentoo distfiles cache from a mounted drive
                            (default: auto-detect /media/*; speeds rebuilds / offline).
      --shared-assets DIR   Fleet-wide asset root: the amd64 stage3 seed cache
                            (<DIR>/seed/amd64) and the shared distfiles
                            (<DIR>/distfiles, exposed read-only). Default
                            <work-dir>/shared; env HUGMESH_SHARED_ASSETS. The cached
                            seed is RE-VERIFIED (signed DIGESTS) on every reuse.
      --no-shared-assets    Opt out — private seed/distfiles under the build tree.
      --no-kernel-cache     Opt out of the signed-kernel artifact cache
                            (<shared-root>/kernel): always recompile and re-sign the
                            kernel. Env: HUGMESH_KERNEL_CACHE=off. Entries are keyed
                            on board + kernel version + config digest + the SIGNING
                            KEY FINGERPRINT, so a re-keyed fleet misses by design.
      --live-toram | --no-live-toram  Live ISO "Copy to RAM (removable)" boot entry
                            so the stick can be pulled after boot (default ON).
      --installer-ui UI     cli|ncurses|calamares|all — installer front-ends offered
                            as live-ISO boot entries. calamares = graphical Qt
                            installer (Ubuntu-style); standalone defaults to 'all'.
      --cached | --uncached  CACHED embeds the binpkg cache (+distfiles) for offline
                            rebuild / fast reinstall; UNCACHED is lean (default).
      --bundle-source | --no-bundle-source  Ship the generator source +
                            'hugmesh-regenerate' so the desktop can build a fresh
                            customized ISO (default ON for standalone).
  -h, --help                This help.

Run on an amd64 Gentoo host, as root. The default deliverables are a UEFI GPT
.img (ESP + ext4 root, GRUB-EFI --removable, growroot-expandable) that boots a
PC directly, a self-booting live squashfs ISO (--no-live-iso to skip), and the
mounted-filesystem tarball (--no-tar to skip). --installer-iso additionally
bundles install-x86.sh to write the layout to disk.
EOF
exit "${1:-0}"
}

# ── Identity-field input validation (defense-in-depth) ────────────────────────
# DEFAULT_USER/LOCAL_USER and BRAND/ORG/CLUSTER_DOMAIN/GAMES_DOMAIN/HOSTNAME/
# BRAND_TITLE end up (a) as unquoted shell words in root-run first-boot scripts,
# (b) on the REPLACEMENT side of `sed s|..|VALUE|` in render_template/rebrand_sysroot,
# and (c) inside sourced KEY=VALUE files (brand.conf/home.conf). A `;`/newline/`'`
# in a username, a `|`/`&`/newline in a brand/domain, or shell-meta in a title are
# all injection vectors. Reject anything outside a strict charset, fail-closed, at
# the earliest boundary (arg/config parse). The escaping at each sink stays as a
# second layer. Legit values (user 'snap', brand 'hugmesh', domain
# 'hugmesh.net', org 'hugmesh', title 'HugMesh Systems') pass.
_validate_username() {   # $1=field-name $2=value ; POSIX-ish login name
    case "$2" in
        '') return 0 ;;  # empty = "use the default" downstream; not user-injected
        *) [[ "$2" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] \
             || { err "$1 '$2' is not a valid username (allowed: ^[a-z_][a-z0-9_-]{0,31}\$)"; exit 1; } ;;
    esac
}
_validate_slug() {       # $1=field-name $2=value ; single DNS label / brand slug
    [[ "$2" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] \
        || { err "$1 '$2' is not a valid slug (allowed: lowercase DNS label ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\$)"; exit 1; }
}
_validate_org() {        # $1=field-name $2=value ; org name (mixed case, e.g. hugmesh)
    # No slash/space/quote/backslash/$/backtick/|/&/newline — it is lowercased into a
    # path component (org_lc) and used as a sed replacement; keep it a safe identifier.
    [[ "$2" =~ ^[A-Za-z0-9]([A-Za-z0-9._-]{0,62}[A-Za-z0-9])?$ ]] \
        || { err "$1 '$2' is not a valid org name (allowed: ^[A-Za-z0-9]([A-Za-z0-9._-]{0,62}[A-Za-z0-9])?\$)"; exit 1; }
}
_validate_dnsname() {    # $1=field-name $2=value ; dotted DNS name (domains)
    [[ "$2" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$ ]] \
        || { err "$1 '$2' is not a valid DNS name (allowed: lowercase RFC-1123 dotted name)"; exit 1; }
}
_validate_hostname() {   # $1=field-name $2=value ; single hostname label (may be empty -> derived)
    case "$2" in
        '') return 0 ;;
        *) [[ "$2" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] \
             || { err "$1 '$2' is not a valid hostname (allowed: lowercase DNS label)"; exit 1; } ;;
    esac
}
_validate_title() {      # $1=field-name $2=value ; printable label, NO shell-meta/quote
    # Forbid the characters that break out of "KEY=..." in a sourced file or corrupt a
    # sed replacement: quote, backslash, dollar, backtick, pipe, ampersand, newline,
    # and other control chars. Allow letters/digits/space and a small safe punctuation set.
    [[ "$2" =~ ^[A-Za-z0-9][A-Za-z0-9._\ -]{0,63}$ ]] \
        || { err "$1 '$2' contains disallowed characters (allowed: letters/digits/space/.-_ , no quote/backslash/\$/backtick/|/&/newline)"; exit 1; }
}
# Escape a string for the REPLACEMENT side of `sed s|...|...|`: backslash first,
# then the ampersand (whole-match) and the `|` delimiter. Mirrors the helper in
# specs/usr/sbin/hugmesh-branding. Newlines are forbidden by the validators above,
# so a tainted-but-validated value cannot smuggle a second sed command.
_sed_rep_escape() {
    local s="$1"
    s="${s//\\/\\\\}"   # \  -> \\
    s="${s//&/\\&}"     # &  -> \&
    s="${s//|/\\|}"     # |  -> \|
    # Belt-and-suspenders (parity with rpi5/frite): refuse an embedded newline at the
    # sink itself. Identity fields are already allowlisted up front, but non-identity
    # sed replacements (e.g. ROOT_PASS / MEDIA_MOUNT) bypass those gates — a newline
    # here would terminate the `sed s|..|..|` command and inject a further sed command.
    case "${s}" in
        *$'\n'*) err "sed replacement contains a newline (refusing to render): '${1}'"; exit 1 ;;
    esac
    printf '%s' "${s}"
}

# Drop-in brand profile (sourced before CLI; CLI overrides). Auto-detect ./brand.conf.
for ((_i = 1; _i <= $#; _i++)); do
    case "${!_i}" in -C|--config) _j=$((_i + 1)); CONFIG_FILE="${!_j}" ;; esac
done
if [ -z "${CONFIG_FILE}" ] && [ -f "$(pwd)/brand.conf" ]; then CONFIG_FILE="$(pwd)/brand.conf"; fi
if [ -n "${CONFIG_FILE}" ]; then
    [ -f "${CONFIG_FILE}" ] || { err "config file not found: ${CONFIG_FILE}"; exit 1; }
    # shellcheck disable=SC1090
    . "${CONFIG_FILE}"; info "Loaded brand profile: ${CONFIG_FILE}"
fi

while [[ $# -gt 0 ]]; do
    case "$1" in
        -w|--work-dir) WORK_DIR="$2"; shift 2 ;;
        --build-subdir) BUILD_SUBDIR="$2"; shift 2 ;;
        -j|--jobs) JOBS="$2"; shift 2 ;;
        -v|--version) REL_VERSION="$2"; shift 2 ;;
        -r|--role) ROLE="$2"; shift 2 ;;
        # ── Client (person-device) image flags (FD-08); see docs/CLIENT-IMAGES.md ──
        --person-role) PERSON_ROLE="$2"; shift 2 ;;   # user|mod|admin|superadmin
        --domains) DOMAINS="$2"; shift 2 ;;           # first = primary domain
        --desktop) DESKTOP="$2"; DESKTOP_SET=true; shift 2 ;;   # thin|full (explicit)
        -H|--hostname) HOSTNAME="$2"; HOSTNAME_SET=true; shift 2 ;;
        -T|--timezone) TIMEZONE="$2"; shift 2 ;;
        -C|--config) CONFIG_FILE="$2"; shift 2 ;;
        --env) ENV="$2"; shift 2 ;;
        --release-tag) RELEASE_TAG="$2"; shift 2 ;;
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
        --brand) BRAND="$2"; shift 2 ;;
        --brand-title) BRAND_TITLE="$2"; shift 2 ;;
        --org) ORG="$2"; shift 2 ;;
        --games-domain) GAMES_DOMAIN="$2"; shift 2 ;;
        --optional-services) OPTIONAL_SERVICES="$2"; shift 2 ;;
        --all-services)      OPTIONAL_SERVICES="all"; shift   ;;
        --exclude-services)  EXCLUDE_SERVICES="$2";   shift 2 ;;
        # Managed backing service (repeatable): --managed-service id=endpoint APPENDS
        # to MANAGED_SERVICES. Point one in-mesh datastore at a hosted cloud endpoint
        # (see specs/cluster/backing-services.yaml + docs/MANAGED-SERVICES.md).
        --managed-service)   MANAGED_SERVICES="${MANAGED_SERVICES:+${MANAGED_SERVICES} }$2"; shift 2 ;;
        -u|--user) DEFAULT_USER="$2"; shift 2 ;;
        --user-password) warn "--user-password is ignored: no password is baked into the image (random first-boot fallback + KEYS provisioning)"; DEFAULT_USER_PASS="$2"; shift 2 ;;
        --root-password) warn "--root-password is ignored: root is locked on keyless boot; set root via the KEYS USB users.json hash"; ROOT_PASS="$2"; shift 2 ;;
        --headscale-version) HEADSCALE_VERSION="$2"; shift 2 ;;
        --headscale-public-derp) HEADSCALE_PUBLIC_DERP=true; shift ;;
        --wifi-open|--wifi-hidden) nn_set "$1"; shift ;;
        --wifi-ssid|--wifi-psk-file|--wifi-country|--wifi-delivery|--vpn-conf-file|--vpn-delivery|--discovery-methods|--discovery-addr|--discovery-onion|--network-stage-dir) nn_set "$1" "${2:-}"; shift 2 ;;
        --mesh-control-transport) MESH_CONTROL_TRANSPORT="$2"; shift 2 ;;
        --tailscale-version) TAILSCALE_VERSION="$2"; shift 2 ;;
        --seed-url) SEED_STAGE3_URL="$2"; shift 2 ;;
        --enable-wifi) ENABLE_WIFI=true; shift ;;
        --disable-wifi) ENABLE_WIFI=false; shift ;;
        --enable-bluetooth) ENABLE_BLUETOOTH=true; shift ;;
        --permit-root-login) PERMIT_ROOT_LOGIN="$2"; shift 2 ;;
        --enable-games) ENABLE_GAMES=true; shift ;;
        --with-edge-ai) WANT_EDGE_AI=true; shift ;;
        --no-edge-ai) WANT_EDGE_AI=false; shift ;;
        --edge-ai-runtime) EDGE_AI_RUNTIME="$2"; shift 2 ;;
        --edge-ai-models) EDGE_AI_MODELS="$2"; shift 2 ;;
        --edge-ai-model-default) EDGE_AI_MODEL_DEFAULT="$2"; shift 2 ;;
        --with-edge-ai-analysis) WANT_EDGE_AI_ANALYSIS=true; shift ;;
        --with-assistant) WANT_ASSISTANT=true; shift ;;
        # edge-ai-tts (VN voice synthesis) — CPU-only, self-contained (NO edge-ai
        # dependency). Independent tri-state, unlike --with-edge-ai-analysis's fold.
        --with-edge-ai-tts) WANT_EDGE_AI_TTS=true; shift ;;
        --no-edge-ai-tts) WANT_EDGE_AI_TTS=false; shift ;;
        # Character Studio (VN) frontend remote — OPTIONAL service (DEFAULT-OFF, admin
        # gate). --with-character-studio folds 'character-studio' into OPTIONAL_SERVICES;
        # a CLIENT/standalone desktop is not a cluster member, so it is a no-op there.
        --with-character-studio) WANT_CHARACTER_STUDIO=true; shift ;;
        --no-character-studio) WANT_CHARACTER_STUDIO=false; shift ;;
        # Character Forge (3D) — OPTIONAL multi-app slug (DEFAULT-OFF, admin gate):
        # BFF db + BFF api + UI remote. --with-character-forge folds 'character-forge'
        # into OPTIONAL_SERVICES; no-op on a CLIENT/standalone desktop (not a cluster
        # member). See docs/XR-CHAT.md.
        --with-character-forge) WANT_CHARACTER_FORGE=true; shift ;;
        --no-character-forge) WANT_CHARACTER_FORGE=false; shift ;;
        # Tor v3 onion (hidden) service — a NODE service (DEFAULT-OFF) that exposes the
        # in-cluster fe-gateway as a .onion. Opt-in only; no-op on CLIENT/standalone.
        --with-tor) WANT_TOR=true; shift ;;
        --no-tor) WANT_TOR=false; shift ;;
        # Mesh-node identity provider (I6) — casdoor DEFAULT = zero change; external
        # providers validated fail-closed right after parsing (see _validate_idp).
        --idp)           IDP="$2";           shift 2 ;;
        --idp-issuer)    IDP_ISSUER="$2";    shift 2 ;;
        --idp-client-id) IDP_CLIENT_ID="$2"; shift 2 ;;
        --idp-jwks)      IDP_JWKS="$2";      shift 2 ;;
        # Mesh secrets store (#224) — "" = offline default, zero change; validated
        # fail-closed below (_validate_vault), baked by bake_vault_conf on node roles.
        --vault-addr)      VAULT_ADDR="$2";      shift 2 ;;
        --vault-external-addr) VAULT_EXTERNAL_ADDR="$2"; shift 2 ;;
        --trust-ca) trust_ca_add "${2:-}"; shift 2 ;;   # repeatable PEM file (#588)
        --skip-mesh) SKIP_MESH=true; MESH_FORCED=off; shift ;;
        --skip-tailscale) SKIP_TAILSCALE=true; shift ;;
        # Composable mesh toggle (wins over a role's default; e.g. force the tailnet
        # agent onto a standalone desktop, or strip it off a client image).
        --with-tailscale|--with-mesh) SKIP_MESH=false; SKIP_TAILSCALE=false; MESH_FORCED=on; shift ;;
        --no-tailscale|--no-mesh) SKIP_MESH=true; MESH_FORCED=off; shift ;;
        --skip-kernel) SKIP_KERNEL=true; shift ;;
        --skip-clean) SKIP_CLEAN=true; shift ;;
        # ── Artifact selection ──
        --img) BUILD_IMG=true; shift ;;
        --no-img) BUILD_IMG=false; shift ;;
        --img-size) ROOT_MiB="$2"; IMG_SIZE_SET=true; shift 2 ;;
        --grow)     GROW_POLICY="$2"; shift 2 ;;
        --no-grow)  GROW_POLICY="none"; shift ;;
        --compress) COMPRESS_IMG=true; shift ;;
        --compress-level)
            case "${2:-}" in [0-9]) ;; *) err "--compress-level must be a single digit 0-9 (got '${2:-}')"; exit 1 ;; esac
            COMPRESS_LEVEL="$2"; shift 2 ;;
        --live-iso) LIVE_ISO=true; shift ;;
        --installer-iso) INSTALLER_ISO=true; shift ;;
        --tar) BUILD_TAR=true; shift ;;
        --no-tar) BUILD_TAR=false; shift ;;
        # --no-live-iso cleanly disables the (now-default) live ISO. It does NOT
        # imply the installer ISO — pass --installer-iso explicitly for that.
        --no-live-iso) LIVE_ISO=false; shift ;;
        # Legacy alias: --skip-iso meant "stage4 only". The .img is now the default
        # deliverable; this simply ensures no ISO is built (already the default).
        --skip-iso|--no-iso) LIVE_ISO=false; INSTALLER_ISO=false; shift ;;
        --resume) RESUME=true; shift ;;
        --from-step) [ -n "${2:-}" ] || { err "--from-step needs a STEP (package-stage4, image-raw, image-live or image-installer)"; exit 1; }
                     FROM_STEP="$2"; shift 2 ;;
        # User package deltas (validated + mandatory-floor-checked below). x86 has
        # no -p/--extra-packages; --packages-add is the add spelling here.
        --packages-add) PACKAGES_ADD="$2"; shift 2 ;;
        --packages-drop) PACKAGES_DROP="$2"; shift 2 ;;
        --print-plan) PRINT_PLAN=true; shift ;;
        # ── Studio Desktop step (scripts/_desktop-config-lib.sh) ──
        --desktop-sessions)      DC_SESSIONS="$2";        shift 2 ;;
        --default-session)       DC_DEFAULT_SESSION="$2"; shift 2 ;;
        --video-cards)           DC_VIDEO_CARDS="$2";     shift 2 ;;
        --extra-local-users)     DC_EXTRA_USERS="$2";     shift 2 ;;
        --extra-local-pass-file) DC_EXTRA_PASS_FILE="$2"; case "$2" in /*) ;; *) DC_EXTRA_PASS_FILE="${PWD}/$2" ;; esac; shift 2 ;;
        --flatpak-apps)          DC_FLATPAK_APPS="$2";    shift 2 ;;
        --flatpak-remotes)       DC_FLATPAK_REMOTES="$2"; shift 2 ;;
        --python-extra-targets)  PT_EXTRA_TARGETS="$2";   shift 2 ;;
        --python-single-target)  PT_SINGLE_TARGET="$2";   shift 2 ;;
        --package-use)           DC_PACKAGE_USE="$2";     shift 2 ;;
        --accept-keywords)       DC_ACCEPT_KEYWORDS="$2"; shift 2 ;;
        --pretend-only)          PRETEND_ONLY=true;       shift ;;
        # ── STANDALONE hardened desktop (no mesh / no SSO / local login) ──
        --standalone) STANDALONE=true; shift ;;
        # ── UNAFFILIATED plain desktop (standalone + zero HugMesh affiliation) ──
        --unaffiliated) UNAFFILIATED=true; shift ;;
        --skip-sso) SKIP_SSO=true; SSO_FORCED=off; shift ;;
        # Composable SSO toggle (wins over a role's default).
        --with-sso) SKIP_SSO=false; SSO_FORCED=on; shift ;;
        --no-sso) SKIP_SSO=true; SSO_FORCED=off; shift ;;
        --sso-issuer) SSO_ISSUER="${2:-}"; shift 2 ;;
        # ── Home directory: mode + per-user ecryptfs + dockerized stack code ──
        --home-mode) HOME_MODE="$2"; shift 2 ;;
        --home-device) HOME_DEVICE="$2"; shift 2 ;;
        --home-backup) HOME_BACKUP="$2"; shift 2 ;;
        --home-encrypted) HOME_ENCRYPTED=true; shift ;;
        --home-seed-code) HOME_SEED_CODE="$2"; shift 2 ;;
        --home-seed-code-from) HOME_SEED_CODE_FROM="$2"; shift 2 ;;
        # Reuse a Gentoo distfiles cache from an attached/mounted drive (skip re-downloads).
        --distdir) DISTDIR_SRC="$2"; shift 2 ;;
        # Shared build-asset root (seed cache + fleet distfiles); opt out entirely.
        --shared-assets) SHARED_ASSETS_DIR="$2"; shift 2 ;;
        --no-shared-assets) SHARED_ASSETS_ENABLED=false; shift ;;
        --no-kernel-cache) KERNEL_CACHE_ENABLED=false; shift ;;
        # PREBUILD the binpkg pool then stop before image assembly (shared-binpkg).
        --packages-only) PACKAGES_ONLY=true; shift ;;
        # Accept an image whose requested package set did not fully merge (the
        # completeness gate warns instead of failing). See ALLOW_MISSING_PACKAGES.
        --allow-missing-packages) ALLOW_MISSING_PACKAGES=true; shift ;;
        # Skip the read-only --pretend plan preview (see EMERGE_PLAN_ENABLED).
        --no-emerge-plan) EMERGE_PLAN_ENABLED=false; shift ;;
        # Live ISO: add a "copy to RAM (removable)" boot path so the stick can be pulled.
        --live-toram) LIVE_TORAM=true; shift ;;
        --no-live-toram) LIVE_TORAM=false; shift ;;
        # Installer front-ends + cached/uncached + source-bundle.
        --installer-ui) INSTALLER_UI="$2"; shift 2 ;;
        --cached)   ISO_CACHED=true; shift ;;
        --uncached) ISO_CACHED=false; shift ;;
        --bundle-source)    BUNDLE_SOURCE=true; shift ;;
        --no-bundle-source) BUNDLE_SOURCE=false; shift ;;
        # ── Desktop branding (any desktop image; composable) ──
        --theme)            BRANDING_THEME="$2"; shift 2 ;;
        --branding-dir)     BRANDING_DIR="$2"; shift 2 ;;
        --wallpaper)        BRAND_WALLPAPER="$2"; shift 2 ;;
        --grub-background)  BRAND_GRUB_BG="$2"; shift 2 ;;
        --grub-theme)       BRAND_GRUB_THEME="$2"; shift 2 ;;
        --login-background) BRAND_LOGIN_BG="$2"; shift 2 ;;
        --brand-logo)       BRAND_LOGO="$2"; shift 2 ;;
        --accent-color)     BRAND_ACCENT="$2"; shift 2 ;;
        --color-scheme)     BRAND_COLOR_SCHEME="$2"; shift 2 ;;
        --brand-locked)     BRAND_LOCKED=true; shift ;;
        # ── Egress VPN (NetworkManager) ──
        --egress-vpn)        EGRESS_VPN_FILE="$2"; shift 2 ;;
        --egress-vpn-locked) EGRESS_VPN_LOCKED=true; shift ;;
        # ── Monolithic kernel (built-in vs modules) ──
        --kernel-builtin)    KERNEL_BUILTIN=true; shift ;;
        # ── Network/host security stack ──
        --proxy-stack)       PROXY_STACK=true; shift ;;
        --no-proxy-stack)    PROXY_STACK=false; shift ;;
        --snort)             SNORT_IDS=true; shift ;;
        --no-snort)          SNORT_IDS=false; shift ;;
        --linux-firmware|--no-linux-firmware)
            [ "$1" = "--linux-firmware" ] && LINUX_FIRMWARE=true || LINUX_FIRMWARE=false; shift ;;
        --extra-drivers)     EXTRA_DRIVERS="$2"; shift 2 ;;
        --with-aide)         WANT_AIDE=true; shift ;;
        --no-aide)           WANT_AIDE=false; shift ;;
        --capable) CAPABLE=true; shift ;;
        --compile-heavy-apps) HEAVY_FROM_SOURCE=true; shift ;;
        --local-user) LOCAL_USER="$2"; shift 2 ;;
        --local-pass|--local-user-password) LOCAL_USER_PASS="$2"; shift 2 ;;
        --local-pass-file)    LOCAL_PASS_FILE="$2"; case "$2" in /*) ;; *) LOCAL_PASS_FILE="${PWD}/$2" ;; esac; shift 2 ;;
        --local-admin)        LOCAL_ADMIN=true; shift ;;
        # ── GPU driver matrix (all common cards; free default) ──
        --gpu-driver) GPU_DRIVER="$2"; shift 2 ;;
        --nvidia) GPU_DRIVER="nvidia"; shift ;;                           # alias: proprietary NVIDIA
        --nvidia-driver) case "$2" in                                    # back-compat (open|proprietary)
                             open) GPU_DRIVER="nvidia-free" ;;
                             proprietary) GPU_DRIVER="nvidia" ;;
                             *) GPU_DRIVER="$2" ;;
                         esac; shift 2 ;;
        --nvidia-cuda) NVIDIA_CUDA=true; shift ;;
        # ── Root LUKS2 full-disk encryption (installed system) ──
        --encrypt-root) ENCRYPT_ROOT=true; shift ;;
        --luks-pass|--root-unlock-pass) LUKS_PASS="$2"; shift 2 ;;
        --luks-pass-file|--root-unlock-pass-file) LUKS_PASS_FILE="$2"; case "$2" in /*) ;; *) LUKS_PASS_FILE="${PWD}/$2" ;; esac; shift 2 ;;
        --unlock-keyfile) UNLOCK_KEYFILE="$2"; shift 2 ;;   # boot|login
        --unlock-yubikey) UNLOCK_YUBIKEY="$2"; shift 2 ;;   # boot|login
        # ── External media data device (Vaults + Steam) ──
        --media-data) MEDIA_DATA=true; MEDIA_DATA_FORCED=on; shift ;;
        --no-media-data) MEDIA_DATA=false; MEDIA_DATA_FORCED=off; shift ;;
        --media-label) MEDIA_LABEL="$2"; shift 2 ;;
        --steam) STEAM_DELIVERY="$2"; shift 2 ;;            # flatpak|native|none
        --with-sunshine) WANT_SUNSHINE=true; shift ;;       # thin-desktop stream host (client desktops)
        --no-sunshine) WANT_SUNSHINE=false; shift ;;
        --no-vaults) VAULTS_ENABLED=false; shift ;;
        # ── Seed-from-running-system + home archive ──
        --seed-packages-from) SEED_PACKAGES_FROM="$2"; shift 2 ;;
        --include-home-archive) INCLUDE_HOME_ARCHIVE="$2"; shift 2 ;;
        # ── Secure Boot + KEYS USB ──
        --secure-boot) SECURE_BOOT=true; shift ;;
        --no-secure-boot) SECURE_BOOT=false; shift ;;
        --keys-usb) KEYS_USB="$2"; shift 2 ;;
        --secureboot-key) SECUREBOOT_KEY="$2"; shift 2 ;;
        --secureboot-cert) SECUREBOOT_CERT="$2"; shift 2 ;;
        -h|--help) usage 0 ;;
        *) err "Unknown option: $1"; usage 1 ;;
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
NN_NM_OPENVPN=true   # NetworkManager's OpenVPN plugin builds natively here
nn_validate || exit 1

# Comma tolerance: accept "akkoma,tuwunel" (the CSV spelling GUIs/configs tend to
# emit) as well as the native space-separated list — normalized HERE, right after
# arg parse, so every downstream word-split (`_opt_selected`, the games/edge-ai
# `case " ${OPTIONAL_SERVICES} "` folds) sees clean slugs. Mirrors DOMAINS.
OPTIONAL_SERVICES="${OPTIONAL_SERVICES//,/ }"

# A list of ONLY explicit-deselect tokens ("-anubis") is a veto, not a selection: it
# keeps the built-in default instead of replacing it (hugmesh-generator#384). Runs
# AFTER the comma normalisation (so "-anubis,-foo" is seen as tokens) and BEFORE the
# `all` expansion below (a list holding `all` is not negative-only, so that arm is
# untouched). The rule lives in scripts/_optional-services-lib.sh, once, for both builders.
_opt_negative_only_keeps_defaults

# FULL-SET sentinel: OPTIONAL_SERVICES=all (or --all-services, which sets the same
# token) expands to EVERY user-level slug. Done HERE — after arg parse, before the
# games/edge-ai/tor/character-studio opt-in folds and BEFORE EXCLUDE_SERVICES
# subtracts — so `all` is just a positive allow-list of the whole set and
# EXCLUDE_SERVICES still removes from it (e.g. OPTIONAL_SERVICES=all +
# EXCLUDE_SERVICES="games owncast" => everything but games/owncast). A bare `all`
# anywhere in the list expands the whole token to the full set (operators write
# `all`, not `all akkoma`). Mirrors build-rpi5-stage4.sh.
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

# Edge-AI service selection: the edge-ai ROLE auto-selects 'edge-ai' (unless
# --no-edge-ai); --with-edge-ai folds it onto any GPU k8s role. Idempotent. When
# unselected, gate_optional_services() prunes the edge-ai app/manifests/route/rows.
EDGE_AI_WANT=false
${EDGE_AI} && [ "${WANT_EDGE_AI}" != "false" ] && EDGE_AI_WANT=true
[ "${WANT_EDGE_AI}" = "true" ] && EDGE_AI_WANT=true
# NOTE (hugmesh-generator#615): the CLIENT refusal for this service is NOT here. It
# used to sit at this line and read ROLE_CLIENT's early `false` default for every
# role, so it never fired. It lives after the STANDALONE fold, with the tor drop
# ("Cluster-only optional services: CLIENT roles never carry them").
if ${EDGE_AI_WANT}; then
    case " ${OPTIONAL_SERVICES} " in
        *" edge-ai "*) ;;
        *) OPTIONAL_SERVICES="${OPTIONAL_SERVICES} edge-ai" ;;
    esac
fi

# Tor NODE service selection: --with-tor folds 'tor' into OPTIONAL_SERVICES
# (idempotent). Never auto-selected — purely opt-in via --with-tor / OPTIONAL_SERVICES /
# brand.conf. The fold stays HERE (before the EXCLUDE_SERVICES leg, so
# --exclude-services tor still wins). It does NOT decide the CLIENT case: ROLE_CLIENT
# is resolved by the role case block further down, so a check here would read its
# `false` default for every role — it did, and `--with-tor --role desktop` emerged
# net-vpn/tor on a desktop (hugmesh-generator#583 item 6). The CLIENT strip lives
# right after the STANDALONE fold ("Tor NODE service: CLIENT roles never carry it").
WANT_TOR="${WANT_TOR:-}"
if [ "${WANT_TOR}" = "true" ]; then
    case " ${OPTIONAL_SERVICES} " in
        *" tor "*) ;;
        *) OPTIONAL_SERVICES="${OPTIONAL_SERVICES} tor" ;;
    esac
fi

# Character Studio (VN) selection: --with-character-studio folds 'character-studio'
# into OPTIONAL_SERVICES (idempotent). DEFAULT-OFF; never auto-selected. A
# CLIENT/standalone desktop is not a cluster member, so it is a no-op there (the
# gate prunes the slug anyway when the cluster tree is absent).
WANT_CHARACTER_STUDIO="${WANT_CHARACTER_STUDIO:-}"
# NOTE (hugmesh-generator#615): the CLIENT refusal for this service is NOT here. It
# used to sit at this line and read ROLE_CLIENT's early `false` default for every
# role, so it never fired. It lives after the STANDALONE fold, with the tor drop
# ("Cluster-only optional services: CLIENT roles never carry them").
if [ "${WANT_CHARACTER_STUDIO}" = "true" ]; then
    case " ${OPTIONAL_SERVICES} " in
        *" character-studio "*) ;;
        *) OPTIONAL_SERVICES="${OPTIONAL_SERVICES} character-studio" ;;
    esac
fi

# Character Forge (3D) selection: --with-character-forge folds 'character-forge'
# into OPTIONAL_SERVICES (idempotent). DEFAULT-OFF; never auto-selected. A
# CLIENT/standalone desktop is not a cluster member, so it is a no-op there (the
# gate prunes the slug anyway when the cluster tree is absent).
WANT_CHARACTER_FORGE="${WANT_CHARACTER_FORGE:-}"
# NOTE (hugmesh-generator#615): the CLIENT refusal for this service is NOT here. It
# used to sit at this line and read ROLE_CLIENT's early `false` default for every
# role, so it never fired. It lives after the STANDALONE fold, with the tor drop
# ("Cluster-only optional services: CLIENT roles never carry them").
if [ "${WANT_CHARACTER_FORGE}" = "true" ]; then
    case " ${OPTIONAL_SERVICES} " in
        *" character-forge "*) ;;
        *) OPTIONAL_SERVICES="${OPTIONAL_SERVICES} character-forge" ;;
    esac
fi

# --with-edge-ai-analysis folds the analysis API (task verdicts to the mesh) AND its
# edge-ai dependency. The container image is a SEPARATE build artifact — opt-in only.
if [ "${WANT_EDGE_AI_ANALYSIS}" = "true" ]; then
    case " ${OPTIONAL_SERVICES} " in *" edge-ai "*) ;; *) OPTIONAL_SERVICES="${OPTIONAL_SERVICES} edge-ai" ;; esac
    case " ${OPTIONAL_SERVICES} " in *" edge-ai-analysis "*) ;; *) OPTIONAL_SERVICES="${OPTIONAL_SERVICES} edge-ai-analysis" ;; esac
fi
# --with-assistant does the same for the AI chat web app.
if [ "${WANT_ASSISTANT}" = "true" ]; then
    case " ${OPTIONAL_SERVICES} " in *" edge-ai "*) ;; *) OPTIONAL_SERVICES="${OPTIONAL_SERVICES} edge-ai" ;; esac
    case " ${OPTIONAL_SERVICES} " in *" assistant "*) ;; *) OPTIONAL_SERVICES="${OPTIONAL_SERVICES} assistant" ;; esac
fi
# NOTE (2026-08-26): the edge-ai-analysis dependsOn-edge-ai guard USED TO SIT HERE,
# at top level — i.e. BEFORE the EXCLUDE_SERVICES subtraction ~30 lines below. That
# ordering is why `--optional-services "edge-ai edge-ai-analysis"
# --exclude-services edge-ai` shipped the analysis wrapper with NO model server
# behind it: the guard saw edge-ai still selected and kept the wrapper, and only
# then did EXCLUDE_SERVICES remove edge-ai. The guard now runs INSIDE
# gate_optional_services() (scripts/_optional-services-lib.sh), which is the LAST
# word on the selection and therefore sees the post-exclusion list — matching
# build-rpi5-stage4.sh, which always had it there and was never wrong.
#
# CONSEQUENCE, stated honestly: PLAN_OPTIONAL_SERVICES is printed BEFORE the gate
# runs, so a build that will drop edge-ai-analysis still lists it in the plan. That
# is exactly what build-rpi5-stage4.sh has always done; the BAKED TREE is correct on
# both, and the plan line is a preview, not the contract.

# edge-ai-tts (VN voice synthesis) selection: --with-edge-ai-tts folds 'edge-ai-tts'
# into OPTIONAL_SERVICES (idempotent). DEFAULT-OFF; never auto-selected. UNLIKE
# edge-ai-analysis, it has NO edge-ai dependency (CPU-only, self-contained) — no
# fold-in of 'edge-ai' and no dependency-drop guard. A CLIENT/standalone desktop is
# not a cluster member, so it is a no-op there (the gate prunes the slug anyway when
# the cluster tree is absent).
WANT_EDGE_AI_TTS="${WANT_EDGE_AI_TTS:-}"
# NOTE (hugmesh-generator#615): the CLIENT refusal for this service is NOT here. It
# used to sit at this line and read ROLE_CLIENT's early `false` default for every
# role, so it never fired. It lives after the STANDALONE fold, with the tor drop
# ("Cluster-only optional services: CLIENT roles never carry them").
if [ "${WANT_EDGE_AI_TTS}" = "true" ]; then
    case " ${OPTIONAL_SERVICES} " in
        *" edge-ai-tts "*) ;;
        *) OPTIONAL_SERVICES="${OPTIONAL_SERVICES} edge-ai-tts" ;;
    esac
fi

# EXCLUDE_SERVICES — apply the SUBTRACTIVE build-time exclusion LAST, so a slug
# listed here is force-OFF regardless of how it became selected (built-in default,
# brand.conf, --optional-services, the 'all' sentinel, or any opt-in fold above).
# gate_optional_services then prunes every excluded slug's Application/manifests/
# routes/rows from the baked tree and _opt_render_installed_services renders it
# installed:"false" in BOTH the ConfigMap and the 13a ApplicationSet, so the rest
# of the stack degrades gracefully. A slug may legitimately appear in
# EXCLUDE_SERVICES even if it was never selected (idempotent no-op).
# Whitespace/comma separated. Mirrors build-rpi5-stage4.sh.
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

# ── FAIL-CLOSED optional-service slug validation (2026-08-26) ────────────────
# WHAT WAS OBSERVED: --optional-services accepted anything. The value is consumed
# ONLY by _opt_selected(), a bare `[ "${s}" = "$1" ]` compare driven by
# gate_optional_services()' hardcoded slug loop, so an unrecognised token matches
# no arm and is simply dropped on the floor. A typo (`akoma`) silently produced an
# image with no Akkoma; a registered-but-ungated infra slug (`metrics-server`)
# looked accepted and gated nothing; `coturn`/`meshbridge` — registered,
# `gate: runtime`, and read by NOTHING this builder sources — looked accepted too,
# and that one is worse than silence: the operator gets an AFFIRMATIVE signal for a
# flag nothing will honour. (anubis was in that list too until the shared-gate
# extraction; it now HAS a consumer here — see DESELECTABLE_OPTIONAL_SERVICES and
# the EXCLUDE_SERVICES leg below.) None of them printed a word of warning. The
# MANAGED_SERVICES sibling has failed closed on an unknown id since it shipped
# (validate_managed_services -> _mgd_die); this is the same posture for the
# optional-services path, and for the EXCLUDE_SERVICES knob, where a typo is worse
# still: the operator asked for a service to be REMOVED and it shipped anyway.
#
# RUNS HERE, deliberately: AFTER the `all` sentinel expansion and every
# --with-<x> fold (so `all` and the folded slugs are already real slugs by now)
# and AFTER EXCLUDE_SERVICES subtracts. EXCLUDE_SERVICES itself is read, never
# rewritten, by that block, so validating it here still catches a typo in it.
# Multi-line on purpose: the test suite sed-extracts these functions with the
# repo-standard `/^name() {/,/^}/` range, which a one-line body defeats.
#
# DEFINED BEFORE IT IS CALLED, and that ordering is load-bearing, not style: the
# call below is a TOP-LEVEL statement, so bash resolves it at the moment it reaches
# this line. Moving the definition after it leaves `bash -n` perfectly happy and
# makes EVERY invocation of this script die with "validate_optional_services:
# command not found" (rc=127). The same is true of the `source` line that supplies
# the _opt_svc_* primitives. The suite asserts BOTH orderings AND runs this script
# for real, because a static extraction of the function bodies into a scratch file
# re-orders them and structurally cannot see a definition-after-use fault.
# _opt_svc_die / _opt_svc_known / _opt_svc_gated / _opt_svc_selectable /
# _opt_svc_deselectable are NOT defined here. They live in
# scripts/_optional-services-lib.sh, sourced at the top of this file (line ~60),
# alongside gate_optional_services() and every other `_opt_*` function. A local
# copy here would be defined AFTER that source line, so BASH WOULD RUN THE LOCAL
# COPY — which is exactly how three optional-service defects shipped on x86 only,
# and is why tests/stack/test-optional-services-exclude.sh fails any builder that
# defines an `_opt_*` name. What this builder owns is the four CONSTANTS above
# (its own registry columns) and the policy below.
validate_optional_services() {
    # Separate declaration lines: bash 5.3 localises every name in a `local a=$1
    # b=$a` list BEFORE any assignment runs, so the second would die under set -u.
    local _tok
    local _base
    # ── the SELECTION knob ────────────────────────────────────────────────────
    for _tok in ${OPTIONAL_SERVICES}; do
        _base="${_tok#no-}"; _base="${_base#-}"
        if [ "${_base}" != "${_tok}" ]; then
            # An EXPLICIT-DESELECT token. This used to be refused wholesale as an
            # "rpi5-only spelling", and that was true only while this builder had
            # no anubis handling — defect #2 of the x86 drift. The gate is now ONE
            # sourced library, so _opt_anubis_installed() resolves here identically
            # to rpi5 and `-anubis` genuinely works. Refusing it left an x86
            # `--env prod` build with NO way to turn the public PoW shield off:
            # --exclude-services cannot, because the ENV-conditional decision never
            # reads EXCLUDE_SERVICES. So the refusal is per-slug now, not blanket.
            _opt_svc_deselectable "${_base}" || _opt_svc_die \
                "'${_tok}' uses the '-<slug>' / 'no-<slug>' EXPLICIT-DESELECT spelling, which is honoured for exactly these slugs: ${DESELECTABLE_OPTIONAL_SERVICES}. It is read ONLY by _opt_anubis_installed() in scripts/_optional-services-lib.sh, because anubis is the only slug whose install decision is ENV-conditional instead of plain presence. For '${_base}', absence from --optional-services ALREADY means off, so this token would match no arm and be silently ignored — on BOTH builders. To drop a default-on service use --exclude-services '${_base}' (EXCLUDE_SERVICES), which subtracts AFTER the 'all' sentinel expands."
        fi
        _opt_svc_known "${_base}" || _opt_svc_die \
            "unknown optional-service slug '${_base}'. Known slugs: ${KNOWN_OPTIONAL_SERVICES}. See specs/cluster/optional-services.yaml."
        # Two DIFFERENT refusals, because the operator's next move differs.
        _opt_svc_gated "${_base}" || _opt_svc_die \
            "'${_base}' is REGISTERED but not GATED ANYWHERE (specs/cluster/optional-services.yaml gives it 'gate: none'): no gate_optional_services arm, no installed-services ConfigMap key and no 13a ApplicationSet element read it, in either builder. Selecting it would do nothing at build time OR at runtime. Refusing rather than silently ignoring it. Selectable slugs: ${SELECTABLE_OPTIONAL_SERVICES}."
        _opt_svc_selectable "${_base}" || _opt_svc_die \
            "'${_base}' is RUNTIME-ONLY on this builder (specs/cluster/optional-services.yaml does not list x86 in its 'buildGate:'): --optional-services cannot bake it, because nothing this builder sources reads it out of the selection. Turn it on/off on the LIVE cluster instead: flip the '${_base}' key in manifests/policy/installed-services-configmap.yaml and the matching element in apps/13a-optional-services.yaml (or its OptionalService CR). Refusing rather than accepting a flag this builder honours nowhere. Selectable slugs: ${SELECTABLE_OPTIONAL_SERVICES}."
    done
    # ── the SUBTRACTIVE knob ──────────────────────────────────────────────────
    # EXCLUDE_SERVICES is read, never rewritten, by the subtraction block above, so
    # validating it here still catches a typo in it. Two refusals are specific to
    # this knob:
    #   * a deselect spelling here is a DOUBLE NEGATIVE honoured by nothing;
    #   * an ENV-CONDITIONAL slug cannot be turned off by subtraction at all.
    #     `--exclude-services anubis` removes the token from OPTIONAL_SERVICES and
    #     _opt_anubis_installed() then falls through to the ENV default, so in prod
    #     the shield stays UP and the operator was told nothing. That is the exact
    #     empty-promise shape this validator exists to abolish, so it is refused
    #     and pointed at the negative token, which does work.
    for _tok in ${EXCLUDE_SERVICES//,/ }; do
        _base="${_tok#no-}"; _base="${_base#-}"
        [ "${_base}" = "${_tok}" ] || _opt_svc_die \
            "'${_tok}' uses the '-<slug>' / 'no-<slug>' explicit-deselect spelling inside --exclude-services, which is a double negative honoured by nothing: EXCLUDE_SERVICES subtracts whole tokens from the selection, and no code path ever compares one to '-${_base}'. Use --exclude-services '${_base}'."
        _opt_svc_known "${_base}" || _opt_svc_die \
            "unknown optional-service slug '${_base}'. Known slugs: ${KNOWN_OPTIONAL_SERVICES}. See specs/cluster/optional-services.yaml."
        _opt_svc_gated "${_base}" || _opt_svc_die \
            "'${_base}' is REGISTERED but not GATED ANYWHERE (specs/cluster/optional-services.yaml gives it 'gate: none'): no gate_optional_services arm, no installed-services ConfigMap key and no 13a ApplicationSet element read it, in either builder. Excluding it would do nothing at build time OR at runtime. Refusing rather than silently ignoring it. Selectable slugs: ${SELECTABLE_OPTIONAL_SERVICES}."
        _opt_svc_selectable "${_base}" || _opt_svc_die \
            "'${_base}' is RUNTIME-ONLY on this builder (specs/cluster/optional-services.yaml does not list x86 in its 'buildGate:'): --exclude-services cannot un-bake what was never bakeable here, which is the same empty promise as selecting it. Turn it on/off on the LIVE cluster instead: flip the '${_base}' key in manifests/policy/installed-services-configmap.yaml and the matching element in apps/13a-optional-services.yaml (or its OptionalService CR). Selectable slugs: ${SELECTABLE_OPTIONAL_SERVICES}."
        _opt_svc_deselectable "${_base}" && _opt_svc_die \
            "'${_base}' is ENV-CONDITIONAL and CANNOT be turned off by --exclude-services. Subtraction only removes the token from the selection; _opt_anubis_installed() then falls through to the ENV default, so an '--env prod' build would ship '${_base}' ON anyway and say nothing. Use --optional-services '-${_base}' (or 'no-${_base}'), the explicit-deselect spelling, which this builder honours for: ${DESELECTABLE_OPTIONAL_SERVICES}."
    done
    unset _tok _base
}
validate_optional_services

# ── Validate role; derive GPU, hostname, node labels and init/join intent ──
# Node labels/taints are applied at RUNTIME by provision.sh from the KEYS stick;
# the image only bakes: the /etc/hugmesh/role marker, the OpenRC service set,
# the GPU stack (or not), and headscale-in-runlevel. The label/init hints below
# are recorded for the build summary + gen-provision-keys.sh guidance.
# ONE normalization point for the whole script: every accepted spelling folds to its
# canonical token HERE, so nothing downstream — not the case block below, not the
# artifact name, not /etc/hugmesh/role — can ever see two spellings of one role.
ROLE="$(hugmesh_role_validate "${ROLE}" x86)" || exit 1
ROLE_HEADSCALE=false         # headscale runs in the runlevel (pki/omnibus)
ROLE_K8S="worker"            # kubeadm join vs init vs single-node
ROLE_LABELS=""               # informational: node labels the KEYS stick should set
# hugmesh.net/games=true is the games TIER label (namespaces/namespaces.yaml): the
# games BFF pins compute=gpu, but casdoor-games, its Postgres and init Job, the games
# BFF's Postgres and Cassandra, the keyspace Job and the games portal all pin
# games=true, so a GPU node labelled compute=gpu alone runs the BFF and leaves every
# one of those Pending. keys-template/examples/provision.host.json sets both;
# tests/scripts/test-games-two-realms.sh holds this table and the hint below to it.
ROLE_CLIENT=false            # true for person-device desktop roles (laptop/chromebook/desktop)
case "${ROLE}" in
    pki)
        GPU=false; ROLE_HEADSCALE=true; ROLE_K8S="control-plane"
        ROLE_LABELS="hugmesh.net/pki=true (+ role=pki via provision.sh)"
        [ -z "${HOSTNAME}" ] && HOSTNAME="$(hugmesh_role_hostname x86 "${ROLE}" "${BRAND}")" ;;
    backend)
        GPU=false; ROLE_K8S="worker"
        ROLE_LABELS="hugmesh.net/backend=true"
        [ -z "${HOSTNAME}" ] && HOSTNAME="$(hugmesh_role_hostname x86 "${ROLE}" "${BRAND}")" ;;
    frontend)
        GPU=false; ROLE_K8S="worker"
        ROLE_LABELS="hugmesh.net/frontend=true"
        [ -z "${HOSTNAME}" ] && HOSTNAME="$(hugmesh_role_hostname x86 "${ROLE}" "${BRAND}")" ;;
    backend-gpu)
        GPU=true; ROLE_K8S="worker"
        ROLE_LABELS="hugmesh.net/backend=true,hugmesh.net/compute=gpu,hugmesh.net/games=true"
        # Derives ${BRAND}-backend-gpu like every other node role. (The legacy
        # ${BRAND}-host default was retired 2026-10-30 — see HOSTNAME DEFAULTS in
        # scripts/_roles-lib.sh for why nothing depended on it.)
        [ -z "${HOSTNAME}" ] && HOSTNAME="$(hugmesh_role_hostname x86 "${ROLE}" "${BRAND}")" ;;
    omnibus)
        GPU=true; ROLE_HEADSCALE=true; ROLE_K8S="single-node"
        ROLE_LABELS="hugmesh.net/pki=true,hugmesh.net/backend=true,hugmesh.net/frontend=true,hugmesh.net/compute=gpu,hugmesh.net/games=true"
        [ -z "${HOSTNAME}" ] && HOSTNAME="$(hugmesh_role_hostname x86 "${ROLE}" "${BRAND}")" ;;
    # ── EDGE-AI (GPU inference) NODE — a backend-gpu worker whose PURPOSE is serving an
    # AI model API to the mesh. Defaults the PROPRIETARY NVIDIA driver + CUDA, bakes
    # the nvidia container runtime + nvidia-container-toolkit, and AUTO-SELECTS the
    # edge-ai cluster service (Ollama, OpenAI-compatible /v1). Same machinery on x86
    # (RTX host) and the Jetson Orin Nano (arm64 — see specs-jetson). Other mesh
    # nodes consume the API over k8s (ClusterIP) AND the tailnet (be-gateway route).
    edge-ai)
        GPU=true; ROLE_K8S="worker"; EDGE_AI=true
        [ -z "${GPU_DRIVER}" ] && GPU_DRIVER="nvidia"   # inference wants the proprietary blob (CUDA)
        ROLE_LABELS="hugmesh.net/backend=true,hugmesh.net/compute=gpu,hugmesh.net/games=true,hugmesh.net/edge-ai=true"
        [ -z "${HOSTNAME}" ] && HOSTNAME="$(hugmesh_role_hostname x86 "${ROLE}" "${BRAND}")" ;;
    # ── CLIENT (person-device) roles — see docs/CLIENT-IMAGES.md (ADR-16/FD-04..08).
    # These are DESKTOPS that join the tailnet + run the UI, NOT k8s nodes: no
    # headscale/containerd/kubelet, GPU on for DRI, ROLE_K8S=none, person-role+domain
    # tied. chromebook == laptop image targeting coreboot-UEFI (ADR-16; quirks land in
    # the desktop kernel fragment). 'desktop' is the opt-in full/thick variant.
    laptop|chromebook)
        GPU=true; ROLE_CLIENT=true; ROLE_K8S="none"; ROLE_HEADSCALE=false
        [ -z "${HOSTNAME}" ] && HOSTNAME="$(hugmesh_role_hostname x86 "${ROLE}" "${BRAND}")" ;;
    desktop)
        GPU=true; ROLE_CLIENT=true; ROLE_K8S="none"; ROLE_HEADSCALE=false
        # 'desktop' role DEFAULTS to the full/thick weight — but only when the operator
        # did not pass --desktop at all. The old test ([ thin ] && full) could not tell
        # "said nothing" from "explicitly said thin" and silently upgraded an explicit
        # --desktop thin to full — the thin-weight desktop image was unbuildable.
        ${DESKTOP_SET} || DESKTOP="full"
        [ -z "${HOSTNAME}" ] && HOSTNAME="$(hugmesh_role_hostname x86 "${ROLE}" "${BRAND}")" ;;
    # ── STANDALONE hardened desktop roles — self-contained personal workstations.
    # Reuse the CLIENT desktop machinery (ROLE_CLIENT=true → Xorg/lightdm/desktop
    # stack, kernel desktop fragment, sizing, GPU/DRI) but preset the STANDALONE
    # posture: NO mesh (headscale/tailscale), NO Casdoor/OIDC SSO, NO k8s/cluster
    # tree — a NORMAL LOCAL USER logs in with a build-set password. The GPU driver
    # defaults to FREE (open) drivers (--gpu-driver all-free, which uses nouveau for
    # NVIDIA); pick --gpu-driver nvidia for the proprietary blob, or amd-*/intel-*.
    # thick = the most-capable Plasma set.
    standalone-thin)
        GPU=true; ROLE_CLIENT=true; ROLE_K8S="none"; ROLE_HEADSCALE=false
        # The weight is IN THE ROLE NAME — a contradictory explicit --desktop is a
        # hard error (naming both sides), never a silent override; an agreeing
        # explicit flag is accepted as the no-op it is.
        if ${DESKTOP_SET} && [ "${DESKTOP}" != "thin" ]; then
            err "--desktop ${DESKTOP} contradicts --role standalone-thin (the role name pins the thin weight) — drop --desktop, or pick --role standalone-thick for the full weight"; exit 1
        fi
        STANDALONE=true; DESKTOP="thin"
        [ -z "${HOSTNAME}" ] && HOSTNAME="$(hugmesh_role_hostname x86 "${ROLE}" "${BRAND}")" ;;
    standalone-thick)
        GPU=true; ROLE_CLIENT=true; ROLE_K8S="none"; ROLE_HEADSCALE=false
        if ${DESKTOP_SET} && [ "${DESKTOP}" != "full" ]; then
            err "--desktop ${DESKTOP} contradicts --role ${ROLE} (the role name pins the full weight) — drop --desktop, or pick --role standalone-thin for the thin weight"; exit 1
        fi
        STANDALONE=true; DESKTOP="full"; CAPABLE=true
        [ -z "${HOSTNAME}" ] && HOSTNAME="$(hugmesh_role_hostname x86 "${ROLE}" "${BRAND}")" ;;
    # ── UNAFFILIATED plain desktop — standalone-thick weight with ZERO HugMesh
    # affiliation (see the UNAFFILIATED declaration + fold below). The hostname
    # default is assigned in the fold, AFTER the brand identity is neutralized.
    standalone-unaffiliated)
        GPU=true; ROLE_CLIENT=true; ROLE_K8S="none"; ROLE_HEADSCALE=false
        # standalone-thick weight by definition (see the UNAFFILIATED fold below) —
        # same contradiction rule as the named-weight standalone roles above.
        if ${DESKTOP_SET} && [ "${DESKTOP}" != "full" ]; then
            err "--desktop ${DESKTOP} contradicts --role standalone-unaffiliated (this role IS the standalone-thick/full weight) — drop --desktop"; exit 1
        fi
        STANDALONE=true; DESKTOP="full"; CAPABLE=true
        UNAFFILIATED=true ;;
    *)
        # UNREACHABLE via the CLI: hugmesh_role_validate already rejected anything
        # outside HUGMESH_ROLES_X86 (canonical or alias) before this block ran. Kept
        # as a fail-closed net for an in-script assignment that bypasses the parser.
        err "internal: role '${ROLE}' passed validation but has no arm here — the case block has drifted from HUGMESH_ROLES_X86 in scripts/_roles-lib.sh"
        exit 1 ;;
esac

# ── Tor NODE service: the ONE predicate (hugmesh-generator#583) ───────────────────
# The onion is a k8s NODE service fronting the cluster's fe-gateway; a CLIENT /
# standalone / unaffiliated desktop has no cluster to front. _tor_node_selected is the
# single predicate every tor gate below (SVCS, PKGS, PLAN_TOR_ONION) calls; it reads
# ROLE_CLIENT at CALL time, so it is right however late ROLE_CLIENT settles. The
# CLIENT selection itself is dropped (with a warning) after the STANDALONE fold below
# — the last place ROLE_CLIENT changes (`--role backend --standalone` turns a node
# role into a client there).
# TOR_NODE_PACKAGES / TOR_NODE_SERVICES must equal the tor entry's nodePackages /
# nodeServices in specs/cluster/optional-services.yaml (pinned by
# tests/scripts/test-tor-node-contract.sh). Decision 70 = B on #347: the DISTRO tor
# service is linked TOO, and hugmesh-tor-reconcile converges it idempotently.
TOR_NODE_PACKAGES=(net-vpn/tor)
TOR_NODE_SERVICES=(tor hugmesh-tor-reconcile)
_tor_node_selected() { ! ${ROLE_CLIENT} && _opt_selected tor; }

# ── UNAFFILIATED plain desktop (composable: --unaffiliated onto any client/
# standalone role, or the standalone-unaffiliated role arm above). Runs BEFORE
# the STANDALONE fold so the STANDALONE=true it forces is folded normally.
# Contract (REVISED 2026-08-26 — operator decision "split identity from look"):
# the produced image carries no brand IDENTITY and no HugMesh-NAMED machinery,
# but it MAY carry a LOOK.
#   IDENTITY stays a HARD CONFLICT: --brand/--brand-title/--org (and any --config
#     brand profile), --brand-logo, --brand-locked — plus HugMesh source and the
#     platform machinery (bundle-source / home-seed-code / tailscale / sso /
#     person-role / domains). A brand IS an affiliation, including a custom one.
#   LOOK is now ALLOWED: --theme, --branding-dir, --wallpaper, --grub-background,
#     --grub-theme, --login-background, --accent-color, --color-scheme. A plain
#     Gentoo desktop that carries a wallpaper and a colour scheme is still a plain
#     Gentoo desktop; wallpaper-vs-affiliation was never the same axis.
# WHY THE LINE MOVED: the old single conflict (one `if` over all ten flags) meant
# the whole theme step vanished from an unaffiliated build. Reported by the
# operator 2026-08-26 against out/sessions/20260826-151356-64070a/
# build-standalone-unaffiliated.x86.log (role=standalone-unaffiliated, x86):
# "There should be the menu for adding the themes as in the branded images."
# WHAT MAKES IT SAFE: the branding bake below now neutral-names every artefact it
# stages when ${UNAFFILIATED} (search BRAND_CONF_DIR / BRANDING_APPLIER_NAME) —
# assets land in /etc/gentoo/branding, the applier installs as /usr/sbin/branding,
# and its internal HugMesh-named paths/labels are rewritten on the staged copy.
# That is the SAME pattern the home-provisioning lane already uses to rename
# hugmesh-home-setup -> home-setup (see HOME_CONF_DIR/HOME_SETUP_NAME below) and
# the Calamares lane uses for hugmesh-calamares-install -> gentoo-calamares-install.
# What remains otherwise: stock Gentoo + the hardened desktop stack + the
# (neutral-named) installer/FDE/home machinery. ──────────────────────────────
if ${UNAFFILIATED}; then
    ${ROLE_CLIENT} || { err "--unaffiliated composes onto desktop/client roles only (got --role ${ROLE} — a cluster node is HugMesh platform machinery by definition)"; exit 1; }
    STANDALONE=true
    # Brand identity flags conflict (a brand IS an affiliation — including a custom one).
    if [ "${BRAND}" != "hugmesh" ] || [ "${BRAND_TITLE}" != "HugMesh Systems" ] || [ "${ORG}" != "hugmesh" ]; then
        err "--unaffiliated builds carry no brand identity: drop --brand/--brand-title/--org (and any --config brand profile)"; exit 1
    fi
    # ...and so are a brand MARK and a brand LOCK. These two are the ONLY survivors of
    # the ten-flag branding conflict this block used to carry; the other eight moved to
    # the allowed side on 2026-08-26 (see the contract note above). They stayed because
    # neither is about what the desktop LOOKS like:
    #   --brand-logo    the logo IS the mark. hugmesh-branding installs it as the lightdm
    #                   greeter's default-user-image and into the brand dir (see
    #                   specs/usr/sbin/hugmesh-branding apply_login_background / apply_dir):
    #                   it is the one asset that says WHOSE image this is, not how it looks.
    #   --brand-locked  locking a look is an ADMINISTRATOR's act on a MANAGED (i.e.
    #                   affiliated) fleet image — the applier's require_unlocked() exists
    #                   for exactly that. An unaffiliated desktop has no administrator to
    #                   obey, and its owner must stay free to re-theme it afterwards.
    if [ -n "${BRAND_LOGO}" ] || ${BRAND_LOCKED}; then
        err "--unaffiliated builds carry no brand identity: drop --brand-logo/--brand-locked (a logo is the brand MARK; a lock implies a managed brand image). The LOOK flags --theme/--branding-dir/--wallpaper/--grub-background/--grub-theme/--login-background/--accent-color/--color-scheme ARE allowed on an unaffiliated build."; exit 1
    fi
    # NOTE (2026-08-26): --theme/--branding-dir/--wallpaper/--grub-background/--grub-theme/
    # --login-background/--accent-color/--color-scheme are deliberately NOT checked here
    # any more. They flow into the branding bake further down, which neutral-names every
    # path and label it stages while ${UNAFFILIATED} — and which additionally DROPS a
    # logo.png that arrived indirectly through a --theme preset or a --branding-dir, so
    # the --brand-logo conflict above cannot be walked around by the back door.
    # Platform-machinery flags conflict: bundled generator source, the dockerized
    # HugMesh stack seed, the mesh/SSO agents, and person-device identity all
    # tie the image back to the platform.
    [ "${BUNDLE_SOURCE}" = true ] && { err "--unaffiliated conflicts with --bundle-source (bundles the HugMesh generator source)"; exit 1; }
    [ "${HOME_SEED_CODE}" != none ] && { err "--unaffiliated conflicts with --home-seed-code (seeds the HugMesh stack into the home)"; exit 1; }
    [ "${MESH_FORCED}" = on ] && { err "--unaffiliated conflicts with --with-tailscale (the tailnet is HugMesh platform machinery)"; exit 1; }
    [ "${SSO_FORCED}" = on ] && { err "--unaffiliated conflicts with --with-sso (Casdoor SSO is HugMesh platform machinery)"; exit 1; }
    [ -z "${SSO_ISSUER}" ] || { err "--unaffiliated conflicts with --sso-issuer (Casdoor SSO is HugMesh platform machinery)"; exit 1; }
    { [ -n "${PERSON_ROLE}" ] || [ -n "${DOMAINS}" ]; } && { err "--unaffiliated conflicts with --person-role/--domains (person-device identity is platform machinery)"; exit 1; }
    [ -z "${DOMAIN_IDP_SPECS}" ] || { err "--unaffiliated conflicts with --domain-idp (an unaffiliated desktop has no identity provider to choose)"; exit 1; }
    BUNDLE_SOURCE=false
    # Neutral identity: every downstream sink (GRUB titles, ISO volids, UKI name,
    # installer text, artifact filenames, hostname) derives from BRAND/BRAND_TITLE,
    # so forcing them neutral here neutralizes the whole chain.
    BRAND="gentoo"
    BRAND_TITLE="Gentoo Linux"
    ORG="gentoo"
    # Override any BRAND-derived role-default hostname (e.g. 'hugmesh-desktop'
    # from the desktop role arm) — only an explicit -H/--hostname survives.
    ${HOSTNAME_SET} || HOSTNAME="gentoo-desktop"
    # Plain desktop: the Steam/Vaults media-data machinery is HugMesh-named
    # tooling — default it OFF (an explicit --media-data keeps it, neutral-named).
    [ "${MEDIA_DATA_FORCED}" = on ] || MEDIA_DATA=false
    info "UNAFFILIATED plain desktop: no brand identity, no hugmesh-* tooling, no bundled source, no k8s/mesh payload"
fi

# --sso-issuer names the IdP, so it means SSO ON (also on a standalone desktop,
# whose default is off); with --no-sso/--skip-sso it is a contradiction.
if [ -n "${SSO_ISSUER}" ]; then
    [ "${SSO_FORCED}" = off ] && { err "--sso-issuer conflicts with --no-sso/--skip-sso"; exit 1; }
    [[ "${SSO_ISSUER}" =~ ^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[A-Za-z0-9._~/-]*)?$ ]] \
        || { err "--sso-issuer must be https://HOST[:PORT][/PATH] (got '${SSO_ISSUER}')"; exit 1; }
    SSO_FORCED=on; SKIP_SSO=false
fi

# ── STANDALONE posture (composable: --standalone onto any client role, or the
# standalone-* role arms above). A standalone desktop is self-contained: it never
# bakes the mesh agents (headscale/tailscale), the Casdoor/OIDC SSO desktop login,
# or the k8s/ArgoCD cluster tree, and logs a normal local user in with a password
# set at build time. It defaults the installed-system FDE + the media-data device
# detection ON. ──────────────────────────────────────────────────────────────
if ${STANDALONE}; then
    ROLE_CLIENT=true            # reuse all the desktop-stack machinery
    ROLE_HEADSCALE=false
    ROLE_K8S="none"
    # Default standalone posture is mesh-OFF / SSO-OFF, but an explicit
    # --with-tailscale / --with-sso overrides it (composable: a standalone desktop
    # that still joins the tailnet, or still uses the Casdoor SSO login).
    if [ "${MESH_FORCED}" != on ]; then
        SKIP_MESH=true          # no headscale/tailscale binaries or services
        SKIP_TAILSCALE=true
    fi
    [ "${SSO_FORCED}" = on ] || SKIP_SSO=true   # no Casdoor/OIDC desktop login
    ENCRYPT_ROOT=true           # the INSTALLED system is LUKS2 full-disk encrypted
    INSTALLER_ISO=true          # guarantee the installer artifact (the FDE path)
    [ -z "${LOCAL_USER}" ] && LOCAL_USER="${DEFAULT_USER}"
    info "STANDALONE desktop: no mesh / no SSO / no k8s; local user '${LOCAL_USER}'; LUKS FDE on install; media-data auto-detect=${MEDIA_DATA}"
fi

# tailscaled version floor (scripts/_download-lib.sh): the shared init script passes
# --no-logs-no-support, which tailscaled only accepts from 1.32.0 on. Refuse an older
# --tailscale-version HERE, after the --standalone posture above has settled whether
# tailscale ships at all and before any download, instead of shipping a mesh client
# that exits on an unknown flag.
${SKIP_MESH} || ${SKIP_TAILSCALE} || dlv_tailscale_version_ok "${TAILSCALE_VERSION}" || exit 1

# ── Tor NODE service: CLIENT roles never carry it (hugmesh-generator#583) ─────────
# ROLE_CLIENT is FINAL only from here: the role case block sets it for the desktop
# roles, and the UNAFFILIATED -> STANDALONE folds above set it for everything else
# (`--role backend --standalone`). So this is the ONE place a CLIENT tor selection —
# however it arrived: --with-tor, --optional-services tor, or brand.conf — is
# dropped, with a warning, so PLAN_OPTIONAL_SERVICES and every later gate see the
# truth. (The check used to sit before the role case and read ROLE_CLIENT's `false`
# default for every role: `--with-tor --role desktop` emerged net-vpn/tor.)
if ${ROLE_CLIENT} && _opt_selected tor; then
    warn "tor selected on CLIENT role '${ROLE}' — dropped: the Tor onion service is a k8s NODE service (no cluster to front on a desktop); nothing Tor-related is baked."
    _tor_kept=""
    for _tor_s in ${OPTIONAL_SERVICES}; do [ "${_tor_s}" = tor ] || _tor_kept="${_tor_kept} ${_tor_s}"; done
    OPTIONAL_SERVICES="${_tor_kept# }"
    unset _tor_kept _tor_s
fi

# ── Cluster-only optional services: CLIENT roles never carry them (#615) ──────────
# edge-ai, edge-ai-analysis, character-studio, character-forge, edge-ai-tts and assistant are k8s NODE services
# (a cluster tree to bake into); a CLIENT / standalone / unaffiliated desktop has no
# cluster tree. Same shape as the tor drop above and for the same reason: the folds
# above run BEFORE the role case, and the refusals that used to sit beside them read
# ROLE_CLIENT's early `false` default, so they never fired -- the user was never told
# the flag did nothing, and the slug rode in OPTIONAL_SERVICES to every later reader.
# ROLE_CLIENT is FINAL here, so the drop (however the slug arrived: --with-*,
# --optional-services or brand.conf) is warned and applied once, for every role.
for _cs_slug in edge-ai edge-ai-analysis character-studio character-forge edge-ai-tts assistant; do
    if ${ROLE_CLIENT} && _opt_selected "${_cs_slug}"; then
        warn "${_cs_slug} selected on CLIENT role '${ROLE}' — dropped: it is a k8s NODE service (no cluster tree on a desktop); nothing ${_cs_slug}-related is baked."
        _cs_kept=""
        for _cs_s in ${OPTIONAL_SERVICES}; do [ "${_cs_s}" = "${_cs_slug}" ] || _cs_kept="${_cs_kept} ${_cs_s}"; done
        OPTIONAL_SERVICES="${_cs_kept# }"
        unset _cs_kept _cs_s
    fi
done
unset _cs_slug

# ── --home-domain (#1643): the role and the selection are final here ──────────────
home_domain_check

# ── Boot-chain identifiers (volids / CDLABEL / UKI name / installer cmdline key /
# partition labels / Secure-Boot cert identity + enrollment-cert dirs).
# Historically hardcoded HUGMESH_*/hugmesh.* literals;
# UNAFFILIATED swaps the whole set for neutral equivalents in one place so the
# live-boot CDLABEL always matches its volid and the autostart reads the same
# cmdline key the GRUB entries emit. Non-unaffiliated builds are byte-identical
# to the historical literals (volids are ISO9660-safe: A-Z0-9_, bounded; the FAT
# label is ≤11 chars). SB_ETC_DIR is where the org enrollment cert is staged in
# the sysroot; SB_EFI_VENDOR names the EFI/<vendor>/ dir the same cert is copied
# to on the ESP (.img) and the live ISO — the stager and BOTH boot-media
# consumers resolve these two variables, never their own branching, so the
# enrollment cert always ships on the boot media the user enrolls from. ───────
if ${UNAFFILIATED}; then
    LIVE_VOLID="GENTOO_LIVE";       INSTALL_VOLID="GENTOO_INSTALL"
    UKI_NAME="gentoo.efi";          INSTALL_CMDLINE_KEY="gentoo.install"
    ESP_LABEL="GENTOO_ESP";         ROOT_LABEL="GENTOO_ROOT"
    SB_CERT_O="Gentoo Linux";       SB_CERT_CN="Gentoo Secure Boot"
    SB_ETC_DIR="/etc/gentoo/secureboot";     SB_EFI_VENDOR="gentoo"
else
    LIVE_VOLID="HUGMESH_LIVE";   INSTALL_VOLID="HUGMESH_INSTALL"
    UKI_NAME="hugmesh.efi";      INSTALL_CMDLINE_KEY="hugmesh.install"
    ESP_LABEL="SNAP_ESP";           ROOT_LABEL="SNAP_ROOT"
    SB_CERT_O="HugMesh Systems"; SB_CERT_CN="HugMesh Secure Boot"
    SB_ETC_DIR="/etc/hugmesh/secureboot"; SB_EFI_VENDOR="hugmesh"
fi
# The UKIs built per kernel, "<name suffix>:<cmdline extra>" ("none" = no extra). The
# first is the default (Secure Boot) UKI, ${UKI_NAME}; the other two are its SELinux
# twins, ${UKI_NAME%.efi}<suffix>.efi, signed the same way and chainloaded by their
# own .img menu entries (rescue: enforcing=0; trial: enforcing=1). One table, read by
# the dracut loop in the kernel chroot, the sign step, the kernel-cache key and
# build_img, so a variant cannot exist in one place and be missing in another.
UKI_VARIANTS=(":none" "-selinux-rescue:enforcing=0" "-selinux-enforcing-test:enforcing=1")
UKI_VARIANTS_CHROOT="${UKI_VARIANTS[*]}"

# ── modprobe.d drop-in NAMES (the last two hugmesh-* files an unaffiliated image
# could still acquire). --unaffiliated's usage text promises "no hugmesh-* tools or
# /etc/hugmesh markers" and docs/STANDALONE-DESKTOP.md's naming table asserts the
# neutral-artefact rule; these two writers were missed by both:
#   * harden_radios() has ONE call site, at top level with NO unaffiliated gate, and it
#     truncates its blacklist file UNCONDITIONALLY — so the file exists on EVERY x86
#     image, including one built with both radios enabled.
#   * the nouveau blacklist is gated only on ${NVIDIA_PROPRIETARY}, and
#     `--role standalone-unaffiliated --gpu-driver nvidia` is an ACCEPTED combination
#     (nothing in the UNAFFILIATED fold touches --gpu-driver).
# Same one-variable-per-name pattern as HOME_CONF_DIR/HOME_SETUP_NAME,
# CALAMARES_BRIDGE/AUTOSTART_NAME and BRAND_CONF_DIR/BRANDING_APPLIER_NAME: the BRANDED
# path keeps its exact historical filenames (docs/RUNNING.md documents
# /etc/modprobe.d/hugmesh-radio-blacklist.conf and stays correct), only the unaffiliated
# arm is neutral.
# WHY HERE and not in the BRAND_CONF_DIR block: that block sits ~2700 lines further down,
# but the nouveau writer runs BEFORE it — under `set -euo pipefail` an unbound
# ${MODPROBE_NVIDIA_CONF} there would abort the build outright. Declared next to the
# boot-chain identifiers instead: the first top-level ${UNAFFILIATED} name block after
# the fold, hence ahead of every consumer.
# NVIDIA_NOUVEAU_NOTE is the drop-in's own first line; the branded spelling names HugMesh
# inside a file on a plain-Gentoo image, so the unaffiliated arm states the same fact
# without the affiliation.
if ${UNAFFILIATED}; then
    MODPROBE_RADIO_CONF="gentoo-radio-blacklist.conf"   # was hugmesh-radio-blacklist.conf
    MODPROBE_NVIDIA_CONF="gentoo-nvidia.conf"           # was hugmesh-nvidia.conf
    NVIDIA_NOUVEAU_NOTE="# Proprietary NVIDIA driver owns the GPU; keep nouveau out."
else
    MODPROBE_RADIO_CONF="hugmesh-radio-blacklist.conf"
    MODPROBE_NVIDIA_CONF="hugmesh-nvidia.conf"
    NVIDIA_NOUVEAU_NOTE="# HugMesh: proprietary NVIDIA driver owns the GPU; keep nouveau out."
fi

# ── Validate + normalize the GPU driver selection (the full vendor matrix) ──
# Default resolves to all-free (open drivers for every vendor — works on any GPU,
# uses the FREE NVIDIA driver nouveau) on a GPU role; 'none' on a non-GPU role.
[ -z "${GPU_DRIVER}" ] && { ${GPU} && GPU_DRIVER="all-free" || GPU_DRIVER="none"; }
case "${GPU_DRIVER}" in
    ati-free)  GPU_DRIVER="amd-free" ;;          # vendor aliases
    ati-pro)   GPU_DRIVER="amd-pro" ;;
    amd|ati)   GPU_DRIVER="amd-free" ;;
    intel)     GPU_DRIVER="intel-free" ;;
esac
case "${GPU_DRIVER}" in
    all-free|nvidia-free|nvidia|amd-free|amd-pro|intel-free|intel-pro|none) ;;
    *) err "--gpu-driver must be: all-free | nvidia-free | nvidia | amd-free | amd-pro | intel-free | intel-pro | none (got '${GPU_DRIVER}')"; exit 1 ;;
esac
# A specific GPU driver is only meaningful on a GPU role (it ships the DRI stack).
if [ "${GPU_DRIVER}" != "none" ] && [ "${GPU_DRIVER}" != "all-free" ] && ! ${GPU}; then
    warn "--gpu-driver ${GPU_DRIVER} on a non-GPU role '${ROLE}' — forcing the GPU stack on."; GPU=true
fi
# --nvidia-cuda needs the proprietary NVIDIA driver. An UNSET driver is IMPLIED
# to nvidia (mirroring the --nvidia alias) so plain "--nvidia-cuda" just works;
# an EXPLICIT non-nvidia driver is a real contradiction and refuses — without
# this, the NVIDIA_PROPRIETARY gate below silently drops the CUDA list and the
# operator gets an image without the toolkit they asked for.
if ${NVIDIA_CUDA}; then
    if [ -z "${GPU_DRIVER}" ]; then
        warn "--nvidia-cuda without --gpu-driver — implying --gpu-driver nvidia (CUDA needs the proprietary driver)"
        GPU_DRIVER="nvidia"
    elif [ "${GPU_DRIVER}" != "nvidia" ]; then
        err "--nvidia-cuda requires --gpu-driver nvidia (the proprietary NVIDIA driver) — got --gpu-driver ${GPU_DRIVER}. Drop --nvidia-cuda, or switch to --gpu-driver nvidia."
        exit 1
    fi
fi
# edge-ai inference node: default CUDA on when on the proprietary NVIDIA driver (the
# inference runtime needs it). GPU inference is CUDA only: any other driver leaves it off.
if ${EDGE_AI} && [ "${GPU_DRIVER}" = "nvidia" ]; then NVIDIA_CUDA=true; fi
case "${STEAM_DELIVERY}" in flatpak|native|none) ;; *) err "--steam must be: flatpak | native | none (got '${STEAM_DELIVERY}')"; exit 1 ;; esac
# NATIVE Steam (games-util/steam-launcher from the steam-overlay) is heavy: it
# needs the multilib stage3 + the steam-overlay synced + 32-bit deps. Bake it only
# for a gaming desktop — the standalone variants and the full 'desktop' role — NOT
# the lean mesh laptop/chromebook clients (they still get the /media/Steam symlink
# via media-detect, just no baked native package). Requires the media-data wiring.
STEAM_NATIVE=false
if [ "${STEAM_DELIVERY}" = "native" ] && ${ROLE_CLIENT} && ${MEDIA_DATA} \
   && { ${STANDALONE} || [ "${DESKTOP}" = "full" ]; }; then
    STEAM_NATIVE=true
fi

# ── GPU card matrix + package.use ⇄ VIDEO_CARDS agreement (fails at ARGV time) ──
# gpu_video_cards() is THE driver→VIDEO_CARDS matrix: the make.conf render
# (@@VIDEO_CARDS@@, make.conf.tmpl:68) and the assert below both read it, so the
# builder cannot hold two opinions about which cards this image has.
# Every list that carries 'radeonsi' MUST also carry 'radeon': on a client role
# x11-base/xorg-drivers maps video_cards_radeonsi to x11-drivers/xf86-video-ati
# (xorg-drivers-21.1-r2.ebuild:81), and xf86-video-ati depends on
# x11-libs/libdrm[video_cards_radeon]. libdrm inherits THIS list, so without
# 'radeon' that dependency is unsatisfiable and the whole 'image' emerge stops
# at "Calculating dependencies" (2026-10-21 standalone-unaffiliated build,
# --gpu-driver all-free: "missing: grub-install dracut parted jq nmcli Xorg
# lightdm openbox"). tests/scripts/test-spec-use-parity.sh section 5 pins it.
gpu_video_cards() { # <gpu-driver> -> the VIDEO_CARDS list for it
    case "$1" in
        all-free)    echo "amdgpu radeonsi radeon intel iris nouveau" ;;
        nvidia-free) echo "nouveau" ;;
        nvidia)      echo "nouveau nvidia" ;;
        amd-free)    echo "amdgpu radeonsi radeon" ;;
        amd-pro)     echo "amdgpu radeonsi radeon" ;;
        intel-free)  echo "intel iris" ;;
        intel-pro)   echo "intel iris" ;;
        *)           echo "" ;;                  # 'none' and any non-GPU role
    esac
}
# Vendor stack flags, derived here (not 600 lines later) so the assert can use the
# SAME role gating the Phase-4 package.use copy uses. The 'GPU_DRIVER not none/
# all-free forces GPU=true' rule just above means these can never be true on a
# non-GPU role.
NVIDIA_PROPRIETARY=false; AMD_PRO=false; INTEL_PRO=false
if ${GPU}; then
    case "${GPU_DRIVER}" in
        nvidia)    NVIDIA_PROPRIETARY=true ;;
        amd-pro)   AMD_PRO=true ;;
        intel-pro) INTEL_PRO=true ;;
    esac
fi
# pu_copied_for_role(): is specs-x86/portage/package.use/<name> installed into THIS
# image's sysroot? ONE predicate, consumed by the Phase-4 copy loop and by the
# assert — a file the assert checks is exactly a file the build will install.
pu_copied_for_role() { # <basename> -> 0 iff this role/driver gets the file
    case "$1" in
        gpu)             ${GPU} ;;
        desktop)         ${ROLE_CLIENT} ;;
        capable)         ${CAPABLE} ;;
        nvidia)          ${NVIDIA_PROPRIETARY} ;;
        # nvidia-headless (-tools) ONLY for HEADLESS proprietary-NVIDIA roles
        # (edge-ai/backend-gpu): nvidia-settings' gtk+:3[X] dep walls under the node
        # -X posture (issue #60 item 3). Desktop GPU roles keep 'tools'.
        nvidia-headless) ${NVIDIA_PROPRIETARY} && ! ${ROLE_CLIENT} ;;
        amd-pro)         ${AMD_PRO} ;;
        intel-pro)       ${INTEL_PRO} ;;
        steam)           ${STEAM_NATIVE} ;;
        *)               true ;;                 # role-independent
    esac
}
# assert_spec_video_cards(): a package.use file may NOT hard-code a video_cards_*
# token. The card set is a per-build decision made exactly ONCE, by --gpu-driver,
# and rendered into make.conf's VIDEO_CARDS; every package that has a video_cards_*
# IUSE inherits THAT list. Forcing a card on one package therefore does not merely
# add a flag — it drags in that card's dependency chain, and each dependency
# inherits the (narrower) make.conf list, so the chain is unsatisfiable and the
# whole 'image' emerge GROUP aborts with a payload-incomplete error naming grub/
# dracut/parted/kubelet, i.e. pointing nowhere near the GPU.
# Measured: 2026-08-22 edge-ai fleet run (out/sessions/20260822-225110-80c83a) —
# edge-ai defaults --gpu-driver nvidia ⇒ VIDEO_CARDS="nouveau nvidia", while
# package.use/gpu forced mesa's cards to the all-free set, so:
#   emerge: there are no ebuilds built with USE flags to satisfy
#           ">=x11-libs/libdrm-2.4.121[video_cards_amdgpu]"
#   (dependency required by "media-libs/mesa-26.1.6::gentoo")
# ~40 minutes into the merge. Nothing that runs during that build could have seen
# it coming. This runs before the first byte is downloaded.
assert_spec_video_cards() {
    local pud="${SPECS_DIR}/portage/package.use"
    [ -d "${pud}" ] || return 0
    local cards; cards="$(${GPU} && dc_effective_video_cards "$(gpu_video_cards "${GPU_DRIVER}")" || echo "")"
    local puf base offenders="" scanned=0
    for puf in "${pud}/"*; do
        [ -f "${puf}" ] || continue
        base="$(basename "${puf}")"
        pu_copied_for_role "${base}" || continue
        scanned=$((scanned + 1))
        # FIELDS, not a regex over the line: a package.use line is
        # "<atom> <flag>…", an enabled flag is a bare word, a disabled one is
        # '-'-prefixed, and the prose about these flags lives in '#' comments —
        # a substring match would fire on the comments and miss nothing else.
        local hit
        while read -r hit; do
            [ -n "${hit}" ] || continue
            local atom="${hit%% *}" tok="${hit##* }" card="${hit##*video_cards_}"
            case " ${cards} " in
                *" ${card} "*) : ;;   # make.conf agrees — redundant, but not a lie
                *) offenders+="    ${base}: ${atom} ${tok}  (card '${card}' is NOT in VIDEO_CARDS)"$'\n' ;;
            esac
        done < <(awk '/^[[:space:]]*#/ { next }
                      NF > 1 { for (i = 2; i <= NF; i++) if ($i ~ /^video_cards_/) print $1, $i }' "${puf}")
    done
    if [ -n "${offenders}" ]; then
        err "spec/argv disagree about VIDEO_CARDS — this build cannot resolve."
        err "  --gpu-driver ${GPU_DRIVER}  ⇒  VIDEO_CARDS=\"${cards}\"  (make.conf)"
        err "  but these package.use entries force cards make.conf did not select:"
        printf '%s' "${offenders}" >&2
        err "  Every dependency of those packages inherits make.conf's VIDEO_CARDS, so the"
        err "  forced card's dep chain is UNSATISFIABLE and the whole 'image' emerge group"
        err "  aborts (~40min in) reporting a missing grub/dracut/kubelet payload instead."
        err "  Fix the SPEC, not the argv: drop the video_cards_* token and let the package"
        err "  inherit VIDEO_CARDS (${SPECS_DIR#"${SCRIPT_DIR}/"}/portage/package.use/)."
        exit 1
    fi
    [ "${scanned}" -gt 0 ] || { err "internal: no package.use files scanned for role '${ROLE}' — the VIDEO_CARDS agreement check would pass vacuously"; exit 1; }
}
# ── Studio Desktop step: validate every DC_* flag at ARGV time ────────────────
# Before the VIDEO_CARDS assert below (which reads the EFFECTIVE card list, i.e.
# a --video-cards override when one is given) and before any download.
_dc_de_session="LXDE"; [ "${DESKTOP}" = "full" ] && _dc_de_session="xfce"
${CAPABLE} && _dc_de_session="plasmax11"
dc_validate "build-x86" amd64 "${ROLE_CLIENT}" true "${_dc_de_session}" "${GPU_DRIVER}" \
    "${LOCAL_USER:-${DEFAULT_USER}}" || { err "Desktop-step flags rejected (see above)"; exit 1; }
if ${PRETEND_ONLY} && { ${PACKAGES_ONLY} || ${RESUME}; }; then
    err "--pretend-only cannot be combined with --packages-only or --resume (a pretend sysroot is a fresh throwaway)"
    exit 1
fi
# --from-step: the late steps, in build order. Everything before package-stage4 changes
# the sysroot; from there on each step only reads it (and the stage4), so a rerun can
# start at any of these and keep what the earlier run made. The Studio's progress
# table names the same steps (core/progress-tables.json, x86 phase ids).
X86_LATE_STEPS=(package-stage4 image-raw image-live image-installer)
if [ -n "${FROM_STEP}" ]; then
    case " ${X86_LATE_STEPS[*]} " in
        *" ${FROM_STEP} "*) ;;
        *) err "--from-step must be one of: ${X86_LATE_STEPS[*]} (got '${FROM_STEP}')"; exit 1 ;;
    esac
    ${RESUME} || { err "--from-step needs --resume: it continues an existing build tree"; exit 1; }
    if ${PRETEND_ONLY} || ${PACKAGES_ONLY}; then
        err "--from-step cannot be combined with --pretend-only or --packages-only"; exit 1
    fi
fi
# --pretend-only removes WORK_DIR/BUILD_SUBDIR (root rm -rf) when it is done, so the
# subdir must be ONE plain path component: a '/' or '..' (pretend-x/../..) would point
# that rm outside WORK_DIR. The Studio sends pretend-<sha8>; this is the CLI backstop.
case "${PRETEND_ONLY}:${BUILD_SUBDIR}" in
    true:|true:.|true:..|true:*/*|true:*..*)
        err "--pretend-only: --build-subdir '${BUILD_SUBDIR}' must be one plain directory name (no '/' or '..'): the pretend tree under it is removed afterwards"
        exit 1 ;;
esac
assert_spec_video_cards
# Thin-desktop stream host (--with-sunshine): CLIENT desktops WITH a tailnet
# only. Sunshine streams THIS node's desktop session and the fence admits it
# exclusively on the tailscale iface — a server/cluster role has no desktop
# session to stream, and a standalone/unaffiliated/--skip-tailscale desktop
# has no tailnet for the fence to admit. Warn-and-drop (the --with-tor
# client-role convention), never a hard error.
if ${WANT_SUNSHINE} && ! ${ROLE_CLIENT}; then
    warn "--with-sunshine on a non-client role has no effect (Sunshine streams a desktop session; this role has none) — dropping it."
    WANT_SUNSHINE=false
fi
# ${SKIP_MESH} ADDED 2026-08-26 — the warning above has always CLAIMED to cover
# "standalone/--skip-tailscale", but the test did not. Measured hole:
#   ./build-x86-host-stage4.sh --role chromebook --no-tailscale --no-sso --with-sunshine
# --no-tailscale (an alias of --no-mesh, :1038) sets SKIP_MESH=true and leaves
# SKIP_TAILSCALE false; chromebook is ROLE_CLIENT so the :1746 guard passes; and
# STANDALONE is false, so the STANDALONE fold at :1617 — the only thing that would
# have raised SKIP_TAILSCALE — never runs. Sunshine was therefore baked, together
# with its tailscale-ONLY nftables fence, onto an image that has no tailscale
# interface at all: the stream port is fenced to an iface that never appears, so
# the feature is silently dead rather than merely unreachable.
# SKIP_MESH is the RIGHT second test, not a belt-and-braces one: tailscaled is
# installed only when BOTH are false (`${SKIP_MESH} || ${SKIP_TAILSCALE} ||
# SVCS+=(tailscaled)`, :4485; the same posture guards the binary install at
# :5418/:5448), so SKIP_MESH=true means no tailnet, full stop.
# DELIBERATELY NOT ${STANDALONE}: the STANDALONE fold supports an explicit
# --with-tailscale (MESH_FORCED=on keeps the tailnet, :1624-1447 — "composable: a
# standalone desktop that still joins the tailnet"), and testing STANDALONE here
# would drop Sunshine from exactly that supported combination. UNAFFILIATED is
# kept although it now implies SKIP_MESH (it hard-conflicts with --with-tailscale
# at :1592, so its standalone fold always raises SKIP_MESH) — it is the cheapest
# possible statement of intent for the role that must never stream anything.
if ${WANT_SUNSHINE} && { ${SKIP_TAILSCALE} || ${SKIP_MESH} || ${UNAFFILIATED}; }; then
    warn "--with-sunshine needs the tailnet (the fence admits stream traffic ONLY on the tailscale iface); this desktop has none (standalone/unaffiliated/--skip-tailscale/--no-tailscale) — dropping it."
    WANT_SUNSHINE=false
fi
[ -n "${UNLOCK_KEYFILE}" ] && { case "${UNLOCK_KEYFILE}" in boot|login) ;; *) err "--unlock-keyfile must be: boot | login"; exit 1 ;; esac; }
[ -n "${UNLOCK_YUBIKEY}" ] && { case "${UNLOCK_YUBIKEY}" in boot|login) ;; *) err "--unlock-yubikey must be: boot | login"; exit 1 ;; esac; }
[ -n "${SEED_PACKAGES_FROM}" ] && [ ! -f "${SEED_PACKAGES_FROM}" ] && { err "--seed-packages-from: file not found: ${SEED_PACKAGES_FROM}"; exit 1; }
[ -n "${INCLUDE_HOME_ARCHIVE}" ] && [ ! -f "${INCLUDE_HOME_ARCHIVE}" ] && { err "--include-home-archive: file not found: ${INCLUDE_HOME_ARCHIVE}"; exit 1; }
# --encrypt-root produces the encrypted INSTALLED system → it needs the installer ISO.
${ENCRYPT_ROOT} && INSTALLER_ISO=true
# ── Home mode: default to 'archive' when a $HOME tarball was supplied, else 'create'.
[ -z "${HOME_MODE}" ] && { [ -n "${INCLUDE_HOME_ARCHIVE}" ] && HOME_MODE=archive || HOME_MODE=create; }
case "${HOME_MODE}" in create|adopt|archive|restore) ;; *) err "--home-mode must be: create | adopt | archive | restore (got '${HOME_MODE}')"; exit 1 ;; esac
if [ "${HOME_MODE}" = adopt ] && [ -z "${HOME_DEVICE}" ]; then
    err "--home-mode adopt needs --home-device LABEL=…|UUID=…|/dev/… (the existing home partition/USB to mount in place)"; exit 1
fi
if [ "${HOME_MODE}" = archive ] && [ -z "${INCLUDE_HOME_ARCHIVE}" ]; then
    err "--home-mode archive needs --include-home-archive FILE (the $HOME tarball to unpack)"; exit 1
fi
if [ "${HOME_MODE}" = restore ] && [ -z "${HOME_BACKUP}" ]; then
    err "--home-mode restore needs --home-backup FILE|auto (the encrypted full-home backup; auto = detect on an attached USB)"; exit 1
fi
case "${HOME_SEED_CODE}" in none|repos|stack|mesh) ;; *) err "--home-seed-code must be: none | repos | stack | mesh (got '${HOME_SEED_CODE}')"; exit 1 ;; esac
[ -n "${HOME_SEED_CODE_FROM}" ] && [ ! -e "${HOME_SEED_CODE_FROM}" ] && { err "--home-seed-code-from: not found: ${HOME_SEED_CODE_FROM}"; exit 1; }
# Seeding the dockerized stack/mesh implies a container runtime + compose in the image.
WANT_DOCKER=false; [ "${HOME_SEED_CODE}" = stack ] || [ "${HOME_SEED_CODE}" = mesh ] && WANT_DOCKER=true
# Installer front-ends: standalone ships all three (graphical Calamares + ncurses +
# unattended CLI) as boot entries; other roles default to the CLI installer.
[ -z "${INSTALLER_UI}" ] && { ${STANDALONE} && INSTALLER_UI=all || INSTALLER_UI=cli; }
case "${INSTALLER_UI}" in cli|ncurses|calamares|all) ;; *) err "--installer-ui must be: cli | ncurses | calamares | all (got '${INSTALLER_UI}')"; exit 1 ;; esac
WANT_CALAMARES=false; { [ "${INSTALLER_UI}" = calamares ] || [ "${INSTALLER_UI}" = all ]; } && WANT_CALAMARES=true
# Self-hosting appliance: bundle the generator source by default on a standalone.
[ -z "${BUNDLE_SOURCE}" ] && { ${STANDALONE} && BUNDLE_SOURCE=true || BUNDLE_SOURCE=false; }
${WANT_CALAMARES} && info "Installer: graphical Calamares + ncurses + CLI boot entries (--installer-ui=${INSTALLER_UI})"
${ISO_CACHED} && info "ISO: CACHED (embeds binpkg cache for offline rebuild/fast reinstall)"
${BUNDLE_SOURCE} && info "Image: bundling generator source + regenerate helper (self-hosting)"
${HOME_ENCRYPTED} && info "Home: per-user ecryptfs layered on the LUKS2 root (login-password unwrapped)"
[ "${HOME_MODE}" = adopt ] && info "Home: ADOPT existing home on ${HOME_DEVICE} (installer mounts it at /home, never formats it)"
[ "${HOME_SEED_CODE}" != none ] && info "Home: seeding the HugMesh stack code (${HOME_SEED_CODE}) into ~/hugmesh-stack"
# A KEYS USB (--keys-usb DIR) supplies the existing Secure Boot signing key so the
# installed host boots under the key already enrolled in its firmware.
# Remember what the OPERATOR actually passed, before auto-discovery writes to the same two
# variables: the cert-without-key check below must speak about flags that were really given.
SECUREBOOT_CERT_EXPLICIT="${SECUREBOOT_CERT}"
if [ -n "${KEYS_USB}" ]; then
    [ -d "${KEYS_USB}" ] || { err "--keys-usb: directory not found: ${KEYS_USB}"; exit 1; }
    [ -z "${SECUREBOOT_KEY}"  ] && [ -f "${KEYS_USB}/Keys/kernel_key.pem" ] && SECUREBOOT_KEY="${KEYS_USB}/Keys/kernel_key.pem"
    [ -z "${SECUREBOOT_CERT}" ] && [ -f "${KEYS_USB}/Keys/kernel_key.der" ] && SECUREBOOT_CERT="${KEYS_USB}/Keys/kernel_key.der"
    info "KEYS USB: ${KEYS_USB} (Secure Boot key: ${SECUREBOOT_KEY:-<none found>})"
    # The two probes above are INDEPENDENT -f tests. A KEYS USB carrying only the public
    # kernel_key.der (private key withheld / on an HSM — a normal shape) therefore sets
    # CERT and leaves KEY empty. That is not an error: with no key, :378's documented
    # default applies ("a throwaway org key is generated under WORK_DIR/secureboot") and
    # the build is a correct dev/test image. Say so once, rather than failing a workflow
    # that never asked for Secure Boot signing.
    if [ -n "${SECUREBOOT_CERT}" ] && [ -z "${SECUREBOOT_KEY}" ]; then
        warn "KEYS USB has Keys/kernel_key.der but no Keys/kernel_key.pem: the cert alone"
        warn "  cannot sign. Falling back to a generated throwaway Secure Boot key — this"
        warn "  image will NOT boot under Secure Boot on a host enrolled to that cert."
    fi
fi
# Secure Boot signing material must be VALIDATED HERE, not discovered at signing time.
# The signing block (see "signing UKI with the provided KEYS key") is guarded by
# `[ -n "${SECUREBOOT_KEY}" ] && [ -f "${SECUREBOOT_KEY}" ]`, and its else-path silently
# generates a throwaway org key instead. So an unreadable key/cert path did not fail: it
# SKIPPED, the UKI got signed by a key that is in no firmware db, and the build exited 0.
# The breakage only surfaced when the delivered image refused to boot on the target —
# hours per image later. --keys-usb has had this preflight all along (just above); the
# loose --secureboot-key/--secureboot-cert paths never did. Fail fast instead, at second 0.
if [ -n "${SECUREBOOT_KEY}" ] && [ ! -f "${SECUREBOOT_KEY}" ]; then
    err "--secureboot-key: file not found: ${SECUREBOOT_KEY}"
    err "  (the UKI would otherwise be signed with a throwaway generated key that is in no"
    err "   firmware db, and the image would NOT boot under Secure Boot on the target.)"
    err "  NOTE: under the docker backend the path must be visible INSIDE the container."
    exit 1
fi
if [ -n "${SECUREBOOT_CERT}" ] && [ ! -f "${SECUREBOOT_CERT}" ]; then
    err "--secureboot-cert: file not found: ${SECUREBOOT_CERT}"; exit 1
fi
# A cert with no key is inert: the signing block keys off SECUREBOOT_KEY, so the cert is
# read only from within it. Passing one alone silently signs with the throwaway key.
# EXPLICIT only. Using ${SECUREBOOT_CERT} here would also catch the --keys-usb der-only
# case handled above, and hard-error a build the operator never asked to sign — telling
# them "--secureboot-cert needs ... (or --keys-usb DIR)" while naming a flag they did not
# pass and prescribing the one they did. Passing --secureboot-cert by hand is a request to
# sign, so a missing key there IS a real dead-end; auto-discovery is not.
if [ -n "${SECUREBOOT_CERT_EXPLICIT}" ] && [ -z "${SECUREBOOT_KEY}" ]; then
    err "--secureboot-cert needs --secureboot-key (or --keys-usb DIR): a cert alone is never used"
    exit 1
fi
# --distdir WARNS rather than errs, and the asymmetry with the secureboot preflight above
# is deliberate: an ignored signing key yields a WRONG ARTIFACT (an image that will not
# boot), while an ignored distfiles cache yields a CORRECT artifact that merely took longer
# to build. Erroring here would break the legitimate "cache drive is sometimes attached"
# workflow to prevent nothing. But the silence was still wrong: the flag is documented as
# "set explicitly to FORCE one", and an unusable value quietly fell back to the /media/*
# auto-detect scan — so an operator who mistyped it, or ran under docker without the path
# mounted, was told nothing and simply paid for a full re-download.
if [ -n "${DISTDIR_SRC}" ] && [ ! -d "${DISTDIR_SRC}" ]; then
    warn "--distdir: not a directory: ${DISTDIR_SRC} — IGNORING it and falling back to the"
    warn "  /media/* auto-detect scan (sources will be re-downloaded if no cache is found)."
    warn "  Under the docker backend the path must be visible INSIDE the container."
fi

# ── Client person-role + domain validation (FD-08) ──────────────────
# Client images are tied at build time to a person-role and domain(s). Default the
# person-role to 'user' and warn if no domain was given (the device still builds;
# the domain tie + Casdoor binding are applied by keys-provision from the KEYS USB).
if ${ROLE_CLIENT}; then
    [ -z "${PERSON_ROLE}" ] && PERSON_ROLE="user"
    case "${PERSON_ROLE}" in
        user|mod|admin|superadmin) : ;;
        *) err "--person-role must be one of: user | mod | admin | superadmin (got '${PERSON_ROLE}')"; exit 1 ;;
    esac
    case "${DESKTOP}" in thin|full) : ;; *) err "--desktop must be thin | full (got '${DESKTOP}')"; exit 1 ;; esac
    xd_validate "${EXTRA_DRIVERS}" || { err "--extra-drivers: see the list above"; exit 1; }
    # A standalone desktop has no SSO/domain tie, so the no-domains warning is moot.
    ${STANDALONE} || { [ -z "${DOMAINS}" ] && warn "client role '${ROLE}' built with no --domains; the device will be domain-tied at provision time from the KEYS USB."; }
    # Desktop payloads (linux-firmware ~1.5G + Xorg/mesa/GTK/LXDE) overflow the 8 GiB
    # node-sized compact root → "No space left on device" mid-.img. Size the compact
    # root for the client payload (growroot still expands to the disk on first boot).
    # An explicit --img-size always wins.
    if ! ${IMG_SIZE_SET}; then
        # Measured thin payload ≈13.6 GiB after the binpkgs cleanup below (linux-firmware
        # ~1.9G + Xorg/mesa/GTK/LXDE); full adds firefox/xfce/vlc/pipewire/cups. The
        # --capable Plasma workstation (KDE + libreoffice + media + dev + nvidia/cuda)
        # is far bigger → size it generously. growroot still expands to the disk on boot.
        if ${CAPABLE}; then ROOT_MiB=51200
        elif [ "${DESKTOP}" = "full" ]; then ROOT_MiB=24576
        else ROOT_MiB=16384; fi
        info "Client desktop: compact root sized to ${ROOT_MiB} MiB for the ${DESKTOP}$(${CAPABLE} && echo /capable || true) payload (override with --img-size)"
    fi
elif [ -n "${PERSON_ROLE}" ] || [ -n "${DOMAINS}" ]; then
    warn "--person-role/--domains are ignored for non-client role '${ROLE}'."
fi

# ── Standalone local-user password → build-time hash (never baked in plaintext) ──
# --local-pass takes a PLAINTEXT password; we hash it here with `ph_crypt_hash`
# (yescrypt $y$, SHA-512 crypt $6$ fallback) and bake only the hash into the
# firstboot template. The local user name doubles as the firstboot
# DEFAULT_USER so the two paths agree.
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

# ── Fail-closed identity/branding validation (defense-in-depth) ───────────────
# Run AFTER LOCAL_USER may have overridden DEFAULT_USER (above) so we validate the
# value actually baked into the root-run first-boot useradd/chpasswd and media.conf.
# These fields reach unquoted shell words, sed replacements, and sourced KEY=VALUE
# files; reject injection here, before any of those sinks. (HOSTNAME is either the
# operator's --hostname or the role-derived "${BRAND}-<role>" set above; an empty
# value would no-op, but by here it is always set — either way it must be a DNS label.)
_validate_username "DEFAULT_USER" "${DEFAULT_USER}"
_validate_username "--local-user" "${LOCAL_USER}"
_validate_slug     "--brand"      "${BRAND}"
_validate_org      "--org"        "${ORG}"
_validate_dnsname  "--cluster-domain" "${CLUSTER_DOMAIN}"
# Orchestration superdomain: validate as a DNS name (like --cluster-domain) only when
# set; "" = builder default (no bake). Same RFC-1123 allowlist as every other domain arg.
[ -n "${SUPERDOMAIN}" ] && _validate_dnsname "--superdomain" "${SUPERDOMAIN}"
_validate_dnsname  "--games-domain"   "${GAMES_DOMAIN}"
_validate_hostname "--hostname"   "${HOSTNAME}"
_validate_title    "--brand-title" "${BRAND_TITLE}"
# --domains is a comma/space-separated list baked line-by-line into the root-sourced
# /etc/hugmesh/domains (its first element also feeds a downstream sed replacement).
# --cluster-domain/--games-domain are validated above, but the DOMAINS list was not:
# validate EACH element as a DNS name, fail-closed, so a direct-CLI build (one that
# does NOT go through Studio's per-name gate) with e.g. --domains 'a.test,evil|inject'
# cannot bake a tainted / line-injected row into that root-sourced file.
if [ -n "${DOMAINS}" ]; then
    for _d in ${DOMAINS//,/ }; do _validate_dnsname "--domains element" "${_d}"; done
    unset _d
fi
# --domain-idp (#509): vocabulary + DNS shape were checked as each flag was read; this is
# the cross-check against --cluster-domain and the --domains list.
domain_idp_check "${CLUSTER_DOMAIN}" "${DOMAINS}"
domain_golive_check "${ROLE}" "${ROLE_CLIENT}"   # #1201: node images only
trust_ca_check   # --trust-ca (#588): every file is a CA certificate PEM, no private key
# Accent is written as ACCENT_COLOR="..." into brand.conf — which the applier reads with
# its STRICT KEY=VALUE parser, never by dot-sourcing (specs/usr/sbin/hugmesh-branding:83).
# Gate it with the same #RRGGBB shape the applier's _norm_accent enforces (empty = default
# later). Get this wrong and the failure is SILENT: _norm_accent warns and swaps in the
# stock blue, which is exactly what a `printf %q`-escaped `\#4d7fd6` used to do.
case "${BRAND_ACCENT}" in
    '') : ;;
    '#'[0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]) : ;;
    *) err "--accent-color '${BRAND_ACCENT}' must be #RRGGBB hex"; exit 1 ;;
esac

# ── Mesh-node IdP (I6): fail-closed validation + per-provider JWKS derivation ──
# Mirrors studio core/config.validate_identity byte-for-byte: unknown provider dies;
# casdoor (the built-in default) with ANY external field dies (a half-switched
# provider is a config bug, never silently ignored — the byte-identity invariant);
# an external provider without an https issuer + client id dies. Charset allowlists
# exclude everything shell/sed-meaningful: the values land in the root-baked
# /etc/hugmesh/idp.conf AND the replacement side of the issuer/JWKS sed rewrite.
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

# ── Cluster NODE compact-root sizing (pki/backend/frontend/backend-gpu/omnibus) ──────────────────────
# The k8s node payload (kubeadm/kubelet/containerd + mesh binaries + base) is ~11.2 GiB
# and overflows the historical 8 GiB ROOT_MiB default → the .img pre-flight (build_img)
# aborts with "Payload NNNN MiB exceeds the 8192 MiB root partition". Mirror the client
# auto-bump for nodes: GPU/omnibus roles add the mesa/vulkan runtime so they get more.
# An explicit --img-size always wins; growroot still expands to the disk on first boot.
if ! ${ROLE_CLIENT} && ! ${IMG_SIZE_SET}; then
    if ${GPU}; then ROOT_MiB=20480; else ROOT_MiB=14336; fi
    info "Cluster node '${ROLE}': compact root sized to ${ROOT_MiB} MiB for the k8s payload (override with --img-size)"
fi

# ── Validate/normalize the first-boot grow policy (baked into /etc/growfs.conf) ──
# fill (DEFAULT) | none/off/0 (keep the compact flashed layout) | concrete size
# (16G, 12000M, 50% ...). Concrete sizes pass through to resize2fs on the node.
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
if [ "${ENV}" = "prod" ] && ${UNAFFILIATED}; then
    # An unaffiliated desktop bakes no cluster domain / Cloudflare / ACME / keys-USB
    # machinery, so the loud cluster-prod banner below (and its domain) would be a
    # false affiliation claim in the build log.
    info "Build ENV: prod (unaffiliated plain desktop: no cluster domain or ACME machinery is baked)"
elif [ "${ENV}" = "prod" ]; then
    # LOUD announced banner — a prod image bakes the REAL public domain and
    # expects Cloudflare/OAuth/SMTP creds from the keys USB. Make it impossible
    # to miss that this is NOT a throwaway LAN image.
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
    echo -e "${RST}"
else
    info "Build ENV: test (LAN-first; cluster wildcard DNS; cloudflared/ACME pruned)"
fi

# ── user package deltas: validate + enforce the tier-1 mandatory floor ─────────
# Done HERE (after role resolution, before --print-plan and any mutation) so a
# malformed atom or an illegal drop fails LOUDLY at the boundary — never reaching
# emerge or the grep -vE filter. Atom charset mirrors core/validate.py exactly.
_PKG_ATOM_RE='^[a-z0-9][a-z0-9+._-]*/[A-Za-z0-9+._-]+$'
_validate_pkg_atoms() { # LABEL VALUE
    local _lbl="$1" _a; local -a _arr
    read -ra _arr <<< "$2"
    for _a in "${_arr[@]}"; do
        [[ "${_a}" =~ ${_PKG_ATOM_RE} ]] || {
            err "invalid ${_lbl} atom: '${_a}' — want a category/name atom (e.g. app-editors/vim)"; exit 1; }
    done
}
# The Desktop step's session atoms (and sys-apps/flatpak for Flatpak apps) ride
# the same channel as --packages-add, folded in ONCE here (the flag is last-wins).
PACKAGES_ADD="$(dc_fold_packages_add "${PACKAGES_ADD}")"
_validate_pkg_atoms --packages-add  "${PACKAGES_ADD}"
_validate_pkg_atoms --packages-drop "${PACKAGES_DROP}"
# Tier-1 mandatory atoms: the payload whose binaries the post-emerge assert
# requires (base + role class). Dropping one would ship a broken image (Decision
# #5: tier-2 defaults are droppable; tier-1 essentials are hard-locked).
SNAP_MANDATORY_ATOMS="sys-boot/grub sys-kernel/dracut sys-block/parted app-misc/jq net-misc/networkmanager"
if ${ROLE_CLIENT}; then
    SNAP_MANDATORY_ATOMS="${SNAP_MANDATORY_ATOMS} x11-base/xorg-server x11-wm/openbox x11-misc/lightdm"
else
    SNAP_MANDATORY_ATOMS="${SNAP_MANDATORY_ATOMS} sys-cluster/kubelet sys-cluster/kubeadm app-containers/containerd"
fi
if [ -n "${PACKAGES_DROP}" ]; then
    read -ra _drop_check <<< "${PACKAGES_DROP}"
    for _d in "${_drop_check[@]}"; do
        for _m in ${SNAP_MANDATORY_ATOMS}; do
            [ "${_d}" = "${_m}" ] && { err "refusing to --packages-drop mandatory-payload atom '${_d}' — tier-1 essential (the image would fail its payload assert)"; exit 1; }
        done
    done
fi

# ── BRANDING LANE (ask 6): validate --theme HERE, not 2100 lines down ──────────
# The preset is resolved to ${SPECS_DIR}/branding/themes/<name> and `cp -r`'d at the
# branding step far below, and that was the ONLY place the name was ever checked.
# Two consequences this closes, in the same spirit as the package-atom floor above
# (validate at the boundary, before --print-plan and before any mutation):
#
#  1) --print-plan — the resolver EVERY channel preflights with (Studio
#     --print-command, tests/build-matrix, the ncurses menu's dry run) — exited 0 on
#     a theme the build would later hard-error on. The validator and the build
#     disagreed about which themes exist, which is exactly the "offered set != the
#     accepted set" defect the Studio's assert_theme_set_agrees() exists to prevent
#     one layer up. Now both ends resolve the same directory, so the accepted set IS
#     the directory listing at BOTH points and the equality holds end to end.
#  2) The name is concatenated straight into a path, so `--theme ../..` names a
#     directory that really exists, passes `[ -d ]`, and `cp -r`s that whole tree
#     into the image's branding dir. A bare-name allowlist makes that unreachable.
#
# Deliberately NOT a hardcoded list of the four: the builder's accepted set must stay
# "whatever directories are shipped", or adding a theme would mean editing the
# builder and the equality would gain a term that can silently drift.
if [ -n "${BRANDING_THEME}" ]; then
    case "${BRANDING_THEME}" in
        *[!A-Za-z0-9._-]*|.*|*..*)
            err "invalid --theme '${BRANDING_THEME}' — want a bare preset name (e.g. dark), not a path"
            exit 1 ;;
    esac
    [ -d "${SPECS_DIR}/branding/themes/${BRANDING_THEME}" ] || {
        err "unknown --theme '${BRANDING_THEME}' (looked in ${SPECS_DIR}/branding/themes/${BRANDING_THEME})"
        exit 1; }
fi

# ── --print-plan: emit the resolved plan and exit BEFORE ANY mutation ──────────
# Runs AFTER full arg parsing / role+GPU+desktop+env validation / the optional-
# services resolution / the standalone posture fold, but BEFORE the run-as-root
# gate directly below (deliberate: planning needs no root), before mkdir, network
# fetches or any sysroot write. One stable KEY=VALUE per line (grep '^PLAN_');
# exit 0. Invalid role/flag combos never reach this point — the validation above
# already exited non-zero, which is exactly what the tests/build-matrix harness
# relies on. SECRETS (--local-pass / --luks-pass / --user-password /
# --root-password values) are NEVER echoed — only a REDACTED presence marker.
# ── Shared build assets (root resolution) ─────────────────────────────────────
# Resolved BEFORE --print-plan so every channel's plan states what is reused. The
# WORK_DIR default is applied a few lines below, so use the SAME
# ${WORK_DIR:-$(pwd)/out} expression _plan WORK_DIR uses — both must agree.
BOARD_POOL_KEY="snap-build-x86"
SHARED_ROOT="$(sa_root "${WORK_DIR:-$(pwd)/out}" "${SHARED_ASSETS_DIR}")"
if [ -n "${SHARED_ROOT}" ]; then
    SHARED_DISTDIR="$(sa_distfiles_dir "${SHARED_ROOT}")"
    SHARED_SEED_DIR="$(sa_seed_dir "${SHARED_ROOT}" "amd64")" \
        || { echo "ERROR: cannot resolve the shared stage3 seed dir" >&2; exit 1; }
    # Shared x86 binpkg pool (issue #46): ONE per-arch pool for EVERY amd64 role.
    # The key is the arch constant snap-build-x86, NEVER ${BUILD_SUBDIR} — the Studio
    # passes --build-subdir wl-<entry-id> per worklist entry, and keying the pool on
    # the subdir is exactly what gave every x86 image a fresh empty pool (wave 1:
    # 0% reuse, 590 atoms recompiled in 2+ images at identical versions). All roles
    # share it deliberately: the wave-1 measurement proved compile sets are
    # byte-identical within role groups (pki=be=fe 230/230, laptop=chromebook
    # 590/590), and where roles DO diverge --binpkg-respect-use=y rejects the
    # mismatched binpkg per-package. Cross-ABI reuse stays impossible: the pool is
    # stamped/guarded by sa_pool_guard (CHOST + CFLAGS + profile) below.
    X86_POOL_DIR="$(sa_pool_dir "${SHARED_ROOT}" "${BOARD_POOL_KEY}")" \
        || { echo "ERROR: cannot resolve a shared binpkg pool for '${BOARD_POOL_KEY}'" >&2; exit 1; }
else
    SHARED_DISTDIR=""
    SHARED_SEED_DIR=""
    X86_POOL_DIR=""   # --no-shared-assets: legacy chroot-internal pool (see mount_chroot)
fi
# Signed-kernel artifact cache root. Empty (⇒ every lookup MISSES, nothing is stored)
# when --no-kernel-cache, HUGMESH_KERNEL_CACHE=off, or the shared root itself is off.
KERNEL_CACHE_ROOT="$(kc_root "${SHARED_ROOT}")"
if ${PRINT_PLAN}; then
    _plan() { printf 'PLAN_%s=%s\n' "$1" "$2"; }
    # Role tag (mirrors the Phase-9 artifact naming): the role verbatim; client
    # devices carry person-role + primary domain.
    _PLAN_ROLE_TAG="${ROLE}"
    # UNAFFILIATED artifacts carry no person-role/domain tie — the bare role name.
    if ${ROLE_CLIENT} && ! ${UNAFFILIATED}; then
        _pd="${DOMAINS%%[ ,]*}"; _dt="${_pd//./_}"
        _PLAN_ROLE_TAG="${ROLE}-${PERSON_ROLE}${_dt:+-${_dt}}"
    fi
    _plan BUILDER            "build-x86-host-stage4.sh"
    _plan PLATFORM           "x86"
    _plan ARCH               "amd64"
    _plan ROLE               "${ROLE}"
    _plan ROLE_TAG           "${_PLAN_ROLE_TAG}"
    _plan ENV                "${ENV}"
    _plan ROLE_CLASS         "$(${STANDALONE} && echo standalone || { ${ROLE_CLIENT} && echo client || echo node; })"
    _plan DESKTOP            "$(${ROLE_CLIENT} && echo "${DESKTOP}$(${CAPABLE} && echo '+capable')" || echo none)"
    _plan GPU_DRIVER         "${GPU_DRIVER}"
    _plan CUDA               "${NVIDIA_CUDA}"
    _plan K8S                "${ROLE_K8S}"
    _plan PERSON_ROLE        "${PERSON_ROLE:-none}"
    _plan STANDALONE         "${STANDALONE}"
    _plan UNAFFILIATED       "${UNAFFILIATED}"
    _ARTS="stage4.tar.xz"
    ${BUILD_IMG}      && _ARTS="${_ARTS},img"
    ${LIVE_ISO}       && _ARTS="${_ARTS},live.iso"
    ${INSTALLER_ISO}  && _ARTS="${_ARTS},installer.iso"
    ${BUILD_TAR}      && _ARTS="${_ARTS},fs.tar.xz"
    _plan ARTIFACTS          "${_ARTS}"
    _plan ARTIFACT_PREFIX    "${BRAND}-x86-amd64-${_PLAN_ROLE_TAG}-${ENV}-<timestamp>"
    _plan WORK_DIR           "${WORK_DIR:-$(pwd)/out}"
    # Shared build assets. Additive PLAN_ keys (grep -qx consumers unaffected).
    # SHARED_POOL names the per-arch pool mount_chroot bind-mounts over the chroot's
    # /var/cache/binpkgs (issue #46); with sharing off the pool stays chroot-internal.
    _plan SHARED_ASSETS      "${SHARED_ROOT:-off}"
    _plan SHARED_SEED_DIR    "${SHARED_SEED_DIR:-${WORK_DIR:-$(pwd)/out}/${BUILD_SUBDIR}}"
    _plan SHARED_DISTDIR     "${SHARED_DISTDIR:-none}"
    _plan SHARED_POOL        "${X86_POOL_DIR:-no (private chroot-internal /var/cache/binpkgs)}"
    _plan KERNEL_CACHE       "${KERNEL_CACHE_ROOT:-off}"
    # Prebuild mode (shared-binpkg): 1 ⇒ populate PKGDIR then exit before image
    # assembly. Additive PLAN_ key (grep -qx consumers unaffected).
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
    _plan HOSTNAME           "${HOSTNAME:-$(hugmesh_role_hostname x86 "${ROLE}" "${BRAND}")}"
    _plan OPTIONAL_SERVICES  "$(${ROLE_CLIENT} && echo none || echo "${OPTIONAL_SERVICES:-none}")"
    # Additive PLAN_ key (grep -qx consumers unaffected): what the tor NODE gates below
    # will do, from the SAME predicate + arrays they call — `off`, or the packages and
    # runlevel services a tor-selected node image carries.
    _plan TOR_ONION          "$(_tor_node_selected && echo "on packages=${TOR_NODE_PACKAGES[*]} services=${TOR_NODE_SERVICES[*]}" || echo off)"
    tor_domains_plan_line "$(_tor_node_selected && echo on || echo off)"   # PLAN_TOR_DOMAINS=<slugs>, PLAN_TOR_DEVICE=<slug>; nothing without --tor-domain/--tor-device (#582, #1642)
    _plan MESH               "$(${SKIP_MESH} && echo skip || echo "headscale=${HEADSCALE_VERSION},tailscale=$(${SKIP_TAILSCALE} && echo skip || echo "${TAILSCALE_VERSION}")")"
    _plan SSO                "$(${SKIP_SSO} && echo off || echo casdoor-oidc)"
    _plan SSO_ISSUER         "$(${SKIP_SSO} && echo none || echo "${SSO_ISSUER:-https://id.${CLUSTER_DOMAIN}}")"
    _plan IDP                "${IDP}"
    _plan IDP_ISSUER         "${IDP_ISSUER:-none}"
    _plan IDP_CLIENT_ID      "${IDP_CLIENT_ID:-none}"
    _plan IDP_JWKS           "${IDP_JWKS:-none}"
    _plan ENCRYPT_ROOT       "${ENCRYPT_ROOT}"
    _plan LUKS_PASS          "$([ -n "${LUKS_PASS}" ] && echo REDACTED || echo none)"
    _plan LOCAL_PASS         "$([ -n "${LOCAL_PASSHASH}" ] && echo REDACTED || echo none)"
    _plan FLAGS_EFFECTIVE    "env=${ENV} img=${BUILD_IMG} live_iso=${LIVE_ISO} installer_iso=${INSTALLER_ISO} tar=${BUILD_TAR} img_size=${ROOT_MiB} grow=${GROW_POLICY} compress=${COMPRESS_IMG} compress_level=${COMPRESS_LEVEL} resume=${RESUME} skip_kernel=${SKIP_KERNEL} skip_mesh=${SKIP_MESH} skip_tailscale=${SKIP_TAILSCALE} skip_sso=${SKIP_SSO} standalone=${STANDALONE} desktop=${DESKTOP} capable=${CAPABLE} heavy_from_source=${HEAVY_FROM_SOURCE} gpu_driver=${GPU_DRIVER} cuda=${NVIDIA_CUDA} encrypt_root=${ENCRYPT_ROOT} secure_boot=${SECURE_BOOT} media_data=${MEDIA_DATA} installer_ui=${INSTALLER_UI} permit_root_login=${PERMIT_ROOT_LOGIN} enable_wifi=${ENABLE_WIFI} enable_bluetooth=${ENABLE_BLUETOOTH} unaffiliated=${UNAFFILIATED}"
    _plan PACKAGES_ADD       "${PACKAGES_ADD}"
    _plan PACKAGES_DROP      "${PACKAGES_DROP}"
    while read -r _dck _dcv; do _plan "${_dck}" "${_dcv}"; done < <(dc_plan_lines)
    _plan PRETEND_ONLY       "${PRETEND_ONLY}"
    exit 0
fi

# ── --bundle-source preflight (real builds only) ──────────────────────────────
# Resolve the bundle's file list now (seconds), not hours in at the bundle step. With
# no trustworthy list (bundle_source_list: not a git checkout git can read, not a
# bundled tree) the build goes on WITHOUT the bundle and says so, whether the bundle
# was asked for or defaulted: the Studio passes --bundle-source on every build, and a
# worktree mounted alone at /src (its gitdir outside the mount), a tarball copy or
# the image-gen worker's baked tree (no .git) must still build. After --print-plan,
# so the plan channel never reads the checkout.
if ${BUNDLE_SOURCE}; then
    _bundle_list="$(mktemp)"
    if ! bundle_source_list "${SCRIPT_DIR}" "${_bundle_list}"; then
        warn "--bundle-source: NOT bundling the generator source (see the error above) — the image ships without it and without hugmesh-regenerate. Build from a git checkout to bundle it."
        BUNDLE_SOURCE=false
    fi
    rm -f "${_bundle_list}"
fi

# ── A standalone DESKTOP needs its login password (real builds only) ──────────
# Root is locked and there is no KEYS stick or SSO, so the --local-pass account is
# the only way in, and its first-boot random one-time password goes to a console
# that sits behind the graphical greeter. The Studio and the TUI refuse this
# before dispatch; this is the same refusal for the CLI/Makefile path. After
# --print-plan, so the plan channel (and matrix.tsv) still describe the config.
if ${STANDALONE} && ${ROLE_CLIENT} && [ -z "${LOCAL_PASSHASH}" ] && ! ${PRETEND_ONLY}; then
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

[ "$(id -u)" -eq 0 ] || { err "Run as root (chroot emerge + ISO build need it)."; exit 1; }
[ -z "${WORK_DIR}" ] && WORK_DIR="$(pwd)/out"
# UNREACHABLE belt-and-braces: every role arm above already assigned one. Derived
# through the shared table rather than hardcoded, so this line cannot become the
# place a role-spelled hostname quietly survives a rename.
[ -z "${HOSTNAME}" ] && HOSTNAME="$(hugmesh_role_hostname x86 "${ROLE}" "${BRAND}")"
# BUILD_ROOT = the per-arch heavy build tree under WORK_DIR (default
# WORK_DIR/snap-build-x86). The sysroot, ISO staging, distfiles, pkgdir, seed
# tarball and downloads all live here so the amd64 build never collides with the
# aarch64 (Pi) build that shares the same WORK_DIR. Finished PRODUCTS
# (.img/.iso/.fs.tar.xz/stage4) still go to WORK_DIR (see STAGE4/IMG_PATH below).
BUILD_ROOT="${WORK_DIR}/${BUILD_SUBDIR}"
SYSROOT="${BUILD_ROOT}/sysroot"
ISO_DIR="${BUILD_ROOT}/isoroot"
CHOST="x86_64-pc-linux-gnu"

# Build logs (fix D, session 20260716-160638-f8c153): this builder used to have
# NO log redirect at all — its 5 node-image runs (~16min each) of that session
# left nothing on disk and the boost[python] wall could only be diagnosed from
# the Studio session JSON error_tail. Mirror the ARM builders: a session-shared
# build.log (tee -a append; what Studio's build_sessions.log_path and
# build-menu.sh monitor) PLUS a per-image build-<entry-id>.log derived from the
# EXISTING --build-subdir argv (wl-<entry-id> for worklist runs). No new flags.
LOG_FILE="${WORK_DIR}/build.log"
IMAGE_LOG_FILE="${WORK_DIR}/build-${BUILD_SUBDIR#wl-}.log"

# Single, sortable UTC build stamp shared by EVERY artifact of this run, so the
# .img / .iso / stage4 / fs tarball all carry the same identifier. Computed once
# here at build start. Artifacts are named:
#   ${BRAND}-x86-amd64-${ROLE_TAG}-${ENV}-${BUILD_TS}.<ext>
# (the ${BRAND}- prefix + role token keep the QEMU launcher's and flash-disk.sh's
#  'hugmesh-x86-*' / 'hugmesh-*-<role>-*' autodetect globs matching.)
# The role tag IS the role. It only ever translated because `be+gpu` carried a `+`
# that is illegal in a filename-ish token; `backend-gpu` is filename-safe, so the
# be+gpu->host fold (and its --print-plan twin) is gone. Consumers that must still
# find an OLD artifact glob the aliases (hugmesh_role_aliases_of).
ROLE_TAG="${ROLE}"
# FD-08: client device artifacts carry the person-role + primary-domain tag so the
# filename identifies who/what the device is tied to (cosmetic per ADR-12 — the real
# isolation is per-domain authz, not the name). e.g. laptop-user-acme_example.
# UNAFFILIATED artifacts carry no person-role/domain tie — the bare role name.
if ${ROLE_CLIENT} && ! ${UNAFFILIATED}; then
    _primary_domain="${DOMAINS%%[ ,]*}"                       # first domain (space/comma sep)
    _domtag="${_primary_domain//./_}"                         # filesystem-safe
    ROLE_TAG="${ROLE}-${PERSON_ROLE}${_domtag:+-${_domtag}}"
fi

# --from-step: the late-step record. A full run writes it fresh at the point where the
# sysroot is final (just before the stage4 is packed) and removes any old one first
# thing, so a run that dies earlier leaves none. Each late step appends done=<step>.
LATE_STATE="${BUILD_ROOT}/late-steps.state"
late_state_get() { sed -n "s/^$1=//p" "${LATE_STATE}" 2>/dev/null | tail -1; }
# late_entry_build_ts — print the stamp of the run a --from-step rerun continues, or
# say why there is none (rc 1). The record above is the evidence; a build from before
# it existed is accepted on the build lock's stamp (the lock is rewritten by every run
# at its start, so it names the LAST run) together with that run's stage4, which only
# a run that got past its last sysroot change can have written.
late_entry_build_ts() {
    local ts="" from="" s4
    if [ -s "${LATE_STATE}" ]; then
        ts="$(late_state_get BUILD_TS)"; from="${LATE_STATE}"
    elif [ -s "${BUILD_ROOT}.lock" ]; then
        ts="$(sed -n 's/.*build_ts=\([^[:space:]]*\).*/\1/p' "${BUILD_ROOT}.lock" | tail -1)"
        from="${BUILD_ROOT}.lock"
    fi
    if ! [[ "${ts}" =~ ^[0-9]{8}T[0-9]{6}Z$ ]]; then
        err "--from-step ${FROM_STEP}: this build tree holds no earlier run to continue (nothing usable in ${LATE_STATE} or ${BUILD_ROOT}.lock)"
        return 1
    fi
    s4="${WORK_DIR}/${BRAND}-x86-amd64-${ROLE_TAG}-${ENV}-${ts}.stage4.tar.xz"
    if [ "${from}" != "${LATE_STATE}" ] || [ "${FROM_STEP}" != package-stage4 ]; then
        if [ ! -s "${s4}" ]; then
            err "--from-step ${FROM_STEP}: the run ${ts} (from ${from}) has no stage4 at ${s4}, so it never got past its last sysroot change — run the build without --from-step"
            return 1
        fi
    fi
    printf '%s\n' "${ts}"
}
BUILD_TS="$(date -u +%Y%m%dT%H%M%SZ)"
if [ -n "${FROM_STEP}" ]; then
    BUILD_TS="$(late_entry_build_ts)" || exit 1
fi
info "Build stamp: ${BUILD_TS} (UTC; brand=${BRAND}, env=${ENV})"

# GPU-derived make.conf tokens — the --gpu-driver matrix selects VIDEO_CARDS and
# which vendor stack is layered on. FREE (open) drivers are the default; only the
# 'nvidia' value pulls a proprietary DISPLAY driver (nvidia-drivers, nouveau
# blacklisted). amd-pro / intel-pro keep the OPEN display driver and add the
# vendor's proprietary/closed compute + Vulkan stack (see packages-gpu-*-pro.list).
# The card list itself comes from gpu_video_cards() — the SAME matrix
# assert_spec_video_cards() already checked the specs against at argv time — and
# NVIDIA_PROPRIETARY/AMD_PRO/INTEL_PRO were derived there too.
if ${GPU}; then
    GPU_USE="vulkan vaapi vdpau gbm egl gles2"
    VIDEO_CARDS="$(dc_effective_video_cards "$(gpu_video_cards "${GPU_DRIVER}")")"
    [ -n "${DC_VIDEO_CARDS}" ] && info "VIDEO_CARDS override (--video-cards): ${VIDEO_CARDS}"
    info "GPU driver: ${GPU_DRIVER} (VIDEO_CARDS='${VIDEO_CARDS}')$(${NVIDIA_PROPRIETARY} && echo ' — NVIDIA proprietary, nouveau blacklisted'; ${AMD_PRO} && echo ' — + AMDGPU-PRO Vulkan/OpenCL'; ${INTEL_PRO} && echo ' — + Intel compute/media stack')${NVIDIA_CUDA:+ + CUDA toolkit}"
else
    GPU_USE=""
    VIDEO_CARDS=""
fi
# Client-desktop make.conf USE (appended LAST in make.conf.tmpl so it overrides the
# hardened headless -X/-gtk posture for client roles only). Nodes leave it empty.
if ${ROLE_CLIENT}; then
    CLIENT_USE="X gtk dbus elogind udev"
    [ "${DESKTOP}" = "full" ] && CLIENT_USE="${CLIENT_USE} pulseaudio pipewire"
    # A Wayland compositor from the Desktop step (--desktop-sessions) needs wayland.
    _dc_use="$(dc_client_use_extra)"
    [ -n "${_dc_use}" ] && CLIENT_USE="${CLIENT_USE} ${_dc_use}"
    INPUT_DEVICES="libinput"   # Xorg keyboard/mouse/touchpad (via x11-base/xorg-drivers)
    # Client roles keep man pages; doc/info still skipped (not needed at runtime).
    # The .mo pattern masks ONLY the empty-basename catalogs from the gettext-0.23.2
    # empty-$(DOMAIN) bug (see the headless branch below): autotools-NLS packages
    # (grub/parted/cpio/openbox/speech-dispatcher/...) each install a file literally
    # named /usr/share/locale/<lang>/LC_MESSAGES/.mo that gettext already owns, and
    # collision-protect then refuses the WHOLE merge — the 2026-07-08 proof build
    # lost 143 packages to this. Real catalogs (openbox.mo etc.) are kept: desktops
    # deliberately retain translations.
    INSTALL_MASK="/usr/share/doc /usr/share/info /usr/share/locale/*/LC_MESSAGES/.mo"
else
    CLIENT_USE=""
    INPUT_DEVICES=""           # headless nodes run no X server
    # Also strip /usr/share/locale on headless nodes: they need no UI translations,
    # AND it dodges a tree-wide file-collision bug where gettext-0.23.2 + util-linux/
    # parted/grub/systemd-utils each install an empty-basename catalog
    # (/usr/share/locale/<lang>/LC_MESSAGES/.mo) that collides between packages, so
    # grub/parted/dracut fail to merge and the stage4 payload comes up incomplete.
    INSTALL_MASK="/usr/share/doc /usr/share/man /usr/share/info /usr/share/locale"
fi

# Reconcile the legacy SKIP_ISO switch with the new opt-in ISO design: an ISO
# build runs only when --live-iso or --installer-iso was requested. The prereq
# check + Phase-10 gate key off SKIP_ISO, so keep it as the negation of "any ISO".
if ${LIVE_ISO} || ${INSTALLER_ISO}; then SKIP_ISO=false; else SKIP_ISO=true; fi

render_template() {
    # Identity/branding/media/secret tokens are user/operator-influenced and land on the
    # REPLACEMENT side of `sed s|..|VALUE|` — a `|`/`&`/`\` (or newline) would terminate
    # the s-command, smuggle a second sed command, or backref the match into the rendered
    # artifact (which becomes a root-run script: firstboot/local.d/make.conf). Escape each
    # through _sed_rep_escape before substitution. (Up-front validators already forbid the
    # worst chars; this is the sink-side second layer.)
    local _user _userpass _rootpass _brand _btitle _domain _org _host
    local _mmount _mlabel _mmarkers _sdir _vdir
    _user="$(_sed_rep_escape "${DEFAULT_USER}")"
    _userpass="$(_sed_rep_escape "${DEFAULT_USER_PASS}")"
    _rootpass="$(_sed_rep_escape "${ROOT_PASS}")"
    _brand="$(_sed_rep_escape "${BRAND}")"
    _btitle="$(_sed_rep_escape "${BRAND_TITLE}")"
    _domain="$(_sed_rep_escape "${CLUSTER_DOMAIN}")"
    _org="$(_sed_rep_escape "${ORG}")"
    _host="$(_sed_rep_escape "${HOSTNAME}")"
    _mmount="$(_sed_rep_escape "${MEDIA_MOUNT}")"
    _mlabel="$(_sed_rep_escape "${MEDIA_LABEL}")"
    _mmarkers="$(_sed_rep_escape "${MEDIA_MARKERS}")"
    _sdir="$(_sed_rep_escape "${STEAM_DIR}")"
    _vdir="$(_sed_rep_escape "${VAULTS_DIR}")"
    sed -e "s|@@CHOST@@|${CHOST}|g" -e "s|@@JOBS@@|${JOBS}|g" \
        -e "s|@@WORK_DIR@@|${BUILD_ROOT}|g" -e "s|@@HOSTNAME@@|${_host}|g" \
        -e "s|@@TIMEZONE@@|${TIMEZONE}|g" -e "s|@@DEFAULT_USER@@|${_user}|g" \
        -e "s|@@DEFAULT_USER_PASS@@|${_userpass}|g" -e "s|@@ROOT_PASS@@|${_rootpass}|g" \
        -e "s|@@BRAND@@|${_brand}|g" -e "s|@@BRAND_TITLE@@|${_btitle}|g" \
        -e "s|@@DOMAIN@@|${_domain}|g" -e "s|@@ORG@@|${_org}|g" \
        -e "s|@@ENV@@|${ENV}|g" \
        -e "s|@@GPU_USE@@|${GPU_USE}|g" -e "s|@@VIDEO_CARDS@@|${VIDEO_CARDS}|g" \
        -e "s|@@CLIENT_USE@@|${CLIENT_USE}|g" -e "s|@@INPUT_DEVICES@@|${INPUT_DEVICES}|g" \
        -e "s|@@INSTALL_MASK@@|${INSTALL_MASK}|g" \
        -e "s|@@STANDALONE@@|${STANDALONE}|g" -e "s|@@LOCAL_PASSHASH@@|${LOCAL_PASSHASH}|g" \
        -e "s|@@LOCAL_ADMIN@@|${LOCAL_ADMIN}|g" \
        -e "s|@@MEDIA_DATA@@|${MEDIA_DATA}|g" -e "s|@@MEDIA_MOUNT@@|${_mmount}|g" \
        -e "s|@@MEDIA_LABEL@@|${_mlabel}|g" -e "s|@@MEDIA_MARKERS@@|${_mmarkers}|g" \
        -e "s|@@STEAM_DIR@@|${_sdir}|g" -e "s|@@STEAM_DELIVERY@@|${STEAM_DELIVERY}|g" \
        -e "s|@@VAULTS_DIR@@|${_vdir}|g" -e "s|@@VAULTS_ENABLED@@|${VAULTS_ENABLED}|g" \
        "$1" > "$2"
}

# ── harden_radios <sysroot> ───────────────────────────────────────────────────
# WiFi + Bluetooth are DISABLED BY DEFAULT (hardened posture). For each radio
# left OFF (ENABLE_WIFI / ENABLE_BLUETOOTH = false) we (a) blacklist its kernel
# modules in /etc/modprobe.d/ so they don't autoload, and (b) drop a first-boot
# /etc/local.d action that rfkill-blocks it and (for WiFi) tells NetworkManager
# to leave wlan unmanaged. ETHERNET + the Tailscale tailnet are NEVER touched.
# Idempotent + best-effort at runtime (missing rfkill/nmcli = skipped).
harden_radios() {
    local sysroot="$1"
    mkdir -p "${sysroot}/etc/modprobe.d" "${sysroot}/etc/local.d" \
             "${sysroot}/etc/NetworkManager/conf.d"
    # Per-affiliation name (${MODPROBE_RADIO_CONF}, declared next to the boot-chain
    # identifiers): this function is called UNGATED for every x86 role, so a literal
    # hugmesh-* name here would put one on the operator's unaffiliated image. The
    # truncation is unconditional and deliberate (idempotent re-runs / --resume), which
    # is precisely why the file — and therefore the name — is always present.
    local bl="${sysroot}/etc/modprobe.d/${MODPROBE_RADIO_CONF}"
    : > "${bl}"
    local act="${sysroot}/etc/local.d/02-radio-hardening.start"

    {
        echo "#!/bin/sh"
        echo "# Radio hardening (generated by build-*-stage4.sh). WiFi/Bluetooth are"
        echo "# OFF by default; rfkill-block them at boot. Ethernet + tailnet untouched."
        echo "command -v rfkill >/dev/null 2>&1 || exit 0"
    } > "${act}"

    # ENABLE_WIFI=auto: a desktop user must be able to join Wi-Fi from the tray; only an explicit
    # ENABLE_WIFI=false (brand.conf / Studio "lock radios") keeps it hardened-off on a desktop.
    local _wifi="${ENABLE_WIFI}"
    if [ "${_wifi}" = "auto" ]; then if ${ROLE_CLIENT}; then _wifi=true; else _wifi=false; fi; fi
    if [ "${_wifi}" != "true" ]; then
        {
            echo "# WiFi disabled by default (ENABLE_WIFI=false) — hardened posture."
            echo "blacklist cfg80211"
            echo "blacklist mac80211"
            echo "blacklist iwlwifi"
            echo "blacklist ath"
            echo "blacklist brcmfmac"
            echo "blacklist rtw88_core"
        } >> "${bl}"
        {
            echo "rfkill block wifi 2>/dev/null || true"
            echo "command -v nmcli >/dev/null 2>&1 && nmcli radio wifi off 2>/dev/null || true"
        } >> "${act}"
        # Keep NetworkManager from managing/auto-enabling WiFi (wired stays managed).
        printf '[device]\nwifi.scan-rand-mac-address=yes\n\n[main]\n# WiFi disabled by default; managed=ethernet only.\n' \
            > "${sysroot}/etc/NetworkManager/conf.d/10-no-wifi.conf"
        info "WiFi DISABLED by default (rfkill block + blacklist + NM no-wifi). Re-enable with --enable-wifi."
    else
        rm -f "${sysroot}/etc/NetworkManager/conf.d/10-no-wifi.conf"   # a --resume over a hardened sysroot
        info "WiFi ENABLED (${ENABLE_WIFI}: --enable-wifi / ENABLE_WIFI=true, or a desktop role by default)."
    fi

    if [ "${ENABLE_BLUETOOTH}" != "true" ]; then
        {
            echo "# Bluetooth disabled by default (ENABLE_BLUETOOTH=false) — hardened posture."
            echo "blacklist bluetooth"
            echo "blacklist btusb"
            echo "blacklist btintel"
            echo "blacklist btrtl"
            echo "blacklist btbcm"
        } >> "${bl}"
        echo "rfkill block bluetooth 2>/dev/null || true" >> "${act}"
        info "Bluetooth DISABLED by default (rfkill block + blacklist + no service). Re-enable with --enable-bluetooth."
    else
        info "Bluetooth ENABLED (--enable-bluetooth / ENABLE_BLUETOOTH=true)."
    fi

    echo "rm -f /etc/local.d/02-radio-hardening.start" >> "${act}"
    chmod +x "${act}"
    # If both radios are enabled, the blacklist + action are inert; leave a note.
    [ -s "${bl}" ] || echo "# (no radios blacklisted — both WiFi and Bluetooth enabled)" > "${bl}"
}

# ── write_growfs_conf <dest> ──────────────────────────────────────────────────
# Emit the first-boot grow policy file consumed by the growroot service (GROW=
# fill|none|<size>). The comment header documents the per-device overrides so an
# operator editing the copy on the ESP needs no external docs.
write_growfs_conf() {
    local dest="$1"
    mkdir -p "$(dirname "${dest}")"
    cat > "${dest}" <<GROWFS_EOF
# growfs.conf — first-boot root-grow policy (read by the growroot service).
#   GROW=fill    grow the root to fill the WHOLE USB/SSD/NVMe (DEFAULT)
#   GROW=none    do not grow; keep the compact flashed layout
#   GROW=<size>  cap the root filesystem, e.g. 16G, 12000M, 50% (% of device)
# Precedence (first wins): kernel cmdline growfs=<v> > this file on the ESP >
#   /etc/growfs.conf (baked) > built-in fill. Edit this copy on the ESP to
#   retune a single flashed medium without rebuilding the image.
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
# Pin first-party FLOATING image tags (`:dev`) to the pinned RELEASE_TAG for prod
# so the prod-hygiene gate finds no floating tag, and PRUNE the ENV=test e2e
# harness wave (the test-runner app + its test-only manifests) from the baked
# prod tree. Runs ONLY for ENV=prod (called from gate_env_apps). Conservative sed:
# only first-party image lines (image: ...hugmesh-.../...-{api,ui,bff,web,gateway}:dev
# + the akkoma/tuwunel pins) are rewritten; third-party `:dev`-less images untouched.
rewrite_prod_image_tags() {
    # The implementation is shared with the Pi builder's gate_env_apps (and through
    # it the Orange Pi node builders): scripts/_prod-gate-lib.sh. It pins the :dev
    # tags, prunes the test-runner wave and runs the static prod-hygiene self-check,
    # failing closed. (The RUNTIME leg is the ArgoCD PreSync hook Job
    # apps/00-prod-hygiene.yaml runs in-cluster.)
    prod_gate_cluster_tree "${SYSROOT}/var/lib/hugmesh/cluster" "${RELEASE_TAG}" \
        "${SCRIPT_DIR}/scripts/validate-prod-hygiene.sh" \
        || { err "ENV=prod: the baked cluster tree is not clean for prod (see above); refusing to build a prod image"; exit 1; }
}

# ── OPTIONAL-SERVICE gate ───────────────────────────────────────────────────
# gate_optional_services() and its _opt_* helpers/renderers (including the
# anubis ENV decision + public-ingress PoW reroute, NEITHER of which this file
# ever had) now live in the SHARED scripts/_optional-services-lib.sh, sourced at
# the top of this file. This file used to carry its own copy; see the lib header
# for the three divergences that copy shipped.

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

# Parameterize the games-realm OIDC identity on GAMES_DOMAIN. rebrand_sysroot does
# NOT touch the .games literals (its rules match hugmesh.net / hugmesh-),
# so the games host + issuer + redirects would otherwise stay hugmesh.games and
# break iss-strict JWT validation under the subdomain default. Runs UNCONDITIONALLY
# (even for the default brand) and BEFORE rebrand_sysroot so the default literal
# games.hugmesh.net composes with the hugmesh.net->CLUSTER_DOMAIN
# rule. A custom GAMES_DOMAIN (e.g. <brand>.games) is rebrand-neutral.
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
    # GAMES_DOMAIN is allowlisted ([a-z0-9.-]) at parse; escape it against the sed
    # replacement metacharacters (\ & |) for defense-in-depth — matching how every other
    # rendered field is handled, so this stays injection-proof if the validator is ever
    # loosened. (The '#'-delimited sink below is also safe: the allowlist excludes '#'.)
    local gd_e; gd_e="$(_sed_rep_escape "${GAMES_DOMAIN}")"
    local gid_e; gid_e="$(_sed_rep_escape "${gid}")"
    # URL-SCHEME-ANCHORED: only rewrite hugmesh.games when it is a HOST (right
    # after the // of https://...), so the games-realm origin/issuer/redirect/website
    # URLs flip to ${GAMES_DOMAIN} while the canonical IMAGE repo paths
    # (hugmesh/hugmesh.games-backend, .../hugmesh.games/backend) are
    # left untouched. id.hugmesh.games -> the issuer host above; bare host -> ${GAMES_DOMAIN}.
    while IFS= read -r -d '' f; do
        if grep -q '//id\.hugmesh\.games\|//hugmesh\.games\|: id\.hugmesh\.games$' "${f}" 2>/dev/null; then
            sed -i -E \
                -e "s|//id\\.hugmesh\\.games|//${gid_e}|g" \
                -e "s#^([[:space:]-]*(host|hostname): )id\\.hugmesh\\.games\$#\\1${gid_e}#" \
                -e "s|//hugmesh\\.games|//${gd_e}|g" \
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
            "s#(games-issuer-host(, value)?: \")id\\.hugmesh\\.games\"#\\1${gid_e}\"#" "${ga}"
    done
    # The games PUBLIC host literal (the portal Ingress + the tunnel rule) is
    # "games.hugmesh.net" so it composes with the hugmesh.net ->
    # CLUSTER_DOMAIN rebrand into games.<CLUSTER_DOMAIN> = the DEFAULT GAMES_DOMAIN.
    # If the operator set a CUSTOM GAMES_DOMAIN (e.g. the real <brand>.games TLD),
    # the host must follow it instead of the subdomain default — rewrite it here,
    # BEFORE rebrand (which would otherwise only map the hugmesh.net suffix).
    if [ "${GAMES_DOMAIN}" != "games.hugmesh.net" ]; then
        local hf
        for hf in "${tree}/manifests/games-portal/ingress.yaml" "${tree}/manifests/cloudflared/configmap.yaml" \
                  "${tree}/apps/50-games.yaml" "${tree}/manifests/games/kustomization.yaml" \
                  "${tree}/apps/40-frontend.yaml" "${tree}/manifests/frontend/kustomization.yaml"; do
            if [ -f "${hf}" ]; then
                sed -i -E "s#games\\.hugmesh\\.net#${gd_e}#g" "${hf}"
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
        rewrite_prod_image_tags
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
    #    touches /etc/hugmesh/coturn-public on the relay node (then it admits
    #    3478/5349 UDP+TCP + the 49152-49200/udp relay window through firewalld
    #    at runtime and lifts its own nftables backstop; converges <=60s).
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

# Rebrand the baked cluster tree (no-op for default hugmesh naming).
rebrand_sysroot() {
    if [ "${BRAND}" = "hugmesh" ] && [ "${CLUSTER_DOMAIN}" = "hugmesh.net" ] \
       && [ "${ORG}" = "hugmesh" ] && [ "${BRAND_TITLE}" = "HugMesh Systems" ]; then
        info "Branding: default (hugmesh) — no rebrand"; return 0
    fi
    banner "Rebranding baked config -> brand=${BRAND} domain=${CLUSTER_DOMAIN} org=${ORG}"
    local org_lc; org_lc="$(echo "${ORG}" | tr '[:upper:]' '[:lower:]')"
    # All of these land on the REPLACEMENT side of `sed s|..|VALUE|` across the baked
    # cluster tree (configs that later execute on the device); escape sed metacharacters
    # so a tainted brand/domain/org cannot inject a second sed command or corrupt output.
    local _btitle _orglc _org _games _domain _brand _hproj
    _btitle="$(_sed_rep_escape "${BRAND_TITLE}")"
    _orglc="$(_sed_rep_escape "${org_lc}")"
    _org="$(_sed_rep_escape "${ORG}")"
    _games="$(_sed_rep_escape "${GAMES_DOMAIN}")"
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
    done < <(find "${SYSROOT}/var/lib/hugmesh/cluster" "${SYSROOT}/etc/hugmesh" -type f -print0 2>/dev/null)
}

# ── Mesh-node IdP external mode (I6.3) — the baked-tree passes ────────────────
# All four are self-guarding no-ops for the casdoor default (byte-identity) and
# for absent trees, so the ONE call site (apply_idp_external, AFTER rebrand_sysroot
# — the issuer literals must already read id.<CLUSTER_DOMAIN>) is safe on every
# role. Small + dependency-light on purpose: tests extract and run them against a
# fixture tree (tests/scripts/test-idp-builder-functions.sh) — never a real build.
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
    # (http://casdoor…/.well-known/jwks and the issuer-suffixed form) at the
    # external JWKS. JWKS rules run FIRST so the issuer rule cannot half-rewrite a
    # jwks URL into <external-issuer>/.well-known/jwks.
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

# ── 0. Prereqs ─────────────────────────────────────────────────────
banner "Verifying prerequisites"
[ -d "${SPECS_DIR}" ]   || { err "Missing ${SPECS_DIR}"; exit 1; }
[ -d "${SHARED_SPECS}" ] || { err "Missing ${SHARED_SPECS}"; exit 1; }
for t in curl tar file; do command -v "$t" >/dev/null || { err "missing tool: $t"; exit 1; }; done
# .img builder tools (default deliverable) — losetup/mkfs/parted/grub-mkimage must
# be present and the build must run as root (already enforced). grub-mkimage must
# support the x86_64-efi target for the GRUB-EFI removable install.
# NATIVE HOST-TOOL PREFLIGHT. In the builder container each block below keeps
# TODAY'S behavior verbatim (warn + disable) — every tool here was measured
# present in hugmesh-builder:latest, so the hard path is unreachable during
# fleet builds. On a real host, silently disabling an artifact the operator
# explicitly asked for (or that is ON BY DEFAULT, as --live-iso is) is dishonest:
# fail fast, up front, with the exact emerge, instead of finishing hours later
# missing the thing they wanted.
if ${BUILD_IMG}; then
    if ! hostguard_require_host_tools ".img build" \
            "sys-block/parted sys-apps/util-linux sys-fs/dosfstools sys-fs/e2fsprogs sys-boot/grub" \
            --hint "Or pass --no-img to build without the raw .img." \
            -- parted losetup mkfs.vfat mkfs.ext4 blkid grub-mkimage; then
        for t in parted losetup mkfs.vfat mkfs.ext4 blkid grub-mkimage; do
            command -v "$t" >/dev/null || { warn "missing ${t}; disabling .img build"; BUILD_IMG=false; break; }
        done
    fi
    if ${BUILD_IMG} && [ ! -d /usr/lib/grub/x86_64-efi ]; then
        warn "grub x86_64-efi target not found (/usr/lib/grub/x86_64-efi); .img will not be UEFI-bootable"
        warn "rebuild sys-boot/grub with GRUB_PLATFORMS containing efi-64"
    fi
fi
if ${LIVE_ISO}; then
    if ! hostguard_require_host_tools "--live-iso" "sys-boot/grub dev-libs/libisoburn" \
            --hint "Or pass --no-live-iso to build without it." \
            -- grub-mkrescue xorriso; then
        for t in grub-mkrescue xorriso; do
            command -v "$t" >/dev/null || { warn "missing ${t}; disabling --live-iso"; LIVE_ISO=false; break; }
        done
    fi
    # Either mksquashfs (sys-fs/squashfs-tools) or tar2sqfs (sys-fs/squashfs-tools-ng)
    # can squash the rootfs; the squash step below picks whichever is present.
    if ${LIVE_ISO} && ! hostguard_require_host_tools "--live-iso" \
            "sys-fs/squashfs-tools" \
            --hint "Or emerge sys-fs/squashfs-tools-ng instead (its tar2sqfs also works). Or pass --no-live-iso to build without it." \
            -- "mksquashfs|tar2sqfs"; then
        warn "missing mksquashfs AND tar2sqfs; disabling --live-iso"; LIVE_ISO=false
    fi
fi
# --installer-iso is SOFT: unlike .img/--live-iso, a missing xorriso does not lose
# the artifact — the build leaves an installable TREE, a first-class deliverable it
# reports as INSTALLER_ISO_PATH="... (tree; no xorriso to wrap an ISO)". Failing
# fast here would turn a build that SUCCEEDS today into exit 1.
if ${INSTALLER_ISO}; then
    if ! hostguard_require_host_tools "--installer-iso" "dev-libs/libisoburn" --soft -- xorriso; then
        warn "no xorriso; installer ISO will be left as a plain tree"
    fi
fi
# Secure Boot chain tools live on the BUILD HOST (UKI/GRUB signing happens outside
# the chroot; shim is copied off the host). Warn EARLY and non-fatally — the build
# still completes but the artifacts degrade to bare GRUB / an unsigned UKI — so the
# operator learns NOW instead of after the multi-hour emerge (the late inline warns
# at the sign/ESP/ISO steps still fire).
if ${SECURE_BOOT}; then
    command -v sbsign >/dev/null 2>&1 \
        || warn "sbsign not found (install app-crypt/sbsigntools in the builder): UKI/GRUB will NOT be signed — Secure Boot chain won't verify"
    # NOT `find … | grep -q .`: under `set -o pipefail` a missing /usr/lib/shim makes find exit 1, so
    # the pipeline "failed" even though /usr/share/shim/BOOTX64.EFI was found and every build warned
    # "no shim" while the builder had it. Capture the first hit and test that instead.
    [ -n "$(find /usr/share/shim /usr/lib/shim \( -name 'BOOTX64.EFI' -o -name 'shimx64.efi' \) 2>/dev/null | head -1 || true)" ] \
        || warn "no shim under /usr/share/shim or /usr/lib/shim (install sys-boot/shim in the builder): artifacts boot via bare GRUB (no shim Secure Boot chain)"
fi

# ── BEGIN shared block: SELinux node-policy host tools ────────────────────────
# The other NINE builders already gate the host SELinux policy toolchain
# (HOST_POLICY_TOOLS, e.g. build-rpi5-stage4.sh:2536) because selinux-base's
# `emake base` shells out to it. This builder never needed it — until now: the
# SELinux node-policy step (scripts/_selinux-policy-lib.sh, called before
# "Packaging stage4 tarball") compiles specs/selinux/*.te with exactly these
# three host binaries. Asserting them HERE, in the prereq block, means a missing
# toolchain fails in the first minute with the exact emerge line instead of after
# the multi-hour @world pass. Same reasoning as the .img/--live-iso preflights
# above: this step is ON BY DEFAULT, so silently losing it would be dishonest.
# Skippable only by an explicit, deliberate operator choice.
if [ "${HUGMESH_SELINUX_MODULES:-1}" != "0" ]; then
    hostguard_require_host_tools "SELinux node-policy modules" \
        "sys-apps/checkpolicy sys-apps/semodule-utils sys-devel/m4" \
        --hint "Or set HUGMESH_SELINUX_MODULES=0 to build deliberately without the hugmesh node policy (the image then boots permissive with only the distro base policy)." \
        -- m4 checkmodule semodule_package \
        || { err "SELinux node-policy modules need m4 + checkmodule + semodule_package on the BUILD HOST."; \
             err "Install: emerge sys-apps/checkpolicy sys-apps/semodule-utils sys-devel/m4"; \
             err "Or set HUGMESH_SELINUX_MODULES=0 to build deliberately without node policy."; exit 1; }
    info "Host SELinux policy build tools present (checkmodule, semodule_package, m4)"
fi
# ── END shared block: SELinux node-policy host tools ──────────────────────────

# ── 1. Directories ─────────────────────────────────────────────────
banner "Preparing build directories"
mkdir -p "${WORK_DIR}" "${BUILD_ROOT}"/{distfiles,pkgdir} "${SYSROOT}" "${ISO_DIR}"
# Shared asset root: seed cache + fleet distfiles + the per-arch binpkg pool
# (issue #46). The pool takes sa_pool_hold's LONG-LIVED single-writer lock before
# anything can populate it: the tree has no binpkg-multi-instance, so two
# concurrent writers into one pkgdir overwrite each other's package instances
# (docs/SHARED-BINPKG.md invalidation rule #3) — and one arch-wide x86 pool makes
# that reachable from ANY two concurrent x86 builds, not just same-role ones.
# A held lock fails FAST with the holder named (same semantics as the ARM lane);
# --no-shared-assets remains the private-pool escape hatch.
if [ -n "${SHARED_ROOT}" ]; then
    mkdir -p "${SHARED_SEED_DIR}" "${SHARED_DISTDIR}" \
        || { err "cannot create the shared asset root ${SHARED_ROOT}"; exit 1; }
    if [ -n "${X86_POOL_DIR}" ]; then
        mkdir -p "${X86_POOL_DIR}" \
            || { err "cannot create the shared binpkg pool ${X86_POOL_DIR}"; exit 1; }
        sa_pool_hold "${X86_POOL_DIR}" || { err "shared binpkg pool busy (see above) — aborting."; exit 1; }
    fi
    info "$(sa_describe "${SHARED_ROOT}" "amd64" "${X86_POOL_DIR}")"
else
    SHARED_SEED_DIR="${BUILD_ROOT}"
fi
# Preserve the pre-log fds so secrets that must NOT be persisted can still be
# routed to the operator's terminal (>&3) without landing in the logs — same
# fd 3/4 idiom as the ARM builders. (Audited: LUKS_PASS is only ever written
# to a 0600 file on the installer ISO and REDACTED in --print-plan output;
# DEFAULT_USER_PASS / ROOT_PASS reach no rendered file and are never echoed.)
exec 3>&1 4>&2
exec > >(tee -a "${LOG_FILE}" "${IMAGE_LOG_FILE}") 2>&1
info "Logging to ${LOG_FILE} (session-shared) + ${IMAGE_LOG_FILE} (this image)"
# Run banner: the shared log interleaves runs (append) and a RESTART appends to
# the per-image log too — keep every chunk attributable to its run.
echo "==== ${BUILD_SUBDIR#wl-} (${BUILD_SUBDIR}) start ${BUILD_TS} brand=${BRAND} role=${ROLE} env=${ENV} ===="
info "Work dir:   ${WORK_DIR}  (products land here)"
info "Build root: ${BUILD_ROOT}  (per-arch sysroot/distfiles/pkgdir)"

# ── 2. Seed stage3 ─────────────────────────────────────────────────
banner "Fetching stage3 seed (amd64 hardened)"
# The index is PGP-signed; select the stage3 tarball line, ignoring armor/comments.
STAGE3_FILE=$(dlv_fetch_retry "${SEED_STAGE3_URL}" - -s | awk '/stage3-.*\.tar\.xz/{print $1; exit}')
STAGE3_BASENAME="$(basename "${STAGE3_FILE}")"
STAGE3_URL="https://distfiles.gentoo.org/releases/amd64/autobuilds/${STAGE3_FILE}"
# Stage3 seed: ONE per-arch cache under the shared root instead of a fresh ~250 MB
# download for every BUILD_SUBDIR. sa_seed_acquire re-runs the FULL supply-chain
# verification (dlv_verify_stage3: GPG-signed DIGESTS + SHA512/SHA256) on the file it
# hands back — cache HIT or fresh download — so a poisoned cache is caught by exactly
# the code that catches a poisoned mirror; caching must never turn "verified once" into
# "trusted forever". Fail-closed: an unverifiable seed is discarded, re-fetched ONCE,
# and a second failure aborts. Per-arch keying (directory AND basename) means the
# aarch64 seed can never be handed to this amd64 build, or vice versa.
STAGE3_PRIVATE="${BUILD_ROOT}/${STAGE3_BASENAME}"

# SUPPLY-CHAIN: verify the seed's integrity+authenticity before we trust a single
# byte of it. dlv_verify_stage3 fetches the matching .DIGESTS(.asc), GPG-verifies
# it against the pinned Gentoo release-engineering key, then checks the tarball's
# SHA512/SHA256 against the signed DIGESTS — ABORTING on any signature/checksum
# mismatch. A poisoned mirror or MITM can no longer slip a backdoored seed in.
# (Mirrors the rpi5/frite/jetson builders; the amd64 seed was the last unverified one.)
banner "Verifying stage3 seed signature + checksum"
if ! STAGE3_LOCAL="$(sa_seed_acquire "${SHARED_ROOT}" "amd64" "${STAGE3_BASENAME}" \
        "${STAGE3_URL}" "${STAGE3_PRIVATE}")"; then
    err "stage3 seed unavailable or failed verification (bad signature or checksum) — aborting."
    err "If Gentoo rotated its signing key, set DLV_GENTOO_KEY=<fingerprint>; for an"
    err "air-gapped build set DLV_OFFLINE_KEYRING=<keyfile>. Refusing unverified seed."
    exit 1
fi
info "stage3 seed verified: ${STAGE3_LOCAL}"

# ── Concurrent-build exclusion (flock) ─────────────────────────────────────────
# Two builds of the SAME role share BUILD_ROOT (wl-<role>.<arch>) when launched
# from one WORK_DIR, and — even from DIFFERENT WORK_DIRs — share the host portage
# scratch (/var/tmp[/portage]/snap-portage-${BUILD_SUBDIR}, see mount_chroot),
# because that path is keyed on BUILD_SUBDIR alone. There was NO lock anywhere:
# on 2026-07-25, session 20260725-140638-09692d (standalone-unaffiliated) started
# at 14:06 while 20260725-061608-978c99 (same role, its own WORK_DIR) was still
# mid-emerge; both chroots had the SAME scratch bind-mounted at /var/tmp/portage,
# and 09692d's build.log ends MID-COMPILE of media-gfx/inkscape-1.4.4
# ("[788/1186] ... tile.cpp" is the last line — no compiler error, no summary:
# the shared per-package workdir was cleaned out from under gcc by the other
# build's portage). The fresh-start path below is worse still: it rm -rf's the
# whole sysroot, which would delete THROUGH any still-attached bind mounts of a
# live build (host /dev via the rbind, the shared scratch).
# Fix: an exclusive NON-BLOCKING flock per BUILD_ROOT (taken here and re-checked
# at mount_chroot) plus one per scratch dir (taken in mount_chroot before the
# bind), so the second build fails FAST naming the holder instead of corrupting
# the first. Lockfiles are SIBLINGS of the guarded dirs (never inside a dir any
# cleanup deletes — deleting a held lockfile would let a third build acquire a
# fresh lock on the same path mid-deletion). fd 217/218 stay open for the life
# of the build; the kernel releases flocks on process death, so a crashed build
# can never wedge the next one.
acquire_build_lock() {
    [ -n "${_BUILD_LOCK_HELD:-}" ] && return 0
    # util-linux flock — same package as the already-hard-required losetup/mount.
    command -v flock >/dev/null \
        || { err "flock(1) not found (util-linux) — cannot guard against a concurrent build of this role"; exit 1; }
    mkdir -p "$(dirname "${BUILD_ROOT}")"
    exec 217>>"${BUILD_ROOT}.lock"
    if ! flock -n 217; then
        err "another build already holds ${BUILD_ROOT}"
        err "holder: $(cat "${BUILD_ROOT}.lock" 2>/dev/null || echo '<unreadable>')"
        err "Two concurrent builds of one role share the sysroot and the portage scratch —"
        err "that is what killed session 20260725-140638-09692d mid-compile. Wait for the"
        err "other build, or give this one its own --build-subdir."
        exit 1
    fi
    printf 'pid=%s build_ts=%s role=%s work_dir=%s started=%s\n' \
        "$$" "${BUILD_TS}" "${ROLE:-?}" "${WORK_DIR}" "$(date -u +%FT%TZ)" > "${BUILD_ROOT}.lock"
    _BUILD_LOCK_HELD=1
}

# ── 3. Extract ─────────────────────────────────────────────────────
banner "Extracting stage3 into sysroot"
acquire_build_lock
# NEVER touch a sysroot that still has mounts under it — on EITHER branch. A
# live (or crashed) build leaves /proc,/sys,/dev RBINDS, the SHARED portage
# scratch and the distfiles cache attached: rm -rf (non-resume) would delete
# straight through them, and a --resume used to STACK its own binds on top of
# them (three distfiles-ro binds were found under one sysroot on 2026-09-30,
# #659). The flock above excludes a LIVE same-BUILD_ROOT build; this catches a
# crashed one (flock died with it, mounts did not). Captured into a variable,
# never piped into `grep -q`: under this script's pipefail, grep -q exiting at the
# first match can SIGPIPE the producer on a mount-heavy host, turning the pipeline
# status non-zero — the guard silently NOT firing with mounts present. The
# listing is read from the kernel's own table and compared against the path the
# kernel uses (symlinks resolved, escapes undone: scripts/_builder-resume-lib.sh),
# so a work directory reached through a symlink, a relative --work-dir, or a name
# with a space or an umlaut is checked the same as any other, and a table that
# cannot be read stops the build instead of reading as "nothing mounted". The
# refusal prints every mount as the umount command that removes it, deepest
# first, once per stacked layer (`umount -R <sysroot>` named a directory that is
# not itself a mount point and did nothing).
if [ -d "${SYSROOT}" ]; then
    _stale_mounts="$(hmr_stale_mounts "${SYSROOT}")"
    if [ -n "${_stale_mounts}" ]; then
        hmr_stale_mount_refuse "${SYSROOT}" "${_stale_mounts}"
        exit 1
    fi
fi
if [ -f "${SYSROOT}/etc/gentoo-release" ] && ${RESUME}; then
    # A build system is only reusable when it is still ROOT'S. After a native
    # build through `make`, chown-artifacts used to hand the whole work
    # directory to the invoking user, sysroot included; a build resumed from
    # that tree finished green and wrote an image whose every directory was
    # uid 1002 (sshd, systemd-tmpfiles, snort and tor all refused to start,
    # #659). This is the FIRST thing that looks at the sysroot on the resume
    # path: no mount, emerge or write has happened yet. Restoring ownership is
    # not an option (see the lib: a stage3 ships 24 non-root entries, a built
    # image many more, and portage records no owner) — refuse, in one sentence.
    hmr_owner_gate "${SYSROOT}" || exit 1
    info "Sysroot populated and --resume — skipping extraction"
else
    # A non-resume build must start from a CLEAN sysroot. Extracting stage3 OVER a
    # populated tree leaves stale packages (e.g. extra python slots, old kubelet)
    # in var/db/pkg — a HYBRID db that breaks dep resolution (observed: 3 python
    # slots surviving + libselinux[python] conflicts). Wipe first so the extract
    # is pristine. (Warm reuse is the explicit --resume path above.)
    if [ -f "${SYSROOT}/etc/gentoo-release" ]; then
        warn "Non-resume build over a populated sysroot — wiping for a clean stage3 extract"
        rm -rf "${SYSROOT}"; mkdir -p "${SYSROOT}"
    fi
    tar -C "${SYSROOT}" --xattrs-include='*.*' -xpf "${STAGE3_LOCAL}" 2>/dev/null || \
        tar -C "${SYSROOT}" -xpf "${STAGE3_LOCAL}"
    # Record which seed this build system came from, BESIDE the sysroot (the
    # clean step and the image never see it). A later --resume restores the
    # stripped static libraries from THIS seed, not from whatever seed is
    # newest that day (binutils moved 2.46.1 -> 2.47 between two seeds a week
    # apart while glibc and gcc did not; a restore from the wrong one is the
    # silent variant of the same failure).
    hmr_seed_marker_write "${BUILD_ROOT}" "${STAGE3_LOCAL}" || true
fi

# ── Definitions the late steps share (ahead of the skippable region) ────────────
# A --from-step rerun (always --resume: the extraction block above only ran its owner
# gate and skipped) skips everything from here to the stage4 pack, so what the
# late steps (stage4, .img, live ISO, installer ISO) call or read is defined here, on
# every path: the sudoers helpers, the chroot mount helpers with the live-ISO pack
# helpers, and the names and paths below. Only definitions — nothing here touches
# the sysroot. tests/scripts/test-x86-from-step.sh checks that no late step reads a
# name only the skipped region sets.
build_sudoers_strip() {
    [ -n "${SYSROOT:-}" ] && [ -d "${SYSROOT}/etc" ] || return 0
    [ "$(cd "${SYSROOT}" && pwd -P)" != / ] || return 0
    rm -f "${SYSROOT}/etc/sudoers.d/build-notty"
    # Revert main sudoers: restore requiretty and remove the includedir line we added
    if [[ -f "${SYSROOT}/etc/sudoers" ]]; then
        sed -i 's/^Defaults !requiretty/Defaults requiretty/' "${SYSROOT}/etc/sudoers"
        sed -i '/^#includedir \/etc\/sudoers.d # build-added$/d' "${SYSROOT}/etc/sudoers"
    fi
}
build_sudoers_gate() {
    local f rc=0
    [ -n "${SYSROOT:-}" ] && [ -d "${SYSROOT}/etc" ] \
        || { err "build-only sudoers gate: no sysroot at '${SYSROOT:-}' to check"; return 1; }
    if [ -e "${SYSROOT}/etc/sudoers.d/build-notty" ] || [ -L "${SYSROOT}/etc/sudoers.d/build-notty" ]; then
        err "build-only sudoers gate: /etc/sudoers.d/build-notty is still in the sysroot"
        rc=1
    fi
    # Any non-comment line naming portage (user or %group, alone or in a list) that
    # carries NOPASSWD, in the main file or any drop-in, whatever the drop-in is called.
    for f in "${SYSROOT}/etc/sudoers" "${SYSROOT}"/etc/sudoers.d/*; do
        [ -f "${f}" ] || continue
        if awk '/^[[:space:]]*#/ {next}
                /NOPASSWD/ && /(^|[^[:alnum:]_.-])portage([^[:alnum:]_.-]|$)/ {hit=1}
                END {exit !hit}' "${f}"; then
            err "build-only sudoers gate: ${f#"${SYSROOT}"} grants the portage user NOPASSWD sudo"
            rc=1
        fi
    done
    if [ -f "${SYSROOT}/etc/sudoers" ] \
       && grep -a -x -F '#includedir /etc/sudoers.d # build-added' "${SYSROOT}/etc/sudoers" >/dev/null 2>&1; then
        err "build-only sudoers gate: /etc/sudoers still carries the build-added includedir line"
        rc=1
    fi
    return "${rc}"
}

mount_chroot() {
    # Exclusive-build guard FIRST (idempotent — see the flock rationale at the
    # Extract phase): a --resume run reaches here without passing the fresh-start
    # wipe, so this is the last stop before two builds could share one chroot.
    acquire_build_lock
    mount -t proc none "${SYSROOT}/proc"
    mount --rbind /sys  "${SYSROOT}/sys";  mount --make-rslave "${SYSROOT}/sys"
    mount --rbind /dev  "${SYSROOT}/dev";  mount --make-rslave "${SYSROOT}/dev"
    mount --rbind /run  "${SYSROOT}/run";  mount --make-rslave "${SYSROOT}/run"
    # Reuse the host's portage tree if present (much faster than webrsync)
    if [ -d /var/db/repos/gentoo ]; then
        mkdir -p "${SYSROOT}/var/db/repos/gentoo"
        mount --bind /var/db/repos/gentoo "${SYSROOT}/var/db/repos/gentoo"
        HOST_REPO_MOUNTED=true
    else
        HOST_REPO_MOUNTED=false
    fi
    # Shared binpkg pool (issue #46): bind the per-arch pool over the chroot's
    # PKGDIR (/var/cache/binpkgs, make.conf.tmpl) so every amd64 role reads and
    # writes ONE pool instead of a discarded per-wl-<id> one — the wave-1 fix for
    # 0% x86 binpkg reuse. Same pattern as the repo/distfiles binds above: mounted
    # here, detached in umount_chroot, and the Phase-8 clean re-verifies the
    # detach with mountpoint -q before touching anything under the path (an rm -rf
    # through a live bind would empty the FLEET's pool). The pool was fingerprint-
    # guarded (sa_pool_guard) before this point; a mismatched pool never mounts.
    # NOTE: no fail-soft fallback — under `set -e` a failed bind aborts the build,
    # exactly like the repo bind (an unguarded silent fallback pool would be worse).
    if [ -n "${X86_POOL_DIR}" ] && [ -d "${X86_POOL_DIR}" ]; then
        mkdir -p "${SYSROOT}/var/cache/binpkgs"
        mount --bind "${X86_POOL_DIR}" "${SYSROOT}/var/cache/binpkgs"
        X86_POOL_MOUNTED=true
        info "Binpkg pool: shared ${X86_POOL_DIR} -> /var/cache/binpkgs (--usepkg reuse across all amd64 roles; --binpkg-respect-use=y prunes USE mismatches per-package)"
    else
        X86_POOL_MOUNTED=false
    fi
    # Package build scratch on a NON-eCryptfs filesystem. The work dir often lives
    # on eCryptfs (/home/.Private), whose ~143-char filename limit makes Go builds
    # (kubelet/runc/cni-plugins/containerd — long vendored/cache paths) die with
    # "File name too long". Bind the chroot's /var/tmp/portage onto a host xfs dir
    # so package builds dodge the limit; INSTALLED files (short names) still land in
    # the eCryptfs sysroot fine. Only kicks in when the sysroot is actually eCryptfs.
    PORTAGE_SCRATCH_MOUNTED=false
    if df -T "${SYSROOT}" 2>/dev/null | awk 'NR==2{exit($2=="ecryptfs"?0:1)}'; then
        # Prefer the dedicated /var/tmp/portage partition (its own large xfs) when
        # present — /var/tmp itself may be on a small root fs. Falls back to /var/tmp.
        local scratchbase=/var/tmp
        mountpoint -q /var/tmp/portage 2>/dev/null && scratchbase=/var/tmp/portage
        local scratch="${scratchbase}/snap-portage-${BUILD_SUBDIR}"
        # The scratch path is keyed on BUILD_SUBDIR ALONE, so same-role builds
        # from DIFFERENT WORK_DIRs (each holding its own BUILD_ROOT lock) still
        # collide right here — the 20260725-140638-09692d kill (see the flock
        # rationale at the Extract phase). Sibling lockfile, non-blocking, held
        # on fd 218 for the life of the build.
        if [ -z "${_SCRATCH_LOCK_HELD:-}" ]; then
            exec 218>>"${scratch}.lock"
            if ! flock -n 218; then
                err "portage build scratch ${scratch} is held by another build:"
                err "holder: $(cat "${scratch}.lock" 2>/dev/null || echo '<unreadable>')"
                err "(same --build-subdir from another work dir — both chroots would bind THIS"
                err "dir at /var/tmp/portage and portage's own per-package clean would delete"
                err "the other build's in-flight compile tree). Refusing to share it."
                exit 1
            fi
            printf 'pid=%s build_ts=%s role=%s work_dir=%s started=%s\n' \
                "$$" "${BUILD_TS}" "${ROLE:-?}" "${WORK_DIR}" "$(date -u +%FT%TZ)" > "${scratch}.lock"
            _SCRATCH_LOCK_HELD=1
        fi
        local availg; availg=$(df -BG --output=avail "${scratchbase}" 2>/dev/null | tail -1 | tr -dc '0-9')
        [ "${availg:-99}" -lt 15 ] && warn "only ${availg}G free on ${scratchbase} (xfs) for build scratch; a large parallel build may fill it (EMERGE_JOBS is held low to bound this)."
        mkdir -p "${scratch}" "${SYSROOT}/var/tmp/portage"
        mount --bind "${scratch}" "${SYSROOT}/var/tmp/portage" && PORTAGE_SCRATCH_MOUNTED=true
        info "Build scratch -> non-eCryptfs xfs ${scratch} (eCryptfs 143-char filename-limit workaround)"
    fi
    # Reuse a Gentoo distfiles cache from a mounted drive (skip re-downloads / build
    # offline). Search --distdir, then the top level of any /media/* drive, then the
    # mounted portage scratch. Exposed READ-ONLY via PORTAGE_RO_DISTDIRS so a cache on
    # a read-only USB still works (new sources still download into the normal DISTDIR).
    DISTFILES_MOUNTED=false
    local dd=""
    if [ -n "${DISTDIR_SRC}" ] && [ -d "${DISTDIR_SRC}" ]; then
        dd="${DISTDIR_SRC}"
    elif [ -n "${SHARED_DISTDIR}" ] && [ -d "${SHARED_DISTDIR}" ]; then
        # The fleet-wide distfiles the CROSS builders write (arch-independent source
        # tarballs — no ABI risk). Exposed READ-ONLY via the same bind + PORTAGE_RO_DISTDIRS
        # path an explicit --distdir takes; x86's own new fetches still land in its private
        # chroot DISTDIR, so this build never writes the shared cache.
        dd="${SHARED_DISTDIR}"
    else
        for cand in /media/distfiles /media/*/distfiles /media/*/portage/distfiles \
                    /var/tmp/portage/distfiles; do
            [ -d "${cand}" ] && { dd="${cand}"; break; }
        done
    fi
    if [ -n "${dd}" ]; then
        mkdir -p "${SYSROOT}/var/cache/distfiles-ro"
        if mount --bind "${dd}" "${SYSROOT}/var/cache/distfiles-ro"; then
            DISTFILES_MOUNTED=true
            grep -q 'PORTAGE_RO_DISTDIRS' "${SYSROOT}/etc/portage/make.conf" 2>/dev/null \
                || echo 'PORTAGE_RO_DISTDIRS="/var/cache/distfiles-ro"' >> "${SYSROOT}/etc/portage/make.conf"
            info "Distfiles: reusing cache ${dd} via PORTAGE_RO_DISTDIRS (read-only; no re-downloads)"
        fi
    fi
    # Refresh the Gentoo tree INSIDE the chroot before any package of this image is emerged
    # (pretend, @world, payload, kernel all run after this): the tree bind-mounted above is the
    # builder container's, frozen when its image was built. Once per run; never fatal; skipped
    # outside a disposable builder root (scripts/sync-portage-tree.sh, HUGMESH_PORTAGE_SYNC=0).
    pcs_sync_portage_tree "${SYSROOT}"
}
# ── Live-ISO root pack helpers ───────────────────────────────────────────────
# The live ISO's rootfs is this sysroot squashed. Two properties of that pack decide
# whether the live boot survives `dracut: Switching root`. Both were wrong in every
# live ISO this builder ever shipped (the exclude list dates from the first commit),
# and the 2026-10-23 standalone-thick live ISO showed exactly the operator's symptom
# — "not booting past the root filesystem mounting": root mounted, root switched,
# then silence:
#
# 1. The kernel-filesystem MOUNT POINTS must exist in the squashfs. The pack passed
#    `mksquashfs -e proc sys dev run`, and -e drops the DIRECTORY, not just its
#    contents (the stage4 tar spells the same intent `--exclude=./proc/*`, which keeps
#    the directory — which is why the .img had all four and the live root had none).
#    util-linux switch_root then cannot `mount --move` /dev /proc /sys /run into the
#    new root, force-unmounts them instead, and PID 1 starts with no console, no
#    /proc and no /sys: sysvinit prints "Mount failed for selinuxfs on
#    /sys/fs/selinux: No such file or directory", OpenRC's init-early.sh is the last
#    process the kernel ever logs, and nothing is printed again. Proven in QEMU on the
#    shipped ISO: `mkdir /sysroot/{dev,proc,sys,run}` from a rd.break=pre-pivot shell
#    and the very same squashfs boots on to agetty.
# 2. /etc/fstab must be the LIVE one. The sysroot's fstab is the installed image's
#    (PARTUUID=__ROOT_PARTUUID__ for / and __ESP_PARTUUID__ for /boot/efi; build_img
#    substitutes the real PARTUUIDs into ITS extracted copy, the sysroot keeps the
#    tokens). On a live boot neither device exists: OpenRC's fsck says "Filesystems
#    couldn't be fixed", then "rc: Aborting!", and the boot runlevel never completes.
#    mksquashfs cannot override a file that exists in the source (a -p pseudo file
#    loses to the source file, and -e of that path discards the pseudo file too), so
#    the sysroot's fstab is SWAPPED for a tmpfs-only one for the duration of the pack
#    and restored immediately after. The pack block arms its OWN `trap
#    live_fstab_restore EXIT` for the window in between (the umount_chroot EXIT trap
#    is already disarmed by then: `umount_chroot; trap - EXIT` runs before the live
#    pack), so an `exit 1` or a signal mid-pack still puts the installed image's
#    fstab back and leaves no fstab.img-tokens behind. A leftover would not reach an
#    artifact — the specs fstab is re-copied into the sysroot on every run before
#    the stage4 tar — but a sysroot that lies about its own fstab is not left lying.
#
# live_root_gate() is the fail-closed check of both on the packed squashfs, and
# tests/scripts/test-x86-live-root-pack.sh executes these helpers and the pack block.
LIVE_ROOT_MOUNTPOINTS="proc sys dev run"
LIVE_FSTAB_SAVED=""
LIVE_SQUASH_EXCL=()

# live_squash_excludes <mksquashfs|tar> — fills LIVE_SQUASH_EXCL with the exclude
# ARGUMENTS for the live pack. Both spellings keep the mount-point directory and drop
# its contents; the dotfile pattern is explicit because mksquashfs's `*` does not
# match a leading dot (the sysroot's /dev carries static nodes, /run may carry
# dotfiles). An array, not a word-split string: `proc/*` must reach mksquashfs
# unexpanded whatever the cwd holds.
#
# usr/src is dropped WHOLE, as the stage4 tar has always done (--exclude=./usr/src): the
# sysroot keeps the BUILT kernel tree for kernel reconfiguration, and that tree holds
# certs/signing_key.pem — the module-signing PRIVATE key. Until 2026-11-11 every live ISO
# shipped it (proven on a real pki live.iso), so anyone holding the ISO could sign a
# module the .img/stage4/installed kernels of that build accept under lockdown=integrity.
# live_root_gate refuses a squashfs that still carries one.
live_squash_excludes() {
    local mode="$1" m
    LIVE_SQUASH_EXCL=()
    case "${mode}" in
        mksquashfs)
            for m in ${LIVE_ROOT_MOUNTPOINTS}; do LIVE_SQUASH_EXCL+=("${m}/*" "${m}/.*"); done
            LIVE_SQUASH_EXCL+=(var/cache/distfiles "home/${DEFAULT_USER}" usr/src) ;;
        tar)
            for m in ${LIVE_ROOT_MOUNTPOINTS}; do LIVE_SQUASH_EXCL+=("--exclude=./${m}/*"); done
            LIVE_SQUASH_EXCL+=(--exclude=./var/cache/distfiles "--exclude=./home/${DEFAULT_USER}" --exclude=./usr/src) ;;
        *) err "live_squash_excludes: unknown mode '${mode}' (mksquashfs|tar)"; return 1 ;;
    esac
}

# live_fstab_swap_in — replace ${SYSROOT}/etc/fstab with the live one (every
# disk-addressed line dropped, the tmpfs hardening lines kept), keeping the original
# OUTSIDE the sysroot so the saved copy cannot ride into the squashfs itself.
live_fstab_swap_in() {
    local f="${SYSROOT}/etc/fstab"
    [ -f "${f}" ] || { err "live pack: ${f} is missing — no fstab to derive the live one from"; return 1; }
    [ -z "${LIVE_FSTAB_SAVED}" ] || { err "live pack: fstab already swapped (${LIVE_FSTAB_SAVED}) — restore first"; return 1; }
    local saved="${BUILD_ROOT}/fstab.img-tokens"
    cp -a "${f}" "${saved}" || return 1
    LIVE_FSTAB_SAVED="${saved}"
    {
        printf '# /etc/fstab — LIVE ISO root (tmpfs overlay over the squashfs).\n'
        printf '# The installed image'"'"'s PARTUUID lines for / and /boot/efi are omitted on purpose:\n'
        printf '# a live boot has no such disk, and OpenRC fsck/localmount would abort the boot\n'
        printf '# runlevel on them. The installer writes the real fstab onto the target disk.\n'
        awk '$1 !~ /^(PARTUUID|UUID|LABEL|PARTLABEL)=|^\/dev\//' "${saved}"
    } > "${f}"
}

# live_fstab_restore — put the installed image's fstab back. Idempotent; called
# right after the pack and from the EXIT trap.
live_fstab_restore() {
    [ -n "${LIVE_FSTAB_SAVED:-}" ] && [ -f "${LIVE_FSTAB_SAVED}" ] || return 0
    mv -f "${LIVE_FSTAB_SAVED}" "${SYSROOT}/etc/fstab" && LIVE_FSTAB_SAVED=""
}

# live_root_gate <squashfs.img> — refuse to ship a live rootfs that cannot be booted:
# every mount point in LIVE_ROOT_MOUNTPOINTS must be a top-level directory of the
# squashfs, and /etc/fstab must not address a disk. Reads the packed image, not the
# argv that produced it. unsquashfs (squashfs-tools) first, rdsquashfs
# (squashfs-tools-ng, the tar2sqfs fallback's sibling) second; with neither the gate
# cannot look and says so — it does not pretend to have checked.
live_root_gate() {
    local sq="$1" top="" fstab="" m
    [ -s "${sq}" ] || { err "live-root gate: ${sq} is missing or empty"; return 1; }
    if command -v unsquashfs >/dev/null; then
        top="$(unsquashfs -ls -max-depth 1 -d '' "${sq}" 2>/dev/null | grep -E '^/[^/]+$')" \
            || top="$(unsquashfs -ls -d '' "${sq}" 2>/dev/null | grep -E '^/[^/]+$')"
        fstab="$(unsquashfs -cat "${sq}" etc/fstab 2>/dev/null)" \
            || { err "live-root gate: ${sq} has no /etc/fstab"; return 1; }
    elif command -v rdsquashfs >/dev/null; then
        top="$(rdsquashfs -l / "${sq}" 2>/dev/null | sed -E 's#.*[[:space:]/]##; s#^#/#')"
        fstab="$(rdsquashfs -c /etc/fstab "${sq}" 2>/dev/null)" \
            || { err "live-root gate: ${sq} has no /etc/fstab"; return 1; }
    else
        err "live-root gate: neither unsquashfs nor rdsquashfs on this host — cannot verify that ${sq} carries /proc /sys /dev /run, a live /etc/fstab and no module-signing key; refusing to ship it unchecked"
        return 1
    fi
    for m in ${LIVE_ROOT_MOUNTPOINTS}; do
        grep -qx "/${m}" <<<"${top}" || {
            err "live-root gate: ${sq} has no /${m} directory — switch_root cannot move the kernel filesystems into the live root and the boot dies right after 'Switching root' (exclude '${m}/*', never '${m}')"
            return 1
        }
    done
    # KEY-LEAK GATE: the module-signing PRIVATE key must never ride into a live root
    # (see live_squash_excludes). Reads the packed image's full listing, captured first
    # and then searched — never `listing | grep -q` under pipefail, where grep's early
    # exit SIGPIPEs the lister and a FOUND key would read as a clean pass.
    local _all="" _leak=""
    if command -v unsquashfs >/dev/null; then
        _all="$(unsquashfs -ls -d '' "${sq}" 2>/dev/null)" || _all=""
    else
        _all="$(rdsquashfs -d "${sq}" 2>/dev/null)" || _all=""     # gensquashfs-style: "file usr/src/... 0644 0 0"
    fi
    [ -n "${_all}" ] || { err "live-root gate: cannot list ${sq} — refusing to ship a live root nobody checked for the module-signing key"; return 1; }
    # unsquashfs prints "/usr/src/...", rdsquashfs "file usr/src/..." (no leading slash):
    # the certs/ alternative accepts either, or a renamed key would pass the rdsquashfs arm.
    _leak="$(grep -E 'signing_key\.pem([[:space:]]|$)|(^|[[:space:]/])usr/src/linux[^/[:space:]]*/certs/' <<<"${_all}" | head -3)" || true
    # The name alternative takes any signing_key*.pem* (a signing_key.pem.bak copy is the
    # same key), and the basename of a non-default CONFIG_MODULE_SIG_KEY (file paths
    # only; a pkcs11: URI names no file) read from the sysroot's kernel config.
    local _re='(^|[[:space:]/])signing_key[^/[:space:]]*\.pem[^/[:space:]]*([[:space:]]|$)|(^|[[:space:]/])usr/src/linux[^/[:space:]]*/certs/'
    local _sk="" _ske=""
    # (tr strips the value's quotes: \042 is '"', spelled so the line holds no bare one)
    _sk="$(sed -n 's/^CONFIG_MODULE_SIG_KEY=//p' "${SYSROOT:-/nonexistent}/usr/src/linux/.config" 2>/dev/null | tr -d '\042')" || _sk=""
    if [ -n "${_sk}" ] && [ "${_sk#*:}" = "${_sk}" ]; then
        _ske="$(sed 's/[][\.*^$+?(){}|/]/\\&/g' <<<"${_sk##*/}")"
        _re+="|(^|[[:space:]/])${_ske}([[:space:]]|$)"
    fi
    _leak="$(grep -E -e "${_re}" <<<"${_all}" | head -3)" || true
    if [ -n "${_leak}" ]; then
        err "live-root gate: ${sq} carries the kernel module-signing PRIVATE key:"
        err "  ${_leak//$'\n'/$'\n'  }"
        err "anyone holding this ISO could sign a module every kernel of this build accepts —"
        err "usr/src must be excluded from the live pack (live_squash_excludes)."
        return 1
    fi
    if printf '%s\n' "${fstab}" | awk '$1 ~ /^(PARTUUID|UUID|LABEL|PARTLABEL)=|^\/dev\// {found=1} END {exit !found}'; then
        err "live-root gate: ${sq}'s /etc/fstab still addresses a disk (PARTUUID/UUID/LABEL//dev line) — OpenRC fsck/localmount would abort the live boot runlevel; the pack must run between live_fstab_swap_in and live_fstab_restore"
        return 1
    fi
    info "Live-root gate: /${LIVE_ROOT_MOUNTPOINTS// / /} present and /etc/fstab is the live one"
}

# live_label_gate <squashfs.img> — refuse to ship a live root without SELinux labels
# (#503). Reads the PACKED image: a full unsquashfs into a scratch dir (13 s for the
# 1.9 GB backend squashfs), then slx_label_gate's exact-type probes and its >= 99%
# census. Unlike live_root_gate this has NO "cannot look, return 0" branch: with
# neither unsquashfs nor rdsquashfs on the host it FAILS — an unverified label set is the exact state that
# shipped every live ISO before this gate existed (1,124 labelled of 159,376).
live_label_gate() {
    local sq="$1" tmp rc=0
    [ -s "${sq}" ] || { err "live-label gate: ${sq} is missing or empty"; return 1; }
    # unsquashfs (squashfs-tools) restores xattrs by default; rdsquashfs
    # (squashfs-tools-ng, the only one on a host that packs with tar2sqfs) needs -X,
    # or every label is dropped and the census below fails the image, never passes it.
    local unpack
    if command -v unsquashfs >/dev/null; then
        unpack=(unsquashfs -no-progress -f -d)
    elif command -v rdsquashfs >/dev/null; then
        unpack=(rdsquashfs -q -X -u / -p)
    else
        err "live-label gate: neither unsquashfs nor rdsquashfs on this host — cannot read ${sq}'s labels, refusing to ship it unverified"; return 1
    fi
    tmp="$(mktemp -d "${BUILD_ROOT}/live-label-gate.XXXXXX")" || return 1
    if ! "${unpack[@]}" "${tmp}" "${sq}" >/dev/null; then
        err "live-label gate: ${unpack[0]} could not extract ${sq}"; rm -rf "${tmp}"; return 1
    fi
    # rdsquashfs -u / labels everything below the unpack dir but not the dir itself,
    # so the image root's label is copied across (unsquashfs -f sets it already).
    if [ "${unpack[0]}" = rdsquashfs ]; then
        local rootlab
        rootlab="$(rdsquashfs -x / "${sq}" 2>/dev/null | sed -n 's/^security\.selinux=//p' | head -1)" || rootlab=""
        [ -z "${rootlab}" ] || setfattr -h -n security.selinux -v "${rootlab}" "${tmp}" 2>/dev/null || true
    fi
    slx_label_gate "${tmp}" squashfs "${SLX_PROBE_TABLE}" --census || rc=1
    rm -rf "${tmp}"
    return "${rc}"
}
umount_chroot() {
    # Detach exactly what mount_chroot attached in THIS run — each flag below is
    # set by the matching mount above — and nothing else: a mount somebody else
    # made under the sysroot is theirs, and the stale-mount refusal at the
    # Extract phase names it before the next build. The distfiles-ro bind was
    # MISSING from this list until #659: every build (failed or successful)
    # left one behind per mount_chroot call, stacked on the previous run's.
    # Each flag is reset after its umount so a second mount_chroot/umount_chroot
    # pair (the live-ISO dracut step) starts from a clean slate. hmr_umount_own
    # peels ONE layer (ours) whatever the mount table says (the umount never
    # waits for a count, so a path spelled differently from the kernel's — a
    # symlink, a space, an umlaut, a relative --work-dir — is unmounted like any
    # other), then counts layers before and after and warns when the count did
    # not go down (`umount -l ... || true` alone is silent).
    if ${DISTFILES_MOUNTED:-false}; then
        hmr_umount_own "${SYSROOT}/var/cache/distfiles-ro" || true; DISTFILES_MOUNTED=false
    fi
    if ${PORTAGE_SCRATCH_MOUNTED:-false}; then
        hmr_umount_own "${SYSROOT}/var/tmp/portage" || true; PORTAGE_SCRATCH_MOUNTED=false
    fi
    if ${HOST_REPO_MOUNTED:-false}; then
        hmr_umount_own "${SYSROOT}/var/db/repos/gentoo" || true; HOST_REPO_MOUNTED=false
    fi
    if ${X86_POOL_MOUNTED:-false}; then
        hmr_umount_own "${SYSROOT}/var/cache/binpkgs" || true; X86_POOL_MOUNTED=false
    fi
    for m in run dev sys proc; do umount -lR "${SYSROOT}/$m" 2>/dev/null || true; done
}

if ${UNAFFILIATED}; then
    HOME_CONF_DIR="/etc/gentoo"; HOME_SETUP_NAME="home-setup"
else
    HOME_CONF_DIR="/etc/hugmesh"; HOME_SETUP_NAME="hugmesh-home-setup"
fi
BRAND_GRUB_BG_STAGED=""
BRAND_GRUB_THEME_STAGED=""
# ── Neutral naming for the UNAFFILIATED image (operator decision 2026-08-26) ──
# --theme/--wallpaper/--accent-color/... are ALLOWED on an unaffiliated build now
# (see the UNAFFILIATED fold's contract note above), so this lane is the one that
# has to keep the promise the fold makes: a look, but no HugMesh-NAMED artefact.
# Same shape as HOME_CONF_DIR/HOME_SETUP_NAME (home provisioning) and
# CALAMARES_BRIDGE/AUTOSTART_NAME (graphical installer) further up — one pair of
# variables per name, chosen by ${UNAFFILIATED}, so the BRANDED path keeps every
# byte of its existing layout (/etc/hugmesh, /usr/sbin/hugmesh-branding,
# /boot/grub/hugmesh-background.png, /boot/grub/themes/hugmesh) untouched.
# These are declared HERE, unconditionally at top level, and not inside the
# branding-flags `if` below, because the live-ISO packer (grub.cfg generation, far
# below) reads BRAND_GRUB_BG_NAME/BRAND_GRUB_THEME_NAME on every build — including
# builds that passed no branding flag at all, where the `if` never runs (set -u).
if ${UNAFFILIATED}; then
    BRAND_CONF_DIR="/etc/gentoo"                     # was /etc/hugmesh
    BRANDING_APPLIER_NAME="branding"                 # was hugmesh-branding
    BRAND_SHARE_REAL="/usr/share/gentoo/branding"    # was /usr/share/hugmesh/branding
    BRAND_GRUB_BG_NAME="gentoo-background.png"       # was hugmesh-background.png
    BRAND_GRUB_THEME_NAME="gentoo"                   # was themes/hugmesh
    BRAND_COLORSCHEME_FILE="Gentoo.colors"           # was HugMesh.colors
    BRAND_WALLPAPER_PKG="Gentoo"                     # was wallpapers/HugMesh
    # env-var PREFIX the applier reads for its build-time staging contract
    # (HUGMESH_BRANDING_ROOT / _BUILD). Renamed with everything else, because the
    # staged copy is rewritten to read the neutral spelling — a plain-Gentoo image
    # must not ship a /usr/sbin/branding that greps for a HUGMESH_* env var.
    BRAND_ENV_PREFIX="BRANDING"
else
    BRAND_CONF_DIR="/etc/hugmesh"
    BRANDING_APPLIER_NAME="hugmesh-branding"
    BRAND_SHARE_REAL="/usr/share/hugmesh/branding"
    BRAND_GRUB_BG_NAME="hugmesh-background.png"
    BRAND_GRUB_THEME_NAME="hugmesh"
    BRAND_COLORSCHEME_FILE="HugMesh.colors"
    BRAND_WALLPAPER_PKG="HugMesh"
    BRAND_ENV_PREFIX="HUGMESH_BRANDING"
fi
# branding_requested — any branding flag given (the desktop branding bake runs on it).
branding_requested() {
    [ -n "${BRANDING_THEME}" ] || [ -n "${BRANDING_DIR}" ] \
        || [ -n "${BRAND_WALLPAPER}" ] || [ -n "${BRAND_GRUB_BG}" ] \
        || [ -n "${BRAND_GRUB_THEME}" ] || [ -n "${BRAND_LOGIN_BG}" ] || [ -n "${BRAND_LOGO}" ] \
        || [ -n "${BRAND_ACCENT}" ] || [ -n "${BRAND_COLOR_SCHEME}" ] \
        || ${BRAND_LOCKED}
}
# brand_grub_staged_scan — hand the baked GRUB background + theme to the live-ISO builder.
brand_grub_staged_scan() {
    [ -f "${SYSROOT}/boot/grub/${BRAND_GRUB_BG_NAME}" ] && BRAND_GRUB_BG_STAGED="${SYSROOT}/boot/grub/${BRAND_GRUB_BG_NAME}"
    [ -f "${SYSROOT}/boot/grub/themes/${BRAND_GRUB_THEME_NAME}/theme.txt" ] && BRAND_GRUB_THEME_STAGED="${SYSROOT}/boot/grub/themes/${BRAND_GRUB_THEME_NAME}"
    return 0
}
KRC_DIR="${BUILD_ROOT}/kernel"
SBDIR="${WORK_DIR}/secureboot"
SBKEY="${SBDIR}/sb.key"; SBCRT="${SBDIR}/sb.crt"; SBCER="${SBDIR}/sb.cer"
SLX_PROBE_TABLE="${BUILD_ROOT}/selinux-label-probes.tsv"
# late_step_runs <step> — does this run perform <step>? (every step without --from-step)
late_step_runs() {
    [ -z "${FROM_STEP}" ] && return 0
    local s on=false
    for s in "${X86_LATE_STEPS[@]}"; do
        [ "${s}" = "${FROM_STEP}" ] && on=true
        [ "${s}" = "$1" ] && { ${on}; return; }
    done
    return 1
}
late_step_done() { printf 'done=%s\n' "$1" >> "${LATE_STATE}"; }
# late_entry_kept_check — every step this rerun KEEPS must have finished in the earlier
# run: its done=<step> line in the record, or (a build from before the record) its
# artifact. The stage4 is also read whole (xz -t): the installer ISO copies it. A kept
# step that never finished would otherwise end a green rerun with that artifact missing.
late_entry_kept_check() {
    local st base="${WORK_DIR}/${BRAND}-x86-amd64-${ROLE_TAG}-${ENV}-${BUILD_TS}" rec=false missing="" have
    # a record a FULL run wrote is the evidence; one a rerun of an older build started
    # (LEGACY=1) holds only what that rerun finished, so there an artifact counts too
    if [ -s "${LATE_STATE}" ] && ! grep -qx 'LEGACY=1' "${LATE_STATE}"; then rec=true; fi
    for st in "${X86_LATE_STEPS[@]}"; do
        late_step_runs "${st}" && break
        case "${st}" in
            image-raw)  ${BUILD_IMG} || continue ;;
            image-live) ${LIVE_ISO} || continue ;;
        esac
        have=false
        grep -qx "done=${st}" "${LATE_STATE}" 2>/dev/null && have=true
        if ! ${rec} && ! ${have}; then
            case "${st}" in
                package-stage4) [ -s "${base}.stage4.tar.xz" ] && have=true ;;
                image-raw)      { [ -s "${base}.img.xz" ] || [ -s "${base}.img" ]; } && have=true ;;
                image-live)     [ -s "${base}.live.iso" ] && have=true ;;
            esac
        fi
        ${have} || missing="${missing} ${st}"
    done
    if [ -n "${missing}" ]; then
        err "--from-step ${FROM_STEP}: the earlier run ${BUILD_TS} never finished:${missing} — rerun from the first of those"
        return 1
    fi
    if ! late_step_runs package-stage4; then
        info "Checking the kept stage4 reads whole (xz -t)..."
        xz -t "${base}.stage4.tar.xz" \
            || { err "--from-step ${FROM_STEP}: the kept stage4 ${base}.stage4.tar.xz is damaged — rerun from package-stage4"; return 1; }
    fi
    return 0
}
# late_kept <path>... — the first earlier artifact that exists, or "(not built)".
late_kept() { local f; for f in "$@"; do [ -s "${f}" ] && { printf '%s' "${f}"; return 0; }; done; printf '(not built)'; }

if [ -n "${FROM_STEP}" ]; then
    banner "Rerunning from step ${FROM_STEP} (build ${BUILD_TS}: the steps before it are kept, not repeated)"
    [ -f "${SYSROOT}/etc/gentoo-release" ] \
        || { err "--from-step ${FROM_STEP}: no build system at ${SYSROOT} to continue"; exit 1; }
    [ -s "${SLX_PROBE_TABLE}" ] \
        || { err "--from-step ${FROM_STEP}: ${SLX_PROBE_TABLE} is missing — the earlier run never labelled the sysroot"; exit 1; }
    SLX_TYPE="$(slx_policy_type "${SYSROOT}")"
    if ${ROLE_CLIENT} && branding_requested; then brand_grub_staged_scan; fi
    KCACHE_HIT="$(late_state_get KCACHE_HIT)"
    case "${KCACHE_HIT}" in true|false) ;; *) KCACHE_HIT=false ;; esac
    late_entry_kept_check || exit 1
    # The live step is not read-only: its dracut chroot writes boot/initramfs-live.img
    # into the sysroot (and relabels it). A full run packs the stage4 and the .img
    # BEFORE that, so a rerun that repacks them must not carry it either.
    if late_step_runs package-stage4 || late_step_runs image-raw; then
        if [ -e "${SYSROOT}/boot/initramfs-live.img" ]; then
            rm -f "${SYSROOT}/boot/initramfs-live.img"
            info "Removed the earlier live step's boot/initramfs-live.img (the stage4 and .img never carry it)"
        fi
    fi
    if [ ! -s "${LATE_STATE}" ]; then
        # A build from before the record existed: start one, so the steps run now are
        # recorded (LEGACY=1: the earlier run's steps are not in it).
        printf 'BUILD_TS=%s\nKCACHE_HIT=%s\nLEGACY=1\n' "${BUILD_TS}" "${KCACHE_HIT}" > "${LATE_STATE}"
    fi
else
    rm -f "${LATE_STATE}"
fi

# ── The skippable region: every step that changes the sysroot ─────────────────
# (a --from-step rerun goes straight to the stage4 pack below)
if [ -z "${FROM_STEP}" ]; then

# ── Build-only sudoers grant: removed on EVERY path, verified before packing ──
# The block below gives the portage build user `NOPASSWD: ALL` inside the sysroot so
# pkg_postinst can sudo without a tty. In an image that grant makes anything running
# as portage (an on-device emerge, an ebuild phase on a CACHED image) root. Until
# 2026-11-11 its removal sat inside `if ! ${SKIP_CLEAN}`, so every image built with
# --skip-clean shipped it, and a build that failed left it in the sysroot.
#   build_sudoers_strip  removes it: from the EXIT trap armed just before the write
#                        (and from the chroot phase's trap, which replaces that one),
#                        and inline at the top of the Clean phase, OUTSIDE the
#                        --skip-clean block. Idempotent; a no-op without a sysroot.
#   build_sudoers_gate   fails closed when the sysroot still carries it (the drop-in,
#                        any portage NOPASSWD line, the build-added includedir).
#                        Called before the stage4 tar and before the live-ISO
#                        squash; the .img, fs.tar and installer ISO are built from
#                        the stage4.
# tests/scripts/test-x86-build-sudoers-strip.sh executes all of it.

# Portage pkg_postinst calls sudo internally (as the portage build user); stage3
# sudoers has requiretty which breaks non-interactive builds. Patch the main
# sudoers file directly (sudoers.d may not be included by the stage3 default)
# and grant the portage user NOPASSWD. These patches are inside the build sysroot
# only and are never shipped: build_sudoers_strip (above) removes them on every
# path, --skip-clean included, and build_sudoers_gate refuses to pack them.
# The trap goes up BEFORE the write, so a build that dies anywhere from here to the
# chroot phase (whose own trap also strips) leaves no grant behind.
trap 'build_sudoers_strip || true' EXIT
if [[ -f "${SYSROOT}/etc/sudoers" ]]; then
    sed -i 's/^Defaults\s\+requiretty/Defaults !requiretty/' "${SYSROOT}/etc/sudoers"
    # Ensure sudoers.d drop-ins are loaded (stage3 may omit this)
    grep -q '#includedir /etc/sudoers.d' "${SYSROOT}/etc/sudoers" || \
        printf '\n#includedir /etc/sudoers.d # build-added\n' >> "${SYSROOT}/etc/sudoers"
fi
mkdir -p "${SYSROOT}/etc/sudoers.d"
# Allow portage build user to sudo without password or tty
printf 'Defaults !requiretty\nportage ALL=(ALL) NOPASSWD: ALL\n' \
    > "${SYSROOT}/etc/sudoers.d/build-notty"
chmod 440 "${SYSROOT}/etc/sudoers.d/build-notty"

# ── 4. Install spec files ──────────────────────────────────────────
banner "Installing spec files into sysroot (hardened profile)"
mkdir -p "${SYSROOT}/etc/portage/"{package.use,package.accept_keywords,package.license,package.mask,profile,env}
render_template "${SPECS_DIR}/portage/make.conf.tmpl" "${SYSROOT}/etc/portage/make.conf"
# Native Steam is a 32-bit app: enable the multilib ABI so its deps build with
# ABI_X86_32 (the amd64-hardened stage3 seed is multilib-capable). Scoped to the
# native-Steam gaming desktops; every other image stays pure 64-bit.
if ${STEAM_NATIVE}; then
    printf '\n# Native Steam (32-bit runtime) — see package.use/steam\nABI_X86="64 32"\n' >> "${SYSROOT}/etc/portage/make.conf"
    info "Native Steam: ABI_X86=\"64 32\" (multilib) added to make.conf"
fi
# Select the profile via an ABSOLUTE make.profile symlink derived from
# profile/parent (strip the "gentoo:" repo prefix) — the same mechanism the
# ARM builders use (build-rpi5-stage4.sh's "Select the profile" block).
#
# The bare `cp profile/parent -> /etc/portage/profile/parent` that stood here
# was a silent NO-OP for profile selection: portage appends /etc/portage/profile
# to the profile stack as a plain override node and IGNORES a `parent` file in
# it (verified against portage 3.0.81.2 — portage.settings.profiles lists no
# hardened/selinux node with only the copy in place). Every x86 image therefore
# built under the stage3 seed's plain `hardened` profile: USE=selinux stayed
# profile-masked, all 24 IUSE=selinux payload packages built `(-selinux)`
# (dbus, sudo, firewalld, containerd, NetworkManager, ...), and the final
# summary banner — which cat'd the copied file — claimed hardened/selinux
# anyway. The sec-policy/* store merged fine (policy sources need no selinux
# USE), which completed the illusion: policy on disk, userland unable to use it.
#
# The gentoo tree is bind-mounted at /var/db/repos/gentoo inside the chroot
# (same path as this container — see the chroot-enter block), so one absolute
# target resolves on both sides of the chroot boundary AND on the shipped
# image, where the stage3's own relative symlink pointed at the identical path.
# The @world pass below runs --newuse, so flipping the profile rebuilds every
# IUSE=selinux package (pam, openrc, util-linux, coreutils, dbus, sudo, ...)
# with SELinux support — the documented Gentoo profile-conversion path. On a
# --resume'd pre-fix sysroot the same --newuse pass performs the conversion.
PROFILE_PATH="$(sed 's/^gentoo://' "${SPECS_DIR}/portage/profile/parent" | tr -d '[:space:]')"
[ -d "/var/db/repos/gentoo/profiles/${PROFILE_PATH}" ] \
    || { err "profile not found in tree: /var/db/repos/gentoo/profiles/${PROFILE_PATH}"; exit 1; }
ln -sfn "/var/db/repos/gentoo/profiles/${PROFILE_PATH}" "${SYSROOT}/etc/portage/make.profile"
info "Profile: ${PROFILE_PATH} (absolute make.profile symlink; @world --newuse converts the seed)"
# ── binpkg-pool fingerprint preflight (shared-binpkg SIGILL guard) ─────────────
# Before the chroot payload emerge consumes the pool via --usepkg
# (EMERGE_DEFAULT_OPTS), verify the pool's fingerprint (CHOST + exact CFLAGS +
# CXXFLAGS + PROFILE, read from the just-rendered make.conf) matches THIS build.
# portage's --binpkg-respect-use checks USE only, never CFLAGS, so this is the only
# CFLAGS-level check before reuse. A fresh pool is stamped; a mismatch aborts.
# Sits AFTER the profile derivation above because the spec-derived PROFILE_PATH is
# now part of the x86 fingerprint (the PR #44 deferral, keyed like the ARM lane).
# Pools stamped BEFORE profile keying (empty PROFILE component) are RESTAMPED once
# by pool_fingerprint_preflight's migration path — loudly, and only when CHOST/
# CFLAGS/salt already match; any REAL ABI difference still hard-refuses reuse.
if [ -n "${X86_POOL_DIR}" ]; then
    # The SHARED per-arch pool that mount_chroot bind-mounts at /var/cache/binpkgs.
    # sa_pool_guard = the same preflight run under the pool's stamp lock, so two
    # builds can never race the stamp file. The guard itself is never bypassed.
    sa_pool_guard "${X86_POOL_DIR}" "${SYSROOT}/etc/portage/make.conf" "${PROFILE_PATH}" \
        || { err "binpkg pool ABI mismatch (see above) — refusing --usepkg reuse."; exit 1; }
else
    # --no-shared-assets: the legacy chroot-internal pool, same guard + same key.
    pool_fingerprint_preflight "${SYSROOT}/var/cache/binpkgs" "${SYSROOT}/etc/portage/make.conf" "${PROFILE_PATH}" \
        || { err "binpkg pool ABI mismatch (see above) — refusing --usepkg reuse."; exit 1; }
fi
# Copy every file in these portage config dirs (so added spec files always land).
# The 'desktop' files (LXDE ~amd64 keywords / GTK+netsurf USE) are client-only — a
# k8s NODE image stays stable-keyworded and never references desktop USE flags. The
# 'nvidia' files are copied ONLY for the proprietary GPU stack; 'capable' ONLY for
# the most-capable Plasma set (--capable / standalone-thick).
# Role-conditional copies below stage into a temp dir, then pcs_sync_dir makes
# the sysroot dir EXACTLY that set — pruning both files deleted from specs and
# files excluded for THIS role (a resumed sysroot must not keep a stale 'gpu'
# or a spec-retired file; see scripts/_portage-config-lib.sh for the incident).
PCS_STAGE_AK="$(mktemp -d)"; PCS_STAGE_PU="$(mktemp -d)"
for akf in "${SPECS_DIR}/portage/package.accept_keywords/"*; do
    [ -e "${akf}" ] || continue
    case "$(basename "${akf}")" in
        desktop) ${ROLE_CLIENT} || continue ;;
        capable) ${CAPABLE} || continue ;;
        nvidia)  ${NVIDIA_PROPRIETARY} || continue ;;
        amd-pro) ${AMD_PRO} || continue ;;
        intel-pro) ${INTEL_PRO} || continue ;;
        steam)   ${STEAM_NATIVE} || continue ;;
        sunshine) ${WANT_SUNSHINE} || continue ;;
        home-encrypted) ${HOME_ENCRYPTED} || continue ;;
        seed-code)      ${WANT_DOCKER}    || continue ;;
        calamares)      ${WANT_CALAMARES} || continue ;;
        # qt6: the dev-qt/* ~amd64 set is needed by BOTH the capable Plasma apps
        # (neochat/kdeconnect/khelpcenter) AND the calamares installer chain
        # (kpmcore-26.08+ hard-requires the ~amd64 qtbase) — issue #223.
        qt6)            ${CAPABLE} || ${WANT_CALAMARES} || continue ;;
    esac
    cp "${akf}" "${PCS_STAGE_AK}/"
done
pcs_sync_dir "${PCS_STAGE_AK}" "${SYSROOT}/etc/portage/package.accept_keywords"
rm -rf "${PCS_STAGE_AK}"
# package.use: copy all role-independent files; the GPU-only 'gpu' file (Mesa
# vulkan/vaapi) is copied ONLY for GPU roles, 'desktop' ONLY for client roles,
# 'nvidia' ONLY for the proprietary stack, 'capable' ONLY for the capable Plasma
# set — so a headless image never references USE it isn't building. The role
# gating lives in pu_copied_for_role() (defined next to assert_spec_video_cards),
# so what the assert checked at argv time is EXACTLY what lands here; an inline
# copy of the case here is how the two drifted apart before.
for puf in "${SPECS_DIR}/portage/package.use/"*; do
    [ -e "${puf}" ] || continue
    pu_copied_for_role "$(basename "${puf}")" || continue
    cp "${puf}" "${PCS_STAGE_PU}/"
done
pcs_sync_dir "${PCS_STAGE_PU}" "${SYSROOT}/etc/portage/package.use"
rm -rf "${PCS_STAGE_PU}"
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
# The Studio Desktop step's portage overlay (--package-use / --accept-keywords):
# AFTER the last pcs_sync_dir of package.use and package.accept_keywords, which
# prune any file the specs lack (dc_apply_portage_overlay explains the order).
dc_apply_portage_overlay "${SYSROOT}" "build-x86"
pt_apply_seed_targets "${SYSROOT}" "build-x86" \
    || { err "could not derive PYTHON_TARGETS from the stage3 seed (see above)"; exit 1; }
# package.mask: role-independent version quarantines (e.g. the gettext-0.23.x
# empty-$(DOMAIN) .mo-collision pin — see package.mask/gettext). Copied for every
# role like package.accept_keywords; the mask alone only prevents an UPGRADE back
# to a quarantined version, so a matching early downgrade emerge runs in the
# payload chroot below for anything the stage3 seed already ships too new.
for pmf in "${SPECS_DIR}/portage/package.mask/"*; do
    [ -e "${pmf}" ] || continue
    cp "${pmf}" "${SYSROOT}/etc/portage/package.mask/"
done
# package.license: accept the per-vendor proprietary EULAs explicitly (hardened
# images are explicit about proprietary licences) only for the chosen stack.
if ${NVIDIA_PROPRIETARY} && [ -f "${SPECS_DIR}/portage/package.license/nvidia" ]; then
    cp "${SPECS_DIR}/portage/package.license/nvidia" "${SYSROOT}/etc/portage/package.license/"
fi
if ${AMD_PRO} && [ -f "${SPECS_DIR}/portage/package.license/amd-pro" ]; then
    cp "${SPECS_DIR}/portage/package.license/amd-pro" "${SYSROOT}/etc/portage/package.license/"
fi
# package.license: accept the Valve Steam licence only for the native-Steam build.
if ${STEAM_NATIVE} && [ -f "${SPECS_DIR}/portage/package.license/steam" ]; then
    cp "${SPECS_DIR}/portage/package.license/steam" "${SYSROOT}/etc/portage/package.license/"
fi
# Blacklist nouveau when the proprietary NVIDIA kmod is in play, so it owns the GPU.
# Per-affiliation FILENAME and first LINE (${MODPROBE_NVIDIA_CONF} /
# ${NVIDIA_NOUVEAU_NOTE}, declared next to the boot-chain identifiers): this block is
# gated on the driver, not on the affiliation, and
# `--role standalone-unaffiliated --gpu-driver nvidia` is an accepted combination — so
# both the name and the comment would otherwise land on an unaffiliated image.
if ${NVIDIA_PROPRIETARY}; then
    mkdir -p "${SYSROOT}/etc/modprobe.d"
    printf '%s\nblacklist nouveau\noptions nouveau modeset=0\n' "${NVIDIA_NOUVEAU_NOTE}" \
        > "${SYSROOT}/etc/modprobe.d/${MODPROBE_NVIDIA_CONF}"
fi

# Per-package build env (e.g. env/llvm-lowmem.conf caps MAKEOPTS for the
# memory-hungry llvm-core/llvm+clang that mesa[llvm] pulls for the backend-gpu role —
# at the global -j28 they OOM-crashed the host). Copy the env/ snippets + the
# package.env mapping when present (the headless roles carry them harmlessly).
# -r: env/ also carries path-based env/<category>/<pkg> BASH files (portage
# sources those in the ebuild env — the only legal home for phase hooks; the
# package.env-referenced *.conf files are key=value only), and the old flat cp
# silently skipped subdirectories.
if [ -d "${SPECS_DIR}/portage/env" ]; then
    pcs_sync_dir "${SPECS_DIR}/portage/env" "${SYSROOT}/etc/portage/env"
else
    rm -rf "${SYSROOT}/etc/portage/env"
fi
if [ -f "${SPECS_DIR}/portage/package.env" ]; then
    cp "${SPECS_DIR}/portage/package.env" "${SYSROOT}/etc/portage/package.env"
else
    rm -f "${SYSROOT}/etc/portage/package.env"
fi
# Quiet portage's per-file sendfile WARNING-traceback spam before the first
# merge into this sysroot (sendfile(2) EINVALs for EVERY file merged onto the
# eCryptfs-backed work dir; the copy always succeeded via portage's shutil
# fallback — pure log noise, ~300k traceback lines per build). Also re-patches
# the container's own portage (host-guard gated) for builder images older than
# the Dockerfile.build twin. Never fatal. Root cause, refs and the patch:
# scripts/patch-portage-file-copy.py.
#
# `backup` (2nd arg) is the OPT-IN that saves a pristine <file>.hugmesh-orig beside
# the patched file. x86 is the ONE lane allowed to ask for it, because x86 is the one
# lane that consumes it: pcs_unquiet_sendfile_noise runs before packaging (search
# "Make the sendfile-noise patch a BUILD-TIME artifact"). The nine ARM/Jetson lanes
# call this helper with ONE argument and therefore leave nothing behind — the default
# was the other way round for one change set and every ARM image shipped a 4 KB
# vdb-unowned copy of a portage source file. Do NOT copy the `backup` word into a
# builder that does not also revert; tests/build-matrix/check.sh's SFO bucket fails
# the build matrix if you do.
#
# WHY ALSO HERE and not only on the in-chroot re-patch: if the payload's
# sys-apps/portage self-update FAILS (it is a `|| echo WARN`, non-fatal), file_copy.py
# still carries THIS patch, the in-chroot re-patch early-returns "already patched" and
# writes no backup — and the revert would then have nothing to restore and would ship
# the patched file. Backing up on both patches closes that path: patch_one only writes
# the backup when it actually patches, so the copy always matches the version on disk.
pcs_quiet_sendfile_noise "${SYSROOT}" backup

# x86 GRUB cmdline (SELinux LSM + KSPP hardening). Disable os-prober so a
# grub-mkconfig (installer / chroot) can never enumerate the host's other disks.
#
# ASSERT THE CMDLINE FIRST — it is a build INPUT with a silent degradation mode.
# Three consumers read GRUB_CMDLINE_LINUX out of this one file: the signed UKI's
# .cmdline section (build_uki), build_img's hand-written grub.cfg, and the live-ISO
# menu. All three spell it `${GRUB_CMDLINE_LINUX:-<short fallback>}`, and that
# fallback carries only lsm=/lockdown=/selinux=/audit=. So an empty or unreadable
# file does not fail the build — it quietly ships a kernel with no vsyscall=none,
# no cgroup_enable=*/cgroup_memory=1 (kubelet), no slab_nomerge / init_on_alloc /
# page_alloc.shuffle / randomize_kstack_offset, and no console= at all, which also
# blinds the serial boot-verify harness that reads the console. A PARTIALLY edited
# file is worse: it is non-empty, so the fallback never fires and the truncation
# ships verbatim. Nothing anywhere checked this (the only other reads are a `cp`
# and a sha256 cache key), so check it here, once, before anything consumes it.
_grub_defaults="${SPECS_DIR}/etc/default/grub"
[ -s "${_grub_defaults}" ] || { err "${_grub_defaults} is missing or empty — every consumer would silently fall back to the SHORT cmdline and drop the KSPP/cgroup/console hardening"; exit 1; }
# Sourced in a subshell, exactly as the three consumers do, so this asserts the
# value they will actually get — not merely that some text matches in the file.
_grub_cmdline="$(. "${_grub_defaults}"; printf '%s' "${GRUB_CMDLINE_LINUX:-}")"
[ -n "${_grub_cmdline}" ] || { err "${_grub_defaults} defines no GRUB_CMDLINE_LINUX — the .img grub.cfg, the signed UKI and the live ISO would each fall back to the short literal"; exit 1; }
for _p in lsm=lockdown,yama,selinux,bpf lockdown=integrity selinux=1 audit=1 \
          vsyscall=none cgroup_enable=cpuset cgroup_enable=memory cgroup_memory=1 \
          slab_nomerge init_on_alloc=1 page_alloc.shuffle=1 \
          randomize_kstack_offset=on console=tty0 console=ttyS0,115200; do
    # Space-delimited whole-param match: a substring test would let
    # `cgroup_enable=memoryX` or a truncated `console=tty` satisfy the guard.
    case " ${_grub_cmdline} " in
        *" ${_p} "*) ;;
        *) err "${_grub_defaults}: GRUB_CMDLINE_LINUX is missing '${_p}'. This string IS the boot cmdline for the .img grub.cfg, the signed UKI and the live ISO — refusing to ship a silently de-hardened kernel."; exit 1 ;;
    esac
done
info "grub cmdline asserted (LSM + lockdown + KSPP + cgroup + both console= params present)"
mkdir -p "${SYSROOT}/etc/default"
cp "${SPECS_DIR}/etc/default/grub"                    "${SYSROOT}/etc/default/grub"
grep -q '^GRUB_DISABLE_OS_PROBER=' "${SYSROOT}/etc/default/grub" || \
    echo 'GRUB_DISABLE_OS_PROBER=true' >> "${SYSROOT}/etc/default/grub"
# SELinux permissive rescue entry in EVERY grub.cfg grub-mkconfig writes (installer,
# first-boot branding regeneration), not only the hand-written .img and live menus.
# It re-runs the image's own 10_linux with enforcing=0 appended, so it exists for
# exactly the kernels the normal entries boot and always sorts after them.
install -D -m 0755 "${SPECS_DIR}/etc/grub.d/11_selinux_permissive_rescue" \
    "${SYSROOT}/etc/grub.d/11_selinux_permissive_rescue"
# Its sibling: one SELinux enforcing (test) entry per kernel (enforcing=1, this boot
# only), so an INSTALLED node can try enforcing without editing /etc/selinux/config.
install -D -m 0755 "${SPECS_DIR}/etc/grub.d/12_selinux_enforcing_test" \
    "${SYSROOT}/etc/grub.d/12_selinux_enforcing_test"

# PARTUUID-token fstab (mounts / + /boot/efi by PARTUUID, plus hardening tmpfs).
# The .img builder and install-x86.sh substitute __ROOT_PARTUUID__/__ESP_PARTUUID__.
cp "${SPECS_DIR}/etc/fstab"                           "${SYSROOT}/etc/fstab"

# dracut LUKS-root persistence drop-in (so an installer-created encrypted root
# keeps unlocking across future in-image kernel rebuilds). Inert on plaintext-root.
# UNAFFILIATED: same functional content under a neutral filename.
if [ -f "${SPECS_DIR}/etc/dracut.conf.d/60-hugmesh-crypt.conf" ]; then
    mkdir -p "${SYSROOT}/etc/dracut.conf.d"
    if ${UNAFFILIATED}; then
        cp "${SPECS_DIR}/etc/dracut.conf.d/60-hugmesh-crypt.conf" "${SYSROOT}/etc/dracut.conf.d/60-crypt.conf"
    else
        cp "${SPECS_DIR}/etc/dracut.conf.d/60-hugmesh-crypt.conf" "${SYSROOT}/etc/dracut.conf.d/"
    fi
fi

# Shared (arch-agnostic) etc/ specs. UNAFFILIATED: only the neutral hardening
# dirs — no containerd/kubernetes/headscale/keys-provision platform trees.
if ${UNAFFILIATED}; then
    mkdir -p "${SYSROOT}/etc/"{sysctl.d,modules-load.d,init.d,ssh/sshd_config.d,local.d,firewalld/zones} \
             "${SYSROOT}/usr/sbin"
else
    mkdir -p "${SYSROOT}/etc/"{sysctl.d,modules-load.d,containerd,kubernetes,init.d,ssh/sshd_config.d,local.d,headscale,keys-provision,firewalld/zones} \
             "${SYSROOT}/var/lib/kubelet" "${SYSROOT}/usr/sbin"
fi
cp "${SHARED_SPECS}/etc/sysctl.d/10-hardened.conf"    "${SYSROOT}/etc/sysctl.d/"
if ! ${UNAFFILIATED}; then
cp "${SHARED_SPECS}/etc/sysctl.d/99-kubernetes.conf"  "${SYSROOT}/etc/sysctl.d/"
cp "${SHARED_SPECS}/etc/modules-load.d/kubernetes.conf" "${SYSROOT}/etc/modules-load.d/"
cp "${SHARED_SPECS}/etc/containerd/config.toml"       "${SYSROOT}/etc/containerd/"
mkdir -p "${SYSROOT}/etc/containerd/certs.d/registry.hugmesh.net"
cp "${SHARED_SPECS}/etc/containerd/certs.d/registry.hugmesh.net/hosts.toml" "${SYSROOT}/etc/containerd/certs.d/registry.hugmesh.net/hosts.toml"
# A site with its own domain asks registry.<its domain>: the same rule under that name.
if [ "${CLUSTER_DOMAIN:-hugmesh.net}" != hugmesh.net ]; then
    mkdir -p "${SYSROOT}/etc/containerd/certs.d/registry.${CLUSTER_DOMAIN}"
    sed "s|registry\.hugmesh\.net|registry.${CLUSTER_DOMAIN}|g" "${SYSROOT}/etc/containerd/certs.d/registry.hugmesh.net/hosts.toml" \
        > "${SYSROOT}/etc/containerd/certs.d/registry.${CLUSTER_DOMAIN}/hosts.toml"
fi
# GPU k8s nodes (backend-gpu / omnibus / edge-ai with the proprietary NVIDIA driver): add
# the containerd `nvidia` runtime so pods with runtimeClassName: nvidia get the GPU.
# The nvidia-device-plugin DaemonSet, the edge-ai inference service, and the GPU
# voice/video services (owncast/coturn/tube) all rely on it. The binary comes from
# app-containers/nvidia-container-toolkit (added to PKGS below). runc stays default.
if ${GPU} && [ "${GPU_DRIVER}" = "nvidia" ]; then
    cat >> "${SYSROOT}/etc/containerd/config.toml" <<'NVRT'

# ── NVIDIA GPU runtime (hugmesh edge-AI / GPU workloads) ──────────────────
# Selected per-pod via RuntimeClass `nvidia`; runc remains the default runtime.
[plugins."io.containerd.grpc.v1.cri".containerd.runtimes.nvidia]
  runtime_type = "io.containerd.runc.v2"
  [plugins."io.containerd.grpc.v1.cri".containerd.runtimes.nvidia.options]
    BinaryName = "/usr/bin/nvidia-container-runtime"
    SystemdCgroup = false
NVRT
    info "containerd: added the nvidia GPU runtime (RuntimeClass nvidia) for GPU pods"
fi
cp "${SHARED_SPECS}/etc/kubernetes/kubeadm-config.yaml" "${SYSROOT}/etc/kubernetes/"
cp "${SHARED_SPECS}/etc/kubernetes/kubelet-config.yaml" "${SYSROOT}/var/lib/kubelet/config.yaml"
fi   # ! UNAFFILIATED (k8s/containerd config remnants)
cp "${SHARED_SPECS}/etc/ssh/sshd_config.d/hardened.conf" "${SYSROOT}/etc/ssh/sshd_config.d/"
if ! ${UNAFFILIATED}; then
cp "${SHARED_SPECS}/etc/headscale/config.yaml"        "${SYSROOT}/etc/headscale/"
# WS-SUPER-B: template the control plane's MagicDNS suffix to the orchestration
# superdomain so the baked headscale config agrees with the KEYS/provision channel
# (provision.sh resolve_magic_dns_domain). "" = the checked-in default (headnet.internal);
# the provision.json value stays authoritative and re-templates this at first boot.
if [ -n "${SUPERDOMAIN}" ] && [ -f "${SYSROOT}/etc/headscale/config.yaml" ]; then
    sed -i "s|^  base_domain: .*|  base_domain: ${SUPERDOMAIN}|" "${SYSROOT}/etc/headscale/config.yaml"
    info "Templated headscale base_domain -> ${SUPERDOMAIN} (orchestration superdomain)"
fi
# Layer-A: bake the BOOTSTRAP policy AS the initial /etc/headscale/policy.hujson
# (NO any-to-any tag:hugmesh->tag:hugmesh:* :22 hole; KEEPS the k8s CIDR
# data-plane rule + a single conservative @@TS_SSH_USER@@ ssh rule). The #66
# full-mesh policy.hujson is intentionally NOT baked here — its any-to-any :22 hole
# must not exist at any time. The first verified Layer-A sync wholesale re-renders
# this from policy.hujson.tmpl. (provision_headscale also restages this from
# policy.bootstrap.hujson at provision time as a belt-and-braces.)
cp "${SHARED_SPECS}/etc/headscale/policy.bootstrap.hujson" "${SYSROOT}/etc/headscale/policy.hujson"   # Layer-A bootstrap (policy.mode: file)
cp "${SHARED_SPECS}/etc/keys-provision/provision.sh"  "${SYSROOT}/usr/sbin/keys-provision"; chmod +x "${SYSROOT}/usr/sbin/keys-provision"
mkdir -p "${SYSROOT}/usr/local/sbin"
cp "${SHARED_SPECS}/usr/local/sbin/hugmesh-backup"  "${SYSROOT}/usr/local/sbin/hugmesh-backup"; chmod +x "${SYSROOT}/usr/local/sbin/hugmesh-backup"
# Opt-in host-binary auto-update (binpkg deltas from the tailnet binhost): the SAME poller
# + boot oneshot build-rpi5-stage4.sh and build-frite-stage4.sh bake. Without this
# provision_update() takes its "poller not baked" branch and only stages
# /etc/hugmesh/cron-update.staged. Plumbing only: the poller is DEFAULT-OFF and does
# nothing until a superadmin sets enabled:true. Platform machinery (reads /etc/hugmesh),
# so it stays inside this ! UNAFFILIATED block; the runlevel links below are gated alike.
cp "${SHARED_SPECS}/usr/local/sbin/hugmesh-update"  "${SYSROOT}/usr/local/sbin/hugmesh-update"; chmod +x "${SYSROOT}/usr/local/sbin/hugmesh-update"
cp "${SHARED_SPECS}/etc/init.d/hugmesh-update"      "${SYSROOT}/etc/init.d/hugmesh-update";      chmod +x "${SYSROOT}/etc/init.d/hugmesh-update"
fi   # ! UNAFFILIATED (headscale/keys-provision/backup/update platform tools)
# UNAFFILIATED keeps only growroot (first-boot .img root expansion — generic).
if ${UNAFFILIATED}; then _base_svcs="growroot"; else _base_svcs="containerd kubelet headscale tailscaled keys-provision growroot"; fi
# Losing the network for a moment must not stop the services that need it (see the file).
install -Dm0755 "${SHARED_SPECS}/etc/NetworkManager/dispatcher.d/10-openrc-status" \
    "${SYSROOT}/etc/NetworkManager/dispatcher.d/10-openrc-status"
for svc in ${_base_svcs}; do
    cp "${SHARED_SPECS}/etc/init.d/${svc}" "${SYSROOT}/etc/init.d/${svc}"; chmod +x "${SYSROOT}/etc/init.d/${svc}"
done
unset _base_svcs
# NO 'firewall' alias for firewalld. 'firewall' is an OpenRC VIRTUAL (firewalld's
# own init script `provide firewall`s it); a real /etc/init.d/firewall symlink on
# top of that made every first boot print "Error: firewall is the name of a real
# and virtual service." and corrupted dependency-cache generation (2026-08-19
# forensics: prime suspect for nondeterministic service ordering / NetworkManager
# coming up inactive). The `after firewall` deps in tailscaled/kubelet/headscale/
# containerd/egress-vpn resolve against the VIRTUAL — and `after` is a soft edge,
# so it is satisfied even where no provider is installed. Never symlink a real
# service onto a virtual name (gate: tests/no-openrc-virtual-shadow.sh).
# Bake ENV-appropriate firewalld config: prod = hardened (DefaultZone=drop, tailscale0-only
# via trusted.xml), test = permissive (DefaultZone=trusted) so CI harnesses can reach
# the node without a tailnet.
if [ "${ENV}" = "prod" ]; then
    cp "${SHARED_SPECS}/etc/firewalld/firewalld-prod.conf" "${SYSROOT}/etc/firewalld/firewalld.conf"
else
    cp "${SHARED_SPECS}/etc/firewalld/firewalld-test.conf" "${SYSROOT}/etc/firewalld/firewalld.conf"
fi
cp "${SHARED_SPECS}/etc/firewalld/zones/trusted.xml" "${SYSROOT}/etc/firewalld/zones/trusted.xml"

# ── Layer-B device-license-registry sshd enforcement (ADMIN/mesh-extension) ─────
# INERT on a SUPERADMIN/core host: provision_device_registry() ACTIVATES it only
# when owner_type=ADMIN. Enforcement conf + break-glass + cron STAGED under
# /etc/hugmesh/registry (installed on ADMIN nodes only; conf gate-flips on first
# verified sync).
# UNAFFILIATED skips this whole platform block (Layer-B/Layer-A registries, the
# domain-registry bridge, tor reconcile, and the brand-repo generator bundle) —
# all of it is HugMesh mesh/fleet machinery with no place on a plain desktop.
if ! ${UNAFFILIATED}; then
mkdir -p "${SYSROOT}/usr/lib/hugmesh" "${SYSROOT}/etc/hugmesh/registry" "${SYSROOT}/var/lib/hugmesh/device-registry"
cp "${SHARED_SPECS}/usr/sbin/hugmesh-authorized-keys-lookup" "${SYSROOT}/usr/sbin/hugmesh-authorized-keys-lookup"; chmod +x "${SYSROOT}/usr/sbin/hugmesh-authorized-keys-lookup"
cp "${SHARED_SPECS}/usr/sbin/hugmesh-device-registry-sync"   "${SYSROOT}/usr/sbin/hugmesh-device-registry-sync";   chmod +x "${SYSROOT}/usr/sbin/hugmesh-device-registry-sync"
cp "${SHARED_SPECS}/usr/lib/hugmesh/registry-verify.sh"      "${SYSROOT}/usr/lib/hugmesh/registry-verify.sh"
cp "${SHARED_SPECS}/etc/init.d/hugmesh-device-registry-sync" "${SYSROOT}/etc/init.d/hugmesh-device-registry-sync"; chmod +x "${SYSROOT}/etc/init.d/hugmesh-device-registry-sync"
cp "${SHARED_SPECS}/etc/ssh/sshd_config.d/device-registry.conf" "${SYSROOT}/etc/hugmesh/registry/device-registry.conf"
cp "${SHARED_SPECS}/etc/ssh/sshd_config.d/break-glass.conf"     "${SYSROOT}/etc/hugmesh/registry/break-glass.conf"
cp "${SHARED_SPECS}/etc/cron.d/hugmesh-device-registry-sync" "${SYSROOT}/etc/hugmesh/registry/cron-device-registry-sync"
# The node half of the admin Network page's Local view (hugmesh-generator#1575): a
# 60 s cron, staged like the sync cron and installed by provision_device_registry().
cp "${SHARED_SPECS}/usr/sbin/hugmesh-network-report" "${SYSROOT}/usr/sbin/hugmesh-network-report"; chmod +x "${SYSROOT}/usr/sbin/hugmesh-network-report"
cp "${SHARED_SPECS}/etc/cron.d/hugmesh-network-report" "${SYSROOT}/etc/hugmesh/registry/cron-network-report"

# ── Egress VPN plumbing (split-tunnel, fail-closed) — DEFAULT-OFF, parity with the Pi/frite builders ──
# The Pi5, frite and orangepi builders bake the egress-vpn service, the split-tunnel runner and the
# signed-assignment reconcile agent into every mesh node; this x86 builder baked none of it, so an
# x86 node could never be given an egress-vpn assignment ("hugmesh-vpn-reconcile / hugmesh-egress-vpn
# init script NOT baked", tests/qemu/assertions.sh). INERT until enabled: hugmesh-egress-vpn is never
# linked into a runlevel here (its reconcile agent adds it once a verified assignment lands) and with
# no active.conf the runner is a no-op. REUSES the baked registry-pub.ed25519; the cron is only staged.
cp "${SHARED_SPECS}/etc/init.d/hugmesh-egress-vpn"    "${SYSROOT}/etc/init.d/hugmesh-egress-vpn";    chmod +x "${SYSROOT}/etc/init.d/hugmesh-egress-vpn"
cp "${SHARED_SPECS}/usr/sbin/hugmesh-vpn-runner"      "${SYSROOT}/usr/sbin/hugmesh-vpn-runner";      chmod +x "${SYSROOT}/usr/sbin/hugmesh-vpn-runner"
cp "${SHARED_SPECS}/usr/sbin/hugmesh-vpn-mark"        "${SYSROOT}/usr/sbin/hugmesh-vpn-mark";        chmod +x "${SYSROOT}/usr/sbin/hugmesh-vpn-mark"
cp "${SHARED_SPECS}/usr/sbin/hugmesh-vpn-reconcile"   "${SYSROOT}/usr/sbin/hugmesh-vpn-reconcile";   chmod +x "${SYSROOT}/usr/sbin/hugmesh-vpn-reconcile"
cp "${SHARED_SPECS}/usr/lib/hugmesh/vpn-verify.sh"    "${SYSROOT}/usr/lib/hugmesh/vpn-verify.sh"
cp "${SHARED_SPECS}/etc/init.d/hugmesh-vpn-reconcile" "${SYSROOT}/etc/init.d/hugmesh-vpn-reconcile"; chmod +x "${SYSROOT}/etc/init.d/hugmesh-vpn-reconcile"
cp "${SHARED_SPECS}/etc/cron.d/hugmesh-vpn-reconcile" "${SYSROOT}/etc/hugmesh/registry/cron-vpn-reconcile"
mkdir -p "${SYSROOT}/etc/hugmesh/vpn"; chmod 0700 "${SYSROOT}/etc/hugmesh/vpn"

# ── Layer-A device-license-registry headscale policy (CONTROL/pki node only) ────
# CENTRALIZED: provision_headscale_policy_sync() ACTIVATES these only when
# headscale.enabled==true (the control node). The renderer + forced-tag pass + the
# bootstrap policy + the render template are baked into every host image (inert on
# a non-control node); REUSES the SAME registry-verify.sh + baked
# registry-pub.ed25519 as Layer-B (no duplication).
cp "${SHARED_SPECS}/usr/sbin/gen-headscale-policy.sh"          "${SYSROOT}/usr/sbin/gen-headscale-policy.sh";          chmod +x "${SYSROOT}/usr/sbin/gen-headscale-policy.sh"
install -Dm0755 "${SHARED_SPECS}/usr/sbin/hugmesh-mesh-enroll" "${SYSROOT}/usr/sbin/hugmesh-mesh-enroll"
install -Dm0755 "${SHARED_SPECS}/usr/sbin/hugmesh-vault-init" "${SYSROOT}/usr/sbin/hugmesh-vault-init"
install -Dm0755 "${SHARED_SPECS}/usr/sbin/hugmesh-extension-keys" "${SYSROOT}/usr/sbin/hugmesh-extension-keys"
install -Dm0755 "${SHARED_SPECS}/usr/sbin/hugmesh-dial-shell" "${SYSROOT}/usr/sbin/hugmesh-dial-shell"
install -Dm0755 "${SHARED_SPECS}/etc/init.d/hugmesh-mesh-enroll" "${SYSROOT}/etc/init.d/hugmesh-mesh-enroll"
cp "${SHARED_SPECS}/usr/sbin/hugmesh-headscale-forcetags"   "${SYSROOT}/usr/sbin/hugmesh-headscale-forcetags";   chmod +x "${SYSROOT}/usr/sbin/hugmesh-headscale-forcetags"
cp "${SHARED_SPECS}/etc/init.d/hugmesh-policy-sync"         "${SYSROOT}/etc/init.d/hugmesh-policy-sync";         chmod +x "${SYSROOT}/etc/init.d/hugmesh-policy-sync"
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

# ── Domain-registry -> brand-repo bridge (#4) — DEFAULT-OFF optional service ─────
# Bake the reconcile agent + its source-and-extend verify lib (domain-verify.sh) +
# the OpenRC service into every host image. INERT until enabled (the gate below
# links the service + cron ONLY when `domain-registry-bridge` is selected; a real
# key is required to verify; absent transport it keeps cache + emits nothing).
# REUSES the baked registry-pub.ed25519 (Layer-B's key — never re-bake). The agent
# drives the EXISTING gen-keystores.sh + generate-brand-repos.sh, so those two
# generators + the templates are baked under /usr/share/hugmesh/generator.
cp "${SHARED_SPECS}/usr/sbin/hugmesh-domain-reconcile"      "${SYSROOT}/usr/sbin/hugmesh-domain-reconcile";      chmod +x "${SYSROOT}/usr/sbin/hugmesh-domain-reconcile"
cp "${SHARED_SPECS}/usr/lib/hugmesh/domain-verify.sh"       "${SYSROOT}/usr/lib/hugmesh/domain-verify.sh"
cp "${SHARED_SPECS}/etc/init.d/hugmesh-domain-reconcile"    "${SYSROOT}/etc/init.d/hugmesh-domain-reconcile";    chmod +x "${SYSROOT}/etc/init.d/hugmesh-domain-reconcile"
cp "${SHARED_SPECS}/etc/cron.d/hugmesh-domain-reconcile"    "${SYSROOT}/etc/hugmesh/registry/cron-domain-reconcile"

# ── Tor v3 onion (hidden) service (#tor) — DEFAULT-OFF NODE service ──────────────
# Bake the onion-service reconcile agent + its OpenRC oneshot + the 24h cron into every
# x86 image EXCEPT --unaffiliated (this whole block is inside `if ! ${UNAFFILIATED}`),
# INERT until enabled. The DISTRO Tor daemon (net-vpn/tor → /etc/init.d/tor +
# /etc/tor/torrc) is installed, and BOTH it and this agent are linked, ONLY when
# _tor_node_selected (tor selected on a cluster-node role — the SVCS/PKGS gates below);
# this agent (ordered `before tor`) writes the managed torrc and mints + persists the
# v3 onion keypair OFF-GIT under /var/lib/tor/hugmesh-onion on first boot.
cp "${SHARED_SPECS}/usr/sbin/hugmesh-tor-reconcile"        "${SYSROOT}/usr/sbin/hugmesh-tor-reconcile";        chmod +x "${SYSROOT}/usr/sbin/hugmesh-tor-reconcile"
# Its ingress half (#614): admits the exported onions as fe-gateway Ingress hosts from a
# control-plane node; run by the same cron drop-in (*/5), inert without a hostname.
cp "${SHARED_SPECS}/usr/sbin/hugmesh-tor-ingress-admit"    "${SYSROOT}/usr/sbin/hugmesh-tor-ingress-admit";    chmod +x "${SYSROOT}/usr/sbin/hugmesh-tor-ingress-admit"
# Its export half (#629, the node side of hugmesh-admin-bff-api#108): fetches admin-bff's
# SIGNED per-node Tor export over the node's mTLS identity, verifies it against the baked
# key-USB public half (tor-verify.sh sources the SAME registry-verify.sh baked above),
# applies the managed upstream / domain-list files atomically, re-runs the reconcile, and
# reports the exported onions back. Run every minute by the same cron drop-in, so it is
# inert unless tor is selected; a node without node.env does nothing.
cp "${SHARED_SPECS}/usr/sbin/hugmesh-tor-export-sync"      "${SYSROOT}/usr/sbin/hugmesh-tor-export-sync";      chmod +x "${SYSROOT}/usr/sbin/hugmesh-tor-export-sync"
# Its person-facing half (#1642 step b): `hugmesh-tor-rotate <slug>` gives ONE Tor domain
# a new random onion address now (two confirmations; the reconcile does the key work).
cp "${SHARED_SPECS}/usr/sbin/hugmesh-tor-rotate"           "${SYSROOT}/usr/sbin/hugmesh-tor-rotate";           chmod +x "${SYSROOT}/usr/sbin/hugmesh-tor-rotate"
cp "${SHARED_SPECS}/usr/lib/hugmesh/tor-verify.sh"         "${SYSROOT}/usr/lib/hugmesh/tor-verify.sh"
cp "${SHARED_SPECS}/etc/init.d/hugmesh-tor-reconcile"      "${SYSROOT}/etc/init.d/hugmesh-tor-reconcile";      chmod +x "${SYSROOT}/etc/init.d/hugmesh-tor-reconcile"
cp "${SHARED_SPECS}/etc/cron.d/hugmesh-tor-reconcile"      "${SYSROOT}/etc/hugmesh/registry/cron-tor-reconcile"
mkdir -p "${SYSROOT}/usr/share/hugmesh/generator/scripts" "${SYSROOT}/usr/share/hugmesh/generator/templates"
cp "${SCRIPT_DIR}/scripts/gen-keystores.sh"  "${SYSROOT}/usr/share/hugmesh/generator/scripts/gen-keystores.sh";  chmod +x "${SYSROOT}/usr/share/hugmesh/generator/scripts/gen-keystores.sh"
cp "${SCRIPT_DIR}/generate-brand-repos.sh"   "${SYSROOT}/usr/share/hugmesh/generator/generate-brand-repos.sh";   chmod +x "${SYSROOT}/usr/share/hugmesh/generator/generate-brand-repos.sh"
cp -r "${SCRIPT_DIR}/templates/."            "${SYSROOT}/usr/share/hugmesh/generator/templates/"
fi   # ! UNAFFILIATED (Layer-B/Layer-A/domain/tor/brand-repo-generator block)

render_template "${SHARED_SPECS}/etc/local.d/01-firstboot.start.tmpl" "${SYSROOT}/etc/local.d/01-firstboot.start"
chmod +x "${SYSROOT}/etc/local.d/01-firstboot.start"
# Root-only: the finaliser carries the crypt(3) hash of --local-pass, and a
# world-readable copy in the image (and on the live ISO) is an offline-crack target.
chmod go-rwx "${SYSROOT}/etc/local.d/01-firstboot.start"
# UNAFFILIATED: the shared firstboot loads k8s modules and prints a k8s/headscale/
# KEYS banner — none of which exists on a plain desktop. Strip those sections from
# the RENDERED file (anchored ranges; `sysctl --system` and the NVMe note survive)
# and print an honest neutral banner instead.
if ${UNAFFILIATED}; then
    sed -i \
        -e '/^# ── Kubernetes kernel modules/,/^done$/d' \
        -e '\|/usr/libexec/cni|,/^fi$/d' \
        -e 's/=== Gentoo RPi 5 (Hardened + Headscale + Kubernetes) ===/=== Gentoo Linux — hardened desktop ===/' \
        -e '/Kubernetes:  /d' -e '/containerd:  /d' -e '/Headscale:   /d' \
        -e '/Provisioned from USB KEYS/d' -e '/Control plane:  kubeadm/d' -e '/Worker node:    kubeadm/d' \
        -e '/keys come from the USB KEYS/d' -e '/If you booted WITHOUT a KEYS stick/d' \
        "${SYSROOT}/etc/local.d/01-firstboot.start"
    grep -q 'kubeadm\|headscale' "${SYSROOT}/etc/local.d/01-firstboot.start" \
        && warn "unaffiliated firstboot still mentions kubeadm/headscale (template drift — review the sed anchors above)"
fi

# ── Home provisioning manifest + first-boot helper ───────────────────────────
# Carries the home posture (mode / device / backup / ecryptfs / stack-code) baked
# by this build. Consumed by hugmesh-home-setup (runs at first boot, after the
# 01-firstboot user is created) and read by the installer for adopt/restore.
# UNAFFILIATED: same functional machinery under NEUTRAL names — the conf moves to
# /etc/gentoo/home.conf, the helper installs as /usr/sbin/home-setup, and its
# internal hugmesh-* literals (conf path; the first-login-encrypt rename is now a no-op) are
# rewritten on the staged copy. install-x86.sh's staged copy gets the matching
# conf-path rewrite where the installer ISO is built (below).
mkdir -p "${SYSROOT}${HOME_CONF_DIR}"
# home.conf is dot-sourced as ROOT at first boot (hugmesh-home-setup) AND by the
# installer (install-x86.sh). HOME_DEVICE/HOME_BACKUP are free-text operator fields, so
# emit every value with `printf %q` (shell-safe quoting): a sourced file can never run
# injected code and the value survives intact for the installer's fstab line.
{
    echo "# Baked by build-x86-host-stage4.sh — DO NOT edit by hand on the image; rebuild."
    printf 'HOME_MODE=%q\n'      "${HOME_MODE}"
    printf 'HOME_DEVICE=%q\n'    "${HOME_DEVICE}"
    printf 'HOME_BACKUP=%q\n'    "${HOME_BACKUP}"
    printf 'HOME_ENCRYPTED=%q\n' "${HOME_ENCRYPTED}"
    printf 'HOME_SEED_CODE=%q\n' "${HOME_SEED_CODE}"
    printf 'LOCAL_USER=%q\n'     "${LOCAL_USER:-${DEFAULT_USER}}"
} > "${SYSROOT}${HOME_CONF_DIR}/home.conf"
if [ -f "${SHARED_SPECS}/usr/sbin/hugmesh-home-setup" ]; then
    cp "${SHARED_SPECS}/usr/sbin/hugmesh-home-setup" "${SYSROOT}/usr/sbin/${HOME_SETUP_NAME}"
    chmod +x "${SYSROOT}/usr/sbin/${HOME_SETUP_NAME}"
    if ${UNAFFILIATED}; then
        # Neutralize the staged copy's internal literals (fail loudly on drift).
        grep -q '^CONF=/etc/hugmesh/home.conf' "${SYSROOT}/usr/sbin/${HOME_SETUP_NAME}" \
            || { err "hugmesh-home-setup drifted: CONF= line not found (unaffiliated rename would break silently)"; exit 1; }
        sed -i -e "s|/etc/hugmesh/home.conf|${HOME_CONF_DIR}/home.conf|g" \
               -e 's/hugmesh-home-setup/home-setup/g' \
               -e 's/hugmesh-first-login-encrypt/first-login-encrypt/g' \
               "${SYSROOT}/usr/sbin/${HOME_SETUP_NAME}"
    fi
    cat > "${SYSROOT}/etc/local.d/03-home-setup.start" <<HOOK
#!/bin/bash
# First-boot home provisioning (ecryptfs wiring, stack-code seeding). Self-removes.
[ -x /usr/sbin/${HOME_SETUP_NAME} ] && /usr/sbin/${HOME_SETUP_NAME}
HOOK
    chmod +x "${SYSROOT}/etc/local.d/03-home-setup.start"
fi
# Dockerized stack / mesh-node code templates (compose + runner) — staged for the
# helper to drop into ~/hugmesh-stack at first boot.
if [ "${HOME_SEED_CODE}" != none ] && [ -d "${SHARED_SPECS}/usr/share/hugmesh/stack" ]; then
    mkdir -p "${SYSROOT}/usr/share/hugmesh/stack"
    cp -r "${SHARED_SPECS}/usr/share/hugmesh/stack/." "${SYSROOT}/usr/share/hugmesh/stack/" 2>/dev/null || true
fi
# Self-hosting: bundle the generator source + a regenerate helper so the running
# desktop can build a fresh, customized ISO (hugmesh-regenerate …).
if ${BUNDLE_SOURCE:-false}; then
    info "Bundling generator source -> ${BUNDLE_SOURCE_DIR} (regenerate from the desktop)"
    # Tracked files only (bundle_source_list), root-owned, then the gate over what
    # was staged. Every failure is fatal: a silent `|| true` here once meant an empty
    # or partial bundle nobody noticed.
    _bundle_list="$(mktemp)"
    bundle_source_list "${SCRIPT_DIR}" "${_bundle_list}" || { rm -f "${_bundle_list}"; err "--bundle-source: no trustworthy file list (pass --no-bundle-source)"; exit 1; }
    rm -rf "${SYSROOT}${BUNDLE_SOURCE_DIR}"; mkdir -p "${SYSROOT}${BUNDLE_SOURCE_DIR}"
    # --no-same-owner: the builder runs as root, so the tree is root's, not the uid that
    # owns the checkout (root runs it via hugmesh-regenerate).
    tar -C "${SCRIPT_DIR}" --no-recursion --null --verbatim-files-from \
        -T "${_bundle_list}" -cf - | tar -C "${SYSROOT}${BUNDLE_SOURCE_DIR}" --no-same-owner -xf - \
        || { rm -f "${_bundle_list}"; err "--bundle-source: staging the generator tree failed"; exit 1; }
    install -m 0644 "${_bundle_list}" "${SYSROOT}${BUNDLE_SOURCE_DIR}/${BUNDLE_MANIFEST}"; rm -f "${_bundle_list}"
    bundle_source_gate "${SYSROOT}${BUNDLE_SOURCE_DIR}" || { err "--bundle-source: refusing to build an image that carries the files above"; exit 1; }
    if [ -f "${SHARED_SPECS}/usr/sbin/hugmesh-regenerate" ]; then
        cp "${SHARED_SPECS}/usr/sbin/hugmesh-regenerate" "${SYSROOT}/usr/sbin/hugmesh-regenerate"
        chmod +x "${SYSROOT}/usr/sbin/hugmesh-regenerate"
    fi
else
    # A reused sysroot (--resume, a warm build root) may hold an earlier run's bundle,
    # possibly from before tracked-only staging: never let it ride along ungated.
    rm -rf "${SYSROOT:?}${BUNDLE_SOURCE_DIR}" "${SYSROOT:?}/usr/sbin/hugmesh-regenerate"
fi
# Graphical Calamares installer config + the bridge to install-x86.sh.
# UNAFFILIATED: neutral names (gentoo-calamares-install / gentoo-installer-autostart,
# a "Gentoo Installer" desktop entry, and the gentoo.install= cmdline key emitted by
# the live GRUB entries below) — same functional machinery.
if ${UNAFFILIATED}; then
    CALAMARES_BRIDGE="gentoo-calamares-install"; AUTOSTART_NAME="gentoo-installer-autostart"
    INSTALLER_DESKTOP_TITLE="Gentoo Installer"
else
    CALAMARES_BRIDGE="hugmesh-calamares-install"; AUTOSTART_NAME="hugmesh-installer-autostart"
    INSTALLER_DESKTOP_TITLE="HugMesh Installer"
fi
if ${WANT_CALAMARES:-false}; then
    mkdir -p "${SYSROOT}/etc/calamares/modules" "${SYSROOT}/usr/libexec"
    cp "${SHARED_SPECS}/etc/calamares/settings.conf" "${SYSROOT}/etc/calamares/settings.conf" 2>/dev/null || true
    cp "${SHARED_SPECS}/etc/calamares/modules/shellprocess-install.conf" "${SYSROOT}/etc/calamares/modules/" 2>/dev/null || true
    if [ -f "${SHARED_SPECS}/usr/libexec/hugmesh-calamares-install" ]; then
        cp "${SHARED_SPECS}/usr/libexec/hugmesh-calamares-install" "${SYSROOT}/usr/libexec/${CALAMARES_BRIDGE}"
        chmod +x "${SYSROOT}/usr/libexec/${CALAMARES_BRIDGE}"
    fi
    if ${UNAFFILIATED}; then
        # Re-point the shellprocess module at the renamed bridge + drop the
        # nonexistent-scaffold 'hugmesh' branding component reference.
        sed -i "s|/usr/libexec/hugmesh-calamares-install|/usr/libexec/${CALAMARES_BRIDGE}|" \
            "${SYSROOT}/etc/calamares/modules/shellprocess-install.conf" 2>/dev/null || true
        sed -i 's/^branding: hugmesh$/branding: default/' "${SYSROOT}/etc/calamares/settings.conf" 2>/dev/null || true
    else
        # BRANDED path: settings.conf names 'branding: hugmesh', but
        # app-admin/calamares only installs the stock 'default' component and no
        # 'hugmesh' one exists anywhere — Calamares refuses to start when its
        # branding component is unresolvable, leaving the live ISO's graphical-
        # installer boot entry dead. Generate a minimal valid component from the
        # build identity so the graphical installer always boots. (The
        # unaffiliated arm above instead rewrites the reference to 'default'.)
        grep -q '^branding: hugmesh$' "${SYSROOT}/etc/calamares/settings.conf" \
            || { err "calamares settings.conf drifted: 'branding: hugmesh' line not found (the generated branding component would go unused)"; exit 1; }
        info "Calamares branding: generating component 'hugmesh' (${BRAND_TITLE} ${REL_VERSION})"
        _caldir="${SYSROOT}/usr/share/calamares/branding/hugmesh"
        mkdir -p "${_caldir}"
        # Logo: reuse the desktop-branding assets when they carry one — same
        # precedence as the branding bake below (theme preset -> --branding-dir
        # -> --brand-logo). No bundled theme ships a logo.png yet, so the usual
        # fallback is the embedded placeholder.
        _callogo=""
        [ -n "${BRANDING_THEME}" ] && [ -f "${SPECS_DIR}/branding/themes/${BRANDING_THEME}/logo.png" ] \
            && _callogo="${SPECS_DIR}/branding/themes/${BRANDING_THEME}/logo.png"
        [ -n "${BRANDING_DIR}" ] && [ -f "${BRANDING_DIR}/logo.png" ] && _callogo="${BRANDING_DIR}/logo.png"
        [ -n "${BRAND_LOGO}" ]   && [ -f "${BRAND_LOGO}" ]            && _callogo="${BRAND_LOGO}"
        if [ -n "${_callogo}" ]; then
            cp "${_callogo}" "${_caldir}/logo.png"
        else
            # PLACEHOLDER pending real art: a 1x1 PNG in the sidebar colour
            # (#292F34) — valid PNG, Qt scales it cleanly. Ship a real logo.png
            # in the theme / --branding-dir, or pass --brand-logo, to replace it.
            base64 -d > "${_caldir}/logo.png" <<'CALPNG'
iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGPQ1DcBAAERAI2Hvu38AAAAAElFTkSuQmCC
CALPNG
        fi
        [ -s "${_caldir}/logo.png" ] \
            || { err "calamares branding: logo.png did not stage (empty/missing) — Calamares hard-fails on a missing branding image"; exit 1; }
        # branding.desc: componentName MUST match the directory name, and every
        # referenced image/slideshow file must exist, or Calamares refuses to start.
        cat > "${_caldir}/branding.desc" <<CALDESC
---
# GENERATED at image-assembly time by build-x86-host-stage4.sh from the build
# identity (--brand / --brand-title / --version). Do not hand-edit on the image.
componentName:  hugmesh

welcomeStyleCalamares:   true
welcomeExpandingLogo:    true

strings:
    productName:         "${BRAND_TITLE}"
    shortProductName:    "${BRAND_TITLE}"
    version:             "${REL_VERSION}"
    shortVersion:        "${REL_VERSION}"
    versionedName:       "${BRAND_TITLE} ${REL_VERSION}"
    shortVersionedName:  "${BRAND} ${REL_VERSION}"
    bootloaderEntryName: "${BRAND_TITLE}"
    productUrl:          "https://${CLUSTER_DOMAIN}/"
    supportUrl:          "https://${CLUSTER_DOMAIN}/"
    knownIssuesUrl:      "https://${CLUSTER_DOMAIN}/"
    releaseNotesUrl:     "https://${CLUSTER_DOMAIN}/"

images:
    productLogo:         "logo.png"
    productIcon:         "logo.png"
    productWelcome:      "logo.png"

slideshow:               "show.qml"
slideshowAPI:            2

style:
    sidebarBackground:    "#292F34"
    sidebarText:          "#FFFFFF"
    sidebarTextSelect:    "#292F34"
    sidebarTextHighlight: "#D35400"
CALDESC
        # Minimal static slideshow: one branded slide (slideshow API 2).
        cat > "${_caldir}/show.qml" <<CALQML
/* GENERATED by build-x86-host-stage4.sh — single static branded slide. */
import QtQuick 2.5

Rectangle {
    anchors.fill: parent
    color: "#292F34"
    Column {
        anchors.centerIn: parent
        spacing: 12
        Text {
            anchors.horizontalCenter: parent.horizontalCenter
            color: "#FFFFFF"; font.pixelSize: 36; font.bold: true
            text: "${BRAND_TITLE}"
        }
        Text {
            anchors.horizontalCenter: parent.horizontalCenter
            color: "#C0C6CC"; font.pixelSize: 16
            text: "Installing ${BRAND_TITLE} ${REL_VERSION}"
        }
    }
    // Slideshow API 2 hooks (called by Calamares; static slide = no-ops).
    function onActivate() { }
    function onLeave() { }
}
CALQML
    fi
fi
# Live-session installer autostart (reads ${INSTALL_CMDLINE_KEY}= from the GRUB entry).
if [ "${INSTALLER_UI:-cli}" != cli ] || ${WANT_CALAMARES:-false}; then
    if [ -f "${SHARED_SPECS}/usr/bin/hugmesh-installer-autostart" ]; then
        cp "${SHARED_SPECS}/usr/bin/hugmesh-installer-autostart" "${SYSROOT}/usr/bin/${AUTOSTART_NAME}"
        chmod +x "${SYSROOT}/usr/bin/${AUTOSTART_NAME}"
        if ${UNAFFILIATED}; then
            grep -q 'hugmesh\.install=' "${SYSROOT}/usr/bin/${AUTOSTART_NAME}" \
                || { err "hugmesh-installer-autostart drifted: hugmesh.install= key not found (unaffiliated rename would break silently)"; exit 1; }
            sed -i "s/hugmesh\.install=/${INSTALL_CMDLINE_KEY}=/g" "${SYSROOT}/usr/bin/${AUTOSTART_NAME}"
        fi
        mkdir -p "${SYSROOT}/etc/xdg/autostart"
        cat > "${SYSROOT}/etc/xdg/autostart/${AUTOSTART_NAME%-autostart}.desktop" <<DESK
[Desktop Entry]
Type=Application
Name=${INSTALLER_DESKTOP_TITLE}
Exec=${AUTOSTART_NAME}
X-GNOME-Autostart-enabled=true
NoDisplay=true
DESK
    fi
fi

# ── Desktop branding bake (boot screen / login / wallpaper / colours) ─────────
# Resolve --theme preset + --branding-dir + individual file overrides into ONE
# staging dir (later sources win), copy it into the image, and let hugmesh-
# branding bake the static pieces from the host into the sysroot (GRUB background,
# lightdm greeter background, /etc/skel + per-user colour scheme/accent, and the
# in-session wallpaper autostart). The same tool re-themes the running desktop
# later, UNLESS --brand-locked drops the lock. Applies to EVERY desktop image
# (standalone OR tailnet client; any installer front-end).
# Branding flags only apply to desktop (ROLE_CLIENT) images; warn if set on a server role.
if ! ${ROLE_CLIENT} && branding_requested; then
    warn "branding flags given for a non-desktop role (${ROLE}); branding applies to desktop images only — ignoring."
fi
if ${ROLE_CLIENT} && branding_requested; then
    banner "Branding desktop image (theme=${BRANDING_THEME:-none} locked=${BRAND_LOCKED})"
    _bd="$(mktemp -d)"
    # 1) named preset (lowest precedence) — specs-x86/branding/themes/<name>/
    if [ -n "${BRANDING_THEME}" ]; then
        _tdir="${SPECS_DIR}/branding/themes/${BRANDING_THEME}"
        [ -d "${_tdir}" ] || { err "unknown --theme '${BRANDING_THEME}' (looked in ${_tdir})"; exit 1; }
        cp -r "${_tdir}/." "${_bd}/"
    fi
    # 2) whole brand dir (overlays the preset)
    if [ -n "${BRANDING_DIR}" ]; then
        [ -d "${BRANDING_DIR}" ] || { err "--branding-dir not found: ${BRANDING_DIR}"; exit 1; }
        cp -r "${BRANDING_DIR}/." "${_bd}/"
    fi
    # 3) individual file overrides (highest precedence). err() is non-fatal, so make
    #    a bad path FATAL explicitly — otherwise a typo'd asset would ship unbranded.
    [ -n "${BRAND_WALLPAPER}" ]    && { [ -f "${BRAND_WALLPAPER}" ]    || { err "--wallpaper not found: ${BRAND_WALLPAPER}"; exit 1; };       cp "${BRAND_WALLPAPER}"    "${_bd}/wallpaper.png"; }
    [ -n "${BRAND_GRUB_BG}" ]      && { [ -f "${BRAND_GRUB_BG}" ]      || { err "--grub-background not found: ${BRAND_GRUB_BG}"; exit 1; };   cp "${BRAND_GRUB_BG}"      "${_bd}/grub-background.png"; }
    [ -n "${BRAND_LOGIN_BG}" ]     && { [ -f "${BRAND_LOGIN_BG}" ]     || { err "--login-background not found: ${BRAND_LOGIN_BG}"; exit 1; }; cp "${BRAND_LOGIN_BG}"     "${_bd}/login-background.png"; }
    [ -n "${BRAND_LOGO}" ]         && { [ -f "${BRAND_LOGO}" ]         || { err "--brand-logo not found: ${BRAND_LOGO}"; exit 1; };          cp "${BRAND_LOGO}"         "${_bd}/logo.png"; }
    [ -n "${BRAND_COLOR_SCHEME}" ] && { [ -f "${BRAND_COLOR_SCHEME}" ] || { err "--color-scheme not found: ${BRAND_COLOR_SCHEME}"; exit 1; }; cp "${BRAND_COLOR_SCHEME}" "${_bd}/colors.colors"; }
    [ -n "${BRAND_GRUB_THEME}" ]   && { [ -d "${BRAND_GRUB_THEME}" ]   || { err "--grub-theme dir not found: ${BRAND_GRUB_THEME}"; exit 1; }; rm -rf "${_bd}/grub-theme"; cp -r "${BRAND_GRUB_THEME}" "${_bd}/grub-theme"; }
    # 3b) UNAFFILIATED: close the --brand-logo back door and neutralize the TEXT
    #     assets. --brand-logo/--brand-locked are hard conflicts for this role (see
    #     the UNAFFILIATED fold above), but a --theme preset dir carries its own
    #     logo.png (specs-x86/branding/themes/*/logo.png — the accent hexagon MARK
    #     rendered by scripts/gen-branding-themes.py render_logo), and so may a
    #     --branding-dir. apply_dir() installs it as ${SHARE_DIR}/logo.png and
    #     apply_login_background() wires it as the lightdm greeter's
    #     default-user-image, i.e. the mark would appear on the login screen of an
    #     image that is not allowed to carry one. Drop it here rather than weaken
    #     the flag check: the flag conflict and this removal are the same rule.
    #
    #     brand.conf and colors.colors are plain KEY=VALUE/INI text that the preset
    #     ships with HugMesh literals baked in ("# HugMesh premade branding theme:
    #     dark", COLOR_SCHEME_NAME=HugMesh Dark, Name=HugMesh Dark). They are copied
    #     verbatim into the image, so they leak the name even though no HugMesh
    #     machinery is present. Rewrite BOTH with the same substitution so the
    #     kdeglobals ColorScheme value keeps matching the .colors file's Name= (KDE
    #     selects a scheme by that Name, not by the filename) — rewriting only one
    #     of the two would silently give every user an unresolvable scheme name.
    if ${UNAFFILIATED}; then
        rm -f "${_bd}/logo.png"
        for _txt in brand.conf colors.colors; do
            [ -f "${_bd}/${_txt}" ] || continue
            sed -i -e 's|hugmesh-branding|branding|g' \
                   -e 's|HugMesh|Gentoo|g' \
                   -e 's|hugmesh|gentoo|g' "${_bd}/${_txt}"
        done
    fi
    # 4) brand.conf — preset's values first (already copied), then identity + accent
    #    override (a later assignment of the same key wins: _load_brand_conf keeps the
    #    LAST one, exactly as dot-sourcing used to).
    #
    #    EMIT WHAT THE READER PARSES — NOT `printf %q`. THE READER IS NOT A SHELL.
    #    The applier reads this file with the strict parser headed
    #    "brand.conf loader (STRICT KEY=VALUE — never dot-source)" at
    #    specs/usr/sbin/hugmesh-branding:83; its _load_brand_conf (:102-128) strips ONE
    #    layer of matching surrounding quotes and then takes the value LITERALLY — it
    #    never unescapes a backslash. `printf %q` escapes a space as `\ ` and a leading
    #    `#` as `\#`, and those escapes SURVIVE the read.
    #    MEASURED before this fix, running the REAL applier over a staged sysroot with
    #    BRAND_TITLE="Gentoo Linux" / ACCENT_COLOR="#4d7fd6":
    #      etc/default/grub                         GRUB_DISTRIBUTOR="Gentoo\ Linux"
    #      boot/grub/themes/*/theme.txt             title-text: "Gentoo\ Linux"
    #                                               text = "Gentoo\ Linux — booting ..."
    #      usr/share/wallpapers/*/metadata.desktop  Name=Gentoo\ Linux
    #      [branding] WARNING: invalid accent '\#4d7fd6'; using default #1f6feb
    #    i.e. the BOOT SCREEN read "Gentoo\ Linux" on the operator's unaffiliated image
    #    (and "HugMesh\ Systems" on every branded image ever built), and the operator's
    #    --accent-color was silently DISCARDED — _norm_accent rejects `\#4d7fd6` and
    #    falls back to the stock blue.
    #    The spelling the reader round-trips is KEY="<literal>": one layer of double
    #    quotes, which it strips. That matches the preset brand.conf files
    #    scripts/gen-branding-themes.py writes and the loader's own documented example
    #    (`BRAND_TITLE="Acme Corp"`).
    #    %q's stated job — "a dot-sourced file can never execute injected code" — died
    #    with the dot-source; the strict parser cannot execute anything by construction.
    #    The up-front validators (_validate_slug for BRAND, _validate_title for
    #    BRAND_TITLE, the #RRGGBB case for the accent) already forbid every character
    #    that could break out of the line, and _brand_conf_kv re-asserts that AT THE
    #    SINK so a future value source cannot corrupt the file quietly.
    #    tests/build-matrix/check.sh's BCF bucket feeds a staged brand.conf through the
    #    applier's OWN _load_brand_conf and fails on a surviving backslash, so writer
    #    and reader cannot drift apart again.
    _brand_conf_kv() {   # KEY VALUE -> one strict KEY="VALUE" line the applier can read
        case "$2" in
            *[\"\\]*|*$'\n'*)
                err "brand.conf value for $1 contains a quote, backslash or newline ('$2') — the strict KEY=VALUE reader cannot round-trip it; refusing to bake a corrupt brand.conf"
                exit 1 ;;
        esac
        printf '%s="%s"\n' "$1" "$2"
    }
    {
        echo "# appended by build-x86-host-stage4.sh"
        echo "# Read as strict KEY=VALUE by ${BRANDING_APPLIER_NAME} (never sourced)."
        _brand_conf_kv BRAND_NAME  "${BRAND}"
        _brand_conf_kv BRAND_TITLE "${BRAND_TITLE}"
        # trailing `&&`: an empty accent means "keep the preset's / the applier's default".
        # Left operand of a && list, so its non-zero status is exempt from `set -e`.
        [ -n "${BRAND_ACCENT}" ] && _brand_conf_kv ACCENT_COLOR "${BRAND_ACCENT}"
    } >> "${_bd}/brand.conf"
    # stage assets + canonical brand.conf into the image (${BRAND_CONF_DIR} is
    # /etc/hugmesh for a branded build and /etc/gentoo for an unaffiliated one)
    mkdir -p "${SYSROOT}${BRAND_CONF_DIR}/branding"
    cp -r "${_bd}/." "${SYSROOT}${BRAND_CONF_DIR}/branding/" 2>/dev/null || true
    cp "${_bd}/brand.conf" "${SYSROOT}${BRAND_CONF_DIR}/brand.conf" 2>/dev/null || true
    # copy the applier under its per-affiliation name, then bake static pieces into the
    # sysroot FROM THE HOST.
    cp "${SHARED_SPECS}/usr/sbin/hugmesh-branding" "${SYSROOT}/usr/sbin/${BRANDING_APPLIER_NAME}"
    chmod +x "${SYSROOT}/usr/sbin/${BRANDING_APPLIER_NAME}"
    if ${UNAFFILIATED}; then
        # Neutralize the STAGED COPY's internal literals — same technique, and the same
        # fail-loudly-on-drift guard, as the hugmesh-home-setup rename above. Every
        # anchor below is the sole reason one of the sed rules exists; if the applier
        # is refactored and an anchor disappears, the rule would match nothing and the
        # rename would break SILENTLY (a /usr/sbin/branding that still writes
        # /etc/hugmesh, or a greeter pointed at /usr/share/hugmesh/branding that the
        # image does not contain). Fail the build instead.
        _bapp="${SYSROOT}/usr/sbin/${BRANDING_APPLIER_NAME}"
        for _anchor in \
            'BRAND_ETC="${ROOT}/etc/hugmesh"' \
            'SHARE_DIR="${ROOT}/usr/share/hugmesh/branding"' \
            'SHARE_DIR_REAL=/usr/share/hugmesh/branding' \
            'GRUB_BG_REAL=/boot/grub/hugmesh-background.png' \
            'GRUB_THEME_DIR_REAL=/boot/grub/themes/hugmesh' \
            'COLORSCHEME_DST="${ROOT}/usr/share/color-schemes/HugMesh.colors"' \
            '/usr/share/wallpapers/HugMesh' \
            'X-KDE-PluginInfo-Name=HugMesh' \
            'BRAND_NAME=hugmesh' \
            'BRAND_TITLE="HugMesh Systems"' \
            'COLOR_SCHEME_NAME="HugMesh"' \
            'HugMesh Regular' \
            'Name=HugMesh branding' \
            '.hugmesh-branding-applied' \
            '${ROOT}/usr/sbin/hugmesh-branding' \
            'HUGMESH_BRANDING_ROOT' \
            'HUGMESH_BRANDING_BUILD'; do
            grep -qF "${_anchor}" "${_bapp}" \
                || { err "hugmesh-branding drifted: anchor not found -> ${_anchor} (the unaffiliated rename would break silently)"; exit 1; }
        done
        # Order matters: the specific PATH rules run before the generic tool-name rule,
        # so '/boot/grub/hugmesh-background.png' is renamed as a path and never as a
        # fragment. There is deliberately NO blanket s/HugMesh/…/ — 'HugMesh Systems'
        # (title), 'HugMesh Regular' (GRUB font), 'HugMesh.colors' (path) and
        # 'HugMesh branding' (autostart Name=) each need a DIFFERENT replacement.
        # 's|hugmesh-branding|branding|g' is safe as one blanket rule because every
        # occurrence — /usr/sbin path, autostart .desktop name, Exec=, the
        # ~/.config/.hugmesh-branding-applied stamp, the usage block and the log
        # sentences ("run 'hugmesh-branding session-apply'") — wants the identical
        # replacement: they all name the SAME tool, which really is renamed.
        sed -i \
            -e "s|/usr/share/hugmesh/branding|${BRAND_SHARE_REAL}|g" \
            -e "s|/etc/hugmesh|${BRAND_CONF_DIR}|g" \
            -e "s|/boot/grub/hugmesh-background.png|/boot/grub/${BRAND_GRUB_BG_NAME}|g" \
            -e "s|/boot/grub/themes/hugmesh|/boot/grub/themes/${BRAND_GRUB_THEME_NAME}|g" \
            -e "s|/usr/share/color-schemes/HugMesh.colors|/usr/share/color-schemes/${BRAND_COLORSCHEME_FILE}|g" \
            -e "s|/usr/share/wallpapers/HugMesh|/usr/share/wallpapers/${BRAND_WALLPAPER_PKG}|g" \
            -e "s|X-KDE-PluginInfo-Name=HugMesh|X-KDE-PluginInfo-Name=${BRAND_WALLPAPER_PKG}|g" \
            -e 's|^BRAND_NAME=hugmesh$|BRAND_NAME=gentoo|' \
            -e 's|BRAND_TITLE="HugMesh Systems"|BRAND_TITLE="Gentoo Linux"|' \
            -e 's|COLOR_SCHEME_NAME="HugMesh"|COLOR_SCHEME_NAME="Gentoo"|' \
            -e 's|HugMesh Regular|Gentoo Regular|g' \
            -e 's|Name=HugMesh branding|Name=Desktop branding|' \
            -e "s|hugmesh-branding|${BRANDING_APPLIER_NAME}|g" \
            -e "s|HUGMESH_BRANDING_|${BRAND_ENV_PREFIX}_|g" \
            "${_bapp}"
        # Residual check: catches a literal a FUTURE applier revision adds that no rule
        # above knows about (the anchor loop only proves the rules we HAVE still bite).
        if grep -n -i 'hugmesh' "${_bapp}"; then
            err "unaffiliated branding applier still contains HugMesh literals (listed above) — add a rename rule for each before shipping this image"; exit 1
        fi
    fi
    # Bake from the STAGED copy, not from ${SHARED_SPECS}: on an unaffiliated build the
    # staged copy is the rewritten one, and baking from the pristine spec would write
    # /etc/hugmesh + /boot/grub/hugmesh-background.png straight back into the sysroot.
    # For a branded build the two files are byte-identical (the cp above), so this is a
    # no-op there. One consequence, harmless and pre-guarded: the applier's
    # install_session_autostart() does `install -D "$0" .../usr/sbin/<name>`, which is
    # now source==destination and fails with "same file" — it already carries
    # `2>/dev/null || true`, and the file it would have written is the one already there.
    env "${BRAND_ENV_PREFIX}_ROOT=${SYSROOT}" "${BRAND_ENV_PREFIX}_BUILD=1" \
        bash "${SYSROOT}/usr/sbin/${BRANDING_APPLIER_NAME}" apply "${SYSROOT}${BRAND_CONF_DIR}/branding" \
        || warn "branding bake reported a problem (continuing)"
    if ${BRAND_LOCKED}; then : > "${SYSROOT}${BRAND_CONF_DIR}/branding.lock"; info "Branding LOCKED (users cannot re-theme this image)"; fi
    # first-boot hook: re-apply on the real system so the INSTALLED grub.cfg picks up
    # the background (the build-time host run has no grub.cfg / block devices).
    # The heredoc is UNQUOTED so ${BRANDING_APPLIER_NAME}/${BRAND_CONF_DIR} are baked in
    # at BUILD time; \$0 is escaped so it survives into the hook and is expanded at RUN
    # time by the hook itself (that is the self-removal, and it must not resolve to the
    # builder's own $0). Same trick as the 03-home-setup.start hook above.
    cat > "${SYSROOT}/etc/local.d/04-branding.start" <<HOOK
#!/bin/bash
# First-boot: finish branding on the real system (regenerate grub.cfg with the brand
# background). Idempotent; self-removes after a clean run.
[ -x /usr/sbin/${BRANDING_APPLIER_NAME} ] && /usr/sbin/${BRANDING_APPLIER_NAME} apply ${BRAND_CONF_DIR}/branding && rm -f "\$0"
HOOK
    chmod +x "${SYSROOT}/etc/local.d/04-branding.start"
    # hand the resolved GRUB background + theme to the live-ISO builder (boot-screen brand)
    brand_grub_staged_scan
    rm -rf "${_bd}"
    info "Branding baked into ${BRAND_CONF_DIR}/branding: $(ls "${SYSROOT}${BRAND_CONF_DIR}/branding" 2>/dev/null | tr '\n' ' ')"
fi

# ── Egress VPN (NetworkManager) staging ──────────────────────────────────────
# Drop the admin's egress conf into the image + the hugmesh-egress-vpn tool; first
# boot imports it into NetworkManager (NM must be running, so this is a boot hook, not
# a build-time bake). Split-tunnel keeps the tailnet + LAN direct. --egress-vpn-locked
# makes a managed node: autoconnect + user cannot remove (an NM dispatcher re-asserts).
if ! ${ROLE_CLIENT} && [ -n "${EGRESS_VPN_FILE}" ]; then
    warn "--egress-vpn given for a non-desktop role (${ROLE}); egress VPN is a desktop/tailnet-node feature — ignoring."
fi
if ${ROLE_CLIENT} && [ -n "${EGRESS_VPN_FILE}" ]; then
    [ -f "${EGRESS_VPN_FILE}" ] || { err "--egress-vpn file not found: ${EGRESS_VPN_FILE}"; exit 1; }
    banner "Staging egress VPN (locked=${EGRESS_VPN_LOCKED})"
    mkdir -p "${SYSROOT}/etc/hugmesh/egress"
    cp "${EGRESS_VPN_FILE}" "${SYSROOT}/etc/hugmesh/egress/$(basename "${EGRESS_VPN_FILE}")"
    chmod 600 "${SYSROOT}/etc/hugmesh/egress/"* 2>/dev/null || true
    cp "${SHARED_SPECS}/usr/sbin/hugmesh-egress-vpn" "${SYSROOT}/usr/sbin/hugmesh-egress-vpn"; chmod +x "${SYSROOT}/usr/sbin/hugmesh-egress-vpn"
    if ${EGRESS_VPN_LOCKED}; then : > "${SYSROOT}/etc/hugmesh/egress/locked"; info "Egress VPN LOCKED (managed node: user cannot remove)"; fi
    # first-boot import (NM is up by the time local.d runs); bring it up if locked.
    cat > "${SYSROOT}/etc/local.d/05-egress-vpn.start" <<'HOOK'
#!/bin/bash
# First-boot: import the egress VPN into NetworkManager. Self-removes ONLY on a
# successful import, so an NM-not-ready race on first boot retries next boot instead
# of permanently losing the connection.
if [ -x /usr/sbin/hugmesh-egress-vpn ]; then
    if /usr/sbin/hugmesh-egress-vpn import; then
        [ -e /etc/hugmesh/egress/locked ] && /usr/sbin/hugmesh-egress-vpn up || true
        rm -f "$0"
    fi
fi
HOOK
    chmod +x "${SYSROOT}/etc/local.d/05-egress-vpn.start"
    # When locked, re-assert on every NM connectivity change so a deleted connection
    # comes back (defense-in-depth alongside the tool's refuse-when-locked).
    if ${EGRESS_VPN_LOCKED}; then
        mkdir -p "${SYSROOT}/etc/NetworkManager/dispatcher.d"
        cat > "${SYSROOT}/etc/NetworkManager/dispatcher.d/90-hugmesh-egress" <<'DISP'
#!/bin/bash
# Re-assert the locked egress VPN whenever NetworkManager signals a change.
[ -x /usr/sbin/hugmesh-egress-vpn ] && /usr/sbin/hugmesh-egress-vpn ensure || true
DISP
        chmod +x "${SYSROOT}/etc/NetworkManager/dispatcher.d/90-hugmesh-egress"
        # polkit: on a managed node, only wheel (admins) may modify/delete SYSTEM NM
        # connections — so a non-admin user cannot remove the locked egress via nmcli or
        # the network applet (the tool's refuse-when-locked + the dispatcher re-assert
        # are the other two layers). enable-disable/network-control stay open so the
        # user can still use Wi-Fi etc.
        mkdir -p "${SYSROOT}/etc/polkit-1/rules.d"
        cat > "${SYSROOT}/etc/polkit-1/rules.d/49-hugmesh-egress-lock.rules" <<'POLKIT'
// HugMesh managed egress node: restrict modification/deletion of system-wide
// NetworkManager connections to administrators (wheel). Baked only with --egress-vpn-locked.
polkit.addRule(function(action, subject) {
    if (subject.isInGroup("wheel")) { return polkit.Result.YES; }
    switch (action.id) {
        case "org.freedesktop.NetworkManager.settings.modify.system":
            return polkit.Result.NO;
    }
});
POLKIT
    fi
    info "Egress VPN staged: $(basename "${EGRESS_VPN_FILE}") (import at first boot)"
fi

# First-boot grow policy (read by the growroot service). Default "fill" => the
# root expands to fill the whole USB/SSD/NVMe on first boot; --grow none keeps the
# compact flashed layout; --grow <size> caps the root filesystem. A copy is also
# dropped on the ESP in build_img so it can be edited per-device after a flash.
write_growfs_conf "${SYSROOT}/etc/growfs.conf"

# Cluster GitOps payload + role markers.
# UNAFFILIATED: no /etc/hugmesh marker tree at all — every consumer of these
# markers (keys-provision, hugmesh-update, provision-time tooling) is platform
# machinery this image does not carry. The one FUNCTIONAL conf (home.conf) is
# written to the neutral /etc/gentoo/ above instead.
if ! ${UNAFFILIATED}; then
mkdir -p "${SYSROOT}/etc/hugmesh" "${SYSROOT}/var/lib/hugmesh"
echo "${ROLE}"           > "${SYSROOT}/etc/hugmesh/role"
echo "${CLUSTER_DOMAIN}" > "${SYSROOT}/etc/hugmesh/cluster-domain"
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
# from when the KEYS manifest has no .vault block. "" = byte no-op; client = warn.
bake_vault_conf
else
# UNAFFILIATED builds have no /etc/hugmesh tree at all, so vault.conf is not baked
# and bake_vault_conf's client-role warn can never fire. Say so out loud: the rest of
# this change is loud-harmless-no-op, and a silently dropped --vault-addr is the one
# shape an operator cannot tell from a working one.
[ -z "${VAULT_ADDR}" ] || warn "--vault-addr given for an --unaffiliated build; that image carries no /etc/hugmesh marker tree and joins no cluster — ignoring."
fi   # ! UNAFFILIATED (marker tree)
# Orchestration superdomain (WS-SUPER-B): bake the mesh plane's MagicDNS suffix so the
# image RECORDS the plane it belongs to. Self-contained brand-etc fold like secureboot
# (SB_ETC_DIR): affiliated -> /etc/hugmesh, unaffiliated -> /etc/gentoo. Only ever set
# on a MESH build (the Studio's gate), and an unaffiliated desktop is standalone and never
# mesh, so the /etc/gentoo branch is belt-and-braces. This is the AUTHORITATIVE on-image
# bake; the KEYS/provision channel remains the secret side.
if [ -n "${SUPERDOMAIN}" ]; then
    if ${UNAFFILIATED}; then _sd_etc="/etc/gentoo"; else _sd_etc="/etc/hugmesh"; fi
    mkdir -p "${SYSROOT}${_sd_etc}"
    echo "${SUPERDOMAIN}" > "${SYSROOT}${_sd_etc}/superdomain"
    info "Baked orchestration superdomain -> ${_sd_etc}/superdomain (${SUPERDOMAIN})"
fi
# Per-domain IdP choice (#509): /etc/hugmesh/domain-idp, own domains only; absent otherwise.
domain_idp_bake "${SYSROOT}/etc/hugmesh"
# Go live when ready (#1201): /etc/hugmesh/domain-go-live; absent without --domain-go-live.
domain_golive_bake "${SYSROOT}/etc/hugmesh"
# Extra trust anchors (#588): /usr/local/share/ca-certificates + the current bundle.
trust_ca_bake "${SYSROOT}"
if ${UNAFFILIATED}; then
    info "Unaffiliated desktop: no marker tree, no cluster payload, no identity tie."
elif ${ROLE_CLIENT}; then
    # CLIENT (person device): bake the FD-08 person-role + domain tie and SKIP the
    # whole k8s/ArgoCD cluster GitOps tree — a client is a desktop, not a node. The
    # Casdoor binding + multi-domain tie are applied at first boot by keys-provision
    # (provision_desktop_governance) from the KEYS USB. See docs/CLIENT-IMAGES.md.
    echo "${PERSON_ROLE}" > "${SYSROOT}/etc/hugmesh/identity-role"
    { for d in ${DOMAINS//,/ }; do echo "${d}"; done; } > "${SYSROOT}/etc/hugmesh/domains"
    echo "${DESKTOP}"     > "${SYSROOT}/etc/hugmesh/desktop-weight"
    if ${STANDALONE}; then
        # STANDALONE desktop: a self-contained personal workstation. Bake the marker
        # so keys-provision + firstboot SKIP all Casdoor/OIDC/mesh provisioning and a
        # normal LOCAL USER logs in with the build-set password (no domain/SSO tie).
        echo "true" > "${SYSROOT}/etc/hugmesh/standalone"
        info "Standalone desktop: local user '${DEFAULT_USER}', no SSO/mesh/domain tie."
    fi
    # Login-side unlock factor markers (enrolled at first login; the device must be
    # present). Boot-side factors are handled by the installer (LUKS keyslots).
    [ "${UNLOCK_KEYFILE}" = "login" ] && { echo "keyfile" > "${SYSROOT}/etc/hugmesh/unlock-login"; info "Login factor: keyfile (enroll at first login)."; }
    [ "${UNLOCK_YUBIKEY}" = "login" ] && { echo "yubikey" > "${SYSROOT}/etc/hugmesh/unlock-login"; info "Login factor: YubiKey/pam_u2f (run pamu2fcfg at first login)."; }
    # superadmin field device (FD-04/FD-06): require a SEPARATE device password set at
    # first boot from a salted+hashed value on the KEYS USB (NEVER baked into the image
    # — mirrors the Casdoor superadmin-seed custody). The marker tells keys-provision's
    # provision_device_password() to enforce it. Standalone has no superadmin/Casdoor
    # concept, so it never sets this. See docs/CLIENT-IMAGES.md.
    if [ "${PERSON_ROLE}" = "superadmin" ] && ! ${STANDALONE}; then
        : > "${SYSROOT}/etc/hugmesh/device-password-required"
        info "Client device: superadmin variant — device password REQUIRED at first boot (hash from KEYS, not baked)"
    fi
    info "Client device: person-role=${PERSON_ROLE} domains='${DOMAINS:-<provision-time>}' desktop=${DESKTOP} (no k8s cluster payload)"
    rebrand_sysroot       # still rebrand markers/desktop configs hugmesh.net -> ${CLUSTER_DOMAIN}
    apply_idp_external    # I6.3: idp.conf + issuer/JWKS re-point on the /etc/hugmesh side (no cluster tree here); casdoor default = no-op
else
    cp -r "${SHARED_SPECS}/cluster" "${SYSROOT}/var/lib/hugmesh/cluster"
    # Only parameterize the games host URLs when games is actually selected; when
    # games is opt-out (default) gate_optional_services prunes it below anyway.
    case " ${OPTIONAL_SERVICES} " in
        *" games "*) parameterize_games_domain ;;  # rewrite .games -> ${GAMES_DOMAIN} (BEFORE rebrand; fixes games OIDC iss on the subdomain default)
    esac
    gate_env_apps             # prune ENV-specific ArgoCD apps from the baked copy
    bake_host_firewall        # Layer 3: host nftables backstop for RELEASE_STATE (independent of gate_env_apps' K8s-manifest layer)
    gate_optional_services    # prune OPTIONAL services (akkoma/tuwunel/phpbb/games) not in OPTIONAL_SERVICES
    gate_backing_services     # MANAGED backing services: prune in-mesh datastore + repoint consumer at hosted endpoint (empty selection = no-op)
    rebrand_sysroot           # rewrites hugmesh.net -> ${CLUSTER_DOMAIN} (incl. lan-dns/cloudflared/games)
    apply_idp_external        # I6.3: AFTER rebrand — idp.conf bake + issuer/JWKS rewrite + Casdoor-app gating + README-IDP.md; casdoor default = no-op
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
fi

# Identity, locale, CNI dirs
echo "${HOSTNAME}" > "${SYSROOT}/etc/hostname"
mkdir -p "${SYSROOT}/etc/conf.d"; echo "hostname=\"${HOSTNAME}\"" > "${SYSROOT}/etc/conf.d/hostname"

# Serial-console getty: the amd64 stage3 ships the ttyS0 agetty line COMMENTED (PC
# default = VGA), so headless x86 nodes had NO serial login prompt — unlike the
# aarch64 stage3, which ships ttyAMA0 active. Activate ttyS0 at 115200 (matching the
# grub console=ttyS0,115200) for serial-console parity with the Pi images and so a
# headless node can be logged in over a serial/hypervisor console, not just SSH.
if grep -qE '^#\s*s0:12345:respawn:/sbin/agetty -L [0-9]+ ttyS0 ' "${SYSROOT}/etc/inittab" 2>/dev/null; then
    sed -i -E 's|^#\s*(s0:12345:respawn:/sbin/agetty -L )[0-9]+( ttyS0 vt100)|\1115200\2|' "${SYSROOT}/etc/inittab"
    info "Activated ttyS0 serial getty (115200) in /etc/inittab for serial-console access"
fi
# SELinux on the live overlay: pid 1 has just loaded the policy, and dracut already
# copied paths up (and made the overlay root) with no policy to honour, so they are
# tmpfs_t and every confined domain is denied { search } on "/". The first sysinit line
# relabels exactly the upper layer; a disk root is a no-op. See the script's header.
install -D -m 0755 "${SHARED_SPECS}/usr/libexec/live-overlay-relabel" "${SYSROOT}/usr/libexec/live-overlay-relabel"
if ! grep -q '^lr::sysinit:/usr/libexec/live-overlay-relabel$' "${SYSROOT}/etc/inittab"; then
    sed -i 's|^si::sysinit:|lr::sysinit:/usr/libexec/live-overlay-relabel\nsi::sysinit:|' "${SYSROOT}/etc/inittab"
fi
_lr="$(grep -n '^lr::sysinit:' "${SYSROOT}/etc/inittab" | head -1 | cut -d: -f1)"; _si="$(grep -n '^si::sysinit:' "${SYSROOT}/etc/inittab" | head -1 | cut -d: -f1)"
[ -n "${_lr}" ] && [ -n "${_si}" ] && [ "${_lr}" -lt "${_si}" ] \
    || { err "/etc/inittab: live-overlay-relabel is not the sysinit line before OpenRC (lr=${_lr:-none} si=${_si:-none})"; exit 1; }
echo "${TIMEZONE}" > "${SYSROOT}/etc/timezone"
echo "en_US.UTF-8 UTF-8" > "${SYSROOT}/etc/locale.gen"
# CNI + keys-provision state dirs are platform machinery — none on unaffiliated.
${UNAFFILIATED} || mkdir -p "${SYSROOT}/opt/cni/bin" "${SYSROOT}/etc/cni/net.d" "${SYSROOT}/var/lib/keys-provision"

# Runlevels. growroot expands the ext4 root to fill the medium on first boot and
# orders itself before keys-provision (so provisioning sees the full disk).
# headscale (identity/mesh control server) runs only on the pki / omnibus nodes;
# worker roles (backend/frontend/backend-gpu) reach the mesh as a tailscale client.
mkdir -p "${SYSROOT}/etc/runlevels/default"
if ${ROLE_CLIENT}; then
    # CLIENT desktop: NO containerd/kubelet/headscale (not a k8s node). Add the
    # desktop session stack: dbus + elogind (seat/login) + display-manager (lightdm).
    # UNAFFILIATED additionally drops keys-provision (KEYS-USB fleet provisioning —
    # platform machinery; the local user is created by the firstboot script instead).
    if ${UNAFFILIATED}; then
        SVCS=(sshd NetworkManager cronie haveged growroot auditd local chronyd dbus elogind display-manager)
    else
        SVCS=(sshd NetworkManager cronie haveged growroot keys-provision auditd local chronyd dbus elogind display-manager)
        # Opt-in auto-update oneshot (client array): plumbing, default-off poller.
        SVCS+=(hugmesh-update)
    fi
    # gui-libs/display-manager-init's /etc/init.d/display-manager reads this to decide
    # WHICH DM to launch; lightdm ships no OpenRC service. Without it the service falls
    # back to xdm and the image boots to a bare console (mirrors the frite fix).
    mkdir -p "${SYSROOT}/etc/conf.d"
    echo 'DISPLAYMANAGER="lightdm"' > "${SYSROOT}/etc/conf.d/display-manager"
    # lightdm needs a greeter + a default session wired explicitly: with only
    # lightdm-gtk-greeter installed the stock greeter-session (example-gtk-gnome) is
    # absent → blank greeter. Thin = openbox, full = xfce. Written pre-emerge so
    # CONFIG_PROTECT keeps it over the package default (same pattern as frite).
    # thin = LXDE (lxsession: openbox WM + lxpanel + pcmanfm — the turnkey LXDE-lite
    # stack in packages-desktop.list), full = xfce. Both ship an /usr/share/xsessions
    # .desktop of that name.
    # thin = LXDE, full = xfce, capable = KDE Plasma (X11 session 'plasmax11').
    # The greeter still lists every installed session, so this is just the default.
    _user_session="LXDE"; [ "${DESKTOP}" = "full" ] && _user_session="xfce"
    ${CAPABLE} && _user_session="plasmax11"
    # Touchpads: libinput leaves tap-to-click, natural scrolling off and palm/typing
    # protection to the desktop environment; LXDE/openbox/lightdm set none, so a bare
    # touchpad would not tap. Match every libinput touchpad (PS/2, I2C-HID, USB, Bluetooth
    # incl. Logitech T650/T651 over HID++) and turn the expected laptop defaults on.
    mkdir -p "${SYSROOT}/etc/X11/xorg.conf.d"
    cat > "${SYSROOT}/etc/X11/xorg.conf.d/40-hugmesh-touchpad.conf" <<'TOUCHPAD'
Section "InputClass"
    Identifier "hugmesh libinput touchpad"
    MatchIsTouchpad "on"
    MatchDriver "libinput"
    Option "Tapping" "on"
    Option "TappingDrag" "on"
    Option "NaturalScrolling" "true"
    Option "DisableWhileTyping" "on"
    Option "ClickMethod" "clickfinger"
EndSection
TOUCHPAD
    mkdir -p "${SYSROOT}/etc/lightdm"
    cat > "${SYSROOT}/etc/lightdm/lightdm.conf" <<LIGHTDM
[LightDM]
[Seat:*]
greeter-session=lightdm-gtk-greeter
# lightdm falls back to a compiled-in "lightdm-session" wrapper that Gentoo does not ship;
# without this line every login authenticates and then the session exits (rc 1) back to the greeter.
session-wrapper=/etc/lightdm/Xsession
user-session=${_user_session}
LIGHTDM
    # Studio Desktop step: default session, extra local accounts, Flatpak apps.
    dc_bake_desktop "${SYSROOT}" "build-x86" "$(${UNAFFILIATED} && echo gentoo || echo hugmesh)" \
        || { err "Desktop-step bake failed (see above)"; exit 1; }
    # Emulated-desktop display (QEMU runner --display spice): the session-side
    # autofit applier (xrandr --auto on a virtio-gpu/qxl preferred-mode change; the
    # LXDE session has no output daemon, so without it a viewer resize is a scaled
    # bitmap) and the boot-time spice-vdagentd starter (only when the SPICE virtio
    # port exists, so a physical laptop never shows a failed service). Packages come
    # from packages-desktop.list; the kernel channel bits from kernel/desktop.config.
    # UNAFFILIATED: same machinery under neutral names (cf. media-detect above).
    if ${UNAFFILIATED}; then _af_dir="/usr/libexec/gentoo"; _af_desktop="vm-autofit.desktop"; else _af_dir="/usr/libexec/hugmesh"; _af_desktop="hugmesh-vm-autofit.desktop"; fi
    mkdir -p "${SYSROOT}${_af_dir}" "${SYSROOT}/etc/xdg/autostart" "${SYSROOT}/etc/local.d"
    cp "${SHARED_SPECS}/usr/libexec/hugmesh/vm-autofit" "${SYSROOT}${_af_dir}/vm-autofit"
    sed "s|^Exec=/usr/libexec/hugmesh/vm-autofit$|Exec=${_af_dir}/vm-autofit|" \
        "${SHARED_SPECS}/etc/xdg/autostart/hugmesh-vm-autofit.desktop" > "${SYSROOT}/etc/xdg/autostart/${_af_desktop}"
    cp "${SHARED_SPECS}/etc/local.d/20-spice-vdagent.start" "${SYSROOT}/etc/local.d/20-spice-vdagent.start"
    chmod 0755 "${SYSROOT}${_af_dir}/vm-autofit" "${SYSROOT}/etc/local.d/20-spice-vdagent.start"
    # Greeter SSO login path (scripts/_desktop-sso-lib.sh): /etc/pam.d/lightdm with
    # the Casdoor/OIDC device-flow helper in front of the local password path, the
    # hint the greeter shows, and (SSO on) the baked desktop-governance templates
    # (a KEYS-provisioned image is then GOVERNED). SKIP_SSO (--skip-sso / --no-sso /
    # standalone default) bakes SSO_ENABLED=false: the greeter says SSO is off and
    # the local password login is untouched. UNAFFILIATED: nothing (plain Gentoo).
    # Staged pre-emerge so CONFIG_PROTECT keeps the stack; asserted post-emerge.
    if ! ${UNAFFILIATED}; then
        desktop_sso_bake "${SYSROOT}" "${SHARED_SPECS}" \
            "$(${SKIP_SSO} && echo false || echo true)" "${CLUSTER_DOMAIN}" "${BRAND_TITLE}" \
            "$(${STANDALONE} && echo standalone || echo mesh)" "${SSO_ISSUER}" \
            || { err "greeter SSO bake failed (see above)"; exit 1; }
    fi
    # External media-data device (Steam library + gocryptfs Vaults). Default ON,
    # configurable + optional. Render the config + install the boot-time detector
    # that finds the SEPARATE data disk by LABEL or by the marker dirs and mounts
    # it at ${MEDIA_MOUNT}, then points Steam at ${STEAM_DIR}. See media.conf.
    if ${MEDIA_DATA}; then
        # UNAFFILIATED (only reachable here with an explicit --media-data): same
        # functional machinery under neutral names — media-detect + a conf under
        # the neutral ${HOME_CONF_DIR}-style /etc/gentoo path.
        if ${UNAFFILIATED}; then _md_name="media-detect"; _md_conf_dir="/etc/gentoo"; else _md_name="hugmesh-media-detect"; _md_conf_dir="/etc/hugmesh"; fi
        mkdir -p "${SYSROOT}${_md_conf_dir}" "${SYSROOT}/usr/sbin"
        render_template "${SHARED_SPECS}/etc/hugmesh/media.conf.tmpl" "${SYSROOT}${_md_conf_dir}/media.conf"
        cp "${SHARED_SPECS}/usr/sbin/hugmesh-media-detect" "${SYSROOT}/usr/sbin/${_md_name}"; chmod +x "${SYSROOT}/usr/sbin/${_md_name}"
        cp "${SHARED_SPECS}/etc/init.d/hugmesh-media-detect" "${SYSROOT}/etc/init.d/${_md_name}"; chmod +x "${SYSROOT}/etc/init.d/${_md_name}"
        if ${UNAFFILIATED}; then
            grep -q '^CONF=/etc/hugmesh/media.conf' "${SYSROOT}/usr/sbin/${_md_name}" \
                || { err "hugmesh-media-detect drifted: CONF= line not found (unaffiliated rename would break silently)"; exit 1; }
            sed -i -e "s|/etc/hugmesh/media.conf|${_md_conf_dir}/media.conf|g" \
                   -e "s|/usr/sbin/hugmesh-media-detect|/usr/sbin/${_md_name}|g" \
                "${SYSROOT}/usr/sbin/${_md_name}" "${SYSROOT}/etc/init.d/${_md_name}"
        fi
        SVCS+=("${_md_name}")
        unset _md_name _md_conf_dir
        info "Media-data: /media auto-detect + Steam->${STEAM_DIR} + Vaults (gocryptfs) wired (steam=${STEAM_DELIVERY})"
    fi
else
    # NOTE: no 'firewall' entry — that name is an OpenRC virtual (see the alias
    # removal note above); firewalld is shipped but deliberately NOT enabled, the
    # nftables backstop (hugmesh-firewall-reconcile) owns the host firewall
    # (tests/qemu/assertions.sh keys its firewalld gate on exactly this).
    SVCS=(sshd NetworkManager cronie haveged growroot keys-provision hugmesh-firewall-reconcile hugmesh-coturn-firewall hugmesh-go-live-reconcile hugmesh-go-live-at-ready containerd kubelet auditd local chronyd)
    # Opt-in auto-update oneshot (host array): plumbing, default-off poller. Gated like
    # the bake: an --unaffiliated image carries no poller, so a link would dangle.
    ${UNAFFILIATED} || SVCS+=(hugmesh-update)
    ${ROLE_HEADSCALE} && SVCS+=(headscale)
fi
${SKIP_MESH} || ${SKIP_TAILSCALE} || SVCS+=(tailscaled)

# ── Network/host security stack (Squid+Privoxy desktops / Snort all / AIDE opt-in) ──
# Resolve the proxy-stack default once (auto => desktops only) — used here for SVCS and
# later for the PKGS additions.
WANT_PROXY_STACK=false
case "${PROXY_STACK}" in
    true)  WANT_PROXY_STACK=true ;;
    auto)  ${ROLE_CLIENT} && WANT_PROXY_STACK=true ;;
esac
if ${WANT_PROXY_STACK}; then
    mkdir -p "${SYSROOT}/etc/squid" "${SYSROOT}/etc/privoxy" "${SYSROOT}/etc/firefox/policies" \
             "${SYSROOT}/var/cache/squid" "${SYSROOT}/var/log/privoxy"
    cp "${SHARED_SPECS}/etc/squid/squid.conf"               "${SYSROOT}/etc/squid/squid.conf"
    cp "${SHARED_SPECS}/etc/privoxy/config"                 "${SYSROOT}/etc/privoxy/config"
    cp "${SHARED_SPECS}/etc/firefox/policies/policies.json" "${SYSROOT}/etc/firefox/policies/policies.json"
    SVCS+=(squid privoxy)
    info "Proxy stack staged: Squid(127.0.0.1:3128) <- Privoxy(127.0.0.1:8118) <- Firefox policy"
fi
# ── Thin-desktop stream host (--with-sunshine, client desktops on the tailnet) ──
# Sunshine must run INSIDE the user's desktop session (display capture + uinput),
# so its launcher is XDG autostart via a wrapper — the OpenRC-image equivalent
# of a systemd user unit (this fleet's desktops are OpenRC; see docs/MDM.md
# 'Thin desktop'). The mesh fence is its own reconcile-family member: one
# script, one init.d oneshot, one clearly-scoped nftables table
# (hugmesh_thin_desktop), plus the 60s cron — installed DIRECTLY (not staged):
# the capability is decided at build time by this flag, unlike the
# optional-service crons a later selection step links.
if ${WANT_SUNSHINE}; then
    cp "${SHARED_SPECS}/usr/sbin/hugmesh-sunshine-firewall" "${SYSROOT}/usr/sbin/hugmesh-sunshine-firewall"
    chmod +x "${SYSROOT}/usr/sbin/hugmesh-sunshine-firewall"
    cp "${SHARED_SPECS}/etc/init.d/hugmesh-sunshine-firewall" "${SYSROOT}/etc/init.d/hugmesh-sunshine-firewall"
    chmod +x "${SYSROOT}/etc/init.d/hugmesh-sunshine-firewall"
    mkdir -p "${SYSROOT}/etc/cron.d"
    cp "${SHARED_SPECS}/etc/cron.d/hugmesh-sunshine-firewall" "${SYSROOT}/etc/cron.d/hugmesh-sunshine-firewall"
    SVCS+=(hugmesh-sunshine-firewall)
    cp "${SHARED_SPECS}/usr/bin/hugmesh-sunshine-session" "${SYSROOT}/usr/bin/hugmesh-sunshine-session"
    chmod +x "${SYSROOT}/usr/bin/hugmesh-sunshine-session"
    mkdir -p "${SYSROOT}/etc/hugmesh/thin-desktop"
    cp "${SHARED_SPECS}/etc/hugmesh/thin-desktop/sunshine.conf"       "${SYSROOT}/etc/hugmesh/thin-desktop/sunshine.conf"
    # WiVRn sibling path: documented CONFIG STUB only (native-OpenXR streaming
    # of the shadows-of-the-net PCVR build to the same headset) — no package,
    # no service; the stub names the follow-up work. docs/MDM.md 'Thin desktop'.
    cp "${SHARED_SPECS}/etc/hugmesh/thin-desktop/wivrn.toml.example"  "${SYSROOT}/etc/hugmesh/thin-desktop/wivrn.toml.example"
    mkdir -p "${SYSROOT}/etc/xdg/autostart"
    cat > "${SYSROOT}/etc/xdg/autostart/hugmesh-sunshine.desktop" <<'DESK'
[Desktop Entry]
Type=Application
Name=HugMesh thin-desktop stream host (Sunshine)
Comment=Streams this desktop session to mesh-enrolled headsets over the tailnet only (pairing UI: https://localhost:47990)
Exec=/usr/bin/hugmesh-sunshine-session
Terminal=false
X-GNOME-Autostart-enabled=true
DESK
    info "Thin desktop staged: Sunshine (in-session XDG autostart) + hugmesh-sunshine-firewall (stream ports tailnet-only, web UI loopback-only) + WiVRn config stub"
fi
if ${SNORT_IDS}; then
    mkdir -p "${SYSROOT}/etc/snort/rules" "${SYSROOT}/var/log/snort" "${SYSROOT}/etc/conf.d" "${SYSROOT}/usr/libexec"
    cp "${SHARED_SPECS}/etc/snort/snort.conf"        "${SYSROOT}/etc/snort/snort.conf"
    cp "${SHARED_SPECS}/etc/snort/rules/"*.rules    "${SYSROOT}/etc/snort/rules/"
    # The package's /etc/conf.d/snort hardcodes SNORT_IFACE="eth1" (a Gentoo
    # example; no hugmesh image has an eth1), which failed snort on every fresh
    # boot. Ours resolves the node's real uplink when the service runs. Staged
    # BEFORE the payload emerge, so CONFIG_PROTECT keeps ours and parks the
    # package's copy as ._cfg0000_snort (same as conf.d/hostname, init.d/kubelet).
    # Brand-NEUTRAL paths on purpose: snort is default-on for every role, including
    # the --unaffiliated plain desktop, which must carry no hugmesh-named tooling.
    cp "${SHARED_SPECS}/etc/conf.d/snort"        "${SYSROOT}/etc/conf.d/snort"
    cp "${SHARED_SPECS}/usr/libexec/snort-uplink" "${SYSROOT}/usr/libexec/snort-uplink"
    chmod +x "${SYSROOT}/usr/libexec/snort-uplink"
    SVCS+=(snort)
    info "Snort IDS staged (default-on; alert mode on HOME_NET; interface = the node's uplink, resolved at service start)"
fi
if ${WANT_AIDE}; then
    mkdir -p "${SYSROOT}/etc/aide" "${SYSROOT}/var/lib/aide"
    cp "${SHARED_SPECS}/etc/aide/aide.conf" "${SYSROOT}/etc/aide/aide.conf"
    # First boot: baseline the REAL installed system, then a daily integrity-check cron.
    cat > "${SYSROOT}/etc/local.d/06-aide-init.start" <<'HOOK'
#!/bin/bash
# First-boot: initialize the AIDE database against the installed system. Self-removes.
if command -v aide >/dev/null 2>&1 && [ ! -s /var/lib/aide/aide.db ]; then
    aide --init --config=/etc/aide/aide.conf && \
        cp -f /var/lib/aide/aide.db.new /var/lib/aide/aide.db && rm -f "$0"
fi
HOOK
    chmod +x "${SYSROOT}/etc/local.d/06-aide-init.start"
    mkdir -p "${SYSROOT}/etc/cron.daily"
    cat > "${SYSROOT}/etc/cron.daily/aide-check" <<'CRON'
#!/bin/bash
# Daily AIDE integrity check; output goes to root's mail / cron log.
[ -s /var/lib/aide/aide.db ] && aide --check --config=/etc/aide/aide.conf
CRON
    chmod +x "${SYSROOT}/etc/cron.daily/aide-check"
    info "AIDE staged (opt-in): DB init at first boot + daily aide --check cron"
fi

# Domain-registry -> brand-repo bridge (#4, DEFAULT-OFF optional service): link the
# reconcile agent ONLY when `domain-registry-bridge` is selected AND this is a k8s
# node (a CLIENT desktop is not a cluster member). Unselected => never linked + no
# cron => ZERO boot/cron execution (gate 1 of 3). The 60s cron (staged at
# /etc/hugmesh/registry/cron-domain-reconcile) is installed alongside.
if ! ${ROLE_CLIENT} && _opt_selected domain-registry-bridge; then
    SVCS+=(hugmesh-domain-reconcile)
    if [ -f "${SYSROOT}/etc/hugmesh/registry/cron-domain-reconcile" ]; then
        mkdir -p "${SYSROOT}/etc/cron.d"
        cp -f "${SYSROOT}/etc/hugmesh/registry/cron-domain-reconcile" \
              "${SYSROOT}/etc/cron.d/hugmesh-domain-reconcile"
        info "OPTIONAL_SERVICES: domain-registry-bridge selected — linked hugmesh-domain-reconcile + 60s cron"
    fi
fi

# Tor v3 onion (hidden) service (DEFAULT-OFF optional service): when _tor_node_selected
# (tor selected AND a k8s node — a CLIENT desktop is not a cluster member), link BOTH
# TOR_NODE_SERVICES into the default runlevel: the DISTRO `tor` service (OpenRC
# supervises the daemon) and hugmesh-tor-reconcile (decision 70 = B on #347). The
# reconcile agent is ordered `before tor`, owns only the managed torrc + the off-git
# onion keypairs, and converges an ALREADY-RUNNING tor idempotently (reload on a torrc
# change, nothing otherwise). As the boot oneshot it never starts tor (OpenRC does,
# right after it — a nested start would stall the boot on the oneshot's lock); only
# its cron (@reboot + 24h) starts a stopped one — so the two owners never produce a
# second daemon. The 24h refresh cron (staged at
# /etc/hugmesh/registry/cron-tor-reconcile) is installed alongside. Unselected =>
# neither linked + net-vpn/tor absent => ZERO execution.
if _tor_node_selected; then
    SVCS+=("${TOR_NODE_SERVICES[@]}")
    if [ -f "${SYSROOT}/etc/hugmesh/registry/cron-tor-reconcile" ]; then
        mkdir -p "${SYSROOT}/etc/cron.d"
        cp -f "${SYSROOT}/etc/hugmesh/registry/cron-tor-reconcile" \
              "${SYSROOT}/etc/cron.d/hugmesh-tor-reconcile"
        info "OPTIONAL_SERVICES: tor selected — linked ${TOR_NODE_SERVICES[*]} + @reboot/24h cron (reconcile converges the running daemon; v3 onion keypair off-git, minted first-boot)"
    fi
fi
# #582: the Tor domains of --tor-domain become this node's /etc/hugmesh/tor/domains
# (one onion key directory name per line; hugmesh-tor-reconcile mints each domain's
# onion at first boot). Nothing without the flag; dropped with a warning when tor
# is not selected on a node role.
tor_domains_render "${SYSROOT}" "$(_tor_node_selected && echo on || echo off)"
for s in "${SVCS[@]}"; do ln -sf "/etc/init.d/${s}" "${SYSROOT}/etc/runlevels/default/${s}" 2>/dev/null || true; done

# udev coldplug guard (SYSINIT, every role). udev-trigger can fire its coldplug
# before systemd-udevd has bound its uevent socket, and those uevents are lost:
# no seat tags (seat0 without devices, no X), no NIC initialisation (no
# NetworkManager, no ssh). Seen on 1 of 2 display-door boots of the x86 laptop
# image on 2026-11-10. The guard pings udevd, checks the PCI + NIC + DRM canaries
# (a card's seat tag only where 71-seat.rules is installed: node roles have no
# elogind, so a GPU node's card is never tagged) and re-runs the coldplug once
# only when they are missing; see the helper for the mechanism. Neutral names (no brand), so --unaffiliated images carry it as is.
# Sysinit, not default: it has to finish before elogind, NetworkManager and the
# display manager start, and the SVCS loop above only writes runlevels/default.
install -D -m 0755 "${SHARED_SPECS}/usr/libexec/udev-coldplug-guard" "${SYSROOT}/usr/libexec/udev-coldplug-guard"
install -D -m 0755 "${SHARED_SPECS}/etc/init.d/udev-coldplug-guard" "${SYSROOT}/etc/init.d/udev-coldplug-guard"
mkdir -p "${SYSROOT}/etc/runlevels/sysinit"
ln -sf /etc/init.d/udev-coldplug-guard "${SYSROOT}/etc/runlevels/sysinit/udev-coldplug-guard"
[ -L "${SYSROOT}/etc/runlevels/sysinit/udev-trigger" ] \
    || warn "runlevels/sysinit has no udev-trigger link: udev-coldplug-guard orders itself after a service this image does not run"
# Belt-and-suspenders for shared / --resume sysroots: `ln -sf` only ADDS, so a prior
# role's run can leave a headscale runlevel symlink behind that a worker/client image
# would background-start. Remove it unless THIS role runs the control server. (Same
# Pi audit finding; clients + be/fe have ROLE_HEADSCALE=false.)
${ROLE_HEADSCALE} || rm -f "${SYSROOT}/etc/runlevels/default/headscale"

# ── Radio hardening: WiFi + Bluetooth DISABLED BY DEFAULT ──────────────────
# Shrink the attack surface — by default neither radio comes up: their kernel
# modules are blacklisted (modprobe.d) and a first-boot local.d action rfkill-
# blocks them + tells NetworkManager to leave WiFi unmanaged. ETHERNET + the
# Tailscale tailnet are UNTOUCHED. ENABLE_WIFI / ENABLE_BLUETOOTH (knobs/flags)
# re-enable each. NetworkManager bluetooth/bluez services are not in SVCS, so
# nothing extra is enabled when they stay off.
harden_radios "${SYSROOT}"

# ── 4b. Toolchain static restore (every role) ──────────────────────
# §8 (clean) strips *.a from usr/lib{,64} to shrink the IMAGE, but the sysroot
# is SHARED across roles (same BUILD_SUBDIR) and §3 skips re-extracting stage3
# on --resume. So once any prior build's clean has stripped the toolchain
# statics, ANY package that has to compile hits `C compiler cannot create
# executables` / `cannot find -lpthread` / `cannot find /usr/lib64/
# libc_nonshared.a` during emerge. This used to run only for GPU roles ("binpkg-
# only roles never link a toolchain") — true only while every package a role
# needs exists prebuilt at the version the tree wants; six days after a pki
# build three packages had moved and pki had to compile (#659). Now: whenever
# the statics are missing, for every role, and from the seed this build system
# was extracted from (the marker beside the sysroot, or the cached seed whose
# glibc/gcc/binutils match the sysroot's package database), or a plain refusal.
# That seed is VERIFIED again before root extracts a byte of it, unless it is
# the current seed sa_seed_acquire verified minutes ago in this run: the seed
# cache is a directory the Makefile hands to the invoking user, and "verified
# when it was fetched" is not "verified now" (the same rule the current seed is
# held to on every run). Additive only; a cheap no-op when the files are
# present (every fresh extract).
if hmr_statics_missing "${SYSROOT}"; then
    banner "Restoring toolchain static libs from the seed this build system came from"
    _hmr_listing="$(mktemp)"
    if ! _hmr_seed="$(hmr_seed_for_resume "${BUILD_ROOT}" "${SYSROOT}" "${STAGE3_LOCAL}" "${_hmr_listing}")"; then
        rm -f "${_hmr_listing}"
        exit 1
    fi
    hmr_seed_verify "${_hmr_seed}" "${STAGE3_LOCAL}" "${STAGE3_URL}" || { rm -f "${_hmr_listing}"; exit 1; }
    hmr_statics_restore "${SYSROOT}" "${_hmr_seed}" "${_hmr_listing}" || { rm -f "${_hmr_listing}"; exit 1; }
    rm -f "${_hmr_listing}"
    # Record the seed the restore came from whenever the marker does not already
    # say so: a pre-marker build system (extracted before the marker existed) has
    # its seed established by the version match, and a marker naming a seed that
    # has since left the cache is corrected instead of retried on every resume.
    [ "$(hmr_seed_marker_read "${BUILD_ROOT}")" = "$(basename "${_hmr_seed}")" ] || hmr_seed_marker_write "${BUILD_ROOT}" "${_hmr_seed}" || true
fi
# ── configure_root_login <sysroot> ────────────────────────────────────────────
# Root SSH login is DISABLED BY DEFAULT (hardened posture). Write an AUTHORITATIVE
# sshd drop-in (00- prefix => read first => wins, since sshd takes the FIRST
# PermitRootLogin value) from the PERMIT_ROOT_LOGIN toggle (no | prohibit-password |
# yes; default no). The static specs/.../hardened.conf 'PermitRootLogin no' stays as a
# fail-safe backstop. The non-root admin user (SSH key via the KEYS device-registry) is
# the intended entry point, so disabling root never bricks a node. Applies to EVERY role.
configure_root_login() {
    local sysroot="$1"
    local val="${PERMIT_ROOT_LOGIN:-no}"
    case "${val}" in no|yes|prohibit-password) ;; *) val=no ;; esac
    mkdir -p "${sysroot}/etc/ssh/sshd_config.d"
    {
        echo "# Generated by build-*-stage4.sh from PERMIT_ROOT_LOGIN. Root SSH login is"
        echo "# DISABLED by default; re-enable with --permit-root-login yes (or"
        echo "# prohibit-password for key-only root). 00- prefix => authoritative."
        echo "PermitRootLogin ${val}"
    } > "${sysroot}/etc/ssh/sshd_config.d/00-root-login.conf"
    if [ "${val}" = "no" ]; then
        info "Root SSH login DISABLED by default. Admin via the non-root KEYS user; re-enable with --permit-root-login yes."
    else
        info "Root SSH login set to '${val}' (--permit-root-login / PERMIT_ROOT_LOGIN=${val})."
    fi
}
configure_root_login "${SYSROOT}"

# CUDA host-compiler preflight: detect the CUDA-vs-seed-toolchain IMPOSSIBLE
# combination now, in seconds, instead of after the multi-hour @world pass. The
# edge_ai.x86 role emitted ZERO artifacts on 2026-07-19 because nvidia-cuda-
# toolkit's default gcc leg (<gcc-15_pre) had no candidate at all: the seed gcc
# is 15 and EMERGE_EXCLUDE's name-level `--exclude sys-devel/gcc` masked every
# installable gcc:14 — a RESOLUTION failure, so --keep-going could not help and
# NOT ONE payload package merged (build-edge_ai.x86.log:153744). The fix rides
# specs-x86/portage/package.use/nvidia (USE=clang -> the clang-19 leg); this
# preflight fails the build loudly whenever that combination ever re-forms
# (USE line dropped, new toolkit ebuild moving its caps, seed jumping again).
# Called HOST-side against ${SYSROOT} deliberately — inside the unquoted CHROOT
# heredoc every '$' would need escaping (the script's own integration note).
if ${NVIDIA_CUDA}; then
    _cuda_pf_args=(--sysroot "${SYSROOT}")
    ${REBUILD_TOOLCHAIN:-false} && _cuda_pf_args+=(--gcc-not-excluded)
    bash "${SCRIPT_DIR}/scripts/preflight-cuda-host-compiler.sh" "${_cuda_pf_args[@]}" \
        || { err "CUDA host-compiler preflight failed — this payload emerge CANNOT resolve (see above)."; exit 1; }
fi

# ── 5. Chroot setup + native emerge ────────────────────────────────
banner "Emerging @system (hardened, native chroot)"

# Guard: chrooting needs an amd64 sysroot. The amd64 and aarch64 builds now keep
# their sysroots in SEPARATE per-arch subdirs (snap-build-x86 vs snap-build-pi5),
# so a shared --work-dir no longer collides. This guard only trips if someone
# overrode --build-subdir to point both arches at the SAME subdir, or hand-built
# a foreign sysroot here; then `chroot /bin/bash` would die with a confusing
# "No such file or directory".
if [ -e "${SYSROOT}/bin/bash" ] && ! file -L "${SYSROOT}/bin/bash" 2>/dev/null | grep -qE 'x86-64|x86_64'; then
    err "Sysroot ${SYSROOT} is NOT amd64 (looks like a foreign arch — e.g. the RPi aarch64 build)."
    err "The x86 build uses its own --build-subdir (default snap-build-x86); make sure it does"
    err "NOT match the Pi build's subdir (snap-build-pi5), or use a separate --work-dir."
    err "Or remove the stale sysroot:  rm -rf '${SYSROOT}'  (then re-run without --resume)."
    exit 1
fi

cp -L /etc/resolv.conf "${SYSROOT}/etc/resolv.conf" 2>/dev/null || true
# Replaces the build-only sudoers trap armed at the grant (bash has one EXIT slot),
# so it strips that grant too: a build that fails in the chroot phase leaves none.
trap 'build_sudoers_strip || true; umount_chroot' EXIT
mount_chroot
# A resumed build system must be able to LINK before anything is emerged: the
# static restore above (4b) is the fix, this is the proof, in seconds instead
# of three packages failing with compiler errors minutes in (#659). Runs inside
# the chroot with the mounts up; one sentence and exit 1 when it cannot.
if ${RESUME}; then
    hmr_link_check_chroot "${SYSROOT}" || exit 1
fi

# Base package set; the vendor-agnostic GPU stack (Mesa/Vulkan/libva) is appended
# ONLY for GPU roles (backend-gpu / omnibus) so pki/backend/frontend images stay slim.
PKG_LISTS=("${SPECS_DIR}/portage/packages.list")
${GPU} && PKG_LISTS+=("${SPECS_DIR}/portage/packages-gpu.list")
# Proprietary NVIDIA driver atoms (x11-drivers/nvidia-drivers [+ CUDA] — see
# packages-gpu-nvidia.list). The CUDA atom is in a separate list so --nvidia-cuda
# is opt-in even within the proprietary stack.
if ${NVIDIA_PROPRIETARY}; then
    PKG_LISTS+=("${SPECS_DIR}/portage/packages-gpu-nvidia.list")
    ${NVIDIA_CUDA} && [ -f "${SPECS_DIR}/portage/packages-gpu-nvidia-cuda.list" ] \
        && PKG_LISTS+=("${SPECS_DIR}/portage/packages-gpu-nvidia-cuda.list")
fi
# AMD-PRO: open amdgpu display + the proprietary AMDGPU-PRO Vulkan/OpenCL stack.
${AMD_PRO} && [ -f "${SPECS_DIR}/portage/packages-gpu-amd-pro.list" ] \
    && PKG_LISTS+=("${SPECS_DIR}/portage/packages-gpu-amd-pro.list")
# INTEL-PRO: open Intel display + the Intel compute/media stack.
${INTEL_PRO} && [ -f "${SPECS_DIR}/portage/packages-gpu-intel-pro.list" ] \
    && PKG_LISTS+=("${SPECS_DIR}/portage/packages-gpu-intel-pro.list")
if ${ROLE_CLIENT}; then
    # Client desktop stack (Xorg/lightdm/openbox/NM-applet/browser/fonts/firewalld/
    # acpid). NOTE: the shared packages.list still carries the k8s atoms
    # (kubelet/containerd) for now — built but never enabled in a client SVCS set;
    # factoring them into a separate packages-k8s.list for a leaner thin client is a
    # documented follow-up (docs/CLIENT-IMAGES.md, Increment 1b).
    PKG_LISTS+=("${SPECS_DIR}/portage/packages-desktop.list")
    [ "${DESKTOP}" = "full" ] && [ -f "${SPECS_DIR}/portage/packages-desktop-full.list" ] \
        && PKG_LISTS+=("${SPECS_DIR}/portage/packages-desktop-full.list")
    # --capable / standalone-thick: the most-capable Plasma workstation set
    # (KDE Plasma + apps + office + media + dev), curated from this build host's world.
    ${CAPABLE} && [ -f "${SPECS_DIR}/portage/packages-desktop-capable.list" ] \
        && PKG_LISTS+=("${SPECS_DIR}/portage/packages-desktop-capable.list")
    # The media-data feature pulls gocryptfs (Vaults) + udisks2 + flatpak.
    ${MEDIA_DATA} && [ -f "${SPECS_DIR}/portage/packages-media-data.list" ] \
        && PKG_LISTS+=("${SPECS_DIR}/portage/packages-media-data.list")
    # Native Steam (games-util/steam-launcher) for the gaming desktops only.
    ${STEAM_NATIVE} && [ -f "${SPECS_DIR}/portage/packages-steam-native.list" ] \
        && PKG_LISTS+=("${SPECS_DIR}/portage/packages-steam-native.list")
    # Thin-desktop stream host (--with-sunshine, tailnet client desktops only).
    ${WANT_SUNSHINE} && [ -f "${SPECS_DIR}/portage/packages-sunshine.list" ] \
        && PKG_LISTS+=("${SPECS_DIR}/portage/packages-sunshine.list")
fi
# --seed-packages-from FILE: append a package list seeded from a running system
# ("copy all installed programs"). Appended LAST so it augments the curated set.
[ -n "${SEED_PACKAGES_FROM}" ] && PKG_LISTS+=("${SEED_PACKAGES_FROM}")
PKGS=$(grep -hv '^\s*#' "${PKG_LISTS[@]}" | grep -v '^\s*$' | tr '\n' ' ')
# Heavy userland apps (firefox/thunderbird/libreoffice): use the prebuilt -bin twins unless
# --compile-heavy-apps. A source firefox build is multi-hour, needs ~16 GB RAM even at -j4,
# and was killed by the low-memory killer mid-compile (2026-12-23), which dropped the browser
# from the image (a --keep-going emerge) and then failed the whole 26 h build. The map and the
# rationale live in specs-x86/portage/heavy-apps-bin.map; the swap is pcs_prefer_binary_apps.
if ! ${HEAVY_FROM_SOURCE}; then
    PKGS=$(printf '%s\n' ${PKGS} | pcs_prefer_binary_apps "${SPECS_DIR}/portage/heavy-apps-bin.map" | tr '\n' ' ')
    info "Heavy apps: using prebuilt -bin packages (firefox/thunderbird/libreoffice); --compile-heavy-apps compiles them"
else
    info "Heavy apps: compiling firefox/thunderbird/libreoffice from source (--compile-heavy-apps)"
fi
# UNAFFILIATED: strip the k8s node payload from the shared base list (kubelet/
# kubeadm/kubectl/containerd/cni-plugins/cri-tools — carried "built but never
# enabled" on branded client images; a plain desktop ships none of it). ~11 GiB
# of node payload and the most platform-shaped packages on the image.
if ${UNAFFILIATED}; then
    PKGS=$(printf '%s\n' ${PKGS} | grep -vE '^(sys-cluster/(kubelet|kubeadm|kubectl)|app-containers/(containerd|cni-plugins|cri-tools))$' | tr '\n' ' ')
    info "Unaffiliated: k8s node payload stripped from the package set"
fi
# YubiKey/FIDO2 as a LOGIN factor needs the PAM module on the image (enrollment —
# `pamu2fcfg` — happens at first login since the key must be present).
[ "${UNLOCK_YUBIKEY}" = "login" ] && PKGS="${PKGS} sys-auth/pam-u2f"
# Per-user ecryptfs home (layered on the LUKS root) needs the userspace tools + the
# kernel keyring helper; the PAM module ships with ecryptfs-utils.
${HOME_ENCRYPTED} && PKGS="${PKGS} sys-fs/ecryptfs-utils sys-apps/keyutils"
# Dockerized stack / mesh-node seeding needs a container runtime + compose in the image.
${WANT_DOCKER} && PKGS="${PKGS} app-containers/docker app-containers/docker-compose"
# Graphical Qt installer (Calamares) — pulls KPMcore for partitioning. Only on a GPU
# desktop role that already ships Qt6 (thick); harmless atom add otherwise.
${WANT_CALAMARES} && PKGS="${PKGS} app-admin/calamares"
# Egress VPN userspace: WireGuard (.conf) is native to NetworkManager + the kernel
# (wireguard-tools for `wg`); OpenVPN (.ovpn) needs the NM OpenVPN plugin + openvpn.
# ROLE_CLIENT-gated to MATCH the staging leg (which warns '--egress-vpn given for a
# non-desktop role ... ignoring' and stages nothing): a node role must not emerge
# the VPN userspace it was just told it will not use. Same condition as the
# CONFIG_WIREGUARD kernel fragment (inside the ROLE_CLIENT kernel arm below) and
# Studio's egress_vpn FieldScope classes=("desktop",).
if ${ROLE_CLIENT} && [ -n "${EGRESS_VPN_FILE}" ]; then
    case "${EGRESS_VPN_FILE}" in
        *.ovpn) PKGS="${PKGS} net-vpn/networkmanager-openvpn net-vpn/openvpn" ;;
        *)      PKGS="${PKGS} net-vpn/wireguard-tools" ;;
    esac
fi
# Tor NODE service (DEFAULT-OFF optional service): the v3 onion daemon (net-vpn/tor,
# which ships /etc/init.d/tor + /etc/tor/torrc + the tor:tor user). Only added when
# _tor_node_selected — tor selected on a cluster-node role, the SAME predicate as the
# SVCS gate (a CLIENT image never carries it, #583 item 6); otherwise the image does
# not carry it. net-vpn/tor inherits USE=selinux from a SELinux node profile, giving the
# upstream tor_t confinement the reconcile agent's hugmesh_tor.te references.
_tor_node_selected && PKGS="${PKGS} ${TOR_NODE_PACKAGES[*]}" && info "Tor NODE service: ${TOR_NODE_PACKAGES[*]} for the v3 hidden service (fe-gateway onion; keypair off-git, minted first-boot)"
# Mesh control over Tor (OPT-IN): the same net-vpn/tor as a client (+ the pki's
# control onion), when the tor optional service did not already add it.
[ "${MESH_CONTROL_TRANSPORT:-lan}" != lan ] && ! _tor_node_selected && PKGS="${PKGS} ${TOR_NODE_PACKAGES[*]}" \
    && info "Mesh control over Tor (${MESH_CONTROL_TRANSPORT}): ${TOR_NODE_PACKAGES[*]} as the control-plane client"
# Per-node network options: the VPN's userland, avahi for the mDNS announce/browse
# (scripts/_node-network-lib.sh). Asked HERE, where ROLE_CLIENT is known: a desktop's VPN differs.
PKGS_NN_EXTRA="$(nn_packages | tr '\n' ' ')"
[ -n "${PKGS_NN_EXTRA:-}" ] && PKGS="${PKGS} ${PKGS_NN_EXTRA}" && info "node network: ${PKGS_NN_EXTRA}"
# Network/host security stack: Squid+Privoxy (desktops), Snort (all), AIDE (opt-in).
# WANT_PROXY_STACK was resolved at the SVCS step above.
${WANT_PROXY_STACK} && PKGS="${PKGS} net-proxy/squid net-proxy/privoxy" && info "Proxy stack: Squid + Privoxy (Firefox wired to 127.0.0.1:8118 -> :3128)"
# net-libs/daq is named EXPLICITLY: snort-2.9.20 is built --disable-static-daq, so
# /usr/bin/snort NEEDS libdaq.so.2 at runtime, but the ebuild lists daq in BDEPEND
# only. A from-source merge drags it in as a build dep; a BINPKG merge (the shared
# pkgdir) never does, and the 2026-10-30 x86 images shipped a snort that could not
# even load (NEEDED libdaq.so.2, no net-libs/daq installed, the gpkg sitting unused
# in the pkgdir). Naming it here also puts it in @world, so no depclean removes it.
${SNORT_IDS}        && PKGS="${PKGS} net-analyzer/snort net-libs/daq" && info "Snort IDS: default-on (disable with --no-snort); + net-libs/daq (runtime DAQ modules the ebuild only BDEPENDs)"
${WANT_AIDE}        && PKGS="${PKGS} app-forensics/aide" && info "AIDE file-integrity IDS: enabled (DB initialized at first boot)"
# GPU k8s nodes with the proprietary NVIDIA driver: the container toolkit provides
# /usr/bin/nvidia-container-runtime so containerd can pass the GPU to pods (the
# edge-AI inference service + GPU voice/video). NOT for client desktops (no k8s).
if ${GPU} && [ "${GPU_DRIVER}" = "nvidia" ] && ! ${ROLE_CLIENT}; then
    PKGS="${PKGS} app-containers/nvidia-container-toolkit"
    info "NVIDIA container toolkit: GPU pods schedule (nvidia.com/gpu + RuntimeClass nvidia)"
fi
${EDGE_AI} && info "Edge-AI inference NODE: serving an OpenAI-compatible model API to the mesh (runtime=${EDGE_AI_RUNTIME}; k8s + tailnet)"
# ── Linux firmware + additional drivers (DESKTOP roles only) ───────────────────
# packages.list carries sys-kernel/linux-firmware for every role, and packages-desktop.list
# again; honour --no-linux-firmware by stripping it from a desktop image, and add the
# userland of every --extra-drivers id. Server/node roles are left exactly as they were.
if ${ROLE_CLIENT}; then
    if ${LINUX_FIRMWARE}; then
        case " ${PKGS} " in *" sys-kernel/linux-firmware "*) : ;; *) PKGS="${PKGS} sys-kernel/linux-firmware" ;; esac
        info "Linux firmware: included (Wi-Fi/Bluetooth/camera/touchpad/GPU blobs; disable with --no-linux-firmware)"
    else
        PKGS=" ${PKGS} "
        while [[ "${PKGS}" == *" sys-kernel/linux-firmware "* ]]; do PKGS="${PKGS/ sys-kernel\/linux-firmware / }"; done
        warn "Linux firmware: EXCLUDED (--no-linux-firmware) — most Wi-Fi/Bluetooth/webcam hardware will not initialise"
    fi
    if [ -n "${EXTRA_DRIVERS}" ]; then
        _xd_pk="$(xd_packages "${EXTRA_DRIVERS}" | tr '\n' ' ')"
        [ -n "${_xd_pk}" ] && PKGS="${PKGS} ${_xd_pk}"
        info "Additional drivers: $(xd_normalize "${EXTRA_DRIVERS}")${_xd_pk:+ (+ ${_xd_pk})}"
    fi
elif [ -n "${EXTRA_DRIVERS}" ]; then
    warn "--extra-drivers applies to desktop roles only — ignored for role ${ROLE}"
fi
${ROLE_CLIENT} && info "Client desktop role: including desktop stack (packages-desktop.list, weight=${DESKTOP}$(${CAPABLE} && echo " +capable" || true))"
${GPU} && info "GPU role: including Mesa/Vulkan stack (packages-gpu.list)$(${NVIDIA_PROPRIETARY} && echo " + NVIDIA proprietary" || true)" \
        || info "Headless role: skipping Mesa/Vulkan stack"
[ -n "${SEED_PACKAGES_FROM}" ] && info "Seed packages appended from: ${SEED_PACKAGES_FROM}"

# ── user package deltas (--packages-add / --packages-drop) ─────────────────────
# Applied LAST, after every built-in add + the UNAFFILIATED strip, so the operator's
# explicit set is authoritative. Adds are appended; drops are a final grep -vE over
# the fully-resolved set — NEVER `emerge --exclude`/INSTALL_MASK (those also strip
# transitive deps a kept package still needs). Atoms were charset-validated and the
# tier-1 mandatory floor enforced up front (before --print-plan).
[ -n "${PACKAGES_ADD}" ] && { PKGS="${PKGS} ${PACKAGES_ADD}"; info "Extra packages (--packages-add): ${PACKAGES_ADD}"; }
if [ -n "${PACKAGES_DROP}" ]; then
    _drop_re="$(printf '%s' "${PACKAGES_DROP}" | tr ' ' '\n' | grep -v '^$' | paste -sd'|' -)"
    PKGS=$(printf '%s\n' ${PKGS} | grep -vxE "${_drop_re}" | tr '\n' ' ')
    info "Dropped packages (--packages-drop): ${PACKAGES_DROP}"
fi

# NVIDIA proprietary kmod + its GPU container toolkit are merged AFTER the kernel build (see
# "NVIDIA proprietary driver, AFTER the kernel" below): nvidia-drivers' pkg_setup dies without a
# configured /usr/src/linux, which does not exist during this payload emerge. Taking them out of
# ${PKGS} keeps the payload emerge from failing on them and keeps the completeness gate from
# aborting the build for packages that are installed later on purpose.
NV_DEFER_ATOMS=""
if ${NVIDIA_PROPRIETARY}; then
    for _nva in x11-drivers/nvidia-drivers app-containers/nvidia-container-toolkit; do
        case " ${PKGS} " in
            *" ${_nva} "*) NV_DEFER_ATOMS="${NV_DEFER_ATOMS} ${_nva}"
                           PKGS=$(printf '%s\n' ${PKGS} | grep -vxF "${_nva}" | tr '\n' ' ') ;;
        esac
    done
    [ -n "${NV_DEFER_ATOMS}" ] && info "NVIDIA proprietary: deferring${NV_DEFER_ATOMS} until after the kernel build"
fi

# A stage4 keeps the (already-built, hardened) seed toolchain — we do NOT want
# @world to drag in a brand-new gcc/glibc/binutils (e.g. a bleeding-edge
# gcc-16.x that may not even compile). Exclude the toolchain by default; opt in
# with REBUILD_TOOLCHAIN=true. --keep-going so one optional package can't abort
# the whole image.
REBUILD_TOOLCHAIN="${REBUILD_TOOLCHAIN:-false}"
if ${REBUILD_TOOLCHAIN}; then
    EMERGE_EXCLUDE=""
    info "Toolchain rebuild ENABLED (REBUILD_TOOLCHAIN=true)"
else
    EMERGE_EXCLUDE="--exclude sys-devel/gcc --exclude sys-libs/glibc --exclude sys-devel/binutils"
    info "Keeping seed toolchain (set REBUILD_TOOLCHAIN=true to rebuild gcc/glibc/binutils)"
fi

# Package-level emerge parallelism, MEMORY-BOUNDED. EMERGE_JOBS concurrent
# packages, each make -j${JOBS} -l${JOBS}. C builds self-throttle on the shared
# system load via -l (all makes read the same loadavg). Go builds (kubelet, runc,
# cni-plugins, containerd, nerdctl) IGNORE make's jobserver and -l, defaulting to
# GOMAXPROCS=ncpu — so several concurrent Go builds each spawning 28-way blew past
# 32 GB RAM and the OOM killer failed 6 diverse packages at once. Cap both: fewer
# concurrent packages (JOBS/7) AND a hard GOMAXPROCS so Go can't grab the machine.
# Held LOW (2): package build scratch is bind-mounted onto the 20 GB xfs / (the
# eCryptfs filename-limit workaround in mount_chroot), so few concurrent package
# builds keeps peak scratch within that budget — and also bounds the Go-build RAM
# that OOM-killed the payload. The kernel builds in /usr/src (sysroot), not here.
# EMERGE_JOBS=1: SERIALIZE package builds. At 2 concurrent, the payload's 8 Go
# packages (kubelet/runc/cni-plugins/containerd/nerdctl/cri-tools/...) overlapped
# and their shared-runtime recompiles were OOM-KILLED (silent death, no compiler
# error — confirmed). One package at a time means a single Go build has the whole
# 32 GB, so concurrent-build OOM is structurally impossible. Also keeps the
# bind-mounted scratch within the 20 GB xfs / budget. (Raise once known-good.)
EMERGE_JOBS=1
GO_PROCS=$(( JOBS / 7 )); [ "${GO_PROCS}" -lt 2 ] && GO_PROCS=2
# Role-specific mandatory-binary set for the post-emerge payload assert (expanded
# into the chroot heredoc on the host): clients assert the desktop stack, nodes the
# k8s stack. The base (grub-install dracut parted jq nmcli) is common to both.
if ${ROLE_CLIENT}; then SNAP_ROLE_BINS="Xorg lightdm openbox"; else SNAP_ROLE_BINS="kubelet kubeadm containerd"; fi
# Native Steam needs the steam-overlay enabled + synced inside the chroot BEFORE the
# payload emerge resolves games-util/steam-launcher. Use eselect-repository so we
# rely on Gentoo's canonical repositories.xml entry rather than hardcoding a URL.
# Non-fatal: if the overlay can't sync (offline build), Steam just won't merge and
# the operator can rebuild with --steam flatpak. Expanded into the heredoc below.
#
# EMERGE-GROUP BANNER (tools): app-eselect/eselect-repository is a portage HELPER —
# it exists to register the steam-overlay repo, never to ship in the role payload —
# so it is the 'tools' group. The banner is a bare echo "==> ..." (not banner()):
# this text is executed INSIDE the chroot payload, where the host's banner() shell
# function does not exist (chroot runs a fresh /bin/bash from the sysroot). The
# Studio parser matches the "==> " TEXT, not how it was produced (core/
# progress_parse.py:39 _BANNER_RE), so an echo is fully equivalent. Heredoc-safe:
# this string is single-quoted here (no host expansion) and a parameter expansion's
# RESULT is not re-scanned when it lands in the unquoted <<CHROOT heredoc below.
# ── intltool BUILD-ORDER PRE-SEED (lxde-base/lxde-common) ────────────────────
# lxde-base/lxde-common-0.99.2-r1's configure requires intltool >= 0.40.0, but
# its ebuild's BDEPEND names only sys-devel/gettext and virtual/pkgconfig. So
# portage has NO REASON to order dev-util/intltool before it, and in the
# standalone-thick payload it did not: the resolver put lxde-common at 101/896
# and intltool at 290/896 — 189 places later, pulled in as lxappearance's and
# lxsession's OWN BDEPEND. lxde-common then died at configure with
#     ./configure: line 5215: intltool-update: command not found
#     configure: error: Your intltool is too old.  You need intltool 0.40.0 or later.
# and --keep-going took lxde-base/lxsession down with it ("dropped because it
# requires"), because lxsession RDEPENDs on >=lxde-common-0.99.2-r1. lxsession
# IS a requested atom (packages-desktop.list), so the requested-atom
# completeness gate then fails the whole build — several HOURS after the actual
# failure. Session 20260908T070203Z lost a full run that way.
#
# Declaring dev-util/intltool as a top-level atom does NOT fix this: portage may
# schedule an unrelated top-level atom anywhere in the merge order. Merging it
# HERE, in the system group, is what makes the ordering deterministic.
#
# Gated on the payload ACTUALLY carrying an lxde-base atom, so no non-desktop
# role merges a build tool it never needs. Non-fatal by design: a failed
# pre-seed leaves exactly the behaviour that existed before this block.
# Heredoc-safe: single-quoted here (no host expansion) and a parameter
# expansion's RESULT is not re-scanned in the unquoted <<CHROOT heredoc below.
INTLTOOL_PRESEED=""
case " ${PKGS} " in
    *" lxde-base/"*)
        INTLTOOL_PRESEED='
echo "[build-x86] Pre-seeding dev-util/intltool: lxde-base/lxde-common under-declares it (configure needs intltool-update; BDEPEND does not)."
emerge --oneshot --update --newuse dev-util/intltool \
    || echo "[build-x86] WARN: intltool pre-seed failed — lxde-base/lxde-common may die at configure and strand lxde-base/lxsession"'
        ;;
esac
# ── glib-utils BUILD-HOST PRE-SEED (xfce-base/xfce4-session) ─────────────────
# xfce-base/xfce4-session-4.20.4-r1's configure runs gdbus-codegen on the BUILD
# host, but the ebuild declares dev-util/glib-utils nowhere the host phase sees:
# it only lands in the target root (286/753 in a measured unaffiliated build), so
#     configure: error: could not find gdbus-codegen
# killed xfce4-session (2026-12-30, x86-standalone-unaffiliated) and --keep-going
# then dropped everything that needs it. Merging glib-utils into the build host
# here makes gdbus-codegen present before any payload package configures.
# NOTE (2026-12-31): gdbus-codegen is its OWN package (dev-util/gdbus-codegen);
# dev-util/glib-utils does NOT ship it, so a glib-utils-only pre-seed merged fine
# and xfce4-session still died with the same configure error. Seed both.
# Gated on the payload carrying an xfce-base atom; non-fatal by design.
# Heredoc-safe: single-quoted here (no host expansion).
GLIBUTILS_PRESEED=""
case " ${PKGS} " in
    *" xfce-base/"*)
        GLIBUTILS_PRESEED='
echo "[build-x86] Pre-seeding dev-util/gdbus-codegen + dev-util/glib-utils: xfce-base/xfce4-session needs gdbus-codegen on the build host."
emerge --oneshot --update --newuse dev-util/gdbus-codegen dev-util/glib-utils \
    || echo "[build-x86] WARN: gdbus-codegen pre-seed failed — xfce-base/xfce4-session may die at configure (gdbus-codegen)"'
        ;;
esac
STEAM_OVERLAY_SETUP=""
if ${STEAM_NATIVE}; then
    STEAM_OVERLAY_SETUP='
echo "[build-x86] Native Steam: enabling + syncing the steam-overlay"
echo "==> Emerge group: tools"
emerge --noreplace --quiet-build app-eselect/eselect-repository 2>/dev/null || emerge --quiet-build app-eselect/eselect-repository || true
eselect repository enable steam-overlay 2>/dev/null || true
# The clone of github.com/anyc/steam-overlay from inside the builder container is reset
# ("Recv failure: Connection reset by peer") often enough that two attempts in a row failed
# and masked steam-launcher (thin/thick builds, 2026-12-23/24): retry with a growing pause.
steam_synced=0
for steam_try in 1 2 3 4 5 6; do
    if emaint sync -r steam-overlay 2>/dev/null || emerge --sync steam-overlay 2>/dev/null; then steam_synced=1; break; fi
    echo "[build-x86] steam-overlay sync attempt ${steam_try}/6 failed; retrying in $((steam_try * 20))s"
    rm -rf /var/db/repos/steam-overlay 2>/dev/null || true
    sleep $((steam_try * 20))
done
[ "${steam_synced}" = 1 ] || echo "[build-x86] WARN: steam-overlay sync failed; native Steam may not resolve (rebuild with --steam flatpak)"'
fi
# ── BEGIN shared block: emerge-plan preview (lib staging) ─────────────────────
# The plan-preview emission (scripts/_emerge-plan-lib.sh) runs INSIDE the payload
# chroot, so the lib is staged into the sysroot's /tmp first — same pattern as the
# kernel phase's /tmp/k.config staging. Guarded: the preview is cosmetic, so a
# failed cp degrades to the no-op fallback defined inside the heredoc, never an
# aborted build. (The queued badges-Emit phase will stage its OWN sidecar under
# its OWN "emerge badges" sentinels + output file — keep the two blocks separate.)
cp "${SCRIPT_DIR}/scripts/_emerge-plan-lib.sh" "${SYSROOT}/tmp/hugmesh-emerge-plan-lib.sh" \
    || info "WARN: emerge-plan lib staging failed — plan preview will be skipped"
# ── END shared block: emerge-plan preview (lib staging) ───────────────────────
# ── payload PRE-FETCH lib staging (issue #322 slice 2; decision 24 on #347) ───
# Same staging pattern as the plan lib directly above: the pass runs INSIDE the
# payload chroot, so the lib is copied into the sysroot first. NOT degradable the
# way the plan preview is — a missing pre-fetch lib means the build would merge
# for hours with no download floor and could still lose the run at the
# completeness gate, which is the exact failure decision 24 exists to close. Fail
# here, where the message is one line and nothing has been compiled yet.
cp "${SCRIPT_DIR}/scripts/_emerge-prefetch-lib.sh" "${SYSROOT}/tmp/hugmesh-emerge-prefetch-lib.sh" \
    || { err "emerge-prefetch lib staging failed (scripts/_emerge-prefetch-lib.sh -> ${SYSROOT}/tmp) — the payload pre-fetch could not be installed"; exit 1; }
# ── DISTDIR watchdog lib staging (issue #322 box 3) ──────────────────────────
# Same staging pattern as the two libs above. Degradable like the plan preview:
# the watchdog only prints a WARN when a background distfile download stops
# growing, so a failed cp falls back to the no-op functions defined inside the
# heredoc and the build goes on exactly as it did before the watchdog existed.
cp "${SCRIPT_DIR}/scripts/_distdir-watchdog-lib.sh" "${SYSROOT}/tmp/hugmesh-distdir-watchdog-lib.sh" \
    || info "WARN: DISTDIR watchdog lib staging failed — a stalled background fetch will not be reported"
# ── sendfile-noise re-patch (lib staging) ────────────────────────────────────
# pcs_quiet_sendfile_noise patched THIS sysroot's portage long before the chroot
# (see the call next to the /etc/portage sync). That patch does not survive the
# payload: the chroot's FIRST act is a sys-apps/portage self-update, which
# overwrites util/file_copy.py with the pristine upstream file — so every merge
# after it (i.e. the whole @world + ${PKGS} payload, the bulk of the build) goes
# back to logging a full WARNING traceback per merged file. That is the "KNOWN
# RESIDUAL" scripts/patch-portage-file-copy.py documents; on x86 it is not rare,
# it is EVERY build. Stage the patcher so the heredoc can re-apply it in-chroot
# immediately after that self-update. Guarded exactly like the plan lib: log
# cosmetics must never abort an hours-long build.
cp "${SCRIPT_DIR}/scripts/patch-portage-file-copy.py" "${SYSROOT}/tmp/hugmesh-patch-portage-file-copy.py" \
    || info "WARN: sendfile-noise patcher staging failed — per-file sendfile tracebacks will spam the payload emerge log"
# ── END sendfile-noise re-patch (lib staging) ────────────────────────────────
# ── --pretend-only: ask the resolver once, then stop (Studio Desktop step) ─────
# Everything above ran exactly as for a real build (seed, specs, the Desktop
# step's overlay, make.conf, the seed's Python targets, PKGS). Here the resolver
# is asked ONE question with --autounmask=y, so it NAMES the USE / keyword
# changes it needs; scripts/_pretend-lib.sh prints the wire contract the Studio
# parses and the exit status says clean (0) / needs changes (3) / error (1).
# Nothing is merged: no portage self-update, no steam-overlay sync (native Steam
# needs that overlay, which only a real build enables — its atoms are left out
# of this resolution and the result says so), no kernel, no image.
# HEREDOC SAFETY: <<PRETEND is unquoted on purpose (PKGS/EMERGE_EXCLUDE expand
# on the host); every chroot-side expansion is backslash-escaped; no backticks
# and no dollar-parens anywhere in it, comments included.
if ${PRETEND_ONLY}; then
    # info, not banner(): a progress PHASE banner here would be a 30th call site the
    # Studio's progress table (core/progress-tables.json) does not know, and a pretend
    # run is not a build phase — its output is read by core/desktop_pretend.py instead.
    info "Pretend only: resolving @world + the role payload (nothing is merged)"
    cp "${SCRIPT_DIR}/scripts/_pretend-lib.sh" "${SYSROOT}/tmp/hugmesh-pretend-lib.sh" \
        || { err "pretend lib staging failed (scripts/_pretend-lib.sh -> ${SYSROOT}/tmp)"; exit 1; }
    _pretend_pkgs="${PKGS}"
    if ${STEAM_NATIVE}; then
        _pretend_pkgs="$(printf '%s\n' ${PKGS} | grep -av -E '^(games-util/steam|games-util/steam-launcher|games-util/steam-meta)$' | tr '\n' ' ')"
        info "Pretend: native Steam's atoms are left out (the steam-overlay is only enabled by a real build)"
    fi
    _pretend_rc=0
    chroot "${SYSROOT}" /bin/bash -o pipefail <<PRETEND || _pretend_rc=$?
export EMERGE_DEFAULT_OPTS="--usepkg=y --binpkg-respect-use=y"
export LANG=C.UTF-8 LC_ALL=C.UTF-8
export DONT_MOUNT_BOOT=1
if [ ! -d /var/db/repos/gentoo/metadata ] && ! mountpoint -q /var/db/repos/gentoo; then
    emerge-webrsync
fi
HUGMESH_PRETEND_TIMEOUT=${HUGMESH_PRETEND_TIMEOUT:-2400}
. /tmp/hugmesh-pretend-lib.sh
_rc=0
hugmesh_pretend_run /tmp/hugmesh-pretend.log --exclude sys-apps/portage ${EMERGE_EXCLUDE} @world ${_pretend_pkgs} || _rc=\$?
hugmesh_pretend_report /tmp/hugmesh-pretend.log "\${_rc}"
PRETEND
    # The pretend sysroot is a throwaway: detach what mount_chroot attached (the
    # shared binpkg pool is bind-mounted READ-WRITE in there), prove nothing is left
    # mounted, then remove the whole pretend-* build tree so a Re-check starts fresh
    # and the root-owned tree never piles up. A --build-subdir that is NOT pretend-*
    # may be a real build tree: never removed.
    umount_chroot; trap - EXIT
    case "${BUILD_SUBDIR}" in
        */*|*..*) warn "Pretend: --build-subdir ${BUILD_SUBDIR} is not one plain name; leaving the tree in place" ;;
        pretend-*)
            _pretend_left="$(hmr_stale_mounts "${SYSROOT}")"
            if [ -n "${_pretend_left}" ]; then
                warn "Pretend: still mounted under ${SYSROOT}; leaving the tree in place: ${_pretend_left}"
            else
                rm -rf --one-file-system "${BUILD_ROOT}" && rm -f "${BUILD_ROOT}.lock" \
                    && info "Pretend: removed the throwaway build tree ${BUILD_ROOT}"
            fi ;;
        *) info "Pretend: --build-subdir ${BUILD_SUBDIR} is not a pretend-* tree, so it is left in place" ;;
    esac
    case "${_pretend_rc}" in
        0) info "Pretend: clean — the resolver sees no USE/keyword wall from the seed (the real build re-checks after @world)" ;;
        3) warn "Pretend: the resolver needs the changes listed above (==> Pretend needs: ...)" ;;
        *) err "Pretend: the resolution failed without naming a change (see the resolver output above)"; _pretend_rc=1 ;;
    esac
    exit "${_pretend_rc}"
fi
chroot "${SYSROOT}" /bin/bash -eo pipefail <<CHROOT
# NOTE: MAKEOPTS is NOT exported here on purpose. It comes from the chroot's
# make.conf (rendered "-j${JOBS} -l${JOBS}"). An exported MAKEOPTS env var takes
# precedence over package.env, which would SHADOW the per-package -j4 cap in
# env/llvm-lowmem.conf and let llvm-core/llvm + clang OOM-crash the host at -j28
# (observed). make.conf MAKEOPTS, by contrast, IS overridable by package.env —
# its canonical use — so the cap actually applies. Do not re-add the export.
export EMERGE_DEFAULT_OPTS="--jobs ${EMERGE_JOBS} --load-average ${JOBS} --usepkg=y --binpkg-respect-use=y"
# Bound Go's self-managed parallelism (it ignores MAKEOPTS/-l) so even a single
# kubelet/runc build doesn't spike RAM → OOM-killed compile.
export GOMAXPROCS=${GO_PROCS}
export GOFLAGS="-p=${GO_PROCS}"
# A working locale: the stage3 has none configured, so build steps that call
# setlocale (e.g. sys-fs/btrfs-progs' docs/python tooling) die with
# "locale.Error: unsupported locale setting". C.UTF-8 is built into glibc (no
# locale-gen needed) and is always valid.
export LANG=C.UTF-8 LC_ALL=C.UTF-8
# ...but C.UTF-8 ALONE is not enough for everything: gimp-3.x pkg_setup (Gentoo
# bug #969468) requires a REAL en_US.UTF-8 in the locale -a list and explicitly
# dies when LANG is C/POSIX/C.* as the fallback. /etc/locale.gen already carries
# en_US.UTF-8 (written at spec-install) — compile it into the locale archive.
# NB: this text sits in the UNQUOTED CHROOT heredoc — never use backticks or
# dollar-parens here, even in comments (the host shell expands them).
locale-gen || true
# Build chroot: /boot/efi exists in the baked fstab but is never mounted here.
# Without this, mount-boot.eclass (linux-firmware, grub-themes) dies in
# pkg_pretend ("/boot/efi not mounted") and ABORTS the ENTIRE package-set
# emerge before anything merges — producing a payload-less stage4.
export DONT_MOUNT_BOOT=1
# Refresh ld.so.cache up front so any libs INHERITED from a warm/reused sysroot
# (e.g. an interrupted prior run that merged sqlite but never ran ldconfig) are
# resolvable before the python-dependent package emerge needs them — otherwise
# wheel builds die on "libsqlite3.so.0: cannot open shared object file".
ldconfig 2>/dev/null || true
if [ ! -d /var/db/repos/gentoo/metadata ] && ! mountpoint -q /var/db/repos/gentoo; then
    emerge-webrsync
fi
# ── BEGIN shared block: emerge-plan preview (in-chroot init) ──────────────────
# Source the staged plan-preview lib and carry the host's opt-out flag in. The
# preview is cosmetic, so a missing lib (failed staging above) degrades to a
# defined no-op — under this shell's -e an unguarded 127 here would abort the
# whole payload. HEREDOC SAFETY: the two EMERGE_PLAN_* lines below expand ON
# THE HOST by design (they render a literal true/false and a literal integer,
# exactly like the KBUILTIN line in the kernel heredoc); every other line here
# is free of unescaped dollar signs, backticks and dollar-parens.
#
# BOTH knobs must be carried, not just the opt-out. The ARM cross builders source
# this lib in the HOST shell, so an exported EMERGE_PLAN_TIMEOUT reaches it for
# free there; x86 runs it inside this chroot, where nothing from the host
# environment survives. Carrying only EMERGE_PLAN_ENABLED made the documented
# timeout knob a silent no-op on x86 alone — the resolution would always use the
# lib's built-in 1800s default no matter what the operator set. Gated by the EPL
# bucket's chroot-env-parity check so the asymmetry cannot come back.
EMERGE_PLAN_ENABLED=${EMERGE_PLAN_ENABLED}
EMERGE_PLAN_TIMEOUT=${EMERGE_PLAN_TIMEOUT:-1800}
if [ -f /tmp/hugmesh-emerge-plan-lib.sh ]; then
    . /tmp/hugmesh-emerge-plan-lib.sh
else
    echo "[build-x86] WARN: emerge-plan lib not staged — plan preview skipped"
    emerge_plan_emit() { return 0; }
fi
# ── END shared block: emerge-plan preview (in-chroot init) ────────────────────
# ── payload PRE-FETCH (in-chroot init; issue #322 slice 2, decision 24) ───────
# The host-side ALLOW_MISSING_PACKAGES is carried across the same way
# EMERGE_PLAN_ENABLED is: nothing from the host environment survives into this
# chroot, so the value is interpolated by the host into the unquoted heredoc.
# It is the ONE policy this pass honours, and it is not a new one: it is the same
# opt-out the requested-atom completeness gate already reads, so an operator who
# has accepted missing packages is not blocked by a fetch failure either.
# Unlike the plan lib there is NO no-op fallback: a missing lib is fatal at the
# staging cp above, so reaching this line without the file is impossible.
HUGMESH_ALLOW_MISSING_PACKAGES=${ALLOW_MISSING_PACKAGES}
. /tmp/hugmesh-emerge-prefetch-lib.sh
# ── END payload PRE-FETCH (in-chroot init) ───────────────────────────────────
# ── DISTDIR watchdog (in-chroot init; issue #322 box 3) ──────────────────────
# Sourced here, started just before the world merge and stopped right after the
# image merge (see the calls next to _emerge_notice_sink). No-op fallback when
# the staging cp above failed: the watchdog is a report, never a gate.
if [ -f /tmp/hugmesh-distdir-watchdog-lib.sh ]; then
    . /tmp/hugmesh-distdir-watchdog-lib.sh
else
    echo "[build-x86] WARN: DISTDIR watchdog lib not staged — a stalled background fetch will not be reported"
    hugmesh_distdir_watchdog_start() { return 0; }
    hugmesh_distdir_watchdog_stop() { return 0; }
fi
# ── END DISTDIR watchdog (in-chroot init) ────────────────────────────────────
# ── PAYLOAD PLAN FAIL-FAST GATE (issue #223) ──────────────────────────────────
# When the image plan preview resolves, this is a no-op. When it FAILS, the lib
# keeps the resolver output at the path below, and this gate decides honestly:
#   * KEYWORD/MASK wall  -> the payload merge runs with
#     --autounmask-keep-keywords=y --autounmask-keep-masks=y, which NEVER
#     applies keyword or mask changes, so that merge is GUARANTEED to fail —
#     print the exact needed pre-seeds and exit 1 NOW instead of building on.
#     Session 20260831-183101-a9dc56 continued ~15 minutes past
#     "Emerge plan: image unavailable" to a certain stage4-incomplete error.
#   * USE wall (the resolver probe below names "USE changes are necessary")
#     -> ALSO exit 1, printing the package.use lines to pre-seed. The merge
#     CANNOT apply USE changes: EMERGE_DEFAULT_OPTS carries
#     --binpkg-respect-use=y, and with that set portage leaves its automatic
#     changes OFF unless --autounmask=y is given explicitly
#     (_emerge/create_depgraph_params.py: autounmask_use becomes "n", so
#     autounmask stays None). --autounmask-continue=y then has nothing to
#     apply. Measured 2026-10-21 by replaying the failed desktop build's own
#     sysroot: the merge's exact options print the wall, the same options plus
#     --autounmask=y print the USE change. That build continued past this gate
#     on the old "USE changes self-heal" belief and died on the same wall.
#   * anything else (no verdict, slot conflict with no needed change) -> loud
#     WARN and continue: the merge decides.
# --no-emerge-plan, a preview timeout, or an unstaged lib leave no keep-file, so
# the old behaviour (merge decides) is untouched in every degraded mode.
# HEREDOC SAFETY: chroot-side expansions below are backslash-escaped; no
# backticks and no dollar-parens anywhere in this block, comments included.
hugmesh_payload_plan_gate() {
    kept=/tmp/hugmesh-emerge-plan-image-pretend-failed.log
    [ -f "\${kept}" ] || return 0
    # DISCRIMINATOR: match only text that is UNIQUE to an autounmask wall.
    # "masked by:" is NOT — portage renders that same "- cpv (masked by: ...)"
    # line from show_masked_packages() for the real wall AND for two purely
    # INFORMATIONAL blocks that display_problems() prints from the very same
    # dump: "The following installed packages are masked:" and "The following
    # updates are masked by LICENSE changes:". A sysroot holding any masked
    # installed package therefore carried that token into every dump — including
    # the USE-only failures this gate deliberately lets continue — and the merge
    # that --autounmask-continue=y could have self-healed died here instead.
    # Routine here, not exotic: this repo masks >=sys-devel/gettext-0.23 into
    # every role and the pre-image gettext downgrade is a tolerated failure.
    # "have been masked" comes only from the unsatisfied-dep wall ("All ebuilds
    # that could satisfy X have been masked."), so it stays. License walls keep
    # the pre-gate behaviour on purpose: WARN and let the merge decide.
    if grep -Eq 'have been masked|keyword changes are necessary|mask changes are necessary' "\${kept}"; then
        echo "[build-x86] ERROR: payload --pretend resolution failed on a KEYWORD/MASK wall."
        echo "[build-x86] The payload merge keeps keyword/mask decisions explicit"
        echo "[build-x86] (--autounmask-keep-keywords=y --autounmask-keep-masks=y), so it cannot"
        echo "[build-x86] apply the changes below and is guaranteed to fail — failing fast instead"
        echo "[build-x86] of continuing to a certain stage4-incomplete error."
        echo "[build-x86] ===== RESOLVER OUTPUT: what the payload needs ====="
        grep -E 'USE changes|keyword changes|mask changes|^# |^>=|^<|^=|Change USE|necessary|masked by|have been masked|^- ' "\${kept}" || true
        echo "[build-x86] ===== END RESOLVER OUTPUT ====="
        echo "[build-x86] Pre-seed keyword lines into specs-x86/portage/package.accept_keywords/"
        echo "[build-x86] (role-gated; see the qt6 file) and USE lines into"
        echo "[build-x86] specs-x86/portage/package.use/, then rebuild. (Issue #223.)"
        exit 1
    fi
    # The text above is the FAST path, not the whole story. It only fires on
    # error text portage prints when the resolver was ALLOWED to consider a
    # keyword/mask change. The payload preview mirrors the merge's own option
    # vector, which includes --autounmask-keep-keywords=y --autounmask-keep-masks=y,
    # so for a keyword problem that portage can route around by picking an OLDER
    # stable version it prints no wall at all — it prints a SLOT CONFLICT
    # between the version the unmaskable packages want and the version everything
    # else wants. Session 20260907-190340-70b501 (standalone-thick) died exactly
    # that way: the preview failed with "Multiple package instances within a
    # single package slot ... dev-qt/qtbase:6", this gate saw no wall token and
    # waved it through, and ~11 minutes later the real merge printed the SAME
    # conflict and then an AUTOUNMASK-PRETEND dump naming the two keyword lines
    # that would have fixed it. Matching more error SHAPES would just move the
    # blind spot, so do not guess from the text: ASK THE RESOLVER what the fix
    # costs. One --pretend --autounmask pass computes the complete change set;
    # if any of it is a keyword or mask change, the merge below is configured to
    # never apply it and is therefore guaranteed to fail, exactly like the
    # textual wall above. USE changes are NOT self-healing either (see the
    # header: --autounmask-continue=y is inert under --binpkg-respect-use=y).
    # This runs ONLY on the already-failed path, so it costs one extra resolution
    # in a build that was otherwise heading for a certain 10+ minute dead end;
    # --no-emerge-plan leaves no keep-file and skips the gate entirely.
    probe=/tmp/hugmesh-payload-autounmask-probe.log
    # The redirection below is a TRUNCATING ">" on purpose, and the gate reads
    # back only what THIS resolution wrote. A resumed sysroot persists /tmp, so
    # an appending ">>" would let a probe kept from an EARLIER build abort a run
    # whose resolution is fine — the same trap the plan lib clears its own
    # keep-file for.
    echo "[build-x86] payload --pretend failed with no keyword/mask wall in its text."
    echo "[build-x86] Asking the resolver whether the fix needs keyword/mask/USE changes"
    echo "[build-x86] (one --autounmask --pretend pass; the merge below cannot apply those)..."
    # Watchdog: every other resolution in this builder is bounded, and this one
    # must be too — a probe that hangs would hang the whole build, which is worse
    # than the dead end it exists to prevent. Reuses the plan preview knob so
    # there is one number to tune. A probe that times out (or that a coreutils-
    # less chroot could not bound) leaves no keyword text and therefore CONTINUES:
    # a probe that could not answer must never be read as a verdict.
    probe_timeout=""
    command -v timeout >/dev/null 2>&1 && probe_timeout="timeout \${EMERGE_PLAN_TIMEOUT:-1800}"
    \${probe_timeout} emerge --pretend --update --deep --newuse --keep-going \
        --autounmask=y --autounmask-write=n --autounmask-backtrack=y \
        --exclude sys-apps/portage ${EMERGE_EXCLUDE} ${PKGS} > "\${probe}" 2>&1 || true
    if grep -Eq 'keyword changes are necessary|mask changes are necessary' "\${probe}"; then
        echo "[build-x86] ERROR: the payload needs KEYWORD/MASK changes to resolve."
        echo "[build-x86] The payload merge keeps keyword/mask decisions explicit"
        echo "[build-x86] (--autounmask-keep-keywords=y --autounmask-keep-masks=y), so it cannot"
        echo "[build-x86] apply the changes below and is guaranteed to fail — failing fast instead"
        echo "[build-x86] of continuing to a certain stage4-incomplete error."
        echo "[build-x86] ===== RESOLVER OUTPUT: what the payload needs ====="
        grep -E 'USE changes|keyword changes|mask changes|^# |^>=|^<|^=|Change USE|necessary' "\${probe}" || true
        echo "[build-x86] ===== END RESOLVER OUTPUT ====="
        echo "[build-x86] Pre-seed keyword lines into specs-x86/portage/package.accept_keywords/"
        echo "[build-x86] (role-gated; see the qt6 file) and USE lines into"
        echo "[build-x86] specs-x86/portage/package.use/, then rebuild. (Issues #223, #317.)"
        echo "[build-x86] A keyword change naming ONE member of a lockstep-versioned set"
        echo "[build-x86] (dev-qt, kde-frameworks, kde-plasma) means the whole set is split —"
        echo "[build-x86] widen the spec to the CATEGORY rather than adding that one atom."
        exit 1
    fi
    # USE wall: equally certain to fail, see the header above. grep -a: an
    # emerge log can carry a NUL byte, and GNU grep then prints "binary file
    # matches" instead of the lines, so the operator would not see what to
    # pre-seed (test-qt6-keyword-preseeds.sh 6h pins the printed line).
    if grep -aEq 'USE changes are necessary' "\${probe}"; then
        echo "[build-x86] ERROR: the payload needs USE changes to resolve."
        echo "[build-x86] The payload merge cannot apply them: --binpkg-respect-use=y (in"
        echo "[build-x86] EMERGE_DEFAULT_OPTS) turns portage's automatic USE changes off unless"
        echo "[build-x86] --autounmask=y is given, so --autounmask-continue=y has nothing to apply."
        echo "[build-x86] Failing fast instead of continuing to a certain stage4-incomplete error."
        echo "[build-x86] ===== RESOLVER OUTPUT: what the payload needs ====="
        grep -aE 'USE changes|^# |^>=|^<|^=|Change USE|necessary' "\${probe}" || true
        echo "[build-x86] ===== END RESOLVER OUTPUT ====="
        echo "[build-x86] Pre-seed these lines into specs-x86/portage/package.use/ (the file the"
        echo "[build-x86] role installs: desktop, capable, gpu, ...), then rebuild. Portage names"
        echo "[build-x86] only the FIRST change it needs, so replay the resolution after pre-seeding"
        echo "[build-x86] (emerge --pretend inside the kept sysroot) before starting a new build."
        exit 1
    fi
    echo "[build-x86] WARN: payload --pretend resolution failed, and the resolver named no"
    echo "[build-x86]       keyword, mask or USE change — continuing; the merge below decides."
    echo "[build-x86]       If it fails, see its AUTOUNMASK-PRETEND dump."
    return 0
}
# ── END payload plan fail-fast gate ───────────────────────────────────────────
# ── EMERGE-GROUP BANNERS (Studio package sub-listing) ─────────────────────────
# Each "==> Emerge group: GROUP" line tells the Studio which of image|tools|
# dependencies|system|world the FOLLOWING ">>> Emerging (N of M) cat/pn-ver"
# stream belongs to, so the GUI can sub-list packages under the right group for
# BOTH mesh/node and standalone/client roles (they share this builder — the role
# only changes \${PKGS}, never which emerges run).
# One banner per contiguous run of the SAME group, not one per emerge command: a
# group is a SECTION of the stream (the parser holds the group until the next
# transition), so re-announcing "system" between baselayout and gettext would add
# a second, meaningless step to the job-level phase ladder.
# echo, not banner(): this runs inside the chroot payload, where the host's
# banner() shell function does not exist. progress_parse.py matches the "==> "
# TEXT (_BANNER_RE, progress_parse.py:39), so the two are equivalent.
# HEREDOC SAFETY: this sits in the UNQUOTED CHROOT heredoc — every line added
# here (comments INCLUDED, see the locale-gen note above) is deliberately free of
# unescaped dollar signs, backticks and dollar-parens, so the HOST shell expands
# nothing of it. tests/build-matrix/check.sh's emerge-group-banners probe
# re-verifies that mechanically on every run.
# system: sys-apps/portage + sys-apps/baselayout + the gettext downgrade are
# profile/base-layer packages (the package manager itself, the filesystem
# layout and the .mo-collision pin), not payload.
echo "==> Emerge group: system"
# ── sys-apps/portage FIRST and ALONE ──────────────────────────────────────────
# portage must NEVER self-upgrade in the middle of a long emerge: the running
# python keeps its old import graph while the merge replaces portage's files on
# disk, and the very next merge of that same run dies importing a module the
# upgrade moved. Live evidence (out/sessions/20260725-061608-978c99/build.log):
# sys-apps/portage-3.0.81.2 merged as "(238 of 258)" mid-run, then "(239 of
# 258)" died with
#   ModuleNotFoundError: No module named 'portage.util.env_update'
#   >>> Failed to install sys-apps/groff-1.23.0-r2, Log file:
# and the resumed run dropped 17 core packages (pam, dbus, gtk+3, polkit, ...)
# under --keep-going, with 3 more merges dying the same ">>> Failed to install"
# death (groff, elogind, pam_wrapper) — all shipped as PROD artifacts with
# exit 0. Session 20260724-013844-53b498 lost app-admin/perl-cleaner
# ("(67 of 67)") the same way. So: bring portage current in its OWN
# single-package emerge (the run ends right after the self-replace — the
# sequence emerge itself nags for), and belt-and-suspenders EXCLUDE it from
# the long passes below so a failed oneshot can never re-queue the
# self-upgrade mid-run. It sits at the TOP of the 'system' group: the merges
# after it are then served by the CURRENT portage, and the Studio lists the
# package manager under system rather than under whatever group a later
# banner (e.g. Steam's 'tools') happens to have opened.
# --newuse, not just --update: without it this emerge is a NO-OP whenever the seed
# already carries the newest sys-apps/portage, so the package manager keeps the
# SEED's USE — including its PYTHON_TARGETS — while --exclude sys-apps/portage
# below stops any later pass from ever reconciling it. That is exactly how session
# 20260729-233913-719d4e wedged: the seed portage stayed on python3_13/python3_14
# (BUILD_TIME 07-13, never rebuilt) and its app-portage/gemato kept demanding
# those targets from the same dev-python slots the payload was resolving, giving
# "Multiple package instances within a single package slot". The baselayout line
# directly below already carries --newuse for the same reason.
emerge --oneshot --update --newuse sys-apps/portage \
    || echo "[build-x86] WARN: standalone sys-apps/portage update failed; continuing with the seed portage (the passes below exclude it, so the mid-run self-replace hazard stays closed)"
# The self-update above just replaced portage/util/file_copy.py with the pristine
# upstream file, undoing the sendfile-noise patch pcs_quiet_sendfile_noise applied
# to this sysroot before the chroot. Re-apply it HERE, before the @world and
# payload passes below merge hundreds of thousands of files under it — otherwise
# each one logs a full "_do_sendfile failed unexpectedly" WARNING traceback
# (~300k lines, measured) and drowns the Studio log pane. Idempotent, and never
# fatal: rc 2 (no portage found) and rc 3 (upstream rewrote file_copy.py, so the
# pin needs a human) both degrade to a warning. Root cause and refs live in
# scripts/patch-portage-file-copy.py.
# --backup: the self-update above may have installed a DIFFERENT portage version, so
# the pristine bytes the pre-chroot patch saved are now the OLD version's. Re-saving
# here (patch_one overwrites the copy on every real patch) is what makes the revert
# before packaging restore the file this image actually merged with. Spelled "/"
# because we are inside the chroot; the revert spells the same file "SYSROOT" from
# outside, which is why the copy has to live BESIDE the file, not in a root-keyed
# sidecar tree.
if [ -f /tmp/hugmesh-patch-portage-file-copy.py ]; then
    python3 /tmp/hugmesh-patch-portage-file-copy.py --backup / \
        || echo "[build-x86] WARN: sendfile-noise re-patch after the portage self-update failed; the payload emerge log will carry a traceback per merged file"
else
    echo "[build-x86] WARN: sendfile-noise patcher not staged — the payload emerge log will carry a traceback per merged file"
fi
emerge --oneshot --update --newuse sys-apps/baselayout || true
# gettext-0.23.x empty-\$(DOMAIN) .mo-collision pin (see package.mask/gettext):
# the stage3 seed ships gettext-0.23.2, so the mask (which only blocks upgrades)
# cannot help until gettext is first actively downgraded to the stable 0.22.5-r2
# BEFORE the first eautoreconf+autopoint consumer in @world regenerates its po
# infra. Non-fatal: if the tree lacks a <0.23 candidate on a given sync, the mask
# + the INSTALL_MASK dodge still prevent the literal '.mo' from shipping.
emerge --oneshot --update "<sys-devel/gettext-0.23" \
    || echo "[build-x86] WARN: gettext downgrade to <0.23 unavailable; relying on INSTALL_MASK"
${INTLTOOL_PRESEED}
${GLIBUTILS_PRESEED}
${STEAM_OVERLAY_SETUP}
# ── PAYLOAD PRE-FETCH, BEFORE EVERY PAYLOAD MERGE (issue #322 slice 2) ───────
# Decision 24 on #347, operator 2026-09-16: "A: fetch everything first" — one
# foreground pass that downloads every distfile the whole payload needs, up
# front, accepting that fetching no longer overlaps compiling (measured ~+30-55
# min on a cold DISTDIR at this box's 3 MB/s; about zero on a warm one, which is
# what the shared-binpkg fleet cache gives).
#
# WHY IT SITS HERE AND NOT ABOVE THE SYSTEM GROUP. It was written directly above
# "Emerge group: system" and that placement made the pass a GUARANTEED no-op on
# the build class #322 was filed about. --steam native is the DEFAULT and
# --role standalone-thick sets ROLE_CLIENT, so specs-x86/portage/
# packages-steam-native.list (games-util/steam-launcher) is inside \${PKGS} — and
# steam-launcher lives in the steam-overlay, which nothing enables until
# \${STEAM_OVERLAY_SETUP} runs a few lines above. specs-x86/ pre-seeds no
# repos.conf entry for it. Resolving there therefore ends in "there are no
# ebuilds to satisfy", which the lib classifies as a resolver wall and reports as
# "PRE-FETCH SKIPPED ... the build continues UNPROTECTED" — i.e. it would have
# skipped on exactly the standalone-thick run (20260908T095149Z) that lost
# media-fonts/noto and took kde-plasma/plasma-meta with it.
#
# So the pass runs AFTER the base layer and the overlay sync, and BEFORE every
# merge that is payload: the world group and the image group are both below this
# line. The only merges above it are the system group — sys-apps/portage,
# sys-apps/baselayout and the gettext downgrade, which the builder's own comment
# calls "profile/base-layer packages ..., not payload" — a few minutes of
# heavily-mirrored base packages, not the hours #322 is about. Resolving here is
# also strictly BETTER than resolving above: portage and baselayout are current,
# so the graph this fetches is closer to the graph the merges below actually
# resolve. (The repo's own payload-plan gate for #223 makes the same trade and
# runs later still, just above the image group.)
#
# The argument vector deliberately mirrors the two real merges below so the
# graph resolved here is the graph they merge: the same --update --deep --newuse,
# the same portage exclusion, the same EMERGE_EXCLUDE, and both sets (the literal
# world set and the role payload) in ONE resolution. --keep-going is what makes a
# single run report EVERY unfetchable file instead of stopping at the first.
# --autounmask-continue is deliberately NOT here; the lib says why at length.
#
# Non-fatal ONLY under --allow-missing-packages, which is the same opt-out the
# requested-atom completeness gate honours. Otherwise a distfile that cannot be
# downloaded ends the build HERE, before a single payload package is compiled,
# rather than at that gate hours later with the package silently dropped by
# --keep-going.
# HEREDOC SAFETY: this sits in the UNQUOTED CHROOT heredoc. \${HUGMESH_ALLOW_MISSING_PACKAGES}
# below is ESCAPED on purpose — it is a CHROOT-side name (set from the host value
# a few lines into the heredoc), and an unescaped spelling made the HOST expand it
# under set -u, killing every x86 build at the chroot with "unbound variable".
if hugmesh_prefetch_payload --update --deep --newuse --keep-going \
     --exclude sys-apps/portage ${EMERGE_EXCLUDE} @world ${PKGS}; then
    :
elif [ "\${HUGMESH_ALLOW_MISSING_PACKAGES}" = "true" ]; then
    echo "[build-x86] WARN: pre-fetch failed, but --allow-missing-packages is set — continuing. Expect the named packages to be dropped by --keep-going and reported by the completeness gate."
else
    echo "[build-x86] ERROR: aborting before the first merge — see the pre-fetch errors above. Re-run with --allow-missing-packages to build without those packages." >&2
    exit 1
fi
# ── END payload PRE-FETCH ────────────────────────────────────────────────────
# Stream-mirror emerge output while extracting the three failure-notice shapes
# portage emits under --keep-going (consumed by the EMERGE FAILURE-NOTICE GATE
# below). awk, not tee with a process substitution: the pipeline only completes
# after awk exits, so the sink file is fully written when the gate reads it —
# no process-substitution flush race, no bash-5.1 wait dependency. (And per the
# NB above: NO backticks/dollar-parens anywhere in this heredoc, comments
# included — a backticked tee example here EXECUTED at host render and ate the
# operator's stdin, hanging the build at this very phase.) Byte shapes taken
# verbatim from out/sessions/20260725-061608-978c99/build.log — note the drop
# notice WRAPS mid-phrase (" * emerge --keep-going: x11-themes/adwaita-icon-
# theme-legacy-46.2 dropped" / " * because it requires x11-libs/gtk+:3"), so
# matching the full phrase "dropped because it requires" would MISS lines; the
# stable anchor is the " * emerge --keep-going: " prefix, which only the FIRST
# line of each notice carries (continuations are " * " + text).
_emerge_notice_sink() {
    awk '/^>>> Failed to (emerge|install) / || /^ \* emerge --keep-going: / { print >> "/tmp/hugmesh-emerge-failures.log" } { print }'
}
: > /tmp/hugmesh-emerge-failures.log
# DISTDIR watchdog (issue #322 box 3): the pre-fetch above fetches in the
# foreground with visible retries, but the two merges below still fetch, in the
# background and silently, whatever it did not resolve. While they run, a
# background loop prints one WARN line when an in-progress download has written
# no bytes for 10 minutes (scripts/_distdir-watchdog-lib.sh). It removes and
# kills nothing, and it ends by itself if this shell exits before the stop call.
hugmesh_distdir_watchdog_start
# Apply our profile/USE across @world without churning the toolchain.
# ── BEGIN shared block: emerge-plan preview (world) ───────────────────────────
# Read-only --pretend pass with the SAME argument vector as the merge directly
# below (check.sh's EPL bucket pins the textual parity), emitted BEFORE the
# banner so the Studio knows the resolved list up front. Never fatal: every
# failure path prints an honest unavailable line and returns 0. This line
# host-expands the same variables as the real merge line, by design.
emerge_plan_emit world emerge --update --deep --newuse --keep-going --exclude sys-apps/portage ${EMERGE_EXCLUDE} @world
# ── END shared block: emerge-plan preview (world) ─────────────────────────────
# world: the literal @world set — its own group.
echo "==> Emerge group: world"
emerge --update --deep --newuse --keep-going --exclude sys-apps/portage ${EMERGE_EXCLUDE} @world 2>&1 | _emerge_notice_sink \
    || echo "[build-x86] WARN: @world had package failures (--keep-going); continuing"
# The role payload is its own rung on the canonical ladder (stage id
# emerge-payload) on every platform; x86 used to fold it into one big
# 'Emerge packages' stage. Announced with echo for the same reason the
# group banners are: banner() does not exist inside the chroot.
echo "==> Emerging role payload (stage4, native chroot)"
# Ensure the stage4 package set is present (deps included).
# --autounmask-continue was meant to auto-apply a required USE-flag change and
# continue the merge. It does NOT here: EMERGE_DEFAULT_OPTS carries
# --binpkg-respect-use=y, and with that portage keeps automatic changes OFF
# unless --autounmask=y is passed (measured 2026-10-21, see the payload plan
# gate). Every USE a payload package needs must therefore be PRE-SEEDED in
# specs-x86/portage/package.use, and the gate above fails fast when one is
# missing. --autounmask-keep-keywords / -keep-masks keep keyword & mask
# decisions EXPLICIT — those are pre-seeded in package.accept_keywords for a
# reproducible hardened build rather than silently pulling unstable/masked pkgs.
# image: \${PKGS} IS the role package set — the image payload itself. NOTE the
# --pretend AUTOUNMASK-PRETEND diagnostic in the failure branch below gets NO
# banner: --pretend merges nothing and emits no ">>> Emerging (N of M)" lines, so
# announcing a group there would open an empty group in the Studio.
# ── BEGIN shared block: emerge-plan preview (image) ───────────────────────────
# Same-argument --pretend preview of the payload merge directly below (EPL-
# pinned parity, one line vs the real merge's continuations). Runs AFTER the
# @world merge so the plan is resolved against the same sysroot state the
# payload merge will see. Never fatal — unavailable line + return 0 on any
# failure. Host-expands the same variables as the real merge, by design.
emerge_plan_emit image emerge --update --deep --newuse --keep-going --autounmask-continue=y --autounmask-keep-keywords=y --autounmask-keep-masks=y --exclude sys-apps/portage ${EMERGE_EXCLUDE} ${PKGS}
# ── END shared block: emerge-plan preview (image) ─────────────────────────────
# Fail fast on a keyword/mask wall the merge below cannot cross (issue #223) —
# defined next to the plan-lib init above; no-op when the plan resolved.
hugmesh_payload_plan_gate
echo "==> Emerge group: image"
emerge --update --deep --newuse --keep-going \
    --autounmask-continue=y --autounmask-keep-keywords=y --autounmask-keep-masks=y \
    --exclude sys-apps/portage \
    ${EMERGE_EXCLUDE} ${PKGS} 2>&1 | _emerge_notice_sink \
    || { echo "[build-x86] WARN: some stage4 packages failed; review the emerge output"
         # DIAGNOSTIC: --autounmask-continue applies nothing here (it is inert
         # under --binpkg-respect-use=y without an explicit --autounmask=y; see
         # the payload plan gate). A PRETEND --autounmask pass names the USE or
         # keyword change the payload needs — dump it so it can be pre-seeded
         # into the package.use specs. Portage stops at the FIRST wall it can
         # explain, so a second missing change only shows after the first is
         # pre-seeded: replay the resolution before starting a new build.
         echo "[build-x86] ===== AUTOUNMASK-PRETEND: full USE/keyword changes the payload needs ====="
         emerge --pretend --autounmask=y --autounmask-write=n --autounmask-backtrack=y \
             --keep-going --exclude sys-apps/portage ${EMERGE_EXCLUDE} ${PKGS} 2>&1 \
             | grep -E 'USE changes|keyword changes|^# |^>=|^<|^=|Change USE|necessary|masked by' \
             || true
         echo "[build-x86] ===== END AUTOUNMASK-PRETEND ====="; }
# Both payload merges are done: nothing below fetches, so stop the watchdog.
hugmesh_distdir_watchdog_stop
# Rebuild the dynamic-linker cache: with sandbox/postinst hooks disabled in this
# chroot, ldconfig can be skipped after a merge, leaving e.g. libsqlite3.so.0
# present on disk but absent from /etc/ld.so.cache — python wheel builds then die
# with "libsqlite3.so.0: cannot open shared object file" and cascade-fail the
# whole python-dependent package set. Refresh it explicitly before depending on it.
ldconfig 2>/dev/null || true
# The packages.list payload is MANDATORY for a usable role image — fail LOUDLY
# if the core set is missing rather than emit a payload-less stage4 (this
# happened silently for every x86 role until the DONT_MOUNT_BOOT fix above).
missing=""
for b in grub-install dracut parted jq nmcli ${SNAP_ROLE_BINS}; do
    command -v "\${b}" >/dev/null || missing="\${missing} \${b}"
done
if [ -n "\${missing}" ]; then
    echo "[build-x86] ERROR: stage4 payload incomplete — missing:\${missing}"
    echo "[build-x86]        packages.list did not merge; review the emerge output above."
    exit 1
fi
# ── REQUESTED-ATOM COMPLETENESS GATE ──────────────────────────────────────────
# The binary probe above only covers a HANDFUL of well-known commands, so a
# package that fails under --keep-going ships a SILENTLY DEGRADED image that
# still looks like a clean build. That is not theoretical: app-office/
# libreoffice failed check-if-root ("Building LibreOffice as root is a very bad
# idea") on 2026-07-25 and session 20260725-061608-978c99 went right on to emit
# a complete set of standalone-unaffiliated PROD artifacts with no office suite
# on them. Nothing in the build said a word.
#
# So: assert that EVERY atom we asked for is actually installed. portage's own
# vardb match() is the authority (one python startup for the whole set — a
# per-atom portageq loop would add minutes), and it understands every atom form
# the lists can carry (plain cat/pn, =cat/pn-ver, <cat/pn-ver, slots, virtuals).
# Anything portage cannot parse is reported rather than skipped.
printf '%s\n' ${PKGS} > /tmp/hugmesh-requested-atoms.txt
: > /tmp/hugmesh-missing-atoms.txt
# Guarded: a gate that ABORTS a six-hour build because its own tooling misfired
# would be worse than the hole it closes, so tooling failure is a loud WARN and
# only a real missing package is fatal. (portage itself is python3, so the
# fallback branch is unreachable in practice — it exists to stay honest.)
if command -v python3 >/dev/null 2>&1; then
    python3 - <<'PYEOF' > /tmp/hugmesh-missing-atoms.txt || echo "[build-x86] WARN: completeness gate could not run (portage python API error) — package set NOT verified" >&2
import portage
vardb = portage.db[portage.settings["EROOT"]]["vartree"].dbapi
seen, out = set(), []
with open("/tmp/hugmesh-requested-atoms.txt") as fh:
    for line in fh:
        atom = line.strip()
        if not atom or atom in seen:
            continue
        seen.add(atom)
        try:
            if not vardb.match(atom):
                out.append(atom)
        except Exception as exc:
            out.append("%s  (unparsable atom: %s)" % (atom, exc))
# Emit NOTHING when nothing is missing. Joining an empty list still prints a
# bare newline, which is a 1-byte file — and -s is TRUE for that, so the
# gate failed EVERY clean build with "1 requested package(s) are NOT installed"
# followed by a blank line. That is exactly what killed the 2026-07-29 x86 pki
# mesh build (out/sessions/20260729-065121-ce11e0/build-pki.x86.log) after a
# fully successful emerge. The shell side below now also counts NON-BLANK lines,
# so either guard alone is sufficient.
if out:
    print("\n".join(out))
PYEOF
else
    echo "[build-x86] WARN: python3 absent — requested-atom completeness gate SKIPPED" >&2
fi
_missing_n=\$(grep -c '[^[:space:]]' /tmp/hugmesh-missing-atoms.txt 2>/dev/null || true)
[ -n "\${_missing_n}" ] || _missing_n=0
if [ "\${_missing_n}" -gt 0 ]; then
    echo "[build-x86] ERROR: \${_missing_n} requested package(s) are NOT installed:"
    sed 's/^/[build-x86]          /' /tmp/hugmesh-missing-atoms.txt
    echo "[build-x86]        The emerge above ran with --keep-going, so these failed WITHOUT"
    echo "[build-x86]        aborting it. Their per-package logs are in /var/log/portage/build/."
    if [ "${ALLOW_MISSING_PACKAGES}" = "true" ]; then
        echo "[build-x86] WARN: --allow-missing-packages given — shipping a DEGRADED image anyway."
    else
        echo "[build-x86]        Fix them, or rebuild with --allow-missing-packages to accept a"
        echo "[build-x86]        knowingly degraded image."
        exit 1
    fi
else
    echo "[build-x86] Package completeness: all \$(sort -u /tmp/hugmesh-requested-atoms.txt | grep -c .) requested atoms installed."
fi
# ── EMERGE FAILURE-NOTICE GATE ────────────────────────────────────────────────
# The requested-atom gate above only verifies atoms WE asked for. A DEPENDENCY
# that fails ships just as silently: session 20260725-061608-978c99 lost 20 core
# packages (sys-libs/pam, sys-apps/dbus, x11-libs/gtk+, sys-auth/polkit, ... —
# 17 dropped + groff/elogind/pam_wrapper dead in the merge phase) to
# an emerge --keep-going cascade — none of them requested atoms — and still
# emitted PROD artifacts with exit 0. The only trace was in the emerge output:
#   >>> Failed to install sys-apps/groff-1.23.0-r2, Log file:
#    * emerge --keep-going: sys-apps/dbus-1.16.2 dropped because it requires sys-
# ">>> Failed to install" (a MERGE-phase death, e.g. the portage self-upgrade
# ModuleNotFoundError above) and the "dropped because it requires" cascade are
# shapes no assertion ever looked at. The _emerge_notice_sink captured every
# such line; here each named package is VERIFIED against portage's vardb (a
# later pass may legitimately have healed it — e.g. autounmask on the second
# emerge), and anything still absent fails the build. Exact-version match on
# purpose: the failed cpv absent from vardb is the signal; an OLD version left
# behind by the failed upgrade must NOT count as healed (groff was exactly
# that case). Unparsable/wrapped notices count as failures — fail closed.
if [ -s /tmp/hugmesh-emerge-failures.log ]; then
    sort -u /tmp/hugmesh-emerge-failures.log > /tmp/hugmesh-emerge-failures.uniq
    : > /tmp/hugmesh-emerge-still-broken.txt
    if command -v python3 >/dev/null 2>&1; then
        python3 - <<'PYEOF' > /tmp/hugmesh-emerge-still-broken.txt || echo "[build-x86] WARN: failure-notice gate could not run (portage python API error) — emerge failure notices NOT verified" >&2
import re
import portage
vardb = portage.db[portage.settings["EROOT"]]["vartree"].dbapi
pat_fail = re.compile(r'>>> Failed to (?:emerge|install) (\S+)')
pat_drop = re.compile(r'\* emerge --keep-going: (\S+)')
seen, still = set(), []
with open("/tmp/hugmesh-emerge-failures.uniq") as fh:
    for line in fh:
        line = line.rstrip("\n")
        if not line.strip():
            continue
        m = pat_fail.search(line) or pat_drop.search(line)
        if not m:
            still.append(line.strip() + "  [unparsable notice - counted as failed]")
            continue
        cpv = m.group(1).rstrip(",")
        if cpv in seen:
            continue
        seen.add(cpv)
        try:
            if not vardb.match("=" + cpv):
                still.append(cpv + "  (" + line.strip() + ")")
        except Exception as exc:
            still.append(cpv + "  [unverifiable atom: " + str(exc) + " - counted as failed]")
# Emit NOTHING when clean — print("\n".join([])) writes a 1-byte newline the
# shell side would miscount (the exact bug the requested-atom gate shipped once;
# see its comment). Same guard here.
if still:
    print("\n".join(still))
PYEOF
    else
        # No python3 = no vardb verification; treat every notice as unresolved.
        cp /tmp/hugmesh-emerge-failures.uniq /tmp/hugmesh-emerge-still-broken.txt
    fi
    _broken_n=\$(grep -c '[^[:space:]]' /tmp/hugmesh-emerge-still-broken.txt 2>/dev/null || true)
    [ -n "\${_broken_n}" ] || _broken_n=0
    if [ "\${_broken_n}" -gt 0 ]; then
        echo "[build-x86] ERROR: emerge reported \${_broken_n} failed/dropped merge(s) still absent from the system:"
        sed 's/^/[build-x86]          /' /tmp/hugmesh-emerge-still-broken.txt
        echo "[build-x86]        These are dependency-level failures the requested-atom gate cannot see"
        echo "[build-x86]        (a dep is not a requested atom). Per-package logs: /var/log/portage/build/."
        if [ "${ALLOW_MISSING_PACKAGES}" = "true" ]; then
            echo "[build-x86] WARN: --allow-missing-packages given — shipping a DEGRADED image anyway."
        else
            echo "[build-x86]        Fix them, or rebuild with --allow-missing-packages to accept a"
            echo "[build-x86]        knowingly degraded image."
            exit 1
        fi
    else
        _notice_n=\$(grep -c '[^[:space:]]' /tmp/hugmesh-emerge-failures.uniq 2>/dev/null || true)
        echo "[build-x86] Emerge failure notices: \${_notice_n:-0} line(s) seen, every named package verified installed by a later pass."
    fi
else
    echo "[build-x86] Emerge failure notices: none."
fi
CHROOT

# ── --packages-only: prebuild the binpkg pool, then STOP before image assembly ──
# The chroot emerge above populated PKGDIR under FEATURES=buildpkg — the SHARED
# per-arch pool (${X86_POOL_DIR}, bind-mounted at /var/cache/binpkgs) when sharing
# is on, the chroot-internal ${SYSROOT}/var/cache/binpkgs with --no-shared-assets.
# In --packages-only mode we exit NOW — before Phase 6 (mesh), the kernel, and
# image/ISO/squashfs assembly — so the ONLY output is the binpkg pool a later
# per-role image build reuses via --usepkg. With the shared pool that pool lives
# OUTSIDE the sysroot and survives everything (the EXIT trap detaches the bind);
# only the legacy private pool still needs the --resume caveat below. We never
# reach the Phase-8 clean that strips the cache, and we emit NOTHING image-shaped.
if ${PACKAGES_ONLY}; then
    ISO_CACHED=true   # belt-and-suspenders: the strip is downstream of this exit anyway
    info "--packages-only: binpkg pool prebuilt at ${X86_POOL_DIR:-${SYSROOT}/var/cache/binpkgs} — skipping image assembly (PLAN_PACKAGES_ONLY=1)"
    if [ -n "${X86_POOL_DIR}" ]; then
        info "No kernel, no mesh, no img/iso/tar emitted; every later amd64 build reuses the shared pool via --usepkg automatically."
    else
        info "No kernel, no mesh, no img/iso/tar emitted; reuse via a later --role build with --usepkg (--resume)."
    fi
    exit 0
fi

# ── 6. Mesh VPN (amd64 static binaries) ────────────────────────────
if ${SKIP_MESH}; then
    banner "SKIPPED mesh VPN (--skip-mesh)"
else
    banner "Installing mesh VPN (headscale + tailscale, amd64)"
    # Pinned versions (HEADSCALE_VERSION / TAILSCALE_VERSION) + publisher checksum
    # verification: headscale releases ship checksums.txt; tailscale ships a
    # <tgz>.sha256 sidecar. Fetch the manifest, verify sha256, ABORT on any
    # mismatch — a tampered binary can no longer reach the mesh runlevel.
    # (Mirrors the rpi5/frite/jetson builders' Phase 2.5 verification.)
    HS_REL="https://github.com/juanfont/headscale/releases/download/v${HEADSCALE_VERSION}"
    HS_BIN="${SYSROOT}/usr/bin/headscale"
    if dlv_fetch_retry "${HS_REL}/headscale_${HEADSCALE_VERSION}_linux_amd64" "${HS_BIN}"; then
        # Verify sha256 against the release checksums.txt BEFORE trusting it.
        HS_SUMS="${BUILD_ROOT}/headscale_${HEADSCALE_VERSION}_checksums.txt"
        if ! dlv_fetch "${HS_REL}/checksums.txt" "${HS_SUMS}" \
           || ! dlv_verify_from_sumsfile "${HS_BIN}" "headscale_${HEADSCALE_VERSION}_linux_amd64" "${HS_SUMS}" sha256; then
            rm -f "${HS_BIN}"
            err "headscale ${HEADSCALE_VERSION} checksum verification FAILED — refusing to ship an unverified control-plane binary."
            exit 1
        fi
        chmod +x "${HS_BIN}"
        file "${HS_BIN}" | grep -q 'ELF.*x86-64' || {
            rm -f "${HS_BIN}"
            err "headscale binary is not x86-64 — check --headscale-version"
            exit 1
        }
        info "headscale installed + sha256-verified"
    else
        rm -f "${HS_BIN}"   # curl -o may leave a truncated file behind
        err "headscale fetch failed — the image enables its service in the runlevel; aborting (use --skip-mesh to opt out)"; exit 1; fi
    if ! ${SKIP_TAILSCALE}; then
        TS_URL="https://pkgs.tailscale.com/stable/tailscale_${TAILSCALE_VERSION}_amd64.tgz"
        TGZ="${BUILD_ROOT}/tailscale_${TAILSCALE_VERSION}_amd64.tgz"
        if dlv_fetch_retry "${TS_URL}" "${TGZ}"; then
            # Verify sha256 against the published <tgz>.sha256 sidecar BEFORE extracting.
            TS_SHA="${TGZ}.sha256"
            if ! dlv_fetch "${TS_URL}.sha256" "${TS_SHA}" \
               || ! dlv_verify_sha256_sidecar "${TGZ}" "${TS_SHA}"; then
                rm -f "${TGZ}"
                err "tailscale ${TAILSCALE_VERSION} checksum verification FAILED — refusing to ship an unverified mesh client."
                exit 1
            fi
            TMP="$(mktemp -d)"; tar -C "${TMP}" -xzf "${TGZ}"
            SUB="$(find "${TMP}" -maxdepth 1 -type d -name 'tailscale_*' | head -1)"
            install -Dm0755 "${SUB}/tailscale" "${SYSROOT}/usr/bin/tailscale"
            install -Dm0755 "${SUB}/tailscaled" "${SYSROOT}/usr/sbin/tailscaled"
            rm -rf "${TMP}"; info "tailscale installed + sha256-verified"
        else err "tailscale fetch failed — tailscaled is enabled in the runlevel; aborting (use --skip-tailscale to opt out)"; exit 1; fi
    fi
fi

# ── 7. Kernel (Gentoo HARDENED kernel) ─────────────────────────────
# sys-kernel/hardened-sources (grsecurity) was removed from Gentoo in 2017. The
# modern Gentoo hardened kernel = sys-kernel/gentoo-sources built under the
# hardened profile (PIE/SSP toolchain) with the KSPP + SELinux hardening config
# fragment applied below. This step is SELF-SUFFICIENT + idempotent: the main
# package emerge may have aborted, so it re-ensures the sources + /usr/src/linux
# symlink exist before building, and fails loudly if core hardening didn't take.

# ── SIGNED-KERNEL ARTIFACT CACHE (G4) ─────────────────────────────────────────
# Compiling and signing a kernel that is byte-identical to one this fleet already
# built is pure waste: the same keys sign every device, so a kernel is reusable
# across images of the SAME board whenever board + kernel version + kernel config
# + SIGNING IDENTITY all match. Those four ARE the cache key (kc_cache_key).
#
# WHAT IS AND IS NOT SKIPPED ON A HIT. A hit replaces the COMPILE. It never
# replaces a CHECK: the DISK-INITRAMFS GATE, the build_img seal gate and the
# Secure Boot signing step all sit OUTSIDE this block and run identically on a
# hit and on a miss. The in-chroot KSPP/SELinux/k8s/LSM config assertions are the
# one thing a hit does not re-run — and they are safe to skip precisely because
# they are a pure function of (kernel source tree, assembled config), which is
# what components 2 and 3 of the key pin. Change either and the key changes.
#
# COMPONENT 3 IS WIDER THAN "the .config". The cached payload includes the
# initramfs and the unsigned UKI, so everything that decides THOSE has to be in
# the digest too, or a hit would hand back an initramfs built for a different
# world. kernel_cache_inputs() therefore also folds in --kernel-builtin and its
# keep-as-module list, the dracut drop-ins, the kernel cmdline source
# (/etc/default/grub), and the VERSIONS of dracut and systemd-utils in the
# sysroot (the sd-stub owner) — a dracut upgrade must invalidate the initramfs.
KCACHE_KEY=""; KCACHE_KVER=""; KCACHE_CFG=""; KCACHE_FP=""; KCACHE_HIT=false
KCACHE_TMP="${BUILD_ROOT}/kernel-cache-work"
# QUOTED on purpose: an array assignment performs pathname expansion, so a bare
# vmlinuz-* here would silently expand against the builder's CURRENT DIRECTORY and
# bake whatever it found into the payload list. These must reach kc_names_matching
# as literal patterns, to be expanded against ${SYSROOT}/boot and nowhere else.
KCACHE_BOOT_GLOBS=('vmlinuz' 'vmlinuz-*' 'initramfs-*.img' 'System.map*' 'config-*' '*-unsigned.efi')

# kernel_cache_inputs — write the extra key inputs to <SYSROOT>/tmp/k.cache-inputs.
# Everything here changes the CACHED ARTIFACTS without changing the config fragments.
kernel_cache_inputs() {
    local f="${SYSROOT}/tmp/k.cache-inputs" d
    mkdir -p "${SYSROOT}/tmp" 2>/dev/null || return 1
    {
        printf 'kernel-builtin=%s\n' "${KERNEL_BUILTIN}"
        printf 'uki-name=%s\n'       "${UKI_NAME}"
        # The UKI cmdline PREFIX this builder injects (root=LABEL=... ro). It is NOT in
        # /etc/default/grub — that file only carries the APPEND half (GRUB_CMDLINE_LINUX),
        # which the grub-default= digest below already covers. Without this line a change
        # to the prefix leaves the key identical, the cache HITS, and the build silently
        # ships the PREVIOUS UKI — which is exactly how a missing root= could survive a
        # rebuild that was performed to add it (2026-08-13).
        printf 'uki-cmdline-prefix=%s\n' "root=LABEL=${ROOT_LABEL} ro"
        # The SELinux UKI twins (#863 refute): a cache entry from before them holds only
        # the default UKI, so a hit would hand the sign step nothing to sign as rescue.
        printf 'uki-variants=%s\n' "${UKI_VARIANTS_CHROOT}"
        for d in "${SYSROOT}"/var/db/pkg/sys-kernel/dracut-* \
                 "${SYSROOT}"/var/db/pkg/sys-apps/systemd-utils-*; do
            [ -d "${d}" ] && printf 'pkg=%s\n' "$(basename -- "${d}")"
        done
        [ -f "${SYSROOT}/etc/default/grub" ] && \
            printf 'grub-default=%s\n' "$(kc_sha256_file "${SYSROOT}/etc/default/grub")"
        for d in "${SYSROOT}"/etc/dracut.conf.d/*; do
            [ -f "${d}" ] && printf 'dracut-conf=%s %s\n' "$(basename -- "${d}")" "$(kc_sha256_file "${d}")"
        done
    } > "${f}" 2>/dev/null || return 1
    [ -s "${f}" ] || return 1
    printf '%s' "${f}"
}

# kernel_cache_derive — set KCACHE_KEY (and its components), or leave it EMPTY.
# An empty key is a permanent MISS for this build: nothing is looked up, nothing
# is stored. Every "cannot determine X" path lands there deliberately — a missing
# component must never be papered over with a default, because that default would
# be shared by every build that also could not determine it.
kernel_cache_derive() {
    KCACHE_KEY=""; KCACHE_KVER=""; KCACHE_CFG=""; KCACHE_FP=""
    [ -n "${KERNEL_CACHE_ROOT}" ] || return 1
    local src inputs
    src="$(ls -1d "${SYSROOT}"/usr/src/linux-* 2>/dev/null | sort -V | tail -1 || true)"
    KCACHE_KVER="$(kc_kver_from_srctree "${src}" 2>/dev/null || true)"
    [ -n "${KCACHE_KVER}" ] || { kc_info "no kernel source tree yet — cache MISS (kernel version unknown)"; return 1; }
    inputs="$(kernel_cache_inputs || true)"
    [ -n "${inputs}" ] || { kc_info "cannot record the kernel cache inputs — MISS"; return 1; }
    if [ -f "${SYSROOT}/tmp/keep-module.list" ]; then
        KCACHE_CFG="$(kc_config_digest "${SYSROOT}/tmp/k.config" "${SYSROOT}/tmp/keep-module.list" "${inputs}" || true)"
    else
        KCACHE_CFG="$(kc_config_digest "${SYSROOT}/tmp/k.config" "${inputs}" || true)"
    fi
    [ -n "${KCACHE_CFG}" ] || { kc_info "cannot digest the kernel config — MISS"; return 1; }
    # The signing identity. Candidates in precedence order; the persisted org cert
    # under WORK_DIR is the fleet-wide one that signs every board's artifacts.
    KCACHE_FP="$(kc_signing_fingerprint "${SECUREBOOT_CERT}" "${SECUREBOOT_KEY}" \
                    "${WORK_DIR}/secureboot/sb.crt" || true)"
    if [ -z "${KCACHE_FP}" ]; then
        kc_info "no signing identity available yet — cache MISS (a kernel cache keyed"
        kc_info "without the signing key would survive a fleet re-key; refusing to)."
        return 1
    fi
    KCACHE_KEY="$(kc_cache_key "x86" "${KCACHE_KVER}" "${KCACHE_CFG}" "${KCACHE_FP}" || true)"
    [ -n "${KCACHE_KEY}" ] || return 1
    return 0
}

# kernel_cache_try_restore — rc 0 (and KCACHE_HIT=true) only on a VALIDATED hit
# whose payload actually unpacked. A failed unpack is treated as a corrupt entry:
# pruned, reported, and the build compiles as if the cache were empty.
kernel_cache_try_restore() {
    KCACHE_HIT=false
    [ -n "${KCACHE_KEY}" ] || return 1
    # A sysroot whose kernel an operator rebuilt by hand (kernel-reconfig-x86.sh apply)
    # is never "restored" from a cache entry built from the fragments: that would lay a
    # second kernel beside the edited one. kernel_reconfig_reset already removed the
    # edited kernel's files; recompile from the fragments (the key stays derived, so a
    # fresh fragment kernel is still cached afterwards).
    if ${KRC_FORCE_MISS:-false}; then
        kc_info "this build tree's kernel was reconfigured by hand — cache lookup skipped, recompiling from the fragments"
        return 1
    fi
    local entry
    entry="$(kc_lookup "${KERNEL_CACHE_ROOT}" "x86" "${KCACHE_KEY}" \
                "${KCACHE_KVER}" "${KCACHE_CFG}" "${KCACHE_FP}" || true)"
    [ -n "${entry}" ] || return 1
    # A cluster node needs the kernel's config in its module tree (kernel_config_preserve);
    # an entry stored before the config was cached cannot supply it, so compile again.
    if ! ${ROLE_CLIENT:-false} && ! grep -q '^file config ' "${entry}/manifest" 2>/dev/null; then
        kc_prune "${entry}" "stored before the kernel config was cached (a cluster node needs it)"
        return 1
    fi
    rm -rf "${KCACHE_TMP}"; mkdir -p "${KCACHE_TMP}" || return 1
    if ! kc_restore "${entry}" "boot.tar=${KCACHE_TMP}/boot.tar" "modules.tar=${KCACHE_TMP}/modules.tar"; then
        kc_prune "${entry}" "payload could not be read back"; return 1
    fi
    if ! kc_unpack "${KCACHE_TMP}/boot.tar" "${SYSROOT}/boot" \
       || ! kc_unpack "${KCACHE_TMP}/modules.tar" "${SYSROOT}/lib/modules"; then
        kc_prune "${entry}" "payload failed to unpack into the sysroot"
        rm -rf "${KCACHE_TMP}"; return 1
    fi
    # The final .config rides along since kernel reconfiguration (optional payload: an
    # entry stored before it simply has none, and kernel_config_preserve says so). It
    # lands OUTSIDE the sysroot — a hit leaves no .config anywhere in the image.
    KCACHE_RESTORED_CONFIG=""
    if grep -q '^file config ' "${entry}/manifest" 2>/dev/null \
       && kc_restore "${entry}" "config=${KCACHE_TMP}/config" 2>/dev/null; then
        mkdir -p "${KRC_DIR}" && cp -f "${KCACHE_TMP}/config" "${KRC_DIR}/config.from-cache" \
            && KCACHE_RESTORED_CONFIG="${KRC_DIR}/config.from-cache"
    fi
    rm -rf "${KCACHE_TMP}"
    KCACHE_HIT=true
    return 0
}

# kernel_cache_store — publish what the compile just produced. Best-effort: a
# cache that cannot be written must never fail a build that otherwise succeeded.
kernel_cache_store() {
    [ -n "${KCACHE_KEY}" ] || return 0
    local names kver
    mapfile -t names < <(kc_names_matching "${SYSROOT}/boot" "${KCACHE_BOOT_GLOBS[@]}")
    if [ "${#names[@]}" -eq 0 ]; then
        kc_warn "kernel phase produced no /boot artifacts — nothing cached"; return 0
    fi
    kver="$(ls -1 "${SYSROOT}/lib/modules" 2>/dev/null | sort -V | tail -1 || true)"
    [ -n "${kver}" ] && [ -d "${SYSROOT}/lib/modules/${kver}" ] || {
        kc_warn "no module tree under ${SYSROOT}/lib/modules — nothing cached"; return 0; }
    rm -rf "${KCACHE_TMP}"; mkdir -p "${KCACHE_TMP}" || return 0
    if kc_pack "${KCACHE_TMP}/boot.tar" "${SYSROOT}/boot" "${names[@]}" \
       && kc_pack "${KCACHE_TMP}/modules.tar" "${SYSROOT}/lib/modules" "${kver}"; then
        local -a _kc_cfg=()
        [ -s "${SYSROOT}/usr/src/linux/.config" ] && _kc_cfg=("config=${SYSROOT}/usr/src/linux/.config")
        kc_store "${KERNEL_CACHE_ROOT}" "x86" "${KCACHE_KEY}" "${KCACHE_KVER}" \
            "${KCACHE_CFG}" "${KCACHE_FP}" "build-x86-host-stage4.sh" \
            "boot.tar=${KCACHE_TMP}/boot.tar" "modules.tar=${KCACHE_TMP}/modules.tar" "${_kc_cfg[@]}" \
            && kc_info "cached this kernel for reuse (board=x86 key=${KCACHE_KEY})" \
            || kc_warn "could not publish the kernel cache entry (build unaffected)"
    else
        kc_warn "could not pack the kernel artifacts (build unaffected)"
    fi
    rm -rf "${KCACHE_TMP}"
}

# ── KERNEL RECONFIGURATION CONTRACT (scripts/kernel-reconfig-x86.sh) ───────────
# The Studio's "Kernel config…" button reopens THIS image's kernel in menuconfig after the
# build, rebuilds only the kernel + modules, re-signs the UKI and repackages the artifacts.
# It needs three things the build used to throw away or never wrote down:
#   <BUILD_ROOT>/kernel/config-<kver>   the FINAL .config (post-olddefconfig) — on a cache
#                                       hit nothing in the sysroot holds it (IKCONFIG is
#                                       off, /boot has no config-*), so it is kept here;
#   <BUILD_ROOT>/kernel-reconfig.env    the no-secret facts the repackager must reuse
#                                       (written at the very end, kernel_reconfig_env);
#   <BUILD_ROOT>/kernel/reconfigured    written BY the reconfig apply: the sysroot now
#                                       carries a hand-edited kernel (kernel_reconfig_reset).
# (KRC_DIR is set before the skippable region: a --from-step rerun needs it.)
KRC_FORCE_MISS=false
KCACHE_RESTORED_CONFIG=""

# kernel_reconfig_reset — at the start of the kernel phase. A previous run's config copy
# is stale the moment this phase starts. A `reconfigured` marker means a --resume run is
# about to rebuild over a hand-edited kernel: remove that kernel's module tree and
# initramfs (sort -V would otherwise keep picking it — "6.x-gentoo-hmtest" sorts after
# "6.x-gentoo") and force the cache lookup to MISS so the fragments recompile it.
kernel_reconfig_reset() {
    local rk
    if [ -f "${KRC_DIR}/reconfigured" ]; then
        rk="$(sed -n 's/^kver=//p' "${KRC_DIR}/reconfigured" | head -1)"
        warn "This build tree's kernel was reconfigured by hand (menuconfig${rk:+, ${rk}}); this run"
        warn "rebuilds it from the kernel fragments — the menuconfig edit is DISCARDED."
        case "${rk}" in
            ""|*/*|.|..) : ;;
            *) rm -rf "${SYSROOT}/lib/modules/${rk}" "${SYSROOT}/boot/initramfs-${rk}.img" ;;
        esac
        KRC_FORCE_MISS=true
    fi
    rm -f "${KRC_DIR}"/config-* "${KRC_DIR}/config.from-cache" "${KRC_DIR}/reconfigured" 2>/dev/null || true
}

# kernel_config_preserve — after the kernel phase (hit or miss): keep the final .config
# as <BUILD_ROOT>/kernel/config-<kver>, outside the sysroot. A cluster node role also gets
# a root-only copy in its module tree (kubeadm needs it); a client image never does.
kernel_config_preserve() {
    local kver src=""
    kver="$(ls -1 "${SYSROOT}/lib/modules" 2>/dev/null | sort -V | tail -1 || true)"
    [ -n "${kver}" ] || { warn "kernel reconfiguration: no /lib/modules tree — no kernel config kept"; return 0; }
    if ${KCACHE_HIT}; then
        src="${KCACHE_RESTORED_CONFIG}"
    elif [ -s "${SYSROOT}/usr/src/linux/.config" ]; then
        src="${SYSROOT}/usr/src/linux/.config"
    fi
    mkdir -p "${KRC_DIR}"
    if [ -n "${src}" ] && [ -s "${src}" ]; then
        cp -f "${src}" "${KRC_DIR}/config-${kver}"
        info "Kernel config kept for reconfiguration: ${KRC_DIR}/config-${kver}"
        # A cluster node also carries it, root-only: kubeadm's preflight reads the kernel's
        # config and refuses to start without it, and the running kernel does not publish
        # it (IKCONFIG is off, hardening).
        if ! ${ROLE_CLIENT:-false}; then
            install -m 0600 "${src}" "${SYSROOT}/lib/modules/${kver}/config" \
                || { err "cannot install the kernel config into the module tree (kubeadm init would refuse to start)"; exit 1; }
        fi
    else
        warn "kernel reconfiguration: this kernel came from a cache entry stored before the"
        warn "config was cached — the Studio's \"Kernel config…\" will refuse this image until it"
        warn "is rebuilt with --no-kernel-cache once."
    fi
    rm -f "${KRC_DIR}/config.from-cache"
}

if ${SKIP_KERNEL}; then
    banner "SKIPPED kernel (--skip-kernel)"
else
    banner "Building hardened kernel (native: gentoo-sources + KSPP/SELinux + k8s fragment)"
    kernel_reconfig_reset
    # Base (role-independent) hardening+k8s fragment; append the DRM driver block
    # ONLY for GPU roles. Headless roles keep just the virtio-gpu console FB.
    cp "${SPECS_DIR}/kernel/hardened-k8s.config" "${SYSROOT}/tmp/k.config"
    # A cluster node's own VPN (--vpn-conf-file); the desktop arm below has its own WireGuard case.
    if ! ${ROLE_CLIENT} && [ -n "${NN_VPN_FILE}" ] && [ -f "${SPECS_DIR}/kernel/wireguard.config" ]; then
        cat "${SPECS_DIR}/kernel/wireguard.config" >> "${SYSROOT}/tmp/k.config"
        info "Kernel: appending WireGuard fragment (CONFIG_WIREGUARD) for --vpn-conf-file"
    fi
    if ${GPU}; then
        cat "${SPECS_DIR}/kernel/gpu.config" >> "${SYSROOT}/tmp/k.config"
        info "Kernel: appending GPU/DRM fragment (gpu.config)"
        # Proprietary NVIDIA out-of-tree kmod: ensure CONFIG_MODULES + that nouveau
        # stays modular (not builtin, so the blob owns the GPU) + DRM/KMS bits.
        if ${NVIDIA_PROPRIETARY} && [ -f "${SPECS_DIR}/kernel/nvidia.config" ]; then
            cat "${SPECS_DIR}/kernel/nvidia.config" >> "${SYSROOT}/tmp/k.config"
            info "Kernel: appending NVIDIA proprietary fragment (nvidia.config)"
        fi
    else
        info "Kernel: headless (no AMD/Intel/Nouveau DRM drivers)"
    fi
    # Client desktops also need the input/HID/sound/storage/laptop-power bits the
    # k8s+GPU fragments don't carry (KMS comes from gpu.config above, GPU=true on
    # clients). chromebook adds coreboot/firmware quirks via the same fragment.
    if ${ROLE_CLIENT}; then
        cat "${SPECS_DIR}/kernel/desktop.config" >> "${SYSROOT}/tmp/k.config"
        info "Kernel: appending desktop fragment (desktop.config) for client role ${ROLE}"
        if [ -n "${EXTRA_DRIVERS:-}" ]; then
            { printf '\n# --extra-drivers %s (scripts/_extra-drivers-lib.sh)\n' "$(xd_normalize "${EXTRA_DRIVERS:-}")"
              xd_kernel_fragment config "${EXTRA_DRIVERS:-}"; } >> "${SYSROOT}/tmp/k.config"
            info "Kernel: + additional drivers: $(xd_normalize "${EXTRA_DRIVERS:-}")"
        fi
        # E-INK / e-paper display support (mainline DRM + FB controllers): RePaper
        # (Pervasive Displays), Metronome, Broadsheet, AUO K190x — built as modules
        # so they cost nothing until an e-ink panel is attached.
        if ${HOME_ENCRYPTED} && [ -f "${SPECS_DIR}/kernel/ecryptfs.config" ]; then
            cat "${SPECS_DIR}/kernel/ecryptfs.config" >> "${SYSROOT}/tmp/k.config"
            info "Kernel: appending ecryptfs fragment (CONFIG_ECRYPT_FS) for the per-user home layer"
        fi
        # WireGuard egress VPN needs the in-kernel module (NM drives it natively).
        case "${EGRESS_VPN_FILE:-${NN_VPN_FILE}}" in
            *.ovpn) : ;;   # OpenVPN is userspace (tun), no kernel fragment needed
            "")     : ;;
            *) if [ -f "${SPECS_DIR}/kernel/wireguard.config" ]; then
                   cat "${SPECS_DIR}/kernel/wireguard.config" >> "${SYSROOT}/tmp/k.config"
                   info "Kernel: appending WireGuard fragment (CONFIG_WIREGUARD) for the egress VPN"
               fi ;;
        esac
        if [ -f "${SPECS_DIR}/kernel/eink.config" ]; then
            cat "${SPECS_DIR}/kernel/eink.config" >> "${SYSROOT}/tmp/k.config"
            info "Kernel: appending e-ink display fragment (eink.config)"
        fi
        # chromebook (coreboot-UEFI target, ADR-16): on top of the generic desktop
        # fragment, pull the chromebook-specific peripheral quirks (I2C-attached
        # touchpads, the I2S audio codecs + jack detect, EC backlight/charger).
        if [ "${ROLE}" = "chromebook" ]; then
            cat "${SPECS_DIR}/kernel/chromebook.config" >> "${SYSROOT}/tmp/k.config"
            info "Kernel: appending chromebook quirks fragment (chromebook.config)"
        fi
    fi
    # --kernel-builtin: stage the keep-as-module denylist so the in-chroot replay can
    # turn `module` -> built-in (=y) for everything else + sweep base =m -> =y.
    if ${KERNEL_BUILTIN} && [ -f "${SPECS_DIR}/kernel/keep-as-module.list" ]; then
        cp "${SPECS_DIR}/kernel/keep-as-module.list" "${SYSROOT}/tmp/keep-module.list"
        info "Kernel: --kernel-builtin set — compiling in-tree config built-in (=y) except keep-as-module.list"
    fi
    # Consult the signed-kernel cache now that every fragment is assembled (the
    # assembled config IS component 3 of the key). A hit unpacks the kernel,
    # modules, initramfs and unsigned UKI straight into the sysroot and skips the
    # compile below; everything AFTER this block — Secure Boot signing, the
    # DISK-INITRAMFS GATE, build_img's seal gate — runs either way.
    kernel_cache_derive || true
    if kernel_cache_try_restore; then
        # info, NOT banner: the kernel PHASE banner is already emitted above and a
        # cache hit is not a new phase. A second banner here would be a rung the
        # Studio's progress table has no row for, stranding the ladder
        # (studio/tests/test_progress_uniformity.py caught exactly that).
        info "Kernel: RESTORED from the signed-kernel artifact cache — compile skipped."
        info "Kernel: cache key ${KCACHE_KEY} (board=x86 ${KCACHE_KVER}); every"
        info "artifact-integrity gate below still runs against the restored sysroot."
    else
    # The assert list and the compile/install recipe are files, not heredoc text, so
    # scripts/kernel-reconfig-x86.sh runs the identical ones (see the call below).
    install -m 0755 "${SCRIPT_DIR}/scripts/_x86-kernel-asserts.sh" "${SYSROOT}/tmp/hm-x86-kernel-asserts.sh"
    install -m 0755 "${SCRIPT_DIR}/scripts/_x86-kernel-install.sh" "${SYSROOT}/tmp/hm-x86-kernel-install.sh"
    # (heredoc body must stay at column 0, so the miss branch is not re-indented)
    chroot "${SYSROOT}" /bin/bash -eo pipefail <<CHROOT
KBUILTIN=${KERNEL_BUILTIN}
# (Re)ensure the hardened kernel sources are installed and /usr/src/linux is set
# — independent of whether the main stage4 emerge completed.
# EMERGE-GROUP BANNER (dependencies): sys-kernel/gentoo-sources is also listed in
# the image set (specs-x86/portage/packages.list:8), but THIS invocation is not
# the payload emerge — it is a guarded top-up whose only job is to satisfy the
# kernel build's /usr/src/linux dependency when the payload emerge did not
# complete. Grouping it under "image" would make the Studio re-open the already
# finished image group hours later to list one package, so it is "dependencies":
# it exists purely to satisfy another build step's dependency.
# Bare echo, and no dollar/backtick/dollar-paren anywhere in these lines: this is
# the UNQUOTED CHROOT heredoc, where the HOST shell expands comments too (same
# rule as the payload heredoc above).
if [ ! -e /usr/src/linux/Makefile ]; then
    echo "==> Emerge group: dependencies"
    emerge --noreplace --quiet-build sys-kernel/gentoo-sources \
        || emerge --quiet-build sys-kernel/gentoo-sources
fi
# dev-util/pahole must exist BEFORE make defconfig below: Kconfig reads its version
# while it resolves, and CONFIG_DEBUG_INFO_BTF (the hardened-k8s.config BTF block)
# is dropped by olddefconfig when it is missing. Same guarded top-up as above, with
# no group banner of its own (the banner set is pinned by tests/build-matrix/check.sh); the
# BTF assert after olddefconfig is what fails the build if this did not take.
if ! command -v pahole >/dev/null 2>&1; then
    emerge --noreplace --quiet-build dev-util/pahole \
        || emerge --quiet-build dev-util/pahole
fi
eselect kernel set 1 || true
if [ ! -e /usr/src/linux/Makefile ]; then
    echo "[build-x86] ERROR: /usr/src/linux is not set up (sys-kernel/gentoo-sources missing)"; exit 1
fi
cd /usr/src/linux
make defconfig
# Helper: is CONFIG_SYMBOL on the keep-as-module denylist? (only consulted for builtin)
_keep_module() { [ -f /tmp/keep-module.list ] && grep -qxF "\$1" /tmp/keep-module.list; }
while IFS= read -r line; do
    [[ "\${line}" =~ ^[[:space:]]*# ]] && continue
    [[ -z "\${line// }" ]] && continue
    read -r action rest <<< "\${line}"
    # --kernel-builtin: turn fragment 'module CONFIG_X' into built-in (=y) unless X is
    # on the keep-as-module denylist (out-of-tree / firmware / load-order cases).
    if [ "\${KBUILTIN}" = true ] && [ "\${action}" = module ] && ! _keep_module "\${rest}"; then
        action=enable
    fi
    eval "scripts/config --\${action} \${rest}"
done < /tmp/k.config
# --kernel-builtin sweep: promote the base defconfig's remaining =m symbols to =y too,
# except the denylist. CONFIG_MODULES stays =y (out-of-tree nvidia.ko depends on it).
# olddefconfig then drops any =y that can't satisfy deps, so this is safe.
if [ "\${KBUILTIN}" = true ]; then
    nmod=0
    for sym in \$(grep -E '^CONFIG_[A-Z0-9_]+=m\$' .config | cut -d= -f1); do
        [ "\${sym}" = CONFIG_MODULES ] && continue
        _keep_module "\${sym}" && continue
        scripts/config --enable "\${sym}"; nmod=\$((nmod+1))
    done
    scripts/config --enable CONFIG_MODULES   # never lose module loading (nvidia.ko)
    echo "[build-x86] --kernel-builtin: promoted \${nmod} modules to built-in (kept denylist + CONFIG_MODULES)"
fi
make olddefconfig
# The post-olddefconfig hardening asserts (KSPP, SELinux, SQUASHFS_XATTR, the k8s
# Service-networking + host-firewall netfilter sets, the CONFIG_LSM string and every
# name in it, BTF) and the compile/install/UKI recipe live in two plain scripts the
# host staged into /tmp just before this chroot: scripts/_x86-kernel-asserts.sh and
# scripts/_x86-kernel-install.sh. ONE list, two callers — this build, and
# scripts/kernel-reconfig-x86.sh, which rebuilds an operator's menuconfig edit
# through the SAME asserts and the SAME recipe. Both exit non-zero (naming the
# symbol / the failing step), which aborts this bash -e heredoc exactly as the
# inline copy did.
bash /tmp/hm-x86-kernel-asserts.sh "${ROLE_K8S}"
# HM_UKI_VARIANTS: the UKI_VARIANTS table (default + the SELinux -selinux-rescue and
# -selinux-enforcing-test twins); the install script builds one UKI per entry and has
# no default of its own, so a caller that forgets it fails instead of shipping no rescue.
export HM_UKI_VARIANTS="${UKI_VARIANTS_CHROOT}"
bash /tmp/hm-x86-kernel-install.sh "${JOBS}" "${ROOT_LABEL}" "${UKI_NAME}"
CHROOT
    kernel_cache_store
    fi
    kernel_config_preserve
    rm -f "${SYSROOT}/tmp/k.config" "${SYSROOT}/tmp/k.cache-inputs" \
          "${SYSROOT}/tmp/hm-x86-kernel-asserts.sh" "${SYSROOT}/tmp/hm-x86-kernel-install.sh"
    info "Gentoo hardened kernel + disk-boot initramfs installed to ${SYSROOT}/boot"
fi

# ── NVIDIA proprietary driver, AFTER the kernel ───────────────────────────────
# x11-drivers/nvidia-drivers builds an out-of-tree kmod, and its pkg_setup dies with
# "Kernel not configured; no .config found in /usr/src/linux" when the payload emerge
# runs BEFORE this kernel build (there is no configured tree yet). Under --keep-going that
# silently dropped the driver AND its reverse deps (sys-libs/libnvidia-container,
# app-containers/nvidia-container-toolkit), so an edge-ai / --nvidia image shipped with no
# NVIDIA driver and no GPU container runtime although the build exited 0. The kernel is
# configured and built in /usr/src/linux now, so merge them here (no-op when the payload
# emerge already installed them, e.g. a --resume with a warm sysroot).
if [ -n "${NV_DEFER_ATOMS:-}" ]; then
    if [ -e "${SYSROOT}/usr/src/linux/.config" ]; then
        info "NVIDIA proprietary driver: merging after the kernel build (${NV_DEFER_ATOMS# })"
        chroot "${SYSROOT}" /bin/bash -eo pipefail <<NVCHROOT || warn "NVIDIA driver merge after the kernel FAILED: the image has no proprietary NVIDIA kmod/userland (see the emerge output above)"
emerge --noreplace --keep-going --quiet-build ${NV_DEFER_ATOMS}
NVCHROOT
    else
        warn "NVIDIA proprietary driver NOT installed: no configured kernel tree (/usr/src/linux/.config) to build the kmod against (--skip-kernel?)"
    fi
fi

# ── DISK-INITRAMFS GATE (a disk-boot artifact must never seal without one) ─────
# The dracut step inside the kernel chroot above is WARN-ONLY by design (ISO-
# only/tar-only builds should not be hostage to it) — but build_img's grub.cfg
# writer then just OMITS the "initrd" line when the file is missing (see the
# `[ -n "${initrd}" ] &&` guard there), sealing an .img whose kernel boots with
# no initramfs at all: no rd.luks for an encrypted root, no dm_crypt/usb/nvme
# staging — an unbootable disk on most real hardware, shipped with exit 0. Same
# posture as build_img's grub-mkimage gate ("refusing to ship a non-booting
# .img"): when a disk-boot artifact is requested (.img, or the installer ISO —
# the system it installs boots from this same stage4 /boot) and a kernel is
# present, the MATCHING initramfs-<kver>.img must exist and be non-empty.
# <kver> is pinned to the newest /lib/modules entry: a stale initramfs left by a
# previous kernel would pass a bare existence probe and still fail to boot the
# new kernel (module tree mismatch). Runs OUTSIDE the SKIP_KERNEL conditional on
# purpose — a --resume/--skip-kernel run with a warm sysroot needs the same
# guarantee. No kernel at all stays a skip (build_img already warns + skips).
if ${BUILD_IMG} || ${INSTALLER_ISO}; then
    _gate_kver="$(ls "${SYSROOT}/lib/modules" 2>/dev/null | sort -V | tail -1 || true)"
    _gate_vmlinuz="$(ls -1 "${SYSROOT}/boot/vmlinuz-"* "${SYSROOT}/boot/vmlinuz" 2>/dev/null | head -1 || true)"
    if [ -n "${_gate_kver}" ] && [ -n "${_gate_vmlinuz}" ]; then
        if [ ! -s "${SYSROOT}/boot/initramfs-${_gate_kver}.img" ]; then
            err "disk initramfs missing or EMPTY: ${SYSROOT}/boot/initramfs-${_gate_kver}.img"
            err "dracut failed (see the WARN in the kernel phase above) or sys-kernel/dracut"
            err "is not in the payload. Sealing would ship a grub.cfg with NO initrd line —"
            err "no rd.luks unlock, no dm_crypt/usb/nvme modules; the .img/installed system"
            err "would not boot. Fix dracut, or drop the disk artifacts (--no-img and no"
            err "--installer-iso) to build the other artifact types."
            exit 1
        fi
        info "Disk-initramfs gate: initramfs-${_gate_kver}.img present ($(du -h "${SYSROOT}/boot/initramfs-${_gate_kver}.img" | cut -f1))"
    fi
fi

# ── Secure Boot: org signing-key generation + UKI signing ─────────
# Signing happens on the HOST (not in chroot) so the key stays outside the image.
# The unsigned UKI was built by dracut --uefi above inside the chroot.
# SBDIR persists across builds in WORK_DIR so the same org cert covers all roles.
# (SBDIR/SBKEY/SBCRT/SBCER are set before the skippable region: a --from-step rerun needs them.)
UKI_UNSIGNED="${SYSROOT}/boot/${UKI_NAME%.efi}-unsigned.efi"
UKI_SIGNED="${SYSROOT}/boot/${UKI_NAME}"
# A KEYS-USB / explicit signing key (--keys-usb, --secureboot-key/-cert) lets the
# UKI be signed with the key ALREADY ENROLLED in this host's firmware, so the
# reinstalled system boots under Secure Boot without re-enrolling. We stage that
# key/cert into SBDIR (converting a DER cert to PEM for sbsign) before signing.
if [ -n "${SECUREBOOT_KEY}" ] && [ -f "${SECUREBOOT_KEY}" ]; then
    mkdir -p "${SBDIR}"
    cp "${SECUREBOOT_KEY}" "${SBKEY}"; chmod 600 "${SBKEY}"
    if [ -n "${SECUREBOOT_CERT}" ] && [ -f "${SECUREBOOT_CERT}" ]; then
        case "${SECUREBOOT_CERT}" in
            *.der|*.cer) openssl x509 -inform DER -in "${SECUREBOOT_CERT}" -out "${SBCRT}" 2>/dev/null || cp "${SECUREBOOT_CERT}" "${SBCRT}" ;;
            *)           cp "${SECUREBOOT_CERT}" "${SBCRT}" ;;
        esac
    elif openssl rsa -in "${SBKEY}" -pubout >/dev/null 2>&1; then
        # No cert given: self-sign one from the provided key so sbsign has an x509.
        openssl req -new -x509 -key "${SBKEY}" -sha256 -days 3650 \
            -subj "/O=${ORG}/CN=${SB_CERT_CN} ${BRAND} (keys-usb)/" -out "${SBCRT}" 2>/dev/null || true
    fi
    [ -f "${SBCRT}" ] && openssl x509 -inform PEM -outform DER -in "${SBCRT}" -out "${SBCER}" 2>/dev/null || true
    info "Secure Boot: signing UKI with the provided KEYS key (${SECUREBOOT_KEY})"
fi
# uki_variant_paths <variant> — set _uv_u/_uv_s (unsigned/signed path) for one
# UKI_VARIANTS entry.
uki_variant_paths() {
    local suffix="${1%%:*}"
    _uv_u="${SYSROOT}/boot/${UKI_NAME%.efi}${suffix}-unsigned.efi"
    _uv_s="${SYSROOT}/boot/${UKI_NAME%.efi}${suffix}.efi"
}
# The SELinux twins must exist whenever the default does. Without the rescue UKI the
# signed chain has NO permissive entry, and the default UKI is .img entry 0 (#863
# refute, blocker 3). A missing twin used to be impossible to notice; now it stops
# the build before anything is signed or sealed.
if [ -f "${UKI_UNSIGNED}" ]; then
    for _uv in "${UKI_VARIANTS[@]}"; do
        uki_variant_paths "${_uv}"
        [ -s "${_uv_u}" ] || { err "UKI twin missing: ${_uv_u} (the default UKI was built; its SELinux variant '${_uv}' was not — see the dracut WARN above)"; exit 1; }
    done
fi
if ! ${SECURE_BOOT}; then
    warn "Secure Boot DISABLED (--no-secure-boot): UKIs left unsigned (chain won't verify)."
    for _uv in "${UKI_VARIANTS[@]}"; do
        uki_variant_paths "${_uv}"
        [ -f "${_uv_u}" ] && { cp "${_uv_u}" "${_uv_s}"; rm -f "${_uv_u}"; }
    done
elif command -v sbsign >/dev/null 2>&1 && [ -f "${UKI_UNSIGNED}" ]; then
    mkdir -p "${SBDIR}"
    if [ ! -f "${SBKEY}" ]; then
        info "Generating HugMesh org Secure Boot signing key (RSA-4096, 10 yr)"
        openssl req -newkey rsa:4096 -nodes -sha256 \
            -keyout "${SBKEY}" -x509 -days 3650 \
            -subj "/O=${SB_CERT_O}/CN=${SB_CERT_CN} ${BRAND}/" \
            -out "${SBCRT}" 2>/dev/null
        openssl x509 -inform PEM -outform DER -in "${SBCRT}" -out "${SBCER}"
        if command -v cert-to-efi-sig-list >/dev/null && command -v sign-efi-sig-list >/dev/null; then
            _sb_guid="$(cat /proc/sys/kernel/random/uuid)"
            cert-to-efi-sig-list -g "${_sb_guid}" "${SBCRT}" "${SBDIR}/db.esl"
            sign-efi-sig-list -k "${SBKEY}" -c "${SBCRT}" db \
                "${SBDIR}/db.esl" "${SBDIR}/db.auth" 2>/dev/null \
                && info "EFI db.auth enrollment payload generated at ${SBDIR}/db.auth"
        fi
    fi
    info "Signing UKIs with org Secure Boot key (default + SELinux rescue + enforcing trial)"
    for _uv in "${UKI_VARIANTS[@]}"; do
        uki_variant_paths "${_uv}"
        sbsign --key "${SBKEY}" --cert "${SBCRT}" \
            --output "${_uv_s}" "${_uv_u}" \
            && info "Signed UKI: ${_uv_s}" \
            || { warn "sbsign failed; copying unsigned UKI ${_uv_u##*/} (not verifiable under Secure Boot)"; cp "${_uv_u}" "${_uv_s}"; }
        rm -f "${_uv_u}"
    done
    # Install org cert into the rootfs for keys-provision mokutil enrollment.
    # SB_ETC_DIR comes from the boot-chain identity fold (UNAFFILIATED keeps the
    # functional enrollment certs under the neutral /etc/gentoo dir); the ESP and
    # live-ISO copies below resolve the SAME variable, so wherever this stages
    # the cert, the boot media carries it too.
    mkdir -p "${SYSROOT}${SB_ETC_DIR}"
    cp "${SBCRT}" "${SYSROOT}${SB_ETC_DIR}/sb.crt"
    cp "${SBCER}" "${SYSROOT}${SB_ETC_DIR}/sb.cer"
    [ -f "${SBDIR}/db.auth" ] && cp "${SBDIR}/db.auth" "${SYSROOT}${SB_ETC_DIR}/db.auth"
    info "Org Secure Boot cert installed to sysroot ${SB_ETC_DIR}/"
elif [ -f "${UKI_UNSIGNED}" ]; then
    warn "sbsign not found on build host (install app-crypt/sbsigntools); UKIs unsigned — Secure Boot chain won't verify"
    for _uv in "${UKI_VARIANTS[@]}"; do
        uki_variant_paths "${_uv}"
        cp "${_uv_u}" "${_uv_s}"; rm -f "${_uv_u}"
    done
fi

# ── 8. Clean ───────────────────────────────────────────────────────
umount_chroot; trap - EXIT
# The build-only sudoers grant goes HERE, on every path and before anything below can
# exit: --skip-clean keeps docs, locales, static libraries and symbols, never a root
# grant for the portage user. build_sudoers_gate checks the result before each pack.
build_sudoers_strip
info "Removed the build-only sudoers grant (portage NOPASSWD drop-in, requiretty and includedir patches)"
# Guard (shared-binpkg): the shared-pool bind must be DETACHED before ANYTHING
# below touches var/cache/binpkgs — the uncached clean's rm -rf through a live
# bind would empty the FLEET's pool, and the --cached embed below would copy the
# pool into itself. umount_chroot detaches with `umount -l ... || true`, a SILENT
# best-effort (same class as the var/tmp/portage guard inside the clean); verify.
if mountpoint -q "${SYSROOT}/var/cache/binpkgs" 2>/dev/null; then
    err "${SYSROOT}/var/cache/binpkgs is STILL a mountpoint after umount_chroot —"
    err "refusing to touch it: it is the SHARED binpkg pool every amd64 image"
    err "reuses (${X86_POOL_DIR:-<unset>}). Unmount what is still attached (as root, top to"
    err "bottom; every mount under the build system is listed), then re-run:"
    _still_mounted="$(hmr_stale_mounts "${SYSROOT}" 2>/dev/null || true)"
    [ -n "${_still_mounted}" ] || _still_mounted="$(hmr_canon "${SYSROOT}/var/cache/binpkgs")"
    hmr_stale_mount_hint "${_still_mounted}" "    " >&2
    exit 1
fi
# --cached carve-out (shared-binpkg): a CACHED image PROMISES an embedded binpkg
# cache (+ distfiles) so the installed system can rebuild/extend OFFLINE. With the
# shared pool the chroot's /var/cache/binpkgs was a bind — detached above — so the
# sysroot-side dir is now empty (or stale, on a pre-share --resume sysroot). COPY
# the pool in to honor the promise. Runs regardless of --skip-clean: the embed is
# image CONTENT, not cleanup. The pool stamp is a build-host key, not an image
# artifact, so it is dropped from the copy.
if ${ISO_CACHED:-false} && [ -n "${X86_POOL_DIR}" ]; then
    banner "CACHED image: embedding the shared binpkg pool"
    rm -rf "${SYSROOT}/var/cache/binpkgs"
    mkdir -p "${SYSROOT}/var/cache/binpkgs"
    cp -a "${X86_POOL_DIR}/." "${SYSROOT}/var/cache/binpkgs/" \
        || { err "could not embed the shared binpkg pool ${X86_POOL_DIR} into the CACHED image"; exit 1; }
    rm -f "${SYSROOT}/var/cache/binpkgs/.hugmesh-pool-fingerprint"
    info "embedded $(du -sh "${SYSROOT}/var/cache/binpkgs" 2>/dev/null | cut -f1) of binpkgs (whole per-arch pool incl. Packages index) from ${X86_POOL_DIR}"
fi
if ! ${SKIP_CLEAN}; then
    banner "Cleaning sysroot"
    # (The build-only sudoers grant is NOT removed here: it went at the top of this
    # phase, unconditionally — see build_sudoers_strip.)
    # Build-artifact bloat: binpkgs (~2.4 GiB), distfiles, docs, tmp.
    # CACHED ISO (--cached) KEEPS the binpkg cache (+ distfiles) so the installed
    # system can rebuild/extend packages OFFLINE and reinstall fast; UNCACHED prunes
    # them for a lean image (default). docs/man/tmp are always pruned.
    # Guard: umount_chroot above detaches the shared portage-scratch bind with
    # `umount -l ... || true` — a SILENT best-effort. If that bind were somehow
    # still attached, the var/tmp wipe below would empty the HOST-side scratch
    # every concurrent same-subdir build compiles in (see the flock rationale at
    # the Extract phase). Verify the detach actually happened before deleting.
    if mountpoint -q "${SYSROOT}/var/tmp/portage" 2>/dev/null; then
        err "${SYSROOT}/var/tmp/portage is STILL a mountpoint after umount_chroot —"
        err "refusing to rm -rf through the (shared) portage build scratch."
        exit 1
    fi
    rm -rf "${SYSROOT}"/usr/share/{doc,man,info}/* \
           "${SYSROOT}"/var/tmp/* "${SYSROOT}"/tmp/* 2>/dev/null || true
    if ${ISO_CACHED:-false}; then
        info "CACHED image: keeping the binpkg cache (+ distfiles) for offline rebuild/fast reinstall"
    else
        rm -rf "${SYSROOT}"/var/cache/distfiles/* "${SYSROOT}"/var/cache/binpkgs/* 2>/dev/null || true
    fi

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
         -exec strip --strip-debug {} \; 2>/dev/null || true

    # Strip unneeded symbols from ELF executables and shared libraries.
    find "${SYSROOT}"/{usr/bin,usr/sbin,usr/lib,usr/lib64,lib64} \
         -type f -executable 2>/dev/null | while read -r f; do
        strip --strip-unneeded "$f" 2>/dev/null || true
    done

    # Firmware pruning: headless server nodes don't need WiFi / Bluetooth /
    # audio firmware; GPU firmware is pruned for the non-GPU roles (pki/backend/frontend).
    if ! ${ROLE_CLIENT}; then
        rm -rf \
            "${SYSROOT}"/lib/firmware/ath/ \
            "${SYSROOT}"/lib/firmware/ath6k/ \
            "${SYSROOT}"/lib/firmware/ath10k/ \
            "${SYSROOT}"/lib/firmware/ath11k/ \
            "${SYSROOT}"/lib/firmware/ath12k/ \
            "${SYSROOT}"/lib/firmware/brcm/ \
            "${SYSROOT}"/lib/firmware/iwlwifi-* \
            "${SYSROOT}"/lib/firmware/rtw88/ \
            "${SYSROOT}"/lib/firmware/rtw89/ \
            "${SYSROOT}"/lib/firmware/mediatek/ \
            "${SYSROOT}"/lib/firmware/libertas/ \
            "${SYSROOT}"/lib/firmware/mwlwifi/ \
            "${SYSROOT}"/lib/firmware/mwifiex/ \
            "${SYSROOT}"/lib/firmware/carl9170* \
            "${SYSROOT}"/lib/firmware/wfx/ \
            2>/dev/null || true
        if ! ${GPU}; then
            rm -rf \
                "${SYSROOT}"/lib/firmware/amdgpu/ \
                "${SYSROOT}"/lib/firmware/i915/ \
                "${SYSROOT}"/lib/firmware/nouveau/ \
                "${SYSROOT}"/lib/firmware/radeon/ \
                2>/dev/null || true
        fi
    fi

    info "Sysroot cleaned: locale/static-libs/pyc/ko-dbg/elf stripped; firmware pruned."
else
    # Every cross builder has always announced this skip; x86 accepted
    # --skip-clean but printed nothing, so the Clean-sysroot rung silently
    # vanished from the operator's ladder instead of reporting itself skipped.
    banner "SKIPPED sysroot clean (--skip-clean)"
fi

# ── Greeter SSO stack survived the payload emerge? ─────────────────────────────
# x11-misc/lightdm installs its own /etc/pam.d/lightdm; CONFIG_PROTECT must have
# parked it (._cfg0000_lightdm, removed here), not replaced ours. Client roles only.
if ${ROLE_CLIENT} && ! ${UNAFFILIATED}; then
    desktop_sso_verify "${SYSROOT}" || { err "greeter SSO stack did not survive the payload emerge — refusing to ship a greeter with no SSO path"; exit 1; }
fi

# ── 9. Stage4 tarball ──────────────────────────────────────────────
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
# x86:${ROLE}; HUGMESH_SELINUX_ENFORCE_GATE=0|1 overrides it for one build.
# An armed gate flips to enforcing on a later boot, only once its checks pass.
HUGMESH_SELINUX_IMAGE_TYPE="x86:${ROLE}" \
slx_stage_node_policy "${SYSROOT}" "${SHARED_SPECS}" \
    || { err "SELinux node-policy staging failed (see above) — refusing to ship an image whose policy modules did not build."; exit 1; }
# ── END shared block: SELinux node-policy modules ─────────────────────────────

# Make the sendfile-noise patch a BUILD-TIME artifact only. It was applied to this
# sysroot's portage twice (pcs_quiet_sendfile_noise before the chroot, then again
# in-chroot after the payload's sys-apps/portage self-update) so the payload merges
# would stop spamming a WARNING traceback per merged file. The SHIPPED image does not
# need it — the device merges onto its own root, not onto the builder's eCryptfs work
# dir — and leaving it in place would make the delivered file disagree with the md5
# sys-apps/portage recorded in var/db/pkg/.../CONTENTS forever, so `equery check
# sys-apps/portage` and any file-integrity baseline (this image stages AIDE) would
# report a modified file for a workaround with no purpose there. --revert restores the
# pristine bytes from the .hugmesh-orig copies saved at patch time and deletes them.
#
# ORDER MATTERS: this runs AFTER the kernel chroot (which merges gentoo-sources under
# the same portage) and BEFORE the stage4 tar, the .img extracted from it and the live
# ISO squash — so nothing shipped carries either the patch or its backup file.
#
# ONLY the sysroot. The container root "/" keeps its patch: it is disposable, and it is
# the portage the ARM lanes' cross-emerge --root=SYSROOT merges actually run under.
# Via the lib twin (scripts/_portage-config-lib.sh) rather than the patcher directly:
# it carries the same never-fatal warn-and-return-0 contract as pcs_quiet_sendfile_noise,
# and it gives the nine ARM lanes a one-line way to adopt the revert without each
# re-deriving the argv. It is also the spelling the SFO bucket looks for when it checks
# that every `backup` opt-in in this repo is paired with a revert.
pcs_unquiet_sendfile_noise "${SYSROOT}"
# The staged patcher itself must not ship either. The stage4 tar excludes ./tmp/*, but
# the live-ISO squash does NOT (live_squash_excludes lists the CONTENTS of proc, sys,
# dev, run, plus var/cache/distfiles and the local user's home — no tmp), so a file
# left in ${SYSROOT}/tmp rides into the ISO's rootfs.
rm -f "${SYSROOT}/tmp/hugmesh-patch-portage-file-copy.py"

# ── NetworkManager: no connectivity probe (cluster-node roles) ──
# The networkmanager package ships /usr/lib/NetworkManager/conf.d/20-connectivity.conf,
# which polls a fixed public URL (nmcheck.gnome.org) every few minutes, forever: an
# unsolicited phone-home from a self-hosted mesh, and DNS noise on an offline or
# egress-filtered LAN. A server has no captive portal to detect; a client desktop keeps
# the package default. HERE, before the build-time label pass below: this is a NEW
# file, so unlike the package-owned conf.d/NetworkManager (rewritten in place after the
# pass, keeping its label) it has no label until setfiles runs, and the stage4 tar is
# packed from the sysroot with no further pass. ROLE_CLIENT is final long before here
# and the file is not package-owned, so no later emerge can replace it. 90- so it sorts
# after the package's own conf.d files. Pinned by tests/scripts/test-node-telemetry-off.sh.
if ! ${ROLE_CLIENT}; then
    mkdir -p "${SYSROOT}/etc/NetworkManager/conf.d"
    printf '%s\n' \
        '# Written by the HugMesh builder (cluster-node roles): no connectivity probe' \
        '# to a public URL. Delete this file to restore the package default.' \
        '[connectivity]' \
        'enabled=false' > "${SYSROOT}/etc/NetworkManager/conf.d/90-hugmesh-no-connectivity-check.conf"
    info "NetworkManager: connectivity check OFF (cluster node — no public probe URL)"
fi

# ── BUILD-TIME SELINUX LABELS (#503) ─────────────────────────────────────────
# Labels and the hugmesh modules are BUILD ARTIFACTS: every carrier below (stage4,
# .img, fs.tar, live squashfs) inherits them, and each hop has its own fail-closed
# gate. Before this, nothing labelled the sysroot and the only relabeler was the
# KEYS-gated first boot, so a live ISO, a disk installed without a KEYS USB and every
# UNAFFILIATED client ran with every process kernel_t. See the lib's "BUILD-TIME
# LABELS" block for the Step 0 measurements.
# HERE, not earlier: after pcs_unquiet_sendfile_noise restored the pristine portage
# files (so they are labelled) and after the patcher left /tmp; before ANY packing.
# The order store -> config -> setfiles -> gate is mandatory: file_contexts only
# gains the hugmesh .fc rules once the .pp are in the store.
# Login records exist BEFORE the label pass, so setfiles gives them their own types
# (wtmp_t, lastlog_t). Otherwise OpenRC's bootmisc creates wtmp at boot
# (`[ -e /var/log/wtmp ] || mkutmp /var/log/wtmp`, as initrc_t in a var_log_t dir, so
# it inherits var_log_t) and login creates lastlog the same way. Measured on the
# 2026-10-30 backend live ISO under enforcing=1: agetty was denied { write } on
# /var/log/wtmp (var_log_t) at every respawn, and login was denied creating lastlog
# in /var/log. getty_t may append wtmp_t and pam may write lastlog_t, so the labels
# alone fix both. bootmisc keeps an existing wtmp, and so does logrotate's `create`.
for _lrec in wtmp lastlog; do
    [ -e "${SYSROOT}/var/log/${_lrec}" ] || : > "${SYSROOT}/var/log/${_lrec}"
done
chmod 0664 "${SYSROOT}/var/log/wtmp"; chmod 0644 "${SYSROOT}/var/log/lastlog"
chroot "${SYSROOT}" chgrp utmp /var/log/wtmp 2>/dev/null \
    || warn "/var/log/wtmp: no 'utmp' group in the sysroot — left root:root (mkutmp would have set utmp)"
# /srv + the portage-tmpdir.conf mask (what systemd-tmpfiles-setup would otherwise
# create in "/" at every boot; see the lib). Before the label pass so the shipped
# paths are labelled (/srv is a core probe: var_t at every pack hop).
slx_ship_bootpath_files "${SYSROOT}" "${SHARED_SPECS}" \
    || { err "could not ship the SELinux boot-path files (/srv, portage-tmpdir.conf mask)"; exit 1; }
# (SLX_PROBE_TABLE is set before the skippable region.)
SLX_TYPE="$(slx_policy_type "${SYSROOT}")"
info "Labelling the sysroot (SELinux ${SLX_TYPE}: store install -> root login mapping -> config -> setfiles -> gate)"
slx_store_install_modules "${SYSROOT}" "${SLX_TYPE}" chroot \
    && slx_map_root_login "${SYSROOT}" "${SLX_TYPE}" chroot \
    && { ! ${ROLE_CLIENT} || slx_set_desktop_booleans "${SYSROOT}" "${SLX_TYPE}" chroot; } \
    && slx_write_selinux_config "${SYSROOT}" "${SLX_TYPE}" \
    && slx_label_tree "${SYSROOT}" "${SLX_TYPE}" \
    && slx_write_probe_table "${SYSROOT}" "${SLX_TYPE}" "${SLX_PROBE_TABLE}" \
    && slx_label_gate "${SYSROOT}" sysroot "${SLX_PROBE_TABLE}" --census \
    || { err "SELinux build-time labelling failed (see above) — refusing to pack an unlabelled image (every process would run kernel_t)."; exit 1; }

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
fi

# Last look before the first pack (the stage4 is also what the .img, fs.tar and
# installer ISO are built from): no build-only sudoers grant may ride into it.
# The sysroot is final: from here on every step only reads it. Record that (the
# evidence a later --from-step rerun is checked against).
printf 'BUILD_TS=%s\nKCACHE_HIT=%s\n' "${BUILD_TS}" "${KCACHE_HIT:-false}" > "${LATE_STATE}"
fi   # ── end of the skippable region ──
build_sudoers_gate || { err "the sysroot carries a build-only sudoers grant — refusing to pack it"; exit 1; }
banner "Packaging stage4 tarball"
# (ROLE_TAG is set before the build stamp, where a --from-step rerun needs it.)
STAGE4="${WORK_DIR}/${BRAND}-x86-amd64-${ROLE_TAG}-${ENV}-${BUILD_TS}.stage4.tar.xz"
# Multi-threaded xz (-T0) over the tar stream — -cJf is single-threaded and
# left 27 cores idle on the multi-GB sysroot; mirrors the fs.tar codepath below.
# --exclude=./usr/src: the kernel was built in /usr/src/linux (its modules +
# vmlinuz are already installed to /lib/modules + /boot), so the multi-GB build
# tree (.o/.cmd objects) is pure cruft in the image — and baking it in overflowed
# the fixed ROOT_MiB ext4 root partition ("No space left on device" mid-.img
# population). The rpi5 builder already strips it (rm /usr/src/* + --exclude); match it.
# --exclude=./home/${DEFAULT_USER}: the LOCAL USER's home (DEFAULT_USER already
# carries any --local-user override, :1621) is created by firstboot, so any
# build-time content under it is host leakage — was hard-coded to one operator's home directory,
# which only worked on that operator's own machine.
# ONE tar, xattrs ON, failure FATAL. The old `2>/dev/null || tar ...` fallback re-ran
# the pack WITHOUT xattrs on any error and said nothing: the stage4 (and the .img and
# fs.tar built from it) then shipped with every security.selinux label stripped.
if late_step_runs package-stage4; then
tar -C "${SYSROOT}" --xattrs --xattrs-include='*.*' --numeric-owner \
    --exclude='./proc/*' --exclude='./sys/*' --exclude='./dev/*' --exclude='./run/*' \
    --exclude='./var/cache' --exclude='./tmp/*' --exclude='./usr/src' --exclude="./home/${DEFAULT_USER}" -cpf - . \
    | xz -T0 -6 > "${STAGE4}" \
    || { err "stage4 tar (with xattrs) failed — not falling back to an unlabelled tarball"; exit 1; }
info "Stage4: ${STAGE4} ($(du -sh "${STAGE4}" | cut -f1))"
slx_tar_label_gate "${STAGE4}" stage4 "${SLX_PROBE_TABLE}" \
    || { err "stage4 label gate failed — ${STAGE4} lost its SELinux labels"; exit 1; }
late_step_done package-stage4
else
    [ -s "${STAGE4}" ] || { err "--from-step ${FROM_STEP}: the earlier stage4 ${STAGE4} is gone — rerun from package-stage4"; exit 1; }
    info "Stage4: kept from the earlier run: ${STAGE4}"
fi

# ── 10. Raw .img (DEFAULT deliverable) ─────────────────────────────
# UEFI GPT image mirroring the rpi5 build_img, adapted MBR->GPT + a GRUB-EFI
# --removable install. Layout: p1 ESP FAT32 (/boot/efi, holds /EFI/BOOT/BOOTX64.EFI
# + grub.cfg) + p2 ext4 root (LAST so growroot expands it). Boots any UEFI PC the
# image is dd'd onto (no NVRAM entry — --no-nvram + --removable fallback path).
#
# Runs entirely as root (the build is already privileged): losetup, mkfs, mount,
# grub-mkimage and xattr-preserving extraction all require it. A cleanup trap
# tears down the ESP+root mounts and the loop device on ANY failure/early return.
IMG_PATH="(not built)"
INSTALLER_ISO_PATH="(not built)"
FS_TAR_PATH="(not built)"
build_img() {
    local img_size_mib loop esp_part root_part root_mnt esp_uuid root_uuid kver vmlinuz initrd
    # Init ALL vars the EXIT/ERR cleanup trap reads BEFORE the trap is armed: the trap
    # (_img_cleanup) references esp_part/root_part/loop, but they are assigned much later
    # (losetup, below). Under `set -euo pipefail` a failure in the window between arming the
    # trap and those assignments (e.g. parted/sfdisk) would fire the trap, which would then
    # die on `unbound variable: esp_part` and MASK the real error. Empty-init keeps cleanup
    # a safe no-op for the not-yet-created loops.
    loop=""; root_mnt=""; esp_part=""; root_part=""

    IMG_PATH="${WORK_DIR}/${BRAND}-x86-amd64-${ROLE_TAG}-${ENV}-${BUILD_TS}.img"

    # 1MiB alignment gap + 512MiB ESP + ROOT_MiB ext4 root + 1MiB slack.
    img_size_mib=$(( 1 + 512 + ROOT_MiB + 1 ))

    # Pre-flight (fail in seconds, not after a long extraction): does the finished
    # payload fit the ROOT_MiB root partition? Converts the cryptic mid-tar "No space
    # left on device" into an upfront, actionable error. -x stays on the sysroot fs so
    # any still-bound mounts aren't counted.
    local payload_mib cap_mib
    payload_mib="$(du -sxBM "${SYSROOT}" 2>/dev/null | cut -f1 | tr -dc '0-9')"
    cap_mib=$(( ROOT_MiB * 93 / 100 ))   # ext4 metadata + 5% reserved ≈ 7% overhead
    if [ -n "${payload_mib}" ] && [ "${payload_mib}" -gt "${cap_mib}" ]; then
        # AUTO-GROW (was a fatal error): bump the compact root to fit the payload +
        # ~15% headroom, aligned to a GiB. growroot still resizes to the real disk on
        # first boot, so a larger compact .img is harmless — far better than failing
        # the whole build on a payload-size surprise (a --capable-heavy or seed/
        # pollution-bloated desktop). An explicit --img-size is grown too (fitting the
        # payload beats erroring); pass a bigger one if you want extra slack.
        local new_root=$(( (payload_mib * 115 / 100 / 1024 + 1) * 1024 ))
        warn "Payload ${payload_mib} MiB exceeds the ${ROOT_MiB} MiB root (usable ~${cap_mib} MiB) — auto-growing the .img root to ${new_root} MiB (growroot still resizes on boot)."
        ROOT_MiB="${new_root}"
        cap_mib=$(( ROOT_MiB * 93 / 100 ))
        img_size_mib=$(( 1 + 512 + ROOT_MiB + 1 ))
    fi
    info "Pre-flight: payload ${payload_mib:-?} MiB fits the ${ROOT_MiB} MiB root (usable ~${cap_mib} MiB)"

    _img_cleanup() {
        local rc=$? _lp
        set +e
        [ -n "${root_mnt}" ] && mountpoint -q "${root_mnt}/boot/efi" && umount "${root_mnt}/boot/efi"
        [ -n "${root_mnt}" ] && mountpoint -q "${root_mnt}" && umount "${root_mnt}"
        # Detach the per-partition offset loops (esp_part/root_part) and any
        # whole-disk loop. Each is a real /dev/loopN created by losetup --offset.
        for _lp in "${esp_part}" "${root_part}" "${loop}"; do
            [ -n "${_lp}" ] && losetup "${_lp}" &>/dev/null && losetup -d "${_lp}"
        done
        [ -n "${root_mnt}" ] && rmdir "${root_mnt}" 2>/dev/null
        return "${rc}"
    }
    trap '_img_cleanup' ERR EXIT

    info "Image size: ${img_size_mib} MiB (1 gap + 512 ESP + ${ROOT_MiB} ext4 + 1 slack)"
    rm -f "${IMG_PATH}"
    truncate -s "${img_size_mib}MiB" "${IMG_PATH}"

    # GPT: p1 ESP FAT32 (esp flag), p2 ext4 root (513..100%). p2 is LAST so
    # growroot can expand it to the end of the medium on first boot. Pure UEFI —
    # no BIOS-boot partition (the adopted design is UEFI-only for the .img).
    parted -s "${IMG_PATH}" mklabel gpt
    parted -s "${IMG_PATH}" mkpart ESP fat32 1MiB 513MiB
    parted -s "${IMG_PATH}" set 1 esp on
    parted -s "${IMG_PATH}" mkpart root ext4 513MiB 100%

    # Map each partition with its OWN offset loop device. `losetup -fP` partition
    # CHILD nodes (loopXp1/p2) are NOT materialised inside a `docker run --privileged`
    # container — the kernel scans the table but with no udev nothing creates
    # /dev/loopXpN, so mkfs/mount silently fail on the missing node and the image is
    # shipped HOLLOW (GPT table only, empty partitions) while the script prints
    # "Image created". Per-partition offset loops sidestep partition scanning: each
    # is a plain block device over just that partition's byte range, so it always
    # appears as /dev/loopN regardless of udev. (loop=whole-disk loop kept only for
    # PARTUUID-free fallback/cleanup; not used for mkfs/mount.)
    local geom esp_start esp_size root_start root_size
    geom="$(sfdisk -d "${IMG_PATH}")"
    # sfdisk -d emits one "... : start=N, size=M, type=..., uuid=U, name=..." line
    # per partition, in order (p1=ESP, p2=root). Parse start/size (sectors) + uuid
    # (the GPT partition GUID == PARTUUID; lower-cased to match blkid's old output).
    local -a _pl; mapfile -t _pl < <(printf '%s\n' "${geom}" | grep -E 'start=')
    # Guard the partition-line count BEFORE indexing _pl[1]: under `set -u` an out-of-range
    # array subscript aborts (unbound variable) — which would fire here, before the friendly
    # geometry guard below, and then re-trip the cleanup trap. sfdisk -d must list both the
    # ESP and root partition lines; anything less means the GPT table write failed upstream.
    [ "${#_pl[@]}" -ge 2 ] \
        || { err "sfdisk reported ${#_pl[@]} partition line(s), expected 2 (ESP+root) — GPT table write failed; refusing to image"; exit 1; }
    _fld() { printf '%s' "$1" | grep -oE "$2=[ ]*[^,]*" | sed "s/$2=//; s/[\" ]//g"; }
    esp_start="$(_fld "${_pl[0]}" start)"; esp_size="$(_fld "${_pl[0]}" size)"
    root_start="$(_fld "${_pl[1]}" start)"; root_size="$(_fld "${_pl[1]}" size)"
    esp_uuid="$(_fld "${_pl[0]}" uuid | tr 'A-Z' 'a-z')"
    root_uuid="$(_fld "${_pl[1]}" uuid | tr 'A-Z' 'a-z')"
    [ -n "${esp_start}" ] && [ -n "${root_start}" ] && [ -n "${root_size}" ] \
        || { err "could not parse GPT geometry from sfdisk -d — refusing to image"; exit 1; }

    # The container ships only /dev/loop0 and has no udev to create more on demand,
    # so `losetup --find` for the 2nd partition fails "device node /dev/loopN is
    # lost. You may use mknod(1) to recover it." Pre-create a pool of loop nodes
    # (block major 7) so --find always has a backing /dev node to claim.
    local _ln
    for _ln in $(seq 0 31); do
        [ -e "/dev/loop${_ln}" ] || mknod "/dev/loop${_ln}" b 7 "${_ln}" 2>/dev/null || true
    done

    esp_part="$(losetup --show -f --offset $((esp_start*512))  --sizelimit $((esp_size*512))  "${IMG_PATH}")"
    root_part="$(losetup --show -f --offset $((root_start*512)) --sizelimit $((root_size*512)) "${IMG_PATH}")"
    [ -b "${esp_part}" ] && [ -b "${root_part}" ] \
        || { err "offset loop devices not created (esp=${esp_part} root=${root_part}) — refusing to image"; exit 1; }

    info "Formatting ${esp_part} (FAT32 ${ESP_LABEL}) and ${root_part} (ext4 ${ROOT_LABEL})"
    mkfs.vfat -F 32 -n "${ESP_LABEL}" "${esp_part}"
    mkfs.ext4 -q -L "${ROOT_LABEL}" -F "${root_part}"

    root_mnt="$(mktemp -d "${BUILD_ROOT}/img-root.XXXXXX")"
    mount "${root_part}" "${root_mnt}"

    info "Extracting stage4 into ${root_mnt}"
    # xattrs ON, failure FATAL (no silent label-stripping fallback; see the stage4 tar).
    tar -C "${root_mnt}" --xattrs --xattrs-include='*.*' -xpf "${STAGE4}" \
        || { err ".img: extracting ${STAGE4} (with xattrs) failed"; exit 1; }

    # HARD anti-hollow assert: the extraction must have produced a real rootfs.
    # Without this a future mount/extract failure ships an empty image silently
    # (the bug this whole block fixes). Require the kernel + modules + init tree.
    { [ -d "${root_mnt}/usr/lib/modules" ] && [ -n "$(ls -A "${root_mnt}/usr/lib/modules" 2>/dev/null)" ] \
        && ls "${root_mnt}/boot/vmlinuz"* &>/dev/null && [ -x "${root_mnt}/sbin/init" -o -L "${root_mnt}/sbin/init" ]; } \
        || { err "rootfs is empty/incomplete after stage4 extraction (no modules/vmlinuz/init) — refusing to ship a HOLLOW .img"; exit 1; }

    # Mount the ESP at /boot/efi (the kernel/initramfs stay on the ext4 /boot per
    # the fstab; the ESP holds only /EFI/BOOT/BOOTX64.EFI + grub.cfg).
    mkdir -p "${root_mnt}/boot/efi"
    mount "${esp_part}" "${root_mnt}/boot/efi"

    # ── Root identity (PARTUUID for the kernel/fstab; fs-UUID for grub search) ──
    # PARTUUIDs come from the GPT (parsed above) — an offset loop exposes only the
    # filesystem, not the partition table, so blkid -s PARTUUID would be empty here.
    info "Root identity: root PARTUUID=${root_uuid}  ESP PARTUUID=${esp_uuid}"
    local root_fsuuid; root_fsuuid="$(blkid -s UUID -o value "${root_part}")"
    # The ESP's FILESYSTEM UUID (not its PARTUUID): grub.cfg's UKI menuentry must
    # `search --fs-uuid` its way to the ESP before chainloading (see below) — the
    # embedded grub-mkimage config points $root at the ext4 ROOT partition, where
    # the UKI does not live.
    local esp_fsuuid; esp_fsuuid="$(blkid -s UUID -o value "${esp_part}")"
    info "Root identity: root PARTUUID=${root_uuid}  ESP PARTUUID=${esp_uuid}"
    # The stage4 already carries specs-x86/etc/fstab with the two tokens; rewrite
    # them to the real PARTUUIDs of this image.
    sed -i -e "s/__ROOT_PARTUUID__/${root_uuid}/g" -e "s/__ESP_PARTUUID__/${esp_uuid}/g" \
        "${root_mnt}/etc/fstab"

    # ── Locate the kernel + disk initramfs on the ext4 /boot ──────────
    kver="$(ls "${root_mnt}/lib/modules" 2>/dev/null | sort -V | tail -1)"
    vmlinuz="$(ls -1 "${root_mnt}/boot/vmlinuz-"* "${root_mnt}/boot/vmlinuz" 2>/dev/null | sort -V | tail -1 || true)"
    initrd="$(ls -1 "${root_mnt}/boot/initramfs-"*.img 2>/dev/null | grep -v 'initramfs-live' | sort -V | tail -1 || true)"
    vmlinuz="${vmlinuz##*/}"; initrd="${initrd##*/}"

    # The initrd is LOAD-BEARING (rd.luks unlock, dm_crypt/usb/nvme staging):
    # never seal an .img whose grub.cfg would silently omit its "initrd" line.
    # The host-side DISK-INITRAMFS GATE (after the kernel phase) already
    # enforced this from the sysroot; this is the last line of defense at the
    # sealed filesystem itself — grub-mkimage-gate posture, not a warning.
    if [ -z "${initrd}" ] || [ ! -s "${root_mnt}/boot/${initrd}" ]; then
        err "no non-empty disk initramfs on the image /boot (found: '${initrd:-none}') —"
        err "refusing to seal an .img that would boot kernel-only (its grub.cfg would"
        err "carry no initrd line; the disk would not boot on LUKS/USB/NVMe systems)."
        exit 1
    fi

    # ── GRUB-EFI via grub-mkimage (loop-device-safe) ──────────────────
    # grub-install probes the backing disk via hostdisk// which fails for loop
    # devices — GRUB's native disk layer cannot open a loop-device backing file.
    # grub-mkimage bypasses the probe: it embeds a search-by-fs-uuid config that
    # finds the root partition at runtime, disk-order-independent. The module tree
    # is copied to the ext4 /boot so the running GRUB can load fonts/themes.
    info "Building GRUB-EFI core image (grub-mkimage, loop-device-safe)"
    mkdir -p "${root_mnt}/boot/efi/EFI/BOOT"
    mkdir -p "${root_mnt}/boot/grub/x86_64-efi"
    cp -a /usr/lib/grub/x86_64-efi/. "${root_mnt}/boot/grub/x86_64-efi/"
    local grub_embed; grub_embed="$(mktemp)"
    printf 'search --no-floppy --fs-uuid --set=root %s\nset prefix=($root)/boot/grub\nconfigfile ($root)/boot/grub/grub.cfg\n' \
        "${root_fsuuid}" > "${grub_embed}"
    grub-mkimage \
        --directory /usr/lib/grub/x86_64-efi \
        --output "${root_mnt}/boot/efi/EFI/BOOT/BOOTX64.EFI" \
        --format x86_64-efi \
        --config "${grub_embed}" \
        --prefix '/boot/grub' \
        part_gpt fat ext2 normal linux search search_fs_uuid configfile gzio all_video \
        || { rm -f "${grub_embed}"; err "grub-mkimage FAILED — .img would not be UEFI-bootable"; exit 1; }
    rm -f "${grub_embed}"
    # Bootloader must be present before sealing the image.
    [ -f "${root_mnt}/boot/efi/EFI/BOOT/BOOTX64.EFI" ] \
        || { err "ESP has no EFI/BOOT/BOOTX64.EFI after grub-mkimage — refusing to ship a non-booting .img"; exit 1; }

    # ── UKI → ESP (Secure Boot direct-boot path) ──────────────────
    # The signed UKI (kernel+initramfs+cmdline as a PE binary) was built and signed
    # outside the chroot. Install it into the ESP so UEFI / shim / GRUB can load it.
    local uki_src="${SYSROOT}/boot/${UKI_NAME}"
    if [ -f "${uki_src}" ]; then
        mkdir -p "${root_mnt}/boot/efi/EFI/Linux"
        cp "${uki_src}" "${root_mnt}/boot/efi/EFI/Linux/${UKI_NAME}"
        info "UKI installed to ESP: EFI/Linux/${UKI_NAME}"
        # Its SELinux twins (rescue enforcing=0, trial enforcing=1), signed in the same
        # step. Entry 0 of this .img is the default UKI; without the rescue twin on the
        # ESP the signed chain has no permissive way back (#863 refute, blocker 3).
        local _uv _uv_name
        for _uv in "${UKI_VARIANTS[@]}"; do
            _uv_name="${UKI_NAME%.efi}${_uv%%:*}.efi"
            [ "${_uv_name}" = "${UKI_NAME}" ] && continue
            [ -s "${SYSROOT}/boot/${_uv_name}" ] \
                || { err "UKI twin ${SYSROOT}/boot/${_uv_name} missing next to ${UKI_NAME} — refusing to seal an .img whose Secure Boot chain has no SELinux ${_uv#*:} entry"; exit 1; }
            cp "${SYSROOT}/boot/${_uv_name}" "${root_mnt}/boot/efi/EFI/Linux/${_uv_name}"
            info "UKI installed to ESP: EFI/Linux/${_uv_name} (SELinux ${_uv#*:})"
        done
        # Org cert and db.auth: keys-provision enrolls via mokutil on first boot.
        # SB_ETC_DIR/SB_EFI_VENDOR come from the boot-chain identity fold — the
        # same fold the stager used — so UNAFFILIATED certs (staged under the
        # neutral /etc/gentoo dir) land on the ESP as EFI/gentoo/ instead of
        # silently never shipping.
        if [ -d "${SYSROOT}${SB_ETC_DIR}" ]; then
            mkdir -p "${root_mnt}/boot/efi/EFI/${SB_EFI_VENDOR}"
            cp "${SYSROOT}${SB_ETC_DIR}"/*.{crt,cer,auth} \
               "${root_mnt}/boot/efi/EFI/${SB_EFI_VENDOR}/" 2>/dev/null || true
            info "Org Secure Boot cert installed to ESP: EFI/${SB_EFI_VENDOR}/"
        fi
    else
        info "No signed UKI at ${uki_src} — .img boots via GRUB+vmlinuz only (no Secure Boot UKI)"
    fi

    # ── Shim → ESP (replaces bare GRUB for Secure Boot chain) ─────
    # shim (Microsoft-signed) lets the image boot on hardware with Secure Boot in
    # User Mode without needing to enroll a custom PK. shim loads grubx64.efi
    # (signed with the org key) which then loads the UKI or vmlinuz.
    # Find shim on the build host (sys-boot/shim installs to /usr/share/shim).
    local shim_src; shim_src="$(find /usr/share/shim /usr/lib/shim 2>/dev/null \
        -name 'BOOTX64.EFI' -o -name 'shimx64.efi' 2>/dev/null | head -1 || true)"
    local mmgr_src; mmgr_src="$(find /usr/share/shim /usr/lib/shim 2>/dev/null \
        -name 'mmx64.efi' -o -name 'MokManager.efi' 2>/dev/null | head -1 || true)"
    if [ -n "${shim_src}" ] && [ -f "${shim_src}" ]; then
        # Move GRUB image to grubx64.efi so shim loads it as the second stage.
        if [ -f "${root_mnt}/boot/efi/EFI/BOOT/BOOTX64.EFI" ]; then
            cp "${root_mnt}/boot/efi/EFI/BOOT/BOOTX64.EFI" \
               "${root_mnt}/boot/efi/EFI/BOOT/grubx64.efi"
        fi
        # Sign GRUB with org key so shim verifies it.
        if command -v sbsign >/dev/null && [ -f "${SBKEY:-}" ] && [ -f "${SBCRT:-}" ]; then
            sbsign --key "${SBKEY}" --cert "${SBCRT}" \
                --output "${root_mnt}/boot/efi/EFI/BOOT/grubx64.efi" \
                "${root_mnt}/boot/efi/EFI/BOOT/grubx64.efi" 2>/dev/null \
                && info "GRUB EFI signed with org key → grubx64.efi"
        fi
        cp "${shim_src}" "${root_mnt}/boot/efi/EFI/BOOT/BOOTX64.EFI"
        [ -n "${mmgr_src}" ] && [ -f "${mmgr_src}" ] && \
            cp "${mmgr_src}" "${root_mnt}/boot/efi/EFI/BOOT/mmx64.efi"
        info "Shim installed as EFI/BOOT/BOOTX64.EFI (Secure Boot chain: shim→grubx64.efi→UKI)"
    else
        info "Shim not found on build host (install sys-boot/shim); .img uses bare GRUB at BOOTX64.EFI"
    fi

    # ── Hand-written grub.cfg (no grub-mkconfig => no host os-prober/chroot) ──
    # Source the hardened cmdline from the grub defaults so the .img and the live
    # ISO share ONE cmdline (lsm=,selinux=1,audit=1,cgroup,slab,ASLR hardening).
    local cmdline=""
    if [ -f "${root_mnt}/etc/default/grub" ]; then
        cmdline="$(. "${root_mnt}/etc/default/grub"; printf '%s' "${GRUB_CMDLINE_LINUX:-}")"
    fi
    [ -z "${cmdline}" ] && cmdline="lsm=lockdown,yama,selinux,bpf lockdown=integrity selinux=1 audit=1"
    mkdir -p "${root_mnt}/boot/grub"
    {
        echo "set timeout=5"
        echo "set default=0"
        echo "insmod part_gpt"
        echo "insmod ext2"
        echo "insmod fat"
        echo "insmod search_fs_uuid"
        # GRUB's EFI chainload command lives in chain.mod — `insmod chainloader`
        # names a module that does not exist, so the UKI menuentry died with
        # "can't find command \`chainloader'" and GRUB sat at its menu until the
        # harness SSH timeout (the whole-x86-column 2400s hang, matrix triage
        # 2026-08-13). The module tree copied to /boot/grub above makes insmod
        # chain resolvable at runtime.
        echo "insmod chain"
        # UKI entry: direct chainload from ESP — preferred when Secure Boot is active.
        if [ -f "${root_mnt}/boot/efi/EFI/Linux/${UKI_NAME}" ]; then
            echo "menuentry \"${BRAND_TITLE} (${ROLE}) — Secure Boot UKI\" {"
            # $root still points at the ext4 ROOT partition here (the embedded
            # grub-mkimage config search'd for ${root_fsuuid}), but the UKI was
            # installed on the ESP — re-point $root at the ESP's fs-UUID first
            # or the chainloader line fails file-not-found.
            echo "    search --no-floppy --fs-uuid --set=root ${esp_fsuuid}"
            echo "    chainloader /EFI/Linux/${UKI_NAME}"
            echo "}"
        fi
        # The default entries above stay entries 0 (UKI) and 1 (GRUB+vmlinuz); every
        # SELinux entry is APPENDED below them, so default=0 never lands on one.
        echo "menuentry \"${BRAND_TITLE} (${ROLE})\" {"
        echo "    search --no-floppy --fs-uuid --set=root ${root_fsuuid}"
        if [ -n "${vmlinuz}" ]; then
            echo "    linux /boot/${vmlinuz} root=PARTUUID=${root_uuid} ro ${cmdline}"
            [ -n "${initrd}" ] && echo "    initrd /boot/${initrd}"
        else
            echo "    # WARNING: no vmlinuz found under /boot at build time"
        fi
        echo "}"
        # SELinux permissive rescue (APPENDED: default=0 is unchanged). On a UKI image
        # this is the non-UKI linux entry — the signed UKI's cmdline is fixed, so the
        # only way to boot it permissive is this unsigned-kernel path (Secure Boot off).
        if [ -n "${vmlinuz}" ]; then
            echo "menuentry \"${BRAND_TITLE} (${ROLE}) — SELinux permissive rescue\" {"
            echo "    search --no-floppy --fs-uuid --set=root ${root_fsuuid}"
            echo "    linux /boot/${vmlinuz} root=PARTUUID=${root_uuid} ro ${cmdline} enforcing=0"
            [ -n "${initrd}" ] && echo "    initrd /boot/${initrd}"
            echo "}"
        fi
        # The signed chain's own SELinux entries (#863 refute, blockers 3 and 4): a UKI's
        # cmdline is fixed, so each mode is its own signed UKI, chainloaded like entry 0.
        # These work with Secure Boot ON; the GRUB+vmlinuz entries need it off.
        if [ -f "${root_mnt}/boot/efi/EFI/Linux/${UKI_NAME}" ]; then
            local _uv _uv_name _uv_title
            for _uv in "${UKI_VARIANTS[@]}"; do
                _uv_name="${UKI_NAME%.efi}${_uv%%:*}.efi"
                [ "${_uv_name}" = "${UKI_NAME}" ] && continue
                case "${_uv#*:}" in
                    enforcing=0) _uv_title="Secure Boot UKI, SELinux permissive rescue" ;;
                    enforcing=1) _uv_title="Secure Boot UKI, SELinux enforcing (test)" ;;
                    *) err "UKI_VARIANTS entry '${_uv}' has no .img menu title"; exit 1 ;;
                esac
                echo "menuentry \"${BRAND_TITLE} (${ROLE}) — ${_uv_title}\" {"
                echo "    search --no-floppy --fs-uuid --set=root ${esp_fsuuid}"
                echo "    chainloader /EFI/Linux/${_uv_name}"
                echo "}"
            done
        fi
        # The installed .img's enforcing trial on the GRUB+vmlinuz path: boots enforcing
        # ONCE, without touching /etc/selinux/config (the next plain boot is permissive
        # again). The live ISO has had this entry since #846; the .img had none, so the
        # installed path was never booted enforcing (#863 refute, blocker 4).
        if [ -n "${vmlinuz}" ]; then
            echo "menuentry \"${BRAND_TITLE} (${ROLE}) — SELinux enforcing (test)\" {"
            echo "    search --no-floppy --fs-uuid --set=root ${root_fsuuid}"
            echo "    linux /boot/${vmlinuz} root=PARTUUID=${root_uuid} ro ${cmdline} enforcing=1"
            [ -n "${initrd}" ] && echo "    initrd /boot/${initrd}"
            echo "}"
        fi
    } > "${root_mnt}/boot/grub/grub.cfg"

    # Drop a per-device-editable growfs.conf on the ESP so an operator can retune
    # the first-boot grow (fill|none|<size>) on a flashed disk WITHOUT a rebuild.
    # growroot reads /boot/efi/growfs.conf ahead of the baked /etc copy.
    write_growfs_conf "${root_mnt}/boot/efi/growfs.conf"

    # ── SELinux labels on the .img root (#503) ──
    # AFTER every write into root_mnt (the PARTUUID fstab sed -i makes a NEW inode with
    # no label, grub.cfg and the grub module tree are new files) and BEFORE fs.tar and
    # the umount. The ESP is FAT (no xattrs) and is excluded from both the pass and the
    # gate's census.
    slx_label_tree "${root_mnt}" "${SLX_TYPE}" boot/efi \
        && slx_label_gate "${root_mnt}" img "${SLX_PROBE_TABLE}" --census --exclude boot/efi \
        || { err ".img root label pass/gate failed"; exit 1; }

    # ── Filesystem tarball ────────────────────────────────────────────
    # Capture the FULLY-MOUNTED tree (ext4 root with the FAT ESP mounted at
    # /boot/efi) as one tar, so it can be untarred onto pre-mounted partitions
    # (mount the ESP at /boot/efi first) to provision a disk without dd. tar
    # crosses the /boot/efi mountpoint by default, so the ESP contents
    # (EFI/BOOT/BOOTX64.EFI + grub.cfg) are captured at /boot/efi/*. This is the
    # .img's exact final filesystem (PARTUUID fstab + grub.cfg baked in) — the
    # rootfs "as if mounted". Mirrors the rpi5 build's FS-tarball step.
    if ${BUILD_TAR}; then
        local fs_tar="${WORK_DIR}/${BRAND}-x86-amd64-${ROLE_TAG}-${ENV}-${BUILD_TS}.fs.tar.xz"
        info "Filesystem tarball (mounted tree) -> ${fs_tar}"
        tar -C "${root_mnt}" --xattrs --xattrs-include='*.*' --numeric-owner -cpf - . \
            | xz -T0 -6 > "${fs_tar}" \
            || { err "fs.tar (with xattrs) failed — not falling back to an unlabelled tarball"; exit 1; }
        FS_TAR_PATH="${fs_tar}"
    fi

    sync
    umount "${root_mnt}/boot/efi"
    umount "${root_mnt}"
    rmdir  "${root_mnt}"; root_mnt=""
    losetup -d "${loop}"; loop=""
    trap - ERR EXIT

    if ${COMPRESS_IMG}; then
        info "Compressing image (xz -T0 -${COMPRESS_LEVEL})..."
        xz -T0 "-${COMPRESS_LEVEL}" -f "${IMG_PATH}"
        IMG_PATH="${IMG_PATH}.xz"
    fi

    info "Image created: ${IMG_PATH}"
    info "Size: $(du -sh "${IMG_PATH}" | cut -f1)"
}

if ${BUILD_IMG} && ! late_step_runs image-raw; then
    banner "SKIPPED raw .img (kept from the earlier run: --from-step ${FROM_STEP})"
    _img_base="${WORK_DIR}/${BRAND}-x86-amd64-${ROLE_TAG}-${ENV}-${BUILD_TS}"
    IMG_PATH="$(late_kept "${_img_base}.img.xz" "${_img_base}.img")"
    FS_TAR_PATH="$(late_kept "${_img_base}.fs.tar.xz")"
    info "Image: ${IMG_PATH}; FS tarball: ${FS_TAR_PATH}"
elif ${BUILD_IMG}; then
    banner "Building raw .img (UEFI GPT: ESP + ext4 root, GRUB-EFI --removable)"
    # A bootable image needs a kernel on the ext4 /boot. Guard like the ISO path:
    # if no vmlinuz is present (kernel skipped / build failed), skip rather than crash.
    if [ -z "$(ls -1 "${SYSROOT}/boot/vmlinuz-"* "${SYSROOT}/boot/vmlinuz" 2>/dev/null)" ]; then
        warn "No vmlinuz in ${SYSROOT}/boot — skipping .img (don't pass --skip-kernel)."
        IMG_PATH="(not built — kernel missing)"
    else
        build_img
        [ -f "${IMG_PATH}" ] && late_step_done image-raw
    fi
else
    banner "SKIPPED raw .img (--no-img)"
fi

# ── 11. ISOs (live + installer, both opt-in) ───────────────────────
ISO_PATH="(not built)"
if ! ${SKIP_ISO}; then
    KVER="$(ls "${SYSROOT}/lib/modules" 2>/dev/null | sort -V | tail -1)"
    VMLINUZ="$(ls -1 "${SYSROOT}/boot/vmlinuz-"* "${SYSROOT}/boot/vmlinuz" 2>/dev/null | sort -V | tail -1 || true)"

    if ${LIVE_ISO} && ! late_step_runs image-live; then
        banner "SKIPPED LIVE image (kept from the earlier run: --from-step ${FROM_STEP})"
        ISO_PATH="$(late_kept "${WORK_DIR}/${BRAND}-x86-amd64-${ROLE_TAG}-${ENV}-${BUILD_TS}.live.iso")"
        info "Live ISO: ${ISO_PATH}"
    elif ${LIVE_ISO} && [ -n "${VMLINUZ}" ] && [ -n "${KVER}" ]; then
        ISO_PATH="${WORK_DIR}/${BRAND}-x86-amd64-${ROLE_TAG}-${ENV}-${BUILD_TS}.live.iso"
        banner "Building LIVE image (bootable ISO: grub-mkrescue + squashfs)"
        # Live initramfs (dmsquash-live) built inside the chroot.
        mount_chroot; trap umount_chroot EXIT
        chroot "${SYSROOT}" /bin/bash -eo pipefail <<CHROOT || warn "live-initramfs dracut step FAILED (live ISO will be skipped)"
if ! command -v dracut >/dev/null; then
    echo "[build-x86] ERROR: dracut not installed in sysroot"; exit 1
fi
dracut --force --no-hostonly \
    --add "dmsquash-live" \
    --add-drivers "squashfs iso9660 loop sr_mod usb_storage ahci nvme" \
    --kver "${KVER}" /boot/initramfs-live.img
CHROOT
        umount_chroot; trap - EXIT

        if [ ! -s "${SYSROOT}/boot/initramfs-live.img" ]; then
            err "no live initramfs was generated — a live ISO without it cannot boot (root=live:/rd.live.* are dracut directives). Skipping live ISO."
            ISO_PATH="(not built — live initramfs missing)"
            SKIP_LIVE_PACK=true
        else
            SKIP_LIVE_PACK=false
        fi
        if ! ${SKIP_LIVE_PACK}; then
        mkdir -p "${ISO_DIR}/boot/grub" "${ISO_DIR}/LiveOS"
        cp "${VMLINUZ}" "${ISO_DIR}/boot/vmlinuz"
        cp "${SYSROOT}/boot/initramfs-live.img" "${ISO_DIR}/boot/initramfs.img"
        # Brand the live/installer GRUB boot screen with the same background + full GRUB
        # theme baked into the image, so the boot -> login -> desktop chain is consistent.
        # ${BRAND_GRUB_BG_NAME}/${BRAND_GRUB_THEME_NAME} keep the ISO's own /boot/grub
        # tree named the same way the installed system's is (see the neutral-naming
        # table next to BRAND_GRUB_BG_STAGED): hugmesh-background.png + themes/hugmesh
        # for a branded build, gentoo-background.png + themes/gentoo for an unaffiliated
        # one. The names must match the grub.cfg emitted below, which reads the same
        # two variables — the ISO is a self-contained filesystem, so the pair only has
        # to agree with itself.
        [ -n "${BRAND_GRUB_BG_STAGED:-}" ] && cp "${BRAND_GRUB_BG_STAGED}" "${ISO_DIR}/boot/grub/${BRAND_GRUB_BG_NAME}" 2>/dev/null || true
        if [ -n "${BRAND_GRUB_THEME_STAGED:-}" ] && [ -d "${BRAND_GRUB_THEME_STAGED}" ]; then
            mkdir -p "${ISO_DIR}/boot/grub/themes/${BRAND_GRUB_THEME_NAME}"
            cp -r "${BRAND_GRUB_THEME_STAGED}/." "${ISO_DIR}/boot/grub/themes/${BRAND_GRUB_THEME_NAME}/" 2>/dev/null || true
        fi
        # Re-label the sysroot for the live pack (#503): the live dracut chroot above wrote
        # boot/initramfs-live.img and var/tmp state after the stage4 pass. Cheap on an
        # already-labelled tree (~1 s). live_fstab_swap_in below rewrites /etc/fstab IN
        # PLACE (same inode, label kept); live_label_gate probes it on the packed image.
        slx_label_tree "${SYSROOT}" "${SLX_TYPE}" \
            || { err "live pack: SELinux label pass failed — not squashing an unlabelled root"; exit 1; }
        # The live root is squashed from the sysroot itself, after a second chroot.
        build_sudoers_gate || { err "live pack: the sysroot carries a build-only sudoers grant — not squashing it"; exit 1; }
        rm -f "${ISO_DIR}/LiveOS/squashfs.img"
        # The live root must NOT carry the installed image's fstab (see the live-ISO
        # root pack helpers next to umount_chroot): swap it for the live one for the
        # duration of the pack. Restored right after the pack — and by the EXIT trap
        # armed HERE if the pack exits or is killed in between (umount_chroot's trap is
        # already disarmed above; nothing else would put the fstab back).
        live_fstab_swap_in || { err "could not stage the live /etc/fstab — cannot build a bootable live ISO"; exit 1; }
        trap live_fstab_restore EXIT
        if command -v mksquashfs >/dev/null; then
            # The build host's mksquashfs may lack zstd/xz (USE-gated). A hard-coded
            # -comp zstd then FAILS and (previously) silently shipped a rootfs-less
            # ISO. Probe for the best compressor it actually supports (zstd>xz>lz4>gzip).
            sq_comp=gzip; _sqp="$(mktemp -d)"
            for c in zstd xz lz4 lzo gzip; do
                if mksquashfs "${_sqp}" /tmp/.sqprobe.sqfs -comp "$c" -noappend -quiet >/dev/null 2>&1; then sq_comp="$c"; break; fi
            done
            rm -rf "${_sqp}" /tmp/.sqprobe.sqfs
            info "Squashing rootfs with -comp ${sq_comp} (this can take a while)..."
            # -wildcards + `proc/*` (not `-e proc`): the mount-point directories MUST
            # stay in the image, only their contents go — `-e proc sys dev run` shipped a
            # root switch_root could not move /dev /proc /sys /run into, and the live
            # boot died right after "Switching root" (helpers next to umount_chroot).
            live_squash_excludes mksquashfs
            mksquashfs "${SYSROOT}" "${ISO_DIR}/LiveOS/squashfs.img" \
                -comp "${sq_comp}" -wildcards -e "${LIVE_SQUASH_EXCL[@]}" >/dev/null \
                || { err "mksquashfs failed — cannot build a bootable live ISO"; exit 1; }
        else
            # squashfs-tools-ng fallback: same excludes, xz (kernel has SQUASHFS_XZ).
            # --xattrs: mksquashfs (above) preserves xattrs by DEFAULT, but GNU tar
            # stores none unless told to — without these flags this fallback silently
            # shipped a squashfs with every xattr (security.selinux included) stripped,
            # while the mksquashfs path, the stage4 tar and fs.tar all kept them.
            # tar2sqfs itself keeps whatever xattrs it finds in the archive.
            # `--exclude=./proc/*` (not `./proc`) for the same reason as above: the
            # directory entry must stay in the archive, exactly as the stage4 tar does.
            info "Squashing rootfs with tar2sqfs -c xz (this can take a while)..."
            live_squash_excludes tar
            tar -C "${SYSROOT}" --xattrs --xattrs-include='*.*' --numeric-owner \
                "${LIVE_SQUASH_EXCL[@]}" \
                -cpf - . | tar2sqfs -q -c xz -j "${JOBS}" "${ISO_DIR}/LiveOS/squashfs.img" \
                || { err "tar2sqfs failed — cannot build a bootable live ISO"; exit 1; }
        fi
        live_fstab_restore || { err "could not restore ${SYSROOT}/etc/fstab after the live pack"; exit 1; }
        trap - EXIT
        # Sanity: a real desktop rootfs squashes to GiBs; a tiny image means the squash
        # silently failed (unsupported compressor, bad excludes) — refuse to ship a
        # live ISO that boots to nothing (this is exactly the 111 MiB rootfs-less ISO).
        sq_mib=$(( $(stat -c%s "${ISO_DIR}/LiveOS/squashfs.img" 2>/dev/null || echo 0) / 1048576 ))
        if [ "${sq_mib}" -lt 200 ]; then
            err "live squashfs is only ${sq_mib} MiB — the rootfs was not captured; not shipping a broken live ISO."; exit 1
        fi
        # Fail closed on what the pack must have produced: the four kernel-filesystem
        # mount points and a live /etc/fstab. Reads the image, not the argv.
        live_root_gate "${ISO_DIR}/LiveOS/squashfs.img" || exit 1
        live_label_gate "${ISO_DIR}/LiveOS/squashfs.img" || exit 1
        info "Live rootfs squashed: ${sq_mib} MiB (-comp ${sq_comp:-xz})"
        # Unify the cmdline with the .img: source GRUB_CMDLINE_LINUX from the same
        # grub defaults (full KSPP/LSM/audit/cgroup hardening), not a short literal.
        LIVE_CMDLINE="$(. "${SPECS_DIR}/etc/default/grub"; printf '%s' "${GRUB_CMDLINE_LINUX:-lsm=lockdown,yama,selinux,bpf lockdown=integrity selinux=1 audit=1}")"
        # Live-ISO boot menu: plain live, copy-to-RAM (removable), and the two
        # installer entries (graphical Calamares / text ncurses) that boot the live
        # env and autostart the installer via the hugmesh.install= cmdline. The
        # toram + graphical-install entries set rd.live.ram=1 so the whole system
        # caches into memory and the USB/DVD can be pulled (and the installer can
        # even repartition the very disk it booted from).
        # console=ttyS0 first (kernel log also goes to serial — lets QEMU/headless
        # boot-tests capture it; harmless on PCs with no serial), tty0 last so the
        # SCREEN stays the primary console for a real desktop.
        _LBASE="root=live:CDLABEL=${LIVE_VOLID} rd.live.dir=/LiveOS rd.live.squashimg=squashfs.img console=ttyS0,115200 console=tty0"
        {
            echo "set timeout=10"
            echo "set default=0"
            # Branded boot screen: graphics + PNG modules, then either the FULL GRUB
            # theme (gfxmenu: title, accent-highlighted menu, countdown) or, failing
            # that, the background image alone. Same brand baked into the installed
            # system's /etc/default/grub (GRUB_THEME/GRUB_BACKGROUND/GRUB_COLOR_*).
            if [ -f "${ISO_DIR}/boot/grub/${BRAND_GRUB_BG_NAME}" ] \
                    || [ -f "${ISO_DIR}/boot/grub/themes/${BRAND_GRUB_THEME_NAME}/theme.txt" ]; then
                echo "insmod all_video"
                echo "insmod png"
                echo "insmod gfxterm"
                echo "set gfxmode=1920x1080,1280x720,auto"
                echo "terminal_output gfxterm"
                if [ -f "${ISO_DIR}/boot/grub/themes/${BRAND_GRUB_THEME_NAME}/theme.txt" ]; then
                    echo "insmod gfxmenu"
                    [ -f "${ISO_DIR}/boot/grub/themes/${BRAND_GRUB_THEME_NAME}/font.pf2" ] \
                        && echo "loadfont /boot/grub/themes/${BRAND_GRUB_THEME_NAME}/font.pf2"
                    echo "set theme=/boot/grub/themes/${BRAND_GRUB_THEME_NAME}/theme.txt"
                fi
                [ -f "${ISO_DIR}/boot/grub/${BRAND_GRUB_BG_NAME}" ] \
                    && echo "background_image /boot/grub/${BRAND_GRUB_BG_NAME}"
            fi
            echo "menuentry \"${BRAND_TITLE} ${ROLE} (live)\" {"
            echo "    linux /boot/vmlinuz ${_LBASE} ${LIVE_CMDLINE}"
            echo "    initrd /boot/initramfs.img"
            echo "}"
            if ${LIVE_TORAM}; then
                echo "menuentry \"${BRAND_TITLE} ${ROLE} (live — Copy to RAM, removable)\" {"
                echo "    linux /boot/vmlinuz ${_LBASE} rd.live.ram=1 ${LIVE_CMDLINE}"
                echo "    initrd /boot/initramfs.img"
                echo "}"
            fi
            echo "menuentry \"Install ${BRAND_TITLE} (graphical installer)\" {"
            echo "    linux /boot/vmlinuz ${_LBASE} rd.live.ram=1 ${INSTALL_CMDLINE_KEY}=calamares ${LIVE_CMDLINE}"
            echo "    initrd /boot/initramfs.img"
            echo "}"
            echo "menuentry \"Install ${BRAND_TITLE} (text / ncurses installer)\" {"
            echo "    linux /boot/vmlinuz ${_LBASE} ${INSTALL_CMDLINE_KEY}=ncurses ${LIVE_CMDLINE}"
            echo "    initrd /boot/initramfs.img"
            echo "}"
            # SELinux opt-in entries, APPENDED so default=0 stays the plain live boot.
            # enforcing=N on the cmdline is honoured because the kernel carries
            # CONFIG_SECURITY_SELINUX_DEVELOP=y (specs-x86/kernel/hardened-k8s.config);
            # /etc/selinux/config stays SELINUX=permissive either way.
            echo "menuentry \"${BRAND_TITLE} ${ROLE} (live — SELinux enforcing (test))\" {"
            echo "    linux /boot/vmlinuz ${_LBASE} ${LIVE_CMDLINE} enforcing=1"
            echo "    initrd /boot/initramfs.img"
            echo "}"
            echo "menuentry \"${BRAND_TITLE} ${ROLE} (live — SELinux permissive rescue)\" {"
            echo "    linux /boot/vmlinuz ${_LBASE} ${LIVE_CMDLINE} enforcing=0"
            echo "    initrd /boot/initramfs.img"
            echo "}"
        } > "${ISO_DIR}/boot/grub/grub.cfg"
        # Build the ISO via grub-mkrescue (GRUB at EFI/BOOT/BOOTX64.EFI).
        # Then, if shim is on the build host, post-process: move GRUB to grubx64.efi,
        # sign it with the org key, and install shim as BOOTX64.EFI so the ISO boots
        # on Secure Boot hardware without requiring a Microsoft-trusted firmware cert.
        # The live rootfs squashfs is >4 GiB. grub-mkrescue drives xorriso in
        # mkisofs-emulation mode, whose default ISO level caps a SINGLE file at
        # 4 GiB-1 and SILENTLY DROPS anything larger — yielding a bootable-looking
        # but rootfs-less ~111 MiB ISO (kernel+initramfs only, no /LiveOS/squashfs.img).
        # -iso-level 3 enables multi-extent files so the 5+ GiB squashfs is embedded.
        if grub-mkrescue -o "${ISO_PATH}" "${ISO_DIR}" -volid "${LIVE_VOLID}" -iso-level 3 2>/dev/null; then
            # Verify the squashfs actually made it IN: the ISO must be at least as large
            # as the squashfs we built (minus 10% slack). If it isn't, xorriso dropped the
            # >4 GiB file again — fail loud rather than ship a live ISO that boots to nothing.
            iso_mib=$(( $(stat -c%s "${ISO_PATH}" 2>/dev/null || echo 0) / 1048576 ))
            if [ "${iso_mib}" -lt $(( sq_mib * 9 / 10 )) ]; then
                err "live ISO is only ${iso_mib} MiB but the squashfs is ${sq_mib} MiB — the rootfs was dropped from the ISO (ISO-level/large-file issue); not shipping a broken live ISO."; exit 1
            fi
            info "Bootable live ISO: ${ISO_PATH} (${iso_mib} MiB)"
        else
            warn "grub-mkrescue failed; live ISO not produced"; ISO_PATH="(not built — grub-mkrescue failed)"
        fi
        # ── Shim post-processing for Secure Boot live boot ──────────
        # This block had NEVER succeeded before 2026-07-29: 4 of 4 live ISOs
        # shipped WITHOUT shim while printing only a warning (sessions
        # 20260724-013844-53b498, 20260725-061608-978c99, and both x86 roles of
        # 20260719-103006-a775c2 all logged "WARNING: xorriso shim
        # post-processing failed; live ISO uses bare GRUB (no shim)").
        # Root causes, each proven against 53b498's real ISO:
        #   1. it extracted UPPERCASE /EFI/BOOT/BOOTX64.EFI, but grub-mkrescue
        #      writes the (case-sensitive) Rock Ridge tree LOWERCASE — the real
        #      path is /efi/boot/bootx64.efi — so the extract always died:
        #        xorriso : FAILURE : Cannot determine attributes of (ISO) source
        #        file '/EFI/BOOT/BOOTX64.EFI' : No such file or directory
        #      and `2>/dev/null || true` swallowed exactly that line. The later
        #      -map of the never-created grubx64.efi then failed the rewrite.
        #   2. even with the extract fixed, patching the ISO TREE is cosmetic:
        #      UEFI firmware boots the El Torito image /efi.img (which is also
        #      the GPT "EFI boot partition" — verified via -report_el_torito /
        #      -report_system_area), so a tree-level shim is never read. The
        #      REPLACEMENT El Torito FAT below is the actual fix.
        #   3. the rewrite had no -boot_image directive, so xorriso DISCARDED
        #      the El Torito + MBR/GPT equipment ("Detected El-Torito boot
        #      information which currently is set to be discarded") — had it
        #      ever produced output, that ISO would have booted NOWHERE.
        #      '-boot_image any replay' regenerates BIOS+UEFI El Torito, the
        #      grub2 MBR and the GPT for the new layout.
        # '-hfsplus off': replay pins grub-mkrescue's Mac APM gap layout to the
        # OLD file placement and libisofs dies "GPT partitions 1 and 2 overlap
        # by 80 blocks"; dropping the Mac blessing resolves it, and shim is a
        # Microsoft-signed PC artifact — Mac APM boot is not an SB-shim target.
        # (grub-mkstandalone was probed by the old gate but never invoked —
        # dropped; mkfs.vfat + mtools build the replacement FAT instead.)
        # A FAILED attempt now FAILS THE BUILD: shim installed on the build
        # host declares Secure Boot intent (the .img path installs it
        # unconditionally on the same signal), every step past the tool probe
        # is deterministic tooling — not environment — and warn-only is exactly
        # how 4/4 ISOs shipped broken. A host WITHOUT shim keeps the
        # informational skip; missing sbsign/org-key only degrades to a LOUD
        # warning (environmental, and shim without a signed GRUB still boots
        # non-SB machines unchanged).
        _shim_src="$(find /usr/share/shim /usr/lib/shim 2>/dev/null \
            \( -name 'BOOTX64.EFI' -o -name 'shimx64.efi' \) 2>/dev/null | head -1 || true)"
        if [ -f "${ISO_PATH}" ] && [ -n "${_shim_src}" ] && [ -f "${_shim_src}" ] \
                && command -v xorriso >/dev/null && command -v mkfs.vfat >/dev/null \
                && command -v mcopy >/dev/null && command -v mmd >/dev/null; then
            info "Post-processing live ISO to add shim (Secure Boot: shim→signed GRUB→kernel)"
            _iso_tmp="${ISO_PATH}.shim-work"
            rm -rf "${_iso_tmp}"; mkdir -p "${_iso_tmp}/EFI/BOOT"
            _shim_fail() {
                err "shim post-processing FAILED: $1"
                err "Refusing to ship the live ISO without its Secure Boot chain — 4/4 prior"
                err "live ISOs shipped exactly that way, silently. Uninstall sys-boot/shim from"
                err "the BUILD HOST if a shim-less live ISO is genuinely wanted."
                rm -rf "${_iso_tmp}"
                exit 1
            }
            # 1) GRUB EFI out of the ISO — probe the tree CASE-INSENSITIVELY,
            #    fall back to unpacking the El Torito /efi.img (authoritative
            #    for firmware anyway). Errors are LOUD from here on.
            _grub_in_iso="$(xorriso -indev "${ISO_PATH}" -find / -type f 2>/dev/null \
                | tr -d "'" | grep -iE '^/efi/boot/bootx64\.efi$' | head -1 || true)"
            if [ -n "${_grub_in_iso}" ]; then
                xorriso -indev "${ISO_PATH}" -osirrox on \
                    -extract "${_grub_in_iso}" "${_iso_tmp}/EFI/BOOT/grubx64.efi" \
                    || _shim_fail "could not extract ${_grub_in_iso} from ${ISO_PATH}"
            else
                xorriso -indev "${ISO_PATH}" -osirrox on \
                    -extract /efi.img "${_iso_tmp}/efi-old.img" \
                    || _shim_fail "no /efi/boot/bootx64.efi in the ISO tree and /efi.img is not extractable"
                mcopy -n -i "${_iso_tmp}/efi-old.img" ::/efi/boot/bootx64.efi \
                    "${_iso_tmp}/EFI/BOOT/grubx64.efi" \
                    || _shim_fail "the El Torito /efi.img carries no efi/boot/bootx64.efi"
            fi
            chmod u+w "${_iso_tmp}/EFI/BOOT/grubx64.efi"   # osirrox preserves the ISO's r--r--r--
            # 2) Sign GRUB with the org key so shim verifies it. In-place sbsign
            #    (--output X X) is live-proven by the .img path ("GRUB EFI
            #    signed with org key" in 3 sessions' logs). Without a key the
            #    chain is INCOMPLETE — SB firmware will refuse the unsigned
            #    GRUB — but non-SB boot is unchanged: warn loudly, keep going.
            if command -v sbsign >/dev/null && [ -f "${SBKEY:-}" ] && [ -f "${SBCRT:-}" ]; then
                sbsign --key "${SBKEY}" --cert "${SBCRT}" \
                    --output "${_iso_tmp}/EFI/BOOT/grubx64.efi" \
                    "${_iso_tmp}/EFI/BOOT/grubx64.efi" \
                    && info "Live GRUB EFI signed with org key" \
                    || _shim_fail "sbsign failed on the live GRUB EFI (key: ${SBKEY})"
            else
                warn "live ISO: shim will ship with an UNSIGNED GRUB (sbsign or the org key is"
                warn "unavailable) — Secure Boot firmware will refuse it until GRUB is signed;"
                warn "non-Secure-Boot boot is unaffected."
            fi
            # 3) Shim + MOK manager.
            cp "${_shim_src}" "${_iso_tmp}/EFI/BOOT/BOOTX64.EFI" \
                || _shim_fail "could not stage shim from ${_shim_src}"
            _mmgr="$(find /usr/share/shim /usr/lib/shim 2>/dev/null \
                \( -name 'mmx64.efi' -o -name 'MokManager.efi' \) | head -1 || true)"
            if [ -n "${_mmgr}" ]; then
                cp "${_mmgr}" "${_iso_tmp}/EFI/BOOT/mmx64.efi" \
                    || _shim_fail "could not stage MokManager from ${_mmgr}"
            else
                warn "live ISO: no mmx64.efi/MokManager next to shim — org-cert MOK enrollment"
                warn "from this media will not be possible (the shim chain itself still works)."
            fi
            # Org cert for enrollment inside the live env. SB_ETC_DIR /
            # SB_EFI_VENDOR come from the boot-chain identity fold (same
            # resolution as the stager), so UNAFFILIATED media carries the cert
            # under the neutral efi/gentoo/ dir. Tolerant glob: no cert staged
            # is a legitimate (--no-secure-boot / unsigned) build.
            if [ -d "${SYSROOT}${SB_ETC_DIR}" ]; then
                mkdir -p "${_iso_tmp}/EFI/${SB_EFI_VENDOR}"
                cp "${SYSROOT}${SB_ETC_DIR}"/*.{crt,cer,auth} \
                   "${_iso_tmp}/EFI/${SB_EFI_VENDOR}/" 2>/dev/null || true
            fi
            # 4) REPLACEMENT El Torito FAT — the filesystem firmware actually
            #    reads (El Torito UEFI entry + GPT ESP both point at /efi.img).
            #    Same efi/boot layout grub-mkrescue used; sized to content + 3
            #    MiB slack (replay accepts a size different from the original —
            #    proven with an 8 MiB image against 53b498's real ISO).
            _efi_new="${_iso_tmp}/efi-new.img"
            _need_kb="$(du -kc "${_iso_tmp}/EFI/BOOT/"* | tail -1 | cut -f1)"
            truncate -s "$(( _need_kb / 1024 + 3 ))MiB" "${_efi_new}" \
                || _shim_fail "could not allocate the replacement EFI FAT image"
            mkfs.vfat "${_efi_new}" >/dev/null \
                || _shim_fail "mkfs.vfat on the replacement EFI image failed"
            mmd -i "${_efi_new}" ::/efi ::/efi/boot \
                || _shim_fail "mmd (mtools) failed on the replacement EFI image"
            mcopy -i "${_efi_new}" "${_iso_tmp}/EFI/BOOT/BOOTX64.EFI" ::/efi/boot/bootx64.efi \
                || _shim_fail "mcopy of shim into the replacement EFI image failed"
            mcopy -i "${_efi_new}" "${_iso_tmp}/EFI/BOOT/grubx64.efi" ::/efi/boot/grubx64.efi \
                || _shim_fail "mcopy of grubx64.efi into the replacement EFI image failed"
            if [ -f "${_iso_tmp}/EFI/BOOT/mmx64.efi" ]; then
                mcopy -i "${_efi_new}" "${_iso_tmp}/EFI/BOOT/mmx64.efi" ::/efi/boot/mmx64.efi \
                    || _shim_fail "mcopy of mmx64.efi into the replacement EFI image failed"
            fi
            # Org certs into the FAT too — MokManager browses the ESP it booted
            # from, not the ISO9660 tree.
            if [ -d "${_iso_tmp}/EFI/${SB_EFI_VENDOR}" ] \
                    && ls "${_iso_tmp}/EFI/${SB_EFI_VENDOR}/"* >/dev/null 2>&1; then
                mmd -i "${_efi_new}" "::/efi/${SB_EFI_VENDOR}" \
                    || _shim_fail "mmd of the vendor cert dir failed"
                mcopy -i "${_efi_new}" "${_iso_tmp}/EFI/${SB_EFI_VENDOR}/"* "::/efi/${SB_EFI_VENDOR}/" \
                    || _shim_fail "mcopy of the org certs into the EFI image failed"
            fi
            # 5) Rewrite the ISO, REPLAYING the boot equipment, and mirror the
            #    shim chain into the (lowercase, matching grub-mkrescue) tree so
            #    a mounted ISO shows what the firmware will run.
            _iso_new="${ISO_PATH%.iso}-sb.iso"
            _xr_args=( -boot_image any replay -hfsplus off
                       -map "${_efi_new}" /efi.img
                       -map "${_iso_tmp}/EFI/BOOT/BOOTX64.EFI" /efi/boot/bootx64.efi
                       -map "${_iso_tmp}/EFI/BOOT/grubx64.efi" /efi/boot/grubx64.efi )
            [ -f "${_iso_tmp}/EFI/BOOT/mmx64.efi" ] \
                && _xr_args+=( -map "${_iso_tmp}/EFI/BOOT/mmx64.efi" /efi/boot/mmx64.efi )
            [ -d "${_iso_tmp}/EFI/${SB_EFI_VENDOR}" ] \
                && _xr_args+=( -map "${_iso_tmp}/EFI/${SB_EFI_VENDOR}" "/efi/${SB_EFI_VENDOR}" )
            xorriso -indev "${ISO_PATH}" -outdev "${_iso_new}" "${_xr_args[@]}" \
                || { rm -f "${_iso_new}"; _shim_fail "xorriso rewrite (-boot_image any replay) failed"; }
            # 6) POSTCONDITION, not vibes: the NEW El Torito FAT must carry the
            #    byte-identical shim where firmware will look for it.
            xorriso -indev "${_iso_new}" -osirrox on \
                -extract /efi.img "${_iso_tmp}/efi-verify.img" \
                || { rm -f "${_iso_new}"; _shim_fail "cannot re-extract /efi.img from the rewritten ISO"; }
            mcopy -n -i "${_iso_tmp}/efi-verify.img" ::/efi/boot/bootx64.efi \
                "${_iso_tmp}/verify-bootx64.efi" \
                || { rm -f "${_iso_new}"; _shim_fail "the rewritten /efi.img has no efi/boot/bootx64.efi"; }
            cmp -s "${_shim_src}" "${_iso_tmp}/verify-bootx64.efi" \
                || { rm -f "${_iso_new}"; _shim_fail "bootx64.efi inside the rewritten /efi.img is NOT the shim binary"; }
            mv "${_iso_new}" "${ISO_PATH}"
            rm -rf "${_iso_tmp}"
            info "Shim added to live ISO and VERIFIED (El Torito FAT rebuilt: shim → grubx64.efi"
            info "→ kernel; Mac APM/HFS+ blessing dropped — see comment). Secure Boot ready."
        elif [ -f "${ISO_PATH}" ] && [ -n "${_shim_src}" ]; then
            warn "shim found (${_shim_src}) but xorriso/mkfs.vfat/mtools (mcopy+mmd) is missing —"
            warn "cannot post-process; live ISO ships BARE GRUB (no Secure Boot chain)."
        elif [ -f "${ISO_PATH}" ]; then
            info "Shim not found on build host (install sys-boot/shim); live ISO uses bare GRUB (no Secure Boot chain)"
        fi
        fi
    elif ${LIVE_ISO}; then
        warn "Live ISO requested but no vmlinuz/modules present — skipping (don't pass --skip-kernel)"
    fi
    if ${LIVE_ISO} && late_step_runs image-live && [ -f "${ISO_PATH}" ]; then late_step_done image-live; fi

    if ${INSTALLER_ISO}; then
        INSTALLER_ISO_PATH="${WORK_DIR}/${BRAND}-x86-amd64-${ROLE_TAG}-${ENV}-${BUILD_TS}.installer.iso"
        banner "Building INSTALLER image (installer ISO: stage4 + install-x86.sh; boot a live USB to install)"
        INST_DIR="${BUILD_ROOT}/isoroot-installer"
        rm -rf "${INST_DIR}"; mkdir -p "${INST_DIR}/stage4"
        cp "${STAGE4}" "${INST_DIR}/stage4/"
        cp "${SPECS_DIR}/installer/install-x86.sh" "${INST_DIR}/install-x86.sh"; chmod +x "${INST_DIR}/install-x86.sh"
        # UNAFFILIATED: neutralize the STAGED installer copy — UI titles, the
        # cmdline key it greps, the home.conf path it sources, and the partition
        # labels it formats. Functional patterns are asserted first so upstream
        # drift fails the build loudly instead of shipping a half-neutral ISO.
        if ${UNAFFILIATED}; then
            for _pat in 'hugmesh.install=ncurses' '/etc/hugmesh/home.conf' 'SNAP_ESP' 'SNAP_ROOT' \
                        '# HugMesh x86_64 installer'; do
                grep -qF "${_pat}" "${INST_DIR}/install-x86.sh" \
                    || { err "install-x86.sh drifted: '${_pat}' not found (unaffiliated neutralization would break silently)"; exit 1; }
            done; unset _pat
            sed -i \
                -e "s/hugmesh\.install=/${INSTALL_CMDLINE_KEY}=/g" \
                -e "s|/etc/hugmesh/home.conf|${HOME_CONF_DIR}/home.conf|g" \
                -e "s/\bSNAP_ESP\b/${ESP_LABEL}/g" -e "s/\bSNAP_ROOT\b/${ROOT_LABEL}/g" \
                -e 's/HugMesh Installer/Gentoo Installer/g' \
                -e 's/Install HugMesh onto/Install Gentoo onto/g' \
                -e 's/# HugMesh encrypted-root layout/# Encrypted-root layout/' \
                -e 's/# HugMesh x86_64 installer.*/# Gentoo x86_64 installer (hardened desktop, optional GPU)./' \
                "${INST_DIR}/install-x86.sh"
        fi
        cp "${SPECS_DIR}/etc/fstab" "${INST_DIR}/fstab.template" 2>/dev/null || true
        # ── LUKS2 FDE + unlock-factor + home-archive payloads for the installer ──
        if ${ENCRYPT_ROOT}; then
            : > "${INST_DIR}/encrypt-root"   # marker: installer LUKS2-encrypts the target root
            info "Installer ISO: encrypt-root marker set (installer prompts for the root-unlock passphrase)."
            if [ -n "${LUKS_PASS}" ]; then
                # OPTIONAL unattended passphrase — loudly warned (it lands on the ISO).
                printf '%s' "${LUKS_PASS}" > "${INST_DIR}/luks-passphrase"; chmod 600 "${INST_DIR}/luks-passphrase"
                warn "Installer ISO carries an unattended LUKS passphrase (luks-passphrase, 0600) — anyone with the ISO can read it. Prefer the interactive install-time prompt."
            fi
        fi
        # Boot keyfile factor: generate a random keyfile the installer adds as a 2nd
        # LUKS keyslot (kept on the ESP). The matching copy is also saved to WORK_DIR
        # so the operator can stash it on a KEYS USB.
        if [ "${UNLOCK_KEYFILE}" = "boot" ]; then
            head -c 4096 /dev/urandom > "${INST_DIR}/luks-keyfile"; chmod 600 "${INST_DIR}/luks-keyfile"
            cp "${INST_DIR}/luks-keyfile" "${WORK_DIR}/${BRAND}-x86-amd64-${ROLE_TAG}-${ENV}-${BUILD_TS}.luks-keyfile"; chmod 600 "${WORK_DIR}/${BRAND}-x86-amd64-${ROLE_TAG}-${ENV}-${BUILD_TS}.luks-keyfile"
            info "Installer ISO: boot keyfile generated (also saved to WORK_DIR; stash it on a KEYS USB)."
        fi
        # FIDO2/YubiKey boot factor: marker → installer runs systemd-cryptenroll.
        [ "${UNLOCK_YUBIKEY}" = "boot" ] && { : > "${INST_DIR}/fido2-enroll"; info "Installer ISO: FIDO2/YubiKey LUKS enroll marker set (device must be present at install)."; }
        # Bundle a $HOME archive to unpack into the new user's home at install.
        if [ -n "${INCLUDE_HOME_ARCHIVE}" ] && [ -f "${INCLUDE_HOME_ARCHIVE}" ]; then
            cp "${INCLUDE_HOME_ARCHIVE}" "${INST_DIR}/home-archive.tar.xz"
            info "Installer ISO: bundling home archive ${INCLUDE_HOME_ARCHIVE} (unpacked into the new user's home)."
        fi
        if command -v xorriso >/dev/null; then
            xorriso -as mkisofs -o "${INSTALLER_ISO_PATH}" -volid "${INSTALL_VOLID}" -joliet -rock "${INST_DIR}"
            info "Installer ISO: ${INSTALLER_ISO_PATH}"
            [ "${ISO_PATH}" = "(not built)" ] && ISO_PATH="${INSTALLER_ISO_PATH}"
        else
            INSTALLER_ISO_PATH="${INST_DIR}  (tree; no xorriso to wrap an ISO)"
            warn "xorriso missing — left an installable tree at ${INST_DIR}"
            [ "${ISO_PATH}" = "(not built)" ] && ISO_PATH="${INSTALLER_ISO_PATH}"
        fi
        if [ -f "${INSTALLER_ISO_PATH}" ]; then late_step_done image-installer; fi
    fi
fi

# ── 11b. Kernel reconfiguration contract ───────────────────────────
# <BUILD_ROOT>/kernel-reconfig.env: what scripts/kernel-reconfig-x86.sh needs to rebuild
# THIS image's kernel after an operator's menuconfig edit and repackage the artifacts
# exactly as this run named, labelled and signed them. NO SECRET may ever appear here —
# no password, no LUKS material, no key (only the key's DIRECTORY name, which is the
# fixed <work-dir>/secureboot). Strict KEY=VALUE, one per line, never sourced: the
# reader (the reconfig script and core/kernel_reconfig.py) takes everything after the
# first '=' and accepts only the keys it knows. A session built before this block
# existed has no such file, and the Studio refuses it in one sentence.
_krc_base() { case "$1" in "("*|"") printf '' ;; *) basename -- "${1%% *}" ;; esac; }
kernel_reconfig_env() {
    local f="${BUILD_ROOT}/kernel-reconfig.env" kver signed=no live="" cfg=""
    kver="$(ls -1 "${SYSROOT}/lib/modules" 2>/dev/null | sort -V | tail -1 || true)"
    if [ -f "${SYSROOT}/boot/${UKI_NAME}" ] && [ -f "${SBCRT:-}" ] && command -v sbverify >/dev/null \
       && sbverify --cert "${SBCRT}" "${SYSROOT}/boot/${UKI_NAME}" >/dev/null 2>&1; then
        signed=yes
    fi
    case "${ISO_PATH}" in *.live.iso) live="$(_krc_base "${ISO_PATH}")" ;; esac
    [ -n "${kver}" ] && [ -s "${KRC_DIR}/config-${kver}" ] && cfg="kernel/config-${kver}"
    # One `_krc_kv KEY VALUE` per line (a value never carries a newline). Written as a
    # call, not as KEY=VALUE text, so no line here reads as a shell assignment — the
    # role-tag guard (test-role-key-spelling.sh A4d) scans this file for those.
    _krc_kv() { local v="${2-}"; printf '%s=%s\n' "$1" "${v//$'\n'/ }"; }
    {
        _krc_kv KR_FORMAT 1
        _krc_kv BUILD_TS "${BUILD_TS}";           _krc_kv BRAND "${BRAND}"
        _krc_kv BRAND_TITLE "${BRAND_TITLE}";     _krc_kv ROLE "${ROLE}"
        _krc_kv ROLE_TAG "${ROLE_TAG}";           _krc_kv ROLE_K8S "${ROLE_K8S}"
        _krc_kv ENV "${ENV}";                     _krc_kv UNAFFILIATED "${UNAFFILIATED}"
        _krc_kv UKI_NAME "${UKI_NAME}";           _krc_kv ROOT_LABEL "${ROOT_LABEL}"
        _krc_kv ESP_LABEL "${ESP_LABEL}";         _krc_kv SB_ETC_DIR "${SB_ETC_DIR}"
        _krc_kv SB_EFI_VENDOR "${SB_EFI_VENDOR}"; _krc_kv SECURE_BOOT "${SECURE_BOOT}"
        _krc_kv UKI_SIGNED "${signed}";           _krc_kv DEFAULT_USER "${DEFAULT_USER}"
        _krc_kv LIVE_ROOT_MOUNTPOINTS "${LIVE_ROOT_MOUNTPOINTS}"
        _krc_kv LIVE_VOLID "${LIVE_VOLID}";       _krc_kv INSTALL_VOLID "${INSTALL_VOLID}"
        _krc_kv SLX_TYPE "${SLX_TYPE:-}";         _krc_kv JOBS "${JOBS}"
        _krc_kv KVER "${kver}";                   _krc_kv KERNEL_FROM_CACHE "${KCACHE_HIT}"
        _krc_kv KERNEL_CONFIG "${cfg}"
        _krc_kv COMPRESS_IMG "${COMPRESS_IMG}";   _krc_kv COMPRESS_LEVEL "${COMPRESS_LEVEL}"
        _krc_kv STAGE4 "$(_krc_base "${STAGE4:-}")"
        _krc_kv IMG "$(_krc_base "${IMG_PATH}")"
        _krc_kv FS_TAR "$(_krc_base "${FS_TAR_PATH}")"
        _krc_kv LIVE_ISO "${live}"
        _krc_kv INSTALLER_ISO "$(_krc_base "${INSTALLER_ISO_PATH}")"
    } > "${f}.tmp" && mv -f "${f}.tmp" "${f}" \
        && info "Kernel reconfiguration contract: ${f}" \
        || warn "could not write ${f} — the Studio's \"Kernel config…\" will refuse this image"
}
${SKIP_KERNEL} || kernel_reconfig_env

# ── 12. Summary ────────────────────────────────────────────────────
# UNAFFILIATED prints a neutral summary: no k8s/cluster-domain/KEYS-stick lines
# (none of that machinery exists on a plain desktop) — same neutralization the
# firstboot banner gets above ('hardened desktop' wording precedent).
if ${UNAFFILIATED}; then
    echo -e "\n${CYAN}${BOLD}=== ${BRAND_TITLE} x86_64 (hardened desktop, role=${ROLE}) ===${RST}"
else
    echo -e "\n${CYAN}${BOLD}=== ${BRAND_TITLE} x86_64 (hardened k8s, role=${ROLE}) ===${RST}"
fi
echo "  Profile:    $(readlink "${SYSROOT}/etc/portage/make.profile" | sed 's|.*/profiles/||')  (effective: read from the make.profile symlink, not from a spec copy)"
selinux_summary_line x86-64 "${SPECS_DIR}"
echo "  Kernel:     $(${SKIP_KERNEL} && echo 'skipped' || echo 'Gentoo hardened (gentoo-sources + hardened profile + KSPP/SELinux config)')"
if ${UNAFFILIATED}; then
    echo "  Role:       ${ROLE}   (no cluster affiliation)"
    echo "  ENV:        ${ENV}   (plain desktop: no cluster DNS/ACME machinery baked)"
else
    echo "  Role:       ${ROLE}   (cluster domain: ${CLUSTER_DOMAIN})"
    echo "  ENV:        ${ENV}   $([ "${ENV}" = test ] && echo '(LAN-first: cluster wildcard DNS; cloudflared/ACME pruned)' || echo '(PROD: public domain; Cloudflare/ACME; creds from keys USB)')"
fi
echo "  Brand:      ${BRAND} / \"${BRAND_TITLE}\" / ${ORG}${CONFIG_FILE:+   (profile: ${CONFIG_FILE})}"
echo "  GPU:        $(${GPU} && echo 'vendor-agnostic Mesa/Vulkan (amdgpu/i915/nouveau) + DRM kernel' || echo 'headless (no Mesa/Vulkan, virtio-gpu console only)')"
if ! ${UNAFFILIATED}; then
    echo "  k8s:        ${ROLE_K8S}  (init/join/single-node is applied at runtime by the KEYS stick)"
    echo "  Labels:     ${ROLE_LABELS}  (set on the KEYS stick: .hugmesh.node_labels)"
    echo "  headscale:  $(${ROLE_HEADSCALE} && echo 'in runlevel (identity/mesh control server)' || echo 'no (tailscale client only)')"
fi
echo "  Work dir:   ${WORK_DIR}  (products below); build root: ${BUILD_ROOT}"
echo "  Stage4:     ${STAGE4}"
echo "  Image:      ${IMG_PATH}"
echo "  FS tarball: ${FS_TAR_PATH}"
echo "  Live ISO:   ${ISO_PATH}"
echo "  Installer:  ${INSTALLER_ISO_PATH}"
echo ""
echo "  growroot expands the ext4 root to fill the medium on first boot."
echo "  Default artifact = the .img (dd it to a disk/USB; UEFI GPT, GRUB-EFI removable)."
# KEYS-stick provisioning is cluster machinery — an unaffiliated desktop has no
# stick to provision (the case below already has no arm for standalone roles).
if ! ${UNAFFILIATED}; then
    echo ""
    echo "  Provision a KEYS stick for this node with:"
    # The profile comes from HUGMESH_ROLE_KEYPROFILE, not from a fourth hand-copy of
    # the same table. This hint is the ONLY thing that ever joined the CLI token to a
    # k8s label: a sentence an operator retypes onto the KEYS stick. ROLE_LABELS is
    # declared "informational" above and printed once below; it is never written into
    # the sysroot and never read by provision.sh.
    _kp="$(hugmesh_role_keyprofile "${ROLE}" || true)"
    if [ -n "${_kp}" ]; then
        echo "    ./scripts/gen-provision-keys.sh -r ${_kp} -o keys-${ROLE_TAG}"
        case "${ROLE}" in
            pki)         echo "      # control-plane (kubeadm init)" ;;
            backend)     echo "      # worker; label hugmesh.net/backend=true" ;;
            frontend)    echo "      # worker; label hugmesh.net/frontend=true" ;;
            backend-gpu) echo "      # worker; then edit: hugmesh.role=games, node_labels { hugmesh.net/compute: gpu, hugmesh.net/games: \"true\" }" ;;
            omnibus)     echo "      # single-node CP; all labels (pki/backend/frontend/compute=gpu/games=true)" ;;
            edge-ai)     echo "      # GPU inference worker; node_labels { hugmesh.net/compute: gpu, hugmesh.net/games: \"true\", hugmesh.net/edge-ai: \"true\" }" ;;
        esac
    fi
fi
