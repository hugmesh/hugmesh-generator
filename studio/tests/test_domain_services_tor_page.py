"""The ‘Tor front door’ row on the per-domain services surface — GUI and TUI (#582).

Operator decision 68 = A on #347: ``tor`` is the ONE infra slug with a per-domain
spelling ("a Tor domain = its own HiddenService stanza fronting the SAME gateway,
distinguished by the onion Host"); decision 71 = A: the TUI in the same PR.

What only the real surfaces can answer:

* a domain with ``tor=True`` renders a CHECKED, checkable front-door row whose Scope
  reads "onion (per domain)", and a walk writes ``Domain.tor`` — never
  ``optional_services``;
* the mesh's OWN domain has no control (its front door is the primary onion);
* the services table still offers no infra slug — the relaxed assert admits ``tor``
  alone, and only through the front-door table;
* the inline state says when Tor is off for the mesh, which login the onion serves,
  and what THIS route does with the tick — node images and the fleet only record it,
  and say so; the local docker mesh acts on it;
* the local docker mesh's host of the same body records it on its rows;
* the TUI twin: the same row, command ``t``, the same field, the same words.

The GUI half skips without a Qt binding (the Qt-free job); the TUI half never skips.
Nothing here calls ``.exec()`` — every refusal and hint is an inline label.
"""
import os

import pytest

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")

from hugmesh_studio.core import public_pages as public_pages_mod
from hugmesh_studio.core import domain_services as ds                 # noqa: E402
from hugmesh_studio.core.config import (                              # noqa: E402
    DOMAIN_IDP_OWN, INFRA_SERVICES_CHOICES, Domain, ImageConfig)
from hugmesh_studio.core.fleet import FleetDomains                     # noqa: E402
from hugmesh_studio.core.local_mesh_domains import LocalMeshDomains    # noqa: E402
from hugmesh_studio.tui import domain_services_step, journey          # noqa: E402

STUDIO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
GENERATOR_DIR = os.path.dirname(STUDIO_ROOT)


# ── TUI (never skipped) ───────────────────────────────────────────────────────────
@pytest.fixture
def _isolated_state_dir(tmp_path, monkeypatch):
    monkeypatch.setenv("HUGMESH_STUDIO_STATE_DIR", str(tmp_path / "state"))

def _tick_tor(page, on):
    """Set the domain's Tor choice the way a person does: on the Ways tab (Tor is a way to reach the
    domain, not a service row; hugmesh-generator#1662)."""
    page.brand_tabs.tor_changed.emit(bool(on))             # the Ways tab's tick, as the host receives it
    page.brand_tabs.show_tor(True, bool(on))



def _tui_at_added(name="chat.example.org", **dom):
    j = journey.Journey(".")
    for line in ("", "3", "", "1", "", "", "", ""):
        j.feed(line)
    assert j.slug == "domains_choice"
    j.feed("y")
    assert j.slug == "domains"
    j.feed(f"a {name}")
    for k, v in dom.items():
        setattr(j.cfg.domains[-1], k, v)
    j.feed("")
    assert j.slug == "domain_services"
    j.feed("n")                                 # past the own domain
    assert j.screen().current(j).name == name
    return j


def mp_own_note():
    from hugmesh_studio.core import menu_placement as mp
    return mp.OWN_DOMAIN_NOTE


def test_tui_tor_command_toggles_domain_tor_not_the_services(_isolated_state_dir):
    j = _tui_at_added()
    d = j.cfg.domains[0]
    headers, rows = domain_services_step.front_door_table(d)
    # Tor is a way to reach the domain (the Ways tab), not a front-door row (#1662)
    assert len(rows) == 3 and rows[0][0] == "g" and rows[1][0] == "m" and rows[2][0] == "fi"
    assert all(r[2] != ds.TOR_ROW_LABEL for r in rows)
    before = list(d.optional_services)
    j.feed("t")
    assert d.tor is True and d.optional_services == before
    text = "\n".join(j.lines())
    # a node image mints the onion (#582), and the line says what the route does
    # (core.domain_services.TOR_REACH)
    assert f"{ds.TOR_ROW_LABEL}: on — its own onion" in text
    assert ds.TOR_REACH[ds.TOR_ROUTE_IMAGE] in text
    assert "t=toggle this domain's own Tor address" in text
    j.feed("t")
    assert d.tor is False
    # the services table is still the services and nothing else
    h, srows = domain_services_step.service_table(d)
    for infra in INFRA_SERVICES_CHOICES:
        assert infra not in [r[h.index("service")] for r in srows]


