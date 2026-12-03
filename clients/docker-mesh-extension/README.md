# HugMesh mesh extension in Docker

Lend a desktop or laptop that runs Docker to an existing HugMesh mesh as a **Kubernetes
worker**, optionally serving **edge AI** (Ollama) on its GPU, held to a share of it. The
full design is [docs/MESH-EXTENSION.md](../../docs/MESH-EXTENSION.md).

This is not the [Docker mesh node](../docker-mesh-node/README.md), which only joins the
tailnet. An extension node joins the mesh's cluster, so:
- **its KEYS are sealed;**
- **its identity is kept on an encrypted volume;**
- **a mesh admin must approve it:** a verified Casdoor login;
- **it runs nothing until an admin adds it to a pool.**

## For the admin: mint a token

```bash
scripts/gen-provision-keys.sh -r mesh-extension -o keys-ext
scripts/seal-mesh-extension-keys.sh keys-ext sealed-ext <mesh-ca.crt> <mesh-ca.key> desk-7 \
    --edge-ai --gpu all --gpu-share 30 --memory 16g
rm -rf keys-ext
```

Give the desktop `sealed-ext/keys.hmkeys` and `sealed-ext/extension.public.json` together.
Send `sealed-ext/unlock.pem` **separately**: it is the only key that opens the bundle.

## For the desktop: start it

```bash
docker build -t hugmesh/mesh-extension clients/docker-mesh-extension
clients/docker-mesh-extension/mesh-extension.sh --bundle keys.hmkeys --unlock unlock.pem
clients/docker-mesh-extension/mesh-extension.sh --logs     # the admin login code is printed here
```

A mesh admin opens the printed URL and signs in. Any other account is refused, and the
node leaves the tailnet. Your own limits (`HUGMESH_CPUS`, `HUGMESH_BUILD_MEMORY`,
`HUGMESH_GPUS`) can only lower what the token allows. `HUGMESH_GPUS=off` keeps your GPU
out entirely.

`--stop` removes the container and keeps the encrypted state. To make the desktop forget
the node, remove the `hugmesh-ext-state` volume.

## What the container needs

The container runs privileged, as a kind node does. That is what running a kubelet and
containerd inside Docker requires, and it is why the node gets no Tailscale SSH. It also
needs:
- `/dev/fuse`, for the encrypted state;
- `--gpus`, for edge AI, with the NVIDIA container toolkit on the host.

On Docker Desktop for Windows or macOS, the Linux VM must support FUSE.

| File | What it is |
|---|---|
| `Dockerfile` | the node image: a kind node base plus tailscale, gocryptfs, python3, Ollama |
| `extension-node.sh` | the `prepare` (PID 1) and `join` (systemd) phases |
| `hugmesh-extension-entrypoint` | PID 1: prepare, then the kind entrypoint |
| `mesh-extension.sh` | the desktop launcher |
| `lib/keys-bundle.sh` | seal and unseal the KEYS; the node's mTLS certificate |
| `lib/state-volume.sh` | the encrypted state volume |
| `lib/role_gate.py` | the verified admin role check |
| `lib/extension_options.py` | the token's options: edge AI, GPU share, limits |
| `lib/gpu-throttle.sh` | the NVIDIA MPS share and memory budget |
| `systemd/` | tailscaled, the join unit, Ollama |
