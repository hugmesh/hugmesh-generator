#!/usr/bin/env bash
# _selinux-policy-lib.sh — SOURCED helper: compile the editable node-policy
# modules in specs/selinux/ into .pp ON THE X86 BUILD HOST and install them into
# the TARGET sysroot's policy store, then ship the (DEFAULT-OFF) enforce-gate
# service. Sourced by all ten stage4 builders; one call site each.
#
# WHY THIS EXISTS — THE MODULES WERE BAKED IN SOURCE AND LOADED BY NOBODY.
# specs/selinux/ carries 9 refpolicy modules (7 hugmesh host domains + the 2 k8s
# exemplars) and, before this lib, NOTHING compiled or installed them:
#   git grep 'specs/selinux' -- 'build-*.sh'   =>   no hits.
# Most of the first-boot half has existed the whole time — provision_selinux()
# (specs/etc/keys-provision/provision.sh) runs as the LAST provisioning step,
# builds/loads the policy store and then relabels.
#
# BUT ITS EXISTING LOAD DOES NOT COVER US, AND THIS LIB DOES NOT PRETEND IT DOES.
# The pre-existing block is guarded by `if ! ls /etc/selinux/<type>/policy/policy.*`
# and, inside it, tries `semodule -B` FIRST with `semodule -i .../*.pp` only as a
# fallback. `-B` rebuilds the policy from the module STORE; the .pp this lib
# installs into /usr/share/selinux/<type>/ are PACKAGE files that are not in the
# store until `semodule -i` runs. So on any image whose policy store is already
# built (a native x86 merge, or a cross merge whose sec-policy postinst ran the
# host semodule with `-p ${SYSROOT} -n`), or on any image where `-B` simply
# succeeds, the hugmesh modules would never be loaded. provision_selinux()
# therefore carries a small explicit block — delimited by
# `BEGIN/END hugmesh node-policy load` — that installs exactly the modules THIS
# build recorded in /usr/share/hugmesh/selinux-modules.list, before the relabel.
# Search for that sentinel; the two halves are a matched pair.
#
# WHY NEVER ON THE TARGET. checkmodule/semodule_package/m4 are x86 BUILD-host
# binaries; an aarch64 image cannot run them, and the cross sysroot carries no
# guarantee of the refpolicy devel tree being usable in place. This is the SAME
# reason sec-policy/selinux-base builds base.pp on the build host and defers only
# the LOAD to first boot (see the comment at build-rpi5-stage4.sh:2976-2985).
# Every compile below runs with PREFIX/BINDIR pinned to the HOST /usr, so the
# refpolicy Makefile can never reach for a target binary.
#
# WHY THE HEADER TREE COMES FROM THE SYSROOT, NOT THE HOST.
# docs/selinux-module-loading.md's step (b) says to use the build host's
# /usr/share/selinux/devel/Makefile "installed by sec-policy/selinux-base on the
# BUILD host" — that is wrong twice over. (1) sec-policy/* appears NOWHERE in
# Dockerfile.build (which emerges only checkpolicy, semodule-utils, m4,
# libselinux, policycoreutils), so no refpolicy headers exist on the build host
# at all. (2) `/usr/share/selinux/devel` is the FEDORA layout; Gentoo's
# selinux-base installs the module-build headers per POLICY_TYPE under
# /usr/share/selinux/<type>/include and puts NOTHING but doc/policy.xml in
# devel/ — see the block above slx_header_dir() for the ebuild/refpolicy cites.
# The headers ARE merged into the target sysroot, and they are pure
# arch-independent m4/make text. So: SYSROOT headers + HOST binaries. Using the
# sysroot's headers is also strictly more correct — the modules are then compiled
# against the refpolicy version the image will actually load them into.
#
# MANDATORY vs CONDITIONAL MODULES (the honest split).
# The hugmesh_* modules (all but hugmesh_tor, below) call only BASE refpolicy
# interfaces (auth_/corecmd_/corenet_/dev_/files_/fs_/init_/kernel_/logging_/
# modutils_/storage_/sysnet_ plus the *_pattern macros), all shipped by
# sec-policy/selinux-base — so wherever the header tree exists they MUST compile,
# and a failure is a real defect: hard fail. hugmesh_bootpath also names snort,
# kubelet, dockerd, cron, tmpfiles, hwclock and entropyd domains, but only inside
# optional_policy blocks, which are dropped at link time on an image without them.
# localpath_provisioner and otel_collector call container_domain_template /
# kubernetes_container / container_list_log_dirs / container_search_logs, which
# come from the CONTAINER policy headers (sec-policy/selinux-container) that only
# cluster-node images pull in. On a desktop/client image those headers are
# absent, so those two are CONDITIONAL: compiled when the headers are there,
# recorded as skipped-WITH-REASON when they are not. They are never silently
# dropped — the reason lands in the on-image manifest and in the build log.
#
# THE MANIFEST IS THE CONTRACT. Everything installed is listed in
# /usr/share/hugmesh/selinux-modules.list inside the image, and
# specs/etc/init.d/selinux-enforce-gate's check_modules() reads exactly that
# file. The gate can therefore never demand a module this image never built, and
# can never pass while one it did build failed to load.
#
# ARMED PER IMAGE TYPE. This lib installs policy and ships the enforce-gate
# service. Whether the gate is ARMED (linked into the default runlevel, conf.d
# SELINUX_ENFORCE_GATE="yes") is decided per image type in
# specs/selinux/enforce-gate.image-types, which the builder selects with
# HUGMESH_SELINUX_IMAGE_TYPE=<platform>:<role>. An armed node still boots
# permissive; the gate flips it to enforcing only on a later boot once its own
# checks pass, so an image that still logs AVCs stays permissive. Some .te rules
# still carry '# INFERRED-WIDE: narrow after QEMU enforcing AVC pass'.
# HUGMESH_SELINUX_ENFORCE_GATE=0|1 overrides the table for one build.
#
# The COMPILE half (slx_stage_node_policy) is pure host-side shell: no emerge, no
# chroot, no network. The BUILD-TIME LABELS half at the bottom of this file
# (#503: store install, config, setfiles, gates) chroots into an x86 sysroot to run
# the image's own semodule/setfiles/matchpathcon, and writes security.* xattrs, so
# it needs root with CAP_SYS_ADMIN (the --privileged builder container).

# ── knobs (env only — deliberately NOT builder CLI flags) ────────────────────
# HUGMESH_SELINUX_MODULES=0        skip the whole step (deliberate operator
#                                  choice, loudly logged; mirrors --skip-kernel's
#                                  "kernel-less output is a choice" posture).
# HUGMESH_SELINUX_IMAGE_TYPE=<platform>:<role>
#                                  set by every builder; picks the enforce-gate
#                                  default from specs/selinux/enforce-gate.image-types.
#                                  Unset = an unclassified call: shipped but inert.
# HUGMESH_SELINUX_ENFORCE_GATE=0|1 override that default for one build
#                                  (0 = shipped but inert, 1 = armed).
# HUGMESH_SELINUX_TYPE=<name>      override the policy-store type dir
#                                  (default: autodetected, else mcs).

_slx_say()  { echo "[selinux-policy] $*"; }
_slx_fail() { echo "[selinux-policy] FATAL: $*" >&2; }

# ── slx_policy_type <sysroot> → the policy-store type dir name ───────────────
# provision_selinux() defaults type=mcs (provision.sh:2548) and the enforce-gate
# hardcodes TYPE=mcs, so mcs is the fallback. But sec-policy/selinux-base installs
# base.pp under whatever POLICY_TYPES the profile picked, so prefer the type dir
# the sysroot ACTUALLY has — installing next to base.pp is what makes
# `semodule -i /usr/share/selinux/${type}/*.pp` pick our modules up.
slx_policy_type() {
    local sysroot="${1:?slx_policy_type: sysroot required}" d
    if [ -n "${HUGMESH_SELINUX_TYPE:-}" ]; then printf '%s' "${HUGMESH_SELINUX_TYPE}"; return 0; fi
    for d in "${sysroot}"/usr/share/selinux/*/; do
        [ -f "${d}base.pp" ] || continue
        d="${d%/}"; printf '%s' "${d##*/}"; return 0
    done
    printf 'mcs'
}

# ── WHERE THE REFPOLICY MODULE-BUILD HEADERS REALLY ARE ──────────────────────
# refpolicy's `make install-headers` — which sec-policy/selinux-base runs
# verbatim (`emake DESTDIR="${D}" install-headers`,
# /var/db/repos/gentoo/sec-policy/selinux-base/selinux-base-2.20260616_p1.ebuild:134)
# — installs the module-build headers to
#     $(prefix)/share/selinux/$(NAME)/include        [refpolicy Makefile:191-193]
# and drops support/Makefile.devel in AS the module Makefile:
#     $(INSTALL) -m 644 $(support)/Makefile.devel $(headerdir)/Makefile   [:615]
# next to build.conf (:601-614), support/*.spt (:592-596) and the per-layer .if
# trees (:597-600). So on a POLICY_TYPES="mcs" image — and every one of the ten
# specs-*/portage/make.conf.tmpl sets exactly POLICY_TYPES="mcs" — the tree is
#     <sysroot>/usr/share/selinux/mcs/include/{Makefile,build.conf,support/…}
#
# IT IS **NOT** <sysroot>/usr/share/selinux/devel. That is the FEDORA
# selinux-policy-devel convention. The only thing Gentoo ever puts there is
# doc/policy.xml (same ebuild, :147-148 `insinto /usr/share/selinux/devel;` /
# `doins doc/policy.xml;`) — corroborated by
# `grep -rn 'share/selinux/devel' /var/db/repos/gentoo --include=*.ebuild
#  --include=*.eclass`, which returns that insinto and an app-crypt/adcli comment
# noting the Fedora path does not exist on Gentoo, and nothing else. An earlier
# revision of this lib probed only devel/{Makefile,include}; on a real Gentoo
# sysroot that can never match, so every builder's `|| exit 1` fired at the very
# end of the build. That is the bug this block exists to prevent recurring.
#
# The Fedora layout (devel/Makefile + devel/include/) is still accepted, second,
# so a Fedora-ish build host keeps working.

# ── slx_devel_makefile <headerdir> → the refpolicy module Makefile to use ────
# refpolicy install-headers puts it INSIDE the header dir; Fedora's
# selinux-policy-devel puts it one level up, next to include/. Both, in order.
slx_devel_makefile() {
    local h="${1:?slx_devel_makefile: headerdir required}"
    [ -f "${h}/Makefile" ] && { printf '%s' "${h}/Makefile"; return 0; }
    if [ "${h%/include}" != "${h}" ] && [ -f "${h%/include}/Makefile" ]; then
        printf '%s' "${h%/include}/Makefile"; return 0
    fi
    return 1
}

