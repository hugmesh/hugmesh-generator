#!/usr/bin/env bash
# test-heavy-apps-bin.sh — heavy userland apps default to prebuilt -bin packages.
#
# Incident (2026-12-23): a 26 h thick image build compiled www-client/firefox from source;
# a compile job was SIGTERMed by the low-memory killer, portage (--keep-going) dropped
# firefox, and the builder then refused to finish the image. Firefox, thunderbird and
# libreoffice all have a prebuilt -bin twin in the gentoo tree, so the x86 builder now swaps
# the source atoms for the -bin ones BY DEFAULT and keeps the source build as the opt-in
# --compile-heavy-apps. Pins: (A) the swap function, executed; (B) the real map; (C) the
# real package lists end to end (default = no source atom, exactly one -bin; opt-in = source
# kept); (D) the builder is wired the right way round.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/../.." && pwd)"
SPEC="${REPO}/specs-x86/portage"
B="${REPO}/build-x86-host-stage4.sh"
P=0; F=0
ok()  { P=$((P+1)); printf '  PASS %s\n' "$1"; }
bad() { F=$((F+1)); printf '  FAIL %s\n' "$1" >&2; }
# shellcheck source=../../scripts/_portage-config-lib.sh
source "${REPO}/scripts/_portage-config-lib.sh"

echo "-- A) pcs_prefer_binary_apps (executed, fixture map) --"
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
printf '# c\nwww-client/firefox www-client/firefox-bin\n\nmail-client/thunderbird\tmail-client/thunderbird-bin # tail\n' > "${T}/m"
out="$(printf 'a/x\nwww-client/firefox\nmail-client/thunderbird\nwww-client/firefox-bin\na/y\n' | pcs_prefer_binary_apps "${T}/m" | tr '\n' ' ')"
[ "${out}" = "a/x www-client/firefox-bin mail-client/thunderbird-bin a/y " ] \
    && ok "swaps mapped atoms, keeps order, de-duplicates the -bin twin" || bad "unexpected output: '${out}'"
out="$(printf 'a/x\nb/y\n' | pcs_prefer_binary_apps "${T}/none" | tr '\n' ' ')"
[ "${out}" = "a/x b/y " ] && ok "a missing map is a pass-through no-op" || bad "missing map changed the list: '${out}'"
out="$(printf 'www-client/firefox-bin\nwww-client/firefox\n' | pcs_prefer_binary_apps "${T}/m" | tr '\n' ' ')"
[ "${out}" = "www-client/firefox-bin " ] && ok "-bin first then source still yields one -bin" || bad "dedupe order wrong: '${out}'"

echo "-- B) the real map --"
for pair in "www-client/firefox:www-client/firefox-bin" "mail-client/thunderbird:mail-client/thunderbird-bin" \
            "app-office/libreoffice:app-office/libreoffice-bin"; do
    if grep -Eq "^${pair%%:*}[[:space:]]+${pair##*:}([[:space:]]|\$)" "${SPEC}/heavy-apps-bin.map"; then ok "map has ${pair%%:*} -> ${pair##*:}"
    else bad "map missing ${pair%%:*} -> ${pair##*:}"; fi
done
if grep -vE '^[[:space:]]*(#|$)' "${SPEC}/heavy-apps-bin.map" | awk '$2 !~ /-bin$/ {x=1} END{exit !x}'; then
    bad "a map target is not a -bin atom"; else ok "every map target is a -bin atom"; fi

echo "-- C) real lists end to end --"
lists=("${SPEC}/packages-desktop.list" "${SPEC}/packages-desktop-full.list" "${SPEC}/packages-desktop-capable.list")
base="$(grep -hv '^\s*#' "${lists[@]}" | grep -v '^\s*$')"
echo "${base}" | grep -qx 'www-client/firefox' && ok "capable list still names the source firefox (opt-in source)" \
    || bad "capable list no longer names www-client/firefox"
dflt="$(printf '%s\n' "${base}" | pcs_prefer_binary_apps "${SPEC}/heavy-apps-bin.map")"
for src in www-client/firefox mail-client/thunderbird app-office/libreoffice; do
    if printf '%s\n' "${dflt}" | grep -qx "${src}"; then bad "default set still has source ${src}"
    else ok "default set has no source ${src}"; fi
    n="$(printf '%s\n' "${dflt}" | grep -cx "${src}-bin")"
    [ "${n}" = "1" ] && ok "default set has exactly one ${src}-bin" || bad "default set has ${n} x ${src}-bin"
done
printf '%s\n' "${dflt}" | grep -qx 'dev-qt/qtwebengine' && bad "qtwebengine (no -bin) was swapped" || ok "no qtwebengine in the lists directly (stays a capped source build via neochat)"

echo "-- D) builder wiring --"
grep -q '^HEAVY_FROM_SOURCE=false' "${B}" && ok "default is binary (HEAVY_FROM_SOURCE=false)" || bad "HEAVY_FROM_SOURCE default is not false"
grep -q -- '--compile-heavy-apps) HEAVY_FROM_SOURCE=true' "${B}" && ok "--compile-heavy-apps flips it" || bad "flag not parsed"
grep -q -- '--compile-heavy-apps  Compile' "${B}" && ok "usage documents the flag" || bad "usage text missing"
awk '/^if ! \$\{HEAVY_FROM_SOURCE\}; then/{f=1} f&&/pcs_prefer_binary_apps/{x=1} END{exit !x}' "${B}" \
    && ok "the swap runs only when NOT --compile-heavy-apps" || bad "swap not guarded by ! HEAVY_FROM_SOURCE"
bash -n "${B}" && ok "builder parses (bash -n)" || bad "builder has a syntax error"

printf '%s passed, %s failed\n' "${P}" "${F}"
[ "${F}" -eq 0 ]
