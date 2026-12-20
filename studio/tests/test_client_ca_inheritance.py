"""#588 — where a Mesh desktop client (cloud mode) gets its certificate authorities.

The issue offered two fixes: stop skipping the Secrets store (VaultPage) in cloud mode,
or keep skipping it and say on the Domains step where a client inherits its CA. The
first round (2026-09-24) picked the second, because no builder could take a CA. On
2026-12-20 the operator picked the first ("Bake in the CA"): the x86 and rpi5 builders
now take ``--trust-ca FILE`` (scripts/_trust-ca-lib.sh) and bake each file into the
image's trust store, and a cloud build emits it for every certificate on the Secrets
store step's list. The step's Vault address half stays hidden in cloud, because
``bake_vault_conf`` still discards an address on a client role.

So this file pins, in order:

1. the facts the Domains-step note rests on, against the SCRIPTS (so
   ``CLIENT_CA_INHERITANCE_NOTE`` goes red the day one of them stops being true);
2. that a cloud build emits --trust-ca from exactly the builders that parse it, and
   that the platforms both faces name as baking are those builders;
3. that cloud mode visits the step, shows only its certificate list, keeps the Domains
   column hidden, and the Domains step SAYS where the trust comes from — on both
   faces, the same string;
4. that the hidden column does not erase a loaded config's ``domain_ca`` record, pruned
   to the domains still in the table so the stranded-entry rule holds.
"""
import os
import re

import pytest

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")

from hugmesh_studio.core.config import (                               # noqa: E402
    BUILDER_SCRIPTS, CLIENT_CA_INHERITANCE_NOTE, MODE_SKIPPED_PAGES, TRUST_CA_PLATFORMS,
    Domain, ImageConfig)
from hugmesh_studio.tui import journey                                  # noqa: E402

STUDIO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
GENERATOR_DIR = os.path.dirname(STUDIO_ROOT)
BUILDER_X86 = os.path.join(GENERATOR_DIR, "build-x86-host-stage4.sh")
PROVISION = os.path.join(GENERATOR_DIR, "specs", "etc", "keys-provision", "provision.sh")
GEN_KEYS = os.path.join(GENERATOR_DIR, "scripts", "gen-provision-keys.sh")


def _read(path):
    with open(path, encoding="utf-8", errors="replace") as fh:
        return fh.read()


def _function_body(src, name):
    m = re.search(r"^%s\(\) \{\n(.*?)^\}\n" % re.escape(name), src, re.S | re.M)
    assert m, f"{name}() not found — the builder moved it; re-derive this pin"
    return m.group(1)


# ── 1. the facts the note rests on, measured against the scripts ─────────────────────
def test_the_builder_discards_a_vault_address_on_a_client_role():
    """Why VaultPage hides its Vault address group in cloud: the builder throws the
    address away. Pinned by ORDER inside bake_vault_conf: the client arm returns before
    the vault.conf write."""
    body = _function_body(_read(BUILDER_X86), "bake_vault_conf")
    client = body.find("if ${ROLE_CLIENT}; then")
    ret = body.find("return 0", client)
    write = body.find('> "${SYSROOT}/etc/hugmesh/vault.conf"')
    assert -1 < client < ret < write, (
        "bake_vault_conf no longer returns on a client role before writing vault.conf "
        "— a client build may now honour --vault-addr, so the cloud Secrets store "
        "step's hidden address group (VaultPage._apply_mode, and the last sentence "
        "of config.CLIENT_CA_INHERITANCE_NOTE) must be re-made")
    assert "ignoring" in body[client:ret]


def test_keys_provision_imports_every_stick_certificate_into_the_trust_store():
    src = _read(PROVISION)
    for needle in ('cp -f "${BASE}/certs/"*.crt /usr/local/share/ca-certificates/',
                   'cp -f "${BASE}/certs/"*.pem /usr/local/share/ca-certificates/',
                   "update-ca-certificates"):
        assert needle in src, (
            f"keys-provision no longer does {needle!r} — the client trust path the "
            "cloud Domains step describes (CLIENT_CA_INHERITANCE_NOTE) has changed")


def _trust_ca(args):
    return [args[k + 1] for k in range(len(args) - 1) if args[k] == "--trust-ca"]


def test_a_cloud_build_bakes_every_listed_certificate_and_a_mesh_build_none():
    certs = ["/ca/root.pem", "/ca/second.crt"]
    for role, platform in (("laptop", "x86"), ("desktop", "x86"),
                           ("rpi5-desktop", "rpi5")):
        args = ImageConfig(mode="cloud", role=role, platform=platform,
                           cluster_domain="mesh.example",
                           domains=[Domain(name="mesh.example")],
                           base_ca_certs=certs,
                           domain_ca={"mesh.example": "/ca/root.pem"}).to_cli_args()
        assert _trust_ca(args) == certs, (role, platform, args)
    # mesh: the same list is the recorded per-domain palette — no node bakes it
    mesh = ImageConfig(mode="mesh", role="omnibus", platform="x86", tailscale=True,
                       base_ca_certs=certs).to_cli_args()
    assert "--trust-ca" not in mesh
    # a board whose builder takes no such flag emits none (it would be "Unknown option")
    opi = ImageConfig(mode="cloud", role="orangepi5", platform="orangepi5",
                      base_ca_certs=certs).to_cli_args()
    assert "--trust-ca" not in opi
    # the empty default keeps the argv byte-identical
    assert ImageConfig(mode="cloud", role="laptop").to_cli_args() == ImageConfig(
        mode="cloud", role="laptop", base_ca_certs=[]).to_cli_args()


