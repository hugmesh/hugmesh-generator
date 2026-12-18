# Serve your mesh — from nothing to a reachable login page

This is the **end-to-end path**. Generate a whole HugMesh platform from scratch and
serve it **locally**. Then, if you want, expose it **publicly** over a Tor **.onion**, a
common **Dynamic-DNS** host, or a tunnel. Two existing capabilities do the work, and they
live in different places: the **Local Mesh** bring-up (local serving) and **Go Live**
(public exposure).

There are two independent axes. Pick one option from each:

| Axis | Options |
| --- | --- |
| **Environment** | `test` — LAN-only / offline (issuer `http://localhost:8000`, safe default) · `prod` — a real public domain (the production build) |
| **Public reach** | not exposed (LAN only) · **tor-onion** (v3 `.onion`) · **duckdns** (Dynamic DNS) · **cloudflare-tunnel** · **byo-domain** · **router-portforward** · **tailscale-funnel** |

---

## This page in one picture

This guide gets you from nothing to a sign-in page you can open in a browser. It has two
parts. First you start a complete mesh on one computer and open it there. Then, only if
you want to, you make it reachable from outside your own network.

```mermaid
flowchart TB
  subgraph local["Part 1 · Serve it on this computer"]
    direction LR
    gen["Generate every password<br/>and secret, offline"] --> up["Start every service<br/>(make stack-up)"]
    up --> seed["Create the first admin<br/>account (stack-seed)"]
    seed --> open["Open the sign-in page<br/>https://localhost:8488"]
  end
  subgraph public["Part 2 · Open it to the world (optional)"]
    direction LR
    tor["Tor onion address"]
    ddns["Dynamic DNS name"]
    tunnel["Cloudflare tunnel"]
    own["Your own domain<br/>or a router port"]
  end
  local --> public
```

You make two choices along the way:

1. **Which environment.** `test` keeps everything on your own network with no public
   web address, and is the safe default. `prod` is the real thing, with a public domain.
2. **How people reach it.** Leave it on your own network, or pick one of the ways shown in
   part 2. Each one is explained below, and you can add one later.

## 1 — Generate everything and serve it locally

**Studio → Local Docker mesh → Generate** (nine steps; the last one holds the
**Start a mesh…** button), or the ncurses menu → *Local mesh — from scratch*,
or `make mesh-bootstrap-plan` then `make mesh-bootstrap-up`. See
[LOCAL-STACK.md](LOCAL-STACK.md).

This one action:

1. mints **all** credentials offline (Casdoor/DB/telemetry secrets + a fresh platform
   **superadmin**, password written only to the gitignored `keys-out/vault/secrets.json` — never logged);
2. brings up the **full platform stack** from `tests/stack/compose.local.yaml`
   (Casdoor + DB + gateway + every BFF + the UIs) via `make stack-up`;
3. **seeds** the superadmin so the login works.

Choose the **Environment**:

- **`test`** — LAN-only, no public domain, no tailnet. The safe default. The front door
  is served locally at `https://localhost:8488` (plain `http://localhost:8088` also works).
- **`prod`** — the **production build**. A real `cluster_domain` (required) drives the
  public Casdoor issuer, and a tailnet/headscale **auth key** attaches the mesh overlay.

> The bring-up is a real cold build: it clones the service repos and builds every image
> the first time, so the first `prod` run is long. The in-product **plan** preview lists
> exactly what will run before anything happens, and preflight fails fast with an
> actionable message if the host isn’t ready.

At the end the plan/log prints the **local front door URL** and the superadmin username.

---

## 2 — Expose it publicly (optional)

Local serving is done. To reach the mesh from outside the LAN, run
**Studio → Go Live** (or `hugmesh-go-live`; see [GO-LIVE-WIZARD.md](GO-LIVE-WIZARD.md)).
Every provider is **registry-driven**, so the CLI, the ncurses menu and Studio offer the
same choices:

