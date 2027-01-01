"""App attributes (core/app_attributes.py): the declared schemas, validation, omit-when-default
storage, the preview and the docker-lane overlay."""
from __future__ import annotations

import pytest

from hugmesh_studio.core import app_attributes as aa
from hugmesh_studio.core.domain_services import DOMAIN_CATALOGUE


def test_every_per_domain_app_has_a_declared_schema_and_the_schemas_are_sound():
    assert set(DOMAIN_CATALOGUE) <= set(aa.SCHEMAS), "an app with no schema is a bug"
    assert aa.schema_problems() == []
    for app in DOMAIN_CATALOGUE:
        assert aa.SCHEMAS[app]["note"].strip()


def test_a_broken_schema_is_reported():
    bad = {"x": {"note": "", "attributes": [
        {"key": "Bad Key", "label": "L", "type": "nope", "help": "h", "restart": "later"},
        {"key": "s", "label": "S", "type": "secretref", "default": "hunter2", "help": "h", "restart": "none"},
        {"key": "e", "label": "E", "type": "enum", "help": "h", "restart": "none"}]}}
    msgs = " | ".join(aa.schema_problems(bad))
    for w in ("note", "bad or repeated key", "unknown type", "restart must", "no default", "needs choices"):
        assert w in msgs, w


def test_known_settings_validate_and_junk_is_refused_in_words():
    assert aa.problems("akkoma", {"instance_name": "Our mesh", "admin_email": "a@b.example"}) == []
    assert "no setting" in aa.problems("akkoma", {"nope": 1})[0]
    assert "no declared settings" in aa.problems("ghost", {})[0]
    assert "expected form" in aa.problems("akkoma", {"admin_email": "not-an-email"})[0]
    assert "longer than 60" in aa.problems("akkoma", {"instance_name": "x" * 61})[0]
    assert "one line" in aa.problems("akkoma", {"instance_name": "a\nb"})[0]
    assert "on or off" in aa.problems("tuwunel", {"allow_federation": "yes"})[0]
    assert aa.problems("tuwunel", {"allow_federation": True}) == []
    assert "settings must be" in aa.all_problems({"akkoma": "x"})[0]


def test_a_secret_reference_is_a_name_never_a_secret():
    row = {"key": "api", "label": "A", "type": "secretref", "default": "", "help": "h", "restart": "none"}
    assert aa._value_problems(row, "vault/mastodon-smtp") == []
    for bad in ("p@ss word", "hunter2!", "", "a" * 200, "x\ny"):
        assert aa._value_problems(row, bad), bad
    sc = {"app": {"note": "n", "attributes": [dict(row, env="SMTP_PASSWORD")]}}
    old = dict(aa.SCHEMAS)
    aa.SCHEMAS.update(sc)
    try:
        assert aa.env_overlay("app", {"api": "vault/smtp"}) == {"HUG_ATTR_APP_API_SECRET_NAME": "vault/smtp"}
        assert aa.preview("app", {"api": "vault/smtp"})[0]["value"] == "secret: vault/smtp"
        assert aa.preview("app", {})[0]["value"] == "not set"
    finally:
        aa.SCHEMAS.clear()
        aa.SCHEMAS.update(old)


def test_clean_keeps_only_valid_non_default_known_values():
    got = aa.clean({"akkoma": {"instance_name": "Ours", "admin_email": "bad", "nope": 1,
                               "notify_email": ""},
                    "tuwunel": {"allow_federation": False},      # == default: omitted
                    "ghost": {"x": 1}, "games": {}, "phpbb": "junk"})
    assert got == {"akkoma": {"instance_name": "Ours"}}
    assert aa.clean(None) == {} and aa.clean([]) == {}


def test_effective_and_preview_show_defaults_and_flag_changes():
    eff = aa.effective("tuwunel", {"allow_federation": True})
    assert eff == {"allow_federation": True, "new_user_displayname_suffix": "",
                   "default_room": False, "default_room_name": "general",
                   "server_name": "", "default_room_topic": "Everyone on this mesh. Say hello."}
    rows = {r["key"]: r for r in aa.preview("tuwunel", {"allow_federation": True})}
    assert rows["allow_federation"]["value"] == "on" and not rows["allow_federation"]["default"]
    assert rows["new_user_displayname_suffix"]["default"] is True
    assert aa.preview("games", {}) == [] and aa.effective("games", {}) == {}


