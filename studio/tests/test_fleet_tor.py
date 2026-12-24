"""#579 item 3 — the Fleet channel can build Tor into node images.

``FleetConfig.with_tor`` rides the ``WITH_TOR=1`` env knob (never ``extra_flags``: a
pass-through ``--with-tor`` reaches builders that have no such flag), and
``scripts/build-all-roles.sh`` turns it into each builder's REAL channel. The script
half is pinned by RUNNING the real script against STUB builders in a scratch tree
(the stubs print their argv; nothing is built, nothing needs root) — the actual image
build is out of scope here and is a live check.
"""
from __future__ import annotations

import os
import re
import shutil
import stat
import subprocess

import pytest

from hugmesh_studio.core.fleet import FleetConfig, FleetDriver
from hugmesh_studio.core.platform_info import HostInfo

STUDIO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
GENERATOR_DIR = os.path.dirname(STUDIO_ROOT)

HOST = HostInfo(os="linux", is_gentoo=True, has_docker=True, has_bash=True,
                has_kvm=False, is_root=True, builder_image="hugmesh-builder")


# ── FleetConfig -> env ──────────────────────────────────────────────────────────────
def test_with_tor_is_an_env_knob_never_a_pass_through_flag():
    cfg = FleetConfig(with_tor=True)
    assert cfg.to_env()["WITH_TOR"] == "1"
    assert "--with-tor" not in cfg.to_cli_args()
    assert "WITH_TOR" not in FleetConfig().to_env()        # default: byte-identical


def test_optional_services_rides_the_env_normalised():
    assert FleetConfig(optional_services=" akkoma   tuwunel ").to_env()[
        "OPTIONAL_SERVICES"] == "akkoma tuwunel"
    assert "OPTIONAL_SERVICES" not in FleetConfig().to_env()
    # commas are separators, as both node builders read them — not a rejected token
    assert FleetConfig(optional_services="akkoma,tuwunel").to_env()[
        "OPTIONAL_SERVICES"] == "akkoma tuwunel"


def test_optional_services_tokens_are_allowlisted():
    from hugmesh_studio.core.config import IdentityValidationError
    with pytest.raises(IdentityValidationError):
        FleetConfig(optional_services="akkoma; rm -rf /").validate()


def test_driver_carries_with_tor_on_both_backends():
    drv = FleetDriver(GENERATOR_DIR, HOST)
    native = drv.command(FleetConfig(with_tor=True), backend="native")
    assert "WITH_TOR=1" in native and native.index("WITH_TOR=1") < native.index("bash")
    docker = drv.command(FleetConfig(with_tor=True), backend="docker")
    assert "WITH_TOR=1" in docker and docker[docker.index("WITH_TOR=1") - 1] == "-e"


def test_from_dict_round_trips_the_new_fields():
    cfg = FleetConfig(with_tor=True, optional_services="akkoma tor")
    assert FleetConfig.from_dict(cfg.to_dict()) == cfg


# ── build-all-roles.sh against stub builders ─────────────────────────────────────────
_BUILDERS = ("build-rpi5-stage4.sh", "build-x86-host-stage4.sh", "build-frite-stage4.sh",
             "build-jetson-stage4.sh", "build-orangepi5-stage4.sh",
             "build-orangepi-zero2-stage4.sh", "build-orangepi-zero2w-stage4.sh",
             "build-orangepi-zero3-stage4.sh", "build-orangepi3-lts-stage4.sh",
             "build-orangepi4-lts-stage4.sh")
_DEFAULT_RE = re.compile(r'^OPTIONAL_SERVICES="\$\{OPTIONAL_SERVICES:-(.*)\}"$', re.M)


def _real_default(builder: str) -> str:
    with open(os.path.join(GENERATOR_DIR, builder), encoding="utf-8") as fh:
        m = _DEFAULT_RE.search(fh.read())
    assert m, f"{builder} no longer declares its OPTIONAL_SERVICES default"
    return m.group(1)


def _real_rpi5_default() -> str:
    return _real_default("build-rpi5-stage4.sh")


# The builders the fold READS a default from (#579: Jetson too; the Orange Pi node
# builders read theirs from the rpi5 builder, so their stubs carry none).
_DEFAULT_CARRIERS = ("build-rpi5-stage4.sh", "build-jetson-stage4.sh")


