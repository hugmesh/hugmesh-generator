"""Which Studio options have a local-AI help path, and the badge each face shows (Qt-free).

One registry for the GUI, the text UI and the command line, so an option's "AI help" badge
reads the same on all three. The registry only says WHICH options have a help path and what
the help is for; it never calls a model. When a model is asked (a later step), the answer is
a suggestion that is shown and applied only after the person approves it, and the request
goes to the loopback-only Ollama (core/local_ai_status.py) and nowhere else.

Badge states, from the local AI's own snapshot: ``ready`` (the server answers and has a
model), ``needs-model`` (the server answers, no model yet: the offer in
core/local_ai_models.py), ``off`` (no server running: nothing starts by itself).
"""
from __future__ import annotations

import json
import sys
from dataclasses import dataclass

from . import desktop_spec as ds


@dataclass(frozen=True)
class AiHelp:
    option: str          # a desktop_spec option id (ds.OPTION_IDS)
    topic: str           # what the help is for, in a sentence
    reads: str           # what the model would be shown (nothing leaves this machine)


HELP: dict[str, AiHelp] = {h.option: h for h in (
    AiHelp("overlay", "Explain a portage wall (package.use / accept_keywords) and propose the lines to add.",
           "the emerge --pretend output and the current overlay lines"),
    AiHelp("pretend", "Read a failed emerge --pretend check and say what blocks the build.",
           "the pretend result and its log tail"),
    AiHelp("assistant", "The assistant for portage walls itself: what it can and cannot change.",
           "nothing until you ask"),
    AiHelp("apps_native", "Suggest a native package for what you describe, from the catalog.",
           "your sentence and the catalog's search results"),
    AiHelp("apps_flatpak", "Suggest a Flatpak for what you describe, from the catalog.",
           "your sentence and the catalog's search results"),
    AiHelp("gpu_driver", "Pick a GPU driver preset from the card you name.",
           "the hardware scan if you ran one"),
    AiHelp("video_cards", "Say which VIDEO_CARDS values a card needs.",
           "the hardware scan if you ran one"),
)}


def has_help(option: str) -> bool:
    return option in HELP


def state_of(snapshot) -> str:
    """``ready`` | ``needs-model`` | ``off`` from a core.local_ai_status.Snapshot."""
    if not getattr(snapshot, "ollama_up", False):
        return "off"
    return "ready" if getattr(snapshot, "models", None) else "needs-model"


_WORDS = {
    "ready": "AI help",
    "needs-model": "AI help (needs a model: Local AI > download one)",
    "off": "AI help (off: start Local AI to use it)",
}


def badge(option: str, snapshot=None) -> str:
    """The badge text for *option*, or "" when it has no help path. *snapshot* defaults to
    the no-network quick one, so drawing a screen never makes a request."""
    if option not in HELP:
        return ""
    if snapshot is None:
        from . import local_ai_status as lai
        snapshot = lai.quick_snapshot()
    return _WORDS[state_of(snapshot)]


def table(snapshot=None) -> list[dict]:
    return [{"option": o, "label": ds.OPTION_LABELS.get(o, o), "badge": badge(o, snapshot),
             "topic": h.topic, "reads": h.reads} for o, h in HELP.items()]


def options(*, as_json: bool = False, snapshot=None, out=None) -> int:
    """``--ai-help-options``: the options that carry the badge, and what each help is for."""
    out = out or sys.stdout
    rows = table(snapshot)
    if as_json:
        json.dump({"options": rows}, out, indent=2)
        out.write("\n")
    else:
        for r in rows:
            out.write(f"{r['option']:<14} {r['badge']}\n    {r['topic']}\n    reads: {r['reads']}\n")
    return 0


@dataclass
class Suggestion:
    """What the model said for an option. ``applied`` stays False: nothing in Studio applies
    a suggestion by itself; a face shows it and a person applies it by hand (or not)."""
    option: str
    text: str
    applied: bool = False


_SYSTEM = ("You help someone configure a Linux image build in HugMesh Studio. Answer briefly. "
           "Propose changes as plain lines they can copy; never claim to have changed anything.")


def ask(option: str, question: str, *, context: str = "", send=None, env: dict | None = None) -> Suggestion:
    """Ask the local model about *option*. Raises KeyError for an option with no help path and
    LocalAIError (a sentence saying what to do) when the model cannot answer. *send* is
    core.local_ai_status.send_prompt unless a test passes its own."""
    h = HELP[option]
    if send is None:
        from . import local_ai_status as lai
        send = lai.send_prompt
    prompt = f"Topic: {h.topic}\n"
    if context.strip():
        prompt += f"What I can see:\n{context.strip()}\n"
    prompt += f"Question: {question.strip()}"
    return Suggestion(option, send(prompt, env=env, system=_SYSTEM))


def ask_cli(option: str, question: str, *, context: str = "", as_json: bool = False,
            send=None, out=None, err=None) -> int:
    """``--ai-help OPTION --ai-help-question TEXT``: exit 0 with the suggestion (marked as not
    applied), 2 for an option with no help path, 1 when the model could not answer."""
    from . import local_ai_status as lai
    out, err = out or sys.stdout, err or sys.stderr
    if option not in HELP:
        err.write(f"no AI help for {option!r}; try --ai-help-options\n")
        return 2
    try:
        s = ask(option, question, context=context, send=send)
    except lai.LocalAIError as exc:
        err.write(f"{exc}\n")
        return 1
    if as_json:
        json.dump({"option": s.option, "suggestion": s.text, "applied": s.applied}, out)
        out.write("\n")
    else:
        out.write(s.text.rstrip() + "\n\n(A suggestion only: nothing was changed.)\n")
    return 0
