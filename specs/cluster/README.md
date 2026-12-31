# HugMesh cluster GitOps payload

This tree is baked into every image at `/var/lib/hugmesh/cluster`. Everything
sits **behind hugmesh.net** via the per-namespace Spring Cloud Gateways.

## What the device syncs

**Read this before changing anything in `apps/`.** An older version of this page called
`apps/` "the single source of truth ArgoCD syncs from". That was **false** until
2026-08-26, and it was false in the direction that mattered.

`bootstrap/bootstrap.sh` used to apply one Application, `app-of-apps.yaml`, whose source
is `repoURL: …/hugmesh-generator.git`, `targetRevision: main`, `path: specs/cluster/apps`,
`directory.recurse: true`. ArgoCD instantiated **`specs/cluster/apps` as it exists on
GitHub `main`** and never read the baked tree. Every build-time gate that edits `apps/`
(`gate_optional_services()` and `gate_env_apps()` in `build-rpi5-stage4.sh` /
`build-x86-host-stage4.sh`) was therefore **inert on a real device**: an image built with
`--optional-services akkoma` still received tuwunel, phpbb, games, owncast and tube.

What is true now, and exactly how far it goes:

| Layer | Source on a real device | Gated at build time? |
|---|---|---|
| `apps/*.yaml` (the **Application set**) | the **baked tree**, `kubectl apply`d one file at a time by `bootstrap/bootstrap.sh` | **yes** — a pruned file is never applied, and in-file edits (dropped gateway routes/extraHosts, baked domains) are the bytes that reach the cluster |
| `manifests/<dir>/**` (each Application's **content**) | still the **git repo**, fetched by ArgoCD from each Application's own `repoURL`/`path` | **no** — a baked edit under `manifests/` (installed-services ConfigMap, `seed-optionalservices.yaml`, route-access SQL) still does **not** reach the cluster |
| `charts/`, `namespaces/`, `manifests/local-path` | applied directly by `bootstrap.sh` from the baked tree | n/a |

Closing the second row needs a **pruned source**, not another apply: an in-cluster
read-only git server over the baked tree, the shape
`bootstrap/kind-local/gitops-repo-server.yaml` already implements for kind. That is
deliberately **not** done here. On a device it adds a network dependency
(`apk add git-daemon` at pod start) to an offline-first mesh.

Applying `apps/` directly has these consequences, accepted on purpose:

* **No app-of-apps prune.** A file removed in a later image is not deleted from a running
  cluster. Within one image the baked tree is immutable, so there is nothing to prune.
  Across images the operator re-provisions.
* **No app-of-apps selfHeal of the Application objects.** Every child Application keeps
  its own `syncPolicy.automated {prune, selfHeal}`, so all **workloads** still self-heal.
  Only the Application object is no longer re-asserted. **Re-asserting is
  OPERATOR-INITIATED, not automatic.** `bootstrap.sh` is idempotent, but its **only**
  caller in this tree is `provision_hugmesh()` in `specs/etc/keys-provision/provision.sh`,
  and `keys-provision`'s `main()` short-circuits on the `/var/lib/keys-provision/done`
  marker. After first boot it re-runs **only** with the KEYS USB inserted **and**
  `.provision-force` on that media (or `KEYS_FORCE=1`). There is no timer, no periodic
  unit and no boot-time re-run. **Residual exposure:** an Application OBJECT deleted or
  edited on a live cluster (`kubectl delete application akkoma`, a hand-edit of its spec)
  **stays that way** until an operator re-provisions from the KEYS USB. The workloads
  under a *surviving* Application still self-heal. A *deleted* Application does not come
  back. If continuous re-assert is wanted, the cheap shape is an OpenRC oneshot or timer
  that re-runs `bootstrap.sh`. That is deliberately **not** done here and would be a
  separate unit.
* **No cross-Application sync-wave ordering.** ArgoCD enforces waves only among children
  of a common parent. Every hook Job here is idempotent and retrying, so the set
  converges in a few reconcile loops. `bootstrap/kind-local/bootstrap-kind.sh` makes the
  same trade for its curated subset.
* The root's `ignoreDifferences` keystone (the admin-bff `OptionalServiceReconciler`'s
  single-writer claim on the `optional-services` ApplicationSet element list) becomes
  **moot** rather than lost. With no root selfHealing `apps/13a-optional-services.yaml`,
  nothing reverts the runtime write.

