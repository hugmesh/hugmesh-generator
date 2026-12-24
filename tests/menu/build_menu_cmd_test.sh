#!/usr/bin/env bash
# build_menu_cmd_test.sh — unit checks for scripts/build-menu.sh build_make_cmd().
#
# Sources the menu script (its execute-guard keeps it non-interactive when
# sourced), sets representative OPT_* option permutations and asserts the
# composed `make` argument list (RUN_MAKE). Needs NO TTY, NO whiptail and runs
# in seconds — safe for CI.
#
#   bash tests/menu/build_menu_cmd_test.sh
set -u

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${TEST_DIR}/../.." && pwd)"

# Isolate the menu's persistent state so the tester's REAL saved menu.conf never
# leaks into (or gets clobbered by) the assertions.
SNAP_MENU_STATE="$(mktemp -d)"; export SNAP_MENU_STATE
trap 'rm -rf "${SNAP_MENU_STATE}"' EXIT
# _stage_login_pass writes under ${REPO_DIR}/.hugmesh-secrets (a $(...) caller can
# make a dir the parent never learns about), so the run removes every login.* dir it
# did not find there — explicitly at the end, because a sourced screen re-traps EXIT.
_SECRETS_PREEXISTED=no; [ -d "${REPO_DIR}/.hugmesh-secrets" ] && _SECRETS_PREEXISTED=yes
_SECRETS_BEFORE="$(ls -1d "${REPO_DIR}"/.hugmesh-secrets/login.* 2>/dev/null || true)"
export NO_TUI=1

# shellcheck disable=SC1091
source "${REPO_DIR}/scripts/build-menu.sh"

PASS=0; FAIL=0
_ok()   { PASS=$((PASS+1)); }
_bad()  { FAIL=$((FAIL+1)); printf 'FAIL %s\n  make args: %s\n' "$1" "${RUN_MAKE[*]}" >&2; }

# assert_has NAME SUBSTR — some RUN_MAKE element must CONTAIN SUBSTR
assert_has() {
    local e
    for e in "${RUN_MAKE[@]}"; do case "${e}" in *"$2"*) _ok; return 0 ;; esac; done
    _bad "$1: missing '$2'"
}
# assert_not NAME SUBSTR — NO RUN_MAKE element may contain SUBSTR
assert_not() {
    local e
    for e in "${RUN_MAKE[@]}"; do case "${e}" in *"$2"*) _bad "$1: unexpected '$2'"; return 1 ;; esac; done
    _ok
}
# assert_one_flags NAME — at most ONE STANDALONE_FLAGS= element per invocation
assert_one_flags() {
    local n=0 e
    for e in "${RUN_MAKE[@]}"; do case "${e}" in STANDALONE_FLAGS=*) n=$((n+1)) ;; esac; done
    [ "${n}" -le 1 ] && _ok || _bad "$1: ${n} STANDALONE_FLAGS elements (want <=1)"
}
# assert_pass_file NAME SECRET — the login password rides --local-pass-file: RUN_MAKE
# carries a checkout-relative 0600 file holding exactly SECRET, and never SECRET itself.
assert_pass_file() {
    local e rel=""
    for e in "${RUN_MAKE[@]}"; do
        case "${e}" in *"$2"*) _bad "$1: the password itself is on the make argv"; return 1 ;; esac
        case "${e}" in *"--local-pass-file .hugmesh-secrets/"*)
            rel="${e#*--local-pass-file }"; rel="${rel%% *}" ;; esac
    done
    [ -n "${rel}" ] || { _bad "$1: no --local-pass-file .hugmesh-secrets/… on the make argv"; return 1; }
    [ "$(cat "${REPO_DIR}/${rel}" 2>/dev/null)" = "$2" ] || { _bad "$1: ${rel} does not hold the password"; return 1; }
    [ "$(stat -c %a "${REPO_DIR}/${rel}")" = 600 ] && [ "$(stat -c %a "$(dirname "${REPO_DIR}/${rel}")")" = 700 ] \
        && _ok || _bad "$1: ${rel} (or its dir) is not private"
}
# assert_luks_file NAME SECRET — the unattended LUKS passphrase rides --luks-pass-file
# the same way (#899): a checkout-relative 0600 file holding exactly SECRET, in the
# login password's private dir, and never SECRET itself or a bare --luks-pass.
assert_luks_file() {
    local e rel=""
    for e in "${RUN_MAKE[@]}"; do
        case "${e}" in *"$2"*) _bad "$1: the passphrase itself is on the make argv"; return 1 ;; esac
        case "${e}" in *"--luks-pass "*) _bad "$1: a bare --luks-pass is on the make argv"; return 1 ;; esac
        case "${e}" in *"--luks-pass-file .hugmesh-secrets/"*)
            rel="${e#*--luks-pass-file }"; rel="${rel%% *}" ;; esac
    done
    [ -n "${rel}" ] || { _bad "$1: no --luks-pass-file .hugmesh-secrets/… on the make argv"; return 1; }
    [ "$(cat "${REPO_DIR}/${rel}" 2>/dev/null)" = "$2" ] || { _bad "$1: ${rel} does not hold the passphrase"; return 1; }
    [ "$(dirname "${REPO_DIR}/${rel}")" = "${LOGIN_PASS_DIR}" ] \
        || { _bad "$1: ${rel} is not in the build's private secrets dir (removed when it ends)"; return 1; }
    [ "$(stat -c %a "${REPO_DIR}/${rel}")" = 600 ] && [ "$(stat -c %a "$(dirname "${REPO_DIR}/${rel}")")" = 700 ] \
        && _ok || _bad "$1: ${rel} (or its dir) is not private"
}
# assert_eq NAME GOT WANT
assert_eq() { [ "$2" = "$3" ] && _ok || { FAIL=$((FAIL+1)); printf 'FAIL %s: got %q want %q\n' "$1" "$2" "$3" >&2; }; }

# Reset every option build_make_cmd reads to a known baseline (the script's own
# defaults) so each case only states its deltas.
reset_opts() {
    OPT_WORK_DIR=/tmp/menu-test-out OPT_JOBS=4 OPT_ENV=test OPT_PATH=docker
    OPT_BRAND="" OPT_DOMAIN="" OPT_RESUME=no OPT_OMNIBUS=no OPT_PENTEST=no
    OPT_FRITE_FLEET=no OPT_JETSON_FLEET=no
    OPT_IMGFLAGS="" OPT_X86_EDGE_AI=no OPT_EDGE_AI_RUNTIME=ollama
    OPT_EDGE_AI_MODELS="" OPT_EDGE_AI_MODEL_DEFAULT="" OPT_X86_EDGE_AI_ANALYSIS=no OPT_X86_ASSISTANT=no
    OPT_EDGE_AI_TTS=no
    OPT_TOR_ONION=no OPT_CHARACTER_STUDIO=no OPT_CHARACTER_FORGE=no OPT_SERVICES="" OPT_INSTALLER_UI=""
    OPT_EXTRA_FLAGS=""
    OPT_BR_WALLPAPER="" OPT_BR_GRUB_BG="" OPT_BR_LOGIN_BG="" OPT_BR_LOGO=""
    OPT_BR_ACCENT="" OPT_BR_SCHEME=""
    OPT_HOME_MODE="" OPT_HOME_DEVICE="" OPT_HOME_BACKUP="" OPT_HOME_ENCRYPTED=no
    OPT_HOME_SEED="" OPT_HOME_ARCHIVE=""
    OPT_FRITE_BOARD=la-frite OPT_FRITE_FLAVOR=both OPT_FRITE_DESKTOP=light
    OPT_RPI_BOARD=rpi5
    OPT_SA_GPU=all-free OPT_SA_STEAM=native OPT_SA_MEDIA=yes OPT_SA_USER=snap
    OPT_SA_KEYFILE=none OPT_SA_YUBIKEY=none OPT_SA_THEME=dark OPT_SA_PROXY=yes
    OPT_SA_SNORT=yes OPT_SA_AIDE=no OPT_SA_KBUILTIN=no OPT_SA_EGRESS=""
    OPT_SA_MEDIA_LABEL="" OPT_ROOT_LOGIN=no SA_LOCAL_PASS="" SA_LUKS_PASS=""
    ARM_LOCAL_PASS="" ARM_LUKS_PASS=""
    OPT_JETSON_BOARD=orin-nano OPT_JETSON_KFLAVOR=mainline
    OPT_ORANGEPI5_BOARD=orange-pi-5-plus OPT_ORANGEPI5_FLAVOR=both OPT_ORANGEPI5_FLEET=no
    OPT_ORANGEPIZERO2_FLAVOR=both
}

# ── fleet build: RESUME/X86_OMNIBUS/FRITE_FLEET/JETSON_FLEET/PENTEST gate to ────
# BOTH fleet targets (build-all AND build-everything — a prior version of this
# menu entry gated build-everything out entirely, silently dropping Resume/
# pentest/fleet-toggle options the moment a user picked "★ FULL matrix").
reset_opts; OPT_RESUME=yes OPT_OMNIBUS=yes OPT_FRITE_FLEET=yes OPT_JETSON_FLEET=yes OPT_PENTEST=yes
build_make_cmd build-all "fleet" 7
assert_eq  "fleet: target first"        "${RUN_MAKE[0]}" "build-all"
assert_has "fleet: resume"              "RESUME=--resume"
assert_has "fleet: omnibus"             "X86_OMNIBUS=1"
assert_has "fleet: frite fleet"         "FRITE=1"
assert_has "fleet: jetson fleet"        "JETSON=1"
assert_has "fleet: pentest"             "PENTEST=1"
build_make_cmd build-everything "everything" 20
assert_eq  "everything: target first"   "${RUN_MAKE[0]}" "build-everything"
assert_has "everything: resume"         "RESUME=--resume"
assert_has "everything: omnibus"        "X86_OMNIBUS=1"
assert_has "everything: frite fleet"    "FRITE=1"
assert_has "everything: jetson fleet"   "JETSON=1"
assert_has "everything: pentest"        "PENTEST=1"
build_make_cmd x86-backend "one role" 1
assert_not "single role: no RESUME"     "RESUME="
assert_not "single role: no X86_OMNIBUS" "X86_OMNIBUS="
assert_not "single role: no FRITE"      "FRITE="
assert_not "single role: no JETSON"     "JETSON="
assert_not "single role: no PENTEST"    "PENTEST="
# with the toggles off, build-everything must not gain a redundant emit either
reset_opts
build_make_cmd build-everything "everything default" 20
assert_not "everything default: no RESUME" "RESUME="
assert_not "everything default: no PENTEST" "PENTEST="

# ── optional-services catalog on a cluster role ─────────────────────────────────
reset_opts; OPT_SERVICES="akkoma,games,tube" OPT_TOR_ONION=yes
build_make_cmd x86-frontend "fe" 1
assert_has "services: list"             '--optional-services "akkoma games tube"'
assert_has "services: games opt-in"     "--enable-games"
assert_has "services: tor rides along"  "--with-tor"
assert_one_flags "services"

# explicit NONE (every user-level slug pruned) vs untouched (builder default)
reset_opts; OPT_SERVICES="none"
build_make_cmd x86-pki "pki" 1
assert_has "services none: empty list"  '--optional-services ""'
assert_not "services none: no games"    "--enable-games"
reset_opts
build_make_cmd x86-pki "pki" 1
assert_not "services default: no flag"  "--optional-services"

# checklist<->lone-toggle consistency: character-studio in the LIST implies the toggle
reset_opts; OPT_SERVICES="akkoma,character-studio" OPT_CHARACTER_STUDIO=yes
build_make_cmd x86-frontend "fe" 1
assert_has "charstudio: in list"        "character-studio"
assert_one_flags "charstudio"
# legacy conf (toggle only, checklist never touched) still threads --with-character-studio
reset_opts; OPT_CHARACTER_STUDIO=yes
build_make_cmd x86-frontend "fe" 1
assert_has "charstudio legacy: flag"    "--with-character-studio"
assert_not "charstudio legacy: no list" "--optional-services"

# services_sync_charstudio: the lone toggle edits a SET checklist (both ways)
OPT_SERVICES="akkoma"; OPT_CHARACTER_STUDIO=yes; services_sync_charstudio
assert_eq  "sync: toggle-on adds slug"  "${OPT_SERVICES}" "akkoma,character-studio"
OPT_CHARACTER_STUDIO=no; services_sync_charstudio
assert_eq  "sync: toggle-off removes"   "${OPT_SERVICES}" "akkoma"
OPT_SERVICES="character-studio"; OPT_CHARACTER_STUDIO=no; services_sync_charstudio
assert_eq  "sync: last slug -> none"    "${OPT_SERVICES}" "none"
OPT_SERVICES=""; OPT_CHARACTER_STUDIO=yes; services_sync_charstudio
assert_eq  "sync: untouched stays"      "${OPT_SERVICES}" ""

