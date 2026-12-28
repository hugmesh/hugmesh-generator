"""#1179: each running emulated node's Tor onions, read over its own ssh channel.

The reader is one read-only ssh round trip (core.emulated_onions); both screens show
what it found with the same words. Pinned here: primary first, then one per domain;
"not exported yet" when tor has not written one; "unreadable" never reads as "no
onion"; and a read from a device that has stopped (or restarted) is stale.
"""
import json
import os
import shutil
import subprocess
import types

import pytest

from hugmesh_studio.core import emulated_onions as eo
from hugmesh_studio.core import mesh_controls
from hugmesh_studio.core import mesh_emulation as me
from hugmesh_studio.core import platform_info
from hugmesh_studio.core import qemu_devices
from hugmesh_studio.core import qemu_tests
from hugmesh_studio.tui import journey, meshemu

A = "a" * 56 + ".onion"
B = "b" * 56 + ".onion"
C = "c" * 56 + ".onion"
STARTED = "2026-12-15T10:00:00Z"


def _dev(**kw):
    base = dict(label="x86/frontend", platform="x86", role="frontend",
                ssh_host_port=22399, ssh_user="tester", ssh_key="/w/keys/id_ed25519",
                state="running", started_at=STARTED)
    base.update(kw)
    return qemu_devices.Device(**base)


def _answer(*body):
    return "\n".join(body) + "\n"


# ── parse ─────────────────────────────────────────────────────────────────────────
def test_primary_first_then_one_per_domain_sorted():
    rep = eo.parse(_answer("::as-login", "::tor shop.hostname", C, "",
                           "::tor hostname", A, "", "::tor blog.hostname", B, "",
                           "::end"), label="x86/frontend", user="tester")
    assert rep.state == eo.STATE_OK
    assert [(o.slug, o.address) for o in rep.onions] == [("", A), ("blog", B),
                                                          ("shop", C)]
    assert rep.onions[0].primary and rep.onions[0].url == f"https://{A}/"
    assert eo.describe(rep) == [f"mesh (primary): https://{A}/",
                                f"blog: https://{B}/", f"shop: https://{C}/"]


def test_absent_directory_is_not_exported_yet():
    rep = eo.parse(_answer("::absent", "::end"), user="tester")
    assert rep.state == eo.STATE_NOT_EXPORTED
    assert "tor has not exported an onion yet" in eo.describe(rep)[0]


def test_an_empty_export_directory_is_not_exported_yet():
    rep = eo.parse(_answer("::as-login", "::end"), user="tester")
    assert rep.state == eo.STATE_NOT_EXPORTED


def test_an_unreadable_directory_never_reads_as_no_onion():
    rep = eo.parse(_answer("::unreadable", "::end"), user="tester")
    assert rep.state == eo.STATE_UNREADABLE
    text = eo.describe(rep)[0]
    assert "unreadable as tester" in text
    assert "does not mean there is no onion" in text
    assert "not exported" not in text


def test_a_root_only_file_is_named_not_dropped():
    rep = eo.parse(_answer("::as-login", "::tor hostname", A, "",
                           "::tor shop.hostname", "::unreadable-file", "", "::end"),
                   user="tester")
    assert rep.state == eo.STATE_OK and [o.slug for o in rep.onions] == [""]
    assert rep.unreadable_files == ["shop.hostname"]
    assert eo.describe(rep)[-1] == "unreadable as tester: shop.hostname"


def test_only_unreadable_files_is_unreadable_not_absent():
    rep = eo.parse(_answer("::as-login", "::tor hostname", "::unreadable-file", "",
                           "::end"), user="tester")
    assert rep.state == eo.STATE_UNREADABLE


def test_a_file_that_is_not_a_v3_onion_is_skipped_and_named():
    rep = eo.parse(_answer("::as-login", "::tor hostname", "example.com", "",
                           "::tor Bad_Slug.hostname", B, "", "::end"))
    assert rep.state == eo.STATE_NOT_EXPORTED
    assert rep.rejected_files == ["hostname"]     # a bad slug is not even considered
    assert "skipped hostname: not a v3 onion" in eo.describe(rep)[0]


def test_read_through_sudo_is_marked():
    rep = eo.parse(_answer("::as-root", "::tor hostname", A, "", "::end"))
    assert rep.state == eo.STATE_OK and rep.as_root


def test_an_answer_cut_short_is_an_error_not_an_empty_list():
    rep = eo.parse(_answer("::as-login", "::tor hostname", A))
    assert rep.state == eo.STATE_ERROR and not rep.onions
    assert "cut short" in eo.describe(rep)[0]


