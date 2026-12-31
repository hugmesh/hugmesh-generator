"""App attributes: the settings of an app that an operator may preview and edit, per domain
(Qt-free). Decisions: generator issue #1319.

An app DECLARES what is editable (``SCHEMAS``); nothing else about it is exposed. A schema row is
``{key, label, type, default, help, restart, env, ...}``:

* ``type``: ``string`` (``max`` chars, optional ``pattern``), ``int`` (``min``/``max``), ``bool``,
  ``enum`` (``choices``) or ``secretref``.
* ``secretref`` is a SECRET BY REFERENCE ONLY: the value is the NAME of a Vault/Kubernetes secret,
  never the secret. It is validated as a name, and ``describe`` never prints a value for it.
* ``env``: the environment variable the docker lane sets (``env_overlay``); a cluster lane maps the
  same key to its values file in the BFF (not here).
* ``restart``: ``none`` or ``rollout`` (the app restarts to pick it up).

Every app of the per-domain catalogue has an entry, so a missing schema is a bug (a test pins
that). An app with nothing to edit has an empty ``attributes`` list and says why in ``note``:
declared and empty is different from undeclared.

Values are stored on ``Domain.app_attributes`` as ``{app: {key: value}}`` and only when they
differ from the default (omit-when-default), so a domain that edits nothing keeps its bytes.
"""
from __future__ import annotations

import re
from typing import Any, Mapping

_SECRETREF_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._/-]{0,127}$")
_TYPES = ("string", "int", "bool", "enum", "secretref")
_RESTART = ("none", "rollout")
_KEY_RE = re.compile(r"^[a-z][a-z0-9_]{0,39}$")

_THEME_ONLY = ("Nothing here is editable through configuration: this app's web front is styled "
               "by the domain's Look (the web theme step), and its settings live in the app.")

