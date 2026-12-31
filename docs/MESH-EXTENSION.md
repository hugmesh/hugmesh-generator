# Mesh extension in Docker — a desktop joins the cluster, encrypted, admin-approved

A **mesh-extension node** lends a desktop or laptop that already runs Docker to an
existing HugMesh mesh as a **Kubernetes worker**, with optional **edge AI** (Ollama on
its GPU). Nothing is flashed or installed on the host besides the container.

It differs from the [Docker mesh node](../clients/docker-mesh-node/README.md), which only
joins the tailnet. An extension node joins the mesh's cluster, so it is guarded much
harder:

| Concern | How |
|---|---|
| The KEYS (pre-auth key, kubeadm token, node keys) | sealed: CMS AES-256-GCM to a one-off P-384 key; opened only into tmpfs |
| The node's identity on disk | an encrypted gocryptfs volume keyed from the sealed KEYS; no plain fallback |
| Traffic to mesh services | mTLS with a per-node client certificate from the mesh CA |
| Who may start one | a **verified** Casdoor token holding ROLE_ADMIN or ROLE_SUPERADMIN |
| What runs on it | nothing, until an admin adds it to a pool (it joins tainted) |
| How much of the desktop it may use | CPU, memory and GPU limits from the token; the desktop owner can only lower them |
| GPU share | NVIDIA MPS compute share and memory budget, read back; otherwise the GPU is not used |

## 1. Minting the token (an admin, on the generator host)

```bash
# on the running control-plane node: what one desktop needs to join, into an empty folder
sudo hugmesh-extension-keys /mnt/usb/join-desk-7

# where the mesh CA key is: the KEYS folder for an extension node (KEYS only)
scripts/gen-provision-keys.sh -r mesh-extension -o keys-ext

# seal it, choosing what this node may do
scripts/seal-mesh-extension-keys.sh keys-ext sealed-ext <mesh-ca.crt> <mesh-ca.key> desk-7 \
    --join /mnt/usb/join-desk-7 \
    --edge-ai --edge-ai-models llama3.2:3b,nomic-embed-text \
    --gpu all --gpu-share 30 --gpu-vram 6144 --cpus 6 --memory 16g
```

This writes `sealed-ext/keys.hmkeys` (the token) and `sealed-ext/unlock.pem` (the only key
that opens it). Hand them over **separately**. The bundle can travel anywhere. The unlock
key goes to the desktop as a Docker secret. Then delete `keys-ext` and the join folder.

`hugmesh-extension-keys` creates a cluster join token and a VPN key that works once, and
reads the cluster address, the cluster CA's hash, the VPN control server and the sign-in
address from the running cluster. Both secrets expire after 24 hours (`--hours N`, at most
168) and are never printed. Collect a new folder for every desktop. It also prints the
cluster's Kubernetes version, which decides the `KIND_NODE_IMAGE` (section 5). When it
cannot tell an address, or the VPN server is set to one only the control plane reaches, it
stops and asks for `--login-server` or `--issuer`.

Sealing refuses:
- a CA private key inside the folder;
- a CA that is not the folder's own `certs/cluster-ca.crt`;
- a folder without the join material;
- edge AI without a GPU;
- a GPU share outside 1–100%;
- under 4g of memory for a model server.

| Option | Meaning | Default |
|---|---|---|
| `--edge-ai` | run Ollama on this node | off |
| `--edge-ai-models a,b`, `--edge-ai-model-default m` | the models it serves | `llama3.2:3b` |
| `--gpu none\|all\|0,1` | the GPUs it may use | none |
| `--gpu-share PCT` | the share of the GPU's compute (MPS) | 50 |
| `--gpu-vram MIB` | its GPU memory budget (MPS) | none |
| `--cpus N`, `--memory SIZE` | CPU and memory caps (swap pinned to memory) | uncapped |
| `--ollama-parallel N`, `--ollama-max-models N` | Ollama's request and model caps | 1, 1 |

## 2. Starting it (on the desktop)

```bash
clients/docker-mesh-extension/mesh-extension.sh --bundle keys.hmkeys --unlock unlock.pem
```

The launcher reads the desktop's own limits, the same knobs as
[RESOURCE-LIMITS.md](RESOURCE-LIMITS.md) (`HUGMESH_CPUS`, `HUGMESH_BUILD_MEMORY`,
`HUGMESH_GPUS`). They can only **lower** what the token allows. `HUGMESH_GPUS=off` keeps
the GPU out entirely and turns edge AI off, and the node says so.

In order, the node:

1. opens the bundle into tmpfs and checks the node certificate and the options;
2. mounts its encrypted state volume and links the identity paths into it;
3. joins the tailnet with `tag:hugmesh`, the membership tag every worker carries, which
   reaches only the pod and service networks. Unlike a worker, it advertises no routes,
   so the mesh never routes through a desktop. It has no Tailscale SSH, because a shell in
   the privileged container is root on the desktop. The headscale policy is unchanged;
   what sets the node apart (taint, labels, pools) lives in Kubernetes;
4. runs the **Casdoor device-code login**: the person starting the node signs in, and the
   signed token must carry ROLE_ADMIN or ROLE_SUPERADMIN. Otherwise the node logs out of
   the tailnet and stops. It never reaches the cluster;
