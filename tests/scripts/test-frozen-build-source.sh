#!/usr/bin/env bash
# test-frozen-build-source.sh — images are built from a FROZEN, LATEST source against a FRESH tree.
#
#  1. scripts/snapshot-src.sh: the builder's /src is a private copy, so a branch switch in the
#     shared checkout mid-build can no longer remove a file the build needs later
#     (the 2026-11-28 thick desktop died ~24 h in: "install: cannot stat
#     '/src/scripts/_x86-kernel-asserts.sh'"). REF=origin/main fetches and freezes the LATEST.
#  2. scripts/sync-portage-tree.sh: every image refreshes the Gentoo tree (default: always).
#  3. wiring: Makefile mounts the snapshot; every builder calls pcs_sync_portage_tree before it
#     emerges anything; the x86 kernel is keyworded ~amd64 (newest).
# Hermetic: temp git repos + a bare "origin", shims on PATH; no network, no root, no docker.
set -u
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
fail=0
ok()  { echo "  PASS $1"; }
bad() { echo "  FAIL $1"; shift; [ $# -gt 0 ] && printf '      %s\n' "$@"; fail=1; }
chk() { local n="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$n"; else bad "$n"; fi; }
GIT() { git -c user.name=t -c user.email=t@t -c commit.gpgsign=false -c init.defaultBranch=main "$@"; }

mkrepo() { # dir
  rm -rf "$1"; GIT init -q "$1"; ( cd "$1"
    mkdir -p scripts out; echo base > a.txt; printf '#!/bin/sh\n' > scripts/_kernel-asserts.sh; ln -s a.txt link
    echo gone > gone.txt; printf 'brand.conf\njunk.tmp\nout/\n' > .gitignore
    GIT add -A; GIT commit -qm base )
}
mkrepo "$T/src"
bare="$T/origin.git"; GIT init -q --bare "$bare"; ( cd "$T/src"; GIT remote add origin "$bare"; GIT push -q origin main:main; GIT fetch -q origin )
cd "$T/src"
echo local-edit >> a.txt; echo new > untracked-new.txt; echo "BRAND=x" > brand.conf; echo j > junk.tmp; echo big > out/artifact; rm gone.txt
W="$T/work"; SNAP="$REPO/scripts/snapshot-src.sh"

echo "=== 1. snapshot-src.sh, working-tree mode ==="
d="$(bash "$SNAP" "$T/src" "$W" worktree 2>"$T/err")"
chk "prints one snapshot dir under WORK_DIR/src-snapshots" test -d "$d" -a "$(dirname "$d")" = "$W/src-snapshots"
chk "tracked file copied with the working-tree edit"        grep -q local-edit "$d/a.txt"
chk "untracked-but-not-ignored file copied"                 test -f "$d/untracked-new.txt"
chk "gitignored brand.conf overlaid (the build reads it)"   test -f "$d/brand.conf"
chk "other gitignored junk NOT copied"                      test ! -e "$d/junk.tmp"
chk "out/ NOT copied"                                       test ! -e "$d/out"
chk ".git NOT copied"                                       test ! -e "$d/.git"
chk "symlink preserved as a symlink"                        test -L "$d/link"
chk "tracked file deleted on disk is skipped, no error"     test ! -e "$d/gone.txt"
chk "builder manifest .hugmesh-bundle-files written"        test -s "$d/.hugmesh-bundle-files"
chk "manifest lists tracked a.txt"                          bash -c "tr '\\0' '\\n' < '$d/.hugmesh-bundle-files' | grep -qx a.txt"
chk "manifest does NOT list the untracked file"             bash -c "! tr '\\0' '\\n' < '$d/.hugmesh-bundle-files' | grep -qx untracked-new.txt"
chk "manifest does NOT list the deleted file"               bash -c "! tr '\\0' '\\n' < '$d/.hugmesh-bundle-files' | grep -qx gone.txt"

echo "=== 2. THE BUG: a branch switch after the snapshot cannot remove a file the build needs ==="
( cd "$T/src"; git stash -q -u 2>/dev/null; GIT checkout -q --orphan old-branch; git rm -rfq . ; echo old > old.txt; GIT add old.txt; GIT commit -qm old )
chk "live checkout no longer has scripts/_kernel-asserts.sh" test ! -e "$T/src/scripts/_kernel-asserts.sh"
chk "snapshot STILL has scripts/_kernel-asserts.sh"          test -f "$d/scripts/_kernel-asserts.sh"
( cd "$T/src"; GIT checkout -qf main 2>/dev/null; git stash pop -q 2>/dev/null; true )

echo "=== 3. snapshot-src.sh, REF mode tracks the LATEST ==="
( cd "$T/src"; GIT checkout -qf main 2>/dev/null; echo newest > latest.txt; GIT add latest.txt; GIT commit -qm latest; GIT push -q origin main:main )
# a second clone-less commit lands on origin AFTER our last fetch: REF=origin/main must fetch it
mkrepo "$T/other"; ( cd "$T/other"; GIT remote add origin "$bare"; GIT fetch -q origin; GIT reset -q --hard origin/main; echo landed-on-origin > landed.txt; GIT add landed.txt; GIT commit -qm landed; GIT push -q origin HEAD:main )
d2="$(bash "$SNAP" "$T/src" "$W" origin/main 2>>"$T/err")"
chk "REF=origin/main fetched and froze the newest commit"   test -f "$d2/landed.txt"
chk "REF mode excludes the working tree's uncommitted edit" bash -c "! grep -q local-edit '$d2/a.txt'"
chk "REF mode has no .git and has a manifest"               bash -c "test ! -e '$d2/.git' && test -s '$d2/.hugmesh-bundle-files'"
chk "REF mode still overlays brand.conf"                    test -f "$d2/brand.conf"
bash "$SNAP" "$T/src" "$W" no/such-ref >"$T/o3" 2>"$T/e3"
chk "unknown ref: WARNS and falls back to the live checkout (never blocks)" bash -c "grep -q WARNING '$T/e3' && [ \"\$(cat '$T/o3')\" = '$T/src' ]"

echo "=== 4. behind-main notice and non-git sources ==="
( cd "$T/src"; GIT checkout -qf -B behind HEAD~1 2>/dev/null; true ); bash "$SNAP" "$T/src" "$W" worktree >/dev/null 2>"$T/e4"
chk "worktree mode on an old branch says how far behind origin/main" grep -q 'behind origin/main' "$T/e4"
mkdir -p "$T/bundled"; echo x > "$T/bundled/f"; printf 'f\0' > "$T/bundled/.hugmesh-bundle-files"
chk "bundled (non-git) tree with a manifest is used as is"          test "$(bash "$SNAP" "$T/bundled" "$W" origin/main 2>/dev/null)" = "$T/bundled"
mkdir -p "$T/plain"; chk "plain dir: warns and returns it"          bash -c "[ \"\$(bash '$SNAP' '$T/plain' '$W' origin/main 2>'$T/e5')\" = '$T/plain' ] && grep -q WARNING '$T/e5'"

echo "=== 5. sync-portage-tree.sh ==="
SYNC="$REPO/scripts/sync-portage-tree.sh"; mkdir -p "$T/sbin" "$T/tree/metadata"
for c in emerge-webrsync emaint; do printf '#!/usr/bin/env bash\necho "%s $*" >> "$SYNC_CALLS"; [ "${FAIL_%s:-0}" = 1 ] && exit 1; date -u +"%%a, %%d %%b %%Y %%H:%%M:%%S +0000" > "$HUGMESH_PORTAGE_TREE/metadata/timestamp.chk"; exit 0\n' "$c" "$(echo $c | tr a-z- A-Z_)" > "$T/sbin/$c"; chmod +x "$T/sbin/$c"; done
stamp() { date -u -d "$1 hours ago" +"%a, %d %b %Y %H:%M:%S +0000" > "$T/tree/metadata/timestamp.chk"; }
sy() { : > "$T/calls"; env PATH="$T/sbin:$PATH" SYNC_CALLS="$T/calls" HUGMESH_PORTAGE_TREE="$T/tree" "$@" bash "$SYNC" 2>"$T/se"; echo "rc=$?" > "$T/rc"; }
stamp 100; sy; chk "stale tree (100h) -> emerge-webrsync runs"          grep -q '^emerge-webrsync' "$T/calls"
stamp 0;   sy; chk "DEFAULT syncs EVERY image even when the tree is fresh" grep -q '^emerge-webrsync' "$T/calls"
stamp 1;   sy HUGMESH_PORTAGE_MAX_AGE_H=6; chk "MAX_AGE_H=6 skips a 1h-old tree" test ! -s "$T/calls"
stamp 100; sy HUGMESH_PORTAGE_SYNC=0;     chk "HUGMESH_PORTAGE_SYNC=0 skips"   test ! -s "$T/calls"
stamp 100; sy FAIL_EMERGE_WEBRSYNC=1;     chk "webrsync failure falls back to emaint sync" grep -q '^emaint' "$T/calls"
stamp 100; sy FAIL_EMERGE_WEBRSYNC=1 FAIL_EMAINT=1; chk "both fail: warns with the tree age, rc 0, never fatal" bash -c "grep -q 'WARNING' '$T/se' && grep -q 'rc=0' '$T/rc'"
stamp 100; sy; chk "reports the new age after a sync"                    grep -q 'synced: tree is now' "$T/se"

echo "=== 6. pcs_sync_portage_tree (lib) ==="
mkdir -p "$T/root/tmp"; printf '#!/usr/bin/env bash\necho "chroot $*" >> "$T/chrootcalls"\n' > "$T/sbin/chroot"; chmod +x "$T/sbin/chroot"
libcall() { : > "$T/chrootcalls"; env T="$T" PATH="$T/sbin:$PATH" bash -c "source '$REPO/scripts/_portage-config-lib.sh'; $1" 2>"$T/le"; }
libcall "hostguard_mutation_allowed() { return 0; }; pcs_sync_portage_tree '$T/root'; pcs_sync_portage_tree '$T/root'"
chk "with a SYSROOT it syncs INSIDE the chroot, exactly once per run" test "$(grep -c '^chroot' "$T/chrootcalls")" = 1
chk "chroot call carries HUGMESH_SYNC_IN_CHROOT=1"                    grep -q 'HUGMESH_SYNC_IN_CHROOT=1' "$T/chrootcalls"
chk "staged script is removed from the sysroot afterwards"           test ! -e "$T/root/tmp/hugmesh-sync-portage-tree.sh"
libcall "hostguard_mutation_allowed() { return 1; }; pcs_sync_portage_tree '$T/root'"
chk "non-disposable root: no chroot call, host tree left alone"       test ! -s "$T/chrootcalls"

echo "=== 7. wiring ==="
for f in "$REPO"/build-*-stage4.sh; do b="$(basename "$f")"
  case "$b" in *x86*)
    chk "$b: pcs_sync_portage_tree runs inside mount_chroot" awk '/^mount_chroot\(\)/{m=1} m&&/pcs_sync_portage_tree "\$\{SYSROOT\}"/{f=1} m&&/^}/{exit !f}' "$f";;
  *) chk "$b: syncs before the first host emerge (HOST_POLICY_TOOLS block)" awk '/^pcs_sync_portage_tree$/{c=NR} /^if \[ "\$\{#HOST_POLICY_TOOLS\[@\]\}" -ne 0 \]; then$/{p=NR} END{exit !(c && p && c<p && p-c<6)}' "$f";; esac
