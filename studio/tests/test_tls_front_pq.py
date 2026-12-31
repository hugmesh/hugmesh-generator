"""The local stack's HTTPS front door offers the post-quantum hybrid key exchange, and the image
that serves it can load that directive (an older OpenSSL refuses to start on an unknown group)."""
from __future__ import annotations

import os
import re

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))


def _read(rel):
    with open(os.path.join(REPO, rel), encoding="utf-8") as fh:
        return fh.read()


def test_every_tls_server_block_offers_the_hybrid_group_first():
    conf = _read("tests/stack/tls-front/default.conf")
    assert conf.count("ssl_certificate ") == conf.count("ssl_ecdh_curve      X25519MLKEM768:SecP384r1MLKEM1024:secp384r1;")
    assert conf.count("ssl_ecdh_curve") >= 3


def test_the_front_image_is_new_enough_for_that_directive():
    text = _read("tests/stack/compose.local.yaml")
    m = re.search(r"hugmesh-https-front:\n(?:.*\n)*?\s+image: nginx:(\d+)\.(\d+)", text)
    assert m and (int(m.group(1)), int(m.group(2))) >= (1, 29), "nginx < 1.29 cannot load X25519MLKEM768"
    derp = _read("tests/scripts/test-headscale-embedded-derp-live.sh")
    m = re.search(r'NGINX_IMAGE="\$\{DERP_LIVE_NGINX_IMAGE:-nginx:(\d+)\.(\d+)', derp)
    assert m and (int(m.group(1)), int(m.group(2))) >= (1, 29)


HYBRID = "X25519MLKEM768:SecP384r1MLKEM1024:secp384r1"


def test_every_in_cluster_tls_nginx_offers_the_hybrid_and_runs_an_image_that_loads_it():
    base = "specs/cluster/manifests/"
    for rel in ("akkoma/akkoma.yaml", "tuwunel/tuwunel.yaml", "edge-ai/agent-gpu-pool.yaml"):
        text = _read(base + rel)
        assert text.count("ssl_verify_depth ") - text.count("proxy_ssl_verify_depth ") \
            == text.count(f"ssl_ecdh_curve {HYBRID};") >= 1, rel
        m = re.search(r"image: nginxinc/nginx-unprivileged:(\d+)\.(\d+)", text)
        assert m and (int(m.group(1)), int(m.group(2))) >= (1, 29), rel
    for rel in ("tuwunel/tuwunel.yaml", "assistant/nginx.conf"):
        assert re.search(rf"proxy_ssl_conf_command\s+Groups {HYBRID};", _read(base + rel)), rel
    m = re.search(r"nginx-unprivileged:(\d+)\.(\d+)", _read(base + "assistant/deployment.yaml"))
    assert m and (int(m.group(1)), int(m.group(2))) >= (1, 29)


def test_sshd_prefers_ml_kem_then_p384_and_never_p256():
    conf = _read("specs/etc/ssh/sshd_config.d/hardened.conf")
    kex = re.search(r"^KexAlgorithms (.+)$", conf, re.M).group(1).split(",")
    assert kex[:3] == ["mlkem768x25519-sha256", "sntrup761x25519-sha512", "ecdh-sha2-nistp384"]
    keys = re.search(r"^HostKeyAlgorithms (.+)$", conf, re.M).group(1).split(",")
    assert keys == ["ecdsa-sha2-nistp384", "ssh-ed25519"]


def test_no_certificate_the_mesh_issues_uses_p256():
    for rel in ("specs/etc/keys-provision/provision.sh", "scripts/gen-provision-keys.sh",
                "clients/docker-mesh-extension/lib/keys-bundle.sh"):
        text = _read(rel)
        assert "ec_paramgen_curve:P-384" in text, rel
        assert not re.search(r"ec_paramgen_curve:(P-256|prime256v1)", text), rel
