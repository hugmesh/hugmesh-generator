"""Per-domain Tor front doors — the Qt-free pins (hugmesh-generator#582).

Operator decision 68 = A on #347 (2026-09-23): "a Tor domain = its own HiddenService
stanza fronting the SAME gateway, distinguished by the onion Host". ``tor`` becomes
the ONE per-domain infra slug; egress-vpn, workloadConsole and anubis stay node- or
cluster-plane. This file pins every seam of that rule that runs without Qt, a stack
or docker:

1. the model — ``Domain.tor``, its load rules (and the legacy slot's migration), and
   the manifest key ``domains[].tor`` in BOTH emitters, omitted when false;
2. the naming rule — slug (the node contract's shape), TENANT (what the gateway
   host map maps the onion to: the domain's own brand only when it runs its own
   Casdoor, else ``default``), two names that would share one key directory, and what
   each ROUTE does with a tick (only the local docker mesh acts on it today);
3. the local docker mesh — records, saved-record round trip, the import into node
   images, and the ``TOR_ONION_DOMAINS`` env LocalStackNode passes ONLY for a TOR=1
   stack that has a Tor domain;
4. the readouts — ``LocalStackNode.onion_urls`` with #581's freshness rule, and the
   monitor's ONE Door per (domain, onion) carrying that domain's login URL;
5. Go-Live — onion accepts a domain, names one that has no front door, and both
   faces' plan shows the run's domain's own onion;
6. the compose writer — tests/stack/tor/entrypoint.sh EXECUTED against a stub tor:
   N stanzas, N readouts, the gateway host map (primary as ``default``, temp-then-
   rename, written only where its directory is mounted), refusals, and nothing
   surviving a stop;
7. the compose overlay + Makefile wiring that carries it to the fe-gateway, loaded
   only for a TOR=1 stack with a Tor domain.

Named ``test_domain_services*.py`` so tests/scripts/test-studio-tor-domain-pins.sh
(the #591 pre-merge suite) runs it by its family glob.
"""
from __future__ import annotations

import json
import os
import re
import shutil
import stat
import subprocess
import time
from types import SimpleNamespace

import pytest
import yaml

from hugmesh_studio.core import domain_services as ds
from hugmesh_studio.core import mesh_monitor as mm
from hugmesh_studio.core.config import (DOMAIN_IDP_OWN, INFRA_SERVICES_CHOICES,
                                        Domain, ImageConfig)
from hugmesh_studio.core.golive_driver import GoLiveDriver, GoLiveOptions, GoLiveProvider
from hugmesh_studio.core.local_mesh_bootstrap import (LocalMeshBootstrap,
                                                      LocalMeshBootstrapConfig)
from hugmesh_studio.core.fleet import FleetDomains
from hugmesh_studio.core.golive_domains import exposure_lines, plan_rows
from hugmesh_studio.core.local_mesh_domains import (LocalMeshDomains,
                                                    apply_imported_domains,
                                                    bootstrap_domain_records,
                                                    domains_from_bootstrap,
                                                    imported_domains_lines,
                                                    imported_mesh_domains,
                                                    record_walk)
from hugmesh_studio.core.local_stack_node import LocalStackNode
from hugmesh_studio.core.platform_info import HostInfo
from hugmesh_studio.core.worklist import WorklistConfig, WorklistEntry
from hugmesh_studio.core.worklist_driver import WorklistDriver

STUDIO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
GENERATOR_DIR = os.path.dirname(STUDIO_ROOT)
ENTRY = os.path.join(GENERATOR_DIR, "tests", "stack", "tor", "entrypoint.sh")
COMPOSE = os.path.join(GENERATOR_DIR, "tests", "stack", "compose.local.yaml")
OVERLAY = os.path.join(GENERATOR_DIR, "tests", "stack", "compose.tor-domains.yaml")

ONION_A = "a" * 56 + ".onion"
ONION_B = "b" * 56 + ".onion"
ONION_P = "p" * 56 + ".onion"


# ── 1. the model ──────────────────────────────────────────────────────────────────
def test_domain_tor_defaults_off_and_loads_both_spellings():
    assert Domain(name="acme.example").tor is False
    for raw, want in ((True, True), (False, False), ("true", True), ("false", False),
                      (None, False)):
        cfg = ImageConfig.from_dict({"domains": [{"name": "acme.example", "tor": raw}]})
        assert cfg.domains[0].tor is want, raw


@pytest.mark.parametrize("junk", ["yes", 1, "on", [True]])
def test_domain_tor_junk_fails_loudly_at_load(junk):
    with pytest.raises(ValueError, match="tor must be true or false"):
        ImageConfig.from_dict({"domains": [{"name": "acme.example", "tor": junk}]})


def test_a_legacy_tor_slug_on_a_domain_migrates_to_the_front_door():
    # The #580 addendum's trap: `tor` on a domain row was an INERT slot (the manifest
    # carried it, no builder read it). Decision 68 made it a mechanism, so the intent
    # moves to Domain.tor and the slug leaves the allow-list (the `games` precedent).
    cfg = ImageConfig.from_dict({"domains": [
        {"name": "acme.example", "optional_services": ["tor", "tuwunel"]}]})
    assert cfg.domains[0].tor is True
    assert cfg.domains[0].optional_services == ["tuwunel"]
    assert ds.carried_over_slugs(cfg.domains[0].optional_services) == []


def _cfg_with(*domains):
    return ImageConfig(mode="mesh", role="omnibus", cluster_domain="mesh.example",
                       brand="hugmesh", domains=list(domains))


def test_manifest_v1_carries_tor_only_when_true():
    doms = _cfg_with(Domain(name="a.example"),
                     Domain(name="b.example", tor=True)).mesh_manifest()["domains"]
    assert "tor" not in doms[0]                     # pre-#582 bytes kept
    assert doms[1]["tor"] is True


def test_manifest_v2_carries_tor_only_when_true(tmp_path):
    base = _cfg_with(Domain(name="a.example"), Domain(name="b.example", tor=True))
    base.output_dir = str(tmp_path / "out")
    wl = WorklistConfig(base=base, entries=[WorklistEntry(role="pki", platform="x86")])
    host = HostInfo(os="linux", is_gentoo=True, has_docker=True, has_bash=True,
                    has_kvm=False, is_root=True, builder_image="hugmesh-builder")
    doms = WorklistDriver(str(tmp_path), wl, host=host).manifest_v2()["domains"]
    # #654: one row writer for both emitters, so v2 carries the v1 shim's key order
    assert list(doms[0]) == ["name", "title", "images", "optional_services"]
    assert doms == base.mesh_manifest()["domains"]
    assert doms[1]["tor"] is True


def test_a_saved_config_round_trips_the_front_door():
    cfg = _cfg_with(Domain(name="b.example", tor=True))
    again = ImageConfig.from_dict(cfg.to_dict())
    assert again.domains[0].tor is True


def test_a_saved_config_and_a_fleet_record_omit_tor_when_false():
    # A config file or a session record with no Tor domain must keep the bytes it had
    # before Domain.tor existed: the key is written only when it is true.
    from hugmesh_studio.core.fleet import FleetConfig
    rows = [Domain(name="a.example"), Domain(name="b.example", tor=True)]
    for saved in (_cfg_with(*rows).to_dict(),
                  FleetConfig(cluster_domain="mesh.example", domains=rows).to_dict()):
        assert list(saved["domains"][0]) == ["name", "title", "images",
                                             "optional_services", "idp"]
        assert saved["domains"][1]["tor"] is True
    # and what is omitted loads as false
    back = FleetConfig.from_dict(
        FleetConfig(cluster_domain="mesh.example", domains=rows).to_dict())
    assert [d.tor for d in back.domains] == [False, True]


# ── 2. slug + tenant ──────────────────────────────────────────────────────────────
def test_the_slug_is_the_node_contracts_shape():
    assert ds.onion_slug("acme.example") == "acme-example"
    assert ds.onion_slug("Chat.Acme.Example") == "chat-acme-example"
    assert ds.onion_slug("") == ""
    # 64 once slugged: the node refuses it, so the Studio never emits it (no
    # truncation — two long names could collide onto one key)
    assert ds.onion_slug("a" * 30 + "." + "b" * 33) == ""
    assert ds.TOR_SLUG_RE.pattern == r"^[a-z0-9][a-z0-9-]{0,62}$"


def test_the_stack_node_checks_readout_names_with_the_one_shared_spelling():
    """ONE Python spelling of the node contract's slug shape (#599): the stack node
    checks a per-domain readout's name with ``core.domain_services.TOR_SLUG_RE`` — the
    same object, not a second compile of the same text (the robustness review of #582
    found two, free to drift apart). run.sh and the tor entrypoint carry the shell
    spelling; ``test_the_lane_resolves_every_domain_readout_and_only_those`` holds
    that one to the same answers."""
    from hugmesh_studio.core import local_stack_node as lsn
    assert lsn._TOR_SLUG_RE is ds.TOR_SLUG_RE


def test_the_tenant_is_the_brand_the_https_door_already_serves():
    # own Casdoor -> its own brand key (own_casdoor.tenancy_env's APP_TENANCY_HOSTS
    # value); superdomain sign-in -> `default`, because that domain has NO issuer of
    # its own and a slug tenant would 403 every signed-in user on its onion.
    from hugmesh_studio.core import own_casdoor
    own = Domain(name="shop.example", idp=DOMAIN_IDP_OWN, tor=True)
    sup = Domain(name="blog.example", tor=True)
    assert ds.onion_tenant(own) == "shop-example"
    assert own_casdoor.tenancy_env(["shop.example"], "http://x")["APP_TENANCY_HOSTS"] \
        == "shop.example=" + ds.onion_tenant(own)
    assert ds.onion_tenant(sup) == ds.TOR_DEFAULT_TENANT == "default"


def test_entries_skip_the_own_domain_off_rows_bad_names_and_collisions():
    rows = [Domain(name="mesh.example", tor=True),              # the own domain
            Domain(name="off.example"),                          # no front door
            Domain(name="shop.example", idp=DOMAIN_IDP_OWN, tor=True),
            Domain(name="blog.example", tor=True),
            Domain(name="blog-example", tor=True),               # same slug
            Domain(name="x" * 70 + ".example", tor=True)]        # no valid slug
    got = ds.tor_domain_entries(rows, own_name="mesh.example")
    assert got == [("shop.example", "shop-example", "shop-example"),
                   ("blog.example", "blog-example", "default")]
    assert ds.tor_onion_domains_env(got) == "shop-example=shop-example blog-example=default"
    assert ds.tor_onion_domains_env([]) == ""
    # record dicts (the local-mesh shape) read the same; only a real True counts
    recs = [{"name": "a.example", "tor": True}, {"name": "b.example", "tor": "true"}]
    assert [e[0] for e in ds.tor_domain_entries(recs)] == ["a.example"]


def test_only_tor_is_a_per_domain_infra_slug():
    assert ds.PER_DOMAIN_INFRA == ("tor",)
    assert ds.scope_of("tor") == ds.SCOPE_NODE          # the node daemon stays node-scoped
    assert ds.SCOPE_LABELS[ds.SCOPE_ONION] == "onion (per domain)"
    for slug in INFRA_SERVICES_CHOICES:
        if slug != "tor":
            assert slug not in ds.PER_DOMAIN_INFRA
    # the read-only table still shows every infra slug, tor included (the node
    # must RUN tor for any onion), and says where the per-domain half lives
    n = len(INFRA_SERVICES_CHOICES)
    assert [r[0] for r in ds.other_scope_rows(ImageConfig())][:n] == list(INFRA_SERVICES_CHOICES)
    assert "Tor front door" in ds.INFRA_WHERE["tor"]


def _mesh(*rows):
    """A local docker mesh's domain rows — the route that ACTS on a tick."""
    return LocalMeshDomains(domains=[Domain(name="mesh.example"), *rows],
                            own_name="mesh.example")


def test_row_state_names_the_login_and_the_missing_daemon():
    sup = Domain(name="blog.example", tor=True)
    own = Domain(name="shop.example", idp=DOMAIN_IDP_OWN, tor=True)
    off = ImageConfig(mode="mesh")
    on = ImageConfig(mode="mesh", optional_services=["tor"])
    assert "DEFAULT brand" in ds.tor_row_state(sup, on)
    assert "own login" in ds.tor_row_state(own, on)
    assert "Tor is off" in ds.tor_row_state(own, off)
    assert "Tor is off" not in ds.tor_row_state(own, on)
    # per-node opt-in counts as Tor on the mesh
    node = SimpleNamespace(id="omnibus.x86", infra_services=("tor",))
    assert "Tor is off" not in ds.tor_row_state(own, off, [node])
    # a host that cannot know (the local docker mesh's step, cfg None) says so
    assert "must be on for the mesh" in ds.tor_row_state(own, None, walked=_mesh(own))
    assert ds.tor_row_state(Domain(name="x.example"), on).startswith("off")
    assert ds.tor_row_state(Domain(name="mesh.example", tor=True), on,
                            own_name="mesh.example") == ds.TOR_OWN_DOMAIN_NOTE
    assert "too long" in ds.tor_row_state(Domain(name="x" * 70 + ".example", tor=True), on)


