"""The offline wiki reader's switch on a Docker mesh (core/wiki_offline.py, hugmesh-generator#1607): on by default."""
from __future__ import annotations

import os
import types
from types import SimpleNamespace

import pytest

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")

from hugmesh_studio.core import local_mesh_bootstrap as lmb, wiki_offline        # noqa: E402
from hugmesh_studio.core.config import Domain, ImageConfig                       # noqa: E402
from hugmesh_studio.core.local_mesh_bootstrap import LocalMeshBootstrap, LocalMeshBootstrapConfig  # noqa: E402
from hugmesh_studio.tui import brand_step                                        # noqa: E402
from hugmesh_studio.tui.superbrand_step import session_for                       # noqa: E402

GEN = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))


def _env(cfg):
    return LocalMeshBootstrap(GEN, cfg)._stack_node()._build_env()


def test_on_by_default_and_for_every_older_record(monkeypatch):
    monkeypatch.setenv("WIKI_OFFLINE", "0")          # the operator's shell does not decide it
    assert _env(LocalMeshBootstrapConfig())["WIKI_OFFLINE"] == "1"
    assert LocalMeshBootstrapConfig.from_dict({}).wiki_offline is True


def test_off_reaches_make_and_survives_the_record(monkeypatch):
    monkeypatch.setenv("WIKI_OFFLINE", "1")
    cfg = LocalMeshBootstrapConfig(wiki_offline=False)
    assert _env(cfg)["WIKI_OFFLINE"] == "0"
    assert LocalMeshBootstrapConfig.from_dict(cfg.to_dict()).wiki_offline is False


def test_the_plan_says_which():
    on = LocalMeshBootstrap(GEN, LocalMeshBootstrapConfig()).plan()
    off = LocalMeshBootstrap(GEN, LocalMeshBootstrapConfig(wiki_offline=False)).plan()
    assert "offline reader on (/wiki/offline/)" in on and "offline reader off" in off


def test_the_command_line_turns_it_off(monkeypatch):
    seen = []
    real = lmb._cfg_from_args
    monkeypatch.setattr(lmb, "_cfg_from_args", lambda a: seen.append(real(a)) or seen[-1])
    lmb.main(["plan", "--generator-dir", GEN])
    lmb.main(["plan", "--generator-dir", GEN, "--no-wiki-offline"])
    assert [c.wiki_offline for c in seen] == [True, False]


def test_the_text_screen_sets_it():
    cfg = LocalMeshBootstrapConfig(domains=({"name": "shop.example"},))
    view = brand_step.brand_view(session_for(SimpleNamespace(), "docker", cfg, GEN), "shop.example")
    assert "offline reader on" in "\n".join(brand_step.people_lines(view))
    assert "off" in brand_step.feed_people(view, "offline-wiki off") and cfg.wiki_offline is False
    assert "offline reader off" in "\n".join(brand_step.people_lines(view))
    assert "on" in brand_step.feed_people(view, "offline-wiki on") and cfg.wiki_offline is True
    assert wiki_offline.HOW in brand_step.feed_people(view, "offline-wiki")


def test_an_image_has_no_such_setting_yet():
    cfg = ImageConfig()
    cfg.mode, cfg.domains = "mesh", [Domain(name="shop.example")]
    view = brand_step.brand_view(session_for(SimpleNamespace(), "image", cfg, GEN), "shop.example")
    assert "Docker mesh setting" in brand_step.feed_people(view, "offline-wiki off")
    assert "offline reader" not in "\n".join(brand_step.people_lines(view))


def test_the_window_carries_it_into_the_mesh_and_back(tmp_path, monkeypatch):
    pytest.importorskip("hugmesh_studio.gui.qt", reason="no Qt binding installed")
    from hugmesh_studio.gui.pages import localmesh
    from hugmesh_studio.gui.qt import QtWidgets
    app = QtWidgets.QApplication.instance() or QtWidgets.QApplication(["hugmesh-studio-wiki-offline"])
    monkeypatch.setenv("HUGMESH_STUDIO_STATE_DIR", str(tmp_path / "state"))
    page = localmesh.LocalMeshPage(types.SimpleNamespace(generator_dir=GEN, localmesh_selected=True))
    page.mount_brand()
    box = page.domain_services.wiki_offline_box
    assert box.check.isChecked() and page.collect_bootstrap().wiki_offline is True
    # the box is really on the Docker Domain services step, with a check box one can see and click
    page.resize(1280, 860)
    page.show()
    app.processEvents()
    assert box.isVisible() and box.check.isVisible()
    assert box.check.width() > 100 and box.check.height() >= 16 and box.help.height() > 20
    page.hide()
    box.set_value(False)
    cfg = LocalMeshBootstrapConfig.from_dict(page.collect_bootstrap().to_dict())
    assert cfg.wiki_offline is False
    box.set_value(True)
    page.apply_bootstrap(cfg)
    assert box.value() is False
    shots = os.environ.get("WIKI_OFFLINE_SHOTS")
    if shots:
        box.setParent(None)
        box.resize(620, box.sizeHint().height())
        box.show()
        app.processEvents()
        box.grab().save(os.path.join(shots, "docker.png"))
    page.close()


