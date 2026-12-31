"""A domain's browser tab icon in the Studio (hugmesh-generator#1587, phase 4).

What is pinned here:

* the rules are the admin service's (hugmesh-admin-bff-api FaviconSniffer), case for case:
  PNG, ICO, GIF and WebP read from the bytes, square, 16 to 512 pixels, at most 64 KiB,
  SVG and other markup refused by name, damaged files refused;
* the stored shape is a data: URI whose type is the one the bytes are;
* ``Domain.favicon`` and the own domain's ``cluster_favicon`` are OMIT-WHEN-EMPTY in the
  saved config and in both mesh manifests, round-trip when set, and junk fails loudly at
  the strict load while the lenient record loader drops it;
* the text screen's ``fi`` command and the window's Tab icon group write the same fields,
  for an added domain and for the mesh's own;
* the window's group is on the page, readable, and shows the picked icon (a picture of it
  is written when HUGMESH_SHOT_DIR is set, for a person to look at).

The GUI half skips without a Qt binding; nothing here calls ``.exec()``.
"""
from __future__ import annotations

import base64
import os

import pytest

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")

import _favicon_files as files                                          # noqa: E402
from hugmesh_studio.core import favicon                                 # noqa: E402
from hugmesh_studio.core.config import (                                # noqa: E402
    Domain, ImageConfig, domain_from_record_row)
from hugmesh_studio.core.worklist_driver import WorklistDriver          # noqa: E402

STUDIO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
GENERATOR_DIR = os.path.dirname(STUDIO_ROOT)

PNG32 = files.png(32)
ICON = files.data_uri(PNG32)


# ── the rules: admin-bff FaviconSnifferTest, case for case ────────────────────────────
@pytest.mark.parametrize("data,kind,side", [
    (files.png(16), "png", 16),
    (files.png(512), "png", 512),
    (files.gif(48), "gif", 48),
    (files.ico(16, 256), "ico", 256),            # the largest picture; a 0 byte means 256
    (files.webp_lossless(100), "webp", 100),
])
def test_accepted_kinds_are_read_from_the_bytes(data, kind, side):
    icon = favicon.check(data, filename="named-wrong.txt")
    assert (icon.kind, icon.width, icon.height) == (kind, side, side)
    assert icon.mime == favicon.TYPES[kind]


@pytest.mark.parametrize("text", [
    '<svg xmlns="http://www.w3.org/2000/svg"><script>alert(1)</script></svg>',
    '<?xml version="1.0"?><svg/>',
    "\n\t  <svg/>",
    "\ufeff<svg/>",
    "<!DOCTYPE html><html></html>",
])
def test_svg_and_other_markup_is_refused_by_name(text):
    with pytest.raises(favicon.FaviconRefused, match="SVG"):
        favicon.check(text.encode("utf-8"))


@pytest.mark.parametrize("data,why", [
    (b"", "empty"),
    (b"hello, not an image", "not a PNG, ICO, GIF or WebP"),
    (b"BM\0\0\0\0\0\0", "not a PNG, ICO, GIF or WebP"),
    (files.png(15), "16 to 512"),
    (files.png(513), "16 to 512"),
    (files.webp_lossless(1024), "16 to 512"),
    (files.png(32, 16), "square"),
    (files.gif(16, 32), "square"),
    (files.png(32)[:20], "damaged"),
])
def test_refusals_say_why(data, why):
    with pytest.raises(favicon.FaviconRefused, match=why):
        favicon.check(data)


def test_a_cursor_is_not_an_icon():
    cur = bytearray(files.ico(32))
    cur[2] = 2
    with pytest.raises(favicon.FaviconRefused, match="not a PNG"):
        favicon.check(bytes(cur))


def test_damaged_icos_are_refused():
    far = bytearray(files.ico(32))
    far[6 + 12] = 0xFF                           # the data offset far past the end
    none = bytearray(files.ico(32))
    none[4] = 0                                  # no pictures listed
    for b in (far, none):
        with pytest.raises(favicon.FaviconRefused, match="damaged"):
            favicon.check(bytes(b))


def test_an_ico_with_one_picture_out_of_range_is_refused():
    with pytest.raises(favicon.FaviconRefused, match="16 to 512"):
        favicon.check(files.ico(32, 8))


def test_sixty_four_kib_is_the_limit():
    base = files.png(64)
    assert favicon.check(base + b"\0" * (favicon.MAX_BYTES - len(base))).width == 64
    with pytest.raises(favicon.FaviconRefused, match="65,536"):
        favicon.check(base + b"\0" * (favicon.MAX_BYTES + 1 - len(base)))


