"""The overlay step's key minting, Qt-free (the GUI half is tests/test_overlay_auth_key.py).

"Get a key" asks the headscale running in Docker on this computer for a single-use key
that lasts overlay_key.HOURS.
"""
from __future__ import annotations

from hugmesh_studio.core import overlay_key

KEY = "hskey-auth-0123456789abcdef0123456789abcdef"


def test_the_mint_asks_the_running_headscale_for_a_single_use_key():
    seen = []

    def runner(argv, **kw):
        seen.append(argv)
        import types
        if argv[:2] == ["docker", "ps"]:
            return types.SimpleNamespace(returncode=0, stdout="hugmesh-headscale\n", stderr="")
        if "inspect" in argv:
            return types.SimpleNamespace(returncode=0, stdout="{}", stderr="")
        return types.SimpleNamespace(returncode=0, stdout=KEY + "\n", stderr="")
    key, container = overlay_key.mint(runner)
    assert (key, container) == (KEY, "hugmesh-headscale")
    create = [a for a in seen if "preauthkeys" in a][0]
    assert create[:6] == ["docker", "exec", "hugmesh-headscale", "headscale", "preauthkeys",
                          "create"]
    assert f"{overlay_key.HOURS * 3600}s" in create
    assert "--reusable" not in create
