"""#579 — a worklist names the node rows that are built WITHOUT the mesh-wide Tor onion.

``WorklistConfig._apply_infra_services`` drops the mesh-wide onion on a board whose
builder bakes no net-vpn/tor (jetson, the Orange Pi boards) rather than emit a flag the
builder ignores. Before this, that drop was silent outside the localcloud
gate's note. ``tor_left_out`` is the list the page shows, and it must agree with what
``materialize`` actually emits: a row it lists carries no Tor in its argv, and a row it
does not list carries Tor.
"""
import os

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")

import pytest  # noqa: E402

from hugmesh_studio.core.config import ROLE_CHOICES, ImageConfig, image_class  # noqa: E402
from hugmesh_studio.core.local_mesh_bootstrap import tor_carrier_platforms  # noqa: E402
from hugmesh_studio.core.worklist import (  # noqa: E402
    WorklistConfig, WorklistEntry, tor_carrier_platform, tor_left_out_line,
)


def _wl(flag, *entries):
    return WorklistConfig(base=ImageConfig(mode="mesh", platform="x86",
                                           tor_onion_service=flag),
                          entries=list(entries))


def _carries_tor(cfg):
    argv = cfg.to_cli_args()
    if "--with-tor" in argv:
        return True
    if "--optional-services" in argv:
        return "tor" in argv[argv.index("--optional-services") + 1].split()
    return False


# Every (role, platform) the Studio offers as a mesh NODE row.
_NODE_ROWS = [(role, plat) for role, plats, _l in ROLE_CHOICES["mesh"]
              if image_class("mesh", role) == "node" for plat in plats]


def test_the_node_boards_without_tor_are_the_three_expected():
    no_tor = sorted({p for _r, p in _NODE_ROWS if not tor_carrier_platform(p)})
    assert no_tor == ["jetson"]
    assert {p for _r, p in _NODE_ROWS if tor_carrier_platform(p)} == {
        "x86", "rpi5", "orangepi5", "orangepi4-lts"}


def test_carrier_predicate_agrees_with_the_localcloud_note_split():
    plats = sorted({p for _r, p in _NODE_ROWS})
    can, cannot = tor_carrier_platforms(plats)
    assert set(can) == {p for p in plats if tor_carrier_platform(p)}
    assert set(cannot) == {p for p in plats if not tor_carrier_platform(p)}


@pytest.mark.parametrize("flag", [True, "on"])
def test_listed_rows_are_exactly_the_node_rows_built_without_tor(flag):
    entries = [WorklistEntry(role=r, platform=p) for r, p in _NODE_ROWS]
    wl = _wl(flag, *entries)
    left = {e.id for e in wl.tor_left_out()}
    built = {e.id: c for e, c in wl.materialize()}
    assert left, "expected at least one node row on a board without Tor"
    for eid, cfg in built.items():
        assert _carries_tor(cfg) is (eid not in left), eid


@pytest.mark.parametrize("flag", [False, "", "off"])
def test_nothing_is_listed_when_the_mesh_wide_onion_is_off(flag):
    wl = _wl(flag, WorklistEntry(role="backend-gpu", platform="jetson"),
             WorklistEntry(role="edge-ai", platform="jetson"))
    assert wl.tor_left_out() == []
    assert tor_left_out_line(wl.tor_left_out()) == ""


def test_client_rows_are_never_listed():
    wl = _wl(True, WorklistEntry(role="jetson-desktop", platform="jetson"),
             WorklistEntry(role="laptop", platform="x86"),
             WorklistEntry(role="rpi5-desktop", platform="rpi5"))
    assert wl.tor_left_out() == []


def test_the_line_names_each_left_out_row_in_order():
    wl = _wl(True, WorklistEntry(role="backend", platform="x86"),
             WorklistEntry(role="edge-ai", platform="jetson"),
             WorklistEntry(role="backend", platform="orangepi5"),
             WorklistEntry(role="omnibus", platform="jetson"))
    left = wl.tor_left_out()
    assert [e.id for e in left] == ["edge-ai.jetson", "omnibus.jetson"]
    line = tor_left_out_line(left)
    assert "edge-ai.jetson, omnibus.jetson" in line
    assert "backend.x86" not in line and "orangepi5" not in line


def test_an_orange_pi_node_carries_the_mesh_wide_onion_as_the_tor_slug():
    # #579: both Orange Pi node builders bake tor now, so the fold reaches them.
    wl = _wl(True, WorklistEntry(role="backend", platform="orangepi5"),
             WorklistEntry(role="frontend", platform="orangepi4-lts"))
    for _e, cfg in wl.materialize():
        argv = cfg.to_cli_args()
        assert "--with-tor" not in argv
        svcs = argv[argv.index("--optional-services") + 1].split()
        assert "tor" in svcs and "akkoma" in svcs, svcs
