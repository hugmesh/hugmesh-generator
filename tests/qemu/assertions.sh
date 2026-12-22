#!/bin/bash
# assertions.sh — runs INSIDE the QEMU guest (over SSH) to verify the image
# booted, provisioned from the KEYS partition, and brought up its services.
#
# Exits non-zero if any assertion fails. Expects to run with sudo rights.
#
# THE ROLE VOCABULARY IS PREPENDED, NOT SOURCED. This file is piped into the guest
# (`ssh ... 'sudo bash -s' < assertions.sh`), so it has no sibling files to source.
# Both call sites — tests/qemu/run-qemu-test.sh and tests/qemu/docker-entrypoint.sh —
# `cat scripts/_roles-lib.sh assertions.sh` instead, and the hermetic harness
# (tests/qemu/role_topology_test.sh) does the same when it builds its extract. The
# fallback below keeps the file runnable on its own; it degrades to "no alias folding"
# rather than to a restated second copy of the vocabulary.
set -u

# Service state is read from `rc-status -a`, NOT `rc-service NAME status`: on an SELinux image rc-service
# re-executes through run_init, which asks the calling user for a PASSWORD. A harness (or an operator over
# ssh) cannot answer, so the status call failed ("Authentication failed for tester") and three failed
# attempts locked the account with pam_faillock, which then turned every remaining service check into a
# false "not started" for services that were running (NetworkManager, hugmesh-firewall-reconcile, snort,
# tailscaled on the 2026-12-18 backend-gpu run). rc-status only reads /run/openrc, so it needs no auth.
_rc_started() { # NAME
    local _o
    # No rc-status (a hermetic fixture run with a stubbed rc-service): ask rc-service, as before.
    command -v rc-status >/dev/null 2>&1 || { rc-service "$1" status >/dev/null 2>&1; return; }
    _o="$(rc-status -a 2>/dev/null)" || _o=""
    grep -Eq "^[[:space:]]*${1}[[:space:]]+\[[[:space:]]*started" <<<"${_o}"
}

if ! declare -F hugmesh_role_canonicalize >/dev/null 2>&1; then
    hugmesh_role_canonicalize() { printf '%s\n' "$1"; }
    HUGMESH_ROLES_CANONICAL="${HUGMESH_ROLES_CANONICAL:-<role vocabulary not prepended>}"
fi

PASS=0; FAIL=0
ok()   { echo "  PASS  $*"; PASS=$((PASS+1)); }
bad()  { echo "  FAIL  $*"; FAIL=$((FAIL+1)); }
# skip() counts as NOTHING. An assertion that does not apply to this node must not
# inflate the PASS total the harness scrapes ("RESULT: N passed") into the grid.
skip() { echo "  SKIP  $*"; }
check(){ if eval "$2" >/dev/null 2>&1; then ok "$1"; else bad "$1"; fi; }

echo "== HugMesh RPi 5 image — boot/provision assertions =="
echo "-- identity --"
# THE BAKED HOSTNAME PASSES THE OLD TEST WITH NO PROVISIONING AT ALL.
# The old form excluded only the literals 'localhost' and 'gentoo', but both builders
# bake a role-derived name into the image before it ever boots: rpi5 sets
# HOSTNAME=gentoo-${BOARD} / ${BRAND}-${ROLE} (build-rpi5-stage4.sh:1276-1277, written
# at :3821) and x86 sets ${BRAND}-pki / -be / -fe / -host / -omnibus / ...
# (build-x86-host-stage4.sh:1241-1310, written at :4221). Every one of those clears
# both literals, so the check could not fail on any image this harness boots.
# Assert the value provisioning actually APPLIED instead: provision_identity() logs
# "Hostname set to <hn>" only after the manifest's .hostname passed RFC-1123
# validation and was written (specs/etc/keys-provision/provision.sh:477-483).
# Exactly two scripts feed this file to a guest — tests/qemu/run-qemu-test.sh:257 and
# tests/qemu/docker-entrypoint.sh:1011-1050 (whole-repo grep for "assertions.sh",
# re-run 2026-08-26: every other hit is prose or matrix-assertions.sh; run-qemu-e2e.sh boots
# guests but never runs this file) — and both always put .hostname in the manifest
# (run-qemu-test.sh:183 "hugmesh-test", docker-entrypoint.sh:795
# "hugmesh-${ROLE}-qemu"), so a missing log line here means provisioning did not apply
# one. Deliberately strict: a manifest with no .hostname at all fails this too.
_hn_applied="$(sed -n 's/^.*Hostname set to \(..*\)$/\1/p' /var/log/keys-provision.log 2>/dev/null | tail -1)"
check "hostname is the one KEYS provisioning applied (log:'${_hn_applied:-<none logged>}' live:'$(hostname)')" \
    '[ -n "${_hn_applied}" ] && [ "$(hostname)" = "${_hn_applied}" ]'
check "/etc/hugmesh/role marker present"       '[ -f /etc/hugmesh/role ]'

echo "-- KEYS provisioning --"
check "keys-provision ran (done marker)"          '[ -f /var/lib/keys-provision/done ]'
check "users created from KEYS"                   '[ -f /var/lib/keys-provision/users.created ]'
check "provision log exists"                      '[ -f /var/log/keys-provision.log ]'

echo "-- users / ssh --"
check "test user 'tester' exists"                 'id tester'
# tester's sudo route (wheel, or not wheel on a desktop-governance-governed image)
# is graded under "-- sudo / desktop governance --", after the KEYS mount below:
# whether the image is governed is partly a question about the stick.
check "tester authorized_keys installed"          '[ -s /home/tester/.ssh/authorized_keys ]'
check "sshd is running"                            'pgrep -x sshd'
check "ssh host keys present"                      'ls /etc/ssh/ssh_host_*_key'

echo "-- mesh VPN --"
# ── per-node network options (scripts/_node-network-lib.sh): only an image built with
#    --wifi-*/--vpn-*/--discovery-* carries /etc/hugmesh/discovery.conf
if [ -f /etc/hugmesh/discovery.conf ]; then
    check "node network: net-provision, pki-discover and pki-announce installed" \
        '[ -x /usr/sbin/hugmesh-net-provision ] && [ -x /usr/sbin/hugmesh-pki-discover ] && [ -x /usr/sbin/hugmesh-pki-announce ]'
    check "node network: discovery methods baked" 'grep -q "^DISCOVERY_METHODS=" /etc/hugmesh/discovery.conf'
    if [ -f /etc/hugmesh/network/wifi.conf ]; then
        check "node network: baked Wi-Fi dir is 0700 and its secret 0600" \
            '[ "$(stat -c %a /etc/hugmesh/network)" = 700 ] && { [ ! -f /etc/hugmesh/network/wifi.psk ] || [ "$(stat -c %a /etc/hugmesh/network/wifi.psk)" = 600 ]; }'
        check "node network: net-provision wrote a 0600 NetworkManager keyfile with the baked SSID" \
            '/usr/sbin/hugmesh-net-provision >/dev/null 2>&1; f=/etc/NetworkManager/system-connections/hugmesh-wifi.nmconnection; [ "$(stat -c %a $f)" = 600 ] && grep -q "^ssid=$(sed -n "s/^SSID=//p" /etc/hugmesh/network/wifi.conf)\$" $f'
    fi
    if grep -q "^CONTROL_NAME=." /etc/hugmesh/discovery.conf; then
        check "node network: a discovery/announce service is in the default runlevel" \
            '[ -L /etc/runlevels/default/hugmesh-pki-discover ] || [ -L /etc/runlevels/default/hugmesh-pki-announce ]'
    fi