# A candidate is usable only if it can actually drive support/Makefile.devel:
# that Makefile does `include $(HEADERDIR)/build.conf` (unconditional — a missing
# build.conf is a hard make error) and `m4support = $(wildcard
# $(HEADERDIR)/support/*.spt)`, and we need a Makefile to point `make -f` at.
_slx_headerdir_ok() {
    local h="${1:?}"
    [ -f "${h}/build.conf" ] || return 1
    [ -d "${h}/support" ]    || return 1
    slx_devel_makefile "${h}" >/dev/null || return 1
    return 0
}

# ── slx_header_dir <sysroot> [<type>] → HEADERDIR to compile against ─────────
# SYSROOT first (right refpolicy version, and the headers are arch-independent
# m4/make text), host second. Prints the HEADERDIR; prints nothing and returns 1
# when no usable tree exists — the caller decides. Every path tried is left in
# _SLX_HEADER_CANDIDATES so the failure message can be specific.
_SLX_HEADER_CANDIDATES=()
slx_header_dir() {
    local sysroot="${1:?slx_header_dir: sysroot required}" type="${2:-}" root h
    _SLX_HEADER_CANDIDATES=()
    for root in "${sysroot}" ""; do
        [ -n "${type}" ] && _SLX_HEADER_CANDIDATES+=("${root}/usr/share/selinux/${type}/include")
        for h in "${root}"/usr/share/selinux/*/include; do _SLX_HEADER_CANDIDATES+=("${h}"); done
        _SLX_HEADER_CANDIDATES+=("${root}/usr/share/selinux/devel/include" "${root}/usr/share/selinux/devel")
    done
    for h in "${_SLX_HEADER_CANDIDATES[@]}"; do
        _slx_headerdir_ok "${h}" && { printf '%s' "${h}"; return 0; }
    done
    return 1
}

# ── slx_name_of / slx_sharedir_of <headerdir> ────────────────────────────────
# support/Makefile.devel computes HEADERDIR ?= $(SHAREDIR)/$(NAME)/include, so
# NAME/SHAREDIR are the inverse of the header path. They matter because that
# Makefile's default for NAME is
#     NAME ?= $(strip $(shell $(AWK) -F= '/^SELINUXTYPE/{ print $$2 }' /etc/selinux/config))
# i.e. it reads the BUILD HOST's /etc/selinux/config — a file the builder
# container does not have. Passing NAME (and SHAREDIR, and HEADERDIR) explicitly
# is exactly what Gentoo's own module recipe does:
#     emake NAME=$1 SHAREDIR="${ESYSROOT}"/usr/share/selinux
#     (/var/db/repos/gentoo/eclass/selinux-policy-2.eclass:282)
slx_name_of()     { local h="${1:?}"; h="${h%/include}"; printf '%s' "${h##*/}"; }
slx_sharedir_of() { local h="${1:?}"; h="${h%/include}"; printf '%s' "${h%/*}"; }

# ── slx_have_interface <headerdir> <name> → 0 iff the tree defines it ────────
# refpolicy declares interfaces/templates as `interface(`name',...)` /
# `template(`name',...)` inside the .if files, which install-headers copies to
# $(headerdir)/<layer>/*.if. Used to decide whether a CONDITIONAL module's
# prerequisites are present in THIS sysroot.
slx_have_interface() {
    local hdr="${1:?}" name="${2:?}"
    grep -rqE "^[[:space:]]*(interface|template)\(\`${name}'" "${hdr}" 2>/dev/null
}

# ── slx_module_deps <name> → the upstream policy MODULES it needs loaded ─────
#
# WHY THIS IS A STORE CHECK AND NOT A HEADER CHECK.
# This used to gate on an INTERFACE being present in the refpolicy headers
# (`container_domain_template`). That test is close to vacuous:
# sec-policy/selinux-base installs the WHOLE refpolicy include tree, so every
# services/*.if is on disk no matter which .pp modules the image actually
# merged. A module therefore COMPILED happily and then could not LOAD, because
# the types its interfaces expand to live in a .pp that was never installed.
#
# Measured on hugmesh-x86-amd64-pki-test-20260814T112817Z, booted:
#   FAIL hugmesh_tor            :: Failed to resolve typeattributeset ... cil:11
#   FAIL localpath_provisioner  :: Failed to resolve typeattributeset ... cil:20
#   FAIL otel_collector         :: Failed to resolve typeattributeset ... cil:20
# The image had services/kubernetes.if (from selinux-base) but no kubernetes.pp,
# so `kubernetes_container()` expanded to the attribute kubernetes_container_domain
# that nothing defines. hugmesh_tor requires tor_t and no tor.pp was merged.
#
# That is not a cosmetic failure. specs/etc/init.d/selinux-enforce-gate's
# check_modules() requires EVERY module named in the on-image manifest to be
# loaded, so three unloadable modules meant the gate could never flip — setting
# HUGMESH_SELINUX_ENFORCE_GATE=1 would have shipped an image that refuses to go
# enforcing on every boot, silently. See issue #45.
#
# Gating on the STORE fixes both halves: a module whose dependency is absent is
# SKIPPED (so the manifest never names it, so check_modules() never demands it),
# and a module that IS installed is one whose dependencies are provably present.
#
# The map is explicit rather than derived from the .te: a reviewer can see the
# whole conditional surface at once, and a wrong entry fails loudly at build
# time instead of at first boot.
_SLX_MODULE_DEPS=(
    "localpath_provisioner:container kubernetes"   # container_domain_template + kubernetes_container
    "otel_collector:container kubernetes"          # ditto, plus container_log_t
    "hugmesh_tor:tor"                              # require { type tor_t; tor_var_lib_t; tor_etc_t; }
)

# slx_module_deps <name> -> space-separated upstream module names ("" if none)
slx_module_deps() {
    local n="${1:?}" e
    for e in "${_SLX_MODULE_DEPS[@]}"; do
        [ "${e%%:*}" = "${n}" ] && { printf '%s' "${e#*:}"; return 0; }
    done
    printf ''
}

# slx_missing_deps <name> <store> -> space-separated deps whose .pp is NOT in the store
slx_missing_deps() {
    local n="${1:?}" store="${2:?}" d missing=""
    for d in $(slx_module_deps "${n}"); do
        [ -f "${store}/${d}.pp" ] || missing="${missing}${missing:+ }${d}"
    done
    printf '%s' "${missing}"
}

# Retained: a module with ANY declared dependency is conditional by definition.
slx_module_is_conditional() {
    local n="${1:?}"
    [ -n "$(slx_module_deps "${n}")" ]
}

# ── slx_compile_module <work> <name> <headerdir> ─────────────────────────────
# One refpolicy module -> <name>.pp, in <work>, using the HOST toolchain.
# Every variable support/Makefile.devel would otherwise resolve against the BUILD
# HOST is pinned here:
#   NAME      — else `awk … /etc/selinux/config` on the build host (absent).
#   SHAREDIR  — else /usr/share/selinux, i.e. the host's store.
#   HEADERDIR — the sysroot header tree we located; also what `include
#               $(HEADERDIR)/build.conf` and $(wildcard $(HEADERDIR)/support/*.spt)
#               resolve against.
#   PREFIX/BINDIR/SBINDIR — pinned to the host /usr so $(BINDIR)/checkmodule and
#               $(BINDIR)/semodule_package can only ever resolve to the x86
#               build-host binaries, never an aarch64 target binary, even though
#               HEADERDIR points into the sysroot.
slx_compile_module() {
    local work="${1:?}" name="${2:?}" hdr="${3:?}" mk
    mk="$(slx_devel_makefile "${hdr}")" || {
        _slx_fail "no refpolicy module Makefile for header tree ${hdr}"; return 1; }
    make -C "${work}" -f "${mk}" \
        NAME="$(slx_name_of "${hdr}")" \
        SHAREDIR="$(slx_sharedir_of "${hdr}")" \
        HEADERDIR="${hdr}" \
        PREFIX=/usr BINDIR=/usr/bin SBINDIR=/usr/sbin \
        "${name}.pp"
}

# ── slx_mark_selinux_built <sysroot> [<detail>] ──────────────────────────────
# BUILD-TIME MARKER: /usr/share/hugmesh/selinux-built states "this image was
# built with selinux-aware userland — first boot MUST end with a loaded
# policy". provision_selinux() keys its hard postcondition off this file (with
# base.pp presence as the fallback for images that predate it): on a marked
# image the old fail-open seams ('[ -d /etc/selinux ] || return 0',
# '2>/dev/null || warn') no longer let a broken SELinux userland provision
# "normally" — they record /var/lib/keys-provision/selinux-load-failed, which
# /etc/init.d/selinux-enforce-gate refuses on. Written ONLY when the sysroot
# really carries a base policy to load (base.pp), so a deliberately
# non-SELinux image is never held to a postcondition it cannot meet.
# Content is DETERMINISTIC (no timestamps): re-runs must be byte-identical.
# ── slx_init_can_load_policy <sysroot> ───────────────────────────────────────
# Shipping policy an image can never LOAD is worse than shipping none: every
# process then runs as the initial SID `kernel`, nothing transitions, and the
# node looks selinux-aware while confining nothing.
#
# Measured on hugmesh-x86-amd64-pki-test-20260814T112817Z, booted:
#   cat /proc/self/attr/current      ->  kernel        (a bare initial SID)
#   load_policy; new process context ->  system_u:system_r:kernel_t:s0
#   ldd /sbin/openrc | grep -c selinux -> 0
#   grep -rl selinux /lib/rc/sh/       -> (nothing)
# i.e. OpenRC was built WITHOUT USE=selinux, so nothing ever calls load_policy,
# so no policy is loaded at boot. That one fact explains the whole cascade: it is
# also why setfiles wrote the literal string "kernel" as every file label (with
# no policy loaded it cannot map a context), and therefore why no domain
# transition could occur even after the modules and .fc rules were fixed.
#
# That image predates #44, which bound the hardened/selinux profile and is what
# makes USE=selinux apply at all — so this is expected THERE and must never come
# back silently.
#
# Returns: 0 = something will load policy, 1 = positively will not, 2 = unknown.
slx_init_can_load_policy() {
    local sysroot="${1:?}" use found=0
    for use in "${sysroot}"/var/db/pkg/sys-apps/openrc-*/USE; do
        [ -f "${use}" ] || continue
        found=1
        grep -qw selinux "${use}" && return 0
    done
    # An initramfs or a hand-rolled service may call load_policy instead.
    grep -rqs load_policy "${sysroot}/lib/rc/sh" "${sysroot}/etc/init.d" 2>/dev/null && return 0
    [ "${found}" = 1 ] && return 1
    return 2
}

