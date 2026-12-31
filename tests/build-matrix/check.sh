#!/usr/bin/env bash
# check.sh — full-matrix verification: EVERY image option buildable in EVERY channel.
#
# Walks tests/build-matrix/matrix.tsv (the canonical (platform, role, env, board,
# flavor, desktop) cell list) and, for every row, proves all five build channels
# agree on the cell:
#
#   CLI   invoke the builder with --print-plan + the row's flags; assert exit 0
#         and PLAN_ROLE/PLAN_ENV (+ PLAN_BOARD/PLAN_FLAVOR/PLAN_DESKTOP where the
#         platform has those axes) match the row.
#   MAKE  `make -n <target> NATIVE=1 ENV=<env> ...` must resolve and its recipe
#         must invoke the right builder with the row's --role/--env/axis flags.
#   MENU  source scripts/build-menu.sh (NO_TUI, isolated SNAP_MENU_STATE), set the
#         row's OPT_*, call build_make_cmd; assert the composed make argv targets
#         the right make target with ENV= (+ FRITE_* / JETSON_BOARD for the
#         platform axes).
#   GUI   write a config JSON for the row; `python3 -m hugmesh_studio
#         --print-command` (headless, Qt-free) must emit a command containing the
#         right builder + role/axes + env.
#   JOB   extract docker/build-image.sh's resolve_build_target() (the admin
#         web-UI k8s-Job worker's HARDWARE_CLASS role whitelists) and assert the
#         row's cell resolves to the right platform/role/axes — statically;
#         docker/k8s are never invoked.
#
# Plus NEGATIVE checks: invalid roles / boards / envs, an x86-only flag on the
# rpi5 builder and bogus job-worker HARDWARE_CLASS tokens must all FAIL
# (exit != 0 / a rejected resolve).
#
# Plus GUI FLAG-THREADING probes (GUITHR — the GUI channel's MENUTHR): every
# option field threads config-JSON -> --print-command -> the REAL builder's
# --print-plan acceptance (+ PLAN_* facts), GUI GATING probes (x86-only fields
# on ARM configs must emit NOTHING; jetson encrypt/standalone must hard-fail),
# and the builder-flag COVERAGE differ (tests/build-matrix/flag-coverage.sh):
# every parsed builder flag fielded or documented, every emitted flag parsed.
#
# Everything is dry-run (--print-plan / make -n / command printing / static
# parsing) — no root, no writes outside mktemp, CI-friendly (< ~2 min).
#
#   bash tests/build-matrix/check.sh        # or: make matrix-check
set -u
# ENV=prod refuses to plan without a release to pin images to (#1601). No check here depends
# on which release it is, so give the prod cells a well-formed one.
export RELEASE_TAG="${RELEASE_TAG:-0.5.0-beta.1}"

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${TEST_DIR}/../.." && pwd)"
MATRIX="${TEST_DIR}/matrix.tsv"
PYTHON="${PYTHON:-python3}"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

cd "${REPO_DIR}"

# per-channel pass/fail counters
CLI_PASS=0;  CLI_FAIL=0
MAKE_PASS=0; MAKE_FAIL=0
MENU_PASS=0; MENU_FAIL=0
GUI_PASS=0;  GUI_FAIL=0
JOB_PASS=0;  JOB_FAIL=0
THR_PASS=0;  THR_FAIL=0
NEG_PASS=0;  NEG_FAIL=0
CAT_PASS=0;  CAT_FAIL=0

# Every FAIL headline is ALSO accumulated here and re-printed on stdout by the
# verdict block at the very end of the run. WHY (hugmesh/hugmesh-generator#408):
# these lines only ever went to stderr, so a combined `2>&1` capture put them ABOVE
# ~1300 lines of PASS and a tailed run showed an unbroken wall of green. Three
# separate reports called this suite green while it was exiting 1.
FAIL_LINES=""
_fail() { # _fail CHANNEL ROW REASON [OUTPUT-FILE]
    printf 'FAIL [%s] %s — %s\n' "$1" "$2" "$3" >&2
    FAIL_LINES="${FAIL_LINES}$(printf 'FAIL [%s] %s — %s' "$1" "$2" "$3")
"
    [ -n "${4:-}" ] && [ -s "${4:-}" ] && sed 's/^/    | /' "$4" | tail -n 6 >&2
    return 0
}

# _fail_line is the same accounting for a headline SOMEONE ELSE already worded — a
# delegate script's own "  FAIL …" lines, a child channel's "JOB FAIL …", a bucket
# that echoes its own text. Those used to be written straight to stderr, so they were
# counted into a bucket's FAIL total but never reached FAIL_LINES, and the verdict
# block printed a FAILURES header with NOTHING under it (measured: breaking a TAXO
# golden label emitted 3 stderr FAIL lines and an empty stdout FAILURES section).
# That is the SAME defect #408 is about, one layer in, so every such site now routes
# through here. Accepts one argument that may hold several newline-separated lines;
# an empty argument is a no-op so `_fail_line "$(grep … || true)"` is safe.
_fail_line() { # _fail_line HEADLINE[\nHEADLINE…]
    [ -n "${1:-}" ] || return 0
    printf '%s\n' "$1" >&2
    FAIL_LINES="${FAIL_LINES}$1
"
    return 0
}

# builder script per platform
builder_for() {
    case "$1" in
        rpi5)      echo build-rpi5-stage4.sh ;;
        x86)       echo build-x86-host-stage4.sh ;;
        frite)     echo build-frite-stage4.sh ;;
        jetson)    echo build-jetson-stage4.sh ;;
        orangepi5) echo build-orangepi5-stage4.sh ;;
        orangepizero2) echo build-orangepi-zero2-stage4.sh ;;
        orangepizero2w) echo build-orangepi-zero2w-stage4.sh ;;
        orangepizero3) echo build-orangepi-zero3-stage4.sh ;;
        orangepi3-lts) echo build-orangepi3-lts-stage4.sh ;;
        orangepi4-lts) echo build-orangepi4-lts-stage4.sh ;;
        *)      return 1 ;;
    esac
}

# ── cluster NODE rows on the Pi / Orange Pi boards (Orange Pi: EXPERIMENTAL) ─────
# matrix.tsv has no RAM column: an omnibus row on rpi5/orangepi5 is probed with the
# smallest RAM omnibus accepts (MATRIX_OMNIBUS_RAM_GB), the --ram-gb every channel must
# then carry. An Orange Pi row whose role is a cluster node role is a NODE row
# (installer flavor, --role); its desktop rows keep role "desktop" and are unchanged.
MATRIX_OMNIBUS_RAM_GB=16
is_opi_node_row() { # platform role
    case "$1" in orangepi5|orangepi4-lts) ;; *) return 1 ;; esac
    case "$2" in pki|backend|frontend|omnibus) return 0 ;; esac
    return 1
}
row_ram_gb() { # platform role -> the RAM a row is probed with ("" = not stated)
    case "$1:$2" in
        rpi5:omnibus|orangepi5:omnibus) printf '%s' "${MATRIX_OMNIBUS_RAM_GB}" ;;
    esac
}

# ── channel 1: CLI — builder --print-plan ───────────────────────────────────────
check_cli() { # platform role env board flavor desktop
    local platform="$1" role="$2" env="$3" board="$4" flavor="$5" desktop="$6"
    local row="cli ${platform}/${role}/${env}${board:+ board=${board}}${flavor:+ flavor=${flavor}}${desktop:+ desktop=${desktop}}"
    local builder out="${TMP_DIR}/cli.out" args=()
    builder="$(builder_for "${platform}")"
    # standalone-shaped matrix rows encode the ARM standalone-posture JOB-channel
    # HARDWARE_CLASS grammar (docker/build-image.sh's header comment): rpi5's
    # "standalone-desktop" role and frite/orangepi5/orangepizero2's "standalone"
    # flavor are JOB-channel-ONLY tokens, not real builder vocabulary (the
    # builders only ever take --role desktop / --flavor installer plus a
    # SEPARATE --standalone flag) — translate them into the REAL invocation
    # here and assert against the REAL resolved plan values, never the raw
    # HARDWARE_CLASS-shaped token (which the real builder would reject).
    local want_role="${role}" want_flavor="${flavor}" standalone_probe=false
    if [ "${platform}" = rpi5 ] && [ "${role}" = standalone-desktop ]; then
        want_role="desktop"
        standalone_probe=true
    fi
    if { [ "${platform}" = frite ] || [ "${platform}" = orangepi5 ] || [ "${platform}" = orangepizero2 ] || [ "${platform}" = orangepizero2w ] || [ "${platform}" = orangepizero3 ] || [ "${platform}" = orangepi3-lts ] || [ "${platform}" = orangepi4-lts ]; } \
       && [ "${flavor}" = standalone ]; then
        want_flavor="installer"
        standalone_probe=true
    fi
    case "${platform}" in
        frite)     args=(--board "${board}" --flavor "${want_flavor}" --desktop "${desktop}") ;;
        jetson)    args=(--role "${role}" --board "${board}") ;;
        rpi5)      args=(--role "${want_role}"); [ -n "${board}" ] && args+=(--board "${board}") ;;
        orangepi5) if is_opi_node_row "${platform}" "${role}"; then
                       args=(--board "${board}" --role "${role}")
                   else
                       args=(--board "${board}" --flavor "${want_flavor}")
                   fi ;;
        orangepi4-lts) if is_opi_node_row "${platform}" "${role}"; then
                           args=(--role "${role}")
                       else
                           args=(--flavor "${want_flavor}")
                       fi ;;
        orangepizero2|orangepizero2w|orangepizero3|orangepi3-lts) args=(--flavor "${want_flavor}") ;;
        *)      args=(--role "${role}") ;;
    esac
    local ram
    ram="$(row_ram_gb "${platform}" "${role}")"
    [ -n "${ram}" ] && args+=(--ram-gb "${ram}")
    if ${standalone_probe}; then
        args+=(--standalone --local-user matrixprobe)
    fi
    args+=(--env "${env}" --print-plan)
    if ! "./${builder}" "${args[@]}" >"${out}" 2>&1; then
        _fail CLI "${row}" "builder exited non-zero" "${out}"; CLI_FAIL=$((CLI_FAIL+1)); return
    fi
    local miss=""
    grep -qx "PLAN_BUILDER=${builder}"  "${out}" || miss+=" PLAN_BUILDER=${builder}"
    grep -qx "PLAN_ROLE=${want_role}"   "${out}" || miss+=" PLAN_ROLE=${want_role}"
    grep -qx "PLAN_ENV=${env}"          "${out}" || miss+=" PLAN_ENV=${env}"
    if ${standalone_probe}; then
        grep -qx "PLAN_STANDALONE=true" "${out}" || miss+=" PLAN_STANDALONE=true"
    fi
    if [ "${platform}" = frite ]; then
        grep -qx "PLAN_BOARD=${board}"     "${out}" || miss+=" PLAN_BOARD=${board}"
        grep -qx "PLAN_FLAVOR=${want_flavor}"   "${out}" || miss+=" PLAN_FLAVOR=${want_flavor}"
        grep -qx "PLAN_DESKTOP=${desktop}" "${out}" || miss+=" PLAN_DESKTOP=${desktop}"
    fi
    if [ "${platform}" = jetson ]; then
        grep -qx "PLAN_BOARD=${board}" "${out}" || miss+=" PLAN_BOARD=${board}"
    fi
    if [ "${platform}" = rpi5 ] && [ -n "${board}" ]; then
        # rpi5 has NO dedicated PLAN_BOARD key (reuses PLAN_PLATFORM so the
        # DEFAULT board's --print-plan output stays byte-identical to before
        # this axis existed — see build-rpi5-stage4.sh's Phase 6 commit message).
        grep -qx "PLAN_PLATFORM=${board}" "${out}" || miss+=" PLAN_PLATFORM=${board}"
    fi
    if [ "${platform}" = orangepi5 ]; then
        grep -qx "PLAN_BOARD=${board}"   "${out}" || miss+=" PLAN_BOARD=${board}"
        grep -qx "PLAN_FLAVOR=${want_flavor}" "${out}" || miss+=" PLAN_FLAVOR=${want_flavor}"
    fi
    if [ "${platform}" = orangepizero2 ] || [ "${platform}" = orangepizero2w ] || [ "${platform}" = orangepizero3 ] || [ "${platform}" = orangepi3-lts ] || [ "${platform}" = orangepi4-lts ]; then
        # No PLAN_BOARD key at all — these platforms have NO --board axis (a
        # single board each, unlike Frite/Orange-Pi-5's board tables).
        grep -qx "PLAN_FLAVOR=${want_flavor}" "${out}" || miss+=" PLAN_FLAVOR=${want_flavor}"
    fi
    # cluster NODE rows: the k8s topology the builder plans, and the RAM it was given
    case "${platform}:${role}" in
        rpi5:pki|rpi5:backend|rpi5:frontend|rpi5:omnibus|orangepi5:pki|orangepi5:backend|orangepi5:frontend|orangepi5:omnibus|orangepi4-lts:frontend)
            local k8s=worker
            [ "${role}" = pki ] && k8s=control-plane
            [ "${role}" = omnibus ] && k8s=single-node
            grep -qx "PLAN_K8S=${k8s}" "${out}" || miss+=" PLAN_K8S=${k8s}"
            [ -n "${ram}" ] && { grep -qx "PLAN_RAM_GB=${ram}" "${out}" || miss+=" PLAN_RAM_GB=${ram}"; } ;;
    esac
    if [ -n "${miss}" ]; then
        _fail CLI "${row}" "plan keys missing/mismatched:${miss}" "${out}"; CLI_FAIL=$((CLI_FAIL+1))
    else
        CLI_PASS=$((CLI_PASS+1))
    fi
}

# ── channel 2: MAKE — target exists + threads the row's flags (make -n) ─────────
check_make() { # platform role env board flavor desktop
    local platform="$1" role="$2" env="$3" board="$4" flavor="$5" desktop="$6"
    local target builder out="${TMP_DIR}/make.out" vars=()
    builder="$(builder_for "${platform}")"
    local ram
    ram="$(row_ram_gb "${platform}" "${role}")"
    case "${platform}" in
        rpi5)      target="rpi-${role}"; [ -n "${board}" ] && vars=("RPI_BOARD=${board}") ;;
        x86)       target="x86-${role}" ;;
        jetson)    target="jetson-${role}"; vars=("JETSON_BOARD=${board}") ;;
        frite)     target="frite"
                   vars=("FRITE_BOARD=${board}" "FRITE_FLAVOR=${flavor}" "FRITE_DESKTOP=${desktop}") ;;
        orangepi5) if is_opi_node_row "${platform}" "${role}"; then
                       target="orangepi5-${role}"; vars=("ORANGEPI5_BOARD=${board}")
                   else
                       target="orangepi5"
                       vars=("ORANGEPI5_BOARD=${board}" "ORANGEPI5_FLAVOR=${flavor}")
                   fi ;;
        orangepizero2) target="orangepizero2"
                   vars=("ORANGEPIZERO2_FLAVOR=${flavor}") ;;
        orangepizero2w) target="orangepizero2w"
                   vars=("ORANGEPIZERO2W_FLAVOR=${flavor}") ;;
        orangepizero3) target="orangepizero3"
                   vars=("ORANGEPIZERO3_FLAVOR=${flavor}") ;;
        orangepi3-lts) target="orangepi3-lts"
                   vars=("ORANGEPI3LTS_FLAVOR=${flavor}") ;;
        orangepi4-lts) if is_opi_node_row "${platform}" "${role}"; then
                           target="orangepi4-lts-${role}"
                       else
                           target="orangepi4-lts"
                           vars=("ORANGEPI4LTS_FLAVOR=${flavor}")
                       fi ;;
    esac
    [ -n "${ram}" ] && vars+=("RAM_GB=${ram}")
    local row="make ${target} ENV=${env}${vars[0]:+ ${vars[*]}}"
    if ! make -n "${target}" NATIVE=1 "ENV=${env}" "${vars[@]}" >"${out}" 2>&1; then
        _fail MAKE "${row}" "make -n exited non-zero" "${out}"; MAKE_FAIL=$((MAKE_FAIL+1)); return
    fi
    local miss=""
    grep -q "${builder}" "${out}" || miss+=" ${builder}"
    grep -q -- "--env ${env}" "${out}" || miss+=" '--env ${env}'"
    case "${platform}" in
        frite)
            grep -q -- "--board ${board}"     "${out}" || miss+=" '--board ${board}'"
            grep -q -- "--flavor ${flavor}"   "${out}" || miss+=" '--flavor ${flavor}'"
            grep -q -- "--desktop ${desktop}" "${out}" || miss+=" '--desktop ${desktop}'"
            ;;
        jetson)
            grep -q -- "--role ${role}"   "${out}" || miss+=" '--role ${role}'"
            grep -q -- "--board ${board}" "${out}" || miss+=" '--board ${board}'"
            ;;
        orangepi5)
            grep -q -- "--board ${board}"   "${out}" || miss+=" '--board ${board}'"
            if is_opi_node_row "${platform}" "${role}"; then
                grep -q -- "--role ${role}" "${out}" || miss+=" '--role ${role}'"
            else
                grep -q -- "--flavor ${flavor}" "${out}" || miss+=" '--flavor ${flavor}'"
            fi
            ;;
        rpi5)
            grep -q -- "--role ${role}" "${out}" || miss+=" '--role ${role}'"
            # rpi5's board rows don't all set a board (rpi5-default rows have
            # board="" -> "-" in the TSV), so only assert --board when the row
            # actually specifies one (mirrors check_cli's identical guard).
            if [ -n "${board}" ]; then
                grep -q -- "--board ${board}" "${out}" || miss+=" '--board ${board}'"
            fi
            ;;
        orangepi4-lts)
            if is_opi_node_row "${platform}" "${role}"; then
                grep -q -- "--role ${role}" "${out}" || miss+=" '--role ${role}'"
            else
                grep -q -- "--flavor ${flavor}" "${out}" || miss+=" '--flavor ${flavor}'"
            fi
            ;;
        orangepizero2|orangepizero2w|orangepizero3|orangepi3-lts)
            grep -q -- "--flavor ${flavor}" "${out}" || miss+=" '--flavor ${flavor}'"
            ;;
        *)
            grep -q -- "--role ${role}" "${out}" || miss+=" '--role ${role}'"
            ;;
    esac
    if [ -n "${ram}" ]; then
        grep -q -- "--ram-gb ${ram}" "${out}" || miss+=" '--ram-gb ${ram}'"
    fi
    if [ -n "${miss}" ]; then
        _fail MAKE "${row}" "recipe missing:${miss}" "${out}"; MAKE_FAIL=$((MAKE_FAIL+1))
    else
        MAKE_PASS=$((MAKE_PASS+1))
    fi
}

# ── channel 3: MENU — build_make_cmd composes the right make argv ───────────────
# One child bash sources scripts/build-menu.sh ONCE (its execute-guard keeps it
# non-interactive when sourced) and walks every matrix row, so the whole channel
# costs a single fork. Emits one "MENU PASS|FAIL <row> [reason]" line per row.
run_menu_channel() {
    local out="${TMP_DIR}/menu.out"
    MATRIX="${MATRIX}" REPO_DIR="${REPO_DIR}" bash <<'MENU_EOF' >"${out}" 2>"${TMP_DIR}/menu.err"
set -u
export NO_TUI=1
SNAP_MENU_STATE="$(mktemp -d)"; export SNAP_MENU_STATE
trap 'rm -rf "${SNAP_MENU_STATE}"' EXIT
# shellcheck disable=SC1091
source "${REPO_DIR}/scripts/build-menu.sh"

# i0 — THE MENU'S PRISTINE DEFAULT. This is the ONLY point where build-menu.sh's own
# top-level OPT_INSTALLER_UI default is observable: reset_opts (below) HARDCODES
# OPT_INSTALLER_UI="", which MASKS it, so every probe that calls reset_opts first —
# including i1 — tests the emit condition against a value the harness supplied rather
# than the one the script ships. Review mutation-proved the gap: setting build-menu.sh's
# default to "all" (precisely the flat-default regression i1 claims to prevent) left
# check.sh at TOTAL 774 passed / 0 failed. i1 pins the EMIT CONDITION; this pins the
# DEFAULT. Both are needed — a flat default is the regression that actually hurts,
# because it is what the GUI channel's own bug looked like (config.py's
# `installer_ui: str = "all"`, #384).
case "${OPT_INSTALLER_UI}" in
    "") echo "MENUTHR PASS build-menu.sh (i0 installer-ui default is empty = defer to builder)" ;;
    *)  echo "MENUTHR FAIL build-menu.sh — i0: build-menu.sh's top-level OPT_INSTALLER_UI default is '${OPT_INSTALLER_UI}', not empty. A flat default kills build-x86-host-stage4.sh's `[ -z \"\${INSTALLER_UI}\" ]` sentinel for EVERY target, so headless nodes get an ISO installer stack. Empty = defer to the builder's role-aware fork." ;;
esac

# baseline: every option build_make_cmd reads, at the script's own defaults.
# NOTE: this deliberately RESTATES OPT_INSTALLER_UI="" so probes are hermetic — which is
# exactly why i0 above must run BEFORE the first reset_opts call.
reset_opts() {
    OPT_WORK_DIR=/tmp/matrix-menu-out OPT_JOBS=4 OPT_ENV=test OPT_PATH=docker
    OPT_BRAND="" OPT_DOMAIN="" OPT_RESUME=no OPT_OMNIBUS=no OPT_PENTEST=no
    OPT_FRITE_FLEET=no OPT_JETSON_FLEET=no
    OPT_IMGFLAGS="" OPT_X86_EDGE_AI=no OPT_EDGE_AI_RUNTIME=ollama
    OPT_EDGE_AI_MODELS="" OPT_EDGE_AI_MODEL_DEFAULT="" OPT_X86_EDGE_AI_ANALYSIS=no
    OPT_TOR_ONION=no OPT_CHARACTER_STUDIO=no OPT_SERVICES="" OPT_INSTALLER_UI=""
    OPT_EXTRA_FLAGS=""
    OPT_BR_WALLPAPER="" OPT_BR_GRUB_BG="" OPT_BR_LOGIN_BG="" OPT_BR_LOGO=""
    OPT_BR_ACCENT="" OPT_BR_SCHEME=""
    OPT_HOME_MODE="" OPT_HOME_DEVICE="" OPT_HOME_BACKUP="" OPT_HOME_ENCRYPTED=no
    OPT_HOME_SEED="" OPT_HOME_ARCHIVE=""
    OPT_FRITE_BOARD=la-frite OPT_FRITE_FLAVOR=both OPT_FRITE_DESKTOP=light
    OPT_JETSON_BOARD=orin-nano OPT_JETSON_KFLAVOR=mainline
    OPT_ORANGEPI5_BOARD=orange-pi-5-plus OPT_ORANGEPI5_FLAVOR=both OPT_ORANGEPI5_FLEET=no
    OPT_ORANGEPIZERO2_FLAVOR=both OPT_RAM_GB=""
    OPT_SA_GPU=all-free OPT_SA_STEAM=native OPT_SA_MEDIA=yes OPT_SA_USER=snap
    OPT_SA_KEYFILE=none OPT_SA_YUBIKEY=none OPT_SA_THEME="" OPT_SA_PROXY=yes
    OPT_SA_SNORT=yes OPT_SA_AIDE=no OPT_SA_KBUILTIN=no OPT_SA_EGRESS=""
    OPT_SA_MEDIA_LABEL="" OPT_ROOT_LOGIN=no SA_LOCAL_PASS="" SA_LUKS_PASS=""
}

has_elem() { local e; for e in "${RUN_MAKE[@]}"; do [ "${e}" = "$1" ] && return 0; done; return 1; }

while IFS=$'\t' read -r platform role env board flavor desktop; do
    case "${platform}" in \#*|"") continue ;; esac
    reset_opts
    OPT_ENV="${env}"
    case "${platform}" in
        rpi5)   target="rpi-${role}"
                # board="" (the rpi5-default rows) must resolve to the menu's
                # own default ("rpi5"), same as an operator who never opened
                # the Pi-board picker at all — mirrors OPT_RPI_BOARD's own
                # top-level default in build-menu.sh.
                OPT_RPI_BOARD="${board:-rpi5}" ;;
        x86)    target="x86-${role}" ;;
        jetson) target="jetson-${role}"
                OPT_JETSON_BOARD="${board}" ;;
        frite)  target="frite"
                OPT_FRITE_BOARD="${board}" OPT_FRITE_FLAVOR="${flavor}" OPT_FRITE_DESKTOP="${desktop}" ;;
        orangepi5) case "${role}" in
                    pki|backend|frontend|omnibus) target="orangepi5-${role}" ;;
                    *) target="orangepi5" ;;
                esac
                OPT_ORANGEPI5_BOARD="${board}" OPT_ORANGEPI5_FLAVOR="${flavor}" ;;
        orangepizero2) target="orangepizero2"
                OPT_ORANGEPIZERO2_FLAVOR="${flavor}" ;;
        orangepizero2w) target="orangepizero2w"
                OPT_ORANGEPIZERO2W_FLAVOR="${flavor}" ;;
        orangepizero3) target="orangepizero3"
                OPT_ORANGEPIZERO3_FLAVOR="${flavor}" ;;
        orangepi3-lts) target="orangepi3-lts"
                OPT_ORANGEPI3LTS_FLAVOR="${flavor}" ;;
        orangepi4-lts) case "${role}" in
                    frontend) target="orangepi4-lts-${role}" ;;
                    *) target="orangepi4-lts" ;;
                esac
                OPT_ORANGEPI4LTS_FLAVOR="${flavor}" ;;
        *)      echo "MENU FAIL ${platform}/${role}/${env} unknown platform"; continue ;;
    esac
    # omnibus on a Pi / Orange Pi is probed with the menu's RAM picker set (the
    # smallest size omnibus accepts — MATRIX_OMNIBUS_RAM_GB in the parent).
    case "${platform}:${role}" in
        rpi5:omnibus|orangepi5:omnibus) OPT_RAM_GB=16 ;;
    esac
    row="${target} ENV=${env}"
    build_make_cmd "${target}" "matrix ${row}" 1
    miss=""
    [ "${RUN_MAKE[0]}" = "${target}" ] || miss+=" target(got ${RUN_MAKE[0]})"
    has_elem "ENV=${env}" || miss+=" ENV=${env}"
    if [ "${platform}" = rpi5 ]; then
        # RPI_BOARD is ALWAYS emitted for rpi/rpi-% targets (unlike the CLI
        # channel's --board flag, which is only emitted for a non-default
        # board) — see build-menu.sh's build_make_cmd.
        has_elem "RPI_BOARD=${OPT_RPI_BOARD}" || miss+=" RPI_BOARD=${OPT_RPI_BOARD}"
    fi
    if [ "${platform}" = frite ]; then
        has_elem "FRITE_BOARD=${board}"     || miss+=" FRITE_BOARD=${board}"
        has_elem "FRITE_FLAVOR=${flavor}"   || miss+=" FRITE_FLAVOR=${flavor}"
        has_elem "FRITE_DESKTOP=${desktop}" || miss+=" FRITE_DESKTOP=${desktop}"
    fi
    if [ "${platform}" = jetson ]; then
        has_elem "JETSON_BOARD=${board}" || miss+=" JETSON_BOARD=${board}"
    fi
    if [ "${platform}" = orangepi5 ]; then
        has_elem "ORANGEPI5_BOARD=${board}"   || miss+=" ORANGEPI5_BOARD=${board}"
        if [ "${target}" = orangepi5 ]; then
            has_elem "ORANGEPI5_FLAVOR=${flavor}" || miss+=" ORANGEPI5_FLAVOR=${flavor}"
        fi
    fi
    if [ -n "${OPT_RAM_GB}" ]; then
        has_elem "RAM_GB=${OPT_RAM_GB}" || miss+=" RAM_GB=${OPT_RAM_GB}"
    fi
    if [ "${platform}" = orangepizero2 ]; then
        has_elem "ORANGEPIZERO2_FLAVOR=${flavor}" || miss+=" ORANGEPIZERO2_FLAVOR=${flavor}"
    fi
    if [ "${platform}" = orangepizero2w ]; then
        has_elem "ORANGEPIZERO2W_FLAVOR=${flavor}" || miss+=" ORANGEPIZERO2W_FLAVOR=${flavor}"
    fi
    if [ "${platform}" = orangepizero3 ]; then
        has_elem "ORANGEPIZERO3_FLAVOR=${flavor}" || miss+=" ORANGEPIZERO3_FLAVOR=${flavor}"
    fi
    if [ "${platform}" = "orangepi3-lts" ]; then
        has_elem "ORANGEPI3LTS_FLAVOR=${flavor}" || miss+=" ORANGEPI3LTS_FLAVOR=${flavor}"
    fi
    if [ "${platform}" = "orangepi4-lts" ] && [ "${target}" = orangepi4-lts ]; then
        has_elem "ORANGEPI4LTS_FLAVOR=${flavor}" || miss+=" ORANGEPI4LTS_FLAVOR=${flavor}"
    fi
    if [ -n "${miss}" ]; then
        echo "MENU FAIL ${row} — missing:${miss} (argv: ${RUN_MAKE[*]})"
    else
        echo "MENU PASS ${row}"
    fi
