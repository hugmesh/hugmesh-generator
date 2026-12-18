"""The standalone login password: typed twice, required, and refused INLINE.

Operator report (2026-10-30, standalone-thick x86, unaffiliated): "I wasn't able to use
the password I entered in the gui to login to the gentoo standalone image". The image
lost it at first boot (specs/etc/local.d/01-firstboot.start.tmpl and
specs/usr/sbin/hugmesh-home-setup — guarded by
tests/scripts/test-standalone-login-firstboot.sh). The wizard had two holes of its own,
pinned here:

  * a single masked "Local Password" entry: a typo is baked into the image silently;
  * a standalone image built with NO password: its first boot mints a random one-time
    password whose banner nobody sees on a graphical desktop, root is locked, and there
    is no KEYS stick or SSO — an image nobody can log in to.

HomePage refuses both with an inline label (never a modal: validatePage runs headless
here). The Qt-free rule, and BuildDriver.preflight() refusing a config that never
passed HomePage, are pinned in test_standalone_login_rule.py (which the Qt-free CI job
runs; this file needs a Qt binding).

The page is rendered offscreen and grabbed to a PNG; the geometry of the confirm row and
the refusal label is asserted, so "the field exists" cannot mean "the field is invisible".
"""
import os
import re

import pytest

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")

pytest.importorskip("hugmesh_studio.gui.qt",
                    reason="no Qt binding (PySide6/PyQt6) installed")

from hugmesh_studio.core.config import UNAFFILIATED_ROLE  # noqa: E402
from hugmesh_studio.core.platform_info import HostInfo  # noqa: E402
from hugmesh_studio.gui import wizard as wizard_mod  # noqa: E402
from hugmesh_studio.gui.qt import QtWidgets  # noqa: E402

STUDIO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
GENERATOR_DIR = os.path.dirname(STUDIO_ROOT)
HOST = HostInfo(os="linux", is_gentoo=True, has_docker=False, has_bash=True,
                has_kvm=False, is_root=False, builder_image="hugmesh-builder")
PW = "correct horse battery"


@pytest.fixture(autouse=True)
def _pinned_host(monkeypatch):
    monkeypatch.setattr(wizard_mod, "detect",
                        lambda builder_image="hugmesh-builder": HOST)


@pytest.fixture(scope="session")
def qapp():
    return (QtWidgets.QApplication.instance()
            or QtWidgets.QApplication(["hugmesh-studio-tests"]))


@pytest.fixture
def wiz(qapp):
    w = wizard_mod.StudioWizard(GENERATOR_DIR)
    w.resize(1100, 1400)
    w.show()
    yield w
    w.close()
    w.deleteLater()


def _advance_to(wiz, page_cls):
    for _ in range(64):
        page = wiz.currentPage()
        if isinstance(page, page_cls):
            return page
        before = wiz.currentId()
        wiz.next()
        assert wiz.currentId() != before, \
            f"flow stuck on {type(page).__name__} (validatePage rejected?)"
    raise AssertionError(f"never reached {page_cls.__name__}")


def _home_on(wiz, role):
    page = _advance_to(wiz, wizard_mod.RolePage)
    assert page.select_role(role), f"role {role} not offered"
    home = _advance_to(wiz, wizard_mod.HomePage)
    assert wiz.cfg.mode == "standalone" and wiz.cfg.role == role
    return home


def _visible_box(widget, page):
    """The widget is shown AND laid out with a real size inside the page."""
    assert widget.isVisibleTo(page), f"{widget!r} is hidden"
    r = widget.geometry()
    assert r.width() > 20 and r.height() > 5, f"{widget!r} has no geometry: {r}"
    return widget.mapTo(page, r.topLeft())


# ── HomePage ──────────────────────────────────────────────────────────────────

