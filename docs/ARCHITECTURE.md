# PlexariDB — Features & Folder Structure

A single reference for *what PlexariDB does* and *where the code lives*. Counts
are taken from the tree as of this writing.

- **200** C source files, **32** headers (`src/`)
- **1326** distinct `pdb_*` SQL functions (registered by the install script, from `sql/extension/` and `sql/modules/`; internal helpers included, the reference documents the public ones)
- **~100** graph algorithms across 10 families (`src/engine/algorithms/`)
- **260** pg_regress tests · **104** isolation specs · **76** TAP tests ·
  **46** Python health/metrics tests · **136** Bolt-driver tests · green on PG 15–18

---

## 1. What it is

A Postgres extension that adds Cypher (with the Bolt wire protocol), ~100 graph
algorithms, vector search, and full-text search — all executing against the same
MVCC snapshot as your relational tables. No separate server, no network hop: the
graph engine runs in-process inside PostgreSQL.

The defining property: a single statement can mix graph traversal, pgvector ANN,
full-text match, and a relational filter, and they all run under **one snapshot,
one plan, one visibility check**. See [snapshot consistency](./src/content/docs/concepts/snapshot-consistency.md)
and the value statement in [`../VALUE.md`](../VALUE.md).

---

## 2. Feature surface

### 2.1 Data model
- **Multi-graph catalog** — many isolated graphs per Postgres instance, selected
  with `graph := 'name'`.
- **Nodes** — multi-label, JSONB properties, optional pgvector embedding column.
- **Edges** — typed, directed, weighted, JSONB properties.
- **Core tables** are ordinary Postgres tables (`pdb_nodes`,
  `pdb_edges_topology`, and the sparse `pdb_edge_payload`; `pdb_edges` is
  the updatable view over the edge pair), so `pg_dump`, PITR,
  replication, and ACID all work unmodified.

### 2.2 Query languages
| Language | Entry point | Notes |
|----------|-------------|-------|
| **Cypher** | `pdb_cypher(...)` | OpenCypher subset: MATCH / OPTIONAL MATCH, WHERE, RETURN / WITH / UNWIND, MERGE, CREATE / SET / REMOVE / DELETE, variable-length paths, CASE, list & pattern comprehensions, CALL subqueries, aggregations, UNION. Engine in `src/query/cypher/`. |
| **GQL** (ISO 39075) | via `pdb_cypher` | Path semantics (TRAIL / WALK / ACYCLIC / SIMPLE), shortest-path quantifiers, label expressions. |
| **SQL** | direct + `pdb_sql()` | Call SQL from inside Cypher as an `IN`/`NOT IN` predicate; the planner pushes it into the graph walk. |

> Living coverage tables: [Cypher overview](./src/content/docs/cypher/overview.md) (currently a
> stub — generated from the `plexaridb_cypher_*` regression tests).

### 2.3 Graph algorithms (`src/engine/algorithms/`, ~100)
Ten families. Representative members:

| Family | Dir | Examples |
|--------|-----|----------|
| **structure** (23) | `structure/` | SCC/WCC, connected components, bridges & articulation points, biconnected components, topological sort, cycle detection, transitive closure, planarity, graph isomorphism, condensation, partition, DAG analysis |
| **metrics** (22) | `metrics/` | clustering coefficient, modularity, graph centralization, avg path length, assortativity, density/diameter metrics |
| **similarity** (14) | `similarity/` | Jaccard, cosine, Pearson, SimRank, Adamic-Adar, common-neighbors, resource allocation, kNN graph, node-similarity matrix |
| **network** (13) | `network/` | max-flow, network motifs, resilience/robustness, hierarchy, percolation, diffusion |
| **traversal** (12) | `traversal/` | Dijkstra, A\*, Bellman-Ford, Floyd-Warshall, k-shortest-paths, widest path, BFS/DFS, random walk (+ restart) |
| **community** (12) | `community/` | Leiden, Louvain, label propagation, clique detection/percolation, overlap communities, community quality/bridges |
| **optimization** (10) | `optimization/` | graph/edge coloring, MST, matching, feedback sets, influence maximization |
| **embedding** (9) | `embedding/` | node embeddings, role extraction, diffusion kernels, link prediction |
| **centrality** (9) | `centrality/` | PageRank, ArticleRank, eigenvector, Katz, HITS, harmonic, closeness/betweenness approximations |
| **apoc** (5) | `apoc/` | APOC-compatible utility procedures |

Many algorithms have a **CSR fast-path** (`pdb_*_proj`) that walks a pre-built
compressed-sparse-row projection instead of the row store — see §2.7.

