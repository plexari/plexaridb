#!/usr/bin/env python3
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
"""Derive an LDBC parameter set from the loaded data.

The LDBC SNB Interactive workload draws its query parameters from the
dataset because latency varies with the seed's degree; a head-to-head
timed from one Person shows a point, not a distribution.  This tool
reads the loaded PlexariDB side of the bench kit and writes
``params/<workload>.json``: one Person at each of a fixed list of
KNOWS-degree quantiles, each carrying the tag its friends' Posts use
most among Posts with a second tag (IC6 counts co-occurring tags, so
the tag must share Posts with others) and an IC13 partner from the
same set.

Deterministic: Persons sort by degree then id, the quantile picks the
Person at that rank, and a Person with no usable IC6 tag is passed over
for the next by degree.  Re-running against the same load produces the
same file.

Usage:
    python3 bench/comparisons/ldbc_params.py real_sf100
    python3 bench/comparisons/ldbc_params.py real_sf100 --degrees degrees.tsv

``--degrees`` reuses a ``node<TAB>degree`` dump (the histogram over
every KNOWS edge takes minutes at the largest scale factors); without
it the tool runs the histogram itself.

``--extend`` reads the existing file and adds the keys the later
queries take (IC4's window, IC9's date bound, IC10's month, IC12's tag
class, the short reads' message) to every set without changing the
sets already chosen, so a series of runs' Persons stay comparable across
records.
"""

import argparse
import json
import os
import sys
from datetime import date

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

# Fixed quantiles of the KNOWS-degree distribution over Persons with
# at least one friend.  Ten sets: the light half and the heavy tail
# both represented, the 0.99 point standing in for the hubs a real
# workload occasionally draws.
QUANTILES = (0.05, 0.15, 0.25, 0.35, 0.50, 0.65, 0.75, 0.85, 0.95, 0.99)

# The LDBC parameters that are not a Person stay fixed across sets:
# IC1's first name, IC3's country pair, IC11's company country.
FIXED = {
    "ic1_first_name": "Alice",
    "ic3_countries": ["Germany", "France"],
    "ic11_country": "Germany",
}

# LDBC datagen places Post ids in [1e14, 2e14); the harness's IC6
# shapes use the same gate as the Post label proxy.
POST_ID_LO = 100_000_000_000_000
POST_ID_HI = 200_000_000_000_000

DEGREE_SQL = """
    SELECT node, count(*) AS deg FROM (
        SELECT from_node AS node FROM pdb_edges WHERE edge_type = 'KNOWS'
        UNION ALL
        SELECT to_node FROM pdb_edges WHERE edge_type = 'KNOWS'
    ) s GROUP BY 1
"""

# The most frequent tag on the Person's friends' Posts among Posts that
# carry a second tag (IC6 counts the co-occurring tags, so a tag whose
# Posts carry it alone answers no rows), by count then name.  Walks the
# covering edge indexes; no store build required.
IC6_TAG_SQL = f"""
    WITH friends AS (
        SELECT to_node AS fid FROM pdb_edges
        WHERE from_node = %(pid)s AND edge_type = 'KNOWS'
        UNION
        SELECT from_node FROM pdb_edges
        WHERE to_node = %(pid)s AND edge_type = 'KNOWS'
    ),
    posts AS (
        SELECT e.from_node AS post
        FROM friends f
        JOIN pdb_edges e ON e.to_node = f.fid AND e.edge_type = 'HAS_CREATOR'
        WHERE e.from_node BETWEEN {POST_ID_LO} AND {POST_ID_HI}
    ),
    post_tags AS (
        SELECT p.post, e.to_node AS tag
        FROM posts p
        JOIN pdb_edges e ON e.from_node = p.post AND e.edge_type = 'HAS_TAG'
    ),
    multi AS (
        SELECT post FROM post_tags GROUP BY post HAVING count(*) >= 2
    ),
    tags AS (
        SELECT pt.tag, count(*) AS c
        FROM post_tags pt JOIN multi m ON m.post = pt.post
        GROUP BY 1
    )
    SELECT n.properties->>'name' AS name, t.c
    FROM tags t JOIN pdb_nodes n ON n.node_id = t.tag
    ORDER BY t.c DESC, n.properties->>'name'
    LIMIT 1
"""


DAY_MS = 86_400_000

# The friends' Posts' creationDate quantiles: IC4's window opens on the
# day of the median Post and spans four weeks (the LDBC generator's
# durationDays is 28 at these scales); IC9's bound is the day after the
# 75th percentile, so a quarter of the friends' Posts are newer than it.
FRIEND_POST_DATES_SQL = f"""
    WITH friends AS (
        SELECT to_node AS fid FROM pdb_edges
        WHERE from_node = %(pid)s AND edge_type = 'KNOWS'
        UNION
        SELECT from_node FROM pdb_edges
        WHERE to_node = %(pid)s AND edge_type = 'KNOWS'
    ),
    posts AS (
        SELECT e.from_node AS post
        FROM friends f
        JOIN pdb_edges e ON e.to_node = f.fid AND e.edge_type = 'HAS_CREATOR'
        WHERE e.from_node BETWEEN {POST_ID_LO} AND {POST_ID_HI}
    )
    SELECT percentile_disc(0.5) WITHIN GROUP (ORDER BY (n.properties->>'creationDate')::bigint),
           percentile_disc(0.75) WITHIN GROUP (ORDER BY (n.properties->>'creationDate')::bigint)
    FROM posts p JOIN pdb_nodes n ON n.node_id = p.post
"""

