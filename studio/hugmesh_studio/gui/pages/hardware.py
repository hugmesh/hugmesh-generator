"""HardwarePage — the this-machine scan and the GPU/radio/kernel TUNING knobs.

The machine-defining PROFILE PRESET moved to the RolePage's x86 machine card (spec fold
2): the target machine is chosen in ONE place. The GPU/Wi-Fi/Bluetooth/kernel controls
here are TUNING (the profile only pre-fills them), and the this-machine scan stays.

DECISION 2(a), operator report 2026-08-26 ("asking same questions seemingly multiple
times"): the scan below is now the ONLY scanner in the flow. RolePage used to offer a
second one, a synthetic ``this-machine-scan`` row in the machine-profile combo that ran
the same ``hw_scan.scan()`` and printed the same summary one page earlier — the same
question on two consecutive screens. The RolePage copy went (with its
specs-x86/hwprofiles/profiles.json entry and its output label); this one stayed, because
THIS is the page that owns the three fields a scan writes (GPU driver, Wi-Fi, Bluetooth)
and finalises them into the argv. Anything that re-adds a scan trigger elsewhere is
re-opening the duplicate."""
from __future__ import annotations

from ..qt import QtCore, QtWidgets, Signal
from ...core import extra_drivers as xd
from ...core import hw_scan
from ...core.config import GPU_DRIVER_ALIASES, GPU_DRIVER_CHOICES, image_class
from ._gating import clear_unsupported, gate_widgets
from ._widgets import _row, own_probe
from ._widgets import fold_into
from ._scroll import scrollable


class _ScanWorker(QtCore.QThread):
    """Run ``hw_scan.scan()`` OFF the GUI thread.

    On Windows the scan is one PowerShell start with a 45 s ceiling (a cold start alone
    measured 6-19 s), and on Linux each ``lspci`` call has a 15 s one; inline, either is
    a frozen window with no way to cancel or close. The same one-shot probe shape as
    keyzip._FetchWorker. Emits (scan, error) — exactly one of them set. Never raises:
    an exception escaping QThread.run would be lost and leave the button greyed."""
    done = Signal(object, str)

    def run(self):                              # noqa: D102 — QThread contract
        try:
            self.done.emit(hw_scan.scan(), "")
        except Exception as e:                  # noqa: BLE001 — a probe must never die
            self.done.emit(None, f"{type(e).__name__}: {e}")


