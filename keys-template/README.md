# KEYS USB template

This directory is the template for the **FAT32 "KEYS" USB partition** that
a HugMesh node image reads at first boot (all ten stage4 builders install `keys-provision`; an x86 `--unaffiliated` image does not link it). Copy it onto a USB stick (label
the FAT32 partition `KEYS`), fill in your secrets, and insert it before the
first boot. The on-board `keys-provision` service finds it, mounts it
read-only, and applies everything described below — then writes a marker so
it won't run again unless you drop a `.provision-force` file on the stick.

The easiest way to produce a stick is:

```bash
sudo ./scripts/make-keys-usb.sh /dev/sdX ./keys-template
```

…after running `./scripts/gen-provision-keys.sh` to fill in password hashes
and SSH keys.

## This page in one picture

A **KEYS stick** is a USB stick, formatted as FAT32 and labelled `KEYS`, that carries one
machine's passwords, keys and settings. The machine reads it once, on its first start.
The image on the machine holds no secrets at all, which is why one image can be used on
many machines.

```mermaid
flowchart TB
  gen["🔑 gen-provision-keys.sh<br/>fills in password hashes and SSH keys"] --> folder["🔑 A keys folder<br/>for one machine"]
  folder --> usb["🔌 make-keys-usb.sh<br/>writes it to a stick labelled KEYS"]
  usb --> boot["⚡ First start: keys-provision<br/>reads the stick, read-only"]
  boot --> applied["✅ Users, SSH keys, certificates,<br/>network and cluster settings applied"]
  applied --> marker["A marker stops it running again<br/>(unless you add .provision-force)"]
```

There are two main kinds of stick, because the first machine and the others need
different things:

```mermaid
flowchart TB
  subgraph pki["pki stick (the first machine)"]
    direction LR
    u["👤 users.json: the accounts"]
    full["⚙️ provision.json: every service setting"]
    ca["🔑 The cluster's certificate authority"]
    vault["🔑 The Vault token"]
  end
  subgraph worker["worker stick (backend, frontend, host)"]
    direction LR
    join["🔑 The cluster join code"]
    netkey["🔒 The private network key"]
    cacert["🔑 The cluster's CA certificate"]
    rootkey["🔑 An emergency root SSH key"]
  end
  pki -->|"workers get everything else<br/>from the pki machine"| worker
```

## Two KEYS USB types: pki (config) vs worker (keys only)

- **pki node USB** — the *config* stick: `users.json` (default accounts), the
  full `provision.json` (**all service config**: headscale, Vault/ESO, GitOps,
  kubernetes, storage, backups), the cluster CA/PKI, and the Vault token. The
  pki node is the single source of truth.
- **worker node USBs** (backend / frontend / host) — *keys only*: no
  `users.json` and no service config — just the cluster-join token + CA
  (`kubernetes.*`), the mesh authkey (`tailscale/authkey`), the cluster CA cert,
  and a break-glass `ssh/root.authorized_keys`. A worker joins the pki
  control-plane and gets **all** config + secrets from there (ArgoCD + Vault/ESO).
  See `examples/provision.{backend,frontend,host}.json`.
- **additional HA control-plane USBs** — a 2nd/3rd pki node that
  `kubeadm join --control-plane`s the existing cluster (instead of starting a
  second one). Carries the first CP's join token + CA hash + `certificate_key`
  (from `kubeadm init phase upload-certs`) + the shared `kubernetes/pki`. See
  `examples/provision.control-plane-additional.json`.

```bash
./scripts/gen-provision-keys.sh --role pki     -o keys-pki      # full + users
./scripts/gen-provision-keys.sh --role backend -o keys-backend  # keys only
./scripts/gen-provision-keys.sh --role control-plane-additional -o keys-pki-02  # HA CP
```

With a brand (`brand.conf`, or `BRAND`, `CLUSTER_DOMAIN` and `ORG` in the environment) the
host names, site domain, Vault path and sign-in settings on the stick follow it, as they do
in the image.

Trees made this way do not know each other yet. Link them before writing the sticks:

```bash
./scripts/link-mesh-keys.sh --pki keys-pki --worker keys-backend --worker keys-frontend
```