done < "${MATRIX}"

# ── MENU→MAKE flag-threading probes (end-to-end) ────────────────────────────
# The 'Image flags' (OPT_IMGFLAGS) and 'Extra builder flags' (OPT_EXTRA_FLAGS)
# knobs are offered for EVERY target, so both probe tokens must survive the
# whole menu channel — build_make_cmd AND the make recipe it composes — and
# land in the builder argv on every platform. Catches the silent-drop class
# where the menu emits a make-var (IMG_FLAGS= / STANDALONE_FLAGS=) that the
# target's recipe never consumes (the jetson/frite re-verify findings).
for target in rpi-backend x86-pki frite jetson-edge-ai orangepi5 orangepizero2 orangepizero2w orangepizero3 orangepi3-lts orangepi4-lts; do
    reset_opts
    OPT_IMGFLAGS='--menu-imgflags-probe'
    OPT_EXTRA_FLAGS='--menu-extraflags-probe'
    build_make_cmd "${target}" "thread-probe ${target}" 1
    recipe="$(make -n "${RUN_MAKE[@]}" NATIVE=1 2>&1)" || {
        echo "MENUTHR FAIL ${target} — make -n exited non-zero"; continue; }
    miss=""
    case "${recipe}" in *--menu-imgflags-probe*)    ;; *) miss+=" OPT_IMGFLAGS" ;; esac
    case "${recipe}" in *--menu-extraflags-probe*)  ;; *) miss+=" OPT_EXTRA_FLAGS" ;; esac
    if [ -n "${miss}" ]; then
        echo "MENUTHR FAIL ${target} — dropped:${miss} (argv: ${RUN_MAKE[*]})"
    else
        echo "MENUTHR PASS ${target}"
    fi
done

# ── MENU role-class parity: the ncurses channel's OWN installer-ui contract ─────
# The menu composes its flag string by hand and NEVER imports studio's config.py,
# so a validation layer added in python CANNOT reach this channel. Its contract is
# therefore pinned here, on its own terms.
#
# i1 — DEFER ON NODES. At the menu's default (OPT_INSTALLER_UI=""), no --installer-ui
# may be emitted for a node target: silence is what lets build-x86-host-stage4.sh's
# own `[ -z "${INSTALLER_UI}" ] && { ${STANDALONE} && INSTALLER_UI=all || INSTALLER_UI=cli; }`
# sentinel resolve the role-correct value. Emitting ANY constant here would kill that
# fork and bake an ISO installer stack into a headless node (~16 min/image of Qt).
# This is the guard that stops a future "make the menu match the GUI" edit from
# importing the GUI's flat-default bug into the one channel that never had it.
# i2 — HONOUR ON DESKTOPS. An explicit value must still thread through, or the fix
# would have silently broken the knob instead.
for target in x86-pki x86-backend x86-frontend x86-omnibus; do
    reset_opts
    build_make_cmd "${target}" "installer-ui default ${target}" 1
    case "${RUN_MAKE[*]}" in
        *--installer-ui*) echo "MENUTHR FAIL ${target} — i1: emitted --installer-ui at the menu default; the builder's role-aware sentinel is now dead code and this node gets an ISO installer stack (argv: ${RUN_MAKE[*]})" ;;
        *)                echo "MENUTHR PASS ${target} (i1 installer-ui defers to builder)" ;;
    esac
done
reset_opts
OPT_INSTALLER_UI=calamares
build_make_cmd x86-standalone-thick "installer-ui explicit desktop" 1
case "${RUN_MAKE[*]}" in
    *"--installer-ui calamares"*) echo "MENUTHR PASS x86-standalone-thick (i2 explicit installer-ui honoured)" ;;
    *) echo "MENUTHR FAIL x86-standalone-thick — i2: explicit --installer-ui calamares dropped (argv: ${RUN_MAKE[*]})" ;;
esac

# ── fleet-option threading: RESUME/PENTEST/OMNIBUS/FRITE_FLEET/JETSON_FLEET ──
# must gate to BOTH whole-fleet targets, build-all and build-everything — the
# exact class of gap the '★ FULL matrix' menu entry introduced (a new fleet
# target added without extending build_make_cmd's target==build-all gate, so
# Resume-sysroots/pentest/fleet toggles silently vanished for build-everything
# only). `make -n ... NATIVE=1` mirrors the MENUTHR probes above: forces the
# native branch so the composed make-vars are visible verbatim in the printed
# recipe rather than swallowed by the docker re-invocation branch.
for target in build-all build-everything; do
    reset_opts
    OPT_RESUME=yes OPT_OMNIBUS=yes OPT_FRITE_FLEET=yes OPT_JETSON_FLEET=yes OPT_PENTEST=yes
    build_make_cmd "${target}" "fleet-thread-probe ${target}" 1
    recipe="$(make -n "${RUN_MAKE[@]}" NATIVE=1 2>&1)" || {
        echo "FLEETTHR FAIL ${target} — make -n exited non-zero"; continue; }
    miss=""
    case "${recipe}" in *--resume*)       ;; *) miss+=" RESUME" ;; esac
    case "${recipe}" in *"X86_OMNIBUS='1'"*) ;; *) miss+=" X86_OMNIBUS" ;; esac
    case "${recipe}" in *"FRITE='1'"*)    ;; *) miss+=" FRITE" ;; esac
    case "${recipe}" in *"JETSON='1'"*)   ;; *) miss+=" JETSON" ;; esac
    case "${recipe}" in *"PENTEST='1'"*)  ;; *) miss+=" PENTEST" ;; esac
    if [ -n "${miss}" ]; then
        echo "FLEETTHR FAIL ${target} — dropped:${miss} (argv: ${RUN_MAKE[*]})"
    else
        echo "FLEETTHR PASS ${target}"
    fi
done

# ── ROLESET_ENVVARS docker-boundary threading: RPI_BOARD/RPI_ROLES/SKIP_RPI/ ──
# ORANGEPIZERO2* — a real bug: these are set on the Makefile command line
# directly (RPI_BOARD/RPI_ROLES/SKIP_RPI have no menu widget for the fleet
# targets at all, unlike the single-role rpi-%/rpi targets — so the FLEETTHR
# probe above, which drives build_make_cmd(), can never exercise them), NOT
# routed through build_make_cmd()/the menu, so this probes `make -n` directly
# instead. A prior version of ROLESET_ENVVARS omitted all four (plus
# ORANGEPIZERO2/ORANGEPIZERO2_FLAVOR, which build-everything's OWN recipe DOES
# set unconditionally but which then still vanished at this exact boundary),
# so `make build-everything RPI_BOARD=rpi4 RPI_ROLES="..."` silently built the
# default rpi5/pki+backend+frontend set and dropped Orange Pi Zero 2 no matter
# what was requested — on BOTH the native leg ($(ALL) invoking
# build-all-roles.sh directly) and the Docker leg (the in-container `make`
# re-invoke), since only tokens literally baked into ROLESET_ENVVARS survive
# either boundary.
rolesetthr_recipe="$(make -n build-everything RPI_BOARD=rpi4 RPI_ROLES="pki backend frontend desktop" SKIP_RPI=0 2>&1)" || {
    echo "ROLESETTHR FAIL build-everything — make -n exited non-zero"
}
if [ -n "${rolesetthr_recipe:-}" ]; then
    miss=""
    case "${rolesetthr_recipe}" in *"RPI_BOARD='rpi4'"*) ;; *) miss+=" RPI_BOARD" ;; esac
    case "${rolesetthr_recipe}" in *"RPI_ROLES='pki backend frontend desktop'"*) ;; *) miss+=" RPI_ROLES" ;; esac
    case "${rolesetthr_recipe}" in *"ORANGEPIZERO2='1'"*) ;; *) miss+=" ORANGEPIZERO2" ;; esac
    case "${rolesetthr_recipe}" in *"ORANGEPIZERO2_FLAVOR="*) ;; *) miss+=" ORANGEPIZERO2_FLAVOR" ;; esac
    case "${rolesetthr_recipe}" in *"ORANGEPIZERO2W='1'"*) ;; *) miss+=" ORANGEPIZERO2W" ;; esac
    case "${rolesetthr_recipe}" in *"ORANGEPIZERO2W_FLAVOR="*) ;; *) miss+=" ORANGEPIZERO2W_FLAVOR" ;; esac
    case "${rolesetthr_recipe}" in *"ORANGEPIZERO3='1'"*) ;; *) miss+=" ORANGEPIZERO3" ;; esac
    case "${rolesetthr_recipe}" in *"ORANGEPIZERO3_FLAVOR="*) ;; *) miss+=" ORANGEPIZERO3_FLAVOR" ;; esac
    if [ -n "${miss}" ]; then
        echo "ROLESETTHR FAIL build-everything — dropped at the docker-run boundary:${miss}"
    else
        echo "ROLESETTHR PASS build-everything"
    fi
fi

# ── UNAFFILIATED MENU→MAKE threading probe ───────────────────────────────────
# REVISED 2026-09-17 (hugmesh/hugmesh-generator#408). This probe was the ONE site the
# 2026-08-26 "split identity from look" operator decision missed. It asserted that
# --theme must NOT reach the builder, which was correct under the OLD rule (all ten
# branding flags were a single hard conflict) and has been WRONG since the split
# landed. All three enforcement sites now say a theme is legal here:
#   build-x86-host-stage4.sh:1682  "The LOOK flags --theme/--branding-dir/--wallpaper/
#       --grub-background/--grub-theme/--login-background/--accent-color/--color-scheme
#       ARE allowed on an unaffiliated build."
#   build-x86-host-stage4.sh:1687-1692  the fold deliberately no longer tests them.
#   scripts/build-menu.sh:783-792  "--theme APPLIES TO THE UNAFFILIATED DESKTOP TOO
#       since 2026-08-26" — the emit this probe called a leak is intentional.
#   studio/hugmesh_studio/core/config.py:4160+  "ALLOWED (look): theme / branding_dir /
#       wallpaper / grub_background / grub_theme / login_background / accent_color /
#       color_scheme."
# check.sh already contradicted ITSELF: run_negative_checks pins the builder side as
# expect_ok "x86: unaffiliated role + --theme is ALLOWED" (line ~1433). f6b6dd20
# (2026-08-27) rewrote that NEG block for the split and never touched this one, so the
# suite has asserted both directions of the same rule — and exited 1 on main — ever since.
# WHAT IT PINS NOW, one leg per side of the line the operator drew:
#   LOOK must THREAD. The menu's persisted theme has to reach the builder; that is the
#     operator's actual report against session 20260826-151356-64070a ("There should be
#     the menu for adding the themes as in the branded images"). A silent drop here is
#     exactly the regression the split was made to end.
#   IDENTITY must NOT. build_make_cmd's `unaff` gate still suppresses the BRAND= profile
#     make-var (which the Makefile expands to --config brands/<name>.conf), --brand-logo
#     and --home-seed-code for this one target. Each is SET below so the three negative
#     legs cannot pass vacuously — with the gate removed, brands/example.conf exists, so
#     `make -n` still succeeds and the leak is observed as a leak rather than as an error.
reset_opts
OPT_SA_THEME=dark            # the default a branded standalone run leaves persisted
OPT_BRAND=example            # -> BRAND=example -> --config brands/example.conf (IDENTITY)
OPT_BR_LOGO=/tmp/probe-logo.png   # the brand MARK (IDENTITY)
OPT_HOME_SEED=PROBESEED      # seeds the HugMesh stack into the home (platform machinery)
build_make_cmd x86-standalone-unaffiliated "unaff-thread-probe" 1
if recipe="$(make -n "${RUN_MAKE[@]}" NATIVE=1 2>&1)"; then
    miss=""
    case "${recipe}" in *"--role standalone-unaffiliated"*) ;; *) miss+=" '--role standalone-unaffiliated'" ;; esac
    # LOOK: must be threaded (2026-08-26 split).
    case "${recipe}" in *"--theme dark"*) ;; *) miss+=" '--theme dark' DROPPED (a LOOK flag is legal on an unaffiliated build since 2026-08-26)" ;; esac
    # IDENTITY: must never be threaded.
    if has_elem "BRAND=example"; then miss+=" 'BRAND= make-var LEAKED'"; fi
    case "${recipe}" in *"brands/example.conf"*) miss+=" '--config brand profile LEAKED'" ;; esac
    case "${recipe}" in *--brand-logo*)     miss+=" '--brand-logo LEAKED'" ;; esac
    case "${recipe}" in *--home-seed-code*) miss+=" '--home-seed-code LEAKED'" ;; esac
    if [ -n "${miss}" ]; then
        echo "UNAFFTHR FAIL x86-standalone-unaffiliated —${miss} (argv: ${RUN_MAKE[*]})"
    else
        echo "UNAFFTHR PASS x86-standalone-unaffiliated"
    fi
else
    echo "UNAFFTHR FAIL x86-standalone-unaffiliated — make -n exited non-zero"
fi
MENU_EOF
    local rc=$?
    MENU_PASS=$(grep -c '^MENU PASS' "${out}" || true)
    MENU_FAIL=$(grep -c '^MENU FAIL' "${out}" || true)
    # the child's MENU→MAKE threading probes count toward the THRD bucket;
    # FAIL-CLOSED like everything else: 16 probes expected, shortfall = failures.
    #  10 IMGFLAGS/EXTRA_FLAGS threading (rpi-backend, x86-pki, frite, jetson-edge-ai,
    #     orangepi5, orangepizero2, orangepizero2w, orangepizero3, orangepi3-lts,
    #     orangepi4-lts)
    # + 1 installer-ui menu DEFAULT i0 (build-menu.sh's pristine OPT_INSTALLER_UI)
    # + 4 installer-ui role-class parity i1 (x86-pki, x86-backend, x86-frontend, x86-omnibus)
    # + 1 installer-ui parity i2 (x86-standalone-thick)
    # Keep this count in sync with those probe lists' lengths. It is fail-closed for a
    # reason: a probe that stops EMITTING (renamed target, early `continue`) would
    # otherwise vanish silently and take its coverage with it.
    local mthr_pass
    mthr_pass=$(grep -c '^MENUTHR PASS' "${out}" || true)
    THR_PASS=$((THR_PASS + mthr_pass))
    THR_FAIL=$((THR_FAIL + 16 - mthr_pass))
    # same fail-closed accounting for the fleet-option (build-all/build-everything)
    # threading probes: 2 expected (one per fleet target).
    local fthr_pass
    fthr_pass=$(grep -c '^FLEETTHR PASS' "${out}" || true)
    THR_PASS=$((THR_PASS + fthr_pass))
    THR_FAIL=$((THR_FAIL + 2 - fthr_pass))
    # and for the unaffiliated-desktop threading probe: 1 expected.
    local uthr_pass
    uthr_pass=$(grep -c '^UNAFFTHR PASS' "${out}" || true)
    THR_PASS=$((THR_PASS + uthr_pass))
    THR_FAIL=$((THR_FAIL + 1 - uthr_pass))
    # and for the ROLESET_ENVVARS docker-boundary probe (RPI_BOARD/RPI_ROLES/
    # ORANGEPIZERO2*): 1 expected.
    local rthr_pass
    rthr_pass=$(grep -c '^ROLESETTHR PASS' "${out}" || true)
    THR_PASS=$((THR_PASS + rthr_pass))
    THR_FAIL=$((THR_FAIL + 1 - rthr_pass))
    # FAIL-CLOSED: a crashed/aborted menu child (source error, set -u trip, …)
    # must count as a channel failure, not as "0 rows = 0 failures" — otherwise
    # the 5-channels-per-cell guarantee silently degrades to 4 (the completeness
    # gate below backstops this too).
    if [ ${rc} -ne 0 ]; then
        _fail MENU "channel" "menu child exited ${rc}" "${TMP_DIR}/menu.err"
        MENU_FAIL=$((MENU_FAIL+1))
    fi
    local child_fails
    child_fails="$(grep -E '^(MENU|MENUTHR|FLEETTHR|UNAFFTHR|ROLESETTHR) FAIL' "${out}" || true)"
    if [ -n "${child_fails}" ]; then
        printf '%s\n' "${child_fails}" >&2
        FAIL_LINES="${FAIL_LINES}${child_fails}
"
    fi
}

# ── channel 4: GUI — hugmesh_studio --print-command (headless, Qt-free) ──────
# The Studio role id and the builder token are THE SAME WORD now. This function used
# to carry the only REVERSE copy of the be<->backend map in the tree (a third
# hand-maintained spelling of it, running backwards), which is exactly why the
# channels could disagree while this gate stayed green: it hard-coded the mapping
# instead of sharing a vocabulary. What remains below are two genuine COMPOSITE ids —
# `jetson-desktop` (a platform mangled into the role) and the JOB-grammar
# `standalone-desktop` (a role PLUS a flag) — neither of which is a spelling.
gui_config_json() { # platform role env board flavor desktop -> stdout JSON
    local platform="$1" role="$2" env="$3" board="$4" flavor="$5" desktop="$6"
    local mode gui_role="${role}" gui_flavor="${flavor}" standalone=false
    # JOB-grammar standalone tokens -> REAL ImageConfig standalone semantics
    # (mirrors check_cli's translation): rpi5's "standalone-desktop" role and
    # frite/orangepi5/orangepizero2's "standalone" flavor are HARDWARE_CLASS
    # spellings the builders reject outright, so a config JSON carrying them raw
    # would only prove token-echoing. The real Studio posture is role=desktop /
    # flavor=installer plus the standalone field (the HomePage checkbox ->
    # --standalone); check_gui additionally proves the resulting command against
    # the builder's own --print-plan for these rows.
    if [ "${platform}" = rpi5 ] && [ "${role}" = standalone-desktop ]; then
        gui_role=desktop; standalone=true
    fi
    if { [ "${platform}" = frite ] || [ "${platform}" = orangepi5 ] || [ "${platform}" = orangepizero2 ] || [ "${platform}" = orangepizero2w ] || [ "${platform}" = orangepizero3 ] || [ "${platform}" = orangepi3-lts ] || [ "${platform}" = orangepi4-lts ]; } \
       && [ "${flavor}" = standalone ]; then
        gui_flavor=installer; standalone=true
    fi
    case "${platform}" in
        rpi5)   mode=mesh ;;
        frite)  mode=cloud; gui_role=frite ;;
        jetson) mode=mesh
                [ "${role}" = desktop ] && gui_role=jetson-desktop ;;
        orangepi5) if is_opi_node_row "${platform}" "${role}"; then mode=mesh
                   else mode=cloud; gui_role=orangepi5; fi ;;
        orangepizero2) mode=cloud; gui_role=orangepizero2 ;;
        orangepizero2w) mode=cloud; gui_role=orangepizero2w ;;
        orangepizero3) mode=cloud; gui_role=orangepizero3 ;;
        orangepi3-lts) mode=cloud; gui_role=orangepi3-lts ;;
        orangepi4-lts) if is_opi_node_row "${platform}" "${role}"; then mode=mesh
                       else mode=cloud; gui_role=orangepi4-lts; fi ;;
        x86)    case "${role}" in
                    standalone-*)             mode=standalone ;;
                    laptop|chromebook|desktop) mode=cloud ;;
                    *)                         mode=mesh ;;
                esac ;;
    esac
    # a standalone-posture row is standalone MODE in the Studio (the wizard skips
    # the keyzip/domains/users pages for it), whatever the platform
    ${standalone} && mode=standalone
    printf '{"platform":"%s","role":"%s","mode":"%s","env":"%s"' \
        "${platform}" "${gui_role}" "${mode}" "${env}"
    ${standalone} && printf ',"standalone":true'
    local ram
    ram="$(row_ram_gb "${platform}" "${role}")"
    [ -n "${ram}" ] && printf ',"ram_gb":"%s"' "${ram}"
    if [ "${platform}" = frite ]; then
        printf ',"board":"%s","flavor":"%s","desktop":"%s"' "${board}" "${gui_flavor}" "${desktop}"
    elif [ "${platform}" = jetson ]; then
        # the jetson board axis (the GUI's Jetson board combo writes the same key)
        printf ',"board":"%s"' "${board}"
    elif [ "${platform}" = orangepi5 ]; then
        printf ',"board":"%s","flavor":"%s"' "${board}" "${gui_flavor}"
    elif [ "${platform}" = orangepi4-lts ] && is_opi_node_row "${platform}" "${role}"; then
        printf ',"flavor":"%s"' "${gui_flavor}"
    elif [ "${platform}" = rpi5 ] && [ -n "${board}" ]; then
        # the rpi5 board axis (--board rpi4/rpi3; the rpi5-default rows have
        # board="" and correctly emit NO "board" key at all, same as an
        # operator who never touched the board field — ImageConfig.board
        # defaults to "" -> no --board flag, the builder's own rpi5 default).
        printf ',"board":"%s"' "${board}"
    elif [ "${platform}" = orangepizero2 ] || [ "${platform}" = orangepizero2w ] || [ "${platform}" = orangepizero3 ] || [ "${platform}" = orangepi3-lts ] || [ "${platform}" = orangepi4-lts ]; then
        printf ',"flavor":"%s"' "${gui_flavor}"
    fi
    printf '}\n'
}

# Re-run a printed `--print-command` native command against the REAL builder with
# --print-plan appended (drop the sudo prefix — planning needs no root). Proves
# the whole emitted argv is builder-ACCEPTED, not merely token-present.
gui_plan_from_command() { # printed-command-file plan-out-file
    local cmdline
    cmdline="$(head -n 1 "$1")"
    cmdline="${cmdline#sudo }"
    bash -c "cd '${REPO_DIR}' && ${cmdline} --print-plan" >"$2" 2>&1
}

check_gui() { # platform role env board flavor desktop
    local platform="$1" role="$2" env="$3" board="$4" flavor="$5" desktop="$6"
    local row="gui ${platform}/${role}/${env}${board:+ board=${board}}${flavor:+ flavor=${flavor}}${desktop:+ desktop=${desktop}}"
    local builder out="${TMP_DIR}/gui.out" cfg="${TMP_DIR}/gui.json" plan="${TMP_DIR}/gui.plan"
    builder="$(builder_for "${platform}")"
    # standalone-shaped rows assert the TRANSLATED (real-builder) vocabulary,
    # exactly like check_cli's want_role/want_flavor — never the raw JOB token.
    local want_role="${role}" want_flavor="${flavor}" standalone_probe=false
    if [ "${platform}" = rpi5 ] && [ "${role}" = standalone-desktop ]; then
        want_role="desktop"
        standalone_probe=true
    fi
    if { [ "${platform}" = frite ] || [ "${platform}" = orangepi5 ] || [ "${platform}" = orangepizero2 ] || [ "${platform}" = orangepizero2w ] || [ "${platform}" = orangepizero3 ] || [ "${platform}" = orangepi3-lts ] || [ "${platform}" = orangepi4-lts ]; } \
       && [ "${flavor}" = standalone ]; then
        want_flavor="installer"
        standalone_probe=true
    fi
    gui_config_json "${platform}" "${role}" "${env}" "${board}" "${flavor}" "${desktop}" >"${cfg}"
    # STDOUT ONLY into "${out}" — it is the ARGV channel: the token greps below read it and
    # gui_plan_from_command re-runs its FIRST LINE as a real command. Merging stderr (2>&1)
    # let any warning the Studio legitimately writes to stderr land ahead of the argv
    # (stderr is unbuffered; a redirected stdout is block-buffered) and be executed as the
    # command. Diagnostics are preserved: stderr is appended to the tail only on failure.
    if ! (cd studio && "${PYTHON}" -m hugmesh_studio --print-command \
            --config "${cfg}" --backend native --generator-dir "${REPO_DIR}") \
            >"${out}" 2>"${out}.err"; then
        cat "${out}.err" >>"${out}"
        _fail GUI "${row}" "--print-command exited non-zero" "${out}"; GUI_FAIL=$((GUI_FAIL+1)); return
    fi
    local miss=""
    grep -q "${builder}" "${out}" || miss+=" ${builder}"
    grep -q -- "--env ${env}" "${out}" || miss+=" '--env ${env}'"
    if [ "${platform}" = frite ]; then
        grep -q -- "--board ${board}"     "${out}" || miss+=" '--board ${board}'"
        grep -q -- "--flavor ${want_flavor}" "${out}" || miss+=" '--flavor ${want_flavor}'"
        grep -q -- "--desktop ${desktop}" "${out}" || miss+=" '--desktop ${desktop}'"
    elif [ "${platform}" = orangepi5 ]; then
        grep -q -- "--board ${board}"   "${out}" || miss+=" '--board ${board}'"
        grep -q -- "--flavor ${want_flavor}" "${out}" || miss+=" '--flavor ${want_flavor}'"
        if is_opi_node_row "${platform}" "${role}"; then
            grep -q -- "--role ${role}" "${out}" || miss+=" '--role ${role}'"
        fi
    elif [ "${platform}" = orangepi4-lts ] && is_opi_node_row "${platform}" "${role}"; then
        grep -q -- "--flavor ${want_flavor}" "${out}" || miss+=" '--flavor ${want_flavor}'"
        grep -q -- "--role ${role}" "${out}" || miss+=" '--role ${role}'"
    elif [ "${platform}" = orangepizero2 ] || [ "${platform}" = orangepizero2w ] || [ "${platform}" = orangepizero3 ] || [ "${platform}" = orangepi3-lts ] || [ "${platform}" = orangepi4-lts ]; then
        grep -q -- "--flavor ${want_flavor}" "${out}" || miss+=" '--flavor ${want_flavor}'"
    else
        grep -q -- "--role ${want_role}" "${out}" || miss+=" '--role ${want_role}'"
        if [ "${platform}" = jetson ]; then
            grep -q -- "--board ${board}" "${out}" || miss+=" '--board ${board}'"
        fi
        if [ "${platform}" = rpi5 ] && [ -n "${board}" ]; then
            grep -q -- "--board ${board}" "${out}" || miss+=" '--board ${board}'"
        fi
    fi
    # Pi / Orange Pi NODE rows with a RAM, and every Orange Pi node row: the whole
    # emitted argv must be ACCEPTED by the real builder (--print-plan), with the
    # node's role and RAM in the plan — token presence alone is not enough.
    local ram
    ram="$(row_ram_gb "${platform}" "${role}")"
    if [ -n "${ram}" ] || is_opi_node_row "${platform}" "${role}"; then
        [ -n "${ram}" ] && { grep -q -- "--ram-gb ${ram}" "${out}" || miss+=" '--ram-gb ${ram}'"; }
        if [ -z "${miss}" ]; then
            if ! gui_plan_from_command "${out}" "${plan}"; then
                miss+=" builder-rejected-argv(--print-plan rc!=0)"
            else
                grep -qx "PLAN_ROLE=${role}" "${plan}" || miss+=" PLAN_ROLE=${role}"
                [ -n "${ram}" ] && { grep -qx "PLAN_RAM_GB=${ram}" "${plan}" || miss+=" PLAN_RAM_GB=${ram}"; }
            fi
        fi
    fi
    if ${standalone_probe}; then
        # the 8 JOB-grammar standalone rows used to pass VACUOUSLY here (raw
        # tokens echoed, builder-rejected argv — live-proven): now require the
        # real --standalone flag AND full builder --print-plan acceptance.
        grep -q -- "--standalone" "${out}" || miss+=" '--standalone'"
        if [ -z "${miss}" ]; then
            if ! gui_plan_from_command "${out}" "${plan}"; then
                miss+=" builder-rejected-argv(--print-plan rc!=0)"
            else
                grep -qx "PLAN_STANDALONE=true" "${plan}" || miss+=" PLAN_STANDALONE=true"
            fi
        fi
    fi
    if [ -n "${miss}" ]; then
        _fail GUI "${row}" "command missing:${miss}" "${out}"; GUI_FAIL=$((GUI_FAIL+1))
    else
        GUI_PASS=$((GUI_PASS+1))
    fi
}