fi
check "headscale binary present"                  'command -v headscale'
# WHETHER THIS NODE WAS ASKED TO RUN HEADSCALE IS A MANIFEST QUESTION, NOT A
# HEADSCALE QUESTION.
#
# The old gate gave headscale a vote on whether it was ever meant to exist:
# `rc-service headscale status` OR the runlevel symlink. A node that was told to be a
# control server and never got one answers "no" to both, fell into the else branch and
# collected two ok() lines — two PASSes for exactly the failure they were written to
# catch. INTENT is resolved below from what the MANIFEST asked, strongest source first:
#
#  1. provision.json on the KEYS media, which is still attached at assertion time:
#     run-qemu-test.sh:229 and launch-pi.sh:258-261 / launch-arm.sh:309-313 /
#     launch-x86.sh:234-237 keep the
#     disk plugged in for the whole run, at the same label and layout provision.sh
#     itself mounts at boot (specs/etc/keys-provision/provision.sh:207-241). This is
#     the ONLY source that survives headscale being absent, because
#     provision_headscale() bails at provision.sh:603 on `have headscale` BEFORE it
#     ever reads .headscale.enabled — so on a binary-less node the log holds the
#     OBSERVATION "headscale not installed" and no statement of intent whatsoever.
#     That line is never read as intent here: a node asked for headscale and missing
#     the binary reaches the checks below and FAILS them.
#  2. Only if that media is unreadable (stick pulled, hand-run): the manifest DECISIONS
#     provision.sh logged. "headscale disabled in manifest" (provision.sh:607) is the
#     disabled branch; the other patterns are reachable only past that branch's
#     `return 0` at provision.sh:610. The log is append-only (provision.sh:51), so the
#     LAST decision wins and a re-provision that flipped the manifest reads the right
#     way round. This tier is PARTIAL by construction: every enabled-branch log line is
#     conditional (config staged, endpoint resolved, users/preauth keys declared), so
#     an enabled node that logged none of them lands in "unknown", not in "wanted".
#
# Unknown emits neither a PASS nor a FAIL — it is not evidence in either direction.
# Both payload generators are covered, and BOTH now derive the value per role
# (run-qemu-test.sh:175-178, docker-entrypoint.sh:787-790 — pki|generic|omnibus).
# run-qemu-test.sh used to hardcode enabled:true for EVERY role; the role/manifest
# cross-check below turned that stale payload into a FAIL against a correct backend
# image, so it was ported to the same derivation rather than special-cased here.
_hs_want=unknown          # true = manifest asked for it | false = it did not | unknown
_hs_src=""
# Second consumer of the same mount: the SELinux mode the manifest ASKED for
# (used by the kernel-hardening section below). Captured here because this is
# the only place the KEYS media is mounted.
_slx_mode_want=""
_slx_mode_src=""
# Third consumer: what the manifest asked of the MESH CLIENT (2026-11-04).
# provision_tailscale() DELETES tailscaled from the default runlevel when
# .tailscale.enabled is not true, so the runlevel check in assert_role_topology and
# the join checks in the mesh-client section must follow the manifest, not assume.
# _ts_key says what the node could join WITH — never the key itself:
#   authkey  the stick carries a non-empty tailscale auth key (joins someone's tailnet)
#   preauth  the manifest declares headscale preauth keys (a control node self-joins)
#   none     neither: tailscaled runs but there is nothing to join with
_ts_want=unknown
_ts_src=""
_ts_key=none
# _ts_routes: the routes this node ADVERTISES (--advertise-routes in .tailscale.up_args),
# comma-separated; empty for a client that only accepts routes. assert_mesh_client grades
# that every one of them is served on the tailnet.
_ts_routes=""
# Fourth consumer: does the STICK carry desktop-governance templates? That is half
# of provision.sh's desktop_governance_governed() (the baked dir is the other
# half), which decides whether provision_users() confers wheel at all.
_gov_keys=false
_hs_dev="$(blkid -L "${KEYS_LABEL:-KEYS}" 2>/dev/null || true)"
if [ -n "${_hs_dev}" ] && command -v jq >/dev/null 2>&1; then
    _hs_mnt="$(mktemp -d 2>/dev/null || echo '')"
    if [ -n "${_hs_mnt}" ] && { mount -o ro,nosuid,nodev,noexec "${_hs_dev}" "${_hs_mnt}" 2>/dev/null \
                                || mount -t vfat -o ro "${_hs_dev}" "${_hs_mnt}" 2>/dev/null; }; then
        # Both KEYS/ layouts provision.sh accepts (provision.sh:235-238).
        for _hs_m in "${_hs_mnt}/provision.json" "${_hs_mnt}/keys/provision.json"; do
            [ -f "${_hs_m}" ] || continue
            [ -d "$(dirname "${_hs_m}")/desktop-governance" ] && _gov_keys=true
            # tostring, not `// false`: jq's // folds a literal false into null, so the
            # two spellings happen to agree HERE only because this case folds false and
            # null into the same branch anyway. Keeping them distinct at the source means
            # the "absent" and "explicitly off" cases stay separable if this ever needs to
            # tell them apart. Either way null means "not wanted", matching
            # provision.sh:605-606.
            case "$(jq -r '.headscale.enabled | tostring' "${_hs_m}" 2>/dev/null)" in
                true)       _hs_want=true;  _hs_src="KEYS manifest" ;;
                false|null) _hs_want=false; _hs_src="KEYS manifest" ;;
            esac
            # provision_selinux() folds an absent/null .selinux.mode to
            # permissive (specs/etc/keys-provision/provision.sh:2739) — mirror
            # that default so a manifest that never mentions SELinux still
            # yields the mode provisioning actually applied.
            _slx_mode_want="$(jq -r '.selinux.mode // "permissive"' "${_hs_m}" 2>/dev/null)"
            [ -n "${_slx_mode_want}" ] && [ "${_slx_mode_want}" != "null" ] && _slx_mode_src="KEYS manifest"
            # provision_tailscale(): `jqm '.tailscale.enabled // false'` != "true" => off.
            case "$(jq -r '.tailscale.enabled | tostring' "${_hs_m}" 2>/dev/null)" in
                true) _ts_want=true;  _ts_src="KEYS manifest" ;;
                *)    _ts_want=false; _ts_src="KEYS manifest" ;;
            esac
            _ts_routes="$(jq -r '.tailscale.up_args // ""' "${_hs_m}" 2>/dev/null | tr ' ' '\n' | sed -n 's/^--advertise-routes=//p' | head -1)"
            [[ "${_ts_routes}" =~ ^[0-9./,:a-fA-F]*$ ]] || _ts_routes=""
            _ts_akf="$(jq -r '.tailscale.authkey_file // "tailscale/authkey"' "${_hs_m}" 2>/dev/null)"
            case "${_ts_akf}" in /*|*..*) _ts_akf="" ;; esac
            if [ -n "${_ts_akf}" ] && [ -s "$(dirname "${_hs_m}")/${_ts_akf}" ]; then
                _ts_key=authkey
            elif [ "$(jq -r '(.headscale.preauthkeys // []) | length' "${_hs_m}" 2>/dev/null)" -gt 0 ] 2>/dev/null \
                 && [ "${_hs_want}" = true ]; then
                _ts_key=preauth
            fi
            break
        done
        umount "${_hs_mnt}" 2>/dev/null || true
    fi
    [ -n "${_hs_mnt}" ] && rmdir "${_hs_mnt}" 2>/dev/null
fi
if [ "${_hs_want}" = unknown ] && [ -f /var/log/keys-provision.log ]; then
    _hs_line="$(grep -aE 'headscale disabled in manifest|Installed headscale config from|headscale server_url set to|headscale: staged Layer-A BOOTSTRAP policy|headscale failed to start|Created headscale (user|preauth key)|Loaded headscale ACL policy from' \
                     /var/log/keys-provision.log 2>/dev/null | tail -1)"
    case "${_hs_line}" in
        "")                                 ;;
        *"headscale disabled in manifest"*) _hs_want=false; _hs_src="provision-log manifest decision" ;;
        *)                                  _hs_want=true;  _hs_src="provision-log manifest decision" ;;
    esac
fi
if [ "${_ts_want}" = unknown ] && [ -f /var/log/keys-provision.log ]; then
    case "$(grep -aE 'tailscale disabled in manifest|tailscale up (succeeded|failed)|Using locally-minted headscale preauth key' /var/log/keys-provision.log 2>/dev/null | tail -1)" in
        "")                                  ;;
        *"tailscale disabled in manifest"*)  _ts_want=false; _ts_src="provision-log manifest decision" ;;
        *)                                   _ts_want=true;  _ts_src="provision-log manifest decision" ;;
    esac
fi
if [ "${_hs_want}" = true ]; then
    check "headscale service started (asked for by ${_hs_src})"       '_rc_started headscale'
    check "headscale listening on :8080 (asked for by ${_hs_src})"    'ss -ltn 2>/dev/null | grep -q ":8080"'
elif [ "${_hs_want}" = false ]; then
    skip "headscale service — not wanted on this node (${_hs_src})"
    skip "headscale port :8080 — not wanted on this node (${_hs_src})"
else
    skip "headscale service — INTENT UNVERIFIED: no readable KEYS manifest and no manifest decision in the provision log. NOT evidence that headscale is healthy or unwanted."
    skip "headscale port :8080 — INTENT UNVERIFIED (see above)"
fi

echo "-- sudo / desktop governance --"
# WHERE tester's sudo comes from is a property of the IMAGE, decided in provision.sh
# by desktop_governance_governed(): desktop-governance templates baked at
# /etc/hugmesh/desktop-governance, OR shipped on the stick as desktop-governance/.
#   not governed (servers, standalone, unaffiliated desktops): provision_users()
#     puts tester in wheel, as it always did.
#   governed (a cloud/mesh laptop, desktop or chromebook): sudo comes ONLY from the
#     IdP's desktop-sudo claim, so provision_users() drops wheel and writes no
#     /etc/sudoers.d/10-tester, and provision_desktop_governance() strips one that
#     exists. The old unconditional "tester in wheel group" FAILED on every correct
#     governed image; nobody saw it because the harness could not sudo there at all
#     until its TEST-ONLY drop-in (2026-11-09 prover, x86 laptop-user).
# That drop-in (zz-hugmesh-test-harness, written by tests/qemu/docker-entrypoint.sh's
# run[] hook) is HOW this script runs as root on a governed guest. It is the
# harness's, not the image's, so nothing here grades it.
_gov_src=""
if [ -d "${DESKTOP_GOVERNANCE_DIR:-/etc/hugmesh/desktop-governance}" ]; then
    _gov_src="templates baked into the image"
elif ${_gov_keys}; then
    _gov_src="templates on the KEYS stick"
fi
if [ -n "${_gov_src}" ]; then
    check "tester NOT in wheel: governed image, sudo only via the desktop-sudo SSO claim (${_gov_src})" \
        'id tester && ! id -nG tester | grep -qw wheel'
    check "no static sudoers.d grant for tester on a governed image (${_gov_src})" \
        '[ ! -e "${SUDOERS_D:-/etc/sudoers.d}/10-tester" ]'
else
    check "tester in wheel group (image not desktop-governance-governed)" 'id -nG tester | grep -qw wheel'
fi

echo "-- network --"
# NetworkManager PROVIDES `net`. Left `inactive` (nm-online gave up inside
# INACTIVE_TIMEOUT and the dispatcher never flipped it), OpenRC defers EVERY
# `need net` service for the whole boot — containerd, kubelet, the host-firewall
# reconcile, hugmesh-tor-reconcile — while nmcli itself reports the link up. Seen
# on the 2026-11-04 QEMU rpi5 runs; the builders now give cluster nodes 60s.
if [ -e /etc/runlevels/default/NetworkManager ] || [ -L /etc/runlevels/default/NetworkManager ]; then
    _nm_st="$(rc-status -a 2>/dev/null | grep -E '^[[:space:]]*NetworkManager[[:space:]]' || true)"
    case "${_nm_st}" in
        *started*)  ok "NetworkManager service is started (provides net to every need-net service)" ;;
        *inactive*) bad "NetworkManager is INACTIVE although it is running — every need-net service (containerd, kubelet, host firewall, tor) was deferred this boot ($(nmcli -t -f STATE general 2>/dev/null | head -1))" ;;
        *)          bad "NetworkManager service is not started ('${_nm_st}')" ;;
    esac
else
    skip "NetworkManager — not in the default runlevel"
fi

echo "-- kubernetes stack --"
check "containerd present"                         'command -v containerd'
check "kubelet present"                            'command -v kubelet'
check "kubeadm present"                            'command -v kubeadm'
check "kubectl present"                            'command -v kubectl'
check "kubeadm-config staged"                      '[ -f /etc/kubernetes/kubeadm-config.yaml ]'
check "overlay filesystem available (built-in=y or loaded module)" \
    'grep -qw overlay /proc/filesystems || lsmod | grep -q overlay'
check "br_netfilter active"                        '[ -e /proc/sys/net/bridge/bridge-nf-call-iptables ]'
check "ip_forward enabled"                         '[ "$(cat /proc/sys/net/ipv4/ip_forward)" = "1" ]'

echo "-- tooling --"
check "jq present (JSON provisioning)"            'command -v jq'


echo "-- role topology --"
# WHAT THE 42 EXISTING ASSERTIONS COULD NOT SEE: WHICH ROLE THIS IMAGE ACTUALLY IS.
#
# Measured 2026-08-26 by reading the ext4 root of the three 2026-08-23 rpi5 images
# WITHOUT mounting them (debugfs -R "ls /etc/runlevels/default" "<img>?offset=$((1050624*512))",
# images under out/sessions/20260822-225110-80c83a):
#
#   backend  : sshd NetworkManager cronie haveged growroot keys-provision auditd
#              hugmesh-firewall-reconcile hugmesh-coturn-firewall hugmesh-go-live-reconcile
#              containerd kubelet hugmesh-update tailscaled local netmount
#   frontend : ** BYTE-FOR-BYTE THE SAME SET **
#   pki      : the same set + headscale
#
# and the ONLY file whose CONTENT differs between backend and frontend is
# /etc/hugmesh/role. Every assertion in this file above ran on a property all three
# images share, so a build that shipped the WRONG ROLE PAYLOAD — a frontend rootfs
# stamped 'backend', or a pki rootfs stamped 'frontend' — scored a clean 42/42 PASS.
#
# IS THAT A BUG IN THE IMAGES? NO — AND THIS SECTION DELIBERATELY DOES NOT INVENT
# DIFFERENCES THAT SHOULD NOT EXIST. build-rpi5-stage4.sh:3949-4046 builds DEFAULT_SVCS
# from exactly two branches: ROLE_CLIENT (desktop) vs cluster node, and
# `ROLE = pki|generic` for headscale. Nothing else reads ROLE: the cluster GitOps tree
# is `cp -r`'d wholesale at :3898 with ROLE appearing only in the info log. That is the
# architecture — every cluster-node image is an identical k8s node (containerd+kubelet)
# carrying an identical GitOps payload, and WHICH WORKLOAD LANDS WHERE IS KUBERNETES'
# DECISION, not the image's. backend and frontend are SUPPOSED to be identical here.
#
# So the invariant worth testing is NOT "backend runs X, frontend runs Y". It is:
#   THE ROLE MARKER AND THE SERVICE TOPOLOGY MUST AGREE.
# The marker is load-bearing (provision.sh:2323 keys the maintenance-wave update cadence
# off it; the cluster labels nodes from it), so an image whose marker contradicts its own
# payload is a real defect — and headscale is the one place where the payload can
# contradict the marker. Asserted BOTH WAYS below: required where the role says control
# server, FORBIDDEN where it does not (a worker silently running a headscale control
# server is the failure the build script's own :4044 belt-and-suspenders rm -f exists to
# prevent — Pi audit finding 2026-06-13).
#
# HONEST LIMIT, STATED HERE SO NOBODY MISREADS A GREEN RUN: a backend<->frontend marker
# swap is UNDETECTABLE from inside the guest, because the two rootfs images are
# identical apart from that one file. There is nothing to cross-check it against. This
# section catches every swap that IS a payload difference (pki<->backend, pki<->frontend,
# desktop<->anything) and the manifest-vs-marker contradiction below; it cannot catch
# backend<->frontend, and no in-guest assertion can.

_rl_has() {  # $1=root prefix  $2=service — linked into the default runlevel?
    # -e OR -L: a DANGLING symlink still counts as "linked" here (OpenRC will try to
    # start it and fail). Dangling entries are graded separately below — the build
    # script carried exactly such a dangling 'firewall' entry once
    # (build-rpi5-stage4.sh:3945-3947).
    [ -e "$1/etc/runlevels/default/$2" ] || [ -L "$1/etc/runlevels/default/$2" ]
}
_rl_dangling() {  # $1=root prefix  $2=service — a runlevel symlink with no target
    # PREFIX-AWARE, AND IT HAS TO BE. Both builders write ABSOLUTE runlevel symlinks —
    # build-rpi5-stage4.sh:4038 and build-x86-host-stage4.sh:4526 are both
    # `ln -sf "/etc/init.d/${svc}"` — and so does OpenRC's own rc-update. The naive
    # form (`[ -L link ] && [ ! -e link ]`) resolves such a target against the HOST's
    # /etc/init.d as soon as $1 is non-empty, so under any root prefix it called every
    # entry of a PERFECTLY CORRECT image dangling — and did it NONDETERMINISTICALLY,
    # since whichever service names the host happened to have installed silently
    # "resolved". Read the target and re-root an absolute one inside the prefix.
    local _l
    local _t
    _l="$1/etc/runlevels/default/$2"
    [ -L "${_l}" ] || return 1
    _t="$(readlink "${_l}" 2>/dev/null || true)"
    case "${_t}" in
        "")  return 0 ;;               # unreadable link — nothing can start it
        /*)  [ ! -e "$1${_t}" ] ;;     # absolute: resolve INSIDE the prefix
        *)   [ ! -e "${_l}" ] ;;       # relative: already resolves inside the tree
    esac
}

assert_role_topology() {  # $1 = root prefix ("" on the live guest; a fixture root in tests)
    # bash 5.3 localises every name BEFORE assigning, so `local a=$1 b=$a` dies under
    # set -u on this box (green on CI's 5.2). Declare separately. Always.
    local _R
    local _role
    local _class
    local _hs_expect
    local _req
    local _forbid
    local _svc
    _R="${1-}"

    _role="$(sed -n '1p' "${_R}/etc/hugmesh/role" 2>/dev/null | tr -d '[:space:]')"

    # The ROLE COMES FROM THE IMAGE, never from the environment. Reading it from an env
    # var the harness also sets would make this section grade the harness's own opinion
    # of what it built instead of what came back — which is precisely the vacuous pass
    # being fixed. assertions_test.sh mutation (c) pins this.
    # The marker is read as it was BAKED, then folded through the ONE role vocabulary
    # (scripts/_roles-lib.sh). Folding matters here more than anywhere else: an image
    # built before the vocabulary converged carries `be`, `fe`, `be+gpu` or `edge_ai`
    # in this file, and this case block used to accept only the five rpi5 spellings —
    # so on an x86 node it hit the `*)` arm, recorded a FAIL and RETURNED, skipping
    # every one of the ~20 service assertions below. The whole section was x86-hostile
    # by construction, and its hermetic test only ever built rpi5 fixtures, so CI
    # could not see it.
    if [ -n "${_role}" ]; then
        _role="$(hugmesh_role_canonicalize "${_role}" 2>/dev/null || printf '%s' "${_role}")"
    fi
    case "${_role}" in
        pki|generic|omnibus)                   _class=cluster; _hs_expect=required  ;;
        backend|frontend|backend-gpu|edge-ai)  _class=cluster; _hs_expect=forbidden ;;
        desktop|laptop|chromebook)             _class=client;  _hs_expect=forbidden ;;
        standalone-thin|standalone-thick|standalone-unaffiliated)
                                               _class=client;  _hs_expect=forbidden ;;
        "") bad "/etc/hugmesh/role is missing or empty — the image cannot say which role it is, so NO role assertion below can run"
            return ;;
        *)  bad "/etc/hugmesh/role holds '${_role}', which is not a canonical role in scripts/_roles-lib.sh (${HUGMESH_ROLES_CANONICAL})"
            return ;;
    esac
    ok "role marker names a known role ('${_role}' => ${_class} node)"

    # ── The baseline every node of this class MUST run ──────────────────────
    if [ "${_class}" = cluster ]; then
        _req="sshd NetworkManager cronie haveged growroot keys-provision auditd local hugmesh-update hugmesh-firewall-reconcile hugmesh-coturn-firewall hugmesh-go-live-reconcile containerd kubelet"
        # A cluster node is HEADLESS (build-rpi5-stage4.sh:1264-1271 leaves CLIENT_USE
        # empty and never adds the desktop trio). A seat/login/display stack scheduled
        # on a k8s node means a desktop payload landed on a server image.
        _forbid="dbus elogind display-manager"
    else
        _req="sshd NetworkManager cronie haveged growroot keys-provision auditd local hugmesh-update dbus elogind display-manager"
        # --role desktop never joins the cluster: build-rpi5-stage4.sh:3896 skips the
        # GitOps tree and :3956 keeps containerd/kubelet/the firewall reconcilers out of
        # DEFAULT_SVCS entirely. Any of these on a client is a mis-built image.
        _forbid="containerd kubelet hugmesh-firewall-reconcile hugmesh-coturn-firewall hugmesh-go-live-reconcile"
    fi

    for _svc in ${_req}; do
        if _rl_has "${_R}" "${_svc}"; then
            ok "role ${_role}: ${_svc} is in the default runlevel"
        else
            bad "role ${_role}: ${_svc} MISSING from the default runlevel (required for every ${_class} node)"
        fi
    done
    for _svc in ${_forbid}; do
        if _rl_has "${_R}" "${_svc}"; then
            bad "role ${_role}: ${_svc} is in the default runlevel but MUST NOT be on a ${_class} node"
        else
            ok "role ${_role}: ${_svc} correctly absent from the default runlevel"
        fi
    done

    # ── tailscaled: required unless the image was built with no mesh client ──
    # --standalone bakes a marker (build-rpi5-stage4.sh:3892). --skip-mesh and
    # --skip-tailscale do NOT: they are pre-existing, ROLE-INDEPENDENT build options
    # (build-rpi5-stage4.sh:1055-1056 parsing; :5264 calls --skip-mesh exactly that)
    # which legitimately produce an image with no tailscale client and NO standalone
    # marker. Keying only off --standalone graded `--role pki --skip-tailscale` — a
    # correct image — as a defect, i.e. it counted a build option this section does
    # not know about as evidence, the one thing the section's own rule forbids.
    #
    # The posture is resolved FROM THE ARTIFACT, never from an env var (mutation (c)).
    # The INIT SCRIPT proves nothing: build-rpi5-stage4.sh:3670-3673 copies
    # /etc/init.d/tailscaled unconditionally, --skip-tailscale included. The BINARY
    # does: both builders install /usr/sbin/tailscaled only on the non-skipped path
    # (build-rpi5-stage4.sh:4343, build-x86-host-stage4.sh:5349) and abort the build
    # outright if that fetch fails (build-rpi5-stage4.sh:4347), so a shipped image has
    # the binary iff a mesh client was asked for. Hence: no binary => no client was
    # ever meant to be here (SKIP, not evidence); binary present but unscheduled, or
    # scheduled with no binary, => a real defect.
    if [ -f "${_R}/etc/hugmesh/standalone" ]; then
        skip "role ${_role}: tailscaled — STANDALONE image (build-rpi5-stage4.sh:3892 marker), --standalone sets SKIP_TAILSCALE"
    elif _rl_has "${_R}" tailscaled; then
        if [ -e "${_R}/usr/sbin/tailscaled" ]; then
            ok "role ${_role}: tailscaled is in the default runlevel (and /usr/sbin/tailscaled is installed)"
        else
            bad "role ${_role}: tailscaled is in the default runlevel but /usr/sbin/tailscaled is NOT installed — an inert mesh client that fails to start every boot"
        fi
    elif [ ! -e "${_R}/usr/sbin/tailscaled" ]; then
        skip "role ${_role}: tailscaled — no /usr/sbin/tailscaled in this image, so no mesh client was built into it (--skip-mesh / --skip-tailscale); NOT evidence the mesh posture is right"
    elif [ "${_ts_want:-unknown}" = false ]; then
        # provision_tailscale() rc-update del's tailscaled when the manifest says
        # .tailscale.enabled != true — by design. The build-time link can no longer be
        # seen from here, so this is neither a pass nor a defect.
        skip "role ${_role}: tailscaled unlinked by keys-provision because the ${_ts_src:-KEYS manifest} set tailscale.enabled=false (provision_tailscale, by design); NOT evidence the image wired it"
    else
        bad "role ${_role}: /usr/sbin/tailscaled is installed but tailscaled is MISSING from the default runlevel — a mesh client that never starts"
    fi

    # ── THE ROLE-DISCRIMINATING ASSERTION ───────────────────────────────────
    # headscale is the ONE service whose scheduling is keyed off ROLE
    # (build-rpi5-stage4.sh:3981 links it for pki|generic; :4044 rm -f's it for every
    # other role). Both halves asserted: a missing control server on pki, and a rogue
    # control server on a worker, are both graded FAIL.
    if [ "${_hs_expect}" = required ]; then
        if _rl_has "${_R}" headscale; then
            ok "role ${_role}: headscale IS in the default runlevel (this role is the control server)"
        else
            bad "role ${_role}: headscale MISSING from the default runlevel — a pki/generic node that never starts the control server"
        fi
    else
        if _rl_has "${_R}" headscale; then
            bad "role ${_role}: headscale IS in the default runlevel but this role MUST NOT run a control server — either the wrong role payload shipped, or build-rpi5-stage4.sh:4044's rm -f did not fire on a --resume sysroot"
        else
            ok "role ${_role}: headscale correctly absent from the default runlevel (worker role)"
        fi
    fi

    # ── MARKER vs MANIFEST: two independent statements of the same intent ────
    # _hs_want was resolved far above from the KEYS manifest (the harness's request);
    # _hs_expect is resolved here from the image's own baked marker (what came back).
    # They are produced by different halves of the pipeline, so a disagreement is the
    # cleanest evidence available in-guest that the build shipped a role payload other
    # than the one that was asked for. Only graded when the manifest actually stated an
    # intent — "unknown" is not evidence in either direction (same rule as above).
    if [ "${_hs_want}" = unknown ]; then
        skip "role/manifest cross-check — the manifest stated no headscale intent (${_hs_src:-no source}); NOT evidence the role payload is correct"
    elif { [ "${_hs_want}" = true ] && [ "${_hs_expect}" = required ]; } || \
         { [ "${_hs_want}" = false ] && [ "${_hs_expect}" = forbidden ]; }; then
        ok "role/manifest cross-check: marker says '${_role}' (headscale ${_hs_expect}) and the ${_hs_src} asked headscale=${_hs_want} — they agree"
    else
        bad "role/manifest cross-check: the ${_hs_src} asked headscale=${_hs_want} but this image's marker says '${_role}' (headscale ${_hs_expect}) — the image does not match the role that was requested"
    fi

    # ── The agents that ship in EVERY image and are scheduled in NONE ────────
    # Measured 2026-08-26: all three images carry these seven init scripts and link none
    # of them at build time. That is DELIBERATE, not an oversight, and they split into
    # two kinds — so this asserts PRESENCE (the plumbing must be baked or runtime
    # activation is impossible) and deliberately does NOT assert runlevel membership
    # either way, because provisioning legitimately adds several of them at first boot:
    #
    #   RUNTIME-ACTIVATED by keys-provision when the manifest asks —
    #     hugmesh-device-registry-sync (provision.sh:1116), hugmesh-policy-sync (:1242),
    #     hugmesh-node-storage-reconcile (:1789), hugmesh-domain-reconcile (:2021).
    #   BUILD-TIME OPTIONAL, linked only when the slug is selected —
    #     hugmesh-vpn-reconcile (egress-vpn), hugmesh-tor-reconcile (tor; linked
    #     TOGETHER with the distro `tor` service — decision 70 = B on #347 — and graded
    #     as a unit by assert_tor_node_contract below).
    #   NEVER LINKED DIRECTLY, EVER — hugmesh-egress-vpn: its reconcile agent owns its
    #     lifecycle and rc-update adds it only once a verified assignment lands
    #     (specs/usr/sbin/hugmesh-vpn-reconcile:202). Linking it directly would bring a
    #     tunnel up on a selected-but-unassigned node. That one IS asserted, below.
    for _svc in hugmesh-device-registry-sync hugmesh-policy-sync hugmesh-node-storage-reconcile \
                hugmesh-domain-reconcile hugmesh-vpn-reconcile hugmesh-tor-reconcile hugmesh-egress-vpn; do
        if [ -f "${_R}/etc/init.d/${_svc}" ]; then
            ok "role ${_role}: ${_svc} init script is baked (activation plumbing present)"
        else
            bad "role ${_role}: ${_svc} init script NOT baked — this agent can never be activated on this node"
        fi
    done

    # hugmesh-egress-vpn must never be scheduled without the agent that owns it.
    if _rl_has "${_R}" hugmesh-egress-vpn && ! _rl_has "${_R}" hugmesh-vpn-reconcile; then
        bad "role ${_role}: hugmesh-egress-vpn is scheduled with NO hugmesh-vpn-reconcile owning it — an egress tunnel that no signed assignment can revoke"
    else
        ok "role ${_role}: no unowned hugmesh-egress-vpn in the default runlevel"
    fi

    # HALF-ACTIVATION. provision.sh enables the boot oneshot and installs the 60s/24h
    # convergence cron in two SEPARATE ifs (e.g. :1115 and :1122) — if the staged cron
    # is missing the service still gets rc-update'd and the node silently runs the sync
    # ONCE at boot with no convergence floor. Scheduled therefore implies cron-installed.
    for _svc in hugmesh-device-registry-sync hugmesh-policy-sync hugmesh-node-storage-reconcile \
                hugmesh-domain-reconcile hugmesh-vpn-reconcile hugmesh-tor-reconcile; do
        _rl_has "${_R}" "${_svc}" || continue
        if [ -f "${_R}/etc/cron.d/${_svc}" ]; then
            ok "role ${_role}: ${_svc} is scheduled AND its convergence cron is installed"
        else
            bad "role ${_role}: ${_svc} is scheduled but /etc/cron.d/${_svc} is absent — boot-once with no convergence floor"
        fi
    done

    # No entry in the default runlevel may dangle. OpenRC reports a start failure for a
    # symlink whose /etc/init.d target does not exist, and nothing else in this file
    # would notice.
    local _dangle
    _dangle=""
    for _svc in $(ls -1 "${_R}/etc/runlevels/default" 2>/dev/null); do
        _rl_dangling "${_R}" "${_svc}" && _dangle="${_dangle} ${_svc}"
    done
    if [ -z "${_dangle}" ]; then
        ok "role ${_role}: no dangling symlinks in the default runlevel"
    else
        bad "role ${_role}: dangling default-runlevel symlink(s) with no /etc/init.d target:${_dangle}"
    fi
}

assert_role_topology ""

echo "-- mesh client (tailscale) --"
# The emulated mesh has to FORM, not merely have tailscaled scheduled: a control node
# self-joins its own headscale with the preauth key keys-provision minted, and a
# fleet worker joins the control node's tailnet with the key on its stick and must
# reach a peer over it. Graded against what the manifest asked (_ts_want/_ts_key).
# A function with a root prefix (only the binary probe uses it) so
# tests/qemu/mesh_client_test.sh drives it against fixtures with tailscale,
# rc-service and sleep stubbed on PATH, the assert_tor_node_contract pattern.
assert_mesh_client() {  # $1 = root prefix ("" on the live guest)
    local _R _ts_state _ts_i _ts_ip _ts_peer _ts_pip _ts_others _ts_online _ts_hs_online _ts_r _ts_by
    _R="${1-}"
    if [ ! -x "${_R}/usr/sbin/tailscaled" ]; then
        skip "mesh client — no /usr/sbin/tailscaled in this image (no mesh client was built in)"
    elif [ "${_ts_want}" != true ]; then
        skip "mesh client — not asked for (tailscale.enabled=${_ts_want}, ${_ts_src:-no source})"
    else
        if _rc_started tailscaled; then
            ok "tailscaled service started (asked for by ${_ts_src})"
        else
            bad "tailscaled service NOT started although ${_ts_src} asked for the mesh client"
        fi
        if [ "${_ts_key}" = none ]; then
            skip "mesh join — the KEYS stick carries no auth key and declares no preauth key, so tailscaled runs with nothing to join (a worker emulated without its control node)"
        else
            _ts_state=""
            for _ts_i in 1 2 3 4 5 6 7 8 9 10 11 12; do
                _ts_state="$(tailscale status --json 2>/dev/null | jq -r '.BackendState // ""' 2>/dev/null)"
                [ "${_ts_state}" = Running ] && break
                sleep 5
            done
            if [ "${_ts_state}" = Running ]; then
                ok "mesh join — tailscale is Running on the tailnet (${_ts_key} key)"
            else
                bad "mesh join — tailscale BackendState is '${_ts_state:-none}', not Running, with a ${_ts_key} key on the stick (see /var/log/keys-provision.log: 'tailscale up')"
            fi
            _ts_ip="$(tailscale ip -4 2>/dev/null | head -1)"
            if [[ "${_ts_ip}" =~ ^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.[0-9]+\.[0-9]+$ ]]; then
                ok "mesh join — this node holds tailnet address ${_ts_ip}"
            else
                bad "mesh join — no tailnet (100.64.0.0/10) address ('${_ts_ip}')"
            fi
            # The node's own map session. Running + a 100.x address both survive a dead
            # session: proof B's control node (2026-11-04) read Running and 100.64.0.1 for
            # six minutes while its tailscaled logged 35x "PollNetMap ... context deadline
            # exceeded" after keys-provision restarted headscale, headscale listed it with
            # online=null, and its worker's netmap stayed empty. Self.Online is the control
            # server's view of this node's live map poll; a control node is also asked its
            # own headscale. Bounded: keys-provision already waited for the regain.
            _ts_online=""
            for _ts_i in 1 2 3 4 5 6 7 8 9 10 11 12; do
                _ts_online="$(tailscale status --json 2>/dev/null | jq -r '.Self.Online // false' 2>/dev/null)"
                [ "${_ts_online}" = true ] && break
                sleep 5
            done
            if [ "${_ts_online}" = true ]; then
                ok "mesh session — this node's map session is live on its control server (Self.Online)"
            else
                bad "mesh session — Self.Online is '${_ts_online:-none}' after 60s: the node holds a tailnet address but no live map session, so no peer sees it (a control node's own client stranded by a headscale restart: see /var/log/keys-provision.log 'mesh client' and /var/log/tailscaled.log 'PollNetMap')"
            fi
            if [ "${_ts_key}" = preauth ]; then
                _ts_hs_online="$(headscale nodes list -o json 2>/dev/null \
                    | jq -r --arg h "$(hostname | tr 'A-Z' 'a-z')" '[.[] | select(((.name // "") | ascii_downcase) == $h or ((.given_name // "") | ascii_downcase) == $h) | (.online // false)] | if length == 0 then "unregistered" else (.[0] | tostring) end' 2>/dev/null)"
                if [ "${_ts_hs_online}" = true ]; then
                    ok "mesh session — this control node's own headscale lists it online"
                else
                    bad "mesh session — this control node's own headscale lists it online=${_ts_hs_online:-unknown}, not true (its own mesh client is not polling the server it runs)"
                fi
            fi
            _ts_peer="$(tailscale status --json 2>/dev/null \
                | jq -r '[(.Peer // {})[] | select((.TailscaleIPs // []) | length > 0)] | .[0] | if . == null then "" else "\(.HostName) \(.TailscaleIPs[0])" end' 2>/dev/null)"
            # A CONTROL node is graded against its own registry: what headscale has
            # registered besides this node is what must be in its netmap. Its assertions
            # run as soon as its sshd answers, minutes before a fleet's workers boot and
            # join, so it waits — bounded by HUGMESH_ASSERT_PEER_WAIT seconds, 0 unless
            # the runner streams a budget ahead of this script for a rendezvous fleet —
            # for a peer to appear; a registered node that never reaches the netmap is a
            # FAIL (2026-11-04: it SKIPped "none yet" for ever, even re-run after the
            # worker had joined). No registration at all stays a SKIP, never a pass.
            _ts_others=""
            if [ "${_ts_key}" = preauth ] && [ -z "${_ts_peer}" ]; then
                _ts_i=0
                while :; do
                    _ts_others="$(headscale nodes list -o json 2>/dev/null \
                        | jq -r --arg h "$(hostname | tr 'A-Z' 'a-z')" '[.[] | select(((.name // "") | ascii_downcase) != $h and ((.given_name // "") | ascii_downcase) != $h) | (.given_name // .name // "?")] | join(",")' 2>/dev/null)"
                    _ts_peer="$(tailscale status --json 2>/dev/null \
                        | jq -r '[(.Peer // {})[] | select((.TailscaleIPs // []) | length > 0)] | .[0] | if . == null then "" else "\(.HostName) \(.TailscaleIPs[0])" end' 2>/dev/null)"
                    [ -n "${_ts_peer}" ] && break
                    [ "${_ts_i}" -ge "${HUGMESH_ASSERT_PEER_WAIT:-0}" ] 2>/dev/null && break
                    sleep 10
                    _ts_i=$((_ts_i + 10))
                done
            fi
            if [ -z "${_ts_peer}" ]; then
                if [ "${_ts_key}" = authkey ]; then
                    bad "mesh peers — joined with a fleet key but sees NO peer: the control node it joined is not in its netmap"
                elif [ -n "${_ts_others}" ]; then
                    bad "mesh peers — ${_ts_others} registered on this control node's headscale but none is in its netmap after ${_ts_i}s (routes not approved, tags not valid, or this node's own control session is dead: see 'headscale routes list', 'headscale nodes list -t', 'tailscale status')"
                else
                    skip "mesh peers — no fleet node has registered on this control node's headscale within ${_ts_i}s (a control node asserts before its fleet's workers join; re-run once they have, or stream HUGMESH_ASSERT_PEER_WAIT)"
                fi
            else
                _ts_pip="${_ts_peer##* }"
                # tailscale ping is a DISCO ping: it proves the peer is in the netmap and the
                # path is live, not that the packet filter passes traffic to it.
                if tailscale ping -c 10 --timeout 5s "${_ts_pip}" 2>&1 | grep 'pong from' >/dev/null; then
                    ok "mesh peers — reaches ${_ts_peer% *} (${_ts_pip}) over the mesh client (tailscale ping: pong)"
                else
                    bad "mesh peers — ${_ts_peer% *} (${_ts_pip}) is in the netmap but does not answer tailscale ping"
                fi
                # Recorded, not graded: the product ACL (bootstrap and rendered alike) grants
                # tag:hugmesh only dst 10.244.0.0/16:* and 10.96.0.0/12:*, never a node's own
                # 100.64 address, so an ICMP ping through the filter is expected to time out.
                if tailscale ping --icmp -c 3 --timeout 5s "${_ts_pip}" 2>&1 | grep 'pong from' >/dev/null; then
                    echo "  INFO  mesh peers — ICMP through the packet filter to ${_ts_pip}: pong (the ACL admits node-to-node traffic)"
                else
                    echo "  INFO  mesh peers — ICMP through the packet filter to ${_ts_pip}: no pong (expected: the product ACL grants only the pod/service CIDRs)"
                fi
            fi
            # What the product policy DOES grant: tag:hugmesh -> the pod/service CIDRs. A
            # fleet node is in another's netmap only through an enabled, primary route of
            # those (headscale 0.23 CanAccess), so every route this node advertises must be
            # a primary route of some node in its netmap — this one or a peer (headscale
            # moves the primary to a peer when the first advertiser goes offline).
            if [ -n "${_ts_routes:-}" ]; then
                for _ts_r in ${_ts_routes//,/ }; do
                    _ts_by="$(tailscale status --json 2>/dev/null \
                        | jq -r --arg r "${_ts_r}" '[(.Self // {}), ((.Peer // {})[])] | map(select(any((.PrimaryRoutes // [])[]; . == $r)) | (.HostName // "?")) | join(",")' 2>/dev/null)"
                    if [ -n "${_ts_by}" ]; then
                        ok "mesh routes — ${_ts_r} is served on the tailnet by ${_ts_by} (primary route: the ACL's only grant, and what puts fleet nodes in each other's netmap)"
                    else
                        bad "mesh routes — no node in this netmap serves ${_ts_r} as a primary route (not approved, or its only advertiser is offline: see 'headscale routes list' on the control node)"
                    fi
                done
            fi
        fi
    fi
}
assert_mesh_client ""

# ── TOR NODE CONTRACT (hugmesh-generator#583, decision 70 = B on #347) ──────────
# One tor selection on a cluster-node role produces FOUR artefacts together, from one
# builder predicate (_tor_node_selected in build-{x86-host,rpi5}-stage4.sh):
#   package   /usr/bin/tor (net-vpn/tor)          tor-linked       default runlevel `tor`
#   cron      /etc/cron.d/hugmesh-tor-reconcile    reconcile-linked default runlevel
#                                                                  `hugmesh-tor-reconcile`
# The guest carries no record of whether tor was ASKED for (the QEMU lane passes no
# tor selection today), so this grades CONSISTENCY, never intent: all four or none on a
# cluster node, and NONE of the four — not even the package — on a CLIENT image (the
# builders drop a client tor selection). A half-applied selection — the daemon linked
# with no reconcile to write its torrc, or the reconcile linked with no daemon to converge —
# is the defect. On a LIVE guest ($2 = live) a selected node must also be running
# EXACTLY ONE tor (two owners, one daemon: the reconcile must never start a second),
# carry the managed `HiddenServicePort 443` torrc, and have exported a v3 hostname.
# Process census reads ${_R}/proc/*/comm (the guest's /proc when _R is empty) and the
# service state asks rc-service, so tests/scripts/test-tor-node-contract.sh drives this
# whole function against fixture trees with a stubbed rc-service.
assert_tor_node_contract() {  # $1 = root prefix ("" on the live guest); $2 = "live" -> grade the running daemon
    local _R
    local _live
    local _role
    local _class
    local _have
    local _art
    local _n
    local _p
    local _h
    local _l
    _R="${1-}"
    _live="${2-}"
    _role="$(sed -n '1p' "${_R}/etc/hugmesh/role" 2>/dev/null | tr -d '[:space:]')"
    if [ -n "${_role}" ]; then
        _role="$(hugmesh_role_canonicalize "${_role}" 2>/dev/null || printf '%s' "${_role}")"
    fi
    case "${_role}" in
        pki|generic|omnibus|backend|frontend|backend-gpu|edge-ai) _class=cluster ;;
        desktop|laptop|chromebook|standalone-thin|standalone-thick|standalone-unaffiliated) _class=client ;;
        *) skip "tor node contract — role marker '${_role:-<none>}' unusable (graded by the role topology section); NOT evidence either way"
           return ;;
    esac

    _have=""
    [ -e "${_R}/usr/bin/tor" ] && _have="${_have} package"
    _rl_has "${_R}" tor && _have="${_have} tor-linked"
    _rl_has "${_R}" hugmesh-tor-reconcile && _have="${_have} reconcile-linked"
    [ -f "${_R}/etc/cron.d/hugmesh-tor-reconcile" ] && _have="${_have} cron"

    if [ "${_class}" = client ]; then
        # ALL FOUR artefacts, the package included: #583 item 6 was net-vpn/tor emerged
        # on a desktop with nothing linked, so a package-only regression must fail too.
        if [ -n "${_have}" ]; then
            bad "role ${_role}: tor node artefacts on a CLIENT image (found:${_have}) — the builders drop a client tor selection; the onion is a cluster-node service"
        else
            ok "role ${_role}: no tor node artefact (package, runlevel link or cron) on this client image"
        fi
        return
    fi

    if [ -z "${_have}" ]; then
        ok "role ${_role}: tor not selected — no net-vpn/tor, no tor or hugmesh-tor-reconcile link, no reconcile cron (the whole contract is absent together)"
        return
    fi
    for _art in package tor-linked reconcile-linked cron; do
        case " ${_have} " in
            *" ${_art} "*) ok "role ${_role}: tor selected — ${_art} present" ;;
            *) bad "role ${_role}: tor selected (found:${_have}) but ${_art} is MISSING — a half-applied tor selection" ;;
        esac
    done
    if [ -x "${_R}/usr/sbin/hugmesh-tor-reconcile" ] && [ -f "${_R}/etc/init.d/tor" ]; then
        ok "role ${_role}: tor selected — /etc/init.d/tor and an executable /usr/sbin/hugmesh-tor-reconcile are baked"
    else
        bad "role ${_role}: tor selected but /etc/init.d/tor or an executable /usr/sbin/hugmesh-tor-reconcile is missing — the linked services cannot start"
    fi
    # The cron's */5 entry runs the ingress half (hugmesh-generator#614): without it the
    # onion reaches the edge and gets ingress-nginx's 404, never the gateway.
    if [ -x "${_R}/usr/sbin/hugmesh-tor-ingress-admit" ]; then
        ok "role ${_role}: tor selected — an executable /usr/sbin/hugmesh-tor-ingress-admit is baked (the cron admits the onion at the ingress edge)"
    else
        bad "role ${_role}: tor selected but no executable /usr/sbin/hugmesh-tor-ingress-admit — the cron cannot admit the onion as an Ingress host (the edge answers 404)"
    fi
    # The cron's every-minute entry runs the signed-export sync (hugmesh-generator#629,
    # #752): without it nothing applies admin-bff's export or reports the onions back.
    if [ -x "${_R}/usr/sbin/hugmesh-tor-export-sync" ]; then
        ok "role ${_role}: tor selected — an executable /usr/sbin/hugmesh-tor-export-sync is baked (the cron applies the signed export and reports the onions)"
    else
        bad "role ${_role}: tor selected but no executable /usr/sbin/hugmesh-tor-export-sync — the cron cannot apply admin-bff's signed export or report this node's onions"
    fi

    if [ "${_live}" != live ]; then
        skip "role ${_role}: tor runtime (service state, daemon count, torrc, exported hostname) — not a live guest"
        return
    fi
    if rc-service tor status >/dev/null 2>&1; then
        ok "role ${_role}: the tor service is started"
    else
        bad "role ${_role}: the tor service is NOT started on a tor-selected node"
    fi
    _n=0
    for _p in "${_R}"/proc/[0-9]*/comm; do
        [ -r "${_p}" ] || continue
        [ "$(cat "${_p}" 2>/dev/null)" = tor ] && _n=$((_n + 1))
    done
    if [ "${_n}" -eq 1 ]; then
        ok "role ${_role}: exactly one tor daemon is running"
    elif [ "${_n}" -eq 0 ]; then
        bad "role ${_role}: no tor daemon is running on a tor-selected node"
    else
        bad "role ${_role}: ${_n} tor daemons are running — two owners started two daemons (the reconcile must reload a running tor, never start another)"
    fi
    _p=""
    while IFS= read -r _l || [ -n "${_l}" ]; do
        [[ "${_l}" =~ ^HiddenServicePort\ 443\ [^[:space:]]+:[0-9]+$ ]] && { _p=yes; break; }
    done 2>/dev/null < "${_R}/etc/tor/torrc"
    if [ -n "${_p}" ]; then
        ok "role ${_role}: the managed torrc publishes HiddenServicePort 443"
    else
        bad "role ${_role}: /etc/tor/torrc has no managed 'HiddenServicePort 443 host:port' line — the reconcile never wrote it"
    fi
    # Bounded wait, 30 x 2 s. These assertions start the moment sshd answers, which on a
    # cold boot can be before tor has started; the product's boot oneshot leaves an
    # export waiter behind (hugmesh-tor-reconcile --export-wait) that writes the hostname
    # within seconds of tor minting it, so 60 s is generous for that path and still
    # SHORTER than the old first export (the @reboot cron after `sleep 90`, which is what
    # graded both rpi5 nodes "nothing was minted or exported" on 2026-11-04): a product
    # regression back to the cron-only export stays red here.
    _h=""
    for _n in $(seq 1 30); do
        _h="$(tr -d '[:space:]' < "${_R}/var/lib/hugmesh/tor/hostname" 2>/dev/null)"
        [[ "${_h}" =~ ^[a-z2-7]{56}\.onion$ ]] && break
        sleep 2
    done
    if [[ "${_h}" =~ ^[a-z2-7]{56}\.onion$ ]]; then
        ok "role ${_role}: a v3 onion hostname is exported (${_h})"
    else
        bad "role ${_role}: /var/lib/hugmesh/tor/hostname holds no v3 onion ('${_h}') after a 60s wait — nothing was minted or exported (the boot oneshot's export waiter should have written it within seconds of tor starting; see /var/log/hugmesh-tor-reconcile.log)"
    fi
    # #614: the onion must be an Ingress host, or the edge answers 404. Only a
    # control-plane node (admin.conf) can admit it; the agent's own `status` asks the
    # live Application.
    if [ ! -r "${_R}/etc/kubernetes/admin.conf" ]; then
        skip "role ${_role}: onion Ingress admission — no /etc/kubernetes/admin.conf here (a worker cannot admit its onion; see hugmesh-generator#614)"
        return
    fi
    _l="$(HUGMESH_TOR_ROOT="${_R}" "${_R}/usr/sbin/hugmesh-tor-ingress-admit" status 2>/dev/null)"
    case "${_l}" in
        *" NOT admitted"*) bad "role ${_role}: an exported onion is NOT an fe-gateway Ingress host — https://<onion>/ answers ingress-nginx's 404 (${_l//$'\n'/; })" ;;
        *" admitted"*)     ok "role ${_role}: every exported onion is an fe-gateway Ingress host (${_l//$'\n'/; })" ;;
        *) skip "role ${_role}: onion Ingress admission unknown — the fe-gateway Application is not readable from this node ('${_l}')" ;;
    esac
}

