"""The HugMesh go-live wizard — the Studio GUI front-end to the CANONICAL
driver (specs/usr/sbin/hugmesh-go-live).

Step flow (design v1): preflight status → exposure model → provider pick → inputs
(CLUSTER_DOMAIN autofill) → generate (driver `plan`) → verify (edge checklist +
posture recheck) → explicit human-confirm commit. Every action is a driver
subcommand dispatched via core.golive_driver.GoLiveDriver; this page set is a THIN
front-end — exactly like hugmesh-go-live-cli and the ncurses
hugmesh-go-live-menu, it only ever calls `hugmesh-go-live <verb>` and adds
NO logic of its own.

The commit stays double-confirmed by design: the GUI arms its button only after the
domain is typed here, and the driver then runs its OWN confirmation prompt on a
real TTY (the GUI opens it in a terminal emulator). There is deliberately no bypass
flag, and this wizard does not add one (no -y/--yes) — unattended go-live is a v1
non-goal.

PER DOMAIN (#587): the Inputs step offers every domain the device has BAKED
(``core.golive_domains.baked_domains`` — the cluster domain first, then
/etc/hugmesh/domains) in a picker that fills the single Public domain field, which
stays the default; the Generate step shows the plan for EVERY domain and the node's
onions (``core.golive_domains.plan_rows``) — which one this run exposes, and that the
others need a run of their own, because the driver takes one --domain per plan.

Secrets: tokens are taken in masked fields, staged into a 0600 temp file handed to
the driver as --token-file, deleted right after the run, and never persisted or
placed in argv — GoLiveOptions has no field for a secret value at all.

TARGET (core.golive_target): every verb runs against this host or a running EMULATED
device. The Preflight step's picker lists both — a device that cannot be one greyed,
its sentence inline under the picker — and the Mesh emulation page's "Go live from
this mesh…" opens the wizard on its front door (``target=``). Against a device this
host runs nothing but ssh: status/list come from the device's own baked driver, the
Inputs step autofills from its probe, Generate streams the plan run INSIDE it and
lists the artefacts copied back, Exposure/Provider say what each mechanism can really
do from an emulated node, Verify/Flip carry the EPHEMERAL banner (the next boot starts
from the golden image or a save, never from this run's disk), every status pane leads
with the posture READ from the device (both witnesses — never inferred from a
restart), and the flip opens ``ssh -t … commit`` in a terminal — the device's own TTY
confirm, never -y. This host's commit is refused off-node (B1).
"""
from __future__ import annotations

import os
import re
import sys
import traceback

from ..qt import QtCore, QtGui, QtWidgets, Signal
from .. import console
from ..branding_icon import brand_icon
from ..choice_cards import ChoiceCard, ChoiceCardGroup
from .. import choice_nav
from ._scroll import scrollable
from ..wizard import _file_picker, _row
from ._nvd_key_widget import NvdKeyWidget
from ._widgets import label_finish_as_exit
from ...core.golive_domains import (NO_EXPORT_DOMAINS_NOTE, NO_EXTRA_DOMAINS_NOTE,
                                    baked_domains, export_candidates,
                                    export_step_applies, exposure_lines, plan_rows)
from ...core.golive_driver import (GoLiveDriver, GoLiveOptions, _MECH_MODEL,
                                   _NO_DOMAIN_MECHANISMS)
from ...core import golive_target, golive_verify, qemu_devices
from ...core import nvd_key, org_export
from ...core.progress_parse import ProgressParser, track_phases
from ...tui import brand_step
# the target's words are the TUI's, so both faces name a device identically
from ...tui.golive import THIS_HOST, target_title  # noqa: F401 — THIS_HOST re-exported

# exactly one page per slug, same order — mirrors WIZARD_PAGE_SLUGS' role for the
# build wizard (tests pin each slug to its page class). The GitHub org export is NOT a
# go-live step any more (operator, 2026-12-20: "The github config is different and should
# be part of a different local mesh setup page"): it has its own window,
# OrgExportWizard, opened from the Local mesh page's "Export to GitHub org…".
GOLIVE_PAGE_SLUGS = ("preflight", "exposure", "provider", "inputs",
                     "generate", "verify", "flip")

# labels/blurbs for the exposure-model radios; the model LIST itself comes from
# the driver's provider registry (mechanism -> model), so a registry-only provider
# addition still shows up here.
MODEL_LABELS = {
    "tunnel": ("Outbound tunnel (no open inbound ports)",
               "cloudflared dials OUT to the edge and serves your hostnames — nothing "
               "listens on the WAN. The flagship path; works behind CGNAT."),
    "public-dns": ("Public DNS records (bring your own domain)",
                   "Point A/AAAA/CNAME records at a reachable public IP at any "
                   "registrar — copy-paste record set, no registrar API."),
    "ddns": ("Dynamic DNS (home / dynamic IP)",
             "A thin single-token updater keeps a hostname pointed at your current "
             "IP — the realistic path for home connections."),
    "funnel": ("Tailscale Funnel (no DNS records at all)",
               "Public HTTPS via the tailnet edge on the node's ts.net name — "
               "tailscale.com-joined nodes only (self-hosted headscale has no Funnel)."),
    "router": ("Router port-forward (instructions only)",
               "Forward WAN 80/443 to the ingress node yourself — the wizard renders "
               "the exact checklist and never touches the router."),
    "onion": ("Tor v3 onion (hidden service — no public IP/DNS/ports)",
              "The node's own Tor daemon serves a stable .onion, reachable in Tor "
              "Browser. No public IP, no DNS records, no open inbound ports — needs "
              "the node built with --with-tor. The onion is live with the firewall "
              "CLOSED, so it needs no 'go-live' flip at all."),
}

# one-line description of what each mechanism's `plan` emits (the registry does not
# expose per-provider prose via `list`, so the front-end names it by mechanism).
MECH_EMITS = {
    "deeplink": "a Zero-Trust deep-link, a token-drop guide, and the autofilled public "
                "hostnames / CNAME record set.",
    "files": "a copy-paste record set, a BIND zone + CSV (A/AAAA/CNAME), and registrar "
             "DNS deep-links.",
    "ddns": "a real single-token DDNS updater + a cron drop-in (no dashboard).",
    "funnel": "the tailnet-native funnel enable commands (no public DNS records at all).",
    "instructions": "printed port-forward instructions + router deep-links (no mutation).",
    "onion": "the node's minted .onion address + a Tor Browser reachability card "
             "(no public DNS/IP/ports; needs --with-tor baked on the node).",
}


class _DriverWorker(QtCore.QThread):
    """Runs one GoLiveDriver subcommand the same way _BuildWorker runs a build."""
    line = Signal(str)
    done = Signal(int)

    def __init__(self, driver, subcommand, opts):
        super().__init__()
        self.driver, self.subcommand, self.opts = driver, subcommand, opts

    def run(self):
        code = self.driver.run(self.subcommand, self.opts,
                               on_line=lambda s: self.line.emit(s))
        self.done.emit(code)


def _open_url(url):
    QtGui.QDesktopServices.openUrl(QtCore.QUrl(url))


# ── pages ────────────────────────────────────────────────────────────────────
#: The inline colours (the Inputs step's red; a muted grey for the notes).
_RED = "color: #c62828;"
_MUTED = "color: gray;"


def target_note(t: golive_target.GoLiveTarget) -> str:
    """The one sentence under the picker for the PICKED target: where the verbs run."""
    if t.is_local:
        b1 = golive_target.local_node_refusal()
        return ("Runs the checkout's driver on THIS host. "
                + (f"Plan and status work as a preview; commit is refused: {b1}" if b1
                   else "This host is a HugMesh node."))
    return (f"Runs the device's OWN /usr/sbin/{golive_target.GUEST_DRIVER} over ssh "
            f"(127.0.0.1:{t.ssh_port}) — this host runs nothing but ssh. "
            "Commit opens an ssh terminal where the device asks you to confirm.")


class GoLivePreflightPage(QtWidgets.QWizardPage):
    def __init__(self, wiz):
        super().__init__()
        self.wiz = wiz
        self.setTitle("Preflight — current release posture")
        self.setSubTitle("Where this device stands before anything changes (read-only).")
        lay = QtWidgets.QVBoxLayout(self)
        info = QtWidgets.QLabel(
            "The internal→public mechanism already exists on the device: "
            "hugmesh-firewall-reconcile watches /etc/hugmesh/release-state and "
            "the /etc/hugmesh/go-live marker (60s convergence, fail-closed). This "
            "wizard only provisions the public edge, verifies it, and then writes that "
            "marker (driver `commit`) — rollback is deleting it.")
        info.setWordWrap(True)
        lay.addWidget(info)
        # ── the TARGET: which node every verb below runs against ──────────────────
        # This host, or a running emulated device (the Mesh emulation page's keep-alive
        # records). A device that cannot be one is listed GREYED, and why is said
        # INLINE under the picker — a tooltip alone is unreachable on a disabled row,
        # and a modal in page logic hangs a headless run.
        self.target_pick = QtWidgets.QComboBox()
        self.target_pick.setSizeAdjustPolicy(
            QtWidgets.QComboBox.SizeAdjustPolicy.AdjustToContents)
        self.target_pick.setToolTip(
            "Where go-live runs: this host, or a running emulated device (its own "
            "baked driver, over ssh). Greyed rows say why below.")
        self.target_pick.currentIndexChanged.connect(self._picked)
        lay.addWidget(_row("Target", self.target_pick))
        self.target_info = QtWidgets.QLabel("")
        self.target_info.setWordWrap(True)
        self.target_info.setStyleSheet(_MUTED)
        lay.addWidget(self.target_info)
        self.target_problem = QtWidgets.QLabel("")       # the PICKED row cannot be used
        self.target_problem.setWordWrap(True)
        self.target_problem.setStyleSheet(_RED)
        self.target_problem.setVisible(False)
        lay.addWidget(self.target_problem)
        self.target_refusals = QtWidgets.QLabel("")      # every greyed row, one line each
        self.target_refusals.setWordWrap(True)
        self.target_refusals.setStyleSheet(_MUTED)
        self.target_refusals.setVisible(False)
        lay.addWidget(self.target_refusals)
        self.status = console.attach(QtWidgets.QPlainTextEdit())
        self.status.setReadOnly(True)
        lay.addWidget(self.status, 1)
        bl = QtWidgets.QHBoxLayout()
        btn = QtWidgets.QPushButton("Refresh status")
        btn.clicked.connect(self._refresh)
        bl.addWidget(btn)
        self.rescan_btn = QtWidgets.QPushButton("Re-scan devices")
        self.rescan_btn.setToolTip("Re-read which emulated devices are running.")
        self.rescan_btn.clicked.connect(self._rescan)
        bl.addWidget(self.rescan_btn)
        bl.addStretch(1)
        lay.addLayout(bl)
        self._rows: list[golive_target.GoLiveTarget] = []

    def initializePage(self):
        self._fill_targets()
        self._refresh()

    # ── the picker ──────────────────────────────────────────────────────────────
    def _fill_targets(self) -> None:
        # the picked device is RE-BOUND to its record as it is now (a restart moves it
        # to another port and boot; a stopped device's port can go to another device)
        # BEFORE the rows are drawn and refused — never only the rows around it
        self.wiz.rebind_target()
        rows = self.wiz.target_rows()
        self._rows = rows
        cur = self.wiz.target
        self.target_pick.blockSignals(True)
        self.target_pick.clear()
        model = self.target_pick.model()
        refused: list[str] = []
        at = 0
        for i, t in enumerate(rows):
            why = self.wiz.target_refusal(t)
            self.target_pick.addItem(target_title(t), i)
            item = model.item(i) if hasattr(model, "item") else None
            if why:
                self.target_pick.setItemData(i, why, QtCore.Qt.ItemDataRole.ToolTipRole)
                if item is not None:
                    item.setEnabled(False)
                refused.append(f"{target_title(t)} — {why}")
            if t.label == cur.label and t.kind == cur.kind:
                at = i
        self.target_pick.setCurrentIndex(at)
        self.target_pick.blockSignals(False)
        self.target_refusals.setText(
            ("Not offered:\n" + "\n".join("  • " + r for r in refused)) if refused else "")
        self.target_refusals.setVisible(bool(refused))
        self._say_target()
        # the picked device may have just become refused (or usable): Next follows
        self.completeChanged.emit()

    def _rescan(self):
        self.wiz.forget_probes()
        self._fill_targets()
        self._refresh()

    def _picked(self, idx: int) -> None:
        try:                                   # PyQt6 qFatals on a slot raise
            # a person picked: the "no such device" from opening is answered
            self.wiz.preselect_problem = ""
            if 0 <= idx < len(self._rows):
                # the rows were read when the picker was filled: take the device's
                # record as it is NOW
                self.wiz.set_target(self.wiz.fresh(self._rows[idx]))
            self._say_target()
            self._refresh()
            self.completeChanged.emit()
        except Exception as exc:               # noqa: BLE001 — said inline instead
            self.target_problem.setText(f"Could not switch the target: {exc}")
            self.target_problem.setVisible(True)

    def _say_target(self) -> None:
        t = self.wiz.target
        self.target_info.setText(target_note(t))
        # opened on a device label that is not in the work dir: the wizard stays on
        # this host and says so until something is picked (not only before it shows)
        why = self.wiz.target_refusal(t) or self.wiz.preselect_problem
        self.target_problem.setText(why)
        self.target_problem.setVisible(bool(why))

    def _refresh(self):
        text = self.wiz.status_text()
        rep = self.wiz.device_report()
        # the device's own posture FIRST: the pane is short, and that is its answer
        self.status.setPlainText((f"{rep}\n\n" if rep else "") + text)

    def revisit(self) -> None:
        """Back to this step from a later one. QWizard's Back never calls
        initializePage on the step it returns to, so the picked device would keep the
        binding it was picked with: re-bind it (a restart's new port and boot, or a
        stop) and re-ask its status, exactly as a fill does."""
        self._fill_targets()
        self._refresh()

    def isComplete(self):
        # A target that cannot be used stops here, with its sentence above.
        if self.wiz.target_refusal(self.wiz.target):
            return False
        # The picked device changed since it was picked (a restart, a stop) and no
        # fill has re-bound it yet: Next would lead on with the OLD port and boot.
        if self.wiz.stale_binding():
            return False
        # Native Windows: status_text() is the WSL2 sentence, but the providers are read
        # from the registry, so Next leads to the real provider list and a plan preview;
        # the verbs that run the bash driver refuse with that same sentence. Only a host
        # with NO provider at all (no registry) stops here. Other hosts: unchanged.
        d = self.wiz.driver
        return (not d.blocker() or bool(d.providers())) and super().isComplete()


