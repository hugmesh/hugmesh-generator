"""The offline wiki reader of a local (Docker) mesh, set once in the Studio (hugmesh-generator#1607).

One setting, on by default (operator decision on #1607, 2026-12-30): each domain's published wiki pages are packed
into an offline copy every night, or when an admin presses Rebuild now on the admin console's Offline wiki page, and
members with the wiki role read it at /wiki/offline/ while the wiki's own services are down. Off leaves the reader's
three containers out of ``make stack-up`` (tests/stack/compose.wiki-offline.yaml).

Qt-free. Every older record has no such field and reads as on.
"""
from __future__ import annotations

HOW = ("Packs each domain's published wiki pages into an offline copy every night, or when an admin presses Rebuild "
       "now on the admin console's Offline wiki page. Members with the wiki role read it at /wiki/offline/ even while "
       "the wiki's own services are down. Turn it off to leave its three containers out of the mesh.")
LABEL = "Offline wiki reader"


def summary(on: bool) -> str:
    """One line for the plan."""
    return "Wiki:       offline reader on (/wiki/offline/)" if on else "Wiki:       offline reader off"


def set_env(env: dict, on: bool) -> None:
    """``WIKI_OFFLINE=1`` or ``0`` for ``make``, always set: a value in the operator's shell must not decide it."""
    env["WIKI_OFFLINE"] = "1" if on else "0"
