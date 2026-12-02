#!/usr/bin/env bash
# snapshot-src.sh SRC WORK_DIR [REF] — freeze the generator source for ONE image build.
#
# WHY: the builder container bind-mounts the generator checkout at /src and a build runs for
# hours (a thick desktop took ~24 h). Other sessions switch branches in that SAME checkout, so a
# file the build needs late (scripts/_x86-kernel-asserts.sh at the kernel step) can vanish
# mid-run: "install: cannot stat '/src/scripts/_x86-kernel-asserts.sh'". A build must therefore
# run from a private copy that nothing else touches.
#
# WHAT: copies the TRACKED files plus untracked-but-not-ignored ones (a new file a modified
# script already references) into <WORK_DIR>/src-snapshots/<utc>-<sha>-<pid>/ and writes the
# builder's own manifest (.hugmesh-bundle-files, tracked files only: what bundle-source ships),
# so the builder never needs a .git in the snapshot. Gitignored local config the build reads
# (SRC_OVERLAY, default: brand.conf) is overlaid from SRC. Never copies out/ or .git.
#   REF = a git ref (the Makefile default is origin/main = the LATEST source), fetched first when
#         it is a remote ref; the working tree's own edits are NOT included.
#   REF = worktree (or empty) -> the CURRENT working tree (tracked files as on disk + untracked),
#         frozen: use it to build local uncommitted work.
# Prints ONLY the snapshot dir on stdout (the Makefile captures it); notes go to stderr. On any
# failure it warns LOUDLY and prints SRC itself — a build is never blocked, but the race is back.
# Snapshots older than SRC_SNAPSHOT_KEEP_DAYS (default 14) are pruned.
set -u
SRC="${1:?usage: snapshot-src.sh SRC WORK_DIR [REF]}"; WORK="${2:?WORK_DIR}"; REF="${3:-}"
[ "${REF}" = worktree ] && REF=""
OVERLAY="${SRC_OVERLAY-brand.conf}"; KEEP_DAYS="${SRC_SNAPSHOT_KEEP_DAYS:-14}"
say() { echo "[snapshot-src] $*" >&2; }
fallback() { say "WARNING: $1 — building from the LIVE checkout ${SRC}; a branch switch during the build can remove files it needs"; echo "${SRC}"; exit 0; }
G() { git -c safe.directory="${SRC}" -C "${SRC}" "$@"; }

[ -d "${SRC}" ] || fallback "source dir missing"
top="$(G rev-parse --show-toplevel 2>/dev/null)" || top=""
if [ -z "${top}" ] || [ "$(cd "${top}" && pwd -P)" != "$(cd "${SRC}" && pwd -P)" ]; then
    # Already a bundled/exported tree (no .git): nothing to freeze from.
    if [ -s "${SRC}/.hugmesh-bundle-files" ]; then say "not a git checkout (bundled tree) — using it as is"; echo "${SRC}"; exit 0; fi
    fallback "${SRC} is not the top of a git checkout"
fi

tmp="$(mktemp -d "${TMPDIR:-/tmp}/snapsrc.XXXXXX")" || fallback "no temp dir"
trap 'rm -rf "${tmp}"' EXIT
tracked="${tmp}/tracked.lst"; extra="${tmp}/extra.lst"; : > "${extra}"

if [ -n "${REF}" ]; then
    case "${REF}" in */*) timeout 60 git -c safe.directory="${SRC}" -C "${SRC}" fetch -q "${REF%%/*}" 2>/dev/null \
        || say "note: fetch of ${REF%%/*} failed or timed out — using the local ${REF}";; esac
    sha="$(G rev-parse --verify -q "${REF}^{commit}")" || fallback "ref ${REF} not found"
    G ls-tree -r -z --name-only "${sha}" > "${tracked}" || fallback "cannot list ${REF}"
else
    sha="$(G rev-parse --short=10 HEAD 2>/dev/null || echo nohead)"
    G ls-files -z > "${tracked}" || fallback "git ls-files failed"
    G ls-files -z --others --exclude-standard > "${extra}" 2>/dev/null || true
fi
[ -s "${tracked}" ] || fallback "empty file list"
sha="${sha:0:10}"

dest="${WORK}/src-snapshots/$(date -u +%Y%m%dT%H%M%SZ)-${sha}-$$"
mkdir -p "${dest}" || fallback "cannot create ${dest}"
copy_list() { # NUL list file, from the working tree
    # Files git lists but that are gone on disk are dropped (tar would fail on them).
    local f out="${tmp}/exist.lst"; : > "${out}"
    while IFS= read -r -d '' f; do
        case "${f}" in ''|/*|..|../*|*/..|*/../*|out|out/*|.git|.git/*) continue;; esac
        { [ -e "${SRC}/${f}" ] || [ -L "${SRC}/${f}" ]; } && [ ! -d "${SRC}/${f}" -o -L "${SRC}/${f}" ] && printf '%s\0' "${f}" >> "${out}"
    done < "$1"
    [ ! -s "${out}" ] || tar -C "${SRC}" --null -T "${out}" -cf - | tar -C "${dest}" -xf -
}
if [ -n "${REF}" ]; then
    G archive "${sha}" | tar -C "${dest}" -xf - || { rm -rf "${dest}"; fallback "git archive ${REF} failed"; }
    mf="${tracked}"
else
    copy_list "${tracked}" || { rm -rf "${dest}"; fallback "copy failed"; }
    copy_list "${extra}"   || { rm -rf "${dest}"; fallback "copy of untracked files failed"; }
    mf="${tmp}/exist.manifest"; : > "${mf}"
    while IFS= read -r -d '' f; do [ -e "${dest}/${f}" ] || [ -L "${dest}/${f}" ] && printf '%s\0' "${f}" >> "${mf}"; done < "${tracked}"
fi
for o in ${OVERLAY}; do
    [ -f "${SRC}/${o}" ] && { mkdir -p "$(dirname "${dest}/${o}")"; cp -p "${SRC}/${o}" "${dest}/${o}"; }
done
cp "${mf}" "${dest}/.hugmesh-bundle-files" || { rm -rf "${dest}"; fallback "cannot write the bundle manifest"; }
[ -s "${dest}/.hugmesh-bundle-files" ] || { rm -rf "${dest}"; fallback "empty manifest"; }

# Freshness notice: how far is the source being built behind the latest main?
if [ -z "${REF}" ] && behind="$(G rev-list --count HEAD..origin/main 2>/dev/null)" && [ "${behind:-0}" -gt 0 ]; then
    say "NOTE: this source is ${behind} commit(s) behind origin/main — build the latest with the default SRC_REF=origin/main (you chose worktree)"
fi
find "${WORK}/src-snapshots" -mindepth 1 -maxdepth 1 -type d -mtime "+${KEEP_DAYS}" -exec rm -rf {} + 2>/dev/null || true
say "frozen ${REF:-working tree} (${sha}) -> ${dest}"
echo "${dest}"
