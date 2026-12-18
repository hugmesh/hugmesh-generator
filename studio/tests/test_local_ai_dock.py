"""The Local AI dock — present on every page, never in the way, never blocking.

A real :class:`StudioShell` opens a real :class:`StudioWizard` offscreen; the model, the
snapshot and the start request are fakes. What each group pins, and what breaks it:

  * PLACEMENT — the dock is visible on EVERY wizard page, collapsed and expanded, inside
    the window, below the Back/Next/Cancel row and covering none of it, at the smallest
    window the Studio supports and at a normal one. Breaks if the dock is mounted on one
    page only, overlaps the buttons, or lets the expanded height eat the page.
  * LOOK — every control is tall enough to click and drawn at its full width, and a long
    status shortens itself instead of pushing a button out.
  * THREADS — polling, prompts and the start request run off the window thread; the
    window keeps painting while a slow one is in flight; nothing starts until the dock is
    shown.
  * NO MODALS — nothing the dock does opens a modal dialog.
  * ONE MODEL — the dock asks the same model as ``--local-ai-prompt`` under the same
    environment. Breaks if the dock picks a model on its own (the loaded one, say)
    instead of letting the shared ``pick_model`` decide.

The screenshots the operator reads are produced by the same calls (see the lane notes);
what is asserted here is the geometry they show.
"""
import os
import threading
import time

import pytest
from _local_ai_fake import FakeOllama

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")

pytest.importorskip("hugmesh_studio.gui.qt", reason="no Qt binding (PySide6/PyQt6) installed")

from hugmesh_studio import app as studio_app                           # noqa: E402
from hugmesh_studio.core import local_ai_status as lai                 # noqa: E402

#: the real prompt function, taken before the autouse fixture replaces it for every test
REAL_SEND_PROMPT = lai.send_prompt
from hugmesh_studio.core.platform_info import HostInfo                 # noqa: E402
from hugmesh_studio.gui import _local_ai_dock as dock_mod              # noqa: E402
from hugmesh_studio.gui import shell as shell_mod                      # noqa: E402
from hugmesh_studio.gui import wizard as wizard_mod                    # noqa: E402
from hugmesh_studio.gui.qt import Qt, QtCore, QtGui, QtWidgets        # noqa: E402
from hugmesh_studio.tui import local_ai as tui_local_ai                # noqa: E402

STUDIO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
GENERATOR_DIR = os.path.dirname(STUDIO_ROOT)

HOST = HostInfo(os="linux", is_gentoo=True, has_docker=False, has_bash=True,
                has_kvm=False, is_root=False, builder_image="hugmesh-builder")

#: the smallest window the Studio opens at (a 1024x600 screen, see wizard.medium_size) and a normal one
SMALLEST = QtCore.QSize(942, 552)
NORMAL = QtCore.QSize(1040, 780)
TINY = QtCore.QSize(588, 441)            # a 640x480 screen: the extreme the clamp still handles


def make_snapshot(**kw):
    s = lai.Snapshot(taken=time.time(), state_dir="/tmp/state", host="127.0.0.1:11434",
                     ollama_installed=True, ollama_up=True, models=["qwen3:8b"], loaded=["qwen3:8b"],
                     worker="running", worker_pid=7, heartbeat_age=2.0,
                     counts={"pending": 2, "running": 1, "stalled": 0, "done": 4, "drafts": 2, "builds": 0})
    s.jobs = [lai.Job("queue", "j1", "draft hugmesh-generator#12", "running"),
              lai.Job("queue", "j2", "draft hugmesh-generator#13", "pending"),
              lai.Job("draft", "hugmesh-generator-9", "hugmesh-generator-9  A title", "applied",
                      "files=1", "/nope", kw.pop("diff_path", "")),
              lai.Job("draft", "hugmesh-generator-8", "hugmesh-generator-8  Other", "does-not-apply", "x")]
    for k, v in kw.items():
        setattr(s, k, v)
    s.summary = lai.summary_line(s)
    return s


@pytest.fixture(scope="session")
def qapp():
    return (QtWidgets.QApplication.instance()
            or QtWidgets.QApplication(["hugmesh-studio-tests"]))


@pytest.fixture(autouse=True)
def _pinned(monkeypatch, tmp_path):
    monkeypatch.setattr(wizard_mod, "detect", lambda builder_image="hugmesh-builder": HOST)
    # nothing in this file may reach the Ollama that happens to run on the host
    monkeypatch.setattr(lai, "read_snapshot", lambda *a, **k: make_snapshot())
    monkeypatch.setattr(lai, "send_prompt",
                        lambda *a, **k: (_ for _ in ()).throw(AssertionError("real model called")))
    monkeypatch.setattr(lai, "start_assistant",
                        lambda *a, **k: (_ for _ in ()).throw(AssertionError("real start called")))
    monkeypatch.setenv("HUGMESH_LOCAL_AI_DIR", str(tmp_path / "localai"))
    # No test here means to exercise the background model-tip request (that is
    # test_assistant_tips.py's job, Qt-free). A loaded, visible, idle dock with the
    # canned snapshot's loaded model makes _maybe_model_tip() live after
    # MODEL_TIP_SETTLE_S of wall-clock time on the page; a slow CI runner can cross
    # that while a test is mid-flight, and the request it fires lands in the SAME
    # `sent`/`send_prompt` a test monkeypatches for its own prompt, intermittently
    # failing an assertion that expects only the test's own prompt there. Pin the
    # settle time out of reach so the request never fires during this file's tests.
    monkeypatch.setattr(dock_mod, "MODEL_TIP_SETTLE_S", 1e9)


@pytest.fixture
def shell(qapp):
    sh = shell_mod.StudioShell(GENERATOR_DIR)
    yield sh
    for w in list(sh.windows):
        try:
            w.close()
            w.deleteLater()
        except RuntimeError:
            pass
    qapp.processEvents()


def wait_for(qapp, cond, timeout=5.0):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        qapp.processEvents()
        if cond():
            return True
        time.sleep(0.02)
    qapp.processEvents()
    return bool(cond())


def settle(qapp, dock):
    """Wait until every prompt worker has ended AND the window thread has taken what they
    queued, so a test asserts on a dock that has heard everything it is going to."""
    assert wait_for(qapp, lambda: not [t for t in threading.enumerate()
                                       if t.name == "local-ai-prompt" and t.is_alive()]), \
        "a prompt worker never finished"
    assert wait_for(qapp, lambda: dock._threads._q.empty()), "the dock never drained its results"
    qapp.processEvents()


def press_enter(qapp, widget):
    """Enter as a keyboard delivers it: a press and a release through Qt's event system,
    so the key travels on to the widget's parents exactly as it would for a person.
    ``returnPressed.emit()`` would skip that path, and the path is what matters here."""
    for kind in (QtCore.QEvent.Type.KeyPress, QtCore.QEvent.Type.KeyRelease):
        qapp.sendEvent(widget, QtGui.QKeyEvent(kind, Qt.Key.Key_Return,
                                               Qt.KeyboardModifier.NoModifier, "\r"))
    qapp.processEvents()


def open_at(shell, qapp, size):
    wiz = shell.open_window()
    wiz.resize(size)
    qapp.processEvents()
    qapp.processEvents()
    return wiz


def rect_in(wiz, widget):
    """A widget's rectangle in the wizard's own coordinates."""
    return QtCore.QRect(widget.mapTo(wiz, QtCore.QPoint(0, 0)), widget.size())


def button_rects(wiz):
    out = []
    for b in (QtWidgets.QWizard.WizardButton.BackButton, QtWidgets.QWizard.WizardButton.NextButton,
              QtWidgets.QWizard.WizardButton.CancelButton, QtWidgets.QWizard.WizardButton.HelpButton,
              QtWidgets.QWizard.WizardButton.FinishButton):
        btn = wiz.button(b)
        if btn is not None and btn.isVisible():
            out.append(rect_in(wiz, btn))
    return out