### 2.4 Vector + full-text + hybrid retrieval
- **pgvector integration** — embeddings stored beside nodes
  (`pdb_node_embeddings`); `pdb_ann_search`, cosine `<=>` distance.  A
  Cypher similarity over `b.embedding` reads the node's property, in the
  Filter, on every path (`test/sql/plexaridb_graph_reader_sim.sql`).
- **Full-text** — Postgres FTS reachable mid-traversal via `pdb_sql()`.
- **`pdb_hybrid_search`** — fuses graph-structure, vector, and text signals with
  Reciprocal Rank Fusion in one plan ([hybrid search](./src/content/docs/hybrid/hybrid-search.md)).

### 2.5 Mapped Graph (zero-migration adoption)
Register existing tables + foreign keys as a graph **without migrating them** —
no schema change, no ETL: `pdb_mapped_graph_auto_register('app')`.
(Trigger-tracked incremental refresh is opt-in and does add change-capture
triggers to the source tables.)
Registration **syncs (copies)** the rows into the graph store, so the graph is
**point-in-time** until you re-sync; `pdb_mapped_graph_refresh()` re-syncs in
full and `pdb_mapped_graph_refresh_incremental()` applies trigger-tracked
changes only. A registered graph lives in the graph store with every other
graph.
SQL in `sql/extension/012_mapped_graph.sql` + `016_..._incremental.sql`;
docs in [mapped graph](./src/content/docs/concepts/mapped-graph.md). (69 `pdb_mapped_*` functions.)

### 2.6 Protocols & drivers
| Surface | Where | Notes |
|---------|-------|-------|
| **Bolt** | `bolt/` | `plexaridb-bolt`, a standalone server in Rust (`make bolt`): Bolt 4.1, 4.3, 4.4 and 5.0-5.6 (`bolt/src/wire.rs`), TLS (rustls, `tls.rs`), a PostgreSQL connection pool (`pool.rs`), basic (API key) and bearer (JWT) authentication (`auth.rs`). Point existing Neo4j drivers at `:7687`. |
| **Health / metrics** | `bolt/src/metrics.rs` | The one HTTP listener, `--metrics-port` (off by default, loopback unless `--metrics-bind-address` is given): `GET /health` and `GET /metrics` only. There is no REST API; SQL clients call `pdb_cypher()`. |
| **Drivers** | `drivers/` | `python` (native). Any Bolt driver also works. The MCP server and the LangChain and LlamaIndex adapters are not part of this repository. |

### 2.7 Projection graphs (GraphView / CSR)
Disk-backed + shared-memory CSR projections with forward + reverse adjacency,
dense-index, weights, and atomic-swap rebuild; a generation counter invalidates
caches on change. Property-filter views support recursive JSONB predicates
(label/edge_type/property, AND/OR/NOT, six comparison ops, IN). Code in
`src/engine/csr/`, `src/engine/storage/`; docs in
[projections](./src/content/docs/concepts/projections.md).

### 2.8 WAL / freshness / monitoring
`src/engine/wal/` + `sql/extension/018_wal_apply_monitoring.sql` —
WAL-apply tracking and the freshness modes
([freshness](./src/content/docs/operations/freshness.md),
[WAL-apply](./src/content/docs/operations/wal-apply.md)).

### 2.9 Enterprise (separate extension, on request)
A separately licensed extension, not in the public repository: per-graph +
per-label **RBAC**, **RLS** wrapper, and **audit log SIEM export** (Splunk /
Datadog / Elastic).

---

## 3. Folder structure

### 3.1 Repository root
```
plexaridb/
├── src/                  C source for the core extension (see §3.2)
├── bolt/                 the Bolt server plexaridb-bolt (Rust, cargo workspace)
├── enterprise/           BSL 1.1 extension: RBAC, RLS, audit_siem, license
├── sql/                  SQL bundled into / loaded by the extensions (§3.3)
├── test/                 pg_regress, isolation, TAP, health/metrics tests (§3.4)
├── drivers/              client driver: python
├── bench/                LDBC harness + head-to-head comparison results (§3.5)
├── docs/                 documentation (this file lives here) (§3.6)
├── deploy/               Kubernetes manifests + Helm chart
├── examples/             runnable .sh demos (snapshot moat, mapped graph, CSR)
├── fuzz/                 fuzz targets
├── tck/                  openCypher TCK harness
├── scripts/             CI checks (build, lint, isolation, license boundary)
├── tools/                developer / CI utilities (see tools/README)
├── Makefile              build for core + `enterprise` targets
├── Dockerfile*          dev image + per-PG-version + sanitizer/valgrind variants
├── docker-compose.yml    dev stack (Postgres :5432, Bolt :7687)
├── plexaridb.control     extension control file
├── README.md  AGENTS.md  CLAUDE.md  CHANGELOG.md
├── VALUE.md              one-page value / positioning statement
└── LICENSE* / NOTICE     Apache 2.0 + BSL 1.1 boundary
```

