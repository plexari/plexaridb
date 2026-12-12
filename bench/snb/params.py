# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""Seeded substitution-parameter generation from the loaded data.

NOT the official LDBC paramgen (disclosed in every artifact): a
deterministic, documented sampling that stratifies the way paramgen
does -- mid-degree persons (paramgen picks friends-count bands so
queries neither no-op nor explode), frequent-but-not-top tags, date
windows inside the data's activity range, reachable person pairs.
Same parameter set drives both engines.
"""

import json
import random


def generate(pg_conn, n_persons=20, seed=42):
    rng = random.Random(seed)
    cur = pg_conn.cursor()

    # Mid-degree persons: 25th-75th percentile of KNOWS degree.
    cur.execute("""
        WITH deg AS (
            SELECT p.node_id AS id, count(k.edge_id) AS d
            FROM plexaridb.pdb_nodes p
            JOIN plexaridb.pdb_edges k
              ON k.edge_type = 'KNOWS'
             AND (k.from_node = p.node_id OR k.to_node = p.node_id)
            WHERE p.node_type = 'Person'
            GROUP BY p.node_id
        ), b AS (
            SELECT percentile_cont(0.25) WITHIN GROUP (ORDER BY d) AS lo,
                   percentile_cont(0.75) WITHIN GROUP (ORDER BY d) AS hi
            FROM deg
        )
        SELECT deg.id FROM deg, b WHERE deg.d BETWEEN b.lo AND b.hi
        ORDER BY deg.id
    """)
    person_pool = [r[0] for r in cur.fetchall()]
    persons = rng.sample(person_pool, min(n_persons, len(person_pool)))

    # First names that actually occur (for ic1).
    cur.execute("""
        SELECT properties->>'firstName', count(*) FROM plexaridb.pdb_nodes
        WHERE node_type = 'Person' GROUP BY 1
        HAVING count(*) BETWEEN 5 AND 500 ORDER BY 1 LIMIT 200
    """)
    first_names = [r[0] for r in cur.fetchall()]

    # Tags by frequency band (for ic6): busy but not the global top.
    cur.execute("""
        SELECT t.properties->>'name', count(*) AS c
        FROM plexaridb.pdb_edges ht
        JOIN plexaridb.pdb_nodes t ON t.node_id = ht.to_node
         AND t.node_type = 'Tag'
        WHERE ht.edge_type = 'HAS_TAG'
        GROUP BY 1 ORDER BY c DESC OFFSET 20 LIMIT 200
    """)
    tags = [r[0] for r in cur.fetchall()]

    # Countries (Place reached via IS_PART_OF -- i.e., part-of targets).
    cur.execute("""
        SELECT DISTINCT c.properties->>'name'
        FROM plexaridb.pdb_edges po
        JOIN plexaridb.pdb_nodes c ON c.node_id = po.to_node
        WHERE po.edge_type = 'IS_PART_OF'
        ORDER BY 1
    """)
    countries = [r[0] for r in cur.fetchall()]

    # Activity date range (creationDate is epoch-millis text).
    cur.execute("""
        SELECT min((properties->>'creationDate')::bigint),
               max((properties->>'creationDate')::bigint)
        FROM plexaridb.pdb_nodes WHERE node_type = 'Post'
    """)
    dmin, dmax = cur.fetchone()
    span = dmax - dmin

    # Post ids for the IS message lookups (is6 wants POSTS; see note).
    # Restricted to posts WITH at least one reply: the same messageId
    # feeds is4-is7, and a reply-less post makes is7 a zero-row run on
    # both engines -- agreement, but vacuous.
    cur.execute("""
        SELECT (p.properties->>'id')::bigint FROM plexaridb.pdb_nodes p
        WHERE p.node_type = 'Post'
          AND EXISTS (SELECT 1 FROM plexaridb.pdb_edges r
                      WHERE r.edge_type = 'REPLY_OF'
                        AND r.to_node = p.node_id)
        ORDER BY p.node_id LIMIT 5000
    """)
    post_pool = [r[0] for r in cur.fetchall()]

    out = []
    for i in range(n_persons):
        p = persons[i % len(persons)]
        p2 = persons[(i + 7) % len(persons)]
        cx, cy = rng.sample(countries, 2) if len(countries) >= 2 else ("X", "Y")
        t0 = dmin + int(span * rng.uniform(0.3, 0.6))
        out.append(dict(
            personId=p, person1Id=p, person2Id=p2,
            firstName=rng.choice(first_names),
            tagName=rng.choice(tags),
            countryX=cx, countryY=cy, countryName=cx,
            startDate=t0, endDate=t0 + int(span * 0.2),
            minDate=t0, maxDate=dmax,
            year=2011, month=rng.randint(1, 12),
            messageId=rng.choice(post_pool),
        ))
    return out


if __name__ == "__main__":
    import psycopg2
    conn = psycopg2.connect(host="localhost", port=5435, user="postgres", password="postgres",
                            dbname="plexaridb")
    print(json.dumps(generate(conn)[:3], indent=1, default=str))