#: app slug -> {"note": str, "attributes": [row, ...]}
SCHEMAS: dict[str, dict[str, Any]] = {
    "akkoma": {
        "note": "The fediverse server. Its address and federation ids come from the domain, "
                "so they are not editable here.",
        "attributes": [
            {"key": "instance_name", "label": "Instance name", "type": "string",
             "default": "HugMesh Test (Akkoma)", "max": 60, "env": "INSTANCE_NAME",
             "restart": "rollout", "help": "The name shown on the instance page and in federation."},
            {"key": "admin_email", "label": "Admin contact email", "type": "string",
             "default": "admin@hugmesh.local", "max": 120, "env": "ADMIN_EMAIL", "restart": "rollout",
             "pattern": r"^[^@\s]+@[^@\s]+\.[^@\s]+$",
             "help": "Shown to other servers as the contact for this instance."},
            {"key": "notify_email", "label": "Notification sender email", "type": "string",
             "default": "admin@hugmesh.local", "max": 120, "env": "NOTIFY_EMAIL", "restart": "rollout",
             "pattern": r"^[^@\s]+@[^@\s]+\.[^@\s]+$",
             "help": "The From address on emails the instance sends."},
        ],
    },
    "tuwunel": {
        "note": "The Matrix homeserver. Its name and well-known documents come from the domain.",
        "attributes": [
            {"key": "allow_federation", "label": "Federate with other Matrix servers",
             "type": "bool", "default": False, "env": "TUWUNEL_ALLOW_FEDERATION",
             "restart": "rollout",
             "help": "Off (the default) keeps this homeserver's rooms to this mesh only."},
            {"key": "new_user_displayname_suffix", "label": "Display-name suffix for new users",
             "type": "string", "default": "", "max": 24,
             "env": "TUWUNEL_NEW_USER_DISPLAYNAME_SUFFIX", "restart": "rollout",
             "help": "Appended to a new user's display name (for example a tag for this domain)."},
            {"key": "default_room", "label": "Default room for everyone", "type": "bool",
             "default": False, "env": "HUGMESH_MATRIX_DEFAULT_ROOM", "restart": "rollout",
             "help": "On: one public room exists on this homeserver and every member is joined "
                     "into it automatically (new members as they arrive, existing members when "
                     "the room is first made), so members can message each other from day one."},
            {"key": "server_name", "label": "Matrix server name", "type": "string",
             "default": "", "max": 120,
             "pattern": r"^([a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+)?$",
             "env": "HUGMESH_MATRIX_SERVER_NAME", "restart": "rollout",
             "help": "What this homeserver is called: the part after the colon in @you:name and "
                     "#room:name. Empty means this domain's own name, so the brand shows in every "
                     "Matrix app. Changing it later renames every account and room, so on the "
                     "cluster lane it is applied together with a wipe of the homeserver's data."},
            {"key": "default_room_topic", "label": "Default room topic", "type": "string",
             "default": "Everyone on this mesh. Say hello.", "max": 200,
             "env": "HUGMESH_MATRIX_DEFAULT_ROOM_TOPIC", "restart": "rollout",
             "help": "The topic line of the default room. Used only when the default room is on."},
            {"key": "default_room_name", "label": "Default room name", "type": "string",
             "default": "general", "max": 40, "pattern": r"^[a-z0-9][a-z0-9._-]*$",
             "env": "HUGMESH_MATRIX_DEFAULT_ROOM_NAME", "restart": "rollout",
             "help": "The room's address (lower-case letters, digits, . _ -), for example "
                     "general gives #general on this homeserver. Used only when the default "
                     "room is on."},
        ],
    },
    "phpbb": {"note": "The forum. Its other board settings (name, rules, registration) live in the "
                      "forum's own admin panel, not in configuration.",
              "attributes": [
                  {"key": "default_categories", "label": "Starting categories", "type": "string",
                   "default": "General Discussion,Announcements,Help & Support,Off-Topic", "max": 400,
                   "env": "HUGMESH_FORUM_DEFAULT_CATEGORIES", "restart": "rollout",
                   "help": "Comma-separated category names created on the forum if they are missing, so "
                           "the board is never empty. Leave it empty to start with none. Existing "
                           "categories are never changed or removed."},
              ]},
    "games": {"note": _THEME_ONLY, "attributes": []},
    "owncast": {"note": _THEME_ONLY, "attributes": []},
    "tube": {"note": _THEME_ONLY, "attributes": []},
    "character-studio": {"note": _THEME_ONLY, "attributes": []},
    "character-forge": {"note": _THEME_ONLY, "attributes": []},
    "home": {"note": _THEME_ONLY, "attributes": []},
    "shell": {
        "note": "The page every web app opens in. Every domain has it.",
        "attributes": [
            {"key": "login_remote", "label": "Sign-in part address (advanced)", "type": "string",
             "default": "", "max": 300,
             "pattern": r"^((https://[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*"
                        r"(:[0-9]{1,5})?)?(/[A-Za-z0-9_-][A-Za-z0-9._-]*)+/remoteEntry\.json)?$",
             "own_site": True, "env": "HUG_LOGIN_REMOTE_ENTRY", "restart": "rollout",
             "help": "Leave it empty unless the sign-in part is served from somewhere else. Empty "
                     "means /login/remoteEntry.json. It is a path on this site, or an https address "
                     "on this domain or a name below it, ending in /remoteEntry.json. It is code "
                     "that runs in signed-in pages, so no other address is accepted."},
        ],
    },
}

#: Apps every domain has, whatever services it ticks: their settings are always offered.
ALWAYS: tuple[str, ...] = ("shell",)


def editable_apps(chosen) -> list[str]:
    """The apps whose settings a domain may edit: the ones it provides, then :data:`ALWAYS`."""
    apps = list(chosen or ())
    return apps + [a for a in ALWAYS if a not in apps]