class HardwarePage(QtWidgets.QWizardPage):
    def __init__(self, wiz):
        super().__init__()
        self.wiz = wiz
        #: the in-flight machine scan (None = idle) — see _scan.
        self._scan_worker: _ScanWorker | None = None
        #: the scan-written fields as they were when the scan started (None = no scan
        #: in flight) — see _scanned. Its own flag, not the worker's isRunning():
        #: _scanned is delivered before the worker's thread has quite finished.
        self._scan_from: dict | None = None
        self.setTitle("Target hardware")
        self.setSubTitle("Tune the GPU, Wi-Fi/Bluetooth and kernel for the target — "
                         "or scan this machine to autofill them. The machine profile "
                         "preset is chosen with the machine on the earlier step.")
        lay = scrollable(self)

        self.scan_btn = QtWidgets.QPushButton("Scan THIS machine")
        self.scan_btn.clicked.connect(self._scan)
        lay.addWidget(self.scan_btn)
        self.scan_out = QtWidgets.QLabel("")
        self.scan_out.setWordWrap(True)
        self.scan_out.setStyleSheet("color: #3f5b8c;")
        lay.addWidget(self.scan_out)

        # the builder's FULL documented --gpu-driver matrix (canonical names; the
        # builder's vendor aliases like "intel" are normalized via _set_gpu below)
        self.gpu = QtWidgets.QComboBox()
        self.gpu.addItems(list(GPU_DRIVER_CHOICES))
        lay.addWidget(_row("GPU driver", self.gpu))
        # --nvidia-cuda (G33): CUDA bake for GPU/edge-AI images. The builder
        # hard-errors on an EXPLICIT non-nvidia driver (and implies nvidia when the
        # driver is unset), so the checkbox greys out under a contradicting driver
        # pick instead of shipping the dead pair to a 1-second dispatch death —
        # scope_violations() is the same rule for the widgetless JSON channels.
        self.nvidia_cuda = QtWidgets.QCheckBox(
            "Bake the CUDA toolkit (--nvidia-cuda — needs GPU driver 'nvidia', the proprietary one)")
        lay.addWidget(self.nvidia_cuda)
        self.gpu.currentTextChanged.connect(self._gate_cuda)
        self._gate_cuda(self.gpu.currentText())
        self.wifi = QtWidgets.QCheckBox("Enable Wi-Fi (on by default for a desktop image, off for a cluster node)")
        self.wifi_off = QtWidgets.QCheckBox("Lock Wi-Fi off (desktop images)")
        self.wifi_off.setToolTip("--disable-wifi: the radio is blocked and its kernel modules are blacklisted")
        # one of the two at most
        self.wifi.toggled.connect(lambda on: on and self.wifi_off.setChecked(False))
        self.wifi_off.toggled.connect(lambda on: on and self.wifi.setChecked(False))
        self.bt = QtWidgets.QCheckBox("Enable Bluetooth (off by default — hardened)")
        self.builtin = QtWidgets.QCheckBox("Compile most everything into the kernel (built-in, not modules)")
        lay.addWidget(self.wifi)
        lay.addWidget(self.wifi_off)
        lay.addWidget(self.bt)
        lay.addWidget(self.builtin)
        # Firmware + "Additional drivers" (desktop/laptop images). The firmware package
        # carries the Wi-Fi/Bluetooth/webcam/touchpad-controller blobs, so it is ON unless
        # the operator wants a smaller image. The driver sets add the rarer radios, cameras
        # and input families (kernel modules + userland) on top of the defaults the desktop
        # kernels already have (touchpads, Logitech HID++, UVC webcams, Wi-Fi, Bluetooth).
        self.linux_firmware = QtWidgets.QCheckBox("Include linux-firmware (default on)")
        self.linux_firmware.setToolTip(
            "--linux-firmware: Wi-Fi, Bluetooth, camera and touchpad-controller firmware "
            "for desktop/laptop images")
        self.linux_firmware.setChecked(True)
        lay.addWidget(self.linux_firmware)
        self.drivers_box = QtWidgets.QGroupBox("Additional drivers (desktop/laptop images)")
        dl = QtWidgets.QVBoxLayout(self.drivers_box)
        self.driver_checks: dict[str, QtWidgets.QCheckBox] = {}
        for did, desc in xd.EXTRA_DRIVERS:
            cb = QtWidgets.QCheckBox(did)
            cb.setToolTip(f"--extra-drivers {did}: {desc}")
            self.driver_checks[did] = cb
            dl.addWidget(cb)
        fold_into(lay, self.drivers_box)
        # ARM kernel/board overrides (G37) — per-field gated below: -c/-d are
        # all-ARM, --dtb is frite/jetson/orangepi*, --dtb-prefix/--kernel-img/
        # --pcie-gen3 are rpi5-family; the whole box hides on x86.
        self.arm_box = QtWidgets.QGroupBox("ARM kernel/board overrides (advanced)")
        al = QtWidgets.QVBoxLayout(self.arm_box)
        self.cpu = QtWidgets.QLineEdit()
        self.cpu.setPlaceholderText("Kernel/toolchain CPU (leave blank for the builder default)")
        self.cpu.setToolTip("Overrides the kernel/toolchain CPU — the -c/--cpu builder flag.")
        self.defconfig = QtWidgets.QLineEdit()
        self.defconfig.setPlaceholderText("Kernel defconfig (leave blank for the builder default)")
        self.defconfig.setToolTip("Overrides the kernel defconfig — the -d/--defconfig builder flag.")
        self.dtb = QtWidgets.QLineEdit()
        self.dtb.setPlaceholderText("Device-tree blob (frite / jetson / orangepi boards)")
        self.dtb.setToolTip("Device-tree blob to boot — the --dtb builder flag.")
        self.dtb_prefix = QtWidgets.QLineEdit()
        self.dtb_prefix.setPlaceholderText("Device-tree directory prefix (Raspberry Pi 5 family)")
        self.dtb_prefix.setToolTip("Device-tree path prefix — the --dtb-prefix builder flag.")
        self.kernel_img = QtWidgets.QLineEdit()
        self.kernel_img.setPlaceholderText("Kernel image name, e.g. kernel_2712.img (Raspberry Pi 5 family)")
        self.kernel_img.setToolTip("Boot kernel image filename — the --kernel-img builder flag.")
        self.pcie_gen3 = QtWidgets.QCheckBox(
            "PCIe Gen3 (--pcie-gen3 — Pi 5 NVMe; the builder warns+ignores it on rpi4/rpi3 boards)")
        al.addWidget(_row("CPU", self.cpu))
        al.addWidget(_row("Defconfig", self.defconfig))
        al.addWidget(_row("DTB", self.dtb))
        al.addWidget(_row("DTB prefix", self.dtb_prefix))
        al.addWidget(_row("Kernel image", self.kernel_img))
        al.addWidget(self.pcie_gen3)
        fold_into(lay, self.arm_box)
        lay.addStretch(1)

    def _set_gpu(self, value):
        """Select a combo entry; builder vendor aliases (hwprofiles say 'intel')
        normalize to the canonical id so they can't silently fail to match."""
        self.gpu.setCurrentText(GPU_DRIVER_ALIASES.get(value, value) or "auto")

    def _gate_cuda(self, driver: str):
        """Grey out (and clear) the CUDA checkbox under a driver that contradicts it.
        CUDA needs the proprietary 'nvidia' driver; the builder implies it when the
        driver is unset/auto but HARD-ERRORS on an explicit non-nvidia pick — the
        combo behind the 2026-07-19 burst of eight 1-second dispatch deaths. 'auto'
        stays enabled (the builder will imply nvidia; scope_violations advises)."""
        ok = (driver or "auto") in ("auto", "nvidia")
        self.nvidia_cuda.setEnabled(ok)
        if not ok and self.nvidia_cuda.isChecked():
            self.nvidia_cuda.setChecked(False)
        self.nvidia_cuda.setToolTip(
            "" if ok else
            f"Disabled under GPU driver '{driver}': CUDA needs the proprietary "
            f"'nvidia' driver (the builder hard-errors on this pair).")

    def _scan(self):
        """Start the machine scan on a worker thread; _scanned applies it. The fields
        stay editable meanwhile; the three the scan writes are remembered as they are
        now, so _scanned leaves alone any the operator changes before it ends, and in
        the wizard Next waits for the scan (isComplete), so validatePage never commits
        the values from before it."""
        if self._scan_worker is not None and self._scan_worker.isRunning():
            return
        self.scan_btn.setEnabled(False)
        self.scan_out.setText("Scanning this machine … (the window stays responsive; "
                              "Next waits for the scan)")
        self._scan_from = self._scan_fields()
        self.completeChanged.emit()
        worker = own_probe(self, "_scan_worker", _ScanWorker())
        worker.done.connect(self._scanned)
        worker.start()

    def _scan_fields(self) -> dict:
        return {"gpu": self.gpu.currentText(), "wifi": self.wifi.isChecked(),
                "bt": self.bt.isChecked()}

    def isComplete(self):                       # noqa: N802 — Qt override
        return self._scan_from is None and super().isComplete()

    def _scanned(self, s, error: str):
        """The scan finished (GUI thread). A probe that did not run (s.probe_errors —
        only ever filled on Windows, e.g. a PowerShell timeout) leaves its fields as
        they were: 'not checked' is not 'none', so a timed-out GPU probe must not reset
        the driver to auto, nor a timed-out network probe untick Wi-Fi/Bluetooth. A GPU
        probe that was cut short counts as not checked even when it named some GPUs
        first: a partial list can recommend the wrong driver. A field the operator
        changed while the scan ran is theirs and is left as they set it."""
        before, self._scan_from = self._scan_from, None
        self.scan_btn.setEnabled(True)
        self.completeChanged.emit()
        if s is None:
            self.scan_out.setText(f"The scan failed: {error}")
            return
        now = self._scan_fields()
        kept = [] if before is None else [k for k in now if now[k] != before[k]]
        gpu_ok, net_ok = s.scanned("gpu"), s.scanned("network")
        if gpu_ok and "gpu" not in kept:
            self._set_gpu(s.recommended_gpu_driver)
        if net_ok:
            if "wifi" not in kept:
                self.wifi.setChecked(s.recommend_wifi)
            if "bt" not in kept:
                self.bt.setChecked(s.recommend_bluetooth)
        cpu = s.cpu or ("?" if s.scanned("cpu") else "not checked")
        gpus = ((", ".join(g.name for g in s.gpus) or "none") if gpu_ok
                else "not checked")
        driver = (f"  ·  recommended driver: {s.recommended_gpu_driver}"
                  if gpu_ok else "")
        lines = [f"CPU: {cpu}  ·  GPU: {gpus}{driver}"
                 + (f"  ·  Wi-Fi: {s.wifi}" if s.wifi else "")]
        # The page's own words for a probe that did not run — hw_scan's notes name
        # the CLI flags (--gpu-driver, --enable-wifi), which this page does not show.
        why = s.probe_errors
        if "cpu" in why:
            lines.append(f"CPU scan {why['cpu']}: the CPU was not checked.")
        if "gpu" in why:
            lines.append(f"GPU scan {why['gpu']}: the GPU was not checked, so 'GPU "
                         f"driver' was left as it was; choose it yourself or scan again.")
        if "network" in why:
            lines.append(f"Network adapter scan {why['network']}: Wi-Fi and Bluetooth "
                         f"were not checked, so 'Enable Wi-Fi' and 'Enable Bluetooth' "
                         f"were left as they were; set them yourself or scan again.")
        names = {"gpu": "'GPU driver'", "wifi": "'Enable Wi-Fi'",
                 "bt": "'Enable Bluetooth'"}
        changed = [names[k] for k in kept
                   if (k == "gpu" and gpu_ok) or (k != "gpu" and net_ok)]
        if changed:
            lines.append(f"You changed {' and '.join(changed)} while the scan ran, so "
                         f"the scan left {'it' if len(changed) == 1 else 'them'} as you "
                         f"set {'it' if len(changed) == 1 else 'them'}.")
        self.scan_out.setText("\n".join(lines))

    def initializePage(self):
        c = self.wiz.cfg
        self._set_gpu(c.gpu_driver)
        self.nvidia_cuda.setChecked(c.nvidia_cuda)
        # A loaded config can carry a contradicting pair (cuda=true + amd driver) —
        # gate AFTER restoring so the box greys/clears rather than shipping the pair.
        self._gate_cuda(self.gpu.currentText())
        self.wifi.setChecked(c.enable_wifi)
        self.wifi_off.setChecked(c.disable_wifi and not c.enable_wifi)
        self.wifi_off.setVisible(image_class(c.mode, c.role) == "desktop")
        self.bt.setChecked(c.enable_bluetooth)
        self.builtin.setChecked(c.kernel_builtin)
        self.linux_firmware.setChecked(c.linux_firmware)
        _on = set(xd.parse_ids(c.extra_drivers))
        for did, cb in self.driver_checks.items():
            cb.setChecked(did in _on)
        self.cpu.setText(c.cpu)
        self.defconfig.setText(c.defconfig)
        self.dtb.setText(c.dtb)
        self.dtb_prefix.setText(c.dtb_prefix)
        self.kernel_img.setText(c.kernel_img)
        self.pcie_gen3.setChecked(c.pcie_gen3)
        # the ARM overrides box has nothing an x86 build can use — hide it whole
        # (the per-field gating below still greys the wrong-ARM fields inside it)
        self.arm_box.setVisible(c.platform not in ("", "x86"))
        # --gpu-driver/--nvidia-cuda/--kernel-builtin are x86-only flags (no ARM
        # builder parses them) — grey per platform instead of silently dropping the
        # value (G10); the ARM kernel/board overrides gate the opposite way (G37).
        # Wi-Fi/Bluetooth (and the profile presets that seed them) are all-platform.
        gate_widgets(c.platform, {"gpu_driver": self.gpu,
                                  "nvidia_cuda": self.nvidia_cuda,
                                  "kernel_builtin": self.builtin,
                                  "cpu": self.cpu,
                                  "defconfig": self.defconfig,
                                  "dtb": self.dtb,
                                  "dtb_prefix": self.dtb_prefix,
                                  "kernel_img": self.kernel_img,
                                  "pcie_gen3": self.pcie_gen3,
                                  "linux_firmware": self.linux_firmware,
                                  "extra_drivers": self.drivers_box})

    def validatePage(self):
        c = self.wiz.cfg
        c.gpu_driver = self.gpu.currentText()
        c.nvidia_cuda = self.nvidia_cuda.isChecked()
        c.enable_wifi = self.wifi.isChecked()
        c.disable_wifi = self.wifi_off.isChecked() and image_class(c.mode, c.role) == "desktop"
        c.enable_bluetooth = self.bt.isChecked()
        c.kernel_builtin = self.builtin.isChecked()
        c.linux_firmware = self.linux_firmware.isChecked()
        c.extra_drivers = xd.join_ids(d for d, cb in self.driver_checks.items() if cb.isChecked())
        # hw_profile is set on the RolePage (the machine card owns the profile preset);
        # HardwarePage no longer touches it, so a revisit here cannot clobber it back to "".
        c.cpu = self.cpu.text().strip()
        c.defconfig = self.defconfig.text().strip()
        c.dtb = self.dtb.text().strip()
        c.dtb_prefix = self.dtb_prefix.text().strip()
        c.kernel_img = self.kernel_img.text().strip()
        c.pcie_gen3 = self.pcie_gen3.isChecked()
        # greyed platform-unsupported fields (see initializePage) reset to their
        # defaults so a choice made on another platform can't linger into this build.
        clear_unsupported(c, ("gpu_driver", "nvidia_cuda", "kernel_builtin",
                              "cpu", "defconfig", "dtb", "dtb_prefix",
                              "kernel_img", "pcie_gen3", "linux_firmware", "extra_drivers",
                              "disable_wifi"))
        return True
