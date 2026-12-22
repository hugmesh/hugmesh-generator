"""The Flathub side of the software catalog — Qt-free.

Flathub publishes one AppStream file for every app (names, summaries, descriptions,
categories, licences, homepages, screenshots, releases). :func:`refetch` downloads it (a
person pressed Refetch; this is never called in the background), :func:`build_index`
parses it into a SQLite file next to the Portage index, and :func:`search` / :func:`info`
read it. :func:`link` pairs a Flatpak app with the Portage package that is the same
program, so a detail page can offer "Install native" and "Install Flatpak" side by side.

Parsing is stdlib ElementTree on a file we downloaded ourselves, and refuses DTDs/entities
(the stdlib parser here does not expand external entities).
"""
from __future__ import annotations

import gzip
import io
import json
import os
import re
import sqlite3
import time
import urllib.request
import xml.etree.ElementTree as ET
from typing import Callable
from urllib.parse import urlparse

from . import portage_catalog, state_paths

APPSTREAM_URLS = {
    "x86_64": "https://dl.flathub.org/repo/appstream/x86_64/appstream.xml.gz",
    "aarch64": "https://dl.flathub.org/repo/appstream/aarch64/appstream.xml.gz",
}
APPSTREAM_URL = APPSTREAM_URLS["x86_64"]
STALE_AFTER_S = 7 * 24 * 3600
MAX_DOWNLOAD = 200 * 1024 * 1024   # the real file is ~15 MB compressed

_SCHEMA = """
CREATE TABLE IF NOT EXISTS apps (
    app_id TEXT PRIMARY KEY, name TEXT NOT NULL, summary TEXT NOT NULL DEFAULT '',
    description TEXT NOT NULL DEFAULT '', developer TEXT NOT NULL DEFAULT '',
    license TEXT NOT NULL DEFAULT '', homepage TEXT NOT NULL DEFAULT '',
    categories TEXT NOT NULL DEFAULT '', screenshots TEXT NOT NULL DEFAULT '[]',
    icon TEXT NOT NULL DEFAULT '', latest TEXT NOT NULL DEFAULT '',
    released TEXT NOT NULL DEFAULT '', ref TEXT NOT NULL DEFAULT '',
    arches TEXT NOT NULL DEFAULT '');
CREATE INDEX IF NOT EXISTS apps_name ON apps(name);
CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
"""


def index_path() -> str:
    return os.path.join(portage_catalog.catalog_dir(), "flathub.sqlite")


def _text(el: ET.Element | None) -> str:
    return "".join(el.itertext()).strip() if el is not None else ""


def _paragraphs(el: ET.Element | None) -> str:
    if el is None:
        return ""
    ps = [_text(p) for p in el.iter() if p.tag in ("p", "li")]
    return "\n".join(p for p in ps if p) or _text(el)


def parse_appstream(data: bytes) -> list[dict]:
    """AppStream XML (bytes) -> one dict per desktop application."""
    if b"<!DOCTYPE" in data[:2048] and b"<!ENTITY" in data[:8192]:
        raise ValueError("AppStream with entity declarations refused")
    root = ET.fromstring(data)
    out = []
    for c in root.iter("component"):
        if c.get("type") not in ("desktop-application", "desktop", None):
            continue
        app_id = _text(c.find("id"))
        if not app_id:
            continue
        shots = []
        for s in c.findall("./screenshots/screenshot"):
            img = next((i for i in s.findall("image") if i.get("type") == "source"), None)
            if img is not None and _text(img).startswith("https://"):
                shots.append({"url": _text(img), "caption": _text(s.find("caption"))})
        icon = next((_text(i) for i in c.findall("icon") if i.get("type") == "remote" and _text(i).startswith("https://")), "")
        rels = c.findall("./releases/release")
        newest = max(rels, key=lambda r: r.get("timestamp") or r.get("date") or "", default=None)
        bundle = next((_text(b) for b in c.findall("bundle") if b.get("type") == "flatpak"), "")
        out.append({
            "app_id": app_id, "name": _text(c.find("name")) or app_id,
            "summary": _text(c.find("summary")), "description": _paragraphs(c.find("description")),
            "developer": _text(c.find("developer_name")) or _text(c.find("developer/name")),
            "license": _text(c.find("project_license")),
            "homepage": next((_text(u) for u in c.findall("url") if u.get("type") == "homepage"), ""),
            "categories": " ".join(_text(x) for x in c.findall("./categories/category")),
            "screenshots": json.dumps(shots[:8]), "icon": icon,
            "latest": newest.get("version", "") if newest is not None else "",
            "released": (newest.get("date") or "") if newest is not None else "", "ref": bundle})
    return out