# ── PLACEMENT ────────────────────────────────────────────────────────────────────────
@pytest.mark.parametrize("size", [SMALLEST, NORMAL, TINY], ids=["smallest", "normal", "tiny"])
@pytest.mark.parametrize("expanded", [False, True], ids=["collapsed", "expanded"])
def test_dock_is_on_every_page_inside_the_window_and_clear_of_the_buttons(shell, qapp, size, expanded):
    wiz = open_at(shell, qapp, size)
    dock = wiz.local_ai_dock
    dock.set_expanded(expanded)
    seen = []
    for pid in wiz.pageIds():
        wiz.setStartId(pid)
        wiz.restart()
        qapp.processEvents()
        seen.append(pid)
        d = rect_in(wiz, dock)
        win = wiz.rect()
        assert dock.isVisible(), f"dock hidden on page {pid} ({type(wiz.page(pid)).__name__})"
        assert win.contains(d), f"dock {d} sticks out of the window {win} on page {pid}"
        assert d.width() == win.width() and d.bottom() == win.bottom(), "dock is not the bottom strip"
        for b in button_rects(wiz):
            assert not d.intersects(b), (f"dock {d} covers a wizard button {b} on page "
                                         f"{type(wiz.page(pid)).__name__}")
            assert b.bottom() < d.top() + 1, "a wizard button sits below the dock's top edge"
    wiz.setStartId(-1)
    assert len(seen) == len(set(seen)) > 20, "the walk did not visit the whole flow"


def test_the_page_above_the_dock_stays_usable_when_expanded(shell, qapp):
    for size, min_page in ((SMALLEST, 330), (NORMAL, 500), (TINY, 270)):
        wiz = open_at(shell, qapp, size)
        dock = wiz.local_ai_dock
        dock.set_expanded(True)
        qapp.processEvents()
        container = wiz._local_ai_mount.container
        assert container.height() >= min_page, (size, container.height())
        assert dock.height() <= size.height() * 0.4 + 4, (size, dock.height())
        assert container.height() + dock.height() == size.height()
        dock.set_expanded(False)
        wiz.close()


def test_dock_height_function_caps_the_expanded_strip():
    bar = 36
    assert dock_mod.dock_height_for(552, False, bar) == bar
    assert dock_mod.dock_height_for(780, True, bar) == dock_mod.EXPANDED_PX
    assert dock_mod.dock_height_for(552, True, bar) <= 0.4 * 552
    assert dock_mod.dock_height_for(300, True, bar) >= bar + 70      # never smaller than a usable strip


def test_dock_follows_resizes_style_changes_and_restarts(shell, qapp):
    wiz = open_at(shell, qapp, SMALLEST)
    dock = wiz.local_ai_dock
    for size in (NORMAL, TINY, SMALLEST):
        wiz.resize(size)
        qapp.processEvents()
        assert rect_in(wiz, dock).bottom() == wiz.rect().bottom()
        assert not any(rect_in(wiz, dock).intersects(b) for b in button_rects(wiz))
    # QWizard rebuilds parts of its layout when the style changes; the dock must not be dropped
    wiz.setWizardStyle(QtWidgets.QWizard.WizardStyle.ClassicStyle)
    qapp.processEvents()
    wiz.setWizardStyle(QtWidgets.QWizard.WizardStyle.ModernStyle)
    qapp.processEvents()
    wiz.restart()
    qapp.processEvents()
    assert dock.isVisible() and rect_in(wiz, dock).bottom() == wiz.rect().bottom()
    assert not any(rect_in(wiz, dock).intersects(b) for b in button_rects(wiz))
    wiz.next()
    qapp.processEvents()
    assert dock.isVisible() and not any(rect_in(wiz, dock).intersects(b) for b in button_rects(wiz))


def test_every_studio_window_has_its_own_dock_and_mounting_twice_is_harmless(shell, qapp):
    a = shell.open_window()
    b = shell.open_window()
    assert a.local_ai_dock is not b.local_ai_dock
    assert dock_mod.mount_dock(a, GENERATOR_DIR) is a.local_ai_dock


# ── LOOK ─────────────────────────────────────────────────────────────────────────────
@pytest.mark.parametrize("size", [SMALLEST, TINY], ids=["smallest", "tiny"])
def test_controls_are_tall_enough_drawn_in_full_and_not_overlapping(shell, qapp, size):
    wiz = open_at(shell, qapp, size)
    dock = wiz.local_ai_dock
    dock.set_expanded(True)
    qapp.processEvents()
    clickable = [dock.chevron, dock.start_btn, dock.work_btn, dock.prompt, dock.send_btn, dock.clear_btn]
    d = dock.rect()
    rects = []
    for w in clickable:
        assert w.isVisible()
        assert w.height() >= 26, f"{w.objectName() or type(w).__name__} is only {w.height()}px tall"
        r = QtCore.QRect(w.mapTo(dock, QtCore.QPoint(0, 0)), w.size())
        assert d.contains(r), f"{type(w).__name__} {r} is clipped by the dock {d}"
        rects.append(r)
    for w in (dock.start_btn, dock.work_btn, dock.send_btn, dock.clear_btn):
        assert w.width() >= w.sizeHint().width() - 1, (
            f"'{w.text()}' is drawn {w.width()}px wide but needs {w.sizeHint().width()}px")
    for i, a in enumerate(rects):
        for b in rects[i + 1:]:
            assert not a.intersects(b), f"two dock controls overlap: {a} {b}"
    assert dock.answer.height() >= 36, "the answer area collapsed"
    assert dock.bar.height() >= 28


def test_a_long_status_shortens_itself_and_pushes_nothing_out(shell, qapp):
    wiz = open_at(shell, qapp, TINY)
    dock = wiz.local_ai_dock
    long_text = "Local AI: " + ", ".join(f"model-number-{i}:70b loaded" for i in range(30))
    dock.summary.set_full_text(long_text)
    qapp.processEvents()
    shown = dock.summary.text()
    assert shown.endswith("…") and len(shown) < len(long_text)
    assert dock.summary.toolTip() == long_text, "the full text must stay reachable"
    d = dock.rect()
    for w in (dock.chevron, dock.summary, dock.start_btn, dock.work_btn):
        r = QtCore.QRect(w.mapTo(dock, QtCore.QPoint(0, 0)), w.size())
        assert d.contains(r), f"{type(w).__name__} pushed out of the dock: {r}"
    assert dock.start_btn.width() >= dock.start_btn.sizeHint().width() - 1
    assert dock.sizeHint().width() < 700 and dock.minimumSizeHint().width() < TINY.width()


def test_a_problem_is_shown_in_words_with_the_fix(shell, qapp):
    wiz = open_at(shell, qapp, SMALLEST)
    dock = wiz.local_ai_dock
    dock.set_expanded(True)
    assert wait_for(qapp, lambda: dock.snapshot is not None)      # the first poll lands before ours
    dock.apply_snapshot(make_snapshot(problem="Ollama is not installed on this machine.",
                                      fix="Install it, then run: scripts/local-ai.sh up",
                                      ollama_up=False, models=[], loaded=[]))
    qapp.processEvents()
    assert dock.note.isVisible()
    assert "not installed" in dock.note.text() and "scripts/local-ai.sh up" in dock.note.text()
    assert "LOCAL-AI-ASSISTANT.md" in dock.note.text()
    assert dock.summary.full_text().startswith("Local AI: Ollama is not installed")


# ── remembering open/closed ──────────────────────────────────────────────────────────
def test_open_or_closed_is_remembered_in_the_studio_state(shell, qapp):
    a = shell.open_window()
    assert a.local_ai_dock.expanded is False                       # first run: collapsed
    a.local_ai_dock.set_expanded(True)
    path = os.path.join(os.environ["HUGMESH_STUDIO_STATE_DIR"], "local-ai-dock.json")
    assert os.path.isfile(path) and '"expanded": true' in open(path).read()
    b = shell.open_window()
    assert b.local_ai_dock.expanded is True
    b.local_ai_dock.set_expanded(False)
    assert shell.open_window().local_ai_dock.expanded is False


# ── THREADS ──────────────────────────────────────────────────────────────────────────
def test_nothing_runs_until_the_dock_is_shown(qapp):
    calls = []
    before = {t.name for t in threading.enumerate()}
    dock = dock_mod.LocalAIDock(GENERATOR_DIR, snapshot_fn=lambda: calls.append(1) or make_snapshot())
    qapp.processEvents()
    time.sleep(0.2)
    assert calls == [] and not [t for t in threading.enumerate()
                                if t.name.startswith("local-ai-") and t.name not in before]
    dock.show()
    assert wait_for(qapp, lambda: calls)
    dock.close()