assert_tor_node_contract "" live
echo "-- kernel hardening --"
# THE LSM STACK THE IMAGE ASKED FOR MUST BE THE ONE THE KERNEL IS RUNNING.
#
# The kernel does not diagnose an lsm= name it cannot resolve. It initializes a
# SHORTER stack and boots on, silently. That is how two LSMs rode the whole fleet
# as decoration: the 2026-08-14 x86 and Pi images both booted
#   Command line: ... lsm=lockdown,yama,selinux,bpf lockdown=integrity ...
#   LSM: initializing lsm=lockdown,capability,selinux
# (out/qemu-runs/runs/newbuild2_x86-pki/launch/console.log:11,:181 and
#  out/qemu-runs/runs/rpi5_pki/launch/console.log:79) because CONFIG_SECURITY_YAMA
# and CONFIG_BPF_LSM were never compiled in. The old lockdown check could not see
# it — and could not see much else either: it was an OR whose right arm passed on
# the mere presence of the word "lockdown" in /proc/cmdline, i.e. on the image's
# own claim about itself. Ask the kernel instead. /sys/kernel/security/lsm is its
# answer, and every name the cmdline requested has to appear in it.
_lsm_req="$(tr ' ' '\n' < /proc/cmdline 2>/dev/null | sed -n 's/^lsm=//p' | tr ',' ' ')"
_lsm_live="$(cat /sys/kernel/security/lsm 2>/dev/null || true)"
_lsm_missing=""
for _l in ${_lsm_req}; do
    case ",${_lsm_live}," in *",${_l},"*) ;; *) _lsm_missing="${_lsm_missing} ${_l}" ;; esac
