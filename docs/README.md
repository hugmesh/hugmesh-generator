# hugmesh-generator docs index

The docs for the image/infra layer. State key used throughout:
**✅ shipped** (on `main`) · **🚧 in-flight** (open branch/PR) · **🔭 planned**
(design only). New operators: start with [`RUNNING.md`](RUNNING.md), then read
[`ARCHITECTURE.md`](ARCHITECTURE.md).

## Operating & building

- [`RUNNING.md`](RUNNING.md) — end-to-end runbook (clone → build → keys → flash → provision → cluster).
- [`SERVE-YOUR-MESH.md`](SERVE-YOUR-MESH.md) — from nothing to a reachable login page: generate a whole platform, serve it **locally**, then optionally expose it **publicly** over a Tor `.onion`, a Dynamic-DNS host, or a tunnel.
- [`FIRST-RUN.md`](FIRST-RUN.md) — the one-time, advisory bootstrap of the first Studio or CLI run: per-user `~/.local/bin` links, a `properties.json`, and a doctor pass (✅).
- [`NIXOS-STEAMOS.md`](NIXOS-STEAMOS.md) — the Studio wizard and ncurses menu on NixOS / SteamOS (Steam Deck) / Arch / Debian / Fedora: the additive Nix flake (`flake.nix`/`shell.nix`) and the portable bash launcher (`scripts/studio-launch.sh`), for hosts without `python3`/`make`/FHS (✅).
- [`LOCAL-TESTING.md`](LOCAL-TESTING.md) — LAN `.test` fleet testing.
- [`RELEASING.md`](RELEASING.md) — **how to release the whole org with one command**, `scripts/release.sh` (`--channel beta`, also `scripts/release-beta.sh`, or `--channel stable` from per-repo `release/X.Y` branches): how channels work, the dependency order (Maven chain, gateway, overlays, Java images, UIs, games, mesh node, Studio, site), the two web-UI-only steps, resume and recovery, bumping a version, and troubleshooting (✅).
- [`STUDIO-INSTALLERS.md`](STUDIO-INSTALLERS.md) — the Studio's **Windows MSI** and **Linux Flatpak**: what they package, what they still need from the host, and how a release is cut (✅).
- [`RESOURCE-LIMITS.md`](RESOURCE-LIMITS.md) — cap the **CPU / memory / GPU** that builds, the local stack, emulated meshes and kind nodes may use, so the machine stays usable (✅).
- [`LOCAL-STACK.md`](LOCAL-STACK.md) — `make stack-up` local-dev compose stack (opt-in upstream tuwunel/Mastodon for dev only).
- [`ADMIN-CONSOLES.md`](ADMIN-CONSOLES.md) — **every admin/moderation console: URL, the role that opens it, and its HONEST state** (probed live). It says which panels are dark and why, what Matrix/Mastodon/forum administration can and cannot do on this mesh, and how to sign in with an account that holds the roles.
- [`DEVOPS.md`](DEVOPS.md) — GitLab CI, runner, binhost, build distribution.
- [`BUILD-MATRIX.md`](BUILD-MATRIX.md) — the canonical platform×role×env build matrix, the four build channels (CLI / make / ncurses menu / Studio GUI), the **all-options-in-all-menus** rule + the `make matrix-check` harness (✅).
- [`MENU.md`](MENU.md) — the ncurses/whiptail build menu (`scripts/build-menu.sh`, `make menu`): every screen, the live detached-build progress monitor + re-attach, and the plain-prompt `NO_TUI` fallback (✅).
- [`IMAGE-INVENTORY.md`](IMAGE-INVENTORY.md) — generated full cross-product of every advertised image × every build channel (131 distinct images, 68 with a channel gap); regenerate with `scripts/emit-image-inventory.py`, gated by `make inventory-check` — do not hand-edit.
- [`KERNEL-RECONFIG.md`](KERNEL-RECONFIG.md) — **Kernel config…** on the Build page: menuconfig a built x86 image, then rebuild only the kernel, re-sign the UKI with the build's key and repackage the stage4/.img/ISOs (`scripts/kernel-reconfig-x86.sh`); also why the live ISO no longer ships the module-signing key. Proven on a real build: the key fix, menuconfig mid-build, the kernel rebuild, re-signing and stage4. ⚠️ The `.img` patch and the live-squashfs repack have not yet run end to end on a real build, and no boot of a rebuilt image has been proven; the two ISO rewrites were run by hand on real ISOs.
- [`SHARED-BINPKG.md`](SHARED-BINPKG.md) — the shared per-arch binpkg pools, stage3 seed cache and fleet distfiles, plus the CHOST/`-mcpu` pool-fingerprint guard (✅ mechanism + guard shipped; ⚠️ the compile-once speedup itself is still owed a real cross-build to prove).
- [`BINPKG-MEASUREMENT-PLAN.md`](BINPKG-MEASUREMENT-PLAN.md) — the protocol and the log-reading instrument (`make binpkg-reuse-report`) for the compile-once binpkg speedup that `SHARED-BINPKG.md` lists as unproven, plus what the fingerprint guard does and does not prove (✅ harness, tested on synthetic logs and real-log excerpts; ⚠️ no real measurement yet — operator-only).
- [`PYTHON-TARGETS-SEED-DRIFT.md`](PYTHON-TARGETS-SEED-DRIFT.md) — why `PYTHON_TARGETS`/`PYTHON_SINGLE_TARGET` are **derived from the stage3 seed** and never hardcoded. It covers portage's make.conf-replaces vs package.use-adds semantics, the two mirror-image fleet failures a frozen `python3_NN` caused (2026-07-16 autounmask wall, 2026-07-29 `dev-python` slot conflict), and what the guard now asserts. **Read this before touching a `python3_NN` literal anywhere.**
- [`PLATFORM-BUILD-UNIFORMITY.md`](PLATFORM-BUILD-UNIFORMITY.md) — a measured survey of how the platforms' build structures diverge (measured on eight builders; the canonical ladder now spans ten). It covers per-platform stage ladders, the three emerge-invocation shapes, the emerge-group taxonomy, what per-package data reaches the stream vs only a log (and where the cross builds destroy it), 24 classified divergences, and a proposed canonical ladder (🔭 survey; no behaviour change).
- [`STUDIO-WIZARD-FLOW.md`](STUDIO-WIZARD-FLOW.md) — the Studio image-build wizard's **4-choice → 7-step** flow (mesh node / local Docker mesh / mesh client / standalone), per-path page map, and the ncurses/CLI/web-UI **parity TODO** (✅ GUI; 🔭 other channels).
- [`RESERVED-PREFIXES.md`](RESERVED-PREFIXES.md) — reserved `ROLE_`/`DOMAIN_` and route first-segment prefixes.
- [`GO-LIVE-WIZARD.md`](GO-LIVE-WIZARD.md) — superadmin go-live wizard (bring-your-own-domain / cloudflare-tunnel / DuckDNS-DDNS / tailscale-funnel / router-portforward / tor-onion providers), CLI + ncurses + Studio front-ends (✅ v1 consolidated).
- [`GOLIVE-ORG-EXPORT.md`](GOLIVE-ORG-EXPORT.md) — the Go-Live wizard's opt-in **Export to GitHub org** step: a per-domain *GitHub org* cell on the Domains step (GUI and text mode), a dry-run plan of the domain's repositories as single-commit snapshots renamed `hugmesh-*` -> `<brand>-*` plus a generated `<domain>.github.io` site repository whose workflows clone and build them all; apply only on the typed org name, never a force or a delete; the engine is `core/org_export.py` with a `--org-export` CLI; placeholder names only (`mesh.example`, `exampleorg`) (✅).
- [`SUPERADMIN-MESH-CLIENT.md`](SUPERADMIN-MESH-CLIENT.md) — how a platform superadmin joins the tailnet mesh and reaches nodes over SSH.
- [`IMAGE-GEN-PROGRESS.md`](IMAGE-GEN-PROGRESS.md) — the image-build worker's optional non-terminal `PROGRESS_URL` side channel. It fills the web progress bar between the start frame and the terminal `COMPLETED`/`FAILED`/`ERROR` result.
- [`PACKAGE-FLAG-BADGES.md`](PACKAGE-FLAG-BADGES.md) — ground truth for the Studio's per-package flag display: every USE-flag state portage can render (re-derived from portage 3.0.81.2's own formatter), which of the four columns (USE_EXPAND / USE / KEYWORDS / LICENSE) each channel can source, the 100%-coverage **offline** hover-doc sources, and the badge colour+emoji mapping (🔭 semantics only; no feature code).
- [`PACKAGE-RESOLUTION-RISCV-MIPS.md`](PACKAGE-RESOLUTION-RISCV-MIPS.md) — the measured package resolution report for riscv64 (with and without SELinux), mips64el and mips64: per role, resolvable or the first missing component, from a pretend resolve in the existing builder image (`scripts/package-resolution-report.py`). It is the source of every greyed role reason for those arches, and a Studio test holds the catalog to it.