def _reach_label() -> QtWidgets.QLabel:
    lb = QtWidgets.QLabel("")
    lb.setWordWrap(True)
    lb.setStyleSheet("color: #8a5a00;")
    lb.setVisible(False)
    return lb


#: model -> the mechanism that maps to it (the inverse of the driver's taxonomy map)
_MODEL_MECH = {model: mech for mech, model in _MECH_MODEL.items()}


class GoLiveExposurePage(QtWidgets.QWizardPage):
    def __init__(self, wiz):
        super().__init__()
        self.wiz = wiz
        self.setTitle("Pick the exposure model")
        self.setSubTitle("How should the public internet reach this brand?")
        # six cards are taller than six radios were: scroll, never clip
        lay = scrollable(self)
        self.group = ChoiceCardGroup(self)
        self.models = wiz.driver.models()
        #: model -> the per-mechanism reachability line under its card (emulated
        #: targets only: what that mechanism can and cannot do from an emulated node)
        self.reach: dict[str, QtWidgets.QLabel] = {}
        for i, model in enumerate(self.models):
            label, desc = MODEL_LABELS.get(model, (model, ""))
            # icon names mirror the registry's model ids ("golive-<model>"); a
            # registry-only model without a drawn icon renders card-without-icon
            # (choice_icons.paint ignores unknown names — never a crash).
            card = ChoiceCard(label, desc, icon_name=f"golive-{model}")
            card.setProperty("model", model)
            self.group.add_card(card, i)
            lay.addWidget(card)
            self.reach[model] = _reach_label()
            lay.addWidget(self.reach[model])
        if self.models:
            self.group.button(0).setChecked(True)
        # ASK 14 — picking an exposure model IS proceeding. buttonClicked only, so
        # initializePage's reflect-an-earlier-choice setChecked never navigates.
        choice_nav.advance_on_choice(self, self.group)
        lay.addStretch(1)

    def initializePage(self):
        # reflect an earlier choice on back-navigation (the ModePage pattern)
        for i, model in enumerate(self.models):
            if model == self.wiz.model:
                self.group.button(i).setChecked(True)
        t = self.wiz.target
        for model, lb in self.reach.items():
            text = golive_target.mechanism_reachability(_MODEL_MECH.get(model, ""), t)
            lb.setText(f"From {t.label}: {text}" if text else "")
            lb.setVisible(bool(text))

    def validatePage(self):
        btn = self.group.checkedButton()
        if btn is None:
            return False
        model = btn.property("model")
        if model != self.wiz.model:
            # a provider from another model is meaningless — let ProviderPage reselect
            self.wiz.opts.provider = ""
        self.wiz.model = model
        return True


class GoLiveProviderPage(QtWidgets.QWizardPage):
    def __init__(self, wiz):
        super().__init__()
        self.wiz = wiz
        self.setTitle("Pick the provider")
        self.setSubTitle("The driver's registry is the source of truth — deep-links and the "
                         "record set / checklist are written into the artifacts at Generate.")
        lay = QtWidgets.QVBoxLayout(self)
        self.list = QtWidgets.QListWidget()
        self.list.setMaximumHeight(110)
        lay.addWidget(self.list)
        self.summary = QtWidgets.QLabel("")
        self.summary.setWordWrap(True)
        lay.addWidget(self.summary)
        self.reach = _reach_label()          # emulated targets: what this one can do
        lay.addWidget(self.reach)
        # a provider the target CANNOT run (Tailscale Funnel on an emulated mesh, whose
        # control plane is its own headscale): said inline and Next stays shut. The row
        # stays pickable so the sentence can be read; a modal here hangs a headless run.
        self.refused = QtWidgets.QLabel("")
        self.refused.setWordWrap(True)
        self.refused.setStyleSheet(_RED)
        self.refused.setVisible(False)
        lay.addWidget(self.refused)
        lay.addStretch(1)
        self.list.currentRowChanged.connect(self._changed)

    def refusal(self, p=None) -> str:
        """golive_target.headscale_refusal for the highlighted provider ("" if none)."""
        p = p or self._current()
        if p is None:
            return ""
        return golive_target.headscale_refusal(self.wiz.target, p.id, p.mechanism)

    def isComplete(self):
        return not self.refusal() and super().isComplete()

    def initializePage(self):
        self.list.blockSignals(True)
        self.list.clear()
        for p in self.wiz.driver.providers():
            if self.wiz.model and p.model != self.wiz.model:
                continue
            it = QtWidgets.QListWidgetItem(f"{p.id} — {p.title}")
            it.setData(QtCore.Qt.ItemDataRole.UserRole, p.id)
            self.list.addItem(it)
            if p.id == self.wiz.opts.provider:
                self.list.setCurrentItem(it)
        self.list.blockSignals(False)
        if self.list.currentRow() < 0 and self.list.count():
            self.list.setCurrentRow(0)
        else:
            self._changed(self.list.currentRow())

    def _current(self):
        it = self.list.currentItem()
        if it is None:
            return None
        return self.wiz.driver.provider(it.data(QtCore.Qt.ItemDataRole.UserRole))

    def _changed(self, _row_idx):
        p = self._current()
        if p is None:
            self.summary.setText("")
            self.reach.setVisible(False)
            self.refused.setVisible(False)
            self.completeChanged.emit()
            return
        t = self.wiz.target
        reach = golive_target.mechanism_reachability(p.mechanism, t, p.id)
        self.reach.setText(f"From {t.label}: {reach}" if reach else "")
        self.reach.setVisible(bool(reach))
        why = self.refusal(p)
        self.refused.setText(why)
        self.refused.setVisible(bool(why))
        self.completeChanged.emit()
        req = ", ".join(p.inputs) or "none"
        opt = ", ".join(p.optional) or "none"
        emits = MECH_EMITS.get(p.mechanism, "")
        self.summary.setText(
            f"{p.title}\n\nMechanism: {p.mechanism}  ·  Required inputs: {req}  ·  "
            f"Optional: {opt}\n\nPlan emits: {emits}")

    def validatePage(self):
        p = self._current()
        if p is None or self.refusal(p):
            return False
        self.wiz.opts.provider = p.id
        return True