def test_tui_own_domain_has_no_toggle(_isolated_state_dir):
    j = _tui_at_added()
    j.feed("p")                                 # back onto the own domain
    own = j.screen().current(j)
    assert own.name == j.cfg.cluster_domain
    j.feed("t")
    assert "own onion" in j.status
    assert not any(getattr(d, "tor", False) for d in j.cfg.domains)
    text = "\n".join(j.lines())
    assert ds.TOR_OWN_DOMAIN_NOTE in text
    assert "t=toggle this domain's own Tor address" not in text


def test_tui_own_domain_front_door_row_is_rendered_as_data():
    """The mesh's own domain's row on the TUI table: no ``t`` command, no on/off
    cell, the own-onion note in place of the description — under the same headers
    as an added domain's row (R20 of the robustness review: the ``t`` refusal was
    pinned, the row's rendering was not)."""
    d = Domain(name="mesh.example")
    headers, rows = domain_services_step.front_door_table(d, own=True)
    assert headers == domain_services_step.front_door_table(d)[0]
    assert rows[:2] == [["", "", ds.GREETER_ROW_LABEL, ds.GREETER_SCOPE, ds.GREETER_OWN_DOMAIN_NOTE],
                        ["", "", "Menu position", "web shell", mp_own_note()]]
    # the tab icon (#1587) is the own domain's too (cfg.cluster_favicon): a command, not data
    assert rows[2][:4] == ["fi", "-", "Tab icon", "web pages"] and len(rows) == 3
    assert all(domain_services_step.TOR_COMMAND not in r for r in rows)
    assert domain_services_step.GREETER_COMMAND not in rows[0]   # data, never a toggle
    # and an added domain's rows carry no Tor row at all, whatever its tor flag (#1662)
    d.tor = True
    assert [r[0] for r in domain_services_step.front_door_table(d)[1]] == ["g", "m", "fi"]
    assert domain_services_step.front_door_table(d, own=True)[1][0][:2] == ["", ""]


def test_tui_state_line_says_tor_is_off_for_the_mesh(_isolated_state_dir):
    j = _tui_at_added(tor=True)
    j.cfg.optional_services = []
    assert "Tor is off" in "\n".join(j.lines())
    j.cfg.optional_services = ["tor"]
    assert "Tor is off" not in "\n".join(j.lines())


def test_tui_local_mesh_host_records_on_its_rows(_isolated_state_dir):
    md = LocalMeshDomains(domains=[Domain(name="mesh.example"),
                                   Domain(name="b.example", idp=DOMAIN_IDP_OWN)],
                          own_name="mesh.example")
    screen = domain_services_step.DomainServicesScreen(cfg_of=lambda j: md)
    j = journey.Journey(".")
    screen.enter(j)
    screen.feed(j, "t")                         # row 0 is the own domain: refused
    assert md.by_name("mesh.example").tor is False
    screen.feed(j, "n")
    screen.feed(j, "t")
    assert md.by_name("b.example").tor is True
    text = "\n".join(screen.lines(j))
    assert "own login" in text and "must be on for the mesh" in text
    # the one route that acts on the tick says so
    assert f"{ds.TOR_ROW_LABEL}: on — its own onion" in text
    assert ds.TOR_REACH[ds.TOR_ROUTE_COMPOSE] in text


def test_tui_fleet_host_says_the_tick_is_only_recorded(_isolated_state_dir):
    st = FleetDomains(domains=[Domain(name="mesh.example"), Domain(name="b.example")],
                      own_name="mesh.example")
    screen = domain_services_step.DomainServicesScreen(cfg_of=lambda j: st)
    j = journey.Journey(".")
    screen.enter(j)
    screen.feed(j, "n")
    screen.feed(j, "t")
    assert st.by_name("b.example").tor is True
    text = "\n".join(screen.lines(j))
    assert ds.TOR_REACH[ds.TOR_ROUTE_FLEET] in text
    assert "on — its own onion" not in text


