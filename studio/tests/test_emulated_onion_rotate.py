"""#1642: a new random Tor address for ONE domain of a running emulated node.

``core.emulated_onions.rotate`` runs the node's own ``hugmesh-tor-rotate --yes <slug>``
over the device's ssh channel; the screens ask twice before it is called. Pinned here:
the exact ssh argv (``sudo -n``, ``--yes``, the slug as one word, the device's own
key and port); the mesh's own (primary) onion and a name that is not a key directory
are refused before anything runs; each exit status of the node command becomes a
sentence; and the CONTRACT with the real node command: specs/usr/sbin/hugmesh-tor-rotate
is executed in a sandbox root, and its answer is what the Studio reads.

The text Studio's ``tor new SLUG`` asks first and runs only on ``tor new SLUG yes``.
"""
import os
import shlex
import subprocess
import types

import pytest

from hugmesh_studio.core import emulated_onions as eo
from hugmesh_studio.core import onion_renew
from hugmesh_studio.core import qemu_devices
from hugmesh_studio.tui import meshemu

GENERATOR_DIR = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
NODE_CMD = os.path.join(GENERATOR_DIR, "specs", "usr", "sbin", "hugmesh-tor-rotate")

A = "a" * 56 + ".onion"
C = "c" * 56 + ".onion"
N = "n" * 56 + ".onion"
STARTED = "2026-12-15T10:00:00Z"


def _dev(**kw):
    base = dict(label="x86/frontend", platform="x86", role="frontend",
                ssh_host_port=22399, ssh_user="tester", ssh_key="/w/keys/id_ed25519",
                state="running", started_at=STARTED)
    base.update(kw)
    return qemu_devices.Device(**base)


def _rep(started=STARTED):
    return eo.OnionReport("x86/frontend", state=eo.STATE_OK,
                          onions=[eo.Onion("", A), eo.Onion("shop", C)],
                          user="tester", device_started_at=started)


class _Run:
    """A fake subprocess.run: records the argv, answers with one CompletedProcess."""

    def __init__(self, rc=0, out="", err="", exc=None):
        self.calls = []
        self.rc, self.out, self.err, self.exc = rc, out, err, exc

    def __call__(self, argv, **kw):
        self.calls.append((argv, kw))
        if self.exc is not None:
            raise self.exc
        return types.SimpleNamespace(returncode=self.rc, stdout=self.out, stderr=self.err)


# ── the argv ──────────────────────────────────────────────────────────────────────
def test_argv_is_the_devices_own_ssh_channel_running_the_node_command_as_root():
    argv = eo.rotate_argv(_dev(), "shop")
    assert argv[0] == "ssh"
    assert argv[-2] == "tester@127.0.0.1"
    assert "-i" in argv and argv[argv.index("-i") + 1] == "/w/keys/id_ed25519"
    assert "-p" in argv and argv[argv.index("-p") + 1] == "22399"
    assert "BatchMode=yes" in argv          # never a password prompt on a pipe
    assert shlex.split(argv[-1]) == ["sudo", "-n", "hugmesh-tor-rotate", "--yes", "shop"]


@pytest.mark.parametrize("slug", ["", "Shop", "shop;reboot", "-x", "a b", "../shop"])
def test_the_primary_and_names_that_are_not_key_directories_never_run(slug):
    run = _Run()
    out = eo.rotate(_dev(), slug, run=run)
    assert not out.ok and run.calls == []
    with pytest.raises(ValueError):
        eo.rotate_argv(_dev(), slug)
    if not slug:
        assert "primary" in out.message


@pytest.mark.parametrize("kw,words", [
    (dict(state="stopped"), "is not running"),
    (dict(ssh_host_port=0), "has no ssh channel"),
    (dict(ssh_key=""), "has no ssh channel"),
])
def test_a_device_without_a_channel_runs_nothing(kw, words):
    run = _Run()
    out = eo.rotate(_dev(**kw), "shop", run=run)
    assert not out.ok and words in out.message and run.calls == []


