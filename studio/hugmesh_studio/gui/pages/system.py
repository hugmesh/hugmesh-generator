"""SystemPage — the identity BAKED INTO THIS IMAGE.

Three families, in the order an operator meets them:

1. **Host identity** (``-H``/``-T``/``-u``; G26) — hostname, timezone, default account.
   ASK 9: all three arrive PRESELECTED with what the build would produce anyway
   (``core.config.derive_hostname`` / ``derive_default_user`` transcribe the builders'
   own role switches; the timezone comes from this build host via ``core.timezones``),
   and the timezone is a DROPDOWN over the host's real tz database rather than a free
   text box a typo can ruin. Since 2026-08-26 the DEFAULT ACCOUNT row is withheld from
   the images where it asked the same question HomePage's "Local user" already asks —
   i.e. a desktop image whose builder is ACTUALLY handed ``--local-user``. Every other
   image (a node, and a plain ARM desktop, which receives neither flag) keeps the row,
   because there ``-u`` is the only channel for naming the baked account. See
   ``default_user_is_local_user``.
   ISSUE #229: on a MESH worklist the hostname is PER IMAGE. The base config carries
   one ``hostname`` and every materialized image used to inherit it, so a name typed
   once named every node the same thing; the page used to dodge that by refusing to
   prefill and leaving the field blank, which meant no node could be named at all.
   Now the names live on the worklist ENTRIES (``WorklistEntry.hostname``): a
   multi-row worklist replaces the single Hostname row with one editor per image
   (placeholder = the role-derived name that row bakes when left blank), a one-row
   worklist keeps the plain field but still writes the entry, and ``validatePage``
   blanks the base so no single value can ride onto every node again. Timezone and
   the default account stay mesh-wide — the issue accepts both.
2. **Who the image is built for** (``--person-role``; G18) — ASK 7. Moved here from the
   bottom of the superadmin Users TABLE, where a per-IMAGE build-time control sat under
   an "Add user / Remove selected" button row and read as "which of the accounts above
   owns this". It belongs with the other things baked into the image; see
   ``_PERSON_ROLE_*`` below for the label/description rewrite and
   ``config.person_role_applies`` for the reachability gate that replaces "show it and
   let the builder warn-and-ignore it".
3. **Node fallback login** (``--user-password``/``--root-password``; G27) — ASK 10: an
   explicit OPT-IN, unchecked by default, whose password fields do not exist on screen
   until it is ticked and are wiped the moment it is un-ticked. The builders now IGNORE
   both flags (no password is baked; a keyless node's fallback login gets a random
   one-time password and is not an administrator without --local-admin), and the notes
   on screen say so.

Kept separate from NetworkPage (mesh/brand plane) and HomePage (local login /
encryption). Registration: StudioWizard/WIZARD_PAGE_SLUGS register this page under the
slug "system" (between "users" and "home") — the page itself only needs a wiz-like
object exposing ``.cfg``, so tests can instantiate it directly.

Qt duality: the venv is PySide6 but the operator runs PyQt6, where an exception escaping
a slot calls qFatal and kills the Studio. Every slot here (`_optin_toggled`,
`_person_role_changed`) is exception-guarded for that reason.
"""
from __future__ import annotations

import sys
import traceback
from types import SimpleNamespace

from ..qt import Qt, QtWidgets
from ...core import timezones
from ...core.config import (
    PERSON_ROLE_CHOICES, derive_default_user, derive_hostname, image_class,
    person_role_applies,
)
from ...core.validate import username_problem, validate_domain_name
from ...core.worklist import derived_hostname, duplicate_hostnames, resolve_hostname
from ._gating import (
    capability_allows_flow, clear_unsupported, gate_widgets, gate_widgets_role_class,
    platform_supports,
)
from ._scroll import scrollable
from ._widgets import _row

# Node fallback creds are only MEANINGFUL when an x86 node-class image is being built
# (the mesh flow — gated on the worklist's checked entries, see _node_creds_apply). On
# a personal Standalone or a cloud desktop — all desktop-class — the group is HIDDEN
# entirely (spec 3, mirroring #348's "hide inapplicable options"), not shown
# greyed/irrelevant.
_NODE_CREDS_REASON = (
    "Node fallback login applies to mesh NODE images only — a desktop image logs in "
    "with the local user set on the Home step. Hidden here; reappears on the mesh flow.")

