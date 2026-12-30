"""The Discord bridge's setting on every Studio route (core/discord_bridge.py, hugmesh-generator#1669)."""
from __future__ import annotations

import os
import types
from types import SimpleNamespace

import pytest

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")

from hugmesh_studio.core import discord_bridge, local_mesh_bootstrap as lmb  # noqa: E402
from hugmesh_studio.core.config import Domain, ImageConfig                   # noqa: E402
from hugmesh_studio.core.local_mesh_bootstrap import LocalMeshBootstrap, LocalMeshBootstrapConfig  # noqa: E402
from hugmesh_studio.tui import brand_step                                    # noqa: E402
from hugmesh_studio.tui.superbrand_step import session_for                   # noqa: E402

GEN = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))


@pytest.fixture
def token(tmp_path):
    f = tmp_path / "my bot token"
    f.write_text("the-secret-value\n")
    return str(f)


def _env(cfg):
    return LocalMeshBootstrap(GEN, cfg)._stack_node()._build_env()


def test_off_by_default_and_a_shell_value_never_turns_it_on(monkeypatch):
    monkeypatch.setenv("DISCORD", "1")
    monkeypatch.setenv("DISCORD_BOT_TOKEN_FILE", "/x")
    env = _env(LocalMeshBootstrapConfig(social=True))
    assert "DISCORD" not in env and "DISCORD_BOT_TOKEN_FILE" not in env


def test_a_named_file_starts_the_bridge_and_the_token_stays_in_it(token):
    cfg = LocalMeshBootstrapConfig(social=True, discord_bot_token_file=token)
    env = _env(cfg)
    assert (env["DISCORD"], env["DISCORD_BOT_TOKEN_FILE"]) == ("1", token)
    assert not [p for p in LocalMeshBootstrap(GEN, cfg).validate() if "Discord" in p]
    assert "the-secret-value" not in "".join(map(str, env.values())) + str(cfg.to_dict())
    assert LocalMeshBootstrapConfig.from_dict(cfg.to_dict()).discord_bot_token_file == token
    assert LocalMeshBootstrapConfig.from_dict({}).discord_bot_token_file == ""


@pytest.mark.parametrize("path,social,why", [
    ("tok", True, "full path"), ("/no/such/file", True, "not there"), (None, False, "provide Matrix")])
def test_what_stops_the_start_is_said(token, path, social, why):
    cfg = LocalMeshBootstrapConfig(social=social, discord_bot_token_file=path or token)
    assert any("Discord bridge" in p and why in p for p in LocalMeshBootstrap(GEN, cfg).validate())


def test_an_empty_file_is_refused(tmp_path):
    (tmp_path / "e").write_text("")
    assert "is empty" in discord_bridge.problems(str(tmp_path / "e"), True)[0]


def test_the_command_line_takes_the_path(token, monkeypatch):
    seen = []
    real = lmb._cfg_from_args
    monkeypatch.setattr(lmb, "_cfg_from_args", lambda a: seen.append(real(a)) or seen[-1])
    lmb.main(["plan", "--generator-dir", GEN, "--social", "--discord-bot-token-file", token])
    assert seen and seen[0].discord_bot_token_file == token


def test_the_text_screen_sets_and_clears_it(token):
    cfg = LocalMeshBootstrapConfig(social=True, domains=({"name": "shop.example"},))
    view = brand_step.brand_view(session_for(SimpleNamespace(), "docker", cfg, GEN), "shop.example")
    assert "bridge off" in "\n".join(brand_step.people_lines(view))
    assert "not changed" in brand_step.feed_people(view, "discord /no/such/file")
    assert cfg.discord_bot_token_file == ""
    assert "on when the mesh starts" in brand_step.feed_people(view, f"discord {token}")
    assert cfg.discord_bot_token_file == token and token in "\n".join(brand_step.people_lines(view))
    assert "off" in brand_step.feed_people(view, "discord off") and cfg.discord_bot_token_file == ""


def test_the_text_screen_of_an_image_says_where_the_token_goes():
    cfg = ImageConfig()
    cfg.mode, cfg.domains = "mesh", [Domain(name="shop.example")]
    view = brand_step.brand_view(session_for(SimpleNamespace(), "image", cfg, GEN), "shop.example")
    assert brand_step.feed_people(view, "discord /x") == discord_bridge.IMAGE_NOTE


def test_the_window_carries_it_into_the_mesh_and_back(token, tmp_path, monkeypatch):
    pytest.importorskip("hugmesh_studio.gui.qt", reason="no Qt binding installed")
    from hugmesh_studio.gui.pages import localmesh
    from hugmesh_studio.gui.pages._discord_bridge_box import DiscordBridgeBox
    from hugmesh_studio.gui.qt import QtWidgets
    app = QtWidgets.QApplication.instance() or QtWidgets.QApplication(["hugmesh-studio-discord"])
    monkeypatch.setenv("HUGMESH_STUDIO_STATE_DIR", str(tmp_path / "state"))
    page = localmesh.LocalMeshPage(types.SimpleNamespace(generator_dir=GEN, localmesh_selected=True))
    page.mount_brand()
    box = page.domain_services.discord_bridge_box
    assert page.collect_bootstrap().discord_bot_token_file == "" and box.state.text() == "Off."
    box.set_value("/no/such/file")
    assert "not there" in box.state.text()
    box.set_value(token)
    assert box.state.text().startswith("On")
    cfg = LocalMeshBootstrapConfig.from_dict(page.collect_bootstrap().to_dict())
    box.set_value("")
    page.apply_bootstrap(cfg)
    assert box.value() == token
    image = DiscordBridgeBox("image")
    assert image.token_file is None and image.help.text() == discord_bridge.IMAGE_NOTE
    shots = os.environ.get("DISCORD_SHOTS")
    if shots:
        box.setParent(None)
        for b, name in ((box, "docker"), (image, "image")):
            b.resize(620, b.sizeHint().height())
            b.show()
            app.processEvents()
            b.grab().save(os.path.join(shots, name + ".png"))
    page.close()
