"""What the page editors' GitHub connection looks like, in the Studio (hugmesh-generator#1609,
phase 4).

Two questions, answered on two screens:

* **What did this Studio set?** :func:`connection_rows` turns the saved ``page_editors``
  setting (core/page_editors.py, phase 1) into the rows the Pages box and the running mesh box
  show: the organisation, the pages and settings repositories, the editor mode, and where the
  token comes from. It never reads the token: in the Docker lane it says only whether the named
  file is there; a cluster build carries no token at all.
* **Does the running mesh agree, and does its token work?** :func:`run_check` asks the mesh's
  admin service (``GET /bff/admin/content-editors/check``, hugmesh-admin-bff-api #301, phase 2)
  and :func:`describe` turns its answer into plain lines. The check is read-only at GitHub, so
  pressing the button is always safe. The admin service never returns the token, only whether
  one is present and where it came from.

The endpoint is superadmin-only. The Studio signs no one in: it uses the mesh-admin token that
:func:`hugmesh_studio.core.domain_theme.resolve_token` finds (Vault, then the
``HUGMESH_ADMIN_TOKEN`` environment variable), and when there is none it says where to put one
instead of sending an anonymous request.

Qt-free; every network call goes through one ``opener`` a test can replace.
"""
from __future__ import annotations

import json
import os
import ssl
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass, field

from . import page_editors

__all__ = ["CHECK_PATH", "CLUSTER_SECRET", "TOKEN_GUIDANCE", "Row", "CheckResult",
           "connection_rows", "check_url", "run_check", "describe", "headline",
           "token_file_hint"]

#: the admin service's check (hugmesh-admin-bff-api ContentEditController.checkEditors)
CHECK_PATH = "/bff/admin/content-editors/check"
#: where a cluster takes the token from (specs/cluster/manifests/admin-bff-api, key ``token``)
CLUSTER_SECRET = "admin-bff-contentedit-token"
_TIMEOUT_S = 20.0

#: Fine-grained token guidance (#1609 item 5), one line each, shown under the fields.
TOKEN_GUIDANCE = (
    "Make a fine-grained personal access token on GitHub (Settings, Developer settings, "
    "Fine-grained tokens).",
    "Resource owner: the organisation above, not your own account. The organisation may have "
    "to approve the token (its Settings, Personal access tokens).",
    "Repository access: Only select repositories, and pick the pages and settings "
    "repositories.",
    "Permissions: Contents, read and write, and Pull requests, read and write. Nothing else is "
    "needed.",
)

#: the admin service's credential sources, in plain words
_SOURCE_WORDS = {
    "secret": "the cluster secret",
    "file": "a token file",
    "environment": "an environment variable",
    "none": "nowhere",
}


@dataclass(frozen=True)
class Row:
    """One labelled line of the connection: what it is, its value, and a problem ("" = fine)."""
    label: str
    value: str
    problem: str = ""


def connection_rows(raw, lane: str = "docker") -> list[Row]:
    """What the saved setting turns into, as rows. ``lane`` is ``"docker"`` (the token is a file
    on this computer) or ``"image"`` (the token goes in the cluster's secret). [] when the
    setting is off, so a screen can say "off" in its own words."""
    keys = page_editors.KEYS if lane == "docker" else page_editors.IMAGE_KEYS
    pe = page_editors.clean(raw, keys)
    if not pe:
        return []
    why = page_editors.problems(raw, keys)
    first = why[0] if why else ""
    rows = [Row("Organisation", pe.get("org", "") or "(not set)",
                next((w for w in why if "organisation" in w), ""))]
    rows.append(Row("Pages repository", page_editors.pages_slug(raw) or "(not set)",
                    next((w for w in why if "pages repository" in w), "")))
    rows.append(Row("Settings repository", page_editors.settings_slug(raw)
                    or "(none: only the pages editor is on)",
                    next((w for w in why if "settings repository" in w), "")))
    on = page_editors.enabled(raw, keys)
    rows.append(Row("Editor mode", "pull request (each save opens a pull request)" if on
                    else "off", "" if on else (first or "the setting is not complete")))
    if lane == "docker":
        tf = pe.get("token_file", "")
        if tf:
            rows.append(Row("Token", f"read by the admin service from the file {tf}",
                            page_editors.token_file_problem(raw)
                            or next((w for w in why if "token file" in w), "")))
        else:
            rows.append(Row("Token", "none named",
                            "without a token file the editors are on but every save says "
                            "that no token is set"))
    else:
        rows.append(Row("Token", f"put it in the cluster secret {CLUSTER_SECRET} (key token) "
                        "on the running mesh; the image carries none"))
    return rows


def check_url(front_door: str, domain: str = "") -> str:
    base = (front_door or "").rstrip("/") + CHECK_PATH
    d = (domain or "").strip()
    return base + ("?" + urllib.parse.urlencode({"domain": d}) if d else "")


