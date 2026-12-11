#!/usr/bin/env bash
# test-m2-bootstrap.sh — guards the private-maven bootstrap that a COLD local-mesh
# bring-up depends on, and the shell bug class that silently broke it.
#
# THE BUG: build_one()'s `docker run` carried its explanatory comment BETWEEN the
# image argument and the `mvn` command, inside the backslash continuation:
#
#     docker run --rm \
#       -v … -v … -w /work \
#       "${MAVEN_IMAGE}" \
#       # -Dhugmesh.analysis.skip=true is the parent POM's OWN switch …
#       mvn -B -ntp -s /usr/share/maven/ref/settings-docker.xml install …
#
# A `\` continuation joins the NEXT line, that line began with `#`, so bash read
# the whole thing as `docker run … "${MAVEN_IMAGE}"   # comment…` — the container
# launched with NO mvn command (the image's default CMD), the logical line ended
# at the comment, and the `mvn … install` lines below ran as a SEPARATE command
# ON THE HOST against a settings path that only exists inside the container.
# Reproduced verbatim with stub docker/mvn functions:
#     DOCKER GOT: --rm -v cache:/ref maven:image
#     MVN RAN ON HOST with: -B install -DskipTests
# So build_one could never populate the cache, `make stack-m2-bootstrap` emitted
# no artifacts, and every COLD `make stack-up` then failed at the first
# private-maven consumer. `bash -n` does NOT catch this — it is valid bash that
# means something else.
#
# Section 2 is therefore a REPO-WIDE lint for that class, not just this one site.
#
# Pure static + stub-harness checks: no docker, no network, no maven, no root.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/../.." && pwd)"
BOOT="${HERE}/m2-bootstrap.sh"
# SELF-TEST SEAM, CHILD RUNS ONLY. Control (xviii) below must run this suite
# against a STAGED copy of m2-bootstrap.sh whose PINS table it has damaged, and a
# copy of the whole suite would lose REPO (compose.local.yaml, git ls-files) with
# it. The override is honoured only when M2_SELFTEST_CHILD is set, which nothing
# but this file's own controls sets, so a real run always reads the real table.
if [ -n "${M2_SELFTEST_CHILD:-}" ] && [ -n "${M2_SELFTEST_BOOT:-}" ]; then
  BOOT="${M2_SELFTEST_BOOT}"
fi

P=0; F=0
ok(){ echo "  PASS $*"; P=$((P+1)); }
bad(){ echo "  FAIL $*"; F=$((F+1)); }

# One cleanup list, one trap. Two sections below want a temp dir, and a second
# `trap … EXIT` REPLACES the first rather than adding to it — the earlier dir
# would just leak.
SCRATCH=""
scratch_dir(){ local d; d="$(mktemp -d "${TMPDIR:-/tmp}/${1:-m2-guard}.XXXXXX")"; SCRATCH="${SCRATCH} ${d}"; printf '%s' "${d}"; }
# shellcheck disable=SC2086
trap 'rm -rf ${SCRATCH}' EXIT

echo "== m2-bootstrap (cold local-mesh prerequisite) =="

echo "-- 1) build_one really runs maven INSIDE the container --"
[ -f "${BOOT}" ] && ok "m2-bootstrap.sh present" || { bad "m2-bootstrap.sh missing"; echo; echo "== ${P} passed, $((F+1)) failed =="; exit 1; }
bash -n "${BOOT}" && ok "m2-bootstrap.sh parses" || bad "m2-bootstrap.sh does not parse"

# Extract build_one's body and assert the docker invocation and the mvn command
# are ONE logical command. Joining the continuations is the honest way to ask
# "what does bash actually execute here?" rather than eyeballing the source.
BODY="$(awk '/^build_one\(\)/{f=1} f{print} f&&/^}/{exit}' "${BOOT}")"
[ -n "${BODY}" ] && ok "found build_one()" || bad "build_one() not found"
# Collapse backslash-continuations exactly as bash does, then look at the docker line.
JOINED="$(printf '%s\n' "${BODY}" | sed -e :a -e '/\\$/N; s/\\\n//; ta')"
DOCKER_LINE="$(printf '%s\n' "${JOINED}" | grep -E '^\s*docker run' | head -1)"
[ -n "${DOCKER_LINE}" ] && ok "build_one issues a docker run" || bad "no docker run in build_one"
case "${DOCKER_LINE}" in
  *mvn*) ok "the joined docker line CARRIES the mvn command (runs in the container)" ;;
  *)     bad "the joined docker line has NO mvn — maven would run on the HOST: ${DOCKER_LINE}" ;;
esac
# The settings file lives inside the container image mount; if mvn ever escapes to
# the host this path is the tell, so pin that it travels WITH the docker command.
case "${DOCKER_LINE}" in
  *"-s /usr/share/maven/ref/settings-docker.xml"*) ok "container settings.xml is on the docker command line" ;;
  *) bad "the in-container settings.xml path is not part of the docker command" ;;
esac
# A stray host-level mvn call in this script would mean the split reappeared.
if printf '%s\n' "${JOINED}" | grep -E '^\s*mvn ' >/dev/null; then
  bad "a bare 'mvn' runs at the top level of build_one — that executes on the HOST"
else
  ok "no host-level mvn invocation"
fi

