#!/usr/bin/env python3
"""Render every baked Application the way ArgoCD does and list floating first-party images.

ArgoCD reads only the baked apps/*.yaml; each manifests/** directory and charts/**
chart comes from git. For a kustomize source it runs `kustomize edit set image` with
spec.source.kustomize.images (an existing entry keeps its newName and takes the new
tag; a new name is appended), adds spec.source.kustomize.patches, and builds. For a
helm source it renders the chart with spec.source.helm.values and .parameters.

    served_image_pins.py check <baked-cluster-tree> <git-cluster-tree>

prints one line per rendered first-party container image ("hugmesh" in its name) as
    PINNED <app> <image>   or   FLOATING <app> <image>
and a summary line, and exits 0 when none floats, 1 when one does, 2 when it cannot
render (no kubectl/kustomize/helm, or a render error: never a pass).
Floating means no digest and a tag that is empty, dev, main, latest or beta.
"""
import os
import re
import shutil
import subprocess
import sys
import tempfile

import yaml

FLOATING = {"", "dev", "main", "latest", "beta"}


def kustomize_cmd():
    if shutil.which("kustomize"):
        return ["kustomize", "build"]
    if shutil.which("kubectl"):
        return ["kubectl", "kustomize"]
    print("FATAL: neither kustomize nor kubectl is on PATH; cannot render what ArgoCD "
          "renders, so this must NOT report a pass", file=sys.stderr)
    sys.exit(2)


def set_images(kust, pins):
    """`kustomize edit set image NAME:TAG` for each pin, as ArgoCD runs it."""
    images = kust.setdefault("images", [])
    for pin in pins:
        name, _, tag = pin.rpartition(":")
        if not name or "/" in tag:
            raise ValueError("pin %r is not NAME:TAG" % pin)
        for entry in images:
            if entry.get("name") == name:
                entry["newTag"] = tag
                entry.pop("digest", None)
                break
        else:
            images.append({"name": name, "newTag": tag})


def render_kustomize(dir_path, pins, patches):
    tmp = tempfile.mkdtemp(prefix="served-image-pins.")
    try:
        dir_path = os.path.abspath(dir_path)
        parent, base = os.path.dirname(dir_path), os.path.basename(dir_path)
        for sib in os.listdir(parent):
            if sib != base:
                os.symlink(os.path.join(parent, sib), os.path.join(tmp, sib))
        work = os.path.join(tmp, base)
        shutil.copytree(dir_path, work)
        kpath = os.path.join(work, "kustomization.yaml")
        if pins or patches:
            kust = yaml.safe_load(open(kpath))
            if pins:
                set_images(kust, pins)
            if patches:
                kust.setdefault("patches", []).extend(patches)
            yaml.safe_dump(kust, open(kpath, "w"), sort_keys=False)
        proc = subprocess.run(kustomize_cmd() + [work], capture_output=True, text=True)
        if proc.returncode != 0:
            return None, proc.stderr.strip()[:1500]
        return proc.stdout, None
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def render_helm(chart, helm):
    if not shutil.which("helm"):
        print("FATAL: helm is not on PATH; the in-repo charts cannot be rendered, so "
              "this must NOT report a pass", file=sys.stderr)
        sys.exit(2)
    tmp = tempfile.mkdtemp(prefix="served-image-pins-helm.")
    try:
        cmd = ["helm", "template", helm.get("releaseName") or "release", chart]
        if helm.get("values"):
            vals = os.path.join(tmp, "values.yaml")
            open(vals, "w").write(helm["values"])
            cmd += ["-f", vals]
        for p in helm.get("parameters") or []:
            cmd += ["--set-string" if p.get("forceString") else "--set",
                    "%s=%s" % (p["name"], p["value"])]
        proc = subprocess.run(cmd, capture_output=True, text=True)
        if proc.returncode != 0:
            return None, proc.stderr.strip()[:1500]
        return proc.stdout, None
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def pod_images(text):
    for doc in yaml.safe_load_all(text):
        if not isinstance(doc, dict):
            continue
        yield from _walk(doc)


def _walk(node):
    if isinstance(node, dict):
        for key in ("containers", "initContainers", "ephemeralContainers"):
            for c in node.get(key) or []:
                if isinstance(c, dict) and isinstance(c.get("image"), str):
                    yield c["image"]
        for v in node.values():
            yield from _walk(v)
    elif isinstance(node, list):
        for v in node:
            yield from _walk(v)


def floating(image):
    if "@" in image:
        return False
    last = image.rsplit("/", 1)[-1]
    tag = last.split(":", 1)[1] if ":" in last else ""
    return tag in FLOATING


def main():
    if len(sys.argv) != 4 or sys.argv[1] != "check":
        print(__doc__, file=sys.stderr)
        sys.exit(2)
    baked, git = sys.argv[2], sys.argv[3]
    apps_dir = os.path.join(baked, "apps")
    path_re = re.compile(r"^specs/cluster/((?:manifests|charts)/.+?)/?$")
    n_img = n_float = 0
    errors = []
    for fn in sorted(os.listdir(apps_dir)):
        if not fn.endswith(".yaml"):
            continue
        for app in yaml.safe_load_all(open(os.path.join(apps_dir, fn))):
            if not isinstance(app, dict) or app.get("kind") != "Application":
                continue
            src = (app.get("spec") or {}).get("source") or {}
            m = path_re.match(src.get("path") or "")
            if not m:
                continue
            d = os.path.join(git, m.group(1))
            if not os.path.isdir(d):
                continue
            if m.group(1).startswith("charts/") or "helm" in src:
                out, err = render_helm(d, src.get("helm") or {})
            elif os.path.exists(os.path.join(d, "kustomization.yaml")):
                kz = src.get("kustomize") or {}
                out, err = render_kustomize(d, kz.get("images") or [], kz.get("patches") or [])
            else:
                # a plain directory source: ArgoCD applies the files as they are
                out, err = "\n---\n".join(
                    open(os.path.join(d, f)).read() for f in sorted(os.listdir(d))
                    if f.endswith((".yaml", ".yml", ".json"))), None
            if err:
                errors.append("%s (%s): %s" % (fn, m.group(1), err))
                continue
            for img in sorted(set(pod_images(out))):
                if "hugmesh" not in img:
                    continue
                n_img += 1
                if floating(img):
                    n_float += 1
                    print("FLOATING %s %s" % (fn, img))
                else:
                    print("PINNED %s %s" % (fn, img))
    for e in errors:
        print("RENDER-ERROR %s" % e)
    print("SUMMARY images=%d floating=%d render_errors=%d" % (n_img, n_float, len(errors)))
    if errors:
        sys.exit(2)
    sys.exit(1 if n_float else 0)


if __name__ == "__main__":
    main()
