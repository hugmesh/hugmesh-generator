# Publishing the kind lane through a Cloudflare tunnel (`make kind-tunnel`)

The go-live "cloudflare-tunnel" door, on the kind lane. A pinned `cloudflared` container on the
**host network** dials `127.0.0.1:8443` (the kind node's TLS door, from `kind-local.yaml`'s
`extraPortMappings`) and the tunnel's public hostname routes to it.

```sh
make kind-up && make kind-images && make kind-domains     # the mesh, and a Host rule per domain
KIND_TUNNEL_DOMAINS=mesh.example.org \
KIND_TUNNEL_ACCESS_CONFIRMED=1 \
KIND_TUNNEL_TOKEN_FILE=/path/to/tunnel-token \
  make kind-tunnel
make kind-tunnel-status      # running AND connected to the edge (non-zero when not)
make kind-tunnel-down        # removes the container; the token file is kept
```

## What you set in Cloudflare (once, per hostname)

A token-run tunnel takes its routes from the dashboard, not from any file here
(Zero Trust → Networks → Tunnels → *your tunnel* → Public hostname):

| Field | Value |
| --- | --- |
| Service | `https://127.0.0.1:8443` |
| TLS → No TLS Verify | **on** (ingress-nginx serves its default, self-signed certificate) |

The `Host` header passes through unchanged and the kind ingress routes on it, so every published
domain needs an Ingress rule: `make kind-domains` adds one per recorded domain. A domain without
one gets ingress-nginx's 404.

## It fails closed

`up` refuses, names the fix, and starts nothing when:

* `KIND_TUNNEL_ACCESS_CONFIRMED=1` is not set. The kind lane seeds deterministic test identities, so
  a public hostname must sit behind an access policy (Cloudflare Access). The script cannot see
  that policy, so you state it.
* `KIND_TUNNEL_DOMAINS` is empty or holds something that is not a plain DNS name.
* a domain does not answer **200 on `/login/` through the local door** (run `make kind-domains`),
  or the door does not answer at all (run `make kind-up`). A tunnel is never started in front of a 404.
* the token file is missing, empty, not a regular file, or readable by group or other.

## Secrets

The token is read by `cloudflared` from a read-only bind mount (`--token-file`). It is never in
argv, the environment, a log line or this tool's output; only the file's existence, size and mode
are inspected. The default location, `tests/stack/.run/kind-tunnel/`, is gitignored.

## Status means connected

`status` asks cloudflared's loopback `/ready` (port `KIND_TUNNEL_METRICS_PORT`, default 20242). A
container can run while the edge rejects it (a stale token logs `Invalid tunnel secret`), so
"running" alone is reported as **not connected**.

Only one lane should be a hostname's origin at a time: pointing the route at the kind lane
takes it off the Docker lane's `https-front`.

Guard: `make kind-tunnel-check` (`tests/scripts/test-kind-tunnel.sh`, offline, stubbed docker/curl).

## Put the Anubis gate in front first

`make kind-tunnel` publishes the kind lane's door to the internet. The Docker and QEMU lanes put the Anubis
proof-of-work gate in front of their public door (`ANUBIS=1`, the prod default); the kind lane's SSO slice does not
install it. Run `make kind-anubis` BEFORE `make kind-tunnel`: it applies the generator's own Anubis manifest with its
target set to the per-domain look door and sends every domain Ingress through it. `make kind-anubis-status` fails
(exit 2) when a browser-looking request to the door is answered without the challenge. The shipped policy lets
`/login`, `/bff/login` and the health paths through, so API sign-in keeps working. `make kind-anubis-down` undoes it.


## The Docker mesh's tunnel (`make stack-tunnel`)

The same script publishes a mesh started with `make stack-up` (the Studio's Docker route):
`TUNNEL_LANE=stack` points cloudflared at the stack's TLS front door,
`https://127.0.0.1:$(PUBLIC_HTTPS_PORT)` (8488 by default). Its settings are the `STACK_TUNNEL_*`
twins of the ones above (state `tests/stack/.run/stack-tunnel/`, container
`hugmesh-stack-cloudflared`, metrics port 20243), so the two lanes never share a container or token.

It refuses, beyond the kind lane's refusals, while any Casdoor of this checkout still takes the factory
admin login (`tests/stack/lan-bind-preflight.sh`; run `make stack-seed`). `STACK_TUNNEL_ACCESS_CONFIRMED=1`
states that the mesh holds no test accounts with known passwords (a prod mesh) or that an access policy
gates the names. `up` records the published names in the state dir; `make stack-tunnel-status` prints
them, and `make stack-tunnel-down` stops the tunnel and forgets them (the token is kept).

In the Studio, the Docker mesh page shows a **Public** line under the mesh state (live or not, at which
names, and the .onion), with **Go live…** (names, token, statement) and **Take offline**.
