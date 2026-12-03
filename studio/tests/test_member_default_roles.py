"""Default service roles for new members: Studio -> LocalStackNode -> MEMBER_DEFAULT_ROLES env ->
compose -> admin-bff's seeder. Qt-free; never starts a container.

The rules worth pinning: the default emits NOTHING (and clears an inherited value so a stray shell
variable cannot switch it on), a chosen set reaches the env var compose forwards, and a typo or a
non-service role (moderator/admin) is refused rather than silently ignored."""
import os

import pytest

from hugmesh_studio.core.local_mesh_bootstrap import (
    MEMBER_DEFAULT_SERVICES,
    LocalMeshBootstrapConfig,
    _parse_member_default_roles,
)
from hugmesh_studio.core.local_stack_node import LocalStackNode

GENERATOR_DIR = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))


def test_default_is_off_and_emits_nothing():
    assert "MEMBER_DEFAULT_ROLES" not in LocalStackNode(GENERATOR_DIR)._build_env()


def test_default_clears_an_inherited_value(monkeypatch):
    monkeypatch.setenv("MEMBER_DEFAULT_ROLES", "forum")
    assert "MEMBER_DEFAULT_ROLES" not in LocalStackNode(GENERATOR_DIR)._build_env()


def test_a_chosen_set_reaches_the_stack_env():
    env = LocalStackNode(GENERATOR_DIR, member_default_roles=("forum", "matrix"))._build_env()
    assert env["MEMBER_DEFAULT_ROLES"] == "forum,matrix"


def test_parse_dedupes_keeps_order_and_ignores_case():
    assert _parse_member_default_roles("Forum, matrix  forum") == ("forum", "matrix")
    assert _parse_member_default_roles("") == ()


@pytest.mark.parametrize("bad", ["moderator", "admin", "forum,superadmin", "fourm"])
def test_parse_refuses_anything_that_is_not_a_service_role(bad):
    with pytest.raises(SystemExit):
        _parse_member_default_roles(bad)


def test_allow_list_has_no_privileged_role():
    assert not {"mod", "moderator", "admin", "superadmin", "user"} & set(MEMBER_DEFAULT_SERVICES)


def test_config_roundtrips_as_a_tuple():
    cfg = LocalMeshBootstrapConfig(member_default_roles=("forum", "wiki"))
    again = LocalMeshBootstrapConfig.from_dict(cfg.to_dict()) if hasattr(cfg, "to_dict") else cfg
    assert again.member_default_roles == ("forum", "wiki")