def test_the_limits_are_the_admin_services():
    assert (favicon.MAX_BYTES, favicon.MIN_PX, favicon.MAX_PX) == (65536, 16, 512)
    assert favicon.TYPES == {"png": "image/png", "ico": "image/x-icon",
                             "gif": "image/gif", "webp": "image/webp"}


# ── the stored shape ───────────────────────────────────────────────────────────────────
def test_stored_value_is_a_data_uri_of_its_own_type():
    value = favicon.value_of(PNG32, favicon.check(PNG32))
    assert value == ICON and favicon.problem(value) == ""
    assert favicon.decode(value) == (PNG32, "image/png")
    assert favicon.summary(value) == f"A PNG, 32x32 pixels, {len(PNG32):,} bytes"
    assert favicon.summary("") == favicon.NONE_TEXT


@pytest.mark.parametrize("bad,why", [
    (files.data_uri(PNG32, "image/gif"), "says image/gif"),
    (files.data_uri(PNG32, "image/svg+xml"), "type must be one of"),
    ("data:image/png;base64,@@@", "not valid base64"),
    ("icons/icon.png", "data: URI"),
    (files.data_uri(b"<svg/>"), "SVG"),
    (7, "data: URI"),
])
def test_problem_names_what_is_wrong(bad, why):
    assert why in favicon.problem(bad)
    assert favicon.clean(bad) == ""


def test_load_file_reads_the_bytes_not_the_name(tmp_path):
    p = tmp_path / "icon.svg"                    # a PNG with a misleading name
    p.write_bytes(PNG32)
    value, line = favicon.load_file(str(p))
    assert value == ICON and "a PNG, 32x32" in line
    s = tmp_path / "icon.png"
    s.write_bytes(b"<svg/>")
    value, line = favicon.load_file(str(s))
    assert value == "" and "SVG" in line
    value, line = favicon.load_file(str(tmp_path / "missing.png"))
    assert value == "" and "Could not read missing.png" in line


# ── the saved config and both manifests ────────────────────────────────────────────────
def _cfg(**kw):
    return ImageConfig(platform="x86", role="backend", cluster_domain="mesh.example", **kw)


def test_empty_by_default_and_absent_everywhere():
    c = _cfg(domains=[Domain(name="acme.example")])
    assert c.domains[0].favicon == "" and c.cluster_favicon == ""
    assert "cluster_favicon" not in c.to_dict()
    assert "favicon" not in c.to_dict()["domains"][0]
    m = c.mesh_manifest()
    assert "cluster_favicon" not in m and "favicon" not in m["domains"][0]


def test_set_icons_are_written_and_reloaded():
    c = _cfg(domains=[Domain(name="acme.example", favicon=ICON)], cluster_favicon=ICON)
    d = c.to_dict()
    assert d["domains"][0]["favicon"] == ICON and d["cluster_favicon"] == ICON
    back = ImageConfig.from_dict(d)
    assert back.domains[0].favicon == ICON and back.cluster_favicon == ICON
    m = c.mesh_manifest()
    assert m["domains"][0]["favicon"] == ICON and m["cluster_favicon"] == ICON


def test_the_worklist_manifest_carries_the_icons(tmp_path):
    from hugmesh_studio.core.platform_info import HostInfo
    from hugmesh_studio.core.worklist import WorklistConfig, WorklistEntry
    host = HostInfo(os="linux", is_gentoo=True, has_docker=True, has_bash=True,
                    has_kvm=False, is_root=True, builder_image="hugmesh-builder")

    def v2(**kw):
        base = ImageConfig(mode="mesh", role="omnibus", platform="x86", brand="acme",
                           brand_title="Acme", org="Acme-Inc", cluster_domain="mesh.example",
                           output_dir=str(tmp_path / "out"), **kw)
        wl = WorklistConfig(base=base, entries=[WorklistEntry(role="pki", platform="x86")])
        return WorklistDriver(str(tmp_path), wl, host=host).manifest_v2()

    m = v2(cluster_favicon=ICON, domains=[Domain(name="acme.example", favicon=ICON)])
    assert m["cluster_favicon"] == ICON and m["domains"][0]["favicon"] == ICON
    m = v2(domains=[Domain(name="acme.example")])
    assert "cluster_favicon" not in m and "favicon" not in m["domains"][0]


@pytest.mark.parametrize("bad", [files.data_uri(b"<svg/>"), "icon.png",
                                 files.data_uri(PNG32, "image/gif"), files.data_uri(files.png(8))])
def test_junk_fails_loudly_at_the_strict_load(bad):
    d = _cfg(domains=[Domain(name="acme.example")]).to_dict()
    d["domains"][0]["favicon"] = bad
    with pytest.raises(ValueError, match="'acme.example': favicon"):
        ImageConfig.from_dict(d)
    d = _cfg().to_dict()
    d["cluster_favicon"] = bad
    with pytest.raises(ValueError, match="cluster_favicon"):
        ImageConfig.from_dict(d)