def test_polling_runs_off_the_window_thread_and_never_blocks_it(qapp):
    main = threading.get_ident()
    seen, gate = [], threading.Event()

    def slow_snapshot():
        seen.append(threading.get_ident())
        gate.wait(5)
        return make_snapshot()
    dock = dock_mod.LocalAIDock(GENERATOR_DIR, snapshot_fn=slow_snapshot, auto_poll=False)
    dock.show()
    assert wait_for(qapp, lambda: seen)
    t0 = time.monotonic()
    for _ in range(25):
        qapp.processEvents()                  # the window is alive while the read is stuck
    assert time.monotonic() - t0 < 1.0
    assert seen[0] != main
    gate.set()
    assert wait_for(qapp, lambda: dock.snapshot is not None)
    assert dock.summary.full_text() == lai.summary_line(make_snapshot())
    dock.close()


_QUIT_DURING_PROBE = r"""
import os, sys, time
sys.path.insert(0, sys.argv[1])
from hugmesh_studio.gui.qt import QtCore, QtWidgets
from hugmesh_studio.gui.pages import _local_agent_widget as law
app = QtWidgets.QApplication(["quit-during-probe"])
def slow_probe():
    time.sleep(3)                      # an Ollama that does not answer: the probe waits
    raise RuntimeError("never delivered")
card = law.LocalAgentWidget(sys.argv[2], prober=slow_probe)
card.show()                            # the first probe starts when the card is shown
QtCore.QTimer.singleShot(200, app.quit)
rc = app.exec()
print("busy at quit:", card._busy(), flush=True)
sys.exit(rc)
"""


def test_quitting_while_the_agent_card_probes_exits_cleanly(tmp_path):
    """The Studio quits while the agent card in the panel is still probing: the process
    must exit 0, not die in finalization. The probe used to be a QThread, and a QThread
    destroyed while it runs is a qFatal (``QThread: Destroyed while thread is still
    running``): on Windows, where the default probe of a stopped Ollama takes 2 s, every
    quit inside that window ended in 0xC0000409, and so did this file under pytest after
    all its tests had passed. A real process, because only interpreter exit shows it."""
    import subprocess
    import sys
    script = tmp_path / "quit_during_probe.py"
    script.write_text(_QUIT_DURING_PROBE, encoding="utf-8")
    env = dict(os.environ, QT_QPA_PLATFORM="offscreen")
    done = subprocess.run([sys.executable, str(script), STUDIO_ROOT, GENERATOR_DIR],
                          capture_output=True, text=True, timeout=120, env=env)
    assert "busy at quit: True" in done.stdout, (done.stdout, done.stderr)   # it did race
    assert done.returncode == 0, (done.returncode, done.stdout, done.stderr)


def test_only_one_read_is_in_flight_at_a_time(qapp):
    n, gate = [], threading.Event()
    dock = dock_mod.LocalAIDock(GENERATOR_DIR, snapshot_fn=lambda: n.append(1) or gate.wait(3) or make_snapshot(),
                                auto_poll=False)
    dock.show()
    assert wait_for(qapp, lambda: n)
    for _ in range(5):
        dock.refresh()
    time.sleep(0.2)
    assert len(n) == 1
    gate.set()
    wait_for(qapp, lambda: dock.snapshot is not None)
    dock.close()


def test_enter_sends_the_prompt_on_a_worker_thread_and_the_answer_streams_in(qapp):
    main = threading.get_ident()
    where, gate = [], threading.Event()

    def prompt_fn(text, history, on_chunk, should_stop):
        where.append(threading.get_ident())
        on_chunk("First part, ")
        gate.wait(5)
        on_chunk("second part.")
        return "First part, second part."
    dock = dock_mod.LocalAIDock(GENERATOR_DIR, snapshot_fn=make_snapshot, prompt_fn=prompt_fn,
                                auto_poll=False, expanded=True)
    dock.show()
    dock.prompt.setText("hello there")
    press_enter(qapp, dock.prompt)
    assert dock.prompt.text() == "" and dock.send_btn.text() == "Stop"
    assert wait_for(qapp, lambda: "First part, " in dock.answer.toPlainText())
    assert where and where[0] != main
    assert "You: hello there" in dock.answer.toPlainText()
    assert dock._busy
    gate.set()
    assert wait_for(qapp, lambda: not dock._busy)
    assert "First part, second part." in dock.answer.toPlainText()
    assert dock.send_btn.text() == "Send"
    assert dock._history[-1] == {"role": "assistant", "content": "First part, second part."}
    dock.close()


@pytest.mark.parametrize("key", [Qt.Key.Key_Return, Qt.Key.Key_Enter], ids=["Return", "keypad-Enter"])
def test_enter_in_the_prompt_sends_and_leaves_the_wizard_on_its_page(shell, qapp, monkeypatch, key):
    """Enter in the prompt means "send", nothing more. A QLineEdit leaves the Return key
    unaccepted after ``returnPressed``, and a dialog then presses its default button: here
    that is the wizard's Next (and on the worklist page the button that commits a build).
    The dock is on every page, so the key must stop at the prompt."""
    sent = []
    monkeypatch.setattr(lai, "send_prompt",
                        lambda text, *a, **k: sent.append(text) or "ok")
    wiz = open_at(shell, qapp, NORMAL)
    dock = wiz.local_ai_dock
    dock.set_expanded(True)
    qapp.processEvents()
    page_before, title_before = wiz.currentId(), wiz.currentPage().title()
    assert wiz.button(QtWidgets.QWizard.WizardButton.NextButton).isDefault(), \
        "the welcome page has no default Next button: this test would prove nothing"
    dock.prompt.setText("hello local model")
    dock.prompt.setFocus()
    qapp.processEvents()
    for kind in (QtCore.QEvent.Type.KeyPress, QtCore.QEvent.Type.KeyRelease):
        qapp.sendEvent(dock.prompt, QtGui.QKeyEvent(kind, key, Qt.KeyboardModifier.NoModifier, "\r"))
    assert wait_for(qapp, lambda: sent and not dock._busy)
    assert sent == ["hello local model"]
    assert (wiz.currentId(), wiz.currentPage().title()) == (page_before, title_before), \
        f"Enter in the prompt moved the wizard to {wiz.currentPage().title()!r}"
    # ordinary typing still lands in the prompt...
    assert dock.prompt.text() == ""
    qapp.sendEvent(dock.prompt, QtGui.QKeyEvent(QtCore.QEvent.Type.KeyPress, Qt.Key.Key_A,
                                                Qt.KeyboardModifier.NoModifier, "a"))
    assert dock.prompt.text() == "a", "ordinary typing no longer reaches the prompt"
    # ...and a key the prompt does not own still travels on to the wizard. F5 is not
    # Enter, not Escape and not a typing key: a prompt that accepted EVERY key would keep
    # it from the window, and this is the assertion that catches that.
    dock.prompt.clear()
    seen = _KeysSeenBy(wiz)
    press_key(qapp, dock.prompt, Qt.Key.Key_F5, "")
    assert int(Qt.Key.Key_F5) in seen.keys, "a key the prompt does not own never reached the wizard"


class _KeysSeenBy(QtCore.QObject):
    """Records every key press that arrives at ``target`` itself (not at its children),
    which is where an unaccepted key from the prompt lands next."""

    def __init__(self, target):
        super().__init__(target)
        self.keys = []
        target.installEventFilter(self)

    def eventFilter(self, obj, event):
        if event.type() == QtCore.QEvent.Type.KeyPress:
            self.keys.append(dock_mod._key_code(event))
        return False


def press_key(qapp, widget, key, text):
    for kind in (QtCore.QEvent.Type.KeyPress, QtCore.QEvent.Type.KeyRelease):
        qapp.sendEvent(widget, QtGui.QKeyEvent(kind, key, Qt.KeyboardModifier.NoModifier, text))
    qapp.processEvents()