slx_mark_selinux_built() {
    local sysroot="${1:?slx_mark_selinux_built: sysroot required}" detail="${2:-}" type
    type="$(slx_policy_type "${sysroot}")"
    if [ ! -f "${sysroot}/usr/share/selinux/${type}/base.pp" ]; then
        _slx_say "NOT marking selinux-built: no ${type}/base.pp in the sysroot — not a selinux-aware image, first boot stays fail-open"
        return 0
    fi
    slx_init_can_load_policy "${sysroot}"
    case "$?" in
        0) : ;;
        1) _slx_fail "this image ships SELinux policy that NOTHING WILL LOAD."
           _slx_fail "  sys-apps/openrc was merged without USE=selinux and no init path calls"
           _slx_fail "  load_policy, so the kernel boots with no policy: every process stays in"
           _slx_fail "  the initial SID 'kernel', nothing transitions, and file relabelling"
           _slx_fail "  writes 'kernel' as every label because contexts cannot be mapped."
           _slx_fail "  The node would look selinux-aware and confine nothing."
           _slx_fail "  Fix the profile binding (see PR #44) so USE=selinux applies to openrc."
           return 1 ;;
        *) _slx_say "WARN: cannot tell whether this image's init loads policy (no openrc USE record)." ;;
    esac
    install -d -m 0755 "${sysroot}/usr/share/hugmesh" || { _slx_fail "cannot create ${sysroot}/usr/share/hugmesh"; return 1; }
    {
        echo "# This image was built with selinux-aware userland (base.pp present at build time)."
        echo "# Written by scripts/_selinux-policy-lib.sh. provision_selinux() (keys-provision)"
        echo "# treats a first boot that ends WITHOUT a loaded policy as a FAILURE on this image:"
        echo "# it records /var/lib/keys-provision/selinux-load-failed, and"
        echo "# /etc/init.d/selinux-enforce-gate refuses to flip to enforcing while that exists."
        echo "type=${type}"
        [ -n "${detail}" ] && echo "${detail}"
    } > "${sysroot}/usr/share/hugmesh/selinux-built"
    chmod 0644 "${sysroot}/usr/share/hugmesh/selinux-built"
}

# ── A MODULE WHOSE ENTRYPOINTS THE IMAGE DOES NOT SHIP CONFINES NOTHING ───────
# A hugmesh_* domain is entered by exec'ing its entrypoint, a /usr/bin|/usr/sbin
# binary labelled hugmesh_*_exec_t in the module's .fc. Not every role ships
# them: --unaffiliated (standalone-unaffiliated) skips the whole mesh-platform
# bake in build-x86-host-stage4.sh, and no x86 role ships hugmesh-vpn-runner or
# hugmesh-vpn-reconcile. Listing such a module in the manifest put a domain on
# the image that nothing can enter, and slx_write_probe_table then refused to
# pack: "the manifest lists hugmesh modules but no hugmesh entrypoint is
# labellable" (a standalone-unaffiliated x86 build, 2026-11-10, after ~13.5 h).
# slx_stage_node_policy therefore skips a module when its .fc declares at least
# one entrypoint and the sysroot ships none of them (either spelling: builders
# copy into /usr/sbin, which is a real directory where usr is not merged). The
# skip is recorded in the manifest with its reason, like the dependency skips.
# A module that declares NO entrypoint (hugmesh_bootpath: boot-path grants and
# the /run/hugmesh label) is installed on every role, as before.

