---
title: Performance Tuning
description: Practical tuning for PlexariDB — keeping the graph store built, projections for repeated algorithm runs, the extension settings that matter, and the PostgreSQL settings for a host that holds a graph.
---

PlexariDB runs inside PostgreSQL, so tuning has three layers: the graph
store, which holds the graph and which a background worker keeps built; the
extension's own settings; and the PostgreSQL settings the engine inherits.
Every extension setting, with its current value and a one-line description,
is listed by:

```sql
SELECT name, setting, short_desc FROM pg_settings WHERE name LIKE 'plexaridb.%' ORDER BY name;
```

## Keep the graph store built

The graph's nodes and relationships live in the
[graph store](/operations/graph-store/): a base that a build writes, and a
delta that holds the changes since. Reads are fastest when most of the graph
is in the base. The janitor, a background worker, rebuilds the store behind
writes, so in normal operation there is nothing to do. Two cases are worth
acting on:

- **After a bulk load,** build the base at once rather than waiting for the
  janitor. `pdb_graph_bulk_load` and the Neo4j CSV importer do this
  themselves; after a load of your own, run:

  ```sql
  SELECT pdb_graph_store_build();
  ```

- **When writes outrun the janitor,** the delta fills. Past
  `plexaridb.delta_capacity` changes the store is stale, and graph reads
  take a slower path until the next rebuild. Raise the capacity where
  writers fill it between rebuilds; [Reads under writes](/performance/read-write-mix/)
  measures what a large delta costs reads at SF100.

| Setting | Default | What it does |
|---|---|---|
| `plexaridb.csr_janitor_enabled` | on | The janitor, which rebuilds each database's store behind writes |
| `plexaridb.csr_janitor_interval_ms` | 1000 | How often the janitor checks for a store that needs a rebuild |
| `plexaridb.csr_janitor_database` | `*` | The databases the janitor maintains: `*` for every database with a store, or a list of names |
| `plexaridb.csr_rebuild_min_entries` | 10000 | The pending changes that, together with the base's own size, trigger a rebuild before the delta is full; `0` rebuilds on a full delta alone |
| `plexaridb.delta_capacity` | 1000000 | Changes a database's delta holds before the store is stale. Read at server start |
| `plexaridb.delta_max_dbs` | 16 | Databases that can hold a delta at once. Read at server start |
| `plexaridb.identity_worker_wait` | 30s | How long a write to a database copied from a template waits for a free background worker slot (`max_worker_processes`) to give the copy's store its own identity; `0` fails at once |

The janitor needs the library preloaded (`shared_preload_libraries`), which
[Installation](/getting-started/installation/) sets up.

More on three of these settings:

- **`csr_janitor_database`.** With `*`, each database is served by a
  short-lived worker, started when its store needs a pass, so nothing stays
  connected and `DROP DATABASE` works. A list of names keeps one resident
  worker for each.
- **`csr_rebuild_min_entries`.** Besides a full delta, the janitor rebuilds a
  store whose pending changes reach both this many and the base's own size.
  A new database gets a base once it holds this many changes, and a growing
  one is rebuilt each time its changes reach what its base holds.
- **`delta_capacity` and memory.** Each entry takes 48 bytes of shared memory
  in each of `plexaridb.delta_max_dbs` slots, used or not: about 770 MB at
  the defaults. Each backend that reads the store also indexes the pending
  entries, at about 100 bytes each. Lower `delta_capacity`, or
  `delta_max_dbs`, on a small server.

## Projections for repeated algorithm runs

The graph store already serves the algorithms over the whole graph. A
[projection](/concepts/projections/) is a stored, frozen copy of a filtered
subgraph (some labels, some relationship types), built once and shared by
every session. It pays off when you run algorithms again and again on the
same part of the graph: the algorithm reads a smaller graph that does not
move under it. The [benchmarks](/performance/benchmarks/) build a Person and
KNOWS projection before PageRank, community detection and triangle count,
which also gives them the same subgraph as Neo4j's GDS projection.

The examples run on the [quickstart](/getting-started/quickstart/)'s graph:
<!-- examples: after getting-started/quickstart.md -->

```sql
SELECT pdb_projection_create(
  'persons_knows',
  '{"node_types": "Person", "edge_types": "KNOWS"}'::jsonb
);

-- name, node_count, edge_count, file_size_bytes, created_at
SELECT * FROM pdb_projection_list();
```

An algorithm that takes a projection's name in place of a node array reads
the projection:

