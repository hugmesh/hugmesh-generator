#!/usr/bin/env bash
# flag-coverage.sh — builder-flag coverage differ: NO builder option may drift
# out of the Studio GUI unnoticed again.
#
# For each of the six builder scripts it diffs TWO real surfaces against each
# other (nothing hand-copied — both sides are extracted live):
#
#   PARSED   the builder's own arg-parser case arms (the `while [[ $# -gt 0 ]]`
#            … `done` region of build-*-stage4.sh), every `--flag)` alternative.
#   FIELDED  the flags the Studio can actually EMIT for that platform — computed
#            by exercising ImageConfig.to_cli_args() over a per-field sample
#            battery driven by config.py's PLATFORM_FIELD_SUPPORT capability
#            table (a sample-coverage assert makes a new field without a sample
#            fail loudly here, so the battery cannot silently rot).
#
# FORWARD check (6): every PARSED case arm must have at least one alternative
# that is FIELDED, driver-provided (-w/-j from BuildDriver) or on the DOCUMENTED
# allowlist below (aliases, deprecated no-ops, marker-only escape hatches,
# host-side plumbing). An unlisted, unfielded flag = a GUI gap = FAIL.
# REVERSE check (6): every FIELDED flag must be PARSED by that builder — an
# emitted-but-unparsed flag would make every GUI build exit "Unknown option".
#
# Fully static + Qt-free (imports the studio core only); no root, no writes
# outside mktemp. Run directly or via tests/build-matrix/check.sh (COVG bucket):
#   bash tests/build-matrix/flag-coverage.sh
set -u

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${TEST_DIR}/../.." && pwd)"
PYTHON="${PYTHON:-python3}"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

cd "${REPO_DIR}"

FAILS=0

