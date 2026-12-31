"""Which SELECTED optional services cannot start on a new cluster yet.

Their images are not public (specs/cluster/unpublished-images.txt), so a machine that has
no login for the registry waits for them for ever. phpbb, the forum, is on by default.
"""
from __future__ import annotations

import os

from .config import BUILTIN_DEFAULT_SERVICES, USER_LEVEL_SERVICES

LIST = os.path.join("specs", "cluster", "unpublished-images.txt")


def slugs(generator_dir: str) -> tuple[str, ...]:
    try:
        with open(os.path.join(generator_dir, LIST), encoding="utf-8") as f:
            return tuple(s for s in (ln.split("#")[0].strip() for ln in f) if s)
    except OSError:                                     # an older generator tree
        return ()


def selected(cfg, generator_dir: str) -> tuple[str, ...]:
    """Read off the argv the builders get, so it cannot disagree with the build."""
    argv = cfg._services_args()
    value = {a: argv[i + 1] for i, a in enumerate(argv[:-1]) if a.startswith("--")}
    chosen = value.get("--optional-services")
    words = set(BUILTIN_DEFAULT_SERVICES if chosen is None else chosen.split())
    if chosen and all(w.startswith(("-", "no-")) for w in words):
        words |= set(BUILTIN_DEFAULT_SERVICES)          # only deselections: the default stays
    minus = set(value.get("--exclude-services", "").split())
    everything = "--all-services" in argv
    return tuple(s for s in slugs(generator_dir)
                 if (s in words or (everything and s in USER_LEVEL_SERVICES)) and s not in minus
                 and not {f"-{s}", f"no-{s}"} & words)


def note(cfg, generator_dir: str) -> str:
    found = selected(cfg, generator_dir)
    return ("Will not start yet (their images are not published): " + ", ".join(found)) if found else ""
