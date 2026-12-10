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
    assert conf.count("ssl_certificate ") == conf.count("ssl_ecdh_curve      X25519MLKEM768:X25519:secp384r1;")
    assert conf.count("ssl_ecdh_curve") >= 3


def test_the_front_image_is_new_enough_for_that_directive():
    text = _read("tests/stack/compose.local.yaml")
    m = re.search(r"hugmesh-https-front:\n(?:.*\n)*?\s+image: nginx:(\d+)\.(\d+)", text)
    assert m and (int(m.group(1)), int(m.group(2))) >= (1, 29), "nginx < 1.29 cannot load X25519MLKEM768"
    derp = _read("tests/scripts/test-headscale-embedded-derp-live.sh")
    m = re.search(r'NGINX_IMAGE="\$\{DERP_LIVE_NGINX_IMAGE:-nginx:(\d+)\.(\d+)', derp)
    assert m and (int(m.group(1)), int(m.group(2))) >= (1, 29)
