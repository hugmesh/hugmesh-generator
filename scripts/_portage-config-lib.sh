# _portage-config-lib.sh — sync a specs portage config dir into the sysroot,
# INCLUDING deletions. Sourced by every stage4 builder next to the other
# shared libs (_binpkg-pool-lib.sh, _python-targets-lib.sh).
#
# WHY THIS EXISTS (2026-08-05, found by a real resumed build). The builders
# used bare `cp specs/.../package.use/* sysroot/etc/portage/package.use/`,
# whose own comment said "so added spec files always land" — and additions do.
# DELETIONS never did: a file removed from specs survived in every RESUMED
# sysroot forever. The concrete incident: #513 retired
# package.use/firewalld-introspection (its glib[introspection] rebuild dies in
# glib's cross g-i bootstrap), but a resumed tree kept the stale copy, so every
# `--newuse` pass retried the broken glib rebuild and failed the build — the
# operator hit exactly this within hours of #513 merging. Fresh builds never
# see the bug (the sysroot starts from the seed); ONLY resume does, which is
# why it survived every gate.
#
# pcs_sync_dir SRC DEST
#   Makes DEST's file set exactly SRC's: prunes DEST files absent from SRC
#   (loudly, one line each — a deletion the operator can see in the log),
#   then copies everything in SRC. Builder-generated files that are REWRITTEN
#   downstream of the sync (pt_apply_seed_targets' python-targets, the rpi4
#   board-flip edit of package.use/rpi5) are unaffected: they exist in specs
#   too, so they are never pruned, and their rewrite happens after this step
#   exactly as it always did.
# Where this lib (and its sibling patcher script) lives — resolved at source
# time so pcs_quiet_sendfile_noise works no matter what the caller's cwd is.
_PCS_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# pcs_quiet_sendfile_noise SYSROOT [backup]
#   Quiet portage's per-file sendfile WARNING-traceback spam (~300k lines per
#   stage4 build — measured 308386 in out/build-snap-build-x86.log) by
#   applying scripts/patch-portage-file-copy.py (root cause, upstream refs and
#   the exact patch live THERE) to:
#     * SYSROOT       — the freshly extracted stage3's portage, the one that
#                       runs the x86 chroot payload emerges; and
#     * the container root "/" — the builder's own portage, which the ARM
#                       lanes' cross-emerge --root=SYSROOT merges run under.
#                       Only when the host-guard proves this root disposable
#                       (never a real host), and redundant with the
#                       Dockerfile.build twin — belt-and-braces for builder
#                       images older than that layer, same pattern as the
#                       host-side keyword/USE seeds.
#   The underlying failure is sendfile(2) -> EINVAL for EVERY file merged onto
#   a filesystem with no .splice_write (the eCryptfs-backed /out work dir);
#   the copy itself always succeeded via portage's shutil fallback, so this is
#   PURELY log noise. Hence: NEVER fatal — on any failure it warns and returns
#   0. An hours-long build must not die over log cosmetics.
#
#   SECOND ARG — pcs_quiet_sendfile_noise SYSROOT backup
#   Pass the literal word `backup` ONLY from a lane that also calls
#   pcs_unquiet_sendfile_noise (below) before it packages anything. It opts the
#   SYSROOT leg into saving a pristine <file>.hugmesh-orig copy so the revert can
#   restore the file byte-exactly. DEFAULT IS NO BACKUP, and that default is the
#   fix for a real regression: the copy was unconditional for one change set, and
#   because only build-x86-host-stage4.sh reverts, the nine ARM/Jetson lanes each
#   started shipping a ~4 KB vdb-unowned duplicate of a portage source file inside
#   images that stage AIDE — exactly the build-time residue the revert exists to
#   remove. A caller that says nothing now leaves nothing. tests/build-matrix/
#   check.sh's SFO bucket fails any builder that opts in without reverting, so a
#   FUTURE lane cannot reintroduce the residue by copying the x86 call either.
#   The "/" leg NEVER takes a backup: the container root is disposable, nothing
#   reverts it, and a copy there is residue with no consumer.
pcs_quiet_sendfile_noise() {
    local sysroot="${1:?pcs_quiet_sendfile_noise: sysroot required}"
    local want_backup="${2:-}"
    local patcher="${_PCS_LIB_DIR}/patch-portage-file-copy.py" r rc bak
    case "${want_backup}" in
        ''|backup) ;;
        # Fail LOUD on a typo'd opt-in rather than silently patch with no backup:
        # the revert would then find nothing and ship the patched file forever.
        *) echo "[portage-config] WARN: pcs_quiet_sendfile_noise: unknown second arg '${want_backup}' (expected 'backup' or nothing) — proceeding WITHOUT a backup" >&2
           want_backup="" ;;
    esac
    if [ ! -f "${patcher}" ]; then
        echo "[portage-config] WARN: ${patcher} missing — per-file sendfile tracebacks will spam this build's log" >&2
        return 0
    fi
    for r in "${sysroot}" /; do
        bak=""
        if [ "${r}" = / ]; then
            # Host-guard gate (fail closed if the guard lib is not sourced):
            # patching / is a host mutation, allowed only on a disposable root.
            command -v hostguard_mutation_allowed >/dev/null 2>&1 || continue
            hostguard_mutation_allowed || continue
        elif [ "${want_backup}" = backup ]; then
            bak="--backup"
        fi
        rc=0
        python3 "${patcher}" ${bak} "${r}" || rc=$?
        case "${rc}" in
            0) ;;
            2) echo "[portage-config] WARN: no portage under ${r} — sendfile-noise patch skipped" >&2 ;;
            3) echo "[portage-config] WARN: portage under ${r} changed since 3.0.81.2 — sendfile-noise patch anchor missing; RE-EVALUATE the pin (see scripts/patch-portage-file-copy.py). Tracebacks will be back until then." >&2 ;;
            *) echo "[portage-config] WARN: sendfile-noise patch failed under ${r} (rc=${rc}) — continuing; tracebacks will be back" >&2 ;;
        esac
    done
    return 0
}

