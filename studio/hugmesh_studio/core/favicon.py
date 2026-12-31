"""A domain's browser tab icon (hugmesh-generator#1587, phase 4: the Studio).

The admin service keeps one icon per domain in ``domain_registry`` and serves it at
``/favicon.ico`` by the request's Host (hugmesh-admin-bff-api PR 292). This module is the
Studio's half: the rules a picked file must meet, and the one stored shape every face
(the window's row, the text screen's command, the saved config, the mesh manifest)
reads.

THE RULES ARE THE ADMIN SERVICE'S, number for number (``FaviconSniffer``): PNG, ICO, GIF
or WebP, read from the bytes (the file name and its extension are never trusted),
square, 16 to 512 pixels on a side, at most 64 KiB. An ICO lists one or more pictures;
each must be square and in range, and its data must lie inside the file. SVG is refused
by name: a drawing file can carry script, and the icon is served from the mesh's own
origin. A file the Studio accepts is therefore one the admin service accepts, so a
mesh never starts with an icon it would refuse.

THE STORED SHAPE is a ``data:`` URI (``data:image/png;base64,...``): the type and the
bytes in one string, the same way the look's pictures are kept (core/brand_look.py).
``""`` means no icon of the domain's own: the platform's Mochi. Every saved shape omits
it when empty, so a config, record and manifest that never chose one keep their bytes.
The file is kept as it was picked (the admin service stores and serves the same bytes).

Pure stdlib, Qt-free, like the rest of core/.
"""
from __future__ import annotations

import base64
import binascii
import os
import struct
from dataclasses import dataclass

__all__ = ["MAX_BYTES", "MIN_PX", "MAX_PX", "TYPES", "Icon", "FaviconRefused",
           "check", "value_of", "decode", "problem", "clean", "load_file", "summary",
           "summary_of",
           "apply_command", "ROW_LABEL", "SCOPE", "ROW_DESC", "NONE_TEXT", "FILE_FILTER",
           "COMMAND"]

#: The admin service's limits (FaviconSniffer.MAX_BYTES / MIN_PX / MAX_PX).
MAX_BYTES = 64 * 1024
MIN_PX = 16
MAX_PX = 512
#: The most pictures an ICO may list (FaviconSniffer.MAX_ICO_ENTRIES).
MAX_ICO_ENTRIES = 64

#: kind -> the type it is stored and served as (FaviconSniffer.Kind).
TYPES: dict[str, str] = {"png": "image/png", "ico": "image/x-icon",
                         "gif": "image/gif", "webp": "image/webp"}
_KIND_OF_TYPE = {v: k for k, v in TYPES.items()}
_NAMES = {"png": "PNG", "ico": "ICO", "gif": "GIF", "webp": "WebP"}

ROW_LABEL = "Tab icon"
SCOPE = "web pages"
ROW_DESC = ("The small picture browsers show in the tab and the bookmark list for this "
            "domain. PNG, ICO, GIF or WebP, square, 16 to 512 pixels, at most 64 KiB. "
            "With none, the domain shows the platform's Mochi icon.")
NONE_TEXT = "none chosen: the platform's Mochi icon"
FILE_FILTER = "Icons (*.png *.ico *.gif *.webp);;All files (*)"
#: The text screen's command: ``fi PATH`` sets the icon, ``fi off`` removes it.
COMMAND = "fi"

_FORMATS = "Use a PNG, ICO, GIF or WebP file."


class FaviconRefused(ValueError):
    """The sentence every face shows inline. Always says what to do instead."""


@dataclass(frozen=True)
class Icon:
    """What a file turned out to be. For an ICO, the size of its largest picture."""
    kind: str
    width: int
    height: int
    size: int

    @property
    def mime(self) -> str:
        return TYPES[self.kind]


def _be32(b: bytes, at: int) -> int:
    return struct.unpack_from(">I", b, at)[0]


def _le16(b: bytes, at: int) -> int:
    return struct.unpack_from("<H", b, at)[0]


def _le24(b: bytes, at: int) -> int:
    return b[at] | (b[at + 1] << 8) | (b[at + 2] << 16)


