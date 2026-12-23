"""The MDM phone and MDM Quest headset side-flows on the TUI (#519; operator choice
2026-12-22: port them, not decline them).

The GUI pages (``gui/pages/phone.py`` and ``gui/pages/quest.py``) are thin fronts over
``core/phone_wizard.py``, which shells the ONE canonical driver
``scripts/phone-wizard.sh``. So is this screen: it collects the same knobs into the same
:class:`~..core.phone_wizard.PhoneWizardConfig` (``collect()`` here and on the GUI page
build it field for field), lists the same verbs, and runs them through the same core.
Every gate (the fail-closed device catalog, the GrapheneOS signature verify, the
typed-serial flash confirmation, the vault-seed escrow, the quest identity pin and its
per-verb refusals) stays in the bash driver. Nothing here re-implements or skips one.

How a verb runs is the one difference, and it is a property of the face, not a choice:
the GUI streams the read-only verbs into its log and hands the two TTY verbs (``flash``
and ``wizard``) to a terminal emulator. A text face already IS a terminal, so every verb
runs IN IT through :meth:`PhoneWizard.run_here` (the urwid face hands its screen back
first and takes it again after), with the driver's own prompts untouched and
deliberately no ``--yes``. A face that cannot hand over a terminal (a headless test)
gets the exact command to run instead.

The auth key is a secret on both faces: it is typed on a masked line (``a``), shown only
as set or not set, never saved, and never on argv: the core stages it into a 0600
``--authkey-file`` and shreds it after the run.

Commands (one per line; ``back`` returns to the menu of choices, ``q`` quits as
everywhere):

* ``c N`` picks row N of the driver's device catalog, ``c NAME`` types a codename,
  ``c`` alone goes back to "detect at run";
* ``s SERIAL``, ``k DIR`` (keys dir), ``l URL`` (login server), ``r ROLE`` (user, mod,
  admin, superadmin; ``r`` alone = the driver default);
* ``a`` asks for the auth key on the next, masked line (an empty line clears it);
* phone only: ``ch stable|beta|alpha``;
* quest only: ``hu URL``, ``ha APK``, ``hs SHA256``, ``hc NAME`` (Headwind URL, DPC
  APK, signer and configuration), ``x URL`` (the XR-chat room; ``x`` alone turns it
  off), ``t`` toggles the thin desktop, ``ma APK``, ``ms SHA256``, ``th HOSTS``
  (Moonlight and the thin-client hosts, sent only while the thin desktop is on);
* a verb's name runs it: ``wizard``, ``plan``, ``detect`` and the rest listed on screen.
"""
from __future__ import annotations

from typing import TYPE_CHECKING, Callable

from ..core.phone_wizard import PhoneWizard, PhoneWizardConfig

if TYPE_CHECKING:  # pragma: no cover
    from .journey import Journey

__all__ = ["MdmScreen", "PHONE_VERBS", "QUEST_VERBS", "ROLES", "CHANNELS",
           "BACK_COMMAND"]

#: The phone verb set, in the GUI page's order (``PhonePage._VERBS``), labels included.
PHONE_VERBS = (
    ("wizard", "Guided wizard"),
    ("plan", "Plan (dry-run)"),
    ("detect", "Detect"),
    ("fetch", "Fetch + verify"),
    ("flash", "Flash (DESTRUCTIVE)"),
    ("enroll", "Enroll"),
    ("profile", "Profile"),
    ("ingest", "Ingest"),
    ("status", "Status"),
)

#: The quest verb subset (``QuestPage._VERBS``): fetch/flash/attest/profile are absent
#: on purpose; the driver refuses them for --device-class quest with the reason.
QUEST_VERBS = (
    ("wizard", "Guided wizard"),
    ("plan", "Plan (dry-run)"),
    ("detect", "Detect"),
    ("mdm-enroll", "MDM-enroll + chat URL"),
    ("enroll", "Enroll (mesh join)"),
    ("ingest", "Ingest"),
    ("status", "Status"),
)

ROLES = ("user", "mod", "admin", "superadmin")
CHANNELS = ("stable", "beta", "alpha")
BACK_COMMAND = "back"

# command -> PhoneWizardConfig field, for the plain value commands
_PHONE_FIELDS = {"s": "serial", "k": "keys_dir", "l": "login_server"}
_QUEST_FIELDS = {**_PHONE_FIELDS, "hu": "headwind_url", "ha": "headwind_apk",
                 "hs": "headwind_signer", "hc": "headwind_config",
                 "ma": "moonlight_apk", "ms": "moonlight_signer",
                 "th": "thin_desktop_hosts"}