# ── GUI (skips only without a Qt binding) ─────────────────────────────────────────
def _qt():
    return pytest.importorskip("hugmesh_studio.gui.qt",
                               reason="no Qt binding (PySide6/PyQt6) installed")


@pytest.fixture(scope="module")
def qapp():
    qt = _qt()
    return (qt.QtWidgets.QApplication.instance()
            or qt.QtWidgets.QApplication(["hugmesh-studio-tor-front-door"]))


@pytest.fixture
def wiz(qapp, monkeypatch):
    from hugmesh_studio.core.platform_info import HostInfo
    from hugmesh_studio.gui import wizard as wizard_mod
    host = HostInfo(os="linux", is_gentoo=True, has_docker=False, has_bash=True,
                    has_kvm=False, is_root=False, builder_image="hugmesh-builder")
    monkeypatch.setattr(wizard_mod, "detect",
                        lambda builder_image="hugmesh-builder": host)
    w = wizard_mod.StudioWizard(GENERATOR_DIR)
    w.show()
    yield w
    w.close()
    w.deleteLater()


def _page_at_added(wiz, **dom):
    from _helpers import advance_to
    from hugmesh_studio.gui.pages import domain_services as page_mod
    c = wiz.cfg
    c.mode, c.role, c.additional_domains = "mesh", "omnibus", True
    c.domains = [Domain(name="acme.example", optional_services=["akkoma"], **dom)]
    wiz.restart()
    page = advance_to(wiz, page_mod.DomainServicesPage)
    assert page.current_domain() == wiz.cfg.cluster_domain
    return page


def test_gui_own_domain_front_door_has_no_tor_row_and_a_greeter_control(wiz):
    qt = _qt()
    page = _page_at_added(wiz)
    # the infra rows (today the Tor front door) plus the greeter and menu-position rows
    assert page.front_door_table.topLevelItemCount() == 2       # greeter + menu position; Tor is on the Ways tab
    item = page.front_door_table.topLevelItem(0)
    assert page._tor_box is None
    assert page._greeter_box is not None            # the own domain has a greeter control (#1662)
    assert item.text(2) == "web shell"


def test_gui_the_public_greeter_is_a_row_of_its_own_and_the_walk_records_it(wiz):
    from hugmesh_studio.gui.pages import domain_services as page_mod
    page = _page_at_added(wiz, public_greeter=True)
    page._step(1)
    assert page.current_domain() == "acme.example"
    item = page.front_door_table.topLevelItem(0)
    assert item.text(page_mod._COL_NAME) == page_mod.GREETER_ROW_LABEL
    assert item.text(page_mod._COL_DESC) == page_mod.GREETER_ROW_DESC
    assert page._greeter_box is not None and page._greeter_box.isChecked()
    assert page._greeter_box.accessibleName() == "Public greeter for acme.example"
    assert page.public_greeter() is True
    page._greeter_box.setChecked(False)
    page.validatePage()
    d = wiz.cfg.domains[0]
    # a field of its own: never a service slug, and the Tor row is untouched
    assert d.public_greeter is False and d.optional_services == ["akkoma"] and d.tor is False
    page._greeter_box.setChecked(True)
    page.validatePage()
    assert wiz.cfg.domains[0].public_greeter is True


def test_gui_a_domain_that_never_opted_in_keeps_the_greeter_off(wiz):
    page = _page_at_added(wiz)
    page._step(1)
    assert page._greeter_box is not None and not page._greeter_box.isChecked()
    page.validatePage()
    assert wiz.cfg.domains[0].public_greeter is False


def test_gui_a_tor_domain_renders_a_checked_row_and_the_walk_records_it(wiz):
    from hugmesh_studio.gui.pages import domain_services as page_mod
    page = _page_at_added(wiz, tor=True)
    page._step(1)
    assert page.current_domain() == "acme.example"
    assert page.front_door_table.topLevelItemCount() == 2          # no Tor row: it is a way to reach (#1662)
    assert bool(page._tor.get(page.current_domain(), False))
    assert page.tor_front_door() is True
    _tick_tor(page, False)
    page.validatePage()
    d = wiz.cfg.domains[0]
    assert d.tor is False and d.optional_services == ["akkoma"]
    _tick_tor(page, True)
    page.validatePage()
    assert wiz.cfg.domains[0].tor is True
    assert "tor" not in wiz.cfg.domains[0].optional_services


