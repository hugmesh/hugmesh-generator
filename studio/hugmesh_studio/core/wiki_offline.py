"""The offline wiki reader of a local (Docker) mesh, set once in the Studio (hugmesh-generator#1607).

On by default (operator decision on #1607, 2026-12-30): each domain's published wiki pages are packed into an
offline copy every night, or when an admin presses Rebuild now on the admin console's Offline wiki page, and
members with the wiki role read it at /wiki/offline/ while the wiki's own services are down. Off leaves the reader's
three containers out of ``make stack-up`` (tests/stack/compose.wiki-offline.yaml).

Three more settings, for the whole mesh (operator decision on #1607, 2027-01-01: "Full"):

* the nightly hour (UTC) and the number of snapshots kept: the MESH'S DEFAULT SCHEDULE. Every domain follows it
  until one of its admins saves that domain's own schedule on the admin console's Offline wiki page; from then on
  the admin's choice wins (wiki-bff-api changelog 011, ``schedule_saved_at``). The snapshot job and the wiki BFF
  both read the default, so the console shows the hour the job acts on.
* the size cap of the snapshots volume (GiB, all domains together; 0 = none). The job refuses a new snapshot that
  would take the volume past it, keeps serving the last good one, and the console shows why.

Qt-free. Every older record has none of these fields and reads as on, 03:00 UTC, keep 3, 5 GiB.
"""
from __future__ import annotations

HOW = ("Packs each domain's published wiki pages into an offline copy every night, or when an admin presses Rebuild "
       "now on the admin console's Offline wiki page. Members with the wiki role read it at /wiki/offline/ even while "
       "the wiki's own services are down. Turn it off to leave its three containers out of the mesh.")
LABEL = "Offline wiki reader"

#: The mesh's default schedule: the values wiki-bff-api's column defaults and snapshot job used before.
DEFAULT_HOUR_UTC = 3
DEFAULT_KEEP = 3
#: The snapshots volume's default cap: the size of the cluster's wiki-snapshots volume.
DEFAULT_CAP_GB = 5
HOUR_RANGE = (0, 23)
KEEP_RANGE = (1, 10)          # the admin console's own limits (wiki-bff-api changelog 009)
CAP_RANGE = (0, 1024)         # GiB; 0 = no cap
GIB = 1024 ** 3

HOUR_LABEL = "Nightly rebuild"
KEEP_LABEL = "Snapshots kept"
CAP_LABEL = "Size cap"
SCHEDULE_HOW = ("The starting schedule for every domain. A domain's admin can change it for that domain on the "
                "admin console's Offline wiki page, and their choice then wins.")
CAP_HOW = ("The most disk space all domains' offline copies may take together. A new copy that would go past it is "
           "not kept: readers keep the last good one, and the admin page says why. 0 means no cap.")


def _clean(value, default: int, bounds: tuple[int, int]) -> int:
    """An int within ``bounds``, or ``default`` for anything else (a record is JSON on a writable disk)."""
    if isinstance(value, bool):
        return default
    if isinstance(value, float) and not value.is_integer():
        return default
    try:
        n = int(value)
    except (TypeError, ValueError, OverflowError):
        return default
    return n if bounds[0] <= n <= bounds[1] else default


def clean_hour(value) -> int:
    return _clean(value, DEFAULT_HOUR_UTC, HOUR_RANGE)


def clean_keep(value) -> int:
    return _clean(value, DEFAULT_KEEP, KEEP_RANGE)


def clean_cap_gb(value) -> int:
    return _clean(value, DEFAULT_CAP_GB, CAP_RANGE)


def cap_text(cap_gb: int) -> str:
    cap_gb = clean_cap_gb(cap_gb)
    return "no size cap" if cap_gb == 0 else f"at most {cap_gb} GiB"


def schedule_text(hour: int = DEFAULT_HOUR_UTC, keep: int = DEFAULT_KEEP, cap_gb: int = DEFAULT_CAP_GB) -> str:
    """``rebuilt nightly at 03:00 UTC, keeps 3 snapshots, at most 5 GiB``."""
    keep = clean_keep(keep)
    return (f"rebuilt nightly at {clean_hour(hour):02d}:00 UTC, keeps {keep} "
            f"snapshot{'s' if keep != 1 else ''}, {cap_text(cap_gb)}")


def summary(on: bool, hour: int = DEFAULT_HOUR_UTC, keep: int = DEFAULT_KEEP, cap_gb: int = DEFAULT_CAP_GB) -> str:
    """One line for the plan."""
    if not on:
        return "Wiki:       offline reader off"
    return f"Wiki:       offline reader on (/wiki/offline/), {schedule_text(hour, keep, cap_gb)}"


def max_bytes(cap_gb: int) -> int:
    return clean_cap_gb(cap_gb) * GIB


def set_env(env: dict, on: bool, hour: int = DEFAULT_HOUR_UTC, keep: int = DEFAULT_KEEP,
            cap_gb: int = DEFAULT_CAP_GB) -> None:
    """``WIKI_OFFLINE=1`` or ``0`` for ``make``, and the three mesh settings, always set: a value in the operator's
    shell must not decide them. The Makefile hands the last three to the snapshot job (WIKI_SNAPSHOT_DEFAULT_HOUR,
    WIKI_SNAPSHOT_KEEP, WIKI_SNAPSHOT_MAX_BYTES) and to the wiki BFF (APP_WIKI_OFFLINE_*)."""
    env["WIKI_OFFLINE"] = "1" if on else "0"
    env["WIKI_OFFLINE_HOUR"] = str(clean_hour(hour))
    env["WIKI_OFFLINE_KEEP"] = str(clean_keep(keep))
    env["WIKI_OFFLINE_MAX_BYTES"] = str(max_bytes(cap_gb))


#: The text screen's words for the three settings: word -> (record field, bounds, what it takes).
SETTING_WORDS = {"hour": ("wiki_offline_hour", HOUR_RANGE, "a UTC hour"),
                 "keep": ("wiki_offline_keep", KEEP_RANGE, "a number of snapshots"),
                 "cap": ("wiki_offline_cap_gb", CAP_RANGE, "GiB (0 = no cap)")}


def parse_setting(words: str) -> tuple[str, int] | str:
    """The text screen's ``hour 22`` / ``keep 5`` / ``cap 10``: ``(record field, value)``, or why it is refused."""
    parts = words.split()
    if len(parts) != 2 or parts[0] not in SETTING_WORDS:
        return "Say hour <0-23>, keep <1-10> or cap <GiB, 0 for none>."
    field, (low, high), what = SETTING_WORDS[parts[0]]
    try:
        n = int(parts[1])
    except ValueError:
        n = None
    if n is None or not low <= n <= high:
        return f"{parts[0]} takes {what}, from {low} to {high}."
    return field, n