- **`tor-onion`** — publish the fe-gateway as a **Tor v3 `.onion`**. No public IP, DNS, or
  open ports; reachable in Tor Browser. (You can skip this step and enable **Tor**
  in the from-scratch bring-up above. The result is the same, reported at the end and via
  `make stack-onion`.) See [TOR-HIDDEN-SERVICE.md](TOR-HIDDEN-SERVICE.md).
  On the **local docker mesh** that is `make stack-up TOR=1`; `make stack-onion` then prints
  the address as **`https://<onion>/`**. Open it over https, for three reasons: it is a secure
  context (Chromium does not treat an http `.onion` as one), it matches the `:443` a real node
  publishes, and a mesh with user-bff's default `Secure` session cookie cannot keep you signed
  in over http. Tor Browser shows a certificate warning once, because the local TLS front's
  certificate cannot name an onion. (The SPA does boot over http. An older note blamed
  the CSP for a blank shell, and the live stack disproved it: hugmesh-generator#628.)
  `make stack-e2e-tor` signs a test persona in through that
  onion over the real Tor network.
- **`duckdns`** — a common **Dynamic-DNS** host (DuckDNS / Cloudflare-DDNS): a single-token
  updater + cron drop-in for a box on a **dynamic IP**. No dashboard fiddling.
- **`cloudflare-tunnel`** — a Zero-Trust tunnel with autofilled public hostnames, no
  inbound ports.
- **`byo-domain`** / **`router-portforward`** — bring your own domain / forward a port.
- **`tailscale-funnel`** — public HTTPS on the node's `<node>.<tailnet>.ts.net` name.
  It needs Tailscale proper: the default self-hosted headscale does not implement Funnel.

Go Live writes the provider’s config (tokens land 0600 in the keys tree, never in argv or
logs) and tells you the exact public address. Its dry run is `make go-live`.

---

## The whole thing, at a glance

```mermaid
flowchart TB
  start["Studio · Local Mesh · from scratch<br/>(or make mesh-bootstrap-up, or the terminal menu)"]
  start --> creds["Mint every credential, offline"]
  creds --> up["make stack-up<br/>(the full platform)"]
  up --> seed["make stack-seed<br/>(superadmin created)"]
  seed --> local["Served locally<br/>https://localhost:8488"]
  local -. "optional: Studio · Go Live" .-> tor["tor-onion<br/>v3 .onion"]
  local -.-> ddns["duckdns<br/>dynamic DNS"]
  local -.-> cf["cloudflare-tunnel<br/>zero trust"]
  local -.-> byo["byo-domain<br/>your own domain"]
```

## Previewing the themed platform first

Before you serve anything, preview your brand theme across the platform:
**Studio → Branding / Login theme → “Preview the themed platform in your browser…”**. It
writes ONE self-contained page to `~/.cache/hugmesh-studio/preview/` and opens it in your
default browser. The page shows the **real** captured production login page (your derived theme
substituted in — the same `:root:root` token text that ships) beside a Matrix chat, an
Akkoma feed and a forum thread pane painted from the same `--sd-*` tokens. The three
non-login panes are *representative mockups* and say so in-pane: the live chat/feed/forum
UIs are separate Angular apps, and only the login page has a captured snapshot. The result
note under the button always names the written file and the open mechanism used. If no
browser can be launched (or the launch could not be verified), open that file by hand.

## Words on this page

| Word | What it means |
|---|---|
| mesh | Your set of HugMesh services, running together. |
| front door | The address people open in their browser: the sign-in page and everything behind it. |
| superadmin | The first, all-powerful account, created for you. Its password is saved only in `keys-out/vault/secrets.json`. |
| `test` / `prod` | `test` is private to your network; `prod` uses a real public domain. |
| Tor onion | A private address that works in Tor Browser, with no open ports and no public IP. |
| Dynamic DNS | A web name that follows your home connection when its IP address changes. |
| tunnel | An outbound connection that lets visitors in without opening ports on your router. |
| Go Live | The Studio step (and `hugmesh-go-live` command) that makes a mesh reachable from outside. |

## See also

- [LOCAL-STACK.md](LOCAL-STACK.md) — the local compose stack in depth.
- [GO-LIVE-WIZARD.md](GO-LIVE-WIZARD.md) — every Go Live provider + the registry model.
- [TOR-HIDDEN-SERVICE.md](TOR-HIDDEN-SERVICE.md) — the Tor onion service.
- [RUNNING.md](RUNNING.md) — running builds and the menus.
