"""Set up this PC: everything the Windows Studio needs, installed in one go (Qt-free).

WHY. People who installed the MSI could not use it. Building an image needs Docker
Desktop, which needs WSL2 and hardware virtualization, and the Studio only said what was
missing. Installing it by hand meant console windows asking questions in a vocabulary
they did not have ("Do you agree to all the source agreements terms? [Y] Yes [N] No"),
and a firmware setting nobody had told them about.

WHAT. The MSI ends by opening the Studio's "Set up this PC" step (``--setup-pc``), and a
Studio started on Windows with something required missing opens it too. This module is
that step's logic; ``gui/windows_setup_dialog.py`` draws it.

* :data:`ITEMS` is the tree of checkboxes: what each part is for, in plain words, and
  whether it is required (checked and greyed) or optional.
* :func:`assess_virtualization` reads the hardware-virtualization facts (CPU support, the
  firmware switch, a running hypervisor, Windows' own features) and returns a verdict
  with the warning text: why Docker cannot run here, how to turn virtualization on in
  the BIOS/UEFI, and what the Studio still does without it. It runs BEFORE anything is
  installed, and :func:`plan` drops Docker and WSL2 from the plan when it says no, so an
  install never fails half way for a reason that was knowable up front.
* :func:`install_script` writes ONE PowerShell script for everything that needs an
  administrator, so Windows asks for permission once. Every install inside it is quiet
  and unattended (``--silent``, every agreement pre-accepted on the person's click, no
  restart without asking). :func:`launch` runs it elevated with its window hidden, so no
  console appears, and the script reports progress to a file the dialog reads.

The Python runtime and the Studio's libraries are not in the list of things to fetch:
PyInstaller freezes them into the MSI (``packaging/hugmesh-studio.spec``), so the tree
shows them as already installed.
"""
from __future__ import annotations

import base64
import dataclasses
import json
import os
import shutil
import subprocess
import sys
from typing import Callable, Iterable

# ── the tree ─────────────────────────────────────────────────────────────────────────


@dataclasses.dataclass(frozen=True)
class Item:
    key: str
    title: str
    #: What it is for, in words a person who has never heard of it understands.
    purpose: str
    required: bool
    #: True for anything that runs a virtual machine: unusable without virtualization.
    needs_virtualization: bool = False
    #: The tree node it sits under ("" for a top-level node).
    parent: str = ""
    #: Already inside the MSI: shown as installed, never fetched.
    bundled: bool = False
    #: Needs an administrator (one Windows permission prompt covers all of them).
    elevated: bool = True
    #: winget package id ("" when the item is not a winget package).
    winget_id: str = ""


GROUP_STUDIO = "studio"
GROUP_BUILD = "build"
GROUP_EXTRA = "extra"

ITEMS: tuple[Item, ...] = (
    Item(GROUP_STUDIO, "HugMesh Image Studio",
         "The app itself: plan your mesh, choose devices and build images.",
         required=True, bundled=True),
    Item("python", "Python runtime and the Studio's libraries",
         "The Studio is written in Python. Its own copy is inside the Studio, so "
         "nothing is downloaded and nothing else on this PC changes.",
         required=True, parent=GROUP_STUDIO, bundled=True),
    Item(GROUP_BUILD, "Building images",
         "What the Studio uses to turn your settings into a HugMesh image.",
         required=True),
    Item("wsl", "WSL2 (Windows Subsystem for Linux) with its Linux kernel",
         "A small Linux system built into Windows. Docker Desktop runs inside it. "
         "Turning it on also turns on Windows' Virtual Machine Platform.",
         required=True, needs_virtualization=True, parent=GROUP_BUILD,
         winget_id=""),
    Item("docker", "Docker Desktop",
         "Runs the image builder in a sealed box, so building never changes the "
         "rest of this PC. Free for personal use, education and small businesses.",
         required=True, needs_virtualization=True, parent=GROUP_BUILD,
         winget_id="Docker.DockerDesktop"),
    Item("git", "Git for Windows",
         "Fetches and updates the HugMesh build scripts, and the image builders "
         "use it to record which version built an image.",
         required=True, parent=GROUP_BUILD, winget_id="Git.Git"),
    Item(GROUP_EXTRA, "Optional extras",
         "Not needed to build images. Tick what you want.",
         required=False),
    Item("qemu", "QEMU device emulator",
         "Try a desktop image or a single node in a window on this PC, before you "
         "have the hardware. Also turns on Windows Hypervisor Platform.",
         required=False, needs_virtualization=True, parent=GROUP_EXTRA,
         winget_id="SoftwareFreedomConservancy.QEMU"),
    Item("usbipd", "USB sharing for WSL2 (usbipd-win)",
         "Lets the Linux side see a USB stick or SD card reader, to write an image "
         "to a device from the local mesh.",
         required=False, needs_virtualization=True, parent=GROUP_EXTRA,
         winget_id="dorssel.usbipd-win"),
    Item("ollama", "Ollama (local assistant)",
         "Runs the Studio's assistant on this PC, so your questions never leave it. "
         "Needs about 5 GB of disk for a model.",
         required=False, parent=GROUP_EXTRA, elevated=False,
         winget_id="Ollama.Ollama"),
)

