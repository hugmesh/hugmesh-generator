"""Go live for a DOCKER mesh: the stack's Cloudflare-tunnel door, read and driven.

A mesh started on the Studio's Docker route (``make stack-up``) had no way to go live
and nothing said whether it had: the go-live wizard drives ``hugmesh-go-live`` on a
NODE (a marker under /etc/hugmesh), which a compose stack does not have. The stack's
public door is a ``cloudflared`` container dialing the stack's TLS front door
(``scripts/kind-tunnel.sh`` with ``TUNNEL_LANE=stack``, ``make stack-tunnel``). This
module is the Studio's side of it:

* :func:`read_state` runs the script's ``status`` and answers live / not live / not
  known, with the domains that went live;
* :func:`save_token` puts a pasted tunnel token in the script's token file (0600,
  written atomically, never logged or echoed);
* :func:`up_command` / :func:`down_command` are the argv + env for going live and
  taking the mesh offline, run off-thread by the page.

Nothing here decides that a mesh may go public: the script refuses an unconfirmed
access statement, a domain the front door does not serve, a bad token file and a
Casdoor that still takes the factory admin login, and the page shows its words.
"""
from __future__ import annotations

import base64
import binascii
import json
import os
import re
import subprocess
import tempfile
from dataclasses import dataclass, field
from pathlib import Path

SCRIPT_REL = "scripts/kind-tunnel.sh"
STATE_REL = "tests/stack/.run/stack-tunnel"
_DOMAIN = re.compile(r"^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$")


@dataclass(frozen=True)
class LiveState:
    """``live`` is True (connected to the edge), False (no tunnel, or one that is not
    connected) or None (the check itself could not run: no docker, no script)."""
    live: bool | None
    detail: str
    domains: tuple[str, ...] = field(default_factory=tuple)

    @property
    def urls(self) -> tuple[str, ...]:
        return tuple(f"https://{d}" for d in self.domains)

    def headline(self) -> str:
        if self.live is None:
            return f"Public: not known ({self.detail})."
        if self.live:
            names = ", ".join(self.urls) or "its tunnel's hostnames"
            return f"Public: LIVE through a Cloudflare tunnel at {names}."
        return f"Public: not live. {self.detail}".strip()


def state_dir(generator_dir: str | os.PathLike) -> Path:
    return Path(generator_dir) / STATE_REL


def token_path(generator_dir: str | os.PathLike) -> Path:
    return state_dir(generator_dir) / "tunnel-token"


KIND_STATE_REL = "tests/stack/.run/kind-tunnel"


def last_domains(generator_dir: str | os.PathLike, lane: str = "stack") -> tuple[str, ...]:
    """The names the tunnel published last time it went up, until it is taken down
    (the script writes them on up and removes them on down). () when it never went
    up or was taken offline."""
    d = state_dir(generator_dir) if lane == "stack" else Path(generator_dir) / KIND_STATE_REL
    try:
        text = (d / "domains").read_text(encoding="utf-8")
    except OSError:
        return ()
    return clean_domains(text.split())


def has_token(generator_dir: str | os.PathLike) -> bool:
    p = token_path(generator_dir)
    try:
        return p.is_file() and p.stat().st_size > 0
    except OSError:
        return False


def save_token(generator_dir: str | os.PathLike, token: str) -> Path:
    """Write ``token`` to the stack tunnel's token file, owner-only, replacing any
    earlier one. Raises ValueError for an empty or multi-line value (a pasted
    paragraph is not a token); the value is never put in the message."""
    value = (token or "").strip()
    if not value or any(c.isspace() for c in value):
        raise ValueError("That is not a tunnel token: paste the single token Cloudflare "
                         "shows for the tunnel (no spaces or line breaks).")
    d = state_dir(generator_dir)
    d.mkdir(parents=True, exist_ok=True)
    os.chmod(d, 0o700)
    fd, tmp = tempfile.mkstemp(prefix=".tunnel-token.", dir=d)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w") as f:
            f.write(value + "\n")
        os.replace(tmp, token_path(generator_dir))
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    return token_path(generator_dir)


def clean_domains(domains) -> tuple[str, ...]:
    """Lower-case, de-duplicated, plain DNS names only (what the script accepts)."""
    out: list[str] = []
    for d in domains or ():
        d = str(d or "").strip().lower().rstrip(".")
        if d and _DOMAIN.match(d) and d not in out:
            out.append(d)
    return tuple(out)


#: The two local lanes a tunnel can publish: the Docker mesh (``make stack-up``) and the
#: DevOps (kind) lane. Each is a ``TUNNEL_LANE`` of scripts/kind-tunnel.sh with its own
#: container and state; the token is ONE file (the Docker lane's) for both, so a token
#: typed once serves whichever lane is running.
LANES = ("stack", "kind")
#: The port each lane's front door answers on, which the Cloudflare dashboard names as
#: the hostname's origin (the Docker lane's moves with PUBLIC_HTTPS_PORT).
KIND_HTTPS_PORT = 8443