@pytest.mark.parametrize("empty", [None, ""])
def test_absent_null_and_empty_are_none(empty):
    d = _cfg(domains=[Domain(name="acme.example")]).to_dict()
    d["domains"][0]["favicon"] = empty
    d["cluster_favicon"] = empty
    back = ImageConfig.from_dict(d)
    assert back.domains[0].favicon == "" and back.cluster_favicon == ""


def test_the_lenient_record_loader_drops_a_bad_icon_and_keeps_a_good_one():
    assert domain_from_record_row({"name": "a.example", "favicon": "junk"}).favicon == ""
    assert domain_from_record_row({"name": "a.example", "favicon": ICON}).favicon == ICON


# ── the text screen ────────────────────────────────────────────────────────────────────
def test_apply_command_sets_keeps_and_removes(tmp_path):
    good = tmp_path / "Icon.PNG"
    good.write_bytes(PNG32)
    bad = tmp_path / "big.png"
    bad.write_bytes(files.png(600))
    value, line = favicon.apply_command("", str(good))
    assert value == ICON and line.startswith("Tab icon -> Icon.PNG: a PNG")
    kept, line = favicon.apply_command(value, str(bad))
    assert kept == ICON and "not changed" in line and "16 to 512" in line
    assert favicon.apply_command(ICON, "")[0] == ICON
    assert favicon.apply_command(ICON, "off") == ("", f"Tab icon -> {favicon.NONE_TEXT}")


@pytest.fixture
def _isolated_state_dir(tmp_path, monkeypatch):
    monkeypatch.setenv("HUGMESH_STUDIO_STATE_DIR", str(tmp_path / "state"))


def _tui_at_services(**dom):
    from hugmesh_studio.tui import journey
    j = journey.Journey(".")
    for line in ("", "3", "", "1", "", "", "", ""):
        j.feed(line)
    assert j.slug == "domains_choice"
    j.feed("y")
    j.cfg.domains = [Domain(name="chat.example.org", optional_services=["akkoma"], **dom)]
    while j.slug != "domain_services":
        j.feed("")
    return j


def test_tui_fi_command_writes_the_own_domain_and_an_added_one(_isolated_state_dir, tmp_path):
    from hugmesh_studio.tui import domain_services_step
    p = tmp_path / "icon.png"
    p.write_bytes(PNG32)
    j = _tui_at_services()
    own = j.screen().current(j)
    assert own.name == j.cfg.cluster_domain
    _headers, rows = domain_services_step.front_door_table(own, own=True)
    assert rows[-1][:3] == ["fi", "-", "Tab icon"]
    j.feed(f"fi {p}")
    assert j.cfg.cluster_favicon == ICON and "a PNG, 32x32" in j.status
    j.feed("n")
    added = j.screen().current(j)
    assert added.name == "chat.example.org"
    j.feed(f"fi {p}")
    assert j.cfg.domains[0].favicon == ICON
    _headers, rows = domain_services_step.front_door_table(added)
    assert rows[-1][1] == "on" and "Now: A PNG, 32x32" in rows[-1][4]
    j.feed("fi off")
    assert j.cfg.domains[0].favicon == "" and j.cfg.cluster_favicon == ICON
    assert "fi PATH|off=the tab icon" in "\n".join(j.screen().lines(j))


# ── the window ─────────────────────────────────────────────────────────────────────────
def _qt():
    return pytest.importorskip("hugmesh_studio.gui.qt",
                               reason="no Qt binding (PySide6/PyQt6) installed")


@pytest.fixture(scope="module")
def qapp():
    qt = _qt()
    return (qt.QtWidgets.QApplication.instance()
            or qt.QtWidgets.QApplication(["hugmesh-studio-favicon"]))


@pytest.fixture
def wiz(qapp, monkeypatch):
    from hugmesh_studio.core.platform_info import HostInfo
    from hugmesh_studio.gui import wizard as wizard_mod
    host = HostInfo(os="linux", is_gentoo=True, has_docker=False, has_bash=True,
                    has_kvm=False, is_root=False, builder_image="hugmesh-builder")
    monkeypatch.setattr(wizard_mod, "detect", lambda builder_image="hugmesh-builder": host)
    w = wizard_mod.StudioWizard(GENERATOR_DIR)
    w.show()
    yield w
    w.close()
    w.deleteLater()


def _page(wiz, **dom):
    from _helpers import advance_to
    from hugmesh_studio.gui.pages import domain_services as page_mod
    c = wiz.cfg
    c.mode, c.role, c.additional_domains = "mesh", "omnibus", True
    c.domains = [Domain(name="acme.example", optional_services=["akkoma"], **dom)]
    wiz.restart()
    page = advance_to(wiz, page_mod.DomainServicesPage)
    assert page.current_domain() == wiz.cfg.cluster_domain
    return page