```sql
SELECT count(DISTINCT community_id) AS communities
FROM pdb_leiden_communities('persons_knows', 1.0::real, 0.01::real, 10);

SELECT pdb_projection_drop('persons_knows');
```

The `pdb_mem_project_*` functions (`pdb_mem_project_pagerank`,
`pdb_mem_project_triangle_count`, `pdb_mem_project_wcc`,
`pdb_mem_project_dijkstra` and `pdb_mem_project_degree`, in the
[core reference](/reference/core/)) run their algorithm on a named
projection.

A projection does not follow writes: build it again with the same name to
refresh it. Its settings:

| Setting | Default | What it does |
|---|---|---|
| `plexaridb.projection_dir` | `plexaridb_projections` in the data directory | Where projection files are written; only a superuser sets it |
| `plexaridb.projection_max_file_mb` | 4096 | The largest projection file, in megabytes |
| `plexaridb.projection_slots` | 32 | Projections that can exist at once in the whole server, every database counted; read at server start |

## Extension settings worth knowing

Most defaults suit most workloads. These are the ones that change
performance or that a large graph can run into. Each can be set for a
session with `SET`, or for the server in `postgresql.conf`, unless it says
otherwise.

### Traversal limits

These are safety rails: a query that reaches one is refused, never answered
from part of the graph. On a large, dense graph a legitimate query can reach
one; raise it deliberately rather than removing it.

| Setting | Default | What it does |
|---|---|---|
| `plexaridb.cypher_max_expansion_depth` | 50 | Deepest variable-length path a query may walk |
| `plexaridb.cypher_max_frontier_size` | 100000 | Largest set of nodes one level of a variable-length walk may reach |
| `plexaridb.cypher_max_visited_nodes` | 500000 | Most nodes a variable-length walk may visit |
| `plexaridb.cypher_supernode_degree_cap` | 10000 | Most relationships per node the level search behind a shortest-path query reads; a level past it is refused. Raise it if a shortest-path query through a hub is refused. With `plexaridb.expand_csr_topology` off it also bounds the rows a hop's SQL statement returns, which is refused past the bound and never shortened |
| `plexaridb.cypher_dfs_spi_max_calls` | 50000 | Most per-node fetches a variable-length match makes when the graph store cannot serve it; past it the match is refused. If you reach it, rebuild the store rather than raising it |
| `plexaridb.cypher_query_timeout_ms` | 0 | A Cypher query's time limit in milliseconds; `0` leaves it to the server's |

### Memory a query may use

A Cypher query's intermediate results (rows it collects, sorts, groups or
walks) count against a memory budget, and a query past it fails with
"query memory usage ... exceeds the memory budget" instead of exhausting the
server. `SELECT pdb_memory_budget_mb();` shows the budget in effect.

| Setting | Default | What it does |
|---|---|---|
| `plexaridb.max_memory_mb` | 0 | The budget in megabytes; `0` derives it from the host's memory |
| `plexaridb.memory_safety_factor` | 0.75 | The share of the host's memory the derived budget takes; the derived budget is at least 512 MB |
| `plexaridb.respect_container_limits` | on | Derive the budget from the container's memory limit (cgroup v1 or v2) where there is one, rather than the host's |

### Plan caching

