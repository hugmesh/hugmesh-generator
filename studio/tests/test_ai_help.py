import json

from hugmesh_studio import app
from hugmesh_studio.core import ai_help, desktop_spec as ds
from hugmesh_studio.core.local_ai_status import Snapshot


def test_every_help_option_is_a_real_desktop_option():
    assert set(ai_help.HELP) <= set(ds.OPTION_IDS)


def test_badge_states_follow_the_snapshot():
    assert ai_help.badge("overlay", Snapshot(ollama_up=True, models=["m"])) == "AI help"
    assert "needs a model" in ai_help.badge("overlay", Snapshot(ollama_up=True))
    assert "off" in ai_help.badge("overlay", Snapshot())
    assert ai_help.badge("steam", Snapshot(ollama_up=True, models=["m"])) == ""


def test_cli_lists_the_options_as_json(capsys):
    assert app.main(["--ai-help-options", "--json"]) == 0
    rows = json.loads(capsys.readouterr().out)["options"]
    assert {r["option"] for r in rows} == set(ai_help.HELP)


def test_ask_returns_an_unapplied_suggestion():
    seen = {}
    def send(prompt, env=None, system=None):
        seen["p"] = prompt
        return "add >=a/b x"
    s = ai_help.ask("overlay", "why?", context="blocked", send=send)
    assert s.text == "add >=a/b x" and s.applied is False
    assert "blocked" in seen["p"] and "why?" in seen["p"]


def test_ask_cli_refuses_an_unknown_option_and_reports_a_down_model(capsys):
    from hugmesh_studio.core.local_ai_status import LocalAIError
    assert ai_help.ask_cli("steam", "q") == 2
    def down(*a, **k):
        raise LocalAIError("Ollama is not running")
    assert ai_help.ask_cli("overlay", "q", send=down) == 1
    assert "not running" in capsys.readouterr().err