def test_escape_in_the_prompt_clears_a_half_typed_question_instead_of_closing_the_studio(shell, qapp):
    """The dock puts a text field on EVERY wizard page, and a QWizard is a QDialog: an
    Escape that the line edit does not take closes the whole window. A person who
    starts a question and thinks better of it must lose the question, not the Studio.
    Escape on an already empty line cancels nothing either: it does not close the window."""
    wiz = open_at(shell, qapp, NORMAL)
    dock = wiz.local_ai_dock
    dock.set_expanded(True)
    qapp.processEvents()
    rejected = []
    wiz.rejected.connect(lambda: rejected.append(True))
    dock.prompt.setText("why does the build")
    dock.prompt.setFocus()
    qapp.processEvents()
    press_key(qapp, dock.prompt, Qt.Key.Key_Escape, "\x1b")
    assert dock.prompt.text() == "", "Escape did not clear the half-typed question"
    assert not rejected and wiz.isVisible(), "Escape with text in the prompt closed the Studio window"
    assert dock.prompt.hasFocus(), "the prompt must keep the focus after it is cleared"
    # the same key on the now-empty line has nothing left to cancel and must not reach
    # the wizard, whose QDialog would close the Studio on an Escape nobody took
    seen = _KeysSeenBy(wiz)
    press_key(qapp, dock.prompt, Qt.Key.Key_Escape, "\x1b")
    assert not rejected and wiz.isVisible(), "Escape on the empty prompt closed the Studio window"
    assert int(Qt.Key.Key_Escape) not in seen.keys, "Escape on the empty prompt reached the wizard"


@pytest.mark.parametrize("key, text", [(Qt.Key.Key_Return, "\r"), (Qt.Key.Key_Enter, "\r"),
                                       (Qt.Key.Key_Escape, "\x1b")],
                         ids=["Return", "keypad-Enter", "Escape"])
@pytest.mark.parametrize("pages_on", [0, 1], ids=["welcome", "second-page"])
@pytest.mark.parametrize("widget", ["chevron", "answer"])
def test_enter_and_escape_on_the_chevron_and_in_the_answer_area_stop_there(
        shell, qapp, monkeypatch, widget, key, text, pages_on):
    """The two widgets of the dock that are not a command button and not the prompt.
    The chevron is the dock's handle and the FIRST Tab stop of the dock (Tab from the
    page's last control lands on it); a QToolButton presses itself on Space, not on
    Return, so Return there used to travel on to the wizard and press Next (or the build
    button) — from the widget a keyboard user reaches first. The answer area is where a
    click lands to copy the model's words, and a read-only QPlainTextEdit takes neither
    key. Both now keep Return/Enter and Escape to themselves: the chevron's Enter shows
    or hides the prompt, the answer area's does nothing, and Escape on either does
    nothing; neither key reaches the wizard. (The four buttons are different: see the
    test after this one.)"""
    monkeypatch.setattr(lai, "send_prompt", lambda text, *a, **k: "ok")
    wiz = open_at(shell, qapp, NORMAL)
    dock = wiz.local_ai_dock
    dock.set_expanded(True)
    qapp.processEvents()
    for _ in range(pages_on):
        wiz.next()
        qapp.processEvents()
    assert wiz.button(QtWidgets.QWizard.WizardButton.NextButton).isDefault(), \
        "this page has no default Next button: the test would prove nothing"
    rejected = []
    wiz.rejected.connect(lambda: rejected.append(True))
    target = getattr(dock, widget)
    dock.answer.setPlainText("Local AI: an answer the person wants to copy")
    target.setFocus()
    qapp.processEvents()
    assert target.hasFocus(), f"the {widget} did not take the focus: nothing is tested"
    page_before, title_before = wiz.currentId(), wiz.currentPage().title()
    press_key(qapp, target, key, text)
    assert not rejected and wiz.isVisible(), f"the key on the {widget} closed the Studio window"
    assert (wiz.currentId(), wiz.currentPage().title()) == (page_before, title_before), \
        f"the key moved the wizard from {title_before!r} to {wiz.currentPage().title()!r}"
    assert dock.answer.toPlainText().startswith("Local AI: an answer"), "the answer was changed"
    if widget == "chevron":
        # Enter on the chevron is a press of the chevron: it hides the prompt, and a
        # second one shows it again (and, as a click does, puts the focus in the prompt)
        if key == Qt.Key.Key_Escape:
            assert dock.expanded and dock.body.isVisible(), "Escape on the chevron hid the prompt"
        else:
            assert not dock.expanded and not dock.body.isVisible(), \
                "Enter on the chevron did not hide the prompt (pressed nothing)"
            press_key(qapp, dock.chevron, key, text)
            assert dock.expanded and dock.body.isVisible(), "a second Enter did not show the prompt again"
            assert dock.prompt.hasFocus(), "showing the prompt from the chevron must focus the prompt"
            assert (wiz.currentId(), wiz.currentPage().title()) == (page_before, title_before)
        return
    # arrow keys and copy still work in the answer area: it keeps only the two keys that
    # would otherwise act on the wizard, and a plain letter still reaches nothing it should not
    seen = _KeysSeenBy(wiz)
    press_key(qapp, dock.answer, Qt.Key.Key_Up, "")
    assert int(Qt.Key.Key_Up) not in seen.keys and dock.answer.hasFocus()


@pytest.mark.parametrize("button", ["start_btn", "work_btn", "send_btn", "clear_btn"])
def test_enter_on_a_dock_button_presses_that_button_and_escape_there_closes_nothing(
        shell, qapp, monkeypatch, button):
    """The complete list of the dock's keyboard stops is the chevron, the two bar buttons,
    the prompt, Send, Clear and the answer area (in that Tab order). This pins the four
    buttons so the rule is stated for every stop and a change to it is deliberate:
    Enter on a focused dock button presses THAT button and moves no wizard page (a
    QPushButton on a QDialog window is autoDefault and takes the key itself), and
    Escape on a dock button closes nothing: the operator decided (2026-10-15) that
    Escape only cancels the current input or dialog, and a dock button holds neither."""
    started, sent = [], []
    monkeypatch.setattr(lai, "send_prompt", lambda text, *a, **k: sent.append(text) or "ok")
    monkeypatch.setattr(lai, "start_assistant",
                        lambda *a, **k: started.append(1) or lai.StartResult(True, "Starting.", "x"))
    wiz = open_at(shell, qapp, NORMAL)
    dock = wiz.local_ai_dock
    dock.set_expanded(True)
    qapp.processEvents()
    assert wiz.button(QtWidgets.QWizard.WizardButton.NextButton).isDefault()
    rejected = []
    wiz.rejected.connect(lambda: rejected.append(True))
    dock.answer.setPlainText("an earlier answer")
    dock.prompt.setText("a question")
    target = getattr(dock, button)
    target.setFocus()
    qapp.processEvents()
    assert target.hasFocus(), f"{button} did not take the focus: nothing is tested"
    page_before, title_before = wiz.currentId(), wiz.currentPage().title()
    press_key(qapp, target, Qt.Key.Key_Return, "\r")
    assert (wiz.currentId(), wiz.currentPage().title()) == (page_before, title_before), \
        f"Enter on {button} moved the wizard to {wiz.currentPage().title()!r}"
    assert not rejected and wiz.isVisible()
    if button == "start_btn":
        assert wait_for(qapp, lambda: started), "Enter on Start did not start the assistant"
    elif button == "work_btn":
        assert dock.work_window is not None and dock.work_window.isVisible(), \
            "Enter on Current work did not open the work window"
    elif button == "send_btn":
        # The answer is asked on a worker thread that first reads the page and the state
        # folder; on a loaded Windows runner that took longer than wait_for's default 5 s
        # (this case failed there on 3 runs with every other test green). It returns as
        # soon as the prompt has gone, so the longer limit costs nothing when it works.
        assert wait_for(qapp, lambda: sent == ["a question"] and not dock._busy,
                        timeout=40.0), "Enter on Send did not send the prompt"
    else:
        assert dock.answer.toPlainText() == "", "Enter on Clear did not clear the answer"
    # Escape on the button: nothing is cancelled and the key never reaches the wizard
    target.setFocus()
    qapp.processEvents()
    seen = _KeysSeenBy(wiz)
    press_key(qapp, target, Qt.Key.Key_Escape, "\x1b")
    assert not rejected and wiz.isVisible(), f"Escape on {button} closed the Studio window"
    assert int(Qt.Key.Key_Escape) not in seen.keys, f"Escape on {button} reached the wizard"


