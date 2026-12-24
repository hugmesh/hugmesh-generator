"""The people planned for a Docker mesh before it runs (2026-12-14).

The operator: "It's also impossible to use the users tab when it has to connect to a
mesh that you're making and not yet running." On the Docker route the Users tab had two
halves and both were shut while the mesh was stopped: the planned list refused ("the
Docker mesh keeps no list of planned people") and the running-mesh box needs a running
mesh. So a mesh being made could not be given a single person.

This module is the missing half:

* the mesh's record keeps the planned people (``LocalMeshBootstrapConfig.
  planned_users``, one JSON object per person: username, domain, roles, email), so a
  saved mesh keeps them;
* :class:`PlannedPeople` is what the Users tab edits: the same ``users`` /
  ``effective_superdomain()`` surface the image route's ``ImageConfig`` gives it, over
  that field;
* :func:`create_planned_people` runs once the mesh has started (Start a mesh…, a
  saved mesh's Start, a restore): every planned person who is not on the mesh yet gets
  an account in the Casdoor their domain signs in through (``core.mesh_accounts``).
  Nobody is changed who is already there, and no password is set by hand: each new
  account gets a generated one that is never shown, logged or kept, and the operator
  gives the person a temporary one from the Users tab ("Issue a temporary password").

Qt-free. Every network call goes through ``mesh_accounts`` and its ``opener``.
"""
from __future__ import annotations

import time

from . import mesh_accounts, mesh_sso
from .config import (DOMAIN_FIELDS, Domain, User, clean_signin_handles,
                     normalize_user_roles, signin_handles_problem)

__all__ = ["ROLE_TO_CASDOOR", "PERSON_ROLES", "SIGNIN_REGISTRATIONS", "person_record", "PlannedPeople",
           "create_planned_people"]

#: the planned-people roles (config.USER_ROLE_CHOICES) a Casdoor on the Docker mesh can
#: grant, and the role each becomes there (mesh_accounts.GRANTABLE_ROLES). The image's
#: ``games-services`` has no grantable role on the local mesh, so it is not offered.
ROLE_TO_CASDOOR = {
    "superadmin": "ROLE_SUPERADMIN",
    "admin": "ROLE_ADMIN",
    "mod": "ROLE_MOD",
    "user": "ROLE_USER",
    "games": "ROLE_GAMES",
}
PERSON_ROLES = tuple(ROLE_TO_CASDOOR)

#: how a planned person signs in, beyond the generated password every account starts
#: with: ``User.registration`` values that name a provider (gmail = Google)
SIGNIN_REGISTRATIONS = ("gmail", "discord")

#: how long a freshly started mesh's Casdoor is given to answer before the people are
#: left for the next start (a warm start returns before Casdoor is serving)
WAIT_ATTEMPTS = 20
WAIT_SECONDS = 3.0


def person_record(x) -> dict | None:
    """One planned person, coerced to its JSON shape; None for junk (a record is JSON
    on a writable disk, so a row that is not an object is dropped, never invented)."""
    if isinstance(x, User):
        x = {"username": x.username, "domain": x.domain, "roles": list(x.roles),
             "email": x.email, "registration": x.registration,
             "signin_handles": dict(x.signin_handles or {})}
    if not isinstance(x, dict):
        return None
    name = str(x.get("username") or "").strip()
    if not name:
        return None
    roles = x.get("roles") or ()
    if isinstance(roles, str):
        roles = [roles]
    roles = [r for r in normalize_user_roles([str(r) for r in roles])
             if r in ROLE_TO_CASDOOR] or ["user"]
    rec = {"username": name, "domain": str(x.get("domain") or "").strip(),
           "roles": roles, "email": str(x.get("email") or "").strip()}
    # How the person signs in (2026-12-24: "no way to add a user who can register or log
    # in with their Discord or Google"). OMIT-WHEN-EMPTY, so a record saved before this
    # keeps its bytes. A handle that is not valid is dropped, never kept as typed.
    reg = str(x.get("registration") or "").strip()
    if reg in SIGNIN_REGISTRATIONS:
        rec["registration"] = reg
    raw = x.get("signin_handles")
    raw = raw if isinstance(raw, dict) else {}
    handles = {p: v for p, v in clean_signin_handles(raw).items()
               if not signin_handles_problem({p: v})}
    if handles:
        rec["signin_handles"] = handles
    return rec


def _own_name(cfg) -> str:
    own = str(getattr(cfg, "cluster_domain", "") or "").strip()
    if own:
        return own
    resolved = getattr(cfg, "resolved_domain", None)
    return str(resolved() if callable(resolved) else "").strip()


