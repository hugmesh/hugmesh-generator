"""What the Studio shows of the page editors' GitHub connection (hugmesh-generator#1609 phase 4).

core/page_editors_check.py, Qt-free (this file runs on every pre-merge leg): the rows the
Pages box and the running mesh box show for a saved setting, and the running mesh's own check
(hugmesh-admin-bff-api #301, GET /bff/admin/content-editors/check) through a fake opener, so
the URL, the headers and every refusal are the real code's. The token never appears.
"""
import io
import json
import urllib.error

from hugmesh_studio.core import page_editors_check as pec
from hugmesh_studio.core.domain_theme import TokenSource

FULL = {"org": "exampleorg", "pages_repo": "hugmesh-host-shell-{domain}", "settings_repo": "gitops"}
TOKEN = "github_pat_NEVER_SHOWN"
ADMIN = TokenSource(token="admin-bearer-NEVER_SHOWN", origin="argument")


# ── what this Studio set ───────────────────────────────────────────────────────
def test_off_is_no_rows():
    for raw in (None, {}, {"org": " "}):
        assert pec.connection_rows(raw, "docker") == []
        assert pec.connection_rows(raw, "image") == []


def _rows(raw, lane):
    return {r.label: r for r in pec.connection_rows(raw, lane)}


def test_a_full_setting_shows_org_repos_mode_and_where_the_token_comes_from(tmp_path):
    tok = tmp_path / "tok"
    tok.write_text(TOKEN, encoding="utf-8")
    rows = _rows(dict(FULL, token_file=str(tok)), "docker")
    assert rows["Organisation"].value == "exampleorg"
    assert rows["Pages repository"].value == "exampleorg/hugmesh-host-shell-{domain}"
    assert rows["Settings repository"].value == "exampleorg/gitops"
    assert rows["Editor mode"].value.startswith("pull request")
    assert str(tok) in rows["Token"].value and not rows["Token"].problem
    assert not any(r.problem for r in rows.values())
    assert TOKEN not in repr(rows)                       # the file is never opened


def test_the_docker_lane_says_when_the_token_file_is_missing_or_not_named(tmp_path):
    rows = _rows(dict(FULL, token_file=str(tmp_path / "nope")), "docker")
    assert "is not there" in rows["Token"].problem
    rows = _rows(FULL, "docker")
    assert rows["Token"].value == "none named" and "no token is set" in rows["Token"].problem


def test_an_image_names_the_cluster_secret_and_takes_no_token_path():
    rows = _rows(FULL, "image")
    assert pec.CLUSTER_SECRET in rows["Token"].value
    rows = _rows(dict(FULL, token_file="/srv/tok"), "image")     # dropped, never shown
    assert "/srv/tok" not in repr(rows)


def test_without_a_settings_repo_only_the_pages_editor_is_on():
    rows = _rows({"org": "exampleorg", "pages_repo": "pages"}, "image")
    assert "only the pages editor" in rows["Settings repository"].value
    assert rows["Editor mode"].value.startswith("pull request")


def test_a_problem_lands_on_its_own_row_and_turns_the_mode_off():
    rows = _rows({"org": "-bad", "pages_repo": "owner/pages"}, "image")
    assert "not a GitHub organisation" in rows["Organisation"].problem
    assert "without the 'owner/' part" in rows["Pages repository"].problem
    assert rows["Editor mode"].value == "off" and rows["Editor mode"].problem
    rows = _rows({"org": "exampleorg"}, "image")
    assert rows["Pages repository"].value == "(not set)"
    assert "pages repository" in rows["Pages repository"].problem


def test_the_guidance_names_the_owner_the_repositories_and_both_permissions():
    text = " ".join(pec.TOKEN_GUIDANCE)
    for needle in ("fine-grained", "Resource owner", "Only select repositories",
                   "Contents, read and write", "Pull requests, read and write"):
        assert needle in text


# ── the running mesh's check ───────────────────────────────────────────────────
class _Resp(io.BytesIO):
    def __enter__(self):
        return self

    def __exit__(self, *a):
        return False


class _Opener:
    def __init__(self, body=None, status=None, exc=None):
        self.body, self.status, self.exc, self.seen = body, status, exc, []

    def open(self, req, timeout=None):
        self.seen.append(req)
        if self.exc is not None:
            raise self.exc
        if self.status is not None:
            raise urllib.error.HTTPError(req.full_url, self.status, "x", {}, io.BytesIO(b"{}"))
        return _Resp(json.dumps(self.body).encode())


ANSWER = {
    "mode": "pull-request", "domain": "a.example",
    "credential": {"present": True, "source": "secret", "problem": ""},
    "repos": [
        {"use": "pages", "repo": "exampleorg/hugmesh-host-shell-a-example", "checked": True,
         "read": True, "push": True, "pullRequests": True, "ok": True, "problem": ""},
        {"use": "settings", "repo": "exampleorg/gitops", "checked": True, "read": True,
         "push": False, "pullRequests": True, "ok": False,
         "problem": "GitHub says the token cannot push to exampleorg/gitops: it needs Contents "
                    "read and write."},
    ],
    "ok": False,
}


