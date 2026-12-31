"""BuildPage → "Review & Build" (slug "build"; design 3.12).

The page keeps every build knob (backend / env / output / artifact matrix / Secure Boot /
plumbing / the command + preflight panes) but no longer runs the build itself: the in-form
"Build now" button is gone, and this page shows NO Finish button at all — it is a Qt COMMIT
page (setCommitPage(True)), so Qt replaces Next with the Commit button. Leaving the page
commits a WorklistConfig and advances to the separate LaunchPage (ask 22), whose "Continue
the build" is what reaches the terminal ProgressPage and the WorklistDriver. Nothing is
dispatched here, which is why the Commit button reads "Continue" and not "Build".
Standalone/cloud commit a 1-entry worklist synthesized from the config so the driver /
progress / manifest code path has exactly one shape; mesh commits the WorklistPage's
selection.

The retired free-text extra-packages field is replaced by a "Packages…" button opening the
per-image :class:`~.packages_dialog.PackagesDialog` (mesh gets one per worklist row, in a
summary table). "Build builder image now" stays — it builds the Docker builder image, not an
OS image.

ONE WIDGET IDIOM PER KIND OF CONTROL (operator report, 2026-07-29: "there's a mixture of
sections in the build area that are dropdowns instead of buttons for the same kinds of
thing, organize this build page better"). The reported mixture was real: the Artifacts box
interleaved three '(builder default)/on/off' DROPDOWNS (root image / live ISO / rootfs tar)
among five CHECKBOX siblings answering the same kind of question ("do I get this
artifact?"), and Secure Boot was a fourth such dropdown. The page's rule, stated once and
applied everywhere:

* pick-one VALUE enumerations (backend engine, --env, installer front-end, --grow policy)
  are DROPDOWNS — they choose one named value among several, exactly what a combo is for
  (the grow combo stays editable: a size cap like "16G" types straight in);
* on/off build toggles are CHECKBOXES — two-state, always, with a DEFINITE default. The
  --flag/--no-flag pairs were tri-state until ask 13 ("cached iso, live iso, bundle,
  compress and resume should all be default on"): the square meant "leave the builder's
  default", and for every one of them that default is ON, so checked already said it —
  see _flag_check;
* actions (Packages… / Show command / Refresh preview / Build builder image now) are
  PUSH BUTTONS.

Related controls are grouped into the wizard's Collapsible sections (_widgets.collapsible
— the NetworkPage house pattern): Build execution / Mesh worklist / Image options /
Artifacts & build options / Secure Boot / Build plumbing. "Image options" and "Artifacts"
used to be two of those, which is what ask 13's "should include the artifacts as they're
the same thing side by side" is about — an option and the artifact it yields are now ONE
row, not two sections. Collapsing is PRESENTATION ONLY (see
_widgets.Collapsible): validatePage/_preview read widget VALUES, which a folded widget
keeps, and clear_unsupported keys on the capability table, never on visibility.
"""
from __future__ import annotations

import collections
import copy
import os


from ..qt import Qt, QtCore, QtWidgets, Signal
from .. import console
from ..styles import ERROR, muted
from ._scroll import scrollable
from ...core import ansi
from ...core import build_sessions
from ...core import cross_dracut
from ...core import flash_targets
from ...core import platform_info
from ...core import qemu_tests
from ...core import root_size_floor
from ...core import secret_files
from ...core import secureboot_keys
from ...core import image_tester, unpublished
from ...core import worklist as worklist_mod
from ...core.build_driver import BuildDriver
from ...core.config import (COMPRESS_LEVEL_CHOICES, COMPRESS_LEVEL_DEFAULT,
                            ENV_CHOICES, FLAVOR_MEDIA_PLATFORMS, ImageConfig,
                            UNAFFILIATED_ROLE, clamp_compress_level,
                            effective_installer_ui, field_default, field_in_scope,
                            image_class, resolve_installer_ui_default,
                            resolve_platform_defaults)
from ...core.worklist_driver import WorklistDriver
from ._device_table import DeviceTable
from ._gating import (clear_unsupported, gate_widgets, gate_widgets_role_class,
                      platform_supports, unsupported_note)
from ._widgets import _file_picker, _row, collapsible, hold_thread
from .packages_dialog import PackagesDialog

# mesh roles whose image carries a GPU stack (the summary "GPU" chip).
#: How much of a "Build builder image now" transcript the Review log keeps (its tail,
#: which holds the failure and the exit line); well under console.DEFAULT_MAX_BLOCKS.
_BUILDER_IMAGE_KEEP_LINES = 2000

_GPU_MESH_ROLES = ("backend-gpu", "edge-ai", "be+gpu", "edge_ai", "gpu-host")

# Why the Installer-UI combo is greyed on a headless node image. Two DIFFERENT true
# statements, because the resolver's rewrite is CONDITIONAL: it only replaces the
# calamares-triggering values (all/calamares). Claiming "pinned to CLI" for a node whose
# config already says "ncurses" would be a lie — ncurses needs no desktop USE closure and
# really is what gets built. The row is greyed for EVERY node either way (a node's
# front-end is a role consequence, not an interactive choice), but the stated reason must
# match what actually happens. core.config.effective_installer_ui is the single authority.
_INSTALLER_UI_REWRITTEN_REASON = (
    "Headless node images install unattended (CLI). The graphical Calamares front-end "
    "needs the desktop USE closure the builder only ships for client/standalone roles "
    "(ROLE_CLIENT), so a node image cannot build it — choose a client or standalone "
    "role to pick an installer front-end.")


def _installer_ui_reason(shown: str, rewritten: bool) -> str:
    """The greyed-combo tooltip for a node: why it shows `shown` and can't be changed."""
    if rewritten:
        return _INSTALLER_UI_REWRITTEN_REASON
    return (f"Node images do not choose an installer front-end interactively — the role "
            f"decides it. {shown!r} is already a headless front-end (it pulls no "
            f"Calamares), so the image is built with it as-is — choose a client or "
            f"standalone role to pick a different front-end.")


# ── Installer-ISO platform honesty (issue #233): greyed, never hidden ─────────────────
# The operator's ask, verbatim: "grey out installer iso option for unsupported (pi)".
# The row used to be HIDDEN off-x86 with the rest of the platform-gate map, which answers
# "why is there no installer ISO on my Pi build?" with silence. It is now always visible
# and GREYED where unsupported, with the reason on the row.
#
# The support matrix is read from the builders, not guessed: build-x86-host-stage4.sh is
# the ONLY builder that parses --installer-iso (a stage4 + install-x86.sh data ISO).
# build-rpi5-stage4.sh's installer ISO is a different flag with different semantics
# (--iso — the "Installer ISO for an UNencrypted image (rpi5)" row on this page).
# CORRECTED (second #233 pass): the note here used to say "the frite/jetson/orangepi*
# builders build no ISO at all", and repeated it to the operator in the tooltip. That is
# true of jetson ONLY. The other seven have no per-artifact ISO FLAG — which is all the
# gate can see — but they build live.iso AND installer.iso by default, chosen by
# --flavor (default "both"), which Studio itself emits. What the gate keys on is
# therefore the FLAG, never the capability; _installer_iso_note and the section hint
# both say that now instead of denying the artifacts exist.
# PLATFORM_FIELD_SUPPORT carries that matrix and is pinned to the real emission surface
# by tests/test_cli_args.py::test_platform_field_support_matches_emission, so
# platform_supports("installer_iso", ...) here can never drift from the builders.
def _installer_iso_note(platform: str) -> str:
    p = platform or "x86"
    if p == "rpi5":
        return ("Not available on the rpi5 builder: --installer-iso is an x86 flag. "
                "The Pi's installer ISO is the separate \"Installer ISO for an "
                "UNencrypted image (rpi5)\" row (--iso).")
    if p in FLAVOR_MEDIA_PLATFORMS:
        # HONESTY FIX (issue #233, second pass): the sentence this branch replaces —
        # "This platform's builder produces no installer ISO" — was FALSE on all seven
        # of these builders. They have no PER-ARTIFACT ISO flag, which is what the gate
        # keys on, but they build <prefix>.installer.iso by default: --flavor's default
        # is "both" (build-frite-stage4.sh:196), which sets BUILD_INSTALLER (:573) and
        # calls build_installer_iso() (:2557) — and Studio itself emits --flavor both
        # (core/config.py _frite_args &c.), so the old copy contradicted the very
        # command this wizard dispatches. Redirect to the control that really owns it,
        # exactly as the rpi5 branch above redirects to the --iso row: a tooltip, not a
        # second copy of the Flavor combo on this page (one owner per value).
        return (f"Not available on the {p} builder: --installer-iso is an x86 flag. "
                "This builder has no per-artifact ISO flags — its media is the "
                "\"Flavor\" dropdown on the \"Target machine & image type\" step "
                "(live | installer | both), whose default, both, already builds an "
                "installer medium (an .installer.iso, or on frite a raw "
                ".installer.img that u-boot can boot).")
    # jetson, and only jetson: build-jetson-stage4.sh contains no installer.iso at all.
    return (f"Not available on the {p} builder: only the x86 builder parses "
            "--installer-iso. This platform's builder produces no installer ISO.")


def _compress_note(platform: str) -> str:
    """The "→ artifact" caption for --compress — PER PLATFORM, because --compress does
    not mean one thing.

    The old caption said "every artifact above gains .xz", which is false on every
    builder. Enumerated from the scripts, COMPRESS_IMG has exactly two shapes:

      * x86 / rpi5 / jetson compress IMG_PATH and nothing else (build-x86-host-stage4.sh
        :6757, build-rpi5-stage4.sh:4654, build-jetson-stage4.sh:2414) — so on x86,
        where Root image, Live ISO, Installer ISO and Rootfs tar are all listed above
        this row, only the Root image is affected (fs.tar.xz is xz'd unconditionally by
        its own `xz -T0 -6` at x86:6743, with or without --compress);
      * the seven FLAVOR_MEDIA_PLATFORMS compress LIVE_PATH and INSTALLER_PATH and never
        an .img (build-frite-stage4.sh:2438 + :2547, and six byte-parallel siblings).

    The meaning INVERTS between the two families, so one static string cannot be true —
    hence a platform-aware caption, in the shape of _installer_iso_note above."""
    p = platform or "x86"
    if p in FLAVOR_MEDIA_PLATFORMS:
        return ("→ the live/installer ISOs gain .xz — this builder's --compress never "
                "touches the .img; smaller files, a long build tail (--compress)")
    return ("→ the .img gains .xz — the only artifact --compress touches on this "
            "builder; a smaller file, a long build tail (--compress)")


# Why the xz-preset row is greyed while Compress is unticked (issue #233).
_COMPRESS_OFF_REASON = ("Sets the preset --compress uses, which is unticked — nothing "
                        "will be xz'd. Tick Compress to choose a preset.")


# Why an ISO row is greyed while "Skip the ISO stage" is ticked (issue #233: skip-iso
# sits with the ISO rows and greys them).
_SKIP_ISO_REASON = ('"Skip the ISO stage" is ticked — no ISO artifacts will be built, '
                    "so this option has no effect. Untick it to choose ISO options.")

# Why a live-ISO sub-option is greyed while Live ISO is unticked (issue #233).
_LIVE_ISO_OFF_REASON = ("Modifies the Live ISO, which is unticked — no live.iso will "
                        "be built. Tick Live ISO to enable this option.")


# ── DEFINITE DEFAULTS: why the part-checked square is gone from this page too ─────────
# Ask 13, verbatim: "cached iso, live iso, bundle, compress and resume should all be
# default on and should include the artifacts as they're the same thing side by side".
# The first half is ask 1's complaint inverted — the operator wants these DEFINITELY
# checked, not part-checked — so the flag-pair boxes here became two-state alongside the
# NetworkPage service boxes, and the tri-state legend that explained the square went with
# them.
#
# UNSET READS AS CHECKED, and that is not a guess: every flag-pair on this page has a
# builder default of TRUE on every builder that parses it —
#   BUILD_IMG=true   build-x86-host-stage4.sh:293, build-rpi5-stage4.sh:209, build-jetson-stage4.sh:181
#   LIVE_ISO=true    build-x86-host-stage4.sh:298
#   BUILD_TAR=true   build-x86-host-stage4.sh:300, build-rpi5-stage4.sh:211
#   SECURE_BOOT=true build-x86-host-stage4.sh:571
# so "leave the builder's default" and "checked" were always the same PICTURE; the square
# only ever advertised a distinction in the argv, not in the image. Making it explicit
# adds --img/--live-iso/--tar/--secure-boot to the emitted command and changes nothing
# about what is built. tests/test_pages_build_sections.py pins that equivalence.
_FLAG_TIP = ("Two-state: checked = --flag, unchecked = --no-flag. There is no "
             "\"leave the builder's default\" state — the builder's default for this "
             "one is ON, which is what checked already means.")


# ── Build-execution field help (issue #231) ───────────────────────────────────────────
# Operator note, verbatim: "Build execution: add tooltips" (and #226's general ask,
# "names are not self-explanatory"). Four controls that decide HOW and WHERE the build
# runs, and not one of them said so on screen.
#
# HomePage's idiom (PR #237): module-level _*_HELP constants applied to the CONTROL and
# to its _row() wrapper, so hovering the LABEL answers the question too — the label is
# the part an operator reads before deciding to hover anything. Unlike HomePage these
# four need no post-gate re-assert: none of them is in this page's gate_widgets map, so
# nothing rewrites their tooltips after __init__.
#
# Rich text (<qt>) for the same reason self.img_size uses it (issue #232): a plain-text
# tooltip does not wrap, so a three-sentence one renders as a single ~1000px line that
# runs off a small screen. Every claim below is cited to the code that makes it true.

# platform_info.HostInfo.default_backend + .can_build_native (os == linux AND is_gentoo
# AND has_bash -> "native"; else "docker" if has_docker; else "none"). Root is NOT part
# of the choice — _backend() sends None for "auto" and the driver resolves it — but a
# native build DOES need root at dispatch: build_driver._elevation_prefix prepends
# sudo/pkexec, and preflight() blocks only when NEITHER helper exists (build_driver.py
# :695, the "no elevation helper" problem).
_BACKEND_HELP = (
    "<qt><p>How the builder script runs.</p>"
    "<p><b>auto</b> resolves against this host: <b>native</b> on a Gentoo Linux host "
    "with bash, <b>docker</b> wherever a Docker daemon is reachable, and nothing at "
    "all on a host with neither — the Welcome screen says so first.</p>"
    "<p><b>native</b> runs the script directly on this machine — fastest, but it "
    "builds a chroot, so it needs root. The Studio prepends sudo or pkexec itself "
    "(expect an authentication prompt); preflight blocks the build only when neither "
    "helper is installed.</p>"
    "<p><b>docker</b> runs the same script inside the builder image — works on any "
    "host with a reachable Docker daemon, Gentoo or not.</p></qt>")