# ── channel 5: JOB — docker/build-image.sh (the admin web-UI k8s-Job worker) ────
# The image-gen Job maps IMAGE_TYPE + HARDWARE_CLASS onto a generator build
# target through resolve_build_target()'s hand-maintained role whitelists (the
# HARDWARE_CLASS convention in docker/build-image.sh's header) — the one build
# channel matrix.tsv did not hold to account, so those case statements could
# silently drift from the matrix. Extract the REAL function (sed — fully
# static, docker/k8s are never invoked) and drive it in one isolated child,
# one probe per matrix row plus bogus-token negatives, emitting
# "JOB PASS|FAIL <row>" / "JOBNEG PASS|FAIL <name>" lines like the menu child.
run_job_channel() {
    # How many JOBNEG probes the child must report: every `expect_reject "` line
    # in its heredoc below, counted from this file so adding a probe can never
    # leave a stale hand-typed total (it said 13 after the list grew to 20).
    JOBNEG_EXPECTED="$(grep -c '^expect_reject "' "${BASH_SOURCE[0]}" 2>/dev/null || true)"
    [ "${JOBNEG_EXPECTED:-0}" -ge 1 ] 2>/dev/null || JOBNEG_EXPECTED=1
    local out="${TMP_DIR}/job.out" fn="${TMP_DIR}/job.fn"
    sed -n '/^resolve_build_target() {$/,/^}$/p' docker/build-image.sh >"${fn}"
    # DRIFT ASSERT (fail-loud): the extraction leans on the function's exact
    # name and brace style, and the probes on its output variables. If
    # docker/build-image.sh is refactored so any of that moves, this must
    # ERROR — never skip silently ("0 rows probed" would otherwise read as
    # "0 failures"; the completeness gate below backstops this too).
    if [ "$(tail -n 1 "${fn}" 2>/dev/null)" != "}" ] \
       || ! grep -q 'HARDWARE_CLASS' "${fn}" || ! grep -q 'PLATFORM=' "${fn}" \
       || ! grep -q 'hugmesh_role_for' "${fn}"; then
        _fail JOB "channel" "cannot extract resolve_build_target() from docker/build-image.sh — the whitelist format drifted; update this probe" "${fn}"
        JOB_FAIL=$((JOB_FAIL+1))
        NEG_FAIL=$((NEG_FAIL+JOBNEG_EXPECTED))  # the JOBNEG probes below never ran
        return
    fi
    MATRIX="${MATRIX}" FN="${fn}" ROLES_LIB="${PWD}/scripts/_roles-lib.sh" \
    MATRIX_OMNIBUS_RAM_GB="${MATRIX_OMNIBUS_RAM_GB}" \
        bash <<'JOB_EOF' >"${out}" 2>"${TMP_DIR}/job.err"
set -u
# THE ROLE VOCABULARY, sourced exactly as build-image.sh sources it. The extracted
# resolve_build_target() body CALLS hugmesh_role_for / hugmesh_role_keyprofile; a
# probe that omitted them would see every row reject and would report a total
# channel outage as if it were a real regression.
# shellcheck disable=SC1090
source "${ROLES_LIB}"
# the extracted-verbatim resolve_build_target() + every variable it reads or
# writes (mirrors build-image.sh's own top-level initialisation)
HARDWARE_CLASS="" IMAGE_TYPE="" RAM_GB_OUT="" ORANGEPI4LTS_FLAVOR_OUT=""
PLATFORM="" BUILD_ROLE="" RPI5_BOARD_OUT="" RPI5_STANDALONE=false \
    FRITE_BOARD_OUT="" FRITE_FLAVOR_OUT="" FRITE_STANDALONE=false \
JETSON_BOARD_OUT="" ORANGEPI5_BOARD_OUT="" ORANGEPI5_FLAVOR_OUT="" ORANGEPI5_STANDALONE=false \
    ORANGEPIZERO2_FLAVOR_OUT="" ORANGEPIZERO2_STANDALONE=false KEYS_ROLE=""
# shellcheck disable=SC1090
source "${FN}"

# resolve HW TYPE — reset the output vars, then run the REAL worker function
resolve() {
    HARDWARE_CLASS="$1" IMAGE_TYPE="$2"
    PLATFORM="" BUILD_ROLE="" RPI5_BOARD_OUT="" RPI5_STANDALONE=false \
        FRITE_BOARD_OUT="" FRITE_FLAVOR_OUT="" FRITE_STANDALONE=false \
    JETSON_BOARD_OUT="" ORANGEPI5_BOARD_OUT="" ORANGEPI5_FLAVOR_OUT="" ORANGEPI5_STANDALONE=false \
        ORANGEPIZERO2_FLAVOR_OUT="" ORANGEPIZERO2_STANDALONE=false KEYS_ROLE=""
    resolve_build_target
}

# DRIFT CANARY (fail-loud): a known-good cell must resolve to the expected
# outputs BEFORE the walk is trusted. If build-image.sh renames the function's
# output variables (PLATFORM/BUILD_ROLE/…), every row assertion below would
# compare empty strings and pass vacuously — this canary trips first instead.
# `be-gpu` is now an ALIAS, not a spelling the channel emits: the HARDWARE_CLASS
# charset bans "+", which is the only reason that hyphen form ever existed, and the
# canonical `backend-gpu` needs no workaround. The canary keeps using the alias on
# purpose — it proves the permanent input compatibility AND the canonical output.
if ! resolve x86.be-gpu primary \
   || [ "${PLATFORM}" != x86 ] || [ "${BUILD_ROLE}" != "backend-gpu" ]; then
    echo "JOBDRIFT FAIL canary x86.be-gpu/primary — got PLATFORM='${PLATFORM}' BUILD_ROLE='${BUILD_ROLE}'; resolve_build_target's outputs drifted — update this probe"
    exit 3
fi

while IFS=$'\t' read -r platform role env board flavor desktop; do
    case "${platform}" in \#*|"") continue ;; esac
    [ "${board}" = "-" ]   && board=""
    [ "${flavor}" = "-" ]  && flavor=""
    [ "${desktop}" = "-" ] && desktop=""
    row="${platform}/${role}/${env}${board:+ board=${board}}${flavor:+ flavor=${flavor}}${desktop:+ desktop=${desktop}}"
    # Map the row onto the worker's HARDWARE_CLASS convention (build-image.sh
    # header): dot-delimited, "+" spelled "-" (the charset has no "+"), client
    # roles ride IMAGE_TYPE=client, node roles IMAGE_TYPE=primary. This
    # channel has NO env axis (the Job contract carries no hardening-tier
    # field — every Job build gets the fail-secure prod posture) and no frite
    # desktop axis (the worker builds the builder default), so test/prod (and
    # light/none) rows deliberately probe the same whitelist cell.
    case "${platform}" in
        rpi5)   hw="rpi5.${role}${board:+.${board}}"; type=primary
                # omnibus carries the RAM field (16 GB: the smallest omnibus accepts)
                [ "${role}" = omnibus ] && hw="rpi5.omnibus.${board:-rpi5}.${MATRIX_OMNIBUS_RAM_GB}gb" ;;
        x86)    hw="x86.${role/+/-}"
                case "${role}" in
                    laptop|chromebook|desktop|standalone-*) type=client ;;
                    *)                                      type=primary ;;
                esac ;;
        frite)  hw="frite.${board}.${flavor}"; type=client ;;
        jetson) hw="jetson.${role}.${board}"; type=primary ;;
        orangepi5)     case "${role}" in
                           pki|backend|frontend) hw="orangepi5.${role}.${board}"; type=primary ;;
                           omnibus) hw="orangepi5.omnibus.${board}.${MATRIX_OMNIBUS_RAM_GB}gb"; type=primary ;;
                           *) hw="orangepi5.${board}.${flavor}"; type=client ;;
                       esac ;;
        orangepizero2) hw="orangepizero2.${flavor}"; type=client ;;
        orangepizero2w) hw="orangepizero2w.${flavor}"; type=client ;;
        orangepizero3) hw="orangepizero3.${flavor}"; type=client ;;
        orangepi3-lts) hw="orangepi3-lts.${flavor}"; type=client ;;
        orangepi4-lts) case "${role}" in
                           frontend) hw="orangepi4-lts.frontend"; type=primary ;;
                           *) hw="orangepi4-lts.${flavor}"; type=client ;;
                       esac ;;
        *)      echo "JOB FAIL ${row} — unknown platform"; continue ;;
    esac
    if { [ "${platform}" = frite ] || [ "${platform}" = orangepi5 ] || [ "${platform}" = orangepizero2 ] || [ "${platform}" = orangepizero2w ] || [ "${platform}" = orangepizero3 ] || [ "${platform}" = orangepi3-lts ] || [ "${platform}" = orangepi4-lts ]; } \
       && [ "${flavor}" = both ]; then
        # flavor=both builds TWO artifacts; the worker's single-imageRef
        # ingest contract deliberately REJECTS it (build-image.sh's frite
        # convention note, mirrored by orangepi5/orangepizero2). The
        # documented behavior for this cell is a clean refusal — assert
        # exactly that, never acceptance.
        if resolve "${hw}" "${type}"; then
            echo "JOB FAIL ${row} — flavor=both must be rejected (single-imageRef ingest contract), got acceptance"
        else
            echo "JOB PASS ${row} (documented flavor=both rejection)"
        fi
        continue
    fi
    if ! resolve "${hw}" "${type}"; then
        echo "JOB FAIL ${row} — HARDWARE_CLASS=${hw} IMAGE_TYPE=${type} rejected (whitelist drifted from matrix.tsv?)"
        continue
    fi
    # standalone-shaped rows (rpi5's "standalone-desktop" role / frite|
    # orangepi5|orangepizero2's "standalone" flavor) resolve to a DIFFERENT
    # real value than the row's raw token (role -> "desktop", flavor ->
    # "installer") plus a *_STANDALONE flag going true — compute the expected
    # values here instead of asserting the raw token verbatim.
    expect_role="${role}"
    expect_flavor="${flavor}"
    expect_standalone=false
    if [ "${platform}" = rpi5 ] && [ "${role}" = standalone-desktop ]; then
        expect_role="desktop"
        expect_standalone=true
    fi
    if { [ "${platform}" = frite ] || [ "${platform}" = orangepi5 ] || [ "${platform}" = orangepizero2 ] || [ "${platform}" = orangepizero2w ] || [ "${platform}" = orangepizero3 ] || [ "${platform}" = orangepi3-lts ] || [ "${platform}" = orangepi4-lts ]; } \
       && [ "${flavor}" = standalone ]; then
        expect_flavor="installer"
        expect_standalone=true
    fi
    miss=""
    [ "${PLATFORM}" = "${platform}" ] || miss+=" PLATFORM(got '${PLATFORM}')"
    case "${platform}" in
        rpi5)
            expect_board="${board:-rpi5}"
            [ "${BUILD_ROLE}" = "${expect_role}" ]          || miss+=" BUILD_ROLE(got '${BUILD_ROLE}')"
            [ "${RPI5_BOARD_OUT}" = "${expect_board}" ] || miss+=" RPI5_BOARD_OUT(got '${RPI5_BOARD_OUT}')"
            if [ "${role}" = omnibus ]; then
                [ "${RAM_GB_OUT}" = "${MATRIX_OMNIBUS_RAM_GB}" ] || miss+=" RAM_GB_OUT(got '${RAM_GB_OUT}')"
            fi
            if ${expect_standalone}; then
                [ "${RPI5_STANDALONE}" = true ] || miss+=" RPI5_STANDALONE(got '${RPI5_STANDALONE}')"
            fi
            ;;
        frite)
            [ "${FRITE_BOARD_OUT}" = "${board}" ]   || miss+=" FRITE_BOARD_OUT(got '${FRITE_BOARD_OUT}')"
            [ "${FRITE_FLAVOR_OUT}" = "${expect_flavor}" ] || miss+=" FRITE_FLAVOR_OUT(got '${FRITE_FLAVOR_OUT}')"
            if ${expect_standalone}; then
                [ "${FRITE_STANDALONE}" = true ] || miss+=" FRITE_STANDALONE(got '${FRITE_STANDALONE}')"
            fi
            ;;
        jetson)
            [ "${BUILD_ROLE}" = "${expect_role}" ]        || miss+=" BUILD_ROLE(got '${BUILD_ROLE}')"
            [ "${JETSON_BOARD_OUT}" = "${board}" ] || miss+=" JETSON_BOARD_OUT(got '${JETSON_BOARD_OUT}')"
            ;;
        orangepi5)
            [ "${ORANGEPI5_BOARD_OUT}" = "${board}" ]   || miss+=" ORANGEPI5_BOARD_OUT(got '${ORANGEPI5_BOARD_OUT}')"
            case "${role}" in
                pki|backend|frontend|omnibus)
                    [ "${BUILD_ROLE}" = "${role}" ] || miss+=" BUILD_ROLE(got '${BUILD_ROLE}')" ;;
                *)  [ -z "${BUILD_ROLE}" ] || miss+=" BUILD_ROLE(got '${BUILD_ROLE}', want empty for the desktop)" ;;
            esac
            [ "${ORANGEPI5_FLAVOR_OUT}" = "${expect_flavor}" ] || miss+=" ORANGEPI5_FLAVOR_OUT(got '${ORANGEPI5_FLAVOR_OUT}')"
            if ${expect_standalone}; then
                [ "${ORANGEPI5_STANDALONE}" = true ] || miss+=" ORANGEPI5_STANDALONE(got '${ORANGEPI5_STANDALONE}')"
            fi
            ;;
        orangepizero2)
            [ "${ORANGEPIZERO2_FLAVOR_OUT}" = "${expect_flavor}" ] || miss+=" ORANGEPIZERO2_FLAVOR_OUT(got '${ORANGEPIZERO2_FLAVOR_OUT}')"
            if ${expect_standalone}; then
                [ "${ORANGEPIZERO2_STANDALONE}" = true ] || miss+=" ORANGEPIZERO2_STANDALONE(got '${ORANGEPIZERO2_STANDALONE}')"
            fi
            ;;
        orangepizero2w)
            [ "${ORANGEPIZERO2W_FLAVOR_OUT}" = "${expect_flavor}" ] || miss+=" ORANGEPIZERO2W_FLAVOR_OUT(got '${ORANGEPIZERO2W_FLAVOR_OUT}')"
            if ${expect_standalone}; then
                [ "${ORANGEPIZERO2W_STANDALONE}" = true ] || miss+=" ORANGEPIZERO2W_STANDALONE(got '${ORANGEPIZERO2W_STANDALONE}')"
            fi
            ;;
        orangepizero3)
            [ "${ORANGEPIZERO3_FLAVOR_OUT}" = "${expect_flavor}" ] || miss+=" ORANGEPIZERO3_FLAVOR_OUT(got '${ORANGEPIZERO3_FLAVOR_OUT}')"
            if ${expect_standalone}; then
                [ "${ORANGEPIZERO3_STANDALONE}" = true ] || miss+=" ORANGEPIZERO3_STANDALONE(got '${ORANGEPIZERO3_STANDALONE}')"
            fi
            ;;
        orangepi3-lts)
            [ "${ORANGEPI3LTS_FLAVOR_OUT}" = "${expect_flavor}" ] || miss+=" ORANGEPI3LTS_FLAVOR_OUT(got '${ORANGEPI3LTS_FLAVOR_OUT}')"
            if ${expect_standalone}; then
                [ "${ORANGEPI3LTS_STANDALONE}" = true ] || miss+=" ORANGEPI3LTS_STANDALONE(got '${ORANGEPI3LTS_STANDALONE}')"
            fi
            ;;
        orangepi4-lts)
            [ "${ORANGEPI4LTS_FLAVOR_OUT}" = "${expect_flavor}" ] || miss+=" ORANGEPI4LTS_FLAVOR_OUT(got '${ORANGEPI4LTS_FLAVOR_OUT}')"
            if [ "${role}" = frontend ]; then
                [ "${BUILD_ROLE}" = frontend ] || miss+=" BUILD_ROLE(got '${BUILD_ROLE}')"
            fi
            if ${expect_standalone}; then
                [ "${ORANGEPI4LTS_STANDALONE}" = true ] || miss+=" ORANGEPI4LTS_STANDALONE(got '${ORANGEPI4LTS_STANDALONE}')"
            fi
            ;;
        *)
            [ "${BUILD_ROLE}" = "${expect_role}" ]        || miss+=" BUILD_ROLE(got '${BUILD_ROLE}')"
            ;;
    esac
    if [ -n "${miss}" ]; then
        echo "JOB FAIL ${row} — resolved wrong target:${miss}"
    else
        echo "JOB PASS ${row}"
    fi
done < "${MATRIX}"

# ── JOB negative probes: bogus HARDWARE_CLASS tokens must be REJECTED ────────
# (never silently defaulted to a real build target — build-image.sh's own
# "an unrecognized combination is a clean FAILED ingest" rule)
expect_reject() { # NAME HW TYPE
    if resolve "$2" "$3"; then
        echo "JOBNEG FAIL $1 — expected rejection, resolved PLATFORM='${PLATFORM}' BUILD_ROLE='${BUILD_ROLE}'"
    else
        echo "JOBNEG PASS $1"
    fi
}
expect_reject "x86: bogus role"           x86.bogus primary
expect_reject "bare legacy: bogus role"   bogus     client
expect_reject "rpi5: node role as client" rpi5.pki  client
# ARM standalone-posture grammar negatives (see docker/build-image.sh's
# "ARM STANDALONE GAP"/"JETSON STANDALONE EXCEPTION" header notes):
#  - jetson deliberately has NO standalone token at all — a jetson
#    HARDWARE_CLASS shaped like one must fall through to the same generic
#    "unsupported combination" rejection as any other bogus role, never a
#    silent accept.
#  - rpi5 is never a client-image-type platform, INCLUDING with the new
#    standalone-desktop role token (the IMAGE_TYPE=client guard at the top of
#    the rpi5 case arm runs before the role is even parsed, so this must
#    reject exactly like the existing bare rpi5.pki/client probe above).
expect_reject "jetson: standalone-shaped role rejected" jetson.standalone-desktop.orin-nano primary
expect_reject "rpi5: standalone-desktop role as client" rpi5.standalone-desktop.rpi4 client
# The RAM gate on the Job channel (omnibus needs the "<N>gb" field and 16 GB+,
# backend 8 GB+), and the Orange Pi node grammar's refusals.
expect_reject "rpi5: omnibus without the RAM field"     rpi5.omnibus.rpi5 primary
expect_reject "rpi5: omnibus with 4 GB"                  rpi5.omnibus.rpi4.4gb primary
expect_reject "rpi5: omnibus with 8 GB"                  rpi5.omnibus.rpi5.8gb primary
expect_reject "rpi5: omnibus on a Pi 4 (8 GB at most)"   rpi5.omnibus.rpi4.16gb primary
expect_reject "rpi5: backend with 4 GB"                  rpi5.backend.rpi4.4gb primary
expect_reject "orangepi5: omnibus with 8 GB"             orangepi5.omnibus.orange-pi-5.8gb primary
expect_reject "orangepi5: backend with 4 GB"             orangepi5.backend.orange-pi-5.4gb primary
expect_reject "rpi5: backend with 2 GB"                  rpi5.backend.rpi4.2gb primary
expect_reject "orangepi5: omnibus without the RAM field" orangepi5.omnibus.orange-pi-5 primary
expect_reject "orangepi5: edge-ai is not an Orange Pi node role" orangepi5.edge-ai.orange-pi-5 primary
expect_reject "orangepi5: node role as client"           orangepi5.pki.orange-pi-5 client
expect_reject "orangepi4-lts: omnibus (4 GB board)"      orangepi4-lts.omnibus.8gb primary
expect_reject "orangepi4-lts: pki (16 GB eMMC)"          orangepi4-lts.pki primary
JOB_EOF
    local rc=$?
    JOB_PASS=$(grep -c '^JOB PASS' "${out}" || true)
    JOB_FAIL=$(grep -c '^JOB FAIL' "${out}" || true)
    # the child's negative probes count toward the NEG bucket; FAIL-CLOSED like
    # the menu child's threading probes: JOBNEG_EXPECTED expected, shortfall = failures.
    local jneg_pass
    jneg_pass=$(grep -c '^JOBNEG PASS' "${out}" || true)
    NEG_PASS=$((NEG_PASS + jneg_pass))
    NEG_FAIL=$((NEG_FAIL + JOBNEG_EXPECTED - jneg_pass))
    # FAIL-CLOSED: a crashed job child (drift canary, set -u trip, …) is a
    # channel failure, never "0 rows = 0 failures" (the completeness gate
    # below backstops this too).
    if [ ${rc} -ne 0 ]; then
        _fail JOB "channel" "job child exited ${rc}" "${TMP_DIR}/job.err"
        JOB_FAIL=$((JOB_FAIL+1))
    fi
    _fail_line "$(grep -E '^(JOB|JOBNEG|JOBDRIFT) FAIL' "${out}" || true)"
}

# ── threading checks: STANDALONE_FLAGS + IMG_FLAGS must reach the builder argv ──
# (make -n) The menu routes every extra builder flag through STANDALONE_FLAGS on
# the x86-% / jetson / jetson-% / frite targets, and the 'Image flags' knob
# through IMG_FLAGS on ALL of them; a recipe that silently drops either voids
# that knob for the whole platform (the jetson-menu / frite re-verify audit
# findings), so prove both expansions with probe tokens. (The MENU→MAKE leg of
# the same guarantee is probed end-to-end inside run_menu_channel's child.)
run_threading_checks() {
    local t out="${TMP_DIR}/thr.out"
    for t in x86-pki x86-standalone-thin jetson jetson-edge-ai frite orangepi5 orangepizero2 orangepizero2w orangepizero3 orangepi3-lts orangepi4-lts; do
        if make -n "${t}" NATIVE=1 STANDALONE_FLAGS='--matrix-sf-probe' >"${out}" 2>&1 \
           && grep -q -- '--matrix-sf-probe' "${out}"; then
            THR_PASS=$((THR_PASS+1))
        else
            _fail THREAD "make ${t}" "STANDALONE_FLAGS not threaded into the recipe" "${out}"
            THR_FAIL=$((THR_FAIL+1))
        fi
    done
    for t in rpi-backend x86-pki frite jetson jetson-edge-ai orangepi5 orangepizero2 orangepizero2w orangepizero3 orangepi3-lts orangepi4-lts; do
        if make -n "${t}" NATIVE=1 IMG_FLAGS='--matrix-if-probe' >"${out}" 2>&1 \
           && grep -q -- '--matrix-if-probe' "${out}"; then
            THR_PASS=$((THR_PASS+1))
        else
            _fail THREAD "make ${t}" "IMG_FLAGS not threaded into the recipe" "${out}"
            THR_FAIL=$((THR_FAIL+1))
        fi
    done
}

# ── GUI→BUILDER flag-threading probes (GUITHR — the GUI channel's MENUTHR) ─────
# One probe = config JSON -> `--print-command --backend native` -> assert every
# expected token in the printed argv -> re-run that EXACT command against the
# REAL builder with --print-plan appended and assert acceptance (plus PLAN_*
# facts where the builder exposes one). Catches BOTH silent-drop (field never
# reaches argv) and vacuous threading (emitted flag the builder would reject) —
# the same live-proven failure class the standalone matrix rows had.
# Expectation grammar: 'token'  must appear in the printed command
#                      '!token' must NOT appear in the printed command
#                      'PLAN:pat' / 'PLAN:!pat'  must (not) match the plan output
GUITHR_EXPECTED=79   # fail-closed: keep in sync with the guithr call list below
                     # (68 on main, plus the 5 gDW* desktop-weight precedence/
                     # agreement probes from the desktop-axis-honesty branch)
                     # (66 before that — incl. the 2 orangepizero2w + 2
                     # orangepizero3 probes — plus the 2 orangepi3-lts probes)
                     # (51 + packages_add/packages_drop, WS-BUILDER emission flip;
                     # + superdomain mesh-x86/mesh-rpi5/standalone-absent, WS-SUPER-B;
                     # + chromebook standalone-desktop discoverability)
GUITHR_RUN=0

guithr() { # NAME CFG-JSON EXPECT...
    local name="$1" json="$2"; shift 2
    local cfg="${TMP_DIR}/guithr.json" out="${TMP_DIR}/guithr.out" plan="${TMP_DIR}/guithr.plan"
    GUITHR_RUN=$((GUITHR_RUN+1))
    printf '%s\n' "${json}" >"${cfg}"
    # STDOUT ONLY — see check_gui: "${out}" is the ARGV channel (the expectation greps read
    # it and gui_plan_from_command EXECUTES its first line). A merged stderr warning became
    # line 1 and was run as the command, failing every node-role probe with
    # "builder-rejected-argv". Stderr still surfaces in the FAIL tail below.
    if ! (cd studio && "${PYTHON}" -m hugmesh_studio --print-command \
            --config "${cfg}" --backend native --generator-dir "${REPO_DIR}") \
            >"${out}" 2>"${out}.err"; then
        cat "${out}.err" >>"${out}"
        _fail GUITHR "${name}" "--print-command exited non-zero" "${out}"
        THR_FAIL=$((THR_FAIL+1)); return
    fi
    local miss="" e
    for e in "$@"; do
        case "${e}" in
            PLAN:*) ;;   # plan-side, checked after the plan run below
            !*)     grep -q -- "${e#!}" "${out}" && miss+=" LEAKED:'${e#!}'" ;;
            *)      grep -q -- "${e}" "${out}" || miss+=" '${e}'" ;;
        esac
    done
    # ALWAYS prove builder acceptance — flag-present is not flag-accepted.
    if [ -z "${miss}" ]; then
        if ! gui_plan_from_command "${out}" "${plan}"; then
            miss+=" builder-rejected-argv(--print-plan rc!=0)"
            cat "${plan}" >>"${out}"   # surface the builder's error in the FAIL tail
        else
            for e in "$@"; do
                case "${e}" in
                    PLAN:!*) grep -q -- "${e#PLAN:!}" "${plan}" && miss+=" PLAN-LEAKED:'${e#PLAN:!}'" ;;
                    PLAN:*)  grep -q -- "${e#PLAN:}" "${plan}" || miss+=" PLAN:'${e#PLAN:}'" ;;
                esac
            done
        fi
    fi
    if [ -n "${miss}" ]; then
        _fail GUITHR "${name}" "missing/mismatched:${miss}" "${out}"; THR_FAIL=$((THR_FAIL+1))
    else
        THR_PASS=$((THR_PASS+1))
    fi
}

