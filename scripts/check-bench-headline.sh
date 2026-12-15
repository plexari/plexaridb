#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-bench-headline.sh -- the README's lead paragraph on the LDBC
# benchmark at scale factor 100 (the real dataset rather than a synthetic
# one) states the comparison record's own figures.
#
# A lead paragraph typed by hand from bench/comparisons/ldbc_real_sf100_
# comparison.json drifts from the record each time the record is re-taken,
# and can keep leading with an older run while newer records exist.  This
# gate derives each figure from the record and fails on any the README
# states differently: the date, the dataset's size, both paths' geomeans,
# median and p95 wins, the number of queries, the footprint, and the
# record's path.  Every figure must be
# found: a lead reworded so a pattern no longer matches fails rather than
# passing unread.
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import json, re, sys

rec = json.load(open("bench/comparisons/ldbc_real_sf100_comparison.json"))
readme = open("README.md").read()
start = readme.find("\n## Benchmarks\n")
end = readme.find("\n## ", start + 1)
if start < 0:
    print("check-bench-headline: the README has no Benchmarks section")
    sys.exit(1)
lead = readme[start:end if end > 0 else len(readme)]
tot, fp = rec["totals"], rec["footprint"]

def num(s, pat):
    m = re.search(pat, s)
    return m.group(1) if m else None

neo4j_bytes = int(num(fp["neo4j"], r"\(([\d,]+) bytes\)").replace(",", ""))
store_bytes = fp["store_file_bytes"]
wins = lambda w: num(w, r"^(\d+) of (\d+)") and "{} / {}".format(*re.match(r"^(\d+) of (\d+)", w).groups())
expect = {
    "date": (rec["date"], num(lead, r"recorded \*\*(\d{4}-\d{2}-\d{2})\*\*")),
    "SQL geomean": (tot["sql_geomean_speedup_vs_neo4j"].rstrip("x"),
                    num(lead, r"\| SQL \(`pdb_cypher`\) \| ([\d.]+)× \|")),
    "SQL wins": (wins(tot["sql_wins"]),
                 num(lead, r"\| SQL \(`pdb_cypher`\) \|[^|]*\| Faster on (\d+ / \d+) ")),
    "SQL p95 wins": (wins(tot["sql_p95_wins"]),
                     num(lead, r"\| SQL \(`pdb_cypher`\) \|[^|]*\|[^|]*, (\d+ / \d+) at p95 \|")),
    "Bolt geomean": (tot["bolt_geomean_speedup_vs_neo4j"].rstrip("x"),
                     num(lead, r"\| Bolt \| ([\d.]+)× \|")),
    "Bolt wins": (wins(tot["bolt_wins"]),
                  num(lead, r"\| Bolt \|[^|]*\| Faster on (\d+ / \d+) ")),
    "Bolt p95 wins": (wins(tot["bolt_p95_wins"]),
                      num(lead, r"\| Bolt \|[^|]*\|[^|]*, (\d+ / \d+) at p95 \|")),
    "queries": (str(tot["plexaridb_queries_run"]), num(lead, r"The record runs (\d+) queries")),
    "store GB": (f"{store_bytes / 1e9:.1f}", num(lead, r"\| On-disk store \| ([\d.]+) GB vs")),
    "Neo4j GB": (f"{neo4j_bytes / 1e9:.1f}", num(lead, r"GB vs ([\d.]+) GB \|")),
    "nodes": (f"{int(num(rec['dataset'], r'([\d,]+) nodes').replace(',', '')) / 1e6:.1f}M",
              num(lead, r"SF100 \(([\d.]+M) nodes")),
    "edges": (f"{int(num(rec['dataset'], r'([\d,]+) edges').replace(',', '')) / 1e9:.2f}B",
              num(lead, r"M nodes, ([\d.]+B) edges\)")),
    "record": ("bench/comparisons/ldbc_real_sf100_comparison.json",
               num(lead, r"\[`(bench/comparisons/ldbc_real_sf100_comparison\.json)`\]")),
}
bad = [(k, a, b) for k, (a, b) in expect.items() if a != b]
for k, a, b in bad:
    shown = "nothing the check can read" if b is None else b
    print(f"check-bench-headline: {k}: the record says {a}, the README says {shown}")
if bad:
    print("check-bench-headline: restate the README's Benchmarks section from the record")
    sys.exit(1)
print(f"check-bench-headline: OK (record {rec['date']}: SQL {expect['SQL geomean'][0]}x, "
      f"Bolt {expect['Bolt geomean'][0]}x, store {expect['store GB'][0]} GB)")
PY