def test_the_platforms_named_as_baking_are_the_builders_that_parse_the_flag():
    parses = {plat for plat, script in BUILDER_SCRIPTS.items()
              if re.search(r"^\s*--trust-ca\)", _read(os.path.join(GENERATOR_DIR, script)),
                           re.M)}
    assert parses == set(TRUST_CA_PLATFORMS)


def test_the_note_names_the_mechanism_it_describes():
    for needle in ("KEYS", "certs/", "*.crt", "*.pem", "trust store",
                   "--vault-addr", "Base CA certificates list", "baked",
                   "x86 and Raspberry Pi"):
        assert needle in CLIENT_CA_INHERITANCE_NOTE, needle


def test_the_note_is_right_that_gen_provision_keys_tells_the_operator_to_copy_the_ca():
    """The note says cluster-ca.crt is something gen-provision-keys.sh tells the operator
    to copy onto the stick from the pki node — not something it mints for a client.
    Pinned against the script: it prints that instruction (the "Add:" line and the
    pki -> certs/cluster-ca.crt copy line) and never writes certs/cluster-ca.crt itself
    on a client stick unless it was GIVEN the CA certificate (then it writes that).

    Whether keys-provision then IMPORTS that file for a client stick is the engine's
    side of the note (issue #588): the text pin above cannot see it, and the executing
    pins live with the engine fix (studio/tests/test_keys_provision_certs.py), which
    lands in the same change as this note, not here."""
    assert "gen-provision-keys.sh tells you to copy there" in CLIENT_CA_INHERITANCE_NOTE
    # ... and the sentence that makes the note honest: the operator PUTS the certificates
    # on the stick; the image carries none, so it is not "every certificate in" a stick
    # that arrives with some
    assert "every certificate you put in the KEYS stick's certs/ folder" in (
        CLIENT_CA_INHERITANCE_NOTE)
    src = _read(GEN_KEYS)
    assert re.search(r'^\s*echo .*Add: .*certs/cluster-ca\.crt', src, re.M), (
        "gen-provision-keys.sh no longer tells the operator to add certs/cluster-ca.crt "
        "— the note's clause about it is stale")
    assert re.search(r'^\s*echo .*pki:.*certs/cluster-ca\.crt\s+->\s+certs/cluster-ca\.crt',
                     src, re.M), "the pki -> certs/cluster-ca.crt copy instruction is gone"
    # It writes certs/cluster-ca.crt on a non-pki stick in exactly ONE place: from a
    # provided CA certificate (the Domain CA keys step passes --ca-cert), re-encoded by
    # openssl x509 so only the certificate lands. The note says both halves.
    writes = re.findall(r'^\s*(?:cp|openssl|cat) .*certs/cluster-ca\.crt.*$', src, re.M)
    assert len(writes) == 1 and writes[0].strip().startswith(
        'openssl x509 -in "${CA_CERT}" -out "${OUT_DIR}/certs/cluster-ca.crt"'), writes
    worker = src[src.index('if [ -n "${CA_CERT}" ]; then\n        # The cluster CA CERTIFICATE'):]
    assert worker.index("openssl x509") < worker.index("else"), (
        "the worker-stick write is no longer inside the CA_CERT branch")
    assert "writes there when it is given the CA certificate" in CLIENT_CA_INHERITANCE_NOTE


# ── 3. the decision, on both faces ───────────────────────────────────────────────────
def test_cloud_mode_visits_the_secrets_store_step():
    assert "vault" not in MODE_SKIPPED_PAGES["cloud"]
    assert "vault" not in MODE_SKIPPED_PAGES["mesh"]
    assert "vault" in MODE_SKIPPED_PAGES["standalone"]


def test_the_tui_secrets_store_step_in_cloud_is_the_certificate_list_only():
    j = journey.Journey(".")
    j.cfg.mode = "cloud"
    j.cfg.role, j.cfg.platform = "laptop", "x86"
    j.goto("vault")
    text = "\n".join(j.lines())
    assert "BAKED INTO THE IMAGE" in text and "--trust-ca" in text
    assert "a URL|-" not in text                       # no address command offered
    j.feed("a https://vault.example:8200")
    assert j.cfg.vault_addr == "" and "takes no Vault address" in j.status
    j.cfg.platform, j.cfg.role = "orangepi5", "orangepi5"
    assert "cannot bake a CA certificate" in "\n".join(j.lines())


def _tui_domains(mode):
    j = journey.Journey(".")
    j.cfg.mode = mode
    j.cfg.domains = [Domain(name="chat.example.org")]
    j.goto("domains")
    return j


