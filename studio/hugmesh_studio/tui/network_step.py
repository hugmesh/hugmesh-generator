"""The Network step — the TUI twin of the anubis row on ``gui/pages/network.py`` (#384).

Only that ONE row is ported, and the screen says so: the rest of the step (domain, tailnet,
egress, security stack, the other services) keeps its defaults, as every un-ported step
does (``PendingStep``). The row is the same three-valued choice the GUI shows as a
dropdown — Default / Force on / Force off — written to the same field
(``ImageConfig.anubis``), with the same words (``config.ANUBIS_LABELS``) and the same
lock: "no services at all" replaces the list the choice rides in, so there the row reads
Default and ``config.anubis_locked`` says why. With ``--all-services`` the row offers Default
and Force off only (``config.anubis_force_on_offered``, #384 decision B).

Why it is real rather than a stub: the other half of #384 gave Studio a field that can
say "anubis off", and a face that cannot set it would leave a prod mesh's public
proof-of-work gate decided by the build's ENV with no way to say otherwise from the TUI.
"""
from __future__ import annotations

from ..core import mesh_control, pki_lan, plain_words
from ..core.config import (
    ANUBIS_CHOICES, ANUBIS_LABELS, PLATFORM_FIELD_SUPPORT, SERVICE_DESCRIPTIONS,
    UNAFFILIATED_ROLE, _OPI_NODE_PLATFORMS, anubis_force_on_offered, anubis_locked,
    anubis_shown,
    services_catalog, services_picker_hidden,
)

#: What each command word sets. Longest spelling first is irrelevant (exact match).
_WORDS = {"d": "", "default": "", "on": "on", "off": "off"}

NOT_PORTED_NOTE = ("Only the anubis row and, on a mesh, the PKI LAN address of this step "
                   "are ported to the TUI — configure the rest of it (domain, tailnet, "
                   "egress, the other services) in the GUI (python -m hugmesh_studio); "
                   "Enter keeps their defaults and continues.")


def pki_lan_lines(cfg) -> list[str]:
    """The PKI LAN address rows (mesh only) — the GUI Network page's row, same words
    (core/pki_lan.py). The line under them is what the build will refuse, if anything."""
    if getattr(cfg, "mode", "") != "mesh":
        return []
    ip = cfg.pki_lan_ip or "- (optional)"
    fixed = "yes" if cfg.pki_lan_ip_fixed else "no"
    out = ["", pki_lan.WHY,
           f"  {pki_lan.LABEL_IP}  {ip}",
           f"  fixed (static IP or DHCP reservation)  {fixed}"]
    problem = pki_lan.problem(cfg)
    if problem:
        first = problem.split(". ")[0].rstrip(".")
        out.append(f"! the build will refuse until this is set: {first}.")
    t = mesh_control.transport(cfg)
    out += ["", mesh_control.QUESTION, f"  transport  {mesh_control.LABELS[t]}"]
    if t != "lan":
        out += [mesh_control.WHY,
                f"  mint  {'yes' if cfg.mesh_control_onion_mint else 'no'}  ({mesh_control.MINT_LABEL})"]
        clash = mesh_control.name_problem(cfg)
        if clash:
            out.append(f"! the build will refuse: {clash}")
    return out


