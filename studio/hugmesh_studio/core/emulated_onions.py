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
"""
from __future__ import annotations

import re
import shlex
import subprocess
import time
from dataclasses import dataclass, field

from . import golive_target, qemu_devices
from .domain_services import TOR_SLUG_RE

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
