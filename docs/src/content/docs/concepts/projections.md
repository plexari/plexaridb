---
title: Projections
description: Named, frozen snapshots of a filtered subgraph (some labels, some relationship types), built once and reused by algorithm runs from any session.
sidebar:
  order: 6
---

The [graph store](/operations/graph-store/) already holds the whole graph as an adjacency structure (CSR, compressed sparse row) that Cypher and the algorithms read without SQL, and it follows writes. A **projection** is different: a named, frozen copy of a *filtered subgraph* (some labels, some relationship types), built once and reused by algorithm calls from any session. Use one when you run algorithms again and again on the same part of the graph and want a smaller graph that does not move under them.

## Building and using a projection

The examples on this page run on the small graph the [quickstart](/getting-started/quickstart/) builds: four `Person` nodes and four `KNOWS` relationships.
<!-- examples: after getting-started/quickstart.md -->

`pdb_projection_create(name, config)` reads the nodes and relationships of the current graph that match the config and writes the projection. It returns the node count, and rebuilds the projection if the name exists:

```sql
SELECT pdb_projection_create('social',
       '{"node_types":"Person","edge_types":"KNOWS"}'::jsonb) AS node_count;

SELECT name, node_count, edge_count FROM pdb_projection_list();
--   name   | node_count | edge_count
-- ---------+------------+------------
--  social  |          4 |          4
```

The algorithms that read a projection take its name and are named `pdb_mem_project_*`. PageRank with damping 0.85, at most 20 iterations, stopping when scores move less than 0.0001; connected components; and the shortest path from Alice to Dave over outgoing relationships:

```sql
SELECT * FROM pdb_mem_project_pagerank('social', 0.85, 20, 0.0001);
SELECT * FROM pdb_mem_project_wcc('social');
SELECT * FROM pdb_mem_project_dijkstra('social',
       (SELECT node_id FROM pdb_nodes WHERE properties->>'name' = 'Alice'),
       (SELECT node_id FROM pdb_nodes WHERE properties->>'name' = 'Dave'), 'out');
```

Drop a projection when it is no longer needed:

```sql
SELECT pdb_projection_drop('social');   -- true if it existed
```

`pdb_mem_project(name, config)` is another name for `pdb_projection_create`; both build the same projection.

## Freshness

A projection is a **point-in-time snapshot**: writes after the build do not reach it. To refresh it, call `pdb_projection_create` again with the same name. A rebuild replaces it atomically: a session already reading the old one keeps reading it until its transaction ends, and the next lookup gets the new one.

## Who can see a projection

A projection belongs to the role that built it, and a name means the caller's own projection.

- To any other role, a member of the creator or a superuser included, the name does not exist (`projection '...' not found`).
- That role's own projection of the same name is a different one.
- To read another role's projection, act as that role (`SET ROLE`).

For maintenance, a superuser's `pdb_mem_project_list()` shows every role's projections, and `pdb_projection_reclaim_orphaned_slots()` (withheld from PUBLIC) frees any role's orphaned slots.

## Limits and disk

- A role holds at most `plexaridb.projection_slots_per_role` (default 8) projections. Past that, a build is refused before it reads anything; the role drops one of its own to build another. A superuser is not limited.
- The server holds `plexaridb.projection_slots` slots in all, one pool for every database and role. When they are full, a build evicts the builder's own least recently used projection, never another role's.
- A dropped database or role gives its slots back, and its projection files are removed, when the `DROP` commits. A build that finds the pool full first frees the slots of databases and roles that no longer exist.
- A projection file records the database and the creating role it was built for. A database or role that later gets the same OID never reads it. A command that rewrites the database's or the role's catalog row retires the projections built before it, which must then be built again: `ALTER DATABASE` with `RENAME`, `OWNER TO` or a connection option, and `ALTER ROLE` with a role attribute or a password. `ALTER DATABASE ... SET` and `ALTER ROLE ... SET` do not.
- Each projection is a file under `plexaridb.projection_dir` (default `plexaridb_projections` in the data directory), at most `plexaridb.projection_max_file_mb` (default 4096) megabytes.
- The build allocates every block of the file (`posix_fallocate`) before writing through its mapping, so a full volume is an error rather than a crashed backend. On a copy-on-write filesystem (btrfs, ZFS) an allocated block can still need space when written, and a full volume can still end the backend with SIGBUS; put `plexaridb.projection_dir` on a filesystem that writes in place (ext4, XFS), or keep space free.
- Projections need the library preloaded (`shared_preload_libraries`).

## Property-filter views

A filter view narrows the graph by a JSONB predicate without building anything: it wraps the graph store (or a projection) and filters as it reads. The examples filter the graph store, so it must be built; until it is, these calls return `-1` rather than a count:

```sql
SELECT pdb_graph_store_build();   -- load the default view the filter wraps

-- All Person nodes
SELECT pdb_graphview_filter_node_count('{"node":{"label":"Person"}}'::jsonb);

-- Person nodes in Berlin
SELECT pdb_graphview_filter_node_count(
  '{"node":{"and":[{"label":"Person"},
                   {"property":"city","op":"=","value":"Berlin"}]}}'::jsonb);

-- Alice's neighbours over KNOWS relationships only
SELECT pdb_graphview_filter_neighbor_count(
  '{"edge":{"edge_type":"KNOWS"}}'::jsonb,
  (SELECT node_id FROM pdb_nodes WHERE properties->>'name' = 'Alice'));
```

The predicate grammar:

```
config:    {"node": <pred>, "edge": <pred>}        (either side optional; {} = pass-through)
leaf:      {"label": "<label>"}
           {"edge_type": "<type>"}
           {"property": "<name>", "op": "=|!=|<|<=|>|>=|in", "value": <v>}
compound:  {"and": [<pred>, ...]}  {"or": [<pred>, ...]}  {"not": <pred>}
```

A node the predicate leaves out contributes no neighbours either: a filter cuts the graph, not just the result list. A malformed predicate (a `property` leaf without an `op`, say) raises an error rather than matching nothing.

## How the pieces relate

- **`pdb_graph_store_build()`** builds the graph store's base, the CSR that Cypher's `Expand` and whole-graph algorithm calls use automatically. The janitor rebuilds it behind writes. In the meantime, writes since the last build are read from the store's delta. A graph [registered from your tables](/concepts/mapped-graph/) lives in the same store.
- **`pdb_projection_create()`** builds *named, filtered* CSRs for repeated targeted work.
- **`pdb_graph_project(name, config)`** is the Neo4j GDS-compatibility wrapper (`gds.graph.project` analog). It creates *table-backed* projections (`pdb_proj_<name>_nodes`/`_edges`) rather than CSR files, and exists for [migration ergonomics](/getting-started/neo4j-migration/); prefer `pdb_projection_create` for performance work.

All projection reads remain subject to the build-time snapshot, while property-filter views over the default view reflect live data — pick the combination that matches your freshness needs, and see [Performance tuning](/performance/tuning/) for when each pays off.

## How projections work inside

This section is for contributors and the curious; nothing above depends on it.

### The file

Each projection is one file, mode 0600: `<projection_dir>/plexaridb_projection_<dboid>_<creator oid>_<name>.bin`, mmap-able by any backend of that database. `projection_dir` defaults to `plexaridb_projections` under the data directory. The header names the creator and holds an id drawn at random for the build, which the file's last bytes repeat, so a copy put together from two builds is refused. The format holds:

- **Forward CSR** — offsets + neighbor arrays for out-edges,
- **Reverse CSR** — the same for in-edges, so reverse expansion and algorithms that need in-degree (PageRank, HITS) don't pay a transpose at runtime,
- **Edge weights** — co-located with adjacency for weighted algorithms,
- **A dense index** — node ids are mapped to a contiguous `[0, n)` range, so per-node algorithm state is a flat array rather than a hash table.

### Atomic rebuild

Rebuilds never leave a torn file and never block readers. The builder writes a temporary file, syncs it to disk (unless `fsync` is off), and `rename(2)`s it over the live path. A crash of the operating system then leaves the old file (none, for a first build) or the new one, whole. Readers that already mapped the old file keep reading their consistent snapshot until they next resolve the name; new resolutions get the new file. No barriers, no quiesce.

A running statement may hold pointers into a mapping. So when a transaction took a CSR handle into a mapping and the backend then replaces it, the old mapping stays mapped until the transaction ends. A transaction holds at most 16 such mappings, totalling at most four times `plexaridb.projection_max_file_mb`. Past that:

- the read is an error;
- a build or drop of the name in that transaction is also an error, refused before it publishes or acts.

### The shared-memory registry and generation counters

Cross-backend coordination uses a small shared-memory registry, sized by the GUC `plexaridb.projection_slots`. Each named projection occupies a slot carrying a **generation counter**:

1. A backend resolving a projection caches `(slot pointer, generation, mmap)` locally.
2. Every subsequent lookup re-reads the slot's generation — one atomic load, no syscall, no lock on the hot path.
3. A rebuild or drop bumps the generation. Any backend whose cached generation mismatches re-resolves through the registry (shared lock) and remaps.

The result: hot-path reads are zero-syscall, and a rebuild on one connection invalidates every other backend's cache without messaging or polling files. `pdb_projection_reclaim_orphaned_slots()` frees this database's registry slots whose backing files have disappeared (returns the number reclaimed), and removes temporary files a killed build left; the CSR janitor runs it in its database on its reclaim cadence.

A role holds at most `plexaridb.projection_slots_per_role` (default 8) of the slots, and a full pool evicts only the builder's own least recently used projection of the same database. A build checks both before its scan, so a refused build costs no work. After a restart the slots are empty and the files remain: a reader re-adopts its file into a free slot, and with the pool full it reads the file without a slot -- it never evicts -- keeping the mapping while the file is unchanged.

### GraphView: one algorithm, any backing store

Internally, every algorithm walks an abstract **GraphView** — an opaque handle plus a vtable (`get_neighbors`, `get_typed_neighbors`, `node_count`, ...). Three view types implement it:

| View | Backed by | Use |
|---|---|---|
| **Default** | The per-graph CSR built by `pdb_graph_store_build()`, plus a shared-memory delta buffer for recent mutations | Whole-graph algorithm runs on the current graph |
| **Projection** | A named disk-backed CSR file from the store above | Repeated work on a stable, filtered subgraph |
| **Property-filter** | Any other view + a JSONB predicate | Ad-hoc subgraph without building anything |

Because algorithms only see the vtable, a single implementation of PageRank (or any of the %%code.algorithmsApprox%% algorithms) runs on all three. Views compose: a property filter can wrap a projection. The cost is one predicted indirect call per neighbor lookup — under a percent in steady state.

## Next

- [Architecture](/concepts/architecture/) — where the CSR engine sits in the query path
- [Graph data model](/concepts/graph-model/) — the tables the store holds
- [Benchmarks](/performance/benchmarks/) — what CSR fast paths do to algorithm latency