# slx_module_entrypoints <fc> -> the literal /usr/bin and /usr/sbin paths the .fc
# types hugmesh_*_exec_t, one per line. bin_t helpers (hugmesh-vpn-mark,
# hugmesh-tor-ingress-admit) are not entrypoints: no domain is entered through them.
slx_module_entrypoints() {
    local fc="${1:?slx_module_entrypoints: fc required}"
    [ -r "${fc}" ] || return 0
    awk '$1 ~ /^\/usr\/s?bin\/[A-Za-z0-9._-]+$/ && $2 == "--" &&
         $3 ~ /^gen_context\(system_u:object_r:hugmesh_[a-z0-9_]+_exec_t,/ { print $1 }' "${fc}"
}

# slx_ships_entrypoint <sysroot> <fc> -> 0 iff the sysroot carries at least one of
# the .fc's entrypoints (a file, or a link: usrmerge makes /usr/sbin one).
slx_ships_entrypoint() {
    local sysroot="${1:?}" fc="${2:?}" p
    while read -r p; do
        [ -n "${p}" ] || continue
        if [ -e "${sysroot}${p}" ] || [ -L "${sysroot}${p}" ]; then return 0; fi
    done < <(slx_module_entrypoints "${fc}")
    return 1
}

# slx_required_by <dir> <module> <kept module...> -> the first kept module whose
# .te names a type <module>.te declares ("" when none). hugmesh_domain_reconcile,
# hugmesh_node_storage, hugmesh_policy_sync and hugmesh_device_registry_sync all
# `require` hugmesh_authkeys_cache_t, so hugmesh_authkeys must stay installed
# wherever one of them does, entrypoint or not, or that module cannot load.
# Declarations are the column-0 `type <name>;` lines; requires are indented.
slx_required_by() {
    local dir="${1:?}" mod="${2:?}" types k
    shift 2
    types="$(awk '/^type[[:space:]]+[A-Za-z0-9_]+/ { t = $2; sub(/[;,].*/, "", t); print t }' "${dir}/${mod}.te")"
    [ -n "${types}" ] || return 0
    for k in "$@"; do
        [ "${k}" = "${mod}" ] && continue
        # grep without -q reads to EOF: no SIGPIPE under the builders' pipefail.
        if sed 's/#.*//' "${dir}/${k}.te" | grep -wF -- "${types}" >/dev/null; then
            printf '%s' "${k}"; return 0
        fi
    done
}

# ── slx_stage_node_policy <sysroot> <shared_specs> ───────────────────────────
# THE ONE CALL SITE. Compiles every specs/selinux module the sysroot can support,
# installs the .pp into the policy store provision_selinux() already loads,
# writes the on-image manifest, and ships the DEFAULT-OFF enforce-gate.
# Idempotent: re-running overwrites in place and rewrites the manifest.
# Returns non-zero (having said why) on any real failure; the builder wraps this
# with `|| { err ...; exit 1; }` so a half-populated store can never ship.
slx_stage_node_policy() {
    local sysroot="${1:?slx_stage_node_policy: sysroot required}"
    local shared_specs="${2:?slx_stage_node_policy: shared_specs required}"
    local src="${shared_specs}/selinux"

    if [ "${HUGMESH_SELINUX_MODULES:-1}" = "0" ]; then
        _slx_say "SKIPPED by HUGMESH_SELINUX_MODULES=0 — this image ships NO hugmesh node policy."
        _slx_say "  The node still boots permissive with only the distro base policy loaded."
        # Still selinux-aware when base.pp exists: the DISTRO policy must load
        # at first boot even with the hugmesh modules deliberately omitted.
        slx_mark_selinux_built "${sysroot}" "node_modules=0 (HUGMESH_SELINUX_MODULES=0)"
        return 0
    fi

    [ -d "${src}" ] || { _slx_fail "policy source dir missing: ${src}"; return 1; }
    [ -d "${sysroot}" ] || { _slx_fail "sysroot missing: ${sysroot}"; return 1; }

    # INVARIANT: every .fc must have a sibling .te. A label-only .fc has nothing
    # for the devel Makefile to compile into a standalone .pp, so it would be
    # SILENTLY DROPPED — which is exactly how hugmesh_breakglass.fc and
    # hugmesh_oidc_token.fc were handled before this lib (they are now folded
    # into hugmesh_authkeys.fc per docs/selinux-module-loading.md option (1)).
    # Fail loudly instead of shipping a policy set that quietly lost a label.
    local fc name orphans=()
    for fc in "${src}"/*.fc; do
        [ -e "${fc}" ] || continue
        name="$(basename "${fc}" .fc)"
        [ -f "${src}/${name}.te" ] || orphans+=("${name}.fc")
    done
    if [ "${#orphans[@]}" -ne 0 ]; then
        _slx_fail "label-only .fc with no sibling .te: ${orphans[*]}"
        echo "  A .fc without a .te is never compiled into a .pp and would ship as a" >&2
        echo "  SILENTLY MISSING label. Fold its lines into a sibling module's .fc" >&2
        echo "  (docs/selinux-module-loading.md, option 1) — do not add a stub .te." >&2
        return 1
    fi

    local tes=("${src}"/*.te)
    [ -e "${tes[0]}" ] || { _slx_fail "no .te modules under ${src} — refusing to ship an empty policy set"; return 1; }

    local hdr type store work c
    type="$(slx_policy_type "${sysroot}")"
    store="${sysroot}/usr/share/selinux/${type}"
    if ! hdr="$(slx_header_dir "${sysroot}" "${type}")"; then
        _slx_fail "no refpolicy module-build header tree found."
        echo "  Wanted a directory holding build.conf + support/ + the refpolicy module" >&2
        echo "  Makefile (support/Makefile.devel). sec-policy/selinux-base's" >&2
        echo "  \`emake install-headers\` puts it at" >&2
        echo "      ${sysroot}/usr/share/selinux/<POLICY_TYPES>/include" >&2
        echo "  and POLICY_TYPES is \"mcs\" in every specs-*/portage/make.conf.tmpl." >&2
        echo "  NOTE: /usr/share/selinux/devel is the FEDORA layout — on Gentoo that dir" >&2
        echo "  holds only doc/policy.xml, so its presence or absence proves nothing." >&2
        echo "  Looked in:" >&2
        for c in "${_SLX_HEADER_CANDIDATES[@]}"; do echo "    ${c}" >&2; done
        if [ -f "${store}/base.pp" ]; then
            echo "  ${store}/base.pp EXISTS, so selinux-base IS merged — its headers were" >&2
            echo "  stripped after the merge. Check the sysroot clean." >&2
        else
            echo "  ${store}/base.pp is absent too, so the payload emerge did not merge" >&2
            echo "  sec-policy/selinux-base at all — this image would have no policy to load." >&2
        fi
        echo "  Set HUGMESH_SELINUX_MODULES=0 to build deliberately without node policy." >&2
        return 1
    fi

    # HOST toolchain assertion. The builders' HOST_POLICY_TOOLS gate already
    # provisions these; re-assert at the point of use so a builder that loses the
    # gate fails HERE with the exact reason instead of deep inside make.
    local t missing=()
    for t in m4 checkmodule semodule_package; do command -v "${t}" &>/dev/null || missing+=("${t}"); done
    if [ "${#missing[@]}" -ne 0 ]; then
        _slx_fail "missing HOST SELinux policy build tools: ${missing[*]}"
        echo "  Install on the BUILD host (NOT the sysroot):" >&2
        echo "    emerge sys-apps/checkpolicy sys-apps/semodule-utils sys-devel/m4" >&2
        return 1
    fi

    work="$(mktemp -d)" || { _slx_fail "mktemp -d failed"; return 1; }
    cp "${src}"/*.te "${src}"/*.fc "${work}/" || { rm -rf "${work}"; _slx_fail "staging ${src} failed"; return 1; }

    _slx_say "refpolicy headers: ${hdr}   policy store: ${store}"

    # Decide the entrypoint skips BEFORE compiling: whether a module stays can
    # depend on another module staying (slx_required_by), so the whole set is
    # settled first. Dependency skips are left to the compile loop below.
    local te built=() skipped=() rc=0 log="${work}/compile.log"
    local noep=() kept=() cand=() m by changed
    for te in "${work}"/*.te; do
        name="$(basename "${te}" .te)"
        [ -n "$(slx_missing_deps "${name}" "${store}")" ] && continue
        if [ -n "$(slx_module_entrypoints "${work}/${name}.fc")" ] \
            && ! slx_ships_entrypoint "${sysroot}" "${work}/${name}.fc"; then
            cand+=("${name}")
        else
            kept+=("${name}")
        fi
    done
    changed=1
    while [ "${changed}" = 1 ] && [ "${#cand[@]}" -gt 0 ]; do
        changed=0
        for m in "${cand[@]}"; do
            [ -n "${m}" ] || continue
            by="$(slx_required_by "${work}" "${m}" ${kept[@]+"${kept[@]}"})"
            [ -n "${by}" ] || continue
            _slx_say "KEEP ${m}: this image ships none of its entrypoints, but ${by} requires its types"
            kept+=("${m}"); changed=1
            local i; for i in "${!cand[@]}"; do [ "${cand[i]}" = "${m}" ] && cand[i]=""; done
        done
    done
    for m in ${cand[@]+"${cand[@]}"}; do
        [ -n "${m}" ] || continue
        noep+=("${m}")
        _slx_say "SKIP ${m}: this image ships none of its entrypoints ($(slx_module_entrypoints "${work}/${m}.fc" | tr '\n' ' '))"
        _slx_say "     a domain nothing can enter confines nothing, and the probe table would"
        _slx_say "     refuse an image whose policy labels entrypoints it does not carry."
    done

    for te in "${work}"/*.te; do
        name="$(basename "${te}" .te)"
        for m in ${noep[@]+"${noep[@]}"}; do [ "${m}" = "${name}" ] && continue 2; done
        local miss; miss="$(slx_missing_deps "${name}" "${store}")"
        if [ -n "${miss}" ]; then
            skipped+=("${name}")
            local pkgs="" d
            for d in ${miss}; do pkgs="${pkgs}${pkgs:+ }sec-policy/selinux-${d}"; done
            _slx_say "SKIP ${name}: upstream policy module(s) not in ${store}: ${miss// /.pp }.pp"
            _slx_say "     merge ${pkgs} into this image to install it. Skipping is CORRECT here:"
            _slx_say "     the module would compile and then fail to load, and the enforce-gate"
            _slx_say "     requires every manifest module to load before it will flip."
            continue
        fi
        if slx_compile_module "${work}" "${name}" "${hdr}" >"${log}" 2>&1; then
            [ -f "${work}/${name}.pp" ] || { _slx_fail "${name}: make reported success but ${name}.pp does not exist"; rc=1; break; }
            built+=("${name}")
        else
            _slx_fail "${name}.pp failed to compile"
            sed 's/^/    | /' "${log}" | tail -n 30 >&2
            rc=1; break
        fi
    done
    if [ "${rc}" -ne 0 ]; then
        rm -rf "${work}"
        echo "  REFUSING to install a half-populated policy store (nothing was written to" >&2
        echo "  ${store}). Fix the module above, or set HUGMESH_SELINUX_MODULES=0 to build" >&2
        echo "  deliberately without node policy." >&2
        return 1
    fi
    [ "${#built[@]}" -gt 0 ] || { rm -rf "${work}"; _slx_fail "no module compiled — refusing to ship an empty policy set"; return 1; }

    # ALL-OR-NOTHING install: only reached once every buildable module compiled.
    install -d -m 0755 "${store}" || { rm -rf "${work}"; _slx_fail "cannot create ${store}"; return 1; }

    # PRUNE WITHDRAWN MODULES. On a --resume / --skip-clean sysroot the store may
    # still hold a .pp from a previous run whose .te has since been deleted from
    # specs/selinux. provision_selinux() and `semodule -B` both work off what is
    # in the store, so a withdrawn policy module would keep being loaded while the
    # manifest (the enforce-gate's contract) no longer lists it. Prune strictly by
    # the PREVIOUS manifest, never by a glob: the distro's own base.pp and any
    # sec-policy/* module must not be touched.
    local prev="${sysroot}/usr/share/hugmesh/selinux-modules.list" stale=() pm keep
    if [ -r "${prev}" ]; then
        while read -r pm; do
            case "${pm}" in ''|'#'*) continue ;; esac
            keep=0
            for name in "${built[@]}"; do [ "${name}" = "${pm}" ] && { keep=1; break; }; done
            [ "${keep}" = 0 ] && [ -e "${store}/${pm}.pp" ] && stale+=("${pm}")
        done < "${prev}"
    fi
    if [ "${#stale[@]}" -ne 0 ]; then
        for pm in "${stale[@]}"; do rm -f "${store}/${pm}.pp"; done
        _slx_say "pruned ${#stale[@]} withdrawn module(s) from ${store}: ${stale[*]}"
    fi

    install -m 0644 "${work}"/*.pp "${store}/" || { rm -rf "${work}"; _slx_fail "installing .pp into ${store} failed"; return 1; }

    # On-image manifest — the single source of truth the enforce-gate reads.
    install -d -m 0755 "${sysroot}/usr/share/hugmesh"
    {
        echo "# hugmesh SELinux node-policy modules installed into /usr/share/selinux/${type}/"
        echo "# Written at build time by scripts/_selinux-policy-lib.sh."
        echo "# Read at first boot by provision_selinux()'s hugmesh node-policy load block,"
        echo "# and at runtime by /etc/init.d/selinux-enforce-gate. One module name per line."
        printf '%s\n' "${built[@]}"
        for name in ${skipped[*]-}; do
            echo "# skipped: ${name} (container policy headers absent — not a k8s node image)"
        done
        for name in ${noep[*]-}; do
            echo "# skipped: ${name} (no entrypoint shipped in this image)"
        done
    } > "${sysroot}/usr/share/hugmesh/selinux-modules.list"
    chmod 0644 "${sysroot}/usr/share/hugmesh/selinux-modules.list"

    _slx_say "installed ${#built[@]} module(s) into ${store}: ${built[*]}"
    [ "${#skipped[@]}" -eq 0 ] || _slx_say "not applicable to this image: ${skipped[*]-}"
    [ "${#noep[@]}" -eq 0 ] || _slx_say "no entrypoint shipped in this image: ${noep[*]-}"
    _slx_say "the builder now installs them into the ${type} store at build time (slx_store_install_modules); a KEYS first boot re-installs them via provision_selinux()'s 'hugmesh node-policy load' block (PERMISSIVE)"

    rm -rf "${work}"
    slx_mark_selinux_built "${sysroot}" "node_modules=${#built[@]}" || return 1
    slx_ship_enforce_gate "${sysroot}" "${shared_specs}"
}

# ── slx_ship_bootpath_files <sysroot> <shared_specs> ─────────────────────────
# What systemd-tmpfiles-setup would otherwise create in "/" at EVERY boot, measured
# under enforcing on the x86 live ISO (2026-11-04): `q /srv` (systemd home.conf)
# mkdir'd /srv in root_t, and portage-tmpdir.conf created /var/tmp/portage as
# portage_tmp_t. Both were denied to systemd_tmpfiles_t, and the denials made the
# service exit non-zero. Ship /srv so the entry is a no-op, and mask portage's
# entry (specs/etc/tmpfiles.d/portage-tmpdir.conf is an empty mask; same name in
# /etc wins): a node never runs portage from a tmpfiles-made directory.
# EVERY builder calls this, before its label pass (x86, Frite) or before packing
# (the first-boot-labelled ARM images, whose relabel then covers the shipped
# paths). It used to be inline in build-x86-host-stage4.sh only, so every ARM
# image kept both denials (#863 refute, blocker 3).
slx_ship_bootpath_files() {
    local sysroot="${1:?slx_ship_bootpath_files: sysroot required}" shared_specs="${2:?shared_specs required}"
    local mask="${shared_specs}/etc/tmpfiles.d/portage-tmpdir.conf"
    [ -f "${mask}" ] || { _slx_fail "boot-path files: ${mask} missing"; return 1; }
    install -d -m 0755 "${sysroot}/srv" || { _slx_fail "boot-path files: cannot create ${sysroot}/srv"; return 1; }
    install -D -m 0644 "${mask}" "${sysroot}/etc/tmpfiles.d/portage-tmpdir.conf" \
        || { _slx_fail "boot-path files: cannot install the portage-tmpdir.conf mask"; return 1; }
    _slx_say "boot-path files: /srv shipped, /etc/tmpfiles.d/portage-tmpdir.conf masks portage's tmpfiles entry"
}

# ── slx_fix_cross_python_ext <sysroot> <target-arch> ─────────────────────────
# A cross-built python extension can carry the BUILD host's suffix: measured in the
# #944 rpi5 image (2026-11-11), /usr/lib/python3.14/site-packages held
# _semanage.cpython-314-x86_64-linux-gnu.so — an aarch64 ELF — and in a Frite
# sysroot _selinux.cpython-314-x86_64-linux-gnu.so (a symlink into selinux/, same
# suffix). The target's python only imports .cpython-3NN-aarch64-linux-gnu.so,
# .abi3.so and .so, so `semanage` died with "No module named '_semanage'": the
# root login mapping failed (provision_selinux at first boot on the ARM images,
# slx_map_root_login in Frite's qemu chroot at build time) and no operator could
# run semanage on the node at all. Which package comes out wrong varies by binpkg,
# so this checks every one: for each <name>.cpython-3NN-x86_64-linux-gnu.so (file or
# symlink) under the sysroot's python trees whose ELF is the TARGET machine, it
# adds <name>.cpython-3NN-<target>-linux-gnu.so -> <the original>, in the same
# directory. Nothing is renamed (a symlink chain into the original keeps working);
# an existing target-suffixed twin is left alone; a real host-machine ELF is only
# reported. Every ARM builder calls this after its last cross-emerge.
slx_fix_cross_python_ext() {
    local sysroot="${1:?slx_fix_cross_python_ext: sysroot required}" arch="${2:?target arch required}"
    local host_sfx=x86_64-linux-gnu want_em tgt_sfx
    case "${arch}" in
        aarch64|arm64) want_em=183; tgt_sfx=aarch64-linux-gnu ;;   # EM_AARCH64
        *) _slx_fail "python extension suffixes: unsupported target arch '${arch}'"; return 1 ;;
    esac
    local f base twin res lnk hops magic em fixed=0 kept=0 roots=() r
    for r in "${sysroot}/usr/lib" "${sysroot}/usr/lib64"; do [ -d "${r}" ] && roots+=("${r}"); done
    [ "${#roots[@]}" -gt 0 ] || { _slx_say "python extension suffixes: no /usr/lib in ${sysroot} — nothing to check"; return 0; }
    while IFS= read -r -d '' f; do
        base="${f##*/}"
        twin="${f%/*}/${base%-"${host_sfx}".so}-${tgt_sfx}.so"
        if [ -e "${twin}" ] || [ -L "${twin}" ]; then kept=$((kept + 1)); continue; fi
        # Resolve inside the sysroot (an absolute link target is sysroot-relative).
        res="${f}"; hops=0
        while [ -L "${res}" ]; do
            hops=$((hops + 1))
            [ "${hops}" -le 8 ] || { _slx_fail "python extension suffixes: ${f#"${sysroot}"}: symlink loop"; return 1; }
            lnk="$(readlink "${res}")" || { _slx_fail "python extension suffixes: cannot read link ${res}"; return 1; }
            case "${lnk}" in /*) res="${sysroot}${lnk}" ;; *) res="${res%/*}/${lnk}" ;; esac
        done
        if [ ! -f "${res}" ]; then
            _slx_say "python extension suffixes: ${f#"${sysroot}"} dangles — left alone"; continue
        fi
        magic="$(od -An -tx1 -N6 "${res}" 2>/dev/null | tr -d ' \n')"
        # \177ELF, ELFCLASS64 (02), ELFDATA2LSB (01): e_machine is a little-endian u16 at 18.
        if [ "${magic}" != 7f454c460201 ]; then
            _slx_say "python extension suffixes: ${f#"${sysroot}"} is not a 64-bit little-endian ELF — left alone"; continue
        fi
        em="$(od -An -tu1 -j18 -N2 "${res}" 2>/dev/null | awk '{ print $1 + 256 * $2 }')"
        if [ "${em}" != "${want_em}" ]; then
            _slx_say "python extension suffixes: ${f#"${sysroot}"} is ELF machine ${em:-?}, not the target's ${want_em} — left alone"; continue
        fi
        ln -s "${base}" "${twin}" \
            || { _slx_fail "python extension suffixes: cannot link ${twin#"${sysroot}"} -> ${base}"; return 1; }
        _slx_say "python extension suffixes: ${twin#"${sysroot}"} -> ${base} (a ${arch} ELF under the build host's suffix)"
        fixed=$((fixed + 1))
    done < <(find "${roots[@]}" -path '*/python3*' -name "*.cpython-3*-${host_sfx}.so" \( -type f -o -type l \) -print0 2>/dev/null)
    _slx_say "python extension suffixes: ${fixed} linked to the ${tgt_sfx} suffix, ${kept} already had one"
}