# --env is BAKED: build-x86-host-stage4.sh:4466 writes it to /etc/hugmesh/env, and
# gate_env_apps() (:2918) prunes the baked ArgoCD app tree by it — prod drops the LAN
# wildcard-DNS app and pins release image tags, test drops the cloudflared go-live app.
# The builder's own prod banner (:2181) is the source for what prod expects from the
# KEYS USB. The env also decides optional services left at their default
# (_optional-services-lib.sh:478-482 falls through to ENV for anubis), and it gates the
# post-build device tests on this very page (_sync_qemu_device_tests_gate).
_ENV_HELP = (
    "<qt><p>Which stack environment the image BAKES. The value is written to "
    "<tt>/etc/hugmesh/env</tt> and decides which ArgoCD apps survive in the baked app "
    "tree — it is not a build-time-only switch.</p>"
    "<p><b>test</b> (the builder's default) is LAN-first: cluster wildcard DNS is "
    "authoritative for the <tt>.test</tt> domain, the cloudflared/ACME go-live app is "
    "pruned, and TLS stays on the internal cluster CA.</p>"
    "<p><b>prod</b> bakes the REAL public domain, keeps the go-live app, pins release "
    "image tags, and expects Cloudflare / OAuth / SMTP credentials from the KEYS USB.</p>"
    "<p>Two knock-on effects: an optional service left at its default follows the env "
    "(the Anubis proof-of-work shield ships on in prod, off in test), and the "
    "post-build QEMU device tests under Build plumbing are offered only with "
    "<b>test</b> — prod prunes the in-cluster test runner they assert against.</p></qt>")

# The builder's -w work dir: build_driver.py:348 passes the real path natively and :363
# passes /out for docker (the same dir, bind-mounted). Each DISPATCH overrides it with
# build_sessions.session_workdir() -> <out>/sessions/<id>/ (build.py
# _pending_session_workdir), which is the -w the command pane renders; node key-zips are
# written under it as keys-<entry id>/ (docs/STUDIO-WALKTHROUGH.md). Reachability and
# writability are BLOCKING preflight problems (worklist_driver.py:237/248).
_OUTDIR_HELP = (
    "<qt><p>Where this build's images, logs and key folders land — passed to the "
    "builder as its <tt>-w</tt> work directory (bind-mounted at <tt>/out</tt> on the "
    "docker backend).</p>"
    "<p>Each dispatch gets its own subfolder underneath: "
    "<tt>&lt;output directory&gt;/sessions/&lt;session id&gt;/</tt>. That is the "
    "<tt>-w</tt> path shown in the exact builder command further down, and node "
    "key-zips land inside it as <tt>keys-&lt;entry id&gt;/</tt>.</p>"
    "<p>The path has to be reachable and writable or Continue refuses — a previous "
    "native (sudo) build leaving root-owned directories behind is the usual cause.</p>"
    "</qt>")

# -j, passed on every backend (build_driver.py:348/363). The ARRIVING value comes from
# host_resources.default_jobs(): HUGMESH_BUILD_JOBS wins outright, else
# max(2, min(nproc, MemAvailable_GiB // 2)), else min(nproc, 8) when /proc/meminfo is
# unreadable at all — and that is native Windows/macOS ONLY, NOT WSL2: platform_info.py
# :15-16 makes WSL2 the supported way to run this Studio on Windows and it is a real
# Linux kernel, so it reads /proc/meminfo fine and takes the MEMORY branch. host_resources
# says so itself three times (:19, :52, :133, all "Windows/macOS"). Fresh configs ONLY,
# a loaded config keeps its saved "jobs".
# docs/STUDIO-WALKTHROUGH.md already promises the operator that this
# default "is derived from this host's cores and available memory, not a fixed number",
# so the tooltip is where that promise is actually kept. The docker memory cap is
# host_resources.build_memory_flag()/HUGMESH_BUILD_MEMORY (build_driver.py:144).
_JOBS_HELP = (
    "<qt><p>How many compile jobs run at once — passed to the builder as "
    "<tt>-j</tt>.</p>"
    "<p>The value you arrive on is derived from THIS host, not a fixed number: about "
    "<tt>max(2, min(cores, available GiB / 2))</tt>, i.e. roughly 2 GiB of headroom per "
    "job, falling back to <tt>min(cores, 8)</tt> where memory cannot be read at all "
    "(native Windows or macOS — not WSL2, which has a real <tt>/proc/meminfo</tt> and "
    "takes the memory rule). <tt>HUGMESH_BUILD_JOBS</tt> overrides it outright, and a "
    "config you load keeps the number it was saved with.</p>"
    "<p>Raising it costs CPU and a lot more RAM; lower it on a memory-tight host. "
    + ("The Windows Studio cannot read this PC's memory, so a docker build gets a "
       "container memory cap only when <tt>HUGMESH_BUILD_MEMORY</tt> sets one; Docker "
       "Desktop's own memory limit applies either way.</p></qt>" if os.name == "nt" else
       "On a Mac every build runs in the Linux VM of Docker Desktop, colima or "
       "OrbStack, so the memory that counts is that VM's (set in the runtime's own "
       "settings); a docker build gets a container cap only when "
       "<tt>HUGMESH_BUILD_MEMORY</tt> sets one.</p></qt>"
       if platform_info.host_kind() == "darwin" else
       "A docker build additionally runs under a container memory cap "
       "(<tt>HUGMESH_BUILD_MEMORY</tt>) that protects the host; a native build has no "
       "such ceiling.</p></qt>"))


def _flag_check(text):
    """A --flag / --no-flag pair as an ordinary two-state checkbox.

    Was ``_tri_check``. That existed to preserve one property — the builder's own default
    must round-trip — which is only worth a third state when the builder's default is
    something a two-state box cannot show. For all four boxes on this page it is not: the
    default is ON (see the block above), so checked says it exactly."""
    box = QtWidgets.QCheckBox(text)
    box.setChecked(True)
    box.setToolTip(_FLAG_TIP)
    return box


# The bundle-source choice (#521): combo index -> ImageConfig.bundle_source value.
_BUNDLE_DEFAULT, _BUNDLE_ON, _BUNDLE_OFF = 0, 1, 2
_BUNDLE_VALUES = ("", True, False)
_BUNDLE_SOURCE_TIP = (
    "Default lets the image type decide: on for a standalone image (it can rebuild "
    "itself), off for cloud and mesh images, and on a cluster node no flag at all, so "
    "the builder leaves the source out. On and Off say it either way.")


def _bundle_default_text(resolved):
    """The Default item's words, with what Default means for THIS image when known."""
    if resolved is None:
        return "Default"
    return "Default (on for this image)" if resolved else "Default (off for this image)"


def _set_flag(box, value):
    """Show a flag-pair config value. Only an explicit "off" unchecks — '' (never set),
    True and "on" all read as checked, because the builder's unset behaviour for every
    field using this helper is ON. ImageConfig._tri stays the single normalizer so bools
    from a loaded config resolve exactly as the emission resolves them."""
    box.setChecked(ImageConfig._tri(value) != "off")


def _flag_value(box):
    """Checkbox -> the config value. Always DEFINITE ('on' | 'off') — the wizard no longer
    has a way to say '' (leave unspecified), which is the whole of ask 13's first half.
    The config DOMAIN is unchanged, so a --config JSON or headless caller carrying '' is
    still accepted and still emits neither flag."""
    return "on" if box.isChecked() else "off"


def _compress_level_text(n: int) -> str:
    """One xz-preset combo entry. The three presets a reader needs a fact about carry
    it; the rest are the bare number, so the combo stays a number picker rather than a
    wall of prose. 9 is called out because it is what every builder hardcoded before
    --compress-level existed, so leaving it alone changes nothing about any build."""
    return {0: "0 — fastest, barely compressed",
            6: "6 — xz's own default",
            COMPRESS_LEVEL_DEFAULT: f"{COMPRESS_LEVEL_DEFAULT} — smallest, longest "
                                    "build tail (builder default)"}.get(n, str(n))


def _hint(text):
    """A small word-wrapped gray helper label (the page-clarity pattern used across the
    wizard — same as NetworkPage._hint)."""
    lab = QtWidgets.QLabel(text)
    lab.setWordWrap(True)
    lab.setStyleSheet("color: gray;")
    return lab


#: An ImageConfig field's declared default — ``core.config.field_default`` under this
#: module's historical name. Was a third byte-identical copy of the same four lines
#: until 2026-08-26 (see the note in network.py); the default-expansion rule must
#: compare against the dataclass's own truth, never literals restated in the GUI, and
#: that truth is now stated in exactly one place.
_field_default = field_default


def _picker_row(parent, line_edit, caption, file_filter="All files (*)", directory=False):
    """A line edit + Browse… button as one row widget, greyed as one unit per
    platform (the NetworkPage egress_row pattern)."""
    btn = _file_picker(parent, line_edit, caption, file_filter, directory=directory)
    w = QtWidgets.QWidget()
    h = QtWidgets.QHBoxLayout(w)
    h.setContentsMargins(0, 0, 0, 0)
    h.addWidget(line_edit, 1)
    h.addWidget(btn)
    return w


def hold_error_text(e: Exception, osname: str | None = None) -> str:
    """A refused hold's reason, with the path as the user would type it.

    str(OSError) embeds repr(filename), so on Windows every separator of the path read
    back doubled ('C:\\\\Users\\\\...'). There the message is rebuilt from strerror and
    the bare filename; a POSIX path has no backslashes, so Linux keeps str(e).
    ``osname`` is ``os.name`` unless a test passes another."""
    if ((osname or os.name) == "nt" and isinstance(e, OSError)
            and e.filename is not None and e.strerror):
        names = [str(e.filename)] + ([str(e.filename2)] if e.filename2 is not None else [])
        return f"{e.strerror}: " + " -> ".join(names)
    return str(e)


def blocked_reason(problems) -> str:
    """Why the Review page's Continue is greyed, in one line ("" = it is not).

    The first blocking problem verbatim, plus a count of the rest pointing at the
    Preflight pane at the bottom of the page, which lists every one of them."""
    problems = list(problems or ())
    if not problems:
        return ""
    text = f"Continue is disabled: {problems[0]}"
    if len(problems) > 1:
        text += f" (+{len(problems) - 1} more — see Preflight below)"
    return text


class _BuilderImageWorker(QtCore.QThread):
    """Runs BuildDriver.build_builder_image() off the GUI thread (mirrors the old
    _BuildWorker — the OS-image build itself now runs on ProgressPage's WorklistDriver)."""
    line = Signal(str)
    done = Signal(int)

    def __init__(self, driver):
        super().__init__()
        self.driver = driver

    def run(self):
        code = self.driver.build_builder_image(on_line=lambda s: self.line.emit(s))
        self.done.emit(code)


class _PreflightWorker(QtCore.QThread):
    """Runs the two BLOCKING docker probes off the GUI thread (the freeze fix): the
    aggregate WorklistDriver.preflight() (per-entry `docker image inspect`) and
    BuildDriver.builder_image_missing() (another `docker image inspect`). Both used to
    run on the Qt main event loop from BuildPage._preview(), stalling the wizard AND the
    shared-process tray for up to ~16s on a slow docker daemon. Carries a monotonically
    increasing req_id so the GUI slot can drop stale results from rapid config changes."""
    # (problems: list[str], image_missing: bool, req_id, warnings: list[str]) — warnings
    # ride LAST so pre-existing 3-arg callers/tests of the slot stay valid.
    done = Signal(object, bool, int, object)

    def __init__(self, generator_dir, worklist, host, backend, driver, req_id):
        super().__init__()
        self._generator_dir = generator_dir
        self._worklist = worklist
        self._host = host
        self._backend = backend
        self._driver = driver
        self._req_id = req_id

    def run(self):
        warnings: list[str] = []
        try:
            drv = WorklistDriver(self._generator_dir, self._worklist,
                                 host=self._host, backend=self._backend)
            problems = drv.preflight()
        except Exception as e:
            problems = [f"cannot assemble the build: {e}"]
        else:
            # advisory low-memory warnings (2026-07-15 freeze guard) — a PARALLEL
            # channel: rendered under the problems pane, never fed to _set_problems,
            # so the Build button never gates on one. A warning-channel failure must
            # never clobber the problems result — warnings just stay empty.
            try:
                warnings = drv.preflight_warnings()
            except Exception:
                warnings = []
        try:
            image_missing = self._driver.builder_image_missing(self._backend)
        except Exception:
            image_missing = False
        self.done.emit(problems, image_missing, self._req_id, warnings)