# checklist<->lone-toggle consistency: character-forge (3D multi-app slug) mirrors
# character-studio's shape exactly (services_sync_charforge)
reset_opts; OPT_SERVICES="akkoma,character-forge" OPT_CHARACTER_FORGE=yes
build_make_cmd x86-frontend "fe" 1
assert_has "charforge: in list"         "character-forge"
assert_one_flags "charforge"
# legacy conf (toggle only, checklist never touched) still threads --with-character-forge
reset_opts; OPT_CHARACTER_FORGE=yes
build_make_cmd x86-frontend "fe" 1
assert_has "charforge legacy: flag"     "--with-character-forge"
assert_not "charforge legacy: no list"  "--optional-services"

# services_sync_charforge: the lone toggle edits a SET checklist (both ways)
OPT_SERVICES="akkoma"; OPT_CHARACTER_FORGE=yes; services_sync_charforge
assert_eq  "cf sync: toggle-on adds"    "${OPT_SERVICES}" "akkoma,character-forge"
OPT_CHARACTER_FORGE=no; services_sync_charforge
assert_eq  "cf sync: toggle-off removes" "${OPT_SERVICES}" "akkoma"
OPT_SERVICES="character-forge"; OPT_CHARACTER_FORGE=no; services_sync_charforge
assert_eq  "cf sync: last slug -> none" "${OPT_SERVICES}" "none"
OPT_SERVICES=""; OPT_CHARACTER_FORGE=yes; services_sync_charforge
assert_eq  "cf sync: untouched stays"   "${OPT_SERVICES}" ""

# ── edge-AI knobs: GPU roles opt in; the edge-ai role is always-on ─────────────
reset_opts; OPT_X86_EDGE_AI=yes OPT_EDGE_AI_RUNTIME=vllm OPT_EDGE_AI_MODELS="llama3.2:3b,nomic-embed-text"
build_make_cmd x86-backend-gpu "gpu" 1
assert_has "edge-ai gpu: with"          "--with-edge-ai"
assert_has "edge-ai gpu: runtime"       "--edge-ai-runtime vllm"
assert_has "edge-ai gpu: models"        "--edge-ai-models llama3.2:3b,nomic-embed-text"
assert_one_flags "edge-ai gpu"
reset_opts; OPT_EDGE_AI_MODEL_DEFAULT="llama3.2:3b"
build_make_cmd x86-edge-ai "edge" 1
assert_has "edge-ai role: default model" "--edge-ai-model-default llama3.2:3b"
assert_not "edge-ai role: no --with"    "--with-edge-ai"

# assistant: GPU targets only, like the analysis API.
reset_opts; OPT_X86_ASSISTANT=yes
build_make_cmd x86-backend-gpu "be-gpu" 1
assert_has "assistant: flag on a GPU role" "--with-assistant"
build_make_cmd x86-frontend "fe" 1
assert_not "assistant: not on a non-GPU role" "--with-assistant"
# edge-ai-tts: CPU-only, NO edge-ai dependency — must reach argv on a NON-GPU
# cluster role (unlike edge-ai-analysis, which is scoped to the GPU-target case).
reset_opts; OPT_EDGE_AI_TTS=yes
build_make_cmd x86-frontend "fe" 1
assert_has "edge-ai-tts: flag on non-GPU role" "--with-edge-ai-tts"
assert_not "edge-ai-tts: no edge-ai fold" "--with-edge-ai "
assert_one_flags "edge-ai-tts"
reset_opts
build_make_cmd x86-frontend "fe" 1
assert_not "edge-ai-tts: off by default"  "--with-edge-ai-tts"

# ── standalone desktop: media label, home, branding, installer UI, extra flags ──
reset_opts
OPT_SA_GPU=nvidia OPT_SA_MEDIA_LABEL=DATA OPT_SA_AIDE=yes
OPT_HOME_MODE=adopt OPT_HOME_DEVICE=LABEL=home OPT_HOME_ENCRYPTED=yes OPT_HOME_SEED=stack
OPT_HOME_ARCHIVE=/tmp/home.tar.zst OPT_BR_WALLPAPER=/tmp/wall.png OPT_BR_ACCENT='#00ff88'
OPT_INSTALLER_UI=all OPT_EXTRA_FLAGS="--kernel-builtin --distdir /media/dist"
build_make_cmd x86-standalone-thick "thick" 1
assert_has "sa: gpu driver"             "--gpu-driver nvidia"
assert_has "sa: media label"            "--media-label DATA"
assert_has "sa: aide"                   "--with-aide"
assert_has "sa: home mode"              "--home-mode adopt"
assert_has "sa: home device"            "--home-device LABEL=home"
assert_has "sa: home encrypted"         "--home-encrypted"
assert_has "sa: home seed"              "--home-seed-code stack"
assert_has "sa: home archive"           "--include-home-archive /tmp/home.tar.zst"
assert_has "sa: wallpaper"              "--wallpaper /tmp/wall.png"
assert_has "sa: accent"                 "--accent-color \"#00ff88\""
assert_has "sa: installer ui"           "--installer-ui all"
assert_has "sa: extra flags verbatim"   "--kernel-builtin --distdir /media/dist"
assert_not "sa: no cluster services"    "--optional-services"
assert_not "sa: extra NOT in IMG_FLAGS" "IMG_FLAGS="
assert_one_flags "sa"

# media OFF suppresses the label (and emits --no-media-data)
reset_opts; OPT_SA_MEDIA=no OPT_SA_MEDIA_LABEL=DATA
build_make_cmd x86-standalone-thin "thin" 1
assert_has "sa media off: no-media-data" "--no-media-data"
assert_not "sa media off: label gone"   "--media-label"

# home provisioning reaches the tailnet CLIENT desktops, not the cluster nodes
reset_opts; OPT_HOME_MODE=restore OPT_HOME_BACKUP=auto
build_make_cmd x86-laptop "laptop" 1
assert_has "client: home mode"          "--home-mode restore"
assert_has "client: home backup"        "--home-backup auto"
build_make_cmd x86-pki "pki" 1
assert_not "cluster: no home flags"     "--home-mode"

# ── UNAFFILIATED standalone desktop: plain Gentoo, ZERO HugMesh affiliation ──
# The role PRESETS the neutral identity builder-side and HARD-ERRORS on brand
# IDENTITY, so the menu channel must emit the x86-standalone-unaffiliated target
# plus the generic desktop options AND the look options — but no identity.
#
# REVISED 2026-08-26 ("split identity from look"). This block used to assert that
# NOTHING branding-shaped survived, --theme and --wallpaper included. The builder's
# unaffiliated fold no longer refuses those: a wallpaper names nobody, and its
# artefacts bake under neutral names (/etc/gentoo/branding, gentoo-background.png).
# Suppressing them here is what removed the theme step from the operator's image
# entirely ("There should be the menu for adding the themes as in the branded
# images"), so the two assertions are INVERTED rather than dropped.
#
# The trap this block exists for is unchanged and still tested, just narrowed to the
# flags that are still conflicts: a branded run can leave OPT_BRAND / OPT_BR_LOGO /
# OPT_HOME_SEED behind in menu.conf, and none of those may leak into this argv.
reset_opts   # note: OPT_SA_THEME stays at its dark default on purpose
OPT_SA_USER=alice OPT_SA_GPU=nvidia OPT_SA_KEYFILE=boot OPT_SA_YUBIKEY=login
OPT_HOME_MODE=create OPT_HOME_SEED=stack        # seed left over from a branded run
OPT_BRAND=acme OPT_BR_WALLPAPER=/tmp/wall.png   # brand/branding leftovers too
OPT_BR_LOGO=/tmp/logo.png                       # the IDENTITY leftover: must NOT leak
OPT_EXTRA_FLAGS="--compress"
build_make_cmd x86-standalone-unaffiliated "unaff" 1
assert_eq  "unaff: make target"         "${RUN_MAKE[0]}" "x86-standalone-unaffiliated"
# LOOK — now emitted (both assertions inverted 2026-08-26; see the note above)
assert_has "unaff: --theme IS emitted (a look, not an identity)" "--theme dark"
assert_has "unaff: --wallpaper IS emitted" "--wallpaper /tmp/wall.png"
# IDENTITY — still suppressed, which is the half this block really guards
assert_not "unaff: no BRAND= profile"   "BRAND="
assert_not "unaff: no --brand-logo (the logo IS the mark)" "--brand-logo"
assert_not "unaff: no --brand"          "--brand"
assert_not "unaff: no --bundle-source"  "--bundle-source"
assert_not "unaff: no --home-seed-code" "--home-seed-code"
assert_has "unaff: local user collected" "--local-user 'alice'"
assert_has "unaff: gpu driver"          "--gpu-driver nvidia"
assert_has "unaff: unlock keyfile"      "--unlock-keyfile boot"
assert_has "unaff: unlock yubikey"      "--unlock-yubikey login"
assert_has "unaff: home mode (generic) survives" "--home-mode create"
assert_has "unaff: extra flags verbatim" "--compress"
assert_one_flags "unaff"
# the branded thick sibling is UNCHANGED by the gating: the very same options
# still emit --theme/--home-seed-code/BRAND= there
build_make_cmd x86-standalone-thick "thick sibling" 1
assert_has "thick sibling: theme intact" "--theme dark"
assert_has "thick sibling: seed intact" "--home-seed-code stack"
assert_has "thick sibling: brand intact" "BRAND=acme"
assert_has "thick sibling: wallpaper intact" "--wallpaper /tmp/wall.png"
# the mutation guard for the ONE flag that is still gated: the branded sibling
# must still get the logo the unaffiliated target was denied, or the gate above
# would be passing because the option never reached the emitter at all.
assert_has "thick sibling: brand logo intact" "--brand-logo /tmp/logo.png"

# ── extra flags ride IMG_FLAGS on the targets without STANDALONE_FLAGS ──────────
# rpi-<role> (single-role) moved to the STANDALONE_FLAGS channel alongside
# x86-*/jetson-*/frite (Phase 1 of the standalone-ARM track: --standalone/
# --local-user/--local-pass need somewhere to ride); the rpi FLEET target
# (multiple roles per build) stays on IMG_FLAGS, same reasoning as build-all.
reset_opts; OPT_IMGFLAGS="--no-iso" OPT_EXTRA_FLAGS="--enable-wifi"
build_make_cmd rpi-frontend "pi fe" 1
assert_has "rpi-role: imgflags plain"      "IMG_FLAGS=--no-iso"
assert_not "rpi-role: extra NOT doubled"   "IMG_FLAGS=--no-iso --enable-wifi"
assert_has "rpi-role: extra via STANDALONE" "STANDALONE_FLAGS=--enable-wifi"
build_make_cmd rpi "fleet" 3
assert_has "rpi fleet: extra via IMG_FLAGS" "IMG_FLAGS=--no-iso --enable-wifi"
assert_not "rpi fleet: no STANDALONE_FLAGS" "STANDALONE_FLAGS="
build_make_cmd x86-be "be" 1
assert_has "x86: imgflags plain"        "IMG_FLAGS=--no-iso"
assert_not "x86: extra NOT doubled"     "IMG_FLAGS=--no-iso --enable-wifi"
assert_has "x86: extra via STANDALONE"  "STANDALONE_FLAGS=--enable-wifi"
# fleet targets (heterogeneous roles/arches): extra-flags has no single safe
# destination, so it's excluded from IMG_FLAGS the same way build-all is —
# same class of gap as the RESUME/PENTEST fleet-gating bug above.
build_make_cmd build-everything "everything" 20
assert_has "everything: imgflags plain" "IMG_FLAGS=--no-iso"
assert_not "everything: extra NOT doubled" "IMG_FLAGS=--no-iso --enable-wifi"

# ── ARM_LOCAL_PASS/ARM_LUKS_PASS: masked secrets fold into STANDALONE_FLAGS ──────
# Regression coverage for a real bug: rpi5/frite/jetson/orangepi5/orangepizero2
# had NO masked entry point for --local-pass/--luks-pass at all (unlike x86's
# standalone_screen()) — the only reachable path was typing them into the
# unmasked, PERSISTED "Extra builder flags" field (OPT_EXTRA_FLAGS, written to
# ${CONF_FILE} in plaintext by save_conf on every save). arm_secrets_prompt()
# now collects them into ARM_LOCAL_PASS/ARM_LUKS_PASS (never persisted — reset_opts
# above and save_conf both exclude them, exactly like SA_LOCAL_PASS/SA_LUKS_PASS),
# and _arm_standalone_flags() folds them into STANDALONE_FLAGS ahead of the
# freeform escape hatch (which can still override, same ordering as x86's own
# `bf` string). Every value is wrapped by _shell_quote() (single-quoted, plain
# alnum values just get a harmless quote pair) — see the metachar-injection
# block further below for why.
reset_opts; ARM_LOCAL_PASS="Sup3rSecret!" ARM_LUKS_PASS="Unlock123"
build_make_cmd rpi-desktop "pi desktop, arm secrets" 1
assert_pass_file "rpi-role: ARM_LOCAL_PASS threads" "Sup3rSecret!"
assert_luks_file "rpi-role: ARM_LUKS_PASS threads" "Unlock123"
assert_one_flags "rpi-role: arm secrets"
build_make_cmd frite "frite, arm secrets" 1
assert_pass_file "frite: ARM_LOCAL_PASS threads" "Sup3rSecret!"
assert_luks_file "frite: ARM_LUKS_PASS threads" "Unlock123"
build_make_cmd jetson-desktop "jetson desktop, arm secrets" 1
assert_pass_file "jetson-role: ARM_LOCAL_PASS threads" "Sup3rSecret!"
build_make_cmd orangepi5 "orangepi5, arm secrets" 1
assert_pass_file "orangepi5: ARM_LOCAL_PASS threads" "Sup3rSecret!"
build_make_cmd orangepizero2 "orangepizero2, arm secrets" 1
assert_pass_file "orangepizero2: ARM_LOCAL_PASS threads" "Sup3rSecret!"
build_make_cmd orangepizero2w "orangepizero2w, arm secrets" 1
assert_pass_file "orangepizero2w: ARM_LOCAL_PASS threads" "Sup3rSecret!"
build_make_cmd orangepizero3 "orangepizero3, arm secrets" 1
assert_pass_file "orangepizero3: ARM_LOCAL_PASS threads" "Sup3rSecret!"
build_make_cmd orangepi3-lts "orangepi3-lts, arm secrets" 1
assert_pass_file "orangepi3-lts: ARM_LOCAL_PASS threads" "Sup3rSecret!"

