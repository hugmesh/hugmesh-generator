#!/usr/bin/env python3
"""Cases for clients/docker-mesh-extension/lib/extension_options.py (driven by
tests/scripts/test-mesh-extension-options.sh, also against mutated copies).

    mesh_extension_options_cases.py <extension_options.py> <workdir>
"""
import json
import os
import subprocess
import sys

MOD, WORK = sys.argv[1], sys.argv[2]
fails = 0
CLEAN_ENV = {k: v for k, v in os.environ.items() if not k.startswith("HUGMESH_")}


def opt(*args, env=None):
    e = dict(CLEAN_ENV)
    e.update(env or {})
    p = subprocess.run([sys.executable, MOD, *args], capture_output=True, text=True, env=e)
    return p.returncode, p.stdout.strip(), p.stderr.strip()


def built(*args):
    rc, out, err = opt("build", "--node", "desk-7", *args)
    if rc != 0:
        return None, err
    path = os.path.join(WORK, "ext-%d.json" % abs(hash(args)))
    open(path, "w").write(out)
    return path, out


def check(label, cond, detail=""):
    global fails
    print(("  PASS " if cond else "  FAIL ") + label + ("" if cond else "  -> " + str(detail)))
    if not cond:
        fails += 1


def render(path, what, env=None):
    return opt("render", path, what, env=env)


# a plain extension node: tainted, labelled, no GPU, no AI
p, _ = built()
check("a plain token builds", p is not None, _)
rc, lab, _e = render(p, "labels")
check("a plain node is labelled as an extension, with its name", lab == "hugmesh.net/extension=true,hugmesh.net/extension-node=desk-7", lab)
check("every extension node joins with a NoSchedule taint", render(p, "taints")[1] == "hugmesh.net/extension=true:NoSchedule")
check("a plain node gets no GPU", "--gpus" not in render(p, "docker")[1], render(p, "docker"))
check("a plain node gets no MPS or Ollama settings", render(p, "gpu-env")[1] == "" and render(p, "ollama-env")[1] == "")

# edge AI on a GPU
p, out = built("--edge-ai", "--gpu", "all", "--edge-ai-models", "llama3.2:3b,nomic-embed-text", "--cpus", "6", "--memory", "12g")
check("an edge-AI token with a GPU builds", p is not None, out)
lab = render(p, "labels")[1]
check("an edge-AI node is labelled edge-ai and carries its GPU share", "hugmesh.net/edge-ai=true" in lab and "hugmesh.net/gpu-share=50" in lab, lab)
check("the GPU share defaults to 50% when none is named", "CUDA_MPS_ACTIVE_THREAD_PERCENTAGE=50" in render(p, "gpu-env")[1], render(p, "gpu-env"))
oe = render(p, "ollama-env")[1]
check("Ollama is capped: one parallel request, one loaded model, a keep-alive",
      "OLLAMA_NUM_PARALLEL=1" in oe and "OLLAMA_MAX_LOADED_MODELS=1" in oe and "OLLAMA_KEEP_ALIVE=5m" in oe, oe)
check("the model list and default reach the node", "HUGMESH_EDGE_AI_MODELS=llama3.2:3b,nomic-embed-text" in oe and "HUGMESH_EDGE_AI_MODEL_DEFAULT=llama3.2:3b" in oe, oe)
check("docker gets the token's CPU, memory (swap pinned) and GPUs",
      render(p, "docker")[1] == "--cpus 6 --memory 12g --memory-swap 12g --gpus all", render(p, "docker"))

p2, out = built("--edge-ai", "--gpu", "0,1", "--gpu-share", "30", "--gpu-vram", "6144")
check("a GPU list is passed in docker's quoted form", '--gpus "device=0,1"' in render(p2, "docker")[1], render(p2, "docker"))
ge = render(p2, "gpu-env")[1]
check("a named share and memory budget reach the MPS settings", "CUDA_MPS_ACTIVE_THREAD_PERCENTAGE=30" in ge and "HUGMESH_GPU_VRAM_MIB=6144" in ge, ge)

