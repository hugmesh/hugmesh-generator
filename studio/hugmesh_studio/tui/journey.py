"""The TUI journey — the GUI wizard's flow, as a face-independent state machine.

Parity lane (issue #51 phase 2, catching up to the GUI features merged after the
#54 scaffold): the WELCOME flow with its three journey entry points (#67), the
journey-ordered mode menu (#67), the create-nodes-for-local-cloud abbreviated
wizard (#65, :mod:`.localcloud`), the whole-mesh emulation screen (#69,
:mod:`.meshemu`), the QEMU device-test screen (:mod:`.qemu` — the TEST lane of
the same emulation plan the mesh screen deploys), the Themes screen (#63,
:mod:`.themes`) and the per-domain Sign-in choice on the domains step (#71,
:mod:`.domains_step`) and the per-domain Services step (#495,
:mod:`.domain_services_step`).

PARITY RULES (what the tests pin):

* the page order IS the GUI's — :data:`PAGE_ORDER` is ``config.WIZARD_PAGE_SLUGS``
  itself, never a copy that could drift;
* the welcome/mode choice ids, their JOURNEY order and their routing targets match
  the GUI cards one for one (test_tui_gui_parity.py compares them to the live Qt
  pages where a Qt binding exists);
* committing a mode mirrors ``gui/pages/mode.py::validatePage`` — same transient
  side-flow flags, same config resets — so a config walked through the TUI and one
  walked through the GUI serialize identically for equivalent picks;
* a plain Enter on the mode menu takes the card the GUI's Mode step has CHECKED —
  the mode the configuration already holds (``mode_enter_choice``, the twin of
  ``ModePage.initializePage``), so a REDO walked with Enter keeps what it loaded.

Every screen follows one small protocol (``enter/lines/prompt/feed``) so BOTH
faces — the plain numbered prompts and the urwid renderer — drive exactly the
same object and render exactly the same strings (the #54 rule).

Steps the TUI has not ported yet render an HONEST stub ("configure this step in
the GUI; Enter keeps the step's defaults") instead of pretending: a skipped
surface that says so beats a half-faked one, and the flow still walks the
canonical order end to end, finishing with a saveable config.
"""
from __future__ import annotations

import contextlib
import copy
import dataclasses
import io
import os

from ..core.config import (
    SECRET_FIELDS, SIGNIN_HANDLES_NOT_APPLIED, scope_violations, user_signin_handle_warnings,
    IDP_CHOICES, IDP_LABELS, MODE_DEFAULT_ROLE, MODE_SKIPPED_PAGES, PERSON_ROLE_CHOICES,
    ROLE_CHOICES, TRUST_CA_PLATFORMS, USER_GRANT_CHOICES, USER_ROLE_CHOICES, VAULT_FIELDS,
    WIZARD_PAGE_SLUGS,
    ImageConfig, ca_cert_error, derive_hostname, describe_ca_cert,
    enter_mesh_defaults, normalize_user_roles, vault_field_error,
)
from ..core.domain_services import (ACTION_IMAGE_BUILD, gate_reason,
                                    services_page_applies)
from ..core import device_catalog, pki_lan, plain_words, platform_info
from ..core import plain_words, platform_info
from ..core.json_files import load_problem
from ..core.desktop_spec import step_applies as desktop_step_applies
from ..core.validate import USERNAME_RULE, validate_domain_name, validate_username
from ..core import roles as role_vocab
from ..core.worklist import (
    WorklistConfig, WorklistEntry, derived_hostname, duplicate_hostnames, entry_id,
    load_any, person_problem, ram_problem, resolve_hostname, synthesize, takes_person,
    takes_ram,
)
from ..core.worklist_driver import WorklistDriver
from .local_ai import OPEN_COMMAND as _LOCAL_AI_COMMAND, LocalAIScreen as _LocalAIScreen

__all__ = [
    "PAGE_ORDER", "SIDE_FLOW_SLUGS", "WELCOME_CHOICES", "WELCOME_TARGET",
    "MODE_CHOICES", "MODE_DEFAULT_CHOICE", "PENDING_NOTE", "Journey",
    "README_GETTING_STARTED", "VAULT_COMMANDS", "LOAD_COMMAND", "mode_enter_choice",
]

#: The canonical page order — the GUI's OWN tuple, consumed rather than copied so
#: the two surfaces cannot drift (config.WIZARD_PAGE_SLUGS is the single source).
PAGE_ORDER: tuple[str, ...] = WIZARD_PAGE_SLUGS

#: The non-image side-flow slugs: entered ONLY via their mode-menu card (the GUI
#: skips them via applies_to on every image-mode walk; the TUI walk never visits
#: them positionally). "sessions" is likewise entered only from the welcome screen
#: (GUI: only WelcomePage.nextId routes INTO it).
SIDE_FLOW_SLUGS = ("localmesh", "phone", "quest", "deploy", "e2e", "qemu",
                   "meshemu", "localcloud")

#: The README's getting-started section — the same link the GUI welcome explainer
#: carries (rendered as selectable text here; a terminal has no anchor to click).
README_GETTING_STARTED = "https://github.com/hugmesh/hugmesh-generator#quick-start"

#: The command word that opens a saved configuration file — the sessions page's
#: "Load config…" button as a typed line (``load PATH``). The welcome screen takes it
#: and so does the previous-builds review, on both faces.
LOAD_COMMAND = "load"

#: The welcome screen's TWO journey entry points (issue #50 item 1 / GUI PR #67):
#: (choice id, title, description) — ids and titles mirror gui/pages/welcome.py's
#: ``choices`` (test_tui_gui_parity pins the match), descriptions are the card
#: blurbs verbatim.
#:
#: The "Start a local mesh" card that used to sit between them is GONE, per the
#: operator's 2026-08-26 report ("standalone menu is asking same questions
#: seemingly multiple times") — DECISION 2(d): the welcome card and the mode
#: menu's "Local Docker mesh" card were two doors onto one flow, so the mode
#: menu keeps it and welcome drops it. gui/pages/welcome.py made the same cut
#: (its ``choices``/``_CHOICE_TARGET``/``_CHOICE_ICONS` all lost the entry); the
#: TUI's own MODE_CHOICES below still carries "localmesh", exactly as ModePage
#: does, so the journey is unreachable from neither front end.
WELCOME_CHOICES: tuple[tuple[str, str, str], ...] = (
    ("build", "Start building",
     "Open the menu of choices — build a mesh node, run a local Docker "
     "mesh, build a desktop image, enroll MDM devices, publish to a cloud, "
     "or run the end-to-end test suite."),
    ("sessions", "Review prior sessions",
     "Previous builds and saved configurations: restart or redo a session, "
     "open its artifacts, read its logs — or load/save a config file."),
)

#: welcome choice id -> the PAGE_ORDER slug it routes to (the GUI's _CHOICE_TARGET).
#: No "localmesh" key: DECISION 2(d) removed that card, and the GUI deliberately
#: leaves no target for a card nobody can pick (welcome.py:51-54 calls it an
#: unreachable branch in nextId()). The local-mesh journey is entered from the
#: MODE screen instead.
WELCOME_TARGET = {"build": "mode", "sessions": "sessions"}

#: The mode menu, in the operator's mesh-building JOURNEY order (issue #50 /
#: GUI PR #67; the #65 localcloud and #69 meshemu cards included): (id, title,
#: description) mirroring gui/pages/mode.py's ``modes`` — ids, order and titles
#: are parity-pinned against the live GUI page.
MODE_CHOICES: tuple[tuple[str, str, str], ...] = (
    ("localmesh", "Local Docker mesh",
     "Run a mesh on THIS machine in Docker — no separate server hardware. "
     "Configure it and launch the dockerized node right here."),
    ("localcloud", "Create nodes for local cloud",
     "Turn the local Docker mesh you already run HERE into real device "
     "images: an abbreviated mesh wizard that reuses its domain and "
     "accounts and offers ONLY the laptop and node image types. The local "
     "k8s (DevOps) stack must stop first — the next screen asks you to "
     "confirm that."),
    ("mesh", "Mesh node",
     "Superadmin: build the server node image(s) — PKI, backend, frontend, GPU, "
     "edge-AI — that run a mesh on dedicated hardware."),
    # MIRROR of gui/pages/mode.py. The "QEMU device tests" card that used to sit here
    # was REMOVED on 2026-08-27 at the operator's request ("remove QEMU device
    # emulation menu item as it does not do anything that cannot be done from the
    # other menu, but add the run e2e tests button") and this took its slot. The QEMU
    # device-test SCREEN survives on both faces and is reached FROM here — removing a
    # menu card must not delete a lane, and that lane is the only Studio door to the
    # Playwright-on-an-emulated-device harness and the SELinux AVC workout.
    # test_tui_gui_parity pins these descriptions word for word, so the two faces are
    # edited together or not at all.
    ("e2e", "Run e2e tests",
     "Run the end-to-end suite against a mesh that is ALREADY RUNNING — the "
     "Docker compose stack, the local DevOps (kind) cluster, or a "
     "QEMU-emulated device. Browse the suite as a tree, check the features "
     "to run, and read exactly why a run is blocked when it is. Starts no "
     "mesh. This is also the door to the emulated-device test lanes."),
    ("meshemu", "Mesh emulation",
     "Emulate the mesh you are readying for deployment: persistent devices, "
     "console, save-back. Boot every image of a prior build session and keep "
     "the guests up — per-device status, ssh logins, the QEMU console, disk "
     "saves, USB provisioning keys and the mesh's web front door."),
    ("deploy", "Cloud deploy",
     "Publish an already-built, cloud-packaged x86 image to a cloud provider "
     "(AWS / Azure / OpenShift / any qcow2 host) — no image build. Plans are "
     "rendered offline; apply is confirmed by the driver."),
    ("phone", "MDM phone",
     "Flash a USB Pixel with VERIFIED GrapheneOS and enroll it in the mesh — "
     "no image build. Runs the same driver right here."),
    ("quest", "MDM Quest headset",
     "Enroll a USB Meta Quest 3/3S as an MDM-managed mesh device (Headwind + "
     "tailnet + XR-chat URL) — no image build, no flash. Same driver, quest "
     "device class."),
    ("cloud", "Mesh desktop client",
     "Build a branded desktop that JOINS an existing mesh (tailnet + SSO). "
     "Load your admin-provided key-zip or configuration link."),
    ("standalone", "Standalone Gentoo desktop",
     "A personal hardened LUKS/SELinux desktop — or a plain UNAFFILIATED Gentoo "
     "desktop with zero HugMesh branding/tooling. No mesh, no SSO."),
)

