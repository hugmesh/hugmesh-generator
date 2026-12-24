"""Mochi and the palette-derived design kit: they render, follow light and dark palettes, ship
in the package data, and the credit is in the About box."""
import os
import subprocess
import sys
import tomllib

import pytest

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
pytest.importorskip("hugmesh_studio.gui.qt", reason="no Qt binding installed")

from hugmesh_studio.gui import mochi, theme_kit            # noqa: E402
from hugmesh_studio.gui import choice_icons                # noqa: E402
from hugmesh_studio.gui.choice_cards import ChoiceCard     # noqa: E402
from hugmesh_studio.gui.qt import QtGui, QtWidgets         # noqa: E402

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


@pytest.fixture(scope="module")
def app():
    return QtWidgets.QApplication.instance() or QtWidgets.QApplication([])


def _pal(window, text, base, highlight="#8e6ee6"):
    p = QtGui.QPalette()
    R = QtGui.QPalette.ColorRole
    for role, c in ((R.Window, window), (R.WindowText, text), (R.Base, base), (R.Highlight, highlight)):
        p.setColor(role, QtGui.QColor(c))
    return p


LIGHT = ("#f0f0f0", "#202020", "#ffffff")
DARK = ("#2d2d30", "#e6e6e6", "#1e1e20")


def test_mochi_asset_ships_and_renders(app):
    assert os.path.isfile(mochi.ASSET)
    assert mochi.available()
    pm = mochi.mochi_pixmap(96)
    assert not pm.isNull() and pm.width() == 96
    img = pm.toImage()
    assert any(img.pixelColor(x, y).alpha() > 0 for x in range(0, 96, 8) for y in range(0, 96, 8))


def test_mochi_pixmap_scales_with_device_ratio_and_is_cached(app):
    a = mochi.mochi_pixmap(64, 2.0)
    assert a.width() == 128 and a.devicePixelRatio() == 2.0
    # a second call hands back the same pixels, not a fresh render
    assert mochi.mochi_pixmap(64, 2.0).cacheKey() == a.cacheKey()


def test_mochi_in_package_data_and_credited():
    with open(os.path.join(HERE, "pyproject.toml"), "rb") as fh:
        data = tomllib.load(fh)["tool"]["setuptools"]["package-data"]
    assert "mochi/*" in data["hugmesh_studio.assets"]
    assert "CC BY 4.0" in mochi.CREDIT and "HugMesh contributors" in mochi.CREDIT
    assert os.path.isfile(os.path.join(HERE, "hugmesh_studio", "assets", "mochi", "CREDIT.md"))


def test_about_text_carries_the_credit(app):
    from hugmesh_studio.gui import wizard as wiz_mod
    txt = wiz_mod.StudioWizard._about_text(None)
    assert "HugMesh contributors" in txt and "CC BY 4.0" in txt


@pytest.mark.parametrize("colors", [LIGHT, DARK], ids=["light", "dark"])
def test_card_colours_follow_the_palette(colors):
    pal = _pal(*colors)
    fill, border = theme_kit.card_colors(pal)
    win = pal.color(QtGui.QPalette.ColorRole.Window)
    assert fill != win and border != fill
    # raised toward the base colour: lighter than the window on both themes' base direction
    assert (fill.lightness() >= win.lightness()) == (pal.color(QtGui.QPalette.ColorRole.Base).lightness() >= win.lightness())
    hfill, hborder = theme_kit.card_colors(pal, hover=True)
    assert hborder != border


@pytest.mark.parametrize("colors", [LIGHT, DARK], ids=["light", "dark"])
def test_link_and_muted_text_stay_readable(colors):
    pal = _pal(*colors)
    win = pal.color(QtGui.QPalette.ColorRole.Window)

    def lum(c):
        def ch(v):
            v /= 255
            return v / 12.92 if v <= 0.03928 else ((v + 0.055) / 1.055) ** 2.4
        return 0.2126 * ch(c.red()) + 0.7152 * ch(c.green()) + 0.0722 * ch(c.blue())

    def contrast(a, b):
        la, lb = sorted((lum(a), lum(b)), reverse=True)
        return (la + 0.05) / (lb + 0.05)
    assert contrast(theme_kit.link_color(pal), win) >= 3.0
    assert contrast(theme_kit.muted_color(pal), win) >= 4.5


def test_disclosure_is_closed_by_default_and_toggles(app):
    d = theme_kit.Disclosure("Advanced")
    assert not d.is_open() and d.body.isHidden()
    seen = []
    d.toggled.connect(seen.append)
    d.set_open(True)
    assert d.is_open() and not d.body.isHidden() and seen == [True]
    assert theme_kit.Disclosure("x", open_=True).is_open()


def test_card_and_header_paint_without_error(app):
    h = theme_kit.PageHeader("Title", "One line.", mochi.mochi_pixmap(40))
    h.resize(400, 80)
    assert not h.grab().isNull()


def _label_color(label):
    return QtGui.QColor(label.styleSheet().split("color:")[1].strip(" ;"))


@pytest.mark.parametrize("colors", [LIGHT, DARK], ids=["light", "dark"])
def test_card_secondary_text_reads_on_every_card_fill(app, colors):
    card = ChoiceCard("Title", "Description")
    card.setPalette(_pal(*colors))
    link = card.set_link("https://example.org", "example")
    for checked in (False, True):
        card.setChecked(checked)
        for label in (card._desc_label, link):
            assert choice_icons._contrast(_label_color(label), card._card_fill()) >= 4.5


def test_theme_switch_while_a_card_is_disabled_leaves_it_readable(app):
    card = ChoiceCard("Title", "Description")
    card.setPalette(_pal(*LIGHT))
    card.setEnabled(False)
    dark = _pal(*DARK)
    dark.setColor(QtGui.QPalette.ColorGroup.Disabled, QtGui.QPalette.ColorRole.WindowText,
                  QtGui.QColor("#808080"))
    card.setPalette(dark)
    card.setEnabled(True)
    assert choice_icons._contrast(_label_color(card._desc_label), card._card_fill()) >= 4.5


def test_a_missing_qtsvg_never_borrows_the_other_bindings():
    """PySide6 without QtSvg on a machine that also has PyQt6 (distributions split the module
    out): the placeholder is drawn, and PyQt6's renderer is not handed a PySide6 painter."""
    code = """
import sys, types
from hugmesh_studio.gui.qt import BINDING, QtWidgets
other = "PyQt6" if BINDING == "PySide6" else "PySide6"
sys.modules[BINDING + ".QtSvg"] = None               # importing it raises ImportError
fake = types.ModuleType(other); fake.QtSvg = types.ModuleType(other + ".QtSvg")
sys.modules[other] = fake; sys.modules[other + ".QtSvg"] = fake.QtSvg
app = QtWidgets.QApplication([])
from hugmesh_studio.gui import mochi
assert mochi.QtSvg is None, mochi.QtSvg
assert not mochi.available()
assert mochi.MochiLabel(112).pixmap().width() == 112
"""
    r = subprocess.run([sys.executable, "-c", code], cwd=HERE, capture_output=True, text=True,
                       env={**os.environ, "QT_QPA_PLATFORM": "offscreen"}, timeout=120)
    assert r.returncode == 0, r.stderr
