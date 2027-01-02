# Run the ENTIRE HugMesh stack locally (docker-compose)

This brings up the **whole HugMesh platform on one x86_64 machine** with
docker-compose. It **builds every first-party service from its cloned repo**:
the three gateways, the Spring backends (federation, actions and the
admin / mod / user / forum / wiki / owncast / tube / character-forge BFFs),
the static fragment fleet, and every Angular remote + the host — plus the
datastores (nine Postgres databases, Cassandra) and Casdoor.

It works on **Linux** (`make stack-up`) and on **Docker Desktop for Windows**
(`scripts/stack-up.ps1`), for both **ENV=test** and **ENV=prod** build modes.

This is the dev "everything on my laptop" path. It is **not** the production
deployment, which is the k8s cluster in `specs/cluster/` driven by ArgoCD. The
compose topology translates those manifests faithfully to compose DNS.

---

## This page in one picture

This is the "everything on my laptop" way to run HugMesh. Every service runs in Docker on
one x86_64 computer. There are no images to build for real machines and nothing to flash.
It is for trying HugMesh out and for developing it; a real mesh runs on a cluster instead.

```mermaid
flowchart TB
  pre["✅ Check the prerequisites<br/>(Docker, Compose v2, buildx)"] --> boot["🐳 First time only:<br/>make stack-m2-bootstrap"]
  boot --> up["🐳 make stack-up<br/>builds and starts every service"]
  up --> seed["🐳 make stack-seed<br/>creates sign-in, roles<br/>and test accounts"]
  seed --> open["👤 Open http://localhost:8088<br/>and sign in"]
```

What `make stack-up` starts, grouped by job:

```mermaid
flowchart LR
  door["🚪 Front door:<br/>gateways"] --> uis["🧩 Web pages<br/>(host shell, every<br/>service's screens)"]
  door --> bffs["🧩 Each service's<br/>server (BFF): admin,<br/>moderator, user, forum,<br/>wiki, video…"]
  bffs --> data["🗄️ Data: 9 Postgres<br/>databases and<br/>Cassandra"]
  door --> signin["👤 Sign-in (Casdoor)"]
```

The first `stack-up` builds every service from its source, which takes a while. Later
runs reuse what was built.

## Prerequisites

- **Docker** with **Compose v2** (`docker compose version` ≥ v2). Docker Desktop
  on Windows includes it; on Linux install `docker-compose-plugin`.
- **BuildKit / buildx** visible **in the environment you run `make` from**.
  Several service Dockerfiles use BuildKit syntax (`# syntax=docker/dockerfile:1.7`
  + `RUN --mount=type=secret`). The Makefile exports `DOCKER_BUILDKIT=1`, but the
  buildx CLI plugin is often installed **per-user** (`~/.docker/cli-plugins`). A
  `sudo`/systemd/other-`HOME` invocation then falls back to the legacy builder
  without a word and dies with opaque Dockerfile parse errors. `docker buildx version`
  must work as the invoking user.
- **A cold build** (no `hugmesh-local-*` images yet, e.g. a fresh box or a
  wiped docker data-root) also needs the org maven libraries. By default they come from
  the published GitHub Packages and need `PACKAGES_READ_TOKEN` (a classic `read:packages`
  token) in the environment; to build them from source instead, run **`make
  stack-m2-bootstrap` once first** and pass `JAVA_LIBS=source` (see "Cold builds" below).
- **x86_64 / amd64.** First-party images are amd64 (Temurin JRE, node-alpine,
  nginx). Apple Silicon / arm64 would need emulation, which is out of scope.
- **GitHub access OR internal VPN**, so the repos can be cloned. Either:
  - `gh auth login` (GitHub CLI logged in), or
  - a git credential helper / token (`GH_TOKEN` / `GITHUB_TOKEN`), or
  - the VPN + the internal mirror (`GIT_BASE=https://gitlab.hugmesh.net/hugmesh`).
