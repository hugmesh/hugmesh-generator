"""Encrypted mesh export (core/mesh_export.py). Every secret here is made up."""
from __future__ import annotations

import json
import os
import stat

import pytest

from hugmesh_studio.core import mesh_export as me

pytestmark = pytest.mark.skipif(bool(me.unavailable_reason()), reason="needs python-cryptography>=47")

PW = "correct horse battery"
REC = {"id": "20261209-000000-abcdef", "label": "m", "config": {"domains": []}}


@pytest.fixture
def secrets(tmp_path):
    a, b = tmp_path / "e2e-credentials", tmp_path / "vpn.conf"
    a.write_text("ADMIN_PASSWORD=hunter2-FAKE\n")
    b.write_text("[Interface]\nPrivateKey = FAKEFAKE\n")
    os.chmod(a, 0o600)
    return me.collect_files({"e2e": str(a), "egress_vpn": str(b), "missing": str(tmp_path / "no")})


def _payload(files):
    return me.build_payload(REC, auth_key="tskey-FAKE", files=files)


def test_collect_skips_missing_and_records_mode(secrets):
    assert sorted(secrets) == ["e2e", "egress_vpn"]
    assert secrets["e2e"]["mode"] == 0o600


def test_round_trip_with_a_passphrase(secrets):
    text = me.seal(_payload(secrets), PW)
    got = me.open_sealed(text, PW)
    assert got["record"] == REC and got["secrets"]["auth_key"] == "tskey-FAKE"
    assert got["secrets"]["files"] == secrets


def test_nothing_secret_is_readable_in_the_file(secrets):
    text = me.seal(_payload(secrets), PW)
    for needle in ("tskey-FAKE", "hunter2", "FAKEFAKE", "ADMIN_PASSWORD", "20261209"):
        assert needle not in text
    h = json.loads(text)
    assert h["cipher"] == "AES-256-GCM" and h["kdf"]["name"] == "scrypt" and "kem" not in h


def test_two_seals_of_the_same_data_differ(secrets):
    assert me.seal(_payload(secrets), PW) != me.seal(_payload(secrets), PW)


def test_a_short_passphrase_is_refused(secrets):
    with pytest.raises(me.ExportError, match="at least 12"):
        me.seal(_payload(secrets), "short")


def test_wrong_passphrase_and_tampering_read_the_same(secrets):
    text = me.seal(_payload(secrets), PW)
    with pytest.raises(me.ExportError, match="cannot be opened"):
        me.open_sealed(text, PW + "x")
    h = json.loads(text)
    h["kdf"]["n"] = 2 ** 15                      # a header parameter is authenticated
    with pytest.raises(me.ExportError, match="cannot be opened"):
        me.open_sealed(json.dumps(h), PW)
    h = json.loads(text)
    h["ct"] = h["ct"][:-8] + "AAAAAAA="
    with pytest.raises(me.ExportError, match="cannot be opened"):
        me.open_sealed(json.dumps(h), PW)


def test_post_quantum_recipient_needs_both_the_key_and_the_passphrase(secrets):
    pub, priv = me.generate_recipient_keypair()
    assert len(pub) == 1568 and len(priv) == 64
    text = me.seal(_payload(secrets), PW, recipient_public=pub)
    assert json.loads(text)["kem"]["name"] == "ML-KEM-1024"
    assert me.open_sealed(text, PW, recipient_private=priv)["record"] == REC
    with pytest.raises(me.ExportError, match="private key"):
        me.open_sealed(text, PW)
    _p2, other = me.generate_recipient_keypair()
    with pytest.raises(me.ExportError, match="cannot be opened"):
        me.open_sealed(text, PW, recipient_private=other)
    with pytest.raises(me.ExportError, match="cannot be opened"):
        me.open_sealed(text, PW + "x", recipient_private=priv)


def test_a_bad_recipient_public_key_is_refused(secrets):
    with pytest.raises(me.ExportError, match="public key"):
        me.seal(_payload(secrets), PW, recipient_public=b"x" * 10)


@pytest.mark.parametrize("text", ["", "not json", "[]", '{"format":"other"}'])
def test_junk_is_not_an_export(text):
    with pytest.raises(me.ExportError, match="not a HugMesh"):
        me.open_sealed(text, PW)


def test_an_absurd_scrypt_cost_in_an_untrusted_file_is_refused(secrets):
    h = json.loads(me.seal(_payload(secrets), PW))
    h["kdf"]["n"] = 2 ** 30
    with pytest.raises(me.ExportError, match="damaged"):
        me.open_sealed(json.dumps(h), PW)