BY_KEY = {i.key: i for i in ITEMS}
GROUPS = (GROUP_STUDIO, GROUP_BUILD, GROUP_EXTRA)


def leaves() -> list[Item]:
    """The items that are installed (or already are); groups are only headings."""
    return [i for i in ITEMS if i.key not in GROUPS]


def children(key: str) -> list[Item]:
    return [i for i in ITEMS if i.parent == key]


# ── virtualization ───────────────────────────────────────────────────────────────────

#: Win32_OptionalFeature.InstallState
FEATURE_ENABLED = 1
FEATURE_DISABLED = 2

VMP = "VirtualMachinePlatform"
WSL_FEATURE = "Microsoft-Windows-Subsystem-Linux"
WHP = "HypervisorPlatform"
HYPERV = "Microsoft-Hyper-V-All"

#: The first Windows 10 build WSL2 runs on (version 2004).
WSL2_MIN_BUILD = 19041


@dataclasses.dataclass(frozen=True)
class VirtFacts:
    """What Windows says. ``None`` means it could not be read."""
    cpu_vmx: bool | None = None        # Win32_Processor.VMMonitorModeExtensions
    cpu_slat: bool | None = None       # ...SecondLevelAddressTranslationExtensions
    firmware_on: bool | None = None    # ...VirtualizationFirmwareEnabled
    hypervisor: bool | None = None     # Win32_ComputerSystem.HypervisorPresent
    features: dict = dataclasses.field(default_factory=dict)   # name -> InstallState
    build: int = 0                     # Windows build number
    probe_error: str = ""


OK = "ok"
NO_CPU = "no-cpu"
NO_SLAT = "no-slat"
FIRMWARE_OFF = "firmware-off"
OLD_WINDOWS = "old-windows"
UNKNOWN = "unknown"

BLOCKING = (NO_CPU, NO_SLAT, FIRMWARE_OFF, OLD_WINDOWS)


@dataclasses.dataclass(frozen=True)
class VirtVerdict:
    state: str
    headline: str
    why: str = ""
    how_to_fix: tuple[str, ...] = ()
    still_works: tuple[str, ...] = ()
    #: Windows features the install will turn on (each needs a restart).
    to_enable: tuple[str, ...] = ()

    @property
    def blocks_docker(self) -> bool:
        return self.state in BLOCKING

    def text(self) -> str:
        """The whole warning as plain text (the dialog shows the same words)."""
        out = [self.headline]
        if self.why:
            out += ["", self.why]
        if self.how_to_fix:
            out += ["", "How to turn it on:"]
            out += [f"  {n}. {s}" for n, s in enumerate(self.how_to_fix, 1)]
        if self.still_works:
            out += ["", "Without Docker the Studio still lets you:"]
            out += [f"  - {s}" for s in self.still_works]
        return "\n".join(out)


#: What the Studio does with no Docker, WSL2 or virtualization (the README's measured
#: list: these read only the Studio's own package data).
STILL_WORKS = (
    "plan your mesh, its people and its devices, and save and load those settings",
    "see the exact build commands for each device, to run on a PC that has Docker",
    "scan this PC's hardware and browse the device catalogue",
    "ask the assistant about HugMesh (with Ollama, or a cloud service you choose)",
)

BIOS_STEPS = (
    "Save your work, then restart the PC into its firmware setup. On Windows 11: "
    "Settings > System > Recovery > Advanced startup > Restart now, then "
    "Troubleshoot > Advanced options > UEFI Firmware Settings > Restart. "
    "Or press the setup key while the maker's logo shows: often F2, F10, F1, Del or Esc.",
    "Find the virtualization setting. It is usually under Advanced, CPU Configuration, "
    "Chipset or Security, and is called \"Intel Virtualization Technology\" (or VT-x) "
    "on Intel processors, \"SVM Mode\" (or AMD-V) on AMD processors.",
    "Set it to Enabled, then save and exit (often F10). The PC restarts into Windows.",
    "Open the Studio again: this check runs again and the Docker parts can be installed.",
)

_DOCKER_CANNOT = "Docker can't run on this PC"


