#!/usr/bin/env python3
"""extension_options.py — what a mesh-extension token lets the desktop node do.

The options are chosen when the token (the sealed KEYS bundle) is minted and travel
inside it as extension.json, so they are encrypted and tamper-evident with the rest.
The same module validates them at seal time (scripts/seal-mesh-extension-keys.sh) and
again in the container, and turns them into what each layer needs:

  labels / taints   the node's Kubernetes labels and its NoSchedule taint. Every
                    extension node joins TAINTED: no workload lands on someone's desktop
                    until an admin adds it to an AI task or the agents' GPU pool, which is
                    a toleration plus a pool label (see docs/MESH-EXTENSION.md).
  docker            the `docker run` limits: --cpus, --memory (swap pinned to it, as for
                    every HugMesh lane), and --gpus.
  gpu env           the NVIDIA MPS throttle: CUDA_MPS_ACTIVE_THREAD_PERCENTAGE (the share
                    of the GPU's compute HugMesh may use) and
                    CUDA_MPS_PINNED_DEVICE_MEM_LIMIT (its memory budget). docs/
                    RESOURCE-LIMITS.md: a container gets whole GPUs; MPS is what makes a
                    share of one enforceable. NVIDIA only; any other GPU is on or off.
  ollama env        Ollama's own caps: parallel requests, loaded models, keep-alive.

THE DESKTOP OWNER WINS DOWNWARD. The local limits (HUGMESH_CPUS, HUGMESH_BUILD_MEMORY,
HUGMESH_GPUS, the same knobs as docs/RESOURCE-LIMITS.md) can only LOWER what the token
allows, never raise it. HUGMESH_GPUS=off on the desktop removes the GPU, and with it
the edge-AI capability, whatever the token says.

    extension_options.py build  [--edge-ai] [--edge-ai-models a,b] [--edge-ai-model-default m]
                                [--gpu none|all|0,1] [--gpu-share PCT] [--gpu-vram MIB]
                                [--cpus N] [--memory SIZE] [--ollama-parallel N]
                                [--ollama-max-models N] --node NAME          -> JSON
    extension_options.py check  FILE                                         -> exit 0/3
    extension_options.py render FILE {labels|taints|docker|gpu-env|ollama-env}
"""
import argparse
import json
import os
import re
import sys

VERSION = 1
MODEL_RE = re.compile(r"^[a-z0-9][a-z0-9._-]{0,63}(:[a-z0-9][a-z0-9._-]{0,63})?$")
NODE_RE = re.compile(r"^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$")
CPUS_RE = re.compile(r"^([0-9]+(\.[0-9]+)?)$")
MEM_RE = re.compile(r"^([0-9]+)([kmg])$")
GPU_LIST_RE = re.compile(r"^[0-9]+(,[0-9]+)*$")
OFF = ("0", "off", "none", "")
TAINT = "hugmesh.net/extension=true:NoSchedule"
DEFAULT_SHARE = 50          # percent of the GPU's compute when a GPU is given and no share is named
MIN_AI_MEMORY_MIB = 4096    # a model server below this cannot hold even a 3B model


class OptionError(ValueError):
    pass


def mem_mib(s):
    m = MEM_RE.match(s)
    if not m:
        raise OptionError("memory %r is not a size like 8g or 512m" % s)
    n, u = int(m.group(1)), m.group(2)
    return n // 1024 if u == "k" else n if u == "m" else n * 1024