# ── slx_ship_enforce_gate <sysroot> <shared_specs> ───────────────────────────
# Ship specs/etc/init.d/selinux-enforce-gate the way sibling OpenRC services are
# shipped (cp + chmod +x into ${SYSROOT}/etc/init.d, mirroring the
# hugmesh-firewall-reconcile copy at build-rpi5-stage4.sh:2396-2397), plus a
# conf.d switch. DEFAULT OFF — two independent locks, both must be opened:
#   1. the service is NOT linked into ${SYSROOT}/etc/runlevels/default, so OpenRC
#      never starts it (same symlink mechanism as the DEFAULT_SVCS loop at
#      build-rpi5-stage4.sh:3701);
#   2. /etc/conf.d/selinux-enforce-gate ships SELINUX_ENFORCE_GATE="no", and the
#      service refuses to do anything until that says yes — so even an operator
#      who rc-update's it by hand does not get a surprise flip.
# Both open when the image type is armed (slx_enforce_gate_want), or with
# HUGMESH_SELINUX_ENFORCE_GATE=1 at build time.

# ── slx_enforce_gate_want <shared_specs> → prints 1 (armed) or 0 (inert) ─────
# Order: HUGMESH_SELINUX_ENFORCE_GATE=0|1 wins; else HUGMESH_SELINUX_IMAGE_TYPE
# (<platform>:<role>) is looked up in <shared_specs>/selinux/enforce-gate.image-types,
# an exact role line beating the platform's '*' line; unset type = 0. A type the
# table does not decide is a FAILURE (rc 1), never a silent default.
slx_enforce_gate_want() {
    local shared_specs="${1:?}" table="${1}/selinux/enforce-gate.image-types"
    local ov="${HUGMESH_SELINUX_ENFORCE_GATE:-}" it="${HUGMESH_SELINUX_IMAGE_TYPE:-}"
    case "${ov}" in
        1|0) printf '%s' "${ov}"; return 0 ;;
        '') ;;
        *) _slx_fail "HUGMESH_SELINUX_ENFORCE_GATE='${ov}' (want 0 or 1)"; return 1 ;;
    esac
    [ -n "${it}" ] || { printf '0'; return 0; }
    case "${it}" in *:*) ;; *) _slx_fail "HUGMESH_SELINUX_IMAGE_TYPE='${it}' (want <platform>:<role>)"; return 1 ;; esac
    [ -f "${table}" ] || { _slx_fail "enforce-gate image-type table missing: ${table}"; return 1; }
    local plat="${it%%:*}" role="${it#*:}" p r v exact="" wild=""
    while read -r p r v _; do
        case "${p}" in ''|'#'*) continue ;; esac
        [ "${p}" = "${plat}" ] || continue
        case "${v}" in on|off) ;; *) _slx_fail "${table}: '${p} ${r} ${v}' (want on or off)"; return 1 ;; esac
        if [ "${r}" = "${role}" ]; then exact="${v}"; elif [ "${r}" = "*" ]; then wild="${v}"; fi
    done < "${table}"
    v="${exact:-${wild}}"
    [ -n "${v}" ] || { _slx_fail "image type ${it} is not decided in ${table#"${shared_specs}/"} — add a '${plat} * on|off' line"; return 1; }
    [ "${v}" = on ] && printf '1' || printf '0'
}

slx_ship_enforce_gate() {
    local sysroot="${1:?}" shared_specs="${2:?}"
    local svc="${shared_specs}/etc/init.d/selinux-enforce-gate"
    [ -f "${svc}" ] || { _slx_fail "enforce-gate service missing: ${svc}"; return 1; }

    local want enabled=no
    want="$(slx_enforce_gate_want "${shared_specs}")" || return 1
    [ "${want}" = "1" ] && enabled=yes

    install -d -m 0755 "${sysroot}/etc/init.d" "${sysroot}/etc/conf.d" "${sysroot}/etc/runlevels/default"
    cp "${svc}" "${sysroot}/etc/init.d/selinux-enforce-gate" || { _slx_fail "cp enforce-gate failed"; return 1; }
    chmod +x "${sysroot}/etc/init.d/selinux-enforce-gate"

    cat > "${sysroot}/etc/conf.d/selinux-enforce-gate" <<CONFD
# selinux-enforce-gate — armed per image type at build time
# (specs/selinux/enforce-gate.image-types; this image: ${HUGMESH_SELINUX_IMAGE_TYPE:-unclassified}).
#
# "yes" lets the gate flip this node permissive -> enforcing, and ONLY after its
# own checks pass (policy modules loaded, relabel clean, no AVCs for the core or
# hugmesh domains, and never on the relabel boot). "no" makes the service a
# no-op: the node stays PERMISSIVE with the policy modules loaded and AVCs
# logged, which is the shipped posture.
#
# Some rules in specs/selinux/*.te are still tagged '# INFERRED-WIDE'. If this
# node misbehaves after the flip, set "no" here and reboot permissive.
SELINUX_ENFORCE_GATE="${enabled}"
CONFD
    chmod 0644 "${sysroot}/etc/conf.d/selinux-enforce-gate"

    if [ "${want}" = "1" ]; then
        ln -sf "/etc/init.d/selinux-enforce-gate" "${sysroot}/etc/runlevels/default/selinux-enforce-gate"
        _slx_say "enforce-gate ARMED for ${HUGMESH_SELINUX_IMAGE_TYPE:-this build} (runlevel default + conf.d yes)"
        _slx_say "  the node still boots permissive; the gate flips only on a later boot once its checks pass"
    else
        rm -f "${sysroot}/etc/runlevels/default/selinux-enforce-gate"
        _slx_say "enforce-gate shipped but INERT (not in any runlevel, conf.d SELINUX_ENFORCE_GATE=no) — node stays PERMISSIVE"
    fi
    return 0
}

# ══════════════════════════════════════════════════════════════════════════════
# BUILD-TIME LABELS (#503). Labels and modules are BUILD ARTIFACTS.
# ══════════════════════════════════════════════════════════════════════════════
# WHY. Until this block, nothing labelled the sysroot at pack time, so every
# artifact (stage4, .img, fs.tar, live squashfs) shipped without security.selinux.
# The 2026-10-30 x86 backend live ISO, booted: the policy loaded at pid 1, yet
# security.selinux sat on 1,124 of 159,376 squashfs entries (only policy-store
# files), all 101 processes were kernel_t, `restorecon -RFn` wanted to change
# 158,282 paths, and file_contexts held 0 hugmesh lines. The only relabeler,
# provision_selinux(), is gated on a KEYS partition (provision.sh returns
# "No KEYS media" first), so a live ISO, a disk installed without a KEYS USB, and
# every UNAFFILIATED client stayed unlabelled forever.
#
# THE ORDER IS MANDATORY: store install -> config -> setfiles -> gate.
# file_contexts only gains the hugmesh .fc rules once the .pp are IN the policy
# store, so a label pass run before slx_store_install_modules labels every hugmesh
# entrypoint bin_t and the gate's hugmesh probes fail.
#
# HOW, AND WHAT STEP 0 MEASURED (2026-10-30, hugmesh-builder:latest, --privileged,
# on a full unsquashfs of the 10-30 backend squashfs, build host with NO SELinux
# LSM so security.selinux is a plain stored string):
#   * `chroot <root> semodule -n -s mcs -i <8 .pp>`  rc=0, store 66 -> +8 modules,
#     still exactly one policy.35, 19 hugmesh_ strings in it, file_contexts
#     0 -> 24 hugmesh/localpath/otel lines.
#   * `chroot <root> setfiles -m -F -c /etc/selinux/mcs/policy/policy.35
#      -e /proc -e /sys -e /dev -e /run <file_contexts> /`  rc=0 in ~1 s; the
#     dry run (-n -v) went 158,244 -> 0; /usr/bin/init init_exec_t, bash
#     shell_exec_t, sshd sshd_exec_t, openrc rc_exec_t, /etc/shadow shadow_t,
#     /usr/bin/hugmesh-authorized-keys-lookup hugmesh_authkeys_exec_t; no value
#     was 'kernel' or unlabeled_t.
#   * NEITHER needed a /dev/null bind nor a tmpfs /tmp: the sysroot's /dev was
#     empty and both exited 0. So these functions mount NOTHING and arm NO trap —
#     which also matters because the live pack runs them while the builder's own
#     `trap live_fstab_restore EXIT` is armed, and a trap here would replace it.
#   * `chroot <root> matchpathcon <path>` works without selinuxfs, so expected
#     types are DERIVED FROM THE POLICY (slx_write_probe_table), with the core
#     types (plus /var/log/wtmp) also pinned in _SLX_CORE_PROBES so a policy that silently stops
#     mapping /usr/bin/init to init_exec_t fails the build instead of the boot.
#   * the -e excludes are spelled root-relative in-chroot (/proc, not
#     <root>/proc): proc/sys/dev/run came out with no label.
# Never restorecon on the build host: it keys on is_selinux_enabled(), which is
# false there, and can silently no-op.
#
# The default stays PERMISSIVE (slx_write_selinux_config). Enforcing is proven
# through the opt-in "SELinux enforcing (test)" GRUB entry (enforcing=1 on the
# cmdline, valid because CONFIG_SECURITY_SELINUX_DEVELOP=y).