echo "-- 2) repo-wide lint: no comment inside a backslash continuation --"
# A line of CODE ending in '\' followed by a comment line: the comment swallows
# the rest of the logical line and everything after it becomes separate commands.
# (A '\' inside a comment block is NOT a continuation — usage/help text is full of
# them — so only non-comment continuation lines count.)
HITS="$(cd "${REPO}" && for f in $(git ls-files '*.sh' 2>/dev/null); do
          awk -v F="$f" '
            { if (prev==1 && $0 ~ /^[[:space:]]*#/) print F":"NR": " $0
              prev = ($0 ~ /\\$/ && $0 !~ /^[[:space:]]*#/) ? 1 : 0 }' "$f"
        done 2>/dev/null)"
if [ -z "${HITS}" ]; then
  ok "no shell script hides a comment inside a line continuation"
else
  bad "comment(s) inside a backslash continuation — the command is silently truncated:"
  printf '%s\n' "${HITS}" | sed 's/^/         /'
fi

echo "-- 2b) PIN drift: every private version a sibling pom requests must be served --"
# The pins are point-in-time SHAs of moving repos, so they rot: on 2026-07-29 both
# BFFs had bumped to auth-core 2.4.1 upstream while the pin still said 2.4.0, and
# the operator's cold `make stack-up` died 25 minutes in at user-bff with
#   Could not find artifact systems.hugmesh:hugmesh-auth-core:jar:2.4.1 in gitlab-maven
# This guard cross-checks the PINS array against what the CLONED sibling poms
# actually request, so the drift fails HERE (and in CI once .stack-src exists)
# instead of mid-bring-up. Literal <version> elements only — property refs like
# ${hugmesh-commons.version} resolve to a literal elsewhere in the same pom, and
# python walks the real XML so comment blocks between artifactId and version
# (admin-bff's style) cannot hide a consumer the way they hide from grep.
# STACK_SRC honored like every other stack tool (Makefile, m2-bootstrap.sh,
# kind-load-images.sh) — a checkout that builds from a shared/external
# .stack-src would otherwise SKIP this leg forever. That silent SKIP is how the
# 2.4.1 -> 2.4.2 auth-core drift shipped: CI has no .stack-src, so the guard
# stayed green while every cold build was broken.
#
# ── 3rd+ OCCURRENCE OF THE SAME DRIFT, SO THE SKIP IS NOW GONE ───────────────
# Honouring STACK_SRC was not enough. lint:m2-bootstrap sets no STACK_SRC and a
# CI checkout has no .stack-src, so this leg still printed SKIP and the job still
# exited 0 — the guard was "fixed" and remained exactly as blind as before. An
# input the runner can never supply is not an input; it is an off switch.
#
# Two changes:
#   1. NO SOURCE => FAILURE whenever this runs unattended ($CI set, or
#      REQUIRE_STACK_SRC=1). A human at a terminal can opt out explicitly with
#      M2_PIN_DRIFT_SKIP=1; nothing else may skip.
#   2. CI gets a real corpus of its own. Rather than a full `make stack-clone`
#      (minutes, whole working trees), fetch ONLY each consumer's root files:
#        git clone --depth 1 --filter=blob:none --sparse
#      `--sparse` checks out "only files in the toplevel directory" (git-clone(1))
#      and `--filter=blob:none` defers every other blob, so each consumer costs
#      one small fetch and pom.xml is exactly what lands. A server that does not
#      advertise the filter capability is NOT a failure — verified against git
#      2.54.0 with uploadpack.allowFilter=false, which prints
#        warning: filtering not recognized by server, ignoring
#      and still exits 0 with the toplevel checkout intact. So the filter is a
#      pure optimisation and cannot turn this job red on its own.
#      NOT raw.githubusercontent: these repos are private there (raw answers 404
#      without a token) and CI is GitLab, whose job token is already wired into
#      CI_REPOSITORY_URL — the same clone recipe lint:reserved-prefixes uses.
# ── THE PIN TABLE IS THE SINGLE SOURCE OF TRUTH FOR THIS LEG ────────────────
# Parsed ONCE, ABOVE the corpus branch, because both halves need it: the walker
# needs the served (artifact, version) pairs AND the groupId(s) those artifacts
# publish under, and 2c's controls build their fixtures from the same table so
# they cannot rot into testing a coordinate nobody ships.
#
# THE GROUP IS DERIVED, NOT LITERAL. It used to be hard-coded `systems.hugmesh`
# inside the walker while the rebrand had moved every consumer pom to
# `net.hugmesh` — the same move m2-bootstrap.sh's have_artifact() was fixed for
# and this walker was not. Measured on 2026-09-06 against a fully populated
# .stack-src, the leg printed:
#     FAIL the pin-drift walk resolved ZERO systems.hugmesh coordinates … (vacuous green)
#     PASS every sibling-requested systems.hugmesh version matches its pin
# while hugmesh-admin-bff-api main was asking for hugmesh-auth-core 2.5.0 against
# a 2.4.2 pin — i.e. the guard written for exactly this drift was structurally
# incapable of seeing it, and the only thing that went red was the anti-vacuity
# counter, whose message pointed at the corpus rather than at the group filter.
# Deriving the group from PINS' own last field carries the guard along with the
# next coordinate move.
PIN_LINES="$(awk '/^PINS=\(/{f=1;next} f&&/^\)/{exit} f' "${BOOT}" \
             | sed -n 's/^[[:space:]]*"\(.*\)"[[:space:]]*$/\1/p')"

# ── THE TWO READERS OF THE PINS TABLE MUST AGREE ────────────────────────────
# The sed above is this guard's reading of the table; bash's is the one the
# bootstrap actually builds from. They differ on any line sed's anchored pattern
# does not match: `"…|2.5.0|jar|net/hugmesh"  # admin-bff main` is one perfectly
# good bash element and NO guard element, so the walker compared the consumers
# against a served set one version short and reported
#     FAIL PIN DRIFT … wants hugmesh-auth-core 2.5.0, registry serves 2.4.2
# while the registry would in fact serve 2.5.0 (#372 item 4). Red, but red with a
# false diagnosis that sends the reader to bump a pin that is already there.
# So evaluate ONLY the PINS=( … ) block in a fresh bash (never the whole script:
# it has `set -e` and M2_CACHE side effects) and compare the two readings line
# for line. Any difference fails here, by name, and the drift verdict below is
# withheld because the served set it would be computed from is known to be wrong.
PINS_PARSE_AGREE=1
PINS_BLOCK="$(awk '/^PINS=\(/{f=1} f{print} f&&/^\)/{exit}' "${BOOT}")"
GUARD_PIN_N="$(printf '%s\n' "${PIN_LINES}" | grep -c .)"
BASH_PIN_OUT="$(printf '%s\n' "${PINS_BLOCK}" 'printf "%s\n" "${#PINS[@]}" "${PINS[@]}"' \
                  | env -i PATH="${PATH}" bash --norc --noprofile -s 2>&1)"; BASH_PIN_RC=$?
BASH_PIN_N="$(printf '%s\n' "${BASH_PIN_OUT}" | head -1)"
BASH_PIN_LINES="$(printf '%s\n' "${BASH_PIN_OUT}" | tail -n +2)"
if [ -z "${PINS_BLOCK}" ] || [ "${BASH_PIN_RC}" -ne 0 ] || ! [[ "${BASH_PIN_N}" =~ ^[0-9]+$ ]]; then
  PINS_PARSE_AGREE=0
  bad "bash could not evaluate the PINS=( … ) block of ${BOOT##*/} (rc=${BASH_PIN_RC}), so the guard's parse of it cannot be cross-checked: $(printf '%s' "${BASH_PIN_OUT}" | head -3 | tr '\n' ' ')"
elif [ "${GUARD_PIN_N}" -ne "${BASH_PIN_N}" ] || [ "${PIN_LINES}" != "${BASH_PIN_LINES}" ]; then
  PINS_PARSE_AGREE=0
  bad "PINS parse disagrees: guard ${GUARD_PIN_N} vs bash ${BASH_PIN_N} — a PINS line this guard's sed does not read the way bash does (a trailing comment, an escape, an expansion); the drift verdict below is withheld because it would compare against the wrong served set. Lines that differ (< guard, > bash):"
  diff <(printf '%s\n' "${PIN_LINES}") <(printf '%s\n' "${BASH_PIN_LINES}") | grep -E '^[<>]' | sed 's/^/         /'
else
  ok "the guard's PINS parse agrees with bash's own reading of the table (${BASH_PIN_N} pins, line for line)"
fi

PINNED="$(printf '%s\n' "${PIN_LINES}" | awk -F'|' 'NF>=4{print $3"="$4}')"
PIN_GROUPS="$(printf '%s\n' "${PIN_LINES}" | awk -F'|' 'NF>=6{gsub(/\//,".",$6); print $6}' | sort -u | tr '\n' ' ')"
PIN_GROUPS="${PIN_GROUPS% }"
if [ -n "${PINNED}" ]; then
  ok "parsed $(printf '%s\n' "${PINNED}" | wc -l) pins from the PINS array"
else
  bad "could not parse the PINS array"
fi
if [ -n "${PIN_GROUPS}" ]; then
  ok "derived the private groupId(s) from the PINS table itself: ${PIN_GROUPS}"
else
  bad "could not derive a groupId from the PINS table — the walker would filter on nothing"
fi

# ── (xiii) A REPO PINNED AT TWO SHAs MUST BE BUILT CLEAN ─────────────────────
# build_one() builds in the PERSISTENT per-repo directory ${M2_CACHE}/src/<repo>,
# and ensure_src_at() re-detaches that SAME directory for every pin naming that
# repo. hugmesh-auth-core now carries two pins (2.4.2 for hugmesh-user-bff-api,
# 2.5.0 for hugmesh-admin-bff-api), so a cold run rebuilds one working tree at two
# SHAs back to back. Without `clean`, a class DELETED or RENAMED between them
# survives in target/classes and is packaged into the SECOND jar: the artifact
# exists, carries the right coordinate, and have_artifact() is satisfied — the
# staleness is invisible to every check downstream of it. Today's two SHAs happen
# to differ by 6 adds + 6 modifies and zero deletes/renames, so the hazard is
# inert; that is a property of one delta, not of the design, and it is not the
# sort of thing a future auth-core release will preserve on purpose.
#
# The demand is CONDITIONAL on the hazard actually existing: with one pin per repo
# there is no in-place rebuild and no reason to force a clean, so this asks for
# `clean` only while some repo carries more than one pin. A guard that demands it
# unconditionally would be asserting a preference; this one asserts a consequence.
DUP_PIN_REPOS="$(printf '%s\n' "${PIN_LINES}" | awk -F'|' 'NF>=2{print $1}' | sort | uniq -d | tr '\n' ' ')"
DUP_PIN_REPOS="${DUP_PIN_REPOS% }"
if [ -z "${PIN_LINES}" ]; then
  : # already reported above as an unparsable PINS array
elif [ -z "${DUP_PIN_REPOS}" ]; then
  ok "(xiii) no repo carries two pins, so build_one needs no in-place rebuild"
elif [ -z "${DOCKER_LINE}" ]; then
  bad "(xiii) ${DUP_PIN_REPOS} is pinned more than once but build_one's docker line could not be read, so 'clean' cannot be verified"
else
  case " ${DOCKER_LINE} " in
    # `-Dmaven.clean.skip=true` keeps the token `clean` on the line and makes
    # maven-clean-plugin a no-op, so the token test alone reported a clean that
    # never happens. Refuse the skip property anywhere on the joined line.
    *maven.clean.skip*) bad "(xiii) ${DUP_PIN_REPOS} is pinned more than once and build_one's mvn line sets maven.clean.skip, so 'clean' is a no-op and a class deleted between the SHAs would be packaged into the later jar: ${DOCKER_LINE}" ;;
    *" clean "*) ok "(xiii) ${DUP_PIN_REPOS} is pinned at two SHAs and build_one runs mvn clean, so the second build cannot package a stale class" ;;
    *) bad "(xiii) ${DUP_PIN_REPOS} is pinned more than once, so build_one rebuilds one working tree at two SHAs in place — but its mvn goals carry no 'clean', and a class deleted between the SHAs would be packaged into the later jar: ${DOCKER_LINE}" ;;
  esac
fi

SRC="${STACK_SRC:-${REPO}/.stack-src}"
have_poms() { [ -d "$1" ] && [ -n "$(find "$1" -mindepth 2 -maxdepth 2 -name pom.xml -print -quit 2>/dev/null)" ]; }

# ci_job_runs_suite <gitlab-ci.yml> -> 0 only when the `lint:m2-bootstrap:` job has a
# LIVE (uncommented) `script:` item that runs this suite. Scoped to the job block
# (from its header to the next top-level key) so another job's script line, or a
# comment that merely names the path, cannot satisfy it.
ci_job_runs_suite() {
  awk '
    /^lint:m2-bootstrap:[[:space:]]*$/ { inj=1; next }
    inj && /^[^[:space:]#]/            { inj=0 }
    inj && /^[[:space:]]+-[[:space:]]+(ba)?sh[[:space:]]+tests\/stack\/test-m2-bootstrap\.sh([[:space:]]|$)/ { found=1 }
    END { exit found ? 0 : 1 }
  ' "$1"
}

# Derive the Maven consumers from the file the cold stack build itself uses, so a
# new Java service cannot quietly escape the check: every ${STACK_SRC} build
# context in compose.local.yaml whose repo is a *-api, the gateway, actions, or
# hugmesh-remote-fragment (the repo's own words: "eight BFF/federation siblings"
# plus hugmesh-gateway and hugmesh-actions, see scripts/patch-stack-src.sh).
#
# hugmesh-remote-fragment IS ON THIS LIST BECAUSE IT IS A MAVEN CONSUMER, and it
# matched none of the name patterns: it is a first-party Spring Boot service, it is
# a ${STACK_SRC} build context in compose.local.yaml, and its pom requires
# net.hugmesh:hugmesh-commons with an EXPLICIT <version>2.1.0</version> — a real
# pin, not the parent-managed property the walk deliberately skips. The gap was
# measurable in this leg's own numbers: a full .stack-src resolved 21 coordinates
# while the CI sparse-fetch corpus resolved 20, and the missing one was
# remote-fragment's commons pin. The walk over a full local tree caught it anyway
# (it lists ${SRC}, not this array), so ONLY the CI path and this completeness
# assertion were blind — which is the worse half, because CI is where drift is
# supposed to be caught before a cold `make stack-up` dies on it.
# scripts/clone-all-repos.sh already clones it, so a fresh `make stack-clone` still
# satisfies the completeness leg below.
#
# HOISTED out of the no-corpus branch: this list is the leg's SUBJECT, and both
# outcomes need it — the no-corpus failure must name who went unchecked, and a
# corpus that WAS found must be checked for completeness against it.
CONSUMERS="$(sed -n 's|.*context: \${STACK_SRC:-[^}]*}/\([a-z0-9-]*\).*|\1|p' \
               "${REPO}/tests/stack/compose.local.yaml" 2>/dev/null \
             | grep -E '(-api|^hugmesh-gateway$|^hugmesh-actions$|^hugmesh-remote-fragment$)' | sort -u)"
# The SAME derivation with no name filter at all. It exists so control (xiv) below
# can ask the one question the filtered list structurally cannot: "did the pattern
# miss a Maven consumer?" A name pattern is a guess about which repos are Java, and
# the corpus on disk is the evidence — so check the guess against the evidence
# instead of trusting it.
ALL_CONTEXTS="$(sed -n 's|.*context: \${STACK_SRC:-[^}]*}/\([a-z0-9-]*\).*|\1|p' \
                  "${REPO}/tests/stack/compose.local.yaml" 2>/dev/null | sort -u)"

# (xiv)'s anti-vacuity counts contexts EXAMINED; it cannot notice that the
# unfiltered derivation was accidentally given the filter (ALL_CONTEXTS=$CONSUMERS),
# which makes the audit compare a list with itself forever. The compose file always
# carries UI build contexts that are not Maven consumers, so the unfiltered set is
# strictly wider than the filtered one — assert that.
if [ "$(printf '%s\n' ${ALL_CONTEXTS} | grep -c .)" -gt "$(printf '%s\n' ${CONSUMERS} | grep -c .)" ]; then
  ok "the unfiltered compose build-context list ($(printf '%s\n' ${ALL_CONTEXTS} | grep -c .)) is strictly wider than the Maven-consumer list ($(printf '%s\n' ${CONSUMERS} | grep -c .)), so the (xiv) pattern audit has something to audit"
else
  bad "the unfiltered compose build-context list is not wider than the Maven-consumer list — the (xiv) pattern audit would compare a list with itself"
fi

if ! have_poms "${SRC}"; then
  # Where to fetch from, in falling order of explicitness:
  #   M2_PIN_GIT_BASE   this guard's own override (and what its proofs drive),
  #   CI_REPOSITORY_URL the org mirror + read-only job token, in a CI job,
  #   GIT_BASE          the same knob scripts/clone-all-repos.sh already honours.
  # No hard-coded default: a guard must not decide on its own to reach out to a
  # forge nobody named.
  GIT_BASE_M2="${M2_PIN_GIT_BASE:-}"
  if [ -z "${GIT_BASE_M2}" ] && [ -n "${CI_REPOSITORY_URL:-}" ]; then
    GIT_BASE_M2="$(dirname "${CI_REPOSITORY_URL}")"
  fi
  [ -n "${GIT_BASE_M2}" ] || GIT_BASE_M2="${GIT_BASE:-}"
  if [ -n "${CONSUMERS}" ] && [ -n "${GIT_BASE_M2}" ]; then
    FETCH_DIR="$(scratch_dir m2-pin-src)"
    FETCH_FAIL=""
    NOT_MAVEN=""
    echo "  .. fetching consumer pom.xml (sparse, blobless) from ${GIT_BASE_M2%%://*}://…"
    # FETCH EVERY COMPOSE BUILD CONTEXT, NOT THE PATTERN-FILTERED LIST. The corpus
    # is the EVIDENCE control (xiv) audits the name pattern against; building it
    # from that same pattern made (xiv) a tautology on this path — a context the
    # pattern excluded was never fetched, so it had no directory, so (xiv) skipped
    # it and could never report a miss. This is the only automated run (GitLab
    # post-merge), so the control was decorative everywhere it mattered. Each clone
    # is one shallow root-files fetch.
    for c in ${ALL_CONTEXTS}; do
      if git clone --quiet --depth 1 --filter=blob:none --sparse \
           "${GIT_BASE_M2}/${c}.git" "${FETCH_DIR}/${c}" 2>/dev/null; then
        # A cloned consumer with no pom.xml is legitimately possible (the list is
        # derived from compose contexts by name pattern, and a *-api need not be
        # a Java service), so this is not a failure — but it MUST be visible.
        # Dropping it in silence is how the corpus quietly shrinks to nothing.
        if [ ! -f "${FETCH_DIR}/${c}/pom.xml" ]; then
          case " $(printf '%s ' ${CONSUMERS})" in *" ${c} "*) NOT_MAVEN="${NOT_MAVEN} ${c}" ;; esac
          # The DIRECTORY stays. The walk already skips a directory with no
          # pom.xml, so deleting it bought nothing — and it destroyed the only
          # evidence that the consumer was reached at all, which the completeness
          # leg below reads to tell "fetched, not a Maven project" apart from
          # "never obtained".
        fi
      else
        FETCH_FAIL="${FETCH_FAIL} ${c}"
      fi
    done
    if [ -n "${NOT_MAVEN}" ]; then
      echo "  .. cloned but carry no pom.xml, so NOT part of the drift corpus:${NOT_MAVEN}"
    fi
    if [ -n "${FETCH_FAIL}" ]; then
      bad "could not fetch consumer pom.xml for:${FETCH_FAIL} — pin drift CANNOT be checked (fail-closed; do not let this pass)"
    fi
    SRC="${FETCH_DIR}"
  fi
