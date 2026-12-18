"""A small, SAFE Markdown to HTML converter for a domain's public pages.

Qt-free, no dependencies. The subset is the one the admin console's Markdown mode offers (the
same rules, so a body means the same thing wherever it was written): headings ``#``..``###``,
paragraphs, ``**bold**``, ``*italic*``, ``code``, fenced code blocks, ``-``/``*`` and ``1.``
lists, ``>`` quotes, ``---`` rules and ``[text](url)`` links.

Safety: raw HTML in the source is never passed through (it is escaped), and a link is kept only
when its address is http, https, mailto or a relative path; anything else (``javascript:``,
``data:``) is written as plain text. The page is still shown by the shell in a fully sandboxed
iframe; this is the first line of defence, not the only one.
"""
from __future__ import annotations

import html as _html
import re

_SAFE_URL = re.compile(r"^(https?://|mailto:|/|\./|\.\./|#)", re.I)
_LINK = re.compile(r"\[([^\]]+)\]\(([^)\s]+)\)")
_CODE = re.compile(r"`([^`]+)`")
_BOLD = re.compile(r"\*\*([^*]+)\*\*")
_ITAL = re.compile(r"(?<![*\w])\*([^*\n]+)\*(?![*\w])")
_OL = re.compile(r"^\d+[.)]\s+(.*)$")
_UL = re.compile(r"^[-*+]\s+(.*)$")
_HEAD = re.compile(r"^(#{1,3})\s+(.*?)\s*#*\s*$")


def _inline(text: str) -> str:
    """Inline markup over escaped text. Code spans are lifted out first so their content is
    never re-interpreted."""
    codes: list[str] = []

    def lift(m: re.Match) -> str:
        codes.append("<code>" + _html.escape(m.group(1), quote=False) + "</code>")
        return f"\x00{len(codes) - 1}\x00"

    s = _CODE.sub(lift, text)
    s = _html.escape(s, quote=False)

    def link(m: re.Match) -> str:
        label, url = m.group(1), _html.unescape(m.group(2))
        if not _SAFE_URL.match(url):
            return label                              # unsafe address: keep the words only
        return f'<a href="{_html.escape(url, quote=True)}" rel="noopener noreferrer">{label}</a>'

    s = _LINK.sub(link, s)
    s = _BOLD.sub(r"<strong>\1</strong>", s)
    s = _ITAL.sub(r"<em>\1</em>", s)
    return re.sub(r"\x00(\d+)\x00", lambda m: codes[int(m.group(1))], s)


def to_html(source: str) -> str:
    """Markdown ``source`` as HTML (blocks joined by newlines); "" for blank input."""
    lines = (source or "").replace("\r\n", "\n").replace("\r", "\n").split("\n")
    out: list[str] = []
    para: list[str] = []
    i = 0

    def flush() -> None:
        if para:
            out.append("<p>" + "<br>\n".join(_inline(x) for x in para) + "</p>")
            para.clear()

    while i < len(lines):
        line = lines[i]
        stripped = line.strip()
        if stripped.startswith("```"):                  # fenced code block
            flush()
            i += 1
            block: list[str] = []
            while i < len(lines) and not lines[i].strip().startswith("```"):
                block.append(lines[i])
                i += 1
            out.append("<pre><code>" + _html.escape("\n".join(block), quote=False) + "</code></pre>")
            i += 1
            continue
        if not stripped:
            flush()
        elif re.fullmatch(r"(-{3,}|\*{3,}|_{3,})", stripped):
            flush()
            out.append("<hr>")
        elif _HEAD.match(stripped):
            flush()
            m = _HEAD.match(stripped)
            n = len(m.group(1))
            out.append(f"<h{n}>{_inline(m.group(2))}</h{n}>")
        elif stripped.startswith(">"):
            flush()
            quote = [re.sub(r"^>\s?", "", lines[i].strip())]
            while i + 1 < len(lines) and lines[i + 1].strip().startswith(">"):
                i += 1
                quote.append(re.sub(r"^>\s?", "", lines[i].strip()))
            out.append("<blockquote>" + to_html("\n".join(quote)) + "</blockquote>")
        elif _UL.match(stripped) or _OL.match(stripped):
            flush()
            ordered = bool(_OL.match(stripped))
            rx = _OL if ordered else _UL
            items: list[str] = []
            while i < len(lines) and rx.match(lines[i].strip()):
                items.append(rx.match(lines[i].strip()).group(1))
                i += 1
            tag = "ol" if ordered else "ul"
            out.append(f"<{tag}>" + "".join(f"<li>{_inline(t)}</li>" for t in items) + f"</{tag}>")
            continue
        else:
            para.append(stripped)
        i += 1
    flush()
    return "\n".join(out)