def assess_virtualization(f: VirtFacts) -> VirtVerdict:
    """Can this PC run WSL2 and Docker Desktop, and if not, why and what to do.

    A running hypervisor wins over the CPU flags: when Hyper-V or the Virtual Machine
    Platform is already running, Windows reports VMMonitorModeExtensions and SLAT as
    False (measured on Windows 11 build 26300 with WSL2 running), because the CPU is
    then seen through the hypervisor. Reading those flags first would tell a PC that
    already runs Docker that it cannot."""
    if f.build and f.build < WSL2_MIN_BUILD:
        return VirtVerdict(
            OLD_WINDOWS, _DOCKER_CANNOT,
            why=(f"This copy of Windows (build {f.build}) is older than Windows 10 "
                 f"version 2004, the first that can run WSL2, which Docker Desktop "
                 f"needs."),
            how_to_fix=("Update Windows: Settings > Update & Security > Windows Update. "
                        "Then open the Studio again.",),
            still_works=STILL_WORKS)
    to_enable = tuple(n for n in (VMP, WSL_FEATURE)
                      if f.features.get(n) not in (None, FEATURE_ENABLED))
    if f.hypervisor:
        return VirtVerdict(OK, "Hardware virtualization is on.", to_enable=to_enable)
    if f.cpu_vmx is False:
        return VirtVerdict(
            NO_CPU, _DOCKER_CANNOT,
            why=("This PC's processor has no hardware virtualization (Intel VT-x or "
                 "AMD-V). Docker Desktop and WSL2 run a small virtual machine and cannot "
                 "work without it. No setting can add it: the processor does not have "
                 "it."),
            still_works=STILL_WORKS)
    if f.cpu_slat is False:
        return VirtVerdict(
            NO_SLAT, _DOCKER_CANNOT,
            why=("This PC's processor has virtualization but not Second Level Address "
                 "Translation (Intel EPT or AMD RVI), which WSL2 and Docker Desktop "
                 "need. No setting can add it: the processor does not have it."),
            still_works=STILL_WORKS)
    if f.firmware_on is False:
        return VirtVerdict(
            FIRMWARE_OFF, _DOCKER_CANNOT,
            why=("This PC's processor supports hardware virtualization, but it is "
                 "turned off in the firmware (the BIOS or UEFI settings). Docker Desktop "
                 "and WSL2 run a small virtual machine and need it turned on. Until "
                 "then the Docker parts are left out, so nothing is installed half "
                 "way."),
            how_to_fix=BIOS_STEPS,
            still_works=STILL_WORKS)
    if f.cpu_vmx is None or f.firmware_on is None:
        return VirtVerdict(
            UNKNOWN, "Windows did not say whether hardware virtualization is on.",
            why=("The Studio will try to install Docker and WSL2. If Docker then says "
                 "virtualization is off, turn it on in the firmware (the steps are "
                 "below) and open the Studio again."
                 + (f" ({f.probe_error})" if f.probe_error else "")),
            how_to_fix=BIOS_STEPS, to_enable=to_enable)
    return VirtVerdict(OK, "Hardware virtualization is on.", to_enable=to_enable)


#: One hidden PowerShell call, read-only, no administrator needed. Win32_OptionalFeature
#: is readable by a standard user (Get-WindowsOptionalFeature is not).
PROBE_PS = r"""
$ErrorActionPreference = 'SilentlyContinue'
$p = Get-CimInstance Win32_Processor | Select-Object -First 1
$cs = Get-CimInstance Win32_ComputerSystem
$f = @{}
foreach ($n in 'VirtualMachinePlatform','Microsoft-Windows-Subsystem-Linux','HypervisorPlatform','Microsoft-Hyper-V-All') {
  $o = Get-CimInstance Win32_OptionalFeature -Filter "Name='$n'"
  $f[$n] = if ($o) { [int]$o.InstallState } else { 0 }
}
@{ vmx = $p.VMMonitorModeExtensions; slat = $p.SecondLevelAddressTranslationExtensions;
   fw = $p.VirtualizationFirmwareEnabled; hv = $cs.HypervisorPresent; features = $f;
   build = [Environment]::OSVersion.Version.Build } | ConvertTo-Json -Compress
"""


def _opt_bool(v) -> bool | None:
    return v if isinstance(v, bool) else None


def parse_probe(text: str) -> VirtFacts:
    try:
        d = json.loads(text.strip() or "{}")
    except ValueError as exc:
        return VirtFacts(probe_error=f"unreadable answer: {exc}")
    if not isinstance(d, dict):
        return VirtFacts(probe_error="unreadable answer")
    feats = d.get("features") if isinstance(d.get("features"), dict) else {}
    try:
        build = int(d.get("build") or 0)
    except (TypeError, ValueError):
        build = 0
    return VirtFacts(cpu_vmx=_opt_bool(d.get("vmx")), cpu_slat=_opt_bool(d.get("slat")),
                     firmware_on=_opt_bool(d.get("fw")), hypervisor=_opt_bool(d.get("hv")),
                     features={str(k): v for k, v in feats.items()}, build=build)


def _hidden() -> int:
    return getattr(subprocess, "CREATE_NO_WINDOW", 0x08000000) if os.name == "nt" else 0


def probe_virtualization(run: Callable | None = None) -> VirtFacts:
    """Ask Windows (hidden, read-only). Never raises: a failure is a fact too."""
    run = run or subprocess.run
    try:
        r = run(["powershell.exe", "-NoProfile", "-NonInteractive", "-ExecutionPolicy",
                 "Bypass", "-Command", PROBE_PS], capture_output=True, text=True,
                timeout=60, stdin=subprocess.DEVNULL, creationflags=_hidden())
    except (OSError, subprocess.SubprocessError) as exc:
        return VirtFacts(probe_error=f"could not ask Windows: {exc}")
    if r.returncode != 0:
        return VirtFacts(probe_error=f"PowerShell exited {r.returncode}")
    return parse_probe(r.stdout or "")


