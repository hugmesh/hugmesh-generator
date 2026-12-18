#!/usr/bin/env bash
# test-java-libs-switch.sh — JAVA_LIBS=packages is the default way the Java services get
# their org libraries; JAVA_LIBS=source is the opt-in local build (decision 27, #347).
set -uo pipefail
cd "$(dirname "$0")/../.."
pass=0; fail=0
ok()  { pass=$((pass+1)); echo "  PASS $1"; }
bad() { fail=$((fail+1)); echo "  FAIL $1"; }
flags() { make -s --eval='print-flags: ; @echo "$(STACK_M2_FLAGS)"' print-flags "$@" 2>/dev/null; }

[ "$(flags)" = "-f tests/stack/compose.packages.yaml" ] && ok "default JAVA_LIBS is packages (mounts the packages override)" || bad "default flags: '$(flags)'"
[ "$(flags JAVA_LIBS=packages)" = "-f tests/stack/compose.packages.yaml" ] && ok "JAVA_LIBS=packages mounts the packages override" || bad "packages flags: '$(flags JAVA_LIBS=packages)'"
out=$(flags JAVA_LIBS=source); case "$out" in *compose.packages*) bad "source must not mount the packages override: '$out'";; *) ok "JAVA_LIBS=source does not mount the packages override";; esac

# the check target
env -u PACKAGES_READ_TOKEN make stack-java-libs-check >/dev/null 2>&1 && bad "packages without a token must be refused" || ok "packages without PACKAGES_READ_TOKEN is refused"
msg=$(env -u PACKAGES_READ_TOKEN make stack-java-libs-check 2>&1); case "$msg" in *"JAVA_LIBS=source"*) ok "the refusal names the source fallback";; *) bad "the refusal does not say how to build from source";; esac
PACKAGES_READ_TOKEN=x make stack-java-libs-check >/dev/null 2>&1 && ok "packages with a token passes" || bad "packages with a token must pass"
env -u PACKAGES_READ_TOKEN make stack-java-libs-check JAVA_LIBS=source >/dev/null 2>&1 && ok "source needs no token" || bad "source must not need a token"
make stack-java-libs-check JAVA_LIBS=bogus >/dev/null 2>&1 && bad "a bad JAVA_LIBS must be refused" || ok "a bad JAVA_LIBS is refused"

# stack-build runs the check first
grep -qE '^stack-build: stack-java-libs-check ' Makefile && ok "stack-build checks JAVA_LIBS first" || bad "stack-build does not run stack-java-libs-check"

# the packages override covers exactly the services the m2 override covers
a=$(grep -E '^  hugmesh-[a-z-]+:$' tests/stack/compose.packages.yaml | sort)
b=$(grep -E '^  hugmesh-[a-z-]+:$' tests/stack/compose.m2-local.yaml | sort)
[ "$a" = "$b" ] && ok "compose.packages.yaml lists the same Java services as compose.m2-local.yaml" || bad "service lists differ between compose.packages.yaml and compose.m2-local.yaml"
grep -q 'environment: PACKAGES_READ_TOKEN' tests/stack/compose.packages.yaml && ok "the secret comes from the environment, not a file" || bad "secret source is not the environment"
! grep -qE '^\s+environment:\s*$' tests/stack/compose.packages.yaml && ok "no runtime environment: block in the override" || bad "override carries an environment: block"

echo "== java libs switch: $pass passed, $fail failed =="
[ "$fail" -eq 0 ] || exit 1
