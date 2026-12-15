"""HomePage — split into its two natural groups: HOME PROVISIONING (home mode/
device/backup + archive/seed extras + the per-user eCryptfs home) which is a
DESKTOP-class surface gated by ``home_options_allowed`` (spec 7 — nodes are root-
encrypted, they have no separately-provisioned home), and DISK ENCRYPTION (LUKS2
root + unlock factors) plus the local-login group, which stay in ALL modes. The
external media-data device keeps its own x86-only platform gate."""
from __future__ import annotations

import os
from dataclasses import MISSING

from ..qt import QtCore, QtWidgets
from ._scroll import scrollable
from ._widgets import fold_into
from ...core import cross_dracut
from ...core import login_password
from ...core.config import (
    HOME_DESKTOP_FIELDS, PLATFORM_LABELS, ImageConfig, encrypt_root_always,
    external_media_applies, home_options_allowed, image_class, local_login_applies,
    standalone_login_problem,
)
from ...core.validate import username_problem
from ...core.worklist import resolve_encrypt_root
from ._gating import (
    capability_allows_flow,
    clear_unsupported,
    gate_widgets,
    gate_widgets_role_class,
    out_of_scope_note_flow,
    platform_supports,
    scope_allows_flow,
    unsupported_group_note,
)
# Two axis rules this page must ANSWER THE SAME WAY as the pages that own them, rather
# than re-implement: "is this image unaffiliated" (BrandingPage, which gates the whole
# identity/look split on it) and "is --local-user already this image's default account"
# (SystemPage, which hides its own -u row on exactly that predicate).
from .branding import unaffiliated_image
from .system import default_user_is_local_user
from ._widgets import _file_picker, _row

# the media-data combo's leave-the-builder-default sentinel (the builder default is
# ON — an explicit "on" still emits --media-data so a brand.conf override loses)
_MEDIA_DEFAULT = "(builder default: on)"

# HOME_DESKTOP_FIELDS is desktop-class (spec 7): greyed+cleared on node/mesh images.
_HOME_ROLE_CLASS_REASON = (
    "Home provisioning applies to desktops only — nodes are root-encrypted; homes "
    "are not separately provisioned or encrypted. Cleared when you leave the page.")

# ASK 11, verbatim: "your login/standalone account doesnt belong on mesh builds, keep that
# to the desktop mesh track". The group is hidden, not greyed, for the same reason the
# home group is: a greyed control still advertises a decision, and there is no decision
# here — a cluster node's console credentials are SystemPage's "Node fallback login (mesh
# nodes)" group, which is a different pair of flags with a different lifetime.
_LOCAL_LOGIN_REASON = (
    "This is the DESKTOP login for a personal image — the account you sit down at. The "
    "images in this build are cluster nodes, which log in over SSO or with the users "
    "on their KEYS stick. Without a KEYS stick a node gets a fallback console login "
    "with a random one-time password, and it is not an administrator. Not offered "
    "here so one concept is not asked twice.")

# The Steam/Vaults media device: desktop-class for the same builder reason as the egress
# VPN row (see core.config.external_media_applies) — a node would emerge the package set
# for a session it does not have.
_MEDIA_ROLE_CLASS_REASON = (
    "An external Steam-library / Vaults data device belongs to a desktop image. On a "
    "cluster node the builder still emerges the media-data package set "
    "(packages-media-data.list) for a desktop session that never exists, so the wizard "
    "does not offer it here. Cleared when you leave the page.")

# ── the stack seed on an UNAFFILIATED image (operator report, 2026-08-26) ────────────
# "Seed stack code" offers none|repos|stack|mesh, and anything but "none" seeds the
# HugMesh stack into the home — which is affiliation, not look. It was visible AND
# enabled on the unaffiliated flow, where every non-"none" value makes to_cli_args()
# raise (config.py:3517 "home_seed_code (seeds the HugMesh stack into the home)")
# and the builder exits 1 (build-x86-host-stage4.sh:1591). A control whose only outcomes
# are "leave it alone" or "break the build" is not a choice: hidden, and reset to the
# dataclass default in validatePage.
_UNAFFILIATED_SEED_REASON = (
    "An unaffiliated image carries no HugMesh stack to seed — the builder hard-errors "
    "on any --home-seed-code but 'none' for this role. Not offered here; reset to "
    "'none' when you leave the page.")

# ASK: HomePage and SystemPage were asking for one account twice (see
# system.default_user_is_local_user). SystemPage's "Default user" row is hidden wherever
# --local-user really becomes the image's default account, so THIS group has to say what
# became of it — otherwise the -u knob just disappears with no account of where the value
# comes from.
#
# Shown on EXACTLY that predicate, never on "is this a desktop": on a plain ARM desktop
# --local-user is not emitted at all (config.py:3175's condition is false), so the first
# cut of this note claimed a flag the argv did not contain while the image quietly kept
# the builder's own DEFAULT_USER ("pi" on rpi5). The row is still offered on SystemPage
# there, so there is nothing for this note to explain either.
_LOCAL_USER_IS_DEFAULT_NOTE = (
    "This account is also the image's BAKED DEFAULT USER: this build passes it as "
    "--local-user and the builder makes that the image's DEFAULT_USER, so the System "
    "step does not ask for a second name.")

# What the 'Administrator' box means, said under it for both states (keyed by the box).
# Unticked is the default (operator rule: the local login account is not an
# administrator unless asked), and on a standalone image or a keyless boot root is
# locked as well, so the note says plainly that no local account can use sudo.
LOCAL_ADMIN_NOTE = {
    False: "Not an administrator: this account cannot use sudo. On a standalone image, "
           "or a boot without a KEYS stick, root is locked too, so no local account on "
           "the device can administer it. Tick 'Administrator' (with a Login Password) to "
           "make this account the one that can.",
    True: "Administrator: this account may use sudo on every image built here.",
}

# Plain-language description of each home mode (the four values were opaque; each is a
# different way the local user's home is provisioned into the built image). Keyed by the
# combo's stored value strings — DO NOT change the keys (they are the emitted --home-mode).
_HOME_MODE_HELP = {
    "create": "create — provision a FRESH empty home for the local user (the default).",
    "adopt": "adopt — reuse an EXISTING home partition/device already on the target "
             "(set 'Home Device' below to a LABEL= / UUID= / /dev path).",
    "archive": "archive — bake a home TARBALL straight into the image (set 'Home Archive "
               "(Bake In)' below). Use this to copy THIS machine's home into the build.",
    "restore": "restore — restore the home from a backup archive at install time "
               "(set 'Home Backup (Restore)' below).",
}

