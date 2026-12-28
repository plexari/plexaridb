---
title: Architecture
description: How PlexariDB runs a graph engine in-process inside PostgreSQL, how queries flow through it, and how its two extensions share one versioned C ABI.
sidebar:
  order: 1
---

PlexariDB is a PostgreSQL extension written in C — %%code.cSourceFiles%% source files compiled into a single `plexaridb.so` that loads into every backend via `shared_preload_libraries`. There is no separate graph server and no network hop between "the graph" and "the database."

Graph data lives in PostgreSQL tables, `pdb_nodes` and `pdb_edges`. PlexariDB's own table access method stores them in a compact graph store beside the database and writes them through the WAL (see [Graph data model](/concepts/graph-model/)). The Cypher engine, the %%code.algorithmsApprox%% graph algorithms, vector search and full-text search all run inside the same backend process that runs your SQL.

That one decision, in-process and under PostgreSQL's transactions, is what makes everything else possible:

- [One MVCC snapshot across graph, vector, and relational data](/concepts/snapshot-consistency/).
- Physical backups, PITR and replication working unmodified. A `pg_dump` carries the graph's nodes, relationships and named graphs, not yet every table the graph uses: see [Backups](/operations/backups/#logical-backups-pg_dump).
- Zero-migration adoption of [existing tables as graphs](/concepts/mapped-graph/).

## System overview

<svg viewBox="0 0 760 560" role="img" aria-label="PlexariDB system architecture: SQL and Bolt clients reach one engine running inside the PostgreSQL server" style="max-width: 720px; width: 100%; height: auto; font-family: var(--sl-font-system, ui-sans-serif, system-ui, sans-serif); display: block; margin: 1.5rem auto;">
  <defs>
    <marker id="arrow" viewBox="0 0 10 10" refX="8.5" refY="5" markerWidth="8" markerHeight="8" orient="auto-start-reverse">
      <path d="M 0 1.2 L 8.5 5 L 0 8.8 z" fill="var(--sl-color-gray-3)" />
    </marker>
  </defs>
  <!-- clients -->
  <rect x="40" y="12" width="300" height="58" rx="9" fill="var(--sl-color-gray-6)" stroke="var(--sl-color-gray-4)" stroke-width="1.5"/>
  <text x="190" y="37" text-anchor="middle" font-size="14.5" font-weight="600" fill="var(--sl-color-white)">PostgreSQL client</text>
  <text x="190" y="56" text-anchor="middle" font-size="12.5" fill="var(--sl-color-gray-2)">psql · ORM · anything libpq</text>
  <rect x="420" y="12" width="300" height="58" rx="9" fill="var(--sl-color-gray-6)" stroke="var(--sl-color-gray-4)" stroke-width="1.5"/>
  <text x="570" y="37" text-anchor="middle" font-size="14.5" font-weight="600" fill="var(--sl-color-white)">Neo4j driver app</text>
  <text x="570" y="56" text-anchor="middle" font-size="12.5" fill="var(--sl-color-gray-2)">Python · Java · JS · Go · …</text>
  <!-- bolt translator, centered between client row and server -->
  <rect x="435" y="106" width="270" height="56" rx="9" fill="var(--sl-color-accent-low)" stroke="var(--sl-color-accent)" stroke-width="1.5"/>
  <text x="570" y="130" text-anchor="middle" font-size="13.5" font-weight="600" fill="var(--sl-color-white)" font-family="var(--__sl-font-mono, ui-monospace, monospace)">plexaridb-bolt</text>
  <text x="570" y="149" text-anchor="middle" font-size="12.5" fill="var(--sl-color-gray-2)">PackStream ⇄ JSONB</text>
  <!-- paths -->
  <line x1="190" y1="70" x2="190" y2="226" stroke="var(--sl-color-gray-3)" stroke-width="1.75" marker-end="url(#arrow)"/>
  <text x="202" y="140" font-size="12.5" font-weight="600" fill="var(--sl-color-gray-2)">SQL</text>
  <line x1="570" y1="70" x2="570" y2="102" stroke="var(--sl-color-gray-3)" stroke-width="1.75" marker-end="url(#arrow)"/>
  <text x="582" y="92" font-size="12.5" font-weight="600" fill="var(--sl-color-gray-2)">Bolt · TCP 7687</text>
  <line x1="570" y1="162" x2="570" y2="226" stroke="var(--sl-color-gray-3)" stroke-width="1.75" marker-end="url(#arrow)"/>
  <text x="582" y="200" font-size="12.5" font-weight="600" fill="var(--sl-color-gray-2)">PostgreSQL wire</text>
  <!-- server -->
  <rect x="40" y="230" width="680" height="318" rx="11" fill="none" stroke="var(--sl-color-gray-4)" stroke-width="2"/>
  <text x="60" y="258" font-size="14.5" font-weight="700" fill="var(--sl-color-white)">PostgreSQL server</text>
  <!-- core extension -->
  <rect x="60" y="272" width="640" height="124" rx="9" fill="var(--sl-color-accent-low)" stroke="var(--sl-color-accent)" stroke-width="1.5"/>
  <text x="78" y="295" font-size="13.5" font-weight="700" fill="var(--sl-color-white)" font-family="var(--__sl-font-mono, ui-monospace, monospace)">plexaridb.so</text>
  <text x="682" y="295" text-anchor="end" font-size="12" fill="var(--sl-color-gray-2)">Apache 2.0</text>
  <text x="78" y="318" font-size="12.5" font-family="var(--__sl-font-mono, ui-monospace, monospace)" fill="var(--sl-color-white)">query/</text>
  <text x="172" y="318" font-size="12.5" fill="var(--sl-color-gray-2)">Cypher — lexer, parser, planner, executor, plan cache</text>
  <text x="78" y="340" font-size="12.5" font-family="var(--__sl-font-mono, ui-monospace, monospace)" fill="var(--sl-color-white)">engine/</text>
  <text x="172" y="340" font-size="12.5" fill="var(--sl-color-gray-2)">graph store and access method, algorithms, projections</text>
  <text x="78" y="362" font-size="12.5" font-family="var(--__sl-font-mono, ui-monospace, monospace)" fill="var(--sl-color-white)">protocol/</text>
  <text x="172" y="362" font-size="12.5" fill="var(--sl-color-gray-2)">Bolt, /health and /metrics</text>
  <text x="78" y="384" font-size="12.5" font-family="var(--__sl-font-mono, ui-monospace, monospace)" fill="var(--sl-color-white)">runtime/</text>
  <text x="172" y="384" font-size="12.5" fill="var(--sl-color-gray-2)">_PG_init, GUCs</text>
  <!-- ABI band: clear gap between core and the add-on, nothing overlaps -->
  <line x1="380" y1="396" x2="380" y2="428" stroke="var(--sl-color-gray-3)" stroke-width="1.5" stroke-dasharray="4 3"/>
  <text x="390" y="416" text-anchor="start" font-size="12" font-style="italic" fill="var(--sl-color-gray-2)">versioned C ABI</text>
  <!-- add-on extension -->
  <rect x="226" y="428" width="308" height="54" rx="9" fill="var(--sl-color-gray-6)" stroke="var(--sl-color-gray-4)" stroke-width="1.5"/>
  <text x="380" y="450" text-anchor="middle" font-size="13" font-weight="600" fill="var(--sl-color-white)" font-family="var(--__sl-font-mono, ui-monospace, monospace)">plexaridb_enterprise.so</text>
  <text x="380" y="469" text-anchor="middle" font-size="12" fill="var(--sl-color-gray-2)">separate license, on request</text>
  <!-- storage -->
  <rect x="60" y="498" width="640" height="34" rx="9" fill="var(--sl-color-gray-6)" stroke="var(--sl-color-gray-4)" stroke-width="1.5"/>
  <text x="380" y="520" text-anchor="middle" font-size="12.5" fill="var(--sl-color-gray-2)">PostgreSQL storage — shared buffers · WAL · MVCC · indexes</text>