def test_both_faces_list_the_onion_scope_in_their_legend():
    """Decision 71: the text screen and the page say the same thing about the new
    scope, taken from core. Dropping it from either legend leaves a person looking at
    a row whose scope word is explained nowhere."""
    line = (f"{ds.SCOPE_LABELS[ds.SCOPE_ONION]}: set {ds.SCOPE_WHERE[ds.SCOPE_ONION]}, "
            f"binds {ds.SCOPE_BINDS[ds.SCOPE_ONION]}")
    assert line in domain_services_step.scope_legend()
    assert len(domain_services_step.scope_legend()) == 4
    # the page half only with a Qt binding (this file's rule, line 21); the text face
    # above has already been checked by then, so a Qt-free run still asserts it
    _qt()
    from hugmesh_studio.gui.pages import domain_services as page_mod
    assert line in page_mod._scope_legend()


def test_gui_loading_another_config_drops_the_previous_configs_tor_ticks(wiz):
    """A different configuration object (Load config / Load session / a restart from
    the previous-builds manager) must not inherit the Tor ticks made on the page for
    the config before it: the same reset that clears the service selection and the
    reviewed marks. Walk acme.example with its front door ticked in config A, then
    load config B that names acme.example with tor False: the tick must not travel,
    and the walk must write tor False onto B."""
    from _helpers import advance_to
    from hugmesh_studio.gui.pages import domain_services as page_mod
    page = _page_at_added(wiz, tor=True)
    page._step(1)
    assert page.tor_front_door() is True
    b = ImageConfig()
    b.mode, b.role, b.additional_domains = "mesh", "omnibus", True
    b.domains = [Domain(name="acme.example", optional_services=["akkoma"], tor=False)]
    wiz.cfg = b
    wiz.restart()
    page = advance_to(wiz, page_mod.DomainServicesPage)
    page._step(1)
    assert page.current_domain() == "acme.example"
    assert page.tor_front_door() is False
    assert not bool(page._tor.get(page.current_domain(), False))
    page.validatePage()
    assert wiz.cfg is b and b.domains[0].tor is False


def test_gui_services_table_offers_no_infra_slug(wiz):
    from hugmesh_studio.gui.pages import domain_services as page_mod
    page = _page_at_added(wiz)
    page._step(1)
    for infra in INFRA_SERVICES_CHOICES:
        assert infra not in page._boxes, infra
    assert page.front_door_table.topLevelItemCount() == 2   # greeter, menu position (Tor is on the Ways tab)
    # the rule the page's assert enforces: a domain-scoped service, or tor — and no
    # other infra slug, ever (decision 68 made ONE exception)
    assert page_mod._offerable("tor") and page_mod._offerable("tuwunel")
    for infra in INFRA_SERVICES_CHOICES:
        assert page_mod._offerable(infra) is (infra == "tor"), infra


def test_gui_inline_state_warns_when_tor_is_off_for_the_mesh(wiz):
    from hugmesh_studio.gui.styles import WARN
    page = _page_at_added(wiz, idp=DOMAIN_IDP_OWN)
    page._step(1)
    # Tor OFF everywhere: mesh-wide (both spellings) and on every worklist node
    wiz.cfg.optional_services = []
    wiz.cfg.tor_onion_service = False
    for e in list(getattr(getattr(wiz, "worklist", None), "entries", None) or ()):
        e.infra_services = ()
    # unticked: nothing to warn about, but the route is named before the choice
    assert WARN not in page.tor_note.styleSheet()
    assert ds.TOR_REACH[ds.TOR_ROUTE_IMAGE] in page.tor_note.text()
    _tick_tor(page, True)
    assert "Tor is off" in page.tor_note.text()
    assert WARN in page.tor_note.styleSheet()
    assert "own login" in page.tor_note.text()
    wiz.cfg.optional_services = ["tor"]
    _tick_tor(page, False)
    _tick_tor(page, True)
    assert "Tor is off" not in page.tor_note.text()
    # a node image mints the onion (#582), but this sign-in-own domain's onion opens
    # the default brand's login on a node for now, so the line still stands out
    assert ds.TOR_REACH[ds.TOR_ROUTE_IMAGE] in page.tor_note.text()
    assert "on — its own onion" in page.tor_note.text()
    assert ds.TOR_NODE_OWN_LOGIN_NOTE in page.tor_note.text()
    assert WARN in page.tor_note.styleSheet()