# ── what is installed already ────────────────────────────────────────────────────────

INSTALLED = "installed"
MISSING = "missing"


def _pf(env) -> str:
    return env.get("ProgramFiles") or r"C:\Program Files"


def known_paths(env: dict | None = None) -> dict[str, list[str]]:
    env = os.environ if env is None else env
    pf, lad = _pf(env), env.get("LOCALAPPDATA", "")
    return {
        "docker": [os.path.join(pf, "Docker", "Docker", "resources", "bin", "docker.exe")],
        "git": [os.path.join(pf, "Git", "cmd", "git.exe")],
        "usbipd": [os.path.join(pf, "usbipd-win", "usbipd.exe")],
        "ollama": [os.path.join(lad, "Programs", "Ollama", "ollama.exe")] if lad else [],
        "qemu": [os.path.join(pf, "qemu", "qemu-system-x86_64.exe")],
    }


_COMMANDS = {"docker": "docker", "git": "git", "usbipd": "usbipd", "ollama": "ollama",
             "qemu": "qemu-system-x86_64"}


def detect(facts: VirtFacts, *, which: Callable = shutil.which,
           exists: Callable = os.path.exists, env: dict | None = None,
           wsl_ok: Callable[[], bool] | None = None) -> dict[str, str]:
    """INSTALLED / MISSING for every leaf."""
    paths = known_paths(env)
    out: dict[str, str] = {}
    for item in leaves():
        if item.bundled:
            out[item.key] = INSTALLED
        elif item.key == "wsl":
            vmp_on = facts.features.get(VMP) == FEATURE_ENABLED
            out[item.key] = INSTALLED if vmp_on and (wsl_ok or _wsl_ok)() else MISSING
        else:
            found = which(_COMMANDS[item.key]) or any(exists(p) for p in paths[item.key])
            if item.key == "qemu" and facts.features.get(WHP) != FEATURE_ENABLED:
                found = False
            out[item.key] = INSTALLED if found else MISSING
    return out


def required_present_quick(*, which: Callable = shutil.which,
                           exists: Callable = os.path.exists, env: dict | None = None,
                           wsl_ok: Callable[[], bool] | None = None) -> bool:
    """Every required program found, WITHOUT the PowerShell probe (which costs a second
    or two): what a normal start on a set-up PC asks. The WSL package answering
    ``wsl --version`` implies its Windows features are on."""
    paths = known_paths(env)
    for key in ("docker", "git"):
        if not (which(_COMMANDS[key]) or any(exists(p) for p in paths[key])):
            return False
    return (wsl_ok or _wsl_ok)()


def _wsl_ok() -> bool:
    """``wsl.exe --version`` answers only when the WSL package (with its kernel) is
    installed; the bare launcher Windows ships prints usage and fails."""
    try:
        return subprocess.run(["wsl.exe", "--version"], capture_output=True, timeout=30,
                              stdin=subprocess.DEVNULL,
                              creationflags=_hidden()).returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


# ── the rules: what may be ticked ────────────────────────────────────────────────────


@dataclasses.dataclass(frozen=True)
class Choice:
    """One leaf as the tree shows it."""
    key: str
    checked: bool
    #: False: greyed, the person cannot change it.
    enabled: bool
    note: str = ""
    #: Install it when the person presses Install.
    install: bool = False


#: The Status column for a part this PC cannot run (the warning above says why).
CANT_RUN = "Can't run on this PC"


def choices(status: dict[str, str], verdict: VirtVerdict,
            wanted: Iterable[str] = ()) -> dict[str, Choice]:
    """The tree's state. Required items are checked and greyed; optional ones follow
    ``wanted``; anything that needs virtualization on a PC without it is unchecked and
    greyed with the reason; anything already installed is checked and greyed."""
    wanted = set(wanted)
    out = {}
    for item in leaves():
        if status.get(item.key) == INSTALLED:
            out[item.key] = Choice(item.key, True, False,
                                   "Included" if item.bundled else "Already installed")
        elif item.needs_virtualization and verdict.blocks_docker:
            out[item.key] = Choice(item.key, False, False, CANT_RUN)
        elif item.required:
            out[item.key] = Choice(item.key, True, False, "Required", install=True)
        else:
            out[item.key] = Choice(item.key, item.key in wanted, True, "Optional",
                                   install=item.key in wanted)
    return out


def plan(status: dict[str, str], verdict: VirtVerdict,
         wanted: Iterable[str] = ()) -> list[str]:
    """The keys to install, in install order. The GUARD of this module: whatever the
    tree or a caller asks for, nothing that needs virtualization is planned on a PC
    the check refused, nothing already installed is planned again, and every required
    item is planned."""
    picked = {k for k, c in choices(status, verdict, wanted).items() if c.install}
    return [i.key for i in leaves() if i.key in picked]


