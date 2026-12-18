"""WorklistPage — the mesh role x platform multi-select (spec 1; slug "worklist").

Mesh replaces the single-image Role/Hardware/Branding pages with ONE checkable
role x platform table: a superadmin picks every image the mesh needs in one place.
Each checked row becomes a :class:`~...core.worklist.WorklistEntry`; the shared
identity plane (domains/users/network/system/disk-encryption default) still lives in
the base ImageConfig, collected by the pages downstream. Per-image hardware/GPU/board
facts derive from the row (no per-image hardware page); theming/home surfaces are
never offered here — a mesh node is node-class (specs 2/7).

PRESENTATION (device-catalog restructure): the rows are grouped under family headers
from ``core.device_catalog`` (x86 PCs / Raspberry Pi / NVIDIA Jetson), with an
architecture filter + search box above the tree, and honest info rows for the devices
that have NO mesh role (frite/opi5/opz2 single-image boards, and every UNSUPPORTED
device with its reason — visible, never checkable, #351). The ENTRY IDENTITY CONTRACT
is untouched: entries remain ``(role, platform, board, flavor, ...)``, ids remain
``f"{role}.{platform}"`` (Domain.images references + the ``rows`` id->item mapping
depend on it), and the per-row Board combo remains the device axis WITHIN a family —
its choices still come from ``rpi_boards_for_role``/the config board tuples, so the
rpi3 node-gate and every emitted entry are byte-identical. (A per-device duplication
of the role rows was considered and rejected: the same ``role.platform`` id under
several device rows cannot satisfy the one-item-per-id contract.)

The page is only VISITED in mesh (MODE_SKIPPED_PAGES); standalone/cloud skip it and
synthesize a 1-entry worklist at Build time instead, so the driver/progress/manifest
have exactly one shape.
"""
from __future__ import annotations

from ..qt import Qt, QtGui, QtWidgets
from ...core import device_catalog
from ...core import roles as role_vocab
from ...core.config import (
    FRITE_BOARDS, FRITE_FLAVORS, JETSON_BOARDS, OPTIONAL_SERVICES_BY_PLATFORM,
    ORANGEPI5_BOARDS, ORANGEPI5_FLAVORS, ORANGEPIZERO2_FLAVORS, ORANGEPIZERO2W_FLAVORS,
    ORANGEPIZERO3_FLAVORS, ORANGEPI3LTS_FLAVORS, ORANGEPI4LTS_FLAVORS,
    PLATFORM_LABELS,
    ROLE_CHOICES, RPI_BOARDS, image_class, normalize_user_roles, orangepi_flavors_for_role,
    rpi_boards_for_role,
)
from ...core.worklist import (
    RAM_PLATFORM_NAMES, RAM_PLATFORMS, WORKLIST_INFRA_SERVICES, WorklistConfig,
    WorklistEntry, entry_id, person_problem, takes_person,
)
from ._desktop_user_dialog import DesktopUserDialog


def _infra_service_options(platform: str) -> list[tuple[str, tuple[str, ...]]]:
    """(label, infra_services-tuple) options for a node's per-node Services combo,
    by what THIS platform's builder can actually express (mirrors worklist.py's
    materialize emission): x86 expresses the Tor onion (--with-tor) and, since issue
    #265, egress-vpn as a --optional-services slug (build-x86-host-stage4.sh:179);
    rpi5 expresses both as slugs; every other platform expresses neither, so it gets
    NO combo. Keeps the GUI honest with the argv (no dead per-node flag)."""
    plat_opt = OPTIONAL_SERVICES_BY_PLATFORM.get(platform, ())
    expr = [s for s in WORKLIST_INFRA_SERVICES
            if (s == "tor" and platform == "x86") or s in plat_opt]
    if not expr:
        return []
    labels = {"tor": "Tor onion", "egress-vpn": "Egress VPN"}
    opts: list[tuple[str, tuple[str, ...]]] = [("—", ())]
    for s in expr:
        opts.append((labels[s], (s,)))
    if len(expr) > 1:                                   # a "both" option (rpi5)
        opts.append((" + ".join(labels[s] for s in expr), tuple(expr)))
    return opts
from ._widgets import NoWheelComboBox, page_intro, status_badge

# The GPU-bearing mesh roles (Notes-column callout); mirrors the builder's GPU roles.
_GPU_ROLES = ("backend-gpu", "edge-ai", "be+gpu", "edge_ai", "gpu-host")

# spec 2c: PKI + Backend + Frontend are the minimum a mesh needs and are meant to be
# built TOGETHER (the "Select the required trio" convenience checks their standard x86
# rows). GPU / Edge-AI nodes are deferrable — buildable here or later from a provided
# config — so they are deliberately NOT part of this trio.
_REQUIRED_TRIO = ("pki", "backend", "frontend")

# Per-platform structural axes surfaced as inline combos (only where the platform HAS
# the axis — the same tables RolePage drives the single-image board/flavor knobs from).
_BOARD_CHOICES = {
    "rpi5": RPI_BOARDS, "jetson": JETSON_BOARDS,
    "frite": FRITE_BOARDS, "orangepi5": ORANGEPI5_BOARDS,
}
_FLAVOR_CHOICES = {
    "frite": FRITE_FLAVORS, "orangepi5": ORANGEPI5_FLAVORS,
    "orangepizero2": ORANGEPIZERO2_FLAVORS,
    "orangepizero2w": ORANGEPIZERO2W_FLAVORS,
    "orangepizero3": ORANGEPIZERO3_FLAVORS,
    "orangepi3-lts": ORANGEPI3LTS_FLAVORS,
    "orangepi4-lts": ORANGEPI4LTS_FLAVORS,
}

_COL_CHECK, _COL_ROLE, _COL_PLATFORM, _COL_BOARD, _COL_RAM, _COL_FLAVOR, _COL_ENC, _COL_SERVICES, _COL_NOTES = range(9)

# The platforms whose NODE rows carry a RAM combo (--ram-gb): the Raspberry Pi and the
# two Orange Pi node boards. x86/jetson builders do not take --ram-gb.
_RAM_PLATFORMS = RAM_PLATFORMS        # core/worklist.py, shared with the TUI
# The single-board platforms' RAM-table key (the Orange Pi 4 LTS has no --board).
_RAM_BOARD_FALLBACK = {"orangepi4-lts": "orange-pi-4-lts", "rpi5": "rpi5",
                       "orangepi5": "orange-pi-5-plus"}
# Short board names for the inline RAM message (PLATFORM_LABELS are a sentence each).
_RAM_PLATFORM_NAMES = RAM_PLATFORM_NAMES
# The RAM combo's "not stated" item text (data ""). omnibus shows a prompt instead.
_RAM_UNSTATED = "—"
_RAM_PROMPT = "choose…"

# per-entry encrypt_root override values (worklist.WorklistEntry.encrypt_root):
# "default" inherits the worklist-wide Home-step encrypt_root; on/off force it.
_ENC_CHOICES = ("default", "on", "off")

# A jetson row's Encryption cell: a fixed, disabled "off". The cell used to hold the whole
# sentence "off — jetson cannot encrypt", which the 90 px column cut to "off — jetson", so
# the part that says WHY was the part that was never on screen (GUI-29). The cell now
# shows only the value, which fits; the reason is its tooltip, and the row's Notes cell
# says it in words ("no root encryption — jetson builder limitation").
_JETSON_ENC_TEXT = "off"
_JETSON_ENC_REASON = (
    "off — jetson cannot encrypt: the Orin's single boot+root partition has no separate "
    "LUKS path, so its builder refuses --encrypt-root (docs/STANDALONE-DESKTOP.md).")


