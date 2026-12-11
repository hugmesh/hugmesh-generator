"""Let the GUI stop a status probe's subprocesses instead of waiting out their timeout.

WHY (#602). The local-mesh page asks docker what is running from background probe
threads (``gui/pages/localmesh.py`` ``_StatusProbe`` and ``_E2EGateProbe``). Each probe
is a chain of blocking ``subprocess.run(..., timeout=30)`` calls, so a hung docker daemon
holds the probe thread for 30 s per call, up to about 95 s for the e2e gate. #267's fix
(PR #291) rightly lets those threads FINISH rather than killing them, because a QThread
killed mid-call takes the Studio down. That left the wait itself: a page the operator has
already left, or a Studio being closed, still sits behind a docker call nobody wants.

The answer here kills the SUBPROCESS, never the thread. A probe thread opens a
:func:`scope` with a :class:`CancelToken`; inside it, every :func:`run` call registers
the child it starts with the token, and :meth:`CancelToken.cancel` (safe from any thread,
the GUI thread included) kills each registered child's whole process group. The blocked
``communicate`` then returns at once, :func:`run` raises :class:`ProbeCancelled`, and the
probe's own ``except subprocess.SubprocessError`` turns that into an ordinary answer, so
the thread finishes on its own within moments.

The token travels through a THREAD-LOCAL rather than a parameter, so the core methods
the probes call (``status()``, ``running_env()``, ``e2e_ready()``) keep their signatures
and every other caller is untouched. Outside a scope :func:`run` IS ``subprocess.run``:
the same arguments, the same result, the same exceptions.
"""
from __future__ import annotations

import contextlib
import os
import subprocess
import threading
from collections.abc import Iterator

from . import proc_group

__all__ = ["CancelToken", "ProbeCancelled", "scope", "current", "run"]


class ProbeCancelled(subprocess.SubprocessError):
    """The probe was cancelled while (or before) this command ran.

    A ``SubprocessError``, so every probe that already folds a failed docker call into
    an answer (``except (OSError, subprocess.SubprocessError)``) handles it unchanged."""

    def __init__(self, cmd):
        super().__init__(f"probe cancelled: {cmd[0] if cmd else 'command'} was stopped")
        self.cmd = cmd


class CancelToken:
    """One probe's cancel switch. ``cancel()`` may be called from any thread, any number
    of times; it kills every child currently registered and refuses any started later."""

    def __init__(self) -> None:
        self._event = threading.Event()
        self._lock = threading.Lock()
        self._procs: set[subprocess.Popen] = set()

    @property
    def cancelled(self) -> bool:
        return self._event.is_set()

    def cancel(self) -> None:
        with self._lock:
            self._event.set()
            procs = list(self._procs)
        for p in procs:
            proc_group.kill_group(p)

    def _register(self, proc: subprocess.Popen) -> None:
        with self._lock:
            if not self._event.is_set():
                self._procs.add(proc)
                return
        proc_group.kill_group(proc)        # cancelled between the check and the spawn

    def _release(self, proc: subprocess.Popen) -> None:
        with self._lock:
            self._procs.discard(proc)


_local = threading.local()


@contextlib.contextmanager
def scope(token: CancelToken) -> Iterator[CancelToken]:
    """Route every :func:`run` on THIS thread through ``token`` until the block exits."""
    prev = getattr(_local, "token", None)
    _local.token = token
    try:
        yield token
    finally:
        _local.token = prev


def current() -> CancelToken | None:
    """The token of the innermost :func:`scope` on this thread, or None."""
    return getattr(_local, "token", None)


def run(args, *, timeout: float | None = None, check: bool = False,
        capture_output: bool = False, input=None, **kwargs) -> subprocess.CompletedProcess:
    """``subprocess.run`` that a :class:`CancelToken` in scope can stop.

    With no token in scope this is ``subprocess.run`` itself. With one, the child is
    started in its own session (POSIX) so the kill reaches anything it spawned, as
    :mod:`proc_group` expects, and its group is force-killed on cancel or on timeout."""
    token = current()
    if token is None:
        return subprocess.run(args, timeout=timeout, check=check,
                              capture_output=capture_output, input=input, **kwargs)
    if token.cancelled:
        raise ProbeCancelled(args)
    if capture_output:
        kwargs["stdout"] = subprocess.PIPE
        kwargs["stderr"] = subprocess.PIPE
    if input is not None:
        kwargs["stdin"] = subprocess.PIPE
    if os.name == "posix":
        kwargs.setdefault("start_new_session", True)
    proc = subprocess.Popen(args, **kwargs)
    token._register(proc)
    try:
        try:
            out, err = proc.communicate(input, timeout=timeout)
        except subprocess.TimeoutExpired:
            proc_group.kill_group(proc)
            out, err = proc.communicate()
            if token.cancelled:
                raise ProbeCancelled(args) from None
            raise subprocess.TimeoutExpired(args, timeout, output=out, stderr=err) from None
        except BaseException:
            proc_group.kill_group(proc)
            proc.wait()
            raise
    finally:
        token._release(proc)
    if token.cancelled:
        raise ProbeCancelled(args)
    if check and proc.returncode:
        raise subprocess.CalledProcessError(proc.returncode, args, out, err)
    return subprocess.CompletedProcess(args, proc.returncode, out, err)