# refusals at mint time
for label, args, want in (
    ("edge AI without a GPU", ("--edge-ai",), "needs a GPU"),
    ("a GPU share of 0%", ("--gpu", "all", "--gpu-share", "0"), "1 to 100"),
    ("a GPU share above 100%", ("--gpu", "all", "--gpu-share", "101"), "1 to 100"),
    ("a GPU memory budget under 512 MiB", ("--gpu", "all", "--gpu-vram", "256"), "512"),
    ("a share without a GPU", ("--gpu-share", "40"), "no GPU"),
    ("a model name with a shell character", ("--edge-ai", "--gpu", "all", "--edge-ai-models", "llama;rm"), "model name"),
    ("a default model outside the list", ("--edge-ai", "--gpu", "all", "--edge-ai-model-default", "mistral"), "not in the model list"),
    ("edge AI with under 4g of memory", ("--edge-ai", "--gpu", "all", "--memory", "2g"), "4g"),
    ("a GPU list that is not numbers", ("--gpu", "0;1"), "none, all, or a list"),
    ("Ollama parallelism above 16", ("--edge-ai", "--gpu", "all", "--ollama-parallel", "64"), "1..16"),
):
    rc, out, err = opt("build", "--node", "desk-7", *args)
    check("refused at mint: " + label, rc == 3 and want in err, (rc, err))

# the desktop owner wins downward, never upward
p, _ = built("--edge-ai", "--gpu", "0,1", "--cpus", "4", "--memory", "16g")
check("the desktop's lower CPU cap wins", "--cpus 2.0" in render(p, "docker", {"HUGMESH_CPUS": "2"})[1], render(p, "docker", {"HUGMESH_CPUS": "2"}))
check("the desktop cannot raise the token's CPU cap", "--cpus 4" in render(p, "docker", {"HUGMESH_CPUS": "12"})[1])
check("the desktop's lower memory cap wins", "--memory 8g" in render(p, "docker", {"HUGMESH_BUILD_MEMORY": "8g"})[1])
check("the desktop cannot raise the token's memory cap", "--memory 16g" in render(p, "docker", {"HUGMESH_BUILD_MEMORY": "64g"})[1])
d = render(p, "docker", {"HUGMESH_GPUS": "off"})[1]
eff = json.loads(render(p, "effective", {"HUGMESH_GPUS": "off"})[1])
check("HUGMESH_GPUS=off on the desktop removes the GPU and turns edge AI off, saying why",
      "--gpus" not in d and eff["edge_ai"]["enabled"] is False and "HUGMESH_GPUS=off" in eff["edge_ai"]["disabled_by"], (d, eff))
check("with the GPU removed, no Ollama or MPS settings are rendered",
      render(p, "ollama-env", {"HUGMESH_GPUS": "off"})[1] == "" and render(p, "gpu-env", {"HUGMESH_GPUS": "off"})[1] == "")
check("the desktop can narrow the token's GPUs to the ones it shares", '"device=1"' in render(p, "docker", {"HUGMESH_GPUS": "device=1"})[1])
eff = json.loads(render(p, "effective", {"HUGMESH_GPUS": "device=3"})[1])
check("a desktop GPU the token never named gives no GPU, and edge AI turns off", eff["gpu"]["devices"] == "none" and eff["edge_ai"]["enabled"] is False, eff)
check("a desktop with no caps leaves the token's limits as they are", "--cpus 4 --memory 16g" in render(p, "docker")[1])

# a hand-edited extension.json is refused in the container too
bad = json.loads(open(p).read())
for label, mut in (("a version the node does not know", lambda o: o.update(version=2)),
                   ("Ollama settings with edge AI off", lambda o: o["edge_ai"].update(enabled=False)),
                   ("a GPU share of 250%", lambda o: o["gpu"].update(share_percent=250)),
                   ("a node name with a slash", lambda o: o.update(node="desk/7"))):
    o = json.loads(json.dumps(bad)); mut(o)
    path = os.path.join(WORK, "edited.json"); open(path, "w").write(json.dumps(o))
    rc, _o, err = opt("check", path)
    check("refused in the container: " + label, rc == 3, (rc, err))
rc, _o, _e = opt("check", p)
check("an unedited token passes the container's check", rc == 0)
sys.exit(1 if fails else 0)