# pcs_unquiet_sendfile_noise SYSROOT
#   The MANDATORY twin of `pcs_quiet_sendfile_noise SYSROOT backup`: restore the
#   pristine portage file(s) from the .hugmesh-orig copies and delete the copies,
#   so the sendfile patch stays a BUILD-TIME artifact and NOTHING — neither the
#   patch nor its backup — rides into the shipped image. Call it AFTER the last
#   merge into SYSROOT (a later merge would re-spam the log, and on x86 the
#   kernel chroot merges gentoo-sources under the same portage) and BEFORE the
#   stage4 tar / .img / live-ISO squash.
#   WHY THE SHIPPED IMAGE MUST NOT KEEP THE PATCH: its portage would disagree
#   with the md5 sys-apps/portage recorded in var/db/pkg/.../CONTENTS forever, so
#   `equery check sys-apps/portage` and any file-integrity baseline (these images
#   stage AIDE) would report a modified file — for a workaround the device does
#   not need, since it merges onto its own root, not the builder's eCryptfs work dir.
#   Same never-fatal contract as its twin: warn and return 0 on every failure.
#   Only ever the SYSROOT — the container root "/" keeps its patch (disposable,
#   and it is the portage the ARM lanes' cross-emerge --root=SYSROOT runs under).
pcs_unquiet_sendfile_noise() {
    local sysroot="${1:?pcs_unquiet_sendfile_noise: sysroot required}"
    local patcher="${_PCS_LIB_DIR}/patch-portage-file-copy.py" rc=0
    if [ ! -f "${patcher}" ]; then
        echo "[portage-config] WARN: ${patcher} missing — the sendfile-noise patch stays in the shipped portage (harmless, but its vdb checksum will not match)" >&2
        return 0
    fi
    python3 "${patcher}" --revert "${sysroot}" || rc=$?
    case "${rc}" in
        0) ;;
        2) echo "[portage-config] WARN: no portage under ${sysroot} — sendfile-noise revert skipped" >&2 ;;
        *) echo "[portage-config] WARN: sendfile-noise revert failed under ${sysroot} (rc=${rc}) — the shipped portage stays patched (harmless, but its vdb checksum will not match)" >&2 ;;
    esac
    return 0
}