# ordering: ARM_LOCAL_PASS/ARM_LUKS_PASS come BEFORE the freeform extra-flags
# field, so an operator can still override via Extra builder flags if needed —
# same convention as x86's `bf` string (extra flags always LAST).
reset_opts; ARM_LOCAL_PASS="Sup3rSecret!" OPT_EXTRA_FLAGS="--enable-wifi"
build_make_cmd rpi-desktop "pi desktop, arm secrets + extra" 1
assert_has "rpi-role: combined secrets+extra" "STANDALONE_FLAGS=--local-pass-file .hugmesh-secrets/"
assert_has "rpi-role: extra flags still LAST" "/local-pass --enable-wifi"

# a plain build with no secrets set must NOT emit an empty/bogus --local-pass —
# STANDALONE_FLAGS should only appear when there's something to say.
reset_opts
build_make_cmd rpi-desktop "pi desktop, no secrets" 1
assert_not "rpi-role: no secrets -> no local-pass" "--local-pass"
assert_not "rpi-role: no secrets -> no luks-pass"  "--luks-pass"

# ── metacharacter-laden secrets: real command-injection-shaped regression ───────
# Confirmed defect: a password/passphrase containing shell metacharacters
# (space, single quote, `;`, `$()`, backticks) previously flowed UNQUOTED into
# STANDALONE_FLAGS, which the Makefile then re-expands into a real shell
# command line (native execution AND, before the Docker-dispatch fix, a second
# hazard there too) — an ordinary strong/diceware password could execute
# arbitrary shell text. _shell_quote() now wraps every secret in single quotes
# (escaping any embedded quote as '\''), so the composed STANDALONE_FLAGS text
# must contain the value byte-for-byte, self-quoted, never bare.
reset_opts; ARM_LOCAL_PASS="pw; touch /tmp/pwned; echo done" ARM_LUKS_PASS='it'"'"'s a $(secret) `here`'
build_make_cmd rpi-desktop "pi desktop, metachar secrets" 1
assert_pass_file "rpi-role: semicolon/cmdsub password never reaches make (file)" \
    "pw; touch /tmp/pwned; echo done"
assert_luks_file "rpi-role: quote/cmdsub passphrase never reaches make (file)" \
    'it'"'"'s a $(secret) `here`'

reset_opts; SA_LUKS_PASS="unlock me; too"
build_make_cmd x86-standalone-thin "x86 standalone, luks passphrase" 1
assert_luks_file "x86: SA_LUKS_PASS rides --luks-pass-file" "unlock me; too"
reset_opts; DESK_LOCAL_PASS="desk-pw" ARM_LUKS_PASS="arm-unlock"
build_make_cmd x86-desktop "x86 desktop takes no luks passphrase" 1
assert_not "x86-desktop: no luks passphrase file" "--luks-pass"

reset_opts; SA_LOCAL_PASS="pw; touch /tmp/pwned; echo done" OPT_SA_USER="it's-alice"
build_make_cmd x86-standalone-thin "x86 standalone, metachar secrets" 1
assert_pass_file "x86: semicolon/cmdsub password never reaches make (file)" \
    "pw; touch /tmp/pwned; echo done"
assert_has "x86: embedded-quote username escaped" \
    "--local-user 'it'\\''s-alice'"

# ── _redacted_run_make: console/log preview fully masks multi-word secrets ──────
# Regression coverage for a real bug: the OLD redaction was a token-based regex
# that only masked the FIRST whitespace-delimited word after --local-pass/
# --luks-pass, leaving the rest of a multi-word (diceware-style) passphrase —
# and a dangling stray quote — printed in the clear in both the console
# "launching: ..." line and the persistent per-run log file (which the menu's
# own "Log tail" feature re-displays). launch_build() was also previously the
# ONLY caller of this logic and was never exercised by this test file at all;
# _redacted_run_make() is now a standalone, directly testable function.
redacted="$(_redacted_run_make "rpi-desktop" "WORK_DIR=/out" \
    "STANDALONE_FLAGS=--standalone --local-pass correct horse battery staple --luks-pass 'unlock me too' --enable-wifi")"
case "${redacted}" in
    *"correct horse battery staple"*|*"unlock me too"*) _bad "redact: multi-word secret leaked in ${redacted}" ;;
    *"STANDALONE_FLAGS=<redacted>"*) _ok ;;
    *) _bad "redact: placeholder missing from ${redacted}" ;;
esac
case "${redacted}" in
    *"rpi-desktop"*"WORK_DIR=/out"*) _ok ;;
    *) _bad "redact: non-secret elements must survive untouched: ${redacted}" ;;
esac
# no secret flags present -> element passes through completely untouched
redacted="$(_redacted_run_make "rpi-desktop" "STANDALONE_FLAGS=--enable-wifi --no-iso")"
assert_eq "redact: no-secret element untouched" "${redacted}" "rpi-desktop STANDALONE_FLAGS=--enable-wifi --no-iso"

# ── rpi: --board axis (Phase 6, Pi 4 support) — RPI_BOARD make-var threaded to ──
# BOTH rpi-% (single-role) and the bare 'rpi' 3-role fleet target, so a board
# picked in single_role_screen()'s Pi-board picker survives a switch to the
# fleet menu entry instead of silently reverting to the rpi5 default.
reset_opts
build_make_cmd rpi-desktop "pi desktop default board" 1
assert_has "rpi-role: default board"    "RPI_BOARD=rpi5"
build_make_cmd rpi "fleet default board" 3
assert_has "rpi fleet: default board"   "RPI_BOARD=rpi5"

reset_opts; OPT_RPI_BOARD=rpi4
build_make_cmd rpi-backend "pi be, rpi4" 1
assert_has "rpi-role: rpi4 board"       "RPI_BOARD=rpi4"
assert_has "rpi-role: role intact"      "rpi-backend"
build_make_cmd rpi "fleet, rpi4" 3
assert_has "rpi fleet: rpi4 board"      "RPI_BOARD=rpi4"

# --board rpi3 (Phase 8, Pi 3 support) — DESKTOP-ONLY (the builder hard-errors
# on any other role), so the realistic single-role invocation is rpi-desktop,
# not rpi-backend. Threading itself (RPI_BOARD make-var composition) is
# role-agnostic here — this menu layer doesn't pre-validate the role/board
# combo (the builder's hard-error is the authoritative safety net) — mirrored
# for both the single-role AND fleet targets, same as rpi4 above.
reset_opts; OPT_RPI_BOARD=rpi3
build_make_cmd rpi-desktop "pi desktop, rpi3" 1
assert_has "rpi-role: rpi3 board"       "RPI_BOARD=rpi3"
assert_has "rpi-role: role intact"      "rpi-desktop"
build_make_cmd rpi "fleet, rpi3" 3
assert_has "rpi fleet: rpi3 board"      "RPI_BOARD=rpi3"

# x86-*/frite/jetson-* targets must NEVER pick up RPI_BOARD (it is meaningless
# there) — guards against a careless glob widening the rpi-* match above.
reset_opts; OPT_RPI_BOARD=rpi4
build_make_cmd x86-be "be" 1
assert_not "x86: no RPI_BOARD leak"     "RPI_BOARD="
build_make_cmd frite "frite" 1
assert_not "frite: no RPI_BOARD leak"   "RPI_BOARD="
build_make_cmd jetson-edge_ai "jetson" 1
assert_not "jetson: no RPI_BOARD leak"  "RPI_BOARD="

# ── frite: board + flavor + desktop make-vars ───────────────────────────────────
reset_opts; OPT_FRITE_BOARD=le-potato OPT_FRITE_FLAVOR=live OPT_FRITE_DESKTOP=none
build_make_cmd frite "frite" 1
assert_has "frite: board"               "FRITE_BOARD=le-potato"
assert_has "frite: flavor"              "FRITE_FLAVOR=live"
assert_has "frite: desktop"             "FRITE_DESKTOP=none"

# ── orangepi5 (EXPERIMENTAL): board + flavor make-vars, no --role/--desktop axis ─
reset_opts; OPT_ORANGEPI5_BOARD=orange-pi-5 OPT_ORANGEPI5_FLAVOR=live
build_make_cmd orangepi5 "orangepi5" 1
assert_eq  "orangepi5: target"           "${RUN_MAKE[0]}" "orangepi5"
assert_has "orangepi5: board"            "ORANGEPI5_BOARD=orange-pi-5"
assert_has "orangepi5: flavor"           "ORANGEPI5_FLAVOR=live"
reset_opts; OPT_ORANGEPI5_BOARD=orange-pi-5-plus OPT_ORANGEPI5_FLAVOR=both
build_make_cmd orangepi5 "orangepi5 default" 1
assert_has "orangepi5: default board"    "ORANGEPI5_BOARD=orange-pi-5-plus"
assert_has "orangepi5: default flavor"   "ORANGEPI5_FLAVOR=both"
# x86-*/frite/jetson-*/rpi-* targets must NEVER pick up ORANGEPI5_BOARD/FLAVOR —
# guards against a careless glob widening the orangepi5-only threading above.
reset_opts; OPT_ORANGEPI5_BOARD=orange-pi-5
build_make_cmd x86-be "be" 1
assert_not "x86: no ORANGEPI5_BOARD leak" "ORANGEPI5_BOARD="
build_make_cmd frite "frite" 1
assert_not "frite: no ORANGEPI5_BOARD leak" "ORANGEPI5_BOARD="
build_make_cmd jetson-edge_ai "jetson" 1
assert_not "jetson: no ORANGEPI5_BOARD leak" "ORANGEPI5_BOARD="

# ── orangepizero2 (EXPERIMENTAL): flavor make-var only — no --role/--desktop AND
# no --board axis at all (a single board, unlike Frite/Orange-Pi-5's board
# tables — see specs-orangepi-zero2/README.md) ──────────────────────────────
reset_opts; OPT_ORANGEPIZERO2_FLAVOR=live
build_make_cmd orangepizero2 "orangepizero2" 1
assert_eq  "orangepizero2: target"          "${RUN_MAKE[0]}" "orangepizero2"
assert_has "orangepizero2: flavor"          "ORANGEPIZERO2_FLAVOR=live"
reset_opts; OPT_ORANGEPIZERO2_FLAVOR=both
build_make_cmd orangepizero2 "orangepizero2 default" 1
assert_has "orangepizero2: default flavor"  "ORANGEPIZERO2_FLAVOR=both"
# x86-*/frite/jetson-* targets must NEVER pick up ORANGEPIZERO2_FLAVOR — guards
# against a careless glob widening the orangepizero2-only threading above.
reset_opts; OPT_ORANGEPIZERO2_FLAVOR=live
build_make_cmd x86-be "be" 1
assert_not "x86: no ORANGEPIZERO2_FLAVOR leak" "ORANGEPIZERO2_FLAVOR="
build_make_cmd frite "frite" 1
assert_not "frite: no ORANGEPIZERO2_FLAVOR leak" "ORANGEPIZERO2_FLAVOR="

# ── orangepizero2w (EXPERIMENTAL): same flavor-only make-var shape as its
# Zero 2 template sibling above (one board, no --role/--desktop —
# see specs-orangepi-zero2w/README.md) ──────────────────────────────────────
reset_opts; OPT_ORANGEPIZERO2W_FLAVOR=live
build_make_cmd orangepizero2w "orangepizero2w" 1
assert_eq  "orangepizero2w: target"          "${RUN_MAKE[0]}" "orangepizero2w"
assert_has "orangepizero2w: flavor"          "ORANGEPIZERO2W_FLAVOR=live"
reset_opts; OPT_ORANGEPIZERO2W_FLAVOR=both
build_make_cmd orangepizero2w "orangepizero2w default" 1
assert_has "orangepizero2w: default flavor"  "ORANGEPIZERO2W_FLAVOR=both"
# x86-*/frite/orangepizero2 targets must NEVER pick up ORANGEPIZERO2W_FLAVOR —
# guards against a careless glob widening the orangepizero2w-only threading.
reset_opts; OPT_ORANGEPIZERO2W_FLAVOR=live
build_make_cmd x86-be "be" 1
assert_not "x86: no ORANGEPIZERO2W_FLAVOR leak" "ORANGEPIZERO2W_FLAVOR="
build_make_cmd orangepizero2 "orangepizero2" 1
assert_not "orangepizero2: no ORANGEPIZERO2W_FLAVOR leak" "ORANGEPIZERO2W_FLAVOR="