def required_missing(status: dict[str, str]) -> list[str]:
    return [i.key for i in leaves() if i.required and status.get(i.key) != INSTALLED]


# ── the install script ───────────────────────────────────────────────────────────────

#: Every winget call: quiet, unattended, the community source only (the msstore source
#: asks its own agreement question), every agreement accepted by the person's click on
#: Install, and no interactive prompt of any kind.
WINGET_QUIET = ("--exact", "--source", "winget", "--silent",
                "--accept-package-agreements", "--accept-source-agreements",
                "--disable-interactivity")

#: Docker Desktop's own unattended switches: --accept-license skips the licence screen
#: on first start, --backend=wsl-2 picks WSL2 (Windows Home has no Hyper-V).
DOCKER_ARGS = "install --quiet --accept-license --backend=wsl-2"
GIT_ARGS = "/VERYSILENT /NORESTART /NOCANCEL /SP- /SUPPRESSMSGBOXES"

#: When winget is missing (Windows 10 LTSC, or an admin account that never signed in):
#: the vendors' own download, accepted only with a valid Authenticode signature from
#: the vendor (Get-AuthenticodeSignature), since "latest" has no hash to pin.
DOCKER_URL = "https://desktop.docker.com/win/main/amd64/Docker%20Desktop%20Installer.exe"
DOCKER_SIGNER = "Docker Inc"
GIT_RELEASES = "https://api.github.com/repos/git-for-windows/git/releases/latest"
GIT_SIGNER = "Johannes Schindelin"

_PS_PRELUDE = r"""
$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$status = '__STATUS__'
$script:reboot = $false
function Say($step, $state, $detail) {
  $line = @{ step = $step; state = $state; detail = "$detail" } | ConvertTo-Json -Compress
  # The administrator script and the per-user one append to the same file. Add-Content
  # lets both have it open and one line then overwrites the other, with no error; this
  # open refuses a second writer (readers are let in), so wait for our turn.
  $bytes = (New-Object Text.UTF8Encoding $false).GetBytes($line + "`n")
  for ($i = 0; $i -lt 200; $i++) {
    try {
      $f = [IO.File]::Open($status, 'Append', 'Write', 'Read')
      try { $f.Write($bytes, 0, $bytes.Length) } finally { $f.Close() }
      return
    } catch { Start-Sleep -Milliseconds 25 }
  }
}
function Code($c, $step) {
  if ($c -eq 3010 -or $c -eq 1641) { $script:reboot = $true; Say $step 'done' 'restart needed'; return $true }
  if ($c -eq 0 -or $c -eq -1978335189 -or $c -eq -1978335135) { Say $step 'done' ''; return $true }
  Say $step 'failed' "exit code $c"; return $false
}
function Find-Winget {
  $w = Get-Command winget.exe -ErrorAction SilentlyContinue
  if ($w) { return $w.Source }
  $pkg = Get-AppxPackage -AllUsers Microsoft.DesktopAppInstaller -ErrorAction SilentlyContinue |
         Sort-Object Version -Descending | Select-Object -First 1
  if ($pkg) { $p = Join-Path $pkg.InstallLocation 'winget.exe'; if (Test-Path $p) { return $p } }
  return $null
}
$winget = Find-Winget
function Winget($step, $id, $scope, $override) {
  if (-not $winget) { return $null }
  $a = @('install', '--id', $id) + @(__WINGET_QUIET__)
  if ($scope) { $a += @('--scope', $scope) }
  if ($override) { $a += @('--override', $override) }
  & $winget @a 2>&1 | Out-Null
  return (Code $LASTEXITCODE $step)
}
function Fetch-Signed($step, $url, $signer) {
  $dir = Join-Path $env:TEMP ('hugmesh-setup-' + [guid]::NewGuid())
  New-Item -ItemType Directory -Path $dir | Out-Null
  $file = Join-Path $dir 'setup.exe'
  Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $file
  $sig = Get-AuthenticodeSignature -LiteralPath $file
  if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notlike "*$signer*") {
    Say $step 'failed' "the download is not signed by $signer"; return $null }
  return $file
}
function Run-Exe($step, $file, $argline) {
  $p = Start-Process -FilePath $file -ArgumentList $argline -Wait -PassThru -WindowStyle Hidden
  return (Code $p.ExitCode $step)
}
"""