run_gui_threading_checks() {
    # fixtures for flags whose values the builder existence-checks BEFORE the plan
    local FIX="${TMP_DIR}/guithr-fix"
    mkdir -p "${FIX}/keysusb/Keys"
    printf '# matrix-probe brand profile (comment-only; CLI still wins)\n' >"${FIX}/brand.conf"
    touch "${FIX}/keysusb/Keys/kernel_key.pem" "${FIX}/keysusb/Keys/kernel_key.der" \
          "${FIX}/seedpkgs.list" "${FIX}/home.tar" "${FIX}/seedcode"

    # ── x86 ──
    guithr g1-cluster-domain-mesh-node \
        '{"platform":"x86","role":"backend","mode":"mesh","env":"test","cluster_domain":"acme.example"}' \
        '--cluster-domain acme.example' 'PLAN:^PLAN_CLUSTER_DOMAIN=acme.example$'
    guithr g1-cluster-domain-cloud-client \
        '{"platform":"x86","role":"desktop","mode":"cloud","env":"test","cluster_domain":"acme.example"}' \
        '--cluster-domain acme.example' 'PLAN:^PLAN_CLUSTER_DOMAIN=acme.example$'
    guithr g3-brand-profile-x86 \
        '{"platform":"x86","role":"backend","mode":"mesh","env":"test","brand_profile":"'"${FIX}"'/brand.conf"}' \
        "--config ${FIX}/brand.conf"
    guithr g4-release-state-x86 \
        '{"platform":"x86","role":"backend","mode":"mesh","env":"test","release_state":"public"}' \
        '--release-state public'
    guithr g6-games-domain-x86 \
        '{"platform":"x86","role":"backend","mode":"mesh","env":"test","games_domain":"games.acme.example"}' \
        '--games-domain games.acme.example'
    guithr g18-person-role-and-domains \
        '{"platform":"x86","role":"desktop","mode":"cloud","env":"test","person_role":"admin","domains":[{"name":"d.acme.example"}]}' \
        '--person-role admin' '--domains d.acme.example' 'PLAN:^PLAN_PERSON_ROLE=admin$'
    # ── desktop-weight PRECEDENCE (the cloud/x86/desktop/thin phantom fix): the
    # 'desktop' role's full-weight default applies ONLY when the operator did not
    # pass --desktop — an explicit thin must thread through unclobbered (the old
    # [ thin ] && full arm silently upgraded it, making desktop+thin unbuildable).
    guithr gDW1-desktop-role-default-full \
        '{"platform":"x86","role":"desktop","mode":"cloud","env":"test"}' \
        '!--desktop' 'PLAN:^PLAN_DESKTOP=full$'
    guithr gDW2-desktop-role-explicit-thin-honored \
        '{"platform":"x86","role":"desktop","mode":"cloud","env":"test","desktop":"thin"}' \
        '--desktop thin' 'PLAN:^PLAN_DESKTOP=thin$'
    guithr gDW3-desktop-role-explicit-full \
        '{"platform":"x86","role":"desktop","mode":"cloud","env":"test","desktop":"full"}' \
        '--desktop full' 'PLAN:^PLAN_DESKTOP=full$'
    # ── weight-pinning standalone roles: an explicit --desktop AGREEING with the
    # role-name pin stays accepted (the contradictory case is a NEG hard-error).
    guithr gDW4-standalone-thin-agreeing-explicit \
        '{"platform":"x86","role":"standalone-thin","mode":"standalone","env":"test","desktop":"thin"}' \
        '--desktop thin' 'PLAN:^PLAN_DESKTOP=thin$'
    guithr gDW5-standalone-thick-agreeing-explicit \
        '{"platform":"x86","role":"standalone-thick","mode":"standalone","env":"test","desktop":"full"}' \
        '--desktop full' 'PLAN:^PLAN_DESKTOP=full+capable$'
    guithr g26-identity-x86 \
        '{"platform":"x86","role":"standalone-thick","mode":"standalone","env":"test","hostname":"myhost","timezone":"America/New_York","user":"bob"}' \
        '--hostname myhost' '--timezone America/New_York' '--user bob' 'PLAN:^PLAN_HOSTNAME=myhost$'
    guithr g27-node-fallback-creds \
        '{"platform":"x86","role":"backend","mode":"mesh","env":"test","user_password":"pw","root_password":"pw2"}' \
        '--user-password pw' '--root-password pw2'
    guithr g21-capable-composable \
        '{"platform":"x86","role":"laptop","mode":"cloud","env":"test","capable":true}' \
        '--capable' 'PLAN:capable=true'
    guithr g22-unaffiliated-composable \
        '{"platform":"x86","role":"standalone-thin","mode":"standalone","env":"test","unaffiliated":true}' \
        '--unaffiliated' 'PLAN:^PLAN_UNAFFILIATED=true$'
    # Chromebook DESKTOP discoverability (coreboot/UEFI laptop image, ADR-16): a
    # first-class desktop selection in standalone mode too (no mesh/SSO), not only as a
    # cloud client — the request's Chromebook ask. Builder-accepted, role-class client.
    guithr g-chromebook-standalone-desktop \
        '{"platform":"x86","role":"chromebook","mode":"standalone","env":"test"}' \
        '--role chromebook' '--no-tailscale' '--no-sso' \
        'PLAN:^PLAN_ROLE=chromebook$' 'PLAN:^PLAN_ROLE_CLASS=client$'
    guithr g29-mesh-pins-x86 \
        '{"platform":"x86","role":"backend","mode":"mesh","env":"test","tailscale":true,"headscale_version":"0.23.0","tailscale_version":"1.60.0","skip_tailscale":true}' \
        '--headscale-version 0.23.0' '--tailscale-version 1.60.0' '--skip-tailscale' \
        'PLAN:^PLAN_MESH=headscale=0.23.0,tailscale=skip$'
    guithr g33-nvidia-cuda \
        '{"platform":"x86","role":"backend-gpu","mode":"mesh","env":"test","gpu_driver":"nvidia","nvidia_cuda":true}' \
        '--gpu-driver nvidia' '--nvidia-cuda' 'PLAN:^PLAN_CUDA=true$'
    guithr g33-grub-theme \
        '{"platform":"x86","role":"desktop","mode":"cloud","env":"test","grub_theme":"/tmp/gt"}' \
        '--grub-theme /tmp/gt'
    guithr g5-secure-boot-on \
        '{"platform":"x86","role":"backend","mode":"mesh","env":"test","secure_boot":"on"}' \
        '--secure-boot' 'PLAN:secure_boot=true'
    guithr g5-secure-boot-off \
        '{"platform":"x86","role":"backend","mode":"mesh","env":"test","secure_boot":"off"}' \
        '--no-secure-boot' 'PLAN:secure_boot=false'
    guithr g5-keys-usb-chain \
        '{"platform":"x86","role":"backend","mode":"mesh","env":"test","keys_usb":"'"${FIX}"'/keysusb","secureboot_key":"'"${FIX}"'/keysusb/Keys/kernel_key.pem","secureboot_cert":"'"${FIX}"'/keysusb/Keys/kernel_key.der"}' \
        "--keys-usb ${FIX}/keysusb" '--secureboot-key' '--secureboot-cert'
    guithr g13-explicit-none-services \
        '{"platform":"x86","role":"backend","mode":"mesh","env":"test","optional_services":["none"]}' \
        "--optional-services ''" 'PLAN:^PLAN_OPTIONAL_SERVICES=none$'
    # #384 anubis tri-state: the Studio's own --print-command, then the real builder's
    # --print-plan, so the token is proved to be READ by the builder, not just emitted.
    guithr g384-anubis-force-off \
        '{"platform":"x86","role":"backend","mode":"mesh","env":"prod","anubis":"off"}' \
        '--optional-services -anubis' '!--exclude-services' \
        'PLAN:^PLAN_OPTIONAL_SERVICES=akkoma tuwunel phpbb -anubis$'
    guithr g384-anubis-force-off-with-none \
        '{"platform":"x86","role":"backend","mode":"mesh","env":"prod","anubis":"off","optional_services":["none"]}' \
        '--optional-services -anubis' "--exclude-services 'akkoma tuwunel phpbb'" \
        'PLAN:^PLAN_OPTIONAL_SERVICES=-anubis$'
    guithr g384-anubis-force-on \
        '{"platform":"x86","role":"backend","mode":"mesh","env":"test","anubis":"on"}' \
        "--optional-services 'akkoma tuwunel phpbb anubis'" \
        'PLAN:^PLAN_OPTIONAL_SERVICES=akkoma tuwunel phpbb anubis$'
    guithr g14-all-services \
        '{"platform":"x86","role":"backend","mode":"mesh","env":"test","optional_services":["all"]}' \
        '--all-services' 'PLAN:^PLAN_OPTIONAL_SERVICES=.*akkoma'
    guithr g14-exclude-services \
        '{"platform":"x86","role":"backend","mode":"mesh","env":"test","optional_services":["all"],"exclude_services":["games","owncast"]}' \
        "--exclude-services 'games owncast'" 'PLAN:!^PLAN_OPTIONAL_SERVICES=.*games'
    guithr g23-x86-artifacts \
        '{"platform":"x86","role":"backend","mode":"mesh","env":"test","build_img":"off","live_iso":"on","installer_iso":true,"build_tar":"on"}' \
        '--no-img' '--live-iso' '--installer-iso' '--tar' \
        'PLAN:^PLAN_ARTIFACTS=stage4.tar.xz,live.iso,installer.iso,fs.tar.xz$'
    guithr g25-grow-x86 \
        '{"platform":"x86","role":"backend","mode":"mesh","env":"test","grow":"16G"}' \
        '--grow 16G' 'PLAN:grow=16g'
    guithr g31-home-extras \
        '{"platform":"x86","role":"standalone-thick","mode":"standalone","env":"test","home_seed_code_from":"'"${FIX}"'/seedcode","include_home_archive":"'"${FIX}"'/home.tar","seed_packages_from":"'"${FIX}"'/seedpkgs.list"}' \
        '--home-seed-code-from' '--include-home-archive' '--seed-packages-from'
    guithr g32-media-data-set \
        '{"platform":"x86","role":"standalone-thick","mode":"standalone","env":"test","media_data":"off","media_label":"DATA","no_vaults":true}' \
        '--no-media-data' '--media-label DATA' '--no-vaults' 'PLAN:media_data=false'
    guithr g34-force-off-tristates \
        '{"platform":"x86","role":"backend","mode":"mesh","env":"test","aide":"off","tor_onion_service":"off","character_studio":"off","character_forge":"off","edge_ai_service":"off","sunshine":"off"}' \
        '--no-aide' '--no-tor' '--no-character-studio' '--no-character-forge' '--no-edge-ai' '--no-sunshine'
    # sunshine (thin-desktop stream host, §8b): the with-channel on a tailnet
    # CLIENT desktop — the only surface the builder applies it to (elsewhere it
    # warn-drops, the loud-harmless-no-op convention).
    guithr g34-with-sunshine-client \
        '{"platform":"x86","role":"laptop","mode":"cloud","env":"test","sunshine":true}' \
        '--with-sunshine'
    # character-forge (3D maker multi-app slug): the lone tri-state flag pair on
    # BOTH channels of the tri-state (with/no), plus the slug through the
    # --optional-services checklist path (x86 + rpi5 parity below).
    guithr g34-with-character-forge \
        '{"platform":"x86","role":"backend","mode":"mesh","env":"test","character_forge":true}' \
        '--with-character-forge' 'PLAN:^PLAN_OPTIONAL_SERVICES=.*character-forge'
    guithr g13-character-forge-slug-in-services \
        '{"platform":"x86","role":"backend","mode":"mesh","env":"test","optional_services":["akkoma","character-forge"]}' \
        "--optional-services 'akkoma character-forge'" 'PLAN:^PLAN_OPTIONAL_SERVICES=.*character-forge'
    guithr g30-image-stamps \
        '{"platform":"x86","role":"backend","mode":"mesh","env":"test","release_tag":"rc1","version":"1.2.3"}' \
        '--release-tag rc1' '--version 1.2.3'
    guithr g38-plumbing-x86 \
        '{"platform":"x86","role":"backend","mode":"mesh","env":"test","skip_kernel":true,"skip_clean":true,"distdir":"/tmp","build_subdir":"sub","seed_url":"http://s/x"}' \
        '--skip-kernel' '--skip-clean' '--distdir /tmp' '--build-subdir sub' '--seed-url http://s/x'
    guithr g2-headscale-url-env-passthrough \
        '{"platform":"x86","role":"backend","mode":"mesh","env":"test","headscale_url":"https://hs.acme.example"}' \
        'env HEADSCALE_URL=https://hs.acme.example' '!--headscale-url'
    # ── package deltas (WS-BUILDER emission flip): --packages-add appends explicit
    # atoms to the resolved set; --packages-drop of a NON-mandatory atom is honored.
    guithr g9-packages-add \
        '{"platform":"x86","role":"backend","mode":"mesh","env":"test","packages_add":"app-editors/vim app-misc/tmux"}' \
        '--packages-add' 'app-editors/vim' 'PLAN:^PLAN_PACKAGES_ADD=app-editors/vim app-misc/tmux$'
    guithr g9-packages-drop \
        '{"platform":"x86","role":"backend","mode":"mesh","env":"test","packages_drop":"app-editors/nano"}' \
        '--packages-drop' 'app-editors/nano' 'PLAN:^PLAN_PACKAGES_DROP=app-editors/nano$'
    # ── the Desktop step (core/desktop_spec.py -> scripts/_desktop-config-lib.sh):
    # sessions, default session, VIDEO_CARDS override, apps (native folded into the ONE
    # --packages-add, Flatpak), Python, the portage overlay — accepted by the REAL
    # builder's argv validation (dc_validate) and visible in its plan; nothing on a node.
    guithr g-desktop-step-x86 \
        '{"platform":"x86","role":"chromebook","mode":"standalone","env":"test","desktop_spec":{"sessions":["i3","picom"],"default_session":"i3","video_cards":["intel","virgl"],"apps":[{"id":"obs-studio","label":"OBS","delivery":"native","atom":"media-video/obs-studio"},{"id":"firefox","label":"Firefox","delivery":"flatpak","flatpak":"org.mozilla.firefox","remote":"flathub"}],"python_extra_targets":["python3_13"],"use_lines":[">=media-video/ffmpeg-7.1.5 opus x264"],"keyword_lines":["=media-video/obs-studio-32.2.2 ~amd64"]}}' \
        "--desktop-sessions 'i3 picom'" '--default-session i3' "--video-cards 'intel virgl'" \
        '--flatpak-apps flathub:org.mozilla.firefox' '--python-extra-targets python3_13' \
        'PLAN:^PLAN_DESKTOP_SESSIONS=i3 picom$' 'PLAN:^PLAN_DEFAULT_SESSION=i3$' \
        'PLAN:^PLAN_PACKAGES_ADD=media-video/obs-studio x11-wm/i3 x11-misc/picom sys-apps/flatpak$' \
        'PLAN:^PLAN_PORTAGE_OVERLAY=2 line(s)$' 'PLAN:^PLAN_VIDEO_CARDS_OVERRIDE=intel virgl$'
    guithr g-desktop-step-rpi5 \
        '{"platform":"rpi5","role":"rpi5-desktop","mode":"mesh","env":"test","desktop_spec":{"default_session":"openbox","sessions":["i3"],"use_lines":["media-libs/mesa vulkan"],"keyword_lines":["gui-wm/labwc ~arm64"]}}' \
        '--default-session openbox' "--package-use 'media-libs/mesa vulkan'" '!--desktop-sessions' \
        'PLAN:^PLAN_DEFAULT_SESSION=openbox$' 'PLAN:^PLAN_PORTAGE_OVERLAY=2 line(s)$'
    guithr g-desktop-step-node-absent-x86 \
        '{"platform":"x86","role":"backend","mode":"mesh","env":"test","desktop_spec":{"sessions":["i3"],"use_lines":["media-libs/mesa vulkan"]}}' \
        '!--desktop-sessions' '!--package-use' 'PLAN:^PLAN_DESKTOP_SESSIONS=none$'
    # ── orchestration superdomain (WS-SUPER-B): emitted (effective <brand>.internal) for
    # a MESH build, threaded to the builder's PLAN_SUPERDOMAIN; ABSENT for standalone
    # (no orchestration plane). Default brand -> hugmesh.internal.
    guithr g-superdomain-mesh-x86 \
        '{"platform":"x86","role":"backend","mode":"mesh","env":"test"}' \
        '--superdomain hugmesh.internal' 'PLAN:^PLAN_SUPERDOMAIN=hugmesh.internal$'
    guithr g-superdomain-standalone-absent-x86 \
        '{"platform":"x86","role":"standalone-thick","mode":"standalone","env":"test"}' \
        '!--superdomain' 'PLAN:^PLAN_SUPERDOMAIN=$'

    # ── rpi5 ──
    guithr g4-release-state-rpi5 \
        '{"platform":"rpi5","role":"backend","mode":"mesh","env":"test","release_state":"public"}' \
        '--role backend' '--release-state public'
    guithr g6-games-domain-rpi5 \
        '{"platform":"rpi5","role":"backend","mode":"mesh","env":"test","games_domain":"games.acme.example"}' \
        '--games-domain games.acme.example'
    guithr g15-infra-slugs-rpi5 \
        '{"platform":"rpi5","role":"backend","mode":"mesh","env":"test","optional_services":["tor","egress-vpn"]}' \
        "--optional-services 'tor egress-vpn'" 'PLAN:^PLAN_OPTIONAL_SERVICES=.*tor'
    # character-forge flag parity on the ARM channel (the tri-state is _X86_RPI5).
    guithr g34-with-character-forge-rpi5 \
        '{"platform":"rpi5","role":"backend","mode":"mesh","env":"test","character_forge":true}' \
        '--with-character-forge' 'PLAN:^PLAN_OPTIONAL_SERVICES=.*character-forge'
    guithr g34-no-character-forge-rpi5 \
        '{"platform":"rpi5","role":"backend","mode":"mesh","env":"test","character_forge":"off"}' \
        '--no-character-forge' 'PLAN:!^PLAN_OPTIONAL_SERVICES=.*character-forge'
    guithr g13-explicit-none-rpi5 \
        '{"platform":"rpi5","role":"backend","mode":"mesh","env":"test","optional_services":["none"]}' \
        "--optional-services ''" 'PLAN:^PLAN_OPTIONAL_SERVICES=none$'
    guithr g24-rpi5-iso-tar \
        '{"platform":"rpi5","role":"backend","mode":"mesh","env":"test","build_iso":true,"build_tar":"on"}' \
        '--iso' '--tar' 'PLAN:^PLAN_ARTIFACTS=stage4.tar.xz,img,iso,fs.tar.xz$'
    guithr g24-rpi5-sd-only \
        '{"platform":"rpi5","role":"backend","mode":"mesh","env":"test","sd_only":true,"skip_iso":true,"build_img":"off"}' \
        '--sd-only' '--skip-iso' '--no-img' 'PLAN:sd_only=true'
    guithr g37-rpi5-kernel-board-overrides \
        '{"platform":"rpi5","role":"backend","mode":"mesh","env":"test","dtb_prefix":"bcm2712","kernel_img":"Image","pcie_gen3":true,"cpu":"cortex-a76","defconfig":"foo_defconfig"}' \
        '--dtb-prefix bcm2712' '--kernel-img Image' '--pcie-gen3' '--cpu cortex-a76' '--defconfig foo_defconfig' \
        'PLAN:pcie_gen3=true'
    guithr g28-local-user-without-standalone \
        '{"platform":"rpi5","role":"backend","mode":"mesh","env":"test","local_user":"alice"}' \
        '--local-user alice' '!--standalone' 'PLAN:^PLAN_LOCAL_USER=alice$' 'PLAN:^PLAN_STANDALONE=false$'
    guithr g26-identity-rpi5 \
        '{"platform":"rpi5","role":"backend","mode":"mesh","env":"test","hostname":"myhost","timezone":"America/New_York","user":"bob"}' \
        '--hostname myhost' '--timezone America/New_York' '--user bob' 'PLAN:^PLAN_HOSTNAME=myhost$'
    guithr g29-mesh-pins-rpi5 \
        '{"platform":"rpi5","role":"backend","mode":"mesh","env":"test","tailscale":true,"headscale_version":"0.23.0","tailscale_version":"1.60.0","skip_tailscale":true}' \
        '--headscale-version 0.23.0' '--tailscale-version 1.60.0' '--skip-tailscale' \
        'PLAN:^PLAN_MESH=headscale=0.23.0,tailscale=skip$'
    guithr g38-plumbing-rpi5 \
        '{"platform":"rpi5","role":"backend","mode":"mesh","env":"test","extra_packages":"app-editors/vim","build_subdir":"sub","seed_url":"http://s/x","version":"1.2.3","skip_kernel":true,"skip_clean":true}' \
        '--extra-packages app-editors/vim' '--build-subdir sub' '--seed-url http://s/x' '--version 1.2.3' '--skip-kernel' '--skip-clean'
    guithr g25-grow-rpi5 \
        '{"platform":"rpi5","role":"backend","mode":"mesh","env":"test","grow":"none"}' \
        '--grow none' 'PLAN:grow=none'
    # WS-SUPER-B on ARM: the derived superdomain threads to the rpi5 builder's PLAN too.
    guithr g-superdomain-mesh-rpi5 \
        '{"platform":"rpi5","role":"backend","mode":"mesh","env":"test"}' \
        '--superdomain hugmesh.internal' 'PLAN:^PLAN_SUPERDOMAIN=hugmesh.internal$'

    # ── frite ──
    guithr g35-uboot-chain-frite \
        '{"platform":"frite","role":"frite","mode":"cloud","env":"test","uboot_url":"https://x/u.bin","uboot_defconfig":"foo_defconfig"}' \
        '--uboot-url https://x/u.bin' '--uboot-defconfig foo_defconfig'
    guithr g35-skip-uboot-frite \
        '{"platform":"frite","role":"frite","mode":"cloud","env":"test","skip_uboot":true}' \
        '--skip-uboot'
    guithr g37-frite-dtb-cpu \
        '{"platform":"frite","role":"frite","mode":"cloud","env":"test","dtb":"meson.dtb","cpu":"cortex-a53"}' \
        '--dtb meson.dtb' '--cpu cortex-a53'
    guithr g24-image-only-frite \
        '{"platform":"frite","role":"frite","mode":"cloud","env":"test","image_only":true}' \
        '--image-only'
    guithr g3-brand-profile-frite \
        '{"platform":"frite","role":"frite","mode":"cloud","env":"test","brand_profile":"'"${FIX}"'/brand.conf"}' \
        "--config ${FIX}/brand.conf"

    # ── jetson ──
    guithr g36-jetson-kernel-flavor \
        '{"platform":"jetson","role":"edge-ai","mode":"mesh","env":"test","kernel_flavor":"l4t"}' \
        '--kernel-flavor l4t' 'PLAN:^PLAN_KERNEL_FLAVOR=l4t$'
    guithr g24-jetson-no-img \
        '{"platform":"jetson","role":"edge-ai","mode":"mesh","env":"test","build_img":"off"}' \
        '--no-img' 'PLAN:^PLAN_ARTIFACTS=stage4.tar.xz$'
    guithr g37-jetson-overrides \
        '{"platform":"jetson","role":"edge-ai","mode":"mesh","env":"test","dtb":"tegra234.dtb","cpu":"cortex-a78","defconfig":"foo_defconfig"}' \
        '--dtb tegra234.dtb' '--cpu cortex-a78' '--defconfig foo_defconfig' 'PLAN:^PLAN_DTB=tegra234.dtb$'

    # ── orangepi5 ──
    guithr g35-uboot-opi5 \
        '{"platform":"orangepi5","role":"orangepi5","mode":"cloud","env":"test","uboot_url":"https://x/u.bin","dtb":"rk3588.dtb"}' \
        '--uboot-url https://x/u.bin' '--dtb rk3588.dtb'
    guithr g24-g25-opi5-artifacts-grow \
        '{"platform":"orangepi5","role":"orangepi5","mode":"cloud","env":"test","image_only":true,"grow":"fill"}' \
        '--image-only' '--grow fill'

    # ── orangepizero2 ──
    guithr g35-uboot-opz2 \
        '{"platform":"orangepizero2","role":"orangepizero2","mode":"cloud","env":"test","uboot_defconfig":"foo_defconfig","skip_uboot":true,"dtb":"sun50i.dtb"}' \
        '--uboot-defconfig foo_defconfig' '--skip-uboot' '--dtb sun50i.dtb'
    guithr g26-identity-opz2 \
        '{"platform":"orangepizero2","role":"orangepizero2","mode":"cloud","env":"test","hostname":"myhost","timezone":"America/New_York","user":"bob"}' \
        '--hostname myhost' '--timezone America/New_York' '--user bob'

    # ── orangepizero2w (the Zero 2's H618 sibling — same emission shape) ──
    guithr g35-uboot-opz2w \
        '{"platform":"orangepizero2w","role":"orangepizero2w","mode":"cloud","env":"test","uboot_defconfig":"foo_defconfig","skip_uboot":true,"dtb":"sun50i-h618.dtb"}' \
        '--uboot-defconfig foo_defconfig' '--skip-uboot' '--dtb sun50i-h618.dtb'
    guithr g26-identity-opz2w \
        '{"platform":"orangepizero2w","role":"orangepizero2w","mode":"cloud","env":"test","hostname":"myhost","timezone":"America/New_York","user":"bob"}' \
        '--hostname myhost' '--timezone America/New_York' '--user bob'

    # ── orangepizero3 (the Zero 2's H618 sibling — same emission shape) ──
    guithr g35-uboot-opz3 \
        '{"platform":"orangepizero3","role":"orangepizero3","mode":"cloud","env":"test","uboot_defconfig":"foo_defconfig","skip_uboot":true,"dtb":"sun50i-h618.dtb"}' \
        '--uboot-defconfig foo_defconfig' '--skip-uboot' '--dtb sun50i-h618.dtb'
    guithr g26-identity-opz3 \
        '{"platform":"orangepizero3","role":"orangepizero3","mode":"cloud","env":"test","hostname":"myhost","timezone":"America/New_York","user":"bob"}' \
        '--hostname myhost' '--timezone America/New_York' '--user bob'

    # ── orangepi3-lts (Allwinner H6, a generation before the Zero 2's H616 —
    #    NOT its sibling, but the same emission shape) ──
    guithr g35-uboot-opi3lts \
        '{"platform":"orangepi3-lts","role":"orangepi3-lts","mode":"cloud","env":"test","uboot_defconfig":"foo_defconfig","skip_uboot":true,"dtb":"sun50i-h6-test.dtb"}' \
        '--uboot-defconfig foo_defconfig' '--skip-uboot' '--dtb sun50i-h6-test.dtb'
    guithr g26-identity-opi3lts \
        '{"platform":"orangepi3-lts","role":"orangepi3-lts","mode":"cloud","env":"test","hostname":"myhost","timezone":"America/New_York","user":"bob"}' \
        '--hostname myhost' '--timezone America/New_York' '--user bob'

    # fail-closed completeness: a skipped/miscounted probe list is a failure,
    # never silently fewer checks (mirrors the MENUTHR shortfall accounting).
    if [ "${GUITHR_RUN}" -ne "${GUITHR_EXPECTED}" ]; then
        _fail GUITHR "completeness" "ran ${GUITHR_RUN}/${GUITHR_EXPECTED} probes — update GUITHR_EXPECTED alongside the probe list"
        THR_FAIL=$((THR_FAIL+1))
    fi
}

# ── negative checks: bad cells must FAIL loudly ─────────────────────────────────
expect_fail() { # NAME cmd...
    local name="$1"; shift
    local out="${TMP_DIR}/neg.out"
    if "$@" >"${out}" 2>&1; then
        _fail NEG "${name}" "expected non-zero exit, got 0" "${out}"; NEG_FAIL=$((NEG_FAIL+1))
    else
        NEG_PASS=$((NEG_PASS+1))
    fi
}

# ...and its twin: a cell that must be ACCEPTED. Added 2026-08-26 with the
# identity/look split (see the UNAFFILIATED block in run_negative_checks). A
# boundary is two-sided, and this bucket only ever tested one side: when a flag
# moves from refused to allowed, deleting its expect_fail leaves NOTHING pinning
# the new behaviour, so the builder could start refusing it again — or, worse,
# accept it while silently dropping it — with every probe still green.
# Shares the NEG counters deliberately: gui_gate() below already does the same,
# so this bucket is "flag-boundary probes", not "must-fail" alone.
expect_ok() { # NAME cmd...
    local name="$1"; shift
    local out="${TMP_DIR}/neg.out"
    if "$@" >"${out}" 2>&1; then
        NEG_PASS=$((NEG_PASS+1))
    else
        _fail NEG "${name}" "expected exit 0, got non-zero" "${out}"; NEG_FAIL=$((NEG_FAIL+1))
    fi
}

