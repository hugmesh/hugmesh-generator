"""The Go-Live wizard's Verify step, run from this computer (2026-12-14).

The step used to be a printed checklist of ``dig`` and ``curl`` lines and a status
re-read, so pressing anything on it checked nothing about the edge. :func:`check_edge`
does the two checks the list asks for that this computer can do itself: each public
name resolves, and the domain answers over HTTPS. It cannot see from outside this
network, so a pass here is a good sign, not the final word, and the step says so.

Read-only (DNS lookups and one HEAD request per name); Qt-free; every network call goes
through a seam a test replaces.
"""
from __future__ import annotations

import socket
import ssl
import urllib.error
import urllib.request
from dataclasses import dataclass

__all__ = ["Check", "check_edge", "check_lines", "LABELS"]

#: the names the driver's records cover first (hugmesh-go-live GL_SUBDOMAINS: @ api)
LABELS = ("", "api")
TIMEOUT_S = 8


@dataclass
class Check:
    ok: bool
    line: str


def _resolve(host: str) -> list[str]:
    infos = socket.getaddrinfo(host, 443, proto=socket.IPPROTO_TCP)
    return sorted({i[4][0] for i in infos})


def _head(url: str) -> int:
    req = urllib.request.Request(url, method="HEAD")
    ctx = ssl.create_default_context()
    try:
        with urllib.request.urlopen(req, timeout=TIMEOUT_S, context=ctx) as r:
            return int(r.status)
    except urllib.error.HTTPError as e:      # an answer is an answer (401, 404 …)
        return int(e.code)


def check_edge(domain: str, *, resolve=_resolve, head=_head) -> list[Check]:
    """The checks for ``domain``: one line per name, then the HTTPS answer."""
    domain = (domain or "").strip().strip(".").lower()
    if not domain:
        return [Check(False, "No domain to check: fill it in on the Inputs step.")]
    out: list[Check] = []
    for label in LABELS:
        host = f"{label}.{domain}" if label else domain
        try:
            addrs = resolve(host)
        except (OSError, UnicodeError) as e:
            out.append(Check(False, f"{host} does not resolve from here ({e})."))
            continue
        if not addrs:
            out.append(Check(False, f"{host} does not resolve from here."))
        else:
            out.append(Check(True, f"{host} resolves to {', '.join(addrs)}."))
    url = f"https://{domain}/"
    try:
        code = head(url)
        out.append(Check(code < 500, f"{url} answered over HTTPS with status {code}."
                         + ("" if code < 500 else " The edge is reached but the mesh "
                            "behind it is not answering.")))
    except ssl.SSLError as e:
        out.append(Check(False, f"{url} answered, but its certificate was refused ({e})."))
    except (OSError, urllib.error.URLError) as e:
        reason = getattr(e, "reason", e)
        out.append(Check(False, f"{url} did not answer over HTTPS from here ({reason})."))
    return out


def check_lines(checks: list[Check]) -> list[str]:
    """The lines the step shows: each check marked, then what a pass means."""
    lines = [("OK    " if c.ok else "NOT OK ") + c.line for c in checks]
    if checks and all(c.ok for c in checks):
        lines.append("All passed from this computer. Check once from outside this "
                     "network too (a phone off Wi-Fi) before the flip.")
    return lines