@pytest.fixture
def tree(tmp_path):
    """A scratch repo: the REAL script + roles lib, stub builders that print argv."""
    root = tmp_path / "repo"
    (root / "scripts").mkdir(parents=True)
    for name in ("build-all-roles.sh", "_roles-lib.sh"):
        shutil.copy2(os.path.join(GENERATOR_DIR, "scripts", name), root / "scripts" / name)
    for b in _BUILDERS:
        stub = root / b
        # the rpi5 and Jetson stubs carry the REAL default line: the script must READ it there
        default = (f'OPTIONAL_SERVICES="${{OPTIONAL_SERVICES:-{_real_default(b)}}}"\n'
                   if b in _DEFAULT_CARRIERS else "")
        stub.write_text("#!/usr/bin/env bash\n" + default
                        + f'printf "__ARGV__ %s\\n" "{b}"\n'
                        + 'for a in "$@"; do printf "  [%s]\\n" "$a"; done\n'
                        + 'printf "__END__\\n"\n')
        stub.chmod(stub.stat().st_mode | stat.S_IXUSR)
    return root


def _run(tree, env_extra, *args, cwd=None):
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(("X86_", "RPI_", "FRITE", "JETSON", "ORANGEPI", "SKIP_",
                                "PENTEST", "WITH_TOR", "OPTIONAL_SERVICES"))}
    env.update({"SKIP_KEYS": "1", **env_extra})
    return subprocess.run(
        ["bash", str(tree / "scripts" / "build-all-roles.sh"), "-w", str(tree / "out"),
         *args], env=env, cwd=str(cwd or tree), capture_output=True, text=True,
        timeout=60)


def _invocations(out: str) -> list[tuple[str, list[str]]]:
    calls, cur, name = [], None, ""
    for line in out.splitlines():
        if line.startswith("__ARGV__ "):
            name, cur = line.split(" ", 1)[1], []
        elif line == "__END__" and cur is not None:
            calls.append((name, cur))
            cur = None
        elif cur is not None and line.startswith("  [") and line.endswith("]"):
            cur.append(line[3:-1])
    return calls


def _by_role(calls, builder):
    out = {}
    for name, argv in calls:
        if name == builder:
            out[argv[argv.index("--role") + 1] if "--role" in argv else name] = argv
    return out


def _mixed_env(**extra):
    return {"X86_ROLES": "backend standalone-thin", "RPI_ROLES": "backend desktop",
            "FRITE": "1", "JETSON": "1", **extra}


def test_with_tor_emits_each_builders_real_channel_on_node_roles_only(tree):
    r = _run(tree, _mixed_env(WITH_TOR="1"))
    assert r.returncode == 0, r.stdout + r.stderr
    calls = _invocations(r.stdout)
    x86 = _by_role(calls, "build-x86-host-stage4.sh")
    rpi = _by_role(calls, "build-rpi5-stage4.sh")
    assert "--with-tor" in x86["backend"]
    assert "--with-tor" not in x86["standalone-thin"]          # client: never
    want = f"{_real_rpi5_default()} tor"
    assert rpi["backend"][rpi["backend"].index("--optional-services") + 1] == want
    assert "--optional-services" not in rpi["desktop"]          # client: never
    assert "--with-tor" not in rpi["backend"]                   # rpi5 has no such flag
    for name, argv in calls:                                    # frite: nothing
        if name == "build-frite-stage4.sh":
            assert "--with-tor" not in argv and "--optional-services" not in argv, name
    jet = _by_role(calls, "build-jetson-stage4.sh")             # #579: the Jetson node too
    assert jet["edge-ai"][jet["edge-ai"].index("--optional-services") + 1] == (
        f"{_real_default('build-jetson-stage4.sh')} tor")
    assert "--with-tor" not in jet["edge-ai"]
    assert "Tor onion:   ON" in r.stdout