# ── the "copy a home" hints, per host OS ─────────────────────────────────────────────
# Every example below is a Linux command run on the machine whose home it is: tar from
# /home, a bash script that reads Portage's world file. On the native Windows Studio
# (the MSI) "this machine" has no /home and no Portage, so the Linux wording told the
# user to archive a home that does not exist. There the hints say where the file has to
# come from instead; the fields, flags and the preset itself are the same on both.
_LINUX_HOME_HINTS = {
    "copy_label": "Copy This Machine's Home Folder…",
    "copy_tip": (
        "Preset: sets Home Mode = archive and points you at 'Home Archive (Bake In)' "
        "(a tarball of an existing home, e.g. tar czf home.tgz -C /home you) and, "
        "optionally, 'Seed Packages From' (a package list to reinstall your apps)."),
    "archive_mode": _HOME_MODE_HELP["archive"],
    "backup_tip": (
        "For Home Mode 'restore': an encrypted full-home backup made with "
        "scripts/archive-home.sh --full --encrypt (--home-backup). Type 'auto' to "
        "detect the backup on any attached USB device at install time."),
    "archive_tip": (
        "For Home Mode 'archive': a tarball of an existing home (e.g. tar czf "
        "home.tgz -C /home you), bundled into the installer ISO and unpacked into "
        "the new user's home (--include-home-archive)."),
    "seed_packages_tip": (
        "A package list appended to the build's package sets (--seed-packages-from) "
        "— reinstalls this machine's apps in the image. Make one with "
        "scripts/seed-packages-from-running-system.sh."),
}
_WINDOWS_HOME_HINTS = {
    "copy_label": "Bake In a Linux Home Folder…",
    "copy_tip": (
        "Preset: sets Home Mode = archive and points you at 'Home Archive (Bake In)' "
        "and, optionally, 'Seed Packages From'. A Windows user folder cannot be baked "
        "in: make the home tarball on the Linux machine whose home it is (there: tar "
        "czf home.tgz -C /home <user>), copy it here, and pick it below."),
    "archive_mode": (
        "archive — bake a home TARBALL straight into the image (set 'Home Archive "
        "(Bake In)' below). The tarball comes from the Linux machine whose home it "
        "is; a Windows user folder is not a Linux home."),
    "backup_tip": (
        "For Home Mode 'restore': an encrypted full-home backup made on the Linux "
        "machine whose home it is, with scripts/archive-home.sh --full --encrypt "
        "(--home-backup). Type 'auto' to detect the backup on any attached USB device "
        "at install time."),
    "archive_tip": (
        "For Home Mode 'archive': a tarball of an existing Linux home, made on that "
        "Linux machine (there: tar czf home.tgz -C /home <user>) and copied here, e.g. "
        "C:\\Users\\<you>\\Downloads\\home.tgz. It is bundled into the installer ISO "
        "and unpacked into the new user's home (--include-home-archive)."),
    "seed_packages_tip": (
        "A package list appended to the build's package sets (--seed-packages-from) "
        "— reinstalls a Gentoo machine's apps in the image. It is made ON that running "
        "Gentoo system with scripts/seed-packages-from-running-system.sh (it reads "
        "Portage's world file, so it cannot describe this Windows PC); copy the list "
        "here and pick it, e.g. C:\\Users\\<you>\\Downloads\\packages.list."),
}


def home_hints(osname: str | None = None) -> dict[str, str]:
    """The copy-a-home button label and tooltips for this host. ``osname`` is
    ``os.name`` unless a test passes another; Linux gets its original text."""
    return dict(_WINDOWS_HOME_HINTS if (osname or os.name) == "nt" else _LINUX_HOME_HINTS)

# ── per-field help for the widgets gate_widgets() itself targets ─────────────────────
# gate_widgets/gate_widgets_role_class rewrite their target's tooltip on EVERY visit
# ("" while the field is live), so a tooltip set once in __init__ is wiped on the first
# initializePage — the reason this page showed "no setting info" at all (issue #230).
# These constants are re-asserted after the gates run (initializePage's tail): a gate
# reason always wins; the field's own explanation returns wherever the gates left "".
# Fields whose help sits on their _row() caption wrapper need none of this — no gate
# ever writes those wrappers' tooltips.
_ENCRYPTED_HELP = (
    "Prepares per-user eCryptfs on top of the LUKS2 root (--home-encrypted): the login "
    "stack is wired so an eCryptfs home unwraps with the login password. Moving the "
    "home INTO eCryptfs is not automatic yet: an administrator runs "
    "'ecryptfs-migrate-home -u <user>' as root while that user is logged out. The "
    "LUKS2 root already encrypts the whole disk.")
_SEED_HELP = (
    "Seeds the HugMesh source tree into ~/hugmesh-stack (--home-seed-code). none — "
    "nothing is seeded. repos — the code only. stack — the code plus a docker-compose "
    "runner for the whole stack. mesh — the stack plus joining an existing tailnet as "
    "a dockerized mesh node.")
_KEYFILE_HELP = (
    "Where the keyfile comes from:\n"
    "  boot — the BUILD generates a random 4 KiB keyfile (build host\n"
    "    /dev/urandom) onto the installer ISO; the installer enrolls it as a\n"
    "    SECOND LUKS keyslot and installs it to the ESP as /boot/cryptroot.key\n"
    "    for unattended unlock. A recovery copy lands in the work dir\n"
    "    (<image>.luks-keyfile — stash it on a KEYS USB). The install-time\n"
    "    passphrase keyslot still works. Note: the ESP is unencrypted, so a\n"
    "    stolen whole disk auto-unlocks — choose (off) for theft protection.\n"
    "  login — no keyfile is generated at build; a marker makes it a PAM\n"
    "    factor enrolled at first login (desktop images only).\n"
    "  (off) — no keyfile anywhere; boot prompts for the passphrase chosen\n"
    "    at install time.")
_YUBIKEY_HELP = (
    "Extra FIDO2/YubiKey unlock factor (--unlock-yubikey):\n"
    "  boot — the installer enrolls the key as a LUKS2 FIDO2 unlock\n"
    "    (systemd-cryptenroll; the key must be plugged in at install time).\n"
    "  login — a pam_u2f login factor (desktop images only).\n"
    "  (off) — no YubiKey factor.")


