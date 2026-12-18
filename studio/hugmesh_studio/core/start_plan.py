"""What a Start of a Docker mesh will bring up, said BEFORE it starts (the
operator's ask, 2026-12-14: "make sure that the start buttons at the bottom are
redone to make it clear which mesh is running and select which one and confirm before
starting including a prompt showing which domains are starting (internal and
external) and if it is and should try to follow its golive plan. The selected options
preselected for that mesh's services available should be selected as saved but
unselectable with an indicator saying this was changed.").

Qt-free: :func:`plan_for` turns one mesh configuration (the form's, or a saved
record's) into the lines the Start dialog (gui/pages/_start_mesh_dialog.py) shows.

* internal: where the mesh answers on THIS computer (the front door on localhost,
  and every domain name that cannot be reached from the internet: a test mesh's,
  or a local-shaped one like ``shop.test``);
* external: the public names a production mesh would publish when it goes live;
* the services each domain runs, as saved, and which of them the form CHANGED
  since the record it came from;
* the go-live plan: is it live now, and would it go live again after the start.
"""
from __future__ import annotations

import os
from dataclasses import dataclass

from . import docker_golive, saved_meshes

#: Suffixes no public DNS answers for (RFC 2606/6761/6762 and home networks): a
#: name ending in one of these is internal even on a production mesh.
INTERNAL_SUFFIXES = (".test", ".localhost", ".local", ".internal", ".lan",
                     ".home.arpa", ".invalid", ".example")


def is_internal_name(name: str) -> bool:
    n = (name or "").strip().lower().rstrip(".")
    return "." not in n or n == "localhost" or n.endswith(INTERNAL_SUFFIXES)


@dataclass(frozen=True)
class DomainLine:
    name: str
    external: bool
    services: tuple[str, ...]
    #: the form changed this domain since the saved record ("" = unchanged or new)
    changed: str = ""


@dataclass(frozen=True)
class StartPlan:
    label: str
    prod: bool
    front_door: str
    tor: bool
    domains: tuple[DomainLine, ...]
    mesh_services: str
    #: configuration fields the form changed since the record (sorted); [] = same
    changed_fields: tuple[str, ...]
    #: True when there is a record to compare with
    has_record: bool
    live_now: bool
    live_domains: tuple[str, ...]
    #: the names going live would publish (prod external names)
    go_live_domains: tuple[str, ...]
    #: why going live cannot follow the start ("" when it can)
    go_live_blocker: str
    #: tick "go live after it starts" by default: it was live, or its plan says so
    go_live_default: bool
    #: go-live is configured but no tunnel token is saved yet: the dialog asks for it
    #: once (masked) instead of blocking, and saves it for every later start
    go_live_needs_token: bool = False

    @property
    def internal(self) -> tuple[str, ...]:
        return tuple(d.name for d in self.domains if not d.external)

    @property
    def external(self) -> tuple[str, ...]:
        return tuple(d.name for d in self.domains if d.external)


def _rows(config: dict):
    """(own name, [(name, services list, row dict)]) from a to_dict-shaped config."""
    cfg = saved_meshes._boot_cfg(config)
    if cfg is None:
        return "", []
    from .local_mesh_domains import domains_from_bootstrap
    md = domains_from_bootstrap(cfg)
    own = (cfg.cluster_domain or "").strip() or cfg.resolved_domain()
    if md is None:
        return own, [(own, None)]
    return own, [((d.name or "").strip(), list(d.optional_services or []))
                 for d in md.domains if (d.name or "").strip()]


def _row_dicts(config: dict) -> dict[str, dict]:
    return {str(r.get("name") or "").strip(): dict(r)
            for r in ((config or {}).get("domains") or ()) if isinstance(r, dict)}


def _diff_rows(saved: dict, form: dict, own: str) -> dict[str, str]:
    """{domain name: what the FORM changed there since the saved record}."""
    before, now = _row_dicts(saved), _row_dicts(form)
    out: dict[str, str] = {}
    for name in set(before) | set(now):
        if not name:
            continue
        if name not in before:
            out[name] = "added on the form since saved"
        elif name not in now:
            out[name] = "removed on the form since saved"
        elif before[name].get("optional_services") != now[name].get("optional_services"):
            out[name] = "services changed on the form since saved"
        elif before[name] != now[name]:
            out[name] = "changed on the form since saved"
    return out


