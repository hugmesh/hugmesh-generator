#!/usr/bin/env bash
# _trust-ca-lib.sh — SOURCED helper: bake extra certificate authorities into an
# image's system trust store (issue #588). ONE implementation, sourced by the x86
# and rpi5 stage4 builders, so the two parsers cannot drift apart.
#
#   --trust-ca FILE        (repeatable) a PEM file of one or more CA certificates
#
# WHY. A Mesh desktop client (the Studio's cloud mode) used to get its certificate
# authorities from ONE place only: keys-provision's import of the KEYS stick's
# certs/ folder at first boot. The Studio's Secrets store step let an operator list
# base CA certificates, but no builder read them, so a client image never trusted a
# CA unless it was also copied onto the stick. Decided on #588: client builds show
# that step, and the builder bakes the chosen CAs into the image itself.
#
# WHAT A BAKE DOES. Each file is copied to
#
#   <sysroot>/usr/local/share/ca-certificates/hugmesh-trust-NN-<name>.crt  (0644)
#
# which is the directory update-ca-certificates reads local anchors from. That
# alone would only take effect the next time something runs update-ca-certificates
# (a ca-certificates upgrade, or keys-provision when the stick carries certs). So the
# certificates are ALSO appended to the sysroot's current bundle,
# /etc/ssl/certs/ca-certificates.crt, which is the file OpenSSL, curl and GnuTLS
# read by default: the image trusts them on its first boot, with or without a KEYS
# stick. A later update-ca-certificates rebuilds that bundle from scratch and picks
# the anchors up again from /usr/local/share/ca-certificates, so nothing doubles.
# Nothing here runs a program inside the sysroot, so a cross-arch (arm64) build
# bakes exactly the same files as a native one.
#
# The flag is accepted on every role. A CA is a trust anchor, not a mesh fact; the
# Studio emits it for client builds only (core/config.py _trust_ca_args).
#
# CONTRACT FOR CALLERS (all of it lives in the builder):
#   * define err() and info() — this file calls them; err() is followed by `exit 1`,
#     like the builders' own _validate_* helpers;
#   * call trust_ca_add "${2:-}" from the argument loop;
#   * after the loop, call trust_ca_check (every file is checked before any build
#     step, so a bad PEM fails at second 0 instead of an hour in);
#   * print trust_ca_plan_line inside the --print-plan block;
#   * call trust_ca_bake "${SYSROOT}" once the sysroot's /etc exists.
#
# tests/scripts/test-trust-ca-flag.sh executes all of it: the two builders' real
# argument loops through --print-plan, and the bake against a sandbox sysroot.

# Newline-separated file paths, in the order given. A string rather than an array:
# an empty array is "unbound" under `set -u` on older bash.
TRUST_CA_FILES=""

# The largest file accepted. A CA bundle is a few KiB to a few hundred; anything near
# this is the wrong file.
TRUST_CA_MAX_BYTES=1048576

# trust_ca_add VALUE — record one --trust-ca argument (checked later, in trust_ca_check,
# so the message can name the file even when --help or --print-plan follows).
trust_ca_add() {
    local f
    f="${1:-}"
    if [ -z "${f}" ]; then
        err "--trust-ca needs a value: the path of a PEM file of CA certificates"; exit 1
    fi
    case "${f}" in
        -*) err "--trust-ca needs a value: got the next option '${f}' instead of a file"; exit 1 ;;
    esac
    case "${f}" in
        *$'\n'*) err "--trust-ca path carries a newline"; exit 1 ;;
    esac
    if [ -n "${TRUST_CA_FILES}" ] && printf '%s\n' "${TRUST_CA_FILES}" | grep -qxF -- "${f}"; then
        err "--trust-ca ${f} was given twice"; exit 1
    fi
    TRUST_CA_FILES="${TRUST_CA_FILES:+${TRUST_CA_FILES}$'\n'}${f}"
}

