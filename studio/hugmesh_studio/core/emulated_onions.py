"""The Tor onions an EMULATED mesh node published (#1179).

A guest's reconciler exports its onions to ``/var/lib/hugmesh/tor/hostname`` (the
mesh's own, the primary) and ``/var/lib/hugmesh/tor/<slug>.hostname`` (one per
domain), see docs/TOR-HIDDEN-SERVICE.md. That directory is root-only (0700), so the
read goes over the device's own ssh channel (the one ``golive_target`` already
builds for a QEMU device) and climbs to root with ``sudo -n`` only when the login
cannot read it itself.

The emulation screens (GUI and text UI) show what this module reads. Four honest
answers, never an empty cell:

* ``ok``           at least one v3 onion was read;
* ``not_exported`` the directory is readable and holds no onion yet (on first boot
                   the reconciler exports on its second run, #898);
* ``unreadable``   the files could not be read as this login and ``sudo -n`` was
                   refused. That is NOT "no onion": it says only that we could not look;
* ``error``        the ssh call failed or its answer was cut short.

Freshness (the #581 rule, emulation half): an onion is only current while the
device that published it is running. :func:`stale_note` says so for a report read
from a device that has stopped since.

A NEW ADDRESS FOR ONE DOMAIN (#1642). :func:`rotate` runs the node's own
``hugmesh-tor-rotate --yes <slug>`` (specs/usr/sbin/hugmesh-tor-rotate, PR 1738) over
the same ssh channel, as root through ``sudo -n``. ``--yes`` skips the command's own
terminal questions because the screens have already asked twice: the button, then
"Make a new address" under :data:`onion_renew.CONFIRM_SENTENCE` (the words the local
Docker mesh uses). The mesh's own (primary) onion is refused here before anything
runs, as the node command refuses it. Key material never crosses the channel; only
the command's ``ROTATED <slug> <old> -> <new>`` line is read back.
"""
from __future__ import annotations

import re
import shlex
import subprocess
import time
from dataclasses import dataclass, field

from . import golive_target, qemu_devices
from .domain_services import TOR_SLUG_RE
from .onion_renew import CONFIRM_SENTENCE, RenewOutcome  # noqa: F401 — the screens' words

ONION_DIR = "/var/lib/hugmesh/tor"
ONION_V3_RE = re.compile(r"^[a-z2-7]{56}\.onion$")

STATE_OK = "ok"
STATE_NOT_EXPORTED = "not_exported"
STATE_UNREADABLE = "unreadable"
STATE_ERROR = "error"

#: The loop that lists the exported files. A file the login cannot read is named,
#: with a marker in place of its content, so it is never mistaken for an empty one.
_LIST = (f'for f in {ONION_DIR}/hostname {ONION_DIR}/*.hostname; do '
         '[ -f "$f" ] || continue; echo "::tor ${f##*/}"; '
         'if [ -r "$f" ]; then cat "$f"; else echo "::unreadable-file"; fi; echo; done')

#: POSIX sh for the guest's /bin/sh. ``::absent`` only when the parent directory
#: can be searched and the export directory really is not there; a directory we
#: cannot look into is ``::unreadable``, never "absent".
_SCRIPT = (
    f'd={ONION_DIR}; L={shlex.quote(_LIST)}; '
    'if [ -x "${d%/*}" ] && [ ! -e "$d" ]; then echo ::absent; '
    'elif [ -r "$d" ] && [ -x "$d" ]; then echo ::as-login; sh -c "$L"; '
    'elif sudo -n true 2>/dev/null; then echo ::as-root; sudo -n sh -c "$L"; '
    'else echo ::unreadable; fi; echo ::end')


@dataclass(frozen=True)
class Onion:
    """One exported onion. ``slug`` is "" for the mesh's own (primary) onion."""
    slug: str
    address: str

    @property
    def primary(self) -> bool:
        return not self.slug

    @property
    def url(self) -> str:
        return f"https://{self.address}/"


@dataclass
class OnionReport:
    label: str
    state: str = STATE_ERROR
    onions: list[Onion] = field(default_factory=list)
    error: str = ""
    as_root: bool = False
    #: Files that exist but could not be read (named, never dropped silently).
    unreadable_files: list[str] = field(default_factory=list)
    #: Files whose content is not a v3 onion (skipped, as the docker lane does).
    rejected_files: list[str] = field(default_factory=list)
    user: str = ""
    read_at: float = 0.0
    #: The device's own ``started_at`` when the read was made: a report is current
    #: only for that same run of that device.
    device_started_at: str = ""


def read_argv(dev: qemu_devices.Device) -> list[str]:
    """``ssh … <login>@127.0.0.1 'sh -c …'``: the same channel, options and refusals
    as the Go-Live probe. Raises ValueError when the device has no ssh channel."""
    target = golive_target.target_from_device(dev)
    return golive_target.remote_argv(target, ["sh", "-c", _SCRIPT])