- **Resources:** the default profile set is 43 compose services, two of them
  one-shot init jobs (`docker compose config --services`): JVM and nginx services,
  nine Postgres databases (one per service plus Casdoor's), Cassandra, Casdoor.
  Budget **~8 GB RAM** for the core and **~12–16 GB** with `SOCIAL=1`
  (tuwunel + the full Mastodon tier). The first build compiles several Maven + Angular
  projects and is **slow** (tens of minutes, network-bound).

---

## Linux — `make stack-up`

```bash
make stack-up                 # ENV=test (default): clone -> build -> up -d
make stack-seed               # REQUIRED for real SSO login: seed Casdoor (org+roles+app-user-bff+personas)
make stack-logs               # tail logs
make stack-ps                 # container status
make stack-down               # stop + drop volumes
```

What `make stack-up` does:

1. **`stack-clone`** — `scripts/clone-all-repos.sh` clones/updates every repo into
   `./.stack-src` (idempotent: pulls if already present).
2. **build** — `docker compose -f tests/stack/compose.local.yaml build` builds each
   service from `./.stack-src/<repo>`.
3. **up** — `docker compose ... up -d`.

`make stack-up` alone seeds **no** personas, so sign-in fails until you
also run `make stack-seed` (`tests/stack/seed-e2e.sh`). It creates the org,
roles and personas behind every login, and it is a **required** follow-up step
(see "Seeding the e2e fixtures" below).

Then open **http://localhost:8088** (the fe-gateway front door), or its HTTPS
twin **https://localhost:8488**, and sign in at the **native login form**
(`/login`). The browser POSTs credentials to `/bff/login` and never touches
Casdoor. Both doors serve the identical platform in ENV=test *and* ENV=prod:
the `https-front` nginx terminator proxies everything to the same fe-gateway,
using a **per-machine** CA + leaf that `make stack-certs` mints automatically
on first `stack-up` (gitignored under `tests/stack/.tls-front/`). Import
`tests/stack/.tls-front/ca.crt` into your browser for a green lock, or accept the
self-signed warning. `rm -rf tests/stack/.tls-front` re-mints.

Casdoor is still published at **http://localhost:8000** in this dev stack, but
ONLY as an admin/seed convenience (the `seed-e2e.sh` provisioning transport). It is
**not** part of the login path and has no browser-facing role. In the cluster
Casdoor gets no public ingress at all.

Useful overrides:

```bash
make stack-up SOCIAL=1                       # also bring up tuwunel + Mastodon
make stack-up PHPBB=                         # leave phpBB out (the forum can then hold no posts)
make stack-up WIKI_OFFLINE=0                 # leave the offline wiki reader out
make stack-up AKKOMA=1                       # also bring up Akkoma (alt fediverse)
make stack-up SOCIAL=1 AKKOMA=1              # Mastodon AND Akkoma side by side
make stack-up STACK_NO_CLONE=1               # build .stack-src AS-IS (see below)
make stack-up PUBLIC_HOST_PORT=9090          # publish the front door elsewhere
make stack-up PUBLIC_HTTPS_PORT=9443         # publish the HTTPS front door elsewhere
make stack-up STACK_SRC=/srv/snap-src        # clone/build from a different dir
make stack-clone GIT_BASE=https://gitlab.hugmesh.net/hugmesh  # VPN mirror
make stack-up ENV=prod CASDOOR_ISSUER=https://id.hugmesh.net     # prod mode
```

---

## Where the Java libraries come from — `JAVA_LIBS`

`JAVA_LIBS=packages` is the **default** (operator decision 27, #347): the Java services
resolve `net.hugmesh:hugmesh-parent/-commons/-auth-core/-build-config` from their published
GitHub Packages. `tests/stack/compose.packages.yaml` mounts the BuildKit secret
`packages_read_token` into each service's build; the token is `PACKAGES_READ_TOKEN` from your
environment (never printed, never written to a file). `make stack-build` refuses to start
without it and says so before any image builds.

`JAVA_LIBS=source` is the opt-in: build the libraries from source into the local registry
(next section) and use that instead, e.g. `make stack-build JAVA_LIBS=source`. The same
choice is offered in the Studio (`--java-libs {packages,source}` on the local-mesh CLI).

## Cold builds — `make stack-m2-bootstrap` (private maven artifacts)

Every Java service (the BFFs, `federation-api`, `remote-fragment`, the three gateways,
`hugmesh-api`) resolves org-PRIVATE maven artifacts (`net.hugmesh:hugmesh-parent/-commons/-auth-core/
-build-config`) at **image-build** time via a `settings.xml` (committed in the BFFs,
`federation-api` and `remote-fragment`; injected by `scripts/patch-stack-src.sh`
for the three gateways and `hugmesh-api`, which ship none)
(`${env.CI_API_V4_URL}/groups/${env.GITLAB_GROUP_ID}/-/packages/maven` — the
GitLab group registry, unreachable off the VPN). While the built
`hugmesh-local-*` images exist locally you never notice; on a **cold build**
(fresh box, wiped docker data-root) `docker compose build` fails resolving them.

```bash
make stack-m2-bootstrap   # once (idempotent)
make stack-up             # now auto-wires the local registry into the build
```

What it does (`tests/stack/m2-bootstrap.sh`, everything built from SOURCE, nothing
vendored):

1. Clones the four library repos at **pinned commits** into
   `~/.cache/hugmesh-stack-maven/src`, then `mvn install`s them into
   `~/.cache/hugmesh-stack-maven/m2` using the official `maven` Docker image
   (no host JDK/maven needed). The repos carry no git tags, and each SHA's
   `pom.xml` is exactly the version the services require. Today that is
   `hugmesh-build-config` **0.5.0**, `hugmesh-parent` **2.8.0**,
   `hugmesh-commons` **2.1.0**, and **three** `hugmesh-auth-core` pins:
   **2.5.1** (the one coordinate the org release chain publishes; both BFFs move to it),
   **2.4.2** (user-bff) and **2.5.0** (admin-bff). The last two stay until both
   consumers' mains name 2.5.1. The consumers have separate release cadences, so a
   cold build against an older consumer pom needs its jar in the local registry.
   ⚠️ auth-core has been re-cut four times under a released coordinate
   (2.4.0 → 2.4.1 → 2.4.2 → 2.5.0), so read
   [`tests/stack/m2-bootstrap.sh`](../tests/stack/m2-bootstrap.sh), the
   authoritative pin, rather than this sentence. Cached artifacts are skipped:
   no re-clone, no re-build.
2. Serves that m2 repo from a tiny static registry **container**
   (`hugmesh-m2-registry`, busybox httpd) shaped like the GitLab group
   registry URL. It must be a container: on some hosts, host-published ports are
   NOT reachable from `docker build` containers, so the build reaches it by its
   docker-bridge IP.
3. Writes `tests/stack/.m2-registry.env` (gitignored). Whenever that file
   exists, `make stack-up`/`stack-build` auto-include the committed override
   `tests/stack/compose.m2-local.yaml`, threading `CI_API_V4_URL`/
   `GITLAB_GROUP_ID` as build args into every Java service. No token is needed:
   the Dockerfiles' `ci_job_token` secret mount is optional-guarded and the
   static registry ignores auth headers.

Two committed companions make the resolution actually work:

- the Makefile exports `DOCKER_BUILDKIT=1` on every stack compose call (the
  Dockerfiles use BuildKit secret mounts), and
- `scripts/clone-all-repos.sh` runs `scripts/patch-stack-src.sh` after every
  clone/update, the general post-clone patch pass. Its current patch injects a
  `maven-default-http-blocker` mirror override into each consumer repo's
  `settings.xml` (idempotent, marker-scoped). Maven 3.9's bundled
  settings block ALL external `http://` repositories, and the local registry is
  plain HTTP by design.

The registry container survives reboots (`--restart unless-stopped`), but its
bridge IP can change when docker restarts. `make stack-up` and `make stack-build`
notice a stale `.m2-registry.env` (or a missing pinned artifact) and re-run
`stack-m2-bootstrap` themselves; it is cheap and refreshes the file. Remove it with
`docker rm -f hugmesh-m2-registry` once your images are built.

---

## Windows (Docker Desktop) — `scripts/stack-up.ps1`

`make` and `bash` are usually absent on Windows, so a **PowerShell** wrapper does
the same clone → build → run. It needs **only Docker Desktop**. Cloning runs inside
a throwaway `alpine/git` container (the "bootstrap" path), so you need no host git
either. Pass a token for private repos.

```powershell
# From the repo root, in PowerShell:
pwsh -File scripts\stack-up.ps1 -GhToken ghp_yourtoken         # ENV=test (default)
pwsh -File scripts\stack-up.ps1 -GhToken ghp_yourtoken -Social # + tuwunel/Mastodon
pwsh -File scripts\stack-up.ps1 -Env prod -CasdoorIssuer https://id.hugmesh.net
pwsh -File scripts\stack-up.ps1 -Down                          # tear down (-v)
```

On the VPN you can skip the token and point at the mirror:

```powershell
pwsh -File scripts\stack-up.ps1 -GitBase https://gitlab.hugmesh.net/hugmesh
```

If you have git on Windows and prefer it to the container clone, add
`-UseHostGit`.

### One-liner without the script (Docker-only)

With *only* Docker (no PowerShell script), clone via the
same bootstrap container, then drive compose directly. From the repo root
(`cmd`/`pwsh`):

```bat
docker run --rm -v "%cd%\scripts:/scripts:ro" -v "%cd%\.stack-src:/stack-src" ^
  -e STACK_SRC=/stack-src -e GIT_BASE=https://github.com/hugmesh ^
  -e USE_GH=0 -e GH_TOKEN=%GH_TOKEN% alpine/git:latest sh /scripts/clone-all-repos.sh

set STACK_SRC=../../.stack-src
set CASDOOR_ISSUER_URI=http://localhost:8000
set PUBLIC_HOST_PORT=8088
docker compose -f tests\stack\compose.local.yaml build
docker compose -f tests\stack\compose.local.yaml up -d
```

`tests\stack\.env` holds the route-access-db owner password
(`ROUTE_ACCESS_DB_PASSWORD=<random hex>`); it is gitignored and per checkout, and compose
loads it by itself for `-f tests\stack\compose.local.yaml`. `scripts/stack-up.ps1` and
`bash tests/stack/gen-route-access-env.sh` write that one key (any other line you keep in
the file stays). Run one of them before the first hand-run `up`: without the key `up`
stops with `service "route-access-env-check" didn't complete successfully: exit 1`
(see "Without the key, `up` refuses" below). If you add `--env-file <other>` to a
compose call, also pass `--env-file tests\stack\.env`: compose skips `.env` once any
`--env-file` is given.

### Windows gotchas (handled)

- **CRLF:** `.gitattributes` forces **LF** on all `*.sh` / `*.yaml` / `*.conf` /
  `Dockerfile*`, so the shell scripts and gateway route configs work inside the
  Linux containers even on a Windows checkout. PowerShell stays CRLF.
- **Path separators:** compose `build.context` paths are **relative** posix paths
  (`../.stack-src/<repo>`), and `STACK_SRC` is passed as `../.stack-src`, so the engine
  resolves them identically on both OSes. Bind mounts use compose-relative paths.
- **Credential passing:** the GitHub token goes into the bootstrap container as an
  **env var**. It is never baked into an image or committed.

---

## ENV = test vs prod

The same `ENV=test|prod` knob the image build uses (see `docs/LOCAL-TESTING.md`)
selects the identity issuer the whole stack trusts:

| | `test` (default) | `prod` |
|---|---|---|
| Casdoor issuer (`CASDOOR_ISSUER_URI`) | `http://localhost:8000` (the local Casdoor) | the **real** issuer. `make` derives `https://id.<DOMAIN>` (`id.hugmesh.net` when `DOMAIN` is unset); `CASDOOR_ISSUER=…` overrides it |
| creds | **dev placeholders** (committed: `gateway`/`federation`/`adminbff` DB passwords, dev Casdoor client ids) | **real** — sourced from **your env / the keys USB**, NOT committed |
| domain-ish env (host MATRIX_URL/MASTODON_URL) | `http://localhost:…` | real `https://…` domain |

**Casdoor follows the issuer.** Under `ENV=prod` the local Casdoor stamps the same issuer
the services require (`https://id.<DOMAIN>`: its `origin` reads `CASDOOR_ISSUER_URI`, the
variable the Makefile hands every service). It used to stay `http://localhost:8000`, so sign-in
answered 200 and every authenticated call then returned 401 (`The iss claim is not valid`).
Guard: `tests/stack/test-casdoor-origin-follows-issuer.sh`. The issuer name still does not
resolve on this machine, so a browser cannot reach Casdoor itself in prod mode; the sign-in
form talks to the BFF, which does, in-network.

**Prod creds source:** `make stack-up ENV=prod` flips the issuer URL (and Casdoor's own). You
must inject the real Casdoor client secrets, DB passwords and social-tier secrets
at run time (e.g. `CASDOOR_ISSUER=…`, and edit
`tests/stack/.mastodon.env` / a Casdoor app for the fragment-sync + actions
machine accounts). Production proper is the k8s cluster (Vault + External Secrets,
`scripts/gen-cluster-secrets.sh`). This compose stack is a **dev convenience** and
ships only dev placeholders, so nothing secret is committed.

---

## Service URLs (default ports)

| URL | Service |
|---|---|
| http://localhost:8088 | **Front door** — fe-gateway (Angular host + remotes, /bff, /_fragments, /be) |
| https://localhost:8488 | **Front door (HTTPS)** — same fe-gateway via the `https-front` TLS terminator; per-machine CA at `tests/stack/.tls-front/ca.crt` (knob: `PUBLIC_HTTPS_PORT`) |
| http://localhost:8000 | Casdoor (OIDC identity) — **admin/seed transport only**, not the login path; the browser never uses it (in-cluster it has no public ingress). **Loopback only** (see below) |
| http://localhost:8008 | tuwunel / Matrix (only with `SOCIAL=1`). Loopback only |
| http://localhost:3000 | Mastodon web (only with `SOCIAL=1`). Loopback only |
| http://localhost:4000 | Mastodon streaming (only with `SOCIAL=1`). Loopback only |
| http://localhost:8081 | phpBB (on by default; `PHPBB=` leaves it out) — holds the forum's categories, topics and posts. Loopback only |
| http://localhost:4001 | Akkoma (only with `AKKOMA=1`) — alternative fediverse server. Loopback only |
| (not published) | Cassandra (gateway revocation list + URL registry) — reachable only inside the compose network as `cassandra:9042` |

**Only the front door is a LAN door.** Casdoor (`:8000`, and `BRAND_B`'s `:8001` and the
Studio's per-domain Casdoors on `:8001`+), tuwunel, Mastodon, phpBB and Akkoma are
published on `${STACK_BIND_ADDR:-127.0.0.1}`: unset, they answer on this machine only.
Until 2026-11-11 they were published on every interface while Casdoor's built-in admin
kept the upstream factory-default password, so any machine on the LAN could sign in to
the mesh's identity provider as its admin (NEW-15). `make stack-up STACK_BIND_ADDR=0.0.0.0`
is the explicit opt-in for LAN exposure; run `make stack-seed` first (it moves the admin
off the factory default, see "Casdoor admin password" below). Guards:
`tests/scripts/test-stack-idp-exposure.sh` and `tests/stack/test-stack-idp-exposure-live.sh`.

The fe-gateway routes (`tests/stack/gateway-routes/fe/`) fan out from the front
door to `/admin/**`, `/login/**`, `/social/**` (matrix/mastodon/forum/phpbb),
`/mod/**`, `/user/**`, `/api-docs/**`, `/wiki/**`, `/owncast/**`, `/tube/**`,
`/character-studio/**`, `/character-forge/**`, `/bff/**` (each of
admin/mod/user/forum/wiki/owncast/tube/character-forge-bff, then the admin-bff catch-all), `/_fragments/**` (fragment fleet), and `/be/**`
(the be-gateway → federation + actions). Of the platform services, only the fe-gateway
(and its `https-front` terminator) is published to the host; everything else is
internal compose DNS, exactly as in the cluster only the gateways are
ingress-exposed. Casdoor and the social tier publish ports as dev conveniences
(table above).

---

## Run the stack as a brand — `make stack-up BRAND=<name>`

`brands/<name>.yaml` (or `.conf`) describes a brand, and until now only the image builders read it:
`make stack-up BRAND=acme` brought up a mesh that still called itself HugMesh on `hugmesh.net`. It
now runs the stack as that brand:

```bash
make stack-up BRAND=acme            # title "Acme Arcade", domain acme.games (brands/acme.yaml)
make stack-up BRAND=example         # title "Example Corp", domain example.test
make stack-up BRAND=acme DOMAIN=mine.example   # your DOMAIN wins; the title and colours still apply
```

- **The name.** The profile's title (`title:` in a `.yaml`, `BRAND_TITLE=` in a `.conf`) is written
  as the header text of the stack's own look, `tests/stack/.theme.css`, which the shell and the
  sign-in page already read for the name they show. A `login_theme:` block (`primary`, `secondary`,
  `font`) in a `.yaml` colours it too.
- **The domain.** When you name no `DOMAIN`, it is the profile's first domain (`CLUSTER_DOMAIN=` in a
  `.conf`). It is what the door's certificate covers and, with `ENV=prod`, what the Casdoor issuer
  is built from (`https://id.<domain>`). The other `stack-*` goals (`stack-seed`, `stack-down`, ...)
  read the same profile so they agree on it, and never rewrite the look.
- **Only `stack-up` writes.** It replaces `tests/stack/.theme.css` (the Studio writes the same file
  from its own model). The file persists like any other: delete it to go back to the shipped look.
  A dry run (`make -n`) writes it too, as it does for the sample domains.
- **A profile is read, never run.** The reader takes `BRAND`, `BRAND_TITLE` and `CLUSTER_DOMAIN` off
  plain `NAME="value"` lines and nothing else, so `$(...)` or backticks in a title are text, not
  commands. A title is one line of at most 60 characters; a domain must be a DNS name; a bad colour
  or font is refused. Any of these stops `make` with the reason, and no file is written.
- **Not done:** the kind lane's own look (one per mesh) does not read a brand profile; a brand's
  images built by the generator carry the brand already. The pages say the name only with the
  host-shell and login-ui versions that read the theme's header text.

Where it lives: `studio/hugmesh_studio/core/brand_profile.py`, the `STACK_BRAND_*` block in the
`Makefile`. Guard: `studio/tests/test_brand_profile.py`.

## More than one domain on the local mesh — the sample domains

A local mesh always has a second name to sign in on. When `make stack-up` runs and no domain was
recorded (HugMesh Studio writes `tests/stack/.looks/by-host/` only for domains you added), it
seeds two:

| Name | Wordmark | Look |
|---|---|---|
| `acme.localhost` | Acme | green and amber |
| `example.localhost` | Example | violet and pink |

- **Reach them** at `https://acme.localhost:8488/` and `https://example.localhost:8488/` (the
  HTTPS door; port from `PUBLIC_HTTPS_PORT`). `.localhost` names resolve to this machine in
  every browser: no `/etc/hosts` edit, no root. `make view` also lists a row for each.
- **Sign in** with the same account on every domain: they are the superbrand's tenant
  (`default`), so the people and the admins are the same, and each domain is a name and a look.
  A domain with its own sign-in is a Studio-recorded one (`idp='own'`), not a sample.
- **The list.** The door serves the mesh's domains at `/hug-domains.json` (names and titles
  only, no-store, 404 when there is nothing to list) for a sign-in page to offer.
- **Tor.** With `TOR=1` and no `TOR_ONION_DOMAINS` of your own, each sample gets its own `.onion`
  (`acme=default example=default`), besides the mesh's own. Name your own list and that list is
  used as given. Recorded domains that ask for Tor get theirs as before.
- **Your own domains win.** Record a domain in the Studio and the samples are replaced by it;
  the Studio never leaves the samples beside your domains. `STACK_SAMPLE_DOMAINS=0 make stack-up`
  turns the samples off and removes the ones an earlier start left.
- **The certificate.** The door's leaf lists both names. A leaf minted before they existed is
  re-issued under the SAME CA (what a browser was told to trust does not change) by the next
  `make stack-certs`; `tests/stack/gen-certs.sh` refuses any extra name the CA would not vouch
  for (`SNAP_EXTRA_SANS`, only `*.localhost` and `*.<domain>` names).
- **The kind (DevOps) lane has them too.** `make kind-up` runs `make kind-domains` once the
  bootstrap succeeds (skip with `KIND_DOMAINS=0`; a failure there is reported and does not fail
  the bring-up). It reads the same `tests/stack/.looks/` folder (seeding the same two samples
  when nothing is recorded) and applies a small nginx **look door** to namespace
  `hugmesh-frontend`: it answers a stylesheet by Host and `/hug-domains.json`, and passes
  everything else to the fe-gateway, exactly like the Docker door. **Sign in** at
  `https://acme.localhost:8443/login/` and `https://example.localhost:8443/login/` (ingress-nginx's
  `:443`, mapped to 8443 by `kind-local.yaml`; accept the cluster's self-signed certificate). The
  same names answer on `http://…:8080` (no forced https redirect on these hosts) for the look
  and the list, but the session cookie is `Secure`, so sign in on https. Measured: the seeded
  `e2e-admin` signs in on `acme.localhost` and `/bff/session` answers 200 with roles `admin`,
  `user`. The
  mesh's own names (`hugmesh.net`, `*.hugmesh.net`) keep going straight to the gateway, except
  that `/hug-domains.json` is answered there too, so the sign-in page on the mesh's own name
  lists the other domains. `make kind-domains-status` probes every domain through the real
  ingress (https and http) and exits non-zero when one does not answer; `make kind-domains-down` removes exactly
  the objects labelled `hugmesh.net/local-domains=true`. These objects are applied by the
  script, not by ArgoCD: the domains are a local choice, like the Vault seeds the bootstrap writes.
  **Not done on kind:** a separate `.onion` per domain (`make kind-tor` still publishes one for
  the mesh), a certificate that covers the `.localhost` names (the ingress serves its own
  self-signed one), and a domain recorded
  in the Studio reaching the kind lane (it writes `.looks/` only on the Docker start; the kind
  script uses whatever that folder holds).

Where it lives: `studio/hugmesh_studio/core/look_serving.py` (`seed_samples`, `kind_bundle`),
`tests/stack/tls-front/default.conf` (`/hug-domains.json`), `tests/stack/gen-certs.sh`,
`scripts/kind-local-domains.sh` (kind). Guards: `studio/tests/test_look_kind_bundle.py`,
`tests/scripts/test-kind-local-domains.sh`.

**Menu position (per domain).** A domain's `menu_placement` (the Studio's Domain services page, row "Menu position", or
the `m` command in the text face, which cycles it) is `top` (the default and what an unset domain gets), `left`,
`right` or `bottom`. It rides in the same `by-host/<domain>/shell-options.json` as `{"menuPlacement": "left"}`; a
domain with only a non-default position gets the file too. The shell makes `left` and `right` a sidebar on wide
screens (a narrow screen keeps the collapsing top bar) and pins `bottom` under the page. The mesh's own domain has
no row: its shell is not served by Host.

**Public greeter (per domain).** A domain with `public_greeter` on (the Studio's Domain services
page, row "Public greeter", or the `g` command in the text face) gets `by-host/<domain>/shell-options.json`
with `{"publicGreeter": true}`; the front door answers `/assets/shell-options.json` from there by Host and
passes every other Host to the gateway, whose shell file has every option off. The shell
(hugmesh-host-shell, `shell-options.json`) then sends an anonymous visitor to `/welcome`, a page of the
public announcement cards with a Sign in link, instead of the sign-in page. Switching it off removes the
file. The mesh's own domain is not served by Host, so it has no row; the kind lane's door is not changed.

**Matrix extras on the kind lane.** Three small operator scripts, each with its own usage in its
header comment:
- `scripts/kind-matrix-name.sh {status|sync|set <name> --wipe|reset --wipe}` — what the kind
  lane's Matrix homeserver is called. A rename always needs `--wipe`: the name is baked into
  every account, room and key, so there is no in-place rename.
- `scripts/kind-default-room.sh {on [NAME]|off|sync|status}` — the cluster lane's switch for a
  public room every member auto-joins (tuwunel's `default_room`/`default_room_name`), the same
  setting the Studio GUI/TUI/CLI and the admin web editor read and write.
- `HS_HOST=hs.example.org scripts/kind-headscale.sh {up|token [ROLE] [NODE_NAME]|status}` — a
  tailnet control server on the kind lane, so a machine elsewhere can join the mesh and share its
  CPU/GPU with the backend and AI pools. `HS_HOST` needs its own Cloudflare tunnel hostname
  (`No TLS Verify`, `https://127.0.0.1:8443`) added by the operator.

## Blocked Matrix servers

With `SOCIAL=1`, tuwunel applies the server blocks set on the console's Federation page, and the
blocks moderators asked for and an admin approved, within about a minute and without a restart
(`tests/stack/matrix-blocks/run.sh`). A service that is down lifts nothing: the last known list stays.
Approved blocks need the machine sign-in `make stack-seed` creates; on a stack seeded before it
existed, run `make stack-seed` once. Watch it with `docker compose logs tuwunel | grep matrix-blocks`.

## The offline wiki reader — `WIKI_OFFLINE`

**On by default** (hugmesh-generator#1607). Each domain's published wiki pages are packed into
an offline copy, and members with the wiki role read it at **`/wiki/offline/`** at the front
door, also while the wiki's own services are down. `make stack-up WIKI_OFFLINE=0` leaves it out;
in the Studio it is the "Offline wiki reader" box on the Domain services step. It is the Docker
twin of the cluster's wiki-snapshot CronJob and reader pod (`manifests/wiki-kiwix`, the same `serve.sh`), three containers in
`tests/stack/compose.wiki-offline.yaml`:

| Container | What it does |
|---|---|
| `wiki-snapshot-init` | At every start: waits for the wiki's tables, gives the job its read-only database login (the cluster Job's SQL, `tests/stack/wiki-offline/db-role.sql`) with a new password, and hands the snapshots volume to the job. |
| `wiki-snapshot` | The snapshot job (`hugmesh-wiki-bff-api/snapshot`), every ten minutes on the clock. Each run asks the wiki database which domains are due: the nightly hour (03:00 UTC unless the admin console changes it), Rebuild now, a roll-back, or "after N publishes". |
| `wiki-offline` | One kiwix-serve per domain, each given only that domain's snapshot, behind nginx. A request's Host picks the domain, from the same `APP_TENANCY_HOSTS` map the gateways use; every other Host reads the mesh's own domain. It publishes no port: the fe-gateway's `/wiki/offline/**` route checks the wiki role first. |

Members can also download their domain's copy as one file at **`/wiki/offline/download`** (same
route, same wiki-role check), to read in a ZIM reader app such as Kiwix.

The admin console's **Offline wiki** page shows the last build and the kept snapshots, and has
Rebuild now, the schedule and roll-back. It also shows whether the reader serves the domain:
wiki-bff asks the reader's health port (`wiki-offline:8081`, which answers only
`/ready/<domain>`), and says "not running" when `WIKI_OFFLINE=0`. When no rebuild has worked for
48 hours (`APP_WIKI_OFFLINE_ALERT_AFTER_HOURS`) the page warns, and wiki-bff logs a
`[wiki-offline] ALERT` line every hour. Rebuild now starts within ten minutes. Before a domain's
first build, `/wiki/offline/` answers 503 for it, and so does every domain with `WIKI_OFFLINE=0`.
The job reads the in-stack `wiki-bff-db`: with `MANAGED_WIKI_BFF_R2DBC_URL` set it finds no pages.

## Start, stop and restart from the admin console — the control agent

The admin console's **Node and services** page (hugmesh-generator#1626) shows the Docker lane's
services and offers start, stop and restart for each. admin-bff never sees the Docker socket.
One small container, `hugmesh-control-agent` (`tests/stack/control-agent`), mounts it and
answers only those three verbs:

- only for the long-running services of **this** compose project: another mesh on the same
  machine is invisible to it, and one-shot jobs (the `*-init` containers) are listed but not
  controllable;
- the console's own path (admin-bff and its database, Casdoor, the gateways and the HTTPS front)
  can be restarted but not stopped, and the agent never controls itself;
- no create, exec, pull or remove, and nothing from a container's environment or mounts in its
  answers.

It publishes no port. It sits on the internal `control` network, which only admin-bff shares,
and mints a new bearer token at every start into the `control-agent-token` volume, which
admin-bff mounts read-only. On Podman or a rootless Docker, set `DOCKER_SOCKET` to that socket's
path. The guard is `tests/stack/test-control-agent.sh`.

## Alternative social backends — `PHPBB` / `AKKOMA`

Two third-party servers sit alongside the first-party stack, each behind its own
compose profile in `tests/stack/compose.alt-social.yaml` and independent of
`SOCIAL`. **phpBB is on by default**: the first-party forum keeps its categories,
topics and posts there. `make stack-up PHPBB=` leaves it out. Studio starts a new
mesh with it ticked; a saved mesh keeps what it recorded. **Akkoma is off by default**:

| Knob | Service | Alternative to | Port |
|---|---|---|---|
| `PHPBB=1` (default) | phpBB 3.3 + the `hugmesh/forumapi` extension | the first-party `hugmesh-forum-ui` + `hugmesh-forum-bff-api` | 8081, **and `/social/phpbb/` at the front door** |
| `AKKOMA=1` | Akkoma v3.20.0 | Mastodon (Akkoma is a Pleroma fork with the same ActivityPub + Mastodon-client API surface) | 4001 |

The fe-gateway also mounts phpBB at **`/social/phpbb/`**, a sibling of the
first-party `/social/forum/`, so you can compare the two at the same front door.
Auth gating is identical: `/social/forum/`, `/social/phpbb/`
and `/social/mastodon/` all return 401 unauthenticated. The phpBB route uses
`StripPrefix=2`, like the other `/social/*` routes: the image installs phpBB with
`script_path=/`, so the upstream expects paths rooted at `/`.

Akkoma is reachable on its published port only. The gateway does not route to it,
because unlike Mastodon it has no platform OAuth/BFF integration. Its
Mastodon-compatible API answers directly, e.g.
`curl http://localhost:4001/api/v1/instance`.

```bash
make stack-up                         # core platform + phpBB
make stack-up PHPBB=                  # core platform without it
make stack-up SOCIAL=1 AKKOMA=1       # Mastodon AND Akkoma together
```

Each gets its **own Postgres** rather than sharing `mastodon-db`. Akkoma needs
database-level extensions and phpBB owns its schema outright, so sharing would
couple two otherwise independent teardowns.

`make stack-down` / `stack-clean` pass **every** profile unconditionally, so
they reap these containers even when the `down` invocation does not repeat the
knob that started them.

### Packaging caveats (checked 2026-08-12) — read before copying this pattern

Unlike `mastodon`/`tuwunel`/`postgres`, which this stack pins to maintained
upstream images, **neither project publishes a usable first-party image**. The
upstream-image claims below were last checked on 2026-08-12. The phpBB build was
re-read against `hugmesh-forum-api` and `compose.alt-social.yaml` on 2026-10-07.

- **phpBB** — there is no official image on Docker Hub or ghcr;
  `github.com/phpbb/docker` is CI scaffolding pinned to PHP 5.4–7.0, and
  `bitnami/phpbb` 404s. The stack builds
  `${STACK_SRC}/hugmesh-forum-api` instead, the phpBB image the cluster deploys
  (`specs/cluster/manifests/forum/phpbb.yaml`): official phpBB 3.3 plus the
  `hugmesh/forumapi` headless extension. The extension matters. phpBB ships no
  REST API, and `hugmesh-forum-bff-api` can talk to nothing else; a vanilla
  board answers 401 on every `/api/v1/hugmesh/**` call. The entrypoint
  installs the schema once on an empty DB and enables the extension, so the
  profile comes up as a working forum. Dev-placeholder admin: `sysadmin` /
  `adminadmin` (from the extension repo's `docker/install-config.compose.yml`).
- **Akkoma** — upstream ships **no prebuilt image at all**; its own
  docker-compose builds from source via `docker-resources/build.sh`. A
  from-source Elixir build would add many minutes to a default-off option, so
  the compose file uses an actively-maintained **community mirror**
  (`teslamint/akkoma`) **pinned by digest**, not merely by tag, so the content
  is immutable even if the tag is force-pushed. That image is **unofficial**:
  fine for a local test lane, **not** a pattern to copy into `specs/cluster/`
  for a real deployment, where it should be replaced by a first-party build.

---

## Seeding the e2e fixtures — `tests/stack/seed-e2e.sh` (a.k.a. `make stack-seed`)

The UI e2e suites assume a set of personas, rooms and relationships exists. Since
PR #227 this is also **the required step that makes login work at all**.
A fresh compose Casdoor boots with no org, roles or personas, so without seeding
the native `/bff/login` form (or an e2e persona) has nothing to
authenticate against. Against a
**running** core stack (front door `http://localhost:8088`, Casdoor
`http://localhost:8000`, brought up by `make stack-up`), run:

```bash
make stack-seed                # core identity leg only (org+roles+app-user-bff+personas)
make stack-up SOCIAL=1 && make stack-seed SOCIAL=1   # + Matrix/Mastodon fixtures
```

(equivalently `SEED_CASDOOR_ONLY=1 tests/stack/seed-e2e.sh` / `tests/stack/seed-e2e.sh`
directly).

**Every `make stack-seed` starts a new run with a NEW e2e password.** The shared
persona password is a 32-character CSPRNG value minted at the start of each run
(`tests/stack/e2e-password.sh`, `e2e_password_start_run`) and written, mode 600,
to `${E2E_CREDENTIALS_FILE:-.e2e-credentials}` at the repo root. Everything later
in that run (`make stack-e2e`, `tests/e2e/run.sh`, the Playwright helpers) reads
that file and never mints. The seeder then **reconciles** every stored identity to
the new value: Casdoor personas through the apply hook's set-password, and the
tuwunel `e2e-mod`/`e2e-user` users (SOCIAL=1) by changing their own password from
one of the superseded values the file keeps in `E2E_PASSWORD_PREVIOUS`. A
persisted volume therefore does not 401 after a rotation. The run boundary is one
process per lane: `make stack-seed` (compose), `make kind-up` (kind), and
`make e2e` (QEMU, run mode only). Sub-seeders and consumers never rotate.

```bash
E2E_PASSWORD_KEEP=1 make stack-seed      # debugging: keep the file's current value
E2E_PASSWORD='…' make stack-seed         # explicit override: kept, never written to the file
```

`make e2e` runs the QEMU lane through plain `sudo`, which resets the environment,
so `E2E_PASSWORD_KEEP` / `E2E_PASSWORD` reach that lane only from a root shell or
through `sudo -E` / the containerized route (`docker run -e E2E_PASSWORD_KEEP=1 …`).

All lanes share the one file, so a run started in one lane (`make kind-up`,
`make e2e`) re-passwords the file that a still-running compose mesh was seeded
from. Re-run `make stack-seed`, which reconciles, or start the other run with
`E2E_PASSWORD_KEEP=1`. The Studio's saved-mesh **restore** passes
`E2E_PASSWORD_KEEP=1` itself. The Studio's **Add user** (and each domain's **Users** tab)
does not run the seeder at all: it creates the one account through Casdoor's admin API with
this checkout's `CASDOOR_ADMIN_PASSWORD`, so nothing else is re-passworded, and a later
`make stack-seed` keeps that account's roles (the seed manages only the personas it renders).

Once its Casdoor leg is verified (and again when it finishes), `make stack-seed`
writes a **seed stamp** beside the file, `.e2e-credentials.seeded` (mode 600): the
sha256 of the credentials file the identities now hold, a time and a stage, never a
password. It is valid only while that sha256 still matches the file. The Studio
reads it in two places. Its credentials check counts a terminal seed as a completed
seed, so it no longer warns that sign-in will 401. A saved mesh's warm **Start** lets
the record's saved copy follow a file that a completed seed reconciled the kept
volumes to. Without a matching stamp (another lane rotated the file, or the seed died
before its Casdoor leg), the warm start still puts the saved copy back. A seed run
with an explicit `E2E_PASSWORD` that the file does not hold removes the stamp.

It provisions (reusing `tests/qemu/seed-accounts.sh --roles` + its
Casdoor apply hook — the same machinery the cluster/pentest seeds use):

1. **The `app-user-bff` OAuth2 client** (`ensure_app()`): a confidential client
   mirroring the cluster's `reconcile_app` (authorization_code + refresh_token
   grants, JWT-Custom/RS256 with the roles+permissions token attributes gateway
   RBAC reads). A fresh compose Casdoor lacks this entirely. Without
   it, browser SSO login has no application to redirect to.