#: The no-pick default — BY ID, exactly the GUI's rule, so a reorder of the menu
#: can never change which choice a plain Enter exercises. It is what a FRESH flow's
#: Enter takes; a flow that already holds a mode keeps that one (mode_enter_choice).
MODE_DEFAULT_CHOICE = "standalone"


def mode_enter_choice(cfg) -> str:
    """What a plain Enter on the mode menu commits: the mode the configuration ALREADY
    holds — the ``*`` row. The GUI's rule, restated: ``ModePage.initializePage``
    re-selects ``cfg.mode``'s card "otherwise the constructor's standalone default
    would silently clobber it on the next validatePage", so Next keeps a loaded
    configuration's mode.

    Enter used to be :data:`MODE_DEFAULT_CHOICE` whatever the configuration held. That
    was invisible while nothing could load one (``ImageConfig().mode`` IS the default,
    so a fresh walk is unchanged), and became a trap the moment REDO could: Enter on
    welcome, Enter here, and a redone mesh was committed as "standalone" — which drops
    its worklist and clears its domains and users (commit_mode's standalone clears).
    The QEMU screen's build-first arm already picks this way (tui/qemu.py).

    ``cfg.mode`` is only ever an image mode; a value that is none of them (a hand-edited
    record) falls back to the default, as the GUI leaves its default card checked when
    it finds no card for the mode."""
    return cfg.mode if cfg.mode in ROLE_CHOICES else MODE_DEFAULT_CHOICE


#: The honesty stub for wizard steps not ported to the TUI yet.
PENDING_NOTE = ("this step is not yet ported to the TUI — configure it in the "
                "GUI (python -m hugmesh_studio) if you need it; Enter keeps the "
                "step's defaults and continues.")

#: Side-flow stubs: these run whole drivers the TUI does not host yet. "qemu" left
#: this set once :mod:`.qemu` landed — a real screen over core.emulation, read-only
#: toward the host like :mod:`.meshemu` — so the two emulation lanes (TEST and
#: DEPLOY) are both hosted here and only the MDM/cloud drivers remain stubbed.
#: "e2e" (:mod:`.e2e`) is hosted for the same reason: the GUI grew a real page, so a
#: stub here would be the TUI breaking a promise the menu makes on both faces.
# "localmesh" is HOSTED since #494 (tui/localmesh.py: its choice screen and its
# Domains / Domain services steps; the rest of the route is still GUI-only, #519).
# "phone" and "quest" are HOSTED since #519 (operator choice 2026-12-22: port, not
# decline): tui/mdm.py, one screen over the same core.phone_wizard driver the GUI's
# PhonePage and QuestPage use, running each verb in this terminal.
_SIDE_FLOW_STUB = {
    "deploy": "Cloud deploy",
}

_PENDING_STEPS = {
    "idp": "Identity provider",
    "hardware": "Hardware",
    "keyzip": "Admin key-zip",
    "home": "Home",
    "launch": "Launch",
    "progress": "Progress",
}


def _mode_titles() -> dict[str, str]:
    return {mid: title for mid, title, _ in MODE_CHOICES}


# ── screens ─────────────────────────────────────────────────────────────────────────
class WelcomeScreen:
    """The first screen (#67): explainer + the three journey entry points."""

    slug = "welcome"
    title = "HugMesh Image Studio"

    def enter(self, j: "Journey") -> None:  # noqa: ARG002 — protocol signature
        return None

    def lines(self, j: "Journey") -> list[str]:  # noqa: ARG002
        out = [
            "HugMesh is a self-hosted mesh: a small cluster of nodes (Raspberry "
            "Pi and x86) that serves chat, social, storage and single-sign-on "
            "for your people, plus branded desktop clients that join it. This "
            "studio assembles every piece — from a local trial mesh in Docker "
            "to production node images you flash onto real hardware.",
            f"New here? Read the getting-started guide: {README_GETTING_STARTED}",
            "",
        ]
        for i, (_cid, label, desc) in enumerate(WELCOME_CHOICES, 1):
            out.append(f"  {i}. {label}")
            out.append(f"     {desc}")
        out.append("")
        out.append("(Enter = Start building — the default)")
        out.append(f"{LOAD_COMMAND} PATH opens a saved configuration — one image or a "
                   "worklist, as Save config wrote it — and walks it.")
        return out

    def prompt(self, j: "Journey") -> str:  # noqa: ARG002
        return "welcome> "

    def feed(self, j: "Journey", line: str) -> None:
        verb, _, arg = line.partition(" ")
        if verb.lower() == LOAD_COMMAND:
            why = j.load_config(arg)
            if why:                 # a refusal; a load leaves its own message on status
                j.status = why
            return
        choice = "build" if line == "" else _pick_id(WELCOME_CHOICES, line)
        if choice is None:
            j.status = f"unrecognised choice: {line!r} (a NUMBER picks; q quits)"
            return
        # the GUI welcome page raises the SAME transient flag its localmesh card
        # raises on ModePage — never persisted into cfg (cfg.mode stays an image
        # mode); ModePage re-derives it on its own commit.
        j.flags["localmesh_selected"] = (choice == "localmesh")
        target = WELCOME_TARGET[choice]
        if target == "sessions":
            # the sessions review is owned by the face (plain loop / urwid
            # widget, both already exist) — the journey only asks for it.
            j.effect = "sessions"
            return
        j.goto(target)


class ModeScreen:
    """The journey-ordered menu of choices (#67) — gui/pages/mode.py's twin."""

    slug = "mode"
    title = "What do you want to build?"

    def enter(self, j: "Journey") -> None:  # noqa: ARG002
        return None

    def lines(self, j: "Journey") -> list[str]:
        out = ["Pick one. Three of these build an image; the rest are side-flows "
               "(no image build)."]
        out.append("")
        for i, (mid, label, desc) in enumerate(MODE_CHOICES, 1):
            marker = "*" if j.cfg.mode == mid else " "
            out.append(f" {marker}{i:2d}. {label}")
            out.append(f"      {desc}")
        out.append("")
        keep = mode_enter_choice(j.cfg)
        out.append(f"(Enter = {_mode_titles()[keep]} — " + (
            "the default, by id; * marks the loaded config's mode)"
            if keep == MODE_DEFAULT_CHOICE else
            "keeps the loaded config's mode, marked *; a NUMBER picks another)"))
        return out

    def prompt(self, j: "Journey") -> str:
        # What Enter takes is said HERE as well as under the cards: the ten cards are
        # taller than an 80x24 terminal, so the hint line under them (and the * of the
        # last rows) is below the fold there. The prompt is on screen at every size, on
        # both faces.
        return f"mode (Enter={_mode_titles()[mode_enter_choice(j.cfg)]})> "

    def feed(self, j: "Journey", line: str) -> None:
        mid = mode_enter_choice(j.cfg) if line == "" else _pick_id(MODE_CHOICES, line)
        if mid is None:
            j.status = f"unrecognised choice: {line!r} (a NUMBER picks; q quits)"
            return
        j.commit_mode(mid)


class PendingSideFlow:
    """A side-flow the TUI does not host yet — honest stub, back to the menu."""

    def __init__(self, slug: str, title: str):
        self.slug = slug
        self.title = title

    def enter(self, j: "Journey") -> None:  # noqa: ARG002
        return None

    def lines(self, j: "Journey") -> list[str]:  # noqa: ARG002
        return [f"The {self.title} flow is not yet ported to the TUI — run it "
                "from the GUI (python -m hugmesh_studio).",
                "", "(Enter returns to the menu of choices)"]

    def prompt(self, j: "Journey") -> str:  # noqa: ARG002
        return f"{self.slug}> "

    def feed(self, j: "Journey", line: str) -> None:  # noqa: ARG002
        j.goto("mode")


class PendingStep:
    """A wizard step not ported yet: keeps the config's defaults and continues."""

    def __init__(self, slug: str, title: str):
        self.slug = slug
        self.title = title

    def enter(self, j: "Journey") -> None:  # noqa: ARG002
        return None

    def lines(self, j: "Journey") -> list[str]:  # noqa: ARG002
        return [PENDING_NOTE]

    def prompt(self, j: "Journey") -> str:  # noqa: ARG002
        return f"{self.slug} (Enter=continue)> "

    def feed(self, j: "Journey", line: str) -> None:  # noqa: ARG002
        j.advance()


class KeyZipPendingStep(PendingStep):
    """The key-zip step is GUI-only, but whether local login is offered on this host is
    not: show the same one-line reason the GUI and the command line show."""

    def lines(self, j: "Journey") -> list[str]:
        from ..core import local_login_agent
        out = super().lines(j)
        reason = local_login_agent.local_login_unavailable_reason()
        if reason:
            out += ["", reason]
        return out


class IdpScreen:
    """The mesh-node identity-provider step — Casdoor is pickable; the external
    providers need issuer/client-id plumbing the TUI has not ported, so they are
    LISTED but refused with the reason (the do-nothing-control rule, not a dead end)."""

    slug = "idp"
    title = "Identity provider (mesh nodes)"

    def enter(self, j: "Journey") -> None:  # noqa: ARG002
        return None

    def lines(self, j: "Journey") -> list[str]:
        out = ["Which identity provider will this mesh's nodes trust?",
               "(This is the default every domain inherits; a domain can choose its "
               "own in section 1, Identity, of the Domain services step.)", ""]
        for i, idp in enumerate(IDP_CHOICES, 1):
            marker = "*" if j.cfg.idp == idp else " "
            out.append(f" {marker}{i}. {IDP_LABELS[idp]}")
        out.append("")
        out.append("External providers (issuer/client-id entry) are not yet "
                   "ported to the TUI — pick them in the GUI. Enter keeps "
                   f"{IDP_LABELS[j.cfg.idp]!r}.")
        return out

    def prompt(self, j: "Journey") -> str:  # noqa: ARG002
        return "idp> "

    def feed(self, j: "Journey", line: str) -> None:
        if line == "":
            j.advance()
            return
        idx = _index(line, len(IDP_CHOICES))
        if idx is None:
            j.status = f"unrecognised choice: {line!r} (a NUMBER picks; q quits)"
            return
        idp = IDP_CHOICES[idx]
        if idp != "casdoor":
            # honest refusal, state unchanged — never a silently ineffective pick
            j.status = (f"{IDP_LABELS[idp]} needs issuer/client-id entry that is "
                        "not yet ported to the TUI — configure it in the GUI "
                        f"(kept: {IDP_LABELS[j.cfg.idp]}).")
            return
        j.cfg.idp = "casdoor"
        j.advance()