# ── orangepizero3 (EXPERIMENTAL): same flavor-only make-var shape as its
# Zero 2 template sibling above (one board, no --role/--desktop —
# see specs-orangepi-zero3/README.md) ──────────────────────────────────────
reset_opts; OPT_ORANGEPIZERO3_FLAVOR=live
build_make_cmd orangepizero3 "orangepizero3" 1
assert_eq  "orangepizero3: target"          "${RUN_MAKE[0]}" "orangepizero3"
assert_has "orangepizero3: flavor"          "ORANGEPIZERO3_FLAVOR=live"
reset_opts; OPT_ORANGEPIZERO3_FLAVOR=both
build_make_cmd orangepizero3 "orangepizero3 default" 1
assert_has "orangepizero3: default flavor"  "ORANGEPIZERO3_FLAVOR=both"
# x86-*/frite/orangepizero2 targets must NEVER pick up ORANGEPIZERO3_FLAVOR —
# guards against a careless glob widening the orangepizero3-only threading.
reset_opts; OPT_ORANGEPIZERO3_FLAVOR=live
build_make_cmd x86-be "be" 1
assert_not "x86: no ORANGEPIZERO3_FLAVOR leak" "ORANGEPIZERO3_FLAVOR="
build_make_cmd orangepizero2 "orangepizero2" 1
assert_not "orangepizero2: no ORANGEPIZERO3_FLAVOR leak" "ORANGEPIZERO3_FLAVOR="
build_make_cmd jetson-edge_ai "jetson" 1
assert_not "jetson: no ORANGEPIZERO2_FLAVOR leak" "ORANGEPIZERO2_FLAVOR="

# ── orangepi3-lts (EXPERIMENTAL): same flavor-only make-var shape as its
# Zero 2 template sibling above (one board, no --role/--desktop —
# see specs-orangepi3-lts/README.md) ───────────────────────────────────────
reset_opts; OPT_ORANGEPI3LTS_FLAVOR=live
build_make_cmd orangepi3-lts "orangepi3-lts" 1
assert_eq  "orangepi3-lts: target"          "${RUN_MAKE[0]}" "orangepi3-lts"
assert_has "orangepi3-lts: flavor"          "ORANGEPI3LTS_FLAVOR=live"
reset_opts; OPT_ORANGEPI3LTS_FLAVOR=both
build_make_cmd orangepi3-lts "orangepi3-lts default" 1
assert_has "orangepi3-lts: default flavor"  "ORANGEPI3LTS_FLAVOR=both"
# x86-*/orangepizero3 targets must NEVER pick up ORANGEPI3LTS_FLAVOR — guards
# against a careless glob widening the orangepi3-lts-only threading.
reset_opts; OPT_ORANGEPI3LTS_FLAVOR=live
build_make_cmd x86-be "be" 1
assert_not "x86: no ORANGEPI3LTS_FLAVOR leak" "ORANGEPI3LTS_FLAVOR="
build_make_cmd orangepizero3 "orangepizero3" 1
assert_not "orangepizero3: no ORANGEPI3LTS_FLAVOR leak" "ORANGEPI3LTS_FLAVOR="

# ── jetson (EXPERIMENTAL): jetson-% targets — OWN axes as make-vars; the x86 ────
# knobs (--optional-services/--with-tor/edge-AI model-library/branding/installer
# UI) are x86-only flags build-jetson-stage4.sh rejects, so build_make_cmd must
# NOT emit them for a jetson target. Only the verbatim extra-flags escape hatch
# rides STANDALONE_FLAGS (the Makefile jetson/jetson-% targets append it).
reset_opts; OPT_EDGE_AI_MODELS="llama3.2:3b" OPT_TOR_ONION=yes OPT_SERVICES="akkoma,tuwunel,phpbb"
build_make_cmd jetson-edge_ai "jetson edge" 1
assert_eq  "jetson: target first"       "${RUN_MAKE[0]}" "jetson-edge_ai"
assert_has "jetson: board make-var"     "JETSON_BOARD=orin-nano"
assert_has "jetson: kernel make-var"    "JETSON_KERNEL_FLAVOR=mainline"
assert_not "jetson edge_ai: no models"  "--edge-ai-models"
assert_not "jetson edge_ai: no --with"  "--with-edge-ai"
assert_not "jetson: no services list"   "--optional-services"
assert_not "jetson: no tor"             "--with-tor"
assert_one_flags "jetson edge_ai"
reset_opts; OPT_X86_EDGE_AI=yes OPT_JETSON_BOARD=orin-nx-16gb
build_make_cmd jetson-gpu-host "jetson gpu" 1
assert_has "jetson gpu-host: board"     "JETSON_BOARD=orin-nx-16gb"
assert_not "jetson gpu-host: no opt-in" "--with-edge-ai"
build_make_cmd jetson-full "jetson full" 1
assert_not "jetson full: no opt-in"     "--with-edge-ai"
reset_opts; OPT_BR_WALLPAPER=/tmp/wall.png OPT_INSTALLER_UI=all
build_make_cmd jetson-desktop "jetson desktop" 1
assert_not "jetson desktop: no edge-ai" "--with-edge-ai"
assert_not "jetson desktop: no branding" "--wallpaper"
assert_not "jetson desktop: no inst-ui" "--installer-ui"
assert_one_flags "jetson desktop"
# the escape hatch is the ONLY flag channel for jetson (and x86 flags never leak in)
reset_opts; OPT_EXTRA_FLAGS="--enable-wifi --img-size 20480" OPT_SERVICES="akkoma"
build_make_cmd jetson-edge_ai "jetson extra" 1
assert_has "jetson: extra via STANDALONE" "STANDALONE_FLAGS=--enable-wifi --img-size 20480"
assert_not "jetson: extra NOT in IMG_FLAGS" "IMG_FLAGS="
assert_not "jetson: services still gone" "--optional-services"
assert_one_flags "jetson extra"

# ── env/brand/root-login threading unchanged ────────────────────────────────────
reset_opts; OPT_ENV=prod OPT_BRAND=acme OPT_DOMAIN=acme.example OPT_ROOT_LOGIN=prohibit-password OPT_PATH=native
build_make_cmd x86-be "be" 1
assert_has "env: prod"                  "ENV=prod"
assert_has "brand"                      "BRAND=acme"
assert_has "domain"                     "DOMAIN=acme.example"
assert_has "root login"                 "PERMIT_ROOT_LOGIN=prohibit-password"
assert_has "native"                     "NATIVE=1"

# ── MDM phone screen (phone_screen/_phone_run) — WS-MENU additive block ──
# The phone wizard is a NON-BUILD choice (like Local Docker mesh): it must never
# touch build_make_cmd, never persist state (no OPT_PHONE_*, save_conf untouched),
# run its driver FOREGROUND only, and move the auth key via a chmod-600 mktemp
# file under STATE_DIR that is shredded after the run.
MENU_SH="${REPO_DIR}/scripts/build-menu.sh"
_fail() { FAIL=$((FAIL+1)); printf 'FAIL %s\n' "$1" >&2; }
# assert_grep NAME ERE FILE / assert_ngrep NAME ERE FILE — file-shape assertions
assert_grep()  { grep -qE -- "$2" "$3" && _ok || _fail "$1: /$2/ missing from $3"; }
assert_ngrep() { grep -qE -- "$2" "$3" && _fail "$1: /$2/ unexpectedly present in $3" || _ok; }

# the four GOLDEN mode_screen items stay byte-identical (same opening-item-shape
# anchor the build-matrix TAXO bucket uses), and the phone item joins them as a
# REAL pickable item — not merely prose.
assert_grep "taxo: meshnode golden item intact"   '^[[:space:]]*meshnode[[:space:]]+"Mesh node — build server node image\(s\) for a mesh on dedicated hardware"'                          "${MENU_SH}"
assert_grep "taxo: localmesh golden item intact"  '^[[:space:]]*localmesh[[:space:]]+"Local Docker mesh — run a mesh on THIS machine in Docker \(no image built\)"'                        "${MENU_SH}"
assert_grep "taxo: client golden item intact"     '^[[:space:]]*client[[:space:]]+"Mesh desktop client — a branded desktop that JOINS an existing mesh \(tailnet \+ SSO\)"'                "${MENU_SH}"
assert_grep "taxo: standalone golden item intact" '^[[:space:]]*standalone[[:space:]]+"Standalone Gentoo desktop — hardened personal / UNAFFILIATED desktop \(no mesh/SSO\)"'              "${MENU_SH}"
assert_grep "phone: opening item present"         '^[[:space:]]*phone[[:space:]]+"MDM phone '  "${MENU_SH}"
assert_grep "phone: routed to phone_screen"       '^[[:space:]]*phone\)[[:space:]]+phone_screen '     "${MENU_SH}"

# MDM parity: every driver verb is a pickable item, the guided-wizard label
# shows the post-#390 8-step order (attest + mdm-enroll BEFORE enroll — the
# device-owner-before-secondary-user foreclosure), and the dispatch case
# routes all 13 verbs.
assert_grep "phone: attest item present"          '^[[:space:]]*attest[[:space:]]+"Attest '           "${MENU_SH}"
assert_grep "phone: mdm-enroll item present"      '^[[:space:]]*mdm-enroll[[:space:]]+"Make the Headwind DPC device owner' "${MENU_SH}"
assert_grep "phone: rotate-profile-pass item"     '^[[:space:]]*rotate-profile-pass[[:space:]]+"'     "${MENU_SH}"
assert_grep "phone: remove-profile item"          '^[[:space:]]*remove-profile[[:space:]]+"'          "${MENU_SH}"
assert_grep "phone: wizard label carries the 8-step order" \
    'detect → fetch → flash → attest → mdm-enroll → enroll → profile → ingest' "${MENU_SH}"
assert_grep "phone: dispatch case covers all 13 verbs" \
    'wizard\|plan\|detect\|fetch\|flash\|attest\|mdm-enroll\|enroll\|profile\|rotate-profile-pass\|remove-profile\|ingest\|status\)' "${MENU_SH}"

# no persistence: no OPT_PHONE_* anywhere, and the phone functions never call
# save_conf / launch_build / setsid (foreground-only, function-local state).
assert_ngrep "phone: no OPT_PHONE_* state"        'OPT_PHONE' "${MENU_SH}"
phone_region="$(sed -n '/^phone_screen() {/,/^}/p' "${MENU_SH}"; sed -n '/^_phone_run() {/,/^}/p' "${MENU_SH}"; sed -n '/^_phone_mdm_settings() {/,/^}/p' "${MENU_SH}")"
case "${phone_region}" in
    *'--authkey-file'*) _ok ;;
    *) _fail "phone: region extraction vacuous (phone_screen/_phone_run not found)" ;;
esac
printf '%s' "${phone_region}" | grep 'setsid' >/dev/null       && _fail "phone: setsid in phone region (must run foreground)" || _ok
printf '%s' "${phone_region}" | grep 'launch_build' >/dev/null && _fail "phone: launch_build in phone region (must run foreground)" || _ok
printf '%s' "${phone_region}" | grep 'save_conf' >/dev/null    && _fail "phone: save_conf in phone region (state must stay function-local)" || _ok

# save_conf stays phone-free: a fresh save leaks no phone/auth-key material.
reset_opts; save_conf
grep -qiE 'phone|authkey|tskey' "${CONF_FILE}" && _fail "conf: phone/auth-key state leaked into menu.conf" || _ok

# ── _phone_run behavioural checks against a stub driver ────────────────────────
# The stub records its argv and, at CHILD runtime, the --authkey-file's content +
# mode — proving the secret travels by 0600 file only and is shredded afterwards.
PHONE_STUB_OUT="${SNAP_MENU_STATE}/phone-stub-out"; mkdir -p "${PHONE_STUB_OUT}"
export PHONE_STUB_OUT
SNAP_PHONE_WIZARD="${SNAP_MENU_STATE}/stub-phone-wizard.sh"
cat >"${SNAP_PHONE_WIZARD}" <<'EOSTUB'
#!/usr/bin/env bash
printf '%s\n' "$@" >"${PHONE_STUB_OUT:?}/argv"
prev=""
for a in "$@"; do
    if [ "${prev}" = "--authkey-file" ]; then
        cat -- "${a}" >"${PHONE_STUB_OUT}/key-content" 2>/dev/null
        stat -c '%a' -- "${a}" >"${PHONE_STUB_OUT}/key-mode" 2>/dev/null
        printf '%s' "${a}" >"${PHONE_STUB_OUT}/key-path"
    fi
    prev="${a}"
done
exit "${PHONE_STUB_RC:-0}"
EOSTUB
chmod +x "${SNAP_PHONE_WIZARD}"