# Core probes: <path as written>:<expected type>. Paths are canonicalised inside
# the sysroot (usrmerge: /usr/sbin -> bin, /sbin -> usr/bin) when the probe table
# is written, so the table names the real archive member.
_SLX_CORE_PROBES=(
    "/usr/bin/init:init_exec_t"
    "/usr/bin/bash:shell_exec_t"
    "/usr/sbin/sshd:sshd_exec_t"
    "/usr/bin/openrc:rc_exec_t"
    "/etc/shadow:shadow_t"
    "/etc/fstab:etc_t"
    "/var/log/wtmp:wtmp_t"   # pre-created by the x86 builder so bootmisc never makes it var_log_t
    "/root:user_home_dir_t"  # slx_map_root_login: without the root login mapping this is default_t
    "/srv:var_t"             # slx_ship_bootpath_files ships it so systemd-tmpfiles' `q /srv` never mkdirs in "/"
)
SLX_CENSUS_MIN_PCT="${SLX_CENSUS_MIN_PCT:-99}"
SLX_DRYRUN_MAX="${SLX_DRYRUN_MAX:-50}"

# _slx_count <cmd...> — run a pipeline-producing command and print a NUMBER.
# Never `| grep -q` (SIGPIPE under pipefail) and never let an empty count abort
# the caller under set -e: a zero is a value the caller tests, not an exit.
_slx_count() { local n; n="$("$@" 2>/dev/null)" || true; n="${n//[!0-9]/}"; printf '%s' "${n:-0}"; }

# _slx_policy_file <root> <type> -> the single policy.N, path relative to root.
_slx_policy_file() {
    local root="${1:?}" type="${2:?}" p=() f
    for f in "${root}/etc/selinux/${type}/policy/policy."*; do [ -f "${f}" ] && p+=("${f}"); done
    if [ "${#p[@]}" -ne 1 ]; then
        _slx_fail "expected exactly one ${root}/etc/selinux/${type}/policy/policy.* — found ${#p[@]}: ${p[*]-none}"
        return 1
    fi
    printf '%s' "${p[0]#"${root}"}"
}

# _slx_assert_no_mounts <root> [allowed rel path...] — setfiles -m does NOT skip
# mounts, so a stale bind under the root (the builder already guards two such
# leftovers after umount_chroot) would have HOST files relabelled. Refuse.
_slx_assert_no_mounts() {
    local root="${1:?}"; shift
    local r m a bad=()
    r="$(cd "${root}" && pwd -P)" || { _slx_fail "label: ${root} does not exist"; return 1; }
    while read -r m; do
        case "${m}" in "${r}"/*) ;; *) continue ;; esac
        for a in "$@"; do [ "${m}" = "${r}/${a#/}" ] && continue 2; done
        bad+=("${m}")
    done < <(awk '{print $5}' /proc/self/mountinfo 2>/dev/null)
    if [ "${#bad[@]}" -ne 0 ]; then
        _slx_fail "refusing to label ${root}: still mounted under it: ${bad[*]}"
        return 1
    fi
}

# ── slx_store_install_modules <sysroot> <type> [chroot|host] ─────────────────
# Install every module named in usr/share/hugmesh/selinux-modules.list into the
# sysroot's policy STORE at build time (the same manifest and the same
# batch-then-per-module contract as provision_selinux()'s node-policy block).
# Postconditions are read back from the STORE, never from an exit code.
# Writes usr/share/hugmesh/selinux-modules.build-status ('<module> loaded|failed').
# The host runner (`semodule -n -p <sysroot>`) exists for the ARM builders and is
# not wired anywhere yet: x86 runs the image's own semodule in a chroot.
slx_store_install_modules() {
    local sysroot="${1:?slx_store_install_modules: sysroot required}" type="${2:?type required}" runner="${3:-chroot}"
    local list="${sysroot}/usr/share/hugmesh/selinux-modules.list"
    local status="${sysroot}/usr/share/hugmesh/selinux-modules.build-status"
    local m mods=() pps=() err
    if [ ! -r "${list}" ] && [ "${HUGMESH_SELINUX_MODULES:-1}" = "0" ]; then
        _slx_say "store install SKIPPED (HUGMESH_SELINUX_MODULES=0): no hugmesh modules; the tree is still labelled with the distro policy"
        return 0
    fi
    if [ ! -r "${list}" ]; then
        _slx_fail "no ${list} — slx_stage_node_policy must run first (or HUGMESH_SELINUX_MODULES=0 left no manifest)"
        return 1
    fi
    while read -r m; do
        case "${m}" in ''|'#'*) continue ;; esac
        [ -f "${sysroot}/usr/share/selinux/${type}/${m}.pp" ] || {
            _slx_fail "manifest names ${m} but ${sysroot}/usr/share/selinux/${type}/${m}.pp is missing"; return 1; }
        mods+=("${m}"); pps+=("/usr/share/selinux/${type}/${m}.pp")
    done < "${list}"
    _semod() {
        case "${runner}" in
            chroot) chroot "${sysroot}" semodule -n -s "${type}" "$@" ;;
            host)   semodule -n -p "${sysroot}" -s "${type}" "$@" ;;
            *) _slx_fail "unknown semodule runner '${runner}' (chroot|host)"; return 2 ;;
        esac
    }
    _slx_policy_file "${sysroot}" "${type}" >/dev/null || return 1
    if [ "${#mods[@]}" -eq 0 ]; then
        _slx_say "store install: manifest lists no modules — nothing to install (distro policy only)"
        : > "${status}"
        return 0
    fi
    err="$(mktemp)" || return 1
    local pp_args=() p
    for p in "${pps[@]}"; do
        if [ "${runner}" = host ]; then pp_args+=("${sysroot}${p}"); else pp_args+=("${p}"); fi
    done
    _slx_say "store install (${runner}): semodule -n -s ${type} -i ${mods[*]}"
    if ! _semod -i "${pp_args[@]}" 2>"${err}"; then
        _slx_say "batched install failed: $(tr '\n' ' ' < "${err}")"
        _slx_say "retrying per module to isolate the offender(s)"
        for p in "${pp_args[@]}"; do
            _semod -i "${p}" 2>"${err}" || _slx_say "  ${p##*/}: FAILED: $(tr '\n' ' ' < "${err}")"
        done
    fi
    rm -f "${err}"
    # ── postconditions, all FATAL, all read from the store ──
    local listed rc=0 failed=() pol n
    listed="$(_semod -l 2>/dev/null || true)"
    {
        echo "# hugmesh SELinux node-policy modules installed into the ${type} store AT BUILD TIME"
        echo "# by scripts/_selinux-policy-lib.sh slx_store_install_modules (read back with semodule -l)."
        echo "# Same '<module> loaded|failed' format as /var/lib/keys-provision/selinux-modules.status."
        for m in "${mods[@]}"; do
            if printf '%s\n' "${listed}" | awk -v m="${m}" '$1==m {f=1} END {exit !f}'; then
                echo "${m} loaded"
            else
                echo "${m} failed"; failed+=("${m}")
            fi
        done
    } > "${status}"
    chmod 0644 "${status}"
    [ "${#failed[@]}" -eq 0 ] || { _slx_fail "store install: not in the ${type} store after semodule -i: ${failed[*]}"; rc=1; }
    pol="$(_slx_policy_file "${sysroot}" "${type}")" || return 1
    # grep -a, not strings(1): binutils is not on every host that runs the gate, and
    # a missing tool must not read as "zero symbols". -a also keeps a NUL-laden
    # binary from being skipped as "binary file matches" (grep fails OPEN on NULs).
    n="$(_slx_count env LC_ALL=C grep -a -c hugmesh_ "${sysroot}${pol}")"
    if [ "${n}" -gt 0 ]; then _slx_say "store install: ${pol} carries ${n} hugmesh_ symbol(s)"
    else _slx_fail "store install: ${pol} carries NO hugmesh_ symbol — the modules did not reach the compiled policy"; rc=1; fi
    n="$(_slx_count grep -cE 'hugmesh|localpath|otel' "${sysroot}/etc/selinux/${type}/contexts/files/file_contexts")"
    if [ "${n}" -gt 0 ]; then _slx_say "store install: file_contexts has ${n} hugmesh/localpath/otel line(s)"
    else _slx_fail "store install: file_contexts has NO hugmesh/localpath/otel line — labelling now would leave every hugmesh entrypoint bin_t"; rc=1; fi
    [ "${rc}" -eq 0 ] && _slx_say "store install: ${#mods[@]}/${#mods[@]} manifest modules in the ${type} store"
    return "${rc}"
}