#: TUI edit vocabulary for the secrets-store step: command letter -> cfg field.
#: One entry per VAULT_FIELDS member, in order — the GUI/TUI parity test pins the
#: two faces edit exactly the same fields. 'x' is the EXTERNAL address (#335); the
#: base CA list is edited by 'c'/'r', which are NOT here because they are not
#: cfg scalar fields and this dict's whole job is to stay == VAULT_FIELDS.
#: 'm' (KV mount) and 'p' (base path) were REMOVED with their fields and flags
#: (#285, decision 22 on #347): the mount and the literal hugmesh/<service> read
#: prefix are both pinned by the shipped ClusterSecretStore and its ExternalSecrets.
VAULT_COMMANDS = {"a": "vault_addr", "x": "vault_external_addr"}
assert tuple(VAULT_COMMANDS.values()) == VAULT_FIELDS


class VaultScreen:
    """The mesh SECRETS-STORE step (issue #224, extended by #335) — the TUI twin of
    gui/pages/vault.py.

    Edits the SAME ``cfg.vault_*`` fields through the SAME fail-closed predicate
    (``config.vault_field_error``), so what this face accepts is exactly what the
    argv accepts, and the SAME base CA list (``cfg.base_ca_certs``) through the same
    ``config.ca_cert_error``. Every edit is validated BEFORE it is committed and a
    refusal is an inline status line (never a dead end, never a silently ineffective
    command); clearing the internal address clears the external address with it — the
    byte-identity rule the GUI's validatePage applies. Dropping a certificate clears
    every domain that pointed at it, exactly as the GUI does. Enter keeps the current
    values and continues. The KV-mount / base-path commands are gone with their fields
    (#285, decision 22): the mount and the read prefix are both pinned cluster-side.

    The GUI picks certificates through a file dialog; here the operator types a path,
    which is the only difference between the two faces on this step."""

    slug = "vault"
    title = "Secrets store (HashiCorp Vault, mesh nodes)"

    def enter(self, j: "Journey") -> None:  # noqa: ARG002
        return None

    @staticmethod
    def _certificate_lines(cfg) -> list[str]:
        out = ["  base CA certificates:"]
        if cfg.base_ca_certs:
            for i, path in enumerate(cfg.base_ca_certs, 1):
                out.append(f"    {i}. {os.path.basename(path)} — "
                           f"{describe_ca_cert(path)}")
        else:
            out.append("    (none)")
        return out

    def _cloud_lines(self, cfg) -> list[str]:
        """A Mesh desktop client (#588): the certificate list only. It is baked into
        the image's trust store on x86 / rpi5; a client takes no Vault address."""
        bakes = (cfg.platform or "x86") in TRUST_CA_PLATFORMS
        out = ["The certificate authorities this client image must trust.", ""]
        out += self._certificate_lines(cfg)
        out += [
            "",
            "commands:",
            "  c PATH      add a CA certificate (a PEM file; it is parsed before it "
            "is added)",
            "  r NUMBER    remove that certificate",
            "  Enter       keep these and continue",
            "",
        ]
        if bakes:
            out.append(
                "BAKED INTO THE IMAGE: every file on this list goes to the builder as "
                "--trust-ca, is copied to /usr/local/share/ca-certificates and added "
                "to the image's CA bundle, so this client trusts it from its first "
                "boot, with or without a KEYS stick. Certificates in the KEYS stick's "
                "certs/ folder are still imported at first boot as well.")
        else:
            out.append(
                "This board's builder cannot bake a CA certificate into its image yet "
                "(only the x86 and Raspberry Pi builders can), so for this build the "
                "list is recorded and nothing more. Put the certificates in the KEYS "
                "stick's certs/ folder: keys-provision imports them at first boot.")
        out.append(
            "A client takes no Vault address: fetching cluster secrets is a node's "
            "job, and the builder drops --vault-addr on a client role.")
        return out

    def lines(self, j: "Journey") -> list[str]:
        cfg = j.cfg
        if cfg.mode == "cloud":
            return self._cloud_lines(cfg)
        out = ["Where this mesh's nodes fetch cluster secrets from at first boot.",
               "Empty address = no flag; the builder bakes nothing unless brand.conf "
               "sets VAULT_ADDR (then secrets come off the KEYS stick).",
               ""]
        if cfg.vault_addr:
            out += [f"  internal   {cfg.vault_addr}",
                    f"  external   {cfg.vault_external_addr or '(none — no such line in vault.conf)'}",
                    "  reads      secret/ + the literal hugmesh/<service> prefix "
                    "(fixed by design — not a setting)",
                    "",
                    "  Every x86/rpi5 node in the worklist bakes these into "
                    "/etc/hugmesh/vault.conf. The INTERNAL address is what enables "
                    "first-boot ESO seeding; the EXTERNAL address is baked with no "
                    "reader at all — it is for operators and out-of-cluster tooling, "
                    "and a node boots identically without it. WHERE the cluster reads "
                    "is not a choice: the mount is pinned in the shipped "
                    "ClusterSecretStore, which ArgoCD re-applies from git on every "
                    "reconcile, and the ExternalSecrets read the literal "
                    "hugmesh/<service> prefix. Both are baked into vault.conf as "
                    "derived facts, with the base path set to the brand slug because "
                    "that is the WRITER side — for a non-hugmesh brand the two sides "
                    "disagree, which pre-dates this change.",
                    ""]
        else:
            out += ["  internal   (none — no flag emitted; brand.conf VAULT_ADDR or "
                    "offline KEYS-stick delivery)", ""]
        out += ["  base CA certificates:"]
        if cfg.base_ca_certs:
            for i, path in enumerate(cfg.base_ca_certs, 1):
                out.append(f"    {i}. {os.path.basename(path)} — "
                           f"{describe_ca_cert(path)}")
            picked = {d: c for d, c in (cfg.domain_ca or {}).items() if c}
            out.append(f"    chosen by {len(picked)} domain(s) on the Domains step"
                       if picked else
                       "    no domain has picked one yet (Domains step, "
                       "'b NUMBER CERT' command)")
        else:
            out.append("    (none)")
        out += [
            "",
            "commands:",
            "  a URL|-     INTERNAL Vault address, as reached from inside the mesh "
            "(https://…; - clears it and everything below it)",
            "  x URL|-     EXTERNAL address for the same Vault (https://…; must "
            "differ from the internal one)",
            "  c PATH      add a base CA certificate (a PEM file; it is parsed "
            "before it is added)",
            "  r NUMBER    remove that certificate (and clear every domain that "
            "picked it)",
            "  Enter       keep these and continue",
            "",
            "The Vault token and unseal key are never entered here: put them on the "
            "KEYS stick (vault/token, vault/unseal-key). A .vault block in the "
            "stick's provision.json overrides this step. There are no KV-mount or "
            "base-path commands: the mount and the literal hugmesh/<service> read "
            "prefix are both pinned by the shipped ClusterSecretStore, so those two "
            "fields and their build flags were removed (#285).",
            "In a mesh flow the base CA list is RECORDED ONLY: no node build reads it "
            "and no manifest carries the per-domain choice, so nothing here copies a "
            "PEM onto a node or into its trust store. It records which authority each "
            "domain is meant to chain to. (A Mesh desktop client build bakes the list "
            "into its image instead.)",
        ]
        return out

    def prompt(self, j: "Journey") -> str:  # noqa: ARG002
        return "vault> "

    def feed(self, j: "Journey", line: str) -> None:
        if line == "":
            j.advance()
            return
        cmd, _, arg = line.partition(" ")
        cmd = cmd.strip().lower()
        arg = arg.strip()
        cfg = j.cfg
        if cmd in ("c", "r"):
            self._feed_certificate(j, cmd, arg)
            return
        if cfg.mode == "cloud" and cmd in VAULT_COMMANDS:
            j.status = ("a desktop client takes no Vault address (the builder drops "
                        "--vault-addr on a client role); c/r edit the CA list")
            return
        field = VAULT_COMMANDS.get(cmd)
        if field is None:
            j.status = (f"unrecognised command: {line!r} (a/x set a value, "
                        "c/r edit the base CA list, Enter continues, q quits)")
            return
        if not arg:
            j.status = f"{cmd} needs a value (or - to clear)"
            return
        new = {f: getattr(cfg, f) for f in VAULT_FIELDS}
        new[field] = "" if arg == "-" else arg
        if field == "vault_addr" and not new["vault_addr"]:
            # clearing the internal address clears the residue with it (byte-identity)
            new["vault_external_addr"] = ""
        err = vault_field_error(new["vault_addr"], new["vault_external_addr"])
        if err:
            # honest refusal, state unchanged — the same sentence the GUI shows
            j.status = f"refused: {err}"
            return
        for f, v in new.items():
            setattr(cfg, f, v)

    @staticmethod
    def _feed_certificate(j: "Journey", cmd: str, arg: str) -> None:
        """The base CA list half of feed(): 'c PATH' adds, 'r NUMBER' removes. Same
        predicate as the GUI picker (``config.ca_cert_error``), same refusal
        sentence, and the same repair on removal — every domain that had picked the
        dropped certificate is cleared, so ``domain_ca_error``'s rule stays
        unreachable through this face too rather than merely enforced at emission."""
        cfg = j.cfg
        if cmd == "c":
            if not arg:
                j.status = "c needs the path of a PEM certificate file"
                return
            # Explorer's "Copy as path" quotes come off first (native Windows only):
            # abspath() of the quoted text was a path that cannot exist
            path = os.path.abspath(os.path.expanduser(
                platform_info.unquote_pasted_path(arg)))
            if path in cfg.base_ca_certs:
                j.status = f"already listed: {os.path.basename(path)}"
                return
            err = ca_cert_error(path)
            if err:
                j.status = f"refused: {err}"
                return
            cfg.base_ca_certs = [*cfg.base_ca_certs, path]
            j.status = f"added {os.path.basename(path)} — {describe_ca_cert(path)}"
            return
        try:
            n = int(arg)
        except ValueError:
            n = 0
        if not 1 <= n <= len(cfg.base_ca_certs):
            j.status = f"no such certificate row: {arg!r}"
            return
        gone = cfg.base_ca_certs[n - 1]
        cfg.base_ca_certs = [p for i, p in enumerate(cfg.base_ca_certs) if i != n - 1]
        orphaned = sorted(d for d, c in (cfg.domain_ca or {}).items() if c == gone)
        if orphaned:
            cfg.domain_ca = {d: c for d, c in cfg.domain_ca.items() if c != gone}
        j.status = (f"removed {os.path.basename(gone)}"
                    + (f"; cleared it from {', '.join(orphaned)}" if orphaned else ""))