def test_the_prompt_reads_the_key_as_an_int_or_as_an_enum_member(qapp, monkeypatch):
    """PyQt6's ``event.key()`` is an int; PySide6 >= 6.4 hands back an enum member. The
    prompt decides on the integer code, so both bindings see Enter and Escape."""
    import enum

    class Keys(enum.Enum):                 # another binding's enum: same codes, not an int
        Return = int(Qt.Key.Key_Return)
        Enter = int(Qt.Key.Key_Enter)
        Escape = int(Qt.Key.Key_Escape)
        A = int(Qt.Key.Key_A)

    class StubEvent:
        def __init__(self, key):
            self._key, self.accepted = key, False

        def key(self):
            return self._key

        def accept(self):
            self.accepted = True

    for member in Keys:
        assert dock_mod._key_code(StubEvent(member)) == member.value
    assert dock_mod._key_code(StubEvent(int(Qt.Key.Key_Return))) == int(Qt.Key.Key_Return)
    assert dock_mod._key_code(StubEvent(Qt.Key.Key_Return)) == int(Qt.Key.Key_Return)
    # and the whole key handler, driven with the enum-returning event: the parent class's
    # handler is stubbed so a non-Qt event object can travel through it
    passed_on = []
    monkeypatch.setattr(QtWidgets.QLineEdit, "keyPressEvent", lambda self, e: passed_on.append(e))
    line = dock_mod._PromptLine()
    for member in (Keys.Return, Keys.Enter):
        ev = StubEvent(member)
        line.keyPressEvent(ev)
        assert ev.accepted, f"{member.name} as an enum member was not recognised as Send"
    line.setText("half")
    ev = StubEvent(Keys.Escape)
    line.keyPressEvent(ev)
    assert ev.accepted and line.text() == "", "Escape as an enum member did not clear the line"
    ev = StubEvent(Keys.Escape)
    line.keyPressEvent(ev)
    assert not ev.accepted, "Escape on an empty line is the dock's to take, not the line's"
    ev = StubEvent(Keys.A)
    line.keyPressEvent(ev)
    assert not ev.accepted and passed_on[-1] is ev


def test_a_second_prompt_carries_the_conversation_and_clear_forgets_it(qapp):
    seen = []

    def prompt_fn(text, history, on_chunk, should_stop):
        seen.append(list(history))
        on_chunk("ok")
        return "ok"
    dock = dock_mod.LocalAIDock(GENERATOR_DIR, snapshot_fn=make_snapshot, prompt_fn=prompt_fn,
                                auto_poll=False, expanded=True)
    dock.show()
    for text in ("one", "two"):
        dock.prompt.setText(text)
        dock.send()
        assert wait_for(qapp, lambda: not dock._busy)
    assert seen[0] == [] and [m["content"] for m in seen[1]] == ["one", "ok"]
    dock.clear()
    assert dock._history == [] and dock.answer.toPlainText() == ""
    dock.close()


def test_stop_ends_a_running_answer(qapp):
    stopped = threading.Event()

    def prompt_fn(text, history, on_chunk, should_stop):
        on_chunk("x")
        for _ in range(200):
            if should_stop():
                stopped.set()
                break
            time.sleep(0.02)
        return "x"
    dock = dock_mod.LocalAIDock(GENERATOR_DIR, snapshot_fn=make_snapshot, prompt_fn=prompt_fn,
                                auto_poll=False, expanded=True)
    dock.show()
    dock.prompt.setText("long one")
    dock.send()
    assert wait_for(qapp, lambda: dock._busy and "x" in dock.answer.toPlainText())
    dock.send_btn.click()                                           # the button says Stop now
    assert wait_for(qapp, lambda: stopped.is_set() and not dock._busy)
    dock.close()


def test_a_failed_prompt_says_why_and_the_dock_stays_usable(qapp):
    def prompt_fn(text, history, on_chunk, should_stop):
        raise lai.LocalAIError("Ollama is not answering on 127.0.0.1:11434. Start it with scripts/local-ai.sh up")
    dock = dock_mod.LocalAIDock(GENERATOR_DIR, snapshot_fn=make_snapshot, prompt_fn=prompt_fn,
                                auto_poll=False, expanded=True)
    dock.show()
    dock.prompt.setText("hi")
    dock.send()
    assert wait_for(qapp, lambda: not dock._busy)
    assert "scripts/local-ai.sh up" in dock.note.text() and dock.note.isVisible()
    assert "scripts/local-ai.sh up" in dock.answer.toPlainText()
    assert dock.send_btn.text() == "Send" and dock.prompt.isEnabled()
    dock.close()


def test_start_runs_off_the_window_thread_and_reports_inline(qapp):
    main = threading.get_ident()
    where = []

    def start_fn():
        where.append(threading.get_ident())
        return lai.StartResult(True, "Starting the local assistant; the status line updates.", "x start")
    dock = dock_mod.LocalAIDock(GENERATOR_DIR, snapshot_fn=make_snapshot, start_fn=start_fn,
                                auto_poll=False, expanded=True)
    dock.show()
    dock.start_btn.click()
    assert dock.start_btn.text() == "Starting…" and not dock.start_btn.isEnabled()
    assert wait_for(qapp, lambda: dock.start_btn.isEnabled())
    assert where[0] != main and dock.start_btn.text() == "Start local assistant"
    assert "Starting the local assistant" in dock.note.text()
    assert dock.work_window is None, "a successful start must not open anything uninvited"
    dock.close()


def test_when_it_cannot_start_the_work_window_opens_with_the_exact_command(qapp):
    def start_fn():
        return lai.StartResult(False, "scripts/local-ai.sh is missing.", "/x/scripts/local-ai.sh start")
    dock = dock_mod.LocalAIDock(GENERATOR_DIR, snapshot_fn=make_snapshot, start_fn=start_fn,
                                auto_poll=False, expanded=True)
    dock.show()
    dock.start_btn.click()
    assert wait_for(qapp, lambda: dock.work_window is not None and dock.work_window.isVisible())
    assert "/x/scripts/local-ai.sh start" in dock.note.text()
    if os.name == "nt":
        # native Windows: the window's run-it-yourself lines are the bash script, which
        # that build cannot run; it says so (and what works) instead of listing them
        assert lai.windows_worker_note() == dock.work_window.commands.text()
    else:
        assert "local-ai.sh start" in dock.work_window.commands.text()
    dock.work_window.close()
    dock.close()


def test_a_start_that_raises_is_reported_not_swallowed(qapp):
    def start_fn():
        raise RuntimeError("boom")
    dock = dock_mod.LocalAIDock(GENERATOR_DIR, snapshot_fn=make_snapshot, start_fn=start_fn,
                                auto_poll=False, expanded=True)
    dock.show()
    dock.start_btn.click()
    assert wait_for(qapp, lambda: dock.start_btn.isEnabled())
    assert "boom" in dock.note.text()
    if os.name == "nt":
        # no command to run yourself there (start is the bash script): none is named and
        # no window opens to show one, as when the start refuses in words
        assert "local-ai.sh" not in dock.note.text() and dock.work_window is None
    else:
        assert "local-ai.sh start" in dock.note.text()
        dock.work_window.close()
    dock.close()


def test_a_closed_window_mid_request_leaves_nothing_calling_into_it(shell, qapp):
    gate = threading.Event()

    def prompt_fn(text, history, on_chunk, should_stop):
        gate.wait(5)
        on_chunk("late")
        return "late"
    wiz = shell.open_window()
    dock = wiz.local_ai_dock
    dock._prompt_fn = prompt_fn
    dock.prompt.setText("hi")
    dock.send()
    wiz.close()
    wiz.deleteLater()
    qapp.processEvents()
    gate.set()
    time.sleep(0.2)
    qapp.processEvents()                                             # must not crash


# ── NO MODALS ────────────────────────────────────────────────────────────────────────
def test_nothing_the_dock_does_opens_a_modal_dialog(qapp):
    dock = dock_mod.LocalAIDock(GENERATOR_DIR, snapshot_fn=make_snapshot, auto_poll=False, expanded=True,
                                prompt_fn=lambda *a: "x",
                                start_fn=lambda: lai.StartResult(False, "no", "cmd"))
    dock.show()
    dock.set_expanded(False)
    dock.set_expanded(True)
    dock.prompt.setText("q")
    dock.send()
    wait_for(qapp, lambda: not dock._busy)
    dock.start_btn.click()
    wait_for(qapp, lambda: dock.work_window is not None)
    dock.show_current_work()
    qapp.processEvents()
    assert QtWidgets.QApplication.activeModalWidget() is None
    assert dock.work_window.windowModality() == Qt.WindowModality.NonModal
    assert not dock.work_window.isModal()
    dock.work_window.close()
    dock.close()


