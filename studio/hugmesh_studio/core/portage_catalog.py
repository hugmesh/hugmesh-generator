"""The Portage catalog — Qt-free: every package in the Gentoo tree, searchable.

The tree comes from ``emerge --sync`` (run in the builder image, never on the host's
own portage, so it needs no root and works the same where there is no Portage at all:
macOS, Windows, a Flatpak), is cached under the Studio state dir, and is indexed from
the tree's own ``metadata/md5-cache`` into one SQLite file. "Refetch" is a second
``emerge --sync`` plus a re-index. Nothing here shells out except :func:`sync`.

The index holds one row per ``category/package`` (the newest version's description,
homepage, license, slot and IUSE) and the union of its versions' KEYWORDS, so the
catalog can say whether a package is stable, testing (needs ``~arch`` in
package.accept_keywords) or not keyworded for an architecture.
"""
from __future__ import annotations

import os
import re
import shutil
import sqlite3
import subprocess
import time
from typing import Callable, Iterable

from . import state_paths

#: The builder image the sync runs in (it ships portage and a gentoo repos.conf).
DEFAULT_IMAGE = "hugmesh-builder:latest"
#: A catalog older than this is "stale" (the UI nudges a refetch; nothing forces it).
STALE_AFTER_S = 14 * 24 * 3600

_SCHEMA = """
CREATE TABLE IF NOT EXISTS packages (
    cp TEXT PRIMARY KEY, category TEXT NOT NULL, name TEXT NOT NULL,
    description TEXT NOT NULL DEFAULT '', homepage TEXT NOT NULL DEFAULT '',
    license TEXT NOT NULL DEFAULT '', slot TEXT NOT NULL DEFAULT '',
    iuse TEXT NOT NULL DEFAULT '', keywords TEXT NOT NULL DEFAULT '',
    latest TEXT NOT NULL DEFAULT '', versions INTEGER NOT NULL DEFAULT 0);
CREATE INDEX IF NOT EXISTS packages_category ON packages(category);
CREATE INDEX IF NOT EXISTS packages_name ON packages(name);
CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
"""

_SUFFIX_RANK = {"alpha": -4, "beta": -3, "pre": -2, "rc": -1, "p": 1}
_VER = re.compile(
    r"^(?P<num>\d+(?:\.\d+)*)(?P<letter>[a-z])?(?P<suf>(?:_(?:alpha|beta|pre|rc|p)\d*)*)(?:-r(?P<rev>\d+))?$")


def catalog_dir() -> str:
    return os.path.join(state_paths.state_dir(), "portage-catalog")


def tree_dir() -> str:
    return os.path.join(catalog_dir(), "gentoo")


def index_path() -> str:
    return os.path.join(catalog_dir(), "index.sqlite")


def version_key(ver: str) -> tuple:
    """A sortable key for a Gentoo version (``1.2.3b_rc1-r2``); unparseable sorts lowest."""
    m = _VER.match(ver)
    if not m:
        return ((-1,), "", (), 0)
    nums = tuple(int(x) for x in m.group("num").split("."))
    sufs = tuple((_SUFFIX_RANK[s], int(n or 0))
                 for s, n in re.findall(r"_(alpha|beta|pre|rc|p)(\d*)", m.group("suf") or ""))
    # No suffix sorts between the pre-release suffixes (alpha/beta/pre/rc, all < 0) and
    # _p (> 0): 1.0_rc1 < 1.0 < 1.0_p1.
    sufs = sufs or ((0, 0),)
    return (nums, m.group("letter") or "", sufs, int(m.group("rev") or 0))


def split_pf(pf: str) -> tuple[str, str]:
    """``foo-bar-1.2-r1`` -> (``foo-bar``, ``1.2-r1``): the version starts at the last ``-<digit>``
    that is not the ``-rN`` revision."""
    m = re.match(r"^(?P<pn>.+?)-(?P<pv>\d[^-]*(?:-r\d+)?)$", pf)
    if not m:
        return pf, ""
    return m.group("pn"), m.group("pv")


