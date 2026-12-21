"""#588 — a Mesh desktop client build bakes its listed CA certificates (--trust-ca).

The emission rule itself is pinned in test_client_ca_inheritance.py (cloud x86/rpi5
emit, mesh and other boards do not). This file pins the two places a LIST of host
paths needs care that the scalar path fields get from DOCKER_ASSET_FIELDS:

* preflight names a listed certificate that does not exist, before dispatch (the
  builder would refuse it at second 0 anyway — this says which file, in the Studio);
* the docker backend mounts each emitted certificate read-only and rewrites both the
  flag and the domain_ca entries that name it, so validate_identity still accepts the
  rewritten config (a domain naming a path the list lacks is refused there).
"""
from __future__ import annotations

import os

from hugmesh_studio.core.build_driver import BuildDriver, _emitted_trust_ca
from hugmesh_studio.core.config import Domain, ImageConfig
from hugmesh_studio.core.platform_info import HostInfo

STUDIO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
GENERATOR_DIR = os.path.dirname(STUDIO_ROOT)


def _driver() -> BuildDriver:
    host = HostInfo(os="linux", is_gentoo=True, has_docker=True, has_bash=True,
                    has_kvm=False, is_root=True, builder_image="hugmesh-builder")
    return BuildDriver(GENERATOR_DIR, host)


def _cloud(certs, **kw) -> ImageConfig:
    return ImageConfig(mode="cloud", role="laptop", platform="x86", env="test",
                       cluster_domain="mesh.example",
                       domains=[Domain(name="mesh.example")],
                       base_ca_certs=list(certs), **kw)


def test_only_a_cloud_x86_or_rpi5_build_carries_the_flag(tmp_path):
    a, b = str(tmp_path / "a.pem"), str(tmp_path / "b.crt")
    assert _emitted_trust_ca(_cloud([a, b])) == [a, b]
    mesh = ImageConfig(mode="mesh", role="omnibus", platform="x86", tailscale=True,
                       base_ca_certs=[a])
    assert _emitted_trust_ca(mesh) == []


def test_preflight_names_a_missing_certificate(tmp_path):
    here = tmp_path / "here.pem"
    here.write_text("x")
    gone = tmp_path / "gone.pem"
    problems = _driver().preflight(_cloud([str(here), str(gone)]), backend="docker")
    hits = [p for p in problems if "base CA certificate" in p]
    assert len(hits) == 1 and str(gone) in hits[0], problems


def test_preflight_ignores_a_mesh_list_that_reaches_no_image(tmp_path):
    cfg = ImageConfig(mode="mesh", role="omnibus", platform="x86", tailscale=True,
                      base_ca_certs=[str(tmp_path / "gone.pem")])
    assert not [p for p in _driver().preflight(cfg, backend="docker")
                if "base CA certificate" in p]


def test_docker_mounts_each_certificate_and_rewrites_the_flag_and_domain_ca(tmp_path):
    a = tmp_path / "root ca.pem"
    a.write_text("x")
    b = tmp_path / "second.crt"
    b.write_text("y")
    cfg = _cloud([str(a), str(b)], domain_ca={"mesh.example": str(b)})
    mounts, dcfg = _driver()._remap_assets_for_docker(cfg)
    assert dcfg.base_ca_certs == ["/assets/trust-ca-0/root ca.pem",
                                  "/assets/trust-ca-1/second.crt"]
    assert dcfg.domain_ca == {"mesh.example": "/assets/trust-ca-1/second.crt"}
    joined = " ".join(mounts)
    assert "/assets/trust-ca-0/root ca.pem" in joined and "/assets/trust-ca-1/second.crt" in joined
    # the rewritten config still validates and carries the in-container paths
    argv = dcfg.to_cli_args()
    assert [argv[k + 1] for k in range(len(argv) - 1) if argv[k] == "--trust-ca"] == \
        dcfg.base_ca_certs
    # the original config is untouched
    assert cfg.base_ca_certs == [str(a), str(b)]


def test_docker_command_carries_no_host_certificate_path(tmp_path):
    a = tmp_path / "root.pem"
    a.write_text("x")
    cmd = _driver().command(_cloud([str(a)]), backend="docker")
    assert cmd[-2] == "-c"
    assert str(a) not in cmd[-1] and "--trust-ca /assets/trust-ca-0/root.pem" in cmd[-1]
    assert any(x.startswith(f"{a}:/assets/trust-ca-0/") and x.endswith(":ro") for x in cmd)
