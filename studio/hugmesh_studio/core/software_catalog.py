"""One software catalog over Portage and Flathub — Qt-free; the model behind the Discover-style page.

:func:`browse` merges the two indexes (core/portage_catalog.py, core/flathub_catalog.py) into
:class:`Entry` rows: a program that exists on both sides (matched by flathub_catalog.link) is ONE
entry with two ways to install it, a program on one side is an entry with one. :func:`options`
says, for an image's architecture, which ways are possible and why not when they are not, and
:func:`to_app` turns a chosen way into the Desktop step's own :class:`DesktopApp`, so nothing
new is stored: the catalog only fills the spec the step already emits.
"""
from __future__ import annotations

from dataclasses import dataclass, field

from . import desktop_spec, flathub_catalog, portage_catalog


@dataclass
class Entry:
    key: str                         # "cp:<category/name>" or "fp:<app id>" — stable, unique
    name: str
    summary: str = ""
    description: str = ""
    homepage: str = ""
    license: str = ""
    categories: list[str] = field(default_factory=list)
    developer: str = ""
    icon: str = ""
    screenshots: list[dict] = field(default_factory=list)
    native: dict | None = None       # the portage row (cp, latest, iuse, keywords, slot, versions, ...)
    flatpak: dict | None = None      # the flathub row (app_id, latest, ref, released, ...)

    @property
    def sources(self) -> list[str]:
        return [s for s, v in (("native", self.native), ("flatpak", self.flatpak)) if v]


def _from_portage(row: dict, fp: dict | None) -> Entry:
    return Entry(
        key=f"cp:{row['cp']}", name=(fp or {}).get("name") or row["name"],
        summary=(fp or {}).get("summary") or row.get("description", ""),
        description=(fp or {}).get("description") or row.get("description", ""),
        homepage=row.get("homepage", "").split()[0] if row.get("homepage") else (fp or {}).get("homepage", ""),
        license=row.get("license", "") or (fp or {}).get("license", ""),
        categories=[row.get("category", "")] + ((fp or {}).get("categories", "").split()),
        developer=(fp or {}).get("developer", ""), icon=(fp or {}).get("icon", ""),
        screenshots=(fp or {}).get("screenshots", []), native=row, flatpak=fp)


def _from_flatpak(fp: dict) -> Entry:
    return Entry(
        key=f"fp:{fp['app_id']}", name=fp["name"], summary=fp.get("summary", ""),
        description=fp.get("description", ""), homepage=fp.get("homepage", ""),
        license=fp.get("license", ""), categories=fp.get("categories", "").split(),
        developer=fp.get("developer", ""), icon=fp.get("icon", ""),
        screenshots=fp.get("screenshots", []), flatpak=fp)


def browse(query: str = "", *, category: str | None = None, arch: str = "amd64",
           source: str = "all", limit: int = 120, portage_db: str | None = None,
           flathub_db: str | None = None) -> list[Entry]:
    """Entries matching *query* (every word), newest relevance first. *source* is ``all`` |
    ``native`` | ``flatpak``. A missing index just contributes nothing: the page says which
    catalog still needs fetching (:func:`status`)."""
    fps = flathub_catalog.search(query, category=category, limit=limit * 2, db=flathub_db) \
        if flathub_catalog.status(flathub_db)["present"] and source in ("all", "flatpak") else []
    rows = portage_catalog.search(query, category=category, arch=arch, limit=limit * 2, db=portage_db) \
        if portage_catalog.status(portage_db)["present"] and source in ("all", "native") else []
    out: list[Entry] = []
    used: set[str] = set()
    for r in rows:
        fp = flathub_catalog.link(r, fps) if fps else None
        if fp:
            used.add(fp["app_id"])
        out.append(_from_portage(r, fp))
    if source != "native":
        out += [_from_flatpak(f) for f in fps if f["app_id"] not in used]
    # Programs on both sides first (the ones with a real choice), then by name.
    out.sort(key=lambda e: (-(len(e.sources)), e.name.lower()))
    return out[:limit]


def status() -> dict:
    """Both catalogs' state, for the page's header ("Portage: 19,453 packages, 2 days old")."""
    return {"portage": portage_catalog.status(), "flathub": flathub_catalog.status()}