> Note: the empty legacy dirs `src/apoc`, `src/bolt`, `src/cypher`,
> etc. predate the engine/query/protocol restructure — the live code is under the
> directories in §3.2. (Worth pruning.)

### 3.2 `src/` — core extension (199 C files)
```
src/
├── engine/                  the graph engine — 177 C files
│   ├── algorithms/          ~100 algorithms in 10 families:
│   │   ├── structure/  metrics/  similarity/  network/  traversal/
│   │   └── community/  optimization/  embedding/  centrality/  apoc/
│   ├── csr/                 compressed-sparse-row projection engine
│   ├── storage/             node/edge storage, graph_analytics.c, projection store
│   ├── transforms/          graph transforms (condensation, projection, …)
│   ├── generators/          synthetic graph generators
│   ├── sampling/            graph sampling
│   └── wal/                 WAL-apply tracking
├── query/                   parser + planner + executor — 16 C files
│   └── cypher/              lexer, parser, planner, exec (+ agg/mutate/traverse),
│                            expr eval, UDFs, pgq_compat
├── services/                co-engine subsystems — 1 C file
│   └── memory/              knowledge_graph_scale
├── runtime/                 _PG_init + GUC registration — 2 C files
│   ├── init/                plexaridb_init.c
│   └── guc/                 plexaridb_guc.c
└── include/                 35 public C headers (plexaridb.h, graphview.h,
                             plexaridb_abi.h — the cross-extension C ABI)
```

### 3.3 `sql/`
```
sql/
├── extension/               17 files bundled into CREATE EXTENSION plexaridb,
│                            loaded in numeric order:
│   001_schema  002_core_crud  003_graph_algorithms  004_cypher_engine
│   006_vector_utilities  007_apoc  008_extended_functions
│   010_sql_functions  011_memory_projection  012_mapped_graph
│   015_multigraph_ops  016_mapped_graph_incremental
│   018_wal_apply_monitoring  (+ versions/ for upgrade scripts)
└── modules/                 runtime-loaded SQL: core/ advanced/ utilities/ extensions/
```
The concatenated result ships as `plexaridb--0.1.0.sql` (registers the 588 `pdb_*`
functions). The enterprise add-on ships `enterprise/plexaridb_enterprise--0.1.0.sql`.

### 3.4 `test/`
```
test/
├── sql/                     260 pg_regress test inputs
├── expected/                expected outputs (the diff IS the assertion)
├── isolation/specs/         104 concurrent-safety specs
├── tap/                     76 TAP lifecycle / crash-recovery tests
├── test_rest_api.py         46 Python health/metrics tests
└── run_regress.sh           runner: `main` (smoke) | `all` (full)
drivers/python/tests/        136 Bolt-driver conformance tests
```

### 3.5 `bench/`
```
bench/
├── run_ldbc.sh              reproducible LDBC SNB harness (3 iters, median)
├── load_ldbc*.sh            dataset loaders (PlexariDB + Neo4j)
├── comparisons/             ldbc_sf{1,10,100}_comparison.json — head-to-head
│                            results vs Neo4j 5.15 (dated 2026-05; the source of
│                            truth for benchmark numbers)
├── micro/                   engine microbenchmarks
└── results/                 per-workload comparison reports
```

### 3.6 `docs/`
The site and the contributor docs, nothing else (`check-public-tree.sh`
holds it): `src/content/docs/` (the user docs: getting started, use cases,
concepts, Cypher, hybrid search, protocols, tutorials, performance,
operations and the generated API reference) with its build files and
`scripts/` (the reference generator, the stats and `llms.txt` writers);
`ARCHITECTURE.md` (this file); `COMMENT_STYLE.md`; `security/` (threat
model, audit, CWE coverage, the review playbook); `assets/`.

---

## 4. Building & testing (quick reference)
```bash
docker compose up                         # Postgres :5432, Bolt :7687
./docker-dev.sh build-restart             # rebuild core after editing src/
./docker-dev.sh check                     # regress (195) + isolation (27) + TAP (13)
bash test/run_regress.sh main             # ~7s smoke (23 core tests)
bash test/run_regress.sh all              # full pg_regress (~90s)
bash scripts/check-license-boundary.sh    # Apache ↔ BSL boundary
```
Full build/run details: [`../README.md`](../README.md), [installation](./src/content/docs/getting-started/installation.md),
[development](./src/content/docs/contributing/development.md).
```sql
CREATE EXTENSION plexaridb;             -- Apache 2.0, engine + all algorithms
```