@pytest.mark.parametrize("role", ["standalone-thick", UNAFFILIATED_ROLE])
def test_standalone_without_password_gets_a_generated_one_on_next(wiz, role):
    # Was: refused inline. The operator asked (2026-12-14) for Next to make a strong
    # password when the fields are empty, and for the build screen to show it.
    home = _home_on(wiz, role)
    QtWidgets.QApplication.processEvents()
    home.local_pass.setText("")
    home.local_pass_confirm.setText("")
    assert home.validatePage() is True
    gen = wiz.generated_login_pass
    assert re.fullmatch(r"([a-km-z2-9]{5}-){3}[a-km-z2-9]{5}", gen), gen
    assert wiz.cfg.local_pass == gen == home.local_pass.text() == home.local_pass_confirm.text()
    assert home.show_pass.isChecked() and "never saved" in home.gen_pass_note.text()
    assert not home.login_err.isVisibleTo(home)


def test_generate_fills_both_fields_and_a_typed_one_is_left_alone(wiz):
    home = _home_on(wiz, UNAFFILIATED_ROLE)
    home.gen_pass_btn.click()
    first = home.local_pass.text()
    assert first and first == home.local_pass_confirm.text() == wiz.generated_login_pass
    home.gen_pass_btn.click()
    assert home.local_pass.text() != first, "each press makes a new one"
    home.local_pass.setText(PW)
    home.local_pass_confirm.setText(PW)
    assert home.validatePage() is True and wiz.cfg.local_pass == PW


def test_the_build_screen_shows_a_generated_password_only_while_it_is_used(qapp):
    from types import SimpleNamespace
    from hugmesh_studio.gui.pages import progress as progress_mod
    label = QtWidgets.QLabel()
    fake = SimpleNamespace(gen_pass_label=label,
                           wiz=SimpleNamespace(generated_login_pass="abcde-fghij-kmnop-qrstu"))
    wl = SimpleNamespace(base=SimpleNamespace(local_pass="abcde-fghij-kmnop-qrstu"))
    progress_mod.ProgressPage._show_generated_pass(fake, wl)
    assert not label.isHidden() and "abcde-fghij-kmnop-qrstu" in label.text()
    assert "not saved anywhere" in label.text()
    wl.base.local_pass = "typed-over-it"
    progress_mod.ProgressPage._show_generated_pass(fake, wl)
    assert label.isHidden() and label.text() == ""


def test_mismatched_confirmation_is_refused_and_nothing_collected(wiz):
    home = _home_on(wiz, UNAFFILIATED_ROLE)
    home.local_pass.setText(PW)
    home.local_pass_confirm.setText(PW + "x")
    assert home.validatePage() is False
    assert "do not match" in home.login_err.text()
    assert home.login_err.isVisibleTo(home)
    assert wiz.cfg.local_pass == ""


def test_matching_password_is_collected_and_reaches_the_argv(wiz):
    home = _home_on(wiz, UNAFFILIATED_ROLE)
    home.local_user.setText("alex")
    home.local_pass.setText(PW)
    home.local_pass_confirm.setText(PW)
    assert home.validatePage() is True
    assert not home.login_err.isVisibleTo(home)
    c = wiz.cfg
    assert c.local_user == "alex" and c.local_pass == PW
    args = c.to_cli_args()
    pairs = list(zip(args, args[1:]))
    assert ("--local-user", "alex") in pairs
    assert ("--local-pass", PW) in pairs


def test_show_password_toggles_both_fields(wiz):
    home = _home_on(wiz, "standalone-thick")
    pw_mode = QtWidgets.QLineEdit.EchoMode.Password
    assert home.local_pass.echoMode() == pw_mode
    assert home.local_pass_confirm.echoMode() == pw_mode
    home.show_pass.setChecked(True)
    assert home.local_pass.echoMode() == QtWidgets.QLineEdit.EchoMode.Normal
    assert home.local_pass_confirm.echoMode() == QtWidgets.QLineEdit.EchoMode.Normal
    home.show_pass.setChecked(False)
    assert home.local_pass.echoMode() == pw_mode


