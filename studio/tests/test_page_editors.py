"""The page editors' GitHub connection, set once (hugmesh-generator#1609, phase 1).

core/page_editors.py is the one definition; ImageConfig carries it to the builder
(--page-editors, tests/scripts/test-page-editors.sh pins the builder side), and the Docker lane
turns it into tests/stack/.compose.page-editors.yaml. No token is ever stored or read.
"""
import json
import os
import re

import pytest

from hugmesh_studio.core import page_editors as pe
from hugmesh_studio.core.config import ImageConfig
from hugmesh_studio.core.local_mesh_bootstrap import LocalMeshBootstrap, LocalMeshBootstrapConfig
from hugmesh_studio.core.local_stack_node import LocalStackNode

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
FULL = {"org": "acme", "pages_repo": "hugmesh-host-shell-{domain}", "settings_repo": "gitops"}


# ── the one definition ─────────────────────────────────────────────────────────
def test_off_by_default_and_empty_means_off():
    for raw in (None, {}, {"org": " "}, "junk", 7):
        assert pe.builder_value(raw) == ""
        assert pe.admin_settings(raw) == {}
        assert pe.compose_overlay(raw) == ""
    assert pe.problems(None) == [] and pe.problems({}) == []


def test_a_full_setting_names_both_repositories_under_the_org():
    assert pe.enabled(FULL)
    assert pe.pages_slug(FULL) == "acme/hugmesh-host-shell-{domain}"
    assert pe.settings_slug(FULL) == "acme/gitops"
    assert pe.builder_value(FULL) == "acme/hugmesh-host-shell-{domain},acme/gitops"
    assert pe.builder_value({"org": "acme", "pages_repo": "p"}) == "acme/p"
    assert pe.admin_settings(FULL) == {"app.contentedit.mode": "pull-request",
                                       "app.contentedit.pages.repo": "acme/hugmesh-host-shell-{domain}",
                                       "app.contentedit.attributes.repo": "acme/gitops"}


@pytest.mark.parametrize("raw,needle", [
    ({"pages_repo": "p"}, "GitHub organisation"),
    ({"org": "acme"}, "name of the pages repository"),
    ({"org": "-acme", "pages_repo": "p"}, "not a GitHub organisation"),
    ({"org": "a" * 40, "pages_repo": "p"}, "not a GitHub organisation"),
    ({"org": "acme", "pages_repo": "acme/p"}, "without the 'owner/' part"),
    ({"org": "acme", "pages_repo": "my pages"}, "not a GitHub repository name"),
    ({"org": "acme", "pages_repo": ".."}, "not a GitHub repository name"),
    ({"org": "acme", "pages_repo": "p", "settings_repo": "s;rm"}, "settings repository"),
    ({"org": "acme", "pages_repo": "p", "token_file": "relative/tok"}, "full path"),
    ({"org": "acme", "pages_repo": "p", "colour": "red"}, "has no 'colour'"),
    ({"org": 7, "pages_repo": "p"}, "must be text"),
    ("junk", "must be an object"),
])
def test_every_problem_is_named_in_plain_words(raw, needle):
    why = pe.problems(raw)
    assert why and any(needle in w for w in why), why
    assert pe.builder_value(raw) == "" and pe.compose_overlay(raw) == ""


def test_an_image_never_takes_a_token_path():
    raw = dict(FULL, token_file="/srv/keys/gh-token")
    assert pe.problems(raw) == []                              # the Docker lane takes it
    assert any("token_file" in w for w in pe.problems(raw, pe.IMAGE_KEYS))
    assert pe.builder_value(raw) == ""                          # so the builder never sees it


def test_clean_keeps_only_known_text_keys():
    assert pe.clean({"org": " acme ", "pages_repo": "p", "x": 1, "settings_repo": ""}) == \
        {"org": "acme", "pages_repo": "p"}