_PS_STEPS = {
    "wsl": r"""
Say 'wsl' 'running' 'Turning on WSL2 and the Virtual Machine Platform'
$ok = $true
foreach ($feat in 'VirtualMachinePlatform', 'Microsoft-Windows-Subsystem-Linux') {
  & dism.exe /online /enable-feature /featurename:$feat /all /norestart /quiet | Out-Null
  if ($LASTEXITCODE -eq 3010) { $script:reboot = $true }
  elseif ($LASTEXITCODE -ne 0) { $ok = $false; Say 'wsl' 'failed' "turning on $($feat): exit code $LASTEXITCODE" }
}
& wsl.exe --update 2>&1 | Out-Null
if ($LASTEXITCODE -ne 0) { & wsl.exe --install --no-distribution 2>&1 | Out-Null }
& wsl.exe --set-default-version 2 2>&1 | Out-Null
if ($ok) { Say 'wsl' 'done' $(if ($script:reboot) { 'restart needed' } else { '' }) }
""",
    "docker": r"""
Say 'docker' 'running' 'Installing Docker Desktop (about 600 MB)'
$r = Winget 'docker' 'Docker.DockerDesktop' 'machine' '__DOCKER_ARGS__'
if ($r -eq $null) {
  $f = Fetch-Signed 'docker' '__DOCKER_URL__' '__DOCKER_SIGNER__'
  if ($f) { $r = Run-Exe 'docker' $f '__DOCKER_ARGS__' }
}
if ($r) {
  try { Add-LocalGroupMember -Group 'docker-users' -Member '__USER__' -ErrorAction Stop } catch { }
}
""",
    "git": r"""
Say 'git' 'running' 'Installing Git for Windows'
$r = Winget 'git' 'Git.Git' 'machine' $null
if ($r -eq $null) {
  try {
    $rel = Invoke-RestMethod -UseBasicParsing -Uri '__GIT_RELEASES__'
    $asset = $rel.assets | Where-Object { $_.name -match '^Git-.*-64-bit\.exe$' } | Select-Object -First 1
    $f = Fetch-Signed 'git' $asset.browser_download_url '__GIT_SIGNER__'
    if ($f) { Run-Exe 'git' $f '__GIT_ARGS__' | Out-Null }
  } catch { Say 'git' 'failed' "$_" }
}
""",
    "qemu": r"""
Say 'qemu' 'running' 'Installing QEMU and turning on Windows Hypervisor Platform'
& dism.exe /online /enable-feature /featurename:HypervisorPlatform /all /norestart /quiet | Out-Null
if ($LASTEXITCODE -eq 3010) { $script:reboot = $true }
$r = Winget 'qemu' 'SoftwareFreedomConservancy.QEMU' 'machine' $null
if ($r -eq $null) { Say 'qemu' 'failed' 'needs winget (App Installer from the Microsoft Store)' }
""",
    "usbipd": r"""
Say 'usbipd' 'running' 'Installing usbipd-win'
$r = Winget 'usbipd' 'dorssel.usbipd-win' 'machine' $null
if ($r -eq $null) { Say 'usbipd' 'failed' 'needs winget (App Installer from the Microsoft Store)' }
""",
    "ollama": r"""
Say 'ollama' 'running' 'Installing Ollama'
$r = Winget 'ollama' 'Ollama.Ollama' 'user' $null
if ($r -eq $null) { Say 'ollama' 'failed' 'needs winget (App Installer from the Microsoft Store)' }
""",
}

_PS_END = r"""
Say '_end' $(if ($script:reboot) { 'reboot' } else { 'done' }) ''
"""


def _ps_quote(s: str) -> str:
    return s.replace("'", "''")


def install_script(keys: Iterable[str], status_path: str, user: str) -> str:
    """The PowerShell for ``keys`` (already through :func:`plan`), in that order."""
    quiet = ", ".join(f"'{a}'" for a in WINGET_QUIET)
    body = [_PS_PRELUDE.replace("__STATUS__", _ps_quote(status_path))
            .replace("__WINGET_QUIET__", quiet)]
    for key in keys:
        body.append(_PS_STEPS[key])
    body.append(_PS_END)
    text = "".join(body)
    for token, value in (("__DOCKER_ARGS__", DOCKER_ARGS), ("__DOCKER_URL__", DOCKER_URL),
                         ("__DOCKER_SIGNER__", DOCKER_SIGNER), ("__GIT_ARGS__", GIT_ARGS),
                         ("__GIT_RELEASES__", GIT_RELEASES), ("__GIT_SIGNER__", GIT_SIGNER),
                         ("__USER__", _ps_quote(user))):
        text = text.replace(token, value)
    return text


def split_by_elevation(keys: Iterable[str]) -> tuple[list[str], list[str]]:
    keys = list(keys)
    return ([k for k in keys if BY_KEY[k].elevated],
            [k for k in keys if not BY_KEY[k].elevated])


def powershell_args(script: str) -> list[str]:
    """Hidden, no profile, no prompt, the script passed inline (-EncodedCommand), never
    as a file a standard-user process could rewrite between writing and elevation."""
    enc = base64.b64encode(script.encode("utf-16-le")).decode("ascii")
    return ["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
            "-WindowStyle", "Hidden", "-EncodedCommand", enc]


# ── running it ───────────────────────────────────────────────────────────────────────

NO_ELEVATION_ENV = "HUGMESH_STUDIO_NO_ELEVATION"
ERROR_CANCELLED = 1223
SW_HIDE = 0


class LaunchRefused(RuntimeError):
    """A sentence fit to show the person as it stands."""


