"""The Windows "Set up this PC" step's logic (core/windows_setup.py), on every host.

The full install (Docker Desktop, WSL2, Git under one elevation) cannot run in CI, so
what decides it is tested directly: the tree and its required/optional rules, the
hardware-virtualization check and its warning, the guard that keeps Docker and WSL2
out of the plan on a PC that cannot run them, and the script: quiet, prompt-free,
hidden. Nothing here installs or elevates anything.
"""
from __future__ import annotations

import base64
import json
import os
import shutil
import subprocess
import sys

import pytest

from hugmesh_studio.core import windows_setup as ws

VIRT_ON = ws.VirtFacts(cpu_vmx=True, cpu_slat=True, firmware_on=True, hypervisor=False,
                       features={ws.VMP: 2, ws.WSL_FEATURE: 2}, build=22631)
#: Measured on a Windows 11 build 26300 PC with WSL2 running: through the hypervisor
#: the CPU reports no VT-x and no SLAT.
MEASURED_HV_RUNNING = ('{"slat":false,"hv":true,"fw":true,"features":{"Microsoft-Hyper-V-All"'
                       ':0,"Microsoft-Windows-Subsystem-Linux":1,"VirtualMachinePlatform":1,'
                       '"HypervisorPlatform":1},"vmx":false,"build":26300}')
FIRMWARE_OFF = ws.VirtFacts(cpu_vmx=True, cpu_slat=True, firmware_on=False,
                            hypervisor=False, build=22631)
NO_CPU = ws.VirtFacts(cpu_vmx=False, cpu_slat=False, firmware_on=False,
                      hypervisor=False, build=22631)
NOTHING = {i.key: (ws.INSTALLED if i.bundled else ws.MISSING) for i in ws.leaves()}


@pytest.fixture(autouse=True)
def _no_elevation(monkeypatch, tmp_path):
    monkeypatch.setenv("HUGMESH_STUDIO_NO_ELEVATION", "1")
    monkeypatch.setenv("HUGMESH_STUDIO_STATE_DIR", str(tmp_path / "state"))


# ── the tree ─────────────────────────────────────────────────────────────────────────

def test_the_tree_names_every_windows_prerequisite():
    keys = {i.key for i in ws.leaves()}
    assert {"python", "wsl", "docker", "git"} <= keys
    assert {"qemu", "usbipd", "ollama"} <= keys


def test_required_and_optional_parts_are_as_promised():
    req = {i.key for i in ws.leaves() if i.required}
    opt = {i.key for i in ws.leaves() if not i.required}
    assert req == {"python", "wsl", "docker", "git"}
    assert opt == {"qemu", "usbipd", "ollama"}


def test_every_part_says_in_plain_words_what_it_is_for():
    for item in ws.ITEMS:
        assert len(item.purpose) >= 40, item.key
        assert item.purpose.endswith("."), item.key
        assert item.title, item.key
    for leaf in ws.leaves():
        assert leaf.parent in ws.GROUPS, leaf.key


def test_python_and_its_libraries_are_bundled_never_fetched():
    for key in ("studio", "python"):
        assert ws.BY_KEY[key].bundled
    assert "python" not in ws.plan(NOTHING, ws.assess_virtualization(VIRT_ON))


# ── the required/optional rules ──────────────────────────────────────────────────────

def test_required_parts_are_checked_and_greyed():
    picks = ws.choices(NOTHING, ws.assess_virtualization(VIRT_ON))
    for key in ("wsl", "docker", "git", "python"):
        assert picks[key].checked and not picks[key].enabled, key


def test_optional_parts_can_be_toggled_and_start_unticked():
    verdict = ws.assess_virtualization(VIRT_ON)
    picks = ws.choices(NOTHING, verdict)
    for key in ("qemu", "usbipd", "ollama"):
        assert picks[key].enabled and not picks[key].checked, key
    picks = ws.choices(NOTHING, verdict, wanted=["ollama"])
    assert picks["ollama"].checked


def test_the_plan_always_holds_the_required_parts_even_when_unticked():
    verdict = ws.assess_virtualization(VIRT_ON)
    assert ws.plan(NOTHING, verdict, wanted=[]) == ["wsl", "docker", "git"]
    assert ws.plan(NOTHING, verdict, wanted=["ollama", "qemu"]) == [
        "wsl", "docker", "git", "qemu", "ollama"]