# ── #1607 item 4: the mesh's default schedule and the snapshots volume's size cap ──────────────────────────

def test_the_settings_default_to_the_old_schedule_and_a_5_gib_cap(monkeypatch):
    for k in ("WIKI_OFFLINE_HOUR", "WIKI_OFFLINE_KEEP", "WIKI_OFFLINE_MAX_BYTES"):
        monkeypatch.setenv(k, "9")                     # the operator's shell does not decide them
    env = _env(LocalMeshBootstrapConfig())
    assert (env["WIKI_OFFLINE_HOUR"], env["WIKI_OFFLINE_KEEP"], env["WIKI_OFFLINE_MAX_BYTES"]) == \
        ("3", "3", str(5 * 1024 ** 3))
    old = LocalMeshBootstrapConfig.from_dict({})
    assert (old.wiki_offline_hour, old.wiki_offline_keep, old.wiki_offline_cap_gb) == (3, 3, 5)


def test_the_settings_reach_make_and_survive_the_record():
    cfg = LocalMeshBootstrapConfig(wiki_offline_hour=22, wiki_offline_keep=5, wiki_offline_cap_gb=0)
    env = _env(cfg)
    assert (env["WIKI_OFFLINE_HOUR"], env["WIKI_OFFLINE_KEEP"], env["WIKI_OFFLINE_MAX_BYTES"]) == ("22", "5", "0")
    back = LocalMeshBootstrapConfig.from_dict(cfg.to_dict())
    assert (back.wiki_offline_hour, back.wiki_offline_keep, back.wiki_offline_cap_gb) == (22, 5, 0)


@pytest.mark.parametrize("junk", [None, "lots", -1, 24, 11, 2048, True, 3.5, [], {}])
def test_a_hand_edited_record_loads_junk_as_the_defaults(junk):
    cfg = LocalMeshBootstrapConfig.from_dict({"wiki_offline_hour": junk, "wiki_offline_keep": junk,
                                              "wiki_offline_cap_gb": junk})
    hour, keep, cap = cfg.wiki_offline_hour, cfg.wiki_offline_keep, cfg.wiki_offline_cap_gb
    assert hour in range(0, 24) and keep in range(1, 11) and cap in range(0, 1025)
    if junk not in (-1, 24, 11, 2048):                # a number in one range may be fine in another
        assert (hour, keep, cap) == (3, 3, 5)
    assert wiki_offline.clean_hour(24) == 3 and wiki_offline.clean_keep(11) == 3 and wiki_offline.clean_cap_gb(2048) == 5
    assert wiki_offline.clean_hour("7") == 7 and wiki_offline.clean_cap_gb(0) == 0


def test_the_plan_says_the_schedule_and_the_cap():
    plan = LocalMeshBootstrap(GEN, LocalMeshBootstrapConfig(wiki_offline_hour=22, wiki_offline_keep=1,
                                                            wiki_offline_cap_gb=0)).plan()
    assert "rebuilt nightly at 22:00 UTC, keeps 1 snapshot, no size cap" in plan
    assert "at most 5 GiB" in LocalMeshBootstrap(GEN, LocalMeshBootstrapConfig()).plan()


def test_the_command_line_sets_them_and_refuses_out_of_range(monkeypatch, capsys):
    seen = []
    real = lmb._cfg_from_args
    monkeypatch.setattr(lmb, "_cfg_from_args", lambda a: seen.append(real(a)) or seen[-1])
    lmb.main(["plan", "--generator-dir", GEN, "--wiki-offline-hour", "22", "--wiki-offline-keep", "5",
              "--wiki-offline-cap-gb", "0"])
    assert (seen[-1].wiki_offline_hour, seen[-1].wiki_offline_keep, seen[-1].wiki_offline_cap_gb) == (22, 5, 0)
    for flag, bad in (("--wiki-offline-hour", "24"), ("--wiki-offline-keep", "0"), ("--wiki-offline-cap-gb", "x")):
        with pytest.raises(SystemExit):
            lmb.main(["plan", "--generator-dir", GEN, flag, bad])
    assert "is not" in capsys.readouterr().err


