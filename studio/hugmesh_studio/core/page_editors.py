"""The page editors' GitHub connection, set once in the Studio (hugmesh-generator#1609, phase 1).

The admin console's two web editors (a domain's public pages, and its apps' settings) open a pull
request on GitHub when an admin saves (hugmesh-admin-bff-api ``contentedit``). Until now they
shipped dark: the operator had to hand-make a ConfigMap and a Secret on a running mesh. This
module owns the ONE definition of the setting that turns them on at setup:

* ``org``: the GitHub organisation that holds both repositories (GitHub's login rule);
* ``pages_repo``: the repository that holds a domain's public pages. ``{domain}`` in the name is
  the domain with its dots as dashes, so each domain can have its own repository (the admin
  service's own default is ``hugmesh-host-shell-{domain}``);
* ``settings_repo``: the repository that holds the apps' settings (optional; without it only the
  pages editor is on);
* ``token_file`` (the Docker lane only): the path of a file on this computer that holds the
  fine-grained GitHub token. The Studio never reads, copies or saves the token itself: the
  compose overlay mounts that file into the admin service as a secret (by reference). A cluster
  build carries no token at all: the operator puts it in the cluster's
  ``admin-bff-contentedit-token`` secret (key ``token``).

Two consumers, one rule each, so the Studio, the builder and the Docker lane cannot disagree:

* a mesh NODE image: :func:`builder_value` is the ``--page-editors`` value
  (scripts/_page-editors-lib.sh), which the builder writes into the admin service's seed
  ConfigMap;
* the Docker lane: :func:`compose_overlay` is ``tests/stack/.compose.page-editors.yaml``
  (gitignored, picked up by the Makefile's ``$(wildcard)``), written on every bring-up and
  removed when the setting is off.

Qt-free. Every key is OMIT-WHEN-EMPTY, so a config that never met the setting keeps its bytes.
"""
from __future__ import annotations

import json
import os
import re
from typing import Any, Mapping

KEYS = ("org", "pages_repo", "settings_repo", "token_file")
#: The keys an image build carries (a cluster never takes a token path from the Studio).
IMAGE_KEYS = ("org", "pages_repo", "settings_repo")

#: GitHub's organisation login rule (the same as config.GITHUB_ORG_RE).
ORG_RE = re.compile(r"^[A-Za-z0-9](?:[A-Za-z0-9]|-(?=[A-Za-z0-9])){0,38}$")
#: A repository name: GitHub allows letters, digits, '.', '-' and '_', at most 100 characters.
REPO_NAME_RE = re.compile(r"^[A-Za-z0-9._-]{1,100}$")
DOMAIN_TOKEN = "{domain}"

#: The admin service's three settings (its own names, hugmesh-admin-bff-api ContentEditConfig).
MODE_PROPERTY = "app.contentedit.mode"
PAGES_PROPERTY = "app.contentedit.pages.repo"
SETTINGS_PROPERTY = "app.contentedit.attributes.repo"
MODE = "pull-request"

#: The Docker lane's overlay, relative to the generator checkout (gitignored, like
#: tests/stack/.compose.limits.yaml).
OVERLAY_RELPATH = os.path.join("tests", "stack", ".compose.page-editors.yaml")
COMPOSE_SERVICE = "hugmesh-admin-bff-api"
SECRET_NAME = "hugmesh_contentedit_github_token"
TOKEN_MOUNT = "/run/secrets/" + SECRET_NAME


def clean(raw: Any, keys: tuple = KEYS) -> dict:
    """The setting as stored: only the known ``keys``, each a stripped non-empty string. Anything
    else (a hand-edited record) is dropped, never turned into a value."""
    if not isinstance(raw, Mapping):
        return {}
    out: dict = {}
    for k in keys:
        v = raw.get(k)
        if isinstance(v, str) and v.strip():
            out[k] = v.strip()
    return out


def _repo_problem(what: str, name: str) -> str:
    probe = name.replace(DOMAIN_TOKEN, "x")
    if "/" in name:
        return f"the {what} is a repository name inside the organisation, without the 'owner/' part"
    if probe in (".", "..") or not REPO_NAME_RE.fullmatch(probe):
        return (f"the {what} {name!r} is not a GitHub repository name (letters, digits, '.', '-' "
                f"and '_', at most 100 characters; {DOMAIN_TOKEN} stands for the domain)")
    return ""


def problems(raw: Any, keys: tuple = KEYS) -> list[str]:
    """Every reason the setting cannot be used, one line each; [] when it is fine or empty."""
    if raw is None or raw == {}:
        return []
    if not isinstance(raw, Mapping):
        return ["the page editors setting must be an object with org, pages_repo and settings_repo"]
    out: list[str] = []
    for k in raw:
        if k not in keys:
            out.append(f"the page editors setting has no {k!r} (known: {', '.join(keys)})")
        elif raw[k] is not None and not isinstance(raw[k], str):
            out.append(f"the page editors {k} must be text")
    pe = clean(raw, keys)
    if not pe:
        return out
    org = pe.get("org", "")
    if not org:
        out.append("the page editors need the GitHub organisation that holds the repositories")
    elif not ORG_RE.fullmatch(org):
        out.append(f"{org!r} is not a GitHub organisation (letters, digits and single hyphens, "
                   "at most 39 characters)")
    if not pe.get("pages_repo"):
        out.append("the page editors need the name of the pages repository")
    for k, what in (("pages_repo", "pages repository"), ("settings_repo", "settings repository")):
        if pe.get(k):
            why = _repo_problem(what, pe[k])
            if why:
                out.append(why)
    tf = pe.get("token_file", "")
    if tf and not os.path.isabs(tf):
        out.append("the token file must be a full path (it is mounted into the admin service)")
    return out


