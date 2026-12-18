"""Google/Discord sign-in on the running mesh, and temporary passwords for its people.

Against the stub Casdoor (a real HTTP server with real state), so what is proven is what
Casdoor was told AND what it reads back. The two things this guards:

  * a provider is reported ON only when the read-back shows its button would be on the
    sign-in page (and registrable, when asked) — never because a write answered ok;
  * the app secret and the temporary password never appear in a message, a journal or
    a read-back.
"""
from __future__ import annotations

import json

import pytest

from _casdoor_stub import stub  # noqa: F401  (the fixture)
from hugmesh_studio.core import mesh_accounts as ma
from hugmesh_studio.core import mesh_sso as sso
from test_mesh_accounts import ADMIN_PW, _central, _get, _gd, _login_ok, cas  # noqa: F401

SECRET = "GOCSPX-super-secret-value-0123456789"
CLIENT = "1234567890-abc.apps.googleusercontent.com"
APP = {"application:admin/app-user-bff": {
    "owner": "admin", "name": "app-user-bff", "enableSignUp": False,
    "providers": [{"name": "keep-me", "canSignIn": True, "canSignUp": False}]}}


def _on(cas, tmp_path, **kw):
    url, journal = cas(seed=APP)
    return url, journal, _central(url), _gd(tmp_path)


def test_enabling_google_is_proven_by_the_read_back(cas, tmp_path):
    url, _, target, gd = _on(cas, tmp_path)
    st = sso.enable_provider(target, gd, "google", CLIENT, SECRET)
    assert st.ok, st.message
    g = st.state("google")
    assert g.configured and g.on_login_page and g.can_register and g.client_id == CLIENT
    assert st.signup_enabled and not st.state("discord").configured
    app = _get(url, "/api/get-application?id=admin/app-user-bff")
    names = [p["name"] for p in app["providers"]]
    assert names == ["keep-me", "hugmesh-google"], "other providers must be left alone"
    assert app["enableSignUp"] is True


def test_the_secret_is_never_echoed_or_readable(cas, tmp_path):
    url, journal, target, gd = _on(cas, tmp_path)
    st = sso.enable_provider(target, gd, "google", CLIENT, SECRET)
    stored = _get(url, "/api/get-provider?id=admin/hugmesh-google")
    assert stored["clientSecret"] == "***"
    assert SECRET not in st.message and SECRET not in json.dumps(st.__dict__, default=str)
    assert SECRET not in journal.read_text()


def test_sign_in_only_leaves_registration_off(cas, tmp_path):
    _, _, target, gd = _on(cas, tmp_path)
    st = sso.enable_provider(target, gd, "discord", "9876543210123", SECRET,
                             allow_signup=False)
    assert st.ok and st.state("discord").on_login_page
    assert not st.state("discord").can_register and not st.signup_enabled
    assert "registration through it is off" in st.message


def test_again_with_new_credentials_replaces_them_without_duplicating(cas, tmp_path):
    url, _, target, gd = _on(cas, tmp_path)
    sso.enable_provider(target, gd, "google", CLIENT, SECRET)
    st = sso.enable_provider(target, gd, "google", "other-client-id-1", "another-secret-9")
    assert st.ok and st.state("google").client_id == "other-client-id-1"
    app = _get(url, "/api/get-application?id=admin/app-user-bff")
    assert [p["name"] for p in app["providers"]].count("hugmesh-google") == 1


def test_a_write_that_vanishes_is_a_failure_not_a_success(cas, tmp_path):
    url, _ = cas(mode="writes-vanish", seed=APP)
    st = sso.enable_provider(_central(url), _gd(tmp_path), "google", CLIENT, SECRET)
    assert not st.ok and "not hold" in st.message or "not attached" in st.message


def test_denied_writes_are_failures(cas, tmp_path):
    url, _ = cas(mode="deny-writes", seed=APP)
    st = sso.enable_provider(_central(url), _gd(tmp_path), "google", CLIENT, SECRET)
    assert not st.ok and "refused" in st.message


def test_no_sign_in_application_is_said_plainly(cas, tmp_path):
    url, _ = cas()                                   # nothing seeded
    st = sso.enable_provider(_central(url), _gd(tmp_path), "google", CLIENT, SECRET)
    assert not st.ok and "no sign-in application" in st.message


@pytest.mark.parametrize("kind,cid,sec,word", [
    ("github", CLIENT, SECRET, "Not a provider"),
    ("google", "", SECRET, "client id"),
    ("google", "has space in it", SECRET, "does not look like a client id"),
    ("google", CLIENT, "", "client secret"),
    ("google", CLIENT, "short", "does not look like a client secret"),
    ("google", CLIENT, CLIENT, "two different values"),
])
def test_bad_credentials_are_refused_before_any_call(cas, tmp_path, kind, cid, sec, word):
    url, journal = cas(seed=APP)
    st = sso.enable_provider(_central(url), _gd(tmp_path), kind, cid, sec)
    assert not st.ok and word in st.message
    assert not journal.exists() or "add-provider" not in journal.read_text()