# all settings set: full deterministic argv (auth key OFF the argv, file at tail).
# Positions 9-15 are the management-plane knobs (MDM parity): their flags must
# thread in order, BEFORE the trailing --authkey-file pair.
PHONE_SECRET='tskey-auth-Sup3r Secret!'
PHONE_TOKEN_FILE="${SNAP_MENU_STATE}/ingest-token"
printf '%s' 'itok-Sup3rIngest!' >"${PHONE_TOKEN_FILE}"
_phone_run enroll "${PHONE_SECRET}" comet beta S1TEST "" "https://hs.example" admin \
    /apks/hmdm.apk AABB11 https://hmdm.example /apks/auditor.apk CCDD22 https://attest.example "${PHONE_TOKEN_FILE}" </dev/null 2>/dev/null
assert_eq "phone run: argv (verb first, options in order, secret off-argv)" \
    "$(head -n -2 "${PHONE_STUB_OUT}/argv")" \
    "$(printf '%s\n' enroll --codename comet --channel beta --serial S1TEST --login-server https://hs.example --role admin \
        --headwind-apk /apks/hmdm.apk --headwind-signer-sha256 AABB11 --headwind-url https://hmdm.example \
        --auditor-apk /apks/auditor.apk --auditor-signer-sha256 CCDD22 --attestation-url https://attest.example \
        --internal-token-file "${PHONE_TOKEN_FILE}")"
grep -qF -- "${PHONE_SECRET}" "${PHONE_STUB_OUT}/argv" && _fail "phone run: auth key leaked onto argv" || _ok
# ingest-token custody: the token FILE PATH threads, the token VALUE never does
# (the menu passes the operator's path straight through — it never reads the file).
grep -qF -- 'itok-Sup3rIngest!' "${PHONE_STUB_OUT}/argv" && _fail "phone run: ingest token VALUE leaked onto argv" || _ok
case "$(cat "${PHONE_STUB_OUT}/key-path")" in
    "${SNAP_MENU_STATE}"/phonekey.*) _ok ;;
    *) _fail "phone run: keyfile not under STATE_DIR: $(cat "${PHONE_STUB_OUT}/key-path")" ;;
esac
assert_eq "phone run: keyfile content is the secret" "$(cat "${PHONE_STUB_OUT}/key-content")" "${PHONE_SECRET}"
assert_eq "phone run: keyfile mode 600 at child runtime" "$(cat "${PHONE_STUB_OUT}/key-mode")" "600"
[ -e "$(cat "${PHONE_STUB_OUT}/key-path")" ] && _fail "phone run: keyfile survived (must be shredded)" || _ok

# nothing set: bare verb only — no empty/bogus flags, no --authkey-file
_phone_run status "" "" "" "" "" "" "" </dev/null 2>/dev/null
assert_eq "phone run: bare verb argv" "$(cat "${PHONE_STUB_OUT}/argv")" "status"

# keys-dir mode: --keys-dir threads; server/role stay driver-side (keys-dir files)
_phone_run detect "" "" stable "" "/tmp/pw-keys" "" "" </dev/null 2>/dev/null
assert_eq "phone run: keys-dir argv" "$(cat "${PHONE_STUB_OUT}/argv")" \
    "$(printf '%s\n' detect --channel stable --keys-dir /tmp/pw-keys)"

# a failing driver must not kill the sourced-menu shell (set -e is absent by design)
PHONE_STUB_RC=7 _phone_run status "" "" "" "" "" "" "" </dev/null 2>/dev/null
assert_eq "phone run: nonzero driver rc survives" "$?" "0"

# ── phone_screen(): drive its OWN choice-to-local-variable case block ───────────
# Finding #22 (tests-coverage): every _phone_run check above proves argv-building
# is correct GIVEN already-correct inputs — none of them ever go through
# phone_screen()'s own interactive `case "${choice}" in device) channel) serial)
# keys) server) authkey) role) ...` loop that turns menu picks into those inputs
# in the first place. A typo'd case label or a swapped/misassigned local there
# would slip straight past every check above undetected.

# #10 regression pin (static, source-text only): ui_password's DEFAULT-preserving
# contract on both the whiptail-cancel and non-TUI read-failure paths. Actually
# driving those paths live would require a real /dev/tty, which this offline
# suite must never touch (see ui_menu's own text fallback, which explicitly
# reads from /dev/tty, never stdin) — that's also why the walk below stubs
# ui_menu/ui_input/ui_password rather than feeding stdin into the real ones.
ui_password_body="$(sed -n '/^ui_password() {/,/^}/p' "${MENU_SH}")"
printf '%s' "${ui_password_body}" | grep -F 'def="${3:-}"' >/dev/null \
    && _ok || _fail "ui_password: no DEFAULT (3rd) param — regressed #10's preserve-on-cancel contract"
printf '%s' "${ui_password_body}" | grep -F '|| { printf '"'"'%s'"'"' "${def}"; return 0; }' >/dev/null \
    && _ok || _fail "ui_password: whiptail-cancel path no longer falls back to DEFAULT"
printf '%s' "${ui_password_body}" | grep -F '|| val="${def}"' >/dev/null \
    && _ok || _fail "ui_password: non-TUI read-failure path no longer falls back to DEFAULT"

# Stub _phone_run (capture argv instead of exec'ing the driver) and ui_menu/
# ui_input/ui_password (one scripted-response QUEUE per function) then walk
# phone_screen through one full pass: device -> channel -> serial -> keys ->
# server -> authkey -> role -> plan -> back. Queue order mirrors exactly what
# phone_screen's loop is expected to call: the OUTER menu is asked once per
# field visited plus once for "plan" and once for "back" (11 calls total);
# `channel` and `role` also open a nested ui_menu of their own. Each queue is a
# newline-delimited FIFO FILE, not a bash array — phone_screen invokes these via
# command substitution ("$(ui_menu ...)"), which forks a SUBSHELL, so a pop that
# only mutated an in-memory array would vanish the instant that subshell exits
# and every call would silently re-read the same head element forever; a file
# pop (read the first line, then rewrite the file without it) survives the
# subshell boundary because it's a real filesystem mutation, not shell state.
# Runs AFTER the real _phone_run/ui_* checks above so it doesn't disturb them.
PHONE_SCREEN_ARGV="${SNAP_MENU_STATE}/phone-screen-argv"
_phone_run() { printf '%s\n' "$@" >"${PHONE_SCREEN_ARGV}"; }
_UI_MENU_Q="${SNAP_MENU_STATE}/ui-menu.q"
_UI_INPUT_Q="${SNAP_MENU_STATE}/ui-input.q"
_UI_PASSWORD_Q="${SNAP_MENU_STATE}/ui-password.q"
# The walk now also descends into the mdm sub-screen (_phone_mdm_settings) and
# fills all 7 management-plane knobs before running "plan" — proving the
# sub-screen's case block mutates phone_screen's locals (bash dynamic scoping)
# and that they land in _phone_run slots 9-15 in order.
printf '%s\n' device channel beta serial keys server authkey role admin \
              mdm hwapk hwsigner hwurl audapk audsigner atturl token back \
              plan back >"${_UI_MENU_Q}"
printf '%s\n' comet S9PIXEL "" "https://hs.example.test" \
              /apks/hmdm.apk AABB11 https://hmdm.example.test \
              /apks/auditor.apk CCDD22 https://attest.example.test /run/itok >"${_UI_INPUT_Q}"
printf '%s\n' "tskey-auth-Sup3r Secret!"                                          >"${_UI_PASSWORD_Q}"
_q_pop()      { head -n1 "$1"; sed -i '1d' "$1"; }
ui_menu()     { _q_pop "${_UI_MENU_Q}"; }
ui_input()    { _q_pop "${_UI_INPUT_Q}"; }
ui_password() { _q_pop "${_UI_PASSWORD_Q}"; }

phone_screen

# device/channel/serial/keys/server/authkey/role must each have landed in the
# right positional slot of the _phone_run call phone_screen made for "plan" —
# proving the case block's local-variable assignments are wired to the right
# fields (a swapped/typo'd case label would scramble this ordering), including
# a masked authkey with an embedded space to prove byte-exact capture.
expected_argv="$(printf '%s\n' plan "tskey-auth-Sup3r Secret!" comet beta S9PIXEL "" "https://hs.example.test" admin \
    /apks/hmdm.apk AABB11 https://hmdm.example.test /apks/auditor.apk CCDD22 https://attest.example.test /run/itok)"
assert_eq "phone_screen: captured _phone_run argv matches the driven field selections" \
    "$(cat "${PHONE_SCREEN_ARGV}" 2>/dev/null)" "${expected_argv}"
# every queued response must have actually been consumed — too few calls (a
# field silently skipped) leaves a nonzero-size leftover queue file.
[ -s "${_UI_MENU_Q}" ]     && _bad "phone_screen: ui_menu queue not fully consumed: $(cat "${_UI_MENU_Q}")"     || _ok
[ -s "${_UI_INPUT_Q}" ]    && _bad "phone_screen: ui_input queue not fully consumed: $(cat "${_UI_INPUT_Q}")"   || _ok
[ -s "${_UI_PASSWORD_Q}" ] && _bad "phone_screen: ui_password queue not fully consumed"                          || _ok

# ── MDM Quest headset (quest_screen/_quest_run) — mirrors the phone block ──────
# The quest track is a NON-BUILD choice riding the SAME driver with
# --device-class quest: it must never touch build_make_cmd, never persist state
# (no OPT_QUEST_*, save_conf untouched), run FOREGROUND only, keep the auth-key
# custody (0600 STATE_DIR file, shredded), and — the class contract — never
# surface the GrapheneOS-only verbs (fetch/flash/attest/profile) the driver
# refuses fail-closed for a headset.
assert_grep "quest: opening item present"          '^[[:space:]]*quest[[:space:]]+"MDM Quest headset '  "${MENU_SH}"
assert_grep "quest: routed to quest_screen"        '^[[:space:]]*quest\)[[:space:]]+quest_screen '      "${MENU_SH}"
assert_grep "quest: wizard label carries the 4-step quest order" \
    'detect → mdm-enroll → enroll → ingest' "${MENU_SH}"
assert_grep "quest: dispatch case covers the 7 quest verbs" \
    'wizard\|plan\|detect\|mdm-enroll\|enroll\|ingest\|status\)' "${MENU_SH}"
assert_ngrep "quest: no OPT_QUEST_* state"         'OPT_QUEST' "${MENU_SH}"
quest_region="$(sed -n '/^quest_screen() {/,/^}/p' "${MENU_SH}"; sed -n '/^_quest_run() {/,/^}/p' "${MENU_SH}"; sed -n '/^_quest_mdm_settings() {/,/^}/p' "${MENU_SH}"; sed -n '/^_quest_thin_desktop_settings() {/,/^}/p' "${MENU_SH}")"
case "${quest_region}" in
    *'--xr-chat-url'*) _ok ;;
    *) _fail "quest: region extraction vacuous (quest_screen/_quest_run not found)" ;;
esac
printf '%s' "${quest_region}" | grep 'setsid' >/dev/null       && _fail "quest: setsid in quest region (must run foreground)" || _ok
printf '%s' "${quest_region}" | grep 'launch_build' >/dev/null && _fail "quest: launch_build in quest region (must run foreground)" || _ok
printf '%s' "${quest_region}" | grep 'save_conf' >/dev/null    && _fail "quest: save_conf in quest region (state must stay function-local)" || _ok
# class contract: the unsupported verbs are ABSENT from the quest surface — no
# pickable item and no dispatch tag for any of them (the phone screen keeps
# them; the quest screen must never offer what the driver refuses).
for _qverb in fetch flash attest profile rotate-profile-pass remove-profile; do
    printf '%s' "${quest_region}" | grep -E "^[[:space:]]*${_qverb}[[:space:]]+\"" >/dev/null \
        && _fail "quest: unsupported verb '${_qverb}' offered as a menu item" || _ok
done
printf '%s' "${quest_region}" | grep -- '--channel' >/dev/null \
    && _fail "quest: --channel in quest region (no GrapheneOS release channel on a headset)" || _ok
# the class flag rides FIRST after the verb (the Makefile _QUEST_ARGS shape)
printf '%s' "${quest_region}" | grep -F -- '("${verb}" --device-class quest)' >/dev/null \
    && _ok || _fail "quest: _quest_run does not pin --device-class quest first"

# save_conf stays quest-free: a fresh save leaks no quest material.
reset_opts; save_conf
grep -qiE 'quest|headwind|xr_chat' "${CONF_FILE}" && _fail "conf: quest/headwind state leaked into menu.conf" || _ok

# ── _quest_run behavioural checks against the same stub driver ─────────────────
# Fresh capture dir so nothing bleeds between the phone and quest assertions
# (PHONE_STUB_OUT is read by the stub at CHILD runtime).
QUEST_STUB_OUT="${SNAP_MENU_STATE}/quest-stub-out"; mkdir -p "${QUEST_STUB_OUT}"
_PHONE_STUB_OUT_SAVED="${PHONE_STUB_OUT}"
PHONE_STUB_OUT="${QUEST_STUB_OUT}"; export PHONE_STUB_OUT