done
check "every LSM the cmdline requests is initialized (asked:${_lsm_req:-<none>} live:${_lsm_live:-<none>})" \
    '[ -n "${_lsm_req}" ] && [ -n "${_lsm_live}" ] && [ -z "${_lsm_missing}" ]'
# Lockdown (integrity or higher) prevents /dev/mem writes, unsigned module loading,
# kprobe redirection. Every board image now requests it (x86, rpi5 and the 8 ARM
# boards all carry lockdown=integrity and build CONFIG_SECURITY_LOCKDOWN_LSM; the
# fleet property is pinned by tests/scripts/test-lsm-posture-honesty.sh). The branch
# stays conditional on the cmdline so a harness that boots a kernel WITHOUT the token
# cannot be graded against a literal it made up. Assert it where the image ASKS for
# it, from the kernel's report — never from the cmdline word, which is the claim
# under test.
_lockdown_req="$(tr ' ' '\n' < /proc/cmdline 2>/dev/null | sed -n 's/^lockdown=//p')"
if [ -n "${_lockdown_req}" ]; then
    # securityfs marks the active level in brackets ("none [integrity] confidentiality");
    # tolerate a leading-token spelling too, and fall back to the kernel's own
    # initialized-LSM list, which is still real evidence rather than self-report.
    check "kernel lockdown active (requested ${_lockdown_req})" \
        '[ -f /sys/kernel/security/lockdown ] && grep -qE "(^|\[)(integrity|confidentiality)" /sys/kernel/security/lockdown 2>/dev/null || \
         grep -qw lockdown /sys/kernel/security/lsm 2>/dev/null'