def schema_problems(schemas: Mapping[str, Mapping[str, Any]] | None = None) -> list[str]:
    """Problems with the schemas themselves (a test runs this over ``SCHEMAS``)."""
    out: list[str] = []
    for app, sc in (schemas if schemas is not None else SCHEMAS).items():
        if not isinstance(sc.get("note"), str) or not sc["note"].strip():
            out.append(f"{app}: every schema says why in a note")
        keys: set[str] = set()
        for row in sc.get("attributes", []):
            key = str(row.get("key", ""))
            if not _KEY_RE.fullmatch(key) or key in keys:
                out.append(f"{app}: bad or repeated key {key!r}")
            keys.add(key)
            if row.get("type") not in _TYPES:
                out.append(f"{app}.{key}: unknown type {row.get('type')!r}")
            if row.get("restart") not in _RESTART:
                out.append(f"{app}.{key}: restart must be one of {_RESTART}")
            if not row.get("label") or not row.get("help"):
                out.append(f"{app}.{key}: needs a label and help")
            if row.get("type") == "secretref" and row.get("default") not in ("", None):
                out.append(f"{app}.{key}: a secret reference has no default")
            if row.get("type") == "enum" and not row.get("choices"):
                out.append(f"{app}.{key}: an enum needs choices")
            out.extend(f"{app}.{key}: {p}" for p in _value_problems(row, row.get("default"),
                                                                   allow_empty=True))
    return out


def _value_problems(row: Mapping[str, Any], value: Any, *, allow_empty: bool = False) -> list[str]:
    t, key = row["type"], row["key"]
    if t == "bool":
        return [] if isinstance(value, bool) else [f"{key} must be on or off"]
    if t == "int":
        if isinstance(value, bool) or not isinstance(value, int):
            return [f"{key} must be a whole number"]
        lo, hi = row.get("min"), row.get("max")
        if (lo is not None and value < lo) or (hi is not None and value > hi):
            return [f"{key} must be between {lo} and {hi}"]
        return []
    if not isinstance(value, str):
        return [f"{key} must be text"]
    if "\x00" in value or "\n" in value or "\r" in value:
        return [f"{key} must be one line"]
    if value == "" and allow_empty:
        return []
    if t == "enum":
        return [] if value in row["choices"] else [f"{key} must be one of {', '.join(row['choices'])}"]
    if t == "secretref":
        return [] if _SECRETREF_RE.fullmatch(value) else [
            f"{key} is the NAME of a secret (letters, digits, . _ / -), never the secret itself"]
    if len(value) > row.get("max", 200):
        return [f"{key} is longer than {row.get('max', 200)} characters"]
    pat = row.get("pattern")
    if pat and not re.fullmatch(pat, value):
        return [f"{key} is not in the expected form"]
    return []


def _rows(app: str) -> list[dict[str, Any]]:
    return list(SCHEMAS.get(app, {}).get("attributes", []))


def _off_site(value: str, domain: str) -> bool:
    """Whether an https ``value`` names a host that is neither ``domain`` nor below it."""
    from urllib.parse import urlsplit
    host = urlsplit(value).hostname if value.startswith("https://") else None
    dom = domain.strip().lower().rstrip(".")
    return host is not None and host != dom and not host.endswith("." + dom)


def problems(app: str, values: Mapping[str, Any] | None, domain: str = "") -> list[str]:
    """Why ``values`` (``{key: value}``) cannot be stored for ``app``; [] when fine. Unknown
    apps and unknown keys are refused: only what an app declares is editable. With ``domain``, a
    row marked ``own_site`` also has to stay on that domain. Loading a saved file does not pass
    it, so renaming a domain cannot make its file unreadable; the page itself refuses a foreign
    address in every case."""
    if app not in SCHEMAS:
        return [f"{app!r} has no declared settings"]
    rows = {r["key"]: r for r in _rows(app)}
    out: list[str] = []
    for key, value in (values or {}).items():
        if key not in rows:
            out.append(f"{app} has no setting {key!r}")
        else:
            why = _value_problems(rows[key], value)
            if not why and domain and rows[key].get("own_site") and _off_site(value, domain):
                why = [f"{key} must be on {domain} or a name below it"]
            out.extend(why)
    return out