def test_env_overlay_is_only_the_edited_settings():
    assert aa.env_overlay("tuwunel", {}) == {}
    assert aa.env_overlay("tuwunel", {"allow_federation": True}) == {
        "HUG_ATTR_TUWUNEL_ALLOW_FEDERATION": "true"}
    assert aa.env_overlay("akkoma", {"instance_name": "Ours"}) == {
        "HUG_ATTR_AKKOMA_INSTANCE_NAME": "Ours"}


def test_the_lane_runs_one_copy_so_the_first_domain_wins_and_the_clash_is_named():
    a = {"name": "a.example", "app_attributes": {"akkoma": {"instance_name": "A"}}}
    b = {"name": "b.example", "app_attributes": {"akkoma": {"instance_name": "B",
                                                            "admin_email": "x@b.example"}}}
    env, notes = aa.lane_env([a, b])
    assert env == {"HUG_ATTR_AKKOMA_INSTANCE_NAME": "A", "HUG_ATTR_AKKOMA_ADMIN_EMAIL": "x@b.example"}
    assert len(notes) == 1 and "a.example sets it" in notes[0] and "b.example" in notes[0]
    assert aa.lane_env([a, dict(b, name="c.example", app_attributes={"akkoma": {"instance_name": "A"}})])[1] == []
    assert aa.lane_env([]) == ({}, [])


def test_every_schema_row_with_an_env_is_read_by_a_compose_file_with_its_old_default():
    import os
    root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    text = "".join(open(os.path.join(root, "tests", "stack", f), encoding="utf-8").read()
                   for f in os.listdir(os.path.join(root, "tests", "stack"))
                   if f.startswith("compose") and f.endswith(".yaml"))
    for app, sc in aa.SCHEMAS.items():
        for r in sc["attributes"]:
            if r.get("env"):
                d = r["default"]
                want = "${%s:-%s}" % (aa.var_name(app, r["key"]),
                                      "true" if d is True else "false" if d is False else d)
                assert want in text, f"{app}.{r['key']}: compose does not read {want}"


# ── the Domain row ─────────────────────────────────────────────────────────────────────────
import json

from hugmesh_studio.core.config import DOMAIN_OMIT_WHEN_EMPTY, Domain, ImageConfig


def test_a_domain_that_edits_nothing_is_written_exactly_as_before():
    assert "app_attributes" in DOMAIN_OMIT_WHEN_EMPTY
    row = ImageConfig(domains=[Domain(name="a.example")]).to_dict()["domains"][0]
    assert "app_attributes" not in row


def test_app_attributes_round_trip_and_junk_fails_loudly():
    d = Domain(name="a.example", app_attributes={"tuwunel": {"allow_federation": True}})
    cfg = ImageConfig(domains=[d])
    back = ImageConfig.from_dict(json.loads(json.dumps(cfg.to_dict())))
    assert back.domains[0].app_attributes == {"tuwunel": {"allow_federation": True}}
    raw = cfg.to_dict()
    raw["domains"][0]["app_attributes"] = {"akkoma": {"admin_email": "nope"}}
    with pytest.raises(ValueError, match="a.example.*expected form"):
        ImageConfig.from_dict(raw)
    raw["domains"][0]["app_attributes"] = "x"
    with pytest.raises(ValueError, match="mapping"):
        ImageConfig.from_dict(raw)


def test_the_stack_gets_only_this_meshs_attributes_never_an_inherited_one(monkeypatch):
    from hugmesh_studio.core.local_stack_node import LocalStackNode
    monkeypatch.setenv("HUG_ATTR_AKKOMA_INSTANCE_NAME", "from-the-shell")
    monkeypatch.setenv("HUG_ATTR_TUWUNEL_ALLOW_FEDERATION", "true")
    node = LocalStackNode(".", app_env={"HUG_ATTR_TUWUNEL_ALLOW_FEDERATION": "false",
                                        "NOT_AN_ATTR": "x"})
    env = node._build_env()
    assert env["HUG_ATTR_TUWUNEL_ALLOW_FEDERATION"] == "false"
    assert "HUG_ATTR_AKKOMA_INSTANCE_NAME" not in env and "NOT_AN_ATTR" not in env
    assert "HUG_ATTR_TUWUNEL_ALLOW_FEDERATION" not in LocalStackNode(".")._build_env()