def test_already_installed_parts_are_not_installed_again():
    status = dict(NOTHING, docker=ws.INSTALLED, git=ws.INSTALLED)
    picks = ws.choices(status, ws.assess_virtualization(VIRT_ON))
    assert picks["docker"].note == "Already installed" and not picks["docker"].enabled
    assert ws.plan(status, ws.assess_virtualization(VIRT_ON)) == ["wsl"]


# ── the virtualization check ─────────────────────────────────────────────────────────

def test_a_running_hypervisor_wins_over_the_cpu_flags_measured():
    facts = ws.parse_probe(MEASURED_HV_RUNNING)
    assert facts.hypervisor is True and facts.cpu_vmx is False
    v = ws.assess_virtualization(facts)
    assert v.state == ws.OK and not v.blocks_docker
    assert v.to_enable == ()


def test_virtualization_on_with_wsl_features_off_plans_them_with_a_restart():
    v = ws.assess_virtualization(VIRT_ON)
    assert v.state == ws.OK
    assert set(v.to_enable) == {ws.VMP, ws.WSL_FEATURE}


def test_firmware_off_says_why_how_to_turn_it_on_and_what_still_works():
    v = ws.assess_virtualization(FIRMWARE_OFF)
    assert v.state == ws.FIRMWARE_OFF and v.blocks_docker
    text = v.text()
    assert text.startswith("Docker can't run on this PC")
    assert "turned off in the firmware" in text
    assert "BIOS or UEFI" in text
    assert "UEFI Firmware Settings" in text
    assert "Intel Virtualization Technology" in text and "SVM Mode" in text
    assert "Without Docker the Studio still lets you:" in text
    assert "build commands" in text


def test_no_cpu_support_says_no_setting_can_fix_it_and_gives_no_bios_steps():
    v = ws.assess_virtualization(NO_CPU)
    assert v.state == ws.NO_CPU and v.blocks_docker
    assert "No setting can add it" in v.why
    assert v.how_to_fix == ()
    assert v.still_works == ws.STILL_WORKS


def test_no_slat_blocks_docker():
    v = ws.assess_virtualization(ws.VirtFacts(cpu_vmx=True, cpu_slat=False,
                                              firmware_on=True, hypervisor=False))
    assert v.state == ws.NO_SLAT and v.blocks_docker


def test_windows_older_than_2004_blocks_docker_with_the_update_advice():
    v = ws.assess_virtualization(ws.VirtFacts(hypervisor=True, build=18363))
    assert v.state == ws.OLD_WINDOWS and v.blocks_docker
    assert "Windows Update" in v.text()


def test_an_unanswered_probe_does_not_block_but_says_so():
    v = ws.assess_virtualization(ws.VirtFacts(probe_error="PowerShell exited 1"))
    assert v.state == ws.UNKNOWN and not v.blocks_docker
    assert "PowerShell exited 1" in v.why and v.how_to_fix == ws.BIOS_STEPS


def test_parse_probe_survives_garbage():
    assert ws.parse_probe("not json").probe_error
    assert ws.parse_probe("[1]").probe_error
    assert ws.parse_probe('{"vmx":"yes"}').cpu_vmx is None


def test_the_probe_is_hidden_read_only_and_never_raises():
    seen = {}

    def run(argv, **kw):
        seen.update(argv=argv, **kw)
        return subprocess.CompletedProcess(argv, 0, MEASURED_HV_RUNNING, "")
    facts = ws.probe_virtualization(run)
    assert facts.hypervisor is True
    assert seen["argv"][0] == "powershell.exe" and "-NonInteractive" in seen["argv"]
    assert seen["stdin"] is subprocess.DEVNULL
    if os.name == "nt":
        assert seen["creationflags"] & 0x08000000
    for word in ("Enable-", "Set-", "dism", "Install-", "winget"):
        assert word not in ws.PROBE_PS

    def boom(argv, **kw):
        raise OSError("no powershell")
    assert "no powershell" in ws.probe_virtualization(boom).probe_error


# ── THE GUARD: nothing that needs virtualization on a PC that cannot run it ──────────

@pytest.mark.parametrize("facts", [FIRMWARE_OFF, NO_CPU,
                                   ws.VirtFacts(hypervisor=True, build=17763)])
