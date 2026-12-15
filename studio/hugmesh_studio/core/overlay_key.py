"""A tailnet auth key for a prod mesh's overlay step, from the headscale running in
Docker on this computer (the operator's ask, 2026-12-14).

A tailnet key cannot be made up: it has to come from the control server. With no
headscale here the Studio says where a key comes from instead.
"""
from __future__ import annotations

from . import mesh_token

#: How long a key from "Get a key" stays usable (single-use either way).
HOURS = 24


def mint(runner=None) -> tuple[str, str]:
    """(key, container): a single-use pre-auth key from the running headscale here.
    Raises mesh_token.TokenError with the reason; the key is never logged."""
    container = mesh_token.find_headscale_container(runner)
    key = mesh_token.mint_preauth_key(lifetime_s=HOURS * 3600, container=container,
                                      runner=runner)
    return key, container