def _env(https_port: int | None, extra: dict | None = None, *, lane: str = "stack",
         generator_dir=None) -> dict:
    if lane not in LANES:
        raise ValueError(f"lane must be one of {LANES}, not {lane!r}")
    env = dict(os.environ)
    env["TUNNEL_LANE"] = lane
    if lane == "stack":
        if https_port:
            env["PUBLIC_HTTPS_PORT"] = str(int(https_port))
    elif generator_dir is not None:
        env["KIND_TUNNEL_TOKEN_FILE"] = str(token_path(generator_dir))
    prefix = "STACK" if lane == "stack" else "KIND"
    env.update({k.replace("TUNNEL_", f"{prefix}_TUNNEL_", 1) if k.startswith("TUNNEL_")
                and k != "TUNNEL_LANE" else k: v for k, v in (extra or {}).items()})
    return env


def up_command(generator_dir, domains, *, access_confirmed: bool,
               https_port: int | None = None, lane: str = "stack") -> tuple[list[str], dict]:
    """The argv + env that publish ``domains`` on ``lane``. ``access_confirmed`` is the
    operator's own statement (a box they tick); without it the script refuses, as it
    should."""
    extra = {"TUNNEL_DOMAINS": " ".join(clean_domains(domains)),
             "TUNNEL_ACCESS_CONFIRMED": "1" if access_confirmed else ""}
    return (["bash", SCRIPT_REL, "up"],
            _env(https_port, extra, lane=lane, generator_dir=generator_dir))


def down_command(generator_dir, *, https_port: int | None = None,
                 lane: str = "stack") -> tuple[list[str], dict]:
    return (["bash", SCRIPT_REL, "down"],
            _env(https_port, lane=lane, generator_dir=generator_dir))


_UUID = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")


def check_token(token: str) -> tuple[bool, str]:
    """Is ``token`` a Cloudflare tunnel token? Read here, on this computer, nothing sent:
    a tunnel token is base64 of a small JSON object naming the account (``a``), the
    tunnel (``t``, a UUID) and its secret (``s``). The answer names the tunnel by the
    first part of its id (never the secret), so the person can match it against the
    dashboard. Whether Cloudflare still accepts it is answered when the tunnel connects
    (Go live says "not connected" for a revoked token)."""
    value = (token or "").strip()
    if not value or any(c.isspace() for c in value):
        return False, ("That is not a tunnel token: paste the single token Cloudflare shows "
                       "for the tunnel (no spaces or line breaks).")
    try:
        raw = base64.b64decode(value + "=" * (-len(value) % 4), validate=False)
        data = json.loads(raw.decode("utf-8"))
    except (binascii.Error, ValueError, UnicodeDecodeError):
        return False, ("That does not read as a Cloudflare tunnel token. Copy it again from "
                       "Zero Trust, Networks, Tunnels: the long value after --token in the "
                       "install command.")
    if not isinstance(data, dict):
        return False, "That does not read as a Cloudflare tunnel token."
    tunnel = str(data.get("t") or "").lower()
    if not data.get("a") or not data.get("s") or not _UUID.match(tunnel):
        return False, ("That token is missing its tunnel, account or secret part. Copy the "
                       "whole token again from the Cloudflare dashboard.")
    return True, (f"Token OK: it is for the tunnel whose id starts {tunnel[:8]}. Check that this is the tunnel "
                  "whose public hostnames point at this mesh.")


def saved_token_check(generator_dir) -> tuple[bool, str]:
    """:func:`check_token` for the token already saved for this mesh."""
    try:
        return check_token(token_path(generator_dir).read_text(encoding="utf-8"))
    except OSError:
        return False, "No token is saved for this mesh yet."


def parse_status(rc: int, out: str) -> LiveState:
    text = (out or "").strip()
    domains: tuple[str, ...] = ()
    for line in text.splitlines():
        if line.startswith("domains:"):
            domains = clean_domains(line.split(":", 1)[1].split())
    if rc == 0 and "running and connected" in text:
        return LiveState(True, "connected to the Cloudflare edge", domains)
    if "not running" in text:
        return LiveState(False, "No tunnel is running for this mesh.")
    if "NOT connected" in text or "did not answer" in text:
        return LiveState(False, "Its tunnel is running but not connected to Cloudflare "
                                "(a wrong or revoked token, or no network).")
    first = text.splitlines()[0] if text else f"exit {rc}"
    return LiveState(None, first)


def read_state(generator_dir, *, https_port: int | None = None, runner=None,
               timeout: float = 20.0, lane: str = "stack") -> LiveState:
    """Ask the script whether the stack's tunnel is up and connected. Never raises."""
    script = Path(generator_dir) / SCRIPT_REL
    if not script.is_file():
        return LiveState(None, "this checkout has no stack tunnel script")
    argv, env = (["bash", SCRIPT_REL, "status"],
                 _env(https_port, lane=lane, generator_dir=generator_dir))
    run = runner or subprocess.run
    try:
        r = run(argv, cwd=str(generator_dir), env=env, capture_output=True, text=True,
                timeout=timeout)
    except FileNotFoundError:
        return LiveState(None, "bash is not available")
    except subprocess.TimeoutExpired:
        return LiveState(None, "the check did not answer in time")
    except Exception as e:                      # noqa: BLE001 - a status line, never a crash
        return LiveState(None, f"the check failed: {type(e).__name__}")
    return parse_status(r.returncode, (r.stdout or "") + (r.stderr or ""))
