"""#1179: the mesh-emulation page's Tor onions box.

The box reads through ``core.emulated_onions.read`` (faked here: no ssh), off the GUI
thread, and shows the mesh's own onion first with Copy and Open in Tor Browser. A
read from a device that has stopped or restarted since is shown stale with Open
greyed; an unreadable directory is never shown as "no onion". The page feeds it the
same live records its table shows.
"""
import dataclasses
import functools
import json
import os
import time

import pytest

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
pytest.importorskip("hugmesh_studio.gui.qt",
                    reason="no Qt binding (PySide6/PyQt6) installed")

from hugmesh_studio.core import emulated_onions as eo                   # noqa: E402
from hugmesh_studio.core import emulation, mesh_controls, platform_info  # noqa: E402
from hugmesh_studio.core import qemu_devices, qemu_tests                # noqa: E402
from hugmesh_studio.core.platform_info import HostInfo                  # noqa: E402
from hugmesh_studio.gui import wizard as wizard_mod                     # noqa: E402
from hugmesh_studio.gui.pages._emulated_onions_box import EmulatedOnionsBox  # noqa: E402
from hugmesh_studio.gui.qt import QtWidgets                             # noqa: E402

from _helpers import advance_to, pick_mode                              # noqa: E402

A = "a" * 56 + ".onion"
C = "c" * 56 + ".onion"
STARTED = "2026-12-15T10:00:00Z"


@pytest.fixture(scope="session")
def qapp():
    return (QtWidgets.QApplication.instance()
            or QtWidgets.QApplication(["hugmesh-studio-tests"]))


def _dev(label="x86/frontend", **kw):
    platform, _, role = label.partition("/")
    base = dict(label=label, platform=platform, role=role, ssh_host_port=22399,
                ssh_user="tester", ssh_key="/w/keys/id_ed25519", state="running",
                started_at=STARTED, container="hugmesh-qemu-x86-frontend")
    base.update(kw)
    return qemu_devices.Device(**base)


def _ok(label="x86/frontend", started=STARTED):
    return eo.OnionReport(label, state=eo.STATE_OK,
                          onions=[eo.Onion("", A), eo.Onion("shop", C)],
                          user="tester", device_started_at=started)


def _wait(qapp, cond, ms=3000):
    end = time.monotonic() + ms / 1000
    while time.monotonic() < end:
        qapp.processEvents()
        if cond():
            return
        time.sleep(0.01)
    raise AssertionError("timed out")


@pytest.fixture
def launcher(monkeypatch):
    monkeypatch.setattr(mesh_controls.shutil, "which",
                        lambda c: "/usr/bin/torbrowser-launcher"
                        if c == "torbrowser-launcher" else None)


def _box(qapp, rep, opened=None, rotate_fn=None):
    reads = []

    def read(dev):
        reads.append(dev.label)
        return rep if not callable(rep) else rep(dev)
    box = EmulatedOnionsBox(read_fn=read,
                            open_fn=lambda u: (opened.append(u) if opened is not None
                                               else None) or "",
                            rotate_fn=rotate_fn)
    box.resize(760, 220)
    box.show()
    return box, reads


def test_nothing_is_read_until_the_button_is_pressed(qapp):
    box, reads = _box(qapp, _ok())
    box.set_devices([_dev()])
    assert box.read_btn.isEnabled() and reads == []
    assert "Press Read onions" in box.note.text()


def test_read_shows_primary_first_with_open_and_copy(qapp, launcher):
    opened = []
    box, reads = _box(qapp, _ok(), opened)
    box.set_devices([_dev()])
    box.read_btn.click()
    _wait(qapp, lambda: box.onion_buttons(A) is not None)
    assert reads == ["x86/frontend"]
    labels = [box.grid.itemAtPosition(r, 0).widget().text() for r in range(2)]
    assert labels == ["the mesh's own (primary)", "shop"]
    assert box.grid.itemAtPosition(0, 1).widget().full_text() == f"https://{A}/"
    open_b, copy_b = box.onion_buttons(A)
    assert open_b.isEnabled()
    open_b.click()
    assert opened == [f"https://{A}/"]
    copy_b.click()
    assert QtWidgets.QApplication.clipboard().text() == f"https://{A}/"
    assert box.read_btn.text() == "Read again"


def test_the_rows_fit_the_box_and_do_not_overlap(qapp, launcher):
    """Geometry of the grabbed box: four cells per row, left to right, inside the
    box, on one line; a 62-character address must not push the buttons out."""
    box, _ = _box(qapp, _ok())
    box.set_devices([_dev()])
    box.read_btn.click()
    _wait(qapp, lambda: box.onion_buttons(C) is not None)
    qapp.processEvents()
    assert not box.grab().isNull()
    for r in range(2):
        cells = [box.grid.itemAtPosition(r, c).widget() for c in range(4)]
        rects = [w.geometry() for w in cells]
        for a, b in zip(rects, rects[1:]):
            assert a.right() < b.left(), (r, a, b)
            assert abs(a.center().y() - b.center().y()) <= 4
        assert rects[-1].right() <= box.contentsRect().right()
        assert all(w.isVisible() and w.width() > 0 for w in cells)