def _shell_execute_runas(exe: str, params: str) -> int:   # pragma: no cover - Windows
    """ShellExecuteExW 'runas' with the window hidden: one Windows permission prompt,
    no console. Returns the process handle."""
    import ctypes
    from ctypes import wintypes

    class SEI(ctypes.Structure):
        _fields_ = [("cbSize", wintypes.DWORD), ("fMask", ctypes.c_ulong),
                    ("hwnd", wintypes.HWND), ("lpVerb", wintypes.LPCWSTR),
                    ("lpFile", wintypes.LPCWSTR), ("lpParameters", wintypes.LPCWSTR),
                    ("lpDirectory", wintypes.LPCWSTR), ("nShow", ctypes.c_int),
                    ("hInstApp", wintypes.HINSTANCE), ("lpIDList", ctypes.c_void_p),
                    ("lpClass", wintypes.LPCWSTR), ("hkeyClass", wintypes.HKEY),
                    ("dwHotKey", wintypes.DWORD), ("hIcon", wintypes.HANDLE),
                    ("hProcess", wintypes.HANDLE)]
    sei = SEI(cbSize=ctypes.sizeof(SEI), fMask=0x00000040,   # SEE_MASK_NOCLOSEPROCESS
              lpVerb="runas", lpFile=exe, lpParameters=params, nShow=SW_HIDE)
    shell32 = ctypes.WinDLL("shell32", use_last_error=True)
    if not shell32.ShellExecuteExW(ctypes.byref(sei)):
        err = ctypes.get_last_error()
        if err == ERROR_CANCELLED:
            raise LaunchRefused("Windows asked for permission and it was not given, so "
                                "nothing was installed. Press Install to ask again.")
        raise LaunchRefused(f"Windows could not start the installer (error {err}).")
    return int(sei.hProcess or 0)


def launch(keys: Iterable[str], status_path: str, *, user: str | None = None,
           env: dict | None = None, shell_execute: Callable | None = None,
           popen: Callable | None = None) -> list:
    """Start the install of ``keys`` (from :func:`plan`): the administrator part through
    one elevation, the per-user part (Ollama) as this user; both hidden. Returns what
    was started (handles or Popen objects). Refuses under $HUGMESH_STUDIO_NO_ELEVATION,
    which every test and isolated walk sets."""
    env = os.environ if env is None else env
    if env.get(NO_ELEVATION_ENV, "").strip().lower() not in ("", "0", "false", "no", "off"):
        raise LaunchRefused(f"{NO_ELEVATION_ENV} is set, so nothing was installed.")
    user = user or _whoami(env)
    admin, mine = split_by_elevation(keys)
    os.makedirs(os.path.dirname(status_path) or ".", exist_ok=True)
    started = []
    if admin:
        args = powershell_args(install_script(admin, status_path, user))
        started.append((shell_execute or _shell_execute_runas)(
            "powershell.exe", subprocess.list2cmdline(args)))
    if mine:
        args = powershell_args(install_script(mine, status_path, user))
        started.append((popen or subprocess.Popen)(
            ["powershell.exe", *args], stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            creationflags=_hidden()))
    return started


def _handle_running(handle: int) -> bool:   # pragma: no cover - Windows
    import ctypes
    from ctypes import wintypes
    wait = ctypes.WinDLL("kernel32").WaitForSingleObject
    wait.argtypes, wait.restype = [wintypes.HANDLE, wintypes.DWORD], wintypes.DWORD
    return wait(handle, 0) == 0x102          # WAIT_TIMEOUT


def any_running(started: Iterable, *, handle_running: Callable | None = None) -> bool:
    """Is a script that :func:`launch` started still alive? ``started`` is its result:
    Popen objects and process handles. A handle of 0 cannot be asked, so it counts as
    running."""
    for p in started:
        if hasattr(p, "poll"):
            if p.poll() is None:
                return True
        elif not p or (handle_running or _handle_running)(p):
            return True
    return False


STOPPED = "the installer stopped before it finished"


def close_out(lines: list[dict], keys: Iterable[str]) -> list[dict]:
    """``lines`` for scripts that died without their end line: every planned part that
    had not finished is failed, so the window can say so and offer Install again."""
    steps, _ = summarize(lines)
    return lines + [{"step": k, "state": "failed", "detail": STOPPED} for k in keys
                    if steps.get(k, {}).get("state") not in ("done", "failed")]


# ── the PATH this process started with ───────────────────────────────────────────────

_PATH_KEYS = (("HKEY_LOCAL_MACHINE",
               r"SYSTEM\CurrentControlSet\Control\Session Manager\Environment"),
              ("HKEY_CURRENT_USER", "Environment"))


def _registry_paths(winreg_mod=None) -> list[str]:
    try:
        winreg = winreg_mod or __import__("winreg")
    except ImportError:
        return []
    out = []
    for hive, key in _PATH_KEYS:
        try:
            with winreg.OpenKey(getattr(winreg, hive), key) as k:
                out.append(str(winreg.QueryValueEx(k, "Path")[0]))
        except OSError:
            continue
    return out