def parse(text: str, label: str = "", user: str = "") -> OnionReport:
    rep = OnionReport(label=label, user=user)
    section = ""
    files: dict[str, list[str]] = {}
    mode = ""
    ended = False
    for raw in (text or "").splitlines():
        line = raw.rstrip("\r")
        if line in ("::absent", "::as-login", "::as-root", "::unreadable"):
            mode = line[2:]
            section = ""
            continue
        if line == "::end":
            ended = True
            break
        if line.startswith("::tor "):
            section = line[6:].strip()
            files.setdefault(section, [])
            continue
        if section:
            files[section].append(line)
    if not ended:
        rep.error = "the answer was cut short"
        return rep
    rep.as_root = mode == "as-root"
    if mode == "unreadable":
        rep.state = STATE_UNREADABLE
        return rep
    primary: list[Onion] = []
    per_domain: list[Onion] = []
    for name, lines in files.items():
        if name == "hostname":
            slug = ""
        elif name.endswith(".hostname") and TOR_SLUG_RE.match(name[:-len(".hostname")]):
            slug = name[:-len(".hostname")]
        else:
            continue
        if "::unreadable-file" in lines:
            rep.unreadable_files.append(name)
            continue
        addr = "".join("".join(lines).split())
        if not ONION_V3_RE.match(addr):
            rep.rejected_files.append(name)
            continue
        (primary if not slug else per_domain).append(Onion(slug, addr))
    rep.onions = primary + sorted(per_domain, key=lambda o: o.slug)
    if rep.onions:
        rep.state = STATE_OK
    elif rep.unreadable_files:
        rep.state = STATE_UNREADABLE
    else:
        rep.state = STATE_NOT_EXPORTED
    return rep


def read(dev: qemu_devices.Device, run=None, timeout: float = 30,
         clock=time.time) -> OnionReport:
    """One read-only ssh round trip. Never raises: a failed call is an ``error``
    report that says why."""
    run = run or subprocess.run
    user = dev.ssh_user or "the login"
    base = OnionReport(label=dev.label, user=user, read_at=clock(),
                       device_started_at=dev.started_at)
    if not dev.is_running:
        base.error = f"{dev.label} is not running"
        return base
    if dev.ssh_host_port <= 0:
        base.error = f"{dev.label} published no ssh port, so there is no channel to it"
        return base
    if not dev.ssh_key or not dev.ssh_user:
        base.error = f"{dev.label}'s record names no ssh key or user, so there is no channel to it"
        return base
    try:
        argv = read_argv(dev)
    except ValueError as e:
        base.error = str(e)
        return base
    try:
        r = run(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                stderr=subprocess.PIPE, text=True, timeout=timeout)
    except (OSError, subprocess.SubprocessError) as e:
        base.error = f"ssh to {dev.label} failed: {e}"
        return base
    if r.returncode != 0:
        err = (r.stderr or "").strip().splitlines()
        base.error = (f"ssh to {dev.label} failed (exit {r.returncode})"
                      + (f": {err[-1]}" if err else ""))
        return base
    rep = parse(r.stdout or "", label=dev.label, user=user)
    rep.read_at = base.read_at
    rep.device_started_at = dev.started_at
    return rep


def stale_note(rep: OnionReport, dev: qemu_devices.Device | None) -> str:
    """Why ``rep`` no longer describes ``dev``; "" while it does. An onion read from
    a device that has stopped, or from an earlier run of it, is stale."""
    if dev is None:
        return "the device is gone, so these onions are stale"
    if not dev.is_running:
        return f"{dev.label} has stopped since this was read, so these onions are stale"
    if rep.device_started_at and dev.started_at and rep.device_started_at != dev.started_at:
        return "read from an earlier run of this device, so these onions are stale"
    return ""


def describe(rep: OnionReport) -> list[str]:
    """The words both screens show: one line per onion (primary first), or one line
    saying why there is none. Never an empty list."""
    if rep.state == STATE_ERROR:
        return [f"could not read the onions: {rep.error or 'unknown error'}"]
    if rep.state == STATE_UNREADABLE:
        return [f"the onion files under {ONION_DIR} were unreadable as {rep.user} "
                "(root-only, and sudo asked for a password). This does not mean "
                "there is no onion."]
    if rep.state == STATE_NOT_EXPORTED:
        line = ("tor has not exported an onion yet (on first boot the reconciler "
                "exports it on its second run)")
        if rep.rejected_files:
            line += f"; skipped {', '.join(rep.rejected_files)}: not a v3 onion"
        return [line]
    out = []
    for o in rep.onions:
        out.append(f"{'mesh (primary)' if o.primary else o.slug}: {o.url}")
    if rep.unreadable_files:
        out.append(f"unreadable as {rep.user}: {', '.join(rep.unreadable_files)}")
    return out


