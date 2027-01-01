"""Local Docker mesh — FROM-SCRATCH superadmin bootstrapper.

Extends the fourth first-screen choice ("Local Docker mesh") from a JOIN-only flow
(core/local_mesh.py: LocalMeshNode joins an existing tailnet with a provided
TS_AUTHKEY) into a *generate-and-start-a-new-mesh-from-scratch* flow: mint ALL
platform credentials locally, bring up the FULL platform stack seeded with a fresh
superadmin identity, and (in prod) attach the tailscale overlay.

Design split (mirrors local_mesh.py's LocalMeshConfig/LocalMeshNode,
local_stack_node.py's LocalStackNode, and golive_driver.py's driver/options):
  - ``LocalMeshBootstrapConfig`` — the pure-data knobs the operator provides.
  - ``LocalMeshBootstrap`` — the orchestrator. It forks NO new local-mesh mechanism:
    it COMPOSES the three EXISTING pieces —
      1. the gen scripts (scripts/gen-cluster-secrets.sh + gen-provision-keys.sh),
      2. ``LocalStackNode`` (make stack-up / stack-seed / stack-down),
      3. ``LocalMeshNode`` (the #340 tailscale overlay) —
    adding NO compose invocation of its own.

Two mutually-exclusive paths surface in ONE place (the GUI LocalMeshDialog, the
ncurses menu, and this module's CLI):
  - JOIN (core/local_mesh.py, unchanged): LocalMeshConfig -> LocalMeshNode.start()
    with a provided TS_AUTHKEY.
  - BOOTSTRAP-FROM-SCRATCH (this module): generate creds -> full platform stack
    seeded with the minted superadmin -> optionally attach the mesh overlay.

Non-destructive by default: NOTHING is generated or started on mere selection.
``plan()`` is pure/side-effect-free (the confirm-before-run manifest); only the
explicit ``up`` action mints creds + starts containers. It is host-local (docker on
the operator's own machine) and refuses to run inside a cluster pod.

This module NEVER touches ImageConfig / to_cli_args() / the mesh manifest — a local
bootstrap builds no image, so it emits nothing into the builder argv the
build-matrix guards (the same non-image side-flow discipline as #340).
"""
from __future__ import annotations

import argparse
import json
import os
import re
import socket
import subprocess
import sys
import time
from dataclasses import asdict, dataclass, field, fields
from typing import NamedTuple

from . import (app_attributes, brand_model, domain_reach, look_serving, mesh_domain, own_casdoor, platform_info,
               menu_placement, public_pages, reach_apply, theme)
from .config import DOMAIN_FIELDS, IDP_CHOICES, IDP_LABELS, _IDP_CLIENT_ID_RE, _IDP_URL_RE, \
    clean_signin_methods, domain_signin_problems, effective_signin, github_org_problem, \
    has_external_signin, signin_methods_problem, \
    idp_effective_jwks
from .local_mesh import ENV_AUTHKEY, LocalMeshConfig, LocalMeshNode
from .local_services import (
    FEDERATION_DISABLE_ENV, FEDERATION_ENABLE_ENV, PROFILE_AKKOMA, PROFILE_ANUBIS,
    PROFILE_EDGE_AI_TTS, PROFILE_EGRESS_VPN, PROFILE_GAMES, PROFILE_PHPBB,
    PROFILE_SOCIAL, PROFILE_TOR,
    by_slug as by_local_slug, federation_env, federation_selection,
    federation_slugs, local_slugs, profile_flags, profile_slugs, validate_selection,
    PROFILE_MEDIA_POISONER, KIND_LANE_LABEL, kind_slugs, mesh_plane_slugs,
    domain_local_slugs, split_selection,
)
from .egress_conf import validate_egress_conf
from . import docker_people
from . import discord_bridge, page_editors, wiki_offline
from . import wiki_offline as _wiki_offline    # a name the `wiki_offline` field/argument cannot shadow
from .domain_services import tor_domain_entries
from .local_stack_node import _COMPOSE_PROJECT, M2_BOOTSTRAP_HINT, LocalStackNode
from .mesh_node import MeshNode

# The two credential generators (repo-relative). Reused VERBATIM via subprocess
# (like MeshNode shells `docker compose` and golive shells its driver) — this module
# NEVER reimplements secret generation.
GEN_CLUSTER_SECRETS = "scripts/gen-cluster-secrets.sh"
GEN_PROVISION_KEYS = "scripts/gen-provision-keys.sh"

# The env-var NAME seed-e2e.sh resolves the ROLE_SUPERADMIN persona's password from
# (its persona spec is `<user>:ROLE_SUPERADMIN:E2E_SUPERADMIN_PASSWORD` — the third
# field is a var NAME, not the value). Bridging the minted password in under this name
# provisions the running platform's ROLE_SUPERADMIN with it.
SEED_SUPERADMIN_PASSWORD_ENV = "E2E_SUPERADMIN_PASSWORD"

# The env-var seed-e2e.sh reads for the ROLE_SUPERADMIN persona's LOGIN NAME. seed-e2e
# defaults it to `e2e-superadmin` (so ordinary e2e runs are unchanged), but the
# bootstrap bridges the minted/advertised username in under it so the seeded login
# matches the plan, the log, and the minted secrets.json — otherwise the operator
# would be told to log in as a username the running stack never created.
SEED_SUPERADMIN_USERNAME_ENV = "CASDOOR_SUPERADMIN_USERNAME"

# Default brand + its apex domain (mirrors gen-cluster-secrets.sh's own defaults).
DEFAULT_BRAND = "hugmesh"
DEFAULT_DOMAIN = "hugmesh.net"  # the TEST default only; resolve through mesh_domain.default_domain_for(brand)

# A BCP-47-shaped locale tag: a primary subtag plus optional script/region subtags
# (e.g. de, fr, pt-BR, zh-Hant, en-XA). Deliberately lenient on SHAPE only — the
# authority on whether a catalog EXISTS is the login-ui build, which fails loudly
# on a requested locale with no messages.<locale>.xlf. Validating existence here
# would invent a constraint this config cannot honestly check (the login-ui repo
# is not cloned until `make stack-clone`).
_LOCALE_RE = re.compile(r"^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})*$")

_REPO_ROOT = os.path.abspath(
    os.path.join(os.path.dirname(__file__), os.pardir, os.pardir, os.pardir))

# BRAND is a Vault path segment AND a dot-sourced profile selector (brands/<BRAND>.conf).
# Mirror scripts/gen-keystores.sh:45-53's DNS-label gate EXACTLY — that script hard-errors
# and refuses to source the profile for a non-label BRAND, so we BLOCK the same shape (and
# no stricter). A value like `../../evil` would otherwise select an arbitrary shell file.
_BRAND_DNS_LABEL = re.compile(r"^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$")

# brands/domains.conf is a MULTI-DOMAIN CA registry (its own header :1-8 says so), not a
# brand profile — never offer it as a brand slug.
_NON_BRAND_CONF = frozenset({"domains"})

# The `context:` values compose.local.yaml resolves are ${STACK_SRC:-…}/hugmesh-<name>.
# Parse the repo dir name straight out of the consumer file so the "expected build context"
# set cannot drift from what `docker compose build` will actually resolve.
_CONTEXT_RE = re.compile(r"\$\{STACK_SRC[^}]*\}/(hugmesh[A-Za-z0-9._-]+)")
_COMPOSE_LOCAL = os.path.join("tests", "stack", "compose.local.yaml")


def _tail(msg: str, limit: int = 600) -> str:
    """The LAST ``limit`` chars of a command's captured output — never the first.

    Every `make stack-*` recipe prints its banner and then the whole clone/build
    transcript BEFORE anything fails, so a head slice reports "==> Cloning 24
    HugMesh repos into …" and hides the one line that says what actually broke.
    That is not hypothetical: a live bring-up failure surfaced in the GUI as the
    clone banner while the real cause ("unable to prepare context: path
    …/.stack-src/hugmesh-remote-fragment not found") sat ~40 lines further down,
    off the end of the slice. The tail always carries the failure. An ellipsis
    marks a truncated head so the reader knows output was dropped."""
    msg = (msg or "").strip()
    return msg if len(msg) <= limit else "…" + msg[-limit:]


def _cancel_requested(cancel) -> bool:
    """Has the operator pressed Cancel? ``cancel`` is None (not cancellable), the GUI's
    ``threading.Event`` (read with ``is_set()``, the shape every verb receives), or a
    zero-argument predicate. Never calls an Event: that was the
    "'Event' object is not callable" crash at the end of a good bring-up."""
    if cancel is None:
        return False
    is_set = getattr(cancel, "is_set", None)
    if callable(is_set):
        return bool(is_set())
    return bool(cancel())


def discover_brands(generator_dir: str) -> list[str]:
    """Brand slugs with a real shell profile at brands/<slug>.conf — the ONLY files
    gen-cluster-secrets.sh:36-38 and the builders ever source. DEFAULT_BRAND leads even
    though it has NO .conf: the `-f` guard silently skips a missing profile, and that is
    exactly what the CLI's ``--brand`` default resolves to (brands/README.md documents
    ``.conf`` as the profile form). Deliberately does NOT offer ``acme`` (only acme.yaml
    exists — a tenant-set manifest for the render path, a DIFFERENT catalog with a
    DIFFERENT consumer) nor ``domains`` (a CA registry, see _NON_BRAND_CONF)."""
    brands_dir = os.path.join(generator_dir, "brands")
    slugs: set[str] = set()
    try:
        for name in os.listdir(brands_dir):
            if name.endswith(".conf"):
                slug = name[: -len(".conf")]
                if slug and slug not in _NON_BRAND_CONF:
                    slugs.add(slug)
    except OSError:
        pass
    slugs.discard(DEFAULT_BRAND)
    return [DEFAULT_BRAND] + sorted(slugs)


def expected_build_contexts(generator_dir: str) -> list[str]:
    """The repo directory names ``docker compose build`` will resolve as build contexts,
    parsed from the ${STACK_SRC:-…}/hugmesh-<name> ``context:`` values in
    tests/stack/compose.local.yaml. Derived from the file compose ACTUALLY reads, so it
    cannot drift from what a build resolves (deriving from clone-all-repos.sh's REPOS
    would drift — the two sets differ). Sorted + de-duplicated (hugmesh-gateway
    appears 3x — one image, three service roles)."""
    path = os.path.join(generator_dir, _COMPOSE_LOCAL)
    try:
        with open(path, encoding="utf-8") as fh:
            text = fh.read()
    except OSError:
        return []
    return sorted(set(_CONTEXT_RE.findall(text)))


def _domain_record(x: dict) -> dict:
    """One recorded domain row, coerced to its JSON shape — see
    ``LocalMeshBootstrapConfig.domains``. COPY SITE (brand_model.COPY_SITES): every
    ``config.Domain`` field is carried by the FIELD LIST (#654), each coerced to its
    declared shape and left out when it says nothing, so a field added to Domain
    reaches a saved mesh without a change here. A junk value keeps the pre-#654
    leniency: it is coerced, never raised on (a saved mesh is JSON on a writable disk,
    and ``_import_problem`` names an unknown sign-in later, by name)."""
    svcs = x.get("optional_services") or ()
    rec: dict = {"name": str(x.get("name") or "").strip(),
                 "title": str(x.get("title") or "").strip(),
                 "idp": str(x.get("idp") or "superdomain"),
                 "optional_services": ([str(s) for s in svcs]
                                       if isinstance(svcs, (list, tuple)) else [])}
    for k in DOMAIN_FIELDS:
        if k in rec or k not in x:
            continue
        v = x.get(k)
        if k == "tor":
            # the domain's own Tor front door (#582): OMIT-WHEN-FALSE, and only a real
            # ``true`` counts — a hand-edited "yes" must not mint an onion.
            if v is True:
                rec["tor"] = True
        elif k == "github_org":
            # the GitHub org the domain exports to (the Go-Live export step): only a
            # slug the Domains step itself would accept, so a re-opened record never
            # loses the key here and a junk one is never carried
            org = str(v or "").strip()
            if org and not github_org_problem(org):
                rec["github_org"] = org
        elif k == "images":
            if isinstance(v, (list, tuple)) and v:
                rec["images"] = [str(s) for s in v]
        elif k == "signin_methods":
            # the ways the domain offers to sign in (#1107): only a list the one
            # writer would accept, in its stored (canonical, default-empty) form
            if not signin_methods_problem(v):
                clean = clean_signin_methods(v or [])
                if clean:
                    rec["signin_methods"] = clean
        elif k == "issuer_port":
            if isinstance(v, int) and not isinstance(v, bool) and v > 0:
                rec["issuer_port"] = v
        elif k == "pages":
            # the domain's public static pages: only rows the one definition accepts, once
            # each, up to the shell's limit — a saved mesh is lenient (a bad row is left out),
            # and the Domains step is what refuses one at entry
            keep: list[dict] = []
            for page in public_pages.clean(v):
                if (not public_pages.page_problem(page)
                        and page["slug"] not in {q["slug"] for q in keep}
                        and len(keep) < public_pages.MAX_PAGES):
                    keep.append(page)
            if keep:
                rec["pages"] = keep
        elif k == "app_attributes":
            # the apps' editable settings: only what the declared schemas accept, and only
            # what differs from a default (a saved mesh is lenient: a bad value is left out)
            attrs = app_attributes.clean(v)
            if attrs:
                rec["app_attributes"] = attrs
        elif isinstance(v, dict):
            if v:
                rec[k] = dict(v)
        elif isinstance(v, str):
            if v.strip():
                rec[k] = v.strip()
        elif isinstance(v, bool):
            if v:
                rec[k] = True
    return rec