class MdmScreen:
    """One screen for both device classes: ``device_class`` "" is the phone (the
    driver's default class, no flag emitted), "quest" the headset."""

    def __init__(self, slug: str, title: str, device_class: str = ""):
        self.slug = slug
        self.title = title
        self.device_class = device_class
        self.cfg = PhoneWizardConfig(device_class=device_class,
                                     channel="" if self.quest else "stable")
        self.xr_chat_on = False
        self._xr_chat_url = ""
        self._want_key = False
        self.last = ""

    # ── shape ─────────────────────────────────────────────────────────────────────
    @property
    def quest(self) -> bool:
        return self.device_class == "quest"

    @property
    def verbs(self) -> tuple[tuple[str, str], ...]:
        return QUEST_VERBS if self.quest else PHONE_VERBS

    def _fields(self) -> dict[str, str]:
        return _QUEST_FIELDS if self.quest else _PHONE_FIELDS

    def wizard(self, j: "Journey") -> PhoneWizard:
        return PhoneWizard(j.generator_dir, self.collect())

    def collect(self) -> PhoneWizardConfig:
        """The config a run uses: the GUI's ``collect()`` rules. The XR-chat URL rides
        only while it is on, and the Moonlight / thin-client knobs only while the thin
        desktop is on (the driver refuses them without ``--thin-desktop``)."""
        c = self.cfg
        td = bool(c.thin_desktop) and self.quest
        return PhoneWizardConfig(
            device_class=self.device_class,
            codename=c.codename, channel=c.channel, serial=c.serial,
            keys_dir=c.keys_dir, login_server=c.login_server, role=c.role,
            auth_key=c.auth_key,
            headwind_apk=c.headwind_apk, headwind_signer=c.headwind_signer,
            headwind_url=c.headwind_url, headwind_config=c.headwind_config,
            xr_chat_url=self._xr_chat_url if (self.quest and self.xr_chat_on) else "",
            thin_desktop=td,
            moonlight_apk=c.moonlight_apk if td else "",
            moonlight_signer=c.moonlight_signer if td else "",
            thin_desktop_hosts=c.thin_desktop_hosts if td else "",
        )

    # ── screen protocol ───────────────────────────────────────────────────────────
    def enter(self, j: "Journey") -> None:  # noqa: ARG002
        self._want_key = False

    def secret_input(self, j: "Journey") -> bool:  # noqa: ARG002
        return self._want_key

    def prompt(self, j: "Journey") -> str:  # noqa: ARG002
        if self._want_key:
            return "auth key (hidden; Enter alone clears it)> "
        return f"{self.slug}> "

    def lines(self, j: "Journey") -> list[str]:
        pw = self.wizard(j)
        ok, why = pw.available()
        what = ("a USB-connected Meta Quest 3/3S, enrolled as it is (Horizon OS is not "
                "reflashed)" if self.quest else
                "a USB-connected Google Pixel, flashed with verified GrapheneOS")
        out = [f"Onboard {what} as an MDM-managed mesh device. No image is built.",
               "The driver owns every gate; each verb runs in this terminal with its "
               "own prompts.", ""]
        if not ok:
            out += [f"! {ln}" for ln in why.splitlines()] + [""]
        cat = pw.device_catalog()
        c = self.cfg
        out.append(f"  c   device      {c.codename or '(detect at run)'}")
        if cat:
            out += [f"        {i}. {name} ({cn})" for i, (cn, name) in enumerate(cat, 1)]
        if not self.quest:
            out.append(f"  ch  channel     {c.channel or 'stable'}")
        out.append(f"  s   serial      {c.serial or '(auto when one device is connected)'}")
        out.append(f"  k   keys dir    {c.keys_dir or '(none)'}")
        out.append(f"  l   login       {c.login_server or '(the keys-dir login-server file)'}")
        out.append(f"  a   auth key    {'set (hidden)' if c.auth_key else '(not set)'}")
        out.append(f"  r   role        {c.role or '(driver default)'}")
        if self.quest:
            out += [
                f"  hu  Headwind URL       {c.headwind_url or '(driver HMDM_URL env)'}",
                f"  ha  Headwind DPC APK   {c.headwind_apk or '(none)'}",
                f"  hs  Headwind signer    {c.headwind_signer or '(none)'}",
                f"  hc  Headwind config    {c.headwind_config or '(none)'}",
                f"  x   XR-chat URL        "
                f"{(self._xr_chat_url or '(no URL)') if self.xr_chat_on else 'off'}",
                f"  t   thin desktop       {'on' if c.thin_desktop else 'off'}",
            ]
            if c.thin_desktop:
                out += [
                    f"  ma  Moonlight APK      {c.moonlight_apk or '(none)'}",
                    f"  ms  Moonlight signer   {c.moonlight_signer or '(none)'}",
                    f"  th  thin-client hosts  {c.thin_desktop_hosts or '(none)'}",
                ]
        out += ["", "verbs (type the name to run it here):"]
        out += [f"  {verb:<11} {label}" for verb, label in self.verbs]
        out += ["", f"  {BACK_COMMAND:<11} the menu of choices"]
        if self.last:
            out += ["", self.last]
        return out

    def feed(self, j: "Journey", line: str) -> None:
        if self._want_key:
            self._want_key = False
            self.cfg.auth_key = line.strip()
            j.status = "auth key set (kept in memory only)" if self.cfg.auth_key \
                else "auth key cleared"
            return
        line = line.strip()
        if not line:
            return
        if line.lower() == BACK_COMMAND:
            j.goto("mode")
            return
        cmd, _, arg = line.partition(" ")
        cmd = cmd.lower()
        arg = arg.strip()
        verbs = {v for v, _ in self.verbs}
        if cmd in verbs and not arg:
            self._run(j, cmd)
            return
        if cmd == "a" and not arg:
            self._want_key = True
            return
        if cmd == "c":
            self._set_codename(j, arg)
            return
        if cmd == "r":
            if arg and arg not in ROLES:
                j.status = f"role must be one of {', '.join(ROLES)} (or r alone for the default)"
                return
            self.cfg.role = arg
            return
        if cmd == "ch" and not self.quest:
            if arg not in CHANNELS:
                j.status = f"channel must be one of {', '.join(CHANNELS)}"
                return
            self.cfg.channel = arg
            return
        if self.quest and cmd == "x":
            self.xr_chat_on = bool(arg)
            self._xr_chat_url = arg
            return
        if self.quest and cmd == "t" and not arg:
            self.cfg.thin_desktop = not self.cfg.thin_desktop
            return
        field = self._fields().get(cmd)
        if field is not None:
            setattr(self.cfg, field, arg)
            return
        j.status = (f"unknown command {line!r}: a field letter with a value, a verb "
                    f"name, or {BACK_COMMAND}")

    # ── helpers ───────────────────────────────────────────────────────────────────
    def _set_codename(self, j: "Journey", arg: str) -> None:
        if not arg:
            self.cfg.codename = ""
            return
        if arg.isdigit():
            cat = self.wizard(j).device_catalog()
            n = int(arg)
            if not 1 <= n <= len(cat):
                j.status = f"no catalog row {n} (the catalog has {len(cat)})"
                return
            self.cfg.codename = cat[n - 1][0]
            return
        # a typed codename is used verbatim; the driver refuses one not in its catalog
        self.cfg.codename = arg

    def _run(self, j: "Journey", verb: str) -> None:
        pw = self.wizard(j)
        ok, why = pw.available()
        if not ok:
            j.status = why
            return
        shown = pw.command_string(verb)
        if pw.cfg.auth_key and verb != "flash":
            shown += " --authkey-file <a 0600 file, shredded after the run>"

        def here() -> None:
            print(f"$ {shown}")
            rc = pw.run_here(verb)
            self.last = f"last run: {verb} exited {rc}" + ("" if rc == 0 else " (see above)")
            print(f"\n{verb} exited {rc}")
            input("press Enter to return to the Studio...")

        j.request_external(here, hint=pw.command_string(verb))


def run_external_or_hint(j: "Journey", run_external: "Callable | None") -> None:
    """Hand the journey's pending terminal run to the face. ``run_external`` is the
    face's suspend-run-resume wrapper; without one (a headless face) the journey says
    which command to run instead and nothing is spawned."""
    fn, hint = j.take_external()
    if fn is None:
        return
    if run_external is None:
        j.status = ("this face cannot hand over the terminal — run it yourself:\n"
                    f"  {hint or '(no command)'}")
        return
    run_external(fn)
