#!/usr/bin/env python3
"""Say whether an installer's own --self-check proved it carries the generator tree.

    python3 studio/packaging/record_seed.py self-check.json hugmesh-studio-0.6.1-beta.1-x64.msi

Reads the JSON ``hugmesh-studio --self-check --json`` wrote INSIDE the built bundle and
appends ``generator_seed=<file name>`` to $GITHUB_OUTPUT, or ``generator_seed=`` and a
warning when anything is short of proof. The release notes and the site's Downloads page
tell a user there is nothing to clone ONLY for a file this names, so the fact has to come
from what the bundle did (found its seed, placed it without error, and resolved and
checked THAT placed copy), never from the kind of installer it is.

The Flatpak jobs carry the same logic inline; the MSI, tarball and .dmg jobs share this
one so it can be tested without a runner (tests/test_record_seed.py).
Exit codes: 0 always when it could write the output (a missing proof is a warning, not
a failed build); 2 bad usage.
"""
from __future__ import annotations

import json
import os
import sys


def verdict(report_path: str) -> tuple[str, dict]:
    """(why, placed): why is "" when the report proves the bundle carries the generator."""
    try:
        with open(report_path, encoding="utf-8") as fh:
            report = json.load(fh)
    except (OSError, ValueError) as exc:
        return f"{report_path} is unreadable ({exc})", {}
    if not isinstance(report, dict):
        return f"{report_path} is not a report", {}
    placed = report.get("placed") if isinstance(report.get("placed"), dict) else {}
    if not report.get("seed"):
        return "the self-check found no seed in the bundle", placed
    if placed.get("error") or not placed.get("path"):
        return f"the seed was not placed ({placed.get('error') or 'no path'})", placed
    if report.get("generator_dir") != placed.get("path"):
        return (f"the Studio checked {report.get('generator_dir')}, not the placed copy "
                f"{placed.get('path')}"), placed
    if report.get("problems"):
        return "the self-check reported problems", placed
    return "", placed


def main(argv: list[str]) -> int:
    if len(argv) != 3:
        print(__doc__, file=sys.stderr)
        return 2
    report_path, name = argv[1], argv[2]
    why, placed = verdict(report_path)
    output = os.environ.get("GITHUB_OUTPUT")
    line = f"generator_seed={'' if why else name}\n"
    if output:
        with open(output, "a", encoding="utf-8") as out:
            out.write(line)
    else:
        sys.stdout.write(line)
    if why:
        print(f"::warning::{name} is NOT recorded as carrying the generator: {why}")
    else:
        print(f"{name} carries the generator tree it placed at {placed['path']}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