# ── slx_map_root_login <sysroot> <type> [chroot] ─────────────────────────────
# THE /root LABEL IS A STORE DECISION, NOT A FILE-CONTEXT LINE. refpolicy labels
# every home directory through genhomedircon: the store's seusers names a login,
# libsemanage expands the HOME_DIR template for that login's passwd home into
# file_contexts.homedirs. The image's seusers carried ONLY `__default__` (the
# selinux-base default with USE=unconfined), so no /root line was ever written,
# /root fell through to default_t, and local_login_t was denied { search } on it
# three times per login under enforcing (measured 2026-11-04). Mapping root to
# the same SELinux user and range `__default__` already maps everyone to adds
# the /root lines and changes nothing about who root is. Must run AFTER
# slx_store_install_modules (the store exists) and BEFORE slx_label_tree (so
# setfiles reads the regenerated .homedirs). Postconditions are read from the
# store's outputs (seusers, .homedirs, matchpathcon), never from an exit code.
slx_map_root_login() {
    local sysroot="${1:?slx_map_root_login: sysroot required}" type="${2:?type required}" runner="${3:-chroot}"
    local seusers="${sysroot}/etc/selinux/${type}/seusers"
    local homedirs="${sysroot}/etc/selinux/${type}/contexts/files/file_contexts.homedirs"
    local def seuser range out got
    [ "${runner}" = chroot ] || { _slx_fail "root login mapping: only the chroot runner is supported (got '${runner}')"; return 1; }
    [ -r "${seusers}" ] || { _slx_fail "root login mapping: ${seusers} missing — is the ${type} store built?"; return 1; }
    def="$(grep -E '^__default__:' "${seusers}" | head -1)"
    [ -n "${def}" ] || { _slx_fail "root login mapping: ${seusers} has no __default__ line — cannot tell which SELinux user to map root to"; return 1; }
    seuser="$(printf '%s' "${def}" | cut -d: -f2)"; range="$(printf '%s' "${def}" | cut -d: -f3-)"
    [ -n "${seuser}" ] || { _slx_fail "root login mapping: malformed __default__ line '${def}'"; return 1; }
    if grep -E '^root:' "${seusers}" >/dev/null; then
        _slx_say "root login mapping: already present ($(grep -E '^root:' "${seusers}" | head -1))"
    else
        [ -x "${sysroot}/usr/sbin/semanage" ] || [ -x "${sysroot}/usr/bin/semanage" ] \
            || { _slx_fail "root login mapping: no semanage inside ${sysroot} (policycoreutils[python] not merged?)"; return 1; }
        _slx_say "root login mapping: chroot semanage login -S ${type} -N -a -s ${seuser} -r ${range:-s0} root"
        out="$(chroot "${sysroot}" semanage login -S "${type}" -N -a -s "${seuser}" -r "${range:-s0}" root 2>&1)" || {
            _slx_fail "root login mapping: semanage failed:"; printf '%s\n' "${out}" | tail -n 10 >&2; return 1; }
    fi
    grep -E "^root:${seuser}:" "${seusers}" >/dev/null \
        || { _slx_fail "root login mapping: ${seusers} still has no 'root:${seuser}:' line after semanage"; return 1; }
    [ -r "${homedirs}" ] || { _slx_fail "root login mapping: ${homedirs} missing — genhomedircon did not run"; return 1; }
    grep -E '^/root[[:space:]]' "${homedirs}" >/dev/null \
        || { _slx_fail "root login mapping: ${homedirs} carries no /root line — genhomedircon ignored the mapping"; return 1; }
    got="$(chroot "${sysroot}" matchpathcon -n /root 2>/dev/null | cut -d: -f3)" || got=""
    [ "${got}" = user_home_dir_t ] \
        || { _slx_fail "root login mapping: matchpathcon /root -> '${got:-<nothing>}', expected user_home_dir_t"; return 1; }
    _slx_say "root login mapping: /root -> user_home_dir_t ($(grep -cE '^/root' "${homedirs}") .homedirs line(s))"
}

# ── slx_set_desktop_booleans <sysroot> <type> [chroot] ───────────────────────
# A GRAPHICAL SESSION NEEDS allow_execmem + allow_execstack. refpolicy ships both
# booleans OFF, so under enforcing every Qt Quick / KDE / Xorg / browser process was
# denied { execmem } (and { execstack }) as unconfined_t / xserver_t: plasmashell,
# kwin_x11 and the QSG render thread died right after a correct login and the screen
# stayed black (measured 2026-12-21 in QEMU: ~450 denials in one login; setting the two
# booleans took the same image from a black screen to a working Plasma panel).
# Persisted into the store with semanage (-N: no reload of a running policy; there is
# none at build time). Only a DESKTOP image calls this; node images keep them off.
# Postcondition is read from the store's booleans.local, never from an exit code.
slx_set_desktop_booleans() {
    local sysroot="${1:?slx_set_desktop_booleans: sysroot required}" type="${2:?type required}" runner="${3:-chroot}"
    local b out f found
    [ "${runner}" = chroot ] || { _slx_fail "desktop booleans: only the chroot runner is supported (got '${runner}')"; return 1; }
    [ -x "${sysroot}/usr/sbin/semanage" ] || [ -x "${sysroot}/usr/bin/semanage" ] \
        || { _slx_fail "desktop booleans: no semanage inside ${sysroot} (policycoreutils[python] not merged?)"; return 1; }
    for b in allow_execmem allow_execstack; do
        _slx_say "desktop booleans: chroot semanage boolean -S ${type} -N -m -1 ${b}"
        out="$(chroot "${sysroot}" semanage boolean -S "${type}" -N -m -1 "${b}" 2>&1)" || {
            _slx_fail "desktop booleans: semanage failed for ${b}:"; printf '%s\n' "${out}" | tail -n 10 >&2; return 1; }
        found=no
        for f in "${sysroot}/var/lib/selinux/${type}/active/booleans.local" "${sysroot}/etc/selinux/${type}/policy/booleans.local"; do
            [ -r "${f}" ] && grep -Eq "^${b}[[:space:]]*=[[:space:]]*(1|true)[[:space:]]*$" "${f}" && { found=yes; break; }
        done
        [ "${found}" = yes ] \
            || { _slx_fail "desktop booleans: ${b} is not set to 1 in the ${type} store's booleans.local after semanage"; return 1; }
    done
    _slx_say "desktop booleans: allow_execmem=1 allow_execstack=1 in the ${type} store"
}

# ── slx_write_selinux_config <sysroot> <type> ────────────────────────────────
# The image's /etc/selinux/config is OURS, not the stock selinux-base file.
# SELINUX=${HUGMESH_SELINUX_MODE:-permissive}; only enforcing|permissive accepted
# (disabled would turn the whole stack off silently). Call BEFORE labelling, so
# the file it writes is labelled too. provision_selinux() still rewrites it from
# a KEYS manifest's .selinux.mode on a provisioned node.
slx_write_selinux_config() {
    local sysroot="${1:?}" type="${2:?}" mode="${HUGMESH_SELINUX_MODE:-permissive}"
    case "${mode}" in
        enforcing|permissive) ;;
        *) _slx_fail "HUGMESH_SELINUX_MODE='${mode}' — only enforcing|permissive are accepted"; return 1 ;;
    esac
    case "${type}" in *[!a-z0-9_-]*|'') _slx_fail "bad SELINUXTYPE '${type}'"; return 1 ;; esac
    install -d -m 0755 "${sysroot}/etc/selinux" || return 1
    cat > "${sysroot}/etc/selinux/config" <<CFG || return 1
# written at build time by _selinux-policy-lib.sh (slx_write_selinux_config).
# SELINUX= permissive is the shipped default: every denial is logged, nothing is
# blocked. Boot the "SELinux enforcing (test)" GRUB entry (enforcing=1) to try
# enforcing without changing this file; a KEYS manifest's .selinux.mode rewrites it
# at first provision.
SELINUX=${mode}
SELINUXTYPE=${type}
CFG
    chmod 0644 "${sysroot}/etc/selinux/config"
    _slx_say "wrote /etc/selinux/config: SELINUX=${mode} SELINUXTYPE=${type}"
}

# ── slx_label_tree <root> <type> [extra exclude rel path...] ─────────────────
# In-chroot setfiles, exactly as Step 0 validated. Then label the four
# kernel-filesystem mount-point DIRECTORIES themselves (the -e pass skips them;
# an unlabelled mount point is a mounton hazard under enforcing). Postcondition:
# the same setfiles as a dry run (-n -v) reports fewer than SLX_DRYRUN_MAX changes.
slx_label_tree() {
    local root="${1:?slx_label_tree: root required}" type="${2:?type required}"; shift 2
    local pol fc ex=() a out n
    fc="/etc/selinux/${type}/contexts/files/file_contexts"
    pol="$(_slx_policy_file "${root}" "${type}")" || return 1
    [ -s "${root}${fc}" ] || { _slx_fail "label: ${root}${fc} missing or empty"; return 1; }
    [ -x "${root}/usr/sbin/setfiles" ] || [ -x "${root}/sbin/setfiles" ] || [ -x "${root}/usr/bin/setfiles" ] \
        || { _slx_fail "label: no setfiles inside ${root} (sys-apps/policycoreutils not merged?)"; return 1; }
    _slx_assert_no_mounts "${root}" "$@" || return 1
    ex=(-e /proc -e /sys -e /dev -e /run)
    for a in "$@"; do ex+=(-e "/${a#/}"); done
    _slx_say "label ${root}: chroot setfiles -m -F -c ${pol} ${ex[*]} ${fc} /"
    out="$(chroot "${root}" setfiles -m -F -c "${pol}" "${ex[@]}" "${fc}" / 2>&1)" || {
        _slx_fail "label: setfiles failed on ${root}:"; printf '%s\n' "${out}" | tail -n 20 >&2; return 1; }
    [ -z "${out}" ] || printf '%s\n' "${out}" | tail -n 5 | sed 's/^/    | /'
    for a in proc sys dev run; do
        [ -d "${root}/${a}" ] || continue
        chroot "${root}" setfiles -m -F -c "${pol}" "${fc}" "/${a}" >/dev/null 2>&1 || true
    done
    # In THIS shell (not bash -c) so the same chroot/setfiles the pass used answer.
    # The dry run's OWN exit status is checked: a dry run that errors out prints no
    # "Relabeled" line, and counting its output would read as "0 remaining" — the
    # postcondition would pass precisely when it could not look.
    out="$(chroot "${root}" setfiles -n -v -m -F -c "${pol}" "${ex[@]}" "${fc}" / 2>&1)" || {
        _slx_fail "label: the dry-run postcondition (setfiles -n -v) itself failed on ${root} — cannot count what is left, refusing to pass:"
        printf '%s\n' "${out}" | tail -n 20 >&2; return 1; }
    n="$(printf '%s\n' "${out}" | { grep -ci relabel || true; })"
    n="${n//[!0-9]/}"; n="${n:-0}"
    if [ "${n}" -ge "${SLX_DRYRUN_MAX}" ]; then
        _slx_fail "label: after setfiles, a dry run still wants to relabel ${n} path(s) in ${root} (limit ${SLX_DRYRUN_MAX})"
        return 1
    fi
    _slx_say "label ${root}: done; dry run reports ${n} remaining change(s)"
}