# ── the Current work window ──────────────────────────────────────────────────────────
def test_current_work_lists_everything_and_opens_a_draft_diff(qapp, tmp_path):
    diff = tmp_path / "draft.diff"
    diff.write_text("--- a/x\n+++ b/x\n@@ -1 +1 @@\n-old\n+new\n")
    snap = make_snapshot(diff_path=str(diff))
    win = dock_mod.LocalWorkWindow(GENERATOR_DIR, snapshot_fn=lambda: snap, auto_poll=False)
    win.show()
    assert wait_for(qapp, lambda: win.snapshot is not None)
    assert win.tree.topLevelItemCount() == len(snap.jobs) == 4
    assert win.summary.text() == snap.summary
    states = [win.tree.topLevelItem(i).text(1) for i in range(4)]
    assert states == ["running", "pending", "applied", "does-not-apply"]
    assert "qwen3:8b" in win.facts.text() and "running" in win.facts.text()
    assert not win.diff_btn.isEnabled()
    win.tree.setCurrentItem(win.tree.topLevelItem(2))            # the applied draft has a diff
    assert win.diff_btn.isEnabled()
    win.diff_btn.click()
    assert "+new" in win.diff_view.toPlainText()
    win.tree.setCurrentItem(win.tree.topLevelItem(3))            # the one that does not apply has none
    assert not win.diff_btn.isEnabled()
    win.close()


def test_current_work_refreshes_now_and_every_five_seconds_while_open(qapp):
    n = []
    win = dock_mod.LocalWorkWindow(GENERATOR_DIR, snapshot_fn=lambda: n.append(1) or make_snapshot())
    assert win._timer.interval() == 5000
    assert not win._timer.isActive()
    win.show()
    assert win._timer.isActive()
    assert wait_for(qapp, lambda: len(n) >= 1)
    # a click while a read is still in flight is folded into it on purpose, so let the first land
    assert wait_for(qapp, lambda: not win._threads.in_flight)
    win.refresh_btn.click()
    assert wait_for(qapp, lambda: len(n) >= 2)
    win.hide()
    assert not win._timer.isActive()
    win.close()


def test_current_work_shows_a_problem_with_its_fix(qapp):
    snap = make_snapshot(problem="Ollama is not installed on this machine.",
                         fix="Install it, then run: scripts/local-ai.sh up", ollama_up=False)
    win = dock_mod.LocalWorkWindow(GENERATOR_DIR, snapshot_fn=lambda: snap, auto_poll=False)
    win.show()
    wait_for(qapp, lambda: win.snapshot is not None)
    assert win.problem.isVisible() and "not installed" in win.problem.text()
    assert "LOCAL-AI-ASSISTANT.md" in win.problem.text()
    win.close()


def test_the_current_work_button_opens_one_reusable_window(shell, qapp):
    wiz = open_at(shell, qapp, SMALLEST)
    dock = wiz.local_ai_dock
    dock.work_btn.click()
    first = dock.work_window
    assert first is not None and first.isVisible()
    assert first.windowFlags() & Qt.WindowType.Window
    dock.work_btn.click()
    assert dock.work_window is first
    first.close()


def test_clear_during_an_answer_is_not_undone_by_the_answer_arriving_late(qapp):
    """Clear says 'Forget the conversation'. The answer that was still on its way when it
    was pressed must not put the question and its reply back into the history, nor its
    words back on the screen, or the next prompt would carry what the person forgot."""
    gate, seen = threading.Event(), []

    def prompt_fn(text, history, on_chunk, should_stop):
        seen.append(list(history))
        on_chunk("partial answer")
        if len(seen) == 1:
            gate.wait(5)
            on_chunk(" and the rest")
            return "partial answer and the rest"
        return "ok"
    dock = dock_mod.LocalAIDock(GENERATOR_DIR, snapshot_fn=make_snapshot, prompt_fn=prompt_fn,
                                auto_poll=False, expanded=True)
    dock.show()
    dock.prompt.setText("q1")
    assert dock.send()
    assert wait_for(qapp, lambda: "partial answer" in dock.answer.toPlainText())
    dock.clear()                                               # mid-answer
    assert dock._history == [] and dock.answer.toPlainText() == ""
    gate.set()
    settle(qapp, dock)
    assert dock._history == [], dock._history
    assert dock.answer.toPlainText() == "", dock.answer.toPlainText()
    dock.prompt.setText("q2")
    assert dock.send()
    assert wait_for(qapp, lambda: not dock._busy)
    assert seen[1] == [], "the next prompt carried what Clear had forgotten"
    dock.close()


def test_an_error_from_a_cleared_question_is_not_shown_on_the_clean_screen(qapp):
    gate = threading.Event()

    def prompt_fn(text, history, on_chunk, should_stop):
        gate.wait(5)
        raise lai.LocalAIError("old failure")
    dock = dock_mod.LocalAIDock(GENERATOR_DIR, snapshot_fn=make_snapshot, prompt_fn=prompt_fn,
                                auto_poll=False, expanded=True)
    dock.show()
    dock.prompt.setText("q1")
    dock.send()
    dock.clear()
    gate.set()
    settle(qapp, dock)
    assert "old failure" not in dock.answer.toPlainText()
    assert dock.send_btn.text() == "Send" and dock.prompt.isEnabled()
    dock.close()


def test_a_second_prompt_is_refused_while_one_is_running(qapp):
    """One question at a time: sending while the model is busy must start nothing."""
    gate, calls = threading.Event(), []

    def prompt_fn(text, history, on_chunk, should_stop):
        calls.append(text)
        gate.wait(5)
        return "ok"
    dock = dock_mod.LocalAIDock(GENERATOR_DIR, snapshot_fn=make_snapshot, prompt_fn=prompt_fn,
                                auto_poll=False, expanded=True)
    dock.show()
    dock.prompt.setText("first")
    assert dock.send() is True
    dock.prompt.setText("second")
    assert dock.send() is False
    assert dock.prompt.text() == "second"                      # kept, not swallowed
    time.sleep(0.2)
    assert calls == ["first"]
    gate.set()
    assert wait_for(qapp, lambda: not dock._busy)
    dock.close()


def test_clear_mid_answer_tells_the_running_prompt_to_stop(qapp):
    """Clear forgets the conversation, and that includes the answer still arriving: the
    prompt function must see ``should_stop()`` turn true, or the dock would stay busy
    (Send reads Stop, a new question is refused) until the forgotten answer ran out."""
    gate, flag = threading.Event(), {}

    def prompt_fn(text, history, on_chunk, should_stop):
        on_chunk("partial")
        gate.wait(5)
        flag["stop"] = should_stop()
        return "partial"
    dock = dock_mod.LocalAIDock(GENERATOR_DIR, snapshot_fn=make_snapshot, prompt_fn=prompt_fn,
                                auto_poll=False, expanded=True)
    dock.show()
    dock.prompt.setText("q1")
    assert dock.send()
    assert wait_for(qapp, lambda: "partial" in dock.answer.toPlainText())
    dock.clear()                                               # mid-answer
    gate.set()
    settle(qapp, dock)
    assert flag.get("stop") is True, "Clear did not tell the running prompt to stop"
    dock.close()


