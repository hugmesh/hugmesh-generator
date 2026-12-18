# Volcano: sharing CPU, GPU and AI work across the mesh

State: 🔭 decided, not built. The operator accepted all five decisions in section 7 on
2026-12-03. Nothing here is built yet; phase 1 is the next step.

This document proposes [Volcano](https://volcano.sh), a CNCF batch scheduler for Kubernetes,
to share the mesh's CPU, GPU and AI capacity fairly between domains and workloads. It says:
- what the mesh does today;
- what Volcano would add;
- where Volcano would not help;
- how it fits with the mesh-extension pools and their GPU throttle (docs/MESH-EXTENSION.md,
  hugmesh-generator#1238);
- how a mesh **opts in**: Volcano is off unless an operator turns it on, in the Studio when
  building or in the web console on a running mesh (section 4.5).

## 1. What the mesh does today

| Concern | Today |
|---|---|
| Scheduler | the stock kube-scheduler; no manifest sets `schedulerName` |
| Fairness between domains | none: there are no ResourceQuotas, LimitRanges or PriorityClasses anywhere in `specs/cluster` |
| GPUs | the NVIDIA device plugin (`apps/01d`) advertises `nvidia.com/gpu`; each pod gets a **whole** GPU; no time-slicing or MPS sharing is set up |
| GPU users | one: the `edge-ai` Ollama Deployment (`nvidia.com/gpu: "1"`); `edge-ai-analysis` and `edge-ai-tts` call it over HTTP |
| Batch work | 27 Job/CronJob manifests (app-image builds with Kaniko, image generation, test runs, maintenance). All are scheduled pod by pod, first come first served |
| Desktops and edge devices | **#1238:** extension nodes join tainted; admins pool them by node label; each node's GPU is held to its token's share by NVIDIA MPS on that node |

Day to day this works, because the mesh runs mostly long-lived services and little contended
batch work. It stops working in three cases:

1. **A domain floods the cluster.** One tenant's image builds or AI jobs can take every free
   CPU and GPU. Nothing gives the other domains their share, or takes it back for them.
2. **A multi-pod job starts half.** Distributed fine-tuning or a sharded embedding run is
   useful only when all its pods run at once. The stock scheduler starts what fits, and the
   started pods hold resources while they wait for the rest, which can deadlock two jobs.
3. **A GPU is all or nothing.** A small model or a short transcode takes a whole card, and
   the rest of that card idles.

## 2. What Volcano adds

| Feature | Volcano mechanism | What it would solve here |
|---|---|---|
| Queues with fair share | `Queue` (weight, `capability` upper bound, `guarantee` floor); the `proportion` or `capacity` plugin; hierarchical queues | a queue per domain (or per brand under a superbrand): each gets its guaranteed share, can borrow idle capacity, and gives it back when reclaimed |
| Gang scheduling | `PodGroup` with `minMember`; the `gang` plugin | a multi-pod AI job starts only when all of it fits, so no half-started jobs and no deadlock |
| Batch jobs | `batch.volcano.sh/v1alpha1` `Job` (vcjob): tasks, retry and lifecycle policies | fine-tuning, batch embeddings, transcoding fan-out, and the image builds as one unit each |
| Priority and preemption | `PriorityClass`, the `priority`, `preempt` and `reclaim` actions | interactive AI (the agents) goes first, and batch work yields |
| Dominant-resource fairness | the `drf` plugin | fair splits when jobs need different mixes of CPU, memory and GPU |
| Packing | the `binpack` plugin | GPU jobs packed tight, so whole cards stay free for jobs that need them |
| GPU sharing | the `deviceshare` plugin with Volcano's vGPU device plugin (`volcano.sh/vgpu-number`, `vgpu-memory`, `vgpu-cores`; enforced in the container by HAMi-core) | fractional GPUs on the cluster's own GPU nodes: a share of memory and compute per pod |
| Many clusters | Volcano Global (on Karmada) | only if HugMesh ever runs more than one cluster (section 6) |

## 3. Where Volcano does not help

- **Long-running services.** These are the gateways, BFFs, Ollama and databases. Volcano can
  schedule Deployments, but the gain is queues and gangs, and services need neither. Mixing
  two schedulers on the same nodes risks both placing pods on one free slot. See section 4.
- **Desktops and edge devices from #1238.** Their GPU is used by the node's own Ollama, an MPS
  client, outside Kubernetes. No pod can claim that GPU, by design, so Volcano has nothing to
  schedule there. The agents reach those GPUs through the `hugmesh-agent-gpu-pool` Service.
  The two models complement each other:
  - **Volcano** shares the cluster's own GPU nodes between jobs;
  - **the pools** lend desktops' throttled GPUs to the agents.
- **Throttling a GPU outside Kubernetes.** MPS on the extension node is still the mechanism
  for that. Volcano's vGPU enforcement (HAMi-core) applies only to pods that it schedules.

## 4. Proposed shape

### 4.1 Scope: batch and AI jobs, on the GPU and batch nodes

Volcano schedules **jobs**, and the kube-scheduler keeps the **services**. To avoid two
schedulers competing for one node:

- **GPU and batch nodes:** label `hugmesh.net/volcano=true` and taint
  `hugmesh.net/volcano=true:NoSchedule`. Only pods with `schedulerName: volcano` (which
  tolerate the taint) land there.
- **The `edge-ai` Ollama Deployment:** either moves to Volcano too (it is the one service on
  GPU nodes), or keeps one GPU node outside Volcano's pool. That is decision D3.
- **Mesh-extension nodes:** stay out of Volcano. They keep their own taint and pools.

### 4.2 Queues

```yaml
apiVersion: scheduling.volcano.sh/v1beta1
kind: Queue
metadata: { name: domain-<slug> }          # one per domain, written by admin-bff from the domain registry
spec:
  weight: 1
  reclaimable: true
  guarantee: { resource: { cpu: "2", memory: 4Gi } }
  capability: { cpu: "16", memory: 64Gi, "nvidia.com/gpu": "1" }
---
kind: Queue
metadata: { name: platform }               # the mesh's own jobs: builds, maintenance, e2e
spec: { weight: 2, reclaimable: false }
```

- **Who sets them:** the superadmin, per domain, in the admin console (admin-bff writes the
  Queue CRs, the same pattern as the extension pools).
- **Defaults:** a domain without settings gets the default weight and no GPU.
- **Enforcement:** jobs choose a queue by annotation (`scheduling.volcano.sh/queue-name`).
  A Kyverno policy (the cluster already runs Kyverno, `apps/15-kyverno.yaml`) rejects a job that names
  another domain's queue.

### 4.3 Jobs

| Workload | Today | Under Volcano |
|---|---|---|
| App-image builds (Kaniko) | Job per build | vcjob in `platform`, low priority |
| Image generation | Job per request | vcjob in the requesting domain's queue |
| AI fine-tune, batch embeddings (new) | — | vcjob with `minAvailable` = all workers (gang), in the domain's queue |
| e2e test runs | Job | vcjob in `platform`, preemptible |
| Agents' interactive inference | Ollama Deployment plus the GPU pool | unchanged; it has the highest PriorityClass, so batch jobs yield to it |

### 4.4 GPU sharing on cluster GPU nodes

There are two ways to share a GPU node between jobs. They must not run on the same node,
because each needs its own device plugin.

| | **NVIDIA device plugin with MPS** (`sharing.mps`) | **Volcano vGPU** (`deviceshare` plus the Volcano vGPU device plugin) |
|---|---|---|
| Unit | N equal replicas per GPU | per-pod memory (MiB) and compute (%) |
| Enforcement | MPS (NVIDIA-supported) | HAMi-core, which intercepts the CUDA API in the container |
| Fits with #1238 | the same mechanism as the extension nodes | a second mechanism to run |
| Scheduler awareness | the replica count only | Volcano places pods by free memory and compute |

The recommendation: start with whole GPUs plus queues (phase 1). Add **MPS sharing through
the NVIDIA device plugin** in phase 2, so the cluster and the extension nodes use one
throttle mechanism. Consider Volcano vGPU only if per-pod memory sizing turns out to matter
(decision D4).

### 4.5 Opt-in: the Studio and the web console

Volcano is **off by default**, and a mesh without it behaves exactly as today. It becomes the
`volcano` slug in `specs/cluster/optional-services.yaml` (infra, default off, no `dependsOn`).
That is the same model as every other optional service (docs/OPTIONAL-SERVICES.md), so it
gets both switches without a new mechanism.

**Turning it on when building (Studio, CLI, build menu).** All three front-ends get the same
knobs, as edge AI's do:

| Front-end | Switch |
|---|---|
| CLI | `--with-volcano` / `--no-volcano`, or `volcano` in `OPTIONAL_SERVICES` |
| `scripts/build-menu.sh` | Options → Optional services → Volcano (batch and GPU scheduling) |
| Studio wizard | the services table, in the AI & Inference group next to edge AI; `ImageConfig.volcano_service` → `to_cli_args()` |

- **Off:** the build prunes `apps/5x-volcano.yaml` and renders `volcano: "false"` into the
  `installed-services` ConfigMap and the `13a` ApplicationSet element. Nothing Volcano-related
  ships.
- **On:** the Studio shows its notes in the services table:
  - Volcano schedules jobs only, never the services;
  - the GPU and batch nodes it takes over are the ones labelled `hugmesh.net/volcano=true`;
  - turning it on adds no quotas until a superadmin sets them.

**Turning it on, or off, on a running mesh (web console).** The superadmin uses the existing
optional-services console in hugmesh-admin-ui:
- the toggle flips the `OptionalService` CR for `volcano`;
- admin-bff's reconciler adds or prunes the slug through the `13a` ApplicationSet.

Two things are specific to Volcano:
- **Switching it on** applies Volcano and the `platform` queue. **Phase 2:** the domain-queue
  editor appears in the console only while the slug is installed. Volcano being off is a
  state the console reports, not an error.
- **Switching it off** is refused while any vcjob is running or pending. The console names
  them. Otherwise the reconciler prunes Volcano, its CRDs and queues, and the node-pool taint
  is removed, so those nodes take services again.

This runtime flip rides on the optional-services live flip, which today **ships dark**
(`app.optional-services.reconcile.enabled=false`), with the ApplicationSet cut-over still
pending (docs/OPTIONAL-SERVICES.md §10). Until that lands, the console shows the `volcano`
toggle read-only, with the same reason the other slugs show, and the build-time switch is
the way in.

**Nothing may depend on Volcano being there.** Every job that can use Volcano gets its
`schedulerName` and queue from one place, which checks whether `volcano` is installed:
- admin-bff for the image builds and image generation;
- the e2e runner for test jobs.

When it is not installed, the job is the plain `Job` it is today, on the default scheduler.
Gang-only work (distributed fine-tuning) is refused with a reason, not left pending forever.

A guard test pins both halves:
- with the slug off, no rendered manifest names `schedulerName: volcano` or a Volcano CRD;
- with it on, every job that should use it does.

## 5. Phases

| Phase | Delivers | Proof before merge |
|---|---|---|
| 0 | This design, the operator's decisions in section 7 (done 2026-12-03) | — |
| 1 | Volcano as the default-off `volcano` optional service (`apps/5x-volcano.yaml`, pinned chart and image digests, MCS categories, NetworkPolicies, guards); the build-time switch in the CLI, build menu and Studio services table; `platform` queue; GPU and batch node pool taint | kind lane: a two-pod gang job waits until both fit; an over-capability job stays pending; services unaffected. Off: a build without the slug ships nothing of Volcano (render guard). Studio: the services-table row renders and reaches `to_cli_args()` (with a rendered screenshot) |
| 2 | The web console: the `volcano` toggle in the optional-services console (read-only until the optional-services live flip is enabled), off refused while vcjobs run; domain queues written by admin-bff from the domain registry (dark by default, like the extension pools), shown only while the slug is installed; queue admission policy | admin-bff tests against a CRUD mock server; admin-ui specs for the toggle, the refusal and the queue editor; kind: domain A's flood is reclaimed for domain B |
| 3 | Builds, image generation and e2e use Volcano **when the slug is installed**, plain Jobs otherwise; PriorityClasses | each moved Job's suite green both ways (slug on and off); preemption order test |
| 4 | GPU sharing on cluster GPU nodes: MPS through the NVIDIA device plugin (D4) | a GPU node test plan for a person: two jobs on one card, each held to its share |
| 5 | Optional: fine-tune and batch-embedding job templates for the agents | operator-run |

## 6. "Over the cloud"

HugMesh runs **one** Kubernetes cluster spanning the tailnet. Cloud workers, home servers and
#1238's desktops all join that one cluster. Volcano inside that cluster already shares
compute across all of them: a cloud GPU worker is just a node in the GPU pool. Volcano Global
(multi-cluster, on Karmada) is only needed if a domain or brand ever runs its **own** cluster.
That isn't planned, so it stays out of scope.

Bursting to a cloud provider (adding GPU workers on demand when queues back up) would be a
cluster autoscaler concern, not a Volcano feature. Volcano's queue backlog is a good trigger
for it, but it is a separate design.

## 7. Decisions (accepted by the operator, 2026-12-03)

| # | Question | Decision |
|---|---|---|
| D1 | Volcano, or Kueue (the Kubernetes SIG job queue, which keeps the stock scheduler)? | **Volcano**, for mature gang scheduling and GPU sharing in one component |
| D2 | A queue per domain, or per superbrand with child queues per brand? | **A queue per domain**, grouped hierarchically under the superbrand when #654 lands |
| D3 | The `edge-ai` Ollama: on Volcano, or one GPU node kept outside it? | **On Volcano**, with the top PriorityClass, so every cluster GPU is in one pool |
| D4 | GPU sharing: MPS through the NVIDIA device plugin, or Volcano vGPU (HAMi-core)? | **MPS**, the same mechanism as the mesh-extension nodes |
| D5 | Who edits queues? | **Superadmins only**, in the admin console. Domain admins can read their own queue's usage |

What follows from them:
- **D3** puts `edge-ai` on the Volcano node pool, so a mesh with Volcano on schedules every
  cluster GPU through it. A mesh with Volcano off keeps `edge-ai` on the default scheduler,
  as today (section 4.5).
- **D4** settles phase 4: the NVIDIA device plugin's `sharing.mps` on cluster GPU nodes, with
  no second GPU device plugin.

## 8. Risks

- **Two schedulers.** A misconfigured pod (Volcano-only node, default scheduler) stays
  pending; one without the taint lands where it should not. The node-pool taint plus a guard
  test (every pod on a `volcano=true` node names `schedulerName: volcano`) closes this.
- **The webhook is critical.** Volcano's admission webhook sits in the pod-creation path for
  its jobs. A down webhook stops new vcjobs (fail closed), but not services.
- **Version skew.** Volcano supports a window of Kubernetes versions. The mesh's version
  follows Gentoo stable, so the chart pin moves with it (a guard like the Ollama pin's).
- **MPS limits (D4).** MPS clients on one GPU share a fault domain: a crash in one client can
  affect the others on that card. Keep latency-critical serving (`edge-ai`) on its own MPS
  replica count, and test a client crash in the phase 4 test plan.
