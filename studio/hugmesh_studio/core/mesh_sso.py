"""Sign-in providers (Google, Discord) on the RUNNING local mesh, set up through
Casdoor's admin API, and what the web login page will therefore offer.

TWO PLACES A SIGN-IN OPTION CAN SHOW, AND THE STUDIO REPORTS EACH ON ITS OWN.
Casdoor draws a provider's button on ITS sign-in page when the provider is attached to
the mesh's sign-in application (``canSignIn``), and offers first-time registration
through it when the attachment says ``canSignUp`` and the application allows sign-up.
Turning a provider on is three writes (the provider with its app credentials, its
attachment, the application's sign-up switch) and "is it on" is a read of what Casdoor
holds, not of what we sent; success is reported only after that read-back agrees.

BUT the mesh's own web login page (login-ui) is its own username/password form: the
browser is never sent to Casdoor's page, so Casdoor's buttons do not appear there. The
web login can show a provider only if user-bff serves the list and login-ui draws it.
``web_login_view`` asks the front door for that list (``WEB_LOGIN_OPTIONS_PATH``) so the
screens can say truthfully whether the web login offers the provider, instead of
claiming it because Casdoor does. Until user-bff serves the path, the answer is "not
yet" and the screens say so.

THE APP TOKENS. The client id and client secret come from the operator's own Google or
Discord developer console. They travel in the request body to the Casdoor on this
machine and nowhere else: never logged, never put in argv, never returned in a message
or kept by the Studio. Casdoor keeps them (and answers with the secret masked, which is
all a read-back can show). In the provider's console the authorized redirect URL must be
this mesh's sign-in address followed by ``/callback``.

Qt-free; every network call goes through the one ``opener`` a test can replace (the
same one :mod:`mesh_accounts` uses).
"""
from __future__ import annotations

import re
from dataclasses import dataclass, field

from .mesh_accounts import (APP_CLIENT_ID, CasdoorError, Target, _admin, admin_password)

__all__ = ["KINDS", "KIND_WORDS", "ProviderState", "SsoStatus", "kind_problem",
           "credentials_problem", "status", "enable_provider", "disable_provider",
           "describe", "web_login_view", "WEB_LOGIN_OPTIONS_PATH", "local_front_door"]

#: the front-door path the web login page would read its sign-in options from. The
#: contract (to be served by user-bff): GET -> {"providers": [{"id": "google"}, ...],
#: "registration": true|false}, no authentication, no secrets. Not served yet.
WEB_LOGIN_OPTIONS_PATH = "/bff/login-options"

#: the providers the Studio can set up -> the Casdoor provider type of each
KINDS = {"google": "Google", "discord": "Discord"}
KIND_WORDS = {"google": "Google", "discord": "Discord"}
#: the provider objects this module owns (never touches any other provider)
_PREFIX = "hugmesh-"
#: Casdoor shows a stored secret as this when read back
_MASK = "***"
_CLIENT_ID_OK = re.compile(r"^[A-Za-z0-9._~:/+=@-]{6,256}$")


def _name(kind: str) -> str:
    return _PREFIX + kind


def kind_problem(kind: str) -> str:
    return "" if (kind or "").lower() in KINDS else (
        f"Not a provider the Studio sets up: {kind!r} (it offers "
        f"{', '.join(KINDS)}).")


def credentials_problem(client_id: str, client_secret: str) -> str:
    """Why these cannot be app credentials ("" = they look usable). Shape only: only
    Google or Discord can say whether the pair is theirs."""
    cid, sec = (client_id or "").strip(), (client_secret or "").strip()
    if not cid:
        return "Type the app's client id."
    if not _CLIENT_ID_OK.match(cid):
        return ("That does not look like a client id (it has no spaces and is at "
                "least 6 characters).")
    if not sec:
        return "Type the app's client secret."
    if len(sec) < 8 or any(c.isspace() for c in sec):
        return "That does not look like a client secret (8 or more characters, no spaces)."
    if sec == cid:
        return "The client secret is the same as the client id; they are two different values."
    return ""


@dataclass
class ProviderState:
    kind: str
    #: the provider object exists with a client id and a stored secret
    configured: bool = False
    #: attached to the sign-in application and allowed to sign in: its button shows
    on_login_page: bool = False
    #: a first-time visitor can register through it
    can_register: bool = False
    client_id: str = ""


@dataclass
class SsoStatus:
    ok: bool
    message: str = ""
    #: the application lets people sign up at all
    signup_enabled: bool = False
    providers: list[ProviderState] = field(default_factory=list)
    #: where the answer came from (always Casdoor's admin records today)
    source: str = ""
    #: what the mesh's WEB LOGIN offers: "" = not asked, "offers" (the list is served and
    #: names the provider), "not-yet" (the front door does not serve a list), "down"
    web_login: str = ""
    web_login_providers: tuple = ()
    web_login_registration: bool = False

    def state(self, kind: str) -> ProviderState:
        for p in self.providers:
            if p.kind == kind:
                return p
        return ProviderState(kind)