# NOTE (usepkg): the host seeds below pass --usepkg=y --binpkg-respect-use=y. The builders wire the
#   shared host-amd64-bdep leg (host PKGDIR + FEATURES=buildpkg) BEFORE these run, but buildpkg only WRITES
#   binpkgs; without --usepkg every ARM target recompiled llvm+clang for dev-util/mesa_clc from source
#   (~3 h each, measured jetson/orangepi5 2026-12-30) although the pool already held them. With the pool
#   unwired the host PKGDIR is empty, so the flags are a no-op. --binpkg-respect-use still rejects any
#   USE-mismatched binpkg.

# pcs_seed_host_nullmail_acct — give the BUILD HOST the nullmail user/group so
# mail-mta/nullmailer's pkg_postinst `chown nullmail:nullmail` can resolve it.
#   WHY: under the cross builders' ROOT=<sysroot> merges (--with-bdeps=n) the
#   ebuild's BDEPEND acct-user/nullmail never merges to /, so the postinst chowns
#   BY NAME against the HOST passwd, prints "chown: invalid user", and dies. That
#   fails the whole payload batch (so the per-package retry re-runs every atom) and
#   leaves the spool root-owned (first boot repairs it, specs/etc/local.d).
#   88:88 is Gentoo's fixed id for acct-user/nullmail, so the by-name chown lands the
#   SAME numeric ids the sysroot passwd already carries. Only ever called inside the
#   disposable builder container (callers gate on hostguard_mutation_allowed + root).
#   Never fatal: a taken id or any failure warns and returns 0; the first-boot
#   re-fix then stays the safety net.
pcs_seed_host_nullmail_acct() {
    if getent passwd nullmail >/dev/null 2>&1; then
        return 0
    fi
    if getent group 88 >/dev/null 2>&1 || getent passwd 88 >/dev/null 2>&1; then
        echo "[portage-config] WARN: uid/gid 88 already taken on the build host — not seeding nullmail; nullmailer's postinst chown will fail and first boot repairs the spool" >&2
        return 0
    fi
    if groupadd -g 88 nullmail >/dev/null 2>&1 \
       && useradd -u 88 -g 88 -d /var/spool/nullmailer -s /sbin/nologin -M nullmail >/dev/null 2>&1; then
        echo "[portage-config] seeded host nullmail user (88:88) for nullmailer's cross postinst chown" >&2
    else
        echo "[portage-config] WARN: could not seed host nullmail user — nullmailer's postinst chown will fail and first boot repairs the spool" >&2
    fi
    return 0
}

# pcs_seed_host_selinux_base — put sec-policy/selinux-base on the BUILD HOST too.
#   WHY: every sec-policy/selinux-<module> compiles its .te against the refpolicy
#   headers at the HOST's /usr/share/selinux/<type>/include (the ebuild runs
#   `emake SHAREDIR=/usr/share/selinux`, no ROOT prefix). Under a ROOT=<sysroot>
#   cross merge selinux-base only lands in the sysroot, so the first module that
#   selinux-base-policy pulls in (selinux-unconfined, new in 2.20260922) dies with
#   "No rule to make target '/usr/share/selinux/targeted/include/Makefile'", and
#   selinux-base-policy never installs. The host copy must be the SAME refpolicy
#   release as the sysroot's (mixed releases break: a newer module calls interfaces
#   the older headers lack), so the host takes the whole category ~amd64, matching
#   the sysroot's newest. Verified in a throwaway builder container: base 2.20260922_p1
#   then selinux-unconfined compiles and installs. Only ever called inside the
#   disposable builder container. Never fatal: failure warns; the cross merge then
#   reports the module failure as before.
pcs_seed_host_selinux_base() {
    command -v emerge >/dev/null 2>&1 || return 0
    if [ -e /usr/share/selinux/targeted/include/Makefile ]; then
        return 0
    fi
    mkdir -p /etc/portage/package.accept_keywords
    printf '%s\n' 'sec-policy/* ~amd64' > /etc/portage/package.accept_keywords/hugmesh-host-sec-policy
    if emerge --noreplace --quiet --oneshot --usepkg=y --binpkg-respect-use=y sec-policy/selinux-base >/dev/null 2>&1; then
        echo "[portage-config] seeded host sec-policy/selinux-base (refpolicy headers for cross module compiles)" >&2
    else
        echo "[portage-config] WARN: could not seed host sec-policy/selinux-base — sec-policy module compiles under ROOT=<sysroot> will fail" >&2
    fi
    return 0
}

