#!/usr/bin/env bash
# test-seed-host-nullmail.sh — hermetic test of pcs_seed_host_nullmail_acct
# (scripts/_portage-config-lib.sh): the cross builders seed a host nullmail 88:88
# so mail-mta/nullmailer's postinst `chown nullmail:nullmail` resolves (otherwise
# "chown: invalid user" kills the payload batch and forces the per-package retry).
# getent/groupadd/useradd are shims on PATH that record calls; nothing real runs.
set -u
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
LIB="${REPO}/scripts/_portage-config-lib.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"
cat > "$T/bin/getent" <<'SH'
#!/usr/bin/env bash
# state: $STATE_PASSWD / $STATE_GROUP hold "name:id" lines
case "$1" in
  passwd) grep -qE "^($2|[^:]*:$2)\$" "$STATE_PASSWD" ;;
  group)  grep -qE "^($2|[^:]*:$2)\$" "$STATE_GROUP" ;;
esac
SH
cat > "$T/bin/groupadd" <<'SH'
#!/usr/bin/env bash
echo "groupadd $*" >> "$CALLS"; [ "${FAIL_GROUPADD:-0}" = 1 ] && exit 9; echo "nullmail:88" >> "$STATE_GROUP"
SH
cat > "$T/bin/useradd" <<'SH'
#!/usr/bin/env bash
echo "useradd $*" >> "$CALLS"; echo "nullmail:88" >> "$STATE_PASSWD"
SH
chmod +x "$T/bin/"*
fail=0
run() { # name, passwd-lines, group-lines, expect-calls-regex, expect-stderr-regex [env...]
  local name="$1" pw="$2" gr="$3" ecalls="$4" eerr="$5"; shift 5
  : > "$T/calls"; printf '%s' "$pw" > "$T/pw"; printf '%s' "$gr" > "$T/gr"
  out="$(env PATH="$T/bin:$PATH" CALLS="$T/calls" STATE_PASSWD="$T/pw" STATE_GROUP="$T/gr" "$@" \
         bash -c 'source "$1"; pcs_seed_host_nullmail_acct; echo "rc=$?"' _ "$LIB" 2>&1)"
  calls="$(cat "$T/calls")"
  if echo "$out" | grep -q '^rc=0$' && { [ -z "$ecalls" ] && [ -z "$calls" ] || echo "$calls" | grep -qE "$ecalls"; } \
     && { [ -z "$eerr" ] || echo "$out" | grep -qE "$eerr"; }; then echo "  PASS $name"
  else echo "  FAIL $name"; echo "$out" | sed 's/^/      /'; echo "      calls: $calls"; fail=1; fi
}
echo "=== pcs_seed_host_nullmail_acct ==="
run "A. absent -> groupadd+useradd with 88:88" "" "" 'useradd -u 88 -g 88' 'seeded host nullmail'
run "B. already present -> no-op"              $'nullmail:88\n' "" "" ""
run "C. uid/gid 88 taken by another -> warn, no seed, rc 0" $'other:88\n' $'other:88\n' "" 'already taken'
run "D. groupadd fails -> warn, rc 0, no useradd" "" "" '^groupadd' 'could not seed' FAIL_GROUPADD=1
if grep -q 'useradd' "$T/calls"; then echo "  FAIL D2 useradd ran after groupadd failed"; fail=1; else echo "  PASS D2 no useradd after groupadd failure"; fi
echo "=== E. every cross builder calls it behind the host guard, before the payload emerge ==="
for f in "$REPO"/build-*-stage4.sh; do
  case "$f" in *x86*) continue;; esac
  b="$(basename "$f")"
  if awk '/pcs_seed_host_nullmail_acct/{c=NR} /hostguard_mutation_allowed && \[ "\$\(id -u\)" -eq 0 \]/{g=NR} /BEGIN shared block: emerge-plan preview \(image\)/{p=NR}
          END{exit !(c && g && g<c && c<p)}' "$f"; then echo "  PASS $b"; else echo "  FAIL $b (missing/unguarded/after payload emerge)"; fail=1; fi
