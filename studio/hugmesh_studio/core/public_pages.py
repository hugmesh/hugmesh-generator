"""A domain's public static pages (hugmesh-host-shell ``assets/pages/``): the menu entries
and their HTML that the domain's web shell lists for everyone, signed in or not.

Qt-free. This module owns the ONE definition of what a page is, so the GUI page, the text face,
the saved config and the front door's files cannot disagree: the slug rule is the shell's own
(``PAGE_SLUG_RE`` in ``pages.service.ts``: it becomes a route AND a file name), and the limits
match what the shell reads (12 entries, a title of at most 60 characters).

A page is a ``dict`` with three string keys: ``slug``, ``title`` and ``html`` (the body, written
by the operator and shown by the shell in a fully sandboxed iframe, never inline), and an
optional fourth, ``audience``, who may open it (see ``AUDIENCES``; absent means ``public``).
The shell lists and routes a page by audience. That is a navigation rule, not access control:
the page file is a static asset, so a page must never hold anything secret.
"""
from __future__ import annotations

import html as _html
import json
import re
from typing import Any, Iterable, Mapping

from . import markdown_lite

#: The shell's slug rule, character for character.
SLUG_RE = re.compile(r"^[a-z0-9][a-z0-9-]{0,39}$")
#: The shell reads at most this many entries; a menu is not a catalogue.
MAX_PAGES = 12
TITLE_MAX = 60
#: One page's HTML, in characters: it is a static page, not a document store, and every byte of
#: it rides the saved config and the mesh manifest.
HTML_MAX = 64 * 1024
KEYS = ("slug", "title", "html")
#: Who may open a page. ``public``: anyone, signed in or not. ``guests``: only signed-out
#: visitors. ``members``: any signed-in account. ``mod`` / ``admin`` / ``superadmin``: that
#: role or above. The shell's own rule (``pages.service.ts``), word for word.
AUDIENCES = ("public", "guests", "members", "mod", "admin", "superadmin")
DEFAULT_AUDIENCE = "public"


def slugify(title: str) -> str:
    """A slug from a title: lowercase ASCII letters and digits joined by single dashes, cut to
    the shell's length. "" when nothing usable is left (the caller asks for a slug instead)."""
    s = re.sub(r"[^a-z0-9]+", "-", (title or "").lower()).strip("-")
    return s[:40].rstrip("-")


def text_to_html(text: str) -> str:
    """Plain text as HTML paragraphs: escaped, a blank line between paragraphs, a newline inside
    one as <br>. For the text face, where a body is typed on one line or loaded from a file."""
    paras = [p.strip() for p in re.split(r"\n\s*\n", (text or "").strip()) if p.strip()]
    return "\n".join("<p>" + _html.escape(p).replace("\n", "<br>\n") + "</p>" for p in paras)


def page_problem(page: Mapping[str, Any]) -> str:
    """"" when ``page`` is usable, else the first reason, in words a person can act on."""
    slug, title, body = (page.get(k) for k in KEYS)
    if not isinstance(slug, str) or not SLUG_RE.fullmatch(slug):
        return (f"the page address {slug!r} must be lowercase letters, digits and dashes, "
                "start with a letter or digit, and be at most 40 characters")
    if not isinstance(title, str) or not title.strip():
        return f"page {slug!r} needs a title"
    if len(title.strip()) > TITLE_MAX:
        return f"page {slug!r}: the title is longer than {TITLE_MAX} characters"
    if not isinstance(body, str):
        return f"page {slug!r}: the body must be text"
    if len(body) > HTML_MAX:
        return f"page {slug!r}: the body is longer than {HTML_MAX // 1024} KiB"
    if "\x00" in body:
        return f"page {slug!r}: the body has a NUL byte"
    aud = page.get("audience", DEFAULT_AUDIENCE)
    if aud not in AUDIENCES:
        return f"page {slug!r}: the audience must be one of {', '.join(AUDIENCES)}"
    return ""


def pages_problems(pages: Iterable[Mapping[str, Any]] | None) -> list[str]:
    """Every problem with a domain's page list, one line each; [] when it is fine."""
    out: list[str] = []
    seen: set[str] = set()
    rows = list(pages or [])
    if len(rows) > MAX_PAGES:
        out.append(f"at most {MAX_PAGES} pages per domain (this has {len(rows)})")
    for row in rows:
        if not isinstance(row, Mapping):
            out.append("a page must be a slug, a title and a body")
            continue
        why = page_problem(row)
        if why:
            out.append(why)
        elif row["slug"] in seen:
            out.append(f"the page address {row['slug']!r} is used twice")
        else:
            seen.add(row["slug"])
    return out


def clean(pages: Any) -> list[dict[str, str]]:
    """The list as a config stores it: only the three keys, each a string, titles stripped, in
    the order given. Lenient (no raising): a junk row is dropped, and ``pages_problems`` is what
    says so. Used by every route that loads a saved row."""
    out: list[dict[str, str]] = []
    for row in pages if isinstance(pages, (list, tuple)) else []:
        if not isinstance(row, Mapping):
            continue
        item = {"slug": str(row.get("slug") or ""),
                "title": str(row.get("title") or "").strip(),
                "html": str(row.get("html") or "")}
        aud = str(row.get("audience") or DEFAULT_AUDIENCE)
        if aud != DEFAULT_AUDIENCE:                 # omit when default, like every other field
            item["audience"] = aud                  # (an unknown value stays, so it is reported)
        out.append(item)
    return out