else
    # skip(), not ok(): a check that does not apply to this node is not evidence that the
    # node is healthy. Counting it as a PASS inflated every ARM-board row.
    skip "kernel lockdown — this boot requested none (every shipped board image asks for lockdown=integrity; the fleet lint fails the build if one stops)"
fi
# ── PRECONDITION FOR EVERY SELINUX ASSERTION BELOW ─────────────────────────
# AN UNLABELLED ROOTFS PASSES ALL ~10 SELINUX CHECKS BELOW. That is not a
# hypothetical: tests/qemu/run-qemu-test.sh used to build the stage4 rootfs with
#
#     tar --xattrs-include='*.*' -xpf "${STAGE4}" 2>/dev/null || tar -xpf "${STAGE4}"
#
# — stderr discarded, fallback unannounced — so any failure of the
# xattr-preserving extraction silently produced a rootfs with NO
# security.selinux on anything. Nothing below can see that. `getenforce` still
# says Permissive, `semodule -l` still lists every module in the manifest, the
# mode still matches the manifest, no load-failed marker is standing: a full
# sweep of green on a filesystem where SELinux is grading nothing at all. Those
# PASSes are not evidence; they are the shape evidence would have.
#
# So establish the precondition FIRST, and let it be the thing that fails.
# Note this asserts the POSTCONDITION, not the tar. It does NOT depend on KEYS:
# since #503 the labels are BUILD ARTIFACTS (slx_label_tree in
# scripts/_selinux-policy-lib.sh, gated at every pack hop), so an image booted with
# no KEYS media at all must already pass here. provision_selinux()'s first-boot
# relabel only runs when KEYS media is found, and a pass that needed it would be
# hiding a build that shipped unlabelled.
#
# Reader ladder, strongest first — all three read the same on-disk xattr:
#   1. getfattr (sys-apps/attr), which names the attribute explicitly;
#   2. secon (sys-apps/policycoreutils, in every specs-*/packages.list, while
#      sys-apps/attr is in NONE of them — so on a real image this is usually the
#      only rung that exists besides ls -Z);
#   3. ls -Zd (coreutils built with SELinux support).
# EACH RUNG FALLS THROUGH ON AN EMPTY ANSWER, NOT MERELY ON A MISSING TOOL. The
# first cut of this function returned unconditionally from whichever rung's
# binary happened to be installed, so a getfattr that EXISTS but cannot answer
# (EOPNOTSUPP, attr built without the security namespace, a bind-mounted path)
# produced an empty context and FAILed the assertion below on a rootfs that
# secon would have reported as perfectly labelled. Presence is not an answer.
# If none of the three can answer, this FAILS rather than skipping: on an image
# that ships getenforce and semodule — which the checks below all assume —
# being unable to read a single file's label is itself a broken SELinux
# userland, and a skip here would hand the vacuity straight back.
_slx_secon_label() { # _slx_secon_label PATH -> context via secon, or empty
    # secon takes the file as the ARGUMENT OF --file ("secon --file FILE"), so
    # the earlier "secon --file --rawcontext -- FILE" spelling made secon read a
    # file literally named --rawcontext; and the raw flag is -R/--raw, not
    # --rawcontext. Both spellings have moved across policycoreutils releases,
    # so try the raw form, then the plain one: a rejected option just exits
    # nonzero and the caller falls through to the next rung.
    local s=""
    s="$(secon --raw --file "$1" 2>/dev/null || true)"
    [ -n "${s}" ] || s="$(secon --file "$1" 2>/dev/null || true)"
    [ -n "${s}" ] || return 0
    # secon's default output is one "key: value" line per component, NOT a bare
    # context, so a naive *:*:*: match on the whole blob would "succeed" on
    # "user: ...\nrole: ..." — four colons, no context. Test the FIRST line, and
    # only accept it as a context if it holds no whitespace.
    local first="${s%%$'\n'*}"
    case "${first}" in
        *[[:space:]]*) : ;;
        *:*:*:*) printf '%s' "${first}"; return 0 ;;
    esac
    # Otherwise reassemble user:role:type:range from the labelled lines.
    printf '%s\n' "${s}" | awk '
        /^[[:space:]]*user:/  { u = $2 }
        /^[[:space:]]*role:/  { r = $2 }
        /^[[:space:]]*type:/  { t = $2 }
        /^[[:space:]]*(range|level|sensitivity):/ { if (l == "") l = $2 }
        END { if (u != "" && r != "" && t != "") printf "%s:%s:%s:%s", u, r, t, (l == "" ? "s0" : l) }'
}
_slx_label_of() {   # _slx_label_of PATH -> the file's SELinux context, or empty
    local v=""
    if command -v getfattr >/dev/null 2>&1; then
        v="$(getfattr --absolute-names --only-values -n security.selinux -- "$1" 2>/dev/null | tr -d '\000')"
        [ -n "${v}" ] && { printf '%s' "${v}"; return 0; }
    fi
    if command -v secon >/dev/null 2>&1; then
        v="$(_slx_secon_label "$1")"
        [ -n "${v}" ] && { printf '%s' "${v}"; return 0; }
    fi
    if command -v ls >/dev/null 2>&1; then
        v="$(ls -Zd -- "$1" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if ($i ~ /^[^ :]+:[^ :]+:[^ :]+:/) {print $i; exit}}')"
        [ -n "${v}" ] && { printf '%s' "${v}"; return 0; }
    fi
    return 0
}
# Probe files that come out of the stage4 tarball itself. NOT /etc/fstab and NOT
# /etc/inittab: run-qemu-test.sh writes both of those on the host after the
# untar, so their labels say nothing about whether the tarball's survived.
_slx_xattr_probe="${SELINUX_XATTR_PROBE:-/sbin/init /bin/bash /bin/sh /etc/passwd}"
_slx_probe_file=""
for _slx_f in ${_slx_xattr_probe}; do
    [ -e "${_slx_f}" ] && { _slx_probe_file="${_slx_f}"; break; }