class BuildPage(QtWidgets.QWizardPage):
    def __init__(self, wiz):
        super().__init__()
        self.wiz = wiz
        # ASK 22 — "Simplify the review screen and make the build screen separate". The
        # page is REVIEW now, nothing else: it no longer promises "Build" in its title or
        # on its button, because leaving it no longer starts anything — it lands on the
        # separate LaunchPage, whose Continue is what dispatches. What it gained is a
        # plain-language SUMMARY at the top (see _refresh_summary): the answer to "what
        # will this produce" used to be available only by reading a 500-character argv in
        # the Command pane, which is exactly the thing an operator should not have to
        # parse to sanity-check a build.
        self.setTitle("Review")
        self.setSubTitle("Check what will be built. Nothing starts here — the next "
                         "screen has the Continue button.")
        # commit page: leaving it commits the worklist (design 3.12/3.13). Back is
        # disabled from here on, which is WHY the launch screen offers an explicit
        # "back to the main menu" instead.
        self.setCommitPage(True)
        try:
            self.wiz.setButtonText(QtWidgets.QWizard.WizardButton.CommitButton, "Continue")
        except Exception:
            pass
        self._problems: list[str] = []
        # ask 21: whether THIS host can satisfy the ARM cross-dracut preflight an
        # encrypted root drags in. Sampled once per page visit (initializePage) and
        # cached, so review_summary() stays the pure, probe-free function its docstring
        # promises — the summary is recomputed on every widget change.
        self._cross_dracut_ready = False
        # mesh run state (populated in initializePage when mode == mesh)
        self._wl_driver: WorklistDriver | None = None
        self._materialized: list = []
        # the keys-USB dir last written through the keys_usb field by a device-table
        # assignment (so un-assigning never clobbers a hand-typed path)
        self._assigned_keys_dir = ""

        lay = scrollable(self)

        # ── GUI-15: WHY Continue is greyed, above the fold ─────────────────────────
        # A blocking preflight problem used to surface ONLY in the monospace log pane
        # at the very bottom of an ~1800px scroll page, while the summary below still
        # read like a normal build: the operator saw a dead Continue and no reason. This
        # line names the first problem at the top (the rest stay in the bottom pane,
        # counted here) and is the Continue button's tooltip too — both are written by
        # _set_problems, the one place every blocking path funnels through, and hidden
        # (zero height) whenever nothing blocks. Plain text: a problem interpolates
        # paths and user input, which must render as themselves.
        self.blocked_note = QtWidgets.QLabel("")
        self.blocked_note.setWordWrap(True)
        self.blocked_note.setTextFormat(Qt.TextFormat.PlainText)
        self.blocked_note.setStyleSheet(f"color: {ERROR}; font-weight: bold;")
        self.blocked_note.setVisible(False)
        lay.addWidget(self.blocked_note)

        # ── ASK 22: the summary — the review, in one block, above the knobs ────────
        # Plain text (it interpolates an output PATH and entry ids, which must render as
        # themselves) and refreshed by _preview(), so it always describes the config the
        # command pane below it was just rendered from.
        self.summary = QtWidgets.QLabel("")
        self.summary.setWordWrap(True)
        self.summary.setTextFormat(Qt.TextFormat.PlainText)
        lay.addWidget(self.summary)

        # ── section: Build execution — HOW and WHERE the build runs (backend engine,
        # stack env, output dir, parallelism). Each Collapsible carries the section
        # title, so the group boxes underneath are untitled — the NetworkPage pattern.
        # Backend / env are pick-one VALUE enumerations, so they stay DROPDOWNS (the
        # page's idiom rule, module docstring): a radio row per engine would spend a
        # line per value on choices that are almost never touched.
        self.exec_box = QtWidgets.QGroupBox("")
        ex = QtWidgets.QVBoxLayout(self.exec_box)
        # ISSUE #231: every control in this section carries its help on BOTH the widget
        # and its _row() wrapper, so hovering the LABEL works too (the HomePage idiom).
        # The row wrappers are kept as attributes only where a later gate touches them;
        # these four are ungated, so the tooltip set here is the one that survives.
        self.backend = QtWidgets.QComboBox()
        # No "native" on Windows or macOS: it is sudo + bash + a Gentoo chroot, and
        # both have a sudo (Windows 11's sudo.exe) that let the elevation preflight
        # pass before the build failed.
        self.backend.addItems(["auto", "docker"] if platform_info.builds_in_docker_vm()
                              else ["auto", "native", "docker"])
        self.backend.setToolTip(_BACKEND_HELP)
        backend_row = _row("Backend", self.backend)
        backend_row.setToolTip(_BACKEND_HELP)
        ex.addWidget(backend_row)
        # --env: which stack environment the image bakes (every builder parses it)
        self.env = QtWidgets.QComboBox()
        self.env.addItems(list(ENV_CHOICES))
        self.env.setToolTip(_ENV_HELP)
        env_row = _row("Environment (--env)", self.env)
        env_row.setToolTip(_ENV_HELP)
        ex.addWidget(env_row)
        # ISSUE #231 rename: "Output dir" -> "Output directory", the spelling the rest of
        # the Studio already uses in operator-facing text (worklist_driver.py:237/248
        # "Output directory is unreachable/is not writable", fleet.py's own file-dialog
        # caption). Display strings ONLY — ImageConfig.output_dir is a persisted JSON key,
        # self.outdir is read by tests and _preview, and the builder flag stays -w.
        # Sentence case, not Title Case: #231's first bullet is "Review page text is good
        # (keep)", and every other label on this page is sentence-cased. A page-wide
        # recase belongs to #226, all at once — half-cased would be worse than either.
        self.outdir = QtWidgets.QLineEdit()
        obtn = _file_picker(self, self.outdir, "Output directory", directory=True)
        w = QtWidgets.QWidget(); h = QtWidgets.QHBoxLayout(w); h.setContentsMargins(0, 0, 0, 0)
        h.addWidget(self.outdir, 1); h.addWidget(obtn)
        self.outdir.setToolTip(_OUTDIR_HELP)
        outdir_row = _row("Output directory", w)
        outdir_row.setToolTip(_OUTDIR_HELP)
        ex.addWidget(outdir_row)
        self.jobs = QtWidgets.QSpinBox(); self.jobs.setRange(1, 256); self.jobs.setValue(8)
        self.jobs.setToolTip(_JOBS_HELP)
        jobs_row = _row("Parallel jobs", self.jobs)
        jobs_row.setToolTip(_JOBS_HELP)
        ex.addWidget(jobs_row)
        # Expanded and never auto-folded: backend/outdir are the first things preflight
        # problems point at, so they must be on screen when the page loads.
        self.exec_section = collapsible("Build execution", self.exec_box)
        lay.addWidget(self.exec_section)

        # ── mesh worklist summary (design 3.12) — one row per image with per-entry
        # Packages…/Show command and the node key-zip opt-out. Shown only in mesh: the
        # SECTION is mode-gated alongside the group in initializePage (the NetworkPage
        # tailnet pattern — hiding only the content would leave an orphan header).
        self.worklist_group = QtWidgets.QGroupBox("")
        wg = QtWidgets.QVBoxLayout(self.worklist_group)
        self.worklist_table = QtWidgets.QTableWidget(0, 4)
        self.worklist_table.setHorizontalHeaderLabels(["Image", "Facts", "", ""])
        self.worklist_table.horizontalHeader().setStretchLastSection(False)
        self.worklist_table.verticalHeader().setVisible(False)
        self.worklist_table.setEditTriggers(QtWidgets.QAbstractItemView.EditTrigger.NoEditTriggers)
        wg.addWidget(self.worklist_table)
        # A row's argv lands HERE, three pixels under the button that asked for it —
        # not in the page-wide "Exact builder command" pane a thousand pixels below.
        # That remote pane is what made the old Preview button read as "it just scrolls
        # the window": the only way to make a write that far away observable was to
        # expand a folded section and move the viewport, which is a side effect the
        # operator never asked for. Adjacency needs no scroll, no fold change and — the
        # rule this page must not break — no dialog: a QDialog/QMessageBox raised from a
        # clicked() handler hangs the headless suite.
        self.wl_cmd_caption = QtWidgets.QLabel("")
        self.wl_cmd_caption.setWordWrap(True)
        self.wl_cmd_caption.setVisible(False)
        wg.addWidget(self.wl_cmd_caption)
        self.wl_cmd = console.attach(QtWidgets.QPlainTextEdit())
        self.wl_cmd.setReadOnly(True)
        self.wl_cmd.setMaximumHeight(120)
        self.wl_cmd.setVisible(False)
        wg.addWidget(self.wl_cmd)
        self.gen_keys = QtWidgets.QCheckBox(
            "Generate node key-zips after each successful node build (mesh)")
        self.gen_keys.setChecked(True)
        wg.addWidget(self.gen_keys)
        # core/image_tester.py: optional, test builds only (preflight says why it refuses)
        self.test_admin_name = QtWidgets.QLineEdit()
        self.test_admin_name.setPlaceholderText("optional: account name")
        self.test_admin_name.setAccessibleName("Test administrator account name")
        self.test_admin_name.setMaximumWidth(220)
        self.test_admin_key = QtWidgets.QLineEdit()
        self.test_admin_key.setPlaceholderText("its SSH public key file (.pub)")
        self.test_admin_key.setAccessibleName("Test administrator public key file")
        tr = QtWidgets.QHBoxLayout()
        tr.addWidget(QtWidgets.QLabel(image_tester.LABEL + ":"))
        tr.addWidget(self.test_admin_name)
        tr.addWidget(self.test_admin_key, 1)
        for w in (self.test_admin_name, self.test_admin_key):
            w.setToolTip(image_tester.WHY)
        wg.addLayout(tr)
        self.worklist_section = collapsible("Mesh worklist", self.worklist_group)
        # The qualifier the title used to carry as an em-dash tail. A section header is a
        # LABEL, not a sentence; the explanation belongs where a reader goes looking for
        # one, which is the header's own hover.
        self.worklist_section.toggle.setToolTip(
            "One row per image this build produces, with per-image Packages and "
            "command controls.")
        lay.addWidget(self.worklist_section)

        # ── section: Image options — WHAT the image contains / how it is stamped
        # (installer front-end, root size, packages, the x86 ISO finish knobs, grow
        # policy, version stamps). These sat LOOSE on the page — six bare checkboxes
        # and five bare rows between the boxed groups, which is the "flat wall" half
        # of the operator's organize-this-better report.
        self.image_box = QtWidgets.QGroupBox("")
        im = QtWidgets.QVBoxLayout(self.image_box)
        self.installer_ui = QtWidgets.QComboBox()
        self.installer_ui.addItems(["all", "cli", "ncurses", "calamares"])
        # Keep the ROW (label + combo): the role-class gate below greys the label with
        # its widget — gating the bare combo would strand a live "Installer UI" label
        # beside a dead control.
        self.installer_ui_row = _row("Installer UI", self.installer_ui)
        im.addWidget(self.installer_ui_row)
        # --img-size MiB: every builder parses it; 0 = "(role default)" emits nothing
        # (the builders size the compact root per role/desktop payload themselves).
        self.img_size = QtWidgets.QSpinBox()
        self.img_size.setRange(0, 1 << 20)
        self.img_size.setSuffix(" MiB")
        self.img_size.setSpecialValueText("(role default)")
        # RICH TEXT ON PURPOSE (issue #232): a plain-text tooltip renders as ONE line —
        # this one ran ~1000px wide and off small screens. Qt word-wraps rich-text
        # tooltips at a readable width, so the <qt> wrapper + paragraphs ARE the fix.
        self.img_size.setToolTip(
            "<qt><p>Compact ext4 root size baked into the .img. It is a floor, not "
            "the final size: growroot expands the root to the disk on first boot.</p>"
            "<p>0 = “(role default)”: the builder sizes the root from its "
            "measured role payload — x86 thin desktop 16384, full 24576, capable "
            "51200; nodes 14336/20480; ARM installers 2048–9216 MiB.</p>"
            "<p>An explicit size below the role's floor is refused on Build — the "
            "builder would abort in the .img pre-flight only after the full "
            "emerge.</p></qt>")
        im.addWidget(_row("Root image size", self.img_size))
        # inline (NEVER a modal QMessageBox: validatePage runs headless in tests and
        # a modal would hang them) — set by validatePage when the size is undersized.
        self.img_size_err = QtWidgets.QLabel("")
        self.img_size_err.setWordWrap(True)
        self.img_size_err.setStyleSheet("color: #c62828;")
        self.img_size_err.setVisible(False)
        im.addWidget(self.img_size_err)
        # single-image Packages… (standalone/cloud) — replaces the retired free-text
        # extra-packages field with the per-image tri-tier dialog. An ACTION, so a
        # push button (idiom rule). The whole ROW is mode-gated in initializePage:
        # gating only the button used to leave an orphan "Packages" label in mesh.
        self.packages_btn = QtWidgets.QPushButton("Packages…")
        self.packages_btn.clicked.connect(self._open_packages_single)
        self.packages_row = _row("Packages", self.packages_btn)
        im.addWidget(self.packages_row)
        # --grow fill|none|<size> first-boot root-growth policy (G25): a dropdown by
        # the idiom rule (named values fill/none), kept EDITABLE so a size cap ("16G",
        # "50%") types straight in; "" leaves the builder default.
        self.grow = QtWidgets.QComboBox()
        self.grow.setEditable(True)
        self.grow.addItems(["", "fill", "none"])
        self.grow.lineEdit().setPlaceholderText("fill | none | <size e.g. 16G, 50%>  (empty = builder default)")
        im.addWidget(_row("First-boot root growth (--grow)", self.grow))
        # image stamps (G30): -v/--version is all-platform; --release-tag is the tag an
        # ENV=prod build pins first-party :dev images to (x86, rpi5, Orange Pi node roles)
        self.version = QtWidgets.QLineEdit()
        self.version.setPlaceholderText("-v/--version image stamp (empty = builder default)")
        self.release_tag = QtWidgets.QLineEdit()
        self.release_tag.setPlaceholderText("--release-tag: ENV=prod image pin, a published tag e.g. 0.5.0-beta.1 (required for ENV=prod)")
        im.addWidget(_row("Version stamp", self.version))
        # the ROW is what gets gated (label + field as one unit): hiding only the line
        # edit left a bare "Release tag" label on every builder that takes no tag.
        self.release_tag_row = _row("Release tag", self.release_tag)
        im.addWidget(self.release_tag_row)
        # issue #232 "explain defaults": what each field does when left alone, in one
        # visible place — values read from the builders (INSTALLER_UI resolution
        # build-x86-host-stage4.sh:1903; GROW_POLICY="fill" x86:296 / rpi5:213;
        # REL_VERSION x86:89), not restated guesses.
        self.image_defaults_hint = _hint(
            "Left at their defaults: Installer UI \"all\" bakes every installer "
            "front-end (CLI, ncurses, Calamares) into an x86 installer ISO; Root "
            "image size \"(role default)\" lets the builder size the root from its "
            "measured role payload; an empty growth policy is the builder's "
            "\"fill\" (the root grows to fill the disk on first boot); an empty "
            "Version stamp uses the builder's pinned release version. Release tag "
            "has no default: an ENV=prod build refuses to start without one.")
        im.addWidget(self.image_defaults_hint)
        # Expanded and never auto-folded: it carries the per-mode musts (the Packages…
        # entry point, the installer-UI honesty combo) and the unaffiliated bundle note.
        self.image_section = collapsible("Image options", self.image_box)
        lay.addWidget(self.image_section)

        # ── section: Artifacts & build options ────────────────────────────────────────
        # ASK 13's second half, verbatim: the artifact options "should include the
        # artifacts as they're the same thing side by side".
        #
        # They were two sections. "Image options" held cached / live-toram / bundle-source
        # / compress / resume; "Artifacts" held the .img / .iso / .tar toggles those five
        # options act ON. So "Cached ISO" lived in one box and "Live ISO" — the ISO it
        # caches into — lived in another, and the operator had to hold the pairing in
        # their head. They are now ONE section of rows, each row saying the option and the
        # artifact it yields side by side, with the two live-ISO modifiers indented under
        # the Live ISO row they modify.
        #
        # The right-hand column is not decoration: it is where "does turning this on change
        # what I get?" gets answered on screen. Ask 13 names five options, and they do NOT
        # divide the way a first reading suggests — transcribed from the builders rather
        # than assumed, because getting this wrong means quietly changing what a build
        # produces while claiming to have changed a checkbox:
        #
        #   cached    ISO_CACHED=false   (build-x86-host-stage4.sh:470)  -> CHANGES the
        #             build. Embeds the binpkg cache + distfiles in the live ISO: a
        #             materially larger ISO that can rebuild offline.
        #   compress  COMPRESS_IMG=false (x86:242, rpi5:186, jetson:165) -> CHANGES the
        #             build. xz over the artifacts THIS builder compresses (the .img on
        #             x86/rpi5/jetson, the live + installer ISOs on the seven flavor
        #             builders — see _compress_note), at preset --compress-level
        #             (default 9); a long build tail.
        #   resume    RESUME=false       (x86:207, rpi5:174, jetson:156) -> CHANGES the
        #             build. Reuses the previous sysroot instead of wiping it.
        #   live_iso  LIVE_ISO=true      (x86:243)                       -> no change.
        #             The box now emits --live-iso explicitly where it used to emit
        #             nothing; the builder was already doing it.
        #   bundle_source                                                -> no change BY
        #             THIS LANE. Since #521 it is a three-way choice (Default / On / Off):
        #             Default is on for a standalone image and off otherwise, and on a
        #             cluster NODE it emits no flag, so the builder's own default
        #             (BUNDLE_SOURCE="" -> standalone?true:false) picks false there.
        #
        # So three of the five genuinely change output and two do not. That distinction was
        # not visible anywhere before; it is now a caption beside each box, and
        # tests/test_pages_build.py::test_ask13_defaults_that_change_the_build_are_the_
        # single_flags pins it.
        art = QtWidgets.QGroupBox("")
        arl = QtWidgets.QVBoxLayout(art)
        self.artifacts_box = art
        # issue #233 "rewrite the explainer text": say concretely what the section is
        # and how the gating reads, in the page's plain voice.
        # SECOND-PASS FIX: the first rewrite's second sentence said "Rows this
        # platform's builder cannot make are hidden or greyed", which the gate does not
        # deliver — it keys on whether the builder parses that row's FLAG, not on what
        # the builder can produce. frite/orangepi HIDE the Live ISO row (live_iso is
        # _X86 in PLATFORM_FIELD_SUPPORT) while building <prefix>.live.iso by default
        # under --flavor both, so the rule as written asserted something false about
        # seven platforms. It now says what the gate actually does, and says out loud
        # that a hidden row is not a missing artifact.
        self.artifacts_hint = _hint(
            "Each row is one build option and the file it produces in the output "
            "directory — ticked means the build produces that file. Rows whose flag "
            "this platform's builder does not parse are hidden or greyed; a greyed "
            "row's tooltip names the reason. A hidden row is not a missing artifact: "
            "some builders choose their media with one Flavor setting instead of a "
            "flag per file.")
        arl.addWidget(self.artifacts_hint)
        grid = QtWidgets.QGridLayout()
        grid.setColumnStretch(0, 1)
        grid.setHorizontalSpacing(18)
        self.artifact_labels: dict[str, QtWidgets.QLabel] = {}

        def _art_row(box, artifact, key, indent=False):
            """One [checkbox] ── [→ artifact] row. `key` names it for the tests and for
            the per-platform gate, which drives the WHOLE row (a live checkbox beside a
            greyed artifact caption would be the orphan-caption bug the NetworkPage egress
            section already paid for)."""
            row = grid.rowCount()
            if indent:
                box.setStyleSheet("margin-left: 18px;")
            grid.addWidget(box, row, 0)
            lab = QtWidgets.QLabel(artifact)
            lab.setWordWrap(True)
            lab.setStyleSheet("color: gray;")
            self.artifact_labels[key] = lab
            grid.addWidget(lab, row, 1)
            return box

        self.build_img = _art_row(
            _flag_check("Root image"), "→ <brand>.img — the flashable raw disk image "
            "(--img / --no-img)", "build_img")
        self.live_iso = _art_row(
            _flag_check("Live ISO"), "→ live.iso — self-booting live squashfs "
            "(--live-iso / --no-live-iso)", "live_iso")
        # The two live-ISO modifiers, indented under the artifact they modify. Both were
        # in the OTHER section, one scroll away from the ISO they are about.
        self.cached = _art_row(
            QtWidgets.QCheckBox("…with the binpkg cache and distfiles embedded"),
            "→ a much larger live.iso that can rebuild images offline (--cached; "
            "unticked emits --uncached)", "cached", indent=True)
        self.live_toram = _art_row(
            QtWidgets.QCheckBox('…with a "Copy to RAM (removable)" boot entry'),
            "→ an extra entry in that ISO's boot menu (--live-toram)", "live_toram",
            indent=True)
        self.installer_iso = _art_row(
            QtWidgets.QCheckBox("Installer ISO"),
            "→ installer.iso — the stage4 archive plus install-x86.sh, for writing "
            "the system to a disk (--installer-iso; x86)", "installer_iso")
        self.build_iso = _art_row(
            QtWidgets.QCheckBox("Installer ISO for an UNencrypted image (rpi5)"),
            "→ a bootable installer ISO (--iso; together with Root image the "
            "builder runs --both)", "build_iso")
        self.sd_only = _art_row(
            QtWidgets.QCheckBox("SD-card image only (rpi5)"),
            "→ the SD image and nothing else (--sd-only)", "sd_only")
        # issue #233: skip-iso LIVES WITH the ISO rows it turns off (it sat two rows
        # from the bottom, a scroll away from the options it negates) and greys them
        # while ticked — see _sync_iso_options.
        self.skip_iso = _art_row(
            QtWidgets.QCheckBox("Skip the ISO stage"),
            "→ no ISO artifacts at all — greys the ISO rows above (--skip-iso)",
            "skip_iso")
        self.build_tar = _art_row(
            _flag_check("Rootfs tar"), "→ fs.tar.xz — the mounted-filesystem tarball "
            "(--tar / --no-tar)", "build_tar")
        # A three-way choice (#521, operator decision A, the anubis pattern): Default lets
        # the image type decide (on for a standalone image, off otherwise, and on a
        # cluster node no flag at all), On and Off are explicit. A two-state box had no
        # way to say "nobody chose", so it always emitted a flag.
        self.bundle_source_row = QtWidgets.QWidget()
        _bs_lay = QtWidgets.QHBoxLayout(self.bundle_source_row)
        _bs_lay.setContentsMargins(0, 0, 0, 0)
        _bs_lab = QtWidgets.QLabel("Bundle the generator source into the image")
        self.bundle_source = QtWidgets.QComboBox()
        self.bundle_source.addItems([_bundle_default_text(None), "On", "Off"])
        self.bundle_source.setToolTip(_BUNDLE_SOURCE_TIP)
        _bs_lab.setBuddy(self.bundle_source)
        _bs_lay.addWidget(_bs_lab)
        _bs_lay.addWidget(self.bundle_source)
        _bs_lay.addStretch(1)
        _art_row(
            self.bundle_source_row,
            "→ the generator tree + /usr/sbin/hugmesh-regenerate INSIDE every artifact "
            "— a self-hosting image (--bundle-source / --no-bundle-source)", "bundle_source")
        # shown INSTEAD of an enabled checkbox when the unaffiliated role is selected
        self.bundle_note = QtWidgets.QLabel(
            "Source bundling does not apply — unaffiliated build (bundling the HugMesh "
            "generator source is a builder hard-conflict; the role presets it off).")
        self.bundle_note.setWordWrap(True)
        self.bundle_note.setStyleSheet("color: #a65d00;")
        self.bundle_note.setVisible(False)
        # The label no longer hardcodes "xz -9": the preset is a control of its own
        # now (the row below), so a fixed level in the label would go stale the moment
        # it is changed. The caption is PLATFORM-AWARE (_compress_note) and is refreshed
        # per visit in initializePage — --compress compresses the .img on x86/rpi5/
        # jetson and the ISOs on the seven flavor builders, so no one string is true.
        self.compress = _art_row(
            QtWidgets.QCheckBox("Compress the finished artifacts (xz)"),
            _compress_note("x86"), "compress")
        # issue #233's one unchecked box, verbatim: "consider allowing the xz
        # compression level to be changed". A pick-one VALUE enumeration, so a
        # DROPDOWN (this module's stated idiom), indented under the row it modifies and
        # greyed while Compress is unticked — the cached/live_toram-under-Live-ISO
        # shape, reused. The range is xz's own 0-9, which is exactly what every builder
        # validates, so there is no second narrower GUI policy to drift.
        lvl_row = QtWidgets.QWidget()
        lvl_lay = QtWidgets.QHBoxLayout(lvl_row)
        # The indent comes from the LAYOUT, not from _art_row's indent= stylesheet:
        # "margin-left" set on a CONTAINER cascades to every child, indenting the label
        # and the combo separately instead of the row once.
        lvl_lay.setContentsMargins(18, 0, 0, 0)
        lvl_lay.setSpacing(8)
        self.compress_level_label = QtWidgets.QLabel("…at xz preset")
        lvl_lay.addWidget(self.compress_level_label)
        self.compress_level = QtWidgets.QComboBox()
        for _n in COMPRESS_LEVEL_CHOICES:
            self.compress_level.addItem(_compress_level_text(_n), _n)
        lvl_lay.addWidget(self.compress_level)
        lvl_lay.addStretch(1)
        _art_row(lvl_row, "→ smaller artifacts as the preset rises, and a longer build "
                 "tail; 9 is what every builder used before the knob existed "
                 "(--compress-level)", "compress_level")
        self.resume = _art_row(
            QtWidgets.QCheckBox("Resume — reuse the existing sysroot instead of wiping it"),
            "→ the same artifacts, built incrementally over whatever tree the last run "
            "left behind (--resume)", "resume")
        self.image_only = _art_row(
            QtWidgets.QCheckBox("Image only — skip the live/installer media"),
            "→ the .img alone; frite/jetson/orangepi* (--image-only)", "image_only")
        arl.addLayout(grid)
        arl.addWidget(self.bundle_note)
        # --resume is the one default in ask 13 that can surprise: a run WITHOUT it
        # deliberately wipes the sysroot (scripts/build-menu.sh:644-649 documents that),
        # so defaulting it ON makes every build incremental over whatever the last one
        # left. That is what was asked for, and it is said out loud rather than shipped
        # quietly — the honesty rule this codebase applies to builder contracts.
        self.resume_note = _hint(
            "Note: Resume is on by default, so a build continues from the previous "
            "sysroot rather than starting from a clean one. Untick it when you want a "
            "guaranteed-from-scratch build.")
        arl.addWidget(self.resume_note)
        self.artifacts_section = collapsible("Artifacts & build options", art)
        lay.addWidget(self.artifacts_section)
        # Skip-ISO / Live-ISO gating (issue #233): _sync_iso_options is the ONLY writer
        # of setEnabled on the ISO rows — visibility stays the platform gate's job
        # (gate_widgets hide=True in initializePage), so the two mechanisms never fight
        # over one widget (the mixed setEnabled/setVisible trap this page already names).
        self.skip_iso.toggled.connect(self._sync_iso_options)
        self.live_iso.toggled.connect(self._sync_iso_options)
        # Its OWN sync, deliberately NOT folded into _sync_iso_options: that function is
        # the single writer of setEnabled on the ISO cluster, and widening it to a
        # non-ISO row would put a second concern on the one mechanism this page keeps
        # single-owner. The xz preset is not an ISO option — it is a modifier of
        # --compress and follows only that box.
        self.compress.toggled.connect(self._sync_compress_level)
        self._sync_iso_options()

        # per-device flash / keys assignment table (replaces the old single-target
        # flash-with-build checkbox+dropdown). Every row defaults to "(none)" so no
        # flashing is ever the commit default; the actual write still goes through
        # scripts/flash-disk.sh on the ProgressPage (post-build, TOCTOU re-checked),
        # and a Keys-USB assignment writes through the existing keys_usb field below.
        # Deliberately NOT wrapped in a Collapsible: DeviceTable is already its own
        # titled QGroupBox with a live scan lifecycle (refresh-on-entry, Scanning…
        # button state, hot-plug re-scan), and folding a hardware-discovery surface
        # would hide a just-plugged USB stick behind a closed header at exactly the
        # moment the operator plugged it in to be seen. Its per-row Image/Role combos
        # are table-CELL enumerations — the dropdown idiom is correct there.
        self.device_table = DeviceTable(images_provider=self._flash_image_choices,
                                        keys_gate=self._keys_gate,
                                        on_assignment_changed=self._on_device_assignment)
        lay.addWidget(self.device_table)

        # ── section: Secure Boot + KEYS-USB signing chain (G5; x86 only). The builder
        # default is ON with a THROWAWAY org key — threading the existing fleet
        # key/cert here is what keeps GUI images in the fleet's SB chain. The
        # platform gate in initializePage targets the SECTION (not this box), so
        # hiding on ARM takes the header too — no orphan "Secure Boot signing"
        # header over nothing (the NetworkPage egress-section lesson).
        #
        # SECRET-FILE RETENTION (2026-07-29 operator ask, verbatim: "instead of just
        # browsing for keys usb or signing key or cert, once the file is selected its
        # held in memory until the build is completed, if the build is restarted, a
        # prompt appears to reenter when it is needed"): BROWSING the KEYS USB dir or
        # the signing key now also holds its CONTENT in the process vault
        # (core/secret_files.py), so the build consumes the in-memory copy (via a
        # private 0600 tmp file at dispatch) and survives the USB being unplugged.
        # The row shows filename + sha256 fingerprint + the retention promise. A
        # hand-TYPED path keeps today's plain-path semantics (the textEdited hook
        # drops any held copy — the selection changed). The signing CERT stays a
        # plain path on purpose: it is the PUBLIC half, baked into the image rootfs
        # for enrollment (build-x86-host-stage4.sh installs it to
        # ${SB_ETC_DIR}/sb.crt), so it is not material that must not linger.
        sb = QtWidgets.QGroupBox("")
        sbl = QtWidgets.QVBoxLayout(sb)
        self.sb_box = sb
        # The on/off/default toggle is a tri-state CHECKBOX like its Artifacts kin
        # (it was the fourth _tri_combo dropdown); the old combo's default label
        # "(builder default: on — throwaway org key)" moves to a visible hint so the
        # information survives the widget change.
        sbl.addWidget(_hint("Builder default: ON, signed with a throwaway org key — "
                            "supply the fleet paths below to stay in the fleet chain."))
        self.secure_boot = _flag_check("Secure Boot (--secure-boot / --no-secure-boot)")
        sbl.addWidget(self.secure_boot)
        self.keys_usb = QtWidgets.QLineEdit()
        self.keys_usb.setPlaceholderText("KEYS USB dir providing Keys/kernel_key.{pem,der} (--keys-usb)")
        sbl.addWidget(_row("KEYS USB dir", self._vault_picker_row(
            "keys_usb", self.keys_usb, "KEYS USB dir", directory=True)))
        self.keys_usb_held = self._held_label()
        sbl.addWidget(self.keys_usb_held)
        self.secureboot_key = QtWidgets.QLineEdit()
        self.secureboot_key.setPlaceholderText("SB signing private key PEM path (--secureboot-key)")
        sbl.addWidget(_row("Signing key", self._vault_picker_row(
            "secureboot_key", self.secureboot_key, "SB signing key",
            "Keys (*.pem *.key);;All files (*)")))
        self.secureboot_key_held = self._held_label()
        sbl.addWidget(self.secureboot_key_held)
        self.secureboot_cert = QtWidgets.QLineEdit()
        self.secureboot_cert.setPlaceholderText("SB signing cert PEM/DER path (--secureboot-cert)")
        sbl.addWidget(_row("Signing cert", _picker_row(self, self.secureboot_cert, "SB signing cert",
                                                       "Certs (*.pem *.der *.crt);;All files (*)")))
        cert_note = QtWidgets.QLabel(
            "The cert is the PUBLIC half — it stays a path (the builder bakes it "
            "into the image for Secure Boot enrollment), so it is never held in "
            "memory like the private key.")
        cert_note.setWordWrap(True)
        cert_note.setStyleSheet("color: gray;")
        sbl.addWidget(cert_note)
        # "Make Secure Boot keys" (operator ask 2026-12-14): make the key + cert ONCE,
        # before the build, in a folder the operator keeps, instead of the builder's
        # throwaway key that changes with every build (core/secureboot_keys.py).
        make_row = QtWidgets.QHBoxLayout()
        make_row.setContentsMargins(0, 0, 0, 0)
        self.make_sb_btn = QtWidgets.QPushButton("Make Secure Boot keys")
        self.make_sb_btn.setObjectName("build_make_secureboot_keys")
        self.make_sb_btn.setToolTip(
            "Make a new RSA-4096 signing key and its cert (10 years) in the Studio's "
            "folder and fill both fields. The key is owner-only; keep a copy of it.")
        self.make_sb_btn.clicked.connect(self._make_secureboot_keys)
        make_row.addWidget(self.make_sb_btn)
        make_row.addStretch(1)
        make_w = QtWidgets.QWidget()
        make_w.setLayout(make_row)
        sbl.addWidget(make_w)
        self.make_sb_note = QtWidgets.QLabel("")
        self.make_sb_note.setObjectName("build_make_secureboot_note")
        self.make_sb_note.setWordWrap(True)
        self.make_sb_note.setTextInteractionFlags(
            Qt.TextInteractionFlag.TextSelectableByMouse)
        self.make_sb_note.setVisible(False)
        sbl.addWidget(self.make_sb_note)
        self.sb_section = collapsible("Secure Boot signing (x86)", sb)
        lay.addWidget(self.sb_section)

        # ── section: build plumbing (G38) — phases / seed / distfiles knobs that
        # change baked content, not artifacts. The formerly-loose PENTEST env toggle
        # and the extra-flags escape hatch are consolidated here (they are the same
        # kind of rarely-touched build-input knob, and they sat bare on the page
        # directly under this box anyway — consolidation, not relocation). The one
        # section that FOLDS by default: everything in it ships a sane default, and
        # _apply_default_expansion re-opens it whenever a loaded config carries a
        # non-default value (the NetworkPage security-section rule).
        plumb = QtWidgets.QGroupBox("")
        pl = QtWidgets.QVBoxLayout(plumb)
        self.plumbing_box = plumb
        self.skip_kernel = QtWidgets.QCheckBox("Skip the kernel build (--skip-kernel)")
        self.skip_clean = QtWidgets.QCheckBox("Keep docs/headers/symbols (--skip-clean)")
        pl.addWidget(self.skip_kernel)
        pl.addWidget(self.skip_clean)
        self.distdir = QtWidgets.QLineEdit()
        self.distdir.setPlaceholderText("reuse a Gentoo distfiles cache dir (--distdir; x86)")
        self.distdir_row = _picker_row(self, self.distdir, "Distfiles cache dir", directory=True)
        pl.addWidget(_row("Distfiles cache", self.distdir_row))
        self.build_subdir = QtWidgets.QLineEdit()
        self.build_subdir.setPlaceholderText("per-arch subdir under the work dir (--build-subdir)")
        pl.addWidget(_row("Build subdir", self.build_subdir))
        self.seed_url = QtWidgets.QLineEdit()
        self.seed_url.setPlaceholderText("stage3 seed index URL (--seed-url)")
        pl.addWidget(_row("Seed URL", self.seed_url))
        # OWASP pen-test bake (G40) — PENTEST=1 is a FLEET/ENV knob the build driver
        # forwards to the build environment, never a per-builder argv flag. HONEST
        # COPY (2026-11-10): only scripts/build-all-roles.sh (the fleet lane) and the
        # shell menu read PENTEST — no per-arch builder does — so for a single image
        # this box runs no pen-test and no SCA. It says so, and points at the Fleet
        # window, where the pen-test and its NVD API key box live. No key box here.
        self.pentest = QtWidgets.QCheckBox(
            "OWASP pen-test (PENTEST=1) — runs only on a fleet build")
        self.pentest.setToolTip(
            "Forwarded as the PENTEST=1 env value. Only the fleet lane "
            "(scripts/build-all-roles.sh) reads it; a single-image builder does not.")
        pl.addWidget(self.pentest)
        self.pentest_note = QtWidgets.QLabel(
            "A single-image build does not run the pen-test. Use the Fleet window "
            "(python -m hugmesh_studio --fleet, or Sessions → Fleet build…) and tick the pen-test "
            "there: its SCA step needs an NVD API key, which you set in that window.")
        self.pentest_note.setWordWrap(True)
        self.pentest_note.setStyleSheet(muted())
        pl.addWidget(self.pentest_note)
        # Post-build QEMU emulated-device tests. Like PENTEST this is a driver-level
        # step, not a builder flag (NON_ARGV_FIELDS), so it changes no argv.
        #
        # Gated on --env test: a prod build has the in-cluster test runner pruned out
        # of its ArgoCD app tree, so booting one would assert against a stack that was
        # deliberately removed. Greyed rather than hidden, because the reason is a
        # decision the operator made one dropdown above and can reverse. A native
        # Windows Studio greys it on either env (the runner is bash; see the gate).
        # THE LABEL NAMES THE LANE. It used to be reachable as "the e2e suite", which
        # is a DIFFERENT harness (tests/qemu/run-qemu-e2e.sh drives Playwright against
        # a booted image's UI; this box drives tests/qemu/run-qemu-docker.sh's in-guest
        # assertions). Saying "in-guest assertions" and naming the script is what keeps
        # the two apart on screen.
        self.qemu_device_tests = QtWidgets.QCheckBox(
            "After the build, run the QEMU emulated-device tests in Docker — in-guest "
            "assertions over every image (run-qemu-docker.sh; all platforms, Pi first)")
        pl.addWidget(self.qemu_device_tests)
        self.env.currentTextChanged.connect(self._sync_qemu_device_tests_gate)
        # escape hatch: EVERY builder CLI option stays expressible, fielded or not
        self.extra_flags = QtWidgets.QLineEdit()
        self.extra_flags.setPlaceholderText(
            "appended verbatim, shell-quoted (for any builder flag without a field)")
        pl.addWidget(_row("Extra builder flags", self.extra_flags))
        self.plumbing_section = collapsible("Build plumbing (advanced)", plumb,
                                            expanded=False)
        lay.addWidget(self.plumbing_section)

        # The exact builder invocation. It used to sit UNsectioned at the bottom on the
        # reasoning that it is "the Review page's OUTPUT — the thing the page exists to
        # show". Ask 22 retires that reasoning rather than the pane: the summary at the
        # top is now the thing the page exists to show, in words, and a 500-character
        # argv is developer output — kept verbatim, one click away, folded by default so
        # the review reads as a review. Folding is presentation only (_widgets.
        # Collapsible), so _preview()/validatePage and every test that reads cmd's text
        # are untouched, and the PROBLEMS pane below stays outside it: a preflight
        # failure must never be foldable.
        self.cmd = console.attach(QtWidgets.QPlainTextEdit()); self.cmd.setReadOnly(True); self.cmd.setMaximumHeight(120)
        cmd_box = QtWidgets.QGroupBox("")
        cb = QtWidgets.QVBoxLayout(cmd_box)
        # This pane holds the WHOLE CONFIG's argv, always. It used to be dual-purpose — a
        # worklist row's "Preview" overwrote it with that one image's command — which is
        # why it carried a caption saying whose argv was on screen. A per-row command now
        # renders next to its own row (see wl_cmd), so there is exactly one answer to
        # "whose command is this?" and no caption is needed to disambiguate it.
        cb.addWidget(self.cmd)
        self.cmd_section = collapsible("Exact builder command (advanced)", cmd_box,
                                       expanded=False)
        lay.addWidget(self.cmd_section)
        # The two ACTIONS stay outside the fold. "Build builder image now" is shown by
        # _on_preflight_done exactly when the docker builder image is missing — i.e. the
        # moment it is the fix for a blocking problem — so burying it inside a
        # collapsed section would hide the remedy along with the argv.
        self.preview_btn = QtWidgets.QPushButton("Refresh preview")
        self.build_image_btn = QtWidgets.QPushButton("Build builder image now")
        self.build_image_btn.setVisible(False)
        self.preview_btn.clicked.connect(self._preview)
        self.build_image_btn.clicked.connect(self._build_builder_image)
        bl = QtWidgets.QHBoxLayout(); bl.addWidget(self.preview_btn)
        bl.addWidget(self.build_image_btn); bl.addStretch(1)
        lay.addLayout(bl)
        self.log = console.attach(QtWidgets.QPlainTextEdit()); self.log.setReadOnly(True)
        lay.addWidget(self.log, 1)
        self.image_worker = None
        # the last "Build builder image now" run, kept above every later preflight text
        # (see _set_log): it streams into self.log only and no file records it. Only the
        # tail is kept: _set_log re-lays it all out on every preflight pass, and 15000
        # lines made each pass take seconds.
        self._builder_image_lines: collections.deque[str] = collections.deque(
            maxlen=_BUILDER_IMAGE_KEEP_LINES)
        self._builder_image_dropped = 0
        # why _preview could not assemble a command at all ("" = it could)
        self._no_backend = ""
        # ── off-thread docker-probe plumbing (freeze fix) ──────────────────────────
        # _preview() splits into an INSTANT part (widgets -> cfg + command pane, no
        # daemon touch) and an OFF-THREAD part (the two docker probes) run by a
        # _PreflightWorker. A debounced single-shot timer collapses rapid config
        # changes; a monotonically-rising req_id drops stale worker results.
        self._recompute_gen = 0
        self._recompute_busy = False
        self._preflight_worker: _PreflightWorker | None = None
        self._recompute_timer = QtCore.QTimer(self)
        self._recompute_timer.setSingleShot(True)
        self._recompute_timer.setInterval(250)
        self._recompute_timer.timeout.connect(self._run_recompute)
        # a docker-backend change is the classic freeze trigger — debounce it off-thread
        self.backend.currentIndexChanged.connect(lambda _=0: self._schedule_recompute())
        # never leave a probe thread running past the wizard
        self.wiz.finished.connect(self._join_preflight_worker)
        self.wiz.finished.connect(lambda *_a: self.device_table.join())

        # Selection-changed honesty for the vaulted fields: a USER edit of the path
        # text means any held copy no longer corresponds to the visible selection —
        # drop it (Browse re-holds; typing means plain-path semantics, the
        # pre-existing contract). textEdited fires on user input only, so the
        # programmatic setText in initializePage/_on_device_assignment routes through
        # _refresh_held_labels' origin check instead.
        self.keys_usb.textEdited.connect(lambda _t: self._drop_held("keys_usb"))
        self.secureboot_key.textEdited.connect(
            lambda _t: self._drop_held("secureboot_key"))

    def _make_secureboot_keys(self) -> None:
        """Make a key + cert and fill the two fields. A field already filled is
        never replaced: the operator clears it first, so a key in use is not
        swapped out from under them by one press."""
        note = self.make_sb_note
        if self.secureboot_key.text().strip() or self.secureboot_cert.text().strip():
            note.setStyleSheet("color: #c62828;")
            note.setText("The signing key or cert is already set. Clear both fields "
                         "to make new keys; the files they name are left alone.")
            note.setVisible(True)
            return
        brand = getattr(getattr(self.wiz, "cfg", None), "brand", "") or ""
        self.make_sb_btn.setEnabled(False)
        QtWidgets.QApplication.setOverrideCursor(Qt.CursorShape.WaitCursor)
        try:
            made = secureboot_keys.make(secureboot_keys.default_folder(), brand)
        except (secureboot_keys.SecureBootKeyError, OSError, RuntimeError) as e:
            note.setStyleSheet("color: #c62828;")
            note.setText(f"No Secure Boot key was made. {e}")
            note.setVisible(True)
            return
        finally:
            QtWidgets.QApplication.restoreOverrideCursor()
            self.make_sb_btn.setEnabled(True)
        self._drop_held("secureboot_key")
        self.secureboot_key.setText(made.key)
        self.secureboot_cert.setText(made.cert)
        if not self.secure_boot.isChecked():
            self.secure_boot.setChecked(True)
        note.setStyleSheet("color: gray;")
        note.setText(f"Made a new signing key and cert in {made.folder}. The key file "
                     "is readable by you only. Keep a copy somewhere safe: images "
                     "signed with it boot only on machines that trust this key, and "
                     "a lost key cannot sign updates for them.")
        note.setVisible(True)
        self._refresh_held_labels()
        self._preview()

    # ---- held-in-memory secret files (core/secret_files.py) ---------------------
    def _held_label(self) -> QtWidgets.QLabel:
        lbl = QtWidgets.QLabel("")
        lbl.setWordWrap(True)
        lbl.setStyleSheet("color: gray;")
        return lbl

    def _vault_picker_row(self, field, line_edit, caption,
                          file_filter="All files (*)", directory=False):
        """_picker_row's vault-aware twin: Browse… ALSO reads the selection's CONTENT
        into the process vault (the 2026-07-29 ask — "once the file is selected its
        held in memory until the build is completed"), so the dispatch consumes the
        in-memory copy and the selection survives the source USB being unplugged."""
        btn = QtWidgets.QPushButton("Browse…")

        def pick():
            if directory:
                p = QtWidgets.QFileDialog.getExistingDirectory(self, caption)
            else:
                p, _sel = QtWidgets.QFileDialog.getOpenFileName(
                    self, caption, "", file_filter)
            if p:
                self._browse_held(field, line_edit, p)
        btn.clicked.connect(pick)
        w = QtWidgets.QWidget()
        h = QtWidgets.QHBoxLayout(w)
        h.setContentsMargins(0, 0, 0, 0)
        h.addWidget(line_edit, 1)
        h.addWidget(btn)
        return w

    def _browse_held(self, field: str, line_edit, path: str) -> None:
        """A browse landed: hold the content NOW, then show the path. A refused hold
        (unreadable / oversized / a keys-USB dir carrying no kernel_key.*) falls back
        HONESTLY to today's plain-path semantics with the reason on the row — never a
        silent partial hold."""
        try:
            entry = secret_files.vault().hold(field, path)
        except (OSError, ValueError) as e:
            secret_files.vault().drop(field)
            line_edit.setText(path)
            self._refresh_held_labels(hold_errors={field: hold_error_text(e)})
            self._preview()
            return
        line_edit.setText(entry.origin)     # abspath — keeps origin == collected cfg path
        self._refresh_held_labels()
        self._preview()

    def _drop_held(self, field: str) -> None:
        if secret_files.vault().drop(field):
            self._refresh_held_labels()

    def _refresh_held_labels(self, hold_errors: dict | None = None) -> None:
        """Sync the two held-status rows with the vault. Origin-pinned: a held copy
        whose origin no longer equals the visible path (a loaded config, a
        device-table Keys-USB assignment) corresponds to nothing on screen — it is
        DROPPED here, mirroring build_driver's consumption rule, so what the row
        says is always what the dispatch will do."""
        v = secret_files.vault()
        for field, edit, lbl in (
                ("keys_usb", self.keys_usb, self.keys_usb_held),
                ("secureboot_key", self.secureboot_key, self.secureboot_key_held)):
            err = (hold_errors or {}).get(field, "")
            text = edit.text().strip()
            held = v.get(field)
            if held is not None and held.origin != text:
                v.drop(field)
                held = None
            if err:
                lbl.setStyleSheet("color: #a65d00;")
                lbl.setText(f"Not held in memory — {err}. The path is passed to the "
                            f"builder as-is and must still exist at dispatch.")
            elif held is not None:
                lbl.setStyleSheet("color: #188038;")
                lbl.setText(held.summary())
            elif text:
                lbl.setStyleSheet("color: gray;")
                lbl.setText("Plain path (typed/loaded) — not held in memory; "
                            "Browse… to hold the file content for this session.")
            else:
                lbl.setText("")

    def initializePage(self):
        self.wiz.collect_all()
        c = self.wiz.cfg
        mesh = c.mode == "mesh"
        # two stats on /proc — no subprocess, never blocks (unlike the docker probe)
        self._cross_dracut_ready = cross_dracut.preflight_ok()
        if not self.outdir.text():
            self.outdir.setText(c.output_dir or os.path.join(self.wiz.generator_dir, "out"))
        self.env.setCurrentText(c.env or "test")
        self.installer_ui.setCurrentText(c.installer_ui or "all")
        # the installer-UI choice is an x86 ISO knob; the arm builders have no flag
        self.installer_ui.setEnabled(c.platform in ("", "x86"))
        # Role-class honesty (#355 idiom): a headless x86 NODE cannot build the graphical
        # Calamares front-end — the desktop USE closure it needs is ROLE_CLIENT-gated in
        # build-x86-host-stage4.sh:3438 — so materialize rewrites installer_ui to "cli"
        # (core.config.resolve_installer_ui_default). Show THAT, not a stale "all" the
        # image will never honour: without the setCurrentText the combo would lie, and
        # validatePage would write the lie back into the config.
        # ASK the resolver, never RESTATE it: its rewrite is CONDITIONAL (calamares/all
        # only), so hard-coding "a node shows cli" lied for a node carrying "ncurses" —
        # that value pulls no calamares, is left alone by the resolver, and really is what
        # the image gets. effective_installer_ui() is the same authority materialize uses,
        # so the combo cannot drift from the argv if that rule ever changes.
        # Disable-with-reason rather than home.py's hide=True on purpose: the field stays
        # APPLICABLE to x86 (the builder parses --installer-ui) — it is the ROLE that
        # decides it, and hiding it would leave a node operator with no way to see WHY the
        # graphical installer is gone. The tooltip is the whole point.
        node = image_class(c.mode, c.role) == "node" and (c.platform or "x86") == "x86"
        shown = effective_installer_ui(c) if node else (c.installer_ui or "all")
        if node:
            self.installer_ui.setCurrentText(shown)   # what materialize actually emits
        # Gate the ROW, never the combo itself: gate_widgets_role_class setEnabled(True)s
        # when allowed, so passing the combo would CLOBBER the ARM platform gate set just
        # above (an ARM image is not node-class here, so it would be re-enabled). Qt
        # composes the two (effective = parent AND own), so the row gate stacks safely.
        # Every-visit re-gate (the _gating contract): flipping role back to a client
        # restores the combo, so this can never strand a desktop on "cli".
        reason = _installer_ui_reason(shown, rewritten=shown != (c.installer_ui or "all")) if node else ""
        gate_widgets_role_class(self.installer_ui_row, not node, reason)
        # ...and put the reason on the combo too — the row's tooltip only covers the
        # label, and the control itself is what a confused operator hovers.
        self.installer_ui.setToolTip(reason)
        self.img_size.setValue(c.img_size)
        # Restore the parallel-jobs spinbox from the loaded config — validatePage writes
        # c.jobs = self.jobs.value() back, so without this a saved non-default jobs value is
        # silently overwritten with the widget's construction default (8) on Review & Build.
        self.jobs.setValue(c.jobs)
        # cached / live-toram / bundle-source are x86 ISO knobs (config.py emits them only
        # through _x86_args). The per-platform gating is NOT done with a hand-written
        # `c.platform in ("", "x86")` any more: they joined the artifact-row gate map
        # below, which HIDES the whole row (checkbox + its "→ artifact" caption) off-x86.
        # Two mechanisms on one widget was a live bug waiting to happen — setEnabled here
        # and setVisible there do not compose into anything a reader can predict.
        self.cached.setChecked(c.cached)
        self.live_toram.setChecked(c.live_toram)
        # bundling the generator source is a builder HARD CONFLICT on an unaffiliated
        # image (the dedicated role OR the composable --unaffiliated flag, G22) —
        # disable + clear the checkbox and show the note (mirroring the BrandingPage
        # pattern), so the wizard can never re-set what RolePage cleared
        # (config.py suppresses the flag pair for unaffiliated as the final guard).
        unaffiliated = c.role == UNAFFILIATED_ROLE or c.unaffiliated
        self.bundle_source_row.setEnabled(not unaffiliated)   # platform half: the gate map below
        probe = copy.copy(c)
        probe.bundle_source = ""
        self.bundle_source.setItemText(
            _BUNDLE_DEFAULT, _bundle_default_text(probe.bundle_source_enabled()))
        explicit = ImageConfig._tri_explicit(c.bundle_source, "bundle_source")
        self.bundle_source.setCurrentIndex(
            _BUNDLE_OFF if unaffiliated or explicit is False
            else _BUNDLE_ON if explicit else _BUNDLE_DEFAULT)
        self.bundle_note.setVisible(unaffiliated)
        self.compress.setChecked(c.compress)
        # A --config JSON may carry any compress_level at all. clamp_compress_level is
        # the SAME reading config._compress_level_args uses on emission, so what the page
        # shows and what the builder is handed can never disagree about one file — a
        # plain findData(c.compress_level) fallback would NOT be that same function
        # (it maps -1 to 9 where emission maps it to 0).
        self.compress_level.setCurrentIndex(
            self.compress_level.findData(clamp_compress_level(c.compress_level)))
        # --compress means DIFFERENT artifacts per builder — restate the caption for the
        # platform actually selected (see _compress_note).
        self.artifact_labels["compress"].setText(_compress_note(c.platform))
        self.resume.setChecked(c.resume)
        self.grow.setCurrentText(c.grow)
        self.version.setText(c.version)
        self.release_tag.setText(c.release_tag)
        _set_flag(self.build_img, c.build_img)
        _set_flag(self.live_iso, c.live_iso)
        self.installer_iso.setChecked(c.installer_iso)
        self.build_iso.setChecked(c.build_iso)
        self.sd_only.setChecked(c.sd_only)
        _set_flag(self.build_tar, c.build_tar)
        self.skip_iso.setChecked(c.skip_iso)
        self.image_only.setChecked(c.image_only)
        _set_flag(self.secure_boot, c.secure_boot)
        self.keys_usb.setText(c.keys_usb)
        self.secureboot_key.setText(c.secureboot_key)
        self.secureboot_cert.setText(c.secureboot_cert)
        # held-status rows: vault state may have changed since the last visit (a
        # completed build drops its entries; a loaded config changes the paths, which
        # the refresh's origin check turns into a drop)
        self._refresh_held_labels()
        self.skip_kernel.setChecked(c.skip_kernel)
        self.skip_clean.setChecked(c.skip_clean)
        self.distdir.setText(c.distdir)
        self.build_subdir.setText(c.build_subdir)
        self.seed_url.setText(c.seed_url)
        self.pentest.setChecked(c.pentest)
        _ta_name, _ta_key = image_tester.split(c.test_admin)
        self.test_admin_name.setText(_ta_name)
        self.test_admin_key.setText(_ta_key)
        self.qemu_device_tests.setChecked(c.qemu_device_tests)
        self._sync_qemu_device_tests_gate()
        # From here on this checkbox is the SOLE writer of cfg.qemu_device_tests.
        # QemuPage's radio seeds the field on the way in, but collect_all() re-runs the validatePage of
        # every visited page, so without this latch a revisit of THIS page re-asserted the
        # radio over an opt-out the operator had just made here — and line above then
        # re-ticked the box from it. Latched on the wizard rather than read back from
        # hasVisitedPage(), which back() pops and which therefore silently fails to hold.
        self.wiz.qemu_device_tests_owned_by_build = True
        self.extra_flags.setText(c.extra_flags)
        # mesh shows the per-image worklist summary + node-key opt-out; standalone/cloud
        # show the single-image Packages… button (each image's tri-tier package dialog).
        # The worklist SECTION is gated alongside its group (the NetworkPage tailnet
        # pattern): hiding only the content would leave an orphan collapsible header.
        # The packages ROW is gated as one unit — gating just the button used to leave
        # a stray "Packages" label on the mesh page.
        self.worklist_group.setVisible(mesh)
        self.worklist_section.setVisible(mesh)
        self.packages_row.setVisible(not mesh)
        if mesh:
            self._refresh_worklist_table()
        # per-platform capability gating for the new fields (grow / version /
        # skip-kernel / skip-clean / build-subdir / seed-url / pentest are
        # all-platform or out-of-band, so they never gate). hide=True HIDES the
        # inapplicable options rather than greying them; clear_unsupported() (below,
        # in _preview/validatePage) still resets a hidden field to its default and the
        # every-visit re-gate restores it when the platform supports it again, so
        # emission is preserved (build-matrix stays 746/0).
        #
        # ASK 13 pairing: each artifact row's "→ artifact" caption is gated WITH its
        # checkbox, as one unit. Gating only the box would leave a live caption promising
        # an installer.iso next to a hidden control on a builder that produces none —
        # exactly the orphan-caption bug the NetworkPage egress section already paid for.
        _A = self.artifact_labels
        gate_widgets(c.platform, {
            "release_tag": self.release_tag_row,
            "build_img": (self.build_img, _A["build_img"]),
            "live_iso": (self.live_iso, _A["live_iso"]),
            "cached": (self.cached, _A["cached"]),
            "live_toram": (self.live_toram, _A["live_toram"]),
            # installer_iso is DELIBERATELY absent: issue #233 wants it greyed with a
            # reason off-x86, never hidden — _sync_iso_options (called below) owns its
            # enabled state; clear_unsupported still resets the field on Next.
            "build_iso": (self.build_iso, _A["build_iso"]),
            "sd_only": (self.sd_only, _A["sd_only"]),
            "build_tar": (self.build_tar, _A["build_tar"]),
            "skip_iso": (self.skip_iso, _A["skip_iso"]),
            "image_only": (self.image_only, _A["image_only"]),
            "compress": (self.compress, _A["compress"]),
            "resume": (self.resume, _A["resume"]),
            # bundle_source's ROW is platform-gated here; its UNAFFILIATED half stays a
            # setEnabled above, because that one is a builder HARD CONFLICT the operator
            # must be able to read the reason for (bundle_note) — hiding it would delete
            # the explanation along with the control.
            "bundle_source": (self.bundle_source_row, _A["bundle_source"]),
            # the SECTION, not sb_box: sb_box is now the section's collapsible CONTENT,
            # and Collapsible.set_expanded drives the content's setVisible — a gate
            # pinned on the content would be fought by every expand. Hiding the section
            # also takes the header with it (no orphan header on ARM), and the gate's
            # every-visit setVisible(True) restores it the moment the platform supports
            # Secure Boot again.
            "secure_boot": self.sb_section,
            "distdir": self.distdir_row,
        }, hide=True)
        # --release-tag is also CLASS-scoped on the Orange Pi (FIELD_SCOPE, via
        # _OPI_NODE_CLASS_FIELDS): a node role parses it, but the Orange Pi desktop's
        # builder refuses every cluster choice and its argv never carries the flag. The
        # platform gate above cannot say that, so ask the composed scope (the NetworkPage
        # idiom for the other Orange Pi node-class fields) and hide the row; the collect
        # path below resets the value to match. Platform-supported only: a builder with
        # no flag at all (frite, jetson, ...) keeps the platform note gate_widgets set.
        if platform_supports("release_tag", c.platform) and not field_in_scope("release_tag", c):
            # (not out_of_scope_note: its class text describes a DESKTOP-only rule,
            # and this one is the inverse — node-only)
            gate_widgets_role_class(
                self.release_tag_row, False,
                "Only a cluster node role bakes a cluster tree to pin; the Orange Pi "
                "desktop has none, and its builder refuses --release-tag.", hide=True)
        # gate_widgets blanks the tooltip on every SUPPORTED widget it gates — restore
        # the flag-pair explanation on the live boxes (an unsupported one keeps the
        # platform note the gate set), the NetworkPage restore idiom. secure_boot's gate
        # rides its SECTION, so the box's own tooltip is never blanked — set it anyway so
        # all four stay uniform whatever the gate map becomes.
        for flag_fld, flag_box in (("build_img", self.build_img),
                                   ("live_iso", self.live_iso),
                                   ("build_tar", self.build_tar),
                                   ("secure_boot", self.secure_boot)):
            if platform_supports(flag_fld, c.platform):
                flag_box.setToolTip(_FLAG_TIP)
        # AFTER the platform gate + the checkbox setters above: the enabled state of
        # the ISO rows depends on the platform AND the just-restored skip/live values.
        self._sync_iso_options()
        self._sync_compress_level()          # setChecked above fires no signal on a no-op
        self.device_table.refresh()          # auto-refresh the device table on entry
        self._apply_default_expansion()
        self._preview()

    def _apply_default_expansion(self):
        """Fold the advanced plumbing section when EVERY field it carries is at its
        dataclass default, and only then (the NetworkPage security-section rule,
        applied through set_default_expanded so a section the operator opened by hand
        is never re-folded underneath them). Compared against ImageConfig's OWN
        declared defaults (_field_default), never restated literals, and re-derived on
        every visit so a loaded config's --skip-kernel or a stashed extra-flags line is
        opened INTO view, not folded out of it. The other sections never auto-fold:
        execution/image/artifacts/Secure Boot all carry things a Review page must show
        (and existing tests read e.g. sb_box.isVisible() as the PLATFORM gate's signal,
        which a default-fold would alias — the exact collapse-vs-gate confusion
        _widgets.Collapsible exists to avoid)."""
        c = self.wiz.cfg
        plumbing_default = all(
            getattr(c, f) == _field_default(f)
            for f in ("skip_kernel", "skip_clean", "distdir", "build_subdir",
                      "seed_url", "pentest", "qemu_device_tests", "extra_flags"))
        self.plumbing_section.set_default_expanded(not plumbing_default)

    def _sync_qemu_device_tests_gate(self, *_a):
        """Enable the post-build device tests only for --env test.

        A prod build prunes the in-cluster test runner out of its app tree, so the
        emulated-device assertions would be checking for a stack the build removed on
        purpose. Greying (not hiding) keeps the reason legible: the operator set --env
        one row above and can set it back. Unticking on the way out stops a config
        saved as prod from carrying a flag its own env forbids.

        A native Windows Studio (the MSI) greys it on either env: the runner is a bash
        script, so ProgressPage could only skip it after the build with the WSL2
        sentence, and offering it here promised a run that cannot happen. That sentence
        is the tooltip instead, and a loaded config's tick is dropped as prod drops it."""
        blocker = qemu_tests.native_blocker()
        if blocker:
            self.qemu_device_tests.setEnabled(False)
            self.qemu_device_tests.setChecked(False)
            self.qemu_device_tests.setToolTip(blocker)
            return
        is_test = self.env.currentText() == "test"
        self.qemu_device_tests.setEnabled(is_test)
        if not is_test:
            self.qemu_device_tests.setChecked(False)
        self.qemu_device_tests.setToolTip(
            "Boots each image this build produces as an emulated device in Docker "
            "and runs the IN-GUEST assertions (tests/qemu/run-qemu-docker.sh) — Pi "
            "roles first, then x86. This is not the Playwright browser suite: that "
            "one is on the QEMU device tests screen."
            if is_test else
            "Only available for --env test: a prod image has the test runner pruned "
            "from its app tree, so the assertions would check for a stack that was "
            "deliberately removed.")

    def _sync_iso_options(self, *_a):
        """Enabled-state honesty for the ISO artifact rows (issue #233).

        The single writer of setEnabled on this cluster (visibility stays the platform
        gate's), composing three facts:

        * the platform's builder must parse --installer-iso for the Installer ISO row —
          it is GREYED (never hidden) off-x86, with the reason on the row, so a Pi
          operator can see why there is no x86-style installer ISO;
        * "Skip the ISO stage" greys every ISO row it negates (live/cached/toram/
          installer/rpi5 --iso) while ticked;
        * the two live-ISO modifiers only mean anything while Live ISO is ticked.

        PRESENTATION ONLY: greying never rewrites a checkbox — value correctness stays
        with _preview/clear_unsupported, exactly like the rest of the page's gating."""
        platform = self.wiz.cfg.platform
        skip = self.skip_iso.isChecked() and platform_supports("skip_iso", platform)

        def _apply(key, box, enabled, reason, live_tip=""):
            lab = self.artifact_labels[key]
            box.setEnabled(enabled)
            lab.setEnabled(enabled)
            tip = live_tip if enabled else reason
            box.setToolTip(tip)
            lab.setToolTip(tip)

        _apply("live_iso", self.live_iso, not skip, _SKIP_ISO_REASON,
               live_tip=_FLAG_TIP)
        inst_ok = platform_supports("installer_iso", platform)
        _apply("installer_iso", self.installer_iso, inst_ok and not skip,
               _installer_iso_note(platform) if not inst_ok else _SKIP_ISO_REASON)
        _apply("build_iso", self.build_iso, not skip, _SKIP_ISO_REASON)
        sub_on = not skip and self.live_iso.isChecked()
        sub_reason = _SKIP_ISO_REASON if skip else _LIVE_ISO_OFF_REASON
        _apply("cached", self.cached, sub_on, sub_reason)
        _apply("live_toram", self.live_toram, sub_on, sub_reason)

    def _sync_compress_level(self):
        """Grey the xz-preset row while Compress is unticked (issue #233's last box).

        Same contract as _sync_iso_options and same reason for existing separately: a
        preset with nothing to compress is a control that cannot do anything, and the
        row says so instead of silently accepting a value the build ignores. The
        Compress box itself stays live — it is the way back. PRESENTATION ONLY: this
        never rewrites the combo's value, so a preset chosen, then un-ticked, then
        re-ticked survives (and config._compress_level_args emits nothing at all while
        --compress is absent, so a stale value cannot leak into argv either)."""
        on = self.compress.isChecked()
        reason = "" if on else _COMPRESS_OFF_REASON
        for w in (self.compress_level, self.compress_level_label,
                  self.artifact_labels["compress_level"]):
            w.setEnabled(on)
            w.setToolTip(reason)

    def _backend(self):
        b = self.backend.currentText()
        return None if b == "auto" else b

    def _pending_session_workdir(self) -> str:
        """The per-session artifact dir the NEXT dispatch will use. Mints the session id
        ONCE per build attempt (lazily): Back-and-forth reuses the same id, and
        ProgressPage clears wiz.pending_session_id at finish so a second run mints a
        new one. Runtime driver state only — never written into cfg.output_dir."""
        if not getattr(self.wiz, "pending_session_id", None):
            self.wiz.pending_session_id = build_sessions.new_session_id()
        out = self.wiz.cfg.output_dir or os.path.join(self.wiz.generator_dir, "out")
        return build_sessions.session_workdir(out, self.wiz.pending_session_id)

    # ---- worklist assembly (the commit shape) ----------------------------------
    def _current_worklist(self):
        """The WorklistConfig this Review page would commit RIGHT NOW: the mesh selection
        from the WorklistPage, or a 1-entry worklist synthesized from the single-image
        config (design 2.3) so the driver/progress/manifest have exactly one shape."""
        wl = getattr(self.wiz, "worklist", None)
        if self.wiz.cfg.mode == "mesh" and wl is not None and wl.entries:
            wl.base = self.wiz.cfg          # keep the shared identity plane current
            return wl
        return worklist_mod.synthesize(self.wiz.cfg)

    def _preview(self):
        self.wiz.collect_all()
        c = self.wiz.cfg
        c.output_dir = self.outdir.text().strip()
        c.jobs = self.jobs.value()
        c.env = self.env.currentText()
        # installer_ui: on a NODE the combo is a READ-ONLY REPORT of what
        # resolve_installer_ui_default() will emit ("cli"), not a user choice — so it must
        # NOT be written back. Writing it back persisted "cli" into the config, and a
        # LATER desktop image then inherited it (initializePage restores from c.installer_ui),
        # silently stripping the graphical installer from an image that wants and can build
        # one. The resolver at materialize is the authority for nodes; the user's real
        # preference is preserved untouched across a node detour.
        if image_class(c.mode, c.role) != "node" or (c.platform or "x86") != "x86":
            c.installer_ui = self.installer_ui.currentText()
        c.img_size = self.img_size.value()
        c.cached = self.cached.isChecked()
        c.live_toram = self.live_toram.isChecked()
        # unaffiliated (dedicated role or composable flag): the checkbox is disabled +
        # cleared in initializePage — force the field too, so a stale standalone
        # default can never linger in the config.
        c.bundle_source = (False if (c.role == UNAFFILIATED_ROLE or c.unaffiliated)
                           else _BUNDLE_VALUES[self.bundle_source.currentIndex()])
        c.compress = self.compress.isChecked()
        # currentData() is an int for all ten entries; the None arm is the empty-combo
        # guard, so a construction change can never persist None into a saved config.
        _lvl_now = self.compress_level.currentData()
        c.compress_level = (COMPRESS_LEVEL_DEFAULT if _lvl_now is None else _lvl_now)
        c.resume = self.resume.isChecked()
        c.grow = self.grow.currentText().strip()
        c.version = self.version.text().strip()
        c.release_tag = self.release_tag.text().strip()
        # flag-pair checkboxes collect through _flag_value — the same 'on'/'off' domain
        # the retired tri-state carried, minus the '' arm the wizard no longer offers
        # (ask 13). The config DOMAIN still accepts '', so a --config JSON or a headless
        # caller that carries it round-trips and emits neither flag exactly as before.
        c.build_img = _flag_value(self.build_img)
        c.live_iso = _flag_value(self.live_iso)
        c.installer_iso = self.installer_iso.isChecked()
        c.build_iso = self.build_iso.isChecked()
        c.sd_only = self.sd_only.isChecked()
        c.build_tar = _flag_value(self.build_tar)
        c.skip_iso = self.skip_iso.isChecked()
        c.image_only = self.image_only.isChecked()
        c.secure_boot = _flag_value(self.secure_boot)
        c.keys_usb = self.keys_usb.text().strip()
        c.secureboot_key = self.secureboot_key.text().strip()
        c.secureboot_cert = self.secureboot_cert.text().strip()
        c.skip_kernel = self.skip_kernel.isChecked()
        c.skip_clean = self.skip_clean.isChecked()
        c.distdir = self.distdir.text().strip()
        c.build_subdir = self.build_subdir.text().strip()
        c.seed_url = self.seed_url.text().strip()
        c.pentest = self.pentest.isChecked()
        # Only a test-env build can carry the post-build device tests (see the gate);
        # collecting the raw checkbox would let a test->prod switch strand a True. A
        # native Windows Studio carries none on either env: the runner is a bash script.
        c.test_admin = (image_tester.join(self.test_admin_name.text(), self.test_admin_key.text())
                        if c.mode == "mesh" else c.test_admin)
        c.qemu_device_tests = (self.qemu_device_tests.isChecked()
                               and self.env.currentText() == "test"
                               and not qemu_tests.native_blocker())
        c.extra_flags = self.extra_flags.text().strip()
        # the greyed (platform-unsupported) widgets were still collected above —
        # reset those fields to their defaults so a value picked while another
        # platform was selected can't linger into save() or the emitted argv.
        # extra_packages is deliberately NOT listed: its free-text UI is retired and the
        # frozen field must round-trip byte-identically (I1) — only its emission gate lives
        # in config.py.
        clear_unsupported(c, (
            "release_tag", "build_img", "live_iso", "installer_iso", "build_iso",
            "sd_only", "build_tar", "skip_iso", "image_only", "secure_boot",
            "keys_usb", "secureboot_key", "secureboot_cert", "distdir",
        ))
        # ...and release_tag's CLASS half (the row is hidden on the Orange Pi desktop):
        # reset it there too, so a tag typed for a node row cannot linger into save().
        if not field_in_scope("release_tag", c):
            c.release_tag = field_default("release_tag")
        try:
            # DISPLAY the same command the real build will run: the actual build path
            # (WorklistDriver over synthesize->materialize) applies resolve_platform_defaults,
            # so a standalone frite/orangepi5/orangepizero2[w]/orangepizero3/orangepi3-lts with an unset flavor builds a
            # single ISO (--flavor installer), not `both`. Resolve on a DEEPCOPY — self.wiz.cfg
            # is shared and re-edited/saved, so it must never be mutated by a preview render.
            pc = copy.deepcopy(c)
            resolve_platform_defaults(pc)
            # ...and the role-class twin, for the same reason: the real build path applies
            # BOTH resolvers, so without this the pane rendered `--installer-ui all` for an
            # x86 node while the build ran `--installer-ui cli`. The pane is copy-pasteable:
            # that stale argv, run by hand, is exactly the WANT_CALAMARES=true (:1246) ->
            # app-admin/calamares (:3532) -> unsatisfiable libpwquality[python] wall this
            # change exists to prevent. `pc` is already a deepcopy, so the user's stored
            # preference still survives a node detour untouched. The note is dropped on
            # purpose — this is a GUI pane, not app.py's stderr channel; the greyed combo
            # and its tooltip already carry the reason.
            resolve_installer_ui_default(pc)
            # Session-aware preview honesty: the GUI dispatch runs with the per-session
            # workdir (-w <out>/sessions/<id>/ — ProgressPage consumes the same pending
            # id), so the pane must show LITERALLY that argv. Headless --print-command
            # keeps the default because a headless run really uses the default.
            cmdline = BuildDriver(self.wiz.generator_dir, self.wiz.host, graphical=True,
                                  workdir=self._pending_session_workdir()
                                  ).command_string(pc, self._backend())
        except ValueError as e:  # e.g. unbalanced quotes in the extra-flags escape hatch
            self.cmd.setPlainText("")
            self._clear_wl_cmd()    # a build we just called unassemblable owes no argv
            self.summary.setText(f"Cannot assemble this build: {e}")
            self._set_log(f"Command error: {e}")
            self._set_problems([str(e)])
            return
        except RuntimeError as e:
            # No usable backend (BuildDriver.command): "auto" resolved to "none", e.g.
            # Docker Desktop installed but not running on Windows. There is no argv to
            # show, but the rest of the review still is, and the preflight below names
            # the remedy and holds Continue. Escaping here left the page blank with
            # Continue enabled, and every click raised again out of validatePage.
            # Only that case: a RecursionError (a RuntimeError subclass) or any other
            # RuntimeError from a native/docker assembly still propagates as before.
            chosen = self._backend() or self.wiz.host.default_backend
            if isinstance(e, RecursionError) or chosen in ("native", "docker"):
                raise
            self._no_backend = str(e)
            self.cmd.setPlainText("")
            self._clear_wl_cmd()
            self._refresh_summary()
            self._set_problems([f"Cannot assemble this build: {e}"])
            self._schedule_recompute()
            return
        self._no_backend = ""
        self.cmd.setPlainText(cmdline)
        # An option edit re-renders the WHOLE config's argv, which invalidates any per-row
        # argv still on screen: it was assembled from the PREVIOUS values, by a _wl_driver
        # that never saw this edit. _refresh_worklist_table's _clear_wl_cmd covers the row
        # VANISHING; this covers the row silently ceasing to match while it sits there.
        # (This is the trigger the retired _set_cmd_caption("") used to cover here, and
        # _preview() never calls _refresh_worklist_table.)
        self._clear_wl_cmd()
        self._refresh_summary()
        # The command pane above updated INSTANTLY (pure argv assembly, no daemon).
        # The AGGREGATE preflight + builder-image probe are the two docker subprocess
        # calls that used to freeze the wizard + tray here — kick them off-thread.
        self._schedule_recompute()

    # ---- ask 22: the plain-language review ------------------------------------
    def review_summary(self) -> str:
        """What this build will produce, in words — the review the page is named for.

        Every line is read off the SAME committed state the command pane renders from
        (``_current_worklist`` / ``cfg``), so it can never describe a different build
        than the one Continue dispatches. Pure: no widget writes, no disk, no probes."""
        c = self.wiz.cfg
        try:
            wl = self._current_worklist()
            entries = list(wl.entries)
        except Exception:                      # a config that cannot even synthesize
            entries = []
        images = ", ".join(e.id for e in entries) or f"{c.role or 'image'}.{c.platform}"
        out = c.output_dir.strip() or os.path.join(self.wiz.generator_dir, "out")
        backend = self._backend() or self.wiz.host.default_backend
        lines = [
            f"Building {len(entries) or 1} image(s): {images}",
            f"Into: {out}",
            f"With: {backend} backend, --env {self.env.currentText()}, "
            f"{self.jobs.value()} parallel jobs",
        ]
        if c.mode == "mesh":
            missing = unpublished.note(c, self.wiz.generator_dir)
            if missing:
                lines.append(missing)
        # The artifact set, named rather than implied by the boxes. Reads _flag_value,
        # not the tri-state accessor this summary was first written against: ask 13 made
        # these boxes two-state, so '' is no longer reachable and every box now
        # contributes a definite phrase.
        arts = []
        for box, name in ((self.build_img, "disk image"), (self.live_iso, "live ISO"),
                          (self.build_tar, "rootfs tarball")):
            state = _flag_value(box)
            if state == "on":
                arts.append(name)
            elif state == "off":
                arts.append(f"no {name}")
        if self.installer_iso.isChecked():
            arts.append("installer ISO")
        if c.encrypt_root:
            # ask 21's consequence, stated where the operator is deciding to proceed
            arts.append("LUKS2-encrypted root (always on; x86 also yields an installer ISO)")
        if arts:
            lines.append("Artifacts: " + ", ".join(arts))
        else:
            lines.append("Artifacts: the builder's own defaults for each image")
        # ask 21's OTHER consequence: on a cross-built ARM row --encrypt-root forces the
        # installer artifact AND gates the whole build behind the arm64 cross-dracut
        # preflight, which exits 1 before any work happens. Named per affected row, and
        # only when a row is actually affected — see core/cross_dracut.py. Reads the
        # SAME per-entry resolution the driver will apply (worklist.resolve_encrypt_root
        # against this page's committed cfg, which _current_worklist just pinned as
        # wl.base), so the warning can never describe a different set than the argv.
        cross = cross_dracut.cross_fde_note(
            cross_dracut.cross_fde_rows(
                [(e.id, e.platform,
                  worklist_mod.resolve_encrypt_root(e, c.encrypt_root)) for e in entries]),
            self._cross_dracut_ready)
        if cross:
            lines.append(cross)
        if c.mode == "mesh":
            lines.append("Node key folders: "
                         + ("generated beside each node image"
                            if self.gen_keys.isChecked() else "NOT generated"))
        return "\n".join(lines)

    def _refresh_summary(self) -> None:
        self.summary.setText(self.review_summary())

    # ---- off-thread preflight (freeze fix) -------------------------------------
    def _schedule_recompute(self) -> None:
        """(Re)start the debounce so a burst of config changes collapses into ONE
        off-thread probe. Bumps the req_id (stale results are dropped) and shows the
        Build button's busy state until the worker returns."""
        self._recompute_gen += 1
        self._set_busy(True)
        self._set_log("Checking Docker availability…")
        self._recompute_timer.start()

    def _run_recompute(self) -> None:
        """Debounce fired: launch the probe worker unless one is already in flight (it
        will be re-fired from _on_preflight_done when it finishes, against the newest
        req_id)."""
        if self._preflight_worker is not None and self._preflight_worker.isRunning():
            # a probe is still finishing (e.g. the just-superseded one whose done signal
            # re-fired this timer): re-arm rather than return, so we can never end with a
            # pending recompute and no trigger left = a permanently-stuck busy Build button.
            self._recompute_timer.start()
            return
        try:
            worklist = self._current_worklist()      # pure assembly, no daemon touch
        except Exception as e:
            self._on_preflight_done([f"cannot assemble the build: {e}"], False,
                                    self._recompute_gen)
            return
        # hold_thread: held for exactly as long as it runs, so neither a dropped page
        # nor the test suite's end-of-session drain (which waits on that registry)
        # can leave it running when its wrapper is collected (a qFatal). The debounce
        # timer can fire it from ANY event pump, the drain's own included.
        self._preflight_worker = hold_thread(_PreflightWorker(
            self.wiz.generator_dir, worklist, self.wiz.host, self._backend(),
            self.wiz.driver, self._recompute_gen))
        self._preflight_worker.done.connect(self._on_preflight_done)
        self._preflight_worker.start()

    def _on_preflight_done(self, problems, image_missing: bool, req_id: int,
                           warnings=()) -> None:
        """GUI-thread slot: apply the probe result, or drop it (and re-fire) if a newer
        config change has superseded this req_id. ``warnings`` are advisory (low-memory
        guard): rendered as text ONLY — never routed through _set_problems, so
        isComplete()/the Build button never gate on one."""
        if req_id != self._recompute_gen:
            self._recompute_timer.start()            # a newer request is pending — run it
            return
        problems = list(problems)
        if self._no_backend and not problems:
            # validatePage refuses while no command assembles: keep Continue greyed with
            # the reason instead of enabling a button whose click does nothing.
            problems = [f"Cannot assemble this build: {self._no_backend}"]
        self._set_problems(problems)
        self.build_image_btn.setVisible(bool(image_missing))
        if self._problems:
            text = "Preflight:\n  - " + "\n  - ".join(self._problems)
        else:
            text = "Preflight OK."
        warns = list(warnings)
        if warns:
            text += ("\nWarnings (advisory — the build is not blocked):\n  - "
                     + "\n  - ".join(warns))
        self._set_log(text)
        self._set_busy(False)

    def _set_busy(self, busy: bool) -> None:
        """Disable + spinner-text the wizard's Commit button while a docker probe is in
        flight (isComplete() reads _recompute_busy), then put it back to "Continue".

        RESTORING "Continue" IS THE POINT. Ask 22 moved the dispatch off this page and
        renamed the button in __init__ accordingly — "it no longer promises 'Build' in
        its title or on its button, because leaving it no longer starts anything" — but
        this method was missed and still restored the pre-ask-22 "Build". Since a
        preflight runs on every page visit, the __init__ label never survived to be
        seen: the live button read "Build" on a page that builds nothing, one screen
        above the subtitle telling the operator the NEXT screen is where it starts."""
        self._recompute_busy = busy
        try:
            self.wiz.setButtonText(QtWidgets.QWizard.WizardButton.CommitButton,
                                   "Checking Docker…" if busy else "Continue")
        except Exception:
            pass
        self.completeChanged.emit()

    def _join_preflight_worker(self, *_a) -> None:
        if self._preflight_worker is not None and self._preflight_worker.isRunning():
            self._preflight_worker.wait(3000)

    def _aggregate_preflight(self) -> list[str]:
        """WorklistDriver.preflight over the would-be-committed worklist. Materialize can
        raise on an invalid identity — surface that as the single blocking problem.
        Kept for direct/synchronous callers; the live page path runs it off-thread via
        _PreflightWorker so the docker subprocess never stalls the event loop."""
        try:
            drv = WorklistDriver(self.wiz.generator_dir, self._current_worklist(),
                                 host=self.wiz.host, backend=self._backend())
            return drv.preflight()
        except Exception as e:
            return [f"cannot assemble the build: {e}"]

    # ---- device table (flash / keys assignment) ----------------------------------
    def _flash_image_choices(self) -> list[tuple]:
        """[(entry_id, role, platform, domains)] for the per-device Image combo — the
        would-be-committed worklist (mesh = the WorklistPage selection; standalone/
        cloud = the synthesized 1-entry shape, so the combo shows exactly one image
        and the single-image case degrades gracefully). ``domains`` are the cluster
        Domain names attached to the entry (a Domain with an empty images list
        attaches to every image — config.Domain), so the combo reads "be.rpi5
        (beta.example)" and a device is assigned a node WITH its domain, not a bare
        id."""
        try:
            wl = self._current_worklist()
        except Exception:
            return []
        domains = list(getattr(self.wiz.cfg, "domains", ()) or ())
        out = []
        for e in wl.entries:
            attached = tuple(
                d.name for d in domains
                if getattr(d, "name", "") and (
                    not getattr(d, "images", None) or e.id in d.images))
            out.append((e.id, e.role, e.platform, attached))
        return out

    def _keys_gate(self) -> tuple:
        """(allowed, reason) for the table's Keys-USB role: keys_usb is platform-gated
        (x86-only today per PLATFORM_FIELD_SUPPORT) — an assignment the builder would
        silently drop is never offered (the hide-inapplicable honesty rule)."""
        platform = self.wiz.cfg.platform
        return (platform_supports("keys_usb", platform), unsupported_note(platform))

    def _on_device_assignment(self) -> None:
        """A Keys-USB assignment writes THROUGH the existing keys_usb line edit, so
        cfg.keys_usb flows down the pre-existing --keys-usb emission and the command
        preview updates immediately (no new argv path). Un-assigning clears the field
        only while it still equals the assigned dir — never a hand-typed path."""
        ka = self.device_table.keys_assignment()
        assigned = ka[1] if ka else ""
        if assigned:
            if self.keys_usb.text().strip() != assigned:
                self.keys_usb.setText(assigned)
                self._preview()
        elif self._assigned_keys_dir and \
                self.keys_usb.text().strip() == self._assigned_keys_dir:
            self.keys_usb.setText("")
            self._preview()
        self._assigned_keys_dir = assigned
        # setText above is programmatic (no textEdited): the refresh's origin check
        # is what drops a held copy the assignment just displaced. A device-table
        # assignment is deliberately NOT auto-held — the device is a live mounted
        # USB chosen for flashing, and holding is the Browse gesture's contract.
        self._refresh_held_labels()

    def _set_problems(self, problems: list[str]) -> None:
        self._problems = problems
        note = blocked_reason(problems)
        self.blocked_note.setText(note)
        self.blocked_note.setVisible(bool(note))
        try:
            self.wiz.button(QtWidgets.QWizard.WizardButton.CommitButton).setToolTip(note)
        except Exception:
            pass
        self.completeChanged.emit()

    # ---- mesh worklist summary --------------------------------------------------
    def _refresh_worklist_table(self):
        try:
            # workdir: the per-row Show command buttons must show the session -w the real
            # dispatch will use (same honesty rule as the main command pane above).
            self._wl_driver = WorklistDriver(self.wiz.generator_dir, self._current_worklist(),
                                             host=self.wiz.host, backend=self._backend(),
                                             workdir=self._pending_session_workdir())
            self._materialized = self._wl_driver.materialize()
        except Exception as e:
            self._materialized = []
            self._clear_wl_cmd()
            self.worklist_table.setRowCount(0)
            self._set_log(f"Cannot assemble the worklist: {e}")
            return
        # Every rebuild re-materializes the rows, so an argv rendered for the PREVIOUS
        # set can now belong to a row that moved or no longer exists. Clearing here is
        # the same honesty rule the retired cmd_caption existed to enforce. This covers
        # the row VANISHING; _preview() covers the other half (the row staying put while
        # the options under it move) — the pane is invalidated from BOTH.
        self._clear_wl_cmd()
        self.worklist_table.setRowCount(len(self._materialized))
        for i, (entry, mcfg) in enumerate(self._materialized):
            self.worklist_table.setItem(i, 0, QtWidgets.QTableWidgetItem(entry.id))
            self.worklist_table.setItem(i, 1, QtWidgets.QTableWidgetItem(self._facts(entry, mcfg)))
            pkg_btn = QtWidgets.QPushButton("Packages…")
            pkg_btn.clicked.connect(lambda _=False, idx=i: self._open_packages_entry(idx))
            self.worklist_table.setCellWidget(i, 2, pkg_btn)
            prev_btn = QtWidgets.QPushButton("Show command")
            prev_btn.setToolTip("Show this image's exact builder command below the "
                                "table.")
            prev_btn.clicked.connect(lambda _=False, idx=i: self._preview_entry(idx))
            self.worklist_table.setCellWidget(i, 3, prev_btn)
        self.worklist_table.resizeColumnsToContents()

    def _facts(self, entry, mcfg) -> str:
        chips = ["encrypt-root ON" if mcfg.encrypt_root else "encrypt-root off"]
        if entry.role in _GPU_MESH_ROLES:
            chips.append("GPU")
        chips.append(f"{len(mcfg.domains)} domain(s)")
        addn, dropn = len(entry.packages_add.split()), len(entry.packages_drop.split())
        if addn or dropn:
            chips.append(f"+{addn}/−{dropn} pkgs")
        # the per-image hostname (issue #229) — the materialized value, so the review
        # shows exactly what -H this row's build receives (blank = role-derived).
        if mcfg.hostname:
            chips.append(f"hostname {mcfg.hostname}")
        return " · ".join(chips)

    def _clear_wl_cmd(self) -> None:
        """Empty and hide the inline per-row argv pane.

        Called from BOTH ways a rendered row stops being true: ``_refresh_worklist_table``
        (the row was re-materialized — it may have moved or gone) and ``_preview`` (the
        row is still there, but an option edit means its argv was assembled from values
        that have since changed). A stale copy-pasteable command captioned with a real
        image name is worse than an empty pane, and it sits next to the true one."""
        self.wl_cmd.setPlainText("")
        self.wl_cmd.setVisible(False)
        self.wl_cmd_caption.setText("")
        self.wl_cmd_caption.setVisible(False)

    def _preview_entry(self, idx: int):
        """Render ONE worklist row's builder command DIRECTLY UNDER the worklist table.

        History, because the obvious "fix" here is the wrong one twice over. The button
        first shipped writing that row's argv into ``self.cmd`` — the page-wide "Exact
        builder command (advanced)" pane, folded by default and ~1100px down a page whose
        viewport is ~600px tall — so it was reported as doing nothing. The answer then was
        to expand that section and scroll to it, and the operator's verdict on that was
        "the preview button just scrolls the window to the preview tab": moving someone's
        viewport is a side effect, not an answer, and it silently unfolds a section they
        had folded. So the output moved to the button instead of the viewport moving to
        the output — ``wl_cmd`` sits inside ``worklist_group``, already on screen with the
        row that produced it. No scroll, no fold change, and NOT a dialog: this runs from
        a ``clicked`` handler, where a ``QDialog``/``QMessageBox`` would hang the headless
        suite (the page's Packages… button does exec() one, which is exactly the local
        precedent that makes this worth stating).
        """
        if self._wl_driver is None or idx >= len(self._materialized):
            return
        entry, mcfg = self._materialized[idx]
        try:
            self.wl_cmd.setPlainText(self._wl_driver.command_string(mcfg))
        except ValueError as e:
            self.wl_cmd.setPlainText(f"Command error: {e}")
        self.wl_cmd_caption.setText(
            f"Builder command for worklist image {entry.id}:")
        self.wl_cmd_caption.setVisible(True)
        self.wl_cmd.setVisible(True)

    def _open_packages_entry(self, idx: int):
        if idx >= len(self._materialized):
            return
        entry, mcfg = self._materialized[idx]
        dlg = PackagesDialog(self.wiz.generator_dir, mcfg,
                             packages_add=entry.packages_add, packages_drop=entry.packages_drop,
                             parent=self)
        if dlg.exec():
            entry.packages_add = dlg.packages_add
            entry.packages_drop = dlg.packages_drop
            self._refresh_worklist_table()      # re-materialize with the new deltas
            self._preview()

    def _open_packages_single(self):
        self._preview()
        c = self.wiz.cfg
        dlg = PackagesDialog(self.wiz.generator_dir, c,
                             packages_add=c.packages_add, packages_drop=c.packages_drop,
                             extra_packages=c.extra_packages, parent=self)
        if dlg.exec():
            c.packages_add = dlg.packages_add
            c.packages_drop = dlg.packages_drop
            self._preview()

    # ---- builder image ----------------------------------------------------------
    def _build_builder_image(self):
        if self.image_worker and self.image_worker.isRunning():
            return
        self.build_image_btn.setEnabled(False)
        head = "=== building the docker builder image ==="
        self._builder_image_lines.clear()
        self._builder_image_dropped = 0
        self._builder_image_lines.append(head)
        console.write(self.log, "\n" + head)
        self.image_worker = _BuilderImageWorker(self.wiz.driver)
        self.image_worker.line.connect(self._builder_image_line)
        self.image_worker.done.connect(self._builder_image_finished)
        self.image_worker.start()

    def _keep_builder_image_line(self, line: str) -> None:
        lines = self._builder_image_lines
        if len(lines) == lines.maxlen:
            self._builder_image_dropped += 1     # the deque drops the oldest
        lines.append(line)

    def _builder_image_line(self, s: str) -> None:
        self._keep_builder_image_line(
            ansi.strip_ansi(ansi.collapse_carriage_returns(s)))
        console.write(self.log, s)

    def _builder_image_finished(self, code):
        tail = f"=== builder image build exited {code} ==="
        self._keep_builder_image_line(tail)
        console.write(self.log, tail)
        self.build_image_btn.setEnabled(True)
        self._preview()

    def _set_log(self, text: str) -> None:
        """Replace the log pane's status text, keeping the builder-image transcript.

        Every preflight pass rewrites this pane, and the one that follows "Build builder
        image now" (via _preview) used to erase that build's whole output and exit code
        the moment it finished: possibly twenty minutes of docker output, and the only
        record of why it failed. The transcript (its last _BUILDER_IMAGE_KEEP_LINES lines)
        stays on top; the status goes below."""
        if self._builder_image_lines:
            kept = "\n".join(self._builder_image_lines)
            if self._builder_image_dropped:
                kept = (f"=== builder image build: {self._builder_image_dropped} earlier "
                        "lines not shown ===\n" + kept)
            text = kept + "\n\n" + text
        self.log.setPlainText(text)

    # ---- commit -----------------------------------------------------------------
    def isComplete(self) -> bool:
        """The Commit ("Continue") button is enabled only when the aggregate preflight
        is clean (design 3.12) AND no docker probe is in flight (the freeze-fix busy
        state — the button reads 'Checking Docker…' and is disabled until the
        off-thread recompute returns)."""
        return not self._problems and not self._recompute_busy

    def validatePage(self) -> bool:
        """Commit the WorklistConfig and stash the run parameters ProgressPage reads, then
        advance (commit) to the terminal ProgressPage."""
        self._preview()
        if self._no_backend:
            return False                # nothing could run it; the preflight says why
        self.wiz.worklist = self._current_worklist()
        # Refuse an explicit root size below the builder's own derived payload
        # floor (core/root_size_floor.py mirrors the builder tables) — otherwise
        # the doom lands hours later in the .img pre-flight ("Payload NNNN MiB
        # exceeds the ... root partition"). 0 = role default, always accepted;
        # experts can still pass --img-size via Extra builder flags.
        # root_size_floor.entry_errors is the one place the floor is applied: the
        # headless --check reads it too, so the two cannot disagree.
        c = self.wiz.cfg
        self.img_size_err.setVisible(False)
        too_small = root_size_floor.entry_errors(self.wiz.worklist.entries, c)
        if too_small:
            self.img_size_err.setText(too_small[0][1])
            self.img_size_err.setVisible(True)
            return False
        self.wiz.build_backend = self._backend()
        self.wiz.generate_node_keys = (self.gen_keys.isChecked()
                                       if self.wiz.cfg.mode == "mesh" else True)
        # per-device post-build flash plan (default: EMPTY — every row's Role combo
        # defaults to "(none)", so no flashing is ever the commit default). Each
        # assignment stashes the full FlashTarget identity (path + size + model) so
        # ProgressPage can re-run the TOCTOU identity check before writing anything.
        entries = {e.id: e for e in self.wiz.worklist.entries}
        work_dir = (self.wiz.cfg.output_dir
                    or os.path.join(self.wiz.generator_dir, "out"))
        plan = []
        for target, entry_id, flavor in self.device_table.flash_assignments():
            entry = entries.get(entry_id)
            if entry is None:
                continue                # image no longer in the committed worklist
            role = (entry.role if entry.role in flash_targets.FLASH_ROLE_TOKENS
                    else "host")        # flash-disk.sh's --role token set
            plan.append(flash_targets.FlashAssignment(
                target=target, entry_id=entry_id, role=role,
                arch=flash_targets.arch_for_platform(entry.platform),
                work_dir=work_dir, flavor=flavor))
        self.wiz.flash_plan = plan
        # legacy single-target stash kept (always OFF — the table superseded it) so
        # ProgressPage's legacy tuple branch and its tests are untouched.
        self.wiz.flash_after = (False, None)
        return True
