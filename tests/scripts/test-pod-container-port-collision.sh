#!/usr/bin/env bash
# No two containers of ONE pod may declare the same containerPort: a pod is one network
# namespace, so the second process to start dies "address already in use" and the pod
# CrashLoops (owncast and tube each had a BFF and a UI both on :8080). Scans every Deployment,
# StatefulSet, DaemonSet and Job under specs/cluster/manifests.
set -euo pipefail
cd "$(dirname "$0")/../.."
python3 - <<'PY'
import glob, sys, yaml
bad = []
for f in sorted(glob.glob("specs/cluster/manifests/**/*.yaml", recursive=True)):
    try:
        docs = list(yaml.safe_load_all(open(f)))
    except Exception:
        continue  # templated/non-YAML files are other suites' business
    for d in docs:
        if not isinstance(d, dict) or d.get("kind") not in ("Deployment", "StatefulSet", "DaemonSet", "Job"):
            continue
        spec = ((d.get("spec") or {}).get("template") or {}).get("spec") or {}
        if spec.get("hostNetwork"):
            pass  # still one namespace: same rule
        seen = {}
        for c in (spec.get("containers") or []):
            for p in (c.get("ports") or []):
                key = (p.get("containerPort"), p.get("protocol", "TCP"))
                if key in seen and seen[key] != c["name"]:
                    bad.append(f"{f}: {d['metadata']['name']}: {seen[key]} and {c['name']} both declare {key[1]} {key[0]}")
                seen.setdefault(key, c["name"])
for b in bad:
    print("FAIL", b)
print(f"== pod container-port collision: {'FAIL' if bad else 'PASS'} ==")
sys.exit(1 if bad else 0)
PY