class RoleScreen:
    """The single-image step (standalone/cloud; mesh uses the worklist): the target
    DEVICE, then the image type it runs — the TUI twin of gui/pages/role.py's
    arch -> family -> device browser and its derived image-type list.

    The role list is never the whole mode catalog: it is ``device_catalog.roles_for``
    for the chosen device, exactly what RolePage shows. ``d`` opens the browse —
    architecture, then family, then device — over EVERY catalog row, the refused ones
    included: each row is numbered and labelled by ``device_catalog.device_row`` (the
    words the GUI's Status column and ``--list-devices`` print), and picking a refused
    row prints its refusal and writes nothing. Enter on the type list keeps the shown
    device and type and commits both: role, platform and board together, from
    ``config_axes`` — so a stale role can never pair with another device's builder."""

    slug = "role"
    title = "Target machine & image type"
    #: the browse levels, in order; "roles" is the type list the step opens on
    VIEWS = ("roles", "arch", "family", "device")
    BROWSE_KEY = "d"
    BACK_KEY = "b"

    def __init__(self):
        self.view = "roles"
        self.device: str | None = None
        self.arch: str | None = None
        self.family: str | None = None
        self._committed: str | None = None   # the exact device the last commit chose

    # ── device resolution (RolePage.initializePage, mirrored) ──────────────────────
    def _resolve_device(self, j: "Journey") -> str:
        c = j.cfg
        mode = c.mode if c.mode in ROLE_CHOICES else "standalone"
        role_plats = next((plats for r, plats, _l in ROLE_CHOICES[mode]
                           if r == c.role), ())
        if role_plats:
            machine = c.platform if c.platform in role_plats else role_plats[0]
        else:
            machine = next((p for _r, plats, _l in ROLE_CHOICES[mode] for p in plats),
                           "x86")
        try:
            did = device_catalog.device_for_axes(
                machine, c.board if c.platform == machine else "")
        except ValueError:      # a stale/foreign board: the platform's own default
            did = device_catalog.default_device_for_platform(machine)
        # an experimental alias this step committed (the Pi 400 shares the Pi 4's
        # axes) comes back as itself, so its label and caveat survive Back.
        last = self._committed
        if last is not None and last != did and device_catalog.selectable(last):
            cat = device_catalog.load_catalog()
            ldev, ddev = cat.device(last), cat.device(did)
            if (ldev.builder_platform == ddev.builder_platform
                    and ldev.builder_board == ddev.builder_board):
                did = last
        return did

    def enter(self, j: "Journey") -> None:
        self.view = "roles"
        self.arch = self.family = None
        self.device = self._resolve_device(j)

    @staticmethod
    def _mode(j: "Journey") -> str:
        return j.cfg.mode if j.cfg.mode in ROLE_CHOICES else "standalone"

    def _choices(self, j: "Journey") -> tuple[tuple[str, str], ...]:
        if self.device is None:
            return ()
        return device_catalog.roles_for(self.device, self._mode(j))

    def _shown_role(self, j: "Journey") -> str | None:
        """The type Enter commits: the config's role when this device offers it, else
        the device's first (RolePage._populate_roles' preference rule)."""
        ids = [r for r, _l in self._choices(j)]
        if not ids:
            return None
        return j.cfg.role if j.cfg.role in ids else ids[0]

    # ── rendering ─────────────────────────────────────────────────────────────────
    @staticmethod
    def row_lines(row, number: int | None = None, current: bool = False) -> list[str]:
        """One device row — ``device_catalog.row_text_lines``, the same lines
        ``--list-devices`` prints for it."""
        return device_catalog.row_text_lines(row, number, current)

    def _browse(self, j: "Journey"):
        return device_catalog.browse(self._mode(j))

    def _families(self, j: "Journey"):
        return next((fams for arch, fams in self._browse(j) if arch.id == self.arch), [])

    def _rows(self, j: "Journey"):
        return next((rows for fam, rows in self._families(j) if fam.id == self.family),
                    [])

    def lines(self, j: "Journey") -> list[str]:
        mode = self._mode(j)
        if self.view == "arch":
            out = [f"Pick the architecture ({mode} images). "
                   f"{self.BACK_KEY} = back to the image types.", ""]
            for i, (arch, fams) in enumerate(self._browse(j), 1):
                rows = [r for _f, rs in fams for r in rs]
                ok = sum(1 for r in rows if r.pickable)
                out.append(f"  {i:2d}. {arch.label} — {_count(len(rows), 'device')}, "
                           f"{ok} buildable as a {mode} image")
            return out
        if self.view == "family":
            cat = device_catalog.load_catalog()
            arch = next(a for a in cat.archs if a.id == self.arch)
            out = [f"{arch.label}: pick the family. {self.BACK_KEY} = back.", ""]
            for i, (fam, rows) in enumerate(self._families(j), 1):
                out.append(f"  {i:2d}. {device_catalog.family_heading(fam.id)} "
                           f"({_count(len(rows), 'device')})")
            return out
        if self.view == "device":
            out = [f"{device_catalog.family_heading(self.family)}: pick the device. "
                   f"{self.BACK_KEY} = back.",
                   "Rows marked NOT BUILDABLE, or with no image on this path, are "
                   "listed with the reason and cannot be picked.", ""]
            for i, row in enumerate(self._rows(j), 1):
                out += self.row_lines(row, i, current=(row.id == self.device))
            return out
        # the type list
        out: list[str] = []
        if self.device is not None:
            row = device_catalog.device_row(self.device, mode)
            out.append("Target device:")
            out += self.row_lines(row)
            out.append("")
        out.append(f"({self.BROWSE_KEY} = browse every device: architecture, then "
                   f"family, then device)")
        out.append("")
        choices = self._choices(j)
        if not choices:
            out.append("This device has no image on this path — "
                       f"type {self.BROWSE_KEY} to pick another.")
            return out
        out.append("Pick the image type.")
        shown = self._shown_role(j)
        for i, (role, label) in enumerate(choices, 1):
            marker = "*" if role == shown else " "
            out.append(f" {marker}{i:2d}. {label}")
        out.append("")
        out.append(f"(Enter keeps {shown!r})")
        return out

    def prompt(self, j: "Journey") -> str:  # noqa: ARG002
        return {"roles": "role> ", "arch": "arch> ", "family": "family> ",
                "device": "device> "}[self.view]

    # ── input ─────────────────────────────────────────────────────────────────────
    def _back(self) -> None:
        self.view = {"device": "family", "family": "arch", "arch": "roles"}.get(
            self.view, "roles")

    def pick_device(self, j: "Journey", device_id: str) -> bool:
        """Choose ``device_id`` as the target (the browse's final pick). A refused row
        — UNSUPPORTED, or no image type on this path — prints its refusal and changes
        nothing. Returns whether the device was taken."""
        row = device_catalog.device_row(device_id, self._mode(j))
        if not row.pickable:
            j.status = f"refused: {row.refusal}"
            return False
        self.device = device_id
        self.view = "roles"
        j.status = f"device: {row.label} ({row.board_axis})"
        return True

    def feed(self, j: "Journey", line: str) -> None:
        if self.view != "roles":
            if line == "" or line.lower() == self.BACK_KEY:
                self._back()
                return
            if self.view == "arch":
                browse = self._browse(j)
                idx = _index(line, len(browse))
                if idx is None:
                    j.status = f"unrecognised choice: {line!r} (a NUMBER picks)"
                    return
                self.arch = browse[idx][0].id
                self.view = "family"
                return
            if self.view == "family":
                fams = self._families(j)
                idx = _index(line, len(fams))
                if idx is None:
                    j.status = f"unrecognised choice: {line!r} (a NUMBER picks)"
                    return
                self.family = fams[idx][0].id
                self.view = "device"
                return
            rows = self._rows(j)
            idx = _index(line, len(rows))
            if idx is None:
                j.status = f"unrecognised choice: {line!r} (a NUMBER picks)"
                return
            self.pick_device(j, rows[idx].id)
            return
        if line.lower() == self.BROWSE_KEY:
            self.view = "arch"
            return
        choices = self._choices(j)
        if self.device is None or not choices:
            row = (device_catalog.device_row(self.device, self._mode(j))
                   if self.device is not None else None)
            j.status = ((f"refused: {row.refusal}" if row is not None and row.refusal
                         else "refused: no device is chosen")
                        + f" — type {self.BROWSE_KEY} to pick another device")
            return
        if line != "":
            idx = _index(line, len(choices))
            if idx is None:
                j.status = (f"unrecognised choice: {line!r} (a NUMBER picks, "
                            f"{self.BROWSE_KEY} browses devices)")
                return
            role = choices[idx][0]
        else:
            role = self._shown_role(j)
        axes = device_catalog.config_axes(self.device)
        j.cfg.role = role
        j.cfg.platform = axes["platform"]
        j.cfg.board = axes["board"]
        self._committed = self.device
        # the ModePage/RolePage bundle_source rule: back to Default (#521), which
        # bundles the source on a standalone image except the unaffiliated role.
        if j.cfg.mode == "standalone":
            j.cfg.bundle_source = ""
        j.advance()