This gives the set one Kubernetes CA, one join token and the nodes' real addresses, and
turns on the cluster setup at first boot. The router needs no setup: each node keeps the
router's changing address for everything outside and adds a private, fixed one for the
cluster, so plug all of them into the same router or switch. To use fixed LAN addresses
instead, write `keys-pki=192.168.77.10` and so on. Switch the nodes on in any order,
within 15 minutes of each other (a worker waits that long for the pki node). Workers can
join for 24 hours after the pki node is up (`--token-ttl`). It does not add a mesh auth key (`tailscale/authkey`),
which only a running headscale can create.

`--role` takes one of six KEYS profiles: `pki`, `backend`, `frontend`, `host`,
`control-plane-additional` or `mesh-extension` (an admin-owned, registry-enforced
node; see `device-registry/README.md`). A node role such as `omnibus` or `edge-ai`
is folded to its profile (`omnibus` to `pki`, `edge-ai` to `host`).

`scripts/build-all-roles.sh` does this per role automatically, dropping a
`keys-<role>` folder next to each ISO in the target directory.

## Layout

```
KEYS/                                 (FAT32, volume label "KEYS")
├── provision.json                    top-level manifest (see below)
├── users.json                        user + root account definitions
├── ssh/
│   ├── <user>.authorized_keys        per-user SSH public keys
│   └── host/ssh_host_*_key[.pub]     optional pinned host keys
├── headscale/
│   ├── config.yaml                   optional headscale config override
│   └── policy.hujson                 headscale ACL policy
├── tailscale/
│   └── authkey                       optional tailscale preauth key
├── kubernetes/
│   ├── kubeadm-config.yaml           optional kubeadm config override
│   ├── encryption-key[.example]      etcd Secret-encryption key (control-plane)
│   └── pki/                          shared cluster CA / certs
├── gitops/
│   └── repo-token                    read-only PAT for the private GitOps repo (never in git)
├── cloudflared/                      OPTIONAL prod go-live tunnel token (see its README)
├── ddns/                             OPTIONAL go-live DDNS token (see its README)
├── device-registry/                  mesh-extension nodes only (Layer-B registry material)
├── mesh-trust/                       foreign-mesh public keys, pubkeys only
├── vault/
│   ├── token                         Vault token / AppRole secret-id (online sync)
│   └── secrets.json                  offline copy of the materialized k8s Secrets
├── certs/                            certificates (trust store + files[])
├── vpn/
│   └── <domain>/                     OPTIONAL egress-VPN provider configs (per-domain)
│       ├── <name>.conf               ProtonVPN WireGuard config (FIRST-CLASS, SECRET)
│       └── <name>.ovpn               OpenVPN config (fallback, SECRET)
├── desktop-governance/               OPTIONAL desktop app-governance config (client desktops)
│   ├── flatpak/                      Discover -> BFF registry remote + Flathub-off list
│   ├── polkit/                       SSO-claim sudo gate (desktop-sudo)
│   ├── sudo/                         desktop-sudo mapper: JWKS-verified OIDC claim->group (id.<domain> issuer)
│   └── discover/                     bearer-forward helper
└── secrets/
    ├── post-provision.sh             optional run[] hook
    ├── luks.key[.example]            optional disk-unlock key
    ├── cifs.cred[.example]           example CIFS backup credentials file
    ├── mail.json                     OPTIONAL SMTP creds (empty = mail disabled)
    └── cluster-creds.json            OPTIONAL mail + GitHub/Discord OAuth creds
```

> `vpn/<domain>/` is **OPTIONAL and absent by default** (the egress-VPN is a default-off
> optional service). It holds the provider-downloaded WireGuard (`.conf`, first-class)
> and OpenVPN (`.ovpn`, fallback) configs the mesh node uses for OUTGOING / egress
> traffic on public flows. `provision_vpn()` installs ONLY the node's OWN domain's configs
> (`.egress_vpn.domain`, else `.hugmesh.cluster_domain`), mode `0600`, root-owned, into
> `/etc/hugmesh/vpn/`. A config under another tenant's `<domain>/` is never installed on
> this node (per-domain isolation). Stage them with
> `gen-provision-keys.sh --vpn-src DIR [--vpn-domain D]` (copies verbatim; these are
> **secrets**, never committed). See `keys-template/vpn/README.md`.