def sync_argv(tree: str | None = None, *, image: str = DEFAULT_IMAGE, engine: str = "docker") -> list[str]:
    """The argv that runs ``emerge --sync`` into *tree* inside the builder image."""
    tree = tree or tree_dir()
    return [engine, "run", "--rm", "--network", "host", "-v", f"{tree}:/var/db/repos/gentoo",
            image, "emerge", "--sync", "gentoo"]


def find_engine() -> str | None:
    # docker only: it is the build backend everywhere else in the Studio, and inside the
    # Flatpak core/flatpak_host.py routes exactly the tools in HOST_TOOLS to the host.
    return shutil.which("docker")


def sync(on_line: Callable[[str], None] | None = None, *, image: str = DEFAULT_IMAGE,
         engine: str | None = None, argv_runner=None) -> int:
    """Run ``emerge --sync``; stream its lines to *on_line*; return its exit status.

    *argv_runner* (tests) replaces the subprocess: ``fn(argv) -> (rc, [lines])``."""
    engine = engine or find_engine()
    if argv_runner is None and not engine:
        raise RuntimeError("no docker to run emerge --sync in")
    tree = tree_dir()
    os.makedirs(tree, exist_ok=True)
    argv = sync_argv(tree, image=image, engine=engine or "docker")
    if argv_runner is not None:
        rc, lines = argv_runner(argv)
        for ln in lines:
            if on_line:
                on_line(ln)
        return rc
    p = subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")
    assert p.stdout is not None
    for ln in p.stdout:
        if on_line:
            on_line(ln.rstrip("\n"))
    return p.wait()


def _parse_cache_file(path: str) -> dict[str, str]:
    out: dict[str, str] = {}
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            for ln in fh:
                k, sep, v = ln.rstrip("\n").partition("=")
                if sep:
                    out[k] = v
    except OSError:
        pass
    return out


def build_index(tree: str | None = None, db: str | None = None,
                on_progress: Callable[[int], None] | None = None) -> int:
    """(Re)build the SQLite index from ``<tree>/metadata/md5-cache``; returns the package count.

    The old index is replaced atomically, so a search never sees a half-built one."""
    tree = tree or tree_dir()
    db = db or index_path()
    cache = os.path.join(tree, "metadata", "md5-cache")
    if not os.path.isdir(cache):
        raise FileNotFoundError(f"no metadata/md5-cache under {tree} — run the sync first")
    best: dict[str, tuple] = {}
    kws: dict[str, set[str]] = {}
    nver: dict[str, int] = {}
    seen = 0
    for cat in sorted(os.listdir(cache)):
        cdir = os.path.join(cache, cat)
        if not os.path.isdir(cdir) or cat.startswith("."):
            continue
        for pf in os.listdir(cdir):
            if pf.startswith("."):
                continue
            pn, pv = split_pf(pf)
            if not pv:
                continue
            cp = f"{cat}/{pn}"
            nver[cp] = nver.get(cp, 0) + 1
            meta = _parse_cache_file(os.path.join(cdir, pf))
            kws.setdefault(cp, set()).update(meta.get("KEYWORDS", "").split())
            key = version_key(pv)
            if cp not in best or key > best[cp][0]:
                best[cp] = (key, pv, meta)
            seen += 1
            if on_progress and seen % 5000 == 0:
                on_progress(seen)
    tmp = db + ".part"
    os.makedirs(os.path.dirname(db), exist_ok=True)
    if os.path.exists(tmp):
        os.remove(tmp)
    con = sqlite3.connect(tmp)
    try:
        con.executescript(_SCHEMA)
        rows = []
        for cp, (_k, pv, m) in best.items():
            cat, _, pn = cp.partition("/")
            rows.append((cp, cat, pn, m.get("DESCRIPTION", ""), m.get("HOMEPAGE", ""), m.get("LICENSE", ""),
                         m.get("SLOT", ""), m.get("IUSE", ""), " ".join(sorted(kws[cp])), pv, nver[cp]))
        con.executemany("INSERT INTO packages VALUES (?,?,?,?,?,?,?,?,?,?,?)", rows)
        con.execute("INSERT OR REPLACE INTO meta VALUES ('indexed_at', ?)", (str(int(time.time())),))
        con.execute("INSERT OR REPLACE INTO meta VALUES ('count', ?)", (str(len(rows)),))
        con.commit()
    finally:
        con.close()
    os.replace(tmp, db)
    return len(rows)


