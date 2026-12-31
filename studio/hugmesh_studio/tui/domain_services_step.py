"""The Domain services step — the TUI twin of ``gui/pages/domain_services.py`` (#495).

One domain at a time, exactly as the GUI page walks them: the catalogue is
``core.domain_services.DOMAIN_CATALOGUE`` (what ``--all-services`` expands to, the only
slugs whose descriptions are ``<domain>``-scoped), plus any slug a loaded config carries
that this build's catalogue does not offer — kept, listed and pre-ticked so an older
worklist never silently loses manifest data.

REAL, not a stub, deliberately. A ``PendingStep`` here ("configure this in the GUI")
would leave every domain unconfigured, and the build/mesh-start gate refuses on exactly
that — so the TUI would have had a step it could walk but never satisfy. The whole
point of the parity lane is that both faces drive the same objects: this screen records
through ``core.domain_services.record_reviewed``, the same function the GUI page calls,
so a config walked here and one walked there gate identically.

The infra slugs (tor, egress-vpn, workloadConsole, anubis) are NOT offered: they are
node/cluster-plane scoped and a per-DOMAIN checkbox for them would be a new lie
(``gui/pages/domains.py`` has said so since #227). Since #497 the screen does not merely
SAY so — it prints them, read-only, with the scope they really have, where each one IS
set and what it is doing right now, plus a legend naming all three scopes. Both halves
of that issue: reachable from the same flow, and visibly not domain-scoped.

ONE EXCEPTION, BY RULING (#582, decision 68 = A): above the services, right under the
domain line (the GUI page's order, #647 — the one-row front door is laid out before the
long catalogue so a short viewport cannot push it off screen), every domain but the
mesh's own has a ‘Tor front door’ row (command ``t``) — scope "onion (per domain)",
writing ``Domain.tor`` (never ``optional_services``) — and a one-line state saying which
login its onion serves, whether Tor runs on this mesh at all, and what THIS route does
with the choice (``core.domain_services.TOR_REACH`` — the local docker mesh and node
images act on it; a client image and a fleet only record it). Same row, same words and same field as the GUI page's front-door table.

THE SELECTION COLUMN IS CALLED WHAT THE GUI CALLS IT (#647): both tables head their
on/off column ``selection``, the GUI header's word (the operator's, PR #646) in this
face's lower case. ``SELECTION_HEADER`` is the one spelling here and
studio/tests/test_domain_services_selection_column.py pins it against the live page.

HONESTY: the selection does not yet reach the cluster — issue #496. The screen prints
``ENFORCEMENT_NOTE``, the same words the GUI page shows, because a required step that
implies otherwise is worse than the menu it replaced.

THE MESH'S OWN DOMAIN GETS A PAGE TOO (#494; #589, operator decision 69 = A). The walk
is ``core.domain_services.domain_names_for_services`` — the GUI page's list — so on a
mesh flow it opens with the cluster domain (``implicit_own_domain``) even on the default
"just this mesh's own domain" path, and its selection lands on
``cfg.cluster_domain_services`` (never a ``cfg.domains`` row, so the ASK-8 guard holds),
exactly where the GUI page writes it. Whether the step is walked at all is core's
``services_page_applies`` — the GUI page's ``applies_to`` — so the faces cannot differ.

ONE SCREEN, TWO HOSTS (#494, decision 71 = A): ``cfg_of`` picks the object walked — the
journey's ImageConfig on the image flow, or the local-mesh route's
``core.local_mesh_domains.LocalMeshDomains`` (``tui/localmesh.py``) — and
``on_continue`` / ``on_back`` let a host that is not a positional journey step decide
where Enter and ``b`` go. Same catalogue, same recording, same gate.
"""
from __future__ import annotations

import os