class WorklistScreen:
    """The mesh worklist: role x platform toggles. Honours the localcloud
    restriction hook (#65): when :attr:`Journey.worklist_role_allow` is set, ONLY
    the allow-set's role rows are offered — and because collection reads the same
    restricted row list, a disallowed row can never be collected either (the
    GUI enforces this in three places because its search filter is
    presentation-only; the TUI's single row source needs exactly one).

    ``title`` mirrors gui/pages/worklist.py's ``WorklistPage.setTitle`` verbatim:
    the two are the same step (the role x platform picker) on two front ends, so
    the step has one name. It was born misnamed rather than drifting — f5da52b4,
    the commit that added this screen, wrote "Mesh worklist" here while
    worklist.py already read "Choose the images to build", and nothing compared
    the two, so the Studio has named this step two ways for as long as the TUI
    has existed. test_tui_gui_parity.py compares them now. Note the GUI's own
    "Mesh worklist" is a DIFFERENT widget — the Review page's section header
    (build.py) — and stays as it is."""

    slug = "worklist"
    title = "Choose the images to build"

    def __init__(self):
        self._rows: list[tuple[str, str, str]] = []   # (role, platform, label)
        self._checked: set[int] = set()
        # row index -> the board RAM (GB) typed with `ram N GB` (the GUI's RAM column)
        self._ram: dict[int, str] = {}
        # row index -> (account name, roles) typed with `who N NAME [ROLE ...]`: the person
        # who uses a checked desktop row (the GUI's who-uses-it popup and people table)
        self._people: dict[int, tuple[str, list[str]]] = {}

    def enter(self, j: "Journey") -> None:
        allow = j.worklist_role_allow
        self._rows = [
            (role, platform, label)
            for role, platforms, label in ROLE_CHOICES["mesh"]
            if allow is None or role in allow
            for platform in platforms
        ]
        self._checked = {i for i, (role, _p, _l) in enumerate(self._rows)
                         if j.worklist is not None
                         and any(e.role == role and e.platform == _p
                                 for e in j.worklist.entries)}
        prior = ({e.id: e for e in j.worklist.entries} if j.worklist is not None else {})
        self._ram = {i: prior[entry_id(r, p)].ram_gb
                     for i, (r, p, _l) in enumerate(self._rows)
                     if entry_id(r, p) in prior and prior[entry_id(r, p)].ram_gb}
        # a desktop row staying checked keeps the person it was given (a loaded config's, or
        # an earlier pass through this screen)
        self._people = {}
        for i, (r, p, _l) in enumerate(self._rows):
            kept = prior.get(entry_id(r, p))
            if i in self._checked and takes_person(r) and kept is not None and kept.desktop_user:
                self._people[i] = (kept.desktop_user, list(kept.desktop_user_roles))

    def lines(self, j: "Journey") -> list[str]:
        out = ["Pick every image this mesh build produces (a NUMBER toggles):", ""]
        if j.worklist_role_allow is not None:
            out.insert(0, "Abbreviated flow: only the laptop and cluster-node "
                          "image types are offered (create nodes for local "
                          "cloud).")
        for i, (role, platform, label) in enumerate(self._rows, 1):
            mark = "x" if (i - 1) in self._checked else " "
            ram = self._ram.get(i - 1, "")
            out.append(f" [{mark}] {i:2d}. {role}.{platform} — {label}"
                       + (f"  [RAM {ram} GB]" if ram else "") + self._who_text(i - 1))
        out.append("")
        out.append("(Enter = continue with the checked rows. `ram N GB` sets row N's "
                   "board RAM — Raspberry Pi / Orange Pi node rows; omnibus needs "
                   f"{role_vocab.min_ram_gb('omnibus')} or more, backend "
                   f"{role_vocab.min_ram_gb('backend')}; `ram N -` clears it)")
        if any(takes_person(role) for role, _p, _l in self._rows):
            out.append("(A checked desktop is a person's device and needs its user named: "
                       "`who N NAME [ROLE ...]` makes the account on the mesh's internal "
                       "domain; `who N -` clears it)")
            out.append(f"(ROLE: one tier of {'|'.join(PERSON_ROLE_CHOICES)} — user when "
                       f"none is given — and any grants of {'|'.join(USER_GRANT_CHOICES)})")
        return out

    def _who_text(self, idx: int) -> str:
        """The person column of a checked desktop row: who uses it, or that nobody is named
        yet (the GUI's people table, with its "double-click to set the user" placeholder)."""
        role, _platform, _label = self._rows[idx]
        if idx not in self._checked or not takes_person(role):
            return ""
        if idx not in self._people:
            return f"  [user not named: who {idx + 1} NAME]"
        user, roles = self._people[idx]
        return f"  [used by {user} ({', '.join(roles)})]"

    def prompt(self, j: "Journey") -> str:  # noqa: ARG002
        return "worklist> "

    def _feed_ram(self, j: "Journey", line: str) -> None:
        parts = line.split()
        idx = _index(parts[1], len(self._rows)) if len(parts) == 3 else None
        if idx is None:
            j.status = "usage: ram N GB (row N's board RAM), or ram N - to clear it"
            return
        role, platform, _label = self._rows[idx]
        if not takes_ram(role, platform):
            j.status = f"row {idx + 1} ({role}.{platform}) takes no board RAM"
            return
        value = "" if parts[2] == "-" else parts[2]
        why = ram_problem(role, platform, value) if value else ""
        if why:
            j.status = f"refused: {why}"
            return
        if value:
            self._ram[idx] = value
        else:
            self._ram.pop(idx, None)
        j.status = f"row {idx + 1} {role}.{platform}: RAM {value + ' GB' if value else 'not stated'}"

    def _feed_who(self, j: "Journey", line: str) -> None:
        """``who N NAME [ROLE ...]``: the window's who-uses-it popup as a command. The
        name is the allowlist every other surface uses (core.validate), the roles the
        popup's vocabulary: ONE tier plus any grants, ``user`` when no tier is named."""
        words = line.split()
        idx = _index(words[1], len(self._rows)) if len(words) >= 3 else None
        if idx is None or (words[2] == "-" and len(words) > 3):
            j.status = ("usage: who N NAME [ROLE ...] (the person who uses desktop row N), "
                        "or who N - to clear it")
            return
        role, platform, _label = self._rows[idx]
        if not takes_person(role):
            j.status = f"row {idx + 1} ({role}.{platform}) is a cluster node: it has no person"
            return
        if idx not in self._checked:
            j.status = f"row {idx + 1} ({role}.{platform}) is not checked: type {idx + 1} first"
            return
        if words[2] == "-":
            self._people.pop(idx, None)
            j.status = f"row {idx + 1} {role}.{platform}: no user named"
            return
        try:
            validate_username(words[2])
        except ValueError:
            j.status = f"refused: {words[2]!r} is not an account name — {USERNAME_RULE}"
            return
        try:
            roles = _person_roles(words[3:])
        except ValueError as exc:
            j.status = f"refused: {exc}"
            return
        self._people[idx] = (words[2], roles)
        j.status = f"row {idx + 1} {role}.{platform}: used by {words[2]} ({', '.join(roles)})"

    def feed(self, j: "Journey", line: str) -> None:
        if line.startswith("ram ") or line == "ram":
            self._feed_ram(j, line)
            return
        if line.startswith("who ") or line == "who":
            self._feed_who(j, line)
            return
        if line == "":
            if not self._checked:
                j.status = "pick at least one row first (a NUMBER toggles)"
                return
            # the person rule, inline (the window's isComplete twin, which keeps Next
            # disabled): a checked desktop names who uses it — the account and the image's
            # --person-role both come from the name.
            for i in sorted(self._checked):
                role, _platform, _label = self._rows[i]
                why = person_problem(role, self._people.get(i, ("", []))[0])
                if why:
                    j.status = f"row {i + 1}: {why} — type `who {i + 1} NAME`"
                    return
            # the RAM rule, inline (the GUI's ram_error twin): an omnibus row on a Pi /
            # Orange Pi must say how much RAM its board has — the builder refuses it.
            for i in sorted(self._checked):
                role, platform, _label = self._rows[i]
                why = ram_problem(role, platform, self._ram.get(i, ""))
                if why:
                    floor = role_vocab.min_ram_gb(role) or 8
                    j.status = f"row {i + 1}: {why} — type `ram {i + 1} {floor}` (or more)"
                    return
            # a row staying checked KEEPS everything it carries (#383): the System
            # step's hostname (issue #229), and board / flavor / desktop / encrypt_root
            # / package deltas / infra_services / the desktop person — the GUI
            # WorklistPage's keep-prior-state rule. Copying the loaded entry whole
            # (rather than naming three fields) means a field added to WorklistEntry
            # later cannot be silently dropped by a pass through this screen.
            prior = ({e.id: e for e in j.worklist.entries}
                     if j.worklist is not None else {})
            entries = []
            for i, (role, platform, _label) in enumerate(self._rows):
                if i not in self._checked:
                    continue
                keep = prior.get(entry_id(role, platform))
                entry = (copy.deepcopy(keep) if keep is not None
                         else WorklistEntry(role=role, platform=platform))
                entry.ram_gb = self._ram.get(i, "")
                if takes_person(role):
                    # rebuilt through the constructor, which derives the tier from the set
                    # (WorklistEntry.desktop_user_role: do not assign it afterwards)
                    user, roles = self._people[i]
                    entry = dataclasses.replace(entry, desktop_user=user,
                                                desktop_user_roles=list(roles),
                                                desktop_user_role="")
                entries.append(entry)
            j.worklist = WorklistConfig(base=j.cfg, entries=entries)
            j.advance()
            return
        idx = _index(line, len(self._rows))
        if idx is None:
            j.status = f"no such row: {line!r}"
            return
        if idx in self._checked:
            self._checked.discard(idx)
            self._people.pop(idx, None)        # an unchecked row's person is forgotten
        else:
            self._checked.add(idx)


class SystemScreen:
    """The System identity step — its HOSTNAME half, PER IMAGE on a mesh worklist
    (issue #229): gui/pages/system.py's twin. One row per image the walk builds
    (the worklist's entries in mesh; the single image otherwise), each showing the
    explicit name it will bake and the role-derived name it takes when blank.
    ``N NAME`` names row N, ``N -`` blanks it, Enter continues. Names live on the
    worklist ENTRIES in mesh (``WorklistEntry.hostname``) and the base hostname is
    blanked on any edit, so one value can never ride onto every node again.

    Timezone and the default account are NOT ported here yet and the screen says so
    (the honesty rule) — both are mesh-wide on the base, which the issue accepts."""

    slug = "system"
    title = "System identity"

    def enter(self, j: "Journey") -> None:  # noqa: ARG002
        return None

    @staticmethod
    def _mesh_entries(j: "Journey") -> list:
        if j.cfg.mode == "mesh" and j.worklist is not None and j.worklist.entries:
            return list(j.worklist.entries)
        return []

    def _rows(self, j: "Journey") -> list[tuple[str, str, str]]:
        """``(image label, explicit hostname or "", role-derived hostname)`` per
        image. Derived per row with ITS OWN role/platform/board, never off the base —
        core.worklist.derived_hostname, the same call the GUI placeholders and the
        model's own collision check make, so no channel can show a name the others
        would not."""
        cfg = j.cfg
        entries = self._mesh_entries(j)
        if entries:
            return [(e.id, resolve_hostname(e, cfg.hostname),
                     derived_hostname(e, cfg.brand))
                    for e in entries]
        return [(f"{cfg.role}.{cfg.platform}", cfg.hostname, derive_hostname(cfg))]

    def lines(self, j: "Journey") -> list[str]:
        from . import model
        rows = self._rows(j)
        if len(rows) > 1:
            out = [f"Hostname — this worklist builds {len(rows)} images and each "
                   "bakes its own, so it is set per image:", ""]
        else:
            out = ["Hostname baked into the image:", ""]
        table = [[str(i), label, name or "(blank)", derived]
                 for i, (label, name, derived) in enumerate(rows, 1)]
        out += model.format_table(["#", "image", "hostname", "if blank"], table)
        out.append("")
        out.append("N NAME sets row N's hostname; N - blanks it (the role-derived "
                   "name in the last column).")
        out.append("Timezone and the default account are not yet ported to the TUI "
                   "— set them in the GUI if you need them. Enter continues.")
        return out

    def prompt(self, j: "Journey") -> str:  # noqa: ARG002
        return "system> "

    def _set(self, j: "Journey", idx: int, value: str) -> None:
        entries = self._mesh_entries(j)
        if entries:
            base = (j.cfg.hostname or "").strip()
            if base:
                # the base never names every node (issue #229) — but blanking it must
                # not silently RENAME the other rows, which were inheriting it: pin
                # the name each one was going to bake onto its entry, so Enter's
                # duplicate check names the collision instead of the names changing
                # under the operator (the GUI seeds its editors the same way).
                for i, e in enumerate(entries):
                    if i != idx and not e.hostname:
                        e.hostname = base
                j.cfg.hostname = ""
            entries[idx].hostname = value
        else:
            j.cfg.hostname = value

    def feed(self, j: "Journey", line: str) -> None:
        rows = self._rows(j)
        if line == "":
            entries = self._mesh_entries(j)
            dups = (duplicate_hostnames(entries, j.cfg.hostname, j.cfg.brand)
                    if entries else {})
            if dups:
                # the materialize() refusal, caught here where it can be fixed
                detail = "; ".join(f"{hn!r} on {', '.join(ids)}"
                                   for hn, ids in dups.items())
                j.status = (f"two images would bake the same hostname: {detail} — "
                            "give each its own (N NAME) or blank them (N -)")
                return
            j.advance()
            return
        num, _, value = line.partition(" ")
        idx = _index(num, len(rows))
        if idx is None:
            j.status = (f"no such row: {num!r} (N NAME sets a hostname; N - blanks "
                        "it; Enter continues)")
            return
        value = value.strip()
        if value == "-":
            value = ""
        if value:
            try:
                validate_domain_name(value)
            except ValueError:
                j.status = (f"{value!r} is not a valid hostname — lower-case letters, "
                            "digits, dots and hyphens, each label starting and "
                            "ending alphanumeric")
                return
            for i, (label, name, derived) in enumerate(rows):
                if i != idx and value == (name or derived):
                    j.status = (f"{value!r} is already {label}'s hostname — give "
                                "each image its own name")
                    return
        self._set(j, idx, value)
        j.status = (f"{rows[idx][0]} hostname: "
                    f"{value or '(blank — role-derived ' + rows[idx][2] + ')'}")


