"""Three machines built in the Studio become one cluster, with nothing done by hand.

The image builds are faked; everything after them is real: WorklistDriver runs
scripts/gen-provision-keys.sh, gen-cluster-secrets.sh and link-mesh-keys.sh from this
checkout. Until 2026-12-31 the Studio made each KEYS folder on its own and stopped, so
the workers had no join token, the pki stick no sign-in secrets, and the names on the
sticks were <brand>.net whatever the site was called.
"""
import json
import os
import shutil
import sys

import pytest

from hugmesh_studio.core import image_tester, mesh_link, unpublished
from hugmesh_studio.core import worklist_driver as wd
from hugmesh_studio.core.config import ImageConfig
from hugmesh_studio.core.platform_info import HostInfo
from hugmesh_studio.core.worklist import WorklistConfig, WorklistEntry
from hugmesh_studio.core.worklist_driver import WorklistDriver

GEN = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
HOST = HostInfo(os="linux", is_gentoo=True, has_docker=False, has_bash=True, has_kvm=False,
                is_root=True, builder_image="hugmesh-builder")
PUB = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAcQWnpgUUcRXjIpv0CYOoUBqMWxVI7Q4Jm8o0qV4b0t tester\n"


@pytest.fixture(autouse=True)
def _fake_builds(monkeypatch):
    class FakeBuildDriver:
        def __init__(self, *a, **k):
            pass

        def run(self, cfg, backend, on_line=None):
            return 0

    monkeypatch.setattr(wd, "BuildDriver", FakeBuildDriver)
    monkeypatch.setattr(wd, "dispatch_space_refusal", lambda *a, **k: "")


def driver(tmp_path, rows, **base):
    out = tmp_path / "out"
    out.mkdir(exist_ok=True)
    cfg = ImageConfig(mode="mesh", role="omnibus", platform="rpi5", brand="acme", brand_title="Acme",
                      org="AcmeOrg", cluster_domain="example.org", output_dir=str(out), **base)
    return WorklistDriver(GEN, WorklistConfig(base=cfg, entries=[
        WorklistEntry(role=r, platform=p) for r, p in rows]), host=HOST, backend="native")


@pytest.mark.skipif(sys.platform == "win32" or not all(
    shutil.which(t) for t in ("bash", "jq", "openssl", "ssh-keygen", "keytool")),
    reason="needs bash, jq, openssl, ssh-keygen and keytool")
def test_three_pis_and_a_machine_outside_the_cluster(tmp_path):
    pub = tmp_path / "t.pub"
    pub.write_text(PUB)
    drv = driver(tmp_path, [("pki", "rpi5"), ("backend", "rpi5"), ("frontend", "rpi5"),
                            ("generic", "x86")], test_admin=f"tester:{pub}")
    lines = []
    code = drv.run_all(on_line=lambda i, ln: lines.append(ln))
    assert code == 0, "\n".join(lines[-15:])
    pj = {}
    for r in drv.results:
        with open(os.path.join(r.keys_path, "provision.json"), encoding="utf-8") as f:
            pj[r.entry.role] = json.load(f)
    # one cluster, at addresses the router has no say in
    addresses = [n["ip"] for n in pj["pki"]["nodes"]]
    assert addresses == ["10.213.77.10", "10.213.77.11", "10.213.77.12"]
    joins = [pj[r]["kubernetes"]["join"] for r in ("backend", "frontend")]
    assert joins[0] == joins[1] and joins[0]["api_server"] == "10.213.77.10:6443"
    assert all(pj[r]["kubernetes"]["bootstrap"] for r in ("pki", "backend", "frontend"))
    # the machine outside the cluster has a stick too, and is never told to join
    assert not pj["generic"]["kubernetes"]["bootstrap"]
    # the site's name, not <brand>.net
    assert pj["pki"]["vault"]["address"] == "https://vault.example.org"
    # sign-in: the site's secrets, on the pki stick only
    has = [r.entry.role for r in drv.results
           if os.path.isfile(os.path.join(r.keys_path, "vault", "secrets.json"))]
    assert has == ["pki"]
    # the test administrator is on every stick, by key only
    for r in drv.results:
        with open(os.path.join(r.keys_path, "users.json"), encoding="utf-8") as f:
            mine = [u for u in json.load(f)["users"] if u["name"] == "tester"]
        assert mine and mine[0]["test_only"] and mine[0]["password_hash"] == "*"
    assert "hugmesh-vault-init" in drv.link_note and any(drv.link_note in ln for ln in lines)
    # no secret in the build log
    with open(os.path.join(drv.results[0].keys_path, "vault", "secrets.json"), encoding="utf-8") as f:
        secrets = json.load(f)
    log = "\n".join(lines)
    token = joins[0]["token"]
    values = [v for ns in secrets.values() for s in ns.values() if isinstance(s, dict)
              for v in s.values() if isinstance(v, str) and len(v) > 20 and "REPLACE_" not in v
              and "example.org" not in v and "://" not in v]
    assert len(values) > 10 and token not in log
    assert not [v for v in values if v in log]