@dataclass
class LocalMeshBootstrapConfig:
    """Operator-provided knobs for minting + starting a from-scratch local mesh.

    ``env`` ("test"|"prod") threads to BOTH creds and stack, matching the
    platform-wide ENV knob:
      - test (DEFAULT, LAN-only/safe): issuer http://localhost:8000, brand-default
        domain, no public DNS/OAuth/SMTP, mesh overlay SKIPPED (no tailnet needed).
      - prod: real public domain (``cluster_domain`` REQUIRED) -> issuer
        https://id.<domain>; the mesh overlay attaches (``auth_key`` REQUIRED).

    ``out_dir`` is the RUNTIME creds dir (default the gitignored ``keys-out/``); the
    minted secrets land under ``<out_dir>/vault`` + ``<out_dir>/keys`` at runtime
    only — never committed. ``auth_key``/``login_server``/``node_name`` are only
    used (and only required) on the prod overlay path."""
    env: str = "test"
    superadmin_username: str = "superadmin"
    out_dir: str = ""
    social: bool = False
    # Publish the local mesh's fe-gateway as a Tor v3 .onion (the OPT-IN `tor`
    # compose profile — docs/TOR-HIDDEN-SERVICE.md). DEFAULT off; when on, the
    # from-scratch bring-up also starts the hugmesh-tor service and up() reports
    # the minted .onion address. Mirrors the NODE `tor` optional service, scaled to
    # the local docker mesh; reachability is over Tor, with no public IP/DNS/ports.
    with_tor: bool = False
    # 2026-10-21: the MESH-PLANE half only (local_services.mesh_plane_slugs — tor,
    # anubis, wiki, edge-ai-tts, media-poisoner, egress-vpn). The per-domain services
    # live on the ``domains`` rows and the mesh runs the union
    # (``effective_services``); a per-domain slug found here still runs (union) and a
    # saved one migrates into the rows on load (``_migrate_domain_services``).
    # Before: WHICH individual services the local mesh runs (core/local_services.py's
    # catalogue slugs). Two mechanisms behind one list: the compose-profile slugs
    # (`tuwunel` -> the social profile, `tor`) start/stop containers at bring-up,
    # the federation slugs (wiki/owncast/tube/character-*) flip their
    # federation_modules.enabled row at seed time on a stack whose containers are
    # already up regardless.
    #
    # DEFAULT None means "no picker was ever used": profiles then come from the
    # legacy `social`/`with_tor` booleans exactly as before, and NOTHING federation-
    # shaped is exported, so the whole from-scratch path stays byte-identical for
    # every existing caller (the CLI, the ncurses menu, the tests that construct this
    # config positionally). A tuple — even an empty one — is an EXPLICIT selection and
    # becomes authoritative for BOTH mechanisms; the GUI always sends one, and keeps
    # `social`/`with_tor` in lock-step because its social/tor rows ARE those two
    # checkboxes (one widget, never a second copy that can disagree).
    services: tuple[str, ...] | None = None
    # The VPN provider conf backing an `egress-vpn` selection (WireGuard .conf or
    # OpenVPN .ovpn — core.egress_conf validates both with the container's own
    # sniff rules). REQUIRED whenever the egress-vpn slug is selected: validate()
    # blocks the up and the page unchecks the box rather than leave it lying
    # (operator ask 2026-08-14 — fail-closed at every layer).
    egress_vpn_conf: str = ""
    auth_key: str = ""
    login_server: str = ""
    node_name: str = ""
    # PROD ONLY: the mesh runs its OWN tailnet control server (`make stack-up
    # HEADSCALE=1`, docs/LOCAL-MESH-HEADSCALE.md) instead of joining another tailnet
    # with a pasted key (the operator, 2026-12-20). No key is asked for and no overlay
    # container attaches: the mesh IS the tailnet, and other machines join it at its
    # direct address (hs.<domain>, a DNS-only record) or over Tor (the onion's :8080).
    # A Cloudflare tunnel cannot carry a join, so hs.<domain> is never a tunnel route.
    own_headscale: bool = False
    brand: str = DEFAULT_BRAND
    cluster_domain: str = ""
    # WHERE the buildable repo source comes from:
    #   "clone"    — TODAY'S behaviour: `make stack-clone` downloads all repos into
    #                ./.stack-src, then compose builds from there. source_dir ignored.
    #   "existing" — build from a tree the operator already has (STACK_SRC=<source_dir>),
    #                and SKIP the clone (STACK_NO_CLONE=1) so it is never git-reset.
    # DEFAULT "clone" + empty source_dir == zero regression: LocalStackNode._build_env()
    # sets nothing new, STACK_SRC stays unset, the Makefile's own default resolves as now.
    # Where the Java services get the net.hugmesh:* libraries when their images build
    # (operator decision 27, #347): "packages" (DEFAULT) = the published GitHub Packages,
    # needing PACKAGES_READ_TOKEN in the environment; "source" = built from source into the
    # local registry (make stack-m2-bootstrap). Exported to make as JAVA_LIBS.
    java_libs: str = "packages"
    source_mode: str = "clone"
    source_dir: str = ""
    # Translation catalogs the login-ui image is BUILT with. EMPTY (the default) =
    # English-only: the image ships zero catalog files and the browser issues zero
    # catalog requests — the smallest artifact, and no i18n network surface at all
    # on the LAN-only/offline test path this config defaults to.
    #
    # This is a CLUSTER-plane fact, not desktop theming: the web login is served to
    # browsers by the mesh, so it is NOT scoped to x86 and does NOT belong with
    # brand_logo/color_scheme/login_background (all _X86, all desktop-class
    # surfaces a mesh node never carries). It lives here, on the config that
    # actually brings up the stack that BUILDS the login-ui image.
    web_locales: tuple[str, ...] = ()
    # Service roles every NEW member receives on joining ("Default roles for new members").
    # () = off: members get nothing and an admin grants each role by hand. Only the names in
    # MEMBER_DEFAULT_SERVICES are allowed (moderator/admin roles are impossible by design).
    # Exported to the stack as MEMBER_DEFAULT_ROLES, which admin-bff uses to seed an empty policy;
    # the admin panel remains the owner afterwards.
    member_default_roles: tuple[str, ...] = ()
    # The people planned for this mesh before it runs (2026-12-14): one JSON object per
    # person (username, domain, roles, email), edited in the Users tab
    # (core/docker_people.PlannedPeople) and created on the mesh when it has started
    # (docker_people.create_planned_people). No password is ever kept here.
    planned_users: tuple[dict, ...] = ()
    # ALREADY-DERIVED snap-theme.css text for the login-ui (studio core/theme.py is
    # the single derivation; GUI/CLI compose it, this config only CARRIES it). Like
    # web_locales this is cluster-plane web-login data, not desktop theming — but
    # unlike web_locales it is RUNTIME: compose passes it as the HUG_THEME_CSS env
    # and the login-ui entrypoint writes snap-theme.css at container start, so a
    # rebrand needs no image rebuild. EMPTY = shipped default brand, byte-identical.
    login_theme_css: str = ""
    # The mesh's WHOLE look (row 0's Look tab, ``brand_look.Look.record()``: every
    # field that differs from the shipped page, pictures, header, footer and an
    # uploaded font included). ``superbrand["look"]`` holds only the brand record's
    # eight look keys (brand_model.LOOK_KEYS), so a domain with a look of its own was
    # composed from those eight and lost the rest of the mesh's look on its sign-in
    # page while its Look tab said they were inherited. The front door composes a
    # domain's own look over THIS when it is set (``superbrand_look``). EMPTY (the
    # default, the CLI, every older record) = the eight recorded keys, as before.
    login_look: dict = field(default_factory=dict)
    # ── identity provider (I6.6 — the SAME picker the node wizard carries) ──
    # "casdoor" (the DEFAULT) threads NOTHING: the stack env stays byte-identical
    # to before these fields existed (the #1 invariant). An external provider
    # threads OIDC_ISSUER / OIDC_CLIENT_ID / OIDC_JWKS_URI into the `make stack-*`
    # env (env vars ONLY), and the Makefile CONSUMES all three (the Lane-B env-var contract,
    # landed): OIDC_ISSUER -> CASDOOR_ISSUER_URI, OIDC_CLIENT_ID ->
    # CASDOOR_APP_CLIENT_ID (the BFF login/exchange client id), OIDC_JWKS_URI ->
    # CASDOOR_JWKS_URI (gateway + resource-server key fetch). So the running
    # local stack really does VALIDATE tokens against the external issuer/JWKS.
    # HONEST LIMIT, narrowed but real: validation is the only leg that moves —
    # native /bff/login, MFA step-up and role claims stay Casdoor-coupled
    # (docs/IDENTITY-PROVIDERS.md "Honest limits"), and stack-seed still seeds
    # the in-stack Casdoor, so there is no full external login ROUND-TRIP in the
    # test stack. plan() says so out loud instead of overclaiming.
    idp: str = "casdoor"               # IDP_CHOICES: casdoor | entra | aws | oidc
    idp_issuer: str = ""               # external OIDC issuer (https://…)
    idp_client_id: str = ""            # external OIDC client id (public, not a secret)
    idp_jwks: str = ""                 # external JWKS URL ("" = per-provider derivation)
    # ── per-domain OWN Casdoor (issue #47) — names of the domains whose
    # Domains-table row picked idp='own' (ImageConfig.own_idp_domains()), in
    # table order. EMPTY (the default — and every pre-#47 caller, this field is
    # appended so positional construction is unchanged) threads NOTHING: the
    # stack env and compose model stay byte-identical. Non-empty, LocalStackNode
    # stands up one Casdoor (+ postgres) per name the way compose.brand-b.yaml
    # proves (host ports 8001+, issuer http://casdoor-<slug>.localtest.me:<port>)
    # and threads the gateways' multi-issuer registry — see core/own_casdoor.py.
    own_idp_domains: tuple[str, ...] = ()
    # ── the DOMAINS this mesh serves, as RECORDED by the Studio's Domains step
    # (#494; core/local_mesh_domains.bootstrap_domain_records). One JSON-shaped row
    # per domain: {"name", "title", "idp", "optional_services"}. Every added domain
    # is here; the mesh's OWN domain (cluster_domain / brand default) only when it
    # says something the rest of this config does not — a title, an own sign-in or
    # a per-domain selection — so an untouched flow records () and stays
    # byte-identical to a config from before the field existed. ``own_idp_domains``
    # above is what the compose lane CONSUMES (derived from the same rows); this
    # tuple is what the saved-mesh record and the plan carry. The per-domain
    # ``optional_services`` ARE what this lane runs (2026-10-21): the compose profiles
    # and federation rows come from their union with the mesh-plane ``services``
    # (``effective_services``).
    domains: tuple[dict, ...] = ()
    # WHICH of the recorded ``domains`` rows had been through the Studio's Domain
    # services step when this config was collected (#494 fix round). A saved-mesh
    # Start/Restore gates on THE RECORD's rows (never the form's draft), and a record
    # can be written from a form holding un-walked rows (Save mesh records the page's
    # config) or by the CLI (``own_idp_domains`` with no rows at all), so "the row is
    # in the record" is not evidence it was reviewed; this is. Only names that are
    # also in ``domains`` are ever collected, so an untouched flow records () —
    # byte-identical env, argv and plan (the to_dict key set grows by one, as it did
    # for ``domains``). The mesh's own domain, when it is not a recorded row, is the
    # implicit cluster default and is never asked about on a saved start.
    domain_services_reviewed: tuple[str, ...] = ()
    # WHICH infra Applications the DEVOPS (kind) lane adds to its curated set
    # (core/local_services.KIND_ADDONS slugs). A SEPARATE axis from `services`:
    # these are Kubernetes Applications, they have no compose profile and no
    # federation row, and the docker bring-up ignores them entirely.
    #
    # DEFAULT None means "no picker was used" and exports nothing, so
    # `make kind-up` runs byte-identically to before this axis existed. An EMPTY
    # tuple is an explicit "none of them" and IS exported (as the literal `none`) —
    # see local_services.kind_addon_env for why those two must not collapse.
    kind_addons: tuple[str, ...] | None = None
    # ── the SUPERBRAND block of the brand record (#654, D5) — everything the record's
    # superbrand says beyond ``brand`` (its id) and ``cluster_domain`` (its public
    # name), which stay the fields they always were: title, organisation, internal
    # root name, central sign-in, default look, default ways, login style and
    # decoration (brand_model.Superbrand.to_dict, every key OMIT-WHEN-EMPTY). The
    # recorded ``domains`` rows are the record's brands. EMPTY (the default) on every
    # pre-#654 config: the plan, env and argv are byte-identical, and the saved-mesh
    # record grows by two keys (this one and ``tor_release``, both at their
    # defaults) as it grew by one for ``domains``; to_dict drops nothing by design.
    superbrand: dict = field(default_factory=dict)
    # ── Go live pressed on a production mesh (#654, D14). D14 holds a production
    # mesh's Tor addresses until Go live with the Makefile knob TOR_HOLD=1, which the
    # Studio passes to `make stack-up` for production only, and not once Go live was
    # pressed (this flag). The Makefile's side of the hold is the docker-mesh-tor
    # lane's and is NOT built yet: whether the knob is read is measured
    # (LocalMeshBootstrap.makefile_holds_tor) and the plan says what happens today. A
    # TEST mesh ignores all of it: a Tor tick there starts the address with the mesh
    # as it always did (open question 2 = A).
    tor_release: bool = False
    # ── the page editors' GitHub connection (hugmesh-generator#1609, core/page_editors.py):
    # the org, the pages and settings repository names and the path of the operator's own
    # token file. At bring-up it becomes tests/stack/.compose.page-editors.yaml, which turns
    # the admin console's editors on (pull requests to those repositories) and mounts the token
    # file by reference; the Studio never reads or keeps the token. EMPTY (the default, every
    # older record): no overlay, the editors stay dark, the env and argv are byte-identical.
    page_editors: dict = field(default_factory=dict)
    # ── the Discord bridge (hugmesh-generator#1669, core/discord_bridge.py): the path of the
    # file that holds the bot's token, never the token. Named = `make stack-up DISCORD=1`.
    discord_bot_token_file: str = ""
    # ── the offline wiki reader (hugmesh-generator#1607, core/wiki_offline.py): on by default
    # (operator decision 2026-12-30); off = `make stack-up WIKI_OFFLINE=0`. A record with no
    # such key (every older one) loads as on.
    wiki_offline: bool = True
    # ...and its three mesh settings (#1607 item 4, operator pick "Full" 2027-01-01): the
    # default nightly hour (UTC) and snapshots kept, which every domain follows until its admin
    # saves its own schedule on the console, and the snapshots volume's size cap (GiB, 0 = none).
    # A record without them (every older one) loads as 3, 3 and 5; junk loads as those too.
    wiki_offline_hour: int = _wiki_offline.DEFAULT_HOUR_UTC
    wiki_offline_keep: int = _wiki_offline.DEFAULT_KEEP
    wiki_offline_cap_gb: int = _wiki_offline.DEFAULT_CAP_GB

    def is_prod(self) -> bool:
        return self.env == "prod"

    def tor_hold_requested(self) -> bool:
        """Whether this config ASKS for the production hold (D14): production with Tor
        on and Go live not pressed. False on a test mesh, or when Tor is off. Whether
        the mesh is then actually held is LocalMeshBootstrap.tor_held, which also
        needs a Makefile that reads the knob."""
        return self.is_prod() and self.effective_with_tor() and not self.tor_release

    # ── services selection -> the two back-ends ─────────────────────────────────
    def domain_services_union(self) -> tuple[str, ...]:
        """Every local-stack service any recorded domain row chose
        (``domains[].optional_services``), in catalogue order — the PER-DOMAIN half of
        what the mesh runs (2026-10-21: per-domain services are the one source of
        truth; the mesh-wide "Local services" pick is retired). A slug the local stack
        cannot run is not here (the row still records it for the cluster)."""
        chosen: set[str] = set()
        for r in self.domains or ():
            if isinstance(r, dict):
                svcs = r.get("optional_services") or ()
                if isinstance(svcs, (list, tuple)):
                    chosen.update(str(x) for x in svcs)
        return tuple(s for s in domain_local_slugs() if s in chosen)

    def mesh_plane_services(self) -> tuple[str, ...]:
        """The MESH-PLANE half of ``services`` (tor, anubis, wiki, edge-ai-tts,
        media-poisoner, egress-vpn — local_services.mesh_plane_slugs), plus any slug
        this catalogue does not know (validate() names it). () when no selection."""
        return split_selection(self.services)[1]

    def effective_services(self) -> tuple[str, ...] | None:
        """WHAT THE MESH RUNS: the union of the mesh-plane ``services`` and every
        recorded domain's own services. ONE function every reader asks (the profile
        switches below, the federation half, the stack node, the plan), so a domain's
        choice and the mesh's infrastructure cannot disagree.

        UNION, never subtraction: a domain slug still found in ``services`` (a caller
        that has not moved to per-domain rows yet — the GUI's old picker, the CLI's
        ``--services``) still runs. ``from_dict`` MIGRATES a saved one into the rows,
        so a reloaded record says it once.

        None — "no picker was ever used" — only when ``services`` is None AND no
        recorded domain chose anything: the legacy ``social``/``with_tor`` flags then
        rule and nothing federation-shaped is exported, byte-identical to before.
        With ``services`` None and a domain that chose something, the legacy flags
        become their slugs (``with_tor`` -> tor, ``social`` -> tuwunel) and join the
        union. When the rows add nothing new, ``services`` is returned AS GIVEN (same
        tuple, same order), so every pre-existing config reads exactly as before."""
        rows = self.domain_services_union()
        if self.services is None:
            if not rows:
                return None
            base: tuple[str, ...] = ((("tor",) if self.with_tor else ())
                                     + (("tuwunel",) if self.social else ()))
        else:
            base = tuple(self.services)
        extra = [s for s in rows if s not in base]
        if not extra and self.services is not None:
            return self.services
        chosen = set(base) | set(rows)
        known = local_slugs()
        return (tuple(s for s in known if s in chosen)
                + tuple(dict.fromkeys(s for s in base if s not in known)))

    def effective_social(self) -> bool:
        """Whether the `social` compose profile comes up. An explicit services
        selection decides it (the picker's Matrix row IS the social switch — one
        profile, six containers); with no selection the legacy flag still rules, so
        every pre-picker caller behaves exactly as it did."""
        sel = self.effective_services()
        if sel is None:
            return self.social
        return profile_flags(sel).get(PROFILE_SOCIAL, False)

    def effective_with_tor(self) -> bool:
        """Same rule as effective_social(), for the `tor` profile."""
        sel = self.effective_services()
        if sel is None:
            return self.with_tor
        return profile_flags(sel).get(PROFILE_TOR, False)

    def effective_phpbb(self) -> bool:
        """Same rule again, for the `phpbb` profile (PHPBB=1 -> STACK_ALT_PROFILE).

        No legacy flag to fall back on: unlike social/tor these slugs never had a
        pre-picker boolean, so with NO selection they are simply off — which keeps a
        pre-picker caller's stack byte-identical to before these profiles existed."""
        sel = self.effective_services()
        if sel is None:
            return False
        return profile_flags(sel).get(PROFILE_PHPBB, False)

    def effective_akkoma(self) -> bool:
        """Same rule, for the `akkoma` profile (AKKOMA=1 -> STACK_ALT_PROFILE)."""
        sel = self.effective_services()
        if sel is None:
            return False
        return profile_flags(sel).get(PROFILE_AKKOMA, False)

    def effective_games(self) -> bool:
        """Same rule, for the `games` profile (GAMES=1 -> STACK_GAMES_PROFILE).
        No legacy flag, like phpbb/akkoma: with no selection it is simply off."""
        sel = self.effective_services()
        if sel is None:
            return False
        return profile_flags(sel).get(PROFILE_GAMES, False)

    def effective_anubis(self) -> bool:
        """Same rule, for the `anubis` profile (ANUBIS=1 -> STACK_ALT_PROFILE)."""
        sel = self.effective_services()
        if sel is None:
            return False
        return profile_flags(sel).get(PROFILE_ANUBIS, False)

    def effective_tts(self) -> bool:
        """Same rule, for the `edge-ai-tts` profile (TTS=1). Threading this was
        MISSED when the row graduated (2026-08-14): the checkbox existed but
        exported nothing, so a checked box brought up no container."""
        sel = self.effective_services()
        if sel is None:
            return False
        return profile_flags(sel).get(PROFILE_EDGE_AI_TTS, False)

    def effective_poisoner(self) -> bool:
        """Same rule, for the `media-poisoner` profile (POISONER=1) — the AI
        media cloak. Threading this is NOT optional bookkeeping: the exact same
        link was missed for edge-ai-tts above, and the symptom is a checkbox
        that reports success and brings up nothing."""
        sel = self.effective_services()
        if sel is None:
            return False
        return profile_flags(sel).get(PROFILE_MEDIA_POISONER, False)

    def effective_egress_vpn(self) -> bool:
        """Same rule, for the `egress-vpn` profile (EGRESS_VPN=1 +
        EGRESS_VPN_CONF=<path> -> STACK_EGRESS_FLAGS)."""
        sel = self.effective_services()
        if sel is None:
            return False
        return profile_flags(sel).get(PROFILE_EGRESS_VPN, False)

    def applied_egress(self) -> "reach_apply.DockerEgress":
        """The egress a start APPLIES (``EGRESS_VPN`` + ``EGRESS_VPN_CONF``): the
        mesh's own tick and file, unless a domain that runs the mesh's one Mastodon
        chose an egress of its own (core/reach_apply — the egress VPN carries only
        Mastodon's outbound delivery, so those domains decide it). With no such
        choice this is exactly ``effective_egress_vpn()`` and ``egress_vpn_conf``."""
        return reach_apply.docker_egress(self)

    def federation_services(self) -> tuple[str, ...]:
        """The federation-mechanism half of the selection (catalogue order)."""
        return federation_selection(self.effective_services())

    def idp_external(self) -> bool:
        return self.idp != "casdoor"

    def effective_idp_jwks(self) -> str:
        """The JWKS URL the external threading advertises (explicit override, else
        the per-provider derivation — the ONE derivation config.py owns)."""
        return idp_effective_jwks(self.idp, self.idp_issuer.strip(),
                                  self.idp_jwks.strip())

    def resolved_domain(self) -> str:
        """The apex the minted Casdoor issuer/superadmin align with. In prod the
        operator-supplied ``cluster_domain`` (or brand default); in test the brand
        default (never surfaced as a public issuer — test issuer is localhost)."""
        return mesh_domain.resolve(self.cluster_domain, brand=self.brand)

    def issuer(self) -> str:
        """The Casdoor issuer the stack derives (Makefile ENV->issuer, mirrored here
        for the plan preview only — LocalStackNode/Makefile remain the authority)."""
        if self.is_prod():
            return f"https://id.{self.resolved_domain()}"
        return "http://localhost:8000"

    # ── JSON round-trip (the saved-mesh record; core/saved_meshes.py) ──────────
    # THE TRAP these two exist to hold: ``services`` and ``kind_addons`` are
    # ``tuple | None``, and None ("no picker was ever used" — profiles come from
    # the legacy social/with_tor booleans, nothing federation-shaped is exported,
    # `make kind-up` runs byte-identically) is NOT the same as () ("the operator
    # explicitly chose none", exported as the literal `none`). None is encoded as
    # JSON null and () as [], and BOTH directions are pinned by test — collapsing
    # them silently re-enables metrics-server and flips the profile semantics.
    _TUPLE_OR_NONE_FIELDS = ("services", "kind_addons")
    _TUPLE_FIELDS = ("web_locales", "own_idp_domains", "domain_services_reviewed", "member_default_roles")
    #: tuples of JSON objects (the recorded domain rows, #494).
    _DICT_TUPLE_FIELDS = ("domains",)
    _BOOL_FIELDS = ("social", "with_tor", "tor_release", "own_headscale", "wiki_offline")
    #: plain JSON objects (the superbrand block, #654).
    _DICT_FIELDS = ("superbrand", "login_look", "page_editors")

    def to_dict(self) -> dict:
        """Every field, JSON-shaped. A pure serialiser: it drops NOTHING — the
        saved-mesh record is what blanks ``auth_key`` (and says so in its
        ``blanked_secrets``), so that a round-trip through this pair is exact."""
        d = asdict(self)
        for k in self._TUPLE_OR_NONE_FIELDS:
            d[k] = None if d[k] is None else list(d[k])
        for k in self._TUPLE_FIELDS:
            d[k] = list(d[k] or ())
        for k in self._DICT_TUPLE_FIELDS:
            d[k] = [dict(x) for x in (d[k] or ())]
        d["planned_users"] = [dict(x) for x in (d.get("planned_users") or ())]
        return d

    @classmethod
    def from_dict(cls, d: dict) -> "LocalMeshBootstrapConfig":
        """The inverse of :meth:`to_dict`: unknown keys are FILTERED (a record from
        a newer Studio must still load), every declared-str field is coerced (a
        record is JSON on a writable disk), lists re-tuple, and null/[] keep
        their distinct meanings for the two ``tuple | None`` fields."""
        if not isinstance(d, dict):
            raise ValueError("bootstrap config must be a JSON object")
        known = {f.name: f for f in fields(cls)}
        vals = {k: v for k, v in d.items() if k in known}
        for k in cls._TUPLE_OR_NONE_FIELDS:
            if k in vals:
                v = vals[k]
                vals[k] = None if v is None else tuple(str(x) for x in v)
        for k in cls._TUPLE_FIELDS:
            if k in vals:
                vals[k] = tuple(str(x) for x in (vals[k] or ()))
        for k in cls._DICT_TUPLE_FIELDS:
            if k in vals:
                # a row that is not an object is junk from a hand-edited record: it
                # is dropped (fail-closed: the mesh records nothing it cannot read)
                # rather than turned into a row with a made-up name.
                vals[k] = tuple(_domain_record(x) for x in (vals[k] or ())
                                if isinstance(x, dict))
        if "planned_users" in vals:
            # a person that is not an object, or has no name, is junk: dropped
            raw = vals["planned_users"]
            vals["planned_users"] = tuple(
                r for r in (docker_people.person_record(x)
                            for x in (raw if isinstance(raw, (list, tuple)) else ()))
                if r is not None)
        for k in cls._BOOL_FIELDS:
            if k in vals:
                vals[k] = bool(vals[k])
        for k, clean in (("wiki_offline_hour", wiki_offline.clean_hour),
                         ("wiki_offline_keep", wiki_offline.clean_keep),
                         ("wiki_offline_cap_gb", wiki_offline.clean_cap_gb)):
            if k in vals:
                vals[k] = clean(vals[k])
        for k in cls._DICT_FIELDS:
            if k in vals and not isinstance(vals[k], dict):
                vals[k] = {}          # a hand-edited scalar is ABSENT, never a crash
        for k, f in known.items():
            if k in vals and f.type == "str" and not isinstance(vals[k], str):
                vals[k] = "" if vals[k] is None else str(vals[k])
        # ONE AUTHORITY PER PROFILE (#579). With a services TUPLE the picker's rows are
        # what decide the social/tor profiles (effective_social/effective_with_tor), and
        # the legacy booleans are ignored — so a record whose booleans disagree with its
        # own tuple (hand-edited, or written by a page that let them drift) loads as a
        # config that says two things: `with_tor=True, services=("tuwunel",)` brings up
        # NO hugmesh-tor while every reader of the raw flag believes it does. NORMALISED
        # here, not rejected: the tuple is what the saved mesh actually ran, and
        # refusing the record would strand an operator's saved mesh over bookkeeping.
        # services=None (CLI-made, "no picker was used") keeps the booleans as the
        # authority, untouched.
        if "page_editors" in vals:
            # only the known keys, as text (a saved mesh is lenient; validate() says what is wrong)
            vals["page_editors"] = page_editors.clean(vals["page_editors"])
        cfg = cls(**vals)
        cfg._migrate_domain_services()
        if cfg.services is not None:
            flags = profile_flags(cfg.effective_services())
            cfg.with_tor = bool(flags.get(PROFILE_TOR, False))
            cfg.social = bool(flags.get(PROFILE_SOCIAL, False))
        return cfg

    def _migrate_domain_services(self) -> None:
        """MIGRATION (2026-10-21, the retired "Local services" pick). A saved
        ``services`` selection's DOMAIN slugs (the per-domain catalogue) move into
        every recorded domain row that has no services of its own, and leave
        ``services``, which keeps the mesh-plane slugs only (a tuple stays a tuple,
        even an empty one). A record with no rows at all gets ONE row: the mesh's own
        domain, carrying the selection — what the Domains step records for an own
        domain that says something — and it is marked as walked, because before this
        the own domain was the implicit, already-reviewed cluster default and a saved
        Start never asked about it. Rows that chose their own services keep them. The
        mesh therefore runs exactly what it ran (``effective_services`` is the union);
        it is only said once. No domain slug in ``services`` (every record written by
        a per-domain screen, and every None) changes nothing."""
        if self.services is None:
            return
        dom, rest = split_selection(self.services)
        if not dom:
            return
        rows = [dict(r) for r in self.domains]
        for r in rows:
            if str(r.get("name") or "").strip() and not (r.get("optional_services") or []):
                r["optional_services"] = list(dom)
        own = (self.cluster_domain or "").strip() or self.resolved_domain()
        if not any(str(r.get("name") or "").strip() == own for r in rows):
            # the own domain was implicit (never a row): it gets its row first, as the
            # Domains step records it, and keeps the walked status it implicitly had
            rows.insert(0, {"name": own, "title": "", "idp": "superdomain",
                            "optional_services": list(dom)})
            if own not in self.domain_services_reviewed:
                self.domain_services_reviewed = ((own,)
                                                 + tuple(self.domain_services_reviewed))
        # A slug no row carries now (every row already had services of its own) would
        # silently stop running — services=[tor, tuwunel] with an own row of [phpbb]
        # lost Matrix (domain-ui skeptic 3). It joins the mesh's own domain row, where
        # a mesh-wide pick belongs, so the mesh still runs exactly what it ran.
        covered = {s for r in rows for s in (r.get("optional_services") or [])}
        orphans = [s for s in dom if s not in covered]
        if orphans:
            for r in rows:
                if str(r.get("name") or "").strip() == own:
                    r["optional_services"] = list(r.get("optional_services") or []) + orphans
                    break
        self.domains = tuple(rows)
        self.services = tuple(rest)