def build_index(xml_bytes: bytes | dict[str, bytes], db: str | None = None) -> int:
    """*xml_bytes* is one AppStream file (taken as x86_64) or ``{arch: file}``; an app's
    ``arches`` lists every feed it appears in (what the install options check)."""
    db = db or index_path()
    feeds = xml_bytes if isinstance(xml_bytes, dict) else {"x86_64": xml_bytes}
    merged: dict[str, dict] = {}
    for arch, data in feeds.items():
        for a in parse_appstream(data):
            cur = merged.setdefault(a["app_id"], {**a, "arches": []})
            cur["arches"].append(arch)
    apps = []
    for a in merged.values():
        a["arches"] = " ".join(sorted(a["arches"]))
        apps.append(a)
    tmp = db + ".part"
    os.makedirs(os.path.dirname(db), exist_ok=True)
    if os.path.exists(tmp):
        os.remove(tmp)
    con = sqlite3.connect(tmp)
    try:
        con.executescript(_SCHEMA)
        cols = ("app_id", "name", "summary", "description", "developer", "license", "homepage",
                "categories", "screenshots", "icon", "latest", "released", "ref", "arches")
        con.executemany(f"INSERT OR REPLACE INTO apps ({','.join(cols)}) VALUES ({','.join('?' * len(cols))})",
                        [tuple(a[k] for k in cols) for a in apps])
        con.execute("INSERT OR REPLACE INTO meta VALUES ('indexed_at', ?)", (str(int(time.time())),))
        con.execute("INSERT OR REPLACE INTO meta VALUES ('count', ?)", (str(len(apps)),))
        con.commit()
    finally:
        con.close()
    os.replace(tmp, db)
    return len(apps)


def refetch(on_line: Callable[[str], None] | None = None, *, urls: dict[str, str] | None = None,
            url: str | None = None, opener=None) -> int:
    """Download the AppStream feeds (x86_64 and aarch64) and re-index. A failed download
    keeps the old index. *url* (one feed, taken as x86_64) is kept for callers that pass it."""
    feeds = {"x86_64": url} if url else dict(urls or APPSTREAM_URLS)
    for u in feeds.values():
        if not u.startswith("https://"):
            raise ValueError("the Flathub catalog is fetched over https only")
    op = opener or (lambda u: urllib.request.urlopen(u, timeout=60))   # noqa: S310 (https checked above)
    data: dict[str, bytes] = {}
    for arch, u in feeds.items():
        if on_line:
            on_line(f"==> Fetching {u}")
        try:
            with op(u) as r:
                raw = r.read(MAX_DOWNLOAD + 1)
        except OSError as e:
            raise RuntimeError(f"could not fetch the Flathub catalog ({e}); the previous catalog was kept") from e
        if len(raw) > MAX_DOWNLOAD:
            raise RuntimeError("the Flathub catalog download is larger than expected; refused")
        data[arch] = gzip.GzipFile(fileobj=io.BytesIO(raw)).read() if raw[:2] == b"\x1f\x8b" else raw
    n = build_index(data)
    if on_line:
        on_line(f"==> Flathub: {n} apps indexed")
    return n


def status(db: str | None = None, now: float | None = None) -> dict:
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
    return {"present": True, "count": int(meta.get("count", 0)), "indexed_at": at, "age_s": age,
            "stale": age > STALE_AFTER_S}


def _connect(db: str | None) -> sqlite3.Connection:
    con = sqlite3.connect(db or index_path())
    con.row_factory = sqlite3.Row
    return con


def search(query: str = "", *, category: str | None = None, limit: int = 200, offset: int = 0,
           db: str | None = None) -> list[dict]:
    words = [w for w in query.lower().split() if w]
    where, args = [], []
    for w in words:
        where.append("(lower(name) LIKE ? OR lower(summary) LIKE ? OR lower(app_id) LIKE ?)")
        args += [f"%{w}%"] * 3
    if category:
        where.append("(' ' || categories || ' ') LIKE ?")
        args.append(f"% {category} %")
    sql = "SELECT * FROM apps" + (" WHERE " + " AND ".join(where) if where else "")
    first = words[0] if words else ""
    sql += " ORDER BY (lower(name) = ?) DESC, (lower(name) LIKE ?) DESC, name LIMIT ? OFFSET ?"
    args += [first, f"{first}%", int(limit), int(offset)]
    con = _connect(db)
    try:
        rows = []
        for r in con.execute(sql, args):
            d = dict(r)
            d["screenshots"] = json.loads(d["screenshots"] or "[]")
            d["arches"] = d["arches"].split()
            rows.append(d)
        return rows
    finally:
        con.close()


def info(app_id: str, db: str | None = None) -> dict | None:
    con = _connect(db)
    try:
        r = con.execute("SELECT * FROM apps WHERE app_id = ?", (app_id,)).fetchone()
    finally:
        con.close()
    if not r:
        return None
    d = dict(r)
    d["screenshots"] = json.loads(d["screenshots"] or "[]")
    d["arches"] = d["arches"].split()
    return d


def _norm(s: str) -> str:
    return re.sub(r"[^a-z0-9]", "", s.lower())


def _host(url: str) -> str:
    h = (urlparse(url.split()[0] if url.split() else "").hostname or "").lower()
    return h[4:] if h.startswith("www.") else h


def link(portage_row: dict, apps: list[dict]) -> dict | None:
    """The Flatpak app that is the same program as a Portage package, or None.

    A match needs the same normalised name (``www-client/firefox`` <-> "Firefox") AND either
    the same homepage host or the Flatpak id ending in the package name (``org.mozilla.firefox``);
    a name match alone is not enough (``gimp`` vs a game called Gimp)."""
    pn = _norm(portage_row.get("name", ""))
    phost = _host(portage_row.get("homepage", ""))
    for a in apps:
        ident = _norm(a["app_id"].rsplit(".", 1)[-1])
        if _norm(a["name"]) != pn and ident != pn:
            continue
        if (phost and phost == _host(a.get("homepage", ""))) or a["app_id"].lower().endswith("." + portage_row.get("name", "").lower()):
            return a
    return None