def pki_lan_feed(cfg, line: str) -> str | None:
    """Handle ``ip ADDR`` / ``ip -`` / ``fixed on|off`` on a mesh: the status line, or
    None when ``line`` is not one of these commands."""
    if getattr(cfg, "mode", "") != "mesh":
        return None
    verb, _, arg = line.strip().partition(" ")
    verb, arg = verb.lower(), arg.strip()
    if verb == "ip":
        if arg in ("", "-"):
            cfg.pki_lan_ip = ""
            return f"{pki_lan.LABEL_IP} cleared"
        err = pki_lan.ip_error(arg)
        if err:
            return f"{pki_lan.LABEL_IP} not changed: {err}"
        cfg.pki_lan_ip = pki_lan.canonical(arg)
        return f"{pki_lan.LABEL_IP} -> {cfg.pki_lan_ip}"
    if verb == "transport":
        if arg not in mesh_control.LABELS:
            return "transport takes lan, lan+onion or onion"
        cfg.mesh_control_transport = "" if arg == "lan" else arg
        if arg == "lan":
            cfg.mesh_control_onion_mint = False
        clash = mesh_control.name_problem(cfg)
        return f"transport -> {mesh_control.LABELS[arg]}" + (f" — {clash}" if clash else "")
    if verb == "mint":
        if mesh_control.transport(cfg) == "lan":
            return "mint applies to a Tor transport only (transport lan+onion|onion first)"
        cfg.mesh_control_onion_mint = arg.lower() in ("on", "yes", "y", "1")
        return "mint -> " + ("yes" if cfg.mesh_control_onion_mint else "no")
    if verb == "fixed":
        if arg.lower() in ("on", "yes", "y", "1"):
            cfg.pki_lan_ip_fixed = True
        elif arg.lower() in ("off", "no", "n", "0"):
            cfg.pki_lan_ip_fixed = False
        else:
            return "fixed takes on or off"
        return "fixed (static IP or DHCP reservation) -> " + (
            "yes" if cfg.pki_lan_ip_fixed else "no")
    return None


def node_network_feed(cfg, line: str) -> str | None:
    """Per-image Wi-Fi / VPN / PKI discovery commands (x86 + rpi5 builders), same words as the window's
    box: ``wifi SSID file PATH|open [hidden]`` · ``wifi host`` · ``wifi -`` · ``vpn host|file PATH|-`` ·
    ``deliver wifi|vpn bake|usb`` · ``discovery mdns,addr,onion`` · ``pki-addr HOST[:PORT]`` ·
    ``pki-onion NAME.onion``. Returns the status line, or None when ``line`` is none of these."""
    if (getattr(cfg, "platform", "") or "x86") not in ("x86", "rpi5"):
        return None
    parts = line.strip().split()
    if not parts:
        return None
    verb, rest = parts[0].lower(), parts[1:]
    from ..core import node_network
    if verb == "wifi":
        if rest in ([], ["-"]):
            cfg.wifi_ssid = cfg.wifi_psk_file = cfg.wifi_country = ""
            cfg.wifi_open = cfg.wifi_hidden = False
            return "wifi cleared"
        if rest[0] == "host":
            hw = node_network.host_wifi()
            if not hw:
                return "wifi not changed: this computer is not connected to a Wi-Fi network"
            d = node_network.stage_host_dir()
            try:
                node_network.NodeNetwork(wifi_source="host").stage(d)
            except node_network.NetworkError as e:
                return f"wifi not changed: {e}"
            cfg.wifi_ssid, cfg.wifi_open = hw["ssid"], hw["security"] == "open"
            cfg.wifi_psk_file = "" if cfg.wifi_open else str(d / "wifi.psk")
            return f"wifi -> {hw['ssid']} (this computer's; passphrase kept in a private file)"
        ssid, tail = rest[0], rest[1:]
        if tail[:1] == ["open"]:
            cfg.wifi_open, cfg.wifi_psk_file = True, ""
        elif tail[:1] == ["file"] and len(tail) >= 2:
            cfg.wifi_open, cfg.wifi_psk_file = False, tail[1]
        else:
            return "wifi takes: SSID file PATH | SSID open | host | -"
        cfg.wifi_ssid, cfg.wifi_hidden = ssid, "hidden" in tail
        return f"wifi -> {ssid}"
    if verb == "vpn":
        if rest in ([], ["-"]):
            cfg.vpn_conf_file = ""
            return "vpn cleared"
        if rest[0] == "host":
            if not node_network.host_vpn():
                return "vpn not changed: this computer has no active VPN"
            d = node_network.stage_host_dir()
            try:
                node_network.NodeNetwork(vpn_source="host").stage(d)
            except node_network.NetworkError as e:
                return f"vpn not changed: {e}"
            cfg.vpn_conf_file = str(d / "vpn.conf")
            return "vpn -> this computer's active VPN (config kept in a private file)"
        if rest[0] == "file" and len(rest) >= 2:
            cfg.vpn_conf_file = rest[1]
            return f"vpn -> {rest[1]}"
        return "vpn takes: host | file PATH | -"
    if verb == "deliver" and len(rest) == 2 and rest[0] in ("wifi", "vpn") and rest[1] in ("bake", "usb"):
        setattr(cfg, f"{rest[0]}_delivery", "" if rest[1] == "bake" else "usb")
        if rest[1] == "usb" and not cfg.network_stage_dir:
            cfg.network_stage_dir = str(node_network.stage_host_dir())
        return f"{rest[0]} delivered {'in the image' if rest[1] == 'bake' else 'on the KEYS stick'}"
    if verb == "discovery" and len(rest) == 1:
        m = rest[0]
        if any(x not in node_network.DISCOVERY for x in m.split(",")):
            return "discovery takes a list from mdns,addr,onion"
        cfg.discovery_methods = "" if set(m.split(",")) == set(node_network.DISCOVERY) and m == "mdns,addr,onion" else m
        return f"discovery -> {m}"
    if verb == "pki-addr" and len(rest) == 1:
        cfg.discovery_addr = "" if rest[0] == "-" else rest[0]
        return f"pki address -> {cfg.discovery_addr or 'none'}"
    if verb == "pki-onion" and len(rest) == 1:
        if rest[0] != "-" and not rest[0].endswith(".onion"):
            return "pki-onion takes NAME.onion or -"
        cfg.discovery_onion = "" if rest[0] == "-" else rest[0]
        if cfg.discovery_onion and (getattr(cfg, "mesh_control_transport", "") or "lan") == "lan":
            return f"pki onion -> {cfg.discovery_onion} (also needed: {node_network.ONION_NEEDS_TOR})"
        return f"pki onion -> {cfg.discovery_onion or 'none'}"
    return None