# ── slx_write_probe_table <sysroot> <type> <out> ─────────────────────────────
# Computed ONCE from the full, labelled-or-not sysroot (it needs the policy and
# matchpathcon, which an extracted probe directory does not have) and read by
# every later gate. One '<rel path><TAB><type>' line per probe. Core probes come
# from _SLX_CORE_PROBES and must AGREE with matchpathcon; hugmesh probes are every
# literal /usr/bin entrypoint whose file_contexts type is hugmesh_*_exec_t and
# whose file is present in the sysroot (localpath_provisioner/otel_collector have
# no host entrypoint; an absent binary is logged, not failed).
slx_write_probe_table() {
    local root="${1:?}" type="${2:?}" out="${3:?}" e p want canon got rc=0 nh=0 nd=0
    local fc="${root}/etc/selinux/${type}/contexts/files/file_contexts"
    [ -s "${fc}" ] || { _slx_fail "probe table: ${fc} missing"; return 1; }
    : > "${out}" || return 1
    _canon() { # resolve directory symlinks INSIDE the root; never the final component
        local d b r; d="${1%/*}"; b="${1##*/}"
        r="$(chroot "${root}" readlink -f "${d:-/}" 2>/dev/null)" || r="${d}"
        printf '%s/%s' "${r%/}" "${b}"
    }
    for e in "${_SLX_CORE_PROBES[@]}"; do
        p="${e%%:*}"; want="${e##*:}"
        canon="$(_canon "${p}")"
        got="$(chroot "${root}" matchpathcon -n "${canon}" 2>/dev/null | cut -d: -f3)" || got=""
        if [ "${got}" != "${want}" ]; then
            _slx_fail "probe table: policy maps ${canon} to '${got:-<nothing>}', the gate pins ${want}"; rc=1
        fi
        printf '%s\t%s\n' "${canon#/}" "${want}" >> "${out}"
    done
    while read -r p want; do
        if [ -e "${root}${p}" ] || [ -L "${root}${p}" ]; then
            printf '%s\t%s\n' "${p#/}" "${want}" >> "${out}"; nh=$((nh+1))
        else
            _slx_say "probe table: ${p} (${want}) not shipped in this image — not probed"
        fi
    done < <(awk '$1 ~ /^\/usr\/bin\/[A-Za-z0-9._-]+$/ && $2 == "--" {
                 split($3, c, ":"); if (c[3] ~ /^hugmesh_[a-z0-9_]+_exec_t$/) print $1, c[3] }' "${fc}" | sort -u)
    # Two refusals, each keyed on what the POLICY says rather than on module names:
    # a manifest module may legitimately declare no entrypoint (hugmesh_bootpath is
    # installed on every role, standalone-unaffiliated included).
    #  1. the manifest lists hugmesh modules and file_contexts carries no hugmesh_
    #     type at all: the store install never reached file_contexts;
    #  2. file_contexts labels hugmesh entrypoints (either spelling) and none of them
    #     is a probe: the image ships none, so a manifest module confines nothing
    #     (slx_stage_node_policy skips those), or the binaries are only reachable at
    #     a /usr/sbin spelling the gates never see (no usrmerge).
    if [ "$(_slx_count grep -c '^hugmesh_' "${root}/usr/share/hugmesh/selinux-modules.list")" -gt 0 ] \
        && [ "$(_slx_count grep -c 'hugmesh_' "${fc}")" -eq 0 ]; then
        _slx_fail "probe table: the manifest lists hugmesh modules but ${fc#"${root}"} carries no hugmesh_ type — store install missing?"; rc=1
    fi
    nd="$(_slx_count awk '$1 ~ /^\/usr\/s?bin\/[A-Za-z0-9._-]+$/ && $2 == "--" {
             split($3, c, ":"); if (c[3] ~ /^hugmesh_[a-z0-9_]+_exec_t$/) n++ } END { print n+0 }' "${fc}")"
    if [ "${nd}" -gt 0 ] && [ "${nh}" -eq 0 ]; then
        _slx_fail "probe table: the policy labels ${nd} hugmesh entrypoint rule(s) but no hugmesh entrypoint is labellable — a manifest module whose entrypoints this image does not ship?"; rc=1
    fi
    _slx_say "probe table ${out}: $(wc -l < "${out}") probe(s), ${nh} hugmesh entrypoint(s)"
    return "${rc}"
}

# _slx_label_of <path> -> the raw security.selinux value (NULs stripped), or "".
_slx_label_of() {
    { getfattr -h --absolute-names --only-values -n security.selinux -- "$1" 2>/dev/null || true; } | tr -d '\0'
}

# ── slx_label_gate <dir> <tag> <probe-table> [--census] [--exclude rel]... ───
# Fail-closed check of one carrier (sysroot, stage4 extract, .img root, squashfs
# extract). Every probe must carry EXACTLY its table type; empty, the literal
# 'kernel' (what setfiles wrote on a node whose policy was not loaded, #153) and
# unlabeled_t all FAIL. --census: labelled / (regular files + dirs) outside
# proc/sys/dev/run (+ --exclude) must be >= SLX_CENSUS_MIN_PCT.
slx_label_gate() {
    local dir="${1:?slx_label_gate: dir required}" tag="${2:?tag required}" table="${3:?probe table required}"; shift 3
    local census=0 excl=(proc sys dev run) rel want lab typ rc=0 np=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --census) census=1 ;;
            --exclude) shift; excl+=("${1#/}") ;;
            *) _slx_fail "label gate: unknown arg $1"; return 1 ;;
        esac
        shift
    done
    [ -d "${dir}" ] || { _slx_fail "label gate [${tag}]: ${dir} is not a directory"; return 1; }
    [ -s "${table}" ] || { _slx_fail "label gate [${tag}]: probe table ${table} missing or empty"; return 1; }
    command -v getfattr >/dev/null || { _slx_fail "label gate [${tag}]: getfattr not on this host — cannot read a single label, refusing to pass"; return 1; }
    while IFS=$'\t' read -r rel want; do
        [ -n "${rel}" ] || continue
        np=$((np+1))
        if [ ! -e "${dir}/${rel}" ] && [ ! -L "${dir}/${rel}" ]; then
            _slx_fail "label gate [${tag}]: probe /${rel} is missing from the carrier"; rc=1; continue
        fi
        lab="$(_slx_label_of "${dir}/${rel}")"
        typ="$(printf '%s' "${lab}" | cut -d: -f3)"
        case "${lab}" in
            '')      _slx_fail "label gate [${tag}]: /${rel} has NO security.selinux"; rc=1 ;;
            kernel)  _slx_fail "label gate [${tag}]: /${rel} carries the literal 'kernel' (setfiles without a usable policy)"; rc=1 ;;
            *unlabeled_t*) _slx_fail "label gate [${tag}]: /${rel} is unlabeled_t"; rc=1 ;;
            *) if [ "${typ}" = "${want}" ]; then echo "[selinux-policy]   [${tag}] /${rel} ${lab}"
               else _slx_fail "label gate [${tag}]: /${rel} is '${lab}', want type ${want}"; rc=1; fi ;;
        esac
    done < "${table}"
    [ "${np}" -gt 0 ] || { _slx_fail "label gate [${tag}]: probe table has no probes"; return 1; }
    if [ "${census}" = 1 ]; then
        local prune=() e tot lab_n
        for e in "${excl[@]}"; do prune+=(-path "${dir}/${e}" -prune -o); done
        tot="$(_slx_count bash -c 'd="$1"; shift; find "$d" -xdev "$@" \( -type f -o -type d \) -print | wc -l' _ "${dir}" "${prune[@]}")"
        lab_n="$(_slx_count bash -c 'd="$1"; shift; find "$d" -xdev "$@" \( -type f -o -type d \) -print0 | xargs -0 -r getfattr -h --absolute-names -n security.selinux 2>/dev/null | grep -c "^security.selinux="' _ "${dir}" "${prune[@]}")"
        if [ "${tot}" -eq 0 ]; then _slx_fail "label gate [${tag}]: census found no files"; rc=1
        elif [ $(( lab_n * 100 )) -lt $(( tot * SLX_CENSUS_MIN_PCT )) ]; then
            _slx_fail "label gate [${tag}]: census ${lab_n}/${tot} labelled — below ${SLX_CENSUS_MIN_PCT}%"; rc=1
        else
            _slx_say "label gate [${tag}]: census ${lab_n}/${tot} files+dirs labelled (>= ${SLX_CENSUS_MIN_PCT}%)"
        fi
    fi
    [ "${rc}" -eq 0 ] && _slx_say "label gate [${tag}]: PASS (${np} probe(s))"
    return "${rc}"
}

# ── slx_tar_label_gate <tarball> <tag> <probe-table> ─────────────────────────
# Extract the probe paths from an xattr tarball (stage4) into a scratch dir and
# gate them, plus a census of the archive listing. The census counts entries that
# carry security.selinux BY NAME: `tar --xattrs -tvv` prints one '  x: <len> <name>'
# line under every entry per stored xattr. (The '*' after the mode in plain -tv
# only says "has SOME xattr" — a stage4 whose files carry user.* or
# security.capability and no label would pass a '*' census.) Labelled regular
# files + dirs / all regular files + dirs must be >= SLX_CENSUS_MIN_PCT.
# SLX_TAR_CENSUS_XATTR names the attribute; only the offline test overrides it
# (CI containers cannot write security.*). The exact types come from the probes.
SLX_TAR_CENSUS_XATTR="${SLX_TAR_CENSUS_XATTR:-security.selinux}"
slx_tar_label_gate() {
    local tb="${1:?}" tag="${2:?}" table="${3:?}" scratch rel members=() rc=0 tot lab_n
    [ -s "${tb}" ] || { _slx_fail "label gate [${tag}]: ${tb} missing"; return 1; }
    scratch="$(mktemp -d)" || return 1
    while IFS=$'\t' read -r rel _; do [ -n "${rel}" ] && members+=("./${rel}"); done < "${table}"
    if ! tar -C "${scratch}" --xattrs --xattrs-include='*' -xpf "${tb}" "${members[@]}"; then
        _slx_fail "label gate [${tag}]: could not extract the probe paths from ${tb}"; rm -rf "${scratch}"; return 1
    fi
    slx_label_gate "${scratch}" "${tag}" "${table}" || rc=1
    rm -rf "${scratch}"
    # Entry lines start in column 1; xattr lines are indented '  x: <len> <name>'.
    # cur=1 while inside a regular-file/dir entry not yet counted as labelled.
    read -r tot lab_n < <(tar --xattrs --xattrs-include='*' -tvvf "${tb}" 2>/dev/null \
        | awk -v want="${SLX_TAR_CENSUS_XATTR}" '
            /^[^ ]/ { cur = ($1 ~ /^[-d]/); if (cur) t++; next }
            cur && $1 == "x:" && $3 == want { l++; cur = 0 }
            END { print t+0, l+0 }')
    if [ "${tot:-0}" -eq 0 ] || [ $(( ${lab_n:-0} * 100 )) -lt $(( tot * SLX_CENSUS_MIN_PCT )) ]; then
        _slx_fail "label gate [${tag}]: archive census ${lab_n:-0}/${tot:-0} files+dirs carry ${SLX_TAR_CENSUS_XATTR} — below ${SLX_CENSUS_MIN_PCT}%"; rc=1
    else
        _slx_say "label gate [${tag}]: archive census ${lab_n}/${tot} files+dirs carry ${SLX_TAR_CENSUS_XATTR}"
    fi
    return "${rc}"
}
