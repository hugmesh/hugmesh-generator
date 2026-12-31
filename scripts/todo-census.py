#!/usr/bin/env python3
"""todo-census.py [--tsv] CHECKOUT [CHECKOUT ...]: count open TODO/FIXME work, not lines.

Counting lines that match TODO|FIXME gives a wrong number twice over (#326):
  * MAS-TODO-N contains the marker, so every ROLE_MASTODON line matched;
  * one deferral explained in three places counted three times.

The grammar:
  TODO(<tag>) / FIXME(<tag>)  one item per tag per repo, listed at its first line
  TODO / FIXME                one item per line
A marker is a whole upper-case word, so MASTODON and TODO_FILE are not markers.
Only tracked text files are read. Minified files, built UI bundles, lockfiles and the
triage table itself are left out.

Prints a count per checkout, or with --tsv one row per item:
repo, file, line, marker, tag, lines, text.
"""
from __future__ import annotations

import os
import re
import subprocess
import sys

MARKER = re.compile(r"(?<![A-Za-z0-9_])(TODO|FIXME)(?![A-Za-z0-9_])(?:\(([^()\n]{1,60})\))?")
SKIP = re.compile(r"(\.min\.(js|css)$|(^|/)\.uidist/|(^|/)(package-lock\.json|Cargo\.lock)$"
                  r"|^docs/roadmap-todos\.tsv$)")


def census(files):
    """files: iterable of (path, text). Returns the items in reading order."""
    items, tagged = [], {}
    for path, text in files:
        if SKIP.search(path):
            continue
        for number, line in enumerate(text.splitlines(), 1):
            tags_here = set()
            plain = False
            for m in MARKER.finditer(line):
                tag = (m.group(2) or "").strip()
                if tag:
                    if tag in tags_here:
                        continue
                    tags_here.add(tag)
                    if tag in tagged:
                        tagged[tag]["lines"] += 1
                        continue
                elif plain:
                    continue
                else:
                    plain = True
                item = {"file": path, "line": number, "marker": m.group(1), "tag": tag,
                        "lines": 1, "text": " ".join(line.split())[:200]}
                items.append(item)
                if tag:
                    tagged[tag] = item
    return items


def tracked(root):
    listed = subprocess.run(["git", "-C", root, "ls-files", "-z"], check=True,
                            capture_output=True).stdout
    for name in listed.decode("utf-8", "surrogateescape").split("\0"):
        full = os.path.join(root, name)
        if not name or os.path.islink(full) or not os.path.isfile(full):
            continue
        with open(full, "rb") as fh:
            data = fh.read()
        if b"\0" not in data[:8192]:
            yield name, data.decode("utf-8", "replace")


def main(argv):
    tsv = "--tsv" in argv
    roots = [a for a in argv if a != "--tsv"]
    if not roots or any(a.startswith("-") for a in roots):
        print(__doc__, file=sys.stderr)
        return 2
    if tsv:
        print("repo\tfile\tline\tmarker\ttag\tlines\ttext")
    for root in roots:
        repo = os.path.basename(os.path.abspath(root))
        try:
            items = census(tracked(root))
        except subprocess.CalledProcessError as err:
            print(f"todo-census: {root} is not a git checkout: "
                  f"{err.stderr.decode(errors='replace').strip()}", file=sys.stderr)
            return 1
        if tsv:
            for i in items:
                print("\t".join([repo, i["file"], str(i["line"]), i["marker"], i["tag"],
                                 str(i["lines"]), i["text"]]))
        else:
            n = sum(1 for i in items if i["tag"])
            print(f"{repo}: {len(items)} ({n} tagged, {len(items) - n} untagged)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