fi

if ! have_poms "${SRC}"; then
  # NAME THE CONSUMERS THAT WENT UNCHECKED. "no consumer pom.xml available" is a
  # true sentence that tells the reader nothing actionable, and it is the line
  # this leg actually printed on 2026-09-06 while hugmesh-admin-bff-api main had
  # moved to hugmesh-auth-core 2.5.0 and every cold `make stack-up` was dying on
  # it. A guard that cannot perform its check must say WHICH subject it could not
  # read, so the reader can go read that one pom by hand in ten seconds.
  UNCHECKED="$(printf '%s' "${CONSUMERS:-}" | tr '\n' ' ')"
  UNCHECKED="${UNCHECKED% }"
  if [ -z "${UNCHECKED}" ]; then
    # Not "no consumers to check" — the DERIVATION failed. compose.local.yaml is
    # tracked in this repo and always yields the Maven consumers, so an empty
    # list means the sed above stopped matching, and every later leg would then
    # be vacuous for a reason nobody would look for.
    bad "could not derive ANY Maven consumer from tests/stack/compose.local.yaml — the pin-drift corpus list is empty, which is a defect in this guard, not an absent corpus"
    UNCHECKED="(derivation failed)"
  fi
  if [ "${M2_PIN_DRIFT_SKIP:-}" = "1" ]; then
    echo "  SKIP pin-drift explicitly opted out (M2_PIN_DRIFT_SKIP=1); UNCHECKED consumers: ${UNCHECKED}"
  elif [ -n "${CI:-}" ] || [ "${REQUIRE_STACK_SRC:-}" = "1" ]; then
    bad "no consumer pom.xml available (no .stack-src, no STACK_SRC, fetch unavailable) and this is an UNATTENDED run — the pin-drift leg must never silently pass here. UNCHECKED consumers: ${UNCHECKED}"
  else
    bad "no consumer pom.xml available, so the pins were compared against NOTHING. UNCHECKED consumers: ${UNCHECKED} — run 'make stack-clone', set STACK_SRC, set M2_PIN_GIT_BASE/GIT_BASE to fetch, or opt out with M2_PIN_DRIFT_SKIP=1"
  fi
else
  # ── COMPLETENESS: A CORPUS CAN BE PRESENT AND STILL NOT COVER THE SUBJECT ───
  # have_poms() is satisfied by ONE pom.xml anywhere in the tree, so a corpus
  # holding eleven of twelve consumers walks happily and says nothing about the
  # twelfth — the same fail-open as having no corpus at all, just quieter,
  # because the anti-vacuity counter stays comfortably above zero on the others.
  # A partial `make stack-clone`, an interrupted fetch, or a consumer added to
  # compose.local.yaml and not to the clone list all land here. Absent DIRECTORY
  # is the test: a directory that exists without a pom.xml was reached and simply
  # is not a Maven project (hugmesh-api-docs), which is reported but not fatal.
  CORPUS_MISSING=""
  CORPUS_NOPOM=""
  CORPUS_NOPOM_MAVEN=""
  for c in ${CONSUMERS}; do
    if [ ! -d "${SRC}/${c}" ]; then
      CORPUS_MISSING="${CORPUS_MISSING} ${c}"
    elif [ ! -f "${SRC}/${c}/pom.xml" ]; then
      # A directory without a pom.xml is only "not a Maven project" when the
      # checkout PROVES it: its Dockerfile exists and never names maven/mvn. The
      # old rule (any pom-less directory is informational) could not tell
      # hugmesh-api-docs from a real consumer whose root pom went missing — a moved
      # pom, a sparse checkout that dropped it — and passed with that consumer
      # (the one that has drifted four times: admin-bff) entirely unchecked.
      # No Dockerfile at all proves nothing, so it fails closed too.
      if [ -f "${SRC}/${c}/Dockerfile" ] && ! grep -qiE 'maven|mvn' "${SRC}/${c}/Dockerfile"; then
        CORPUS_NOPOM="${CORPUS_NOPOM} ${c}"
      else
        CORPUS_NOPOM_MAVEN="${CORPUS_NOPOM_MAVEN} ${c}"
      fi
    fi
  done
  if [ -z "${CONSUMERS}" ]; then
    bad "could not derive ANY Maven consumer from tests/stack/compose.local.yaml — the corpus has nothing to be complete against, which is a defect in this guard"
  elif [ -n "${CORPUS_MISSING}" ]; then
    bad "the consumer corpus in ${SRC} carries NO checkout for:${CORPUS_MISSING} — their pins were compared against nothing (run 'make stack-clone', or point STACK_SRC at a complete tree)"
  elif [ -n "${CORPUS_NOPOM_MAVEN}" ]; then
    bad "the consumer corpus in ${SRC} has NO root pom.xml for:${CORPUS_NOPOM_MAVEN} — and their Dockerfile does not prove they are non-Maven (absent, or it names maven/mvn), so their pins were compared against nothing (a moved pom, a sparse checkout that dropped it, or a wrong GIT_REF)"
  else
    # SAY WHAT WAS PROVED, NOT MORE. This count is the number of compose build
    # contexts matching the Maven-consumer NAME PATTERN, which is not the same set
    # as "the Maven consumers": hugmesh-api-docs is in it (the unanchored `-api`
    # matches `hugmesh-api-docs`) and the very next line then reports that it
    # carries no pom.xml. Keeping it in the corpus is deliberate — a `-api` repo
    # that is not a Java project must be SEEN and reported, not filtered away
    # before anyone can notice it started or stopped being one — but a PASS line
    # claiming "every Maven consumer" is a sentence a future reader would trust
    # further than the check earns.
    ok "the corpus covers every compose.local.yaml build context matching the Maven-consumer pattern ($(printf '%s\n' ${CONSUMERS} | wc -l))"
  fi
  if [ -n "${CORPUS_NOPOM}" ]; then
    echo "  .. present but carry no pom.xml, so NOT part of the drift corpus:${CORPUS_NOPOM}"
  fi

  # ── (xiv) THE NAME PATTERN MUST NOT MISS A MAVEN CONSUMER ──────────────────
  # CONSUMERS is a GUESS — a regex over repo names — about which compose build
  # contexts are Java projects, and a guess is exactly the sort of thing that is
  # right until someone adds a service. hugmesh-remote-fragment was the proof: a
  # first-party Spring Boot service with an explicit net.hugmesh:hugmesh-commons
  # 2.1.0 pin, sitting in compose.local.yaml, matching none of `-api`, gateway or
  # actions — so the CI sparse-fetch path never fetched it and the completeness
  # leg never named it, while a full local .stack-src walked it and nobody noticed
  # the two corpora were resolving different numbers of coordinates.
  #
  # The corpus on disk is the EVIDENCE, so audit the guess against it: any build
  # context that carries a pom.xml right here and is not in CONSUMERS is a Maven
  # consumer the CI path is blind to. This can only run with a corpus present —
  # say so rather than implying the audit happened in the no-corpus case too.
  PATTERN_MISSED=""
  # CONSUMERS is NEWLINE-separated (it ends in `sort -u`), so a `case " ${CONSUMERS} "`
  # membership test matches only its first and last entries — re-join on spaces
  # first. Getting this wrong reported every consumer as missed, which at least
  # failed loudly; the same slip in a NEGATIVE direction is how a guard goes quiet.
  CONS_LIST=" $(printf '%s ' ${CONSUMERS})"
  AUDITED=0
  for c in ${ALL_CONTEXTS}; do
    [ -f "${SRC}/${c}/pom.xml" ] || continue
    AUDITED=$((AUDITED+1))
    case "${CONS_LIST}" in
      *" ${c} "*) ;;
      *) PATTERN_MISSED="${PATTERN_MISSED} ${c}" ;;
    esac
  done
  # ANTI-VACUITY, and it is not hypothetical: my own first cut of this control
  # passed 31/0 with the ALL_CONTEXTS sed deliberately broken to match nothing.
  # An audit whose SUBJECT list is empty examines no context, finds no miss, and
  # reports a green — the precise failure shape (a silent filter, a confident
  # PASS) that this whole leg exists to have caught once already. Count what was
  # actually examined and refuse to call zero a pass.
  if [ "${AUDITED}" -eq 0 ]; then
    bad "(xiv) the pattern audit examined ZERO build contexts — ${SRC} holds $(printf '%s\n' ${CONSUMERS} | wc -l) named consumer(s) and the unfiltered compose derivation yielded $(printf '%s\n' ${ALL_CONTEXTS} | wc -w), so this green means the audit did not run, not that the pattern is complete"
  elif [ -n "${PATTERN_MISSED}" ]; then
    bad "(xiv) compose build context(s) carry a pom.xml but the Maven-consumer name pattern excludes them:${PATTERN_MISSED} — their pins are checked from a full local corpus and INVISIBLE to the CI sparse-fetch path; widen the grep -E in this file"
  else
    ok "(xiv) every compose build context carrying a pom.xml in ${SRC} is inside the Maven-consumer pattern"
  fi

  # ── THE WALKER'S OUTPUT IS A PROTOCOL, NOT PROSE ────────────────────────────
  # Every line it prints is exactly one of
  #     DRIFT <repo>: wants <artifact> <v>, registry serves <v>
