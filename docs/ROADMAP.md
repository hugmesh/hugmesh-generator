# HugMesh roadmap

One place for what is done, what is moving, and what is only planned.

Before this file, thirteen initiatives were restated across thirty-nine documents,
each with its own wording and its own idea of the status. Notifications appeared in
29 documents, multi-tenancy in 27, backups in 24. A reader had no way to tell which
copy was current, and neither did we.

**State convention** — the one already used across the repos, kept here:

| Mark | Means |
|---|---|
| ✅ | shipped: merged to `main` |
| 🚧 | in-flight: code on an open branch or PR, not merged |
| 🔭 | planned: designed or queued, no code yet |

A claim in this file is either **verified** — someone read the source and the line is
cited — or marked **asserted**, meaning it is carried over from a repo document and
nobody has re-checked it. Do not promote an assertion to a fact by repeating it.

## At a glance

| | Count |
|---|---|
| Documentation pages published | 279 |
| Architecture diagrams | 141 |
| Initiatives tracked here | 13 |
| TODO/FIXME comments we own | 172 across 25 repos |

Third-party TODOs are excluded from that count. The VRM and MToon Godot addons under
`hugmesh-character-forge-bff-api/godot/character-forge/addons/` carry 37 of their own,
and Emscripten output carries more. They are upstream's, not ours.

## Initiatives

### 🚧 SSO end-to-end, live and under test

The native-login model — each service's own login-ui posting to its BFF, Casdoor
reached server-to-server — is built. What is not finished is the end-to-end proof
against a running cluster.

**Verified:** the gateway's custody-swap leg ships **dark**.
`hugmesh-gateway/src/main/resources/application.yml` sets
`bff-exchange.enabled: ${HUGMESH_GATEWAY_BFF_EXCHANGE_ENABLED:false}`. The flag is
off unless an operator turns it on, so the docs saying "still ships dark" are
correct, not stale.

Restated in 14 documents.

### ✅ Casdoor MFA — enrollment and step-up

Shipped, **asserted** from the README's Current State (Casdoor MFA bullet; the BFF
source was not re-read for this edit): the gateway layer merged dark (PR #40), and
enrollment and challenge (TOTP, WebAuthn, recovery codes) are live in admin-bff
through `hugmesh-auth-core`, with the `login-ui` and `admin-ui` enroll and challenge
pages. **Still open, and not code:** the live operator flip of
`mfa.enabled` and then `enforcePrivilegedFloor` on a real cluster
([`MFA-ROLLOUT.md`](MFA-ROLLOUT.md)).

**Verified:** `app.mfa.enabled: ${APP_MFA_ENABLED:false}`. With it off the
`MFA_SATISFIED` marker is never derived and the `gateway_route_access.mfa_required`
column is inert. Every mesh this generator produces ships that posture today.

Restated in 21 documents.

### 🚧 Notifications — external channels

In-app notifications work. Matrix DM, Akkoma feed, phpBB and email delivery are the
open legs.

Restated in 29 documents — the most duplicated item in the tree.

### ✅ Workload Console

A podman/OpenShift-like console in the host shell. Shipped behind documented
default-off flags, **asserted** from the README's Current State (Workload Console
bullet): the admin-bff module, the hidden-tier admin-ui remote and the
two-ServiceAccount RBAC slug. **Verified:** the generator-side guard
[`tests/workload-console/test-workload-console.sh`](../tests/workload-console/test-workload-console.sh)
is on `main`.

Restated in 15 documents.

### 🚧 Superadmin app-store — Tailnet-only federated remotes

The data layer (curation, app-profile) is shipped. The infra effectors and a
TAILNET-ONLY gateway posture are the open legs.

Restated in 15 documents.

### ✅ Multi-tenancy provisioning

Domain scoping is shipped in the federation API (asserted).
`provision_domain_registry` is merged: it is defined in
[`specs/etc/keys-provision/provision.sh`](../specs/etc/keys-provision/provision.sh)
and called from the provisioning sequence, with suites under
[`tests/domain-registry/`](../tests/domain-registry/). **Verified** only that it
exists and is wired in. It is a default-off hook (`.domain_registry.enabled=false`)
that emits nothing without a real key and transport, and that it materialises
`domain_registry` rows into a provisioned tenant is **asserted** from the README, not
re-read here. **Still open:**
hugmesh-generator#344, the multi-brand cut-over that strands every
`domain='default'` row in the services that have no migration for it.

Restated in 27 documents.

### ✅ Encrypted versioned backups

Per-domain and superadmin scope. Shipped dark. **Verified:** the Velero Applications
`specs/cluster/apps/55-velero.yaml` and
`specs/cluster/apps/56-velero-config.yaml`, the manifests under
`specs/cluster/manifests/velero/` and `specs/usr/local/sbin/hugmesh-backup` exist on
`main`. **Asserted** from the README's Current State: both Applications are
manual-sync and the admin-bff effector stays a no-op until
`app.backups.effector.enabled` is set. See [`CLOUD-BACKUPS.md`](CLOUD-BACKUPS.md).

Restated in 24 documents.

### ✅ A/V via coturn / TURN

Shipped dark, **asserted** from the README's Current State and
[`COTURN.md`](COTURN.md): a default-off `coturn` optional service, with public
reachability as a separate opt-in overlay. **Still open:** a group-call SFU; coturn
is a relay for 1:1 and small-mesh calls only.

Restated in 24 documents.

### 🔭 Device-license enforcement, Layer A

The registry and its signed export are shipped. Enforcement is not.

Restated in 19 documents.

### ✅ Egress VPN and per-node attached storage