2. **Personas** (Casdoor org `hugmesh`): the standard matrix
   (`e2e-user`/`e2e-mod`/`e2e-admin`/…) **plus** `e2e-superadmin`, `e2e-banned`
   (ban = the **absence** of the platform access roles, seeded as the post-ban
   state) and the domain-locked pair (`e2e-*-domainlocked`; lock = the
   **presence** of the marker role). The compose Casdoor boots **empty**, so
   the script first creates the org + the `ROLE_*` objects, then applies users +
   role members and pre-mints per-persona JWTs into `tests/stack/.seed-e2e/jwt-cache`
   (usable as `SNAP_PREMINT_DIR`). The seed signs in as Casdoor's built-in admin with
   this checkout's generated password; see "Casdoor admin password" below.
3. **Matrix (tuwunel)**: users `e2e-mod` + `e2e-user`, registered from the
   host over the public CS-API (UIAA `m.login.registration_token`, with this stack's own
   `MATRIX_REGISTRATION_TOKEN` from `tests/stack/.env`; the homeserver creates no account
   without it); **public room X**
   (`#e2e-public-x:localhost`) and **invite-only room Y** (`#e2e-invite-y:localhost`,
   `e2e-user` invited; verified `join_rule=invite`).
4. **Mastodon**: accounts `e2e_usera` + `e2e_userb` (underscore, because Mastodon's
   username validator rejects hyphens); follower relationship
   **`e2e_userb` → `e2e_usera`**; **one pending moderation-queue item** (an
   unresolved report of `e2e_usera` filed by `e2e_userb`).