## Architecture

- [`ARCHITECTURE.md`](ARCHITECTURE.md) — full topology, gateway pattern, identity, multi-tenancy/superadmin, role cascade, and the roadmap.
- [`ROUTE-ACCESS.md`](ROUTE-ACCESS.md) — `gateway_route_access` model (incl. 🔭 MFA-required fail-closed gating).
- [`HEAVY-TIER.md`](HEAVY-TIER.md) — heavy datastores (Kafka/ClickHouse/Uptrace) on the x86 worker.
- [`MESH-TEMPLATING.md`](MESH-TEMPLATING.md) — multi-tenant mesh repo-templating: Handlebars render engine, guardrails, archetype rendering, and cross-mesh foreign-base ingestion (Phases 1–7, ✅ merged).
- [`BRANDING.md`](BRANDING.md) — what a tenant's rendered generator copy rebrands (and never touches), plus the render engine's `renames[]` pilot. This file itself is re-filed as `docs/BRANDING-<org-slug>.md` per tenant.
- [`BRAND-MODEL.md`](BRAND-MODEL.md) — the brand model: one **superbrand** governing its brands. The seven words every screen uses (guarded against the Studio's word table by `studio/tests/test_brand_record_words.py`), the one brand record file, the id rule, inherit-then-override looks, the ways to reach a brand and what each start path does with them (🚧 Studio: the Docker route; the builders and the kind scripts read the record in later work).
- [`LOGIN-THEME.md`](LOGIN-THEME.md) — `scripts/tooling/derive-theme.py`: render the login-ui `snap-theme.css` (or its `login-theme` ConfigMap) from brand colours / fonts / presets at render time, through the same `compose_login_css()` the Studio and the mesh-bootstrap CLI use.
- [`FEDERATION-EXAMPLES.md`](FEDERATION-EXAMPLES.md) — the runtime side of native-federation: how a host shell discovers and mounts remotes, walked through with the four runnable archetype example codebases. It pairs with `MESH-TEMPLATING.md`, which covers the render side.
- [`PHASE5-DECISIONS.md`](PHASE5-DECISIONS.md) — Phase 5 detail: the first tailnet-internal publish of rendered tenant repos to Forgejo, signed provenance, domain-reconcile writeback.

## Security & hardening

- [`SECURITY.md`](SECURITY.md) — per-app identity matrix, SELinux, mTLS, role cascade.
- [`MFA-ROLLOUT.md`](MFA-ROLLOUT.md) — operator runbook for turning on the gateway's `mfa_required` enforcement floor + admin-bff step-up: preconditions, order of operations, rollback. **Default posture today: OFF** — seeds, gateway wiring, CI gates and e2e all shipped; only the live-cluster operator flip remains.
- [`CLUSTER-HARDENING-PLAN.md`](CLUSTER-HARDENING-PLAN.md) — cluster hardening posture.
- [`CRYPTO-AUDIT.md`](CRYPTO-AUDIT.md) — crypto choices + PQC/SHA-3 readiness (🚧 supply-chain hardening roadmap).
- [`ENCRYPTION-AT-REST.md`](ENCRYPTION-AT-REST.md) — disk/FDE encryption.
- [`POSTGRES-HARDENING.md`](POSTGRES-HARDENING.md) — Postgres hardening.
- [`DOMAIN-LOCK.md`](DOMAIN-LOCK.md) — per-domain lock enforcement.
- [`USERNAME-CONFUSABLE.md`](USERNAME-CONFUSABLE.md) — confusable-username defenses.
- [`DEVICE-REGISTRY-KEY-ROTATION.md`](DEVICE-REGISTRY-KEY-ROTATION.md) — device-license registry + key rotation.
- [`PENTEST-SCHEDULES.md`](PENTEST-SCHEDULES.md) — continuous OWASP pen-test CI stage.
- [`NVD-API-KEY.md`](NVD-API-KEY.md) — the free NVD API key OWASP Dependency-Check (every SCA job, the Studio's fleet pen-test, `make pentest`) needs: request it, ACTIVATE it from NVD's email, verify it, store it in the Studio, and set the `NVD_API_KEY` org secret without storing an empty value.

## Optional services & platform features

- [`OPTIONAL-SERVICES.md`](OPTIONAL-SERVICES.md) — akkoma/tuwunel/phpBB/games/owncast/tube/character-studio/character-forge add/remove framework (✅ build-time, 🚧 live cut-over).
- [`XR-CHAT.md`](XR-CHAT.md) — "Shadows of the Net" XR chat room + the Character Forge (3D) multi-app slug (DEFAULT-OFF; WebXR/Quest + desktop face-tracking architecture, coturn dependency note).
- [`MESHTASTIC-BRIDGE.md`](MESHTASTIC-BRIDGE.md) — Meshtastic LoRa mesh ↔ Matrix bridge, a DEFAULT-OFF runtime-only optional service (Matrix appservice + LoRa radio transports over USB-serial / TCP / MQTT).
- [`LORAWAN-MESH-SYNC.md`](LORAWAN-MESH-SYNC.md) — companion to `MESHTASTIC-BRIDGE.md`, covering the *other* LoRa technology: LoRaWAN WAN reach + near-mesh sync (🔭 design-only, phase 1 of 4 — nothing implemented yet).
- [`MESH-VISIBILITY.md`](MESH-VISIBILITY.md) — the `friends` decision: why a mesh device's `visibility=friends` setting behaves as `private` today (the platform has no friendship graph to enforce it against), and what must be decided before it can ship.
- [`EGRESS-VPN.md`](EGRESS-VPN.md) — outgoing public egress via operator `.conf`.
- [`NODE-STORAGE.md`](NODE-STORAGE.md) — attach + register node-pinned storage.
- [`GAMES-APPSTORE.md`](GAMES-APPSTORE.md) — per-domain FOSS game-server catalog + instance lifecycle.
- [`EDGE-AI.md`](EDGE-AI.md) — GPU inference node serving an OpenAI-compatible model API to the mesh (DEFAULT-OFF, GPU-gated).
- [`DISCORD-BRIDGE.md`](DISCORD-BRIDGE.md) — link Discord channels to Matrix rooms: what the operator sets up once, and what moderators do.
- [`LOCAL-AI-ASSISTANT.md`](LOCAL-AI-ASSISTANT.md) — set up Ollama on your own PC from the CLI, choose a local coding model for an 8 GB GPU, run a code assistant on a scratch copy of the mesh code (`scripts/local-ai-bench.sh` measures the models on your machine), and build the four prepared `hugmesh-*` models that already know this mesh (`scripts/local-ai-agents.sh` builds and scores them), and run it all without Claude: `scripts/local-ai.sh` (queue, worker, drafts, chat, watch), the Studio's Local AI bar on every page, the text UI's F2 screen, and `--local-ai-status` / `--local-ai-prompt` on the command line.
- [`MESH-CONTROL-OVER-TOR.md`](MESH-CONTROL-OVER-TOR.md) — OPT-IN: a stable control name behind a node-local relay that prefers the pki on the LAN and falls back to the pki's control onion (`--mesh-control-transport lan+onion|onion`), with the measured trade-offs and the KEYS-time key custody.
- [`HEADSCALE-DERP.md`](HEADSCALE-DERP.md) — headscale's built-in DERP relay (on by default, offline-first), the public Tailscale map opt-in (`--headscale-public-derp` / `HEADSCALE_PUBLIC_DERP`), and the ports it needs.
- [`COTURN.md`](COTURN.md) — TURN/STUN relay for Matrix (tuwunel) audio/video (DEFAULT-OFF, runtime-only slug).
- [`GROUP-CALL-SFU.md`](GROUP-CALL-SFU.md) — MatrixRTC group calls on a LiveKit SFU (🔭 design + staged plan; client half dark in matrix-ui, server half not built).
- [`TOR-HIDDEN-SERVICE.md`](TOR-HIDDEN-SERVICE.md) — Tor v3 hidden-service (onion) gateway exposure (DEFAULT-OFF).
- [`CLOUD-BACKUPS.md`](CLOUD-BACKUPS.md) — generator-side leg of per-domain + total-cloud encrypted backups.

## Cloud deploy & external services

- [`CLOUD-DEPLOY.md`](CLOUD-DEPLOY.md) — publish an already-built, cloud-packaged x86 image to AWS/Azure/OpenShift/any qcow2 host via offline-rendered plans, fronted by the Studio DeployPage / ncurses `deploy_screen` / `make deploy-*` (🚧 in-flight; the shared driver `specs/usr/sbin/hugmesh-cloud-deploy` and its provider registry are in the tree).
- [`CLOUD-IMAGE-PACKAGING.md`](CLOUD-IMAGE-PACKAGING.md) — `scripts/cloud-package.sh`: re-packages a built x86 raw `.img` as qcow2 / fixed VHD / checksummed raw for KubeVirt, Azure and AWS import. A standalone post-build operator step, not a build-matrix axis.
- [`PUBLISH-IMAGES.md`](PUBLISH-IMAGES.md) — `scripts/publish-images.sh`: exports one build session's shareable artifacts into a flat publish tree (`SHA256SUMS`, versioned `publish-manifest.json`, optional Ed25519 signature). It cannot ship key material, and it refuses the whole export on the first poisoned candidate.
- [`IDENTITY-PROVIDERS.md`](IDENTITY-PROVIDERS.md) — point a node at the built-in Casdoor IdP (default) or an external OIDC provider (Azure Entra ID, AWS Cognito, generic OIDC) for token validation. Offered from the Studio wizard, local-mesh bootstrap, ncurses, and the cloud-deploy flow.
- [`MANAGED-SERVICES.md`](MANAGED-SERVICES.md) — point an in-mesh backing service (a datastore the mesh normally self-hosts) at a hosted cloud equivalent (AWS/Azure) on a generated node image. Strictly additive and opt-in: self-hosted stays the byte-identical default.

## Client images

- [`CLIENT-IMAGES.md`](CLIENT-IMAGES.md) — per-user device images (FD-04 ✅ shipped; FD-06/07/08 + desktop-app governance 🔭 deferred).
- [`MDM.md`](MDM.md) — the fourth onboarding form (✅ merged): verified GrapheneOS onto a USB-connected Pixel → attest → Headwind MDM enroll → mesh enroll → escrowed enterprise profile → device-registry ingest (`scripts/phone-wizard.sh`); real pre-deploy gaps remain (see its Deferred section).
- [`STANDALONE-DESKTOP.md`](STANDALONE-DESKTOP.md) — hardened standalone NVIDIA desktop images (not a cluster node).
- [`design/PLATFORM-EXPANSION.md`](design/PLATFORM-EXPANSION.md) — Studio hosts beyond Linux and Windows (macOS finish, BSD, Solaris and illumos), a 64-bit Solaris omnibus option, RISC-V and MIPS images, and what happens to every planned device (🔭 design only; every lane is held until the operator confirms).
- [`design/VOLCANO-SCHEDULING.md`](design/VOLCANO-SCHEDULING.md) — Volcano for fair, queue-based sharing of CPU, GPU and AI jobs between domains: gang scheduling, GPU sharing on cluster GPU nodes, and how it fits with the mesh-extension pools (🔭 decided 2026-12-03, not built; opt-in from the Studio and the web console, default off).

## Testing

- [`TEST-ARCHITECTURE.md`](TEST-ARCHITECTURE.md) — test layering.
- [`FINAL-E2E-SWEEP-MATRIX.md`](FINAL-E2E-SWEEP-MATRIX.md) — end-to-end sweep matrix.
- [`KIND-SSO-E2E-FINDINGS.md`](KIND-SSO-E2E-FINDINGS.md) — 2026-08-05: the first real `KIND_PROFILE=sso` cluster run of the native-login e2e spec, and the 16 fresh-cluster blockers it surfaced; re-measured 2026-10-14 (blockers 1-16 fixed on `main`, #693 closed 2026-10-14) — the current substance of the SSO kind-cluster e2e roadmap item.

## Specifications

- [`selinux-module-loading.md`](selinux-module-loading.md) — SELinux node-policy module loading fleet build-script wiring spec (specification only; changes nothing by itself).

## Historical

- [`HANDOFF.md`](HANDOFF.md) — ⚠ **historical snapshot (2026-06-06)**; superseded by the per-feature docs above + git log. Do not treat its finish-list as current.
