"""software_catalog: merging Portage + Flathub into one entry, the per-arch install options, and
that choosing a delivery fills the Desktop step's own spec."""
import os

import pytest

from hugmesh_studio.core import desktop_spec, flathub_catalog as fc, portage_catalog as pc
from hugmesh_studio.core import software_catalog as sc
from hugmesh_studio.core.config import ImageConfig

APPSTREAM = b"""<?xml version="1.0"?><components>
 <component type="desktop-application"><id>org.mozilla.firefox</id><name>Firefox</name>
  <summary>Fast web browser</summary><url type="homepage">https://www.mozilla.org/firefox/</url>
  <categories><category>Network</category></categories></component>
 <component type="desktop-application"><id>org.only.FlatApp</id><name>Flat App</name>
  <summary>Only on Flathub</summary><categories><category>Utility</category></categories></component>
</components>"""


def _cache(tree, cat, pf, **kv):
    d = os.path.join(tree, "metadata", "md5-cache", cat)
    os.makedirs(d, exist_ok=True)
    with open(os.path.join(d, pf), "w") as fh:
        for k, v in kv.items():
            fh.write(f"{k}={v}\n")


@pytest.fixture()
def dbs(tmp_path, monkeypatch):
    monkeypatch.setattr(pc, "catalog_dir", lambda: str(tmp_path))
    t = str(tmp_path / "gentoo")
    _cache(t, "www-client", "firefox-150.0", DESCRIPTION="Firefox web browser", HOMEPAGE="https://www.mozilla.org/firefox/",
           KEYWORDS="amd64 ~arm64", IUSE="wayland +dbus", SLOT="rapid")
    _cache(t, "www-client", "lynx-2.9.2", DESCRIPTION="Text web browser", KEYWORDS="amd64 arm64")
    _cache(t, "app-misc", "x86only-1.0", DESCRIPTION="amd64 only tool", KEYWORDS="amd64 -arm64")
    pc.build_index(t)
    fc.build_index({"x86_64": APPSTREAM, "aarch64": APPSTREAM.replace(b"org.only.FlatApp", b"org.arm.Other")})


def test_a_program_on_both_sides_is_one_entry_with_two_sources(dbs):
    es = sc.browse("firefox")
    assert len(es) == 1 and es[0].sources == ["native", "flatpak"]
    assert es[0].name == "Firefox" and es[0].native["cp"] == "www-client/firefox"
    assert es[0].flatpak["app_id"] == "org.mozilla.firefox"


def test_one_sided_entries_and_source_filter(dbs):
    keys = {e.key for e in sc.browse("")}
    assert {"cp:www-client/lynx", "fp:org.only.FlatApp", "cp:www-client/firefox"} <= keys
    assert all(e.sources == ["flatpak"] for e in sc.browse("", source="flatpak"))
    assert all("flatpak" not in e.sources for e in sc.browse("", source="native"))


def test_both_sides_sort_first(dbs):
    assert sc.browse("")[0].key == "cp:www-client/firefox"


def test_options_follow_the_image_arch(dbs):
    cfg = ImageConfig(); cfg.platform = "frite"            # arm64
    ff = sc.browse("firefox")[0]
    opts = {o["delivery"]: o for o in sc.options(ff, cfg)}
    assert opts["native"]["ok"] and opts["native"]["stability"] == "testing"
    flat = [e for e in sc.browse("flat app") if e.key == "fp:org.only.FlatApp"][0]
    fo = sc.options(flat, cfg)[0]
    assert not fo["ok"] and "aarch64" in fo["why"]                    # x86_64-only on Flathub
    x86 = sc.browse("x86only", source="native")[0]
    o = sc.options(x86, cfg)[0]
    assert not o["ok"] and "arm64" in o["why"]


def test_choosing_a_delivery_fills_the_desktop_spec(dbs):
    cfg = ImageConfig(); cfg.platform = "x86"
    ff = sc.browse("firefox")[0]
    assert sc.installed(cfg, ff) == []
    assert sc.add_to_spec(cfg, ff, "native") is True
    assert sc.add_to_spec(cfg, ff, "native") is False                 # not twice
    assert sc.add_to_spec(cfg, ff, "flatpak") is True
    assert sc.installed(cfg, ff) == ["native", "flatpak"]
    toks = {a.token() for a in desktop_spec.spec_of(cfg).apps}
    assert toks == {"www-client/firefox", "flathub:org.mozilla.firefox"}
    assert sc.remove_from_spec(cfg, ff, "native") is True
    assert sc.installed(cfg, ff) == ["flatpak"]


def test_to_app_refuses_a_delivery_the_entry_does_not_have(dbs):
    flat = [e for e in sc.browse("flat") if e.key == "fp:org.only.FlatApp"][0]
    with pytest.raises(ValueError):
        sc.to_app(flat, "native")


def test_missing_catalogs_just_contribute_nothing(tmp_path, monkeypatch):
    monkeypatch.setattr(pc, "catalog_dir", lambda: str(tmp_path / "none"))
    assert sc.browse("anything") == []
    st = sc.status()
    assert st["portage"]["present"] is False and st["flathub"]["present"] is False
