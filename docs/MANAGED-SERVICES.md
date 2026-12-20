# Managed backing services

Point an in-mesh **backing service** (a datastore or other infra the mesh normally runs
itself) at a **hosted cloud equivalent** (AWS or Azure) on a generated node image,
INSTEAD OF running it in-cluster. Self-hosted stays the default. Managed mode is an
opt-in setting that adds to the platform and removes nothing.

Registry: [`specs/cluster/backing-services.yaml`](../specs/cluster/backing-services.yaml)
(`kind: BackingServiceRegistry`) is the single declared source of truth. The
builder's `gate_backing_services()` is its executable twin.

## The #1 invariant — self-hosted is byte-identical

With **no** managed selection (empty `MANAGED_SERVICES`, no `--managed-service`
flag) every baked byte, consumer endpoint literal, ArgoCD app and ESO line is
EXACTLY today's mainline. `gate_backing_services()` returns at once on an empty
selection. The default self-hosted image does not change.

## How to select

Build-time, on the **x86** and **rpi5** node builders only (the two mesh-node
builders — client/standalone images have no cluster tree):

```sh
# env / brand.conf (WHITESPACE-separated id=endpoint tokens; commas are literal, so
# a kafka endpoint can be a comma-list of brokers):
MANAGED_SERVICES="kafka=msk-broker:9098 postgres-admin-bff=my.rds.amazonaws.com:5432"

# or the repeatable CLI flag (APPENDS to MANAGED_SERVICES):
build-x86-host-stage4.sh --role backend \
  --managed-service kafka=msk-broker:9098 \
  --managed-service postgres-admin-bff=my.rds.amazonaws.com:5432
```

For each selected id the build (a) prunes the in-mesh workload (its ArgoCD
Application + manifests dir), (b) repoints the consumer endpoint env value(s) at
`<endpoint>`, (c) keeps the ESO Secret names/Vault paths so the operator's hosted
creds flow through unchanged, and (d) bakes `/etc/hugmesh/backing-services.conf`
+ `README-MANAGED.md` into the image.

Fail-closed: an unknown id, a **tier-3** (docs-only) id, or a malformed/empty
endpoint **aborts the build** with the reason.

`endpoint` shape per id:

| id | endpoint form | example |
|---|---|---|
| `postgres-*` | `host:port` (dbName fixed) | `my.rds.amazonaws.com:5432` |
| `kafka` | `host:port[,host:port…]` | `b-1.msk:9098,b-2.msk:9098` |
| `clickhouse` | `https://host:port` or `host:port` | `https://xyz.clickhouse.cloud:8443` |
| `velero-objectstore` | `aws` (real S3) or an S3-compatible URL | `aws` |
| `federation-bundles` | `bucket` or `bucket@https://endpoint` | `snap-bundles` |
| `smtp` | `host:port` (also flows via `MAIL_*`) | `email-smtp.us-east-1.amazonaws.com:587` |

Optional companions (env / brand.conf): `MANAGED_VELERO_BUCKET`,
`MANAGED_VELERO_REGION`, `MANAGED_FEDERATION_BUNDLES_REGION`.

## Studio + ncurses surface (M2)

Both interactive front-ends select the same axis. Each composes the same
`--managed-service id=endpoint` the builders parse. The empty default (all
self-hosted) emits nothing, so an untouched surface is byte-identical.

* **Studio wizard** (`studio/hugmesh_studio/gui/pages/network.py`): the **Backing
  Services** group in the single services tree on the *Domain, Mesh, and Services*
  step (it was a separate "Managed backing services" section before the tree
  replaced it). Each tier-1/2 service has a *self-hosted (default) / managed* dropdown
  and an endpoint field that is live only while *managed* is picked. Tier-3 services
  are read-only with their blocker note, because the builder refuses them in v1. The
  group shows for cloud/mesh builds and is platform-gated to x86/rpi5 (`gate_widgets`,
  like `optional_services`). It saves and loads `ImageConfig.managed_services`
  (`dict[str,str]`, id to endpoint). Being an `ImageConfig` field, it rides the
  `IMAGE_SPEC_JSON` / `--config` batch and web spec channel with no extra work.
* **`ImageConfig.managed_services`** (`studio/hugmesh_studio/core/config.py`): scoped
  `_X86_RPI5` in the platform capability table. `to_cli_args()` emits one
  `--managed-service id=endpoint` per entry in sorted-id order (empty = no flag).
  `validate_identity()` fail-closes each id to the tier-1/2 set (a tier-3 id is
  REFUSED with its blocker) and shape-checks the endpoint (`host[:port]`/URL, no
  shell metacharacters). Every node talks to the same logical service, so this is a
  single-image field and NOT a per-node `WorklistEntry` axis. The base config's value
  deepcopies onto every materialized entry.
