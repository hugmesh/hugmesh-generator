"""The Google and Discord app credentials a local Docker mesh starts with (Qt-free, stdlib only).

user-bff lists a provider on the web login only when BOTH its client id and secret are set
in its environment (hugmesh-generator#1107). They are a person's own app credentials, so they
live in VAULT (core/vaults.py: HashiCorp Vault on the cluster lane), and nowhere else: never a
file, a FleetConfig, a saved mesh, a session record, a log, argv or the command preview.

* Each value has its OWN Vault path (``secret/hugmesh/oauth/<provider>/client_id`` and
  ``.../client_secret``, key ``value``), because ``vault kv put`` replaces every key at a path:
  two keys on one path would erase each other.
* :func:`save` refuses, with the reason, when Vault cannot be reached. There is no fallback to
  a file: a secret that cannot go in Vault is not stored.
* :func:`env` reads them back for the START of the mesh on this computer, and only there
  (``LocalStackNode._build_env`` with overlays on), so a preview or a preflight never fetches a
  secret. When Vault cannot be reached at start, the provider simply stays off and
  :func:`start_note` says why.
"""
from __future__ import annotations

from . import vaults

__all__ = ["PROVIDERS", "ENV_NAMES", "OAuthClientError", "check", "save", "load", "forget",
           "status", "env", "start_note", "vault_path"]

PROVIDERS = ("google", "discord")
ENV_NAMES = {p: (f"OAUTH_{p.upper()}_CLIENT_ID", f"OAUTH_{p.upper()}_CLIENT_SECRET")
             for p in PROVIDERS}
_FIELDS = ("client_id", "client_secret")
_KEY = "value"


class OAuthClientError(ValueError):
    """The refusal text, ready to show under the field that caused it."""


def vault_path(provider: str, field: str) -> str:
    return f"hugmesh/oauth/{provider}/{field}"


def _clean(label: str, value) -> str:
    if not isinstance(value, str):
        raise OAuthClientError(f"The {label} must be text.")
    v = value.strip()
    if not v:
        raise OAuthClientError(f"The {label} is empty.")
    if len(v) > 512 or any(c.isspace() or ord(c) < 32 or ord(c) == 127 for c in v):
        raise OAuthClientError(f"The {label} has a space or a control character in it, or is "
                               "too long. Copy it again from the provider's page.")
    return v


def check(provider: str, client_id, client_secret) -> tuple[str, str]:
    if provider not in PROVIDERS:
        raise OAuthClientError(f"Unknown provider {provider!r} (known: {', '.join(PROVIDERS)}).")
    return _clean("app id", client_id), _clean("app secret", client_secret)


def _fail(cap) -> OAuthClientError:
    return OAuthClientError(f"Not saved: {cap.detail or 'Vault did not answer'}. "
                            f"{cap.remedy or ''}".strip())


def save(provider: str, client_id, client_secret, *, project: str = vaults.DEFAULT_PROJECT) -> None:
    """Put one provider's pair in Vault. Raises :class:`OAuthClientError` for an empty or
    malformed value, or with Vault's reason when it cannot be reached or refuses a write.
    A pair is only used when BOTH halves are there, so a half-written one does nothing."""
    cid, sec = check(provider, client_id, client_secret)
    cap = vaults.put_entry(vault_path(provider, "client_id"), _KEY, cid, project=project)
    if not cap.available:
        raise _fail(cap)
    cap = vaults.put_entry(vault_path(provider, "client_secret"), _KEY, sec, project=project)
    if not cap.available:
        raise OAuthClientError("Only the app id was stored; the secret was not. "
                               + str(_fail(cap)) + " Save both again.")


def _pair(provider: str, project: str):
    vals = []
    for f in _FIELDS:
        v, cap = vaults.get_entry(vault_path(provider, f), _KEY, project=project)
        if v is None:
            return None, cap
        vals.append(v)
    return tuple(vals), None


def load(*, project: str = vaults.DEFAULT_PROJECT) -> tuple[dict, str]:
    """``({provider: (id, secret)}, why_not)``. ``why_not`` is "" when Vault answered for
    every provider (a provider with nothing stored is simply absent); otherwise the reason of
    the first failure that was not "nothing stored". Never log the first element."""
    route = vaults.vault_route(project)
    if not route.cap.available:
        return {}, (route.cap.detail or "Vault is not reachable")
    out, why = {}, ""
    for p in PROVIDERS:
        pair, cap = _pair(p, project)
        if pair:
            out[p] = pair
        elif cap is not None and "has no value" not in (cap.detail or "") \
                and "No value found" not in (cap.detail or "") and not why:
            why = cap.detail or ""
    return out, why


def status(*, project: str = vaults.DEFAULT_PROJECT) -> tuple[dict, str]:
    """``({provider: stored?}, why_not)``: no value is returned."""
    got, why = load(project=project)
    return {p: p in got for p in PROVIDERS}, why


def env(*, project: str = vaults.DEFAULT_PROJECT) -> dict:
    """The start-environment entries for the stored pairs, {} when Vault cannot be read."""
    got, _why = load(project=project)
    out = {}
    for p, (cid, sec) in got.items():
        i, s = ENV_NAMES[p]
        out[i], out[s] = cid, sec
    return out


def start_note(*, project: str = vaults.DEFAULT_PROJECT) -> str:
    """A line for the plan/start log: "" when every provider has what it needs or Vault gave no
    complaint, else the reason none could be read."""
    _got, why = load(project=project)
    return (f"Google/Discord app credentials were not read from Vault: {why}. "
            "Those buttons stay off until it answers.") if why else ""