def test_docker_and_wsl_are_never_planned_when_virtualization_is_missing(facts):
    verdict = ws.assess_virtualization(facts)
    every = [i.key for i in ws.leaves()]
    todo = ws.plan(NOTHING, verdict, wanted=every)
    assert todo == ["git", "ollama"]
    picks = ws.choices(NOTHING, verdict, wanted=every)
    for key in ("wsl", "docker", "qemu", "usbipd"):
        assert not picks[key].checked and not picks[key].enabled, key
        assert picks[key].note.startswith("Can't run on this PC"), key
    script = ws.install_script(todo, "s.jsonl", "u")
    assert "Docker.DockerDesktop" not in script and "VirtualMachinePlatform" not in script


# ── the script ───────────────────────────────────────────────────────────────────────

def _full_script():
    todo = ws.plan(NOTHING, ws.assess_virtualization(VIRT_ON),
                   wanted=[i.key for i in ws.leaves()])
    return ws.install_script(todo, r"C:\state\status.jsonl", r"PC\o'brien")


def test_every_winget_call_is_quiet_and_pre_accepts_its_agreements():
    script = _full_script()
    for flag in ("--silent", "--accept-package-agreements", "--accept-source-agreements",
                 "--disable-interactivity", "--source", "--exact"):
        assert f"'{flag}'" in script, flag
    assert script.count("Winget '") == 5      # docker git qemu usbipd ollama


def test_the_script_never_asks_anything_and_never_restarts_by_itself():
    script = _full_script().lower()
    for word in ("read-host", "pause", "-confirm", "restart-computer", "shutdown",
                 "get-credential", "out-gridview"):
        assert word not in script, word
    assert script.count("/norestart") >= 3
    assert "--accept-license" in script and "--quiet" in script
    assert "/verysilent" in script and "/suppressmsgboxes" in script


def test_child_installers_run_hidden():
    script = _full_script()
    assert "-WindowStyle Hidden" in script
    assert "Out-Null" in script


def test_the_direct_download_fallback_checks_the_vendor_signature():
    script = _full_script()
    assert "Get-AuthenticodeSignature" in script
    assert f"'{ws.DOCKER_SIGNER}'" in script and f"'{ws.GIT_SIGNER}'" in script
    assert "Status -ne 'Valid'" in script


def test_quotes_in_paths_and_user_names_cannot_break_out_of_the_strings():
    script = _full_script()
    assert "'PC\\o''brien'" in script
    s2 = ws.install_script(["git"], "C:\\it's\\s.jsonl", "u")
    assert "$status = 'C:\\it''s\\s.jsonl'" in s2


def test_steps_follow_the_plan_order_and_wsl_comes_before_docker():
    script = _full_script()
    pos = [script.index(f"Say '{k}' 'running'") for k in
           ("wsl", "docker", "git", "qemu", "usbipd", "ollama")]
    assert pos == sorted(pos)
    assert script.rstrip().endswith("Say '_end' $(if ($script:reboot) { 'reboot' } else { 'done' }) ''")


def test_the_user_part_is_split_from_the_administrator_part():
    admin, mine = ws.split_by_elevation(["wsl", "docker", "git", "ollama"])
    assert admin == ["wsl", "docker", "git"] and mine == ["ollama"]


def test_powershell_args_are_hidden_inline_and_round_trip():
    args = ws.powershell_args("Say 'x'")
    assert args[args.index("-WindowStyle") + 1] == "Hidden"
    assert "-NonInteractive" in args and "-File" not in args
    enc = args[args.index("-EncodedCommand") + 1]
    assert base64.b64decode(enc).decode("utf-16-le") == "Say 'x'"


@pytest.mark.skipif(not shutil.which("powershell.exe"), reason="needs Windows PowerShell")
def test_every_generated_script_parses_in_powershell(tmp_path):
    p = tmp_path / "all.ps1"
    p.write_text(_full_script(), encoding="utf-8-sig")
    probe = (f"$t=$null;$e=$null;[System.Management.Automation.Language.Parser]::ParseFile("
             f"'{p}',[ref]$t,[ref]$e)|Out-Null;$e.Count")
    r = subprocess.run(["powershell.exe", "-NoProfile", "-NonInteractive", "-Command", probe],
                       capture_output=True, text=True, timeout=60)
    assert r.stdout.strip() == "0", r.stdout + r.stderr