def refresh_path(environ=None, *, registry: Callable[[], list[str]] = _registry_paths,
                 exists: Callable = os.path.exists) -> list[str]:
    """Add to PATH what installers have put there since this process started; returns
    what was added. An installer changes the registry, never a running program, so a
    Studio that had just installed Docker went on to say "docker.exe was not found".
    Entries are only appended: the PATH this Studio was given keeps its order."""
    environ = os.environ if environ is None else environ
    have = [p for p in environ.get("PATH", "").split(os.pathsep) if p]
    seen = {os.path.normcase(os.path.normpath(p)) for p in have}
    wanted = [os.path.expandvars(p.strip().strip('"')) for text in registry()
              for p in text.split(os.pathsep) if p.strip()]
    wanted += [os.path.dirname(p) for paths in known_paths(environ).values()
               for p in paths if exists(p)]
    added = []
    for p in wanted:
        norm = os.path.normcase(os.path.normpath(p))
        if norm not in seen:
            seen.add(norm)
            added.append(p)
    if added:
        environ["PATH"] = os.pathsep.join(have + added)
    return added


def _whoami(env) -> str:
    dom, name = env.get("USERDOMAIN", ""), env.get("USERNAME", "")
    return f"{dom}\\{name}" if dom and name else name


def read_status(path: str) -> list[dict]:
    """The script's progress lines, oldest first; unreadable lines are skipped."""
    try:
        with open(path, encoding="utf-8-sig") as fh:
            lines = fh.read().splitlines()
    except OSError:
        return []
    out = []
    for line in lines:
        try:
            d = json.loads(line)
        except ValueError:
            continue
        if isinstance(d, dict):
            out.append(d)
    return out


def summarize(lines: list[dict]) -> tuple[dict[str, dict], dict | None]:
    """(latest line per step, the end line or None)."""
    steps: dict[str, dict] = {}
    end = None
    for d in lines:
        if d.get("step") == "_end":
            end = d
        else:
            steps[str(d.get("step"))] = d
    return steps, end


def script_count(keys: Iterable[str]) -> int:
    """How many scripts :func:`launch` starts for ``keys``: one for the administrator
    part, one for the per-user part. Each writes its own end line to the same file."""
    return sum(1 for part in split_by_elevation(keys) if part)


def overall_end(lines: list[dict], expected: int) -> dict | None:
    """The end of the whole install, or None while a script is still running: every
    one of the ``expected`` scripts has written its end line. A restart asked by any
    of them wins, whichever ended last (the per-user Ollama script usually ends first
    or last at random, and its "done" must not hide the other's "reboot")."""
    ends = [d for d in lines if d.get("step") == "_end"]
    if len(ends) < max(1, expected):
        return None
    reboot = any(d.get("state") == "reboot" for d in ends)
    return {"step": "_end", "state": "reboot" if reboot else "done", "detail": ""}


# ── remembered choices and the restart ───────────────────────────────────────────────

def state_file(state_dir: str) -> str:
    return os.path.join(state_dir, "windows-setup.json")


def dismissed(state_dir: str) -> bool:
    try:
        with open(state_file(state_dir), encoding="utf-8") as fh:
            return bool(json.load(fh).get("dont_ask_at_start"))
    except (OSError, ValueError, AttributeError):
        return False


def set_dismissed(state_dir: str, value: bool) -> None:
    os.makedirs(state_dir, exist_ok=True)
    with open(state_file(state_dir), "w", encoding="utf-8") as fh:
        json.dump({"dont_ask_at_start": bool(value)}, fh)


def should_offer(status: dict[str, str], state_dir: str, *, osname: str | None = None,
                 explicit: bool = False) -> bool:
    """Open the step at start? Always for ``--setup-pc``; otherwise only on Windows,
    with something required missing, unless the person said not to ask at start."""
    if explicit:
        return True
    if (osname or os.name) != "nt":
        return False
    return bool(required_missing(status)) and not dismissed(state_dir)


RUNONCE_KEY = r"Software\Microsoft\Windows\CurrentVersion\RunOnce"
RUNONCE_NAME = "HugMeshStudioSetup"


def resume_command(exe: str | None = None) -> str:
    """What reopens this step after the restart (the frozen exe only: a source run has
    no stable command to put there)."""
    exe = exe or (sys.executable if getattr(sys, "frozen", False) else "")
    return subprocess.list2cmdline([exe, "--setup-pc"]) if exe else ""


def register_resume(cmd: str, *, winreg_mod=None) -> bool:   # pragma: no cover - Windows
    """Reopen the step once after the restart (HKCU RunOnce, this user only)."""
    if not cmd:
        return False
    try:
        winreg = winreg_mod or __import__("winreg")
        with winreg.CreateKey(winreg.HKEY_CURRENT_USER, RUNONCE_KEY) as k:
            winreg.SetValueEx(k, RUNONCE_NAME, 0, winreg.REG_SZ, cmd)
        return True
    except OSError:
        return False


RESTART_ARGV = ["shutdown.exe", "/r", "/t", "15", "/c",
                "Restarting to finish setting up HugMesh Image Studio."]