`HUGMESH_GITOPS_ROOT_RECURSE=1` restores the old repo-recursing root for a
cluster that genuinely wants to track a git branch. It prints, out loud, that it
ignores every build-time prune.

`apps/00-app-of-apps-waved.yaml` is the **alternative** waved/hook-gated root and
carries the same repo-recursing source, so `bootstrap.sh` skips it by name when
applying the baked set — point a bootstrap at it deliberately, never as a
rider.

Guarded by `tests/cluster/test-bootstrap-applies-baked-apps.sh`, which drives the
real `bootstrap.sh` under a stub `kubectl` and asserts on the **resolved source**
of everything applied. A test that merely asserts the pruned sysroot lacks
`30-tuwunel.yaml` would have been green through this whole bug.

## Build ENV: test (LAN) vs prod (public)

Images are baked for one of two environments (`--env test|prod`, default
**test**; written to `/etc/hugmesh/env`):

- **test** (LAN-first, default — `make local` / `brands/local.conf` =
  `hugmesh.test`): an in-cluster **wildcard DNS** resolver (`apps/09-lan-dns.yaml`
  + `manifests/lan-dns`) answers `*.<domain>` for LAN clients, so a browser or
  the e2e runner resolves `id.`/`api.`/`matrix.`/`mastodon.`/apex to the backend
  ingress node — **no public internet, Cloudflare, OAuth, or SMTP required**.
  Point your router/clients' DNS at the backend node once; see
  [`docs/LOCAL-TESTING.md`](../../docs/LOCAL-TESTING.md).
- **prod**: bakes the real public domain. A **Cloudflare Tunnel**
  (`apps/12-cloudflared.yaml` + `manifests/cloudflared`) maps the public names to
  the gateways, with creds read-if-present from the keys USB. The LAN wildcard-DNS
  app is pruned (public DNS is authoritative).

The builders prune the ENV-irrelevant app from the baked tree (test prunes
cloudflared; prod prunes lan-dns), so ArgoCD only ever sees the right one.
Internal cluster-CA TLS (Vault-PKI) is the default issuer in **both** envs; prod
merely **adds** Cloudflare/ACME on top.

## Topology

| Namespace | Runs on | Front door | Contents |
|---|---|---|---|
| `hugmesh-pki` | pki Pi (control-plane) | `hugmesh-pki-gateway` (`id.hugmesh.net`) | Casdoor (Google + admin login), Cassandra, headscale/auth |
| `hugmesh-backend` | backend Pis | `hugmesh-be-gateway` (`api.` / `matrix.` / `mastodon.`) | tuwunel (Matrix), Akkoma (fediverse), Spring APIs (incl. `hugmesh-federation-api` module-federation registry at `/api/federation/**`), DBs |
| `hugmesh-frontend` | frontend Pis | `hugmesh-fe-gateway` (`hugmesh.net`) | hugmesh.net Angular host + social-ui micro-frontends + remote-fragment fleet (DB-hosted federation fragment bundles at `/_fragments/**`) |
| `hugmesh-games` | x86_64 GPU worker | (internal) | hugmesh.games (Mesa/Vulkan via `/dev/dri`) |
| `devops` | x86_64 worker | (internal) | ArgoCD GitOps engine (`ARGOCD_NS` defaults to `devops`; `bootstrap.sh` pins every ArgoCD workload to amd64) |

Optional services create further namespaces, for example `hugmesh-forum`,
`hugmesh-inference`, `hugmesh-owncast` and `hugmesh-tube`.