done
_slx_probe_label=""
[ -n "${_slx_probe_file}" ] && _slx_probe_label="$(_slx_label_of "${_slx_probe_file}")"
# unlabeled_t is what an unlabelled file reports on a node whose policy IS
# loaded, so an empty answer and unlabeled_t are the same verdict here. '?' is
# what ls -Z prints when it cannot get a context at all.
_slx_labelled=0
case "${_slx_probe_label}" in
    ''|'?'|*unlabeled_t*|*unlabeled:*) _slx_labelled=0 ;;
    *:*:*:*)                           _slx_labelled=1 ;;
    *)                                 _slx_labelled=0 ;;
esac
check "rootfs carries SELinux labels on disk — every SELinux check below is vacuous without this (probe:'${_slx_probe_file:-<none of ${_slx_xattr_probe}>}' label:'${_slx_probe_label:-<none>}')" \
    '[ "${_slx_labelled}" = 1 ]'
# SELinux: a policy must be LOADED, and the RUNNING mode must be the one that
# was ASKED for — not merely "some real mode". The old check accepted either
# mode unconditionally, which is one of the two seams that let the 2026-08-14
# images ship base-policy-only and still score 33/33 (issue #45; the other seam
# — never looking at the module store — is closed in the node-policy section
# below).
check "SELinux loaded (enforcing or permissive)" \
    'command -v getenforce >/dev/null && getenforce | grep -qiE "enforcing|permissive"'