</svg>

Two entry paths reach the same engine:

- **SQL** — every capability is a `pdb_*` SQL function (%%code.publicFunctions%% public functions in core). `pdb_cypher()` runs Cypher; algorithms like `pdb_pagerank()` are plain set-returning functions you can join against.
- **Bolt** — `plexaridb-bolt` is a standalone server process, written in Rust, that speaks the Neo4j wire protocol on port 7687. It translates PackStream to and from JSONB and executes over pooled PostgreSQL connections against the same backend functions. Existing Neo4j drivers connect unchanged. It negotiates Bolt 4.1, 4.3, 4.4 and 5.0 to 5.6. See [Bolt protocol](/protocols/bolt/).

## How a Cypher query executes

```sql
SELECT * FROM pdb_cypher(
  'MATCH (a:Person)-[r:KNOWS]->(b:Person) RETURN a.name AS from_name, b.name AS to_name'
);
```

1. **Lex and parse** (`src/query/cypher/`) — the C lexer and recursive-descent parser produce an AST. Syntax errors surface as ordinary PostgreSQL errors with position information.
2. **Plan** — the planner turns the AST into a pipeline of operators (`ScanNodes`, `Expand`, `Filter`, `Project`, `Aggregate`, ...). Label statistics, predicate pushdown, and `pdb_sql()` subquery inlining happen here. Plans are cached and keyed by query fingerprint; inspect cache behavior with `pdb_cypher_cache_stats()`.
3. **Execute** — where it can, an operator reads the graph store's adjacency directly; otherwise it runs SQL through SPI (PostgreSQL's Server Programming Interface) against `pdb_nodes` and `pdb_edges`. Either way the read answers for the statement's MVCC snapshot.
4. **Return** — results come back as `SETOF jsonb`, one document per row, keyed by your `RETURN` aliases.