def index_json_text(pages: Iterable[Mapping[str, Any]]) -> str:
    """``assets/pages/index.json`` as the shell reads it: slug and title only (the HTML is in
    its own file), in the order the domain set."""
    rows = []
    for p in pages:
        row = {"slug": p["slug"], "title": p["title"].strip()}
        if p.get("audience", DEFAULT_AUDIENCE) != DEFAULT_AUDIENCE:
            row["audience"] = p["audience"]
        rows.append(row)
    return json.dumps({"pages": rows}, indent=2, ensure_ascii=False) + "\n"


# ── editing a list (shared by the GUI editor and the text face) ───────────────────────────
USAGE = ("pages: pg add SLUG TITLE... | pg title SLUG TITLE... | pg text SLUG TEXT... | pg md SLUG MARKDOWN... | "
         "pg html SLUG @FILE | pg audience SLUG WHO | pg rm SLUG | pg up SLUG | pg down SLUG | pg list")


def _find(pages: list[dict[str, str]], slug: str) -> int:
    return next((i for i, p in enumerate(pages) if p["slug"] == slug), -1)


def add(pages: list[dict[str, str]], slug: str, title: str,
        html: str = "") -> list[dict[str, str]]:
    """``pages`` plus one new page; raises ValueError with the reason (never a partial add)."""
    slug, title = (slug or "").strip(), (title or "").strip()
    if _find(pages, slug) >= 0:
        raise ValueError(f"there is already a page {slug!r}")
    new = {"slug": slug, "title": title,
           "html": html or f"<p>{_html.escape(title)}</p>"}
    problems = pages_problems([*pages, new])
    if problems:
        raise ValueError(problems[0])
    return [*pages, new]


def update(pages: list[dict[str, str]], which: str, /, **fields: str) -> list[dict[str, str]]:
    """``pages`` with the page ``which`` (by slug) changed: title, html, or slug itself;
    ValueError says why not."""
    i = _find(pages, which)
    if i < 0:
        raise ValueError(f"no page {which!r}")
    rows = [dict(p) for p in pages]
    for k, v in fields.items():
        if k not in (*KEYS, "audience"):
            raise ValueError(f"unknown page field {k!r}")
        rows[i][k] = (v or "").strip() if k != "html" else (v or "")
        if k == "audience" and rows[i][k] == DEFAULT_AUDIENCE:
            del rows[i][k]
    problems = pages_problems(rows)
    if problems:
        raise ValueError(problems[0])
    return rows


def remove(pages: list[dict[str, str]], slug: str) -> list[dict[str, str]]:
    if _find(pages, slug) < 0:
        raise ValueError(f"no page {slug!r}")
    return [dict(p) for p in pages if p["slug"] != slug]


def move(pages: list[dict[str, str]], slug: str, delta: int) -> list[dict[str, str]]:
    """The page one place up (-1) or down (+1) in the menu; the ends stay put."""
    i = _find(pages, slug)
    if i < 0:
        raise ValueError(f"no page {slug!r}")
    rows = [dict(p) for p in pages]
    j = max(0, min(len(rows) - 1, i + delta))
    rows.insert(j, rows.pop(i))
    return rows


def apply_command(pages: list[dict[str, str]], line: str,
                  read_file=None) -> tuple[list[dict[str, str]], str]:
    """One text-face command over a page list: ``(new_pages, message)``. Never raises: a
    refusal returns the list unchanged and the reason as the message. ``read_file(path)`` is
    the caller's reader for ``html SLUG @FILE`` (None = files are not offered)."""
    parts = (line or "").split()
    verb = parts[0].lower() if parts else "list"
    try:
        if verb == "list":
            return pages, ("; ".join(f"{p['slug']} ({p['title']})" for p in pages)
                           or "no pages yet. " + USAGE)
        if len(parts) < 2:
            return pages, USAGE
        slug, rest = parts[1], " ".join(parts[2:])
        if verb == "add":
            if not rest:
                return pages, "give the page a title: pg add SLUG TITLE..."
            return add(pages, slug, rest), f"added {slug!r}; set its body with pg text / pg html"
        if verb == "title":
            return update(pages, slug, title=rest), f"{slug!r} retitled"
        if verb == "text":
            return update(pages, slug, html=text_to_html(rest)), f"{slug!r} body set"
        if verb == "md":
            # one line of Markdown, "\n" for a line break (a long body comes from a file below)
            return (update(pages, slug, html=markdown_lite.to_html(rest.replace("\\n", "\n"))),
                    f"{slug!r} body set from Markdown")
        if verb == "html":
            if not rest.startswith("@") or read_file is None:
                return pages, "pg html SLUG @FILE reads the body from a file"
            path = rest[1:]
            body = read_file(path)
            if path.lower().endswith((".md", ".markdown")):
                body = markdown_lite.to_html(body)
            return update(pages, slug, html=body), f"{slug!r} body read from {path}"
        if verb == "audience":
            who = rest.strip().lower()
            if who not in AUDIENCES:
                return pages, f"audience is one of: {', '.join(AUDIENCES)}"
            return update(pages, slug, audience=who), f"{slug!r} is now for: {who}"
        if verb == "rm":
            return remove(pages, slug), f"removed {slug!r}"
        if verb in ("up", "down"):
            return move(pages, slug, -1 if verb == "up" else 1), f"moved {slug!r} {verb}"
    except (ValueError, OSError) as exc:
        return pages, str(exc)
    return pages, USAGE
