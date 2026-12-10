"""A domain's public static pages (hugmesh-host-shell ``assets/pages/``): the menu entries
and their HTML that the domain's web shell lists for everyone, signed in or not.

Qt-free. This module owns the ONE definition of what a page is, so the GUI page, the text face,
the saved config and the front door's files cannot disagree: the slug rule is the shell's own
(``PAGE_SLUG_RE`` in ``pages.service.ts``: it becomes a route AND a file name), and the limits
match what the shell reads (12 entries, a title of at most 60 characters).

A page is a ``dict`` with three string keys: ``slug``, ``title`` and ``html`` (the body, written
by the operator and shown by the shell in a fully sandboxed iframe, never inline).
"""
from __future__ import annotations

import html as _html
import json
import re
from typing import Any, Iterable, Mapping

#: The shell's slug rule, character for character.
SLUG_RE = re.compile(r"^[a-z0-9][a-z0-9-]{0,39}$")
#: The shell reads at most this many entries; a menu is not a catalogue.
MAX_PAGES = 12
TITLE_MAX = 60
#: One page's HTML, in characters: it is a static page, not a document store, and every byte of
#: it rides the saved config and the mesh manifest.
HTML_MAX = 64 * 1024
KEYS = ("slug", "title", "html")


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
        out.append({"slug": str(row.get("slug") or ""),
                    "title": str(row.get("title") or "").strip(),
                    "html": str(row.get("html") or "")})
    return out


def index_json_text(pages: Iterable[Mapping[str, Any]]) -> str:
    """``assets/pages/index.json`` as the shell reads it: slug and title only (the HTML is in
    its own file), in the order the domain set."""
    rows = [{"slug": p["slug"], "title": p["title"].strip()} for p in pages]
    return json.dumps({"pages": rows}, indent=2, ensure_ascii=False) + "\n"