#     UNSERVED <repo>: wants <gid>:<artifact> <v>, registry serves no version
  #     UNREADABLE <path> :: <why>
  #     SEEN <n>                                    (exactly once, digits only)
  # and the shell below FAILS on anything else. That rule exists because the
  # previous revision filtered the walker's output with `sed -n 's/^DRIFT //p'`
  # while the walker still emitted a bare "<repo>: pom.xml unparsable (…)" — so a
  # truncated or corrupt consumer pom was DROPPED by the filter and read as a
  # clean green, where the revision before it (no filter, any output = drift)
  # would have surfaced it. Un-blinding the guard had made it blinder. A protocol
  # plus a catch-all is the structural fix: a signal the filter does not know
  # about can no longer be mistaken for silence.
  DRIFT_RAW="$(PIN_LINES="${PIN_LINES}" SRC="${SRC}" python3 - <<'PYEOF'
import os, re, sys, xml.etree.ElementTree as ET
NS = "http://maven.apache.org/POM/4.0.0"
ns = {"m": NS}

# ── THE SERVED SET, DERIVED FROM THE PINS TABLE ─────────────────────────────
# pins maps artifactId -> the SET of versions the local registry will serve;
# groups is the set of groupIds those artifacts publish under. Both are read out
# of m2-bootstrap.sh's own PINS array, so this walk cannot drift away from what
# the bootstrap actually builds — neither in version nor in COORDINATE, which is
# the failure this replaced (a hard-coded retired groupId matched nothing).
#
# A SET of versions, not one string: the same artifact legitimately has more than
# one live version, because the consumers are separate repos on separate release
# cadences. Today hugmesh-admin-bff-api main wants hugmesh-auth-core 2.5.0 while
# hugmesh-user-bff-api main still wants 2.4.2, so the registry must serve BOTH.
# The previous `dict(l.split("=") …)` collapsed duplicate artifactIds to whichever
# PINS line came last, so adding the second pin would have reported the other
# consumer as drifting — a false red exactly as damaging as the false green.
pins = {}
groups = set()
for _line in os.environ["PIN_LINES"].splitlines():
    _f = _line.split("|")
    if len(_f) < 6:
        continue
    pins.setdefault(_f[2].strip(), set()).add(_f[3].strip())
    groups.add(_f[5].strip().replace("/", "."))

def esc(s):
    """Repo names come from a directory listing — data from outside this script.
    A name containing a newline would otherwise let the CORPUS forge a line of
    the walker's own output protocol (a counterfeit `SEEN 9999`, say, which is
    precisely the anti-vacuity counter). Escaping makes every emitted record
    exactly one line."""
    return s.encode("unicode_escape").decode("ascii")

def deps(root):
    for d in root.iter("{%s}dependency" % NS):
        yield d
    p = root.find("m:parent", ns)
    if p is not None:
        yield p

# An empty pin table (or one whose group field vanished) makes every comparison
# below vacuous: nothing matches the filter, `seen` stays 0 and the walk is
# silent. Say so in the protocol rather than letting the corpus take the blame.
if not pins or not groups:
    print("UNREADABLE %s :: could not derive the served coordinates from the PINS "
          "table (%d artifact(s), %d group(s)) — the walk would filter on nothing"
          % (esc("tests/stack/m2-bootstrap.sh PINS"), len(pins), len(groups)))
    print("SEEN 0")
    sys.exit(0)

seen = 0        # pinned coordinates actually RESOLVED — the anti-vacuity counter
src = os.environ["SRC"]
try:
    entries = sorted(os.listdir(src))
except OSError as exc:
    print("UNREADABLE %s :: cannot list the consumer corpus: %s: %s"
          % (esc(src), type(exc).__name__, exc))
    print("SEEN 0")
    sys.exit(0)
for repo in entries:
    pom = os.path.join(src, repo, "pom.xml")
    if not os.path.isfile(pom):
        continue
    try:
        root = ET.parse(pom).getroot()
    except Exception as exc:
        # ANY failure to read this pom — a truncated or corrupt document
        # (ParseError), a permission/I-O error (OSError), an undecodable byte
        # stream. It means the drift check COULD NOT BE PERFORMED on this
        # consumer, which is a failure and not a pass: the whole point of the leg
        # is that a cold build resolves these coordinates, and a pom we cannot
        # read is a pom whose coordinates we do not know.
        print("UNREADABLE %s/pom.xml :: %s: %s" % (esc(repo), type(exc).__name__, exc))
        continue
    if root.tag != "{%s}project" % NS:
        # Parses, but not as the document this walk queries. Every findtext()
        # below uses the POM 4.0.0 namespace, so a namespace-less or wrong-root
        # file yields "" for every coordinate and contributes silently to
        # neither `seen` nor DRIFT — a per-file vacuous green the corpus-level
        # anti-vacuity counter cannot see, because the other consumers still
        # push `seen` above zero.
        print("UNREADABLE %s/pom.xml :: root element is <%s>, not the POM 4.0.0 "
              "<project> this walk queries — every coordinate lookup would "
              "silently return nothing" % (esc(repo), esc(root.tag)))
        continue
    props = {e.tag.split('}')[1]: (e.text or "").strip()
             for e in root.findall("m:properties/*", ns)}
    for d in deps(root):
        gid = d.findtext("m:groupId", "", ns).strip()
        aid = d.findtext("m:artifactId", "", ns).strip()
        ver = d.findtext("m:version", "", ns).strip()
        if gid not in groups or not ver:
            continue
        m = re.fullmatch(r"\$\{([^}]+)\}", ver)
        if m:
            if m.group(1) not in props:
                # Not local drift: an undefined-here property is inherited from
                # the <parent> chain — hugmesh-parent 2.8.0 defines
                # hugmesh-commons.version — and the parent itself IS a pin this
                # guard checks. Flagging these was the guard's own first false
                # positive (federation-api / tube-bff).
                continue
            ver = props[m.group(1)]
        if aid not in pins:
            # A PINNED GROUP but an artifact the table does not name at all. The
            # registry serves no version of it, so a cold `make stack-up` dies on
            # `Could not find artifact <gid>:<aid>:jar:<v>` — the exact failure
            # this leg exists to catch. This used to `continue` in the same
            # condition as the not-in-groups case, so an unpinned private library
            # passed green. It is a finding, and it is deliberately NOT counted in
            # `seen` (nothing was resolved).
            print("UNSERVED %s: wants %s:%s %s, registry serves no version"
                  % (esc(repo), esc(gid), esc(aid), esc(ver)))
            continue
        seen += 1
        if ver not in pins[aid]:
            print("DRIFT %s: wants %s %s, registry serves %s"
                  % (esc(repo), aid, ver, "/".join(sorted(pins[aid]))))
print("SEEN %d" % seen)
PYEOF
)"; PYRC=$?

  # SELF-TEST SEAM, CHILD RUNS ONLY: control (xvii) appends one more well-formed
  # record to the walker's output, because nothing in the corpus can — esc()
  # keeps every corpus string on one line, which control (v) proves. Without this
  # the `-ne 1` SEEN-count check below had no control at all, and weakening it to
  # `-lt 1` left the whole battery green (#372 item 3). It can only ADD a line,
  # so the worst it can do is make a child run redder.
  if [ -n "${M2_SELFTEST_CHILD:-}" ] && [ -n "${M2_SELFTEST_EXTRA_RECORD:-}" ]; then
    DRIFT_RAW="$(printf '%s\n%s' "${DRIFT_RAW}" "${M2_SELFTEST_EXTRA_RECORD}")"
  fi

  # The walker's own exit status. `VAR="$(cmd)"` keeps it, and throwing it away
  # is the same defect one level up: an interpreter that died mid-walk prints
  # nothing more, and "no DRIFT lines" would read as "no drift".
  if [ "${PYRC}" -ne 0 ]; then
    bad "the pin-drift walker exited ${PYRC} — the walk did not complete, so its silence means nothing"
  fi

  # ── DECODE THE PROTOCOL, AND REFUSE ANYTHING OUTSIDE IT ─────────────────────
  SEEN_LINES="$(printf '%s\n' "${DRIFT_RAW}" | sed -n 's/^SEEN \([0-9][0-9]*\)$/\1/p')"
  SEEN_N="$(printf '%s\n' "${SEEN_LINES}" | grep -c '[0-9]')"
  SEEN="$(printf '%s\n' "${SEEN_LINES}" | head -1)"
  DRIFT="$(printf '%s\n' "${DRIFT_RAW}" | sed -n 's/^DRIFT //p')"
  UNSERVED="$(printf '%s\n' "${DRIFT_RAW}" | sed -n 's/^UNSERVED //p')"
  UNREADABLE="$(printf '%s\n' "${DRIFT_RAW}" | sed -n 's/^UNREADABLE //p')"
  UNKNOWN="$(printf '%s\n' "${DRIFT_RAW}" \
             | grep -vE '^(DRIFT |UNSERVED |UNREADABLE |SEEN [0-9]+$)' | grep -v '^[[:space:]]*$')"

  if [ -n "${UNKNOWN}" ]; then
    bad "the pin-drift walker emitted line(s) OUTSIDE its output protocol — a filter that drops them turns a signal into a green:"
    printf '%s\n' "${UNKNOWN}" | sed 's/^/         /'
  fi
  if [ "${SEEN_N}" -ne 1 ]; then
    bad "expected exactly one 'SEEN <n>' line from the walker, got ${SEEN_N} — the walk did not finish, or something forged one"
    SEEN=0
  fi

  # AN UNREADABLE POM IS A FAILURE, NOT A PASS. The check it exists to perform
  # could not be performed on that file; reporting that as "every version
  # matches" is the lie this guard was written to stop telling.
  if [ -n "${UNREADABLE}" ]; then
    bad "consumer pom.xml could NOT be read — the pin-drift check was not performed for:"
    printf '%s\n' "${UNREADABLE}" | sed 's/^/         /'
  else
    ok "every consumer pom.xml in ${SRC} parsed as a POM 4.0.0 <project>"
  fi

  # ANTI-VACUITY. "No drift found" is the same output whether every consumer
  # agrees with the pins or the corpus contained no consumer at all. A sparse
  # fetch that produced empty checkouts, a STACK_SRC pointing somewhere stale, a
  # groupId rename — each turns this leg green while checking nothing, which is
  # the exact failure mode being repaired. Require the walk to have RESOLVED at
  # least one pinned coordinate before its silence is allowed to mean anything.
  if [ "${SEEN:-0}" -eq 0 ]; then
    bad "the pin-drift walk resolved ZERO ${PIN_GROUPS} coordinates in ${SRC} — nothing was actually checked (vacuous green)"
  else
    ok "pin-drift walk resolved ${SEEN} ${PIN_GROUPS} coordinate(s) across the consumer poms"
  fi
  if [ "${PINS_PARSE_AGREE}" -ne 1 ]; then
    # Already red above, with the real cause. Do not add a second verdict computed
    # from a served set known to be incomplete: that is how a missed PINS line
    # read as "the registry serves the wrong version" (#372 item 4).
    if [ -n "${DRIFT}${UNSERVED}" ]; then
      echo "  .. drift verdict withheld (PINS parse disagrees, see above); records computed from the guard's partial table:"
      printf '%s\n' "${DRIFT}" "${UNSERVED}" | grep -v '^$' | sed 's/^/         /'
    fi
  else
    if [ -n "${UNSERVED}" ]; then
      bad "UNSERVED — a consumer requests a ${PIN_GROUPS} artifact the PINS table does not name, so the registry serves no version of it and a cold stack build will die resolving it (add it to PINS in tests/stack/m2-bootstrap.sh):"
      printf '%s\n' "${UNSERVED}" | sed 's/^/         /'
    fi
    if [ -z "${DRIFT}" ]; then
      ok "every sibling-requested ${PIN_GROUPS} version matches its pin"
    else
      bad "PIN DRIFT — a cold stack build will die resolving these:"
      printf '%s\n' "${DRIFT}" | sed 's/^/         /'
    fi
  fi
