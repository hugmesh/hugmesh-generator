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
# the KEYS folder for an extension node (KEYS only: worker join material + device registry)
scripts/gen-provision-keys.sh -r mesh-extension -o keys-ext

# seal it, choosing what this node may do
scripts/seal-mesh-extension-keys.sh keys-ext sealed-ext <mesh-ca.crt> <mesh-ca.key> desk-7 \
    --edge-ai --edge-ai-models llama3.2:3b,nomic-embed-text \
    --gpu all --gpu-share 30 --gpu-vram 6144 --cpus 6 --memory 16g
```

This writes `sealed-ext/keys.hmkeys` (the token) and `sealed-ext/unlock.pem` (the only key
that opens it). Hand them over **separately**. The bundle can travel anywhere. The unlock
key goes to the desktop as a Docker secret. Then delete `keys-ext`.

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
3. joins the tailnet as `tag:mesh-extension`, a membership tag that grants nothing;
4. runs the **Casdoor device-code login**: the person starting the node signs in, and the
   signed token must carry ROLE_ADMIN or ROLE_SUPERADMIN. Otherwise the node logs out of
   the tailnet and stops. It never reaches the cluster;
5. `kubeadm join`s as a worker with the tailnet address as its node IP, labelled
   `hugmesh.net/extension=true`, `hugmesh.net/extension-node=<name>`,
   `hugmesh.net/extension-admin=<the admin who started it>` and, when they apply,
   `hugmesh.net/edge-ai=true` and `hugmesh.net/gpu-share=<pct>`, and **tainted**
   `hugmesh.net/extension=true:NoSchedule`;
6. with edge AI on and a usable GPU, starts the MPS throttle (section 4) and writes the
   token's Ollama caps to `/run/hugmesh/ollama.env` for the pod that serves them.

## 3. Pools — what an admin adds a node to

A tainted extension node runs nothing until an admin or the devops stack adds it to a
**pool**:

| Pool | What joins it | Effect |
|---|---|---|
| `ai-task/<task>` | a joined desktop | the AI task's workloads (for example `edge-ai-analysis`) may schedule there |
| `agent-gpu` | an edge device with a GPU | its Ollama endpoint joins the agents' GPU pool |

Adding a node to a pool means a pool label plus, for the extension node, the matching
toleration in that pool's workloads. **Only admins** may do it: the
`hugmesh-extension-pools` ClusterRole, bound to the admin group, allows patching node
labels, and the admin console drives the same operation through admin-bff. Removing the
label drains the pool's pods from the node. The node itself can never put itself in a
pool. Its kubelet credentials cannot add labels outside the kubelet's own allowed set
(the NodeRestriction admission plugin), and `hugmesh.net/pool-*` is not in that set.

The edge-AI pod on an extension node is the `edge-ai-extension` DaemonSet. It runs only on
nodes labelled `hugmesh.net/pool-agent-gpu=true` or `hugmesh.net/pool-ai-task=<task>`, and
`hugmesh.net/edge-ai=true`. It is an MPS client, reads the node's Ollama caps, and is
reached over the pod network the mesh ACL already allows, behind mTLS.

## 4. The GPU throttle

A container gets whole GPUs. NVIDIA MPS makes a share enforceable. The node starts the
MPS control daemon, sets the default active-thread percentage (the token's share) and
the per-GPU pinned-memory budget, and **reads both back**. A daemon that does not start,
or does not apply either value, means the GPU is not used, and the node says why. On a
GPU MPS cannot throttle (AMD, Intel), a share below 100% is declined.

There is **one path to the GPU**: the edge-AI pod, through MPS. The NVIDIA device plugin
is not installed on extension nodes, so no other pod can claim `nvidia.com/gpu` there.

## 5. What only a real run can confirm

The suites below are offline. They use real cryptography, real tokens and stateful stubs
for gocryptfs, MPS, tailscale and kubeadm. A person still has to check, on a real mesh
and a desktop with an NVIDIA GPU:
- the image's kubelet joining over the tailnet;
- gocryptfs on the Docker volume;
- MPS actually holding Ollama to the share (`nvidia-smi` under load);
- the admin console's pool screen.

Tests: `tests/scripts/test-mesh-extension-{keys-bundle,state-volume,role-gate,options,gpu-throttle,node}.sh`.
