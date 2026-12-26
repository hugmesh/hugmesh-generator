"""A modifier flag given without the flag it modifies exits 2 instead of opening the GUI.

hugmesh-generator#1437: ``--e2e-evidence-live`` and ``--e2e-boot`` alone fell through to
the GUI launch, so a scripted call opened a window and never returned. Pure-core: the
refusal happens right after argument parsing, before any Qt import.
"""
import pytest

from hugmesh_studio import app

LONE = [
    (["--e2e-boot"], "--e2e-boot needs --e2e-plan"),
    (["--e2e-evidence-live"], "--e2e-evidence-live needs --e2e-evidence"),
    (["--apply-portage-fixes"], "--apply-portage-fixes needs --desktop-pretend"),
    (["--image", "0"], "--image needs --print-commands or --print-specs or --desktop-pretend"),
    (["--software-source", "flatpak"], "--software-source needs --software-search"),
    (["--ai-help-question", "x"], "--ai-help-question needs --ai-help"),
    (["--yes"], "--yes needs --delete-session"),
    (["--delete-artifacts"], "--delete-artifacts needs --delete-session"),
    (["--kernel-config-args", "--set-str X y"], "--kernel-config-args needs --kernel-config-set"),
]


@pytest.mark.parametrize("argv,message", LONE, ids=[a[0] for a, _ in LONE])
def test_a_lone_modifier_exits_2_with_its_parent_named(argv, message, capsys):
    with pytest.raises(SystemExit) as exc:
        app.main(argv)
    assert exc.value.code == 2
    assert message in capsys.readouterr().err


def test_every_modifier_in_the_table_is_covered_here():
    assert {row[1] for row in app._MODIFIER_PARENTS} == {a[0] for a, _ in LONE}


@pytest.mark.parametrize("argv", [
    ["--e2e-plan", "--e2e-boot"],
    ["--e2e-evidence", "/nonexistent", "--e2e-evidence-live"],
    ["--delete-session", "nope", "--yes"],
    ["--kernel-config-set", "nope", "--kernel-config-args", "--set-str X y"],
    ["--show-session", "nope", "--yes"],
    ["--print-commands", "--image", "0"],
])
def test_with_its_parent_a_modifier_is_not_refused(argv, monkeypatch, tmp_path, capsys):
    monkeypatch.setenv("HOME", str(tmp_path))
    try:
        app.main(argv + ["--generator-dir", str(tmp_path)])
    except SystemExit as exc:
        assert "needs --" not in capsys.readouterr().err, exc
