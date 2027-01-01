"""HugMesh Image Studio — entry point.

  python -m hugmesh_studio               # wizard + mesh-node tray + local-stack tray
  python -m hugmesh_studio --tray        # tray only (mesh-node controller)
  python -m hugmesh_studio --stack-tray  # tray only (local dev-stack controller)
  python -m hugmesh_studio --go-live     # superadmin go-live wizard (hugmesh-go-live front-end)
  python -m hugmesh_studio --go-live --go-live-target LABEL
      # ...with that emulated device (e.g. rpi5/pki) preselected as the go-live target
  python -m hugmesh_studio --fleet       # fleet build dialog (scripts/build-all-roles.sh front-end)
  python -m hugmesh_studio --login-agent # headless: run the passwordless local-login loopback agent
  python -m hugmesh_studio --check --config FILE [--backend native|docker] [--json]
      # headless: the wizard Review step's gates over a saved config (core/config_check.py):
      # dropped keys, unknown service names, the domain-services gate, the identity
      # allowlist, the field scope rules, the root-size floor and this host's preflight.
      # Exit 0 nothing blocks, 1 problems, 2 the file cannot be read (see --help)
  python -m hugmesh_studio --scan-hardware [--json]
      # headless: the wizard HardwarePage's probe (CPU/GPU/Wi-Fi/Bluetooth +
      # recommended build settings) as a terminal table, or --json for automation
  python -m hugmesh_studio --list-devices [--mode standalone|cloud|mesh] [--json]
      # headless: the device catalog, arch -> family -> device, labelled exactly as the
      # wizard's device browser and the text UI label it (refused rows with the reason)
  python -m hugmesh_studio --list-sessions [--json]
  python -m hugmesh_studio --show-session ID [--json]
  python -m hugmesh_studio --session-artifacts ID [--json]
  python -m hugmesh_studio --delete-session ID --yes [--delete-artifacts]
      # headless: the wizard Sessions page's build-session history (core/build_sessions)
  python -m hugmesh_studio --local-ai-status [--json]
  python -m hugmesh_studio --local-ai-prompt "question"
      # headless: what the local model is doing (the Studio window's Local AI bar, as text),
      # and one question to it; both exit non-zero with a plain sentence when Ollama is down
  python -m hugmesh_studio --qemu-windows check|rows|plan|start|stop|status [options]
      # headless, Windows: boot ONE x86 device image under QEMU for Windows (WHPX);
      # the options are core/qemu_windows.py's own (--session, --row, --img, --mem …)
  python -m hugmesh_studio --go-live-target targets|probe|status|list|plan|commit|rollback [options]
      # headless, every OS: go live from this host or a RUNNING emulated device (ssh only;
      # the device's own hugmesh-go-live answers); options are core/golive_target.py's own
  python -m hugmesh_studio --generator-dir /path/to/hugmesh-generator
  python -m hugmesh_studio --remember-roles-for-passwordless-login
      # OPT-IN, default OFF: KeyZipPage imports also mirror human-loginable KEYS
      # roles (e.g. platform superadmin) into the local-login manifest.
"""
from __future__ import annotations

import argparse
import os
import sys

from .core import crashlog, entry, flatpak_host, no_console


def _default_generator_dir() -> str:
    # studio/ lives inside the generator repo; a source run defaults to the repo root.
    # The frozen exe has none, so see core/generator_dir for the rest of the order.
    from .core import generator_dir
    here = os.path.dirname(os.path.abspath(__file__))
    return generator_dir.resolve(os.path.abspath(os.path.join(here, "..", "..")))


def _generator_dir(args) -> str:
    """``--generator-dir``, resolved the FIRST time a path needs it (and kept on
    ``args``). Never at parser construction: :func:`_default_generator_dir` can end in
    ``managed_generator.ensure()``, which places the bundled 133 MB copy in an
    installed Flatpak, and ``--help``, ``--print-specs`` or ``--mesh-token`` must not
    write anything (#936 refute, round 2: both placed 3263 files)."""
    if args.generator_dir is None:
        args.generator_dir = _default_generator_dir()
    return args.generator_dir


def _asks_for_the_checkout(tray_only: bool, tray_available: bool) -> bool:
    """Whether this launch shows the checkout chooser. A tray-only launch may be
    unattended (an autostart entry) and a modal before its icon exists would block it,
    so it keeps what resolve() found, but only when a tray will really appear: with
    none, main() opens the wizard instead, and that window needs the checkout."""
    return not tray_only or not tray_available


def _offer_windows_setup(explicit: bool, *, osname: str | None = None,
                         dialog=None) -> bool:
    """Open the "Set up this PC" window (core/windows_setup.py) when this Windows PC
    lacks something the Studio needs, or always for ``--setup-pc`` (the MSI's last page
    passes it). A set-up PC pays one ``wsl --version`` and two path checks, not the
    PowerShell probe. True when the window was shown."""
    from .core import state_paths, windows_setup as ws
    if (osname or os.name) != "nt":
        if explicit:
            print("--setup-pc installs Windows programs; this is not Windows.",
                  file=sys.stderr)
        return False
    sd = state_paths.state_dir()
    if not explicit and (ws.dismissed(sd) or ws.required_present_quick()):
        return False
    facts = ws.probe_virtualization()
    status = ws.detect(facts)
    if not ws.should_offer(status, sd, osname="nt", explicit=explicit):
        return False
    if dialog is None:
        from .gui.windows_setup_dialog import WindowsSetupDialog as dialog
    dialog(sd, facts=facts, status=status).exec()
    # What was just installed is on Windows' PATH, not on this process's.
    ws.refresh_path()
    return True


def _choose_generator_dir(current: str, QtWidgets) -> str:  # noqa: N803
    """Ask for the checkout when ``current`` is not one, and remember the answer. A
    cancel keeps ``current``: the pages then say what is missing, as they always did.
    Only a folder picked here is saved: a ``--generator-dir`` or source-tree value that
    is already a checkout was not chosen in the GUI and must not become later launches'
    default."""
    from .core import generator_dir, managed_generator
    picked_here = False
    while not generator_dir.is_checkout(current):
        box = QtWidgets.QMessageBox(QtWidgets.QMessageBox.Icon.Information,
                                    "Choose your hugmesh-generator folder",
                                    generator_dir.not_a_checkout_message(current))
        # An install that carries its own copy (the Flatpak) offers it first: the box
        # only shows when placing it failed, and the message says why.
        bundled = (box.addButton("Use the copy that came with this Studio",
                                 QtWidgets.QMessageBox.ButtonRole.ActionRole)
                   if managed_generator.seed_dir() else None)
        ok = box.addButton("Choose folder…", QtWidgets.QMessageBox.ButtonRole.AcceptRole)
        box.addButton(QtWidgets.QMessageBox.StandardButton.Cancel)
        box.exec()
        if bundled is not None and box.clickedButton() is bundled:
            placed = managed_generator.ensure()
            if placed.path and generator_dir.is_checkout(placed.path):
                current = placed.path       # resolve() finds it by itself: not saved
            continue
        if box.clickedButton() is not ok:       # exec()'s return differs by binding
            return current
        picked = QtWidgets.QFileDialog.getExistingDirectory(
            None, "hugmesh-generator folder", os.path.expanduser("~"))
        if not picked:
            return current
        current = os.path.abspath(picked)
        picked_here = True
    if picked_here:
        try:
            generator_dir.save(current)
        # ValueError: a folder name that is not valid UTF-8 (a lone surrogate) cannot be
        # written; RuntimeError: state_paths found no state dir.
        except (OSError, RuntimeError, ValueError):
            pass                               # remembered next time or not: never fatal
    return current


