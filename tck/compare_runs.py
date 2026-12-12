#!/usr/bin/env python3
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
"""Two TCK runs side by side: the delta between engines.

Reads two per-scenario reports written by run_tck.py --report (one per
engine), joins them by feature and scenario name, and reports: passes
on both; passes on the first engine only; passes on the second only;
fails on both.  Each one-sided failure is classified from the runner's
detail text, so a reader sees what kind of gap it is -- an engine that
answered wrongly, an error category that differed, a setup the other
engine cannot take, a comparison the renderer could not settle --
rather than a count.

Usage:
  ./compare_runs.py pdb.json neo4j.json [--md out.md] [--json out.json]
"""
import argparse
import json
import re
from collections import Counter, defaultdict


def classify(detail: str, feature: str = "") -> str:
    d = detail or ""
    if d.startswith("setup failed") or d.startswith("canned graph load failed"):
        if ("CREATE PROCEDURE" in d or "__SQL__" in d or "procedure" in d.lower()
                or feature.split("/")[-1].startswith("Call")):
            return "setup: procedure fixture"
        return "setup failed"
    if d.startswith("expected") and "but query succeeded" in d:
        return "error expected, none raised"
    if d.startswith("expected") and "got:" in d:
        return "error category differs"
    if d.startswith("query failed"):
        return "query failed"
    if d.startswith("expected empty result"):
        return "result: rows where none expected"
    if "side effect" in d.lower():
        return "side effects differ"
    if d.startswith("no When") or d.startswith("unknown step") or d.startswith("no Then"):
        return "runner: step not understood"
    if re.search(r"[+-]\d\d:\d\d:\d\d", d) and "actual" in d:
        return "driver: sub-minute UTC offset rounded"
    return "result differs"


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("first")
    ap.add_argument("second")
    ap.add_argument("--md")
    ap.add_argument("--json")
    a = ap.parse_args()
    A = json.load(open(a.first))
    B = json.load(open(a.second))
    na = A.get("engine", "first")
    nb = B.get("engine", "second")
    key = lambda s: (s["feature"], s["name"])
    ra = {key(s): s for s in A["scenarios"]}
    rb = {key(s): s for s in B["scenarios"]}
    both = sorted(set(ra) & set(rb))
    buckets = defaultdict(list)
    for k in both:
        pa = ra[k]["status"] == "pass"
        pb = rb[k]["status"] == "pass"
        if pa and pb:
            buckets["both pass"].append(k)
        elif pa:
            buckets[f"{na} only"].append(k)
        elif pb:
            buckets[f"{nb} only"].append(k)
        else:
            buckets["both fail"].append(k)
    cls_b_fails = Counter(classify(rb[k]["detail"], k[0]) for k in buckets[f"{na} only"])
    cls_a_fails = Counter(classify(ra[k]["detail"], k[0]) for k in buckets[f"{nb} only"])
    by_cat = defaultdict(Counter)
    for name, ks in buckets.items():
        for k in ks:
            by_cat[k[0].split("/")[0]][name] += 1

    lines = [f"# openCypher TCK: {na} against {nb}", "",
             f"{len(both)} scenarios in both runs "
             f"({A['summary']['pass']}/{A['summary']['total']} pass on {na}, "
             f"{B['summary']['pass']}/{B['summary']['total']} on {nb}).", "",
             "| outcome | scenarios |", "|---|---|"]
    for name in ("both pass", f"{na} only", f"{nb} only", "both fail"):
        lines.append(f"| {name} | {len(buckets[name])} |")
    lines += ["", f"## Scenarios {nb} fails and {na} passes, by cause", "", "| cause | scenarios |", "|---|---|"]
    lines += [f"| {c} | {n} |" for c, n in cls_b_fails.most_common()]
    lines += ["", f"## Scenarios {na} fails and {nb} passes, by cause", "", "| cause | scenarios |", "|---|---|"]
    lines += [f"| {c} | {n} |" for c, n in cls_a_fails.most_common()]
    lines += ["", "## By category", "", f"| category | both pass | {na} only | {nb} only | both fail |", "|---|---|---|---|---|"]
    for cat in sorted(by_cat):
        c = by_cat[cat]
        lines.append(f"| {cat} | {c['both pass']} | {c[na + ' only']} | {c[nb + ' only']} | {c['both fail']} |")
    for name in (f"{nb} only", f"{na} only", "both fail"):
        lines += ["", f"## {name}: every scenario", ""]
        for k in buckets[name]:
            da = ra[k]["detail"]; db = rb[k]["detail"]
            lines.append(f"- `{k[0]}` :: {k[1]}  \n  {na}: {ra[k]['status']} {da[:140]}  \n  {nb}: {rb[k]['status']} {db[:140]}")
    md = "\n".join(lines) + "\n"
    if a.md:
        open(a.md, "w").write(md)
    else:
        print(md[:4000])
    if a.json:
        json.dump({"engines": [na, nb], "counts": {k: len(v) for k, v in buckets.items()},
                   "causes": {f"{nb} fails": dict(cls_b_fails), f"{na} fails": dict(cls_a_fails)},
                   "by_category": {c: dict(v) for c, v in by_cat.items()},
                   "scenarios": {name: [{"feature": k[0], "name": k[1], na: ra[k]["detail"], nb: rb[k]["detail"]} for k in ks]
                                 for name, ks in buckets.items() if name != "both pass"}},
                  open(a.json, "w"), indent=1)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