run_negative_checks() {
    expect_fail "x86: invalid role"          ./build-x86-host-stage4.sh --role bogus --print-plan
    expect_fail "rpi5: invalid role"         ./build-rpi5-stage4.sh --role laptop --print-plan
    expect_fail "rpi5: x86-only flag --steam" ./build-rpi5-stage4.sh --role backend --steam native --print-plan
    # NOTE: --local-pass/--local-user/--standalone are NOT x86-only anymore (the
    # standalone-ARM track ported them onto rpi5/frite/jetson) — --gpu-driver
    # stays a genuinely x86-only concept (vendor GPU driver matrix; RPi5's
    # Broadcom VideoCore has no such axis) so it replaces --local-pass here.
    expect_fail "rpi5: x86-only flag --gpu-driver" ./build-rpi5-stage4.sh --role backend --gpu-driver nvidia --print-plan
    expect_fail "rpi5: --standalone with no compatible role" ./build-rpi5-stage4.sh --role backend --standalone --print-plan
    # --board rpi3 (Phase 8) is DESKTOP-ONLY — hard-errors on every OTHER role.
    # Exercise more than one non-desktop role (the most important behavioral
    # guarantee of Phase 8), not just one.
    expect_fail "rpi5: --board rpi3 + role backend"  ./build-rpi5-stage4.sh --board rpi3 --role backend --print-plan
    expect_fail "rpi5: --board rpi3 + role pki"       ./build-rpi5-stage4.sh --board rpi3 --role pki --print-plan
    expect_fail "rpi5: --board rpi3 + role frontend"  ./build-rpi5-stage4.sh --board rpi3 --role frontend --print-plan
    expect_fail "rpi5: --board rpi3 + role generic"   ./build-rpi5-stage4.sh --board rpi3 --role generic --print-plan
    # ── RAM floors + Orange Pi node roles (scripts/_roles-lib.sh) ────────────────
    # omnibus REQUIRES --ram-gb and 16 GB; backend refuses below 8 GB, pki and
    # frontend below 4 GB; a board not sold with the floor is refused the role.
    expect_fail "rpi5: omnibus without --ram-gb"        ./build-rpi5-stage4.sh --role omnibus --print-plan
    expect_fail "rpi5: omnibus --ram-gb 4"              ./build-rpi5-stage4.sh --role omnibus --ram-gb 4 --print-plan
    expect_fail "rpi5: omnibus --board rpi4 --ram-gb 4" ./build-rpi5-stage4.sh --board rpi4 --role omnibus --ram-gb 4 --print-plan
    expect_fail "rpi5: --board rpi3 + role omnibus"     ./build-rpi5-stage4.sh --board rpi3 --role omnibus --ram-gb 8 --print-plan
    expect_fail "rpi5: backend --ram-gb 2"              ./build-rpi5-stage4.sh --board rpi4 --role backend --ram-gb 2 --print-plan
    expect_fail "rpi5: --ram-gb not a number"           ./build-rpi5-stage4.sh --role omnibus --ram-gb 8G --print-plan
    expect_fail "rpi5: omnibus --ram-gb 8"              ./build-rpi5-stage4.sh --role omnibus --ram-gb 8 --print-plan
    expect_ok   "rpi5: omnibus --ram-gb 16"             ./build-rpi5-stage4.sh --role omnibus --ram-gb 16 --print-plan
    expect_fail "rpi5: omnibus --board rpi4 (8 GB max)" ./build-rpi5-stage4.sh --board rpi4 --role omnibus --ram-gb 16 --print-plan
    expect_fail "rpi5: backend --board rpi4 --ram-gb 4" ./build-rpi5-stage4.sh --board rpi4 --role backend --ram-gb 4 --print-plan
    expect_ok   "rpi5: backend --board rpi4 --ram-gb 8" ./build-rpi5-stage4.sh --board rpi4 --role backend --ram-gb 8 --print-plan
    expect_ok   "rpi5: pki --board rpi4 --ram-gb 4"     ./build-rpi5-stage4.sh --board rpi4 --role pki --ram-gb 4 --print-plan
    expect_fail "orangepi5: omnibus without --ram-gb"   ./build-orangepi5-stage4.sh --role omnibus --print-plan
    expect_fail "orangepi5: omnibus --ram-gb 4"         ./build-orangepi5-stage4.sh --board orange-pi-5 --role omnibus --ram-gb 4 --print-plan
    expect_fail "orangepi5: backend --ram-gb 2"         ./build-orangepi5-stage4.sh --board orange-pi-5 --role backend --ram-gb 2 --print-plan
    expect_fail "orangepi5: node role + --flavor live"  ./build-orangepi5-stage4.sh --role backend --flavor live --print-plan
    expect_fail "orangepi5: node role + --flavor both"  ./build-orangepi5-stage4.sh --role pki --flavor both --print-plan
    expect_fail "orangepi5: node role + --live"         ./build-orangepi5-stage4.sh --role frontend --live --print-plan
    expect_fail "orangepi5: node role + --standalone"   ./build-orangepi5-stage4.sh --role pki --standalone --print-plan
    expect_fail "orangepi5: edge-ai is not built"       ./build-orangepi5-stage4.sh --role edge-ai --print-plan
    expect_fail "orangepi5: backend-gpu is not built"   ./build-orangepi5-stage4.sh --role backend-gpu --print-plan
    expect_fail "orangepi5: omnibus --ram-gb 8"         ./build-orangepi5-stage4.sh --role omnibus --ram-gb 8 --print-plan
    expect_ok   "orangepi5: omnibus --ram-gb 16"        ./build-orangepi5-stage4.sh --role omnibus --ram-gb 16 --print-plan
    expect_fail "orangepi5: backend --ram-gb 4"         ./build-orangepi5-stage4.sh --board orange-pi-5 --role backend --ram-gb 4 --print-plan
    expect_ok   "orangepi5: backend --ram-gb 8"         ./build-orangepi5-stage4.sh --board orange-pi-5 --role backend --ram-gb 8 --print-plan
    expect_ok   "orangepi5: desktop still takes --flavor live" ./build-orangepi5-stage4.sh --flavor live --print-plan
    expect_fail "orangepi4-lts: omnibus (4 GB board)"   ./build-orangepi4-lts-stage4.sh --role omnibus --ram-gb 16 --print-plan
    expect_fail "orangepi4-lts: pki (16 GB eMMC)"       ./build-orangepi4-lts-stage4.sh --role pki --print-plan
    expect_fail "orangepi4-lts: backend (4 GB RAM)"     ./build-orangepi4-lts-stage4.sh --role backend --print-plan
    expect_fail "orangepi4-lts: frontend + --flavor live" ./build-orangepi4-lts-stage4.sh --role frontend --flavor live --print-plan
    expect_ok   "orangepi4-lts: frontend"               ./build-orangepi4-lts-stage4.sh --role frontend --print-plan
    for _nb in build-orangepi-zero2-stage4.sh build-orangepi-zero2w-stage4.sh \
               build-orangepi-zero3-stage4.sh build-orangepi3-lts-stage4.sh build-frite-stage4.sh; do
        for _nr in pki backend frontend omnibus; do
            expect_fail "${_nb%-stage4.sh}: node role ${_nr}" "./${_nb}" --role "${_nr}" --print-plan
        done
    done
    expect_fail "frite: invalid board"       ./build-frite-stage4.sh --board bogus --print-plan
    expect_fail "frite: invalid desktop"     ./build-frite-stage4.sh --board la-frite --desktop kde --print-plan
    expect_fail "jetson: invalid role"       ./build-jetson-stage4.sh --role bogus --print-plan
    expect_fail "jetson: invalid board"      ./build-jetson-stage4.sh --role edge-ai --board bogus --print-plan
    expect_fail "jetson: invalid env"        ./build-jetson-stage4.sh --role edge-ai --env staging --print-plan
    expect_fail "x86: invalid env"           ./build-x86-host-stage4.sh --role pki --env staging --print-plan
    expect_fail "orangepi5: invalid board"   ./build-orangepi5-stage4.sh --board bogus --print-plan
    expect_fail "orangepi5: invalid flavor"  ./build-orangepi5-stage4.sh --flavor bogus --print-plan
    expect_fail "orangepi5: invalid env"     ./build-orangepi5-stage4.sh --env staging --print-plan
    expect_fail "orangepizero2: invalid flavor" ./build-orangepi-zero2-stage4.sh --flavor bogus --print-plan
    expect_fail "orangepizero2: invalid env"    ./build-orangepi-zero2-stage4.sh --env staging --print-plan
    # NOTE: no "invalid board" negative test — this platform has NO --board
    # flag at all (a single board, unlike Frite/Orange-Pi-5's board tables);
    # --board bogus hits the generic "Unknown option" branch instead.
    expect_fail "orangepizero2: --board is not a flag on this builder" \
        ./build-orangepi-zero2-stage4.sh --board bogus --print-plan
    # -r/--role on orangepi5/orangepizero2 is an undocumented marker-only
    # escape hatch (neither builder has a real --role axis) that used to flow
    # unescaped into ART_PREFIX/STAGE4_TARBALL/LIVE_PATH/INSTALLER_PATH with NO
    # allow-list check at all — a path-traversal-shaped value must now be
    # rejected the same way every other identity input (BRAND/ORG/HOSTNAME/…) is.
    expect_fail "orangepi5: --role path-traversal rejected" \
        ./build-orangepi5-stage4.sh --role '../../tmp/evil' -H myhost --print-plan
    expect_fail "orangepizero2: --role path-traversal rejected" \
        ./build-orangepi-zero2-stage4.sh --role '../../tmp/evil' -H myhost --print-plan
    # orangepizero2w: same negative surface as its Zero 2 template sibling
    # (flavor-only, no --board flag, marker-only --role allow-listed).
    expect_fail "orangepizero2w: invalid flavor" ./build-orangepi-zero2w-stage4.sh --flavor bogus --print-plan
    expect_fail "orangepizero2w: invalid env"    ./build-orangepi-zero2w-stage4.sh --env staging --print-plan
    expect_fail "orangepizero2w: --board is not a flag on this builder" \
        ./build-orangepi-zero2w-stage4.sh --board bogus --print-plan
    expect_fail "orangepizero2w: --role path-traversal rejected" \
        ./build-orangepi-zero2w-stage4.sh --role '../../tmp/evil' -H myhost --print-plan
    # orangepizero3: same negative surface as its Zero 2 template sibling
    # (flavor-only, no --board flag, marker-only --role allow-listed).
    expect_fail "orangepizero3: invalid flavor" ./build-orangepi-zero3-stage4.sh --flavor bogus --print-plan
    expect_fail "orangepizero3: invalid env"    ./build-orangepi-zero3-stage4.sh --env staging --print-plan
    expect_fail "orangepizero3: --board is not a flag on this builder" \
        ./build-orangepi-zero3-stage4.sh --board bogus --print-plan
    expect_fail "orangepizero3: --role path-traversal rejected" \
        ./build-orangepi-zero3-stage4.sh --role '../../tmp/evil' -H myhost --print-plan
    # orangepi3-lts: same negative surface as its Zero 2 template sibling
    # (flavor-only, no --board flag, marker-only --role allow-listed).
    expect_fail "orangepi3-lts: invalid flavor" ./build-orangepi3-lts-stage4.sh --flavor bogus --print-plan
    expect_fail "orangepi3-lts: invalid env"    ./build-orangepi3-lts-stage4.sh --env staging --print-plan
    expect_fail "orangepi3-lts: --board is not a flag on this builder" \
        ./build-orangepi3-lts-stage4.sh --board bogus --print-plan
    expect_fail "orangepi3-lts: --role path-traversal rejected" \
        ./build-orangepi3-lts-stage4.sh --role '../../tmp/evil' -H myhost --print-plan
    # UNAFFILIATED desktop: brand IDENTITY is a HARD conflict, and --unaffiliated
    # composes onto desktop/client roles only — a cluster node is HugMesh platform
    # machinery by definition.
    # REVISED 2026-08-26 ("split identity from look"): it is no longer "branding flags"
    # wholesale. A brand names WHOSE image this is; a wallpaper names nobody. See the
    # three probes at the end of this block — one for each direction of the new line.
    # Weight-pinning standalone roles: the weight is IN THE ROLE NAME, so an explicit
    # --desktop that CONTRADICTS it must hard-error naming both sides — never be
    # silently overridden (the disease that made cloud/x86/desktop/thin a phantom).
    # The agreeing-explicit and default cases are proven ACCEPTED by gDW4/gDW5 above.
    expect_fail "x86: standalone-thin + contradictory --desktop full" \
        ./build-x86-host-stage4.sh --role standalone-thin --desktop full --print-plan
    expect_fail "x86: standalone-thick + contradictory --desktop thin" \
        ./build-x86-host-stage4.sh --role standalone-thick --desktop thin --print-plan
    expect_fail "x86: standalone-unaffiliated + contradictory --desktop thin" \
        ./build-x86-host-stage4.sh --role standalone-unaffiliated --desktop thin --print-plan
    # THE 2026-08-26 SPLIT, pinned in BOTH directions. This single probe used to be
    # `expect_fail ... --theme dark`, back when the unaffiliated fold rejected all ten
    # branding flags in one `if`. That check also removed the entire theme step from the
    # image, which is what the operator reported against session 20260826-151356-64070a:
    # "There should be the menu for adding the themes as in the branded images."
    # LOOK is now accepted (neutral-named artefacts: /etc/gentoo, /usr/sbin/branding,
    # gentoo-background.png), IDENTITY still is not — so the boundary needs one probe
    # per side, or a regression in either direction goes unnoticed.
    expect_ok   "x86: unaffiliated role + --theme is ALLOWED (a look, not an identity)" \
        ./build-x86-host-stage4.sh --role standalone-unaffiliated --theme dark --print-plan
    expect_ok   "x86: unaffiliated role + --wallpaper/--accent-color allowed" \
        ./build-x86-host-stage4.sh --role standalone-unaffiliated --wallpaper /tmp/w.png \
            --accent-color '#ff0000' --print-plan
    # --brand-logo is the one that must NOT slip across with the look half: the logo IS
    # the mark (the applier installs it as the greeter's default-user-image), which is
    # why it stayed on the identity side while --wallpaper moved.
    expect_fail "x86: unaffiliated role + --brand-logo conflicts (the logo IS the mark)" \
        ./build-x86-host-stage4.sh --role standalone-unaffiliated --brand-logo /tmp/l.png --print-plan
    expect_fail "x86: unaffiliated role + --brand-locked conflicts (locking implies a managed brand)" \
        ./build-x86-host-stage4.sh --role standalone-unaffiliated --brand-locked --print-plan
    expect_fail "x86: unaffiliated role + --brand identity conflicts" \
        ./build-x86-host-stage4.sh --role standalone-unaffiliated --brand acme --print-plan
    # BRANDING LANE (ask 6): --print-plan is the validator every channel preflights
    # with, so it must accept EXACTLY the themes the build accepts. It used to exit 0
    # on any string — the theme was only resolved ~2100 lines later, at the branding
    # step. And `[ -d ]` alone cannot stop a traversal: the name is concatenated into
    # ${SPECS_DIR}/branding/themes/<name>, so '../..' names a real directory.
    expect_fail "x86: unknown --theme rejected at --print-plan (not 2100 lines later)" \
        ./build-x86-host-stage4.sh --role standalone-thick --theme not-a-theme --print-plan
    expect_fail "x86: --theme path traversal rejected" \
        ./build-x86-host-stage4.sh --role standalone-thick --theme ../.. --print-plan
    expect_fail "x86: --unaffiliated on a cluster role" \
        ./build-x86-host-stage4.sh --role pki --unaffiliated --print-plan
    # package deltas (WS-BUILDER): a malformed atom must be rejected at the builder
    # boundary (charset allowlist, mirroring core/validate.py), and a --packages-drop
    # of a tier-1 mandatory-payload atom must hard-fail (the image would fail its
    # post-emerge payload assert) — NEVER silently emit a payload-less stage4.
    expect_fail "x86: malformed --packages-add atom rejected" \
        ./build-x86-host-stage4.sh --role backend --packages-add 'app-editors/vim; reboot' --print-plan
    expect_fail "x86: --packages-drop of a mandatory-payload atom rejected" \
        ./build-x86-host-stage4.sh --role backend --packages-drop sys-cluster/kubelet --print-plan
    # orchestration superdomain (WS-SUPER-B): a malformed superdomain must be rejected at
    # the builder boundary (same RFC-1123 DNS allowlist as --cluster-domain).
    expect_fail "x86: malformed --superdomain rejected" \
        ./build-x86-host-stage4.sh --role backend --superdomain 'x;reboot.internal' --print-plan
    # GUI: an unknown platform must refuse to print a command
    printf '{"platform":"bogus","role":"pki","mode":"mesh","env":"test"}\n' >"${TMP_DIR}/neg.json"
    expect_fail "gui: unknown platform" \
        env -C "${REPO_DIR}/studio" "${PYTHON}" -m hugmesh_studio --print-command \
            --config "${TMP_DIR}/neg.json" --backend native --generator-dir "${REPO_DIR}"
}

# ── GUI per-platform gating probes (the G10/G12 silent-drop class) ──────────────
# An x86-only field set on an ARM config must emit NO flag at all (the builder
# would exit "Unknown option" on it — the exact silent-drop class the capability
# table exists to prevent), and the jetson encrypt-root/standalone hard-blocks
# must fail --print-command loudly, mirroring the builder's own contract.
gui_gate() { # NAME CFG-JSON FLAG-THAT-MUST-BE-ABSENT...
    local name="$1" json="$2"; shift 2
    local cfg="${TMP_DIR}/guigate.json" out="${TMP_DIR}/guigate.out"
    printf '%s\n' "${json}" >"${cfg}"
    if ! (cd studio && "${PYTHON}" -m hugmesh_studio --print-command \
            --config "${cfg}" --backend native --generator-dir "${REPO_DIR}") >"${out}" 2>&1; then
        _fail GUIGATE "${name}" "--print-command exited non-zero (gating must DROP, not crash)" "${out}"
        NEG_FAIL=$((NEG_FAIL+1)); return
    fi
    local miss="" f
    for f in "$@"; do
        grep -q -- "${f}" "${out}" && miss+=" LEAKED:'${f}'"
    done
    if [ -n "${miss}" ]; then
        _fail GUIGATE "${name}" "x86-only flag leaked onto an ARM command:${miss}" "${out}"
        NEG_FAIL=$((NEG_FAIL+1))
    else
        NEG_PASS=$((NEG_PASS+1))
    fi
}

run_gui_gating_checks() {
    gui_gate "rpi5: steam is x86-only" \
        '{"platform":"rpi5","role":"backend","mode":"mesh","env":"test","steam":"native"}' \
        '--steam'
    gui_gate "rpi5: gpu-driver is x86-only" \
        '{"platform":"rpi5","role":"backend","mode":"mesh","env":"test","gpu_driver":"nvidia"}' \
        '--gpu-driver'
    gui_gate "rpi5: edge-AI set is x86-only" \
        '{"platform":"rpi5","role":"backend","mode":"mesh","env":"test","edge_ai_service":"on","edge_ai_runtime":"vllm"}' \
        '--with-edge-ai' '--edge-ai-runtime'
    gui_gate "rpi5: u-boot chain is frite/opi5/opz2-only" \
        '{"platform":"rpi5","role":"backend","mode":"mesh","env":"test","uboot_url":"https://x/u.bin","skip_uboot":true}' \
        '--uboot-url' '--skip-uboot'
    gui_gate "frite: secure-boot family is x86-only" \
        '{"platform":"frite","role":"frite","mode":"cloud","env":"test","secure_boot":"on","keys_usb":"/tmp/keys"}' \
        '--secure-boot' '--keys-usb'
    gui_gate "frite: node fallback creds are x86-only" \
        '{"platform":"frite","role":"frite","mode":"cloud","env":"test","user_password":"pw","root_password":"pw2"}' \
        '--user-password' '--root-password'
    gui_gate "frite: release-tag/distdir are x86-only" \
        '{"platform":"frite","role":"frite","mode":"cloud","env":"test","release_tag":"rc1","distdir":"/tmp"}' \
        '--release-tag' '--distdir'
    gui_gate "jetson: services/games are x86+rpi5-only" \
        '{"platform":"jetson","role":"edge-ai","mode":"mesh","env":"test","optional_services":["akkoma"],"enable_games":true}' \
        '--optional-services' '--enable-games'
    gui_gate "orangepi5: cluster plane is x86+rpi5-only" \
        '{"platform":"orangepi5","role":"orangepi5","mode":"cloud","env":"test","release_state":"public","games_domain":"games.acme.example"}' \
        '--release-state' '--games-domain'
    # BRANDING LANE (ask 6), the OTHER direction: `theme` is x86-only, so an ARM
    # config still carrying a name the premade set no longer has must be DROPPED, not
    # rejected. A first cut of the closed-set guard validated the name before
    # to_cli_args() had even picked a platform arg-builder, so --print-command exited
    # non-zero here — for a config every ARM builder had handled fine, and for every
    # config saved before the four themes landed. That is the crash this whole helper
    # exists to forbid ("gating must DROP, not crash").
    gui_gate "rpi5: a theme name the set no longer has is DROPPED, not a hard error" \
        '{"platform":"rpi5","role":"backend","mode":"mesh","env":"test","theme":"a-theme-that-no-longer-ships"}' \
        '--theme'
    gui_gate "orangepi5: a path-shaped theme is DROPPED off-x86 (no --theme to traverse)" \
        '{"platform":"orangepi5","role":"orangepi5","mode":"cloud","env":"test","theme":"../.."}' \
        '--theme'
    gui_gate "orangepizero2: branding assets are x86-only" \
        '{"platform":"orangepizero2","role":"orangepizero2","mode":"cloud","env":"test","theme":"dark","wallpaper":"/tmp/w.png","brand_locked":true}' \
        '--theme' '--wallpaper' '--brand-locked'
    gui_gate "orangepizero2w: branding assets are x86-only" \
        '{"platform":"orangepizero2w","role":"orangepizero2w","mode":"cloud","env":"test","theme":"dark","wallpaper":"/tmp/w.png","brand_locked":true}' \
        '--theme' '--wallpaper' '--brand-locked'
    gui_gate "orangepizero3: branding assets are x86-only" \
        '{"platform":"orangepizero3","role":"orangepizero3","mode":"cloud","env":"test","theme":"dark","wallpaper":"/tmp/w.png","brand_locked":true}' \
        '--theme' '--wallpaper' '--brand-locked'
    gui_gate "orangepi3-lts: branding assets are x86-only" \
        '{"platform":"orangepi3-lts","role":"orangepi3-lts","mode":"cloud","env":"test","theme":"dark","wallpaper":"/tmp/w.png","brand_locked":true}' \
        '--theme' '--wallpaper' '--brand-locked'
    # jetson encrypt-root/standalone: HARD-FAIL, not silent drop — the Orin's
    # single boot+root partition cannot boot LUKS2-encrypted (by design).
    printf '{"platform":"jetson","role":"edge-ai","mode":"mesh","env":"test","encrypt_root":true}\n' >"${TMP_DIR}/jet-enc.json"
    expect_fail "gui: jetson encrypt-root hard-blocked" \
        env -C "${REPO_DIR}/studio" "${PYTHON}" -m hugmesh_studio --print-command \
            --config "${TMP_DIR}/jet-enc.json" --backend native --generator-dir "${REPO_DIR}"
    printf '{"platform":"jetson","role":"jetson-desktop","mode":"standalone","env":"test","standalone":true}\n' >"${TMP_DIR}/jet-sa.json"
    expect_fail "gui: jetson standalone hard-blocked" \
        env -C "${REPO_DIR}/studio" "${PYTHON}" -m hugmesh_studio --print-command \
            --config "${TMP_DIR}/jet-sa.json" --backend native --generator-dir "${REPO_DIR}"
}

# ── builder-flag coverage differ (tests/build-matrix/flag-coverage.sh) ──────────
# Diffs every builder's parsed arg surface against the Studio's real per-platform
# emission (PLATFORM_FIELD_SUPPORT-driven): 8 forward checks (every parsed flag
# fielded or documented-out-of-scope) + 8 reverse checks (every emitted flag
# parsed) + 16 packages-delta checks (--packages-add/--packages-drop, both
# parsed AND fielded, on all eight builders — WS-BUILDER's atomic flip) + 8
# superdomain checks (--superdomain parsed AND fielded on all eight — WS-SUPER-B's
# flip). FAIL-CLOSED: 45 expected, shortfall = failures.
COV_EXPECTED=50
COV_PASS=0; COV_FAIL=0
run_flag_coverage() {
    local out="${TMP_DIR}/flagcov.out"
    bash "${TEST_DIR}/flag-coverage.sh" >"${out}" 2>&1
    local rc=$? cpass
    cpass=$(grep -c '^FLAGCOV PASS' "${out}" || true)
    COV_PASS=$((COV_PASS + cpass))
    COV_FAIL=$((COV_FAIL + COV_EXPECTED - cpass))
    if [ ${rc} -ne 0 ] && [ "${cpass}" -eq "${COV_EXPECTED}" ]; then
        # rc!=0 with all sections passing = the script itself broke — fail loudly
        _fail FLAGCOV "script" "flag-coverage.sh exited ${rc}" "${out}"
        COV_FAIL=$((COV_FAIL+1))
    fi
    _fail_line "$(grep '^FLAGCOV FAIL' "${out}" || true)"
}