`make stack-seed` seeds registration **stage 1** (the Casdoor identity) only. Add
`SEED_COMPLETE_REGISTRATION=1` to run stage 2 (`POST /bff/register/complete`) too.
Without it you can sign in, but `GET /bff/session` reports
`registrationComplete=false` and every service route answers 403.

The script is **idempotent** (probe-before-create everywhere; safe to re-run)
and **fail-honest**. Every unmet dependency dies with a message naming it (which
service, which bring-up command). It never prints success for something it did
not verify.

### Casdoor admin password

casbin/casdoor gives its built-in admin (`built-in/admin`) a public factory-default
password when it starts on an empty database. The compose stack no longer keeps it:

- `tests/stack/gen-casdoor-admin-env.sh` mints one random value per checkout into the
  gitignored, `0600` `tests/stack/.env` as `CASDOOR_ADMIN_PASSWORD` (the first
  `make stack-seed` runs it). Read it with
  `bash tests/stack/gen-casdoor-admin-env.sh --read` to sign in to Casdoor's own UI.
- Every `make stack-seed` signs in with that value. When it does not work yet but the
  factory default still does (a fresh Casdoor volume, or a stack created before
  2026-11-11), the seed moves the admin onto it with `/api/set-password` and then
  proves the factory default is refused. A stack that is already moved costs one
  login and no write. This is the compose twin of the cluster's
  `manifests/casdoor/init-job.yaml` admin reconcile.