# ── ONE MODEL ────────────────────────────────────────────────────────────────────────
@pytest.mark.parametrize("asked, loaded, expect", [
    ("qwen2.5-coder:7b", ["qwen3:8b"], "qwen2.5-coder:7b"),   # LOCAL_AI_MODEL wins over the loaded one
    ("", ["qwen2.5-coder:7b"], "qwen3:8b"),                    # no setting: the pulled default, not the loaded one
], ids=["LOCAL_AI_MODEL-set", "LOCAL_AI_MODEL-unset"])
def test_the_dock_asks_the_same_model_as_the_command_line(qapp, monkeypatch, tmp_path,
                                                           asked, loaded, expect, capsys):
    """One place picks the model (``pick_model``) and every face goes through it. The
    three requests here — the command line, the dock, the text screen — hit the same
    fake, so the ``model`` each one carries is compared on the wire, not inferred."""
    fake = FakeOllama()
    try:
        fake.models = [{"name": "qwen3:8b"}, {"name": "qwen2.5-coder:7b"}]
        fake.loaded = [{"name": n} for n in loaded]
        monkeypatch.setenv("OLLAMA_HOST", fake.host)
        monkeypatch.setenv("HUGMESH_STUDIO_STATE_DIR", str(tmp_path / "studio"))
        if asked:
            monkeypatch.setenv(lai.MODEL_ENV, asked)
        else:
            monkeypatch.delenv(lai.MODEL_ENV, raising=False)
        monkeypatch.setattr(lai, "send_prompt", REAL_SEND_PROMPT)   # this test wants the wire

        assert studio_app.main(["--local-ai-prompt", "hi"]) == 0
        capsys.readouterr()
        snap = make_snapshot(models=[m["name"] for m in fake.models], loaded=list(loaded))
        dock = dock_mod.LocalAIDock(GENERATOR_DIR, snapshot_fn=lambda: snap,
                                    auto_poll=False, expanded=True)
        dock.show()
        dock.apply_snapshot(snap)                      # what a poll does: the dock knows what is loaded
        assert dock.snapshot.loaded == loaded
        dock.prompt.setText("hi")
        assert dock.send()
        assert wait_for(qapp, lambda: not dock._busy)
        dock.close()
        # the text screen, hosted as the TUI hosts it when no journey is up; it too knows
        # what is loaded and must not prefer it
        host = tui_local_ai.Standalone(".", snapshot_fn=lambda: snap)
        screen = host.open()
        assert screen.snapshot.loaded == loaded
        host.feed("hi")                                # the typed line, as either face sends it
        assert screen.transcript[:1] == ["you: hi"], screen.message

        chats = [r[2]["model"] for r in fake.requests if r[1] == "/api/chat"]
        assert len(chats) == 3, fake.requests
        assert chats == [expect] * 3, (f"CLI asked {chats[0]}, dock asked {chats[1]}, "
                                       f"text screen asked {chats[2]}")
    finally:
        fake.close()


# ── ESCAPE ONLY CANCELS THE CURRENT INPUT OR DIALOG (operator decision 2026-10-15) ───────
@pytest.mark.parametrize("pages_on", [0, 1], ids=["welcome", "second-page"])
@pytest.mark.parametrize("stop", ["chevron", "start_btn", "work_btn", "prompt", "send_btn",
                                  "clear_btn", "answer"])
def test_escape_on_no_stop_of_the_dock_closes_the_studio_window(shell, qapp, monkeypatch,
                                                                 stop, pages_on):
    """Every keyboard stop of the dock, on the first page and on a later one: Escape
    neither rejects the wizard nor reaches it. (Escape with text in the prompt is the one
    case that DOES something, and it clears the text: see the test above.)"""
    monkeypatch.setattr(lai, "start_assistant",
                        lambda *a, **k: lai.StartResult(True, "Starting.", "x"))
    wiz = open_at(shell, qapp, NORMAL)
    dock = wiz.local_ai_dock
    dock.set_expanded(True)
    qapp.processEvents()
    for _ in range(pages_on):
        wiz.next()
        qapp.processEvents()
    rejected = []
    wiz.rejected.connect(lambda: rejected.append(True))
    target = getattr(dock, stop)
    target.setFocus()
    qapp.processEvents()
    assert target.hasFocus(), f"{stop} did not take the focus: nothing is tested"
    seen = _KeysSeenBy(wiz)
    press_key(qapp, target, Qt.Key.Key_Escape, "\x1b")
    assert not rejected and wiz.isVisible(), f"Escape on the {stop} closed the Studio window"
    assert int(Qt.Key.Key_Escape) not in seen.keys, f"Escape on the {stop} reached the wizard"
    assert dock.expanded and dock.isVisible(), f"Escape on the {stop} hid the dock"


def test_the_wizards_own_cancel_and_closing_the_window_still_close_it(shell, qapp):
    """The decision keeps the dock from closing the Studio on Escape; it does not take
    away the ways a person closes it on purpose: the wizard's Cancel button (also on
    Escape, a key that is the wizard's own when the focus is on one of its buttons), and
    the window's close button."""
    wiz = open_at(shell, qapp, NORMAL)
    wiz.local_ai_dock.set_expanded(True)
    qapp.processEvents()
    rejected = []
    wiz.rejected.connect(lambda: rejected.append("cancel"))
    cancel = wiz.button(QtWidgets.QWizard.WizardButton.CancelButton)
    cancel.setFocus()
    qapp.processEvents()
    assert cancel.hasFocus(), "the Cancel button did not take the focus: nothing is tested"
    press_key(qapp, cancel, Qt.Key.Key_Escape, "\x1b")
    assert rejected == ["cancel"] and not wiz.isVisible(), "Escape on the wizard's Cancel did not cancel"

    second = open_at(shell, qapp, NORMAL)
    second.rejected.connect(lambda: rejected.append("button"))
    second.button(QtWidgets.QWizard.WizardButton.CancelButton).click()
    qapp.processEvents()
    assert rejected[-1] == "button" and not second.isVisible(), "the Cancel button no longer closes the window"

    third = open_at(shell, qapp, NORMAL)
    assert third.isVisible()
    third.close()
    qapp.processEvents()
    assert not third.isVisible(), "the window's close no longer closes it"


def test_escape_in_the_current_work_window_closes_that_window_and_not_the_studio(shell, qapp):
    wiz = open_at(shell, qapp, NORMAL)
    dock = wiz.local_ai_dock
    rejected = []
    wiz.rejected.connect(lambda: rejected.append(True))
    work = dock.show_current_work()
    qapp.processEvents()
    assert work.isVisible() and work.isWindow()
    seen = _KeysSeenBy(wiz)
    work.tree.setFocus()
    qapp.processEvents()
    press_key(qapp, work.tree, Qt.Key.Key_Escape, "\x1b")
    assert not work.isVisible(), "Escape did not close the Current work window"
    assert not rejected and wiz.isVisible(), "Escape in the Current work window closed the Studio"
    assert int(Qt.Key.Key_Escape) not in seen.keys


# ── HOLDING RETURN ON THE CHEVRON ────────────────────────────────────────────────────────
def test_holding_return_on_the_chevron_toggles_once_and_writes_the_setting_once(
        shell, qapp, monkeypatch):
    saves = []
    monkeypatch.setattr(dock_mod, "save_expanded", lambda on: saves.append(on))
    wiz = open_at(shell, qapp, NORMAL)
    dock = wiz.local_ai_dock
    dock.set_expanded(False)
    qapp.processEvents()
    del saves[:]
    dock.chevron.setFocus()
    qapp.processEvents()
    mods = Qt.KeyboardModifier.NoModifier
    qapp.sendEvent(dock.chevron, QtGui.QKeyEvent(QtCore.QEvent.Type.KeyPress, Qt.Key.Key_Return,
                                                 mods, "\r", False))
    for _ in range(12):                                   # the auto-repeat of a held key
        qapp.sendEvent(dock.chevron, QtGui.QKeyEvent(QtCore.QEvent.Type.KeyPress, Qt.Key.Key_Return,
                                                     mods, "\r", True))
    qapp.sendEvent(dock.chevron, QtGui.QKeyEvent(QtCore.QEvent.Type.KeyRelease, Qt.Key.Key_Return,
                                                 mods, "\r", False))
    qapp.processEvents()
    assert dock.expanded, "the first press of Return did not show the prompt"
    assert saves == [True], f"a held Return rewrote the setting {len(saves)} times: {saves}"