def _settle(qapp):
    for _ in range(3):
        qapp.processEvents()


def test_gui_group_picks_refuses_and_removes_for_both_domains(wiz, qapp, tmp_path):
    good = tmp_path / "icon.png"
    good.write_bytes(PNG32)
    svg = tmp_path / "icon-drawing.png"
    svg.write_bytes(b"<svg/>")
    page = _page(wiz)
    _settle(qapp)
    assert page.favicon_box.isVisible()
    assert page.favicon_note.text() == f"Now: {favicon.NONE_TEXT}."
    assert not page.favicon_remove.isEnabled()
    # the path box, as a person types it and leaves the box
    page.favicon_path.setText(str(good))
    page.favicon_path.editingFinished.emit()
    assert page.favicon() == ICON and "A PNG, 32x32" in page.favicon_note.text()
    assert not page.favicon_preview.pixmap().isNull() and page.favicon_remove.isEnabled()
    # Browse writes the picked path into the box (the shared _file_picker), which reads it
    page.favicon_remove.click()
    assert page.favicon() == ""
    page.favicon_path.setText(str(good))
    assert page.favicon() == ICON
    # a refused file keeps what was there and says both
    assert page.set_favicon_file(str(svg)) is False
    assert "SVG" in page.favicon_note.text() and "Kept: A PNG, 32x32" in page.favicon_note.text()
    assert page.favicon() == ICON
    page._step(1)                                 # the added domain starts with none
    assert page.current_domain() == "acme.example" and page.favicon() == ""
    assert page.favicon_path.text() == ""
    assert page.set_favicon_file(str(good)) is True
    page.favicon_remove.click()
    assert page.favicon() == "" and page.favicon_preview.pixmap().isNull()
    assert page.set_favicon_file(str(good)) is True
    page.validatePage()
    assert wiz.cfg.cluster_favicon == ICON and wiz.cfg.domains[0].favicon == ICON


def test_gui_group_starts_from_the_config_and_a_new_config_drops_working_icons(wiz, qapp):
    page = _page(wiz, favicon=ICON)
    page._step(1)
    assert page.favicon() == ICON and "A PNG, 32x32" in page.favicon_note.text()
    page.favicon_remove.click()
    b = ImageConfig()
    b.mode, b.role, b.additional_domains = "mesh", "omnibus", True
    b.domains = [Domain(name="acme.example", optional_services=["akkoma"], favicon=ICON)]
    wiz.cfg = b
    wiz.restart()
    from _helpers import advance_to
    from hugmesh_studio.gui.pages import domain_services as page_mod
    page = advance_to(wiz, page_mod.DomainServicesPage)
    page._step(1)
    assert page.favicon() == ICON                 # the removal belonged to the other config


def test_gui_group_is_on_the_page_and_readable(wiz, qapp, tmp_path):
    """Rule 8: the group lies inside the page, its prose wraps inside the viewport and is
    tall enough for its lines, and its controls have room. A picture of the page is
    written to HUGMESH_SHOT_DIR when that is set."""
    good = tmp_path / "icon.png"
    good.write_bytes(base64.b64decode(ICON.split(",", 1)[1]))
    page = _page(wiz)
    page.set_favicon_file(str(good))
    _settle(qapp)
    box = page.favicon_box
    page.ensureWidgetVisible(box) if hasattr(page, "ensureWidgetVisible") else None
    for lab in (page.favicon_intro, page.favicon_note):
        assert lab.wordWrap()
        assert lab.heightForWidth(lab.width()) <= lab.height() + 1, lab.text()
        assert lab.width() <= box.width()
    for w in (page.favicon_preview, page.favicon_path, page.favicon_browse, page.favicon_remove):
        assert w.isVisible() and w.width() >= w.minimumSizeHint().width() - 1, w.objectName()
        assert w.geometry().right() <= box.contentsRect().right() + 1, w.objectName()
    assert page.favicon_preview.size().width() == page.favicon_preview.size().height() == 32
    # below the front door and its state line, so those stay above the fold (#647)
    gy = box.mapTo(page, box.rect().topLeft()).y()
    ny = page.tor_note.mapTo(page, page.tor_note.rect().bottomLeft()).y()
    assert gy >= ny
    shots = os.environ.get("HUGMESH_SHOT_DIR")
    if shots:
        os.makedirs(shots, exist_ok=True)
        wiz.grab().save(os.path.join(shots, "favicon-window.png"))
        box.grab().save(os.path.join(shots, "favicon-group.png"))