# ── the script itself, run by a real sh over fake export dirs ─────────────────────
@pytest.mark.skipif(shutil.which("sh") is None, reason="needs a POSIX sh")
@pytest.mark.parametrize("files,state,slugs", [
    (None, eo.STATE_NOT_EXPORTED, []),
    ({}, eo.STATE_NOT_EXPORTED, []),
    ({"hostname": A + "\n", "shop.hostname": C + "\n", "junk.txt": "x"},
     eo.STATE_OK, ["", "shop"]),
])
def test_the_guest_script_over_real_directories(tmp_path, monkeypatch, files, state,
                                                slugs):
    tor = tmp_path / "var" / "lib" / "hugmesh" / "tor"
    tor.parent.mkdir(parents=True)
    if files is not None:
        tor.mkdir()
        for name, body in files.items():
            (tor / name).write_text(body)
    script = eo._SCRIPT.replace(eo.ONION_DIR, str(tor))
    out = subprocess.run(["sh", "-c", script], capture_output=True, text=True,
                         check=True).stdout
    rep = eo.parse(out)
    assert rep.state == state and [o.slug for o in rep.onions] == slugs


# ── read ──────────────────────────────────────────────────────────────────────────
def test_read_is_one_ssh_round_trip_on_the_devices_own_channel():
    seen = []

    def run(argv, **kw):
        seen.append(argv)
        return types.SimpleNamespace(returncode=0, stderr="",
                                     stdout=_answer("::as-login", "::tor hostname",
                                                    A, "", "::end"))
    rep = eo.read(_dev(), run=run, clock=lambda: 5.0)
    assert len(seen) == 1
    argv = seen[0]
    assert argv[0] == "ssh" and "/w/keys/id_ed25519" in argv and "22399" in argv
    assert "tester@127.0.0.1" in argv
    assert rep.state == eo.STATE_OK and rep.read_at == 5.0
    assert rep.device_started_at == STARTED


@pytest.mark.parametrize("dev,why", [
    (_dev(state="stopped"), "is not running"),
    (_dev(ssh_host_port=0), "published no ssh port"),
    (_dev(ssh_key=""), "names no ssh key or user"),
])
def test_read_refuses_without_a_channel_and_runs_nothing(dev, why):
    def run(*a, **k):
        raise AssertionError("must not run")
    rep = eo.read(dev, run=run)
    assert rep.state == eo.STATE_ERROR and why in rep.error


def test_a_failed_ssh_is_an_error_that_says_why():
    def run(argv, **kw):
        return types.SimpleNamespace(returncode=255, stdout="",
                                     stderr="ssh: connect to host 127.0.0.1 port 22399: "
                                            "Connection refused\n")
    rep = eo.read(_dev(), run=run)
    assert rep.state == eo.STATE_ERROR
    assert "exit 255" in rep.error and "Connection refused" in rep.error


def test_a_timeout_never_raises():
    def run(argv, **kw):
        raise subprocess.TimeoutExpired(argv, 30)
    assert eo.read(_dev(), run=run).state == eo.STATE_ERROR


# ── stale ─────────────────────────────────────────────────────────────────────────
def test_a_read_goes_stale_when_the_device_stops_or_restarts():
    rep = eo.OnionReport(label="x86/frontend", state=eo.STATE_OK,
                         onions=[eo.Onion("", A)], device_started_at=STARTED)
    assert eo.stale_note(rep, _dev()) == ""
    assert "stopped since" in eo.stale_note(rep, _dev(state="stopped"))
    assert "earlier run" in eo.stale_note(rep, _dev(started_at="2026-12-15T11:00:00Z"))
    assert "gone" in eo.stale_note(rep, None)


# ── the TUI's detail view ─────────────────────────────────────────────────────────
SESSION = "20260810-101010-mesh"


@pytest.fixture(autouse=True)
def _isolated(tmp_path, monkeypatch):
    monkeypatch.setenv("HUGMESH_STUDIO_STATE_DIR", str(tmp_path / "state"))
    real = platform_info.native_windows_blocker
    monkeypatch.setattr(platform_info, "native_windows_blocker",
                        lambda *a, **k: real(*a, **{**k, "osname": "posix"}))


@pytest.fixture
def gen(tmp_path):
    gen = tmp_path / "gen"
    sess = gen / "out" / "sessions" / SESSION
    sess.mkdir(parents=True)
    for name in ("hugmesh-rpi5-arm64-pki-test-20260807T153808Z.img.xz",
                 "hugmesh-x86-amd64-be-test-20260807T172418Z.img",
                 "hugmesh-x86-amd64-fe-test-20260807T172419Z.img"):
        (sess / name).write_bytes(b"\0")
    return str(gen)


def _gateway_detail(gen, running=True):
    plan = me.plan_mesh(qemu_tests.discover_sessions(gen)[0], gen)
    gw = plan.gateway
    if running:
        dev_dir = os.path.join(plan.work_dir, "devices")
        os.makedirs(dev_dir)
        with open(os.path.join(dev_dir, "x86_fe.json"), "w", encoding="utf-8") as fh:
            json.dump({"label": gw.label, "platform": gw.platform, "role": gw.role,
                       "ssh_host_port": 22399, "ssh_user": "tester",
                       "ssh_key": "/w/keys/id_ed25519", "state": "running",
                       "started_at": STARTED}, fh)
    j = journey.Journey(gen)
    j.feed("")
    j.feed("5")
    j.feed("1")
    j.feed(str(gw.index + 1))
    return j, gw