done
echo "=== F. pcs_seed_host_selinux_base: host gets refpolicy headers; never fatal ==="
if grep -q 'sec-policy/\* ~amd64' "$LIB" && grep -q 'emerge --noreplace --quiet --oneshot --usepkg=y --binpkg-respect-use=y sec-policy/selinux-base' "$LIB"; then
  echo "  PASS F1 helper keywords the whole sec-policy category and emerges selinux-base"; else echo "  FAIL F1"; fail=1; fi
if grep -q -- '-e /usr/share/selinux/targeted/include/Makefile' "$LIB"; then
  echo "  PASS F2 no-op when the host already has the headers"; else echo "  FAIL F2"; fail=1; fi
# Never executed here: the helper writes /etc/portage, which a root run on a dev host must not touch.
if awk '/^pcs_seed_host_selinux_base\(\)/,/^}/' "$LIB" | grep -q 'return 0' \
   && ! awk '/^pcs_seed_host_selinux_base\(\)/,/^}/' "$LIB" | grep -qE 'exit |return [1-9]'; then
  echo "  PASS F3 helper has no failing exit path (never fatal)"; else echo "  FAIL F3"; fail=1; fi
echo "=== G. every cross builder seeds selinux-base and keeps failed portage logs ==="
for f in "$REPO"/build-*-stage4.sh; do
  case "$f" in *x86*) continue;; esac
  b="$(basename "$f")"
  if grep -q '^    pcs_seed_host_selinux_base$' "$f" && grep -q '^    pcs_seed_host_samba_bdeps$' "$f" && grep -q 'pcs_keep_portage_logs' "$f"; then echo "  PASS $b"; else echo "  FAIL $b"; fail=1; fi
done
for b in orangepi-zero2 orangepi-zero2w orangepi-zero3 orangepi3-lts orangepi4-lts orangepi5 jetson frite; do
  if cat "$REPO"/specs-$b/portage/package.use/* | grep -q '^net-libs/ngtcp2 gnutls'; then echo "  PASS ngtcp2[gnutls] $b"; else echo "  FAIL ngtcp2[gnutls] $b"; fail=1; fi
done
echo "=== H. ARM spec fixups exist and are wired for every board ==="
for d in "$REPO"/specs-rpi5 "$REPO"/specs-frite "$REPO"/specs-jetson "$REPO"/specs-orangepi5 "$REPO"/specs-orangepi-zero2 \
         "$REPO"/specs-orangepi-zero2w "$REPO"/specs-orangepi-zero3 "$REPO"/specs-orangepi3-lts "$REPO"/specs-orangepi4-lts; do
  b="$(basename "$d")"; pe="$d/portage/package.env/latest-tree-fixups"
  if grep -q 'OPENSSL_ENGINE_STUBS' "$d/portage/env/openssl4-engine-stubs.conf" 2>/dev/null \
     && grep -q '^FEATURES="-buildpkg"' "$d/portage/env/no-buildpkg.conf" 2>/dev/null \
     && grep -q '^dev-embedded/u-boot-tools openssl4-engine-stubs.conf' "$pe" 2>/dev/null \
     && grep -q '^sys-block/parted *no-buildpkg.conf' "$pe" 2>/dev/null; then echo "  PASS $b"; else echo "  FAIL $b"; fail=1; fi
done
echo "=== I. per-package retry falls back to -buildpkg; noto/parted fixups ==="
for f in "$REPO"/build-*-stage4.sh; do
  case "$f" in *x86*) continue;; esac
  b="$(basename "$f")"
  if grep -qF 'FEATURES="${FEATURES:-} -buildpkg" cross_emerge' "$f"; then echo "  PASS $b"; else echo "  FAIL $b (no -buildpkg fallback)"; fail=1; fi
done
for pe in "$REPO"/specs-*/portage/package.env/latest-tree-fixups; do
  if grep -q '^media-fonts/noto *no-buildpkg.conf' "$pe"; then :; else echo "  FAIL $pe lacks noto"; fail=1; fi