class GoLiveInputsPage(QtWidgets.QWizardPage):
    def __init__(self, wiz):
        super().__init__()
        self.wiz = wiz
        self.setTitle("Inputs")
        self.setSubTitle("Everything autofillable is autofilled — the domain comes from "
                         "the device's baked cluster domain when present.")
        lay = QtWidgets.QVBoxLayout(self)
        # PER DOMAIN (#587): every domain the device has baked, cluster domain first.
        # Picking one FILLS the field below (which stays the default and stays
        # editable) — the driver takes one --domain per run.
        self.domain_pick = QtWidgets.QComboBox()
        self.domain_pick.setToolTip(
            "The domains baked on this device: /etc/hugmesh/cluster-domain first, then "
            "/etc/hugmesh/domains. Each Go-Live run exposes ONE of them.")
        self.domain_pick.currentIndexChanged.connect(self._picked)
        # ``activated`` too: after typing another domain below, picking the entry the
        # combo ALREADY shows changes no index, so currentIndexChanged alone did
        # nothing and the field kept the typed text (the post-merge review of #645).
        self.domain_pick.activated.connect(self._picked)
        lay.addWidget(_row("Baked domains", self.domain_pick))
        self.domain_list_note = QtWidgets.QLabel("")
        self.domain_list_note.setWordWrap(True)
        self.domain_list_note.setStyleSheet("color: gray;")
        lay.addWidget(self.domain_list_note)
        self.domain = QtWidgets.QLineEdit()
        self.domain.setPlaceholderText("example.org (autofilled from /etc/hugmesh/cluster-domain when baked)")
        lay.addWidget(_row("Public domain", self.domain))
        self.domain_hint = QtWidgets.QLabel("")
        self.domain_hint.setStyleSheet("color: gray;")
        lay.addWidget(self.domain_hint)
        # The blocking-problem line. INLINE, never a QMessageBox: validatePage is called
        # by QWizard on Next, and a modal there spins a nested event loop that a headless
        # test can neither see nor dismiss — the run hangs until it is killed (the house
        # rule; build.py:359 states the same for its own validatePage). An inline red
        # label says the same sentence, next to the field it is about, and is readable by
        # a test as ordinary widget state.
        self.problem = QtWidgets.QLabel("")
        self.problem.setWordWrap(True)
        self.problem.setStyleSheet("color: #c62828;")
        self.problem.setVisible(False)
        lay.addWidget(self.problem)
        self.ingress_ip = QtWidgets.QLineEdit()
        self.ingress_ip.setPlaceholderText("public A record value (e.g. 203.0.113.7)")
        self.ingress_row = _row("Ingress IP", self.ingress_ip)
        lay.addWidget(self.ingress_row)
        self.ingress_ipv6 = QtWidgets.QLineEdit()
        self.ingress_ipv6.setPlaceholderText("optional public AAAA record value (e.g. 2001:db8::7)")
        self.ipv6_row = _row("Ingress IPv6", self.ingress_ipv6)
        lay.addWidget(self.ipv6_row)
        self.tunnel_cname = QtWidgets.QLineEdit()
        self.tunnel_cname.setPlaceholderText("CNAME target, e.g. <tunnel-id>.cfargotunnel.com")
        self.tunnel_row = _row("Tunnel CNAME", self.tunnel_cname)
        lay.addWidget(self.tunnel_row)
        self.ddns_service = QtWidgets.QComboBox()
        self.ddns_service.addItems(["duckdns", "cloudflare"])
        self.ddns_service_row = _row("DDNS service", self.ddns_service)
        lay.addWidget(self.ddns_service_row)
        self.ddns_subdomain = QtWidgets.QLineEdit()
        self.ddns_subdomain.setPlaceholderText("hostname label, e.g. 'home' → home.duckdns.org / home.<domain>")
        self.ddns_sub_row = _row("DDNS subdomain", self.ddns_subdomain)
        lay.addWidget(self.ddns_sub_row)
        # secrets: masked value OR a token file; the file wins (driver semantics).
        # The masked value is staged to a 0600 temp file at generate time, deleted
        # after the run, and never persisted — it deliberately has no place in opts.
        self.token_box = QtWidgets.QGroupBox("Provider token (never saved, never in argv)")
        tl = QtWidgets.QVBoxLayout(self.token_box)
        self.token_secret = QtWidgets.QLineEdit()
        self.token_secret.setEchoMode(QtWidgets.QLineEdit.EchoMode.Password)
        self.token_secret.setPlaceholderText("paste the token (staged via a 0600 temp file, deleted after the run)")
        tl.addWidget(_row("Token", self.token_secret))
        self.token_file = QtWidgets.QLineEdit()
        tfb = _file_picker(self, self.token_file, "Token file")
        w = QtWidgets.QWidget(); h = QtWidgets.QHBoxLayout(w); h.setContentsMargins(0, 0, 0, 0)
        h.addWidget(self.token_file, 1); h.addWidget(tfb)
        tl.addWidget(_row("…or token file", w))
        lay.addWidget(self.token_box)
        self.out_dir = QtWidgets.QLineEdit()
        odb = _file_picker(self, self.out_dir, "Artifact dir", directory=True)
        w = QtWidgets.QWidget(); h = QtWidgets.QHBoxLayout(w); h.setContentsMargins(0, 0, 0, 0)
        h.addWidget(self.out_dir, 1); h.addWidget(odb)
        self.out_row = _row("Artifact dir", w)
        lay.addWidget(self.out_row)
        self.keys_dir = QtWidgets.QLineEdit()
        kdb = _file_picker(self, self.keys_dir, "Keys layout dir", directory=True)
        w = QtWidgets.QWidget(); h = QtWidgets.QHBoxLayout(w); h.setContentsMargins(0, 0, 0, 0)
        h.addWidget(self.keys_dir, 1); h.addWidget(kdb)
        self.keys_row = _row("Keys layout dir", w)
        lay.addWidget(self.keys_row)
        self.remote_note = QtWidgets.QLabel("")
        self.remote_note.setWordWrap(True)
        self.remote_note.setStyleSheet(_MUTED)
        self.remote_note.setVisible(False)
        lay.addWidget(self.remote_note)
        lay.addStretch(1)

    def _picked(self, idx: int) -> None:
        """A baked domain picked -> it becomes the Public domain (typed text wins
        until the operator picks again). Guarded: PyQt6 qFatals on a slot raise."""
        try:
            name = self.domain_pick.itemData(idx) if idx >= 0 else ""
            if name:
                self.domain.setText(name)
                self.domain_hint.setText("picked from the domains baked on this device")
        except Exception:                      # noqa: BLE001
            pass

    def _fill_domain_pick(self) -> None:
        baked = self.wiz.baked_domain_list()
        self.domain_pick.blockSignals(True)
        self.domain_pick.clear()
        for i, name in enumerate(baked):
            self.domain_pick.addItem(name + (" (cluster domain)" if i == 0 else ""), name)
        cur = self.domain.text().strip().lower() or self.wiz.opts.domain
        at = self.domain_pick.findData(cur)
        self.domain_pick.setCurrentIndex(at if at >= 0 else (0 if baked else -1))
        self.domain_pick.blockSignals(False)
        self.domain_pick.setEnabled(len(baked) > 1)
        self.domain_list_note.setText("" if len(baked) > 1 else NO_EXTRA_DOMAINS_NOTE)

    def initializePage(self):
        o = self.wiz.opts
        p = self.wiz.driver.provider(o.provider)
        # a stale block from a previous Next must not greet the operator on re-entry
        self.problem.setVisible(False)
        self.problem.setText("")
        t = self.wiz.target
        if not self.domain.text().strip():
            baked = o.domain or self.wiz.cluster_domain()
            self.domain.setText(baked)
            self.domain_hint.setText(
                ("autofilled from the device's baked cluster domain" if t.is_local else
                 f"autofilled from {t.label}'s /etc/hugmesh/cluster-domain (read over ssh)")
                if baked and not o.domain else "")
        self._fill_domain_pick()
        offers = p.offers if p else (lambda _name: True)
        self.ingress_row.setVisible(offers("ingress-ip"))
        self.ipv6_row.setVisible(offers("ingress-ipv6"))
        self.tunnel_row.setVisible(offers("tunnel-cname"))
        self.ddns_service_row.setVisible(offers("subdomain"))
        self.ddns_sub_row.setVisible(offers("subdomain"))
        self.token_box.setVisible(offers("token"))
        self.ingress_ip.setText(o.ingress_ip)
        self.ingress_ipv6.setText(o.ingress_ipv6)
        self.tunnel_cname.setText(o.tunnel_cname)
        self.ddns_service.setCurrentText(o.ddns_service or "duckdns")
        self.ddns_subdomain.setText(o.ddns_subdomain)
        self.token_file.setText(o.token_file)
        self.out_dir.setText(o.out_dir)
        self.keys_dir.setText(o.keys_dir)
        # an emulated target writes its artifacts inside the device (a fresh dir per
        # run, copied back here) and keeps the token in ITS keys layout: the two
        # host-side folders mean nothing there
        self.out_row.setVisible(t.is_local)
        self.keys_row.setVisible(t.is_local)
        self.remote_note.setVisible(t.is_remote)
        if t.is_remote:
            self.remote_note.setText(
                f"{t.label} writes the plan under {golive_target.GUEST_OUT_ROOT}/ inside "
                "the device; Generate copies it back to "
                f"{golive_target.artifacts_dir(self.wiz.work_dir, t.label)}. A token is "
                "sent over ssh stdin into a root-only file there, deleted after the run.")

    def validatePage(self):
        o = self.wiz.opts
        o.domain = self.domain.text().strip()
        p = self.wiz.driver.provider(o.provider)
        # Onion has no public DNS name (the .onion IS the endpoint) — don't demand a
        # domain for it; every other mechanism still needs one downstream.
        domain_required = not (p and p.mechanism in _NO_DOMAIN_MECHANISMS)
        if domain_required and not o.domain:
            self.problem.setText(
                "Domain required — every downstream step needs the public domain, and "
                "no baked cluster domain was found to autofill it. Enter it above.")
            self.problem.setVisible(True)
            self.domain.setFocus()
            return False
        ip = self.ingress_ip.text().strip() if self.ingress_row.isVisibleTo(self) else ""
        private = golive_target.refuse_private_ingress(ip) if self.wiz.target.is_remote else ""
        if private:
            # the emulator's own addresses (slirp, mesh L2): no registrar record can
            # carry one — said inline, next to the field, before any plan is run
            self.problem.setText(private)
            self.problem.setVisible(True)
            self.ingress_ip.setFocus()
            return False
        self.problem.setVisible(False)          # the block is cleared
        self.problem.setText("")
        o.ingress_ip = self.ingress_ip.text().strip()
        o.ingress_ipv6 = self.ingress_ipv6.text().strip()
        o.tunnel_cname = self.tunnel_cname.text().strip()
        o.ddns_service = self.ddns_service.currentText()
        o.ddns_subdomain = self.ddns_subdomain.text().strip()
        o.token_file = self.token_file.text().strip()
        o.out_dir = self.out_dir.text().strip()
        o.keys_dir = self.keys_dir.text().strip()
        # masked secret lives on the wizard (never on opts/argv), staged at run time
        self.wiz.token_secret = self.token_secret.text()
        return True


#: The exposure pane fits its wrapped rows up to this height, then scrolls (and still
#: takes its share of any extra window height). A fixed 180 px box (the first post-merge
#: fix) cut the sixth row of a six-row plan at Fusion 9 pt behind a scrollbar.
EXPOSURE_PANE_MAX_PX = 320
#: ...and never shrinks below this many lines, so a one-row plan is still a pane.
EXPOSURE_PANE_MIN_LINES = 3


class _FittingPane(QtWidgets.QPlainTextEdit):
    """A read-only prose pane whose MINIMUM height follows its wrapped content: every
    row is read whole at the wizard's default size, up to :data:`EXPOSURE_PANE_MAX_PX`.

    The wrap depends on the width, so the fit is redone on every resize. It is
    measured on a clone of the document laid out at the width the pane has WITHOUT a
    vertical scrollbar — never on the live layout, whose wrap moves with that
    scrollbar (it appears, the viewport narrows, more lines wrap, more height is
    needed, it disappears: a fit read off the live layout oscillates on that edge,
    and read during a resize it is simply stale). The measure depends on the width
    alone, so setting the minimum height from it cannot feed back into it."""

    def setPlainText(self, text):
        super().setPlainText(text)
        self.fit_to_content()

    def resizeEvent(self, ev):
        super().resizeEvent(ev)
        self.fit_to_content()

    def content_height(self) -> int:
        """Pixels the wrapped text needs at the current width (no scrollbar), frame
        included; never less than :data:`EXPOSURE_PANE_MIN_LINES` lines."""
        src = self.document()
        probe = src.clone()
        try:
            probe.setDefaultFont(self.font())
            probe.setDocumentMargin(src.documentMargin())
            probe.setTextWidth(max(1, self.width() - 2 * self.frameWidth()))
            text_px = probe.size().height()
        finally:
            probe.deleteLater()
        floor = (EXPOSURE_PANE_MIN_LINES * self.fontMetrics().lineSpacing()
                 + 2 * src.documentMargin())
        return int(max(text_px, floor) + 2 * self.frameWidth() + 2)

    def fit_to_content(self):
        self.setMinimumHeight(min(self.content_height(), EXPOSURE_PANE_MAX_PX))


