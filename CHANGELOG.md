# Changelog

All notable changes to PlexariDB are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).
Each entry names the test that proves it.

## [Unreleased]

### Fixed

- **A restored uniqueness constraint refuses a duplicate whichever of the
  graph and the constraint was loaded first.**  A constraint that keeps its
  keys in `pdb_node_unique_keys` (every one on more than one property) had
  none for nodes restored before its row.  `pg_restore -j` can load them in
  that order, and a duplicate was then accepted until
  `pdb_graph_constraints_validate()` was run.  The nodes now get their keys
  as the constraint's row arrives.  Where two of them already share a value,
  a warning names the constraint; it is kept, but a new node may repeat a
  value of a node loaded before it until the duplicates are removed and
  `pdb_graph_constraints_validate()` is run.  A restore with triggers off
  (`--disable-triggers`, or `session_replication_role = replica`) builds no
  keys, as before, and needs that call.
  - **Test:** `test/tap/t/075_dump_manifest_roundtrip.pl`.
- **A numeric function over a property no longer raises on a string that
  is no number.**  `toInteger`, `toFloat`, `abs`, `ceil`, `floor`, `round` and
  `sign` in a `WHERE` could be run as a SQL cast inside the scan (in a
  `CALL` subquery, or a statement with many literals).  The cast raised
  where Cypher answers null, with the value in the message, and nothing
  made PostgreSQL test it after the terms that hide rows from a tenant.
  The Filter now evaluates these functions, on the rows the scan returns.
  - **Test:** `test/sql/plexaridb_cypher_hardening.sql`; rule:
    `scripts/check-pushed-casts.sh`.
- **A function predicate is decided by the Filter, never by the scan's SQL
  alone.**  In a `CALL` subquery, or a statement with many literals, a
  predicate such as `coalesce(n.v, 0) > 100` or `substring(n.v, 1.5) = 'x'`
  left the Filter and was written as nothing, so every row passed; so did
  `toUpper(n.v) =~ 'A.*'` in any `MATCH`.  Where the SQL was written it
  could differ from Cypher: `trim` left tabs and newlines in place, and
  `size` of a list was the length of its text.  The scan's SQL now only
  narrows the rows, for `toUpper`, `toLower`, `reverse`, `toString`,
  `left`, `right`, `substring` and `replace` over a string property
  compared with a string, and passes on every row whose property is
  present and not a string; the Filter evaluates every function predicate.  One visible
  change: `toString` of a list in a `WHERE` now raises its type error in
  every statement, where a pushed predicate used to skip the row.
  - **Test:** `test/sql/plexaridb_cypher_hardening.sql`, each shape in a
    `CALL` subquery and in a `MATCH` against the predicate's value in
    `RETURN`; rule: `scripts/check-pushed-casts.sh`.
- **`ORDER BY` an aggregate under a `LIMIT` above 2,147,483,647 returns
  every group.**  The limit was cast to an int for the aggregate's hint, so
  `LIMIT 4294967297` kept one group.
  - **Test:** `test/sql/plexaridb_cypher_hardening.sql`.
- **The mapped-graph guards read the catalogs under their own search
  path.**  They fire in the writer's session; a writer's path that put a
  schema of its own ahead of `pg_catalog` could supply the `=` the anchor
  check compares with.
  - **Test:** `test/sql/plexaridb_topology_writes.sql`.
- **`pdb_safe_cypher` fills only the template's own placeholders.**  It
  replaced placeholders in a loop over its own output, so a value holding
  `$2` was filled in again, outside its quotes, and `$1` matched the start
  of `$12`.  It now makes one pass over the template.
  - **Test:** `test/sql/plexaridb_cypher_hardening.sql`.
- **The images are built on PostgreSQL 16.16.**  The base-image digests in
  `docker/Dockerfile` named 16.11.  Each stage now refuses to build on a
  minor older than the file's `PG_MIN_MINOR`.
  - **Rule:** `scripts/check-image-pins.sh`; `scripts/ci/runtime-image-check.sh`
    builds and starts both production images.
- **A statement keeps nothing that a statement nested in it gives back.**
  Three reads of freed memory, each of which could stop the server: a plan
  the cache did not keep (the plan cache switched off, or its entry gone)
  ran on the planner's one variable table, which a subquery body's planning
  starts over for each row; a row-invariant operand in a `COLLECT`,
  `EXISTS` or `COUNT` subquery body was remembered from one outer row to
  the next after the row's memory was freed; and a multi-hop statement
  whose inlined `pdb_sql` text ran Cypher could have its kept plan pushed
  out of the cache by the inner statement while it was still running.
  - **Test:** `test/sql/plexaridb_cypher_subqueries.sql`, which fails on
    an assertion-enabled server without the fix
    (`bash scripts/ci/build-matrix.sh 16-cassert`); rule:
    `scripts/check-subquery-lifetimes.sh`.
