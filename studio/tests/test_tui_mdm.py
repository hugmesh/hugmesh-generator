"""The MDM phone and MDM Quest headset screens on the TUI (#519, tui/mdm.py).

Hermetic: the driver is a stub shell script reached through the SNAP_PHONE_WIZARD
override point, as in test_phone_wizard.py. Nothing real is flashed or enrolled.

What is pinned:
* both slugs are real screens now, not the "not yet ported" stub;
* the screen builds the SAME PhoneWizardConfig the GUI page's collect() does, so a
  verb's argv is the GUI's argv;
* the auth key is typed on a masked line, never shown, never on argv, and reaches the
  driver only as a 0600 file that is gone after the run;
* a verb asks the face for the real terminal; a face that cannot give one gets the
  command instead, and nothing runs;
* the quest screen offers only the quest verb subset and sends the thin-desktop and
  XR-chat knobs only while they are on.
"""
import os
import stat
import sys

import pytest

from hugmesh_studio.core import phone_wizard
from hugmesh_studio.tui import journey, mdm
from hugmesh_studio.tui.mdm import MdmScreen, run_external_or_hint

STUB = """#!/bin/sh
out="$STUB_OUT"
printf '%s\\n' "$@" > "$out.argv"
prev=""
for a in "$@"; do
  if [ "$prev" = "--authkey-file" ]; then
    cat "$a" > "$out.key"
    stat -c '%a' "$a" > "$out.mode" 2>/dev/null || stat -f '%Lp' "$a" > "$out.mode"
    printf '%s' "$a" > "$out.keypath"
  fi
  prev="$a"
done
exit 0
"""


@pytest.fixture
def stub(tmp_path, monkeypatch):
    d = tmp_path / "scripts"
    d.mkdir()
    drv = d / "phone-wizard.sh"
    drv.write_text(STUB)
    drv.chmod(drv.stat().st_mode | stat.S_IXUSR)
    (d / "phone-devices.tsv").write_text("# codename\tname\ncomet\tPixel 9 Pro Fold\ntokay\tPixel 9\n")
    (d / "quest-devices.tsv").write_text("eureka\tMeta Quest 3\npanther\tMeta Quest 3S\n")
    monkeypatch.setenv(phone_wizard.ENV_DRIVER, str(drv))
    monkeypatch.setenv("STUB_OUT", str(tmp_path / "run"))
    return tmp_path


def _on(slug, generator_dir="."):
    j = journey.Journey(generator_dir)
    j.goto(slug)
    return j, j.screen_for(slug)


def test_phone_and_quest_are_hosted_screens_not_stubs():
    j = journey.Journey(".")
    for slug, cls in (("phone", ""), ("quest", "quest")):
        s = j.screen_for(slug)
        assert isinstance(s, MdmScreen)
        assert not isinstance(s, journey.PendingSideFlow)
        assert s.device_class == cls
    assert "phone" not in journey._SIDE_FLOW_STUB
    assert "quest" not in journey._SIDE_FLOW_STUB


def test_the_phone_card_lands_on_the_phone_screen_and_back_returns_to_the_menu():
    j = journey.Journey(".")
    j.feed("")              # welcome -> mode menu
    j.feed("7")             # MDM phone
    assert j.slug == "phone"
    text = "\n".join(j.lines())
    assert "not yet ported to the TUI" not in text
    assert "Flash (DESTRUCTIVE)" in text
    j.feed(mdm.BACK_COMMAND)
    assert j.slug == "mode"


def test_the_verb_sets_are_the_gui_pages_verb_sets():
    # the GUI pages import Qt; the pure-Python job has none, the qt jobs run this
    pytest.importorskip("hugmesh_studio.gui.qt", reason="no Qt binding installed")
    from hugmesh_studio.gui.pages.phone import PhonePage  # noqa: PLC0415
    from hugmesh_studio.gui.pages.quest import QuestPage  # noqa: PLC0415
    assert [v for v, _ in mdm.PHONE_VERBS] == [v for _, v, _ in PhonePage._VERBS]
    assert [v for v, _ in mdm.QUEST_VERBS] == [v for _, v, _ in QuestPage._VERBS]


def test_catalog_rows_pick_by_number_and_a_typed_codename_is_verbatim(stub):
    j, s = _on("phone", str(stub))
    assert "1. Pixel 9 Pro Fold (comet)" in "\n".join(j.lines())
    j.feed("c 2")
    assert s.cfg.codename == "tokay"
    j.feed("c 9")
    assert "no catalog row 9" in j.status and s.cfg.codename == "tokay"
    j.feed("c husky")
    assert s.cfg.codename == "husky"
    j.feed("c")
    assert s.cfg.codename == ""


def test_the_quest_catalog_is_the_quest_one(stub):
    j, s = _on("quest", str(stub))
    j.feed("c 2")
    assert s.cfg.codename == "panther"
    assert "Meta Quest 3S" in "\n".join(j.lines())


def test_fields_build_the_same_argv_the_gui_page_would(stub):
    j, s = _on("phone", str(stub))
    for line in ("c 1", "ch beta", "s ABC123", "k /keys", "l https://hs.example", "r mod"):
        j.feed(line)
    want = phone_wizard.PhoneWizardConfig(codename="comet", channel="beta", serial="ABC123",
                                          keys_dir="/keys", login_server="https://hs.example",
                                          role="mod")
    assert s.collect().to_cli_args() == want.to_cli_args()