> `desktop-governance/` is **OPTIONAL and absent by default**. `gen-provision-keys.sh`
> leaves it off cluster-node sticks (pki, backend, frontend, additional control planes): with it,
> sudo comes only from single sign-on and the sudo settings in `users.json` are ignored. It holds the desktop
> app-governance config TEMPLATES for client desktops (laptop / chromebook / desktop).
> `provision_desktop_governance()` uses them only if the image did not bake them at
> `/etc/hugmesh/desktop-governance/`. It renders them (substituting the node's domain)
> into Discover/Flatpak, polkit, and the desktop-sudo mapper (plus its 60s cron).
> Default-deny, empty store, ships dark: with no config there is an empty Discover store
> and no user has sudo. These files are **not secrets**; they carry hosts and the
> `desktop-sudo` claim name, never tokens. See `keys-template/desktop-governance/README.md`.

> `secrets/mail.json` and `secrets/cluster-creds.json` are **OPTIONAL and absent by
> default**. They hold outbound-mail (SMTP) and OAuth-provider client creds for
> `scripts/gen-cluster-secrets.sh`, which seeds Vault `secret/<brand>/mail` and the
> `casdoor-github`/`casdoor-discord`/`casdoor-smtp`/`akkoma-smtp` Secrets. Empty
> `user`/`password` means **no SMTP is wired**: Casdoor and Akkoma keep native login and
> admin-approval registration. The brand `MAIL_PROVIDER` knob (`protonmail` default |
> `gmail` | `outlook` | `smtp` | `none`) picks the host/port/TLS preset. See
> `secrets/mail.json.example` and `secrets/cluster-creds.json.example` for the shape.
> `gen-provision-keys.sh` writes the real files, prompting with a 10s timeout or copying
> from `--keys-src`.

## `provision.json`

| Key | Meaning |
|---|---|
| `hostname` | Sets `/etc/hostname` (overrides the build-time value). |
| `timezone` | Sets the system timezone. |
| `network.wifi.{ssid,psk,country}` | Synthesises a NetworkManager Wi-Fi profile. |
| `network` *(or `network/*.nmconnection`)* | Verbatim NM connection profiles are also copied. |
| `mesh.endpoint` | Mesh control-server URL override. **Empty = local-first**: defaults to the pki node's primary LAN IPv4 (`http://<lanip>:8080`), so the node works before any public DNS exists. |
| `mesh.pki_lan_ip` | The pki node's **fixed** LAN IPv4 (a static IP or a DHCP reservation), written by `gen-provision-keys.sh --pki-ip` (env `PKI_LAN_IP`; the Studio requires it for a mesh). Before go-live a worker dials `http://<it>:8080` ahead of the baked `HEADSCALE_URL`, which cannot answer yet; once the baked URL answers as a control server (the mesh is live) the worker dials that instead, on any image. `--pki-ip` also sets the pki row of `nodes[]`. Absent: the `nodes[]` pki row (example `10.0.0.10`) stays below the baked URL. |
| `mesh.control_probe_wait` | Seconds (0-600, default 45; `"30s"` also accepted) keys-provision keeps asking the baked `HEADSCALE_URL` and the pki LAN address while **neither** answers, before it keeps the LAN address. 0 = one round. |
| `mesh.endpoint` | Mesh control-server URL override. **Empty = local-first**: defaults to the pki node's primary LAN IPv4 (`https://<lanip>:8080`: headscale serves TLS there with a certificate from this stick's mesh CA, see [`docs/HEADSCALE-DERP.md`](../docs/HEADSCALE-DERP.md)), so the node works before any public DNS exists. |
| `mesh.magic_dns_domain` | The **Tailscale root domain** — the internal MagicDNS zone (headscale `dns.base_domain`) every mesh node joins. **Permanently internal**: it is `<brand>.internal` (default `hugmesh.internal`), distinct from the public `hugmesh.cluster_domain`, and is **never** go-live-flipped. `gen-provision-keys.sh` writes the effective value here (`SUPERDOMAIN` / `--superdomain`, default `<BRAND>.internal`). |
| `mesh.cp_dns_name` | **Stable** MagicDNS control-plane name (default `kube-api.<magic_dns_domain>`) used as kubeadm `controlPlaneEndpoint` + every join target. |
| `headscale.enabled` | Start the headscale control server (PKI node). |
| `headscale.config_file` | Path on KEYS to a config that replaces the default. |
| `headscale.server_url` | Highest-precedence endpoint override (else `mesh.endpoint`, else baked `HEADSCALE_URL`, else LAN IP). Rewrites `server_url:` in place before headscale starts. |
| `headscale.users[]` | headscale users to create once it is up. |
| `headscale.preauthkeys[]` | `{user,reusable,ephemeral}` preauth keys to mint. `reusable:true` lets **N nodes per role** share one key. |
| `tailscale.enabled` | Bring up the tailscale client. |
| `tailscale.{authkey_file,login_server,up_args}` | How to `tailscale up`. Empty `login_server` defaults to the same local-first endpoint. |
| `kubernetes.role` | `control-plane` \| `worker` \| `none`. |
| `kubernetes.bootstrap` | If `true`, actually run `kubeadm init`/`join`. If `false` (default) only stage config — run kubeadm by hand. |
| `kubernetes.first` | First (`true`) vs additional (`false`) **HA control-plane**. First → `kubeadm init --upload-certs`; additional → `kubeadm join --control-plane`. A live-endpoint probe overrides this so a node never re-inits an existing cluster. |
| `kubernetes.config_file` | kubeadm config override on KEYS (`controlPlaneEndpoint` = the stable `mesh.cp_dns_name`). |
| `kubernetes.pki_dir` | Directory on KEYS copied to `/etc/kubernetes/pki` (shared CA across control-plane nodes). |
| `kubernetes.join.{api_server,token,ca_cert_hash}` | Worker join parameters. Empty `api_server` auto-targets `mesh.cp_dns_name:6443`. |
| `kubernetes.join.certificate_key` | **Additional control-plane only**: the `--certificate-key` from the first CP's `kubeadm init phase upload-certs` (also persisted at `/etc/hugmesh/kubeadm-certificate-key`). |
| `hugmesh.role` | `pki` \| `backend` \| `frontend` \| `host` — selects the cluster app set / namespace this node serves. |
| `hugmesh.cluster_domain` | The **public apex** for gateways/ingress/Casdoor — the go-live target the wizard flips to a real routable domain. Distinct from `mesh.magic_dns_domain` (the permanently-internal Tailscale root domain, which is never go-live-flipped). |
| `hugmesh.gitops.{enabled,argocd}` | On the PKI node, bootstrap ArgoCD + the app-of-apps. |
| `hugmesh.gitops.{repo,revision}` | A site with its own domain: the https address and branch of its own copy of the cluster settings. Empty = the published ones. |
| `hugmesh.gitops.repo_token_file` | Path on KEYS to a **fine-grained read-only GitHub PAT** (default `gitops/repo-token`) that lets ArgoCD clone the **private** GitOps repo. `provision_hugmesh()` reads it and exports it as `ARGOCD_REPO_TOKEN`; `bootstrap.sh` then creates the `hugmesh-generator-repo` repository Secret **before** the app-of-apps. **NEVER in git**, same offline custody as `vault/token` + `luks.key`. Absent ⇒ `bootstrap.sh` fails closed for the private repo (rotate = rewrite this file + re-run provisioning). |
| `egress_vpn.domain` | OPTIONAL override for the node's own brand domain used to pick `KEYS/vpn/<domain>/` (defaults to `hugmesh.cluster_domain`). `provision_vpn()` installs ONLY this domain's configs, 0600. |
| `vault.*` | Seed HashiCorp Vault / External Secrets Operator state; Vault is primary, USB is the offline fallback (see below). |
| `storage.devices[]` | Set up attached M.2/NVMe or USB storage (see below). |
| `backup.*` | Schedule etcd + PostgreSQL backups to attached storage / network share. |
| `files[]` | `{src,dest,mode,owner}` — install arbitrary files from KEYS to absolute paths. |
| `run[]` | Scripts on KEYS to execute (as root) at the end of provisioning. |