- **A mapped graph's registrations, and the work done for it, belong to its
  owner.**  The registration tables are granted to every role that registers
  a graph, and three things did not hold a role to its own graphs.  A role
  could write the registrations of a graph another role owns; they are now
  written only with the owner's rights, under the graph's own name, with a
  source the writer may read and that source's own anchor, and a graph with
  an owner is renamed or deleted in `pdb_graphs` only with those rights.  A
  Cypher `CREATE` or `DELETE` on a topology graph synced the graph as the
  extension's owner; it now syncs as the graph's owner, like a refresh, and a
  key of a domain type is compared in the domain's base type.  And the
  PL/pgSQL trigger functions that read a statement's rows with their
  owner's rights could be attached to another table; each now runs only
  from the trigger the extension attaches it to.  The trigger functions
  written in C that read those rows themselves (the label-count
  maintainers among them) are not yet held to their table, and the node
  map and refresh state of a mapped graph are not yet held to its owner:
  keep `TRIGGER` on the extension's tables ungranted, and give the
  registration grants only to roles trusted with every mapped graph.
  - **Test:** `test/sql/plexaridb_mapped_graph.sql`,
    `test/sql/plexaridb_topology_writes.sql`,
    `test/sql/plexaridb_definer_functions.sql`; rule:
    `scripts/check-definer-functions.sh`.
- **Background workers, the installer and the audit trigger resolve names
  only in the extension's schema and the system catalogs.**  The store
  janitor, the store flusher and the WAL apply worker run as the bootstrap
  superuser and took the `search_path` a database's settings name;
  `install-remote.sh --update` ran its queries as a superuser under the same
  setting; and the audit trigger wrote to an unqualified `pdb_audit_log`,
  which, while the log did not exist, could resolve to a temporary table.
  Each worker now pins its path when it connects, the installer pins it for
  every statement, and the trigger names the log with its schema.
  - **Test:** `test/tap/t/060_wal_apply_drain.pl`,
    `test/tap/t/077_installer_update.pl`,
    `test/sql/plexaridb_cypher_hardening.sql`; rule:
    `scripts/check-worker-spi-qualified.sh`.
- **Functions and plans answer or refuse values at the ends of their
  types.**  Algorithm functions and Cypher expressions that were given a
  label, a count, a length or a month outside what they were written for
  could read or write memory that was not theirs.  They now compute on any
  value or raise an error:
  - modularity and the clustering comparisons (NMI, ARI) accept any integer
    as a community or cluster label, negative ones included;
  - **Breaking:** Leiden's `max_iterations` must be between 1 and 1000, and
    `pdb_link_prediction`'s `top_k` must not be negative; neither was
    checked before;
  - `substring()` with a length near the 64-bit limit, an `ORDER BY` under a
    `LIMIT` above 536,870,911, `label()` of a hand-built map,
    `duration.between()` of maps whose month is not 1 to 12 (now an error,
    month 0 included),
    a `CALL` of a function that returns `name`, a pattern comprehension over
    more paths than 64 bits count (now an error), a relationship type named
    twice in a pattern (it is one type: the fast paths counted its
    relationships twice), a `LIMIT` or `SKIP` above 2,147,483,647 (the
    `LIMIT` was refused as negative), `pdb_cypher_lint`, and
    `pdb_cypher_template_stats` after plans were evicted;
  - an aggregate over a pattern whose last node has no name, or over a hop
    of any type or of several types, answers as the plain path does;
  - `pdb_longest_path_dag` and `pdb_dag_levels` take parallel relationships
    as one, so `pdb_dag_levels` counts distinct predecessors and successors;
    `pdb_approx_betweenness` and `pdb_approx_closeness` pass over a
    relationship that leaves the named graph; the overlap and Dice
    coefficients answer for a node with no neighbours; and
    `pdb_core_periphery_quality` answers a fitness of 0, not -2, for a graph
    of fewer than two nodes.
  - **Test:** `test/sql/plexaridb_algorithms.sql`,
    `test/sql/plexaridb_algo_accuracy.sql` (against NetworkX and
    scikit-learn), `test/sql/plexaridb_cypher_hardening.sql`,
    `test/sql/plexaridb_count_pushdown.sql`.
