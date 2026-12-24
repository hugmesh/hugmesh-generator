"""Each domain's sign-in methods reach user-bff as APP_BFF_OAUTH_DOMAIN_METHODS (hugmesh-generator#1107).

user-bff ships its Google/Discord sign-in dark and reads, per domain, the ways it offers to sign
in. Until now nothing handed it the Studio's ``Domain.signin_methods``, so picking Google on a
domain's Identity tab changed nothing on the web login. Secrets stay out: a provider lists only
when its client id AND secret are in the start environment, which this does not set.
"""
from __future__ import annotations

from hugmesh_studio.core.domain_services import oauth_domain_methods_env
from hugmesh_studio.core.local_mesh_bootstrap import (LocalMeshBootstrap,
                                                      LocalMeshBootstrapConfig)


def _env(tmp_path, rows, monkeypatch=None):
    boot = LocalMeshBootstrap(str(tmp_path), LocalMeshBootstrapConfig(
        cluster_domain="mesh.example", domains=rows))
    return boot._stack_node()._build_env(write_overlays=False)


def test_the_value_is_one_entry_per_domain_and_empty_without_a_provider():
    assert oauth_domain_methods_env([("a.example", ["password", "google"]),
                                     ("b.example", ["password"])]) \
        == "a.example=password,google;b.example=password"
    assert oauth_domain_methods_env([("a.example", ["password"])]) == ""
    assert oauth_domain_methods_env([]) == ""
    assert oauth_domain_methods_env([("", ["google"]), ("x.example", [])]) == ""


def test_a_domain_that_offers_google_lights_up_user_bff_without_any_secret(tmp_path):
    env = _env(tmp_path, [{"name": "mesh.example"},
                          {"name": "shop.example", "signin_methods": ["password", "google", "discord"]}])
    assert env["APP_BFF_OAUTH_ENABLED"] == "true"
    assert env["APP_BFF_OAUTH_DOMAIN_METHODS"] == \
        "mesh.example=password;shop.example=password,google,discord"
    assert not any(k.startswith("APP_BFF_OAUTH_") and k.endswith("SECRET") for k in env)


def test_a_password_only_mesh_keeps_its_env_and_drops_an_inherited_switch(tmp_path, monkeypatch):
    monkeypatch.setenv("APP_BFF_OAUTH_ENABLED", "true")
    monkeypatch.setenv("APP_BFF_OAUTH_DOMAIN_METHODS", "x.example=google")
    env = _env(tmp_path, [{"name": "mesh.example"}, {"name": "shop.example"}])
    assert "APP_BFF_OAUTH_ENABLED" not in env
    assert "APP_BFF_OAUTH_DOMAIN_METHODS" not in env