class LocalMeshBootstrap:
    """Orchestrates the from-scratch path by COMPOSING the gen scripts + LocalStackNode
    + LocalMeshNode. Lives beside LocalMeshNode and imports it — it adds NO compose
    invocation of its own (same discipline as LocalMeshNode)."""

    def __init__(self, generator_dir: str, cfg: LocalMeshBootstrapConfig | None = None,
                 *, project: str = "", host_ports: dict | None = None):
        self.generator_dir = os.path.abspath(generator_dir)
        self.cfg = cfg or LocalMeshBootstrapConfig()
        # The compose project and extra host ports of the stack node (both default to
        # the checkout's own mesh, threading nothing new). Set by the node-images lane
        # (core/images_mesh.py), whose mesh runs beside the checkout's under its own
        # project; see LocalStackNode.__init__.
        self.project = project
        self.host_ports = dict(host_ports or {})
        # Why this bootstrap must not ACT ("" = it may): set by for_record for a saved
        # mesh with its own compose project whose worktree or ports are not there
        # (core/images_mesh.bootstrap_for_record). guard_host_local, start_saved,
        # restore, down and clean refuse with it first — acting would otherwise mean
        # acting on the operator's checkout and its hugmesh-local.
        self.lane_refusal = ""
        # The stop of such a record whose worktree/ports are gone (set beside
        # lane_refusal by bootstrap_for_record): down() runs it instead of refusing —
        # a mesh whose worktree was deleted can still be UP and holding 8000, and it
        # stops by its own compose project label (images_mesh.AlongsideMesh.stop).
        self.lane_stop = None

    # ---- built from a saved-mesh record (core/saved_meshes.py) -------------------
    @classmethod
    def for_record(cls, generator_dir: str, rec,
                   auth_key: str = "") -> "LocalMeshBootstrap":
        """The bootstrap a saved-mesh record describes: its OWN config (never the
        form's re-collection), plus the one field a record never carries — the
        tailnet auth key, which the caller supplies. THE seam `mesh-restore` and the
        localcloud identity import share, so a saved mesh's services selection —
        tor included — is read the same way wherever a record becomes a mesh."""
        from . import saved_meshes
        if saved_meshes.is_own_project(rec):
            # A mesh with its OWN compose project (the node-image flow's
            # hugmesh-img-<id>): its project, ports and worktree — never the
            # checkout's hugmesh-local. A part that is gone becomes `lane_refusal`,
            # never a fall-back to the checkout. (No auth key: it runs as a test
            # mesh.) Not a raise: for_checkout reads configs through here and folds
            # an exception into the DEFAULT config.
            from . import images_mesh
            return images_mesh.bootstrap_for_record(generator_dir, rec)
        cfg = LocalMeshBootstrapConfig.from_dict(dict(getattr(rec, "config", None) or {}))
        if auth_key:
            cfg.auth_key = auth_key
        return cls(generator_dir, cfg)

    @classmethod
    def for_checkout(cls, generator_dir: str, hostname: str | None = None,
                     record_id: str = ""):
        """``(bootstrap, record-or-None)`` for the local mesh THIS checkout drives, as
        far as anything on disk can say: the newest saved-mesh record for this
        checkout and host whose mesh was UP when it was saved, else the newest draft
        (a record saved before its first bring-up — ``saved_mesh_source`` says so),
        else a default config (the brand default, no Tor). A newer draft never
        stands in for the mesh that ran: since 2026-10-21 the Saved meshes list
        saves the mesh being worked on with nothing up, and node images built from
        that draft would join a domain nothing ever served.

        ``record_id`` names the record to read instead (the node-image pages' picker);
        it must be one of this checkout's records, else the default choice is used.

        OFFLINE by contract (plain file reads — it runs in page ``initializePage``):
        the running stack is never probed. That is also its limit, stated where the
        answer is used: a record is the mesh AS SAVED, and ``capture()`` records the
        form's selection, not a docker probe of what is running (#309)."""
        from . import saved_meshes
        rec = None
        try:
            if record_id:
                rec = next((r for r in saved_meshes.records_for_checkout(
                    generator_dir, hostname=hostname) if r.id == record_id), None)
            if rec is None:
                # nothing ran: the picker's own row 0 (records_for_checkout puts a
                # record whose EARLIER version ran — an Overwrite made while nothing
                # ran — before a draft that never ran, each newest first)
                rec = (saved_meshes.latest_for_checkout(generator_dir, hostname=hostname,
                                                        ran_only=True)
                       or next(iter(saved_meshes.records_for_checkout(
                           generator_dir, hostname=hostname)), None))
        except Exception:                                  # noqa: BLE001 — offline read
            rec = None
        if rec is None:
            return cls(generator_dir), None
        try:
            return cls.for_record(generator_dir, rec), rec
        except (TypeError, ValueError):
            return cls(generator_dir), None

    # ---- resolved runtime paths (named in the plan so the operator sees them) ----
    @property
    def out_dir(self) -> str:
        return os.path.abspath(
            self.cfg.out_dir.strip()
            or os.path.join(self.generator_dir, "keys-out"))

    @property
    def vault_dir(self) -> str:
        return os.path.join(self.out_dir, "vault")

    @property
    def keys_dir(self) -> str:
        return os.path.join(self.out_dir, "keys")

    @property
    def secrets_json(self) -> str:
        return os.path.join(self.vault_dir, "secrets.json")

    def superadmin_login(self) -> tuple[str, str] | None:
        """(username, password) of the MINTED platform superadmin from the runtime
        secrets bundle, or None when no bundle exists (terminal-seeded stack — the
        deterministic e2e defaults apply there). Read fresh each call: the bundle
        is re-minted by every from-scratch bring-up. Used to bridge the suite's
        CASDOOR_SUPERADMIN_USERNAME / E2E_SUPERADMIN_PASSWORD (subprocess env,
        never argv, never logged)."""
        try:
            with open(self.secrets_json, encoding="utf-8") as fh:
                s = json.load(fh)
            entry = s[f"{self.cfg.brand}-pki"]["casdoor-superadmin"]
            user, pw = entry["username"], entry["password"]
        except (OSError, ValueError, KeyError, TypeError):
            return None
        return (user, pw) if user and pw else None

    def overlay_will_attach(self) -> bool:
        """The mesh overlay's tailscale service REQUIRES ``${TS_AUTHKEY:?}``, so it is
        only attached when a key is supplied — the prod path. In test/LAN-only mode
        it is skipped (the from-scratch platform still comes up fully without a key),
        and so it is for a mesh that runs its own headscale (it IS the tailnet)."""
        return (self.cfg.is_prod() and not self.runs_own_headscale()
                and bool(self.cfg.auth_key.strip()))

    def runs_own_headscale(self) -> bool:
        """A production mesh that runs its own tailnet control server."""
        return self.cfg.is_prod() and bool(self.cfg.own_headscale)

    def headscale_direct_url(self) -> str:
        """The login server other machines use to join this mesh's own headscale
        directly: ``https://hs.<domain>:<front door port>``, the Makefile's own default
        (compose.local.yaml's login-server label). "" when the mesh runs none."""
        if not self.runs_own_headscale():
            return ""
        # the port LocalStackNode publishes the front door on (a host_ports override,
        # else its 8488 default), read without building the node
        try:
            port = int((self.host_ports or {}).get("PUBLIC_HTTPS_PORT") or 8488)
        except (TypeError, ValueError):
            port = 8488
        return f"https://hs.{self.cfg.resolved_domain()}:{port}"

    # ---- composed drivers -------------------------------------------------------
    def _stack_node(self) -> LocalStackNode:
        # In prod, thread the resolved apex as DOMAIN so `make stack-up` derives the
        # SAME Casdoor issuer (https://id.<domain>) the secrets were minted for and
        # the plan advertised — otherwise the running issuer silently defaults to the
        # brand apex. In test the issuer is localhost, so DOMAIN is left empty.
        domain = self.cfg.resolved_domain() if self.cfg.is_prod() else ""
        # social/with_tor go through the config's effective_* rules so ONE fact
        # decides each profile: the services picker when there is one, the legacy
        # flags when there is not. `services` rides separately because the stack node
        # consumes only its FEDERATION half (an env pair for `make stack-seed`) — the
        # compose half has already become these two booleans by the time it gets here.
        # EGRESS: what the per-domain choices make of the mesh's tick (2026-10-21
        # round 2) — identical to the tick and its file when no domain that runs
        # Mastodon chose for itself (core/reach_apply.docker_egress)
        egress = self.cfg.applied_egress()
        return LocalStackNode(self.generator_dir, env=self.cfg.env,
                              social=self.cfg.effective_social(), domain=domain,
                              services=self.cfg.effective_services(),
                              source_mode=self.cfg.source_mode,
                              source_dir=self.cfg.source_dir,
                              web_locales=self.cfg.web_locales,
                              member_default_roles=self.cfg.member_default_roles,
                              login_theme_css=self.cfg.login_theme_css,
                              with_tor=self.cfg.effective_with_tor(),
                              with_phpbb=self.cfg.effective_phpbb(),
                              with_akkoma=self.cfg.effective_akkoma(),
                              with_games=self.cfg.effective_games(),
                              with_anubis=self.cfg.effective_anubis(),
                              with_tts=self.cfg.effective_tts(),
                              with_poisoner=self.cfg.effective_poisoner(),
                              with_egress_vpn=egress.on,
                              egress_vpn_conf=egress.conf,
                              java_libs=self.cfg.java_libs,
                              idp=self.cfg.idp,
                              idp_issuer=self.cfg.idp_issuer.strip(),
                              idp_client_id=self.cfg.idp_client_id.strip(),
                              idp_jwks=self.cfg.effective_idp_jwks(),
                              own_idp_domains=self.cfg.own_idp_domains,
                              kind_addons=self.cfg.kind_addons,
                              tor_domains=self.tor_domains(),
                              signin_methods=self.signin_methods_by_domain(),
                              app_env=self.app_env()[0],
                              external_idp_domains=self.external_idp_domains(),
                              superbrand_look=self.superbrand_look(),
                              own_pages=self.own_pages(),
                              own_greeter=self.own_row().get("public_greeter") is True,
                              own_menu=menu_placement.clean(self.own_row().get("menu_placement")),
                              look_brands=self.look_brands(),
                              page_editors_setting=self.cfg.page_editors,
                              discord_bot_token_file=self.cfg.discord_bot_token_file,
                              wiki_offline=self.cfg.wiki_offline,
                              wiki_offline_hour=self.cfg.wiki_offline_hour,
                              wiki_offline_keep=self.cfg.wiki_offline_keep,
                              wiki_offline_cap_gb=self.cfg.wiki_offline_cap_gb,
                              **({"project": self.project} if self.project else {}),
                              **({"host_ports": self.host_ports}
                                 if self.host_ports else {}),
                              **({"headscale": True}
                                 if self.runs_own_headscale() else {}))

    def own_row(self) -> dict:
        """The recorded ``domains`` row of the mesh's own domain (row 0 on the local-mesh route), or {}."""
        own = (self.cfg.cluster_domain or "").strip() or self.cfg.resolved_domain()
        for r in self.cfg.domains or ():
            if isinstance(r, dict) and str(r.get("name") or "").strip().lower() == own.lower():
                return r
        return {}

    def own_pages(self) -> list:
        """The mesh's own domain's public pages (hugmesh-generator#1652): its own ``domains`` row's
        ``pages`` (row 0 on this route), else the superbrand block's, only rows the one definition accepts (a saved mesh is lenient)."""
        own = (self.cfg.cluster_domain or "").strip() or self.cfg.resolved_domain()
        raw = None
        for r in self.cfg.domains or ():
            if isinstance(r, dict) and str(r.get("name") or "").strip().lower() == own.lower():
                raw = r.get("pages")            # the own domain's row (row 0 on this route)
        raw = raw or (self.cfg.superbrand or {}).get("pages")
        keep: list[dict] = []
        for page in public_pages.clean(raw):
            if (not public_pages.page_problem(page) and page["slug"] not in {q["slug"] for q in keep}
                    and len(keep) < public_pages.MAX_PAGES):
                keep.append(page)
        return keep

    def superbrand_look(self) -> dict:
        """What a domain with a look of its own starts from on the front door: the
        mesh's WHOLE look (``cfg.login_look``, the same look ``login_theme_css`` is made
        from) when the page carried it, so the domain keeps the mesh's header, footer,
        pictures and font that its Look tab shows as inherited; else the superbrand's
        recorded look (the record's eight look fields)."""
        whole = self.cfg.login_look
        if isinstance(whole, dict) and whole:
            return dict(whole)
        look = (self.cfg.superbrand or {}).get("look") or {}
        return dict(look) if isinstance(look, dict) else {}

    def idp_problems(self) -> list[str]:
        """The mesh identity provider's blockers, the lines validate() names for it.
        The Identity provider step shows them under its fields as they are typed."""
        out: list[str] = []
        # ── identity provider (I6.6) — the SAME fail-closed rules ImageConfig
        # enforces (external needs https issuer + client id; casdoor requires the
        # other fields EMPTY so the default env stays byte-identical).
        if self.cfg.idp not in IDP_CHOICES:
            out.append(f"idp must be one of {', '.join(IDP_CHOICES)} "
                       f"(got '{self.cfg.idp}').")
        elif not self.cfg.idp_external():
            for fld in ("idp_issuer", "idp_client_id", "idp_jwks"):
                if getattr(self.cfg, fld).strip():
                    out.append(f"{fld} is set but idp is 'casdoor' (the built-in "
                               "default) — clear it or pick an external provider.")
        else:
            iss = self.cfg.idp_issuer.strip()
            cid = self.cfg.idp_client_id.strip()
            jwks = self.cfg.idp_jwks.strip()
            if not iss or not _IDP_URL_RE.fullmatch(iss):
                out.append(f"idp={self.cfg.idp} requires an https:// issuer URL "
                           f"(got '{iss}').")
            if not cid or not _IDP_CLIENT_ID_RE.fullmatch(cid):
                out.append(f"idp={self.cfg.idp} requires a client id "
                           f"(allowlist [A-Za-z0-9._:/-], got '{cid}').")
            if jwks and not _IDP_URL_RE.fullmatch(jwks):
                out.append(f"idp_jwks must be an https:// URL (got '{jwks}') — "
                           "leave empty to derive the provider default.")
        return out

    def look_brands(self) -> list:
        """The added domains the HTTPS front door serves a look for, by Host
        (core/look_serving.py), in record order. The mesh's own domain never: its look
        is HUG_THEME_CSS, served by the sign-in page itself."""
        own = (self.cfg.cluster_domain or "").strip() or self.cfg.resolved_domain()
        return look_serving.served_brands(
            [r for r in (self.cfg.domains or ()) if isinstance(r, dict)], own)

    def external_idp_domains(self) -> list[tuple[str, str, str]]:
        """``[(name, issuer, brand id), ...]`` — the recorded domains that sign in
        through their OWN external provider (config.has_external_signin), in record
        order: what LocalStackNode adds to the gateways' APP_TENANCY_* registry (one
        issuer, one brand; no Casdoor is stood up). The mesh's own domain never (it
        signs in through the mesh), nor a row whose block does not pass
        ``domain_signin_problems`` (validate() names it), nor a second row on an issuer
        already taken."""
        own = (self.cfg.cluster_domain or "").strip() or self.cfg.resolved_domain()
        rows = [r for r in self.cfg.domains if isinstance(r, dict)]
        out: list[tuple[str, str, str]] = []
        seen: set[str] = set()
        for r in rows:
            name = str(r.get("name") or "").strip()
            if not name or name == own or not has_external_signin(r):
                continue
            if domain_signin_problems(r, self.cfg, rows):
                continue
            s = effective_signin(r, self.cfg)
            if s.issuer in seen:
                continue
            seen.add(s.issuer)
            out.append((name, s.issuer, brand_model.brand_id(r)))
        return out

    def app_env(self) -> tuple[dict[str, str], list[str]]:
        """``(stack variables, notes)`` for the recorded domains' app ATTRIBUTES
        (core/app_attributes.lane_env). The lane runs one copy of each app, so a setting two
        domains both edit takes the first domain's value and the note says so."""
        return app_attributes.lane_env(self.cfg.domains or ())

    def signin_methods_by_domain(self) -> list[tuple[str, list[str]]]:
        """``[(name, methods)]`` for every recorded domain, the mesh's own included: the ways it
        offers to sign in (``Domain.signin_methods``; password alone when none is chosen).
        What LocalStackNode threads as user-bff's ``APP_BFF_OAUTH_DOMAIN_METHODS`` (#1107)."""
        from .config import effective_signin_methods
        out = []
        for r in self.cfg.domains or ():
            if not isinstance(r, dict):
                continue
            name = str(r.get("name") or "").strip()
            if name:
                out.append((name, effective_signin_methods(r.get("signin_methods"))))
        return out

    def tor_domains(self) -> list[tuple[str, str, str]]:
        """``[(name, slug, tenant), ...]`` — the recorded domains with their OWN Tor
        front door (#582), minus the mesh's own domain (its front door is the primary
        onion). What LocalStackNode threads as TOR_ONION_DOMAINS and the plan prints;
        they do nothing unless Tor is on for the mesh."""
        own = (self.cfg.cluster_domain or "").strip() or self.cfg.resolved_domain()
        # The TENANT follows what this stack actually registers: a name is its own
        # brand only when it is in ``own_idp_domains`` (the list own_casdoor turns
        # into APP_TENANCY_HOSTS), whatever the recorded row's ``idp`` says — the
        # host map must never name a tenant the gateway has no issuer for.
        own_idp = ({n.strip() for n in self.cfg.own_idp_domains}
                   | {n for n, _i, _b in self.external_idp_domains()})
        rows = [dict(r, idp=("own" if (r.get("name") or "").strip() in own_idp
                             else "superdomain"))
                for r in self.cfg.domains]
        return tor_domain_entries(rows, own_name=own)

    # ---- the brand record (#654, D5) ---------------------------------------------
    def record(self) -> "brand_model.BrandRecord":
        """The brand record this mesh carries: ``brand``/``cluster_domain`` are the
        superbrand's id and public name, ``cfg.superbrand`` the rest of its block, the
        recorded domain rows its brands (brand_model.record_from_bootstrap)."""
        return brand_model.record_from_bootstrap(self.cfg)

    def makefile_holds_tor(self) -> bool:
        """Whether this checkout's Makefile reads the hold knob (a word-match on
        TOR_HOLD). Measured, never assumed: until the docker-mesh-tor lane lands the
        knob, `make stack-up TOR=1` starts hugmesh-tor on every env, and the plan must
        say so instead of promising a hold. The same pinning pattern as the
        --brand-record argv test (studio/tests/test_brand_record_copy_sites.py), which
        emits the flag exactly when a builder parses it."""
        try:
            with open(os.path.join(self.generator_dir, "Makefile"), encoding="utf-8") as fh:
                return re.search(r"\bTOR_HOLD\b", fh.read()) is not None
        except OSError:
            return False

    def tor_held(self) -> bool:
        """Whether this mesh's Tor addresses are really HELD at start (D14): the
        config asks for the hold AND the Makefile reads the knob."""
        return self.cfg.tor_hold_requested() and self.makefile_holds_tor()

    def _hand_over_tor_hold(self) -> None:
        """The Tor hold hand-over (#654, D14), run right before every `make stack-up`:
        TOR_HOLD=1 (D14's knob) reaches the Makefile for a production mesh with Tor
        on whose Go live was not pressed, and for nothing else; an ambient TOR_HOLD
        inherited from the shell is dropped, so a test mesh can never be held, nor a
        released one re-held, by an environment nobody chose. LocalStackNode builds
        its env from os.environ (the TS_AUTHKEY precedent in _start_seed_overlay).
        Passing the knob to a Makefile that does not read it yet changes nothing;
        the plan says which of the two this checkout is."""
        if self.cfg.tor_hold_requested():
            os.environ["TOR_HOLD"] = "1"
        else:
            os.environ.pop("TOR_HOLD", None)

    def _mesh_node(self) -> LocalMeshNode:
        return LocalMeshNode(self.generator_dir, LocalMeshConfig(
            auth_key=self.cfg.auth_key, node_name=self.cfg.node_name,
            login_server=self.cfg.login_server))

    # ---- source-tree coverage (Qt-free; drives the GUI source axis) -------------
    def expected_contexts(self) -> list[str]:
        """Repo dir names compose.local.yaml will build (see expected_build_contexts)."""
        return expected_build_contexts(self.generator_dir)

    def source_coverage(self) -> tuple[list[str], list[str]]:
        """(found, missing) expected build contexts under ``cfg.source_dir`` — only
        meaningful in 'existing' mode. found+missing == expected_contexts(). Never
        rounds up: a context counts as found only if the directory is really there."""
        expected = self.expected_contexts()
        base = self.cfg.source_dir.strip()
        if not base or not os.path.isdir(base):
            return [], expected
        found = [c for c in expected if os.path.isdir(os.path.join(base, c))]
        missing = [c for c in expected if c not in found]
        return found, missing

    # ---- brand-profile discovery (Qt-free) --------------------------------------
    def brand_conf_path(self) -> str:
        return os.path.join(self.generator_dir, "brands", f"{self.cfg.brand}.conf")

    def brand_has_conf(self) -> bool:
        """True when brands/<brand>.conf exists — the file gen-cluster-secrets.sh's
        `-f` guard sources. DEFAULT_BRAND has none, and that is correct (built-in
        defaults); this just reports the honest state rather than pretending."""
        return bool(self.cfg.brand.strip()) and os.path.isfile(self.brand_conf_path())

    # ---- guards -----------------------------------------------------------------
    @staticmethod
    def _in_cluster_pod() -> bool:
        """True when running inside a k8s pod. Bootstrapping is HOST-LOCAL (docker on
        the operator's machine) and cannot run in a cluster pod."""
        return bool(os.environ.get("KUBERNETES_SERVICE_HOST")) or \
            os.path.exists("/var/run/secrets/kubernetes.io")

    @staticmethod
    def teardown_refusal(osname: str | None = None) -> str:
        """Why Stop / 'Stop && clean Docker' / Restore cannot run in a NATIVE Windows
        Studio (the MSI): the WSL2 sentence 'Start a mesh…' already gives ("" anywhere
        else). Those three never reached guard_host_local, so they failed with a raw
        "[WinError 2]" (or advised 'Start a mesh…', which refuses there too). Public
        so the page refuses 'Stop && clean Docker' BEFORE its destructive
        confirmation. ``osname`` is ``os.name`` unless a test passes another — and is
        passed on only when given: the suite pins the host by swapping in
        partial(native_windows_blocker, osname=...), which an explicit None would undo."""
        if osname is None:
            return platform_info.native_windows_blocker("The local stack")
        return platform_info.native_windows_blocker("The local stack", osname=osname)

    def guard_host_local(self) -> tuple[bool, str]:
        """Refuse unless this is a host-local run with docker/compose/make present.
        Reuses LocalStackNode.available() (make + compose + stack file) and, when the
        overlay will attach, MeshNode.available() (the mesh compose template)."""
        if self.lane_refusal:
            return False, self.lane_refusal
        if self._in_cluster_pod():
            return False, ("Refusing to bootstrap a from-scratch mesh inside a cluster "
                           "pod — this is a HOST-LOCAL action (docker on the operator's "
                           "own machine).")
        ok, why = self._stack_node().available()
        if not ok:
            return False, why
        if self.overlay_will_attach():
            ok, why = MeshNode(self.generator_dir).available()
            if not ok:
                return False, why
        return True, ""

    def validate(self) -> list[str]:
        """Config problems that would stop an ``up`` (empty = OK). Courtesy preflight
        surfaced in the plan; ``up`` re-checks the same guards."""
        problems: list[str] = []
        if self.cfg.env not in ("test", "prod"):
            problems.append(f"ENV must be 'test' or 'prod' (got '{self.cfg.env}').")
        if not self.cfg.superadmin_username.strip():
            problems.append("Superadmin username must not be empty.")
        # the page editors' repositories (#1609): a setting the overlay could not use
        for why in page_editors.problems(self.cfg.page_editors):
            problems.append("Page editors: " + why + ".")
        for why in discord_bridge.problems(self.cfg.discord_bot_token_file,
                                           self.cfg.effective_social()):
            problems.append("Discord bridge: " + why + ".")
        # BRAND — a Vault path segment + a dot-sourced profile selector. BLOCK only the
        # shapes the tool itself hard-errors on (#387): empty (BASE=${BRAND:-hugmesh}
        # would silently mean something other than the UI shows) and non-DNS-label
        # (gen-keystores.sh:45-53 refuses to source brands/<brand>.conf). A brand with no
        # .conf is NOT blocked — the tool accepts it and exits 0 (see warnings()).
        brand = self.cfg.brand.strip()
        if brand and self.cfg.brand != brand:
            # the check below runs on the stripped text, but every consumer reads the
            # raw one: a trailing newline reached the Vault path and the profile name
            problems.append(f"Brand {self.cfg.brand!r} has a space or a line break at "
                            "an end; remove it.")
        if not brand:
            problems.append("Brand must not be empty — it is the secret/<BRAND>/ Vault "
                            "base path segment.")
        elif not _BRAND_DNS_LABEL.fullmatch(brand):
            problems.append(f"Brand '{brand}' is not a DNS label [a-z0-9-] — "
                            f"gen-keystores.sh refuses to source brands/{brand}.conf.")
        # SOURCE axis — BLOCK only where compose will certainly hard-error.
        sm = self.cfg.source_mode
        if sm not in ("clone", "existing"):
            problems.append(f"source_mode must be 'clone' or 'existing' (got '{sm}').")
        elif sm == "existing":
            sd = self.cfg.source_dir.strip()
            if not sd:
                problems.append("Building from an existing tree needs a directory — "
                                "an empty STACK_SRC would silently fall back to the "
                                "Makefile default and build the WRONG tree.")
            elif not os.path.isdir(sd):
                problems.append(f"Source tree not found: {sd} — compose hard-errors on "
                                f"a missing build context.")
            else:
                found, _missing = self.source_coverage()
                if not found:
                    problems.append(
                        f"{sd} holds NONE of the {len(self.expected_contexts())} "
                        f"expected build contexts (hugmesh-*) — almost certainly the "
                        f"wrong directory; compose errors on the first build context.")
        # SERVICES — refuse a slug the local docker stack has no mechanism for, WITH
        # the reason. Silently dropping it is the failure mode this whole axis exists
        # to kill: the operator would be told the mesh runs something it cannot.
        problems.extend(validate_selection(self.cfg.services))
        # EGRESS VPN — selected means a VALID provider conf must back it (the
        # container refuses to start without one, fail-closed; this preflight moves
        # that refusal from minutes into the up to the plan). Same sniff rules as
        # the entrypoint via core.egress_conf.
        # Checked only when the start USES the mesh's file: the domains that run the
        # mesh's one Mastodon can override the tick (core/reach_apply) — all direct
        # turns the container off, their own files replace the mesh's — and their
        # files are checked per domain below (domain_reach.egress_conf_problems).
        egress = self.cfg.applied_egress()
        mesh_conf = self.cfg.egress_vpn_conf.strip()
        mesh_file = os.path.abspath(os.path.expanduser(mesh_conf)) if mesh_conf else ""
        uses_mesh_file = (not egress.from_domains
                          or (egress.on and egress.conf in ("", mesh_file)))
        if self.cfg.effective_egress_vpn() and uses_mesh_file:
            _kind, err = validate_egress_conf(self.cfg.egress_vpn_conf.strip())
            if err:
                problems.append(f"Egress VPN is selected but has no usable config "
                                f"file: {err}")
        # FORM only. Whether a catalog actually EXISTS for a locale is checked by the
        # login-ui build itself (tools/i18n/emit-shipped-locales.mjs fails loudly on a
        # requested locale with no messages.<locale>.xlf). The catalogs live in that
        # repo, which is not even cloned yet at this point (`make stack-clone` fetches
        # it), so validating existence here would mean inventing a constraint this
        # config cannot honestly check — and getting it wrong in BOTH directions:
        # rejecting a locale the repo does have, or passing one it doesn't.
        for loc in self.cfg.web_locales:
            if not _LOCALE_RE.match(loc):
                problems.append(f"web locale '{loc}' is not a BCP-47-shaped tag "
                                f"(e.g. de, fr, pt-BR, en-XA).")
        # ── identity provider (I6.6): idp_problems() (the Identity provider step
        # shows the same lines as the person types)
        problems.extend(self.idp_problems())
        # ── per-domain OWN Casdoor (issue #47) — in the GUI these names come off
        # the validated Domains table, but the CLI/menu hand them in raw. Block
        # (with the reason) any name that is not a DNS name: own_casdoor.py would
        # otherwise derive a broken casdoor-<slug> service/issuer from it, and a
        # silent drop is the exact failure mode this axis exists to kill.
        for name in self.cfg.own_idp_domains:
            if not name.strip() or not all(
                    _BRAND_DNS_LABEL.fullmatch(lbl)
                    for lbl in name.strip().lower().split(".")):
                problems.append(
                    f"own-Casdoor domain '{name}' is not a DNS name (dot-"
                    f"separated [a-z0-9-] labels) — no casdoor-<slug> "
                    f"service/issuer can be derived from it.")
        # Two rows with one name, or a row named after the mesh's OWN apex (#494 fix
        # round). own_casdoor derives one compose service + one postgres volume per
        # NAME, so a duplicate emits the same casdoor-<slug> key twice on two ports,
        # and the own apex already signs in via the central Casdoor — an own one for
        # it maps APP_TENANCY_HOSTS to a phantom. The CLI collapses duplicates on
        # parse and the Studio refuses both inline; this is the backstop for a
        # hand-edited record or any other door.
        seen_idp: set[str] = set()
        apex = self.cfg.resolved_domain().strip().lower()
        for name in self.cfg.own_idp_domains:
            key = name.strip().lower()
            if not key:
                continue
            if key in seen_idp:
                problems.append(f"own-Casdoor domain '{name.strip()}' is listed twice "
                                "— each domain gets exactly one own Casdoor.")
            seen_idp.add(key)
            if key == apex:
                problems.append(
                    f"own-Casdoor domain '{name.strip()}' is this mesh's own domain — "
                    "it signs in via the central Casdoor and cannot have an own one.")
        # ── the brand record (#654): the id rule for every brand (D4), duplicate
        # ids, every look and ways block, and the secret scan (D5). The Docker start's
        # form of the save checks (docker_start): NO title rule, because on this path
        # a title reaches no sourced file and no sed (the compose overlay uses names
        # only; the generated profile refuses an unsafe title at its own write), and
        # the id length is _BRAND_DNS_LABEL's 63, not the record file's 59 — so a mesh
        # that started before the record existed still starts.
        if self.cfg.domains or self.cfg.superbrand:
            try:
                rec = self.record()
            except ValueError as e:
                problems.append(f"brand record: {e}")
            else:
                problems.extend(
                    f"brand record: {p}" for p in
                    brand_model.record_problems(
                        rec, profiles=brand_model.profile_names(self.generator_dir),
                        docker_start=True))
                problems.extend(
                    f"brand record: {p}" for p in
                    brand_model.secret_problems(
                        {"superbrand": self.cfg.superbrand,
                         "brands": list(self.cfg.domains)}, "record"))
        # ── per-domain sign-in and egress (2026-10-21): each recorded row's own
        # provider block follows the mesh-wide rules (config.domain_signin_problems,
        # the same checks as the idp block above), and a row whose egress names its
        # own provider file gets the same file check as the mesh's egress-vpn
        # (domain_reach.egress_conf_problems -> validate_egress_conf). A config with
        # no such row (every one written before) adds nothing here.
        rows = [r for r in self.cfg.domains if isinstance(r, dict)]
        for r in rows:
            problems.extend(domain_signin_problems(r, self.cfg, rows))
        problems.extend(domain_reach.egress_conf_problems(rows, self.cfg))
        # ONE egress tunnel, ONE Mastodon: two domains that share it and name
        # different provider files cannot both be honoured (core/reach_apply)
        conflict = self.cfg.applied_egress().conflict
        if conflict:
            problems.append("Egress VPN: " + conflict + ".")
        if self.cfg.is_prod():
            if not self.cfg.cluster_domain.strip():
                problems.append("prod requires a public cluster domain "
                                "(--cluster-domain) so the minted issuer/superadmin "
                                "align with the real apex.")
            if not self.cfg.own_headscale and not self.cfg.auth_key.strip():
                problems.append("prod requires a tailnet/headscale auth key "
                                "(--authkey-file) to attach the mesh overlay to the "
                                "real tailnet.")
        return problems

    def warnings(self) -> list[str]:
        """ADVISORY (never blocks — per the #387 rule these are shapes the tools accept
        and exit 0 on): a brand with no profile file, and an existing tree missing some
        of the build contexts compose will eventually ask for."""
        out: list[str] = []
        # the page editors' token file (#1609): missing is allowed (the editors then say so)
        why = page_editors.token_file_problem(self.cfg.page_editors)
        if why:
            out.append(why[0].upper() + why[1:] + ".")
        brand = self.cfg.brand.strip()
        if brand and _BRAND_DNS_LABEL.fullmatch(brand) and not self.brand_has_conf():
            if brand != DEFAULT_BRAND:
                out.append(
                    f"No brands/{brand}.conf profile — gen-cluster-secrets.sh runs fine "
                    f"with built-in defaults (the -f guard just skips sourcing), but "
                    f"MAIL_*/OAuth presets a profile would set stay unset.")
        if self.cfg.source_mode == "existing" and self.cfg.source_dir.strip() \
                and os.path.isdir(self.cfg.source_dir.strip()):
            found, missing = self.source_coverage()
            if found and missing:
                out.append(
                    f"{len(found)} of {len(found) + len(missing)} expected build "
                    f"contexts found under {self.cfg.source_dir.strip()} — compose "
                    f"builds fine until it reaches a missing one "
                    f"(missing: {', '.join(missing[:4])}"
                    + (", …" if len(missing) > 4 else "") + ").")
        # a domain with its own EXTERNAL provider (config.has_external_signin): the
        # stack trusts that provider's tokens for that domain only (one more pair in
        # APP_TENANCY_*), and that is ALL it does — the honest limits of
        # docs/IDENTITY-PROVIDERS.md, said here rather than implied.
        for name, _iss, _bid in self.external_idp_domains():
            r = next(x for x in self.cfg.domains
                     if isinstance(x, dict) and str(x.get("name") or "").strip() == name)
            s = effective_signin(r, self.cfg)
            out.append(
                f"{name} signs in through its own "
                f"{IDP_LABELS.get(s.provider, s.provider)}: this mesh accepts that "
                "provider's sign-ins for this domain only. The native login page, MFA "
                "step-up and role claims still need Casdoor (docs/IDENTITY-PROVIDERS.md), "
                "so sign in through the provider's own page.")
        # per-domain VPN and egress choices this start cannot honour, said plainly
        out.extend(reach_apply.reach_warnings(self.cfg, self.overlay_will_attach()))
        return out

    def preflight(self) -> list[str]:
        """Fail-fast COLD-BUILD readiness (LocalStackNode.preflight): docker daemon,
        BuildKit/buildx visibility in the EXACT env `make stack-up` will run with,
        disk headroom, and the private-maven prerequisites when the service images
        must cold-build. Returns SHORT actionable problems (empty = ready) — the
        alternative is the operator diagnosing a truncated compose-build tail.
        Unlike validate() (pure config), this probes the host, so it runs on
        ``up`` (and is callable from the GUI) but never on mere selection."""
        return self._stack_node().preflight()

    # ---- confirm-before-run manifest (PURE, no side effects) --------------------
    def plan(self) -> str:
        """A human-readable manifest of EXACTLY what an ``up`` will generate + start —
        side-effect-free. The GUI shows it in a read-only preview above the start
        button; the CLI prints it. Renders: (a) which scripts run + the out dir,
        (b) which compose projects come up, (c) ENV/issuer/domain, (d) the superadmin
        USERNAME + WHERE its freshly-minted password will be written (NEVER the value)."""
        c = self.cfg
        overlay = self.overlay_will_attach()
        lines: list[str] = []
        lines.append("Start a NEW local Docker mesh a NEW local Docker mesh FROM SCRATCH")
        lines.append("=" * 56)
        lines.append("")
        lines.append(f"ENV:        {c.env}"
                     + ("  (LAN-only / offline — the safe default)" if not c.is_prod()
                        else "  (REAL public domain)"))
        lines.append(f"Brand:      {c.brand}"
                     + (f"  ({c.superbrand.get('title')})" if c.superbrand.get("title")
                        else ""))
        # A prod mesh with no public apex has NO domain and NO issuer yet: validate()
        # refuses the start for exactly that reason (the BLOCKERS at the foot of this
        # plan). resolved_domain()/issuer() fall back to the brand default, which is
        # right for the test lane and for their other callers, but printed here it
        # read as a real "Domain: <brand apex> / Issuer: https://id.<brand apex>"
        # directly above the blocker saying none was given (GUI-21).
        apex_unset = c.is_prod() and not c.cluster_domain.strip()
        if apex_unset:
            lines.append("Domain:     (not set — required in prod)")
        else:
            lines.append(f"Domain:     {c.resolved_domain()}"
                         + ("" if c.is_prod()
                            else "  (brand default; not a public issuer in test)"))
            lines.append(f"Issuer:     {c.issuer()}")
        if c.page_editors:
            lines.append(page_editors.summary(c.page_editors))
        if c.discord_bot_token_file.strip():
            lines.append(discord_bridge.summary(c.discord_bot_token_file))
        lines.append(wiki_offline.summary(c.wiki_offline, c.wiki_offline_hour, c.wiki_offline_keep,
                                          c.wiki_offline_cap_gb))
        # I6.6: disclose the chosen IdP — and the honest external-mode limit
        # (the Makefile consumes all three vars, so token VALIDATION really
        # re-points at the external issuer/JWKS; the coupled login/MFA/role legs
        # do not move — docs/IDENTITY-PROVIDERS.md "Honest limits").
        lines.append(f"IdP:        {IDP_LABELS.get(c.idp, c.idp)}")
        if c.idp_external():
            lines.append(f"            issuer: {c.idp_issuer.strip()}")
            lines.append(f"            client: {c.idp_client_id.strip()}")
            lines.append(f"            jwks:   {c.effective_idp_jwks()}")
            lines.append("            Threaded as OIDC_ISSUER/OIDC_CLIENT_ID/OIDC_JWKS_URI env;")
            lines.append("            the Makefile maps them onto CASDOOR_ISSUER_URI/")
            lines.append("            CASDOOR_APP_CLIENT_ID/CASDOOR_JWKS_URI, so gateway + BFF")
            lines.append("            token VALIDATION runs against this external issuer/JWKS.")
            lines.append("            LIMIT: native login, MFA step-up and role claims stay")
            lines.append("            Casdoor-coupled (no full external login round-trip in the")
            lines.append("            test stack) — see docs/IDENTITY-PROVIDERS.md.")
        lines.append("Web login:  "
                     + (", ".join(c.web_locales) + " (+ English source)" if c.web_locales
                        else "English only (no translation catalogs shipped)"))
        lines.append("")
        lines.append("(1) GENERATE credentials (offline — VAULT_ADDR left unset):")
        lines.append(f"      {GEN_CLUSTER_SECRETS} --out {self.vault_dir}")
        lines.append("          -> Casdoor/ClickHouse/Uptrace secrets + the platform")
        lines.append(f"             superadmin, written to {self.secrets_json}")
        lines.append(f"      {GEN_PROVISION_KEYS} -o {self.keys_dir} --random")
        lines.append(f"          -> SSH keypairs + password hashes under {self.keys_dir}")
        lines.append("             (vault-seed/ private material stays VAULT-ONLY —")
        lines.append("              never baked, bundled, or logged by this bootstrap)")
        lines.append("")
        lines.append("(2) START the full platform stack (compose project via")
        lines.append("    tests/stack/compose.local.yaml — Casdoor + DB + gateway + BFFs):")
        if c.source_mode == "existing":
            found, missing = self.source_coverage()
            lines.append(f"      SOURCE: your existing tree {c.source_dir.strip()}")
            lines.append(f"              ({len(found)} of {len(found) + len(missing)} "
                         "expected build contexts found; STACK_NO_CLONE=1 — your")
            lines.append("               checkouts are NEVER fetched, updated, or reset)")
        else:
            lines.append("      SOURCE: download/update all repos into ./.stack-src")
            lines.append("              (make stack-clone — every compose service builds")
            lines.append("               from those real, buildable files)")
        # (a stray duplicate of this line — the pre-locale variant — shipped in the
        # i18n union-rebase; ONE line, with every knob it carries, is the contract)
        _wl = ",".join(c.web_locales)
        lines.append(f"      make stack-up   (ENV={c.env}, "
                     f"SOCIAL={'on' if c.effective_social() else 'off'}"
                     + f", TOR={'on' if c.effective_with_tor() else 'off'}"
                     + (f", HUG_WEB_LOCALES={_wl}" if _wl else "")
                     + (f", MEMBER_DEFAULT_ROLES={','.join(c.member_default_roles)}" if c.member_default_roles else "")
                     + (", HUG_THEME_CSS=<derived>" if c.login_theme_css.strip() else "")
                     + (f", OIDC_ISSUER={c.idp_issuer.strip()}"
                        f", OIDC_CLIENT_ID={c.idp_client_id.strip()}"
                        f", OIDC_JWKS_URI={c.effective_idp_jwks()}"
                        if c.idp_external() else "")
                     + (", OWN_CASDOOR=1" if c.own_idp_domains else "")
                     + ")")
        if c.effective_with_tor():
            lines.append("          -> also starts hugmesh-tor (the `tor` profile):")
            lines.append("             publishes the fe-gateway as a v3 .onion, reachable")
            lines.append("             in Tor Browser (no public IP/DNS/ports). The address")
            lines.append("             is reported at the end + via `make stack-onion`.")
            # per-domain onions (#582): one more HiddenService per Tor domain, each
            # registered in the gateway host map. Empty renders NOTHING.
            for name, slug, tenant in self.tor_domains():
                lines.append(f"             + {name}: its own onion (key ‘{slug}’), "
                             f"served as brand ‘{tenant}’")
            # production HOLDS the addresses until Go live (#654, D14) — ONLY once the
            # Makefile reads the knob; until then the plan says what really happens
            # (the confirm-before-run text must never promise a hold that is not
            # built). A test mesh starts them with the mesh as it always did.
            if self.tor_held():
                lines.append("             HELD: a production mesh starts no Tor address "
                             "until Go live (TOR_HOLD=1 is passed to make stack-up)")
            elif c.tor_hold_requested():
                lines.append("             NOT HELD YET: this production mesh publishes its "
                             "Tor address at start — this Makefile does not read TOR_HOLD, "
                             "so the production hold is not built yet (TOR_HOLD=1 is "
                             "passed for the day it is)")
            elif c.is_prod():
                lines.append("             starts with this mesh (Go live was pressed: no "
                             "hold is asked for)")
        elif self.tor_domains():
            lines.append("          -> NO onion for the Tor domains ("
                         + ", ".join(n for n, _s, _t in self.tor_domains())
                         + "): Tor is off for this mesh")
        if _wl:
            lines.append(f"          -> login-ui image ships i18n/{{{_wl}}}.json catalogs")
        if c.login_theme_css.strip():
            lines.append(f"          -> login-ui serves the CUSTOM login theme "
                         f"({len(c.login_theme_css)} chars of derived --sd-* css,")
            lines.append("             written to snap-theme.css at container start — "
                         "rebrand needs no rebuild)")
        # A domain's own look (core/look_serving.py): which added domains the HTTPS
        # front door answers with a stylesheet of their own, and the `make view` port
        # each one is opened on. No added domain renders NOTHING.
        _lb = self.look_brands()
        if _lb:
            served = look_serving.door_serves_looks(self.generator_dir)
            own = [b for b in _lb if b.has_own_look]
            lines.append("          -> domain looks (tests/stack/.looks/): "
                         + (", ".join(b.name for b in own) or "none of its own")
                         + (" served by Host at the HTTPS door" if served and own else "")
                         + ("" if served else
                            " — RECORDED ONLY: this checkout's front door does not "
                            "serve them"))
            if served:
                for b in _lb:
                    lines.append(f"             {b.name}: make view LANE=compose -> "
                                 f"{b.view_url} ("
                                 + ("its own look" if b.has_own_look
                                    else "the mesh's own look") + ")")
        # Per-domain OWN Casdoor (issue #47): disclose EXACTLY what the compose
        # lane derives — the same ports/issuers own_casdoor.py allocates and
        # LocalStackNode threads into APP_TENANCY_ISSUERS — so the plan and the
        # running stack cannot disagree. Empty (the default) renders NOTHING:
        # the superdomain-only plan stays byte-identical.
        if c.own_idp_domains:
            lines.append("          -> OWN-Casdoor domains (issue #47): each runs its "
                         "own Casdoor")
            lines.append("             (+ postgres) behind the `own-casdoor` profile; "
                         "every other")
            lines.append("             domain signs in via the superdomain Casdoor "
                         + ("(issuer not set yet — needs the prod domain"
                            if apex_unset else f"({c.issuer()}"))
            lines.append("             = tenant `default`):")
            # the stack node allocates by table position and reads no stored port
            # (#654): when the record stores a different one, say so here rather than
            # print a port this mesh will not publish on
            stored_ports = {str(r.get("name") or "").strip(): r.get("issuer_port")
                            for r in c.domains
                            if isinstance(r.get("issuer_port"), int)
                            and not isinstance(r.get("issuer_port"), bool)}
            for i, name in enumerate(c.own_idp_domains):
                lines.append(f"             * {name}: host port "
                             f"{own_casdoor.port_for(i)}, issuer "
                             f"{own_casdoor.issuer_for(name, i)}")
                if stored_ports.get(name) and stored_ports[name] != own_casdoor.port_for(i):
                    lines.append(f"               (the brand record stores sign-in port "
                                 f"{stored_ports[name]}; this mesh does not read it yet)")
        # Domains with their OWN external provider (2026-10-21): one more issuer=brand
        # pair each in the same registry; no Casdoor. Empty renders nothing.
        ext = self.external_idp_domains()
        if ext:
            lines.append("          -> domains with their own external sign-in (no "
                         "Casdoor; the gateways")
            lines.append("             accept that provider's tokens for that domain "
                         "only):")
            for name, iss, bid in ext:
                lines.append(f"             * {name}: issuer {iss} = tenant `{bid}`")
        # The DOMAINS the Studio's Domains step recorded (#494). Empty (the default,
        # and every flow that never opened the step) renders NOTHING. Since 2026-10-21
        # the per-domain services RUN on this lane: the mesh starts their union with
        # its own infrastructure, printed under SERVICES below.
        if c.domains:
            lines.append("          -> domains recorded with this mesh (per-domain "
                         "services RUN: the mesh")
            lines.append("             starts every one any domain chose — see "
                         "SERVICES below):")
            for row in c.domains:
                svcs = ", ".join(row.get("optional_services") or []) or "cluster default"
                title = row.get("title") or ""
                lines.append(f"             * {row.get('name', '')}"
                             + (f" ({title})" if title else "")
                             + f": sign-in={row.get('idp', 'superdomain')}, "
                             f"services: {svcs}")
        lines.append("      make stack-seed (provisions ROLE_SUPERADMIN with the minted")
        lines.append("                       password, bridged via env only)")
        # SERVICES — spelled out per mechanism, because the operator's two questions
        # ("does it start containers?" and "when does it take effect?") have opposite
        # answers for the two halves, and a single flat list would hide that.
        # THREE blocks, not two: the services table shows a third kind of row (the
        # DevOps/Kubernetes lane), and a confirm-before-run manifest that silently
        # omits rows the operator was just shown is describing a different mesh than
        # the one on screen. The third block is marked NOT-RUN rather than checkboxed,
        # which is the same thing the rows themselves say.
        fed = c.federation_services()
        fed_env = federation_env(c.effective_services())
        if c.effective_services() is not None:
            chosen = set(c.effective_services())
            lines.append("")
            lines.append("      SERVICES (compose profiles — start/stop containers here):")
            for slug in profile_slugs():
                lines.append(f"        [{'x' if slug in chosen else ' '}] {slug}"
                             f"  (--profile {by_local_slug(slug).profile})")
            lines.append("      SERVICES (federation registry — containers are ALWAYS up;")
            lines.append("                this flips federation_modules.enabled at seed):")
            for slug in federation_slugs():
                lines.append(f"        [{'x' if slug in fed else ' '}] {slug}"
                             f"  (module {by_local_slug(slug).module})")
            if fed_env:
                lines.append(f"        -> {FEDERATION_ENABLE_ENV}="
                             f"{fed_env[FEDERATION_ENABLE_ENV] or '(none)'}")
                lines.append(f"           {FEDERATION_DISABLE_ENV}="
                             f"{fed_env[FEDERATION_DISABLE_ENV] or '(none)'}")
                # No longer PENDING: seed-e2e.sh grew a leg-4 that consumes both
                # vars verbatim against the compose federation-db and reads the
                # registry back. The disclaimer that used to live here was true for
                # as long as the checkboxes did nothing; deleting it in the SAME
                # change that made them real is what keeps the surface and the
                # seeder from disagreeing again.
                lines.append("           (applied by `make stack-seed` — leg 4 sets "
                             "these rows and reads the registry back)")
            else:
                lines.append("        (matches what the registry ships — nothing to "
                             "flip, env unchanged)")
            if kind_slugs():
                lines.append("      SERVICES (DevOps lane — Kubernetes controllers;")
                lines.append("                NOT started by this bring-up):")
                for slug in kind_slugs():
                    lines.append(f"        [-] {slug}  {KIND_LANE_LABEL}")
                lines.append("        -> nothing here starts them and nothing here "
                             "can: they need")
                lines.append("           the local Kubernetes cluster. Use "
                             "'Start DevOps lane' on this")
                lines.append("           page — it is separate from, and changes "
                             "nothing about, the")
                lines.append("           docker mesh above.")
        # Per-domain VPN and egress (2026-10-21 round 2): what this start applies and
        # what it cannot. Empty (no domain chose either, and the egress is the mesh's)
        # renders NOTHING — the plan stays byte-identical.
        reach = reach_apply.plan_lines(c, overlay)
        if reach:
            lines.append("")
            lines.extend(reach)
        lines.append("")
        lines.append("(3) MESH OVERLAY (hugmesh-mesh compose project, tailscale):")
        if overlay:
            lines.append("      ATTACHED — prod + auth key supplied; joins the real tailnet"
                         + (f" via {c.login_server}" if c.login_server.strip() else ""))
        elif self.runs_own_headscale():
            lines.append("      NONE — this mesh runs its OWN headscale (HEADSCALE=1); no key")
            lines.append(f"      is asked for. Machines join directly at {self.headscale_direct_url()}")
            lines.append("      (a DNS-only record for hs. and that port open to this computer;")
            lines.append("      a Cloudflare tunnel cannot carry a join)"
                         + (" or over Tor at http://<onion>:"
                            f"{HEADSCALE_ONION_PORT} once the onion is published."
                            if c.effective_with_tor() else
                            ". Tor is off, so there is no Tor way in."))
        elif c.is_prod():
            # not "skipped, comes up fine": a prod start REFUSES without the key
            # (validate(), the BLOCKERS below) — the plan must not promise otherwise
            lines.append("      NOT SET — prod requires a tailnet/headscale auth key;")
            lines.append("      the start refuses until one is given (BLOCKERS below).")
        else:
            lines.append("      SKIPPED — LAN-only (no TS_AUTHKEY); the from-scratch")
            lines.append("      platform still comes up fully without a tailnet.")
        lines.append("")
        lines.append("(4) SERVE / EXPOSE (this bring-up serves the mesh LOCALLY):")
        lines.append(f"      Local front door once up: {self._stack_node().web_url}")
        # effective_*, never the raw flag (#586): with a services selection the tor ROW
        # decided the profile, so `with_tor` could say ON over a stack that starts no
        # hugmesh-tor (and OFF over one that does) — step (3) above already reads it
        # this way, and one plan must not say both things.
        if c.effective_with_tor():
            # #654: a Tor address is a way IN, not a public flip — the old line said
            # 'Public ... already ON', which is not what an onion does
            lines.append("      A Tor address is another way in to this mesh (the .onion")
            lines.append("      above): it opens no public port and needs no public")
            if self.tor_held():
                how = "It is HELD until Go live (a production mesh)."
            elif not c.is_prod():
                how = "It starts with this mesh (a test mesh)."
            elif c.tor_hold_requested():
                how = "It starts with this mesh (a production mesh; the hold is not built yet)."
            else:
                how = "It starts with this mesh (Go live was pressed)."
            lines.append("      IP or DNS. " + how)
            lines.append("      'Open public ports 80 and 443' is the separate public flip.")
        else:
            lines.append("      Public exposure is a SEPARATE, opt-in step — run Go Live")
            lines.append("      after this is up (Studio 'Go Live' page / `hugmesh-go-live`):")
            lines.append("        * tor-onion  — a Tor v3 onion service, no public")
            lines.append("                       IP/DNS/ports (or re-run this with Tor on)")
            lines.append("        * duckdns    — a common Dynamic-DNS host (dynamic IP)")
            lines.append("        * cloudflare-tunnel / byo-domain / router-portforward")
            lines.append("      All are registry-driven, so they appear in every front-end.")
        lines.append("")
        lines.append("SUPERADMIN identity:")
        lines.append(f"      username: {c.superadmin_username}")
        lines.append("      password: minted fresh (openssl rand) — written ONLY to")
        lines.append(f"                {self.secrets_json}")
        lines.append(f"                (under {c.brand}-pki -> casdoor-superadmin; the")
        lines.append("                 value is NEVER printed, logged, or committed)")
        lines.append("")
        lines.append(f"Creds land in a runtime dir: {self.out_dir}  (gitignored)")
        problems = self.validate()
        if problems:
            lines.append("")
            lines.append("BLOCKERS (fix before 'up'):")
            lines.extend(f"  - {p}" for p in problems)
        return "\n".join(lines)

    # ---- credential generation (subprocess; values never argv / never logged) ---
    def _gen_env(self) -> dict[str, str]:
        """Curated env for the gen scripts. VAULT_ADDR/VAULT_TOKEN are DELIBERATELY
        removed so the mint stays offline (USB/secrets.json only). BRAND +
        CASDOOR_SUPERADMIN_USERNAME steer gen-cluster-secrets.sh; CLUSTER_DOMAIN is
        pinned in prod so the issuer/superadmin align with the real apex (in test it
        is left to the brand default). NONINTERACTIVE=1 makes gen-provision-keys.sh
        skip every prompt."""
        env = os.environ.copy()
        env.pop("VAULT_ADDR", None)
        env.pop("VAULT_TOKEN", None)
        env["BRAND"] = self.cfg.brand
        env["CASDOOR_SUPERADMIN_USERNAME"] = self.cfg.superadmin_username
        env["NONINTERACTIVE"] = "1"
        if self.cfg.is_prod():
            env["CLUSTER_DOMAIN"] = self.cfg.resolved_domain()
        return env

    def generate_creds(self) -> tuple[bool, str]:
        """Run BOTH generators verbatim (cwd=generator_dir). Returns (ok, message).
        Secret VALUES only ever ride the scripts' internals + their output files —
        never this process's argv, and the curated env is never logged."""
        env = self._gen_env()
        for script, out_flag, out_dir, extra in (
                (GEN_CLUSTER_SECRETS, "--out", self.vault_dir, []),
                (GEN_PROVISION_KEYS, "-o", self.keys_dir, ["--random"])):
            cmd = ["bash", script, out_flag, out_dir, *extra]
            try:
                r = subprocess.run(cmd, cwd=self.generator_dir, env=env,
                                   capture_output=True, text=True, timeout=600)
            except (OSError, subprocess.SubprocessError) as e:
                return False, f"{script}: {e}"
            if r.returncode != 0:
                return False, f"{script} failed: {(r.stderr or r.stdout).strip()}"
        return True, f"credentials generated under {self.out_dir}"

    def read_superadmin(self, path: str | None = None) -> dict[str, str]:
        """Parse the minted ``<brand>-pki.casdoor-superadmin`` -> {username, password}
        from the offline bundle (stdlib json). Returns {} when unreadable/absent."""
        p = path or self.secrets_json
        try:
            with open(p, encoding="utf-8") as fh:
                data = json.load(fh)
        except (OSError, ValueError):
            return {}
        pki = data.get(f"{self.cfg.brand}-pki", {})
        sa = pki.get("casdoor-superadmin", {})
        if not isinstance(sa, dict):
            return {}
        return {"username": str(sa.get("username", "")),
                "password": str(sa.get("password", ""))}

    # ---- lifecycle --------------------------------------------------------------
    def m2_bootstrap(self, on_line=None, cancel=None) -> tuple[bool, list[str]]:
        """`make stack-m2-bootstrap` — the cold-build prerequisite preflight names
        ("run `make stack-m2-bootstrap` first"): builds the org-private maven
        artifacts FROM SOURCE and serves them from the local registry container.
        Exposed here so the GUI can run it — a from-scratch bring-up must never
        require a terminal detour. Streams via ``on_line``; ``cancel`` terminates
        the whole build process group."""
        ok, why = self.guard_host_local()
        if not ok:
            return False, [why]
        ok, msg = self._stack_node().m2_bootstrap(on_line=on_line, cancel=cancel)
        return ok, [f"[m2-bootstrap] {'ok' if ok else 'FAILED'}: {_tail(msg)}"]

    def _prepare(self, _note, on_line=None, cancel=None) -> bool:
        """guard -> validate -> host preflight (+ the m2 self-heal). Shared by
        :meth:`up` and :meth:`restore`, so a restore can never skip a gate an
        ``up`` runs. Every refusal STREAMS through ``_note`` (see :meth:`up` for
        why a plain return would be invisible in the GUI)."""
        ok, why = self.guard_host_local()
        if not ok:
            _note(why)
            return False
        held = self.fixed_port_refusal()
        if held:
            _note(held)
            return False
        problems = self.validate()
        if problems:
            for _ln in ["cannot start:", *(f"  - {p}" for p in problems)]:
                _note(_ln)
            return False

        # Host preflight BEFORE any side effect (no creds are minted for a host
        # that cannot build/run the stack). On failure the operator gets a SHORT
        # actionable plan — e.g. "run `make stack-m2-bootstrap` first" — instead
        # of a wall of compose noise 30 minutes into a doomed cold build.
        problems = self.preflight()
        # SELF-HEAL THE ONE PREREQUISITE WE CAN. After "Stop & clean" (or on a fresh
        # box) the ONLY blocker is usually the local private-maven registry, and the
        # fix is a button the operator has to know to press first — a cliff that made
        # "clean, then start a new mesh" look broken. If that is the sole problem, run
        # it here and re-check; anything else still refuses, because the rest of
        # preflight (docker daemon, buildx, disk headroom) is not ours to fix.
        if problems and all(M2_BOOTSTRAP_HINT in p for p in problems):
            _note("[m2-bootstrap] the private-maven registry is not up — building it "
                  "now (the one prerequisite of a cold build); this is exactly what "
                  "the 'Build maven prereqs (m2)' button does.")
            ok_m2, m2_log = self.m2_bootstrap(on_line=on_line, cancel=cancel)
            for _ln in m2_log:
                _note(_ln)
            if not ok_m2:
                _note("[m2-bootstrap] FAILED — nothing was generated or started.")
                return False
            problems = self.preflight()
        if problems:
            for _ln in ["preflight failed — nothing was generated or started. "
                        "Fix, then retry:",
                        *(f"  - {p}" for p in problems)]:
                _note(_ln)
            return False
        return True

    def _start_seed_overlay(self, _note, sa_user: str, sa_password: str,
                            seed_env: dict[str, str] | None = None,
                            on_line=None, cancel=None) -> bool:
        """stack-up -> stack-seed (password bridged via env) -> (prod) overlay ->
        tor onion -> the [done] line. The tail :meth:`up` and :meth:`restore`
        share; the ONLY difference between the two is what runs BEFORE it (mint
        fresh credentials, or reuse the saved ones)."""
        stack = self._stack_node()
        self._hand_over_tor_hold()
        ok, msg = stack.start(on_line=on_line, cancel=cancel)
        _note(f"[stack-up] {'ok' if ok else 'FAILED'}: {_tail(msg)}")
        if not ok:
            return False

        # Bridge BOTH the minted username and password into `make stack-seed` (env
        # only, never argv): the username so seed-e2e provisions the ROLE_SUPERADMIN
        # persona under the login the plan/log/secrets advertise (not the hardcoded
        # e2e-superadmin default), the password so it is actually usable.
        env = {
            SEED_SUPERADMIN_USERNAME_ENV: sa_user,
            SEED_SUPERADMIN_PASSWORD_ENV: sa_password,
        }
        env.update(seed_env or {})
        ok, msg = stack.seed(env, on_line=on_line, cancel=cancel)
        _note(f"[stack-seed] {'ok' if ok else 'FAILED'}: {_tail(msg)}")
        if not ok:
            return False

        if self.overlay_will_attach():
            mesh = self._mesh_node()
            # MeshNode.start() reads os.environ["TS_AUTHKEY"] for its guard +
            # compose interpolation (LocalMeshNode stages it into .env but does not
            # export it — same gap local_mesh.main() closes before start()).
            os.environ[ENV_AUTHKEY] = self.cfg.auth_key.strip()
            ok, msg = mesh.start()
            _note(f"[mesh-overlay] {'ok' if ok else 'FAILED'}: {_tail(msg)}")
            if not ok:
                return False
        elif self.runs_own_headscale():
            _note(f"[headscale] this mesh runs its own tailnet. Machines join directly at "
                  f"{self.headscale_direct_url()} (a DNS-only record for hs. and that "
                  "port open to this computer; a Cloudflare tunnel cannot carry a join)"
                  + (", or over Tor once the onion is published."
                     if self.cfg.effective_with_tor() else
                     ". Tick Tor on Mesh infrastructure to also let them join over Tor."))
        else:
            _note("[mesh-overlay] skipped (LAN-only / no auth key)")

        # Tor onion — report the minted .onion once the hugmesh-tor service
        # publishes it (tor bootstraps + uploads the descriptor in ~30s). Never
        # fatal: a slow/absent publish just tells the operator how to read it later.
        # effective_*, not the raw flag: with a services selection the tor ROW is what
        # decided whether hugmesh-tor was started, so reading `with_tor` here would
        # wait for (or skip) an onion that disagrees with the profile actually brought
        # up — the stack node already went through the same rule.
        if self.cfg.effective_with_tor():
            onion = self._await_onion(stack, _note, cancel)
            if onion:
                _note(f"[tor] onion published — reachable in Tor Browser: {onion}")
                tor_login = headscale_onion_login(onion)
                if self.runs_own_headscale() and tor_login:
                    _note(f"[headscale] join over Tor at {tor_login} (the joining "
                          "machine needs a route into Tor: a SOCKS proxy for tailscaled)")
            else:
                _note("[tor] onion still publishing — read it later with "
                      "`make stack-onion` (or tests/stack/tor-onion/hostname)")

        _note(f"[done] platform up. Front door: {self._stack_node().web_url}  "
              f"| Casdoor issuer: {self.cfg.issuer()}")
        return True

    def up(self, on_line=None, cancel=None) -> tuple[bool, list[str]]:
        """The from-scratch bring-up. Returns (ok, log-lines). NO secret VALUE ever
        appears in the log lines — only the username + the path its password landed
        in. Order: guard -> generate -> read superadmin -> stack-up -> stack-seed
        (password bridged via env) -> (prod) attach overlay.

        ``on_line`` streams progress AS IT HAPPENS (creds milestones + the live
        `make` output) — without it a cold bring-up is an hour of silence ending in
        one text blob; ``cancel`` terminates the running build's process group."""
        log: list[str] = []

        def _note(line: str) -> None:
            log.append(line)
            if on_line is not None:
                on_line(line)
        # NOTE: these refusals MUST stream via _note(). _MeshWorker's stream mode
        # deliberately discards the returned lines (they normally already streamed),
        # so a plain `return False, [...]` here is INVISIBLE in the GUI — the operator
        # sees the "generating credentials…" line and then nothing at all.
        if not self._prepare(_note, on_line=on_line, cancel=cancel):
            return False, log

        ok, msg = self.generate_creds()
        _note(f"[creds] {msg}")
        if not ok:
            return False, log

        sa = self.read_superadmin()
        if not sa.get("password"):
            _note(f"[creds] could not read the minted superadmin from "
                  f"{self.secrets_json}")
            return False, log
        # NOTE: log the USERNAME + WHERE the password is — never the value.
        _note(f"[creds] minted superadmin '{sa['username']}' "
              f"(password in {self.secrets_json})")

        ok = self._start_seed_overlay(_note, sa["username"], sa["password"],
                                      on_line=on_line, cancel=cancel)
        self._planned_people(ok, _note)
        return ok, log

    def _planned_people(self, started: bool, _note) -> None:
        """Once the mesh has started, give each person planned in the Users tab an
        account (core/docker_people). It never fails the start: the mesh is up, and a
        person left out is named in the log with the reason."""
        if started and self.cfg.planned_users:
            docker_people.create_planned_people(self.cfg, self.generator_dir, _note)

    # ── saved meshes (core/saved_meshes.py) ──────────────────────────────────
    def e2e_credentials_path(self) -> str:
        """``<generator_dir>/.e2e-credentials`` — the run-state file the seeder
        writes and every later seed reads (tests/stack/e2e-password.sh)."""
        from .saved_meshes import E2E_CREDENTIALS_BASENAME
        return os.path.join(self.generator_dir, E2E_CREDENTIALS_BASENAME)

    def _put_saved_credentials_back(self, rec, _note) -> None:
        from . import saved_meshes
        restored = saved_meshes.put_copies_back(
            rec, e2e_target=self.e2e_credentials_path(),
            secrets_target=self.secrets_json)
        if restored:
            _note("[creds] put the saved credential file(s) back in place: "
                  + ", ".join(restored) + " (0600; values never logged)")

    def _live_plan(self, rec, _note):
        """Re-decide the saved-mesh plan on the WORKER, from what is on the machine
        NOW — never from the row's probe-time answer, which is as old as the last
        page entry or ``_mesh_up`` flip (hours, easily). Two facts a stale plan
        hides: a mesh brought up from a terminal since the row was read (a start
        over it stacks a second project on the same compose name; a restore
        re-seeds the LIVE mesh's passwords), and volumes cleaned since (a warm
        start would create EMPTY volumes and no seed runs, while the log says
        "reattaching"). Same gatherer, same pure decision as the row
        (:func:`.saved_meshes.probe_state` / :func:`.saved_meshes.restore_plan`),
        so the two can never disagree about what a case IS. None = nothing could
        be established, and the caller refuses: a claim about the operator's data
        that nothing established is the page's own rule."""
        from . import saved_meshes
        try:
            facts = saved_meshes.probe_state(rec)
            plan = saved_meshes.restore_plan(rec, **facts)
        except Exception as exc:                      # noqa: BLE001 — refuse, never raise
            _note("[saved-mesh] refused — what is on this machine could not be "
                  f"established ({type(exc).__name__}: {exc}); nothing was started.")
            return None
        if plan.mode == saved_meshes.MODE_UNKNOWN:
            # A fact docker did not ANSWER (None) is not a fact: it used to read as
            # "volumes gone, nothing running" -> a RESEED plan -> `stack-up` +
            # `stack-seed` over a mesh that was merely slow to answer (#361). No
            # exception is raised for that, so this is where it must refuse.
            _note(f"[saved-mesh] refused — {plan.sentence} Nothing was started or "
                  "seeded.")
            return None
        return plan

    def start_saved(self, rec, on_line=None, cancel=None) -> tuple[bool, list[str]]:
        """The WARM restore (saved-mesh case 1: volumes + images present, after
        'Stop mesh'): ``stack.start()`` ONLY — no credentials are minted and no
        seed runs, so identity, rooms and posts come back exactly as they were.

        Re-checked HERE, on the worker, that it still IS case 1 (:meth:`_live_plan`):
        the row's Start was decided when the row was probed, not when it was
        pressed.

        The one guard: if the on-disk ``.e2e-credentials`` no longer matches the
        record AND the record kept a copy, the copy is put back first — without
        that the next seed from this page mints a second password and every persona
        401s (seed-e2e.sh leg 1c, exit 3). No copy -> the current file is used and
        the log says so. EXCEPT when a completed seed reconciled these volumes to
        the file now on disk (its seed stamp still matches it — a terminal `make
        stack-seed` since the save rotates the file and re-passwords every live
        identity): then the copy is the stale one, and the record follows the file
        (:func:`.saved_meshes.follow_reseeded_credentials`) instead."""
        log: list[str] = []

        def _note(line: str) -> None:
            log.append(line)
            if on_line is not None:
                on_line(line)
        from . import saved_meshes
        ok, why = self.guard_host_local()
        if not ok:
            _note(why)
            return False, log
        held = self.fixed_port_refusal()
        if held:
            _note(held)
            return False, log
        plan = self._live_plan(rec, _note)
        if plan is None:
            return False, log
        if plan.mode == saved_meshes.MODE_RESEED:
            _note("[saved-mesh] refused — the record's data volumes are not all here "
                  f"any more ({plan.volumes_text}): a warm start would create EMPTY "
                  "volumes and no seed runs. Use 'Restore (reseed)' for this record. "
                  "Nothing was started.")
            return False, log
        if plan.mode != saved_meshes.MODE_START:
            _note(f"[saved-mesh] refused — {plan.sentence} Nothing was started.")
            return False, log
        if rec.has_credential_copies():
            # A completed seed since the save (it rotated the file and reconciled
            # these very volumes to it) makes the record follow the file; only a
            # file nothing seeded is replaced by the saved copy.
            if saved_meshes.follow_reseeded_credentials(
                    rec, e2e_target=self.e2e_credentials_path()):
                _note("[creds] a completed seed reconciled this mesh's volumes to "
                      f"the current {os.path.basename(self.e2e_credentials_path())} "
                      "(seed stamp) — the record's saved copy now follows it "
                      "instead of being put back over it (values never logged)")
            self._put_saved_credentials_back(rec, _note)
        else:
            _note("[creds] no credential copy in this record — the current "
                  f"{os.path.basename(self.e2e_credentials_path())} is used as it is")
        _note(f"[saved-mesh] starting '{rec.label}' — reattaching its "
              f"{rec.volume_count()} data volume(s); nothing is re-minted or re-seeded")
        stack = self._stack_node()
        self._hand_over_tor_hold()
        ok, msg = stack.start(on_line=on_line, cancel=cancel)
        _note(f"[stack-up] {'ok' if ok else 'FAILED'}: {_tail(msg)}")
        if ok:
            _note(f"[done] platform up. Front door: {stack.web_url}  "
                  f"| Casdoor issuer: {self.cfg.issuer()}")
        self._planned_people(ok, _note)
        return ok, log

    def restore(self, rec, on_line=None, cancel=None,
                osname: str | None = None) -> tuple[bool, list[str]]:
        """The COLD restore (saved-mesh case 2: volumes gone, after 'Stop && clean
        Docker'): the :meth:`up` sequence MINUS ``generate_creds``.

        This is the single most important correctness point of the saved-mesh
        lane: ``up()`` ALWAYS re-mints ``secrets.json``, so a restore routed
        through it would overwrite the very bundle the record points at. Here the
        saved copies (when the record kept any) are put back in place, the
        superadmin is READ (never minted) and the seed runs with
        :func:`.saved_meshes.restore_env` merged in — env only, never argv, never a
        log line. Refuses with one sentence when the record declares copies that
        are no longer on disk."""
        from . import saved_meshes
        log: list[str] = []

        def _note(line: str) -> None:
            log.append(line)
            if on_line is not None:
                on_line(line)
        # A record with its own compose project whose worktree/ports are gone: refuse
        # before ANY probe or advice — nothing here may fall back to the checkout.
        if self.lane_refusal:
            _note(f"[restore] refused — {self.lane_refusal}")
            return False, log
        # FIRST on native Windows, as start_saved does: the checks below end in advice
        # ('Start a mesh…') that refuses there too, and _prepare (the only other
        # place restore meets guard_host_local) comes after them.
        blocker = self.teardown_refusal(osname)
        if blocker:
            _note(blocker)
            return False, log
        missing = [p for p in rec.credential_copies() if not os.path.isfile(p)]
        if missing:
            _note("[restore] refused — this record declares saved credential files "
                  "that are no longer on disk: "
                  + ", ".join(os.path.basename(p) for p in missing)
                  + ". Restoring anyway would seed different passwords than the "
                    "record promises; delete the record or put the files back.")
            return False, log
        # A mesh that came up since the row was probed: a restore over it would
        # run `make stack-seed` with THIS record's credentials against the live
        # mesh's identities — every one of its users re-passworded. The page's
        # gate is probe-time; this one is now.
        plan = self._live_plan(rec, _note)
        if plan is None:
            return False, log
        if plan.mode == saved_meshes.MODE_BLOCKED:
            _note(f"[restore] refused — {plan.sentence} Nothing was started or seeded.")
            return False, log
        # A record saved before its mesh ever ran (the Saved meshes list saves the mesh
        # being worked on, 2026-10-21) has no minted superadmin anywhere: refuse HERE,
        # from two file reads, rather than after _prepare's preflight and m2 self-heal
        # (minutes of docker) only to refuse at the same question below.
        if not (saved_meshes.restore_env(rec).get(SEED_SUPERADMIN_PASSWORD_ENV)
                or self.read_superadmin().get("password")):
            remedy = (f"Start it again with `python -m hugmesh_studio.core.images_mesh "
                      f"start {getattr(rec, 'id', '')} --not-building`, which mints "
                      "one in its own worktree."
                      if self._own_project() else
                      "Load it into the form and use 'Start a mesh…' to mint one.")
            _note("[restore] refused — no superadmin password is available: the "
                  f"secrets bundle at {self.secrets_json} is not there and this record "
                  "kept no copy (a mesh saved before its first bring-up has none yet). "
                  f"{remedy} Nothing was started or seeded.")
            return False, log
        if not self._prepare(_note, on_line=on_line, cancel=cancel):
            return False, log

        if rec.has_credential_copies():
            self._put_saved_credentials_back(rec, _note)
        env = saved_meshes.restore_env(rec)
        sa = self.read_superadmin()
        user = (env.get(SEED_SUPERADMIN_USERNAME_ENV) or sa.get("username")
                or self.cfg.superadmin_username)
        password = env.get(SEED_SUPERADMIN_PASSWORD_ENV) or sa.get("password") or ""
        if not password:
            _note("[creds] no superadmin password is available: the secrets bundle "
                  f"at {self.secrets_json} is gone and this record kept no copy — "
                  "use 'Start a mesh…' to mint a new one.")
            return False, log
        # NOTE: log the USERNAME + WHERE the password came from — never the value.
        _note(f"[creds] reusing superadmin '{user}' "
              + ("from the record's saved copy"
                 if SEED_SUPERADMIN_PASSWORD_ENV in env else
                 f"from {self.secrets_json}")
              + " — nothing is re-minted")
        env.pop(SEED_SUPERADMIN_USERNAME_ENV, None)
        env.pop(SEED_SUPERADMIN_PASSWORD_ENV, None)
        ok = self._start_seed_overlay(_note, user, password, seed_env=env,
                                      on_line=on_line, cancel=cancel)
        self._planned_people(ok, _note)
        return ok, log

    def restart_saved(self, rec, on_line=None, cancel=None) -> tuple[bool, list[str]]:
        """RESTART a mesh made before: one press, whatever it is doing now.

        :meth:`start_saved` and :meth:`restore` both refuse a mesh whose compose
        project has containers up ("stop it first"), and that is the usual state of
        an earlier mesh: 43 of the stack's services are ``restart: unless-stopped``,
        so after a reboot (or a Studio that exited while the mesh ran) Docker brings
        them back by itself, half of them crash-looping on what is not up yet. The
        operator then had to find 'Stop mesh', press it, and walk back to a Start
        that only the Saved meshes step offers. Here the stop is part of the verb:

        1. the live plan (:meth:`_live_plan`) is read; UNKNOWN refuses as always,
           and so does BLOCKED for any reason other than "it is running";
        2. running -> ``stack.stop()`` (``make stack-halt``: containers stop, every
           data volume is KEPT). The tailnet overlay is NOT stopped: neither start
           path brings it back, so stopping it would turn a restart into a loss;
        3. :meth:`start_saved` (volumes + images here: reattach, nothing re-minted
           or re-seeded) or :meth:`restore` (data gone: bring up + seed from the
           record), each of which re-reads the plan itself after the stop.
        """
        from . import saved_meshes
        log: list[str] = []

        def _note(line: str) -> None:
            log.append(line)
            if on_line is not None:
                on_line(line)
        if self.lane_refusal:
            _note(f"[restart] refused — {self.lane_refusal}")
            return False, log
        blocker = self.teardown_refusal()
        if blocker:
            _note(blocker)
            return False, log
        plan = self._live_plan(rec, _note)
        if plan is None:
            return False, log
        if not plan.can_restart():
            _note(f"[restart] refused — {plan.sentence} Nothing was stopped or started.")
            return False, log
        if plan.running:
            if _cancel_requested(cancel):
                _note("[restart] cancelled — nothing was stopped.")
                return False, log
            stack = self._stack_node()
            _note(f"[restart] '{rec.label or rec.id}' is running now — stopping it "
                  "first (make stack-halt: containers stop, every data volume is kept)")
            ok, msg = stack.stop()
            _note(f"[restart] stop {'ok' if ok else 'FAILED'}: {_tail(msg)}")
            if not ok:
                _note("[restart] the mesh could not be stopped, so nothing was "
                      "started.")
                return False, log
            plan = self._live_plan(rec, _note)
            if plan is None:
                return False, log
            if plan.running:
                _note("[restart] refused — containers of this mesh are still up after "
                      "the stop, so starting it again would run two copies. Nothing "
                      "was started.")
                return False, log
        if _cancel_requested(cancel):
            _note("[restart] cancelled after the stop — the mesh is stopped and its "
                  "data is kept; Restart again to start it.")
            return False, log
        if plan.mode == saved_meshes.MODE_RESEED:
            ok, more = self.restore(rec, on_line=on_line, cancel=cancel)
        else:
            ok, more = self.start_saved(rec, on_line=on_line, cancel=cancel)
        log.extend(more)       # already streamed when on_line is set; kept for the CLI
        return ok, log

    def _await_onion(self, stack, note, cancel, timeout_s: int = 45) -> str:
        """Poll the stack for the published .onion URL, up to ``timeout_s`` (tor
        needs ~30s to bootstrap + upload the v3 descriptor). Returns the URL, or ""
        if it has not appeared yet / was cancelled. Cancel-aware; 1s granularity.

        ``cancel`` is the GUI's ``threading.Event`` (gui/pages/localmesh.py ``_launch``),
        the same handle LocalStackNode._make reads with ``.is_set()``. This line used to
        CALL it, so every Tor-on bring-up from the GUI died here with "TypeError:
        'Event' object is not callable" right after a successful seed (operator log
        20261031-101210). :func:`_cancel_requested` reads either shape."""
        deadline = time.monotonic() + timeout_s
        announced = False
        while time.monotonic() < deadline:
            if _cancel_requested(cancel):
                return ""
            url = stack.onion_url()
            if url:
                return url
            if not announced:
                note("[tor] waiting for the onion descriptor to publish (~30s)…")
                announced = True
            time.sleep(1)
        return stack.onion_url()

    def down(self, osname: str | None = None) -> tuple[bool, list[str]]:
        """Stop BOTH composed projects: the stack (``make stack-halt`` — the
        volumes are KEPT, see LocalStackNode.stop) + the mesh overlay
        (LocalMeshNode.stop()). ``clean()`` is the one that drops volumes."""
        log: list[str] = []
        # FIRST, before any stop path (the record's own lane included): a native
        # Windows Studio stops nothing. One sentence, nothing touched: a mesh seen
        # here was started from the WSL2 Studio on the same Docker engine, and that
        # Studio is the one to stop it. (The lane_stop path used to run before this
        # gate, so a record whose worktree was gone ran `docker compose ... down`
        # from a native Windows Studio — #937 refute, round 4.)
        blocker = self.teardown_refusal(osname)
        if blocker:
            return False, [blocker]
        if self.lane_refusal:
            if callable(self.lane_stop):
                # the record's own stop: by compose project label, never the
                # checkout's mesh and never the overlay (PR #937 round 4)
                return self.lane_stop()
            return False, [self.lane_refusal]
        stack = self._stack_node()
        # WHAT the stop did, in words. `make stack-down` echoes its whole STACK_ENV
        # command line and compose says nothing when there is nothing to remove, so a
        # successful stop rendered as a wall of env vars and no outcome — reported as
        # "tried stopping and nothing happened". Sample the state FIRST, then say so.
        before = stack.status()
        ok_stack, msg = stack.stop()
        if ok_stack:
            log.append("[stack-down] ok: " + (f"stopped the platform stack ({before.detail}) "
                                              f"and kept its volumes (make stack-halt)"
                                              if before.running else
                                              "nothing was running — no containers to stop"))
        else:
            log.append(f"[stack-down] FAILED: {_tail(msg)}")
        ok_mesh, msg = self._overlay_stop()
        log.append(f"[mesh-overlay down] {'ok' if ok_mesh else 'FAILED'}: {_tail(msg)}")
        return (ok_stack and ok_mesh), log

    def fixed_port_refusal(self) -> str:
        """Why this mesh cannot come UP now because another mesh holds a FIXED host
        port it publishes ("" = it can). compose.real.yaml publishes Casdoor on a
        literal 8000 (and the social tier on 8008/3000/4000) whatever the project,
        so while another mesh holds one, `make stack-up` creates this project's
        containers and then dies on the bind. Asked by :meth:`_prepare` (``up``,
        ``restore``) and :meth:`start_saved` before anything starts — never by
        :meth:`guard_host_local`, which ``m2_bootstrap`` shares (the maven registry
        binds none of these ports).

        * own project (a node-image mesh, ``hugmesh-img-<id>``): every holder
          refuses, except this project's own container (already up);
        * the checkout's own (hugmesh-local) — PR #937 round 3, the REVERSE
          collision: a container of ANOTHER project (an img mesh) refuses, naming
          it and how to stop it; hugmesh-local's own container (already up) and an
          unnamed holder do not."""
        from . import images_mesh
        project = self.project or _COMPOSE_PROJECT
        if self._own_project():
            held = images_mesh.fixed_port_refusals(self.cfg, project=project)
        else:
            held = images_mesh.checkout_fixed_port_refusals(self.cfg, project)
        return (f"{project} cannot start now: " + "; ".join(held)) if held else ""

    def _own_project(self) -> bool:
        """This bootstrap drives a compose project other than the checkout's own (a
        saved mesh of the node-image flow, ``for_record``)."""
        return bool(self.project) and self.project != _COMPOSE_PROJECT

    def _overlay_stop(self) -> tuple[bool, str]:
        """Stop the tailnet overlay — unless this bootstrap drives a mesh with its own
        compose project: the overlay's project is the fixed ``hugmesh-mesh``, the
        OPERATOR's, and a mesh beside the checkout's never attached one."""
        if self._own_project():
            return True, (f"skipped — {self.project} runs without the tailnet overlay, "
                          "whose project belongs to this checkout's mesh")
        return self._mesh_node().stop()

    def clean(self, on_line=None, cancel=None,
              osname: str | None = None) -> tuple[bool, list[str]]:
        """Tear down AND reclaim disk: the mesh overlay stops, then `make stack-clean`
        removes the stack's containers, volumes and the images it built. DESTRUCTIVE
        by design (every caller confirms first) — the next bring-up is a cold build.
        Never touches images this stack did not build."""
        log: list[str] = []
        blocker = self.lane_refusal or self.teardown_refusal(osname)
        if blocker:
            # Before the overlay stop too: half a teardown (overlay down, stack left)
            # is worse than none. Streamed as well, since a streaming caller drops the
            # returned log.
            if on_line is not None:
                on_line(blocker)
            return False, [blocker]
        ok_mesh, msg = self._overlay_stop()
        log.append(f"[mesh-overlay down] {'ok' if ok_mesh else 'FAILED'}: {_tail(msg)}")
        ok_stack, msg = self._stack_node().clean(on_line=on_line, cancel=cancel)
        log.append(f"[stack-clean] {'ok' if ok_stack else 'FAILED'}: {_tail(msg)}")
        if ok_stack:
            # Say what to do next, in the log the operator is already reading. After a
            # clean there are no service images and no maven registry, so "start" is a
            # COLD build — and it now bootstraps the registry itself (see up()), which
            # is the part that previously needed insider knowledge.
            log.append("[stack-clean] done — every container, volume and built image "
                       "of this stack is gone (other projects' images untouched).")
            log.append("[stack-clean] to start a NEW mesh: press 'Start a mesh…'. "
                       "It rebuilds the maven prerequisites automatically, then does a "
                       "full COLD build (hours) — output streams here.")
        return (ok_stack and ok_mesh), log

    def status(self) -> list[str]:
        st = self._stack_node().status()
        ms = self._mesh_node().status()
        return [
            f"platform stack: {'running' if st.running else 'stopped'} ({st.detail})",
            f"mesh overlay:   {'running' if ms.running else 'stopped'} ({ms.detail})",
        ]