def test_disabling_takes_the_button_and_the_credentials_away(cas, tmp_path):
    url, _, target, gd = _on(cas, tmp_path)
    sso.enable_provider(target, gd, "google", CLIENT, SECRET)
    st = sso.disable_provider(target, gd, "google")
    assert st.ok, st.message
    assert not st.state("google").configured and not st.state("google").on_login_page
    app = _get(url, "/api/get-application?id=admin/app-user-bff")
    assert [p["name"] for p in app["providers"]] == ["keep-me"]


def test_status_and_the_plain_lines_both_screens_show(cas, tmp_path):
    _, _, target, gd = _on(cas, tmp_path)
    sso.enable_provider(target, gd, "google", CLIENT, SECRET)
    lines = sso.describe(sso.status(target, gd))
    assert lines[0] == "Password: always on."
    assert any(l.startswith("Google: set up in Casdoor, first-time registration") for l in lines)
    assert any(l.startswith("Discord: off") for l in lines)
    assert lines[-1] == "Registration in Casdoor: on"


# ── temporary passwords ──────────────────────────────────────────────────────────────
def test_a_temporary_password_replaces_the_old_one_and_keeps_the_account(cas, tmp_path):
    url, _ = cas()
    gd, target = _gd(tmp_path), _central(url)
    assert ma.create_account(target, gd, "alice", "alice-pass-1", ["ROLE_MOD"]).ok
    out = ma.issue_temporary_password(target, gd, "alice")
    assert out.ok, out.message
    assert out.password and out.password not in out.message
    assert _login_ok(url, "alice", out.password)
    assert not _login_ok(url, "alice", "alice-pass-1"), "the old password must stop working"
    assert "hugmesh/alice" in _get(url, "/api/get-role?id=hugmesh/ROLE_MOD")["users"]
    again = ma.issue_temporary_password(target, gd, "alice")
    assert again.password != out.password


def test_a_temporary_password_for_nobody_changes_nothing(cas, tmp_path):
    url, _ = cas()
    gd, target = _gd(tmp_path), _central(url)
    ma.create_account(target, gd, "bob", "bob-pass-12", [])
    out = ma.issue_temporary_password(target, gd, "ghost")
    assert not out.ok and "does not exist" in out.message and out.password == ""
    assert _get(url, "/api/get-user?id=hugmesh/ghost") is None


def test_create_still_refuses_an_existing_name(cas, tmp_path):
    url, _ = cas()
    gd, target = _gd(tmp_path), _central(url)
    ma.create_account(target, gd, "carol", "carol-pass-1", [])
    assert not ma.create_account(target, gd, "carol", "x-new-pass-1", []).ok


def test_the_module_is_qt_free():
    import hugmesh_studio.core.mesh_sso as m
    assert "Qt" not in open(m.__file__).read().split('"""', 2)[2].split("import", 1)[0]


# ── what the mesh's WEB LOGIN offers (it is its own form, not Casdoor's page) ─────────
class _Resp:
    def __init__(self, body): self._b = body
    def read(self, n=-1): return self._b
    def __enter__(self): return self
    def __exit__(self, *a): return False


class _Opener:
    def __init__(self, result): self.result = result
    def open(self, req, timeout=0):
        if isinstance(self.result, Exception):
            raise self.result
        return _Resp(self.result)


def test_the_web_login_is_reported_separately_and_honestly(cas, tmp_path):
    import urllib.error
    _, _, target, gd = _on(cas, tmp_path)
    sso.enable_provider(target, gd, "google", CLIENT, SECRET)
    for result, state in ((urllib.error.HTTPError("u", 404, "nf", {}, None), "not-yet"),
                          (b"<html>not json</html>", "not-yet"),
                          (urllib.error.URLError("refused"), "down"),
                          (b'{"providers":[{"id":"google"}],"registration":true}', "offers")):
        st = sso.status(target, gd, front_door="https://localhost:1", web_opener=_Opener(result))
        assert st.web_login == state, (result, st.web_login)
    lines = sso.describe(sso.status(target, gd, front_door="https://x",
                                    web_opener=_Opener(urllib.error.HTTPError("u", 404, "n", {}, None))))
    assert any("does NOT offer these yet" in l and "/bff/login-options" in l for l in lines)
    ok = sso.describe(sso.status(target, gd, front_door="https://x", web_opener=_Opener(
        b'{"providers":[{"id":"google"}],"registration":true}')))
    assert any(l.startswith("The mesh\'s web login page offers: password, Google") for l in ok)
    assert not any("does NOT" in l for l in ok)


def test_casdoor_being_on_is_never_called_the_web_login(cas, tmp_path):
    _, _, target, gd = _on(cas, tmp_path)
    st = sso.enable_provider(target, gd, "google", CLIENT, SECRET)
    assert "Casdoor" in st.message and "web login" in st.message


def test_turning_off_leaves_an_app_that_never_had_providers_as_it_was(cas, tmp_path):
    """Found on the live kind lane: an application whose providers were null came back as
    [] after on-then-off. Equivalent to Casdoor, but a turn-off should leave no trace."""
    url, _ = cas(seed={"application:admin/app-user-bff": {
        "owner": "admin", "name": "app-user-bff", "enableSignUp": False, "providers": None}})
    target, gd = _central(url), _gd(tmp_path)
    assert sso.enable_provider(target, gd, "google", CLIENT, SECRET, allow_signup=False).ok
    assert sso.disable_provider(target, gd, "google").ok
    assert _get(url, "/api/get-application?id=admin/app-user-bff")["providers"] is None
