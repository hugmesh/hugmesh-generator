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


def last_domains(generator_dir: str | os.PathLike) -> tuple[str, ...]:
    """The names the tunnel published last time it went up, until it is taken down
    (the script writes them on up and removes them on down). () when it never went
    up or was taken offline."""
    try:
        text = (state_dir(generator_dir) / "domains").read_text(encoding="utf-8")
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


def _env(https_port: int | None, extra: dict | None = None) -> dict:
    env = dict(os.environ)
    env["TUNNEL_LANE"] = "stack"
    if https_port:
        env["PUBLIC_HTTPS_PORT"] = str(int(https_port))
    env.update(extra or {})
    return env


def up_command(generator_dir, domains, *, access_confirmed: bool,
               https_port: int | None = None) -> tuple[list[str], dict]:
    """The argv + env that publish ``domains``. ``access_confirmed`` is the operator's
    own statement (a box they tick); without it the script refuses, as it should."""
    extra = {"STACK_TUNNEL_DOMAINS": " ".join(clean_domains(domains)),
             "STACK_TUNNEL_ACCESS_CONFIRMED": "1" if access_confirmed else ""}
    return (["bash", SCRIPT_REL, "up"], _env(https_port, extra))


def down_command(generator_dir, *, https_port: int | None = None) -> tuple[list[str], dict]:
    return (["bash", SCRIPT_REL, "down"], _env(https_port))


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
               timeout: float = 20.0) -> LiveState:
    """Ask the script whether the stack's tunnel is up and connected. Never raises."""
    script = Path(generator_dir) / SCRIPT_REL
    if not script.is_file():
        return LiveState(None, "this checkout has no stack tunnel script")
    argv, env = (["bash", SCRIPT_REL, "status"], _env(https_port))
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
