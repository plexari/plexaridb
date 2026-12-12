#!/usr/bin/env python3
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
"""Real embeddings for the hybrid benchmark's messages.

The augmenter's hash mode gives every Post and Comment a deterministic
pseudorandom vector, which measures the ANN index and nothing about the
text.  This encodes the content with a sentence-transformers model and
writes the vectors into pdb_node_embeddings, where pdb_vector_setup's
trigger mirrors them into the pgvector column.

Batches go in node-id order above the last id written, each batch its
own psql session (a temp table filled by COPY, then one upsert), and the
last id is kept in a state file so a killed run resumes; --restart begins
again at zero, which is how a hash-mode corpus is re-embedded in place.
Every message keeps a vector: empty content embeds the empty string, the
hash mode's convention.

Runs from the bench's own environment (bench/.venv-embed; see
augment_ldbc_hybrid.sh for the install line), and talks to the database
the way the bench scripts do -- docker exec psql -- so no host-side
connection setup is needed.
"""
import argparse
import os
import subprocess
import sys
import time


def psql(container, database, sql, stdin=None):
    cmd = ["docker", "exec", "-i",
           "-e", "PGOPTIONS=-csearch_path=plexaridb,public,pg_catalog",
           container, "psql", "-U", "postgres", "-d", database,
           "-v", "ON_ERROR_STOP=1", "-qtA"]
    res = subprocess.run(cmd, input=(sql if stdin is None else stdin),
                         capture_output=True, text=True)
    if res.returncode != 0:
        raise RuntimeError(res.stderr.strip() or "psql failed")
    return res.stdout


def read_batch(container, database, last_id, batch):
    """(node_id, content) rows above last_id in id order, tab-separated."""
    sql = (f"COPY (SELECT n.node_id, coalesce(n.properties->>'content', '') "
           f"FROM pdb_nodes n WHERE n.node_type IN ('Post', 'Comment') "
           f"AND n.node_id > {int(last_id)} ORDER BY n.node_id LIMIT {int(batch)}) "
           f"TO STDOUT")
    rows = []
    for line in psql(container, database, sql).splitlines():
        nid, _, content = line.partition("\t")
        # COPY escapes tabs, newlines and backslashes; the model sees
        # the text as the store holds it.
        content = (content.replace("\\t", "\t").replace("\\n", "\n")
                   .replace("\\r", "\r").replace("\\\\", "\\"))
        rows.append((int(nid), content))
    return rows


def write_batch(container, database, ids, vectors):
    """One session: a temp table by COPY, then the upsert (the trigger
    mirrors each row into the pgvector column)."""
    lines = []
    for nid, vec in zip(ids, vectors):
        lines.append(f"{nid}\t{{{','.join(f'{x:.7g}' for x in vec)}}}")
    script = ("CREATE TEMP TABLE _emb (nid bigint, embedding real[]);\n"
              "COPY _emb FROM STDIN;\n" + "\n".join(lines) + "\n\\.\n"
              "INSERT INTO pdb_node_embeddings (nid, embedding) "
              "SELECT nid, embedding FROM _emb "
              "ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;\n")
    psql(container, database, None, stdin=script)


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--container", required=True)
    ap.add_argument("--database", required=True)
    ap.add_argument("--dim", type=int, default=384)
    ap.add_argument("--limit", type=int, default=0, help="rows this run; 0 = all")
    ap.add_argument("--batch", type=int, default=2000)
    ap.add_argument("--model", default="sentence-transformers/all-MiniLM-L6-v2")
    ap.add_argument("--threads", type=int, default=0, help="torch threads; 0 = all cores")
    ap.add_argument("--state-dir", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), ".embed_state"))
    ap.add_argument("--restart", action="store_true", help="begin at node_id 0 again")
    args = ap.parse_args()

    try:
        import torch
        from sentence_transformers import SentenceTransformer
    except ImportError as e:
        print(f"ERROR: {e}. Install the bench environment: "
              f"python3 -m venv bench/.venv-embed && bench/.venv-embed/bin/pip install "
              f"torch --index-url https://download.pytorch.org/whl/cpu sentence-transformers",
              file=sys.stderr)
        return 2
    torch.set_num_threads(args.threads or os.cpu_count() or 1)

    os.makedirs(args.state_dir, exist_ok=True)
    state = os.path.join(args.state_dir, f"{args.container}.{args.database}.last_id")
    last_id = 0
    if not args.restart and os.path.exists(state):
        last_id = int(open(state).read().strip() or 0)

    total = int(psql(args.container, args.database,
                     "SELECT count(*) FROM pdb_nodes WHERE node_type IN ('Post','Comment')").strip())
    print(f"    model {args.model}, {args.threads or os.cpu_count()} threads; "
          f"{total} messages; resuming above node_id {last_id}, {args.batch} a batch", flush=True)

    model = SentenceTransformer(args.model, device="cpu")
    if model.get_sentence_embedding_dimension() != args.dim:
        print(f"ERROR: the model embeds in {model.get_sentence_embedding_dimension()} "
              f"dimensions, the column holds {args.dim}", file=sys.stderr)
        return 2

    done = 0
    t_run = time.time()
    while args.limit == 0 or done < args.limit:
        batch = args.batch if args.limit == 0 else min(args.batch, args.limit - done)
        rows = read_batch(args.container, args.database, last_id, batch)
        if not rows:
            break
        t0 = time.time()
        vecs = model.encode([c for _, c in rows], batch_size=256,
                            normalize_embeddings=True, convert_to_numpy=True,
                            show_progress_bar=False)
        t_enc = time.time() - t0
        write_batch(args.container, args.database, [nid for nid, _ in rows], vecs)
        last_id = rows[-1][0]
        with open(state, "w") as f:
            f.write(str(last_id))
        done += len(rows)
        rate = len(rows) / t_enc if t_enc > 0 else 0.0
        elapsed = time.time() - t_run
        print(f"    batch: {len(rows)} rows through node_id {last_id}, "
              f"{rate:.0f} sentences/s encoding, {done} this run, {elapsed:.0f}s elapsed",
              flush=True)
    print(f"    embedded {done} rows this run", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