def test_the_text_screen_sets_the_schedule_and_the_cap():
    cfg = LocalMeshBootstrapConfig(domains=({"name": "shop.example"},))
    view = brand_step.brand_view(session_for(SimpleNamespace(), "docker", cfg, GEN), "shop.example")
    assert "22:00 UTC" in brand_step.feed_people(view, "offline-wiki hour 22") and cfg.wiki_offline_hour == 22
    assert "keeps 5" in brand_step.feed_people(view, "offline-wiki keep 5") and cfg.wiki_offline_keep == 5
    assert "no size cap" in brand_step.feed_people(view, "offline-wiki cap 0") and cfg.wiki_offline_cap_gb == 0
    assert "from 0 to 23" in brand_step.feed_people(view, "offline-wiki hour 25") and cfg.wiki_offline_hour == 22
    assert "from 1 to 10" in brand_step.feed_people(view, "offline-wiki keep x") and cfg.wiki_offline_keep == 5
    assert "Say " in brand_step.feed_people(view, "offline-wiki sometimes")
    assert "rebuilt nightly at 22:00 UTC" in "\n".join(brand_step.people_lines(view))
    assert wiki_offline.SCHEDULE_HOW in brand_step.feed_people(view, "offline-wiki")


def test_the_local_hour_line_uses_the_computers_offset(monkeypatch):
    pytest.importorskip("hugmesh_studio.gui.qt", reason="no Qt binding installed")
    import datetime as dt
    import time
    from hugmesh_studio.gui.pages import _wiki_offline_box as wob
    monkeypatch.setenv("TZ", "America/Los_Angeles")
    if hasattr(time, "tzset"):
        time.tzset()
    try:
        assert wob.local_hour_text(3, dt.datetime(2027, 1, 1, 12, tzinfo=dt.timezone.utc)) == \
            "03:00 UTC is 19:00 on this computer"
    finally:
        monkeypatch.delenv("TZ")
        if hasattr(time, "tzset"):
            time.tzset()


def test_the_window_carries_the_schedule_and_the_cap_into_the_mesh_and_back(tmp_path, monkeypatch):
    pytest.importorskip("hugmesh_studio.gui.qt", reason="no Qt binding installed")
    from hugmesh_studio.gui.pages import localmesh
    from hugmesh_studio.gui.qt import QtWidgets
    app = QtWidgets.QApplication.instance() or QtWidgets.QApplication(["hugmesh-studio-wiki-offline"])
    monkeypatch.setenv("HUGMESH_STUDIO_STATE_DIR", str(tmp_path / "state"))
    page = localmesh.LocalMeshPage(types.SimpleNamespace(generator_dir=GEN, localmesh_selected=True))
    page.mount_brand()
    box = page.domain_services.wiki_offline_box
    got = page.collect_bootstrap()
    assert (got.wiki_offline_hour, got.wiki_offline_keep, got.wiki_offline_cap_gb) == (3, 3, 5)
    # the three controls are on the Docker Domain services step, where one can see and use them
    page.resize(1280, 860)
    page.show()
    app.processEvents()
    for w in (box.hour, box.keep, box.cap):
        assert w.isVisible() and w.isEnabled() and w.width() >= 60 and w.height() >= 16, w.objectName()
    assert box.hour_local.isVisible() and "UTC is" in box.hour_local.text()
    # number boxes at their own size, not stretched across the window like text fields
    assert box.keep.width() < box.width() // 3 and box.cap.width() < box.width() // 3
    assert box.schedule_help.isVisible() and box.cap_help.isVisible() and box.cap_help.height() >= 12
    # each control sits inside the box and none overlaps another
    rects = [w.geometry().translated(w.parentWidget().mapTo(box, w.parentWidget().rect().topLeft()))
             for w in (box.check, box.hour, box.keep, box.cap)]
    for i, a in enumerate(rects):
        assert box.rect().contains(a), a
        for b in rects[i + 1:]:
            assert not a.intersects(b), (a, b)
    # off greys them out, on brings them back
    box.set_value(False)
    app.processEvents()
    assert not box.hour.isEnabled() and not box.cap.isEnabled()
    box.set_value(True)
    page.hide()
    box.hour.setValue(22)
    box.keep.setValue(6)
    box.cap.setValue(0)
    assert box.cap.text() == "no cap"
    cfg = LocalMeshBootstrapConfig.from_dict(page.collect_bootstrap().to_dict())
    assert (cfg.wiki_offline_hour, cfg.wiki_offline_keep, cfg.wiki_offline_cap_gb) == (22, 6, 0)
    box.set_settings(3, 3, 5)
    page.apply_bootstrap(cfg)
    assert box.settings() == {"wiki_offline_hour": 22, "wiki_offline_keep": 6, "wiki_offline_cap_gb": 0}
    shots = os.environ.get("WIKI_OFFLINE_SHOTS")
    if shots:
        page.resize(1280, 860)
        page.show()
        box.cap.setValue(5)
        app.processEvents()
        box.grab().save(os.path.join(shots, "box.png"))
    page.close()