def test_each_route_says_what_a_tick_does_there():
    # The row must never let the operator believe a route mints the onion when it
    # does not: the local docker mesh and node images act on the tick (#582), a client
    # image and a fleet only record it (TOR_REACH).
    own = Domain(name="shop.example", idp=DOMAIN_IDP_OWN, tor=True)
    sup = Domain(name="shop.example", tor=True)
    image = ImageConfig(mode="mesh", optional_services=["tor"])
    client = ImageConfig(mode="cloud", role="desktop")
    fleet = FleetDomains(domains=[Domain(name="mesh.example"), own],
                         own_name="mesh.example")
    assert [ds.tor_route(x) for x in (_mesh(own), image, client, fleet)] == \
        [ds.TOR_ROUTE_COMPOSE, ds.TOR_ROUTE_IMAGE, ds.TOR_ROUTE_CLIENT,
         ds.TOR_ROUTE_FLEET]
    assert ds.tor_route(object()) == ds.TOR_ROUTE_IMAGE
    compose = ds.tor_row_state(own, None, walked=_mesh(own))
    assert compose.startswith("on — its own onion") and "takes effect" in compose
    assert not ds.tor_row_warns(own, None, walked=_mesh(own))
    # a node image mints the onion (the builder bakes /etc/hugmesh/tor/domains) ...
    node = ds.tor_row_state(sup, image, walked=image)
    assert node.startswith("on — its own onion") and "takes effect" in node, node
    assert "/etc/hugmesh/tor/domains" in node
    assert not ds.tor_row_warns(sup, image, walked=image)
    # ... but a sign-in-own domain's onion opens the DEFAULT brand's login on a node,
    # and the row says so and stands out
    node_own = ds.tor_row_state(own, image, walked=image)
    assert ds.TOR_NODE_OWN_LOGIN_NOTE in node_own and "DEFAULT brand" in node_own
    assert ds.tor_row_warns(own, image, walked=image)
    for cfg, scope in ((client, client), (fleet, None)):
        line = ds.tor_row_state(own, scope, walked=cfg)
        # "ticked", never "on — its own onion": this route mints nothing
        assert line.startswith("ticked — it would be") and "RECORDED ONLY" in line, line
        assert "on — its own onion" not in line
        assert ds.tor_row_warns(own, scope, walked=cfg)
        # and the operator is told BEFORE ticking, too
        assert "RECORDED ONLY" in ds.tor_row_state(Domain(name="x.example"), scope, walked=cfg)
    assert not ds.tor_row_warns(Domain(name="x.example"), image, walked=image)


def test_the_node_image_builders_bake_a_nodes_tor_domains_file():
    # TOR_REACH's image sentence is a claim about the builders. This is that claim,
    # measured: each of the five builders that bake the Tor node agent sources the
    # library that writes /etc/hugmesh/tor/domains, parses --tor-domain and renders the
    # file; no other builder writes it; and the Studio emits the flag.
    lib = os.path.join(GENERATOR_DIR, "scripts", "_tor-domains-lib.sh")
    assert "/etc/hugmesh/tor/domains" in open(lib, encoding="utf-8").read()
    tor_builders = {"x86-host", "rpi5", "jetson", "orangepi5", "orangepi4-lts"}
    import glob
    builders = glob.glob(os.path.join(GENERATOR_DIR, "build-*-stage4.sh"))
    assert len(builders) >= 10
    for path in builders:
        name = os.path.basename(path)[len("build-"):-len("-stage4.sh")]
        text = open(path, encoding="utf-8", errors="replace").read()
        bakes = ('source "${SCRIPT_DIR}/scripts/_tor-domains-lib.sh"' in text
                 and '--tor-domain) tor_domain_add' in text
                 and 'tor_domains_render "${SYSROOT}"' in text)
        assert bakes is (name in tor_builders), name
    assert "/etc/hugmesh/tor/domains" in ds.TOR_REACH[ds.TOR_ROUTE_IMAGE]
    cfg = ImageConfig(mode="mesh", platform="x86", role="backend", tor_onion_service=True,
                      cluster_domain="mesh.example",
                      domains=[Domain(name="mesh.example"), Domain(name="shop.example", tor=True)])
    argv = cfg.to_cli_args()
    assert argv[argv.index("--tor-domain") + 1] == "shop-example"


def test_two_names_with_one_key_directory_name_are_told_apart_on_the_row():
    # "a-b.example" and "a.b.example" slug alike. Only the first in table order is
    # minted (tor_domain_entries) — and the SECOND one's row has to say so, not claim
    # an onion it will not get.
    a = Domain(name="a-b.example", tor=True)
    b = Domain(name="a.b.example", tor=True)
    rows = [Domain(name="mesh.example"), a, b]
    assert [e[0] for e in ds.tor_domain_entries(rows, "mesh.example")] == ["a-b.example"]
    assert ds.tor_slug_clash(b, rows, "mesh.example") == "a-b.example"
    assert ds.tor_slug_clash(a, rows, "mesh.example") == ""
    line = ds.tor_row_state(b, None, walked=_mesh(a, b), domains=rows)
    assert line.startswith("on, but") and "a-b.example comes first" in line
    assert ds.tor_row_warns(b, None, walked=_mesh(a, b), domains=rows)
    assert not ds.tor_row_warns(a, None, walked=_mesh(a, b), domains=rows)
    # an earlier domain that is NOT a Tor domain claims nothing
    a.tor = False
    assert ds.tor_slug_clash(b, rows, "mesh.example") == ""


# ── 3. the local docker mesh ──────────────────────────────────────────────────────
def test_records_carry_tor_only_when_true_and_never_for_the_own_domain():
    # The own row is TITLED on purpose: a bare own row is skipped by _default_shaped
    # before the "name != own" guard in bootstrap_domain_records is ever reached, so a
    # bare row would leave that guard unpinned (post-merge review R21). With a title
    # the row IS recorded, and only the guard keeps the tor key off it.
    rows = [Domain(name="mesh.example", title="Mesh HQ", tor=True),
            Domain(name="a.example"), Domain(name="b.example", tor=True)]
    recs = bootstrap_domain_records(rows, own_name="mesh.example")
    by = {r["name"]: r for r in recs}
    assert "tor" not in by["a.example"]
    assert by["b.example"]["tor"] is True
    assert "mesh.example" in by, "the titled own row must be recorded for the pin to bite"
    assert by["mesh.example"]["title"] == "Mesh HQ"
    assert "tor" not in by["mesh.example"]
    # an untouched own domain stays unrecorded (emission neutrality) — a tor on it
    # is not "something the rest of the config does not carry"... except it is not
    # a front door either; the row is recorded only for its OTHER fields.
    assert bootstrap_domain_records([Domain(name="mesh.example")], "mesh.example") == ()


def test_a_saved_record_round_trips_the_front_door():
    rows = [Domain(name="mesh.example"), Domain(name="b.example", tor=True)]
    cfg = LocalMeshBootstrapConfig(cluster_domain="mesh.example",
                                   domains=bootstrap_domain_records(rows, "mesh.example"))
    again = LocalMeshBootstrapConfig.from_dict(cfg.to_dict())
    md = domains_from_bootstrap(again)
    assert md.by_name("b.example").tor is True
    assert md.by_name("mesh.example").tor is False
    # a hand-edited "yes" is not an onion
    junk = LocalMeshBootstrapConfig.from_dict(
        {"domains": [{"name": "c.example", "tor": "yes"}]})
    assert "tor" not in junk.domains[0]


def test_record_walk_writes_the_walks_front_door_into_the_record():
    rec = LocalMeshBootstrapConfig(cluster_domain="mesh.example",
                                   domains=({"name": "b.example", "title": "",
                                             "idp": "superdomain",
                                             "optional_services": []},))
    md = LocalMeshDomains(domains=[Domain(name="mesh.example"),
                                   Domain(name="b.example", tor=True)],
                          own_name="mesh.example")
    record_walk(rec, md, ["b.example"])
    assert rec.domains[0]["tor"] is True
    md.by_name("b.example").tor = False
    record_walk(rec, md, ["b.example"])
    assert "tor" not in rec.domains[0]


def test_the_import_into_node_images_keeps_the_front_door():
    # #636's "Create nodes for local cloud" import copies each saved domain's title,
    # sign-in and services onto the image flow's rows. It landed without Domain.tor,
    # so merged as-is it dropped the front door the local mesh was run with.
    rows = [Domain(name="mesh.example"), Domain(name="b.example", tor=True),
            Domain(name="c.example")]
    saved = LocalMeshBootstrapConfig(
        cluster_domain="mesh.example",
        domains=bootstrap_domain_records(rows, "mesh.example"))
    md = imported_mesh_domains(saved)
    cfg = ImageConfig(mode="mesh", cluster_domain="mesh.example")
    assert apply_imported_domains(cfg, md) == ["b.example", "c.example"]
    by = {d.name: d for d in cfg.domains}
    assert by["b.example"].tor is True and by["c.example"].tor is False
    assert cfg.mesh_manifest()["domains"][0]["tor"] is True
    # an existing row of the same name takes the record's answer, either way
    cfg.domains[1].tor = True
    apply_imported_domains(cfg, md)
    assert {d.name: d.tor for d in cfg.domains} == {"b.example": True,
                                                    "c.example": False}
    lines = imported_domains_lines(md)
    assert lines[0].endswith("; its own Tor front door")
    assert "Tor" not in lines[1]


def _boot(tmp_path, with_tor, own_idp=(), tor_rows=True):
    cfg = LocalMeshBootstrapConfig(
        cluster_domain="mesh.example", with_tor=with_tor, own_idp_domains=own_idp,
        domains=tuple(dict(r, **({"tor": True} if tor_rows else {})) for r in (
            {"name": "shop.example", "title": "", "idp": "own",
             "optional_services": []},
            {"name": "blog.example", "title": "", "idp": "superdomain",
             "optional_services": []},
            {"name": "mesh.example", "title": "T", "idp": "superdomain",
             "optional_services": []})))
    return LocalMeshBootstrap(str(tmp_path), cfg)


def test_a_tor_stack_threads_one_entry_per_tor_domain(tmp_path, monkeypatch):
    monkeypatch.setenv("TOR_ONION_DOMAINS", "inherited=default")
    node = _boot(tmp_path, True, own_idp=("shop.example",))._stack_node()
    env = node._build_env(write_overlays=False)
    # the own domain is the primary onion, never an entry; the tenant follows what
    # the stack REGISTERS (own_idp_domains), and the inherited value is overridden
    assert env["TOR_ONION_DOMAINS"] == "shop-example=shop-example blog-example=default"
    assert env["TOR"] == "1"


def test_the_tenant_follows_own_idp_domains_not_the_rows_label(tmp_path):
    # a row labelled idp=own that the stack does not stand a Casdoor up for has no
    # issuer in APP_TENANCY_*, so its onion must map to `default`
    node = _boot(tmp_path, True, own_idp=())._stack_node()
    assert node._build_env(write_overlays=False)["TOR_ONION_DOMAINS"] == \
        "shop-example=default blog-example=default"


def test_a_tor_off_stack_threads_nothing(tmp_path, monkeypatch):
    monkeypatch.setenv("TOR_ONION_DOMAINS", "inherited=default")
    node = _boot(tmp_path, False)._stack_node()
    env = node._build_env(write_overlays=False)
    assert "TOR_ONION_DOMAINS" not in env
    assert env["TOR"] == ""
    assert node.tor_domains_overlay == ""


def test_a_tor_stack_with_no_tor_domain_passes_nothing_new(tmp_path, monkeypatch):
    # TOR=1 and no Tor domain is the one-onion stack it always was: the variable is
    # ABSENT (never set empty), so the env equals the one from before this existed —
    # and an inherited value still cannot mint onions this mesh never chose.
    monkeypatch.delenv("TOR_ONION_DOMAINS", raising=False)
    node = _boot(tmp_path, True, tor_rows=False)._stack_node()
    plain = node._build_env(write_overlays=False)
    assert plain["TOR"] == "1" and "TOR_ONION_DOMAINS" not in plain
    assert node.tor_domains_overlay == ""
    monkeypatch.setenv("TOR_ONION_DOMAINS", "inherited=default")
    assert node._build_env(write_overlays=False) == plain


_REAL_RUNNING_TOR_PROBE = LocalStackNode._running_tor_has_domains


@pytest.fixture(autouse=True)
def _no_docker_probe_unless_asked(monkeypatch):
    """The overlay property asks the RUNNING tor container when the node object does
    not know (a bare node, a stack started from the command line). No test here may
    depend on what docker happens to be running on the machine it runs on, so the
    probe answers False unless a test puts the real one back (``_real_probe``)."""
    monkeypatch.setattr(LocalStackNode, "_running_tor_has_domains", lambda self: False)