from ..core.domain_services import (
    DOCKER_SERVICES_HELP, DOMAIN_CATALOGUE, ENFORCEMENT_NOTE, OTHER_SCOPE_HEADERS,
    SCOPE_BINDS, route_shows_enforcement_note, scope_where,
    SCOPE_DOMAIN, SCOPE_IMAGE, SCOPE_LABELS, SCOPE_NODE, SCOPE_ONION, SCOPE_WHERE,
    GREETER_OWN_DOMAIN_NOTE, GREETER_ROW_DESC, GREETER_ROW_LABEL, GREETER_SCOPE,
    TOR_OWN_DOMAIN_NOTE, TOR_ROW_DESC, TOR_ROW_LABEL,
    carried_over_slugs, describe, describe_carried_over, domain_names_for_services,
    implicit_own_domain, normalise_slugs, other_scope_rows, record_reviewed,
    reviewed_names, tor_row_state,
)
from ..core import app_attributes, favicon, menu_placement, plain_words, public_pages
from ..core import golive_ready, golive_tokens
from . import brand_step, model

__all__ = ["DomainServicesScreen", "service_table", "other_scope_table",
           "scope_legend", "front_door_table", "TOR_COMMAND", "GREETER_COMMAND", "MENU_COMMAND",
           "SELECTION_HEADER"]

#: The header of the column that says whether a row is ticked — the GUI page's
#: "Selection" (``gui/pages/domain_services._HEADERS``), lower-cased like every other
#: header on this face. The GUI owns the word; a parity test keeps the two alike.
SELECTION_HEADER = "selection"


class _OwnDomainView:
    """The mesh's IMPLICIT own domain as a row-shaped object: ``name`` is the cluster
    domain and ``optional_services`` reads and writes ``cfg.cluster_domain_services``
    — the field the GUI page records it into — so every function below that takes a
    domain row works on it unchanged."""

    def __init__(self, cfg, name: str):
        self._cfg = cfg
        self.name = name

    @property
    def optional_services(self) -> list[str]:
        return list(getattr(self._cfg, "cluster_domain_services", None) or [])

    @optional_services.setter
    def optional_services(self, value) -> None:
        self._cfg.cluster_domain_services = list(value or [])

    @property
    def pages(self) -> list[dict[str, str]]:
        """``cfg.cluster_pages``: the own domain's public pages (hugmesh-generator#1652)."""
        return list(getattr(self._cfg, "cluster_pages", None) or [])

    @pages.setter
    def pages(self, value) -> None:
        self._cfg.cluster_pages = list(value or [])

    @property
    def public_greeter(self) -> bool:
        """``cfg.cluster_public_greeter`` (hugmesh-generator#1662)."""
        return bool(getattr(self._cfg, "cluster_public_greeter", False))

    @public_greeter.setter
    def public_greeter(self, value) -> None:
        self._cfg.cluster_public_greeter = bool(value)

    @property
    def menu_placement(self) -> str:
        return menu_placement.clean(getattr(self._cfg, "cluster_menu_placement", ""))

    @menu_placement.setter
    def menu_placement(self, value) -> None:
        self._cfg.cluster_menu_placement = menu_placement.clean(value)

    @property
    def favicon(self) -> str:
        """``cfg.cluster_favicon``: the own domain's tab icon (hugmesh-generator#1587)."""
        return favicon.clean(getattr(self._cfg, "cluster_favicon", ""))

    @favicon.setter
    def favicon(self, value) -> None:
        self._cfg.cluster_favicon = favicon.clean(value)


def _named(cfg) -> list:
    """Every domain the walk visits, in the GUI page's order: the implicit own domain
    first (a view onto ``cluster_domain_services``), then the named table rows."""
    rows = {(getattr(d, "name", "") or "").strip(): d
            for d in (getattr(cfg, "domains", None) or [])}
    own = implicit_own_domain(cfg)
    out = []
    for name in domain_names_for_services(cfg):
        if name == own and name not in rows:
            out.append(_OwnDomainView(cfg, name))
        elif name in rows:
            out.append(rows[name])
    return out


def _own_name(cfg) -> str:
    """The domain the header calls "this mesh's own domain": the implicit one on an
    ImageConfig, row 0 of a LocalMeshDomains (``own_name``)."""
    return implicit_own_domain(cfg) or (getattr(cfg, "own_name", "") or "").strip()


