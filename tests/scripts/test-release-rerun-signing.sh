#!/usr/bin/env bash
# test-release-rerun-signing.sh: a failed signing step, then a re-run, never ends in
# a GitHub Release (or :latest) over an unsigned image (hugmesh-generator#861).
#
# The release workflows push the image tags first and sign the pushed digest after.
# If cosign or an attestation fails, the tags already point at an unsigned digest.
# Before the repair, a workflow_dispatch on the tag skipped the build, every signing
# step skipped with it (they were gated on the build), and github-release then
# created a Release naming the unsigned image. The repair (hugmesh-forum-api#8, now
# in every image repo and in this repo's mesh-node and Akkoma workflows) hands the
# digest this commit already published to the signing steps, so the re-run signs it.
#
# tests/scripts/release_rerun_harness.py runs the workflow's jobs offline, in order,
# with GitHub's `if:` rules, against a fake registry: it fails cosign, the
# provenance attestation or the SBOM attestation in a first run, re-runs it ("Re-run
# failed jobs", and a workflow_dispatch on the tag), and checks that the second run
# signs and attests the published digest, that every tag resolves to it, and that no
# Release was ever created over a digest that lacked a signature or an attestation.
# It also checks that a version another build published is refused, not re-signed.
#
# This suite:
#   1. checks the harness's own expression rules (--self-test);
#   2. runs it on mesh-node-release.yml: every scenario must
#      hold;
#   3. runs it on mutated copies of it, each a way the repair has been or could be
#      lost, and requires the harness to catch every one. A mutation that does not
#      change its file is a failure of this suite, not a pass.
#
# Offline: no network, no docker, no cosign. Needs bash, python3 and PyYAML; without
# them it exits 2 rather than passing.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
harness="$here/release_rerun_harness.py"

pass=0
fail=0
ok() { pass=$((pass + 1)); echo "  PASS $*"; }
bad() { fail=$((fail + 1)); echo "  FAIL $*"; }