@dataclass
class CheckResult:
    """The admin service's answer, or why there is none (``error`` set, the rest empty)."""
    ok: bool = False
    mode: str = ""
    domain: str = ""
    credential_present: bool = False
    credential_source: str = ""
    credential_problem: str = ""
    repos: list = field(default_factory=list)
    error: str = ""
    status: int | None = None

    @classmethod
    def from_json(cls, data) -> "CheckResult":
        if not isinstance(data, dict):
            return cls(error="the admin service's answer is not the check's (not an object)")
        cred = data.get("credential") if isinstance(data.get("credential"), dict) else {}
        repos = []
        for r in data.get("repos") or ():
            if isinstance(r, dict):
                repos.append({
                    "use": str(r.get("use") or ""),
                    "repo": str(r.get("repo") or ""),
                    "checked": bool(r.get("checked")),
                    "read": bool(r.get("read")),
                    "push": r.get("push") if isinstance(r.get("push"), bool) else None,
                    "pullRequests": bool(r.get("pullRequests")),
                    "ok": bool(r.get("ok")),
                    "problem": str(r.get("problem") or ""),
                })
        return cls(ok=bool(data.get("ok")), mode=str(data.get("mode") or ""),
                   domain=str(data.get("domain") or ""),
                   credential_present=bool(cred.get("present")),
                   credential_source=str(cred.get("source") or ""),
                   credential_problem=str(cred.get("problem") or ""),
                   repos=repos)


def _explain(status: int) -> str:
    if status == 401:
        return ("the mesh did not accept the admin token (401): it is missing, expired or not "
                "the mesh's")
    if status == 403:
        return ("the admin token is not a superadmin's (403): only a superadmin may run the "
                "page editors' check")
    if status == 404:
        return ("this mesh's admin service has no page editors' check (404): it is older than "
                "hugmesh-admin-bff-api #301")
    return f"the admin service answered HTTP {status} to the check"


def _default_opener(cafile: str):
    handlers = [urllib.request.ProxyHandler({})]   # a proxy must never see the admin token
    if cafile:
        handlers.append(urllib.request.HTTPSHandler(
            context=ssl.create_default_context(cafile=cafile)))
    return urllib.request.build_opener(*handlers)


def run_check(front_door: str, *, domain: str = "", token_source=None, cafile: str = "",
              opener=None, timeout: float = _TIMEOUT_S) -> CheckResult:
    """Ask the running mesh's admin service. Never raises: a failure is ``CheckResult.error``.

    ``token_source`` is a :class:`hugmesh_studio.core.domain_theme.TokenSource`; when it is None
    one is resolved (Vault, then the environment). An absent token fails BEFORE any request."""
    if not (front_door or "").strip():
        return CheckResult(error="no mesh is running on this computer, so there is nothing to "
                                 "check")
    src = token_source
    if src is None:
        from . import domain_theme
        src = domain_theme.resolve_token()
    if not getattr(src, "available", False):
        detail = getattr(src, "detail", "") or "no mesh-admin token available."
        remedy = getattr(src, "remedy", "")
        return CheckResult(error=f"{detail} {remedy}".strip()
                           + " The check needs a superadmin's token.")
    req = urllib.request.Request(check_url(front_door, domain), method="GET", headers={
        "Authorization": f"Bearer {src.token}",
        "Accept": "application/json",
    })
    op = opener or _default_opener(cafile)
    try:
        with op.open(req, timeout=timeout) as resp:          # noqa: S310 - the mesh's own door
            raw = resp.read(262144)
    except urllib.error.HTTPError as e:
        return CheckResult(error=_explain(e.code), status=e.code)
    except (urllib.error.URLError, OSError, ValueError) as e:
        why = getattr(e, "reason", None) or e
        return CheckResult(error=f"could not reach the mesh's front door at {front_door}: {why}")
    try:
        data = json.loads(raw.decode("utf-8", "replace"))
    except ValueError:
        return CheckResult(error="the admin service's answer is not JSON (is the front door "
                                 "serving the admin service?)")
    return CheckResult.from_json(data)


def _yes(v) -> str:
    return "yes" if v is True else ("no" if v is False else "GitHub did not say")


def describe(res: CheckResult) -> list[str]:
    """Plain lines for a check, the headline first. The token itself never appears: the
    answer never carries it."""
    if res.error:
        return [f"Not checked: {res.error}"]
    lines = [headline(res)]
    mode_words = {"pull-request": "pull request (each save opens a pull request)",
                  "local-folder": "local folder (saves go to a folder, no GitHub)",
                  "none": "off (editing from the web is not set up)"}
    lines.append(f"Editor mode on the mesh: {mode_words.get(res.mode, res.mode or 'unknown')}")
    src = _SOURCE_WORDS.get(res.credential_source, res.credential_source or "unknown")
    if res.credential_present:
        lines.append(f"Token: present, from {src}")
    else:
        lines.append("Token: none" + (f" ({res.credential_problem})"
                                      if res.credential_problem else ""))
    for r in res.repos:
        name = r["repo"] or "(not set)"
        what = "Pages" if r["use"] == "pages" else "Settings" if r["use"] == "settings" \
            else r["use"].capitalize()
        if r["checked"] and r["read"]:
            state = (f"read yes, push {_yes(r['push'])}, pull requests "
                     f"{'yes' if r['pullRequests'] else 'no'}")
        elif r["checked"]:
            state = "GitHub refused"
        else:
            state = "not checked"
        line = f"{what} repository {name}: {'works' if r['ok'] else state}"
        if r["problem"]:
            line += f". {r['problem']}"
        lines.append(line)
    return lines


def headline(res: CheckResult) -> str:
    if res.error:
        return "Not checked"
    if res.ok:
        return "The page editors can open pull requests on GitHub."
    if res.mode != "pull-request":
        return "The page editors do not use GitHub on this mesh."
    if not res.credential_present:
        return "The page editors have no GitHub token on this mesh."
    return "The page editors' token cannot do everything it needs on GitHub."


def token_file_hint(path: str) -> str:
    """A plain note on a token file the operator picked (never opens it)."""
    if not path:
        return ""
    if not os.path.isabs(path):
        return "The token file must be a full path."
    if not os.path.isfile(path):
        return f"There is no file at {path} yet."
    return ""