def all_problems(attrs: Mapping[str, Mapping[str, Any]] | None) -> list[str]:
    """Every problem in a domain's ``{app: {key: value}}``, one line each."""
    out: list[str] = []
    for app, values in (attrs or {}).items():
        if not isinstance(values, Mapping):
            out.append(f"{app}: settings must be a list of key and value")
            continue
        out.extend(problems(str(app), values))
    return out


def clean(attrs: Any) -> dict[str, dict[str, Any]]:
    """The stored form, leniently: known apps and keys only, valid values only, and only what
    DIFFERS from the default (omit-when-default). A junk entry is dropped, never raised on;
    ``all_problems`` is what names it."""
    out: dict[str, dict[str, Any]] = {}
    if not isinstance(attrs, Mapping):
        return out
    for app, values in attrs.items():
        if app not in SCHEMAS or not isinstance(values, Mapping):
            continue
        rows = {r["key"]: r for r in _rows(app)}
        keep = {k: v for k, v in values.items()
                if k in rows and not _value_problems(rows[k], v) and v != rows[k].get("default")}
        if keep:
            out[app] = keep
    return out


def effective(app: str, values: Mapping[str, Any] | None) -> dict[str, Any]:
    """Every declared setting of ``app`` with the stored value or its default."""
    return {r["key"]: (values or {}).get(r["key"], r.get("default")) for r in _rows(app)}


def preview(app: str, values: Mapping[str, Any] | None) -> list[dict[str, Any]]:
    """Rows for a preview table: label, resolved value, whether it differs from the default.
    A secret reference shows its NAME or "not set", and there is no value to show."""
    out = []
    for r in _rows(app):
        v = (values or {}).get(r["key"], r.get("default"))
        shown = ("not set" if v in ("", None) else f"secret: {v}") if r["type"] == "secretref" \
            else ("on" if v is True else "off" if v is False else str(v))
        out.append({"key": r["key"], "label": r["label"], "value": shown,
                    "default": v == r.get("default"), "restart": r["restart"], "help": r["help"]})
    return out


def var_name(app: str, key: str) -> str:
    """The stack variable a compose file reads for ``app``'s ``key``: ``HUG_ATTR_<APP>_<KEY>``.
    A compose file opts in with ``${HUG_ATTR_...:-<its old value>}``; a test pins that every
    schema row that declares an ``env`` has one."""
    return "HUG_ATTR_" + re.sub(r"[^A-Z0-9]", "_", f"{app}_{key}".upper())


def env_overlay(app: str, values: Mapping[str, Any] | None) -> dict[str, str]:
    """The stack variables for the edited settings of ``app`` (rows that declare an ``env``).
    A secret reference is passed as its NAME under ``<VAR>_SECRET_NAME``, never a value."""
    out: dict[str, str] = {}
    for r in _rows(app):
        if r["key"] not in (values or {}) or not r.get("env"):
            continue
        v, name = values[r["key"]], var_name(app, r["key"])
        if r["type"] == "secretref":
            out[name + "_SECRET_NAME"] = str(v)
        else:
            out[name] = "true" if v is True else "false" if v is False else str(v)
    return out


def lane_env(domains) -> tuple[dict[str, str], list[str]]:
    """The docker lane's stack variables for a list of domains (rows or dicts), plus notes.
    The lane runs ONE copy of each app for every domain, so a setting two domains both edit
    can only have one value: the FIRST domain in table order wins and the note says so."""
    env: dict[str, str] = {}
    owner: dict[str, str] = {}
    notes: list[str] = []
    for d in domains or ():
        get = d.get if isinstance(d, dict) else (lambda k, _d=d: getattr(_d, k, None))
        name = str(get("name") or "").strip()
        for app, values in clean(get("app_attributes")).items():
            for var, val in env_overlay(app, values).items():
                if var in env and env[var] != val:
                    notes.append(f"{var}: {owner[var]} sets it, so {name}'s different value is "
                                 "not applied (this lane runs one copy of each app)")
                elif var not in env:
                    env[var], owner[var] = val, name
    return env, notes


