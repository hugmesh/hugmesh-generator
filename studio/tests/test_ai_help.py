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