The Kubernetes control plane is the **pki Pi**; the x86_64 host joins as a GPU
worker and is where ArgoCD + games are scheduled (via node labels).

## The gateway pattern (`charts/hugmesh-gateway`)

One Helm chart, deployed three times. Each release runs the same
`hugmesh/gateway` image differentiated by `SPRING_APPLICATION_NAME`
(`hugmesh-pki/be/fe-gateway`), validates the **internal Casdoor JWT**, and
appends `External-*` identity headers to downstream requests. Public paths
(`/api/auth`, `/api/login`, `/api/registration`) allow Google-federated sign-up;
everything else requires authentication. The gateway exposes **no external
login UI** — login is internal to Casdoor. Routes per release are rendered into
an `application-routes.yml` ConfigMap and loaded via
`SPRING_CONFIG_ADDITIONAL_LOCATION`.

## Vanity subdomains (`<username>.hugmesh.net`)

A user serves their **public** profile at `https://<username>.hugmesh.net`.
End-to-end the request path is:

```
<username>.hugmesh.net
   │  wildcard DNS  (manifests/lan-dns answers the whole brand zone in test;
   │                 Cloudflare wildcard + manifests/cloudflared in prod)
   ▼
backend ingress  (ingress-nginx)
   │  admitted because apps/20-gateway-fe.yaml ingress.extraHosts includes
   │  "*.hugmesh.net"
   ▼
hugmesh-fe-gateway   (charts/hugmesh-gateway, fe release)
   │  Host=*.hugmesh.net route (apps/20-gateway-fe.yaml, id: vanity-subdomain)
   │  SetPath=/api/federation/vanity, Host header preserved, forwarded DIRECT to
   │  federation-api (NOT via be-gateway — see "direct hop" below)
   ▼
hugmesh-federation-api   (GET /api/federation/vanity, public read / permitAll)
   resolves the username (= first DNS label of the preserved Host) to the user's
   PUBLIC profile-fragment descriptor (slug profile-<username>, kind=fragment,
   visibility=public) — or 404 if no such public fragment exists.
```

### Routing precedence (the load-bearing detail)

Spring Cloud Gateway matches routes **first-in-declared-order**, so ordering in
`apps/20-gateway-fe.yaml` is the whole game:

1. **Reserved service subdomains** (`id. api. matrix. mastodon. scale.
   headscale.`) are fronted by the **be-gateway**/pki-gateway ingresses +
   cloudflared and **never reach the fe-gateway**, so the wildcard route cannot
   capture them. The cloudflared `*.<domain>` rule in `manifests/cloudflared` is
   likewise ordered **after** the explicit reserved hostnames (cloudflared is
   first-match-top-down) and **before** the 404 catch-all. Defence-in-depth:
   federation-api's `VanityController` also refuses those reserved first-labels.
2. **The apex** `hugmesh.net` is **not** matched by `Host=*.<domain>` (the
   `*` requires ≥1 label), so it falls through to the `frontend-host` `Path=/**`
   catch-all (the Angular host front page).
3. **`<username>.<domain>`** matches the `vanity-subdomain` route, which is
   declared **after** the apex/path routes and **before** `frontend-host`, so a
   vanity host with no special path resolves to the profile instead of the front
   page.

### More than one brand domain (`vanityDomains`, hugmesh-generator#582)

The route's own `host` and the `extraHosts` entry are the **cluster domain's** wildcard.
A mesh that serves further brand domains lists them in the gateway chart's
`vanityDomains` (a helm parameter list on the fe-gateway Application,
`vanityDomains[0]=brandb.example`, …). For each entry the chart does both halves at once:

- the `vanity-subdomain` route (the one marked `vanity: true`) also matches
  `Host=*.<domain>` — one comma-separated predicate, the cluster domain's wildcard first,
  so precedence above is unchanged;
- the Ingress admits `*.<domain>` with the same backend as the cluster domain (the PoW
  shield included).

A brand domain that is a **subdomain** of the cluster domain needs an entry too:
`*.hugmesh.net` matches one label, so `alice.shop.hugmesh.net` is not covered by it.