5. `kubeadm join`s as a worker with the tailnet address as its node IP, labelled
   `hugmesh.net/extension=true`, `hugmesh.net/extension-node=<name>`,
   `hugmesh.net/extension-admin=<the admin who started it>` and, when they apply,
   `hugmesh.net/edge-ai=true` and `hugmesh.net/gpu-share=<pct>`, and **tainted**
   `hugmesh.net/extension=true:NoSchedule`;
6. with edge AI on and a usable GPU, starts the MPS throttle (section 4). It then starts
   Ollama with the token's caps, listening on the node address only, and stages a copy of
   the node certificate for the pool proxy. Ollama serves nothing until an admin pools the
   node.

## 3. Pools — what an admin adds a node to

A tainted extension node runs nothing until an admin or the devops stack adds it to a
**pool**:

| Pool | What joins it | Label (set by an admin) | Effect |
|---|---|---|---|
| `ai-task:<task>` | a joined desktop | `node-restriction.kubernetes.io/hugmesh-ai-task-<task>=true` | that AI task's pods (`edge-ai-analysis`, `edge-ai-tts`) may run there |
| `agent-gpu` | an edge device or desktop with edge AI | `node-restriction.kubernetes.io/hugmesh-pool-agent-gpu=true` | its Ollama joins the agents' GPU pool, `https://hugmesh-agent-gpu-pool.hugmesh-inference.svc` |

```bash
scripts/extension-pool.sh list
scripts/extension-pool.sh add    desk-7 agent-gpu
scripts/extension-pool.sh add    desk-7 ai-task:edge-ai-analysis
scripts/extension-pool.sh remove desk-7 ai-task:edge-ai-analysis
```

**Only admins can do this.** The command uses your own kubeconfig, and needs the
`hugmesh-extension-pools` ClusterRole: patch node labels and delete pods. That role is
bound to admin-bff's service account, so the admin console can drive the same operation
after admin-bff has checked the caller's ROLE_ADMIN or ROLE_SUPERADMIN.

**The node can never put itself in a pool.** The pool labels live under
`node-restriction.kubernetes.io/`, a prefix the NodeRestriction admission plugin forbids a
kubelet to set, even on its own node. Every other label the node carries (`edge-ai`,
`gpu-share`, `extension-admin`) is a claim the node makes about itself. None of them
grants anything.

**Leaving a pool:**
- leaving `agent-gpu` removes the node's proxy pod with the label;
- leaving an AI task also deletes that task's pods still running on the node, because the
  scheduler never moves pods that are already running.

**How the agents' pool works:** each pooled node runs one `hugmesh-agent-gpu-proxy` pod,
from `specs/cluster/manifests/edge-ai/agent-gpu-pool.yaml`. The proxy:
- presents the node's mesh-CA certificate, which carries the pool Service's name;
- requires a mesh-CA client certificate over TLS 1.3 (Vault's `pki_int` chains to the same
  CA, so the cluster's service certificates are accepted);
- forwards to the node's own Ollama.

Ollama listens on the node address only, which no tailnet peer can reach. The mesh ACL
allows only the pod and service networks, so the proxy is the only way in.

## 4. The GPU throttle

A container gets whole GPUs. NVIDIA MPS makes a share enforceable. The node starts the
MPS control daemon, sets the default active-thread percentage (the token's share) and
the per-GPU pinned-memory budget, and **reads both back**. A daemon that does not start,
or does not apply either value, means the GPU is not used, and the node says why. On a
GPU MPS cannot throttle (AMD, Intel), a share below 100% is declined.

There is **one path to the GPU**: the node's own Ollama, an MPS client. The node container
runs it as the `hugmesh-ollama` systemd unit, started by the join phase only when the
throttle took. The NVIDIA device plugin is not installed on extension nodes, so no pod can
claim `nvidia.com/gpu` there.

## 5. What only a real run can confirm

The suites below are offline. They use real cryptography, real tokens and stateful stubs
for gocryptfs, MPS, tailscale and kubeadm. A person still has to check, on a real mesh
and a desktop with an NVIDIA GPU:
- the image's kubelet joining over the tailnet;
- gocryptfs on the Docker volume;
- MPS actually holding Ollama to the share (`nvidia-smi` under load);
- the admin console's pool screen;
- the way from the desktop to the cluster API. The mesh policy lets a member reach the pod
  and service networks only, while `kubeadm join` dials the control plane's own address on
  port 6443, so a desktop that is not on the control plane's LAN may not get through;
- pod traffic between the desktop and the other nodes: Calico sends it to the nodes' own
  addresses (VXLAN), which that policy does not cover either;
- the sign-in address: the node trusts only the mesh CA there, so a public address with a
  public certificate is refused.

Tests: `tests/scripts/test-mesh-extension-{keys-bundle,state-volume,role-gate,options,gpu-throttle,node,launcher,pool}.sh`
and `test-extension-keys.sh`.

A kubelet may be at most three minor versions older than the mesh's control plane, and never
newer. Build the image with the matching `KIND_NODE_IMAGE`; `kubeadm join`'s KubeletVersion
preflight refuses a mismatch.
