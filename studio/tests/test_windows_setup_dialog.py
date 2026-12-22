"""The "Set up this PC" window (gui/windows_setup_dialog.py), drawn offscreen.

What a person sees: the tree of checkboxes with required parts checked and greyed,
optional parts free, the virtualization warning when Docker cannot run, and progress
read from the install script's status file. Nothing is installed: the launcher, the
restart and the re-detection are fakes. Set HUGMESH_SETUP_SHOTS to a folder to keep the
rendered pictures.
"""
from __future__ import annotations

import html
import json
import os

import pytest

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")

from hugmesh_studio.core import windows_setup as ws   # noqa: E402

pytest.importorskip("hugmesh_studio.gui.qt", reason="no Qt binding installed")
from hugmesh_studio.gui.qt import Qt, QtGui, QtWidgets  # noqa: E402
from hugmesh_studio.gui import windows_setup_dialog as wsd   # noqa: E402

VIRT_ON = ws.VirtFacts(cpu_vmx=True, cpu_slat=True, firmware_on=True, hypervisor=False,
                       features={ws.VMP: 2, ws.WSL_FEATURE: 2}, build=22631)
FIRMWARE_OFF = ws.VirtFacts(cpu_vmx=True, cpu_slat=True, firmware_on=False,
                            hypervisor=False, build=22631)
NOTHING = {i.key: (ws.INSTALLED if i.bundled else ws.MISSING) for i in ws.leaves()}


@pytest.fixture(scope="module")
def qapp():
    return QtWidgets.QApplication.instance() or QtWidgets.QApplication(["t"])


@pytest.fixture(autouse=True)
def _isolated(monkeypatch, tmp_path):
    monkeypatch.setenv("HUGMESH_STUDIO_NO_ELEVATION", "1")
    monkeypatch.setenv("HUGMESH_STUDIO_STATE_DIR", str(tmp_path / "state"))


def _dialog(tmp_path, facts=VIRT_ON, status=None, launcher=None, **kw):
    calls = []

    def fake_launch(keys, path):
        calls.append(list(keys))
    d = wsd.WindowsSetupDialog(str(tmp_path / "state"), facts=facts,
                               status=dict(status or NOTHING),
                               launcher=launcher or fake_launch,
                               restart=kw.pop("restart", lambda: calls.append("restart")),
                               redetect=kw.pop("redetect", lambda: dict(NOTHING)))
    d.calls = calls
    return d


def _shot(d, name):
    d.show()
    QtWidgets.QApplication.processEvents()
    folder = os.environ.get("HUGMESH_SETUP_SHOTS")
    if folder:
        os.makedirs(folder, exist_ok=True)
        d.grab().save(os.path.join(folder, name))


def _flags(d, key):
    return d._items[key].flags()


def test_required_parts_are_checked_and_greyed_optional_ones_toggle(qapp, tmp_path):
    d = _dialog(tmp_path)
    for key in ("python", "wsl", "docker", "git"):
        node = d._items[key]
        assert node.checkState(0) == Qt.CheckState.Checked, key
        assert not (node.flags() & Qt.ItemFlag.ItemIsEnabled), key
    for key in ("qemu", "usbipd", "ollama"):
        node = d._items[key]
        assert node.checkState(0) == Qt.CheckState.Unchecked, key
        assert node.flags() & Qt.ItemFlag.ItemIsEnabled, key
        assert node.flags() & Qt.ItemFlag.ItemIsUserCheckable, key
    d._items["ollama"].setCheckState(0, Qt.CheckState.Checked)
    assert d.planned() == ["wsl", "docker", "git", "ollama"]
    _shot(d, "setup-virt-on.png")


def test_each_part_shows_what_it_is_for(qapp, tmp_path):
    d = _dialog(tmp_path)
    for group in ws.GROUPS:
        assert d._items[group].text(0).split("\n")[0] == ws.BY_KEY[group].title
    for item in ws.leaves():
        text = d._items[item.key].text(0).replace("\n", " ")
        assert item.title in text
        assert item.purpose.split()[0] in text and item.purpose.split()[-1] in text