### Attached storage (`storage.devices[]`)

Each entry mounts an attached disk and (optionally) relocates service data onto
it — handy for putting container/image layers on fast NVMe instead of the SD card.

| Field | Meaning |
|---|---|
| `match` | `nvme` \| `usb` \| `/dev/...` \| `LABEL=x` \| `UUID=x`. (`usb` skips the KEYS stick.) |
| `filesystem` | Filesystem (`ext4`, `xfs`, …). |
| `format` | **Destructive.** If `true`, GPT-partition + `mkfs` the device. Default `false`. |
| `label` | Filesystem label to apply when formatting. |
| `mountpoint` | Where to mount; added to `/etc/fstab` by UUID. |
| `options` | Mount options. |
| `use_for[]` | Relocate data dirs onto it: `containerd` (`/var/lib/containerd`), `kubelet`, `rancher`. |

### Backups (`backup.*`)

Backs up Kubernetes `etcd` (control-plane) and PostgreSQL (via `kubectl exec`
into the DB pods) on a cron schedule, to **any combination** of: attached
storage (`local`), an NFS share, and/or a CIFS/SMB share. The config is written
to `/etc/hugmesh/backup.json` (a plain file you can also edit on the device),
and the run script is `/usr/local/sbin/hugmesh-backup`.