def test_with_tor_reaches_the_orange_pi_and_jetson_node_roles_only(tree):
    # #579: the Orange Pi 5 / 4 LTS and Jetson node builders bake net-vpn/tor now.
    r = _run(tree, {"SKIP_RPI": "1", "X86_ROLES": "pki", "ORANGEPI5": "1",
                    "ORANGEPI5_ROLES": "backend desktop", "ORANGEPI4LTS": "1",
                    "ORANGEPI4LTS_ROLES": "frontend desktop", "JETSON": "1",
                    "JETSON_ROLES": "edge-ai desktop", "WITH_TOR": "1"})
    assert r.returncode == 0, r.stdout + r.stderr
    calls = _invocations(r.stdout)
    want_pi = f"{_real_rpi5_default()} tor"
    opi5 = _by_role(calls, "build-orangepi5-stage4.sh")
    assert opi5["backend"][opi5["backend"].index("--optional-services") + 1] == want_pi
    opi4 = _by_role(calls, "build-orangepi4-lts-stage4.sh")
    assert opi4["frontend"][opi4["frontend"].index("--optional-services") + 1] == want_pi
    jet = _by_role(calls, "build-jetson-stage4.sh")
    assert jet["edge-ai"][jet["edge-ai"].index("--optional-services") + 1] == (
        f"{_real_default('build-jetson-stage4.sh')} tor")
    for name, argv in calls:                                    # desktops: never
        if "--role" not in argv or argv[argv.index("--role") + 1] == "desktop":
            assert "--optional-services" not in argv and "--with-tor" not in argv, (name, argv)


def test_jetson_only_tor_run_refuses_a_pass_through_service_list(tree):
    r = _run(tree, {"SKIP_RPI": "1", "SKIP_X86": "1", "JETSON": "1", "WITH_TOR": "1"},
             "--optional-services", "akkoma")
    assert r.returncode == 2, r.stdout + r.stderr
    assert "__ARGV__" not in r.stdout


def test_without_with_tor_no_builder_hears_about_tor(tree):
    r = _run(tree, _mixed_env())
    assert r.returncode == 0, r.stdout + r.stderr
    for name, argv in _invocations(r.stdout):
        assert "--with-tor" not in argv and "--optional-services" not in argv, name
    assert "Tor onion:   (off" in r.stdout


def test_with_tor_folds_into_an_operator_optional_services(tree):
    r = _run(tree, {"WITH_TOR": "1", "RPI_ROLES": "backend", "SKIP_X86": "1",
                    "OPTIONAL_SERVICES": "akkoma,owncast"})
    assert r.returncode == 0, r.stdout + r.stderr
    rpi = _by_role(_invocations(r.stdout), "build-rpi5-stage4.sh")["backend"]
    assert rpi[rpi.index("--optional-services") + 1] == "akkoma owncast tor"
    r = _run(tree, {"WITH_TOR": "1", "RPI_ROLES": "backend", "SKIP_X86": "1",
                    "OPTIONAL_SERVICES": "akkoma tor"})
    rpi = _by_role(_invocations(r.stdout), "build-rpi5-stage4.sh")["backend"]
    assert rpi[rpi.index("--optional-services") + 1] == "akkoma tor"   # no duplicate


@pytest.mark.parametrize("env_extra,args,why", [
    ({"OPTIONAL_SERVICES": "all"}, (), "containing 'all'"),
    ({}, ("--optional-services", "akkoma"), "pass-through --optional-services"),
    ({}, ("--all-services",), "pass-through --all-services"),
])
def test_with_tor_refuses_what_it_cannot_honour_exactly(tree, env_extra, args, why):
    r = _run(tree, {"WITH_TOR": "1", "RPI_ROLES": "backend", **env_extra}, *args)
    assert r.returncode == 2, r.stdout + r.stderr
    assert why in r.stderr
    assert "__ARGV__" not in r.stdout                           # refused BEFORE any build


def test_with_tor_refuses_to_override_a_brand_profiles_service_list(tree):
    conf = tree / "brands-acme.conf"
    conf.write_text('BRAND="acme"\nOPTIONAL_SERVICES="akkoma"\n')
    r = _run(tree, {"WITH_TOR": "1", "RPI_ROLES": "backend"}, "--config", str(conf))
    assert r.returncode == 2 and "sets OPTIONAL_SERVICES" in r.stderr
    # ...unless the operator states the list; then tor is added to it
    r = _run(tree, {"WITH_TOR": "1", "RPI_ROLES": "backend", "SKIP_X86": "1",
                    "OPTIONAL_SERVICES": "akkoma"}, "--config", str(conf))
    assert r.returncode == 0, r.stdout + r.stderr
    rpi = _by_role(_invocations(r.stdout), "build-rpi5-stage4.sh")["backend"]
    assert rpi[rpi.index("--optional-services") + 1] == "akkoma tor"


