"""The Users tab's two new live-mesh controls, clicked for real against the stub Casdoor:
"Issue a temporary password" (armed by a first press, done by the second) and the
"Ways to sign in on the web login page" box (Google and Discord app credentials).

What breaks them: the button acting on the first press, the secret staying in its field
or appearing on screen, the box claiming a provider is on before Casdoor says so, the
controls staying live while the mesh is unreachable."""
from __future__ import annotations

import os
from types import SimpleNamespace

import pytest

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
pytest.importorskip("hugmesh_studio.gui.qt", reason="no Qt binding installed")

from _casdoor_stub import stub  # noqa: F401,E402
from test_mesh_accounts import ADMIN_PW, _central, _gd, _login_ok, cas  # noqa: F401,E402
from test_mesh_sso import APP, CLIENT, SECRET  # noqa: E402
from hugmesh_studio.core import mesh_accounts as ma  # noqa: E402
from hugmesh_studio.gui.pages._people_tab import PeopleTab  # noqa: E402
from hugmesh_studio.gui.qt import QtWidgets  # noqa: E402


@pytest.fixture(scope="session")
def qapp():
    return QtWidgets.QApplication.instance() or QtWidgets.QApplication([])


class _View:
    name = "acme.example"
    own = False

    def __init__(self, target, gd, offered=True):
        self._t, self.offered = target, offered
        self.session = SimpleNamespace(host=SimpleNamespace(generator_dir=gd))

    def people_refusal(self):
        return ""

    def people_note(self):
        return ""

    def people(self):
        return []

    def person_roles(self):
        return ("member",)

    def live_offered(self):
        return self.offered

    def live_target(self):
        return (self._t, "") if self._t else (None, "the mesh is not running")


def _tab(qapp, target, gd, offered=True):
    tab = PeopleTab()
    tab.set_view(_View(target, gd, offered))
    tab.show()
    return tab


def _settle(qapp, tab):
    tab.wait()
    for _ in range(5):
        qapp.processEvents()
    tab.wait()


def test_issuing_a_password_needs_two_presses_and_shows_it_once(cas, tmp_path, qapp):
    url, _ = cas(seed=APP)
    gd, target = _gd(tmp_path), _central(url)
    assert ma.create_account(target, gd, "alice", "alice-pass-1", []).ok
    tab = _tab(qapp, target, gd)
    tab.refresh_live()
    _settle(qapp, tab)
    assert not tab.live_issue.isEnabled(), "nobody is selected yet"
    tab.live_table.selectRow(0)
    assert tab.live_issue.isEnabled()

    tab.live_issue.click()                       # first press only arms it
    _settle(qapp, tab)
    assert "Press again" in tab.live_issue.text()
    assert _login_ok(url, "alice", "alice-pass-1"), "the first press must not change anything"

    tab.live_issue.click()                       # the second does it
    _settle(qapp, tab)
    shown = tab.live_msg.text()
    assert "shown this once" in shown and "alice" in shown
    new = shown.split("<code>")[1].split("</code>")[0]
    assert _login_ok(url, "alice", new) and not _login_ok(url, "alice", "alice-pass-1")


def test_changing_the_selection_cancels_an_armed_reset(cas, tmp_path, qapp):
    url, _ = cas(seed=APP)
    gd, target = _gd(tmp_path), _central(url)
    for n in ("alice", "bob"):
        assert ma.create_account(target, gd, n, f"{n}-pass-123", []).ok
    tab = _tab(qapp, target, gd)
    tab.refresh_live()
    _settle(qapp, tab)
    tab.live_table.selectRow(0)
    tab.live_issue.click()
    assert "Press again" in tab.live_issue.text()
    tab.live_table.selectRow(1)
    assert tab.live_issue.text() == "Issue a temporary password"