# pcs_seed_host_samba_bdeps — net-fs/samba's waf configure runs HOST perl and dies with
#   'perl module "Parse::Yapp::Driver" not found' (measured, orangepi5). It is a BDEPEND, which
#   --with-bdeps=n never merges to /. Install dev-perl/Parse-Yapp on the build host.
#   Only called inside the disposable builder container. Never fatal.
pcs_seed_host_samba_bdeps() {
    command -v emerge >/dev/null 2>&1 || return 0
    perl -MParse::Yapp::Driver -e1 >/dev/null 2>&1 && return 0
    if emerge --noreplace --quiet --oneshot --usepkg=y --binpkg-respect-use=y dev-perl/Parse-Yapp >/dev/null 2>&1; then
        echo "[portage-config] seeded host dev-perl/Parse-Yapp (samba configure)" >&2
    else
        echo "[portage-config] WARN: could not seed host dev-perl/Parse-Yapp — samba's configure will fail" >&2
    fi
    return 0
}

# pcs_seed_host_mesa_clc — media-libs/mesa (panfrost/asahi) needs dev-util/mesa_clc, which is
#   ~amd64 only here: the cross resolver then masks mesa -> xorg-server -> lightdm and the desktop
#   image ships without Xorg ("stage4 payload incomplete", measured orangepi5). It is a build-host
#   tool (BDEPEND), so unmask and install it on the host. Disposable builder container only. Never fatal.
pcs_seed_host_mesa_clc() {
    command -v emerge >/dev/null 2>&1 || return 0
    mkdir -p /etc/portage/package.accept_keywords
    printf '%s\n' 'dev-util/mesa_clc ~amd64' > /etc/portage/package.accept_keywords/hugmesh-host-mesa-clc
    # The sysroot mesa asks for mesa_clc[video_cards_panfrost?,video_cards_asahi?]; the host copy must carry
    # the same flags or the resolver reports "no ebuilds built with USE flags" (measured orangepi5/4-lts).
    mkdir -p /etc/portage/package.use
    printf '%s\n' 'dev-util/mesa_clc video_cards_panfrost video_cards_asahi' > /etc/portage/package.use/hugmesh-host-mesa-clc
    [ -x /usr/bin/mesa_clc ] && return 0
    if emerge --noreplace --quiet --oneshot --usepkg=y --binpkg-respect-use=y dev-util/mesa_clc >/dev/null 2>&1; then
        echo "[portage-config] seeded host dev-util/mesa_clc (mesa cross build)" >&2
    else
        echo "[portage-config] WARN: could not seed host dev-util/mesa_clc — mesa/xorg-server may be masked" >&2
    fi
    return 0
}

