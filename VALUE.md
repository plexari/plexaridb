# What PlexariDB Is Worth

A one-page statement of the project's value. Written for someone deciding
whether to adopt it — not a feature list.

## The one line

> A Postgres extension that gives you Neo4j-compatible Cypher and Bolt plus
> vector and full-text search, all running against a **single MVCC snapshot**,
> on the self-managed Postgres you already run, and already packaged with the
> licensing, tests, and ops to ship.

## The moat: one snapshot across graph + vector + SQL

This is the differentiator against a stack of separate stores, and it is
architectural rather than incidental: it cannot be matched by gluing a graph
database to a vector database.  It does not set PlexariDB apart from other
stacks kept inside one Postgres database, such as Apache AGE with pgvector,
which share a snapshot the same way.

Because PlexariDB *is* Postgres, a single statement can mix a Cypher
traversal, a pgvector ANN search, a full-text match, and an ordinary
relational filter — and they all execute under **one MVCC snapshot, in one
query plan, with one visibility check**. `pdb_sql(...)` reaches back into
relational/FTS/vector data mid-traversal; `pdb_hybrid_search` fuses graph,
vector, and text signals with Reciprocal Rank Fusion in a single plan.

A reader is insulated from a concurrent writer's `REVOKE`, embedding swap, or
edge delete because the whole multi-modal query sees one consistent point in
time. Stitched architectures (separate vector store + graph store) cannot
reproduce this — there is no shared snapshot to share.

**The scope of that guarantee, stated precisely.** It is Postgres MVCC, so it
is per *statement* by default and per *transaction* under `REPEATABLE READ` —
exactly the semantics any Postgres developer already reasons about. One
statement mixing graph, vector, FTS and relational sees one instant across all
four; two statements in a default `READ COMMITTED` transaction each see their
own. Open `REPEATABLE READ` when a multi-statement workflow needs one instant.

That per-statement floor is the part a stitched stack cannot reach at all: its
"one query" is two network calls to two stores, so it has no instant to be
consistent at, no matter how the application is written.

The failure it prevents is subtler than a leak, and it survives the two
mitigations a competent team actually ships. Re-validating each returned row
against the graph store does *not* serve revoked data — that works. Over-
fetching candidates (`M*k`, re-validate, truncate to `k`) repairs the
under-retrieval that re-validation alone causes — that works too, up to a
point:

> A full page survives only while `M*k >= (candidates the concurrent writer
> invalidated) + k`. Below that the page is short; well below it, empty.

`M` cannot be sized in advance, because it depends on how much *someone else*
revoked while the query was in flight. Below the boundary the answer is empty;
just below it, a plausible, correctly ranked, silently short page — over-
fetching converts a loud failure into a quiet one. `examples/stitched_vs_snapshot_demo.sh`
measures the whole curve in one run and fails if it changes. Aggregates are
worse still: there is no row to re-validate at all.

Speed can be matched.  A stack of separate stores cannot match transactional
consistency across graph, vector, and SQL.

## The proof: measured, current, reproducible

The current record is a workload derived from the LDBC Social Network Benchmark,
on the real SF100 dataset (282.6M nodes, 1.76B edges), against Neo4j 5.26
Community on one host, taken on 2026-10-04: every Interactive read plus three
graph algorithms, ten parameter sets per seeded query, three runs each.

**These are self-run, unaudited figures, not official LDBC Benchmark Results.**

- **SQL path:** 4.03x Neo4j by geomean, faster on 23 of 23 queries.
- **Bolt path**, Cypher over Neo4j's own protocol: 3.12x, faster on 23 of 23.
- **Store:** 121.3 GB against Neo4j's 146.9 GB (0.83x).
- **Results:** identical to Neo4j's on 23 queries on each path.

The record ran as a superuser.  Under the row-security policies
`pdb_enable_rls()` writes, hops, walks, label counts and PageRank still read
the store; the other whole-graph algorithms take the slower SQL form.  The
SF100 record under row security, the same reads as a role and as a superuser,
is `bench/comparisons/rls_sf100_2026-12-04.json`.  On a generated graph of 30
million nodes, `bench/comparisons/rls_scale_tenant_warm_2026-12-05.json` times a
tenant split under those policies, and
`bench/comparisons/rls_scale_grant_warm_2026-12-05.json` times the enterprise
policies built from role grants; under both, hops, walks and label counts stay
within twice a superuser's time in a session that has run the read before.