class YesNoStep:
    """One of the two ask-19/20 CHOICE screens: a y/N that sets a cfg flag.
    Enter KEEPS the current value (a localcloud import may already have set it)."""

    def __init__(self, slug: str, title: str, question: str, field: str):
        self.slug = slug
        self.title = title
        self.question = question
        self.field = field

    def enter(self, j: "Journey") -> None:  # noqa: ARG002
        return None

    def lines(self, j: "Journey") -> list[str]:
        current = "yes" if getattr(j.cfg, self.field) else "no"
        return [self.question, "", f"(Enter keeps the current answer: {current})"]

    def prompt(self, j: "Journey") -> str:
        return f"{self.slug} [y/n]> "

    def feed(self, j: "Journey", line: str) -> None:
        answer = line.strip().lower()
        if answer in ("y", "yes"):
            setattr(j.cfg, self.field, True)
        elif answer in ("n", "no"):
            setattr(j.cfg, self.field, False)
        elif answer != "":
            j.status = "answer y or n (Enter keeps the current answer)"
            return
        j.advance()


class UsersScreen:
    """The users table, read-only for now: the imported/configured accounts are
    VISIBLE (the #65 import lands here) — row editing is honestly deferred."""

    slug = "users"
    title = "User accounts"

    def enter(self, j: "Journey") -> None:  # noqa: ARG002
        return None

    def lines(self, j: "Journey") -> list[str]:
        from . import model
        out: list[str] = []
        if j.cfg.users:
            # roles: the FULL set (issue #228), primary first — the GUI RoleCell's
            # checked boxes, joined; a one-role account renders exactly as before.
            # the other sign-in handles (#1107): "google:<email> discord:<name>"
            headers = ["#", "username", "domain", "roles", "registration",
                       "other sign-ins"]
            rows = [[str(i), u.username, u.domain, ", ".join(u.roles),
                     u.registration or "-",
                     " ".join(f"{p}:{h}" for p, h in
                              (getattr(u, "signin_handles", None) or {}).items()) or "-"]
                    for i, u in enumerate(j.cfg.users, 1)]
            out += model.format_table(headers, rows)
            if any(getattr(u, "signin_handles", None) for u in j.cfg.users):
                out += ["", SIGNIN_HANDLES_NOT_APPLIED]
            for u in j.cfg.users:
                out += [w[:1].upper() + w[1:] + "." for w in user_signin_handle_warnings(u)]
        else:
            out.append("(no user accounts configured)")
        out.append("")
        out.append("Row editing is not yet ported to the TUI — edit accounts in "
                   "the GUI; these rows are saved with the config as-is.")
        return out

    def prompt(self, j: "Journey") -> str:  # noqa: ARG002
        return "users (Enter=continue)> "

    def feed(self, j: "Journey", line: str) -> None:  # noqa: ARG002
        j.advance()


class BrandingScreen:
    """Branding assets are pending; the SUPERBRAND step (#654, D8) is real: the
    drop-down with ``Create a new superbrand`` first and the design, opened with ``s``
    and offered where the window's Branding page offers it (a mesh; on an unaffiliated
    image it says why there is nothing to choose).

    The THEMES entry (``t``) is gone (2026-10-21, the operator: "the theme selection
    should be there instead of where it is now"): a domain's look is chosen in section
    3 (Look) of that domain's Brand settings on the Domain services step, and the mesh's
    own look in its own domain's section 3 — the window's Look tab, the same model."""

    slug = "branding"
    title = "Branding"

    def enter(self, j: "Journey") -> None:  # noqa: ARG002
        return None

    @staticmethod
    def _superbrand_offered(j: "Journey") -> bool:
        return getattr(j.cfg, "mode", "") == "mesh"

    def lines(self, j: "Journey") -> list[str]:
        out = ["Branding assets (logo/wallpaper/plymouth) are not yet ported "
               "to the TUI — configure them in the GUI if you need them.",
               ""]
        if self._superbrand_offered(j):
            sb = plain_words.term("superbrand")
            out += [f"  s. {sb.capitalize()} — which {sb} governs this mesh: "
                    f"‘Create a new {sb}’, or one you made before; design it",
                    ""]
        out += ["  The web sign-in look (themes, colours, header/footer) is chosen per "
                "domain: section 3 (Look) of each domain's Brand settings on the Domain "
                "services step; the mesh's own look is its own domain's.",
                "", "(Enter continues"
                + ("; s opens the Superbrand step)" if self._superbrand_offered(j)
                   else ")")]
        return out

    def prompt(self, j: "Journey") -> str:  # noqa: ARG002
        return "branding> "

    def feed(self, j: "Journey", line: str) -> None:
        verb = line.strip().lower()
        if verb == "s" and self._superbrand_offered(j):
            from .superbrand_step import SuperbrandScreen
            screen = SuperbrandScreen()
            screen.enter(j)
            j.open_overlay(screen)
            return
        j.advance()


#: What the command preview shows where a plaintext secret would ride the argv
#: (``--local-pass``, ``--luks-pass``, ``--user-password``, ``--root-password``): the
#: GUI's own preview channel prints them as typed, and a terminal's scrollback is no
#: place for that — the TUI keeps none of them on screen.
SECRET_SHOWN = "<password: typed at build time, never saved>"


def build_projection(j: "Journey") -> tuple[WorklistDriver, list[tuple[str, object]]]:
    """What the GUI's build would dispatch for this walk, without dispatching it:
    ``(driver, [(image id, its flat config), ...])``.

    The SAME projection the window's Build step and ``--print-commands`` make: a mesh's
    own worklist rows, else the one image wrapped as a one-row worklist (what the wizard
    commits at Build time), each through ``worklist.materialize()`` so the platform and
    role-class resolvers have run. The driver is a throwaway over the fleet preview's
    host (a native root builder: the bare command, no sudo, no docker wrapper) and is
    never run. ``materialize`` prints a one-shot resolver note to stderr, which a screen
    the terminal UI owns must not write to, so it is read here and dropped (the window's
    preview drops it too). Raises ValueError for a configuration that cannot be
    assembled (an unknown platform, two images with one hostname, ...)."""
    from .fleet import PREVIEW_HOST             # lazy: the Journey builds its screens the same way
    wl = j.worklist if (j.cfg.mode == "mesh" and j.worklist is not None) \
        else synthesize(j.cfg)
    drv = WorklistDriver(j.generator_dir, wl, host=PREVIEW_HOST, backend="native")
    with contextlib.redirect_stderr(io.StringIO()):
        images = [(entry.id, cfg) for entry, cfg in drv.materialize()]
    return drv, images


def _secrets_hidden(cfg):
    """A copy of ``cfg`` whose plaintext secrets (``config.SECRET_FIELDS``) read as
    :data:`SECRET_SHOWN`, so a command built from it says a flag is there without
    saying its value. The original is not touched."""
    shown = copy.copy(cfg)
    for name in SECRET_FIELDS:
        if isinstance(getattr(shown, name, None), str) and getattr(shown, name):
            setattr(shown, name, SECRET_SHOWN)
    return shown