# pcs_seed_host_intltool — lxde-base/lxde-common's configure runs HOST intltool-update and dies with
#   "intltool-update: command not found / Your intltool is too old" (measured, rpi-desktop 2026-12-17).
#   dev-util/intltool is a BDEPEND, which --with-bdeps=n never merges to /. Install it on the build
#   host. Disposable builder container only. Never fatal.
pcs_seed_host_intltool() {
    command -v emerge >/dev/null 2>&1 || return 0
    command -v intltool-update >/dev/null 2>&1 && return 0
    if emerge --noreplace --quiet --oneshot --usepkg=y --binpkg-respect-use=y dev-util/intltool >/dev/null 2>&1; then
        echo "[portage-config] seeded host dev-util/intltool (lxde-common configure)" >&2
    else
        echo "[portage-config] WARN: could not seed host dev-util/intltool — lxde-common's configure will fail" >&2
    fi
    return 0
}

# pcs_seed_host_gawk_nonls — build sys-apps/gawk WITHOUT NLS on the BUILD HOST too.
#   WHY: gawk's translations are built with `gmsgfmt -c`, which rejects the freshly merged tr.po
#   ("found 1 fatal error", make[3]: tr.gmo) and fails the compile phase. package.use/gawk
#   (-nls) in every specs-*/portage covers the TARGET sysroot, but the cross emerge also
#   rebuilds gawk on the HOST (ROOT=/, --host=x86_64-pc-linux-gnu), whose USE flags come from
#   the container's own /etc/portage, not from the specs. Measured: rpi-backend and jetson
#   (2026-12-30) both lost the host gawk in phase 1. Disposable builder container only; the
#   directory is overridable for tests. Never fatal.
pcs_seed_host_gawk_nonls() {
    local d="${PCS_HOST_PORTAGE_DIR:-/etc/portage}/package.use"
    mkdir -p "${d}" 2>/dev/null || { echo "[portage-config] WARN: could not create ${d} — host gawk may fail on tr.po" >&2; return 0; }
    if printf '%s\n' 'sys-apps/gawk -nls' > "${d}/hugmesh-host-gawk" 2>/dev/null; then
        echo "[portage-config] seeded host sys-apps/gawk -nls (gmsgfmt tr.po)" >&2
    else
        echo "[portage-config] WARN: could not seed host gawk -nls — host gawk may fail on tr.po" >&2
    fi
    return 0
}

# pcs_keep_portage_logs DEST — copy the build container's failed-build logs next to the
# image logs. The container is --rm, so without this a failed package's compile output
# (the only record of WHY) is lost with it. Never fatal.
pcs_keep_portage_logs() {
    local dest="${1:-}"
    [ -n "${dest}" ] && [ -d /var/log/portage/build ] || return 0
    mkdir -p "${dest}" 2>/dev/null && cp -a /var/log/portage/build/. "${dest}/" 2>/dev/null || true
    return 0
}

# pcs_sync_portage_tree [SYSROOT] — refresh the Gentoo tree BEFORE any package of this image is
# emerged, so every newly generated image resolves the newest kernel/toolchain/packages (the tree
# is otherwise frozen at builder-image build time). With SYSROOT it runs INSIDE that chroot (the
# x86 lane: the sysroot has the container's tree bind-mounted, so it updates the shared tree for
# the next image too); without it, on the container itself (the ARM cross lanes, which emerge
# against the container's tree). Once per builder process. Gated on hostguard_mutation_allowed:
# a developer's real host is never synced. NEVER fatal (scripts/sync-portage-tree.sh warns).
pcs_sync_portage_tree() {
    local sysroot="${1:-}" script="${_PCS_LIB_DIR}/sync-portage-tree.sh" rc=0
    [ -z "${_PCS_TREE_SYNCED:-}" ] || return 0
    _PCS_TREE_SYNCED=1
    if [ ! -f "${script}" ]; then
        echo "[portage-config] WARN: ${script} missing — the portage tree is NOT refreshed for this image" >&2
        return 0
    fi
    if [ -z "${sysroot}" ]; then
        bash "${script}" || rc=$?
    else
        if ! declare -F hostguard_mutation_allowed >/dev/null 2>&1 || ! hostguard_mutation_allowed; then
            echo "[portage-config] not a disposable builder root — leaving the portage tree alone" >&2
            return 0
        fi
        mkdir -p "${sysroot}/tmp" \
            && install -m 0755 "${script}" "${sysroot}/tmp/hugmesh-sync-portage-tree.sh" \
            && chroot "${sysroot}" env HUGMESH_SYNC_IN_CHROOT=1 \
                 HUGMESH_PORTAGE_SYNC="${HUGMESH_PORTAGE_SYNC:-1}" \
                 HUGMESH_PORTAGE_MAX_AGE_H="${HUGMESH_PORTAGE_MAX_AGE_H:-0}" \
                 /bin/bash /tmp/hugmesh-sync-portage-tree.sh || rc=$?
        rm -f "${sysroot}/tmp/hugmesh-sync-portage-tree.sh"
    fi
    [ "${rc}" -eq 0 ] || echo "[portage-config] WARN: portage tree sync step exited ${rc} — continuing on the existing tree" >&2
    return 0
}