def _real_probe(monkeypatch, tor_env, *, running=True, which="/usr/bin/docker"):
    """Put the real probe back and fake docker underneath it: ``tor_env`` is the
    container's environment (a list of KEY=VALUE strings)."""
    from hugmesh_studio.core import local_stack_node as lsn
    monkeypatch.setattr(LocalStackNode, "_running_tor_has_domains",
                        _REAL_RUNNING_TOR_PROBE)
    calls = []

    class _R:
        def __init__(self, out, rc=0):
            self.stdout, self.returncode = out, rc

    def fake_run(argv, **_kw):
        calls.append(list(argv))
        if argv[:2] == ["docker", "ps"]:
            return _R("abc123\n" if running else "")
        return _R("".join(e + "\n" for e in tor_env))
    monkeypatch.setattr(lsn.shutil, "which", lambda _n: which)
    monkeypatch.setattr(lsn.subprocess, "run", fake_run)
    return calls


def test_a_bare_node_finds_the_overlay_from_the_running_tor_container(tmp_path,
                                                                      monkeypatch):
    # The QEMU and mesh-emulation pod views build LocalStackNode(generator_dir) with
    # no with_tor and no tor_domains, and a stack started by `make stack-up TOR=1
    # BRAND_B=1` is unknown to the Studio altogether. A scale from either must still
    # load the overlay, or the new fe-gateway replica has no onion host map.
    calls = _real_probe(monkeypatch, ["PATH=/usr/bin", "TOR=1",
                                      "TOR_ONION_DOMAINS=brandb=brandb"])
    bare = LocalStackNode(str(tmp_path))
    overlay = os.path.join(str(tmp_path), "tests", "stack", "compose.tor-domains.yaml")
    assert bare.tor_domains_overlay == overlay
    # asked of the right container: by compose label, running only
    ps = calls[0]
    assert "label=com.docker.compose.project=hugmesh-local" in ps
    assert "label=com.docker.compose.service=hugmesh-tor" in ps and "status=running" in ps
    monkeypatch.setattr(mm, "_compose_base", lambda: ["docker", "compose"])
    unit = SimpleNamespace(scale=mm.ScaleTarget("compose-service", "hugmesh-fe-gateway",
                                                "hugmesh-local", refused=""))
    argv, refused = mm.scale_argv(unit, 2, generator_dir=str(tmp_path), node=bare)
    assert not refused and ["-f", overlay, "up"] == argv[argv.index("-f", 5):][:3]


@pytest.mark.parametrize("env,running,which", [
    (["TOR=1"], True, "/usr/bin/docker"),                         # a one-onion stack
    (["TOR=1", "TOR_ONION_DOMAINS="], True, "/usr/bin/docker"),   # set empty
    (["TOR=1", "TOR_ONION_DOMAINS=  "], True, "/usr/bin/docker"),
    (["NOT_TOR_ONION_DOMAINS=a=b"], True, "/usr/bin/docker"),     # another variable
    (["TOR_ONION_DOMAINS=brandb=brandb"], False, "/usr/bin/docker"),  # not running
    (["TOR_ONION_DOMAINS=brandb=brandb"], True, None),            # no docker at all
])
def test_a_bare_node_loads_no_overlay_unless_the_running_stack_has_domains(
        tmp_path, monkeypatch, env, running, which):
    _real_probe(monkeypatch, env, running=running, which=which)
    assert LocalStackNode(str(tmp_path)).tor_domains_overlay == ""


def test_an_unreadable_docker_answer_loads_no_overlay(tmp_path, monkeypatch):
    from hugmesh_studio.core import local_stack_node as lsn
    _real_probe(monkeypatch, [])
    def boom(argv, **_kw):
        raise OSError("docker went away")
    monkeypatch.setattr(lsn.subprocess, "run", boom)
    assert LocalStackNode(str(tmp_path)).tor_domains_overlay == ""


def test_a_scale_loads_the_overlay_the_stack_was_brought_up_with(tmp_path, monkeypatch):
    # A replica created without the overlay would be an fe-gateway with no onion host
    # map: it would serve every onion as the default brand while its siblings refuse
    # the unregistered ones.
    monkeypatch.setattr(mm, "_compose_base", lambda: ["docker", "compose"])
    unit = SimpleNamespace(scale=mm.ScaleTarget("compose-service", "hugmesh-fe-gateway",
                                                "hugmesh-local", refused=""))
    with_doms = _boot(tmp_path, True)._stack_node()
    overlay = os.path.join(str(tmp_path), "tests", "stack", "compose.tor-domains.yaml")
    assert with_doms.tor_domains_overlay == overlay
    argv, refused = mm.scale_argv(unit, 2, generator_dir=str(tmp_path), node=with_doms)
    assert not refused
    assert argv[:9] == ["docker", "compose", "-p", "hugmesh-local",
                        "-f", with_doms.compose_file, "-f", overlay, "up"]
    # no Tor domain: exactly the command from before
    plain = _boot(tmp_path, True, tor_rows=False)._stack_node()
    argv, _ = mm.scale_argv(unit, 2, generator_dir=str(tmp_path), node=plain)
    assert argv == ["docker", "compose", "-p", "hugmesh-local", "-f", plain.compose_file,
                    "up", "-d", "--no-deps", "--no-recreate", "--scale",
                    "hugmesh-fe-gateway=2", "hugmesh-fe-gateway"]


# ── 4. the readouts ───────────────────────────────────────────────────────────────
def _onion_dir(tmp_path):
    d = tmp_path / "tests" / "stack" / "tor-onion"
    d.mkdir(parents=True)
    return d


def test_onion_urls_are_fresh_valid_and_per_slug(tmp_path, monkeypatch):
    d = _onion_dir(tmp_path)
    (d / "hostname").write_text(ONION_P + "\n")
    (d / "brandb.hostname").write_text(ONION_B + "\n")
    (d / "acme-example.hostname").write_text(ONION_A + "\n")
    (d / "Bad_Slug.hostname").write_text(ONION_A + "\n")       # slug the node refuses
    (d / "junk.hostname").write_text("not-an-onion\n")          # not a v3 onion
    stale = d / "gone.hostname"
    stale.write_text(ONION_A + "\n")
    old = time.time() - 3600
    os.utime(stale, (old, old))                                 # a previous container's
    node = LocalStackNode(str(tmp_path))
    monkeypatch.setattr(node, "_tor_started_at", lambda: time.time() - 60)
    assert node.onion_urls() == {"acme-example": f"https://{ONION_A}/",
                                 "brandb": f"https://{ONION_B}/"}
    assert node.onion_url("brandb") == f"https://{ONION_B}/"
    # by the domain's NAME as well as by its key directory name
    assert node.onion_url("acme.example") == f"https://{ONION_A}/"
    assert node.onion_url("acme-example") == f"https://{ONION_A}/"
    assert node.onion_url("other.example") == ""
    assert node.onion_url("gone") == ""
    assert node.onion_url() == f"https://{ONION_P}/"            # the primary unchanged
    # nothing running -> nothing handed out (#581's rule, per-domain half)
    monkeypatch.setattr(node, "_tor_started_at", lambda: None)
    assert node.onion_urls() == {} and node.onion_url("brandb") == ""


def test_a_readout_that_is_not_a_v3_onion_name_is_never_handed_out_shape(tmp_path, monkeypatch):
    """The readout directory is shared and root-owned, so the CONTENT is checked as well
    as the slug: a v3 onion name is exactly 56 characters of the base32 alphabet
    (a-z and 2-7), then ".onion". Digits 0, 1, 8 and 9, upper case, text before or
    after the name, and a wrong length are each refused; only the well-formed name is
    handed out as a login URL."""
    d = _onion_dir(tmp_path)
    good = "c" * 55 + "7" + ".onion"                     # uses the digit end of base32
    bad = {
        "digit-zero": "0" * 56 + ".onion",
        "digit-one": "a" * 55 + "1" + ".onion",
        "digit-eight": "a" * 55 + "8" + ".onion",
        "digit-nine": "a" * 55 + "9" + ".onion",
        "upper-case": "A" * 56 + ".onion",
        "mixed-case": "a" * 55 + "B" + ".onion",
        "prefix": "evil." + "a" * 56 + ".onion",
        "suffix": "a" * 56 + ".onion.evil.example",
        "short": "a" * 55 + ".onion",
        "long": "a" * 57 + ".onion",
        "not-onion": "a" * 56 + ".onionx",
        "empty-label": ".onion",
    }
    (d / "good.hostname").write_text(good + "\n")
    for slug, text in bad.items():
        (d / f"{slug}.hostname").write_text(text + "\n")
    node = LocalStackNode(str(tmp_path))
    monkeypatch.setattr(node, "_tor_started_at", lambda: time.time() - 60)
    assert node.onion_urls() == {"good": f"https://{good}/"}, sorted(node.onion_urls())
    for slug in bad:
        assert node.onion_url(slug) == "", slug


class _MonNode:
    """A LocalStackNode stand-in: scripted compose ps, a primary onion, and the
    per-domain readouts ``onion_urls`` would hand out."""
    compose_file = "/g/tests/stack/compose.local.yaml"
    public_https_port = 8488
    public_host_port = 8088
    web_url = "https://localhost:8488"
    plain_web_url = "http://localhost:8088"

    def __init__(self, rows_text, onion="", domains=None, names=()):
        self._rows, self._onion = rows_text, onion
        self._domains = dict(domains or {})
        self.tor_domains = names

    def status(self):
        return SimpleNamespace(running=True, detail="2 container(s)")

    def onion_url(self):
        return self._onion

    def onion_urls(self):
        return dict(self._domains)

    def _probe(self, cmd, timeout=15):
        if "compose -f" in " ".join(cmd):
            return 0, self._rows
        return 1, f"unscripted: {cmd}"


_TOR_ROWS = [
    {"Name": "hugmesh-local-hugmesh-tor-1", "Service": "hugmesh-tor", "State": "running",
     "Status": "Up (healthy)", "Health": "healthy", "Image": "tor", "ExitCode": 0,
     "Publishers": []},
    {"Name": "hugmesh-local-hugmesh-tor-client-1", "Service": "hugmesh-tor-client",
     "State": "running", "Status": "Up (healthy)", "Health": "healthy", "Image": "tor",
     "ExitCode": 0,
     "Publishers": [{"URL": "127.0.0.1", "TargetPort": 9050, "PublishedPort": 9050,
                     "Protocol": "tcp"}]},
]


def _monitor_lane_units(monkeypatch, **kw):
    import json
    monkeypatch.setattr(mm.shutil, "which", lambda t: "/usr/bin/docker")
    monkeypatch.setattr(mm, "_compose_base", lambda: ["docker", "compose"])
    node = _MonNode(json.dumps(_TOR_ROWS), **kw)
    lane, units, _notes, errors = mm._compose_units(node, "/g", [], {}, mm._Budget(25))
    assert lane.running is True and not errors
    return lane, units


def _monitor_units(monkeypatch, **kw):
    return _monitor_lane_units(monkeypatch, **kw)[1]


def test_the_lane_counts_containers_not_door_rows(monkeypatch):
    """The compose lane's summary counts CONTAINERS; a domain's Door is a row of the
    one hugmesh-tor container, not a container (two containers with two domain
    onions read as four before)."""
    lane, units = _monitor_lane_units(
        monkeypatch, onion=f"https://{ONION_P}/",
        domains={"brandb": f"https://{ONION_B}/", "acme-example": f"https://{ONION_A}/"},
        names=(("acme.example", "acme-example", "default"),))
    assert len(units) == 4                                   # 2 containers + 2 doors
    assert lane.detail == f"project {mm._COMPOSE_PROJECT} · 2 container(s)"
    lane, units = _monitor_lane_units(monkeypatch, onion=f"https://{ONION_P}/")
    assert len(units) == 2
    assert lane.detail == f"project {mm._COMPOSE_PROJECT} · 2 container(s)"


def test_the_monitor_shows_one_door_per_domain_onion(monkeypatch):
    units = _monitor_units(
        monkeypatch, onion=f"https://{ONION_P}/",
        domains={"brandb": f"https://{ONION_B}/", "acme-example": f"https://{ONION_A}/"},
        names=(("acme.example", "acme-example", "default"),))
    tor = [u for u in units if u.owner == "hugmesh-tor"]
    assert len(tor) == 3                                 # the container + two onions
    primary, *doors = tor
    assert ONION_P in primary.external                   # the primary row is unchanged
    by = {u.name: u for u in doors}
    assert sorted(by) == ["hugmesh-local-hugmesh-tor-1 · acme.example onion",
                          "hugmesh-local-hugmesh-tor-1 · brandb onion"]
    a = by["hugmesh-local-hugmesh-tor-1 · acme.example onion"]
    b = by["hugmesh-local-hugmesh-tor-1 · brandb onion"]
    # THAT domain's login URL, over https — the primary door's scheme (#598/#600/#628)
    assert a.external == f"https://{ONION_A}/login"
    assert b.external == f"https://{ONION_B}/login"
    for u in (a, b):
        assert u.door.url == "" and u.external in u.door.blocked
        assert "Tor Browser" in u.door.blocked
        assert u.ready == primary.ready and u.phase == primary.phase
        assert u.scale.refused                           # one tor, not a workload
    # the SOCKS client never carries an onion
    client = [u for u in units if u.owner == "hugmesh-tor-client"]
    assert len(client) == 1 and ".onion" not in client[0].external