def test_the_tree_is_visible_and_every_row_fits_at_the_default_size(qapp, tmp_path):
    d = _dialog(tmp_path)
    _shot(d, "setup-geometry.png")
    assert d.width() >= 700 and d.height() >= 600
    tree = d.tree
    assert tree.isVisible() and tree.height() >= 250
    vp = tree.viewport().rect()
    first = tree.visualItemRect(d._items["studio"])
    git = tree.visualItemRect(d._items["git"])
    assert vp.contains(first.topLeft()) and vp.contains(git.bottomLeft())
    assert d.install_btn.isVisible() and d.install_btn.isEnabled()
    assert d.install_btn.geometry().bottom() <= d.height()


def test_virtualization_off_shows_the_warning_and_greys_out_docker(qapp, tmp_path):
    d = _dialog(tmp_path, facts=FIRMWARE_OFF)
    _shot(d, "setup-firmware-off.png")
    banner = d.banner.text()
    assert "Docker can&#x27;t run on this PC" in banner or "Docker can't run on this PC" in banner
    assert "How to turn it on" in banner and "UEFI Firmware Settings" in banner
    assert "Without Docker the Studio still lets you" in banner
    assert d.banner.isVisible() and d.banner.height() > 150
    for key in ("wsl", "docker", "qemu", "usbipd"):
        node = d._items[key]
        assert node.checkState(0) == Qt.CheckState.Unchecked, key
        assert not (node.flags() & Qt.ItemFlag.ItemIsEnabled), key
        assert node.text(1).startswith("Can't run on this PC"), key
    assert d.planned() == ["git"]
    # the long warning must not squeeze the tree away, nor clip the Status words
    assert d.tree.height() >= 250, d.tree.height()
    fm = d.tree.fontMetrics()
    assert d.tree.columnWidth(1) >= fm.horizontalAdvance(ws.CANT_RUN), d.tree.columnWidth(1)
    assert d.install_btn.geometry().bottom() <= d.height()


def test_install_starts_only_the_plan_and_reports_progress(qapp, tmp_path):
    d = _dialog(tmp_path)
    assert d.start_install()
    assert d.calls == [["wsl", "docker", "git"]]
    assert not d.install_btn.isEnabled() and d._timer.isActive()
    assert d.install_btn.text() == "Installing…"
    with open(d.status_path, "a", encoding="utf-8") as fh:
        fh.write(json.dumps({"step": "wsl", "state": "done", "detail": "restart needed"}) + "\n")
        fh.write(json.dumps({"step": "docker", "state": "running", "detail": "x"}) + "\n")
    d.poll()
    assert d._items["wsl"].text(1) == "Installed (restart needed)"
    assert d._items["docker"].text(1) == "Installing…"
    with open(d.status_path, "a", encoding="utf-8") as fh:
        fh.write(json.dumps({"step": "docker", "state": "failed", "detail": "exit code 5"}) + "\n")
        fh.write(json.dumps({"step": "_end", "state": "reboot", "detail": ""}) + "\n")
    d.poll()
    _shot(d, "setup-finished-reboot.png")
    assert not d._timer.isActive()
    assert d.restart_btn.isVisible() and d.later_btn.text() == "Restart later"
    assert "Not installed: Docker Desktop" in d.note.text()
    assert d.install_btn.isEnabled(), "the note says Press Install to try again"
    assert d._items["docker"].text(1) == "Failed (exit code 5)"
    d.restart_btn.click()
    assert d.calls[-1] == "restart"


def test_a_clean_finish_redetects_and_refills_the_tree(qapp, tmp_path):
    done = {k: ws.INSTALLED for k in NOTHING}
    d = _dialog(tmp_path, redetect=lambda: dict(done))
    assert d.start_install()
    with open(d.status_path, "a", encoding="utf-8") as fh:
        fh.write(json.dumps({"step": "_end", "state": "done", "detail": ""}) + "\n")
    d.poll()
    assert d._items["docker"].text(1) == "Already installed"
    assert d.install_btn.text() == "Done" and not d.restart_btn.isVisible()