def brand_mirrored(cfg) -> bool:
    """True when the brand's ID, title, organisation and public apex domain are the
    superbrand's and are changed only in the superbrand step (#654, D8): a mesh image
    that is not unaffiliated. The window's Network page greys the four rows by the same
    rule, and both faces say where they are changed with :func:`brand_mirror_text`."""
    unaffiliated = (getattr(cfg, "role", "") == UNAFFILIATED_ROLE
                    or bool(getattr(cfg, "unaffiliated", False)))
    return getattr(cfg, "mode", "") == "mesh" and not unaffiliated


def brand_mirror_text() -> str:
    """The sentence both faces show over the brand rows on a mesh (they add only how
    to get there: a button in the window, ``s`` here). Why read-only and not a second
    editor: the Branding page writes its superbrand session onto the configuration on
    every Next, so an edit made on this step was silently put back on the next pass
    through Branding (measured 2026-10-21)."""
    from .superbrand_step import IDENTITY_LABELS     # lazy: keeps this import light
    sb = plain_words.term("superbrand")
    there = ", ".join(IDENTITY_LABELS[k] for k in ("id", "title", "org")) \
        + " and " + IDENTITY_LABELS["public_name"]
    return (f"On a mesh, Brand ID, Brand Title, Org and Public Apex Domain are set in "
            f"one place: the {sb} step at the top of the Branding page, where they are "
            f"called {there}. They are shown here so you can check them, and cannot be "
            "changed on this page.")


def anubis_applies(cfg) -> str:
    """"" when the anubis row applies to ``cfg``, else the reason it does not — the
    same cases the GUI row is absent for: a platform whose builder parses no
    ``--optional-services``, and an image whose cluster-services picker the GUI hides
    (``config.services_picker_hidden``: the unaffiliated role, or a standalone
    CLIENT-class desktop). A standalone rpi5 'generic' is a cluster node that bakes the
    tree, so the row applies there, as it does on the GUI."""
    if (getattr(cfg, "platform", "") or "x86") not in PLATFORM_FIELD_SUPPORT["anubis"]:
        return f"the {cfg.platform} builder has no --optional-services"
    if services_picker_hidden(cfg):
        return "this image bakes no cluster services"
    # An Orange Pi DESKTOP row: its builder takes no --optional-services (only the
    # Orange Pi node roles do) — the GUI offers it no services either.
    if (getattr(cfg, "platform", "") or "x86") in _OPI_NODE_PLATFORMS and not services_catalog(cfg):
        return f"the {cfg.platform} desktop bakes no cluster services (only its node roles do)"
    return ""