# ── the text command ───────────────────────────────────────────────────────────────────────
def test_the_text_commands_set_reset_and_list_in_words():
    apps = ["akkoma", "tuwunel", "games"]
    a, msg = aa.apply_command({}, apps, "set akkoma instance_name Our Mesh")
    assert a == {"akkoma": {"instance_name": "Our Mesh"}} and "set" in msg
    a, _ = aa.apply_command(a, apps, "set tuwunel allow_federation on")
    assert a["tuwunel"] == {"allow_federation": True}
    listing = aa.apply_command(a, apps, "list")[1]
    assert "instance_name=Our Mesh (changed)" in listing and "allow_federation=on (changed)" in listing
    assert "games: nothing editable" in listing
    a, msg = aa.apply_command(a, apps, "reset akkoma instance_name")
    assert "akkoma" not in a and "default" in msg
    for bad, words in (("set akkoma admin_email nope", "expected form"),
                       ("set akkoma nope x", "no setting"),
                       ("set phpbb x y", "tick it first"),
                       ("set tuwunel allow_federation maybe", "on or off"),
                       ("set akkoma", "settings:"), ("frob a b c", "settings:")):
        same, msg = aa.apply_command(a, apps, bad)
        assert same == a and words in msg, (bad, msg)
    assert "no apps chosen" in aa.apply_command({}, [], "list")[1]


def test_the_committed_contract_file_is_exactly_the_schemas():
    """The BFF vendors specs/app-attributes/schemas.json; edit SCHEMAS and regenerate it with
    ``python -c "from hugmesh_studio.core import app_attributes as a; print(a.schemas_json(), end='')"``."""
    import os
    root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    with open(os.path.join(root, aa.SCHEMAS_JSON_RELPATH), encoding="utf-8") as fh:
        assert fh.read() == aa.schemas_json()


def test_tuwunel_declares_the_default_room_option():
    """The default Matrix room is an app attribute, so the GUI box, the TUI step, the
    `settings: as set` CLI and the vendored BFF contract all offer it from one declaration."""
    rows = {r["key"]: r for r in aa.SCHEMAS["tuwunel"]["attributes"]}
    assert rows["default_room"]["type"] == "bool" and rows["default_room"]["default"] is False
    assert rows["default_room_name"]["default"] == "general"
    assert aa.problems("tuwunel", {"default_room": True, "default_room_name": "lounge"}) == []
    assert aa.problems("tuwunel", {"default_room_name": "Has Space"}) != []
    env = aa.env_overlay("tuwunel", {"default_room": True, "default_room_name": "lounge"})
    assert env["HUG_ATTR_TUWUNEL_DEFAULT_ROOM"].lower() in ("true", "1")
    assert env["HUG_ATTR_TUWUNEL_DEFAULT_ROOM_NAME"] == "lounge"


def test_phpbb_declares_starting_categories():
    a = {x["key"]: x for x in aa.SCHEMAS["phpbb"]["attributes"]}["default_categories"]
    assert a["type"] == "string" and "General Discussion" in a["default"]
    assert a["env"] == "HUGMESH_FORUM_DEFAULT_CATEGORIES"


def test_kind_matrix_uses_the_first_real_domain_and_defaults_the_server_name_to_it():
    rows = [{"name": "x.localhost"}, {"name": "hugmesh.net"},
            {"name": "brand.example",
             "app_attributes": {"tuwunel": {"default_room": True, "default_room_name": "lounge"}}}]
    got = aa.kind_matrix(rows)
    assert got["domain"] == "brand.example" and got["server_name"] == "brand.example"
    assert got["default_room"] == "1" and got["default_room_name"] == "lounge"
    rows[2]["app_attributes"]["tuwunel"]["server_name"] = "chat.brand.example"
    assert aa.kind_matrix(rows)["server_name"] == "chat.brand.example"
    assert aa.kind_matrix([{"name": "a.localhost"}]) == {}