class BuildScreen:
    """The end of the TUI walk: summary + save. The TUI does not RUN builds yet
    (launch/progress are the GUI's), and says so instead of pretending.

    It is the twin of the window's Review step in what that step TELLS: the gates the
    build will refuse over (the Domain services step's, the PKI LAN address, and the
    FieldScope ones ``BuildDriver.preflight`` raises — ``config.scope_violations``, per
    image), the notes that do not block, and — on ``c`` — the exact command each image
    will run, for a native root builder, with every secret hidden."""

    slug = "build"
    title = "Build"

    def __init__(self) -> None:
        self._show_command = False

    def enter(self, j: "Journey") -> None:  # noqa: ARG002
        self._show_command = False

    def lines(self, j: "Journey") -> list[str]:
        cfg = j.cfg
        out = ["Configured:", f"  mode      {cfg.mode}"]
        if cfg.mode == "mesh" and j.worklist is not None:
            ids = ", ".join(e.id for e in j.worklist.entries)
            out.append(f"  worklist  {len(j.worklist.entries)} image(s): {ids}")
        else:
            out.append(f"  role      {cfg.role} ({cfg.platform})")
        if cfg.mode == "mesh":
            out.append(f"  superdomain  {cfg.effective_superdomain()}")
            if cfg.cluster_domain:
                out.append(f"  apex domain  {cfg.cluster_domain}")
            own = cfg.own_idp_domains()
            out.append(f"  domains   {len(cfg.domains)}"
                       + (f" (own Casdoor: {', '.join(own)})" if own else ""))
            out.append(f"  users     {len(cfg.users)}")
        themed = "customized" if cfg.login_theme_css() else "shipped defaults"
        out.append(f"  themes    {themed}")
        if getattr(cfg, "qemu_device_tests", False):
            # armed by the QEMU screen's build-first arm (#638) — the GUI's Build
            # screen shows the same fact as its "after the build, run the QEMU
            # emulated-device tests" checkbox.
            out.append("  after the build  the QEMU emulated-device tests run")
        # THE BUILD GATE, said here too (#495, own domain since #631): the TUI does not
        # dispatch, but the GUI build this screen sends the operator to runs the SAME
        # seam (gui/pages/launch.py) and will refuse. Saying so now is the difference
        # between a saved config that builds and one that bounces off the build screen.
        refusal = gate_reason(cfg, ACTION_IMAGE_BUILD)
        if refusal:
            out.append("")
            out.append("! the GUI build will refuse this configuration: " + refusal)
            out.append("  Walk the ‘Domain services’ step here (it gives every domain "
                       "its own page) before saving.")
        # The pki LAN address (core/pki_lan.py): the GUI build's keys step refuses a
        # mesh without it (WorklistDriver.preflight) — say so before the save.
        pki_refusal = pki_lan.problem(cfg)
        if pki_refusal:
            out.append("")
            out.append("! the GUI build will refuse this configuration: " + pki_refusal)
            out.append("  Set it on the Network step here (ip ADDR, then fixed on).")
        problems, command = self._image_lines(j)
        out += problems
        out.append("")
        out.append("The TUI does not run builds yet — save this configuration "
                   "and build it in the GUI (python -m hugmesh_studio) or "
                   "headlessly (python -m hugmesh_studio --print-commands).")
        if cfg.mode == "mesh":
            # the GUI Build screen's "Save this mesh" strip (core/images_mesh.py): the
            # mesh these images make, kept in the Saved meshes list as a draft
            saved = getattr(j, "saved_mesh_id", "")
            out.append("  saved mesh  " + (saved if saved else "not saved yet"))
            out.append("")
            out.append("commands: s PATH=save the config · c=show or hide the build "
                       "command · m [NAME]=save this mesh to Saved meshes · q=finish")
            return out + command
        out.append("")
        out.append("commands: s PATH=save the config · c=show or hide the build "
                   "command · q=finish")
        return out + command

    def _image_lines(self, j: "Journey") -> tuple[list[str], list[str]]:
        """``(problems, command)``: what the build of THIS configuration says about each
        image, per :func:`build_projection`, and the command section ``c`` asked for.

        The problems are whether a command can be assembled at all (the window's "Cannot
        assemble this build") and the FieldScope refusals and notes
        (``config.scope_violations`` — the same call, the same words, and the same
        once-for-all-else-per-image grouping the window's problems pane uses). They sit
        with the other refusals, above the commands line; the command section goes BELOW
        it, so a long command pushes nothing the person needs off a short terminal."""
        try:
            drv, images = build_projection(j)
        except ValueError as exc:
            return ["", "! the GUI build cannot assemble this configuration: " + str(exc)], []
        out: list[str] = []
        commands: list[tuple[str, str]] = []
        failed: list[tuple[str, list[str]]] = []
        for iid, cfg in images:
            try:
                commands.append((iid, drv.command_string(_secrets_hidden(cfg))))
            except ValueError as exc:
                failed.append((iid, [str(exc)]))
        for why in drv._aggregate_per_entry(failed):
            out += ["", "! the GUI build cannot assemble this configuration: " + why]
        pairs = [(iid, scope_violations(cfg)) for iid, cfg in images]
        for refusal in drv._aggregate_per_entry([(i, v[0]) for i, v in pairs]):
            out += ["", "! the GUI build will refuse this configuration: " + refusal]
        for note in drv._aggregate_per_entry([(i, v[1]) for i, v in pairs]):
            out += ["", "note: " + note]
        shown: list[str] = []
        if self._show_command and commands:
            shown += ["", "The command each image runs (for a native root builder; a "
                      "password, where one rides the command, is hidden):"]
            for iid, cmd in commands:
                shown += [f"  {iid}", f"    {cmd}"]
            if j.cfg.mode == "mesh":
                shown.append("  (A mesh build also generates each node's KEYS folder "
                             "first; the GUI's Build step has the box for it.)")
        return out, shown

    def prompt(self, j: "Journey") -> str:  # noqa: ARG002
        return "build> "

    def feed(self, j: "Journey", line: str) -> None:
        verb, _, arg = line.partition(" ")
        if verb.lower() == "s" and arg.strip():
            path = arg.strip()
            try:
                j.cfg.validate_identity()
            except ValueError as exc:
                j.status = f"not saved: {exc}"
                return
            try:
                if j.cfg.mode == "mesh" and j.worklist is not None:
                    warnings = j.worklist.save(path)
                else:
                    warnings = j.cfg.save(path)
            except OSError as exc:
                j.status = f"not saved: {exc}"
                return
            j.status = f"saved to {path}" + ("".join(f"\n! {w}" for w in warnings))
            return
        if verb.lower() == "m" and j.cfg.mode == "mesh":
            from ..core import images_mesh
            res = images_mesh.save(j.generator_dir, j.cfg, j.worklist,
                                   label=arg.strip(),
                                   record_id=getattr(j, "saved_mesh_id", "") or "")
            if res.ok and res.record is not None:
                j.saved_mesh_id = res.record.id
            j.status = ("saved mesh: " if res.ok else "mesh not saved: ") + res.message
            return
        if verb.lower() == "c" and not arg.strip():
            self._show_command = not self._show_command
            return
        if line == "" or verb.lower() in ("q", "quit", "exit"):
            j.done = True
            return
        j.status = ("commands: s PATH=save the config · c=show or hide the build "
                    "command · m [NAME]=save this mesh · q=finish"
                    if j.cfg.mode == "mesh"
                    else "commands: s PATH=save the config · c=show or hide the build "
                         "command · q=finish")


# ── the journey itself ──────────────────────────────────────────────────────────────
def _count(n: int, noun: str) -> str:
    return f"{n} {noun}" + ("" if n == 1 else "s")


def _pick_id(choices, line: str) -> str | None:
    idx = _index(line, len(choices))
    return None if idx is None else choices[idx][0]


def _index(line: str, count: int) -> int | None:
    try:
        n = int(line.strip())
    except ValueError:
        return None
    return n - 1 if 1 <= n <= count else None


def _person_roles(words) -> list[str]:
    """The account's roles a ``who`` line names, in the window's who-uses-it vocabulary:
    ONE tier (``PERSON_ROLE_CHOICES`` — the one value ``--person-role`` bakes into the
    image; ``user`` when none is named, as the popup's picker always holds one) plus any
    grants (``USER_GRANT_CHOICES``), canonical order. Raises ValueError with the reason."""
    given = [w.lower() for w in words]
    for w in given:
        if w not in USER_ROLE_CHOICES:
            raise ValueError(f"unknown role {w!r}: a tier ({'|'.join(PERSON_ROLE_CHOICES)}) "
                             f"and/or grants ({'|'.join(USER_GRANT_CHOICES)})")
    tiers = [w for w in dict.fromkeys(given) if w in PERSON_ROLE_CHOICES]
    if len(tiers) > 1:
        raise ValueError(f"one tier only ({'|'.join(PERSON_ROLE_CHOICES)}), got "
                         + ", ".join(tiers))
    return normalize_user_roles(given if tiers else [*given, "user"])



def _image_brand_session(j):
    """The image route's superbrand session for the Domain services screen, with row 0's
    writers told which worklist rows this flow builds (the egress VPN file is offered
    only when every image can take it — the Network step's own rule)."""
    from .superbrand_step import session_for
    s = session_for(j, "image", j.cfg, j.generator_dir)
    s.host.mesh_writes().entries = lambda: getattr(getattr(j, "worklist", None),
                                                   "entries", None)
    return s