fi

# ── 2c) NEGATIVE CONTROLS FOR 2b ─────────────────────────────────────────────
# 2b's verdict is a SILENCE ("no DRIFT lines"), and silence is exactly what a
# broken corpus also produces. The previous revision of this leg proved that the
# hard way: it added `sed -n 's/^DRIFT //p'` to the output while the walker still
# emitted a bare "<repo>: pom.xml unparsable (…)", so the filter dropped the one
# line that said the check had not happened. Twelve consumers, one of them a
# truncated pom, read as a clean green.
#
# So 2b is re-run here against corpora built to be broken in five different ways,
# and every one must come back non-zero NAMING THE FILE. Each case is a distinct
# member of the class "the walker could not evaluate this pom" — one is an
# ET.ParseError, one is an OSError the old `except ET.ParseError` could not even
# catch, two parse perfectly and are simply not the document being queried, and
# one is a corpus-controlled string forging the walker's own output protocol.
# The corrupt consumer always sits among a FULL healthy corpus, because a lone bad
# pom is caught by the anti-vacuity counter (seen == 0) by accident; hidden among
# working consumers, `seen` stays high and only a real signal finds it.
if [ -z "${M2_SELFTEST_CHILD:-}" ]; then
  echo "-- 2c) negative controls: a pom the walker cannot evaluate must FAIL --"
  NC="$(scratch_dir m2-negctl)"
  SELF_M2="${BASH_SOURCE[0]}"

  # EVERY FIXTURE COORDINATE IS DERIVED FROM THE PINS TABLE. The controls used to
  # hard-code `systems.hugmesh` and the parent version, which meant they kept
  # passing against a walker filtering on the same retired literal while every
  # REAL consumer pom had moved to net.hugmesh — the controls agreed with the bug
  # instead of catching it. Anything a fixture states about a coordinate now comes
  # from the same table the walker reads.
  PIN_GROUP_1="$(printf '%s\n' "${PIN_GROUPS}" | awk '{print $1}')"
  PARENT_PIN="$(printf '%s\n' "${PINNED:-}" | sed -n 's/^hugmesh-parent=//p' | head -1)"

  healthy_pom() { # healthy_pom <dir> <auth-core-version> [groupId]
    local g="${3:-${PIN_GROUP_1}}"
    mkdir -p "$1"
    cat > "$1/pom.xml" <<POM
<?xml version="1.0" encoding="UTF-8"?>
<project xmlns="http://maven.apache.org/POM/4.0.0">
  <modelVersion>4.0.0</modelVersion>
  <parent>
    <groupId>${g}</groupId>
    <artifactId>hugmesh-parent</artifactId>
    <version>${PARENT_PIN}</version>
  </parent>
  <artifactId>consumer</artifactId>
  <properties><hugmesh-auth-core.version>$2</hugmesh-auth-core.version></properties>
  <dependencies>
    <dependency>
      <groupId>${g}</groupId>
      <artifactId>hugmesh-auth-core</artifactId>
      <version>\${hugmesh-auth-core.version}</version>
    </dependency>
  </dependencies>
</project>
POM
  }

  # base_corpus builds a healthy consumer for EVERY name the derivation yields,
  # not a hardcoded eleven: the completeness leg above now fails a corpus that is
  # missing one, so a fixture list frozen by hand would go red the day a Java
  # service is added to compose.local.yaml — and the controls would then be
  # failing for a reason that has nothing to do with what they test.
  base_corpus() { # base_corpus <dir> [groupId] -> one healthy consumer per derived name
    local d="$1" g="${2:-${PIN_GROUP_1}}" n
    for n in ${CONSUMERS}; do
      healthy_pom "${d}/${n}" "${AUTH_CORE_PIN}" "${g}"
    done
  }

  # Take the auth-core pin(s) from the PINS array itself, so these controls cannot
  # rot into failing for the boring reason that someone bumped a version.
  # AUTH_CORE_PIN2 is the SECOND distinct served version when one exists — the
  # registry legitimately serves more than one (admin-bff main on 2.5.0 while
  # user-bff main is still on 2.4.2), and control (ix) below pins that both are
  # accepted rather than one of them being reported as drift.
  AUTH_CORE_PINS="$(printf '%s\n' "${PINNED:-}" | sed -n 's/^hugmesh-auth-core=//p')"
  AUTH_CORE_PIN="$(printf '%s\n' "${AUTH_CORE_PINS}" | head -1)"
  AUTH_CORE_PIN2="$(printf '%s\n' "${AUTH_CORE_PINS}" | sed -n '2p')"

  m2_neg() { # m2_neg <label> <corpus-dir> <expected-substring>
    local label="$1" corpus="$2" want="$3" out rc
    out="$(M2_SELFTEST_CHILD=1 STACK_SRC="${corpus}" bash "${SELF_M2}" 2>&1)"; rc=$?
    if [ "${rc}" -ne 0 ] && printf '%s' "${out}" | grep -F "${want}" >/dev/null; then
      ok "negative control bites: ${label}"
    else
      bad "negative control did NOT bite (rc=${rc}): ${label} — wanted '${want}'"
      printf '%s\n' "${out}" | sed -n '/2b) PIN drift/,/^-- 3)/p' | sed 's/^/           /'
    fi
  }

  if [ -z "${AUTH_CORE_PIN}" ]; then
    bad "2c could not read the auth-core pin out of the PINS array — controls not run"
  else
    # (i) TRUNCATED pom — the shape the FIX was written for, kept as the anchor.
    base_corpus "${NC}/trunc"
    healthy_pom "${NC}/trunc/hugmesh-workload-bff-api" "${AUTH_CORE_PIN}"
    head -c 240 "${NC}/trunc/hugmesh-workload-bff-api/pom.xml" > "${NC}/trunc.pom"
    mv "${NC}/trunc.pom" "${NC}/trunc/hugmesh-workload-bff-api/pom.xml"
    m2_neg "a truncated consumer pom among a full healthy corpus" "${NC}/trunc" \
           "hugmesh-workload-bff-api/pom.xml :: ParseError"

    # (ii) EMPTY pom — a fetch that produced a file and no content.
    base_corpus "${NC}/empty"
    mkdir -p "${NC}/empty/hugmesh-workload-bff-api"
    : > "${NC}/empty/hugmesh-workload-bff-api/pom.xml"
    m2_neg "a zero-byte consumer pom" "${NC}/empty" \
           "hugmesh-workload-bff-api/pom.xml :: ParseError"

    # (iii) A 404 PAGE saved as pom.xml. Parses; is not a POM. This is what a raw
    #       fetch of a private repo actually lands, and it is the reason the
    #       fetch path in 2b uses git-over-CI_REPOSITORY_URL rather than raw.
    base_corpus "${NC}/html"
    mkdir -p "${NC}/html/hugmesh-workload-bff-api"
    printf '<html><head><title>404: Not Found</title></head><body>404</body></html>\n' \
      > "${NC}/html/hugmesh-workload-bff-api/pom.xml"
    m2_neg "an HTML 404 page saved as pom.xml" "${NC}/html" \
           "root element is <html>"

    # (iv) A NAMESPACE-LESS pom carrying REAL drift. Well-formed, root <project>,
    #      and invisible to every namespaced lookup in the walk — so it used to
    #      contribute to neither `seen` nor DRIFT while eleven healthy consumers
    #      kept the anti-vacuity counter comfortably above zero.
    base_corpus "${NC}/nons"
    mkdir -p "${NC}/nons/hugmesh-workload-bff-api"
    cat > "${NC}/nons/hugmesh-workload-bff-api/pom.xml" <<POM
<?xml version="1.0" encoding="UTF-8"?>
<project>
  <modelVersion>4.0.0</modelVersion>
  <artifactId>hugmesh-workload-bff-api</artifactId>
  <dependencies>
    <dependency>
      <groupId>${PIN_GROUP_1}</groupId>
      <artifactId>hugmesh-auth-core</artifactId>
      <version>0.0.0-UNSERVED</version>
    </dependency>
  </dependencies>