# ── the Docker lane's overlay ──────────────────────────────────────────────────
def test_the_overlay_sets_the_three_settings_and_mounts_the_token_file_by_reference(tmp_path):
    tok = tmp_path / "gh-token"
    tok.write_text("github_pat_NEVER_COPIED\n", encoding="utf-8")
    raw = dict(FULL, token_file=str(tok))
    text = pe.compose_overlay(raw)
    assert "APP_CONTENTEDIT_MODE: \"pull-request\"" in text
    assert "APP_CONTENTEDIT_PAGES_REPO: \"acme/hugmesh-host-shell-{domain}\"" in text
    assert "APP_CONTENTEDIT_ATTRIBUTES_REPO: \"acme/gitops\"" in text
    assert f"APP_CONTENTEDIT_GITHUB_TOKEN_FILE: \"{pe.TOKEN_MOUNT}\"" in text
    assert f"file: {json.dumps(str(tok))}" in text
    assert "NEVER_COPIED" not in text                          # the token itself is never in it
    assert "APP_CONTENTEDIT_GITHUB_TOKEN:" not in text         # nor in an environment variable


def test_without_a_token_file_the_editors_are_on_and_nothing_is_mounted():
    text = pe.compose_overlay(FULL)
    assert "APP_CONTENTEDIT_MODE" in text and "secrets:" not in text and "TOKEN" not in text


def test_a_dollar_in_the_token_path_is_not_read_as_a_compose_variable():
    text = pe.compose_overlay(dict(FULL, token_file="/srv/keys/$HOME/tok"))
    assert 'file: "/srv/keys/$$HOME/tok"' in text


def test_write_overlay_writes_and_removes(tmp_path):
    path = pe.write_overlay(str(tmp_path), FULL)
    assert path == os.path.join(str(tmp_path), "tests", "stack", ".compose.page-editors.yaml")
    assert open(path, encoding="utf-8").read() == pe.compose_overlay(FULL)
    assert pe.write_overlay(str(tmp_path), {}) is None
    assert not os.path.exists(path)
    assert pe.write_overlay(str(tmp_path), {}) is None         # nothing there: still fine


def test_the_token_file_check_only_looks_for_the_file(tmp_path):
    assert pe.token_file_problem(FULL) == ""
    assert "is not there" in pe.token_file_problem(dict(FULL, token_file=str(tmp_path / "nope")))
    (tmp_path / "t").write_text("x")
    assert pe.token_file_problem(dict(FULL, token_file=str(tmp_path / "t"))) == ""


# ── the Makefile and git ───────────────────────────────────────────────────────
def test_the_makefile_adds_the_overlay_only_while_the_file_exists():
    make = open(os.path.join(REPO, "Makefile"), encoding="utf-8").read()
    assert "STACK_PAGE_EDITORS_COMPOSE := tests/stack/.compose.page-editors.yaml" in make
    assert ("STACK_PAGE_EDITORS_FLAGS := $(if $(wildcard $(STACK_PAGE_EDITORS_COMPOSE)),"
            "-f $(STACK_PAGE_EDITORS_COMPOSE),)") in make
    assert pe.OVERLAY_RELPATH.replace(os.sep, "/") == "tests/stack/.compose.page-editors.yaml"
    up = [l for l in make.splitlines() if l.rstrip().endswith(" up -d") and "$(STACK_COMPOSE)" in l]
    assert up and all("$(STACK_PAGE_EDITORS_FLAGS)" in l for l in up)
    build = [l for l in make.splitlines() if l.rstrip().endswith(" build") and "$(STACK_COMPOSE)" in l]
    assert build and all("$(STACK_PAGE_EDITORS_FLAGS)" in l for l in build)


def test_the_overlay_is_gitignored():
    gi = open(os.path.join(REPO, ".gitignore"), encoding="utf-8").read()
    assert re.search(r"^tests/stack/\.compose\.page-editors\.yaml$", gi, re.M)


def test_the_compose_service_is_the_admin_service():
    text = open(os.path.join(REPO, "tests", "stack", "compose.local.yaml"), encoding="utf-8").read()
    assert re.search(rf"^  {pe.COMPOSE_SERVICE}:$", text, re.M)