- **The Bolt server gives a connection's place back however the connection
  ends.**  A connection that closed before it finished the handshake kept
  its place in its address's count of unauthenticated connections, so an
  address could come to be refused until the server restarted; a returned
  map shaped like a time with a malformed offset could end the connection's
  task without giving its place back either.  Both counts are now released
  when the connection's task ends, in any way.
  - **Test:** `drivers/python/tests/test_driver.py`
    (`test_a_connection_that_never_handshakes_gives_its_place_back`,
    `test_a_map_with_a_malformed_offset_comes_back_as_a_map`), and the
    server's unit tests (`make bolt-test`).
- **A store file `pg_rewind --source-server` copied half from one build and
  half from the next is refused, not read with wrong rows.**  The store's
  base, the fold segments and the projection files name their build at both
  ends.  A torn base raises an error; a torn fold segment is passed over and
  the journal read instead; a torn projection is not found.  A base or a
  fold segment written by 0.1.0 is still read, without this check, until the
  next build.  `backups.md`
  says how to avoid, check for and repair a torn base.
  - **Breaking:** a projection built by 0.1.0 is not found after the upgrade:
    create it again with `pdb_projection_create`.
  - **Test:** `test/tap/t/084_store_torn_base.pl`,
    `test/tap/t/085_torn_segment_projection.pl`.
- **A build after minor folds finds the journal it needs.**  With
  `plexaridb.segmented_store` on, a journal roll could delete journal the next
  build still reads, and that build then failed.  The journal is now kept
  from the base's position until the next build, which takes more disk
  between builds.
  - **Test:** `test/tap/t/085_torn_segment_projection.pl`.
- **A projection is on disk before it is published.**  Its file was renamed
  into place while the operating system was still writing it, so a power
  failure could leave a damaged projection that was then read.  With `fsync`
  on, a build now syncs the file first and waits for the disk, so it can take
  longer.
  - **Test:** `scripts/check-file-trailers.sh` holds the sync before the
    rename in the source; no test cuts the power.

- **A session that sat idle no longer writes to an old journal file.**  A
  session remembered which file of the graph store's journal was the newest.
  After several `TRUNCATE`s of a graph table with no write between them, or
  after a standby that had lost journal files was promoted, it could go on
  with the old file.  Relationships and nodes it then committed were read
  until the next restart and were missing from the graph afterwards.
  - **Test:** `test/tap/t/086_remembered_segment.pl`.

## [0.1.0] - 2026-12-17

The first public release: a PostgreSQL extension that adds Cypher and the Bolt
protocol and runs graph queries under the same MVCC snapshot as your SQL.
Open issues, each with a reproduction and a workaround:
[Known issues](docs/src/content/docs/reference/known-issues.md).

### Added

- **Cypher inside Postgres, under your SQL's snapshot.**  `pdb_cypher()` runs
  openCypher over the graph tables in the calling transaction: a Cypher read
  sees what the same transaction's SQL sees, and nothing another session has
  not committed.
  - **Test:** `test/isolation/specs/cypher_mvcc.spec`.
- **The Bolt protocol.**  Neo4j's drivers connect to a Bolt server that runs
  beside Postgres and executes through the same engine.  The server is
  written in Rust (`make bolt`); every statement it sends is a constant,
  with every client value bound.
  - **Test:** `drivers/python/tests/test_driver.py`, `check-bolt-sql-binding.sh`.
- **One install step.**  `CREATE EXTENSION plexaridb` installs the engine and
  its default modules; `scripts/load_runtime_modules.sh` loads the opt-in ones.
  - **Test:** `scripts/check-extension-inventory.sh` (what a fresh
    `CREATE EXTENSION` defines).
- **openCypher conformance**, measured against the openCypher TCK.
  - **Test:** `scripts/ci/tck-diff.sh` against `tck/baseline_pass.txt`; the
    dated report is `tck/reports/plexaridb_2026-11-21.json`.