class NetworkScreen:
    """``1`` cycles the anubis row; ``default`` / ``on`` / ``off`` set it; Enter continues.
    Enter also settles the field: a row that does not apply, or is locked by a whole-set
    selection, collects Default (the GUI's ``validatePage`` does the same)."""

    slug = "network"
    title = "Network"

    def enter(self, j) -> None:  # noqa: ARG002 — protocol signature
        return None

    @staticmethod
    def _state(cfg) -> tuple[str, str]:
        """``(value shown, why it cannot be changed or "")``."""
        why = anubis_applies(cfg)
        if why:
            return "", why
        if anubis_locked(cfg.optional_services):
            return "", ("locked by the no-optional-services selection — pick services "
                        "individually in the GUI to force it")
        shown = anubis_shown(cfg)
        if shown == "on" and not anubis_force_on_offered(cfg.optional_services):
            return "", ""
        return shown, ""

    def lines(self, j) -> list[str]:
        from . import model
        value, why = self._state(j.cfg)
        label = ANUBIS_LABELS[value] + (f" ({why})" if why else "")
        out = [NOT_PORTED_NOTE, ""]
        mirror = brand_mirrored(j.cfg)
        if mirror:
            cfg = j.cfg
            out += [brand_mirror_text(),
                    f"  Brand ID {cfg.brand or '-'} · Brand Title {cfg.brand_title or '-'}"
                    f" · Org {cfg.org or '-'} · Public Apex Domain "
                    f"{cfg.cluster_domain or '-'}",
                    f"  Type s to go back to the {plain_words.term('superbrand')} step; "
                    "Enter on Branding brings you back here.", ""]
        out += [*model.format_table(["#", "service", "choice"], [["1", "anubis", label]]),
                "", SERVICE_DESCRIPTIONS["anubis"], ""]
        out.append("Default leaves anubis to the build; Force on and Force off say it "
                   "either way." if not why else
                   "This row cannot be changed here: " + why + ".")
        pki = pki_lan_lines(j.cfg)
        out += pki
        out.append("commands: 1=cycle · default · on · off"
                   + (" · ip ADDR · fixed on|off · transport lan|lan+onion|onion · mint on|off" if pki else "")
                   + (f" · s={plain_words.term('superbrand')} step" if mirror else "")
                   + " · Enter=continue")
        return out

    def prompt(self, j) -> str:  # noqa: ARG002
        return "network> "

    def feed(self, j, line: str) -> None:
        cfg = j.cfg
        word = line.strip().lower()
        if word == "":
            if self._state(cfg)[1] or (cfg.anubis == "on"
                                       and not anubis_force_on_offered(cfg.optional_services)):
                cfg.anubis = ""
            j.advance()
            return
        pki_status = pki_lan_feed(cfg, line)
        if pki_status is not None:
            j.status = pki_status
            return
        nn_status = node_network_feed(cfg, line)
        if nn_status is not None:
            j.status = nn_status
            return
        if word == "s" and brand_mirrored(cfg):
            # the window's "Go back to the superbrand step" button: Branding, with the
            # superbrand step open over it (Enter there walks forward to here again)
            j.goto("branding")
            j.screen().feed(j, "s")
            return
        value, why = self._state(cfg)
        if why:
            j.status = f"anubis: not changed — {why}"
            return
        offered = [v for v in ANUBIS_CHOICES
                   if v != "on" or anubis_force_on_offered(cfg.optional_services)]
        if word == "1":
            new = offered[(offered.index(value) + 1) % len(offered)]
        elif word in _WORDS:
            new = _WORDS[word]
            if new not in offered:
                j.status = ("anubis: not changed — Force on is not offered with every "
                            "user-level service; Default or off are")
                return
        else:
            j.status = (f"unrecognised command: {line.strip()!r} "
                        "(1 cycles; default, on or off sets it; Enter continues)")
            return
        cfg.anubis = new
        j.status = f"anubis -> {ANUBIS_LABELS[new]}"
