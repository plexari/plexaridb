---
title: Glossary
description: The words PlexariDB's source comments use for the graph store and the Cypher executor, each defined once, so a contributor who knows PostgreSQL and Cypher can read the code.
---

PlexariDB's source comments assume you know PostgreSQL and Cypher. These are the words
that are specific to PlexariDB. A comment uses one of them as defined here, or says what
it means in plain words. `docs/COMMENT_STYLE.md` in the repository has the rest of
the rules.

## Storage

**Graph store** (or **the store**). PlexariDB's storage for the graph, kept as files
under `$PGDATA/pdb_csr` beside the database and mapped into each backend's memory. The
tables `pdb_nodes`, `pdb_edges_topology` and `pdb_edge_payload` keep their rows there,
through the table access method `pdb_graph_am`. [The graph store](/operations/graph-store/)
describes it for operators.

**CSR** (compressed sparse row). The layout the store keeps adjacency in: every node's
neighbors sit together in one array, so reading a node's neighbors is one lookup and
one contiguous read.

**Base**. The store file written by the last build. Every snapshot sees all of its
rows.

**Run**. One node's neighbors in the base: a contiguous slice of the neighbor array,
with each neighbor's edge type, edge id and direction beside it.

**Delta**. The changes committed since the base was built, held in shared memory until
the next build moves them into a new base. A reader judges each delta row against its
own snapshot, so the delta is how a statement sees writes the base doesn't hold yet.
The delta has a fixed capacity (`plexaridb.delta_capacity`).

**View** (or **delta view**). A reader's picture of the store under one snapshot: the
base, plus the delta rows that snapshot sees, minus the rows it sees deleted. Code that
must answer exactly what SQL would answer reads through a view.

**Touched node**. A node that the delta may change, so its run in the base alone may
be out of date. The touched set can name more nodes than the delta changes, never
fewer. Code that reads base runs directly checks the touched set first and reads a
touched node through the view.

**Journal**. The delta's durable copy: files beside the base that record each change
with its transaction id. Crash recovery and point-in-time recovery replay the journal
after the position the base was built from, and a standby receives the same entries
through WAL.

**Build** (or **rebuild**). Writing a new base from the old base and the delta.
`pdb_graph_store_build()` runs one now, and the **janitor**, a background worker,
runs one after writes. A build moves a change into the base only when every snapshot
already sees it.

**Staged** and **published** changes. A transaction's own writes to the store wait
in its backend, staged, where only it sees them. At commit they are published: copied
into the shared delta and the journal, where every later snapshot can see them. A
build also publishes: it renames the new base into place.

**Fold**, **minor fold** and **fold segment**. A minor fold
(`pdb_graph_store_minor_fold()`, under `plexaridb.segmented_store`) moves the leading
run of delta changes every snapshot already sees into a fold segment: a small file
beside the base that readers merge with it. The next build folds the segments into the
new base. A reader that cannot merge segments refuses while any are mapped.

**Hot property** and **typed node column**. Two ways a build keeps property values in
the base, so a filter or sort reads them there instead of from each row. A hot property
(`pdb_store_register_hot_property`, or `pdb_store_register_hot_edge_property` for
edges) is a (key, type) pair whose values the build captures as 64-bit integers; a read
uses them only while no committed write has changed that property since the build. A
typed node column (`pdb_store_register_node_column`, or `CREATE INDEX` on a property)
is a column over one node type, of integers, strings or dictionary codes. A column is
**clean** when the build met only exact values of its kind, so the column alone can
answer a predicate. A node is **covered** when every property it has is in such
columns: the base then assembles its properties from the columns and keeps no other
record of them.

**Node epoch**. A count of the commits that changed the node set: which node ids exist,
with which type and labels. A reader uses the base's list of nodes and their labels
only while the epoch is where it was when the base was built; after such a commit it
refuses, or reads the nodes some other way, until the next build.

**Heap topology**. A `pdb_edges_topology` that PostgreSQL keeps as an ordinary heap
table rather than in the store. The extension always creates the table in the store,
where the store is the only copy of the edges. Code that asks
`graph_store_topology_is_heap()` keeps a second path for a heap table, where the store
is a copy built for reading and recent edges are read from the heap.

**Count store**. The views `pdb_label_counts` and `pdb_triple_counts`: how many nodes
carry each label, and how many edges join each (source label, relationship type,
target label). Statement triggers record each write's change, and a reader sees the
counts its snapshot sees. The Cypher executor reads them for counts and for which
labels a relationship type connects.

**Topology graph**. A graph registered over your own tables in
[topology mode](/concepts/topology-mode/): the store keeps the connections, and
property values are read from your tables.