# ── the DUPLICATE ACCOUNT NAME (operator report, 2026-08-26: "standalone menu is asking
# same questions seemingly multiple times") ──────────────────────────────────────────
# Two pages asked for one account. This page's "Default user" is -u/--user; HomePage's
# "Local user" (the NEXT page) is --local-user. They collapse into ONE name only where
# the builder is actually TOLD the local user, because the collapse is the builder's own
# line `[ -n "${LOCAL_USER}" ] && DEFAULT_USER="${LOCAL_USER}"`
# (build-x86-host-stage4.sh:1913, verified with sed -n '1733p'; its ARM twins are
# build-rpi5-stage4.sh:1329, build-jetson-stage4.sh:597, build-frite-stage4.sh:594,
# build-orangepi5-stage4.sh:625 and the four orangepi-zero/lts builders). On those
# images the operator typed one account twice and the argv carried both
# "--local-user alex" and "--user alex" — and an operator who never opened this page
# emitted no -u at all, i.e. merely WALKING the wizard added a redundant flag.
#
# WHERE --local-user IS ACTUALLY EMITTED — the half the first cut of this rule assumed
# instead of reading, and the half that makes the difference:
#   * x86: UNCONDITIONAL. `_x86_args` SEEDS the argv list with it —
#     `a: list[str] = ["--role", self.role, "--env", self.env, "--local-user",
#     self.local_user]` (config.py:3545).
#   * ARM: CONDITIONAL. `_arm_common_args` emits it only under
#     `if self.standalone or self.local_user != default_local_user() or self.local_pass:`
#     (config.py:3175).
# So a PLAIN ARM DESKTOP (rpi5-desktop / jetson-desktop / orangepi4-lts …: no
# --standalone, the Studio's own default account name, no local password) receives
# NEITHER flag. Hiding -u there deduplicated nothing — it DELETED the only channel the
# operator had for naming the baked account, and the image silently fell back to the
# builder's own DEFAULT_USER ("pi" on rpi5) while the wizard went on displaying the
# local user's name. MEASURED on cloud/rpi5/rpi5-desktop, full offscreen wizard walk,
# before this narrowing:
#     --role desktop --board rpi5 --env test --hostname hugmesh-rpi5-desktop
#     --timezone America/Los_Angeles --compress --resume --encrypt-root ...
# — no --user, no --local-user anywhere in it. Same loss through materialize() on a mesh
# worklist of desktop rows: rpi5-desktop.rpi5 lost `--user pi`, jetson-desktop.jetson
# lost `--user jetson`.
#
# Hence default_user_is_local_user() below asks BOTH halves, per IMAGE: desktop-class
# AND "--local-user really reaches THIS builder". The second half is not re-spelled here
# — derive_default_user() is its single implementation (its layer 2 IS the two emitter
# lines above, and the ask-9 drift-guard test re-derives it from a real to_cli_args()),
# so the gate is phrased as "would the builder's DEFAULT_USER already be cfg.local_user?"
_DUP_USER_REASON = (
    "On this image the account is the \"Local user\" on the next step — the build passes "
    "it as --local-user and the builder makes that the image's default account, so "
    "asking for a second name here would emit --user with the same value. Still offered "
    "on cluster-node images, and on ARM desktops that never receive --local-user, where "
    "this row is the only way to name the baked account. Cleared when you leave the "
    "page.")


# ── ask 7 — the person-role rewrite ──────────────────────────────────────────────────
# Old label, verbatim: "This device's person role". Nothing on the page said what a
# "person role" was, what it decided, or that it is baked at BUILD time; the only
# explanation was a tooltip, which is the exact failure mode NetworkPage's tri-state
# legend already documents ("the meaning existed only as a hover tooltip, which nobody
# hovers").
#
# What the value ACTUALLY does today, verified against origin/main rather than against
# the intent in the docs:
#   * build-x86-host-stage4.sh:4356 writes it to /etc/hugmesh/identity-role inside the
#     `elif ${ROLE_CLIENT}` branch (:4589) — i.e. person-device images only;
#   * `superadmin` (and only superadmin, and only when NOT --standalone) ALSO bakes
#     /etc/hugmesh/device-password-required (:4613-4614). That marker IS consumed:
#     specs/etc/keys-provision/provision.sh:395 (`provision_device_password()`, gated on
#     the marker at :396) makes the device demand a SEPARATE device password at first
#     boot from a salted+hashed value on the KEYS USB. A real hardening behaviour, not a
#     label;
#   * it tags the ARTIFACT FILENAME: ROLE_TAG="${ROLE}-${PERSON_ROLE}${-domain}" (:6455,
#     and the --print-plan twin at :2014);
#   * on a cluster NODE role the builder warns "--person-role/--domains are ignored"
#     (:1723), and --unaffiliated hard-CONFLICTS with it (:1414).
#
# AND WHAT IT DOES NOT DO, which the first cut of this page claimed: the identity-role
# marker is NOT read by the shipped first-boot path. `git grep identity-role` finds one
# writer (the builder), one reader (tests/qemu/verify-client.sh:199, a verification
# probe, :199), and nothing in specs/etc/keys-provision/provision.sh — which reads the
# SIBLING `domains` marker, not this one, to render the desktop-governance tie
# (docs/CLIENT-IMAGES.md:98-101). CLIENT-IMAGES.md is explicit that the Casdoor desktop
# login is still future work ("A later provision_casdoor_desktop() will wire the OIDC
# desktop login"). So the text below says "stamped ... nothing reads it yet", because
# telling an operator it binds their account today would be inventing a semantic — the
# exact thing ask 7 asks us not to do.
_PERSON_ROLE_LABEL = "Account tier of the person this image is for"

_PERSON_ROLE_INTRO = (
    "Stamped into the image at build time as /etc/hugmesh/identity-role and into the "
    "artifact's filename, so you can tell whose device an image is. It GRANTS nothing: "
    "the actual rights live on the account in the identity provider, and nothing in the "
    "first-boot provisioning reads this marker yet. The ONE tier that changes what gets "
    "built is superadmin — see below.")

# Per-option prose. Shown live under the picker (and as the item tooltip) — never
# tooltip-only. 'derive' is listed first because it is the historical default.
_PERSON_ROLE_HELP = {
    "derive": ("Decide it for me — the first user's role from the Users step on a mesh "
               "desktop client, or superadmin on a mesh build. Nothing is passed to the "
               "builder, which defaults a client image to 'user'."),
    "user": ("Ordinary member. Signs in and uses the mesh; no administrative surfaces. "
             "Label only — this tier changes nothing about the image."),
    "mod": ("Moderator. Community/content moderation powers on top of an ordinary "
            "member. Label only — this tier changes nothing about the image."),
    "admin": ("Domain administrator. Runs ONE domain — its users, its services. Label "
              "only — this tier changes nothing about the image."),
    "superadmin": ("Whole-mesh owner. THE ONE TIER THAT CHANGES THE IMAGE: the device "
                   "demands a SEPARATE device password at first boot, taken from a "
                   "salted+hashed value on the KEYS USB and never baked into the image. "
                   "(Not applied to a standalone desktop, which has no mesh account.)"),
}

_PERSON_ROLE_HIDDEN_REASON = (
    "Only person-device images carry an account tier. This image is a cluster node (or "
    "an unaffiliated/standalone desktop), where the builder warns that --person-role is "
    "ignored — so the wizard does not offer a knob whose value would be discarded.")