# ── emerge-group banner probe (EGB) ─────────────────────────────────────────────
# The Studio's per-package progress GUI (studio/hugmesh_studio/core/emerge_packages.py)
# sub-lists emerged packages under image|tools|dependencies|system|world by matching the
# literal "==> Emerge group: <group>" banner each builder emits immediately before an
# emerge invocation. Two failure classes this bucket pins, both dry (pure grep — the
# builders are never executed):
#   (a) DRIFT: a builder loses/renames a group banner, or gains one nobody classified —
#       each builder's emitted group multiset is compared against the expected table
#       below (which also catches a typo'd group name: "sistem" != "system"). x86 emits
#       its five as bare `echo "==> ..."` lines INSIDE the unquoted CHROOT heredocs
#       (banner() does not exist in the chroot — it runs a fresh /bin/bash from the
#       sysroot); the ARM cross-builders emit theirs host-side via banner(). Studio's
#       test_progress_parse.py drift probe counts the SAME call sites against
#       progress-tables.json; this bucket pins the TEXT + grouping, that one the table.
#   (b) HEREDOC EXPANSION: the x86 banners live in UNQUOTED heredocs, where the HOST
#       shell expands $ and backticks in every line — comment lines included (they are
#       just text to the host). An unescaped '$' sneaking onto a feature line would be
#       host-expanded and silently corrupt the chroot payload. Scope: every maximal run
#       of consecutive comment lines that either mentions the feature ("EMERGE-GROUP"/
#       "Emerge group") or ends at a group banner/echo line, plus the banner lines
#       themselves — NOT just lines containing the phrase (a mutation test proved the
#       phrase-only version was blind to a '$' on a block's continuation line). All
#       selected lines must be free of backticks and of any '$' not escaped as '\$'
#       (enforced uniformly, host-side lines too — a banner line has no business
#       interpolating anything).
#   (c) TAXONOMY DECLARATION: the uniformity pass made progress-tables.json declare, per
#       platform, which of the five canonical groups that builder emits and — for the
#       ones it does not — WHY. That declaration is a third copy of the same fact, so it
#       is cross-checked here against this bucket's expected multisets: emitted must
#       equal the multiset above, emitted+not_applicable must cover all five canonical
#       groups, and every absence must carry a real reason. Without this an ARM builder
#       could declare "world: emitted" (or drop `dependencies` silently) and only the
#       Studio-side suite would notice.
# FAIL-CLOSED: 12 expected (10 builder multisets + 1 heredoc-safety sweep + 1 taxonomy
# declaration cross-check).
EGB_EXPECTED=12
EGB_PASS=0; EGB_FAIL=0
run_emerge_group_banner_checks() {
    local out="${TMP_DIR}/egb.out"
    local spec builder expect got
    for spec in \
        "build-x86-host-stage4.sh:dependencies image system tools world" \
        "build-rpi5-stage4.sh:image system tools" \
        "build-jetson-stage4.sh:image system tools" \
        "build-frite-stage4.sh:image system tools" \
        "build-orangepi5-stage4.sh:image system tools" \
        "build-orangepi-zero2-stage4.sh:image system tools" \
        "build-orangepi-zero2w-stage4.sh:image system tools" \
        "build-orangepi-zero3-stage4.sh:image system tools" \
        "build-orangepi3-lts-stage4.sh:image system tools" \
        "build-orangepi4-lts-stage4.sh:image system tools"
    do
        builder="${spec%%:*}"; expect="${spec#*:}"
        # both call-site shapes; sed prints ONLY the captured group name
        got="$( { sed -nE 's/^[[:space:]]*banner "Emerge group: ([a-z]+)".*/\1/p' "${builder}"
                  sed -nE 's/^[[:space:]]*echo "==> Emerge group: ([a-z]+)".*/\1/p' "${builder}"
                } | sort | tr '\n' ' ' | sed 's/ $//')"
        if [ "${got}" != "${expect}" ]; then
            printf '%s\n  expected groups: %s\n  found groups:    %s\n' \
                "${builder}" "${expect}" "${got:-<none>}" >"${out}"
            _fail EGB "${builder}" "emerge-group banner set drifted" "${out}"
            EGB_FAIL=$((EGB_FAIL+1))
        else
            EGB_PASS=$((EGB_PASS+1))
        fi
    done
    # comment-RUN selector: buffer consecutive comment lines; emit the whole run when
    # any line in it mentions the feature (blk) OR the run ends at a group banner/echo
    # (isb — covers the "# image:"-style sub-blocks that sit right above their echo);
    # always emit the banner/echo line itself. Non-comment, non-banner lines flush the
    # buffer unselected, so unrelated comment blocks are never swept in.
    if awk '
        function flush(sel,  i) { if (sel) for (i = 1; i <= n; i++) print buf[i]; n = 0; blk = 0 }
        {
            line = FILENAME ":" FNR ":" $0
            if ($0 ~ /^[[:space:]]*#/) {
                buf[++n] = line
                if ($0 ~ /EMERGE-GROUP|Emerge group/) blk = 1
                next
            }
            isb = ($0 ~ /^[[:space:]]*(banner|echo) "(==> )?Emerge group: /)
            flush(blk || isb)
            if (isb) print line
        }
        END { flush(blk) }' \
            build-x86-host-stage4.sh build-rpi5-stage4.sh build-jetson-stage4.sh \
            build-frite-stage4.sh build-orangepi5-stage4.sh build-orangepi-zero2-stage4.sh \
            build-orangepi-zero2w-stage4.sh build-orangepi-zero3-stage4.sh \
            build-orangepi3-lts-stage4.sh build-orangepi4-lts-stage4.sh \
        | grep -P '(?<!\\)\$|`' >"${out}"; then
        _fail EGB "heredoc-safety" "unescaped \$ or backtick on an emerge-group line" "${out}"
        EGB_FAIL=$((EGB_FAIL+1))
    else
        EGB_PASS=$((EGB_PASS+1))
    fi
    # (c) the progress-tables.json group declaration must agree with the multisets above
    # and must account for ALL FIVE canonical groups (emitted, or absent WITH a reason).
    if "${PYTHON}" - "${REPO_DIR}" >"${out}" 2>&1 <<'PY'
import json, os, sys
repo = sys.argv[1]
tables = json.load(open(os.path.join(
    repo, "studio/hugmesh_studio/core/progress-tables.json")))
# the SAME expected multisets this bucket pins for the source grep, keyed by platform id
expect = {
    "x86":            {"dependencies", "image", "system", "tools", "world"},
    "rpi5":           {"image", "system", "tools"},
    "jetson":         {"image", "system", "tools"},
    "frite":          {"image", "system", "tools"},
    "orangepi5":      {"image", "system", "tools"},
    "orangepizero2":  {"image", "system", "tools"},
    "orangepizero2w": {"image", "system", "tools"},
    "orangepizero3":  {"image", "system", "tools"},
    "orangepi3-lts":  {"image", "system", "tools"},
    "orangepi4-lts":  {"image", "system", "tools"},
}
canon = set(tables["_meta"]["emerge_groups"]["order"])
bad = []
if canon != {"dependencies", "image", "system", "tools", "world"}:
    bad.append(f"_meta.emerge_groups.order is {sorted(canon)}, not the canonical five")
for plat, want in expect.items():
    entry = tables["platforms"].get(plat)
    if entry is None:
        bad.append(f"{plat}: no platform entry in progress-tables.json")
        continue
    g = entry.get("emerge_groups", {})
    emitted, absent = set(g.get("emitted", ())), dict(g.get("not_applicable", {}))
    if emitted != want:
        bad.append(f"{plat}: declares emitted={sorted(emitted)}, builders emit {sorted(want)}")
    if emitted | set(absent) != canon:
        bad.append(f"{plat}: emitted+not_applicable={sorted(emitted | set(absent))} "
                   f"does not cover the canonical five")
    if emitted & set(absent):
        bad.append(f"{plat}: {sorted(emitted & set(absent))} both emitted and not-applicable")
    for grp, reason in absent.items():
        if not isinstance(reason, str) or len(reason.strip()) < 20:
            bad.append(f"{plat}/{grp}: absence has no real reason ({reason!r})")
missing = set(tables["platforms"]) - set(expect)
if missing:
    bad.append(f"platform(s) {sorted(missing)} in the table are unknown to this bucket")
for b in bad:
    print(b)
sys.exit(1 if bad else 0)
PY
    then
        EGB_PASS=$((EGB_PASS+1))
    else
        _fail EGB "taxonomy-declaration" \
            "progress-tables.json emerge-group declaration disagrees with the builders" "${out}"
        EGB_FAIL=$((EGB_FAIL+1))
    fi
    # fail-closed: a silently-skipped (or silently-added) check trips one failure —
    # either direction means this bucket and EGB_EXPECTED drifted apart
    if [ $((EGB_PASS + EGB_FAIL)) -ne "${EGB_EXPECTED}" ]; then
        _fail EGB "completeness" "$((EGB_PASS + EGB_FAIL))/${EGB_EXPECTED} checks ran"
        EGB_FAIL=$((EGB_FAIL + 1))
    fi
}

# ── emerge-plan preview probe (EPL) ─────────────────────────────────────────────
# The Studio's up-front "packages that WILL be installed" list exists only because
# every builder runs a read-only --pretend pass with the SAME argument vector as the
# multi-package merge it precedes and emits the resolved plan in ONE pinned wire
# format ("==> Emerge plan: ", scripts/_emerge-plan-lib.sh <-> emerge_packages.py's
# PLAN_BANNER_PREFIX — the GROUP_BANNER_PREFIX both-sides pattern). Portage prints no
# plan during a normal merge, so a builder that silently loses its emission degrades
# the GUI back to start-time-only rows with no failure anywhere — exactly the silent
# drift this bucket exists to forbid. Checks, all fail-closed against EPL_EXPECTED:
#   (a) COVERAGE (10): each builder's emitted plan-group multiset matches the
#       expected table (x86 plans world+image; every cross builder system+image).
#   (b) ARGUMENT PARITY (10): for every emerge_plan_emit call, a real merge
#       invocation with the IDENTICAL argument vector must follow within the next
#       20 lines (continuations joined; if !/redirection/pipe/|| tails stripped).
#       Without this the plan pass could quietly describe a DIFFERENT merge than
#       the one that runs — a fabricated preview, worse than none.
#   (c) BOTH-SIDES PIN (1): the builder-side EMERGE_PLAN_PREFIX and the parser-side
#       PLAN_BANNER_PREFIX are byte-identical, and every parser unavailable-reason
#       slug is one the lib actually emits (and vice versa).
#   (d) PLUMBING (1): every builder defaults EMERGE_PLAN_ENABLED=true, parses
#       --no-emerge-plan, and can actually reach the lib (cross: host-side source;
#       x86: sysroot staging + in-chroot source + the no-op fallback that keeps a
#       failed staging from aborting the bash -e payload chroot).
#   (e) BEHAVIOUR (1): tests/build-matrix/emerge-plan-emit.sh EXECUTES the lib
#       against stub emerges — byte-exact wire over real captured rows, read-only
#       (the stub refuses without --pretend), opt-out, and every failure path
#       returning 0 under bash -eo pipefail.
#   (f) DECLARATION (1): progress-tables.json's per-platform emerge_plan block —
#       planned re-derived from the builders' own call sites, planned+not_planned
#       partitions that platform's emitted groups, every not_planned has a real
#       reason (the EGB taxonomy-declaration pattern).
# FAIL-CLOSED: 24 expected (10 coverage + 10 parity + pin + plumbing + behaviour +
# declaration).
EPL_EXPECTED=24
EPL_PASS=0; EPL_FAIL=0
run_emerge_plan_checks() {
    local out="${TMP_DIR}/epl.out"
    local spec builder expect got
    # (a) coverage: the emitted plan-group multiset per builder
    for spec in \
        "build-x86-host-stage4.sh:image world" \
        "build-rpi5-stage4.sh:image system" \
        "build-jetson-stage4.sh:image system" \
        "build-frite-stage4.sh:image system" \
        "build-orangepi5-stage4.sh:image system" \
        "build-orangepi-zero2-stage4.sh:image system" \
        "build-orangepi-zero2w-stage4.sh:image system" \
        "build-orangepi-zero3-stage4.sh:image system" \
        "build-orangepi3-lts-stage4.sh:image system" \
        "build-orangepi4-lts-stage4.sh:image system"
    do
        builder="${spec%%:*}"; expect="${spec#*:}"
        got="$(sed -nE 's/^[[:space:]]*emerge_plan_emit ([a-z]+) .*/\1/p' "${builder}" \
               | sort | tr '\n' ' ' | sed 's/ $//')"
        if [ "${got}" != "${expect}" ]; then
            printf '%s\n  expected planned groups: %s\n  found:                   %s\n' \
                "${builder}" "${expect}" "${got:-<none>}" >"${out}"
            _fail EPL "${builder}" "plan-emission call-site set drifted" "${out}"
            EPL_FAIL=$((EPL_FAIL+1))
        else
            EPL_PASS=$((EPL_PASS+1))
        fi
    done
    # (b) argument parity: each plan call's vector must reappear verbatim as a real
    # merge invocation just below it (the baselayout oneshot between the system plan
    # and the @system merge is why this searches a window, not just the next line)
    for builder in \
        build-x86-host-stage4.sh build-rpi5-stage4.sh build-jetson-stage4.sh \
        build-frite-stage4.sh build-orangepi5-stage4.sh build-orangepi-zero2-stage4.sh \
        build-orangepi-zero2w-stage4.sh build-orangepi-zero3-stage4.sh \
        build-orangepi3-lts-stage4.sh build-orangepi4-lts-stage4.sh
    do
        if "${PYTHON}" - "${builder}" >"${out}" 2>&1 <<'PY'
import re, sys

path = sys.argv[1]
lines = open(path, encoding="utf-8", errors="replace").read().splitlines()

def merge_vector(idx):
    """Join continuations from lines[idx], tokenize, strip the non-argv framing."""
    text = []
    i = idx
    while i < len(lines):
        ln = lines[i]
        if ln.rstrip().endswith("\\"):
            text.append(ln.rstrip()[:-1])
            i += 1
            continue
        text.append(ln)
        break
    toks = " ".join(text).split()
    while toks and toks[0] in ("if", "!"):
        toks = toks[1:]
    out = []
    for t in toks:
        if t in ("2>&1", "||", "|", "&&"):
            break
        if t.endswith(";"):
            out.append(t[:-1])
            break
        out.append(t)
    return out

bad = []
plan_re = re.compile(r"^\s*emerge_plan_emit\s+([a-z]+)\s+(.*)$")
for n, ln in enumerate(lines):
    m = plan_re.match(ln)
    if not m:
        continue
    group, rest = m.group(1), m.group(2).split()
    window = []
    for k in range(n + 1, min(n + 21, len(lines))):
        s = lines[k].lstrip()
        if s.startswith(("if ! " + rest[0], rest[0])) and not s.startswith("emerge_plan_emit"):
            window.append(merge_vector(k))
    if rest not in window:
        bad.append(f"{path}:{n+1}: plan({group}) argv does not match any merge below it\n"
                   f"  plan : {' '.join(rest)}\n" +
                   "".join(f"  merge: {' '.join(w)}\n" for w in window))
for b in bad:
    print(b)
sys.exit(1 if bad else 0)
PY
        then
            EPL_PASS=$((EPL_PASS+1))
        else
            _fail EPL "${builder}" "plan/merge argument parity broken" "${out}"
            EPL_FAIL=$((EPL_FAIL+1))
        fi
    done
    # (c) both-sides pin: prefix byte-equality + unavailable-reason slug parity
    if "${PYTHON}" - "${REPO_DIR}" >"${out}" 2>&1 <<'PY'
import ast, os, re, sys
repo = sys.argv[1]
lib = open(os.path.join(repo, "scripts/_emerge-plan-lib.sh"), encoding="utf-8").read()
py = open(os.path.join(repo, "studio/hugmesh_studio/core/emerge_packages.py"),
          encoding="utf-8").read()
bad = []
m = re.search(r'^EMERGE_PLAN_PREFIX="([^"]*)"', lib, re.M)
p = re.search(r'^PLAN_BANNER_PREFIX = "([^"]*)"', py, re.M)
if not m or not p:
    bad.append("could not locate one of the two pinned prefix constants")
elif m.group(1) != p.group(1):
    bad.append(f"prefix pins differ: lib={m.group(1)!r} parser={p.group(1)!r}")
t = re.search(r"^PLAN_UNAVAILABLE_REASONS[^=]*= \(([^)]*)\)", py, re.M)
if not t:
    bad.append("could not locate PLAN_UNAVAILABLE_REASONS")
else:
    parser_slugs = set(ast.literal_eval("(" + t.group(1) + ")"))
    lib_slugs = set(re.findall(r"reason=([a-z-]+)", lib))
    if parser_slugs != lib_slugs:
        bad.append(f"reason slugs differ: parser={sorted(parser_slugs)} "
                   f"lib emits={sorted(lib_slugs)}")
for b in bad:
    print(b)
sys.exit(1 if bad else 0)
PY
    then
        EPL_PASS=$((EPL_PASS+1))
    else
        _fail EPL "both-sides-pin" "wire-format pins drifted apart" "${out}"
        EPL_FAIL=$((EPL_FAIL+1))
    fi
    # (d) plumbing: default-on var, opt-out arm, and lib reachability per builder
    : >"${out}"
    for builder in \
        build-x86-host-stage4.sh build-rpi5-stage4.sh build-jetson-stage4.sh \
        build-frite-stage4.sh build-orangepi5-stage4.sh build-orangepi-zero2-stage4.sh \
        build-orangepi-zero2w-stage4.sh build-orangepi-zero3-stage4.sh \
        build-orangepi3-lts-stage4.sh build-orangepi4-lts-stage4.sh
    do
        grep -q '^EMERGE_PLAN_ENABLED=true$' "${builder}" \
            || echo "${builder}: no EMERGE_PLAN_ENABLED=true default" >>"${out}"
        grep -q -- '--no-emerge-plan) EMERGE_PLAN_ENABLED=false; shift ;;' "${builder}" \
            || echo "${builder}: no --no-emerge-plan case arm" >>"${out}"
        if [ "${builder}" = "build-x86-host-stage4.sh" ]; then
            grep -q 'scripts/_emerge-plan-lib.sh" "${SYSROOT}/tmp/hugmesh-emerge-plan-lib.sh"' "${builder}" \
                || echo "${builder}: chroot lib staging missing" >>"${out}"
            grep -q '^[[:space:]]*\. /tmp/hugmesh-emerge-plan-lib.sh$' "${builder}" \
                || echo "${builder}: in-chroot lib source missing" >>"${out}"
            grep -q 'emerge_plan_emit() { return 0; }' "${builder}" \
                || echo "${builder}: no-op fallback missing (bash -e payload would abort on a failed staging)" >>"${out}"
            # CHROOT ENV PARITY. The ARM builders source the lib in the HOST shell, so every
            # EMERGE_PLAN_* knob reaches it from the environment for free. x86 runs it inside
            # the chroot, where NOTHING from the host environment survives — each knob has to
            # be rendered into the payload explicitly. Carrying only the opt-out made the
            # documented EMERGE_PLAN_TIMEOUT a silent no-op on x86 alone (always the built-in
            # 1800s, whatever the operator set). Assert BOTH, so adding a third knob to the lib
            # without carrying it in fails here instead of silently working on 9 builders of 10.
            grep -q '^EMERGE_PLAN_ENABLED=${EMERGE_PLAN_ENABLED}$' "${builder}" \
                || echo "${builder}: chroot payload does not carry EMERGE_PLAN_ENABLED" >>"${out}"
            grep -q '^EMERGE_PLAN_TIMEOUT=${EMERGE_PLAN_TIMEOUT:-1800}$' "${builder}" \
                || echo "${builder}: chroot payload does not carry EMERGE_PLAN_TIMEOUT (host env cannot cross a chroot)" >>"${out}"
        else
            grep -q 'source "${SCRIPT_DIR}/scripts/_emerge-plan-lib.sh"' "${builder}" \
                || echo "${builder}: host-side lib source missing" >>"${out}"
        fi
    done
    if [ -s "${out}" ]; then
        _fail EPL "plumbing" "plan-preview plumbing incomplete" "${out}"
        EPL_FAIL=$((EPL_FAIL+1))
    else
        EPL_PASS=$((EPL_PASS+1))
    fi
    # (e) executed behaviour: the lib really emits the wire and really never fails
    if bash "${TEST_DIR}/emerge-plan-emit.sh" >"${out}" 2>&1; then
        EPL_PASS=$((EPL_PASS+1))
    else
        _fail EPL "behaviour" "emerge-plan-emit.sh failed" "${out}"
        EPL_FAIL=$((EPL_FAIL+1))
    fi
    # (f) the progress-tables.json emerge_plan declaration must agree with the source
    if "${PYTHON}" - "${REPO_DIR}" >"${out}" 2>&1 <<'PY'
import json, os, re, sys
repo = sys.argv[1]
tables = json.load(open(os.path.join(
    repo, "studio/hugmesh_studio/core/progress-tables.json")))
builders = {
    "x86": "build-x86-host-stage4.sh",
    "rpi5": "build-rpi5-stage4.sh",
    "jetson": "build-jetson-stage4.sh",
    "frite": "build-frite-stage4.sh",
    "orangepi5": "build-orangepi5-stage4.sh",
    "orangepizero2": "build-orangepi-zero2-stage4.sh",
    "orangepizero2w": "build-orangepi-zero2w-stage4.sh",
    "orangepizero3": "build-orangepi-zero3-stage4.sh",
    "orangepi3-lts": "build-orangepi3-lts-stage4.sh",
    "orangepi4-lts": "build-orangepi4-lts-stage4.sh",
}
call_re = re.compile(r"^\s*emerge_plan_emit\s+([a-z]+)\s")
bad = []
for plat, script in builders.items():
    entry = tables["platforms"].get(plat)
    if entry is None or "emerge_plan" not in entry:
        bad.append(f"{plat}: no emerge_plan declaration in progress-tables.json")
        continue
    ep = entry["emerge_plan"]
    planned = list(ep.get("planned", ()))
    not_planned = dict(ep.get("not_planned", {}))
    src = open(os.path.join(repo, script), encoding="utf-8", errors="replace")
    found = {m.group(1) for m in (call_re.match(l) for l in src) if m}
    if found != set(planned):
        bad.append(f"{plat}: builder plans {sorted(found)}, table declares {sorted(planned)}")
    emitted = set(entry.get("emerge_groups", {}).get("emitted", ()))
    if set(planned) | set(not_planned) != emitted:
        bad.append(f"{plat}: planned+not_planned={sorted(set(planned) | set(not_planned))} "
                   f"does not partition emitted={sorted(emitted)}")
    if set(planned) & set(not_planned):
        bad.append(f"{plat}: {sorted(set(planned) & set(not_planned))} both planned and not_planned")
    for grp, reason in not_planned.items():
        if not isinstance(reason, str) or len(reason.strip()) < 20:
            bad.append(f"{plat}/{grp}: not_planned has no real reason ({reason!r})")
for b in bad:
    print(b)
sys.exit(1 if bad else 0)
PY
    then
        EPL_PASS=$((EPL_PASS+1))
    else
        _fail EPL "plan-declaration" \
            "progress-tables.json emerge_plan declaration disagrees with the builders" "${out}"
        EPL_FAIL=$((EPL_FAIL+1))
    fi
    # fail-closed: a silently-skipped (or silently-added) check trips one failure
    if [ $((EPL_PASS + EPL_FAIL)) -ne "${EPL_EXPECTED}" ]; then
        _fail EPL "completeness" "$((EPL_PASS + EPL_FAIL))/${EPL_EXPECTED} checks ran"
        EPL_FAIL=$((EPL_FAIL + 1))
    fi
}

# ── four-choice taxonomy parity (TAXO) ──────────────────────────────────────────
# The Studio GUI (gui/pages/mode.py) is the REFERENCE implementation of the flow's
# four-choice opening screen (docs/STUDIO-WIZARD-FLOW.md). This bucket proves the SAME
# four choices are surfaced in the ncurses menu (scripts/build-menu.sh's mode_screen)
# AND the CLI guide (docker/build-image.sh's print_intents_guide), using the code-copy
# (live-extraction) assertion idiom the JOB/COVG buckets use. FAIL-CLOSED: an expected
# pass count, shortfall = failures.
#
#   GOLDEN set  extracted LIVE from mode.py — NOT hand-copied. mode.py imports Qt (can't
#               be imported Qt-free), so the labels are grep'd statically. A canary
#               asserts the golden taxonomy is EXACTLY 4 lines, so a silent shrink/grow
#               of the reference trips the gate (forces golden + every channel to move
#               together). A bogus label must be ABSENT from every channel (proves grep
#               discriminates, not matching everything).
#   registration parity  is manifest-only (User.registration — surfaced only in the
#               Studio users.py + --print-specs; the ncurses/CLI image builders carry no
#               per-user manifest), so the four tokens are asserted in the Studio users
#               surface ONLY. BUILD-MATRIX.md documents that registration is not a
#               menu/CLI image-build knob (the gate stays honest, not vacuously green).
# 12 taxonomy (4 mode.py + 4 menu + 4 cli) + 4 registration = 16 expected.
TAXO_EXPECTED=16
TAXO_PASS=0; TAXO_FAIL=0
run_parity_taxonomy_checks() {
    local mode_py="studio/hugmesh_studio/gui/pages/mode.py"
    local menu="scripts/build-menu.sh"
    local cli="docker/build-image.sh"
    local users_py="studio/hugmesh_studio/gui/pages/users.py"
    local -a golden=("Mesh node" "Local Docker mesh" "Mesh desktop client" "Standalone Gentoo desktop")
    local label

    # 1) GOLDEN source: the 4 labels live in the Studio reference (mode.py).
    for label in "${golden[@]}"; do
        if grep -qF -- "${label}" "${mode_py}"; then TAXO_PASS=$((TAXO_PASS+1))
        else _fail_line "TAXO FAIL golden/mode.py missing '${label}'"; TAXO_FAIL=$((TAXO_FAIL+1)); fi
    done
    # 2) menu channel — each choice must appear as a REAL ui_menu ITEM line
    #    (choice-tag + quoted label), NOT merely as prose. A whole-file substring grep
    #    is VACUOUS here: "Local Docker mesh" also occurs in the ui_menu prompt sentence,
    #    the routing comments, AND every reused local_mesh_screen ui_msg/ui_menu dialog
    #    TITLE below — so deleting the actual opening item (the choice a user can pick)
    #    would leave the string present and the gate falsely green. Anchoring to the
    #    opening-item shape `^<ws><tag><ws>"<label> …` makes dropping any one of the four
    #    a genuine (non-vacuous) grep miss. Tags mirror the golden order.
    local -a menu_tags=("meshnode" "localmesh" "client" "standalone")
    local i
    for i in 0 1 2 3; do
        label="${golden[$i]}"
        if grep -qE -- "^[[:space:]]*${menu_tags[$i]}[[:space:]]+\"${label} " "${menu}"; then
            TAXO_PASS=$((TAXO_PASS+1))
        else
            _fail_line "TAXO FAIL menu channel missing opening choice item '${menu_tags[$i]}  \"${label} …\"' (${menu})"
            TAXO_FAIL=$((TAXO_FAIL+1))
        fi
    done
    # 3) cli channel — each choice must appear as a REAL numbered intent item
    #    (`  N. <label> — …`) in print_intents_guide, not as incidental prose, so
    #    dropping an intent from the guide is likewise a non-vacuous miss.
    for i in 0 1 2 3; do
        label="${golden[$i]}"
        if grep -qE -- "^[[:space:]]*[0-9]+\.[[:space:]]+${label} " "${cli}"; then
            TAXO_PASS=$((TAXO_PASS+1))
        else
            _fail_line "TAXO FAIL cli channel missing numbered intent '${label}' (${cli})"
            TAXO_FAIL=$((TAXO_FAIL+1))
        fi
    done

    # NON-VACUITY canary (a): a bogus label must be ABSENT from every channel file.
    local bogus="Bare-metal cloud image" f
    for f in "${mode_py}" "${menu}" "${cli}"; do
        if grep -qF -- "${bogus}" "${f}"; then
            _fail_line "TAXO FAIL non-vacuity: bogus label '${bogus}' unexpectedly present in ${f} — grep is matching too broadly"
            TAXO_FAIL=$((TAXO_FAIL+1))
        fi
    done
    # NON-VACUITY canary (b): the golden taxonomy is EXACTLY 4 in mode.py.
    local n
    n="$(grep -cE 'Mesh node|Local Docker mesh|Mesh desktop client|Standalone Gentoo desktop' "${mode_py}")"
    if [ "${n}" -ne 4 ]; then
        _fail_line "TAXO FAIL non-vacuity: mode.py golden taxonomy is ${n} lines, expected exactly 4 — the reference changed; update the golden set + every channel together"
        TAXO_FAIL=$((TAXO_FAIL+1))
    fi

    # registration parity (manifest-only): the 4 first-login registration methods live
    # only in the Studio users surface. Asserted here, DOCUMENTED as not-a-menu/CLI knob.
    local tok
    for tok in derive discord gmail password; do
        if grep -qF -- "\"${tok}\"" "${users_py}"; then TAXO_PASS=$((TAXO_PASS+1))
        else _fail_line "TAXO FAIL registration token '${tok}' missing from ${users_py}"; TAXO_FAIL=$((TAXO_FAIL+1)); fi
    done

    # FAIL-CLOSED completeness gate (mirror COVG's COV_EXPECTED): every expected pass
    # must be present — a silent-skip (a file renamed away, a probe that never ran) is a
    # shortfall, not a vacuous green.
    if [ "${TAXO_PASS}" -lt "${TAXO_EXPECTED}" ]; then
        _fail_line "TAXO FAIL completeness: ${TAXO_PASS}/${TAXO_EXPECTED} parity assertions passed"
        TAXO_FAIL=$((TAXO_FAIL + TAXO_EXPECTED - TAXO_PASS))
    fi
}

