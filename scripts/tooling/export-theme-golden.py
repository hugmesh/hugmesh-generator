#!/usr/bin/env python3
"""Export the theme derivation's inputs and golden outputs for the web clients' TypeScript port.

A member's chosen theme is derived in the browser (hugmesh-generator#1583), so the maths now has a
second implementation. This file is how it is kept honest: it carries everything the port needs as
DATA (each preset's colours and stripes, the ramps) plus the Studio's exact output to test against.

    python3 scripts/tooling/export-theme-golden.py data   > ../hugmesh-host-shell/src/app/background/theme-data.json
    python3 scripts/tooling/export-theme-golden.py golden > ../hugmesh-host-shell/src/app/background/theme-golden.json

`data` ships to browsers (modes, ramps, presets); `golden` is for tests only (digests, full). With no
argument the output is both, which is what the generator's own test reads.

Output:
  presets  every preset: id, label, primary, secondary, stripes, effect, font
  ramps    theme_presets.RAMPS (the neutral overrides per time-of-day)
  digests  first 20 hex of the sha256 of the canonical token map for EVERY preset x ramp (a parity spec checks them all)
  full     the complete token maps for a small sample, so a mismatch can be diagnosed token by token
"""
import hashlib
import json
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "studio"))
from hugmesh_studio.core import theme_presets as tp  # noqa: E402

SAMPLE = ("dark", "light", "pride-flag", "trans", "nonbinary", "high-contrast")


def canonical(tokens: dict) -> str:
    return json.dumps(tokens, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


presets = [{"id": p.preset_id, "label": p.label, "primary": p.primary, "secondary": p.secondary,
            "stripes": list(p.stripes), "effect": p.effect or "gradient", "font": p.font}
           for p in tp.PRESETS]
part = sys.argv[1] if len(sys.argv) > 1 else "all"
if part not in ("all", "data", "golden"):
    sys.exit("usage: export-theme-golden.py [all|data|golden]")
digests, full = {}, {}
if part in ("all", "golden"):  # deriving every preset x ramp takes most of a minute; `data` needs none of it
    for p in tp.PRESETS:
        for mode in tp.MODES:
            tokens = tp.compose_tokens(p.preset_id, mode)
            digests[f"{p.preset_id}/{mode}"] = hashlib.sha256(canonical(tokens).encode()).hexdigest()[:20]
            if p.preset_id in SAMPLE:
                full[f"{p.preset_id}/{mode}"] = tokens
out = {}
if part in ("all", "data"):
    out.update({"modes": list(tp.MODES), "ramps": tp.RAMPS, "presets": presets})
if part in ("all", "golden"):
    out.update({"digests": digests, "full": full})
json.dump(out, sys.stdout, sort_keys=True, ensure_ascii=False, indent=None, separators=(",", ":"))
sys.stdout.write("\n")