# Expected mode, strongest source first (same INTENT ladder as headscale above):
#  1. SELINUX_EXPECTED_MODE from the caller — tests/qemu/avc-workout.sh passes
#     "enforcing" when it has run `setenforce 1` itself;
#  2. the KEYS manifest's .selinux.mode (read in the mount block above);
#  3. /etc/selinux/config's SELINUX= — weaker (the image's own persisted claim)
#     but still a real cross-check of the kernel's mode against what the config
#     says the node should be running.
_slx_mode_exp="${SELINUX_EXPECTED_MODE:-}"; _slx_mode_from="caller env"
if [ -z "${_slx_mode_exp}" ] && [ -n "${_slx_mode_want}" ]; then
    _slx_mode_exp="${_slx_mode_want}"; _slx_mode_from="${_slx_mode_src}"
fi
if [ -z "${_slx_mode_exp}" ]; then
    _slx_mode_exp="$(sed -n 's/^SELINUX=//p' "${SELINUX_CONFIG:-/etc/selinux/config}" 2>/dev/null | tail -1)"
    _slx_mode_from="/etc/selinux/config"
fi
if [ -n "${_slx_mode_exp}" ]; then
    check "getenforce matches the expected mode '${_slx_mode_exp}' (from ${_slx_mode_from}; live:$(getenforce 2>/dev/null || echo '<none>'))" \
        '[ "$(getenforce 2>/dev/null | tr "[:upper:]" "[:lower:]")" = "$(printf "%s" "${_slx_mode_exp}" | tr "[:upper:]" "[:lower:]")" ]'
else
    skip "SELinux expected mode — no caller env, no readable KEYS manifest, no /etc/selinux/config"
fi
# sysctl hardening: panic_on_oops, randomize_va_space, tcp_rfc1337.
check "kernel.panic_on_oops=1" \
    '[ "$(sysctl -n kernel.panic_on_oops 2>/dev/null)" = "1" ]'
check "kernel.randomize_va_space=2 (full ASLR)" \
    '[ "$(sysctl -n kernel.randomize_va_space 2>/dev/null)" = "2" ]'
check "net.ipv4.tcp_rfc1337=1 (TIME_WAIT assassination defense)" \
    '[ "$(sysctl -n net.ipv4.tcp_rfc1337 2>/dev/null)" = "1" ]'
check "kernel.dmesg_restrict=1 (unprivileged dmesg blocked)" \
    '[ "$(sysctl -n kernel.dmesg_restrict 2>/dev/null)" = "1" ]'
check "net.ipv4.conf.all.rp_filter=1 (reverse-path filtering)" \
    '[ "$(sysctl -n net.ipv4.conf.all.rp_filter 2>/dev/null)" = "1" ]'