def test_a_device_that_stops_shows_its_onions_stale_and_greys_open(qapp, launcher):
    box, _ = _box(qapp, _ok())
    box.set_devices([_dev()])
    box.read_btn.click()
    _wait(qapp, lambda: box.onion_buttons(A) is not None)
    box.set_devices([_dev(state="stopped")])
    assert box.note.text().startswith("Stale: x86/frontend has stopped since")
    open_b, copy_b = box.onion_buttons(A)
    assert not open_b.isEnabled() and copy_b.isEnabled()
    assert not box.read_btn.isEnabled()


def test_a_restarted_device_shows_the_old_read_stale(qapp, launcher):
    box, _ = _box(qapp, _ok())
    box.set_devices([_dev()])
    box.read_btn.click()
    _wait(qapp, lambda: box.onion_buttons(A) is not None)
    box.set_devices([_dev(started_at="2026-12-15T11:00:00Z")])
    assert "earlier run" in box.note.text()
    assert box.read_btn.isEnabled()


def test_unreadable_is_never_shown_as_no_onion(qapp):
    rep = eo.OnionReport("x86/frontend", state=eo.STATE_UNREADABLE, user="tester",
                         device_started_at=STARTED)
    box, _ = _box(qapp, rep)
    box.set_devices([_dev()])
    box.read_btn.click()
    _wait(qapp, lambda: "unreadable" in box.note.text())
    assert "does not mean there is no onion" in box.note.text()
    assert box.grid.count() == 0


def test_not_exported_yet_says_so(qapp):
    rep = eo.OnionReport("x86/frontend", state=eo.STATE_NOT_EXPORTED,
                         device_started_at=STARTED)
    box, _ = _box(qapp, rep)
    box.set_devices([_dev()])
    box.read_btn.click()
    _wait(qapp, lambda: "not exported" in box.note.text())


def test_without_tor_browser_open_is_greyed_with_the_reason(qapp, monkeypatch):
    monkeypatch.setattr(mesh_controls.shutil, "which", lambda c: None)
    box, _ = _box(qapp, _ok())
    box.set_devices([_dev()])
    box.read_btn.click()
    _wait(qapp, lambda: box.onion_buttons(A) is not None)
    open_b, _ = box.onion_buttons(A)
    assert not open_b.isEnabled()
    assert "No Tor Browser launcher" in open_b.toolTip()


def test_a_poll_does_not_rebuild_the_buttons(qapp, launcher):
    box, _ = _box(qapp, _ok())
    box.set_devices([_dev()])
    box.read_btn.click()
    _wait(qapp, lambda: box.onion_buttons(A) is not None)
    before = box.onion_buttons(A)
    box.set_devices([_dev()])
    assert box.onion_buttons(A) is before


def test_a_device_without_an_ssh_channel_cannot_be_read(qapp):
    box, _ = _box(qapp, _ok())
    box.set_devices([_dev(ssh_host_port=0)])
    assert not box.read_btn.isEnabled()


# ── a new address for one domain (#1642) ─────────────────────────────────────────
N = "n" * 56 + ".onion"


def _read(qapp, box):
    box.set_devices([_dev()])
    box.read_btn.click()
    _wait(qapp, lambda: box.onion_buttons(C) is not None)


def test_only_a_domains_row_has_new_address_and_the_five_cells_fit(qapp, launcher):
    box, _ = _box(qapp, _ok(), rotate_fn=lambda d, s: None)
    _read(qapp, box)
    assert box.renew_button("") is None and box.grid.itemAtPosition(0, 4) is None
    b = box.renew_button("shop")
    assert b is not None and b.isEnabled() and b.text() == "New address…"
    assert box.grid.itemAtPosition(1, 4).widget() is b
    qapp.processEvents()
    assert not box.grab().isNull()
    cells = [box.grid.itemAtPosition(1, c).widget() for c in range(5)]
    rects = [w.geometry() for w in cells]
    for a, c in zip(rects, rects[1:]):
        assert a.right() < c.left(), (a, c)
        assert abs(a.center().y() - c.center().y()) <= 4
    assert rects[-1].right() <= box.contentsRect().right()
    assert all(w.isVisible() and w.width() > 0 for w in cells)