**Delta slot**. The block of shared memory that holds one database's delta. The
server reserves `plexaridb.delta_max_dbs` of them at startup; a database takes one on
its first use of the store and holds it until the database is dropped or the server
restarts.

**Store mode**. The store running as the only copy of the graph, with
`plexaridb.csr_wal_enabled` on (the default): each write reaches the journal and WAL,
which is what makes it durable. With the setting off, the table access method refuses
every write.

**Pin**. A transaction keeps the base it first mapped until it ends, so another
session's build can't change what it reads twice. The pin is per backend.

**Mapped graph**. A graph registered over PostgreSQL tables you already have
([Mapped Graph](/concepts/mapped-graph/)). A **copy** copies the rows' values into
the graph and shows the source as of its last refresh; a topology graph (below)
copies only the connections.

**Snapshot graph** (`plexaridb.snapshot_graph`, on by default). How a whole-graph
algorithm such as PageRank reads the store after writes: the base with the changes
the caller's snapshot sees laid over it, the same rows a table scan reads. Off, those
algorithms take their SQL path until the next build.

## Query execution

**Expand**. The Cypher plan operator that follows relationships from a set of bound
nodes to their neighbors. **VarExpand** follows a variable-length relationship
(`-[:KNOWS*1..3]->`).

**SQL path** (or **fallback**). How every Cypher statement can run: the executor
writes SQL against the graph tables and runs it through SPI. It handles every query
shape, and it's the reference the faster paths must match.

**General executor**. The Cypher plan's own operators, which build each row in C (an
Expand reads neighbors, an Aggregate groups rows) without a fast path's shortcut. A
fast path that declines usually hands its step back to the general executor, which may
in turn run SQL.

**Stub** (or **late materialization**). A node value that holds only what the rest of
the plan reads, usually its id, labels and the sort keys, and not its other properties.
A plan sorts and limits stubs and fills in the full nodes only for the rows it returns.

**Fast path**. A way to answer one query shape without the SQL path, usually by
reading the store directly. Each fast path has a `plexaridb.*` setting that switches
it off, and the gate's differential test checks that every fast path returns the
same rows as the SQL path.

**Tier**. One of the ordered strategies an operator tries for one step, cheapest
first: for example, an Expand tries the base runs, then a view, then the SQL path. A
comment that means a part of the store names it (base, delta, journal) and doesn't
call it a tier.

**Decline**. What a fast path or tier does when it can't answer a request exactly: it
returns without a result (usually `NULL` or `false`), and the caller tries the next
tier. A decline is never an error and never a partial answer.

**GAI** (graph adjacency index). The index access method `pdb_graph_idx`, which
answers lookups on the graph tables from the store. Statistics named `gai`, such as
`pdb_gai_stats()`, count how often Expand read neighbors from the store this way.

**Anchor**. The node a pattern starts from, bound by its id or by a selective
predicate, from which the plan walks outward. Planning a path from its anchored end
instead of its first node is **path inversion**.

**Trail**. The relationships a row has already bound. A Cypher MATCH never binds one
relationship twice, so a walk checks each new relationship against the row's trail.

**Multi-hop collapse**. Running a chain of Expands as one SQL statement that joins
one edge table per hop, instead of one statement per hop.

**Native chain execution** (`plexaridb.exec_native_chain`). A fast path that walks a
whole chain of Expands hop by hop in C over the store's runs, without SQL, when every
predicate along the chain can be checked against the store.

**Frontier fusion**. A native chain that starts below a VarExpand takes that
VarExpand's reached nodes (its frontier) directly as ids, instead of building a row
for each and reading the ids back.

**Hot id probe** (`plexaridb.scan_hot_id_probe`). Resolving `{id: N}` on a label from
a registered clean typed column of `id` values, instead of the GIN index on the
properties document.

**Literal normalization** (`plexaridb.cypher_lit_normalize`, on by default). Before
the plan cache looks a query up, the planner replaces literal property values with
parameters, so two queries that differ only in those values share one cached plan.

**Scope**. What one Cypher statement may see: the current graph (or a `USE` graph),
`plexaridb.tenant_id`, the allowed labels and edge types, and row-security
predicates. An edge is in scope only when both of its endpoints are.

## Testing

**Gate**. `./docker-dev.sh check`: the static checks, the build and every test suite,
run before a change is called done.

**Fast-path differential**. A gate step that runs generated Cypher twice, at the
defaults and with every fast path's setting at its fallback, and fails when the rows
differ. `test/fastpath/switches.txt` names each setting and its fallback.