class GoLiveGeneratePage(QtWidgets.QWizardPage):
    def __init__(self, wiz):
        super().__init__()
        self.wiz = wiz
        self.setTitle("Generate & download")
        self.setSubTitle("Runs the driver's `plan` (dry-run — posture is NOT touched): renders "
                         "the autofilled record set / zone / checklist / DDNS updater into the "
                         "artifact dir, and stores the token in the keys layout.")
        lay = QtWidgets.QVBoxLayout(self)
        self.cmd = console.attach(QtWidgets.QPlainTextEdit())
        self.cmd.setReadOnly(True)
        self.cmd.setMaximumHeight(90)
        lay.addWidget(QtWidgets.QLabel("Command:"))
        lay.addWidget(self.cmd)
        # PER DOMAIN (#587): what EVERY domain on the device gets — this run's, the
        # ones that need a run of their own, and the node's onions.
        lay.addWidget(QtWidgets.QLabel("Per-domain exposure (this device):"))
        self.exposure = console.attach(_FittingPane())
        self.exposure.setReadOnly(True)
        # PROSE rows (each one's "how" is a sentence; the unreadable-export row carries
        # its remedy), not column-aligned build output: wrap at the widget's width so
        # the end of a row is read without scrolling sideways (the post-merge review
        # of #645 saw every onion row cut at the right edge). The box's height follows
        # its rows (a fixed 180 px cut the sixth row of a six-row plan behind a
        # scrollbar at 9 pt), and it grows with the window (the same stretch as the
        # run log) instead of stopping at a fixed maximum.
        self.exposure.setLineWrapMode(QtWidgets.QPlainTextEdit.LineWrapMode.WidgetWidth)
        lay.addWidget(self.exposure, 1)
        self.preview_btn = QtWidgets.QPushButton("Refresh preview")
        self.generate_btn = QtWidgets.QPushButton("Generate artifacts now")
        self.open_btn = QtWidgets.QPushButton("Open artifacts folder")
        self.preview_btn.clicked.connect(self._preview)
        self.generate_btn.clicked.connect(self._generate)
        self.open_btn.clicked.connect(self._open_folder)
        bl = QtWidgets.QHBoxLayout()
        bl.addWidget(self.preview_btn); bl.addWidget(self.generate_btn)
        bl.addWidget(self.open_btn); bl.addStretch(1)
        lay.addLayout(bl)
        # ── determinate progress (the honest banner-phase parser, ProgressPage's
        # exact bar+label convention) — `plan` emits the two `==> ` banners
        # hugmesh-go-live's cmd_plan() carries (see progress-tables.json's
        # "golive-plan" track); hidden until a run actually starts, and indeterminate
        # (busy) until the first known banner lands, exactly like the build page.
        prow = QtWidgets.QHBoxLayout()
        self.progress_bar = QtWidgets.QProgressBar()
        self.progress_bar.setRange(0, 100)
        self.progress_bar.setValue(0)
        self.progress_bar.setVisible(False)
        prow.addWidget(self.progress_bar, 1)
        self.progress_label = QtWidgets.QLabel("")
        self.progress_label.setVisible(False)
        prow.addWidget(self.progress_label)
        lay.addLayout(prow)
        self.log = console.attach(QtWidgets.QPlainTextEdit())
        self.log.setReadOnly(True)
        lay.addWidget(self.log, 1)
        self.worker = None
        self._staged = []
        self._parser: ProgressParser | None = None

    def initializePage(self):
        self._preview()

    def _preview(self):
        d, o = self.wiz.driver, self.wiz.opts
        if self.wiz.target.is_remote:
            self.cmd.setPlainText(self.wiz.remote_plan_preview())
        else:
            keys = "" if o.keys_dir else d.default_keys_dir
            self.cmd.setPlainText(d.command_string("plan", o)
                                  + ("" if o.token_file or not self.wiz.token_secret
                                     else "  # --token-file <staged 0600 temp file>"
                                          + (f" --keys-dir {keys}" if keys else "")
                                          + " added at run time"))
        self.exposure.setPlainText("\n".join(exposure_lines(plan_rows(d, o))))
        problems = d.preflight(o, has_secret=bool(self.wiz.token_secret))
        self.log.setPlainText("Preflight:\n  - " + "\n  - ".join(problems)
                              if problems else "Preflight OK.")

    def _generate(self):
        self._preview()
        if self.worker and self.worker.isRunning():
            return
        why = self.wiz.stale_binding()
        if why:                       # the plan would run on whatever holds that port now
            console.write(self.log, f"\n!! {why}")
            return
        d, o = self.wiz.driver, self.wiz.opts
        # the driver only WARNS when it cannot store the token, and the run then
        # "succeeds" without it: refused here, before anything runs
        why = d.keys_dir_problem(o, has_secret=bool(self.wiz.token_secret))
        if why:
            console.write(self.log, f"\n!! Not generated: {why}")
            return
        import copy
        run_opts = copy.deepcopy(o)
        # stage the masked secret → a 0600 temp file (deleted in _finished); an
        # explicit token FILE from the inputs page wins, mirroring the driver's
        # own precedence (GL_TOKEN_FILE is read from a file, never argv)
        if not run_opts.token_file and self.wiz.token_secret:
            run_opts.token_file = d.stage_token(self.wiz.token_secret)
            self._staged.append(run_opts.token_file)
        self.generate_btn.setEnabled(False)
        console.write(self.log, "\n=== generating go-live artifacts (plan) ===")
        self._parser = ProgressParser(phases=track_phases("golive-plan"))
        self._reset_progress()
        self.worker = _DriverWorker(d, "plan", run_opts)
        self.worker.line.connect(self._on_line)
        self.worker.done.connect(self._finished)
        self.worker.start()

    # ── determinate progress (mirrors ProgressPage._apply_state, one row's worth) ──
    def _reset_progress(self) -> None:
        self.progress_bar.setVisible(True)
        self.progress_label.setVisible(True)
        self.progress_bar.setRange(0, 0)      # indeterminate/busy until the first banner
        self.progress_bar.setValue(0)
        self.progress_label.setText("starting…")

    def _apply_progress_state(self, state) -> None:
        if state.percent is None:
            self.progress_bar.setRange(0, 0)  # honest: no known phase yet
        else:
            self.progress_bar.setRange(0, 100)
            self.progress_bar.setValue(state.percent)
        if state.phase_label:
            self.progress_label.setText(state.phase_label)

    def _on_line(self, line: str) -> None:
        console.write(self.log, line)
        if self._parser is not None:
            self._apply_progress_state(self._parser.feed(line))

    def _finished(self, code):
        for p in self._staged:
            try:
                os.unlink(p)
            except OSError:
                pass
        self._staged = []
        console.write(self.log, f"=== plan exited {code} ===")
        if self._parser is not None:
            self._apply_progress_state(self._parser.finalize(code))
            self.progress_label.setText("done" if code == 0 else "FAILED")
        if code == 0:
            out = self.artifacts_folder()
            if self.wiz.target.is_remote:
                # the plan ran INSIDE the device; what came back is listed here, by
                # name, so it is seen without opening a file manager
                names = sorted(os.listdir(out)) if os.path.isdir(out) else []
                console.write(self.log, f"artifacts copied back from "
                              f"{self.wiz.target.label} to {out}:")
                for n in names:
                    console.write(self.log, f"  {n}")
                if not names:
                    console.write(self.log, "  (none came back — see the lines above)")
            console.write(self.log, f"artifacts in {out} — 'Open artifacts folder' shows them")
        self.generate_btn.setEnabled(True)

    def artifacts_folder(self) -> str:
        t = self.wiz.target
        if t.is_remote:
            return golive_target.artifacts_dir(self.wiz.work_dir, t.label)
        return self.wiz.opts.out_dir or self.wiz.driver.default_out_dir

    def _open_folder(self):
        folder = self.artifacts_folder()
        if not os.path.isdir(folder):
            # opening a folder that does not exist does nothing at all on most
            # desktops, so the press looked broken: say why instead
            console.write(self.log, f"\nNo artifacts yet: {folder} is made by the "
                          "first 'Generate artifacts now'.")
            return
        if not QtGui.QDesktopServices.openUrl(QtCore.QUrl.fromLocalFile(folder)):
            console.write(self.log, f"\nThis desktop could not open {folder}; open it "
                          "in a file manager.")


class _ExportWorker(QtCore.QThread):
    """Runs org_export.plan / apply off the GUI thread (git archive of thirty
    repositories and pushes take minutes). ``done`` carries ("ok", value) or
    ("error", message); ``progress`` one line per repository as apply finishes it.

    The error message is the exception's own sentence, never "RuntimeError: …": the
    operator reads "Plan failed: <message>" on the page, and a Python class name in
    it says nothing they can act on. The class and the traceback go to stderr (the
    Studio log) for whoever debugs it. An exception with no message falls back to
    its class name, so the line never reads a bare "Plan failed: "."""
    progress = Signal(object)
    done = Signal(object)

    def __init__(self, fn):
        super().__init__()
        self._fn = fn

    def run(self):
        try:
            self.done.emit(("ok", self._fn(lambda r: self.progress.emit(r))))
        except Exception as exc:                 # noqa: BLE001 — reported inline
            print(f"golive: org export failed: {type(exc).__name__}: {exc}",
                  file=sys.stderr)
            traceback.print_exc(file=sys.stderr)
            self.done.emit(("error", str(exc).strip() or type(exc).__name__))


# the plan table's columns (tests pin the header words)
EXPORT_COLUMNS = ("Source", "Target", "Action", "Kind", "Files", "Rewritten",
                  "Excluded", "Result")
_UPDATE_LABELS = (
    (org_export.UPDATE_REFUSE, "Refuse an existing non-empty repository"),
    (org_export.UPDATE_BRANCH, "Push an existing repository to export/<stamp> instead"),
)


def _shell_name(osname: str | None = None) -> str:
    """What the hand-over row is labelled. On native Windows org_export.cli_command
    writes a PowerShell line (the ``&`` call operator, '' quoting), which cmd.exe would
    not run, so the label names the shell; everywhere else it stays "Terminal"."""
    return "PowerShell" if (osname or os.name) == "nt" else "Terminal"