def _app(cd) -> dict:
    app = cd._ok("GET", f"/api/get-application?id=admin/{APP_CLIENT_ID}")
    if not isinstance(app, dict) or not app.get("name"):
        raise CasdoorError(
            f"This Casdoor has no sign-in application for the mesh yet ({APP_CLIENT_ID}), "
            "so there is nothing to attach a provider to. Seed the mesh first.")
    return app


def _read(cd) -> SsoStatus:
    """What Casdoor will show, from its own records."""
    app = _app(cd)
    attached = {str(p.get("name")): p for p in (app.get("providers") or [])
                if isinstance(p, dict)}
    signup = bool(app.get("enableSignUp"))
    out = SsoStatus(True, signup_enabled=signup, source="admin")
    for kind in KINDS:
        prov = cd._ok("GET", f"/api/get-provider?id=admin/{_name(kind)}")
        configured = bool(isinstance(prov, dict) and prov.get("clientId")
                          and prov.get("clientSecret"))
        link = attached.get(_name(kind)) or {}
        shown = configured and bool(link) and bool(link.get("canSignIn", True))
        out.providers.append(ProviderState(
            kind, configured, shown, shown and signup and bool(link.get("canSignUp")),
            str((prov or {}).get("clientId") or "") if configured else ""))
    return out


def local_front_door(generator_dir: str, env=None) -> tuple[str, str]:
    """(url, CA file or "") of the front door of the mesh on this computer: the same
    address the Users tab uses to finish a registration."""
    import os
    env = os.environ if env is None else env
    port = env.get("PUBLIC_HTTPS_PORT") or "8488"
    ca = os.path.join(generator_dir or "", "tests", "stack", ".tls-front", "ca.crt")
    return f"https://localhost:{port}", ca if os.path.exists(ca) else ""


def web_login_view(front_door: str, *, cafile: str = "", opener=None,
                   timeout: float = 6.0) -> tuple[str, tuple, bool]:
    """Ask the mesh's front door what its WEB LOGIN offers: (state, provider ids,
    registration). state is "offers", "not-yet" (an answer that is not the contract: a
    404, HTML, no list) or "down" (nothing answered)."""
    import json
    import ssl
    import urllib.error
    import urllib.request
    if not front_door:
        return "down", (), False
    url = front_door.rstrip("/") + WEB_LOGIN_OPTIONS_PATH
    try:
        if opener is None:
            ctx = ssl.create_default_context(cafile=cafile or None)
            opener = urllib.request.build_opener(urllib.request.HTTPSHandler(context=ctx))
        with opener.open(urllib.request.Request(url), timeout=timeout) as resp:
            raw = resp.read(65536)
    except urllib.error.HTTPError:
        return "not-yet", (), False
    except (urllib.error.URLError, OSError, ValueError):
        return "down", (), False
    try:
        data = json.loads(raw.decode("utf-8", "replace"))
        ids = tuple(str(p.get("id")).lower() for p in data["providers"]
                    if isinstance(p, dict) and p.get("id"))
        return "offers", ids, bool(data.get("registration"))
    except (ValueError, KeyError, TypeError, AttributeError):
        return "not-yet", (), False


def status(target: Target, generator_dir: str, *, env=None, opener=None,
           front_door: str = "", cafile: str = "", web_opener=None) -> SsoStatus:
    """Which providers are set up in Casdoor, and (when ``front_door`` is given) which
    the mesh's web login really offers."""
    try:
        cd = _admin(target, opener)
        cd.login(admin_password(generator_dir, env))
        out = _read(cd)
    except CasdoorError as e:
        return SsoStatus(False, str(e))
    if front_door:
        out.web_login, out.web_login_providers, out.web_login_registration = \
            web_login_view(front_door, cafile=cafile, opener=web_opener)
    return out