def _generator_dir_or_say(path: str) -> bool:
    """--print-command(s): a command for a folder that is no checkout cannot run, so say
    so on stderr (stdout is the argv channel) instead of printing one and exiting 0."""
    from .core import generator_dir
    if generator_dir.is_checkout(path):
        return True
    print(f"error: {generator_dir.not_a_checkout_message(path)} (pass --generator-dir)",
          file=sys.stderr)
    return False


def _env_flag(name: str) -> bool:
    """Truthy env-var check ("1"/"true"/"yes"/"on", case-insensitive)."""
    return os.environ.get(name, "").strip().lower() in ("1", "true", "yes", "on")


REMEMBER_ROLES_ENV = "HUGMESH_REMEMBER_ROLES_FOR_PASSWORDLESS_LOGIN"


def utf8_stdio(osname: str | None = None, streams=None) -> None:
    """Make stdout/stderr UTF-8 on native Windows, as packaging/run_studio.py does for
    the MSI. Under ``python -m hugmesh_studio`` (and studio/hugmesh-studio.bat) a
    redirected stream is the ANSI code page (cp1252), so a path with "Ł" or "Иван" in
    it raised UnicodeEncodeError, which --print-command's ``except ValueError`` then
    reported as a bad config (exit 2) and --show-session as a traceback. Not gated on
    isatty() for run_studio.py's reason (NUL is a character device); a console's own
    writer is UTF-16 inside, so this changes nothing there. A no-op off Windows, and
    on a stream without ``reconfigure`` (a test's StringIO, the windowed exe's None).
    ``osname`` is ``os.name`` unless a test passes another."""
    if (os.name if osname is None else osname) != "nt":
        return
    for stream in (sys.stdout, sys.stderr) if streams is None else streams:
        try:
            stream.reconfigure(encoding="utf-8", errors="replace")
        except (AttributeError, ValueError, OSError):
            pass


def print_backend(asked: str, default_backend: str, osname: str | None = None,
                  sysplatform: str | None = None) -> str | None:
    """The backend --print-command/--print-commands print for: None (the host's default)
    unless ``asked`` names one. On a host that cannot build at all the command is still
    printed, deterministically: the native one on Linux, but the DOCKER one on native
    Windows, where a native build (sudo + bash) can never run (build_driver.preflight
    refuses it) and "cannot build" only means Docker Desktop is stopped or answered
    `docker info` slower than its timeout, so the printed command flipped between runs.
    ``osname`` is ``os.name`` unless a test passes another."""
    backend = None if asked == "auto" else asked
    if backend is None and default_backend == "none":
        # A Mac builds only through Docker too (a native build is a Gentoo chroot).
        from .core import platform_info
        backend = "docker" if platform_info.builds_in_docker_vm(osname, sysplatform) \
            else "native"
    return backend


def _native_print_note(backend: str | None, osname: str | None = None,
                       sysplatform: str | None = None) -> None:
    """An explicit ``--backend native`` on native Windows or macOS still prints (it was
    asked for), but stderr says why that command cannot run here; stdout stays argv
    only."""
    if backend != "native":
        return
    from .core import platform_info
    if platform_info.host_kind(osname, sysplatform) == "windows":
        print("note: a native build runs sudo and bash on a Gentoo host, which the "
              "Windows build of the Studio cannot do. Use --backend docker (Docker "
              "Desktop), or run the Studio inside WSL2.", file=sys.stderr)
    elif platform_info.host_kind(osname, sysplatform) == "darwin":
        print("note: " + platform_info.native_build_blocker("A native build", osname,
                                                            sysplatform),
              file=sys.stderr)


def go_live_target_label(rest: list[str]) -> str:
    """The device LABEL in ``--go-live --go-live-target …``: the value of a
    ``--target LABEL`` in it (the CLI's own spelling), else its first word. "" when
    there is none."""
    rest = list(rest or [])
    if "--target" in rest:
        i = rest.index("--target")
        return rest[i + 1].strip() if i + 1 < len(rest) else ""
    for word in rest:
        if word.startswith("--target="):
            return word.split("=", 1)[1].strip()
    return rest[0].strip() if rest and not rest[0].startswith("-") else ""


def _drop_remember_roles_without_peer_check(args) -> None:
    """Qt-free: a host with no peer-uid check never runs the login agent, so remembered
    roles would be plaintext secrets nothing serves. Same reason as the GUI and TUI."""
    if not args.remember_roles_for_passwordless_login:
        return
    from .core.local_login_agent import local_login_unavailable_reason
    reason = local_login_unavailable_reason()
    if reason:
        print(f"--remember-roles-for-passwordless-login ignored: {reason}",
              file=sys.stderr)
        args.remember_roles_for_passwordless_login = False


#: What the headless verbs return, for ``--help`` (and studio/README.md, which says the
#: same). The verbs that hand the rest of the line to their own command return its status.
EXIT_STATUS_HELP = """\
exit status of the headless verbs:
  0  done, or nothing is wrong
  1  it ran and found a problem, or failed: --check found a problem that blocks a build;
     --self-check failed; --local-ai-status / --local-ai-prompt could not reach Ollama;
     --delete-session met a build still running; --e2e-evidence found its index and the
     disk disagree; --login-agent could not bind its port
  2  bad input: the --config file is missing, unreadable or not a JSON object; an unknown
     session id; --delete-session without --yes; a --generator-dir that is no checkout;
     an unknown option value
  3  refused, with the reason on stderr: --login-agent on a host that cannot check which
     user connects; --kernel-config* on an image whose kernel cannot be rebuilt;
     --desktop-pretend when the build needs changes
--mesh-token, --domain-ca, --org-export, --qemu-windows and --go-live-target hand the
rest of the line to their own command and return its status.
"""


# Flags that only change what another flag does (their help says "with --x: ...").
# Given alone, each used to fall through to the GUI launch, so a scripted call opened
# a window and never returned (hugmesh-generator#1437). (attribute, flag, parents)
_MODIFIER_PARENTS = (
    ("e2e_boot", "--e2e-boot", (("e2e_plan", "--e2e-plan"),)),
    ("e2e_evidence_live", "--e2e-evidence-live", (("e2e_evidence", "--e2e-evidence"),)),
    ("ai_help_question", "--ai-help-question", (("ai_help", "--ai-help"),)),
    ("software_source", "--software-source", (("software_search", "--software-search"),)),
    ("apply_portage_fixes", "--apply-portage-fixes", (("desktop_pretend", "--desktop-pretend"),)),
    ("image", "--image", (("print_commands", "--print-commands"),
                          ("print_specs", "--print-specs"),
                          ("desktop_pretend", "--desktop-pretend"))),
    # --yes is harmless next to the other session commands, and scripts pass it there.
    ("yes", "--yes", (("delete_session", "--delete-session"),),
     ("list_sessions", "show_session", "session_artifacts")),
    ("delete_artifacts", "--delete-artifacts", (("delete_session", "--delete-session"),)),
    ("kernel_config_args", "--kernel-config-args", (("kernel_config_set", "--kernel-config-set"),)),
)


def _given(value) -> bool:
    # ``is``, not ``in``: --image 0 is a real value, and 0 == False.
    return not (value is None or value is False or value == "")


def _refuse_lone_modifiers(ap, args) -> None:
    """Exit 2 (argparse's own error) when a modifier flag comes without any of its parents.

    A row may carry a fourth item: other flags it is quietly allowed beside.
    """
    for attr, flag, parents, *quiet in _MODIFIER_PARENTS:
        if not _given(getattr(args, attr, None)):
            continue
        allowed = [p_attr for p_attr, _ in parents] + list(quiet[0] if quiet else ())
        if any(_given(getattr(args, a, None)) for a in allowed):
            continue
        ap.error(f"{flag} needs {' or '.join(p_flag for _, p_flag in parents)}")


