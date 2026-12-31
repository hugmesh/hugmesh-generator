#!/usr/bin/env bash
# test-todo-census.sh: scripts/todo-census.py counts open work, not matching lines (#326, item 5).
set -u
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
P=0; F=0
is() { if [ "$2" = "$3" ]; then P=$((P+1)); echo "ok   $1"; else F=$((F+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
count() { python3 "${here}/scripts/todo-census.py" "$1"; }
repo() { mkdir -p "$W/$1"; git -C "$W/$1" init -q; }

repo names
printf 'ROLE_MASTODON\nMASTODON_URL=x\nTODO_FILE=y\nmy_TODO=z\ntodo list\n' > "$W/names/a.sh"
git -C "$W/names" add -A
is "MASTODON and identifiers are not markers" "$(count "$W/names")" "names: 0 (0 tagged, 0 untagged)"

repo tags
printf '# TODO(sfu): one\n# still TODO(sfu)\n# FIXME(other): two\n' > "$W/tags/a.sh"
printf '// TODO(sfu) again\n' > "$W/tags/b.ts"
git -C "$W/tags" add -A
is "one tag is one item across lines and files" "$(count "$W/tags")" "tags: 2 (2 tagged, 0 untagged)"
is "the item says how many lines carry it" \
  "$(python3 "${here}/scripts/todo-census.py" --tsv "$W/tags" | awk -F'\t' '$5=="sfu"{print $2":"$3" x"$6}')" "a.sh:1 x3"

repo plain
printf '# TODO: a\n# FIXME b\n# TODO and TODO on one line\nMASTODON TODO: c\n' > "$W/plain/a.sh"
git -C "$W/plain" add -A
is "an untagged marker counts once per line" "$(count "$W/plain")" "plain: 4 (0 tagged, 4 untagged)"

repo skip
mkdir -p "$W/skip/docs"
printf 'TODO\n' | tee "$W/skip/x.min.js" "$W/skip/package-lock.json" > "$W/skip/docs/roadmap-todos.tsv"
printf 'TODO\0\n' > "$W/skip/x.bin"
git -C "$W/skip" add -A
printf 'TODO\n' > "$W/skip/untracked.sh"
is "generated, binary and untracked files are left out" "$(count "$W/skip")" "skip: 0 (0 tagged, 0 untagged)"

mkdir "$W/nogit"
GIT_CEILING_DIRECTORIES="$W" count "$W/nogit" >/dev/null 2>&1; is "a folder that is no checkout fails" "$?" "1"
python3 "${here}/scripts/todo-census.py" >/dev/null 2>&1; is "no argument is a usage error" "$?" "2"

echo "== ${P} passed, ${F} failed =="
[ "$F" -eq 0 ]