class GoLiveOrgExportPage(QtWidgets.QWizardPage):
    """The optional step: export a domain's repositories to its GitHub org.

    Shown only when some domain names an org (``applies``; the wizard's nextId skips
    it otherwise, so every existing flow is unchanged). Plan is the default and
    touches no repository; Apply is armed only by TYPING the org name (inline, never
    a modal) and runs on a worker. The plan text is ``org_export.plan_lines`` — the
    same lines the TUI step and the CLI print."""

    def __init__(self, wiz):
        super().__init__()
        self.wiz = wiz
        self.setTitle("Export to GitHub org")
        self.setSubTitle("Copy this domain's repositories into its GitHub organisation as "
                         "fresh single-commit snapshots, renamed for the org, plus a "
                         "<domain>.github.io site that builds them all. Plan first; "
                         "Apply only after typing the org name.")
        # a scroll area, never clipping: the table and the plan text grow with the
        # repository count, and the window's smallest size must still show every
        # control (the buttons and the confirmation sit ABOVE the table for that).
        lay = scrollable(self)
        self.intro = QtWidgets.QLabel(
            "Every git and gh call runs as YOU (your `gh auth login` and git credential "
            "helper): no token is stored or passed. Nothing is force-pushed, deleted or "
            "mirrored; an existing non-empty repository is refused unless it already "
            "holds the same tree, or you choose the export/<stamp> branch below.")
        self.intro.setWordWrap(True)
        self.intro.setStyleSheet("color: gray;")
        lay.addWidget(self.intro)
        self.source = QtWidgets.QComboBox()
        self.source.setToolTip("The domains that name a GitHub org: from the saved "
                               "meshes on this machine, and from config files you add.")
        self.source.currentIndexChanged.connect(self._source_picked)
        lay.addWidget(_row("Domain -> org", self.source))
        self.config_path = QtWidgets.QLineEdit()
        self.config_path.setPlaceholderText(
            "an export config, image config or saved-mesh JSON with a GitHub org")
        pick = _file_picker(self, self.config_path, "Config file")
        self.add_btn = add = QtWidgets.QPushButton("Add")
        add.clicked.connect(self._add_config)
        w = QtWidgets.QWidget(); h = QtWidgets.QHBoxLayout(w); h.setContentsMargins(0, 0, 0, 0)
        h.addWidget(self.config_path, 1); h.addWidget(pick); h.addWidget(add)
        lay.addWidget(_row("Config file", w))
        self.visibility = QtWidgets.QComboBox()
        self.visibility.addItems(list(org_export.VISIBILITY_CHOICES))
        self.visibility.setToolTip("Visibility of the repositories the export CREATES "
                                   "(private by default); existing ones are never changed.")
        self.update_mode = QtWidgets.QComboBox()
        for value, label in _UPDATE_LABELS:
            self.update_mode.addItem(label, value)
        w = QtWidgets.QWidget(); h = QtWidgets.QHBoxLayout(w); h.setContentsMargins(0, 0, 0, 0)
        h.addWidget(self.visibility); h.addWidget(self.update_mode, 1)
        lay.addWidget(_row("Visibility / existing", w))
        self.source_dir = QtWidgets.QLineEdit()
        self.source_dir.setPlaceholderText("folder holding the hugmesh-* checkouts "
                                           "(empty = the mesh's clone root, .stack-src)")
        lay.addWidget(_row("Source folder", self.source_dir))
        self.out_dir = QtWidgets.QLineEdit()
        self.out_dir.setPlaceholderText("where the plan, work trees and result go "
                                        "(default <generator>/out/org-export/<domain>)")
        lay.addWidget(_row("Plan / work folder", self.out_dir))
        # extra rename rules and exclusions (the CLI's --rename-map): the way to drop
        # a file a banned-marker refusal points at without a terminal
        self.rename_map = QtWidgets.QLineEdit()
        self.rename_map.setPlaceholderText(
            "optional: a rename-map JSON (repos, tokens, skip_rewrite, exclude) merged "
            "over the defaults")
        self.rename_map.setToolTip(
            "Extra rename rules merged over the defaults, the CLI's --rename-map. Its "
            "'exclude' globs drop files from the snapshot — what a 'refused: banned "
            "marker' row points at (\"<repo>:<path>\").")
        self.rename_map.editingFinished.connect(self._refresh_cmd)
        pick = _file_picker(self, self.rename_map, "Rename map", "JSON (*.json);;All files (*)")
        w = QtWidgets.QWidget(); h = QtWidgets.QHBoxLayout(w); h.setContentsMargins(0, 0, 0, 0)
        h.addWidget(self.rename_map, 1); h.addWidget(pick)
        lay.addWidget(_row("Rename map", w))
        # the verbs: Plan always; Apply armed by the typed org name AND a clean plan
        self.plan_btn = QtWidgets.QPushButton("Plan (dry run — touches nothing)")
        self.plan_btn.clicked.connect(self._plan)
        self.confirm = QtWidgets.QLineEdit()
        self.confirm.setPlaceholderText("type the org name to arm Apply")
        self.confirm.textChanged.connect(self._armed)
        self.apply_btn = QtWidgets.QPushButton("Apply — create and push")
        self.apply_btn.setEnabled(False)
        self.apply_btn.clicked.connect(self._apply)
        bl = QtWidgets.QHBoxLayout()
        bl.addWidget(self.plan_btn); bl.addWidget(self.confirm, 1); bl.addWidget(self.apply_btn)
        lay.addLayout(bl)
        # INLINE status — never a message box (the headless-test rule, build.py:359)
        self.status = QtWidgets.QLabel("")
        self.status.setWordWrap(True)
        self.status.setStyleSheet("color: #c62828;")
        self.status.setVisible(False)
        lay.addWidget(self.status)
        prow = QtWidgets.QHBoxLayout()
        self.progress_bar = QtWidgets.QProgressBar()
        self.progress_bar.setVisible(False)
        prow.addWidget(self.progress_bar, 1)
        self.progress_label = QtWidgets.QLabel("")
        self.progress_label.setVisible(False)
        prow.addWidget(self.progress_label)
        lay.addLayout(prow)
        self.table = QtWidgets.QTableWidget(0, len(EXPORT_COLUMNS))
        self.table.setHorizontalHeaderLabels(list(EXPORT_COLUMNS))
        self.table.horizontalHeader().setStretchLastSection(True)
        self.table.setEditTriggers(QtWidgets.QAbstractItemView.EditTrigger.NoEditTriggers)
        self.table.setMinimumHeight(140)
        lay.addWidget(self.table)
        lay.addWidget(QtWidgets.QLabel("Plan (the same text the terminal step prints):"))
        self.plan_text = console.attach(QtWidgets.QPlainTextEdit())
        self.plan_text.setReadOnly(True)
        self.plan_text.setMinimumHeight(120)
        lay.addWidget(self.plan_text)
        self.cmd = QtWidgets.QLineEdit()
        self.cmd.setReadOnly(True)
        shell = _shell_name()
        self.cmd.setToolTip("The same export in PowerShell." if shell == "PowerShell"
                            else "The same export from a terminal.")
        lay.addWidget(_row(shell, self.cmd))
        # The exported repositories carry the SCA jobs (OWASP Dependency-Check), so the
        # new org needs NVD_API_KEY too — the same box as the Fleet window's, with the
        # org-secret row preset to the picked domain's org (core/nvd_key.export_line).
        self.nvd_line = QtWidgets.QLabel(nvd_key.export_line())
        self.nvd_line.setWordWrap(True)
        lay.addWidget(self.nvd_line)
        self.nvd_key = NvdKeyWidget(self)
        lay.addWidget(self.nvd_key)
        self.candidates: list = []
        self.plan = None
        self.result = None
        self.worker = None
        self._applying = None
        self._planning = False
        # every picker that changes the plan re-spells the Terminal line at once, so
        # what a person copies before Plan is what Plan would run (the rename-map
        # field used to be the only one wired, and a typed Source folder went stale).
        # The two folders go on textChanged, not editingFinished: nothing validates
        # them here, and a value set without a focus change (a driver, a paste) must
        # reach the line too — the e2e walk caught a stale line that way. The
        # rename-map field stays on editingFinished: it reads the file and would
        # otherwise say "cannot be read" on every half-typed character.
        #
        # They also DROP the plan on screen: Apply runs the plan it was armed by, not
        # whatever the pickers read now, so a plan made as public and then flipped
        # to private must not stay armed (it would create public repositories under
        # a screen that says private). Changing any picker means plan again.
        self.visibility.currentIndexChanged.connect(self._inputs_changed)
        self.update_mode.currentIndexChanged.connect(self._inputs_changed)
        self.source_dir.textChanged.connect(self._inputs_changed)
        self.out_dir.textChanged.connect(self._inputs_changed)
        self.rename_map.textChanged.connect(self._drop_plan)
        self.source.currentIndexChanged.connect(self._inputs_changed)
        self._pickers = (self.source, self.visibility, self.update_mode, self.source_dir,
                         self.out_dir, self.rename_map)
        self._plan_stale = False   # set by a dropped plan while a Plan runs: its result is for old inputs

    # ── the step applies only when some domain names an org ───────────────────────
    def applies(self) -> bool:
        return export_step_applies(self._candidates())

    def _candidates(self) -> list:
        return export_candidates(self.wiz.generator_dir, self.wiz.export_config_files)

    def initializePage(self):
        self._say("")                    # BEFORE the refresh: it may have something to say
        self.plan, self.result = None, None
        self.table.setRowCount(0)
        self.plan_text.setPlainText("")
        self.confirm.clear()
        self.apply_btn.setEnabled(False)
        self.progress_bar.setVisible(False)
        self.progress_label.setVisible(False)
        self._refresh_candidates()

    def _drop_plan(self, *_args) -> None:
        """Forget the plan on screen and disarm Apply (the TUI's ``export_plan = None``).
        A Plan still running when a picker changes is for the OLD inputs: its result
        is discarded when it arrives (``_plan_stale``). While an Apply runs the
        pickers are locked (see ``_apply``), so nothing can drop its plan."""
        had_plan = self.plan is not None
        if self._planning:                 # between Plan's click and its result being delivered
            self._plan_stale = True
        self.plan, self.result = None, None
        # a typed name arms the plan it was typed for, not whichever plan comes next:
        # without this a name typed under a private plan armed a later PUBLIC one
        self.confirm.clear()
        self.apply_btn.setEnabled(False)
        self.table.setRowCount(0)
        self.plan_text.setPlainText("")
        if had_plan:
            self._say("")                  # the blocked / skipped note was about that plan

    def _inputs_changed(self, *_args) -> None:
        self._drop_plan()
        self._refresh_cmd()                # the Terminal line is the PLAN line again

    def _refresh_candidates(self):
        self.candidates = self._candidates()
        self._drop_plan()                  # the combo's signals are blocked below
        self.source.blockSignals(True)
        self.source.clear()
        for i, c in enumerate(self.candidates):
            self.source.addItem(c.label(), i)
        self.source.blockSignals(False)
        if self.candidates:
            self.source.setCurrentIndex(0)
            self._source_picked(0)
        else:
            self._say(NO_EXPORT_DOMAINS_NOTE)

    def _source_picked(self, idx: int) -> None:
        try:
            c = self.candidates[idx] if 0 <= idx < len(self.candidates) else None
            if c is not None:
                self.nvd_line.setText(nvd_key.export_line(c.org))
                self.nvd_key.org_edit.setText(c.org)
                self.source_dir.setText(c.source_dir if c.source_mode == "existing" else "")
                # a generic config file's own choices seed the pickers, so the plan
                # made here is the plan the file describes (the pickers stay editable)
                if c.config is not None:
                    self.visibility.setCurrentText(c.config.visibility)
                    at = self.update_mode.findData(c.config.update)
                    if at >= 0:
                        self.update_mode.setCurrentIndex(at)
                    self.out_dir.setText(c.config.out_dir)
                self._refresh_cmd()
        except Exception:                      # noqa: BLE001 — PyQt6 qFatals on a slot raise
            pass

    def _add_config(self):
        path = self.config_path.text().strip()
        if not path:
            return
        try:
            cands = org_export.candidates_from_file(path, self.wiz.generator_dir)
        except (OSError, ValueError) as exc:
            # the engine's own messages already start with the path: say it once
            self._say(str(exc) if str(exc).startswith(path) else f"{path}: {exc}")
            return
        if not cands:
            self._say(f"{path}: no domain in it names a GitHub org")
            return
        if path not in self.wiz.export_config_files:
            self.wiz.export_config_files.append(path)
        self._refresh_candidates()
        self.source.setCurrentIndex(self.source.count() - 1)
        self._say("")

    def _say(self, text: str) -> None:
        self.status.setText(text)
        self.status.setVisible(bool(text))

    # ── config -> plan -> apply ────────────────────────────────────────────────────
    def current_candidate(self):
        idx = self.source.currentIndex()
        return self.candidates[idx] if 0 <= idx < len(self.candidates) else None

    def export_config(self) -> org_export.ExportConfig | None:
        """The config a Plan here runs: the candidate's (a generic config file's own
        rules included), the pickers over it, and the rename-map file merged over
        its rename map. Raises ValueError/OSError for a rename map that cannot be
        read; the callers say so inline."""
        c = self.current_candidate()
        if c is None:
            return None
        src = self.source_dir.text().strip()
        # an empty Source folder is the clone root (.stack-src), as the field's
        # placeholder says — also for a saved mesh that recorded a folder and had
        # it cleared here; 'existing' with no folder would plan every source missing
        cfg = c.to_config(
            visibility=self.visibility.currentText(),
            update=self.update_mode.currentData() or org_export.UPDATE_REFUSE,
            out_dir=self.out_dir.text().strip(),
            source_mode="existing" if src else "clone",
            source_dir=src, generator_dir=c.generator_dir or self.wiz.generator_dir)
        rm = self.rename_map.text().strip()
        if rm:
            cfg.rename_map = org_export.merge_rename_maps(cfg.rename_map or {},
                                                          org_export.load_rename_map(rm))
        if self.wiz.export_remote_base:
            cfg.remote_base = self.wiz.export_remote_base
        return cfg

    def _cli_command(self, cfg, verb: str) -> str:
        c = self.current_candidate()
        return org_export.cli_command(
            cfg, verb,
            # EVERY candidate's file is handed over as --config: a saved mesh's or an
            # image config's selected services live only there, and a line spelling
            # just --domain/--org planned (and with --apply exported) fewer repositories
            config_path=c.path if c is not None else "",
            rename_map_path=self.rename_map.text().strip())

    def _refresh_cmd(self):
        try:
            cfg = self.export_config()
        except (OSError, ValueError) as exc:
            self._say(f"{self.rename_map.text().strip()}: {exc}")
            self._rename_map_said = True
            self.cmd.setText("")
            return
        if getattr(self, "_rename_map_said", False):
            self._say("")                     # the file reads now: the stale line goes
            self._rename_map_said = False
        self.cmd.setText(self._cli_command(cfg, "PLAN") if cfg else "")

    def _runner(self):
        return self.wiz.export_runner or org_export.SubprocessRunner()

    def _plan(self):
        if self.worker and self.worker.isRunning():
            return
        try:
            cfg = self.export_config()
            problems = cfg.problems() if cfg is not None else []
        except (OSError, ValueError) as exc:               # the rename-map file
            self._say(f"{self.rename_map.text().strip()}: {exc}")
            self._rename_map_said = True       # so a fixed field clears this line too
            return
        except Exception as exc:               # noqa: BLE001 — PyQt6 aborts the whole
            # process on an exception that leaves a slot; say it inline instead
            self._say(f"The export settings could not be read: {exc}")
            return
        if cfg is None:
            self._say(NO_EXPORT_DOMAINS_NOTE)
            return
        if problems:
            self._say("\n".join(problems))
            return
        self._say("")
        self.confirm.clear()               # a name typed for an earlier plan arms nothing
        self.plan, self.result = None, None
        self._plan_stale = False
        self._planning = True
        self.apply_btn.setEnabled(False)
        self.plan_btn.setEnabled(False)
        self.progress_bar.setRange(0, 0)
        self.progress_bar.setVisible(True)
        self.progress_label.setText("planning…")
        self.progress_label.setVisible(True)
        runner = self._runner()
        self.worker = _ExportWorker(lambda _progress: org_export.plan(cfg, runner))
        self.worker.done.connect(self._planned)
        self.worker.start()

    def _planned(self, outcome):
        kind, value = outcome
        self._planning = False
        self.plan_btn.setEnabled(True)
        self.progress_bar.setVisible(False)
        self.progress_label.setVisible(False)
        if self._plan_stale:
            # a picker changed while this ran: it planned inputs the screen no longer
            # shows, and arming Apply from it would export what nobody is looking at
            self._say("An input changed while the plan was running: plan again.")
            return
        if kind != "ok":
            self._say(f"Plan failed: {value}")
            return
        self.plan = value
        # whatever was typed while the plan ran was typed before the plan could be read
        self.confirm.clear()
        self._fill_table(self.plan)
        self.plan_text.setPlainText("\n".join(org_export.plan_lines(self.plan)))
        self.cmd.setText(self._cli_command(self.plan.config, "APPLY"))
        if self.plan.blocked:
            self._say("The plan is blocked (see the table): nothing is applied until every "
                      "repository is clean.")
        self._armed(self.confirm.text())

    def _fill_table(self, p):
        rows = [*p.repos, p.site]
        self.table.setRowCount(len(rows))
        for r, rp in enumerate(rows):
            cells = (rp.source or "(generated)", rp.target_full, rp.action, rp.kind,
                     str(rp.files), str(len(rp.rewrites)), str(len(rp.excluded)), "")
            for c, text in enumerate(cells):
                item = QtWidgets.QTableWidgetItem(text)
                if c == 2 and rp.blocked:
                    item.setForeground(QtGui.QColor("#c62828"))
                    item.setToolTip("\n".join([*rp.banned, *rp.notes]))
                self.table.setItem(r, c, item)
        # Sized from EVERY row's text, not resizeColumnsToContents(): that measures
        # only the rows inside the viewport, so with a 140 px table the last rows
        # (the site repository, the longest name) were elided once scrolled into view.
        fm = self.table.fontMetrics()
        for c in range(len(EXPORT_COLUMNS) - 1):            # the last one stretches
            texts = [EXPORT_COLUMNS[c]] + [self.table.item(r, c).text()
                                           for r in range(self.table.rowCount())]
            self.table.setColumnWidth(c, max(fm.horizontalAdvance(t) for t in texts) + 16)

    def _armed(self, text):
        p = self.plan
        ok = (p is not None and not p.blocked and self.result is None
              and bool(text.strip()) and text.strip().lower() == p.config.org.lower())
        self.apply_btn.setEnabled(ok)

    def _apply(self):
        p = self.plan
        if p is None or p.blocked or (self.worker and self.worker.isRunning()):
            return
        if self.result is not None:         # the plan is spent: plan again to run again
            self._say("This plan was applied. Plan again to run again.")
            return
        if self.confirm.text().strip().lower() != p.config.org.lower():
            self._say("Type the org name to arm Apply (letter case does not matter).")   # inline, never modal
            self.apply_btn.setEnabled(False)
            return
        self._say("")
        self.apply_btn.setEnabled(False)
        self.plan_btn.setEnabled(False)
        self._set_inputs_enabled(False)    # what is applied is the plan above: no picker moves now
        self._applying = p
        total = len(p.repos) + 1
        self.progress_bar.setRange(0, total)
        self.progress_bar.setValue(0)
        self.progress_bar.setVisible(True)
        self.progress_label.setText(f"0 / {total}")
        self.progress_label.setVisible(True)
        runner = self._runner()
        self.worker = _ExportWorker(lambda progress: org_export.apply(p, runner,
                                                                       progress=progress))
        self.worker.progress.connect(self._repo_done)
        self.worker.done.connect(self._applied)
        self.worker.start()

    def _repo_done(self, res):
        try:
            for r in range(self.table.rowCount()):
                if self.table.item(r, 1) and self.table.item(r, 1).text() == res.target:
                    text = res.action + (f" — SKIPPED: {res.skipped}" if res.skipped
                                         else f"  {res.branch} {res.commit[:12]}")
                    self.table.setItem(r, 7, QtWidgets.QTableWidgetItem(text))
            self.progress_bar.setValue(self.progress_bar.value() + 1)
            self.progress_label.setText(
                f"{self.progress_bar.value()} / {self.progress_bar.maximum()}")
        except Exception:                      # noqa: BLE001 — never raise in a slot
            pass

    def _set_inputs_enabled(self, on: bool) -> None:
        for w in (*self._pickers, self.config_path, self.add_btn):
            w.setEnabled(on)

    def _applied(self, outcome):
        kind, value = outcome
        p, self._applying = self._applying, None
        self.plan_btn.setEnabled(True)
        self._set_inputs_enabled(True)
        if kind != "ok" or p is None:
            self._say(f"Apply failed: {value}")
            return
        self.result = value
        self.plan_text.setPlainText("\n".join([*org_export.plan_lines(p), "",
                                               *org_export.result_lines(value)]))
        self.progress_label.setText("done" if not value.failures
                                    else f"done, {len(value.failures)} skipped")
        if value.failures:
            self._say("Some repositories were skipped — see the Result column and "
                      f"{value.result_path}.")
        self.apply_btn.setEnabled(False)       # one apply per plan: re-plan to run again