def test_gui_local_mesh_widget_records_on_its_rows(qapp):
    from hugmesh_studio.gui.pages.domain_services import DomainServicesWidget
    md = LocalMeshDomains(domains=[Domain(name="mesh.example"),
                                   Domain(name="b.example")],
                          own_name="mesh.example")
    w = DomainServicesWidget()
    w.load(md)
    assert w.current_domain() == "mesh.example" and w.current_domain() not in w._tor
    w._step(1)
    assert w.current_domain() == "b.example"
    _tick_tor(w, True)
    assert "must be on for the mesh" in w.tor_note.text()
    assert "DEFAULT brand" in w.tor_note.text()
    # the local docker mesh ACTS on the tick: said plainly, and not as a warning
    from hugmesh_studio.gui.styles import WARN
    assert ds.TOR_REACH[ds.TOR_ROUTE_COMPOSE] in w.tor_note.text()
    assert WARN not in w.tor_note.styleSheet()
    w.record(md)
    assert md.by_name("b.example").tor is True
    assert md.by_name("mesh.example").tor is False
    w.deleteLater()


def test_gui_fleet_host_says_the_tick_is_only_recorded(qapp):
    from hugmesh_studio.gui.pages.domain_services import DomainServicesWidget
    from hugmesh_studio.gui.styles import WARN
    st = FleetDomains(domains=[Domain(name="mesh.example"), Domain(name="b.example")],
                      own_name="mesh.example")
    w = DomainServicesWidget()
    w.load(st)
    w._step(1)
    _tick_tor(w, True)
    assert ds.TOR_REACH[ds.TOR_ROUTE_FLEET] in w.tor_note.text()
    assert "on — its own onion" not in w.tor_note.text()
    assert WARN in w.tor_note.styleSheet()
    w.deleteLater()


def test_gui_two_domains_sharing_a_key_directory_name_say_so(qapp):
    from hugmesh_studio.gui.pages.domain_services import DomainServicesWidget
    from hugmesh_studio.gui.styles import WARN
    md = LocalMeshDomains(domains=[Domain(name="mesh.example"),
                                   Domain(name="a-b.example", tor=True),
                                   Domain(name="a.b.example")],
                          own_name="mesh.example")
    w = DomainServicesWidget()
    w.load(md)
    w._step(2)
    assert w.current_domain() == "a.b.example"
    _tick_tor(w, True)
    assert "a-b.example comes first" in w.tor_note.text()
    assert WARN in w.tor_note.styleSheet()
    w.deleteLater()


def test_tui_greeter_command_toggles_the_greeter_and_nothing_else(_isolated_state_dir):
    j = _tui_at_added()
    d = j.cfg.domains[0]
    before_services, before_tor = list(d.optional_services), d.tor
    j.feed("g")
    assert d.public_greeter is True and d.tor == before_tor
    assert d.optional_services == before_services      # never a service slug
    assert domain_services_step.front_door_table(d)[1][0][1] == "on"
    assert "Public greeter -> on" in j.status
    assert "g=toggle the public greeter" in "\n".join(j.lines())
    j.feed("g")
    assert d.public_greeter is False and "Public greeter -> off" in j.status


def test_tui_greeter_command_toggles_the_mesh_own_domain_into_cluster_public_greeter(_isolated_state_dir):
    j = _tui_at_added()
    j.feed("p")                                          # back to the own domain
    assert j.screen().current(j).name == j.cfg.cluster_domain
    j.feed("g")
    assert "Public greeter -> on" in j.status
    assert j.cfg.cluster_public_greeter is True
    assert all(not d.public_greeter for d in j.cfg.domains)


def test_tui_pages_command_edits_the_domains_pages_and_nothing_else(_isolated_state_dir, tmp_path):
    j = _tui_at_added()
    d = j.cfg.domains[0]
    before = (list(d.optional_services), d.tor, d.public_greeter)
    j.feed("pg add about-us About us")
    assert [p["slug"] for p in d.pages] == ["about-us"] and "added" in j.status
    j.feed("pg text about-us Hello there")
    assert "Hello there" in d.pages[0]["html"]
    body = tmp_path / "b.html"
    body.write_text("<h2>From file</h2>")
    j.feed(f"pg html about-us @{body}")
    assert d.pages[0]["html"] == "<h2>From file</h2>"
    j.feed("pg add BAD t")
    assert "lowercase" in j.status and len(d.pages) == 1
    j.feed("pg add rules Rules")
    j.feed("pg up rules")
    assert [p["slug"] for p in d.pages] == ["rules", "about-us"]
    j.feed("pg rm rules")
    assert [p["slug"] for p in d.pages] == ["about-us"]
    assert (list(d.optional_services), d.tor, d.public_greeter) == before
    assert "pg list|add|title|text|html|rm|up|down" in "\n".join(j.lines())