# ── ask 9 — what the three identity fields say when they are prefilled ────────────────
_IDENTITY_HINT = (
    "Prefilled with exactly what this build would produce if you left them blank — the "
    "hostname and account name come from the builder's own defaults for this role and "
    "board, the timezone from this machine. Edit any of them to override.")

_MESH_HOSTNAME_NOTE = (
    "This worklist builds {count} images and each bakes its own hostname, so the name "
    "is set per image below. Leave a row blank to keep that node's role-derived name "
    "(shown in grey).")

# Two rows whose DERIVED names coincide (pki.x86 + pki.rpi5 both derive hugmesh-pki):
# not refused — the builder has always produced that pair — but said out loud, with
# the fix one keystroke away.
_MESH_HOSTNAME_DERIVED_DUP = (
    " Note: {ids} would all derive {name} — name at least one of them.")

# The inline refusals (validatePage runs headless in tests; a modal here would hang
# them — the module docstring's rule). Names the row, so the fix is obvious.
_HOSTNAME_BAD = ("{rid}: {value!r} is not a valid hostname — lower-case letters, digits, "
                 "dots and hyphens, each label starting and ending alphanumeric.")
_HOSTNAME_DUP = ("Two images cannot share a hostname: {detail}. Give each its own name, "
                 "or blank one so it takes its role-derived name.")

_MESH_USER_NOTE = (
    "Mesh builds bake ONE default account per image and the boards in this worklist do "
    "not agree on it, so this is left blank on purpose: each node keeps its own "
    "builder DEFAULT_USER — {names}. Typing a name here would give EVERY node in the "
    "worklist that same account, overriding each board's own default.")


def _muted(text: str) -> QtWidgets.QLabel:
    lab = QtWidgets.QLabel(text)
    lab.setWordWrap(True)
    lab.setStyleSheet("color: gray;")
    return lab


def default_user_is_local_user(cfg, wiz=None) -> bool:
    """True when ``--local-user`` IS this flow's baked default account, so a separate
    ``-u/--user`` row would ask the same question twice.

    TWO conditions, both required. The second was missing until 2026-08-26 and cost the
    ARM desktops their account knob outright — see ``_DUP_USER_REASON`` for the measured
    argv:

    1. **Desktop-class**, asked of the WHOLE FLOW (``capability_allows_flow``) rather
       than of the shared mesh base — the same reason ``_node_creds_apply`` reads the
       worklist entries: WorklistPage stamps the base role from ``entries[0]``, and two
       mesh roles are desktop-class, so a base-keyed test would hide the row (and clear
       ``user``) for a whole worklist because one desktop row happened to be listed
       first. ALL, not ANY: the base rides onto every entry, so the row must stay while
       ANY row still needs -u.
    2. **``--local-user`` is actually emitted for that image.** Not a restatement of the
       emitters (that would be a third copy of the condition): ``derive_default_user``
       already IS that mirror — x86 unconditional (``_x86_args``, config.py:3545), ARM
       conditional (``_arm_common_args``, config.py:3175) — and it is drift-guarded
       against a real ``to_cli_args()``. "The builder's DEFAULT_USER already equals
       ``cfg.local_user``" is true exactly where the flag rides, which is exactly where
       -u would be the duplicate.

    Condition 2 is probed PER ROW with that row's platform, never off the base:
    WorklistPage forces the base platform to "x86", where condition 2 is unconditionally
    true — keying it on the base would hide the row for an all-ARM desktop worklist, the
    single case it exists to protect. The name/posture inputs (``local_user`` /
    ``standalone`` / ``local_pass``) come off the BASE on purpose: nothing per-entry ever
    strips them (``WorklistConfig._materialize_one`` deepcopies the base and
    ``clear_role_class_fields`` touches only the theme/home families), so the base value
    is what every row will emit. Only the three ``ImageAxes`` attributes are read off
    ``img`` itself, which is what ``test_services_section`` pins.

    Module-level and shared with ``pages/home.py`` (which uses it to say, on the login
    group, that the account is also the image's default user) so the two pages cannot
    disagree about which one is asking — and so that note can never claim a flag the
    argv lacks."""
    local = (getattr(cfg, "local_user", "") or "").strip()
    if not local:
        # Nothing for -u to be a duplicate OF: with no local user there is no name to
        # inherit, so keep the row — it is the only remaining channel.
        return False
    standalone = bool(getattr(cfg, "standalone", False))
    local_pass = getattr(cfg, "local_pass", "") or ""

    def _local_user_is_this_images_default(img) -> bool:
        if image_class(img.mode, img.role) != "desktop":
            return False
        return derive_default_user(SimpleNamespace(
            platform=img.platform, local_user=local,
            standalone=standalone, local_pass=local_pass)) == local

    return capability_allows_flow(_local_user_is_this_images_default, cfg, wiz)


def _log_swallowed(where: str) -> None:
    """A guarded slot failed: record it loudly on stderr but keep the Studio alive —
    under PyQt6 the alternative is qFatal killing the whole process."""
    print(f"system page: swallowed exception in {where}", file=sys.stderr)
    traceback.print_exc(file=sys.stderr)


