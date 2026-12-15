# Changelog

All notable changes to PlexariDB are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).
Each entry names the test that proves it.

## [Unreleased]

### Removed

- **C entry points no query reached.**  Nine C functions shared a SQL name that a plpgsql or SQL
  definition owned, so only that definition ever ran: `pdb_drop_cypher_function`,
  `pdb_list_cypher_functions`, `pdb_error_codes`, `pdb_estimate_node_count`,
  `pdb_estimate_edge_count`, `pdb_slow_query_log`, `pdb_slow_query_clear`,
  `pdb_vector_similarity` and `pdb_wcc_state`.  The SQL definitions stay, unchanged in what
  they answer; the C copies are gone (the slow-query pair read columns the log table does not
  have, `pdb_vector_similarity` returned a single-precision value where SQL declares double,
  and a C `pdb_wcc_state` had been replaced for corrupting plpgsql's plan cache).  Four entry
  points no SQL declared (`pdb_stats`, with the per-session counters it read, and three test
  stubs) are gone too.  `pdb_estimate_node_count` and `pdb_estimate_edge_count` are each one
  definition with an optional label or type, not two overloads.
  - **Test:** `plexaridb_estimate_count` (a NULL label or type counts everything, and each
    name has one definition); `check-c-entry-shadowing.sh`, which now also fails on a C entry
    point no LANGUAGE C declaration names, and has no baseline.
- `pdb_federated_query` no longer falls back to dblink and curl when the
  http extension is missing.  The fallback ran the request through
  `COPY ... TO PROGRAM` on a dblink connection, so the shell command ran
  under the role that connection named, and wrote a shared file in
  `/tmp`.  Without the http extension the function now refuses and names
  the extension to install.

- **`pdb_adaptive_graph_auto_register_c`, both forms.**  It registered nothing: every table was skipped as renamed, and every foreign key as belonging to no graph.  `pdb_adaptive_graph_auto_register(graph, schemas)` registers the same schema.  The three-argument form's `bulk_load` (drop four tables' secondary indexes, rebuild them after) went with it.
  - **Breaking:** call `pdb_mapped_graph_auto_register(graph, schemas)` in place of
    `pdb_adaptive_graph_auto_register_c`.

- **The partial-index sort paths and `pdb_topdown_index_sorts()`.**  A labeled scan's and a
  hop's `ORDER BY ... LIMIT` looked for a partial expression index on `pdb_nodes` to walk in
  order, but `pdb_nodes` is on the graph access method, which builds no B-tree and no
  expression index, so no such index can exist and the paths never ran; the counter that
  recorded them was always 0.  `plexaridb.scan_topk_index` stays: it now gates only the
  store's value-sorted pairs for a scan.
  - **Test:** `plexaridb_cypher_top_down_sort_limit` and `plexaridb_cypher_expand_cache` (the
    index builds are refused and the answers are unchanged); `check-fastpath-manifest.sh`.
  - **Breaking:** `pdb_topdown_index_sorts()` is gone; it reported a counter that was always 0.

- **C code nothing called, and the branches for PostgreSQL 14.**  The engine's `pdb_get_node`,
  `pdb_get_edge` and `pdb_traverse` (no SQL declared them; `pdb_traverse` returned nothing),
  with the `traversals_executed` counter it kept; `parallel_graph_ops.c` (undeclared parallel
  traversals and a second Leiden copy); `pdb_simd_status`; the unused binary `graph_node`,
  `graph_edge` and `graph_vector` type code (`graph_types.c`) and the adjacency and traversal
  structs; an unused k-way split in Leiden.  The build refuses PostgreSQL below 15, so every
  `PG_VERSION_NUM` branch for 14 is gone, and `scripts/check-pg-version-branches.sh` (with
  teeth) fails on a new one.
  - **Test:** the compile matrix (PostgreSQL 15-18) builds every file.

- **`pdb_reverse_edges()`, `pdb_inbound_edges()` and the `pdb_reverse_edges` table.**
  `pdb_reverse_edges()` inserted a reversed copy of every edge of every graph, with no scope
  and no check for an edge already there; `pdb_inbound_edges()` read a table nothing filled.
  Inbound edges are `MATCH (n)<-[r]-(m)`.
  - **Test:** `plexaridb_path_traversal` (the functions and the table are absent).
  - **Breaking:** `pdb_reverse_edges()` and the `pdb_reverse_edges` table are gone; read
    inbound edges with `MATCH (n)<-[r]-(m)`.

- **The C Bolt server, and Kerberos with it.**  `plexaridb-bolt` is now the Rust server in
  `bolt/` (see Changed).  GSSAPI/Kerberos login (`--gssapi-keytab`, `--gssapi-role-map`) is not
  carried over: basic (API key) and bearer (JWT) logins and TLS client certificates remain.
  `--tls-ciphers` (`BOLT_TLS_CIPHERS`) now stops the server at start: the TLS library's fixed
  AEAD suites are not configurable.  The C server's own build targets go with it
  (`bolt-sanitizer`, `bolt-tsan`, `packstream-fuzz`, `jwt-fuzz` and their libFuzzer forms);
  `make bolt-test` runs the decoders against generated input instead.
  - **Test:** `drivers/python/tests/test_bolt_auth.py` (each login scheme over Bolt 4.4, 5.0 and
    5.4; `test_the_server_refuses_to_start` for `--tls-ciphers`); `make bolt-test`.
- **The PostGIS node functions and `pdb_dangling_edge_check()`.**  `pdb_node_set_location`,
  `pdb_node_set_geometry`, `pdb_spatial_search`, `pdb_spatial_nearest` (both forms),
  `pdb_spatial_index_drop`, `pdb_spatial_index_info` and `pdb_has_postgis` needed a
  geometry column on `pdb_nodes`, which the graph access method cannot hold
  (`pdb_postgis_setup` refuses it), so none could do its job.  `pdb_dangling_edge_check`
  reported damage from before the edge endpoint checks, which nothing installed can hold.
  Keep coordinates as node properties, or use Cypher's `point()` functions.
  - **Test:** `check-extension-function-uses.sh` (no schema-layer function without a
    caller or test); `plexaridb_role_reads_sweep`.
  - **Breaking:** `pdb_node_set_location`, `pdb_node_set_geometry`, `pdb_spatial_search`,
    `pdb_spatial_nearest`, `pdb_spatial_index_drop`, `pdb_spatial_index_info`,
    `pdb_has_postgis` and `pdb_dangling_edge_check` are gone; keep coordinates as node
    properties.
- **Ten settings that did nothing, two adaptive-graph functions, and the bulk loader's
  index flag.**  `plexaridb.enabled`, `simd_acceleration`, `max_nodes`,
  `max_vector_dimensions`, `batch_threshold`, `density_threshold`, `memory_multiplier` and
  `max_node_id_limit` were read by nothing; `performance_profile` only scaled a log line's
  threshold, and `max_cpu_cores` fed one internal heuristic and capped no thread.
  `pdb_adaptive_graph_materialize` was `pdb_graph_store_build()` under another name, and
  `pdb_adaptive_graph_drop_materialization` changed nothing.  `pdb_graph_bulk_load`'s
  `unsafe_no_indexes` dropped no index: none is marked for it under the graph access method,
  so `sql/indexes.toml` loses its `bulk_load_drop` field and the loader takes five arguments.
  - **Test:** `check-settings-read.sh` (every registered setting is read); `plexaridb_adaptive_graph`
    (the retired functions); `plexaridb_graph_bulk_load` §6 (the loader's arguments).
  - **Breaking:** remove `plexaridb.enabled`, `simd_acceleration`, `max_nodes`,
    `max_vector_dimensions`, `batch_threshold`, `density_threshold`, `memory_multiplier`,
    `max_node_id_limit`, `performance_profile` and `max_cpu_cores` from configuration (an
    unknown `plexaridb.` setting in postgresql.conf draws a warning); drop the
    `unsafe_no_indexes` argument from calls to `pdb_graph_bulk_load`; call
    `pdb_graph_store_build()` in place of `pdb_adaptive_graph_materialize`, and drop calls to
    `pdb_adaptive_graph_drop_materialization`.

### Changed

- **The projection pool's setting is `plexaridb.projection_slots`.**  It sizes one pool of
  projection slots for the whole server, every database and role sharing it, so the old
  name `plexaridb.projection_max_per_db` no longer described it.  A dropped database's or
  role's slots and files are given back at the commit of its drop.
  - **Test:** `plexaridb_projection_store`; `test/tap/t/065_projection_slots_drop.pl` (a
    dropped database's and role's slots and files given back).
  - **Breaking:** rename `plexaridb.projection_max_per_db` to `plexaridb.projection_slots`
    in configuration.

- **Adaptive graph is now mapped graph.**  A graph registered over PostgreSQL tables you
  already have maps them: tables to node labels, foreign keys to relationship types.  The
  name says so everywhere: `pdb_adaptive_graph_*` functions are `pdb_mapped_graph_*`, the
  catalog tables are `pdb_mapped_graph_mappings`, `pdb_mapped_node_map` and
  `pdb_mapped_change_log`, and the settings are `plexaridb.mapped_auto_refresh` and
  `plexaridb.mapped_sync_in_progress`.  Copy and topology keep their names, and no function
  changes its arguments or its answer.  The old names are gone, with no alias.  Entries
  below this one were written before the rename and use the old names.
  - **Test:** the existing suites under their new names (`plexaridb_mapped_graph`,
    `plexaridb_mapped_graph_incremental`, `plexaridb_mapped_graph_multischema`,
    `plexaridb_mapped_write_guard`); `check-mapped-graph-name.sh` fails when the old name
    returns.
  - **Breaking:** rename calls to `pdb_adaptive_*` functions, reads of the `pdb_adaptive_*`
    tables and the `plexaridb.adaptive_*` settings to their mapped names.

- **A `MERGE` of a path over many rows writes the paths it creates together.**  Each row is
  still matched in its turn; the rows that matched nothing are created in statements of many
  rows, as a `CREATE` over many rows writes them, and a row whose pattern repeats an unwritten
  one waits for that write.  The nodes and relationships created are the same; node ids are
  drawn in the `CREATE`'s order (each pattern position's rows together), and a change log or
  an audit trail lists the statement's nodes before its relationships.  Patterns with a bound
  element, a repeated variable, an undirected relationship, a path variable, an action, or a
  function in a property map keep the row-at-a-time path, as does every statement under a
  tenant or row security.  `plexaridb.merge_path_batch = off` creates each row's path in its
  turn.
  - **Test:** `plexaridb_merge_errors` (each load with the switch on and off: the rows returned,
    the nodes and relationships left, the label counts); the fast-path differential's
    `w_merge_path_rows` family; `check-merge-lock.sh`.