# all settings set: full deterministic argv — verb first, --device-class quest
# pinned immediately after, shared flags in the _phone_run order (NO --channel),
# management-plane flags next, the thin-desktop set (toggle FIRST, then its
# value knobs), the auth key OFF the argv (0600 file at tail).
QUEST_SECRET='tskey-auth-Qu3st Secret!'
_quest_run enroll "${QUEST_SECRET}" eureka Q1TEST "" "https://hs.example" user \
    /apks/hmdm.apk AABB11 https://hmdm.example xr-fleet https://mesh.example/chat3d \
    yes /apks/moonlight.apk CCDD22 frite,box2.hugmesh.internal </dev/null >/dev/null 2>&1
assert_eq "quest run: argv (class first, options in order, secret off-argv)" \
    "$(head -n -2 "${QUEST_STUB_OUT}/argv")" \
    "$(printf '%s\n' enroll --device-class quest --codename eureka --serial Q1TEST --login-server https://hs.example --role user \
        --headwind-apk /apks/hmdm.apk --headwind-signer-sha256 AABB11 --headwind-url https://hmdm.example \
        --headwind-config xr-fleet --xr-chat-url https://mesh.example/chat3d \
        --thin-desktop --moonlight-apk /apks/moonlight.apk --moonlight-signer-sha256 CCDD22 \
        --thin-desktop-hosts frite,box2.hugmesh.internal)"
grep -qF -- "${QUEST_SECRET}" "${QUEST_STUB_OUT}/argv" && _fail "quest run: auth key leaked onto argv" || _ok
case "$(cat "${QUEST_STUB_OUT}/key-path")" in
    "${SNAP_MENU_STATE}"/phonekey.*) _ok ;;
    *) _fail "quest run: keyfile not under STATE_DIR: $(cat "${QUEST_STUB_OUT}/key-path")" ;;
esac
assert_eq "quest run: keyfile content is the secret" "$(cat "${QUEST_STUB_OUT}/key-content")" "${QUEST_SECRET}"
assert_eq "quest run: keyfile mode 600 at child runtime" "$(cat "${QUEST_STUB_OUT}/key-mode")" "600"
[ -e "$(cat "${QUEST_STUB_OUT}/key-path")" ] && _fail "quest run: keyfile survived (must be shredded)" || _ok

# nothing set: the class flag is the ONLY flag — no empty/bogus flags, no keyfile
rm -f "${QUEST_STUB_OUT}/key-path"
_quest_run status "" "" "" "" "" "" "" "" "" "" "" </dev/null >/dev/null 2>&1
assert_eq "quest run: bare verb argv keeps the class pin" \
    "$(cat "${QUEST_STUB_OUT}/argv")" "$(printf '%s\n' status --device-class quest)"
[ -e "${QUEST_STUB_OUT}/key-path" ] && _fail "quest run: keyfile staged with no auth key" || _ok

# a failing driver must not kill the sourced-menu shell (set -e is absent by design)
PHONE_STUB_RC=7 _quest_run status "" "" "" "" "" "" "" "" "" "" "" </dev/null >/dev/null 2>&1
assert_eq "quest run: nonzero driver rc survives" "$?" "0"
PHONE_STUB_OUT="${_PHONE_STUB_OUT_SAVED}"; export PHONE_STUB_OUT

# ── quest_screen(): drive its OWN choice-to-local-variable case block ───────────
# The phone_screen walk's twin: stub _quest_run (capture argv) and refill the
# ui_* FIFO queue files, then walk quest_screen through every field — device
# (input path: no quest-devices.tsv sits next to the stub driver) -> serial ->
# keys -> server -> authkey -> role -> the Headwind sub-screen (all 4 knobs) ->
# xrchat -> the thin-desktop sub-screen (toggle + all 3 knobs) -> plan -> back —
# proving the case labels mutate the RIGHT locals and land in _quest_run's 16
# positional slots in order.
QUEST_SCREEN_ARGV="${SNAP_MENU_STATE}/quest-screen-argv"
_quest_run() { printf '%s\n' "$@" >"${QUEST_SCREEN_ARGV}"; }
printf '%s\n' device serial keys server authkey role admin \
              mdm hwapk hwsigner hwurl hwconfig back \
              xrchat thin toggle mlapk mlsigner hosts back plan back >"${_UI_MENU_Q}"
printf '%s\n' eureka Q9HEADSET "" "https://hs.example.test" \
              /apks/hmdm.apk AABB11 https://hmdm.example.test xr-fleet \
              "https://mesh.example.test/chat3d" \
              /apks/moonlight.apk CCDD22 "frite,box2.hugmesh.internal" >"${_UI_INPUT_Q}"
printf '%s\n' "tskey-auth-Qu3st Secret!"                                          >"${_UI_PASSWORD_Q}"

quest_screen

expected_quest_argv="$(printf '%s\n' plan "tskey-auth-Qu3st Secret!" eureka Q9HEADSET "" "https://hs.example.test" admin \
    /apks/hmdm.apk AABB11 https://hmdm.example.test xr-fleet "https://mesh.example.test/chat3d" \
    yes /apks/moonlight.apk CCDD22 "frite,box2.hugmesh.internal")"
assert_eq "quest_screen: captured _quest_run argv matches the driven field selections" \
    "$(cat "${QUEST_SCREEN_ARGV}" 2>/dev/null)" "${expected_quest_argv}"
[ -s "${_UI_MENU_Q}" ]     && _bad "quest_screen: ui_menu queue not fully consumed: $(cat "${_UI_MENU_Q}")"     || _ok
[ -s "${_UI_INPUT_Q}" ]    && _bad "quest_screen: ui_input queue not fully consumed: $(cat "${_UI_INPUT_Q}")"   || _ok
[ -s "${_UI_PASSWORD_Q}" ] && _bad "quest_screen: ui_password queue not fully consumed"                          || _ok

# ── mesh-bootstrap: the Tor toggle threads --with-tor into the shared entrypoint ──
# _local_mesh_bootstrap_run shells `python3 -m hugmesh_studio.core.local_mesh_bootstrap`
# with an args array; stub python3 to CAPTURE that argv and prove the tor param (arg 7)
# becomes --with-tor (and only when set), mirroring the --social wiring.
MESH_ARGV_CAP="$(mktemp)"
ui_msg() { :; }                                  # swallow the result dialog
python3() { printf '%s\n' "$@" > "${MESH_ARGV_CAP}"; return 0; }

_local_mesh_bootstrap_run plan test superadmin "" "" "" 1   # tor=1 (7th arg), no social
grep -q -- '--with-tor' "${MESH_ARGV_CAP}" \
    && _ok || { FAIL=$((FAIL+1)); printf 'FAIL mesh-bootstrap tor on: no --with-tor in %s\n' "$(cat "${MESH_ARGV_CAP}")" >&2; }
grep -q -- '--social' "${MESH_ARGV_CAP}" \
    && { FAIL=$((FAIL+1)); printf 'FAIL mesh-bootstrap tor on: unexpected --social\n' >&2; } || _ok

_local_mesh_bootstrap_run plan test superadmin "" "" "" ""   # tor unset -> no --with-tor
grep -q -- '--with-tor' "${MESH_ARGV_CAP}" \
    && { FAIL=$((FAIL+1)); printf 'FAIL mesh-bootstrap tor off: unexpected --with-tor\n' >&2; } || _ok

# ── mesh-bootstrap: per-domain own-Casdoor choice (#47) threads repeatable flags ──
# The optional 8th positional (space-separated own-Casdoor domain names) becomes one
# --own-casdoor-domain per name IN ORDER (the port sequence 8001+ is allocated from
# that order); empty/absent threads NOTHING — the superdomain default stays
# byte-identical (the tor calls above pass 7 args and double as the compat pin).
_local_mesh_bootstrap_run plan test superadmin "" "" "" "" "team.example shop.example"
assert_eq "mesh-bootstrap own-casdoor: one repeatable flag per domain, in order" \
    "$(grep -x -A1 -- '--own-casdoor-domain' "${MESH_ARGV_CAP}" | grep -v -- '^--own-casdoor-domain$' | grep -v -- '^--$')" \
    "$(printf '%s\n' team.example shop.example)"
_local_mesh_bootstrap_run plan test superadmin "" "" "" "" ""
grep -q -- '--own-casdoor-domain' "${MESH_ARGV_CAP}" \
    && _fail "mesh-bootstrap own-casdoor off: unexpected --own-casdoor-domain" || _ok
unset -f python3 ui_msg

# prod `up` runs in the foreground so its "Type 'yes'" prompt is visible
python3() { echo "PROMPT Type 'yes'"; return 0; }
ui_msg() { echo "msg" >>"${SNAP_MENU_STATE}/lm.msgs"; }
PROMPT_OUT="$(_local_mesh_bootstrap_run up prod root 1 example.test "" "" "" 2>&1 </dev/null)"
case "${PROMPT_OUT}" in *"PROMPT Type 'yes'"*) _ok ;; *) _bad "prod up: prompt was captured, not shown" ;; esac
PROMPT_OUT="$(_local_mesh_bootstrap_run plan test root 1 "" "" "" "" 2>&1 </dev/null)"
case "${PROMPT_OUT}" in *PROMPT*) _bad "test plan: output should stay captured for ui_msg" ;; *) _ok ;; esac
unset -f python3 ui_msg
rm -f "${MESH_ARGV_CAP}"

# ── local_mesh_bootstrap_screen(): drive the owncas per-domain question ─────────
# The phone/quest walk's sibling: stub _local_mesh_bootstrap_run (capture argv) and
# refill the ui_* FIFO queues, then walk the FROM-SCRATCH screen through the #47
# two-choice question exactly where a domain is named — own twice, then re-answer
# superdomain for one of them (must REMOVE it — the default threads nothing), then
# plan -> back. Proves the owncas case block mutates the right local and that it
# lands in _local_mesh_bootstrap_run's 8th positional slot.
MESH_SCREEN_ARGV="${SNAP_MENU_STATE}/mesh-bootstrap-screen-argv"
_local_mesh_bootstrap_run() { printf '%s\n' "$@" >"${MESH_SCREEN_ARGV}"; }
printf '%s\n' owncas own owncas own owncas superdomain plan back >"${_UI_MENU_Q}"
printf '%s\n' team.example shop.example shop.example >"${_UI_INPUT_Q}"

local_mesh_bootstrap_screen

expected_mesh_boot_argv="$(printf '%s\n' plan test superadmin "" "" "" "" team.example)"
assert_eq "local_mesh_bootstrap_screen: own domains collect, superdomain re-answer removes" \
    "$(cat "${MESH_SCREEN_ARGV}" 2>/dev/null)" "${expected_mesh_boot_argv}"
[ -s "${_UI_MENU_Q}" ]  && _bad "local_mesh_bootstrap_screen: ui_menu queue not fully consumed: $(cat "${_UI_MENU_Q}")"  || _ok
[ -s "${_UI_INPUT_Q}" ] && _bad "local_mesh_bootstrap_screen: ui_input queue not fully consumed: $(cat "${_UI_INPUT_Q}")" || _ok

# static pin: the two-choice question offers BOTH schema words, in plain language
# (the QT Sign-in column's exact labels — superdomain is marked the default).
assert_grep "mesh-bootstrap owncas: row present"        '^[[:space:]]*owncas[[:space:]]+"Own-Casdoor domains' "${MENU_SH}"
assert_grep "mesh-bootstrap owncas: superdomain choice" 'superdomain "Superdomain Casdoor \(default\)'       "${MENU_SH}"
assert_grep "mesh-bootstrap owncas: own choice"         'own[[:space:]]+"Own Casdoor'                        "${MENU_SH}"

# ── Cloud deploy screen (deploy_screen/_deploy_run) — mirrors the phone block ──
# The deploy track is a NON-BUILD choice (like localmesh/phone): it must never
# touch build_make_cmd, never persist state (no OPT_DEPLOY_*, save_conf
# untouched), and move pasted creds via a chmod-600 mktemp file under STATE_DIR
# (--creds-file) that is shredded after the run.
assert_grep "deploy: opening item present"    '^[[:space:]]*deploy[[:space:]]+"Cloud deploy '        "${MENU_SH}"
assert_grep "deploy: routed to deploy_screen" '^[[:space:]]*deploy\)[[:space:]]+deploy_screen '      "${MENU_SH}"
assert_grep "deploy: apply item present"      '^[[:space:]]*apply[[:space:]]+"APPLY '                "${MENU_SH}"
assert_grep "deploy: destroy item present"    '^[[:space:]]*destroy[[:space:]]+"DESTROY '            "${MENU_SH}"
assert_ngrep "deploy: no OPT_DEPLOY_* state"  'OPT_DEPLOY' "${MENU_SH}"
deploy_region="$(sed -n '/^deploy_screen() {/,/^}/p' "${MENU_SH}"; sed -n '/^_deploy_run() {/,/^}/p' "${MENU_SH}")"
case "${deploy_region}" in
    *'--creds-file'*) _ok ;;
    *) _fail "deploy: region extraction vacuous (deploy_screen/_deploy_run not found)" ;;
