#!/bin/bash
# Example post-provision hook. Referenced from provision.json "run": [ ... ].
#
# Runs at the very end of first-boot provisioning, as root, after users,
# network, certs, headscale, tailscale and Kubernetes have been processed.
#
# The KEYS mount is available read-only at the path in $KEYS_BASE so you
# can read additional secrets from the stick here.
set -euo pipefail

echo "[post-provision] hook running; KEYS at ${KEYS_BASE:-<none>}"

# Do not relabel the node here. First boot already gives every node the labels its role
# needs, and this hook ran last: a role label set here took a pki node away from Cassandra.