def plan_for(config: dict, *, label: str, saved: dict | None = None,
             form: dict | None = None, https_port: int | None = None,
             live: "docker_golive.LiveState | None" = None, has_token: bool = False,
             was_live: tuple[str, ...] = ()) -> StartPlan:
    """The Start dialog's facts for the mesh ``config`` describes (what would RUN).

    ``saved`` is the record of that mesh (None: never saved) and ``form`` the page's
    form when it holds this mesh: every domain where the two differ is marked, so the
    operator sees what the form changed whether the start runs the form (``config``
    is the form) or the saved record (``config`` is the record). ``live`` is the
    tunnel state when known, ``was_live`` the names the tunnel published last time
    (docker_golive.last_domains), ``has_token`` whether a tunnel token is saved."""
    cfg = saved_meshes._boot_cfg(config)
    prod = bool(cfg is not None and cfg.is_prod())
    tor = bool(cfg is not None and getattr(cfg, "with_tor", False))
    own, rows = _rows(config)
    compare = saved is not None and form is not None
    changed = tuple(saved_meshes.config_changes(saved, form, unrecorded_ok=True)) \
        if compare else ()
    diffs = _diff_rows(saved, form, own) if compare else {}
    shown = {name for name, _s in rows}
    lines = [DomainLine(name, prod and not is_internal_name(name),
                        tuple(str(x) for x in (svcs or ())), diffs.get(name, ""))
             for name, svcs in rows]
    # a domain the form and the record disagree on that this start does not run
    for name, why in sorted(diffs.items()):
        if name not in shown:
            lines.append(DomainLine(name, prod and not is_internal_name(name), (),
                                    why + ": not part of this start"))
    go_names = docker_golive.clean_domains(
        [d.name for d in lines if d.external and "not part of" not in d.changed])
    # A domain whose go-live was CONFIGURED (``go_live`` on its row, "Go live when ready")
    # goes live on start by default: choosing it is the consent (docs/GO-LIVE-WHEN-READY.md),
    # so the dialog opens with it ticked instead of asking again. The blockers still apply:
    # a tunnel cannot be opened without its token.
    row_dicts = _row_dicts(config)
    configured = any(str((row_dicts.get(n) or {}).get("go_live") or "").strip() for n in go_names)
    blocker = ""
    if not prod:
        blocker = "A test mesh is never published; only a production mesh goes live."
    elif not go_names:
        blocker = "This mesh has no public domain to publish."
    elif not has_token and not configured:
        blocker = ("No tunnel token is saved yet. Use Go live… once the mesh runs to "
                   "add one.")
    needs_token = bool(prod and go_names and not has_token and configured)
    port = https_port or 8488
    return StartPlan(
        label=label, prod=prod, front_door=f"https://localhost:{port}", tor=tor,
        domains=tuple(lines), mesh_services=saved_meshes.services_text_of(config),
        changed_fields=changed, has_record=saved is not None,
        live_now=bool(live and live.live),
        live_domains=tuple(live.domains if live else ()),
        go_live_domains=go_names, go_live_blocker=blocker,
        go_live_default=not blocker and (bool(was_live) or bool(live and live.live)
                                         or configured),
        go_live_needs_token=needs_token)


# ── Which mesh this checkout started last ─────────────────────────────────────
#: One small file per checkout under the Studio state dir (never in the checkout):
#: the name of the mesh the Studio last started there, so "Running now" can say
#: which mesh is up rather than "the local mesh".
STARTED_DIR = "started-mesh"


def _started_path(generator_dir):
    import hashlib
    from pathlib import Path
    from . import state_paths
    key = hashlib.sha256(os.path.realpath(str(generator_dir)).encode()).hexdigest()[:16]
    return Path(state_paths.state_dir()) / STARTED_DIR / key


def record_started(generator_dir, label: str) -> None:
    """Remember the name of the mesh just started (best effort: a state dir that
    cannot be written only loses the name, never the start)."""
    try:
        path = _started_path(generator_dir)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(" ".join(str(label).split())[:200] + "\n", encoding="utf-8")
    except (OSError, RuntimeError):
        pass


def last_started(generator_dir) -> str:
    """The name :func:`record_started` kept, or "" when there is none."""
    try:
        text = _started_path(generator_dir).read_text(encoding="utf-8")
    except (OSError, RuntimeError):
        return ""
    return " ".join(text.split())[:200]