def test_bad_role_and_channel_are_refused_and_change_nothing(stub):
    j, s = _on("phone", str(stub))
    j.feed("r root")
    assert "role must be one of" in j.status and s.cfg.role == ""
    j.feed("ch nightly")
    assert "channel must be one of" in j.status and s.cfg.channel == "stable"


def test_the_auth_key_is_masked_never_shown_and_cleared_by_an_empty_line(stub):
    j, s = _on("phone", str(stub))
    j.feed("a")
    assert j.secret_input() is True
    j.feed("tskey-SECRET-123")
    assert j.secret_input() is False
    assert s.cfg.auth_key == "tskey-SECRET-123"
    text = "\n".join(j.lines())
    assert "tskey-SECRET-123" not in text and "set (hidden)" in text
    j.feed("a")
    j.feed("")
    assert s.cfg.auth_key == ""


def test_a_verb_asks_for_the_terminal_and_a_headless_face_gets_the_command(stub):
    j, s = _on("phone", str(stub))
    j.feed("plan")
    assert j.effect == "external"
    run_external_or_hint(j, None)
    assert j.effect is None
    assert "run it yourself" in j.status and "phone-wizard.sh plan" in j.status
    assert not os.path.exists(str(stub / "run.argv"))    # nothing ran


def test_a_run_in_this_terminal_keeps_the_key_off_argv_and_shreds_it(stub, monkeypatch, capsys):
    j, s = _on("phone", str(stub))
    j.feed("a")
    j.feed("tskey-SECRET-123")
    j.feed("enroll")
    monkeypatch.setattr("builtins.input", lambda *_a: "")
    run_external_or_hint(j, lambda fn: fn())
    argv = (stub / "run.argv").read_text().split("\n")
    assert argv[0] == "enroll"
    assert "tskey-SECRET-123" not in argv
    assert "--authkey-file" in argv
    assert (stub / "run.key").read_text() == "tskey-SECRET-123"
    assert (stub / "run.mode").read_text().strip() == "600"
    assert not os.path.exists((stub / "run.keypath").read_text())   # shredded
    printed = capsys.readouterr().out
    assert "tskey-SECRET-123" not in printed
    assert "enroll exited 0" in printed
    assert "last run: enroll exited 0" in "\n".join(j.lines())


def test_flash_never_carries_the_key(stub, monkeypatch):
    j, s = _on("phone", str(stub))
    j.feed("a")
    j.feed("tskey-SECRET-123")
    j.feed("flash")
    monkeypatch.setattr("builtins.input", lambda *_a: "")
    run_external_or_hint(j, lambda fn: fn())
    argv = (stub / "run.argv").read_text().split("\n")
    assert argv[0] == "flash"
    assert "--authkey-file" not in argv and "--yes" not in argv and "-y" not in argv


def test_quest_has_only_its_verbs_and_rides_device_class_quest(stub, monkeypatch):
    j, s = _on("quest", str(stub))
    for refused in ("flash", "fetch", "profile"):
        j.feed(refused)
        assert j.effect is None and "unknown command" in j.status
    j.feed("mdm-enroll")
    monkeypatch.setattr("builtins.input", lambda *_a: "")
    run_external_or_hint(j, lambda fn: fn())
    argv = (stub / "run.argv").read_text().split("\n")
    assert argv[:3] == ["mdm-enroll", "--device-class", "quest"]


def test_quest_knobs_ride_only_while_their_toggle_is_on(stub):
    j, s = _on("quest", str(stub))
    j.feed("ma /m.apk")
    j.feed("th host-a,host-b")
    args = s.collect().to_cli_args()
    assert "--moonlight-apk" not in args and "--thin-desktop" not in args
    j.feed("t")
    args = s.collect().to_cli_args()
    assert "--thin-desktop" in args and "--moonlight-apk" in args
    assert "--thin-desktop-hosts" in args
    j.feed("x https://room.example/chat")
    assert "--xr-chat-url" in s.collect().to_cli_args()
    j.feed("x")
    assert "--xr-chat-url" not in s.collect().to_cli_args()
    # the phone screen has no quest knobs at all
    jp, sp = _on("phone", str(stub))
    jp.feed("t")
    assert "unknown command" in jp.status


def test_a_missing_driver_is_said_and_no_verb_runs(tmp_path, monkeypatch):
    monkeypatch.setenv(phone_wizard.ENV_DRIVER, str(tmp_path / "nope.sh"))
    j, s = _on("phone", str(tmp_path))
    assert "driver not found" in "\n".join(j.lines())
    j.feed("plan")
    assert j.effect is None and "driver not found" in j.status


@pytest.mark.skipif(sys.platform == "win32", reason="the driver is a bash script")
def test_the_plain_face_shows_the_command_when_not_on_the_real_stdin(stub):
    import io
    from hugmesh_studio.tui import plain   # noqa: PLC0415
    inp = io.StringIO("\n7\nplan\nq\n")
    out = io.StringIO()
    plain.run_journey(inp=inp, out=out, generator_dir=str(stub))
    assert "run it yourself" in out.getvalue()
    assert not os.path.exists(str(stub / "run.argv"))