def test_no_domain_onions_means_no_extra_rows(monkeypatch):
    units = _monitor_units(monkeypatch, onion=f"https://{ONION_P}/")
    assert len([u for u in units if u.owner == "hugmesh-tor"]) == 1


def test_a_node_without_the_seam_still_renders(monkeypatch):
    class _Old(_MonNode):
        def onion_urls(self):
            raise RuntimeError("no such seam")
    import json
    monkeypatch.setattr(mm.shutil, "which", lambda t: "/usr/bin/docker")
    monkeypatch.setattr(mm, "_compose_base", lambda: ["docker", "compose"])
    lane, units, _n, errors = mm._compose_units(_Old(json.dumps(_TOR_ROWS)), "/g", [],
                                                {}, mm._Budget(25))
    assert not errors and len([u for u in units if u.owner == "hugmesh-tor"]) == 1


# ── 5. Go-Live ────────────────────────────────────────────────────────────────────
def _golive(tmp_path, monkeypatch, cluster_domain="mesh.example"):
    exp = tmp_path / "export"
    exp.mkdir()
    (exp / "hostname").write_text(ONION_P + "\n")
    (exp / "shop-example.hostname").write_text(ONION_A + "\n")
    (exp / "half-written.hostname").write_text("not-an-onion\n")
    cd = tmp_path / "cluster-domain"
    cd.write_text(cluster_domain + "\n" if cluster_domain else "")
    monkeypatch.setenv("GL_ONION_EXPORT_DIR", str(exp))
    monkeypatch.setenv("GOLIVE_CLUSTER_DOMAIN_FILE", str(cd))
    monkeypatch.setenv("GOLIVE_DOMAINS_FILE", str(tmp_path / "no-domains-file"))
    drv = GoLiveDriver(GENERATOR_DIR)
    drv._providers = [GoLiveProvider(id="tor-onion", mechanism="onion", model="onion"),
                      GoLiveProvider(id="byo-domain", mechanism="files", model="dns")]
    return drv


def test_golive_onion_accepts_a_tor_domain_and_names_one_without_a_front_door(
        tmp_path, monkeypatch):
    drv = _golive(tmp_path, monkeypatch)
    # ONE reader of the export directory (the plan's), so only a well-formed v3
    # address under a well-formed name counts
    assert drv.tor_domain_onions() == {"shop-example": ONION_A}
    assert drv.domain_onion("shop.example") == ONION_A
    assert drv.domain_onion("blog.example") == ""
    assert drv.domain_onion("") == ""

    def probs(domain):
        return [p for p in drv.preflight(GoLiveOptions(provider="tor-onion", domain=domain))
                if "Tor front door" in p]
    assert probs("") == []                              # onion still needs no domain
    assert probs("mesh.example") == []                  # the node's own = the primary
    assert probs("shop.example") == []                  # a Tor domain here
    miss = probs("blog.example")
    assert len(miss) == 1 and "blog.example" in miss[0] and "shop-example" in miss[0]


@pytest.mark.parametrize("spelling", ["Mesh.EXAMPLE", "mesh.example.", " mesh.example",
                                      "MESH.example.\t"])
def test_golive_reads_the_own_domain_in_any_spelling_the_plan_reads_it_in(
        tmp_path, monkeypatch, spelling):
    # plan_rows lowercases and strips what is typed, so the node's own domain typed in
    # another case, with a root dot or with a stray blank is STILL the node's own: the
    # preflight must not claim it "has no Tor front door" (post-merge review R-golive).
    drv = _golive(tmp_path, monkeypatch)
    opts = GoLiveOptions(provider="tor-onion", domain=spelling)
    assert [p for p in drv.preflight(opts) if "Tor front door" in p] == []
    assert [w for w, _h in plan_rows(drv, opts) if "this run's domain" in w] == []


def test_golive_reads_a_baked_cluster_domain_in_any_spelling_too(tmp_path, monkeypatch):
    # The baked file can say "Mesh.Example." as well: the typed "mesh.example" is still
    # the node's own domain, in the preflight AND in the plan.
    drv = _golive(tmp_path, monkeypatch, cluster_domain="Mesh.Example.")
    opts = GoLiveOptions(provider="tor-onion", domain="mesh.example")
    assert [p for p in drv.preflight(opts) if "Tor front door" in p] == []
    assert [w for w, _h in plan_rows(drv, opts) if "this run's domain" in w] == []


@pytest.mark.parametrize("spelling", ["Shop.EXAMPLE", "shop.example.", " shop.example"])
def test_golive_finds_a_tor_domains_onion_in_any_spelling(tmp_path, monkeypatch, spelling):
    drv = _golive(tmp_path, monkeypatch)
    opts = GoLiveOptions(provider="tor-onion", domain=spelling)
    assert [p for p in drv.preflight(opts) if "Tor front door" in p] == []
    rows = [h for w, h in plan_rows(drv, opts) if "this run's domain" in w]
    assert len(rows) == 1 and ONION_A in rows[0], rows


def test_golive_still_names_a_domain_with_no_front_door_in_any_spelling(tmp_path,
                                                                        monkeypatch):
    drv = _golive(tmp_path, monkeypatch)
    for spelling in ("Blog.EXAMPLE", "blog.example."):
        opts = GoLiveOptions(provider="tor-onion", domain=spelling)
        assert len([p for p in drv.preflight(opts) if "Tor front door" in p]) == 1


def test_golive_says_nothing_about_a_front_door_where_the_own_domain_is_unknown(
        tmp_path, monkeypatch):
    # No baked cluster domain (the Studio on a workstation): the typed domain may
    # well be the node's own, which the node's onion opens — so nothing is claimed.
    drv = _golive(tmp_path, monkeypatch, cluster_domain="")
    opts = GoLiveOptions(provider="tor-onion", domain="blog.example")
    assert [p for p in drv.preflight(opts) if "Tor front door" in p] == []
    assert not [w for w, _h in plan_rows(drv, opts) if "this run's domain" in w]


def test_the_golive_plan_names_the_runs_domain_onion_on_both_faces(tmp_path, monkeypatch):
    # plan_rows is the ONE call the GUI's Generate step and the TUI's go-live screen
    # both render, so a row here IS on both faces.
    drv = _golive(tmp_path, monkeypatch)

    def run_row(domain, provider="tor-onion"):
        rows = plan_rows(drv, GoLiveOptions(provider=provider, domain=domain))
        return [h for w, h in rows if w == f"Tor: {domain} (this run's domain)"]
    assert run_row("shop.example") == [
        f"https://{ONION_A}/ — this domain's own onion, the same gateway"]
    none = run_row("blog.example")
    assert len(none) == 1 and none[0].startswith("no onion of its own on this node")
    # nothing is added for the cluster domain, for no domain, or another mechanism
    assert run_row("mesh.example") == [] and run_row("") == []
    assert run_row("shop.example", provider="byo-domain") == []
    # the TUI screen prints exactly these lines
    from hugmesh_studio.tui.golive import GoLiveScreen
    screen = GoLiveScreen()
    screen.driver = drv
    screen.opts = GoLiveOptions(provider="tor-onion", domain="shop.example")
    text = "\n".join(screen.plan_lines(SimpleNamespace(generator_dir=GENERATOR_DIR)))
    assert text == "\n".join(exposure_lines(plan_rows(drv, screen.opts)))
    assert f"Tor: shop.example (this run's domain)  https://{ONION_A}/" in text


# ── 6. the compose writer, EXECUTED ───────────────────────────────────────────────
_STUB_TOR = r'''#!/bin/sh
# stub tor: honour -f, mint EVERY configured onion (one per HiddenServiceDir, named
# after the directory), record what was published when it started, then idle or die.
[ "$1" = "-f" ] || { echo "stub tor: expected -f <torrc>, got $*" >&2; exit 64; }
torrc="$2"
# real tor writes a HiddenServiceDir's hostname file mode 0600, and cp keeps the
# source mode: the readouts a host-side reader opens must be chmod-ed by the script
umask 077
if [ -n "${STUB_SEEN:-}" ]; then
  ls -a "$STUB_OUT" "$STUB_MAP" > "$STUB_SEEN" 2>/dev/null || true
fi
sleep 0.3
sed -n 's/^HiddenServiceDir //p' "$torrc" | while read -r hs; do
  base="$(basename "$hs")"
  case "$base" in
    hugmesh-onion) c=p ;;
    brandb) c=b ;;
    acme-example) c=a ;;
    *) c=z ;;
  esac
  if [ "${STUB_BAD:-}" = "$base" ]; then
    echo "evil.example" > "$hs/hostname"
  elif [ "${STUB_SHORT:-}" = "$base" ]; then
    # base32 alphabet, ".onion" suffix, but 55 characters (a v3 name has 56)
    printf '%s.onion\n' "$(printf "%055d" 0 | tr 0 "$c")" > "$hs/hostname"
  elif [ "${STUB_LONG:-}" = "$base" ]; then
    printf '%s.onion\n' "$(printf "%057d" 0 | tr 0 "$c")" > "$hs/hostname"
  elif [ -n "${STUB_DELAY_DOMAINS:-}" ] && [ "$base" != hugmesh-onion ]; then
    # a domain key minted only STUB_DELAY_DOMAINS seconds after the primary's
    ( sleep "$STUB_DELAY_DOMAINS"; printf '%s.onion\n' "$(printf "%056d" 0 | tr 0 "$c")" > "$hs/hostname" ) &
  else
    printf '%s.onion\n' "$(printf "%056d" 0 | tr 0 "$c")" > "$hs/hostname"
  fi
done
log="$(sed -n 's/^Log notice file //p' "$torrc")"
[ -n "$log" ] && echo "[notice] Bootstrapped 100% (done): Done" >> "$log"
if [ -n "${STUB_DIE:-}" ]; then sleep 1.5; exit "$STUB_DIE"; fi
trap 'exit 0' TERM INT
while :; do sleep 0.1; done
'''


def _exe(path, body):
    path.write_text(body)
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def _sandbox(tmp_path, domains, map_dir=True):
    # ``map_dir`` False = the host map's directory is NOT mounted, which is every
    # stack with no Tor domain (compose mounts it through the overlay only).
    for sub in ("bin", "data", "out") + (("map",) if map_dir else ()):
        (tmp_path / sub).mkdir()
    _exe(tmp_path / "bin" / "tor", _STUB_TOR)
    # chown is a stub (the test user is not root), but it RECORDS what it was asked to
    # do and whether the target existed at that moment: tor refuses a HiddenServiceDir
    # it does not own, so the per-domain key root must be chowned AFTER it is created.
    _exe(tmp_path / "bin" / "chown",
         "#!/bin/sh\n"
         'for last; do :; done\n'
         'if [ -d "$last" ]; then e=exists; else e=missing; fi\n'
         'echo "$* [$e]" >> "$STUB_CHOWN"\n'
         "exit 0\n")
    # The entrypoint resolves upstream names before tor starts (tor 0.4.9 takes
    # addresses only). This resolver echoes the name back, so the torrc keeps the
    # names these assertions spell; tests/stack/tor_flip_wiring.py proves the real one.
    _exe(tmp_path / "bin" / "resolve", '#!/bin/sh\necho "$1"\n')
    # A SLOW cp for the per-domain readouts only: if the primary were published
    # before them, the moment it appears would find them missing — deterministically,
    # not by a millisecond race.
    real_cp = shutil.which("cp")
    _exe(tmp_path / "bin" / "cp",
         "#!/bin/sh\n"
         "for last; do :; done\n"
         'case "$last" in */hostname) ;; *.hostname) sleep 0.4 ;; esac\n'
         f'exec "{real_cp}" "$@"\n')
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(("TOR_", "HUGMESH_TOR_"))}
    env.update({
        "PATH": str(tmp_path / "bin") + os.pathsep + env.get("PATH", ""),
        "HUGMESH_TOR_DATA_DIR": str(tmp_path / "data"),
        "HUGMESH_TOR_OUT_DIR": str(tmp_path / "out"),
        "HUGMESH_TOR_TORRC": str(tmp_path / "torrc"),
        "HUGMESH_TOR_BIN": str(tmp_path / "bin" / "tor"),
        "HUGMESH_TOR_MAP_DIR": str(tmp_path / "map"),
        "HUGMESH_TOR_RESOLVER": str(tmp_path / "bin" / "resolve"),
        "STUB_OUT": str(tmp_path / "out"), "STUB_MAP": str(tmp_path / "map"),
        "STUB_SEEN": str(tmp_path / "seen"),
        "STUB_CHOWN": str(tmp_path / "chown.log"),
        "TOR_ONION_UPSTREAM": "up80.test:8080",
        "TOR_ONION_TLS_UPSTREAM": "up443.test:8443",
    })
    if domains is not None:
        env["TOR_ONION_DOMAINS"] = domains
    return env