def test_rpi5_refusals_do_not_block_an_x86_only_tor_run(tree):
    conf = tree / "brands-acme.conf"
    conf.write_text('OPTIONAL_SERVICES="akkoma"\n')
    r = _run(tree, {"WITH_TOR": "1", "SKIP_RPI": "1", "X86_ROLES": "backend"},
             "--config", str(conf))
    assert r.returncode == 0, r.stdout + r.stderr
    x86 = _by_role(_invocations(r.stdout), "build-x86-host-stage4.sh")["backend"]
    assert "--with-tor" in x86


def test_with_tor_refuses_a_brand_conf_auto_detected_in_the_working_directory(tree, tmp_path):
    # The builders auto-load ./brand.conf when no --config is given; the fold's argv
    # would override that profile's OPTIONAL_SERVICES just the same, so the refusal
    # must see the auto-detected file too, not only an explicit -C/--config.
    cwd = tmp_path / "operator-cwd"
    cwd.mkdir()
    (cwd / "brand.conf").write_text('BRAND="acme"\nexport OPTIONAL_SERVICES="akkoma"\n')
    r = _run(tree, {"WITH_TOR": "1", "RPI_ROLES": "backend"}, cwd=cwd)
    assert r.returncode == 2, r.stdout + r.stderr
    assert "sets OPTIONAL_SERVICES" in r.stderr and str(cwd / "brand.conf") in r.stderr
    assert "__ARGV__" not in r.stdout                           # refused BEFORE any build
    # a brand.conf that does not set the list is no reason to refuse
    (cwd / "brand.conf").write_text('BRAND="acme"\n')
    r = _run(tree, {"WITH_TOR": "1", "RPI_ROLES": "backend", "SKIP_X86": "1"}, cwd=cwd)
    assert r.returncode == 0, r.stdout + r.stderr


def test_with_tor_refuses_when_the_rpi5_default_cannot_be_read(tree):
    # No default line to read -> refusing is the only honest answer: a bare
    # `--optional-services tor` would silently drop akkoma/tuwunel/phpbb from the node.
    stub = tree / "build-rpi5-stage4.sh"
    stub.write_text("\n".join(l for l in stub.read_text().splitlines()
                              if not l.startswith("OPTIONAL_SERVICES=")) + "\n")
    r = _run(tree, {"WITH_TOR": "1", "RPI_ROLES": "backend"})
    assert r.returncode == 2, r.stdout + r.stderr
    assert "could not read the rpi5 builder's default OPTIONAL_SERVICES" in r.stderr
    assert "__ARGV__" not in r.stdout
    # an operator-stated list needs no default, so it still builds
    r = _run(tree, {"WITH_TOR": "1", "RPI_ROLES": "backend", "SKIP_X86": "1",
                    "OPTIONAL_SERVICES": "akkoma"})
    assert r.returncode == 0, r.stdout + r.stderr
    rpi = _by_role(_invocations(r.stdout), "build-rpi5-stage4.sh")["backend"]
    assert rpi[rpi.index("--optional-services") + 1] == "akkoma tor"


# ── mesh control over Tor in a fleet (review of #1096) ─────────────────────────────
from hugmesh_studio.core import mesh_control  # noqa: E402


def _tor_fleet(tmp_path, **kw):
    return FleetConfig(mesh_control_transport="lan+onion", mesh_control_onion_mint=True,
                       pki_lan_ip="192.168.1.10", pki_lan_ip_fixed=True,
                       output_dir=str(tmp_path), **kw)


@pytest.mark.parametrize("board", ["frite", "jetson_only", "orangepi5", "orangepizero3",
                                   "orangepi4lts_only"])