def _row_notes(role: str, platform: str) -> str:
    """The auto, read-only Notes cell (design 3.4): encryption reality + GPU + the
    'brand defaults only' caveat for the ARM desktop-client mesh rows."""
    cls = image_class("mesh", role)
    parts: list[str] = []
    if platform == "jetson":
        parts.append("no root encryption — jetson builder limitation")
    elif cls == "node":
        parts.append("root-encrypted (LUKS)")
    if role in _GPU_ROLES:
        parts.append("GPU")
    if cls == "desktop":
        parts.append("desktop client — checking asks who uses it; "
                     "theme it on the Branding step")
    return " · ".join(parts)


def _person_roles_of(roles) -> list[str]:
    """The desktop-people map's roles slot as a normalized list (issue #228). A bare
    string — the pre-#228 shape, which callers and tests still seed — is one role."""
    return normalize_user_roles([roles] if isinstance(roles, str) else roles)


class WorklistPage(QtWidgets.QWizardPage):
    """A checkable role x platform table sourced from ``ROLE_CHOICES["mesh"]`` — one
    row per (role, platform) pair, grouped under device-catalog family headers.
    Checking a row adds a WorklistEntry with that row's stable id
    (``f"{role}.{platform}"``); board/flavor are row attributes so an id never dangles
    on a board edit. validatePage reconciles the worklist against the checked rows and
    prunes unchecked ids from every ``Domain.images``."""

    def __init__(self, wiz):
        super().__init__()
        self.wiz = wiz
        self._catalog = device_catalog.load_catalog()
        # spec 2c: this IS the "mesh node" path's multi-image step. Say plainly that each
        # row is one server node image, that pki+be+fe are required together, and that
        # GPU / Edge-AI nodes can wait — the core "make each step clear" ask.
        self.setTitle("Choose the images to build")
        # Two lines at most: the wizard header clips the rest mid-sentence (GUI-14). The
        # desktop-people sentence is the body's, under the root-domain header it is about.
        self.setSubTitle(
            "Select every server node this mesh needs — PKI + Backend + Frontend are "
            "required together; GPU / Edge-AI nodes can be built later from a provided "
            "config.")
        lay = QtWidgets.QVBoxLayout(self)

        self.header = QtWidgets.QLabel("")
        self.header.setWordWrap(True)
        self.header.setTextFormat(Qt.TextFormat.RichText)
        lay.addWidget(self.header)
        lay.addWidget(page_intro(
            "Desktop devices can be added for the mesh's people: checking one asks who "
            "uses it (the account is created on the internal domain)."))

        # spec 2c convenience: one click checks the pki+be+fe trio (the minimum
        # buildable-together set) on whichever architectures the arch filter admits,
        # without disturbing any GPU/edge rows already picked — additive, never a reset.
        # Plus the arch filter + device search
        # (presentation only — a hidden checked row still builds).
        trio_row = QtWidgets.QWidget()
        trio_lay = QtWidgets.QHBoxLayout(trio_row)
        trio_lay.setContentsMargins(0, 0, 0, 0)
        self.trio_btn = QtWidgets.QPushButton("Select the required trio (pki + be + fe)")
        self.trio_btn.setToolTip(
            "PKI + Backend + Frontend are the minimum a mesh needs and are built "
            "together. Checks them on every architecture the filter beside this button "
            "admits — 'All architectures' selects the trio on x86 AND arm64. GPU / "
            "Edge-AI nodes can be added here or built later from a provided config.")
        self.trio_btn.clicked.connect(self._select_trio)
        trio_lay.addWidget(self.trio_btn)
        self.arch_filter = QtWidgets.QComboBox()
        self.arch_filter.addItem("All architectures", "")
        for arch in self._catalog.archs:
            if self._catalog.devices_for_arch(arch.id):
                self.arch_filter.addItem(arch.label, arch.id)
        trio_lay.addWidget(self.arch_filter)
        self.device_search = QtWidgets.QLineEdit()
        self.device_search.setPlaceholderText("Search devices / roles…")
        self.device_search.setClearButtonEnabled(True)
        trio_lay.addWidget(self.device_search, 1)
        lay.addWidget(trio_row)
        # ASK 18's disclosure. Default UNCHECKED: the arriving screen shows the
        # mesh-capable options and nothing else. Text (with the real count) is set after
        # the rows are built — see the ask-18 block below.
        self.show_non_mesh = QtWidgets.QCheckBox()
        self.show_non_mesh.setToolTip(
            "Devices with no cluster-node role: the single-image-only boards and the "
            "unsupported tier. Listing them here explains why they are absent; they are "
            "never checkable on this screen.")
        lay.addWidget(self.show_non_mesh)
        # The half of the sentence a checkbox could not wrap. Same words, a widget that
        # can reflow them; see the setText call in the ask-18 block below.
        self._non_mesh_hint = QtWidgets.QLabel(
            "Read-only \u2014 they build single images on the other path.")
        self._non_mesh_hint.setWordWrap(True)
        self._non_mesh_hint.setEnabled(False)
        lay.addWidget(self._non_mesh_hint)

        self.tree = QtWidgets.QTreeWidget()
        self.tree.setRootIsDecorated(True)
        self.tree.setHeaderLabels(
            ["", "Role", "Platform", "Board", "RAM", "Flavor/Desktop", "Encryption",
             "Services", "Notes"])
        # COLUMN SIZING. The check column is this page's PRIMARY control (it is what
        # selects a node to build), so it must be fully visible on arrival with no
        # dragging. It used to be a hardcoded 28px with NO resize policy set on the
        # header at all — every column sat at the 100px default while the check column
        # needed 60, and the #375 family-group rows indent children by indentation()
        # (20px), leaving ~8px for the checkbox indicator on a child row: the operator's
        # "selection buttons are only visible after expanding the column".
        hdr_view = self.tree.header()
        hdr_view.setMinimumSectionSize(24)
        # ResizeToContents measures the real indicator + indent and re-measures after
        # initializePage() populates the tree (the widths below are set once here).
        hdr_view.setSectionResizeMode(_COL_CHECK, QtWidgets.QHeaderView.ResizeMode.ResizeToContents)
        # Role/Platform are NOT ResizeToContents on purpose: their longest cells want
        # 391px/627px, which would push the rest of the row off-screen. Explicit widths
        # that fit the medium window instead.
        # 170px holds every buildable role id (the longest, "jetson-desktop", is ~80px)
        # with room. The family-group labels that head each block are wider than any
        # width this row can spare (bold: 196px for x86 and 300px or more for the ARM
        # families in Liberation Sans, 230px and up in DejaVu Sans), so they truncate, as
        # every one but x86 already did at the old 210px. So do the grey unbuildable
        # device rows' prose names (~467px), which keep their tooltip; that text is
        # informational, while the check/board/flavor controls are what the operator has
        # to act on. Platform's buildable-row label is a sentence that truncates at any
        # width that fits; 90px keeps "x86_64 host" whole and the start of the rest.
        self.tree.setColumnWidth(_COL_ROLE, 170)
        self.tree.setColumnWidth(_COL_PLATFORM, 90)
        # The combo columns are Interactive with explicit widths, never ResizeToContents.
        # When this page was written sizeHintForColumn() measured 0 for a column of
        # setItemWidget() combos (their item text is empty), so ResizeToContents
        # collapsed the column and HID the combos. On Qt 6.11 (PyQt6 and PySide6) it
        # measures each combo's sizeHint instead, which is its LONGEST item ("Tor onion
        # + Egress VPN"), so ResizeToContents would push the row off-screen. Either way,
        # no.
        # Board, RAM and Flavor/Desktop are then MEASURED, once the rows exist
        # (_fit_combo_columns, below the row loop): each as wide as the widest combo it
        # carries and as its header label, in the style and font this page is built with.
        # A pixel width fits only the font it was measured in: "orange-pi-5-plus" wants
        # 118px in Liberation Sans under Fusion and 137px in DejaVu Sans under Breeze, so
        # the 128px Board had cut it there, and the RAM column's 84px cut "choose…" under
        # Breeze. The widths set here are floors.
        #   Encryption 90 (fixed): "default" fits, and the header wants 67-85px. Its
        #     jetson cell shows only "off" and keeps the reason in its tooltip (GUI-29).
        #   Services 100 (fixed): "Egress VPN" and "Tor onion" show whole (75px of text
        #     room); "Tor onion + Egress VPN", its longest item, did not at 120 either.
        # BUDGET at the default 1040x780 window (a ~975-980px viewport), measured
        # 2026-11-11 offscreen at 9 pt: the check column (60px Fusion, 72px Breeze) + Role
        # + Platform + the three measured columns + these two leave Notes 181px (Fusion,
        # Liberation Sans), 150px (Fusion, DejaVu Sans), 140px (Breeze, Liberation) and
        # 109px (Breeze, DejaVu): over the 100px a Stretch section stops at, so nothing
        # scrolls sideways on arrival. The RAM column was added without re-budgeting:
        # the row overflowed by 42px, Notes sat at that floor and a horizontal scrollbar
        # showed (tests/test_pages_worklist_columns.py). A new column takes its width
        # FROM these, or that happens again. On a much narrower window, or a much bigger
        # font, the row does scroll horizontally — that is deliberate: squeezing the
        # combo columns would starve them into uselessness, and a scrollbar is the honest
        # answer. The CHECK column is unaffected either way: it is section 0 at viewport
        # x=0, so it stays visible without dragging at any width, which is what the
        # original report was about.
        self.tree.setColumnWidth(_COL_BOARD, 60)
        self.tree.setColumnWidth(_COL_RAM, 60)
        self.tree.setColumnWidth(_COL_FLAVOR, 60)
        self.tree.setColumnWidth(_COL_ENC, 90)
        self.tree.setColumnWidth(_COL_SERVICES, 100)
        # Notes absorbs the slack, replacing the accidental stretchLastSection outcome
        # that handed Notes 452px while Role starved at 100.
        hdr_view.setSectionResizeMode(_COL_NOTES, QtWidgets.QHeaderView.ResizeMode.Stretch)
        # Name what the per-row columns MEAN: Board + Flavor/Desktop are each node's
        # hardware target (spec 2c "pick the hardware per node"); Encryption is the
        # per-node root-disk choice (spec 4); Notes is auto-derived.
        hdr = self.tree.headerItem()
        hdr.setToolTip(_COL_BOARD, "Per-node hardware: the target board for ARM nodes.")
        hdr.setToolTip(_COL_RAM,
                       "Per-node hardware: the GB of RAM on the Raspberry Pi / Orange Pi "
                       "board (--ram-gb). One image serves every RAM size a board is sold "
                       "with, so the build cannot see it. Omnibus REQUIRES it ("
                       f"{role_vocab.min_ram_gb('omnibus')} GB or more; backend "
                       f"{role_vocab.min_ram_gb('backend')} GB); sizes below a role's floor "
                       "are not offered.")
        hdr.setToolTip(_COL_FLAVOR,
                       "Per-node hardware: image flavor (live / installer) or desktop variant.")
        hdr.setToolTip(_COL_ENC,
                       "Per-node root-disk encryption: 'default' inherits the Home-step "
                       "choice; 'on'/'off' override it for THIS node. The unattended LUKS "
                       "passphrase (Home step) is shared by every encrypted node.")
        hdr.setToolTip(_COL_SERVICES,
                       "Per-node scope:node infra service — expose THIS node as a Tor v3 "
                       ".onion (and, on rpi5, a node egress-VPN). ADDS to the mesh-wide "
                       "Network-page default; only shown where the platform's builder can "
                       "actually bake it (x86 tor; rpi5 tor + egress-vpn).")
        hdr.setToolTip(_COL_NOTES,
                       "Auto: this node's encryption reality, GPU, and client-brand caveats.")
        # The device tree and the desktop-users table share one vertical splitter, so the
        # person can drag the divide instead of living with a fixed 120 px table.
        self.split = QtWidgets.QSplitter(Qt.Orientation.Vertical)
        self.split.setChildrenCollapsible(False)
        self.split.addWidget(self.tree)
        lay.addWidget(self.split, 1)
        # Inline refusal for the RAM rule (no modal in page logic): set and shown by
        # validatePage when a checked omnibus row on a Pi / Orange Pi has no RAM.
        self.ram_error = QtWidgets.QLabel("")
        self.ram_error.setWordWrap(True)
        self.ram_error.setStyleSheet("color: #c0392b;")
        self.ram_error.setVisible(False)
        lay.addWidget(self.ram_error)

        # ── the mesh's desktop PEOPLE (operator ask 2026-08-14) ──────────────────
        # Checking a desktop-class row pops DesktopUserDialog; the collected pairs
        # live here, visible, and are stamped onto the entries on Next. The user is
        # provisioned on the internal Tailscale root domain (manifest User —
        # core/worklist.desktop_users); the Users step can later add the same
        # account to other domains, e.g. as an admin. The roles are the FULL set
        # (issue #228: the tier plus any grants) — the entry derives the tier.
        self._desktop_people: dict[str, tuple[str, list[str]]] = {}   # rid -> (user, roles)
        self.people_label = QtWidgets.QLabel("<b>Desktop users</b> — one per checked "
                                             "desktop; double-click a row to edit.")
        self.people_label.setVisible(False)
        self.people_pane = QtWidgets.QWidget()
        pane_lay = QtWidgets.QVBoxLayout(self.people_pane)
        pane_lay.setContentsMargins(0, 0, 0, 0)
        pane_lay.addWidget(self.people_label)
        self.people_table = QtWidgets.QTableWidget(0, 3)
        self.people_table.setHorizontalHeaderLabels(["Device", "Username", "Roles"])
        self.people_table.horizontalHeader().setStretchLastSection(True)
        self.people_table.verticalHeader().setVisible(False)
        self.people_table.setSelectionBehavior(
            QtWidgets.QAbstractItemView.SelectionBehavior.SelectRows)
        self.people_table.setEditTriggers(
            QtWidgets.QAbstractItemView.EditTrigger.NoEditTriggers)
        self.people_table.setMinimumHeight(60)
        self.people_table.setVisible(False)
        self.people_table.cellDoubleClicked.connect(self._edit_person)
        pane_lay.addWidget(self.people_table)
        self.people_pane.setVisible(False)
        self.split.addWidget(self.people_pane)
        self.split.setStretchFactor(0, 1)
        self.split.setStretchFactor(1, 0)

        # spec 4: answer the WHICH-device question for the fleet-wide LUKS passphrase —
        # it is set ONCE on the Home step and applies to every encrypted node here; the
        # per-row Encryption column above scopes WHETHER each node is encrypted.
        self.enc_hint = QtWidgets.QLabel(
            "Root-disk encryption is per node (the Encryption column). The unattended "
            "LUKS passphrase set on the Home step applies to EVERY encrypted node in "
            "this worklist.")
        self.enc_hint.setWordWrap(True)
        self.enc_hint.setStyleSheet("color: gray;")
        lay.addWidget(self.enc_hint)

        # gray helper: reinforce that each row = one node, the columns = per-node
        # hardware, and point forward to the SERVICES / domains / users steps that
        # follow (STEP 3-6) so the mesh-node path reads as an obvious sequence.
        self.hint = QtWidgets.QLabel(
            "Each row is one server node image, grouped by device family. The Board, RAM "
            "and Flavor/Desktop columns set that node's hardware; the Notes column is filled "
            "in automatically. Grayed rows are devices with no mesh role — shown so the "
            "answer is honest, never buildable from here. Next you'll choose the cluster "
            "services this mesh runs (once, for every node — they are baked into the "
            "shared cluster GitOps tree), then the domains and users.")
        self.hint.setWordWrap(True)
        self.hint.setStyleSheet("color: gray;")
        lay.addWidget(self.hint)

        # id -> the checkable QTreeWidgetItem (the _helpers.check_worklist_rows contract:
        # `.rows` is a mapping id -> item, and each item carries the check state on
        # column 0). id -> (board_combo|None, flavor_combo|None) for validatePage reads.
        self.rows: dict[str, QtWidgets.QTreeWidgetItem] = {}
        self._combos: dict[str, tuple[QtWidgets.QComboBox | None,
                                      QtWidgets.QComboBox | None]] = {}
        # id -> per-row encrypt_root combo (None for jetson, which cannot encrypt — its
        # cell is a disabled display and validatePage keeps the prior/default value).
        self._enc_combos: dict[str, QtWidgets.QComboBox | None] = {}
        # id -> per-row Services combo (None where the platform expresses no per-node
        # infra service). Each item's data is the infra_services tuple it selects.
        self._services_combos: dict[str, QtWidgets.QComboBox | None] = {}
        # per-row board RAM combo (Pi / Orange Pi node rows only; None elsewhere)
        self._ram_combos: dict[str, QtWidgets.QComboBox | None] = {}
        self._id_axes: dict[str, tuple[str, str]] = {}   # id -> (role, platform)
        # family id -> group header item; per-item arch (for the arch filter).
        self._family_items: dict[str, QtWidgets.QTreeWidgetItem] = {}
        self._item_arch: dict[int, str] = {}

        for role, platforms, _label in ROLE_CHOICES["mesh"]:
            for platform in platforms:
                self._build_row(role, platform)
        self._fit_combo_columns()

        # ASK 18, verbatim: "image/roles that cant be a mesh should be excluded from mesh
        # generation options."
        #
        # This screen carried 38 rows for devices that cannot be a mesh node — 11
        # single-image-only boards (chromebook, the three La Frite boards, seven Orange
        # Pis) and 27 unsupported devices — against 10 checkable role rows. They were
        # added as honest visibility (#351: "the device exists, and here is exactly why it
        # has nothing to build on the mesh path"), and #351 was right that DELETING them
        # is a regression: silence is not honesty, and "why is my Orange Pi not here" is a
        # real question this screen should answer.
        #
        # So they are EXCLUDED, not deleted: built once, hidden by default, and brought
        # back by one explicitly-labelled checkbox that names how many there are. The
        # default view is exactly the mesh-capable options and nothing else, which is the
        # ask; the #351 guarantee is one click away and still uncheckable when shown.
        #
        # The gate is device_catalog.mesh_capable() — the catalog predicate, derived from
        # ROLE_CHOICES + role_allow + rpi_boards_for_role — NOT a list of device ids kept
        # here. A device that gains a mesh role appears on this screen in the same commit
        # that gives it one, with no edit to this page.
        self._info_items: list[QtWidgets.QTreeWidgetItem] = []
        for dev in self._catalog.devices:
            if device_catalog.mesh_capable(dev.id):
                continue   # covered by its platform's checkable role rows above
            self._info_items.append(self._build_info_row(dev))
        # SHORT label + a WRAPPED QLabel beneath it. A QCheckBox cannot word-wrap, so
        # its full prose became a 739px un-shrinkable minimum, which exceeded the
        # wizard's 736px medium width -- and a QWizard sizes to its widest page, so this
        # one line dragged EVERY page wider, permanently. The count stays on the control
        # (it is what the operator is deciding about); the explanation moves to a label
        # that can actually reflow.
        self.show_non_mesh.setText(
            f"Also list the {len(self._info_items)} devices that cannot be mesh nodes")
        self.show_non_mesh.toggled.connect(self._apply_filter)

        # expand the buildable groups; collapse the info-only ones (visibility without
        # noise). A group is buildable iff any child carries an entry id.
        for fitem in self._family_items.values():
            has_rows = any(
                fitem.child(i).data(_COL_CHECK, Qt.ItemDataRole.UserRole) is not None
                for i in range(fitem.childCount()))
            fitem.setExpanded(has_rows)

        self.tree.itemChanged.connect(self._on_item_changed)
        self.tree.itemClicked.connect(self._on_item_clicked)
        self.arch_filter.currentIndexChanged.connect(self._apply_filter)
        self.device_search.textChanged.connect(self._apply_filter)
        # Run the filter ONCE at construction so the excluded rows are already hidden on
        # arrival. Without this the ask-18 exclusion would only take effect after the
        # operator touched the arch filter or the search box — i.e. never, on the screen
        # they complained about.
        self._apply_filter()

    # ---- tree construction ---------------------------------------------------------
    def _family_group(self, family_id: str) -> QtWidgets.QTreeWidgetItem:
        """The (lazily created) family header row: bold label + arch + the family's
        honesty badge (EXPERIMENTAL rides up from its devices, e.g. NVIDIA Jetson)."""
        item = self._family_items.get(family_id)
        if item is not None:
            return item
        fam = self._catalog.family(family_id)
        arch = next((a.label for a in self._catalog.archs if a.id == fam.arch), fam.arch)
        item = QtWidgets.QTreeWidgetItem(self.tree)
        item.setText(_COL_ROLE, f"{fam.label} — {arch}")
        statuses = {d.status for d in self._catalog.devices_in_family(family_id)}
        if "supported" not in statuses and "experimental" in statuses:
            badge, color = status_badge("experimental")
            item.setText(_COL_NOTES, badge)
            item.setForeground(_COL_NOTES, QtGui.QBrush(QtGui.QColor(color)))
        item.setFlags(Qt.ItemFlag.ItemIsEnabled)   # a header: no check, no select
        font = item.font(_COL_ROLE)
        font.setBold(True)
        item.setFont(_COL_ROLE, font)
        self._family_items[family_id] = item
        self._item_arch[id(item)] = fam.arch
        return item

    def _platform_family(self, platform: str) -> str:
        """A mesh platform's device family (via its default catalog device)."""
        return self._catalog.device(
            device_catalog.default_device_for_platform(platform)).family

    def _build_row(self, role: str, platform: str) -> None:
        rid = entry_id(role, platform)
        group = self._family_group(self._platform_family(platform))
        item = QtWidgets.QTreeWidgetItem(group)
        item.setFlags(item.flags() | Qt.ItemFlag.ItemIsUserCheckable)
        item.setCheckState(_COL_CHECK, Qt.CheckState.Unchecked)
        item.setText(_COL_ROLE, role)
        item.setText(_COL_PLATFORM, PLATFORM_LABELS.get(platform, platform))
        notes = _row_notes(role, platform)
        item.setText(_COL_NOTES, notes)
        # Notes stretches into what is left, which is 100 px at the netbook size: the
        # whole text is the cell's tooltip, as on the read-only device rows below.
        item.setToolTip(_COL_NOTES, notes)
        item.setData(_COL_CHECK, Qt.ItemDataRole.UserRole, rid)
        self._item_arch[id(item)] = self._catalog.device(
            device_catalog.default_device_for_platform(platform)).arch

        board_combo = flavor_combo = None
        # rpi5's board choices are ROLE-dependent: a node role (pki/be/fe) may target
        # rpi5/rpi4 only — rpi3 is desktop-only (1GB RAM can't host the node stack), so
        # offering it here would let a superadmin queue a build that hard-errors. Every
        # other platform's board list is role-independent (_BOARD_CHOICES).
        #
        # ALL combos embedded in this tree are NoWheelComboBox — a plain QComboBox
        # eats wheel events while the operator scrolls the 17-row table and silently
        # flips the value under the cursor. That is how the wave-1 rpi5-desktop.rpi5
        # entry became board=rpi4 (one notch below the rpi5 default) and re-keyed its
        # binpkg pool to the cold snap-build-pi4 (issue #46); the same flip on the
        # encrypt combo would silently toggle a node's disk encryption.
        boards = rpi_boards_for_role(role) if platform == "rpi5" else _BOARD_CHOICES.get(platform)
        if boards:
            board_combo = NoWheelComboBox()
            board_combo.addItems(list(boards))
            self.tree.setItemWidget(item, _COL_BOARD, board_combo)
        if _FLAVOR_CHOICES.get(platform):
            flavor_combo = NoWheelComboBox()
            if platform in ("orangepi5", "orangepi4-lts"):
                # An Orange Pi NODE is installer-only (live runs from RAM; the builder
                # refuses it), so the only honest choice is offered.
                flavor_combo.addItems(list(orangepi_flavors_for_role(platform, role)))
            else:
                flavor_combo.addItems(list(_FLAVOR_CHOICES[platform]))
            self.tree.setItemWidget(item, _COL_FLAVOR, flavor_combo)

        # per-node board RAM (--ram-gb) for Pi / Orange Pi NODE rows.
        ram_combo = None
        if platform in _RAM_PLATFORMS and image_class("mesh", role) == "node" \
                and role_vocab.min_ram_gb(role) is not None:
            ram_combo = NoWheelComboBox()
            ram_combo.setToolTip(
                "GB of RAM on this board (--ram-gb). "
                + ("Required: omnibus runs every cluster role on one node and needs "
                   f"{role_vocab.min_ram_gb(role)} GB or more." if role_vocab.ram_required(role)
                   else "Optional: when given, below "
                   f"{role_vocab.min_ram_gb(role)} GB is refused."))
            self.tree.setItemWidget(item, _COL_RAM, ram_combo)
            self._fill_ram_combo(ram_combo, role, platform,
                                 board_combo.currentText() if board_combo is not None else "")
            if board_combo is not None:
                board_combo.currentTextChanged.connect(
                    lambda b, c=ram_combo, r=role, p=platform: self._fill_ram_combo(c, r, p, b))

        # per-node root-disk encryption (spec 4). jetson cannot encrypt (its builder
        # forces off, _resolve_encrypt_root), so its cell is a disabled display; every
        # other platform gets a default/on/off combo defaulting to "default" (inherit
        # the Home-step choice) — additive + byte-identical for existing worklists.
        enc_combo = None
        if platform == "jetson":
            disp = NoWheelComboBox()
            disp.addItem(_JETSON_ENC_TEXT)
            disp.setToolTip(_JETSON_ENC_REASON)
            disp.setEnabled(False)
            item.setToolTip(_COL_ENC, _JETSON_ENC_REASON)
            self.tree.setItemWidget(item, _COL_ENC, disp)
        else:
            enc_combo = NoWheelComboBox()
            enc_combo.addItems(list(_ENC_CHOICES))
            self.tree.setItemWidget(item, _COL_ENC, enc_combo)

        # per-node scope:node infra services (Tor onion / node egress-VPN). Only built
        # where the platform's builder can express one (x86 tor; rpi5 tor+egress) — an
        # inexpressible platform gets no combo, so the GUI can never offer a dead flag.
        services_combo = None
        infra_opts = _infra_service_options(platform)
        if infra_opts:
            services_combo = NoWheelComboBox()
            for label, tup in infra_opts:
                services_combo.addItem(label, tup)
            self.tree.setItemWidget(item, _COL_SERVICES, services_combo)

        self.rows[rid] = item
        self._combos[rid] = (board_combo, flavor_combo)
        self._ram_combos[rid] = ram_combo
        self._enc_combos[rid] = enc_combo
        self._services_combos[rid] = services_combo
        self._id_axes[rid] = (role, platform)
        self._sync_combo_enabled(rid)

    def _build_info_row(self, dev) -> "QtWidgets.QTreeWidgetItem":
        """A disabled, uncheckable visibility row (#351): the device exists, and here
        is exactly why it has nothing to build on the mesh path.

        Returns the item so the caller can register it in ``_info_items`` — ask 18 hides
        these by default, and the filter needs to know which rows are the excluded ones
        rather than re-deriving it per keystroke."""
        group = self._family_group(dev.family)
        item = QtWidgets.QTreeWidgetItem(group)
        item.setText(_COL_ROLE, dev.label)
        item.setText(_COL_PLATFORM, dev.soc)
        if dev.status == "unsupported":
            badge, _color = status_badge("unsupported")
            reason = f"{badge} — {dev.reason}"
        else:
            reason = ("no mesh/cluster-node role — "
                      + (dev.notes or "single-image flows only"))
            if dev.status == "experimental":
                reason = f"{status_badge('experimental')[0]} · {reason}"
        item.setText(_COL_NOTES, reason)
        for col in (_COL_ROLE, _COL_PLATFORM, _COL_NOTES):
            item.setToolTip(col, reason)
        item.setFlags(Qt.ItemFlag.NoItemFlags)   # visible, never checkable/selectable
        self._item_arch[id(item)] = dev.arch
        return item

    # ---- flow restriction hook (issue #50) -------------------------------------------
    def _allowed_roles(self) -> set[str] | None:
        """Which ROLE rows this page may OFFER for the current flow, or None for the
        full catalog (the default). A side-flow narrows the offer by setting
        ``wiz.worklist_role_allow`` (an iterable of mesh role ids) — the
        create-nodes-for-local-cloud gate restricts it to the laptop + node types
        (LocalCloudNodesPage.LOCALCLOUD_ALLOWED_ROLES); any other ModePage commit
        clears it back to None. A hook on THIS page rather than a forked page:
        the rows, ids, combos and validatePage contract stay single-sourced."""
        allow = getattr(self.wiz, "worklist_role_allow", None)
        return None if allow is None else set(allow)

    # ---- arch/search filtering (presentation only) ----------------------------------
    def _apply_filter(self, *_a) -> None:
        arch = self.arch_filter.currentData() or ""
        needle = self.device_search.text().strip().lower()
        allowed = self._allowed_roles()
        # ASK 18: the non-mesh-capable rows are excluded from the arriving view. Folded
        # into the EXISTING filter rather than given a hide-pass of its own, because two
        # independent writers of setHidden on the same items is how a row ends up visible
        # after an arch filter clears — the search filter would have un-hidden every
        # excluded row on the next keystroke.
        excluded = set() if self.show_non_mesh.isChecked() else {id(i) for i in self._info_items}
        for fitem in self._family_items.values():
            any_visible = False
            for i in range(fitem.childCount()):
                child = fitem.child(i)
                show = id(child) not in excluded
                # restricted flow: only the allow-set's role rows are on offer — the
                # info rows (no entry id) are withdrawn too, they explain a catalog
                # this flow deliberately does not show.
                if allowed is not None:
                    rid = child.data(_COL_CHECK, Qt.ItemDataRole.UserRole)
                    show = show and (rid in self._id_axes
                                     and self._id_axes[rid][0] in allowed)
                show = show and (not arch or self._item_arch.get(id(child), "") == arch)
                if show and needle:
                    hay = " ".join(child.text(c) for c in
                                   (_COL_ROLE, _COL_PLATFORM, _COL_NOTES)).lower()
                    show = needle in hay
                child.setHidden(not show)
                any_visible = any_visible or show
            fitem.setHidden(not any_visible)

    # ---- id/row exposure (WS-FLOWUI contract for tests + IDENTUI/REVIEWUI) --------
    def row_for_id(self, rid: str) -> QtWidgets.QTreeWidgetItem:
        """The checkable QTreeWidgetItem for a stable entry id (``f"{role}.{platform}"``)."""
        return self.rows[rid]

    # ---- state helpers -----------------------------------------------------------
    def _is_checked(self, item: QtWidgets.QTreeWidgetItem) -> bool:
        return item.checkState(_COL_CHECK) == Qt.CheckState.Checked

    def _sync_combo_enabled(self, rid: str) -> None:
        on = self._is_checked(self.rows[rid])
        for combo in (*self._combos[rid], self._enc_combos[rid],
                      self._services_combos[rid], self._ram_combos.get(rid)):
            if combo is not None:
                combo.setEnabled(on)

    def _on_item_changed(self, item: QtWidgets.QTreeWidgetItem, _col: int) -> None:
        rid = item.data(_COL_CHECK, Qt.ItemDataRole.UserRole)
        if rid in self._combos:
            self._sync_combo_enabled(rid)
        # Desktop rows carry a PERSON (operator ask 2026-08-14). Checking one adds a
        # PLACEHOLDER pair (unnamed) to the on-screen table and disables Next until
        # it is named (isComplete). The modal who-uses-it dialog is NEVER opened
        # from this signal: programmatic setCheckState (test helpers, initializePage
        # re-seeding without blockSignals) would hang forever on a dialog. A real
        # mouse click reaches _on_item_clicked below, which prompts immediately —
        # so the interactive flow still asks the moment the box is ticked.
        if rid in self._id_axes:
            role, _platform = self._id_axes[rid]
            if takes_person(role):
                if self._is_checked(item) and rid not in self._desktop_people:
                    self._desktop_people[rid] = ("", ["user"])
                    self._refresh_people_table()
                elif not self._is_checked(item) and rid in self._desktop_people:
                    del self._desktop_people[rid]
                    self._refresh_people_table()
        self.completeChanged.emit()

    def _on_item_clicked(self, item: QtWidgets.QTreeWidgetItem, _col: int) -> None:
        """Mouse-only companion to _on_item_changed: itemClicked never fires for a
        programmatic check, so the modal prompt here can never hang a test. Cancel
        means "not this device after all" — the row is unchecked again."""
        rid = item.data(_COL_CHECK, Qt.ItemDataRole.UserRole)
        if rid not in self._id_axes or not self._is_checked(item):
            return
        user, _roles = self._desktop_people.get(rid, (None, []))
        if user == "" and not self._ask_person(rid):
            self.tree.blockSignals(True)
            item.setCheckState(_COL_CHECK, Qt.CheckState.Unchecked)
            self.tree.blockSignals(False)
            del self._desktop_people[rid]
            self._refresh_people_table()
            self._sync_combo_enabled(rid)
            self.completeChanged.emit()

    # ── desktop-people helpers (operator ask 2026-08-14) ─────────────────────────
    def _device_label(self, rid: str) -> str:
        role, platform = self._id_axes[rid]
        return f"{role} ({PLATFORM_LABELS.get(platform, platform)})"

    def _ask_person(self, rid: str) -> bool:
        """Open the who-uses-it dialog for rid (prefilled when editing). True iff
        accepted; the collected pair lands in _desktop_people + the table. The
        roles are the dialog's FULL set — tier + grants (issue #228)."""
        prev = self._desktop_people.get(rid, ("", ["user"]))
        dlg = DesktopUserDialog(self._device_label(rid), prev[0], prev[1], self)
        if dlg.exec() != QtWidgets.QDialog.DialogCode.Accepted:
            return False
        self._desktop_people[rid] = (dlg.user(), dlg.person_roles())
        self._refresh_people_table()
        # Issue #50: naming the person is the moment isComplete() can flip True — the
        # placeholder that disabled Next lives in _desktop_people, and this is the only
        # write that fills it in. Without this emit only the CANCEL path and the row
        # toggles told the wizard to re-read isComplete(), so a fully valid selection
        # left Next disabled until some unrelated node row was toggled off->on.
        self.completeChanged.emit()
        return True

    def _edit_person(self, table_row: int, _col: int) -> None:
        it = self.people_table.item(table_row, 0)
        rid = it.data(Qt.ItemDataRole.UserRole) if it is not None else None
        if rid in self._desktop_people:
            self._ask_person(rid)

    def _refresh_people_table(self) -> None:
        self.people_table.setRowCount(len(self._desktop_people))
        for i, (rid, (user, roles)) in enumerate(self._desktop_people.items()):
            dev = QtWidgets.QTableWidgetItem(self._device_label(rid))
            dev.setData(Qt.ItemDataRole.UserRole, rid)
            self.people_table.setItem(i, 0, dev)
            name_item = QtWidgets.QTableWidgetItem(
                user or "⚠ double-click to set the user")
            if not user:
                name_item.setForeground(QtGui.QBrush(QtGui.QColor("#c62828")))
            self.people_table.setItem(i, 1, name_item)
            # precedence order on screen whatever fed the map (issue #228)
            self.people_table.setItem(
                i, 2, QtWidgets.QTableWidgetItem(", ".join(_person_roles_of(roles))))
        visible = bool(self._desktop_people)
        was_hidden = not self.people_pane.isVisibleTo(self)
        self.people_pane.setVisible(visible)
        if visible and was_hidden:
            # open the table at a modest height (a row or two); the person drags from there
            total = max(self.split.height(), 1)
            self.split.setSizes([max(total - 150, 1), 150])
        self.people_label.setVisible(visible)
        self.people_table.setVisible(visible)

    def _select_trio(self) -> None:
        """spec 2c: check the pki+be+fe rows in one click, on every architecture the arch
        filter currently admits — "All architectures" checks the trio on x86 AND arm64,
        because pki/be/fe are buildable on both (ROLE_CHOICES gives each of them
        ("x86", "rpi5")), and a superadmin who has not narrowed the filter means all of
        them. Pinning this to x86 (as it did until 2026-07-17) silently ignored the
        dropdown and produced an x86-only mesh from a button that claims to select "the
        required trio".

        Arch membership is read from the SAME ``_item_arch`` map ``_apply_filter`` uses,
        so the button and the filter can never disagree about what an architecture
        contains. Additive — it never unchecks a GPU/edge row the superadmin already
        picked (the trio is the REQUIRED-together minimum, not the whole worklist)."""
        arch = self.arch_filter.currentData() or ""      # "" == All architectures
        self.tree.blockSignals(True)
        for rid, item in self.rows.items():
            if rid.split(".", 1)[0] not in _REQUIRED_TRIO:
                continue
            if arch and self._item_arch.get(id(item), "") != arch:
                continue
            # EXPERIMENTAL boards (the Orange Pi node rows — no Orange Pi has booted an
            # image from this repo) are opt-in row by row, never part of the one-click
            # "required trio".
            _role, platform = self._id_axes[rid]
            if self._catalog.device(
                    device_catalog.default_device_for_platform(platform)).status == "experimental":
                continue
            item.setCheckState(_COL_CHECK, Qt.CheckState.Checked)
        self.tree.blockSignals(False)
        for rid in self.rows:
            self._sync_combo_enabled(rid)
        self.completeChanged.emit()

    def isComplete(self) -> bool:
        # ≥1 checked row, AND every checked desktop has its person named (the
        # placeholder rows _on_item_changed adds keep Next disabled until the
        # who-uses-it dialog — double-click the table row — has been answered).
        if not any(self._is_checked(it) for it in self.rows.values()):
            return False
        return all(user for user, _roles in self._desktop_people.values())

    @staticmethod
    def _contents_width(combo) -> int:
        """The width ``combo`` asks for to show its longest item. Not its plain
        sizeHint(): these combos adjust to their contents on FIRST SHOW, and until then
        the hint is a placeholder (measured: 72px for every RAM combo, whose "choose…"
        wants 80 once shown). Asking under AdjustToContents computes it now."""
        policy = combo.sizeAdjustPolicy()
        combo.ensurePolished()
        combo.setSizeAdjustPolicy(QtWidgets.QComboBox.SizeAdjustPolicy.AdjustToContents)
        try:
            return combo.sizeHint().width()
        finally:
            combo.setSizeAdjustPolicy(policy)

    def _fit_combo_columns(self) -> None:
        """Board, RAM and Flavor/Desktop: as wide as the widest combo each column carries
        and as its header label, measured in the style and font the page is built with
        (the sizing block in __init__ says why not ResizeToContents, and why not a fixed
        pixel width). Never narrower than the floor __init__ set."""
        hdr = self.tree.header()
        for col in (_COL_BOARD, _COL_RAM, _COL_FLAVOR):
            need = max(hdr.sectionSize(col), hdr.sectionSizeHint(col))
            it = QtWidgets.QTreeWidgetItemIterator(self.tree)
            while it.value():
                combo = self.tree.itemWidget(it.value(), col)
                if combo is not None:
                    need = max(need, self._contents_width(combo))
                it += 1
            self.tree.setColumnWidth(col, need)

    # ---- (de)serialize the check/axes state against the worklist -----------------
    def initializePage(self) -> None:
        cfg = self.wiz.cfg
        self.header.setText(
            "All nodes join the Tailscale root domain "
            f"<b>{cfg.effective_superdomain()}</b> (edit on the Network page). "
            "Superadmins belong to it.")

        wl = getattr(self.wiz, "worklist", None)
        # re-seed the desktop-people map from the saved entries (revisit path); a
        # fresh flow starts empty. Rebuilt BEFORE the check-state loop so the
        # blockSignals'd programmatic checks below never pop the dialog.
        self._desktop_people = {
            e.id: (e.desktop_user, list(e.desktop_user_roles))
            for e in (wl.entries if wl is not None else ())
            if e.desktop_user and e.id in self.rows}
        self._refresh_people_table()
        self.tree.blockSignals(True)
        if wl is not None and wl.entries:
            by_id = {e.id: e for e in wl.entries}
            for rid, item in self.rows.items():
                e = by_id.get(rid)
                item.setCheckState(_COL_CHECK,
                                   Qt.CheckState.Checked if e else Qt.CheckState.Unchecked)
                if e is not None:
                    self._apply_axes_to_combos(rid, e.board, e.flavor)
                    enc_combo = self._enc_combos[rid]
                    if enc_combo is not None and e.encrypt_root:
                        j = enc_combo.findText(e.encrypt_root)
                        if j >= 0:
                            enc_combo.setCurrentIndex(j)
                    self._apply_infra_to_combo(rid, e.infra_services)
                    self._apply_ram_to_combo(rid, e.ram_gb)
        else:
            # fresh mesh entry: pre-check the mode-default row so the flow is navigable
            # (like RolePage preselecting MODE_DEFAULT_ROLE) — the superadmin adds more.
            for it in self.rows.values():
                it.setCheckState(_COL_CHECK, Qt.CheckState.Unchecked)
            default_id = self._default_row_id(cfg.role, cfg.platform)
            if default_id is not None:
                self.rows[default_id].setCheckState(_COL_CHECK, Qt.CheckState.Checked)
        self.tree.blockSignals(False)
        # ── flow restriction (issue #50): enforce the allow-set on the CHECK STATE,
        # not just visibility — the arch/search filter is presentation-only ("a
        # hidden checked row still builds"), so a merely-hidden disallowed row
        # (a loaded worklist, the default pre-check) would still be collected. ──
        allowed = self._allowed_roles()
        if allowed is not None:
            self.tree.blockSignals(True)
            for rid, item in self.rows.items():
                if self._id_axes[rid][0] not in allowed:
                    item.setCheckState(_COL_CHECK, Qt.CheckState.Unchecked)
            self.tree.blockSignals(False)
        # the ask-18 disclosure lists devices with NO mesh role — inside a restricted
        # flow the restriction hides them regardless, so the checkbox would be a dead
        # control; it only shows when the full catalog is on offer.
        self.show_non_mesh.setVisible(allowed is None)
        self._apply_filter()
        # Reconcile the people map against the check states (the loop above ran
        # under blockSignals, so _on_item_changed never saw these): every checked
        # desktop row needs at least the PLACEHOLDER pair — otherwise the
        # default-precheck path would disable Next with an EMPTY table and no
        # visible reason — and an unchecked row's person is forgotten.
        for rid, item in self.rows.items():
            role, _p = self._id_axes[rid]
            if not takes_person(role):
                continue
            if self._is_checked(item) and rid not in self._desktop_people:
                self._desktop_people[rid] = ("", ["user"])
            elif not self._is_checked(item) and rid in self._desktop_people:
                del self._desktop_people[rid]
        self._refresh_people_table()
        for rid in self.rows:
            self._sync_combo_enabled(rid)
        self.completeChanged.emit()

    def _apply_infra_to_combo(self, rid: str, infra_services) -> None:
        """Reflect a saved entry's infra_services onto its Services combo (match the
        item whose data tuple equals the saved set; fall back to '—')."""
        combo = self._services_combos[rid]
        if combo is None:
            return
        want = tuple(infra_services or ())
        for i in range(combo.count()):
            if tuple(combo.itemData(i) or ()) == want:
                combo.setCurrentIndex(i)
                return
        combo.setCurrentIndex(0)                       # unknown/inexpressible -> none

    def _fill_ram_combo(self, combo, role: str, platform: str, board: str) -> None:
        """(Re)fill a row's RAM combo for ``board``: the board's RAM sizes at or above
        the role's floor (scripts/_roles-lib.sh), plus "—" (not stated) for the roles
        that do not require it, or a "choose…" prompt for omnibus. Keeps the current
        size when the new board still offers it."""
        keep = combo.currentData()
        key = board or _RAM_BOARD_FALLBACK.get(platform, "")
        combo.blockSignals(True)
        combo.clear()
        combo.addItem(_RAM_PROMPT if role_vocab.ram_required(role) else _RAM_UNSTATED, "")
        for gb in role_vocab.ram_choices(role, key):
            combo.addItem(f"{gb} GB", str(gb))
        i = combo.findData(keep) if keep else -1
        combo.setCurrentIndex(i if i >= 0 else 0)
        combo.blockSignals(False)

    def _apply_ram_to_combo(self, rid: str, ram_gb: str) -> None:
        combo = self._ram_combos.get(rid)
        if combo is None or not ram_gb:
            return
        i = combo.findData(str(ram_gb))
        if i >= 0:
            combo.setCurrentIndex(i)

    def _apply_axes_to_combos(self, rid: str, board: str, flavor: str) -> None:
        board_combo, flavor_combo = self._combos[rid]
        if board_combo is not None and board:
            i = board_combo.findText(board)
            if i >= 0:
                board_combo.setCurrentIndex(i)
        if flavor_combo is not None and flavor:
            i = flavor_combo.findText(flavor)
            if i >= 0:
                flavor_combo.setCurrentIndex(i)

    def _default_row_id(self, role: str, platform: str) -> str | None:
        """The row to pre-check on a fresh mesh entry: the (role, platform) combo if it
        exists, else the role's first platform, else the first row overall."""
        exact = entry_id(role, platform)
        if exact in self.rows:
            return exact
        for rid, (r, _p) in self._id_axes.items():
            if r == role:
                return rid
        return next(iter(self.rows), None)

    def validatePage(self) -> bool:
        cfg = self.wiz.cfg
        wl = getattr(self.wiz, "worklist", None)
        prior = {e.id: e for e in wl.entries} if wl is not None else {}

        entries: list[WorklistEntry] = []
        allowed = self._allowed_roles()
        for rid, item in self.rows.items():          # dict preserves row (table) order
            if not self._is_checked(item):
                continue
            role, platform = self._id_axes[rid]
            if allowed is not None and role not in allowed:
                continue     # restriction hook: a disallowed row is never collected
            board_combo, flavor_combo = self._combos[rid]
            board = board_combo.currentText() if board_combo is not None else ""
            flavor = flavor_combo.currentText() if flavor_combo is not None else ""
            keep = prior.get(rid)                     # a row staying checked KEEPS its state
            # per-row encryption (spec 4): read the combo where present; jetson (no combo)
            # keeps its prior/default value (materialize forces it off regardless). Combos
            # default to "default", so an untouched worklist is byte-identical to before.
            enc_combo = self._enc_combos[rid]
            if enc_combo is not None:
                encrypt_root = enc_combo.currentText()
            else:
                encrypt_root = keep.encrypt_root if keep else "default"
            # per-node infra services: read the Services combo's selected tuple where
            # present; a platform with no combo keeps its prior/empty set (materialize
            # drops anything inexpressible anyway). Untouched combos sit on '—' == (),
            # so an existing worklist stays byte-identical.
            services_combo = self._services_combos[rid]
            if services_combo is not None:
                infra_services = tuple(services_combo.currentData() or ())
            else:
                infra_services = keep.infra_services if keep else ()
            # the desktop person collected by the check-popup (desktop-class rows
            # only; a node rid is never in the map). The pair rides the entry into
            # materialize: the TIER as --person-role on this image + a manifest User
            # holding the full role set on the internal Tailscale root domain. The
            # entry derives desktop_user_role (the tier) from the set (issue #228).
            ram_combo = self._ram_combos.get(rid)
            ram_gb = (ram_combo.currentData() or "") if ram_combo is not None else ""
            person_user, person_roles = self._desktop_people.get(rid, ("", ["user"]))
            entries.append(WorklistEntry(
                role=role, platform=platform, board=board, flavor=flavor,
                desktop=keep.desktop if keep else "",
                encrypt_root=encrypt_root,
                packages_add=keep.packages_add if keep else "",
                packages_drop=keep.packages_drop if keep else "",
                infra_services=infra_services,
                desktop_user=person_user,
                desktop_user_roles=_person_roles_of(person_roles),
                # per-image hostname (issue #229) is edited on the System step; a row
                # staying checked keeps the name it was given there, a new row starts
                # blank (= the builder's role-derived name).
                hostname=keep.hostname if keep else "",
                ram_gb=ram_gb,
            ))
        if not entries:
            return False   # isComplete() already blocks Next; guard the collect path too
        if any(person_problem(e.role, e.desktop_user) for e in entries):
            return False   # a checked desktop must name its person (isComplete mirror)
        # The RAM rule (inline, never a modal): an omnibus row on a Pi / Orange Pi must
        # say how much RAM its board has — the builder refuses it otherwise.
        missing = [f"{e.role} on the {_RAM_PLATFORM_NAMES.get(e.platform, e.platform)}"
                   for e in entries
                   if e.platform in _RAM_PLATFORMS and role_vocab.ram_required(e.role)
                   and not e.ram_gb]
        if missing:
            self.ram_error.setText(
                "Pick the board's RAM in the RAM column for: " + ", ".join(missing)
                + ". Omnibus runs every cluster role on one node and needs "
                f"{role_vocab.min_ram_gb('omnibus')} GB or more; "
                "the image cannot tell how much RAM the board has.")
            self.ram_error.setVisible(True)
            return False
        self.ram_error.setVisible(False)

        checked = {e.id for e in entries}
        # dangling-ref reconciliation: an unchecked row's id can no longer be attached.
        for d in cfg.domains:
            d.images = [i for i in d.images if i in checked]

        # the shared downstream pages gate on the OPTION-SUPERSET (x86 supports the most
        # fields); per-entry correctness is materialize()'s job (its platform gates make
        # a stale base field a no-op). role is the first checked row's (primary).
        cfg.role = entries[0].role
        cfg.platform = "x86"
        # The Desktop step's per-row spec lives on the entry and is not a column here:
        # carry it across this rebuild by row id, so Back to the worklist and Next again
        # never loses what was chosen on the Desktop step.
        prev = getattr(self.wiz, "worklist", None)
        if prev is not None:
            kept = {e.id: e.desktop_spec for e in prev.entries if getattr(e, "desktop_spec", None)}
            for e in entries:
                if e.id in kept and not e.desktop_spec:
                    e.desktop_spec = kept[e.id]
        self.wiz.worklist = WorklistConfig(base=cfg, entries=entries)
        return True