# ── web/JOB catalog honesty gate (CAT) ──────────────────────────────────────────
# docs/catalog/image-catalog.json is the machine-readable grammar the admin-ui worklist
# multi-select (the "web modal") consumes. The honesty rule + all-menus-mirror require it
# to gate rpi3 EXACTLY like the Studio GUI: rpi3 (1GB RAM) is desktop-only and
# build-rpi5-stage4.sh hard-errors a non-desktop role on --board rpi3, so NO node role may
# offer rpi3 in ANY menu — including this one. This bucket (a) re-emits the catalog and
# fails on drift from the committed copy, and (b) asserts no non-desktop role exposes rpi3.
# NON-VACUITY: the desktop rpi5 role MUST still carry rpi3 (proves the check discriminates,
# not just "rpi3 absent everywhere").
# DEVICE VIEW (arch->family->device taxonomy, additive keys from core/device_catalog):
# (4) no UNSUPPORTED device is serialized with derived roles or selectable config axes
# (visible-but-not-buildable is the whole point of listing them, #351); (5) NON-VACUITY —
# at least one unsupported AND one experimental device exist, proving the status badge
# machinery discriminates; (6) the rpi3 DEVICE's mesh roles are exactly {rpi5-desktop}
# (the device-level twin of the node-rpi3 axis gate in (2)/(3)).
# FAIL-CLOSED: 6 expected assertions.
CAT_EXPECTED=6
run_catalog_checks() {
    local out="${TMP_DIR}/catalog.out"
    if ! "${PYTHON}" - "${REPO_DIR}" >"${out}" 2>&1 <<'PY'
import importlib.util, json, os, sys
repo = sys.argv[1]
# load the (dashed) emitter and the committed artifact
spec = importlib.util.spec_from_file_location(
    "_emit", os.path.join(repo, "scripts", "emit-image-catalog.py"))
emit = importlib.util.module_from_spec(spec)
sys.path.insert(0, os.path.join(repo, "studio"))
spec.loader.exec_module(emit)
fresh = emit.build_image_catalog()
with open(os.path.join(repo, "docs", "catalog", "image-catalog.json"), encoding="utf-8") as fh:
    committed = json.load(fh)

def node_rpi3(cat):
    hits = []
    for mode, roles in cat["roles"].items():
        for e in roles:
            if e["image_class"] == "desktop":
                continue
            for p in e["platforms"]:
                if "rpi3" in p["axes"].get("board", []):
                    hits.append((mode, e["role"]))
    return hits

fails = []
# (1) committed catalog is in sync with the emitter (drift guard)
if committed != fresh:
    fails.append("DRIFT: docs/catalog/image-catalog.json != emit-image-catalog.py output "
                 "(re-run scripts/emit-image-catalog.py)")
# (2) no node role offers rpi3 in the committed (web-served) catalog
bad = node_rpi3(committed)
if bad:
    fails.append(f"NODE-RPI3: node roles offer rpi3 in the web catalog: {bad}")
# (3) NON-VACUITY: the desktop rpi5 role still carries rpi3
desk = [e for e in committed["roles"]["cloud"] if e["role"] == "rpi5-desktop"]
axis = desk and [p for p in desk[0]["platforms"] if p["platform"] == "rpi5"]
if not (axis and "rpi3" in axis[0]["axes"].get("board", [])):
    fails.append("NON-VACUITY: desktop rpi5 role lost rpi3 — the gate would be vacuously green")
# (4) device view honesty: no unsupported device carries derived roles / config axes
devices = committed.get("devices", [])
bad = [d["id"] for d in devices
       if d.get("status") == "unsupported"
       and (d.get("config_axes") or any(d.get("roles", {}).values()))]
if not devices:
    fails.append("DEVICE-VIEW: web catalog lost its devices key (arch/family/device taxonomy)")
elif bad:
    fails.append(f"UNSUPPORTED-BUILDABLE: unsupported devices serialized with roles/axes: {bad}")
# (5) NON-VACUITY: the status machinery must discriminate — both non-default statuses exist
statuses = {d.get("status") for d in devices}
if not {"unsupported", "experimental"} <= statuses:
    fails.append(f"STATUS-VACUITY: need >=1 unsupported AND >=1 experimental device, got {sorted(s for s in statuses if s)}")
# (6) the rpi3 DEVICE offers exactly the desktop image on mesh (device-level node gate)
rpi3 = [d for d in devices if d.get("id") == "rpi3"]
if not (rpi3 and {r["role"] for r in rpi3[0].get("roles", {}).get("mesh", [])} == {"rpi5-desktop"}):
    fails.append("DEVICE-RPI3: the rpi3 device's mesh roles are not exactly {rpi5-desktop}")

for f in fails:
    print("CAT FAIL", f)
print("CAT_OK" if not fails else "CAT_BAD")
PY
    then :; fi
    local passed
    passed=$(( CAT_EXPECTED - $(grep -c '^CAT FAIL' "${out}" || true) ))
    _fail_line "$(grep '^CAT FAIL' "${out}" || true)"
    if [ "${passed}" -lt 0 ]; then passed=0; fi
    CAT_PASS=$((CAT_PASS + passed))
    CAT_FAIL=$((CAT_FAIL + CAT_EXPECTED - passed))
}

# ── BEGIN shared block: SELinux node-policy install (SLX) ───────────────────────
# GATING. specs/selinux/ carried nine refpolicy modules that NOTHING compiled or
# installed for the whole life of the tree, and specs/etc/init.d/selinux-enforce-gate
# was shipped by no builder — both invisible to every existing check. A builder
# quietly losing scripts/_selinux-policy-lib.sh's call site would regress to exactly
# that state, so this bucket is in TOTAL rather than in the informational smokes.
# The delegate script does the work (static wiring + executing the real lib against a
# fake sysroot); this bucket only runs it and folds its own PASS/FAIL tally in.
# FAIL-CLOSED: a short tally is charged as failures — a delegate that dies half-way
# cannot come back green.
# CORRECTION (measured 2026-09-17, #408): this comment used to add "its host-dependent
# branches emit a SKIP-pass so the count never moves". That is FALSE, and it is exactly
# the premise that makes a stale pin look like drift-that-does-not-matter. Three of the
# delegate's fallbacks emit FEWER assertions than the path they replace:
# tests/scripts/test-selinux-policy-install.sh:471 (C3d provision.sh missing) emits 1
# where the success path emits 2; :518 (C3e provision.sh missing) emits 1 where the
# success path emits 2; :531 (C3e relabel block not extractable) emits 1 where it
# emits 2. So a tree without specs/etc/keys-provision/provision.sh emits 159, not 161,
# and a tree whose relabel block moved emits 160. It stays HONEST — the shortfall is
# charged as failures, so none of these can go green — but the count DOES move, and
# the pin below is host- and tree-dependent for that reason. Do not read the accounting
# that follows as "161 everywhere"; read it as "161 on a complete tree".
# 136 = 126 (#518) + the 10 assertions #550 added when it fixed the D-real leg that had
# skipped on every CI pipeline: 1 fixture-digest check + 9 "<module>: compiles against real
# refpolicy headers" legs, one per node-policy module. #550 added the coverage and did NOT
# bump this counter, so main's build-matrix gate has been RED since it merged. The counter is
# fail-closed on purpose and was working exactly as designed — what failed is that nothing
# surfaced it: this repo gates on GitLab CI and merges on GitHub, so a red result never blocks
# a merge. Verified by diffing the emitted assertion NAMES across #550 (10 added, 0 removed),
# not by trusting the delta.
# 142 = 136 + the 6 assertions the issue-#45 first-boot fixes added (deliberate bump):
# 1 C-leg (selinux-built marker written next to the manifest), 1 D-run gate_blocks
# (check_provision_ok refuses on the selinux-load-failed marker), and 4 E-legs
# (autorelabel consumption, the selinux_policy_loaded postcondition, and the two
# matched-pair marker checks provision.sh <-> enforce-gate / build-lib <-> provision.sh).
# 147 = 142 + the 5 E-legs the issue-#45 PER-MODULE load-visibility layer added
# (deliberate bump; verified by running the delegate standalone: 147 emitted, 0 failed):
# semodule stderr captured (no 2>/dev/null on the manifest load), the per-module
# retry that isolates a failing module, the machine-readable selinux-modules.status
# derived from `semodule -l`, the selinux-load-failed marker on any non-loaded
# module, and the provision.sh <-> tests/qemu/assertions.sh status matched pair.
# 161 = 147 + the 14 assertions the 2026-08-22 "SELinux is inert at boot" round added
# across five commits (hugmesh/hugmesh-generator#408). DELIBERATE, and accounted for by
# NAME rather than by delta: the delegate was run standalone at 23660a5d (147 emitted,
# 0 failed) and at this commit (161 emitted, 0 failed), and the two assertion-name lists
# were sorted and diffed with embedded line numbers normalised — 14 added, 0 removed,
# 0 duplicated (`sort | uniq -d` empty). Each addition, with the commit that made it:
#   29272055 "gate node-policy modules on the policy STORE, not on headers" — 4 C3b legs:
#     headers-without-modules still succeeds; a module whose upstream .pp is ABSENT is
#     skipped even though its headers are present; the manifest never names an unloadable
#     module (so check_modules() can pass); the skip message names the package that would
#     fix it.
#   8fe62699 "/usr/sbin .fc rules can never match — usrmerge broke every transition" —
#     1 C3c leg: every /usr/sbin exec rule also labels the /usr/bin path it resolves to.
#   89a131cd "a relabel that changed nothing must not count as a relabel" — 2 C3d legs:
#     a relabel that left work pending is treated as FAILED (so /.autorelabel is
#     re-raised); a genuinely clean relabel still passes (the check is not always-red).
#   6521e7b8 "setfiles labels EVERY path 'kernel' — use restorecon, which works" — 2 C3e
#     legs: restorecon runs first; setfiles is not run when restorecon exists.
#   2398e71c "refuse to ship policy that nothing will load" — 5 C3f legs: USE=selinux on
#     openrc => the init will load policy; openrc merged WITHOUT USE=selinux is positively
#     rejected; an image with no openrc USE record is UNKNOWN, not a silent pass or a
#     false failure; marking selinux-aware FAILS when nothing will load the policy; a
#     capable image is still marked (the check is not always-red).
# All fourteen are distinct assertions over production behaviour, each one half of a
# positive/negative pair — none is a duplicate or a loop artefact, so the EMITTER is
# right and the PIN is what went stale. (Twelve further names differ between the two
# runs purely because a builder line number is embedded in their text, and two more read
# "all 6 mandatory .pp" where they read "all 7" — the store gate now skips the module
# whose upstream .pp is absent. Neither kind changes the count; the nine per-module
# "compiles against real refpolicy headers" legs are 9 in both runs.)
# 2026-12-02: 161 -> 258. Measured twice on origin/main: test-selinux-policy-install.sh emits
# 258 PASS / 0 FAIL both times (deterministic), 97 more than the 2026-09-17 pin; the pin went
# stale. Not re-accounted assertion by assertion this time.
# 2026-12-22: 258 -> 286. The per-image-type enforce-gate cases (#504) add 28: seven
# gate_case assertions, two per builder for the ten builders, and one table check.
SLX_EXPECTED=286
SLX_PASS=0; SLX_FAIL=0
run_selinux_policy_checks() {
    local out="${TMP_DIR}/selinux-policy.out"
    local script="${REPO_DIR}/tests/scripts/test-selinux-policy-install.sh"
    if [ ! -f "${script}" ]; then
        _fail SLX "tests/scripts/test-selinux-policy-install.sh" "gate script missing"
        SLX_FAIL=${SLX_EXPECTED}; return 0
    fi
    bash "${script}" >"${out}" 2>&1 || true
    SLX_PASS="$(grep -c '^  PASS ' "${out}" || true)"
    SLX_FAIL="$(grep -c '^  FAIL ' "${out}" || true)"
    _fail_line "$(grep '^  FAIL ' "${out}" | sed 's/^  FAIL /FAIL [SLX] /' || true)"
    local seen=$((SLX_PASS + SLX_FAIL))
    if [ "${seen}" -ne "${SLX_EXPECTED}" ]; then
        _fail SLX "assertion count" "emitted ${seen} assertions, expected ${SLX_EXPECTED} (update SLX_EXPECTED deliberately)" "${out}"
        SLX_FAIL=$((SLX_FAIL + SLX_EXPECTED - seen))
        [ "${SLX_FAIL}" -lt 1 ] && SLX_FAIL=1
    fi
    return 0
}
# ── END shared block: SELinux node-policy install (SLX) ─────────────────────────

# ── portage-config sync (PCS) ───────────────────────────────────────────────────
# Delegates to tests/scripts/test-portage-config-sync.sh: spec-file DELETIONS
# must reach RESUMED sysroots. The bare cp the builders used propagated
# additions only; #513's retired package.use file survived in a resumed tree
# and the very next build retried the broken glib rebuild (2026-08-05).
PCS_EXPECTED=39
PCS_PASS=0; PCS_FAIL=0
run_portage_config_sync_checks() {
    local out="${TMP_DIR}/portage-config-sync.out"
    local script="${REPO_DIR}/tests/scripts/test-portage-config-sync.sh"
    if [ ! -f "${script}" ]; then
        _fail PCS "tests/scripts/test-portage-config-sync.sh" "gate script missing"
        PCS_FAIL=${PCS_EXPECTED}; return 0
    fi
    bash "${script}" >"${out}" 2>&1 || true
    PCS_PASS="$(grep -c '^  PASS ' "${out}" || true)"
    PCS_FAIL="$(grep -c '^  FAIL ' "${out}" || true)"
    _fail_line "$(grep '^  FAIL ' "${out}" | sed 's/^  FAIL /FAIL [PCS] /' || true)"
    local seen=$((PCS_PASS + PCS_FAIL))
    if [ "${seen}" -ne "${PCS_EXPECTED}" ]; then
        _fail PCS "assertion count" "emitted ${seen} assertions, expected ${PCS_EXPECTED} (update PCS_EXPECTED deliberately)" "${out}"
        PCS_FAIL=$((PCS_FAIL + PCS_EXPECTED - seen))
        [ "${PCS_FAIL}" -lt 1 ] && PCS_FAIL=1
    fi
    return 0
}

# ── requested-atoms resolvable (RAR) ────────────────────────────────────────────
# Delegates to tests/requested-atoms-resolvable.sh: a GLOBAL USE mask in a
# platform spec (make.conf.tmpl) must never silently make a REQUESTED atom
# unresolvable — the 2026-07-30 21:04 failure class, where rpi5's global
# -introspection contradicted firewalld's hard pygobject -> gobject-introspection
# -> glib[introspection] chain and the build died at hour N instead of at gate
# time. Static curated-chain check (see that script's header for why static, not
# host-side resolution). Same fail-closed delegate shape as SLX: a missing
# script is charged in full, a short assertion tally is charged as failures.
# 25 = 17 + the 8 assertions the delegate gained after RAR_EXPECTED=17 was set
# (the x86 profile-binding fix a592ac88/#44 added the hardened/selinux profile
# legs without bumping this counter — the same #550 class the SLX comment above
# documents). Deliberate bump; verified by running the delegate standalone:
# it emits 25 assertions, 0 failed.
# 61 = 25 + 36 from defect L6 (sections F, F' and G): 10 per-platform
# package.provided overlap legs, 4 package.provided-coverage legs, 16 synthesised
# negative controls, 3 report-path probes and 3 cifs-utils/samba legs (rpi5,
# frite, jetson). The six orangepi boards in G's CIFS_UNMEASURED print a NOTE,
# not an assertion; moving one out of that list adds a leg here. Verified by
# running the delegate standalone: 61 assertions, 0 failed.
# 77 = 61 + 16 from G' (a mutation run found G could be made vacuous): 10
# synthesised cifs-utils verdict controls and 6 report-bucket probes. Verified by
# running the delegate standalone: 77 assertions, 0 failed.
RAR_EXPECTED=77
RAR_PASS=0; RAR_FAIL=0
run_requested_atoms_checks() {
    local out="${TMP_DIR}/reqatoms.out"
    local script="${REPO_DIR}/tests/requested-atoms-resolvable.sh"
    if [ ! -f "${script}" ]; then
        _fail RAR "tests/requested-atoms-resolvable.sh" "gate script missing"
        RAR_FAIL=${RAR_EXPECTED}; return 0
    fi
    bash "${script}" >"${out}" 2>&1 || true
    RAR_PASS="$(grep -c '^  PASS ' "${out}" || true)"
    RAR_FAIL="$(grep -c '^  FAIL ' "${out}" || true)"
    _fail_line "$(grep '^  FAIL ' "${out}" | sed 's/^  FAIL /FAIL [RAR] /' || true)"
    local seen=$((RAR_PASS + RAR_FAIL))
    if [ "${seen}" -ne "${RAR_EXPECTED}" ]; then
        _fail RAR "assertion count" "emitted ${seen} assertions, expected ${RAR_EXPECTED} (update RAR_EXPECTED deliberately)" "${out}"
        RAR_FAIL=$((RAR_FAIL + RAR_EXPECTED - seen))
        [ "${RAR_FAIL}" -lt 1 ] && RAR_FAIL=1
    fi
    return 0
}

# ── NON-GATING developer smokes ─────────────────────────────────────────────────
# The worklist-envelope parity smoke (WS-MODEL) and the JOB-channel image-spec
# parity fixture (WS-JOB) exercise the redesign's end-to-end command-translation
# invariants. They are run here for VISIBILITY but deliberately do NOT gate the
# matrix (design 6/7.1: promoted into the gate only once stable) — their result
# never enters TOTAL_FAIL or the exit status below.
SMOKE_REPORT=""
run_nongating_smokes() {
    local spec name path out rc
    for spec in "worklist-smoke:${TEST_DIR}/worklist-smoke.sh" \
                "image-spec-parity:${REPO_DIR}/tests/build-image-spec-parity.sh" \
                "image-spec-guards:${REPO_DIR}/tests/build-image-spec-guards.sh" \
                "image-tor-onion:${REPO_DIR}/tests/build-image-tor-onion.sh" \
                "image-idp:${REPO_DIR}/tests/build-image-idp.sh" \
                "image-dial-identity:${REPO_DIR}/tests/build-image-dial-identity.sh" \
                "idp-builder-functions:${REPO_DIR}/tests/scripts/test-idp-builder-functions.sh" \
                "qemu-matrix-assertions:${REPO_DIR}/tests/qemu/assertions_test.sh" \
                "qemu-avc-workout:${REPO_DIR}/tests/qemu/avc-workout_test.sh" \
                "qemu-stage4-rootfs:${REPO_DIR}/tests/qemu/stage4_rootfs_test.sh" \
                "qemu-e2e-lane:${REPO_DIR}/tests/qemu/qemu-e2e-lane_test.sh" \
                "qemu-mesh-cluster:${REPO_DIR}/tests/qemu/mesh-cluster_test.sh" \
                "kubelet-join-bootstrap:${REPO_DIR}/tests/boot/test-kubelet-join-bootstrap.sh" \
                "platform-key-spelling:${REPO_DIR}/tests/scripts/test-platform-key-spelling.sh" \
                "host-accept-keywords:${REPO_DIR}/tests/scripts/test-host-accept-keywords.sh" \
                "python-targets-seed:${REPO_DIR}/tests/scripts/test-python-targets-seed.sh" \
                "calamares-boost-seed:${REPO_DIR}/tests/scripts/test-calamares-boost-seed.sh" \
                "qt6-keyword-preseeds:${REPO_DIR}/tests/scripts/test-qt6-keyword-preseeds.sh" \
                "intltool-preseed:${REPO_DIR}/tests/scripts/test-intltool-preseed.sh" \
                "arm-desktop-package-sets:${REPO_DIR}/tests/scripts/test-arm-desktop-package-sets.sh" \
                "installer-ui-node-default:${REPO_DIR}/tests/scripts/test-installer-ui-node-default.sh" \
                "host-selinux-tools:${REPO_DIR}/tests/scripts/test-host-selinux-tools.sh" \
                "builder-log-paths:${REPO_DIR}/tests/scripts/test-builder-log-paths.sh" \
                "builder-resume-safety:${REPO_DIR}/tests/scripts/test-builder-resume-safety.sh" \
                "makefile-reown-skips-sysroot:${REPO_DIR}/tests/scripts/test-makefile-reown-skips-sysroot.sh" \
                "dracut-cross-lib:${REPO_DIR}/tests/scripts/test-dracut-cross-lib.sh" \
                "host-mutation-guard:${REPO_DIR}/tests/scripts/test-host-mutation-guard.sh" \
                "sharedbinpkg-prebuild-target:${TEST_DIR}/prebuild-smoke.sh" \
                "sharedbinpkg-per-board-pkgdir:${REPO_DIR}/tests/scripts/test-rpi5-per-board-pkgdir.sh" \
                "sharedbinpkg-ro-distdir:${REPO_DIR}/tests/scripts/test-arm-ro-distdir.sh" \
                "sharedbinpkg-pool-fingerprint:${REPO_DIR}/tests/scripts/test-binpkg-pool-fingerprint.sh" \
                "sharedbinpkg-shared-assets:${REPO_DIR}/tests/scripts/test-shared-build-assets.sh" \
                "sharedbinpkg-host-bdep-pool:${REPO_DIR}/tests/scripts/test-host-bdep-pool.sh" \
                "sharedbinpkg-kernel-cache:${REPO_DIR}/tests/scripts/test-kernel-artifact-cache.sh" \
                "managed-services-gate:${REPO_DIR}/tests/managed-services/test-managed-services-gate.sh" \
                "package-completeness:${REPO_DIR}/tests/build-package-completeness.sh" \
                "arm-payload-gates:${REPO_DIR}/tests/build-arm-payload-gates.sh" \
                "spec-use-parity:${REPO_DIR}/tests/scripts/test-spec-use-parity.sh" \
                "edge-ai-cuda-host-compiler:${REPO_DIR}/tests/scripts/test-edge-ai-cuda-host-compiler.sh" \
                "x86-artifact-integrity:${REPO_DIR}/tests/scripts/test-x86-artifact-integrity.sh" \
                "nullmailer-cross-postinst:${REPO_DIR}/tests/scripts/test-nullmailer-cross-postinst.sh" \
                "seed-host-nullmail:${REPO_DIR}/tests/scripts/test-seed-host-nullmail.sh" \
                "desktop-firmware-input-wifi:${REPO_DIR}/tests/scripts/test-desktop-firmware-input-wifi.sh" \
                "frozen-build-source:${REPO_DIR}/tests/scripts/test-frozen-build-source.sh"; do
        name="${spec%%:*}"; path="${spec#*:}"
        if [ ! -f "${path}" ]; then
            SMOKE_REPORT+="  ${name}: SKIP (not present)"$'\n'; continue
        fi
        out="${TMP_DIR}/smoke-${name}.out"
        if PYTHON="${PYTHON}" bash "${path}" >"${out}" 2>&1; then
            SMOKE_REPORT+="  ${name}: PASS"$'\n'
        else
            rc=$?
            # sharedbinpkg-* is FAIL-CLOSED: score_sharedbinpkg_smokes turns a non-PASS
            # into a real SBP failure that enters TOTAL. Everything else is advisory.
            case "${name}" in
                sharedbinpkg-*) SMOKE_REPORT+="  ${name}: FAIL rc=${rc} (GATED — fails the matrix via SBP)"$'\n' ;;
                *)              SMOKE_REPORT+="  ${name}: FAIL rc=${rc} (non-gating — does NOT fail the matrix)"$'\n' ;;
            esac
            printf 'smoke FAIL [%s]:\n' "${name}" >&2
            sed 's/^/    | /' "${out}" | tail -n 8 >&2
        fi
    done
}

# ── shared-binpkg / shared-asset family: FAIL-CLOSED (enters TOTAL) ─────────────
# The smokes above are informational by design. This family is NOT: it carries the
# SIGILL pool-fingerprint guard, the per-board pool split, the read-only distfiles
# wiring and — since the shared-asset root — the stage3 seed RE-VERIFICATION, the
# per-arch seed keying and the single-writer pool lock. A silent regression there ships
# an image that SIGILLs, or unpacks an unverified seed. The kernel-cache smoke is in the
# same family for the same reason: it guards a cache whose key must include the SIGNING
# KEY FINGERPRINT (a weakened key would silently reuse kernels tied to a retired key)
# and whose hit path must never bypass an artifact-integrity gate. So these are gated,
# and a MISSING file counts as a failure too: deleting a smoke must not shrink the gate.
SBP_PASS=0; SBP_FAIL=0
SBP_EXPECTED=7
SBP_NAMES=(sharedbinpkg-prebuild-target sharedbinpkg-per-board-pkgdir
           sharedbinpkg-ro-distdir sharedbinpkg-pool-fingerprint
           sharedbinpkg-shared-assets sharedbinpkg-host-bdep-pool
           sharedbinpkg-kernel-cache)
score_sharedbinpkg_smokes() {
    local n
    for n in "${SBP_NAMES[@]}"; do
        if printf '%s' "${SMOKE_REPORT}" | grep -x "  ${n}: PASS" >/dev/null; then
            SBP_PASS=$((SBP_PASS + 1))
        else
            SBP_FAIL=$((SBP_FAIL + 1))
            _fail_line "$(printf 'FAIL [SBP] %s did not PASS (shared-binpkg family is FAIL-CLOSED)' "${n}")"
        fi
    done
    # completeness: the name list and SBP_EXPECTED must not drift apart
    if [ "${#SBP_NAMES[@]}" -ne "${SBP_EXPECTED}" ]; then
        _fail_line "$(printf 'FAIL [SBP] completeness: %d names vs SBP_EXPECTED=%d — update both' \
            "${#SBP_NAMES[@]}" "${SBP_EXPECTED}")"
        SBP_FAIL=$((SBP_FAIL + 1))
    fi
}

# ── sendfile-noise ORDERING + residue (SFO) ─────────────────────────────────────
# The sendfile-noise pin (scripts/patch-portage-file-copy.py) is worth ~88k traceback
# lines per x86 build (308386 measured in out/build-snap-build-x86.log), and its whole
# value is in WHERE the calls sit. Nothing pinned that until this bucket:
#   * the in-chroot RE-patch must run AFTER the payload's
#     `emerge --oneshot --update --newuse sys-apps/portage` (that self-update replaces
#     util/file_copy.py with the pristine upstream file and undoes the pre-chroot patch)
#     and BEFORE the @world pass (which merges the hundreds of thousands of files whose
#     tracebacks are the actual noise). Move it one line the wrong side of either and the
#     build is silently noisy again — no failure, no warning, just a drowned log pane.
#   * the staging `cp` of the patcher into ${SYSROOT}/tmp must precede the chroot heredoc,
#     or the in-chroot leg degrades to its "patcher not staged" warning.
#   * the revert must sit AFTER the kernel chroot (which merges gentoo-sources under the
#     same portage) and BEFORE the packaging banner, or the shipped image keeps a portage
#     that disagrees with its own vdb CONTENTS md5 forever.
# And the RESIDUE pairing, which is a real 2026-08-26 regression: the pristine
# <file>.hugmesh-orig copy was unconditional for one change set. --revert has ONE caller,
# but pcs_quiet_sendfile_noise is called by ALL TEN builders, so the nine ARM/Jetson lanes
# each shipped a ~4 KB vdb-unowned duplicate of a portage source file inside images that
# stage AIDE. The copy is opt-in now (`backup` / --backup); this bucket fails any builder
# that opts in WITHOUT reverting, which is what stops a future lane copying the x86 call.
# FAIL-CLOSED: 14 expected (6 ordering + 1 pairing sweep + 7 live patcher/lib behaviours).
SFO_EXPECTED=14
SFO_PASS=0; SFO_FAIL=0
# line number of the FIRST line of ${1} containing the FIXED string ${2}; empty if absent.
_sfo_line() { grep -nF -m1 -- "$2" "$1" 2>/dev/null | cut -d: -f1; }
_sfo_ord() { # NAME FILE EARLIER-FIXED-STRING LATER-FIXED-STRING
    local name="$1" f="$2" a b
    a="$(_sfo_line "${f}" "$3")"; b="$(_sfo_line "${f}" "$4")"
    if [ -z "${a}" ] || [ -z "${b}" ]; then
        printf 'missing anchor in %s\n  earlier: %s -> %s\n  later:   %s -> %s\n' \
            "${f}" "$3" "${a:-<not found>}" "$4" "${b:-<not found>}" >"${TMP_DIR}/sfo.out"
        _fail SFO "${name}" "anchor text not found (the probe or the builder drifted)" "${TMP_DIR}/sfo.out"
        SFO_FAIL=$((SFO_FAIL+1)); return 0
    fi
    if [ "${a}" -lt "${b}" ]; then
        SFO_PASS=$((SFO_PASS+1))
    else
        printf '%s:%s  %s\n%s:%s  %s\n' "${f}" "${a}" "$3" "${f}" "${b}" "$4" >"${TMP_DIR}/sfo.out"
        _fail SFO "${name}" "expected line ${a} to come BEFORE line ${b}" "${TMP_DIR}/sfo.out"
        SFO_FAIL=$((SFO_FAIL+1))
    fi
}
_sfo_chk() { # NAME RC DETAIL-FILE  — RC 0 = pass
    if [ "$2" -eq 0 ]; then SFO_PASS=$((SFO_PASS+1))
    else _fail SFO "$1" "assertion failed" "$3"; SFO_FAIL=$((SFO_FAIL+1)); fi
}
run_sendfile_ordering_checks() {
    local x86=build-x86-host-stage4.sh out="${TMP_DIR}/sfo.out" rc
    # (a) ORDERING — every anchor is a FIXED string, so a reflow that keeps the code but
    #     moves the line still passes, while an actual re-ordering fails loudly.
    _sfo_ord "stage-cp before the payload chroot" "${x86}" \
        'cp "${SCRIPT_DIR}/scripts/patch-portage-file-copy.py" "${SYSROOT}/tmp/hugmesh-patch-portage-file-copy.py"' \
        'chroot "${SYSROOT}" /bin/bash -eo pipefail <<CHROOT'
    _sfo_ord "pre-chroot patch before the payload chroot" "${x86}" \
        'pcs_quiet_sendfile_noise "${SYSROOT}" backup' \
        'chroot "${SYSROOT}" /bin/bash -eo pipefail <<CHROOT'
    _sfo_ord "re-patch AFTER the portage self-update" "${x86}" \
        'emerge --oneshot --update --newuse sys-apps/portage' \
        'python3 /tmp/hugmesh-patch-portage-file-copy.py --backup /'
    _sfo_ord "re-patch BEFORE the @world pass" "${x86}" \
        'python3 /tmp/hugmesh-patch-portage-file-copy.py --backup /' \
        'emerge --update --deep --newuse --keep-going --exclude sys-apps/portage ${EMERGE_EXCLUDE} @world 2>&1'
    # the 4-space indent selects the KERNEL chroot heredoc, not the payload one at col 0.
    _sfo_ord "revert AFTER the kernel chroot" "${x86}" \
        '    chroot "${SYSROOT}" /bin/bash -eo pipefail <<CHROOT' \
        'pcs_unquiet_sendfile_noise "${SYSROOT}"'
    _sfo_ord "revert BEFORE the packaging banner" "${x86}" \
        'pcs_unquiet_sendfile_noise "${SYSROOT}"' \
        'banner "Packaging stage4 tarball"'
    # (b) PAIRING — opting into the pristine backup obliges you to consume it. Scans every
    #     stage4 builder: a `backup` opt-in with no later revert in the SAME file is the
    #     regression this bucket exists to forbid. Comment lines are stripped so the
    #     explanatory prose around each call cannot satisfy (or trip) the check.
    : >"${out}"
    local b optin rev
    for b in build-*-stage4.sh; do
        [ -e "${b}" ] || continue
        optin="$( { grep -nF -- 'pcs_quiet_sendfile_noise "${SYSROOT}" backup' "${b}"
                    grep -nF -- 'patch-portage-file-copy.py --backup' "${b}"
                  } | grep -v '^[0-9]*:[[:space:]]*#' | cut -d: -f1 | sort -n | head -1)"
        rev="$( { grep -nF -- 'pcs_unquiet_sendfile_noise' "${b}"
                  grep -nF -- 'patch-portage-file-copy.py" --revert' "${b}"
                } | grep -v '^[0-9]*:[[:space:]]*#' | cut -d: -f1 | sort -n | tail -1)"
        if [ -n "${optin}" ] && [ -z "${rev}" ]; then
            echo "${b}: opts into the .hugmesh-orig backup at line ${optin} but never reverts — the image would ship a vdb-unowned copy of portage/util/file_copy.py" >>"${out}"
        elif [ -n "${optin}" ] && [ -n "${rev}" ] && [ "${rev}" -lt "${optin}" ]; then
            echo "${b}: reverts at line ${rev}, BEFORE its backup opt-in at line ${optin} — the copy survives into the image" >>"${out}"
        fi
    done
    [ -s "${out}" ]; rc=$?     # rc 0 means the file HAS content, i.e. a failure
    _sfo_chk "backup opt-in is paired with a revert (all ten builders)" \
        "$( [ "${rc}" -eq 0 ] && echo 1 || echo 0 )" "${out}"
    # (c) LIVE BEHAVIOUR — run the real patcher against a synthetic sysroot built from the
    #     patcher's OWN anchor constants, so the fixture cannot drift from the pin and the
    #     probe needs no portage installed on the CI box.
    local sfo="${TMP_DIR}/sfo-root"
    rm -rf "${sfo}"; mkdir -p "${sfo}"
    if ! "${PYTHON}" - "${REPO_DIR}" "${sfo}" >"${out}" 2>&1 <<'SFOPY'