def _le32(b: bytes, at: int) -> int:
    return struct.unpack_from("<I", b, at)[0]


def _damaged() -> FaviconRefused:
    return FaviconRefused("This icon file is damaged or cut short. Save it again from "
                          "the program that made it, or pick another file.")


def _need(b: bytes, n: int) -> None:
    if len(b) < n:
        raise _damaged()


def _sized(kind: str, w: int, h: int, size: int) -> Icon:
    if w != h:
        raise FaviconRefused(f"A tab icon must be square; this one is {w}x{h} pixels. "
                             "Crop or pad it to a square and pick it again.")
    if w < MIN_PX or w > MAX_PX:
        raise FaviconRefused(f"A tab icon must be {MIN_PX} to {MAX_PX} pixels on a side; "
                             f"this one is {w}x{h}. Scale it and pick it again.")
    return Icon(kind, w, h, size)


def _looks_like_markup(b: bytes) -> bool:
    """After an optional UTF-8 byte order mark and white space, the first byte is ``<``
    (FaviconSniffer.looksLikeMarkup). No accepted format starts that way."""
    i = 3 if b.startswith(b"\xef\xbb\xbf") else 0
    while i < len(b) and b[i] in b" \t\r\n":
        i += 1
    return i < len(b) and b[i] == ord("<")


def check(data: bytes, *, filename: str = "") -> Icon:
    """Say what ``data`` is, or raise :class:`FaviconRefused` with the reason a person can
    act on. ``filename`` only decorates the message: the bytes decide the type."""
    name = f" ({filename})" if filename else ""
    if not data:
        raise FaviconRefused(f"This file{name} is empty. {_FORMATS}")
    if len(data) > MAX_BYTES:
        raise FaviconRefused(f"This file{name} is {len(data):,} bytes; a tab icon may be at "
                             f"most {MAX_BYTES:,} bytes (64 KiB). Save a smaller one.")
    if _looks_like_markup(data):
        raise FaviconRefused(f"SVG and other drawing files are not accepted{name}: they can "
                             "carry script, and the icon is served from the mesh's own "
                             f"address. Save it as a PNG and pick that.")
    b = data
    if b.startswith(b"\x89PNG\r\n\x1a\n"):
        _need(b, 24)
        if b[12:16] != b"IHDR":
            raise _damaged()
        return _sized("png", _be32(b, 16), _be32(b, 20), len(b))
    if b.startswith(b"GIF87a") or b.startswith(b"GIF89a"):
        _need(b, 10)
        return _sized("gif", _le16(b, 6), _le16(b, 8), len(b))
    if b.startswith(b"\x00\x00\x01\x00"):
        _need(b, 6)
        count = _le16(b, 4)
        if count < 1 or count > MAX_ICO_ENTRIES:
            raise _damaged()
        dir_end = 6 + 16 * count
        _need(b, dir_end)
        best = 0
        for i in range(count):
            e = 6 + 16 * i
            w = b[e] or 256
            h = b[e + 1] or 256
            size = _le32(b, e + 8)
            off = _le32(b, e + 12)
            if size == 0 or off < dir_end or off + size > len(b):
                raise _damaged()
            _sized("ico", w, h, len(b))
            best = max(best, w)
        return Icon("ico", best, best, len(b))
    if b.startswith(b"RIFF") and b[8:12] == b"WEBP":
        _need(b, 30)
        d = 20
        chunk = b[12:16]
        if chunk == b"VP8 ":
            if b[d + 3:d + 6] != b"\x9d\x01\x2a":
                raise _damaged()
            return _sized("webp", _le16(b, d + 6) & 0x3FFF, _le16(b, d + 8) & 0x3FFF, len(b))
        if chunk == b"VP8L":
            if b[d] != 0x2F:
                raise _damaged()
            bits = _le32(b, d + 1)
            return _sized("webp", (bits & 0x3FFF) + 1, ((bits >> 14) & 0x3FFF) + 1, len(b))
        if chunk == b"VP8X":
            return _sized("webp", _le24(b, d + 4) + 1, _le24(b, d + 7) + 1, len(b))
        raise _damaged()
    raise FaviconRefused(f"This is not a PNG, ICO, GIF or WebP file{name} (the type is read "
                         f"from the file itself, not its name). {_FORMATS}")