What this does **not** do, said plainly:

- **Nothing writes `vanityDomains` yet.** It is never set in git, and no builder or
  reconciler reads the mesh manifest's `domains[]` into it. Until one does, the list is
  empty and every render is byte-identical to before.
- It does not admit the brand domain's **apex** (`brandb.example` itself) — that is the
  brand's front page, not a vanity subdomain.
- The **wildcard DNS** and the **cloudflared** rule are still the cluster domain's only
  (`manifests/lan-dns`, `manifests/cloudflared`): a brand domain needs its own entries
  there before a request can arrive at the Ingress at all.

`tests/scripts/test-gateway-vanity-domains.sh` renders the chart both ways with a real
`helm template` and removes each half in a staged copy to prove its checks notice.

**Username extraction:** the gateway does **not** parse the username. It preserves
the `Host` header and `SetPath`s to `/api/federation/vanity` (no `{username}`),
and federation-api's `VanityController.resolveByHost` takes the **first DNS label**
of the `Host` header as the username. (The canonical, tested contract is the path
form `GET /api/federation/vanity/{username}`; the host form rides on it.)

**Direct hop (no be-gateway):** the resolve is a **public read** — it *is* the
public profile, no JWT — and federation-api `permitAll`s `GET
/api/federation/vanity/**`. Routing via the be-gateway would interpose its auth
chain and 401 the anonymous request, so the wildcard route targets
`hugmesh-federation-api` directly.

### Cross-service flow: PUBLISH → RESOLVE → SERVE

The generator wires the **RESOLVE + routing** half; the other stages live in the
repos named below. Status on origin/main, 2026-10-07:

| Stage | What happens | Status |
|---|---|---|
| **Opt-in / source of truth** | A user sets `user_profile.visibility=public` + `vanity_subdomain_enabled=true` in **user-bff-api**. These two flags are the upstream gate that *governs whether the profile is published public*. | Exists (user-bff-api). |
| **PUBLISH** | On that save, user-bff-api publishes through federation-api: `ProfileService.save` calls `PUT /api/federation/vanity/{username}` when `visibility=public` and `vanity_subdomain_enabled=true`, and `DELETE /api/federation/vanity/{username}` otherwise. Federation-api owns the owner-scoped `federation_modules` row (`slug=profile-<username>`, `kind=fragment`, `visibility=public`). The sync is best-effort: a federation-api failure does not fail the profile save. | **Implemented** (user-bff-api `ProfileService`, federation-api `VanityController`). |
| **RESOLVE** | fe-gateway `Host=*.<domain>` route → federation-api `GET /api/federation/vanity` returns the public fragment descriptor (`slug`, `remoteEntryUrl`, `exposedModule`, `contentHash`, the `/_fragments/<slug>/<hash>/` static path) iff `visibility=public` (+ enabled + circuit closed); else 404. **Public-only is double-enforced** (DB finder filters `visibility=public`, and the service re-asserts), so an internal/disabled/kill-switched fragment can never leak. | **Implemented this pass** (federation-api PR) + the routing here. |
| **SERVE** | The `hugmesh-remote-fragment` fleet (apps/41-remote-fragment.yaml) already syncs every `kind=fragment` module in the manifest to `/_fragments/<slug>/<contentHash>/` and nginx-serves it; the fe-gateway already routes `/_fragments/**`. So the fragment bytes are served once its `federation_modules` row exists (once PUBLISH runs). | Substrate **exists**. The vanity **host shell page** (the Angular shell that `loadRemoteModule`s the fragment's `remoteEntry.json` and renders the profile under the bare vanity host) is a **frontend follow-up**: a search of `hugmesh-host-shell` on origin/main for "vanity" finds nothing. |

### Gate: source of truth

- **user-bff-api** (`visibility=public` + `vanity_subdomain_enabled=true`) is the
  **upstream** gate — it decides whether the profile gets published as a public
  `federation_modules` row.
- **federation-api** is the **last-line** gate — it serves the resolve **only**
  when `federation_modules.visibility='public'` (never internal). Both gates must
  agree; federation is public-only by construction.

### Shared gateway `PUBLIC_PATHS` (a THIRD repo) — done

The shared gateway image (`hugmesh-gateway` repo) ends every security chain with
`anyExchange().authenticated()` and permits only a hardcoded `PUBLIC_PATHS`
allowlist. That allowlist now includes `/api/federation/vanity` and
`/api/federation/vanity/**` (`SecurityConfig`), and `CanonicalSeed` carries
matching `PUBLIC` rows, so the fe-gateway no longer 401s an anonymous vanity
request before it proxies. The generator side (wildcard DNS, fe-gateway ingress
wildcard host, the ordered `Host=*.<domain>` route to federation-api, the cloudflared
wildcard rule) renders clean.

## AI-cloak / media poisoning (`manifests/media-poisoner`, OPTIONAL x86/GPU)

`hugmesh-media-poisoner` is the **optional** x86/GPU heavy-tier worker that
applies an AI-cloak / poison perturbation to image bytes **before** the homeserver
ingests them (*poison-before-ingest*). It is the compute half of the design; the
policy decision, the round-trip survival gate, and all honest UI copy live in
`hugmesh-user-bff-api`. The worker source skeleton (a small FastAPI service +
Dockerfile) ships under `manifests/media-poisoner/worker/`.

* **Flow.** The UI uploads to the BFF media-proxy (`/bff/user/media/upload`), not
  direct-to-homeserver. The BFF holds the bytes, calls the worker
  (`POST /poison`), then does the **real** homeserver upload of the poisoned bytes
  via the existing `akkoma-proxy` / `tuwunel-proxy` mTLS proxies. The worker
  **never** mounts the homeserver RWO PVCs (`akkoma-uploads` / `tuwunel-data` are
  `ReadWriteOnce`, already mounted by the homeserver pod) — it is pure
  byte-in/byte-out.
* **Scheduling.** Clones the `hugmesh-games` contract verbatim
  (`nodeSelector` `kubernetes.io/arch: amd64` + `hugmesh.net/compute: gpu`,
  vendor-agnostic GPU via the `/dev/dri` hostPath). The ArgoCD app
  (`apps/51-media-poisoner.yaml`) is **MANUAL** (no `automated:` block) so an
  operator opts in only on a GPU-equipped cluster.
* **Lean fallback.** On a Pi5-only cluster the pod stays `Pending`, its
  `ClusterIP:8080` Service has **no Ready endpoints**, and the BFF's `/health`
  capability probe reports the heavy tier **absent** → `MEDIA_POISONING_FALLBACK_MODE`
  (default `warn_before_post`). Pure k8s protocol-probe availability — no
  Eureka/Config/Task. The `MEDIA_POISONING_*` env on the user-bff-api Deployment
  points at the worker Service and ships **disabled** (`MEDIA_POISONING_ENABLED=false`)
  until the BFF media-proxy is verified end-to-end.
* **Honesty + license.** Best-effort training-set hygiene, **not** a guarantee
  (removable by re-encode/downscale; already-federated copies and personal-client
  uploads are uncloseable). The shipped backend is a lean CPU perturbation; the GPU
  path uses the **open PyTorch reference** (PGD vs the Stable-Diffusion VAE/encoder),
  **never** the non-commercial SAND Lab Glaze/Nightshade binaries. The full
  Glaze/Nightshade integration is a documented follow-up in
  `manifests/media-poisoner/worker/README.md`.

## Layout

```
cluster/
├── app-of-apps.yaml        repo-recursing root Application (used only with HUGMESH_GITOPS_ROOT_RECURSE=1)
├── apps/                   one ArgoCD Application per workload
├── charts/hugmesh-gateway/   the gateway Helm chart (pki/be/fe)
├── manifests/              in-repo kustomize manifests (casdoor, apis, frontend, social-ui, games, media-poisoner)
├── namespaces/namespaces.yaml
└── bootstrap/bootstrap.sh  installs ArgoCD + applies the baked apps/ set one file at a time
```

## Bootstrapping

Automatic on the pki node when `provision.json` has
`hugmesh.gitops.enabled=true` **and** `kubernetes.bootstrap=true` (so the
control plane exists first). Otherwise run by hand after `kubeadm init`:

```bash
sudo KUBECONFIG=/etc/kubernetes/admin.conf \
     /var/lib/hugmesh/cluster/bootstrap/bootstrap.sh
```

Point ArgoCD at your own GitOps fork by exporting `HUGMESH_GITOPS_REPO` /
`HUGMESH_GITOPS_REV` before bootstrapping (the per-app `repoURL`s in
`apps/*.yaml` should then be edited to match).

## Secrets (Vault + USB)

Secrets are **not** committed here. They are generated by
[`scripts/gen-cluster-secrets.sh`](../../scripts/gen-cluster-secrets.sh) and
pushed to **HashiCorp Vault** (KV v2, mount `secret/`, base path `hugmesh/` —
the base segment is the brand slug). The **External Secrets Operator**
materializes the k8s Secrets the workloads already reference, via a
ClusterSecretStore **`hugmesh-vault`** (provider `vault`, token auth from the
`vault-token` Secret in `external-secrets`) and one ExternalSecret each
(refresh `1h`):

| Vault path (`secret/<brand>/…`) | → k8s Secret | Namespace |
|---|---|---|
| `casdoor` (`google_client_id`/`google_client_secret`) | `casdoor-google` (`clientId`/`clientSecret`) | `hugmesh-pki` |
| `casdoor` (`db_password_plain`) | `casdoor-db` (`username`=`casdoor`/`password`) | `hugmesh-pki` |
| `clickhouse` (`password`) | `clickhouse-auth` (`password`) | `hugmesh-backend`, `observability` |
| `uptrace` (`pg_password`/`project_token`) | `uptrace-auth` (`pg-password`/`project-token`) | `observability` |
| `harbor-robots` (`pull_name`/`pull_secret`) | `harbor-registry` (`.dockerconfigjson`) | `hugmesh-backend`, `hugmesh-frontend`, `hugmesh-games` |
| `harbor-robots` (`pull_name`/`pull_secret`) | `hugmesh-registry-pull` (`.dockerconfigjson`) — same cred, **different Secret name**: the Harbor chart is released into this namespace and already owns `harbor-registry` (its own `REGISTRY_HTTP_SECRET`, template `registry/registry-secret.yaml`) | `hugmesh-pki` |
| `harbor-robots` (`push_name`/`push_secret`) | `image-builder-registry` (`.dockerconfigjson`, **push**) | `hugmesh-image-builds` (opt-in) |
| `casdoor-apps` (`fragment-sync`) | `fragment-sync-casdoor` (`clientId`=`app-fragment-sync`/`clientSecret`) | `hugmesh-frontend` |
| `casdoor-apps` (`test-ingest`) | `test-ingest-casdoor` (`clientId`=`app-test-ingest`/`clientSecret`) | `hugmesh-backend` |
| `casdoor-apps` (`mod-delegate`) | `mod-delegate-casdoor` (`clientId`=`app-mod-delegate`/`clientSecret`) | `hugmesh-backend` |
| `casdoor-apps` (`revocation`) | `revocation-casdoor` (`clientId`=`app-revocation`/`clientSecret`) | `hugmesh-backend` |
| `casdoor-apps` (`instance-block`) | `tuwunel-instance-block-casdoor` (`clientId`=`app-instance-block`/`clientSecret`) | `hugmesh-backend` |

The table shows the first set only: `manifests/external-secrets/` holds many more
(108 `ExternalSecret` objects on origin/main, 2026-10-07).

The same materialized Secrets are also written to the KEYS stick at
`vault/secrets.json` (with `vault/token` for online sync), so `keys-provision`
can create them offline — **Vault first, USB fallback** — when Vault is
unreachable. The workload manifests keep their existing `secretKeyRef` usage
unchanged.

## Notes / TODO before production

- First-party images now pull from the in-cluster **Harbor** registry (see
  `apps/03a-harbor.yaml`; GitLab's own bundled registry no longer serves this)
  (`registry.hugmesh.net/hugmesh/<repo>:main`, set per app via kustomize
  `images:`) with the ESO-materialized `harbor-registry` imagePullSecret (renamed
  from `gitlab-registry`). This is now AUTOMATED, not an operator-pasted token: the
  `harbor-provision` PostSync Job (`apps/03b-harbor-provision.yaml` +
  `manifests/harbor/harbor-provision-job.yaml`) creates the Harbor project and a
  project-scoped **pull-only** robot account via Harbor's REST API and writes its
  one-time-revealed secret to Vault `hugmesh/harbor-robots`
  (`pull_name`/`pull_secret`) — Harbor never lets you re-read a robot secret once
  minted, so that Job captures it immediately. That Job **owns**
  `hugmesh/harbor-robots`: `scripts/gen-cluster-secrets.sh` does not write the
  path at all by default (a `vault kv put` REPLACES the KV-v2 document, and the
  Job skips on Harbor state, so a clobber there is permanent and silent — it
  shipped, and every imagePullSecret carried a dead token). `GITLAB_REGISTRY_TOKEN`
  remains only as a manual-override escape hatch for local/offline testing, and
  it now `kv patch`es in just the half it was given. Guarded by
  `tests/scripts/test-harbor-robots-ownership.sh`. Any app without a source repo
  yet stays `:dev` until built.
- The always-on in-cluster Kaniko build pipeline (`manifests/image-builder`, synced by
  `apps/60-image-builder.yaml`) PUSHES with a SEPARATE
  credential: the SAME `harbor-provision` Job also mints a project-scoped
  **push-only** robot account and writes it to Vault `hugmesh/harbor-robots`
  (`push_name`/`push_secret`). ESO materializes it as the `image-builder-registry`
  `.dockerconfigjson` the Kaniko Job mounts. It is distinct from the pull-scoped
  robot account above so the runtime pull secret can never push.
- Casdoor runs on the external `casdoor-pg` Postgres (`manifests/casdoor/pg.yaml`) with
  `casbin/casdoor:3.80.0`; its init Job seeds the OAuth2 apps and the Google provider
  from the `casdoor-google` Secret.
- Cassandra references an upstream chart; Akkoma + tuwunel are raw manifests
  (no official charts). tuwunel is pinned (`v1.7.0`). Akkoma runs
  `ghcr.io/hugmesh/hugmesh-akkoma`, which HugMesh builds from upstream source
  (`images/akkoma/`, released from the hugmesh-akkoma repository): upstream
  publishes no container image. Until its first release every Akkoma ref carries a
  marked placeholder digest and `akkoma` is DEFAULT-OFF;
  `tests/scripts/test-akkoma-image-pin.sh` holds both.
- `hugmesh-federation-api` (the module-federation registry / manifest + bundles API
  upstream of `admin-bff` and the `remote-fragment` sync fleet) stores fragment
  bundle bytes on a **filesystem RWO PVC** (`federation-bundles`, 5Gi), so it runs
  **single-replica** with `strategy: Recreate`. PRODUCTION: set
  `APP_BUNDLES_STORAGE=s3` + the `APP_BUNDLES_S3_*` env (MinIO/S3) and drop the PVC
  to run multi-replica; the `remote-fragment` fleet is already the scalable serving
  layer. Its DB (`federation-db`, Postgres in `hugmesh-backend`) takes its owner
  password from the ESO Secret `federation-db-auth` (Vault `secret/<brand>/federation-db`)
  and runs the app as the least-privilege `federation_app` role.
- Secrets are never committed here — they flow from Vault via ESO (or the USB
  KEYS fallback); see **Secrets (Vault + USB)** above.