class HomePage(QtWidgets.QWizardPage):
    def __init__(self, wiz):
        super().__init__()
        self.wiz = wiz
        self.setTitle("Home Folder, Encryption, and Login")
        self.setSubTitle("Provision the user's home folder, encrypt the target root disk "
                         "(LUKS2), and set the local login for this desktop.")
        lay = scrollable(self)
        # ---- Home provisioning (desktop-class; role-class gated) -----------------
        #
        # Per-field help lives on the _row() WRAPPERS (caption + widget as one hover
        # target), NOT on the inner widgets: gate_widgets() rewrites the inner widget's
        # tooltip on every visit ("" when the platform supports the field), so a static
        # tooltip set on the widget itself is wiped on the first initializePage — which
        # is exactly how this page shipped with no setting info at all (issue #230). Qt
        # help events propagate to the parent when the child has no tooltip of its own,
        # so a greyed field still explains its greying (inner tooltip) while the caption
        # keeps explaining the field.
        self.home_box = QtWidgets.QGroupBox("Home Provisioning")
        hl = QtWidgets.QVBoxLayout(self.home_box)
        # GUI-24: the PLATFORM gate greys every field in this box on an ARM builder,
        # and until this note the only explanation was a hover tooltip on each dead
        # control. Said on the page, first thing in the box. Inside the box on purpose:
        # on a node flow the role-class gate hides the box, and home_hidden_note (below
        # it) is the one that speaks, so the two notes can never both show.
        self.home_platform_note = QtWidgets.QLabel("")
        self.home_platform_note.setWordWrap(True)
        self.home_platform_note.setStyleSheet("color: gray;")
        self.home_platform_note.setVisible(False)
        hl.addWidget(self.home_platform_note)
        self.mode = QtWidgets.QComboBox()
        self.mode.addItems(["create", "adopt", "archive", "restore"])
        self.mode_row = _row("Home Mode", self.mode)
        self.mode_row.setToolTip(
            "How the local user's home folder is provisioned into the built image "
            "(--home-mode). The selected mode is explained below.")
        hl.addWidget(self.mode_row)
        # per-mode plain-language help (updates on selection) — the four modes were opaque
        self.mode_help = QtWidgets.QLabel("")
        self.mode_help.setWordWrap(True)
        self.mode_help.setStyleSheet("color: gray;")
        hl.addWidget(self.mode_help)
        self.mode.currentTextChanged.connect(self._mode_changed)
        # one-click preset for the reported "copy this machine's home folder" flow: it
        # selects archive mode (bake a home tarball INTO the image) and points at the
        # include-home-archive / seed-packages-from fields below. It only nudges the
        # controls — the user still picks the tarball, so nothing runs or copies here.
        hints = self._hints = home_hints()
        self.copy_home_btn = QtWidgets.QPushButton(hints["copy_label"])
        self.copy_home_btn.setToolTip(hints["copy_tip"])
        self.copy_home_btn.clicked.connect(self._preset_copy_home)
        hl.addWidget(self.copy_home_btn)
        self.device = QtWidgets.QLineEdit()
        self.device.setPlaceholderText("LABEL=… | UUID=… | /dev/… (adopt)")
        self.device_row = _row("Home Device", self.device)
        self.device_row.setToolTip(
            "For Home Mode 'adopt': the existing home partition the installer mounts at "
            "/home without formatting (--home-device). LABEL=…, UUID=…, or a /dev path.")
        hl.addWidget(self.device_row)
        self.backup = QtWidgets.QLineEdit()
        bbtn = self.backup_browse = _file_picker(self, self.backup, "Home Backup",
                                                 "Backup (*.tar* *.gpg *.enc)")
        w = QtWidgets.QWidget(); h = QtWidgets.QHBoxLayout(w); h.setContentsMargins(0, 0, 0, 0)
        h.addWidget(self.backup, 1); h.addWidget(bbtn)
        self.backup_row = w   # greyed as one unit (line edit + Browse…) per platform
        self.backup_labeled_row = _row("Home Backup (Restore)", w)
        self.backup_labeled_row.setToolTip(hints["backup_tip"])
        hl.addWidget(self.backup_labeled_row)
        self.encrypted = QtWidgets.QCheckBox("Per-user eCryptfs home (on top of LUKS root)")
        self.encrypted.setToolTip(_ENCRYPTED_HELP)
        hl.addWidget(self.encrypted)
        self.seed = QtWidgets.QComboBox()
        self.seed.addItems(["none", "repos", "stack", "mesh"])
        # the ROW is a gate target too (the unaffiliated hide below): hiding the bare
        # combo strands its "Seed Stack Code" caption over an empty slot —
        # network.py's orphan-caption rule, stated on the egress section there
        # ("_row()'s 'Egress VPN' caption … is not a gate member"); named rather than
        # cited by line so it cannot go stale on that module's next edit.
        self.seed_row = _row("Seed Stack Code", self.seed)
        self.seed_row.setToolTip(_SEED_HELP)
        hl.addWidget(self.seed_row)
        # home extras (G31): bake a home archive into the image (what makes
        # home_mode=archive actually work), seed code from a local checkout instead
        # of cloning, and seed the binpkg set from a package list — x86-only, greyed
        # as line-edit+Browse… row units like the backup row above.
        self.include_archive = QtWidgets.QLineEdit()
        abtn = self.include_archive_browse = _file_picker(
            self, self.include_archive, "Home Archive to Bake In",
            "Archive (*.tar* *.tgz *.gpg *.enc)")
        w = QtWidgets.QWidget(); h = QtWidgets.QHBoxLayout(w); h.setContentsMargins(0, 0, 0, 0)
        h.addWidget(self.include_archive, 1); h.addWidget(abtn)
        self.include_archive_row = w
        self.include_archive_labeled_row = _row("Home Archive (Bake In)", w)
        self.include_archive_labeled_row.setToolTip(hints["archive_tip"])
        hl.addWidget(self.include_archive_labeled_row)
        self.seed_code_from = QtWidgets.QLineEdit()
        sbtn = self.seed_code_from_browse = _file_picker(
            self, self.seed_code_from, "Seed Home Code From a Local Checkout", directory=True)
        w = QtWidgets.QWidget(); h = QtWidgets.QHBoxLayout(w); h.setContentsMargins(0, 0, 0, 0)
        h.addWidget(self.seed_code_from, 1); h.addWidget(sbtn)
        self.seed_code_from_row = w
        self.seed_code_from_labeled_row = _row("Seed Code From (Dir)", w)
        self.seed_code_from_labeled_row.setToolTip(
            "Sources the seeded stack code from this local checkout or tarball instead "
            "of cloning at first run (--home-seed-code-from). Only used when Seed Stack "
            "Code is not 'none'.")
        hl.addWidget(self.seed_code_from_labeled_row)
        self.seed_packages = QtWidgets.QLineEdit()
        pbtn = self.seed_packages_browse = _file_picker(
            self, self.seed_packages, "Seed Packages List",
            "Package list (*.txt *.list);;All files (*)")
        w = QtWidgets.QWidget(); h = QtWidgets.QHBoxLayout(w); h.setContentsMargins(0, 0, 0, 0)
        h.addWidget(self.seed_packages, 1); h.addWidget(pbtn)
        self.seed_packages_row = w
        self.seed_packages_labeled_row = _row("Seed Packages From", w)
        self.seed_packages_labeled_row.setToolTip(hints["seed_packages_tip"])
        hl.addWidget(self.seed_packages_labeled_row)
        # Where the group would be, say WHY it is absent: the role-class gate hides the
        # whole box below, and a tooltip on a hidden box explains nothing (issue #230 —
        # the old per-child hide was worse still: it left the box frame and every
        # _row() caption on screen with no widgets and no tooltips under them).
        self.home_hidden_note = QtWidgets.QLabel(
            "Home provisioning is not offered for this build: this flow includes a "
            "cluster node or headless appliance, and settings made here would apply to "
            "it too. A node's disk is encrypted as a whole; its home folder is not "
            "separately provisioned or encrypted.")
        self.home_hidden_note.setWordWrap(True)
        self.home_hidden_note.setStyleSheet("color: gray;")
        self.home_hidden_note.setVisible(False)
        fold_into(lay, self.home_box)
        lay.addWidget(self.home_hidden_note)
        # external media-data device (G32): Steam library + gocryptfs Vaults set —
        # x86 standalone surface; only --steam was fielded before.
        media = QtWidgets.QGroupBox("External Media-Data Device (Steam Library + gocryptfs Vaults)")
        self.media_box = media          # gate target (ask 3): hidden on node-class flows
        ml = QtWidgets.QVBoxLayout(media)
        # GUI-24: same as home_platform_note — the media trio is x86-only, so an ARM
        # desktop sees this box with all three controls greyed.
        self.media_platform_note = QtWidgets.QLabel("")
        self.media_platform_note.setWordWrap(True)
        self.media_platform_note.setStyleSheet("color: gray;")
        self.media_platform_note.setVisible(False)
        ml.addWidget(self.media_platform_note)
        # tri-state like the proxy stack: leaving the builder default must round-trip,
        # so a plain checkbox (which collapses to explicit on/off) won't do.
        self.media_data = QtWidgets.QComboBox()
        self.media_data.addItems([_MEDIA_DEFAULT, "on", "off"])
        ml.addWidget(_row("Media-Data Device", self.media_data))
        self.media_label = QtWidgets.QLineEdit()
        self.media_label.setPlaceholderText("partition label ('' = builder default)")
        ml.addWidget(_row("Media Label", self.media_label))
        self.no_vaults = QtWidgets.QCheckBox("No Vaults — drop the gocryptfs Vaults set")
        ml.addWidget(self.no_vaults)
        fold_into(lay, media)
        # local login account (--local-user / --local-pass). The password is hashed by
        # the builder at build time and is NEVER written to a saved config. NOT tied
        # to the standalone posture (G28): the ARM builders accept --local-user/
        # --local-pass independently (rename/hash the image's default account), and
        # x86 always bakes the local user.
        #
        # ASK 21 — "REMOVE the standalone user option from the Home-folder / encryption /
        # login step — there is no reason for it there". The --standalone CHECKBOX that
        # used to head this group is gone; it now sits on the RolePage beside the other
        # composable posture flags (--capable / --unaffiliated), which is where an
        # operator chooses what KIND of image this is. Nothing about the flag changed —
        # same field, same scope gate, same emission — and the Qt-free clear that used to
        # ride this page's collect moved into config.clear_role_class_fields, so a stale
        # tick still cannot survive a mode/role switch into a node's argv.
        self.login = QtWidgets.QGroupBox("Your Login")
        login = self.login
        ll = QtWidgets.QVBoxLayout(login)
        # standalone framing (spec 4): on the standalone path the local user + root-disk
        # password ARE the primary action — say so plainly at the top of the group.
        self.standalone_helper = QtWidgets.QLabel(
            "This is your standalone login and full-disk-encryption setup — the account "
            "you log in with, and the passphrase that encrypts the whole disk.")
        self.standalone_helper.setWordWrap(True)
        self.standalone_helper.setStyleSheet("color: gray;")
        ll.addWidget(self.standalone_helper)
        # What the Login Password does, said truthfully for every image this group is
        # shown on (local_login_applies). The old line ("a customized name or password
        # renames/hashes the image's default account") described a hash that first
        # boot threw away on every non-standalone image.
        self.local_note = QtWidgets.QLabel(
            "The Login Password works on every image built here — standalone, "
            "tailnet-only and mesh: first boot creates Local User with it. When a KEYS "
            "stick provisions the image's users, this account is made IN ADDITION to "
            "them (a KEYS account with the same name keeps its KEYS password). On every "
            "image it is an administrator only if 'Administrator' is ticked. Generate makes a "
            "strong one, and the build screen shows it. Where this is the image's own "
            "account, Next does the same when both boxes are blank; elsewhere a blank "
            "password on a keyless first boot is a random one-time one shown on the console.")
        self.local_note.setWordWrap(True)
        ll.addWidget(self.local_note)
        self.local_user = QtWidgets.QLineEdit()
        ll.addWidget(_row("Local User", self.local_user))
        # ...and what happened to SystemPage's "Default user" (see the constant).
        self.local_user_note = QtWidgets.QLabel(_LOCAL_USER_IS_DEFAULT_NOTE)
        self.local_user_note.setWordWrap(True)
        self.local_user_note.setStyleSheet("color: gray;")
        ll.addWidget(self.local_user_note)
        # The password this account logs in with at the desktop greeter (--local-pass).
        # Typed TWICE, with a reveal toggle: a single masked entry bakes a typo into the
        # image silently, and the operator then cannot log in with the password they
        # believe they set (the 2026-10-30 standalone report). Not the build host's sudo
        # password — that is the separate "Administrator access" prompt.
        self.local_pass = QtWidgets.QLineEdit()
        self.local_pass.setEchoMode(QtWidgets.QLineEdit.EchoMode.Password)
        self.local_pass.setPlaceholderText(
            "you log in with this; hashed at build time, never saved")
        # GENERATE (the operator's ask, 2026-12-14): a strong, typeable password in
        # both fields, shown, and on the build screen afterwards. Next does the same
        # when both fields are empty (validatePage), so no image is built with a
        # password nobody saw.
        pass_row = QtWidgets.QHBoxLayout()
        pass_row.setContentsMargins(0, 0, 0, 0)
        pass_row.addWidget(self.local_pass, 1)
        self.gen_pass_btn = QtWidgets.QPushButton("Generate")
        self.gen_pass_btn.setObjectName("home_generate_login_password")
        self.gen_pass_btn.setToolTip(
            "Fill both fields with a strong password (four groups of five letters and "
            "digits, no look-alikes) and show it. It is shown again on the build "
            "screen and never saved: write it down.")
        self.gen_pass_btn.clicked.connect(self._generate_pass)
        pass_row.addWidget(self.gen_pass_btn)
        pass_w = QtWidgets.QWidget()
        pass_w.setLayout(pass_row)
        ll.addWidget(_row("Login Password", pass_w))
        self.gen_pass_note = QtWidgets.QLabel("")
        self.gen_pass_note.setObjectName("home_generated_login_password_note")
        self.gen_pass_note.setWordWrap(True)
        self.gen_pass_note.setVisible(False)
        self.local_pass_confirm = QtWidgets.QLineEdit()
        self.local_pass_confirm.setEchoMode(QtWidgets.QLineEdit.EchoMode.Password)
        self.local_pass_confirm.setPlaceholderText("type the same password again")
        self.local_pass_confirm_row = _row("Confirm Password", self.local_pass_confirm)
        ll.addWidget(self.local_pass_confirm_row)
        self.show_pass = QtWidgets.QCheckBox("Show password")
        self.show_pass.toggled.connect(self._toggle_show_pass)
        ll.addWidget(self.show_pass)
        ll.addWidget(self.gen_pass_note)
        # --local-admin: the ONLY way the local account becomes an administrator, on
        # every image (operator rule: no admin unless asked). Unticked on a standalone
        # image or a keyless boot, root is locked too, so nobody on the device can use
        # sudo — the note under the box says so instead of leaving it to be found out.
        self.local_admin = QtWidgets.QCheckBox(
            "Administrator: this account may use sudo (--local-admin)")
        self.local_admin.setToolTip(
            "Ticked, the local account may sudo: through the wheel group on a "
            "standalone image or a keyless boot, through /etc/sudoers.d on an image "
            "whose users come from a KEYS stick. Unticked, it is a plain user on every "
            "image. Needs a Login Password.")
        ll.addWidget(self.local_admin)
        self.local_admin_note = QtWidgets.QLabel("")
        self.local_admin_note.setWordWrap(True)
        self.local_admin_note.setStyleSheet("color: gray;")
        ll.addWidget(self.local_admin_note)
        self.local_admin.toggled.connect(self._local_admin_changed)
        self._local_admin_changed(self.local_admin.isChecked())
        # Inline refusal (never a modal: validatePage runs headless in tests). Says
        # why Next is refused: a mismatch, or a standalone image with no password.
        self.login_err = QtWidgets.QLabel("")
        self.login_err.setWordWrap(True)
        self.login_err.setStyleSheet("color: #c62828;")
        self.login_err.setVisible(False)
        ll.addWidget(self.login_err)
        lay.addWidget(login)
        # root-disk encryption (installer LUKS2 FDE) + unlock factors — the node-relevant
        # remainder: stays live in ALL modes (in mesh it becomes the worklist
        # encrypt_root default; jetson entries are auto-exempted in materialize()).
        enc = QtWidgets.QGroupBox("Root-Disk Encryption (LUKS2 Full Disk)")
        el = QtWidgets.QVBoxLayout(enc)
        # ASK 21 — "root disk encryption should always be enabled". This is no longer a
        # choice, so it is no longer offered as one: the box is CHECKED and DISABLED, a
        # statement of what the image will do rather than a knob that happens to default
        # on. It stays a checkbox (not a bare label) because that is the shape operators
        # scan for the answer to "is this disk encrypted?", and because every established
        # test + the platform gate below address it by that name. The one platform that
        # genuinely cannot is jetson, and it is handled the same way it always was: the
        # box is HIDDEN and no_enc_note says why (see initializePage).
        self.encrypt_root = QtWidgets.QCheckBox(
            "Encrypt the target root (--encrypt-root; installer prompts for a passphrase)")
        self.encrypt_root.setChecked(True)
        self.encrypt_root.setEnabled(False)
        self.encrypt_root.setToolTip(
            "Always on: every image the Studio builds encrypts its installed root with "
            "LUKS2. The only exception is a platform whose builder has no FDE path "
            "(jetson), where this row is replaced by a plain explanation.")
        el.addWidget(self.encrypt_root)
        # The consequence, stated in EVERY mode — not only mesh. On x86 the builder
        # turns --encrypt-root into INSTALLER_ISO=true unconditionally
        # (build-x86-host-stage4.sh:1780), so a cloud desktop client that never asked
        # for an installer ISO now gets one; and with no passphrase the installer
        # prompts at install time, which stalls an unattended install. The mesh-specific
        # note below adds only the fleet-scale framing.
        self.enc_always_note = QtWidgets.QLabel(
            "Encryption is always on. On x86 the build also produces an installer ISO — "
            "the installer is what creates the encrypted root. If you set no passphrase "
            "below, the installer asks for one at install time.")
        self.enc_always_note.setWordWrap(True)
        self.enc_always_note.setStyleSheet("color: gray;")
        el.addWidget(self.enc_always_note)
        # Issue #230 (3): what happens when NO option below is chosen — stated from the
        # builders, not guessed. x86: specs-x86/installer/install-x86.sh:146-149 prompts
        # for the root-unlock passphrase (typed twice) when no luks-passphrase file was
        # seeded, and with no keyfile no crypttab entry is written (:199-202), so boot
        # prompts at the initramfs. rpi5: build-rpi5-stage4.sh:4708 "No --luks-pass
        # given: install.sh will prompt interactively on the target", same shape.
        self.luks_default_note = QtWidgets.QLabel(
            "If you choose no option here: the build itself is unchanged, the installer "
            "asks you to invent a root-unlock passphrase at install time (typed twice, "
            "separate from the login password), and the system then asks for that "
            "passphrase at every boot. No passphrase, keyfile, or key material is baked "
            "into the image or the ISO.")
        self.luks_default_note.setWordWrap(True)
        self.luks_default_note.setStyleSheet("color: gray;")
        el.addWidget(self.luks_default_note)
        # device-cannot-encrypt note (spec 4): shown INSTEAD of the checkbox when the
        # target platform has no full-disk-encryption path (jetson's single boot+root
        # partition — see docs/STANDALONE-DESKTOP.md). Dormant in standalone (jetson is
        # not a standalone platform) but correct if reached, and shares the predicate
        # with the mesh worklist's per-row jetson handling.
        self.no_enc_note = QtWidgets.QLabel("")
        self.no_enc_note.setWordWrap(True)
        self.no_enc_note.setStyleSheet("color: #a65d00;")
        el.addWidget(self.no_enc_note)
        # ASK 12 — encrypted root is now the MESH DEFAULT (config.enter_mesh_defaults,
        # applied on arrival in mesh). That changes what the build PRODUCES, so say so
        # here rather than let an operator discover it from the artifact list: on x86
        # --encrypt-root also forces INSTALLER_ISO=true (build-x86-host-stage4.sh:1780),
        # and with no passphrase supplied the installer asks for one interactively.
        self.enc_mesh_note = QtWidgets.QLabel(
            "Mesh: node disks hold the cluster's PKI material, so every node in the "
            "worklist gets an encrypted root. Jetson rows are exempt (no FDE path), and "
            "a single row can be exempted in the worklist step's Encryption column. "
            "Each x86 node also produces an installer ISO, and with no passphrase set "
            "the installer prompts at install time — which stalls an unattended fleet "
            "install.")
        self.enc_mesh_note.setWordWrap(True)
        self.enc_mesh_note.setStyleSheet("color: gray;")
        self.enc_mesh_note.setVisible(False)
        el.addWidget(self.enc_mesh_note)
        # ASK 21, the half the x86 note cannot state: on the eight ARM platforms
        # --encrypt-root is not just "an extra artifact". It forces the installer
        # artifact on AND drags in the arm64 disk-boot initramfs, whose absence makes
        # the builder exit 1 at its cross-dracut preflight before any work happens
        # (core/cross_dracut.py names the exact call sites). Filled + shown per visit
        # from the rows this flow actually builds; empty (and hidden) on an all-x86
        # flow, so it never degrades into boilerplate.
        self.enc_cross_note = QtWidgets.QLabel("")
        self.enc_cross_note.setWordWrap(True)
        self.enc_cross_note.setStyleSheet("color: #a65d00;")
        self.enc_cross_note.setVisible(False)
        el.addWidget(self.enc_cross_note)
        self.luks_pass = QtWidgets.QLineEdit()
        self.luks_pass.setEchoMode(QtWidgets.QLineEdit.EchoMode.Password)
        self.luks_pass.setPlaceholderText("optional unattended passphrase; NOT saved to configs")
        self.luks_pass_row = _row("LUKS Passphrase", self.luks_pass)
        self.luks_pass_row.setToolTip(
            "Optional (--luks-pass): seeds this passphrase into the installer so the "
            "install runs unattended. It is written into the installer artifact in "
            "plain text — anyone holding the ISO can read it — and is never saved to "
            "Studio configs. Leave it empty to type a passphrase at install time.")
        el.addWidget(self.luks_pass_row)
        # Typed twice (only when one is set): a mistyped passphrase seeded into the
        # installer locks the operator out of the encrypted disk.
        self.luks_pass_confirm = QtWidgets.QLineEdit()
        self.luks_pass_confirm.setObjectName("luks_pass_confirm")
        self.luks_pass_confirm.setEchoMode(QtWidgets.QLineEdit.EchoMode.Password)
        self.luks_pass_confirm.setPlaceholderText("type the same passphrase again")
        self.luks_pass_confirm_row = _row("Confirm LUKS Passphrase", self.luks_pass_confirm)
        el.addWidget(self.luks_pass_confirm_row)
        self.luks_err = QtWidgets.QLabel("")
        self.luks_err.setObjectName("luks_err")
        self.luks_err.setWordWrap(True)
        self.luks_err.setStyleSheet("color: #c62828;")
        self.luks_err.setVisible(False)
        el.addWidget(self.luks_err)
        self.unlock_keyfile = QtWidgets.QComboBox()
        self.unlock_keyfile.addItems(["(off)", "boot", "login"])
        # Provenance is otherwise invisible from this page, so spell it out here
        # (build-x86:7212 generates the 4 KiB keyfile onto the installer ISO;
        # specs-x86/installer/install-x86.sh:175 luksAddKey's it as a 2nd keyslot and
        # :201 installs it to the ESP as /boot/cryptroot.key).
        self.unlock_keyfile.setToolTip(_KEYFILE_HELP)
        el.addWidget(_row("Keyfile Unlock", self.unlock_keyfile))
        self.unlock_yubikey = QtWidgets.QComboBox()
        self.unlock_yubikey.addItems(["(off)", "boot", "login"])
        self.unlock_yubikey.setToolTip(_YUBIKEY_HELP)
        el.addWidget(_row("YubiKey Unlock", self.unlock_yubikey))
        self._unlock_combos = (self.unlock_keyfile, self.unlock_yubikey)
        fold_into(lay, enc)
        lay.addStretch(1)

    def _mode_changed(self, _text: str = "") -> None:
        mode = self.mode.currentText()
        self.mode_help.setText(self._hints["archive_mode"] if mode == "archive"
                               else _HOME_MODE_HELP.get(mode, ""))

    def _sync_unlock_choices(self, c) -> None:
        """Offer the "login" unlock factor only on a desktop-class image (finding 8).

        The builder writes the login-factor marker from inside its `elif ${ROLE_CLIENT}`
        branch (build-x86-host-stage4.sh:4368-4369), so on a cluster-node role
        `--unlock-keyfile login` produces NO marker: the factor silently does not exist.
        The flag is still PARSED (:1068) and validated (:1595), so nothing errs — and
        `--unlock-yubikey login` even adds sys-auth/pam-u2f to the package set at :5107,
        which is NOT role-gated. So a node paid to emerge a PAM module for a login factor
        it was never going to have.

        Per-ITEM rather than per-field on purpose: "boot" is genuinely valid on a node (the
        installer enrolls it as a LUKS keyslot — specs-x86/installer/install-x86.sh:175),
        so this removes exactly the one
        choice the builder cannot honour and leaves the rest of the row working. FIELD_SCOPE
        is a field-level model and cannot express this, which is why it is a page-local rule
        and not a scope declaration — recording that rather than bending the model.
        """
        want = ["(off)", "boot"] + (["login"] if image_class(c.mode, c.role) == "desktop" else [])
        for combo in self._unlock_combos:
            if [combo.itemText(i) for i in range(combo.count())] == want:
                continue
            prev = combo.currentText()
            combo.blockSignals(True)
            combo.clear()
            combo.addItems(want)
            # A stale "login" picked while this was a desktop must not survive the switch;
            # fall back to "(off)" rather than silently re-reading as "boot" (which would
            # invent a boot-time factor the operator never asked for).
            combo.setCurrentText(prev if prev in want else "(off)")
            combo.blockSignals(False)

    def _preset_copy_home(self) -> None:
        # Nudge into the copy-an-existing-home flow (archive bakes a home tarball in);
        # the archive/seed fields below are the ones the user then fills. No I/O here.
        self.mode.setCurrentText("archive")
        self._mode_changed()

    def _cross_fde_ids(self, c) -> list[str]:
        """The ids of the images THIS flow builds that will hit the ARM cross-dracut
        preflight. Reads the worklist in mesh (each row carries its own platform and its
        own encrypt_root override) and the single image otherwise. Pure: no widget
        writes, no disk."""
        # what validatePage is about to commit — the posture, not the widget
        base_enc = encrypt_root_always(c)
        wl = getattr(self.wiz, "worklist", None)
        if c.mode == "mesh" and wl is not None and wl.entries:
            rows = [(e.id, e.platform, resolve_encrypt_root(e, base_enc))
                    for e in wl.entries]
        else:
            rows = [(f"{c.role or 'image'}.{c.platform or 'x86'}", c.platform, base_enc)]
        return cross_dracut.cross_fde_rows(rows)

    def _local_admin_changed(self, admin: bool) -> None:
        self.local_admin_note.setText(LOCAL_ADMIN_NOTE[bool(admin)])

    def _generate_pass(self) -> str:
        pw = login_password.generate()
        self.local_pass.setText(pw)
        self.local_pass_confirm.setText(pw)
        self.show_pass.setChecked(True)
        # in memory only (never on cfg's saved fields): the build screen shows it
        self.wiz.generated_login_pass = pw
        self.gen_pass_note.setText(
            "Generated a Login Password. Write it down: it is shown again on the build "
            "screen and is never saved anywhere.")
        self.gen_pass_note.setVisible(True)
        return pw

    def _toggle_show_pass(self, shown: bool) -> None:
        mode = (QtWidgets.QLineEdit.EchoMode.Normal if shown
                else QtWidgets.QLineEdit.EchoMode.Password)
        self.local_pass.setEchoMode(mode)
        self.local_pass_confirm.setEchoMode(mode)

    def initializePage(self):
        c = self.wiz.cfg
        self.mode.setCurrentText(c.home_mode)
        self._mode_changed()   # seed the help even when the mode == the default (no signal)
        self.device.setText(c.home_device)
        self.backup.setText(c.home_backup)
        self.encrypted.setChecked(c.home_encrypted)
        self.seed.setCurrentText(c.home_seed_code)
        self.include_archive.setText(c.include_home_archive)
        self.seed_code_from.setText(c.home_seed_code_from)
        self.seed_packages.setText(c.seed_packages_from)
        md = ImageConfig._tri(c.media_data)
        self.media_data.setCurrentText(md if md in ("on", "off") else _MEDIA_DEFAULT)
        self.media_label.setText(c.media_label)
        self.no_vaults.setChecked(c.no_vaults)
        self.local_user.setText(c.local_user)
        self.local_pass.setText(c.local_pass)
        self.local_pass_confirm.setText(c.local_pass)
        self.local_admin.setChecked(bool(c.local_admin))
        self._local_admin_changed(self.local_admin.isChecked())
        self.login_err.setVisible(False)
        # ask 21: a STATEMENT, re-asserted every visit. Reading the box back off cfg
        # would let a loaded config that predates this posture (encrypt_root=false)
        # render an unchecked, disabled box that the collect below then overrides — the
        # GUI would be lying about the image it is going to build.
        self.encrypt_root.setChecked(True)
        self.luks_pass.setText(c.luks_pass)
        self.luks_pass_confirm.setText(c.luks_pass)
        self.luks_err.setVisible(False)
        # Finding 8: the "login" unlock factor is a DESKTOP-only choice, and unlike every
        # other finding here the scope is per-ITEM, not per-field — "boot" stays perfectly
        # valid on a node (the installer enrolls it into a LUKS keyslot), so hiding the
        # whole row would remove a working option. Only the one meaningless choice goes.
        self._sync_unlock_choices(c)
        self.unlock_keyfile.setCurrentText(c.unlock_keyfile or "(off)")
        self.unlock_yubikey.setCurrentText(c.unlock_yubikey or "(off)")
        # --home-* provisioning (incl. the archive/seed extras), the media-data set
        # and --unlock-keyfile/--unlock-yubikey are x86-only (config.py only emits
        # them from _x86_args(); no ARM builder parses any of them) — unlike
        # --encrypt-root/--luks-pass and the local-login group, which land on every
        # platform. Greyed per the capability table (G10) instead of silently
        # dropping the values from an ARM build's argv.
        #
        # GUI-24: a Browse… row is gated as (container, line edit, button), not the
        # container alone. Greying the container greys its children, but the reason
        # tooltip landed only on the container, so the four line edits and four
        # Browse… buttons were greyed with EMPTY tooltips of their own. The copy-home
        # preset rides home_mode for the same reason: it greys with the mode combo, so
        # it carries the mode's reason (the preset text returns in the help tail).
        home_gate = {
            "home_mode": (self.mode, self.copy_home_btn),
            "home_device": self.device,
            "home_backup": (self.backup_row, self.backup, self.backup_browse),
            "home_encrypted": self.encrypted,
            "home_seed_code": self.seed,
            "include_home_archive": (self.include_archive_row, self.include_archive,
                                     self.include_archive_browse),
            "home_seed_code_from": (self.seed_code_from_row, self.seed_code_from,
                                    self.seed_code_from_browse),
            "seed_packages_from": (self.seed_packages_row, self.seed_packages,
                                   self.seed_packages_browse),
        }
        media_gate = {
            "media_data": self.media_data,
            "media_label": self.media_label,
            "no_vaults": self.no_vaults,
        }
        gate_widgets(c.platform, {
            **home_gate,
            **media_gate,
            "unlock_keyfile": self.unlock_keyfile,
            "unlock_yubikey": self.unlock_yubikey,
        })
        # ...and the reason ON THE PAGE, once per greyed group (GUI-24), keyed on the
        # same field lists the gate above just used so the note and the greying cannot
        # drift. Re-set every visit: going back and switching to x86 clears it.
        for note, fields in ((self.home_platform_note, home_gate),
                             (self.media_platform_note, media_gate)):
            text = unsupported_group_note(c.platform, fields)
            note.setText(text)
            note.setVisible(bool(text))
        # role-class gate (spec 7): home provisioning is desktop-only — on a node/mesh
        # image HIDE the whole group (overriding any platform-enable) rather than
        # greying it. THE WHOLE BOX, not its widgets one by one (issue #230): the old
        # per-child hide left the group frame and every _row() caption standing over
        # empty slots — a page of setting names that could not be modified and carried
        # no tooltips, which is exactly what the operator reported. The visible
        # home_hidden_note says WHY the group is absent (a tooltip on a hidden box is
        # unreadable). Emission stays preserved by the role-class clear in validatePage
        # (HOME_DESKTOP_FIELDS reset to defaults) plus the every-visit re-gate that
        # restores + collects the group again when a desktop role is later selected;
        # the children's own visible/enabled flags are untouched, so the per-platform
        # greying above (and the seed row's own gate below) survive the round trip.
        #
        # ASK 3 ("options for standalone desktops shouldnt appear in the mesh wizard"):
        # the predicate is asked of the FLOW, not of the shared mesh base. home_options_
        # allowed reads image_class(cfg.mode, cfg.role), and WorklistPage stamps cfg.role
        # from entries[0] — so a mesh worklist whose first checked row happened to be
        # rpi5-desktop or jetson-desktop (both are in ROLE_CHOICES["mesh"]) turned home
        # mode / device / backup / eCryptfs / seed back on for every node in it. Probe,
        # before this landed: base role='pki' -> hidden, base role='rpi5-desktop' -> shown,
        # SAME worklist. capability_allows_flow asks every row.
        home_allowed = capability_allows_flow(home_options_allowed, c, self.wiz)
        gate_widgets_role_class(self.home_box, home_allowed,
                                _HOME_ROLE_CLASS_REASON, hide=True)
        self.home_hidden_note.setVisible(not home_allowed)
        # standalone framing (spec 4): show the "this is your login + FDE" helper only on
        # the standalone path (a personal desktop), where the local user + root-disk
        # password ARE the primary action.
        self.standalone_helper.setVisible(c.mode == "standalone")
        # ASK 21 moved the --standalone CHECKBOX to RolePage, beside the other composable
        # posture flags, so HomePage no longer owns that widget and the gate that used to
        # sit here went with it (RolePage._sync_standalone_gate scopes it; RolePage's
        # collect writes c.standalone). The ASK 11 and ASK 3 gates below are NOT part of
        # that move and stay exactly as they are: without them local_user/local_pass and
        # the Steam media device return to every mesh node's screen.

        # ── ASK 11: the whole "Your login & standalone account" group ────────────────
        # The standalone CHECKBOX above was already scoped. The GROUP around it never was:
        # it is a bare QGroupBox added to the layout, nothing ever called setVisible on it,
        # and its title says "standalone account" on every mesh node's screen. Inside it
        # sit local_user (default: the invoking user, emitted as --local-user on EVERY x86 build) and
        # local_pass — which on a mesh flow rides the shared base that _materialize_one
        # deepcopies onto every entry, i.e. a desktop password baked into every node image.
        #
        # Leaves the output unchanged by construction, which is why this is a hide and not a
        # narrowing of the FIELD: local_user stays at its dataclass default (so
        # --local-user <invoking user> is emitted exactly as before — the x86 builder honours it on
        # every role, :1732 — `if ${STANDALONE} || [ -n "${LOCAL_USER}" ] || …`, with no
        # role test in it — and inventing a class rule there would repeat the mistake
        # _STANDALONE_CLASS_GATED_PLATFORMS records), and local_pass is empty by default,
        # so the only thing that stops reaching a node is a password the operator typed on
        # a screen they should not have been shown.
        login_ok = capability_allows_flow(local_login_applies, c, self.wiz)
        gate_widgets_role_class(self.login, login_ok, _LOCAL_LOGIN_REASON, hide=True)
        # Say it only where it is TRUE: SystemPage still asks for the default account
        # itself on a node-class flow AND on a desktop whose builder never receives
        # --local-user (a plain ARM desktop), and claiming otherwise here would be a lie
        # about the argv — a measured one, the pre-fix rpi5-desktop walk carried neither
        # flag. Same predicate FUNCTION as the gate that hides that row, so the note and
        # the row cannot drift apart.
        #
        # ORDERING, stated because it is visible and NOT a defect: on an ARM desktop the
        # predicate depends on `local_user`, which THIS page collects — one page AFTER
        # SystemPage has already gated. So typing a custom name here (or a local
        # password) makes --local-user start being emitted mid-flow, and SystemPage's row
        # only catches up on its next initializePage (Qt does not re-init a page reached
        # by Back). The worst case is a redundant `--user pi --local-user dana` in ONE
        # argv, never a wrong image: every builder applies LOCAL_USER AFTER -u
        # (build-rpi5-stage4.sh:1022 parses -u, :1311 overrides it with LOCAL_USER;
        # build-x86-host-stage4.sh:1913 is that same line), so the account is `dana`
        # either way. Left alone rather than "fixed" by having this page reach over and
        # clear SystemPage's field — that would discard a -u the operator typed in the
        # same pass, on a page that does not own it.
        self.local_user_note.setVisible(default_user_is_local_user(c, self.wiz))
        # ── ASK 3: the external media-data device (Steam library + gocryptfs Vaults) ──
        # Had NO role-class gate at all — only the x86 platform one, which a mesh flow
        # passes unconditionally because WorklistPage forces the base platform to "x86".
        # So it was visible on every mesh node in BOTH probe runs, node-first and
        # desktop-first alike. It is the most literally "standalone desktop" surface on
        # the page: a Steam library.
        media_ok = capability_allows_flow(external_media_applies, c, self.wiz)
        gate_widgets_role_class(self.media_box, media_ok, _MEDIA_ROLE_CLASS_REASON,
                                hide=True)
        # device-cannot-encrypt (spec 4): hide the --encrypt-root checkbox and show a
        # plain reason when the target platform has no FDE path (jetson). luks_pass is
        # _ALL_PLATFORMS and emits regardless, so it is NOT hidden/cleared here.
        can_encrypt = platform_supports("encrypt_root", c.platform)
        self.encrypt_root.setVisible(can_encrypt)
        self.enc_always_note.setVisible(can_encrypt)
        self.luks_default_note.setVisible(can_encrypt)
        self.no_enc_note.setVisible(not can_encrypt)
        # ask 12/21: the mesh consequence note rides WITH the checkbox — shown wherever
        # the box is on a mesh flow. No longer conditioned on cfg.encrypt_root: the
        # posture is unconditional now, so hiding the note when the value happened to be
        # false would hide it exactly when a loaded config most needs to be corrected.
        self.enc_mesh_note.setVisible(can_encrypt and c.mode == "mesh")
        # ask 21's ARM cost, computed from the rows this flow will actually build.
        cross = cross_dracut.cross_fde_note(self._cross_fde_ids(c),
                                            cross_dracut.preflight_ok())
        self.enc_cross_note.setText(cross)
        self.enc_cross_note.setVisible(bool(cross))
        if not can_encrypt:
            label = PLATFORM_LABELS.get(c.platform, c.platform or "x86")
            self.no_enc_note.setText(
                f"This device ({label}) cannot do full-disk encryption — the Orin's "
                "single boot+root partition has no separate LUKS path yet "
                "(docs/STANDALONE-DESKTOP.md).")
        # ── the stack seed on an unaffiliated image (see _UNAFFILIATED_SEED_REASON) ──
        # LAST WRITER on this row's own flag. The predicate stays the COMPOSED one so
        # the row's flag and its reason track the flow even though a node flow already
        # hides the whole home_box around it: a bare `not unaffiliated` would mark the
        # row live-with-no-reason on a mesh NODE, and the next desktop switch would
        # trust that stale state. The REASON follows the cause that actually rejected,
        # never a blanket one (the "wrong why" trap _gating.out_of_scope_note records).
        # Re-gated every visit, so a switch back to a branded desktop restores the row
        # and its collectable value.
        unaffiliated = unaffiliated_image(c)
        seed_ok = home_allowed and not unaffiliated
        gate_widgets_role_class(
            self.seed_row, seed_ok,
            "" if seed_ok else (_UNAFFILIATED_SEED_REASON if unaffiliated
                                else _HOME_ROLE_CLASS_REASON),
            hide=True)
        self.mode_help.setVisible(home_allowed)
        self.copy_home_btn.setVisible(home_allowed)
        # the copy-home preset only makes sense where home provisioning is live — track
        # the (now fully gated) home-mode combo so it greys with it on ARM and on nodes.
        self.copy_home_btn.setEnabled(home_allowed and self.mode.isEnabled())
        # per-field help, LAST: the gates above rewrite their targets' tooltips on every
        # visit ("" while the field is live), which is what used to wipe every
        # explanation off this page (issue #230 — see the constants). A gate's reason
        # always wins; the field's own help returns wherever the gates left "".
        # The copy-home preset is gated with home_mode above (GUI-24), so while it is
        # greyed it says why instead of describing a preset that cannot be used.
        for w, help_text in ((self.copy_home_btn, self._hints["copy_tip"]),
                             (self.encrypted, _ENCRYPTED_HELP),
                             (self.seed_row, _SEED_HELP),
                             (self.unlock_keyfile, _KEYFILE_HELP),
                             (self.unlock_yubikey, _YUBIKEY_HELP)):
            if not w.toolTip():
                w.setToolTip(help_text)

    def validatePage(self):
        c = self.wiz.cfg
        c.home_mode = self.mode.currentText()
        c.home_device = self.device.text().strip()
        c.home_backup = self.backup.text().strip()
        c.home_encrypted = self.encrypted.isChecked()
        c.home_seed_code = self.seed.currentText()
        # emission half of the unaffiliated seed gate: back to the ImageConfig default
        # ("none"), so a value picked before the role switch cannot reach a to_cli_args()
        # that raises on it. The gate decides the argv, not what the hidden widget holds.
        if unaffiliated_image(c):
            c.home_seed_code = ImageConfig.__dataclass_fields__["home_seed_code"].default
        c.include_home_archive = self.include_archive.text().strip()
        c.home_seed_code_from = self.seed_code_from.text().strip()
        c.seed_packages_from = self.seed_packages.text().strip()
        # Scope-gated collect for the media-data trio, mirroring the standalone line
        # below: the HIDDEN widgets keep their values, so without this a Steam device
        # picked while the flow was a desktop would ride a later switch to a node
        # worklist. Fields reset to their dataclass defaults rather than to the widget
        # state, so the gate is what decides the argv, not what happens to be on screen.
        media_ok = capability_allows_flow(external_media_applies, c, self.wiz)
        md = self.media_data.currentText()
        # MEDIA (ask 3): main's gated collect, kept verbatim. The fields lane predates
        # it and collected these ungated, which would put the Steam library + Vaults back
        # into every mesh node's config even with the widget hidden.
        c.media_data = ("" if md == _MEDIA_DEFAULT else md) if media_ok else ""
        c.media_label = self.media_label.text().strip() if media_ok else ""
        c.no_vaults = self.no_vaults.isChecked() and media_ok
        # (ask 21) c.standalone is NOT collected here any more — the checkbox moved to
        # the RolePage. The out-of-scope clear this line used to provide now lives in
        # config.clear_role_class_fields, which runs Qt-free at mesh entry AND inside
        # materialize() for every worklist row, so it covers the mesh flow this page
        # could only ever patch up after the fact.
        # ASK 11's emission half, also kept from main. `local_user` is collected
        # UNCONDITIONALLY on purpose: the x86 builder honours --local-user on every role,
        # the field defaults to the invoking user and is emitted on every x86 build, so blanking it
        # would change the argv of every existing mesh flow. `local_pass` is the one that
        # matters and the one that is gated: it is a SECRET_FIELD that would otherwise
        # ride the shared mesh base onto every node image.
        login_ok = capability_allows_flow(local_login_applies, c, self.wiz)
        # GUI-20: a Local User the allowlist refuses is NOT written (the hostname rule:
        # never written through) — checked here, before the password refusals below
        # can return early, and reported LAST, after the whole collect (see the end).
        typed_user = self.local_user.text().strip() or c.local_user
        user_problem = username_problem("Local User", typed_user) if login_ok else ""
        if not user_problem:
            c.local_user = typed_user
        if (login_ok and default_user_is_local_user(c, self.wiz)
                and not self.local_pass.text() and not self.local_pass_confirm.text()):
            # Both empty: make one (the operator's ask: "just do it if the user selects
            # next"). The build screen shows it, so it is never a password nobody saw.
            # Only where Local User IS the image's account (--local-user): on an ARM
            # desktop a password typed here ADDS a --local-user beside the -u account,
            # so Next must not invent one there (Generate still does, when pressed).
            self._generate_pass()
        if login_ok and self.local_pass.text() != self.local_pass_confirm.text():
            self.login_err.setText(
                "The two passwords do not match. Type the same password in both "
                "fields: it is the one you will log in with.")
            self.login_err.setVisible(True)
            return False
        c.local_pass = self.local_pass.text() if login_ok else ""
        c.local_admin = self.local_admin.isChecked() if login_ok else False
        # A standalone image's only way in is this account (root locked, no KEYS
        # stick, no SSO). Refuse here, where the fields are, rather than let the
        # build produce an image nobody can log in to. BuildDriver.preflight()
        # repeats the same check for a config that never passed this page.
        problem = standalone_login_problem(c) if login_ok else ""
        if problem:
            self.login_err.setText(problem)
            self.login_err.setVisible(True)
            return False
        self.login_err.setVisible(False)
        # ASK 21/22 — root encryption is ALWAYS enabled, so this is not a read of the
        # widget: it is the posture, asserted. This SUPERSEDES main's checkbox-driven
        # line. encrypt_root_always is False on exactly one platform (jetson, whose
        # builder hard-blocks --encrypt-root and whose to_cli_args RAISES if the flag is
        # set), which is also the platform whose checkbox is hidden above — so the
        # platform_supports guard main applied is subsumed, not dropped.
        c.encrypt_root = encrypt_root_always(c)
        if self.luks_pass.text() != self.luks_pass_confirm.text():
            self.luks_err.setText(
                "The two LUKS passphrases do not match. Type the same passphrase in both "
                "fields: it unlocks the encrypted disk.")
            self.luks_err.setVisible(True)
            return False
        self.luks_err.setVisible(False)
        c.luks_pass = self.luks_pass.text()
        # "login" is desktop-only (see _sync_unlock_choices): drop a stale one rather than
        # emit a factor the builder's ROLE_CLIENT branch will never write a marker for.
        # The combo is already repopulated on a node, so this only catches a value that
        # arrived from a loaded config rather than from this page.
        _factors_ok = image_class(c.mode, c.role) == "desktop"
        kf = self.unlock_keyfile.currentText()
        c.unlock_keyfile = "" if kf == "(off)" or (kf == "login" and not _factors_ok) else kf
        yk = self.unlock_yubikey.currentText()
        c.unlock_yubikey = "" if yk == "(off)" or (yk == "login" and not _factors_ok) else yk
        # x86-only fields (see initializePage) — force-clear on every other platform
        # so a stale choice picked while platform was x86 (or "") can never linger
        # into a saved config or a generated command for an ARM build.
        clear_unsupported(c, ("home_mode", "home_device", "home_backup",
                              "home_encrypted", "home_seed_code",
                              "include_home_archive", "home_seed_code_from",
                              "seed_packages_from",
                              "media_data", "media_label", "no_vaults",
                              "unlock_keyfile", "unlock_yubikey"))
        # role-class clear (spec 7, belt & braces mirroring materialize's
        # clear_role_class_fields I4): a node/mesh image carries no home provisioning,
        # so reset HOME_DESKTOP_FIELDS to defaults regardless of platform. FLOW-keyed to
        # match the gate above — clearing on the base while the gate showed the group (or
        # the reverse) is how a hidden field keeps a value, or a visible one loses it.
        if not capability_allows_flow(home_options_allowed, c, self.wiz):
            for fld in HOME_DESKTOP_FIELDS:
                f = ImageConfig.__dataclass_fields__[fld]
                setattr(c, fld, f.default_factory() if f.default is MISSING else f.default)
        # GUI-20: the allowlist validate_identity applies to --local-user ("always
        # emitted"), applied on the field it was typed into. Before this, 'Bad User'
        # passed Next and surfaced at Review as "Cannot assemble this build: invalid
        # local_user". Only while the login group is ON SCREEN (login_ok): where it is
        # hidden the operator has no field to fix, so refusing there would be a Next that
        # cannot be satisfied. Reported LAST, after every field above is collected,
        # because collect_all() re-runs validatePage and ignores its answer; the value
        # itself was never written (above), so a Back to Mode and a switch to mesh —
        # where this group is hidden — cannot carry it, unfixable, to Review. Same label
        # and scroll as the password refusals: under the group, brought into view.
        problem = user_problem
        if problem:
            self.login_err.setText(problem)
            self.login_err.setVisible(True)
            QtCore.QCoreApplication.sendPostedEvents(
                None, QtCore.QEvent.Type.LayoutRequest)
            scroll = getattr(self, "_content_scroll", None)
            if scroll is not None:
                scroll.ensureWidgetVisible(self.login_err)
            return False
        return True