def _wait(pred, timeout=8.0):
    end = time.time() + timeout
    while time.time() < end:
        if pred():
            return True
        time.sleep(0.05)
    return pred()


def _run_until_published(tmp_path, domains, map_dir=True, extra_env=None):
    env = _sandbox(tmp_path, domains, map_dir=map_dir)
    env.update(extra_env or {})
    proc = subprocess.Popen(["sh", ENTRY], env=env, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, text=True)
    primary = tmp_path / "out" / "hostname"
    ok = _wait(lambda: primary.exists() and primary.read_text().strip())
    # captured THE MOMENT the primary appears: the primary is published LAST, so the
    # map and every domain readout must already be there
    snap = {p.name: p.read_text() for p in (tmp_path / "out").iterdir()}
    mp = tmp_path / "map" / "onion-hosts.map"
    snap_map = mp.read_text() if mp.exists() else None
    return proc, ok, snap, snap_map


def _stop(proc):
    proc.terminate()
    try:
        return proc.wait(timeout=10), proc.stdout.read()
    except subprocess.TimeoutExpired:
        proc.kill()
        return -999, ""


def _modes(d):
    return {p.name: stat.S_IMODE(p.stat().st_mode) for p in d.iterdir()}


def _hs_dirs(torrc_text):
    return re.findall(r"^HiddenServiceDir (.+)$", torrc_text, re.M)


def test_n_domains_mint_n_stanzas_n_readouts_and_one_host_map(tmp_path):
    proc, ok, snap, snap_map = _run_until_published(
        tmp_path, "brandb=brandb, acme-example=default BAD=x brandb ok=Not_Valid")
    try:
        assert ok, "the primary onion was never published"
        torrc = (tmp_path / "torrc").read_text()
        data = str(tmp_path / "data")
        assert _hs_dirs(torrc) == [f"{data}/hugmesh-onion",
                                   f"{data}/hugmesh-onion.d/brandb",
                                   f"{data}/hugmesh-onion.d/acme-example"]
        # every stanza fronts the SAME two upstreams
        assert torrc.count("HiddenServicePort 80 up80.test:8080") == 3
        assert torrc.count("HiddenServicePort 443 up443.test:8443") == 3
        assert torrc.count("HiddenServiceVersion 3") == 3
        # readouts: already in place when the primary appeared
        assert snap.get("brandb.hostname", "").strip() == ONION_B
        # world-readable: the stub tor writes its hostname files 0600 (as real tor
        # does), and the host-side readers (the Studio's onion_urls, run.sh --via
        # onion-domains, the live check) read the bind-mounted directory as the
        # operator, not as the container's user
        assert _wait(lambda: _modes(tmp_path / "out") ==
                     {"hostname": 0o644, "brandb.hostname": 0o644,
                      "acme-example.hostname": 0o644}), _modes(tmp_path / "out")
        assert snap.get("acme-example.hostname", "").strip() == ONION_A
        assert snap_map is not None, "the host map was not written before the primary"
        lines = [ln for ln in snap_map.splitlines() if ln and not ln.startswith("#")]
        # the mesh's own onion FIRST, as `default` (#39 writer contract point 1)
        assert lines == [f"{ONION_P}=default", f"{ONION_B}=brandb",
                         f"{ONION_A}=default"]
        # temp-then-rename: no temp file left beside it
        assert sorted(os.listdir(tmp_path / "map")) == ["onion-hosts.map"]
    finally:
        rc, log = _stop(proc)
    assert rc == 0
    assert "REFUSED TOR_ONION_DOMAINS entry 'BAD=x'" in log
    assert "REFUSED TOR_ONION_DOMAINS entry 'ok=Not_Valid'" in log
    assert "skipped a repeated TOR_ONION_DOMAINS slug 'brandb'" in log
    # nothing outlives the container: readouts AND the map
    assert os.listdir(tmp_path / "out") == []
    assert not (tmp_path / "map" / "onion-hosts.map").exists()