- `CASDOOR_ADMIN_PASS` exported in the shell wins over the file. The factory default
  is refused as a value.
- If neither value signs in (the file lost the key, or another checkout seeded this
  Casdoor), the seed stops and changes nothing: put the old value back in
  `tests/stack/.env`, or `make stack-down` (drops the data) for a fresh Casdoor.
- `tests/stack/derive-games-admin.sh` only reads the value; it never mints one.
- The key is kept by `make stack-down`: the next stack's fresh Casdoor is moved onto
  the same value by its first seed.
- The Studio's per-domain Casdoors (`:8001`+) are bound to loopback too, but nothing
  seeds their admin yet, so they still carry the factory default on this machine.

### What remains UNVERIFIABLE on compose (honest limitations)

- **Second tenant**: the standard compose stack runs a **single** Casdoor, so the
  `e2e-tenant2-user` persona / cross-tenant brand-wall scenarios cannot be modeled
  here. The script WARNs loudly (fatal with `SEED_STRICT=1`); set
  `CASDOOR_BRAND_B_URL` (e.g. the pentest two-brand profile) to seed it for real.
- **pleroma-admin-only verbs**: the compose social tier is **tuwunel + mainline
  Mastodon**. The Matrix half runs the same homeserver + image tag as the
  cluster payload (`ghcr.io/matrix-construct/tuwunel:v1.7.0`), though in
  LAN-test posture: open registration, federation off, no mTLS proxy. The
  cluster runs closed registration behind `tuwunel-proxy:4443`. The
  fediverse half is still Mastodon, not Akkoma. mod-bff actions wired to the
  pleroma-admin API (block/ban Akkoma leg: `PATCH /api/v1/pleroma/admin/users/
  deactivate`, `DELETE /api/v1/pleroma/admin/instances/{host}`) will 404 upstream.
  Suites must assert the bff's **honest DEGRADED envelope** here, never a fake
  success. The mod-bff **Matrix block leg is STUBBED BY DESIGN** everywhere:
  tuwunel has no general REST admin API (only the Synapse-compat
  `/_synapse/admin/v1/register` shared-secret shim), and moderation lives in the
  admin room. The leg returns an honest 202/STUBBED envelope, never "OK".