# ── Qt-free CLI face (the SHARED entrypoint) ────────────────────────────────────
# The ncurses menu (scripts/build-menu.sh) and the Makefile mesh-bootstrap-* targets
# both shell `python3 -m hugmesh_studio.core.local_mesh_bootstrap <sub> …`, so GUI
# + ncurses + CLI drive the SAME LocalMeshBootstrapConfig -> LocalMeshBootstrap object
# graph — exactly as mesh-node-up wraps core.local_mesh. Imports only sibling core
# modules (NO Qt), so it runs in the Qt-free/system-python environment CI uses.


class LocalMeshIdentity(NamedTuple):
    """What the node-image flows import from the local mesh (#50/#579): its apex
    domain, the Studio-provisioned accounts ``[(username, roles)]``, whether it ran
    the Tor onion, and one line saying WHERE that came from (a saved record's label,
    or "" for the defaults). A NamedTuple, so ``domain, users, with_tor = ...`` still
    unpacks the first three and a canned 3-tuple builds one.

    ``mesh_domains`` (#636): the saved mesh's domain rows as a
    ``core.local_mesh_domains.LocalMeshDomains`` (``imported_mesh_domains``) — row 0 the
    mesh's own domain, then every added domain with its title, sign-in and per-domain
    services, and the record's own reviewed markers — or None when the record carries
    none, which imports exactly what the apex-only import did."""
    domain: str
    users: list
    with_tor: bool = False
    source: str = ""
    mesh_domains: object = None