class Journey:
    """The face-independent journey state machine (see the module docstring)."""

    def __init__(self, generator_dir: str = ".", cfg: ImageConfig | None = None):
        from .domain_services_step import DomainServicesScreen
        from .domains_step import DomainsScreen
        from .e2e import E2EScreen
        from .fleet import FleetScreen
        from .golive import GoLiveScreen
        from .localcloud import LocalCloudScreen
        from .localmesh import LocalMeshScreen
        from .meshemu import MeshEmuScreen
        from .network_step import NetworkScreen
        from .domain_ca_keys_step import DomainCAKeysScreen
        from .desktop_step import DesktopScreen
        from .qemu import QemuScreen
        self.generator_dir = generator_dir
        self.cfg = cfg or ImageConfig()
        self.worklist: WorklistConfig | None = None
        #: The #65 restriction hook — the TUI twin of ``wiz.worklist_role_allow``:
        #: None = full catalog; an iterable of mesh role ids = only those rows.
        self.worklist_role_allow: tuple[str, ...] | None = None
        #: transient side-flow flags (the GUI's wiz.*_selected) — never persisted.
        self.flags: dict[str, bool] = {}
        self.status = ""            # one-shot inline message (inline, never a modal)
        self.done = False
        self.effect: str | None = None   # "sessions" -> the face runs its review
        # "external" -> the face runs self._external in the REAL terminal (the urwid
        # face hands its screen back first); see request_external.
        self._external = None
        self._external_hint = ""
        self.overlay = None              # e.g. the Themes screen (a screen object)
        screens = [
            WelcomeScreen(), ModeScreen(), LocalMeshScreen(),
            LocalCloudScreen(), E2EScreen(), QemuScreen(), MeshEmuScreen(),
            IdpScreen(), RoleScreen(), WorklistScreen(),
            YesNoStep("domains_choice", "Domains",
                      "Add more domains beyond the internal Tailscale root "
                      "domain (public go-live domains this mesh serves)?",
                      "additional_domains"),
            NetworkScreen(), DomainsScreen(), DomainServicesScreen(
                brand_session_of=_image_brand_session, route="image"),
            DomainCAKeysScreen(),
            YesNoStep("users_choice", "User accounts",
                      "Configure user accounts for this mesh now?",
                      "configure_users"),
            UsersScreen(), SystemScreen(), BrandingScreen(), VaultScreen(),
            DesktopScreen(), BuildScreen(),
        ]
        self._screens = {s.slug: s for s in screens}
        # The two EXPERT entry points (#587, decision 71 = A): the GUI reaches its
        # fleet window from the Sessions screen / `hugmesh_studio --fleet` and Go-Live
        # from the tray / `--go-live` — never from a mode card or the positional walk
        # — so these are registered, entered only by `tui --fleet` / `--go-live`
        # (app.py), and in neither PAGE_ORDER nor SIDE_FLOW_SLUGS.
        for extra in (FleetScreen(), GoLiveScreen()):
            self._screens[extra.slug] = extra
        for slug, title in _SIDE_FLOW_STUB.items():
            self._screens[slug] = PendingSideFlow(slug, title)
        from .mdm import MdmScreen
        self._screens["phone"] = MdmScreen("phone", "MDM phone")
        self._screens["quest"] = MdmScreen("quest", "MDM Quest headset", device_class="quest")
        for slug, title in _PENDING_STEPS.items():
            step = KeyZipPendingStep if slug == "keyzip" else PendingStep
            self._screens.setdefault(slug, step(slug, title))
        # "sessions" never renders as a journey screen (the face owns the review),
        # but the registry must still cover EVERY canonical slug — parity-pinned.
        self._screens.setdefault("sessions", PendingStep("sessions", "Sessions"))
        missing = [s for s in PAGE_ORDER if s not in self._screens]
        assert not missing, f"journey screens missing for slugs: {missing}"
        self.slug = PAGE_ORDER[0]        # a fresh start lands on welcome (#67)
        self.screen().enter(self)

    # ── screen protocol plumbing ────────────────────────────────────────────────
    def screen(self):
        return self.overlay if self.overlay is not None else self._screens[self.slug]

    def screen_for(self, slug: str):
        return self._screens[slug]

    def title(self) -> str:
        return self.screen().title

    def lines(self) -> list[str]:
        out = [self.title(), ""]
        out += self.screen().lines(self)
        if self.status:
            out += ["", *self.status.splitlines()]
        return out

    def prompt(self) -> str:
        return self.screen().prompt(self)

    def secret_input(self) -> bool:
        """True when the NEXT line is a secret (the NVD API key after ``nvd set``):
        the urwid face masks its Edit, the plain face reads with getpass, and the
        line goes straight to the screen — no global command (q, local-ai) sees it."""
        fn = getattr(self.screen(), "secret_input", None)
        return bool(fn(self)) if callable(fn) else False

    def feed(self, line: str) -> None:
        """One input line. Global: q quits the journey — EXCEPT on screens that
        declare ``wants_q`` (overlays and sub-state screens, where q means BACK
        and the screen handles it itself)."""
        self.status = ""
        self.effect = None
        screen = self.screen()
        if self.secret_input():
            screen.feed(self, line)
            return
        line = line.strip()
        if line.lower() == _LOCAL_AI_COMMAND:
            # global, like q: the Local AI screen opens over whatever screen this is, and
            # q returns to exactly it (an overlay that was open stays open underneath).
            # On the Local AI screen itself it is a re-read: never a second screen, and
            # never the word "local-ai" sent to the model as a question.
            if isinstance(screen, _LocalAIScreen):
                screen.reopen()
                return
            ai = _LocalAIScreen(generator_dir=self.generator_dir)
            ai._under = self.overlay
            self.open_overlay(ai)
            return
        if line.lower() in ("q", "quit", "exit") and not getattr(
                screen, "wants_q", False):
            self.done = True
            return
        screen.feed(self, line)

    def request_external(self, fn, hint: str = "") -> None:
        """Ask the face to run ``fn`` in the real terminal (a driver whose own prompts
        need a TTY). ``hint`` is the command a face that cannot hand the terminal over
        shows instead. The face takes it with :meth:`take_external`."""
        self._external = fn
        self._external_hint = hint
        self.effect = "external"

    def take_external(self):
        """``(fn, hint)`` of the pending terminal run, cleared as it is taken."""
        fn, hint = self._external, self._external_hint
        self._external, self._external_hint = None, ""
        if self.effect == "external":
            self.effect = None
        return fn, hint

    def open_overlay(self, screen) -> None:
        self.overlay = screen
        screen.enter(self)

    def close_overlay(self) -> None:
        self.overlay = None

    def load_config(self, path: str) -> str:
        """Open a SAVED CONFIGURATION file — the twin of ``StudioWizard.load_config``
        (the sessions page's "Load config…"): either a flat single-image config or a
        worklist envelope, through the one loader both faces share
        (``worklist.load_any``), so a file the Save config of either face wrote loads on
        either. It lands on the first screen with every step pre-populated, like
        :meth:`load_session`; the eventual save is a NEW configuration. Returns "" once
        loaded (the outcome is on :attr:`status`), or why nothing was — SAID, never
        raised, and a refusal changes nothing (the file is read before the journey is
        touched)."""
        path = (path or "").strip()
        if not path:
            return (f"{LOAD_COMMAND} needs the path of a saved configuration "
                    "(a .json file written by Save config)")
        path = os.path.abspath(os.path.expanduser(platform_info.unquote_pasted_path(path)))
        try:
            base, wl = load_any(path)
        except Exception as exc:            # noqa: BLE001 — said, not raised (the GUI's rule)
            return load_problem(path, exc)
        self.cfg = base
        self.worklist = wl
        self.goto(PAGE_ORDER[0])
        what = (f"a worklist of {len(wl.entries)} image(s)" if wl is not None
                else f"a {base.mode} image ({base.role})")
        self.status = (f"loaded {path}: {what} — Start building walks it: Enter on the "
                       "mode menu keeps its mode (marked *)")
        return ""

    def load_session(self, s) -> str:
        """REDO ("edit as new") — the twin of ``StudioWizard.load_session``: a session
        record's configuration snapshot back into the journey (base + worklist), landing
        on the first screen with every step pre-populated (Enter on the mode menu keeps
        the loaded mode — ``mode_enter_choice``); the eventual save is a NEW
        configuration. Returns "" once loaded, or why nothing was (a fleet run, a
        snapshot that no longer loads — ``model.redo_refusal``); a refusal changes
        nothing. The blanked secrets are said, as the GUI's Redo warns about them."""
        from . import model
        why = model.redo_refusal(s)
        if why:
            return why
        wl = WorklistConfig.from_dict(s.config)
        self.cfg = wl.base
        self.worklist = wl
        self.goto(PAGE_ORDER[0])
        said = [f"loaded the configuration of session {s.id} "
                f"({s.label or 'no label'}) — Start building walks it: Enter on the "
                "mode menu keeps its mode (marked *)"]
        said += [f"! {k.replace('_', '-')} was NOT saved (plaintext secret) — re-enter "
                 "it before building from this config" for k in s.blanked_secrets]
        self.status = "\n".join(said)
        return ""

    # ── navigation ──────────────────────────────────────────────────────────────
    def goto(self, slug: str) -> None:
        self.overlay = None
        self.slug = slug
        self._screens[slug].enter(self)

    def advance(self) -> None:
        """The positional walk: the next canonical slug that APPLIES — the TUI
        twin of StudioWizard.nextId's skip rules (kept together for review):

        * "sessions" is only entered from welcome; side-flows only via their card;
        * MODE_SKIPPED_PAGES skips the per-mode inapplicable steps;
        * the domains/users tables show only when their choice screen said yes
          (mesh; a cloud client's tables are unconditional);
        * launch/progress are the GUI's build-runner surfaces — the TUI walk
          terminates at "build" (which says so).
        """
        cfg = self.cfg
        i = PAGE_ORDER.index(self.slug)
        for slug in PAGE_ORDER[i + 1:]:
            if slug == "sessions" or slug in SIDE_FLOW_SLUGS:
                continue
            if slug in MODE_SKIPPED_PAGES.get(cfg.mode, ()):
                continue
            if slug == "domains" and cfg.mode == "mesh" \
                    and not cfg.additional_domains:
                continue
            # #495/#494: the per-domain services step is walked exactly when the
            # GUI page's applies_to says so — the SAME core predicate, so a mesh's
            # OWN domain gets its page on the default path here too (#589, decision
            # 69), and a flow that names no domain skips it (nothing to record,
            # nothing for the gate to refuse).
            if slug == "domain_services" and not services_page_applies(cfg):
                continue
            if slug == "users" and cfg.mode == "mesh" \
                    and not cfg.configure_users:
                continue
            # the Desktop step: walked exactly when the GUI page's applies_to says so
            # (the SAME core predicate) — a build that makes no desktop skips it
            if slug == "desktop" and not desktop_step_applies(cfg, self.worklist):
                continue
            if slug in ("launch", "progress"):
                continue
            self.goto(slug)
            return
        self.done = True

    # ── the mode commit (gui/pages/mode.py::validatePage, mirrored) ─────────────
    def commit_mode(self, mid: str) -> None:
        # "qemu" is in SIDE_FLOW_SLUGS but is no longer a mode-menu id, so this
        # comprehension only ever CLEARS qemu_selected. The single writer that can
        # RAISE it is E2EScreen's device-lane door (the GUI twin: E2EPage._sync_arm).
        # Its MEMBERSHIP is still relied on and must not be tidied away with the
        # dead comparison: it is what keeps _advance's positional walk off the qemu
        # screen and what lets goto("qemu") resolve. Pinned by
        # test_tui_journey::test_qemu_stays_a_side_flow_slug_even_though_its_card_went.
        #
        # ModePage's mirror of this line is deliberately CONDITIONAL
        # (``qemu_selected and mid == "e2e"``) rather than a flat clear, because Qt
        # re-runs a visited page's validatePage from collect_all() and that would
        # disarm an arm the operator had just picked. The TUI has no such re-run —
        # commit_mode is reached only from ModeScreen.feed — and E2EScreen.enter()
        # resets its own sub-state on every entry, so an unconditional clear here IS
        # the same visible behaviour, not a second rule.
        self.flags = {f"{slug}_selected": (mid == slug)
                      for slug in SIDE_FLOW_SLUGS}
        if mid != "localcloud":
            # any other committed choice lifts the abbreviated-worklist
            # restriction the localcloud gate installs (#65).
            self.worklist_role_allow = None
        if mid in SIDE_FLOW_SLUGS:
            self.goto(mid)               # side-flows commit NOTHING to cfg.mode
            return
        cfg = self.cfg
        prev = cfg.mode
        cfg.mode = mid
        if cfg.role not in {r for r, _, _ in ROLE_CHOICES[mid]}:
            cfg.role = MODE_DEFAULT_ROLE[mid]
        cfg.bundle_source = ""           # Default (#521): see ImageConfig.bundle_source_enabled
        if mid == "mesh":
            enter_mesh_defaults(cfg, fresh=(prev != "mesh"))
            if prev != "mesh":
                self.worklist = None     # fresh worklist on transition into mesh
        else:
            if prev == "mesh":
                self.worklist = None     # stranded rows never survive a switch
            if mid == "standalone":
                # standalone skips the admin-plane pages: clear what an earlier
                # cloud/mesh detour parked, so unreachable pages can't strand
                # stale state into save() (mode.py's exact clears).
                cfg.keyzip = ""
                cfg.domains = []
                cfg.users = []
                cfg.additional_domains = False
                cfg.configure_users = False
                cfg.tailscale = False
                cfg.sso = False
        self.advance()