def test_a_refused_launch_is_said_inline_and_nothing_is_marked_running(qapp, tmp_path):
    def refuse(keys, path):
        raise ws.LaunchRefused("Windows asked for permission and it was not given")
    d = _dialog(tmp_path, launcher=refuse)
    assert not d.start_install()
    assert "permission" in d.note.text()
    assert d.install_btn.isEnabled() and not d._timer.isActive()


def test_the_real_launcher_refuses_under_no_elevation(qapp, tmp_path):
    d = wsd.WindowsSetupDialog(str(tmp_path / "state"), facts=VIRT_ON, status=dict(NOTHING),
                               redetect=lambda: dict(NOTHING))
    assert not d.start_install()
    assert "HUGMESH_STUDIO_NO_ELEVATION" in d.note.text()


#: Measured on a real install: everything required present, two optional extras missing.
SET_UP = dict(NOTHING, wsl=ws.INSTALLED, docker=ws.INSTALLED, git=ws.INSTALLED,
              qemu=ws.INSTALLED)


def test_nothing_to_do_gives_an_enabled_done_and_says_so_at_the_top(qapp, tmp_path):
    # A real user read the greyed Install (with a small note at the bottom) as broken.
    d = _dialog(tmp_path, status=SET_UP)
    _shot(d, "setup-all-installed.png")
    assert d.install_btn.text() == "Done"
    assert d.install_btn.isEnabled() and d.install_btn.isDefault()
    assert d.later_btn.isHidden()
    assert wsd.ALL_SET in d.summary.text()
    assert d.summary.isVisible()
    assert d.summary.geometry().bottom() < d.tree.geometry().top(), "the status sits above the tree"
    for key in ("wsl", "docker", "git", "qemu"):
        assert d._items[key].text(1) == "Already installed", key
        assert d._items[key].foreground(1).color().name() == wsd.OK.lower(), key
    d.install_btn.click()
    assert d.result() == QtWidgets.QDialog.DialogCode.Accepted
    assert d.calls == []


def test_ticking_an_optional_extra_brings_back_install_with_its_count(qapp, tmp_path):
    d = _dialog(tmp_path, status=SET_UP)
    d._items["ollama"].setCheckState(0, Qt.CheckState.Checked)
    assert d.install_btn.text() == "Install (1)" and d.install_btn.isEnabled()
    assert "Ollama" in d.install_btn.toolTip()
    assert not d.later_btn.isHidden()
    _shot(d, "setup-all-installed-ollama-ticked.png")
    d._items["usbipd"].setCheckState(0, Qt.CheckState.Checked)
    assert d.install_btn.text() == "Install (2)"
    d.install_btn.click()
    assert d.calls == [["usbipd", "ollama"]]


def test_unticking_the_extra_goes_back_to_done(qapp, tmp_path):
    d = _dialog(tmp_path, status=SET_UP)
    d._items["ollama"].setCheckState(0, Qt.CheckState.Checked)
    d._items["ollama"].setCheckState(0, Qt.CheckState.Unchecked)
    assert d.install_btn.text() == "Done" and d.install_btn.isEnabled()


def test_work_to_do_names_the_count_and_the_missing_parts_at_the_top(qapp, tmp_path):
    d = _dialog(tmp_path)
    assert d.install_btn.text() == "Install (3)"
    assert "Docker Desktop" in d.summary.text() and "Git for Windows" in d.summary.text()


def test_blocked_with_nothing_installable_offers_close_not_a_greyed_install(qapp, tmp_path):
    d = _dialog(tmp_path, facts=FIRMWARE_OFF, status=dict(NOTHING, git=ws.INSTALLED))
    assert d.install_btn.text() == "Close" and d.install_btn.isEnabled()
    assert html.escape(wsd.BLOCKED) in d.summary.text()


def test_dont_ask_is_remembered(qapp, tmp_path):
    d = _dialog(tmp_path)
    d.dont_ask.setChecked(True)
    assert ws.dismissed(str(tmp_path / "state"))