def _ran_state(rec) -> tuple[str, str]:
    """``(state, when an earlier version last ran)`` for the import labels below.
    ``state`` is :meth:`.saved_meshes.SavedMesh.run_state` (``ran``, ``ran_before``,
    ``volumes``, ``unchecked`` or ``draft``). Only ``draft`` may be called a mesh that
    never ran: a draft whose earlier version ran (an Overwrite made while nothing ran)
    names when it last did, and a save that found the mesh's data volumes or could
    not check the DevOps lane says that instead. Wording only, so a record object
    without these methods reads as a mesh that ran."""
    state = "ran"
    fn = getattr(rec, "run_state", None)
    try:
        if callable(fn):
            state = str(fn() or "ran")
        else:
            ran = getattr(rec, "ran_when_saved", None)
            state = "draft" if callable(ran) and not ran() else "ran"
    except Exception:                                  # noqa: BLE001 — a label only
        state = "ran"
    before = ""
    if state == "ran_before":
        fn = getattr(rec, "ran_before_at", None)
        try:
            before = str(fn() or "") if callable(fn) else ""
        except Exception:                              # noqa: BLE001 — a label only
            before = ""
        if not before:
            state = "unchecked"
    return state, before


def _short_when(stamp: str) -> str:
    return str(stamp or "")[:16].replace("T", " ")