def test_a_glob_in_the_domain_list_is_never_expanded(tmp_path):
    """TOR_ONION_DOMAINS is split into words by the shell; a token such as `*=default`
    must stay a (refused) token and never expand to the names of files in the
    container's working directory, which would mint an onion for each. Run from a
    directory that holds a file named `evil=default`."""
    work = tmp_path / "cwd"
    work.mkdir()
    (work / "evil=default").write_text("")
    env = _sandbox(tmp_path, "*=default brandb=brandb")
    proc = subprocess.Popen(["sh", ENTRY], env=env, cwd=str(work),
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    primary = tmp_path / "out" / "hostname"
    ok = _wait(lambda: primary.exists() and primary.read_text().strip())
    snap = sorted(p.name for p in (tmp_path / "out").iterdir())
    torrc = (tmp_path / "torrc").read_text() if (tmp_path / "torrc").exists() else ""
    rc, log = _stop(proc)
    assert ok, log
    assert snap == ["brandb.hostname", "hostname"], snap
    assert "evil" not in torrc
    assert "REFUSED TOR_ONION_DOMAINS entry '*=default'" in log
    assert rc == 0


def test_the_primary_is_published_only_after_every_domain_key_exists(tmp_path):
    """THE ORDER GUARANTEE against a tor that mints a domain's key LATE. Every reader
    keys off the primary readout, so the script waits for EVERY key before it writes
    the map and publishes anything (its "ORDER MATTERS" rule). The stub above mints
    all keys at once, so the tests before this one held that rule only by the stub's
    timing (R15 of the robustness review): with the wait cut back to the primary
    alone they stayed green while a live stack would have got a map naming only the
    primary — brand B's onion refused with 403 until a restart — and a false "not
    minted within 120s". Here the domain key appears 3 s after the primary's: for as
    long as it is missing the primary readout must not exist (looked at every 50 ms,
    over at least ten looks), and once it is there both readouts and the complete
    map follow."""
    env = _sandbox(tmp_path, "brandb=brandb")
    env["STUB_DELAY_DOMAINS"] = "3"
    proc = subprocess.Popen(["sh", ENTRY], env=env, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, text=True)
    primary_key = tmp_path / "data" / "hugmesh-onion" / "hostname"
    domain_key = tmp_path / "data" / "hugmesh-onion.d" / "brandb" / "hostname"
    readout = tmp_path / "out" / "hostname"
    try:
        assert _wait(lambda: primary_key.exists(), timeout=15), \
            "the stub tor never minted the primary key"
        looks = 0
        deadline = time.time() + 20.0
        while not domain_key.exists():
            # the domain key is checked FIRST (the loop condition): the real script
            # publishes the primary at least 0.4 s after that key exists (the slowed
            # cp of the domain readout), so this can never see a publish that the
            # key entitled
            assert not readout.exists(), \
                "the primary readout was published while the domain key was missing"
            assert time.time() < deadline, "the stub tor never minted the domain key"
            looks += 1
            time.sleep(0.05)
        assert looks >= 10, f"only {looks} looks between the two keys: no window seen"
        assert _wait(lambda: readout.exists() and readout.read_text().strip(),
                     timeout=15), "the primary was never published"
        snap = {p.name: p.read_text() for p in (tmp_path / "out").iterdir()}
        assert snap.get("brandb.hostname", "").strip() == ONION_B
        mp = tmp_path / "map" / "onion-hosts.map"
        lines = [ln for ln in mp.read_text().splitlines() if ln and not ln.startswith("#")]
        assert lines == [f"{ONION_P}=default", f"{ONION_B}=brandb"]
    finally:
        rc, log = _stop(proc)
    assert rc == 0
    assert "not minted within" not in log
    assert "domain onion 'brandb' (tenant 'brandb') published" in log


def test_every_key_directory_is_private_to_tor(tmp_path):
    """tor refuses a HiddenServiceDir that is not mode 0700, and the stub does not —
    so the modes are measured on the tree while it is up: the primary's directory,
    the per-domain root and each domain's (R38 of the robustness review). Under a
    permissive umask on purpose, so a bare mkdir could not satisfy this."""
    env = _sandbox(tmp_path, "brandb=brandb acme-example=default")
    proc = subprocess.Popen(["sh", ENTRY], env=env, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, text=True,
                            preexec_fn=lambda: os.umask(0o022))
    try:
        assert _wait(lambda: (tmp_path / "out" / "hostname").exists())
        data = tmp_path / "data"
        for d in (data / "hugmesh-onion", data / "hugmesh-onion.d",
                  data / "hugmesh-onion.d" / "brandb",
                  data / "hugmesh-onion.d" / "acme-example"):
            assert d.is_dir(), d
            mode = stat.S_IMODE(d.stat().st_mode)
            assert mode == 0o700, f"{d} is mode {oct(mode)}, tor wants 0o700"
    finally:
        _stop(proc)


def test_a_bare_slug_is_its_own_tenant(tmp_path):
    proc, ok, snap, snap_map = _run_until_published(tmp_path, "solo")
    try:
        assert ok
        lines = [ln for ln in snap_map.splitlines() if not ln.startswith("#")]
        assert lines == [f"{ONION_P}=default", "z" * 56 + ".onion=solo"]
        assert "solo.hostname" in snap
    finally:
        _stop(proc)


def test_no_domains_keeps_the_torrc_to_one_stanza_and_maps_the_primary(tmp_path):
    proc, ok, snap, snap_map = _run_until_published(tmp_path, "")
    try:
        assert ok
        torrc = (tmp_path / "torrc").read_text()
        assert _hs_dirs(torrc) == [str(tmp_path / "data") + "/hugmesh-onion"]
        assert "hugmesh-onion.d" not in torrc and "#582" not in torrc
        assert sorted(snap) == ["hostname"]
        assert [ln for ln in snap_map.splitlines() if not ln.startswith("#")] == \
            [f"{ONION_P}=default"]
    finally:
        _stop(proc)


# What the script wrote as its torrc BEFORE per-domain onions existed, for the same
# inputs. A stack with no Tor domain must get exactly these bytes.
_TORRC_BEFORE_582 = """DataDirectory {data}
User tor
# We SERVE an onion — we are not a SOCKS proxy and not a relay.
SocksPort 0
HiddenServiceDir {data}/hugmesh-onion
HiddenServiceVersion 3
HiddenServicePort 80 up80.test:8080
HiddenServicePort 443 up443.test:8443
Log notice stdout
Log notice file {data}/notice.log
"""


def test_a_stack_with_no_tor_domain_gets_no_map_and_the_old_torrc(tmp_path):
    # The map directory is mounted only by the overlay (a TOR=1 stack WITH a Tor
    # domain). Without it this script must do what it always did: no map, no new
    # directory, the same torrc byte for byte, the one readout, no new log line.
    proc, ok, snap, snap_map = _run_until_published(tmp_path, None, map_dir=False)
    try:
        assert ok
        assert (tmp_path / "torrc").read_text() == \
            _TORRC_BEFORE_582.format(data=str(tmp_path / "data"))
        assert sorted(snap) == ["hostname"] and snap_map is None
        assert not (tmp_path / "map").exists()
        assert not (tmp_path / "data" / "hugmesh-onion.d").exists()
    finally:
        rc, log = _stop(proc)
    assert rc == 0
    assert "host map" not in log and "NOTE" not in log and "WARNING" not in log


def test_domains_without_the_map_directory_are_minted_and_say_so(tmp_path):
    # TOR_ONION_DOMAINS given by hand without the overlay: the onions are minted and
    # read out, no map is written, and the log says every onion is the default brand.
    proc, ok, snap, snap_map = _run_until_published(tmp_path, "brandb=brandb",
                                                    map_dir=False)
    try:
        assert ok and snap.get("brandb.hostname", "").strip() == ONION_B
        assert snap_map is None and not (tmp_path / "map").exists()
    finally:
        _rc, log = _stop(proc)
    assert "NOTE: Tor domains are listed but" in log
    assert "served as the default brand" in log


def test_only_a_well_formed_onion_name_reaches_the_map(tmp_path):
    # The map decides which brand a Host is served as, so nothing but a v3 onion
    # name is ever written into it. STUB_BAD makes the stub tor mint a malformed
    # name for one domain; a malformed PRIMARY writes no map at all (the gateway then
    # refuses every onion, which is the closed state).
    proc, ok, _snap, snap_map = _run_until_published(
        tmp_path, "brandb=brandb acme-example=default",
        extra_env={"STUB_BAD": "brandb"})
    try:
        assert ok
        assert [ln for ln in snap_map.splitlines() if not ln.startswith("#")] == \
            [f"{ONION_P}=default", f"{ONION_A}=default"]
    finally:
        _stop(proc)


@pytest.mark.parametrize("knob", ["STUB_SHORT", "STUB_LONG"])
def test_a_base32_name_of_the_wrong_length_never_reaches_the_map(tmp_path, knob):
    # A v3 onion name is exactly 56 base32 characters. The character test alone passes
    # a 55- or 57-character name, so the length test is pinned on its own, from both
    # sides (a "-ge 56" or "-le 56" would each let one of these through).
    proc, ok, _snap, snap_map = _run_until_published(
        tmp_path, "brandb=brandb acme-example=default", extra_env={knob: "brandb"})
    try:
        assert ok
        lines = [ln for ln in snap_map.splitlines() if not ln.startswith("#")]
        assert lines == [f"{ONION_P}=default", f"{ONION_A}=default"], lines
    finally:
        _stop(proc)


def test_the_per_domain_key_root_is_chowned_to_tor_after_it_exists(tmp_path):
    # The key directories are created AFTER the DataDirectory-wide chown, so on a live
    # stack the second, explicit chown is what lets tor (User tor) accept every
    # HiddenServiceDir. The stub chown cannot enforce ownership, so the recorded
    # requests are the evidence: -R tor:tor on the per-domain root, with the root
    # already in place when it was asked.
    proc, ok, _snap, _map = _run_until_published(tmp_path, "brandb=brandb")
    try:
        assert ok
        log = (tmp_path / "chown.log").read_text().splitlines()
    finally:
        _stop(proc)
    root = f"{tmp_path / 'data'}/hugmesh-onion.d"
    assert f"-R tor:tor {root} [exists]" in log, log


def test_a_stack_with_no_tor_domain_chowns_no_per_domain_root(tmp_path):
    proc, ok, _snap, _map = _run_until_published(tmp_path, None, map_dir=False)
    try:
        assert ok
        log = (tmp_path / "chown.log").read_text()
    finally:
        _stop(proc)
    assert "hugmesh-onion.d" not in log


def test_the_slug_and_tenant_limit_is_63_characters_exactly(tmp_path):
    # The node contract's shape is [a-z0-9][a-z0-9-]{0,62}: 63 characters pass, 64 do
    # not, for the slug AND for the tenant. Both sides are pinned, so a "-le 62" and a
    # "-le 64" in valid_key are each red.
    s63, s64 = "s" * 63, "t" * 64
    t63, t64 = "u" * 63, "v" * 64
    proc, ok, snap, snap_map = _run_until_published(
        tmp_path, f"{s63}={t63} {s64}=brandb brandb={t64}")
    try:
        assert ok
        torrc = (tmp_path / "torrc").read_text()
        data = str(tmp_path / "data")
        assert _hs_dirs(torrc) == [f"{data}/hugmesh-onion",
                                   f"{data}/hugmesh-onion.d/{s63}"], _hs_dirs(torrc)
        assert f"{s63}.hostname" in snap and f"{s64}.hostname" not in snap
        assert "brandb.hostname" not in snap
        lines = [ln for ln in snap_map.splitlines() if not ln.startswith("#")]
        assert lines == [f"{ONION_P}=default", f"{'z' * 56}.onion={t63}"], lines
    finally:
        _, out = _stop(proc)
    assert out.count("REFUSED TOR_ONION_DOMAINS entry") == 2, out


def test_a_malformed_primary_writes_no_map_at_all(tmp_path):
    proc, ok, _snap, snap_map = _run_until_published(
        tmp_path, "brandb=brandb", extra_env={"STUB_BAD": "hugmesh-onion"})
    try:
        assert ok and snap_map is None
    finally:
        _rc, log = _stop(proc)
    assert "the gateway host map could not be written" in log


def test_a_previous_runs_readouts_and_map_are_gone_before_tor_starts(tmp_path):
    env = _sandbox(tmp_path, "brandb=brandb")
    (tmp_path / "out" / "brandb.hostname").write_text(ONION_A + "\n")
    (tmp_path / "out" / "dropped.hostname").write_text(ONION_A + "\n")
    (tmp_path / "map" / "onion-hosts.map").write_text(f"{ONION_A}=brandb\n")
    proc = subprocess.Popen(["sh", ENTRY], env=env, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, text=True)
    try:
        assert _wait(lambda: (tmp_path / "out" / "hostname").exists())
        seen = (tmp_path / "seen").read_text()
        assert "brandb.hostname" not in seen and "dropped.hostname" not in seen
        assert "onion-hosts.map" not in seen
        assert not (tmp_path / "out" / "dropped.hostname").exists()
    finally:
        _stop(proc)


def test_the_map_is_only_ever_renamed_into_place():
    # The gateway re-reads the map every 5 s without locking, so a truncate-and-rewrite
    # could be read half-written and drop onions for one poll (hugmesh-gateway#39,
    # writer contract point 2). A test cannot catch a half-written read by running the
    # script, so the text is pinned: the ONE thing that creates the map file is a
    # rename of a temp file in the same directory.
    text = open(ENTRY).read()
    body = text.split("write_map() {", 1)[1].split("\n}\n", 1)[0]
    assert 'tmp="$MAP_DIR/.onion-hosts.map.$$"' in body
    assert '} > "$tmp" && chmod 644 "$tmp" && mv -f "$tmp" "$MAP_FILE"' in body
    code = "\n".join(ln for ln in text.splitlines() if not ln.lstrip().startswith("#"))
    assert code.count('"$MAP_FILE"') == 3          # the rename, and two removals
    assert '> "$MAP_FILE"' not in code and '>> "$MAP_FILE"' not in code
    assert len(re.findall(r'rm -f [^\n]*"\$MAP_FILE"', code)) == 2


def test_a_tor_crash_takes_the_domain_readouts_and_map_down(tmp_path):
    env = _sandbox(tmp_path, "brandb=brandb")
    env["STUB_DIE"] = "7"
    p = subprocess.run(["sh", ENTRY], env=env, capture_output=True, text=True,
                       timeout=60)
    assert p.returncode == 7
    assert os.listdir(tmp_path / "out") == []
    assert not (tmp_path / "map" / "onion-hosts.map").exists()


# ── 7. the compose overlay + Makefile ─────────────────────────────────────────────
def _entry_default(var):
    m = re.search(r'^%s="\$\{[A-Z_]+:-([^}]*)\}' % var, open(ENTRY).read(), re.M)
    return m.group(1) if m else ""


def test_the_base_compose_file_carries_nothing_of_this():
    # Every stack with no Tor domain runs compose.local.yaml alone, so nothing of the
    # per-domain wiring may live there: not the variable, not the map, not a volume.
    text = open(COMPOSE).read()
    for needle in ("TOR_ONION_DOMAINS", "APP_TENANCY_HOSTS_FILE", "tor-tenancy-map",
                   "tor-onion-domain-keys", "hugmesh-onion.d"):
        assert needle not in text, needle


def test_the_overlay_carries_the_domains_the_keys_and_the_map():
    base = yaml.safe_load(open(COMPOSE))
    over = yaml.safe_load(open(OVERLAY))
    assert over["name"] == base["name"]                       # the SAME project
    # it only ADDS to the two services it names; it declares no service of its own
    assert sorted(over["services"]) == ["hugmesh-fe-gateway", "hugmesh-tor"]
    assert set(over["services"]) <= set(base["services"])
    tor, fe = over["services"]["hugmesh-tor"], over["services"]["hugmesh-fe-gateway"]
    vols = over["volumes"]
    assert tor["environment"] == {"TOR_ONION_DOMAINS": "${TOR_ONION_DOMAINS:-}"}
    data_dir, map_dir = _entry_default("DATA_DIR"), _entry_default("MAP_DIR")
    assert data_dir == "/var/lib/tor" and map_dir == "/tenancy"
    mounts = {v.split(":")[1]: v.split(":")[0] for v in tor["volumes"]}
    # each domain key persists in its OWN named volume, beside the primary's
    base_mounts = {v.split(":")[1]: v.split(":")[0]
                   for v in base["services"]["hugmesh-tor"]["volumes"]}
    dk = mounts.get(data_dir + "/hugmesh-onion.d")
    assert dk and dk in vols and dk != base_mounts.get(data_dir + "/hugmesh-onion")
    mv = mounts.get(map_dir)
    assert mv and mv in vols
    # the gateway reads the file hugmesh-tor writes: the SAME volume, read-only, and
    # a LITERAL path (an exported variable must not be able to point it elsewhere)
    assert fe["volumes"] == [f"{mv}:{map_dir}:ro"]
    assert fe["environment"] == {"APP_TENANCY_HOSTS_FILE": map_dir + "/onion-hosts.map"}
    # an EMPTY refresh value stops the gateway context (#39) — no service of either
    # file sets it (compose's `${VAR:-}` idiom would be exactly that empty value)
    for model in (base, over):
        for name, svc in model["services"].items():
            env = (svc or {}).get("environment") or {}
            keys = env if isinstance(env, dict) else [str(e).split("=", 1)[0] for e in env]
            assert "APP_TENANCY_HOSTS_FILE_REFRESH_MS" not in keys, name
    # the Studio names the same file the Makefile loads
    from hugmesh_studio.core import local_stack_node as lsn
    assert os.path.join(GENERATOR_DIR, lsn._TOR_DOMAINS_COMPOSE_FILE) == OVERLAY
    assert _make_var("STACK_TOR_DOMAINS_COMPOSE") == lsn._TOR_DOMAINS_COMPOSE_FILE


_KNOBS = ("TOR", "BRAND_B", "TOR_ONION_DOMAINS", "ANUBIS", "TOR_ONION_UPSTREAM",
          "APP_TENANCY_HOSTS_FILE", "MAKEFLAGS", "MFLAGS")


def _make_var(name, *args):
    """The expansion of one Makefile variable (no recipe runs)."""
    env = {k: v for k, v in os.environ.items() if k not in _KNOBS}
    p = subprocess.run(["make", "-s", "--no-print-directory", "-C", GENERATOR_DIR,
                        *args, "-E", f"__pin: ; @echo \"$({name})\"", "__pin"],
                       env=env, capture_output=True, text=True, timeout=60)
    assert p.returncode == 0, p.stderr
    return p.stdout.rstrip("\n")


def _make_env(*args):
    return _make_var("STACK_ENV", *args)


def test_make_passes_the_domains_and_the_overlay_only_for_a_tor_domain():
    flag = " -f tests/stack/compose.tor-domains.yaml"
    # no Tor domain — TOR=1 alone included — adds NOTHING: not the variable, not the
    # overlay. The stack env is the one from before this existed.
    for args in ((), ("TOR=1",), ("BRAND_B=1",), ("TOR=1", "ANUBIS=1"),
                 ("TOR_ONION_DOMAINS=acme-example=default",)):
        env = _make_env(*args)
        assert "TOR_ONION_DOMAINS" not in env, args
        assert "APP_TENANCY_HOSTS_FILE" not in env, args
        assert _make_var("STACK_TOR_DOMAINS_FLAGS", *args) == "", args
    both = _make_env("TOR=1", "BRAND_B=1")
    # brand B's onion maps to the SAME tenant key its HTTPS door does
    m = re.search(r"APP_TENANCY_HOSTS='brandb\.localtest\.me=(\w+)'", both)
    assert m, both
    assert f"TOR_ONION_DOMAINS='brandb={m.group(1)}'" in both
    assert _make_var("STACK_TOR_DOMAINS_FLAGS", "TOR=1", "BRAND_B=1") == flag
    caller = _make_env("TOR=1", "TOR_ONION_DOMAINS=acme-example=default")
    assert "TOR_ONION_DOMAINS='acme-example=default'" in caller
    assert _make_var("STACK_TOR_DOMAINS_FLAGS", "TOR=1",
                     "TOR_ONION_DOMAINS=acme-example=default") == flag
    # the gateway's map path is the overlay's literal, never an env var make passes
    assert "APP_TENANCY_HOSTS_FILE" not in both and "APP_TENANCY_HOSTS_FILE" not in caller


def test_the_up_loads_the_overlay_and_the_teardowns_drop_its_volumes():
    mk = open(os.path.join(GENERATOR_DIR, "Makefile")).read()
    lines = mk.splitlines()
    up = [ln for ln in lines if ln.startswith("\t") and ln.rstrip().endswith(" up -d")]
    assert len(up) == 1
    # joined to the tor profile with no space, so an empty value adds no byte at all
    assert "$(STACK_TOR_PROFILE)$(STACK_TOR_DOMAINS_FLAGS) " in up[0]
    # `down -v` removes only the volumes of the files it loads: stack-down and
    # stack-clean load the overlay ALWAYS, so a per-domain key never outlives a
    # stack-down (the #581 rule the mesh's own onion already follows)
    for target in ("stack-down", "stack-clean"):
        block = mk.split(f"\n{target}:", 1)[1].split("\n\n", 1)[0]
        down = [ln for ln in block.splitlines() if " down -v" in ln and "COMPOSE_CMD" in ln]
        assert len(down) == 1, target
        assert " -f $(STACK_TOR_DOMAINS_COMPOSE) " in down[0], target
    # stack-halt keeps every volume, so it has nothing of the overlay's to drop
    halt = mk.split("\nstack-halt:", 1)[1].split("\n\n", 1)[0]
    assert "STACK_TOR_DOMAINS_COMPOSE" not in halt


# ── 8. the live check, graded offline ─────────────────────────────────────────────
# tests/stack/tor-domains-live-check.sh is the LIVE proof (a running TOR=1 stack with
# a Tor domain). It cannot run here, so what is pinned is its GRADING: against a stub
# `curl` that answers the way the gateway does, a correct stack passes and each way of
# getting it wrong is named. The stub models exactly the rule under test — a Host
# resolves to a tenant, a session is good only on its own tenant's door, and with the
# host map on an onion the map does not name is refused.
LIVE = os.path.join(GENERATOR_DIR, "tests", "stack", "tor-domains-live-check.sh")

_STUB_CURL = r'''#!/usr/bin/env python3
import json, os, sys
sc = json.load(open(os.environ["STUB_SCENARIO"]))
a = sys.argv[1:]
url = a[-1]; hdrs = {}; jar_in = jar_out = dump = body = None; socks = False; i = 0
while i < len(a) - 1:
    o = a[i]
    if o in ("-o", "-w", "--max-time", "-X"): i += 2; continue
    if o == "-D": dump = a[i + 1]; i += 2; continue
    if o == "-H":
        k, _, v = a[i + 1].partition(":"); hdrs[k.strip().lower()] = v.strip(); i += 2; continue
    if o == "-b": jar_in = a[i + 1]; i += 2; continue
    if o == "-c": jar_out = a[i + 1]; i += 2; continue
    if o == "-d": body = a[i + 1]; i += 2; continue
    if o == "--socks5-hostname": socks = True; i += 2; continue
    i += 1
rest = url.split("://", 1)[1]
urlhost, _, path = rest.partition("/"); path = "/" + path
urlhost = urlhost.split(":")[0]
host = hdrs.get("host", urlhost)
def out(code, denied=False):
    if dump:
        open(dump, "w").write("HTTP/1.1 %d\r\n%s\r\n" % (code, "X-Route-Denied: domain\r\n" if denied else ""))
    sys.stdout.write(str(code)); sys.exit(0)
if urlhost.endswith(".onion") and not socks:
    sys.stdout.write("000"); sys.exit(6)          # a .onion does not resolve without Tor
if host.endswith(".onion"):
    if host == sc["primary"]: tenant = "default"
    elif host in sc["domains"]: tenant = sc["domains"][host]
    else: tenant = None
    if not sc["map_on"]: tenant = "default"       # before #582: every onion is default
    elif host not in sc["map"]: tenant = None     # the map is what the gateway knows
else:
    tenant = sc["https"].get(host, "default")
if tenant is None: out(403, True)
cookie = hdrs.get("cookie", "")
if jar_in and os.path.exists(jar_in):
    for ln in open(jar_in):
        f = ln.rstrip("\n").split("\t")
        if len(f) >= 7: cookie = "%s=%s" % (f[5], f[6])
user = cookie.partition("bff_session=")[2].split(";")[0] if "bff_session=" in cookie else ""
if path == "/bff/login":
    user = json.loads(body)["username"]
    if sc["personas"].get(user) == tenant and tenant not in sc.get("login_broken", []):
        if jar_out:
            open(jar_out, "w").write("# Netscape HTTP Cookie File\n#HttpOnly_%s\tFALSE\t/\tTRUE\t0\tbff_session\t%s\n" % (urlhost, user))
        out(200)
    out(401)
if path == "/bff/me":
    if not user: out(401)
    out(200) if sc["personas"].get(user) == tenant else out(403, True)
out(200)
'''


def _live(tmp_path, args=(), password="pw", **over):
    sc = {"primary": ONION_P, "domains": {ONION_B: "brandb"},
          "map": [ONION_P, ONION_B], "map_on": True,
          "https": {"brandb.localtest.me": "brandb"},
          "personas": {"e2e-user": "default", "e2e-tenant2-user": "brandb"}}
    readouts = {"hostname": ONION_P, "brandb.hostname": ONION_B}
    readouts.update(over.pop("readouts", {}))
    map_text = over.pop("map_text", f"# written by hugmesh-tor\n{ONION_P}=default\n{ONION_B}=brandb\n")
    gwenv = over.pop("gwenv", "/tenancy/onion-hosts.map\n")
    sc.update(over)
    (tmp_path / "bin").mkdir()
    _exe(tmp_path / "bin" / "curl", _STUB_CURL)
    (tmp_path / "ro").mkdir()
    for fn, val in readouts.items():
        (tmp_path / "ro" / fn).write_text(val + "\n")
    (tmp_path / "map").write_text(map_text)
    (tmp_path / "gwenv").write_text(gwenv)
    import json
    (tmp_path / "sc.json").write_text(json.dumps(sc))
    env = {k: v for k, v in os.environ.items() if not k.startswith(("E2E_", "LIVE_"))}
    env.update(PATH=str(tmp_path / "bin") + os.pathsep + env.get("PATH", ""),
               STUB_SCENARIO=str(tmp_path / "sc.json"),
               LIVE_READOUT_DIR=str(tmp_path / "ro"),
               LIVE_MAP_CMD=f"cat {tmp_path / 'map'}",
               LIVE_GWENV_CMD=f"cat {tmp_path / 'gwenv'}",
               E2E_CREDENTIALS_FILE=str(tmp_path / "no-such-credentials"))
    if password:
        env["E2E_PASSWORD"] = password
    p = subprocess.run(["bash", LIVE, *args], env=env, capture_output=True, text=True,
                       timeout=120)
    return p.returncode, p.stdout


def _rows(out, verdict):
    return [ln.strip() for ln in out.splitlines() if ln.strip().startswith(verdict + " ")]


def test_the_live_check_passes_a_stack_that_does_what_582_says(tmp_path):
    rc, out = _live(tmp_path)
    assert rc == 0, out
    assert _rows(out, "FAIL") == [] and _rows(out, "BLOCKED") == []
    assert "== RESULT: 13 passed, 0 failed, 0 blocked ==" in out
    # each claim is its own row
    for words in ("the mesh's onion is registered first, as default",
                  "brandb: its onion is registered as brandb",
                  "an unregistered onion Host is refused (403 X-Route-Denied)",
                  "the default persona is REFUSED on its onion",
                  "e2e-tenant2-user signs in on its onion and /bff/me answers 200"):
        assert any(words in r for r in _rows(out, "PASS")), words


def test_the_live_check_names_every_row_of_the_pre_582_baseline(tmp_path):
    # hugmesh-gateway#38's live baseline (2026-09-24): no host map, so every onion —
    # brand B's and a stranger's alike — is served as the default brand.
    rc, out = _live(tmp_path, map_on=False, map_text="", gwenv="")
    assert rc == 1
    fails = "\n".join(_rows(out, "FAIL"))
    assert "APP_TENANCY_HOSTS_FILE is ''" in fails
    assert "the map's first entry is ''" in fails
    assert "an unregistered onion Host on a public path -> 200" in fails
    assert "the default persona on its onion -> 200, want 403 X-Route-Denied" in fails
    # brand B's persona can sign in on the brand's HTTPS door but not on "its" onion
    assert "signs in on brandb.localtest.me (200) but NOT on its onion" in fails


def test_the_live_check_catches_a_map_that_forgot_the_meshs_own_onion(tmp_path):
    # writer contract point 1: with the map set, an onion it does not name is refused
    # — the mesh's own door included
    rc, out = _live(tmp_path, map=[ONION_B], map_text=f"{ONION_B}=brandb\n")
    assert rc == 1
    fails = "\n".join(_rows(out, "FAIL"))
    assert f"not {ONION_P}=default" in fails
    assert "the mesh's onion /login -> 403" in fails
    assert "could not sign in on the mesh's onion" in fails


def test_the_live_check_tells_a_broken_brand_login_from_an_onion_defect(tmp_path):
    # the brand's own sign-in fails on its HTTPS door too: BLOCKED, not FAIL — and
    # still not a pass
    rc, out = _live(tmp_path, login_broken=["brandb"])
    assert rc == 1
    assert _rows(out, "FAIL") == []
    blocked = _rows(out, "BLOCKED")
    assert len(blocked) == 1 and "NOR on its HTTPS door brandb.localtest.me" in blocked[0]


def test_the_live_check_never_passes_without_the_password_or_with_a_shared_onion(tmp_path):
    rc, out = _live(tmp_path, password="")
    assert rc == 1 and any("P/B UNCHECKED" in r for r in _rows(out, "FAIL"))
    (tmp_path / "second").mkdir()
    rc, out = _live(tmp_path / "second", readouts={"brandb.hostname": ONION_P},
                    domains={}, map=[ONION_P])
    assert rc == 1 and any("is not its own" in r for r in _rows(out, "FAIL"))


def test_the_live_check_is_a_consumer_of_the_password_never_a_generator():
    # the e2e password contract: a consumer resolves from the environment or the
    # credentials file and fails without one; only the seeders may generate
    text = open(LIVE).read()
    code = "\n".join(ln for ln in text.splitlines() if not ln.lstrip().startswith("#"))
    assert "e2e-password.sh" not in code and "e2e_password_ensure" not in code
    assert "stack-up" not in code and " down" not in code and " up -d" not in code


# ── 9. the Gherkin lane: run.sh --via onion-domains, its make target, its scenario ──
# The end-to-end proof of the ruling for the web is a Gherkin scenario signed in as the
# persona the choice is about (tests/e2e/features/platform/tor-onion-domains.feature,
# `make stack-e2e-tor-domains`). It needs a live stack; what runs here is the LANE that
# carries it — tests/e2e/run.sh --via onion-domains against stub readouts, a stub docker
# that says hugmesh-tor is running and a stub npx that records what playwright was given
# — plus the scenario's own shape: the tag run.sh selects on, every step defined, no
# unproxied route to the mesh, and the persona spelled the way the seeder spells it.
RUNSH = os.path.join(GENERATOR_DIR, "tests", "e2e", "run.sh")
MAKEFILE = os.path.join(GENERATOR_DIR, "Makefile")
FEATURE = os.path.join(GENERATOR_DIR, "tests", "e2e", "features", "platform",
                       "tor-onion-domains.feature")
STEPS = os.path.join(GENERATOR_DIR, "tests", "e2e", "steps", "tor-onion-domains.steps.ts")
SEED = os.path.join(GENERATOR_DIR, "tests", "stack", "seed-e2e.sh")
PERSONAS = os.path.join(GENERATOR_DIR, "tests", "e2e-extra-personas.sh")
FLIP = os.path.join(GENERATOR_DIR, "tests", "stack", "tor_flip_wiring.py")
ONION_TAGS_DOMAINS = "@via:onion-domains and @env:docker"

_STUB_DOCKER = r'''#!/bin/sh
[ "$1" = image ] && exit 1
[ "${STUB_RUNNING:-}" = 1 ] || exit 0
hit=0; last=""; ps=0
for a in "$@"; do
  [ "$a" = "label=com.docker.compose.service=hugmesh-tor" ] && hit=1
  [ "$a" = ps ] && ps=1
  last="$a"
done
[ "$ps" = 1 ] && [ "$last" = "hugmesh-tor" ] && hit=1
[ "$hit" = 1 ] && echo 0123456789ab
exit 0
'''
_STUB_NPX = r'''#!/bin/sh
echo "ARGV $*" >> "$STUB_NPX_LOG"
case "$*" in
  *"playwright test"*)
    {
      echo "ENV SNAP_ONION_BASE_URL=${SNAP_ONION_BASE_URL-<unset>}"
      echo "ENV SNAP_ONION_DOMAIN_URLS=${SNAP_ONION_DOMAIN_URLS-<unset>}"
      echo "ENV SNAP_PROXY=${SNAP_PROXY-<unset>}"
      echo "ENV SNAP_BASE_URL=${SNAP_BASE_URL-<unset>}"
    } >> "$STUB_NPX_LOG"
    mkdir -p "$SNAP_REPORT_DIR"
    printf '%s' "$STUB_SUMMARY" > "$SNAP_REPORT_DIR/summary.json"
    ;;
esac
exit 0
'''
_SUMMARY_PASSED = '{"testTotals":{"passed":1,"failed":0,"skipped":0,"total":1},"tests":[]}'


def _lane(tmp_path, args, readouts=None, **env_over):
    """run.sh with stubs on PATH: (completed process, the printed plan as
    {key: [values]}, the stub npx log). ``readouts`` -> tests/stack/tor-onion/."""
    sb = tmp_path / "lane"
    for d in ("bin", "ro", "report"):
        (sb / d).mkdir(parents=True, exist_ok=True)
    _exe(sb / "bin" / "docker", _STUB_DOCKER)
    _exe(sb / "bin" / "node", "#!/bin/sh\ncat\n")
    _exe(sb / "bin" / "npx", _STUB_NPX)
    if readouts is None:
        readouts = {"hostname": ONION_P, "brandb.hostname": ONION_B}
    for fn, val in readouts.items():
        (sb / "ro" / fn).write_text(val + "\n")
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(("SNAP_", "E2E_", "STUB_", "TOR_"))}
    env.update(PATH=str(sb / "bin") + os.pathsep + env.get("PATH", ""),
               E2E_PASSWORD="x", SNAP_ONION_HOSTNAME_FILE=str(sb / "ro" / "hostname"),
               STUB_RUNNING="1", STUB_NPX_LOG=str(sb / "npx.log"),
               SNAP_REPORT_DIR=str(sb / "report"), SNAP_EVIDENCE_SUMMARY="0",
               STUB_SUMMARY=_SUMMARY_PASSED)
    env.update(env_over)
    p = subprocess.run(["bash", RUNSH, *args], env=env, capture_output=True, text=True,
                       timeout=120)
    plan: dict[str, list[str]] = {}
    for ln in p.stdout.splitlines():
        if "\t" in ln:
            k, v = ln.split("\t", 1)
            plan.setdefault(k, []).append(v)
    log = (sb / "npx.log").read_text() if (sb / "npx.log").exists() else ""
    return p, plan, log