def _ephemeral_banner() -> QtWidgets.QLabel:
    """The EPHEMERAL banner of the Verify and Flip steps (emulated targets only)."""
    lb = QtWidgets.QLabel("")
    lb.setObjectName("golive-ephemeral")
    lb.setWordWrap(True)
    lb.setStyleSheet("color: #8a5a00; font-weight: bold; border: 1px solid #8a5a00; "
                     "padding: 4px;")
    lb.setVisible(False)
    return lb


def ephemeral_text(t: golive_target.GoLiveTarget) -> str:
    """The banner's sentence for ``t`` ("" for this host: a real node keeps its
    posture). Spelled once, in core: golive_target.EPHEMERAL_NOTE."""
    if t.is_local:
        return ""
    return f"EPHEMERAL on {t.label}: {golive_target.EPHEMERAL_NOTE}."


def _show_ephemeral(lb: QtWidgets.QLabel, t: golive_target.GoLiveTarget) -> None:
    text = ephemeral_text(t)
    lb.setText(text)
    lb.setVisible(bool(text))


class _EdgeWorker(QtCore.QThread):
    """core.golive_verify.check_edge off the GUI thread (DNS and HTTPS can each take
    seconds); ``done`` carries the lines. Never raises out of run()."""
    done = Signal(object)

    def __init__(self, domain: str):
        super().__init__()
        self._domain = domain

    def run(self):
        try:
            self.done.emit(golive_verify.check_lines(golive_verify.check_edge(self._domain)))
        except Exception as exc:                # noqa: BLE001 — shown inline
            self.done.emit([f"The check could not run: {exc}"])


class GoLiveVerifyPage(QtWidgets.QWizardPage):
    def __init__(self, wiz):
        super().__init__()
        self.wiz = wiz
        self.setTitle("Verify the edge")
        self.setSubTitle("Confirm the public edge answers BEFORE flipping — the driver has no "
                         "verify subcommand, so this is an off-device checklist + a posture recheck.")
        lay = QtWidgets.QVBoxLayout(self)
        self.ephemeral = _ephemeral_banner()
        lay.addWidget(self.ephemeral)
        self.checklist = console.attach(QtWidgets.QPlainTextEdit())
        self.checklist.setReadOnly(True)
        lay.addWidget(QtWidgets.QLabel("Verify from OFF this network (the wizard cannot see your WAN):"))
        lay.addWidget(self.checklist, 1)
        # the checks this computer CAN do (names resolve, HTTPS answers): before
        # 2026-12-14 nothing on this step checked the edge at all
        self.check_btn = QtWidgets.QPushButton("Check the edge from this computer")
        self.check_btn.setObjectName("golive_verify_check")
        self.check_btn.clicked.connect(self._check_edge)
        self.refresh_btn = QtWidgets.QPushButton("Recheck posture (driver status)")
        self.refresh_btn.clicked.connect(self._recheck)
        brow = QtWidgets.QHBoxLayout()
        brow.addWidget(self.check_btn)
        brow.addWidget(self.refresh_btn)
        brow.addStretch(1)
        lay.addLayout(brow)
        self.edge = console.attach(QtWidgets.QPlainTextEdit())
        self.edge.setObjectName("golive_verify_edge")
        self.edge.setReadOnly(True)
        self.edge.setMaximumHeight(110)
        self.edge.setPlaceholderText("Press 'Check the edge from this computer'.")
        lay.addWidget(self.edge)
        self.status = console.attach(QtWidgets.QPlainTextEdit())
        self.status.setReadOnly(True)
        self.status.setMaximumHeight(120)
        lay.addWidget(self.status)
        self._edge_worker = None

    def initializePage(self):
        o = self.wiz.opts
        d = o.domain or "<domain>"
        self.checklist.setPlainText(
            "  1. dig +short {d}         # resolves to your ingress IP / tunnel target\n"
            "  2. dig +short api.{d}\n"
            "  3. curl -I https://{d}/   # answers over TLS from the public edge\n"
            "  4. (tunnel) confirm cloudflared shows the tunnel HEALTHY;\n"
            "     (funnel)  tailscale funnel status shows it live.\n\n"
            "When all of the above pass, continue to the flip step. The driver's `commit`\n"
            "only writes the marker — it does not probe the edge, so this gate is yours."
            .replace("{d}", d))
        _show_ephemeral(self.ephemeral, self.wiz.target)
        if self.wiz.target.is_remote:
            reach = golive_target.mechanism_reachability(
                self._mechanism(), self.wiz.target, self.wiz.opts.provider)
            if reach:
                self.checklist.appendPlainText(
                    f"\nFrom the emulated device {self.wiz.target.label}: {reach}.")
        self.wiz.verify_ok = False
        self._recheck()

    def _mechanism(self) -> str:
        p = self.wiz.driver.provider(self.wiz.opts.provider)
        return p.mechanism if p else ""

    def _check_edge(self):
        try:
            if self._edge_worker is not None and self._edge_worker.isRunning():
                return
            if self._mechanism() in _NO_DOMAIN_MECHANISMS:
                self.edge.setPlainText("A Tor onion has no public name to check from "
                                       "here: open the .onion in Tor Browser.")
                return
            domain = self.wiz.opts.domain
            self.check_btn.setEnabled(False)
            self.edge.setPlainText(f"Checking {domain or 'the domain'} …")
            self._edge_worker = _EdgeWorker(domain)
            self._edge_worker.done.connect(self._edge_done)
            self._edge_worker.start()
        except Exception:                       # noqa: BLE001 — PyQt6 qFatal guard
            traceback.print_exc(file=sys.stderr)
            self.check_btn.setEnabled(True)

    def _edge_done(self, lines):
        self.edge.setPlainText("\n".join(lines))
        self.check_btn.setEnabled(True)

    def wait(self, ms: int = 30000) -> None:
        """Test seam: let a running edge check finish."""
        if self._edge_worker is not None:
            self._edge_worker.wait(ms)

    def _recheck(self):
        rep = self.wiz.device_report()
        self.status.setPlainText((f"{rep}\n\n" if rep else "") + self.wiz.status_text())
        self.wiz.verify_ok = True   # advisory only; the flip arms on the typed domain