def saved_mesh_source(rec) -> str:
    """One human line naming the record an import read, or "" when none was."""
    if rec is None:
        return ""
    label = str(getattr(rec, "label", "") or getattr(rec, "id", "") or "?")
    when = str(getattr(rec, "updated", "") or getattr(rec, "created", "") or "")
    state, before = _ran_state(rec)
    tail = {
        "ran_before": (" — NOT RUN AS SAVED: overwritten while the mesh was not seen "
                       f"running; an earlier version of this mesh last ran "
                       f"{_short_when(before)}"),
        "volumes": (" — NOT RUNNING WHEN SAVED: its data volumes were on disk, so it "
                    "came up before; this configuration was not seen running"),
        "unchecked": (" — NOT SEEN RUNNING WHEN SAVED: the Docker mesh was down and "
                      "the DevOps lane could not be checked"),
        "draft": " — NEVER RAN: saved as a draft before its first bring-up",
    }.get(state, "")
    return f"saved mesh '{label}'" + (f" (saved {when})" if when else "") + tail


def saved_mesh_choice_text(rec) -> str:
    """One short line naming a record in the node-image pages' picker: its name,
    when it was saved, and whether its mesh was up then."""
    label = str(getattr(rec, "label", "") or getattr(rec, "id", "") or "?")
    when = _short_when(str(getattr(rec, "updated", "") or getattr(rec, "created", "")
                           or ""))
    state, before = _ran_state(rec)
    tail = {
        "ran_before": f" — not run as saved (ran {_short_when(before)})",
        "volumes": " — not running when saved (ran before)",
        "unchecked": " — not seen running (DevOps lane unchecked)",
        "draft": " — never ran (draft)",
    }.get(state, " — ran")
    origin = getattr(rec, "build_text", lambda: "")()   # "from node images (N images)"
    return (f"{label}" + (f" — {origin}" if origin else "")
            + (f" — saved {when}" if when else "") + tail)


