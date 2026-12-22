"""Where a domain's web shell puts its main menu (hugmesh-host-shell ``shell-options.json``
``menuPlacement``). Qt-free: the GUI row, the TUI command, the saved config and the front door's
file all read the one list here, so they cannot disagree with the shell's own.

``top`` is the shell's shipped layout. ``left`` and ``right`` make the menu a sidebar on wide
screens (a narrow screen keeps the collapsing top bar). ``bottom`` pins it under the page like a
phone's tab bar. A domain that never chooses stores ``""``, so a saved config, record and
manifest keep their bytes."""
from __future__ import annotations

PLACEMENTS: tuple[str, ...] = ("top", "left", "right", "bottom")
DEFAULT = "top"

ROW_LABEL = "Menu position"
SCOPE = "web shell"
ROW_DESC = ("Where this domain's main menu sits: top (the default), a sidebar on the left or "
            "right on wide screens, or pinned along the bottom. Narrow screens keep the top bar.")
OWN_DOMAIN_NOTE = ("not offered for the mesh's own domain: its web shell is not served by Host, "
                   "so its menu position is set in its own shell copy")


def clean(raw) -> str:
    """A stored value as a placement name, ``""`` for the default and for anything unknown
    (the lenient loaders: a hand-edited record never breaks a load)."""
    v = raw.strip().lower() if isinstance(raw, str) else ""
    return v if v in PLACEMENTS and v != DEFAULT else ""


def problem(raw) -> str:
    """"" when ``raw`` is a placement (or unset), else the reason, for the strict loader."""
    if raw in (None, ""):
        return ""
    if isinstance(raw, str) and raw.strip().lower() in PLACEMENTS:
        return ""
    return f"menu_placement must be one of {', '.join(PLACEMENTS)}, got {raw!r}"


def next_after(current: str) -> str:
    """The placement after ``current`` in order (``""`` counts as the default), as a stored
    value: what the TUI's cycle command writes."""
    cur = current if current in PLACEMENTS else DEFAULT
    return clean(PLACEMENTS[(PLACEMENTS.index(cur) + 1) % len(PLACEMENTS)])
