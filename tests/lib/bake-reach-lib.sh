#!/usr/bin/env bash
# bake-reach-lib.sh — SOURCED by bake guards: prove that a builder REACHES a bake call on a
# mesh node, using bash's own parser instead of a grep. The functions are the ones
# tests/node-storage/test-bake-coverage.sh defines inline (copied unchanged, so both guards
# read a builder the same way); tests/scripts/test-node-report-bake.sh sources them here.
#
# The caller sets, before calling anything:
#   WORK          a private scratch dir (pp_dump writes its wrapper there)
#   MESH_PROFILE  an associative array: each role toggle a builder may gate the bake on,
#                 with the value it takes on an image that joins the mesh. A gate on any
#                 other variable is UNRECOGNISED (gate_reached returns 2: fail closed).

# ── Structural helpers: let BASH parse the shell, never a regex ────────────────
# pp_dump <script> <out> — pretty-print a whole script through bash's own parser by
# defining it as a function body and dumping it with `declare -f`. Comments are gone
# (a commented-out call cannot masquerade as a call), string literals are canonical,
# and indentation is bash's, so nesting depth is the REAL nesting depth.
pp_dump() {
    local src="$1" out="$2" wrap="${WORK}/wrap.$$.sh"
    { printf '__pp_subject() {\n'; cat "${src}"; printf '\n}\n'; } > "${wrap}" || return 1
    bash -c 'source "$1" >/dev/null 2>&1; declare -f __pp_subject' _ "${wrap}" > "${out}" 2>/dev/null
    [ -s "${out}" ]
}

# pp_lineno <pp-file> <needle> — line number of the single line containing <needle>.
# Fails unless there is EXACTLY one.
pp_lineno() {
    local hits; hits="$(grep -n -- "$2" "$1" | cut -d: -f1)"
    [ "$(printf '%s\n' "${hits}" | grep -c .)" = "1" ] || return 1
    printf '%s' "${hits}"
}

# pp_gate_chain <pp-file> <lineno> — the chain of enclosing block headers, innermost
# first, one per line. Stops at the enclosing function definition, reported as
# `FUNCTION:<name>`; the outermost is always the __pp_subject wrapper = file top level.
#
# Three kinds of line are NOT structure and are skipped: blank lines (no indentation to
# read), HERE-DOCUMENT BODIES (bash reproduces them verbatim, so a column-0 line of YAML
# or python inside one would read as a top-level block header), and CONTINUATION LINES
# OF MULTI-LINE STRING LITERALS — `case "$v" in *'<newline>'*)` really does print its
# pattern across two lines, the second starting at column 0.
pp_gate_chain() {
    awk -v T="$2" '
        # quote state after scanning s, starting in state q (0 none, 1 \047, 2 ")
        function scanq(s, q,   i, c, n) {
            n = length(s)
            for (i = 1; i <= n; i++) {
                c = substr(s, i, 1)
                if (q == 0)      { if (c == "\\") i++; else if (c == "\047") q = 1; else if (c == "\"") q = 2 }
                else if (q == 1) { if (c == "\047") q = 0 }
                else             { if (c == "\\") i++; else if (c == "\"") q = 0 }
            }
            return q
        }
        {
            line[NR] = $0
            if (inhd) {
                hd[NR] = 1
                l = $0; gsub(/^[ \t]+|[ \t]+$/, "", l)
                if (l == term) inhd = 0
                next
            }
            if (q != 0) { hd[NR] = 1; q = scanq($0, q); next }
            if (match($0, /<<-?[ \t]*[\047"]?[A-Za-z_][A-Za-z0-9_]*[\047"]?/)) {
                s = substr($0, RSTART, RLENGTH)
                sub(/^<<-?[ \t]*/, "", s); gsub(/[\047"]/, "", s)
                term = s; inhd = 1
                next
            }
            q = scanq($0, 0)
        }
        END {
            cur = match(line[T], /[^ ]/) - 1
            for (i = T - 1; i >= 1; i--) {
                if (hd[i]) continue
                if (line[i] ~ /^[ \t]*$/) continue
                ind = match(line[i], /[^ ]/) - 1
                if (ind >= cur) continue
                l = line[i]; sub(/^ +/, "", l); sub(/ +$/, "", l)
                if (l == "{") {                       # a function body opener
                    d = line[i-1]; sub(/^ +/, "", d); sub(/ +$/, "", d)
                    sub(/^function +/, "", d); sub(/ *\(\).*$/, "", d)
                    print "FUNCTION:" d
                    exit
                }
                print l
                cur = ind
                if (cur <= 0) exit
            }
        }' "$1"
}

# gate_reached <header line> — is this enclosing header taken on a mesh node?
# ONLY a pure boolean role-variable test is accepted (`if ${V}; then`, `if ! ${V}; then`
# and &&/|| combinations of those). Anything else — an else/elif arm, a loop, a `case`,
# a file test, a command — is UNRECOGNISED and returns 2, which the caller treats as a
# failure. That is the fail-closed half: a novel gate turns this red until someone
# teaches MESH_PROFILE about it deliberately.
gate_reached() {
    local h="$1" cond v tok scan assigns="" k
    # The x86 builder's skippable region (build-x86-host-stage4.sh --from-step): a full
    # build always enters it; only a rerun from a late step skips it, and that rerun
    # keeps the sysroot the full run already baked (tests/scripts/test-x86-from-step.sh).
    [ "${h}" = 'if [ -z "${FROM_STEP}" ]; then' ] && return 0
    case "${h}" in
        "if "*"; then") cond="${h#if }"; cond="${cond%; then}" ;;
        *) return 2 ;;
    esac
    scan="${cond}"
    scan="${scan//\!/ }"; scan="${scan//&&/ }"; scan="${scan//||/ }"
    for tok in ${scan}; do
        case "${tok}" in
            '${'*'}') v="${tok#\$\{}"; v="${v%\}}" ;;
            *) return 2 ;;
        esac
        [ -n "${MESH_PROFILE[${v}]+set}" ] || return 2
    done
    for k in "${!MESH_PROFILE[@]}"; do assigns="${assigns}${k}=${MESH_PROFILE[$k]}; "; done
    ( set -u; eval "${assigns}"; eval "if ${cond}; then exit 0; else exit 1; fi" ) 2>/dev/null
}