command -v python3 >/dev/null 2>&1 || { echo "FATAL: python3 is missing"; exit 2; }
python3 -c 'import yaml' 2>/dev/null || { echo "FATAL: PyYAML is missing; the harness cannot read a workflow"; exit 2; }
[ -f "$harness" ] || { echo "FATAL: $harness is missing"; exit 2; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/test-release-rerun-signing.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

echo "== harness self-test"
if out="$(python3 "$harness" --self-test 2>&1)"; then
  ok "${out##*$'\n'}"
else
  bad "harness self-test: $out"
fi

# name|workflow|image|tag prefix
# (akkoma-release.yml was retired: the Akkoma image publishes from the hugmesh-akkoma
# repository, whose release.yml carries the same re-run repair.)
WORKFLOWS="mesh-node|.github/workflows/mesh-node-release.yml|ghcr.io/hugmesh/hugmesh-mesh-node|mesh-node-v"

run_harness() { # run_harness WORKFLOW IMAGE PREFIX -> $h_rc, $h_out
  h_rc=0
  h_out="$(python3 "$harness" --workflow "$1" --image "$2" --tag-prefix "$3" 2>&1)" || h_rc=$?
}

# mutate NAME FILE OUT PYTHON-EXPR: OUT = FILE with one change, which must change it
mutate() {
  python3 - "$2" "$3" "$4" <<'PY'
import sys
src, dst, how = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(src).read()
old, new = how.split("\x1f", 1)
n = s.count(old)
if n == 0:
    sys.exit(3)
open(dst, "w").write(s.replace(old, new))
PY
}

# Each control: name|what the harness must report<US>old text<US>new text
US=$'\x1f'
CONTROLS=(
  "signing gated on the build again (the wiki-ui shape before the repair)|lacked${US}if: steps.build.outcome == 'success' || steps.exists.outputs.skip == 'true'${US}if: steps.build.outcome == 'success'"
  "the guard re-uses any published digest, not only this commit's|another commit${US}if [ -n \"\$published\" ] && [ \"\$published\" = \"\$this_commit\" ]; then${US}if [ -n \"\$published\" ]; then"
  "tags not computed on a skipped push|did not repair${US}        id: meta
        run: |${US}        id: meta
        if: steps.exists.outputs.skip != 'true'
        run: |"
  "github-release no longer waits for the image job|created${US}  github-release:
    needs: [version, image]${US}  github-release:
    needs: [version]"
  "a failed cosign signature does not fail the job|lacked${US}      - name: Sign the image digest (cosign keyless, GitHub OIDC)
        if: steps.signref.outcome == 'success'${US}      - name: Sign the image digest (cosign keyless, GitHub OIDC)
        if: steps.signref.outcome == 'success'
        continue-on-error: true"
  "the SBOM attestation skipped on a re-run|lacks sbom${US}      - name: Attest the SBOM (pushed to the registry)
        if: steps.signref.outcome == 'success'${US}      - name: Attest the SBOM (pushed to the registry)
        if: steps.signref.outcome == 'success' && steps.exists.outputs.skip != 'true'"
  "github-release creates a Release whatever the image job did|Release${US}  github-release:
    needs: [version, image]
    if: needs.version.outputs.kind == 'release'${US}  github-release:
    needs: [version, image]
    if: always() && needs.version.outputs.kind == 'release'"
)

while IFS='|' read -r name wf image prefix; do
  [ -n "$name" ] || continue
  echo "== $name: $wf"
  if [ ! -f "$root/$wf" ]; then
    bad "$wf is missing"
    continue
  fi
  run_harness "$root/$wf" "$image" "$prefix"
  summary="$(printf '%s\n' "$h_out" | tail -n 1)"
  if [ "$h_rc" = 0 ]; then
    ok "$name: $summary"
  else
    bad "$name (exit $h_rc): every scenario must hold"
    printf '%s\n' "$h_out" | grep -v '^ok - ' | sed 's/^/      /'
  fi
  for c in "${CONTROLS[@]}"; do
    cname="${c%%|*}"
    rest="${c#*|}"
    want="${rest%%"$US"*}"
    how="${rest#*"$US"}"
    m="$TMP/$name-mutant.yml"
    mrc=0
    mutate "$cname" "$root/$wf" "$m" "$how" || mrc=$?
    if [ "$mrc" != 0 ] || cmp -s "$root/$wf" "$m"; then
      bad "control '$cname' did not change $wf (the text it mutates is gone; update the control)"
      continue
    fi
    run_harness "$m" "$image" "$prefix"
    if [ "$h_rc" = 1 ] && printf '%s\n' "$h_out" | grep -F -e "$want" >/dev/null; then
      held="$(printf '%s\n' "$h_out" | tail -n 1)"
      ok "control '$cname' caught ($held)"
    else
      bad "control '$cname' NOT caught (exit $h_rc; wanted a finding naming '$want')"
      printf '%s\n' "$h_out" | tail -n 5 | sed 's/^/      /'
    fi
  done
done <<<"$WORKFLOWS"

# --- the options that let the harness run the other repos' workflows ------------
# (hugmesh-generator#861: the gateways, BFFs, games, tuwunel and others need them.)
echo "== harness options"
base="$root/.github/workflows/mesh-node-release.yml"
img="ghcr.io/hugmesh/hugmesh-mesh-node"

# --stub-step never reaches the signing path: a signing step, and a step that sets
# outputs, are refused (exit 2), and so is a name that matches no step.
for s in "Sign the image digest (cosign keyless, GitHub OIDC)" "Refuse to overwrite a published version"; do
  rc=0; out="$(python3 "$harness" --workflow "$base" --image "$img" --tag-prefix mesh-node-v --stub-step "$s" 2>&1)" || rc=$?
  if [ "$rc" = 2 ] && printf '%s\n' "$out" | grep -F "cannot be stubbed" >/dev/null; then
    ok "--stub-step refuses '$s'"
  else
    bad "--stub-step accepted '$s' (exit $rc)"
  fi
done
rc=0; out="$(python3 "$harness" --workflow "$base" --image "$img" --tag-prefix mesh-node-v --stub-step "No such step" 2>&1)" || rc=$?
if [ "$rc" = 2 ] && printf '%s\n' "$out" | grep -F "named no step" >/dev/null; then
  ok "--stub-step refuses a name that matches no step"
else
  bad "--stub-step accepted a name that matches no step (exit $rc)"
fi

# A pre-push check that needs the network (like a base-image pull) stops every
# scenario; stubbed by name, the signing path runs as written and every scenario holds.
m="$TMP/with-network-check.yml"
mutate "network check" "$base" "$m" "      - name: Build the image (no push)${US}      - name: Check the base image can be pulled
        run: curl -fsS https://ghcr.io/v2/ >/dev/null

      - name: Build the image (no push)" || bad "could not add a network check to $base"
rc=0; out="$(python3 "$harness" --workflow "$m" --image "$img" --tag-prefix mesh-node-v 2>&1)" || rc=$?
if [ "$rc" = 1 ]; then ok "a network check fails the run without --stub-step"; else bad "a network check did not fail the run (exit $rc)"; fi
rc=0; out="$(python3 "$harness" --workflow "$m" --image "$img" --tag-prefix mesh-node-v --stub-step "Check the base image can be pulled" 2>&1)" || rc=$?
if [ "$rc" = 0 ]; then ok "--stub-step on the network check: ${out##*$'\n'}"; else bad "--stub-step on the network check (exit $rc): ${out##*$'\n'}"; fi

# --image-job / --release-job: the same workflow with the jobs renamed (the
# admin/user/tube/character-forge BFFs call theirs build-and-push).
m="$TMP/renamed-jobs.yml"
python3 - "$base" "$m" <<'PY'
import sys
s = open(sys.argv[1]).read()
for old, new in (("\n  image:\n", "\n  build-and-push:\n"), ("needs: [version, image]", "needs: [version, build-and-push]")):
    if old not in s:
        sys.exit(3)
    s = s.replace(old, new)
open(sys.argv[2], "w").write(s)
PY
[ $? = 0 ] || bad "could not rename the jobs in $base"
rc=0; out="$(python3 "$harness" --workflow "$m" --image "$img" --tag-prefix mesh-node-v 2>&1)" || rc=$?
if [ "$rc" = 2 ]; then ok "a workflow with no 'image' job is refused by default"; else bad "renamed jobs: exit $rc without --image-job"; fi
rc=0; out="$(python3 "$harness" --workflow "$m" --image "$img" --tag-prefix mesh-node-v --image-job build-and-push 2>&1)" || rc=$?
if [ "$rc" = 0 ]; then ok "--image-job build-and-push: ${out##*$'\n'}"; else bad "--image-job build-and-push (exit $rc): ${out##*$'\n'}"; fi

echo "== test-release-rerun-signing.sh: ${pass} passed, ${fail} failed =="
[ "${fail}" -eq 0 ]
