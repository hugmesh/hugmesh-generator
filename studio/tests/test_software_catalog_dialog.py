"""The Discover-style dialog: empty state before a fetch, results and details after, one button
per install way (disabled with the reason when the arch cannot take it), choosing edits a COPY of
the Desktop spec, and nothing is fetched unless a Refetch button is pressed."""
import os

import pytest

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
pytest.importorskip("hugmesh_studio.gui.qt", reason="no Qt binding installed")

from hugmesh_studio.core import desktop_spec, flathub_catalog as fc, portage_catalog as pc   # noqa: E402
from hugmesh_studio.core.config import ImageConfig                                              # noqa: E402
from hugmesh_studio.gui.pages.software_catalog_dialog import SoftwareCatalogDialog              # noqa: E402
from hugmesh_studio.gui.qt import QtWidgets                                                     # noqa: E402

APPSTREAM = b"""<?xml version="1.0"?><components>
 <component type="desktop-application"><id>org.mozilla.firefox</id><name>Firefox</name>
  <summary>Fast web browser</summary><developer_name>Mozilla</developer_name>
  <url type="homepage">https://www.mozilla.org/firefox/</url><project_license>MPL-2.0</project_license>
  <categories><category>Network</category></categories>
  <screenshots><screenshot><image type="source">https://dl.flathub.org/s.png</image></screenshot></screenshots></component>
 <component type="desktop-application"><id>org.only.FlatApp</id><name>Flat App</name><summary>x86 only</summary></component>
</components>"""


@pytest.fixture(scope="module")
def app():
    return QtWidgets.QApplication.instance() or QtWidgets.QApplication([])


def _cache(tree, cat, pf, **kv):
    d = os.path.join(tree, "metadata", "md5-cache", cat)
    os.makedirs(d, exist_ok=True)
    with open(os.path.join(d, pf), "w") as fh:
        for k, v in kv.items():
            fh.write(f"{k}={v}\n")


@pytest.fixture()
def fetched(tmp_path, monkeypatch):
    monkeypatch.setattr(pc, "catalog_dir", lambda: str(tmp_path))
    t = str(tmp_path / "gentoo")
    _cache(t, "www-client", "firefox-150.0", DESCRIPTION="Firefox web browser", HOMEPAGE="https://www.mozilla.org/firefox/",
           KEYWORDS="amd64 ~arm64", IUSE="wayland +dbus", SLOT="rapid")
    _cache(t, "www-client", "lynx-2.9.2", DESCRIPTION="Text web browser", KEYWORDS="amd64 arm64")
    pc.build_index(t)
    fc.build_index({"x86_64": APPSTREAM, "aarch64": APPSTREAM.replace(b"org.only.FlatApp", b"org.arm.Other")})


def _dlg(platform="x86", spec=None):
    cfg = ImageConfig(); cfg.platform = platform
    return SoftwareCatalogDialog(spec or desktop_spec.DesktopSpec(), cfg)


def test_before_any_fetch_it_says_so_and_fetches_nothing(app, tmp_path, monkeypatch):
    monkeypatch.setattr(pc, "catalog_dir", lambda: str(tmp_path / "empty"))
    monkeypatch.setattr(pc, "sync", lambda *a, **k: pytest.fail("fetched without a button press"))
    monkeypatch.setattr(fc, "refetch", lambda *a, **k: pytest.fail("fetched without a button press"))
    d = _dlg()
    assert "not been fetched" in d.empty_text.text()
    assert d.stack.currentWidget() is d.empty


def test_results_and_a_two_way_entry(app, fetched):
    d = _dlg()
    names = [e.name for e in d.entries]
    assert "Firefox" in names and "lynx" in names
    d.search.setText("firefox"); d.refresh()
    assert [e.name for e in d.entries] == ["Firefox"]
    assert set(d.option_buttons) == {"native", "flatpak"}
    assert "Portage: 2 packages" in d.status.text() and "Flathub: 2 apps" in d.status.text()


def test_choosing_edits_a_copy_of_the_spec(app, fetched):
    base = desktop_spec.DesktopSpec()
    d = _dlg(spec=base)
    d.search.setText("firefox"); d.refresh()
    d.option_buttons["native"].click()
    d.option_buttons["flatpak"].click()
    assert {a.token() for a in d.spec.apps} == {"www-client/firefox", "flathub:org.mozilla.firefox"}
    assert base.apps == []                                            # the caller's spec is untouched
    assert d.option_buttons["native"].text().startswith("Remove")
    d.option_buttons["native"].click()
    assert {a.token() for a in d.spec.apps} == {"flathub:org.mozilla.firefox"}


def test_a_way_the_arch_cannot_take_is_disabled_with_the_reason(app, fetched):
    d = _dlg(platform="frite")                                        # arm64
    d.search.setText("flat app"); d.refresh()
    assert not d.option_buttons["flatpak"].isEnabled()
    assert "aarch64" in d.option_buttons["flatpak"].toolTip()
    d.search.setText("firefox"); d.refresh()
    assert d.option_buttons["native"].isEnabled()                     # testing on arm64: allowed, with a note
    assert "accept_keywords" in d.option_buttons["native"].toolTip()


def test_details_show_license_developer_use_flags_and_screenshots_note(app, fetched):
    d = _dlg()
    d.search.setText("firefox"); d.refresh()
    text = " ".join(w.text() for w in d.detail_host.findChildren(QtWidgets.QLabel))
    for needle in ("MPL-2.0", "Mozilla", "USE flags", "dbus", "1 on its Flathub page"):
        assert needle in text, needle


def test_the_desktop_page_has_the_browse_button(app):
    from hugmesh_studio.gui.pages import desktop
    src = open(desktop.__file__, encoding="utf-8").read()
    assert "Browse all software" in src and "_browse_catalog" in src