- **Mapped graphs, in topology mode.**  A graph over your existing tables that
  reads their keys and joins without copying row values.  Cypher's writes go to the node's source
  row in your transaction: `SET` and `REMOVE` update it, `CREATE` inserts one and
  `DELETE` deletes one, and the graph follows a create or delete before the
  statement goes on.  They run as the table's owner and are checked against both
  the writer's and a definer's grants.  Relabelling nodes, `MERGE` and
  relationship writes are refused (write the tables).  Row security on a source
  table hides what it hides from the graph too: for a role a policy restricts,
  a hidden row's node is not counted or matched, and its relationships are gone.
  Cypher writes to a table under row security are refused; a restricted role
  not granted a source sees none of its nodes.  A query in one graph does not
  read the source tables of other graphs that share its labels, so a role needs
  `SELECT` only on its own graph's sources.
  - **Test:** `plexaridb_topology_default`, `plexaridb_topology_join`,
    `plexaridb_topology_key`, `plexaridb_topology_writes`,
    `plexaridb_topology_rls`, `test/isolation/specs/topology_write_conflict.spec`,
    `test/isolation/specs/topology_rls.spec`.
- **Hybrid search.**  `pdb_hybrid_search` combines graph, vector and full-text
  retrieval in one query; Cypher calls SQL with `pdb_sql(...)`.
  - **Test:** `plexaridb_hybrid_search`, `plexaridb_cypher_id_in_sql`.
- **Graph algorithms**, checked against NetworkX reference answers.
  - **Test:** `plexaridb_algo_accuracy`.
- **Tenant isolation by row security.**  `pdb_enable_rls()` puts PostgreSQL row
  policies on the graph tables.  For a role its policies restrict, label
  counts, many walk shapes and the whole-graph algorithms are answered from
  the graph store over only the nodes and relationships the policies admit,
  with the answers of their SQL forms.
  - **Test:** `plexaridb_tenant_isolation`, `plexaridb_rls_store`,
    `plexaridb_rls_store_walks`, `plexaridb_rls_store_algorithms`.
- **A crash-safe graph store.**  The topology lives in a store file journaled
  through PostgreSQL's WAL and recovered with it.
  - **Test:** `test/tap/t/018_store_recovery.pl`, `plexaridb_csr_wal`.
- **Neo4j import** from Neo4j's CSV export.
  - **Test:** `drivers/python/tests/test_neo4j_csv_import.py`.
- **PostgreSQL 15 to 18.**
  - **Test:** `scripts/ci/compile-matrix.sh` (every C file against each
    version's headers) and `scripts/ci/build-matrix.sh`.
- **A quick start that works on a fresh volume**: `docker compose up`, and the
  README's examples run as written.
  - **Test:** `test/readme/check_readme.py`.
- **Documentation whose examples run.**  Every SQL and Cypher example on the
  docs site runs on a fresh install as a reader pastes it, and every result a
  page shows is compared; the API reference documents every function an
  install defines; the site carries `llms.txt` and a Markdown copy of each
  page for AI agents.
  - **Test:** `test/docs/check_examples.py`, `scripts/check-reference-coverage.sh`,
    `scripts/ci/docs.sh`.
- **Write counters count as Neo4j's do.**  A created node reports its labels in
  `labels_added` and its properties in `properties_set`, a created relationship
  its properties; `SET n += map` and `SET n = map` count each key they write and
  each one they remove; `MERGE ... ON CREATE` / `ON MATCH` actions count as
  their clauses do.
  - **Test:** `plexaridb_cypher_mutation_stats`, every write form with the
    batched create paths on and off.
- **`CREATE DATABASE name IF NOT EXISTS`**, as in Neo4j 5, reports an existing
  database instead of failing; without the clause an existing name fails with
  "database already exists".
  - **Test:** `plexaridb_cypher_database`.
- **`pdb_semantic_expand` returns each row's `path`**, the node ids from the
  seed, and an expansion reaching more nodes than its visited table holds stops
  admitting new ones rather than running on.
  - **Test:** `plexaridb_semantic_expand` (section 7).

### Benchmarks

A self-run LDBC SNB-derived workload at SF100 against Neo4j 5.26 Community on
one host.  The record is
`bench/comparisons/ldbc_real_sf100_comparison.json`; the per-query tables, the losses and the conditions are on the
[benchmarks page](docs/src/content/docs/performance/benchmarks.md).  These are
not official LDBC Benchmark Results.

### Known limits

- Managed Postgres services run only the extensions on their approved lists,
  so they cannot run PlexariDB today; it runs on self-managed Postgres.
  The Kubernetes manifests and Helm chart are not deployed by any test,
  and no PostgreSQL operator is tested.
- The measured figures are superuser reads.  Under row security the reads the
  graph store does not answer take the row path.
- Backups, high availability and point-in-time recovery stay with Postgres's
  own tools.