# SSH hardening: PermitRootLogin must be no.
check "sshd PermitRootLogin disabled" \
    'sshd -T 2>/dev/null | grep -qi "^permitrootlogin no"'
# firewalld: must be running and DefaultZone must be drop (prod) or trusted (test/dev).
#
# GATED on whether firewalld is the ACTIVE firewall on this image — NOT on whether its
# binary happens to be installed. Two different images reach the same posture by
# different routes:
#   * ARM: firewalld is DELIBERATELY excluded from the cross-compiled images since
#     2026-08-05 (specs-rpi5/portage/packages.list:25-41 — the pygobject -> glib
#     [introspection] bootstrap does not cross-compile), so the binary is absent.
#   * x86: firewalld IS shipped (binary + /etc/init.d/firewalld) but is never added to a
#     runlevel; hugmesh-firewall-reconcile (nftables) owns the firewall exactly as on ARM.
# A `command -v firewall-cmd` gate therefore passed on ARM and FAILED on x86 for an image
# that was behaving as designed (2026-08-14: a freshly rebuilt x86 pki scored 30/32 on
# nothing but this). Keying on the runlevel/running state describes the actual intent, so
# a node that really is meant to run firewalld still gets asserted properly.
if ls /etc/runlevels/*/firewalld >/dev/null 2>&1 \
   || _rc_started firewalld \
   || pgrep -x firewalld >/dev/null 2>&1; then
    check "firewalld running" \
        '_rc_started firewalld || systemctl is-active firewalld 2>/dev/null | grep -q active || pgrep firewalld'
    check "firewalld default zone is drop or trusted" \
        'firewall-cmd --get-default-zone 2>/dev/null | grep -qE "^(drop|trusted)$"'
else
    # skip(), not ok(): same reason as the lockdown branch above. firewalld is disabled by
    # design on essentially every image here, so this one inflated almost every row.
    skip "firewalld — not enabled on this image; nftables owns the host firewall"
    check "nftables present (firewalld replacement)" \
        'command -v nft'
    check "hugmesh-firewall-reconcile service started (nftables backstop reconciled)" \
        '_rc_started hugmesh-firewall-reconcile'
    # "started" is not "enforcing". Until 2026-10-30 the reconcilers exited 0 when nft
    # refused every ruleset, so the oneshot read "started" on x86 images whose kernel
    # lacked CONFIG_NF_TABLES_INET and had NO host firewall at all. Ask the kernel.
    check "host firewall: table inet hugmesh_release_gate is LOADED in the kernel (not merely 'started')" \
        'nft list table inet hugmesh_release_gate'
    if ls /etc/runlevels/*/hugmesh-coturn-firewall >/dev/null 2>&1; then
        check "host firewall: table inet hugmesh_coturn_relay is LOADED in the kernel" \
            'nft list table inet hugmesh_coturn_relay'
    fi
    check "host firewall: no table is marked UNPROTECTED (/run/hugmesh/firewall-health/*.unprotected)" \
        '! ls /run/hugmesh/firewall-health/*.unprotected'
fi
# Snort is default-on on x86; the stock conf.d named an eth1 no image has, and the
# binary could not load without net-libs/daq. A runlevel link is a promise to run.
if ls /etc/runlevels/*/snort >/dev/null 2>&1; then
    check "snort (default-on IDS) is started — on the node's uplink, not the stock eth1" \
        '_rc_started snort'
else
    skip "snort — not in any runlevel on this image"
fi

echo "-- SELinux node policy (build manifest -> kernel module store) --"
# THE MANIFEST IS THE CONTRACT (scripts/_selinux-policy-lib.sh): every module
# the build recorded in /usr/share/hugmesh/selinux-modules.list must be IN the
# store `semodule -l` reports, or first boot shipped a node running a policy
# set it was not built with. This is exactly the check whose absence let the
# 2026-08-14 runs go green while every hugmesh module failed to load (the
# provision log said so — "hugmesh node-policy modules failed to load" — and
# nothing here read it).
# Paths overridable via env — the same seam the enforce-gate carries so
# tests/qemu/avc-workout_test.sh can execute this section for real against
# fixtures (with getenforce/semodule stubbed on PATH) instead of merely
# grepping it. In the guest the defaults are always what runs.
_slx_manifest="${SELINUX_MODULES_LIST:-/usr/share/hugmesh/selinux-modules.list}"
if [ -f "${_slx_manifest}" ]; then
    _slx_type="$(sed -n 's/^SELINUXTYPE=//p' "${SELINUX_CONFIG:-/etc/selinux/config}" 2>/dev/null | tail -1)"
    [ -n "${_slx_type}" ] || _slx_type=mcs
    _slx_l="$(semodule -s "${_slx_type}" -l 2>/dev/null || true)"
    while read -r _slx_m; do
        case "${_slx_m}" in ''|'#'*) continue ;; esac
        check "node-policy module '${_slx_m}' loaded (semodule -s ${_slx_type} -l)" \
            'printf "%s\n" "${_slx_l}" | grep -q "^${_slx_m}\b"'
    done < "${_slx_manifest}"
    # provision_selinux()'s own per-module verdict must agree: the status file
    # is written on every provision run since the #45 per-module layer, one
    # '<module> loaded|failed|missing-pp' line per manifest module.
    # Without KEYS there is no provision run, so fall back to the BUILD-TIME verdict
    # (#503: slx_store_install_modules writes the same '<module> loaded|failed' format).
    _slx_status="${SELINUX_MODULES_STATUS:-/var/lib/keys-provision/selinux-modules.status}"
    [ -f "${_slx_status}" ] || _slx_status="${SELINUX_MODULES_BUILD_STATUS:-/usr/share/hugmesh/selinux-modules.build-status}"
    if [ -f "${_slx_status}" ]; then
        check "provision recorded every manifest module as loaded (${_slx_status})" \
            '! grep -qE " (failed|missing-pp)$" "${_slx_status}"'
    else
        skip "selinux-modules.status — image predates the per-module load verdicts (#45)"
    fi
    # The whole-policy postcondition marker (PR #53): a selinux-aware image
    # whose first boot ended without a working policy load records
    # selinux-load-failed, and the enforce-gate refuses on it. It must not
    # be standing on a healthy node.
    _slx_built="${SELINUX_BUILT_MARKER:-/usr/share/hugmesh/selinux-built}"
    _slx_loadfail="${SELINUX_LOAD_FAILED_MARKER:-/var/lib/keys-provision/selinux-load-failed}"
    if [ -f "${_slx_built}" ]; then
        check "no selinux-load-failed marker (first-boot policy-load postcondition held)" \
            '[ ! -e "${_slx_loadfail}" ]'
    else
        skip "selinux-load-failed marker — image not marked selinux-built"
    fi
else
    skip "SELinux node-policy modules — no ${_slx_manifest} (image predates the policy-module install step)"
fi

echo "-- AVC harvest (data, not verdicts) --"
# HARVEST, never assert: on a permissive node every denial is logged and
# nothing breaks — those lines are exactly the input the rules tagged
# '# INFERRED-WIDE: narrow after QEMU enforcing AVC pass' in specs/selinux/*.te
# are waiting on. The full harvest is written to ${AVC_REPORT_GUEST} (pulled
# off the guest by tests/qemu/avc-workout.sh and fed to avc-report.sh) and
# echoed inline between the BEGIN/END markers below so it also lands verbatim
# in the assertions.log artifact both harness drivers already tee per run.
# ausearch is preferred (structured, survives ring-buffer wrap); dmesg is the
# fallback when ausearch/auditd is absent or holds no audit log.
#
# STDIN MUST BE /dev/null HERE, AND THIS IS THE LINE THAT FALSIFIED SIX VERDICTS.
# This whole file is STREAMED into the guest — docker-entrypoint.sh runs
# `ssh ... 'sudo bash -s' < assertions.sh` — so at any point during execution,
# bash's stdin IS the remainder of this script. ausearch reads audit records
# from stdin whenever stdin is not a tty, so on every image that ships auditd
# it swallowed everything from here down: the RESULT line never printed, bash
# hit EOF and exited 0, and the harness graded the row PASS. All six
# 2026-08-19 "PASS" logs truncate at the '-- AVC harvest' header above while
# holding 9-12 real FAILs each. --input-logs pins ausearch to the audit log
# files (the thing actually being harvested) and </dev/null makes stdin
# unswallowable even for an ausearch too old to know the flag; the dmesg
# fallback gets the same guard because it runs in exactly the same stream.
AVC_REPORT_GUEST="${AVC_REPORT_GUEST:-/var/log/hugmesh-avc-report.txt}"
_avc_src=""; _avc_raw=""
if command -v ausearch >/dev/null 2>&1 && _avc_raw="$(ausearch -m AVC,USER_AVC -ts boot --input-logs </dev/null 2>/dev/null)"; then
    _avc_src="ausearch -m AVC,USER_AVC -ts boot --input-logs"
else
    _avc_raw="$(dmesg </dev/null 2>/dev/null | grep -E 'type=1400|type=1107|avc: *denied' || true)"
    _avc_src="dmesg grep (ausearch/auditd absent, or no audit log to search)"
fi
{
    echo "# AVC harvest $(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null) getenforce=$(getenforce 2>/dev/null || echo unknown)"
    echo "# source: ${_avc_src}"
    printf '%s\n' "${_avc_raw}"
} > "${AVC_REPORT_GUEST}" 2>/dev/null || true
_avc_n="$(printf '%s\n' "${_avc_raw}" | grep -cE 'avc: *denied|type=1400' || true)"
echo "  INFO  AVC harvest: ${_avc_n:-0} denial line(s) via ${_avc_src} -> ${AVC_REPORT_GUEST}"
echo "-- AVC HARVEST BEGIN --"
printf '%s\n' "${_avc_raw}" | sed -n '1,400p'
[ "$(printf '%s\n' "${_avc_raw}" | wc -l)" -gt 400 ] && \
    echo "... truncated inline at 400 lines; the full harvest is in ${AVC_REPORT_GUEST} on the guest"
echo "-- AVC HARVEST END --"

echo
echo "== RESULT: ${PASS} passed, ${FAIL} failed =="
[ "${FAIL}" -eq 0 ]