* **ncurses menu** (`scripts/build-menu.sh`): Options → **Managed backing services**
  (`managed_services_screen`). Per tier-1/2 service you pick self-hosted or managed
  and an endpoint. Tier-3 ids are shown but refused. The choice persists as the
  space-separated `OPT_MANAGED_SERVICES` (`id=endpoint` tokens, so a kafka broker list
  keeps its commas) via `save_conf`, and joins the build flags as a repeatable
  `--managed-service "id=endpoint"`, the way `OPT_SERVICES` composes
  `--optional-services`.

The **web worklist toggle** (admin-ui) that would show managed vs self-hosted state in
the browser is a **separate cross-repo follow-up** (admin-ui + admin-bff). It is not
part of this generator-side surface. See the SEAM GAP note at the bottom.

## Difficulty ranking (verbatim-honest, from recon)

| Service | AWS / Azure target | Difficulty | Blocking specifics | v1 |
|---|---|---|---|---|
| Velero object store | S3 / Blob | **Trivial** | already aws-plugin + INI creds; edit the BSL coordinates, seed `hugmesh/velero`; Azure = plugin initContainer swap | **coded** |
| SMTP | SES / ACS | **Trivial** | pure data change through `gen-cluster-secrets` `MAIL_*`; zero manifest edits | **coded** |
| Kafka | MSK / Event Hubs | Easy | 1 env value (`admin-bff-api`); TLS+SASL props added out of band (none today) | **coded** |
| ClickHouse | ClickHouse Cloud | Easy | 3 endpoint literals; no AWS/Azure first-party | **coded** |
| Per-service Postgres ×core | RDS / Azure DB Flexible | Medium | dual URL envs per consumer (R2DBC + Liquibase), delete DB apps, re-run role-split SQL out of band, TLS params + truststore CA, Casdoor `sslmode=disable` hardcode, Citus initdb (federation/route-access) incompatible w/ vanilla RDS | **coded** (5 BFF + casdoor-pg) |
| federation-bundles | S3 / Blob | Easy | `APP_BUNDLES_STORAGE=s3` flag already exists; add `APP_BUNDLES_S3_*` | **coded** |
| Vault KV + ESO | Secrets Manager / Key Vault | Medium | 1 ClusterSecretStore + about 80 remoteRef key renames + writer + provision.sh token-seeding removal | **docs-only** |
| Cassandra | Keyspaces / Cosmos-Cassandra | **Hard** | auth/TLS only in the dark hardening overlay; SigV4/port 9142; LWT/DC semantics; 5 consumers | **docs-only** |
| Harbor | ECR / ACR | **Hard** | registry host literal in ~30 kustomizations + dockerconfigjson + kaniko; robot-account Job has no analog; ECR 12h token expiry breaks static pull Secret; loses air-gap | **docs-only** |
| Vault PKI | ACM-PCA / Key Vault certs | **Hardest** | `VaultDynamicSecret` is Vault-only; about 30 `<app>-mtls` Secrets + 7 DB certs + rotation; USB-custody cluster-CA-import model has no managed analog | **docs-only** |

## Credentials custody

Managed creds are **operator-supplied only**. The generator NEVER mints a
managed-cloud credential, and creds are NEVER on argv or committed.

* **Postgres**: the hosted DB password lives at the SAME Vault path the minted value
  used (`secret/<brand>/<x>-db`, ESO Secret `<x>-db-auth` / `<x>-db-app-auth`). Seed
  it through the same env or keys file `gen-cluster-secrets.sh` already reads.
* **velero object store** (the recon found the mesh only ever wrote this path by
  hand): `gen-cluster-secrets.sh` now resolves `MANAGED_VELERO_ACCESS_KEY_ID` /
  `MANAGED_VELERO_SECRET_ACCESS_KEY` (env, then keys-file `managed.velero.access_key_id`
  / `.secret_access_key`, then blank). When both resolve it writes
  `secret/<brand>/velero` (online) and mirrors the materialized
  `velero-cloud-credentials` Secret (ns `velero`, key `cloud` = AWS INI) into the
  offline `secrets.json` (chmod 600). **Blank = disabled**: nothing is written, a blank
  never clobbers a manually seeded path, and velero stays dark. The same write also
  carries the kopia repo encryption password (`repo_password`, ESO Secret
  `velero-repo-credentials` key `repository-password`). It is minted when enabled and
  can be pinned with `MANAGED_VELERO_REPO_PASSWORD` / keys-file
  `managed.velero.repo_password`. Pin it before any re-provision, because rotating it
  strands existing repos (docs/CLOUD-BACKUPS.md "Kopia repository encryption").