def test_turning_google_on_reads_back_and_empties_the_secret_field(cas, tmp_path, qapp):
    url, journal = cas(seed=APP)
    gd, target = _gd(tmp_path), _central(url)
    tab = _tab(qapp, target, gd)
    box = tab.sso_box
    box.begin("google")
    assert box.form.isVisible()
    box.client_id.setText(CLIENT)
    box.client_secret.setText(SECRET)
    assert box.client_secret.echoMode() == QtWidgets.QLineEdit.EchoMode.Password
    box.save.click()
    assert box.client_secret.text() == "", "the secret leaves the field the moment it is sent"
    _settle(qapp, tab)
    assert "Google is on in Casdoor" in box.msg.text() and "read back" in box.msg.text()
    assert "Google: set up in Casdoor, first-time registration allowed" in box.summary.text()
    assert SECRET not in box.msg.text() and SECRET not in box.summary.text()
    assert not box.form.isVisible()
    assert SECRET not in journal.read_text()
    assert box.buttons["google"][1].isEnabled() and not box.buttons["discord"][1].isEnabled()


def test_a_refusal_is_a_line_not_a_dialog_and_nothing_is_claimed_on(cas, tmp_path, qapp):
    url, _ = cas(mode="deny-writes", seed=APP)
    tab = _tab(qapp, _central(url), _gd(tmp_path))
    box = tab.sso_box
    box.begin("discord")
    box.client_id.setText("9876543210123")
    box.client_secret.setText(SECRET)
    box.save.click()
    _settle(qapp, tab)
    assert "refused" in box.msg.text() and "is on" not in box.msg.text()
    assert box.form.isVisible(), "the form stays open so the operator can fix it"


def test_bad_credentials_are_a_line_before_any_network_call(cas, tmp_path, qapp):
    url, journal = cas(seed=APP)
    tab = _tab(qapp, _central(url), _gd(tmp_path))
    box = tab.sso_box
    box.begin("google")
    box.client_id.setText("")
    box.client_secret.setText("x")
    box.save.click()
    assert "Not turned on" in box.msg.text() and not tab.busy()
    assert not journal.exists() or "add-provider" not in journal.read_text()


def test_the_controls_are_off_when_no_mesh_is_reachable(qapp, tmp_path):
    tab = _tab(qapp, None, _gd(tmp_path))
    assert not tab.live_issue.isEnabled()
    assert not any(b.isEnabled() for pair in tab.sso_box.buttons.values() for b in pair)


# ── the same two things in the text screen ───────────────────────────────────────────
def _tui_view(target, gd):
    from hugmesh_studio.tui import brand_step
    session = SimpleNamespace(host=SimpleNamespace(generator_dir=gd))

    class V(brand_step.BrandView):
        def __init__(self):                       # a view over a fake session
            self.session, self.name, self.own = session, "acme.example", False

        def live_offered(self):
            return True

        def live_target(self):
            return target, ""

        def add_person(self, *a):
            return []

    return brand_step, V


def test_tui_passwd_and_sso_match_the_window(cas, tmp_path):
    url, journal = cas(seed=APP)
    gd, target = _gd(tmp_path), _central(url)
    assert ma.create_account(target, gd, "alice", "alice-pass-1", []).ok
    bs, V = _tui_view(target, gd)
    said = bs.feed_people(V(), "passwd alice")
    assert "shown this once" in said
    assert _login_ok(url, "alice", said.rsplit(": ", 1)[1].strip())
    assert "Password: always on." in bs.feed_people(V(), "sso")

    first = bs.feed_people(V(), f"sso google {CLIENT}")        # the secret is NOT on this line
    assert "hidden" in first and SECRET not in first
    assert V().pending_sso == ("google", CLIENT, True), "must survive a brand new view"
    done = bs.feed_sso_secret(V(), SECRET)
    assert "Google is on in Casdoor" in done and SECRET not in done
    assert V().pending_sso is None
    assert SECRET not in journal.read_text()
    assert "Google: set up in Casdoor" in bs.feed_people(V(), "sso")
    assert "Google is off in Casdoor" in bs.feed_people(V(), "sso off google")


def test_tui_an_empty_secret_line_cancels(cas, tmp_path):
    url, _ = cas(seed=APP)
    bs, V = _tui_view(_central(url), _gd(tmp_path))
    bs.feed_people(V(), f"sso discord {CLIENT}")
    assert "nothing changed" in bs.feed_sso_secret(V(), "   ")
    assert V().pending_sso is None