def test_rendered_login_group_shows_confirm_row_and_refusal(wiz, tmp_path):
    """Render the page and assert what a person would see: the password row, the
    confirm row under it, the reveal toggle and the red refusal, all inside the
    'Your Login' group, in that order, with real size."""
    home = _home_on(wiz, UNAFFILIATED_ROLE)
    home.local_pass.setText(PW)
    home.local_pass_confirm.setText("typo")
    assert home.validatePage() is False
    QtWidgets.QApplication.processEvents()
    login = home.login
    p_pass = _visible_box(home.local_pass, login)
    p_conf = _visible_box(home.local_pass_confirm_row, login)
    p_show = _visible_box(home.show_pass, login)
    p_err = _visible_box(home.login_err, login)
    p_gen = _visible_box(home.gen_pass_btn, login)
    assert p_pass.y() < p_conf.y() < p_show.y() < p_err.y()
    # Generate sits on the password row, to the right of the box, inside the group.
    assert p_gen.x() > p_pass.x() and abs(p_gen.y() - p_pass.y()) < 12
    assert login.rect().contains(home.gen_pass_btn.mapTo(login, home.gen_pass_btn.rect().bottomRight()))
    for w in (home.local_pass_confirm_row, home.login_err):
        top = w.mapTo(login, w.rect().topLeft())
        assert login.rect().contains(top), f"{w!r} drawn outside the login group"
    png = os.environ.get("HUGMESH_TEST_PNG_OUT") or str(tmp_path / "home-login.png")
    assert login.grab().save(png), "could not render the login group"
    assert os.path.getsize(png) > 1000


@pytest.mark.parametrize("role", ["standalone-thick", UNAFFILIATED_ROLE])
def test_administrator_box_is_opt_in_and_says_what_unticked_means(wiz, tmp_path, role):
    """Operator rule: the local login account is NOT an administrator unless asked.
    The 'Administrator' box (--local-admin) defaults OFF, and the note under it says
    in both states what the image will have — unticked on a standalone image means
    no local account can use sudo (root is locked), which must not be a surprise."""
    from hugmesh_studio.gui.pages.home import LOCAL_ADMIN_NOTE
    home = _home_on(wiz, role)
    QtWidgets.QApplication.processEvents()
    login = home.login
    assert not home.local_admin.isChecked(), "Administrator must default OFF"
    assert "Administrator" in home.local_admin.text()
    assert "--local-admin" in home.local_admin.text()
    assert "KEYS-provisioned" not in home.local_admin.text(), \
        "label still says the box only matters on a KEYS image"
    p_box = _visible_box(home.local_admin, login)
    p_note = _visible_box(home.local_admin_note, login)
    assert p_box.y() < p_note.y(), "the note is not under the box"
    assert home.local_admin_note.text() == LOCAL_ADMIN_NOTE[False]
    assert "cannot use sudo" in home.local_admin_note.text()
    png = os.environ.get("HUGMESH_TEST_PNG_OUT_ADMIN") or str(tmp_path / f"admin-off-{role}.png")
    assert login.grab().save(png) and os.path.getsize(png) > 1000

    home.local_admin.setChecked(True)
    QtWidgets.QApplication.processEvents()
    assert home.local_admin_note.text() == LOCAL_ADMIN_NOTE[True]
    _visible_box(home.local_admin_note, login)

    home.local_user.setText("alex")
    home.local_pass.setText(PW)
    home.local_pass_confirm.setText(PW)
    assert home.validatePage() is True
    assert wiz.cfg.local_admin is True
    assert "--local-admin" in wiz.cfg.to_cli_args()


def test_administrator_unticked_emits_no_local_admin(wiz):
    home = _home_on(wiz, UNAFFILIATED_ROLE)
    home.local_user.setText("alex")
    home.local_pass.setText(PW)
    home.local_pass_confirm.setText(PW)
    assert home.validatePage() is True
    assert wiz.cfg.local_admin is False
    assert "--local-admin" not in wiz.cfg.to_cli_args()