# ── the text face's command ────────────────────────────────────────────────────────────────
USAGE = "settings: as list [APP] | as set APP KEY VALUE... | as reset APP KEY"
_TRUE, _FALSE = ("on", "true", "yes", "1"), ("off", "false", "no", "0")


def _coerce(row: Mapping[str, Any], text: str) -> Any:
    t = row["type"]
    if t == "bool":
        low = text.strip().lower()
        if low in _TRUE:
            return True
        if low in _FALSE:
            return False
        raise ValueError(f"{row['key']} is on or off")
    if t == "int":
        try:
            return int(text.strip())
        except ValueError:
            raise ValueError(f"{row['key']} must be a whole number") from None
    return text.strip()


def apply_command(attrs: Mapping[str, Mapping[str, Any]], apps: list[str],
                  line: str, domain: str = "") -> tuple[dict[str, dict[str, Any]], str]:
    """One text-face command over a domain's settings: ``(new_attrs, message)``. ``apps`` are the
    apps the domain provides (only those are editable, see :func:`editable_apps`). Never raises: a refusal returns the
    settings unchanged and the reason as the message."""
    cur = {a: dict(v) for a, v in (attrs or {}).items()}
    parts = (line or "").split()
    verb = parts[0].lower() if parts else "list"
    try:
        if verb == "list":
            which = [parts[1]] if len(parts) > 1 else [a for a in apps if a in SCHEMAS]
            lines = []
            for app in which:
                if app not in SCHEMAS:
                    raise ValueError(f"{app!r} has no declared settings")
                rows = preview(app, cur.get(app))
                lines.append(f"{app}: " + ("; ".join(
                    f"{r['key']}={r['value']}{'' if r['default'] else ' (changed)'}" for r in rows)
                    or "nothing editable"))
            return cur, " | ".join(lines) or "no apps chosen for this domain"
        if verb not in ("set", "reset") or len(parts) < 3:
            return cur, USAGE
        app, key = parts[1], parts[2]
        if app not in apps:
            raise ValueError(f"{app} is not one of this domain's apps; tick it first")
        row = next((r for r in _rows(app) if r["key"] == key), None)
        if row is None:
            raise ValueError(f"{app} has no setting {key!r}")
        if verb == "reset":
            cur.get(app, {}).pop(key, None)
            return clean(cur), f"{app}.{key} reset to its default"
        if verb == "set":
            value = _coerce(row, " ".join(parts[3:]))
            why = problems(app, {key: value}, domain)
            if why:
                raise ValueError(why[0])
            cur.setdefault(app, {})[key] = value
            return clean(cur), f"{app}.{key} set"
    except ValueError as exc:
        return clean(cur), str(exc)
    return clean(cur), USAGE


# ── the shared contract ────────────────────────────────────────────────────────────────────
#: The canonical, committed copy of ``SCHEMAS`` that the admin BFF vendors (generator issue
#: #1319: one contract, so Studio, BFF and UI cannot disagree). A test pins it to ``SCHEMAS``.
SCHEMAS_JSON_RELPATH = "specs/app-attributes/schemas.json"


def schemas_json() -> str:
    """``SCHEMAS`` as the contract file's text (stable key order, newline-terminated)."""
    import json
    return json.dumps({"version": 1, "apps": SCHEMAS}, indent=2, sort_keys=True,
                      ensure_ascii=False) + "\n"


def kind_matrix(domains) -> dict[str, str]:
    """The cluster lane's Matrix settings, from the FIRST domain that is a real public name (not
    *.localhost / the mesh's own hugmesh.net): ``server_name`` (empty attribute -> the domain itself),
    ``default_room`` ("1"/""), ``default_room_name``, ``default_room_topic``. {} when no such domain.
    One homeserver serves the lane, so one domain's values apply (the same rule as :func:`lane_env`)."""
    for d in domains or ():
        get = d.get if isinstance(d, dict) else (lambda k, _d=d: getattr(_d, k, None))
        name = str(get("name") or "").strip()
        if not name or name == "localhost" or name.endswith(".localhost") or name == "hugmesh.net" \
                or name.endswith(".hugmesh.net"):
            continue
        v = effective("tuwunel", clean(get("app_attributes")).get("tuwunel"))
        return {"domain": name,
                "server_name": str(v.get("server_name") or name),
                "default_room": "1" if v.get("default_room") else "",
                "default_room_name": str(v.get("default_room_name") or "general"),
                "default_room_topic": str(v.get("default_room_topic") or "")}
    return {}