# ── ImageConfig ────────────────────────────────────────────────────────────────
def test_image_config_round_trips_and_omits_the_setting_when_empty():
    assert "page_editors" not in ImageConfig().to_dict()
    c = ImageConfig(platform="x86", mode="mesh", role="backend", page_editors=dict(FULL))
    d = c.to_dict()
    assert d["page_editors"] == FULL
    assert ImageConfig.from_dict(json.loads(json.dumps(d))).page_editors == FULL


def test_image_config_refuses_a_bad_setting_loudly():
    with pytest.raises(ValueError, match="page_editors"):
        ImageConfig.from_dict({"page_editors": {"org": "acme", "pages_repo": "acme/p"}})
    with pytest.raises(ValueError, match="token_file"):
        ImageConfig.from_dict({"page_editors": dict(FULL, token_file="/x")})
    assert ImageConfig.from_dict({"page_editors": None}).page_editors == {}


def test_the_mesh_manifest_carries_the_setting_only_when_set():
    on = ImageConfig(platform="x86", mode="mesh", role="backend", page_editors=dict(FULL))
    assert on.mesh_manifest()["page_editors"] == FULL
    assert "page_editors" not in ImageConfig(platform="x86", mode="mesh", role="backend").mesh_manifest()


def test_no_setting_keeps_every_command_line_byte_identical():
    a = ImageConfig(platform="x86", mode="mesh", role="backend").to_cli_args()
    b = ImageConfig(platform="x86", mode="mesh", role="backend",
                    page_editors={"org": "acme"}).to_cli_args()      # incomplete: off
    assert a == b and "--page-editors" not in a


# ── the Docker lane ────────────────────────────────────────────────────────────
def test_the_bootstrap_config_round_trips_and_is_lenient_on_load():
    cfg = LocalMeshBootstrapConfig(page_editors=dict(FULL, token_file="/srv/keys/gh-token"))
    back = LocalMeshBootstrapConfig.from_dict(json.loads(json.dumps(cfg.to_dict())))
    assert back.page_editors == cfg.page_editors
    junk = LocalMeshBootstrapConfig.from_dict({"page_editors": {"org": "acme", "x": 1, "pages_repo": 3}})
    assert junk.page_editors == {"org": "acme"}
    assert LocalMeshBootstrapConfig.from_dict({"page_editors": "junk"}).page_editors == {}


def test_the_bootstrap_validates_and_plans_the_setting(tmp_path):
    bad = LocalMeshBootstrap(str(tmp_path), LocalMeshBootstrapConfig(page_editors={"org": "acme"}))
    assert any(p.startswith("Page editors: ") for p in bad.validate())
    good = LocalMeshBootstrap(str(tmp_path), LocalMeshBootstrapConfig(
        page_editors=dict(FULL, token_file=str(tmp_path / "missing"))))
    assert not any(p.startswith("Page editors: ") for p in good.validate())
    assert any("token file" in w and "is not there" in w for w in good.warnings())
    assert "Page editors: pull requests to acme/hugmesh-host-shell-{domain} (pages) and acme/gitops" \
        in good.plan()
    assert "Page editors" not in LocalMeshBootstrap(str(tmp_path), LocalMeshBootstrapConfig()).plan()


def test_the_stack_node_writes_the_overlay_at_bring_up_and_removes_it_when_off(tmp_path):
    gen = str(tmp_path)
    os.makedirs(os.path.join(gen, "tests", "stack"))
    path = pe.overlay_path(gen)
    LocalStackNode(gen, page_editors_setting=FULL)._build_env(write_overlays=True)
    assert open(path, encoding="utf-8").read() == pe.compose_overlay(FULL)
    # a read-only preflight never writes, and a caller that knows nothing leaves it alone
    LocalStackNode(gen, page_editors_setting={})._build_env(write_overlays=False)
    LocalStackNode(gen)._build_env(write_overlays=True)
    assert os.path.exists(path)
    LocalStackNode(gen, page_editors_setting={})._build_env(write_overlays=True)
    assert not os.path.exists(path)


def test_the_bootstrap_hands_the_setting_to_the_stack_node(tmp_path):
    b = LocalMeshBootstrap(str(tmp_path), LocalMeshBootstrapConfig(page_editors=dict(FULL)))
    assert b._stack_node().page_editors == FULL
