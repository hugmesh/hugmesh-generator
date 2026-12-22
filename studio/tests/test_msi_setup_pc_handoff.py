"""The MSI's last page hands over to the Studio's "Set up this PC" step.

The MSI stays per-user (no administrator, no UAC). Docker Desktop, WSL2 and Git need an
administrator and a virtualization check, which core/windows_setup.py does; the MSI's
finish page runs ``hugmesh-studio.exe --setup-pc`` with its box ticked by default. These
tests read Package.wxs, check packaging/wix/verify_msi.py's new checks on good and broken
tables, and, where WiX 6 and msilib exist (a Windows developer machine), build a real
MSI from a stand-in tree and read the rows back.
"""
from __future__ import annotations

import importlib.util
import os
import shutil
import subprocess
import sys
import warnings
import xml.dom.minidom

import pytest

STUDIO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WIX = os.path.join(STUDIO_ROOT, "packaging", "wix")
PACKAGE = os.path.join(WIX, "Package.wxs")
NS = "http://wixtoolset.org/schemas/v4/wxs"


def _verify_msi():
    spec = importlib.util.spec_from_file_location("verify_msi", os.path.join(WIX, "verify_msi.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _doc():
    return xml.dom.minidom.parse(PACKAGE)


def test_package_wxs_is_well_formed_and_stays_per_user():
    pkg = _doc().getElementsByTagNameNS(NS, "Package")[0]
    assert pkg.getAttribute("Scope") == "perUser"


def test_the_finish_page_runs_the_studio_with_setup_pc_ticked_by_default():
    doc = _doc()
    props = {p.getAttribute("Id"): p.getAttribute("Value")
             for p in doc.getElementsByTagNameNS(NS, "Property")}
    assert props["WIXUI_EXITDIALOGOPTIONALCHECKBOX"] == "1"
    assert "set up this PC" in props["WIXUI_EXITDIALOGOPTIONALCHECKBOXTEXT"]
    ca = [c for c in doc.getElementsByTagNameNS(NS, "CustomAction")
          if c.getAttribute("Id") == "LaunchSetupPc"]
    assert len(ca) == 1
    assert ca[0].getAttribute("ExeCommand") == '"[INSTALLFOLDER]hugmesh-studio.exe" --setup-pc'
    assert ca[0].getAttribute("Return") == "asyncNoWait"
    pub = [p for p in doc.getElementsByTagNameNS(NS, "Publish")
           if p.getAttribute("Value") == "LaunchSetupPc"]
    assert len(pub) == 1
    assert pub[0].getAttribute("Dialog") == "ExitDialog"
    assert pub[0].getAttribute("Control") == "Finish"
    assert "NOT Installed" in pub[0].getAttribute("Condition")


GOOD_PROPS = {"WIXUI_EXITDIALOGOPTIONALCHECKBOX": "1",
              "WIXUI_EXITDIALOGOPTIONALCHECKBOXTEXT": "Open HugMesh Image Studio and set up this PC"}
GOOD_ACTIONS = [{"Action": "LaunchSetupPc", "Type": "226", "Source": "INSTALLFOLDER",
                 "Target": '"[INSTALLFOLDER]hugmesh-studio.exe" --setup-pc'}]
GOOD_EVENTS = [{"Dialog_": "ExitDialog", "Control_": "Finish", "Event": "DoAction",
                "Argument": "LaunchSetupPc",
                "Condition": "WIXUI_EXITDIALOGOPTIONALCHECKBOX = 1 AND NOT Installed"}]


def test_verify_msi_passes_the_hand_off():
    assert all(ok for ok, _ in _verify_msi().setup_pc_checks(GOOD_PROPS, GOOD_ACTIONS, GOOD_EVENTS))


@pytest.mark.parametrize("broken", ["no-flag", "no-event", "unticked", "on-removal"])
def test_verify_msi_fails_each_broken_hand_off(broken):
    props, actions, events = dict(GOOD_PROPS), [dict(GOOD_ACTIONS[0])], [dict(GOOD_EVENTS[0])]
    if broken == "no-flag":
        actions[0]["Target"] = '"[INSTALLFOLDER]hugmesh-studio.exe"'
    elif broken == "no-event":
        events = []
    elif broken == "unticked":
        props["WIXUI_EXITDIALOGOPTIONALCHECKBOX"] = "0"
    elif broken == "on-removal":
        events[0]["Condition"] = "WIXUI_EXITDIALOGOPTIONALCHECKBOX = 1"
    results = _verify_msi().setup_pc_checks(props, actions, events)
    assert not all(ok for ok, _ in results), broken


def test_the_wine_build_exports_the_tables_the_check_reads():
    script = open(os.path.join(STUDIO_ROOT, "packaging", "build-msi-wine.sh"), encoding="utf-8").read()
    line = next(ln for ln in script.splitlines() if "for t in Property File" in ln)
    assert " CustomAction " in line and " ControlEvent;" in line


def _msilib():
    with warnings.catch_warnings():
        warnings.simplefilter("ignore", DeprecationWarning)
        try:
            import msilib
        except ImportError:
            return None
    return msilib


@pytest.mark.skipif(not shutil.which("wix") or os.name != "nt" or _msilib() is None,
                    reason="needs WiX 6 with its UI extension and msilib (Windows, Python <= 3.12)")
def test_a_real_wix_build_carries_the_hand_off(tmp_path):
    msilib = _msilib()
    app = tmp_path / "app"
    (app / "_internal").mkdir(parents=True)
    shutil.copy(os.path.join(os.environ.get("SystemRoot", r"C:\Windows"), "System32", "notepad.exe"),
                app / "hugmesh-studio.exe")
    (app / "_internal" / "a.txt").write_text("x")
    ico = tmp_path / "i.ico"
    # a 1x1 32-bit .ico, enough for WiX's Icon table
    ico.write_bytes(bytes.fromhex("0000010001000101000001002000300000001600000028000000010000000200"
                                  "0000010020000000000000000000000000000000000000000000000000ff3366aa"
                                  "00000000"))
    rtf = tmp_path / "l.rtf"
    rtf.write_text(r"{\rtf1\ansi License}")
    out = tmp_path / "t.msi"
    r = subprocess.run(["wix", "build", "-arch", "x64", "-define", "Version=0.7.0",
                        "-define", f"IconFile={ico}", "-define", f"LicenseFile={rtf}",
                        "-define", f"AppDir={app}", "-ext", "WixToolset.UI.wixext",
                        "-out", str(out), PACKAGE, os.path.join(WIX, "Files.wxs")],
                       capture_output=True, text=True, timeout=300)
    assert r.returncode == 0, r.stdout + r.stderr
    db = msilib.OpenDatabase(str(out), msilib.MSIDBOPEN_READONLY)

    def rows(sql, n):
        v = db.OpenView(sql)
        v.Execute(None)
        got = []
        while (rec := v.Fetch()):
            got.append({i: rec.GetString(i) for i in range(1, n + 1)})
        v.Close()
        return got
    acts = rows("SELECT Action,Source,Target FROM CustomAction", 3)
    evs = rows("SELECT Dialog_,Control_,Event,Argument,Condition FROM ControlEvent", 5)
    props = rows("SELECT Property,Value FROM Property", 2)
    results = _verify_msi().setup_pc_checks(
        {p[1]: p[2] for p in props},
        [{"Action": a[1], "Source": a[2], "Target": a[3]} for a in acts],
        [{"Dialog_": e[1], "Control_": e[2], "Event": e[3], "Argument": e[4],
          "Condition": e[5]} for e in evs])
    assert all(ok for ok, _ in results), results