def enabled(raw: Any, keys: tuple = KEYS) -> bool:
    """True when the setting turns the editors on: an organisation and a pages repository, and
    nothing wrong with it."""
    pe = clean(raw, keys)
    return bool(pe.get("org") and pe.get("pages_repo")) and not problems(raw, keys)


def pages_slug(raw: Any) -> str:
    pe = clean(raw)
    return f"{pe['org']}/{pe['pages_repo']}" if pe.get("org") and pe.get("pages_repo") else ""


def settings_slug(raw: Any) -> str:
    pe = clean(raw)
    return f"{pe['org']}/{pe['settings_repo']}" if pe.get("org") and pe.get("settings_repo") else ""


def builder_value(raw: Any) -> str:
    """The ``--page-editors`` value: ``<org>/<pages repo>[,<org>/<settings repo>]``; "" when the
    setting is off or wrong (the builder then gets no flag, so the editors ship dark as before)."""
    if not enabled(raw, IMAGE_KEYS):
        return ""
    s = settings_slug(raw)
    return pages_slug(raw) + ("," + s if s else "")


def admin_settings(raw: Any) -> dict:
    """The admin service's settings the setting turns into, by their property names; {} when off."""
    if not enabled(raw):
        return {}
    out = {MODE_PROPERTY: MODE, PAGES_PROPERTY: pages_slug(raw)}
    if settings_slug(raw):
        out[SETTINGS_PROPERTY] = settings_slug(raw)
    return out


def _env_name(prop: str) -> str:
    """Spring's relaxed binding: ``app.contentedit.pages.repo`` -> ``APP_CONTENTEDIT_PAGES_REPO``."""
    return re.sub(r"[.-]", "_", prop).upper()


def _yaml(v: str) -> str:
    """A double-quoted scalar YAML reads verbatim, with compose's ``$`` interpolation escaped."""
    return json.dumps(v.replace("$", "$$"))


def compose_overlay(raw: Any) -> str:
    """The Docker lane's overlay text, or "" when the setting is off.

    It sets the admin service's three settings as environment variables and, when a token file is
    named, mounts that file as a compose secret and names it in
    ``app.contentedit.github.token-file``. The token never enters the environment, the overlay or
    ``docker inspect``. Without a token file the editors are on but say that no token is set."""
    settings = admin_settings(raw)
    if not settings:
        return ""
    tf = clean(raw).get("token_file", "")
    lines = [
        "# GENERATED by HugMesh Studio (core/page_editors.py, hugmesh-generator#1609) on every",
        "# bring-up, and removed when the page editors are off. Do not edit or commit it.",
        "services:",
        f"  {COMPOSE_SERVICE}:",
        "    environment:",
    ]
    for prop, value in settings.items():
        lines.append(f"      {_env_name(prop)}: {_yaml(value)}")
    if tf:
        lines.append(f"      APP_CONTENTEDIT_GITHUB_TOKEN_FILE: {_yaml(TOKEN_MOUNT)}")
        lines += ["    secrets:", f"      - {SECRET_NAME}", "", "secrets:", f"  {SECRET_NAME}:",
                  f"    file: {_yaml(tf)}"]
    return "\n".join(lines) + "\n"


def overlay_path(generator_dir: str) -> str:
    return os.path.join(generator_dir, OVERLAY_RELPATH)


def write_overlay(generator_dir: str, raw: Any) -> str | None:
    """Write (or REMOVE) the Docker lane's overlay. Returns the path written, or None when the
    setting is off and the overlay is gone. Removal matters as much as writing: a stale overlay
    would keep the editors pointed at repositories the operator has since changed or removed."""
    path = overlay_path(generator_dir)
    body = compose_overlay(raw)
    if not body:
        try:
            os.remove(path)
        except FileNotFoundError:
            pass
        return None
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = f"{path}.tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        fh.write(body)
    os.replace(tmp, path)
    return path


def token_file_problem(raw: Any) -> str:
    """Why the named token file cannot be mounted right now ("" when it can, or none is named).
    Only its presence is looked at: the Studio never opens it."""
    tf = clean(raw).get("token_file", "")
    if not tf:
        return ""
    if not os.path.isfile(tf):
        return (f"the page editors' token file {tf} is not there, so the editors will say that no "
                "token is set")
    return ""


def summary(raw: Any) -> str:
    """One plain line for a plan or a review page."""
    if not clean(raw):
        return "Page editors: off (edits from the admin console are not set up)."
    if problems(raw):
        return "Page editors: not used, because " + problems(raw)[0] + "."
    line = f"Page editors: pull requests to {pages_slug(raw)}"
    if settings_slug(raw):
        line += f" (pages) and {settings_slug(raw)} (app settings)"
    return line + "."