# ── the answers ───────────────────────────────────────────────────────────────────
def test_a_rotation_reads_the_old_and_new_names():
    run = _Run(0, f"ROTATED shop {C} -> {N}\n'shop' now answers at {N}.\n")
    out = eo.rotate(_dev(), "shop", run=run)
    assert out.ok and (out.old, out.new) == (C, N)
    assert "shop has a new Tor address on x86/frontend" in out.message
    kw = run.calls[0][1]
    assert kw["stdin"] is subprocess.DEVNULL and kw["timeout"] == eo.ROTATE_TIMEOUT_S


@pytest.mark.parametrize("stdout", ["", f"ROTATED blog {C} -> {N}\n", "ROTATED shop x -> y\n"])
def test_a_zero_exit_without_this_slugs_rotated_line_is_not_a_success(stdout):
    out = eo.rotate(_dev(), "shop", run=_Run(0, stdout))
    assert not out.ok and "nothing is shown" in out.message


@pytest.mark.parametrize("rc,err,words", [
    (2, "REFUSED: 'shop' is not one of this node's Tor domains", "is not one of x86/frontend's Tor domains"),
    (3, "", "being made right now"),
    (4, "", "not published yet"),
    (5, "", "old address is served again"),
    (1, "sudo: a password is required", "asked for a password"),
    (127, "sudo: hugmesh-tor-rotate: command not found", "older than this Studio"),
    (255, "ssh: connect to host 127.0.0.1 port 22399: Connection refused", "ssh to x86/frontend failed"),
    (9, "boom", "refused (exit 9). boom"),
])
def test_each_refusal_is_a_sentence(rc, err, words):
    out = eo.rotate(_dev(), "shop", run=_Run(rc, "", err))
    assert not out.ok and words in out.message


def test_a_timeout_and_a_failed_ssh_never_raise():
    out = eo.rotate(_dev(), "shop", run=_Run(exc=subprocess.TimeoutExpired("ssh", 240)))
    assert not out.ok and "did not answer within 4 minutes" in out.message
    out = eo.rotate(_dev(), "shop", run=_Run(exc=OSError("no ssh")))
    assert not out.ok and "ssh to x86/frontend failed" in out.message


def test_renamed_swaps_only_that_domains_address():
    rep = eo.renamed(_rep(), "shop", N)
    assert [(o.slug, o.address) for o in rep.onions] == [("", A), ("shop", N)]
    assert rep.device_started_at == STARTED
    assert [(o.slug, o.address) for o in eo.renamed(_rep(), "", N).onions] == \
        [("", A), ("shop", C)]


def test_the_screens_use_the_local_meshs_words():
    assert eo.CONFIRM_SENTENCE == onion_renew.CONFIRM_SENTENCE


# ── the contract with the node command itself ─────────────────────────────────────
@pytest.mark.skipif(os.name == "nt", reason="POSIX shell harness")
@pytest.mark.parametrize("agent_rc,expect_ok", [(0, True), (3, False), (5, False)])
def test_the_real_node_command_answers_what_the_studio_reads(tmp_path, agent_rc,
                                                            expect_ok):
    """specs/usr/sbin/hugmesh-tor-rotate runs in a sandbox root (its HUGMESH_TOR_ROOT
    seam) with a stub agent; the fake ssh runs exactly the remote words the Studio
    sends, minus ``sudo -n`` (there is no root here)."""
    root = tmp_path / "root"
    (root / "etc/hugmesh/tor").mkdir(parents=True)
    (root / "etc/hugmesh/tor/domains").write_text("shop\nblog\n")
    (root / "var/lib/hugmesh/tor").mkdir(parents=True)
    (root / "var/lib/hugmesh/tor/shop.hostname").write_text(C + "\n")
    (root / "var/log").mkdir(parents=True)
    agent = tmp_path / "agent"
    agent.write_text("#!/bin/bash\n"
                     f'[ "$1" = --rotate ] || exit 1\n'
                     f'[ {agent_rc} -eq 0 ] && echo "ROTATED $2 {C} -> {N}"\n'
                     f"exit {agent_rc}\n")
    agent.chmod(0o755)
    sent = []

    def fake_ssh(argv, **kw):
        words = shlex.split(argv[-1])
        sent.append(words)
        assert words[:3] == ["sudo", "-n", eo.ROTATE_COMMAND]
        env = dict(os.environ, HUGMESH_TOR_ROOT=str(root),
                   HUGMESH_TOR_RECONCILE=str(agent), PATH="/usr/bin:/bin")
        return subprocess.run(["bash", NODE_CMD, *words[3:]], env=env,
                              stdin=kw.get("stdin"), stdout=kw["stdout"],
                              stderr=kw["stderr"], text=True, timeout=30)

    out = eo.rotate(_dev(), "shop", run=fake_ssh)
    assert sent == [["sudo", "-n", "hugmesh-tor-rotate", "--yes", "shop"]]
    assert out.ok is expect_ok, out.message
    if expect_ok:
        assert (out.old, out.new) == (C, N)
    # and a domain the node does not list is the node's own refusal (exit 2)
    out = eo.rotate(_dev(), "news", run=fake_ssh)
    assert not out.ok and "is not one of x86/frontend's Tor domains" in out.message
    # a listed domain tor has not minted yet: exit 4
    out = eo.rotate(_dev(), "blog", run=fake_ssh)
    assert not out.ok and "not published yet" in out.message