esac
printf '%s' "${deploy_region}" | grep 'setsid' >/dev/null         && _fail "deploy: setsid in deploy region (apply/destroy must run foreground)" || _ok
printf '%s' "${deploy_region}" | grep 'launch_build' >/dev/null   && _fail "deploy: launch_build in deploy region (never a build)" || _ok
printf '%s' "${deploy_region}" | grep 'save_conf' >/dev/null      && _fail "deploy: save_conf in deploy region (state must stay function-local)" || _ok
printf '%s' "${deploy_region}" | grep 'build_make_cmd' >/dev/null && _fail "deploy: build_make_cmd in deploy region (never a build)" || _ok
printf '%s' "${deploy_region}" | grep -E 'CD_ASSUME_YES|--yes' >/dev/null && _fail "deploy: confirmation bypass in deploy region" || _ok

# save_conf stays deploy-free: a fresh save leaks no deploy/creds material.
reset_opts; save_conf
grep -qiE 'deploy|creds' "${CONF_FILE}" && _fail "conf: deploy/creds state leaked into menu.conf" || _ok

# ── _deploy_run behavioural checks against a stub driver ───────────────────────
# _deploy_run shells the shared Qt-free entrypoint (python3 -m
# hugmesh_studio.core.cloud_deploy), which resolves the DRIVER through the
# SNAP_CLOUD_DEPLOY_CMD env seam — stub it to record the DRIVER argv and, at
# CHILD runtime, the --creds-file's content + mode, proving pasted creds travel
# by 0600 file only and are shredded afterwards (the phone-stub twin).
CD_STUB_OUT="${SNAP_MENU_STATE}/deploy-stub-out"; mkdir -p "${CD_STUB_OUT}"
export CD_STUB_OUT
SNAP_CLOUD_DEPLOY_CMD="${SNAP_MENU_STATE}/stub-cloud-deploy.sh"
export SNAP_CLOUD_DEPLOY_CMD
cat >"${SNAP_CLOUD_DEPLOY_CMD}" <<'EOSTUB'
#!/usr/bin/env bash
printf '%s\n' "$@" >"${CD_STUB_OUT:?}/argv"
prev=""
for a in "$@"; do
    if [ "${prev}" = "--creds-file" ]; then
        cat -- "${a}" >"${CD_STUB_OUT}/creds-content" 2>/dev/null
        stat -c '%a' -- "${a}" >"${CD_STUB_OUT}/creds-mode" 2>/dev/null
        printf '%s' "${a}" >"${CD_STUB_OUT}/creds-path"
    fi
    prev="${a}"
done
exit "${CD_STUB_RC:-0}"
EOSTUB
chmod +x "${SNAP_CLOUD_DEPLOY_CMD}"
ui_msg() { :; }                                  # swallow the result dialog

# all settings set, creds PASTED: full deterministic driver argv in the pinned
# flag order, the pasted secret OFF the argv (a 0600 STATE_DIR temp file rides
# --creds-file instead) and shredded after the run.
DEPLOY_SECRET='aws_secret_access_key = Sup3r Secret!'
_deploy_run plan aws-ec2 /tmp/node.qcow2 acme.example eu-central-1 "" "${DEPLOY_SECRET}" /tmp/cd-out /tmp </dev/null 2>/dev/null
assert_eq "deploy run: driver argv (verb first, flags in pinned order, secret off-argv)" \
    "$(head -n 9 "${CD_STUB_OUT}/argv")" \
    "$(printf '%s\n' plan --provider aws-ec2 --image /tmp/node.qcow2 --domain acme.example --region eu-central-1)"
grep -qF -- "${DEPLOY_SECRET}" "${CD_STUB_OUT}/argv" && _fail "deploy run: creds leaked onto argv" || _ok
case "$(cat "${CD_STUB_OUT}/creds-path")" in
    "${SNAP_MENU_STATE}"/deploycreds.*) _ok ;;
    *) _fail "deploy run: creds file not under STATE_DIR: $(cat "${CD_STUB_OUT}/creds-path")" ;;
esac
assert_eq "deploy run: creds file content is the secret" "$(cat "${CD_STUB_OUT}/creds-content")" "${DEPLOY_SECRET}"
assert_eq "deploy run: creds file mode 600 at child runtime" "$(cat "${CD_STUB_OUT}/creds-mode")" "600"
[ -e "$(cat "${CD_STUB_OUT}/creds-path")" ] && _fail "deploy run: creds file survived (must be shredded)" || _ok
# the --creds-file pair sits between --region and --out-dir (the pinned order),
# then --out-dir/--keys-dir close the tail.
argv_tail="$(tail -n 6 "${CD_STUB_OUT}/argv")"
case "${argv_tail}" in
    "--creds-file"*"--out-dir"*"/tmp/cd-out"*) _ok ;;
    *) _fail "deploy run: tail not --creds-file … --out-dir …: ${argv_tail}" ;;
esac

# nothing set: bare verb only — no empty/bogus flags, no --creds-file
_deploy_run status "" "" "" "" "" "" "" "" </dev/null 2>/dev/null
assert_eq "deploy run: bare verb argv" "$(cat "${CD_STUB_OUT}/argv")" "status"

# creds-FILE mode: the operator's path threads verbatim; nothing staged, nothing
# shredded (custody stays with the operator's own 0600 file).
rm -f "${CD_STUB_OUT}/creds-path"
printf '%s' 'k=v' >"${SNAP_MENU_STATE}/op-creds"; chmod 600 "${SNAP_MENU_STATE}/op-creds"
_deploy_run status generic-qcow2 "" "" "" "${SNAP_MENU_STATE}/op-creds" "" "" "" </dev/null 2>/dev/null
assert_eq "deploy run: creds-file path argv" "$(cat "${CD_STUB_OUT}/argv")" \
    "$(printf '%s\n' status --provider generic-qcow2 --creds-file "${SNAP_MENU_STATE}/op-creds")"
[ -f "${SNAP_MENU_STATE}/op-creds" ] && _ok || _fail "deploy run: operator creds file was destroyed (must be left alone)"
grep -qF -- 'k=v' "${CD_STUB_OUT}/argv" && _fail "deploy run: creds-file VALUE leaked onto argv" || _ok

# a failing driver must not kill the sourced-menu shell (set -e is absent by design)
CD_STUB_RC=7 _deploy_run status "" "" "" "" "" "" "" "" </dev/null 2>/dev/null
assert_eq "deploy run: nonzero driver rc survives" "$?" "0"
unset -f ui_msg

# ── menu-correctness: free-text quoting, dropped-option warnings, fleet axes,
# Clean-during-build refusal, prod prompt visibility ──────────────────────────
# Free text with spaces / metacharacters must survive as ONE shell word: eval the
# composed STANDALONE_FLAGS / IMG_FLAGS the way the recipe expands it and compare
# the argv, and prove a `$(touch ...)` payload is never executed.
_argv_of() { # _argv_of STRING -> NUL-free newline list of shell words
    local -a w; eval "w=(${1})"; printf '%s\n' "${w[@]}"
}
_val() { local e; for e in "${RUN_MAKE[@]}"; do case "${e}" in "$1="*) printf '%s' "${e#"$1="}"; return ;; esac; done; }
PWN="${SNAP_MENU_STATE}/pwned"
reset_opts
OPT_SA_MEDIA_LABEL="my label" OPT_BR_WALLPAPER="/tmp/my wall \$(touch ${PWN}).png" OPT_HOME_DEVICE='LABEL=a b'
OPT_DISTDIR="/srv/dist files"
build_make_cmd x86-standalone-thick "t" 1 2>/dev/null
got="$(_argv_of "$(_val STANDALONE_FLAGS)")"
case "${got}" in *$'\n'"my label"$'\n'*) _ok ;; *) _bad "quote: media label with space split" ;; esac
case "${got}" in *$'\n'"/tmp/my wall \$(touch ${PWN}).png"$'\n'*) _ok ;; *) _bad "quote: wallpaper not one literal word" ;; esac
case "${got}" in *$'\n'"LABEL=a b") _ok ;; *) _bad "quote: home-device split" ;; esac
[ ! -e "${PWN}" ] && _ok || _bad "quote: command substitution was EXECUTED"
got="$(_argv_of "$(_val IMG_FLAGS)")"
case "${got}" in *$'\n'"/srv/dist files") _ok ;; *) _bad "quote: distdir with space split" ;; esac
reset_opts; OPT_IDP=oidc OPT_IDP_ISSUER='https://i"x $(touch '"${PWN}"')' OPT_IDP_CLIENT_ID=cid
build_make_cmd x86-backend "t" 1 2>/dev/null
got="$(_argv_of "$(_val STANDALONE_FLAGS)")"
case "${got}" in *$'\n''https://i"x $(touch '"${PWN}"')'$'\n'*) _ok ;; *) _bad "quote: idp issuer not literal" ;; esac
[ ! -e "${PWN}" ] && _ok || _bad "quote: idp issuer substitution EXECUTED"

# options dropped on non-x86 targets warn before launch
reset_opts; OPT_SERVICES="games" OPT_TOR_ONION=yes
warns="$(build_make_cmd rpi-desktop "t" 1 2>&1 >/dev/null)"
case "${warns}" in *optional-services*tor*|*tor*optional-services*) _ok ;; *) _bad "drop-warn: rpi-desktop silent (${warns})" ;; esac
warns="$(build_make_cmd x86-backend "t" 1 2>&1 >/dev/null)"
case "${warns}" in *"x86-only"*) _bad "drop-warn: x86 target warned spuriously" ;; *) _ok ;; esac
reset_opts; OPT_EXTRA_FLAGS="--foo"
warns="$(build_make_cmd build-all "t" 1 2>&1 >/dev/null)"
case "${warns}" in *"Extra builder flags"*) _ok ;; *) _bad "drop-warn: build-all dropped extra flags silently" ;; esac
reset_opts; OPT_IDP=casdoor OPT_DISTDIR=""
warns="$(build_make_cmd rpi-desktop "t" 1 2>&1 >/dev/null)"
[ -z "${warns}" ] && _ok || _bad "drop-warn: warned with nothing set (${warns})"

# fleet build threads the per-platform axes chosen on the single-role screens
reset_opts; OPT_JETSON_FLEET=yes OPT_JETSON_BOARD=orin-nx-8gb OPT_JETSON_KFLAVOR=l4t
OPT_FRITE_FLEET=yes OPT_FRITE_BOARD=le-potato OPT_ORANGEPI5_FLEET=yes OPT_ORANGEPI5_BOARD=orange-pi-5
build_make_cmd build-all "t" 1 2>/dev/null
assert_has "fleet: jetson board" "JETSON_BOARD=orin-nx-8gb"
assert_has "fleet: jetson kernel" "JETSON_KERNEL_FLAVOR=l4t"
assert_has "fleet: frite board" "FRITE_BOARD=le-potato"
assert_has "fleet: orangepi5 board" "ORANGEPI5_BOARD=orange-pi-5"
reset_opts; OPT_IDP=casdoor OPT_DISTDIR=""
build_make_cmd build-all "t" 1 2>/dev/null
assert_not "fleet: no jetson axes when fleet off" "JETSON_BOARD="

# Clean refuses while a build is alive
CLEAN_LOG="${SNAP_MENU_STATE}/clean.log"; : >"${CLEAN_LOG}"
ui_yesno() { echo "yesno" >>"${CLEAN_LOG}"; return 0; }
ui_msg()   { echo "msg:$2" >>"${CLEAN_LOG}"; }
make()     { echo "make $*" >>"${CLEAN_LOG}"; }
menu_build_alive() { return 0; }
foreign_build_pid() { :; }
clean_screen
grep -q '^make' "${CLEAN_LOG}" && _bad "clean: ran make clean under a live build" || _ok
grep -q 'msg:A build is running' "${CLEAN_LOG}" && _ok || _bad "clean: no refusal message"
menu_build_alive() { return 1; }
clean_screen
grep -q '^make clean' "${CLEAN_LOG}" && _ok || _bad "clean: did not clean when idle"
unset -f make menu_build_alive foreign_build_pid ui_yesno ui_msg


# _word keeps a typed leading "~/" working (it reached the shell unquoted before).
_got="$(HOME=/home/u _word '~/wall.png')"
[ "${_got}" = "/home/u/wall.png" ] && _ok || _bad "_word: ~/wall.png -> ${_got}"
_got="$(HOME='/home/my user' _word '~/a b.png')"
[ "${_got}" = '"/home/my user/a b.png"' ] && _ok || _bad "_word: ~ with spaces -> ${_got}"

# ── standalone login password: typed twice, and REQUIRED to build ─────────────
# The 2026-10-30 standalone image could not be logged in to with the password the
# operator typed. Two menu-side holes fed that: a single masked entry (a typo is
# baked in silently) and "blank = random one-time at first boot", whose banner
# OpenRC's `local` service discards. ui_password_confirmed asks twice and keeps the
# old value on a mismatch; the standalone screen refuses to build with no password.
PW_LOG="${SNAP_MENU_STATE}/pw.log"; : >"${PW_LOG}"
_UI_PASSWORD_Q="${SNAP_MENU_STATE}/ui-password2.q"
ui_password() { _q_pop "${_UI_PASSWORD_Q}"; }
ui_msg()      { echo "msg:$1:$2" >>"${PW_LOG}"; }
printf '%s\n' "s3cret pw" "s3cret pw" >"${_UI_PASSWORD_Q}"
assert_eq "confirmed password: matching pair is accepted" \
    "$(ui_password_confirmed T X old)" "s3cret pw"