def test_the_first_click_only_asks_and_cancel_changes_nothing(qapp, launcher):
    calls = []
    box, _ = _box(qapp, _ok(), rotate_fn=lambda d, s: calls.append(s))
    _read(qapp, box)
    box.renew_button("shop").click()
    assert box.confirm.isVisible() and calls == []
    assert eo.CONFIRM_SENTENCE in box.confirm_text.text()
    assert box.confirm_text.text().startswith("shop on x86/frontend:")
    assert not box.renew_button("shop").isEnabled()     # one question at a time
    box.renew_cancel.click()
    assert not box.confirm.isVisible() and calls == []
    assert box.renew_button("shop").isEnabled()


def test_make_a_new_address_rotates_once_and_shows_the_new_name(qapp, launcher):
    calls = []

    def rotate(dev, slug):
        calls.append((dev.label, slug))
        return eo.RenewOutcome(True, "shop has a new Tor address on x86/frontend.",
                               old=C, new=N)
    box, reads = _box(qapp, _ok(), rotate_fn=rotate)
    _read(qapp, box)
    box.renew_button("shop").click()
    box.renew_go.click()
    _wait(qapp, lambda: box.onion_buttons(N) is not None)
    assert calls == [("x86/frontend", "shop")] and reads == ["x86/frontend"]
    assert box.onion_buttons(C) is None and not box.renewing()
    assert f"New: https://{N}/" in box.note.text() and f"Retired: {C}" in box.note.text()
    box.set_devices([_dev()])                              # a poll keeps the answer
    assert f"New: https://{N}/" in box.note.text()
    assert box.grid.itemAtPosition(1, 1).widget().full_text() == f"https://{N}/"


def test_a_refused_rotation_keeps_the_old_name_and_says_why(qapp, launcher):
    box, _ = _box(qapp, _ok(), rotate_fn=lambda d, s: eo.RenewOutcome(
        False, "sudo on x86/frontend asked for a password, so the command was not run."))
    _read(qapp, box)
    box.renew_button("shop").click()
    box.renew_go.click()
    _wait(qapp, lambda: "Not changed:" in box.note.text())
    assert "asked for a password" in box.note.text()
    assert box.onion_buttons(C) is not None and box.renew_button("shop").isEnabled()


def test_a_stale_row_cannot_be_given_a_new_address(qapp, launcher):
    box, _ = _box(qapp, _ok(), rotate_fn=lambda d, s: None)
    _read(qapp, box)
    box.renew_button("shop").click()
    box.set_devices([_dev(state="stopped")])
    assert not box.confirm.isVisible()
    assert not box.renew_button("shop").isEnabled()
    assert "read it again first" in box.renew_button("shop").toolTip()


# ── the page feeds it ─────────────────────────────────────────────────────────────
HOST = HostInfo(os="linux", is_gentoo=True, has_docker=False, has_bash=True,
                has_kvm=False, is_root=False, builder_image="hugmesh-builder")


@pytest.fixture
def page(qapp, tmp_path, monkeypatch):
    monkeypatch.setenv("HUGMESH_STUDIO_STATE_DIR", str(tmp_path / "state"))
    monkeypatch.setattr(wizard_mod, "detect",
                        lambda builder_image="hugmesh-builder": HOST)
    monkeypatch.setattr(platform_info, "native_windows_blocker",
                        functools.partial(platform_info.native_windows_blocker,
                                          osname="posix"))
    monkeypatch.setattr(qemu_tests, "docker_available",
                        lambda: (True, "docker is available."))
    monkeypatch.setattr(emulation, "_runner_devices", lambda *_a, **_k: None)
    monkeypatch.setattr(emulation, "_docker_running_names", lambda: None)
    gen = tmp_path / "gen"
    sess = gen / "out" / "sessions" / "20260810-101010-mesh"
    sess.mkdir(parents=True)
    for n in ("hugmesh-rpi5-arm64-pki-test-20260807T153808Z.img.xz",
              "hugmesh-x86-amd64-be-test-20260807T172418Z.img",
              "hugmesh-x86-amd64-fe-test-20260807T172419Z.img"):
        (sess / n).write_bytes(b"\0")
    (gen / "tests" / "qemu").mkdir(parents=True)
    w = wizard_mod.StudioWizard(str(gen))
    w.show()
    pick_mode(w, "meshemu")
    p = advance_to(w, wizard_mod.MeshEmulationPage)
    p.work_dir = os.path.join(str(gen), qemu_tests.DEFAULT_WORK_SUBDIR)
    yield p
    w.close()
    w.deleteLater()


def test_the_page_offers_the_running_devices_only(page):
    box = page.onions_box
    assert box.device_combo.count() == 0
    assert "No emulated device is running" in box.note.text()
    devdir = os.path.join(page.work_dir, "devices")
    os.makedirs(devdir)
    with open(os.path.join(devdir, "x86_frontend.json"), "w", encoding="utf-8") as fh:
        json.dump(dataclasses.asdict(_dev()), fh)
    page._refresh_reality()
    assert [box.device_combo.itemText(i) for i in range(box.device_combo.count())] \
        == ["x86/frontend"]
    assert box.read_btn.isEnabled()