def enable_provider(target: Target, generator_dir: str, kind: str, client_id: str,
                    client_secret: str, *, allow_signup: bool = True, env=None,
                    opener=None, on_line=None) -> SsoStatus:
    """Store ``kind``'s app credentials in Casdoor, attach the provider to the mesh's
    sign-in application (first-time registration through it when ``allow_signup``) and
    read the result back. ``ok`` only when the read-back shows the provider on the login
    page (and registrable, when asked); otherwise ``message`` says what is missing.

    Idempotent: running it again with new credentials replaces the old ones. Other
    providers on the application are left exactly as they were."""
    kind = (kind or "").lower()
    why = kind_problem(kind) or credentials_problem(client_id, client_secret)
    if why:
        return SsoStatus(False, why)
    cid, sec = client_id.strip(), client_secret.strip()
    words = KIND_WORDS[kind]
    try:
        cd = _admin(target, opener)
        cd.login(admin_password(generator_dir, env), on_line=on_line)
        app = _app(cd)                       # refuse early when there is nothing to attach to
        if on_line:
            on_line(f"[sso] storing the {words} app credentials in {target.url}")
        body = {"owner": "admin", "name": _name(kind), "displayName": words,
                "category": "OAuth", "type": KINDS[kind], "method": "Normal",
                "clientId": cid, "clientSecret": sec}
        existing = cd._ok("GET", f"/api/get-provider?id=admin/{_name(kind)}")
        if isinstance(existing, dict) and existing.get("name"):
            merged = dict(existing)
            merged.update(body)
            cd._ok("POST", f"/api/update-provider?id=admin/{_name(kind)}", body=merged)
        else:
            cd._ok("POST", "/api/add-provider", body=body)
        link = {"owner": "", "name": _name(kind), "canSignUp": bool(allow_signup),
                "canSignIn": True, "canUnlink": True, "prompted": False,
                "alertType": "None", "rule": "None"}
        others = [p for p in (app.get("providers") or [])
                  if isinstance(p, dict) and p.get("name") != _name(kind)]
        app["providers"] = others + [link]
        if allow_signup:
            app["enableSignUp"] = True
        cd._ok("POST", f"/api/update-application?id=admin/{APP_CLIENT_ID}", body=app)
        back = _read(cd)
    except CasdoorError as e:
        return SsoStatus(False, str(e))
    got = back.state(kind)
    if not got.configured:
        back.ok, back.message = False, (f"Casdoor said ok but does not hold the {words} "
                                        "credentials when read back.")
    elif not got.on_login_page:
        back.ok, back.message = False, (f"{words} is stored but is not attached to the "
                                        "sign-in application, so no button will show.")
    elif allow_signup and not got.can_register:
        back.ok, back.message = False, (f"{words} signs in, but first-time registration "
                                        "through it did not stick (the application still "
                                        "has sign-up off).")
    else:
        back.message = (f"{words} is on in Casdoor (read back): its button is on Casdoor's "
                        "sign-in page"
                        + (" and a first-time visitor can register through it" if allow_signup
                           else " (people who already have an account can use it; "
                                "registration through it is off)")
                        + ". The mesh's own web login page shows it only once it reads "
                          "the options list; the options box says whether it does.")
    return back


def disable_provider(target: Target, generator_dir: str, kind: str, *, env=None,
                     opener=None, on_line=None) -> SsoStatus:
    """Take ``kind``'s button off the sign-in page and delete the stored credentials.
    Accounts people already made through it are not touched."""
    kind = (kind or "").lower()
    why = kind_problem(kind)
    if why:
        return SsoStatus(False, why)
    words = KIND_WORDS[kind]
    try:
        cd = _admin(target, opener)
        cd.login(admin_password(generator_dir, env), on_line=on_line)
        app = _app(cd)
        app["providers"] = [p for p in (app.get("providers") or [])
                            if isinstance(p, dict) and p.get("name") != _name(kind)]
        if not app["providers"]:
            app["providers"] = None      # how Casdoor's own apps say "none" (live kind lane)
        cd._ok("POST", f"/api/update-application?id=admin/{APP_CLIENT_ID}", body=app)
        prov = cd._ok("GET", f"/api/get-provider?id=admin/{_name(kind)}")
        if isinstance(prov, dict) and prov.get("name"):
            cd._ok("POST", "/api/delete-provider", body=prov)
        back = _read(cd)
    except CasdoorError as e:
        return SsoStatus(False, str(e))
    got = back.state(kind)
    if got.on_login_page or got.configured:
        back.ok, back.message = False, f"{words} is still set up when read back."
    else:
        back.message = f"{words} is off in Casdoor: its button is gone from Casdoor's sign-in page."
    return back


def describe(st: SsoStatus) -> list[str]:
    """The lines both screens show: what people can use to sign in, plainly, with the
    two places (Casdoor's page, the mesh's web login) kept apart."""
    if not st.ok:
        return [st.message]
    lines = ["Password: always on."]
    for p in st.providers:
        words = KIND_WORDS[p.kind]
        if p.on_login_page:
            lines.append(f"{words}: set up in Casdoor, "
                         + ("first-time registration allowed" if p.can_register
                            else "sign-in only (no first-time registration)"))
        elif p.configured:
            lines.append(f"{words}: credentials stored in Casdoor, but not attached to "
                         "the sign-in application")
        else:
            lines.append(f"{words}: off (no app credentials)")
    lines.append("Registration in Casdoor: " + ("on" if st.signup_enabled else "off"))
    if st.web_login == "offers":
        names = ", ".join(KIND_WORDS.get(i, i) for i in st.web_login_providers) or "no provider"
        lines.append(f"The mesh's web login page offers: password, {names}"
                     + ("; registration on" if st.web_login_registration else
                        "; registration off") + ".")
    elif st.web_login == "not-yet":
        lines.append("The mesh's web login page does NOT offer these yet: it is its own "
                     "password form and does not read a provider list. It needs "
                     f"{WEB_LOGIN_OPTIONS_PATH} in user-bff and the buttons in login-ui.")
    elif st.web_login == "down":
        lines.append("Could not reach the mesh's front door to see what its web login offers.")
    return lines
