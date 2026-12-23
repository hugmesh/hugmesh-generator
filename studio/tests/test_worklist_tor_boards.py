"""#579 — a mesh with the Tor onion on carries it into EVERY node image the Studio offers.

Before #579 three node boards lost it without a word: the two Orange Pi node builders
refused the ``tor`` slug, and the Jetson builder baked only the cluster half. Their
builders bake tor now, and the Studio reaches each through the channel it parses:
x86 ``--with-tor``; rpi5 and the Orange Pi node boards the ``tor`` slug in
``--optional-services``; Jetson its ``--optional-services`` list built from the
``tor_onion_service`` field. This sweeps every (role, platform) the Studio offers as a
mesh node row, so a board added later without a Tor channel fails here.
"""
import os

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")

import pytest  # noqa: E402

from hugmesh_studio.core.config import (  # noqa: E402
    BUILTIN_DEFAULT_SERVICES, ROLE_CHOICES, ImageConfig, image_class,
)
from hugmesh_studio.core.local_mesh_bootstrap import (  # noqa: E402
    localcloud_tor_note, tor_carrier_platforms,
)
from hugmesh_studio.core.worklist import WorklistConfig, WorklistEntry  # noqa: E402

_NODE_ROWS = [(role, plat) for role, plats, _l in ROLE_CHOICES["mesh"]
              if image_class("mesh", role) == "node" for plat in plats]
_CLIENT_ROWS = [(role, plat) for role, plats, _l in ROLE_CHOICES["mesh"]
                if image_class("mesh", role) == "desktop" for plat in plats]


def _svcs(argv):
    if "--optional-services" not in argv:
        return None
    return argv[argv.index("--optional-services") + 1].split()


def _tor_in(argv):
    return "--with-tor" in argv or "tor" in (_svcs(argv) or [])


def _built(flag, rows):
    entries = [WorklistEntry(role=r, platform=p) for r, p in rows]
    wl = WorklistConfig(base=ImageConfig(mode="mesh", platform="x86",
                                         tor_onion_service=flag), entries=entries)
    return [(e, c.to_cli_args()) for e, c in wl.materialize()]


def test_the_sweep_covers_the_three_boards_that_gained_tor():
    plats = {p for _r, p in _NODE_ROWS}
    assert {"jetson", "orangepi5", "orangepi4-lts"} <= plats


@pytest.mark.parametrize("flag", [True, "on"])
def test_every_node_row_carries_the_mesh_wide_onion(flag):
    for entry, argv in _built(flag, _NODE_ROWS):
        assert _tor_in(argv), (entry.id, argv)
        svcs = _svcs(argv)
        if svcs is not None:          # an allow-list REPLACES the default: keep it
            assert set(BUILTIN_DEFAULT_SERVICES) <= set(svcs), (entry.id, svcs)


@pytest.mark.parametrize("flag", [False, "", "off"])
def test_no_node_row_carries_tor_when_the_onion_is_off(flag):
    for entry, argv in _built(flag, _NODE_ROWS):
        assert not _tor_in(argv), (entry.id, argv)


def test_no_client_row_carries_tor():
    for entry, argv in _built(True, _CLIENT_ROWS):
        assert "tor" not in (_svcs(argv) or []), (entry.id, argv)
        if entry.platform != "x86":   # x86 --with-tor on a client is the builder's warned drop
            assert "--with-tor" not in argv, (entry.id, argv)


def test_jetson_node_emits_its_builder_default_plus_tor():
    for role in ("edge-ai", "backend-gpu", "omnibus"):
        cfg = ImageConfig(mode="mesh", platform="jetson", role=role, tor_onion_service=True)
        argv = cfg.to_cli_args()
        assert _svcs(argv) == list(BUILTIN_DEFAULT_SERVICES) + ["tor"], (role, argv)
        assert "--with-tor" not in argv          # the Jetson builder has no such flag
    desk = ImageConfig(mode="mesh", platform="jetson", role="jetson-desktop",
                       tor_onion_service=True)
    assert _svcs(desk.to_cli_args()) is None
    off = ImageConfig(mode="mesh", platform="jetson", role="edge-ai", tor_onion_service="off")
    assert _svcs(off.to_cli_args()) is None


def test_the_localcloud_note_names_no_board_that_cannot_carry_tor():
    plats = sorted({p for _r, p in _NODE_ROWS})
    can, cannot = tor_carrier_platforms(plats)
    assert cannot == () and set(can) == set(plats)
    assert "cannot carry Tor" not in localcloud_tor_note(plats)