| Field | Meaning |
|---|---|
| `enabled` | Master switch. |
| `schedule` | Cron expression (default `0 3 * * *`). |
| `retention_days` | Prune artifacts older than N days (0 = keep all). |
| `targets[]` | Any of `local`, `nfs`, `cifs` — each gets a copy. |
| `local.path` | Directory on attached storage (e.g. `/mnt/data/backups`). |
| `nfs.{server,export,mountpoint,options}` | NFS share, mounted via `/etc/fstab`. |
| `cifs.{unc,mountpoint,credentials_file}` | SMB/CIFS share; `credentials_file` is a path on KEYS. |
| `etcd` | If `true`, snapshot etcd (control-plane only). |
| `postgres[]` | `{namespace,selector,database,user}` per database to dump. |

### Secrets / Vault (`vault.*`)

Application secrets live in **HashiCorp Vault** (KV v2, mount `secret`, under the
brand base path — default `hugmesh/`). Vault is the **source of truth**; the
USB stick carries an **offline copy** so a fresh device can come up with no
reachable Vault. Integration is via the **External Secrets Operator (ESO)**: a
`ClusterSecretStore` named `hugmesh-vault` plus one `ExternalSecret` per
workload Secret (deployed by ArgoCD). The workloads keep their existing
`secretKeyRef` usage unchanged — ESO just materializes the Secrets below.

Runs after Kubernetes is up (requires `/etc/kubernetes/admin.conf`). Every step
is guarded and logged; a failure never aborts the rest of provisioning.

| Field | Meaning |
|---|---|
| `enabled` | Master switch. If not `true`, Vault/ESO seeding is skipped. |
| `address` | Vault URL (e.g. `https://vault.hugmesh.net`). Empty ⇒ offline-only. |
| `kv_mount` | KV v2 mount used by the `ClusterSecretStore` (default `secret`). |
| `base_path` | Base segment under the mount; equals the brand slug (default `hugmesh`). |
| `token_file` | Path on KEYS to a Vault token / AppRole secret-id (default `vault/token`). |
| `install_eso` | Hint that ESO should be installed (ESO itself is deployed by ArgoCD). |

**Online (primary).** When `address` is set **and** `KEYS/vault/token` exists,
the token is loaded into a k8s Secret `vault-token` (key `token`) in the
`external-secrets` namespace so the `hugmesh-vault` `ClusterSecretStore` can
authenticate to Vault. ESO then keeps the workload Secrets in sync
(`refreshInterval 1h`).

**Offline (USB fallback).** `KEYS/vault/secrets.json` is an offline copy of the
materialized k8s Secrets, shaped as:

```json
{
  "<namespace>": {
    "<secretName>": { "<k8sKey>": "<value>", ... }
  }
}
```

If this bundle is present it is **always** applied (and is the sole source when
`address` is empty): each `namespace → secretName → {key: value}` is created via
`kubectl create secret generic … --dry-run=client -o yaml | kubectl apply -f -`,
so the Secrets exist even with no reachable Vault — i.e. they are *also available
via the attached USB*. The bundle mirrors what ESO would materialize. The table below
lists the first eight Secrets only; `scripts/gen-cluster-secrets.sh` writes many more
(`casdoor-db`, `casdoor-admin`, `casdoor-superadmin`, `route-access-*`, `harbor-admin`,
`headwind-*`, and others — read its `secrets` dict for the full set):

