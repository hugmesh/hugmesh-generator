#!/usr/bin/env bash
# ── SELinux node-policy compile+install gate ─────────────────────────────────
# Guards the wiring that makes specs/selinux/*.te actually reach an image.
#
# THE FAILURE THIS EXISTS TO CATCH. For its whole life specs/selinux/ carried 9
# refpolicy modules that NOTHING compiled or installed — the source was reviewed,
# matrix-documented and completely inert, and no test noticed. The same is true of
# specs/etc/init.d/selinux-enforce-gate, which no builder shipped and whose
# check_modules() demanded two modules that were never built. A builder silently
# losing the install step again would be invisible in exactly the same way.
#
# Unlike a pure grep gate, this EXECUTES the real shared lib against a FAKE target
# sysroot and a FAKE refpolicy header tree, and EXECUTES the real enforce-gate
# service's start() against stubbed system tools (the same technique as
# tests/build-arm-payload-gates.sh), so it can prove BEHAVIOUR, not just presence:
# all-or-nothing installs, the label-only .fc trap, the conditional k8s exemplars,
# idempotence, and — the load-bearing one — that a default image ships the
# enforce-gate INERT so it still boots PERMISSIVE.
#
# ── THE FIXTURE SYSROOT IS THE SHAPE sec-policy/selinux-base REALLY PRODUCES ──
# An earlier revision of this gate built the fixture as
# <sysroot>/usr/share/selinux/devel/{Makefile,include/} — the FEDORA
# selinux-policy-devel convention, and a layout Gentoo never creates. It reported
# 80/0 while the real step returned rc=1 on every image, because the lib probed
# the same non-existent path. mk_sysroot() now reproduces what
# `emake DESTDIR=... install-headers` actually leaves behind:
#     usr/share/selinux/mcs/base.pp                       (emake install)
#     usr/share/selinux/mcs/include/Makefile              (support/Makefile.devel)
#     usr/share/selinux/mcs/include/build.conf
#     usr/share/selinux/mcs/include/support/*.spt
#     usr/share/selinux/devel/policy.xml                  (the ONLY devel/ file)
# refpolicy Makefile:191-193 + :601-615; selinux-base-2.20260616_p1.ebuild:134
# (install-headers) and :147-148 (the policy.xml insinto). C-gentoo asserts the
# fixture keeps that shape, so it cannot silently drift back.
#
# The fixture Makefile is not a bare stub: it reproduces support/Makefile.devel's
# VARIABLE CONTRACT verbatim (NAME defaulted from the build host's
# /etc/selinux/config, SHAREDIR/NAME composing HEADERDIR, `include
# $(HEADERDIR)/build.conf`) and $(error)s when the caller gets it wrong — which is
# what makes the NAME/SHAREDIR/HEADERDIR pins a real assertion rather than a
# comment.
#
# HONEST SCOPE — WHAT THIS GATE STILL DOES NOT PROVE. Section C-real runs the
# genuine m4 -> checkmodule -> semodule_package recipe with the host's own
# binaries, so a genuine .pp is produced by the genuine toolchain. It does NOT
# compile any hugmesh module against REAL refpolicy headers: that needs
# sec-policy/selinux-base merged into a real sysroot (a real protected build), and
# this repo deliberately vendors no refpolicy header tree. The real-source passes
# therefore drive the contract Makefile and prove enumeration/skip/install/
# manifest/pin logic against the REAL specs/selinux set.
#
# Pure static + fake-sysroot execution. No emerge, no chroot, no network, no root.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GEN="$(cd "${HERE}/../.." && pwd)"
LIB="${GEN}/scripts/_selinux-policy-lib.sh"
SVC="${GEN}/specs/etc/init.d/selinux-enforce-gate"
SRC="${GEN}/specs/selinux"
PROV="${GEN}/specs/etc/keys-provision/provision.sh"

P=0; F=0
ok()  { echo "  PASS $*"; P=$((P+1)); }
bad() { echo "  FAIL $*"; F=$((F+1)); }

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

BUILDERS=(build-frite-stage4.sh build-jetson-stage4.sh
          build-orangepi-zero2-stage4.sh build-orangepi-zero2w-stage4.sh
          build-orangepi-zero3-stage4.sh build-orangepi3-lts-stage4.sh
          build-orangepi4-lts-stage4.sh build-orangepi5-stage4.sh
          build-rpi5-stage4.sh build-x86-host-stage4.sh)
# The 7 modules that install on EVERY image (hugmesh_bootpath reaches foreign
# domains only inside optional_policy blocks, so it has no upstream dependency): they reference base-refpolicy types
# only, so nothing beyond selinux-base has to be merged for them to LOAD.
#
# hugmesh_tor USED TO BE LISTED HERE and that was wrong, proven by booting
# hugmesh-x86-amd64-pki-test-20260814T112817Z: it requires tor_t/tor_var_lib_t/
# tor_etc_t, which live in tor.pp (sec-policy/selinux-tor). With no tor.pp merged
# it compiled fine and then died on load with
#     Failed to resolve typeattributeset ... hugmesh_tor/cil:11
# It is a DEPENDENT module, not a mandatory one.
MANDATORY=(hugmesh_authkeys hugmesh_bootpath hugmesh_device_registry_sync hugmesh_domain_reconcile
           hugmesh_node_storage hugmesh_policy_sync hugmesh_vpn)
# Modules that need an upstream policy MODULE (a .pp in the store) — not merely
# an interface in the headers. selinux-base ships the WHOLE refpolicy include
# tree, so "the interface exists" is nearly always true and gates nothing; what
# decides loadability is whether the .pp defining those types was merged.
DEPENDENT=(hugmesh_tor localpath_provisioner otel_collector)
EXEMPLARS=(localpath_provisioner otel_collector)

echo "== SELinux node-policy compile+install gate =="

# ── A) the shared lib + its ten call sites ───────────────────────────────────
echo "-- A) shared lib and builder wiring --"
[ -f "${LIB}" ] && ok "scripts/_selinux-policy-lib.sh exists" || bad "shared lib MISSING"
bash -n "${LIB}" 2>/dev/null && ok "lib is valid bash" || bad "lib does not parse"
grep -qE '^slx_stage_node_policy\(\)' "${LIB}" \
    && ok "lib defines slx_stage_node_policy()" || bad "lib lost slx_stage_node_policy()"

for b in "${BUILDERS[@]}"; do
    f="${GEN}/${b}"
    if [ ! -f "${f}" ]; then
        bad "${b}: builder missing"; bad "${b}: (source)"; bad "${b}: (call)"; bad "${b}: (guard)"
        continue
    fi
    grep -qF 'source "${SCRIPT_DIR}/scripts/_selinux-policy-lib.sh"' "${f}" \
        && ok "${b}: sources the shared lib" \
        || bad "${b}: does NOT source scripts/_selinux-policy-lib.sh"

    n_call="$(grep -cE '^slx_stage_node_policy "' "${f}")"
    [ "${n_call}" -eq 1 ] \
        && ok "${b}: calls slx_stage_node_policy exactly once" \
        || bad "${b}: slx_stage_node_policy call sites = ${n_call} (want exactly 1)"

    # ORDER is the substance: the modules must land while the sysroot is complete
    # and BEFORE anything is packaged or imaged. `banner "Packaging stage4
    # tarball"` is the one late banner all ten share.
    call_ln="$(grep -nE '^slx_stage_node_policy "' "${f}" | head -1 | cut -d: -f1)"
    pack_ln="$(grep -nF 'banner "Packaging stage4 tarball"' "${f}" | head -1 | cut -d: -f1)"
    if [ -n "${call_ln}" ] && [ -n "${pack_ln}" ] && [ "${call_ln}" -lt "${pack_ln}" ]; then
        ok "${b}: call site (line ${call_ln}) precedes stage4 packaging (line ${pack_ln})"
    else
        bad "${b}: call site must precede 'Packaging stage4 tarball' (call=${call_ln:-none} pack=${pack_ln:-none})"
    fi

    # A bare call would let a policy-less image ship on a soft failure.
    if [ -n "${call_ln}" ] && sed -n "$((call_ln)),$((call_ln + 2))p" "${f}" | grep 'exit 1' >/dev/null; then
        ok "${b}: call site is guarded (exit 1 on failure)"
    else
        bad "${b}: call site is NOT guarded with exit 1"
    fi
done

# ── B) the policy source set ─────────────────────────────────────────────────
echo "-- B) specs/selinux source set --"
n_te="$(find "${SRC}" -maxdepth 1 -name '*.te' | wc -l)"
n_fc="$(find "${SRC}" -maxdepth 1 -name '*.fc' | wc -l)"
[ "${n_te}" -ge 9 ] && ok "specs/selinux carries ${n_te} .te modules (>=9)" \
                    || bad "specs/selinux has only ${n_te} .te modules"