# _trust_ca_file_error FILE — prints why FILE is not a usable CA file; prints nothing
# when it is.
_trust_ca_file_error() {
    local f begins ends size
    f="$1"
    if [ ! -e "${f}" ]; then echo "file not found"; return; fi
    if [ ! -f "${f}" ]; then echo "not a regular file"; return; fi
    if [ ! -r "${f}" ]; then echo "not readable"; return; fi
    size="$(wc -c < "${f}" 2>/dev/null | tr -d ' ')"
    if [ -z "${size}" ] || [ "${size}" -gt "${TRUST_CA_MAX_BYTES}" ]; then
        echo "larger than ${TRUST_CA_MAX_BYTES} bytes — not a CA certificate file"; return
    fi
    if grep -q -- 'PRIVATE KEY-----' "${f}"; then
        echo "it holds a PRIVATE KEY — give the CA's certificate only, never its key"; return
    fi
    begins="$(grep -c -- '^-----BEGIN CERTIFICATE-----' "${f}")"
    ends="$(grep -c -- '^-----END CERTIFICATE-----' "${f}")"
    if [ "${begins}" -eq 0 ]; then
        echo "no -----BEGIN CERTIFICATE----- block (a PEM certificate is expected)"; return
    fi
    if [ "${begins}" -ne "${ends}" ]; then
        echo "${begins} BEGIN CERTIFICATE lines but ${ends} END lines — the file is cut short"; return
    fi
    # A real X.509 parse where openssl is on the build host (it is in the builder
    # image). Without it the framing checks above are the whole check.
    if command -v openssl >/dev/null 2>&1 \
       && ! openssl x509 -noout -in "${f}" >/dev/null 2>&1; then
        echo "openssl cannot read the first certificate in it"; return
    fi
}

# trust_ca_check — refuse (err + exit 1) the first file that is not a usable CA file.
trust_ca_check() {
    local f why
    [ -n "${TRUST_CA_FILES}" ] || return 0
    while IFS= read -r f; do
        why="$(_trust_ca_file_error "${f}")"
        if [ -n "${why}" ]; then
            err "--trust-ca ${f}: ${why}"; exit 1
        fi
    done <<< "${TRUST_CA_FILES}"
}

# _trust_ca_names — the in-image file names, one per line, in flag order:
# hugmesh-trust-NN-<basename without extension, unsafe characters as _>.crt
_trust_ca_names() {
    local f n base
    n=0
    [ -n "${TRUST_CA_FILES}" ] || return 0
    while IFS= read -r f; do
        n=$((n + 1))
        base="$(basename -- "${f}")"
        base="${base%.*}"
        base="$(printf '%s' "${base}" | tr -c 'A-Za-z0-9._-' '_')"
        [ -n "${base}" ] || base="ca"
        printf 'hugmesh-trust-%02d-%s.crt\n' "${n}" "${base}"
    done <<< "${TRUST_CA_FILES}"
}

# trust_ca_plan_line — PLAN_TRUST_CA=<in-image names, comma separated>; prints nothing
# when no --trust-ca was given, so a plan without the flag keeps its old bytes.
trust_ca_plan_line() {
    [ -n "${TRUST_CA_FILES}" ] || return 0
    printf 'PLAN_TRUST_CA=%s\n' "$(_trust_ca_names | paste -sd, -)"
}

# trust_ca_bake SYSROOT — copy every --trust-ca file into SYSROOT's local anchors and
# append it to SYSROOT's current bundle. A no-op without the flag.
trust_ca_bake() {
    local root dir bundle f name
    root="$1"
    [ -n "${TRUST_CA_FILES}" ] || return 0
    dir="${root}/usr/local/share/ca-certificates"
    bundle="${root}/etc/ssl/certs/ca-certificates.crt"
    mkdir -p "${dir}"
    exec 3< <(_trust_ca_names)
    while IFS= read -r f; do
        IFS= read -r name <&3
        # Only the certificate blocks travel: a comment or a stray line in the source
        # file stays on the build host.
        sed -n '/^-----BEGIN CERTIFICATE-----/,/^-----END CERTIFICATE-----/p' "${f}" > "${dir}/${name}"
        chmod 0644 "${dir}/${name}"
        if [ -f "${bundle}" ]; then
            # The bundle must end in a newline before the next block starts.
            [ -z "$(tail -c1 "${bundle}")" ] || printf '\n' >> "${bundle}"
            cat "${dir}/${name}" >> "${bundle}"
        fi
        info "Trust store: baked ${name} (from ${f})"
    done <<< "${TRUST_CA_FILES}"
    exec 3<&-
    if [ ! -f "${bundle}" ]; then
        info "Trust store: ${bundle#"${root}"} is not in the sysroot yet; the baked CAs join it the first time update-ca-certificates runs"
    fi
}