def kind_shell(domains) -> dict[str, str]:
    """The cluster lane's shell setting: ``login_remote`` as :func:`lane_env` picks it."""
    env, _notes = lane_env(domains)
    return {"login_remote": env.get(var_name("shell", "login_remote"), "")}


# ── the command line ───────────────────────────────────────────────────────────────────────
def _domain_rows(data: Any) -> list[dict[str, Any]]:
    """The domain rows of a saved file: a plain config, a worklist (under ``base``)."""
    if isinstance(data, dict) and "schema" in data:
        data = data.get("base")
    rows = data.get("domains") if isinstance(data, dict) else None
    return [d for d in rows or [] if isinstance(d, dict)]


def cli_main(argv: list[str] | None = None) -> int:
    """``--app-settings CONFIG DOMAIN [list [APP] | set APP KEY VALUE... | reset APP KEY]``.

    Changes ``app_attributes`` of one domain in a saved Studio file and nothing else: the file is
    not passed through ImageConfig.save, which blanks saved passwords and drops unknown keys."""
    import argparse
    import json
    import os
    import sys
    import tempfile

    from . import json_files
    ap = argparse.ArgumentParser(
        prog="hugmesh-studio-cli --app-settings",
        description="Show or change the app settings of one domain in a saved Studio file. "
                    "The same settings are on the Domain services page and its text version.")
    ap.add_argument("config", help="a saved Studio config or worklist")
    ap.add_argument("domain", help="the domain whose apps to change")
    ap.add_argument("command", nargs=argparse.REMAINDER,
                    help="list [APP] (the default), set APP KEY VALUE..., or reset APP KEY")
    a = ap.parse_args(argv)
    try:
        data = json_files.load(a.config)
    except (OSError, ValueError) as e:
        print(f"cannot read {a.config}: {e}", file=sys.stderr)
        return 2
    row = next((d for d in _domain_rows(data) if d.get("name") == a.domain), None)
    if row is None:
        print(f"{a.domain} is not a domain of this file", file=sys.stderr)
        return 2
    verb = a.command[0].lower() if a.command else "list"
    before = clean(row.get("app_attributes"))
    after, message = apply_command(before, editable_apps(row.get("optional_services")),
                                   " ".join(a.command) or "list", a.domain)
    done = verb == "list" or message.endswith((" set", " reset to its default"))
    print(message, file=sys.stdout if done else sys.stderr)
    if not done:
        return 2
    if verb == "list" or after == before:
        return 0
    if after:
        row["app_attributes"] = after
    else:
        row.pop("app_attributes", None)
    path = os.path.realpath(a.config)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".app-settings-")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(data, fh, indent=2)
        os.chmod(tmp, os.stat(path).st_mode & 0o777)
        os.replace(tmp, path)
    except OSError as e:
        os.unlink(tmp)
        print(f"cannot write {a.config}: {e}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":      # `python -m hugmesh_studio.core.app_attributes kind-matrix domains.json`
    from .entry import bootstrap as _bootstrap   # the Mac PATH hook: core/entry.py
    _bootstrap()
    import json as _json
    import shlex
    import sys
    if len(sys.argv) == 3 and sys.argv[1] in ("kind-matrix", "kind-shell"):
        rows = _json.load(open(sys.argv[2])).get("domains", [])
        _pick, _pre = (kind_matrix, "KM") if sys.argv[1] == "kind-matrix" else (kind_shell, "KS")
        for _k, _v in _pick(rows).items():
            print(f"{_pre}_{_k.upper()}={shlex.quote(_v)}")
    else:
        raise SystemExit("usage: app_attributes kind-matrix|kind-shell DOMAINS_JSON")
