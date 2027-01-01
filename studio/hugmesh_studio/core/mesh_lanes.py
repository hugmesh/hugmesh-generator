"""The lane cards of the Studio's Mesh panel (#1571 phase 2) — Qt-free.

One card per lane a local mesh can run on: the Docker compose stack, the Kubernetes
(kind) DevOps lane and the emulated devices. Each card says, in one line, whether the
lane runs and how much of it is ready, and which of its controls may run now and why
not. The GUI (gui/pages/_lane_cards.py) only draws what this module decides, so a
text face can show the same words.

WHERE THE FACTS COME FROM. The compose and kind cards read the running-mesh monitor's
snapshot (``core.mesh_monitor.MonitorSnapshot``): its two ``LaneState`` tri-states and
its rows. Nothing here runs a command. A lane whose state could not be established
(``running is None``) reads "Not known", never "Stopped" (the monitor's I5 rule), and
its Restart is refused with the reason. The devices card reads the emulated-device
registry records (``core.qemu_devices.Device``) it is handed.

WHAT RESTART MEANS ON EACH LANE.

* Docker compose: every container of the lane, restarted in place in dependency order
  (``mesh_controls.lane_plan`` / ``run_lane_action``), databases before what waits on
  them. Volumes, images and the compose project are untouched.
* Kubernetes (kind): ``make kind-halt`` then ``make kind-resume`` — the lane's own
  non-destructive stop and its exact undo. No pod is deleted through the API and no
  spec is edited, so ArgoCD has nothing to revert, and the cluster, its volumes and
  its Vault KV stay. Refused on a halted lane (Resume is the control for that) and
  when the halt record could not be read.
* Emulated devices: not offered here. A device boots from its build session's
  artifacts and its web tunnels belong to the Emulate a mesh screen, so that screen
  starts and stops them; the card says so.
"""
from __future__ import annotations

from dataclasses import dataclass

LANE_COMPOSE = "compose"
LANE_KIND = "kind"
LANE_DEVICES = "devices"
LANES = (LANE_COMPOSE, LANE_KIND, LANE_DEVICES)

TITLES = {
    LANE_COMPOSE: "Docker compose",
    LANE_KIND: "Kubernetes (kind)",
    LANE_DEVICES: "Emulated devices",
}

#: The tooltip of each card's Restart (the compose and kind lanes).
RESTART_TIPS = {
    LANE_COMPOSE: (
        "Restart every container of the Docker compose lane in place, one at a time, "
        "databases before the services that wait for them (`docker restart` per "
        "container). Volumes, images and the compose project are kept. The run log "
        "names each container and how it went."),
    LANE_KIND: (
        "Restart the Kubernetes lane: `make kind-halt` then `make kind-resume`, the "
        "lane's own stop and its exact undo. Nothing is deleted: the cluster, its "
        "volumes, its Vault KV and its accounts stay, and ArgoCD auto-sync comes back "
        "as it was."),
}

#: Why the devices card has no Start, Stop or Restart of its own.
DEVICES_NOTE = ("Emulated devices start and stop on the Emulate a mesh screen, which "
                "knows each device's build and closes its web tunnels.")

_NOT_KNOWN = "whether this lane runs is not known yet"


@dataclass(frozen=True)
class LaneCard:
    """What one lane card shows. ``state`` is a status glyph key (the monitor's and
    the progress page's: ok | running | failed | stopped | queued)."""
    lane: str
    title: str
    state: str
    status: str
    counts: str = ""
    detail: str = ""
    ready: int = 0
    total: int = 0
    running: bool | None = None
    halted: bool | None = None
    #: "" when the card's Restart may run now, else the sentence saying why not.
    restart_refusal: str = ""

    @property
    def headline(self) -> str:
        """The card's one status line: "Running · 38/40 ready"."""
        return f"{self.status} · {self.counts}" if self.counts else self.status


def lane_counts(snapshot, lane: str) -> tuple[int, int]:
    """``(ready, total)`` for ONE lane, counted exactly as the monitor's own headline
    (``MonitorSnapshot.ready_counts``): finished one-shots and Ingress rows are left
    out of both numbers."""
    units = getattr(snapshot, "units", ()) or ()
    counted = [u for u in units if u.lane == lane and u.state != "completed"
               and u.owner != "Ingress"]
    return sum(1 for u in counted if u.ready), len(counted)


def _lane_state(snapshot, lane: str):
    return getattr(snapshot, lane, None) if snapshot is not None else None


def _counts_text(ready: int, total: int) -> str:
    return f"{ready}/{total} ready" if total else ""


def _running_state(ready: int, total: int) -> str:
    if total and ready == total:
        return "ok"
    if total and ready == 0:
        return "failed"
    return "running"