# ── CLEAR WHILE THE MODEL IS STILL LOADING ───────────────────────────────────────────────
def test_clear_releases_the_dock_at_once_and_a_new_question_goes_through(qapp):
    """Clear while the first answer is still waiting on the model: the button reads Send
    again and the next question is sent, though the old request has not heard the stop."""
    gate, calls = threading.Event(), []

    def prompt_fn(text, history, on_chunk, should_stop):
        calls.append(text)
        if text == "q1":
            gate.wait(5)                      # the model is "loading": stop is not heard
        on_chunk(f"answer to {text}")
        return f"answer to {text}"
    dock = dock_mod.LocalAIDock(GENERATOR_DIR, snapshot_fn=make_snapshot, prompt_fn=prompt_fn,
                                auto_poll=False, expanded=True)
    dock.show()
    dock.prompt.setText("q1")
    assert dock.send()
    assert dock._busy and dock.send_btn.text() == "Stop"
    dock.clear()
    assert not dock._busy and dock.send_btn.text() == "Send", "Clear left the dock busy"
    dock.prompt.setText("q2")
    assert dock.send() is True, "a question typed after Clear was refused"
    assert wait_for(qapp, lambda: "answer to q2" in dock.answer.toPlainText())
    gate.set()
    settle(qapp, dock)
    assert "answer to q1" not in dock.answer.toPlainText(), "the cleared answer came back"
    assert calls == ["q1", "q2"]
    dock.close()


def test_a_cleared_answer_that_ends_late_leaves_the_next_question_running(qapp):
    """The race Clear opens: the old request finishes (or fails) while the NEW one is
    still running. Its late result must not release the new question's dock."""
    old_gate, new_gate = threading.Event(), threading.Event()
    boom = {"on": False}

    def prompt_fn(text, history, on_chunk, should_stop):
        if text == "old":
            old_gate.wait(5)
            if boom["on"]:
                raise lai.LocalAIError("old failure")
            on_chunk("old answer")
            return "old answer"
        new_gate.wait(5)
        on_chunk("new answer")
        return "new answer"
    for fail in (False, True):
        old_gate.clear(), new_gate.clear()
        boom["on"] = fail
        dock = dock_mod.LocalAIDock(GENERATOR_DIR, snapshot_fn=make_snapshot, prompt_fn=prompt_fn,
                                    auto_poll=False, expanded=True)
        dock.show()
        dock.prompt.setText("old")
        assert dock.send()
        dock.clear()
        dock.prompt.setText("new")
        assert dock.send()
        old_gate.set()                                      # the OLD request ends now
        assert wait_for(qapp, lambda: False, timeout=0.6) is False   # let the drain run twice
        assert dock._busy, f"the old request's late result (fail={fail}) released the new question"
        assert dock.send_btn.text() == "Stop"
        assert dock.send() is False                         # one question at a time still holds
        new_gate.set()
        assert wait_for(qapp, lambda: not dock._busy)
        assert "new answer" in dock.answer.toPlainText()
        assert "old answer" not in dock.answer.toPlainText() and "old failure" not in dock.answer.toPlainText()
        dock.close()


@pytest.mark.parametrize("size", [SMALLEST, NORMAL], ids=["smallest", "normal"])
def test_the_dock_looks_right_after_clear_mid_answer_and_a_new_question(
        shell, qapp, monkeypatch, tmp_path, size):
    """LOOK, in the state the Clear fix creates: a cleared answer still stopping behind
    a new question. The window is rendered offscreen to a PNG (the file must be a real
    picture of the window's size, not blank) and the geometry is asserted: the dock sits
    inside the window, covers none of Back/Next/Cancel, and Send/Clear are tall enough to
    click and drawn in full."""
    gate = threading.Event()

    def slow(text, history=None, on_chunk=None, should_stop=None, **k):
        if text == "first":
            on_chunk("a few words")
            gate.wait(5)
        else:
            on_chunk("fresh answer")
        return "x"
    monkeypatch.setattr(lai, "send_prompt", slow)
    wiz = open_at(shell, qapp, size)
    dock = wiz.local_ai_dock
    dock.set_expanded(True)
    dock.prompt.setText("first")
    assert dock.send()
    assert wait_for(qapp, lambda: "a few words" in dock.answer.toPlainText())
    dock.clear()
    dock.prompt.setText("second")
    assert dock.send()
    assert wait_for(qapp, lambda: "fresh answer" in dock.answer.toPlainText())
    dock.prompt.setText("a third question typed while the second is still running")
    qapp.processEvents()
    png = tmp_path / "after-clear.png"
    img = wiz.grab()
    assert img.save(str(png)) and png.stat().st_size > 5000
    assert (img.width(), img.height()) == (wiz.width(), wiz.height())
    keep = os.environ.get("LOCAL_AI_DOCK_GRABS")
    if keep:
        os.makedirs(keep, exist_ok=True)
        img.save(os.path.join(keep, f"after-clear-{size.width()}x{size.height()}.png"))
    d = rect_in(wiz, dock)
    assert QtCore.QRect(QtCore.QPoint(0, 0), wiz.size()).contains(d), f"the dock {d} leaves the window"
    assert not any(d.intersects(b) for b in button_rects(wiz)), "the dock covers a wizard button"
    for w in (dock.send_btn, dock.clear_btn, dock.prompt):
        assert w.isVisible() and w.height() >= 26, f"{type(w).__name__} is only {w.height()}px tall"
        assert w.width() >= w.minimumSizeHint().width() - 1
        assert QtCore.QRect(QtCore.QPoint(0, 0), dock.size()).contains(
            QtCore.QRect(w.mapTo(dock, QtCore.QPoint(0, 0)), w.size()))
    gate.set()
    settle(qapp, dock)


# ── the panel can be sized by the operator (grip along its top edge) ─────────────────
def test_the_panel_height_can_be_dragged_and_is_remembered(shell, qapp):
    """Drag the grip up and the panel gets taller, down and it gets shorter; the page above
    always keeps its room, and double-click returns to the automatic height.

    Breaks if the grip is not wired to the dock, the height is not clamped to the window, or
    the chosen height is lost between windows (the setting is not written)."""
    wiz = open_at(shell, qapp, NORMAL)
    dock = wiz.local_ai_dock
    dock.set_expanded(True)
    qapp.processEvents()
    auto = dock.height()
    assert dock.grip.isVisible() and dock.grip.height() == dock_mod.GRIP_PX
    assert auto == dock_mod.dock_height_for(NORMAL.height(), True, dock.bar_height(), dock.tall)

    dock.grip.resized.emit(auto + 120)
    qapp.processEvents()
    assert dock.height() == auto + 120
    container = wiz._local_ai_mount.container
    assert container.height() + dock.height() == NORMAL.height()

    # never so tall the page above is squeezed out, never below a usable strip
    dock.grip.resized.emit(10_000)
    qapp.processEvents()
    assert dock.height() == NORMAL.height() - 120 and container.height() >= 120
    dock.grip.resized.emit(1)
    qapp.processEvents()
    assert dock.height() == dock.bar_height() + 76

    assert dock_mod.load_user_height() == 1             # what the operator asked for is kept
    dock.grip.resized.emit(auto + 120)
    wiz.close()
    wiz2 = open_at(shell, qapp, NORMAL)                 # the next window starts where it was left
    dock2 = wiz2.local_ai_dock
    dock2.set_expanded(True)
    qapp.processEvents()
    assert dock2.height() == auto + 120

    dock2.grip.reset.emit()
    qapp.processEvents()
    assert dock2.height() == auto and dock_mod.load_user_height() is None
    wiz2.close()


def _press(widget, key):
    """One key press delivered to ``widget`` (no QtTest: the shim does not export it)."""
    ev = QtGui.QKeyEvent(QtCore.QEvent.Type.KeyPress, key, Qt.KeyboardModifier.NoModifier)
    QtWidgets.QApplication.sendEvent(widget, ev)


def test_the_grip_is_a_real_handle_mouse_and_keyboard(shell, qapp):
    wiz = open_at(shell, qapp, NORMAL)
    dock = wiz.local_ai_dock
    dock.set_expanded(True)
    qapp.processEvents()
    grip = dock.grip
    assert grip.focusPolicy() & Qt.FocusPolicy.TabFocus and grip.accessibleName()
    assert grip.cursor().shape() == Qt.CursorShape.SplitVCursor
    start = dock.height()
    _press(grip, Qt.Key.Key_Up)
    qapp.processEvents()
    assert dock.height() == start + dock_mod.GRIP_STEP_PX
    _press(grip, Qt.Key.Key_Down)
    _press(grip, Qt.Key.Key_Down)
    qapp.processEvents()
    assert dock.height() == start - dock_mod.GRIP_STEP_PX
    _press(grip, Qt.Key.Key_Home)
    qapp.processEvents()
    assert dock.height() == start
    # collapsed or popped out: no handle to grab
    dock.set_expanded(False)
    assert not grip.isVisible()
    wiz.close()