class GoLiveFlipPage(QtWidgets.QWizardPage):
    """NOTE — deliberately NO progress bar here (unlike GoLiveGeneratePage): the flip
    runs ``commit`` via :meth:`GoLiveDriver.run_commit_in_terminal`, which launches a
    DETACHED terminal emulator (``Popen(..., start_new_session=True)``, no piped
    stdout) — by design, since the driver's confirmation gate requires a real TTY and
    this front-end adds no -y/--yes bypass. There is therefore no line stream to feed a
    :class:`~...core.progress_parse.ProgressParser`, and the commit itself (write a
    marker file, optionally one more file) is near-instantaneous once confirmed — a bar
    with nothing honest to show would be exactly the fabricated-percent this module's
    design explicitly refuses. If a future change makes commit observable (e.g. an
    embedded pty pane), wire it the same way GoLiveGeneratePage does."""

    def __init__(self, wiz):
        super().__init__()
        self.wiz = wiz
        self.setTitle("Go live — flip the release posture")
        self.setSubTitle("The ONLY step that changes the device. Human confirm, twice — by design.")
        # LAST page of the go-live wizard, and its final button does nothing but close
        # the window: the flip is the in-page "GO LIVE" button below (it opens the
        # driver's own TTY confirmation), never the wizard button. So the wizard button
        # says Exit (_widgets.label_finish_as_exit).
        label_finish_as_exit(self)
        lay = QtWidgets.QVBoxLayout(self)
        self.warning = QtWidgets.QLabel("")
        self.warning.setWordWrap(True)
        self.warning.setStyleSheet("color: #c62828; font-weight: bold;")
        lay.addWidget(self.warning)
        self.ephemeral = _ephemeral_banner()
        lay.addWidget(self.ephemeral)
        # why the flip cannot run against THIS target (this host is not a node, B1):
        # inline, and the GO LIVE button stays greyed whatever is typed
        self.refused = QtWidgets.QLabel("")
        self.refused.setWordWrap(True)
        self.refused.setStyleSheet(_RED)
        self.refused.setVisible(False)
        lay.addWidget(self.refused)
        info = QtWidgets.QLabel(
            "The flip runs the driver's `commit`, which writes /etc/hugmesh/go-live "
            "(root); hugmesh-firewall-reconcile converges within 60s — no reboot. It "
            "opens in a TERMINAL because the driver runs its own confirmation prompt on a "
            "real TTY, with no bypass flag — this wizard passes no -y/--yes and adds no "
            "bypass. Rollback: `rollback` deletes the marker (button below).")
        info.setWordWrap(True)
        lay.addWidget(info)
        self.status = console.attach(QtWidgets.QPlainTextEdit())
        self.status.setReadOnly(True)
        self.status.setMaximumHeight(110)
        lay.addWidget(self.status)
        self.confirm = QtWidgets.QLineEdit()
        self.confirm.setPlaceholderText("type the domain exactly to arm the flip")
        self.confirm.textChanged.connect(self._armed)
        lay.addWidget(_row("Confirm domain", self.confirm))
        self.persist = QtWidgets.QCheckBox(
            "Also persist release-state=public (survives marker deletion; rollback "
            "then needs the revert step too)")
        lay.addWidget(self.persist)
        self.flip_btn = QtWidgets.QPushButton("GO LIVE — open commit in a terminal")
        self.flip_btn.setEnabled(False)
        self.flip_btn.clicked.connect(self._flip)
        self.rollback_btn = QtWidgets.QPushButton("Rollback — delete the marker (back to internal)")
        self.rollback_btn.clicked.connect(self._rollback)
        self.refresh_btn = QtWidgets.QPushButton("Refresh status")
        self.refresh_btn.clicked.connect(self._refresh)
        bl = QtWidgets.QHBoxLayout()
        bl.addWidget(self.flip_btn); bl.addWidget(self.rollback_btn)
        bl.addWidget(self.refresh_btn); bl.addStretch(1)
        lay.addLayout(bl)
        self.revert = QtWidgets.QCheckBox(
            "Rollback also resets release-state=internal (needed after a 'persist' "
            "flip — otherwise the device stays public)")
        # a persisted flip is only undone with the revert step: tick it for them
        self.persist.toggled.connect(lambda on: on and self.revert.setChecked(True))
        lay.addWidget(self.revert)
        self.out = QtWidgets.QLabel("")
        self.out.setWordWrap(True)
        lay.addWidget(self.out)
        # shown only when no terminal emulator exists — the exact command to run by hand
        self.manual = QtWidgets.QLineEdit()
        self.manual.setReadOnly(True)
        self.manual.setVisible(False)
        lay.addWidget(self.manual)
        lay.addStretch(1)

    def initializePage(self):
        d = self.wiz.opts.domain
        p = self.wiz.driver.provider(self.wiz.opts.provider)
        if p and p.mechanism in _NO_DOMAIN_MECHANISMS:
            # Onion needs NO flip — it is already reachable over Tor with the firewall
            # closed. Committing here would additionally open public 80/443, which a
            # Tor-only operator explicitly does not want. Say so plainly.
            self.warning.setText(
                "TOR ONION NEEDS NO FLIP: your .onion is already reachable with the "
                "host INTERNAL. Committing here would ALSO open public 80/443 — only "
                "do it if you additionally want a clearnet edge. For Tor-only exposure, "
                "skip the flip and just share the .onion.")
            self.confirm.setPlaceholderText(
                "type the domain to arm the (optional) clearnet flip — Tor needs none")
        elif self.wiz.target.is_remote:
            t = self.wiz.target
            reach = golive_target.mechanism_reachability(p.mechanism if p else "", t,
                                                         self.wiz.opts.provider)
            self.warning.setText(f"ABOUT TO GO PUBLIC on {t.label}: its firewall accepts "
                                 f"public 80/443 for {d} within 60s of the flip"
                                 + (f" — {reach}." if reach else "."))
        else:
            self.warning.setText(f"ABOUT TO GO PUBLIC: {d} will accept public 80/443 "
                                 "within 60s of the flip.")
            self.confirm.setPlaceholderText("type the domain exactly to arm the flip")
        t = self.wiz.target
        _show_ephemeral(self.ephemeral, t)
        if t.is_remote:
            self.flip_btn.setText(f"GO LIVE on {t.label} — open the ssh commit in a terminal")
            self.rollback_btn.setText(f"Rollback {t.label} (back to internal)")
        else:
            self.flip_btn.setText("GO LIVE — open commit in a terminal")
            self.rollback_btn.setText("Rollback — delete the marker (back to internal)")
        why = self.wiz.commit_refusal()
        self.refused.setText(why)
        self.refused.setVisible(bool(why))
        # a rollback deletes the same marker a commit writes: where no commit can run
        # (this host is not a node, the device stopped) it has nothing to undo either
        self.rollback_btn.setEnabled(not self.wiz.rollback_refusal())
        self.rollback_btn.setToolTip(self.wiz.rollback_refusal())
        self.confirm.clear()
        self.flip_btn.setEnabled(False)
        self.out.setText("")
        self.manual.setVisible(False)
        self._refresh()

    def _refresh(self):
        rep = self.wiz.device_report()
        self.status.setPlainText((f"{rep}\n\n" if rep else "") + self.wiz.status_text())

    def _armed(self, text):
        d = self.wiz.opts.domain
        # asked again on every keystroke: the device may have stopped or restarted
        # since this step was opened, and the refusal is said, not only greyed
        why = self.wiz.commit_refusal()
        self.refused.setText(why)
        self.refused.setVisible(bool(why))
        self.flip_btn.setEnabled(bool(d) and text.strip() == d and not why)

    def _report(self, ok, msg):
        self.out.setText(msg)
        # no terminal emulator → surface the exact manual command, copyable (this
        # host: "…run this on the device yourself: CMD"; a device: "…run this
        # yourself in a terminal: ssh -t …")
        m = _MANUAL_RE.search(msg) if not ok else None
        self.manual.setVisible(m is not None)
        if m is not None:
            self.manual.setText(m.group(1))

    def _flip(self):
        why = self.wiz.commit_refusal()
        if why:                                 # belt and braces: the button is greyed
            self._report(False, why)
            return
        o = self.wiz.opts
        # the driver journals what was ASKED of an emulated device (no secret), so a
        # later status can say when a restart undid it; the device asks on its own TTY
        ok, msg = self.wiz.driver.run_commit_in_terminal(o, persist=self.persist.isChecked())
        self._report(ok, msg)
        if ok:
            self._refresh()

    def _rollback(self):
        # No message box: the driver's own confirm runs on the TTY the terminal opens
        # (the same gate as commit), and whether release-state is reset too is the
        # inline tick beside the button — a modal in page logic hangs a headless run.
        why = self.wiz.rollback_refusal()
        if why:                                 # never a rollback on another device
            self._report(False, why)
            return
        ok, msg = self.wiz.driver.run_rollback_in_terminal(
            revert_release_state=self.revert.isChecked())
        self._report(ok, msg)
        if ok:
            self._refresh()


#: where the driver's "run it yourself" sentence hands over the exact command
_MANUAL_RE = re.compile(r"yourself(?: in a terminal)?: (.+)$", re.S)

GOLIVE_WINDOW_TITLE = "HugMesh Go-Live Wizard"