</project>
POM
    m2_neg "a namespace-less pom hiding real drift behind a full healthy corpus" "${NC}/nons" \
           "not the POM 4.0.0 <project>"

    # (v) OUTPUT-PROTOCOL FORGERY. A consumer DIRECTORY NAME is corpus-controlled
    #     data that the walker prints back. Embed a newline and a counterfeit
    #     record in it and an unescaped walker splits one finding into two lines,
    #     the second of which the filter silently eats.
    base_corpus "${NC}/inject"
    EVIL="${NC}/inject/$(printf 'hugmesh-evil\nnot-a-protocol-line')"
    healthy_pom "${EVIL}" "${AUTH_CORE_PIN}"
    head -c 240 "${EVIL}/pom.xml" > "${NC}/inject.pom"
    mv "${NC}/inject.pom" "${EVIL}/pom.xml"
    m2_neg "a consumer directory name that forges a line of the walker's output" "${NC}/inject" \
           'hugmesh-evil\nnot-a-protocol-line/pom.xml :: ParseError'

    # (vi) POSITIVE CONTROL. Without it, (i)-(v) could all be passing because the
    #      child run fails for some unrelated reason.
    base_corpus "${NC}/clean"
    CLEAN_OUT="$(M2_SELFTEST_CHILD=1 STACK_SRC="${NC}/clean" bash "${SELF_M2}" 2>&1)"; CLEAN_RC=$?
    if [ "${CLEAN_RC}" -eq 0 ]; then
      ok "positive control: a full healthy corpus that agrees with the pins PASSES (rc=0)"
    else
      bad "positive control FAILED (rc=${CLEAN_RC}) — (i)-(v) prove nothing if a clean corpus is also red"
      printf '%s\n' "${CLEAN_OUT}" | sed -n '/2b) PIN drift/,/^-- 3)/p' | sed 's/^/           /'
    fi

    # ── (viii) THE LEG'S ACTUAL JOB, PINNED ─────────────────────────────────
    # Every control above tests a corpus the walker could not EVALUATE. None of
    # them tested the thing the leg exists for: a consumer asking for a version
    # the registry does not serve must be REFUSED, by name, with the version it
    # wants. That gap is why the guard could ship structurally blind — its
    # groupId filter still said `systems.hugmesh` after the rebrand moved every
    # consumer pom to net.hugmesh, so on a real corpus it resolved nothing, and
    # the only control that could have caught it (a genuine drift, expressed in
    # the coordinate the org actually publishes) did not exist. Run against the
    # pre-fix walker this control fails: the output carries the anti-vacuity
    # complaint and NO DRIFT line at all.
    base_corpus "${NC}/drift"
    healthy_pom "${NC}/drift/hugmesh-workload-bff-api" "0.0.0-NOT-IN-PINS"
    # The expected text has NO "DRIFT " prefix on purpose: the parent shell strips
    # it (`sed -n 's/^DRIFT //p'`) before printing the record, so matching the raw
    # protocol line here would fail against a control that is working perfectly.
    m2_neg "a consumer asking for an auth-core version ABSENT from PINS" "${NC}/drift" \
           "hugmesh-workload-bff-api: wants hugmesh-auth-core 0.0.0-NOT-IN-PINS"

    # (viii-c) AN ARTIFACT THE TABLE DOES NOT NAME AT ALL. (viii) covers a pinned
    #          artifactId at an unserved VERSION; this is the other axis — an
    #          artifactId under a PINNED groupId that PINS never mentions. The
    #          walker used to skip it (`aid not in pins`), so a consumer adding a
    #          second private library passed green while a cold build died on it.
    #          The fixture name is asserted absent from PINS so this cannot become
    #          a tautology.
    UNPINNED_AID="hugmesh-unpinned-lib"
    case "$(printf '%s\n' "${PINNED:-}")" in *"${UNPINNED_AID}="*) UNPINNED_AID="hugmesh-unpinned-lib-$$" ;; esac
    base_corpus "${NC}/unpinned"
    mkdir -p "${NC}/unpinned/hugmesh-wiki-bff-api"
    cat > "${NC}/unpinned/hugmesh-wiki-bff-api/pom.xml" <<POM
<?xml version="1.0" encoding="UTF-8"?>
<project xmlns="http://maven.apache.org/POM/4.0.0">
  <modelVersion>4.0.0</modelVersion>
  <artifactId>consumer</artifactId>
  <dependencies>
    <dependency>
      <groupId>${PIN_GROUP_1}</groupId>
      <artifactId>${UNPINNED_AID}</artifactId>
      <version>1.0.0</version>
    </dependency>
  </dependencies>
</project>
POM
    m2_neg "a consumer requesting a ${PIN_GROUP_1} artifactId the PINS table does not name" "${NC}/unpinned" \
           "hugmesh-wiki-bff-api: wants ${PIN_GROUP_1}:${UNPINNED_AID} 1.0.0, registry serves no version"

    # (viii-b) The same refusal must survive the PARENT coordinate too — that is
    #          the one pin every Java consumer carries, and a <parent> is not a
    #          <dependency>, so it travels a different branch of the walk.
    base_corpus "${NC}/driftparent"
    mkdir -p "${NC}/driftparent/hugmesh-workload-bff-api"
    cat > "${NC}/driftparent/hugmesh-workload-bff-api/pom.xml" <<POM
<?xml version="1.0" encoding="UTF-8"?>
<project xmlns="http://maven.apache.org/POM/4.0.0">
  <modelVersion>4.0.0</modelVersion>
  <parent>
    <groupId>${PIN_GROUP_1}</groupId>
    <artifactId>hugmesh-parent</artifactId>
    <version>0.0.0-NOT-IN-PINS</version>
  </parent>
  <artifactId>consumer</artifactId>
</project>
POM
    m2_neg "a consumer whose <parent> version is ABSENT from PINS" "${NC}/driftparent" \
           "hugmesh-workload-bff-api: wants hugmesh-parent 0.0.0-NOT-IN-PINS"

    # (viii-d) hugmesh-commons is the artifact every consumer depends on, and no
    #          control exercised it: appending `or aid == "hugmesh-commons"` to the
    #          walker's skip condition dropped the resolved count from 21 to 11 and
    #          the whole battery stayed green. A consumer asking for a commons
    #          version the registry does not serve must be refused by name.
    #          The coordinate is asserted to BE pinned first, so this control cannot
    #          decay into a tautology if commons ever leaves the table.
    if [ -z "$(printf '%s\n' "${PINNED:-}" | sed -n 's/^hugmesh-commons=//p')" ]; then
      bad "(viii-d) hugmesh-commons is not in the PINS table — the commons control could not run"
    else
      base_corpus "${NC}/driftcommons"
      mkdir -p "${NC}/driftcommons/hugmesh-workload-bff-api"
      cat > "${NC}/driftcommons/hugmesh-workload-bff-api/pom.xml" <<POM
<?xml version="1.0" encoding="UTF-8"?>
<project xmlns="http://maven.apache.org/POM/4.0.0">
  <modelVersion>4.0.0</modelVersion>
  <artifactId>consumer</artifactId>
  <dependencies>
    <dependency>
      <groupId>${PIN_GROUP_1}</groupId>
      <artifactId>hugmesh-commons</artifactId>
      <version>0.0.0-NOT-IN-PINS</version>
    </dependency>
  </dependencies>
