#!/usr/bin/env bash
# test-frite-medium-fstab.sh — both Frite boot media (LIVE and INSTALLER) squash a rootfs whose
# /etc/fstab carries only the tmpfs entries, and put the installed fstab back afterwards.
#
# THE DEFECT. The installed layout's fstab names LABEL=FRITE_BOOT (vfat) and LABEL=FRITE_ROOT.
# Neither label exists on a boot medium, so OpenRC's fsck step failed ("Filesystems couldn't be
# fixed"), rc aborted, and the boot never reached the default runlevel: no display manager and, on
# the installer, no sshd. #1602 fixed the LIVE medium only; the encrypted-root installer test of
# 2026-12-30 (tests/qemu/frite-emmc-install.sh) reached a login prompt and never answered ssh.
#
# A static check of build-frite-stage4.sh: each squash site strips the fstab before squashing,
# excludes the backup from the image, and restores the installed fstab before anything else reads
# the sysroot (the stage4 tarball install-frite.sh rewrites, and a --resume).
set -u
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
f="${here}/build-frite-stage4.sh"
P=0; F=0
ok()  { P=$((P+1)); echo "ok   $1"; }
bad() { F=$((F+1)); echo "FAIL $1"; }
chk() { if grep -qE -- "$2" "$f"; then ok "$1"; else bad "$1"; fi; }

for site in LIVE INST; do
  chk "${site}: the installed fstab is backed up"       "^    ${site}_FSTAB_BAK=\"\\\$\{SYSROOT\}/etc/fstab.installed-layout\""
  chk "${site}: only tmpfs/comment lines stay"          "grep -E '\\^\\(tmpfs\\|#\\)' \"\\\$\{${site}_FSTAB_BAK\}\" > \"\\\$\{SYSROOT\}/etc/fstab\""
  chk "${site}: the backup is excluded from the image"  "e etc/fstab.installed-layout"
  chk "${site}: the installed fstab is put back"        "mv -f \"\\\$\{${site}_FSTAB_BAK\}\" \"\\\$\{SYSROOT\}/etc/fstab\""
done
n=$(grep -c "exclude='./etc/fstab.installed-layout'" "$f")
[ "$n" -ge 2 ] && ok "both tar2sqfs fallbacks exclude the backup" || bad "both tar2sqfs fallbacks exclude the backup ($n)"

echo "== ${P} passed, ${F} failed =="
[ "${F}" -eq 0 ]