Shipped, **asserted** from the README's Current State and ARCHITECTURE: the
admin-supplied egress-VPN drop-in ([`EGRESS-VPN.md`](EGRESS-VPN.md)) and the
node-storage registries and reconcile agent ([`NODE-STORAGE.md`](NODE-STORAGE.md)).
**Verified:** `specs/usr/sbin/hugmesh-egress-vpn` and
`specs/selinux/hugmesh_node_storage.te` exist on `main`.

Restated in 15 documents.

### ✅ Binhost fleet auto-update

Gentoo binhost-driven distribution across the fleet. Shipped default-off.
**Verified:** `build-x86-host-stage4.sh` adds `hugmesh-update` to the client service
array and, unless the image is `--unaffiliated`, to the host array (PR #744, merged
2026-10-14), and `tests/auto-update/` holds the poller and opt-in suites. A fleet
opts in through the `devops/hugmesh-update-policy` ConfigMap
([`DEVOPS.md`](DEVOPS.md), asserted).

Restated in 10 documents.

### ✅ Upstream supply-chain hardening

Base-image and binary checksum/GPG verification. Shipped, **asserted** from the
ARCHITECTURE Roadmap and [`CRYPTO-AUDIT.md`](CRYPTO-AUDIT.md): stage3 GPG and sha
checks and the headscale and tailscale binary checksums, fail-closed in the builders.
**Verified:** [`scripts/_download-lib.sh`](../scripts/_download-lib.sh) exists on
`main`.

**Verified:** the pen-test stages are real, not aspirational.
`hugmesh-federation-api/.gitlab-ci.yml` declares
`stages: [security, dast, pentest, test, build]` with a `pentest:sca` job. Its
`allow_failure: true` is deliberate policy, not a broken gate.

Restated in 7 documents.

### ✅ Auth-core relocation

Login, session and account logic moved out to `hugmesh-auth-core` and user-bff.
Shipped. **Verified** on 2026-10-15 against `origin/main` of both consumers
(`git show origin/main:pom.xml` after a fetch): user-bff and admin-bff both depend on
`hugmesh-auth-core` 2.5.1. The local checkouts and the repository table in
[`ARCHITECTURE.md`](ARCHITECTURE.md) lag behind and still show 2.4.2 and 2.5.0, so
trust the poms on `main`, not those. Named in one
document only — the least duplicated item here, and the one most likely to be
forgotten.

## Studio: built, not yet released

The org profile called Studio "in development" and its screens "the planned
interface". That has not been true for some time.

**Verified:** `hugmesh-generator/studio/packaging/` carries the Flatpak manifest and
the WiX MSI sources, and `.github/workflows/` carries `studio-release.yml` and
`studio-tests.yml`.

**Also verified:** `studio-release.yml` has never run, and no `releases.json` exists,
so the download page has nothing to offer.

The honest status is neither shipped nor in development: **the installers are built
and tested; no release has been published.** Until the release job runs once, every
version, size and checksum on the download page is a placeholder.

## Code TODOs

172 TODO/FIXME comments across 25 repositories, each read in its surrounding source
rather than judged by its text. The first triage (2026-09-09) found 24 done, 19 isolated,
70 needing coordination and 59 not work. After the #323 fan-out and a re-check on
2026-09-30, it stands at:

| | Count | Meaning |
|---|---:|---|
| ✅ already done | 56 | the work landed; the comment outlived it |
| 🚧 isolated, fixable | 0 | one person, one repo, no decision needed |
| 🔭 needs coordination | 57 | spans repos, or waits on a decision |
| — not work | 59 | a marker, a legend, or a deliberate placeholder |

To count again, run `python3 scripts/todo-census.py CHECKOUT…` (`--tsv` lists each item).
It counts a tagged `TODO(<tag>)` once per repository and ignores words that only contain
the letters, such as `ROLE_MASTODON`, so its totals differ from the older count above.

The full triage is in [`roadmap-todos.tsv`](roadmap-todos.tsv), one row per comment.
A row that was re-checked says so and gives its evidence in a `[re-checked <date>]`
prefix.

### Nothing isolated is left

Every isolated row has been either fixed or reclassified. The last few went like this:

- The `hugmesh-actions` token mint had already landed.
- The `hugmesh-gateway` mTLS profile was already fixed at the root. A named fail-fast
  landed in hugmesh-gateway#42 (merged 2026-09-30).
- The `hugmesh-games` input gates 2/3 had shipped (PR #14, gate 3 off by default), so
  their four rows are done. `bundle_source` in Studio waits on decisions its own TODO
  spells out, so it moved to needs-coordination.

Open fixes for needs-coordination rows are named on the row itself:

- hugmesh-admin-bff-api#113 for the registry half of #106 (merged 2026-09-30; its rows are done)
- hugmesh-admin-bff-api#114 for the workload exec guard (merged 2026-09-30; its rows are done)
- hugmesh-admin-ui#13 for step-up forwarding (merged; its two rows are now done)
- hugmesh-admin-ui#14 for the adminGuard decision

Such a row flips to done only when its PR merges.

### Not work, and staying

59 matches are not tasks. Most are the host shell's **honest-disclosure
placeholders**: `/games` and `/games/admin` render a literal "TODO" badge rather than
fake a console that does not exist, and a spec asserts that badge is there. That is a
deliberate convention — a visitor sees an admission instead of a silent 404 — and the
grep finds it only because the word appears in the UI string. Leave them.

## Keeping this file true

Two rules, both learned the hard way:

1. **Edit the source, never the copy.** Every document on the docs site except three
   is a vendored projection of a repo. Editing the copy fails `check:integrity` and
   turns `main` red. Fix it in the repo and re-sync.
2. **Cite or mark it.** A status line with no source is an assertion. Say so, so the
   next reader knows what they are inheriting.