class GoLiveWizard(QtWidgets.QWizard):
    """Internal-only → publicly live, in seven guided steps — the Studio face of
    the one shared driver (hugmesh-go-live-cli / -menu drive the same
    subcommands)."""

    def __init__(self, generator_dir, parent=None, target=None, work_dir: str = ""):
        super().__init__(parent)
        self.generator_dir = os.path.abspath(generator_dir)
        #: the emulation runner's --work dir: where the keep-alive device records live
        #: (the targets), and where plan artifacts and the journal are written
        self.work_dir = os.path.abspath(
            work_dir or qemu_devices.default_work_dir(self.generator_dir))
        #: WHERE every verb runs (golive_target): this host until one is picked
        self.target = golive_target.local_target()
        #: why the device this wizard was opened on is not the target ("" = it is)
        self.preselect_problem = ""
        self.driver = GoLiveDriver(self.generator_dir)
        self.opts = GoLiveOptions()
        self.model = ""             # chosen exposure model (mechanism -> model)
        self.token_secret = ""      # masked provider token — staged per run, never saved
        self.verify_ok = False
        # the optional "Export to GitHub org" step: config files the person added on
        # it (candidates beyond the saved meshes), and two test seams — a runner that
        # stands in for git/gh, and a remote prefix other than github.com
        self.export_config_files: list[str] = []
        self.export_runner = None
        self.export_remote_base = ""
        self.setWindowTitle(GOLIVE_WINDOW_TITLE)
        self.setWindowIcon(brand_icon())
        self.setWizardStyle(QtWidgets.QWizard.WizardStyle.ModernStyle)
        self.resize(820, 640)
        self._pages = [
            GoLivePreflightPage(self), GoLiveExposurePage(self), GoLiveProviderPage(self),
            GoLiveInputsPage(self), GoLiveGeneratePage(self),
            GoLiveVerifyPage(self), GoLiveFlipPage(self),
        ]
        assert len(self._pages) == len(GOLIVE_PAGE_SLUGS), (
            f"go-live pages ({len(self._pages)}) drifted from "
            f"GOLIVE_PAGE_SLUGS ({len(GOLIVE_PAGE_SLUGS)})")
        for p in self._pages:
            self.addPage(p)
        self._page_ids = dict(zip(GOLIVE_PAGE_SLUGS, self.pageIds()))
        #: the step shown before the current one (-1: none yet) — tells a Back onto
        #: Preflight from its first showing (which initializePage already filled)
        self._shown_id = -1
        self.currentIdChanged.connect(self._page_changed)
        # AFTER the pages: the exposure models are the checkout registry's (this
        # host's driver), never an ssh round trip made while the window is built
        if target:
            self.preselect_target(target)

    def _page_changed(self, page_id: int) -> None:
        """Arriving on Preflight from a LATER step is a Back: re-bind the picked device
        there (GoLivePreflightPage.revisit), since QWizard does not re-initialise it."""
        before, self._shown_id = self._shown_id, page_id
        pre_id = self._page_ids.get("preflight")
        if page_id != pre_id or before in (-1, pre_id):
            return
        try:                                   # PyQt6 qFatals on a slot raise
            self.page(pre_id).revisit()
        except Exception as exc:               # noqa: BLE001 — said inline instead
            pre = self.page(pre_id)
            pre.target_problem.setText(f"Could not re-read the target: {exc}")
            pre.target_problem.setVisible(True)

    # ── the TARGET (core.golive_target) ─────────────────────────────────────────────
    def target_rows(self) -> list:
        """This host first, then every keep-alive device in the work dir (stopped ones
        too, so the picker can say why they are not offered), the picked one always
        among them."""
        try:
            rows = golive_target.targets(self.work_dir)
        except OSError:
            rows = [golive_target.local_target()]
        if self.target.is_remote and not any(
                r.label == self.target.label and r.kind == self.target.kind for r in rows):
            rows.append(self.target)
        return rows

    def preselect_target(self, target) -> str:
        """Open on ``target`` — a GoLiveTarget, or a device LABEL looked up in the work
        dir (``--go-live --go-live-target LABEL``, the Mesh emulation page). Returns ""
        or why it was not found (the picker then stays on this host and says so)."""
        if isinstance(target, str):
            found = golive_target.find_target(self.target_rows(), target.strip())
            if found is None:
                why = (f"no running device '{target}' in {self.work_dir} — start it on the "
                       "Mesh emulation page, then Re-scan devices")
                self.preselect_problem = why
                pre = self._pages[GOLIVE_PAGE_SLUGS.index("preflight")]
                pre.target_problem.setText(why)
                pre.target_problem.setVisible(True)
                return why
            target = found
        self.set_target(target)
        if target.is_remote:
            self.setWindowTitle(f"{GOLIVE_WINDOW_TITLE} — {target.label}")
        return ""

    def set_target(self, target) -> None:
        """Every verb from here on runs against ``target``: a fresh driver (its
        provider list is the target's own `list`), and the provider picked for the
        old target is dropped."""
        if target.is_remote and not target.work_dir:
            import dataclasses
            target = dataclasses.replace(target, work_dir=self.work_dir)
        same_device = (target.kind, target.label) == (self.target.kind, self.target.label)
        same = same_device and golive_target.same_binding(target, self.target)
        self.target = target
        if not same:
            # another device, OR the same device on another port / boot: every verb
            # (and the probe) must go where the record says it is now
            self.driver = GoLiveDriver(self.generator_dir,
                                       target=target if target.is_remote else None)
        if not same_device:
            self.opts.provider = ""

    def _fresh_rows(self) -> list:
        try:
            return golive_target.targets(self.work_dir)
        except OSError:
            return [golive_target.local_target()]

    def fresh(self, target):
        """``target``'s device as the work dir says it is NOW (golive_target.rebind):
        a restarted device's new port and boot, or NOT running when its record says
        stopped or is gone."""
        return golive_target.rebind(target, self._fresh_rows())

    def rebind_target(self) -> None:
        """Re-bind the picked device to its fresh record (a new driver when it moved)."""
        if self.target.is_remote:
            self.set_target(self.fresh(self.target))

    def stale_binding(self) -> str:
        """"" while the picked device is still the record it was picked as; otherwise
        what changed (golive_target.binding_change) and where to re-pick it. Checked
        before anything that ACTS on the device: Generate, the flip, the rollback."""
        if self.target.is_local:
            return ""
        why = golive_target.binding_change(self.target, self._fresh_rows())
        return (why + " (Back to the Preflight step: Re-scan devices.)") if why else ""

    def status_text(self) -> str:
        """The picked target's `status` — or, when the device changed since it was
        picked, why it is not asked (an ssh to its old port could reach another
        device and show THAT device's posture as this one's)."""
        return self.stale_binding() or self.driver.status_text()

    def forget_probes(self) -> None:
        """Re-scan: the picked device re-bound to its fresh record, and a fresh driver
        either way, so the device is probed (and listed) again."""
        self.rebind_target()
        t = self.target
        self.driver = GoLiveDriver(self.generator_dir, target=t if t.is_remote else None)

    def target_refusal(self, target=None) -> str:
        """Why ``target`` cannot be gone live from, "" when it can. Any row: its record
        (golive_target.refusal). The PICKED device also answers the driver's blocker —
        the probe over ssh: no answer, or no driver baked in its image (B8). This host
        is never refused here (plan and status preview anywhere; its COMMIT has B1)."""
        t = target or self.target
        if t.is_local:
            return ""
        if (t.kind, t.label) != (self.target.kind, self.target.label):
            return golive_target.refusal(t)
        # the record's own refusal first (stopped, no channel), then the probe's
        return golive_target.refusal(t) or self.driver.blocker()

    def rollback_refusal(self) -> str:
        """Why a ROLLBACK cannot run here: the commit's refusals that are about the
        target (a stale binding, a stopped device, a host that is not a node), never
        the provider's, since a rollback names no provider."""
        return self.stale_binding() or self.driver.commit_refusal()

    def commit_refusal(self) -> str:
        """Why the FLIP cannot run here: the picked device changed since it was picked
        (stale_binding), the device's blocker, or — on this host — B1, this host is not
        a HugMesh node (GoLiveDriver.commit_refusal); then a provider the device's
        headscale cannot carry (Tailscale Funnel)."""
        why = self.stale_binding() or self.driver.commit_refusal()
        if why or self.target.is_local or not self.opts.provider:
            return why
        p = self.driver.provider(self.opts.provider)
        return golive_target.headscale_refusal(self.target, self.opts.provider,
                                               p.mechanism if p else "")

    def cluster_domain(self) -> str:
        """The target's baked cluster domain: this host's file, or the device's own,
        read over ssh by the probe."""
        return self.driver.autofill_domain()

    def baked_domain_list(self) -> list[str]:
        """The Inputs picker's list for the target (cluster domain first)."""
        return self.driver.baked_domains()

    def remote_plan_preview(self) -> str:
        """The exact ssh the Generate step runs against an emulated target (the guest
        out dir is stamped at run time; a token goes over ssh stdin, never argv)."""
        import dataclasses
        import shlex
        t, o = self.target, self.opts
        shown = dataclasses.replace(
            o, out_dir=golive_target.GUEST_OUT_ROOT + "/studio-<stamp>", keys_dir="",
            token_file=(golive_target.TOKEN_PREFIX + "XXXXXX")
            if (o.token_file or self.token_secret) else "")
        try:
            line = shlex.join(golive_target.remote_verb_argv(t, "plan", shown))
        except ValueError as exc:
            return f"!! {exc}"
        if shown.token_file:
            line += ("  # the token is sent over ssh stdin into that root-only file and "
                     "deleted after the run")
        return line

    def device_report(self) -> str:
        """golive_target.device_report for the picked device: the posture READ from it
        now (both witnesses; "unknown (device not reachable)" when it cannot be asked),
        the save it booted from and the posture that save was taken in, and the journal.
        A picked binding that went stale is NOT asked — an ssh to its old port could
        reach another device and show that one's posture as this one's — and its save
        and journal lines are the device's CURRENT record's (self.fresh), not the
        picked one's: that boot_save and started_at belong to a boot that is over. ""
        for this host."""
        t = self.target
        if t.is_local:
            return ""
        if self.stale_binding():
            return golive_target.device_report(
                self.work_dir, self.fresh(t),
                golive_target.Posture(asked=False, error="re-scan the devices first"))
        return golive_target.device_report(self.work_dir, t,
                                           golive_target.read_posture(t))

    # ── opened from a brand's Ways tab ─────────────────────────────────────────────
    def preselect_domain(self, name: str) -> None:
        """Fill the Inputs step's Public domain with ``name`` (the brand whose Ways tab
        asked). The typed field is what carries it: the picker above it lists only the
        domains baked on THIS device, which on a dev box is usually none, and the
        Inputs step autofills only an empty field. An empty name changes nothing."""
        name = (name or "").strip().lower()
        if not name:
            return
        self.opts.domain = name
        inputs = self._pages[GOLIVE_PAGE_SLUGS.index("inputs")]
        inputs.domain.setText(name)
        inputs.domain_hint.setText(FROM_WAYS_TAB_HINT)
        # said from the first step on: the Inputs step is three steps away
        self.setWindowTitle(f"{GOLIVE_WINDOW_TITLE} — {name}")

    def before_inputs(self) -> bool:
        """True while the person has not gone past the Inputs step (a new domain can
        still be filled in without throwing away anything they did)."""
        ids = list(self.pageIds())
        cur = self.currentId()
        at = ids.index(cur) if cur in ids else 0
        return at <= GOLIVE_PAGE_SLUGS.index("inputs")


#: the Public domain's hint when a brand's Ways tab filled it in. The tab's title is
#: brand_step.SECTIONS' — spelled once there, read here (B-WORDS: no screen module
#: writes the brand words itself).
FROM_WAYS_TAB_HINT = f"filled in from the brand's ‘{brand_step.SECTIONS[-1][1]}’ tab"


ORG_EXPORT_WINDOW_TITLE = "Export to GitHub org"


class OrgExportWizard(QtWidgets.QWizard):
    """The GitHub org export in a window of its own: the one page it always was
    (:class:`GoLiveOrgExportPage`, unchanged), no longer a step between Generate and
    Verify of going live. Carries what that page reads from its wizard: the generator
    folder, the config files added on it, and the two test seams (a runner standing in
    for git/gh, and a remote prefix other than github.com)."""

    def __init__(self, generator_dir: str, parent=None):
        super().__init__(parent)
        self.generator_dir = os.path.abspath(generator_dir)
        self.export_config_files: list[str] = []
        self.export_runner = None
        self.export_remote_base = ""
        self.setWindowTitle(ORG_EXPORT_WINDOW_TITLE)
        self.setWindowIcon(brand_icon())
        self.setWizardStyle(QtWidgets.QWizard.WizardStyle.ModernStyle)
        self.setOption(QtWidgets.QWizard.WizardOption.NoBackButtonOnStartPage, True)
        self.resize(820, 640)
        self.export_page = GoLiveOrgExportPage(self)
        self._page_ids = {"org-export": self.addPage(self.export_page)}


def open_org_export(generator_dir: str, current=None):
    """Show the export window (reusing ``current`` while it is still open) and return it;
    the caller keeps it, as with :func:`open_go_live`. Shown, never exec()'d."""
    wiz = current
    try:
        reuse = wiz is not None and wiz.isVisible() and \
            os.path.abspath(generator_dir) == wiz.generator_dir
    except RuntimeError:                         # its C++ side was deleted
        reuse = False
    if not reuse:
        wiz = OrgExportWizard(generator_dir)
    wiz.show()
    wiz.raise_()
    wiz.activateWindow()
    return wiz


def open_go_live(generator_dir: str, domain: str = "", current=None, target=None,
                 work_dir: str = ""):
    """Show the Go-Live wizard with ``domain`` filled in, and return it — the receiver
    of every Brand settings ways button (``brand_step.WAYS_BUTTON``; image, Docker
    and Fleet routes alike).

    ``current`` is the wizard this caller opened last time, if any: while it is still
    open and has not gone past the Inputs step it is reused (the new domain filled
    in, the window raised); otherwise a new wizard opens, so a run already past the
    Inputs step is never thrown away. ``target`` (a golive_target.GoLiveTarget or a
    device label — the Mesh emulation page's front door) opens the wizard on that
    device instead of this host. The caller keeps the returned wizard (a
    top-level window with no parent is closed by Python's garbage collector the
    moment nothing holds it). Shown, never exec()'d: no modal."""
    wiz = current
    reuse = False
    try:
        reuse = (wiz is not None and wiz.isVisible() and wiz.before_inputs()
                 and os.path.abspath(generator_dir) == wiz.generator_dir
                 and (not work_dir or os.path.abspath(work_dir) == wiz.work_dir)
                 # a wizard open on another device — or on an earlier boot of this
                 # one (another port, another started_at) — is not this run
                 and (target is None or _same_target(wiz, target)))
    except RuntimeError:                         # its C++ side was deleted
        reuse = False
    if not reuse:
        wiz = GoLiveWizard(generator_dir, target=target, work_dir=work_dir)
    wiz.preselect_domain(domain)
    wiz.show()
    wiz.raise_()
    wiz.activateWindow()
    return wiz


def _same_target(wiz, target) -> bool:
    """True when ``wiz`` is bound to exactly ``target``: the same device AND the same
    boot over the same ssh channel. A LABEL is resolved against the wizard's work dir
    first, so the comparison is with the device's record as it is now."""
    cur = wiz.target
    if isinstance(target, str):
        found = golive_target.find_target(wiz._fresh_rows(), target.strip())
        if found is None:
            return False
        target = found
    return golive_target.same_binding(cur, target)