def test_fleet_preflight_refuses_tor_next_to_a_board_that_cannot_bake_it(tmp_path, monkeypatch, board):
    monkeypatch.setattr(mesh_control, "_which", lambda n: "/usr/bin/tor" if n == "tor" else None)
    problems = FleetDriver(GENERATOR_DIR, HOST).preflight(_tor_fleet(tmp_path, **{board: True}),
                                                          backend="native")
    assert any("only the x86 and Raspberry Pi 5 builders can bake Tor" in p for p in problems), problems
    lan = FleetConfig(pki_lan_ip="192.168.1.10", pki_lan_ip_fixed=True,
                      output_dir=str(tmp_path), **{board: True})
    assert not any("bake Tor" in p for p in FleetDriver(GENERATOR_DIR, HOST).preflight(lan, backend="native"))


def test_fleet_preflight_refuses_a_mint_this_computer_cannot_do(tmp_path, monkeypatch):
    monkeypatch.setattr(mesh_control, "_which", lambda n: None)
    monkeypatch.delenv("MESH_CONTROL_TOR_IMAGE", raising=False)
    problems = FleetDriver(GENERATOR_DIR, HOST).preflight(_tor_fleet(tmp_path), backend="docker")
    assert any("needs tor on this computer" in p for p in problems), problems
    monkeypatch.setattr(mesh_control, "_which", lambda n: "/usr/bin/tor" if n == "tor" else None)
    problems = FleetDriver(GENERATOR_DIR, HOST).preflight(_tor_fleet(tmp_path), backend="docker")
    assert not any("tor" in p.lower() and "onion" in p.lower() for p in problems), problems


def test_fleet_docker_run_mints_on_this_computer_before_the_container(tmp_path, monkeypatch):
    """The builder image has no tor: build-all-roles.sh in the container would refuse.
    The docker leg mints on the host first, into <out>/mesh-control-onion."""
    import hugmesh_studio.core.build_driver as bd
    calls = []

    def fake_run(argv, **kw):
        calls.append(list(argv))
        return subprocess.CompletedProcess(argv, 0, "==> Minting\n", "")

    monkeypatch.setattr(subprocess, "run", fake_run)
    monkeypatch.setattr(bd.BuildDriver, "run", lambda self, cfg, backend=None, on_line=None:
                        calls.append(["container"]) or 0)
    drv = FleetDriver(GENERATOR_DIR, HOST)
    assert drv.run(_tor_fleet(tmp_path), backend="docker", on_line=lambda line: None) == 0
    assert calls[0] == mesh_control.host_mint_command(GENERATOR_DIR, str(tmp_path))
    assert calls[0][-1] == os.path.join(str(tmp_path), "mesh-control-onion")
    assert calls[1] == ["container"]
    # lan, native, or an already minted dir: no host mint
    for cfg, backend in ((FleetConfig(output_dir=str(tmp_path)), "docker"),
                         (_tor_fleet(tmp_path), "native")):
        calls.clear()
        drv.run(cfg, backend=backend)
        assert calls == [["container"]], (cfg.mesh_control_transport, backend)
    (tmp_path / "mesh-control-onion").mkdir()
    (tmp_path / "mesh-control-onion" / "hostname").write_text("x.onion\n")
    calls.clear()
    drv.run(_tor_fleet(tmp_path), backend="docker")
    assert calls == [["container"]]


def test_fleet_docker_run_stops_when_the_host_mint_fails(tmp_path, monkeypatch):
    import hugmesh_studio.core.build_driver as bd
    ran = []
    monkeypatch.setattr(subprocess, "run", lambda argv, **kw:
                        subprocess.CompletedProcess(argv, 1, "ERROR: no tor\n", ""))
    monkeypatch.setattr(bd.BuildDriver, "run", lambda *a, **k: ran.append(1) or 0)
    lines = []
    assert FleetDriver(GENERATOR_DIR, HOST).run(_tor_fleet(tmp_path), backend="docker",
                                                on_line=lines.append) == 1
    assert not ran and any("nothing was built" in line for line in lines), lines


def test_the_host_mint_script_exists_where_the_driver_calls_it():
    argv = mesh_control.host_mint_command(GENERATOR_DIR, "/o")
    assert os.path.isfile(argv[1]), argv