done
chk "x86 kernel keyworded ~amd64 for every role (newest gentoo-sources)" grep -qx 'sys-kernel/gentoo-sources ~amd64' "$REPO/specs-x86/portage/package.accept_keywords/kernel"
mk() { make -C "$REPO" -n -s "$@" 2>/dev/null; }
out="$(mk x86-pki WORK_DIR="$T/mkwork" SRC_REF=worktree | grep -E 'docker run')"
chk "Makefile mounts a SNAPSHOT as /src (not the live checkout)" bash -c "echo '$out' | grep -qE -- '-v $T/mkwork/src-snapshots/[^ ]+:/src' && ! echo '$out' | grep -qF -- '-v $REPO:/src'"
out="$(mk x86-pki WORK_DIR="$T/mkwork" SRC_SNAPSHOT=0 | grep -E 'docker run')"
chk "SRC_SNAPSHOT=0 restores the live mount"                     bash -c "echo '$out' | grep -qF -- '-v $REPO:/src'"
chk "Makefile defaults SRC_REF to origin/main"                   grep -qE '^SRC_REF +\?= +origin/main$' "$REPO/Makefile"
chk "container is told HUGMESH_PORTAGE_SYNC / MAX_AGE_H"         grep -q -- '-e HUGMESH_PORTAGE_SYNC -e HUGMESH_PORTAGE_MAX_AGE_H' "$REPO/Makefile"
echo "=== 8. persistent shared asset root (SHARED_ASSETS_DIR) ==="
out="$(mk x86-pki WORK_DIR="$T/mkwork" SRC_REF=worktree | grep -E 'docker run')"
chk "unset: no /shared mount and no HUGMESH_SHARED_ASSETS (behaviour unchanged)" bash -c "! echo '$out' | grep -qE -- ':/shared|HUGMESH_SHARED_ASSETS'"
out="$(mk x86-pki WORK_DIR="$T/mkwork" SRC_REF=worktree SHARED_ASSETS_DIR="$T/persist" | grep -E 'docker run')"
chk "set: the dir is mounted read-write at /shared"                              grep -qF -- "-v '$T/persist':/shared" <<<"$out"
chk "set: the builder is told HUGMESH_SHARED_ASSETS=/shared"                     bash -c "echo '$out' | grep -qF -- '-e HUGMESH_SHARED_ASSETS=/shared'"
chk "set: the dir is created by make (owned by the operator, not docker)"        test -d "$T/persist"
out2="$(mk x86-pki WORK_DIR="$T/mkwork2" SRC_REF=worktree SHARED_ASSETS_DIR="$T/persist" | grep -E 'docker run')"
chk "two different WORK_DIRs share the same /shared host dir"                    grep -qF -- "-v '$T/persist':/shared" <<<"$out2"
chk "the lib honours HUGMESH_SHARED_ASSETS (the env the Makefile sets)"          grep -q 'HUGMESH_SHARED_ASSETS:-' "$REPO/scripts/_shared-assets-lib.sh"
[ "$fail" = 0 ] && echo "ALL PASS" || { echo FAILED; exit 1; }