Each session compiles a Cypher query once and caches its plan, so a query
shape that repeats (as an application's do) skips compilation.

| Setting | Default | What it does |
|---|---|---|
| `plexaridb.cypher_plan_cache_size` | 32 | Plans cached per session; `0` turns the cache off |
| `plexaridb.cypher_plan_cache_max_mem_kb` | 8192 | Memory the plan cache may hold, in kB |
| `plexaridb.cypher_lit_normalize` | on | Treats literal values as parameters, so `name = 'Alice'` and `name = 'Bob'` share one plan |
| `plexaridb.expand_plan_cache_size` | 256 | Prepared statements cached per session for relationship expansion |

### Parallel community detection

`pdb_leiden_communities` runs its local-move phase on one thread unless
told otherwise; the benchmark sets four before its community-detection
query:

```sql
SET plexaridb.leiden_parallel_workers = 4;
```

### Finding slow queries

| Setting | Default | What it does |
|---|---|---|
| `plexaridb.slow_query_threshold_ms` | 0 | Logs each Cypher query slower than this many milliseconds; `0` is off |
| `plexaridb.enable_session_tracing` | off | Records every Cypher query and its time in `pdb_query_log` |
| `plexaridb.log_redact_parameters` | on | Replaces string and number literals in those logs |

### The optimizer switches

The `plexaridb.optimizer_*` and `plexaridb.opt_*` settings each turn one
optimization off (predicate, sort, `DISTINCT` and `LIMIT` pushdown, column
pruning, and others). All are on but one. They are for finding the cause of
a bad plan: turn one off to see whether it is the cause, then turn it back
on. Don't tune them otherwise.

The exception is `plexaridb.optimizer_vector_search`, off by default: it
answers `ORDER BY cosineSimilarity(...) LIMIT k` from the stored embeddings
rather than the property the query names. Turn it on only where every
node's property equals its stored embedding; see
[Vector search](/hybrid/vector-search/).

## PostgreSQL settings

The graph's rows are in the graph store's files, which the operating
system caches, not in PostgreSQL's buffer pool. `shared_buffers` caches
your own tables and their indexes (pgvector and full-text indexes among
them) and PostgreSQL's catalogs. So on a host that holds a large graph,
leave memory to the operating system's page cache for the store, rather
than giving it all to `shared_buffers`.

The [real SF100 benchmark](/performance/benchmarks/#real-ldbc-sf100--2026-10-04)
ran on a dedicated 251 GB host with:

```
shared_buffers = 64GB
effective_cache_size = 160GB
maintenance_work_mem = 8GB
work_mem = 64MB
```

These suit one dedicated host running one workload at a time; size each for
yours.

### `shared_buffers` and `effective_cache_size`

`shared_buffers` is PostgreSQL's buffer pool; about a quarter of memory is
the usual starting point, less where the graph is most of the data.
`effective_cache_size` allocates nothing: it tells the planner how much
memory is caching data in all, buffer pool and page cache together. Set it
to half to three quarters of memory. Projection files are cached the same
way as the store, outside `shared_buffers`.

### `work_mem`

`work_mem` is allocated per sort or hash operation, per connection, not
once per query or once per server. One query with several sorts and hash
joins can use it several times, and every concurrent connection does the
same. The worst case is roughly `work_mem × (operations per plan) ×
(concurrent queries)`, and PostgreSQL has no overall cap: past the machine's
memory, the kernel can end the whole server.

The default is `4MB`. Raise it deliberately: pick a value you can afford if a
few dozen connections each run a plan with several sorts at once, and watch
for temporary-file spills (`log_temp_files = 0`) first. For a few heavy
analytical sessions, set it per session with `SET work_mem` rather than for
the server.

### `maintenance_work_mem`

Speeds the index builds of a bulk load: pgvector's HNSW index, the GIN index
behind full-text search, and your own tables' indexes. A higher value is
safe here because few maintenance operations run at once.

### `huge_pages`

With a `shared_buffers` of several gigabytes, Linux huge pages
(`huge_pages = try`, with `vm.nr_hugepages` reserved in the kernel) reduce
the cost of addressing the buffer pool.

### `synchronous_commit` and the commit flush

A graph write is durable when its WAL is: a commit waits for the one WAL
flush `synchronous_commit` asks for and for nothing else of the graph's
(see [Backups](/operations/backups/)). For a single client sending one
small write a transaction, that flush is most of the write's time, and how
long it takes depends on the storage, not on PlexariDB. Measure it where the
WAL lives with PostgreSQL's `pg_test_fsync` before tuning anything else:
drives and controllers differ widely on small flushes. With several clients
PostgreSQL groups their commits into one flush, so the cost is shared.

Where a workload can afford to lose its last commits in a crash (an import
that can be run again, a stream that can be replayed), turn the wait off for
that work alone rather than for the server:

```sql
SET synchronous_commit = off;        -- this session
SET LOCAL synchronous_commit = off;  -- this transaction
```

The risk is the one PostgreSQL documents for tables, and no more: a crash
can lose the most recent commits, and the graph and the tables agree on
which were kept (`test/tap/t/036_store_flusher.pl` is the proving test).
Leave `fsync` on; turning it off risks corruption, not just the last
commits.

## A tuning order

1. Size PostgreSQL's memory for the host (`shared_buffers`, `work_mem`,
   `effective_cache_size`), leaving page cache for the graph store.
2. After a bulk load of your own, run `SELECT pdb_graph_store_build();`.
3. Build projections for the subgraphs your algorithms run on repeatedly.
4. Set `plexaridb.leiden_parallel_workers` if you run community detection
   on a multi-core host.
5. Turn on `plexaridb.slow_query_threshold_ms` and look at what is actually
   slow before changing anything else.
6. Raise a traversal limit only when a real query reaches it.

Function signatures for everything here are in the
[core reference](/reference/core/); for a first setup, start at
[Installation](/getting-started/installation/).