You can see the plan without running it:

```sql
SELECT * FROM pdb_cypher_explain(
  'MATCH (p:Person) WHERE id(p) IN pdb_sql(''SELECT node_id FROM blocked'') RETURN p.name AS who'
);
--  ProduceResults
--    Project(who)
--      ScanNodes(p:Person [id-in-sql] [est-rows=2])
```

The `[id-in-sql]` annotation shows the SQL subquery was pushed down into the node scan itself — one PostgreSQL plan, not two engines glued together. The mechanics are covered in [Snapshot consistency](/concepts/snapshot-consistency/).

Because the graph is PostgreSQL tables read under PostgreSQL snapshots, what PostgreSQL gives you applies to the graph: ACID transactions, point-in-time recovery, streaming replication, row-level security, and SQL access to the [tables themselves](/concepts/graph-model/). One exception: a `TRUNCATE` of the graph's tables [is not undone by `ROLLBACK`](/reference/known-issues/#data-loss).

## Two extensions, one versioned C ABI

PlexariDB ships as two separately compiled extensions:

| Extension | License | Contents |
|---|---|---|
| `plexaridb` | Apache 2.0 | The whole engine: Cypher, Bolt, %%code.algorithmsApprox%% algorithms, vector + FTS integration, hybrid search, projections, Mapped Graph, `/health` and `/metrics` |
| `plexaridb_enterprise` | Separate license, on request | Compliance and multi-tenant additions; not in the public repository |

The enterprise extension, where installed, declares `requires = 'plexaridb'`, so it is created after the core.

The add-on is built from its own tree and consumes a deliberately tiny, versioned C ABI declared in `src/include/plexaridb_abi.h`:

- `PLEXARIDB_ABI_VERSION` is bumped on any breaking change to an existing symbol. A dependent extension is expected to compare the version it was compiled against with what the loaded `plexaridb.so` reports at `_PG_init` time and refuse to load on a mismatch, failing fast instead of crashing on a stale symbol.
- Adding a symbol is not a version bump; removing or changing one is.
- Core never depends on the add-on: the ABI today is one C function, `pdb_extension_abi_version()`, declared in `src/include/plexaridb_abi.h`, which the add-on calls at load time.

The Apache `plexaridb.so` builds and runs with the enterprise source entirely absent: this repository holds none of it. `scripts/check-license-boundary.sh` searches the core for the usual forms of a dependency on the add-on (an include of an enterprise header in the C source, one of its function-name prefixes in the SQL); it is a search, not a proof, and CI runs it on pushes and pull requests to main.

## What in-process buys you, concretely

- **No sync pipeline.** For graph data written natively (`CREATE`, `pdb_create_node`, Bolt), the graph *is* your data — no second store, and no consistency window between a relational write and graph visibility, because both are the same tables under one snapshot. See [Snapshot consistency](/concepts/snapshot-consistency/). [Mapped Graph](/concepts/mapped-graph/) registers existing tables instead: in topology mode the values are read from your tables and only the connections wait for a refresh; a graph registered as a copy is point-in-time until its refresh. <!-- pdb-claims-ok: scoped to native data and states the Mapped Graph exceptions explicitly -->
- **One operational surface.** Physical backups (pgBackRest, WAL-G) and replication treat PlexariDB as what it is: a Postgres database. Managed services (RDS, Cloud SQL and the like) cannot install it unless the provider adds it; see [Deployment](/operations/deployment/#managed-postgresql-rds-aurora-cloud-sql-azure).
- **Speed without a cache tier.** On real LDBC SNB SF100 data against Neo4j 5.26 Community on the same host, recorded %%bench.real_sf100.sql_date%%: %%bench.real_sf100.sql_geomean%% geometric-mean speedup on the SQL path and %%bench.real_sf100.bolt_geomean%% over Bolt, as a superuser; self-run and unaudited, reproducible with `bench/run_ldbc.sh`. Details, losses and methodology in [Benchmarks](/performance/benchmarks/).
- **Tested like a database.** %%tests.regressSuites%% pg_regress suites, %%tests.isolationSpecs%% isolation specs, %%tests.tapScripts%% TAP tests (crash recovery among them), %%tests.restTests%% health/metrics tests, and %%tests.boltTests%% Bolt-driver conformance tests run on PostgreSQL 16 before every change, and the main regress schedule builds and runs on PostgreSQL %%tests.pgRange%%.

## Next

- [Graph data model](/concepts/graph-model/) — the tables under the engine
- [Snapshot consistency](/concepts/snapshot-consistency/) — the property the architecture exists to provide
- [Quickstart](/getting-started/quickstart/) — run your first Cypher query