# ── keyboard and screen readers (found on the first real install, 2026-12-22) ──────
EXTRAS_MISSING = {i.key: ws.INSTALLED for i in ws.leaves()}
EXTRAS_MISSING.update(usbipd=ws.MISSING, ollama=ws.MISSING)


def _key(widget, k):
    for typ in (QtGui.QKeyEvent.Type.KeyPress, QtGui.QKeyEvent.Type.KeyRelease):
        QtWidgets.QApplication.sendEvent(
            widget, QtGui.QKeyEvent(typ, k, Qt.KeyboardModifier.NoModifier,
                                    " " if k == Qt.Key.Key_Space else ""))


def test_tab_reaches_the_list_of_parts(qapp, tmp_path):
    # The tree was NoFocus: Tab went checkbox -> button -> checkbox, and a keyboard or
    # Narrator user could never tick an extra.
    d = _dialog(tmp_path, status=EXTRAS_MISSING)
    d.show()
    QtWidgets.QApplication.processEvents()
    reached = set()
    for _ in range(12):
        d.focusNextPrevChild(True)
        reached.add(d.focusWidget())
    assert d.tree in reached


def test_space_on_the_list_ticks_the_first_extra_and_offers_install(qapp, tmp_path):
    d = _dialog(tmp_path, status=EXTRAS_MISSING)
    d.show()
    QtWidgets.QApplication.processEvents()
    assert d.install_btn.text() == "Done"
    assert d.tree.currentItem() is d._items["usbipd"]   # the first row that can change
    d.tree.setFocus()
    _key(d.tree, Qt.Key.Key_Space)
    QtWidgets.QApplication.processEvents()
    assert d._items["usbipd"].checkState(0) == Qt.CheckState.Checked
    assert d.install_btn.text() == "Install (1)"


def test_screen_readers_hear_which_rows_cannot_change(qapp, tmp_path):
    d = _dialog(tmp_path, status=EXTRAS_MISSING)
    desc = {k: d._items[k].data(0, Qt.ItemDataRole.AccessibleDescriptionRole)
            for k in ("docker", "python", "usbipd")}
    assert desc["docker"] == "Already installed. " + wsd.FIXED
    assert desc["python"] == "Included. " + wsd.FIXED
    assert wsd.FIXED not in desc["usbipd"]
    blocked = _dialog(tmp_path, facts=FIRMWARE_OFF)
    assert blocked._items["docker"].data(0, Qt.ItemDataRole.AccessibleDescriptionRole) \
        == ws.CANT_RUN + ". " + wsd.FIXED
def _status(d, *lines):
    with open(d.status_path, "a", encoding="utf-8") as fh:
        for step, state in lines:
            fh.write(json.dumps({"step": step, "state": state, "detail": ""}) + "\n")


def test_an_admin_part_and_ollama_finish_only_when_both_scripts_have(qapp, tmp_path):
    # Ollama installs as this user, the rest through one elevation: two scripts at once,
    # each writing its own end line to the same file. The first end must not finish the
    # window while the other script is still installing.
    d = _dialog(tmp_path, status=SET_UP)
    d._items["usbipd"].setCheckState(0, Qt.CheckState.Checked)
    d._items["ollama"].setCheckState(0, Qt.CheckState.Checked)
    assert d.start_install()
    _status(d, ("usbipd", "running"), ("ollama", "running"), ("ollama", "done"),
            ("_end", "done"))
    d.poll()
    assert d._timer.isActive(), "one script's end finished the window"
    assert d.install_btn.text() == "Installing…"
    assert d._items["usbipd"].text(1) == "Installing…"
    _status(d, ("usbipd", "done"), ("_end", "done"))
    d.poll()
    assert not d._timer.isActive()
    assert d.note.text() == "Done."