- **SIEM endpoints travel in a dump, and a restored one forwards nothing until it is confirmed**
  (enterprise).  `pg_dump` now writes `pdb_siem_endpoints` and `pdb_siem_delivery_log`, which a
  restore used to bring back empty.  Which endpoints a database forwards to is kept in
  `pdb_siem_confirmed`, which `pg_dump` does not write: after a restore, in a
  `CREATE DATABASE ... TEMPLATE` copy, or after an endpoint's url, sink type or config changes,
  dispatch leaves the endpoint out and a pull raises until an administrator calls the new
  `pdb_siem_confirm_endpoint(name, url, cursor)` with `'keep'` (resume at the cursor; refused
  unless the audit row at the cursor is present and unchanged) or `'now'` (start at the end of
  the log; the range left unsent becomes one dead-letter batch).  The worker warns every cycle
  about unconfirmed endpoints, read through the new `pdb_siem_unconfirmed_endpoints()`, which
  its role needs EXECUTE on.  `pdb_siem_status()` and `pdb_siem_list_endpoints()` gain a
  `confirmed` column and `pdb_siem_metrics()` the health `unconfirmed`.  New column
  `pdb_siem_endpoints.cursor_digest`; `last_sent_id` and `max_retries` are bounded; the delivery
  log's foreign key to the endpoints is gone and `pdb_siem_drop_endpoint` deletes its rows.
  `enterprise/sql/dump_manifest.toml` classes every table of the enterprise extension for
  `pg_dump`, checked by `check-dump-manifest.sh`.
  - **Test:** `test/tap/t/078_enterprise_siem_restore.pl` (the round trip through `pg_dump` and
    `pg_restore`, plain and `-j`, against the source's answers); `plexaridb_audit_siem`
    (the confirmation rules); `test_siem_worker.py` (the warning).

- **A `LIMIT` over a chain of hops stops when it has its rows.**
  `MATCH (a:Person)-[:KNOWS]->(b:Person)-[:KNOWS]->(c:Person) RETURN id(c) LIMIT 2000` built
  every path of two hops before keeping two thousand.  With no `ORDER BY` and no `DISTINCT`
  between the limit and the chain, a chain walked in the graph store now stops at that many
  paths, and a chain run hop by hop reads the hop below the last under a bound that widens
  until the last hop has its rows.  A statement that writes reads every hop whole, so nothing
  is written twice.  `plexaridb.opt_limit_early_stop = off` restores the whole read.
  - **Test:** `plexaridb_cypher_limit_pushdown` (the store walk's entries examined, the rows
    against PostgreSQL's join, writes below a limited chain counted once);
    `check-bounded-rerun-reads-only.sh`.

- **Federated sources are foreign servers; their credentials are user mappings.**
  `pdb_federated_sources` is gone.  `pdb_federated_connect` creates a server
  `pdb_fed_<name>` on the `plexaridb_federated` wrapper and, given a user name,
  the calling role's user mapping; `pdb_federated_query` presents the caller's
  own mapping and never sends a credential over plain http to another host;
  `pdb_federated_list` returns `(source_name, server_name, owner)` for the
  servers the caller may use, without the URL.  The password was stored as
  plain text or as a hash the remote refused.  Registering a source needs USAGE
  on the wrapper.  The five functions that run `COPY ... FROM PROGRAM` in the
  import module are withheld from PUBLIC.
  - **Test:** `plexaridb_federated`; `check-no-stored-credentials.sh`.
  - **Breaking:** `pdb_federated_sources` is gone; connect again with
    `pdb_federated_connect`, which creates the server and the user mapping.
- **The installer verifies what it downloads, and updates every database.**  `install-remote.sh`
  downloads the release's `SHA256SUMS` file with the tarball and installs the tarball only when
  its SHA-256 is in it (`--checksums` does the same for `--package`).  `--update`, run after the
  restart, runs `ALTER EXTENSION plexaridb UPDATE` and `pdb_check_version()` in every database
  that has the extension, and refuses when the server still runs the old library.  It never
  restarts PostgreSQL.  The release tarball carries the upgrade scripts.  Documented in
  "Updating PlexariDB".
  - **Test:** TAP `077_installer_update.pl` (the checksum cases; `--update` over databases with
    and without the extension and one that cannot be updated).  An update that changes a
    version is not tested until a second version exists.
- **`CREATE EXTENSION plexaridb` is the whole install.**  The default modules (`sql/modules/core`,
  `utilities`, `extensions`, `advanced`) are part of the extension's install script, so their
  functions and tables belong to the extension and a later `ALTER EXTENSION plexaridb UPDATE` can
  change them.  `scripts/load_runtime_modules.sh` loads only the opt-in modules
  (`PDB_OPTIONAL_MODULES`), or re-applies the default ones to a live database for a developer
  (`PDB_RELOAD_DEFAULT_MODULES=1`).
- **Every table of the extension has a decision about `pg_dump`.**  `sql/dump_manifest.toml`
  classes each one, and the `pg_extension_config_dump` marks are generated from it.  Tables that
  hold what a user registered or configured travel in a dump, with their sequences; a table whose
  rows a dump cannot yet restore in a working state (node embeddings, external ids, graph
  hooks) makes `pg_dump` stop with an error that names it and
  the `--exclude-table-data` option that leaves it out.  Before, the rows of every such table were
  dropped from a dump without a word.  `scripts/check-dump-manifest.sh` fails on a table with no
  entry; `test/tap/t/075_dump_manifest_roundtrip.pl` restores every carried table in three dump
  formats.
- **The audit log is created on first use.**  `pdb_enable_audit()` creates it, or call
  `pdb_audit_log_create()` yourself, for instance before `CREATE EXTENSION plexaridb_enterprise`,
  which attaches its hash chain to the log it finds.  The log's tables belong to the database and
  not to the extension, so `pg_dump` writes them and their partitions whole and a restore loads
  the rows before the chain's trigger exists.
  - **Breaking:** `pdb_audit_log` and its partition `pdb_audit_log_default` no longer exist
    after `CREATE EXTENSION` alone; call `pdb_enable_audit()` or `pdb_audit_log_create()`
    before reading them.
- **`pdb_algorithm_limits` and `pdb_error_codes` mark their built-in rows** (`is_default`).  A
  limit or code you add or change travels in a dump and takes the place of the built-in row on
  restore.
- **Three foreign keys between registry tables are triggers.**  The pairs of a store column, the
  rows of a snapshot and the type of a property graph are kept by a trigger on the parent table.
  A parallel `pg_restore` loads an extension's tables in no order, and a foreign key refused rows
  that arrived before their parent.
- **The default graph syncs only as a topology graph.**  Registering a copying source over the
  default graph (`pdb_adaptive_graph_create('default', ...)`, the C registrar, or
  `pdb_adaptive_graph_auto_register('default', ...)`) is refused, with a hint to use a named
  graph or `pdb_adaptive_graph_create_topology`.  Every guard on a copied row skips the default
  graph so a write there costs no lookup, so a copied row there was writable through Cypher and
  SQL, and the next refresh undid the write.  The mapping table's own trigger refuses such a
  mapping for every writer.
  - **Test:** `plexaridb_adaptive_write_guard` (every registrar and a direct mapping write
    refused; REMOVE, DELETE, DETACH DELETE and relationship writes on a named copy graph refused;
    the user's own default-graph rows writable), `test_driver.py`
    `test_a_copied_row_refuses_every_bolt_write`; `check-adaptive-default-skip.sh`.

- **Moving a copied node to another graph is refused.**  `UPDATE pdb_nodes SET graph_id = 1` on a
  node an adaptive graph copied slipped past the node guard, which read only the new row, and left
  the node writable on the default graph until the next refresh undid it.  An update is now
  judged by the row it changes.
  - **Test:** `plexaridb_adaptive_write_guard` (a move to graph 1 refused, alone and with a
    value change); `check-adaptive-default-skip.sh`.

- **A relationship read that touches no payload column no longer joins the payload.**  The
  `pdb_edges` view left-joins `pdb_edge_payload` by `edge_id`, but its key is a graph-index
  index the planner could not use to prove uniqueness, so the join was never removed and
  `count(*) FROM pdb_edges` hashed the whole payload table.  The access method's relation-info
  hook now gives the planner a uniqueness proof for the keys it enforces, so the join is
  removed and joins to nodes by id are known to match one row.  `pdb_edge_in_graph_id` is
  now PARALLEL SAFE and `pdb_statement_graph_id` PARALLEL RESTRICTED, so a query or policy
  calling either keeps a parallel plan.
  - **Test:** `plexaridb_edge_split` (the plans with and without payload columns, the answers
    against the base tables, the markings and a parallel graph filter);
    `check-parallel-worker-base.sh`.
- **A self-loop pattern with `LIMIT` returns its loops.**  `MATCH (a:L)-[r]->(a) RETURN ... LIMIT n`
  served by the fused scan and hop applied the limit before dropping the relationships that are
  not loops, so it could return fewer rows than there were loops, or none.  The statement now
  tests the loop itself.
  - **Test:** `plexaridb_column_pruning` (the same read with the fusion off).
- **A one-hop read with `LIMIT` under the engine's scope stops at its limit.**  Under
  `plexaridb.tenant_id` or any other scoping setting, `MATCH (a:L)-[r]->(b) RETURN ... LIMIT n`
  read every `:L` node in one statement before the hop and applied the limit after it.  The
  fused scan and hop now serves it as one statement carrying the limit, with the scope applied
  to the relationship and both its ends by the same builder every scoped read uses; under a
  scope it reads relationships from `pdb_edges`, not the graph store's expansion.  The block
  and error traversal modes still run the plan's own operators.
  - **Test:** `plexaridb_rls_store` (each scope kind, a combined scope and a tenant role
    under the row policies, against the same read with the fusion off; a limit without an
    order returns that many visible rows); the fast-path differential's scoped pass gains a
    tenant scope, a combined scope and a check of limits without an order;
    `check-scope-tiers.sh`.
- **A tenant's scan under the row policies no longer rebuilds the tenant on every row.**  The
  tenant policy compares the node's `tenant_id` with `to_jsonb(current_setting(...))`, and
  PostgreSQL evaluated that value for each row scanned, a catalog lookup each time.  Inside a
  policy's quals the comparison now becomes `pdb_node_key_scan_eq_setting`, which reads the
  setting once a row as `current_setting` does and builds the jsonb only when the setting's
  value changes; the engine's tenant filter folds its `to_jsonb('<tenant>')` into a constant.
  The rows each policy admits are unchanged, a setting changed inside a statement included.
  - **Test:** `plexaridb_rls_store` (the rows with the setting set, empty, absent and changed
    between runs of one subquery, against the same policy with the key rewrite off);
    `check-store-row-security.sh`.
- **The Cypher engine's own tenant filter is estimated, and counted once under the tenant
  policy.**  With `plexaridb.tenant_id` set, the engine adds `properties -> 'tenant_id'
  = <tenant>` to its node reads, row security or not.  At an end-node check the key rewrite
  turned that into a read with no statistics, so it took the 0.5% default, and under the
  tenant policy it repeated the policy, so the tenant was counted twice.  The engine now
  writes the filter as `plexaridb.pdb_scope_key_eq(properties -> 'tenant_id', <tenant>)`,
  jsonb's `=` as a call (not LEAKPROOF; it admits and refuses exactly the rows `=` does),
  whose planner support estimates it from the statistics the entry below creates and, where
  the table's tenant policy already compares the key, keeps the policy's estimate.  Without
  `pdb_enable_rls()` those statistics do not exist and the default stays; the filter inside
  a node scan is a correlated subquery, which PostgreSQL estimates by its own rule.  A
  user-made expression index on `properties -> 'tenant_id'` is no longer used by the
  filter.
  - **Test:** `plexaridb_rls_store` (the rows as `=` keeps them, the estimate for the
    rewritten and the written read against `=`'s, the policy's estimate kept under the
    policy, the decline on another table, not LEAKPROOF); the fast-path differential's
    login pass, which now also runs each Cypher read as a superuser with the login's scope
    against the graph without the hidden rows; `check-store-row-security.sh`.
- **A tenant's queries under `pdb_enable_rls()` are planned for a tenant's share of the
  nodes.**  The tenant policy compares `properties -> 'tenant_id'` with the session's
  tenant.  The key rewrite (`plexaridb.node_key_rewrite`) turns that read into a column
  read with no statistics, so the comparison took PostgreSQL's 0.5% default; with few
  tenants a scan under the policy was planned at a sliver of its rows and a hop was joined
  from its far end.  Inside a policy's quals the comparison now becomes one call,
  `pdb_node_key_scan_eq`, whose planner support estimates it as the comparison written,
  and `pdb_enable_rls()` creates statistics on `properties -> 'tenant_id'`
  (`pdb_nodes_tenant_key`; `pdb_disable_rls()` drops it; autovacuum fills it, or run
  `ANALYZE plexaridb.pdb_nodes`).  Under row security PostgreSQL uses only the number of
  distinct tenants, so each tenant is estimated at the average tenant's share: a tenant
  far larger than the average is still under-estimated.  The statistics object is not
  made on PostgreSQL before 15.7 or 16.3, whose `pg_stats_ext_exprs` shows it to every
  reader (CVE-2024-4317).  The rows each policy admits are unchanged.  The object is not
  part of the extension, so `pg_dump` carries it; the upgrade test does not cover it.
  - **Test:** `plexaridb_rls_store` (the estimate equals PostgreSQL's for the comparison
    written and is above the default, a tenant's rows with the rewrite on and off, jsonb
    equality through a policy, a call written in SQL, the statistics hidden from the role,
    and their creation and removal); `check-store-row-security.sh`.

- **Queries under `pdb_enable_rls()` are planned for the rows the policies actually pass.**
  The generated policies tested whether a scope setting (`plexaridb.tenant_id`,
  `allowed_labels`, `allowed_edge_types`, `current_user_id`) is unset with `IS NULL`,
  which PostgreSQL cannot estimate and takes as passing 0.5% of rows.  A scan of the node
  table under the policies was planned at a handful of rows even when every row passed,
  so a hop whose start node is chosen by a property was joined from its far end and read
  every relationship.  The policies now make that test with `pdb_scope_unset(value)`,
  whose planner support answers from the session's setting: all rows when it is unset,
  none when it is set.  The rows each policy admits are unchanged.  For a role with no
  tenant set, such a hop now runs close to the superuser's time.  With a tenant set, the
  tenant comparison is estimated by the entry above.
  Run `pdb_enable_rls()` (and `pdb_enable_user_isolation()`, whose policies make the same
  test) again to install the new policies.
  - **Test:** `plexaridb_rls_store` (the function's estimates, the policies' estimate with
    nothing set, the rows for a role, a tenant and user isolation); `check-sql-scope-parsing.sh`
    and `check-store-row-security.sh`.
- **Relationship reads under `pdb_enable_rls()` no longer check each end node twice.**  A
  relationship read for a role that row security restricts asks, for each relationship,
  whether the role can see both its end nodes.  Where the relationship table's own policy
  already admits a relationship only with both ends visible -- the rule `pdb_enable_rls()`
  and the enterprise grants install -- the engine now skips that check for the role the
  query was written and planned for.  It recognises the rule only in its exact form, for
  that role, with both relationship views running as their caller and no topology graph
  restricting the read.  Every other case keeps the check, and SQL-language helpers always
  keep it.
  - **Test:** `plexaridb_rls_node_only` (the answers through the skip agree with the
    check's; every policy shape, role and setting that must keep the check does; a cursor
    fetched after `SET ROLE`; a policy dropped between two runs); `check-scope-edge-ends.sh`
    and `check-sql-edge-scope.sh` with teeth.

- **Inserting relationships outside the default graph settles them once per statement.**  A
  relationship whose ends are outside the default graph leaves it when inserted, and each was
  then judged on its own: its state read under a fresh snapshot, and for a session that a
  scope setting or row security confines, its named-graph hold read and locked.  The
  statement now judges them together, with one snapshot and one pass over each index, and a
  session no restriction confines reads no further than the first relationship that records
  the departure.  A hold the same transaction wrote is no longer locked, since no other
  transaction can remove it; a hold another transaction committed still is.
  - **Test:** `plexaridb_membership_bit` (the cases of the earlier departure rules, and a
    hold the insert wrote left unlocked); the isolation spec `edge_scope_hold_race` (a
    restricted insert against a concurrent removal of its hold).

- **A relationship read under row security asks about each node once.**  A caller that row
  security restricts on `pdb_nodes` reads a relationship only when both its ends are nodes it
  sees, and the check read `pdb_nodes` twice for every relationship.  It now reads each node
  once per statement and remembers the answer, so the check costs a little over one read per
  node instead of two per relationship.  A cursor's next FETCH, a new snapshot or another
  role starts it afresh.
  - **Test:** `plexaridb_rls_node_only` (answers against `pdb_nodes`' own, a policy changed
    between two FETCHes, a node deleted between two runs of one call site).

- **Article Rank and Katz centrality follow relationship direction.**  `pdb_article_rank`,
  `pdb_article_rank_stream` and `pdb_katz_centrality` read every relationship both ways, so
  on a directed graph they answered something other than the measures their names promise.
  They now take a `direction` argument, `'outgoing'` by default: Article Rank passes a node's
  score from a relationship's source to its target, divided by the source's number of
  relationships out plus the average of that number, as Neo4j GDS does with its `NATURAL`
  orientation; Katz scores a node by the walks that end at it.  `'incoming'` follows
  relationships the other way and `'both'` reads the graph undirected, as before, except that
  a self-loop now counts once, as it does in every direction.  `gds.articleRank` passes its `orientation` through, and its
  `tolerance`, which it had ignored.  Article Rank's positions now break ties by node id, and
  both functions rank in O(N log N) rather than O(N²).
  - **Test:** `plexaridb_algo_accuracy` (each direction against references on a directed
    graph with a repeated relationship and a self-loop); `plexaridb_rls_store_algorithms`
    (the store and the SQL form agree).

- **Whole-graph algorithms under row security are answered from the store.**  For a role its
  policies restrict, PageRank, connected components, label propagation, betweenness and
  closeness, the triangle counts and clustering measures, k-core and core numbers, strongly
  connected components and the other algorithms that read the in-memory graph compute over
  only the nodes and relationships the role's own policies admit, with their SQL forms'
  answers; before, every algorithm but PageRank fell back to its SQL form, which builds the
  graph from the tables.  Each checks SELECT on every relation its SQL form reads, and a write
  pending in the role's transaction, `row_security` off or `plexaridb.store_row_filter` off
  still sends it to the SQL form.  `pdb_node_embedding` no longer crashes on a self-loop.
  - **Test:** `plexaridb_rls_store` and `plexaridb_rls_store_algorithms` (every algorithm's
    answer with the filter on and off, for a tenant logged in and by `SET ROLE`, a pending
    write, a role without SELECT on each graph relation in turn, the label and type scopes and
    a role that sees everything); `check-store-row-security.sh`,
    `check-store-snapshot-gate.sh` and `check-rule-teeth.sh`; the record
    `bench/comparisons/rls_scale_grant_algorithms_2026-12-06.json`.

- **Fifteen algorithms give one answer from the store and from their SQL forms.**  Their
  answers depended on whether the in-memory graph answered the caller: the SQL forms counted a
  repeated or reciprocated relationship once where the store counted each, and both read the
  graph in storage order, so a relationship could print with its ends swapped, a component be
  numbered differently, or a seeded draw differ.  Both now read one graph, nodes and
  neighbours in ascending id order (Article Rank and Katz centrality in the direction they
  are asked to follow, see above).  `pdb_degree_cdf`, `pdb_degree_moments` and
  `pdb_power_law_fit` count every relationship at both ends and a self-loop twice;
  `pdb_degree_centralization`
  counts distinct neighbours and no self-loop, as Freeman's measure is defined, so it stays in
  [0, 1]; `pdb_forman_ricci`, `pdb_ollivier_ricci` and `pdb_inter_community_edges` list each
  relationship lower id first; `pdb_biconnected_components`, `pdb_bond_percolation`,
  `pdb_node2vec_walks` and `pdb_node2vec_cooccurrence` walk the graph in id order; and
  `pdb_degree_centrality` breaks a tie in degree by node id, so `top_k` keeps the same nodes
  on every run.  Under row security they now run on the store like the other algorithms.
  - **Test:** `plexaridb_rls_store_algorithms` (every algorithm's SQL form against the
    unrestricted caller's answer from the store, and each restricted case with the filter on
    and off); `plexaridb_algo_accuracy` (the reference answers).

- **Reads under row security no longer wait for a rebuild after a relationship write.**  The
  one hop, the plain chain, the level search and the plain walk read a node's relationships as
  the statement's snapshot sees them -- the ones the store was built with, merged with those
  written since, whether committed or pending in the transaction -- and judge each as a built one
  is judged: its type allowed and both its ends visible.  The walk and the level search also read
  a store holding writes not yet merged into its base.  They still take the SQL form while such
  a store also has relationship writes pending, while the written relationships touch more nodes
  than the store keeps track of, for a relationship type created since the build, or while a
  property of a built relationship has been changed since the build; PageRank under row
  security still waits for the rebuild.
  - **Test:** `plexaridb_rls_store` (committed by another session, pending in the role's own
    transaction and in one it was switched into, a pending relationship to another tenant's
    node, each read with `plexaridb.store_row_filter` on and off); isolation
    `rls_store_edge_overlay` (uncommitted, committed, and a REPEATABLE READ snapshot from before
    the commit); TAP `058_store_row_filter_segments.pl`; `check-store-row-security.sh`.
- **More walk shapes under row security are answered from the store.**  For a role its
  policies restrict, the one hop with no relationship type (each relationship named by its own
  type) or with a destination label, the variable-length walk that returns its paths or its
  relationship lists (a relationship predicate on a named path included), and the forward
  chain's bounded `ORDER BY ... LIMIT` and its walk back from a terminal read the store, judging
  every node they meet by the role's policies and scope and every relationship by its type and
  both ends.  The chain's direction for such a role is chosen from rows it sees.  A chain split
  at a meeting point, a closed chain and a chain under the engine's scope stay as they were.
  The forward chain no longer raises "permission denied for table pdb_store_prop_epoch" for a
  role under a policy once a property is registered with `pdb_store_register_hot_property`.
  - **Test:** `plexaridb_rls_store_walks` (a tenant, a label list, a policy hiding a node, one
    hiding every node, one hiding nothing, one reading a property and one with a sub-select,
    each read with `plexaridb.store_row_filter` on and off; no path or relationship list holds
    a node the role cannot read); `plexaridb_rls_store`; `check-store-row-security.sh`.
- **A label count and PageRank under the tenant policy are answered from the store, by group.**
  A base built while row security is enabled on `pdb_nodes` records each node's group (its exact
  labels and the exact value of `properties -> 'tenant_id'`, or none) in a new store section;
  an older base without it still maps, and the count takes its SQL form.
  Where a role's node policies read only the labels and that key, they are evaluated once per
  group, and a count of a label sums the admitted groups that carry it.  The groups are trusted
  only while no node has been written since the build: any node written, a property update
  included, whether committed or pending in the transaction, sends the count to its SQL form.
  - **Test:** `plexaridb_rls_store` (tenant set and unset, no key, JSON null, a number against a
    string, multi-label nodes, a tenant moved by UPDATE and by Cypher `SET`, committed and
    pending, each read with `plexaridb.store_row_filter` on and off); isolation
    `rls_store_count_snapshot` (a REPEATABLE READ snapshot older than the base); TAP
    `057_store_node_groups_section.pl` (a damaged section is refused when mapped);
    `check-store-row-security.sh`.
- **Node ids are drawn a block at a time.**  The node id sequence hands each session a block of ids at
  once, so a bulk `CREATE` does not touch the sequence for every node.  Node ids stay unique,
  but are no longer handed out in the order sessions ask for them, and a session that ends
  leaves the rest of its block unused; sort by a stored property, not `id(n)`, for creation
  order.  Every node id is drawn past the ids nodes already hold, the adaptive graph's
  registration included.
  - **Test:** TAP `054_node_id_blocks` (two sessions' blocks overlapping after a re-sync, a
    registration after explicit ids ahead of the sequence: every insert written, every id one
    node's); `check-node-id-allocation.sh` (no node id drawn from the sequence in C but
    through the one function).
- **New nodes written together are inserted as `COPY` inserts rows.**  The nodes a `CREATE`
  or a creating `MERGE` writes together no longer go through an `INSERT` statement's plan:
  each row runs the extension's triggers on the node table as the statement runs them, its
  indexes and constraints are kept, and the statement's privileges are checked first
  (`INSERT` on each column written).  A table with a rule, row security, a `CHECK`
  constraint, a generated column or a trigger outside the extension, or a session with a
  tenant, uses the statement as before (`plexaridb.create_node_batch_direct`; off, the
  statement).
  - **Test:** `plexaridb_create_endpoints` (the rows column by column both ways, the label
    counts, a uniqueness constraint, a named graph, a tenant, a `CHECK` constraint, a rule);
    TAP `049_node_batch_privileges` (a role without `INSERT`, or without it on one column);
    `check-node-batch-direct.sh` (the trigger sequence in order, the privileges, the
    declines).
- **A load of rows merged on a constrained key runs as passes over the batch.**
  `UNWIND $rows AS r MERGE (n:L {k: r.k}) SET n.p = r.p`, ending at the `SET`, under a
  uniqueness constraint on `L.k`, where every row's key names a node: the `MERGE`'s locks are
  taken for the batch, the keys looked up together under one snapshot, and the nodes written as
  store versions, not a row at a time.  Any other batch, or one whose node changed under it,
  runs a row at a time as before (`plexaridb.merge_batch_operator`; off, a row at a time).
  - **Test:** `plexaridb_cypher_merge_remove` (each case with the switch on and off: answers,
    nodes, reads, refusals, a restricted session); isolation `merge_batch_operator`;
    `check-node-props-primitive.sh` (rule 7: the locks, the lookups, then one write).
- **A write that matches nodes in the store's base reads each one once.**  A row's lock, its
  match, its trigger's old row and its update each assembled the node's properties from the
  base again; the store now keeps the last node it assembled, stamped with the mapped base,
  for the next read of it (`plexaridb.base_node_memo`).  The access method also keeps which
  of the extension's tables a relation is on the relation's cache entry, which any change to
  the relation clears, instead of asking the catalog on every fetch, lock and insert
  (`plexaridb.tam_relation_cache`).  The answers are the same either way; the fast-path
  differential runs both switches off.
  - **Test:** isolation `base_node_memo` (another session's build; the memo on and off);
    `plexaridb_cypher_merge_remove` (a SET over built nodes, compared both ways);
    `plexaridb_graph_tam_skeleton` (the extension's table renamed aside is refused at once,
    the cache on and off); `test/fastpath/switches.txt`.
- **A SET over many rows writes nodes from the last build as store versions.**  `UNWIND $rows
  AS r MERGE (p:L {id: r.id}) SET p.name = r.name` over nodes already built rewrote each one
  through an UPDATE of the node table, its row and statement triggers included.  Now each
  node's new properties are staged as a store version under its row lock, when no trigger the
  update would fire has work to do: no tenant or user, no constraint naming the key, no typed
  column or full-text index for it, and none of the optional triggers (immutable properties,
  schema validation, automatic embeddings, change capture).  A node changed by another
  transaction since the statement began sends the batch to the update, which answers it as
  before (`plexaridb.set_row_version`; off, the update).
  - **Test:** `plexaridb_cypher_merge_remove` (answers and every reader compared both ways; a
    null value; a second SET; committed and rebuilt; each decline: change capture, a
    uniqueness constraint, a typed column, an immutable property); isolation
    `set_row_version` (a concurrent change kept, a transaction snapshot failing, both ways);
    `scripts/check-node-props-primitive.sh` (the path's lock, recheck and read order).
- **A MERGE locks the node its match read without reading it again.**  The row lock is handed
  the row the match just read under the same snapshot, and asks only whether a newer
  committed version exists (`plexaridb.merge_lock_read_row`; off, the lock reads it again).
  Concurrent deletes, moves and updates of the matched node are answered as before.
  - **Test:** isolation `merge_match_native` (every concurrency case with the switch on and
    off; a node changed earlier in the transaction, both ways).
- **A MERGE load writes its rows as one.**  `UNWIND $rows AS r MERGE (p:L {id: r.id}) SET
  p.name = r.name` -- Neo4j's usual load -- created its nodes and ran its SET one statement a
  row.  A node MERGE over many rows now holds the nodes it creates and inserts them in
  statements of many rows, a later row of the same pattern binding the node an earlier one
  created; a `SET n.k = <value>` over many rows, the value each row's own, updates them in one
  statement.  The answers, counters included, are the row-at-a-time ones; the switches
  `plexaridb.merge_node_batch` and `plexaridb.set_row_batch` turn each off (the fast-path
  differential runs both ways).
  - **Test:** `plexaridb_cypher_merge_remove` (every shape both ways, compared; a
    savepoint's rollback); `test/fastpath/switches.txt`.
- **That load no longer updates the nodes it creates, nor rewrites values already there.**
  Over many rows the MERGE now inserts each node it creates with its first row's SET values,
  where it inserted the pattern and the SET then updated the node; and a row whose node the
  MERGE matched and locked, that no other row of the SET names, and that already holds the
  value, is passed on without an update (the update would leave the node as it is).  The
  uniqueness keys' primary key compares the key's hash before the constraint's name, so an
  insert or lookup almost never compares text under the database's collation.  The answers
  and counters are unchanged; `plexaridb.merge_set_on_create` off restores insert-then-update.
  - **Test:** `plexaridb_cypher_merge_remove` (the shapes with the switch on and off,
    compared; the UPDATE trigger's calls for a creating load and the same load again).
- **A uniqueness key is hashed without the crypto library's setup.**  Each key a write or a
  MERGE's lookup made under a uniqueness constraint or node key set up and tore down a library
  digest, many times the cost of hashing a few dozen bytes; the SHA-256 is now computed in the
  engine, the stored bytes unchanged.
  - **Test:** `plexaridb_cypher_constraints` (keys of every length across the digest's
    padding, a multibyte string and numbers, each equal to `sha256()` of its canonical text).
- **A lookup by value on a label the last build holds no node of is answered by the store.**
  `MERGE (p:L {k: v})`, `MATCH (p:L {k: v})` and `WHERE p.k = v` on such a label, as in a load
  into a new label, now find their nodes through the store's value maps over the nodes written
  since the build, this transaction's included.  Before, they read a uniqueness constraint's
  keys or every node of the label.  The answers are unchanged; `plexaridb.pairs_unbuilt_label`
  off restores the old reads.
  - **Test:** `plexaridb_cypher_merge_remove` (twelve reads and a MERGE load that creates keys
    and then matches them, compared with the switch off, and the constraint's keys not read).
- **A uniqueness constraint's key is looked up in the store, not in `pdb_node_unique_keys`.**
  A build now writes, for each uniqueness constraint and node key, the key of every node it
  holds.  A lookup of one key, such as `MERGE (p:L {id: v})` or `MATCH (p:L {id: v})` under a
  constraint on `id`, reads that section, less the nodes written since the build, plus the
  nodes written since that hold the value.  This covers labels the store's other lookups
  cannot answer for, such as a label that is not every one of its nodes' only label.
  A constraint created or redefined after the last build reads the keys' table until the next
  build.  The answers are unchanged; `plexaridb.store_key_section` off restores the table's
  reads.
  - **Test:** `plexaridb_cypher_merge_remove` (seven reads and a transaction that moves,
    deletes, relabels and creates keys after the build, compared with the switch off, the
    keys' table not read; a constraint redefined under its name reads the table).
- **A uniqueness constraint's keys live in the graph store, and a write no longer writes
  them to `pdb_node_unique_keys`.**  A new uniqueness constraint or node key on one property
  keeps its keys in the store, on a label the store's last build holds no node of or whose
  keys a build holds.  The keys are the node values the store holds.  A write claims each key
  it gives a node, with a lock on the exact key, so a second writer of it waits as on a unique
  index.  Past the keys a transaction marks, the commit checks the node writes other
  transactions published meanwhile, and the second to commit is refused.  A key a node gives
  up is marked too, so a writer of it waits on the deleter.
  `pdb_graph_constraint_keys_home(name, in_store)` moves a constraint between the store and
  the table, with writers locked out.  `plexaridb.constraint_keys_in_store` off keeps new
  constraints' keys in the table.
  - **Test:** isolation `node_unique_keys_store` (the orders of `node_unique_keys`, a
    savepoint, a REPEATABLE READ writer, and two writers past the marks, each order of
    commit); `plexaridb_cypher_merge_remove` (the reads and writes of the table's cells with
    the keys moved into the store and back, refused duplicates from a SET, a label added,
    the property primitive and a replica session); TAP `048_store_unique_keys` (a crash with
    a claim in flight, and a standby's lookups).
- **Reads inside a writing transaction no longer grow with what it staged.**  The set of nodes
  whose relationships the transaction's pending writes change was collected again from every
  relationship it had staged whenever it had staged more; a write and a traversal per row paid
  for the whole staging each row.  The set is now extended by what was staged since.
  - **Test:** `plexaridb_cypher_expand_cache` (50,000 staged relationships, forty write
    and read rounds, one collection); `check-staged-scans.sh`.
- **The Bolt server is written in Rust.**  `make bolt` builds it with cargo against the
  toolchain and the crates the repository pins (`bolt/rust-toolchain.toml`, `bolt/Cargo.lock`;
  `scripts/install-rust.sh` installs the toolchain), into the same `./plexaridb-bolt`, with the
  same flags, environment variables, ports and metrics.  It needs neither libpq nor OpenSSL:
  PostgreSQL through tokio-postgres, TLS through rustls.  Every statement it sends is a
  constant, with every client value bound; before a login a connection holds no PostgreSQL
  connection, may send only small messages and must finish in `--auth-timeout`; a TLS
  handshake has `--tls-handshake-timeout`; a statement's result is held to
  `--max-result-bytes`.  `NOTICE` lists the crates the binary links.
  - **Test:** `drivers/python/tests/` and `test/test_rest_api.py` against the Rust server;
    `check-bolt-sql-binding.sh`, `check-bolt-deps.sh`, `check-bolt-auth.sh`,
    `check-bolt-thread-state.sh` (each with teeth in `check-rule-teeth.sh`).
- **TLS to PostgreSQL keeps libpq's `sslmode`.**  `--pg-connstr` takes `sslmode`
  (`disable`, `allow`, `prefer`, `require`, `verify-ca`, `verify-full`) and `sslrootcert`, and the
  `PGSSLMODE`, `PGSSLROOTCERT`, `PGHOST`, `PGPORT`, `PGUSER`, `PGPASSWORD` and `PGDATABASE`
  variables, as libpq does; a Unix socket takes no TLS.
  - **Test:** `test_bolt_contract.py` (`test_a_checked_tls_connection_to_postgres_serves`,
    `test_an_unchecked_postgres_server_is_refused_at_the_start`).
- **A topology graph's filter on an indexed column uses the source's index.**  An
  equality on a property other than the key, `WHERE c.city = 'Paris'`, read every row of
  the label; when the source has a btree index on that column it now asks the index for
  the rows and the key map for their nodes.
  - **Test:** `plexaridb_topology_key` (each case with the lookup on and off agrees, and
    says whether it ran).
- **The adaptive key map is smaller.**  `pdb_adaptive_node_map` drops its serial id and
  an index the node id's own index already served.
  - **Test:** `plexaridb_adaptive_graph`, `plexaridb_topology_key` (every read through the
    map).

### Fixed

- **A Bolt login waits for a pooled connection before it is refused.**  A client that closes
  hands its PostgreSQL connection back only after the server has reset it.  A login arriving in
  that moment, with the pool at its maximum, was answered
  `Neo.TransientError.General.DatabaseUnavailable` at once.  It now waits up to
  `--pool-wait-ms` (new; default 3000, and 0 refuses at once as before) for a connection to
  come back.  A pool that stays full still refuses, with the same error.
  - **Test:** `test_a_login_waits_for_the_connection_the_last_client_is_handing_back` and
    `test_a_login_is_refused_when_the_pool_stays_full` in `drivers/python/tests/test_bolt_auth.py`.
- **A shortest path to a target written with an `id` finds it inside a named graph.**  With
  `id` registered as a store column for the target's node type,
  `MATCH p = shortestPath((a)-[*]->(b:L {id: 5}))` run in a named graph returned no row when
  the target existed only in that graph: the lookup asked the store for the default graph's
  nodes.  Inside a named graph it is now asked for the nodes of every graph holding the id,
  and the target still tests each one's membership of the named graph.
  - **Test:** `plexaridb_named_graph_key_pairs` (each read with the lookup on and off, the
    rows compared); `check-store-narrows.sh`.
- **A grouped count named after the matched variable keeps its group key.**
  `MATCH (n:L) RETURN n.home AS home, count(*) AS n` returned the count in both columns.
  - **Test:** `plexaridb_count_pushdown` (six shapes, the store's counts on and off); the
    differential's generator now names an aggregate after a variable of the pattern.
- **A lookup by a property value, by `{id: N}`, a shortest path's target by `{id: N}`, and a
  node `MERGE` are fast inside a named graph.**  Each read every node of the label there, once for each row of the statement.  The
  store is now asked which nodes hold the value in any graph, and the statement still tests
  each one's membership of the named graph; it is not asked under a label scope, under row
  security, or in a topology graph.  A uniqueness constraint's keys, which are the default
  graph's, are never used for a named graph's lookup.
  - **Test:** `plexaridb_named_graph_key_pairs` (nodes in both graphs, leaving and joining
    after a build, created in the transaction, changed, relabelled and deleted; on and off
    agree); the differential's named-graph profile; `check-store-narrows.sh`.
- **A node `MERGE` and a lookup by `{id: N}` in the default graph stay fast once a named graph
  exists.**  Both fell back to a statement per row, or a read of the label, in any database
  with a named graph.  The `MERGE` keeps its plan and the lookup asks the store there too; the
  statement still tests each node's graph.
  - **Test:** `plexaridb_named_graph_key_pairs` (a node that left the default graph is not
    matched; on and off agree).
- **The first `MERGE` under REPEATABLE READ after a restart is no longer refused.**  On a server
  with `max_prepared_transactions` above zero, a `MERGE` in a REPEATABLE READ or SERIALIZABLE
  transaction failed with "could not serialize access due to a concurrent MERGE" after a
  restart, alone on the server, and kept failing while any transaction older than the first
  `MERGE`, in any database, stayed open.  The caution is for a transaction prepared before the
  restart; a `MERGE` is now refused on its account only when its snapshot saw such a
  transaction in progress and it has committed since.
  - **Test:** TAP `079_merge_after_restart` (a lone `MERGE` after a restart; one beside another
    database's open transaction; one that cannot see a creator prepared before the restart,
    still refused); `check-merge-horizons.sh`.
- **A lookup by property value in the default graph, in a database that also holds a named
  graph.**  A `MATCH` or `MERGE` with an equality on a property asks the store which nodes
  hold the value.  It stopped asking once any graph was named, so each lookup read every node
  of the label, and a `MERGE` over many rows slowed with the square of its rows.  The default
  graph is now asked in any catalog: the statement's SQL still decides which graph a node is
  in, so the rows are unchanged.  Under row security or a statement scope the store is not
  asked, as before.  `plexaridb.scan_key_pairs` turns the lookup off for a `MATCH`.
  - **Test:** `plexaridb_named_graph_key_pairs` (rows with the lookup on and off, nodes that
    join and leave the default graph, and where the store is not asked); the isolation spec
    `named_graph_key_pairs_snapshot`; the differential, which now runs every read with
    `plexaridb.scan_key_pairs` off; `check-store-narrows.sh`.

- **Planner settings set for one statement ended with the transaction, not the statement.**  A
  multi-hop read that took the SQL form left `plan_cache_mode = force_custom_plan` and its join
  limits set until the transaction ended, so every later statement of the transaction, the
  caller's own prepared statements among them, was planned again on each execution; the
  `USING SCAN` hint left the index-scan settings "on" whatever the caller had set.  Both now
  save the settings and put them back when their statement has run.  A relationship `MERGE`
  looks its candidates up with kept plans (the node ids, type and properties are parameters),
  and an undirected one probes each direction by index where it read every relationship for
  each input row.  Under row security, where planning a statement over relationships costs
  the most, this is most of a `MERGE`'s time.
  - **Test:** `plexaridb_rls_store_grants` (one session runs the same `MERGE` as the owner, a
    reader, an ungranted role and after a revoke, each answered by its own grants; the
    settings after a two-hop write); `check-statement-settings.sh`.
- **Transactions of several bulk `MERGE` statements deadlocked each other, though they shared no
  pattern.**  A `MERGE` locks one of 256 stripes a pattern, sorted within a statement and held
  to commit; a statement of a hundred patterns holds a third of them, so a second session
  stopped part way through its first statement and the first session's next statement needed a
  stripe it held.  A statement that takes 32 stripes or more now takes a gate on its graph (its
  tenant's own under `plexaridb.tenant_id`) before the first, so such transactions take turns
  and all commit.  A `MERGE` of a few patterns takes no gate.  A `MERGE` of a path over many
  rows now takes its locks in one sorted order before its first row, as the other forms do.  The documentation lists the
  cases that still end in a retryable `40P01`.
  - **Test:** isolation `merge_bulk_gate` (two loads of two statements each commit; a single
    `MERGE` commits beside an open load; tenants); `check-merge-lock.sh`.

- **A hop query re-run in one session with a larger `LIMIT` could stop at the earlier one.**
  After `MATCH p = (a:L)-[:T]->(b:L) RETURN p LIMIT 5`, the same statement with `LIMIT 700`
  returned 100 rows: the hop's SQL statement is prepared once for its shape, its text held
  the first statement's row limit, and the second statement ran it.  The prepared statement
  is now found by the limit's count as well.
  - **Test:** `plexaridb_cypher_limit_pushdown` (the pair in one session, against
    PostgreSQL's count); `check-expand-cache-limit.sh`.

- **A `LIMIT` over a chain closed by a pattern in its `WHERE` could return too few rows.**
  In `MATCH p = (a)-[:T]->(b)-[:T]->(c) WHERE (a)-[:U]->(c) RETURN p LIMIT 3` the last hop
  stopped at the limit and the closing pattern was then tested on those rows alone; with
  `ORDER BY` the hop kept its first rows by the sort key the same way.  A hop that carries a
  closing pattern now takes no limit.  Chains run hop by hop were open to it: a bound path,
  an untyped relationship, or `plexaridb.opt_multihop_collapse` off.
  - **Test:** `plexaridb_cypher_limit_pushdown` (three shapes, 5 closed paths among 300,
    against PostgreSQL's join); the differential's `limit_chain` family;
    `check-limit-walk-stops-at-hop.sh`.

- **A `LIMIT` over a chain of hops could return too few rows, or none.**
  `MATCH p = (a:L)-[:T]->(b:L)-[:T]->(c:L) RETURN p LIMIT 3` told the first hop to stop
  early as well as the last, so when the first hop's leading rows had no second hop the
  paths that started later were never looked at.  Shapes that ran hop by hop were open to
  it: a bound path, an untyped relationship, or `plexaridb.opt_multihop_collapse` off.  The
  limit now reaches the last hop only.
  - **Test:** `plexaridb_cypher_limit_pushdown` (six shapes over 300 dead ends, against
    PostgreSQL's join); the differential's `limit_chain` family;
    `check-limit-walk-stops-at-hop.sh`.

- **A hop between two labels was refused once the result passed a million rows.**
  `MATCH (a:Person)-[:KNOWS]->(b:Person) RETURN id(b)`, with `DISTINCT` and a `LIMIT` too,
  failed with "expansion exceeds plexaridb.cypher_supernode_degree_cap" on a graph holding
  more relationships of the type than a hundred times the setting, and its hint named a
  setting that was already on.  The cap bounds one SQL statement the engine tries first; past
  it that statement now steps aside, and where the graph store can serve the hop a tier that
  reads it returns every row; where it cannot, the setting bounds each source's
  relationships as it did.  With `plexaridb.expand_csr_topology` off the refusal stands.
  - **Test:** `plexaridb_cypher_dos_guards` (11g: the rows and their distinct ends against
    PostgreSQL's counts; the refusal with the store's topology off);
    `check-fused-cap-steps-aside.sh`.

- **A count of one relationship type between two labels read every relationship under row
  security.**  `MATCH (a:Person)-[:KNOWS]->(b:Person) RETURN count(*)` is one stored number for
  an unrestricted caller; under a policy or a tenant it ran as joins that judged every
  relationship at both ends.  It is now counted from the graph store, a relationship counting
  when its type and both its ends are the caller's to read, wherever each node's verdict is
  its label's or its tenant group's and nothing has been written since the store was built;
  otherwise the SQL form answers as before.
  - **Test:** `plexaridb_rls_store_walks` (each count against the SQL form: tenant, label
    list, relationship-type list, policies, writes since the build); the fast-path
    differential's policy reads; `check-store-row-security.sh`.

- **A `MERGE` under REPEATABLE READ or SERIALIZABLE was refused because of `MERGE`s in another
  database.**  The engine remembers each pattern's last creator in one shared-memory table for
  the server, and when the table forgets a creator a snapshot might not see, later `MERGE`s
  whose snapshot is older are refused with a serialization failure.  The mark it kept for
  forgotten creators was shared by every database, so a busy database made another's
  `MERGE`s retry for rows they could never see.  Each database now reads the mark of its own
  forgotten creators.  A database's own concurrent creators refuse as before.
  - **Test:** TAP `076_merge_creators_by_database` (churn in a second database, then in the
    same one); `check-merge-horizons.sh`.
- **A one-hop read with a `LIMIT` paid for just-in-time compilation on every call.**  The
  statement the engine composes for a labeled scan and its hop is planned on each call, and
  under a tenant scope PostgreSQL's estimate for it is high enough to ask for compilation,
  which cost more than ten times the run it was meant to speed up.  The statement is now
  planned with `jit` off when it carries the `LIMIT`; the session's setting is untouched.
  - **Test:** `plexaridb_column_pruning` (the rows with compilation forced, and the setting
    afterwards); `check-limited-fusion-jit.sh`.
- **A crafted value in a dump stream could forge a line of the server log.**  The restore
  escapes the names its own messages quote, but a value that failed PostgreSQL's conversion
  to its column's type was quoted by PostgreSQL's message as it came, newline included, and
  so were the relationship type names in the warning about a role the cluster lacks.  An
  error raised while a stream is applied is now raised again with the control characters of
  its message, details and hint escaped, and the warning escapes its names.
  - **Test:** `plexaridb_graph_dump` (a number, a boolean, a list and a relationship type
    name, each holding a newline); `check-dump-carrier.sh`.

- **SIEM delivery could skip a pull while another database was busy.**  The audit pull waits
  for this database's transactions below its fence, and tells databases apart by matching its
  snapshot to `pg_stat_activity`; a transaction that ended in between matched nothing and was
  taken for a blocker.  The pull answered by asking the view again, which ran the same race,
  and under load some pulls returned nothing though no transaction of the database was
  running; their rows shipped one pull late.  It now asks about the unmatched transactions
  again against a new snapshot only, which is exact.  No audit row was lost or shipped early.
  - **Test:** TAP `067_siem_fence_other_database`, its churn raised so the old pull fails it;
    `check-siem-fence.sh`.

- **An edited enterprise SQL file could be built and installed without its change.**  The
  enterprise extension's script is a bundle generated from `enterprise/sql/`; the default build
  did not regenerate it and the install copied it as found.  The build now regenerates it.
  - **Test:** `check-extension-bundle.sh` (the committed bundle equals what its sources build,
    and the enterprise `all` target builds it).

- **The runtime modules install without pg_trgm or pgcrypto, and the loader stops on an error.**
  `load_runtime_modules.sh` ran every file with its errors hidden, so a database set up from the
  release tarball silently lacked `pdb_sha256`, `pdb_sha1` and three function comments, and
  `pdb_check_version()`, which reports a library and catalog version mismatch, had no SQL
  declaration and could not be called.  The loader now stops at the first failing statement and
  prints it.  `pdb_check_version()` is declared.  The functions that call pg_trgm
  (`pdb_fuzzy_search`, `pdb_fuzzy_search_nodes`, `pdb_fuzzy_search_edges`, `pdb_search_scored`,
  `pdb_find_duplicates`) or pgcrypto (`pdb_sha1`, `pdb_uuidv7`, `pdb_generate_id`) are created
  either way, find the companion in whichever schema it is installed, and otherwise raise an
  error naming the extension to create.  `pdb_sha256` uses PostgreSQL's own `sha256()`.
  `pdb_sha1` is now `STABLE`.  The search module no longer runs `CREATE EXTENSION pg_trgm`
  itself: create it where fuzzy search is wanted.
  - **Test:** `plexaridb_companion_extensions` (each function with the companions absent, then
    with both in a schema on no search path, against pg_trgm's `similarity()`, pgcrypto's
    `digest()` and the published SHA digests of "abc"); the regress template is built by the
    strict loader, so a module statement that fails stops every test.
- **A user Cypher function can be called.**  `pdb_register_cypher_function` stored any name,
  but Cypher refuses an undotted name it does not know before looking for a user function, so
  a function named `greeting` was stored and every call to it failed with UnknownFunction.  A
  user function's name now has a namespace, as in Neo4j: two or more identifiers joined by
  dots (`my.greeting`).  Registering an undotted name is refused with Neo4j's reason ("it is
  not allowed to define functions in the root namespace"), so no user function can take a
  built-in's name.  The registrar is now the C function that checks the body parses as one
  Cypher expression and the parameter count is not negative; a plpgsql copy that stored the
  row without either check had replaced it.
  - **Test:** `plexaridb_cypher_udf` (each function is called and answers; undotted and
    malformed names and an unparsable body are refused), `plexaridb_create_endpoints`;
    `check-expected-udf-calls.sh`, `check-c-entry-shadowing.sh`.

- **`apoc.map.values` answers as APOC's does, in Cypher and in SQL.**  Both forms take
  `(map, keys = [], addNullsForMissing = false)` and list the named keys' values in the keys'
  order.  No keys answers `[]` (the Cypher form answered null; the SQL form, which took the map
  alone, listed every value).  A missing key gives a null entry only when the flag is true (the
  Cypher form always added one).  `plexaridb_apoc`'s two-forms section compares the forms on
  one, two and three arguments, and `check-apoc-two-forms.sh` no longer lists the pair as one
  that answers apart.

- **`properties_set` counts `SET e.k = v` and `REMOVE e.k` as Neo4j does.**
  - A batched SET of a constant counted each node once, not each row. Two rows naming one node counted 1 rather than 2, and `UNWIND` over two equal keys with `MERGE ... SET` counted 2 rather than 3.
  - A null, and a `REMOVE`, counted 1 even when the key was absent. They now count 1 only when they remove the key, whether it was there before the statement or an earlier row set it.
  - The rule holds on every write path, batched or per row, with each path's switch on or off.
  - `plexaridb_cypher_write` checks a table of statements against Neo4j 5.26's answers to the same statements.

- **`DETACH DELETE` under row security gives the documented refusal.**  For a role the
  policies confine, a node joined to a relationship the policies hide reached the store's
  foreign-key error (`23503`, naming the node) after the visible relationships were deleted.
  When another graph held the node's row, the delete went on and left the hidden relationship in
  the graph with an end that is no member.  Both now fail with `42501` ("DETACH DELETE would
  delete a relationship the statement cannot see"), the answer the scoping settings already
  gave, and nothing is deleted.  The graph check reads what the policies hide, so it answers
  only a role holding `DELETE` on `pdb_nodes`.  `check-detach-hidden.sh` (with teeth) holds it.
  - **Test:** `plexaridb_tenant_isolation` (the `w654_` cases, each compared with a superuser's
    answer under `plexaridb.tenant_id`: single and two-node deletes, a named graph, a nested
    Cypher delete in a trigger, a savepoint retry, `FOREACH`, `CALL` and `IN TRANSACTIONS`);
    `test_bolt_auth.py` over Bolt.

- **An error no longer leaves the Cypher planner or the store holding freed memory.**  Several
  session-wide pointers in the planner and executor (the conjunct a reference walk skips, a
  subquery's imported variables, the analyzer's hidden names, the bound relationship set of a
  native chain, a var-length walk's filter, a pushed WHERE's context) were set before a call
  that can raise and cleared after it, so an error there left them pointing into a freed
  statement for the next statement in the session to read.  Each is now passed as an argument, taken before anything can raise,
  or restored in `PG_FINALLY`.  The store's entry buffers moved under `TopMemoryContext` before
  they were attached to their owner, so an error in between leaked them for the backend's
  life; they now move in the statement that stores them.  `check-query-statics.sh` classifies
  every static pointer in src/query and holds each restore to the value saved before the set,
  and `check-long-lived-context.sh` holds the move, both with teeth.
  - **Test:** `plexaridb_plan_cache` (with the cache off, at most one plan context during a
    statement of 200 calls and none between statements, read from
    `pg_backend_memory_contexts`); the two rules.

- **The audit log refuses an id its default did not draw.**  An insert that supplied its own
  `id` could put a hash-chained row below a shard's boundary, where `pdb_audit_verify` never
  counts it, or below a SIEM endpoint's cursor, where it is never delivered.  The chain trigger
  now accepts only the id the session's sequence just drew (its `currval`), which every row that
  takes the default carries.  A duplicate id made from that value is reported by the verifier
  as a fork.  `check-audit-unchained.sh` (with a tooth) holds the check.
  - **Test:** `plexaridb_audit_integrity` (low, negative and huge ids and a session with nothing
    drawn are refused; multi-row, sorted `INSERT ... SELECT` and `COPY` rows pass; the
    duplicate is reported `forked`).

- **`pdb_heavy_edge_coarsen` and `pdb_coarsening_quality` no longer depend on the plan.**  They
  read relationships with no order and met ties between equal weights in read order, so a
  different join or scan could change the answer.  They now read in relationship id order.
  - **Test:** `plexaridb_algo_id_width` (the answer agrees across id widths and the store).

- **An enterprise database restores from `pg_dump` under `ON_ERROR_STOP`, chain intact.**
  `CREATE EXTENSION plexaridb_enterprise` created its own copy of the audit log (table,
  partitions, sequence, id function) when the community module had not, and added the chain
  columns, indexes and trigger at install time.  A dump's restore then created those objects a
  second time and failed (about 30 errors).  The audit log now belongs to no extension.  The
  enterprise install adds the chain through `pdb_audit_integrity_attach()` when the log exists,
  and warns otherwise, as in a restore.  The chain heads, the shard count, the seals and the
  reset record are marked for dump.  So the restored rows keep their hashes, and the next row
  links to the source's tip.  The attach is for a superuser or the extension's owner.
  `scripts/check-enterprise-ownership.sh` (with teeth) refuses an enterprise script that creates
  a module's object or changes one outside the attach.
  - **Test:** TAP `071_enterprise_audit_restore` (a superuser-owned and a non-superuser-owned
    log; runtime partitions, a seal, an open emergency-access marker); TAP
    `069_enterprise_role_keys_restore` now restores with `ON_ERROR_STOP`;
    `plexaridb_audit_integrity` (the objects outside the extension that depend on it).

- **A short Cypher statement can no longer hold a backend for minutes while it is parsed, and the
  parser checks for interrupts.**  Where a construct reads two ways the parser
  tried one reading and, when that failed, read the same tokens again the other way: a subquery
  body as `MATCH` clauses or as a full query, a parenthesis as a pattern or as an expression.  A
  choice nested inside such a trial was tried both ways once per enclosing trial, so the parse
  time doubled with each nested `EXISTS { MATCH ... }` whose body was more than `MATCH` clauses
  or held a syntax error, and grew faster still with each level of `(({a:`.  The parser checked no interrupts, so neither a cancel nor the timeout
  stopped it.  A full query now goes on from the `MATCH` clauses already read, a parenthesis
  keeps the reading decided for it, and the lexer and the parser's recursive entry points call
  `CHECK_FOR_INTERRUPTS()`, so a cancel or `statement_timeout` reaches a parse.  A body that goes
  on past its `MATCH` clauses no longer counts them toward the clause nesting limit of 64, so such
  bodies nest as deep as the stack allows, as `MATCH`-only bodies already did.
  `scripts/check-fuzz-step-bound.sh` holds those checks in place and holds every
  fuzz harness that parses to a step bound linear in its input, so a parse whose work grows
  faster than its input is a fuzz finding (teeth in `check-rule-teeth.sh`).
  - **Test:** `plexaridb_cypher_dos_guards` section 15: each shape nested 30 deep parses, or
    fails with its syntax error, within a loose time bound; bodies nested 100 deep parse.  The
    interrupt checks are held by the rule, not by a test.  The fuzz corpus keeps a seed of each shape, which fails the replay under the
    old parser.

- **A direction or sort order the function does not understand is refused.**  The SQL
  functions taking a direction or sort order as text compared it with one word and read
  everything else as the other value: `pdb_adjacency_list(n, 'outgoing')`, `'both'`, a typo or
  NULL returned the incoming relationships, `pdb_has_cycle('directd')` looked for an undirected
  cycle, `pdb_mem_project_dijkstra` read `'outgoing'` as both ways and `pdb_traversal_cursor`
  read `'out'` as both, and the sort helpers read any word but the one they tested for as the
  other order.  Every
  such function now takes `'outgoing'` or `'out'`, `'incoming'` or `'in'`, and `'both'` (or
  `ASC`/`DESC`, or `pdb_has_cycle`'s `'directed'`/`'undirected'`) in any letter case, raises
  `invalid_parameter_value` naming the accepted values on anything else, and documents what NULL
  means.  `pdb_adjacency_list` gained `'both'`.  `pdb_iddfs`, `pdb_iddfs_find` and
  `pdb_dfs_unique`'s path and no-uniqueness modes read an incoming relationship under `'both'`
  as reaching the node it started from, so `'both'` answered as `'outgoing'`; they now reach
  its other end.  `scripts/check-direction-args.sh` (with teeth) fails on a function with such a
  parameter that does not check it.
  - **Test:** `plexaridb_errors` (every such function, found in the catalog: each value, its
    other spellings, a typo and NULL; the adjacency list, sampled neighbours, iterative deepening
    and both depth-first modes against a recursive query over `pdb_edges` per direction).

- **The audit verifier reports rows the hash chain never saw.**  `pdb_audit_verify` reached rows
  through an inner join on their shard, so a row inserted while `pdb_audit_chain_trg` was dropped
  or disabled, which has no shard and no hash, was never counted and the chain read as intact.
  The verifier now reports such a row as `unchained`, a row given chain fields by hand that
  copies its shard's tip as `forked`, and, with no row broken, a missing, disabled or conditional
  chain trigger on the table or any partition as `unguarded`.  The trigger is enabled always, so
  `session_replication_role = replica` no longer skips it.  `pdb_audit_check_and_alert` alerts on
  all three and writes its marker only while the trigger is in force.  `pdb_audit_seal_export`
  and `pdb_audit_chain_reset` refuse to run while the trigger is out of force, and the seal
  refuses over an unchained row.  `pdb_siem_pending_batch` warns while the trigger is out of
  force and stops its batch before an unchained row, raising when a batch would start at one,
  until `pdb_audit_chain_reset(reason, true)` re-anchors past it.
  `scripts/check-audit-unchained.sh` holds these readers to the check.

- **A statement of many thousands of clauses raises an error instead of crashing the backend, and
  every recursive walk over a Cypher statement checks the stack depth.**  A chain of `WITH`,
  `CREATE`, `SET`, `WITH DISTINCT` or `UNION ALL` clauses some ten thousand long killed the
  backend with a segmentation fault: the planner's column-pruning pass recursed once per plan
  operator with a large stack frame and no depth check.  The parser also builds a chain of `OR`,
  `AND` or `+` in a loop, so a long chain reaches the analyzer, the planner and the executor as a
  tree as deep as the chain is long.  Over a hundred walks over the statement or its plan had no
  depth check and survived only while their frames stayed small.  Each now raises "stack depth
  limit exceeded" (SQLSTATE 54001).  The column-pruning pass, the semi-join marking, the row
  estimates, the pushed-WHERE renderer and the subquery WHERE translator keep their per-node work
  out of line, so the new checks do not lower the depth a statement may reach in any clause or
  expression shape compared against the previous build.  The walks that visit an expression
  through a callback, the aggregates that walk a nested list or map (`sum`, `avg`, and `collect`
  and `count` with `DISTINCT`) and the access-control rewrites check the depth too; a `DISTINCT`
  aggregate over a list nested more than about 14,000 levels deep now raises 54001 where it ran
  before. `scripts/check-algo-recursion.sh` no longer lists exceptions under `src/query/`.  It
  builds the call graph of `src/query/`, a function passed as a callback counting as a call from
  the function it is passed to, and fails when a cycle of calls has no function that calls
  `check_stack_depth()` before its first call into the cycle (teeth in `check-rule-teeth.sh`).
  - **Test:** `plexaridb_cypher_dos_guards` section 8 (e): chains of those clauses run at 1,000
    and raise 54001 at 50,000 (the previous build crashed the backend there); (d): a chain of
    `OR`, `AND` or `+` in WHERE, WITH ... WHERE, RETURN, SET, MERGE, ORDER BY, list and map
    literals, a list comprehension, CASE, a pattern's property map, EXISTS and COUNT subqueries,
    EXPLAIN and PROFILE runs at 1,000 terms and raises 54001 at 50,000; (f): a million-term `OR`
    chain in WHERE, RETURN and SET raises 54001; (g): `sum`, `avg`, `collect(DISTINCT)` and
    `count(DISTINCT)` over a list nested 1,000 levels deep run, and at 20,000 raise 54001.

- **A Cypher statement that fails while it is parsed or planned no longer leaks its plan
  context.**  The statement was parsed and planned in a context made under `TopMemoryContext`,
  which only the plan cache's store or an explicit delete on a parse or plan error freed:
  stack depth exceeded, a cancel or running out of memory in between left it for the life of
  the backend, so repeated failures grew the backend's memory without bound.  The context is
  now the call's own until the cache stores the plan, which moves it under
  `TopMemoryContext`; a plan the cache declines is freed with the call too.  Leiden's subgraph
  and the store's delta indexes are built the same way.  `scripts/check-long-lived-context.sh`
  fails a context made under `TopMemoryContext` or `CacheMemoryContext` into a local variable
  (teeth in `check-rule-teeth.sh`).
  - **Test:** `plexaridb_cypher_dos_guards` section 14: twenty failed statements leave no plan
    context, read from `pg_backend_memory_contexts`.

- **A malformed Cypher statement no longer crashes the backend by reading its own freed error
  message.**  The parser and the planner write their error message into the temporary context
  they are given, and every caller deleted that context before raising the error: the message
  was copied while the context was still current, or not copied at all, so the error formatted
  freed memory.  A large enough failed statement crashed the backend with a segmentation fault,
  through `pdb_cypher`, `pdb_cypher_profile`, `pdb_cypher_labels`, `pdb_cypher_parse_check` and
  a user-defined function whose stored body does not parse.  Each caller now copies the message
  into its own context before the delete.  A `COLLECT` subquery built its list from rows in its
  planning context and flattened the list after deleting that context, so a large result could
  read freed memory too; it is flattened first.  `scripts/check-context-delete-use.sh` fails a
  variable made in a context and read after the function deletes or resets that context (teeth
  in `check-rule-teeth.sh`).
  - **Test:** `plexaridb_cypher_dos_guards` section 13: eighteen nested `EXISTS` around a syntax
    error (crashed the backend before), and a parse or plan error after a 20,000-element list
    through each entry point, report their message intact; a `COLLECT` of 20,000 strings and of
    2,000 maps reads back intact.

- **A removal of a row nested inside a delete of the same row leaves the delete intact.**  A
  trigger on the graph tables that called `_pdb_membership_remove` during a Cypher `DELETE` or
  a SQL delete helper of the same row took the delete's registration of the row away: the
  delete then failed with an internal error ("proven departed but was never registered"), or,
  when the nested removal ran first, reported success and left the node and its relationship
  in no graph, uncollected.  A restricted session's own relationship delete was refused.  Each
  delete now registers its rows under a token of its own, a nested removal leaves the entry to
  the delete that made it, and a nested removal that takes the row out first proves it for the
  enclosing delete to collect.  `scripts/check-membership-writers.sh` (with teeth) fails a
  registry call whose token the function did not take for itself.
  - **Test:** `plexaridb_membership_bit` (DETACH DELETE, `pdb_delete_node_in_graph` and a
    relationship's DELETE, as the owner and as a restricted tenant, with the nested removal
    fired from either table, against the same delete with no trigger).

- **A delete takes out only a member of the graph it deletes from.**  `DELETE` and
  `DETACH DELETE` of a map naming an `_id`, `pdb_delete_node_in_graph`,
  `pdb_delete_edge_in_graph` and the APOC delete helpers removed the statement graph's
  membership and then collected any row left in no graph, so a row that was already in no
  graph was deleted and counted.  Each now proves, under the row lock, that the row was a
  member before it collects the row or touches the node's relationships; the SQL helpers
  return false, with nothing changed, for a non-member.  A node the caller's row security
  hides is left alone, with the answer an id that does not exist gets.  The collection
  primitives `pdb_scope_gc_node` and `pdb_scope_gc_edge` refuse an id no delete of the
  transaction proved departed, and `scripts/check-delete-membership.sh` (with teeth) lists
  every direct delete of node or relationship rows in `src/` with its membership guard.
  - **Test:** `plexaridb_membership_bit` (every delete entry point against the scoped
    `MATCH ... DELETE`, in the default graph, under `USE` and with a single graph, and a
    tenant's delete of a hidden node), `plexaridb_scope_gc_safety` (the refusal), and the
    fast-path differential's policies pass (a delete naming a hidden node answers as one
    naming no node).

- **`db.labels()`, `db.relationshipTypes()`, `db.propertyKeys()` and
  `db.schema.visualization()` list what `MATCH` sees.**  They applied the scope settings but
  not the graph membership: a node taken out of the default graph still lent its labels, keys
  and relationship types, and under `USE` of a named graph they listed every graph's.  They now
  read the statement's graph, a relationship only beside two of its nodes, and the count store
  only while it is the whole graph.  `scripts/check-scope-tiers.sh` (with teeth) now fails a
  reader that renders the scope without the membership, unless it gives the reason.
  - **Test:** `plexaridb_membership_bit` (each procedure against the equivalent `MATCH`, with
    the departure marker set and under `USE` of a named graph).

- **The graph functions written in SQL answer for one graph, and only over visible nodes.**
  SQL and PL/pgSQL bodies read `pdb_edges`, `pdb_edges_topology` or
  `pdb_edges_undirected` directly. They answered over every graph at once and ignored the
  row-security rule that the graph store applies, which admits a relationship only when both
  of its nodes are visible to the caller. Among them were `pdb_graph_density`, the
  neighbour lists and traversals, similarity, `pdb_schema_overview`, `pdb_estimated_counts`,
  `pdb_metrics`, seeded label propagation, the streaming embeddings, the `pdb_rerank` degree
  boost and the APOC readers' views. They now read through new inlinable SQL scope helpers
  (`plexaridb._pdb_scope_topology`, `_pdb_scope_edges`, `_pdb_scope_edges_undirected`,
  `_pdb_scope_nodes`), which apply graph membership and the both-ends rule exactly as the C
  readers do. The helpers ask for the graph at each execution, so a kept plan follows
  `plexaridb.current_graph` and a Cypher `USE`.
  - The export and report functions that take a graph id still read every graph when given
    NULL, now with the both-ends rule.
  - `pdb_constraint_violations`, `pdb_ranking_dangling_edges`, `pdb_ranking_cleanup_dangling`,
    `pdb_reserved_key_check`, `pdb_scope_check` and `pdb_list_ttl` raise an error for a
    caller whose node reads row security restricts. To them, a hidden node looked like a
    missing one.
  - A SQL graph reader refuses under a graph projection's restriction.
  - The writers, administration functions, integrity checks and storage reports read every
    graph and are documented as not row security aware.
  - `scripts/check-sql-edge-scope.sh` (with teeth) fails on a SQL body that reads the
    relationship tables outside the helpers and is not classified with its reason.
  - **Test:** `plexaridb_multigraph` (each function asked in two graphs, the helper's
    graph argument, a kept plan across a graph change, the plans, the NULL-graph functions,
    planted relations and operators, the projection refusal) and `plexaridb_rls_node_only`
    (density now agrees with the endpoint rule; no function names a hidden node; the
    refusals; kept plans across `SET ROLE`; the ordering case; a definer wrapper).

- **A geospatial predicate no longer fails or drops rows when it is pushed below a hop.**  A
  `point.withinBBox`, `point.withinDistance` or `point.distance` predicate was written into the
  plan as SQL over a fixed alias that the scan-and-hop fusion, the multi-hop collapse and an
  unfiltered scan do not join, so those queries failed with "missing FROM-clause entry for table
  n" at the default settings; the range also dropped rows across the antimeridian and near a
  pole.  The plan now keeps the range as numbers and each statement renders it under its own
  alias, keeping every row the predicate keeps.  A one-hop or chained count with a filter on the
  far end, which failed the same way with two pushdown switches off, now answers too.  The range
  is now computed from the property's JSON number, so an expression index on
  `(properties->>'lat')::float8` no longer serves it; that is accepted, since no install
  carries such an index.  `scripts/check-filter-alias.sh` (with teeth) fails on any SQL
  fragment rendered under an alias its statement does not give the node.
  - **Test:** `plexaridb_geospatial` and `plexaridb_count_pushdown` (each shape against the same
    question in plain SQL, on the whole graph, under row security and with the departure marker;
    they fail before with the missing-FROM error).

- **`ANALYZE GRAPH` returns its status row, and counts only the graph's own rows.**  The
  command built a row with the node count, the relationship count and the average degree, but
  `pdb_cypher` returned the rows only of the commands it listed, and `ANALYZE GRAPH` was not
  among them: it returned nothing.  The counts also took in a node a trusted session had taken
  out of the default graph, and its relationships.  Every database command is now named in one
  place, and `scripts/check-command-results.sh` (with teeth) fails on a command left out, a
  command with no test row, or a write named as a command.
  - **Test:** `plexaridb_cypher_database` (each command's rows and keys),
    `plexaridb_membership_bit` (the counts against plain SQL with the departure marker set and
    under a node-only row-security policy) and `plexaridb_plan_cache` (the row, where it
    recorded none).
- **Rate limits and the break-glass limit follow the role, not its name.**  The core's
  `pdb_rate_limits` and `pdb_rate_log`, and the enterprise extension's break-glass actors and
  markers, named a role by its name.  A renamed role escaped its rate limit and its limit of
  three open emergency-access markers.  A new role created under an old name inherited the
  limit, and could close the old role's markers.  Each now holds the role's identifier
  (`regrole`, and `actor_id` in each marker).  A limit naming a missing role is refused.  A
  dropped role's rows are swept by `pdb_set_rate_limit` and `pdb_rate_log_cleanup`, and the
  enterprise rows by `pdb_role_rows_sweep()`.
  - **Test:** `plexaridb_cypher_hardening` (the rate limits) and `plexaridb_break_glass` (the
    markers): a rename keeps them, and a new role under an old name gets neither.
  - **Rule:** `scripts/check-role-keys.sh` now reads the core's SQL too.
  - **Behaviour change:** `pdb_check_rate_limit` and `pdb_set_rate_limit` raise for a role that
    does not exist; the check used to answer "no limit configured" for any name.
- **The edge-type quota follows the role, not its name.**  `pdb_edge_types.registered_by`
  held `role:<name>` or `tenant:<id>`.  A renamed role started its quota again, and a role
  created under a dropped role's name started charged with its types.  The column is now two:
  `registered_tenant` and `registered_role` (`regrole`), at most one of them set.  A dropped
  role's types keep their ids, and the next registration releases their charge.
  - **Test:** `plexaridb_edge_type_registry`: a rename keeps the charge, a new role under an
    old name starts uncharged, a dropped role's charge is released, and a tenant's is
    unchanged.
  - **Rule:** `scripts/check-role-keys.sh` no longer exempts the column; it accepts a sweep
    that releases a role, for tables whose rows outlive their role.
  - **Behaviour change:** a COPY of `pdb_edge_types` into another cluster needs the charged
    roles to exist there, or must leave `registered_role` out.
- **A disconnect hook follows the role that registered it, not its name.**
  `pdb_disconnect_queries.registered_by` was a name, and a session ran every hook stored under
  its role's name.  So a new role created under a dropped role's name ran the dropped role's
  stored SQL with its own rights, and a renamed role's hooks stopped running.  The column is now
  the role's identifier (`regrole`), and 0 (PUBLIC) is refused.  When the Bolt server forgets a
  session, it also sweeps the hooks of dropped roles; the owner can run that sweep by hand with
  `_pdb_disconnect_rows_sweep()`.  A role granted write access to the table writes only its
  own hooks: it can neither store a hook under another role nor change, remove or truncate
  another role's.  Grant it SELECT, INSERT, UPDATE and DELETE, never TRIGGER.
  - **Behaviour change:** a hook runs only in the cluster where it was registered.  It carries
    the cluster's system identifier, so a dropped role's hook restored into another cluster,
    where its bare number may name another role, runs for no one.  Hooks must be registered
    again after `pg_upgrade` or a move to another cluster.  Rate limits carry over.
  - **Test:** `plexaridb_tenant_isolation`: a renamed role's hook runs, a new role under the old
    name runs none, a dropped role's hook is swept, and forged writes (through a grantee's own
    trigger too), TRUNCATE and foreign stamps are refused.  `test/tap/t/070_disconnect_hooks_restore.pl` covers a restore into the same
    cluster and into another one, and `pg_upgrade`.
  - **Rule:** `scripts/check-role-keys.sh` no longer exempts the column.  A table holding SQL
    that runs as a role must refuse 0, carry the stamp and guard its writers.

- **Grants and property masks follow the role, not its name (enterprise).**  The label grants,
  relationship grants and property masks named a role by its name.  Renaming a role took away
  its masks, so it read unmasked, and a new role created under a dropped role's name inherited
  its grants.  Each row now holds the role itself (`regrole`), resolved when the row is
  written, and pg_dump writes it as a name.  A grant or mask naming a missing role is refused,
  and so is a grant to `public`.  The rows of a dropped role match nothing and are swept by
  the next grant or mask write, or by `pdb_role_rows_sweep()`.  The three tables are now
  included in pg_dump; before, a restore brought them back empty.
  - **Test:** `plexaridb_rbac`, the last section: a rename, a new role under an old name, a
    dropped role's rows swept, a role's own `DROP OWNED BY` leaving it masked;
    `069_enterprise_role_keys_restore.pl`: pg_dump and restore, and pg_upgrade.
  - **Rule:** `scripts/check-role-keys.sh`.
  - **Behaviour change:** `pdb_grant_label` and `pdb_grant_relationship` refuse `'public'`; such a
    grant used to be stored and match no role.

- **Property masking holds beside row security, and SET ROLE can only add masks
  (enterprise).**  The documented masking view was owned by whoever created it, usually a
  superuser, so it read past row security and showed a masked tenant every row; the
  `security_invoker` alternative needs the tenant's SELECT on `pdb_nodes`, where the properties
  read unmasked.  The guidance is now an owner-rights `security_barrier` view owned by a NOLOGIN
  role with no members that row security binds (enterprise/docs/property-masking.md), and
  `pdb_masking_view_check(view)` reports each of its conditions on a live install.
  `pdb_apply_property_mask` runs with the caller's rights and applies the masks of both
  `current_user` and `session_user` (through `pdb_my_property_masks`): a pooled login that sets
  its role to a tenant is masked, and no login sheds its own masks with `SET ROLE`.  A superuser
  reads unmasked only when both roles are superusers.  Relationship properties are not masked.
  - **Test:** `plexaridb_rbac`, the last section: the nine cases, each under
    `SET SESSION AUTHORIZATION`.
  - **Rule:** `scripts/check-masking-views.sh`.

- **A database's new owner gets the row security of `pg_database_owner` through the store filter
  too.**  `pg_database_owner`'s one member is the database's owner, by `pg_database.datdba`, and
  the store filter's kept plans did not notice `ALTER DATABASE ... OWNER TO`: a policy hiding rows
  from `pg_database_owner`, read in a sub-select, kept answering as before the change for the new
  owner.  The role digest now records which role owns the database, and a change to
  `pg_database` is weighed like a role change.
  - **Test:** the isolation spec `visibility_role_changes`, fifth permutation (fails before:
    the new owner still saw the row).

- **A two-hop pattern probe no longer passes a NULL array to `qsort`.**  When one end of
  `(a)-[:T1]->()<-[:T2]-(b)` had no relationships in the store, the meet probe sorted a NULL
  array of no elements, which C does not allow (a sanitizer reports it, and an optimizer may rely
  on it).  It now answers no path before sorting.  `scripts/ci/lint.sh` fails on any cppcheck
  null-pointer finding not exempted with its reason (`scripts/ci/cppcheck-null-exempt.txt`).
  - **Test:** `plexaridb_cypher_expand_cache` (the meet with a node that has no run, by the
    probe and the per-row SQL alike).

- **A role change in another database no longer drops the store filter's kept plans.**  The
  store's row filter keeps the plan of a policy's sub-select across statements, and dropped
  every kept plan at any change to the role catalogs, which all databases share: any
  `CREATE ROLE`, `DROP ROLE` or `GRANT` anywhere in the cluster replanned every session's
  filters.  A role change now drops them only when a user they were made for has other
  attributes (superuser, `BYPASSRLS`) or memberships than before; a membership granted to the
  reading role, or `BYPASSRLS` given to it, still plans again.
  - **Test:** the isolation spec `visibility_role_changes`; `check-shared-catalog-callbacks.sh`
    (with a tooth) fails a cache callback on a shared catalog that is not limited this way.

- **The docs site builds without a private benchmark run.**  The hybrid table on the benchmark
  page was generated from a raw run under `bench/comparisons/results/`, which git ignores, so a
  fresh clone, a lane worktree or the public mirror could not build the site.  It now reads a
  tracked record, `bench/comparisons/hybrid_sf100_2026-09-16.json`, holding the run's rows
  unchanged; the table does not change.  The generator names a missing record instead of
  failing on the file.
  - **Test:** `scripts/ci/docs.sh` in a checkout without the run; `check-bench-records.sh`
    (with a tooth) fails a table whose record git does not track.

- **DDL on a topology graph's source tables is refused or followed, never silent.**  A dropped
  source kept serving its nodes, relationships and counts; a dropped or renamed property
  column failed every read of the label with the text of a generated query; a key's type
  change renumbered every node at the next refresh.  Each source table now has an anchor, a
  view in the new schema `plexaridb_sources` that returns no row and holds PostgreSQL to the
  columns the graph reads.  A plain `DROP TABLE`, `DROP COLUMN` or `ALTER COLUMN TYPE` of
  such a column is refused with PostgreSQL's own message.  With `CASCADE`, the table, the
  relation or the property leaves the graph in the same transaction.  A column rename is
  followed, and a property keeps the name Cypher reads it by.  New:
  `pdb_adaptive_source_release` / `pdb_adaptive_source_bind` around an intended change,
  `pdb_adaptive_source_unregister` for one table, and `pdb_adaptive_anchors_orphaned` /
  `pdb_adaptive_anchors_drop_orphaned` for anchors a restore brings back without their
  graph.  A read, a refresh or a bind of a table whose change the event triggers missed
  refuses with a named error.
  - **Test:** `plexaridb_topology_ddl` (a case per DDL; `scripts/check-topology-ddl.sh`, with
    teeth, fails a DDL with no case and a registration that makes no anchor); the isolation
    spec `topology_ddl`; TAP `068_topology_anchor_restore`.

- **SIEM delivery is no longer held back by another database's transactions.**
  `pdb_siem_pending_batch` ships audit rows up to its fence once no transaction of its own
  database with a lower id is running, and it told databases apart by matching each running
  transaction to `pg_stat_activity`.  A transaction that ended between that list's snapshot and
  its read of the view, or that began after an earlier read of the view in the same
  transaction, matched nothing and held the fence, so a pull now and then returned no batch
  while another database was busy.  The blocker list now reads the view fresh, and the pull asks
  again in a statement of its own before holding the fence.
  - **Test:** TAP `067_siem_fence_other_database` (a pull after an earlier read of the view
    ships past another database's transaction; 1,500 pulls beside four sessions committing in
    another database all ship).

- **A self-loop no longer writes past a node's neighbour list.**  `pdb_node2vec_walks`,
  `pdb_node2vec_cooccurrence`, `pdb_biconnected_components`, `pdb_block_cut_tree`,
  `pdb_overlap_communities` and the tree measures keep each node's neighbours in a row of one
  slot per node and listed a self-loop twice, so a node next to every other node and to itself
  overwrote the next node's first neighbour, or wrote past the array for the last one.  A
  self-loop is now one neighbour there.
  - **Test:** `plexaridb_algorithms` (a triangle with a self-loop on its last node);
    `check-dense-row-fill.sh` and its tooth in `check-rule-teeth.sh`.

- A float divided by zero, a float overflow and `toFloat('Infinity')` gave null; they give
  `Infinity` or `-Infinity`, as Neo4j does, and a float remainder by zero gives `NaN`.  Over Bolt,
  a row holding `NaN` (`RETURN sqrt(-1)`) reached the driver as one column named `result`
  holding the row's text; `NaN` and the infinities now arrive as floats in their own columns,
  and a row the server cannot read is an error rather than a reshaped row.  `toFloat` no
  longer takes `'inf'`, `'nan'` or `'infinity'`, which Neo4j does not.  Storing one of these
  values as a property raises an error naming the property in place of a JSON parse error.
  An unaliased float literal keeps its form in the column name (`1.0 / 0`, not `1 / 0`).

- **`pdb_adaptive_graph_auto_register` skips a table it cannot register instead of stopping.**
  A table whose key type registration refuses, or whose key its replica identity does not cover,
  is skipped with a `WARNING` naming the table and the reason, along with the foreign keys from
  or to it; the rest of the schema is registered.  Both `pdb_adaptive_graph_auto_register` and
  `pdb_adaptive_graph_auto_register_incremental` return a new `skipped_tables TEXT[]` column.
  - **Test:** `plexaridb_adaptive_graph` (a schema with one good table, a `timestamp`-keyed
    table and a table without a primary key: the good one is registered, the other two warn and
    are listed).  Before the fix the call raised on the `timestamp` table and registered
    nothing.

- **An adaptive graph's key spells one way.**  A change reaches its node by the text of the row's
  key, and the change triggers (jsonb), the WAL apply worker (the type's output function) and
  the sync (a cast to text) spelled some types differently: a `timestamp` key logged as
  `2026-01-01T10:00:00` matched no node keyed `2026-01-01 10:00:00`, and a topology graph's
  `char(n)` key logged with its blanks matched none keyed without them, so a deleted row kept
  its node.  Registration in both modes, and the C registration, now admit only integer,
  `numeric`, `text`, `varchar`, `uuid` and enum keys and domains over them, whose text every
  writer spells alike under any setting; `timestamp`, `date`, `timestamptz`, floats,
  `char(n)` and `boolean` keys are refused.  `scripts/check-adaptive-key-text.sh` (with
  teeth) holds every node registration to the gate and lists every writer of key text.
  - **Test:** `plexaridb_adaptive_graph` (the refusals; every admitted type spelled alike under
    changed `DateStyle`, `TimeZone` and `extra_float_digits`, and the check seeing the refused
    ones differ; a delete reaching a node keyed on a domain); `plexaridb_topology_key`
    (`char(n)` refused); TAP `060_wal_apply_drain.pl` (the worker's keys are the sync's, and
    its deletes take their nodes).  Before the fix a `timestamp` or `timestamptz` table's
    deleted row kept its node after `pdb_adaptive_graph_refresh_incremental`.

- **Contributor tools.**  `tools/add_search_path.py` rewrote any statement that mentioned
  CREATE FUNCTION, a comment before a table or view included; it now rewrites only
  statements that are one.  `tools/check_sql_duplicates.py` read an unnamed `double
  precision` (or `character varying`, `timestamp with time zone`) parameter as its last
  word.  `tools/cypher_differential.py` exited 0 when a single `--query` mismatched, and
  without the neo4j driver marked every query an error silently; it now exits 1 on any
  mismatch and stops with status 2 when the driver is missing.  `tools/sanitizer_smoke.sh`
  ended at a failing smoke query before its reports (and with the server still running),
  and loaded the modules without `MODULE_PATHNAME` or the generated SQL; it now reports and
  stops the server first, and loads them with `scripts/load_runtime_modules.sh`.
  - **Test:** `test/test_tools.py`, run by the gate.
- **The reference SIEM worker's auth header and Elasticsearch errors (enterprise).**  A
  `splunk_hec` endpoint with no key was sent an empty `Authorization` header; none is sent
  now.  An Elasticsearch `_bulk` response with `"errors": true` (HTTP 200) was acknowledged
  as delivered; it is now a failed delivery naming the first item's error.
  - **Test:** `enterprise/tools/siem_worker/test_siem_worker.py`, run by the gate.
- **Syslog priority and the retention dry run (enterprise).**  `pdb_siem_format_event`'s
  `syslog_rfc5424` lines carried priority `<118>` (facility 14, log alert); they now carry
  `<110>`, facility 13 (log audit) at severity 6.  `pdb_audit_retention`'s dry run left the
  partition straddling the cutoff out of `oldest_kept`, though a real run keeps it; both now
  report the same row.
  - **Test:** `plexaridb_audit_siem` (`syslog_format_ok`); `plexaridb_audit_retention`
    (`dry_run_keeps_straddling_row`).
- **Raising the audit chain's shard count (enterprise).**  Raising `shard_count` in
  `pdb_audit_chain_config` left the new shards without head rows, so every audited write that
  hashed to one failed with "pdb_audit_chain_head shard N not initialized".  Changing the
  row now seeds the missing heads in the same transaction.
  - **Test:** `plexaridb_audit_integrity` (a raised count, writes on the new shards, verify).
- **SIEM delivery lost late-committing audit rows and sent batches twice (enterprise).**
  `pdb_siem_pending_batch` shipped every row above its cursor, an audit id; a transaction
  that committed a lower id after a higher one was shipped was never shipped.  It now ships
  only up to a fence that every transaction able to hold a lower id has passed, so a row
  ships on the pull after the one that first sees it.  The id column's default is now the
  core audit module's `pdb_audit_next_id()`, which takes the transaction id before the id from
  a `CACHE 1` sequence, so the fence holds for inserts straight into a partition, `COPY` and
  replica mode; the enterprise extension owns neither, so `DROP EXTENSION
  plexaridb_enterprise CASCADE`, the documented uninstall, removes only the hash chain trigger
  from the core table and leaves the audit log writable, and install and every
  pull refuse an id sequence caching more than one id.  Transaction ids are compared as `xid8`.  A
  transaction left open with a transaction id holds shipping back (a delayed row beats a
  skipped one): `pdb_siem_status` and `pdb_siem_metrics` name the oldest such transaction
  (`fence_blocker_pid`, `_xid`, `_gid`), `pdb_siem_metrics` reports `stalled` and each pull
  warns once it has waited past the endpoint's `fence_warn_seconds` (300 by default), and a
  pull from a transaction that already has an id warns that the fence was not renewed.
  A pulled batch is leased to its worker (the endpoint's `lease_seconds`, 300 by default,
  above 0 and at most a day): a second worker gets nothing instead of the same batch.  Each
  pull returns a `lease_token`, and `pdb_siem_ack_batch` takes it as its second argument; an
  acknowledgement from a worker whose lease was handed out again is refused, so a late NACK
  neither counts as a retry nor dead-letters.  Delivery is at least once after a lease runs
  out.  `pdb_siem_replay` writes the endpoint row before reading the batch, so a second
  replay is refused, or under repeatable read fails to serialize, instead of staging the
  batch twice.  New columns: `pdb_siem_endpoints.fence_id`, `fence_xid` and `fence_at`,
  `pdb_siem_delivery_log.lease_until` and `lease_token`.
  - **Test:** isolation `siem_delivery` (late commit, two workers, two replays under read
    committed and repeatable read, an idle session holding the fence);
    `plexaridb_audit_siem` (stale lease token, `lease_seconds` bounds, a prepared transaction
    holding the fence, the id default on every partition, the cache refusal);
    `test_siem_worker.py` (the worker passes the token and treats a refusal as a lost lease);
    TAP `061_enterprise_drop_keeps_audit.pl` (the drop keeps the core default and sequence).
- **A signed token whose payload is not JSON (enterprise).**  `pdb_jwt_verify_rs256` caught
  `jsonb_in`'s error and flushed it without a subtransaction, returning with the memory
  context on PostgreSQL's error context.  It now checks the payload without raising and answers
  NULL.  So does a signed payload that is not an object, holds a NUL (the text before it
  was read alone), is not valid in the database encoding, nests arrays and objects past 100
  levels (deep enough, the parser exhausted its stack and raised), or spells a number past
  1,000 characters or an exponent past 1,000 (before PostgreSQL 16, numeric input raised).
  The test tokens' generator always changes a signature character for `TAMPERED`
  (replacing the last three with `AAA` did nothing when they already were).
  - **Test:** `plexaridb_license_check` (`NOT_JSON`, `NOT_OBJECT`, `NUL_INSIDE`, `BAD_UTF8`,
    `BIG_EXPONENT`, `DEEP`); `check-error-swallow.sh` refuses a
    flushing catch under `enterprise/src`, with teeth in `check-rule-teeth.sh`.

- **A property-filtered graph view drops no neighbors reached by an incoming edge.**  An edge
  predicate other than a single edge type read only the source node's outgoing edges, while the
  view's neighbors are undirected, so `pdb_graphview_filter_neighbor_count` missed every
  neighbor on an incoming edge.  It now reads both directions.
  - **Test:** `plexaridb_graphview_filter` TEST 11b (read 1 and 0 before the fix, 2 and 1 after).

- **Function descriptions and server messages say what holds.**  Descriptions (`COMMENT ON`)
  named store format versions, test fixtures, a benchmark timing, a router that does not exist
  (`pdb_cypher_labels`), a function that is not here (`pdb_graphrag_search`), a TRUNCATE that
  `pdb_graph_bulk_load` does not run, and kept nodes that `pdb_drop_graph` deletes;
  `pdb_bfs_traversal` gave its default direction as outgoing (it is both).  Log messages carried
  version tags, and `CREATE PROCEDURE ... AS` promised a body "not yet supported".  Each now
  states the behavior.  `scripts/check_comment_hygiene.py` reads `COMMENT ON` bodies in
  `sql/extension/` and `sql/modules/` and message format strings in `src/` (elog, errmsg,
  errdetail, errhint and their kin, and the Cypher parser's errors) for the same citation, history, timing and label classes,
  a bare version tag included, at a baseline of 0.
  - **Test:** `check-ticket-refs.sh` (baseline 0), with teeth in `check-rule-teeth.sh` (a
    version tag and a timing in a description, a version tag in a log message, history in an
    error message).

- **`pdb_gds_link_prediction` scores only its projection; `pdb_error_codes()` lists every
  code; subgraph names fold to lower case.**  Link prediction scored every pair of the whole
  graph, whatever projection it was given; it now scores the projection's unconnected pairs,
  with the same formula, and its description says so (no model is trained).
  `pdb_error_codes()` was missing `PDB.Limit.DegreeCap` and `PDB.Arithmetic.IntegerOverflow`;
  `scripts/check-error-codes.sh` now holds it to `src/include/pdb_error_codes.h`.  A mixed-case
  subgraph name created lower-case tables that `pdb_subgraph_stats` and the duplicate check then
  looked up under the mixed-case name; the name is folded once, and is at most 43 characters so
  the two table names cannot be cut to one identifier.
  - **Test:** `plexaridb_gds_compat` (a five-cycle projection beside better-scored outside
    nodes), `plexaridb_error_codes`, `plexaridb_edge_cases` (mixed case, 43 and 44
    characters); `check-error-codes.sh` with teeth in `check-rule-teeth.sh`.

- **The WAL apply worker loses no delete to the replica identity, and no
  decoded update to an out-of-line value.**  A deleted row is decoded as its
  replica identity only, so a node keyed on a column outside it was never
  removed: registration (`pdb_adaptive_graph_create`, `_create_topology`,
  `_create_c`) now refuses such a key, naming the column; the primary key, a
  `REPLICA IDENTITY USING INDEX` on the key, or `REPLICA IDENTITY FULL` is
  accepted.  A change that still arrives without its key (the identity changed
  after registration) logs no row, where a composite key logged a
  separator-only key, and the worker warns once per table.  An UPDATE leaving
  a TOAST-stored column unchanged made the decoder fail on every later read of
  the slot, so the worker stopped applying changes and the slot held WAL; the
  unchanged column is now left out of the decoded row.  The worker's
  "disabled at runtime" branch is gone: the setting takes effect only at start.
  - **Test:** TAP `060_wal_apply_drain.pl` (refusals, deletes under each
    identity, the out-of-line update, the keyless delete and its one warning);
    `plexaridb_adaptive_graph` (the refusal in each registration).

- **Cypher: zoned temporal order, procedure signatures, `round()`'s mode, MERGE's REMOVE
  label message.**  A datetime or time with a zone name (`[Europe/Berlin]`) compared as if
  its zone were UTC, so zoned values ordered by wall clock; the zone's offset at that local
  time (daylight saving included) now places it, and a name the time zone database does not
  know raises an error when compared.  `CREATE PROCEDURE` signatures accept a nullable type
  (`INTEGER?`, recorded in `arg_nullable` / `yield_nullable`) and `LIST<T>` element types,
  which were syntax errors; the TCK runner passes declarations through unchanged.
  `round(x, p, mode)` took an empty mode or any prefix of `HALF_UP` as `HALF_UP` without the
  notice other modes get.  `REMOVE n:Label` inside `ON CREATE` / `ON MATCH` is refused with a
  message that says so, instead of "nodes must have exactly one label".
  - **Test:** `plexaridb_cypher_temporal` (Berlin in January and July against UTC; an
    unknown zone); `plexaridb_cypher_procedures` (Test 7); `plexaridb_cypher_functions`
    (`round` modes); `plexaridb_cypher_merge_remove`.

- **Dense n-by-n matrices are sized without wrapping.**  About 70 algorithms (Dice
  similarity, biconnected components, SimRank, k-nearest-neighbour graphs and more) sized an
  n-by-n matrix as an `int` product.  At 65,536 nodes it was 0, and a little above it a small
  number, so the matrix came back short and the algorithm wrote past its end, crashing the
  backend.  Every such matrix is now allocated through one helper that computes the size in
  `Size` and refuses a matrix past PostgreSQL's 1 GB allocation limit with
  `ERRCODE_PROGRAM_LIMIT_EXCEEDED`, naming the algorithm and the node count.
  `check-dense-alloc.sh` refuses an unchecked `n * n * sizeof` anywhere in the C sources.
  - **Test:** `plexaridb_algorithms` (65,536 nodes: `pdb_dice_similarity()` and
    `pdb_biconnected_components()` raise the limit error); `check-dense-alloc.sh` (teeth in
    `check-rule-teeth.sh`).

- **`pdb_traversal_cursor` returns every node of a level, and reads a cursor of any size.**
  A level larger than `batch_size` lost the nodes past the batch, and a `cursor_state` whose
  frontier was longer than the batch was copied past the end of an array sized by the batch,
  corrupting the backend's memory.  The rest of a level now stays in the cursor (its
  `remainder`) and the next calls return it before the level below is expanded; the cursor's
  arrays are read at their own length, and an element that is not a node id is an error.
  - **Test:** `plexaridb_edge_cases` (a star of five leaves read two at a time; a 20,001-id
    frontier with a batch of 1).

- **`pdb_graph_health()` no longer finishes its caller's SPI connection.**  Answered from a
  built store, it called `SPI_finish` without having connected, so inside PL/pgSQL it closed
  the block's own connection and the block's next statement failed or crashed the backend.
  `check-spi-own-level.sh` now refuses an `SPI_finish` outside the block that connected.
  - **Test:** `plexaridb_performance` (a PL/pgSQL loop over `pdb_graph_health()` after a store
    build, then a query in the same block).

- **`pdb_wcc_add_edge` writes component ids above 2^31 whole.**  The merge printed the kept
  component's `int64` id with `%d`, so a merge of nodes with large ids moved them into a
  truncated, wrong component.  The build now compiles with `-Werror=format`, so a
  printf-style call whose arguments do not match its format fails the build.
  - **Test:** `plexaridb_algorithms` (`pdb_wcc_add_edge(3000000000, 3000000001)`).

- **Closeness and betweenness from the store fail instead of returning partial scores.**  A
  worker thread that could not allocate its scratch memory skipped its source and the scores
  came back short without a word; it now sets a shared flag and the call raises an
  out-of-memory error after the loop.  `check-omp-cancel.sh` now refuses a failed allocation
  inside a parallel loop that skips its work without setting a failure flag.
  - **Test:** `check-omp-cancel.sh` (teeth in `check-rule-teeth.sh`).

- **The count store does not take the store's tallies while a fold segment is pending.**
  `pdb_count_store_rebuild()` read the base's label, edge-type and triple counts whenever the
  delta was empty, missing writes held in fold segments.  `pdb_store_fresh_for_tallies()` now
  answers false while any segment is pending, and `check-store-snapshot-gate.sh` refuses a
  delta-empty test anywhere in `src/` that does not also ask about segments.
  - **Test:** TAP `017_segmented_read.pl` (a node that lives only in a segment is counted).

- **Triangle counts and NULL array elements.**  `pdb_triangle_count` counted a
  self-relationship as closing triangles; it now drops it, as the store paths do.  Equal
  per-node triangle counts list by node id.  A NULL element of an array argument was read as
  node or label 0 by `pdb_edge_jaccard`, `pdb_graph_edit_distance`, `pdb_nmi`,
  `pdb_adjusted_rand_index`, `pdb_modularity`, `pdb_conductance`, `pdb_normalized_cut`,
  `pdb_community_metrics`, `pdb_semantic_expand`'s query vector, `pdb_steiner_tree_cost`,
  `pdb_induced_subgraph`, `pdb_project_subgraph_from_nodes` and a topology graph's key
  values; it is now refused.
  - **Test:** `plexaridb_algo_accuracy`; `check-array-reads.sh` refuses a `deconstruct_array`
    whose NULL flags are never read, with teeth in `check-rule-teeth.sh`.
- **Spectral embedding, sampled distance counts, Leiden.**  `pdb_embedding_distortion` and
  `pdb_neighborhood_preservation` embedded nodes with the Laplacian's largest eigenvectors;
  they now use its smallest nonzero ones (power iteration on a shifted matrix).
  `pdb_distance_distribution` and `pdb_hop_plot` scaled sampled counts by the wrong number
  of pairs, so a fraction could exceed 1; the scale is now the pairs the sources cover, and
  `max_nodes` below 2 is refused when the graph is larger.  `pdb_leiden_communities` runs
  Leiden once instead of three times: the three seeds always gave the same partition.
  - **Test:** `plexaridb_algo_accuracy` (the embedding against NumPy's eigenvectors; sampled
    counts on a complete graph).
- **Structure answers: feedback vertex set, topological order, tree decomposition, Eulerian
  paths, vertex connectivity.**  `pdb_feedback_vertex_set` counted the edge back to a node's
  parent as a cycle and returned a vertex cover; a forest now returns no rows.
  `pdb_topological_sort` and `pdb_is_dag` counted parallel edges and edges from outside the
  node set into the in-degrees, reporting false cycles, and read the store's undirected
  neighbour lists; both now read directed edges within the set.  `pdb_tree_decomposition`
  chained the bags in elimination order; a bag's parent is now the bag of its neighbour
  eliminated first, which makes the result a tree decomposition.  `pdb_is_eulerian` and
  `pdb_eulerian_path` did not check that the edges are connected and ignored `node_ids` for
  edges; a disconnected graph is now not Eulerian (the path raises an error), and a circuit
  starts on an edge rather than at an isolated node.  `pdb_vertex_connectivity` reported the
  minimum degree when no cut of one or two nodes existed; it now computes the exact
  connectivity (Even's algorithm).
  - **Test:** `plexaridb_algo_accuracy` (small graphs with answers worked by hand).
- **Network measures: maximum flow over parallel edges, hierarchy levels, four-node motifs,
  SIR spreading.**  `pdb_max_flow` kept only the last of parallel edges' capacities; they now
  add.  `pdb_hierarchy_metrics` lowered a node's neighbours' degrees again in every round
  after it was peeled, overcounting `num_levels`.  `pdb_motif_census(4)` missed a 4-cycle or
  diamond whose lowest node was not joined to the next two; 4-cycles, diamonds and 4-cliques
  are now counted as induced subgraphs from common-neighbour counts.  `pdb_sir_simulation`
  let a node infected during a step spread within the same step, so an infection could cross
  the graph in one step.
  - **Test:** `plexaridb_algo_accuracy` (small graphs with answers worked by hand).
- **Traversal answers: Bellman-Ford's direction, a filtered walk's NULL edge type, the widest
  path's width.**  `pdb_bellman_ford` and `pdb_has_negative_cycle` take
  `direction TEXT DEFAULT 'outgoing'` (`'outgoing'`, `'incoming'`, `'both'`), as `pdb_dijkstra`
  does; they relaxed every edge both ways, so any negative edge was reported as a negative
  cycle.  Read both ways a negative edge is a cycle by itself, so `'both'` refuses a negative
  weight with an error.  `pdb_has_negative_cycle` now searches every component, not only the
  one holding the lowest node id.  `pdb_bfs_filtered` and `pdb_dfs_filtered` built invalid SQL
  from an `edge_types` array whose first element was NULL or that held only NULLs; a NULL
  names no type, and an all-NULL array matches no edge.  `pdb_widest_path`'s `width` column
  reported the first of parallel edges, not the widest one the path takes.
  `pdb_astar_path`'s comment states when its path is the shortest (a consistent heuristic).
  - **Test:** `plexaridb_algo_accuracy` (Bellman-Ford outgoing and both against NetworkX's
    distances; small graphs with answers worked by hand for each fix).
- **On a standby, Cypher reads under row security are answered by SQL, not the in-memory
  graph.**  A standby's store was not built against its own sessions' snapshots, so the reads
  that judge each row for a restricted role there now take the SQL form, as label counts by
  group already did.  On the primary nothing changes.
  - **Test:** TAP `013_streaming_replica.pl` (the same tenant read on the primary, served, and
    on the standby, answered by SQL, both equal to the SQL form); isolation
    `rls_store_edge_overlay` (a REPEATABLE READ snapshot older than a rebuild answers its own
    rows); `check-store-row-security.sh`.
- **Index scans of the relationship tables missed rows while the store held unmerged writes.**
  With `plexaridb.segmented_store` on, after writes were set aside next to the store's base
  instead of merged into it, an index scan of `pdb_edges_topology` by source, target or id
  returned none of the relationships the base held, only the newer ones, and a `DELETE` or
  `UPDATE` that found its row by index found nothing.  The address of a built relationship now
  resolves either way.
  - **Test:** TAP `059_store_index_under_segment.pl` (every index of the node and relationship
    tables, scanned by index, by bitmap and sequentially under such writes, returns the same
    rows; a delete and an update by index); TAP `058_store_row_filter_segments.pl` now reads
    with index scans on; `check-store-tid-resolution.sh`.
- **A few bulk graph writes side by side filled the lock table.**  A node's or a
  relationship's row lock is a lock on a stripe of its id, one shared lock-table entry a
  stripe, kept until the transaction ends: a bulk write through SQL or Cypher held 1,024 node
  and 4,096 relationship stripes, and a large `MERGE` 1,024 pattern stripes.  Writers that never
  wait on each other -- in different databases, or bulk inserts -- kept theirs side by side, and
  at PostgreSQL's default `max_locks_per_transaction` a few bulk deletes held open together
  failed with "out of shared memory".  Each family now has 256 stripes, so a transaction holds
  at most 256 of each; two unrelated rows share a stripe once in 256 instead of once in 1,024 or
  4,096, and their writers then wait for each other.  The server warns at start when
  `max_locks_per_transaction` is too small for eight bulk writers side by side, and the
  deployment page says what a bulk write takes.
  - **Test:** TAP `056_bulk_write_lock_table` (eight databases, eight bulk deletes held open at
    the default settings; the start's warning); `plexaridb_graph_tam_skeleton` (every write kind
    holds at most 256 stripes a family); `plexaridb_merge_errors`; `check-stripe-bounds.sh`.
- **A rule on a graph table stopped writes.**  A rule `ON INSERT` on the node table made a
  batch of new nodes fail, one on the relationship tables made every relationship `CREATE`
  fail, and a `DO INSTEAD INSERT ... RETURNING` on the node table made `CREATE` and `MERGE`
  report nodes that were not in the graph.  A rule on any table the extension writes this way
  is now refused when it is created, naming the table; a write that finds one anyway fails
  naming the table and the rule.  Audit writes with an `AFTER` trigger.
  - **Test:** `plexaridb_create_endpoints` (every kind of rule refused, the write-time error,
    every write audited by a trigger); rule `scripts/check-write-cte-rules.sh`.
- **PageRank under a node policy gave wrong scores.**  Where a role's node policy hid one end of
  an edge it could read, PageRank counted that edge in its source's out-degree, so the source's
  score was divided among neighbours it did not have, and an unfilled neighbour slot could pass
  score to an arbitrary node.  The out-degree now counts the edges the walk follows.
  - **Test:** `plexaridb_algorithm_roles` (PageRank under a node policy equals the graph without
    the hidden node).
- **Integer arithmetic in Cypher answered wrong numbers past 2^53 and on overflow.**  The
  engine computed integer `+`, `-`, `*`, `/`, `%`, unary `-`, `abs` and `sum` through doubles,
  so `x + 2` on 9007199254740993 answered 9007199254740994, and a result past 64 bits wrapped
  (`9223372036854775807 + 1` answered `-9223372036854775807`) or came back a float.
  `toInteger` read an integer string through a double too, and a number outside 64 bits gave an
  error coded as a type error, a saturated integer or null depending on its form.  Integers are
  now read exactly and their arithmetic checked: a result, or a `toInteger` string naming a
  number, outside 64 bits raises an error (a Bolt driver sees
  `Neo.ClientError.Statement.ArithmeticError`; `toIntegerOrNull` gives null).  A float outside
  64 bits gives the nearest 64-bit bound and NaN gives 0, as in Neo4j, in `toInteger`,
  `toIntegerOrNull` and `toIntegerList`.
  - **Test:** `plexaridb_cypher_crash_safety`, `drivers/python/tests/test_driver.py`; the rule
    `scripts/check-int-from-double.sh`.
- **The Bolt server could close a connection without sending a refused login's FAILURE.**  A
  client that pipelined a request behind a login the server refused, or a message over the
  size limit, could see the connection close with no answer to the login.  The server now
  sends every reply it queued before it closes, and after a message it will not read, reads
  and drops what the client sent behind it before closing (at most two seconds), so the close
  cannot discard those replies.
  - **Test:** `drivers/python/tests/test_bolt_auth.py` (the pipelined-refusal and oversize
    scenarios, 25 times each).
- **The Cypher lexer, parser and expression fuzz targets did not build, and two of them
  fuzzed almost nothing.**  `make cypher-fuzz` failed to compile, and its parser and
  expression harnesses measured their stack guard from a local variable's address, which ASan
  may place off the stack, so most inputs returned before the parser read them.  The four
  Cypher targets now build, measure from the frame address, and run in the gate: each corpus
  under ASan and UBSan, 30 s of libFuzzer each, and a coverage floor per target that fails a
  harness returning early.
  - **Test:** `make cypher-fuzz` (`fuzz/gate.sh`), a gate step.
- **A SET over many rows that named one node twice could stop the server.**  Where the nodes
  were written as store versions (`plexaridb.set_row_version`), each earlier row of a node
  named again rebuilt its answer from a key path that was never set, and the backend crashed,
  restarting every session.  The path is now built from the key.
  - **Test:** `plexaridb_cypher_merge_remove` (a node named by several rows, versions on and off).
- **An element id past 2^53 named a different node.**  Cypher read node and relationship ids,
  and integer arguments, through a double, which holds every integer only up to 2^53, so a
  SET, REMOVE, DELETE or MERGE on node 9007199254740993 wrote node 9007199254740992, `id()`
  answered the neighbour, and `range()`, `toInteger()` and the temporal functions' integer
  fields rounded past it.  Ids and integer arguments are now read exactly; a value past the
  64-bit range raises PostgreSQL's out-of-range error.
  - **Test:** `plexaridb_cypher_merge_remove` (nodes at 2^53, 2^53+1 and 2^53+2);
    `check-int64-via-float8.sh` (no integer read through a double).
- **Creating nodes in a new graph took time in the square of the nodes.**  A Cypher CREATE or
  MERGE of one node at a time (each statement, or each row of an UNWIND) checked its new id
  with a lookup the session planned once and kept; planned while the node table was small,
  it was a scan of the table, and every node created after read every node added since the
  store's build.  The id is now drawn as the batch draws them, and the insert reads the node
  table not at all.  The draw also skips ids nodes already hold, so a MERGE that creates a
  node in a graph whose nodes were given their ids by hand no longer fails with "unable to
  allocate node ID after 10 retries".
  - **Test:** `plexaridb_cypher_write` (thirty creates, one statement each, and a batch: no
    node table scan, `pdb_tam_node_scans()`); `plexaridb_cypher_regression` (3.09: nodes
    created with ids 1 and up, the id sequence restarted, then a MERGE creates and matches).
- **A large first query on a new Bolt connection closed the connection.**  Drivers send the
  login and the first query in one write; the Bolt server read the query before it had served
  the login in front of it, held it to the size limit for clients not yet logged in (64 KiB) and
  closed the connection (`message exceeds 65536 byte limit`).  The server now reads no further
  than a login until it has served it: a query behind a good login has the logged-in limit, and
  one behind a missing or failed login still has the small one.
  - **Test:** `drivers/python/tests/test_bolt_auth.py`
    (`test_a_large_first_query_pipelined_behind_the_login_is_answered`,
    `test_a_large_message_before_any_login_is_closed`,
    `test_a_large_message_behind_a_failed_login_is_closed_unread`).
- **A load that looked nodes up by a unique key inside one transaction took time in the square
  of its rows.**  The lookup by a uniqueness constraint's key ran a kept plan made from the key
  table's statistics at the time; planned while the table was empty or small (as after a
  vacuum), it read the whole table, so each row of an `UNWIND ... MERGE` or `MATCH` by key read
  every key the transaction had added.  It now reads the keys' index directly.  The check that
  the keys are whole is read once a transaction, until a constraint or a key trigger changes,
  not once a row; an update that leaves a key unchanged no longer hashes it.
  - **Test:** `plexaridb_cypher_constraints` (3,000 lookups in the load's own transaction after
    the small key table is analyzed: no scan of the key table, the constraint read at most
    twice; a key trigger turned off mid-transaction stops the keys answering).
- **Each APOC function written twice answers once.**  `apoc_text_capitalize` capitalized every
  word and lowercased the rest; it now upper-cases the first character and leaves the rest, as
  APOC and the Cypher form do.  `apoc_text_regexgroups` now lists each match's whole text before
  its groups, and `apoc_coll_sort` orders strings by code point in any database locale.
  - **Test:** `plexaridb_apoc` (the two-forms section, each case through SQL and Cypher);
    `check-apoc-two-forms.sh` holds every function written in both forms to a case.
- **A missing procedure is named as the query wrote it.**  `CALL gds.pageRank.stream(...)` on an
  unregistered procedure said `procedure 'gds_pagerank_stream' is not registered`, a name the
  user's code does not contain; it now names `gds.pageRank.stream`, with the SQL function it
  looked for in the detail.  The restricted-session form, the operations-list refusal and the
  argument errors name it the same way.
  - **Test:** `plexaridb_cypher_procedures` (Test 6); `check-procedure-shown-name.sh`.
- **The role-reads sweep's self-comparison holds under load.**  The two passes of a reader that
  sums floats in neighbour order are compared rounded, as the two paths are: a store build
  between them reorders the SQL path's neighbours.
  - **Test:** `plexaridb_role_reads_sweep` (a build between the SQL passes, forced).
- **Auditing a table records each row's key, whatever the key is named.**  The audit trigger read
  the row's `id` column, so on a table without one -- the graph's own `pdb_nodes` (keyed by
  `node_id`) and edge tables among them -- every audited write failed with `record "new" has no
  field "id"`.  `pdb_enable_audit` now gives the trigger the table's key (its primary key, or
  `node_id`/`edge_id` for the graph's tables), and `row_id` holds it; a table with no key records
  NULL.
  - **Test:** `plexaridb_cypher_hardening` (audit trail: nodes and relationships through Cypher and
    SQL, a table keyed by another name, a table with no key, each written through and read back);
    `check-audit-trigger-key.sh`.
- **A database whose graph store is missing refuses to answer, instead of reading as an empty
  graph.**  A missing base file was read as an empty store, so after a `pg_upgrade` that left the
  store behind, or in a `CREATE DATABASE ... TEMPLATE` copy of a database holding a graph, every
  query answered with no rows and no error.  When no file of the database's store exists and its
  node counts (heap tables, which both carry) say it holds nodes, the first graph read now fails
  with an error that says how to fix it.  A truncated graph and a database that never held one
  still read empty.
  - **Test:** `047_store_missing.pl` (TAP: a template copy refuses with the hint; an empty copy, a
    truncated graph and a neighbour still read and write; store files removed, the next read
    refuses); `046_pg_upgrade_store.pl` (`pg_upgrade` alone now refuses);
    `check-store-missing.sh`.
- **A cluster with PlexariDB can be upgraded with `pg_upgrade`, and keeps its graph.**  `pg_upgrade`
  refused any such cluster: the full-text registry's `config` column was a `regconfig`, a type whose
  OIDs it does not keep.  It is now the configuration's qualified name, as text.  And `pg_upgrade`
  carries relation files, not the graph store's directory, so on its own it brought the new
  cluster up with every graph table empty.  `pg_upgrade_plexaridb.sh`, installed beside
  `pg_upgrade`, runs it and carries the store in copy, link or clone mode
  (`operations/upgrades.md`).
  - **Test:** `046_pg_upgrade_store.pl` (TAP: an upgrade of a cluster holding a graph, a built
    store and changes since it; `pg_upgrade` alone carries no node; after the copy the counts,
    properties, a traversal and the uniqueness constraint match, and the cluster writes, restarts
    and rebuilds), through the script in copy and link mode; `scripts/ci/upgrade-matrix.sh` runs
    it from 15 to 16, 16 to 17 and 17 to 18; `check-upgradable-columns.sh`.
- **Concurrent bulk node writers neither queue nor deadlock.**  A node insert held an exclusive
  lock on one of 1,024 stripes of its id to the end of the transaction, so any two transactions
  writing nodes whose ids shared a stripe queued, a transaction of more than 1,024 nodes blocked
  every other node writer, and two such transactions could deadlock (two concurrent 5,000-node
  inserts did, on the first run).  An insert now waits only for an insert of the same id (a mark
  on the exact id, which upserts and MERGE rely on to see the first insert) or a delete in its
  stripe.  A transaction keeps at most 256 marks; past them, two inserts of one id are refused at
  the second commit, as relationship ids already are.
  - **Test:** `node_insert_concurrent` (isolation: interleaved bulk inserts of drawn and explicit
    ids with no wait, one id twice, the first rolled back, past the marks, a delete then a
    reinsert); `node_upsert_concurrent`, `node_create_batch_held_id` and `tam_node_locking`
    unchanged.
- **A change-capture consumer reads every committed change once, in commit order.**
  `pdb_cdc_poll` returned at most its batch but moved the group's position to the newest pending
  change, so a batch smaller than the backlog skipped the rest; a transaction that committed after a
  later one was skipped too; and the poll moved the position before its answer reached the client.
  A group's position is now a pair of snapshots, as the feed's: a poll returns the next batch in
  commit order and moves nothing, `pdb_cdc_commit` acknowledges that batch by its last `seq_id` and
  refuses any other, `pdb_cdc_consumer_start` starts a group now, `pdb_cdc_status` reports the
  changes not yet acknowledged as the lag, and `pdb_cdc_cleanup` keeps what any group has not
  acknowledged.  `pdb_cdc_info` no longer lists HTTP endpoints that are gone.
  - **Test:** `cdc_concurrent` (isolation: a late commit with a lower `seq_id`, batches of two over
    five changes, a repeated poll); `plexaridb_write_triggers` (the refusals, the cleanup, a group
    from the log's beginning).
- **A property write by the store's node primitive is what every reader reads.**
  `pdb_node_props_write` and `pdb_node_props_delete` (owner tools) on a node written since the
  last build -- every node of a database never built -- staged a version beside the node's record,
  which SQL and Cypher read past: they showed the old properties while `pdb_node_props_read` and the
  uniqueness keys followed the new ones.  Such a node is now written as the row's `UPDATE`, and
  `pdb_node_props_read` reads the record first; the constraint keys no longer stand down beside it.
  - **Test:** `plexaridb_node_props` (5b with no base, 6b with one: the row, the property read and
    Cypher agree after a write and a delete); `plexaridb_cypher_constraints` (the old value gone,
    the new one found, the keys whole); `check-node-props-primitive.sh`.
- **Registering a table works after a node was created with an explicit id.**  An id given to
  `pdb_create_node` does not move the node-id sequence, and a registration (by copy or in
  topology mode) drew the same id: a duplicate key on `pdb_nodes`, depending on how many
  explicit ids sat ahead of the sequence.  Every SQL writer that draws a node id (registration,
  the incremental refresh, the APOC create and refactor procedures, the import and export
  modules) now calls `pdb_next_node_id()`, which passes over an id a node holds, as Cypher's
  `CREATE` already did.
  - **Test:** `plexaridb_adaptive_graph` (explicit ids, then a copy and a topology
    registration that map every row); `plexaridb_role_reads_sweep` (`apoc__crm_insert_node`,
    which collided before, now runs); `check-node-id-allocation.sh` (no `nextval` on the
    node sequence in installed SQL).
- **A node version whose record reads as zeros raises instead of reading as no properties.**
  A version record is a length, a checksum over its bytes, and the bytes; the checksum of no
  bytes is zero, so a record whose header read as zeros (a block damaged at rest) passed as a
  valid empty record, and the node read back with no properties and no error.  Both readers
  now refuse a length of zero, as the startup check did, and no writer appends one in any build.
  A zeroed journal entry and a zeroed durable record were already refused; a self-test pins all three.
  - **Test:** `test/tap/t/045_store_zero_record.pl` (a zeroed record raises on the direct read
    and through a window, and its neighbours read back; versions with no properties write
    records with bytes); `pdb_graph_store_record_selftest()` in `plexaridb_graph_store`;
    `check-blob-record-length.sh`.
- **A registered table's pgvector column reads as a list, and scores.**  A `vector` or
  `halfvec` column reached Cypher as a string, in topology mode and in a copy, and
  `cosineSimilarity` on the string returned null, so a `WHERE` on the score dropped every row.
  It now reads as a list of floats, and a list written to it with `SET` is stored as a vector.
  `cosineSimilarity`, `euclideanDistance`, `dotProduct` and `l2Norm` given an argument that is
  neither null nor a list raise a `TypeError` instead of returning null.
  - **Test:** `plexaridb_adaptive_graph` (both modes, an incremental refresh, a write back, each
    non-list argument); `check-adaptive-vector-props.sh`.
- **The runtime images work on a fresh volume.**  `runtime` and `alpine-runtime` load the
  runtime modules (`pdb_hybrid_search`, `pdb_upsert_node`, ...) into the database they create,
  read `PDB_OPTIONAL_MODULES`, preload `plexaridb` (without it every graph write was refused),
  and carry pgvector and the OpenMP runtime; the upgrade script nothing ran is gone.  The
  manifests' `plexaridb:latest` is the `runtime` target.
  - **Test:** `scripts/ci/runtime-image-check.sh` (both targets, a fresh volume: the preload, a
    node written and read back, `pdb_hybrid_search`, an optional module);
    `check-runtime-images.sh`.
- **A silent client on the Bolt TLS port no longer stalls other clients.**  The TLS handshake
  blocked the event loop that accepted it.
  - **Test:** `test_bolt_contract.py::test_a_silent_client_on_a_tls_port_delays_no_other`.
- **Requests a client sends behind a running statement are answered in order.**  They were
  answered IGNORED, or a pipelined `PULL` pulled every result; a `COMMIT` sent behind a statement
  now commits it, and a whole transaction sent in one write is answered request by request.
  - **Test:** `test_bolt_contract.py` (`test_two_statements_sent_in_one_write_are_both_answered_in_order`,
    `test_a_commit_sent_behind_a_statement_commits_it`,
    `test_a_whole_transaction_sent_at_once_is_answered_and_rolled_back`).
- **`--rate-limit` is applied.**  It was accepted and never enforced; a client over its rate is
  refused (`Neo.TransientError.Request.ResourceExhaustion`) and admitted again later.
  - **Test:** `test_bolt_contract.py::test_a_client_over_its_rate_is_refused_and_then_admitted_again`.
- **A flag wins over its environment variable, and every number is checked.**  Some variables
  overrode their flags, and a setting that was not a number was read as zero.  Now one stops the
  server at start, naming the setting.
  - **Test:** `test_bolt_contract.py` (`test_a_flag_on_the_command_line_wins_over_its_environment_variable`,
    `test_a_setting_that_is_not_a_number_stops_the_server_naming_it`).
- **A new login reads nothing an earlier one left.**  Every result and query id is cleared on
  each login change (`LOGON`, `LOGOFF`).  `LOGOFF` and `TELEMETRY` are answered rather than
  refused, Bolt 5 graph values carry element ids, and the version is negotiated from the
  client's offered ranges.
  - **Test:** `test_bolt_auth.py` (`test_a_reset_and_new_login_read_nothing_the_last_one_left`,
    `test_a_login_with_a_result_pending_reads_none_of_it`); `make bolt-test` (version negotiation
    in `bolt/src/wire.rs`, element ids in `bolt/src/values.rs`); `test_driver.py`.
- **An adaptive graph follows a renamed source, and never reads a table put under its old
  name.**  Syncs found their source by the name it was registered under, so after a rename
  a full refresh read whatever table held that name (its rows became the graph's), and the
  incremental, automatic and WAL refreshes lost the renamed table's changes. A source is
  now held by its OID; a dropped one refuses its graph's refresh, and the automatic
  refresh goes on with the other graphs.
  - **Test:** `plexaridb_adaptive_graph` (a renamed source with another table under its
    old name, through every refresh, for a copying and a topology graph).
- **A role that may write a registered table can write it with the incremental triggers
  installed.**  The triggers wrote the change log as the writer, so a role without the
  extension's schema was refused its own table's writes. They now write it as its owner,
  and log nothing for a table that is not the mapping's source. A key column of a type
  that is not built in is read by its output function, so a cast to json the type's owner
  wrote never runs as the log's owner.
  - **Test:** `plexaridb_adaptive_graph` (a role granted only the source table; a role's
    enum with a cast to json as a table's key).
- **An adaptive graph's refresh reads its sources as the graph's owner.**  The automatic
  refresh and the WAL apply worker ran every refresh as the bootstrap superuser, so a
  view's function, a policy or a cast the source's owner wrote ran as superuser. A graph
  now has an owner, the role that first registered into it, and every refresh reads as
  that owner in a security-restricted operation, whoever starts it. Registering into a
  graph, refreshing it, its triggers and its drop need the owner's privileges. The
  change log refuses writes from any other role. A background refresh that fails is
  reported to the log and backs off without holding up the other graphs.
  `pdb_adaptive_graph_set_owner` lets a superuser recover a graph whose owner was
  dropped.
  - **Test:** `plexaridb_adaptive_graph` (a view registered by a role with only the
    documented grants, refreshed by a superuser; each refusal; a dropped owner);
    `test/tap/t/033_adaptive_auto_refresh.pl` (the janitor).
- **A parallel plan in a topology graph reads only its own graph's sources.**  A
  parallel scan of a label two graphs share read the other graph's source, so a role
  granted only its own graph's source was refused, where the serial plan answered. This
  hit a role that bypasses the membership table's row security; for any other role the
  plan stays serial.
  - **Test:** `plexaridb_topology_key` (the membership join inside the Gather, with the
    leader taking part and not, and above it).
- **`pdb_k_hop_sample` expands each hop from the nodes it returned.**  It drew a second
  sample to choose the next hop's starting nodes, so when a node had more neighbours
  than `p_neighbors_per_hop`, hop 2 could start from nodes hop 1 never returned.
  - **Test:** `plexaridb_algorithms` (every hop's sources are the previous hop's
    neighbours, over 40 samples where node 1 has more neighbours than the limit).
- **`pdb_store_publish_stats()` counts the store's flushes whoever runs them.**  Its
  fsync counters are the calling backend's, and miss a flush the store flusher ran for
  that backend's commit, so a commit could show its records written and no fsync.  Two
  new columns, `store_blob_fsyncs` and `store_journal_fsyncs`, count every flush of the
  database's store, to a role with `pg_read_all_stats` (NULL to any other).
  - **Test:** `plexaridb_node_props` (a commit's 100 property records share one store
    blob-log fsync); `plexaridb_role_reads_sweep` (a role without privilege reads none).
- **A statement that ends in `WITH` is a syntax error**, as in Neo4j ("Query cannot
  conclude with WITH"), alone or as a `UNION` part; it returned the `WITH`'s rows as
  if it ended in `RETURN`.  A statement that ends in `FINISH` returns no row (only its
  stats row when it writes); after a `WITH` it returned the `WITH`'s rows.
  - **Test:** `plexaridb_cypher_parse`; the querying page's checked error example.
- **A write that changes nothing reports its counters.**  A statement that writes
  and has no `RETURN` yields its stats row, every counter zero, when it changed
  nothing (a `MERGE` that matched, a `DELETE`, `SET` or `REMOVE` that found no
  row), as Neo4j reports its summary; it returned no row.  Over Bolt the summary
  reports every counter zero and no updates, and streams no record.
  - **Test:** `plexaridb_cypher_mutation_stats`;
    `drivers/python/tests/test_driver.py::test_bolt_summary_counters_no_change`.

## [0.1.0] - 2026-11-23

The first public preview: a PostgreSQL extension that adds Cypher and the Bolt
protocol and runs graph queries under the same MVCC snapshot as your SQL.
Open issues, each with a reproduction and a workaround:
[Known issues](docs/src/content/docs/reference/known-issues.md).

### Added

- **Relationship property masking (enterprise).**  `pdb_mask_relationship_property` and
  `pdb_unmask_relationship_property` mask a property by relationship type, and a relationship
  masking view applies them through `pdb_apply_relationship_mask` and
  `pdb_apply_relationship_weight` (a mask on `weight` hides the column).  Masks carry a kind,
  so a label and a type of the same name keep their masks apart.  `pdb_masking_view_check`
  judges relationship views, and for both kinds follows every table a policy reads,
  transitively: a policy written to a tenant role on such a table, `pdb_nodes` under the
  relationship policies among them, is matched against the view's owner and flagged.  It also
  checks the key each mask call passes, whole-row references, the owner's least privilege and
  the tenants' write grants.
  - **Test:** `plexaridb_rbac` (each tenant's rows against the base tables read by a
    superuser with the grants and masks written as literals; pooled logins, a prepared
    statement across identities, a hidden payload, each refused construction);
    `plexaridb_edge_cases` (PostgreSQL's row security under an owner-rights view, with no
    extension object, on every supported version); `check-masking-views.sh`.
- **Cypher inside Postgres, under your SQL's snapshot.**  `pdb_cypher()` runs
  openCypher over the graph tables in the calling transaction: a Cypher read
  sees what the same transaction's SQL sees, and nothing another session has
  not committed.
  - **Test:** `test/isolation/specs/cypher_mvcc.spec`.
- **The Bolt protocol.**  Neo4j's drivers connect to a Bolt server that runs
  beside Postgres and executes through the same engine.
  - **Test:** `drivers/python/tests/test_driver.py`.
- **openCypher conformance**, measured against the openCypher TCK.
  - **Test:** `scripts/ci/tck-diff.sh` against `tck/baseline_pass.txt`; the
    dated report is `tck/reports/plexaridb_2026-11-21.json`.
- **Topology mode.**  A graph over your existing tables that reads their keys
  and joins without copying row values.  Cypher's writes go to the node's source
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
  so they cannot run PlexariDB today; it runs on self-managed Postgres,
  Kubernetes and CloudNativePG.
- Under row security the engine leaves the fast graph store for the row path.
  The measured figures are superuser reads.
- Backups, high availability and point-in-time recovery stay with Postgres's
  own tools.