pcs_sync_dir() {
    local src="${1:?pcs_sync_dir: src required}" dest="${2:?pcs_sync_dir: dest required}" f base
    [ -d "${src}" ] || { echo "[portage-config] ERROR: spec dir missing: ${src}" >&2; return 1; }
    mkdir -p "${dest}"
    for f in "${dest}"/*; do
        [ -e "${f}" ] || continue          # empty dest glob
        base="${f##*/}"
        if [ ! -e "${src}/${base}" ]; then
            echo "[portage-config] pruning stale ${dest##*sysroot}/${base} (removed from specs)"
            # -rf, not -f: portage/env legitimately contains SUBDIRECTORIES
            # (specs-x86/portage/env/{app-office,dev-qt}), so a stale entry can be a
            # directory and `rm -f` would leave it behind forever.
            rm -rf -- "${f}" || return 1
        fi
    done
    # Copy everything present (tolerate an empty spec dir: some platforms have no
    # package.env entries). -R because portage/env nests one level: the pre-sync
    # code this replaced was `cp -r .../env/* ...` and dropping the recursion made
    # `cp` refuse every directory ("omitting directory"), fail the helper, and abort
    # EVERY x86 build at the spec-install step. -R (not -a) matches that original
    # behaviour: content + mode, no ownership games on a sysroot the builder owns.
    for f in "${src}"/*; do
        [ -e "${f}" ] || return 0
        # replace rather than nest: without this, cp -R of a directory INTO an
        # existing same-named directory would create dest/<name>/<name>.
        [ -d "${f}" ] && rm -rf -- "${dest}/${f##*/}"
        cp -R -- "${f}" "${dest}/" || return 1
    done
}

# pcs_prefer_binary_apps MAPFILE < atoms  >  atoms
#
# Heavy userland apps (firefox, thunderbird, libreoffice) that Gentoo also ships as a
# prebuilt -bin package: replace each SOURCE atom listed in MAPFILE ("<source> <bin>")
# with its -bin twin so an image build does not compile them for hours (a source
# firefox build was SIGTERMed by the low-memory killer mid-compile and, with
# --keep-going, silently dropped from the image / failed it — 2026-12-23). Atoms
# not in the map pass through untouched; the output is de-duplicated, first
# occurrence kept (the full desktop list already names firefox-bin). Reads one
# atom per line on stdin, writes one per line. A missing/empty MAPFILE is a no-op.
pcs_prefer_binary_apps() {
    local map="$1"
    if [ ! -s "${map}" ]; then cat; return 0; fi
    awk -v mapfile="${map}" '
        BEGIN {
            while ((getline line < mapfile) > 0) {
                sub(/#.*/, "", line)
                if (split(line, f, /[ \t]+/) >= 2 && f[1] != "" && f[2] != "") m[f[1]] = f[2]
            }
        }
        NF { a = ($1 in m) ? m[$1] : $1; if (!(a in seen)) { seen[a] = 1; print a } }
    '
}