- **Domain-lock enforcement**: the Akkoma `ForceLocalForUsers` MRF + the egress
  backstop do not exist on mainline Mastodon/compose, so the non-federation specs
  (`tests/e2e/specs/19-23`) stay honestly **skipped** here (`SNAP_FEDERATION_PEER`
  / `SNAP_DOMAINLOCK_ENABLED` unset). The domain-locked **personas** are still
  seeded, so the UI surfaces (role badges, disabled+helptext controls) render.

---

## How it maps to the cluster

| compose service | image / build | k8s source |
|---|---|---|
| `hugmesh-{pki,be,fe}-gateway` | build `hugmesh-gateway` (×3, `SPRING_APPLICATION_NAME`) | `apps/20-gateway-*.yaml` + `charts/hugmesh-gateway` |
| `hugmesh-federation-api` | build `hugmesh-federation-api` | `manifests/federation-api` |
| `hugmesh-admin-bff-api` | build `hugmesh-admin-bff-api` | `manifests/admin-bff-api` |
| `hugmesh-mod-bff-api` / `-user-bff-api` | build the respective repos | `manifests/mod-bff-api` / `manifests/user-bff-api` |
| `hugmesh-forum-bff-api` / `-wiki-bff-api` / `-owncast-bff-api` / `-tube-bff-api` | build the respective repos (spring-bff archetype siblings of admin-bff/federation-api) | `manifests/forum-bff-api` / `wiki-bff-api` / (owncast + tube ship co-located in-cluster; no dedicated BFF manifest dir yet) |
| `hugmesh-character-forge-bff-api` | build `hugmesh-character-forge-bff-api` (spring-bff archetype sibling) | `manifests/character-forge-bff-api` |
| `hugmesh-api` | build `hugmesh-actions` | `manifests/hugmesh-apis` |
| `hugmesh-remote-fragment` | build `hugmesh-remote-fragment` (the SYNC image — writes bundles into the shared docroot; its `SERVER_PORT: 8081` listener is actuator-only and serves no bundle bytes) | `manifests/remote-fragment` (the pod's `sync` container) |
| `hugmesh-remote-fragment-web` | `nginxinc/nginx-unprivileged` serving the shared `remote-fragment-bundles` volume; **this is what the fe-gateway's `/_fragments/**` route targets**. Its nginx config is the cluster's own ConfigMap file, bind-mounted so the lanes cannot drift. | `manifests/remote-fragment` (the pod's `web` container + its `nginx.conf`) |
| `hugmesh-host-shell` (service name kept — the fe-gateway route target) | build `hugmesh-host-shell` | `manifests/frontend` |
| `hugmesh-{admin,mod,user,login,mastodon,matrix,forum}-ui`, `-api-docs` | build each UI repo | `manifests/social-ui` + the remote repos |
| `hugmesh-{wiki,owncast,tube}-ui` | build the respective repos | cluster serves these via the module-federation remote-fragment fleet, not a fixed gateway path; this compose stack adds a direct `/<slug>/**` route (mirroring mod-ui/user-ui) for local reachability + e2e |
| `hugmesh-character-studio-ui` | build `hugmesh-character-studio-ui` | `manifests/character-studio` (no dedicated BFF — talks to the existing BFFs over `/bff/**`) |
| `hugmesh-character-forge-ui` | build `hugmesh-character-forge-bff-api/frontend` (the Angular UI ships inside the BFF repo) | `manifests/character-forge` |
| `route-access-db` / `federation-db` / `admin-bff-db` | `postgres:16-alpine` | `manifests/route-access` / `federation-db` / `admin-bff-db` |
| `forum-bff-db` / `wiki-bff-db` / `owncast-bff-db` / `tube-bff-db` | `postgres:16-alpine` | `manifests/forum-bff-db` / `wiki-bff-db` / (owncast/tube: no dedicated DB manifest yet — pre-existing cluster-side gap) |
| `character-forge-bff-db` | `postgres:16-alpine` | `manifests/character-forge-bff-db` |
| `cassandra`, `casdoor`, `casdoor-db` | upstream images | `compose.real.yaml` (included) |
| `tuwunel`, `mastodon-*` | upstream images (`social` profile) | `compose.real.yaml` (included, opt-in) |

The gateway route tables in `tests/stack/gateway-routes/{pki,be,fe}/` are the
compose-DNS translation of the `routes:` in each `apps/20-gateway-*.yaml`.
`tests/scripts/test-fe-bff-route-lane-parity.sh` is the offline guard that keeps
the fe pair honest for the `/bff/**` surface: it simulates Spring Cloud Gateway's
first-match-wins ordering over BOTH tables and fails if the same path resolves to
a different BFF on each. The same guard also pins decision 60
(`APP_BFF_EXCHANGE_CACHE_TTL_MS: "0"` for admin-bff-api and mod-bff-api on both
lanes; the gateway's own mirror of that cache is
`tests/stack/test-gateway-auth-flag-parity.sh`'s).

### All five `/bff/{me,provision,register}/*` paths now resolve to user-bff (updated 2026-09-18)

Until 2026-09-17 the two fe route tables disagreed about five `/bff` paths. The
cluster sent them to **user-bff** (via `/bff/register/**`, `/bff/me/**`,
`/bff/provision/**`, all declared above its `/bff/**` admin catch-all). Compose
had no entry for any of them, so all five fell through to its own
`/bff/**` **admin-bff** catch-all. That split is why the compose e2e lane never
saw the cluster's 404s (hugmesh-generator#366).

Operator decision 40 (hugmesh-generator#347) aligned compose onto the cluster:
**all five, both lanes identical**. Two of the five, the `/bff/register/*`
pair, first had no user-bff handler and 404'd on BOTH lanes. That gap
closed on 2026-09-18 (hugmesh/hugmesh-user-bff-api#20, commit `dc34c8b`):

| path | before (compose) | after (compose + cluster) | served? |
|---|---|---|---|
| `GET /bff/me/namespaces` | admin-bff | **user-bff** | yes |
| `POST /bff/provision/matrix` | admin-bff | **user-bff** | yes |
| `POST /bff/provision/mastodon` | admin-bff | **user-bff** | yes |
| `POST /bff/register/google` | admin-bff | **user-bff** | yes (since #20) |
| `POST /bff/register/discord` | admin-bff | **user-bff** | yes (since #20) |

user-bff serves all five via `LegacyPathParityController`
(hugmesh/hugmesh-user-bff-api#15 @ `c3d24c4` for the first three;
hugmesh/hugmesh-user-bff-api#20 @ `dc34c8b` added the last two).
`SsoAuthController` still maps the exact path `/bff/register` only, which does
not collide with either. The FIVE table in `tests/scripts/test-fe-bff-route-lane-parity.sh`
asserts `has_handler=True` for every path, so a stale or `False` entry turns the
run red instead of only printing. That guard reads
only this repo's route tables, never user-bff's source. A **genuine** handler
removal in hugmesh-user-bff-api is caught over there, by its
`LegacyPathParityRegisterTest` and `SecurityConfigSsoPathRulesTest`, not by
this guard.

What you will notice on a local stack: nothing different from the
first three. All five behave the same way (seeded `ROLE_USER` in the
gateway's `CanonicalSeed`, so an unauthenticated `POST` is refused before it
reaches any BFF; a signed-in caller reaches a real handler on both register
paths, not a 404).

- **The QEMU seeder never goes through the front door.** `tests/qemu/seed-accounts.sh`
  calls `POST ${BFF}/bff/register/google` **directly at admin-bff on
  `127.0.0.1:8403`, with no gateway in the path**. Neither fe route table
  affects it: it was unaffected while the two paths 404'd and is unaffected now.
- **A stale `./.stack-src` breaks some or all five, depending how stale.** Compose
  builds user-bff from `${STACK_SRC:-./.stack-src}/hugmesh-user-bff-api`. A
  checkout pinned **before `c3d24c4`** has no `LegacyPathParityController` at
  all. `/bff/me/namespaces` and both `/bff/provision/*` 404 too, and
  admin-bff no longer catches them: admin-ui gets empty namespace grants, and
  every sign-in silently fails to provision (login-ui swallows the error). A
  checkout pinned **between `c3d24c4` and `dc34c8b`** has the controller but
  not yet the two register handlers. Only `/bff/register/google` and
  `/bff/register/discord` 404; the other three work. Re-run
  `scripts/clone-all-repos.sh` (`make stack-up` does) so `.stack-src`
  fast-forwards to `main`, then rebuild the `hugmesh-user-bff-api` image.
- **The mock lane is untouched, because it runs no gateway at all.**
  `tests/stack/up.sh` starts `mock-bff.mjs` plus the mock Matrix/Mastodon/UI
  servers as bare node processes ("this never runs a real Spring BFF/gateway").
  Only the compose stack mounts the fe route table
  (`compose.local.yaml`: `./gateway-routes/fe:/config:ro`), so that lane consults no
  route table. Do **not** read the mock lane as evidence that the two
  register paths work somewhere: `mock-bff.mjs` answers three of the five
  itself (`/bff/me/namespaces`, `/bff/provision/matrix`,
  `/bff/provision/mastodon`) plus `/bff/register/complete`, and has never had a
  `/bff/register/google` or `/bff/register/discord` handler.

---

## Honest limitations / what needs creds

- **Casdoor is empty on first boot, and `make stack-up` does NOT run the seeder.**
  `make stack-seed` (`tests/stack/seed-e2e.sh`) is a **required** follow-up step.
  It creates the `app-user-bff` OAuth2 client + the org/roles +
  e2e personas, and once it has run, **real browser SSO login works end-to-end**
  (`/login` with an e2e persona, e.g. `e2e-admin`; see "Seeding the e2e
  fixtures" above). **The password is minted fresh at every `make stack-seed`
  (the run start), never a fixed literal**: `make stack-seed` does not print it
  (the Studio persists that output). Read it from the run-state file
  (`${E2E_CREDENTIALS_FILE:-.e2e-credentials}` at the repo root); the Studio's
  local-mesh page also shows it in a copyable
  credentials table (or "not seeded yet" if that run hasn't happened). Before
  seeding, and for the Casdoor **apps/users** this
  stack still doesn't provision (the federation manifest's fragment-sync client,
  an `actions` client), expect the UIs to load but those auth-gated
  flows to 401. The cluster seeds those via `manifests/casdoor/init-*`. The
  route-access DB **does** seed from `manifests/route-access/initdb/20-schema.sql`,
  independent of `make stack-seed` — and `make stack-up` **re-applies** that file
  to the running `route-access-db` on every bring-up (`tests/stack/route-access-reconcile.sh`,
  also `make stack-route-access-reconcile`), because the postgres image runs
  `initdb.d` only on the volume's first init: a stack whose volume predates a
  route change otherwise keeps the old table, and the gateways treat the table as
  authoritative (2026-10-29: 1 of 8 fe `/games` rows present, every games member
  403). The re-apply is additive (`INSERT … ON CONFLICT DO NOTHING`, one
  transaction, counts only): an admin's edits to an existing row survive, a seed
  row an admin deleted comes back (seed is the floor), and `mfa_required` under
  `/bff/admin` + `/bff/superadmin` converges back to `true` as the file documents.
  Both make targets always reach the compose `route-access-db`: a `POSTGRES_HOST`
  exported in your shell (e.g. for a seed replay) does not redirect them.
- **route-access-db owner password is per checkout.** `compose.local.yaml` does not
  spell it: `ROUTE_ACCESS_DB_PASSWORD` is a key in the gitignored `tests/stack/.env`
  (mode 0600), the env file compose loads by itself, so `make stack-*`, the Studio's Mesh
  Monitor scale button and a hand-run `docker compose -f tests/stack/compose.local.yaml`
  all get it. `tests/stack/gen-route-access-env.sh` writes it (hex, so it survives the
  r2dbc URL) and owns only that key: other lines you keep in `tests/stack/.env` are left
  alone. `make stack-up` runs the generator first as its own step
  (`stack-route-access-env`), so a generator failure stops make instead of creating
  containers with an empty password (targets that create nothing, such as `stack-ps`,
  only read the key); the Studio's scale runs it too and refuses
  on failure. It is never rotated, because the postgres image only reads
  `POSTGRES_PASSWORD` when it initialises an empty volume: `make stack-halt` keeps both,
  `make stack-down` drops the volume and then strips the key.
- **Without the key, `up` refuses; it does not run the gateways without a password.**
  What a gateway does with an EMPTY route-access-db password, measured 2026-10-29 on
  the hugmesh-gateway image this stack builds (route-access code identical to main):
  on an EXISTING route-access-pg volume `route-access-db` starts and is healthy (postgres
  reads `POSTGRES_PASSWORD` only at initdb), every gateway's login is rejected, and the
  gateway neither refuses to start nor reports unhealthy. Its rules then come from the
  Cassandra read-cache: when that cache is EMPTY (a fresh cassandra volume) the empty
  result REPLACES the built-in seed, and a plain signed-in user is forwarded to
  `/bff/admin/**`, `/admin/**`, `/mod/**` and every other governed path (fail OPEN);
  when it holds rows from an earlier good run, that stale snapshot is enforced. So
  compose must not start them. Two guards in `compose.local.yaml`:
  - the `route-access-env-check` one-shot exits 1 when the value is empty, and
    `route-access-db` plus the four `ROUTE_ACCESS_R2DBC_URL` consumers (three gateways
    and admin-bff-api) depend on it completing. A hand-run `up` therefore fails with
    `service "route-access-env-check" didn't complete successfully: exit 1` and starts
    none of them. `up -d` prints only that line; the fix is in
    `docker compose -f tests/stack/compose.local.yaml logs route-access-env-check`:
    run `bash tests/stack/gen-route-access-env.sh`, then the same `up` again (it
    recreates the containers with the value). A failed `up` against a RUNNING stack
    has already recreated `route-access-db` and those four services by then, so they
    are left created but stopped until that second `up`. When the generator later
    finds such a container it ignores its empty value and says so;
  - `docker start`, the Studio's Start button and `up --no-deps` skip `depends_on`.
    For those, the four consumers carry `JAVA_TOOL_OPTIONS` that, with an empty value,
    names a JVM option that does not exist, so the JVM exits 1 before the app starts
    with `Unrecognized VM option 'ROUTE_ACCESS_DB_PASSWORD_REQUIRED.see.tests/stack/gen-route-access-env.sh'`
    (the services' `restart: on-failure:5` retries that five times, then the
    container stays down).
    With a value it is a no-op `-Dhugmesh.guard.…` property. Neither guard ever sees
    the password itself (both use `${ROUTE_ACCESS_DB_PASSWORD:+…}`).
  `docker compose ps`, `logs`, `exec` and `down` keep working with the value empty (a
  required `${ROUTE_ACCESS_DB_PASSWORD:?}` would have broken all four). The first
  `make stack-up` after this change recreates the three gateways and admin-bff-api
  once (their environment gained `JAVA_TOOL_OPTIONS`); `route-access-db` is not
  recreated. The gateway defect itself is hugmesh-gateway#61.
- **A stack created before 2026-10-29 keeps working.** Its route-access-pg volume was
  initialised with the old compose default. When the key is missing and that volume
  exists, the generator adopts the password the project's `route-access-db` container
  was created with, or, when no container is left (after `stack-halt`), the old default,
  and warns on stderr. The running stack is not recreated: the containers get the same
  value they already have. `make stack-down` (which DROPS the stack's data) is the way
  to a random value; `ALTER ROLE` inside the container plus editing `tests/stack/.env`
  rotates it in place.
- **Several checkouts share ONE route-access-db volume.** `compose.local.yaml` and every
  file it includes say `name: hugmesh-local`, so all checkouts on one machine drive the
  same project and volume, while `tests/stack/.env` is per checkout. A second checkout
  adopts the first one's value while the first one's `route-access-db` container exists
  (running or stopped). After `make stack-halt` (containers removed) it cannot see it and
  falls back to the pre-2026-10-29 default, which is WRONG for a volume the first checkout
  minted: copy `ROUTE_ACCESS_DB_PASSWORD` from the first checkout's `tests/stack/.env`, or
  set a different `COMPOSE_PROJECT_NAME` for the second checkout. `make stack-down` in
  one checkout drops the shared volume and strips only its own key; the next stack-up
  from any checkout initialises the new volume with that checkout's value.
- **Fragment fleet serves an empty set** until federation has enabled modules +
  a valid `app-fragment-sync` Casdoor client, so `/_fragments/**` is up but
  empty. It is the standalone sync image on `:8081` (in k8s it is nginx + a sync
  sidecar over a shared volume).
- **admin-bff analytics is off:** the local stack runs only the `casdoor`
  profile, not the cluster's `casdoor,clickhouse`. There is no Kafka/ClickHouse
  here, so `/bff/admin/usage` is not exercised. Route-access CRUD works.
- **hugmesh-actions two-Casdoor sync is inert:** both Casdoor URLs point at the
  single local Casdoor with placeholder client creds, so the games sync job does
  nothing locally (no separate games Casdoor in this stack).
- **Social tier is heavy + opt-in.** `SOCIAL=1` pulls tuwunel + Mastodon
  (web/sidekiq/streaming + Postgres/Redis). tuwunel needs no first-run
  step: the `tuwunel` service (`tests/stack/compose.real.yaml`) is
  configured entirely declaratively via `TUWUNEL_*` env, so a fresh volume
  comes up registration-enabled whether you go via `SOCIAL=1` or
  `tests/stack/up-real.sh`. Mastodon's `db:prepare`
  first-run migration runs by itself: the one-shot `mastodon-init` service
  (profile `social`) does it. `tests/stack/up-real.sh` (the dedicated
  real-services bring-up) does the same step by hand.
- **No mTLS / no ingress / no SELinux-MCS.** The cluster's service-to-service
  mTLS, nginx ingress and per-pod SELinux levels are k8s concerns. This stack does
  not reproduce them. The *front door* does offer browser-facing TLS
  (https://localhost:8488 via the `https-front` terminator, ENV=test and
  ENV=prod alike); inter-service traffic inside the compose network stays
  plain HTTP.
- **prod creds are NOT committed.** `ENV=prod` only changes the issuer URL, so you
  must inject real secrets yourself (see ENV section). Nothing secret lives in
  this repo, only dev placeholders matching the cluster's dev placeholders.
- **forum-bff points at `phpbb:8080`, which exists only with `PHPBB=1`.** Without
  that profile the forum BFF boots but has no backend. The owncast streaming pod
  (RTMP ingest) and the tube-media signed-URL Nginx sidecar are out of scope here
  (only the UI+BFF pair for each is wired); `manifests/owncast` / `manifests/tube`
  show the full cluster shape.
- **`ROLE_WIKI` / `ROLE_FORUM` (and the derived `ROLE_FORUM_MOD`) start with no
  members.** `manifests/casdoor/init-data-configmap.yaml` defines the roles, but
  grants them to nobody. The `gateway_route_access` rows that gate
  `/bff/wiki/**`, `/bff/forum/**`, `/social/forum/**` etc. need them. Until a
  persona holds the role (`tests/qemu/seed-accounts.sh` defines an `e2e-forum`
  persona with `ROLE_FORUM`), only an admin/superadmin persona (via the gateway's
  documented admin-bypass) reaches the forum/wiki surfaces end-to-end locally.
  `ROLE_TUBE` and `ROLE_OWNCAST` are seeded the same way, so a persona granted
  those reaches tube/owncast normally.
- **superadmin-service-catalog is intentionally NOT wired to the `:8088` front
  door.** Its cluster design (`specs/cluster/apps/22-gateway-superadmin.yaml`)
  is TAILNET-ONLY behind a dedicated `hugmesh-superadmin-gateway`, "off
  EVERY public-ingress gateway" by design (network isolation is one of its
  three intentional locks). This compose stack has no equivalent third
  gateway, and adding the route to the shared fe-gateway would collapse that
  lock, so it stays unwired here. A real fix is a separate, dedicated
  superadmin-gateway compose service + published port, not a `:8088` route.
  There is likewise no separate "superadmin-appstore" service/repo to wire:
  that name is the design doc's project codename for this same
  service-catalog feature, not a distinct deliverable.

## Words on this page

| Word | What it means |
|---|---|
| docker-compose / Compose | Docker's way of starting many containers together from one file. |
| container | One service running in its own sealed box. |
| BuildKit / buildx | Docker's modern build engine. Some services need it to build. |
| cold build | A first build on a computer that has none of the images yet. |
| `stack-m2-bootstrap` | Builds the shared Java libraries the services need, before the first cold build. |
| `stack-seed` | Creates the sign-in setup, roles and test accounts so you can log in. |
| gateway | The front door every request passes; it checks who may do what. |
| BFF | The small server behind one service's screens. |
| `ENV=test` / `ENV=prod` | Private-network build, or a build for a real public domain. |