def validate(o):
    """Raise OptionError on anything a node must not start with; return o."""
    if not isinstance(o, dict) or o.get("version") != VERSION:
        raise OptionError("extension.json is not version %d" % VERSION)
    if not isinstance(o.get("node"), str) or not NODE_RE.match(o["node"]):
        raise OptionError("node %r is not a DNS label" % o.get("node"))
    gpu = o.get("gpu") or {}
    dev = gpu.get("devices", "none")
    if dev not in ("none", "all") and not (isinstance(dev, str) and GPU_LIST_RE.match(dev)):
        raise OptionError("gpu devices %r must be none, all, or a list like 0,1" % dev)
    share = gpu.get("share_percent")
    if dev == "none":
        if share is not None or gpu.get("vram_mib") is not None:
            raise OptionError("a GPU share or memory budget was given but no GPU")
    else:
        if not isinstance(share, int) or not 1 <= share <= 100:
            raise OptionError("gpu share %r must be a whole percent from 1 to 100" % share)
        vram = gpu.get("vram_mib")
        if vram is not None and (not isinstance(vram, int) or vram < 512):
            raise OptionError("gpu memory budget %r must be at least 512 MiB" % vram)
    lim = o.get("limits") or {}
    if lim.get("cpus") is not None:
        if not CPUS_RE.match(str(lim["cpus"])) or not 0 < float(lim["cpus"]) <= 512:
            raise OptionError("cpus %r must be a positive number" % lim["cpus"])
    if lim.get("memory") is not None:
        mem_mib(str(lim["memory"]))
    ai = o.get("edge_ai") or {}
    if ai.get("enabled"):
        if dev == "none":
            raise OptionError("edge AI needs a GPU (docs/EDGE-AI.md: GPU inference is CUDA only); give --gpu")
        if ai.get("runtime", "ollama") != "ollama":
            raise OptionError("edge AI runtime %r is not supported (ollama)" % ai.get("runtime"))
        models = ai.get("models") or []
        if not isinstance(models, list) or not models or not all(isinstance(m, str) and MODEL_RE.match(m) for m in models):
            raise OptionError("edge AI needs at least one model name like llama3.2:3b (got %r)" % models)
        if ai.get("default_model") not in models:
            raise OptionError("the default model %r is not in the model list" % ai.get("default_model"))
        if lim.get("memory") is not None and mem_mib(str(lim["memory"])) < MIN_AI_MEMORY_MIB:
            raise OptionError("edge AI needs at least 4g of memory (limit %s)" % lim["memory"])
        ol = o.get("ollama") or {}
        for k, lo, hi in (("num_parallel", 1, 16), ("max_loaded_models", 1, 8)):
            if not isinstance(ol.get(k), int) or not lo <= ol[k] <= hi:
                raise OptionError("ollama %s %r must be %d..%d" % (k, ol.get(k), lo, hi))
    elif o.get("ollama"):
        raise OptionError("ollama settings were given but edge AI is off")
    return o


def build(a):
    dev = (a.gpu or "none").strip()
    gpu = {"devices": dev}
    if dev != "none":
        gpu["share_percent"] = DEFAULT_SHARE if a.gpu_share is None else a.gpu_share
        if a.gpu_vram is not None:
            gpu["vram_mib"] = a.gpu_vram
    elif a.gpu_share is not None or a.gpu_vram is not None:
        gpu["share_percent"] = a.gpu_share
        gpu["vram_mib"] = a.gpu_vram
    o = {"version": VERSION, "node": a.node, "gpu": gpu,
         "limits": {"cpus": a.cpus, "memory": a.memory},
         "edge_ai": {"enabled": bool(a.edge_ai)}}
    if a.edge_ai:
        models = [m.strip() for m in (a.edge_ai_models or "llama3.2:3b").split(",") if m.strip()]
        o["edge_ai"].update({"runtime": "ollama", "models": models,
                             "default_model": a.edge_ai_model_default or (models[0] if models else None)})
        o["ollama"] = {"num_parallel": a.ollama_parallel, "max_loaded_models": a.ollama_max_models,
                       "keep_alive": "5m"}
    return validate(o)


# ── the desktop owner's limits (docs/RESOURCE-LIMITS.md knobs) ──────────────────────
def local_caps(env):
    def knob(name):
        v = env.get(name)
        return None if v is None else v.strip().lower()
    return {"cpus": knob("HUGMESH_CPUS"), "memory": knob("HUGMESH_BUILD_MEMORY"), "gpus": knob("HUGMESH_GPUS")}


def effective(o, env):
    """The token's options lowered by the desktop's own limits. Never raised."""
    o = json.loads(json.dumps(o))
    caps = local_caps(env)
    lim = o.setdefault("limits", {})
    c = caps["cpus"]
    if c not in (None,) + OFF and CPUS_RE.match(c):
        lim["cpus"] = c if lim.get("cpus") is None else str(min(float(lim["cpus"]), float(c)))
    m = caps["memory"]
    if m not in (None,) + OFF and MEM_RE.match(m):
        lim["memory"] = m if lim.get("memory") is None else (m if mem_mib(m) < mem_mib(str(lim["memory"])) else lim["memory"])
    g = caps["gpus"]
    if g is not None and g in OFF:
        o["gpu"] = {"devices": "none"}
        if (o.get("edge_ai") or {}).get("enabled"):
            o["edge_ai"] = {"enabled": False, "disabled_by": "HUGMESH_GPUS=off on this desktop"}
            o.pop("ollama", None)
    elif g is not None and g.startswith("device=") and o["gpu"].get("devices") not in (None, "none"):
        mine = set(g[len("device="):].split(","))
        want = set(range_of(o["gpu"]["devices"], mine))
        kept = sorted(want & mine, key=int)
        if kept:
            o["gpu"]["devices"] = ",".join(kept)
        else:
            o["gpu"] = {"devices": "none"}
            if (o.get("edge_ai") or {}).get("enabled"):
                o["edge_ai"] = {"enabled": False, "disabled_by": "HUGMESH_GPUS on this desktop shares none of the token's GPUs"}
                o.pop("ollama", None)
    return o