@pytest.mark.skipif(not shutil.which("powershell.exe"), reason="needs Windows PowerShell")
def test_an_empty_plan_runs_and_reports_through_the_status_file(tmp_path):
    """The script's own machinery (no install step at all), run for real as this user:
    its progress lines must be what read_status understands."""
    status = tmp_path / "status.jsonl"
    r = subprocess.run(["powershell.exe", *ws.powershell_args(
        ws.install_script([], str(status), "u"))], capture_output=True, timeout=60,
        stdin=subprocess.DEVNULL)
    assert r.returncode == 0, r.stderr
    steps, end = ws.summarize(ws.read_status(str(status)))
    assert steps == {} and end == {"step": "_end", "state": "done", "detail": ""}


# ── launching ────────────────────────────────────────────────────────────────────────

def test_launch_refuses_under_no_elevation():
    with pytest.raises(ws.LaunchRefused, match="NO_ELEVATION"):
        ws.launch(["git"], "s.jsonl", shell_execute=lambda *a: pytest.fail("ran"))


def test_launch_elevates_once_hidden_and_runs_the_user_part_unelevated(monkeypatch, tmp_path):
    monkeypatch.delenv("HUGMESH_STUDIO_NO_ELEVATION")
    calls = []
    started = ws.launch(["wsl", "docker", "git", "ollama"], str(tmp_path / "s" / "st.jsonl"),
                        user="PC\\me",
                        shell_execute=lambda exe, params: calls.append(("runas", exe, params)) or 7,
                        popen=lambda argv, **kw: calls.append(("user", argv, kw)) or 8)
    assert started == [7, 8]
    (_, exe, params), (_, argv, kw) = calls
    assert exe == "powershell.exe" and "-WindowStyle Hidden" in params
    admin_script = base64.b64decode(params.split()[-1]).decode("utf-16-le")
    assert "Docker.DockerDesktop" in admin_script and "Ollama.Ollama" not in admin_script
    user_script = base64.b64decode(argv[-1]).decode("utf-16-le")
    assert "Ollama.Ollama" in user_script and "Docker" not in user_script
    assert kw["stdin"] is subprocess.DEVNULL
    if os.name == "nt":
        assert kw["creationflags"] & 0x08000000


def test_read_status_skips_broken_lines_and_summarizes(tmp_path):
    p = tmp_path / "s.jsonl"
    p.write_text("\ufeff" + "\n".join([
        json.dumps({"step": "git", "state": "running", "detail": ""}),
        "garbage",
        json.dumps({"step": "git", "state": "done", "detail": ""}),
        json.dumps({"step": "_end", "state": "reboot", "detail": ""})]), encoding="utf-8")
    steps, end = ws.summarize(ws.read_status(str(p)))
    assert steps["git"]["state"] == "done" and end["state"] == "reboot"
    assert ws.read_status(str(tmp_path / "none")) == []


# ── detecting and offering ───────────────────────────────────────────────────────────

def test_detect_finds_programs_on_path_or_in_their_install_folders():
    env = {"ProgramFiles": r"C:\PF", "LOCALAPPDATA": r"C:\L"}
    facts = ws.VirtFacts(features={ws.VMP: 1, ws.WHP: 2})
    docker_exe = os.path.join(r"C:\PF", "Docker", "Docker", "resources", "bin", "docker.exe")
    st = ws.detect(facts, which=lambda c: "git.exe" if c == "git" else None,
                   exists=lambda p: p == docker_exe, env=env, wsl_ok=lambda: True)
    assert st["docker"] == st["git"] == st["wsl"] == ws.INSTALLED
    assert st["python"] == ws.INSTALLED
    assert st["usbipd"] == st["ollama"] == ws.MISSING
    st = ws.detect(ws.VirtFacts(features={ws.VMP: 2}), which=lambda c: None,
                   exists=lambda p: False, env=env, wsl_ok=lambda: True)
    assert st["wsl"] == ws.MISSING


def test_qemu_counts_only_with_the_hypervisor_platform_on():
    st = ws.detect(ws.VirtFacts(features={ws.WHP: 2}), which=lambda c: "x", env={},
                   exists=lambda p: True, wsl_ok=lambda: True)
    assert st["qemu"] == ws.MISSING