def test_the_check_asks_the_admin_service_with_the_admin_token_and_the_domain():
    op = _Opener(ANSWER)
    res = pec.run_check("https://localhost:8488/", domain="a.example", token_source=ADMIN,
                        opener=op)
    req = op.seen[0]
    assert req.full_url == "https://localhost:8488/bff/admin/content-editors/check?domain=a.example"
    assert req.get_method() == "GET"
    assert req.get_header("Authorization") == "Bearer " + ADMIN.token
    assert not res.error and res.mode == "pull-request" and res.credential_present
    assert [r["use"] for r in res.repos] == ["pages", "settings"]


def test_describe_says_which_repository_fails_and_why_in_plain_words():
    lines = pec.describe(pec.CheckResult.from_json(ANSWER))
    assert lines[0] == "The page editors' token cannot do everything it needs on GitHub."
    text = "\n".join(lines)
    assert "Token: present, from the cluster secret" in text
    assert "Pages repository exampleorg/hugmesh-host-shell-a-example: works" in text
    assert "Settings repository exampleorg/gitops: read yes, push no" in text
    assert "needs Contents read and write" in text
    assert ADMIN.token not in text


def test_a_working_connection_says_so_first():
    ok = dict(ANSWER, ok=True, repos=[ANSWER["repos"][0]])
    assert pec.describe(pec.CheckResult.from_json(ok))[0] == \
        "The page editors can open pull requests on GitHub."


def test_no_token_on_the_mesh_and_a_dark_mesh_are_their_own_headlines():
    none = dict(ANSWER, credential={"present": False, "source": "none",
                                    "problem": "the secret has no key token"})
    lines = pec.describe(pec.CheckResult.from_json(none))
    assert lines[0] == "The page editors have no GitHub token on this mesh."
    assert "Token: none (the secret has no key token)" in lines
    dark = dict(ANSWER, mode="none")
    lines = pec.describe(pec.CheckResult.from_json(dark))
    assert lines[0] == "The page editors do not use GitHub on this mesh."
    assert any("off (editing from the web is not set up)" in w for w in lines)


def test_no_admin_token_sends_nothing_and_says_where_to_put_one():
    op = _Opener(ANSWER)
    res = pec.run_check("https://localhost:8488", opener=op,
                        token_source=TokenSource(detail="no mesh-admin token available.",
                                                 remedy="Store one in Vault."))
    assert op.seen == []
    assert "Store one in Vault." in res.error and "superadmin" in res.error
    assert pec.describe(res)[0].startswith("Not checked:")


def test_no_running_mesh_sends_nothing():
    op = _Opener(ANSWER)
    res = pec.run_check("", token_source=ADMIN, opener=op)
    assert op.seen == [] and "no mesh is running" in res.error


def test_each_refusal_says_what_to_do():
    for status, needle in ((401, "did not accept the admin token"),
                           (403, "not a superadmin's"),
                           (404, "older than hugmesh-admin-bff-api #301"),
                           (500, "HTTP 500")):
        res = pec.run_check("https://localhost:8488", token_source=ADMIN,
                            opener=_Opener(status=status))
        assert needle in res.error and res.status == status
        assert ADMIN.token not in res.error


def test_an_unreachable_door_and_a_non_json_answer_are_reported_not_raised():
    res = pec.run_check("https://localhost:8488", token_source=ADMIN,
                        opener=_Opener(exc=urllib.error.URLError("connection refused")))
    assert "could not reach the mesh's front door" in res.error
    assert "connection refused" in res.error

    class _Html(_Opener):
        def open(self, req, timeout=None):
            return _Resp(b"<html>sign in</html>")
    res = pec.run_check("https://localhost:8488", token_source=ADMIN, opener=_Html())
    assert "not JSON" in res.error


def test_a_strange_answer_never_raises():
    for body in ([], {"repos": "x"}, {"repos": [1, None, {"use": 3}]}, {"credential": 7}):
        res = pec.CheckResult.from_json(body)
        pec.describe(res)                                 # never raises


def test_the_default_opener_never_uses_a_proxy(monkeypatch):
    monkeypatch.setenv("HTTPS_PROXY", "http://proxy.invalid:1")
    op = pec._default_opener("")
    import urllib.request
    # urllib adds a ProxyHandler reading HTTPS_PROXY unless one is passed in; the empty one
    # passed in has no proxies, so the opener ends up with none at all
    assert not [h for h in op.handlers if getattr(h, "proxies", None)]
    assert [h for h in urllib.request.build_opener().handlers if getattr(h, "proxies", None)]