def service_table(domain) -> tuple[list[str], list[list[str]]]:
    """(headers, rows) for one domain's service list — the offered catalogue plus any
    carried-over slug, each with whether it is on, WHAT IT BINDS (#497) and what it
    does. Every row here is domain-scoped by construction; the column exists so the
    read-only table below reads as "and these are not"."""
    chosen = set(normalise_slugs(getattr(domain, "optional_services", None)))
    offered = _offered(domain)
    rows = []
    for i, slug in enumerate(offered, 1):
        note = (describe(slug) if slug in DOMAIN_CATALOGUE
                else describe_carried_over(slug))
        rows.append([str(i), "on" if slug in chosen else "-", slug,
                     SCOPE_LABELS[SCOPE_DOMAIN], note])
    return (["#", SELECTION_HEADER, "service", "scope",
             "what it does for this domain"], rows)


#: The front door's command — a letter, never a number, so the service rows' numbers
#: (catalogue + carried-over slugs) never shift under it.
TOR_COMMAND = "t"
GREETER_COMMAND = "g"
#: ``m``: cycle the domain's menu position (top, left, right, bottom).
MENU_COMMAND = "m"
#: ``fi PATH|off``: the domain's browser tab icon (core/favicon.py owns the rules)
FAVICON_COMMAND = favicon.COMMAND
#: ``pg ...``: the domain's public static pages (core/public_pages.py owns the commands)
PAGES_COMMAND = "pg"
#: ``as list|set|reset ...``: the apps' editable settings (core/app_attributes.py owns them)
SETTINGS_COMMAND = "as"


def front_door_table(domain, own: bool = False) -> tuple[list[str], list[list[str]]]:
    """(headers, rows) for the domain's FRONT DOOR (#582, decision 68 = A): its own Tor
    onion, the ONE infra slug with a per-domain spelling, scoped "onion (per domain)"
    and written to ``Domain.tor`` — never to ``optional_services``. The GUI page's own
    table, same row, same words. ``own`` = the mesh's own domain, whose front door is
    the primary onion: data, never a toggle (no command)."""
    if own:
        greeter = ["", "", GREETER_ROW_LABEL, GREETER_SCOPE, GREETER_OWN_DOMAIN_NOTE]
        place = ["", "", menu_placement.ROW_LABEL, menu_placement.SCOPE,
                 menu_placement.OWN_DOMAIN_NOTE]
    else:
        greeter = [GREETER_COMMAND, "on" if getattr(domain, "public_greeter", False) else "-",
                   GREETER_ROW_LABEL, GREETER_SCOPE, GREETER_ROW_DESC]
        # The selection column says on/off like every row; the position itself is in the words.
        pos = getattr(domain, "menu_placement", "")
        place = [MENU_COMMAND, "on" if pos else "-", menu_placement.ROW_LABEL,
                 menu_placement.SCOPE,
                 f"{menu_placement.ROW_DESC} Now: {pos or menu_placement.DEFAULT}."]
    # The tab icon (#1587): every domain has one, the mesh's own included.
    icon = favicon.clean(getattr(domain, "favicon", ""))
    tab_icon = [FAVICON_COMMAND, "on" if icon else "-", favicon.ROW_LABEL, favicon.SCOPE,
                f"{favicon.ROW_DESC} Now: {favicon.summary(icon)}."]
    return (["cmd", SELECTION_HEADER, "front door", "scope",
             "what it does for this domain"], [greeter, place, tab_icon])


def _offered(domain) -> list[str]:
    """The numbered SERVICE rows, in order."""
    return list(DOMAIN_CATALOGUE) + carried_over_slugs(
        getattr(domain, "optional_services", None))


def other_scope_table(cfg, entries=(), route: str = "image"
                      ) -> tuple[list[str], list[list[str]]]:
    """(headers, rows) for the choices this step SHOWS but does not own (#497) — the
    GUI page's read-only table, same data, same source."""
    return (list(OTHER_SCOPE_HEADERS),
            [[slug, SCOPE_LABELS[scope], where, state or "off"]
             for slug, scope, where, state in other_scope_rows(cfg, entries,
                                                               route=route)])


def scope_legend(route: str = "image") -> list[str]:
    """One line per scope: where it is chosen, and what it binds. Built from core so a
    wording change cannot leave a stale sentence behind on either face."""
    return [f"{SCOPE_LABELS[k]}: set {scope_where(k, route)}, binds {SCOPE_BINDS[k]}"
            for k in (SCOPE_DOMAIN, SCOPE_ONION, SCOPE_IMAGE, SCOPE_NODE)]