# Every module is classified: MANDATORY (7) + DEPENDENT (3) = 10 = the .te count, so a
# new .te cannot ship without this suite saying whether it installs on every image.
[ "${n_te}" -eq $(( ${#MANDATORY[@]} + ${#DEPENDENT[@]} )) ] \
    && ok "every .te is classified MANDATORY or DEPENDENT (${#MANDATORY[@]} + ${#DEPENDENT[@]} = ${n_te})" \
    || bad "${n_te} .te modules but MANDATORY (${#MANDATORY[@]}) + DEPENDENT (${#DEPENDENT[@]}) = $(( ${#MANDATORY[@]} + ${#DEPENDENT[@]} )) — classify the new module"
orphan=""
for fc in "${SRC}"/*.fc; do
    [ -e "${fc}" ] || continue
    nm="$(basename "${fc}" .fc)"
    [ -f "${SRC}/${nm}.te" ] || orphan="${orphan} ${nm}.fc"
done
[ -z "${orphan}" ] && ok "every .fc has a sibling .te (${n_fc} pairs — no label-only module can be silently dropped)" \
                   || bad "label-only .fc with no .te:${orphan}"
# NON-VACUITY: the two that WERE label-only must be gone, and their context lines
# must be present in the sibling they were folded into.
for gone in hugmesh_breakglass hugmesh_oidc_token; do
    [ -e "${SRC}/${gone}.fc" ] && bad "${gone}.fc still exists as a label-only file" \
                               || ok "${gone}.fc folded away (no standalone label-only file)"
done
# Both folded-in labels are asserted on the CONTEXT LINE, never on prose. The
# earlier oidc assertion was `grep -qF '/run/user/%{uid}/hugmesh'`, and that exact
# literal also appears in the explanatory comment above the rule — so deleting the
# real context line left the suite green. Both patterns below now require the
# line-leading path AND the gen_context() that makes it a label.
grep -qE '^/etc/ssh/break-glass\\\.keys[[:space:]].*gen_context\(' "${SRC}/hugmesh_authkeys.fc" \
    && ok "break-glass CONTEXT LINE survives the fold into hugmesh_authkeys.fc" \
    || bad "break-glass context line LOST in the fold (a comment mentioning it is not a label)"
grep -qE '^/run/user/[^[:space:]]+/hugmesh\(/\.\*\)\?[[:space:]].*gen_context\(' "${SRC}/hugmesh_authkeys.fc" \
    && ok "oidc-token CONTEXT LINE survives the fold into hugmesh_authkeys.fc" \
    || bad "oidc-token context line LOST in the fold (a comment mentioning it is not a label)"
# ...and the oidc path must be a regex that can match a REAL /run/user/<uid> path.
# `%{uid}` is not a libselinux substitution (refpolicy uses %{USERID}, and only in
# the genhomedircon template); as a plain file_contexts regex it can only ever
# match the literal directory "%{uid}", i.e. nothing. Prove liveness, not spelling.
oidc_pat="$(grep -E '^/run/user/.*hugmesh.*gen_context\(' "${SRC}/hugmesh_authkeys.fc" | head -1 | awk '{print $1}')"
if [ -n "${oidc_pat}" ] && printf '%s\n' '/run/user/1000/hugmesh/oidc-token' | grep -E "^${oidc_pat}$" >/dev/null; then
    ok "the oidc file-context regex actually matches /run/user/1000/hugmesh/oidc-token"
else
    bad "the oidc file-context regex [${oidc_pat:-<none>}] matches NO real /run/user/<uid> path"
fi
for m in "${EXEMPLARS[@]}"; do
    [ -f "${SRC}/${m}.te" ] && ok "k8s exemplar ${m}.te present (the enforce-gate names it)" \
                            || bad "k8s exemplar ${m}.te MISSING — the enforce-gate could never pass"
done

# ── B-bootpath) hugmesh_bootpath.te: the shape the #852 refute left unpinned ──
# Two mutants survived that refute: dropping the optional_policy wrapper around the
# snort rules (the module would then FAIL TO LOAD on every image without snort
# policy, and nothing here went red), and granting NetworkManager_t sys_admin
# (most of root, to a network daemon, for a capability it was measured not to
# need). Both are structural facts about the .te and are pinned by parsing it.
echo "-- B-bootpath) hugmesh_bootpath.te: foreign types only inside optional_policy; nothing granted to NetworkManager --"
BP="${SRC}/hugmesh_bootpath.te"
# bp_exposed_types <te>: every <name>_t token that appears OUTSIDE every
# optional_policy(` ... ') block and outside the top-level require { } block.
# Nesting is tracked for every "(`"-opener (gen_require inside optional_policy
# closes with the same ') line), so only the optional_policy opener sets the
# "sheltered" level and only ITS closer clears it.
cat > "${TMP}/bp-exposed.awk" <<'AWK'
/optional_policy\(`[[:space:]]*$/ { d++; if (!opt) opt = d; next }
/\(`[[:space:]]*$/                { d++; next }
/^[[:space:]]*'\)[[:space:]]*$/   { if (opt == d) opt = 0; if (d > 0) d--; next }
/^require[[:space:]]*\{/          { r = 1; next }
r && /^\}/                        { r = 0; next }
!opt && !r                        { print }
AWK
bp_exposed_types() { sed -e 's/#.*//' "$1" | awk -f "${TMP}/bp-exposed.awk" | grep -oE '\b[A-Za-z][A-Za-z0-9_]*_t\b' | sort -u; }
# bp_own_types <te>: types this module declares, plus the top-level require{} set.
bp_own_types() {
    sed -e 's/#.*//' "$1" | awk '/^type [A-Za-z0-9_]+_t;/ { sub(/;/, "", $2); print $2 }'
    sed -e 's/#.*//' "$1" | awk '/^require[[:space:]]*\{/ { r = 1; next } r && /^\}/ { r = 0 } r && /^[[:space:]]*type / { gsub(/[;,]/, ""); for (i = 2; i <= NF; i++) print $i }'
}
if [ ! -f "${BP}" ]; then
    bad "hugmesh_bootpath.te missing"
else
    # NEGATIVE CONTROL for the parser: a synthetic module with one unwrapped foreign
    # domain and one wrapped must report exactly the unwrapped one.
    cat > "${TMP}/bp-mut.te" <<'TE'
policy_module(x, 1.0.0)
require {
	type initrc_t;
}
type x_runtime_t;
gen_require(`
	type snort_t;
')
allow snort_t self:packet_socket map;
manage_dirs_pattern(initrc_t, x_runtime_t, x_runtime_t)
optional_policy(`
	gen_require(`
		type kubelet_t, var_log_t;
	')
	allow kubelet_t var_log_t:file append_file_perms;
')
TE
    ctl="$(bp_exposed_types "${TMP}/bp-mut.te" | tr '\n' ' ')"
    case "${ctl}" in
        *snort_t*) case "${ctl}" in *kubelet_t*|*var_log_t*) bad "parser control: a WRAPPED type was reported as exposed (${ctl})" ;; *) ok "parser control: an unwrapped snort_t is reported, wrapped kubelet_t/var_log_t are not" ;; esac ;;
        *) bad "parser control: the unwrapped snort_t was NOT reported (${ctl:-nothing}) — the wrapper check below would be vacuous" ;;
    esac
    own="$(bp_own_types "${BP}")"
    exposed=""
    for t in $(bp_exposed_types "${BP}"); do printf '%s\n' "${own}" | grep -x "${t}" >/dev/null || exposed="${exposed} ${t}"; done
    [ -z "${exposed}" ] \
        && ok "every foreign type in hugmesh_bootpath.te sits inside an optional_policy block (own types: $(printf '%s' "${own}" | tr '\n' ' '))" \
        || bad "hugmesh_bootpath.te references foreign types OUTSIDE optional_policy — the module would fail to load on an image without that policy:${exposed}"
    n_opt="$(grep -c '^optional_policy(`$' "${BP}")"
    [ "${n_opt}" -ge 10 ] && ok "hugmesh_bootpath.te carries ${n_opt} optional_policy blocks (>= 10: cron, snort, kubelet, dockerd, tmpfiles, hwclock, entropyd, NetworkManager, udev, desktop login)" \
                         || bad "hugmesh_bootpath.te has only ${n_opt} optional_policy blocks"
    # NetworkManager: measured 8 x sys_admin + 8 x perfmon on the enforcing boot, every
    # one a perfmon_capable() fallback inside bpf(BPF_PROG_LOAD) that SUCCEEDED
    # (SYSCALL success=yes) because the policy already grants capability2 bpf.
    # Nothing is granted; both are dontaudited; an allow of either is a defect.
    sed -e 's/#.*//' "${BP}" | grep -E '^[[:space:]]*allow[[:space:]]+NetworkManager_t' >/dev/null \
        && bad "hugmesh_bootpath.te GRANTS something to NetworkManager_t (measured: nothing it does needs a grant)" \
        || ok "no allow rule names NetworkManager_t"
    # Scoped to the boot-path module: hugmesh_node_storage_t legitimately holds
    # sys_admin (it mounts). A boot-path grant of sys_admin to any foreign domain
    # is the mutant the #852 refute left green.
    sed -e 's/#.*//' "${BP}" | grep -E '^[[:space:]]*allow[[:space:]].*\bsys_admin\b' >/dev/null \
        && bad "hugmesh_bootpath.te allows sys_admin: $(sed -e 's/#.*//' "${BP}" | grep -nE '^[[:space:]]*allow[[:space:]].*\bsys_admin\b' | head -2)" \
        || ok "hugmesh_bootpath.te allows sys_admin to nobody"
    sed -e 's/#.*//' "${SRC}"/*.te | grep -E '^[[:space:]]*allow[[:space:]].*\bperfmon\b' >/dev/null \
        && bad "a specs/selinux module allows perfmon (kernel memory through tracing BPF)" \
        || ok "no module in specs/selinux allows perfmon"
    grep -E '^[[:space:]]*dontaudit[[:space:]]+NetworkManager_t[[:space:]]+self:capability[[:space:]]+sys_admin;' "${BP}" >/dev/null \
        && ok "NetworkManager_t sys_admin is dontaudited (silenced, not granted)" || bad "NetworkManager_t sys_admin dontaudit missing"
    grep -E '^[[:space:]]*dontaudit[[:space:]]+NetworkManager_t[[:space:]]+self:capability2[[:space:]]+perfmon;' "${BP}" >/dev/null \
        && ok "NetworkManager_t perfmon is dontaudited (silenced, not granted)" || bad "NetworkManager_t perfmon dontaudit missing"
    grep -E '^[[:space:]]*fs_getattr_nsfs_files\(udev_t\)' "${BP}" >/dev/null && grep -E '^[[:space:]]*fs_getattr_iso9660_files\(udev_t\)' "${BP}" >/dev/null \
        && ok "udev_t gets getattr on nsfs_t and iso9660_t files through the refpolicy interfaces (one class, one perm, one type each)" \
        || bad "udev_t nsfs/iso9660 getattr interfaces missing from hugmesh_bootpath.te"
    sed -e 's/#.*//' "${BP}" | grep -E '^[[:space:]]*allow[[:space:]]+udev_t' >/dev/null \
        && bad "hugmesh_bootpath.te carries a raw allow for udev_t (use the narrow interface)" || ok "udev_t has no raw allow rule in hugmesh_bootpath.te"
    # Desktop login under enforcing (block 10). Every image login maps to unconfined_u
    # (Gentoo USE=unconfined seusers), and refpolicy only lets xdm_t enter an X session
    # in unpriv_userdomain unless xdm_sysadm_login is on; unconfined_t is not in that
    # attribute. Without this grant LightDM authenticates and the session dies at
    # pam_selinux (no reachable context): the 2026-12 live ISO on a PC, enforcing entry.
    sed -e 's/#.*//' "${BP}" | grep -E '^[[:space:]]*xserver_xsession_spec_domtrans\(xdm_t, unconfined_t\)' >/dev/null \
        && ok "xdm_t may enter unconfined_t through an X session (LightDM login under enforcing)" \
        || bad "hugmesh_bootpath.te lacks xserver_xsession_spec_domtrans(xdm_t, unconfined_t): a LightDM login fails under enforcing (pam_selinux finds no reachable context)"
    # Narrow, not the tunable: xdm_sysadm_login (or the all-users interface) would also
    # open the X login to sysadm_t and staff_t.
    if grep -rnE 'xdm_sysadm_login|userdom_xsession_spec_domtrans_all_users' "${SRC}" "${GEN}"/build-*-stage4.sh "${GEN}"/scripts/_selinux-*.sh 2>/dev/null | grep -vE ':[[:space:]]*#' >/dev/null; then
        bad "the X login is opened to every user domain (xdm_sysadm_login / all-users interface): $(grep -rnE 'xdm_sysadm_login|userdom_xsession_spec_domtrans_all_users' "${SRC}" "${GEN}"/build-*-stage4.sh "${GEN}"/scripts/_selinux-*.sh 2>/dev/null | grep -vE ':[[:space:]]*#' | head -2)"
    else
        ok "the X login grant names unconfined_t only (no xdm_sysadm_login, no all-users interface)"
    fi
fi

# ── fixtures ─────────────────────────────────────────────────────────────────
# mk_headers <headerdir> <stub|real> <with-container|no-container>
# Writes a refpolicy HEADER tree in the layout `make install-headers` produces:
# Makefile (= support/Makefile.devel) + build.conf + support/*.spt + <layer>/*.if,
# all INSIDE the header dir.
#
# The Makefile reproduces support/Makefile.devel's variable contract verbatim, so
# a caller that gets NAME/SHAREDIR/HEADERDIR wrong FAILS here instead of silently
# resolving against the build host:
#   NAME ?= $(strip $(shell $(AWK) -F= '/^SELINUXTYPE/{print $2}' /etc/selinux/config))
#   SHAREDIR ?= /usr/share/selinux
#   HEADERDIR ?= $(SHAREDIR)/$(NAME)/include
#   include $(HEADERDIR)/build.conf
mk_headers() {
    local h="$1" flavour="$2" container="$3"
    mkdir -p "${h}/support" "${h}/services"
    cat > "${h}/support/loadable_module.spt" <<'SPT'
define(`policy_module',`
	module $1 $2;
')
define(`gen_context',`$1')
SPT
    # What refpolicy's install-headers writes (Makefile:601-614).
    cat > "${h}/build.conf" <<'BC'
TYPE ?= mcs
NAME ?= mcs
DISTRO ?= gentoo
MONOLITHIC ?= n
DIRECT_INITRC ?= n
SYSTEMD ?= y
CUSTOM_BUILDOPT ?=
override UBAC := n
override MLS_SENS := 16
override MLS_CATS := 1024
override MCS_CATS := 1024
BC
    if [ "${container}" = "with-container" ]; then
        cat > "${h}/services/container.if" <<'IF'
## <summary>fixture container policy header</summary>
interface(`container_domain_template',`
	gen_require(`type container_t;')
')
IF
    fi
    # The variable contract — identical in both flavours.
    cat > "${h}/Makefile" <<'MK'
# Mirrors refpolicy support/Makefile.devel's variable contract.
AWK ?= awk
NAME ?= $(strip $(shell $(AWK) -F= '/^SELINUXTYPE/{ print $$2 }' /etc/selinux/config 2>/dev/null))
SHAREDIR ?= /usr/share/selinux
HEADERDIR ?= $(SHAREDIR)/$(NAME)/include
ifeq "$(strip $(NAME))" ""
$(error Makefile.devel contract: NAME is empty — the caller passed no NAME and this build host has no /etc/selinux/config to derive it from)
endif
ifneq "$(abspath $(SHAREDIR)/$(NAME)/include)" "$(abspath $(HEADERDIR))"
$(error Makefile.devel contract: $$(SHAREDIR)/$$(NAME)/include = "$(SHAREDIR)/$(NAME)/include" does not resolve to HEADERDIR = "$(HEADERDIR)")
endif
include $(HEADERDIR)/build.conf
PREFIX := /usr
BINDIR := $(PREFIX)/bin
SBINDIR := $(PREFIX)/sbin
$(shell printf 'BINDIR=%s\nSBINDIR=%s\nHEADERDIR=%s\nNAME=%s\nSHAREDIR=%s\nTYPE=%s\n' '$(BINDIR)' '$(SBINDIR)' '$(HEADERDIR)' '$(NAME)' '$(SHAREDIR)' '$(TYPE)' > $(HEADERDIR)/compile.vars)
MK
    if [ "${flavour}" = "stub" ]; then
        cat >> "${h}/Makefile" <<'MK'
%.pp:
	@printf 'fake-pp %s\n' "$*" > $@
MK
    else
        cat >> "${h}/Makefile" <<'MK'
%.pp: %.te
	m4 $(HEADERDIR)/support/loadable_module.spt $*.te > $*.tmp
	$(BINDIR)/checkmodule -M -m $*.tmp -o $*.mod
	$(BINDIR)/semodule_package -o $@ -m $*.mod -f $*.fc
MK
    fi
}

# mk_sysroot <dir> <stub|real> <with-container|no-container>
# THE GENTOO LAYOUT — what sec-policy/selinux-base really leaves in a sysroot.
mk_sysroot() {
    local s="$1"
    mkdir -p "${s}/usr/share/selinux/mcs" "${s}/usr/share/selinux/devel" \
             "${s}/etc/init.d" "${s}/etc/conf.d" "${s}/etc/runlevels/default"
    : > "${s}/usr/share/selinux/mcs/base.pp"                 # emake install
    printf '<policy/>\n' > "${s}/usr/share/selinux/devel/policy.xml"  # the ONLY devel/ file
    mk_headers "${s}/usr/share/selinux/mcs/include" "$2" "$3"
    # The DEPENDENT modules load only when the upstream .pp is in the STORE.
    # Headers alone are not enough and never were — that is the bug this suite
    # now pins. A "with-container" image is one that merged the container AND
    # kubernetes AND tor policy modules.
    if [ "$3" = "with-container" ]; then
        : > "${s}/usr/share/selinux/mcs/container.pp"
        : > "${s}/usr/share/selinux/mcs/kubernetes.pp"
        : > "${s}/usr/share/selinux/mcs/tor.pp"
    fi
    ship_entrypoints "${s}"
}

# The hugmesh entrypoints, read from the REAL .fc: every literal /usr/sbin path
# typed hugmesh_*_exec_t. A mesh-role builder copies each into
# ${SYSROOT}/usr/sbin (`cp "${SHARED_SPECS}/usr/sbin/<x>" "${SYSROOT}/usr/sbin/<x>"`),
# so mk_sysroot ships them all; the lib skips a module whose entrypoints the
# sysroot lacks (C-role). Here /usr/sbin is a REAL directory (no usrmerge), so a
# lib that looked only at the /usr/bin spelling would skip every module.
mapfile -t ENTRYPOINTS < <(awk '$1 ~ /^\/usr\/sbin\/[A-Za-z0-9._-]+$/ && $2 == "--" &&
    $3 ~ /object_r:hugmesh_[a-z0-9_]+_exec_t,/ { print $1 }' "${SRC}"/*.fc | sort -u)
ship_entrypoints() {  # ship_entrypoints <sysroot> [<path>...]  (default: all of them)
    local s="$1" e; shift
    [ "$#" -gt 0 ] || set -- "${ENTRYPOINTS[@]}"
    mkdir -p "${s}/usr/sbin"
    for e in "$@"; do printf '#!/bin/sh\n' > "${s}${e}"; chmod +x "${s}${e}"; done
}

# mk_sysroot_fedora — the second-choice layout the lib still accepts, so a
# Fedora-ish build host (selinux-policy-devel: devel/Makefile + devel/include/)
# keeps working. NOTE: no <type>/include here, so the Gentoo probe must miss.
mk_sysroot_fedora() {
    local s="$1"
    mkdir -p "${s}/usr/share/selinux/mcs" "${s}/etc/init.d" "${s}/etc/conf.d" "${s}/etc/runlevels/default"
    : > "${s}/usr/share/selinux/mcs/base.pp"
    mk_headers "${s}/usr/share/selinux/devel/include" "$2" "$3"
    mv "${s}/usr/share/selinux/devel/include/Makefile" "${s}/usr/share/selinux/devel/Makefile"
    ship_entrypoints "${s}"
}

# A fake ${SHARED_SPECS}: real specs/selinux, plus the real enforce-gate.
mk_specs() {  # mk_specs <dir> [<selinux-src-dir>]
    local sp="$1" from="${2:-${SRC}}"
    mkdir -p "${sp}/selinux" "${sp}/etc/init.d"
    cp "${from}"/*.te "${from}"/*.fc "${sp}/selinux/" 2>/dev/null
    cp "${SVC}" "${sp}/etc/init.d/selinux-enforce-gate"
    cp "${SRC}/enforce-gate.image-types" "${sp}/selinux/" 2>/dev/null
}

run_lib() {  # run_lib <sysroot> <shared_specs> -> rc, output on stdout
    # `set -u` but NOT `set -e`: a builder calls the lib as
    # `slx_stage_node_policy ... || { err ...; exit 1; }`, and bash disables
    # errexit for the whole body of a function invoked in a `||` context — so
    # this is the accurate emulation of the real call site.
    ( set -u
      # shellcheck disable=SC1090
      source "${LIB}"
      slx_stage_node_policy "$1" "$2" ) 2>&1
}

# Count OUR modules only. base.pp is the distro's, and container/kubernetes/tor
# .pp are the upstream DEPENDENCIES a with-container fixture ships so the
# DEPENDENT modules can load — counting those would make "installed" mean
# "files in the store", which is not what any assertion here is about.
n_mods() { find "$1/usr/share/selinux/mcs" -maxdepth 1 -name '*.pp' \
             ! -name base.pp ! -name container.pp ! -name kubernetes.pp ! -name tor.pp | wc -l; }

# ── C) execution against a fake sysroot ──────────────────────────────────────
echo "-- C) real lib against a fake sysroot --"

# C1/C2: real 9-module source, NO container headers -> 7 installed, 2 skipped.
S="${TMP}/c1/sysroot"; SP="${TMP}/c1/specs"; mk_sysroot "${S}" stub no-container; mk_specs "${SP}"
out="$(run_lib "${S}" "${SP}")"; rc=$?
if [ "${rc}" -eq 0 ]; then ok "no-container image: lib succeeds (rc=0)"; else bad "no-container image: rc=${rc}"$'\n'"${out}"; fi
missing=""
for m in "${MANDATORY[@]}"; do [ -f "${S}/usr/share/selinux/mcs/${m}.pp" ] || missing="${missing} ${m}"; done
[ -z "${missing}" ] && ok "all ${#MANDATORY[@]} mandatory .pp installed into the policy store" \
                    || bad "mandatory .pp missing from the store:${missing}"
extra=""
for m in "${EXEMPLARS[@]}"; do [ -f "${S}/usr/share/selinux/mcs/${m}.pp" ] && extra="${extra} ${m}"; done
[ -z "${extra}" ] && ok "k8s exemplars correctly NOT built without container headers:${extra:-  none}" \
                  || bad "exemplar built without its headers:${extra}"
MAN="${S}/usr/share/hugmesh/selinux-modules.list"
if [ -f "${MAN}" ]; then
    got="$(grep -vE '^#|^$' "${MAN}" | sort | tr '\n' ' ')"
    want="$(printf '%s\n' "${MANDATORY[@]}" | sort | tr '\n' ' ')"
    [ "${got}" = "${want}" ] && ok "manifest lists exactly the installed set" \
                             || bad "manifest drift: got [${got}] want [${want}]"
    grep -q '^# skipped: localpath_provisioner' "${MAN}" \
        && ok "manifest records the skipped exemplar WITH a reason (never a silent drop)" \
        || bad "manifest does not record the skipped exemplar"
else
    bad "manifest ${MAN} not written"; bad "manifest skip-reason (no manifest)"
fi
# The build-time awareness marker: written next to the manifest whenever the
# sysroot carries a base.pp (this fixture does), so provision_selinux() can
# tell "built selinux-aware" from "never had SELinux" and hold the former to
# its policy-loaded postcondition.
[ -f "${S}/usr/share/hugmesh/selinux-built" ] \
    && ok "selinux-built marker written next to the manifest (base.pp present)" \
    || bad "selinux-built marker NOT written — provision_selinux() cannot detect a selinux-aware image"

# ── C-gentoo) THE REGRESSION FOR THE FEDORA-PATH BUG ─────────────────────────
# The fixture above must BE the Gentoo shape, and the lib must resolve to the
# per-type include dir. If mk_sysroot ever drifts back to a hand-made
# usr/share/selinux/devel/{Makefile,include}, these two fail.
echo "-- C-gentoo) the sec-policy/selinux-base sysroot shape --"
devel_files="$(cd "${S}/usr/share/selinux/devel" && ls -A | tr '\n' ' ')"
[ "${devel_files}" = "policy.xml " ] \
    && ok "fixture devel/ holds ONLY policy.xml, exactly like selinux-base's insinto" \
    || bad "fixture devel/ is not the selinux-base shape: [${devel_files}]"
printf '%s' "${out}" | grep -F "refpolicy headers: ${S}/usr/share/selinux/mcs/include" >/dev/null \
    && ok "lib compiled against <sysroot>/usr/share/selinux/mcs/include (the install-headers path)" \
    || bad "lib did not use the per-type include dir"$'\n'"${out}"
# And the pins the contract Makefile records — NAME/SHAREDIR must compose to it.
cv="${S}/usr/share/selinux/mcs/include/compile.vars"
if [ -f "${cv}" ]; then
    grep -q '^NAME=mcs$' "${cv}" && ok "make was passed NAME=mcs (never derived from the build host's /etc/selinux/config)" \
                                 || bad "NAME not passed: [$(tr '\n' ' ' < "${cv}")]"
    grep -q "^SHAREDIR=${S}/usr/share/selinux$" "${cv}" \
        && ok "make was passed SHAREDIR=<sysroot>/usr/share/selinux" \
        || bad "SHAREDIR wrong: [$(tr '\n' ' ' < "${cv}")]"
else
    bad "contract Makefile never ran (no compile.vars)"; bad "(SHAREDIR check skipped)"
fi

# C-fedora: the second-choice layout still works.
S2="${TMP}/cfed/sysroot"; SP2="${TMP}/cfed/specs"; mk_sysroot_fedora "${S2}" stub no-container; mk_specs "${SP2}"
out2="$(run_lib "${S2}" "${SP2}")"; rc2=$?
{ [ "${rc2}" -eq 0 ] && [ "$(n_mods "${S2}")" -eq "${#MANDATORY[@]}" ]; } \
    && ok "Fedora devel/ layout (devel/Makefile + devel/include) still compiles all ${#MANDATORY[@]}" \
    || bad "Fedora layout regressed: rc=${rc2} installed=$(n_mods "${S2}")"$'\n'"${out2}"

# C3: with container headers -> every module: MANDATORY + DEPENDENT (7 + 3 = 10).
S="${TMP}/c3/sysroot"; SP="${TMP}/c3/specs"; mk_sysroot "${S}" stub with-container; mk_specs "${SP}"
out="$(run_lib "${S}" "${SP}")"; rc=$?
n_pp="$(n_mods "${S}")"
{ [ "${rc}" -eq 0 ] && [ "${n_pp}" -eq $(( ${#MANDATORY[@]} + ${#DEPENDENT[@]} )) ]; } \
    && ok "container-capable image: all $(( ${#MANDATORY[@]} + ${#DEPENDENT[@]} )) modules installed (incl. both k8s exemplars)" \
    || bad "container-capable image: rc=${rc} installed=${n_pp} (want rc=0, $(( ${#MANDATORY[@]} + ${#DEPENDENT[@]} )))"$'\n'"${out}"

# C3b: THE REGRESSION THIS MODEL EXISTS FOR — headers PRESENT, .pp ABSENT.
# The old gate asked "is the container_domain_template interface in the headers?"
# sec-policy/selinux-base installs the WHOLE refpolicy include tree, so that is
# true on images that merged no container/kubernetes/tor MODULE at all. Those
# modules therefore compiled, got written into the manifest, and then failed to
# load on the real node:
#     Failed to resolve typeattributeset ... localpath_provisioner/cil:20
# because kubernetes_container() expands to the attribute kubernetes_container_domain
# which only kubernetes.pp defines. check_modules() demands every manifest module,
# so the enforce-gate could never flip. Measured on
# hugmesh-x86-amd64-pki-test-20260814T112817Z (issue #45).
#
# This fixture is the exact shape: full headers, NO dependency .pp.
S="${TMP}/c3b/sysroot"; SP="${TMP}/c3b/specs"; mk_sysroot "${S}" stub with-container; mk_specs "${SP}"
rm -f "${S}/usr/share/selinux/mcs/container.pp" \
      "${S}/usr/share/selinux/mcs/kubernetes.pp" \
      "${S}/usr/share/selinux/mcs/tor.pp"
out="$(run_lib "${S}" "${SP}")"; rc=$?
[ "${rc}" -eq 0 ] && ok "C3b headers-without-modules: the step still succeeds" \
                  || bad "C3b: rc=${rc}"$'\n'"${out}"
built_dep=""
for m in "${DEPENDENT[@]}"; do [ -f "${S}/usr/share/selinux/mcs/${m}.pp" ] && built_dep="${built_dep} ${m}"; done
[ -z "${built_dep}" ] \
    && ok "C3b a module whose upstream .pp is ABSENT is skipped even though its headers are present" \
    || bad "C3b built module(s) that cannot load:${built_dep} — the header gate is back"
MAN3B="${S}/usr/share/hugmesh/selinux-modules.list"
named=""
for m in "${DEPENDENT[@]}"; do grep -qx "${m}" "${MAN3B}" 2>/dev/null && named="${named} ${m}"; done
[ -z "${named}" ] \
    && ok "C3b the manifest never names an unloadable module (so check_modules() can pass)" \
    || bad "C3b manifest names unloadable module(s):${named} — the enforce-gate could never flip"
printf '%s' "${out}" | grep 'sec-policy/selinux-kubernetes' >/dev/null \
    && ok "C3b the skip message names the package that would fix it" \
    || bad "C3b skip message does not name sec-policy/selinux-kubernetes"$'\n'"${out}"

# ── C-role) A ROLE THAT SHIPS NO HUGMESH ENTRYPOINT (standalone-unaffiliated) ──
# THE DEFECT (Studio session 20261110-073450-306003): a standalone-unaffiliated
# x86 build refused to pack after ~13.5 h of building:
#     probe table: the manifest lists hugmesh modules but no hugmesh entrypoint is labellable
#     probe table ...: 9 probe(s), 0 hugmesh entrypoint(s)
#     SELinux build-time labelling failed ... refusing to pack an unlabelled image
# --unaffiliated skips the whole mesh-platform bake, so the image carries none of
# the hugmesh entrypoints, yet slx_stage_node_policy put every hugmesh_* module in
# the manifest and the store, so file_contexts labelled entrypoints nobody shipped.
# This section runs the REAL stage step on that sysroot shape, writes the store's
# file_contexts from the manifest the step wrote (what `semodule -i` of exactly
# those modules yields), then runs the REAL slx_write_probe_table with chroot,
# readlink and matchpathcon stubbed. Against the pre-fix lib the unaffiliated case
# fails with the build's own words.
echo "-- C-role) a role that ships no hugmesh entrypoint (standalone-unaffiliated) --"
# declares_ep <module>: its real .fc types a /usr/(s)bin path hugmesh_*_exec_t.
declares_ep() { awk '$1 ~ /^\/usr\/s?bin\// && $2 == "--" && $3 ~ /object_r:hugmesh_[a-z0-9_]+_exec_t,/ { f = 1 } END { exit !f }' "${SRC}/$1.fc"; }
man_mods() { grep -vE '^#|^$' "$1/usr/share/hugmesh/selinux-modules.list" 2>/dev/null | sort | tr '\n' ' '; }
# usrmerge <sysroot>: /usr/sbin -> bin, as on every x86 and Frite image.
usrmerge() {
    local s="$1"; mkdir -p "${s}/usr/bin"
    if [ -d "${s}/usr/sbin" ] && [ ! -L "${s}/usr/sbin" ]; then cp -a "${s}/usr/sbin/." "${s}/usr/bin/"; rm -rf "${s}/usr/sbin"; fi
    ln -sfn bin "${s}/usr/sbin"
}
# fc_store <sysroot> [nohugmesh]: the compiled file_contexts of a store holding the
# manifest's modules: the lib's own core-probe rules, then every manifest module's
# real .fc lines with gen_context(u:r:t,s0) written out as u:r:t:s0. 'nohugmesh'
# is a store install that never reached file_contexts (core rules only).
fc_store() {
    local s="$1" f="$1/etc/selinux/mcs/contexts/files/file_contexts" m
    mkdir -p "${f%/*}"
    ( source "${LIB}"; for m in "${_SLX_CORE_PROBES[@]}"; do printf '%s\tsystem_u:object_r:%s:s0\n' "${m%%:*}" "${m##*:}"; done ) > "${f}"
    [ "${2:-}" = nohugmesh ] && return 0
    for m in $(grep -vE '^#|^$' "${s}/usr/share/hugmesh/selinux-modules.list"); do
        awk '/^[[:space:]]*(#|$)/ { next }
             { c = $NF; sub(/^gen_context\(/, "", c); sub(/\)$/, "", c); sub(/,/, ":", c)
               if ($2 == "--") print $1 "\t--\t" c; else print $1 "\t" c }' "${SRC}/${m}.fc" >> "${f}"
    done
}
run_probe() {  # run_probe <sysroot> <table> -> rc, output on stdout
    ( set -u
      # shellcheck disable=SC1090
      source "${LIB}"
      chroot()       { local r="$1"; shift; SR_ROOT="${r}" "$@"; }
      readlink()     { [ "$1" = -f ] && shift; printf '%s\n' "$1"; }
      matchpathcon() { [ "$1" = -n ] && shift
                       awk -v p="$1" '$1 == p { print $NF; exit }' "${SR_ROOT}/etc/selinux/mcs/contexts/files/file_contexts"; }
      slx_write_probe_table "$1" mcs "$2" ) 2>&1
}
n_ep_mods=0; for m in "${MANDATORY[@]}" "${DEPENDENT[@]}"; do declares_ep "${m}" && n_ep_mods=$((n_ep_mods+1)); done
{ [ "${#ENTRYPOINTS[@]}" -ge 1 ] && [ "${n_ep_mods}" -ge 1 ] && printf '%s\n' "${ENTRYPOINTS[@]}" | grep -x /usr/sbin/hugmesh-authorized-keys-lookup >/dev/null; } \
    && ok "C-role fixture armed: ${#ENTRYPOINTS[@]} entrypoints across ${n_ep_mods} modules read from the real .fc" \
    || bad "C-role fixture is inert: entrypoints=[${ENTRYPOINTS[*]}] modules-with-entrypoints=${n_ep_mods}"

# U: standalone-unaffiliated — merged /usr, not one hugmesh entrypoint.
S="${TMP}/crole-u/sysroot"; SP="${TMP}/crole-u/specs"; mk_sysroot "${S}" stub no-container; mk_specs "${SP}"
rm -rf "${S}/usr/sbin"; usrmerge "${S}"
out="$(run_lib "${S}" "${SP}")"; rc=$?
[ "${rc}" -eq 0 ] && ok "C-role U: the stage step succeeds on an image with no hugmesh entrypoint" \
                  || bad "C-role U: rc=${rc}"$'\n'"${out}"
MANU="${S}/usr/share/hugmesh/selinux-modules.list"
leak=""; for m in $(man_mods "${S}"); do declares_ep "${m}" && leak="${leak} ${m}"; done
[ -z "${leak}" ] && ok "C-role U: the manifest names no module whose entrypoints the image lacks [$(man_mods "${S}")]" \
                 || bad "C-role U: the manifest names module(s) nothing can enter:${leak}"
grep -qx hugmesh_bootpath "${MANU}" 2>/dev/null \
    && ok "C-role U: hugmesh_bootpath (no entrypoint by design, boot-path grants) is still installed" \
    || bad "C-role U: hugmesh_bootpath dropped — the boot-path grants belong on every role"
norec=""
for m in "${MANDATORY[@]}"; do
    declares_ep "${m}" || continue
    grep -qx "# skipped: ${m} (no entrypoint shipped in this image)" "${MANU}" 2>/dev/null || norec="${norec} ${m}(no-reason)"
    [ -e "${S}/usr/share/selinux/mcs/${m}.pp" ] && norec="${norec} ${m}(.pp-installed)"
done
[ -z "${norec}" ] && ok "C-role U: every skipped module is recorded '# skipped: <m> (no entrypoint shipped in this image)' and has no .pp" \
                  || bad "C-role U:${norec}"$'\n'"$(cat "${MANU}" 2>/dev/null)"
fc_store "${S}"
pout="$(run_probe "${S}" "${TMP}/crole-u/probes.tsv")"; prc=$?
{ [ "${prc}" -eq 0 ] && printf '%s' "${pout}" | grep -E 'probe\(s\), 0 hugmesh entrypoint\(s\)' >/dev/null; } \
    && ok "C-role U: the REAL probe table passes with 0 hugmesh entrypoints (the 13.5 h refusal is gone)" \
    || bad "C-role U: the probe table refused the unaffiliated image: rc=${prc}"$'\n'"${pout}"

# M: a mesh role on merged /usr — every entrypoint shipped, every module kept, probed.
S="${TMP}/crole-m/sysroot"; SP="${TMP}/crole-m/specs"; mk_sysroot "${S}" stub no-container; mk_specs "${SP}"
usrmerge "${S}"
out="$(run_lib "${S}" "${SP}")"; rc=$?
want="$(printf '%s\n' "${MANDATORY[@]}" | sort | tr '\n' ' ')"
{ [ "${rc}" -eq 0 ] && [ "$(man_mods "${S}")" = "${want}" ]; } \
    && ok "C-role M: a mesh role (merged /usr) keeps all ${#MANDATORY[@]} modules" \
    || bad "C-role M: rc=${rc} manifest [$(man_mods "${S}")] want [${want}]"$'\n'"${out}"
fc_store "${S}"
pout="$(run_probe "${S}" "${TMP}/crole-m/probes.tsv")"; prc=$?
{ [ "${prc}" -eq 0 ] && grep -qxF "$(printf 'usr/bin/hugmesh-authorized-keys-lookup\thugmesh_authkeys_exec_t')" "${TMP}/crole-m/probes.tsv"; } \
    && ok "C-role M: the probe table carries the hugmesh entrypoints ($(printf '%s' "${pout}" | grep -oE '[0-9]+ hugmesh entrypoint\(s\)'))" \
    || bad "C-role M: rc=${prc} table=[$(tr '\n' ' ' < "${TMP}/crole-m/probes.tsv" 2>/dev/null)]"$'\n'"${pout}"
# The defect's end state, kept as a refusal: the policy labels entrypoints, the image
# ships none (a manifest written before the skip existed). Must still refuse to pack.
rm -f "${S}"/usr/bin/*
pout="$(run_probe "${S}" "${TMP}/crole-m/probes2.tsv")"; prc=$?
{ [ "${prc}" -ne 0 ] && printf '%s' "${pout}" | grep 'no hugmesh entrypoint is labellable' >/dev/null; } \
    && ok "C-role R: policy labels hugmesh entrypoints the image does not ship -> the probe table still refuses" \
    || bad "C-role R: entrypoint rules with no shipped entrypoint PASSED: rc=${prc}"$'\n'"${pout}"
# The guard the old check existed for: modules in the manifest, nothing in file_contexts.
usrmerge "${S}"; ship_entrypoints "${S}"
fc_store "${S}" nohugmesh
pout="$(run_probe "${S}" "${TMP}/crole-m/probes3.tsv")"; prc=$?
{ [ "${prc}" -ne 0 ] && printf '%s' "${pout}" | grep 'store install missing' >/dev/null; } \
    && ok "C-role S: hugmesh modules in the manifest, no hugmesh_ rule in file_contexts -> refuses (store install missing)" \
    || bad "C-role S: a store install that never reached file_contexts PASSED: rc=${prc}"$'\n'"${pout}"

# P: only ONE module's entrypoint shipped. A kept module that requires another's
# types pins it (hugmesh_domain_reconcile requires hugmesh_authkeys_cache_t), or
# the kept one could not load.
S="${TMP}/crole-p/sysroot"; SP="${TMP}/crole-p/specs"; mk_sysroot "${S}" stub no-container; mk_specs "${SP}"
rm -rf "${S}/usr/sbin"; ship_entrypoints "${S}" /usr/sbin/hugmesh-domain-reconcile
out="$(run_lib "${S}" "${SP}")"; rc=$?
got="$(man_mods "${S}")"
{ [ "${rc}" -eq 0 ] && [ "${got}" = "hugmesh_authkeys hugmesh_bootpath hugmesh_domain_reconcile " ]; } \
    && ok "C-role P: domain-reconcile shipped alone -> it, the hugmesh_authkeys it requires, and bootpath; nothing else" \
    || bad "C-role P: rc=${rc} manifest [${got}]"$'\n'"${out}"
printf '%s' "${out}" | grep 'KEEP hugmesh_authkeys: .* hugmesh_domain_reconcile requires its types' >/dev/null \
    && ok "C-role P: the build log says why hugmesh_authkeys stayed" \
    || bad "C-role P: no KEEP line for hugmesh_authkeys"$'\n'"${out}"
# One of a module's two entrypoints is enough to keep it; a bin_t helper is none.
S="${TMP}/crole-1/sysroot"; SP="${TMP}/crole-1/specs"; mk_sysroot "${S}" stub no-container; mk_specs "${SP}"
rm -rf "${S}/usr/sbin"; ship_entrypoints "${S}" /usr/sbin/hugmesh-vpn-reconcile
run_lib "${S}" "${SP}" >/dev/null
grep -qx hugmesh_vpn "${S}/usr/share/hugmesh/selinux-modules.list" 2>/dev/null \
    && ok "C-role 1: hugmesh-vpn-reconcile without hugmesh-vpn-runner keeps hugmesh_vpn (skip only when ALL are absent)" \
    || bad "C-role 1: hugmesh_vpn skipped although one of its entrypoints ships: [$(man_mods "${S}")]"
# An entrypoint shipped as an ABSOLUTE in-image symlink dangles from the build host
# (-e follows it out of the sysroot). It still ships; the probe table counts it too.
S="${TMP}/crole-l/sysroot"; SP="${TMP}/crole-l/specs"; mk_sysroot "${S}" stub no-container; mk_specs "${SP}"
rm -rf "${S}/usr/sbin"; mkdir -p "${S}/usr/sbin"; ln -s /usr/lib/hugmesh/no-such-target-on-the-host "${S}/usr/sbin/hugmesh-vpn-reconcile"
run_lib "${S}" "${SP}" >/dev/null
grep -qx hugmesh_vpn "${S}/usr/share/hugmesh/selinux-modules.list" 2>/dev/null \
    && ok "C-role L: an entrypoint that is an absolute in-image symlink (dangling from the host) still counts as shipped" \
    || bad "C-role L: a dangling in-image symlink entrypoint was treated as absent: [$(man_mods "${S}")]"
S="${TMP}/crole-b/sysroot"; SP="${TMP}/crole-b/specs"; mk_sysroot "${S}" stub no-container; mk_specs "${SP}"
rm -rf "${S}/usr/sbin"; ship_entrypoints "${S}" /usr/sbin/hugmesh-vpn-mark /usr/sbin/hugmesh-tor-ingress-admit /usr/sbin/hugmesh-tor-export-sync
run_lib "${S}" "${SP}" >/dev/null
grep -qx hugmesh_vpn "${S}/usr/share/hugmesh/selinux-modules.list" 2>/dev/null \
    && bad "C-role B: a bin_t helper (hugmesh-vpn-mark) counted as an entrypoint and kept hugmesh_vpn" \
    || ok "C-role B: bin_t helpers (hugmesh-vpn-mark, hugmesh-tor-ingress-admit, hugmesh-tor-export-sync) are not entrypoints"

# C3c: USRMERGE — a /usr/sbin .fc rule can never match on these images.
# Measured in the booted guest: /usr/sbin is a symlink to bin (and /sbin to
# usr/bin), and libselinux canonicalises a path through symlinks BEFORE matching
# file contexts. So a rule written for /usr/sbin/x never applies:
#     matchpathcon /usr/sbin/hugmesh-authorized-keys-lookup -> bin_t
#     matchpathcon /usr/bin/hugmesh-authorized-keys-lookup  -> bin_t
# while semanage fcontext -l happily lists the /usr/sbin rule. The entrypoint
# executable therefore keeps bin_t, and a domain transition into
# hugmesh_*_exec_t -> hugmesh_*_t CANNOT HAPPEN. Every one of these 9 rules is an
# entrypoint, so this silently disabled every hugmesh domain.
#
# Adding the /usr/bin spelling was verified live in the guest:
#     Relabeled /usr/bin/hugmesh-authorized-keys-lookup
#       from system_u:object_r:bin_t:s0 to system_u:object_r:hugmesh_authkeys_exec_t:s0
#
# Both spellings are kept: on a non-usrmerge image /usr/sbin is a real directory
# and its rule is the one that matches. Neither is redundant, and dropping the
# /usr/bin one silently re-disables the domains.
echo "-- C3c) every /usr/sbin exec rule has a /usr/bin sibling (usrmerge) --"
orphans=""
for fc in "${SRC}"/*.fc; do
    while IFS= read -r path; do
        [ -n "${path}" ] || continue
        sib="/usr/bin/${path#/usr/sbin/}"
        grep -qF "${sib}" "${fc}" || orphans="${orphans} $(basename "${fc}"):${path}"
    done < <(grep -oE '^/usr/sbin/[^[:space:]]+' "${fc}" 2>/dev/null)
done
[ -z "${orphans}" ] \
    && ok "C3c every /usr/sbin exec rule also labels the /usr/bin path it resolves to" \
    || bad "C3c /usr/sbin rule(s) with no /usr/bin sibling — the domain can never be entered:${orphans}"

# C3d: A RELABEL THAT CHANGED NOTHING MUST NOT COUNT AS A RELABEL.
# setfiles/restorecon exit 0 when they no-op and provision_selinux() runs both
# under 2>/dev/null, so exit status alone says nothing. Measured on
# hugmesh-x86-amd64-pki-test-20260814T112817Z: "Relabelling filesystem (this can
# take a while)" and the "SELinux configured" line that follows it carried the
# SAME timestamp on a 15 GB rootfs, /.autorelabel was consumed, and every file
# was still unlabeled_t with all 116 processes running as kernel_t. The
# enforce-gate's check_relabel_clean() had nothing to object to, because the flag
# it keys on had already been removed.
#
# Driven with a STUBBED restorecon so this is behaviour, not a grep for the
# block's source text.
echo "-- C3d) a no-op relabel is detected and re-raises /.autorelabel --"
PROV="${GEN}/specs/etc/keys-provision/provision.sh"
if [ ! -f "${PROV}" ]; then
    bad "C3d provision.sh not found at ${PROV}"
else
    C3D="${TMP}/c3d"; mkdir -p "${C3D}/bin"
    { echo '#!/usr/bin/env bash'
      echo 'have(){ command -v "$1" >/dev/null 2>&1; }'
      echo 'warn(){ echo "WARN: $*"; }'
      echo 'relabel_ok=1'
      sed -n '/POSTCONDITION: a relabel that changed nothing/,/^    fi$/p' "${PROV}" | head -32
      echo 'echo "relabel_ok=${relabel_ok}"'
    } > "${C3D}/harness.sh"
    if ! grep -q 'relabel_ok=0' "${C3D}/harness.sh"; then
        bad "C3d the relabel postcondition is not in provision.sh — a no-op relabel would pass silently"
        bad "C3d (clean-relabel case skipped: no postcondition to exercise)"
    else
        # restorecon still wants to change things => the relabel did not happen
        printf '#!/bin/sh\necho "Would relabel /bin/sh"\n' > "${C3D}/bin/restorecon"
        chmod +x "${C3D}/bin/restorecon"
        o="$(PATH="${C3D}/bin:${PATH}" bash "${C3D}/harness.sh" 2>&1)"
        printf '%s' "${o}" | grep 'relabel_ok=0' >/dev/null \
            && ok "C3d a relabel that left work pending is treated as FAILED (so /.autorelabel is re-raised)" \
            || bad "C3d a no-op relabel was accepted as success: ${o}"
        # restorecon has nothing to do => a real relabel happened
        printf '#!/bin/sh\nexit 0\n' > "${C3D}/bin/restorecon"
        chmod +x "${C3D}/bin/restorecon"
        o="$(PATH="${C3D}/bin:${PATH}" bash "${C3D}/harness.sh" 2>&1)"
        printf '%s' "${o}" | grep 'relabel_ok=1' >/dev/null \
            && ok "C3d a genuinely clean relabel still passes (the check is not always-red)" \
            || bad "C3d a clean relabel was rejected: ${o}"
    fi
fi

# C3e: restorecon MUST be preferred over setfiles.
# On hugmesh-x86-amd64-pki-test-20260814T112817Z, with the policy loaded and a
# valid file_contexts, setfiles wrote the literal context "kernel" for every path
# and exited 0:
#     Relabeled /usr/bin from <no context> to kernel        rc=0
# while restorecon produced correct labels from the same inputs:
#     /usr/bin -> system_u:object_r:bin_t:s0
# Because setfiles exits 0, the old `setfiles || restorecon` never reached
# restorecon — so every node was labelled "kernel" and every process ran kernel_t,
# which makes every domain transition impossible.
#
# Behavioural, with BOTH tools stubbed: whichever the code prefers is the one
# that leaves a marker.
echo "-- C3e) restorecon is preferred over setfiles --"
PROV="${GEN}/specs/etc/keys-provision/provision.sh"
if [ ! -f "${PROV}" ]; then
    bad "C3e provision.sh not found"
else
    C3E="${TMP}/c3e"; mkdir -p "${C3E}/bin"
    printf '#!/bin/sh\necho restorecon >> "%s/called"\nexit 0\n' "${C3E}" > "${C3E}/bin/restorecon"
    printf '#!/bin/sh\necho setfiles   >> "%s/called"\nexit 0\n' "${C3E}" > "${C3E}/bin/setfiles"
    chmod +x "${C3E}/bin/restorecon" "${C3E}/bin/setfiles"
    { echo '#!/usr/bin/env bash'
      echo 'have(){ command -v "$1" >/dev/null 2>&1; }'
      echo 'warn(){ :; }'
      echo 'log(){ :; }'
      # A DISK root, explicitly: since #503 an overlay root (the live ISO) skips the
      # full walk, and a CI job's own container root IS overlay — so the host's real
      # findmnt would steer this harness into the skip branch and call nothing.
      echo 'findmnt(){ echo "${C3E_ROOT_FS:-ext4}"; }'
      echo 'type=mcs; relabel_ok=1'
      sed -n '/# restorecon IS THE RELABELER/,/^    fi$/p' "${PROV}" | head -40
    } > "${C3E}/harness.sh"
    if ! grep -q 'restorecon -RF /' "${C3E}/harness.sh"; then
        bad "C3e could not extract the relabel block from provision.sh"
    else
        ( PATH="${C3E}/bin:${PATH}" bash "${C3E}/harness.sh" >/dev/null 2>&1 )
        first="$(head -1 "${C3E}/called" 2>/dev/null | tr -d ' ')"
        [ "${first}" = "restorecon" ] \
            && ok "C3e restorecon runs first (setfiles writes 'kernel' for every path and exits 0)" \
            || bad "C3e the relabeler tried first was [${first:-none}] — setfiles-first is what made the fleet kernel_t"
        grep -qx 'setfiles' "${C3E}/called" 2>/dev/null \
            && bad "C3e setfiles ran even though restorecon was available" \
            || ok "C3e setfiles is not run when restorecon exists"
        # #503: on an overlay root (live ISO) NEITHER full-tree relabeler runs — the
        # squashfs is labelled at build time and a full walk copies every file up.
        rm -f "${C3E}/called"
        ( C3E_ROOT_FS=overlay PATH="${C3E}/bin:${PATH}" bash "${C3E}/harness.sh" >/dev/null 2>&1 )
        [ ! -s "${C3E}/called" ] \
            && ok "C3e an overlay root runs no full-tree relabel (build-time labels; no copy-up storm)" \
            || bad "C3e an overlay root still ran: $(tr '\n' ' ' < "${C3E}/called")"
    fi
fi

# C3f: AN IMAGE MUST NOT SHIP POLICY NOTHING WILL LOAD.
# Measured on hugmesh-x86-amd64-pki-test-20260814T112817Z, booted:
#     cat /proc/self/attr/current       -> kernel     (a bare initial SID)
#     load_policy; new process context  -> system_u:system_r:kernel_t:s0
#     ldd /sbin/openrc | grep -c selinux -> 0
#     grep -rl selinux /lib/rc/sh/       -> nothing
# OpenRC was merged without USE=selinux, so nothing ever calls load_policy and the
# kernel boots with NO POLICY. That single fact explains the whole cascade: every
# process stays in the initial SID, nothing transitions, and relabelling writes
# the literal string "kernel" as every label because contexts cannot be mapped
# without a loaded policy. The node looks selinux-aware and confines nothing.
#
# base.pp presence alone must therefore NOT be enough to mark an image
# selinux-aware.
echo "-- C3f) an image whose init cannot load policy is refused --"
C3F="${TMP}/c3f"
for case in with without none; do
    R="${C3F}/${case}"
    mkdir -p "${R}/usr/share/selinux/mcs" "${R}/var/db/pkg/sys-apps/openrc-0.55"
    : > "${R}/usr/share/selinux/mcs/base.pp"
    case "${case}" in
        with)    echo "acl pam selinux unicode" > "${R}/var/db/pkg/sys-apps/openrc-0.55/USE" ;;
        without) echo "acl pam unicode"         > "${R}/var/db/pkg/sys-apps/openrc-0.55/USE" ;;
        none)    rm -rf "${R}/var/db/pkg" ;;
    esac
done
( . "${GEN}/scripts/_selinux-policy-lib.sh"
  slx_init_can_load_policy "${C3F}/with";    echo "with=$?"
  slx_init_can_load_policy "${C3F}/without"; echo "without=$?"
  slx_init_can_load_policy "${C3F}/none";    echo "none=$?"
) > "${C3F}/rc" 2>/dev/null
grep -qx 'with=0' "${C3F}/rc"    && ok "C3f USE=selinux on openrc => the init will load policy" \
                                 || bad "C3f openrc WITH selinux was not recognised"
grep -qx 'without=1' "${C3F}/rc" && ok "C3f openrc merged WITHOUT USE=selinux is positively rejected" \
                                 || bad "C3f openrc without selinux was not rejected — this is the whole kernel_t cascade"
grep -qx 'none=2' "${C3F}/rc"    && ok "C3f an image with no openrc USE record is UNKNOWN, not a silent pass or a false failure" \
                                 || bad "C3f the unknown case is not distinguished"
( . "${GEN}/scripts/_selinux-policy-lib.sh"; slx_mark_selinux_built "${C3F}/without" >/dev/null 2>&1 ) \
    && bad "C3f an image that cannot load policy was still marked selinux-aware" \
    || ok "C3f marking selinux-aware FAILS when nothing will load the policy"
( . "${GEN}/scripts/_selinux-policy-lib.sh"; slx_mark_selinux_built "${C3F}/with" >/dev/null 2>&1 ) \
    && ok "C3f a capable image is still marked (the check is not always-red)" \
    || bad "C3f a capable image was refused"

# C4-C6: an UNCLASSIFIED call (no HUGMESH_SELINUX_IMAGE_TYPE) ships the gate inert.
[ -x "${S}/etc/init.d/selinux-enforce-gate" ] \
    && ok "enforce-gate service shipped executable into /etc/init.d" \
    || bad "enforce-gate service NOT shipped"
grep -q '^SELINUX_ENFORCE_GATE="no"$' "${S}/etc/conf.d/selinux-enforce-gate" \
    && ok "unclassified: /etc/conf.d/selinux-enforce-gate says no" \
    || bad "conf.d does not default the enforce-gate to no"
# NB: the runlevel entry is a symlink to the ABSOLUTE in-image path
# /etc/init.d/selinux-enforce-gate, so from the build host it DANGLES — `-e`
# follows symlinks and would be false even when the link exists (this exact
# vacuity was caught by mutating the lib's default to ON). Test -L too.
if [ -L "${S}/etc/runlevels/default/selinux-enforce-gate" ] || [ -e "${S}/etc/runlevels/default/selinux-enforce-gate" ]; then
    bad "enforce-gate linked into the default runlevel on an unclassified call"
else
    ok "unclassified: enforce-gate is in NO runlevel — OpenRC never starts it"
fi

# C7/C8: the explicit opt-in.
S="${TMP}/c7/sysroot"; SP="${TMP}/c7/specs"; mk_sysroot "${S}" stub with-container; mk_specs "${SP}"
out="$(HUGMESH_SELINUX_ENFORCE_GATE=1 run_lib "${S}" "${SP}")"; rc=$?
grep -q '^SELINUX_ENFORCE_GATE="yes"$' "${S}/etc/conf.d/selinux-enforce-gate" \
    && ok "opt-in HUGMESH_SELINUX_ENFORCE_GATE=1 flips conf.d to yes" \
    || bad "opt-in did not flip conf.d (rc=${rc})"
[ -L "${S}/etc/runlevels/default/selinux-enforce-gate" ] \
    && ok "opt-in links the service into the default runlevel" \
    || bad "opt-in did not link the service into the default runlevel"

# C8b-C8h: ARMED PER IMAGE TYPE (specs/selinux/enforce-gate.image-types, #504).
gate_case() {  # gate_case <tag> <env...> -> rc in ${TMP}/<tag>/rc, sysroot ${TMP}/<tag>/sysroot
    local tag="$1"; shift
    local S="${TMP}/${tag}/sysroot" SP="${TMP}/${tag}/specs"
    mk_sysroot "${S}" stub with-container; mk_specs "${SP}"
    [ -n "${GATE_TABLE:-}" ] && printf '%s\n' "${GATE_TABLE}" > "${SP}/selinux/enforce-gate.image-types"
    env "$@" bash -c 'set -u; source "$1"; slx_stage_node_policy "$2" "$3"' _ "${LIB}" "${S}" "${SP}" > "${TMP}/${tag}/out" 2>&1
    echo $? > "${TMP}/${tag}/rc"
}
armed() { grep -q '^SELINUX_ENFORCE_GATE="yes"$' "${TMP}/$1/sysroot/etc/conf.d/selinux-enforce-gate" \
          && [ -L "${TMP}/$1/sysroot/etc/runlevels/default/selinux-enforce-gate" ]; }
inert() { grep -q '^SELINUX_ENFORCE_GATE="no"$' "${TMP}/$1/sysroot/etc/conf.d/selinux-enforce-gate" \
          && ! [ -L "${TMP}/$1/sysroot/etc/runlevels/default/selinux-enforce-gate" ]; }
gate_case c8b HUGMESH_SELINUX_IMAGE_TYPE=rpi5:backend
armed c8b && ok "image type rpi5:backend (table: rpi5 * on) ships the gate ARMED" \
          || bad "rpi5:backend was not armed by the table (rc=$(cat "${TMP}/c8b/rc"))"
grep -q 'this image: rpi5:backend' "${TMP}/c8b/sysroot/etc/conf.d/selinux-enforce-gate" \
    && ok "conf.d names the image type it was armed for" || bad "conf.d does not name the image type"
gate_case c8c HUGMESH_SELINUX_IMAGE_TYPE=rpi5:backend HUGMESH_SELINUX_ENFORCE_GATE=0
inert c8c && ok "HUGMESH_SELINUX_ENFORCE_GATE=0 disarms an armed image type for one build" \
          || bad "the =0 override did not disarm rpi5:backend"
gate_case c8d HUGMESH_SELINUX_IMAGE_TYPE=riscv:node
[ "$(cat "${TMP}/c8d/rc")" != 0 ] && grep -q 'is not decided in' "${TMP}/c8d/out" \
    && ok "an image type the table does not decide FAILS the build (never a silent default)" \
    || bad "an undecided image type did not fail (rc=$(cat "${TMP}/c8d/rc"))"
GATE_TABLE=$'rpi5 * on\nrpi5 pki off' gate_case c8e HUGMESH_SELINUX_IMAGE_TYPE=rpi5:pki
inert c8e && ok "an exact role line (rpi5 pki off) beats the platform's '*' line" \
          || bad "the exact role line did not win over '*'"
GATE_TABLE=$'rpi5 * off' gate_case c8f HUGMESH_SELINUX_IMAGE_TYPE=rpi5:backend HUGMESH_SELINUX_ENFORCE_GATE=1
armed c8f && ok "HUGMESH_SELINUX_ENFORCE_GATE=1 arms an image type marked off" \
          || bad "the =1 override did not arm an off image type"
gate_case c8g HUGMESH_SELINUX_IMAGE_TYPE=rpi5backend
[ "$(cat "${TMP}/c8g/rc")" != 0 ] && ok "a malformed image type (no ':') fails the build" \
                                 || bad "a malformed image type was accepted"
# Every builder names its own image type at the one call site, and the shipped
# table decides every one of them (so no builder can fail on a missing line).
for b in "${GEN}"/build-*-stage4.sh; do
    plat="$(basename "${b}" -stage4.sh)"; plat="${plat#build-}"; [ "${plat}" = x86-host ] && plat=x86
    if grep -B1 -E '^slx_stage_node_policy "\$\{SYSROOT\}"' "${b}" | grep -x "HUGMESH_SELINUX_IMAGE_TYPE=\"${plat}:\${ROLE}\" \\\\" >/dev/null; then
        ok "$(basename "${b}"): calls slx_stage_node_policy with HUGMESH_SELINUX_IMAGE_TYPE=${plat}:\${ROLE}"
    else
        bad "$(basename "${b}"): slx_stage_node_policy is not called with HUGMESH_SELINUX_IMAGE_TYPE=${plat}:\${ROLE}"
    fi
    awk -v p="${plat}" '$1==p && $2=="*" {f=1} END {exit !f}' "${SRC}/enforce-gate.image-types" \
        && ok "enforce-gate.image-types decides ${plat}" \
        || bad "enforce-gate.image-types has no '${plat} * on|off' line — that builder would fail"
done
awk '!/^#/ && NF && $3=="off"' "${SRC}/enforce-gate.image-types" | grep . >/dev/null \
    && bad "an image type is shipped with the gate off (decision 2026-12-22: armed on every type)" \
    || ok "every image type in the shipped table is armed (decision 2026-12-22)"

# C9/C10: ALL-OR-NOTHING. A module that fails to compile must fail the build and
# leave the policy store untouched — never a half-populated store.
S="${TMP}/c9/sysroot"; SP="${TMP}/c9/specs"; mk_sysroot "${S}" stub no-container; mk_specs "${SP}"
cat >> "${S}/usr/share/selinux/mcs/include/Makefile" <<'MK'
hugmesh_vpn.pp:
	@echo "fixture: deliberate compile failure" >&2; exit 1
MK
out="$(run_lib "${S}" "${SP}")"; rc=$?
[ "${rc}" -ne 0 ] && ok "a module that fails to compile fails the step (rc=${rc})" \
                  || bad "compile failure did NOT fail the step"
n_pp="$(n_mods "${S}")"
[ "${n_pp}" -eq 0 ] && ok "ALL-OR-NOTHING: nothing installed after a compile failure" \
                    || bad "half-populated store: ${n_pp} .pp installed despite a failure"

# C10b: a Makefile that EXITS 0 but produces no .pp must still fail. Without the
# post-make existence check the lib would record the module as built and then
# install nothing under that name — the manifest would name a .pp the image lacks
# and the enforce-gate would wait forever for a module that can never load.
S="${TMP}/c10b/sysroot"; SP="${TMP}/c10b/specs"; mk_sysroot "${S}" stub no-container; mk_specs "${SP}"
cat >> "${S}/usr/share/selinux/mcs/include/Makefile" <<'MK'
hugmesh_policy_sync.pp:
	@echo "fixture: silent no-op, exits 0, writes nothing"
MK
out="$(run_lib "${S}" "${SP}")"; rc=$?
{ [ "${rc}" -ne 0 ] && printf '%s' "${out}" | grep 'make reported success but hugmesh_policy_sync.pp does not exist' >/dev/null; } \
    && ok "a make that succeeds without writing the .pp fails loudly and names the module" \
    || bad "a silent no-op make was accepted (rc=${rc})"$'\n'"${out}"
[ "$(n_mods "${S}")" -eq 0 ] && ok "silent no-op make: nothing installed" \
                             || bad "silent no-op make: $(n_mods "${S}") .pp installed anyway"

# C11/C12: the label-only trap.
S="${TMP}/c11/sysroot"; SP="${TMP}/c11/specs"; mk_sysroot "${S}" stub no-container; mk_specs "${SP}"
printf '/etc/ghost -- gen_context(system_u:object_r:etc_t,s0)\n' > "${SP}/selinux/ghost_label_only.fc"
out="$(run_lib "${S}" "${SP}")"; rc=$?
[ "${rc}" -ne 0 ] && ok "a label-only .fc (no .te) fails the step instead of vanishing" \
                  || bad "label-only .fc was silently ignored (rc=0)"
[ "$(n_mods "${S}")" -eq 0 ] && ok "label-only .fc: nothing installed" || bad "label-only .fc: $(n_mods "${S}") .pp installed anyway"

# C13: the deliberate operator opt-out.
S="${TMP}/c13/sysroot"; SP="${TMP}/c13/specs"; mk_sysroot "${S}" stub with-container; mk_specs "${SP}"
out="$(HUGMESH_SELINUX_MODULES=0 run_lib "${S}" "${SP}")"; rc=$?
{ [ "${rc}" -eq 0 ] && [ "$(n_mods "${S}")" -eq 0 ]; } \
    && ok "HUGMESH_SELINUX_MODULES=0 is a clean, loud no-op (rc=0, nothing installed)" \
    || bad "opt-out misbehaved: rc=${rc} installed=$(n_mods "${S}")"
[ -e "${S}/etc/conf.d/selinux-enforce-gate" ] \
    && bad "opt-out still shipped the enforce-gate conf.d" \
    || ok "opt-out ships no enforce-gate at all"

# C14: NO refpolicy header tree anywhere -> loud failure, not a silent empty
# store. NOTE this is the EXCEPTIONAL branch: a real image always has the
# per-type include dir (C-gentoo above is the always-taken case).
S="${TMP}/c14/sysroot"; SP="${TMP}/c14/specs"; mk_sysroot "${S}" stub no-container; mk_specs "${SP}"
rm -rf "${S}/usr/share/selinux/mcs/include"
if [ -d /usr/share/selinux ]; then
    ok "SKIP header-absent case (this host has its own /usr/share/selinux)"
    ok "SKIP header-absent diagnostic (this host has its own /usr/share/selinux)"
else
    out="$(run_lib "${S}" "${SP}")"; rc=$?
    { [ "${rc}" -ne 0 ] && printf '%s' "${out}" | grep 'no refpolicy module-build header tree found' >/dev/null; } \
        && ok "missing refpolicy header tree fails loudly with the reason" \
        || bad "missing header tree did not fail loudly (rc=${rc})"$'\n'"${out}"
    # The old message blamed a missing selinux-base even when base.pp was right
    # there. It must now name the real cause.
    printf '%s' "${out}" | grep 'base.pp EXISTS, so selinux-base IS merged' >/dev/null \
        && ok "the diagnostic distinguishes 'headers stripped' from 'selinux-base absent'" \
        || bad "the diagnostic still misattributes the cause"$'\n'"${out}"
fi

# D-if) every interface/macro a module calls must EXIST in real refpolicy.
# The 2026-08-05 real ARM build proved the fixture legs cannot catch an
# INVENTED interface name (four shipped: auth_read_all_files_except_shadow x2,
# modutils_domtrans_insmod, files_pid_filetrans, plus a connect_socket_perms
# perm-set typo) — checkmodule only sees them with real headers. This leg is
# the hermetic version of that proof: scripts/selinux-interface-index.txt is
# the interface/template/perm-set census of a REAL sysroot refpolicy tree
# (generated from wl-pki.rpi5 @ sec-policy/selinux-base-2.20260616_p1; the
# regeneration recipe is in the index header comment). Every identifier a .te
# calls as a statement must be in the index or be a local definition.
echo "-- D-if) called interfaces exist in real refpolicy (index) --"
IDX="${GEN}/scripts/selinux-interface-index.txt"
if [ ! -f "${IDX}" ]; then
    bad "scripts/selinux-interface-index.txt missing — the invented-interface class is unguarded"
else
    for te in "${SRC}"/*.te; do
        mod="$(basename "${te}" .te)"
        bad_names=""
        while IFS= read -r name; do
            case "${name}" in
                policy_module|gen_require|gen_tunable|tunable_policy|optional_policy|require|type|attribute|class|role|bool|ifdef|ifndef|refpolicywarn|interface|template) continue ;;
            esac
            grep -qx "${name}" "${IDX}" && continue
            # locally-defined interface/template in the module's own .if? none shipped; treat as invented
            bad_names="${bad_names} ${name}"
        done < <(grep -oE '^[a-z][a-z0-9_]*\(' "${te}" | sed 's/($//;s/(//' | sort -u)
        # perm-set macros used inside allow rules (the *_perms class)
        while IFS= read -r pname; do
            grep -qx "${pname}" "${IDX}" && continue
            bad_names="${bad_names} ${pname}"
        done < <(grep -oE '[a-z][a-z0-9_]*_perms' "${te}" | sort -u)
        if [ -n "${bad_names}" ]; then
            bad "${mod}: calls interface/macro name(s) NOT in real refpolicy:${bad_names} — checkmodule will fail at build time (the 2026-08-05 class)"
        else
            ok "${mod}: every called interface/perm-set exists in the real refpolicy index"
        fi
    done
fi

# D-real) compile EVERY shipped module against a REAL refpolicy header tree.
# D-if (above) pins interface NAMES against a committed index. It cannot see a
# second class of policy-language error: a PERMISSION that the class does not
# define. 2026-08-06 shipped exactly that — `create_netlink_socket_perms` expands
# to `{ create_socket_perms nlmsg_read nlmsg_write }`, and netlink_netfilter_socket
# defines no nlmsg_* perms, so two allow rules in hugmesh_vpn.te aborted the policy
# stage of a real mesh build. The class/permission map is compiled into base.pp,
# not shipped as indexable text, so the honest oracle is checkmodule itself.
#
# Header trees are searched in this order; the FIRST usable one wins:
#   $HUGMESH_SELINUX_HEADERS            explicit override (CI can point at anything)
#   out/sessions/*/wl-*/sysroot/usr/share/selinux/*/include   a real build's sysroot
#   /usr/share/selinux/*/include        the host, when sec-policy is installed
#   tests/fixtures/selinux/*.tar.gz     the PINNED fixture — last resort, see below
#
# THE FIXTURE IS LAST ON PURPOSE. A real sysroot is the production article; the
# fixture is a photograph of one. Whenever the real thing is present it must win,
# or this leg would quietly stop tracking what builds actually compile against.
#
# Why a committed fixture at all: until now CI reached none of the first three and
# SKIPped, so the permission-class bug that #545 fixed could have walked straight
# back in. Debian's `selinux-policy-dev` is NOT a substitute — this tree carries
# gentoo_tunables.xml and Gentoo-only interfaces, so compiling against Debian's
# refpolicy would fail on interfaces that are perfectly valid for our builds.
# ${SLX_FIXTURE_VERSION} below records what it is a photograph OF; the drift leg
# (D-drift) fails when a real sysroot has moved past it.
SLX_FIXTURE_VERSION="2.20260616_p1"
SLX_FIXTURE="${GEN}/tests/fixtures/selinux/refpolicy-headers-mcs-${SLX_FIXTURE_VERSION}.tar.gz"
echo "-- D-real) every module compiles against a real refpolicy header tree --"
_slx_find_headers() {
    local h
    if [ -n "${HUGMESH_SELINUX_HEADERS:-}" ]; then
        [ -f "${HUGMESH_SELINUX_HEADERS}/Makefile" ] && { printf '%s' "${HUGMESH_SELINUX_HEADERS}"; return 0; }
    fi
    for h in "${GEN}"/out/sessions/*/wl-*/sysroot/usr/share/selinux/*/include \
             /usr/share/selinux/*/include; do
        [ -f "${h}/Makefile" ] && { printf '%s' "${h}"; return 0; }
    done
    # Last resort: unpack the pinned fixture. Verify the digest first — a fixture
    # that unpacks to something other than what was recorded is not a header tree
    # we know anything about, and compiling against it would prove nothing.
    if [ -f "${SLX_FIXTURE}" ] && command -v sha256sum >/dev/null; then
        if (cd "$(dirname "${SLX_FIXTURE}")" && sha256sum -c --status refpolicy-headers.sha256) 2>/dev/null; then
            mkdir -p "${TMP}/fixture-hdr"
            if tar -xzf "${SLX_FIXTURE}" -C "${TMP}/fixture-hdr" 2>/dev/null \
               && [ -f "${TMP}/fixture-hdr/include/Makefile" ]; then
                printf '%s' "${TMP}/fixture-hdr/include"; return 0
            fi
        else
            echo "  WARNING: ${SLX_FIXTURE##*/} does not match refpolicy-headers.sha256 — refusing to use it" >&2
        fi
    fi
    return 1
}
if ! command -v checkmodule >/dev/null || ! command -v semodule_package >/dev/null || ! command -v m4 >/dev/null; then
    echo "  SKIP D-real: policy toolchain absent (checkmodule/semodule_package/m4) — NOT a pass;"
    echo "               ${SRC}/*.te were not compiled. Install sys-apps/checkpolicy + policycoreutils."
elif ! HDR="$(_slx_find_headers)"; then
    echo "  SKIP D-real: no refpolicy header tree found — NOT a pass; ${SRC}/*.te were not compiled."
    echo "               Point HUGMESH_SELINUX_HEADERS at a <sysroot>/usr/share/selinux/<type>/include,"
    echo "               or run this after any real build (its sysroot carries one)."
else
    _SLX_SHARE="$(dirname "${HDR}")"; _SLX_NAME="$(basename "${_SLX_SHARE}")"
    case "${HDR}" in
        "${TMP}"/fixture-hdr/*) echo "  using headers: the PINNED FIXTURE (sec-policy ${SLX_FIXTURE_VERSION})" ;;
        *)                      echo "  using headers: ${HDR}" ;;
    esac
    for _te in "${SRC}"/*.te; do
        _m="$(basename "${_te}" .te)"
        _w="${TMP}/dreal/${_m}"; mkdir -p "${_w}"
        cp "${_te}" "${_w}/"
        [ -f "${SRC}/${_m}.fc" ] && cp "${SRC}/${_m}.fc" "${_w}/"
        if make -s -C "${_w}" -f "${HDR}/Makefile" NAME="${_SLX_NAME}" \
                SHAREDIR="$(dirname "${_SLX_SHARE}")" HEADERDIR="${HDR}" \
                "${_m}.pp" >"${_w}/build.log" 2>&1; then
            ok "${_m}: compiles against real refpolicy headers"
        else
            bad "${_m}: FAILS to compile against real refpolicy headers — $(grep -oE "(ERROR|error)[^\n]*" "${_w}/build.log" | head -1)"
        fi
    done
fi

# D-drift) the fixture is a photograph — this leg notices when reality moves past it.
#
# CI compiles against the pinned fixture, so if Gentoo bumps sec-policy and our
# builds start using a newer refpolicy, CI would keep compiling against the OLD
# one and stay green while real builds broke. That is precisely the failure mode
# a pinned mirror invites, so it gets its own guard rather than a comment.
#
# The comparison is deliberately one-directional: it fails only when a real
# sysroot is NEWER than the fixture. A developer with a months-old build tree is
# not a defect and must not be punished for it — but a build tree ahead of the
# fixture means the fixture has rotted and CI is now testing the wrong policy.
echo "-- D-drift) the pinned fixture still matches what real builds install --"
_slx_sysroot_secpolicy_version() {
    local d v
    for d in "${GEN}"/out/sessions/*/wl-*/sysroot/var/db/pkg/sec-policy/selinux-base-policy-* \
             "${GEN}"/out/*/sysroot/var/db/pkg/sec-policy/selinux-base-policy-*; do
        [ -d "${d}" ] || continue
        v="$(basename "${d}")"; v="${v#selinux-base-policy-}"
        printf '%s' "${v}"; return 0
    done
    return 1
}
if [ ! -f "${SLX_FIXTURE}" ]; then
    bad "the pinned header fixture is missing: ${SLX_FIXTURE#"${GEN}"/}"
elif ! command -v sha256sum >/dev/null; then
    echo "  SKIP D-drift digest check: sha256sum absent — NOT a pass"
elif ! (cd "$(dirname "${SLX_FIXTURE}")" && sha256sum -c --status refpolicy-headers.sha256) 2>/dev/null; then
    bad "the fixture does not match refpolicy-headers.sha256 — it was edited or corrupted"
else
    ok "fixture digest matches refpolicy-headers.sha256"
    if ! _SLX_SYS_VER="$(_slx_sysroot_secpolicy_version)"; then
        echo "  SKIP D-drift version compare: no built sysroot on this host to compare against — NOT a pass;"
        echo "               the fixture is pinned at sec-policy ${SLX_FIXTURE_VERSION} and nothing here can"
        echo "               confirm that is still what builds install. Any real build re-checks it."
    elif [ "${_SLX_SYS_VER}" = "${SLX_FIXTURE_VERSION}" ]; then
        ok "a real build sysroot carries sec-policy ${_SLX_SYS_VER} — the fixture is current"
    else
        # Sort the two versions; if the sysroot sorts LAST it is the newer one.
        _SLX_NEWEST="$(printf '%s\n%s\n' "${SLX_FIXTURE_VERSION}" "${_SLX_SYS_VER}" | sort -V | tail -1)"
        if [ "${_SLX_NEWEST}" = "${_SLX_SYS_VER}" ]; then
            bad "FIXTURE HAS ROTTED: builds now install sec-policy ${_SLX_SYS_VER}, the fixture is pinned at ${SLX_FIXTURE_VERSION}."$'\n'\
"       CI is compiling every module against a refpolicy that real builds no longer use."$'\n'\
"       Regenerate — see tests/fixtures/selinux/README.md."
        else
            ok "the sysroot here (${_SLX_SYS_VER}) is older than the fixture (${SLX_FIXTURE_VERSION}) — stale tree, not stale fixture"
        fi
    fi
fi

# C15/C16: the REAL host toolchain, driven through the lib's own make invocation.
echo "-- C-real) the genuine m4 -> checkmodule -> semodule_package recipe --"
if command -v m4 >/dev/null && command -v checkmodule >/dev/null && command -v semodule_package >/dev/null; then
    FIX="${TMP}/fixsrc"; mkdir -p "${FIX}"
    cat > "${FIX}/slxfix.te" <<'TE'
policy_module(slxfix, 1.0.0)
require {
	type unlabeled_t;
	class file { read };
}
allow unlabeled_t unlabeled_t:file read;
TE
    cat > "${FIX}/slxfix.fc" <<'FC'
/usr/sbin/slxfix    --    gen_context(system_u:object_r:unlabeled_t,s0)
FC
    S="${TMP}/creal/sysroot"; SP="${TMP}/creal/specs"
    mk_sysroot "${S}" real no-container; mk_specs "${SP}" "${FIX}"
    out="$(run_lib "${S}" "${SP}")"; rc=$?
    pp="${S}/usr/share/selinux/mcs/slxfix.pp"
    if [ "${rc}" -eq 0 ] && [ -s "${pp}" ] && grep -qa 'slxfix' "${pp}"; then
        ok "real toolchain: the lib's make invocation produced a genuine .pp ($(stat -c%s "${pp}") bytes)"
    else
        bad "real toolchain compile failed: rc=${rc}"$'\n'"${out}"
    fi
    # CROSS-SAFETY: the refpolicy Makefile must be pinned to the HOST /usr/bin, or
    # a cross build would try to run aarch64 checkmodule/semodule_package.
    vars="$(cat "${S}/usr/share/selinux/mcs/include/compile.vars" 2>/dev/null)"
    printf '%s' "${vars}" | grep '^BINDIR=/usr/bin$' >/dev/null \
        && ok "compile ran with BINDIR pinned to the HOST /usr/bin (never a target binary)" \
        || bad "BINDIR was not pinned to the host: [${vars}]"
    printf '%s' "${vars}" | grep "^HEADERDIR=${S}/usr/share/selinux/mcs/include$" >/dev/null \
        && ok "compile ran against the SYSROOT's refpolicy headers" \
        || bad "HEADERDIR did not point at the sysroot header tree: [${vars}]"
else
    ok "SKIP real-toolchain compile (m4/checkmodule/semodule_package not on this host)"
    ok "SKIP BINDIR pin check (no host toolchain)"
    ok "SKIP HEADERDIR check (no host toolchain)"
fi

# C-pin: THE CROSS-BUILD TRAP. The Makefile we run comes FROM THE TARGET SYSROOT,
# so its PREFIX/BINDIR/SBINDIR are whatever that image's refpolicy shipped — a
# vendored or relocated Makefile.devel can hardcode paths that on the x86 build
# host resolve to nothing, or on a cross sysroot to unexecutable target binaries.
# Only the command-line pin stops it. Model that by giving the sysroot Makefile
# hardcoded target tool dirs and proving the pin wins.
#
# NOTE ON WHICH PINS THIS KILLS: BINDIR and SBINDIR are load-bearing and proven
# here. PREFIX=/usr is deliberately kept as well, but it is REDUNDANT whenever
# BINDIR/SBINDIR are pinned — it only matters for the upstream shape where
# BINDIR := $(PREFIX)/bin. Removing PREFIX alone therefore survives this suite by
# construction, not by oversight.
echo "-- C-pin) the sysroot Makefile's own tool dirs must never win --"
if command -v m4 >/dev/null && command -v checkmodule >/dev/null && command -v semodule_package >/dev/null; then
    S="${TMP}/cpin/sysroot"; SP="${TMP}/cpin/specs"
    mk_sysroot "${S}" real no-container; mk_specs "${SP}" "${TMP}/fixsrc"
    HMK="${S}/usr/share/selinux/mcs/include/Makefile"
    sed -i -e 's|^PREFIX := /usr$|PREFIX := /nonexistent-target-sysroot/usr|' \
           -e 's|^BINDIR := \$(PREFIX)/bin$|BINDIR := /nonexistent-target-sysroot/usr/bin|' \
           -e 's|^SBINDIR := \$(PREFIX)/sbin$|SBINDIR := /nonexistent-target-sysroot/usr/sbin|' "${HMK}"
    n_armed="$(grep -c '^\(PREFIX\|BINDIR\|SBINDIR\) := /nonexistent-target-sysroot/' "${HMK}")"
    [ "${n_armed}" -eq 3 ] \
        && ok "C-pin fixture armed (sysroot Makefile hardcodes 3 target tool dirs)" \
        || bad "C-pin fixture did not arm (${n_armed}/3) — the trap is inert"
    out="$(run_lib "${S}" "${SP}")"; rc=$?
    vars="$(cat "${S}/usr/share/selinux/mcs/include/compile.vars" 2>/dev/null)"
    { [ "${rc}" -eq 0 ] && printf '%s' "${vars}" | grep '^BINDIR=/usr/bin$' >/dev/null; } \
        && ok "the BINDIR pin overrides the sysroot Makefile — checkmodule came from the HOST" \
        || bad "the sysroot Makefile's target BINDIR won: rc=${rc} vars=[${vars}]"$'\n'"${out}"
    printf '%s' "${vars}" | grep '^SBINDIR=/usr/sbin$' >/dev/null \
        && ok "the SBINDIR pin overrides the sysroot Makefile too" \
        || bad "SBINDIR was not pinned to the host: [${vars}]"
else
    ok "SKIP C-pin fixture (no host toolchain)"
    ok "SKIP C-pin BINDIR override proof (no host toolchain)"
    ok "SKIP C-pin SBINDIR override proof (no host toolchain)"
fi

# C17/C18: permissions + idempotence.
S="${TMP}/c17/sysroot"; SP="${TMP}/c17/specs"; mk_sysroot "${S}" stub with-container; mk_specs "${SP}"
out="$(run_lib "${S}" "${SP}")"; rc=$?
mode="$(stat -c '%a' "${S}/usr/share/selinux/mcs/hugmesh_vpn.pp" 2>/dev/null)"
[ "${mode}" = "644" ] && ok ".pp installed 0644" || bad ".pp mode is ${mode:-<missing>} (want 644)"
before="$(cd "${S}" && find usr/share/selinux/mcs usr/share/hugmesh etc/conf.d etc/init.d -type f | sort | xargs -r md5sum | md5sum)"
out="$(run_lib "${S}" "${SP}")"; rc2=$?
after="$(cd "${S}" && find usr/share/selinux/mcs usr/share/hugmesh etc/conf.d etc/init.d -type f | sort | xargs -r md5sum | md5sum)"
{ [ "${rc2}" -eq 0 ] && [ "${before}" = "${after}" ]; } \
    && ok "idempotent: a second run succeeds and changes nothing" \
    || bad "not idempotent (rc=${rc2}, digest ${before} -> ${after})"

# C19: a WITHDRAWN module must not survive a --resume/--skip-clean re-run. The
# store is globbed and the manifest is the gate's contract, so a stale .pp would
# be loaded at first boot while being absent from the manifest.
rm -f "${SP}/selinux/hugmesh_tor.te" "${SP}/selinux/hugmesh_tor.fc"
out="$(run_lib "${S}" "${SP}")"; rc=$?
{ [ "${rc}" -eq 0 ] && [ ! -e "${S}/usr/share/selinux/mcs/hugmesh_tor.pp" ]; } \
    && ok "a module withdrawn from specs/selinux is removed from an existing store" \
    || bad "withdrawn module still in the store (rc=${rc})"
[ -f "${S}/usr/share/selinux/mcs/base.pp" ] \
    && ok "the prune never touches the distro's own base.pp" \
    || bad "the prune deleted base.pp"

# ── D) the enforce-gate service — static shape ───────────────────────────────
# ── C-root) slx_map_root_login EXECUTED (chroot/semanage/matchpathcon stubbed) ──
# /root was default_t on every shipped image because the store's seusers named only
# __default__ and genhomedircon therefore never wrote a /root line; local_login_t
# was denied { search } on it three times per login under enforcing. The lib now
# maps the root login to __default__'s SELinux user and range (semanage, -N) and
# reads its postconditions from the store's OUTPUTS: seusers, .homedirs, matchpathcon.
echo "-- C-root) slx_map_root_login executed against a fake store --"
RM="${TMP}/rootmap"
mk_rootmap() { # mk_rootmap <sysroot> [with-root]
    local s="$1"; rm -rf "${s}"; mkdir -p "${s}/etc/selinux/mcs/contexts/files" "${s}/usr/sbin"
    printf '__default__:unconfined_u:s0-s0\n' > "${s}/etc/selinux/mcs/seusers"
    printf '/home/[^/]+/.+\tunconfined_u:object_r:user_home_t:s0\n' > "${s}/etc/selinux/mcs/contexts/files/file_contexts.homedirs"
    if [ "${2:-}" = with-root ]; then
        printf 'root:unconfined_u:s0-s0\n' >> "${s}/etc/selinux/mcs/seusers"
        printf '/root\t-d\tunconfined_u:object_r:user_home_dir_t:s0\n' >> "${s}/etc/selinux/mcs/contexts/files/file_contexts.homedirs"
    fi
    printf '#!/bin/sh\n' > "${s}/usr/sbin/semanage"; chmod +x "${s}/usr/sbin/semanage"
    : > "${s}/calls"
}
cat > "${TMP}/rootmap-stubs.sh" <<'EOS'
chroot() { local r="$1"; shift; SR_ROOT="${r}" "$@"; }
semanage() {
  echo "semanage $*" >> "${SR_ROOT}/calls"
  case "${RMODE}" in
    good)   printf 'root:unconfined_u:s0-s0\n' >> "${SR_ROOT}/etc/selinux/mcs/seusers"
            printf '/root\t-d\tunconfined_u:object_r:user_home_dir_t:s0\n/root/.+\tunconfined_u:object_r:user_home_t:s0\n' >> "${SR_ROOT}/etc/selinux/mcs/contexts/files/file_contexts.homedirs" ;;
    lie)    ;;
    nohome) printf 'root:unconfined_u:s0-s0\n' >> "${SR_ROOT}/etc/selinux/mcs/seusers" ;;
    nouser) printf '/root\t-d\tunconfined_u:object_r:user_home_dir_t:s0\n' >> "${SR_ROOT}/etc/selinux/mcs/contexts/files/file_contexts.homedirs" ;;
    fail)   echo "semanage: boom" >&2; return 1 ;;
  esac
  return 0
}
matchpathcon() { printf 'unconfined_u:object_r:%s:s0\n' "${RTYPE:-user_home_dir_t}"; }
EOS
rootmap() { # rootmap <RMODE> <sysroot> [<matchpathcon type>] [<runner>] -> rc; output in ${TMP}/rm.out
    RMODE="$1" RTYPE="${3:-user_home_dir_t}" bash -c '. "$1"; . "$2"; slx_map_root_login "$3" mcs "$4"' _ "${LIB}" "${TMP}/rootmap-stubs.sh" "$2" "${4:-chroot}" > "${TMP}/rm.out" 2>&1
}
mk_rootmap "${RM}"
if rootmap good "${RM}" && grep -qx 'semanage login -S mcs -N -a -s unconfined_u -r s0-s0 root' "${RM}/calls"; then
    ok "root mapping: semanage login -S mcs -N -a -s <__default__'s user> -r <its range> root (no policy reload), then passes"
else
    bad "root mapping good path: $(cat "${TMP}/rm.out") calls: $(cat "${RM}/calls")"
fi
grep -q '/root -> user_home_dir_t' "${TMP}/rm.out" && ok "root mapping: says what /root maps to" || bad "root mapping: silent on success"
mk_rootmap "${RM}"; rootmap lie "${RM}" && bad "root mapping: a semanage that exits 0 and writes NOTHING passed (exit code trusted over the store)" \
                                          || ok "root mapping: postcondition is read from seusers, not from semanage's exit status"
mk_rootmap "${RM}"; rootmap nouser "${RM}" && bad "root mapping passed with a /root line in .homedirs but no root line in seusers" \
                                             || ok "root mapping: a .homedirs line without the seusers mapping fails (each output is checked on its own)"
mk_rootmap "${RM}"; rootmap nohome "${RM}" && bad "root mapping passed with no /root line in file_contexts.homedirs" \
                                             || ok "root mapping: seusers updated but no /root line in .homedirs fails (genhomedircon must have run)"
mk_rootmap "${RM}"; rootmap good "${RM}" default_t && bad "root mapping passed while matchpathcon /root still says default_t" \
                                                     || ok "root mapping: matchpathcon /root must answer user_home_dir_t"
mk_rootmap "${RM}"; rootmap fail "${RM}" && bad "root mapping: a failing semanage passed" || ok "root mapping: a failing semanage fails, loudly"
mk_rootmap "${RM}" with-root
if rootmap good "${RM}" && ! grep -q '^semanage' "${RM}/calls"; then ok "root mapping: an existing root line is kept — no second semanage call"
else bad "root mapping with an existing root line: $(cat "${TMP}/rm.out") calls: $(cat "${RM}/calls")"; fi
mk_rootmap "${RM}"; : > "${RM}/etc/selinux/mcs/seusers"
rootmap good "${RM}" && bad "root mapping passed with no __default__ line (nothing to map root to)" || ok "root mapping: a seusers without __default__ fails"
mk_rootmap "${RM}"; rm -f "${RM}/usr/sbin/semanage"
rootmap good "${RM}" && bad "root mapping passed with no semanage inside the sysroot" || ok "root mapping: no semanage inside the sysroot fails (never the host's)"
mk_rootmap "${RM}"; rootmap good "${RM}" user_home_dir_t host && bad "root mapping accepted the host runner" || ok "root mapping: only the chroot runner is accepted"

# ── C-bool) slx_set_desktop_booleans EXECUTED (chroot/semanage stubbed) ──
# A desktop image under enforcing: refpolicy ships allow_execmem/allow_execstack OFF, so
# plasmashell/kwin_x11/Xorg were denied execmem and the screen stayed black after login.
echo "-- C-bool) slx_set_desktop_booleans executed against a fake store --"
BL="${TMP}/boolmap"
mk_bool() { rm -rf "$1"; mkdir -p "$1/var/lib/selinux/mcs/active" "$1/usr/sbin"; printf '#!/bin/sh\n' > "$1/usr/sbin/semanage"; chmod +x "$1/usr/sbin/semanage"; : > "$1/calls"; }
cat > "${TMP}/bool-stubs.sh" <<'EOS'
chroot() { local r="$1"; shift; SR_ROOT="${r}" "$@"; }
semanage() {
  echo "semanage $*" >> "${SR_ROOT}/calls"
  case "${BMODE}" in
    good) printf '%s=1\n' "${5#-1}" >/dev/null; printf '%s=1\n' "${@: -1}" >> "${SR_ROOT}/var/lib/selinux/mcs/active/booleans.local" ;;
    lie)  ;;
    half) [ "${@: -1}" = allow_execmem ] && printf 'allow_execmem=1\n' >> "${SR_ROOT}/var/lib/selinux/mcs/active/booleans.local" ;;
    fail) echo "semanage: boom" >&2; return 1 ;;
  esac
  return 0
}
EOS
bools() { BMODE="$1" bash -c '. "$1"; . "$2"; slx_set_desktop_booleans "$3" mcs "$4"' _ "${LIB}" "${TMP}/bool-stubs.sh" "$2" "${3:-chroot}" > "${TMP}/bool.out" 2>&1; }
mk_bool "${BL}"
if bools good "${BL}" && grep -qx 'semanage boolean -S mcs -N -m -1 allow_execmem' "${BL}/calls" \
   && grep -qx 'semanage boolean -S mcs -N -m -1 allow_execstack' "${BL}/calls"; then
    ok "desktop booleans: semanage boolean -S mcs -N -m -1 for allow_execmem and allow_execstack, then passes"
else bad "desktop booleans good path: $(cat "${TMP}/bool.out") calls: $(cat "${BL}/calls")"; fi
mk_bool "${BL}"; bools lie "${BL}" && bad "desktop booleans: a semanage that exits 0 and writes NOTHING passed" \
                                     || ok "desktop booleans: postcondition is read from booleans.local, not semanage's exit status"
mk_bool "${BL}"; bools half "${BL}" && bad "desktop booleans passed with allow_execstack never persisted" \
                                     || ok "desktop booleans: each boolean is checked on its own"
mk_bool "${BL}"; bools fail "${BL}" && bad "desktop booleans: a failing semanage passed" || ok "desktop booleans: a failing semanage fails, loudly"
mk_bool "${BL}"; rm -f "${BL}/usr/sbin/semanage"; bools good "${BL}" && bad "desktop booleans passed with no semanage inside the sysroot" || ok "desktop booleans: no semanage inside the sysroot fails (never the host's)"
mk_bool "${BL}"; bools good "${BL}" host && bad "desktop booleans accepted the host runner" || ok "desktop booleans: only the chroot runner is accepted"
grep -q 'slx_set_desktop_booleans' "${GEN}/build-x86-host-stage4.sh" && grep -q 'slx_set_desktop_booleans' "${GEN}/build-frite-stage4.sh" \
    && ok "x86 (desktop roles only) and Frite call slx_set_desktop_booleans before labelling" || bad "a builder does not call slx_set_desktop_booleans"
grep -q '! \${ROLE_CLIENT} || slx_set_desktop_booleans' "${GEN}/build-x86-host-stage4.sh" \
    && ok "x86 sets the booleans only for a client (desktop) role" || bad "x86 sets the exec booleans on node roles too"

grep -q '\[ "\${DESKTOP}" != light \] || slx_set_desktop_booleans' "${GEN}/build-frite-stage4.sh" \
    && ok "Frite sets the booleans only for its desktop, not the headless --desktop none image" || bad "Frite sets the exec booleans on the headless image too"
# The Pi builds its store at first boot, so keys-provision sets them there.
FB="${TMP}/firstboot"; mkdir -p "${FB}/store/mcs/active"
fbools() { : > "${FB}/calls"; echo "$1" > "${FB}/role"
    bash -c 'log() { :; }; warn() { echo "WARN $*"; }; have() { true; }
      eval "semanage() { echo \"semanage \$*\" >> \"$1/calls\"; }"; eval "$(sed -n "/^selinux_desktop_booleans() {/,/^}/p" "$2")"
      DISPLAY_SERVER_BIN="${XB:-/bin/sh}" SELINUX_STORE="$1/store" NODE_ROLE_FILE="$1/role" selinux_desktop_booleans mcs' _ "${FB}" "${GEN}/specs/etc/keys-provision/provision.sh"; }
fbools desktop; [ "$(cat "${FB}/calls")" = "$(printf 'semanage boolean -S mcs -N -m -1 allow_execmem\nsemanage boolean -S mcs -N -m -1 allow_execstack')" ] \
    && ok "first boot: a desktop image gets both booleans" || bad "first boot desktop booleans: $(cat "${FB}/calls")"
XB=/nonexistent fbools desktop; [ ! -s "${FB}/calls" ] && ok "first boot: a headless image with the desktop role keeps them off" || bad "first boot set the exec booleans on a headless image"
fbools backend; [ ! -s "${FB}/calls" ] && ok "first boot: a node keeps them off" || bad "first boot set the exec booleans on a node: $(cat "${FB}/calls")"
printf 'allow_execmem=1\nallow_execstack=1\n' > "${FB}/store/mcs/active/booleans.local"; fbools laptop
[ ! -s "${FB}/calls" ] && ok "first boot: booleans persisted at build time are left alone" || bad "first boot re-set persisted booleans"
sed -n '/^provision_selinux() {/,/^}/p' "${GEN}/specs/etc/keys-provision/provision.sh" | grep >/dev/null '^    selinux_desktop_booleans "\${type}"' \
    && ok "provision_selinux calls it" || bad "provision_selinux never sets the desktop booleans"

echo "-- D) specs/etc/init.d/selinux-enforce-gate (static) --"
grep -qE 'command -v ausearch >/dev/null 2>&1 \|\| return 0' "${SVC}" \
    && bad "check_avc_clean is vacuous without ausearch ('command -v ausearch || return 0': an image with no audit tools passes the AVC check by construction)" \
    || ok "check_avc_clean no longer passes by construction when ausearch is absent"
grep -q 'AUDIT_LOG:=/var/log/audit/audit.log' "${SVC}" && grep -q 'DMESG:=dmesg' "${SVC}" \
    && ok "check_avc_clean falls back to the audit log, then dmesg (both overridable for the executed leg)" \
    || bad "check_avc_clean has no audit.log/dmesg fallback knobs"
grep -E 'grep -Eq ' "${SVC}" >/dev/null && bad "the gate still pipes into grep -q (SIGPIPE under pipefail turns a FOUND into a miss)" || ok "the gate never pipes into grep -q (matches are drained to /dev/null)"
bash -n "${SVC}" 2>/dev/null && ok "enforce-gate service is valid shell" || bad "enforce-gate does not parse"
grep -q 'SELINUX_ENFORCE_GATE:=no' "${SVC}" \
    && ok "service defaults SELINUX_ENFORCE_GATE to no in-script (belt AND braces)" \
    || bad "service does not default the switch to no"
# The opt-in must be checked BEFORE the settle marker is written, or a default
# image would still walk the first step of the flip path.
en_ln="$(grep -n 'if ! check_enabled; then' "${SVC}" | head -1 | cut -d: -f1)"
mk_ln="$(grep -n 'touch "${MARKER}"' "${SVC}" | head -1 | cut -d: -f1)"
{ [ -n "${en_ln}" ] && [ -n "${mk_ln}" ] && [ "${en_ln}" -lt "${mk_ln}" ]; } \
    && ok "opt-in is checked (line ${en_ln}) BEFORE the settle marker is written (line ${mk_ln})" \
    || bad "opt-in is not checked before the marker write (enabled=${en_ln:-none} marker=${mk_ln:-none})"
grep -q 'MODULE_MANIFEST:=/usr/share/hugmesh/selinux-modules.list' "${SVC}" \
    && ok "check_modules reads the build-time manifest" \
    || bad "service does not read /usr/share/hugmesh/selinux-modules.list"
grep -qE 'for m in base container otel_collector localpath_provisioner' "${SVC}" \
    && bad "the old unsatisfiable hardcoded module list is still there" \
    || ok "the old unsatisfiable hardcoded module list is gone"
grep -q 'Refusing to flip' "${SVC}" \
    && ok "a manifest-less (pre-wiring) image refuses to flip" \
    || bad "service does not refuse to flip without a manifest"
# check_avc_clean used to carry a domain list (container/kernel_t/init_t/hugmesh_*)
# and ignore every denial outside it (#863 refute, blocker 2). It must not come back:
# the gate counts every denial. (Executed below in D-run-scope; this is the cheap pin.)
awk '/^check_avc_clean\(\)/{f=1} f{print} f&&/^}/{exit}' "${SVC}" | grep -vE '^[[:space:]]*#' \
    | grep -E '(scontext|tcontext)=|hugmesh_authkeys_t|container_t' >/dev/null \
    && bad "check_avc_clean filters on a domain list again (denials outside it would not block)" \
    || ok "check_avc_clean carries no domain list (every denial counts)"

# ── D-run) the enforce-gate's start() actually EXECUTED ──────────────────────
# The static block above is greps and line numbers; it constrains nothing about
# behaviour. Five separate mutations to the flip path (dropping check_modules,
# dropping the relabel/AVC checks, `if true`, removing the settle-marker guard,
# and — worst — deleting `eend 0; return 0` from the disabled branch so
# SELINUX_ENFORCE_GATE=no falls THROUGH into the flip path) all left the suite
# green. So: source the real service file, override only its path variables
# (plain assignments, so the override happens AFTER sourcing and the shipped
# bytes are unmodified), stub the system tools, and call start() for real.
echo "-- D-run) enforce-gate start() executed against stubbed system tools --"

# gate_run <scratch> <gate-value> ; fixture knobs come from the FX_* env vars.
# Prints the service's own output; records every privileged call in <scratch>/calls.
gate_run() {
    ( set +u
      local G="$1"
      export SELINUX_ENFORCE_GATE="$2"
      : > "${G}/calls"
      # OpenRC vocabulary
      ebegin() { :; }; eend() { return 0; }
      einfo()  { echo "einfo: $*"; }
      ewarn()  { echo "ewarn: $*" >&2; }   # stderr, as OpenRC's is: avc_records() runs in a $(...)
      eerror() { echo "eerror: $*" >&2; }
      # System tools — ALL stubbed as shell functions so `command -v` finds them
      # and the real /usr/bin/{setenforce,ausearch,...} on this host can never run.
      selinuxenabled() { return "${FX_SELINUX_ENABLED_RC:-0}"; }
      getenforce()     { printf '%s\n' "${FX_GETENFORCE:-Permissive}"; }
      setenforce()     { echo "setenforce $*" >> "${G}/calls"; return 0; }
      semodule()       { echo "semodule $*" >> "${G}/calls"; printf '%s' "${FX_SEMODULE_L:-}"; return "${FX_SEMODULE_RC:-0}"; }
      restorecon()     { printf '%s' "${FX_RESTORECON_OUT:-}"; return 0; }
      # ausearch: records on stdout, its verdict on stderr, its args in calls. Without
      # --input-logs a real ausearch reads STDIN when stdin is a pipe (is_pipe(0)) and
      # answers "<no matches>"; the stub models that, so dropping the flag is red.
      ausearch()       { echo "ausearch $*" >> "${G}/calls"
                         case " $* " in *" --input-logs "*) ;; *) printf '<no matches>\n' >&2; return 1 ;; esac
                         printf '%s' "${FX_AUSEARCH_OUT:-}"; printf '%s' "${FX_AUSEARCH_ERR:-}" >&2
                         return "${FX_AUSEARCH_RC:-0}"; }
      dmesg()          { printf '%s' "${FX_DMESG_OUT:-}"; return 0; }
      # pidof: "is auditd running?" — no by default (this host's real auditd, if any,
      # must never decide a fixture); FX_AUDITD_RUNNING=1 says yes.
      pidof()          { [ "${FX_AUDITD_RUNNING:-0}" = 1 ]; }
      rc-update()      { echo "rc-update $*" >> "${G}/calls"; return 0; }
      # shellcheck disable=SC1090
      source "${SVC}"
      # Redirect the service's absolute paths at the fixture. These are plain
      # assignments in the shipped file, so overriding them here (after sourcing)
      # exercises the file byte-for-byte as shipped.
      MARKER="${G}/marker"; CONFIG="${G}/config"; TYPE=mcs
      MODULE_MANIFEST="${G}/manifest"; AUTORELABEL="${G}/autorelabel"
      CONTAINERD_INITD="${G}/containerd-initd"   # absent unless a case creates it
      PROVISION_FAILED="${G}/selinux-load-failed"   # absent unless a case creates it
      # Where the AVC record is read from: the stub functions above by default; a
      # case points AUSEARCH/DMESG at a path that does not exist to take them away.
      AUSEARCH="${FX_AUSEARCH_BIN:-ausearch}"; AUDIT_LOG="${G}/audit.log"; DMESG="${FX_DMESG_BIN:-dmesg}"
      AVC_SCRATCH_DIR="${G}"
      AUDITD_INITD="${G}/auditd-initd"   # absent unless a case creates it (the image ships auditd)
      # The allow-list is a plain assignment in the shipped file (empty); a case may
      # set FX_AVC_ALLOW_ERE to exercise a populated one.
      [ -n "${FX_AVC_ALLOW_ERE+x}" ] && AVC_ALLOW_ERE="${FX_AVC_ALLOW_ERE}"
      start ) 2>&1
}

# gate_fixture <scratch> — a sysroot-ish scratch where EVERY check passes.
gate_fixture() {
    local G="$1"; mkdir -p "${G}"
    printf 'SELINUX=permissive\nSELINUXTYPE=mcs\n' > "${G}/config"
    printf '# manifest\nhugmesh_authkeys\nhugmesh_vpn\n' > "${G}/manifest"
    rm -f "${G}/marker" "${G}/autorelabel" "${G}/containerd-initd" "${G}/selinux-load-failed"
    # `semodule -l` output shape: one "name<TAB>version" line per loaded module.
    export FX_SEMODULE_L=$'base\t1.0.0\nhugmesh_authkeys\t1.0.0\nhugmesh_vpn\t1.0.0\n'
    export FX_SEMODULE_RC=0 FX_GETENFORCE=Permissive FX_SELINUX_ENABLED_RC=0
    # ausearch's real answer on a clean boot: nothing on stdout, rc=1, "<no matches>".
    export FX_RESTORECON_OUT="" FX_AUSEARCH_OUT="" FX_AUSEARCH_RC=1 FX_AUSEARCH_ERR=$'<no matches>\n'
    export FX_AUSEARCH_BIN=ausearch FX_DMESG_BIN=dmesg FX_DMESG_OUT="" FX_AUDITD_RUNNING=0
    unset FX_AVC_ALLOW_ERE
    rm -rf "${G}/audit.log" "${G}/audit.log".[0-9]* "${G}/auditd-initd"
}
gate_flipped()  { grep -q '^setenforce 1' "$1/calls" 2>/dev/null; }
gate_enforcing() { grep -q '^SELINUX=enforcing' "$1/config" 2>/dev/null; }

# D-run1 — POSITIVE CONTROL. Without this the negative cases below prove nothing:
# they could all be passing because the harness simply cannot flip.
G="${TMP}/g1"; gate_fixture "${G}"; touch "${G}/marker"
o="$(gate_run "${G}" yes)"
{ gate_flipped "${G}" && gate_enforcing "${G}"; } \
    && ok "POSITIVE CONTROL: opted in + settled + all checks green => setenforce 1 and SELINUX=enforcing persisted" \
    || bad "the harness cannot flip at all, so every negative case below is vacuous"$'\n'"${o}"
grep -q '^rc-update del selinux-enforce-gate' "${G}/calls" \
    && ok "after a successful flip the service removes itself from the runlevel" \
    || bad "the service did not rc-update del itself after flipping"

# D-run2 — THE DEFAULT-OFF LOCK. This is the load-bearing claim of the whole
# change: an image with the opt-in OFF behaves exactly as today.
G="${TMP}/g2"; gate_fixture "${G}"
o="$(gate_run "${G}" no)"; rc=$?
o2="$(gate_run "${G}" no)"     # and again — a fall-through would flip on run 2
[ "${rc}" -eq 0 ] && ok "disabled gate returns success (never fails the boot)" \
                  || bad "disabled gate returned rc=${rc}"
gate_flipped "${G}" && bad "SELINUX_ENFORCE_GATE=no still called setenforce" \
                    || ok "SELINUX_ENFORCE_GATE=no never calls setenforce, across two boots"
gate_enforcing "${G}" && bad "SELINUX_ENFORCE_GATE=no rewrote /etc/selinux/config to enforcing" \
                      || ok "SELINUX_ENFORCE_GATE=no leaves SELINUX=permissive in the config"
[ -e "${G}/marker" ] && bad "SELINUX_ENFORCE_GATE=no still wrote the settle marker (it walked into the flip path)" \
                     || ok "SELINUX_ENFORCE_GATE=no does not even write the settle marker"
printf '%s' "${o}${o2}" | grep 'node stays PERMISSIVE' >/dev/null \
    && ok "the disabled gate says so out loud" || bad "the disabled gate is silent"

# D-run3 — the settle-marker guard: never flip on the relabel (first) boot.
G="${TMP}/g3"; gate_fixture "${G}"
o="$(gate_run "${G}" yes)"
{ [ -e "${G}/marker" ] && ! gate_flipped "${G}" && ! gate_enforcing "${G}"; } \
    && ok "opted in, first boot: records the settle marker and does NOT flip" \
    || bad "opted in, first boot flipped (marker=$([ -e "${G}/marker" ] && echo y || echo n))"$'\n'"${o}"
o="$(gate_run "${G}" yes)"
gate_flipped "${G}" && ok "opted in, second boot: flips once the marker exists" \
                    || bad "opted in, second boot did not flip"$'\n'"${o}"

# D-run4..D-run9 — every individual check must be able to BLOCK the flip.
gate_blocks() {  # gate_blocks <label> <setup-fn>
    local label="$1" setup="$2" g="${TMP}/gb$((++GB))"
    gate_fixture "${g}"; touch "${g}/marker"; "${setup}" "${g}"
    local o; o="$(gate_run "${g}" yes)"
    if gate_flipped "${g}" || gate_enforcing "${g}"; then
        bad "${label}: the gate flipped anyway"$'\n'"${o}"
    else
        ok "${label}: blocks the flip"
    fi
}
GB=0
fx_no_manifest()   { rm -f "$1/manifest"; }
fx_module_absent() { export FX_SEMODULE_L=$'base\t1.0.0\n'; }
fx_semodule_fail() { export FX_SEMODULE_RC=1; }
fx_autorelabel()   { touch "$1/autorelabel"; }
fx_mislabel()      { export FX_RESTORECON_OUT='Would relabel /mnt/data/local-path from a to b'; }
fx_avc()           { export FX_AUSEARCH_RC=0 FX_AUSEARCH_ERR='' FX_AUSEARCH_OUT='type=AVC msg=audit(0.0:1): avc: denied { read } scontext=system_u:system_r:hugmesh_authkeys_t:s0 tcontext=system_u:object_r:etc_t:s0'; }
fx_already_enf()   { export FX_GETENFORCE=Enforcing; }
fx_selinux_off()   { export FX_SELINUX_ENABLED_RC=1; }
# A container image additionally requires the `container` module — which the
# manifest never lists, because sec-policy/selinux-container provides it.
fx_container_node() { printf '#!/sbin/openrc-run\n' > "$1/containerd-initd"; chmod +x "$1/containerd-initd"; }
# provision_selinux()'s hard postcondition failed on a selinux-aware image: it
# left /var/lib/keys-provision/selinux-load-failed behind. The gate must refuse.
fx_provision_failed() { echo "2026-08-19T00:00:00Z no policy loaded after provisioning (fixture)" > "$1/selinux-load-failed"; }
gate_blocks "check_modules: no build manifest"            fx_no_manifest
gate_blocks "check_modules: a manifest module not loaded" fx_module_absent
gate_blocks "check_modules: semodule -l fails"            fx_semodule_fail
gate_blocks "check_relabel_clean: /.autorelabel present"  fx_autorelabel
gate_blocks "check_relabel_clean: restorecon finds drift" fx_mislabel
gate_blocks "check_avc_clean: an AVC on a hugmesh domain" fx_avc
gate_blocks "check_mode_sane: already Enforcing"          fx_already_enf
gate_blocks "check_mode_sane: SELinux disabled"           fx_selinux_off
gate_blocks "check_modules: container node without the container module" fx_container_node
gate_blocks "check_provision_ok: first-boot policy load failed (marker present)" fx_provision_failed

# ── D-run10..: check_avc_clean's record SOURCES. Was `command -v ausearch ||
# return 0`: no audit tools, no AVC check, flip. Every fallback must still be able
# to block, and NO source at all must block (fail closed), with a positive control
# for each fallback so "blocks" is not just "the harness cannot flip here".
AVC_HUG='type=AVC msg=audit(0.0:1): avc: denied { read } scontext=system_u:system_r:hugmesh_authkeys_t:s0 tcontext=system_u:object_r:etc_t:s0'
DMESG_HUG='[   12.1] audit: type=1400 audit(1.0:9): avc:  denied  { read } for  comm="x" scontext=system_u:system_r:hugmesh_authkeys_t:s0 tcontext=system_u:object_r:etc_t:s0 tclass=file permissive=0'
fx_no_ausearch_log_avc()   { export FX_AUSEARCH_BIN=/nonexistent/ausearch; printf '%s\n' "${AVC_HUG}" > "$1/audit.log"; }
fx_ausearch_err_log_avc()  { export FX_AUSEARCH_RC=2; printf '%s\n' "${AVC_HUG}" > "$1/audit.log"; }
fx_no_ausearch_dmesg_avc() { export FX_AUSEARCH_BIN=/nonexistent/ausearch FX_DMESG_OUT="${DMESG_HUG}"; }
fx_no_avc_source()         { export FX_AUSEARCH_BIN=/nonexistent/ausearch FX_DMESG_BIN=/nonexistent/dmesg; }
gate_blocks "check_avc_clean: no ausearch, audit.log carries a hugmesh AVC"          fx_no_ausearch_log_avc
gate_blocks "check_avc_clean: ausearch errors out (rc=2), audit.log carries the AVC" fx_ausearch_err_log_avc
gate_blocks "check_avc_clean: no ausearch, no audit.log, dmesg carries a hugmesh AVC" fx_no_ausearch_dmesg_avc
gate_blocks "check_avc_clean: no ausearch, no audit.log, no dmesg (fail closed)"     fx_no_avc_source
G="${TMP}/gavc1"; gate_fixture "${G}"; touch "${G}/marker"; fx_no_avc_source "${G}"
o="$(gate_run "${G}" yes)"
printf '%s' "${o}" | grep 'AVC record cannot be read, refusing to flip' >/dev/null \
    && ok "no AVC source: the gate says the record cannot be read (not 'AVCs outstanding')" || bad "no AVC source, wrong reason: ${o}"
G="${TMP}/gavc2"; gate_fixture "${G}"; touch "${G}/marker"; export FX_AUSEARCH_BIN=/nonexistent/ausearch; : > "${G}/audit.log"
o="$(gate_run "${G}" yes)"
{ gate_flipped "${G}" && printf '%s' "${o}" | grep 'reading .*audit.log directly' >/dev/null; } \
    && ok "POSITIVE CONTROL: no ausearch + a clean audit.log flips, and says the log was read directly" \
    || bad "no ausearch + clean audit.log did not flip (the audit.log fallback is fail-closed by accident): ${o}"
G="${TMP}/gavc3"; gate_fixture "${G}"; touch "${G}/marker"; export FX_AUSEARCH_BIN=/nonexistent/ausearch FX_DMESG_OUT='[ 1.0] SELinux:  Initializing.'
o="$(gate_run "${G}" yes)"
{ gate_flipped "${G}" && printf '%s' "${o}" | grep 'kernel ring buffer' >/dev/null; } \
    && ok "POSITIVE CONTROL: no ausearch, no audit.log, a clean dmesg flips, and says the ring buffer was read" \
    || bad "dmesg fallback with a clean ring buffer did not flip: ${o}"
G="${TMP}/gavc4"; gate_fixture "${G}"; touch "${G}/marker"; export FX_AUSEARCH_RC=1 FX_AUSEARCH_ERR=$'<no matches>\n'
o="$(gate_run "${G}" yes)"
gate_flipped "${G}" && ok "ausearch rc=1 with '<no matches>' on stderr is a clean boot, not an error: flips" || bad "ausearch rc=1 <no matches> blocked the flip: ${o}"
grep -E '^ausearch .*--input-logs' "${G}/calls" >/dev/null \
    && ok "the gate calls ausearch with --input-logs (a piped stdin would otherwise be searched instead of the logs)" \
    || bad "ausearch was not called with --input-logs: $(grep '^ausearch' "${G}/calls")"
grep -E '^ausearch .*(--raw|(^| )-r( |$))' "${G}/calls" >/dev/null \
    && bad "ausearch is called --raw: raw mode never prints '<no matches>', so a clean boot can no longer be told from an error" \
    || ok "ausearch is not called --raw (the '<no matches>' discriminator survives)"

# ── D-run-ausearch: rc=1 is NOT "clean" by itself (#863 refute, blocker 1). audit 4.x
# returns 1 for "<no matches>" AND for an unopenable log ("Error opening ...") and for
# parameter errors ("Invalid ..."). The old `rc <= 1 => clean` flipped a node whose
# audit log could not be read. Each untrusted answer must fall through to audit.log /
# dmesg, and with neither, refuse.
AS_EOPEN=$'Error opening /var/log/audit/audit.log (Permission denied)\n'
AS_EINVAL=$'Invalid message type - AVCX\n'
fx_as_eopen_log_avc()   { export FX_AUSEARCH_RC=1 FX_AUSEARCH_ERR="${AS_EOPEN}"; printf '%s\n' "${AVC_HUG}" > "$1/audit.log"; }
fx_as_einval_log_avc()  { export FX_AUSEARCH_RC=1 FX_AUSEARCH_ERR="${AS_EINVAL}"; printf '%s\n' "${AVC_HUG}" > "$1/audit.log"; }
fx_as_empty_log_avc()   { export FX_AUSEARCH_RC=1 FX_AUSEARCH_ERR=''; printf '%s\n' "${AVC_HUG}" > "$1/audit.log"; }
fx_as_both_log_avc()    { export FX_AUSEARCH_RC=1 FX_AUSEARCH_ERR="${AS_EOPEN}<no matches>"$'\n'; printf '%s\n' "${AVC_HUG}" > "$1/audit.log"; }
fx_as_eopen_nosrc()     { export FX_AUSEARCH_RC=1 FX_AUSEARCH_ERR="${AS_EOPEN}" FX_DMESG_BIN=/nonexistent/dmesg; }
fx_as_einval_nosrc()    { export FX_AUSEARCH_RC=1 FX_AUSEARCH_ERR="${AS_EINVAL}" FX_DMESG_BIN=/nonexistent/dmesg; }
fx_as_partial_log_avc() { export FX_AUSEARCH_RC=0 FX_AUSEARCH_ERR=$'Error opening /var/log/audit/audit.log.1 (Permission denied)\n' \
                                 FX_AUSEARCH_OUT='type=USER_AVC msg=audit(0.0:2): pid=1 uid=0 msg='"'"'avc:  received policyload notice (seqno=2)'"'"
                          printf '%s\n' "${AVC_HUG}" > "$1/audit.log"; }
gate_blocks "ausearch rc=1 'Error opening' (log unreadable): falls back, audit.log carries the AVC" fx_as_eopen_log_avc
gate_blocks "ausearch rc=1 'Invalid ...' (parameter error): falls back, audit.log carries the AVC" fx_as_einval_log_avc
gate_blocks "ausearch rc=1 with EMPTY stderr (no '<no matches>'): falls back, audit.log carries the AVC" fx_as_empty_log_avc
gate_blocks "ausearch rc=1 '<no matches>' next to 'Error opening': not trusted, audit.log carries the AVC" fx_as_both_log_avc
gate_blocks "ausearch rc=1 'Error opening', no audit.log, no dmesg: fail closed" fx_as_eopen_nosrc
gate_blocks "ausearch rc=1 'Invalid ...', no audit.log, no dmesg: fail closed" fx_as_einval_nosrc
gate_blocks "ausearch rc=0 with an 'Error opening' for a rotated log (partial read): falls back, audit.log carries the AVC" fx_as_partial_log_avc
G="${TMP}/gas1"; gate_fixture "${G}"; touch "${G}/marker"; export FX_AUSEARCH_RC=1 FX_AUSEARCH_ERR="${AS_EOPEN}"; : > "${G}/audit.log"
o="$(gate_run "${G}" yes)"
{ gate_flipped "${G}" && printf '%s' "${o}" | grep 'without a clean' >/dev/null && printf '%s' "${o}" | grep 'reading .*audit.log directly' >/dev/null; } \
    && ok "POSITIVE CONTROL: ausearch 'Error opening' + a clean, readable audit.log flips, and says it fell back and why" \
    || bad "ausearch 'Error opening' with a clean audit.log: no flip or no fallback message (the fallback is closed by accident): ${o}"
gate_fixture "${TMP}/gavc-reset"

# ── D-run-ringbuffer: a clean dmesg is NOT a clean boot on an image that runs auditd.
# Measured on the #944 x86 .img and rpi5 images (2026-11-11, prove lane): with
# audit.log hidden, ausearch said "Error opening ... (No such file or directory)",
# the gate fell through to dmesg, found 0 denials there and said CLEAN — while
# audit.log held 6-12 denials from that very boot (the U4/U5/U6/T12/C2 cases).
# Once auditd is connected the kernel hands it every record and printk's none, so
# the ring buffer is empty of AVCs BY DESIGN; reading it as the whole record is
# fail-open. dmesg may still ADD denials (early boot, backlog overflow), but on an
# image that ships or runs auditd it can never stand in for the audit log.
fx_auditd_image()      { printf '#!/sbin/openrc-run\n' > "$1/auditd-initd"; chmod +x "$1/auditd-initd"; }
fx_rb_initd_nolog()    { fx_auditd_image "$1"; export FX_AUSEARCH_RC=1 FX_AUSEARCH_ERR="${AS_EOPEN}" FX_DMESG_OUT='[ 1.0] SELinux:  Initializing.'; }
fx_rb_running_nolog()  { export FX_AUDITD_RUNNING=1 FX_AUSEARCH_RC=1 FX_AUSEARCH_ERR="${AS_EOPEN}" FX_DMESG_OUT=''; }
fx_rb_noas_initd()     { fx_auditd_image "$1"; export FX_AUSEARCH_BIN=/nonexistent/ausearch FX_DMESG_OUT='[ 1.0] SELinux:  Initializing.'; }
fx_rb_log_unreadable() { mkdir -p "$1/audit.log"; export FX_AUSEARCH_RC=1 FX_AUSEARCH_ERR="${AS_EOPEN}" FX_DMESG_OUT=''; }
fx_rb_log_dir_nodmesg(){ mkdir -p "$1/audit.log"; export FX_AUSEARCH_RC=1 FX_AUSEARCH_ERR="${AS_EOPEN}" FX_DMESG_BIN=/nonexistent/dmesg; }
fx_rb_rotated_avc()    { fx_auditd_image "$1"; export FX_AUSEARCH_BIN=/nonexistent/ausearch; : > "$1/audit.log"; printf '%s\n' "${REC_TMPF_EARLY}" > "$1/audit.log.1"; }
REC_TMPF_EARLY='type=AVC msg=audit(1793853120.1:5): avc:  denied  { write } for  pid=402 comm="systemd-tmpfile" name="/" dev="sda2" scontext=system_u:system_r:systemd_tmpfiles_t:s0 tcontext=system_u:object_r:root_t:s0 tclass=dir permissive=1'
gate_blocks "ring buffer: ausearch cannot open the log, no audit.log, the image ships auditd, dmesg clean (T12)" fx_rb_initd_nolog
gate_blocks "ring buffer: auditd RUNNING, ausearch cannot open the log, dmesg rc0 empty (U4/U6/C2)" fx_rb_running_nolog
gate_blocks "ring buffer: no ausearch, no audit.log, the image ships auditd, dmesg clean" fx_rb_noas_initd
gate_blocks "audit.log is a DIRECTORY ([ -r ] is true, grep reads nothing), dmesg clean (T11)" fx_rb_log_unreadable
gate_blocks "audit.log is a DIRECTORY, no dmesg (T11)" fx_rb_log_dir_nodmesg
gate_blocks "audit.log fallback: this boot's denial is in the ROTATED audit.log.1" fx_rb_rotated_avc
fx_rb_rotated_dir()    { fx_auditd_image "$1"; export FX_AUSEARCH_BIN=/nonexistent/ausearch; : > "$1/audit.log"; mkdir -p "$1/audit.log.1"; }
gate_blocks "audit.log fallback: a rotation that cannot be read (audit.log.1 is a directory)" fx_rb_rotated_dir
G="${TMP}/grb1"; gate_fixture "${G}"; touch "${G}/marker"; fx_rb_running_nolog "${G}"
o="$(gate_run "${G}" yes)"
printf '%s' "${o}" | grep 'cannot stand in for the audit log' >/dev/null \
    && ok "ring buffer refused as the whole record: the gate says why" || bad "ring-buffer refusal without its reason: ${o}"
# Positive controls: each one keeps a fallback OPEN that the cases above must not close by accident.
G="${TMP}/grb2"; gate_fixture "${G}"; touch "${G}/marker"; fx_auditd_image "${G}"
export FX_AUDITD_RUNNING=1 FX_AUSEARCH_RC=1 FX_AUSEARCH_ERR="${AS_EOPEN}"; : > "${G}/audit.log"; : > "${G}/audit.log.1"
o="$(gate_run "${G}" yes)"
gate_flipped "${G}" && ok "POSITIVE CONTROL: auditd running, ausearch untrusted, a clean readable audit.log (+ clean rotation) flips" \
    || bad "auditd running + clean readable audit.log did not flip (the audit.log fallback is closed by accident): ${o}"
G="${TMP}/grb3"; gate_fixture "${G}"; touch "${G}/marker"; fx_auditd_image "${G}"; export FX_AUDITD_RUNNING=1
o="$(gate_run "${G}" yes)"
gate_flipped "${G}" && ok "POSITIVE CONTROL: auditd running + ausearch's trusted '<no matches>' flips (the normal clean boot)" \
    || bad "the normal clean boot on an auditd image did not flip: ${o}"
G="${TMP}/grb4"; gate_fixture "${G}"; touch "${G}/marker"; fx_auditd_image "${G}"; export FX_AUDITD_RUNNING=1 FX_DMESG_OUT="${DMESG_HUG}"
o="$(gate_run "${G}" yes)"
gate_flipped "${G}" && bad "auditd running, ausearch clean, a denial only in dmesg: flipped (dmesg no longer ADDS denials): ${o}" \
    || ok "auditd running, ausearch clean, a denial only in dmesg: still blocks (dmesg still adds)"
gate_fixture "${TMP}/gavc-reset"

# ── D-run-scope: EVERY boot-path denial counts (#863 refute, blocker 2). The check
# used to match only container/kernel_t/init_t/hugmesh_* scontexts, so the 25 #852
# denials (NetworkManager_t, systemd_tmpfiles_t, local_login_t, udev_t) were all
# outside it and that boot would have FLIPPED. Records in the shapes they were
# measured in (ausearch, dmesg).
REC_NM='type=AVC msg=audit(1793853137.1:40): avc:  denied  { sys_admin } for  pid=812 comm="NetworkManager" capability=21  scontext=system_u:system_r:NetworkManager_t:s0 tcontext=system_u:system_r:NetworkManager_t:s0 tclass=capability permissive=1'
REC_TMPF='type=AVC msg=audit(1793853137.2:26): avc:  denied  { use } for  pid=1083 comm=systemd-tmpfile path=/dev/console scontext=system_u:system_r:systemd_tmpfiles_t:s0 tcontext=system_u:system_r:init_t:s0 tclass=fd permissive=1'
REC_LOGIN='type=AVC msg=audit(1793853137.3:51): avc:  denied  { search } for  pid=1502 comm="login" name="root" dev="sda2" ino=12 scontext=system_u:system_r:local_login_t:s0 tcontext=system_u:object_r:default_t:s0 tclass=dir permissive=1'
REC_UDEV='type=AVC msg=audit(1793853137.4:27): avc:  denied  { getattr } for  pid=1141 comm="udevadm" path="/run/netns" scontext=system_u:system_r:udev_t:s0 tcontext=system_u:object_r:nsfs_t:s0 tclass=file permissive=1'
REC_UAVC_DENY="type=USER_AVC msg=audit(1793853137.5:60): pid=700 uid=101 auid=4294967295 ses=4294967295 subj=system_u:system_r:system_dbusd_t:s0 msg='avc:  denied  { send_msg } for msgtype=method_call interface=org.freedesktop.DBus scontext=system_u:system_r:NetworkManager_t:s0 tcontext=system_u:system_r:system_dbusd_t:s0 tclass=dbus permissive=1 exe=\"/usr/bin/dbus-daemon\"'"
REC_UAVC_LOAD="type=USER_AVC msg=audit(1793853137.6:61): pid=700 uid=101 auid=4294967295 ses=4294967295 subj=system_u:system_r:system_dbusd_t:s0 msg='avc:  received policyload notice (seqno=2)  exe=\"/usr/bin/dbus-daemon\"'"
REC_GRANTED='type=AVC msg=audit(1793853137.7:62): avc:  granted  { read } for  pid=900 comm="x" scontext=system_u:system_r:hugmesh_vpn_runner_t:s0 tcontext=system_u:object_r:etc_t:s0 tclass=file'
DMESG_TMPF='[    3.21] audit: type=1400 audit(1793853120.1:5): avc:  denied  { write } for  pid=402 comm="systemd-tmpfile" name="/" dev="sda2" scontext=system_u:system_r:systemd_tmpfiles_t:s0 tcontext=system_u:object_r:root_t:s0 tclass=dir permissive=1'
fx_rec() { export FX_AUSEARCH_RC=0 FX_AUSEARCH_ERR='' FX_AUSEARCH_OUT="$1"; }
fx_nm()        { fx_rec "${REC_NM}"; }
fx_tmpfiles()  { fx_rec "${REC_TMPF}"; }
fx_login()     { fx_rec "${REC_LOGIN}"; }
fx_udev()      { fx_rec "${REC_UDEV}"; }
fx_uavc_deny() { fx_rec "${REC_UAVC_DENY}"; }
fx_dmesg_only() { export FX_DMESG_OUT="${DMESG_TMPF}"; }   # ausearch clean (<no matches>), the denial only in the ring buffer
fx_log_tmpf()  { export FX_AUSEARCH_BIN=/nonexistent/ausearch; printf '%s\n' "${REC_TMPF}" > "$1/audit.log"; }
gate_blocks "scope: a NetworkManager_t denial (outside the old domain list)" fx_nm
gate_blocks "scope: a systemd_tmpfiles_t denial (outside the old domain list)" fx_tmpfiles
gate_blocks "scope: a local_login_t denial (outside the old domain list)" fx_login
gate_blocks "scope: a udev_t denial (outside the old domain list)" fx_udev
gate_blocks "scope: a USER_AVC denial (dbus)" fx_uavc_deny
gate_blocks "scope: ausearch clean, the denial only in dmesg (early boot, dropped from the backlog)" fx_dmesg_only
gate_blocks "scope: no ausearch, a systemd_tmpfiles_t denial in audit.log" fx_log_tmpf
# Positive controls for the record filter: records that are NOT denials must not block.
G="${TMP}/gsc1"; gate_fixture "${G}"; touch "${G}/marker"; fx_rec "${REC_UAVC_LOAD}"
o="$(gate_run "${G}" yes)"
gate_flipped "${G}" && ok "POSITIVE CONTROL: a USER_AVC 'received policyload notice' (dbus, every boot) is not a denial: flips" \
    || bad "a policyload notice blocked the flip (the filter keys on record type, not on the decision): ${o}"
G="${TMP}/gsc2"; gate_fixture "${G}"; touch "${G}/marker"; fx_rec "${REC_GRANTED}"
o="$(gate_run "${G}" yes)"
gate_flipped "${G}" && ok "POSITIVE CONTROL: an 'avc: granted' (auditallow instrument) is not a denial: flips" \
    || bad "an avc: granted record blocked the flip: ${o}"
G="${TMP}/gsc3"; gate_fixture "${G}"; touch "${G}/marker"; fx_nm "${G}"
o="$(gate_run "${G}" yes)"
printf '%s' "${o}" | grep -F 'NetworkManager_t' >/dev/null \
    && ok "a blocked flip names the denial it blocked on" || bad "the gate blocked without showing the record: ${o}"
# The allow-list: empty today, and an empty list must not filter anything (`grep -vE ''`
# drops every line). A populated list filters only its own pattern.
grep -E "^AVC_ALLOW_ERE=''\$" "${SVC}" >/dev/null \
    && ok "the shipped allow-list is empty and a plain assignment (conf.d cannot widen it)" \
    || bad "the shipped AVC_ALLOW_ERE is not the empty plain assignment: $(grep -n 'AVC_ALLOW_ERE=' "${SVC}")"
G="${TMP}/gal1"; gate_fixture "${G}"; touch "${G}/marker"; fx_udev "${G}"; export FX_AVC_ALLOW_ERE='scontext=[^ ]*:udev_t:.* tcontext=[^ ]*:nsfs_t:'
o="$(gate_run "${G}" yes)"
gate_flipped "${G}" && ok "allow-list: a populated entry lets ITS record through (the mechanism works)" \
    || bad "allow-list: a matching entry did not let the record through: ${o}"
G="${TMP}/gal2"; gate_fixture "${G}"; touch "${G}/marker"; fx_rec "${REC_UDEV}"$'\n'"${REC_NM}"; export FX_AVC_ALLOW_ERE='scontext=[^ ]*:udev_t:.* tcontext=[^ ]*:nsfs_t:'
o="$(gate_run "${G}" yes)"
gate_flipped "${G}" && bad "allow-list: an entry for udev_t also let a NetworkManager_t denial through: ${o}" \
    || ok "allow-list: an entry for one record does not let another through"
G="${TMP}/gal3"; gate_fixture "${G}"; touch "${G}/marker"; fx_udev "${G}"; export FX_AVC_ALLOW_ERE=''
o="$(gate_run "${G}" yes)"
gate_flipped "${G}" && bad "allow-list: an EMPTY list let a denial through (grep -vE '' drops every line)" \
    || ok "allow-list: an empty list filters nothing"
gate_fixture "${TMP}/gavc-reset"

# ── E) the first-boot loader half in provision.sh ────────────────────────────
# The .pp land in the directory provision_selinux() knows about, but its
# pre-existing load is `if ! ls /etc/selinux/<type>/policy/policy.*` around a
# `semodule -B || semodule -i .../*.pp`. `-B` rebuilds from the module STORE, and
# a freshly installed .pp is not in the store until `-i` runs — so on an image
# whose store is already built, or where -B succeeds, our modules would never
# load. The explicit block must exist and must run BEFORE the relabel.
echo "-- E) provision.sh loads the manifest modules explicitly --"
if [ -f "${PROV}" ]; then
    grep -q 'BEGIN hugmesh node-policy load' "${PROV}" \
        && ok "provision.sh carries the explicit hugmesh node-policy load block" \
        || bad "provision.sh has NO explicit load — the .pp would depend on semodule -B"
    ld_ln="$(grep -n 'BEGIN hugmesh node-policy load' "${PROV}" | head -1 | cut -d: -f1)"
    rl_ln="$(grep -n 'Relabelling filesystem' "${PROV}" | head -1 | cut -d: -f1)"
    { [ -n "${ld_ln}" ] && [ -n "${rl_ln}" ] && [ "${ld_ln}" -lt "${rl_ln}" ]; } \
        && ok "the explicit load (line ${ld_ln}) runs BEFORE the relabel (line ${rl_ln})" \
        || bad "the explicit load does not precede the relabel (load=${ld_ln:-none} relabel=${rl_ln:-none})"
    sed -n "${ld_ln},${rl_ln}p" "${PROV}" | grep 'selinux-modules.list' >/dev/null \
        && ok "the explicit load is driven by the build-time manifest, not a blind glob" \
        || bad "the explicit load does not read /usr/share/hugmesh/selinux-modules.list"
    sed -n "${ld_ln},${rl_ln}p" "${PROV}" | grep -E 'semodule .*-i ' >/dev/null \
        && ok "the explicit load uses semodule -i (installs into the store)" \
        || bad "the explicit load does not call semodule -i"
    # ── the per-module visibility layer (issue #45) ───────────────────────────
    # The original block ran ONE batched `semodule -i ... 2>/dev/null || warn`,
    # so a failing module vanished: no reason, no per-module verdict, green run.
    # All four 2026-08-14 QEMU rows shipped base-policy-only nodes behind
    # exactly that warn. These assertions pin the layer that fixed it.
    blk="$(sed -n "${ld_ln},${rl_ln}p" "${PROV}")"
    # Comments are excluded: the block's own rationale QUOTES the old defective
    # spelling ("semodule -i ... 2>/dev/null || warn") and must not trip this.
    if printf '%s\n' "${blk}" | grep -v '^[[:space:]]*#' | grep -E 'semodule .*-i ' | grep '2>/dev/null' >/dev/null; then
        bad "a semodule -i in the load block still discards stderr to /dev/null — a failing module is invisible again"
    else
        printf '%s\n' "${blk}" | grep -E 'semodule -s "\$\{type\}" -i \$\{hm_mods\} 2>"' >/dev/null \
            && ok "the manifest load CAPTURES semodule stderr (per-batch, into the provision log)" \
            || bad "the manifest load no longer captures semodule stderr"
    fi
    printf '%s\n' "${blk}" | grep -E 'for hm_pp in \$\{hm_mods\}' >/dev/null \
        && ok "batch failure falls back to a per-module retry (isolates the offender, stderr per module)" \
        || bad "no per-module retry loop — a batch failure cannot name the offending module"
    # The WRITE itself (the > redirect), not any line that merely mentions the
    # file name — a warn string naming the path must not keep this green.
    { printf '%s\n' "${blk}" | grep -v '^[[:space:]]*#' | grep -E '> "\$\{STATE_DIR\}/selinux-modules.status"' >/dev/null \
      && printf '%s\n' "${blk}" | grep -v '^[[:space:]]*#' | grep -E 'semodule -s "\$\{type\}" -l' >/dev/null; } \
        && ok "per-module verdicts are derived from the STORE (semodule -l) and written machine-readably (selinux-modules.status)" \
        || bad "the machine-readable per-module status (selinux-modules.status, derived from semodule -l) is gone"
    # Non-comment lines only: the block's rationale comment NAMES the function,
    # and a grep that matches prose would survive the call being deleted.
    printf '%s\n' "${blk}" | grep -v '^[[:space:]]*#' | grep 'selinux_provision_failed' >/dev/null \
        && ok "a non-loaded manifest module records the selinux-load-failed marker (enforce-gate refuses on it)" \
        || bad "module-load failure no longer records the selinux-load-failed marker"
    # Matched pair: provision.sh writes selinux-modules.status, the QEMU
    # assertions read it. Either half alone is a silent regression.
    QASRT="${GEN}/tests/qemu/assertions.sh"
    { grep -q 'selinux-modules.status' "${PROV}" && grep -q 'selinux-modules.status' "${QASRT}" 2>/dev/null; } \
        && ok "selinux-modules.status is a matched pair (provision.sh writes, tests/qemu/assertions.sh asserts)" \
        || bad "selinux-modules.status halves diverged (provision=$(grep -c 'selinux-modules.status' "${PROV}"), assertions=$(grep -c 'selinux-modules.status' "${QASRT}" 2>/dev/null || echo 0))"
    # ── the first-boot postcondition + autorelabel semantics (issue #45 a/c) ──
    # /.autorelabel REQUESTS a relabel and is removed by whoever completes one.
    # provision_selinux() is the relabeler here, so it must CONSUME the flag on
    # success (it used to `touch` it unconditionally AFTER its own relabel, so
    # check_relabel_clean() could never pass on any provisioned node).
    grep -q 'rm -f /.autorelabel' "${PROV}" \
        && ok "a successful relabel CONSUMES /.autorelabel (standard request-flag semantics)" \
        || bad "provision.sh never clears /.autorelabel — check_relabel_clean() can never pass"
    # The hard postcondition: on a selinux-aware image, provisioning must end
    # with a policy actually loaded — defined AND called, not just defined.
    [ "$(grep -c 'selinux_policy_loaded' "${PROV}")" -ge 2 ] \
        && ok "provision.sh checks the policy-loaded postcondition (selinux_policy_loaded defined + called)" \
        || bad "provision.sh lost the selinux_policy_loaded postcondition"
    # The failure marker is a matched pair: provision.sh writes it, the
    # enforce-gate refuses on it. Either half alone is a silent regression.
    { grep -q 'selinux-load-failed' "${PROV}" && grep -q 'selinux-load-failed' "${SVC}"; } \
        && ok "selinux-load-failed marker is a matched pair (provision.sh writes, enforce-gate refuses)" \
        || bad "selinux-load-failed marker halves diverged (provision=$(grep -c 'selinux-load-failed' "${PROV}"), gate=$(grep -c 'selinux-load-failed' "${SVC}"))"
    # The build-time awareness marker is a matched pair too: the shared lib
    # writes /usr/share/hugmesh/selinux-built, provision_selinux() keys its
    # fail-open-vs-fail-visible split off it.
    { grep -q 'selinux-built' "${LIB}" && grep -q 'selinux-built' "${PROV}"; } \
        && ok "selinux-built marker is a matched pair (build lib writes, provision.sh detects)" \
        || bad "selinux-built marker halves diverged (lib=$(grep -c 'selinux-built' "${LIB}"), provision=$(grep -c 'selinux-built' "${PROV}"))"
else
    bad "provision.sh missing"; bad "(order)"; bad "(manifest-driven)"; bad "(semodule -i)"
    bad "(stderr capture)"; bad "(per-module retry)"; bad "(per-module status)"
    bad "(failure marker on non-loaded module)"; bad "(status matched pair)"
    bad "(autorelabel consumption)"; bad "(policy-loaded postcondition)"
    bad "(selinux-load-failed pair)"; bad "(selinux-built pair)"
fi

# ── E-root) provision.sh's FIRST-BOOT root login mapping, EXECUTED (#863 refute,
# blocker 3). The x86 and Frite builders map root in the store at build time; the
# other ARM images build their store at first boot, so provision_selinux() maps it
# there. Without it /root stays default_t and local_login_t is denied at every console
# login. semanage/selinux_provision_failed/log/warn are stubbed; the function runs as
# shipped, against a fixture /etc/selinux/<type>/seusers (path rewritten to a scratch root).
echo "-- E-root) provision_selinux's first-boot root login mapping, executed --"
PR="${TMP}/provroot"; mkdir -p "${PR}"
awk '/^selinux_map_root_login\(\) \{/{f=1} f{print} f&&/^}/{exit}' "${PROV}" | sed "s#/etc/selinux/#${PR}/etc/selinux/#g" > "${PR}/fn.sh"
if ! grep -q 'semanage login' "${PR}/fn.sh"; then
    bad "E-root: could not cut selinux_map_root_login() out of provision.sh"
else
    # prov_rootmap <case> <aware> <seusers content|ABSENT> <semanage: ok|fail|noop|absent> -> rc; outputs in ${PR}/<case>/
    prov_rootmap() {
        local d="${PR}/$1"; rm -rf "${d}"; mkdir -p "${d}/etc/selinux/mcs"
        [ "$3" = ABSENT ] || printf '%b' "$3" > "${d}/etc/selinux/mcs/seusers"
        sed "s#${PR}/etc/selinux/#${d}/etc/selinux/#g" "${PR}/fn.sh" > "${d}/fn.sh"
        ( log()  { echo "log: $*"; }; warn() { echo "warn: $*"; }
          selinux_provision_failed() { echo "FAILED-MARKER: $*" >> "${d}/marker"; }
          have() { [ "$1" = semanage ] && [ "${SEM}" != absent ]; }
          semanage() { echo "semanage $*" >> "${d}/calls"
                       case "${SEM}" in
                           ok)   printf 'root:%s:%s\n' "$6" "$8" >> "${d}/etc/selinux/mcs/seusers"; return 0 ;;
                           noop) return 0 ;;
                           *)    echo "ValueError: Could not add login mapping for root" >&2; return 1 ;;
                       esac; }
          SEM="$4"; . "${d}/fn.sh"; selinux_map_root_login mcs "$2" ) > "${d}/out" 2>&1
    }
    SEU='__default__:user_u:s0\nsystem_u:system_u:s0-s0:c0.c1023\n'
    prov_rootmap map 1 "${SEU}" ok; rc=$?
    grep -E '^semanage login -S mcs -a -s user_u -r s0 root$' "${PR}/map/calls" >/dev/null && grep -q '^root:user_u:s0$' "${PR}/map/etc/selinux/mcs/seusers" \
        && [ ! -e "${PR}/map/marker" ] && [ "${rc}" = 0 ] \
        && ok "E-root: an unmapped store gets 'semanage login -a -s <__default__ user> -r <its range> root', postcondition read back" \
        || bad "E-root: mapping did not happen: rc=${rc} calls=$(cat "${PR}/map/calls" 2>/dev/null) out=$(cat "${PR}/map/out")"
    prov_rootmap already 1 "root:staff_u:s0\n${SEU}" ok; rc=$?
    [ ! -e "${PR}/already/calls" ] && [ ! -e "${PR}/already/marker" ] && grep -q 'already mapped' "${PR}/already/out" \
        && ok "E-root: an existing root: line (x86/Frite build-time mapping) is left alone — no semanage call" \
        || bad "E-root: re-mapped an already-mapped root: $(cat "${PR}/already/calls" 2>/dev/null)"
    prov_rootmap nosem 1 "${SEU}" absent
    grep -q 'FAILED-MARKER: root login mapping: no semanage' "${PR}/nosem/marker" 2>/dev/null \
        && ok "E-root: selinux-aware image with no semanage -> the selinux-load-failed marker (the gate refuses to flip)" \
        || bad "E-root: no semanage on an aware image was not recorded: $(cat "${PR}/nosem/out")"
    prov_rootmap semfail 1 "${SEU}" fail
    grep -q 'FAILED-MARKER: root login mapping: semanage login failed: ValueError' "${PR}/semfail/marker" 2>/dev/null \
        && ok "E-root: semanage failing -> recorded with semanage's own words" \
        || bad "E-root: a failing semanage was not recorded: $(cat "${PR}/semfail/out")"
    prov_rootmap semnoop 1 "${SEU}" noop
    grep -q "FAILED-MARKER: root login mapping: .*still has no 'root:user_u:' line" "${PR}/semnoop/marker" 2>/dev/null \
        && ok "E-root: semanage exits 0 but writes nothing -> the read-back postcondition records it (exit status is not trusted)" \
        || bad "E-root: a no-op semanage passed: $(cat "${PR}/semnoop/out")"
    prov_rootmap noseusers 1 ABSENT ok
    grep -q 'FAILED-MARKER: root login mapping: .*seusers missing' "${PR}/noseusers/marker" 2>/dev/null \
        && ok "E-root: no seusers in the store -> recorded" || bad "E-root: missing seusers not recorded: $(cat "${PR}/noseusers/out")"
    prov_rootmap unaware 0 "${SEU}" absent
    [ ! -e "${PR}/unaware/marker" ] && grep -q 'warn: SELinux: root login mapping: no semanage' "${PR}/unaware/out" \
        && ok "E-root: on an image never built selinux-aware it only warns (no marker), like the rest of provision_selinux" \
        || bad "E-root: unaware image: marker=$([ -e "${PR}/unaware/marker" ] && echo y || echo n) out=$(cat "${PR}/unaware/out")"
fi

# ── F) the store is now populated AT BUILD TIME (#503) ───────────────────────
# slx_stage_node_policy still only compiles + stages the .pp; the x86 builder then
# installs them into the store (slx_store_install_modules) BEFORE labelling, so a
# live ISO / a no-KEYS install / an UNAFFILIATED client carries the hugmesh modules
# and labels without ever reaching provision_selinux(). Execution coverage of the
# new functions lives in tests/scripts/test-selinux-sysroot-labels.sh; this pins the
# contract between the two halves.
echo "-- F) store populated at build time --"
X86B="${GEN}/build-x86-host-stage4.sh"
st_ln="$(grep -n '^slx_stage_node_policy "\${SYSROOT}"' "${X86B}" | head -1 | cut -d: -f1)"
in_ln="$(grep -n '^slx_store_install_modules "\${SYSROOT}"' "${X86B}" | head -1 | cut -d: -f1)"
{ [ -n "${st_ln}" ] && [ -n "${in_ln}" ] && [ "${st_ln}" -lt "${in_ln}" ]; } \
    && ok "x86: the build-time store install (line ${in_ln}) follows the compile/stage step (line ${st_ln})" \
    || bad "x86: slx_store_install_modules missing or before slx_stage_node_policy (stage=${st_ln:-none} install=${in_ln:-none})"
grep -q "builder now installs them into the \${type} store at build time" "${LIB}" \
    && ok "slx_stage_node_policy's closing message names the build-time store install (no stale 'first boot loads them')" \
    || bad "slx_stage_node_policy still says only first boot loads the modules"
grep -q 'selinux-modules.build-status' "${LIB}" && grep -q 'selinux-modules.build-status' "${GEN}/tests/qemu/assertions.sh" \
    && ok "selinux-modules.build-status is a matched pair (lib writes it, the QEMU assertions fall back to it without KEYS)" \
    || bad "selinux-modules.build-status halves diverged"
# Same '<module> loaded|failed' grammar as provision's status file, so the one
# assertion reads either.
grep -q 'echo "${m} loaded"' "${LIB}" && grep -q 'echo "${m} failed"' "${LIB}" \
    && ok "build-status uses provision's '<module> loaded|failed' format" \
    || bad "build-status format diverged from selinux-modules.status"

echo "== selinux-policy-install: ${P} passed, ${F} failed =="
[ "${F}" -eq 0 ]