</project>
POM
      m2_neg "a consumer asking for a hugmesh-commons version ABSENT from PINS" "${NC}/driftcommons" \
             "hugmesh-workload-bff-api: wants hugmesh-commons 0.0.0-NOT-IN-PINS"
    fi

    # ── (ix) MORE THAN ONE SERVED VERSION IS LEGAL ──────────────────────────
    # The consumers are separate repos on separate cadences, so the registry
    # really does serve two versions of one artifact at a time. The old walker
    # built `pins` with dict(), which keeps only the LAST line for a duplicate
    # artifactId — adding the second auth-core pin would then have reported the
    # consumer sitting on the first one as drifting. Skipped, loudly, when the
    # table happens to carry only one version of auth-core.
    if [ -n "${AUTH_CORE_PIN2}" ]; then
      base_corpus "${NC}/multi"
      healthy_pom "${NC}/multi/hugmesh-workload-bff-api" "${AUTH_CORE_PIN2}"
      MULTI_OUT="$(M2_SELFTEST_CHILD=1 STACK_SRC="${NC}/multi" bash "${SELF_M2}" 2>&1)"; MULTI_RC=$?
      if [ "${MULTI_RC}" -eq 0 ]; then
        ok "consumers split across BOTH pinned auth-core versions (${AUTH_CORE_PIN} + ${AUTH_CORE_PIN2}) pass"
      else
        bad "a corpus split across two PINNED auth-core versions was rejected (rc=${MULTI_RC}) — the walker keeps only one version per artifact:"
        printf '%s\n' "${MULTI_OUT}" | sed -n '/2b) PIN drift/,/^-- 3)/p' | sed 's/^/           /'
      fi
    else
      bad "(ix) the PINS table carries only one hugmesh-auth-core version — the multi-version control could not run"
    fi

    # ── (x) A COORDINATE THE TABLE DOES NOT NAME IS NEVER A GREEN ───────────
    # The mirror image of the real defect: a corpus written entirely under a
    # groupId PINS does not carry must not read as "everything matches". It
    # resolves nothing, and the anti-vacuity counter is what must say so.
    # The retired coordinate is the meaningful choice here, but it must be
    # provably NOT in the table — otherwise a future move back to it would turn
    # this control into a tautology that always passes.
    OTHER_GROUP="systems.hugmesh"
    case " ${PIN_GROUPS} " in *" ${OTHER_GROUP} "*) OTHER_GROUP="example.invalid" ;; esac
    base_corpus "${NC}/othergroup" "${OTHER_GROUP}"
    m2_neg "a corpus under a groupId the PINS table does not carry" "${NC}/othergroup" \
           "resolved ZERO"

    # ── (xvi) CONTROL (xiv) MUST BITE ON THE CI SPARSE-FETCH PATH ────────────
    # (xiv) audits the Maven-consumer name pattern against the corpus on disk. In
    # CI there is no .stack-src, so the corpus is FETCHED — and it used to be
    # fetched from the pattern itself, so a context the pattern missed was never
    # cloned and (xiv) could not see it. Drive the real fetch path against a local
    # file:// mirror: one repo per compose build context, every Maven consumer with
    # a healthy pom, and (negative leg) one pattern-EXCLUDED context carrying a
    # pom.xml. The fetch path must pull it and (xiv) must name it.
    CONS_SP=" $(printf '%s ' ${CONSUMERS})"
    STRAY=""
    for c in ${ALL_CONTEXTS}; do
      case "${CONS_SP}" in *" ${c} "*) ;; *) STRAY="${c}"; break ;; esac
    done
    mk_mirror() { # mk_mirror <dir> <stray-context-or-empty>
      local m="$1" stray="$2" n r
      for n in ${ALL_CONTEXTS}; do
        r="${m}/${n}.git"; mkdir -p "${r}"
        case "${CONS_SP}" in
          *" ${n} "*) healthy_pom "${r}" "${AUTH_CORE_PIN}" ;;
          *) if [ "${n}" = "${stray}" ]; then healthy_pom "${r}" "${AUTH_CORE_PIN}"; else printf 'FROM nginx:alpine\n' > "${r}/Dockerfile"; fi ;;
        esac
        ( cd "${r}" && git init -q && git add -A \
          && git -c user.name=m2 -c user.email=m2@invalid -c commit.gpgsign=false commit -q -m fixture ) >/dev/null 2>&1
      done
    }
    if [ -z "${STRAY}" ]; then
      bad "(xvi) every compose build context matches the Maven-consumer pattern — there is no excluded context to plant a pom in, so the sparse-path audit cannot be exercised"
    else
      mk_mirror "${NC}/mirror-ok" ""
      mk_mirror "${NC}/mirror-stray" "${STRAY}"
      SPARSE_OK_OUT="$(env -u M2_PIN_DRIFT_SKIP -u CI_REPOSITORY_URL -u GIT_BASE CI=1 M2_SELFTEST_CHILD=1 \
                         STACK_SRC="${NC}/no-such-corpus" M2_PIN_GIT_BASE="file://${NC}/mirror-ok" bash "${SELF_M2}" 2>&1)"; SPARSE_OK_RC=$?
      SPARSE_BAD_OUT="$(env -u M2_PIN_DRIFT_SKIP -u CI_REPOSITORY_URL -u GIT_BASE CI=1 M2_SELFTEST_CHILD=1 \
                          STACK_SRC="${NC}/no-such-corpus" M2_PIN_GIT_BASE="file://${NC}/mirror-stray" bash "${SELF_M2}" 2>&1)"; SPARSE_BAD_RC=$?
      if [ "${SPARSE_OK_RC}" -ne 0 ]; then
        bad "(xvi) the sparse-fetch path rejected a complete fixture mirror (rc=${SPARSE_OK_RC}) — the positive leg is broken, so the negative leg proves nothing:"
        printf '%s\n' "${SPARSE_OK_OUT}" | sed -n '/2b) PIN drift/,/^-- 3)/p' | sed 's/^/           /'
      elif [ "${SPARSE_BAD_RC}" -ne 0 ] && printf '%s' "${SPARSE_BAD_OUT}" | grep -F "excludes them: ${STRAY}" >/dev/null; then
        ok "(xvi) on the CI sparse-fetch path (xiv) names a pattern-excluded context that carries a pom.xml (${STRAY})"
      else
        bad "(xvi) the sparse-fetch path did NOT surface pattern-excluded context ${STRAY} (rc=${SPARSE_BAD_RC}) — (xiv) cannot bite where CI runs"
        printf '%s\n' "${SPARSE_BAD_OUT}" | sed -n '/2b) PIN drift/,/^-- 3)/p' | sed 's/^/           /'
      fi
    fi

    # ── (xv) A CONSUMER DIRECTORY WITHOUT ITS pom.xml IS NOT "NOT MAVEN" ─────
    # The completeness leg used to accept any present-but-pom-less directory as
    # informational (hugmesh-api-docs is one), so removing admin-bff's pom left the
    # suite green with its three pins never compared. The fixture is exactly the
    # issue's: the directory and a .git stay, the pom goes.
    base_corpus "${NC}/nopom"
    rm -f "${NC}/nopom/hugmesh-admin-bff-api/pom.xml"
    mkdir -p "${NC}/nopom/hugmesh-admin-bff-api/.git"
    m2_neg "a real Maven consumer whose checkout has no pom.xml" "${NC}/nopom" \
           "NO root pom.xml for: hugmesh-admin-bff-api"

    # (xv-b) ...and the legitimate pom-less directory must STILL pass, or (xv) would
    #        be satisfiable by refusing everything. api-docs with a Dockerfile that
    #        never names maven is the real shape.
    base_corpus "${NC}/nonmaven"
    rm -f "${NC}/nonmaven/hugmesh-api-docs/pom.xml"
    printf 'FROM nginx:alpine\nCOPY . /usr/share/nginx/html\n' > "${NC}/nonmaven/hugmesh-api-docs/Dockerfile"
    NONMAVEN_OUT="$(M2_SELFTEST_CHILD=1 STACK_SRC="${NC}/nonmaven" bash "${SELF_M2}" 2>&1)"; NONMAVEN_RC=$?
    if [ "${NONMAVEN_RC}" -eq 0 ]; then
      ok "(xv-b) a pom-less consumer whose Dockerfile proves it is not Maven (hugmesh-api-docs) still passes"
    else
      bad "(xv-b) a genuine non-Maven consumer (no pom.xml, Dockerfile without maven/mvn) was rejected (rc=${NONMAVEN_RC}):"
      printf '%s\n' "${NONMAVEN_OUT}" | sed -n '/2b) PIN drift/,/^-- 3)/p' | sed 's/^/           /'
    fi

    # ── (xii) A PARTIAL CORPUS IS NOT A CORPUS ──────────────────────────────
    # have_poms() is satisfied by a single pom.xml, so a corpus with one consumer
    # missing walks clean and reports nothing about the one that is gone. That is
    # the same fail-open as an absent corpus wearing a green coat, and it is the
    # shape a half-finished `make stack-clone` leaves behind.
    base_corpus "${NC}/partial"
    rm -rf "${NC}/partial/hugmesh-admin-bff-api"
    m2_neg "a corpus that is missing one consumer entirely" "${NC}/partial" \
           "carries NO checkout for: hugmesh-admin-bff-api"

    # ── (xvii) A SECOND, WELL-FORMED `SEEN <n>` RECORD IS A FORGERY ─────────
    # The walker prints SEEN exactly once; a second record is not caught by the
    # catch-all (it matches `SEEN [0-9]+$`), so the `-ne 1` count is the only
    # thing that refuses it. Control (v) proves the corpus cannot inject one; this
    # proves the counter would refuse one if anything ever did. Healthy corpus,
    # so the counter is the ONLY reason this child can fail.
    base_corpus "${NC}/seen2"
    M2_SELFTEST_EXTRA_RECORD="SEEN 9999" m2_neg "(xvii) a second well-formed 'SEEN <n>' record in the walker output" \
           "${NC}/seen2" "expected exactly one 'SEEN <n>' line from the walker, got 2"

    # ── (xviii) A PINS LINE THE GUARD MISREADS MUST BE NAMED, NOT MIS-BLAMED ─
    # Stage a copy of m2-bootstrap.sh with a trailing comment after the closing
    # quote of the auth-core line the fixtures are built on. bash still reads that
    # element; the guard's sed does not. Before the cross-check the child reported
    # `PIN DRIFT … wants hugmesh-auth-core ${AUTH_CORE_PIN}, registry serves …` — a
    # false diagnosis, since the registry would serve it. It must now fail on the
    # disagreement instead, and must NOT print the false PIN DRIFT.
    STAGED_BOOT="${NC}/m2-bootstrap.staged.sh"
    AC_RE="$(printf '%s' "${AUTH_CORE_PIN}" | sed 's/[.[\*^$/]/\\&/g')"
    sed "s/^\([[:space:]]*\"[^\"]*|hugmesh-auth-core|${AC_RE}|[^\"]*\"\)[[:space:]]*\$/\1  # staged trailing comment/" \
      "${BOOT}" > "${STAGED_BOOT}"
    BASH_N_STAGED="$(printf '%s\n' "$(awk '/^PINS=\(/{f=1} f{print} f&&/^\)/{exit}' "${STAGED_BOOT}")" \
                       'printf "%s\n" "${#PINS[@]}"' | env -i PATH="${PATH}" bash --norc --noprofile -s 2>/dev/null)"
    if cmp -s "${BOOT}" "${STAGED_BOOT}"; then
      bad "(xviii) staging did not change m2-bootstrap.sh — no PINS line carries hugmesh-auth-core ${AUTH_CORE_PIN}, so the parse-disagreement control did not run"
    elif [ "${BASH_N_STAGED}" != "${BASH_PIN_N}" ]; then
      bad "(xviii) the staged comment changed bash's own reading of PINS (${BASH_PIN_N} -> ${BASH_N_STAGED}), so the fixture is not the misparse it claims to be"
    else
      STAGED_OUT="$(M2_SELFTEST_CHILD=1 M2_SELFTEST_BOOT="${STAGED_BOOT}" STACK_SRC="${NC}/clean" bash "${SELF_M2}" 2>&1)"; STAGED_RC=$?
      STAGED_WANT="PINS parse disagrees: guard $((BASH_PIN_N - 1)) vs bash ${BASH_PIN_N}"
      if [ "${STAGED_RC}" -eq 0 ] || ! printf '%s' "${STAGED_OUT}" | grep -F "${STAGED_WANT}" >/dev/null; then
        bad "(xviii) a PINS line with a trailing comment did not fail as '${STAGED_WANT}' (rc=${STAGED_RC})"
        printf '%s\n' "${STAGED_OUT}" | sed -n '/2b) PIN drift/,/^-- 3)/p' | sed 's/^/           /'
      elif printf '%s' "${STAGED_OUT}" | grep -F "PIN DRIFT" >/dev/null; then
        bad "(xviii) the misparsed PINS table is named, but the run ALSO reports a false PIN DRIFT computed from the partial table:"
        printf '%s\n' "${STAGED_OUT}" | grep -F -A3 "PIN DRIFT" | sed 's/^/           /'
      else
        ok "negative control bites: (xviii) a PINS line with a trailing comment fails as '${STAGED_WANT}', not as a false PIN DRIFT"
      fi
    fi
  fi

  # ── (xi) NO CORPUS MUST NAME WHAT WENT UNCHECKED ───────────────────────────
  # The leg's real-world failure on 2026-09-06 was not a crash, it was a line
  # that said "no consumer pom.xml available" and nothing else — true, useless,
  # and printed while a cold `make stack-up` was dying on hugmesh-admin-bff-api's
  # auth-core bump. Non-zero is necessary but not sufficient: the reader must be
  # told WHICH consumers the pins were not compared against.
  NOCORP="${NC}/nocorpus"; mkdir -p "${NOCORP}"
  NOC_OUT="$(env -u CI -u REQUIRE_STACK_SRC -u M2_PIN_DRIFT_SKIP -u M2_PIN_GIT_BASE \
                 -u CI_REPOSITORY_URL -u GIT_BASE \
                 M2_SELFTEST_CHILD=1 STACK_SRC="${NOCORP}" bash "${SELF_M2}" 2>&1)"; NOC_RC=$?
  if [ "${NOC_RC}" -eq 0 ]; then
    bad "(xi) a run with NO consumer corpus exited 0 — the pin-drift leg failed open"
  elif ! printf '%s' "${NOC_OUT}" | grep -F "UNCHECKED consumers:" >/dev/null; then
    bad "(xi) the no-corpus failure does not name the consumers it could not read:"
    printf '%s\n' "${NOC_OUT}" | sed -n '/2b) PIN drift/,/^-- 3)/p' | sed 's/^/           /'
  elif ! printf '%s' "${NOC_OUT}" | grep -F "hugmesh-admin-bff-api" >/dev/null; then
    bad "(xi) the no-corpus failure names no real consumer (expected hugmesh-admin-bff-api among them):"
    printf '%s\n' "${NOC_OUT}" | sed -n '/2b) PIN drift/,/^-- 3)/p' | sed 's/^/           /'
  else
    ok "(xi) with no corpus the leg fails non-zero AND names the unchecked consumers"
  fi

  # (vii) THE OPT-OUT MUST STAY A LOCAL ONE. M2_PIN_DRIFT_SKIP=1 exits 0 with no
  #       pin-drift checking at all; that is fine at a terminal and fatal in a
  #       pipeline. "CI never sets it" is only worth something if something fails
  #       when CI does — the same control tests/scripts/test-eso-seed-contract.sh
  #       runs on its own escape hatch.
  CI_YML="${REPO}/.gitlab-ci.yml"
  if [ ! -f "${CI_YML}" ]; then
    bad "(vii) ${CI_YML} not found — cannot prove CI never opts out of pin-drift"
  elif grep -qF "M2_PIN_DRIFT_SKIP" "${CI_YML}"; then
    bad "(vii) .gitlab-ci.yml mentions M2_PIN_DRIFT_SKIP — CI could switch the pin-drift leg off silently:"
    grep -nF "M2_PIN_DRIFT_SKIP" "${CI_YML}" | sed 's/^/         /'
  elif ! ci_job_runs_suite "${CI_YML}"; then
    bad "(vii) no .gitlab-ci.yml job runs tests/stack/test-m2-bootstrap.sh from a live 'script:' line — a comment naming the path is not wiring, so the pin-drift leg is not wired in"
  else
    ok "(vii) .gitlab-ci.yml runs this suite and never sets M2_PIN_DRIFT_SKIP, so the CI path cannot skip pin-drift"
  fi

  # (vii-b) THE WIRING TEST ITSELF MUST BE ABLE TO SAY NO. The assertion above used
  #         to be `grep -qF "tests/stack/test-m2-bootstrap.sh"`, which a COMMENT
  #         satisfies: deleting the entire lint:m2-bootstrap job left the comment
  #         that names the path, and (vii) still printed PASS. This suite is
  #         PREMERGE_UNGATED, so that one job is its only automated run. Feed the
  #         predicate the shapes that must be refused, and one that must pass.
  WIRE="$(scratch_dir m2-wiring)"
  printf '%s\n' '# runs tests/stack/test-m2-bootstrap.sh in CI' 'other-job:' '  script:' '    - bash tests/other.sh' \
    > "${WIRE}/comment-only.yml"
  printf '%s\n' 'lint:m2-bootstrap:' '  stage: lint' '  script:' '    # - bash tests/stack/test-m2-bootstrap.sh' '    - bash tests/other.sh' \
    > "${WIRE}/commented-script.yml"
  printf '%s\n' 'other-job:' '  script:' '    - bash tests/other.sh' 'lint:m2-bootstrap:' '  stage: lint' \
    '  script:' '    - bash tests/stack/test-m2-bootstrap.sh' > "${WIRE}/live.yml"
  printf '%s\n' 'lint:m2-bootstrap:' '  stage: lint' '  script:' '    - echo hi' 'other-job:' '  script:' \
    '    - bash tests/stack/test-m2-bootstrap.sh' > "${WIRE}/other-jobs-script.yml"
  if ci_job_runs_suite "${WIRE}/comment-only.yml" || ci_job_runs_suite "${WIRE}/commented-script.yml" \
     || ci_job_runs_suite "${WIRE}/other-jobs-script.yml"; then
    bad "(vii-b) the CI wiring predicate accepted a comment, a commented-out script line, or another job's script as 'the suite is wired'"
  elif ! ci_job_runs_suite "${WIRE}/live.yml"; then
    bad "(vii-b) the CI wiring predicate refused a live 'lint:m2-bootstrap' job whose script runs the suite"
  else
    ok "(vii-b) the CI wiring predicate refuses a comment / commented-out line / another job's script and accepts a live job"
  fi
fi

# ── 2d) `make stack-m2-check` MUST NOTICE AN INCOMPLETE CACHE (#364) ──────────
# stack-m2-check used to re-run the bootstrap only when the registry container was
# down or had moved IP. It never asked whether the cache held every PINS artifact,
# so a PINS bump was not picked up on a box whose registry was already running and
# `make stack-up` died on `Could not find artifact` until a manual bootstrap. This
# drives the REAL Makefile target with a stub `docker` (registry "running" at an IP
# that matches the env file, so ONLY the cache probe can trigger a re-run) and an
# scratch copy of the Makefile whose bootstrap recipe is replaced with a marker (the
# sub-make reads ./Makefile, so the override must live in the copy itself), so
# nothing is built and no real docker/git/maven is touched.
if [ -z "${M2_SELFTEST_CHILD:-}" ]; then
  echo "-- 2d) stack-m2-check re-runs the bootstrap when the cache lacks a pinned artifact --"
  D2="$(scratch_dir m2-check)"
  mkdir -p "${D2}/bin"
  cat > "${D2}/bin/docker" <<'STUB'
#!/bin/sh
# Inert docker: the registry is always "running" at 10.9.8.7.
case "$*" in
  *State.Running*) echo true ;;
  *IPAddress*) echo 10.9.8.7 ;;