class DomainServicesScreen:
    """One domain's services, one domain at a time (the GUI page's stepper)."""

    slug = "domain_services"
    title = "Domain services"

    def __init__(self, cfg_of=None, on_continue=None, on_back=None,
                 lane_note: str = "", brand_session_of=None, route: str = "image"):
        self.index = 0
        #: the Brand settings sections (#654, D9). ``brand_session_of(j)`` gives the
        #: superbrand session of this host, or None when the host has none: then the
        #: screen is exactly what it was. ``section`` is the numbered section on
        #: screen; Services (3) is the one the step opens on, so every command that
        #: worked before still does.
        self._brand_session_of = brand_session_of
        self.route = route
        self.section = brand_step.SECTION_SERVICES
        self._look_text = None
        self._cfg_of = cfg_of
        self._on_continue = on_continue
        self._on_back = on_back
        #: one sentence on what THIS host's lane does with the selection (the local
        #: docker mesh: recorded, not what picks the compose profiles).
        self.lane_note = lane_note
        #: the domain whose "Go live when ready" API key the NEXT line is (#1201), or
        #: "" — while set, the line is hidden (secret_input) and goes to _feed_key only.
        self._awaiting_key = ""

    def cfg(self, j):
        """The object this walk reads and records onto (see the module doc)."""
        return self._cfg_of(j) if self._cfg_of else j.cfg

    def _continue(self, j) -> None:
        # leaving the step is where the brand record is written (an untouched session
        # writes nothing): the section on screen may hold an uncommitted look first
        view = self._brand(j) if self.domains(j) else None
        if view is not None:
            if self.section == brand_step.SECTION_LOOK:
                view.commit_look()
            # a client image (cloud) writes no brand record: the rows are written in
            # place, and the record file is the mesh's (the window's rule)
            problems = ([] if view.client_image()
                        else view.session.commit(save=True))
            if problems:
                j.status = view.session.message or problems[0]
        if self._on_continue:
            self._on_continue(j)
        else:
            j.advance()

    # ── the walk ────────────────────────────────────────────────────────────────
    def domains(self, j) -> list:
        return _named(self.cfg(j))

    def current(self, j):
        doms = self.domains(j)
        if not doms:
            return None
        self.index = max(0, min(len(doms) - 1, self.index))
        return doms[self.index]

    def enter(self, j) -> None:
        """Land on the first domain that still needs walking — the GUI page's rule."""
        doms = self.domains(j)
        done = reviewed_names(self.cfg(j))
        pending = [i for i, d in enumerate(doms) if d.name not in done]
        self.index = pending[0] if pending else 0
        self.section = brand_step.SECTION_SERVICES
        self._mark(j)

    def _mark(self, j) -> None:
        """Being on a domain's screen IS going through it (the GUI page's rule, and the
        same function records it), so the two faces cannot disagree about what the gate
        will accept."""
        d = self.current(j)
        if d is None:
            return
        cfg = self.cfg(j)
        record_reviewed(cfg, reviewed_names(cfg) | {d.name})

    # ── the Brand settings sections (#654, D9) ───────────────────────────────────
    def _brand(self, j):
        """The BrandView of the domain on screen, or None when this host has no
        superbrand session (the screen is then exactly what it was)."""
        if self._brand_session_of is None:
            return None
        session = self._brand_session_of(j)
        d = self.current(j)
        if session is None or d is None:
            return None
        return brand_step.brand_view(session, d.name, own=d.name == _own_name(self.cfg(j)))

    def _section_lines(self, j, view) -> list[str]:
        """Every section but Services as text (Services is the screen below)."""
        n = self.section
        if n == brand_step.SECTION_IDENTITY:
            out = brand_step.identity_lines(view)
        elif n == brand_step.SECTION_USERS:
            out = brand_step.people_lines(view)
        elif n == brand_step.SECTION_LOOK:
            out = brand_step.look_section_lines(view, self.route)
            if self._look_editable(view):
                out = [f"{brand_step.SECTION_LOOK}. Look — " + view.label(),
                       ""] + self._look(view).lines()
        else:
            out = brand_step.ways_lines(view)
        return out

    def _look_editable(self, view) -> bool:
        """A brand's own look shows on the Docker mesh only (D18); the mesh's OWN look
        (row 0, the superbrand's) shows on every route and is chosen only here."""
        return (view.look_model() is not None
                and (view.own
                     or self.route in brand_step.brand_look.PATHS_WITH_OWN_LOOK))

    def _look(self, view):
        from .themes import LookText
        m = view.look_model()
        if self._look_text is None or self._look_text.model is not m:
            self._look_text = LookText(
                m, path=self.route,
                generator_dir=getattr(getattr(view.session, "host", None),
                                      "generator_dir", "") or "")
        return self._look_text

    def _open_section(self, j, view, n: int) -> None:
        if n not in dict(brand_step.SECTIONS):
            j.status = f"no such section: {n} (1 to {len(brand_step.SECTIONS)})"
            return
        if self.section == brand_step.SECTION_LOOK:
            view.commit_look()
        self.section = n
        self._look_text = None

    # ── rendering ───────────────────────────────────────────────────────────────
    def lines(self, j) -> list[str]:
        doms = self.domains(j)
        if not doms:
            return ["No domains to configure — this step has nothing to ask.",
                    "", "(Enter continues)"]
        d = self.current(j)
        cfg = self.cfg(j)
        done = reviewed_names(cfg)
        own = " (this mesh's own domain)" if d.name == _own_name(cfg) else ""
        is_own = bool(own)
        out = [f"{d.name}{own} — domain {self.index + 1} of {len(doms)}", ""]
        view = self._brand(j)
        if view is not None:
            row = (f"the {plain_words.term('superbrand')}'s own row" if view.own
                   else f"one brand under the {plain_words.term('superbrand')}")
            out += ["Brand settings: " + "   ".join(brand_step.section_menu(self.section)),
                    f"  (type ‘open N’ to switch section; n and p move between brands; "
                    f"this is {row})", ""]
            if self.section != brand_step.SECTION_SERVICES:
                out += self._section_lines(j, view)
                out += ["", "commands: open N=another section · n=next brand · "
                        "p=previous brand"
                        + (" · look commands as listed"
                           if self.section == brand_step.SECTION_LOOK
                           and self._look_editable(view) else "")
                        + (" · signin … as listed"
                           if self.section == brand_step.SECTION_IDENTITY
                           and not (view.own and view.signin_refusal()) else "")
                        + (" · add/remove/accounts/create as listed"
                           if self.section == brand_step.SECTION_USERS else "")
                        + (" · tor/vpn/egress … as listed"
                           if self.section == brand_step.SECTION_WAYS
                           and not (view.own and view.own_way_refusal("tor")
                                    and view.own_way_refusal("egress")) else "")
                        + " · Enter=continue"]
                return out
        # The front door FIRST, right under the domain line — the GUI page's order
        # (its front-door table sits above the long services catalogue so a short
        # viewport cannot push it below the fold, #647), kept alike here by decision
        # 71 = A: same screen, same order, on both faces.
        headers, rows = front_door_table(d, own=is_own)
        out += model.format_table(headers, rows)
        # the front door's live state — which login its onion serves, whether Tor
        # runs on this mesh at all (unknowable on a host with no ImageConfig), and
        # what this route does with the choice.
        scope_cfg = cfg if self._cfg_of is None else None
        out.append(f"{TOR_ROW_LABEL}: "
                   + tor_row_state(d, scope_cfg, self._entries(j), _own_name(cfg),
                                   walked=cfg, domains=doms))
        # "Go live when ready" (#1201): the GUI's row under the front door, same words
        # (core.golive_ready.state_line); image builds of a mesh only.
        glr = golive_ready.applies(cfg, self.route)
        if glr:
            prov = golive_ready.get(cfg, d.name)
            out.append(f"{golive_ready.ROW_LABEL}: "
                       + golive_ready.state_line(d.name, prov))
            out.append("  providers: " + ", ".join(
                f"{v or 'off'} ({lbl})" for v, lbl in golive_ready.choices()))
        out.append("")
        if (getattr(cfg, "mode", "") or "") == "cloud":
            # a Mesh desktop client: no cluster, no manifest — the window's line
            out += [brand_step.CLIENT_SERVICES_NOTE, ""]
        else:
            if route_shows_enforcement_note(self.route):
                out += [ENFORCEMENT_NOTE, ""]
            if self.lane_note:
                out += [self.lane_note, ""]
            out += [DOCKER_SERVICES_HELP if not route_shows_enforcement_note(self.route)
                    else "The services THIS domain provides. They ride the mesh manifest "
                         "as per-domain provisioning input; they do not change which "
                         "services the image bakes.",
                    ""]
        headers, rows = service_table(d)
        out += model.format_table(headers, rows)
        out.append("")
        left = [x.name for x in doms if x.name not in done]
        if left:
            out.append(f"{len(doms) - len(left)} of {len(doms)} domains configured. "
                       "Still to go: " + ", ".join(left)
                       + " — an image build or a docker mesh start refuses while any "
                         "domain is unconfigured, and names it.")
        else:
            out.append(f"All {len(doms)} domain"
                       f"{'s' if len(doms) != 1 else ''} configured.")
        out.append("commands: NUMBER=toggle that service · "
                   + ("" if is_own else f"{TOR_COMMAND}=toggle the Tor front door · ")
                   + f"{GREETER_COMMAND}=toggle the public greeter · "
                   + f"{MENU_COMMAND}=cycle the menu position · "
                   + ("" if is_own else f"{TOR_COMMAND}=toggle this domain's own Tor address (a way to reach it, not a service) · "
                      f"{GREETER_COMMAND}=toggle the public greeter · "
                      f"{MENU_COMMAND}=cycle the menu position · ")
                   + f"{FAVICON_COMMAND} PATH|off=the tab icon · "
                   + f"{PAGES_COMMAND} list|add|title|text|html|rm|up|down=public pages · "
                   + f"{SETTINGS_COMMAND} list|set|reset=app settings · "
                   + (f"{golive_ready.GO_COMMAND} PROVIDER|off=go live when ready · "
                      + (f"{golive_ready.KEY_COMMAND}=enter its API key (hidden) · "
                         if golive_tokens.needs_token(golive_ready.get(cfg, d.name))
                         else "")
                      if glr else "")
                   + "n=next domain · "
                   "p=previous domain · "
                   + ("b=back · " if self._on_back else "") + "Enter=continue")
        out.append("")
        # #497: the choices this step SHOWS but does not own. Listed as DATA, never as
        # toggles — a per-DOMAIN choice for any of them would be a lie — so that the
        # operator does not have to hunt for where anubis is configured.
        out.append("NOT domain-scoped (shown, not offered — none of these binds one "
                   "domain):")
        # the mesh-wide state column reads an ImageConfig; a host walking something
        # else (the local docker mesh) has none, and the column reads "off".
        headers, rows = other_scope_table(scope_cfg, self._entries(j), route=self.route)
        out += model.format_table(headers, rows)
        out.append("")
        out += scope_legend(self.route)
        return out

    @staticmethod
    def _entries(j):
        """The worklist rows this journey carries, or () — the per-node half of the
        state column. A cloud walk has no worklist at all."""
        wl = getattr(j, "worklist", None)
        return list(getattr(wl, "entries", None) or ())

    def secret_input(self, j) -> bool:  # noqa: ARG002
        """True while the next line is a "Go live when ready" API key (#1201): the
        urwid face masks it, the plain face reads it with getpass."""
        return bool(self._awaiting_key) or self._sso_pending(j)

    def _sso_pending(self, j) -> bool:
        """True while the next line is an app client secret after ``sso KIND CLIENT_ID``
        (the Users section's Google / Discord sign-in): masked like the API key."""
        view = self._brand(j)
        return bool(view is not None and getattr(view, "pending_sso", None))

    def prompt(self, j) -> str:  # noqa: ARG002
        if self._sso_pending(j):
            kind = self._brand(j).pending_sso[0]
            return f"{kind} client secret (hidden; not echoed)> "
        if self._awaiting_key:
            return f"API key for {self._awaiting_key} (hidden; not echoed)> "
        return "domain-services> "

    def _feed_key(self, j, line: str) -> None:
        """The hidden line after ``key``. The mode ends here whatever happens, and the
        line is never repeated back."""
        name, self._awaiting_key = self._awaiting_key, ""
        if not line.strip():
            j.status = f"{name}: API key unchanged (nothing typed)"
            return
        problem = golive_tokens.store().set(name, line)
        j.status = (f"{name}: API key not kept — {problem}" if problem else
                    f"{name}: API key entered (held in memory only; it goes onto the "
                    "edge nodes' KEYS sticks)")

    # ── input ───────────────────────────────────────────────────────────────────
    def feed(self, j, line: str) -> None:
        if self._awaiting_key:
            self._feed_key(j, line)
            return
        if self._sso_pending(j):
            j.status = brand_step.feed_sso_secret(self._brand(j), line)
            return
        line = line.strip()
        if line == "":
            self._continue(j)
            return
        verb = line.lower()
        if verb == "b" and self._on_back:
            self._on_back(j)
            return
        doms = self.domains(j)
        if not doms:
            self._continue(j)
            return
        view = self._brand(j)
        if view is not None:
            word, _, arg = verb.partition(" ")
            names = brand_step.SECTION_WORDS
            if word == "open" and arg.strip().isdigit():
                self._open_section(j, view, int(arg))
                return
            if word in names and not arg:
                self._open_section(j, view, names[word])
                return
            if self.section == brand_step.SECTION_LOOK and verb not in ("n", "p"):
                if self._look_editable(view):
                    self._look(view).feed(line)
                    view.commit_look()
                else:
                    j.status = ("Not editable on this route. "
                                + brand_step.brand_look.DOCKER_ONLY_SENTENCE)
                return
            if self.section == brand_step.SECTION_USERS and verb not in ("n", "p"):
                # the domain's people (the window's Users tab controls)
                j.status = brand_step.feed_people(view, line)
                return
            if self.section == brand_step.SECTION_IDENTITY and verb not in ("n", "p"):
                # the domain's own sign-in (the window's Identity tab controls)
                j.status = brand_step.feed_identity(view, line)
                return
            if (self.section == brand_step.SECTION_WAYS
                    and verb == brand_step.WAYS_GO_LIVE_COMMAND
                    and not view.client_image()):
                # the window's 'Set up ways to reach this brand' button: the Go-Live
                # screen over this one, with this domain picked; b on its first
                # step comes back here
                from .golive import GoLiveScreen
                screen = GoLiveScreen()
                j.open_overlay(screen)
                screen.opts.domain = view.name.strip().lower()
                return
            if self.section == brand_step.SECTION_WAYS and verb not in ("n", "p"):
                # its Tor address, VPN and egress (the window's Ways tab controls)
                j.status = brand_step.feed_ways(view, line)
                return
            if self.section != brand_step.SECTION_SERVICES and verb not in ("n", "p"):
                j.status = ("Nothing to change in this section here — see the line "
                            "under it for where it is changed.")
                return
        if verb in ("n", "p"):
            if view is not None and self.section == brand_step.SECTION_LOOK:
                view.commit_look()
            self.index = max(0, min(len(doms) - 1,
                                    self.index + (1 if verb == "n" else -1)))
            self.section = brand_step.SECTION_SERVICES
            self._look_text = None
            self._mark(j)
            return
        d = self.current(j)
        word, _, arg = verb.partition(" ")
        if word in (golive_ready.GO_COMMAND, golive_ready.KEY_COMMAND):
            cfg = self.cfg(j)
            if not golive_ready.applies(cfg, self.route):
                j.status = (f"{golive_ready.ROW_LABEL} is set on an image build of a "
                            "mesh; this route does not bake it")
                return
            if word == golive_ready.KEY_COMMAND:
                prov = golive_ready.get(cfg, d.name)
                if not golive_tokens.needs_token(prov):
                    j.status = (f"{d.name}: no API key to enter — "
                                + ("go live when ready is off" if not prov else
                                   f"{prov} needs none"))
                    return
                self._awaiting_key = d.name
                j.status = f"type the {golive_ready.config.GO_LIVE_TOKEN_PROMPTS[prov]} (hidden)"
                return
            try:
                prov = golive_ready.parse_provider(arg)
                golive_ready.set_provider(cfg, d.name, prov)
            except ValueError as e:
                j.status = f"{d.name}: {e}"
                return
            j.status = (f"{d.name}: {golive_ready.ROW_LABEL} -> "
                        + (prov or "off")
                        + (f" — now type {golive_ready.KEY_COMMAND} to enter its API key"
                           if golive_tokens.needs_token(prov)
                           and not golive_tokens.store().has(d.name) else ""))
            return
        if verb == TOR_COMMAND:
            # the Tor front door (#582): Domain.tor, never optional_services. The
            # mesh's own domain has none to toggle — its front door is the primary
            # onion (the GUI page shows that row as data, too).
            if d.name == _own_name(self.cfg(j)):
                j.status = (f"{d.name} is this mesh's own domain — its front door is "
                            "the mesh's own onion; nothing to toggle")
                return
            d.tor = not bool(getattr(d, "tor", False))
            j.status = f"{d.name}: {TOR_ROW_LABEL} -> {'on' if d.tor else 'off'}"
            return
        if word == PAGES_COMMAND:
            # the domain's public static pages: Domain.pages (the own domain's: cluster_pages,
            # through its view), edited through the one command layer the GUI editor shares.
            def _read(path: str) -> str:
                with open(os.path.expanduser(path), encoding="utf-8") as fh:
                    return fh.read(public_pages.HTML_MAX + 1)

            # the ORIGINAL line, not the lowercased verb: titles and bodies keep their case
            d.pages, j.status = public_pages.apply_command(
                list(getattr(d, "pages", None) or []), line.partition(" ")[2], read_file=_read)
            return
        if word == FAVICON_COMMAND:
            # the tab icon: Domain.favicon (the own domain's: cluster_favicon, through its
            # view). The ORIGINAL line, so a path keeps its case.
            d.favicon, status = favicon.apply_command(
                favicon.clean(getattr(d, "favicon", "")), line.partition(" ")[2])
            j.status = f"{d.name}: {status}"
            return
        if word == SETTINGS_COMMAND:
            # the apps' editable settings: Domain.app_attributes, through the one command layer the
            # GUI group's rules come from. The ORIGINAL line, so typed values keep their case.
            d.app_attributes, j.status = app_attributes.apply_command(
                dict(getattr(d, "app_attributes", None) or {}),
                app_attributes.editable_apps(getattr(d, "optional_services", None)),
                line.partition(" ")[2], str(d.name))
            return
        if verb == GREETER_COMMAND:
            # the public greeter: Domain.public_greeter (the own domain's: cluster_public_greeter,
            # through its view), never optional_services.
            d.public_greeter = not bool(getattr(d, "public_greeter", False))
            j.status = (f"{d.name}: {GREETER_ROW_LABEL} -> "
                        f"{'on' if d.public_greeter else 'off'}")
            return
        if verb == MENU_COMMAND:
            # the menu position: Domain.menu_placement (the own domain's: cluster_menu_placement),
            # cycled top -> left -> right -> bottom.
            d.menu_placement = menu_placement.next_after(getattr(d, "menu_placement", ""))
            j.status = (f"{d.name}: {menu_placement.ROW_LABEL} -> "
                        f"{d.menu_placement or menu_placement.DEFAULT}")
            return
        offered = _offered(d)
        try:
            n = int(line)
        except ValueError:
            j.status = f"unrecognised command: {line!r}"
            return
        if not 1 <= n <= len(offered):
            j.status = f"no such service row: {line!r}"
            return
        slug = offered[n - 1]
        chosen = set(normalise_slugs(d.optional_services))
        if slug in chosen:
            chosen.discard(slug)
        else:
            chosen.add(slug)
        # CATALOGUE order, never the order they were ticked in: the manifest key must
        # be byte-stable across a load/save round trip (core/domain_services).
        d.optional_services = normalise_slugs(chosen)
        j.status = f"{d.name}: {slug} -> {'on' if slug in chosen else 'off'}"