def compose_card(snapshot, *, busy: str = "") -> LaneCard:
    """The Docker compose lane's card from a monitor snapshot (None: nothing read)."""
    st = _lane_state(snapshot, LANE_COMPOSE)
    title = TITLES[LANE_COMPOSE]
    running = getattr(st, "running", None)
    detail = getattr(st, "error", "") or getattr(st, "detail", "")
    if snapshot is None:
        detail = "no snapshot has been taken yet"
    if running is None:
        return LaneCard(LANE_COMPOSE, title, "queued", "Not known", "", detail,
                        running=None,
                        restart_refusal=f"{_NOT_KNOWN} ({detail})" if detail
                        else _NOT_KNOWN)
    if not running:
        return LaneCard(LANE_COMPOSE, title, "stopped", "Stopped", "", detail,
                        running=False,
                        restart_refusal="this lane is not running — nothing to restart")
    ready, total = lane_counts(snapshot, LANE_COMPOSE)
    return LaneCard(LANE_COMPOSE, title, _running_state(ready, total), "Running",
                    _counts_text(ready, total), detail, ready, total, running=True,
                    restart_refusal=_busy(busy))


def kind_card(snapshot, *, busy: str = "") -> LaneCard:
    """The Kubernetes (kind) lane's card. A halted lane still reads running=True (the
    halt keeps the cluster), so ``halted`` decides between "Running" and "Halted"."""
    st = _lane_state(snapshot, LANE_KIND)
    title = TITLES[LANE_KIND]
    running = getattr(st, "running", None)
    halted = getattr(st, "halted", None)
    detail = getattr(st, "error", "") or getattr(st, "detail", "")
    if snapshot is None:
        detail = "no snapshot has been taken yet"
    if running is None:
        return LaneCard(LANE_KIND, title, "queued", "Not known", "", detail,
                        running=None, halted=halted,
                        restart_refusal=f"{_NOT_KNOWN} ({detail})" if detail
                        else _NOT_KNOWN)
    if not running:
        return LaneCard(LANE_KIND, title, "stopped", "Stopped", "", detail,
                        running=False, halted=halted,
                        restart_refusal="this lane is not running — nothing to restart")
    ready, total = lane_counts(snapshot, LANE_KIND)
    if halted is True:
        return LaneCard(LANE_KIND, title, "stopped", "Halted",
                        _counts_text(ready, total), detail, ready, total, running=True,
                        halted=True,
                        restart_refusal="this lane is halted — Resume DevOps lane "
                                        "brings it back")
    refusal = _busy(busy)
    if not refusal and halted is None:
        refusal = ("whether this lane is halted could not be read, so a halt and "
                   "resume could undo someone else's halt — `make kind-halt-status` "
                   "says what is recorded")
    return LaneCard(LANE_KIND, title, _running_state(ready, total), "Running",
                    _counts_text(ready, total), detail, ready, total, running=True,
                    halted=halted, restart_refusal=refusal)


def devices_card(devices) -> LaneCard:
    """The emulated devices' card from the device registry (``qemu_devices.Device``
    records; None: the registry was not read). Read-only: see :data:`DEVICES_NOTE`."""
    title = TITLES[LANE_DEVICES]
    if devices is None:
        return LaneCard(LANE_DEVICES, title, "queued", "Not known",
                        detail="the device registry has not been read yet",
                        restart_refusal=DEVICES_NOTE)
    devices = list(devices)
    live = [d for d in devices if getattr(d, "is_running", False)]
    lines = [f"{getattr(d, 'label', '') or '?'}: {getattr(d, 'state', '') or 'stopped'}"
             for d in devices]
    detail = "\n".join(lines) if lines else "no emulated device is registered"
    if not live:
        return LaneCard(LANE_DEVICES, title, "stopped", "Stopped", "", detail,
                        running=False, restart_refusal=DEVICES_NOTE)
    up = sum(1 for d in live if getattr(d, "state", "") == "running")
    return LaneCard(LANE_DEVICES, title, _running_state(up, len(live)), "Running",
                    f"{up}/{len(live)} up", detail, up, len(live), running=True,
                    restart_refusal=DEVICES_NOTE)


def _busy(busy: str) -> str:
    return f"still running: {busy} — one action at a time" if busy else ""


def lane_cards(snapshot, devices=None, *, busy: str = "") -> tuple[LaneCard, ...]:
    """The three cards, in the panel's order. ``busy`` is the label of the verb in
    flight ("" when none): Restart is refused while one runs."""
    return (compose_card(snapshot, busy=busy), kind_card(snapshot, busy=busy),
            devices_card(devices))