def test_quick_check_needs_docker_git_and_wsl():
    yes = dict(which=lambda c: "x", exists=lambda p: False, env={})
    assert ws.required_present_quick(**yes, wsl_ok=lambda: True)
    assert not ws.required_present_quick(**yes, wsl_ok=lambda: False)
    assert not ws.required_present_quick(which=lambda c: None if c == "git" else "x",
                                         exists=lambda p: False, env={}, wsl_ok=lambda: True)


def test_should_offer_on_windows_only_when_something_required_is_missing(tmp_path):
    sd = str(tmp_path)
    done = {k: ws.INSTALLED for k in NOTHING}
    assert ws.should_offer(NOTHING, sd, osname="nt")
    assert not ws.should_offer(done, sd, osname="nt")
    assert not ws.should_offer(NOTHING, sd, osname="posix")
    assert ws.should_offer(done, sd, osname="posix", explicit=True)
    ws.set_dismissed(sd, True)
    assert not ws.should_offer(NOTHING, sd, osname="nt")
    assert ws.should_offer(NOTHING, sd, osname="nt", explicit=True)
    ws.set_dismissed(sd, False)
    assert ws.should_offer(NOTHING, sd, osname="nt")


def test_resume_command_reopens_the_step_from_the_frozen_exe_only():
    assert ws.resume_command(r"C:\Apps\hugmesh-studio.exe") == \
        r"C:\Apps\hugmesh-studio.exe --setup-pc"
    if not getattr(sys, "frozen", False):
        assert ws.resume_command() == ""


# ── the start-up hook in app.py ──────────────────────────────────────────────────────

def test_app_offers_the_step_on_windows_and_skips_a_set_up_pc(monkeypatch):
    from hugmesh_studio import app
    shown = []
    monkeypatch.setattr(ws, "probe_virtualization", lambda: VIRT_ON)
    monkeypatch.setattr(ws, "detect", lambda facts: dict(NOTHING))
    monkeypatch.setattr(ws, "required_present_quick", lambda: False)

    def dialog(sd, **kw):
        shown.append(kw)
        return type("D", (), {"exec": lambda self: 0})()
    assert app._offer_windows_setup(False, osname="nt", dialog=dialog)
    assert shown[0]["facts"] is VIRT_ON
    monkeypatch.setattr(ws, "required_present_quick", lambda: True)
    assert not app._offer_windows_setup(False, osname="nt", dialog=dialog)
    assert app._offer_windows_setup(True, osname="nt", dialog=dialog)
    assert not app._offer_windows_setup(True, osname="posix", dialog=dialog)
    assert len(shown) == 2


def test_the_setup_pc_flag_parses():
    from hugmesh_studio import app
    src = open(app.__file__, encoding="utf-8").read()
    assert '"--setup-pc"' in src     # its order against the handshake: test_generator_dir.py


# ── two scripts, one status file ─────────────────────────────────────────────────────
def test_any_running_reads_popen_objects_and_handles():
    class P:
        def __init__(self, code):
            self.code = code

        def poll(self):
            return self.code
    assert ws.any_running([P(None)]) and not ws.any_running([P(0), P(1)])
    assert ws.any_running([7], handle_running=lambda h: True)
    assert not ws.any_running([7], handle_running=lambda h: False)
    assert ws.any_running([0], handle_running=lambda h: False), "no handle: unknown, wait"


@pytest.mark.skipif(os.name != "nt", reason="runs Windows PowerShell")
def test_two_scripts_appending_at_once_lose_no_line(tmp_path):
    import subprocess
    path = str(tmp_path / "status.jsonl")
    prelude = ws.install_script([], path, "u").split("function Code", 1)[0]
    procs = [subprocess.Popen(
        ["powershell.exe", *ws.powershell_args(
            prelude + f"1..40 | % {{ Say '{who}' 'running' $_ }}")],
        stdin=subprocess.DEVNULL, creationflags=ws._hidden()) for who in ("admin", "user")]
    for p in procs:
        assert p.wait(120) == 0
    got = [(d["step"], d["detail"]) for d in ws.read_status(path)]
    assert len(got) == 80 and len(set(got)) == 80