def value_of(data: bytes, icon: Icon) -> str:
    """The stored shape of a checked file: a ``data:`` URI of its own type."""
    return f"data:{icon.mime};base64," + base64.b64encode(data).decode("ascii")


def decode(value) -> tuple[bytes, str]:
    """(bytes, type) of a stored value. Raises :class:`FaviconRefused` when it is not the
    stored shape; ``""`` decodes to ``(b"", "")``."""
    if value in (None, ""):
        return b"", ""
    if not isinstance(value, str) or not value.startswith("data:") or ";base64," not in value:
        raise FaviconRefused("a tab icon is kept as a data: URI (data:image/png;base64,...)")
    head, _, body = value[5:].partition(";base64,")
    if head not in _KIND_OF_TYPE:
        raise FaviconRefused(f"a tab icon's type must be one of {', '.join(TYPES.values())}, "
                             f"got {head!r}")
    try:
        data = base64.b64decode(body, validate=True)
    except (binascii.Error, ValueError):
        raise FaviconRefused("a tab icon's data: URI is not valid base64") from None
    return data, head


def problem(value) -> str:
    """"" when ``value`` is unset or a stored icon the admin service would accept, else
    the reason (the strict loader's refusal). The stored type must be the one the bytes
    are: a PNG labelled image/gif is refused, as the admin service would serve it wrong."""
    if value in (None, ""):
        return ""
    try:
        data, mime = decode(value)
        icon = check(data)
    except FaviconRefused as exc:
        return f"favicon: {exc}"
    if icon.mime != mime:
        return (f"favicon: the data: URI says {mime}, but the bytes are a "
                f"{_NAMES[icon.kind]} ({icon.mime})")
    return ""


def clean(value) -> str:
    """A stored value as itself when it passes :func:`problem`, else ``""`` (the lenient
    loaders: a hand-edited record never breaks a load, it loses only the bad icon)."""
    return value if isinstance(value, str) and value and not problem(value) else ""


def load_file(path: str) -> tuple[str, str]:
    """(stored value, sentence) for the file at ``path``: the value is ``""`` and the
    sentence says why when the file is refused or cannot be read."""
    path = os.path.expanduser((path or "").strip())
    if not path:
        return "", "No file named."
    shown = os.path.basename(path)
    try:
        with open(path, "rb") as fh:
            data = fh.read(MAX_BYTES + 1)
    except OSError as exc:
        return "", f"Could not read {shown}: {exc.strerror or exc}."
    try:
        icon = check(data, filename=shown)
    except FaviconRefused as exc:
        return "", str(exc)
    return value_of(data, icon), f"{shown}: {summary_of(icon)}."


def summary_of(icon: Icon) -> str:
    return f"a {_NAMES[icon.kind]}, {icon.width}x{icon.height} pixels, {icon.size:,} bytes"


def summary(value) -> str:
    """One line for the stored value: what it is, or :data:`NONE_TEXT`."""
    if not clean(value):
        return NONE_TEXT
    data, _mime = decode(value)
    text = summary_of(check(data))
    return text[0].upper() + text[1:]


def apply_command(current: str, arg: str) -> tuple[str, str]:
    """The text screen's ``fi`` command: ``fi PATH`` picks a file, ``fi off`` removes the
    icon, ``fi`` alone says what is set. Returns (new value, status line); a refused file
    leaves the current value as it was."""
    arg = (arg or "").strip()
    if not arg:
        return current, f"{ROW_LABEL}: {summary(current)}"
    if arg.lower() in ("off", "none", "-", "remove"):
        return "", f"{ROW_LABEL} -> {NONE_TEXT}"
    value, sentence = load_file(arg)
    if not value:
        return current, f"{ROW_LABEL} not changed: {sentence}"
    return value, f"{ROW_LABEL} -> {sentence}"
