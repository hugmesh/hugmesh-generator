#!/usr/bin/env bash
# specs/usr/sbin/hugmesh-dial-shell: the one command the BFF dial account may run
# (hugmesh-generator#367). Runs the real wrapper against stub `flatpak`, `logger` and
# a stub login shell; nothing touches the host. Run: bash tests/scripts/test-dial-shell.sh
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
W="${REPO}/specs/usr/sbin/hugmesh-dial-shell"
T="$(mktemp -d "${TMPDIR:-/tmp}/dialshell.XXXXXX")"; trap 'rm -rf "${T}"' EXIT
mkdir -p "${T}/bin"
cat >"${T}/bin/flatpak" <<'S'
#!/bin/bash
echo "FLATPAK $*"
S
cat >"${T}/bin/logger" <<'S'
#!/bin/bash
echo "$*" >>"${LOGFILE}"
S
cat >"${T}/shell" <<'S'
#!/bin/bash
echo "SHELL $*"
S
chmod +x "${T}/bin/flatpak" "${T}/bin/logger" "${T}/shell"
P=0; F=0
ok(){ P=$((P+1)); echo "  PASS $*"; }; bad(){ F=$((F+1)); echo "  FAIL $*"; }

# run CMD... -> $rc, $out ; SSH_ORIGINAL_COMMAND is set only when given
run() {
  local cmd="${1-__unset__}"
  : >"${T}/log"
  if [ "${cmd}" = "__unset__" ]; then
    out="$(env -u SSH_ORIGINAL_COMMAND PATH="${T}/bin:${PATH}" SHELL="${T}/shell" LOGFILE="${T}/log" bash "${W}" 2>&1)"; rc=$?
  else
    out="$(env SSH_ORIGINAL_COMMAND="${cmd}" PATH="${T}/bin:${PATH}" SHELL="${T}/shell" LOGFILE="${T}/log" bash "${W}" 2>&1)"; rc=$?
  fi
}

[ "$(id -u)" != 0 ] || { echo "run as a normal user (the wrapper refuses root)"; exit 2; }

run
[ "${rc}" = 0 ] && [ "${out}" = "SHELL -l" ] && ok "no command: an interactive login shell" || bad "no command: rc=${rc} out=${out}"
run ""
[ "${rc}" = 0 ] && [ "${out}" = "SHELL -l" ] && ok "empty command: an interactive login shell" || bad "empty command: rc=${rc} out=${out}"
run "flatpak install -y org.example.App"
[ "${rc}" = 0 ] && [ "${out}" = "FLATPAK install -y -- org.example.App" ] && ok "flatpak install -y <ref> runs" || bad "install: rc=${rc} out=${out}"
run "flatpak install -y flathub:app/org.example.App/x86_64/stable"
[ "${rc}" = 0 ] && ok "a remote:ref with slashes runs" || bad "remote ref: rc=${rc} out=${out}"

refused() { # refused NAME COMMAND
  run "$2"
  if [ "${rc}" = 126 ] && ! printf '%s' "${out}" | grep '^FLATPAK\|^SHELL' >/dev/null && [ -s "${T}/log" ]; then ok "refused: $1"
  else bad "NOT refused: $1 (rc=${rc} out=${out})"; fi
}
refused "another program" "id"
refused "a second command after the ref" "flatpak install -y org.x.A; id"
refused "command substitution in the ref" 'flatpak install -y $(id)'
refused "backticks in the ref" 'flatpak install -y `id`'
refused "an && chain" "flatpak install -y org.x.A && id"
refused "a pipe" "flatpak install -y org.x.A | sh"
refused "a redirect" "flatpak install -y org.x.A > /etc/passwd"
refused "a newline then a command" $'flatpak install -y org.x.A\nid'
refused "no ref" "flatpak install -y"
refused "an option as the ref" "flatpak install -y --user"
refused "a second ref" "flatpak install -y org.x.A org.x.B"
refused "a different subcommand" "flatpak run org.x.A"
refused "uninstall" "flatpak uninstall -y org.x.A"
refused "extra spaces" "flatpak  install -y org.x.A"
refused "a shell" "bash"
refused "scp/sftp subsystem request" "/usr/lib/ssh/sftp-server"
refused "sudo" "sudo -n true"

# the wrapper is the sole entry: refuses to run as root
if [ -x /usr/bin/fakeroot ]; then :; fi
grep -q 'will not run as root' "${W}" && ok "the wrapper refuses uid 0" || bad "no uid-0 refusal"
[ -x "${W}" ] && ok "the wrapper is executable" || bad "wrapper not executable"

echo "== done: ${P} passed, ${F} failed =="
[ "${F}" -eq 0 ]