def test_key_files_round_trip_and_the_private_one_is_0600_and_not_overwritten(tmp_path):
    pub, priv = me.generate_recipient_keypair()
    kp = str(tmp_path / ("me" + me.KEY_EXTENSION))
    me.write_key_file(kp, priv, private=True)
    assert stat.S_IMODE(os.stat(kp).st_mode) == 0o600
    assert me.read_key_file(kp) == priv
    with pytest.raises(FileExistsError):
        me.write_key_file(kp, priv, private=True)
    (tmp_path / "bad").write_text("RSA\nabc\n")
    with pytest.raises(me.ExportError, match="not a ML-KEM"):
        me.read_key_file(str(tmp_path / "bad"))


def test_restore_writes_0600_files_under_the_root_and_never_where_the_export_says(secrets, tmp_path):
    payload = me.open_sealed(me.seal(_payload(secrets), PW), PW)
    root = tmp_path / "restored"
    out = me.restore_files(payload, str(root))
    assert open(out["e2e"]).read() == "ADMIN_PASSWORD=hunter2-FAKE\n"
    assert stat.S_IMODE(os.stat(out["e2e"]).st_mode) == 0o600
    assert all(p.startswith(str(root.resolve())) for p in out.values())


@pytest.mark.parametrize("label", ["../x", "a/b", "..", "", "a\\b"])
def test_restore_refuses_an_unsafe_label(label, tmp_path):
    p = {"secrets": {"files": {label: {"path": "/etc/x", "b64": "eA=="}}}}
    with pytest.raises(me.ExportError, match="unsafe"):
        me.restore_files(p, str(tmp_path / "r"))
    assert not (tmp_path / "x").exists()


def test_restore_ignores_a_traversing_original_path(tmp_path):
    p = {"secrets": {"files": {"k": {"path": "/../../etc/passwd", "b64": "eA=="}}}}
    out = me.restore_files(p, str(tmp_path / "r"))
    assert out["k"] == str((tmp_path / "r" / "k" / "passwd").resolve())


def _fake_generator(tmp_path):
    g = tmp_path / "gen"
    (g / "keys-out" / "vault").mkdir(parents=True)
    (g / "keys-out" / "vault" / "secrets.json").write_text('{"root":"FAKE-ROOT"}')
    (g / "keys-out" / "unseal.key").write_text("FAKE-UNSEAL")
    os.symlink("/etc/hostname", g / "keys-out" / "evil-link")
    e2e = g / ".e2e-credentials"
    e2e.write_text("ADMIN=FAKE")
    vpn = tmp_path / "wg.conf"
    vpn.write_text("PrivateKey=FAKE")
    rec = dict(REC, credentials={"e2e_file": {"path": str(e2e)},
                                 "secrets_json": {"path": str(g / "keys-out" / "vault" / "secrets.json")}},
               config={"egress_vpn_conf": str(vpn), "auth_key": ""})
    return str(g), rec


def test_sources_cover_credentials_vpn_and_keys_out_without_following_links(tmp_path):
    gen, rec = _fake_generator(tmp_path)
    src = me.secret_sources(rec, gen)
    assert {"e2e-credentials", "vault-secrets", "egress-vpn-conf"} <= set(src)
    assert any(v.endswith("unseal.key") for v in src.values())
    assert not any("evil-link" in v for v in src.values())
    assert sum(v.endswith("secrets.json") for v in src.values()) == 1      # not listed twice


def test_export_then_import_gives_a_startable_mesh_with_a_fresh_id(tmp_path):
    gen, rec = _fake_generator(tmp_path)
    text = me.export_text(rec, generator_dir=gen, auth_key="tskey-FAKE", passphrase=PW)
    for needle in ("FAKE-ROOT", "FAKE-UNSEAL", "tskey-FAKE", "PrivateKey"):
        assert needle not in text
    dest = tmp_path / "there"
    new, auth = me.import_record(text, PW, dest_root=str(dest))
    assert auth == "tskey-FAKE"
    assert new["id"] != rec["id"] and new["label"] == rec["label"]
    assert "auth_key" not in json.dumps(new) or new["config"].get("auth_key", "") == ""
    for key, want in (("e2e_file", "ADMIN=FAKE"), ("secrets_json", '{"root":"FAKE-ROOT"}')):
        path = new["credentials"][key]["path"]
        assert path.startswith(str(dest.resolve())) and open(path).read() == want
    assert open(new["config"]["egress_vpn_conf"]).read() == "PrivateKey=FAKE"
    assert any(n.startswith("Imported") for n in new["notes"])