# ── the text Studio ───────────────────────────────────────────────────────────────
def test_tui_tor_new_asks_first_and_runs_nothing():
    calls = []
    text, kept = meshemu.rotate_reply(_dev(), _rep(), ["tor", "new", "shop"],
                                      rotate=lambda d, s: calls.append(s))
    assert calls == [] and kept.onions[1].address == C
    assert onion_renew.CONFIRM_SENTENCE in text
    assert "‘tor new shop yes’" in text


def test_tui_tor_new_yes_rotates_and_keeps_the_new_address():
    calls = []

    def rotate(dev, slug):
        calls.append((dev.label, slug))
        return eo.RenewOutcome(True, "shop has a new Tor address.", old=C, new=N)
    text, kept = meshemu.rotate_reply(_dev(), _rep(), ["tor", "new", "shop", "yes"],
                                      rotate=rotate)
    assert calls == [("x86/frontend", "shop")]
    assert f"New: https://{N}/" in text and f"(retired {C})" in text
    assert [(o.slug, o.address) for o in kept.onions] == [("", A), ("shop", N)]


def test_tui_refuses_the_primary_an_unknown_domain_and_a_bare_command():
    never = lambda d, s: (_ for _ in ()).throw(AssertionError("ran"))  # noqa: E731
    text, _ = meshemu.rotate_reply(_dev(), _rep(), ["tor", "new", "blog", "yes"],
                                   rotate=never)
    assert text.startswith("Not changed: blog is not one of the Tor domains read")
    text, _ = meshemu.rotate_reply(_dev(), _rep(), ["tor", "new"], rotate=never)
    assert text.startswith("usage: tor new SLUG") and "shop" in text
    text, _ = meshemu.rotate_reply(_dev(state="stopped"), _rep(),
                                   ["tor", "new", "shop", "yes"], rotate=never)
    assert text.startswith("Not changed:") and "is not running" in text


def test_tui_failure_is_shown_and_keeps_the_old_address():
    text, kept = meshemu.rotate_reply(
        _dev(), _rep(), ["tor", "new", "shop", "yes"],
        rotate=lambda d, s: eo.RenewOutcome(False, "Another new address is being made."))
    assert text == "Not changed: Another new address is being made."
    assert kept.onions[1].address == C


def test_tui_onion_block_names_the_command_for_the_domains_only():
    lines = meshemu.onion_lines(_dev(), _rep(), which=lambda c: None)
    assert ("  a new random address for one domain: tor new SLUG (shop); asked first"
            in lines)
    only_primary = eo.OnionReport("x86/frontend", state=eo.STATE_OK,
                                  onions=[eo.Onion("", A)], device_started_at=STARTED)
    assert not any("tor new" in ln
                   for ln in meshemu.onion_lines(_dev(), only_primary, which=lambda c: None))