def refetch(on_line: Callable[[str], None] | None = None, **kw) -> int:
    """The Refetch button: ``emerge --sync`` then re-index. Returns the package count;
    raises RuntimeError (with the sync's exit status) when the sync fails and leaves the
    previous index untouched."""
    rc = sync(on_line, **kw)
    if rc != 0:
        raise RuntimeError(f"emerge --sync exited {rc}; the previous catalog was kept")
    n = build_index()
    if on_line:
        on_line(f"==> Catalog: {n} packages indexed")
    return n


def status(db: str | None = None, now: float | None = None) -> dict:
    """``{"present", "count", "indexed_at", "age_s", "stale"}`` — never raises."""
    db = db or index_path()
    if not os.path.isfile(db):
        return {"present": False, "count": 0, "indexed_at": 0, "age_s": None, "stale": True}
    try:
        con = sqlite3.connect(db)
        meta = dict(con.execute("SELECT key, value FROM meta").fetchall())
        con.close()
    except sqlite3.Error:
        return {"present": False, "count": 0, "indexed_at": 0, "age_s": None, "stale": True}
    at = int(meta.get("indexed_at", 0))
    age = (now if now is not None else time.time()) - at
    return {"present": True, "count": int(meta.get("count", 0)), "indexed_at": at,
            "age_s": age, "stale": age > STALE_AFTER_S}


def arch_status(keywords: str | Iterable[str], arch: str) -> str:
    """``stable`` | ``testing`` | ``masked`` (``-arch`` / ``-*``) | ``none`` for one architecture."""
    kw = keywords.split() if isinstance(keywords, str) else list(keywords)
    if arch in kw:
        return "stable"
    if f"~{arch}" in kw:
        return "testing"
    if f"-{arch}" in kw or "-*" in kw:
        return "masked"
    return "none"


def _connect(db: str | None) -> sqlite3.Connection:
    con = sqlite3.connect(db or index_path())
    con.row_factory = sqlite3.Row
    return con


def categories(db: str | None = None) -> list[tuple[str, int]]:
    con = _connect(db)
    try:
        return [(r[0], r[1]) for r in con.execute(
            "SELECT category, COUNT(*) FROM packages GROUP BY category ORDER BY category")]
    finally:
        con.close()


def search(query: str = "", *, category: str | None = None, arch: str | None = None,
           limit: int = 200, offset: int = 0, db: str | None = None) -> list[dict]:
    """Substring search over category/name/description (case-insensitive, every word must
    match). With *arch*, each row gains ``arch_status``; exact-name matches sort first."""
    words = [w for w in query.lower().split() if w]
    where, args = [], []
    for w in words:
        where.append("(lower(cp) LIKE ? OR lower(description) LIKE ?)")
        args += [f"%{w}%", f"%{w}%"]
    if category:
        where.append("category = ?")
        args.append(category)
    sql = "SELECT * FROM packages" + (" WHERE " + " AND ".join(where) if where else "")
    first = words[0] if words else ""
    sql += " ORDER BY (name = ?) DESC, (lower(name) LIKE ?) DESC, cp LIMIT ? OFFSET ?"
    args += [first, f"{first}%", int(limit), int(offset)]
    con = _connect(db)
    try:
        out = []
        for r in con.execute(sql, args):
            d = dict(r)
            if arch:
                d["arch_status"] = arch_status(d["keywords"], arch)
            out.append(d)
        return out
    finally:
        con.close()


def info(cp: str, *, arch: str | None = None, db: str | None = None) -> dict | None:
    rows = search(cp.split("/")[-1], category=cp.split("/")[0] if "/" in cp else None, arch=arch, limit=50, db=db)
    for r in rows:
        if r["cp"] == cp:
            return r
    return None


def use_flags(iuse: str) -> list[tuple[str, bool]]:
    """``"+a -b c"`` -> ``[("a", True), ("b", False), ("c", False)]`` (the default-on flag marker)."""
    return [(f.lstrip("+-"), f.startswith("+")) for f in iuse.split() if f.lstrip("+-")]