| Namespace | Secret | Keys (from Vault) |
|---|---|---|
| `hugmesh-pki` | `casdoor-google` | `clientId` ← `casdoor.google_client_id`, `clientSecret` ← `casdoor.google_client_secret` |
| `hugmesh-pki` | `casdoor-github` | `clientId` ← `casdoor.github_client_id`, `clientSecret` ← `casdoor.github_client_secret` |
| `hugmesh-pki` | `casdoor-discord` | `clientId` ← `casdoor.discord_client_id`, `clientSecret` ← `casdoor.discord_client_secret` |
| `hugmesh-pki` | `casdoor-smtp` *(opt)* | `CASDOOR_SMTP_*` ← `mail.{host,port,user,password,from}` |
| `hugmesh-backend` | `clickhouse-auth` | `password` ← `clickhouse.password` |
| `hugmesh-backend` | `akkoma-smtp` *(opt)* | `AKKOMA_SMTP_*` ← `mail.{host,port,user,password,tls,from}` |
| `observability` | `clickhouse-auth` | `password` ← `clickhouse.password` |
| `observability` | `uptrace-auth` | `pg-password` ← `uptrace.pg_password`, `project-token` ← `uptrace.project_token` |

The `casdoor-smtp` / `akkoma-smtp` rows are **optional**: the bundle only carries
them when real `mail.user` + `mail.password` resolve (otherwise no SMTP is wired).
`casdoor-github` / `casdoor-discord` are seeded with placeholders until real OAuth
client creds are supplied. The Vault paths backing these (KV v2, snake_case keys)
are `secret/hugmesh/casdoor`, `secret/hugmesh/clickhouse`,
`secret/hugmesh/uptrace`, and `secret/hugmesh/mail`.

## `users.json`

Each entry under `users[]`:

| Field | Meaning |
|---|---|
| `name` | Login name (required). |
| `comment`, `shell`, `uid`, `groups[]` | Standard account attributes. |
| `password_hash` | crypt(3) hash — yescrypt preferred (`mkpasswd -m yescrypt`; gen-provision-keys.sh emits it automatically), SHA-512 crypt (`openssl passwd -6`) also accepted. Preferred over `password`. |
| `password` | Plaintext fallback (hashed by the system on apply — avoid committing). |
| `sudo` | Add a sudoers entry. |
| `sudo_nopasswd` | Make that entry `NOPASSWD`. |
| `test_only` | Create the account only on an image built with `--env test`. A prod image refuses it. `gen-provision-keys.sh --test-admin NAME:PUBKEY_FILE` writes such an account. |
| `ssh_authorized_keys[]` | Public keys → `~/.ssh/authorized_keys`. |
| `ssh_authorized_keys_file` | Path on KEYS to an authorized_keys file. |

`root` is an object with `password_hash` and `ssh_authorized_keys[]`.

> **SSH is key-only.** A user with no key (and no console access) cannot log
> in, so always provide at least one `ssh_authorized_keys` entry or a host
> you can reach on the console.

## Security notes

- The stick is mounted `ro,nosuid,nodev,noexec`; provisioning never executes
  anything off it in place (run[] hooks are copied out first).
- Prefer `password_hash` over `password`. Generate hashes with
  `./scripts/gen-provision-keys.sh`.
- Keep the KEYS stick offline / in a safe once provisioning is done — it
  holds the cluster CA and preauth keys. Re-encrypt or wipe before reuse.

## Words on this page

| Word | What it means |
|---|---|
| KEYS stick | The FAT32 USB stick labelled `KEYS` that one machine reads at its first start. |
| `provision.json` | The settings file on the stick: hostname, role, network, cluster, storage, backups. |
| `users.json` | The accounts to create. Only the pki stick has it. |
| pki / worker | The first machine, which holds the full configuration, and the others, which only need keys to join. |
| join code | The token and CA hash a worker uses to join the cluster. |
| Vault | The cluster's safe for passwords and keys. |
| `.provision-force` | An empty file that makes a machine read its stick again. |
| break-glass key | An emergency SSH key for when nothing else works. |