def options(entry: Entry, cfg) -> list[dict]:
    """``[{"delivery", "ok", "why", "stability"}]`` for each way this entry can be installed.

    ``ok`` is False with a ``why`` when the delivery does not exist for the image's arch
    (not keyworded, masked, or a Flathub app built for another arch). A ``testing`` native
    package is ok but says so: it needs ``~arch`` in package.accept_keywords, which the Desktop
    step's emerge --pretend check then offers to add."""
    arch = desktop_spec.image_arch(cfg)
    out = []
    if entry.native:
        st = portage_catalog.arch_status(entry.native.get("keywords", ""), arch)
        why = ""
        if st == "masked":
            why = f"Not available on {arch}: its keywords mark it unsupported there."
        elif st == "none":
            why = f"Not keyworded for {arch} (no build for this architecture in the tree)."
        out.append({"delivery": "native", "ok": st in ("stable", "testing"), "why": why, "stability": st})
    if entry.flatpak:
        arches = entry.flatpak.get("arches") or []
        want = {"amd64": "x86_64", "arm64": "aarch64"}.get(arch, arch)
        ok = want in arches
        out.append({"delivery": "flatpak", "ok": ok,
                    "why": "" if ok else f"Built for {', '.join(arches)} only, not {want}.",
                    "stability": "stable"})
    return out


def to_app(entry: Entry, delivery: str) -> desktop_spec.DesktopApp:
    """The Desktop step's own app record for *entry* delivered as *delivery*."""
    if delivery == "native" and entry.native:
        cp = entry.native["cp"]
        return desktop_spec.DesktopApp(id=cp, label=entry.name, delivery="native", atom=cp)
    if delivery == "flatpak" and entry.flatpak:
        return desktop_spec.DesktopApp(id=entry.flatpak["app_id"], label=entry.name, delivery="flatpak",
                                       flatpak=entry.flatpak["app_id"])
    raise ValueError(f"{entry.name} cannot be installed as {delivery}")


def spec_add(spec: desktop_spec.DesktopSpec, entry: Entry, delivery: str) -> bool:
    """Add *entry* to *spec* in memory; False when that package is already there."""
    app = to_app(entry, delivery)
    for a in spec.apps:
        if a.delivery == app.delivery and a.token() == app.token():
            return False
    spec.apps.append(app)
    return True


def spec_remove(spec: desktop_spec.DesktopSpec, entry: Entry, delivery: str) -> bool:
    app = to_app(entry, delivery)
    keep = [a for a in spec.apps if not (a.delivery == app.delivery and a.token() == app.token())]
    if len(keep) == len(spec.apps):
        return False
    spec.apps = keep
    return True


def spec_installed(spec: desktop_spec.DesktopSpec, entry: Entry) -> list[str]:
    """Which deliveries of *entry* the spec already carries."""
    have = {(a.delivery, a.token()) for a in spec.apps}
    out = []
    if entry.native and ("native", entry.native["cp"]) in have:
        out.append("native")
    if entry.flatpak and any(d == "flatpak" and t.endswith(":" + entry.flatpak["app_id"]) for d, t in have):
        out.append("flatpak")
    return out


def add_to_spec(cfg, entry: Entry, delivery: str) -> bool:
    """Add the entry to the image's Desktop spec; False when that package is already there
    (same atom or Flatpak id, whichever delivery)."""
    app = to_app(entry, delivery)
    spec = desktop_spec.spec_of(cfg)
    for a in spec.apps:
        if a.delivery == app.delivery and a.token() == app.token():
            return False
    spec.apps.append(app)
    desktop_spec.store(cfg, spec)
    return True


def remove_from_spec(cfg, entry: Entry, delivery: str) -> bool:
    app = to_app(entry, delivery)
    spec = desktop_spec.spec_of(cfg)
    keep = [a for a in spec.apps if not (a.delivery == app.delivery and a.token() == app.token())]
    if len(keep) == len(spec.apps):
        return False
    spec.apps = keep
    desktop_spec.store(cfg, spec)
    return True


def installed(cfg, entry: Entry) -> list[str]:
    """Which deliveries of *entry* the image's spec already carries."""
    spec = desktop_spec.spec_of(cfg)
    have = {(a.delivery, a.token()) for a in spec.apps}
    out = []
    if entry.native and ("native", entry.native["cp"]) in have:
        out.append("native")
    if entry.flatpak and any(d == "flatpak" and t.endswith(":" + entry.flatpak["app_id"]) for d, t in have):
        out.append("flatpak")
    return out
