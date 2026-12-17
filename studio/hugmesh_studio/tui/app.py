"""TUI entry point — decide ONCE between the urwid face and the plain fallback.

The decision mirrors scripts/build-menu.sh's whiptail gate line for line (its
``HAVE_TUI`` block): the rich renderer is used only when ``NO_TUI`` is unset, stdin
AND stdout are interactive TTYs, ``TERM`` is not dumb, and the renderer (urwid here,
whiptail there) is actually present. Anything else degrades to the plain
numbered-prompt loop — with the menu's own warning wording — never a crash.
"""
from __future__ import annotations

import argparse
import importlib.util
import os
import sys

from ..core import build_sessions, crashlog, entry

__all__ = ["have_tui", "main"]

#: The degradation notice — the Python twin of build-menu.sh's
#: "whiptail/TTY not available — using the plain text menu …" warn line.
FALLBACK_NOTICE = ("urwid/TTY not available — using the plain text prompts "
                   "(set NO_TUI= to re-enable; install dev-python/urwid for the "
                   "rich UI — it is ~arch on Gentoo, see studio/README.md).")


def have_tui(stdin=None, stdout=None, osname: str | None = None) -> bool:
    """True when the rich urwid renderer is usable — build-menu.sh's gate, ported:
    ``NO_TUI`` unset, a real interactive TTY on both ends, a sane ``TERM``, and
    urwid importable. Checked with ``find_spec`` so a *no* never half-imports it.

    ``TERM`` unset means "dumb" on POSIX, as in build-menu.sh. On native Windows it
    does not: PowerShell, cmd and Windows Terminal never set ``TERM``, and urwid's
    Windows screen does not read it, so only an explicit ``TERM=dumb`` falls back
    there. ``osname`` is ``os.name`` unless a test passes another."""
    if os.environ.get("NO_TUI"):
        return False
    stdin = stdin if stdin is not None else sys.stdin
    stdout = stdout if stdout is not None else sys.stdout
    try:
        if not (stdin.isatty() and stdout.isatty()):
            return False
    except (AttributeError, ValueError):
        return False                       # closed/replaced streams: not a TTY
    unset_term = "" if (osname or os.name) == "nt" else "dumb"
    if os.environ.get("TERM", unset_term) == "dumb":
        return False
    try:
        return importlib.util.find_spec("urwid") is not None
    except (ImportError, ValueError):
        return False


def _load_session(session_id: str) -> build_sessions.BuildSession | None:
    path = os.path.join(build_sessions.sessions_dir(), f"{session_id}.json")
    try:
        return build_sessions.load(path)
    except (OSError, ValueError):
        return None


def _default_generator_dir() -> str:
    # studio/ lives inside the generator repo; default to the repo root (the
    # same derivation, and the same fallbacks, the GUI entry point uses).
    from ..core import generator_dir
    here = os.path.dirname(os.path.abspath(__file__))
    return generator_dir.resolve(os.path.abspath(os.path.join(here, "..", "..", "..")))


def _generator_dir(args) -> str:
    """``--generator-dir``, resolved the first time a flow needs it (kept on args)."""
    if args.generator_dir is None:
        args.generator_dir = _default_generator_dir()
    return args.generator_dir


def main(argv=None, *, inp=None, out=None) -> int:
    """``python -m hugmesh_studio.tui`` — see the package docstring for the flows.

    ``inp``/``out`` exist for the headless tests: they drive the PLAIN face with
    scripted streams (a non-TTY stream also disables the rich face by itself)."""
    crashlog.install()                     # same first-thing rule as the GUI entry point
    # And the GUI entry point's PATH rule, before anything here looks a tool up: on a
    # Mac, Homebrew's GNU tools are not on a shell's PATH, so without this the text UI
    # refused a Mac that had installed them (a no-op off macOS; core/entry.py).
    entry.bootstrap()
    ap = argparse.ArgumentParser(
        prog="python -m hugmesh_studio.tui",
        description="HugMesh Image Studio — terminal UI (parity lane). "
                    "Default flow: the guided journey (welcome screen first, "
                    "the GUI wizard's canonical page order).")
    # default=None, resolved after parsing and only by the flows that use it: the
    # default can place the bundled generator copy (managed_generator.ensure()), and
    # --help or --worklist must not (#936 refute, round 2)
    ap.add_argument("--generator-dir", default=None,
                    help="path to the hugmesh-generator checkout")
    ap.add_argument("--sessions", action="store_true",
                    help="open the sessions review (durable build history) "
                         "directly — the pre-#67 default screen, demoted to a "
                         "welcome entry point")
    ap.add_argument("--worklist", metavar="SESSION_ID",
                    help="read-only worklist TABLE for one recorded session "
                         "(rows + per-image status) instead of the journey")
    ap.add_argument("--meshemu", metavar="SESSION_NAME",
                    help="whole-mesh emulation status list for one artifact "
                         "session (per-device boot/ssh/provision/web) instead "
                         "of the journey")
    ap.add_argument("--fleet", action="store_true",
                    help="open the fleet build (build-all-roles.sh) flow directly — "
                         "the GUI's `hugmesh_studio --fleet` window, TUI face (#587)")
    ap.add_argument("--go-live", dest="go_live", action="store_true",
                    help="open the Go-Live flow directly — provider, the domain this "
                         "run exposes, and the per-domain exposure plan (#587)")
    ap.add_argument("--plain", action="store_true",
                    help="force the plain numbered-prompt fallback (same as NO_TUI=1)")
    args = ap.parse_args(argv)

    if inp is None and out is None:
        # a real launch (not a scripted test): remove the private key/password temp
        # dirs a killed Studio left in TMPDIR, exactly as the GUI entry point does
        from ..core import secret_files
        secret_files.startup_sweep()
    rich = not args.plain and inp is None and out is None and have_tui()
    err = sys.stderr
    if not rich:
        print(FALLBACK_NOTICE, file=err)

    if args.worklist:
        session = _load_session(args.worklist)
        if session is None:
            print(f"error: no readable session record named {args.worklist!r} "
                  f"under {build_sessions.sessions_dir()}", file=err)
            return 2
        if rich:
            from . import urwid_ui
            return urwid_ui.run_worklist(session)
        from . import plain
        plain.print_worklist(out if out is not None else sys.stdout, session)
        return 0

    if args.meshemu:
        from . import plain
        if not plain.print_meshemu(out if out is not None else sys.stdout,
                                   _generator_dir(args), args.meshemu):
            print(f"error: no artifact session named {args.meshemu!r} with "
                  f"bootable images in any known output folder ({_generator_dir(args)}/out "
                  f"or a folder a Studio build wrote sessions into)",
                  file=err)
            return 2
        return 0

    if args.sessions:
        if rich:
            from . import urwid_ui
            return urwid_ui.run_sessions_review(_generator_dir(args))
        from . import plain
        return plain.run_sessions_review(inp=inp, out=out, generator_dir=_generator_dir(args))

    start = "fleet" if args.fleet else ("golive" if args.go_live else None)
    if rich:
        from . import urwid_ui
        return urwid_ui.run_journey(_generator_dir(args), start=start)
    from . import plain
    return plain.run_journey(inp=inp, out=out, generator_dir=_generator_dir(args),
                             start=start)


if __name__ == "__main__":
    raise SystemExit(main())