# The tag class the set's IC6 tag is typed under: a class the Person's
# neighbourhood actually discusses, one level above the tag (the LDBC
# generator draws a class from the same ontology).
TAG_CLASS_SQL = """
    SELECT c.properties->>'name'
    FROM pdb_nodes t
    JOIN pdb_edges e ON e.from_node = t.node_id AND e.edge_type = 'HAS_TYPE'
    JOIN pdb_nodes c ON c.node_id = e.to_node
    WHERE t.node_id = %(tag)s
"""

# The tag's node id from its name, through the Person's friends' Posts
# (the tag name is not indexed; the neighbourhood is small).
TAG_ID_SQL = f"""
    WITH friends AS (
        SELECT to_node AS fid FROM pdb_edges
        WHERE from_node = %(pid)s AND edge_type = 'KNOWS'
        UNION
        SELECT from_node FROM pdb_edges
        WHERE to_node = %(pid)s AND edge_type = 'KNOWS'
    ),
    posts AS (
        SELECT e.from_node AS post
        FROM friends f
        JOIN pdb_edges e ON e.to_node = f.fid AND e.edge_type = 'HAS_CREATOR'
        WHERE e.from_node BETWEEN {POST_ID_LO} AND {POST_ID_HI}
    ),
    tags AS (
        SELECT DISTINCT e.to_node AS tag
        FROM posts p JOIN pdb_edges e ON e.from_node = p.post AND e.edge_type = 'HAS_TAG'
    )
    SELECT n.node_id FROM tags t JOIN pdb_nodes n ON n.node_id = t.tag
    WHERE n.properties->>'name' = %(name)s
    LIMIT 1
"""

# The short reads' anchor: the Person's newest message that has at
# least one reply (IS7 answers rows), a Post before a Comment at the
# same instant; the Person's newest message at all when none has one.
MESSAGE_SQL = """
    WITH mine AS (
        SELECT e.from_node AS msg FROM pdb_edges e
        WHERE e.to_node = %(pid)s AND e.edge_type = 'HAS_CREATOR'
    ),
    dated AS (
        SELECT m.msg, n.node_type AS kind, (n.properties->>'creationDate')::bigint AS cd,
               EXISTS (SELECT 1 FROM pdb_edges r
                       WHERE r.to_node = m.msg AND r.edge_type = 'REPLY_OF') AS replied
        FROM mine m JOIN pdb_nodes n ON n.node_id = m.msg
    )
    SELECT msg, kind FROM dated
    ORDER BY replied DESC, cd DESC, kind DESC
    LIMIT 1
"""

MESSAGE_ID_NAMESPACE = 100_000_000_000_000


