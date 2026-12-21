"""#774 — the two generator items left from hugmesh-host-shell#19's Web UI batch.

1. The header size reaches the local demo. The platform preview shows the captured
   host shell, whose header banner reads ``--sd-header-height`` (the chrome axis) and
   scales its margins from ``--hug-header-scale``; a config's header size must reach
   that frame as the token the banner reads.
2. ``ImageConfig.login_theme_css()`` composes the superbrand's shape and decoration
   (``login_style`` / ``login_decor``) the way ``brand_look.look_css`` does. Before
   this the two fields were validated and then dropped, so picking a style changed no
   delivered page.

(The third item, the stale Vanta note, was already corrected on main: theme.py's
BG_EFFECTS note names both consumers, and no doc says the loader lives only in
login-ui.)
"""
from __future__ import annotations

import html
import os

import pytest

from hugmesh_studio.core import brand_look, platform_preview, theme
from hugmesh_studio.core.config import ImageConfig

ASSETS = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                      "hugmesh_studio", "assets")


# ── 2. shape and decoration ──────────────────────────────────────────────────────────
@pytest.mark.parametrize("style,decor", [("", ""), (theme.DEFAULT_STYLE, ""),
                                         ("", theme.DEFAULT_DECOR),
                                         (theme.DEFAULT_STYLE, theme.DEFAULT_DECOR)])
def test_no_choice_and_the_shipped_choice_keep_the_old_bytes(style, decor):
    for base in ({}, {"login_primary_color": "#e91e63"},
                 {"login_theme_preset": "nord", "login_header_size": "compact"}):
        plain = ImageConfig(**base).login_theme_css()
        assert ImageConfig(login_style=style, login_decor=decor,
                           **base).login_theme_css() == plain, (style, decor, base)


def test_a_chosen_style_reaches_the_css_with_its_hug_twins():
    css = ImageConfig(login_primary_color="#e91e63", login_style="sharp").login_theme_css()
    for name, value in theme.style_tokens("sharp").items():
        assert f"{name}: {value};" in css, name
        assert f"--hug-{name[len('--sd-'):]}: {value};" in css, name
    # and a style alone, with no colour chosen, still emits its block
    alone = ImageConfig(login_style="glass").login_theme_css()
    assert "--sd-surface-blur: 10px;" in alone


def test_a_chosen_decoration_reaches_the_css():
    css = ImageConfig(login_decor="uwu").login_theme_css()
    assert "--sd-nav-suffix: ' UwU';" in css and "--hug-nav-suffix: ' UwU';" in css


@pytest.mark.parametrize("fields", [
    {"login_style": "sharp"},
    {"login_decor": "arrows"},
    {"login_style": "glass", "login_decor": "terminal", "login_theme_preset": "pride",
     "login_theme_mode": "light", "login_footer_hidden": True},
])
def test_the_config_and_its_look_compose_the_same_css(fields):
    cfg = ImageConfig(**fields)
    look = brand_look.look_from_cfg(cfg)
    look["style"] = cfg.login_style or theme.DEFAULT_STYLE
    look["decor"] = cfg.login_decor or theme.DEFAULT_DECOR
    assert brand_look.look_css(look) == cfg.login_theme_css()


# ── 1. the header size in the local demo ─────────────────────────────────────────────
def test_the_captured_shell_header_reads_the_height_token_and_the_scale_hook():
    with open(os.path.join(ASSETS, "shell-preview.html"), encoding="utf-8") as fh:
        asset = fh.read()
    assert "block-size: var(--sd-header-height, var(--hug-header-height" in asset
    assert "calc(var(--hug-header-scale, 1) *" in asset


@pytest.mark.parametrize("size", sorted(theme.CHROME_SIZES))
def test_a_header_size_reaches_the_shell_frame_of_the_platform_preview(size):
    css = ImageConfig(login_header_size=size).login_theme_css()
    token = f"--sd-header-height: {theme.CHROME_SIZES[size]};"
    assert token in css
    page = platform_preview.platform_preview_html(css)
    # the shell pane is an iframe srcdoc: its themed document travels escaped
    assert html.escape(token, quote=True) in page.split('id="pane-shell"', 1)[1]
