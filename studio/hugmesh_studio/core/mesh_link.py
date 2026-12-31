"""Turn the KEYS folders one run made into the sticks of ONE cluster (Qt-free).

``gen-provision-keys.sh`` makes each folder on its own and cannot know the others: no
join token, no CA hash, the template's example addresses, and automatic setup off. Until
2026-12-31 the Studio stopped there, so the machines it built never became a cluster.
``scripts/link-mesh-keys.sh`` fills all of it in; this module decides WHICH folders, and
builds the command. The nodes give themselves private addresses that never change, so
the router needs no setup.
"""
from __future__ import annotations

import ntpath
import os

from . import roles

LINK_SCRIPT = os.path.join("scripts", "link-mesh-keys.sh")

#: The control plane's private address (link-mesh-keys.sh's default network). The VPN
#: server's certificate must name it where the pki stick does not carry the CA key.
PKI_PRIVATE_IP = "10.213.77.10"

#: What is left to do by hand, once, after the pki machine's first start.
VAULT_STEP = ("When the main (pki) machine runs for the first time, plug its KEYS stick back "
              "in and run this once on it: sudo hugmesh-vault-init. Sign-in and the site's "
              "gateways start after that, and Vault's keys are saved to the stick.")


def is_cluster_node(role: str) -> bool:
    """Is ``role`` a member of the cluster? A desktop or a small client board also gets a
    KEYS stick, and must never be told to join."""
    return roles.canonicalize(role, default="") in roles.node_roles()


def plan(made) -> tuple[str, list[str], str]:
    """``(pki folder, worker folders, why not)`` for ``made``: ``(role, key profile,
    folder)`` of every stick this run made. No reason and no folders = nothing to link."""
    nodes = [(profile, d) for role, profile, d in made
             if is_cluster_node(role) and os.path.isfile(os.path.join(d, "provision.json"))]
    pki = [d for profile, d in nodes if profile == "pki"]
    workers = [d for profile, d in nodes if profile != "pki"]
    if not workers:
        return "", [], ""
    if len(pki) != 1:
        return "", [], (f"the workers' keys are not linked into a cluster: that needs exactly one "
                        f"pki machine in the same build (found {len(pki)}). Link them with "
                        "scripts/link-mesh-keys.sh --pki FOLDER --worker FOLDER ...")
    return pki[0], workers, ""


def command(generator_dir: str, pki: str, workers: list[str], *, container_image: str = "") -> list[str]:
    """argv that links the folders. ``container_image``: run in the builder image (native
    Windows cannot run the script itself); all folders share one parent there."""
    def args(where):
        out = ["--unique-names", "--pki", where(pki)]
        for w in workers:
            out += ["--worker", where(w)]
        return out
    if not container_image:
        return [os.path.join(generator_dir, LINK_SCRIPT), *args(lambda d: d)]
    parent = ntpath.dirname(ntpath.abspath(pki))
    return ["docker", "run", "--rm", "--init", "-v", f"{generator_dir}:/src", "-v", f"{parent}:/keys",
            "-w", "/src", container_image, "bash", "./" + LINK_SCRIPT.replace(os.sep, "/"),
            *args(lambda d: "/keys/" + ntpath.basename(ntpath.abspath(d)))]