import importlib.util, os, sys
repo, w = sys.argv[1], sys.argv[2]
spec = importlib.util.spec_from_file_location(
    "pf", os.path.join(repo, "scripts/patch-portage-file-copy.py"))
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)          # __name__ != "__main__", so main() does not run
body = (
    "import errno\nimport sys\nimport logging\n\nlogger = logging.getLogger(__name__)\n\n\n"
    "def _do_sendfile(srcfd, dstfd, offset, count):\n    pass\n\n\n"
    "def _fastcopy(srcfd, dstfd, offset, count):\n"
    "    if srcfd:\n        if dstfd:\n            if offset:\n"
    + mod.ANCHOR_TRY
    + "\n\ndef _get_chunks(src):\n    return None\n"
)
compile(body, "fixture", "exec")      # the patcher refuses to write non-compiling output
d = os.path.join(w, "sysroot", "usr", "lib", "python3.13",
                 "site-packages", "portage", "util")
os.makedirs(d, exist_ok=True)
open(os.path.join(d, "file_copy.py"), "w").write(body)
open(os.path.join(w, "pristine.py"), "w").write(body)
SFOPY
    then
        _fail SFO "fixture" "could not build the synthetic sysroot" "${out}"
        SFO_FAIL=$((SFO_FAIL + 6)); return 0
    fi
    local root="${sfo}/sysroot"
    local fc="${root}/usr/lib/python3.13/site-packages/portage/util/file_copy.py"
    local patcher="${REPO_DIR}/scripts/patch-portage-file-copy.py"
    # 1. the NINE ARM lanes' spelling (no opt-in): patches, and leaves NOTHING beside it.
    cp "${sfo}/pristine.py" "${fc}"
    "${PYTHON}" "${patcher}" "${root}" >"${out}" 2>&1
    { grep -q 'HUGMESH PINNED WORKAROUND' "${fc}" \
        && [ -z "$(find "${root}" -name '*.hugmesh-orig' -print -quit)" ]; }; rc=$?
    _sfo_chk "plain patch applies and leaves no .hugmesh-orig" "${rc}" "${out}"
    # 2. --backup DOES leave one (the x86 lane's opt-in still works).
    cp "${sfo}/pristine.py" "${fc}"; rm -f "${fc}.hugmesh-orig"
    "${PYTHON}" "${patcher}" --backup "${root}" >"${out}" 2>&1
    [ -f "${fc}.hugmesh-orig" ]; rc=$?
    _sfo_chk "--backup saves the pristine copy beside the file" "${rc}" "${out}"
    # 3. --revert restores the pristine bytes EXACTLY and removes the copy.
    "${PYTHON}" "${patcher}" --revert "${root}" >"${out}" 2>&1
    { cmp -s "${fc}" "${sfo}/pristine.py" && [ ! -e "${fc}.hugmesh-orig" ]; }; rc=$?
    _sfo_chk "--revert restores byte-exactly and deletes the copy" "${rc}" "${out}"
    # 4. `--revert --backup` is refused, not silently resolved one way.
    "${PYTHON}" "${patcher}" --revert --backup "${root}" >"${out}" 2>&1; rc=$?
    _sfo_chk "--revert --backup is refused" "$( [ "${rc}" -ne 0 ] && echo 0 || echo 1 )" "${out}"
    # 5/6. THE LIB, the way a builder actually calls it. Run in a FRESH bash: shell
    #      functions are not exported, so hostguard_mutation_allowed cannot leak in from
    #      this harness and the "/" leg fails closed — the probe never touches the CI
    #      machine's own portage.
    cp "${sfo}/pristine.py" "${fc}"; rm -f "${fc}.hugmesh-orig"
    bash -c 'set -u; unset -f hostguard_mutation_allowed 2>/dev/null
             . "$1/scripts/_portage-config-lib.sh"; pcs_quiet_sendfile_noise "$2"' \
        _ "${REPO_DIR}" "${root}" >"${out}" 2>&1
    { grep -q 'HUGMESH PINNED WORKAROUND' "${fc}" \
        && [ -z "$(find "${root}" -name '*.hugmesh-orig' -print -quit)" ]; }; rc=$?
    _sfo_chk "pcs_quiet_sendfile_noise SYSROOT (the ARM spelling) leaves no residue" "${rc}" "${out}"
    # The round-trip is asserted in TWO halves, and the mid-flight half is the load-bearing
    # one. "Reverted file == pristine file" is ALSO true when the patch never applied at
    # all, so on its own this probe passes vacuously for any breakage that stops the
    # patcher running — measured: mutating the lib so it feeds the patcher an unknown flag
    # makes pcs_quiet_sendfile_noise warn, return 0, leave the file pristine, and this
    # check went GREEN. So: patch, ASSERT IT ACTUALLY HAPPENED (marker in, backup beside
    # it), then revert and assert the bytes came back with nothing left over.
    cp "${sfo}/pristine.py" "${fc}"; rm -f "${fc}.hugmesh-orig"
    bash -c 'set -u; unset -f hostguard_mutation_allowed 2>/dev/null
             . "$1/scripts/_portage-config-lib.sh"
             pcs_quiet_sendfile_noise "$2" backup' \
        _ "${REPO_DIR}" "${root}" >"${out}" 2>&1
    { grep -q 'HUGMESH PINNED WORKAROUND' "${fc}" && [ -f "${fc}.hugmesh-orig" ]; }; rc=$?
    if [ "${rc}" -ne 0 ]; then
        printf 'patched=%s backup=%s (the round-trip below cannot mean anything)\n' \
            "$(grep -q 'HUGMESH PINNED WORKAROUND' "${fc}" && echo yes || echo NO)" \
            "$([ -f "${fc}.hugmesh-orig" ] && echo yes || echo NO)" >>"${out}"
    fi
    _sfo_chk "pcs_quiet_sendfile_noise ... backup actually patches AND saves the copy" "${rc}" "${out}"
    bash -c 'set -u; unset -f hostguard_mutation_allowed 2>/dev/null
             . "$1/scripts/_portage-config-lib.sh"
             pcs_unquiet_sendfile_noise "$2"' \
        _ "${REPO_DIR}" "${root}" >"${out}" 2>&1
    { cmp -s "${fc}" "${sfo}/pristine.py" \
        && [ -z "$(find "${root}" -name '*.hugmesh-orig' -print -quit)" ]; }; rc=$?
    _sfo_chk "pcs_unquiet_sendfile_noise restores byte-exactly and leaves no residue" "${rc}" "${out}"
    # fail-closed: a silently skipped (or added) check trips one failure
    if [ $((SFO_PASS + SFO_FAIL)) -ne "${SFO_EXPECTED}" ]; then
        _fail SFO "completeness" "$((SFO_PASS + SFO_FAIL))/${SFO_EXPECTED} checks ran"
        SFO_FAIL=$((SFO_FAIL + 1))
    fi
}

# ── image-side identity artefacts (BCF) ─────────────────────────────────────────
# Two writer<->reader contracts that both failed SILENTLY — a wrong image, a green build:
#   (a) brand.conf. build-x86-host-stage4.sh writes BRAND_NAME/BRAND_TITLE/ACCENT_COLOR
#       into the image-side brand.conf; specs/usr/sbin/hugmesh-branding reads it with the
#       STRICT KEY=VALUE parser at :83 ("never dot-source"), whose _load_brand_conf strips
#       ONE layer of surrounding quotes and then takes the value LITERALLY — it never
#       unescapes a backslash. The writer used `printf %q`, justified by a comment that
#       claimed the file was dot-sourced. Measured consequence, the real applier over a
#       staged sysroot: GRUB_DISTRIBUTOR="Gentoo\ Linux", theme.txt
#       title-text: "Gentoo\ Linux", wallpaper Name=Gentoo\ Linux — the BOOT SCREEN — and
#       ACCENT_COLOR arriving as \#4d7fd6, which _norm_accent rejects, silently discarding
#       the operator's --accent-color. So: feed a brand.conf written by THE BUILDER'S OWN
#       emitter through THE APPLIER'S OWN parser, both EXTRACTED verbatim, and assert the
#       values come back byte-identical. Neither side can drift alone without failing here.
#   (b) the two modprobe.d drop-ins. --unaffiliated's usage text promises "no hugmesh-*
#       tools or /etc/hugmesh markers", but harden_radios' single call site has NO
#       unaffiliated gate (and it truncates its file unconditionally, so the file — and
#       the name — exists even with both radios ON), and the nouveau blacklist is gated
#       only on the NVIDIA driver, which `--role standalone-unaffiliated --gpu-driver
#       nvidia` legitimately selects. Assert BOTH arms of the name pair still exist and
#       that no write site spells a hugmesh-* modprobe.d path literally any more.
# FAIL-CLOSED: 6 expected (2 extraction + 1 round-trip + 3 neutral-name).
BCF_EXPECTED=6
BCF_PASS=0; BCF_FAIL=0
run_brandconf_fidelity_checks() {
    local out="${TMP_DIR}/bcf.out" x86=build-x86-host-stage4.sh
    local applier="${REPO_DIR}/specs/usr/sbin/hugmesh-branding"
    local w="${TMP_DIR}/bcf"; rm -rf "${w}"; mkdir -p "${w}"
    # (a) ROUND-TRIP. Both halves are EXTRACTED, never re-typed: _brand_conf_kv from the
    #     builder and _load_brand_conf from the applier. A future edit to either that
    #     breaks the contract fails here rather than on the operator's boot screen.
    awk '/^    _brand_conf_kv\(\) \{/,/^    \}$/' "${x86}" | sed 's/^    //' >"${w}/emit.sh"
    awk '/^_load_brand_conf\(\) \{/,/^\}$/' "${applier}" >"${w}/load.sh"
    local half
    for half in emit load; do
        if [ ! -s "${w}/${half}.sh" ]; then
            printf 'could not extract %s (the function was renamed or reshaped)\n' "${half}" >"${out}"
            _fail BCF "extract-${half}" "half of the writer<->reader pair is missing" "${out}"
            BCF_FAIL=$((BCF_FAIL+1))
        else
            BCF_PASS=$((BCF_PASS+1))
        fi
    done
    if [ -s "${w}/emit.sh" ] && [ -s "${w}/load.sh" ]; then
        # Values chosen to be the exact shapes printf %q mangled: a space, and a leading #.
        if bash -c '
            set -u
            err() { printf "ERROR: %s\n" "$*" >&2; }
            warn() { printf "WARN: %s\n" "$*" >&2; }
            . "$1/emit.sh"
            {   echo "# written by the builder emitter, extracted verbatim"
                _brand_conf_kv BRAND_NAME   "gentoo"
                _brand_conf_kv BRAND_TITLE  "Gentoo Linux"
                _brand_conf_kv ACCENT_COLOR "#4d7fd6"
            } > "$1/brand.conf"
            . "$1/load.sh"
            BRAND_NAME=x; BRAND_TITLE=x; ACCENT_COLOR=x; COLOR_SCHEME_NAME=x
            _load_brand_conf "$1/brand.conf"
            rc=0
            [ "${BRAND_NAME}"   = "gentoo" ]       || { echo "BRAND_NAME came back as [${BRAND_NAME}]"; rc=1; }
            [ "${BRAND_TITLE}"  = "Gentoo Linux" ] || { echo "BRAND_TITLE came back as [${BRAND_TITLE}] — the writer emitted something this reader does not unescape"; rc=1; }
            [ "${ACCENT_COLOR}" = "#4d7fd6" ]      || { echo "ACCENT_COLOR came back as [${ACCENT_COLOR}] — _norm_accent REJECTS this and silently uses the default"; rc=1; }
            case "${BRAND_TITLE}${ACCENT_COLOR}" in *\\*) echo "a BACKSLASH survived the read — this is the printf %q defect"; rc=1 ;; esac
            [ "${rc}" -eq 0 ] || cat "$1/brand.conf"
            exit "${rc}"' _ "${w}" >"${out}" 2>&1
        then
            BCF_PASS=$((BCF_PASS+1))
        else
            _fail BCF "brand.conf round-trip" "the builder's emitter and the applier's parser disagree" "${out}"
            BCF_FAIL=$((BCF_FAIL+1))
        fi
    else
        BCF_FAIL=$((BCF_FAIL+1))   # keep the assertion count fixed when extraction failed
    fi
    # (b) NEUTRAL NAMES — one assertion per arm, plus "no literal left at a write site".
    : >"${out}"
    { grep -q 'MODPROBE_RADIO_CONF="gentoo-radio-blacklist.conf"' "${x86}" \
      && grep -q 'MODPROBE_NVIDIA_CONF="gentoo-nvidia.conf"' "${x86}"; } \
        || echo "the unaffiliated arm no longer declares neutral modprobe.d names" >>"${out}"
    if [ -s "${out}" ]; then
        _fail BCF "unaffiliated modprobe.d names" "missing" "${out}"; BCF_FAIL=$((BCF_FAIL+1))
    else BCF_PASS=$((BCF_PASS+1)); fi
    : >"${out}"
    { grep -q 'MODPROBE_RADIO_CONF="hugmesh-radio-blacklist.conf"' "${x86}" \
      && grep -q 'MODPROBE_NVIDIA_CONF="hugmesh-nvidia.conf"' "${x86}"; } \
        || echo "the BRANDED arm no longer declares the historical modprobe.d names (docs/RUNNING.md documents /etc/modprobe.d/hugmesh-radio-blacklist.conf)" >>"${out}"
    if [ -s "${out}" ]; then
        _fail BCF "branded modprobe.d names" "drifted" "${out}"; BCF_FAIL=$((BCF_FAIL+1))
    else BCF_PASS=$((BCF_PASS+1)); fi
    # A write site must resolve the variable, never spell a name — that is the whole point
    # of the pair, and it is how an ungated call site (harden_radios) stops leaking one.
    : >"${out}"
    grep -n 'etc/modprobe\.d/hugmesh-' "${x86}" | grep -v '^[0-9]*:[[:space:]]*#' >>"${out}" || true
    if [ -s "${out}" ]; then
        _fail BCF "literal hugmesh-* modprobe.d path at a write site" \
            "must resolve \${MODPROBE_RADIO_CONF}/\${MODPROBE_NVIDIA_CONF} instead" "${out}"
        BCF_FAIL=$((BCF_FAIL+1))
    else
        BCF_PASS=$((BCF_PASS+1))
    fi
    if [ $((BCF_PASS + BCF_FAIL)) -ne "${BCF_EXPECTED}" ]; then
        _fail BCF "completeness" "$((BCF_PASS + BCF_FAIL))/${BCF_EXPECTED} checks ran"
        BCF_FAIL=$((BCF_FAIL + 1))
    fi
}

# ── walk the matrix ─────────────────────────────────────────────────────────────
[ -f "${MATRIX}" ] || { echo "matrix.tsv not found at ${MATRIX}" >&2; exit 1; }

ROWS=0
while IFS=$'\t' read -r platform role env board flavor desktop; do
    case "${platform}" in \#*|"") continue ;; esac
    [ "${board}" = "-" ]   && board=""
    [ "${flavor}" = "-" ]  && flavor=""
    [ "${desktop}" = "-" ] && desktop=""
    ROWS=$((ROWS+1))
    check_cli  "${platform}" "${role}" "${env}" "${board}" "${flavor}" "${desktop}"
    check_make "${platform}" "${role}" "${env}" "${board}" "${flavor}" "${desktop}"
    check_gui  "${platform}" "${role}" "${env}" "${board}" "${flavor}" "${desktop}"
done < "${MATRIX}"

run_menu_channel
run_job_channel
run_threading_checks
run_gui_threading_checks
run_negative_checks
run_gui_gating_checks
run_flag_coverage
run_emerge_group_banner_checks
run_emerge_plan_checks
run_parity_taxonomy_checks
run_catalog_checks
# ── BEGIN shared block: SELinux node-policy install (SLX) ──
run_selinux_policy_checks
run_portage_config_sync_checks
# ── END shared block: SELinux node-policy install (SLX) ────
run_requested_atoms_checks
run_sendfile_ordering_checks
run_brandconf_fidelity_checks
run_nongating_smokes
score_sharedbinpkg_smokes

TOTAL_PASS=$((CLI_PASS + MAKE_PASS + MENU_PASS + GUI_PASS + JOB_PASS + THR_PASS + NEG_PASS + COV_PASS + EGB_PASS + EPL_PASS + TAXO_PASS + CAT_PASS + SLX_PASS + RAR_PASS + SBP_PASS + PCS_PASS + SFO_PASS + BCF_PASS))
TOTAL_FAIL=$((CLI_FAIL + MAKE_FAIL + MENU_FAIL + GUI_FAIL + JOB_FAIL + THR_FAIL + NEG_FAIL + COV_FAIL + EGB_FAIL + EPL_FAIL + TAXO_FAIL + CAT_FAIL + SLX_FAIL + RAR_FAIL + SBP_FAIL + PCS_FAIL + SFO_FAIL + BCF_FAIL))

# COMPLETENESS gate (fail-closed): every channel must have PASSED every matrix
# row — not merely "no failures". This catches the silent-skip class of hole
# (a crashed channel child, a row one channel's parse never reached) where a
# per-row counter simply does not tick and the "5 channels per cell" guarantee
# would otherwise degrade without a single FAIL line.
CH_SHORT=0
for _ch in CLI MAKE MENU GUI JOB; do
    _pv="${_ch}_PASS"
    if [ "${!_pv}" -ne "${ROWS}" ]; then
        _fail_line "$(printf 'FAIL [%s] channel INCOMPLETE: %d/%d matrix rows passed' \
            "${_ch}" "${!_pv}" "${ROWS}")"
        CH_SHORT=1
    fi
done

echo    "── build-matrix check ──────────────────────────────────────"
echo    "matrix cells: ${ROWS}"
printf  'CLI  (--print-plan):    %3d passed, %d failed\n' "${CLI_PASS}"  "${CLI_FAIL}"
printf  'MAKE (make -n):         %3d passed, %d failed\n' "${MAKE_PASS}" "${MAKE_FAIL}"
printf  'MENU (build_make_cmd):  %3d passed, %d failed\n' "${MENU_PASS}" "${MENU_FAIL}"
printf  'GUI  (--print-command): %3d passed, %d failed\n' "${GUI_PASS}"  "${GUI_FAIL}"
printf  'JOB  (build-image.sh):  %3d passed, %d failed\n' "${JOB_PASS}"  "${JOB_FAIL}"
printf  'THRD (flag threading):  %3d passed, %d failed\n' "${THR_PASS}"  "${THR_FAIL}"
printf  'NEG  (flag boundary):   %3d passed, %d failed\n' "${NEG_PASS}"  "${NEG_FAIL}"
printf  'COVG (flag coverage):   %3d passed, %d failed\n' "${COV_PASS}"  "${COV_FAIL}"
printf  'EGB  (emerge-group banners): %3d passed, %d failed\n' "${EGB_PASS}" "${EGB_FAIL}"
printf  'EPL  (emerge-plan preview): %3d passed, %d failed\n' "${EPL_PASS}" "${EPL_FAIL}"
printf  'TAXO (4-choice parity): %3d passed, %d failed\n' "${TAXO_PASS}" "${TAXO_FAIL}"
printf  'CAT  (web-catalog honesty): %3d passed, %d failed\n' "${CAT_PASS}" "${CAT_FAIL}"
printf  'SLX  (selinux policy install): %3d passed, %d failed\n' "${SLX_PASS}" "${SLX_FAIL}"
printf  'PCS  (portage-config sync): %3d passed, %d failed\n' "${PCS_PASS}" "${PCS_FAIL}"
printf  'RAR  (requested-atoms resolvable): %3d passed, %d failed\n' "${RAR_PASS}" "${RAR_FAIL}"
printf  'SBP  (shared-binpkg/assets, gated): %3d passed, %d failed\n' "${SBP_PASS}" "${SBP_FAIL}"
printf  'SFO  (sendfile ordering/residue): %3d passed, %d failed\n' "${SFO_PASS}" "${SFO_FAIL}"
printf  'BCF  (brand.conf + neutral names): %3d passed, %d failed\n' "${BCF_PASS}" "${BCF_FAIL}"
printf  'TOTAL:                  %3d passed, %d failed\n' "${TOTAL_PASS}" "${TOTAL_FAIL}"
if [ -n "${SMOKE_REPORT}" ]; then
    echo "── developer smokes (informational, NOT in TOTAL — EXCEPT the"
    echo "   sharedbinpkg-* family, which is scored fail-closed into SBP) ──"
    printf '%s' "${SMOKE_REPORT}"
fi
# ── VERDICT (stdout, LAST line of the run) ──────────────────────────────────────
# The TOTAL line above is followed by ~40 lines of informational smokes, so on a
# tailed run it scrolls out of view while every visible line reads PASS. This block
# is the last thing printed and states the rc in words, and it repeats the FAIL
# headlines that otherwise exist only on stderr. #408 is the cost of not having it.
_rc=0
{ [ "${TOTAL_FAIL}" -eq 0 ] && [ "${ROWS}" -gt 0 ] && [ "${CH_SHORT}" -eq 0 ]; } || _rc=1
# FAIL-CLOSED BACKSTOP over the verdict itself. A bucket can only be SEEN on stdout if
# it worded its failure through _fail/_fail_line; a bucket that raises its counter and
# writes nothing (or writes straight to stderr, as eight sites did before this commit)
# produces a FAILURES section that under-reports — and, when it is the ONLY failure, a
# section with nothing at all under the header. So: every counter that is non-zero must
# have contributed at least one matching headline, or we say so here, by name. This is
# the check that makes the next bypass loud instead of silent.
# Left of ':' is the counter; right of ':' is an ERE matching the headline shapes that
# bucket emits (_fail writes "FAIL [TAG] …"; some children word their own prefix).
_VERDICT_TAGS=(
    'CLI_FAIL:\[CLI\]'
    'MAKE_FAIL:\[MAKE\]'
    'MENU_FAIL:\[MENU\]|^MENU FAIL'
    'GUI_FAIL:\[GUI\]'
    'JOB_FAIL:\[JOB\]|^JOB FAIL|^JOBDRIFT FAIL'
    'THR_FAIL:\[THREAD\]|\[GUITHR\]|^MENUTHR FAIL|^FLEETTHR FAIL|^UNAFFTHR FAIL|^ROLESETTHR FAIL'
    'NEG_FAIL:\[NEG\]|^JOBNEG FAIL'
    'COV_FAIL:\[FLAGCOV\]|^FLAGCOV FAIL'
    'EGB_FAIL:\[EGB\]'
    'EPL_FAIL:\[EPL\]'
    'TAXO_FAIL:^TAXO FAIL'
    'CAT_FAIL:^CAT FAIL'
    'SLX_FAIL:\[SLX\]'
    'PCS_FAIL:\[PCS\]'
    'RAR_FAIL:\[RAR\]'
    'SBP_FAIL:\[SBP\]'
    'SFO_FAIL:\[SFO\]'
    'BCF_FAIL:\[BCF\]'
)
_verdict_backstop() {
    local spec counter tags n
    for spec in "${_VERDICT_TAGS[@]}"; do
        counter="${spec%%:*}"
        tags="${spec#*:}"
        n="${!counter:-0}"
        [ "${n}" -gt 0 ] || continue
        # grep -a: a NUL anywhere makes GNU grep skip the input and exit 1 (fails OPEN).
        # No -q: under an inherited pipefail a matching grep -q can still report failure.
        if ! printf '%s' "${FAIL_LINES}" | grep -aE -- "${tags}" >/dev/null; then
            FAIL_LINES="${FAIL_LINES}$(printf 'FAIL [%s] %d failure(s) counted with NO headline — this bucket did not route through _fail/_fail_line; look on stderr and fix the bucket' \
                "${counter%_FAIL}" "${n}")
"
        fi
    done
}
if [ "${_rc}" -ne 0 ]; then
    [ "${CH_SHORT}" -ne 0 ] && _fail_line "FAIL [channel] a channel did not pass every matrix row (see the INCOMPLETE lines above)"
    [ "${ROWS}" -le 0 ] && _fail_line "FAIL [matrix] no matrix rows were read"
    _verdict_backstop
    # The header is printed ONLY when something follows it. An empty FAILURES section
    # reads as "no specific failures" and is worse than no section at all.
    if [ -n "${FAIL_LINES}" ]; then
        echo "── FAILURES (also on stderr, where a 2>&1 capture buries them above the PASS wall) ──"
        printf '%s' "${FAIL_LINES}"
    else
        echo "── FAILURES: rc=1 but NO bucket worded a failure — the verdict backstop found nothing to attribute; this is itself a defect in this harness ──"
    fi
fi
if [ "${_rc}" -eq 0 ]; then
    printf 'RESULT: PASS — %d passed, %d failed (rc=0)\n' "${TOTAL_PASS}" "${TOTAL_FAIL}"
else
    printf 'RESULT: FAIL — %d passed, %d failed (rc=1)\n' "${TOTAL_PASS}" "${TOTAL_FAIL}"
fi
exit "${_rc}"
