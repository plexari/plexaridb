#!/usr/bin/env python3
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
"""Does the vector ranking know the text?

For each probe term, the term is encoded with the same model the
embedder used, the k nearest messages by cosine similarity are read
from pdb_node_embeddings, and the share of them whose content matches
the term as a full-text query is compared with the corpus's own share
(the base rate).  The ratio is the lift: about 1 over hash-mode
vectors, which know nothing about the text, and well above 1 over real
ones.  A claim about the vectors, not about the engine.

Runs from bench/.venv-embed and talks to the database as the bench
scripts do (docker exec psql).  --max-nid restricts both sides to the
messages below an id, for a check over a partially re-embedded corpus.
"""
import argparse
import subprocess
import sys


def psql(container, database, sql):
    cmd = ["docker", "exec", "-i",
           "-e", "PGOPTIONS=-csearch_path=plexaridb,public,pg_catalog",
           container, "psql", "-U", "postgres", "-d", database,
           "-v", "ON_ERROR_STOP=1", "-qtA"]
    res = subprocess.run(cmd, input=sql, capture_output=True, text=True)
    if res.returncode != 0:
        raise RuntimeError(res.stderr.strip() or "psql failed")
    return res.stdout.strip()


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--container", required=True)
    ap.add_argument("--database", required=True)
    ap.add_argument("--dim", type=int, default=384)
    ap.add_argument("--k", type=int, default=100)
    ap.add_argument("--max-nid", type=int, default=0)
    ap.add_argument("--model", default="sentence-transformers/all-MiniLM-L6-v2")
    ap.add_argument("terms", nargs="+",
                    help="a term, or 'query text=term': the query is encoded, the term is matched")
    args = ap.parse_args()
    from sentence_transformers import SentenceTransformer
    model = SentenceTransformer(args.model, device="cpu")

    bound = f"AND ne.nid <= {int(args.max_nid)}" if args.max_nid else ""
    ft_bound = f"AND ft.nid <= {int(args.max_nid)}" if args.max_nid else ""
    print(f"{'term':12s} {'matching':>9s} {'of':>9s} {'base':>6s} {'top-k hits':>10s} {'lift':>6s}")
    for probe in args.terms:
        # A one-word query over a corpus of one-word comments finds those
        # comments (LDBC has hundreds of thousands of messages that are the
        # word "great"), so a probe may be a phrase encoded for the search
        # and a topic word matched in the text.
        query, _, term = probe.partition("=")
        term = term or query
        vec = model.encode([query], normalize_embeddings=True, convert_to_numpy=True)[0]
        lit = "[" + ",".join(f"{x:.7g}" for x in vec) + "]"
        row = psql(args.container, args.database, f"""
            SELECT (SELECT count(*) FROM pdb_node_fulltext ft
                     WHERE ft.index_name = 'content'
                       AND ft.document @@ plainto_tsquery('english', $q${term}$q$) {ft_bound}),
                   (SELECT count(*) FROM pdb_node_fulltext ft
                     WHERE ft.index_name = 'content' AND ft.document <> '' {ft_bound}),
                   (SELECT count(*) FROM (
                        SELECT ne.nid FROM pdb_node_embeddings ne
                         WHERE ne.pgvector_embedding IS NOT NULL {bound}
                         ORDER BY ne.pgvector_embedding OPERATOR(public.<=>) $v${lit}$v$::public.vector
                         LIMIT {int(args.k)}) top
                     JOIN pdb_node_fulltext ft ON ft.nid = top.nid AND ft.index_name = 'content'
                    WHERE ft.document @@ plainto_tsquery('english', $q${term}$q$))
        """)
        matching, total, hits = (int(x) for x in row.split("|"))
        base = matching / total if total else 0.0
        top = hits / args.k
        lift = (top / base) if base > 0 else float("inf")
        print(f"{term:12s} {matching:9d} {total:9d} {base:6.3f} {hits:4d} of {args.k:<4d} {lift:6.1f}  {query if term != query else ''}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
