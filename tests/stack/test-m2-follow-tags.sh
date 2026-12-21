#!/usr/bin/env bash
# test-m2-follow-tags.sh: offline guard for tests/stack/m2-follow-tags.py and its use in
# m2-bootstrap.sh. A consumer that asks for a net.hugmesh version PINS does not list must
# be built from the library repo's release tag instead of dying at image build time with
# "Non-resolvable parent POM" (2026-12-20, admin-bff -> hugmesh-parent 2.10.0-beta.4).
# Local file:// repos stand in for github.com/hugmesh; no docker, no network.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FOLLOW="${HERE}/m2-follow-tags.py"
BOOT="${HERE}/m2-bootstrap.sh"
T="$(mktemp -d "${TMPDIR:-/tmp}/m2-follow.XXXXXX")"
trap 'rm -rf "${T}"' EXIT
fails=0
ok()  { echo "  ok   $*"; }
bad() { echo "  FAIL $*"; fails=$((fails+1)); }
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid

lib() { # repo version pom-body -> bare repo ${T}/base/<repo>.git with annotated tag v<version>
  local repo="$1" ver="$2" w="${T}/work/$1"
  mkdir -p "${w}" "${T}/base"
  [ -d "${w}/.git" ] || git -C "${w}" init -q
  printf '%s\n' "$3" > "${w}/pom.xml"
  git -C "${w}" add pom.xml && git -C "${w}" commit -qm "Release: version ${ver}"
  git -C "${w}" tag -a "v${ver}" -m "v${ver}"
  rm -rf "${T}/base/${repo}.git"; git clone -q --bare "${w}" "${T}/base/${repo}.git"
}
P='<project xmlns="http://maven.apache.org/POM/4.0.0"><modelVersion>4.0.0</modelVersion>'
lib hugmesh-build-config 0.9.0 "${P}<groupId>net.hugmesh</groupId><artifactId>hugmesh-build-config</artifactId><version>0.9.0</version></project>"
lib hugmesh-parent 3.0.0-beta.2 "${P}<groupId>net.hugmesh</groupId><artifactId>hugmesh-parent</artifactId><version>3.0.0-beta.2</version><packaging>pom</packaging><properties><hugmesh-commons.version>4.0.0</hugmesh-commons.version><hugmesh-build-config.version>0.9.0</hugmesh-build-config.version></properties></project>"
lib hugmesh-commons 4.0.0 "${P}<parent><groupId>net.hugmesh</groupId><artifactId>hugmesh-parent</artifactId><version>3.0.0-beta.2</version></parent><artifactId>hugmesh-commons</artifactId><version>4.0.0</version></project>"

corpus() { # dir parent-version
  mkdir -p "$1/hugmesh-thing-bff-api"
  printf '%s\n' "${P}<parent><groupId>net.hugmesh</groupId><artifactId>hugmesh-parent</artifactId><version>$2</version></parent><artifactId>thing</artifactId><version>1.0</version><dependencies><dependency><groupId>net.hugmesh</groupId><artifactId>hugmesh-commons</artifactId></dependency></dependencies></project>" \
    > "$1/hugmesh-thing-bff-api/pom.xml"
}
corpus "${T}/src" 3.0.0-beta.2
mkdir -p "${T}/m2"
run() { printf '%s' "${PINLINES:-}" | python3 "${FOLLOW}" --stack-src "${T}/src" --m2-repo "${T}/m2" --src-dir "${T}/cache" --git-base "file://${T}/base" "$@"; }

echo "-- 1) an unpinned parent is followed to its tag, with what it manages, in build order --"
out="$(run)"; rc=$?
want="$(printf '%s\n' \
  "hugmesh-build-config|$(git -C "${T}/work/hugmesh-build-config" rev-parse HEAD)|hugmesh-build-config|0.9.0|jar|net/hugmesh" \
  "hugmesh-parent|$(git -C "${T}/work/hugmesh-parent" rev-parse HEAD)|hugmesh-parent|3.0.0-beta.2|pom|net/hugmesh" \
  "hugmesh-commons|$(git -C "${T}/work/hugmesh-commons" rev-parse HEAD)|hugmesh-commons|4.0.0|jar+tests|net/hugmesh")"
[ "${rc}" = 0 ] && [ "${out}" = "${want}" ] && ok "three rows, peeled commits, build-config < parent < commons" \
  || bad "rc=${rc}, got:"$'\n'"${out}"$'\n'"want:"$'\n'"${want}"

echo "-- 2) PINS wins: a pinned coordinate is not followed --"
PINLINES="hugmesh-parent|deadbeef|hugmesh-parent|3.0.0-beta.2|pom|net/hugmesh"$'\n'
out="$(run)"; rc=$?
printf '%s\n' "${out}" | grep '|hugmesh-parent|' >/dev/null && bad "pinned parent was followed: ${out}" || ok "pinned parent left to PINS"
unset PINLINES

echo "-- 3) a cached coordinate is not followed --"
mkdir -p "${T}/m2/net/hugmesh/hugmesh-commons/4.0.0"
touch "${T}/m2/net/hugmesh/hugmesh-commons/4.0.0/hugmesh-commons-4.0.0."{pom,jar} "${T}/m2/net/hugmesh/hugmesh-commons/4.0.0/hugmesh-commons-4.0.0-tests.jar"
out="$(run)"; printf '%s\n' "${out}" | grep '|hugmesh-commons|' >/dev/null && bad "cached commons was followed" || ok "cached commons skipped"
rm -rf "${T}/m2/net"

echo "-- 4) a version with no release tag is refused by name (exit 3) --"
corpus "${T}/src" 9.9.9
out="$(run 2>&1)"; rc=$?
[ "${rc}" = 3 ] && printf '%s' "${out}" | grep 'hugmesh-parent:9.9.9' >/dev/null && ok "exit 3 naming 9.9.9" || bad "rc=${rc}: ${out}"

echo "-- 5) --check is offline and names the unpinned, uncached coordinate --"
corpus "${T}/src" 3.0.0-beta.2
out="$(run --check --git-base file:///nonexistent)"; rc=$?
[ "${rc}" = 1 ] && printf '%s' "${out}" | grep 'hugmesh-parent:3.0.0-beta.2' >/dev/null && ok "check exit 1, names the parent" || bad "rc=${rc}: ${out}"

echo "-- 6) m2-bootstrap.sh's check mode (stack-m2-check) sees it, so the Docker lane re-bootstraps --"
out="$(M2_CHECK_PINS=1 M2_CACHE="${T}/mc" STACK_SRC="${T}/src" bash "${BOOT}" 2>&1)"; rc=$?
[ "${rc}" != 0 ] && printf '%s' "${out}" | grep 'hugmesh-parent:3.0.0-beta.2' >/dev/null && ok "check mode fails and names it" || bad "rc=${rc}: ${out}"
out="$(M2_FOLLOW_TAGS=0 M2_CHECK_PINS=1 M2_CACHE="${T}/mc" STACK_SRC="${T}/src" bash "${BOOT}" 2>&1)"
printf '%s' "${out}" | grep 'hugmesh-parent:3.0.0-beta.2' >/dev/null && bad "M2_FOLLOW_TAGS=0 still followed" || ok "M2_FOLLOW_TAGS=0 turns it off"

[ "${fails}" -eq 0 ] && echo "PASS m2-follow-tags" || { echo "FAIL m2-follow-tags (${fails})"; exit 1; }
