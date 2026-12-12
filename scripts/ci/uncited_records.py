#!/usr/bin/env python3
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
"""Print the benchmark records the public copy leaves out: those nothing in it cites.

A record is a file directly under bench/comparisons/ ending in .json or .md,
or a run directory under bench/comparisons/results/.  It is cited when another
shipped file (outside the record itself) names it: the file's name, or the
run directory's.  A record cited only by records that are themselves left out
is left out too, so the answer is computed to a fixed point.  The harness
code beside the records (.py, .c) is not a record: it is imported, not named.

usage: uncited_records.py <root> <file-list>
  <file-list> holds one path per line, relative to <root>: the files the
  public copy would ship before this step.
"""
import os
import sys

BASE = "bench/comparisons/"
RESULTS = BASE + "results/"


def record_of(rel):
    if rel.startswith(RESULTS):
        rest = rel[len(RESULTS):]
        return RESULTS + rest.split("/", 1)[0] if "/" in rest else None
    if rel.startswith(BASE) and "/" not in rel[len(BASE):] and rel.endswith((".json", ".md")):
        return rel
    return None


def main(root, list_path):
    files = [f for f in open(list_path, encoding="utf-8").read().split("\n") if f]
    texts = {}
    for rel in files:
        try:
            with open(os.path.join(root, rel), encoding="utf-8") as fh:
                texts[rel] = fh.read()
        except (UnicodeDecodeError, OSError):
            pass
    owner = {rel: record_of(rel) for rel in files}
    records = {r for r in owner.values() if r}
    kept = set(records)
    while True:
        dropped = set()
        for rec in kept:
            name = os.path.basename(rec)
            cited = any(name in text for rel, text in texts.items()
                        if owner.get(rel) != rec
                        and (owner.get(rel) is None or owner.get(rel) in kept))
            if not cited:
                dropped.add(rec)
        if not dropped:
            break
        kept -= dropped
    for rec in sorted(records - kept):
        print(rec)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1], sys.argv[2]))