def test_a_running_device_offers_the_onion_read_and_runs_nothing_until_o(gen,
                                                                        monkeypatch):
    calls = []
    monkeypatch.setattr(meshemu.emulated_onions, "read",
                        lambda dev: calls.append(dev) or eo.OnionReport(dev.label))
    j, _ = _gateway_detail(gen)
    text = "\n".join(j.lines())
    assert "tor onions:" in text and "press o to read this device's onions" in text
    assert "o = read tor onions" in text
    assert calls == []


def test_o_reads_and_shows_primary_first_with_the_tor_browser_command(gen,
                                                                     monkeypatch):
    rep = eo.OnionReport("x86/frontend", state=eo.STATE_OK,
                         onions=[eo.Onion("", A), eo.Onion("shop", C)],
                         user="tester", device_started_at=STARTED)
    monkeypatch.setattr(meshemu.emulated_onions, "read", lambda dev: rep)
    monkeypatch.setattr(mesh_controls.shutil, "which",
                        lambda c: "/usr/bin/torbrowser-launcher"
                        if c == "torbrowser-launcher" else None)
    j, gw = _gateway_detail(gen)
    j.feed("o")
    assert j.status == f"{gw.label}: mesh (primary): https://{A}/"
    lines = j.lines()
    i = lines.index("tor onions:")
    assert lines[i + 1:i + 3] == [f"  mesh (primary): https://{A}/",
                                  f"  shop: https://{C}/"]
    assert f"    /usr/bin/torbrowser-launcher https://{A}/" in lines


def test_without_tor_browser_the_detail_says_so(gen, monkeypatch):
    rep = eo.OnionReport("x86/frontend", state=eo.STATE_OK, onions=[eo.Onion("", A)],
                         device_started_at=STARTED)
    monkeypatch.setattr(meshemu.emulated_onions, "read", lambda dev: rep)
    monkeypatch.setattr(mesh_controls.shutil, "which", lambda c: None)
    j, _ = _gateway_detail(gen)
    j.feed("o")
    assert "No Tor Browser launcher was found" in "\n".join(j.lines())


def test_a_read_from_an_earlier_run_is_shown_stale(gen, monkeypatch):
    rep = eo.OnionReport("x86/frontend", state=eo.STATE_OK, onions=[eo.Onion("", A)],
                         device_started_at="2026-12-14T00:00:00Z")
    monkeypatch.setattr(meshemu.emulated_onions, "read", lambda dev: rep)
    j, _ = _gateway_detail(gen)
    j.feed("o")
    text = "\n".join(j.lines())
    assert "(stale: read from an earlier run" in text
    assert "torbrowser" not in text and "No Tor Browser" not in text


def test_o_on_a_stopped_device_reads_nothing(gen, monkeypatch):
    monkeypatch.setattr(meshemu.emulated_onions, "read",
                        lambda dev: (_ for _ in ()).throw(AssertionError("no read")))
    j, gw = _gateway_detail(gen, running=False)
    assert "tor onions:" not in "\n".join(j.lines())
    j.feed("o")
    assert "is not running" in j.status


def test_tor_new_on_the_detail_asks_then_rotates_and_shows_the_new_address(gen,
                                                                          monkeypatch):
    """#1642: ``tor new SLUG`` only asks; ``tor new SLUG yes`` runs the node command
    once and the detail shows the new address in place of the old one."""
    N = "n" * 56 + ".onion"
    rep = eo.OnionReport("x86/frontend", state=eo.STATE_OK,
                         onions=[eo.Onion("", A), eo.Onion("shop", C)],
                         user="tester", device_started_at=STARTED)
    monkeypatch.setattr(meshemu.emulated_onions, "read", lambda dev: rep)
    calls = []

    def rotate(dev, slug, run=None, timeout=0):
        calls.append(slug)
        return eo.RenewOutcome(True, "shop has a new Tor address.", old=C, new=N)
    monkeypatch.setattr(meshemu.emulated_onions, "rotate", rotate)
    j, gw = _gateway_detail(gen)
    assert "tor new SLUG = a new Tor address" in "\n".join(j.lines())
    j.feed("o")
    j.feed("tor new shop")
    assert calls == [] and "‘tor new shop yes’" in j.status
    j.feed("tor new shop yes")
    assert calls == ["shop"] and f"New: https://{N}/" in j.status
    lines = j.lines()
    assert f"  shop: https://{N}/" in lines and f"  shop: https://{C}/" not in lines