esac
exit 0
STUB
  chmod +x "${D2}/bin/docker"
  printf 'CI_API_V4_URL=http://10.9.8.7:8080/api/v4\n' > "${D2}/m2.env"
  mkdir -p "${D2}/tree/tests/stack"
  { cat "${REPO}/Makefile"; printf '\nstack-m2-bootstrap:\n\t@echo ran >> $(M2_MARK)\n'; } > "${D2}/tree/Makefile"
  cp "${REPO}/tests/stack/m2-bootstrap.sh" "${D2}/tree/tests/stack/m2-bootstrap.sh"
  # fake_cache <dir> [skip-version]: a cache holding every PINS artifact's files.
  fake_cache() {
    local dir="$1" skip="${2:-}" line a v k g b
    while IFS='|' read -r _r _s a v k g; do
      [ -n "${a}" ] || continue
      [ -z "${skip}" ] || [ "${v}" != "${skip}" ] || continue
      b="${dir}/m2/repository/${g}/${a}/${v}/${a}-${v}"
      mkdir -p "$(dirname "${b}")"; : > "${b}.pom"
      case "${k}" in jar) : > "${b}.jar" ;; jar+tests) : > "${b}.jar"; : > "${b}-tests.jar" ;; esac
    done <<< "${PIN_LINES}"
  }
  run_check() { # run_check <cache-dir> -> echoes "ran" or "idle"
    rm -f "${D2}/mark"
    ( cd "${D2}/tree" && PATH="${D2}/bin:${PATH}" M2_CACHE="$1" M2_MARK="${D2}/mark" \
        make --no-print-directory STACK_M2_ENV="${D2}/m2.env" stack-m2-check ) \
      >"${D2}/make.out" 2>&1 || { echo "error"; return; }
    [ -f "${D2}/mark" ] && echo ran || echo idle
  }
  fake_cache "${D2}/full"
  AUTH_SKIP="$(printf '%s\n' "${PINNED:-}" | sed -n 's/^hugmesh-auth-core=//p' | tail -1)"
  fake_cache "${D2}/short" "${AUTH_SKIP}"
  mkdir -p "${D2}/empty"
  R_FULL="$(run_check "${D2}/full")"; R_SHORT="$(run_check "${D2}/short")"; R_EMPTY="$(run_check "${D2}/empty")"
  if [ -z "${AUTH_SKIP}" ] || [ -z "${PIN_LINES}" ]; then
    bad "(2d) could not read the PINS table, so the stack-m2-check control did not run"
  elif [ "${R_FULL}" != "idle" ]; then
    bad "(2d) stack-m2-check re-ran the bootstrap (${R_FULL}) against a cache holding every pin with a healthy registry — false positive:"
    sed 's/^/           /' "${D2}/make.out"
  elif [ "${R_SHORT}" != "ran" ] || [ "${R_EMPTY}" != "ran" ]; then
    bad "(2d) stack-m2-check did NOT re-run the bootstrap for an incomplete cache (missing ${AUTH_SKIP}: ${R_SHORT}; empty cache: ${R_EMPTY}) — a PINS bump is invisible to make stack-up"
    sed 's/^/           /' "${D2}/make.out"
  elif ! grep -F "${AUTH_SKIP}" "${D2}/make.out" >/dev/null; then
    bad "(2d) the re-run did not name the missing pinned artifact (${AUTH_SKIP}):"
    sed 's/^/           /' "${D2}/make.out"
  else
    ok "(2d) stack-m2-check stays idle on a complete cache and re-runs the bootstrap, naming the artifact, when a pin (${AUTH_SKIP}) or the whole cache is missing"
  fi
fi

echo "-- 3) the truncation really does mean what we claim (harness) --"
# Not a guard on the repo — a proof of the semantics the comments above assert, so
# the reasoning is checkable rather than folklore.
#
# The probe is ASSEMBLED with printf rather than written as a literal heredoc,
# and that is load-bearing, not style: a heredoc fixture containing the broken
# pattern makes THIS tracked .sh file carry a code line ending in '\' followed
# by a comment line — exactly what section 2's repo-wide lint hunts — so the
# lint FLAGGED ITS OWN TEST and the suite shipped red on main (CI
# lint:m2-bootstrap failing from the day it landed; found while adding the
# pin-drift guard). ${BSL} keeps the backslash out of the tracked source while
# the generated probe.sh still ends its line with a real one.
TMP="$(scratch_dir m2-probe)"
BSL='\'
printf '%s\n' \
  'fake_docker() { echo "DOCKER:$*"; }' \
  'mvn() { echo "HOSTMVN:$*"; }' \
  "fake_docker --rm ${BSL}" \
  "  \"maven:image\" ${BSL}" \
  '  # comment inside the continuation' \
  '  mvn -B install' \
  > "${TMP}/probe.sh"
OUT="$(bash "${TMP}/probe.sh" 2>&1)"
case "${OUT}" in
  *"DOCKER:--rm maven:image"*) ok "docker really loses everything after the comment" ;;
  *) bad "harness did not reproduce the truncation: ${OUT}" ;;
esac
case "${OUT}" in
  *"HOSTMVN:-B install"*) ok "the mvn line really escapes to the host shell" ;;
  *) bad "harness did not reproduce the host escape: ${OUT}" ;;
esac

# ── the groupId in the prose (#357) ────────────────────────────────────────────
# Every PINS entry is net/hugmesh; the systems.hugmesh -> net.hugmesh move left
# help text, a WARN, a GUI tooltip and the comments around this bootstrap naming
# the retired groupId, five times over (each one fixed by hand, then rotting
# again). Any `systems.hugmesh:<artifact>` coordinate in the files that describe
# the cold build is stale, unless it sits in a quoted maven error line ("Could
# not find artifact ..."), which records what a build printed at the time. Java
# PACKAGE names (systems.hugmesh.adminbff ...) never take a colon, so they are
# not matched.
GROUPID_FILES="Makefile scripts/kind-load-images.sh scripts/patch-stack-src.sh tests/stack/m2-bootstrap.sh tests/stack/compose.m2-local.yaml tests/stack/compose.local.yaml studio/hugmesh_studio/gui/pages/localmesh.py README.md docs/LOCAL-STACK.md docs/ARCHITECTURE.md"
stale_groupid() {   # <repo root>: prints every stale file:line, nothing when clean
  local root="$1" f
  for f in ${GROUPID_FILES}; do
    [ -f "${root}/${f}" ] || continue
    grep -n 'systems\.hugmesh:' "${root}/${f}" | grep -v 'Could not find artifact' | sed "s|^|${f}:|"
  done
}
STALE="$(stale_groupid "${REPO}")"
if [ -z "${STALE}" ]; then
  ok "no file that describes the cold build names the retired systems.hugmesh groupId"
else
  bad "the retired systems.hugmesh groupId is still named (every pin is net.hugmesh):"$'\n'"${STALE}"
fi
# Control: the same scan over a tree that carries one stale coordinate must
# find it, or a silent pass above means nothing.
GTMP="$(scratch_dir m2-groupid)"
mkdir -p "${GTMP}/scripts"
printf 'echo "WARN: builds will fail to resolve systems.hugmesh:*"\n#   Could not find artifact systems.hugmesh:x:jar:1 in central\n' > "${GTMP}/scripts/kind-load-images.sh"
case "$(stale_groupid "${GTMP}")" in
  "scripts/kind-load-images.sh:1:"*) ok "control: a planted stale coordinate is reported, a quoted maven error line is not" ;;
  *) bad "control: the groupId scan missed a planted stale coordinate (or reported the quoted error line)" ;;
esac

echo
echo "== ${P} passed, ${F} failed =="
[ "${F}" -eq 0 ]
