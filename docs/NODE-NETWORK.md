# Per-node network options

Every image (a thin or thick desktop, or any node role on x86, rpi5 and frite) can carry its own network
setup. Nothing is implied for other images: a part left off is simply absent.

| Option | Builder flags | Studio |
|---|---|---|
| Wi-Fi | `--wifi-ssid NAME` with `--wifi-psk-file FILE` or `--wifi-open`; `--wifi-hidden`, `--wifi-country CC` | Network page: none, this computer's current Wi-Fi, or typed; TUI `wifi` |
| VPN (this image only) | `--vpn-conf-file FILE` (WireGuard or OpenVPN) | none, this computer's active OpenVPN connection, or a file (NetworkManager cannot export a WireGuard connection: give its `.conf`); TUI `vpn` |
| Delivery of either | `--wifi-delivery bake\|usb`, `--vpn-delivery bake\|usb`, `--network-stage-dir DIR` | TUI `deliver` |
| How a node syncs | `--mesh-control-transport lan\|lan+onion\|onion` (LAN only, LAN then Tor, Tor only) | Network page |
| Finding the PKI | `--discovery-methods mdns,addr,onion`, `--discovery-addr H[:P]`, `--discovery-onion N.onion` | TUI `discovery`, `pki-addr`, `pki-onion` |

**Delivery.** `bake` writes the files into `/etc/hugmesh/network` of the image (the secret then sits in the
image file). `usb` writes them to `--network-stage-dir` for the KEYS stick (`network/`); on the boot that reads the stick,
keys-provision keeps a root-only copy in `/etc/hugmesh/network-keys` and applies it, and a stick file overrides a baked
one. A rebuild on a reused build system (`--resume`) removes whatever an earlier build baked.

**The VPN** starts at every boot. On a desktop it is a NetworkManager connection that carries the device's internet
traffic (an OpenVPN config needs an x86 image); it cannot be combined with `--egress-vpn`. On a cluster node it is the
split-tunnel `hugmesh-egress-vpn` service: only traffic marked for the VPN uses it, and the rest leaves on the node's
own address.

**Secrets** are read from files (never an argument), written mode 600, and never printed. The Wi-Fi passphrase
becomes a mode-600 NetworkManager keyfile written by `hugmesh-net-provision`.

**Finding the PKI.** `hugmesh-pki-discover` tries the methods in order. mDNS browses `_hugmesh-pki._tcp`
(announced by `hugmesh-pki-announce` on the PKI node); `addr` dials the known address (port 8080, headscale's
own, unless you give one; write an IPv6 address with a port as `[fd00::1]:8080`); `onion` goes through the node's own
Tor, so it needs `--mesh-control-transport lan+onion` or `onion`. A candidate is accepted only after a TLS 1.3 handshake that validates for the control name
against the mesh CA, so a rogue answer on the network is ignored. The discovery services are enabled only where a
control name exists (a mesh image).

**Joining the mesh VPN.** Only a running headscale can make an auth key, so the KEYS sticks of a new cluster carry
none. `hugmesh-mesh-enroll` lets the cluster vouch for its nodes instead: a worker writes its public registration key on
its own Node object (the API server lets a node write only its own), and the control node registers it in headscale.
One machine per node: a reinstalled node is let in after its old entry is removed (`headscale nodes list`, `headscale
nodes delete -i ID`). A stick with its own `tailscale/authkey` uses that. The log is `/var/log/hugmesh-mesh-enroll.log`.
`link-mesh-keys.sh` also gives the workers the mesh CA certificate, and keeps cluster nodes from accepting the pod and
service ranges over the VPN: a node that accepts them loses its own pods. The control node offers those ranges to
machines outside the cluster.

**Emulated environments.** The QEMU harness checks a built image's node-network files and services
(`tests/qemu/assertions.sh`, section "per-node network options"); the shared L2 (`--mesh-net auto`) is what mDNS
discovery runs over between emulated nodes. Wi-Fi itself is not emulated: a Wi-Fi keyfile is verified, not joined.

## What a node reports for the admin Network page

A registry-enrolled node runs `hugmesh-network-report` every minute (`/etc/cron.d/hugmesh-network-report`,
installed by provision next to the device-registry sync) and POSTs its own network to admin-bff's
`/bff/internal/network/links` (hugmesh-generator#1575), over the same node.env mTLS identity and node report
credential as the Tor onion report:

- **Interfaces:** each physical NIC, and a bridge or bond that holds an address, with its operstate, its
  addresses, its speed and the byte and error counters from `/sys/class/net/<if>/statistics`. Pod and tunnel
  interfaces (`veth*`, `cni*`, `flannel*`, `tailscale*`, `wg*` and the like) are left out.
- **Probes:** three pings to the default IPv4 gateway, to the admin-bff host the node reports to, and to up to
  eight addresses an operator lists in node.env as `NETWORK_PROBE_TARGETS="10.0.0.2 10.0.0.3"` (IP literals).

admin-bff stores the report only for a registered fingerprint and keeps 25 hours of history, from which the
Network page shows rates, new errors, round trips and loss over 5 minutes, 1 hour or 24 hours. Nothing in the
report decides access. Set `HUGMESH_NETWORK_REPORT=off` in the cron line's environment, or delete the cron
file, to stop it. The log is `/var/log/hugmesh-network-report.log`.