def range_of(devices, mine):
    return list(mine) if devices == "all" else devices.split(",")


# ── renderers ───────────────────────────────────────────────────────────────────
def labels(o):
    out = {"hugmesh.net/extension": "true", "hugmesh.net/extension-node": o["node"]}
    if o["gpu"].get("devices", "none") != "none":
        out["hugmesh.net/gpu-share"] = str(o["gpu"]["share_percent"])
    if (o.get("edge_ai") or {}).get("enabled"):
        out["hugmesh.net/edge-ai"] = "true"
    return out


def docker_args(o):
    args, lim = [], o.get("limits") or {}
    if lim.get("cpus") is not None:
        args += ["--cpus", str(lim["cpus"])]
    if lim.get("memory") is not None:
        args += ["--memory", str(lim["memory"]), "--memory-swap", str(lim["memory"])]
    dev = o["gpu"].get("devices", "none")
    if dev == "all":
        args += ["--gpus", "all"]
    elif dev != "none":
        args += ["--gpus", '"device=%s"' % dev]
    return args


def gpu_env(o):
    g = o["gpu"]
    if g.get("devices", "none") == "none":
        return {}
    env = {"CUDA_MPS_ACTIVE_THREAD_PERCENTAGE": str(g["share_percent"])}
    if g.get("vram_mib"):
        env["HUGMESH_GPU_VRAM_MIB"] = str(g["vram_mib"])   # the entrypoint writes CUDA_MPS_PINNED_DEVICE_MEM_LIMIT per visible device
    return env


def ollama_env(o):
    if not (o.get("edge_ai") or {}).get("enabled"):
        return {}
    ol, ai = o["ollama"], o["edge_ai"]
    return {"OLLAMA_NUM_PARALLEL": str(ol["num_parallel"]), "OLLAMA_MAX_LOADED_MODELS": str(ol["max_loaded_models"]),
            "OLLAMA_KEEP_ALIVE": ol.get("keep_alive", "5m"), "HUGMESH_EDGE_AI_MODELS": ",".join(ai["models"]),
            "HUGMESH_EDGE_AI_MODEL_DEFAULT": ai["default_model"]}


def main(argv):
    if not argv:
        print(__doc__.strip().split("\n\n")[-1]); return 2
    cmd = argv[0]
    try:
        if cmd == "build":
            ap = argparse.ArgumentParser(prog="extension_options.py build")
            ap.add_argument("--node", required=True)
            ap.add_argument("--edge-ai", action="store_true")
            ap.add_argument("--edge-ai-models")
            ap.add_argument("--edge-ai-model-default")
            ap.add_argument("--gpu")
            ap.add_argument("--gpu-share", type=int)
            ap.add_argument("--gpu-vram", type=int)
            ap.add_argument("--cpus")
            ap.add_argument("--memory")
            ap.add_argument("--ollama-parallel", type=int, default=1)
            ap.add_argument("--ollama-max-models", type=int, default=1)
            print(json.dumps(build(ap.parse_args(argv[1:])), indent=2, sort_keys=True))
            return 0
        o = validate(json.load(open(argv[1], encoding="utf-8")))
        if cmd == "check":
            return 0
        if cmd == "render":
            e = effective(o, os.environ)
            what = argv[2]
            if what == "labels":
                print(",".join("%s=%s" % kv for kv in sorted(labels(e).items())))
            elif what == "taints":
                print(TAINT)
            elif what == "docker":
                print(" ".join(docker_args(e)))
            elif what in ("gpu-env", "ollama-env"):
                for k, v in sorted((gpu_env(e) if what == "gpu-env" else ollama_env(e)).items()):
                    print("%s=%s" % (k, v))
            elif what == "effective":
                print(json.dumps(e, indent=2, sort_keys=True))
            else:
                print("unknown render target %r" % what, file=sys.stderr); return 2
            return 0
        print("unknown command %r" % cmd, file=sys.stderr)
        return 2
    except OptionError as exc:
        print("extension options: %s" % exc, file=sys.stderr)
        return 3
    except (OSError, ValueError, IndexError) as exc:
        print("extension options: %s" % exc, file=sys.stderr)
        return 3


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