def extend_set(st, conn):
    """Add the later queries' keys to one set, from the data."""
    pid = st["person_id"]
    with conn.cursor() as cur:
        cur.execute(FRIEND_POST_DATES_SQL, {"pid": pid})
        p50, p75 = cur.fetchone()
        if p50 is None:
            raise SystemExit(f"set {st['label']}: the friends of {pid} wrote no Posts")
        start = (int(p50) // DAY_MS) * DAY_MS
        st["ic4_start_date"] = start
        st["ic4_end_date"] = start + 28 * DAY_MS
        st["ic9_max_date"] = (int(p75) // DAY_MS + 1) * DAY_MS
        st["ic10_month"] = pid % 12 + 1
        cur.execute(TAG_ID_SQL, {"pid": pid, "name": st["ic6_tag"]})
        row = cur.fetchone()
        if row is None:
            raise SystemExit(f"set {st['label']}: tag {st['ic6_tag']!r} not on the friends' Posts")
        cur.execute(TAG_CLASS_SQL, {"tag": int(row[0])})
        row = cur.fetchone()
        if row is None or not row[0]:
            raise SystemExit(f"set {st['label']}: tag {st['ic6_tag']!r} has no TagClass "
                             "(load tagclass_0_0.csv and tag_hasType_tagclass_0_0.csv)")
        st["ic12_tag_class"] = row[0]
        cur.execute(MESSAGE_SQL, {"pid": pid})
        row = cur.fetchone()
        if row is None:
            raise SystemExit(f"set {st['label']}: Person {pid} wrote no message")
        st["message_id"] = int(row[0]) % MESSAGE_ID_NAMESPACE
        st["message_kind"] = row[1]
    return st


def extend_sets(sets, conn):
    for st in sets:
        extend_set(st, conn)
    return sets


def read_degrees(path):
    """``node<TAB>degree`` rows -> {node: degree}."""
    out = {}
    with open(path) as f:
        for line in f:
            node, deg = line.split("\t")
            out[int(node)] = int(deg)
    return out


def query_degrees(conn):
    with conn.cursor() as cur:
        cur.execute(DEGREE_SQL)
        return {int(n): int(d) for n, d in cur.fetchall()}


def rank_persons(degrees):
    """Persons ascending by degree, ties by id: rank r is the r-th
    lightest Person with at least one friend."""
    return sorted(degrees.items(), key=lambda kv: (kv[1], kv[0]))


def quantile_rank(q, n):
    return int(q * (n - 1))


def pick_sets(ranked, quantiles, tag_for):
    """One set per quantile: the Person at that rank, or the next by
    degree whose friends' Posts carry a tag.  ``tag_for(pid)`` returns
    (name, count) or None."""
    sets = []
    taken = set()
    n = len(ranked)
    for q in quantiles:
        r = quantile_rank(q, n)
        while r < n:
            pid, deg = ranked[r]
            tag = None if pid in taken else tag_for(pid)
            if tag is not None:
                sets.append({
                    "label": f"q{int(round(q * 100)):02d}",
                    "quantile": q,
                    "person_id": pid,
                    "knows_degree": deg,
                    "ic6_tag": tag[0],
                    "ic6_tag_posts": tag[1],
                })
                taken.add(pid)
                break
            r += 1
        else:
            raise SystemExit(f"no Person from quantile {q} carries an IC6 tag")
    return sets


def pair_ic13(sets):
    """Set i's IC13 target is set (i + n//2) mod n: every pair spans
    the distribution instead of joining neighbours."""
    n = len(sets)
    for i, s in enumerate(sets):
        s["ic13_target"] = sets[(i + n // 2) % n]["person_id"]
    return sets


def build(workload, degrees, tag_for, quantiles=QUANTILES, extend=None):
    ranked = rank_persons(degrees)
    sets = pair_ic13(pick_sets(ranked, quantiles, tag_for))
    if extend is not None:
        extend(sets)
    return {
        "workload": workload,
        "generated": date.today().isoformat(),
        "method": (
            "Persons with >= 1 KNOWS edge ranked by degree then id; one "
            "Person per quantile, stepping up by degree past any whose "
            "friends' Posts carry no co-occurring tag; ic6_tag = most "
            "frequent tag on the friends' Posts that carry a second tag; "
            "ic13_target = the set n/2 positions on; ic4 window = the day "
            "of the friends' median Post for 28 days; ic9_max_date = the day "
            "after their 75th-percentile Post; ic10_month = person_id mod 12 "
            "+ 1; ic12_tag_class = the class of ic6_tag; message = the "
            "Person's newest replied-to message"
        ),
        "persons_with_knows": len(ranked),
        "degree_quantiles": {
            f"{q:.2f}": ranked[quantile_rank(q, len(ranked))][1] for q in quantiles
        },
        "fixed": dict(FIXED),
        "sets": sets,
    }


def params_path(workload):
    return os.path.join(os.path.dirname(os.path.abspath(__file__)),
                        "params", f"ldbc_{workload}.json")


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("scale", help="real_sf10 | real_sf30 | real_sf100")
    ap.add_argument("--degrees", help="node<TAB>degree dump to reuse")
    ap.add_argument("--out", help="output path (default params/ldbc_<scale>.json)")
    ap.add_argument("--extend", action="store_true",
                    help="add the later queries' keys to the existing file's sets")
    args = ap.parse_args()

    from validate_ldbc import get_pg_conn  # type: ignore
    conn = get_pg_conn()
    if args.extend:
        path = args.out or params_path(args.scale)
        with open(path) as f:
            doc = json.load(f)
        extend_sets(doc["sets"], conn)
        doc["extended"] = date.today().isoformat()
        with open(path, "w") as f:
            json.dump(doc, f, indent=2)
            f.write("\n")
        print(f"extended {path}: {len(doc['sets'])} sets")
        for s in doc["sets"]:
            print(f"  {s['label']} ic4 {s['ic4_start_date']}..{s['ic4_end_date']} "
                  f"ic9 {s['ic9_max_date']} ic10 {s['ic10_month']} "
                  f"ic12 {s['ic12_tag_class']!r} message {s['message_kind']} {s['message_id']}")
        return
    degrees = read_degrees(args.degrees) if args.degrees else query_degrees(conn)

    def tag_for(pid):
        with conn.cursor() as cur:
            cur.execute(IC6_TAG_SQL, {"pid": pid})
            row = cur.fetchone()
        return (row[0], int(row[1])) if row and row[0] else None

    doc = build(args.scale, degrees, tag_for, extend=lambda sets: extend_sets(sets, conn))
    out = args.out or params_path(args.scale)
    os.makedirs(os.path.dirname(out), exist_ok=True)
    with open(out, "w") as f:
        json.dump(doc, f, indent=2)
        f.write("\n")
    print(f"wrote {out}: {len(doc['sets'])} sets")
    for s in doc["sets"]:
        print(f"  {s['label']} person {s['person_id']} degree {s['knows_degree']} "
              f"tag {s['ic6_tag']!r} ({s['ic6_tag_posts']} posts) -> ic13 {s['ic13_target']}")


if __name__ == "__main__":
    main()