Record: `bench/comparisons/ldbc_real_sf100_comparison.json`.  The per-query
tables, the losses and the conditions are in
[Benchmarks](docs/src/content/docs/performance/benchmarks.md); reproduce with
`bench/run_ldbc.sh real_sf100 3 all`.

## The on-ramp: zero-migration adoption (Mapped Graph)

`pdb_mapped_graph_auto_register('myapp')` turns existing tables and foreign
keys into a queryable graph with no schema change and no ETL project.
(Trigger-tracked incremental refresh is opt-in and does add change-capture
triggers to the source tables.) Registration copies the rows into the graph
store, so it takes the space of a second copy, and the graph is point-in-time
until you re-sync with
`pdb_mapped_graph_refresh()` (full) or
`pdb_mapped_graph_refresh_incremental()` (trigger-tracked changes only).
A registered graph lives in the graph store with every other graph.

SQL/PGQ was reverted from PostgreSQL 19 before release, so core Postgres has no
graph query language yet.  As committed it rewrote fixed-depth patterns to joins.
What this adds, and it did not: variable-length traversal
(`-[:KNOWS*1..3]->`) over a registered graph, the materialized CSR that ~100
graph algorithms run on, and Cypher/Bolt so existing Neo4j drivers connect
unchanged.

A registered graph is an on-ramp for reading: writes go to your tables, and a
refresh brings them in.

## The packaging: a product, not a prototype

- **Two extensions, one ABI.** `plexaridb` (Apache 2.0: Cypher, Bolt, ~100
  graph algorithms, vector + FTS integration, hybrid search, projections,
  bulk loader, health and metrics endpoints) · `plexaridb_enterprise` (BSL 1.1: per-graph/label RBAC and
  RLS, a tamper-evident audit chain with offline-signed seals, SIEM export
  with a reference forwarder, field-level encryption, break-glass markers,
  partition-drop audit retention, and license enforcement). The add-on talks
  to core over a versioned C-level ABI and refuses to load on mismatch.
- **License boundary is real and enforced.** Apache ↔ BSL split is documented
  in `LICENSE-BOUNDARY.md`, carries a no-migration commitment (BSL converts to
  Apache 2.0 four years after each release), and is checked on every commit.
- **Tested like a database.** pg_regress, isolation, TAP
  lifecycle/crash-recovery, health/metrics, and Bolt-driver conformance
  suites — counts are printed by the runners (see CONTRIBUTING.md), not
  typed here. The main pg_regress schedule is green on PostgreSQL 15–18
  under a cold build per version (`bench/comparisons/pg_matrix_2026_10_08.md`);
  the other suites run on PG 16.  PostgreSQL 14 is not supported.
- **Operable on day one.** Nodes and edges are PostgreSQL tables served by the
  graph store, an access method; embeddings, labels and counts are ordinary
  heap tables.  ACID transactions, `pg_dump`, streaming replication and
  pgBackRest or WAL-G work, and point-in-time recovery carries the store through
  its journal (`test/tap/t/018_store_recovery.pl`), and a streaming replica
  serves graph reads (`test/tap/t/013_streaming_replica.pl`).
  Operator-managed HA (CloudNativePG, Crunchy PGO) is not tested here.
  Managed services (RDS, Aurora, Cloud SQL) cannot run PlexariDB: they allow only
  provider-approved extensions, and it needs `shared_preload_libraries`.
  (Distributed graph queries across Citus-style shards are not implemented:
  single-node Postgres is the supported topology.)  Helm chart and K8s manifests
  ship in `deploy/`.

## What the value is NOT

It is not "fast graph queries." Speed is the proof point, not the moat — a
competitor can optimize their way to parity. The value is the combination:

1. **Transactional consistency across graph + vector + FTS + SQL** (because it
   is Postgres) — and, for the same reason, **one security boundary** over all
   of it: one RBAC model, one audit trail, one RLS policy, where a stitched
   graph-plus-vector stack has two of each and no consistent enforcement across
   them, plus
2. **a Neo4j application's Cypher and drivers on your own Postgres**, with
   Mapped Graph as the on-ramp for data already in tables, plus
3. **the licensing, tests and operations tooling** a production deployment
   needs.

Together they are the product.