# ── the shell's sign-in address (issue #1823) ──────────────────────────────────────────────
LOGIN = "/signin/remoteEntry.json"


def test_the_sign_in_address_takes_only_this_site():
    for ok in ("", LOGIN, "https://mesh.example/a/remoteEntry.json",
               "https://login.mesh.example:8443/a/remoteEntry.json"):
        assert aa.problems("shell", {"login_remote": ok}, "mesh.example") == [], ok
    for bad in ("https://evil.example/a/remoteEntry.json", "https://evilmesh.example/a/remoteEntry.json",
                "https://mesh.example.evil.example/a/remoteEntry.json", "http://mesh.example/a/remoteEntry.json",
                "//evil.example/a/remoteEntry.json", "/a/../b/remoteEntry.json", "/a/other.js",
                "https://u@mesh.example/a/remoteEntry.json", LOGIN + "?x=1", LOGIN + "\nx"):
        assert aa.problems("shell", {"login_remote": bad}, "mesh.example"), bad


def test_every_domain_can_set_the_shell_without_ticking_an_app():
    assert aa.editable_apps([]) == ["shell"] and aa.editable_apps(["tube"]) == ["tube", "shell"]
    got, msg = aa.apply_command({}, aa.editable_apps(None), f"set shell login_remote {LOGIN}", "mesh.example")
    assert got == {"shell": {"login_remote": LOGIN}} and msg.endswith(" set")
    same, why = aa.apply_command(got, aa.editable_apps(None),
                                 "set shell login_remote https://evil.example/a/remoteEntry.json", "mesh.example")
    assert same == got and "must be on mesh.example" in why


def test_the_sign_in_address_reaches_both_lanes():
    dom = [{"name": "mesh.example", "app_attributes": {"shell": {"login_remote": LOGIN}}}]
    assert aa.lane_env(dom)[0] == {"HUG_ATTR_SHELL_LOGIN_REMOTE": LOGIN}
    assert aa.kind_shell(dom) == {"login_remote": LOGIN} and aa.kind_shell([]) == {"login_remote": ""}


@pytest.mark.parametrize("envelope", [False, True])
def test_the_command_line_changes_that_one_setting_and_nothing_else(tmp_path, capsys, envelope):
    import copy
    base = {"domains": [{"name": "a.example"}, {"name": "b.example", "color": "x"}], "vault_token": "kept",
            "unknown": [1]}
    data = {"schema": 1, "base": base, "entries": []} if envelope else base
    path = tmp_path / "m.json"
    path.write_text(json.dumps(data), encoding="utf-8")
    path.chmod(0o600)
    assert aa.cli_main([str(path), "b.example", "set", "shell", "login_remote", LOGIN]) == 0
    want = copy.deepcopy(data)
    (want["base"] if envelope else want)["domains"][1]["app_attributes"] = {"shell": {"login_remote": LOGIN}}
    assert json.loads(path.read_text(encoding="utf-8")) == want
    assert path.stat().st_mode & 0o777 == 0o600 and [p.name for p in tmp_path.iterdir()] == ["m.json"]
    capsys.readouterr()
    assert aa.cli_main([str(path), "b.example"]) == 0 and LOGIN in capsys.readouterr().out
    assert aa.cli_main([str(path), "b.example", "reset", "shell", "login_remote"]) == 0
    assert json.loads(path.read_text(encoding="utf-8")) == data


def test_the_command_line_refuses_without_touching_the_file(tmp_path, capsys):
    path = tmp_path / "m.json"
    path.write_text(json.dumps({"domains": [{"name": "a.example"}]}), encoding="utf-8")
    before = path.read_bytes()
    for args in (["a.example", "set", "shell", "login_remote", "https://evil.example/a/remoteEntry.json"],
                 ["a.example", "set", "tube", "x", "1"], ["a.example", "frob"], ["zzz.example", "list"]):
        assert aa.cli_main([str(path), *args]) == 2, args
        assert capsys.readouterr().err.strip()
    assert path.read_bytes() == before
    assert aa.cli_main([str(tmp_path / "none.json"), "a.example"]) == 2
