""""Make Secure Boot keys" on the Build page (the operator's ask, 2026-12-14).

The builder makes a throwaway org key when given none, so every build signed with a
different key. The button makes one key + cert, once, where the operator keeps it
(core/secureboot_keys.py), and fills --secureboot-key / --secureboot-cert.
"""
import os
import shutil
import stat
import subprocess
import types

import pytest

from hugmesh_studio.core import secureboot_keys as sbk

needs_openssl = pytest.mark.skipif(shutil.which("openssl") is None,
                                   reason="no openssl on this host")


@needs_openssl
def test_make_writes_an_owner_only_key_and_a_der_cert(tmp_path):
    folder = str(tmp_path / "sb" / "one")
    made = sbk.make(folder, "Shop")
    assert made.key == os.path.join(folder, "kernel_key.pem")
    assert made.cert == os.path.join(folder, "kernel_key.der")
    assert stat.S_IMODE(os.stat(made.key).st_mode) == 0o600
    assert stat.S_IMODE(os.stat(folder).st_mode) == 0o700
    with open(made.key) as f:
        assert "PRIVATE KEY" in f.read()
    out = subprocess.run(["openssl", "x509", "-inform", "DER", "-in", made.cert,
                          "-noout", "-subject", "-enddate"],
                         capture_output=True, text=True, check=True).stdout
    assert "HugMesh Systems" in out and "HugMesh Secure Boot Shop" in out
    bits = subprocess.run(["openssl", "rsa", "-in", made.key, "-noout", "-text"],
                          capture_output=True, text=True, check=True).stdout
    assert "4096 bit" in bits.splitlines()[0]


@needs_openssl
def test_an_existing_key_is_never_overwritten(tmp_path):
    folder = str(tmp_path / "sb")
    made = sbk.make(folder)
    before = open(made.key).read()
    with pytest.raises(sbk.SecureBootKeyError, match="already holds"):
        sbk.make(folder)
    assert open(made.key).read() == before


def test_a_failed_openssl_leaves_no_half_made_files(tmp_path):
    def runner(argv, **kw):
        # openssl writes a key, then fails: nothing must be left behind
        out = argv[argv.index("-keyout") + 1]
        open(out, "w").write("partial")
        return types.SimpleNamespace(returncode=1, stdout="", stderr="bad subject\n")
    folder = str(tmp_path / "sb")
    with pytest.raises(sbk.SecureBootKeyError, match="bad subject"):
        sbk.make(folder, runner=runner)
    assert os.listdir(folder) == []


def test_missing_openssl_says_so(tmp_path, monkeypatch):
    monkeypatch.setattr(sbk.shutil, "which", lambda _n: None)
    with pytest.raises(sbk.SecureBootKeyError, match="openssl is not installed"):
        sbk.make(str(tmp_path / "sb"))
    assert not (tmp_path / "sb").exists()


def test_the_subject_keeps_only_plain_brand_characters():
    assert sbk._subject("Shop/O=evil") == "/O=HugMesh Systems/CN=HugMesh Secure Boot ShopOevil/"
    assert sbk._subject("") == "/O=HugMesh Systems/CN=HugMesh Secure Boot/"


def test_each_press_gets_its_own_folder_under_the_state_dir(tmp_path, monkeypatch):
    monkeypatch.setenv("HUGMESH_STUDIO_STATE_DIR", str(tmp_path))
    a = sbk.default_folder(0)
    b = sbk.default_folder(3600)
    assert a != b and os.path.dirname(a) == os.path.join(str(tmp_path), "secureboot")