printf '%s\n' "s3cret pw" "s3cret pq" >"${_UI_PASSWORD_Q}"
assert_eq "confirmed password: a mismatch keeps the previous value" \
    "$(ui_password_confirmed T X old)" "old"
grep -q 'did not match' "${PW_LOG}" && _ok || _bad "confirmed password: mismatch not reported"
# the standalone screen's password item goes through the confirmed prompt
grep -F 'pass)    SA_LOCAL_PASS="$(ui_password_confirmed ' "${MENU_SH}" >/dev/null \
    && _ok || _bad "standalone_screen: Local password is not typed twice"
grep -F 'pass) ARM_LOCAL_PASS="$(ui_password_confirmed ' "${MENU_SH}" >/dev/null \
    && _ok || _bad "arm_secrets_prompt: Local password is not typed twice"
# build with NO password: refused, nothing launched
LAUNCHED="${SNAP_MENU_STATE}/launched"; rm -f "${LAUNCHED}"
launch_build() { echo launched >"${LAUNCHED}"; }
save_conf() { :; }
reset_opts; SA_LOCAL_PASS=""
printf '%s\n' build back >"${_UI_MENU_Q}"
standalone_screen standalone-unaffiliated >/dev/null 2>&1
[ -e "${LAUNCHED}" ] && _bad "standalone_screen: built with NO login password" || _ok
grep -q 'msg:Login required' "${PW_LOG}" && _ok || _bad "standalone_screen: no 'Login required' refusal shown"
# ...and with one: it builds
reset_opts; SA_LOCAL_PASS="s3cret pw"; rm -f "${LAUNCHED}"
printf '%s\n' build >"${_UI_MENU_Q}"
standalone_screen standalone-unaffiliated >/dev/null 2>&1
[ -e "${LAUNCHED}" ] && _ok || _bad "standalone_screen: refused to build WITH a password set"
# ── desktop arm_secrets_prompt: a blank login password is refused ─────────────
# rpi5/jetson desktop, frite (with a desktop), orangepi5 and orangepi4-lts boot to a
# graphical greeter; their local account is the login on every image, so "done"
# with no password asks to go back, and "No" means do not build (rc 1).
ui_yesno() { _q_pop "${_UI_YESNO_Q}"; [ "$(cat "${SNAP_MENU_STATE}/yn")" = y ]; }
_UI_YESNO_Q="${SNAP_MENU_STATE}/yesno.q"; : >"${_UI_YESNO_Q}"
reset_opts; ARM_LOCAL_PASS=""; : >"${PW_LOG}"; echo n >"${SNAP_MENU_STATE}/yn"
printf '%s\n' done >"${_UI_MENU_Q}"
if arm_secrets_prompt "Pi desktop (rpi5)" required >/dev/null 2>&1; then
    _bad "arm_secrets_prompt required: accepted a blank login password"
else _ok; fi
grep -q 'msg:Login required' "${PW_LOG}" && _ok || _bad "arm_secrets_prompt required: no 'Login required' refusal shown"
# ...going back and setting it builds
reset_opts; ARM_LOCAL_PASS=""; echo y >"${SNAP_MENU_STATE}/yn"
printf '%s\n' done pass done >"${_UI_MENU_Q}"
printf '%s\n' "s3cret pw" "s3cret pw" >"${_UI_PASSWORD_Q}"
arm_secrets_prompt "Pi desktop (rpi5)" required >/dev/null 2>&1 \
    && [ "${ARM_LOCAL_PASS}" = "s3cret pw" ] && _ok || _bad "arm_secrets_prompt required: set-then-done did not return 0 with the password"
# a headless appliance keeps blank = console one-time password
reset_opts; ARM_LOCAL_PASS=""; printf '%s\n' done >"${_UI_MENU_Q}"
arm_secrets_prompt "Orange Pi Zero 2 headless appliance" >/dev/null 2>&1 && _ok \
    || _bad "arm_secrets_prompt (appliance): refused a blank password"
# every desktop caller passes 'required'; the appliances do not
for lbl in '"Pi ${role} (${OPT_RPI_BOARD})" required' '"Jetson ${role} (${OPT_JETSON_BOARD})" required' \
           '"Orange Pi 5 ${board}" required' '"Orange Pi 4 LTS light desktop" required' '"Frite ${board}" required'; do
    grep -qF "arm_secrets_prompt ${lbl} || return 0" "${MENU_SH}" && _ok || _bad "desktop caller not required: ${lbl}"
done
grep -qE 'arm_secrets_prompt "Orange Pi Zero 2 headless appliance" *(required)' "${MENU_SH}" \
    && _bad "appliance caller requires a password" || _ok
unset -f ui_yesno

# ── Jetson kernel flavour: l4t is LISTED with its reason, never SELECTED ───────
# build-jetson-stage4.sh exits 1 on --kernel-flavor l4t by design, so no menu path
# may set OPT_JETSON_KFLAVOR=l4t: the row carries a non-flavour tag and choosing it
# only explains why. A stale menu.conf naming l4t falls back to mainline on load.
KM_TAGS="${SNAP_MENU_STATE}/km.tags"; KM_ITEMS="${SNAP_MENU_STATE}/km.items"; KM_MSGS="${SNAP_MENU_STATE}/km.msgs"
: >"${KM_TAGS}"; : >"${KM_ITEMS}"; : >"${KM_MSGS}"
ui_menu() {
    shift 2
    while [ "$#" -ge 2 ]; do printf '%s\n' "$1" >>"${KM_TAGS}"; printf '%s\n' "$2" >>"${KM_ITEMS}"; shift 2; done
    _q_pop "${_UI_MENU_Q}"
}
ui_msg() { printf 'msg:%s:%s\n' "$1" "$2" >>"${KM_MSGS}"; }
reset_opts; OPT_JETSON_KFLAVOR=mainline
printf '%s\n' l4t-not-offered mainline >"${_UI_MENU_Q}"
jetson_kernel_menu && [ "${OPT_JETSON_KFLAVOR}" = mainline ] && _ok \
    || _bad "jetson_kernel_menu: picking the l4t row then mainline did not end on mainline"
grep -qx 'l4t' "${KM_TAGS}" && _bad "jetson_kernel_menu: 'l4t' is a selectable menu tag" || _ok
grep -q '^l4t .*not offered' "${KM_ITEMS}" && _ok || _bad "jetson_kernel_menu: the l4t row is not listed as not offered"
grep -qF "msg:l4t is not offered:l4t ${JETSON_L4T_REASON:-<unset>}" "${KM_MSGS}" && _ok \
    || _bad "jetson_kernel_menu: choosing the l4t row did not show its reason"
case "${JETSON_L4T_REASON:-}" in *"exits non-zero"*TEGRAFLASH.md*) _ok ;; *) _bad "JETSON_L4T_REASON lost its reason: ${JETSON_L4T_REASON:-<unset>}" ;; esac
# a stale tag that IS the flavour name still cannot set it
reset_opts; OPT_JETSON_KFLAVOR=mainline; printf '%s\n' l4t >"${_UI_MENU_Q}"
jetson_kernel_menu; [ "${OPT_JETSON_KFLAVOR}" = mainline ] && _ok || _bad "jetson_kernel_menu: a raw 'l4t' answer set the flavour"
[ -s "${_UI_MENU_Q}" ] && _bad "jetson_kernel_menu: ui_menu queue not consumed: $(cat "${_UI_MENU_Q}")" || _ok
# the jetson screen asks through jetson_kernel_menu, and no other line can assign l4t
grep -qE '^ *jetson_kernel_menu \|\| return 0$' "${MENU_SH}" && _ok || _bad "jetson screen no longer asks via jetson_kernel_menu"
grep -E 'OPT_JETSON_KFLAVOR="?\$|OPT_JETSON_KFLAVOR="?l4t' "${MENU_SH}" | grep -vE '^[[:space:]]*#' >/dev/null \
    && _bad "build-menu.sh assigns OPT_JETSON_KFLAVOR from a variable or to l4t" || _ok
# a saved menu.conf from before keeps l4t; loading it must fall back to mainline
KM_STATE="$(mktemp -d)"; printf 'OPT_JETSON_KFLAVOR=l4t\n' >"${KM_STATE}/menu.conf"
_km_loaded="$(SNAP_MENU_STATE="${KM_STATE}" NO_TUI=1 bash -c 'source "$1" >/dev/null 2>&1; printf %s "${OPT_JETSON_KFLAVOR}"' _ "${MENU_SH}")"
rm -rf "${KM_STATE}"
assert_eq "menu.conf with l4t loads as mainline" "${_km_loaded}" "mainline"
unset -f ui_menu

unset -f launch_build save_conf ui_msg ui_password

# ── NO_COLOR (https://no-color.org) and a clean exit with no TTY at all ─────────
# Both checks need a REAL pty: `-t 2` is false under the test harness's own
# redirected stderr, which would make every color/no-color case look identical.
# python3's pty module drives one, the same technique tests/go-live/test-onion-
# refuse.sh uses for its CLI leg.
if python3 -c 'import pty' 2>/dev/null; then
    _pty_source_color() {
        # $1: extra env assignments (e.g. "NO_COLOR=1"); prints C_RED as seen right
        # after sourcing build-menu.sh on a real pty.
        python3 - "$1" "${MENU_SH}" <<'EOPTY'
import os, pty, sys, time
env_extra, menu_sh = sys.argv[1], sys.argv[2]
pid, fd = pty.fork()
if pid == 0:
    # stdout only, NEVER stderr: build-menu.sh reads `-t 2` to decide on colour, so
    # redirecting fd 2 away from the pty here would make every case look the same.
    os.execvp("bash", ["bash", "-c",
        f'{env_extra} NO_TUI=1 source "{menu_sh}" >/dev/null; printf "COLOR=[%s]" "$C_RED"'])
out = b""
deadline = time.time() + 5
while time.time() < deadline:
    try:
        out += os.read(fd, 4096)
    except OSError:
        break
    if b"COLOR=[" in out and out.rstrip().endswith(b"]"):
        break
try:
    os.waitpid(pid, 0)
except ChildProcessError:
    pass
sys.stdout.write(out.decode(errors="replace"))
EOPTY
    }
    _plain="$(_pty_source_color "")"
    _nocolor_set="$(_pty_source_color "NO_COLOR=1")"
    _nocolor_empty="$(_pty_source_color "NO_COLOR=")"
    case "${_plain}" in
        *'COLOR=['$'\033''[31m]') _ok ;;
        *) _bad "NO_COLOR: on a real tty with NO_COLOR unset, C_RED must be the escape (got: ${_plain})" ;;
    esac
    case "${_nocolor_set}" in
        *'COLOR=[]') _ok ;;
        *) _bad "NO_COLOR=1 must blank C_RED even on a real tty (got: ${_nocolor_set})" ;;
    esac
    case "${_nocolor_empty}" in
        *'COLOR=[]') _ok ;;
        *) _bad "NO_COLOR= (set but empty) must still blank C_RED (got: ${_nocolor_empty})" ;;
    esac
else
    printf 'SKIP NO_COLOR checks: python3 lacks the pty module\n' >&2
fi

# No controlling terminal at ALL (setsid, piped stdin): the text-fallback main menu
# must exit 0 with its own warning line, never bash's raw "/dev/tty: No such device
# or address" and never a busy loop. `setsid` detaches the controlling terminal even
# though this test's own stdin/stdout may still be a tty.
if command -v setsid >/dev/null 2>&1; then
    _notty_out="$(SNAP_MENU_STATE="$(mktemp -d)" NO_TUI=1 timeout 10 setsid bash "${MENU_SH}" </dev/null 2>&1)"
    _notty_rc=$?
    assert_eq "no-tty: build-menu.sh exits 0 (never hangs, never busy-loops)" "${_notty_rc}" "0"
    case "${_notty_out}" in
        *'No such device or address'*) _bad "no-tty: a raw bash I/O error leaked instead of our own message: ${_notty_out}" ;;
        *) _ok ;;
    esac
    assert_grep_str() { printf '%s\n' "$2" | grep -E -- "$3" >/dev/null && _ok || _bad "$1: missing /$3/ in: $2"; }
    assert_grep_str "no-tty: a clear message explains the exit" "${_notty_out}" 'no interactive terminal'
else
    printf 'SKIP no-tty clean-exit check: setsid not available\n' >&2
fi

for _d in "${REPO_DIR}"/.hugmesh-secrets/login.*; do
    [ -d "${_d}" ] || continue
    printf '%s\n' "${_SECRETS_BEFORE}" | grep -xF "${_d}" >/dev/null || rm -rf -- "${_d}"
done
[ "${_SECRETS_PREEXISTED}" = no ] && rmdir "${REPO_DIR}/.hugmesh-secrets" 2>/dev/null

printf '\n%d passed, %d failed\n' "${PASS}" "${FAIL}"
[ "${FAIL}" -eq 0 ]
