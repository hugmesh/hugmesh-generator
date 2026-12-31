#!/usr/bin/env bash
# test-frite-text-browsers-cross.sh — lynx and w3m (Frite's text browsers, #1617) cross-compile.
#
# THE DEFECT. The 2026-12-30 Frite installer build died at the stage4 payload check
# ("missing role-defining binaries: lynx w3m"): lynx's inner make read the outer MAKEFLAGS
# ("No rule to make target '-C'") and w3m's build-time helper ran under qemu-user with no
# sysroot ("Could not open '/lib/ld-linux-aarch64.so.1'"). Static check that the per-package
# env is wired: package.env names both packages and the env file sets both fixes.
set -u
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
pe="${here}/specs-frite/portage/package.env/text-browsers"
ev="${here}/specs-frite/portage/env/text-browsers-cross.conf"
P=0; F=0
ok()  { P=$((P+1)); echo "ok   $1"; }
bad() { F=$((F+1)); echo "FAIL $1"; }
has() { if grep -qE -- "$3" "$2" 2>/dev/null; then ok "$1"; else bad "$1"; fi; }
has "lynx uses the cross env"          "$pe" '^www-client/lynx +text-browsers-cross\.conf$'
has "w3m uses the cross env"           "$pe" '^www-client/w3m +text-browsers-cross\.conf$'
has "inherited MAKEFLAGS is dropped"   "$ev" '^MAKEFLAGS=""$'
has "qemu-user finds the sysroot"      "$ev" '^QEMU_LD_PREFIX="\$\{ESYSROOT\}"$'
for p in lynx w3m; do
  has "${p} stays in the light-desktop list" "${here}/specs-frite/portage/packages-light-desktop.list" "^www-client/${p}\$"
done
echo "== RESULT: ${P} passed, ${F} failed =="
[ "$F" -eq 0 ]