def tor_carrier_platforms(platforms) -> tuple[tuple[str, ...], tuple[str, ...]]:
    """Split ``platforms`` into (can carry the Tor onion, cannot) — by what the
    builders actually express: x86's dedicated ``--with-tor`` or a platform whose
    ``--optional-services`` catalogue lists ``tor`` (rpi5, orangepi5, orangepi4-lts),
    or Jetson, whose ``tor_onion_service`` field becomes its service list (#579).
    Every other builder bakes
    no net-vpn/tor, so a node there is built WITHOUT the onion whatever the mesh ran
    (worklist._apply_infra_services drops it rather than emit a dead flag)."""
    from .config import OPTIONAL_SERVICES_BY_PLATFORM, PLATFORM_FIELD_SUPPORT
    flag = PLATFORM_FIELD_SUPPORT.get("tor_onion_service", ("x86",))
    seen = list(dict.fromkeys(p for p in platforms if p))
    can = tuple(p for p in seen
                if p in flag or "tor" in OPTIONAL_SERVICES_BY_PLATFORM.get(p, ()))
    return can, tuple(p for p in seen if p not in can)


def localcloud_tor_note(platforms) -> str:
    """The inline (never modal) sentence the localcloud gate shows when the imported
    mesh ran Tor — the GUI page and the TUI screen render this one string."""
    can, cannot = tor_carrier_platforms(platforms)
    text = ("Tor onion: this mesh ran Tor (TOR=1), so the node images will carry the "
            "Tor v3 onion service too (net-vpn/tor + hugmesh-tor-reconcile) — the "
            "mesh-wide Tor row on the Network step starts ticked; untick it there to "
            "build without. Carried on " + (", ".join(can) or "no platform")
            + " node images (x86 via --with-tor, rpi5, the Orange Pi boards and Jetson as the "
            "tor node service); a "
            "laptop/desktop image never carries it.")
    if cannot:
        text += (" This platform cannot carry Tor: " + ", ".join(cannot)
                 + " — its builder bakes no net-vpn/tor, so a node there is built "
                   "without the onion.")
    return text


def local_k8s_running(generator_dir: str) -> bool:
    """Is the local Kubernetes (DevOps) lane up right now?

    A read-only `kind get clusters` (LocalStackNode.devops_running) behind ONE
    module symbol — the "create nodes for local cloud" gate's whole view of the
    cluster, on the window's page and on the text screen alike — so a test pins the
    host in one place and the two faces have no second opinion about what is running.
    False whenever the answer cannot be established (no ``kind``, a probe that failed):
    unknown is never a blocker."""
    return LocalMeshBootstrap(generator_dir)._stack_node().devops_running()


def _bounded_int(low: int, high: int):
    """An argparse type: a whole number from ``low`` to ``high``, else argparse's own refusal."""
    def parse(text: str) -> int:
        try:
            n = int(text)
        except ValueError:
            raise argparse.ArgumentTypeError(f"{text!r} is not a whole number") from None
        if not low <= n <= high:
            raise argparse.ArgumentTypeError(f"{n} is not from {low} to {high}")
        return n
    return parse


def _read_authkey(args: argparse.Namespace) -> str:
    """Resolve the auth key from --authkey-file (preferred: off the argv/process
    table) or --authkey. Trailing whitespace/newlines stripped."""
    if args.authkey_file:
        with open(args.authkey_file, encoding="utf-8") as fh:
            return fh.read().strip()
    return (args.authkey or "").strip()


#: The onion port hugmesh-tor gives headscale (TOR_ONION_HEADSCALE_PORT, the Makefile's
#: default; docs/LOCAL-MESH-HEADSCALE.md "Over Tor").
HEADSCALE_ONION_PORT = 8080


def headscale_onion_login(onion: str) -> str:
    """``http://<onion>:8080`` — the login server for joining a mesh's own headscale over
    Tor — from the onion address or URL the stack reports. "" when it is no onion."""
    host = re.sub(r"^[a-z]+://", "", (onion or "").strip()).split("/")[0].split(":")[0]
    if not host.endswith(".onion"):
        return ""
    return f"http://{host}:{HEADSCALE_ONION_PORT}"


#: service roles a new member may be given by default; mirrors admin-bff's allow-list
#: (MemberDefaultRolesService.SERVICES). Never a moderator/admin role.
MEMBER_DEFAULT_SERVICES = ("forum", "matrix", "mastodon", "games", "mesh", "owncast", "tube", "wiki")

#: Which local-stack services each default role is FOR: the role does something on a
#: Docker mesh only when the mesh runs ONE of these (local_services slugs). () = always
#: there: the forum and the mesh's own pages run on every local stack (their containers
#: carry no profile and no federation switch). Matrix and the Mastodon services come up
#: together with the social profile (tuwunel); Akkoma also serves the Mastodon API.
#: The operator's ask (2026-12-20): a role for a service the mesh does not run is greyed.
MEMBER_ROLE_SERVICES: dict[str, tuple[str, ...]] = {
    "forum": (),
    "mesh": (),
    "matrix": ("tuwunel",),
    "mastodon": ("tuwunel", "akkoma"),
    "games": ("games",),
    "owncast": ("owncast",),
    "tube": ("tube",),
    "wiki": ("wiki",),
}

#: Plain names for the reason a role is greyed.
_ROLE_SERVICE_NAMES = {"tuwunel": "Matrix", "akkoma": "Akkoma", "games": "Games",
                       "owncast": "Owncast", "tube": "Tube", "wiki": "the wiki"}


def member_role_missing(role: str, services) -> str:
    """"" when default role ``role`` is for a service the mesh runs (``services``: the
    config's effective_services(), None = no picker was used), else one plain sentence
    saying which service it needs. An unknown role is never greyed here (the parser
    refuses it)."""
    need = MEMBER_ROLE_SERVICES.get(role, ())
    have = set(services or ())
    if not need or have & set(need):
        return ""
    names = " or ".join(_ROLE_SERVICE_NAMES.get(s, s) for s in need)
    return (f"This mesh runs no {names}, so the {role} role would give new members "
            f"nothing. Tick {names} on a domain's page (the ‘Domain services’ step)"
            + (" or in the table above" if set(need) <= set(mesh_plane_slugs()) else "")
            + " to offer it.")


def _parse_member_default_roles(raw: str) -> tuple[str, ...]:
    """Parse --member-default-roles (comma/space separated) into a deduped, order-preserving
    tuple. Unknown names are an error: a typo must not silently leave new members unable to post."""
    out: list[str] = []
    for tok in re.split(r"[,\s]+", (raw or "").strip().lower()):
        if not tok:
            continue
        if tok not in MEMBER_DEFAULT_SERVICES:
            raise SystemExit(f"--member-default-roles: '{tok}' is not a service role "
                             f"(allowed: {', '.join(MEMBER_DEFAULT_SERVICES)})")
        if tok not in out:
            out.append(tok)
    return tuple(out)


def _parse_web_locales(raw: str) -> tuple[str, ...]:
    """Parse a comma/space-separated --web-locales value into a deduped tuple,
    order-preserving. Empty => () => English-only."""
    seen: list[str] = []
    for tok in re.split(r"[,\s]+", raw or ""):
        tok = tok.strip()
        if tok and tok not in seen:
            seen.append(tok)
    return tuple(seen)


def _parse_own_casdoor_domains(raw: list[str] | None) -> tuple[str, ...]:
    """The repeatable --own-casdoor-domain values -> the config tuple: stripped,
    order-preserving (the port sequence 8001+ is allocated from it — the
    Domains-table-order rule), duplicates collapsed to the first occurrence.
    None/empty => () => the pre-#47 byte-identical default."""
    seen: list[str] = []
    for name in raw or []:
        name = name.strip()
        if name and name not in seen:
            seen.append(name)
    return tuple(seen)


def _cfg_from_args(args: argparse.Namespace) -> LocalMeshBootstrapConfig:
    # Compose the theme HERE (raising on a malformed colour / unknown preset before
    # anything starts) so the config carries only the derived text and every
    # entrypoint shares theme.compose_login_css — never a second derivation. The
    # legibility WARNINGS (never blocking, #387) ride the same composition site.
    login_theme_css = theme.compose_login_css(
        args.login_primary, args.login_secondary, font_preset=args.login_font)
    for w in theme.warnings(args.login_primary or theme._DEFAULT_PRIMARY,
                            args.login_secondary) if login_theme_css else []:
        print(f"WARNING: {w}", file=sys.stderr)
    typed_brand = getattr(args, "brand", None)
    cfg = LocalMeshBootstrapConfig(
        env=args.env, superadmin_username=args.superadmin_username,
        out_dir=args.out, social=args.social, with_tor=args.with_tor,
        # None (the flag absent) is NOT the same as an empty selection: absent means
        # "no picker was used", which keeps --social/--with-tor authoritative and the
        # stack env byte-identical to a pre-flag invocation. `--services ""` is the
        # EXPLICIT nothing, the same none/untouched split --optional-services carries.
        services=(None if args.services is None
                  else tuple(args.services.replace(",", " ").split())),
        auth_key=_read_authkey(args),
        login_server=args.login_server, node_name=args.node_name,
        own_headscale=bool(getattr(args, "own_headscale", False)),
        discord_bot_token_file=getattr(args, "discord_bot_token_file", "") or "",
        wiki_offline=not bool(getattr(args, "no_wiki_offline", False)),
        wiki_offline_hour=wiki_offline.clean_hour(getattr(args, "wiki_offline_hour", None)),
        wiki_offline_keep=wiki_offline.clean_keep(getattr(args, "wiki_offline_keep", None)),
        wiki_offline_cap_gb=wiki_offline.clean_cap_gb(getattr(args, "wiki_offline_cap_gb", None)),
        # --brand has no argparse default (None = not typed), so a typed 'hugmesh' can
        # be told from the absent flag when a record is applied below
        brand=typed_brand if typed_brand is not None else DEFAULT_BRAND,
        cluster_domain=args.cluster_domain,
        java_libs=getattr(args, "java_libs", "packages") or "packages",
        source_mode=args.source_mode, source_dir=args.source_dir,
        web_locales=_parse_web_locales(args.web_locales),
        member_default_roles=_parse_member_default_roles(getattr(args, "member_default_roles", "")),
        login_theme_css=login_theme_css,
        idp=args.idp, idp_issuer=args.idp_issuer,
        idp_client_id=args.idp_client_id, idp_jwks=args.idp_jwks,
        own_idp_domains=_parse_own_casdoor_domains(args.own_casdoor_domain),
        tor_release=bool(getattr(args, "tor_release", False)))
    # `--record FILE` (#654, D5): the brand record is the authority for the brand, the
    # public name, the superbrand block and the brands; every other flag stays; a flag that
    # contradicts one of those is refused by apply_record_to_bootstrap.
    if getattr(args, "record", ""):
        rec = brand_model.load_record(args.record)
        brand_model.apply_record_to_bootstrap(rec, cfg, typed_brand=typed_brand)
    return cfg


def _show_record_cli(args: argparse.Namespace) -> int:
    """``show-record``: print every brand's effective look with the source of each
    value and the effect of each way on each path, from a record file or, without
    one, from the flags (D2, D5, D10). Reads nothing live."""
    try:
        cfg = _cfg_from_args(args)
    except (OSError, ValueError) as e:
        print(f"[refused] brand record: {e}", file=sys.stderr)
        return 2
    rec = brand_model.record_from_bootstrap(cfg)
    for line in brand_model.show_record_lines(rec, env=cfg.env):
        print(line)
    # the same check `up` runs (validate()), profiles and the Docker start's form
    # included, so a record shown clean here is never refused at the start
    problems = brand_model.record_problems(
        rec, profiles=brand_model.profile_names(args.generator_dir), docker_start=True)
    if problems:
        print("")
        print("PROBLEMS (this record would be refused):")
        for p in problems:
            print(f"  - {p}")
        return 1
    return 0


def _confirm_prod(action: str) -> int:
    """The prod TTY confirm `up` and `mesh-restore` share: 0 = go, else the exit
    code. No bypass flag by design (golive's posture)."""
    if not sys.stdin.isatty():
        print(f"[refused] prod {action} requires an interactive TTY to confirm "
              "(there is deliberately no --yes bypass).", file=sys.stderr)
        return 2
    try:
        reply = input(f"Type 'yes' to {action} this prod mesh: ").strip().lower()
    except (EOFError, KeyboardInterrupt):
        reply = ""
    if reply != "yes":
        print("[aborted] no changes made.")
        return 1
    return 0