class PlannedPeople:
    """The Users tab's view of a Docker mesh's planned people: ``users`` reads and
    writes ``cfg.planned_users`` (the record), so the tab edits what is saved."""

    #: not the image wizard's mesh flow, so ``configure_users`` is never needed
    mode = ""
    configure_users = True
    #: the roles a person can be planned with here
    role_choices = PERSON_ROLES

    def __init__(self, cfg):
        self._cfg = cfg

    @property
    def users(self) -> list[User]:
        out = []
        for x in getattr(self._cfg, "planned_users", None) or ():
            rec = person_record(x)
            if rec is not None:
                out.append(User(username=rec["username"], domain=rec["domain"],
                                roles=list(rec["roles"]), email=rec["email"],
                                registration=rec.get("registration", ""),
                                signin_handles=dict(rec.get("signin_handles") or {})))
        return out

    @users.setter
    def users(self, people) -> None:
        recs = [person_record(u) for u in people or ()]
        self._cfg.planned_users = tuple(r for r in recs if r is not None)

    def effective_superdomain(self) -> str:
        """The mesh's own domain: where a superadmin, and a person with no domain,
        belongs."""
        return _own_name(self._cfg)


def _row_for(cfg, domain: str):
    """(row, own) for a person's domain: the recorded Domain row, or (None, True) for
    the mesh's own domain and a person with none."""
    own = _own_name(cfg)
    if not domain or domain == own:
        return None, True
    for r in getattr(cfg, "domains", None) or ():
        if isinstance(r, dict) and str(r.get("name") or "").strip() == domain:
            return Domain(**{k: r[k] for k in DOMAIN_FIELDS if k in r}), False
    return None, False


def _wait_for(target, generator_dir: str, *, env, opener, sleep, attempts) -> str:
    """"" once ``target``'s Casdoor takes the admin sign-in, else the last reason."""
    why = ""
    for i in range(max(1, attempts)):
        try:
            mesh_accounts.CasdoorAdmin(target.url, opener=opener,
                                       cafile=target.cafile).login(
                mesh_accounts.admin_password(generator_dir, env))
            return ""
        except mesh_accounts.CasdoorError as e:
            why = str(e)
            if mesh_accounts.LOCKOUT_MARKER in why:
                return why                      # waiting would only lock it longer
        if i + 1 < attempts:
            sleep(WAIT_SECONDS)
    return why


def create_planned_people(cfg, generator_dir: str, note, *, env=None, opener=None,
                          sleep=time.sleep, attempts: int = WAIT_ATTEMPTS) -> bool:
    """Give every planned person of ``cfg`` an account on the mesh that just started.
    Returns True when nobody is left out. Never raises; ``note`` gets one line per
    person and never a password."""
    people = [p for p in (person_record(x) for x in getattr(cfg, "planned_users", None)
                          or ()) if p is not None]
    if not people:
        return True
    note(f"[people] {len(people)} planned "
         f"{'person' if len(people) == 1 else 'people'}: making sure each has an account")
    ready: dict[str, str] = {}
    all_ok = True
    for p in people:
        try:
            row, own = _row_for(cfg, p["domain"])
            target, why = mesh_accounts.target_for(p["domain"] or _own_name(cfg), row,
                                                   generator_dir, own=own, env=env)
            if target is None:
                note(f"[people] {p['username']}: not created. {why}")
                all_ok = False
                continue
            if target.url not in ready:
                ready[target.url] = _wait_for(target, generator_dir, env=env,
                                              opener=opener, sleep=sleep,
                                              attempts=attempts)
            if ready[target.url]:
                note(f"[people] {p['username']}: not created, because "
                     f"{target.words} did not take the admin sign-in "
                     f"({ready[target.url]}). Start the mesh again, or add the person "
                     "in the Users tab once it answers.")
                all_ok = False
                continue
            cd = mesh_accounts.CasdoorAdmin(target.url, opener=opener,
                                            cafile=target.cafile)
            cd.login(mesh_accounts.admin_password(generator_dir, env))
            if cd.get_user(p["username"]) is not None:
                note(f"[people] {p['username']}: already on the mesh, left as it is")
                continue
            roles = [ROLE_TO_CASDOOR[r] for r in p["roles"]]
            handles = p.get("signin_handles") or {}
            # The account carries the handle the provider will present, so the person's
            # first Google sign-in matches an account by email; never a secret.
            email = p["email"] or handles.get("google", "")
            got = mesh_accounts.create_account(
                target, generator_dir, p["username"], "", roles, email=email, env=env,
                opener=opener, properties={f"signin_{k}": v for k, v in handles.items()})
            got.password = ""                   # never shown, logged or kept
            if got.ok:
                via = [mesh_sso.KIND_WORDS.get(k, k) for k in handles]
                tail = (f" They sign in with {' or '.join(via)}: that works once the "
                        "domain's sign-in options turn it on (Users tab)." if via else "")
                note(f"[people] {p['username']}: created in {target.words}, with "
                     f"{', '.join(got.accounts[0].roles)}. Give them a password with "
                     f"'Issue a temporary password' in the Users tab.{tail}")
            else:
                note(f"[people] {p['username']}: not created. {got.message}")
                all_ok = False
        except Exception as e:                  # noqa: BLE001 — the mesh is up anyway
            note(f"[people] {p['username']}: not created ({type(e).__name__}: {e})")
            all_ok = False
    return all_ok