class SystemPage(QtWidgets.QWizardPage):
    def __init__(self, wiz):
        super().__init__()
        self.wiz = wiz
        self.setTitle("System identity")
        self.setSubTitle("The host identity baked into this node/desktop image — "
                         "hostname, timezone, default account and who the image is for.")
        # Scrolls (pages/_scroll.py): a mesh worklist gives one hostname row per image,
        # and with seven images the page's minimum (410 px) passed the 405 px page of
        # the 942x552 netbook window. Qt then squeezed every editor below its own height
        # and cut the placeholder names in half (GUI-13).
        lay = scrollable(self)
        lay.addWidget(_muted(_IDENTITY_HINT))
        self.hostname = QtWidgets.QLineEdit()
        self.hostname.setPlaceholderText("Leave blank to use the role-derived hostname")
        self.hostname.setToolTip("Sets the baked hostname — the -H/--hostname builder flag.")
        # the ROW is what a multi-image worklist hides (orphan-caption rule, as for
        # user_row below): the per-image editors replace it, caption and all.
        self.hostname_row = _row("Hostname", self.hostname)
        lay.addWidget(self.hostname_row)
        # Shown only on a multi-image mesh worklist, where ONE hostname would name every
        # node the same thing: explains the per-image editors below (issue #229).
        self.hostname_note = QtWidgets.QLabel("")
        self.hostname_note.setWordWrap(True)
        self.hostname_note.setStyleSheet("color: #a65d00;")
        self.hostname_note.setVisible(False)
        lay.addWidget(self.hostname_note)
        # ── per-IMAGE hostnames (issue #229) ──────────────────────────────────────────
        # One editor per worklist row, rebuilt on every visit (the rows follow the
        # worklist). Each editor's PLACEHOLDER is the role-derived name that row bakes
        # when left blank, so the derivation stays visible without being baked; its
        # text is the row's own WorklistEntry.hostname. validatePage writes each onto
        # its entry and blanks the base — see _commit_hostname_rows.
        self.hostname_rows = QtWidgets.QWidget()
        self._hostname_rows_lay = QtWidgets.QVBoxLayout(self.hostname_rows)
        self._hostname_rows_lay.setContentsMargins(0, 0, 0, 0)
        self.hostname_edits: dict[str, QtWidgets.QLineEdit] = {}   # entry id -> editor
        self.hostname_rows.setVisible(False)
        lay.addWidget(self.hostname_rows)
        # the inline refusal — a label, never a modal (validatePage runs headless).
        self.hostname_error = QtWidgets.QLabel("")
        self.hostname_error.setWordWrap(True)
        self.hostname_error.setStyleSheet("color: #c62828;")
        self.hostname_error.setVisible(False)
        lay.addWidget(self.hostname_error)
        # ASK 9: a DROPDOWN over the host's real tz database (core/timezones reads
        # /usr/share/zoneinfo through the stdlib at runtime — no network, no bundled
        # list), not a free-text box. Non-editable on purpose: an editable combo is
        # still free text, which is what the operator asked to be rid of. Qt's
        # type-ahead search makes a ~600-entry list navigable from the keyboard.
        self.timezone = QtWidgets.QComboBox()
        self._zones = timezones.available()
        self.timezone.addItems(self._zones)
        self.timezone.setToolTip("Sets the system timezone — the -T/--timezone builder flag.")
        lay.addWidget(_row("Timezone", self.timezone))
        self.user = QtWidgets.QLineEdit()
        self.user.setPlaceholderText("Default account name (leave blank for the builder default)")
        self.user.setToolTip("The baked default account — the -u/--user builder flag "
                             "(distinct from --local-user).")
        # the ROW is the gate target, not the bare edit: hiding the edit alone would
        # strand its "Default user" caption — network.py's orphan-caption rule, stated
        # on the egress section there ("_row()'s 'Egress VPN' caption … is not a gate
        # member"); named rather than cited by line, because a line range in another
        # module goes stale on that module's next edit.
        self.user_row = _row("Default user", self.user)
        lay.addWidget(self.user_row)
        # The default account's inline refusal, right under its row — the hostname
        # refusal's twin (a label, never a modal: validatePage runs headless). Its own
        # label rather than hostname_error, which sits two rows up under a different
        # field. Text names the CAPTION ("Default user"), never the config field: the
        # Review page used to say "invalid local_user", which is the Home step's field.
        self.user_error = QtWidgets.QLabel("")
        self.user_error.setObjectName("user_error")
        self.user_error.setWordWrap(True)
        self.user_error.setStyleSheet("color: #c62828;")
        self.user_error.setVisible(False)
        lay.addWidget(self.user_error)
        # The default-account twin of hostname_note: shown only where the worklist's
        # boards derive DIFFERENT accounts, which is exactly where a single prefilled
        # value would override each ARM builder's own DEFAULT_USER (see _seed_user).
        self.user_note = QtWidgets.QLabel("")
        self.user_note.setWordWrap(True)
        self.user_note.setStyleSheet("color: #a65d00;")
        self.user_note.setVisible(False)
        lay.addWidget(self.user_note)

        # ── ask 7: the person-role picker, in its own titled group ───────────────────
        self.person_box = QtWidgets.QGroupBox("Who this image is for")
        pl = QtWidgets.QVBoxLayout(self.person_box)
        pl.addWidget(_muted(_PERSON_ROLE_INTRO))
        self.person_role = QtWidgets.QComboBox()
        self.person_role.addItems(("derive", *PERSON_ROLE_CHOICES))
        for i in range(self.person_role.count()):
            self.person_role.setItemData(
                i, _PERSON_ROLE_HELP.get(self.person_role.itemText(i), ""),
                Qt.ItemDataRole.ToolTipRole)
        self.person_role.setToolTip(
            "The person-role this CLIENT image is tied to at build time "
            "(--person-role). 'derive' = the highest tier held by users[0] in "
            "cloud mode, superadmin in mesh mode. Ignored by the builder on "
            "cluster NODE roles.")
        self.person_role_row = _row(_PERSON_ROLE_LABEL, self.person_role)
        pl.addWidget(self.person_role_row)
        # The chosen option's consequence, ON THE PAGE — the whole point of ask 7.
        self.person_role_help = _muted("")
        pl.addWidget(self.person_role_help)
        self.person_role.currentTextChanged.connect(self._person_role_changed)
        lay.addWidget(self.person_box)

        # ── node FALLBACK credentials (G27) ──────────────────────────────────────────
        # Without these, a GUI-built mesh fleet ships the builder's DEFAULT credentials.
        # x86 only — rpi5's equivalents are deprecated no-ops. Shown ONLY on the mesh
        # (node-class) flow; hidden on desktop images (spec 3 clarity narrowing).
        self.creds = QtWidgets.QGroupBox("Node fallback login (mesh nodes)")
        cl = QtWidgets.QVBoxLayout(self.creds)
        # ASK 10: the OPT-IN. Unchecked by default; the password fields below do not
        # exist on screen until it is ticked. Never pre-filled, never logged, and
        # un-ticking wipes both boxes (see _optin_toggled) so a value typed and then
        # abandoned cannot be submitted from a hidden field.
        self.creds_optin = QtWidgets.QCheckBox(
            "Set console/rescue passwords for these node images")
        cl.addWidget(self.creds_optin)
        cl.addWidget(_muted(
            "Off by default, and it changes nothing on the image: the builders ignore "
            "these two passwords. A node booted without a KEYS stick gets a fallback "
            "login with a random one-time password on the console, and that account "
            "is NOT an administrator. To administer a node, provision it with a KEYS "
            "stick, or build it with --local-admin on the builder command line."))
        self.creds_fields = QtWidgets.QWidget()
        fl = QtWidgets.QVBoxLayout(self.creds_fields)
        fl.setContentsMargins(0, 0, 0, 0)
        self.creds_note = QtWidgets.QLabel(
            "Passed as --user-password / --root-password, which the builders ignore: "
            "no password is baked into the image and root stays locked. Never written "
            "to a saved config, and cleared if you un-tick the box above.")
        self.creds_note.setWordWrap(True)
        fl.addWidget(self.creds_note)
        self.user_password = QtWidgets.QLineEdit()
        self.user_password.setEchoMode(QtWidgets.QLineEdit.EchoMode.Password)
        self.user_password.setPlaceholderText("hashed at build time; NOT saved to configs")
        fl.addWidget(_row("User password", self.user_password))
        # Typed twice, like the root password below: a mistyped user password is hashed
        # into the image and only found when the console login fails.
        self.user_password_confirm = QtWidgets.QLineEdit()
        self.user_password_confirm.setObjectName("user_password_confirm")
        self.user_password_confirm.setEchoMode(QtWidgets.QLineEdit.EchoMode.Password)
        self.user_password_confirm.setPlaceholderText("type the same user password again")
        fl.addWidget(_row("Confirm user password", self.user_password_confirm))
        self.user_password_error = QtWidgets.QLabel("")
        self.user_password_error.setObjectName("user_password_error")
        self.user_password_error.setWordWrap(True)
        self.user_password_error.setStyleSheet("color: #c62828;")
        self.user_password_error.setVisible(False)
        fl.addWidget(self.user_password_error)
        self.root_password = QtWidgets.QLineEdit()
        self.root_password.setEchoMode(QtWidgets.QLineEdit.EchoMode.Password)
        self.root_password.setPlaceholderText("hashed at build time; NOT saved to configs")
        fl.addWidget(_row("Root password", self.root_password))
        # Typed twice, like the Home step's Login Password: a mistyped root password is
        # baked into the image (hashed) and only found when the console login fails.
        self.root_password_confirm = QtWidgets.QLineEdit()
        self.root_password_confirm.setObjectName("root_password_confirm")
        self.root_password_confirm.setEchoMode(QtWidgets.QLineEdit.EchoMode.Password)
        self.root_password_confirm.setPlaceholderText("type the same root password again")
        fl.addWidget(_row("Confirm root password", self.root_password_confirm))
        self.root_password_error = QtWidgets.QLabel("")
        self.root_password_error.setObjectName("root_password_error")
        self.root_password_error.setWordWrap(True)
        self.root_password_error.setStyleSheet("color: #c62828;")
        self.root_password_error.setVisible(False)
        fl.addWidget(self.root_password_error)
        self.creds_fields.setVisible(False)          # ask 10: hidden until opted in
        cl.addWidget(self.creds_fields)
        self.creds_optin.toggled.connect(self._optin_toggled)
        lay.addWidget(self.creds)
        lay.addStretch(1)

    # ---- slots (guarded: PyQt6 qFatals on an exception escaping a slot) --------------
    def _optin_toggled(self, on: bool) -> None:
        """Show/hide the credential fields, and WIPE them when the opt-in goes off.

        The wipe is the security half of ask 10: without it a password typed, then
        de-selected, would sit invisible in the widget and be collected by
        validatePage/collect_all on the next Next — submitted from a control the
        operator can no longer see."""
        try:
            on = bool(on)
            self.creds_fields.setVisible(on)
            if not on:
                self.user_password.clear()
                self.user_password_confirm.clear()
                self.user_password_error.setVisible(False)
                self.root_password.clear()
                self.root_password_confirm.clear()
                self.root_password_error.setVisible(False)
        except Exception:                    # noqa: BLE001 — see the module docstring
            _log_swallowed("_optin_toggled")

    def _person_role_changed(self, text: str = "") -> None:
        """Refresh the on-page description of the selected account tier (ask 7)."""
        try:
            self.person_role_help.setText(_PERSON_ROLE_HELP.get(text or "", ""))
        except Exception:                    # noqa: BLE001 — see the module docstring
            _log_swallowed("_person_role_changed")

    # ---- ask 9: honest seeds ---------------------------------------------------------
    def _worklist_hostnames(self, c) -> list[tuple[str, str]]:
        """``(entry id, derived hostname)`` for each worklist row — [] outside mesh.

        Each row is probed with ITS OWN role/platform/board, not the shared base: the
        WorklistPage pins the base role to the first checked row and forces the base
        platform to "x86", so deriving off the base would report one node's name for
        all of them."""
        wl = getattr(self.wiz, "worklist", None)
        if c.mode != "mesh" or wl is None or not wl.entries:
            return []
        # core.worklist.derived_hostname is the ONE implementation — the model's own
        # collision check and the TUI table read it too, so a placeholder shown here
        # cannot disagree with the name materialize() refuses on.
        return [(e.id, derived_hostname(e, c.brand)) for e in wl.entries]

    def _mesh_rows(self, c) -> list:
        """The mesh worklist's entries — [] outside mesh (or before a worklist exists,
        which is how the page is driven in the direct-instantiation unit tests)."""
        wl = getattr(self.wiz, "worklist", None)
        if c.mode != "mesh" or wl is None or not wl.entries:
            return []
        return list(wl.entries)

    def _seed_hostname(self, c) -> None:
        """Prefill the hostname with what the build would derive — and on a MESH
        worklist, ask it PER IMAGE (issue #229).

        * no worklist (standalone/cloud): the single field, seeded from the config's
          own value else the derived name, exactly as before;
        * one worklist row: the same single field, but it edits THAT ROW's
          ``WorklistEntry.hostname`` (seeded from the row, else the base, else the
          derived name) — the argv is unchanged, the value just lives on the entry;
        * two or more rows: the single field is hidden and one editor per image takes
          its place, each seeded with the EXPLICIT name that row would bake today
          (its entry, else the base) and placeholdered with the name the builder
          derives when it is left blank. With a blank base nothing is prefilled: the
          old page refused to prefill precisely because one value would have named
          every node, and the derived names are visible as placeholders. A NON-blank
          base (a loaded pre-#229 envelope's one-for-all value) is shown on every
          row it was going to name, so Next refuses it by name instead of the page
          dropping it silently."""
        self.hostname_error.setVisible(False)
        rows = self._mesh_rows(c)
        if len(rows) > 1:
            self._build_hostname_rows(c, rows)
            self.hostname.clear()
            self.hostname_row.setVisible(False)
            self.hostname_rows.setVisible(True)
            self.hostname_note.setVisible(True)
            return
        self.hostname_rows.setVisible(False)
        self.hostname_row.setVisible(True)
        self.hostname_note.setVisible(False)
        if rows:
            explicit = resolve_hostname(rows[0], c.hostname)
            self.hostname.setText(explicit or self._worklist_hostnames(c)[0][1])
            return
        self.hostname.setText(c.hostname or derive_hostname(c))

    def _build_hostname_rows(self, c, rows) -> None:
        """(Re)build the per-image editors for ``rows`` (see _seed_hostname). The
        previous visit's editors are torn down first: the worklist may have changed."""
        while self._hostname_rows_lay.count():
            item = self._hostname_rows_lay.takeAt(0)
            w = item.widget()
            if w is not None:
                w.setParent(None)
                w.deleteLater()
        self.hostname_edits = {}
        derived = dict(self._worklist_hostnames(c))
        for e in rows:
            edit = QtWidgets.QLineEdit()
            edit.setText(resolve_hostname(e, c.hostname))
            edit.setPlaceholderText(derived.get(e.id, ""))
            edit.setToolTip(
                f"The hostname baked into the {e.id} image — its own -H/--hostname "
                f"builder flag. Blank = the role-derived {derived.get(e.id, '')!r}.")
            self._hostname_rows_lay.addWidget(_row(e.id, edit))
            self.hostname_edits[e.id] = edit
        note = _MESH_HOSTNAME_NOTE.format(count=len(rows))
        # the derived-name coincidence, said out loud (never refused: the builder has
        # always produced that pair, and the explicit-name check below is the guard
        # that matters)
        by_name: dict[str, list[str]] = {}
        for e in rows:
            if not resolve_hostname(e, c.hostname):
                by_name.setdefault(derived.get(e.id, ""), []).append(e.id)
        for name, ids in by_name.items():
            if name and len(ids) > 1:
                note += _MESH_HOSTNAME_DERIVED_DUP.format(ids=", ".join(ids), name=name)
        self.hostname_note.setText(note)

    def _hostname_ok(self, rid: str, value: str) -> bool:
        """True when ``value`` is a legal hostname; otherwise show the SAME inline
        ``hostname_error`` the per-image editors use and return False.

        Never a modal: a QMessageBox reached from validatePage hangs a headless run,
        so every refusal on this page is a label plus a Next that does not advance."""
        try:
            validate_domain_name(value)
        except ValueError:
            self.hostname_error.setText(_HOSTNAME_BAD.format(rid=rid, value=value))
            self.hostname_error.setVisible(True)
            return False
        self.hostname_error.setVisible(False)
        return True

    def _commit_hostname_rows(self, c, rows) -> bool:
        """Write the per-image editors onto their entries (issue #229) and blank the
        base hostname so no single value can ride onto every node. False (with the
        reason on ``hostname_error``, inline) when a name is malformed or two images
        would bake the same name — the same two checks materialize() applies
        (validate_identity / _assert_unique_hostnames), caught here where the operator
        can fix them instead of at Build time."""
        by_id = {e.id: e for e in rows}
        for rid, edit in self.hostname_edits.items():
            e = by_id.get(rid)
            if e is None:
                continue
            value = edit.text().strip()
            if value and not self._hostname_ok(rid, value):
                return False
            e.hostname = value
        c.hostname = ""
        # explicit-vs-explicit AND explicit-vs-derived, both from the model now: a
        # typed name equal to what another blank row derives is the same collision
        # once built, and duplicate_hostnames() knows both halves, so this page and
        # `--config` on the CLI refuse exactly the same worklists.
        dups = duplicate_hostnames(rows, "", c.brand)
        if dups:
            detail = "; ".join(f"{name!r} on {', '.join(dict.fromkeys(ids))}"
                               for name, ids in dups.items())
            self.hostname_error.setText(_HOSTNAME_DUP.format(detail=detail))
            self.hostname_error.setVisible(True)
            return False
        self.hostname_error.setVisible(False)
        return True

    def _worklist_default_users(self, c) -> list[tuple[str, str]]:
        """``(entry id, derived default account)`` for each worklist row — [] outside
        mesh. Probed per row with ITS OWN platform, for the same reason
        ``_worklist_hostnames`` is: the WorklistPage forces the base platform to "x86",
        and ``derive_default_user`` is platform-keyed (x86 resolves to --local-user,
        every ARM board to its own DEFAULT_USER)."""
        wl = getattr(self.wiz, "worklist", None)
        if c.mode != "mesh" or wl is None or not wl.entries:
            return []
        return [(e.id, derive_default_user(SimpleNamespace(
                    platform=e.platform, local_user=c.local_user,
                    standalone=bool(getattr(c, "standalone", False)),
                    local_pass=c.local_pass)))
                for e in wl.entries]

    def _seed_user(self, c) -> None:
        """Prefill the default account with what the build would derive — EXCEPT on a
        mesh worklist whose rows do not agree, where one baked value would override
        every ARM board's own DEFAULT_USER.

        This is the hostname field's guard, applied to the field that was missing it.
        Seeding off the BASE config (which the WorklistPage pins to x86) resolved to
        cfg.local_user and then rode `-u alex` onto every row — a be.rpi5 row that
        emitted nothing before, and whose builder defaults to 'pi', silently changed
        account. derive_default_user's own docstring says the ARM builders "keep the
        platform account otherwise"; that is only true while nothing bakes -u."""
        if c.user:
            self.user.setText(c.user)
            self.user_note.setVisible(False)
            return
        names = [n for _id, n in self._worklist_default_users(c)]
        if len(set(names)) > 1:
            self.user.clear()
            self.user_note.setText(
                _MESH_USER_NOTE.format(names=", ".join(sorted(set(names)))))
            self.user_note.setVisible(True)
            return
        self.user_note.setVisible(False)
        self.user.setText(names[0] if names else derive_default_user(c))

    def _seed_timezone(self, c) -> None:
        """Preselect the config's zone, else this host's (``core.timezones``). A loaded
        zone the host's tz database does not know is APPENDED rather than silently
        rewritten — the same rule the Users page uses for an undefined domain."""
        want = c.timezone or timezones.default_timezone()
        i = self.timezone.findText(want)
        if i < 0:
            self.timezone.addItem(want)
            i = self.timezone.count() - 1
        self.timezone.setCurrentIndex(i)

    def _node_creds_apply(self, c) -> bool:
        """True when the node fallback credentials are meaningful for this FLOW: some
        image being built is a node-class role on a builder that actually parses
        --user-password/--root-password (x86 today, per PLATFORM_FIELD_SUPPORT).

        Mesh keys on the WORKLIST ENTRIES, never the base config: WorklistPage sets
        the base role to the FIRST checked row (catalog order — a desktop row like
        rpi5-desktop can precede an x86 node row like edge_ai) and forces the base
        platform to "x86" regardless of the rows. Keying on the base would therefore
        (a) hide+clear the creds while an x86 node image that CONSUMES them is being
        built (emission loss, order-dependent), and (b) show them on an all-ARM
        worklist where no entry receives the flags. Per-entry, both stay honest."""
        wl = getattr(self.wiz, "worklist", None)
        if c.mode == "mesh" and wl is not None and wl.entries:
            return any(image_class(c.mode, e.role) == "node"
                       and platform_supports("user_password", e.platform)
                       for e in wl.entries)
        return (image_class(c.mode, c.role) == "node"
                and platform_supports("user_password", c.platform))

    def initializePage(self):
        c = self.wiz.cfg
        self._seed_hostname(c)
        self._seed_timezone(c)
        self._seed_user(c)
        self.user_error.setVisible(False)    # a refusal from an earlier visit is stale
        # ask 7: the tier round-trips; an out-of-range value falls back to 'derive'
        self.person_role.setCurrentText(c.person_role if c.person_role in PERSON_ROLE_CHOICES
                                        else "derive")
        self._person_role_changed(self.person_role.currentText())
        # ask 10: the opt-in reflects whether a credential is actually held. Secrets are
        # never saved (SECRET_FIELDS), so a reloaded config always arrives un-opted-in —
        # which is the correct, safe reading of "no credentials are set".
        self.creds_optin.setChecked(bool(c.user_password or c.root_password))
        self._optin_toggled(self.creds_optin.isChecked())
        self.user_password.setText(c.user_password)
        self.user_password_confirm.setText(c.user_password)
        self.user_password_error.setVisible(False)
        self.root_password.setText(c.root_password)
        self.root_password_confirm.setText(c.root_password)
        self.root_password_error.setVisible(False)
        # hostname/timezone/user are all-platform (-H/-T/-u, every builder); only
        # the fallback credentials are x86-only — greyed per the capability table
        # (G10 pattern) instead of silently dropping the values from an ARM argv.
        gate_widgets(c.platform, {
            "user_password": [self.user_password, self.user_password_confirm],
            "root_password": [self.root_password, self.root_password_confirm],
        })
        # person-role: HIDE (not grey) wherever the builder would discard it — a cluster
        # node, an unaffiliated/standalone desktop, or a platform with no --person-role
        # flag at all. Two axes, so both reasons stay accurate.
        gate_widgets_role_class(self.person_box, person_role_applies(c),
                                _PERSON_ROLE_HIDDEN_REASON, hide=True)
        gate_widgets(c.platform, {"person_role": self.person_role_row})
        # role-class + platform HIDE (spec 3, #348 idiom): the whole group is shown ONLY
        # when the fallback creds are meaningful — a node-class image (mesh flow) on the
        # x86 builder. Hidden entirely on desktop images (standalone/cloud) and on ARM,
        # rather than showing a greyed/irrelevant field. Re-gated every visit so it
        # reappears if a node role is later in scope; emission preserved by the clear
        # in validatePage plus clear_unsupported.
        gate_widgets_role_class(self.creds, self._node_creds_apply(c),
                                _NODE_CREDS_REASON, hide=True)
        # ── the duplicate account name (see _DUP_USER_REASON) ────────────────────────
        # HIDE only where HomePage's "Local user" REALLY becomes this image's default
        # account — i.e. where --local-user is emitted (x86 always; ARM only under
        # _arm_common_args' condition, config.py:3175). A plain ARM desktop receives
        # neither flag, so it keeps the row: there -u is the only channel. Run AFTER
        # _seed_user so the honest-blank note it may have raised is respected on the
        # flows that keep the row; the field is BLANKED here (the shape _seed_user's own
        # disagreeing-worklist arm uses) so nothing can be submitted from a control the
        # operator cannot see, and validatePage resets c.user to its dataclass default.
        # Re-gated every visit: a switch to a node (or plain-ARM-desktop) flow brings the
        # row, its seed and its emission straight back.
        dup_user = default_user_is_local_user(c, self.wiz)
        gate_widgets_role_class(self.user_row, not dup_user, _DUP_USER_REASON, hide=True)
        if dup_user:
            self.user.clear()
            self.user_note.setVisible(False)

    def validatePage(self):
        c = self.wiz.cfg
        prior_user = c.user        # put back if -u is refused below (never written through)
        # hostname: per IMAGE on a mesh worklist (issue #229) — the entries carry it
        # and the base is blanked; the single field only writes the config outside
        # mesh. Refusals are inline (hostname_error), never modal.
        rows = self._mesh_rows(c)
        if len(rows) > 1:
            if not self._commit_hostname_rows(c, rows):
                return False
        elif rows:
            # ONE mesh row: the single field still writes the entry, but it gets the
            # same inline refusal the multi-row editors get. Without this the page
            # accepted a malformed name here and only materialize() rejected it, one
            # page later, as "Cannot assemble the worklist" — the check the operator
            # needed was on the field they typed into.
            value = self.hostname.text().strip()
            if value and not self._hostname_ok(rows[0].id, value):
                return False
            rows[0].hostname = value
            c.hostname = ""
        else:
            value = self.hostname.text().strip()
            if value and not self._hostname_ok(f"{c.role}.{c.platform}", value):
                return False
            c.hostname = value
        c.timezone = self.timezone.currentText().strip()
        c.user = self.user.text().strip()
        # ...and the emission half of the duplicate-account gate: with the row hidden,
        # -u goes back to its ImageConfig default ("" = "emit nothing", exactly what an
        # operator who never opened this page produced). Safe ONLY because the predicate
        # now also requires that --local-user actually reaches this builder — it is the
        # flag that then carries the account, so the built image is unchanged and only
        # the redundant -u goes. On any image where --local-user is NOT emitted the row
        # stays visible and this clear never fires, which is what keeps a LOADED config's
        # `user` from being silently rewritten on a flow that has no other channel.
        if default_user_is_local_user(c, self.wiz):
            c.user = ""
        # ask 10: nothing about the credentials is collected unless the operator opted
        # in. Belt & braces with the wipe in _optin_toggled — the collect itself carries
        # the gate, so even a widget left populated by some other path emits nothing.
        prior_root = c.root_password
        prior_user_pw = c.user_password
        root_mismatch = False
        user_pw_mismatch = False
        if self.creds_optin.isChecked():
            c.user_password = self.user_password.text()
            if c.user_password and c.user_password != self.user_password_confirm.text():
                user_pw_mismatch = True
                c.user_password = prior_user_pw
            c.root_password = self.root_password.text()
            # the root password must be typed the same twice; a mismatch is refused
            # below (after every other field is collected) and never written through
            if c.root_password and c.root_password != self.root_password_confirm.text():
                root_mismatch = True
                c.root_password = prior_root
        else:
            c.user_password = ""
            c.root_password = ""
        # ask 7: the tier, and the same platform clear the Users page used to apply —
        # a value picked while an x86 platform was selected must not linger once the
        # platform has no --person-role flag.
        pr = self.person_role.currentText()
        c.person_role = "" if pr == "derive" else pr
        clear_unsupported(c, ("person_role",))
        # ...and the role-class/mode clear: person_role_applies is the same predicate
        # to_cli_args uses, so a tier picked before a mode/role change can never survive
        # into a flow that would discard it (or, for --unaffiliated, hard-conflict).
        if not person_role_applies(c):
            c.person_role = ""
        # x86-only fields — force-clear on every other platform so a stale secret
        # typed while platform was x86 can never linger into the live command for
        # an ARM build (never saved to configs regardless: SECRET_FIELDS).
        clear_unsupported(c, ("user_password", "root_password"))
        # role-class clear (belt & braces, mirroring the HomePage node/desktop clear):
        # blank the creds ONLY when NO image in this flow consumes them — a desktop
        # image, or a mesh worklist with no x86 node row (per-entry strip would drop
        # them silently anyway). NEVER cleared while any x86 node entry is checked,
        # even when the base role is a desktop row (emission guard). Emission-safe:
        # no desktop golden sets these (they default "" there), and to_cli_args only
        # emits them non-empty + x86.
        if not self._node_creds_apply(c):
            c.user_password = ""
            c.root_password = ""
        # The allowlist validate_identity applies to -u, applied HERE on the GATED value:
        # c.user is "" wherever the row is hidden (the duplicate-account clear above), so
        # a value the operator cannot see is never refused, and a typed one is refused
        # under the field it was typed into instead of as "Cannot assemble this build:
        # invalid local_user" at Review. LAST, after every other field is collected:
        # collect_all() re-runs validatePage and ignores its answer, so an early return
        # here would silently drop the person role and the credentials from the config.
        # A refused value is put back rather than left in the config (the hostname
        # refusal's "never written through" rule), so a Back-and-switch-flow cannot
        # carry it to Review on a flow that hides this row.
        problem = username_problem("Default user", c.user) if c.user else ""
        self.user_error.setText(problem)
        self.user_error.setVisible(bool(problem))
        self.root_password_error.setText(
            "The two root passwords do not match. Type the same password in both boxes."
            if root_mismatch else "")
        self.root_password_error.setVisible(root_mismatch)
        self.user_password_error.setText(
            "The two user passwords do not match. Type the same password in both boxes."
            if user_pw_mismatch else "")
        self.user_password_error.setVisible(user_pw_mismatch)
        if problem:
            c.user = prior_user
            return False
        return not (root_mismatch or user_pw_mismatch)