done
echo "=== J. host seeds run BEFORE the first @system cross emerge (selinux-unconfined is in @system) ==="
for f in "$REPO"/build-*-stage4.sh; do
  case "$f" in *x86*) continue;; esac
  b="$(basename "$f")"
  sd="$(grep -n '^    pcs_seed_host_selinux_base$' "$f" | head -1 | cut -d: -f1)"
  sy="$(grep -n '^emerge_plan_emit system ' "$f" | head -1 | cut -d: -f1)"
  if [ -n "$sd" ] && [ -n "$sy" ] && [ "$sd" -lt "$sy" ]; then echo "  PASS $b"; else echo "  FAIL $b (seed line ${sd:-none} not before @system line ${sy:-none})"; fail=1; fi
done
echo "=== K. every board drops cifs-utils[acl,ads] (no cross samba build: bundled-Heimdal com_err clash) ==="
for d in "$REPO"/specs-*/; do
  b="$(basename "$d")"
  if cat "$d"portage/package.use/* 2>/dev/null | grep -Eq '^net-fs/cifs-utils( .*)? -acl'; then echo "  PASS $b"; else echo "  FAIL $b (cifs-utils keeps acl -> pulls net-fs/samba)"; fail=1; fi
done
echo "=== L. every ARM board caps llvm/clang parallelism (silent OOM kill at ninja step 236) ==="
for d in "$REPO"/specs-rpi5 "$REPO"/specs-frite "$REPO"/specs-jetson "$REPO"/specs-orangepi5 "$REPO"/specs-orangepi-zero2 \
         "$REPO"/specs-orangepi-zero2w "$REPO"/specs-orangepi-zero3 "$REPO"/specs-orangepi3-lts "$REPO"/specs-orangepi4-lts; do
  b="$(basename "$d")"; pe="$d/portage/package.env/latest-tree-fixups"
  if grep -q '^MAKEOPTS="-j2"' "$d/portage/env/lowmem-jobs.conf" 2>/dev/null \
     && grep -q '^llvm-core/llvm  *lowmem-jobs.conf' "$pe" && grep -q '^llvm-core/clang  *lowmem-jobs.conf' "$pe"; then echo "  PASS $b"; else echo "  FAIL $b"; fail=1; fi
done
echo "=== M. cross_emerge unsets the image's exported MAKEOPTS so package.env caps apply ==="
for f in "$REPO"/build-*-stage4.sh; do
  case "$f" in *x86*) continue;; esac
  b="$(basename "$f")"
  if awk '/^cross_emerge\(\) \{$/{f=1} f&&/^    unset MAKEOPTS$/{ok=1} f&&/^}$/{exit} END{exit !ok}' "$f"; then echo "  PASS $b"; else echo "  FAIL $b"; fail=1; fi
done
echo "=== N. every ARM board un-forces the non-ARM LLVM backends (profile forces them; package.use cannot) ==="
for f in "$REPO"/build-*-stage4.sh; do
  case "$f" in *x86*) continue;; esac
  b="$(basename "$f" -stage4.sh)"; b="${b#build-}"; d="$REPO/specs-$b"
  if grep -q '^llvm-core/llvm .*-llvm_targets_RISCV' "$d/portage/profile/package.use.force" 2>/dev/null \
     && grep -q '^cp "${SPECS_DIR}/portage/profile/package.use.force" "${SYSROOT}/etc/portage/profile/package.use.force/llvm-targets"' "$f" \
     && [ ! -e "$d/portage/package.use/llvm-targets" ]; then echo "  PASS $b"; else echo "  FAIL $b"; fail=1; fi
done
echo "=== O. every non-x86 board seeds host mesa_clc (keyword-masked: mesa -> xorg-server -> lightdm dropped) ==="
for f in "$REPO"/build-*-stage4.sh; do
  case "$f" in *x86*) continue;; esac
  b="$(basename "$f")"
  if grep -q '^    pcs_seed_host_mesa_clc$' "$f"; then echo "  PASS $b"; else echo "  FAIL $b"; fail=1; fi
done
echo "=== P. frite pre-creates wtmp/lastlog before the SELinux label pass (gate probe /var/log/wtmp) ==="
f="$REPO/build-frite-stage4.sh"
w="$(grep -n 'for _lrec in wtmp lastlog' "$f" | head -1 | cut -d: -f1)"; l="$(grep -n '^SLX_PROBE_TABLE=' "$f" | head -1 | cut -d: -f1)"
if [ -n "$w" ] && [ -n "$l" ] && [ "$w" -lt "$l" ]; then echo "  PASS frite"; else echo "  FAIL frite"; fail=1; fi
echo "=== Q. every ARM board masks librsvg-2.62.4 (cross link failure) and syncs package.mask ==="
for f in "$REPO"/build-*-stage4.sh; do
  case "$f" in *x86*) continue;; esac
  b="$(basename "$f" -stage4.sh)"; b="${b#build-}"
  if grep -q '^>=gnome-base/librsvg-2.62.4' "$REPO/specs-$b/portage/package.mask/librsvg" \
     && grep -q '^pcs_sync_dir "${SPECS_DIR}/portage/package.mask" "${SYSROOT}/etc/portage/package.mask"' "$f"; then echo "  PASS $b"; else echo "  FAIL $b"; fail=1; fi
done
echo "=== R. host mesa_clc seed carries the panfrost/asahi flags the sysroot mesa asks for ==="
if grep -q "dev-util/mesa_clc video_cards_panfrost video_cards_asahi" "$REPO/scripts/_portage-config-lib.sh"; then echo "  PASS"; else echo "  FAIL"; fail=1; fi
echo "=== S. every ARM board ships the librsvg sysroot-path hook and the builder copies env subdirs ==="
for f in "$REPO"/build-*-stage4.sh; do
  case "$f" in *x86*) continue;; esac
  b="$(basename "$f" -stage4.sh)"; b="${b#build-}"
  if grep -q '^pre_src_compile()' "$REPO/specs-$b/portage/env/gnome-base/librsvg" \
     && grep -q '^post_src_compile()' "$REPO/specs-$b/portage/env/gnome-base/librsvg" \
     && grep -q '^cp -R "${SPECS_DIR}/portage/env/gnome-base" "${SYSROOT}/etc/portage/env/"' "$f"; then echo "  PASS $b"; else echo "  FAIL $b"; fail=1; fi
done
echo "=== T. x86 keeps checkpolicy on the same (testing) release as libsepol ==="
if grep -q '^sys-apps/checkpolicy ~amd64' "$REPO/specs-x86/portage/package.accept_keywords/selinux" && grep -q '^sys-libs/libsepol ~amd64' "$REPO/specs-x86/portage/package.accept_keywords/selinux"; then echo "  PASS"; else echo "  FAIL"; fail=1; fi
echo "=== U. rpi5 desktop list does not request netsurf (nsgenbind has no cross build) ==="
if grep -q '^www-client/netsurf' "$REPO/specs-rpi5/portage/packages-desktop.list"; then echo "  FAIL"; fail=1; else echo "  PASS"; fi
echo "=== V. every non-x86 builder seeds host intltool (lxde-common configure) ==="
for f in "$REPO"/build-*-stage4.sh; do
  case "$f" in *x86*) continue;; esac
  b="$(basename "$f")"
  if grep -q '^    pcs_seed_host_intltool$' "$f"; then echo "  PASS $b"; else echo "  FAIL $b"; fail=1; fi
done
echo "=== W. rpi5 desktop pins libfm -automount (no gvfs/gtk-4/libsecret chain on the cross build) ==="
if grep -q '^x11-libs/libfm -automount' "$REPO/specs-rpi5/portage/package.use/desktop"; then echo "  PASS"; else echo "  FAIL"; fail=1; fi
echo "=== X. x86 builds man-db without nls (po4a translation step fails: ./po/.pot) ==="
if grep -q '^sys-apps/man-db -nls' "$REPO/specs-x86/portage/package.use/man-db"; then echo "  PASS"; else echo "  FAIL"; fail=1; fi
echo "=== Y. rpi5 desktop pins pinentry -gtk (no gcr:4/gtk-4/libsecret chain on the cross build) ==="
if grep -q '^app-crypt/pinentry -gtk' "$REPO/specs-rpi5/portage/package.use/desktop"; then echo "  PASS"; else echo "  FAIL"; fail=1; fi
echo "=== Z. Wi-Fi: a desktop image ships it ON (auto), every other role OFF, an explicit false stays hardened ==="
for b in "$REPO"/build-*-stage4.sh; do
  if ! grep -q 'ENABLE_WIFI="${ENABLE_WIFI:-auto}"' "$b"; then echo "  FAIL $(basename "$b"): default is not auto"; fail=1; fi
done
zt=$(mktemp -d); zfn=$(sed -n '/^harden_radios() {/,/^}/p' "$REPO/build-x86-host-stage4.sh")
zcase() { # ROLE_CLIENT ENABLE_WIFI expect(on|off)
  rm -rf "$zt/s"; mkdir -p "$zt/s"
  ( info() { :; }; MODPROBE_RADIO_CONF=r.conf; ROLE_CLIENT=$1; ENABLE_WIFI=$2; ENABLE_BLUETOOTH=false
    eval "$zfn"; harden_radios "$zt/s" ) >/dev/null 2>&1
  if grep -q 'blacklist cfg80211' "$zt/s/etc/modprobe.d/r.conf"; then got=off; else got=on; fi
  if [ "$got" = "$3" ] && { [ "$3" = off ] || [ ! -e "$zt/s/etc/NetworkManager/conf.d/10-no-wifi.conf" ]; }; then echo "  PASS client=$1 wifi=$2 -> $got"; else echo "  FAIL client=$1 wifi=$2 -> $got (want $3)"; fail=1; fi
}
zcase true auto on; zcase false auto off; zcase true false off; zcase false true on; zcase true true on
# Frite's ROLE is "desktop" even for the headless --desktop none image: its auto follows DESKTOP.
zfr=$(sed -n '/^harden_radios() {/,/^}/p' "$REPO/build-frite-stage4.sh")
for z in light:on none:off; do
  rm -rf "$zt/f"; mkdir -p "$zt/f"
  ( info() { :; }; ROLE=desktop; DESKTOP=${z%:*}; ENABLE_WIFI=auto; ENABLE_BLUETOOTH=false; eval "$zfr"; harden_radios "$zt/f" ) >/dev/null 2>&1
  if grep -rq 'blacklist cfg80211' "$zt/f/etc/modprobe.d"; then got=off; else got=on; fi
  if [ "$got" = "${z#*:}" ]; then echo "  PASS frite desktop=${z%:*} -> $got"; else echo "  FAIL frite desktop=${z%:*} -> $got (want ${z#*:})"; fail=1; fi
done
rm -rf "$zt"
for b in "$REPO"/build-*-stage4.sh; do
  if grep -q -- '--disable-wifi) ENABLE_WIFI=false;' "$b"; then :; else echo "  FAIL $(basename "$b"): no --disable-wifi (Studio cannot lock Wi-Fi off on a desktop)"; fail=1; fi
done
echo "  checked --disable-wifi in every builder"
[ "$fail" = 0 ] && echo "ALL PASS" || { echo "FAILED"; exit 1; }