def test_a_restart_asked_by_the_first_script_to_end_is_not_lost(qapp, tmp_path):
    d = _dialog(tmp_path)
    d._items["ollama"].setCheckState(0, Qt.CheckState.Checked)
    assert d.start_install()
    _status(d, ("wsl", "done"), ("docker", "done"), ("git", "done"), ("_end", "reboot"))
    d.poll()
    assert d._timer.isActive()
    _status(d, ("ollama", "done"), ("_end", "done"))
    d.poll()
    assert not d._timer.isActive()
    assert not d.restart_btn.isHidden(), "the admin script's restart was overwritten"


def test_one_script_alone_still_finishes_on_its_end(qapp, tmp_path):
    d = _dialog(tmp_path)
    assert d.start_install()
    _status(d, ("wsl", "done"), ("_end", "done"))
    d.poll()
    assert not d._timer.isActive()


class _Script:
    def __init__(self):
        self.code = None

    def poll(self):
        return self.code


def test_a_script_that_dies_without_its_end_line_does_not_install_forever(qapp, tmp_path):
    proc = _Script()
    d = _dialog(tmp_path, launcher=lambda keys, path: [proc])
    assert d.start_install()
    _status(d, ("wsl", "done"), ("docker", "running"))
    d.poll()
    assert d._timer.isActive()
    proc.code = 1
    d.poll()
    assert not d._timer.isActive() and d.install_btn.isEnabled()
    assert ws.STOPPED in d._items["docker"].text(1) and ws.STOPPED in d._items["git"].text(1)
    assert d._items["wsl"].text(1) == "Installed"
    assert "Press Install to try again" in d.note.text()


def test_closing_mid_install_warns_once_then_comes_back_after_the_restart(
        qapp, tmp_path, monkeypatch):
    resumed = []
    monkeypatch.setattr(ws, "register_resume", lambda cmd: resumed.append(cmd))
    d = _dialog(tmp_path)
    d.show()
    assert d.start_install()
    d.close()                                   # the title bar's X
    assert d.isVisible() and d.note.text() == wsd.CLOSING and not resumed
    assert d.later_btn.text() == "Close anyway"
    d.later_btn.click()
    assert not d.isVisible() and len(resumed) == 1 and not d._timer.isActive()


def test_closing_with_nothing_running_just_closes(qapp, tmp_path, monkeypatch):
    monkeypatch.setattr(ws, "register_resume", lambda cmd: pytest.fail("nothing to resume"))
    d = _dialog(tmp_path)
    d.show()
    d.later_btn.click()
    assert not d.isVisible()


def test_an_extra_can_be_ticked_from_the_keyboard(qapp, tmp_path):
    from hugmesh_studio.gui.qt import QtCore, QtGui
    d = _dialog(tmp_path, status=SET_UP)
    d.show()
    assert d.tree.focusPolicy() & Qt.FocusPolicy.TabFocus

    def press(key, text=""):
        for kind in (QtCore.QEvent.Type.KeyPress, QtCore.QEvent.Type.KeyRelease):
            QtWidgets.QApplication.sendEvent(
                d.tree, QtGui.QKeyEvent(kind, key, Qt.KeyboardModifier.NoModifier, text))
    d.tree.setFocus()
    for _ in range(12):
        if d.tree.currentItem() is d._items["usbipd"]:
            break
        press(Qt.Key.Key_Down)
    assert d.tree.currentItem() is d._items["usbipd"]
    press(Qt.Key.Key_Space, " ")
    assert d.install_btn.text() == "Install (1)"
    _shot(d, "setup-keyboard.png")


def test_the_current_row_is_marked_and_follows_the_arrow_keys(qapp, tmp_path):
    # With NoSelection the Windows 11 style drew nothing on the current row, so a
    # keyboard user could not see where Space would land (seen in the real-font render).
    d = _dialog(tmp_path, status=EXTRAS_MISSING)
    d.show()
    QtWidgets.QApplication.processEvents()
    assert d._items["usbipd"].isSelected()
    d.tree.setFocus()
    _key(d.tree, Qt.Key.Key_Down)
    QtWidgets.QApplication.processEvents()
    assert d.tree.currentItem() is d._items["ollama"]
    assert d._items["ollama"].isSelected() and not d._items["usbipd"].isSelected()