def main(argv=None) -> int:
    # FIRST thing, before argparse and long before any Qt import: a crash from here
    # on leaves a file behind. Under PyQt6 an unhandled exception in a slot calls
    # qFatal() and ABORTS the process, and a Studio launched from a desktop entry has
    # nowhere to print — which is why the 2026-07-29 GUI crash had to be
    # reconstructed from build artifacts and file mtimes. See core/crashlog.py.
    crashlog.install()
    # Second, before anything can spawn a process: the windowed Windows exe would
    # otherwise flash a console window for every docker/kubectl/git probe.
    no_console.install()
    # The Flatpak's twin of that hook, also before anything spawns a process: docker,
    # make, git, qemu and the generator's scripts live on the HOST, which the sandbox
    # reaches only through flatpak-spawn --host (a no-op outside the Flatpak).
    flatpak_host.install()
    # And the Mac's: an app opened from Finder gets launchd's PATH (/usr/bin:/bin:...),
    # which has no Homebrew, no Docker Desktop CLI and no colima, so every probe said
    # "not installed". Puts them back, GNU tools first (a no-op off macOS). The text UI
    # and the module command lines make the same call (core/entry.py).
    entry.bootstrap()
    # Third, before anything prints: a path outside cp1252 must not turn a redirected
    # print into a traceback or a false "bad input" (a no-op off Windows).
    utf8_stdio()
    # Inside the Flatpak, the local assistant's state is the folder the HOST's
    # scripts/local-ai.sh writes, not the sandbox's private XDG_STATE_HOME: every face
    # (the panel, the text UI's status line, the --local-ai-* flags) reads it from here.
    from .core import ollama_docker
    ollama_docker.host_env_defaults(os.environ)
    ap = argparse.ArgumentParser(description="HugMesh Image Studio", epilog=EXIT_STATUS_HELP,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    # default=None, resolved lazily by _generator_dir(args) on the paths that use it
    ap.add_argument("--generator-dir", default=None,
                    help="path to the hugmesh-generator checkout (default: this "
                         "source tree, $HUGMESH_GENERATOR_DIR, the current folder, the "
                         "folder chosen last time, or the copy this install carries)")
    ap.add_argument("--tray", action="store_true", help="run only the mesh-node tray controller")
    ap.add_argument("--setup-pc", action="store_true",
                    help="Windows: open the Set up this PC window (installs Docker "
                         "Desktop, WSL2, Git and optional extras), then the Studio")
    ap.add_argument("--stack-tray", action="store_true",
                    help="run only the local dev-stack (make stack-up) tray controller")
    ap.add_argument("--go-live", action="store_true",
                    help="open the superadmin go-live wizard (take a provisioned brand "
                         "device from internal-only to publicly live — the GUI front-end "
                         "to the shared driver specs/usr/sbin/hugmesh-go-live)")
    ap.add_argument("--fleet", action="store_true",
                    help="open the fleet build dialog (build EVERY role for the selected "
                         "platforms in one run — the GUI front-end to "
                         "scripts/build-all-roles.sh; also reachable from the wizard's "
                         "sessions page)")
    ap.add_argument("--login-agent", action="store_true",
                    help="headless: run the passwordless local-login loopback agent "
                         "(binds 127.0.0.1:27621; serves the role-picker handoff to login-ui). "
                         "Refuses to start, exit 3, on a host that cannot check which local "
                         "user connects (BSD, Solaris; macOS only with "
                         "HUGMESH_LOCAL_LOGIN_MACOS=refuse)")
    ap.add_argument("--login-manifest",
                    help="path to the local-login roles manifest (default: "
                         "$HUGMESH_LOCAL_LOGIN_MANIFEST or "
                         "~/.config/hugmesh-studio/local-login/roles.json)")
    ap.add_argument("--dev", action="store_true",
                    help="local-login agent: ALSO trust the localhost dev origins "
                         "(http://localhost:4200, http://127.0.0.1:4200) — DEV ONLY, "
                         "never in a shipped production build (also settable via "
                         "$HUGMESH_LOCAL_LOGIN_DEV or the manifest's devOrigins)")
    ap.add_argument("--remember-roles-for-passwordless-login", action="store_true",
                    default=_env_flag(REMEMBER_ROLES_ENV),
                    help="OPT-IN, default OFF: after an admin key-zip is imported on the "
                         "KeyZipPage, also mirror ONLY its human-loginable role credentials "
                         "(currently: the platform superadmin Casdoor login) into the "
                         "local-login roles manifest (--login-manifest), so they appear in "
                         "the passwordless-login role picker. NEVER writes DB passwords, "
                         "mTLS/PKI material, or other machine/service secrets — see "
                         "core.keyzip.emit_passwordless_login_roles() for the exact "
                         f"include/exclude list. Can also be set via ${REMEMBER_ROLES_ENV}=1. "
                         "The KeyZipPage also shows a per-import checkbox seeded from this "
                         "value that is the actual gate at import time.")
    ap.add_argument("--print-command", action="store_true",
                    help="headless: print the build command for a saved FLAT config and "
                         "exit (fails loudly on a worklist envelope — use --print-commands)")
    from . import __version__ as _studio_version
    ap.add_argument("--version", action="version", version=f"hugmesh-studio {_studio_version}",
                    help="print the Studio's version and exit")
    ap.add_argument("--print-commands", action="store_true",
                    help="headless: print one build command per materialized image for a "
                         "worklist ENVELOPE (or a flat config = one command) and exit")
    ap.add_argument("--self-check", action="store_true",
                    help="headless: check that this install can run the generator's "
                         "scripts (the generator tree, every path the Studio uses in it, "
                         "and in the Flatpak the route to the host) and exit non-zero "
                         "when it cannot; --json for automation")
    ap.add_argument("--print-specs", action="store_true",
                    help="headless: print each materialized image's flat ImageConfig JSON "
                         "(one per line, SECRET fields blanked) — the materialization bridge "
                         "the web IMAGE_SPEC_JSON / build-image.sh channel consumes")
    ap.add_argument("--desktop-options", action="store_true",
                    help="headless: print the Desktop step's catalog — environments, window "
                         "managers/compositors, video cards, apps (native/Flatpak), Python "
                         "targets — and its rules; --json for automation")
    ap.add_argument("--ai-help-options", action="store_true",
                    help="headless: print which options carry an 'AI help' badge (local model, "
                         "loopback only, never applied without approval) and what each is for; "
                         "--json for automation")
    ap.add_argument("--ai-help", metavar="OPTION", default=None,
                    help="headless: ask the local model about one option (see --ai-help-options); "
                         "needs --ai-help-question; prints a suggestion and changes nothing")
    ap.add_argument("--ai-help-question", metavar="TEXT", default=None,
                    help="with --ai-help: the question")
    ap.add_argument("--software-search", metavar="QUERY", default=None,
                    help="headless: search the software catalog (the whole Gentoo tree and "
                         "Flathub, merged) the Desktop step's 'Browse all software' dialog "
                         "shows; --software-source all|native|flatpak, --json for automation")
    ap.add_argument("--software-source", choices=("all", "native", "flatpak"), default=None,
                    help="with --software-search: which catalog to search")
    ap.add_argument("--desktop-pretend", metavar="CONFIG", default=None,
                    help="headless: run the Desktop step's emerge --pretend check for CONFIG "
                         "(x86 desktop images; the builder in its container, one at a time "
                         "machine-wide) and print the result; --image N picks a worklist "
                         "image, --json for automation, --apply-portage-fixes writes portage's "
                         "own suggested package.use/accept_keywords lines back into CONFIG")
    ap.add_argument("--apply-portage-fixes", action="store_true",
                    help="with --desktop-pretend: record portage's suggested overlay lines "
                         "in CONFIG (history source 'autounmask'); run it again to re-check")
    ap.add_argument("--image", type=int, default=None,
                    help="with --print-commands/--print-specs: print ONLY the image at this "
                         "0-based materialized index (default: every image)")
    ap.add_argument("--askpass", action="store_true",
                    help="the SUDO_ASKPASS helper: acquire the admin password and print "
                         "ONLY it to stdout for `sudo -A` to consume (exit non-zero on "
                         "cancel so sudo aborts elevation — the build never runs "
                         "un-elevated). Source order: $HUGMESH_STUDIO_SUDO_PASSWORD, then "
                         "$HUGMESH_STUDIO_ASKPASS_COMMAND, then a terminal prompt when "
                         "stdin is a TTY. NEVER a dialog: with no source and no TTY it "
                         "fails fast (exit 1) instead of blocking a headless run on a "
                         "prompt nobody can answer — the dialog is --askpass-gui's opt-in.")
    ap.add_argument("--askpass-gui", action="store_true",
                    help="like --askpass, but ALSO offers the Qt password dialog (after "
                         "the env sources, before the terminal prompt) when a display is "
                         "reachable. The explicit dialog opt-in that core.build_driver's "
                         "generated SUDO_ASKPASS helper passes for a GUI-launched build. "
                         "Refused outright under $HUGMESH_STUDIO_NO_ELEVATION.")
    ap.add_argument("--askpass-no-gui", action="store_true",
                    help="kept for #221 scripts: identical to --askpass (which never pops "
                         "the dialog either). Uses $HUGMESH_STUDIO_SUDO_PASSWORD, then "
                         "$HUGMESH_STUDIO_ASKPASS_COMMAND, then a terminal prompt — only "
                         "when stdin is a TTY: with stdin redirected (`</dev/null`, "
                         "`<file`, a `while read` loop) it does not prompt on the "
                         "controlling terminal and fails fast (exit 1).")
    ap.add_argument("--config", help="config JSON (with --check/--print-command/"
                                     "--print-commands/--print-specs)")
    ap.add_argument("--check", action="store_true",
                    help="headless: check the --config file the way the wizard's Review "
                         "step does, without the GUI, and print every problem (blocks a "
                         "build) and warning: keys the loader would drop, service names "
                         "that are not services, the per-domain services gate, the "
                         "identity allowlist, the field scope rules, the root image size "
                         "floor, and the preflight of THIS host (Docker, builder image, "
                         "disk, paths; --backend picks the backend). Exit 0 = nothing "
                         "blocks, 1 = problems, 2 = the file cannot be read; --json for "
                         "{ok, kind, images, problems, warnings}.")
    ap.add_argument("--backend", choices=["auto", "native", "docker"], default="auto",
                    help="build backend for --print-command (auto = host default)")
    ap.add_argument("--scan-hardware", action="store_true",
                    help="headless: probe THIS machine (CPU / GPUs / Wi-Fi / Bluetooth) and "
                         "print the recommended build settings — the exact core scan the "
                         "wizard's Hardware page runs (core/hw_scan.py). Human table by "
                         "default; --json for the stable machine-readable form.")
    ap.add_argument("--list-sessions", action="store_true",
                    help="headless: the recorded build-session history, one line per "
                         "session (id, date, roles, status, artifact count), newest "
                         "first — the wizard Sessions page's Previous-builds list "
                         "(core/build_sessions.py). --json for the stable row schema.")
    ap.add_argument("--show-session", metavar="ID",
                    help="headless: one session's full record (per-image outcomes, "
                         "workdir, log path). --json prints the persisted record plus "
                         "the derived stale/artifact_count hints.")
    ap.add_argument("--session-artifacts", metavar="ID",
                    help="headless: the artifact files under one session's workdir "
                         "(absolute paths, one per line; --json = workdir + relative "
                         "names).")
    ap.add_argument("--delete-session", metavar="ID",
                    help="headless: delete a session RECORD. REFUSES without --yes, "
                         "refuses an in-progress build, and never touches the artifact "
                         "tree unless --delete-artifacts is also given — the same "
                         "three-way guard as the GUI's delete affordance.")
    ap.add_argument("--yes", action="store_true",
                    help="with --delete-session: the required explicit confirmation.")
    # ── kernel reconfiguration (core/kernel_reconfig.py; x86 images) ────────
    ap.add_argument("--kernel-config", metavar="SESSION[:IMAGE]",
                    help="open menuconfig for a built x86 image's kernel IN THIS TERMINAL "
                         "(on a copy of the build's own .config), then print the change. "
                         "IMAGE defaults to the session's first x86 image.")
    ap.add_argument("--kernel-config-set", metavar="SESSION[:IMAGE]",
                    help="a scripted kernel config edit: scripts/config with "
                         "--kernel-config-args (e.g. \"--set-str LOCALVERSION -hmtest\")")
    ap.add_argument("--kernel-config-args", metavar="ARGS", default="",
                    help="with --kernel-config-set: the scripts/config arguments as ONE string, given with = "
                         "(--kernel-config-args=\"--set-str LOCALVERSION -hmtest\")")
    ap.add_argument("--kernel-config-diff", metavar="SESSION[:IMAGE]",
                    help="print the pending kernel config change, symbol by symbol")
    ap.add_argument("--kernel-config-apply", metavar="SESSION[:IMAGE]",
                    help="rebuild the kernel + modules from the pending edit, re-sign the "
                         "UKI with the key the build used and repackage the stage4, .img, "
                         "fs.tar and ISOs (streams; refuses in one sentence when it cannot)")
    ap.add_argument("--kernel-config-discard", metavar="SESSION[:IMAGE]",
                    help="drop the pending kernel config edit")
    ap.add_argument("--delete-artifacts", action="store_true",
                    help="with --delete-session: ALSO remove the session's "
                         "<out>/sessions/<id>/ artifact tree (guarded by the same "
                         "workdir shape-check as the GUI).")
    # ── the e2e ENVIRONMENT channel (Qt-free) ───────────────────────────────
    # The GUI chooser and the terminal must select an environment the SAME way,
    # or the Studio's idea of "kind" drifts from the harness's and a GUI run
    # silently drives the wrong mesh while the log says otherwise. So both go
    # through core/e2e_environments.plan(), and this verb is how a script (or a
    # Gherkin step) reads exactly what the GUI would spawn — argv, env, refusals
    # — without spawning anything.
    ap.add_argument("--e2e-plan", action="store_true",
                    help="print what an e2e run against --e2e-env would spawn "
                         "(argv + environment + refusals). Runs NOTHING.")
    ap.add_argument("--e2e-env", metavar="ID", default=None,
                    help="which mesh an e2e run drives: docker | kind | qemu "
                         "(default: docker, which is what an unset SNAP_ENV has "
                         "always meant). Used with --e2e-plan/--e2e-environments.")
    ap.add_argument("--e2e-boot", action="store_true",
                    help="with --e2e-plan: ask for the mesh to be BROUGHT UP too. "
                         "Always refused — printed so the refusal and the exact "
                         "command to type by hand are scriptable.")
    ap.add_argument("--e2e-environments", action="store_true",
                    help="print the e2e environment catalogue (the chooser's model).")
    ap.add_argument("--e2e-evidence-live", action="store_true",
                    help="with --e2e-evidence: read the manifest.jsonl APPEND LOG "
                         "instead of manifest.json. Use this while a run is still "
                         "going: manifest.json is rewritten at the end of every "
                         "feature spec file, so mid-run it is a truncated index "
                         "and good artefacts read as unindexed.")
    ap.add_argument("--e2e-evidence", metavar="RUN_DIR",
                    help="read a BDD run's evidence manifest and report it grouped "
                         "by environment and interface, with the index verified "
                         "against the disk BOTH ways. Accepts a run dir or a "
                         "report dir containing bdd-steps/.")
    ap.add_argument("--local-ai-status", action="store_true",
                    help="headless: what the local AI is doing - the Ollama server, the model "
                         "loaded, the queue, the drafts and the Studio's running builds (the "
                         "Studio window's Local AI bar as text). Exits 1 with the problem and "
                         "its fix when Ollama is not installed, not answering or has no model. "
                         "With --json: the same snapshot as JSON.")
    ap.add_argument("--local-ai-prompt", metavar="TEXT", default=None,
                    help="headless: ask the local model one question (loopback Ollama only) and "
                         "print the answer; exits 1 with a plain sentence when Ollama is down.")
    # ── the device catalog, from a terminal (Qt-free) ───────────────────────────
    # The same rows, words and selection gate as the wizard's device browser and the
    # text UI's arch -> family -> device browse (core/device_catalog.device_row).
    ap.add_argument("--list-devices", action="store_true",
                    help="headless: every device in the device catalog, arch -> family -> "
                         "device, with its status, the builder axes it selects and the "
                         "reason a refused row cannot be picked. Labelled for --mode "
                         "(default standalone). --json for the stable row schema.")
    ap.add_argument("--mode", choices=["standalone", "cloud", "mesh"], default="standalone",
                    help="with --list-devices: which build path the rows are labelled for "
                         "(a device with no image on that path is listed as refused).")
    ap.add_argument("--json", action="store_true",
                    help="with --check/--scan-hardware/--list-sessions/--show-session/"
                         "--session-artifacts/--local-ai-status/--list-devices: "
                         "machine-readable JSON on stdout.")
    # ── the Go-Live "Export to GitHub org" step, from a terminal (Qt-free) ──────
    # --org-export PLAN|APPLY with --domain/--org or --config, --rename-map, --out;
    # APPLY refuses without --apply. The engine is core/org_export.py.
    from .core.org_export import add_cli_arguments as _add_org_export_args
    _add_org_export_args(ap)
    # ── HugMesh tokens from a terminal (Qt-free) ────────────────────────────────
    # Everything after --mesh-token goes to core/mesh_token.py's CLI unchanged, so the
    # MSI's console twin can issue, show and trust tokens:
    #   hugmesh-studio-cli --mesh-token issue --mesh west --domain example.org ...
    ap.add_argument("--mesh-token", nargs=argparse.REMAINDER, metavar="ARGS", default=None,
                    help="issue / show / trust / issuer: run the HugMesh token CLI with the "
                         "rest of the command line (--mesh-token --help for its usage).")
    # ── the Domain CA keys step, from a terminal (Qt-free) ──────────────────────
    # Everything after --domain-ca goes to core/domain_ca_keys.py's CLI: the same
    # imports, refusals and go-live checklist the GUI page and the TUI screen show.
    ap.add_argument("--domain-ca", nargs=argparse.REMAINDER, metavar="ARGS", default=None,
                    help="check a domain's CA certificate/key files and print the go-live "
                         "checklist (--domain-ca --help for its usage).")
    # ── a domain's app settings, from a terminal (Qt-free): core/app_attributes.py ──
    ap.add_argument("--app-settings", nargs=argparse.REMAINDER, metavar="ARGS", default=None,
                    help="CONFIG DOMAIN [list | set APP KEY VALUE | reset APP KEY]: show or "
                         "change a domain's app settings in a saved file "
                         "(--app-settings --help for its usage).")
    # ── QEMU for Windows (WHPX), from a terminal (Qt-free) ───────────────────────
    # --qemu-windows ACTION [options]: the rest of the line goes to core/qemu_windows.py's
    # own parser, so the MSI's console twin reaches the same start()/stop() as the GUI.
    from .core.qemu_windows import add_cli_arguments as _add_qemu_windows_args
    _add_qemu_windows_args(ap)
    # ── Go-live against a target (this host or an emulated device), Qt-free ─────
    # --go-live-target VERB [options]: the rest of the line goes to core/golive_target.py.
    # After --go-live it is instead the device LABEL the wizard opens on
    # (``--go-live --go-live-target rpi5/pki``) — see the dispatch below.
    from .core.golive_target import add_cli_arguments as _add_golive_target_args
    _add_golive_target_args(ap)
    args = ap.parse_args(argv)
    _refuse_lone_modifiers(ap, args)

    _drop_remember_roles_without_peer_check(args)

    if args.mesh_token is not None:
        # Qt-free path: mesh_token imports core modules only, never a Qt binding.
        from .core.mesh_token import main as _mesh_token_main
        return _mesh_token_main(args.mesh_token)

    if args.domain_ca is not None:
        from .core.domain_ca_keys import cli_main as _domain_ca_main
        return _domain_ca_main(args.domain_ca)

    if args.app_settings is not None:
        from .core.app_attributes import cli_main as _app_settings_main
        return _app_settings_main(args.app_settings)

    if args.org_export:
        # Qt-free path: the same plan()/apply() the GUI step and the TUI step call,
        # printed as the same text. Runs only git and gh (through the engine's one
        # runner), never a Qt binding.
        from .core.org_export import run_cli as _run_org_export
        return _run_org_export(args, _generator_dir(args))

    go_live_label = ""
    if args.go_live_target is not None:
        if args.go_live:
            # `--go-live --go-live-target LABEL`: preselect, open the wizard below.
            go_live_label = go_live_target_label(args.go_live_target)
            if not go_live_label:
                print("error: --go-live --go-live-target needs a device LABEL "
                      "(e.g. rpi5/pki)", file=sys.stderr)
                return 2
        else:
            # Qt-free path: golive_target runs only ssh (never bash, never a Qt
            # binding), so it works from hugmesh-studio-cli.exe with no display.
            from .core.golive_target import run_studio_cli as _run_golive_target
            return _run_golive_target(args.go_live_target, _generator_dir(args))

    if args.qemu_windows is not None:
        # Qt-free path: runs only qemu-img / qemu-system-x86_64 (and taskkill), never a
        # Qt binding, so it works from hugmesh-studio-cli.exe with no display.
        from .core.qemu_windows import run_studio_cli as _run_qemu_windows
        return _run_qemu_windows(args.qemu_windows, _generator_dir(args))

    if args.login_agent:
        # Qt-free path: the loopback login agent is stdlib-only and blocks in
        # serve_forever(), so it must never touch a Qt binding or a display.
        from .core.local_login_agent import run as run_login_agent
        return run_login_agent(manifest_path=args.login_manifest, allow_dev_origins=args.dev)

    if args.self_check:
        # Qt-free path, run by the release workflow inside the built Flatpak.
        from .core import self_check
        return self_check.run_cli(_generator_dir(args), as_json=args.json)

    if args.desktop_options:
        from .core import desktop_cli
        return desktop_cli.options(as_json=args.json)

    if args.ai_help is not None:
        from .core import ai_help
        return ai_help.ask_cli(args.ai_help, args.ai_help_question or "", as_json=args.json)

    if args.ai_help_options:
        from .core import ai_help
        return ai_help.options(as_json=args.json)

    if args.software_search is not None:
        from .core import desktop_cli
        return desktop_cli.software(args.software_search, source=args.software_source or "all",
                                    as_json=args.json)

    if args.desktop_pretend:
        from .core import desktop_cli
        if not _generator_dir_or_say(_generator_dir(args)):
            return 2
        return desktop_cli.pretend(args.desktop_pretend, generator_dir=_generator_dir(args),
                                   image=args.image, as_json=args.json,
                                   apply_fixes=args.apply_portage_fixes,
                                   backend=None if args.backend == "auto" else args.backend)

    if args.check:
        # Qt-free path: the wizard's gates over a config nobody walked through the
        # wizard (core/config_check.py). Exit 0 clean, 1 problems, 2 no readable config.
        from .core import config_check
        if not args.config:
            print("error: --check needs --config FILE", file=sys.stderr)
            return 2
        if not _generator_dir_or_say(_generator_dir(args)):
            return 2
        return config_check.run_cli(
            args.config, _generator_dir(args),
            backend=None if args.backend == "auto" else args.backend, as_json=args.json)

    if args.print_command:
        # Qt-free path: core only — must work with no display and no Qt installed.
        from .core.build_driver import BuildDriver
        from .core.config import (
            ImageConfig,
            emit_note_once,
            resolve_installer_ui_default,
            resolve_platform_defaults,
        )
        # graphical stays False (default): this is the headless single-build command
        # channel — its sudo prefix is a literal `sudo ` the callers strip (test_headless
        # removeprefix, build-matrix check.sh ${cmdline#sudo }), never `sudo -A`/pkexec.
        if not _generator_dir_or_say(_generator_dir(args)):
            return 2
        driver = BuildDriver(_generator_dir(args))
        # still print a deterministic command on a host that can't build
        backend = print_backend(args.backend, driver.host.default_backend)
        _native_print_note(backend)
        try:
            # ImageConfig.load raises on a worklist envelope (explicit `schema` key) so
            # it can never silently degrade to a default config; the unaffiliated
            # conflicts / identity allowlist raise ValueError inside command_string. Both
            # surface as a clean non-zero exit with the reason on stderr (never argv).
            cfg = ImageConfig.load(args.config) if args.config else ImageConfig()
            # Resolve platform defaults on this fresh throwaway cfg BEFORE dispatch — the
            # single-build flat path bypasses worklist._materialize_one, so without this a
            # standalone frite/orangepi5/orangepizero2[w]/orangepizero3/orangepi3-lts with an unset flavor would print
            # `--flavor both` and build TWO ISOs the worker can't disambiguate (G2). Same
            # #337 resolver the materialize path uses; in-place mutation is safe here.
            resolve_platform_defaults(cfg)
            # Role-class twin of the above, same reason: this flat path bypasses
            # worklist._materialize_one, so without it a headless x86 node would print
            # `--installer-ui all` and pull an UNSATISFIABLE app-admin/calamares (the
            # desktop USE closure is ROLE_CLIENT-gated). The note goes to STDERR — stdout
            # here IS the argv channel and any extra byte corrupts every consumer.
            emit_note_once(resolve_installer_ui_default(cfg))
            print(driver.command_string(cfg, backend))
        except (ValueError, OSError) as exc:
            # ValueError: bad JSON / non-dict config / envelope-vs-flat mismatch /
            # unaffiliated-identity conflict. OSError: a missing or unreadable --config
            # path. Both are bad INPUT — exit 2 with a clean message rather than letting
            # a FileNotFoundError/TypeError escape as a traceback + exit 1.
            print(f"error: {exc}", file=sys.stderr)
            return 2
        return 0

    if args.print_commands:
        # Qt-free path: the worklist model is model-only (no Qt). Accepts BOTH shapes via
        # load_any — an envelope prints one command per materialized image; a flat config
        # prints its single command. --image selects one 0-based materialized index.
        from .core.build_driver import BuildDriver
        from .core.config import ImageConfig
        from .core.worklist import load_any, synthesize
        if not _generator_dir_or_say(_generator_dir(args)):
            return 2
        driver = BuildDriver(_generator_dir(args))
        backend = print_backend(args.backend, driver.host.default_backend)
        _native_print_note(backend)
        try:
            if args.config:
                base, wl = load_any(args.config)
            else:
                base, wl = ImageConfig(), None
            if wl is None:
                wl = synthesize(base)
            materialized = [cfg for _entry, cfg in wl.materialize()]
            if args.image is not None:
                if not -len(materialized) <= args.image < len(materialized):
                    print(f"error: --image {args.image} out of range "
                          f"(worklist has {len(materialized)} image(s))", file=sys.stderr)
                    return 2
                materialized = [materialized[args.image]]
            for cfg in materialized:
                print(driver.command_string(cfg, backend))
        except (ValueError, OSError) as exc:
            # ValueError: bad JSON / non-dict config / envelope-vs-flat mismatch /
            # unaffiliated-identity conflict. OSError: a missing or unreadable --config
            # path. Both are bad INPUT — exit 2 with a clean message rather than letting
            # a FileNotFoundError/TypeError escape as a traceback + exit 1.
            print(f"error: {exc}", file=sys.stderr)
            return 2
        return 0

    if args.print_specs:
        # The materialization BRIDGE (Qt-free, model only): expand a worklist envelope (or a
        # flat config) into the N flat, fully-resolved ImageConfig specs that
        # WorklistConfig.materialize() produces — the exact per-image spec the web
        # IMAGE_SPEC_JSON channel puts in a ConfigMap and build-image.sh feeds back through
        # --print-command. One JSON object per line (JSONL); SECRET fields are blanked
        # (to_dict(include_secrets=False)) because they ride a separate channel.
        import json
        from .core.config import ImageConfig
        from .core.worklist import load_any, synthesize
        try:
            if args.config:
                base, wl = load_any(args.config)
            else:
                base, wl = ImageConfig(), None
            if wl is None:
                wl = synthesize(base)
            materialized = [cfg for _entry, cfg in wl.materialize()]
            if args.image is not None:
                if not -len(materialized) <= args.image < len(materialized):
                    print(f"error: --image {args.image} out of range "
                          f"(worklist has {len(materialized)} image(s))", file=sys.stderr)
                    return 2
                materialized = [materialized[args.image]]
            for cfg in materialized:
                print(json.dumps(cfg.to_dict(), sort_keys=True))
        except (ValueError, OSError) as exc:
            # ValueError: bad JSON / non-dict config / envelope-vs-flat mismatch /
            # unaffiliated-identity conflict. OSError: a missing or unreadable --config
            # path. Both are bad INPUT — exit 2 with a clean message rather than letting
            # a FileNotFoundError/TypeError escape as a traceback + exit 1.
            print(f"error: {exc}", file=sys.stderr)
            return 2
        return 0

    if args.list_devices:
        # Qt-free: reads core/device-catalog.json and never edits it.
        from .core import device_catalog
        if args.json:
            import json
            print(json.dumps(device_catalog.list_devices_json(args.mode), indent=2))
        else:
            print("\n".join(device_catalog.list_devices_lines(args.mode)))
        return 0

    if args.e2e_environments:
        # Qt-free: the chooser's model as data, so a script and the combo box
        # can never disagree about which environments exist.
        import json
        from .core import e2e_environments as e2e_env
        rows = e2e_env.describe()
        if args.json:
            print(json.dumps(rows, sort_keys=True))
        else:
            for r in rows:
                print("%-7s %s" % (r["id"], r["label"]))
                print("        run  : make %s   (with %s=%s)"
                      % (r["makeTarget"], e2e_env.ENV_VAR, r["id"]))
                print("        pins : %s" % (", ".join(r["pins"]) or "<none>"))
                print("        start: %s" % r["startHint"])
        return 0

    if args.e2e_plan:
        # Qt-free: EXACTLY what the GUI chooser would hand the runner. Printing
        # it rather than running it is the whole point — this is the channel the
        # guard asserts on, so "the selected environment reaches the spawned
        # runner's argv/env" is a measurable claim instead of a comment.
        import json
        from .core import e2e_environments as e2e_env
        try:
            p = e2e_env.plan(args.e2e_env or e2e_env.DEFAULT_ENVIRONMENT,
                             boot=args.e2e_boot)
        except ValueError as exc:
            print("error: %s" % exc, file=sys.stderr)
            return 2
        if args.json:
            print(json.dumps(p.to_dict(), sort_keys=True))
        else:
            print("environment : %s" % p.environment)
            print("argv        : %s" % " ".join(p.argv))
            for k in sorted(p.env):
                print("env         : %s=%s" % (k, p.env[k]))
            print("runnable    : %s" % ("yes" if p.runnable else "NO"))
            for r in p.refusals:
                print("REFUSED     : %s" % r)
            print("start hint  : %s" % p.start_hint)
        return 0

    if args.e2e_evidence:
        # Qt-free: the SAME model the Studio's evidence browser renders, so the
        # terminal and the GUI can never show different numbers. Exits non-zero
        # when the index and the disk disagree — a manifest that lies is worse
        # than no manifest, because a reviewer counts the rows and believes them.
        import json
        from .core import e2e_evidence
        target = args.e2e_evidence
        dirs = [target] if os.path.isfile(os.path.join(target, "manifest.json")) \
            or os.path.isfile(os.path.join(target, "manifest.jsonl")) \
            else e2e_evidence.run_dirs(target)
        if not dirs:
            print("error: no evidence run directory under %s (looked for "
                  "manifest.json / bdd-steps/*/manifest.json)" % target,
                  file=sys.stderr)
            return 2
        bad = 0
        reports = []
        for d in dirs:
            man = e2e_evidence.load(d, prefer_jsonl=args.e2e_evidence_live)
            rep = e2e_evidence.report(man)
            reports.append(rep)
            if rep["problems"] or not rep["verification"]["ok"]:
                bad += 1
        if args.json:
            print(json.dumps(reports if len(reports) > 1 else reports[0],
                             sort_keys=True))
        else:
            for rep in reports:
                print("run %s  (%s)" % (rep["runId"] or "?", rep["root"]))
                print("  schema     : %s" % (rep["schema"] or "<none>"))
                print("  artefacts  : %d (%d from failed steps)"
                      % (rep["counts"]["rows"], rep["counts"]["failed"]))
                print("  by env     : %s" % rep["counts"]["byEnv"])
                print("  by iface   : %s" % rep["counts"]["byInterface"])
                print("  by kind    : %s" % rep["counts"]["byKind"])
                print("  index      : %s" % rep["verification"]["summary"])
                for m in rep["verification"]["missing"]:
                    print("  MISSING    : %s" % m)
                for o in rep["verification"]["orphans"]:
                    print("  ORPHAN     : %s" % o)
                for m in rep["verification"]["malformed"]:
                    print("  MALFORMED  : %s" % m)
                for pr in rep["problems"]:
                    print("  PROBLEM    : %s" % pr)
        return 1 if bad else 0

    if args.scan_hardware:
        # Qt-free path: the exact core probe the wizard's Hardware page runs
        # (core/hw_scan.py — subprocess/regex only), exposed so "generate an image
        # tuned to this machine" is scriptable, not GUI-only (#49).
        import json
        from .core import hw_scan
        s = hw_scan.scan()
        print(json.dumps(hw_scan.to_dict(s), sort_keys=True) if args.json
              else hw_scan.format_table(s))
        return 0

    if args.local_ai_status or args.local_ai_prompt is not None:
        # Qt-free path: the same snapshot and the same loopback-only prompt the Studio
        # window's Local AI bar and the terminal UI use (core/local_ai_status.py).
        import json
        from .core import local_ai_status as lai
        if args.local_ai_status:
            snap = lai.read_snapshot()
            print(json.dumps(snap.to_dict(), sort_keys=True) if args.json
                  else lai.format_status(snap))
            if not snap.ok:
                print(f"error: {snap.problem} {snap.fix} (see {snap.doc})", file=sys.stderr)
                return 1
            return 0
        if not args.local_ai_prompt.strip():
            # Same answer as ``local_ai_status prompt`` and the dock: an empty question is
            # not sent. Exit 2 is "bad input", the code the other flags use for it.
            print('usage: python -m hugmesh_studio --local-ai-prompt "question"',
                  file=sys.stderr)
            return 2
        # sys.stdout is None in the WINDOWED exe (hugmesh-studio.exe, console=False):
        # writing to it raised AttributeError on the first chunk. The console exe
        # (hugmesh-studio-cli.exe) has one; without it the answer has nowhere to go.
        if sys.stdout is None:
            return 2
        try:
            lai.send_prompt(args.local_ai_prompt, warn=True,   # the delete-commands warning
                            on_chunk=lambda c: (sys.stdout.write(c), sys.stdout.flush()))
        except lai.LocalAIError as exc:
            print(f"error: {exc}", file=sys.stderr)
            return 1
        print()
        return 0

    kc = [(v, getattr(args, f"kernel_config_{v}" if v != "edit" else "kernel_config"))
          for v in ("edit", "set", "diff", "apply", "discard")]
    kc = [(v, a) for v, a in kc if a]
    if kc:
        # Qt-free: every decision lives in core/kernel_reconfig.py, shared with the GUI
        # panel and the TUI.
        from .core import kernel_reconfig
        if len(kc) > 1:
            print("error: give one --kernel-config* action at a time", file=sys.stderr)
            return 2
        gen = _generator_dir(args)
        if not _generator_dir_or_say(gen):
            return 2
        verb, target = kc[0]
        return kernel_reconfig.cli(verb, target, gen,
                                   config_args=args.kernel_config_args)

    if args.list_sessions or args.show_session or args.session_artifacts \
            or args.delete_session:
        # Qt-free path: the build-session history (core/build_sessions.py — the same
        # records/guards the wizard Sessions page renders and the TUI drives; all the
        # listing/formatting lives in core so every front-end shows the same truth).
        import json
        from .core import build_sessions

        if args.list_sessions:
            sessions = build_sessions.load_all()
            if args.json:
                print(json.dumps([build_sessions.session_row(s) for s in sessions],
                                 sort_keys=True))
            else:
                for s in sessions:
                    print(build_sessions.format_session_line(s))
            return 0

        sid = args.show_session or args.session_artifacts or args.delete_session
        s = build_sessions.find(sid)
        if s is None:
            print(f"error: no build session {sid!r} under "
                  f"{build_sessions.sessions_dir()}", file=sys.stderr)
            return 2

        if args.show_session:
            print(json.dumps(build_sessions.session_detail(s), sort_keys=True)
                  if args.json else build_sessions.format_session_detail(s))
            return 0

        if args.session_artifacts:
            rel = build_sessions.artifact_paths(s)
            if args.json:
                print(json.dumps({"id": s.id, "workdir": s.workdir, "artifacts": rel},
                                 sort_keys=True))
            else:
                for r in rel:
                    print(os.path.join(s.workdir, r))
            return 0

        # --delete-session: refuse without the explicit --yes (a destructive verb must
        # never fire from a bare invocation), and let core's is_active guard refuse a
        # live build — exactly the GUI delete affordance's three-way guard.
        if not args.yes:
            print(f"error: --delete-session {s.id} refused: pass --yes to confirm "
                  "(add --delete-artifacts to also remove its artifact tree)",
                  file=sys.stderr)
            return 2
        if not build_sessions.delete(s, remove_artifacts=args.delete_artifacts):
            print(f"error: {build_sessions.not_deleted_reason(s)}", file=sys.stderr)
            return 1
        print(f"deleted session {s.id}"
              + (" (artifacts removed)" if args.delete_artifacts else " (record only)"))
        return 0

    if args.askpass or args.askpass_no_gui or args.askpass_gui:
        # The SUDO_ASKPASS helper: `sudo -A` execs this to obtain the password. Qt-free
        # core (core/askpass.py) acquires it and writes ONLY the password to stdout for
        # sudo to consume; a cancel/no-password returns non-zero so sudo ABORTS elevation
        # instead of the build running un-elevated (the #222 failure). The Qt dialog is
        # an explicit OPT-IN (--askpass-gui, what the driver's generated helper passes
        # for a GUI-launched build); --askpass / --askpass-no-gui (#221) never pop it,
        # and with no credential source and no TTY on stdin they fail fast rather than
        # hang a headless run. Every prompt and diagnostic goes to stderr, never the
        # password channel.
        from .core.askpass import run_askpass
        return run_askpass(argv, allow_gui=bool(args.askpass_gui and not args.askpass_no_gui))

    # GUI
    # First, before any window or build: remove the private key/password temp dirs a
    # killed Studio left in TMPDIR (their owner lock is free). A live Studio's dirs
    # hold their lock and are never touched.
    from .core import secret_files as _secret_files
    _secret_files.startup_sweep()
    from . import __version__, advanced_mode
    from .gui.qt import QtWidgets, BINDING  # noqa: N806
    from .gui.branding_icon import brand_icon
    app = QtWidgets.QApplication(sys.argv if argv is None else [sys.argv[0], *argv])
    app.setApplicationName("HugMesh Image Studio")
    # Brand identity: a title-bar/taskbar/alt-tab icon, a display name, a version and a
    # .desktop id (the last is what groups the icon correctly under Wayland). Without
    # these every window rendered the generic Python/Qt icon.
    app.setApplicationDisplayName("HugMesh Image Studio")
    app.setApplicationVersion(__version__)
    app.setWindowIcon(brand_icon())
    if hasattr(app, "setDesktopFileName"):
        app.setDesktopFileName("hugmesh-image-studio")
    if advanced_mode():
        # dev console line — expert-only now; it used to print on every launch.
        print(f"[studio] Qt binding: {BINDING}", file=sys.stderr)

    golive = None
    fleet = None

    # ── ASK 16: is a Studio already open? ────────────────────────────────────────
    # Detection is a socket handshake with the running process (core/instance.py), not
    # a pid-file guess — and every failure mode reads as "no instance", so a crashed
    # Studio can never lock the operator out of their own tool. Only the DEFAULT studio
    # launch coordinates: --tray/--stack-tray/--go-live/--fleet each name a specific
    # window the operator asked for by hand, and second-guessing that would be rude.
    from .core import instance
    from .gui import shell as shell_mod
    # --setup-pc shows its window BEFORE the handshake. The MSI's last page and the
    # RunOnce reopen after a restart pass it, and either can run while a Studio (or its
    # autostarted tray) is already open; after the handshake that launch would only ask
    # "already running?" and exit, and the window would never appear.
    if args.setup_pc:
        _offer_windows_setup(True)
    coordinates = not (args.tray or args.stack_tray or args.go_live or args.fleet)
    # Claim the endpoint ONLY on the coordinating launch. A --tray/--go-live/--fleet
    # process that grabbed it without draining commands would be a black hole: a later
    # default launch would detect "an instance is running" and send it a NEW-WINDOW
    # nobody reads.
    server = instance.InstanceServer() if coordinates else None
    primary = server.start() if server is not None else True
    if coordinates and not primary:
        if args.setup_pc:
            return 0        # the setup window was shown; the open Studio carries on
        # A live Studio answered. Ask, then have IT do the work — one process keeps
        # owning every build, which is what makes the tray's roster complete and what
        # "builds continue in the background" actually means.
        choice = shell_mod.ask_already_running()
        if choice == shell_mod.CHOICE_NEW_WINDOW:
            instance.send(instance.CMD_NEW_WINDOW)
        elif choice == shell_mod.CHOICE_RESET:
            instance.send(instance.CMD_RESET)
        return 0

    tray_only = args.tray or args.stack_tray
    # Before the checkout chooser and the first window: on Windows the Studio cannot
    # build anything without Docker Desktop, WSL2 and Git, and people who installed the
    # MSI could not install those by hand. A tray-only autostart never asks.
    if not tray_only and not args.setup_pc:
        _offer_windows_setup(False)
    # After the handshake, so a second DEFAULT launch is never asked. --go-live/--fleet
    # skip the handshake and still ask: their window runs the checkout's scripts and the
    # operator is right there. See _asks_for_the_checkout for the tray-only case.
    if _asks_for_the_checkout(tray_only,
                              QtWidgets.QSystemTrayIcon.isSystemTrayAvailable()):
        args.generator_dir = _choose_generator_dir(_generator_dir(args), QtWidgets)
    shell = shell_mod.StudioShell(
        _generator_dir(args),
        remember_roles_for_passwordless_login=args.remember_roles_for_passwordless_login,
        login_manifest_path=args.login_manifest,
        server=server)
    shell.install_quit_guard(app)

    def open_studio():
        # the launch window. The old code capped the Studio at ONE forever-window via a
        # `nonlocal wizard`; the shell can now mint as many as ask 16 needs.
        return shell.open_or_raise()

    def open_golive():
        nonlocal golive
        from .gui.pages.golive import GoLiveWizard
        if golive is None:
            golive = GoLiveWizard(_generator_dir(args), target=go_live_label or None)
        golive.show()
        golive.raise_()

    def open_fleet():
        nonlocal fleet
        from .gui.pages.fleet import FleetDialog
        if fleet is None:
            fleet = FleetDialog(_generator_dir(args))
        fleet.show()
        fleet.raise_()

    # --go-live/--fleet pick WHICH window the non-tray launch opens; the trays
    # are unaffected
    if args.go_live:
        open_main = open_golive
    elif args.fleet:
        open_main = open_fleet
    else:
        open_main = open_studio

    # --tray/--stack-tray each mean "only this one" in isolation; neither (default) or
    # both means "show everything relevant" — but ALWAYS as exactly ONE tray icon.
    # (The old code appended a MeshTray AND a StackTray on the default path, so the user
    # saw two indistinguishable navy-'S' icons; build_tray now yields a single icon whose
    # menu carries both sections.)
    show_mesh = args.tray or not tray_only
    show_stack = args.stack_tray or not tray_only
    tray = None
    if QtWidgets.QSystemTrayIcon.isSystemTrayAvailable():
        # ONE icon, now carrying the ask-16 "Running builds" submenu (each entry opens
        # a window for that build). The shell owns the wiring so the roster, the
        # windows and the build supervisor are the same three objects everywhere.
        tray = shell.install_tray(show_mesh=show_mesh, show_stack=show_stack,
                                  on_open_golive=open_golive)
        tray.show()
        app.setQuitOnLastWindowClosed(False)  # keep running in the tray

    if not tray_only:
        open_main()
    elif tray is None:
        print("[studio] no system tray available; opening the wizard instead", file=sys.stderr)
        open_main()

    # With no tray there is no other way back into the Studio, so closing the last
    # window should end the process — but ONLY once nothing is still building
    # (shell._sync_lifetime). Enabling it also turns Qt's quitOnLastWindowClosed off,
    # which is what stops a window close from quitting the app and cancelling the build.
    #
    # Scoped deliberately:
    #   * with a tray, the tray branch above already turned the flag off and the tray
    #     itself is the reason to stay, so autoquit would do nothing anyway;
    #   * --go-live/--fleet open a single-purpose window the shell does not track, so
    #     turning the flag off for them would leave an invisible process with nothing
    #     on screen and no way back. Their pre-existing quit-on-close is correct.
    if tray is None and open_main is open_studio:
        shell.enable_autoquit(True)
    return app.exec()


if __name__ == "__main__":
    raise SystemExit(main())