def _first(plan, key):
    return (plan.get(key) or [""])[0]


def test_the_lane_resolves_every_domain_readout_and_only_those(tmp_path):
    p, plan, _ = _lane(tmp_path, ["--via", "onion-domains", "--print-command"], readouts={
        "hostname": ONION_P, "brandb.hostname": ONION_B, "acme-example.hostname": ONION_A,
        "Bad_Slug.hostname": ONION_A,               # not the node contract's shape
        "junk.hostname": "not-an-onion",            # not a v3 onion
        ("x" * 64) + ".hostname": ONION_A,          # a slug too long for the contract
        ("y" * 63) + ".hostname": ONION_A})         # the longest slug the contract takes
    assert p.returncode == 0, p.stderr[-400:]
    assert _first(plan, "ENV_ID") == "docker" and _first(plan, "VIA") == "onion-domains"
    assert _first(plan, "TAGS") == ONION_TAGS_DOMAINS
    assert _first(plan, "ONION_BASE_URL") == "https://" + ONION_P
    assert _first(plan, "PROXY") == "socks5://127.0.0.1:9050"
    assert _first(plan, "ONION_DOMAIN_URLS") == \
        f"acme-example=https://{ONION_A} brandb=https://{ONION_B} {'y' * 63}=https://{ONION_A}"
    assert ".onion" not in _first(plan, "BASE_URL")     # the probe's door stays local
    # a caller's --tags narrow the lane, never widen it
    pt, plan_t, _ = _lane(tmp_path, ["--via", "onion-domains", "--tags", "@smoke",
                                     "--print-command"])
    assert pt.returncode == 0 and _first(plan_t, "TAGS") == f"(@smoke) and {ONION_TAGS_DOMAINS}"