# ── a new address for one domain (#1642) ─────────────────────────────────────────
#: The node's command, resolved through sudo's secure_path (/usr/sbin).
ROTATE_COMMAND = "hugmesh-tor-rotate"
#: Tor can take a while to publish the new name; the node command waits for it.
ROTATE_TIMEOUT_S = 240
_ROTATED_RE = re.compile(r"^ROTATED (\S+) ([a-z2-7]{56}\.onion) -> ([a-z2-7]{56}\.onion)$",
                         re.M)


def rotate_refusal(dev: qemu_devices.Device | None, slug: str) -> str:
    """Why ``slug`` on ``dev`` cannot get a new address from here; "" when it can."""
    if not slug:
        return ("The mesh's own (primary) Tor address is not a domain's address, and "
                "the node does not give it a new one. Nothing was changed.")
    if not TOR_SLUG_RE.match(slug):
        return f"'{slug}' is not a Tor domain key name. Nothing was changed."
    if dev is None:
        return "The device is gone, so there is no channel to it."
    if not dev.is_running:
        return f"{dev.label} is not running. Start it first."
    if dev.ssh_host_port <= 0 or not dev.ssh_key or not dev.ssh_user:
        return f"{dev.label} has no ssh channel, so the node cannot be asked."
    return ""


def rotate_argv(dev: qemu_devices.Device, slug: str) -> list[str]:
    """``ssh … sudo -n hugmesh-tor-rotate --yes <slug>``. Raises ValueError for a slug
    or device :func:`rotate_refusal` refuses."""
    why = rotate_refusal(dev, slug)
    if why:
        raise ValueError(why)
    target = golive_target.target_from_device(dev)
    return golive_target.remote_argv(target, ["sudo", "-n", ROTATE_COMMAND, "--yes", slug])


def rotate(dev: qemu_devices.Device, slug: str, run=None,
           timeout: float = ROTATE_TIMEOUT_S) -> RenewOutcome:
    """Give the Tor domain ``slug`` of the running device ``dev`` a new onion address.
    Blocking (the node waits for tor to publish the new name); never raises."""
    run = run or subprocess.run
    why = rotate_refusal(dev, slug)
    if why:
        return RenewOutcome(False, why)
    try:
        argv = rotate_argv(dev, slug)
    except ValueError as e:
        return RenewOutcome(False, str(e))
    try:
        r = run(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                stderr=subprocess.PIPE, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return RenewOutcome(False, f"{dev.label} did not answer within "
                                   f"{int(timeout // 60)} minutes. The node's "
                                   "/var/log/hugmesh-tor-reconcile.log says whether the "
                                   "old address is still served.")
    except (OSError, subprocess.SubprocessError) as e:
        return RenewOutcome(False, f"ssh to {dev.label} failed: {e}")
    out, err = r.stdout or "", (r.stderr or "").strip()
    last = err.splitlines()[-1] if err else ""
    if r.returncode == 0:
        m = _ROTATED_RE.search(out)
        if not m or m.group(1) != slug:
            return RenewOutcome(False, f"{dev.label} answered, but not with a new address "
                                       "this Studio can read; nothing is shown.")
        return RenewOutcome(True, f"{slug} has a new Tor address on {dev.label}. The old "
                                  "one no longer works; its key is kept for 7 days on "
                                  "the node.", old=m.group(2), new=m.group(3))
    if "password is required" in err or "a terminal is required" in err:
        return RenewOutcome(False, f"sudo on {dev.label} asked for a password, so the "
                                   "command was not run. Nothing was changed.")
    if r.returncode == 127 or "command not found" in err:
        return RenewOutcome(False, f"{dev.label}'s image is older than this Studio and has "
                                   f"no {ROTATE_COMMAND}. Build the image again, then try "
                                   "again.")
    if r.returncode == 255:
        return RenewOutcome(False, f"ssh to {dev.label} failed (exit 255)"
                                   + (f": {last}" if last else "") + ".")
    words = {
        2: f"{slug} is not one of {dev.label}'s Tor domains. Nothing was changed.",
        3: "Another new address is being made right now. Wait for it, then try again.",
        4: f"{slug}'s Tor address is not published yet, so there is nothing to replace.",
        5: f"No new address was made for {slug}; its old address is served again.",
    }
    return RenewOutcome(False, words.get(r.returncode,
                                         f"{dev.label} refused (exit {r.returncode})."
                                         + (f" {last}" if last else "")))


def renamed(rep: OnionReport, slug: str, new: str) -> OnionReport:
    """``rep`` with ``slug``'s address replaced by ``new`` (a successful rotation), so the
    screens show the new name without a second read."""
    onions = [Onion(o.slug, new) if (o.slug == slug and slug) else o for o in rep.onions]
    return OnionReport(label=rep.label, state=rep.state, onions=onions, error=rep.error,
                       as_root=rep.as_root, unreadable_files=list(rep.unreadable_files),
                       rejected_files=list(rep.rejected_files), user=rep.user,
                       read_at=rep.read_at, device_started_at=rep.device_started_at)
