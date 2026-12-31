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