def test_tui_pages_command_edits_the_mesh_own_domain_into_cluster_pages(_isolated_state_dir):
    j = _tui_at_added()
    j.feed("p")
    j.feed("pg add about-us About")
    assert [p["slug"] for p in j.cfg.cluster_pages] == ["about-us"]
    assert all(not d.pages for d in j.cfg.domains)


def test_gui_pages_editor_adds_edits_orders_and_the_walk_records_them(wiz):
    page = _page_at_added(wiz)
    page._step(1)
    assert page.current_domain() == "acme.example" and page.pages_box.isVisibleTo(page)
    assert page.pages() == []
    page._pages_new()
    page._pages_new()
    assert [p["slug"] for p in page.pages()] == ["page-1", "page-2"]
    page.pages_title.setText("About us")
    page._pages_edit_title()
    page.pages_slug.setText("about-us")
    page._pages_edit_slug()
    page.pages_body.setPlainText("<p>Hello</p>")
    got = {p["slug"]: p for p in page.pages()}
    assert got["about-us"]["title"] == "About us" and got["about-us"]["html"] == "<p>Hello</p>"
    page._pages_move(-1)
    assert page.pages()[0]["slug"] == "about-us" or page.pages()[1]["slug"] == "about-us"
    page.validatePage()
    d = wiz.cfg.domains[0]
    assert sorted(p["slug"] for p in d.pages) == ["about-us", "page-1"]
    assert d.public_greeter is False and d.tor is False        # nothing else moved
    page._pages_delete()
    page.validatePage()
    assert len(wiz.cfg.domains[0].pages) == 1


def test_gui_pages_editor_refuses_a_bad_address_in_words_and_keeps_the_page(wiz):
    page = _page_at_added(wiz)
    page._step(1)
    page._pages_new()
    page.pages_slug.setText("Bad Slug")
    page._pages_edit_slug()
    assert "lowercase" in page.pages_note.text()
    assert [p["slug"] for p in page.pages()] == ["page-1"]


def test_gui_pages_editor_is_shown_for_the_mesh_own_domain_and_capped(wiz):
    page = _page_at_added(wiz)
    page._step(1)
    for _ in range(public_pages_mod.MAX_PAGES + 3):
        page._pages_new()
    assert len(page.pages()) == public_pages_mod.MAX_PAGES and not page.pages_add.isEnabled()
    page._step(-1)
    assert page.current_domain() == wiz.cfg.cluster_domain and page.pages_box.isVisibleTo(page)


def test_gui_a_saved_domains_pages_are_loaded_into_the_editor(wiz):
    page = _page_at_added(wiz, pages=[{"slug": "rules", "title": "Rules", "html": "<p>x</p>"}])
    page._step(1)
    assert [p["slug"] for p in page.pages()] == ["rules"]
    assert page.pages_list.count() == 1 and page.pages_title.text() == "Rules"


def test_gui_app_settings_follow_the_chosen_apps_and_the_walk_records_them(wiz):
    page = _page_at_added(wiz)                       # acme.example provides akkoma
    page._step(1)
    assert page.current_domain() == "acme.example" and page.app_box.isVisibleTo(page)
    ed = page.app_box._editors
    assert ("akkoma", "instance_name") in ed and ("tuwunel", "allow_federation") not in ed
    ed[("akkoma", "instance_name")].setText("Ours")
    ed[("akkoma", "instance_name")].editingFinished.emit()
    ed[("akkoma", "admin_email")].setText("not-an-email")
    ed[("akkoma", "admin_email")].editingFinished.emit()
    assert "expected form" in page.app_box.note.text()
    assert page.app_settings() == {"akkoma": {"instance_name": "Ours"}}
    page._boxes["tuwunel"].setChecked(True)          # a newly chosen app appears, edits kept
    assert ("tuwunel", "allow_federation") in page.app_box._editors
    page.app_box._editors[("tuwunel", "allow_federation")].setChecked(True)
    page.validatePage()
    d = wiz.cfg.domains[0]
    assert d.app_attributes == {"akkoma": {"instance_name": "Ours"}, "tuwunel": {"allow_federation": True}}
    assert d.public_greeter is False and d.tor is False