def test_the_mesh_onion_lane_is_untouched_by_the_domains(tmp_path):
    # `make stack-e2e-tor` collects @via:onion alone, so the domain scenario (a skip on a
    # stack with no Tor domain, and a skip fails that lane) is never in it.
    p, plan, _ = _lane(tmp_path, ["--via", "onion", "--print-command"])
    assert p.returncode == 0, p.stderr[-400:]
    assert _first(plan, "TAGS") == "@via:onion and @env:docker"
    assert _first(plan, "ONION_DOMAIN_URLS") == ""


PRINT_PLAN = os.path.join(GENERATOR_DIR, "tests", "e2e", "print-plan.mjs")


def test_the_json_plan_carries_the_per_domain_doors():
    """``--print-command`` prints the plan as JSON through tests/e2e/print-plan.mjs
    (the tests above stub ``node`` to read the tab-separated lines; this one runs the
    real serialiser). The per-domain doors run.sh resolves reach it as
    ``onionDomainUrls`` — ``{slug: url}`` in the lane's order, null when the lane has
    none — beside ``onionBaseUrl`` and ``proxy``; the correctness review of #582 found
    the JSON summary silent about them while the tab-separated plan said them."""
    node = shutil.which("node")
    if not node:
        pytest.skip("no node on PATH")

    def plan(lines):
        p = subprocess.run([node, PRINT_PLAN],
                           input="".join(f"{k}\t{v}\n" for k, v in lines),
                           capture_output=True, text=True, timeout=60)
        assert p.returncode == 0, p.stderr[-400:]
        return json.loads(p.stdout.strip().splitlines()[-1])

    base = [("ENV_ID", "docker"), ("VIA", "onion-domains"),
            ("ONION_BASE_URL", "https://" + ONION_P), ("PROXY", "socks5://127.0.0.1:9050"),
            ("ONION_NOTE", "")]
    got = plan(base + [("ONION_DOMAIN_URLS",
                        f"acme-example=https://{ONION_A} brandb=https://{ONION_B}")])
    assert got["onionDomainUrls"] == {"acme-example": "https://" + ONION_A,
                                      "brandb": "https://" + ONION_B}
    assert list(got["onionDomainUrls"]) == ["acme-example", "brandb"]
    assert got["onionBaseUrl"] == "https://" + ONION_P
    assert got["proxy"] == "socks5://127.0.0.1:9050" and got["via"] == "onion-domains"
    # the mesh-onion lane, and a plan that never printed the line: null, not {}
    assert plan(base + [("ONION_DOMAIN_URLS", "")])["onionDomainUrls"] is None
    assert plan(base)["onionDomainUrls"] is None


def test_an_executed_run_hands_playwright_the_domains_and_the_lanes_tags(tmp_path):
    p, _plan, log = _lane(tmp_path, ["--via", "onion-domains"])
    assert p.returncode == 0, p.stderr[-400:]
    envs = {ln[4:].split("=", 1)[0]: ln[4:].split("=", 1)[1]
            for ln in log.splitlines() if ln.startswith("ENV ")}
    assert envs.get("SNAP_ONION_DOMAIN_URLS") == f"brandb=https://{ONION_B}"
    assert envs.get("SNAP_ONION_BASE_URL") == "https://" + ONION_P
    assert envs.get("SNAP_PROXY") == "socks5://127.0.0.1:9050"
    assert "ARGV bddgen test --tags " + ONION_TAGS_DOMAINS in log


def test_a_run_with_no_domain_readout_is_a_hard_stop_naming_brand_b(tmp_path):
    p, _plan, log = _lane(tmp_path, ["--via", "onion-domains"], readouts={"hostname": ONION_P})
    assert p.returncode == 2
    assert "make stack-up TOR=1 BRAND_B=1" in p.stderr and "onion-domains" in p.stderr
    assert "playwright test" not in log                  # nothing ran
    # --print-command never demands one (it executes nothing)
    pp, plan, _ = _lane(tmp_path, ["--via", "onion-domains", "--print-command"],
                        readouts={"hostname": ONION_P})
    assert pp.returncode == 0 and _first(plan, "ONION_DOMAIN_URLS") == ""


@pytest.mark.parametrize("bad", [
    f"brandb=http://{ONION_B}",                 # the http door — the :443 rule
    f"Bad_Slug=https://{ONION_B}",              # a slug the node contract refuses
    f"brandb=https://{ONION_B}:8443",           # a port on an onion
    "brandb",                                   # no url at all
])
def test_a_callers_domain_list_is_held_to_the_shape(tmp_path, bad):
    p, _plan, _ = _lane(tmp_path, ["--via", "onion-domains", "--print-command"],
                        SNAP_ONION_DOMAIN_URLS=bad)
    assert p.returncode != 0 and bad in p.stderr


def test_the_domains_lane_is_docker_only(tmp_path):
    p, _plan, _ = _lane(tmp_path, ["--via", "onion-domains", "--env", "kind",
                                   "--print-command"])
    assert p.returncode != 0 and "--env kind has none" in p.stderr
    pu, _plan, _ = _lane(tmp_path, ["--via", "onion-brandb", "--print-command"])
    assert pu.returncode != 0 and "onion, onion-domains" in pu.stderr


def test_the_make_target_runs_the_lane_and_only_it():
    p = subprocess.run(["make", "-n", "-s", "stack-e2e-tor-domains"], cwd=GENERATOR_DIR,
                       capture_output=True, text=True, timeout=60)
    assert p.returncode == 0, p.stderr[-400:]
    lines = [ln for ln in p.stdout.splitlines() if "tests/e2e/run.sh" in ln]
    assert len(lines) == 1 and "--via onion-domains" in lines[0] \
        and "--env docker" in lines[0] and "--bdd" in lines[0]
    assert "https://localhost:" in p.stdout                # the probe's LOCAL door
    mk = open(MAKEFILE, encoding="utf-8").read()
    phony = mk.split(".PHONY:", 1)[1].split("\n\n", 1)[0]
    assert "stack-e2e-tor-domains" in phony
    # the mesh onion target still runs its own lane, not this one
    pt = subprocess.run(["make", "-n", "-s", "stack-e2e-tor"], cwd=GENERATOR_DIR,
                        capture_output=True, text=True, timeout=60)
    assert "--via onion " in pt.stdout + " " and "onion-domains" not in pt.stdout


def _feature_steps(text):
    kw = re.compile(r"^\s*(Given|When|Then|And|But)\s+(.+?)\s*$")
    return [m.group(2) for m in (kw.match(ln) for ln in text.splitlines()) if m]


def test_the_scenario_is_the_lanes_own_and_every_step_is_defined():
    feature = open(FEATURE, encoding="utf-8").read()
    tag_lines = [ln.strip() for ln in feature.splitlines() if ln.strip().startswith("@")]
    tags = {t for ln in tag_lines for t in ln.split()}
    # run.sh selects on exactly these; a scenario tagged @via:onion would be collected
    # by `make stack-e2e-tor` and skip there, which fails that lane
    assert {"@via:onion-domains", "@env:docker", "@issue:generator-582"} <= tags
    assert "@via:onion" not in tags
    steps = _feature_steps(feature)
    assert len(steps) >= 6
    defs = re.findall(r"\b(?:Given|When|Then)\(\s*'((?:[^'\\]|\\.)*)'",
                      open(STEPS, encoding="utf-8").read())
    defs = [d.replace("\\'", "'") for d in defs]
    missing = [s for s in steps if s not in defs]
    assert missing == [], missing


def test_the_steps_reach_the_mesh_only_through_the_proxied_context():
    code = re.sub(r"//[^\n]*", "", open(STEPS, encoding="utf-8").read())
    for token in ("apiContext(", "newContext(", "request.get(", "request.post("):
        assert token not in code, token
    fixture_re = re.compile(
        r"\b(?:Given|When|Then)\(\s*'(?:[^'\\]|\\.)*'\s*,\s*async\s*\(\s*\{([^}]*)\}")
    for m in fixture_re.finditer(code):
        names = {n.strip().split(":")[0].strip() for n in m.group(1).split(",")}
        assert not (names & {"page", "context", "request"}), m.group(0)[:80]
    assert "onionContext(" in code and "domainOnionDoors(" in code
    assert "make stack-e2e-tor-domains" in code            # the skip names the command
    # the brand wall is graded the way the live check grades it: 403 + X-Route-Denied
    assert "x-route-denied" in code and "toBe(403)" in code
    # the flip-wiring guard holds this lane's steps to the same rule as @via:onion's,
    # and counts the lane on its own (its one feature untagged = its target runs nothing)
    flip = open(FLIP, encoding="utf-8").read()
    assert '("@via:onion-domains", "make stack-e2e-tor-domains")' in flip
    assert "for tag, target in LANES:\n    if not lane_steps[tag]:" in flip


def test_the_brand_b_persona_is_the_seeders_spelling():
    code = open(STEPS, encoding="utf-8").read()
    persona = re.search(r"const DOMAIN_PERSONA = '([^']+)'", code).group(1)
    roles = re.search(r"const DOMAIN_PERSONA_ROLES = \[([^\]]*)\]", code).group(1)
    seed = open(SEED, encoding="utf-8").read()
    spec = re.search(r'SYSTEMS_ROLE_USERS="([^"]+)"', seed.split("LEG 1b", 1)[1]).group(1)
    var = re.fullmatch(r"\$\{(\w+)\}", spec)
    if var:                                                # leg 1b seeds a named persona list
        personas = open(PERSONAS, encoding="utf-8").read()
        spec = re.search(var.group(1) + r'="\\?\n?([^"]+)"', personas).group(1)
    rows = {row.split(":", 1)[0]: row for row in spec.split()}
    assert persona in rows, (persona, sorted(rows))
    handle, seeded_roles, _pw = rows[persona].split(":", 2)
    assert persona == handle
    assert sorted(r.strip(" '\"") for r in roles.split(",")) == \
        sorted(r.replace("ROLE_", "").lower() for r in seeded_roles.split(","))
    slug = re.search(r"const DOMAIN_SLUG = '([^']+)'", code).group(1)
    mk = open(MAKEFILE, encoding="utf-8").read()
    assert f"{slug}={slug}" in mk                          # BRAND_B=1 TOR=1 mints it