* **SMTP (SES/ACS)**: reuse the existing `MAIL_*` path. Set `MAIL_HOST` to the SES/ACS
  submission endpoint, port 587, `MAIL_TLS=starttls`, and the SES SMTP user and
  password. Mail stays disabled until a real user and password resolve.
* **federation-bundles / kafka**: no static-key Secret. Federation bundles use the AWS
  default credential chain (IRSA / `AWS_ACCESS_KEY_ID` env / instance metadata); do NOT
  rely on the dead `app.bundles.s3.access-key` yml keys. Kafka is plaintext today. A
  TLS+SASL managed broker needs Spring Kafka security props added out of band.

## App-level config transport (the fleet trap — avoided)

Where an app must choose local or managed behaviour, it is **property-switched**
(`@ConditionalOnProperty` on an `app.*` key fed by an env var, `matchIfMissing=true` on
the self-hosted default). It is **never** a profile-named
`application-<x>.properties` under `SPRING_CONFIG_ADDITIONAL_LOCATION`. That directory
only ADDS a search path, and a profile-named file loads only when profile `<x>` is
active, so it fails **silently** (six services once shipped keystore passwords that
never loaded this way). The endpoint rewrite here only changes env VALUES already read
on the self-hosted path.

## Per-service runbooks (tier 1–2)

### velero-objectstore (S3 / Blob) — tier 1
1. Provision the bucket + an IAM user/role with the Velero S3 permissions.
2. Build with `--managed-service velero-objectstore=aws` (real S3, drops the
   in-cluster `s3Url`) or `=https://<s3-compatible-host>`; set
   `MANAGED_VELERO_BUCKET` / `MANAGED_VELERO_REGION` if not the defaults
   (`hugmesh-backups` / `us-east-1`).
3. Seed creds: `MANAGED_VELERO_ACCESS_KEY_ID=… MANAGED_VELERO_SECRET_ACCESS_KEY=…`
   before `gen-cluster-secrets.sh`.
4. **Azure**: swap the plugin initContainer in `apps/55-velero.yaml` to
   `velero-plugin-for-microsoft-azure` — **not coded in v1**, do it by hand.

### smtp (SES / ACS) — tier 1
No manifest edit. Set `MAIL_HOST/MAIL_PORT/MAIL_USER/MAIL_PASSWORD` (env or
keys-file) to the SES/ACS submission endpoint; `--managed-service smtp=host:port`
only records the choice in `backing-services.conf`. DKIM is platform-side.

### kafka (MSK / Event Hubs) — tier 2
`--managed-service kafka=<bootstrap-servers>` rewrites `SPRING_KAFKA_BOOTSTRAP_SERVERS`
in admin-bff and prunes `apps/35-analytics-kafka.yaml` + `manifests/analytics/kafka`.
The `analytics-discovery` DNS-floor Service is left (harmless). **Add Spring Kafka
`security.protocol`/`sasl.*` props out of band** for a TLS+SASL managed broker
(none exist today).

### clickhouse (ClickHouse Cloud) — tier 2
`--managed-service clickhouse=https://<host>:8443` rewrites admin-bff
`CLICKHOUSE_URL` (prefixes `https://` if you omit a scheme) and the uptrace
`ch.dsn` host, and prunes the analytics-clickhouse app + manifests. TLS delta:
plaintext 8123/9000 -> 8443/9440. The uptrace DSN keeps `sslmode=disable` unless
you edit it.

### Per-service Postgres (RDS / Azure DB Flexible) — tier 2
Coded ids: `postgres-admin-bff`, `postgres-user-bff`, `postgres-mod-bff`,
`postgres-forum-bff`, `postgres-wiki-bff`, `postgres-casdoor`. Each rewrites BOTH
`SPRING_R2DBC_URL` and `SPRING_LIQUIBASE_URL` (miss one and Liquibase or the
runtime pool silently targets the wrong host), deletes the DB Application +
manifests, and keeps the `<x>-db-auth` / `<x>-db-app-auth` ESO Secrets.
`postgres-casdoor` does NOT prune `apps/05-casdoor.yaml` (that IS the IdP) — it
flips `host`/`sslmode` inside the Casdoor `dataSourceName` string and drops the
bundled `pg.yaml`.