# ── the documented out-of-scope list: "<platform> <flag> — <reason>" ────────────
# Every entry must name a REASON; the forward check prints it on match so the
# report stays self-explaining. Alternatives sharing a case arm with a fielded
# flag (e.g. --domain riding --cluster-domain's arm) need no entry — the arm is
# already covered.
ALLOWLIST="${TMP_DIR}/allowlist.txt"
cat >"${ALLOWLIST}" <<'EOF'
all --print-plan — harness-only dry-run flag (this suite's own probe channel)
all --help — usage text, not an image option
all --no-grow — pure alias of '--grow none' (the fielded spelling)
x86 --nvidia — pure alias of '--gpu-driver nvidia' (the fielded matrix spelling)
x86 --pretend-only — the Desktop step's emerge --pretend check, not an image option: core/desktop_pretend.py appends it to its own throwaway run (own --build-subdir), never to a build
x86 --nvidia-driver — back-compat open|proprietary alias of --gpu-driver
x86 --compile-heavy-apps — CLI-first opt-in: compile firefox/thunderbird/libreoffice from source instead of the default prebuilt -bin twins (specs-x86/portage/heavy-apps-bin.map); not an ImageConfig field yet, Studio follow-up
x86 --skip-mesh — alias posture; the Studio emits the explicit --no-tailscale pair
x86 --skip-sso — alias posture; the Studio emits the explicit --no-sso pair
x86 --trust-ca — fielded through ImageConfig.base_ca_certs (the Secrets store step's CA list), emitted for a CLOUD build only (_trust_ca_args, #588). Kept out of PLATFORM_FIELD_SUPPORT on purpose: that table's per-platform strip would erase a mesh worklist's recorded CA palette on boards that cannot bake it (config.py says why), so this battery cannot see it. Pinned by studio/tests/test_trust_ca.py and tests/scripts/test-trust-ca-flag.sh
rpi5 --trust-ca — same as x86: fielded through base_ca_certs for a CLOUD rpi5-desktop build only (#588); kept out of PLATFORM_FIELD_SUPPORT for the same reason. Pinned by studio/tests/test_trust_ca.py and tests/scripts/test-trust-ca-flag.sh
x86 --domain-go-live — CLI-first (#1201 Go live when ready): repeatable <domain>=<provider> list baked into /etc/hugmesh/domain-go-live; not an ImageConf field yet, Studio follow-up
rpi5 --domain-go-live — CLI-first (#1201 Go live when ready): repeatable <domain>=<provider> list baked into /etc/hugmesh/domain-go-live; not an ImageConf field yet, Studio follow-up
rpi5 --both — pure alias of '--img --iso' (both fielded individually)
rpi5 --user-password — deprecated no-op on this builder (warn+ignore; x86-only field by design)
rpi5 --root-password — deprecated no-op on this builder (warn+ignore; x86-only field by design)
rpi5 --specs-dir — host-side build plumbing (specs tree override), deliberately not a GUI knob
rpi5 --target — host-side cross-toolchain plumbing, deliberately not a GUI knob
frite --user-password — deprecated no-op on this builder (warn+ignore)
frite --root-password — deprecated no-op on this builder (warn+ignore)
frite --specs-dir — host-side build plumbing, deliberately not a GUI knob
frite --target — host-side cross-toolchain plumbing, deliberately not a GUI knob
frite --role — undocumented marker-only escape hatch (no real role axis on this builder)
frite --live — pure alias of '--flavor live' (the fielded axis)
frite --installer — pure alias of '--flavor installer' (the fielded axis)
frite --with-tailscale — x86 MESH_FORCED parity (--standalone --with-tailscale = a local-login desktop on a tailnet with no mesh association); the Studio's `tailscale` field is x86-only in PLATFORM_FIELD_SUPPORT, so widening it to frite is a Studio follow-up, not a builder gap
frite --with-mesh — alias of --with-tailscale (same arm)
frite --no-tailscale — the explicit OFF twin of --with-tailscale (x86 parity); same Studio follow-up
frite --no-mesh — alias of --no-tailscale (same arm)
frite --medium-iso — build-phase opt-in that ADDS the legacy ISO9660 twin next to the raw .img media for a consumer that explicitly wants one; it never changes the bootable artifact, so it is not an ImageConfig field (same class as --no-kernel-cache)
jetson --user-password — deprecated no-op on this builder (warn+ignore)
jetson --root-password — deprecated no-op on this builder (warn+ignore)
jetson --specs-dir — host-side build plumbing, deliberately not a GUI knob
jetson --target — host-side cross-toolchain plumbing, deliberately not a GUI knob
jetson --standalone — parsed then HARD-BLOCKED platform-wide (single boot+root partition); the Studio raises pre-emission by the same contract
jetson --encrypt-root — parsed then HARD-BLOCKED platform-wide (see --standalone); the Studio raises pre-emission
jetson --luks-pass — only meaningful with the hard-blocked --encrypt-root; Studio emission is unreachable on this platform by the same contract
jetson --optional-services — the optional-services selection (2026-11-12: jetson now gates its baked cluster tree with gate_optional_services, which needs the flag to be told what to keep), CLI-first on Jetson: the Studio's services fields emit --optional-services/--exclude-services for x86 + rpi5 only (config.py _services_args; PLATFORM_FIELD_SUPPORT has no jetson), so a Studio Jetson build gets the builder default (akkoma tuwunel phpbb, plus edge-ai on the edge-ai and omnibus roles). Fielding it on Jetson is a Studio follow-up. Pinned by tests/scripts/test-selected-services-only.sh A4 and tests/scripts/test-akkoma-image-pin.sh [defaults]
jetson --all-services — the optional-services selection (2026-11-12: jetson now gates its baked cluster tree with gate_optional_services, which needs the flag to be told what to keep), CLI-first on Jetson: the Studio's services fields emit --optional-services/--exclude-services for x86 + rpi5 only (config.py _services_args; PLATFORM_FIELD_SUPPORT has no jetson), so a Studio Jetson build gets the builder default (akkoma tuwunel phpbb, plus edge-ai on the edge-ai and omnibus roles). Fielding it on Jetson is a Studio follow-up. Pinned by tests/scripts/test-selected-services-only.sh A4 and tests/scripts/test-akkoma-image-pin.sh [defaults]
jetson --exclude-services — the optional-services selection (2026-11-12: jetson now gates its baked cluster tree with gate_optional_services, which needs the flag to be told what to keep), CLI-first on Jetson: the Studio's services fields emit --optional-services/--exclude-services for x86 + rpi5 only (config.py _services_args; PLATFORM_FIELD_SUPPORT has no jetson), so a Studio Jetson build gets the builder default (akkoma tuwunel phpbb, plus edge-ai on the edge-ai and omnibus roles). Fielding it on Jetson is a Studio follow-up. Pinned by tests/scripts/test-selected-services-only.sh A4 and tests/scripts/test-akkoma-image-pin.sh [defaults]
orangepi5 --user-password — deprecated no-op on this builder (warn+ignore)
orangepi5 --root-password — deprecated no-op on this builder (warn+ignore)
orangepi5 --specs-dir — host-side build plumbing, deliberately not a GUI knob
orangepi5 --target — host-side cross-toolchain plumbing, deliberately not a GUI knob
orangepi5 --role — undocumented marker-only escape hatch (no real role axis; path-traversal-gated in the builder)
orangepi5 --live — pure alias of '--flavor live' (the fielded axis)
orangepi5 --installer — pure alias of '--flavor installer' (the fielded axis)
orangepizero2 --user-password — deprecated no-op on this builder (warn+ignore)
orangepizero2 --root-password — deprecated no-op on this builder (warn+ignore)
orangepizero2 --specs-dir — host-side build plumbing, deliberately not a GUI knob
orangepizero2 --target — host-side cross-toolchain plumbing, deliberately not a GUI knob
orangepizero2 --role — undocumented marker-only escape hatch (no real role axis; path-traversal-gated in the builder)
orangepizero2 --live — pure alias of '--flavor live' (the fielded axis)
orangepizero2 --installer — pure alias of '--flavor installer' (the fielded axis)
orangepizero2w --user-password — deprecated no-op on this builder (warn+ignore)
orangepizero2w --root-password — deprecated no-op on this builder (warn+ignore)
orangepizero2w --specs-dir — host-side build plumbing, deliberately not a GUI knob
orangepizero2w --target — host-side cross-toolchain plumbing, deliberately not a GUI knob
orangepizero2w --role — undocumented marker-only escape hatch (no real role axis; path-traversal-gated in the builder)
orangepizero2w --live — pure alias of '--flavor live' (the fielded axis)
orangepizero2w --installer — pure alias of '--flavor installer' (the fielded axis)
orangepizero3 --user-password — deprecated no-op on this builder (warn+ignore)
orangepizero3 --root-password — deprecated no-op on this builder (warn+ignore)
orangepizero3 --specs-dir — host-side build plumbing, deliberately not a GUI knob
orangepizero3 --target — host-side cross-toolchain plumbing, deliberately not a GUI knob
orangepizero3 --role — undocumented marker-only escape hatch (no real role axis; path-traversal-gated in the builder)
orangepizero3 --live — pure alias of '--flavor live' (the fielded axis)
orangepizero3 --installer — pure alias of '--flavor installer' (the fielded axis)
orangepi3-lts --user-password — deprecated no-op on this builder (warn+ignore)
orangepi3-lts --root-password — deprecated no-op on this builder (warn+ignore)
orangepi3-lts --specs-dir — host-side build plumbing, deliberately not a GUI knob
orangepi3-lts --target — host-side cross-toolchain plumbing, deliberately not a GUI knob
orangepi3-lts --role — undocumented marker-only escape hatch (no real role axis; path-traversal-gated in the builder)
orangepi3-lts --live — pure alias of '--flavor live' (the fielded axis)
orangepi3-lts --installer — pure alias of '--flavor installer' (the fielded axis)
orangepi4-lts --user-password — deprecated no-op on this builder (warn+ignore)
orangepi4-lts --root-password — deprecated no-op on this builder (warn+ignore)
orangepi4-lts --specs-dir — host-side build plumbing, deliberately not a GUI knob
orangepi4-lts --target — host-side cross-toolchain plumbing, deliberately not a GUI knob
orangepi4-lts --role — undocumented marker-only escape hatch (no real role axis; path-traversal-gated in the builder)
orangepi4-lts --live — pure alias of '--flavor live' (the fielded axis)
orangepi4-lts --installer — pure alias of '--flavor installer' (the fielded axis)
orangepi4-lts --board — single-board platform: mainline ships ONE Orange Pi RK3399 DTB/defconfig for the whole 4/4B/4 LTS family, so the flag exists only to validate/reject and is deliberately not a GUI knob
all --packages-only — host/CI PREBUILD-phase flag (shared-binpkg): run the emerge that populates PKGDIR then exit BEFORE image assembly; NOT a Studio ImageConfig field (same class as --specs-dir; driven by the prebuild-binaries make target, not a GUI knob)
all --allow-missing-packages — build-phase ESCAPE HATCH, not a product knob: it downgrades the requested-atom completeness gate (which fails a build whose package set did not fully merge under --keep-going) to a warning. Deliberately NOT a Studio field — a GUI checkbox for "ship a degraded image" is exactly the silent-degradation this gate exists to end; an operator who wants it must type it on the command line after reading the missing-atom list. Was x86-only; now every builder carries the gate (the 5 cross builders via scripts/_payload-gate-lib.sh, whose kernel tier this flag can NOT bypass)
rpi5 --distdir — host-side build plumbing (shared READ-ONLY distfiles cache path); NOT a GUI knob on ARM (same class as --specs-dir). x86 DOES field it; the cross builders take it as host plumbing only
frite --distdir — host-side build plumbing (shared READ-ONLY distfiles cache path); NOT a GUI knob on ARM (same class as --specs-dir)
jetson --distdir — host-side build plumbing (shared READ-ONLY distfiles cache path); NOT a GUI knob on ARM (same class as --specs-dir)
orangepi5 --distdir — host-side build plumbing (shared READ-ONLY distfiles cache path); NOT a GUI knob on ARM (same class as --specs-dir)
orangepizero2 --distdir — host-side build plumbing (shared READ-ONLY distfiles cache path); NOT a GUI knob on ARM (same class as --specs-dir)
orangepizero2w --distdir — host-side build plumbing (shared READ-ONLY distfiles cache path); NOT a GUI knob on ARM (same class as --specs-dir)
orangepizero3 --distdir — host-side build plumbing (shared READ-ONLY distfiles cache path); NOT a GUI knob on ARM (same class as --specs-dir)
orangepi3-lts --distdir — host-side build plumbing (shared READ-ONLY distfiles cache path); NOT a GUI knob on ARM (same class as --specs-dir)
orangepi4-lts --distdir — host-side build plumbing (shared READ-ONLY distfiles cache path); NOT a GUI knob on ARM (same class as --specs-dir)
all --shared-assets — host-side build plumbing (the fleet's SHARED asset root: stage3 seed cache + distfiles + per-board binpkg pool). NOT an ImageConfig field on purpose: it never changes the ARTIFACT, only where the build reuses work from, and it must be derived from the WORK DIR (a Studio session's work dir is <out>/sessions/<id>, so a config-level value would be stale the moment the session changes). It IS emitted on every Studio-dispatched build — by BuildDriver._shared_assets_args, which is the same channel -w/-j ride, so it shows up in the command preview. See scripts/_shared-assets-lib.sh
all --no-shared-assets — build-phase ESCAPE HATCH (same class as --allow-missing-packages): opt out of the shared asset root and fall back to a private per-BUILD_ROOT seed/distfiles/pkgdir. Deliberately not a GUI checkbox — an operator who wants to give up fleet reuse (or who is working around a busy pool) types it on the command line; BuildDriver exposes it as driver state (shared_assets="") for the same reason
x86 --from-step — dispatch-time choice, not a config field: the Progress page's per-stage rerun icon (core/rerun_step.py) adds it to the session's extra_flags for one rerun of that session, and every Restart drops it again. A saved config must never carry it (a fresh build has no earlier run to continue, and the builder refuses one)
all --no-kernel-cache — build-phase ESCAPE HATCH (same class as --no-shared-assets): opt out of the signed-kernel artifact cache under <shared-root>/kernel and always recompile + re-sign the kernel. NOT an ImageConfig field: it cannot change the ARTIFACT, only whether an identical kernel is rebuilt — the cache key already pins board + kernel version + config digest + signing-key fingerprint, so a hit is by construction the kernel this build would have produced. No GUI checkbox for the same reason --no-shared-assets has none. See scripts/_kernel-cache-lib.sh
all --no-emerge-plan — build-phase ESCAPE HATCH (same class as --no-kernel-cache): skip the read-only --pretend plan-preview pass (scripts/_emerge-plan-lib.sh) that emits the resolved package list before each multi-package emerge so the Studio can show what WILL be installed up front. It cannot change the ARTIFACT — only whether one extra dependency resolution per planned section is spent on the preview — so it is deliberately not an ImageConfig field; an operator trading the up-front list for wall time types it on the command line. See docs/EMERGE-PLAN-PREVIEW.md
all --local-pass-file — driver-provided at DISPATCH (same channel as -w/-j): BuildDriver.run/iter_run stage the Login Password to a private 0600 file and swap the argv's --local-pass PASS for --local-pass-file PATH (build_driver._swap_local_pass), so the plaintext is never on the process list or in docker inspect. Not an ImageConfig field: the path exists only for that one run. The TUI (scripts/build-menu.sh) passes it the same way
all --luks-pass-file — driver-provided at DISPATCH, the same channel as --local-pass-file (#899): BuildDriver.run/iter_run stage the root-disk passphrase to a private 0600 file and swap the argv's --luks-pass PASS for --luks-pass-file PATH (build_driver._swap_luks_pass; under docker the file is mounted read-only), so the passphrase is never on the process list or in docker inspect. Not an ImageConfig field: the path exists only for that one run. The TUI (scripts/build-menu.sh) passes it the same way
all --domain-idp — per-domain IdP choice (#47/#509/#266). Emitted by ImageConfig._domain_idp_args from the Domains table (own-Casdoor rows, node roles of x86/rpi5/orangepi5/orangepi4-lts, the builders that bake a cluster tree); on the other six builders it stays the image-CLI spelling for a hand-run build. Pinned on all ten builders by tests/scripts/test-domain-idp-flag.sh
x86 --home-domain — the one domain home and building management is for (#1643). Emitted by ImageConfig._home_domain_args when exactly one domain's services page ticks home (node roles of x86/rpi5, the builders whose gate offers home); make and the menu reach it through the extra-flags escape hatch. Pinned by tests/scripts/test-home-domain.sh
rpi5 --home-domain — the one domain home and building management is for (#1643). Emitted by ImageConfig._home_domain_args when exactly one domain's services page ticks home (node roles of x86/rpi5, the builders whose gate offers home); make and the menu reach it through the extra-flags escape hatch. Pinned by tests/scripts/test-home-domain.sh
all --domain-favicon — each domain's tab icon (#1587). Emitted by ImageConfig._domain_favicon_args from cluster_favicon and the Domains table's favicon (node roles of x86/rpi5/orangepi5/orangepi4-lts, the builders that bake a cluster tree; the other six do not parse it). Pinned by tests/scripts/test-domain-favicon.sh
all --tor-domain — a Tor domain's onion key directory name (#582). Emitted by ImageConfig._tor_domain_args from the Domains table's Tor front door (mesh node images that run Tor, on x86/rpi5/jetson/orangepi5/orangepi4-lts, the builders that bake the Tor node agent; the other five do not parse it). Pinned by tests/scripts/test-tor-domains-bake.sh
all --tor-device — this device's own onion, registered to one domain (#1642 part c). CLI-first: parsed by the five builders that bake the Tor node agent (x86/rpi5/jetson/orangepi5/orangepi4-lts; the other five do not parse it) and baked into /etc/hugmesh/tor/device; not an ImageConfig field yet, Studio follow-up. Pinned by tests/scripts/test-tor-domains-bake.sh
all --page-editors — the page editors' GitHub repositories (#1609). Emitted by ImageConfig._page_editors_args from the page_editors setting (core/page_editors.py; node roles of x86/rpi5/orangepi5/orangepi4-lts, the builders that bake a cluster tree; the other six do not parse it). Pinned by tests/scripts/test-page-editors.sh
x86 --sso-issuer — greeter SSO IdP override (docs/DESKTOP-LOGIN-SSO.md), CLI-first: without it the builder derives https://id.<cluster domain>, which is what a Studio build gets; fielding an explicit issuer is a Studio follow-up, and an admin can set it on the device at runtime (sso-greeter configure --issuer). Pinned by tests/scripts/test-desktop-sso-bake.sh
rpi5 --no-sso — greeter SSO sign-in toggle (docs/DESKTOP-LOGIN-SSO.md), CLI-first on ARM: the Studio's sso field is x86-only in emission (FIELD_SCOPE sso=_X86), the builder's own default (ON for a mesh desktop, OFF for --standalone) is what a Studio build gets, and fielding it on ARM is a Studio follow-up. Pinned on every desktop builder by tests/scripts/test-desktop-sso-bake.sh
rpi5 --with-sso — greeter SSO sign-in toggle (docs/DESKTOP-LOGIN-SSO.md), CLI-first on ARM: the Studio's sso field is x86-only in emission (FIELD_SCOPE sso=_X86), the builder's own default (ON for a mesh desktop, OFF for --standalone) is what a Studio build gets, and fielding it on ARM is a Studio follow-up. Pinned on every desktop builder by tests/scripts/test-desktop-sso-bake.sh
rpi5 --sso-issuer — greeter SSO IdP override (docs/DESKTOP-LOGIN-SSO.md), CLI-first: without it the builder derives https://id.<cluster domain>, which is what a Studio build gets; fielding an explicit issuer is a Studio follow-up, and an admin can set it on the device at runtime (sso-greeter configure --issuer). Pinned by tests/scripts/test-desktop-sso-bake.sh
frite --no-sso — greeter SSO sign-in toggle (docs/DESKTOP-LOGIN-SSO.md), CLI-first on ARM: the Studio's sso field is x86-only in emission (FIELD_SCOPE sso=_X86), the builder's own default (ON for a mesh desktop, OFF for --standalone) is what a Studio build gets, and fielding it on ARM is a Studio follow-up. Pinned on every desktop builder by tests/scripts/test-desktop-sso-bake.sh
frite --with-sso — greeter SSO sign-in toggle (docs/DESKTOP-LOGIN-SSO.md), CLI-first on ARM: the Studio's sso field is x86-only in emission (FIELD_SCOPE sso=_X86), the builder's own default (ON for a mesh desktop, OFF for --standalone) is what a Studio build gets, and fielding it on ARM is a Studio follow-up. Pinned on every desktop builder by tests/scripts/test-desktop-sso-bake.sh
frite --sso-issuer — greeter SSO IdP override (docs/DESKTOP-LOGIN-SSO.md), CLI-first: without it the builder derives https://id.<cluster domain>, which is what a Studio build gets; fielding an explicit issuer is a Studio follow-up, and an admin can set it on the device at runtime (sso-greeter configure --issuer). Pinned by tests/scripts/test-desktop-sso-bake.sh
jetson --no-sso — greeter SSO sign-in toggle (docs/DESKTOP-LOGIN-SSO.md), CLI-first on ARM: the Studio's sso field is x86-only in emission (FIELD_SCOPE sso=_X86), the builder's own default (ON for a mesh desktop, OFF for --standalone) is what a Studio build gets, and fielding it on ARM is a Studio follow-up. Pinned on every desktop builder by tests/scripts/test-desktop-sso-bake.sh
jetson --with-sso — greeter SSO sign-in toggle (docs/DESKTOP-LOGIN-SSO.md), CLI-first on ARM: the Studio's sso field is x86-only in emission (FIELD_SCOPE sso=_X86), the builder's own default (ON for a mesh desktop, OFF for --standalone) is what a Studio build gets, and fielding it on ARM is a Studio follow-up. Pinned on every desktop builder by tests/scripts/test-desktop-sso-bake.sh
jetson --sso-issuer — greeter SSO IdP override (docs/DESKTOP-LOGIN-SSO.md), CLI-first: without it the builder derives https://id.<cluster domain>, which is what a Studio build gets; fielding an explicit issuer is a Studio follow-up, and an admin can set it on the device at runtime (sso-greeter configure --issuer). Pinned by tests/scripts/test-desktop-sso-bake.sh
orangepi5 --no-sso — greeter SSO sign-in toggle (docs/DESKTOP-LOGIN-SSO.md), CLI-first on ARM: the Studio's sso field is x86-only in emission (FIELD_SCOPE sso=_X86), the builder's own default (ON for a mesh desktop, OFF for --standalone) is what a Studio build gets, and fielding it on ARM is a Studio follow-up. Pinned on every desktop builder by tests/scripts/test-desktop-sso-bake.sh
orangepi5 --with-sso — greeter SSO sign-in toggle (docs/DESKTOP-LOGIN-SSO.md), CLI-first on ARM: the Studio's sso field is x86-only in emission (FIELD_SCOPE sso=_X86), the builder's own default (ON for a mesh desktop, OFF for --standalone) is what a Studio build gets, and fielding it on ARM is a Studio follow-up. Pinned on every desktop builder by tests/scripts/test-desktop-sso-bake.sh
orangepi5 --sso-issuer — greeter SSO IdP override (docs/DESKTOP-LOGIN-SSO.md), CLI-first: without it the builder derives https://id.<cluster domain>, which is what a Studio build gets; fielding an explicit issuer is a Studio follow-up, and an admin can set it on the device at runtime (sso-greeter configure --issuer). Pinned by tests/scripts/test-desktop-sso-bake.sh
orangepi4-lts --no-sso — greeter SSO sign-in toggle (docs/DESKTOP-LOGIN-SSO.md), CLI-first on ARM: the Studio's sso field is x86-only in emission (FIELD_SCOPE sso=_X86), the builder's own default (ON for a mesh desktop, OFF for --standalone) is what a Studio build gets, and fielding it on ARM is a Studio follow-up. Pinned on every desktop builder by tests/scripts/test-desktop-sso-bake.sh
orangepi4-lts --with-sso — greeter SSO sign-in toggle (docs/DESKTOP-LOGIN-SSO.md), CLI-first on ARM: the Studio's sso field is x86-only in emission (FIELD_SCOPE sso=_X86), the builder's own default (ON for a mesh desktop, OFF for --standalone) is what a Studio build gets, and fielding it on ARM is a Studio follow-up. Pinned on every desktop builder by tests/scripts/test-desktop-sso-bake.sh
orangepi4-lts --sso-issuer — greeter SSO IdP override (docs/DESKTOP-LOGIN-SSO.md), CLI-first: without it the builder derives https://id.<cluster domain>, which is what a Studio build gets; fielding an explicit issuer is a Studio follow-up, and an admin can set it on the device at runtime (sso-greeter configure --issuer). Pinned by tests/scripts/test-desktop-sso-bake.sh
rpi5 --with-tailscale — keep the tailnet client on a --standalone ARM desktop (docs/DESKTOP-LOGIN-SSO.md situation 2: on a tailnet, never mesh-associated), CLI-first: the Studio's tailscale field reaches ARM only as --skip-mesh when it is OFF (config.py: the arm builders had no --with-tailscale), so a Studio standalone ARM build keeps today's no-tailnet default; emitting it for a standalone ARM build with the field ON is a Studio follow-up. Pinned (executed --print-plan + plants) by tests/scripts/test-desktop-sso-bake.sh
frite --with-tailscale — keep the tailnet client on a --standalone ARM desktop (docs/DESKTOP-LOGIN-SSO.md situation 2: on a tailnet, never mesh-associated), CLI-first: the Studio's tailscale field reaches ARM only as --skip-mesh when it is OFF (config.py: the arm builders had no --with-tailscale), so a Studio standalone ARM build keeps today's no-tailnet default; emitting it for a standalone ARM build with the field ON is a Studio follow-up. Pinned (executed --print-plan + plants) by tests/scripts/test-desktop-sso-bake.sh
jetson --with-tailscale — keep the tailnet client on a --standalone ARM desktop (docs/DESKTOP-LOGIN-SSO.md situation 2: on a tailnet, never mesh-associated), CLI-first: the Studio's tailscale field reaches ARM only as --skip-mesh when it is OFF (config.py: the arm builders had no --with-tailscale), so a Studio standalone ARM build keeps today's no-tailnet default; emitting it for a standalone ARM build with the field ON is a Studio follow-up. Pinned (executed --print-plan + plants) by tests/scripts/test-desktop-sso-bake.sh
orangepi5 --with-tailscale — keep the tailnet client on a --standalone ARM desktop (docs/DESKTOP-LOGIN-SSO.md situation 2: on a tailnet, never mesh-associated), CLI-first: the Studio's tailscale field reaches ARM only as --skip-mesh when it is OFF (config.py: the arm builders had no --with-tailscale), so a Studio standalone ARM build keeps today's no-tailnet default; emitting it for a standalone ARM build with the field ON is a Studio follow-up. Pinned (executed --print-plan + plants) by tests/scripts/test-desktop-sso-bake.sh
orangepi4-lts --with-tailscale — keep the tailnet client on a --standalone ARM desktop (docs/DESKTOP-LOGIN-SSO.md situation 2: on a tailnet, never mesh-associated), CLI-first: the Studio's tailscale field reaches ARM only as --skip-mesh when it is OFF (config.py: the arm builders had no --with-tailscale), so a Studio standalone ARM build keeps today's no-tailnet default; emitting it for a standalone ARM build with the field ON is a Studio follow-up. Pinned (executed --print-plan + plants) by tests/scripts/test-desktop-sso-bake.sh
frite --mesh-control-transport — parsed only to REFUSE a Tor transport (this builder cannot bake Tor; lan is its only value); the Studio field is x86+rpi5 by design (docs/MESH-CONTROL-OVER-TOR.md)
jetson --mesh-control-transport — parsed only to REFUSE a Tor transport (this builder cannot bake Tor; lan is its only value); the Studio field is x86+rpi5 by design (docs/MESH-CONTROL-OVER-TOR.md)
orangepi5 --mesh-control-transport — parsed only to REFUSE a Tor transport (this builder cannot bake Tor; lan is its only value); the Studio field is x86+rpi5 by design (docs/MESH-CONTROL-OVER-TOR.md)
orangepizero2 --mesh-control-transport — parsed only to REFUSE a Tor transport (this builder cannot bake Tor; lan is its only value); the Studio field is x86+rpi5 by design (docs/MESH-CONTROL-OVER-TOR.md)
orangepizero2w --mesh-control-transport — parsed only to REFUSE a Tor transport (this builder cannot bake Tor; lan is its only value); the Studio field is x86+rpi5 by design (docs/MESH-CONTROL-OVER-TOR.md)
orangepizero3 --mesh-control-transport — parsed only to REFUSE a Tor transport (this builder cannot bake Tor; lan is its only value); the Studio field is x86+rpi5 by design (docs/MESH-CONTROL-OVER-TOR.md)
orangepi3-lts --mesh-control-transport — parsed only to REFUSE a Tor transport (this builder cannot bake Tor; lan is its only value); the Studio field is x86+rpi5 by design (docs/MESH-CONTROL-OVER-TOR.md)
orangepi4-lts --mesh-control-transport — parsed only to REFUSE a Tor transport (this builder cannot bake Tor; lan is its only value); the Studio field is x86+rpi5 by design (docs/MESH-CONTROL-OVER-TOR.md)
EOF

allow_reason() { # platform flag -> print reason, rc 0 if allowlisted
    local line
    line="$(grep -m1 -E "^($1|all) $2 — " "${ALLOWLIST}")" || return 1
    printf '%s' "${line#* $2 — }"
}

# ── FIELDED: the Studio's real per-platform emission vocabulary ─────────────────
# One "<platform> <flag>" line per emittable flag. The sample battery is driven
# by PLATFORM_FIELD_SUPPORT and asserted complete, so a new config.py field
# without a sample here is a loud failure, not a silent coverage hole.
gui_vocab() {
    (cd studio && "${PYTHON}" - <<'PYEOF'
import sys
from hugmesh_studio.core.config import (
    BUILDER_SCRIPTS, PLATFORM_FIELD_SUPPORT, ImageConfig, Domain)

BASELINES = {
    "x86": dict(mode="cloud", role="desktop", platform="x86"),
    "rpi5": dict(mode="mesh", role="be", platform="rpi5"),
    "frite": dict(mode="cloud", role="frite", platform="frite"),
    "jetson": dict(mode="mesh", role="edge_ai", platform="jetson"),
    "orangepi5": dict(mode="cloud", role="orangepi5", platform="orangepi5"),
    "orangepizero2": dict(mode="cloud", role="orangepizero2", platform="orangepizero2"),
    "orangepizero2w": dict(mode="cloud", role="orangepizero2w", platform="orangepizero2w"),
    "orangepizero3": dict(mode="cloud", role="orangepizero3", platform="orangepizero3"),
    "orangepi3-lts": dict(mode="cloud", role="orangepi3-lts", platform="orangepi3-lts"),
    "orangepi4-lts": dict(mode="cloud", role="orangepi4-lts", platform="orangepi4-lts"),
}

DESKTOP_SAMPLE = {
    "sessions": ["i3", "sway"], "default_session": "openbox", "video_cards": ["intel"],
    "extra_users": [{"name": "ann", "admin": True}],
    "apps": [{"id": "firefox", "label": "Firefox", "delivery": "flatpak",
              "flatpak": "org.mozilla.firefox", "remote": "flathub"}],
    "flatpak_remotes": {"mine": "https://example.org/mine.flatpakrepo"},
    "python_extra_targets": ["python3_13"], "python_single_target": "python3_13",
    "use_lines": ["media-libs/mesa vulkan"], "keyword_lines": ["gui-wm/labwc"],
}

# field -> LIST of override dicts (tri-states get an on AND an off variant so
# both case arms of a --with-x/--no-x pair count as fielded).
SAMPLES = {
    "brand": [{"brand": "acme"}], "brand_title": [{"brand_title": "Acme Co"}],
    "org": [{"org": "Acme-Org"}], "brand_profile": [{"brand_profile": "/tmp/brand.conf"}],
    "hostname": [{"hostname": "myhost"}], "timezone": [{"timezone": "America/New_York"}],
    "user": [{"user": "bob"}],
    "cluster_domain": [{"cluster_domain": "acme.example"}],
    # superdomain emits ONLY in mesh mode (WS-SUPER-B), and the x86/frite/opi5/opz2
    # baselines are cloud — so force mesh here to field the flag on every builder, the
    # same baseline-override trick `unaffiliated` uses.
    "superdomain": [{"mode": "mesh", "superdomain": "acme.internal"}],
    "games_domain": [{"games_domain": "games.acme.example"}],
    "release_state": [{"release_state": "public"}],
    "person_role": [{"person_role": "admin"}],
    "domains": [{"domains": [Domain(name="probe.example")]}],
    "local_user": [{"local_user": "alice"}], "local_pass": [{"local_pass": "pw"}],
    "local_admin": [{"local_pass": "pw", "local_admin": True}],
    "user_password": [{"user_password": "pw"}], "root_password": [{"root_password": "pw"}],
    "standalone": [{"standalone": True}], "capable": [{"capable": True}],
    "unaffiliated": [{"mode": "standalone", "role": "standalone-thin", "unaffiliated": True}],
    # MODE-AWARE tri-states: the cloud/mesh baselines resolve never-set "" to ON,
    # so the explicit-False (GUI unchecked-box) variant is what fields the
    # --no-tailscale/--no-sso (x86) and --skip-mesh (ARM) case arms.
    "tailscale": [{"tailscale": True}, {"tailscale": False}],
    "sso": [{"sso": True}, {"sso": False}],
    "headscale_version": [{"headscale_version": "0.23"}],
    "tailscale_version": [{"tailscale_version": "1.60"}],
    "skip_tailscale": [{"skip_tailscale": True}],
    "headscale_public_derp": [{"headscale_public_derp": True}],
    # mesh only, like superdomain: a value left from a mesh walk never reaches a
    # cloud or standalone image.
    "mesh_control_transport": [{"mode": "mesh", "mesh_control_transport": "lan+onion"}],
    "gpu_driver": [{"gpu_driver": "nvidia"}], "nvidia_cuda": [{"nvidia_cuda": True}],
    "kernel_builtin": [{"kernel_builtin": True}],
    "disable_wifi": [{"disable_wifi": True}],
    "enable_wifi": [{"enable_wifi": True}], "enable_bluetooth": [{"enable_bluetooth": True}],
    "theme": [{"theme": "dark"}], "branding_dir": [{"branding_dir": "/tmp/b"}],
    "wallpaper": [{"wallpaper": "/tmp/w.png"}],
    "grub_background": [{"grub_background": "/tmp/g.png"}],
    "grub_theme": [{"grub_theme": "/tmp/gt"}],
    "login_background": [{"login_background": "/tmp/l.png"}],
    "brand_logo": [{"brand_logo": "/tmp/logo.png"}],
    "accent_color": [{"accent_color": "#123456"}],
    "color_scheme": [{"color_scheme": "dark"}], "brand_locked": [{"brand_locked": True}],
    "egress_vpn": [{"egress_vpn": "/tmp/e.ovpn"}],
    "egress_vpn_locked": [{"egress_vpn": "/tmp/e.ovpn", "egress_vpn_locked": True}],
    "proxy_stack": [{"proxy_stack": "on"}, {"proxy_stack": "off"}],
    "snort": [{"snort": False}],
    "linux_firmware": [{"linux_firmware": False}], "extra_drivers": [{"extra_drivers": "bt-uart,camera-mipi"}],
    "aide": [{"aide": "on"}, {"aide": "off"}],
    "root_login": [{"root_login": "yes"}],
    "edge_ai_service": [{"edge_ai_service": "on"}, {"edge_ai_service": "off"}],
    "edge_ai_runtime": [{"edge_ai_service": "on", "edge_ai_runtime": "vllm"}],
    "edge_ai_models": [{"edge_ai_service": "on", "edge_ai_models": "llama3"}],
    "edge_ai_model_default": [{"edge_ai_service": "on", "edge_ai_model_default": "llama3"}],
    "edge_ai_analysis": [{"edge_ai_analysis": True}],
    # edge_ai_tts is CPU-only + self-contained (NO edge_ai_service dependency, unlike the
    # edge_ai_runtime/models fields above) — a plain on/off tri-state like character_studio.
    "edge_ai_tts": [{"edge_ai_tts": "on"}, {"edge_ai_tts": "off"}],
    "tor_onion_service": [{"tor_onion_service": "on"}, {"tor_onion_service": "off"}],
    # sunshine (thin-desktop stream host, §8b): plain on/off tri-state; the builder
    # warn-drops it on inapplicable roles, so the sample needs no client role.
    "sunshine": [{"sunshine": "on"}, {"sunshine": "off"}],
    "character_studio": [{"character_studio": "on"}, {"character_studio": "off"}],
    # character-forge (3D maker multi-app slug) — same plain on/off tri-state shape.
    # character_forge (3D maker multi-app slug): same tri-state shape as
    # character_studio. Sample was MISSING when the field landed via the main
    # merge — the vocabulary assert below is exactly what caught it.
    "character_forge": [{"character_forge": "on"}, {"character_forge": "off"}],
    # idp (I6): the external-OIDC combo fields the --idp/--idp-issuer/--idp-client-id
    # [--idp-jwks] flags. casdoor (the default) emits nothing by design, so the sample
    # must pick an external provider + its required issuer/client-id (mirrors
    # test_cli_args._FIELD_PROBE). Scoped _X86_RPI5, so checked on x86/rpi5 only.
    "idp": [{"idp": "oidc", "idp_issuer": "https://idp.example", "idp_client_id": "probe-client"}],
    "idp_issuer": [{"idp": "oidc", "idp_issuer": "https://idp.example", "idp_client_id": "probe-client"}],
    "idp_client_id": [{"idp": "oidc", "idp_issuer": "https://idp.example", "idp_client_id": "probe-client"}],
    "idp_jwks": [{"idp": "oidc", "idp_issuer": "https://idp.example", "idp_client_id": "probe-client",
                  "idp_jwks": "https://idp.example/keys"}],
    # mesh secrets store (#224): the empty address emits nothing by design, so every
    # sample supplies one; the two paths ride it (x86 + rpi5 node builders only).
    "vault_addr": [{"vault_addr": "https://vault.example:8200"}],
    # the EXTERNAL address (#335) is a multi-key entry riding the internal one, which
    # it needs (nothing is emitted without it) and must DIFFER from (vault_field_error).
    "vault_external_addr": [{"vault_addr": "https://vault.example:8200",
                             "vault_external_addr": "https://vault.example.net:8200"}],
    # vault_kv_mount / vault_base_path had entries here until 2026-09-16. Both fields
    # were removed from ImageConfig by #285 (decision 22 on #347), so the rows were
    # dead: SAMPLES is only consulted for keys present in PLATFORM_FIELD_SUPPORT, and
    # had one ever been reached, ImageConfig(**kwargs) would raise TypeError, which
    # the driver catches only for ValueError — a crash, not a skip.
    "optional_services": [{"optional_services": ["akkoma"]},
                          {"optional_services": ["none"]}, {"optional_services": ["all"]}],
    "exclude_services": [{"exclude_services": ["games"]}],
    # the anubis tri-state (#384) has no flag of its own: it rides --optional-services
    # as the slug / the `-anubis` token, so both arms are fielded here.
    "anubis": [{"anubis": "off"}, {"anubis": "on"}],
    "enable_games": [{"enable_games": True}],
    # managed backing services (I8/M2): a tier-1/2 id=endpoint fields --managed-service on
    # the two node builders (x86 + rpi5) — the field now FIELDS the flag the allowlist used
    # to hold open. The EMPTY default emits nothing (byte-identity). Mirrors _FIELD_PROBE.
    "managed_services": [{"managed_services": {"kafka": "msk-broker:9098"}}],
    "desktop": [{"desktop": "thin"}], "steam": [{"steam": "native"}],
    "media_data": [{"media_data": "on"}, {"media_data": "off"}],
    "media_label": [{"media_label": "DATA"}], "no_vaults": [{"no_vaults": True}],
    "encrypt_root": [{"encrypt_root": True}], "luks_pass": [{"luks_pass": "pw"}],
    "unlock_keyfile": [{"unlock_keyfile": "boot"}],
    "unlock_yubikey": [{"unlock_yubikey": "login"}],
    "secure_boot": [{"secure_boot": "on"}, {"secure_boot": "off"}],
    "keys_usb": [{"keys_usb": "/tmp/keys"}],
    "secureboot_key": [{"secureboot_key": "/tmp/k.pem"}],
    "secureboot_cert": [{"secureboot_cert": "/tmp/c.pem"}],
    "home_mode": [{"home_mode": "adopt", "home_device": "LABEL=HOME"}],
    "home_device": [{"home_device": "LABEL=HOME"}],
    "home_backup": [{"home_backup": "auto"}], "home_encrypted": [{"home_encrypted": True}],
    "home_seed_code": [{"home_seed_code": "repos"}],
    "home_seed_code_from": [{"home_seed_code_from": "/tmp/seed"}],
    "include_home_archive": [{"include_home_archive": "/tmp/home.tar"}],
    "seed_packages_from": [{"seed_packages_from": "/tmp/pkgs"}],
    "installer_ui": [{"installer_ui": "cli"}],
    # `cached` needs BOTH arms explicitly since ask 13 flipped its default to True
    # (ImageConfig.cached). It is a --cached/--uncached PAIR like the tri-states below,
    # but it used to get its off arm for free from the dataclass default: the baseline
    # config emitted --uncached and the single {"cached": True} sample covered --cached.
    # With the default on, nothing in the battery produced --uncached any more and the
    # FORWARD check failed the x86 builder for a parsed-but-unfielded flag. Both arms are
    # named now, so this cannot depend on which way the default happens to point.
    "cached": [{"cached": True}, {"cached": False}],
    "live_toram": [{"live_toram": False}],
    # bundle_source became a tri-state in #521 ('' = Default). The Default resolves OFF
    # on the x86 client baseline, so {"bundle_source": False} emits the same
    # --no-bundle-source the baseline already carries and nothing produced
    # --bundle-source: the FORWARD check failed x86 for a parsed-but-unfielded flag.
    # Both arms are named now, like `cached` above.
    "bundle_source": [{"bundle_source": True}, {"bundle_source": False}],
    "build_img": [{"build_img": "on"}, {"build_img": "off"}],
    "live_iso": [{"live_iso": "on"}, {"live_iso": "off"}],
    "installer_iso": [{"installer_iso": True}],
    "build_tar": [{"build_tar": "on"}, {"build_tar": "off"}],
    "skip_iso": [{"skip_iso": True}], "build_iso": [{"build_iso": True}],
    "sd_only": [{"sd_only": True}], "image_only": [{"image_only": True}],
    "grow": [{"grow": "fill"}], "img_size": [{"img_size": 4096}],
    "compress": [{"compress": True}], "resume": [{"resume": True}],
    # compress_level (#233) emits NOTHING at its default 9 (the level every builder
    # hardcoded before the flag existed), so the sample must be OFF-default to field
    # the --compress-level arm at all; it rides inside `if self.compress`, so pin that too.
    "compress_level": [{"compress": True, "compress_level": 6}],
    "cpu": [{"cpu": "cortex-a53"}], "defconfig": [{"defconfig": "foo_defconfig"}],
    "dtb": [{"dtb": "foo.dtb"}], "dtb_prefix": [{"dtb_prefix": "bcm2712"}],
    "kernel_img": [{"kernel_img": "Image"}], "pcie_gen3": [{"pcie_gen3": True}],
    "kernel_flavor": [{"kernel_flavor": "l4t"}],
    "uboot_url": [{"uboot_url": "http://x/u.bin"}],
    "uboot_defconfig": [{"uboot_defconfig": "foo_defconfig"}],
    "skip_uboot": [{"skip_uboot": True}],
    "skip_kernel": [{"skip_kernel": True}], "skip_clean": [{"skip_clean": True}],
    "distdir": [{"distdir": "/tmp/dist"}], "build_subdir": [{"build_subdir": "sub"}],
    "seed_url": [{"seed_url": "http://s/x"}], "version": [{"version": "1.2.3"}],
    "release_tag": [{"release_tag": "rc1"}],
    "extra_packages": [{"extra_packages": "app-editors/vim"}],
    "packages_add": [{"packages_add": "app-editors/vim"}],
    "packages_drop": [{"packages_drop": "app-editors/vim"}],
    # the Desktop step: every flag it can emit, on a DESKTOP role of each board (the
    # shared rpi5/jetson baselines are node roles, where it emits nothing by design)
    "desktop_spec": [{"desktop_spec": DESKTOP_SAMPLE},
                     {"role": "rpi5-desktop", "desktop_spec": DESKTOP_SAMPLE},
                     {"role": "jetson-desktop", "desktop_spec": DESKTOP_SAMPLE}],
}

# structural axes (role/env/board/flavor/desktop) are deliberately absent from
# PLATFORM_FIELD_SUPPORT (RolePage/BuildPage concerns, not gateable options) but
# still part of the emission vocabulary — probe the non-default board axes the
# baselines leave unset (frite/opi5/opz2 emit --board/--flavor unconditionally).
STRUCTURAL = {
    # ram_gb (--ram-gb) is the board-RAM axis of a Pi / Orange Pi cluster NODE role:
    # it is emitted only for a node role with a stated RAM, so probe it on omnibus
    # (where it is required) and on the Orange Pi 4 LTS's one node role.
    "rpi5": [{"board": "rpi4"}, {"role": "omnibus", "ram_gb": "8"}],
    "jetson": [{"board": "orin-nano"}],
    "orangepi5": [{"mode": "mesh", "role": "omnibus", "ram_gb": "8"}],
    "orangepi4-lts": [{"mode": "mesh", "role": "frontend", "ram_gb": "4"}],
}

# The node baseline of each board whose cluster-choice flags exist for a NODE role only.
NODE_BASELINES = {
    "orangepi5": {"mode": "mesh", "role": "pki", "ram_gb": "8"},
    "orangepi4-lts": {"mode": "mesh", "role": "frontend", "ram_gb": "4"},
}

missing = set(PLATFORM_FIELD_SUPPORT) - set(SAMPLES)
if missing:
    print(f"FLAGCOV-VOCAB-ERROR: capability-table field(s) with no sample here: "
          f"{sorted(missing)} — add a sample so coverage cannot rot", file=sys.stderr)
    sys.exit(2)

for platform in BUILDER_SCRIPTS:
    base = BASELINES[platform]
    vocab = set()
    batteries = [dict(base)]
    batteries += [{**base, **ov} for ov in STRUCTURAL.get(platform, [])]
    for field, plats in PLATFORM_FIELD_SUPPORT.items():
        if platform not in plats:
            continue
        for ov in SAMPLES[field]:
            batteries.append({**base, **ov})
            # The Orange Pi node boards emit the cluster choices for a NODE role only,
            # so every sample is ALSO probed on that board's node baseline.
            if platform in NODE_BASELINES:
                batteries.append({**base, **NODE_BASELINES[platform], **ov})
    for kwargs in batteries:
        try:
            args = ImageConfig(**kwargs).to_cli_args()
        except ValueError:
            continue   # a rejected combination never reaches the builder
        # A VALUE that starts with "-" is not a flag: `--optional-services -anubis` (#384)
        # is the builders' deselect token riding the allow-list, and counting it as a
        # flag made every x86/rpi5 build look like it emitted an unparsed `-anubis`.
        vocab.update(a for i, a in enumerate(args)
                     if a.startswith("-")
                     and not (i and args[i - 1] == "--optional-services"))
    for flag in sorted(vocab):
        print(f"{platform} {flag}")
PYEOF
    )
}

# ── PARSED: the builder's arg-parser case-arm tokens, one arm per line ──────────
# Bounded to the parser region (`while … $# …` up to its `done`) so unrelated
# case statements never leak in. Alternatives stay together on the line
# ("--cluster-domain|--domain"), so an arm counts as covered when ANY
# alternative is fielded.
parser_arms() { # builder-file
    awk '/^while \[\[? *"?\$#"? /{p=1} p{print} p&&/^done/{exit}' "$1" \
        | grep -oE '^[[:space:]]*-{1,2}[A-Za-z0-9|_-]+\)' \
        | sed 's/^[[:space:]]*//; s/)$//' \
        | grep -vx -- '--'   # the POSIX end-of-options marker is not a flag
}

check_builder() { # platform builder-file
    local platform="$1" builder="$2"
    local arms arm alt covered reason unfielded="" nparsed=0 nfielded=0 nallowed=0
    local vocab="${TMP_DIR}/vocab-${platform}.txt"
    grep "^${platform} " "${TMP_DIR}/gui-vocab.txt" | cut -d' ' -f2 >"${vocab}"
    if [ ! -s "${vocab}" ]; then
        echo "FLAGCOV FAIL ${builder} forward — no GUI vocabulary extracted for '${platform}'"
        echo "FLAGCOV FAIL ${builder} reverse — no GUI vocabulary extracted for '${platform}'"
        FAILS=$((FAILS+2)); return
    fi
    arms="$(parser_arms "${builder}")"
    if [ -z "${arms}" ]; then
        echo "FLAGCOV FAIL ${builder} forward — could not extract the arg-parser case arms (parser region drifted; update parser_arms)"
        echo "FLAGCOV FAIL ${builder} reverse — could not extract the arg-parser case arms"
        FAILS=$((FAILS+2)); return
    fi

    # FORWARD: every parsed arm fielded / driver-provided / allowlisted
    while IFS= read -r arm; do
        nparsed=$((nparsed+1))
        covered=false
        for alt in ${arm//|/ }; do
            # -w/-j are BuildDriver-provided on every platform (command assembly)
            [ "${alt}" = "-w" ] || [ "${alt}" = "-j" ] && { covered=true; break; }
            grep -qxF -- "${alt}" "${vocab}" && { covered=true; break; }
        done
        if ${covered}; then
            nfielded=$((nfielded+1)); continue
        fi
        reason=""
        for alt in ${arm//|/ }; do
            reason="$(allow_reason "${platform}" "${alt}")" && break
        done
        if [ -n "${reason}" ]; then
            nallowed=$((nallowed+1))
        else
            unfielded+=" ${arm}"
        fi
    done <<<"${arms}"
    if [ -n "${unfielded}" ]; then
        echo "FLAGCOV FAIL ${builder} forward — parsed but UNFIELDED (add a field, grey it, or allowlist with a reason):${unfielded}"
        FAILS=$((FAILS+1))
    else
        echo "FLAGCOV PASS ${builder} forward (${nparsed} arms: ${nfielded} fielded, ${nallowed} allowlisted)"
    fi

    # REVERSE: every GUI-emitted flag parsed by this builder (any arm alternative)
    local unparsed="" flag nvocab=0
    local flat="${TMP_DIR}/arms-flat-${platform}.txt"
    printf '%s\n' "${arms}" | tr '|' '\n' >"${flat}"
    while IFS= read -r flag; do
        nvocab=$((nvocab+1))
        grep -qxF -- "${flag}" "${flat}" || unparsed+=" ${flag}"
    done <"${vocab}"
    if [ -n "${unparsed}" ]; then
        echo "FLAGCOV FAIL ${builder} reverse — Studio emits flags this builder does NOT parse (every GUI build would exit 'Unknown option'):${unparsed}"
        FAILS=$((FAILS+1))
    else
        echo "FLAGCOV PASS ${builder} reverse (${nvocab} emitted flags all parsed)"
    fi
}

gui_vocab >"${TMP_DIR}/gui-vocab.txt" || {
    echo "FLAGCOV FAIL vocabulary — studio emission dump failed (see stderr)"; exit 1; }

check_builder x86           build-x86-host-stage4.sh
check_builder rpi5          build-rpi5-stage4.sh
check_builder frite         build-frite-stage4.sh
check_builder jetson        build-jetson-stage4.sh
check_builder orangepi5     build-orangepi5-stage4.sh
check_builder orangepizero2 build-orangepi-zero2-stage4.sh
check_builder orangepizero2w build-orangepi-zero2w-stage4.sh
check_builder orangepizero3 build-orangepi-zero3-stage4.sh
check_builder orangepi3-lts build-orangepi3-lts-stage4.sh
check_builder orangepi4-lts build-orangepi4-lts-stage4.sh

# ── packages-delta coverage (WS-BUILDER atomic flip) ────────────────────────────
# --packages-add / --packages-drop are the two flags that landed on ALL SIX
# builders in one train. Assert, per builder per flag (2 x 6 = 12 explicit
# checks), that the flag is BOTH parsed by that builder (its arg-parser case arms,
# extracted above into arms-flat-<platform>.txt) AND fielded by the Studio for
# that platform (its emission vocab, gui-vocab.txt / vocab-<platform>.txt). This
# is the round-trip guarantee for the ONE flag-pair that moves the gate numbers,
# reported as its own countable bucket so a regression names the exact cell.
check_packages_delta() { # platform builder
    local platform="$1" builder="$2" flag
    local flat="${TMP_DIR}/arms-flat-${platform}.txt" vocab="${TMP_DIR}/vocab-${platform}.txt"
    for flag in --packages-add --packages-drop; do
        local parsed=false fielded=false
        grep -qxF -- "${flag}" "${flat}"  && parsed=true
        grep -qxF -- "${flag}" "${vocab}" && fielded=true
        if ${parsed} && ${fielded}; then
            echo "FLAGCOV PASS ${builder} ${flag} (parsed + fielded)"
        else
            echo "FLAGCOV FAIL ${builder} ${flag} — parsed=${parsed} fielded=${fielded} (WS-BUILDER flip incomplete on this builder)"
            FAILS=$((FAILS+1))
        fi
    done
}

check_packages_delta x86           build-x86-host-stage4.sh
check_packages_delta rpi5          build-rpi5-stage4.sh
check_packages_delta frite         build-frite-stage4.sh
check_packages_delta jetson        build-jetson-stage4.sh
check_packages_delta orangepi5     build-orangepi5-stage4.sh
check_packages_delta orangepizero2 build-orangepi-zero2-stage4.sh
check_packages_delta orangepizero2w build-orangepi-zero2w-stage4.sh
check_packages_delta orangepizero3 build-orangepi-zero3-stage4.sh
check_packages_delta orangepi3-lts build-orangepi3-lts-stage4.sh
check_packages_delta orangepi4-lts build-orangepi4-lts-stage4.sh

# ── superdomain coverage (WS-SUPER-B) ───────────────────────────────────────────
# --superdomain is the ONE flag that landed on ALL SIX builders in the WS-SUPER-B
# train. Assert per builder (1 x 6 = 6 explicit checks) that it is BOTH parsed by
# that builder AND fielded by the Studio for that platform (its mesh emission vocab).
# Its own countable bucket so a regression names the exact cell — mirrors
# check_packages_delta.
check_superdomain() { # platform builder
    local platform="$1" builder="$2"
    local flat="${TMP_DIR}/arms-flat-${platform}.txt" vocab="${TMP_DIR}/vocab-${platform}.txt"
    local parsed=false fielded=false
    grep -qxF -- --superdomain "${flat}"  && parsed=true
    grep -qxF -- --superdomain "${vocab}" && fielded=true
    if ${parsed} && ${fielded}; then
        echo "FLAGCOV PASS ${builder} --superdomain (parsed + fielded)"
    else
        echo "FLAGCOV FAIL ${builder} --superdomain — parsed=${parsed} fielded=${fielded} (WS-SUPER-B flip incomplete on this builder)"
        FAILS=$((FAILS+1))
    fi
}

check_superdomain x86           build-x86-host-stage4.sh
check_superdomain rpi5          build-rpi5-stage4.sh
check_superdomain frite         build-frite-stage4.sh
check_superdomain jetson        build-jetson-stage4.sh
check_superdomain orangepi5     build-orangepi5-stage4.sh
check_superdomain orangepizero2 build-orangepi-zero2-stage4.sh
check_superdomain orangepizero2w build-orangepi-zero2w-stage4.sh
check_superdomain orangepizero3 build-orangepi-zero3-stage4.sh
check_superdomain orangepi3-lts build-orangepi3-lts-stage4.sh
check_superdomain orangepi4-lts build-orangepi4-lts-stage4.sh

[ "${FAILS}" -eq 0 ]