def test_the_tui_domains_step_says_where_a_client_inherits_its_ca():
    cloud = _tui_domains("cloud").lines()
    mesh = _tui_domains("mesh").lines()
    assert CLIENT_CA_INHERITANCE_NOTE in cloud
    assert CLIENT_CA_INHERITANCE_NOTE not in mesh


# ── the GUI face ─────────────────────────────────────────────────────────────────────
# GUI half: the studio-tests job installs NO Qt binding on purpose, so these imports fail there.
# They must not skip the whole module (a module-level pytest.importorskip skipped the Qt-free tests
# above it too, hugmesh-generator#537): only the tests below that need Qt are marked.
from hugmesh_studio.core.platform_info import HostInfo       # Qt-free: stays outside the guard
try:
    import importlib
    gui = importlib.import_module("hugmesh_studio.gui.qt")
    from hugmesh_studio.gui import wizard as wizard_mod
    from hugmesh_studio.gui.pages.domains import _COL_CA
    from hugmesh_studio.gui.qt import QtWidgets

    from _helpers import advance_to, check_worklist_rows, enable_additional_domains, pick_mode
    _HAVE_QT = True
except ImportError:
    gui = wizard_mod = _COL_CA = QtWidgets = advance_to = check_worklist_rows = enable_additional_domains = pick_mode = None
    _HAVE_QT = False
needs_qt = pytest.mark.skipif(not _HAVE_QT, reason="no Qt binding (PySide6/PyQt6) installed")

HOST = HostInfo(os="linux", is_gentoo=True, has_docker=False, has_bash=True,
                has_kvm=False, is_root=False, builder_image="hugmesh-builder")


@pytest.fixture(autouse=True)
def _pinned_host(monkeypatch, tmp_path):
    if wizard_mod is None:               # no Qt binding: only the Qt-free tests run, they need no pin
        return
    monkeypatch.setattr(wizard_mod, "detect",
                        lambda builder_image="hugmesh-builder": HOST)
    monkeypatch.setenv("HUGMESH_STUDIO_STATE_DIR", str(tmp_path / "state"))


@pytest.fixture(scope="session")
def qapp():
    return (QtWidgets.QApplication.instance()
            or QtWidgets.QApplication(["hugmesh-studio-client-ca-tests"]))


@pytest.fixture
def wiz(qapp):
    w = wizard_mod.StudioWizard(GENERATOR_DIR)
    w.show()
    yield w
    w.close()
    w.deleteLater()


@needs_qt
def test_the_cloud_domains_step_shows_the_note_and_keeps_the_column_hidden(wiz):
    pick_mode(wiz, "cloud")
    dom = advance_to(wiz, wizard_mod.DomainsPage)
    assert dom.table.isColumnHidden(_COL_CA)
    assert not dom.client_ca_note.isHidden()
    assert dom.client_ca_note.text() == CLIENT_CA_INHERITANCE_NOTE
    walked = _walk_to_build(wiz)
    assert isinstance(walked[-1], wizard_mod.BuildPage), (
        f"the walk stalled at {type(walked[-1]).__name__} — the visit below is vacuous")
    vault = [p for p in walked if isinstance(p, wizard_mod.VaultPage)]
    assert vault, "a cloud walk no longer visits the Secrets store step"
    assert vault[0].box.isHidden() and vault[0].limits.isHidden()
    assert not vault[0].ca_box.isHidden()


@needs_qt
def test_the_mesh_domains_step_does_not(wiz):
    pick_mode(wiz, "mesh")
    wl = advance_to(wiz, wizard_mod.WorklistPage)
    check_worklist_rows(wl, "omnibus.x86")
    enable_additional_domains(wiz)
    dom = advance_to(wiz, wizard_mod.DomainsPage)
    assert dom.client_ca_note.isHidden()
    assert not dom.table.isColumnHidden(_COL_CA)


def _walk_to_build(wiz):
    seen = []
    for _ in range(40):
        page = wiz.currentPage()
        seen.append(page)
        if isinstance(page, wizard_mod.BuildPage):
            break
        wiz.next()
    return seen


@needs_qt
def test_a_cloud_walk_keeps_a_loaded_domain_ca_record_pruned_to_live_domains(wiz):
    """The hidden column used to be rebuilt from pickers that only offer
    cfg.base_ca_certs — which the skipped Secrets store never fills in cloud — so a
    loaded config's record was erased on the first Next. Now it is kept for the
    domains still in the table and dropped for the ones that are not; and the
    config a build records (to_dict -> from_dict) still carries it."""
    pick_mode(wiz, "cloud")
    wiz.cfg.domains = [Domain(name="mesh.example")]
    wiz.cfg.domain_ca = {"mesh.example": "/ca/root.pem", "gone.example": "/ca/root.pem"}
    wiz.cfg.base_ca_certs = []
    advance_to(wiz, wizard_mod.DomainsPage)
    advance_to(wiz, wizard_mod.UsersPage)
    assert [d.name for d in wiz.cfg.domains] == ["mesh.example"]
    assert wiz.cfg.domain_ca == {"mesh.example": "/ca/root.pem"}
    assert ImageConfig.from_dict(wiz.cfg.to_dict()).domain_ca == {
        "mesh.example": "/ca/root.pem"}