Out-of-band, per DB:
* Re-run `initdb/10-roles.sh` (owner + least-priv app role) against the managed DB.
* Add `?ssl=true&sslMode=require` to the URLs and trust the managed CA in each
  app's truststore (built by the keystore initContainers).
* **federation-db and route-access-db are NOT managed ids** — they ship
  `initdb/90-citus.sh` and vanilla RDS has no Citus (Azure Cosmos DB for PostgreSQL
  does). Documented, not coded.

### federation-bundles (S3) — tier 2
`--managed-service federation-bundles=<bucket>` (or `bucket@https://endpoint`)
flips `APP_BUNDLES_STORAGE=s3` and injects `APP_BUNDLES_S3_BUCKET/ENDPOINT/REGION`
into the federation-api deployment. Creds use the AWS default chain (IRSA/env).
ArgoCD renders federation-api from git, where those env vars do not exist, so the
builder also inserts a strategic-merge patch entry into the baked
`apps/29-federation-api.yaml` that sets all four. It is added only for this
selection, so the default Application and its render are unchanged. Pinned by
`tests/managed-services/test-managed-services-git-served.sh` section (E).

## Tier 3 — why not yet (docs only in v1)

The builder **refuses** `--managed-service` for these ids and dies with the
blocker. They are named in the registry so the inventory is complete.

* **vault-kv** (Secrets Manager / Key Vault): mechanical but broad — replace the one
  `ClusterSecretStore`, rewrite about 80 distinct `remoteRef.key` names (141 refs), re-point the
  `gen-cluster-secrets` writer, and drop the vault-token/vault-ca seeding for
  IRSA/workload-identity. Entangled with vault-pki (same server). A dedicated wave.
* **cassandra** (Keyspaces / Cosmos-Cassandra): auth/TLS knobs live only in the DARK
  `cassandra-hardening` overlay (today: no authenticator, plaintext 9042).
  Keyspaces/Cosmos mandate TLS + SigV4/service-user auth on 9142, unwired on the
  live path. Local-DC name, keyspace auto-creation and LWT/consistency semantics
  need app-level verification across 3 consumers.
* **harbor** (ECR / ACR): the registry HOST is a literal in ~30 kustomizations + the
  dockerconfigjson template + the kaniko template; the robot-account provisioning
  Job has no ECR/ACR analog; ECR's 12h token expiry breaks the static
  dockerconfigjson pull-secret (needs a credential-helper/IRSA refresher); loses the
  in-cluster air-gap posture the tree is built around.
* **vault-pki** (ACM-PCA / Key Vault certs): the hardest. `VaultDynamicSecret` is a
  Vault-only ESO generator; ACM-PCA / Key Vault certs have no drop-in "POST issue
  role -> cert+key via ESO". Needs a cert-manager re-architecture keeping every
  `<app>-mtls` Secret name/key. The USB-custody cluster-CA-import model (USB CA ==
  truststore anchor == pki_int signer) has NO managed analog.

## Local stack (validation only)

`tests/stack/compose.local.yaml` exposes `${MANAGED_*:-in-stack-default}` seams on
the DB consumers that exist in compose (admin-bff, forum-bff, wiki-bff), threaded
from `Makefile` `STACK_ENV`. UNSET = byte-identical in-stack default. The compose
stack has no Kafka/ClickHouse/MinIO container to replace, so local managed mode is
**DB-endpoint validation only** — image-time managed mode is the real thing.

```sh
make stack-up MANAGED_ADMIN_BFF_R2DBC_URL='r2dbc:postgresql://my.rds:5432/adminbff' \
              MANAGED_ADMIN_BFF_LIQUIBASE_URL='jdbc:postgresql://my.rds:5432/adminbff'
```

## Known SEAM GAP (read side / admin plane)

A future web management surface (admin-bff / admin-ui) would read installed vs managed
state from the per-brand `hugmesh-installed-services-<domainSlug>` ConfigMap. **The
generator never emits it.** It emits only the singular `installed-services` in
`hugmesh-policy`, so the admin-bff per-brand filter always falls back to the full
catalog. (Admin-bff reads the per-brand map today only for the cloud-backup menu, in
`ConfigMapRunningServiceProvider`.) A web "backing-services" surface must either emit
the per-brand ConfigMap or point the provider at the policy ConfigMap. **Do not depend
on the per-brand ConfigMap existing.** This is a cross-repo lane (admin-bff-api +
admin-ui), separate from the generator-side work.