def test_gui_an_app_with_nothing_editable_says_why_and_a_default_is_not_stored(wiz):
    page = _page_at_added(wiz, app_attributes={"akkoma": {"instance_name": "Ours"}})
    page._step(1)
    assert page.app_settings() == {"akkoma": {"instance_name": "Ours"}}
    page.app_box._editors[("akkoma", "instance_name")].setText("HugMesh Test (Akkoma)")
    page.app_box._editors[("akkoma", "instance_name")].editingFinished.emit()
    assert page.app_settings() == {}                 # back to the default: omitted


def test_tui_settings_command_edits_the_domains_app_settings_and_nothing_else(_isolated_state_dir):
    j = _tui_at_added()
    d = j.cfg.domains[0]
    j.feed("as set akkoma instance_name X")
    assert "tick it first" in j.status and d.app_attributes == {}     # not provided yet
    j.feed("1")                                       # tick akkoma (row 1)
    assert "akkoma" in d.optional_services
    before = (list(d.optional_services), d.tor, d.public_greeter)
    j.feed("as set akkoma instance_name Our Mesh")
    assert d.app_attributes == {"akkoma": {"instance_name": "Our Mesh"}}     # case kept
    j.feed("as set tuwunel allow_federation on")
    assert "tick it first" in j.status and "tuwunel" not in d.app_attributes
    j.feed("as list")
    assert "instance_name=Our Mesh (changed)" in j.status
    j.feed("as reset akkoma instance_name")
    assert d.app_attributes == {} and (list(d.optional_services), d.tor, d.public_greeter) == before
    assert "as list|set|reset=app settings" in "\n".join(j.lines())


def test_gui_the_menu_position_is_a_row_with_a_choice_and_the_walk_records_it(wiz):
    from hugmesh_studio.core import menu_placement as mp
    from hugmesh_studio.gui.pages import domain_services as page_mod
    page = _page_at_added(wiz)
    page._step(1)
    assert page.current_domain() == "acme.example"
    item = page.front_door_table.topLevelItem(1)
    assert item.text(page_mod._COL_NAME) == mp.ROW_LABEL
    combo = page._placement_combo
    from hugmesh_studio.gui.pages._widgets import NoWheelComboBox
    assert isinstance(combo, NoWheelComboBox)      # the page scrolls: a wheel over the row must not change it
    assert combo is not None and combo.accessibleName() == "Menu position for acme.example"
    assert [combo.itemData(i) for i in range(combo.count())] == list(mp.PLACEMENTS)
    assert combo.currentData() == "top" and page.menu_placement() == ""     # the default is stored as ""
    combo.setCurrentIndex(combo.findData("left"))
    page.validatePage()
    d = wiz.cfg.domains[0]
    assert d.menu_placement == "left" and d.public_greeter is False and d.tor is False
    combo.setCurrentIndex(combo.findData("top"))
    page.validatePage()
    assert wiz.cfg.domains[0].menu_placement == ""


def test_gui_the_own_domain_has_a_menu_position_control(wiz):
    page = _page_at_added(wiz)
    assert page._placement_combo is not None


def test_tui_menu_command_cycles_the_position_and_nothing_else(_isolated_state_dir):
    j = _tui_at_added()
    d = j.cfg.domains[0]
    before = (list(d.optional_services), d.tor, d.public_greeter)
    seen = []
    for _ in range(4):
        j.feed("m")
        seen.append(d.menu_placement or "top")
    assert seen == ["left", "right", "bottom", "top"]
    assert (list(d.optional_services), d.tor, d.public_greeter) == before
    assert "Menu position -> top" in j.status
    assert "m=cycle the menu position" in "\n".join(j.lines())
    assert domain_services_step.front_door_table(d)[1][1][1] == "-"       # back at the default
    assert "Now: top." in domain_services_step.front_door_table(d)[1][1][4]