def _tree(tmp_path, name):
    d = tmp_path / name
    d.mkdir()
    (d / "provision.json").write_text("{}")
    return str(d)


def test_which_folders_are_linked(tmp_path):
    pki, be, gpu, desk = (_tree(tmp_path, n) for n in ("p", "b", "g", "d"))
    made = [("pki", "pki", pki), ("backend", "backend", be), ("gpu-host", "backend", gpu),
            ("frite", "host", desk), ("desktop", "host", desk)]
    assert mesh_link.plan(made) == (pki, [be, gpu], "")
    assert mesh_link.plan(made[:1]) == ("", [], "")                  # one machine: nothing to link
    assert "found 0" in mesh_link.plan(made[1:])[2]
    assert "found 2" in mesh_link.plan(made + [("omnibus", "pki", desk)])[2]


def test_a_failed_link_fails_the_run_and_says_so(tmp_path, monkeypatch):
    drv = driver(tmp_path, [("pki", "rpi5"), ("backend", "rpi5")])
    for r, name in zip(drv.results, ("p", "b")):
        r.status, r.keys_ok, r.keys_path = wd.OK, True, _tree(tmp_path, name)
    assert drv.summary_exit_code() == 0
    lines = []
    drv._link_keys(lambda i, ln: lines.append(ln))                   # empty trees: refused
    assert drv.link_failed and drv.summary_exit_code() == 1
    assert "do not write" in drv.link_note and "!! " + drv.link_note in lines


def test_services_that_cannot_start_yet_are_named(tmp_path):
    def names(**kw):
        return set(unpublished.selected(ImageConfig(mode="mesh", **kw), GEN))
    assert names() == {"phpbb"}                                      # on by default
    assert names(optional_services=["akkoma", "games"]) == {"games"}
    assert names(exclude_services=["phpbb"]) == set()
    assert names(optional_services=["none"]) == set()
    assert {"phpbb", "games", "tube"} <= names(optional_services=["all"])
    assert "phpbb" in unpublished.note(ImageConfig(mode="mesh"), GEN)
    assert unpublished.note(ImageConfig(mode="mesh"), str(tmp_path)) == ""   # an older tree
    with open(os.path.join(GEN, "specs", "cluster", "optional-services.yaml"), encoding="utf-8") as f:
        known = {ln.split("slug:")[1].strip() for ln in f if ln.strip().startswith("- slug:")}
    assert set(unpublished.slugs(GEN)) <= known


def test_missing_tools_are_named_before_anything_is_built(tmp_path, monkeypatch):
    drv = driver(tmp_path, [("pki", "rpi5"), ("backend", "rpi5")])
    monkeypatch.setattr(wd.shutil, "which", lambda t: None if t in ("jq", "keytool") else "/bin/" + t)
    assert drv._missing_key_tools(osname="posix") == ["keytool", "jq"]
    assert drv._missing_key_tools(osname="nt") == []                 # the container has them
    workers = driver(tmp_path, [("backend", "rpi5")])
    assert workers._missing_key_tools(osname="posix") == []      # nothing is linked here
    alone = driver(tmp_path, [("pki", "rpi5")])
    assert alone._missing_key_tools(osname="posix") == ["keytool"]


def test_windows_runs_it_in_the_builder_image():
    cmd = mesh_link.command(r"C:\gen", r"C:\out\keys-pki.rpi5", [r"C:\out\keys-backend.rpi5"],
                            container_image="img")
    assert cmd[:4] == ["docker", "run", "--rm", "--init"]
    assert r"C:\out:/keys" in cmd and r"C:\gen:/src" in cmd
    assert cmd[-6:] == ["./scripts/link-mesh-keys.sh", "--unique-names", "--pki", "/keys/keys-pki.rpi5",
                        "--worker", "/keys/keys-backend.rpi5"]


def test_test_admin_rules(tmp_path):
    pub = tmp_path / "t.pub"
    pub.write_text(PUB)
    ok = ImageConfig(mode="mesh", test_admin=f"tester:{pub}")
    assert image_tester.problem(ok) == "" and image_tester.genkeys_args(ok) == ["--test-admin", f"tester:{pub}"]
    assert image_tester.problem(ImageConfig(mode="mesh")) == ""
    ok.env = "prod"
    assert "only a test build" in image_tester.problem(ok)
    key = tmp_path / "private"
    key.write_text("-----BEGIN OPENSSH PRIVATE KEY-----\nx\n")
    for bad in (f"root:{pub}", f"Big Name:{pub}", f"t:{key}", "t:/no/such/file", "t"):
        assert image_tester.problem(ImageConfig(mode="mesh", test_admin=bad)), bad