def _saved_mesh_cli(args: argparse.Namespace) -> int:
    """``mesh-save`` / ``mesh-restore`` over the SAME core the GUI page uses, so
    the record format is never a GUI-only artifact."""
    from . import saved_meshes
    if args.subcommand == "mesh-save":
        cfg = _cfg_from_args(args)
        boot = LocalMeshBootstrap(args.generator_dir, cfg)
        node = boot._stack_node()
        # NOTHING HAS TO BE RUNNING (the GUI's Saved meshes list, 2026-10-21): a
        # record is the configuration, and one saved before its first bring-up is a
        # DRAFT — the node-image pages never pick a draft over a mesh that ran, and
        # say "never ran" when one is picked by hand. The GUI's rules, restated here
        # so the two faces cannot disagree: credential COPIES need a mesh that is up
        # (the files on disk belong to whatever mesh last ran), a new record never
        # takes a name another record has, and an overwrite keeps the id, the place
        # and the created stamp, and drops copies the replaced record kept.
        try:
            compose_up = bool(node.status().running)
        except Exception:                                  # noqa: BLE001 — a fact only
            compose_up = False
        # The DevOps lane is RECORDED as a tri-state: a probe that did not answer is
        # None (unknown), never False — `devops_running()` folds every failure into
        # False because it gates a page, and a broken kind binary with docker down
        # then filed a mesh whose kind lane was up as a draft that never ran.
        try:
            probe = getattr(node, "devops_running_state", None)
            got = probe() if callable(probe) else None
            kind_up = None if got is None else bool(got)
        except Exception:                                  # noqa: BLE001 — unknown
            kind_up = None
        if args.copy_credentials and not compose_up:
            print("[refused] --copy-credentials needs the local mesh to be running: "
                  "the credential files on disk belong to whatever mesh last ran, so "
                  "a record of a mesh that is not up keeps POINTERS only. Save "
                  "without it, or `up` first.", file=sys.stderr)
            return 1
        records, _unreadable = saved_meshes.scan()
        target = None
        if args.overwrite:
            target = next((r for r in records if r.id == args.overwrite), None)
            if target is None:
                print(f"[refused] no saved mesh with id {args.overwrite} to overwrite "
                      "(`python3 -m hugmesh_studio.core.saved_meshes list`).",
                      file=sys.stderr)
                return 1
            if not target.same_checkout(args.generator_dir, socket.gethostname()):
                print(f"[refused] {target.id} is from another checkout or host — it "
                      "describes another mesh; save a new record instead.",
                      file=sys.stderr)
                return 1
        label = (args.label or "").strip()
        if label:
            owner = saved_meshes.label_owner(
                label, records, exclude_id=target.id if target is not None else "")
            if owner is not None:
                print(f"[refused] a saved mesh is already called '{owner.label}' "
                      f"({owner.id}) — pick another --label, or replace it with "
                      f"--overwrite {owner.id}.", file=sys.stderr)
                return 1
        elif target is None:
            label = saved_meshes.unique_label(
                saved_meshes.derived_label_of(saved_meshes.config_for_record(cfg)),
                records)
        rec = saved_meshes.capture(args.generator_dir, cfg, node, boot,
                                  label=label,
                                  copy_credentials=args.copy_credentials,
                                  overwrite=target, kind_running=kind_up)
        path = saved_meshes.save(rec)
        if not path:
            print(f"[failed] the record could not be written under "
                  f"{saved_meshes.meshes_dir()}", file=sys.stderr)
            return 1
        dropped = (saved_meshes.drop_unreferenced_copies(rec)
                   if target is not None else False)
        print(f"{'overwrote' if target is not None else 'saved'} '{rec.label}' "
              f"as {rec.id} -> {path}")
        if dropped:
            print("  the credential copies the replaced record kept were removed — "
                  "this record keeps pointers only")
        running = [n for n, up in (("Docker mesh", compose_up),
                                   ("DevOps lane", kind_up is True)) if up]
        before = rec.ran_before_at() if not running else ""
        state = rec.run_state() if not running else "ran"
        by_hand = ("the node-image pages do not import it unless it is picked by "
                   "hand")
        print("  running at save time: " + (
            ", ".join(running) if running else
            ("nothing seen running (the DevOps lane could not be checked: its kind "
             "probe did not answer)" if kind_up is None else "nothing")
            + (f" — NOT RUN AS SAVED: an earlier version of this mesh last ran "
               f"{before[:16].replace('T', ' ')}; this configuration has not run, so "
               + by_hand if before else
               f" — NOT RUNNING WHEN SAVED: {rec.volume_count()} data volume(s) of "
               "this mesh were on disk, so it came up before; " + by_hand
               if state == "volumes" else
               " — NOT SEEN RUNNING: it may have been up on the DevOps lane; "
               + by_hand if state == "unchecked" else
               " — a DRAFT: the configuration as worked on (" + by_hand + ")")))
        print(f"  {rec.volume_count()} data volume(s) inventoried, NOT copied "
              f"(included=false: {saved_meshes.VOLUMES_NOT_INCLUDED_REASON})")
        print("  credential files: " + ("copied at 0600 into the record's side dir"
                                        if args.copy_credentials else
                                        "pointers only (paths, hashes, mtimes)"))
        return 0

    # mesh-restore / mesh-restart
    verb = args.subcommand
    if not args.mesh_id:
        print(f"{verb} needs a record id "
              "(`python3 -m hugmesh_studio.core.saved_meshes list`).", file=sys.stderr)
        return 2
    rec = saved_meshes.find(args.mesh_id)
    if rec is None:
        print(f"no saved mesh with id {args.mesh_id}", file=sys.stderr)
        return 1
    # the one field a record never carries (the auth key) rides the seam's argument
    boot = LocalMeshBootstrap.for_record(args.generator_dir, rec,
                                         auth_key=_read_authkey(args))
    cfg = boot.cfg
    print(f"{rec.id}  {rec.label}")
    if boot.lane_refusal:
        # a mesh with its own compose project and no worktree/ports to run it from:
        # never probed, never started — and never the checkout's hugmesh-local
        print(f"  [refused] {boot.lane_refusal}")
        return 1
    if boot.project and boot.project != _COMPOSE_PROJECT:
        print(f"  runs as compose project {boot.project} from {boot.generator_dir}")
    plan = saved_meshes.restore_plan(rec, **saved_meshes.probe_state(rec))
    print(f"  {plan.sentence}")
    for w in plan.warnings:
        print(f"  WARNING: {w}")
    if verb == "mesh-restart":
        if not plan.can_restart():
            return 1      # UNKNOWN (docker did not answer) or a missing credential copy
        if plan.running:
            print("  running now: it is stopped first (make stack-halt, data kept), "
                  "then started again")
        if cfg.is_prod():
            rc = _confirm_prod("restart")
            if rc:
                return rc
        ok, _log = boot.restart_saved(rec, on_line=print)
        return 0 if ok else 1
    if plan.mode in (saved_meshes.MODE_BLOCKED, saved_meshes.MODE_UNKNOWN):
        return 1          # UNKNOWN = docker did not answer (#361): no prod prompt either
    if cfg.is_prod():
        rc = _confirm_prod("restore")
        if rc:
            return rc
    if plan.can_start():
        ok, log = boot.start_saved(rec, on_line=print)
    else:
        ok, log = boot.restore(rec, on_line=print)
    return 0 if ok else 1


def main(argv: list[str] | None = None) -> int:
    """Qt-free entrypoint shared by the ncurses menu + the Makefile mesh-bootstrap
    targets. Verbs: plan | up | down | status | mesh-save | mesh-restore |
    mesh-restart.

    Non-destructive by default: ``plan`` only prints the manifest; ``up`` is the sole
    action that mints creds + starts containers, and a prod ``up`` requires an
    interactive TTY confirm with NO bypass flag (mirroring golive's no-bypass
    posture)."""
    p = argparse.ArgumentParser(
        prog="hugmesh-mesh-bootstrap",
        description=(
            "Generate ALL credentials from scratch and start a NEW superadmin-"
            "controlled HugMesh mesh on THIS machine in Docker — the 'generate & "
            "start from scratch' path of the wizard's fourth choice. Builds NO image; "
            "composes the gen scripts + `make stack-up` + the docker-compose.mesh.yml "
            "overlay. Host-local only (refuses to run in a cluster pod)."))
    p.add_argument("subcommand", choices=("plan", "up", "down", "status",
                                          "mesh-save", "mesh-restore", "mesh-restart",
                                          "show-record"),
                   help="plan = print the confirm-before-run manifest (no side "
                        "effects); up = GENERATE creds + START the stack (explicit "
                        "action; prod TTY-confirms); down = stop both projects; "
                        "status = are they running?; mesh-save = record this "
                        "mesh's configuration as a saved-mesh record (running or "
                        "not: one saved before its first bring-up is a draft; "
                        "--overwrite ID replaces a record) (core/saved_meshes.py — "
                        "config, source HEADs, credential POINTERS, a volume "
                        "inventory; never volume contents, never a password); "
                        "mesh-restore <id> = bring a saved mesh back: a warm start "
                        "when its volumes+images are still here, else bring up + "
                        "re-seed WITHOUT re-minting credentials; mesh-restart <id> = "
                        "the same, but a copy of it that is running now is stopped "
                        "first (data kept) instead of refused; show-record = print "
                        "the brand record (every brand's effective look with the "
                        "source of each value, and what each way to reach it does on "
                        "each start path) — reads nothing live.")
    p.add_argument("--record", default="",
                   help="a brand-record.json (core/brand_model.py): its superbrand "
                        "block and brands become this mesh's brand, public name and "
                        "domains; every other flag still applies, but a flag that says "
                        "something else about those (--brand, --cluster-domain, "
                        "--own-casdoor-domain, --with-tor) is refused, not "
                        "overridden. `up --record FILE` "
                        "starts a mesh from a record; `show-record --record FILE` "
                        "prints it.")
    p.add_argument("--tor-release", action="store_true",
                   help="production only: Go live was pressed, so no hold is asked for "
                        "(TOR_HOLD is not passed). Without it a production mesh with Tor "
                        "on is passed TOR_HOLD=1, which holds its Tor addresses until Go "
                        "live ONCE the Makefile reads that knob — the plan says whether "
                        "this checkout's does. A test mesh starts them with the mesh "
                        "either way.")
    p.add_argument("mesh_id", nargs="?", default="",
                   help="mesh-restore / mesh-restart: the saved record id "
                        "(`python3 -m hugmesh_studio.core.saved_meshes list`).")
    p.add_argument("--label", default="",
                   help="mesh-save: a human label for the record (default: derived).")
    p.add_argument("--overwrite", default="", metavar="ID",
                   help="mesh-save: replace the saved record with this id (its id, "
                        "place and created stamp are kept; credential copies it kept "
                        "are removed unless this save copies them again).")
    p.add_argument("--copy-credentials", action="store_true",
                   help="mesh-save: ALSO copy .e2e-credentials and keys-out/vault/"
                        "secrets.json into the record's side dir (0600). Only while "
                        "the mesh is running. OFF by "
                        "default — the record holds pointers only. Needed to bring "
                        "the SAME passwords back after `stack-clean`.")
    p.add_argument("--env", choices=("test", "prod"), default="test",
                   help="test (DEFAULT, LAN-only/offline) or prod (real public domain).")
    p.add_argument("--superadmin-username", default="superadmin",
                   help="the platform superadmin login to mint (default: superadmin).")
    p.add_argument("--out", default="",
                   help="runtime creds dir (default: the gitignored keys-out/).")
    p.add_argument("--social", action="store_true",
                   help="also bring up the social (Matrix/Mastodon) profile.")
    p.add_argument("--with-tor", action="store_true",
                   help="also publish the fe-gateway as a Tor v3 .onion (the `tor` "
                        "profile) — reachable in Tor Browser, no public IP/DNS/ports.")
    # The GUI grew a services picker; without this flag the CLI would be strictly less
    # capable than the wizard — the same asymmetry (a default that silently does nothing) --brand was added to
    # fix. Absent = untouched (see _cfg_from_args).
    p.add_argument("--services", default=None,
                   help="which services this local mesh runs — space/comma separated "
                        f"from: {' '.join(local_slugs())}. Omit to leave the stack as "
                        "shipped (--social/--with-tor still apply); pass an empty "
                        "string for an explicit none.")
    p.add_argument("--brand", default=None,
                   help=f"brand slug (default: {DEFAULT_BRAND}). With --record it must "
                        "be the record's superbrand id, or it is refused.")
    p.add_argument("--cluster-domain", default="",
                   help="public apex domain (REQUIRED in prod).")
    p.add_argument("--java-libs", choices=("packages", "source"), default="packages",
                   help="where the Java services get the net.hugmesh libraries: "
                        "'packages' (default) = the published GitHub Packages, with "
                        "PACKAGES_READ_TOKEN in the environment; 'source' = build them "
                        "from source into the local registry (make stack-m2-bootstrap).")
    p.add_argument("--source-mode", choices=("clone", "existing"), default="clone",
                   help="'clone' (default) = make stack-clone downloads/updates all "
                        "repos into ./.stack-src and compose builds from there — "
                        "today's exact behaviour. 'existing' = build from a tree you "
                        "already have (--source-dir), with STACK_NO_CLONE=1 so your "
                        "checkouts are never fetched or git-reset.")
    p.add_argument("--source-dir", default="",
                   help="the source tree for --source-mode existing; each service "
                        "builds from <dir>/hugmesh-<name>.")
    p.add_argument("--web-locales", default="",
                   help="translation catalogs the web login image ships, comma-"
                        "separated (e.g. de,fr,pt-BR). EMPTY (default) = English-"
                        "only: zero catalog files, zero catalog requests. English is "
                        "the source language and needs no catalog.")
    p.add_argument("--member-default-roles", default="",
                   help="service roles every NEW member receives on joining, comma-"
                        "separated (forum,matrix,mastodon,games,mesh,owncast,tube,wiki). "
                        "EMPTY (default) = off: an admin grants each role by hand. Never "
                        "moderator or admin. The admin console can change it later.")
    p.add_argument("--discord-bot-token-file", default="", metavar="PATH",
                   help="run the Discord bridge (needs Matrix, --social): the full path of "
                        "the file that holds the Discord bot's token. The path is kept, "
                        "never the token. See docs/DISCORD-BRIDGE.md.")
    p.add_argument("--no-wiki-offline", action="store_true",
                   help="leave out the offline wiki reader (on by default): the nightly offline "
                        "copy of each domain's published wiki pages, read at /wiki/offline/.")
    p.add_argument("--wiki-offline-hour", type=_bounded_int(*wiki_offline.HOUR_RANGE),
                   default=wiki_offline.DEFAULT_HOUR_UTC, metavar="HOUR",
                   help="the offline wiki's default nightly rebuild hour, in UTC (0-23, default 3). "
                        "Every domain follows it until its admin saves its own on the admin console.")
    p.add_argument("--wiki-offline-keep", type=_bounded_int(*wiki_offline.KEEP_RANGE),
                   default=wiki_offline.DEFAULT_KEEP, metavar="N",
                   help="the offline wiki's default number of snapshots kept per domain (1-10, default 3).")
    p.add_argument("--wiki-offline-cap-gb", type=_bounded_int(*wiki_offline.CAP_RANGE),
                   default=wiki_offline.DEFAULT_CAP_GB, metavar="GIB",
                   help="the offline wiki's size cap: the most GiB all domains' snapshots may take "
                        "together (0-1024, 0 = no cap, default 5). A new snapshot past it is not kept.")
    p.add_argument("--login-primary", default="",
                   help="web login-theme primary colour (#RRGGBB). Derives the full "
                        "palette (core/theme.py) into HUG_THEME_CSS; the "
                        "login-ui writes it to snap-theme.css at container start. "
                        "EMPTY (default) = the shipped brand, byte-identical.")
    p.add_argument("--login-secondary", default="",
                   help="web login-theme secondary/accent colour (#RRGGBB); empty = "
                        "the shipped accent (#7c4dff).")
    p.add_argument("--login-font", default="",
                   help="web login font preset by NAME (see studio core/fonts.py "
                        "FONT_PRESETS, e.g. 'System UI', 'Bootstrap native stack'); "
                        "system stacks only — no CDN (the shipped CSP blocks it), no "
                        "bundled binaries. Font-file upload lives in the Studio GUI "
                        "and scripts/tooling/derive-theme.py, which also record the "
                        "licence decision.")
    p.add_argument("--idp", choices=IDP_CHOICES, default="casdoor",
                   help="identity provider (I6.6): casdoor (DEFAULT — the built-in "
                        "IdP; threads NOTHING, byte-identical env) | entra | aws | "
                        "oidc. External providers thread OIDC_ISSUER/OIDC_CLIENT_ID/"
                        "OIDC_JWKS_URI into the stack env; the Makefile maps them "
                        "onto CASDOOR_ISSUER_URI/CASDOOR_APP_CLIENT_ID/"
                        "CASDOOR_JWKS_URI, so gateway + BFF token VALIDATION runs "
                        "against the external issuer/JWKS. HONEST LIMIT: native "
                        "login/MFA/role claims stay Casdoor-coupled — no full "
                        "external login round-trip in the local test stack "
                        "(docs/IDENTITY-PROVIDERS.md).")
    p.add_argument("--idp-issuer", default="",
                   help="external OIDC issuer URL (https://…; required unless "
                        "--idp casdoor).")
    p.add_argument("--idp-client-id", default="",
                   help="external OIDC client id (public identifier — never a "
                        "secret; required unless --idp casdoor).")
    p.add_argument("--idp-jwks", default="",
                   help="external JWKS URL override (empty = the provider's "
                        "documented default derived from the issuer).")
    # Per-domain OWN Casdoor (issue #47) — the Domains-table 'Sign-in' choice
    # (core.config.Domain.idp) on the CLI: one repeatable flag per domain whose
    # row says 'own'. Omitted entirely (every domain keeps the DEFAULT —
    # superdomain Casdoor), the config/env/plan stay byte-identical, the same
    # omit-when-default rule the manifest emitters follow.
    p.add_argument("--own-casdoor-domain", action="append", default=None,
                   metavar="NAME",
                   help="a domain whose sign-in runs its OWN Casdoor instance "
                        "instead of the superdomain's central Casdoor (issue "
                        "#47 — the per-domain Domains-table choice; REPEAT the "
                        "flag per domain). Each named domain gets its own "
                        "Casdoor (+ postgres) behind the `own-casdoor` compose "
                        "profile, host ports 8001+ in the order given, issuer "
                        "http://casdoor-<slug>.localtest.me:<port>. Domains "
                        "NOT named keep the default superdomain sign-in.")
    key = p.add_mutually_exclusive_group()
    key.add_argument("--authkey-file", default="",
                     help="path to a file holding the tailnet/headscale auth key "
                          "(REQUIRED in prod; keeps the secret off the process table).")
    key.add_argument("--authkey", default="",
                     help="the tailnet/headscale auth key inline (prefer --authkey-file).")
    p.add_argument("--node-name", default="",
                   help="optional hostname on the tailnet (prod overlay).")
    p.add_argument("--own-headscale", action="store_true",
                   help="prod only: run this mesh's own headscale (HEADSCALE=1) instead "
                        "of joining another tailnet; no auth key is needed. Machines "
                        "join at https://hs.<domain>:<port> or, with Tor, over the "
                        "onion's :8080.")
    p.add_argument("--login-server", default="",
                   help="optional self-hosted headscale control-plane URL (prod overlay).")
    p.add_argument("--generator-dir", default=_REPO_ROOT,
                   help="the hugmesh-generator checkout (default: this module's repo).")
    args = p.parse_args(argv)

    if args.subcommand in ("mesh-save", "mesh-restore", "mesh-restart"):
        return _saved_mesh_cli(args)
    if args.subcommand == "show-record":
        return _show_record_cli(args)

    try:
        cfg = _cfg_from_args(args)
    except (OSError, ValueError) as e:
        print(f"[refused] brand record: {e}", file=sys.stderr)
        return 2
    boot = LocalMeshBootstrap(args.generator_dir, cfg)

    if args.subcommand == "plan":
        print(boot.plan())
        return 0

    if args.subcommand == "status":
        for line in boot.status():
            print(line)
        return 0

    if args.subcommand == "down":
        ok, log = boot.down()
        for line in log:
            print(line)
        return 0 if ok else 1

    # up — the ONLY action that mints + starts. Show the plan, then (prod) require a
    # real-TTY confirm with NO bypass flag (golive's posture: unattended from-scratch
    # prod bring-up is not offered).
    print(boot.plan())
    print()
    if cfg.is_prod():
        rc = _confirm_prod("GENERATE credentials and START from scratch")
        if rc:
            return rc
    ok, log = boot.up()
    for line in log:
        print(line)
    return 0 if ok else 1


if __name__ == "__main__":
    from .entry import bootstrap as _bootstrap   # the Mac PATH hook: core/entry.py
    _bootstrap()
    # UTF-8 stdout/stderr on native Windows, as app.main() does: a redirected cp1252
    # stream raised UnicodeEncodeError on a checkout path such as C:\Users\Łukasz.
    from ..app import utf8_stdio
    utf8_stdio()
    raise SystemExit(main())
