"""flathub_catalog: AppStream parsing, indexing, search, the refetch contract, and Portage<->Flatpak linking."""
import gzip
import io

import pytest

from hugmesh_studio.core import flathub_catalog as fc

XML = b"""<?xml version="1.0"?>
<components version="0.16">
 <component type="desktop-application">
  <id>org.mozilla.firefox</id><name>Firefox</name><summary>Fast web browser</summary>
  <description><p>Browse the web.</p><p>Private.</p></description>
  <developer_name>Mozilla</developer_name><project_license>MPL-2.0</project_license>
  <url type="homepage">https://www.mozilla.org/firefox/</url>
  <categories><category>Network</category><category>WebBrowser</category></categories>
  <screenshots><screenshot><image type="source">https://dl.flathub.org/shot1.png</image><caption>Main</caption></screenshot>
   <screenshot><image type="source">http://insecure/x.png</image></screenshot></screenshots>
  <icon type="remote">https://dl.flathub.org/icon.png</icon>
  <releases><release version="150.0" date="2026-11-01"/><release version="149.0" date="2026-10-01"/></releases>
  <bundle type="flatpak">app/org.mozilla.firefox/x86_64/stable</bundle>
 </component>
 <component type="desktop-application"><id>org.gimp.GIMP</id><name>GIMP</name><summary>Image editor</summary>
  <url type="homepage">https://www.gimp.org/</url><categories><category>Graphics</category></categories></component>
 <component type="runtime"><id>org.freedesktop.Platform</id><name>Platform</name></component>
</components>"""


@pytest.fixture()
def db(tmp_path):
    p = str(tmp_path / "f.sqlite")
    assert fc.build_index(XML, p) == 2     # the runtime is not an app
    return p


def test_parse_details(db):
    a = fc.info("org.mozilla.firefox", db)
    assert a["name"] == "Firefox" and a["developer"] == "Mozilla" and a["license"] == "MPL-2.0"
    assert a["latest"] == "150.0" and a["released"] == "2026-11-01"
    assert a["description"] == "Browse the web.\nPrivate."
    assert [s["url"] for s in a["screenshots"]] == ["https://dl.flathub.org/shot1.png"]   # http:// dropped
    assert a["icon"].startswith("https://") and a["ref"].startswith("app/org.mozilla.firefox")


def test_search_and_category(db):
    assert [a["app_id"] for a in fc.search("browser", db=db)] == ["org.mozilla.firefox"]
    assert [a["app_id"] for a in fc.search("", category="Graphics", db=db)] == ["org.gimp.GIMP"]
    assert fc.search("zzz", db=db) == []


def test_entity_declarations_are_refused():
    bad = b'<?xml version="1.0"?><!DOCTYPE x [<!ENTITY e "boom">]><components/>'
    with pytest.raises(ValueError, match="entity"):
        fc.parse_appstream(bad)


def test_link_needs_name_and_homepage_or_id(db):
    apps = fc.search("", db=db)
    ff = {"name": "firefox", "homepage": "https://www.mozilla.org/firefox/"}
    assert fc.link(ff, apps)["app_id"] == "org.mozilla.firefox"
    assert fc.link({"name": "gimp", "homepage": "https://www.gimp.org/"}, apps)["app_id"] == "org.gimp.GIMP"
    # name alone is not enough: same name, different homepage, id not ending in the package name
    game = [{"app_id": "com.example.GimpTheGame", "name": "Gimp", "homepage": "https://some-game.example/"}]
    assert fc.link({"name": "gimp", "homepage": "https://www.gimp.org/"}, game) is None


def test_refetch_https_only_and_gzip(tmp_path, monkeypatch):
    monkeypatch.setattr(fc.portage_catalog, "catalog_dir", lambda: str(tmp_path))
    with pytest.raises(ValueError, match="https"):
        fc.refetch(url="http://x/appstream.xml.gz")

    class R(io.BytesIO):
        def __enter__(self): return self
        def __exit__(self, *a): return False
    seen = []
    n = fc.refetch(seen.append, opener=lambda u: R(gzip.compress(XML)))
    assert n == 2 and seen[-1] == "==> Flathub: 2 apps indexed" and fc.status()["count"] == 2
    assert sum(1 for l in seen if l.startswith("==> Fetching")) == 2       # x86_64 and aarch64
    assert fc.info("org.mozilla.firefox")["arches"] == ["aarch64", "x86_64"]


def test_failed_fetch_keeps_the_old_index(tmp_path, monkeypatch):
    monkeypatch.setattr(fc.portage_catalog, "catalog_dir", lambda: str(tmp_path))
    fc.build_index(XML)

    def boom(u):
        raise OSError("offline")
    with pytest.raises(RuntimeError, match="previous catalog was kept"):
        fc.refetch(opener=boom)
    assert fc.status()["count"] == 2


def test_arches_record_which_feeds_an_app_is_in(tmp_path):
    arm_only = XML.replace(b"org.gimp.GIMP", b"org.arm.Only")
    db = str(tmp_path / "a.sqlite")
    fc.build_index({"x86_64": XML, "aarch64": arm_only}, db)
    assert fc.info("org.mozilla.firefox", db)["arches"] == ["aarch64", "x86_64"]
    assert fc.info("org.gimp.GIMP", db)["arches"] == ["x86_64"]
    assert fc.info("org.arm.Only", db)["arches"] == ["aarch64"]
