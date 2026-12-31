#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-rule-teeth.sh -- the static rules fail on the mutations they exist
# to catch.
#
# THE CLASS
#
# A rule that a mutation of its class passes guards nothing: a regex that
# drifted, a list that grew, a check pinned to one function's text while
# the reads moved into its callee.  Teeth shown once by hand do not stay
# shown.
#
# THE RULE
#
# The tracked tree is copied, once per worker (RULE_TEETH_JOBS, default 8;
# 1 runs them one after another).  Each rule below passes on the copy as
# it is; then each mutation is applied on one worker's copy -- the exact
# text it replaces must still be there, or the mutation is stale and this
# check fails until it is updated -- the rule is run, and it must fail
# (NEEDS_OF_HOST below names the few that some hosts cannot try);
# the files are restored before that worker's next.  Every rule is handed
# the container scripts/pdb-env.sh names for the real tree, since the copy
# cannot name it, and the run fails if the copy would reach another.  The
# workers take the
# mutations from one queue, those of the slowest rules first.  Findings
# are reported in the list's order whatever the job count.
#
# In the documentation gate (GATE_DOCS_RUN set) only the mutations of the
# prose files scripts/ci/gate-scope.sh lists are applied: nothing else can
# have changed there.
#
# The gate stops its rules step at a limit (docker-dev.sh), and this check
# is the step's longest part.  When a share of that limit has passed, no
# further mutation is applied and the check fails, naming the rules that
# took the most time.
#
# Each mutation names a substring the rule's report must hold -- the
# function and what it reached -- so a rule failing for another reason is
# no tooth.  Covered: check-redaction-lexer.sh (a redaction function
# masking by a pattern over two lines, by ~, and a function in the
# redaction section named for neither), check-isolation-interleave.sh (a spec whose
# sessions hold nothing open across another's step, a sequential
# spec's marker without its reason), check-stripe-bounds.sh (each family's size, the
# bound, a literal modulus, a local size, the start's warning),
# check-algorithm-role-reads.sh (NOT_STORE_READS: a
# read in the exemption or in anything it reaches -- a helper, a function
# pointer, a macro, a file-scope table of function pointers, a catalog
# snapshot, a file, a call outside the file -- and the exemption removed),
# check-projection-owner.sh (items 8 and 10: the transaction-end unmap,
# its marks, its limit and the build's check before it claims and
# publishes; one lookup by name for a function holding a CSR handle, seen
# through helpers in any file, wrappers called twice, macros, token
# pasting and function pointers) and check-spi-search-path.sh item 4 (the
# pin missing, in a branch, restored outside PG_FINALLY, widened, without
# changeVal, a restore that restores nothing; a switch by SetCurrentRoleId,
# the role setting, SQL, a macro, or in the enterprise extension) and
# check-restricted-procedures.sh (the CALL readers' admission: the scope and
# privilege guards, an overload's catalog row, a write on a reader's path,
# a case per reader, CALL only, the user-procedure catalog behind its
# guard), check-parallel-worker-base.sh (a worker's store
# read without its leader's base or writes: the refusal, the run-time name,
# the shipped writes, the versioned bases' registration, link, journal cap
# and view key, a registration by an autovacuum worker, an ANALYZE scan or
# the serial pin, a leader's serial pin, and the PARALLEL SAFE
# classification over sql/ and enterprise/, a C function's SPI read of a
# store table among them) and check-fold-horizon.sh (the fold judge asking every running
# query's snapshot), check-membership-writers.sh (a delete leaving the
# default graph on a reader's predicate, directly or through a function
# returning its answer, a departure never settled, a constant or shared
# registry token, each guard keeping a
# confined session from taking a row out of the default graph without its
# delete, and a departure decision reached from a SECURITY DEFINER
# function), check-merge-native-gate.sh (MERGE's own read and lock of a
# node: each arm of its gate, the check before the lock and after a followed
# update, FOR UPDATE's flags, a lock taken elsewhere),
# check-store-projection-gate.sh (a store gate, a reader on the fast path
# alone, the flag assigned elsewhere, Cypher inheriting the restriction),
# check-store-row-security.sh (the readers under a visibility object: the
# tally of admitted nodes, the chain's budget, a reader's refusal, a reader
# or a readiness test outside the listed ones, a policy part evaluated or a
# sub-select run unguarded when the filter is built, the chain's modes,
# direction, seeds and column epoch, the walk's path fetch, the untyped
# hop's relationship names),
# check-protocol-no-ddl.sh (a trigger, a function in lower case across
# literals), check-metrics-labels.sh (a label from a request or the raw
# database name, the escape lost, a graph table read), check-notify-payload.sh (a graph-write trigger notifying
# its rows, one more call in a reviewed function, a NOTIFY statement),
# check-optional-libraries.sh (the engine or an extension opening an
# outside library, a default module calling the optional change log, the
# optional function beside its namesake table) and
# check-pkill-self-match.sh (a teardown's chained pkill, pgrep in a
# cluster, a bare pattern after another option) and
# check-command-results.sh (a command left off the returned list, a write
# named as a command, a default returning every plan's rows, a command with
# no test row, a command tag outside the range) and
# check-scope-tiers.sh (a builder rendering the scope without the graph
# membership, at its only read or at one of several, a scope-only reader with no reason, a stale scope-only entry) and
# check-delete-membership.sh (a single-graph shortcut deleting a row without
# its membership guard, also in lower case inside a CTE, a delete of node
# rows in an unlisted function, a collection primitive without its refusal,
# the permission answering without the proof, a collection without the proof
# of its relation, a collecting helper missing from the delete differential)
# and
# check-hop-end-join.sh (the end-join test's answer, each listed count, walk
# and degree without it, and an unlisted count emitter without the fast
# path's gate) and
# check-scope-edge-ends.sh (a helper writing the both-ends condition after
# its fast-path return or not at all, a second rendering of the end probe,
# a relationship reader through no helper, a stale exemption, a
# relationship alias naming a node table), check-sql-edge-scope.sh (a SQL
# graph reader reading the relationship tables raw, by a formatted schema
# or a name held in a variable; a helper made STRICT, given a SET clause,
# naming a relation or operator unqualified, or called unqualified; the
# ends condition drifting from the C rendering on either side; a definer
# reaching the helpers; the APOC view over the table; a dangling check or
# cleanup without its refusal; a stale exemption) and
# check-filter-alias.sh (the destination filter's translator choosing its
# own alias, a caller naming an alias its statement or a helper it hands the
# filter to does not join, an alias the check cannot read, the fragment
# appended through a format, a plan field holding SQL, a function returning
# a fragment under a fixed alias, a geospatial range rendered under an alias
# its statement does not give, a coordinate read through a fixed alias, a
# source's range rendered on the destination) and
# check-expected-no-oids.sh (an object identifier in a regress error or an
# isolation session's notice, a stale allowed line) and
# check-regress-vacuous.sh (a count, a cast counter or a count's nullness
# asserted always true, a MATCH of a label the file does not write or
# writes only in a comment, the marker without a reason, a stale baseline
# entry, an always-true comparison in an isolation spec, a MATCH inside a
# dollar quote) and
# check-json-arg-shape.sh (a list argument's shape check removed, a check
# that answers a default instead of raising, a stale exemption, an options
# key list missing a key the function reads, an options map checked for
# its shape only, a stale key-rule exemption) and
# check-pipe-early-exit.sh (a rule's report cut to its first lines by head,
# a yes or no from grep -q, a CI script's grep -q, head in a sourced
# library, under pipefail) and
# check-module-shadowing.sh (a module copy of an extension function, a
# module-only overload of its name, a copy inside a DO block, one name in
# two module files, one signature twice in a file, a baseline entry no
# longer needed, an entry for a file the baseline may not hold) and
# check-extern-types.sh (a .c file's extern of a uint64 as int, a
# header's extern of another width, a pointer depth, a block-scope
# extern) and check-probe-functions.sh (a crash-safety probe, an
# isolation step, a TAP test and a regress test calling a function no
# SQL defines; a RUN_TIME entry the SQL defines or no probe calls) and
# check-bolt-sql-binding.sh (a client's Cypher or timeout formatted into a
# statement, directly or through a function or method that passes it on; a
# statement builder in sql.rs; a second value in the schema statements; the
# role set by a second statement) and check-bolt-deps.sh (a direct, dev or
# renamed dependency off the list; a locked crate outside the approved
# trees; the server's lock entry naming another crate; a git source; NOTICE
# out of step with the lock), check-bolt-thread-state.sh (an unclassified,
# mutable or misclassified static, startup state set after start, unsafe
# outside its list), check-engine-keys.sh's Bolt key set,
# check-janitor-launcher-locks.sh (the launcher locking a database object,
# itself or in a helper it reaches), check-license-boundary.sh's bolt/
# check, check-dump-manifest.sh (a table with no entry, a new table, marks
# not regenerated, a class that decides nothing, an enterprise table
# with no entry or no longer marked),
# check-scan-roots.sh (a rule's grep, list of roots or glob, or a
# Makefile target, over a path the tree does not have; a Compose bind
# mount of one; an exemption that matches nothing),
# check-gate-step-times.sh (a step label with a count of steps),
# check-extension-function-uses.sh (a function's only use
# in a comment at the end of a line), check-array-reads.sh
# (deconstruct_array's NULL flags asked for and never read, or only freed)
# check-c-sql-interpolation.sh (a name formatted into SQL unquoted, an
# allow-list entry that matches no site) and
# check-sql-concat-json-precedence.sh (a JSON field read concatenated
# without parentheses).
# check, check-array-reads.sh (deconstruct_array's NULL flags asked for
# and never read, or only freed) and check-undirected-view-counts.sh (a
# count over the two-way edge view, a degree summed over both of its
# directions), check-execute-using.sh (a dynamic statement naming $1
# with no USING), check-interval-extract.sh (a benchmark timing read as
# the milliseconds field of its interval) and check-props-object.sh (a
# direct properties writer or the access method's update staging a value
# without the object check), check-expr-walk.sh (an expression rewrite
# that skips a node kind, and an expression matched by its text),
# check-fingerprint-fields.sh (a node field the plan cache's key leaves
# out, a node kind with no case in it, a declared variable the walk
# does not know, a sentinel name numbered as a variable, a pattern's
# variable numbered where it can name an alias),
# check-plan-cache-keys.sh (a plan cache hit that compares a hash and not
# the text: the multi-hop SQL, the expand cache's names, the session's
# scope, the predicate check's scope; a hashed key field unclassified) and
# check-float-numeric.sh (a
# numeric made from a double outside the float printer) and
# check-staging-judged.sh (a staging without the lost-store judgement in
# either staging function, the testing switch on the write path, the
# relationship counts dropped, a deferral with no snapshot, the counts
# read with the transaction's own changes) and
# check-store-generation-reads.sh (a build figure or a node epoch read
# without the build count, a baseline entry above its findings),
# check-bare-store-builds.sh (a test's store build called bare, a
# baseline entry above its calls), check-shmem-key-release.sh (a new
# database's OID keeping a dropped one's projections, a drop that gives no
# slot back, a shared-memory Oid with no release listed),
# check-store-identity.sh (a base mapped without its store identity, a
# journal file created without one, redo removing files with no LSN
# bound, an identity stamp leaving legacy_ok unstated, the identity row
# read under SnapshotSelf, the identity dropped under the table's lock,
# relation_size reading a header before learning the identity),
# check-gate-paths.sh (a gate's verdicts at a fixed host path, a gate
# server removed with its log, a server log naming no database, a regress
# failure archived without the run's server log, a regress template not
# stamped with its library, the loader check cloning the suite's template
# or not comparing the stamp).
# out, a node kind with no case in it), check-float-numeric.sh (a
# numeric made from a double outside the float printer) and
# check-float-jsonb.sh (a float, or a row holding one, put into JSONB by
# the SQL modules with the JSON builders' own text) and check-ci-in-gate.sh
# (the rule that runs scripts/ci/lint.sh no longer calling it, a CI script
# exempted from the gate without a reason) and check-dense-row-fill.sh (a
# self-loop written twice into one node's row of n neighbours) and
# check-lint.sh (a cppcheck finding in the C sources, a cppcheck
# suppression without its reason) and check-cppcheck-flags-stamp.sh
# (cppcheck's flags changed without the determinism instrument run on
# them) and check-direction-args.sh (a PL/pgSQL
# direction or sort order used unchecked, a C function reading its
# direction raw, a function with words of its own losing its refusal) and
# check-gate-python-deps.sh (a package the gate's Python imports dropped
# from requirements-dev.txt) and check-am-rls-lock.sh (an access-method
# entry without the row-security record's lock, a stale exemption, the
# store gate and the policy-judging reader no longer asking it) and
# check-dump-carrier.sh (a restore without its compare after the apply, a
# compare one way only, a dump past a registered graph, a fetch that does
# not ask who reads, an end row without the registration recheck, a
# restore that keeps the session's tenant, a target holding memberships)
# and check-merge-horizons.sh (a MERGE creator set's horizon picked without
# the database, a displaced creator folded into another database's),
# check-limited-fusion-jit.sh (the fused scan and hop's limited statement
# planned with just-in-time compilation left on),
# check-sequence-grants.sh (the tenant helper or the enterprise writer
# role granting every sequence of the schema),
# check-siem-fence.sh (the audit pull asking the process views a second
# time), check-extension-bundle.sh (an enterprise build that installs
# its bundle as it found it), check-store-narrows.sh (the store's ids
# narrowing a scan under row security, by an inverted condition, at a
# tier with no scope clause, or run unscoped by a MERGE beside a named
# graph),
# check-mapped-graph-name.sh (the feature's old name in a document) and
# check-playbook-classes.sh (a security class named with no section).
# Pass a repository root to check another tree.  RULE_TEETH_ONLY, a rule's
# path, applies that rule's mutations alone; the gate unsets it.
set -u
root="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

unset GIT_DIR GIT_INDEX_FILE GIT_WORK_TREE
python3 -I - "$root" <<'PY'
import os, queue, re, shutil, signal, subprocess, sys, tempfile, time
from concurrent.futures import ThreadPoolExecutor

STARTED = time.time()

root = sys.argv[1]
GS = "src/engine/csr/graph_store.c"
PS = "src/engine/csr/projection_store.c"
GP = "src/engine/storage/graph_projection.c"
RR = "scripts/check-algorithm-role-reads.sh"
SP = "scripts/check-spi-search-path.sh"
RP = "scripts/check-restricted-procedures.sh"
MG = "scripts/check-merge-native-gate.sh"
MW = "scripts/check-membership-writers.sh"
MU = "src/query/cypher/cypher_exec_mutate.c"
DF = "scripts/check-definer-functions.sh"
CF = "src/query/cypher/cypher_func.c"
EC = "src/query/cypher/cypher_exec.c"
PO = "scripts/check-projection-owner.sh"
PW = "scripts/check-parallel-worker-base.sh"
FH = "scripts/check-fold-horizon.sh"
TAM = "src/engine/tam/graph_tam.c"
COLS = "src/engine/tam/tam_columns.c"
GJ = "src/engine/csr/graph_journal.c"
MLR = "scripts/check-merge-lock.sh"
SSR = "scripts/check-statement-settings.sh"
KPR = "scripts/check-kept-plans.sh"
ETQ = "scripts/check-edge-type-quota.sh"
QN = "scripts/check-quoted-names.sh"
AC = "scripts/check-admin-clauses.sh"
FP = "scripts/check-function-policy.sh"
SQT = "src/query/cypher/cypher_sql_text.c"
TRV = "src/query/cypher/cypher_exec_traverse.c"
CP = "src/query/cypher/cypher_parser.c"
SCH = "sql/extension/001_schema.sql"
ETL = "src/engine/storage/edge_type_lock.c"
MLC = "src/query/cypher/cypher_merge_lock.c"
MUTC = "src/query/cypher/cypher_exec_mutate.c"
# The release the tree names (plexaridb.control), and one it does not: the
# version mutations below plant the second where the first belongs, so a
# release changes neither them nor their targets.
with open(os.path.join(root, "plexaridb.control"), encoding="utf-8") as _f:
    VER = re.search(r"^default_version = '(.*)'", _f.read(), re.M).group(1)
_vp = VER.split("-")[0].split(".")
OTHER_VER = ".".join(_vp[:-1] + [str(int(_vp[-1]) + 1)])
WCR = "scripts/check-write-cte-rules.sh"
SRS = "scripts/check-store-row-security.sh"
VISC = "src/query/cypher/cypher_visibility.c"

# (rule, file, text replaced, replacement, label, a substring the rule's
# report must hold).  A label of None applies the mutation together with
# the next one (a helper the next one calls).
DJ = "Datum\npdb_mem_project_dijkstra(PG_FUNCTION_ARGS)\n"
DJ_CSR = ("    if (!projection_store_get_csr(name, &csr))\n"
          "        elog(ERROR, \"projection '%s' not found\", name);\n"
          "    if ((csr.flags & PROJECTION_FLAG_HAS_WEIGHTS) == 0)")
GSN = "gs_register_callbacks_now(void)\n{\n"
RX = "graph_store_register_xact_callbacks is listed in NOT_STORE_READS and "
DJH = "pdb_mem_project_dijkstra holds a CSR handle and makes 2 lookups by name "
PD = "src/engine/storage/plexaridb.c"
PIN = ("    /* pinned before the switch, restored after it, however the read ends */\n"
       "    nest = pdb_owner_search_path_pin();")
RF = "scripts/check-rls-features.sh"
CLAIM = "        slot = projection_registry_find_or_claim_locked(owner, name, quota, true);"
MS = "scripts/check-module-shadowing.sh"
CES = "scripts/check-c-entry-shadowing.sh"
EUC = "scripts/check-expected-udf-calls.sh"
EUC_OUT = "test/expected/plexaridb_cypher_udf.out"
EUC_CALL = "SELECT * FROM pdb_cypher('RETURN my.greeting() AS msg');\n"
CES_REG = ("LANGUAGE C VOLATILE\nSET search_path = plexaridb, pg_catalog, pg_temp\n"
           "AS 'MODULE_PATHNAME', 'pdb_register_cypher_function';")
ADS = "scripts/check-mapped-default-skip.sh"
ADS_C = "src/query/cypher/cypher_exec_mutate.c"
ADS_EDGE = ("    /* Graph 1 holds no copying registration (012 refuses one), and a\n"
            "     * topology graph's relationships there are refused by the access method. */\n"
            "    if (ctx == NULL || ctx->graph_id <= 1)\n        return;")
XT = "scripts/check-extern-types.sh"
XT_PLANNER = "static uint64        g_edge_type_stats_gen = 0;   /* 0: never loaded */"
XT_PLANNER_BODY = "    MemoryContext old_ctx;"
PF = "scripts/check-probe-functions.sh"
AR = "scripts/check-algo-recursion.sh"
CDU = "scripts/check-context-delete-use.sh"
LLC = "scripts/check-long-lived-context.sh"
FSB = "scripts/check-fuzz-step-bound.sh"
APN = "scripts/check-algo-per-node-sql.sh"
PF_CRASH = '    sql_safe "pdb_hybrid_search" "SELECT count(*) FROM pdb_hybrid_search(\'test\')"'
PF_SPEC = "    CREATE EXTENSION IF NOT EXISTS plexaridb;"
PF_TAP = "my $result = $node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');"
PF_REGRESS = "SELECT pdb_drop_property_index('edges'::text);"
PF_RUNTIME = "RUN_TIME = {"
ALG = "sql/modules/core/algorithms.sql"
ALG_FIRST = "CREATE OR REPLACE FUNCTION pdb_edge_betweenness_centrality(\n"
MUTATIONS = [
    # check-store-projection-gate.sh: a read past a projection's restriction
    ("scripts/check-store-projection-gate.sh", GS,
     "    if (pdb_cypher_scope_in_force || pdb_gds_projection_in_force)\n        return false;\n    if (!gs.loaded)",
     "    if (pdb_cypher_scope_in_force)\n        return false;\n    if (!gs.loaded)",
     "a store gate answering under a projection's restriction", "graph_store_is_loaded does not read"),
    ("scripts/check-store-projection-gate.sh", "src/engine/storage/graphview.c",
     "    if (pdb_gds_projection_in_force)\n        return NULL;",
     "",
     "the default view answering under a projection's restriction", "graphview_default does not read"),
    ("scripts/check-store-projection-gate.sh", "src/query/cypher/cypher_exec_traverse.c",
     "           !pdb_gds_projection_in_force &&\n           graph_store_ensure_loaded() &&\n           graph_store_delta_edge_count() == 0",
     "           graph_store_ensure_loaded() &&\n           graph_store_delta_edge_count() == 0",
     "a fused tier answering under a projection's restriction", "fused_csr_edges_eligible does not read"),
    ("scripts/check-store-projection-gate.sh", "src/engine/storage/graph_analytics.c",
     "    if (pdb_scope_elidable())\n        appendStringInfoString(&q, \"SELECT from_node, to_node FROM pdb_edges\");",
     "    if (pdb_use_junction_fastpath())\n        appendStringInfoString(&q, \"SELECT from_node, to_node FROM pdb_edges\");",
     "a reader leaving its scope out on the fast path alone", "calls pdb_use_junction_fastpath()"),
    ("scripts/check-store-projection-gate.sh", "src/engine/storage/graphview.c",
     "    if (pdb_gds_projection_in_force)\n        return NULL;",
     "    pdb_gds_projection_in_force = false;\n    if (pdb_gds_projection_in_force)\n        return NULL;",
     "the restriction's flag assigned outside plexaridb.c", "assigns pdb_gds_projection_in_force"),
    ("scripts/check-store-projection-gate.sh", "src/engine/algorithms/structure/neighbour_source.c",
     "    plan = SPI_prepare_cursor(q.data, 1, argtypes, CURSOR_OPT_GENERIC_PLAN);\n",
     "    plan = SPI_prepare_cursor(q.data, 1, argtypes, CURSOR_OPT_GENERIC_PLAN);\n    SPI_keepplan(plan);\n",
     "a reader keeping its plan past the call", "calls SPI_keepplan"),
    ("scripts/check-store-projection-gate.sh", "src/engine/algorithms/structure/neighbour_source.c",
     "static SPIPlanPtr\nprepare_keyed(",
     "static SPIPlanPtr kept_keyed = NULL;\n\nstatic SPIPlanPtr\nprepare_keyed(",
     "a reader's plan kept in a static", "keeps a static SPIPlanPtr"),
    ("scripts/check-store-projection-gate.sh", "src/query/cypher/cypher_exec_helpers.c",
     "    pdb_scope_clause_membership(buf, alias, kind, ctx->graph_id);\n    cypher_scope_filter(buf, alias, kind, ctx);\n}",
     "    pdb_scope_clause(buf, alias, kind, ctx->graph_id);\n    cypher_scope_filter(buf, alias, kind, ctx);\n}",
     "Cypher inheriting a projection's restriction", "scopes Cypher through pdb_scope_clause"),
    # check-store-generation-reads.sh: a build figure read without the build count
    ("scripts/check-store-generation-reads.sh", "test/sql/plexaridb_graph_store.sql",
     "SELECT coalesce(public.store_build_figure('build_runs_carried', :w203_g + 3) = 11, true) AS w203_all_carried,\n       coalesce(public.store_build_figure('build_edges_collected', :w203_g + 3) = 0, true) AS w203_none_collected;",
     "SELECT (regexp_match(pdb_graph_store_info(), 'build_runs_carried=(\\d+)'))[1]::int AS w203_all_carried;",
     "a build figure read without the build count",
     "plexaridb_graph_store.sql: 1 store figures read without the build count"),
    # check-store-generation-reads.sh: a node epoch compared across a possible build
    ("scripts/check-store-generation-reads.sh", "test/sql/plexaridb_graph_store.sql",
     "SELECT coalesce(CASE WHEN built = :w224_built_before THEN live > :w224_epoch_before END, true)",
     "SELECT coalesce(CASE WHEN true THEN live > :w224_epoch_before END, true)",
     "a node epoch compared without the build count",
     "plexaridb_graph_store.sql: 1 store figures read without the build count"),
    # check-store-generation-reads.sh: the baseline only shrinks
    ("scripts/check-store-generation-reads.sh", "scripts/ci/store-generation-baseline.txt",
     "test/sql/plexaridb_node_props.sql 15",
     "test/sql/plexaridb_node_props.sql 16",
     "a baseline entry above its findings",
     "fewer than the baseline's 16"),
    # check-bare-store-builds.sh: a test's own build made bare
    ("scripts/check-bare-store-builds.sh", "test/sql/plexaridb_graph_store.sql",
     "SELECT public.test_store_build() AS build_ok;",
     "SELECT pdb_graph_store_build() AS build_ok;",
     "a test's store build that a janitor build can skip",
     "plexaridb_graph_store.sql: 1 bare store builds, the baseline allows 0"),
    # check-bare-store-builds.sh: the baseline only shrinks
    ("scripts/check-bare-store-builds.sh", "scripts/ci/bare-store-builds-baseline.txt",
     "test/isolation/specs/csr_rebuild_concurrent.spec 3",
     "test/isolation/specs/csr_rebuild_concurrent.spec 4",
     "a bare-build baseline entry above its findings",
     "fewer than the baseline's 4"),
    # check-shmem-key-release.sh: a new database's OID keeps a dropped one's projections
    ("scripts/check-shmem-key-release.sh", "src/engine/csr/graph_store.c",
     "        projection_store_purge_new_oid(classId, objectId);",
     "        (void) objectId;",
     "a database created with a dropped one's OID inherits its projections",
     "projection_store_purge_new_oid is not called from pdb_graph_store_object_access"),
    # check-shmem-key-release.sh: a dropped database keeps its projection slots
    ("scripts/check-shmem-key-release.sh", "src/engine/csr/projection_store.c",
     "                int         n = projection_release_oid(projection_drops[i].classId,\n                                                       projection_drops[i].oid);",
     "                int         n = 0;",
     "a drop that gives no projection slot back",
     "projection_release_oid is not called from projection_drop_xact"),
    # check-shmem-key-release.sh: an Oid in shared memory the list does not name
    ("scripts/check-shmem-key-release.sh", "src/engine/csr/projection_store.c",
     "    Oid                owner;         /* the creator */",
     "    Oid                owner;         /* the creator */\n    Oid                tablespace;",
     "a shared-memory key with no release",
     "ProjectionRegistrySlot.tablespace is an Oid in shared memory"),
    # check-store-identity.sh: a base mapped without its store identity
    ("scripts/check-store-identity.sh", "src/engine/csr/graph_store.c",
     "    if (!gs_base_identity_ok(hdr))\n    {\n        /* Another store's base",
     "    if (false)\n    {\n        /* Another store's base",
     "a base of another database's store mapped by its OID",
     "graph_store_load reads a base header without checking the store identity"),
    # check-store-identity.sh: a journal file created without the store identity
    ("scripts/check-store-identity.sh", "src/engine/csr/graph_journal.c",
     "    if (!gs_journal_stamp(db, graph_id, seq, h.store_id, &h.identity_lsn))\n        return;",
     "    if (false)\n        return;",
     "a journal file a later database with the OID cannot tell from its own",
     "gs_journal_roll writes a journal header without the store identity"),
    # check-store-identity.sh: the install script leaves legacy_ok to be inferred
    ("scripts/check-store-identity.sh", "sql/extension/005_store_identity.sql",
     "SELECT pdb_store_identity_stamp(legacy_ok => false) IS NOT NULL AS store_identity_stamped;",
     "SELECT pdb_store_identity_stamp(NULL) IS NOT NULL AS store_identity_stamped;",
     "an identity stamp that does not say whether a live store's older files are its own",
     "does not state legacy_ok"),
    # check-store-identity.sh: redo of an identity record removes files with no LSN bound
    ("scripts/check-store-identity.sh", "src/engine/csr/graph_journal.c",
     "gs_store_files_reconcile(db, id, legacy_ok, true, lsn, &ours);",
     "gs_store_files_reconcile(db, id, legacy_ok, true, InvalidXLogRecPtr, &ours);",
     "redo of an older identity record removing a newer identity's files",
     "gs_journal_redo_identity removes files without bounding them by its record's LSN"),
    # check-store-identity.sh: the identity row read as each version is reached
    ("scripts/check-store-identity.sh", "src/engine/csr/graph_store.c",
     "    scan = table_beginscan(rel, snap, 0, NULL);\n    if (table_scan_getnextslot(scan, ForwardScanDirection, slot))\n    {\n        bool        isnull_db",
     "    scan = table_beginscan(rel, SnapshotSelf, 0, NULL);\n    if (table_scan_getnextslot(scan, ForwardScanDirection, slot))\n    {\n        bool        isnull_db",
     "a first use racing the identity worker's update reading no identity row",
     "gs_identity_read_row reads the identity row under a snapshot that judges each row version"),
    # check-store-identity.sh: the identity dropped mid-build by an invalidation
    ("scripts/check-store-identity.sh", "src/engine/csr/graph_store.c",
     "    if (gs_identity_locked)\n        gs_identity.recheck = true;\n    else\n        gs_identity.known = false;",
     "    gs_identity.known = false;",
     "a build under its build lock left no identity by an invalidation",
     "gs_identity_relcache_cb drops the identity while this transaction holds the identity table's lock"),
    # check-store-identity.sh: relation_size reads a header with the identity unknown
    ("scripts/check-store-identity.sh", "src/engine/tam/graph_tam.c",
     "    graph_store_identity_learn();\n",
     "",
     "ANALYZE in a fresh session sampling nothing and recording no rows",
     "pdb_tam_relation_size reads a base header before learning the store identity"),
    # check-rule-teeth-clock.sh: a pass with mutations not applied
    ("scripts/check-rule-teeth-clock.sh", "scripts/check-rule-teeth.sh",
     "    if bad or len(found) < len(groups):\n        sys.exit(1)\n",
     "    if bad:\n        sys.exit(1)\n",
     "a mutation run that passes when its time is up",
     "passes with no time to apply a mutation"),
    # check-rule-teeth-clock.sh: the step's start not counted from
    ("scripts/check-rule-teeth-clock.sh", "scripts/check-rule-teeth.sh",
     'float(os.environ.get("GATE_RULES_STARTED") or STARTED) + int(limit.group(1)) * BUDGET_SHARE\n',
     "STARTED + int(limit.group(1)) * BUDGET_SHARE\n",
     "a mutation run that does not know when the gate's step began",
     "passes when the gate's rules step has used its time"),
    # check-rule-teeth-clock.sh: the gate not saying when its step began
    ("scripts/check-rule-teeth-clock.sh", "docker-dev.sh",
     "    export GATE_RULES_STARTED\n",
     "",
     "a mutation run the gate stops at its limit with nothing reported",
     "is not told by docker-dev.sh when the gate's rules step began"),
    # check-rule-teeth-clock.sh: the gate running one rule's mutations alone
    ("scripts/check-rule-teeth-clock.sh", "docker-dev.sh",
     "    unset RULE_TEETH_ONLY\n",
     "",
     "a gate that leaves the other rules' mutations out",
     "is handed its caller's RULE_TEETH_ONLY by docker-dev.sh"),
    # check-rule-teeth-clock.sh: mutations left out where they can be tried
    ("scripts/check-rule-teeth-clock.sh", "scripts/check-rule-teeth.sh",
     'FLOCK = shutil.which("flock") is not None\nNEEDS_OF_HOST',
     "FLOCK = False\nNEEDS_OF_HOST",
     "a mutation run that leaves out what this host can try",
     "leaves mutations out on a host that can run their tests"),
    # check-host-lock.sh: the lock not taken
    ("scripts/check-host-lock.sh", "scripts/with-host-lock.sh",
     "if ! flock -n 9; then\n",
     "if false; then\n",
     "two long runs on one host at once",
     "a second command did not wait for the first"),
    # check-host-lock.sh: a run waiting for itself
    ("scripts/check-host-lock.sh", "scripts/with-host-lock.sh",
     'if [ "${PDB_HOST_LOCK_HELD:-}" = "$lock" ]; then\n',
     "if false; then\n",
     "a run under the lock waiting for the lock it holds",
     "a command under the lock waited for itself"),
    # check-host-lock.sh: the lock closed before the command starts
    ("scripts/check-host-lock.sh", "scripts/with-host-lock.sh",
     'export PDB_HOST_LOCK_HELD="$lock"\nexec "$@"\n',
     'export PDB_HOST_LOCK_HELD="$lock"\nexec "$@" 9<&-\n',
     "a lock the command does not hold",
     "a second command did not wait for the first"),
    # check-host-lock.sh: a run that starts itself again forever
    ("scripts/check-host-lock.sh", "scripts/with-host-lock.sh",
     '    export PDB_HOST_LOCK_HELD="$lock"\n    exec "$@"\n',
     '    exec "$@"\n',
     "a gate that never starts on a host without flock",
     "without flock, a run that starts itself again never starts"),
    # check-host-lock.sh: a lock file only its maker can read
    ("scripts/check-host-lock.sh", "scripts/with-host-lock.sh",
     "(umask 022; set -o noclobber;",
     "(set -o noclobber;",
     "a lock file that stops another user's runs",
     "another user cannot read a lock file made under umask 077"),
    # check-host-lock.sh: a waiting run that does not find the holder
    ("scripts/check-host-lock.sh", "scripts/with-host-lock.sh",
     '-ef "$lock" ]; then\n',
     '-ef /dev/null ]; then\n',
     "a waiting run that cannot say what it waits for",
     "the waiting command did not name the process it waited for"),
    # check-host-lock.sh: a description written through the shared name
    ("scripts/check-host-lock.sh", "scripts/with-host-lock.sh",
     'export PDB_HOST_LOCK_HELD="$lock"\nexec "$@"\n',
     'echo "$*" > "$lock"\nexport PDB_HOST_LOCK_HELD="$lock"\nexec "$@"\n',
     "a write through a link another user left in /tmp",
     "the file the lock's name links to was written to"),
    # check-host-lock.sh: a gate that starts without the lock
    ("scripts/check-host-lock.sh", "docker-dev.sh",
     'scripts/with-host-lock.sh" bash "$GATE_SELF" check "$@"',
     'scripts/ci/lint.sh"',
     "a gate beside another gate",
     "docker-dev.sh: run_full_check does not start itself again"),
    # check-gate-paths.sh: verdicts at a fixed host path two gates share
    ("scripts/check-gate-paths.sh", "docker-dev.sh",
     'GATE_VERDICTS="$GATE_RUN_DIR/verdicts.txt"',
     'GATE_VERDICTS="/tmp/pdb_gate/verdicts-$mode.txt"',
     "a gate's verdicts another gate overwrites",
     "fixed host path /tmp/pdb_gate/verdicts-"),
    # check-gate-paths.sh: a server removed with its log
    ("scripts/check-gate-paths.sh", "docker-dev.sh",
     'docker exec "$name" cat /tmp/postgres.log > "$GATE_SERVER_LOG_DIR/$name.log"',
     'true > "$GATE_SERVER_LOG_DIR/$name.log"',
     "a gate server's log lost when the gate removes it",
     "gate_servers_stop removes a server without first copying"),
    # check-gate-paths.sh: a server log that names no database
    ("scripts/check-gate-paths.sh", "docker-dev.sh",
     "log_line_prefix = '%m [%p] %d '",
     "log_line_prefix = '%m [%p] '",
     "a gate server's log lines that name no database",
     "gate_server_start sets no log_line_prefix naming the process"),
    # check-gate-paths.sh: a failure archive without the run's server log
    ("scripts/check-gate-paths.sh", "test/run_regress.sh",
     '"tail -c +$((log_offset + 1)) /tmp/postgres.log > /plexaridb/$archive/server.log"',
     '"true"', None, None),
    ("scripts/check-gate-paths.sh", "test/run_regress.sh",
     '"cat > /plexaridb/$archive/server.log"',
     '"cat > /dev/null"',
     "a regress failure archived without the server's log of the run",
     "the failure archive keeps no server.log of the run"),
    # check-gate-paths.sh: a regress template with no stamp of its library
    ("scripts/check-gate-paths.sh", "test/run_regress.sh",
     "-c \"COMMENT ON DATABASE $TEMPLATE IS 'plexaridb library $lib_id';\"",
     "-c \"SELECT 1;\"",
     "a regress template no clone can tell another build made",
     "the template is not stamped with the library that built it"),
    # check-gate-paths.sh: the loader check cloning the regress suite's template
    ("scripts/check-gate-paths.sh", "test/test_bench_harness.py",
     'CREATE DATABASE {db} TEMPLATE {template}',
     'CREATE DATABASE {db} TEMPLATE contrib_regression_template',
     "the loader check reading whatever template a regress run left",
     "a database cloned from contrib_regression_template"),
    # check-gate-paths.sh: the stamp read and never compared
    ("scripts/check-gate-paths.sh", "test/test_bench_harness.py",
     'stamp != f"plexaridb library {installed}"',
     'False',
     "a template another library built, cloned anyway",
     "the loader check's template stamp is not compared"),
    # check-regress-vacuous.sh over the isolation specs: an always-true step
    ("scripts/check-regress-vacuous.sh", "test/isolation/specs/heavy_concurrent.spec",
     "    SELECT pdb_triangle_count(true) AS triangles;",
     "    SELECT pdb_triangle_count(true) >= 0 AS ok;",
     "an isolation step whose comparison is always true",
     "heavy_concurrent.spec: 1 always-true comparisons"),
    # check-redaction-lexer.sh: a redaction function masking by pattern
    ("scripts/check-redaction-lexer.sh", "sql/modules/utilities/search_security.sql",
     "    RETURN v_out;",
     "    RETURN regexp_replace(\n        v_out, 'x', 'y');",
     "a redaction function that masks with a regular expression over two lines",
     "pdb_redact_query_properties uses regexp_*"),
    ("scripts/check-redaction-lexer.sh", "sql/modules/utilities/search_security.sql",
     "            OR strpos(p_query, E'\\\\') > 0",
     "            OR p_query ~ 'x'",
     "a redaction function that tests the query with the ~ operator",
     "pdb_redact_query_properties uses a ~ operator"),
    ("scripts/check-redaction-lexer.sh", "sql/modules/utilities/search_security.sql",
     "CREATE OR REPLACE FUNCTION pdb_list_sensitive_properties()",
     "CREATE OR REPLACE FUNCTION pdb_mask_list(t text) RETURNS boolean LANGUAGE sql AS $m$ SELECT t SIMILAR TO 'x' $m$;\n"
     "CREATE OR REPLACE FUNCTION pdb_list_sensitive_properties()",
     "a function in the redaction section, whatever its name, that uses SIMILAR TO",
     "pdb_mask_list uses SIMILAR TO"),
    # check-isolation-interleave.sh: a spec whose sessions hold nothing open
    # across another's step, and a sequential spec's marker without a reason
    ("scripts/check-isolation-interleave.sh", "test/isolation/specs/pagerank_concurrent.spec",
     "step s2_begin { BEGIN; }", "step s2_begin { SELECT 1; }", None, None),
    ("scripts/check-isolation-interleave.sh", "test/isolation/specs/pagerank_concurrent.spec",
     "step s1_rr { BEGIN ISOLATION LEVEL REPEATABLE READ; }", "step s1_rr { SELECT 1; }",
     "a spec whose steps each run in their own transaction",
     "pagerank_concurrent.spec: no permutation runs a step"),
    ("scripts/check-isolation-interleave.sh", "test/isolation/specs/base_node_memo.spec",
     "# isolation-interleave: none -- ", "# isolation-interleave: ",
     "a sequential spec whose marker gives no reason",
     "base_node_memo.spec: no permutation runs a step"),
    # check-function-policy.sh: pdb_sql text stays inside its parentheses
    # and a restricted session's text is classified
    (FP, TRV, '        appendStringInfo(sql, " AND n.node_id %s IN (%s)",',
     '        appendStringInfo(sql, " AND n.node_id %s IN %s",',
     "a site that places pdb_sql text outside parentheses",
     'places pdb_sql text outside a "(%s)" slot'),
    (FP, SQT, '    return psprintf("%s\\n", text);', '    return pstrdup(text);',
     "the checked text returned without the newline that ends a trailing comment",
     "must return the text and a newline"),
    (FP, SQT, "    if (p->provolatile == PROVOLATILE_VOLATILE)",
     "    if (p->provolatile == 'x')",
     "a VOLATILE function admitted in pdb_sql text",
     "classify_function no longer refuses a VOLATILE function"),
    (FP, SQT, "        check_enable_rls(rte->relid, check_as, true) != RLS_ENABLED)",
     "        false)",
     "an extension's relation read without row security",
     "check_relation no longer admits an extension's relation only under row security"),
    (FP, SQT, "    if (list_length(raw) != 1)", "    if (list_length(raw) < 1)",
     "several statements admitted as one pdb_sql text",
     "cypher_sql_text_checked no longer refuses more than one statement"),
    # check-admin-clauses.sh: a USE may precede a command, and only so
    (AC, CP, "    if (p->clause_depth == 0 && before == 1 && p->top_use)",
     "    if (p->clause_depth == 0 && before >= 1 && p->top_use)",
     "a USE exception that admits clauses between the USE and the command",
     "USE exception is not exactly one USE first"),
    (AC, CP, "    return tag == CYP_AST_CREATE_DATABASE || tag == CYP_AST_DROP_DATABASE ||\n"
             "           tag == CYP_AST_SHOW_DATABASES;",
     "    return tag == CYP_AST_CREATE_DATABASE || tag == CYP_AST_DROP_DATABASE;",
     "SHOW DATABASES admitted after a USE",
     "does not name exactly CREATE, DROP and SHOW DATABASE"),
    # check-algorithm-role-reads.sh: the NOT_STORE_READS exemption
    (RR, GS, GSN, GSN + "    (void) graph_store_is_stale();\n",
     "a store read in a function the exemption reaches",
     RX + "gs_register_callbacks_now, which it reaches, calls graph_store_is_stale"),
    (RR, GS, "graph_store_register_xact_callbacks(void)\n{\n",
     "graph_store_register_xact_callbacks(void)\n{\n    (void) SPI_connect();\n",
     "SPI in the exempt function itself",
     RX + "graph_store_register_xact_callbacks, which it reaches, calls SPI_connect"),
    (RR, RR, '    "graph_store_register_xact_callbacks": "arms this backend\'s transaction callbacks; reads nothing",\n',
     "", "the exemption removed: the writers that arm the callbacks are store readers",
     "pdb_create_edge is SQL-callable and reaches the store with no gate"),
    (RR, GS, "static void\ngs_register_callbacks_now(void)\n{\n",
     "static void\ngs_teeth_probe(void)\n{\n    (void) open(\"/dev/null\", 0);\n}\n\n"
     "static void\ngs_register_callbacks_now(void)\n{\n    gs_teeth_probe();\n",
     "a file read through a helper the exemption reaches", RX + "gs_teeth_probe, which it reaches, calls open"),
    (RR, GS, GSN, GSN + "    (void) GetCatalogSnapshot(InvalidOid);\n",
     "a catalog snapshot taken where the exemption reaches",
     RX + "gs_register_callbacks_now, which it reaches, calls GetCatalogSnapshot"),
    (RR, GS, GSN, GSN + "    (void) get_current_graph_id();\n",
     "a call outside the file",
     RX + "gs_register_callbacks_now, which it reaches, calls get_current_graph_id, outside the file"),
    (RR, GS, "static void\ngs_register_callbacks_now(void)\n{\n",
     "static void\ngs_teeth_reader(void)\n{\n    (void) graph_store_is_stale();\n}\n\n"
     "static void\ngs_register_callbacks_now(void)\n{\n    void (*fp) (void) = gs_teeth_reader;\n\n    (void) fp;\n",
     "a store read behind a function pointer", RX + "gs_teeth_reader, which it reaches, calls graph_store_is_stale"),
    (RR, GS, "static void\ngs_register_callbacks_now(void)\n{\n",
     "#define GS_TEETH_READ() graph_store_is_stale()\n"
     "static void\ngs_register_callbacks_now(void)\n{\n    (void) GS_TEETH_READ();\n",
     "a store read behind a macro", RX + "GS_TEETH_READ, which it reaches, calls graph_store_is_stale"),
    (RR, GS, "static void\ngs_register_callbacks_now(void)\n{\n",
     "static void\ngs_teeth_reader(void)\n{\n    (void) graph_store_is_stale();\n}\n\n"
     "static void (*const gs_teeth_tab[]) (void) = {gs_teeth_reader};\n\n"
     "static void\ngs_register_callbacks_now(void)\n{\n    gs_teeth_tab[0]();\n",
     "a store read dispatched through a file-scope table of function pointers",
     RX + "gs_teeth_reader, which it reaches, calls graph_store_is_stale"),

    # check-projection-owner.sh item 10: one lookup for a handle holder
    (PO, GP, DJ, "static int32\ndj_count(const char *name)\n{\n    return projection_store_node_count(name) * 0;\n}\n\n" + DJ,
     None, None),
    (PO, GP, "    src_idx = projection_csr_idx_of(&csr, source_id);",
     "    src_idx = projection_csr_idx_of(&csr, source_id) + dj_count(name);",
     "a lookup by name through a helper, after the handle",
     DJH + "(projection_store_get_csr, projection_store_node_count)"),
    (PO, GP, DJ_CSR, "    i = projection_store_node_count(name);\n" + DJ_CSR,
     "a lookup by name before the handle, sizing what the handle indexes",
     DJH + "(projection_store_get_csr, projection_store_node_count)"),
    (PO, GP, DJ, "static bool\ndj_take(const char *n, ProjectionCSR *c)\n{\n    return projection_store_get_csr(n, c);\n}\n\n" + DJ,
     None, None),
    (PO, GP, DJ_CSR, DJ_CSR.replace("projection_store_get_csr(name, &csr)", "dj_take(name, &csr)")
     + "\n        i = projection_store_node_count(name);",
     "the handle taken through a wrapper, then a lookup",
     DJH + "(projection_store_get_csr, projection_store_node_count)"),
    (PO, GP, DJ, "static bool\ndj_take(const char *n, ProjectionCSR *c)\n{\n    return projection_store_get_csr(n, c);\n}\n\n" + DJ,
     None, None),
    (PO, GP, "    if (!projection_store_get_csr(name, &csr))\n        elog(ERROR, \"projection '%s' not found\", name);\n    if ((csr.flags",
     "    if (!dj_take(name, &csr) || !dj_take(name, &csr))\n        elog(ERROR, \"projection '%s' not found\", name);\n    if ((csr.flags",
     "a handle-taking wrapper called twice", DJH + "(projection_store_get_csr)"),
    (PO, GP, DJ, "#define DJ_COUNT(n) projection_store_node_count(n)\n" + DJ,
     "a lookup behind a macro", "macro DJ_COUNT names a projection lookup"),
    (PO, GP, DJ, "#define DJ_LOOKUP(x) projection_store_##x\n" + DJ,
     "a lookup name built by token pasting", "macro DJ_LOOKUP pastes tokens into a projection name"),
    (PO, GP, DJ_CSR, "    int32 (*cnt) (const char *) = projection_store_node_count;\n\n    (void) cnt;\n" + DJ_CSR,
     "a lookup behind a function pointer", "projection_store_node_count named without a call"),
    (PO, "src/engine/storage/graphview.c", "GraphView *\ngraphview_projection(const char *name)\n",
     "int32\ngv_teeth_count(const char *n)\n{\n    return projection_store_node_count(n);\n}\n\n"
     "GraphView *\ngraphview_projection(const char *name)\n", None, None),
    (PO, GP, "    src_idx = projection_csr_idx_of(&csr, source_id);",
     "    src_idx = projection_csr_idx_of(&csr, source_id) + gv_teeth_count(name) * 0;",
     "a lookup through a helper in another file",
     DJH + "(projection_store_get_csr, projection_store_node_count)"),
    (PO, PS, "int32\nprojection_csr_idx_of(",
     "int32\nprojection_store_idx_of(const char *name, int32 id)\n{\n    return -1;\n}\n\nint32\nprojection_csr_idx_of(",
     "the name-based index lookup back", "a name-based index lookup (projection_store_idx_of) is back"),
    # item 8: the transaction-end unmap, its marks and limit, the build's check
    (PO, PS, "    if (projection_retired_n >= PROJECTION_RETIRED_MAX)\n        return 1;",
     "", "the count limit removed", "projection_cache_unmap retires without a cap"),
    (PO, PS, "    if (event != XACT_EVENT_COMMIT && event != XACT_EVENT_ABORT &&",
     "    if (event != XACT_EVENT_COMMIT &&",
     "an abort no longer releases the retired mappings",
     "projection_retired_release does not act on XACT_EVENT_ABORT"),
    (PO, PS, "    e->handed_out      = true;",
     "    e->handed_out      = true;\n    if (e->size == 0)\n        e->handed_out = false;",
     "a mark cleared outside the transaction's end",
     "projection_store_get_csr clears a mapping's mark"),
    (PO, PS, "    memcpy(result, e->node_ids, e->node_count * sizeof(int64));",
     "    result = (int64 *) e->node_ids;",
     "an accessor other than get_csr hands out a pointer into the mapping",
     "projection_store_get_all_nodes hands out e->node_ids"),
    (PO, PS, "    if (e->base != NULL && e->base != MAP_FAILED && !e->handed_out)",
     "    if (e->base != NULL && e->base != MAP_FAILED)",
     "a handed-out mapping unmapped at once",
     "projection_cache_unmap unmaps a mapping get_csr may have handed out"),
    (PO, PS, "        int         why = projection_cache_forget_refusal(name);",
     "        int         why = 0;",
     "the build no longer checks the limit before it publishes",
     "the build does not check the retired mappings' limit"),
    (PO, PS, "        int         why = projection_cache_forget_refusal(name);",
     "        int         why = 0;", None, None),
    (PO, PS, CLAIM, CLAIM + "\n        (void) projection_cache_forget_refusal(name);",
     "the build's limit check moved after its slot claim",
     "the build does not check the retired mappings' limit"),

    # check-spi-search-path.sh item 4: SQL run as another role is pinned
    (SP, PD, PIN, "    nest = 0;",
     "an owner's read without the search_path pin",
     "pdb_read_as_owner switches to owner without pdb_owner_search_path_pin() before it"),
    (SP, PD, PIN, "    if (OidIsValid(owner))\n        nest = pdb_owner_search_path_pin();\n    else\n        nest = 0;",
     "the pin taken in a branch", "pdb_read_as_owner takes pdb_owner_search_path_pin() in a branch"),
    (SP, PD, "        SetUserIdAndSecContext(save_userid, save_sec);\n        pdb_owner_search_path_restore(nest);\n    }\n    PG_END_TRY();\n    return ret;",
     "        SetUserIdAndSecContext(save_userid, save_sec);\n    }\n    PG_END_TRY();\n    pdb_owner_search_path_restore(nest);\n    return ret;",
     "the restore outside PG_FINALLY", "pdb_read_as_owner restores the search_path pin outside PG_FINALLY"),
    (SP, PD, '"search_path", "pg_catalog, pg_temp"', '"search_path", "pg_catalog, public"',
     "the pin no longer pg_catalog, pg_temp", "pdb_owner_search_path_pin does not set search_path"),
    (SP, PD, "GUC_ACTION_SAVE,\n                             true, 0, false);",
     "GUC_ACTION_SAVE,\n                             false, 0, false);",
     "the pin set without changeVal", "pdb_owner_search_path_pin does not set search_path"),
    (SP, PD, "    AtEOXact_GUC(false, nest);", "    (void) nest;",
     "the restore no longer restoring", "pdb_owner_search_path_restore does not call AtEOXact_GUC"),
    (SP, PD, PIN, PIN + "\n    SetCurrentRoleId(GetUserId(), false);",
     "another way to switch role: SetCurrentRoleId", "SetCurrentRoleId( changes the role"),
    (SP, PD, PIN, PIN + "\n    (void) set_config_option(\"role\", \"none\", PGC_USERSET, PGC_S_SESSION, GUC_ACTION_SAVE, true, 0, false);",
     "another way to switch role: the role setting", 'set_config_option("role" changes the role'),
    (SP, PD, PIN, PIN + "\n    (void) SPI_execute(\"SET LOCAL ROLE nobody\", false, 0);",
     "another way to switch role: SQL", "SQL that switches role"),
    (SP, PD, "char *\npdb_ext_qualified(", "#define PDB_TEETH_AS(o) SetUserIdAndSecContext(o, 0)\n\nchar *\npdb_ext_qualified(",
     "a switch inside a macro", "macro PDB_TEETH_AS switches identity"),
    (SP, "enterprise/src/plexaridb_enterprise.c", "PG_MODULE_MAGIC;",
     "PG_MODULE_MAGIC;\n\nstatic void\nteeth_switch(void)\n{\n    SetCurrentRoleId(GetUserId(), false);\n}",
     "a switch in the enterprise extension", "enterprise/src/plexaridb_enterprise.c"),
    (SP, PD, PIN, PIN + "\n    SetConfigOption(\"role\", \"none\", PGC_USERSET, PGC_S_SESSION);",
     "a switch by SetConfigOption", 'SetConfigOption("role" changes the role'),
    (SP, PD, PIN, PIN + "\n    (void) DirectFunctionCall2(set_config_by_name, 0, 0);",
     "a switch by set_config_by_name", "set_config_by_name changes the role"),
    (SP, PD, PIN, PIN + "\n    (void) SPI_execute(\"SELECT set_config('role', 'nobody', true)\", false, 0);",
     "a switch by set_config in SQL", "SQL that switches role"),
    (SP, PD, PIN, PIN + "\n    (void) SPI_execute(\"SET \" \"ROLE nobody\", false, 0);",
     "a switch split over adjacent literals", "SQL that switches role"),


    # check-edge-type-quota.sh: no lock every registrant shares
    (ETQ, ETL, "        got = LockAcquire(&tag, ExclusiveLock, false, true);\n        if (got == LOCKACQUIRE_NOT_AVAIL)",
     "        got = LockAcquire(&tag, ExclusiveLock, false, false);\n        if (got == LOCKACQUIRE_NOT_AVAIL)",
     "an id reservation that waits on another registration's id",
     "_pdb_edge_type_reserve must take each id lock without waiting"),
    (ETQ, ETL, "        got = LockAcquire(&tag, ExclusiveLock, false, true);\n        if (got != LOCKACQUIRE_NOT_AVAIL)",
     "        got = LockAcquire(&tag, ExclusiveLock, false, false);\n        if (got != LOCKACQUIRE_NOT_AVAIL)",
     "a wait for the id the store's base has under the type's name",
     "edge_type_lock_own_id must take each id lock without waiting"),
    (ETQ, ETL, "    SET_LOCKTAG_ADVISORY(tag, MyDatabaseId, (uint32) (h >> 32), (uint32) h,\n",
     "    SET_LOCKTAG_ADVISORY(tag, MyDatabaseId, 0, 0,\n",
     "one registration lock every registrant shares",
     "pdb_edge_type_lock must lock the registrant"),
    (ETQ, SCH, "    IF v_allowed IS NOT NULL AND NOT (p_edge_type = ANY (v_allowed)) THEN",
     "    IF false THEN",
     "a registration that skips plexaridb.allowed_edge_types",
     "does not refuse a name outside plexaridb.allowed_edge_types"),
    # check-quoted-names.sh: a stored command name loses its backticks
    (QN, CP, "            cc->constraint_name = ident_value(name_tok);",
     "            cc->constraint_name = text;",
     "a CREATE CONSTRAINT name stored with its backticks",
     "constraint_name takes a token's raw text"),
    # check-edge-type-quota.sh: every new type charged to the engine's registrant key
    (ETQ, SCH, "                                   THEN EXCLUDED.registered_role\n",
     "                                   THEN pdb_edge_types.registered_role\n",
     "an id assigned on conflict with no role charged",
     "ON CONFLICT branch assigns an id without recording registered_role"),
    (ETQ, SCH, "            _pdb_edge_type_registrant_tenant(), _pdb_edge_type_registrant_role())",
     "            _pdb_edge_type_registrant_tenant(), NULL)",
     "a new type charged to no role",
     "INSERT does not record registered_tenant and registered_role"),
    ("scripts/check-role-keys.sh", SCH,
     "    ADD COLUMN IF NOT EXISTS registered_role REGROLE\n",
     "    ADD COLUMN IF NOT EXISTS registered_role NAME\n",
     "the edge-type quota charged by role name again",
     "pdb_edge_types.registered_role is NAME"),
    ("scripts/check-role-keys.sh", SCH,
     "    UPDATE pdb_edge_types g SET registered_role = NULL\n"
     "     WHERE g.registered_role::oid <> 0\n",
     "    UPDATE pdb_edge_types g SET registered_role = NULL\n"
     "     WHERE g.type_id IS NULL AND g.registered_role::oid <> 0\n",
     "a release of the quota's charges that asks more than whether the role exists",
     "the release in pdb_edge_types asks more than whether the role exists"),
    ("scripts/check-role-keys.sh", SCH,
     "    UPDATE pdb_edge_types g SET registered_role = NULL\n"
     "     WHERE g.registered_role::oid <> 0\n"
     "       AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles r WHERE r.oid = g.registered_role::oid);\n",
     "",
     "a dropped role's charges never released",
     "pdb_edge_types names roles by REGROLE and no _pdb_..._rows_sweep()"),
    (ETQ, SCH, "-- _pdb_edge_type_lock -- the registrant's lock (edge_type_lock.c): one",
     "CREATE OR REPLACE FUNCTION pdb_teeth_reg(p TEXT) RETURNS smallint LANGUAGE sql\n"
     "SECURITY DEFINER SET search_path = plexaridb, pg_catalog, pg_temp\n"
     "AS $$ SELECT pdb_edge_type_id(p) $$;\n\n"
     "-- _pdb_edge_type_lock -- the registrant's lock (edge_type_lock.c): one",
     "a SECURITY DEFINER function that registers types as its owner",
     "SECURITY DEFINER function pdb_teeth_reg registers relationship types"),
    (ETQ, ETL, "    Oid         outer = GetOuterUserId();", "    Oid         outer = GetUserId();",
     "the registrant named by the definer frame's user",
     "edge_type_registrant must name the outer role"),
    # check-statement-settings.sh: a setting for one statement ends with it
    (SSR, TRV, '        collapse_hint("plan_cache_mode", "force_custom_plan");\n',
     '        SPI_execute("SET LOCAL plan_cache_mode = force_custom_plan", false, 0);\n',
     "a multi-hop read that leaves force_custom_plan set for the transaction",
     "SET LOCAL plan_cache_mode outlives its statement"),
    # check-kept-plans.sh: a plan is kept by SPI, which analyses it again for another role
    (KPR, MUTC, "    plan = kept_text_plan(sql, nargs, types);\n    if (plan != NULL)\n    {\n        kept_point_reads++;\n",
     "    plan = kept_text_plan(sql, nargs, types);\n    (void) pg_plan_query(NULL, sql, 0, NULL);\n    if (plan != NULL)\n    {\n        kept_point_reads++;\n",
     "a kept read planned by hand, outside the plan cache",
     "pg_plan_query plans or runs a statement outside SPI"),
    # check-merge-lock.sh: a path MERGE checks its snapshot before it creates
    (MLR, MUTC, "                for (k = 0; k < mn->path_lock_count; k++)\n"
     "                    cypher_merge_creating(&descs[k]);\n",
     "",
     "a path MERGE that creates without the snapshot check",
     "exec_merge_path does not call cypher_merge_creating"),
    # check-merge-lock.sh: a path MERGE's rows wait to be created together only outside row security
    (MLR, MUTC, "        pdb_session_restricted() || pdb_row_security_restricts() ||\n"
     "        create_hook_enabled(true) || create_hook_enabled(false) ||\n",
     "        pdb_session_restricted() ||\n"
     "        create_hook_enabled(true) || create_hook_enabled(false) ||\n",
     "a path MERGE whose rows wait under row security",
     "merge_path_batch_applies does not ask pdb_row_security_restricts()"),
    # check-merge-lock.sh: under REPEATABLE READ a path MERGE's row sees the rows before it
    (MLR, MUTC, "        PushCopiedSnapshot(GetActiveSnapshot());\n        UpdateActiveSnapshotCommandId();\n",
     "        PushCopiedSnapshot(GetActiveSnapshot());\n",
     "a path MERGE matching under a snapshot without the statement's earlier rows",
     "merge_path_push_snapshot does not carry the current command"),
    # check-merge-lock.sh: a repeated key is matched after the waiting rows are written
    (MLR, MUTC, "            if (merge_path_key_waits(&waiting, key, false))\n            {\n"
     "                merge_path_write_waiting(mn, ctx, &waiting, found_of);\n",
     "            if (merge_path_key_waits(&waiting, key, false))\n            {\n",
     "a row matched before the waiting row with its key is written",
     "exec_merge_path does not write the waiting rows before the match"),
    # check-merge-lock.sh: a row of a path MERGE waits only after its snapshot check
    (MLR, MUTC, "                for (k = 0; k < mn->path_lock_count; k++)\n"
     "                    cypher_merge_creating(&descs[k]);\n"
     "                if (batch)\n                    waits = true;\n",
     "                if (batch)\n                    waits = true;\n"
     "                for (k = 0; k < mn->path_lock_count; k++)\n"
     "                    cypher_merge_creating(&descs[k]);\n",
     "a row of a path MERGE that waits before its snapshot check",
     "exec_merge_path calls cypher_merge_creating after a row's wait"),
    # check-merge-lock.sh: tenants lock apart only as the engine keeps them apart
    (MLR, MUTC, "    d->rel_type = mn->rel_type;\n    d->start_id = start_id;\n    d->end_id = end_id;\n    d->properties = props;\n    d->tenant = ctx->scope_tenant_id;\n",
     "    d->rel_type = mn->rel_type;\n    d->start_id = start_id;\n    d->end_id = end_id;\n    d->properties = props;\n",
     "a relationship MERGE locked with no tenant under one",
     "merge_rel_desc does not name the statement's tenant"),
    (MLR, MLC, "    if (tenant != merge_tenant_hash(cypher_exec_scope_tenant_now()) ||", "    if (false &&",
     "a MERGE that creates after plexaridb.tenant_id changed",
     "cypher_merge_creating must refuse a changed plexaridb.tenant_id"),
    # check-delta-slot-counts.sh: the buffer's counts and the build time they belong to
    ("scripts/check-delta-slot-counts.sh", "src/engine/csr/graph_store.c",
     "        int32 delta_cnt = graph_store_delta_count();\n",
     "        DeltaSlot *bfs_slot = graph_store_get_my_slot();\n        int32 delta_cnt = bfs_slot->count + gs_staged_count;\n",
     "a walk reading the slot's count by itself",
     "reads a slot's count without its lock"),
    ("scripts/check-delta-slot-counts.sh", "src/engine/csr/graph_store.c",
     "    LWLockAcquire(s->lock, LW_EXCLUSIVE);\n    gs_slot_change_begin(s);\n\n    if (prefix_count > s->count)",
     "    LWLockAcquire(s->lock, LW_EXCLUSIVE);\n\n    if (prefix_count > s->count)",
     "a build emptying the buffer unmarked",
     "delta_consume_prefix() empties the buffer outside"),
    ("scripts/check-delta-slot-counts.sh", "src/engine/csr/graph_store.c",
     " gs_view_cache->snap_lxid == GS_MY_LXID &&", "",
     "a view used again after this session's own commit",
     "not its transaction (snap_lxid)"),
    # check-store-truncate-order.sh: the TRUNCATE empties the store in one section
    ("scripts/check-store-truncate-order.sh", "src/engine/csr/graph_store.c",
     "    gs_truncate_store_files();\n    graph_store_close();\n",
     "    graph_store_invalidate();\n    gs_truncate_store_files();\n",
     "the TRUNCATE moving the time and the buffer before the base",
     "graph_store_truncate_trigger calls graph_store_invalidate"),
    ("scripts/check-store-truncate-order.sh", "src/engine/csr/graph_store.c",
     "        s->truncations++;\n        s->truncate_steps++;\n        s->last_build_time = gs_own_build_time = GetCurrentTimestamp();\n",
     "        s->last_build_time = gs_own_build_time = GetCurrentTimestamp();\n        s->truncations++;\n        s->truncate_steps++;\n",
     "the TRUNCATE stamping the time before it counts itself",
     "the build time stamped is missing or out of order"),
    ("scripts/check-store-truncate-order.sh", "src/engine/storage/membership_guard.c",
     "        graph_store_truncate_hold_tables(td->tg_relation);\n", "",
     "the TRUNCATE holding the relationship tables only after the satellites",
     "pdb_scope_truncate_guard does not call graph_store_truncate_hold_tables"),
    ("scripts/check-store-truncate-order.sh", "src/engine/csr/graph_store.c",
     "            if (behind && slot->truncations != gs.loaded_truncations)",
     "            if (behind && false)",
     "a reader behind a TRUNCATE reading across it",
     "does not refuse a mapping behind a TRUNCATE"),
    ("scripts/check-store-truncate-order.sh", "src/engine/csr/graph_store.c",
     "        s->sidecar_loaded = true;\n        s->truncations++;\n",
     "        s->truncations++;\n",
     "the TRUNCATE leaving the buffer's replayed mark to a stale replay",
     "the replayed mark kept is missing or out of order"),
    ("scripts/check-store-truncate-order.sh", "src/engine/tam/graph_tam.c",
     "        graph_store_refuse_behind_truncate();\n", "",
     "a parallel leader naming a base from before a TRUNCATE",
     "names its base without refusing one from before a TRUNCATE"),
    ("scripts/check-store-truncate-order.sh", "src/engine/csr/graph_store.c",
     "s->truncate_steps != steps_at_start", "false",
     "a build publishing a graph from before a TRUNCATE",
     "gs_build_place_base: the TRUNCATE's steps compared is missing"),
    ("scripts/check-store-truncate-order.sh", "src/engine/csr/graph_store.c",
     "            slot->truncate_steps++;\n", "",
     "a TRUNCATE whose roll a build in progress does not see",
     "does not move truncate_steps with the journal's roll"),
    ("scripts/check-store-truncate-order.sh", "src/engine/csr/graph_store.c",
     "            pre_build_truncate_steps = build_slot->truncate_steps;\n", "",
     "a build that does not note the TRUNCATEs before it",
     "does not record truncate_steps with its journal position"),
    ("scripts/check-store-truncate-order.sh", "src/engine/csr/graph_store.c",
     "        s->truncate_steps++;\n        LWLockRelease(s->lock);\n    }\n\n    if (!gs_floor",
     "        LWLockRelease(s->lock);\n    }\n\n    if (!gs_floor",
     "a standby's build taking away the floor redo wrote",
     "graph_store_redo_truncate does not move truncate_steps before it writes"),
    ("scripts/check-file-trailers.sh", "src/engine/csr/graph_journal.c",
     "    fd = open(gs_journal_segment_path(db, graph_id, seq), O_RDWR | O_APPEND);\n    if (fd < 0 && errno != ENOENT)",
     "    fd = open(gs_journal_segment_path(db, graph_id, seq), O_RDWR | O_APPEND | O_CREAT, 0600);\n    if (fd < 0 && errno != ENOENT)",
     "a journal file made before its header",
     "gs_journal_open_append makes a file and is not listed"),
    # check-file-trailers.sh: a file published by a rename ends in a trailer its readers check
    ("scripts/check-file-trailers.sh", "src/engine/csr/graph_store_segment.c",
     "            {&trailer, sizeof(trailer)},\n", "",
     "a fold segment written without its trailer",
     "gs_segment_write does not write the trailer"),
    ("scripts/check-file-trailers.sh", "src/engine/csr/graph_store_segment.c",
     "    why = !seg->names_base ? NULL\n"
     "                           : pdb_mapped_trailer_invalid(seg->map, seg->map_size,\n"
     "                                                        sizeof(GsSegmentHeader), hdr->build_id);\n",
     "    why = NULL;\n",
     "a fold segment opened without its trailer read",
     "gs_segment_open does not check the trailer"),
    ("scripts/check-file-trailers.sh", "src/engine/csr/projection_store.c",
     "        why = pdb_file_trailer_invalid(&trailer, hdr->build_id);\n", "        why = NULL;\n",
     "a projection read without its trailer",
     "projection_header_read does not check the trailer"),
    ("scripts/check-file-trailers.sh", "src/engine/csr/projection_store.c",
     "    ok = projection_header_read(fd, &st, path, owner, &hdr);\n",
     "    ok = read(fd, &hdr, sizeof(hdr)) == (ssize_t) sizeof(hdr) &&\n"
     "         projection_header_valid(&hdr, owner);\n",
     "a projection's header accepted by a reader of its own",
     "projection_file_header_ok calls projection_header_valid"),
    ("scripts/check-file-trailers.sh", "src/engine/csr/graph_store.c",
     "        if (!gs_segment_is_of_base(&seg, gs.header))\n",
     "        if (seg.fp.base_node_count != gs.header->node_count)\n",
     "a fold segment read beside a base it does not name",
     "gs_segments_load does not ask gs_segment_is_of_base"),
    ("scripts/check-file-trailers.sh", "src/engine/csr/graph_store.c",
     "    return (!seg->names_base || seg->fp.base_build_id == base.base_build_id) &&\n           seg->fp",
     "    return seg->fp",
     "a fold segment matched to a base by its counts alone",
     "gs_segment_is_of_base does not compare the build id"),
    ("scripts/check-file-trailers.sh", "src/engine/csr/graph_store.c",
     "    fp->base_build_id = (hdr->flags & GRAPH_STORE_FLAG_BUILD_ID) ? hdr->build_id : 0;\n",
     "    fp->base_build_id = 0;\n",
     "a fold segment that names no base",
     "gs_segment_name_base does not record the base's build id"),
    ("scripts/check-file-trailers.sh", "src/engine/csr/graph_store.c",
     "    gs_retention_journal_pos(&bp);\n    held = gs_checkpoints_hold();\n",
     "    gs_base_journal_pos(&bp);\n    held = gs_checkpoints_hold();\n",
     "a journal roll pruning up to the last fold",
     "rolls the journal and prunes from a position"),
    ("scripts/check-file-trailers.sh", "src/engine/csr/projection_store.c",
     "(enableFsync && gs_msync_pieces(base, file_size) != 0) || pg_fsync(fd) != 0",
     "msync(base, file_size, MS_ASYNC) != 0",
     "a projection published before it is on disk",
     "projection_store_build renames a file it has not synced"),
    ("scripts/check-file-trailers.sh", "src/engine/csr/csr_janitor.c",
     "#include \"postgres.h\"\n",
     "#include \"postgres.h\"\nstatic int janitor_publish(const char *a, const char *b)\n{\n    return rename(a, b);\n}\n",
     "a new file published by a rename and declared nowhere",
     "janitor_publish publishes a file"),
    # check-staged-scans.sh: a per-row reader does not scan the whole staging
    ("scripts/check-staged-scans.sh", "src/engine/csr/graph_store.c",
     "    return gs_staged_count > 0 && gs_staged_ncount > 0;\n",
     "    int i;\n\n    for (i = 0; i < gs_staged_count; i++)\n        if (GS_OP_IS_NODE(gs_staged[i].op))\n            return true;\n    return false;\n",
     "the staged-node test scanning every staged entry again",
     "gs_staged_has_node_ops loops over the whole staging"),
    # check-transition-table-ctes.sh rule 3: no subquery per transition row
    ("scripts/check-transition-table-ctes.sh", "sql/extension/001_schema.sql",
     "          FROM (SELECT node_labels, COUNT(*) AS n FROM old_rows GROUP BY node_labels) g,\n",
     "          FROM (SELECT ARRAY(SELECT DISTINCT u FROM unnest(node_labels) u WHERE u IS NOT NULL)"
     " AS node_labels, 1 AS n FROM old_rows) g,\n",
     "the label-count delete trigger building each row's labels in a subquery again",
     "_pdb_label_counts_maintain_del"),
    # check-merge-lock.sh: no advisory tag in PostgreSQL's own fields
    (MLR, "src/engine/storage/label_counts.c",
     "    SET_LOCKTAG_ADVISORY(tag, MyDatabaseId, 0, 0, PDB_COUNT_FOLD_LOCK_FIELD);",
     "    SET_LOCKTAG_ADVISORY(tag, MyDatabaseId, 0, 0, 1);",
     "the count fold's lock built in the user's advisory field",
     "an advisory tag in PostgreSQL's field 1 or 2"),
    # check-restricted-procedures.sh: the CALL readers' admission
    (RP, CF, "    if (r == NULL || pdb_engine_scope_set())", "    if (r == NULL)",
     "the CALL readers admitted under an engine scope setting",
     "scope_reader_admitted: it does not refuse under an engine scope setting"),
    (RP, CF, "pg_class_aclcheck(relid, GetUserId(), ACL_SELECT) != ACLCHECK_OK)", "false)",
     "the CALL readers admitted to a role without SELECT on the store's sources",
     "scope_reader_admitted: it does not require SELECT on the store source tables"),
    (RP, "sql/extension/003_graph_algorithms.sql",
     "AS 'MODULE_PATHNAME', 'pdb_connected_components'\nLANGUAGE C STABLE;",
     "AS 'MODULE_PATHNAME', 'pdb_connected_components'\nLANGUAGE C STABLE SECURITY DEFINER;",
     "an admitted reader made SECURITY DEFINER",
     "pdb_connected_components is listed but does not pass: pdb_connected_components: an overload is SECURITY DEFINER"),
    (RP, "src/engine/algorithms/structure/connected_components.c",
     "    if (SRF_IS_FIRSTCALL()) {\n",
     "    if (SRF_IS_FIRSTCALL()) {\n        SPI_execute(\"DELETE FROM pdb_nodes WHERE false\", false, 0);\n",
     "a write in an admitted reader's C path",
     "pdb_connected_components is listed but does not pass: pdb_connected_components: pdb_connected_components"),
    (RP, "test/sql/plexaridb_tenant_isolation.sql",
     "(3, 'CALL pdb.clustering_coefficient(", "(3, 'CALL pdb.clustering_coefficientx(",
     "an admitted reader without its CALL case", "no CALL case for pdb_clustering_coefficient"),
    (RP, CF, "                cypher_scope_admit_function(fn_sql, mode_fn[mode], func_name);",
     "                cypher_scope_admit_call(fn_sql, func_name);",
     "the bridge admitting through the CALL-only gate",
     "only call_function_sql (a CALL) may"),
    (RP, EC, "        if (!pdb_session_restricted())\n        {\n            upargs[0]",
     "        if (true)\n        {\n            upargs[0]",
     "the user-procedure lookup outside its restricted-session guard",
     "exec_call reads the user-procedure catalog (SPI_execute_plan(user_proc_plan)"),
    (RP, CF, "    return ok && seen == r->overloads;", "    return ok || seen == r->overloads;",
     "an overload that fails its catalog check admitted when the count matches",
     "scope_reader_admitted: it does not require every overload to pass"),
    (RP, CF, "p->prokind != PROKIND_FUNCTION || p->prosecdef)", "p->prokind != PROKIND_FUNCTION || !p->prosecdef)",
     "the SECURITY DEFINER test inverted",
     "scope_reader_proc_ok does not refuse a SECURITY DEFINER or non-function overload"),
    (RP, CF, "    if (!pdb_session_restricted())\n        return;\n    if (scope_list_has(scope_nested_cypher,",
     "    if (!pdb_session_restricted())\n        return;\n    if (scope_reader_admitted(sqlname))\n        return;\n"
     "    if (scope_list_has(scope_nested_cypher,",
     "the readers admitted from the bridge's gate",
     "scope_reader_admitted is reached from ['cypher_scope_admit_function', 'cypher_scope_admit_call']"),
    (RP, CF, "static const ScopeReader scope_rls_readers[] = {\n",
     "static const ScopeReader scope_rls_readers[] = {\n    {\"pdb_pagerank_stream\", 1},\n",
     "a reader ruled out (not yet reviewed) listed",
     "pdb_pagerank_stream is in scope_rls_readers but ruled out"),

    # check-pushed-casts.sh: a pushed function predicate cannot raise on a property's value
    ("scripts/check-pushed-casts.sh", "src/query/cypher/cypher_planner.c",
     "pg_strcasecmp(func_name, \"toString\") == 0)\n        return true;",
     "pg_strcasecmp(func_name, \"toString\") == 0 ||\n"
     "        pg_strcasecmp(func_name, \"toInteger\") == 0)\n        return true;",
     "a numeric function pushed into the scan",
     "is_pushable_func names toInteger"),
    ("scripts/check-pushed-casts.sh", "src/query/cypher/cypher_exec_helpers.c",
     "                appendStringInfo(&func_buf, \"(%s.properties->>%s)::text\",",
     "                appendStringInfo(&func_buf, \"(%s.properties->>%s)::numeric\",",
     "a pushed function casting a property to a number",
     "a pushed function casts a property to numeric"),
    ("scripts/check-pushed-casts.sh", "src/query/cypher/cypher_planner.c",
     "     * not be pushed (see is_pushable_func). */\n    return false;",
     "     * not be pushed (see is_pushable_func). */\n"
     "    return bop->left && bop->left->tag == CYP_AST_FUNC_CALL && pushable_func_shape(bop);",
     "a function predicate counted as pushed, so that it leaves the Filter",
     "is_scalar_pred_pushed counts a function predicate as pushed"),
    ("scripts/check-pushed-casts.sh", "src/query/cypher/cypher_exec_helpers.c",
     "\" COALESCE((%s), true))\",",
     "\" (%s))\",",
     "a pushed comparison that refuses a value of another type",
     "comparison is not wrapped to pass a null on"),
    ("scripts/check-pushed-casts.sh", "src/query/cypher/cypher_exec_agg.c",
     "~ '^-?[0-9]{1,18}$' THEN\"",
     "~ '^-?[0-9]+$' THEN\"",
     "a cast to bigint of digits of any length",
     "cast to bigint without a test of at most 18 digits"),
    # check-image-pins.sh: a PostgreSQL stage is pinned by digest and checks its minor
    ("scripts/check-image-pins.sh", "docker/Dockerfile",
     " AS runtime\nARG PG_MIN_MINOR\nRUN postgres --version",
     " AS runtime\nRUN postgres --version",
     "a stage that does not check the server's minor",
     "the stage does not check the server's minor release"),
    ("scripts/check-image-pins.sh", "docker/Dockerfile",
     "FROM postgres:16-alpine@sha256:e7642ac3e515e24afb33f63eb6a21f3326e4c0ae6110129f5ef206ee48502c93 AS alpine-runtime",
     "FROM postgres:16-alpine AS alpine-runtime",
     "a PostgreSQL base image named by tag alone",
     "a PostgreSQL base image is not pinned by digest"),

    # check-subquery-lifetimes.sh: nothing a statement keeps points into what a nested one frees
    ("scripts/check-subquery-lifetimes.sh", "src/query/cypher/cypher_query.c",
     "        vars = cypher_plan_take_vars();\n        MemoryContextSwitchTo(oldcontext);\n",
     "        vars = cypher_plan_get_vars();\n        MemoryContextSwitchTo(oldcontext);\n",
     "an entry point running on the planner's own variable table",
     "code outside the planner uses the planner's own variable table"),
    ("scripts/check-subquery-lifetimes.sh", "src/query/cypher/cypher_expr.c",
     "        ctx->filter_scan_gen = 0;\n        inner_rs = cypher_exec_plan(inner_plan, ctx);\n",
     "        inner_rs = cypher_exec_plan(inner_plan, ctx);\n",
     "a subquery body run under the enclosing scan generation",
     "a subquery body runs under the enclosing Filter's scan generation"),
    ("scripts/check-subquery-lifetimes.sh", "src/query/cypher/cypher_exec_traverse.c",
     "        if (e->in_use == 0 && e->last_used_serial < oldest)",
     "        if (e->last_used_serial < oldest)",
     "a multi-hop plan evicted while it is executed",
     "multihop_plan_cache_evict_lru may evict a plan that is being executed"),
    ("scripts/check-subquery-lifetimes.sh", "src/query/cypher/cypher_exec_traverse.c",
     "        if (entry->in_use > 0)\n            return NULL;\n        /* another text's entry",
     "        /* another text's entry",
     "a multi-hop plan replaced while it is executed",
     "multihop_plan_cache_get may replace a plan that is being executed"),
    ("scripts/check-subquery-lifetimes.sh", "src/query/cypher/cypher_exec_traverse.c",
     "        if (entry->in_use == 0 && entry->last_used_serial < oldest_serial)",
     "        if (entry->last_used_serial < oldest_serial)",
     "an Expand plan evicted while it is executed",
     "expand_plan_cache_evict_lru may evict a plan that is being executed"),
    ("scripts/check-subquery-lifetimes.sh", "src/query/cypher/cypher_exec_traverse.c",
     "                ret = multihop_plan_cache_execute(entry, args);\n\n                pfree(id_datums);",
     "                ret = SPI_execute_plan(entry->plan, args, NULL, true, 0);\n\n                pfree(id_datums);",
     "a multi-hop plan executed with no hold on its cache entry",
     "a plan cache entry's plan is executed directly"),

    # check-definer-functions.sh: every definer reviewed, pinned, run by whom its class says
    (DF, "sql/extension/001_schema.sql", "    PERFORM _pdb_trigger_forwarded('_pdb_edge_scope_rows');\n", "",
     "a definer trigger function that reads a transition table with no check of its caller",
     "SECURITY DEFINER trigger function _pdb_edge_scope_rows reads a transition table"),
    (DF, "enterprise/sql/350_break_glass.sql", "CREATE OR REPLACE FUNCTION pdb_break_glass_report(",
     "CREATE OR REPLACE FUNCTION pdb_teeth_definer() RETURNS int LANGUAGE sql SECURITY DEFINER\n"
     "SET search_path = plexaridb, pg_catalog, pg_temp AS $$ SELECT 1 $$;\n\n"
     "CREATE OR REPLACE FUNCTION pdb_break_glass_report(",
     "a new definer with no review", "SECURITY DEFINER pdb_teeth_definer is not in REVIEWED"),
    (DF, "enterprise/sql/350_break_glass.sql",
     "LANGUAGE plpgsql\nSECURITY DEFINER\nSET search_path = plexaridb, pg_catalog, pg_temp\nAS $$\nDECLARE\n    v_id       BIGINT;\n    v_open_ids BIGINT[];\n",
     "LANGUAGE plpgsql\nSECURITY DEFINER\nAS $$\nDECLARE\n    v_id       BIGINT;\n    v_open_ids BIGINT[];\n",
     "a definer whose search_path is not pinned",
     "SECURITY DEFINER pdb_break_glass_open does not pin search_path"),
    (DF, "enterprise/sql/100_rbac.sql",
     "    PERFORM pdb_check_grant_admin();  /* administrators only: one tenant must not read another's grants (CWE-200) */",
     "    NULL;",
     "an administrative function whose guard is removed",
     "pdb_security_audit(text) is listed withheld+guarded and its body does not call pdb_check_grant_admin()"),
    (DF, "enterprise/sql/990_admin_acl.sql", "REVOKE EXECUTE ON FUNCTION\n    pdb_siem_pending_batch(text, integer),\n",
     "REVOKE EXECUTE ON FUNCTION\n", "a SIEM worker function no longer withheld",
     "pdb_siem_pending_batch(text,integer) is listed withheld and nothing revokes it from PUBLIC"),
    (DF, "enterprise/sql/990_admin_acl.sql", "TO pdb_grant_admin;\n",
     "TO pdb_grant_admin;\nGRANT EXECUTE ON FUNCTION pdb_siem_status() TO PUBLIC;\n",
     "a withheld function granted back to PUBLIC",
     "pdb_siem_status() is listed withheld and a GRANT gives it to PUBLIC"),
    (DF, "sql/extension/010_sql_functions.sql", "GRANT EXECUTE ON FUNCTION _pdb_edge_type_register(text) TO %I",
     "GRANT EXECUTE ON FUNCTION _pdb_edge_type_lookup(text) TO %I", None, None),
    (DF, "enterprise/sql/100_rbac.sql", "GRANT EXECUTE ON FUNCTION %I._pdb_edge_type_register(text)",
     "GRANT EXECUTE ON FUNCTION %I._pdb_edge_type_lookup(text)",
     "a granted definer whose grant is gone",
     "_pdb_edge_type_register(text) is listed granted and no GRANT EXECUTE names it"),
    (DF, "test/sql/plexaridb_enterprise_definers.sql",
     "SELECT pdb_break_glass_open('definer test', 'BG-DEF-W436') AS dn_open \\gset\n"
     "SELECT pdb_break_glass_close(:dn_open, 'closed by its actor') > :dn_open AS own_marker_closed;\n",
     "",
     "a public definer the test does not call",
     "the public definer pdb_break_glass_open(text,text) is not called"),
    (PW, TAM, '    pdb_tam_worker_require_named("A scan of a graph store table");\n', "",
     "a worker's store scan with no leader base", "pdb_tam_scan_begin reads the store in a worker"),
    (PW, COLS, "    pdb_tam_restore_parallel_leader(before);\n", "",
     "a run's base name outliving the run", "must name the base before the run and restore"),
    (PW, TAM, "        if (graph_store_ship_staging(&staged))",
     "        if (false)",
     "the leader's writes not shipped to its workers", "does not ship the transaction's staged writes"),
    (PW, "sql/extension/002_core_crud.sql",
     "AS 'MODULE_PATHNAME', 'pdb_csr_degree'\nLANGUAGE C STABLE PARALLEL RESTRICTED",
     "AS 'MODULE_PATHNAME', 'pdb_csr_degree'\nLANGUAGE C STABLE PARALLEL SAFE",
     "a PARALLEL SAFE store reader without the worker check", "is PARALLEL SAFE and reads the store without"),
    (PW, "sql/extension/001_schema.sql", "CREATE OR REPLACE FUNCTION _pdb_rel_is_store_backed(rel regclass)",
     "CREATE OR REPLACE FUNCTION teeth_q() RETURNS bigint\n"
     "AS 'SELECT count(*) FROM plexaridb.pdb_nodes' LANGUAGE sql STABLE PARALLEL SAFE;\n\n"
     "CREATE OR REPLACE FUNCTION _pdb_rel_is_store_backed(rel regclass)",
     "a string-literal SQL body over a store table", "its SQL body names"),
    (PW, GS, "    if (i == GS_PIN_VERSIONS && free_i < 0)\n    {", "    if (false)\n    {",
     "a full pin table that keeps dropped entries", "a full table must give up an entry"),
    (PW, GS, "            LWLockAcquire(s->pin_lock, LW_EXCLUSIVE);\n            if (gs_file_build_id",
     "            LWLockAcquire(s->lock, LW_EXCLUSIVE);\n            if (gs_file_build_id",
     "the version linked outside the pin lock", "under the pin lock before every rename"),
    (PW, GJ, "        if (pin_bytes <= pin_max)\n            break;", "        if (true)\n            break;",
     "the pinned versions' journal claim uncapped", "does not cap the pinned versions' journal claim"),
    (PW, GS, "        if (IsParallelWorker() && gs_worker_leader_time(&gs.loaded_build_time))",
     "        if (false)",
     "a worker keying its view by its own mapping time", "keys its view by its own mapping time"),
    (PW, GS, "    if (MyBackendType == B_AUTOVAC_WORKER)\n        return;\n", "",
     "an autovacuum worker registering a version", "registers an autovacuum worker"),
    (PW, TAM, "    if (flags & SO_TYPE_ANALYZE)\n        graph_store_pin_serial();\n    else\n        graph_store_pin();\n",
     "    graph_store_pin();\n",
     "ANALYZE's sample registering a version", "registers a version for ANALYZE's sample"),
    (PW, GS, "    gs_pin_take();\n    if (unlikely(gs_debug_pause == GS_DEBUG_PAUSE_PINNED))",
     "    gs_pin_take();\n    gs_version_register();\n    if (unlikely(gs_debug_pause == GS_DEBUG_PAUSE_PINNED))",
     "the serial pin registering", "graph_store_pin_serial must take the pin"),
    (PW, TAM, "        (void) graph_store_ensure_loaded();\n        graph_store_pin();\n        /* Not a base from before a TRUNCATE",
     "        (void) graph_store_ensure_loaded();\n        graph_store_pin_serial();\n        /* Not a base from before a TRUNCATE",
     "a parallel leader pinning without registering", "is called outside pdb_tam_scan_begin"),
    (PW, "src/engine/storage/plexaridb.c",
     "        plan = SPI_prepare(\"SELECT 1 FROM plexaridb.pdb_nodes n \"",
     "        plan = SPI_prepare(\"SELECT 1 FROM plexaridb.pdb_edges_topology n \"",
     "a PARALLEL SAFE C function reading another store table through SPI",
     "which TABLE_READS does not list for it"),
    (PW, "sql/extension/010_sql_functions.sql",
     "CREATE OR REPLACE FUNCTION _pdb_scope_end_visible(p_node_id BIGINT)",
     "CREATE OR REPLACE FUNCTION _pdb_scope_end_visible_x(p_node_id BIGINT)",
     "a PARALLEL SAFE C function reading a store table through SPI, unlisted",
     "its C code reads a store table through SQL text"),
    (PW, "src/engine/storage/tenant_guard.c",
     "    if (!pdb_user_active())\n        PG_RETURN_BOOL(true);\n    payload_select_require(\"pdb_edge_creator_owns\");\n",
     "    if (!pdb_user_active())\n        PG_RETURN_BOOL(true);\n    (void) pdb_statement_graph_id(fcinfo);\n"
     "    payload_select_require(\"pdb_edge_creator_owns\");\n",
     "a PARALLEL SAFE C function calling a PARALLEL RESTRICTED one",
     "pdb_edge_creator_owns is PARALLEL SAFE and reaches pdb_statement_graph_id"),
    (PW, "src/engine/storage/tenant_guard.c",
     "    if (!pdb_user_active())\n        PG_RETURN_BOOL(true);\n    payload_select_require(\"pdb_edge_creator_owns\");\n",
     "    if (!pdb_user_active())\n        PG_RETURN_BOOL(true);\n"
     "    (void) SPI_execute(\"SELECT plexaridb.pdb_statement_graph_id()\", true, 0);\n"
     "    payload_select_require(\"pdb_edge_creator_owns\");\n",
     "a PARALLEL SAFE C function running SQL that calls a PARALLEL RESTRICTED one",
     "its SQL text in pdb_edge_creator_owns names pdb_statement_graph_id"),
    (FH, GS, "    graph_store_refuse_waiting_nodes(NULL, true, \"the graph store cannot be built\");\n", "",
     "a build over a database that still has nodes in pdb_nodes_staging",
     "a build must refuse nodes left in pdb_nodes_staging"),
    (FH, GS, "    gs_truncate_refuse_in_transaction();\n"
     "    graph_store_refuse_waiting_nodes(NULL, true, \"the graph cannot be emptied\");\n    for (ti",
     "    gs_truncate_refuse_in_transaction();\n    for (ti",
     "a TRUNCATE that empties the graph and then fails for the nodes in pdb_nodes_staging",
     "graph_store_truncate_hold_tables must refuse nodes left in pdb_nodes_staging"),
    (FH, GS, "            admitted = gs_fold_trim_late_nodes(ents, admitted, cnt, &late);\n", "",
     "a build taking in relationships whose nodes it holds back",
     "must cut before a relationship whose node is behind the cut"),
    (FH, GS, "        if (XidInMVCCSnapshot(xid, gs_live[i].snapshot))",
     "        if (false)",
     "the fold judge skipping the running queries' snapshots",
     "every running query's snapshot exactly"),
    (FH, GS, "        gs_journal_roll(MyDatabaseId, PDB_STORE_ALL_EDGES_GID, &bp, true);",
     "        gs_journal_roll(MyDatabaseId, PDB_STORE_ALL_EDGES_GID, &bp, false);",
     "a TRUNCATE's roll logged as a plain roll",
     "must roll the journal with the truncate flag set"),
    (FH, GS, "    (void)unlink(base);\n",
     "",
     "redo of a TRUNCATE leaving the base in place",
     "graph_store_redo_truncate must write the floor"),
    # check-staging-judged.sh: a staging without the lost-store judgement,
    # the switch reaching the write path, a count family dropped, a deferral
    ("scripts/check-staging-judged.sh", GS,
     "    TransactionId   cur;\n\n    gs_staging_judge();             /* a lost store, before the change is staged */\n    cur = GetTopTransactionId();\n\n    /*",
     "    TransactionId   cur;\n\n    cur = GetTopTransactionId();\n\n    /*",
     "the edge staging without the judgement",
     "delta_append() grows the staged changes without calling"),
    ("scripts/check-staging-judged.sh", GS,
     "    gs_staging_judge();             /* a lost store, before the change is staged */\n    cur = GetTopTransactionId();\n    gs_register_callbacks();",
     "    cur = GetTopTransactionId();\n    gs_register_callbacks();",
     "the reservation staging without the judgement",
     "gs_staged_reserve() grows the staged changes without calling"),
    ("scripts/check-staging-judged.sh", GS,
     "    if (gs_store_presence_judged || IsParallelWorker())\n        return;\n    gs_lost_store_judge();",
     "    if (gs_store_presence_judged || IsParallelWorker() || gs_debug_lost_store_at_staging)\n        return;\n    gs_lost_store_judge();",
     "the testing switch turning the write path's judgement off",
     "gs_staging_judge() must run gs_lost_store_judge()"),
    ("scripts/check-staging-judged.sh", GS,
     '    edges = gs_heap_sum("pdb_edge_types", "count", snap) +\n',
     '    edges = 0 +\n',
     "the relationship counts dropped from the signal",
     "must sum pdb_edge_types.count"),
    ("scripts/check-staging-judged.sh", GS,
     "    if (!IsTransactionState())\n        return;                     /* judged at a later read or write */\n",
     "    if (!IsTransactionState() || !ActiveSnapshotSet())\n        return;                     /* judged at a later read or write */\n",
     "the judgement deferred with no active snapshot",
     "must not defer for want of an active snapshot"),
    ("scripts/check-staging-judged.sh", GS,
     "    snap->curcid = FirstCommandId;\n",
     "",
     "the counts read with this transaction's own changes",
     "as of the transaction's first command"),
    # check-edge-id-draw.sh: a raw draw on the edge-id sequence
    ("scripts/check-edge-id-draw.sh", "src/engine/storage/batch_import.c",
     '"  pdb_next_edge_id(), "', '"  nextval(\'pdb_edge_id_seq\'), "',
     "an importer drawing the sequence's next value as an edge id",
     "batch_import.c"),
    # check-node-insert-labels.sh: a shipped node insert that leaves the labels out
    ("scripts/check-node-insert-labels.sh", "sql/extension/023_apoc_create_merge_procs.sql",
     "INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties, graph_id)",
     "INSERT INTO pdb_nodes (node_id, node_type, properties, graph_id)",
     "a node insert with no labels, which no MATCH (n:Label) finds",
     "023_apoc_create_merge_procs.sql"),
    # check-dense-alloc.sh: an n-by-n matrix sized by an int product
    ("scripts/check-dense-alloc.sh", "src/engine/algorithms/similarity/vertex_similarity.c",
     'bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_dice_similarity");',
     'bool *adj = MemoryContextAllocZero(caller_ctx, n * n * sizeof(bool));',
     "a dense matrix sized by n * n * sizeof", "vertex_similarity.c"),
    ("scripts/check-dense-alloc.sh", "src/engine/algorithms/similarity/simrank.c",
     'memcpy(sim_new, sim, pdb_dense_bytes(node_count, sizeof(float8), "pdb_simrank"));',
     'memcpy(sim_new, sim, sizeof(float8) * (Size) node_count * node_count);',
     "a matrix copy sized by sizeof times a cast count squared", "simrank.c"),
    ("scripts/check-dense-alloc.sh", "src/engine/algorithms/metrics/graph_metrics.c",
     'adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_graph_health");',
     'adj = palloc0(g->n * sizeof(bool) * g->n);',
     "a member count on both sides of sizeof", "graph_metrics.c"),
    ("scripts/check-dense-alloc.sh", "src/engine/algorithms/community/clustering_comparison.c",
     '    int32 *rank_a = palloc_extended((Size)n * sizeof(int32), MCXT_ALLOC_HUGE);',
     '    int32 *rank_a = palloc_extended((max_a - min_a + 1) * sizeof(int32), MCXT_ALLOC_HUGE);',
     "a table sized by the spread of a caller's labels", "clustering_comparison.c"),
    # check-worker-spi-qualified.sh: a worker that keeps the database's search_path
    ("scripts/check-worker-spi-qualified.sh", "src/engine/csr/graph_store_flusher.c",
     "    BackgroundWorkerInitializeConnection(NULL, NULL, 0);\n    pdb_worker_pin_search_path();\n",
     "    BackgroundWorkerInitializeConnection(NULL, NULL, 0);\n",
     "a worker connection with no search_path pin", "graph_store_flusher.c"),
    # check-omp-cancel.sh: a superlinear parallel loop that never stops for a cancel
    ("scripts/check-omp-cancel.sh", "src/engine/storage/graph_projection.c",
     "    pdb_omp_cancel_end();         /* before any count is written back */\n",
     "\n",
     "a triangle count that no cancel stops",
     "pdb_triangle_count_write"),
    # check-omp-cancel.sh: a worker skipping its source on a failed malloc, unflagged
    ("scripts/check-omp-cancel.sh", "src/engine/csr/graph_store.c",
     "            free(dist);\n            free(queue);\n"
     "            __atomic_store_n(&scratch_failed, true, __ATOMIC_RELAXED);\n            continue;\n",
     "            free(dist);\n            free(queue);\n            continue;\n",
     "closeness skipping a source whose scratch it could not allocate",
     "if (!dist || !queue) skips without a failure flag"),
    ("scripts/check-omp-cancel.sh", "src/engine/csr/graph_store.c",
     "            free(pred_count); free(pred_offset); free(queue);\n"
     "            __atomic_store_n(&scratch_failed, true, __ATOMIC_RELAXED);\n"
     "            continue;\n        }\n\n        /* Phase 1c",
     "            free(pred_count); free(pred_offset); free(queue);\n"
     "            continue;\n        }\n\n        /* Phase 1c",
     "betweenness skipping a source whose predecessor lists it could not allocate",
     "if (total_preds > 0 && !pred_flat) skips without a failure flag"),
    # check-store-snapshot-gate.sh: a delta-empty test that misses pending fold segments
    ("scripts/check-store-snapshot-gate.sh", "src/engine/csr/graph_store.c",
     "        graph_store_segments_pending() != 0 || gs_staged_count != 0)\n        PG_RETURN_BOOL(false);\n",
     "        gs_staged_count != 0)\n        PG_RETURN_BOOL(false);\n",
     "the count store's freshness test taking a base with fold segments pending",
     "pdb_store_fresh_for_tallies asks whether the delta is empty but not whether fold segments are pending"),
    # check-clause-uniqueness.sh: a path's wiring reaches another clause's walks
    ("scripts/check-clause-uniqueness.sh", "src/query/cypher/cypher_planner.c",
     "            int         nh = clause_hops_below(current, p->match_seq, NULL, 0);\n\n"
     "            if (nh > 0)\n"
     "            {\n"
     "                CypherPlanNode **hops = palloc(nh * sizeof(CypherPlanNode *));\n"
     "                int         h;\n\n"
     "                (void) clause_hops_below(current, p->match_seq, hops, nh);\n"
     "                for (h = 0; h < nh; h++)\n"
     "                    if (hops[h]->tag == CYP_PLAN_VAR_EXPAND)\n"
     "                        walk_merge_siblings((CypherPlanVarExpand *) hops[h],\n"
     "                                            rel_slots, n_rel);\n"
     "                pfree(hops);\n"
     "            }\n",
     "            CypherPlanNode *walk;\n\n"
     "            for (walk = current; walk != NULL; walk = walk->child)\n"
     "            {\n"
     "                if (walk->tag == CYP_PLAN_VAR_EXPAND)\n"
     "                {\n"
     "                    CypherPlanVarExpand *ve = (CypherPlanVarExpand *) walk;\n\n"
     "                    ve->sibling_rel_slots = rel_slots;\n"
     "                    ve->sibling_rel_slot_count = n_rel;\n"
     "                }\n"
     "                else if (walk->tag != CYP_PLAN_EXPAND)\n"
     "                    break;\n"
     "            }\n",
     "a path's wiring stepping down the chain into an earlier clause's walks",
     "attaching walk siblings"),
    ("scripts/check-clause-uniqueness.sh", "src/query/cypher/cypher_planner.c",
     "    for (k = 0; k < v->sibling_rel_slot_count; k++)\n"
     "        sl[cnt++] = v->sibling_rel_slots[k];\n",
     "",
     "a merge that drops the relationships a walk holds",
     "the merge does not keep the relationships the walk holds"),
    ("scripts/check-clause-uniqueness.sh", "src/query/cypher/cypher_planner.c",
     "            walk_merge_siblings((CypherPlanVarExpand *) hops[h], slots, ns);\n",
     "            ((CypherPlanVarExpand *) hops[h])->sibling_rel_slots = slots;\n",
     "a clause's walks given a list that replaces theirs",
     "sets a walk's sibling list"),
    # check-regress-locale.sh: the locale's quotes lost inside a single-quoted script
    ("scripts/check-regress-locale.sh", "scripts/ci/build-matrix.sh",
     "        createdb -U postgres --template=template0 --locale=C.UTF-8 contrib_regression_template > /dev/null\n",
     "        psql -U postgres -c \"CREATE DATABASE contrib_regression_template TEMPLATE template0"
     " LOCALE 'C.UTF-8'\" > /dev/null\n",
     "a regress database created inside a single-quoted script, its locale unquoted",
     "inside the single-quoted script opened at line"),
    # check-second-cast.sh: the seconds field cast to an integer, which rounds
    ("scripts/check-second-cast.sh", "src/query/cypher/cypher_func.c",
     "\"FLOOR(EXTRACT(second FROM LOCALTIME))::int\"",
     "\"EXTRACT(second FROM LOCALTIME)::int\"",
     "the current local time's second taken by the cast alone",
     "is cast to an integer"),
    # check-command-results.sh: a database command that builds rows pdb_cypher drops
    ("scripts/check-command-results.sh", "src/query/cypher/cypher_query.c",
     "        case CYP_PLAN_ANALYZE_GRAPH:\n        case CYP_PLAN_CALL:\n",
     "        case CYP_PLAN_CALL:\n",
     "ANALYZE GRAPH left off the commands whose rows pdb_cypher returns",
     "does not name CYP_PLAN_ANALYZE_GRAPH"),
    ("scripts/check-command-results.sh", "src/query/cypher/cypher_query.c",
     "        case CYP_PLAN_CALL:\n            return true;\n",
     "        case CYP_PLAN_CALL:\n        case CYP_PLAN_CREATE_NODE:\n            return true;\n",
     "a write's rows returned as if it were a command",
     "names CYP_PLAN_CREATE_NODE, which is not a command"),
    ("scripts/check-command-results.sh", "src/query/cypher/cypher_query.c",
     "        case CYP_PLAN_CALL:\n            return true;\n        default:\n            return false;\n",
     "        case CYP_PLAN_CALL:\n            return true;\n        default:\n            return true;\n",
     "every plan's unprojected rows returned through the default",
     "must end in 'default: return false;'"),
    ("scripts/check-command-results.sh", "test/sql/plexaridb_cypher_database.sql",
     "    (16, 'AnalyzeGraph',          $q$ANALYZE GRAPH$q$),\n",
     "",
     "a command with no row in the per-command test",
     "no row for AnalyzeGraph"),
    ("scripts/check-command-results.sh", "src/query/cypher/cypher_plan.h",
     "    CYP_PLAN_SHOW_DATABASES,\n    CYP_PLAN_CREATE_PROCEDURE,\n    CYP_PLAN_DROP_PROCEDURE,\n\n    /* TERMINATE TRANSACTIONS */\n    CYP_PLAN_TERMINATE_TRANSACTIONS,\n\n    /* Utility commands */\n    CYP_PLAN_ANALYZE_GRAPH,\n\n    /* Graph namespace switching */\n    CYP_PLAN_USE_GRAPH,\n",
     "    CYP_PLAN_CREATE_PROCEDURE,\n    CYP_PLAN_DROP_PROCEDURE,\n\n    /* TERMINATE TRANSACTIONS */\n    CYP_PLAN_TERMINATE_TRANSACTIONS,\n\n    /* Utility commands */\n    CYP_PLAN_ANALYZE_GRAPH,\n\n    /* Graph namespace switching */\n    CYP_PLAN_USE_GRAPH,\n    CYP_PLAN_SHOW_DATABASES,\n",
     "a command declared after the command range",
     "exec_show_databases (CYP_PLAN_SHOW_DATABASES) builds its rows as a command does"),
    # check-scope-tiers.sh: the fused scan and hop composing the store's
    # expansion under a scope, and declining for the audited traversal modes
    ("scripts/check-scope-tiers.sh", "src/query/cypher/cypher_exec_traverse.c",
     "    if (!cypher_exec_scope_active(ctx) &&\n        fused_csr_edges_overlayable() &&   /* the SRF overlays edge ops */",
     "    if (fused_csr_edges_overlayable() &&   /* the SRF overlays edge ops */",
     "the fused scan and hop reading the store's expansion under a scope",
     "composes pdb_csr_expand without !cypher_exec_scope_active(ctx)"),
    ("scripts/check-scope-tiers.sh", "src/query/cypher/cypher_exec_traverse.c",
     "    if (cypher_exec_scope_row_path_only(ctx))\n        return NULL;\n\n    /* Only fuse when child is directly a ScanNodes */",
     "    /* Only fuse when child is directly a ScanNodes */",
     "the fused scan and hop serving the audited traversal modes",
     "try_scan_expand_fusion is listed as a tier but does not both render"),
    # check-scope-tiers.sh: a reader that renders the scope but not the graph membership
    ("scripts/check-scope-tiers.sh", "src/query/cypher/cypher_func.c",
     "        cypher_scope_clause(&sql, \"pdb_nodes\", PDB_SCOPE_NODE, ctx);\n",
     "        cypher_scope_filter(&sql, \"pdb_nodes\", PDB_SCOPE_NODE, ctx);\n",
     "startNode and endNode reading a node with the scope but not the membership",
     "fetch_node_by_id renders the scope but not the graph membership"),
    ("scripts/check-scope-tiers.sh", "scripts/check-scope-tiers.sh",
     "    \"cypher_exec_mutate.c:exec_delete\": \"a delete's check",
     "    \"cypher_exec_mutate.c:exec_delete_unlisted\": \"a delete's check",
     "a scope-only reader with no reason listed",
     "exec_delete renders the scope but not the graph membership"),
    ("scripts/check-scope-tiers.sh", "src/query/cypher/cypher_exec_mutate.c",
     "    cypher_scope_filter(&sql, \"pdb_nodes\", PDB_SCOPE_NODE, ctx);\n    appendStringInfoString(&sql, \" FOR SHARE\");\n",
     "    cypher_scope_clause(&sql, \"pdb_nodes\", PDB_SCOPE_NODE, ctx);\n    appendStringInfoString(&sql, \" FOR SHARE\");\n",
     "a SCOPE_ONLY entry that now renders the membership",
     "listed in SCOPE_ONLY but no longer renders the scope alone"),
    ("scripts/check-scope-tiers.sh", "src/query/cypher/cypher_exec.c",
     "            cypher_scope_clause(&isql, \"e\", PDB_SCOPE_EDGE, ctx);\n            append_catalog_edge_end_scope(&isql, ctx);\n            appendStringInfoString(&isql,\n                \") sub ORDER BY edge_type\");",
     "            cypher_scope_filter(&isql, \"e\", PDB_SCOPE_EDGE, ctx);\n            append_catalog_edge_end_scope(&isql, ctx);\n            appendStringInfoString(&isql,\n                \") sub ORDER BY edge_type\");",
     "one of several catalog reads back to the scope alone",
     "exec_call renders the scope but not the graph membership"),
    # check-delete-membership.sh: a delete taking a row that was no member of its graph
    ("scripts/check-delete-membership.sh", "src/query/cypher/cypher_exec_mutate.c",
     "\"DELETE FROM pdb_nodes WHERE node_id = $1 AND in_default\");",
     "\"DELETE FROM pdb_nodes WHERE node_id = $1\");",
     "the single-graph node delete without its membership guard",
     "exec_delete's DELETE FROM pdb_nodes has no membership guard"),
    ("scripts/check-delete-membership.sh", "src/query/cypher/cypher_exec_mutate.c",
     "\"DELETE FROM pdb_nodes WHERE node_id = $1 AND in_default\");",
     "\"WITH x AS (delete from plexaridb.pdb_nodes WHERE node_id = $1 RETURNING 1) SELECT 1\");",
     "the single-graph node delete, unguarded, written in lower case inside a CTE",
     "exec_delete's DELETE FROM pdb_nodes has no membership guard"),
    ("scripts/check-delete-membership.sh", "src/query/cypher/cypher_exec_mutate.c",
     "    appendStringInfo(&sql, \"SELECT pdb_node_in_graph_id(%ld, %d)\",",
     "    appendStringInfo(&sql, \"DELETE FROM pdb_nodes WHERE node_id = %ld AND graph_id = %d\",",
     "a delete of node rows written in a function SITES does not list",
     "delete_node_is_member deletes pdb_nodes rows directly and is not listed"),
    ("scripts/check-delete-membership.sh", "sql/extension/015_multigraph_ops.sql",
     "    IF NOT _pdb_departure_collectable('pdb_nodes'::regclass, p_node_id) THEN\n",
     "    IF false THEN\n",
     "the node collection primitive collecting an id no delete proved",
     "pdb_scope_gc_node collects without first refusing"),
    ("scripts/check-delete-membership.sh", "src/engine/storage/plexaridb.c",
     "    PG_RETURN_BOOL(e != NULL && e->proven);\n",
     "    PG_RETURN_BOOL(e != NULL);\n",
     "the collection's permission granted to any registered row",
     "pdb_departure_collectable does not answer from the entry's proven mark"),
    ("scripts/check-delete-membership.sh", "src/query/cypher/cypher_exec_mutate.c",
     "                        pdb_departure_prove(pdb_relid(\"pdb_nodes\"), entity_id, ctx->graph_id);\n",
     "",
     "the Cypher node collection without the node's proof",
     "exec_delete collects (pdb_scope_gc_node) without proving the departure first"),
    ("scripts/check-delete-membership.sh", "test/sql/plexaridb_membership_bit.sql",
     "     $$SELECT plexaridb.apoc__graph_delete_edge(%2$s)::text$$,\n",
     "     $$SELECT 'f'::text$$,\n",
     "a collecting helper left out of the delete differential",
     "the delete differential does not run apoc__graph_delete_edge"),
    # check-hop-end-join.sh: a counting shape that judges a relationship without its ends
    ("scripts/check-hop-end-join.sh", "src/query/cypher/cypher_exec_helpers.c",
     "    return !pdb_use_junction_fastpath();\n",
     "    return pdb_row_security_restricts();\n",
     "the end-join test answering for row security alone",
     "cypher_hop_end_join_required must return exactly"),
    ("scripts/check-hop-end-join.sh", "src/query/cypher/cypher_exec_agg.c",
     "                              exp->dst_where_expr != NULL ||\n"
     "                              cypher_hop_end_join_required());",
     "                              exp->dst_where_expr != NULL ||\n"
     "                              pdb_row_security_restricts());",
     "the one-hop count joining its far end under row security only",
     "try_count_match_pushdown (line"),
    ("scripts/check-hop-end-join.sh", "src/query/cypher/cypher_exec_agg.c",
     "                          exp->dst_label_count > 0 || exp->dst_inline_props != NULL ||\n"
     "                          cypher_hop_end_join_required());",
     "                          exp->dst_label_count > 0 || exp->dst_inline_props != NULL ||\n"
     "                          pdb_row_security_restricts());",
     "the grouped one-hop count joining its far end under row security only",
     "try_aggregate_pushdown (line"),
    ("scripts/check-hop-end-join.sh", "src/query/cypher/cypher_exec_agg.c",
     "    if (scan != NULL && (scan->label != NULL || scan->label_count > 0 ||\n"
     "                         cypher_hop_end_join_required()))",
     "    if (scan != NULL && (scan->label != NULL || scan->label_count > 0))",
     "the top-k degree count joining its source for a label only",
     "try_topn_degree_pushdown (line"),
    ("scripts/check-hop-end-join.sh", "src/query/cypher/cypher_exec_agg.c",
     "    if (pdb_row_security_restricts() || cypher_hop_end_join_required())\n"
     "        return false;\n"
     "    if (!graph_store_is_loaded())",
     "    if (pdb_row_security_restricts())\n"
     "        return false;\n"
     "    if (!graph_store_is_loaded())",
     "the aggregate tree's store expansion serving while a row can be outside the graph",
     "agg_csr_topo_usable (line"),
    ("scripts/check-hop-end-join.sh", "src/query/cypher/cypher_exec_traverse.c",
     "        bool    end_join = cypher_hop_end_join_required();",
     "        bool    end_join = pdb_row_security_restricts();",
     "the variable-length walk's neighbours read by the relationship's own bit",
     "dfs_fetch_neighbors_spi (line"),
    ("scripts/check-hop-end-join.sh", "src/query/cypher/cypher_func.c",
     "    if (ctx != NULL && kind != LABELS && cypher_hop_end_join_required())",
     "    if (ctx != NULL && kind != LABELS && pdb_row_security_restricts())",
     "a degree by id counting relationships of a node outside the graph",
     "func_apoc_scoped (line"),
    ("scripts/check-hop-end-join.sh", "src/query/cypher/cypher_exec_agg.c",
     "        ctx->graph_id != 1 || !pdb_use_junction_fastpath() ||\n"
     "        !fused_csr_topology_eligible() ||   /* precomputed tallies: see\n",
     "        ctx->graph_id != 1 ||\n"
     "        !fused_csr_topology_eligible() ||   /* precomputed tallies: see\n",
     "a relationship-count emitter with neither the end join nor the fast path's gate",
     "try_count_chained_pushdown (line"),
    ("scripts/check-hop-end-join.sh", "src/query/cypher/cypher_exec.c",
     "        if (cypher_hop_end_join_required())\n"
     "        {\n"
     "            appendStringInfoString(&csql,\n",
     "        if (false)\n"
     "        {\n"
     "            appendStringInfoString(&csql,\n",
     "ANALYZE GRAPH counting relationships beside ends it cannot count",
     "exec_analyze_graph (line"),
    # check-scope-edge-ends.sh: a relationship read that admits an end the caller cannot see
    ("scripts/check-scope-edge-ends.sh", "src/engine/storage/plexaridb.c",
     "    const char *role = GetUserNameFromId(GetUserId(), false);\n",
     "    const char *role = GetUserNameFromId(GetOuterUserId(), false);\n",
     "the ends guard handed the session role, not the role the plan is made for",
     "no longer writes the guard (for GetUserId())"),
    ("scripts/check-sql-edge-scope.sh", "sql/extension/015_multigraph_ops.sql",
     "      FROM plexaridb.pdb_edges_topology t\n"
     "     WHERE (SELECT plexaridb._pdb_scope_graph(1)) IS NOT NULL\n"
     "       AND (NOT (SELECT plexaridb._pdb_scope_nodes_hidden())\n",
     "      FROM plexaridb.pdb_edges_topology t\n"
     "     WHERE (SELECT plexaridb._pdb_scope_graph(1)) IS NOT NULL\n"
     "       AND (NOT (SELECT plexaridb._pdb_scope_ends_unenforced(current_user::regrole))\n",
     "a SQL body asking the guard that skips the probe for a role it cannot name",
     "_pdb_visible_topology asks _pdb_scope_ends_unenforced"),
    ("scripts/check-scope-edge-ends.sh", "src/engine/storage/plexaridb.c",
     "    /* Both ends visible, before any return below. */\n"
     "    if (kind == PDB_SCOPE_EDGE)\n"
     "    {\n"
     "        appendStringInfoString(buf, \" AND \");\n"
     "        scope_edge_ends_condition(buf, alias);\n"
     "    }\n"
     "\n"
     "    if (graph_id == 1)\n"
     "    {\n"
     "        if (pdb_use_junction_fastpath())\n"
     "            return;\n",
     "    if (graph_id == 1)\n"
     "    {\n"
     "        if (pdb_use_junction_fastpath())\n"
     "            return;\n"
     "    if (kind == PDB_SCOPE_EDGE)\n"
     "    {\n"
     "        appendStringInfoString(buf, \" AND \");\n"
     "        scope_edge_ends_condition(buf, alias);\n"
     "    }\n",
     "the membership helper writing the both-ends condition after the fast path's return",
     "pdb_scope_clause_membership does not call scope_edge_ends_condition before its first return"),
    ("scripts/check-scope-edge-ends.sh", "src/engine/storage/plexaridb.c",
     "    if (kind == PDB_SCOPE_EDGE)\n"
     "    {\n"
     "        appendStringInfoString(buf, \" AND \");\n"
     "        scope_edge_ends_condition(buf, alias);\n"
     "    }\n"
     "    if (kind == PDB_SCOPE_NODE)\n",
     "    if (kind == PDB_SCOPE_NODE)\n",
     "the prepared-plan helper without the both-ends condition",
     "pdb_scope_clause_param does not call scope_edge_ends_condition"),
    ("scripts/check-scope-edge-ends.sh", "src/engine/storage/plexaridb.c",
     "        appendStringInfoString(&qbuf,\n"
     "            \"SELECT e.to_node FROM pdb_edges e WHERE e.from_node = $1\");\n"
     "        pdb_scope_clause(&qbuf, \"e\", PDB_SCOPE_EDGE, -1);\n",
     "        appendStringInfoString(&qbuf,\n"
     "            \"SELECT e.to_node FROM pdb_edges e WHERE e.from_node = $1 \"\n"
     "            \"AND plexaridb._pdb_scope_end_visible(e.to_node)\");\n",
     "a second rendering of the end probe, written by a reader",
     "pdb_neighbors writes _pdb_scope_end_visible itself"),
    ("scripts/check-scope-edge-ends.sh", "src/engine/storage/plexaridb.c",
     "        pdb_scope_clause(&qbuf, \"e\", PDB_SCOPE_EDGE, -1);\n"
     "    }\n"
     "    if (strcmp(direction, \"both\") == 0)\n",
     "    }\n"
     "    if (strcmp(direction, \"both\") == 0)\n",
     None, None),
    ("scripts/check-scope-edge-ends.sh", "src/engine/storage/plexaridb.c",
     "            \"SELECT e.from_node FROM pdb_edges e WHERE e.to_node = $1\");\n"
     "        pdb_scope_clause(&qbuf, \"e\", PDB_SCOPE_EDGE, -1);\n",
     "            \"SELECT e.from_node FROM pdb_edges e WHERE e.to_node = $1\");\n",
     "a relationship reader through no scope helper",
     "pdb_neighbors reads pdb_edges through no scope helper"),
    ("scripts/check-scope-edge-ends.sh", "scripts/check-scope-edge-ends.sh",
     "READERS_EXEMPT = {\n",
     "READERS_EXEMPT = {\n    \"src/engine/storage/plexaridb.c:pdb_version\": \"no such read\",\n",
     "an exemption that matches no reader",
     "READERS_EXEMPT lists src/engine/storage/plexaridb.c:pdb_version"),
    ("scripts/check-scope-edge-ends.sh", "src/engine/storage/acl_traversal.c",
     "sql = psprintf(\"SELECT 1 FROM pdb_edges e WHERE e.edge_id = $1%s\", clause);",
     "sql = psprintf(\"SELECT 1 FROM pdb_nodes e WHERE e.node_id = $1%s\", clause);",
     "a relationship alias handed to the scope helper for a node table",
     "acl_probe_plan hands alias \"e\" to cypher_session_scope_clause"),
    # check-sql-edge-scope.sh: a SQL body reading the graph's relationships outside the helpers
    ("scripts/check-sql-edge-scope.sh", "sql/modules/utilities/traversal.sql",
     "    FROM plexaridb._pdb_scope_edges() WHERE from_node = p_node_a;\n",
     "    FROM pdb_edges WHERE from_node = p_node_a;\n",
     "a graph reader's body reading the relationship view raw",
     "pdb_structural_similarity reads pdb_edges through no scope helper"),
    ("scripts/check-sql-edge-scope.sh", "sql/modules/extensions/graph_features.sql",
     "'SELECT e.from_node FROM %I._pdb_scope_edges() e WHERE e.to_node = $1 %s LIMIT 1',",
     "'SELECT e.from_node FROM %I.pdb_edges e WHERE e.to_node = $1 %s LIMIT 1',",
     "a dynamic statement reading the relationship view by a formatted schema",
     "pdb_dfs_find_root reads pdb_edges through no scope helper"),
    ("scripts/check-sql-edge-scope.sh", "sql/modules/advanced/large_graph.sql",
     "        node_tbl := 'plexaridb._pdb_scope_nodes()';\n"
     "        edge_tbl := 'plexaridb._pdb_scope_edges()';\n"
     "        nid_col := 'node_id';\n",
     "        node_tbl := 'plexaridb._pdb_scope_nodes()';\n"
     "        edge_tbl := 'pdb_edges';\n"
     "        nid_col := 'node_id';\n",
     "a relation name held in a variable for a dynamic read",
     "pdb_large_graph_node2vec reads pdb_edges through no scope helper"),
    ("scripts/check-sql-edge-scope.sh", "sql/extension/015_multigraph_ops.sql",
     "CREATE OR REPLACE FUNCTION _pdb_scope_topology(p_graph_id INTEGER DEFAULT NULL)\n"
     "RETURNS SETOF pdb_edges_topology\n"
     "LANGUAGE sql STABLE PARALLEL RESTRICTED\n",
     "CREATE OR REPLACE FUNCTION _pdb_scope_topology(p_graph_id INTEGER DEFAULT NULL)\n"
     "RETURNS SETOF pdb_edges_topology\n"
     "LANGUAGE sql STABLE STRICT PARALLEL RESTRICTED\n",
     "a helper made STRICT, which stops it inlining",
     "_pdb_scope_topology is STRICT"),
    ("scripts/check-sql-edge-scope.sh", "sql/extension/015_multigraph_ops.sql",
     "CREATE OR REPLACE FUNCTION _pdb_scope_edges(p_graph_id INTEGER DEFAULT NULL)\n"
     "RETURNS SETOF pdb_edges\n"
     "LANGUAGE sql STABLE PARALLEL RESTRICTED\n",
     "CREATE OR REPLACE FUNCTION _pdb_scope_edges(p_graph_id INTEGER DEFAULT NULL)\n"
     "RETURNS SETOF pdb_edges\n"
     "LANGUAGE sql STABLE PARALLEL RESTRICTED\n"
     "SET search_path = plexaridb, pg_catalog, pg_temp\n",
     "a helper given a SET clause, which stops it inlining",
     "_pdb_scope_edges carries a SET clause"),
    ("scripts/check-sql-edge-scope.sh", "sql/extension/015_multigraph_ops.sql",
     "    SELECT t.*\n"
     "      FROM plexaridb._pdb_visible_topology() t\n"
     "      LEFT JOIN plexaridb.pdb_edge_scope es\n"
     "             ON es.edge_id OPERATOR(pg_catalog.=) t.edge_id\n",
     "    SELECT t.*\n"
     "      FROM plexaridb._pdb_visible_topology() t\n"
     "      LEFT JOIN pdb_edge_scope es\n"
     "             ON es.edge_id = t.edge_id\n",
     "a helper naming a relation and an operator a caller's search_path resolves",
     "_pdb_scope_topology names pdb_edge_scope without its schema"),
    ("scripts/check-sql-edge-scope.sh", "sql/extension/015_multigraph_ops.sql",
     "      FROM plexaridb._pdb_scope_edges(p_graph_id) e\n"
     "     CROSS JOIN LATERAL",
     "      FROM _pdb_scope_edges(p_graph_id) e\n"
     "     CROSS JOIN LATERAL",
     "a helper called unqualified from a body with no search_path of its own",
     "_pdb_scope_edges_undirected calls _pdb_scope_edges unqualified"),
    ("scripts/check-sql-edge-scope.sh", "sql/extension/015_multigraph_ops.sql",
     "      FROM plexaridb.pdb_edges e\n"
     "     WHERE (SELECT plexaridb._pdb_scope_graph(1)) IS NOT NULL\n"
     "       AND (NOT (SELECT plexaridb._pdb_scope_nodes_hidden())\n",
     "      FROM plexaridb.pdb_edges e\n"
     "     WHERE (SELECT plexaridb._pdb_scope_graph(1)) IS NOT NULL\n"
     "       AND (NOT plexaridb._pdb_scope_nodes_hidden()\n",
     "the SQL ends condition drifting from the C rendering (the guard asked per row)",
     "_pdb_visible_edges's ends condition is not the C rendering"),
    ("scripts/check-sql-edge-scope.sh", "src/engine/storage/plexaridb.c",
     "        \"OR (plexaridb._pdb_scope_end_visible(%s.from_node) \"\n",
     "        \"OR (plexaridb._pdb_scope_end_visible(%s.to_node) \"\n",
     "the C rendering changed without the SQL helpers",
     "ends condition is not the C rendering"),
    ("scripts/check-sql-edge-scope.sh", "sql/modules/utilities/schema_info.sql",
     "RETURNS TABLE(entity_kind TEXT, entity_type TEXT, entity_count BIGINT, property_keys TEXT[]) \n"
     "SET search_path",
     "RETURNS TABLE(entity_kind TEXT, entity_type TEXT, entity_count BIGINT, property_keys TEXT[]) \n"
     "SECURITY DEFINER SET search_path",
     "a graph reader made SECURITY DEFINER, so the helpers see its owner",
     "pdb_schema_overview is SECURITY DEFINER and reaches the scope helpers"),
    ("scripts/check-sql-edge-scope.sh", "sql/extension/015_multigraph_ops.sql",
     "CREATE OR REPLACE VIEW apoc__graph_edges WITH (security_invoker = true) AS\n"
     "SELECT e.* FROM plexaridb._pdb_scope_edges(NULL) e;",
     "CREATE OR REPLACE VIEW apoc__graph_edges WITH (security_invoker = true) AS\n"
     "SELECT e.* FROM plexaridb.pdb_edges e;",
     "the APOC relationship view defined over the table again",
     "the view apoc__graph_edges is not defined over"),
    ("scripts/check-sql-edge-scope.sh", "sql/modules/utilities/query_monitoring.sql",
     "    PERFORM plexaridb._pdb_scope_refuse_restricted('pdb_constraint_violations');\n",
     "",
     "a dangling-relationship check that no longer refuses a restricted caller",
     "pdb_constraint_violations is exempt as refusing a restricted caller"),
    ("scripts/check-sql-edge-scope.sh", "sql/modules/advanced/experimental.sql",
     "    PERFORM plexaridb._pdb_scope_refuse_restricted('pdb_ranking_cleanup_dangling');\n",
     "",
     "the dangling cleanup deleting by visibility",
     "pdb_ranking_cleanup_dangling must refuse a restricted caller"),
    ("scripts/check-sql-edge-scope.sh", "sql/extension/015_multigraph_ops.sql",
     "CREATE OR REPLACE FUNCTION _pdb_scope_topology(p_graph_id INTEGER DEFAULT NULL)\n"
     "RETURNS SETOF pdb_edges_topology\n"
     "LANGUAGE sql STABLE PARALLEL RESTRICTED\n",
     "CREATE OR REPLACE FUNCTION _pdb_scope_topology(p_graph_id INTEGER DEFAULT NULL)\n"
     "RETURNS SETOF pdb_edges_topology\n"
     "LANGUAGE sql STABLE PARALLEL SAFE\n",
     "a helper a parallel worker may run, which has no USE state",
     "_pdb_scope_topology is not PARALLEL RESTRICTED"),
    ("scripts/check-sql-edge-scope.sh", "scripts/check-sql-edge-scope.sh",
     "    \"sql/extension/015_multigraph_ops.sql:pdb_reserved_key_rename\": (\"W\", _WRITE),\n",
     "",
     "a procedure's raw read, unseen when only functions were scanned",
     "pdb_reserved_key_rename reads pdb_edge_payload through no scope helper"),
    ("scripts/check-sql-edge-scope.sh", "scripts/check-sql-edge-scope.sh",
     "    \"sql/extension/001_schema.sql:DO#8\": (\"A\", _INSTALL),\n",
     "",
     "a DO block's raw read, unseen when only functions were scanned",
     "DO#8 reads pdb_edge_scope through no scope helper"),
    ("scripts/check-sql-edge-scope.sh", "sql/modules/utilities/traversal.sql",
     "-- TopN / Pagination Utilities\n",
     "-- TopN / Pagination Utilities\n"
     "CREATE VIEW pdb_raw_edge_view WITH (security_invoker = true) AS SELECT * FROM pdb_edges;\n",
     "a view other than the APOC views reading the relationship view raw",
     "pdb_raw_edge_view reads pdb_edges through no scope helper"),
    ("scripts/check-sql-edge-scope.sh", "sql/modules/utilities/traversal.sql",
     "    FROM plexaridb._pdb_scope_edges() WHERE from_node = p_node_a;\n",
     "    FROM public.pdb_edges WHERE from_node = p_node_a;\n",
     "a raw read under a schema other than plexaridb",
     "pdb_structural_similarity reads pdb_edges through no scope helper"),
    ("scripts/check-sql-edge-scope.sh", "sql/modules/utilities/traversal.sql",
     "-- TopN / Pagination Utilities\n",
     "-- TopN / Pagination Utilities\n"
     "CREATE FUNCTION pdb_semi_default(p TEXT DEFAULT ';') RETURNS bigint\n"
     "LANGUAGE sql AS $$ SELECT count(*) FROM pdb_edges $$;\n",
     "a semicolon in a signature's quoted default hiding the body",
     "pdb_semi_default reads pdb_edges through no scope helper"),
    ("scripts/check-sql-edge-scope.sh", "sql/modules/utilities/traversal.sql",
     "-- TopN / Pagination Utilities\n",
     "-- TopN / Pagination Utilities\n"
     "CREATE FUNCTION pdb_body_hidden() RETURNS int LANGUAGE sql;\n",
     "a routine whose body the rule cannot find, skipped silently",
     "pdb_body_hidden's body could not be found"),
    ("scripts/check-sql-edge-scope.sh", "sql/modules/extensions/apoc.sql",
     "    rel_types TEXT[] DEFAULT NULL\n"
     ") RETURNS TABLE (element_type TEXT, element JSONB)\n"
     "LANGUAGE plpgsql STABLE \n",
     "    rel_types TEXT[] DEFAULT NULL\n"
     ") RETURNS TABLE (element_type TEXT, element JSONB)\n"
     "LANGUAGE plpgsql STABLE SECURITY DEFINER\n",
     "a definer reading the APOC views, which are defined over the helpers",
     "apoc_virtual_subgraph is SECURITY DEFINER and reaches the scope helpers"),
    ("scripts/check-sql-edge-scope.sh", "sql/extension/015_multigraph_ops.sql",
     "            AND es.graph_id OPERATOR(pg_catalog.=)\n"
     "                CASE WHEN p_graph_id OPERATOR(pg_catalog.>=) 0 THEN p_graph_id\n"
     "                     ELSE (SELECT plexaridb._pdb_scope_graph(p_graph_id)) END\n",
     "            AND es.graph_id OPERATOR(pg_catalog.=)\n"
     "                CASE WHEN p_graph_id OPERATOR(pg_catalog.>=) 0 THEN p_graph_id\n"
     "                     ELSE (SELECT public._pdb_scope_graph(p_graph_id)) END\n",
     "a helper calling a function a caller's schema could supply",
     "_pdb_scope_topology calls public._pdb_scope_graph outside plexaridb and pg_catalog"),
    ("scripts/check-sql-edge-scope.sh", "sql/extension/015_multigraph_ops.sql",
     "                THEN t.in_default\n"
     "                ELSE es.edge_id IS NOT NULL END\n",
     "                THEN t.in_default\n"
     "                ELSE es.edge_id + 0 IS NOT NULL END\n",
     "a helper using an arithmetic operator a caller's search_path resolves",
     "_pdb_scope_topology uses operators + not written OPERATOR(pg_catalog.x)"),
    ("scripts/check-sql-edge-scope.sh", "sql/extension/010_sql_functions.sql",
     "    PERFORM plexaridb._pdb_scope_refuse_restricted('pdb_validate_graph_schema');\n",
     "",
     "an integrity check that no longer refuses a restricted caller",
     "pdb_validate_graph_schema is exempt as refusing a restricted caller"),
    ("scripts/check-sql-edge-scope.sh", "scripts/check-sql-edge-scope.sh",
     "EXEMPT = {\n",
     "EXEMPT = {\n    \"sql/extension/015_multigraph_ops.sql:pdb_version\": (\"A\", _ADMIN),\n",
     "an exemption that matches no reader",
     "EXEMPT lists sql/extension/015_multigraph_ops.sql:pdb_version"),
    # check-masking-views.sh: a masking view that loses row security or the masks
    ("scripts/check-masking-views.sh", "enterprise/sql/100_rbac.sql",
     "    CREATE VIEW masked_nodes WITH (security_barrier) AS\n",
     "    CREATE VIEW masked_nodes AS\n",
     "the documented masking view, superuser-owned and without the barrier",
     "view masked_nodes reads the graph tables with its owner's rights and is not WITH (security_barrier)"),
    ("scripts/check-masking-views.sh", "enterprise/sql/100_rbac.sql",
     "    ALTER VIEW masked_nodes OWNER TO masked_view_owner;\n",
     "",
     "the documented masking view left owned by whoever created it",
     "view masked_nodes reads the graph tables with its owner's rights and its block names no ALTER VIEW"),
    ("scripts/check-masking-views.sh", "enterprise/sql/100_rbac.sql",
     "    RETURN p_properties - v_masked_keys;\nEND;\n$$ LANGUAGE plpgsql STABLE;\n",
     "    RETURN p_properties - v_masked_keys;\nEND;\n$$ LANGUAGE plpgsql STABLE SECURITY DEFINER;\n",
     "a SECURITY DEFINER mask function, keyed on its owner as current_user",
     "pdb_apply_property_mask is SECURITY DEFINER"),
    ("scripts/check-masking-views.sh", "enterprise/sql/100_rbac.sql",
     "        OR m.role_id::oid IN (SELECT u.oid FROM pg_catalog.pg_roles u\n"
     "                           WHERE u.rolname IN (current_user, session_user))\n"
     "        OR EXISTS (\n"
     "            SELECT 1 FROM pg_catalog.pg_roles r\n"
     "             WHERE r.oid = m.role_id::oid\n"
     "               AND ((NOT (SELECT c.rolsuper FROM pg_catalog.pg_roles c\n"
     "                           WHERE c.rolname = current_user)\n"
     "                     AND pg_catalog.pg_has_role(current_user, r.oid, 'USAGE'))\n"
     "                 OR (NOT (SELECT s.rolsuper FROM pg_catalog.pg_roles s\n"
     "                           WHERE s.rolname = session_user)\n"
     "                     AND pg_catalog.pg_has_role(session_user, r.oid, 'USAGE'))));\n",
     "        OR m.role_id::oid IN (SELECT u.oid FROM pg_catalog.pg_roles u\n"
     "                           WHERE u.rolname = current_user)\n"
     "        OR EXISTS (\n"
     "            SELECT 1 FROM pg_catalog.pg_roles r\n"
     "             WHERE r.oid = m.role_id::oid\n"
     "               AND pg_catalog.pg_has_role(current_user, r.oid, 'USAGE'));\n",
     "a mask key without session_user, so SET ROLE drops a login's masks",
     "pdb_my_property_masks does not key the masks on session_user"),
    ("scripts/check-masking-views.sh", "enterprise/sql/100_rbac.sql",
     "    CREATE VIEW masked_nodes WITH (security_barrier) AS\n",
     "    CREATE VIEW masked_nodes WITH (security_barrier = false) AS\n",
     "the documented masking view with the barrier switched off",
     "view masked_nodes reads the graph tables with its owner's rights and is not WITH (security_barrier)"),
    ("scripts/check-masking-views.sh", "enterprise/sql/100_rbac.sql",
     "    ALTER VIEW masked_nodes OWNER TO masked_view_owner;\n",
     "    ALTER VIEW masked_nodes OWNER TO postgres;\n",
     "the documented masking view handed to the superuser",
     "view masked_nodes is handed to postgres, an owner row security does not bind"),
    ("scripts/check-masking-views.sh", "enterprise/sql/100_rbac.sql",
     "    RETURN pdb_apply_property_mask(p_properties, ARRAY[p_label]);\nEND;\n$$ LANGUAGE plpgsql STABLE;\n",
     "    RETURN pdb_apply_property_mask(p_properties, ARRAY[p_label]);\nEND;\n$$ LANGUAGE plpgsql STABLE;\n"
     "ALTER FUNCTION pdb_apply_property_mask(JSONB, TEXT) SECURITY DEFINER;\n",
     "the single-label mask made SECURITY DEFINER after its definition",
     "an ALTER FUNCTION makes pdb_apply_property_mask SECURITY DEFINER"),
    ("scripts/check-masking-views.sh", "enterprise/sql/100_rbac.sql",
     "CREATE OR REPLACE VIEW pdb_my_property_masks WITH (security_barrier) AS\n",
     "CREATE OR REPLACE VIEW pdb_my_property_masks AS\n",
     "the caller's mask view without the barrier",
     "pdb_my_property_masks is not WITH (security_barrier)"),
    ("scripts/check-masking-views.sh", "enterprise/sql/100_rbac.sql",
     "    RETURN p_properties - v_masked_keys;\nEND;\n$$ LANGUAGE plpgsql STABLE;\n\n"
     "COMMENT ON FUNCTION pdb_apply_relationship_mask(JSONB, TEXT) IS\n",
     "    RETURN p_properties - v_masked_keys;\nEND;\n$$ LANGUAGE plpgsql STABLE SECURITY DEFINER;\n\n"
     "COMMENT ON FUNCTION pdb_apply_relationship_mask(JSONB, TEXT) IS\n",
     "the relationship mask made SECURITY DEFINER",
     "pdb_apply_relationship_mask is SECURITY DEFINER"),
    ("scripts/check-masking-views.sh", "enterprise/sql/100_rbac.sql",
     "     WHERE kind = 'relationship' AND label = p_edge_type;\n",
     "     WHERE label = p_edge_type;\n",
     "the relationship mask reading node masks of a label named as the type",
     "pdb_apply_relationship_mask does not keep to the masks of kind 'relationship'"),
    ("scripts/check-masking-views.sh", "enterprise/sql/100_rbac.sql",
     "     WHERE kind = 'node' AND label = ANY (p_labels);\n",
     "     WHERE label = ANY (p_labels);\n",
     "the node mask reading relationship masks of a type named as the label",
     "pdb_apply_property_mask does not keep to the masks of kind 'node'"),
    ("scripts/check-masking-views.sh", "enterprise/sql/100_rbac.sql",
     "       OR EXISTS (SELECT 1 FROM pdb_my_property_masks\n",
     "       OR EXISTS (SELECT 1 FROM pdb_property_masks\n",
     "the weight mask reading every role's masks, not the caller's",
     "pdb_apply_relationship_weight does not read the masks through pdb_my_property_masks"),
    # check-role-keys.sh: an enterprise table that names a role by its name
    ("scripts/check-role-keys.sh", "enterprise/sql/100_rbac.sql",
     "    role_id       REGROLE NOT NULL,\n",
     "    role_name     TEXT NOT NULL,\n",
     "the property masks keyed by role name again",
     "pdb_property_masks.role_name is TEXT"),
    ("scripts/check-role-keys.sh", "enterprise/sql/100_rbac.sql",
     "    DELETE FROM pdb_property_masks g\n"
     "     WHERE g.role_id::oid <> 0\n"
     "       AND NOT EXISTS (SELECT 1 FROM pg_roles r WHERE r.oid = g.role_id::oid);\n",
     "    DELETE FROM pdb_property_masks g\n"
     "     WHERE g.role_id::oid <> 0\n"
     "       AND NOT has_type_privilege(g.role_id::oid, 'plexaridb.pdb_role_anchor', 'USAGE');\n",
     "a sweep of the masks that asks about a grant the role can drop itself",
     "the sweep of pdb_property_masks asks more than whether the role exists"),
    ("scripts/check-role-keys.sh", "enterprise/sql/100_rbac.sql",
     "    DELETE FROM pdb_relationship_grants g\n"
     "     WHERE g.role_id::oid <> 0\n"
     "       AND NOT EXISTS (SELECT 1 FROM pg_roles r WHERE r.oid = g.role_id::oid);\n"
     "    GET DIAGNOSTICS v_n = ROW_COUNT;\n"
     "    v_gone := v_gone + v_n;\n",
     "",
     "the relationship grants left out of the sweep",
     "pdb_relationship_grants names roles by REGROLE and no _pdb_..._rows_sweep()"),
    ("scripts/check-role-keys.sh", "enterprise/sql/100_rbac.sql",
     "SELECT pg_catalog.pg_extension_config_dump('pdb_label_grants',\n"
     "    'WHERE EXISTS (SELECT 1 FROM pg_catalog.pg_roles r WHERE r.oid = role_id::oid)');\n",
     "",
     "the label grants not marked for pg_dump",
     "pdb_label_grants names roles by REGROLE and is not marked with pg_extension_config_dump"),
    ("scripts/check-role-keys.sh", "enterprise/sql/100_rbac.sql",
     "SELECT pg_catalog.pg_extension_config_dump('pdb_relationship_grants',\n"
     "    'WHERE EXISTS (SELECT 1 FROM pg_catalog.pg_roles r WHERE r.oid = role_id::oid)');\n",
     "SELECT pg_catalog.pg_extension_config_dump('pdb_relationship_grants', '');\n",
     "the relationship grants dumped with no filter",
     "pdb_relationship_grants's dump filter is not the existence filter"),
    ("scripts/check-role-keys.sh", "enterprise/sql/100_rbac.sql",
     "SELECT pg_catalog.pg_extension_config_dump('pdb_property_masks_mask_id_seq', '');\n",
     "",
     "the masks' sequence not marked, so a restore starts it again at 1",
     "pdb_property_masks_mask_id_seq is not marked with pg_extension_config_dump"),
    ("scripts/check-role-keys.sh", "sql/modules/utilities/search_security.sql",
     "CREATE TABLE IF NOT EXISTS pdb_rate_limits (\n    role_id REGROLE NOT NULL,\n",
     "CREATE TABLE IF NOT EXISTS pdb_rate_limits (\n    role_name TEXT NOT NULL,\n",
     "the core's rate limits keyed by role name again",
     "pdb_rate_limits.role_name is TEXT"),
    ("scripts/check-role-keys.sh", "sql/modules/utilities/search_security.sql",
     "    DELETE FROM pdb_rate_log g\n"
     "     WHERE g.role_id::oid <> 0\n"
     "       AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles r WHERE r.oid = g.role_id::oid);\n",
     "    DELETE FROM pdb_rate_log g\n"
     "     WHERE g.executed_at < now() - interval '1 day'\n"
     "       AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles r WHERE r.oid = g.role_id::oid);\n",
     "a sweep of the rate log that asks more than whether the role exists",
     "the sweep of pdb_rate_log asks more than whether the role exists"),
    ("scripts/check-role-keys.sh", "sql/modules/advanced/sessions.sql",
     "    registered_by REGROLE NOT NULL DEFAULT to_regrole(quote_ident(current_user))\n",
     "    registered_by NAME NOT NULL DEFAULT current_user\n",
     "disconnect hooks matched to their role by name again",
     "pdb_disconnect_queries.registered_by is NAME"),
    ("scripts/check-role-keys.sh", "sql/modules/advanced/sessions.sql",
     "    DELETE FROM pdb_disconnect_queries g\n"
     "     WHERE g.registered_by::oid <> 0\n"
     "       AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles r WHERE r.oid = g.registered_by::oid);\n",
     "",
     "the hooks of dropped roles left in place",
     "pdb_disconnect_queries names roles by REGROLE and no _pdb_..._rows_sweep()"),
    ("scripts/check-role-keys.sh", "sql/modules/advanced/sessions.sql",
     "current_user))\n        CHECK (registered_by::oid <> 0),\n",
     "current_user)),\n",
     "disconnect hooks that accept the identifier 0, which is no role to run as",
     "pdb_disconnect_queries runs SQL as registered_by and does not refuse 0"),
    ("scripts/check-role-keys.sh", "sql/modules/advanced/sessions.sql",
     "    cluster_stamp BIGINT NOT NULL DEFAULT _pdb_cluster_stamp()\n",
     "    cluster_stamp BIGINT DEFAULT _pdb_cluster_stamp()\n",
     "a disconnect hook whose cluster stamp may be missing",
     "pdb_disconnect_queries runs SQL as registered_by and its rows carry no cluster_stamp"),
    ("scripts/check-role-keys.sh", "sql/modules/advanced/sessions.sql",
     "CREATE OR REPLACE TRIGGER pdb_disconnect_owner_guard\n    AFTER INSERT OR UPDATE OR DELETE",
     "CREATE OR REPLACE TRIGGER pdb_disconnect_owner_guard\n    AFTER INSERT OR UPDATE",
     "the writer guard leaves DELETE out, so a grantee removes another role's hooks",
     "pdb_disconnect_queries runs SQL as registered_by and has no AFTER INSERT OR UPDATE OR DELETE row trigger"),
    ("scripts/check-role-keys.sh", "sql/modules/advanced/sessions.sql",
     "CREATE OR REPLACE TRIGGER pdb_disconnect_owner_guard\n    AFTER INSERT OR UPDATE OR DELETE",
     "CREATE OR REPLACE TRIGGER pdb_disconnect_owner_guard\n    BEFORE INSERT OR UPDATE OR DELETE",
     "the writer guard run BEFORE the row is stored, so a grantee's later BEFORE trigger rewrites it",
     "pdb_disconnect_queries runs SQL as registered_by and has no AFTER INSERT OR UPDATE OR DELETE row trigger"),
    ("scripts/check-role-keys.sh", "sql/modules/advanced/sessions.sql",
     "CREATE OR REPLACE TRIGGER pdb_disconnect_truncate_guard\n    BEFORE TRUNCATE",
     "CREATE OR REPLACE TRIGGER pdb_disconnect_truncate_guard\n    AFTER INSERT",
     "TRUNCATE left unguarded, so a grantee removes every role's hooks",
     "pdb_disconnect_queries runs SQL as registered_by and has no BEFORE TRUNCATE trigger"),
    ("scripts/check-role-keys.sh", "sql/modules/advanced/sessions.sql",
     "              AND d.cluster_stamp = v_stamp\n",
     "",
     "the hook runner ignores the cluster stamp in the read that runs the hooks",
     "_pdb_session_disconnect() runs the code in pdb_disconnect_queries and reads it 2 times"),
    ("scripts/check-role-keys.sh", "sql/modules/advanced/sessions.sql",
     "    PERFORM _pdb_disconnect_foreign_sweep();\n",
     "",
     "the hooks of other clusters never swept",
     "no function that is called (PERFORM) deletes its rows of another cluster's stamp"),
    ("scripts/check-role-keys.sh", "sql/modules/advanced/sessions.sql",
     "OLD.registered_by::oid IS DISTINCT FROM v_me",
     "false",
     "the writer guard ignores the row it replaces or removes",
     "pdb_disconnect_queries runs SQL as registered_by and has no AFTER INSERT OR UPDATE OR DELETE row trigger"),
    ("scripts/check-role-keys.sh", "sql/modules/advanced/sessions.sql",
     "    enabled       BOOLEAN DEFAULT true,\n    registered_at",
     "    enabled       BOOLEAN DEFAULT true,\n    -- (see below);\n    grantor_name  NAME,\n    registered_at",
     "a comment holding a closing parenthesis and a semicolon, ahead of a role column named by name",
     "pdb_disconnect_queries.grantor_name is NAME"),
    ("scripts/check-role-keys.sh", "enterprise/sql/100_rbac.sql",
     "    DELETE FROM pdb_break_glass_actors g\n"
     "     WHERE g.actor_id::oid <> 0\n"
     "       AND NOT EXISTS (SELECT 1 FROM pg_roles r WHERE r.oid = g.actor_id::oid);\n",
     "",
     "the break-glass actors left out of the sweep",
     "pdb_break_glass_actors names roles by REGROLE and no _pdb_..._rows_sweep()"),
    ("scripts/check-role-keys.sh", "enterprise/sql/350_break_glass.sql",
     "REVOKE ALL ON pdb_break_glass_actors FROM PUBLIC;\n",
     "REVOKE ALL ON pdb_break_glass_actors FROM PUBLIC;\n"
     "ALTER TABLE pdb_break_glass_actors ADD COLUMN IF NOT EXISTS closer_role NAME;\n",
     "a role name added to a table by ALTER TABLE ... ADD COLUMN",
     "pdb_break_glass_actors.closer_role is NAME"),
    ("scripts/check-role-keys.sh", "enterprise/sql/350_break_glass.sql",
     "    actor_id       REGROLE PRIMARY KEY,\n",
     "    actor_id       REGROLE PRIMARY KEY,\n    closer_id      REGROLE,\n",
     "a second REGROLE column, which the sweep and the dump filter would not cover",
     "pdb_break_glass_actors has two REGROLE columns"),
    ("scripts/check-role-keys.sh", "enterprise/sql/100_rbac.sql",
     "    DELETE FROM pdb_break_glass_actors g\n",
     "    DELETE FROM pdb_rate_limits g\n"
     "     WHERE g.role_id::oid <> 0\n"
     "       AND NOT EXISTS (SELECT 1 FROM pg_roles r WHERE r.oid = g.role_id::oid);\n"
     "    DELETE FROM pdb_break_glass_actors g\n",
     "the enterprise sweep reaching into the core's rate limits",
     "sweeps pdb_rate_limits, which is not a REGROLE table of its own extension"),
    ("scripts/check-role-keys.sh", "enterprise/sql/350_break_glass.sql",
     "    actor_id       REGROLE PRIMARY KEY,\n",
     "    actor          TEXT PRIMARY KEY,\n",
     "the break-glass actors keyed by name again",
     "pdb_break_glass_actors.actor is TEXT"),
    ("scripts/check-role-keys.sh", "enterprise/sql/350_break_glass.sql",
     "    last_opened_at TIMESTAMPTZ NOT NULL\n",
     "    last_opened_at TIMESTAMPTZ NOT NULL,\n    opened_by      NAME DEFAULT current_user\n",
     "a column defaulting to the current role, stored as a name",
     "pdb_break_glass_actors.opened_by is NAME"),
    # check-expected-no-oids.sh: an object identifier printed in an expected message
    ("scripts/check-expected-no-oids.sh", "test/expected/plexaridb_gds_compat.out",
     "ERROR:  relation plexaridb.pdb_nodes is not a graph projection's nodes table\n",
     "ERROR:  relation 984020 is not a graph projection's nodes table\n",
     "a regress error naming a relation by its object identifier",
     "plexaridb_gds_compat.out:"),
    ("scripts/check-expected-no-oids.sh", "test/isolation/expected/break_glass_cap.out",
     "s2: NOTICE:  s2 refused at the cap\n",
     "s2: NOTICE:  type with OID 16402 does not exist\n",
     "an isolation session's notice naming a type by its object identifier",
     "break_glass_cap.out:"),
    ("scripts/check-expected-no-oids.sh", "scripts/check-expected-no-oids.sh",
     "ALLOWED = [\n]",
     "ALLOWED = [\n    (\"test/expected/plexaridb_basic.out\", \"relation 16402\", \"no such line\"),\n]",
     "an allowed line that no expected file holds",
     "an ALLOWED entry matches no line"),
    # check-regress-locale.sh: a printed offset left to the session's zone
    ("scripts/check-regress-locale.sh", "test/expected/plexaridb_cypher_functions.out",
     "SET timezone = 'Etc/GMT+7';\nSELECT pdb_cypher('RETURN time(\"14:30:00\") AS t');\n",
     "SELECT pdb_cypher('RETURN time(\"14:30:00\") AS t');\n",
     "an expected file printing the session's offset with no zone of its own",
     "prints the session's offset"),
    # check-regress-locale.sh: a timestamp column read back through the session's zone
    ("scripts/check-regress-locale.sh", "test/sql/plexaridb_tenant_isolation.sql",
     "SELECT node_id AS v359b_tl_updated FROM pdb_nodes WHERE updated_at = now()::timestamp ORDER BY 1;\n",
     "SELECT node_id AS v359b_tl_updated FROM pdb_nodes WHERE updated_at = now() ORDER BY 1;\n",
     "a timestamp column compared with now(), through the session's zone",
     "a timestamp column compared with now()"),
    # check-store-huge-alloc.sh: a plain array in an algorithm file, past the store's directory
    ("scripts/check-store-huge-alloc.sh", "src/engine/algorithms/community/louvain.c",
     "    graph->nodes = palloc_extended(node_count * sizeof(NativeGraphNode), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);\n",
     "    graph->nodes = palloc0(node_count * sizeof(NativeGraphNode));\n",
     "a node-sized plain allocation in an algorithm file",
     "a plain allocation sized by a count"),
    # check-store-huge-alloc.sh: the name an earlier list of names did not hold
    ("scripts/check-store-huge-alloc.sh", "src/engine/storage/graph_analytics.c",
     "            csr_scores = palloc_extended(csr_node_count * sizeof(float8), MCXT_ALLOC_HUGE);\n"
     "            graph_store_pagerank_compute_gds(sg, damping_factor,\n",
     "            csr_scores = palloc(csr_node_count * sizeof(float8));\n"
     "            graph_store_pagerank_compute_gds(sg, damping_factor,\n",
     "PageRank's score array back on plain palloc",
     "a plain allocation sized by a count"),
    # check-store-huge-alloc.sh: the guard an n * n array keeps
    ("scripts/check-store-huge-alloc.sh", "src/engine/algorithms/network/network_resilience.c",
     "    int32  *w = (int32 *) pdb_dense_alloc(CurrentMemoryContext, n, sizeof(int32), true, \"pdb_edge_connectivity\");\n",
     "    int32  *w = (int32 *) palloc_extended((Size) n * n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);\n",
     "a quadratic allocation made huge",
     "a huge allocation of a product of counts"),
    # check-external-values.sh: ANALYZE reading a source, which would put its values in pg_stats
    ("scripts/check-external-values.sh", "src/engine/tam/graph_tam.c",
     "            if (node_id != 0 && pdb_tam_node_row(scan->view, node_id, slot, true, PDB_SOURCE_NO))\n",
     "            if (node_id != 0 && pdb_tam_node_row(scan->view, node_id, slot, true, PDB_SOURCE_READER))\n",
     "a source read asked for by ANALYZE",
     "a source read is opt-in"),
    # check-external-values.sh: a new reader of a node's value in the store
    ("scripts/check-external-values.sh", "src/engine/tam/tam_keys.c",
     "    Jsonb  *out = graph_store_node_key_jsonb(node_id, key);\n",
     "    Jsonb  *out = graph_store_node_key_jsonb(node_id, key);\n    (void) graph_store_node_record(NULL, node_id, NULL, NULL);\n",
     "a new store reader of node values",
     "say how it treats a topology graph"),
    # check-external-values.sh: a row built past the step that replaces its values
    ("scripts/check-external-values.sh", "src/engine/tam/graph_tam.c",
     "    return pdb_tam_node_row(view, node_id, slot, true, PDB_SOURCE_READER);\n",
     "    return pdb_tam_node_row_impl(view, node_id, slot, true);\n",
     "a node row built past the external step",
     "reads a node value with pdb_tam_node_row_impl"),
    # check-snapshot-graph.sh: the base predicate relaxed for one reader
    ("scripts/check-snapshot-graph.sh", "src/engine/csr/graph_store.c",
     "    if (graph_store_delta_count() != 0 ||\n"
     "        graph_store_staged_count() != 0 ||\n",
     "    if (graph_store_staged_count() != 0 ||\n",
     "graph_store_answers_snapshot ignoring the delta",
     "lost graph_store_delta_count() != 0"),
    # check-snapshot-graph.sh: a base newer than the snapshot read through the graph
    ("scripts/check-snapshot-graph.sh", "src/engine/csr/graph_store.c",
     "    if (gs.loaded_build_time >= snapshot_floor)\n"
     "        return NULL;\n",
     "",
     "the snapshot graph built over a base its snapshot need not see",
     "lost the decline on gs.loaded_build_time"),
    # check-snapshot-graph.sh: a cached graph outliving the transaction's own writes
    ("scripts/check-snapshot-graph.sh", "src/engine/csr/graph_store.c",
     "        gs_sg->staged == gs_staged_count &&\n",
     "",
     "a cached snapshot graph taken without the staging",
     "the cached graph is taken without gs_sg->staged"),
    # check-snapshot-graph.sh: a compute loop reading the base's run for a touched node
    ("scripts/check-snapshot-graph.sh", "src/engine/csr/graph_store.c",
     "            gs_raw_run(&runs, v, nbr_idx, nbr_dirs, &ri, &rd, &start, &end);\n"
     "            for (int64 jj = start; jj < end; jj++)\n"
     "            {\n"
     "                int32 w;\n"
     "                /* directed mode: only follow outgoing edges */\n",
     "            ri = nbr_idx; rd = nbr_dirs; start = gs.offsets[v]; end = gs.offsets[v + 1];\n"
     "            for (int64 jj = start; jj < end; jj++)\n"
     "            {\n"
     "                int32 w;\n"
     "                /* directed mode: only follow outgoing edges */\n",
     "closeness walking the base's run",
     "reads gs.offsets directly"),
    # check-snapshot-graph.sh: a default-view reader counting the base's nodes
    ("scripts/check-snapshot-graph.sh", "src/engine/algorithms/metrics/graph_density.c",
     "        int32 n = graphview_node_count(gv);\n",
     "        int32 n = graph_store_node_count();\n",
     "a default-view reader reading the store raw",
     "takes the default view and reads the store raw"),
    # check-snapshot-graph.sh: a run taking in entries the read scope excludes
    ("scripts/check-snapshot-graph.sh", "src/engine/csr/graph_store.c",
     "            if (gs_scope_admits(sc, rows[r].edge_id, rows[r].in_default))\n",
     "            if (rows[r].edge_id != 0)\n",
     "a snapshot graph's run not admitted by the read scope",
     "lost gs_scope_admits("),
    # check-spi-own-level.sh: the graph lookup run at its caller's SPI level
    ("scripts/check-spi-own-level.sh", "src/engine/storage/plexaridb.c",
     "    if (!ActiveSnapshotSet() || SPI_connect() != SPI_OK_CONNECT)\n"
     "        return SPI_ERROR_UNCONNECTED;\n",
     "    if (!ActiveSnapshotSet())\n"
     "        return SPI_ERROR_UNCONNECTED;\n",
     "graphs_read run at its caller's level",
     "must SPI_connect before its read"),
    # check-spi-own-level.sh: a refusal read as an answer
    ("scripts/check-spi-own-level.sh", "src/engine/storage/plexaridb.c",
     "    if (graphs >= 0 && graphs <= 1)\n",
     "    if (graphs >= 0 && graphs <= 1 && graphs != SPI_ERROR_UNCONNECTED)\n",
     "a caller branching on SPI's refusal",
     "branches on SPI_ERROR_UNCONNECTED"),
    # check-spi-own-level.sh: a finish on the path that skipped the connect
    ("scripts/check-spi-own-level.sh", "src/engine/algorithms/metrics/graph_metrics.c",
     "        SPI_finish();\n        } /* end !used_csr */\n",
     "        } /* end !used_csr */\n\n        SPI_finish();\n",
     "the graph health finishing SPI after a store read that never connected",
     "pdb_graph_health calls SPI_finish outside the block that connected"),
    ("scripts/check-spi-own-level.sh", "src/engine/storage/label_counts.c",
     "    if (connected)\n        SPI_finish();\n",
     "    SPI_finish();\n",
     "a finish whose guard on its own connection is dropped",
     "calls SPI_finish outside the block that connected"),
    # check-graph-catalog-cache.sh: the fast path's count read under a
    # snapshot that is not the statement's
    ("scripts/check-graph-catalog-cache.sh", "src/engine/storage/plexaridb.c",
     "    scan = table_beginscan(rel, GetActiveSnapshot(), 0, NULL);\n",
     "    scan = table_beginscan(rel, GetLatestSnapshot(), 0, NULL);\n",
     "the one-graph count read under another snapshot",
     "not under the statement's snapshot"),
    # check-graph-catalog-cache.sh: the fast path's count run as a query
    ("scripts/check-graph-catalog-cache.sh", "src/engine/storage/plexaridb.c",
     "    graphs = graph_catalog_rows(\"pdb_graphs\", 2);\n",
     "    graphs = graph_catalog_rows(\"pdb_graphs\", 2);\n"
     "    (void) SPI_execute(\"SELECT 1\", true, 1);\n",
     "the one-graph count run as a query in every statement",
     "runs a query"),
    # check-sequence-grants.sh: the tenant helper granting every sequence of the schema
    ("scripts/check-sequence-grants.sh", "sql/extension/010_sql_functions.sql",
     "    EXECUTE format('GRANT USAGE, SELECT ON SEQUENCE pdb_node_id_seq, pdb_edge_id_seq '\n",
     "    EXECUTE format('GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA plexaridb '\n",
     "the tenant helper granting every sequence of the schema",
     "010_sql_functions.sql"),
    # check-sequence-grants.sh: the enterprise writer role granting every sequence of the schema
    ("scripts/check-sequence-grants.sh", "enterprise/sql/100_rbac.sql",
     "    _stmt := format('GRANT USAGE ON SEQUENCE %I.pdb_node_id_seq, %I.pdb_edge_id_seq TO %I',\n"
     "                    _schema, _schema, _writer_role);\n",
     "    _stmt := format('GRANT USAGE ON ALL SEQUENCES IN SCHEMA %I TO %I',\n"
     "                    _schema, _writer_role);\n",
     "the enterprise writer role granting every sequence of the schema",
     "100_rbac.sql"),
    # check-tenant-stamp.sh: the commit's label rows put past the INSERT under a tenant
    ("scripts/check-tenant-stamp.sh", "src/engine/storage/label_counts.c",
     "    if (!pdb_tenant_active() && lc_delta_table_plain(rel, 3, names, types, role, true))\n",
     "    if (lc_delta_table_plain(rel, 3, names, types, role, true))\n",
     "the label count rows put directly with a tenant set",
     "only with no tenant set"),
    # check-tenant-stamp.sh: the writer's row put with its indexes unexamined
    ("scripts/check-tenant-stamp.sh", "src/engine/storage/label_counts.c",
     "            values[0] = FullTransactionIdGetDatum(me);\n",
     "            values[0] = FullTransactionIdGetDatum(me);\n"
     "            ix = CatalogOpenIndexes(rel);\n",
     "the writer's row put onto indexes nothing examined",
     "opened the table's indexes"),
    # check-doc-claims.sh: a self-run comparison sold as the benchmark's result
    ("scripts/check-doc-claims.sh", "docs/src/content/docs/performance/benchmarks.md",
     "unaudited figures, not official LDBC Benchmark Results. Every figure on this\n",
     "figures, faster than Neo4j on the LDBC benchmark. Every figure on this\n",
     "a comparison claimed as the LDBC benchmark's",
     "on the LDBC benchmark"),
    # check-doc-claims.sh: the page leading with the comparison drops the disclaimer
    ("scripts/check-doc-claims.sh", "README.md",
     "- **These are not official LDBC Benchmark Results**\n",
     "- **These are self-run figures**\n",
     "a comparison with no disclaimer",
     "must say it is not an official LDBC Benchmark Result"),
    # check-snapshot-graph.sh: a helper back to refusing on a pending node
    ("scripts/check-snapshot-graph.sh", "src/engine/csr/graph_store.c",
     "        result = gs_sg_walk_typed(gs_walk_graph(\"pdb_friends_within\"), start_node, false, 0,\n"
     "                                  max_depth, edge_type, &result_count);\n"
     "    else\n",
     "        ereport(ERROR, (errmsg(\"pdb_friends_within: a node written since the build is in the walk\")));\n"
     "    else\n",
     "a helper refusing where a snapshot graph could answer",
     "refuses on a pending node outside gs_walk_graph"),
    # check-constraint-enforcement.sh: a node's key follows its value on every path
    ("scripts/check-constraint-enforcement.sh", "src/engine/storage/graph_constraints.c",
     "                    gc_keys_insert(c, &node_id, &key, 1);\n",
     "                    (void) key;\n",
     "a stage that leaves a node's key behind its value",
     "writes no keys"),
    ("scripts/check-constraint-enforcement.sh", "src/engine/storage/graph_constraints.c",
     "    LockRelationOid(pdb_relid(\"pdb_nodes\"), RowExclusiveLock);\n",
     "",
     "a stage that CREATE CONSTRAINT's lock does not stop",
     "takes no lock"),
    ("scripts/check-constraint-enforcement.sh", "src/engine/storage/graph_constraints.c",
     "        if (gc_any_keyed)\n            gc_maintain_keys(trig);\n        return PointerGetDatum(NULL);\n",
     "        return PointerGetDatum(NULL);\n",
     "a delete that keeps its key",
     "keeps keys on only one of its paths"),
    ("scripts/check-constraint-enforcement.sh", "src/engine/storage/graph_constraints.c",
     "    LockRelationOid(pdb_relid(\"pdb_nodes\"), ShareRowExclusiveLock);\n    c = gc_keyed_named(graph_id, name);\n    if (in_store && c->nprops != 1)\n",
     "    c = gc_keyed_named(graph_id, name);\n    if (in_store && c->nprops != 1)\n",
     "a move of a constraint's keys that writers can run beside",
     "builds a constraint's keys without locking writers"),
    ("scripts/check-constraint-enforcement.sh", "src/engine/storage/mapped_graph_register.c",
     " &&\n                 !pdb_graph_constraints_any_keyed())\n",
     ")\n",
     "a bulk path past the triggers under a uniqueness constraint",
     "past the triggers"),
    # check-distinct-neighbors.sh: a set read as a list
    ("scripts/check-distinct-neighbors.sh", "src/engine/algorithms/similarity/jaccard_similarity.c",
     "graphview_get_distinct_neighbors(",
     "graphview_get_neighbors(",
     "a reader whose SQL path is DISTINCT reading the store's list",
     "reads a set and its store path a list"),
    # check-bolt-auth.sh: a request honoured before its credentials, a session
    # outside the role or the stored scope its credential proves
    ("scripts/check-bolt-auth.sh", "bolt/src/session.rs",
     "if !self.authenticated && m.tag != tag::HELLO && m.tag != tag::LOGON {",
     "if false && m.tag != tag::HELLO && m.tag != tag::LOGON {",
     "a dispatcher without its gate",
     "dispatch must refuse, and close on"),
    ("scripts/check-bolt-auth.sh", "bolt/src/session.rs",
     "            (State::Authentication, tag::HELLO) if !self.hello_done => {\n",
     "            (State::Authentication, tag::RUN) => self.run_statement(&f).await,\n            (State::Authentication, tag::HELLO) if !self.hello_done => {\n",
     "AUTHENTICATION admitting a statement",
     "AUTHENTICATION must accept HELLO and LOGON only"),
    ("scripts/check-bolt-auth.sh", "bolt/src/session.rs",
     "        self.success(meta(vec![(\"rt\", rt)]));\n",
     "        self.success(meta(vec![(\"rt\", rt)]));\n        self.state = State::Ready;\n",
     "READY set by a handler the gate does not admit",
     "route sets State::Ready and is not a handler the gate admits"),
    ("scripts/check-bolt-auth.sh", "bolt/src/session.rs",
     "            self.hello_done = true;\n",
     "            self.hello_done = true;\n            self.state = State::Ready;\n",
     "a Bolt 5 HELLO reaching READY before LOGON",
     "hello reaches READY other than in the Ok arm of self.login"),
    ("scripts/check-bolt-auth.sh", "bolt/src/session.rs",
     "        self.state = if self.authenticated { State::Ready } else { State::Authentication };",
     "        self.state = State::Ready;",
     "a RESET after a failed login reaching READY",
     "reset chooses READY on something but self.authenticated"),
    ("scripts/check-bolt-auth.sh", "bolt/src/session.rs",
     "    fn route(&mut self) -> Flow {\n",
     "    fn route(&mut self) -> Flow {\n        if self.authenticated {\n            return Flow::Go;\n        }\n",
     "a handler with a check of its own",
     "route reads self.authenticated"),
    ("scripts/check-bolt-auth.sh", "bolt/src/session.rs",
     "        self.register().await;\n",
     "        self.authenticated = true;\n        self.register().await;\n",
     "authenticated before the role switch",
     "self.authenticated is set true once, in login, after the role switch"),
    ("scripts/check-bolt-auth.sh", "bolt/src/session.rs",
     "Err(Refusal::Invalid) => return Err(refuse(self, \"invalid credentials\", \"Invalid credentials.\")),",
     "Err(Refusal::Invalid) => return Err(Flow::Go),",
     "a refusal that leaves the session as it was",
     "login returns Err(Flow::Go"),
    ("scripts/check-bolt-auth.sh", "bolt/src/session.rs",
     "        // A new login starts from nothing the last one held.\n        self.authenticated = false;\n",
     "        // A new login starts from nothing the last one held.\n",
     "a re-login keeping the last one's authentication",
     "logon must drop the earlier authentication first"),
    ("scripts/check-bolt-auth.sh", "bolt/src/auth.rs",
     "if same(k, cred.as_bytes()) && found.is_none() {",
     "if (same(k, cred.as_bytes()) || self.jwt.is_some()) && found.is_none() {",
     "basic auth reading the JWT secret",
     "basic auth compares the password with the JWT secret"),
    ("scripts/check-bolt-auth.sh", "bolt/src/auth.rs",
     "!self.keys.is_empty() || self.jwt.is_some()",
     "!self.keys.is_empty()",
     "a JWT-only server counted open",
     "Auth::configured must count the key map and the JWT secret"),
    ("scripts/check-bolt-auth.sh", "bolt/src/session.rs",
     "                    self.backend = None; // closes\n                    return Err(Flow::Close);\n",
     "                    return Err(refuse(self, \"unsafe\", \"Invalid credentials.\"));\n",
     "a session kept after its role reset failed",
     "close, dropping the backend, when the switch's reset failed"),
    ("scripts/check-bolt-auth.sh", "bolt/src/pool.rs",
     "            if role_reset(c).await {\n                Err(SwitchError::Refused(why))",
     "            if true {\n                Err(SwitchError::Refused(why))",
     "a refused switch left in the role",
     "role_switch must reset the role on failure"),
    ("scripts/check-bolt-auth.sh", "bolt/src/pool.rs",
     "if b.created.elapsed() < MAX_LIFETIME && b.reset().await {",
     "if b.created.elapsed() < MAX_LIFETIME {",
     "a connection taken back without its reset",
     "release must take a connection back only after its reset"),
    ("scripts/check-bolt-auth.sh", "bolt/src/main.rs",
     "Ok(Some(why)) if auth_on => {",
     "Ok(Some(why)) if false => {",
     "a server that starts on a pool login it may not use",
     "the pool login must be checked, refusing to start"),
    ("scripts/check-bolt-auth.sh", "bolt/src/session.rs",
     "let mut ok = !c.is_closed() && c.batch_execute(crate::sql::ROLLBACK).await.is_ok();",
     "let mut ok = !c.is_closed() && c.batch_execute(crate::sql::DISCARD_ALL).await.is_ok();",
     "a RESET that drops the session's role",
     "RESET reaches DISCARD ALL"),
    ("scripts/check-bolt-auth.sh", "bolt/src/sql.rs",
     "'plexaridb.acl_edge_predicate', 'plexaridb.acl_traversal_mode']\"",
     "'plexaridb.acl_edge_predicate']\"",
     "a scope setting the server neither applies nor clears",
     "missing ['plexaridb.acl_traversal_mode']"),
    ("scripts/check-bolt-auth.sh", "bolt/src/pool.rs",
     ".query_typed(sql::SET_SETTING, &[(&name, Type::TEXT), (&value, Type::TEXT)])",
     ".query_typed(sql::IS_CURRENT_USER, &[(&name, Type::TEXT)])",
     "a switch that leaves the role's stored scope unapplied",
     "switch_steps must read the stored settings, apply them"),
    ("scripts/check-bolt-auth.sh", "bolt/src/pool.rs",
     "        if bound != Some(Some(true)) {",
     "        if bound == Some(Some(false)) {",
     "a setting that may not bind the role accepted",
     "switch_steps must fail when an applied setting does not bind"),
    ("scripts/check-bolt-auth.sh", "bolt/src/pool.rs",
     "c.simple_query(sql::SCOPE_CLEAR).await.is_ok() && is_true(c, sql::CLEAN).await",
     "c.simple_query(sql::SCOPE_CLEAR).await.is_ok()",
     "a reset that clears and does not look",
     "role_reset must reset the role, clear the scope settings and answer from the"),
    ("scripts/check-bolt-auth.sh", "bolt/src/sql.rs",
     "pg_catalog.pg_has_role(current_user, g.oid, 'MEMBER')",
     "g.rolname = current_user",
     "a read-back that misses a role the session's role can switch to",
     "must count every role the role is a member of"),
    # check-protocol-no-ddl.sh: the server creating an object in the database
    ("scripts/check-protocol-no-ddl.sh", "bolt/src/sql.rs",
     "pub const CREATE_EXTENSION: &str = \"CREATE EXTENSION IF NOT EXISTS plexaridb\";",
     "pub const CREATE_EXTENSION: &str = \"CREATE EXTENSION IF NOT EXISTS plexaridb; CREATE TRIGGER pdb_node_change_ins AFTER INSERT ON pdb_nodes FOR EACH STATEMENT EXECUTE FUNCTION f()\";",
     "the server installing a trigger on the graph tables",
     "bolt/src/sql.rs"),
    ("scripts/check-protocol-no-ddl.sh", "bolt/src/sql.rs",
     "pub const SCOPE_CLEAR: &str = concat!(\n",
     "pub const SCOPE_CLEAR: &str = concat!(\n    \"create or replace \",\n    \"function pdb_notify_node_ins() returns trigger as $$ begin return null; end $$ language plpgsql; \",\n",
     "the server defining a function, in lower case, across concat! parts",
     "bolt/src/sql.rs"),
    # check-notify-payload.sh: a write that sends its rows to whoever listens
    ("scripts/check-notify-payload.sh", "sql/modules/optional/cdc.sql",
     "          FROM old_rows o;\n    END IF;\n    RETURN NULL;",
     "          FROM old_rows o;\n    END IF;\n"
     "    PERFORM pg_notify('pdb_node_changes', (SELECT jsonb_agg(n) FROM new_rows n)::text);\n"
     "    RETURN NULL;",
     "a graph-write trigger notifying its rows",
     "pdb_cdc_node_trigger_rows sends 1"),
    ("scripts/check-notify-payload.sh", "sql/modules/optional/cdc.sql",
     "        PERFORM pg_notify('pdb_cdc_edges', '');",
     "        PERFORM pg_notify('pdb_cdc_edges', '');\n"
     "        PERFORM pg_notify('pdb_cdc_edges', NEW.properties::text);",
     "one more notification in a reviewed function",
     "pdb_cdc_notify_trigger sends 4"),
    ("scripts/check-notify-payload.sh", "bolt/src/metrics.rs",
     "            if let Ok(rows) = b.client().simple_query(&statement).await {",
     "            let _ = b.client().simple_query(\"NOTIFY pdb_node_changes, 'x';\").await;\n            if let Ok(rows) = b.client().simple_query(&statement).await {",
     "a NOTIFY statement in the Bolt server",
     "plan_cache_timer sends 1"),
    ("scripts/check-notify-payload.sh", "enterprise/sql/200_audit_integrity.sql",
     "        -- (2) push notification for LISTEN clients\n",
     "        -- (2) push notification for LISTEN clients\n        NOTIFY pdb_node_changes;\n",
     "a NOTIFY statement beside a reviewed call",
     "pdb_audit_check_and_alert sends 2"),
    # check-metrics-labels.sh: /metrics printing what is not a fixed value
    ("scripts/check-metrics-labels.sh", "bolt/src/metrics.rs",
     "format!(\"plexaridb_build_info{{version=\\\"{VERSION}\\\",database=\\\"{db}\\\"}} 1\")",
     "format!(\"plexaridb_build_info{{version=\\\"{VERSION}\\\",database=\\\"{path}\\\"}} 1\")",
     "a label formatted from a request's bytes",
     "label database takes path"),
    ("scripts/check-metrics-labels.sh", "bolt/src/metrics.rs",
     "db: escape_label(&db),",
     "db: db.clone(),",
     "the database label printed unescaped",
     "db is set other than through escape_label"),
    ("scripts/check-metrics-labels.sh", "bolt/src/metrics.rs",
     ".replace('\"', \"\\\\\\\"\")",
     "",
     "the escaping helper letting a double quote through",
     "does not escape the double quote"),
    ("scripts/check-metrics-labels.sh", "bolt/src/sql.rs",
     "cache_stats: format!(\"SELECT {schema}.pdb_cypher_cache_stats()::text\"),",
     "cache_stats: format!(\"SELECT node_type, count(*)::text FROM {schema}.pdb_nodes GROUP BY 1\"),",
     "the listener reading a graph table",
     "only the plan cache's figures are read"),
    ("scripts/check-metrics-labels.sh", "bolt/src/metrics.rs",
     "OP_NAMES[o], ops[o].success)",
     "path, ops[o].success)",
     "the op label formatted from the request path",
     "label op takes path"),
    ("scripts/check-metrics-labels.sh", "bolt/src/metrics.rs",
     "            if let Ok(rows) = b.client().simple_query(&statement).await {",
     "            let _ = b.client().simple_query(\"SELECT count(*) FROM pdb_nodes\").await;\n            if let Ok(rows) = b.client().simple_query(&statement).await {",
     "a second statement on the listener",
     "the listener runs one statement"),
    # check-optional-libraries.sh: a C file opening a library no build here
    # makes, in the engine or an extension beside it
    ("scripts/check-optional-libraries.sh", "src/engine/csr/graph_store_flusher.c",
     '#include "postgres.h"\n',
     '#include "postgres.h"\n#include <dlfcn.h>\n'
     'static void *teeth_lib(void) { return dlopen("libteeth_ffi.so", RTLD_NOW); }\n',
     "the engine opening an outside library",
     "graph_store_flusher.c: opens libteeth_ffi.so"),
    ("scripts/check-optional-libraries.sh", "enterprise/src/plexaridb_enterprise.c",
     '#include "postgres.h"\n',
     '#include "postgres.h"\n#include <dlfcn.h>\n'
     'static void *teeth_lib(void) { return dlopen("/usr/local/lib/libteeth_ffi.so", RTLD_NOW); }\n',
     "an extension beside the engine opening an outside library by path",
     "plexaridb_enterprise.c: opens libteeth_ffi.so"),
    # check-optional-libraries.sh: a default module calling what only an
    # optional one declares (change capture is optional)
    ("scripts/check-optional-libraries.sh", "sql/modules/extensions/import.sql",
     "            ALTER TABLE pdb_nodes DISABLE TRIGGER pdb_cdc_node_trigger;",
     "            PERFORM pdb_cdc_poll('import', NULL, 1);\n"
     "            ALTER TABLE pdb_nodes DISABLE TRIGGER pdb_cdc_node_trigger;",
     "a default module calling the optional change log's poll",
     "import.sql: calls pdb_cdc_poll"),
    ("scripts/check-optional-libraries.sh", "sql/modules/utilities/ttl.sql",
     "        FROM pdb_ttl_policies p WHERE p.enabled",
     "        FROM pdb_cdc_status() p WHERE p.enabled",
     "a default module reading the optional change log's status",
     "ttl.sql: calls pdb_cdc_status"),
    # check-pkill-self-match.sh: a pattern that kills or lists its own shell
    ("scripts/check-pkill-self-match.sh", "drivers/python/tests/test_bolt_auth.py",
     "pkill -f '[m]etrics-port {CLOSING_METRICS}' \"\n          f\"2>/dev/null; rm -f /tmp/w401_keys",
     "pkill -f 'metrics-port {CLOSING_METRICS}' \"\n          f\"2>/dev/null; rm -f /tmp/w401_keys",
     "a fixture's teardown whose last pkill its shell never reaches",
     "pkill -f 'metrics-port {CLOSING_METRICS}'"),
    ("scripts/check-pkill-self-match.sh", "test/smoke_test.py",
     "pgrep -f '[p]ostgres.*plexaridb'",
     "pgrep -af 'postgres.*plexaridb'",
     "pgrep with -f in a cluster, listing its own shell",
     "pgrep -af 'postgres.*plexaridb'"),
    ("scripts/check-pkill-self-match.sh", "bench/micro/bench_siem_forward_throughput.sh",
     "pkill -f '[8]918' 2>/dev/null; fuser -k",
     "pkill -9 -f 8918 2>/dev/null; fuser -k",
     "a bare pattern after another option",
     "pkill -9 -f 8918"),
    # check-pipe-early-exit.sh: a reader that leaves before its writer is done
    ("scripts/check-pipe-early-exit.sh", "scripts/check-license-boundary.sh",
     "echo \"$matches\" | sed -n '1,20s/^/  /p'",
     "echo \"$matches\" | sed 's/^/  /' | head -20",
     "a rule's report cut to its first lines by head",
     "scripts/check-license-boundary.sh: | head -20"),
    ("scripts/check-pipe-early-exit.sh", "scripts/check-gate-step-times.sh",
     "grep -c 'gate_step \"\\[' >/dev/null",
     "grep -q 'gate_step \"\\['",
     "a yes or no from grep -q",
     "scripts/check-gate-step-times.sh: | grep -q 'gate_step"),
    ("scripts/check-pipe-early-exit.sh", "scripts/ci/crash_safety.sh",
     'grep -cE "server closed the connection',
     'grep -qE "server closed the connection',
     "a CI script's yes or no from grep -q",
     "scripts/ci/crash_safety.sh: | grep -qE"),
    ("scripts/check-pipe-early-exit.sh", "scripts/ci/lib.sh",
     "-name pg_isolation_regress 2>/dev/null | sed -n '1p'",
     "-name pg_isolation_regress 2>/dev/null | head -1",
     "head in a library a pipefail script sources",
     "scripts/ci/lib.sh: | head -1"),
    # check-c-entry-shadowing.sh: a C entry point is what its SQL name runs
    (CES, "sql/modules/utilities/core.sql", CES_REG,
     "LANGUAGE plpgsql VOLATILE\nSET search_path = plexaridb, pg_catalog, pg_temp\n"
     "AS $$\nBEGIN\n    INSERT INTO pdb_cypher_udfs (func_name, body) VALUES (p_name, p_body);\n"
     "END;\n$$;",
     "a plpgsql definition in place of the C registrar",
     "exports pdb_register_cypher_function"),
    (CES, "sql/modules/utilities/core.sql", CES_REG,
     CES_REG + "\n\nCREATE OR REPLACE FUNCTION pdb_register_cypher_function(\n"
     "    n text, b text, c integer DEFAULT 0, d text DEFAULT '')\n"
     "RETURNS void LANGUAGE plpgsql AS $$ BEGIN NULL; END $$;",
     "a plpgsql copy after the C declaration, same argument types",
     "exports pdb_register_cypher_function"),
    (CES, "src/query/cypher/cypher_udf.c",
     "PG_FUNCTION_INFO_V1(pdb_register_cypher_function);",
     "PG_FUNCTION_INFO_V1(pdb_register_cypher_function);\nPG_FUNCTION_INFO_V1(pdb_never_declared);",
     "a C entry point no SQL declaration names",
     "exports pdb_never_declared; no LANGUAGE C declaration names it"),
    (CES, "sql/modules/utilities/core.sql", CES_REG,
     "LANGUAGE C VOLATILE\nSET search_path = plexaridb, pg_catalog, pg_temp\n"
     "AS 'MODULE_PATHNAME', 'pdb_register_cypher_function_v0';",
     "a C declaration that names another symbol",
     "exports pdb_register_cypher_function; no LANGUAGE C declaration names it"),
    # check-expected-udf-calls.sh: a registered Cypher function is callable
    (EUC, EUC_OUT,
     EUC_CALL + "        pdb_cypher        \n--------------------------\n"
     " {\"msg\": \"Hello, World!\"}\n(1 row)\n",
     EUC_CALL + "ERROR:  Cypher plan error: SyntaxError: UnknownFunction \u2014 function "
     "'my.greeting' is not defined at line 1, column 8\n",
     "a registered function's call recorded as UnknownFunction",
     "my.greeting is UnknownFunction, though line"),
    # check-mapped-default-skip.sh: the default-graph skip rests on 012's refusal
    (ADS, "sql/extension/012_mapped_graph.sql",
     "    IF NEW.mapping_type = 'node' AND NEW.graph_id = 1\n"
     "       AND NEW.storage IS DISTINCT FROM 'topology' THEN",
     "    IF false THEN",
     "the graph-1 refusal taken out of the mapping guard",
     "does not refuse a copying node mapping on graph 1"),
    (ADS, "sql/extension/027_mapped_write_guard.sql",
     "    WHEN (OLD.graph_id > 1 OR NEW.graph_id > 1)\n",
     "    WHEN (NEW.graph_id > 1)\n",
     "an update guard whose WHEN reads NEW alone",
     "trigger pdb_mapped_node_update_guard fires on UPDATE"),
    (ADS, ADS_C, ADS_EDGE, ADS_EDGE + "\n    if (ctx->graph_id <= 1)\n        return;",
     "a default-graph skip nobody counted",
     "3 default-graph skips, 2 counted"),
    (ADS, ADS_C, ADS_EDGE, ADS_EDGE.split("\n", 2)[2],
     "a default-graph skip with no reason above it",
     "a default-graph skip with no comment above it naming 012"),
    # check-module-shadowing.sh: a function is defined in one place
    (MS, ALG, ALG_FIRST,
     "CREATE OR REPLACE FUNCTION pdb_bfs_traversal_original(\n"
     "    start_node BIGINT,\n    max_depth INTEGER DEFAULT 5\n) RETURNS BIGINT[]\n"
     "AS 'MODULE_PATHNAME', 'bfs_traversal_pg'\nLANGUAGE C STRICT;\n\n" + ALG_FIRST,
     "a module copy of an extension function",
     "pdb_bfs_traversal_original is defined in more than one place"),
    (MS, ALG, ALG_FIRST,
     "CREATE FUNCTION pdb_bfs_traversal(p_start TEXT) RETURNS BIGINT[]\n"
     "LANGUAGE sql AS $$ SELECT ARRAY[]::BIGINT[] $$;\n\n" + ALG_FIRST,
     "a module-only overload of an extension function's name",
     "pdb_bfs_traversal is defined in more than one place"),
    (MS, ALG, ALG_FIRST,
     "DO $do$\nBEGIN\n    CREATE OR REPLACE FUNCTION plexaridb.pdb_dfs_traversal(s BIGINT, d INTEGER)\n"
     "    RETURNS BIGINT[] LANGUAGE plpgsql AS $f$ BEGIN RETURN ARRAY[s]; END $f$;\n"
     "END\n$do$;\n\n" + ALG_FIRST,
     "a copy inside a DO block",
     "pdb_dfs_traversal is defined in more than one place"),
    (MS, "sql/modules/advanced/hooks.sql", "CREATE OR REPLACE FUNCTION pdb_register_hook(",
     "CREATE OR REPLACE FUNCTION pdb_bolt_connection_demo(options JSONB)\n"
     "RETURNS JSONB LANGUAGE sql AS $$ SELECT options $$;\n\n"
     "CREATE OR REPLACE FUNCTION pdb_register_hook(",
     "one name in two module files",
     "pdb_bolt_connection_demo is defined in more than one place"),
    (MS, "sql/modules/advanced/hooks.sql", "CREATE OR REPLACE FUNCTION pdb_unregister_hook(p_hook_id INT)",
     "CREATE OR REPLACE FUNCTION pdb_unregister_hook(p_hook_id INT)\n"
     "RETURNS BOOLEAN LANGUAGE sql AS $$ SELECT true $$;\n\n"
     "CREATE OR REPLACE FUNCTION pdb_unregister_hook(p_hook_id INT)",
     "one signature defined twice in one file",
     "defined twice in one file: pdb_unregister_hook(p_hook_id int)"),
    # check-extern-types.sh: an extern variable has its definition's type
    (XT, "src/query/cypher/cypher_planner.c", XT_PLANNER,
     XT_PLANNER + "\nextern int cypher_schema_generation;\n",
     "a .c file's extern of another file's uint64 as int",
     "extern int cypher_schema_generation, but src/query/cypher/cypher_query.c"),
    (XT, "src/query/cypher/cypher_plan.h", "extern uint64 cypher_schema_generation;",
     "extern int64 cypher_schema_generation;",
     "a header's extern of another width",
     "extern int64 cypher_schema_generation, but src/query/cypher/cypher_query.c"),
    (XT, "src/engine/csr/csr_janitor.c", "extern char *plexaridb_store_directory;",
     "extern char **plexaridb_store_directory;",
     "an extern one pointer too deep",
     "plexaridb_store_directory, but src/engine/csr/graph_store.c"),
    (XT, "src/query/cypher/cypher_planner.c", XT_PLANNER_BODY,
     XT_PLANNER_BODY + "\n    extern int plexaridb_opt_limit_pushdown;",
     "a block-scope extern",
     "extern int plexaridb_opt_limit_pushdown"),
    # check-probe-functions.sh: a probe calls only functions that exist
    (PF, "scripts/ci/crash_safety.sh", PF_CRASH,
     '    sql_safe "pdb_anomaly_scan" "SELECT pdb_anomaly_scan()"\n' + PF_CRASH,
     "a crash-safety probe of a removed function",
     "pdb_anomaly_scan() is called at scripts/ci/crash_safety.sh"),
    (PF, "test/isolation/specs/graph_mutation.spec", PF_SPEC,
     PF_SPEC + "\n    SELECT pdb_graph_diff(1, 2);",
     "an isolation step calling a removed function",
     "pdb_graph_diff() is called at test/isolation/specs/graph_mutation.spec"),
    (PF, "test/tap/t/001_extension_lifecycle.pl", PF_TAP,
     PF_TAP + "\n$node->safe_psql('postgres', \"SELECT pdb_cluster_init('c', '[]')\");",
     "a TAP test calling a removed function",
     "pdb_cluster_init() is called at test/tap/t/001_extension_lifecycle.pl"),
    (PF, "test/sql/plexaridb_selectivity.sql", PF_REGRESS,
     PF_REGRESS + "\nSELECT * FROM pdb_cypher('RETURN pdb_quality_score() AS q');",
     "a regress test calling a removed function inside Cypher text",
     "pdb_quality_score() is called at test/sql/plexaridb_selectivity.sql"),
    (PF, PF, PF_RUNTIME, PF_RUNTIME + '\n    "pdb_cypher": "said to be made at run time",',
     "a RUN_TIME entry the SQL defines",
     "RUN_TIME lists pdb_cypher, which the SQL now defines"),
    (PF, PF, PF_RUNTIME, PF_RUNTIME + '\n    "pdb_teeth_uncalled": "called by nothing",',
     "a RUN_TIME entry no probe calls",
     "RUN_TIME lists pdb_teeth_uncalled, which no probe calls any more"),
    # check-module-tests.sh: a module function no test names, and a baseline
    # entry that is no longer needed
    ("scripts/check-module-tests.sh", "sql/modules/utilities/jobs.sql",
     "-- jobs.sql -- Long-running operations: progress records for imports and exports.\n",
     "-- jobs.sql -- Long-running operations: progress records for imports and exports.\n"
     "CREATE OR REPLACE FUNCTION pdb_teeth_untested() RETURNS int LANGUAGE sql AS $$ SELECT 1 $$;\n",
     "a new module function shipped without its test",
     "pdb_teeth_untested is named by no test"),
    ("scripts/check-module-tests.sh", "test/sql/plexaridb_performance.sql",
     "SELECT jsonb_typeof(pdb_metrics_json()::jsonb) = 'object' AS metrics_json_ok;\n",
     "SELECT jsonb_typeof(pdb_metrics_json()::jsonb) = 'object' AS metrics_json_ok;\n"
     "SELECT pdb_datum_size_config() IS NOT NULL AS datum_config_ok;\n",
     "a baseline entry a test names now",
     "pdb_datum_size_config -- a test names it now"),
    ("scripts/check-module-tests.sh", "scripts/ci/module-tests-baseline.txt",
     "\npdb_datum_size_config\n",
     "\npdb_datum_size_config\npdb_teeth_gone\n",
     "a baseline entry no module defines",
     "pdb_teeth_gone -- no module defines it"),
    ("scripts/check-module-tests.sh", "sql/modules/utilities/jobs.sql",
     "-- jobs.sql -- Long-running operations: progress records for imports and exports.\n",
     "-- jobs.sql -- Long-running operations: progress records for imports and exports.\n"
     "CREATE OR REPLACE FUNCTION pdb_teeth_untested() RETURNS int LANGUAGE sql AS $$ SELECT 1 $$;\n",
     None, None),
    ("scripts/check-module-tests.sh", "scripts/ci/module-tests-baseline.txt",
     "\npdb_datum_size_config\n",
     "\npdb_datum_size_config\npdb_teeth_untested\n",
     "an untested module function added to the baseline",
     "pdb_teeth_untested is new to the baseline"),
    # check-public-tree.sh: a file under docs/ outside the site and the contributor docs
    ("scripts/check-public-tree.sh", "scripts/check-public-tree.sh",
     '"docs/package.json", "docs/package-lock.json", "docs/astro.config.mjs",',
     '"docs/package-lock.json", "docs/astro.config.mjs",',
     "a file under docs/ that is neither the site nor the contributor docs",
     "[docs-layout]"),
    # check-uncited-records.sh: a record whose only citation is removed (the
    # name is split so this file does not cite it)
    ("scripts/check-uncited-records.sh", "CONTRIBUTING.md",
     "matrix, `bench/comparisons/pg_matrix_2026" "_10_08.md`); PG 16 carries the full\n",
     "matrix); PG 16 carries the full\n",
     "a benchmark record nothing in the repository cites",
     "pg_matrix_2026_10_08"),
    # check-reference-coverage.sh: one function's reference entry deleted, and
    # an entry for a function no install defines
    ("scripts/check-reference-coverage.sh", "docs/src/content/docs/reference/traversal.md",
     "### pdb_dijkstra\n\n> Compute shortest weighted paths",
     "> Compute shortest weighted paths",
     "a shipped function with no reference entry",
     "undocumented: pdb_dijkstra"),
    ("scripts/check-reference-coverage.sh", "docs/src/content/docs/reference/traversal.md",
     "### pdb_dijkstra\n",
     "### pdb_dijkstra\n\n### pdb_dijkstra_removed\n",
     "a reference entry for a function no install defines",
     "not shipped:"),
    # check-reference-grouping.sh: an entry under another family's heading,
    # a function's extensions headed apart from it, an entry out of name order
    ("scripts/check-reference-grouping.sh", "docs/src/content/docs/reference/core.md",
     "### pdb_version\n",
     "## Neighbors\n\n### pdb_version\n",
     "a reference entry under another family's heading",
     "pdb_version sits under '## Neighbors', a family it is not in"),
    ("scripts/check-reference-grouping.sh", "docs/src/content/docs/reference/traversal.md",
     "### pdb_random_walk_batch\n",
     "## Random Walk\n\n### pdb_random_walk_batch\n",
     "a function's extensions headed apart from it",
     "pdb_random_walk_batch sits under '## Random Walk', apart from pdb_random_walk"),
    ("scripts/check-reference-grouping.sh", "docs/src/content/docs/reference/core.md",
     "### pdb_cypher_bolt_packed\n",
     "### pdb_cypher_with_stats_packed\n",
     "a reference entry out of name order",
     "follows pdb_cypher_with_stats_packed under '## Cypher', out of name order"),
    # check-extension-function-uses.sh: a schema-layer function nothing calls
    # or tests, and one added to the baseline instead
    ("scripts/check-extension-function-uses.sh", "sql/extension/015_multigraph_ops.sql",
     "-- Copyright (c) The PlexariDB Authors\n",
     "-- Copyright (c) The PlexariDB Authors\n"
     "CREATE OR REPLACE FUNCTION pdb_teeth_nothing_calls() RETURNS int LANGUAGE sql AS $$ SELECT 1 $$;\n",
     "a schema-layer function with no caller or test",
     "pdb_teeth_nothing_calls has no caller or test"),
    ("scripts/check-extension-function-uses.sh", "sql/extension/015_multigraph_ops.sql",
     "-- Copyright (c) The PlexariDB Authors\n",
     "-- Copyright (c) The PlexariDB Authors\n"
     "CREATE OR REPLACE FUNCTION pdb_teeth_nothing_calls() RETURNS int LANGUAGE sql AS $$ SELECT 1 $$;\n",
     None, None),
    ("scripts/check-extension-function-uses.sh", "scripts/ci/extension-uses-baseline.list",
     "# its line out in the same change.\n",
     "# its line out in the same change.\npdb_teeth_nothing_calls\n",
     "a schema-layer function added to the baseline instead of a test",
     "pdb_teeth_nothing_calls is new to the baseline"),
    ("scripts/check-extension-function-uses.sh", "test/sql/plexaridb_dynamic_embed.sql",
     "\nSELECT pdb_refresh_embeddings();\n",
     "\nSELECT 1; -- pdb_refresh_embeddings()\n",
     "a function's only test turned into a comment at the end of a line",
     "pdb_refresh_embeddings has no caller or test"),
    # check-algorithm-role-reads.sh: the sweep's graph-function class is each
    # function's own statement and what it calls -- a comment after a
    # function that reads nothing does not take it in (listing it in the
    # sweep is then a list that is not the class), and a call into the
    # class does
    (RR, "sql/extension/010_sql_functions.sql",
     "END\n$$;\n\nCOMMENT ON FUNCTION pdb_sql_identifier_list(TEXT[]) IS",
     "END\n$$;\n-- unlike the functions above, this one never reads pdb_nodes\n\n"
     "COMMENT ON FUNCTION pdb_sql_identifier_list(TEXT[]) IS",
     None, None),
    (RR, "test/sql/plexaridb_role_reads_sweep.sql",
     "    ('pdb_spectral_gap'),\n    ('pdb_statement_graph_id'),\n",
     "    ('pdb_spectral_gap'),\n    ('pdb_sql_identifier_list'),\n    ('pdb_statement_graph_id'),\n",
     "a function that reads nothing taken into the class by the comment after it",
     "its graph-function list is not the derived class"),
    (RR, "sql/extension/010_sql_functions.sql",
     "    RETURN (SELECT string_agg(quote_ident(t.n), ', ' ORDER BY t.ord)\n",
     "    PERFORM pdb_graph_store_build();\n"
     "    RETURN (SELECT string_agg(quote_ident(t.n), ', ' ORDER BY t.ord)\n",
     "a function that reaches the graph only through a call it makes",
     "its graph-function list is not the derived class"),
    (RR, "sql/extension/010_sql_functions.sql",
     "    RETURN (SELECT string_agg(quote_ident(t.n), ', ' ORDER BY t.ord)\n",
     "    PERFORM E'it\\'s; -- ', (SELECT count(*) FROM pdb_nodes);\n"
     "    RETURN (SELECT string_agg(quote_ident(t.n), ', ' ORDER BY t.ord)\n",
     "a read after an E'' string whose escaped quote is followed by --",
     "its graph-function list is not the derived class"),
    # check-mapped-write-sites.sh: a Cypher write to the graph tables that
    # does not first ask whether the node is a mapped graph's
    ("scripts/check-mapped-write-sites.sh", MU,
     '        reject_mapped_synced_write(entity_id, ctx, "set labels on");\n',
     "        (void) entity_id;\n",
     "a label write with its mapped guard removed",
     "exec_set_labels writes a graph table before it asks"),
    ("scripts/check-mapped-write-sites.sh", MU,
     "\nstatic void\nreject_mapped_synced_write(int64 node_id, CypherExecContext *ctx,\n",
     "\nstatic void\nstray_write(int64 id)\n{\n"
     "    SPI_execute(psprintf(\"UPDATE pdb_nodes SET properties = '{}' WHERE node_id = %ld\", "
     "(long) id), false, 0);\n}\n"
     "\nstatic void\nreject_mapped_synced_write(int64 node_id, CypherExecContext *ctx,\n",
     "a new function with a bare UPDATE pdb_nodes",
     "stray_write writes a graph table and is not classified"),
    ("scripts/check-mapped-write-sites.sh", MU,
     "\nstatic void\nreject_mapped_synced_write(int64 node_id, CypherExecContext *ctx,\n",
     "\nstatic void\nstray_create(void)\n{\n    (void) cypher_node_insert();\n}\n"
     "\nstatic void\nreject_mapped_synced_write(int64 node_id, CypherExecContext *ctx,\n",
     "a new create path through cypher_node_insert",
     "stray_create calls an insert builder and is not in"),
    # check-shared-catalog-callbacks.sh: a cache dropped at every role change
    # in any database
    ("scripts/check-shared-catalog-callbacks.sh", "src/query/cypher/cypher_visibility.c",
     "CacheRegisterSyscacheCallback(AUTHOID, vis_roles_changed, (Datum) 0);\n",
     "CacheRegisterSyscacheCallback(AUTHOID, vis_reset_sys, (Datum) 0);\n",
     "the kept plans dropped at every role change anywhere",
     "vis_reset_sys is called at every change to AUTHOID"),
    # check-bench-records.sh: a docs benchmark table made from a raw run git
    # does not track
    ("scripts/check-bench-records.sh", "docs/src/content/docs/performance/benchmarks.md",
     "<!-- bench-table: hybrid hybrid_sf100_2026-09-16.json -->\n",
     "<!-- bench-table: hybrid results/hybrid_sf100_20260916_234726 -->\n",
     "a table from a gitignored raw run",
     "names the record results/hybrid_sf100_20260916_234726, which git does not track"),
    # check-topology-ddl.sh: a kind of source DDL without its case, and a
    # registration that writes a topology mapping without its anchor
    ("scripts/check-topology-ddl.sh", "test/sql/plexaridb_topology_ddl.sql",
     "-- ddl: unregister\n",
     "-- unregister\n",
     "a DDL case on the list with no case in the test",
     "case unregister has no case in"),
    ("scripts/check-topology-ddl.sh", "sql/extension/012_mapped_graph.sql",
     "    PERFORM _pdb_mapped_anchor_set(v_graph_id, v_parts[1], v_parts[2]);\n\n    SELECT pdb_mapped_graph_sync_nodes(",
     "\n    SELECT pdb_mapped_graph_sync_nodes(",
     "a topology registration that makes no anchor",
     "pdb_mapped_graph_create_topology writes a mapping and makes no anchor"),
    ("scripts/check-topology-ddl.sh", "src/engine/storage/mapped_graph_register.c",
     "SELECT _pdb_mapped_anchor_set($1, $2, $3) ",
     "SELECT NULL::oid ",
     "the C relation registration without the anchor",
     "the C relation registration writes a mapping and makes no anchor"),
    # check-topology-row-security.sh: a relationship row, a store gate or a
    # sync that row security on a topology graph's source does not reach
    ("scripts/check-topology-row-security.sh", TAM,
     "            if (!pdb_tam_edge_row(&scan->judge, sscan->rs_snapshot, slot, scan->cur_owner,\n"
     "                                  r->nbr, r->edge_type, r->edge_id, 0, r->graph_id,\n"
     "                                  r->in_default != 0))\n"
     "                continue;\n",
     "            pdb_tam_fill_slot(slot, scan->cur_owner, r->nbr, r->edge_type,\n"
     "                              r->edge_id, 0, r->graph_id, r->in_default != 0);\n",
     "a sampled relationship row made without judging its ends",
     "pdb_tam_scan_sample_next_tuple makes a relationship row with pdb_tam_fill_slot"),
    ("scripts/check-topology-row-security.sh", TAM,
     "    judged = pdb_external_restricted(gid, label);\n",
     "    judged = false;\n",
     "a node post-step that reads only the values asked for",
     "pdb_tam_node_external does not ask pdb_external_restricted"),
    ("scripts/check-topology-row-security.sh", "src/engine/storage/plexaridb.c",
     "    restricts_by_source = pdb_topology_restricts();\n",
     "    restricts_by_source = false;\n",
     "the store gate blind to a source's policies",
     "pdb_row_security_restricts does not ask pdb_topology_restricts()"),
    ("scripts/check-topology-row-security.sh", "sql/extension/016_mapped_graph_incremental.sql",
     "    v_rel := _pdb_mapped_source_rel(v_m.graph_id, v_m.source_schema, v_m.source_table);\n",
     "    v_rel := v_m.source_schema || '.' || v_m.source_table;\n",
     "a join sync that reads its source as a restricted role",
     "_pdb_mapped_sync_join writes the graph from a source without"),
    ("scripts/check-mapped-source-oid.sh", "sql/extension/016_mapped_graph_incremental.sql",
     "        v_src := v_rel;\n",
     "        v_src := format('%I.%I', v_m.source_schema, v_m.source_table);\n",
     "a join sync that reads its source by the name it was registered under",
     "_pdb_mapped_sync_join formats a relation from names"),
    ("scripts/check-mapped-source-oid.sh", "sql/extension/016_mapped_graph_incremental.sql",
     "                   _pdb_vchange_key_expr(TG_RELID, 'n', v_id_cols))\n        USING v_graph_id, v_schema, v_table;\n",
     "                   _pdb_vchange_key_expr(TG_RELID, 'n', v_id_cols))\n        USING v_graph_id, v_schema, TG_TABLE_NAME;\n",
     "a change logged under the table's current name",
     "_pdb_vchange_stmt_insert_rows logs the table's current name"),
    ("scripts/check-mapped-source-oid.sh", "sql/extension/016_mapped_graph_incremental.sql",
     "    IF NOT _pdb_vchange_source(v_graph_id, v_schema, v_table, TG_RELID) THEN\n        RETURN NULL;\n    END IF;\n    EXECUTE format('WITH ok",
     "    PERFORM _pdb_vchange_source(v_graph_id, v_schema, v_table, TG_RELID);\n    EXECUTE format('WITH ok",
     "a change-log trigger that logs whatever the source check answers",
     "_pdb_vchange_stmt_update_rows logs without heeding _pdb_vchange_source's answer"),
    ("scripts/check-definer-json.sh", "sql/extension/016_mapped_graph_incremental.sql",
     "        RETURN NULL;\n    END IF;\n    EXECUTE format('INSERT",
     "        RETURN NULL;\n    END IF;\n    PERFORM to_jsonb(TG_ARGV);\n    EXECUTE format('INSERT",
     "a definer trigger that converts a value to json",
     "_pdb_vchange_stmt_insert_rows runs as its owner and calls to_jsonb("),
    ("scripts/check-definer-json.sh", "sql/extension/016_mapped_graph_incremental.sql",
     "            WHEN v_type < 16384 THEN",
     "            WHEN true THEN",
     "a key builder that runs to_jsonb on a type another role owns",
     "does not keep to_jsonb to built-in types"),
    ("scripts/check-definer-json.sh", "sql/extension/016_mapped_graph_incremental.sql",
     "        WHILE (SELECT t.typbasetype FROM pg_type t WHERE t.oid = v_type) <> 0 LOOP\n"
     "            v_type := (SELECT t.typbasetype FROM pg_type t WHERE t.oid = v_type);\n"
     "        END LOOP;\n",
     "        v_type := COALESCE(NULLIF((SELECT t.typbasetype FROM pg_type t WHERE t.oid = v_type), 0), v_type);\n",
     "a key builder that stops at the first level of a domain over a domain",
     "through every level of domain"),
    ("scripts/check-topology-in-gate.sh", "scripts/ci/tck-diff.sh",
     '    run_pass ", a topology graph registered" "--topology" 0 || status=1\n',
     "",
     "a TCK run with no topology pass",
     "no TCK pass runs with --topology"),
    ("scripts/check-topology-in-gate.sh", "tck/run_tck.py",
     "        if self.topology:\n",
     "        if False:\n",
     "a runner database set up without the topology graph",
     "_setup_database does not register the topology graph"),
    ("scripts/check-topology-in-gate.sh", "scripts/ci/fastpath-diff.sh",
     "[ $trc -eq 0 ] || { echo \"fastpath-diff: the topology comparison failed (exit $trc)\"; exit 1; }\n",
     "[ $trc -eq 0 ] || echo \"fastpath-diff: the topology comparison failed (exit $trc)\"\n",
     "a differential that goes on past a topology finding",
     "does not run test/fastpath/topology_diff.py"),
    ("scripts/check-topology-row-security.sh", "src/engine/tam/tam_columns.c",
     "        case T_Gather:\n        case T_GatherMerge:\n            return true;",
     "            return true;",
     "a scope proof that stops at a Gather",
     "col_scope_passes does not pass rows through a Gather"),
    ("scripts/check-topology-row-security.sh", "src/engine/tam/tam_columns.c",
     "        if (!(by_content ? col_snap_same(f->snap, snapshot) : f->snap == snapshot) ||",
     "        if (f->snap != snapshot ||",
     "a worker's parallel scan matched to no execution",
     "does not match a parallel scan's restored snapshot"),
    ("scripts/check-topology-row-security.sh", "src/engine/tam/tam_columns.c",
     "    int         scope_before = col_note_leader_scope(queryDesc);\n",
     "    int         scope_before = -1;\n",
     "a leader that keeps its proven graph from its workers",
     "does not hand the leader's proven graph to its workers"),
    ("scripts/check-mapped-refresh-owner.sh", "sql/extension/012_mapped_graph.sql",
     "    PERFORM _pdb_mapped_owner_guard(p_graph_name);\n    IF NOT EXISTS",
     "    IF NOT EXISTS",
     "a refresh body any caller can run as itself",
     "_pdb_mapped_graph_refresh_body: its first statement is not"),
    ("scripts/check-mapped-refresh-owner.sh", "src/engine/csr/csr_janitor.c",
     "        again = pdb_mapped_refresh_isolated(0, NULL);\n",
     "        SPI_connect();\n        SPI_execute(\"SELECT plexaridb.pdb_mapped_refresh_pending()\", false, 0);\n"
     "        SPI_finish();\n        again = false;\n",
     "the janitor refreshing every graph as its own superuser",
     "csr_janitor.c does not refresh through pdb_mapped_refresh_isolated"),
    ("scripts/check-mapped-refresh-owner.sh", "src/engine/storage/mapped_graph_owner.c",
     "    SetUserIdAndSecContext(owner, save_sec | SECURITY_LOCAL_USERID_CHANGE |\n"
     "                           SECURITY_RESTRICTED_OPERATION);\n    owner_switch.active = true;",
     "    SetUserIdAndSecContext(owner, save_sec | SECURITY_LOCAL_USERID_CHANGE);\n"
     "    owner_switch.active = true;",
     "an owner switch outside a security-restricted operation",
     "as_owner_run does not switch to the owner in a security-restricted operation"),
    ("scripts/check-mapped-refresh-owner.sh", "sql/extension/012_mapped_graph.sql",
     "    PERFORM _pdb_mapped_claim_owner(v_graph_id);\n\n    v_label := COALESCE(p_label_expr",
     "\n    v_label := COALESCE(p_label_expr",
     "a registration that claims no owner",
     "pdb_mapped_graph_create does not claim the graph's owner"),
    ("scripts/check-mapped-refresh-owner.sh", "src/engine/storage/mapped_graph_register.c",
     "    graph_id = get_or_create_graph(graph_name);\n    claim_owner(graph_id);\n",
     "    graph_id = get_or_create_graph(graph_name);\n",
     "a C registration that claims no owner",
     "vgraph_create_internal does not claim the graph's owner"),
    ("scripts/check-mapped-refresh-owner.sh", "sql/extension/016_mapped_graph_incremental.sql",
     "        PERFORM _pdb_mapped_as_caller('build');\n",
     "        PERFORM pdb_graph_store_build();\n",
     "a store build run as the graph's owner",
     "builds or analyzes in the owner's switch"),
    ("scripts/check-mapped-refresh-owner.sh", "sql/extension/016_mapped_graph_incremental.sql",
     "BEFORE INSERT OR UPDATE OR DELETE OR TRUNCATE ON pdb_mapped_change_log",
     "BEFORE INSERT ON pdb_mapped_change_log",
     "a change log a granted role can rewrite",
     "no statement guard on every write"),
    ("scripts/check-error-swallow.sh", "src/engine/storage/mapped_graph_owner.c",
     "            if (!cancel)\n                EmitErrorReport();\n",
     "",
     "a worker's per-graph refresh that swallows a graph's error unreported",
     "listed as a worker's job but does not report the error"),
    ("scripts/check-error-swallow.sh", "src/query/cypher/cypher_visibility.c",
     "        if (pdb_error_never_declined(e->sqlerrcode))\n            ReThrowError(e);\n",
     "",
     "a declining catch that swallows a cancel or a serialization failure",
     "declines without re-throwing what pdb_error_never_declined names"),
    ("scripts/check-error-swallow.sh", "src/include/pdb_error_codes.h",
     "           sqlerrcode == ERRCODE_LOCK_NOT_AVAILABLE ||\n",
     "",
     "the decline classifier without the lock timeout",
     "pdb_error_never_declined names"),
    # check-mapped-key-text.sh: one spelling of a mapped graph's key text
    ("scripts/check-mapped-key-text.sh", "sql/extension/012_mapped_graph.sql",
     "    PERFORM _pdb_mapped_key_types_stable(v_oid, p_id_columns);\n"
     "    PERFORM _pdb_mapped_identity_covers(v_oid, p_id_columns);\n",
     "    PERFORM _pdb_mapped_identity_covers(v_oid, p_id_columns);\n",
     "a copy-mode registration without the key-type gate",
     "pdb_mapped_graph_create registers a node mapping without the key-type gate"),
    ("scripts/check-mapped-key-text.sh", "src/engine/storage/mapped_graph_register.c",
     '"SELECT _pdb_mapped_key_types_stable($1, $2), "',
     '"SELECT "',
     "the C registration without the key-type gate",
     "mapped_graph_register.c registers a node mapping without the key-type gate"),
    ("scripts/check-mapped-key-text.sh", "sql/extension/012_mapped_graph.sql",
     "REVOKE EXECUTE ON FUNCTION _pdb_mapped_key_types_stable(OID, TEXT[]) FROM PUBLIC;\n",
     "REVOKE EXECUTE ON FUNCTION _pdb_mapped_key_types_stable(OID, TEXT[]) FROM PUBLIC;\n"
     "CREATE OR REPLACE FUNCTION _pdb_another_writer() RETURNS VOID LANGUAGE sql AS $$\n"
     "    INSERT INTO pdb_mapped_change_log (graph_id, source_schema, source_table, source_pk, op)\n"
     "    VALUES (1, 's', 't', 'k', 'I') $$;\n",
     "a third writer of change-log key text",
     "holds 1 INSERT(s) into pdb_mapped_change_log, and the list of key-text writers says 0"),
    # check-pg-version-branches.sh: no branch below the oldest supported release
    ("scripts/check-pg-version-branches.sh", "src/include/plexaridb.h",
     '#include "fmgr.h"\n',
     '#if PG_VERSION_NUM < 140000\n#define PDB_OLD_SERVER 1\n#endif\n#include "fmgr.h"\n',
     "a branch for a PostgreSQL release below 15",
     "a branch for a PostgreSQL release below 15"),
    # check-error-codes.sh: pdb_error_codes() lists the header's codes
    ("scripts/check-error-codes.sh", "sql/modules/utilities/runtime.sql",
     "        ('PDB.Limit.DegreeCap', 'Limit', 'Limit DegreeCap'),\n",
     "",
     "a header code the catalog does not list",
     "PDB.Limit.DegreeCap is defined in src/include/pdb_error_codes.h"),
    ("scripts/check-error-codes.sh", "src/include/pdb_error_codes.h",
     '#define PDB_ERR_LIMIT_DEGREE            "PDB.Limit.DegreeCap"\n',
     '#define PDB_ERR_LIMIT_DEGREE            "PDB.Limit.DegreeCap"\n'
     '#define PDB_ERR_LIMIT_FANOUT            "PDB.Limit.Fanout"\n',
     "a code added to the header only",
     "PDB.Limit.Fanout is defined in src/include/pdb_error_codes.h"),
    ("scripts/check-error-codes.sh", "sql/modules/utilities/runtime.sql",
     "        ('PDB.Limit.DegreeCap', 'Limit', 'Limit DegreeCap'),\n",
     "        ('PDB.Limit.DegreeCap', 'Type', 'Limit DegreeCap'),\n",
     "a catalog row under the wrong category",
     "gives PDB.Limit.DegreeCap the category Type"),
    ("scripts/check-error-swallow.sh", "enterprise/src/plexaridb_enterprise.c",
     "        if (!jwt_payload_to_jsonb(cstr, payload_decoded_len, &result_datum))\n",
     "        PG_TRY();\n        {\n            result_datum = DirectFunctionCall1(jsonb_in, CStringGetDatum(cstr));\n"
     "        }\n        PG_CATCH();\n        {\n            FlushErrorState();\n        }\n"
     "        PG_END_TRY();\n        if (false)\n",
     "an enterprise function that turns a caught error into NULL",
     "flushes a caught error"),
    ("scripts/check-definer-json.sh", "sql/extension/016_mapped_graph_incremental.sql",
     "_pdb_vchange_key_expr(TG_RELID, 'o', v_id_cols))\n",
     "'(to_jsonb(o) ->> 1)')\n",
     "a delete trigger that builds its key itself",
     "_pdb_vchange_stmt_delete_rows does not build its key through _pdb_vchange_key_expr"),
    ("scripts/check-mapped-source-oid.sh", "src/engine/wal/pdb_wal_apply_worker.c",
     "        \"      ON m.source_oid   = c.relid\"\n",
     "        \"      ON m.source_table = c.tbl\"\n",
     "a decoded change matched to its mapping by name",
     "matched to its mapping by name, not source_oid"),
    ("scripts/check-mapped-source-oid.sh", "src/engine/storage/mapped_graph_register.c",
     "    source_held(graph_id, src_schema, src_table);\n",
     "",
     "a C registration that never rechecks the name it read",
     "vgraph_add_relation_internal does not ask source_held after its last read"),
    ("scripts/check-topology-row-security.sh", "sql/extension/012_mapped_graph.sql",
     "    PERFORM _pdb_mapped_source_whole(v_oids[1]::regclass);\n",
     "",
     "a resolver that reads a source as a restricted role",
     "_pdb_mapped_source_rel does not ask _pdb_mapped_source_whole"),
    ("scripts/check-topology-row-security.sh", TAM,
     "        int32   scope = pdb_tam_columns_scope_graph(snap);\n",
     "        int32   scope = -1;\n",
     "a node post-step that reads every graph's source",
     "pdb_tam_node_external reads a source before it asks"),
    ("scripts/check-topology-row-security.sh", "src/engine/tam/tam_external.c",
     "    if (m->restricts && !ext_keys_readable(m, caller))\n        return;\n",
     "",
     "an existence read that raises for a source no filter has reached",
     "ext_read_rows reads as the caller before it asks"),
    # check-janitor-launcher-locks.sh: the launcher locking a database
    # object, directly or in a helper it reaches
    ("scripts/check-janitor-launcher-locks.sh", "src/engine/csr/csr_janitor.c",
     "    /* No lock on the database here: the janitor takes its own once it has\n"
     "     * connected (see the launcher's comment above). */\n",
     "    LockSharedObjectForSession(DatabaseRelationId, child->dboid, 0, RowExclusiveLock);\n",
     "the launcher holding the database's object lock for a pass",
     "janitor_launcher_start (src/engine/csr/csr_janitor.c) takes a lock on the database object"),
    ("scripts/check-janitor-launcher-locks.sh", "src/engine/csr/csr_janitor.c",
     "    int delay = child->retry_ms;\n",
     "    int delay = child->retry_ms;\n    LOCKTAG tag;\n\n"
     "    SET_LOCKTAG_OBJECT(tag, InvalidOid, DatabaseRelationId, child->dboid, 0);\n"
     "    (void) LockAcquire(&tag, RowExclusiveLock, true, true);\n",
     "a lock tag on the database built in a helper the launcher reaches",
     "janitor_child_back_off (src/engine/csr/csr_janitor.c) takes a lock on the database object"),
    # check-tap-janitor.sh: a TAP test building the store beside the janitor
    ("scripts/check-tap-janitor.sh", "test/tap/t/006_resource_limits.pl",
     "$node->append_conf('postgresql.conf', \"plexaridb.csr_janitor_enabled = off\");\n",
     "",
     "a test that builds the store with the janitor on",
     "006_resource_limits.pl"),
    # check-snapshot-subxip-guard.sh: a snapshot's subxip read with no
    # suboverflowed guard (an overflowed copy keeps subxcnt but no array)
    ("scripts/check-snapshot-subxip-guard.sh", "src/engine/storage/graph_constraints.c",
     "    if (s->subxcnt > 0 && !s->suboverflowed)",
     "    if (s->subxcnt > 0)",
     "the permit cache copying subxip from an overflowed snapshot",
     "graph_constraints.c"),
    ("scripts/check-snapshot-subxip-guard.sh", "src/engine/storage/graph_constraints.c",
     "        (s->subxcnt == 0 || s->suboverflowed ||",
     "        (s->subxcnt == 0 ||",
     "the permit cache comparing subxip of an overflowed snapshot",
     "graph_constraints.c"),
    # check-module-load-keeps-data.sh: a module statement that removes rows
    # each time the modules load
    ("scripts/check-module-load-keeps-data.sh", "sql/modules/utilities/ttl.sql",
     "CREATE TABLE IF NOT EXISTS pdb_ttl_policies (",
     "DROP TABLE IF EXISTS pdb_ttl_policies CASCADE;\nCREATE TABLE IF NOT EXISTS pdb_ttl_policies (",
     "a module dropping its table on every load",
     "DROP TABLE IF EXISTS pdb_ttl_policies CASCADE"),
    ("scripts/check-module-load-keeps-data.sh", "sql/modules/utilities/runtime.sql",
     "CREATE TABLE IF NOT EXISTS pdb_cache_entries (",
     "DELETE FROM pdb_cache_entries WHERE true;\nCREATE TABLE IF NOT EXISTS pdb_cache_entries (",
     "a module emptying its table on every load",
     "DELETE FROM pdb_cache_entries"),
    # check-membership-writers.sh: a write leaving the default graph chosen by
    # a reader's single-graph answer
    (MW, MU, '                    graph_store_debug_pause_delete_row();\n                    initStringInfo(&sql);\n                    if (ctx->graph_id == 1 && pdb_default_graph_alone_for_write()) /* store-gate-check: allow -- the writers\' catalog question */',
     '                    graph_store_debug_pause_delete_row();\n                    initStringInfo(&sql);\n                    if (ctx->graph_id == 1 && pdb_use_junction_fastpath())',
     "the node delete choosing the membership route from the readers' cache",
     "exec_delete writes in_default = false and calls the reader's predicate pdb_use_junction_fastpath"),
    (MW, MU, '                    graph_store_debug_pause_delete_row();\n                    initStringInfo(&sql);\n                    if (ctx->graph_id == 1 && pdb_default_graph_alone_for_write()) /* store-gate-check: allow -- the writers\' catalog question */',
     '                    graph_store_debug_pause_delete_row();\n                    initStringInfo(&sql);\n                    if (ctx->graph_id == 1 && !ann_scope_set(ctx))',
     "the node delete asking a function that returns a reader's answer",
     "calls ann_scope_set, which returns a reader's answer"),
    (MW, MU, '                        if (ctx->graph_id == 1 && pdb_default_graph_alone_for_write()) /* store-gate-check: allow -- the writers\' catalog question */\n                            /* Single-graph catalog: last membership, so the',
     '                        if (ctx->graph_id == 1 && pdb_scope_elidable())\n                            /* Single-graph catalog: last membership, so the',
     "a DETACH DELETE's relationship arm on the algorithms' predicate",
     "calls the reader's predicate pdb_scope_elidable"),
    (MW, MU, '                        SPI_freetuptable(SPI_tuptable);\n                        pdb_departure_settle(pdb_relid("pdb_edges_topology"), entity_id, owner);\n                    }\n                    else',
     '                        SPI_freetuptable(SPI_tuptable);\n                        (void) entity_id;\n                    }\n                    else',
     "a relationship delete that registers its departure and never settles it",
     "and never settles it (pdb_departure_settle with the same arguments)"),
    # check-membership-writers.sh: a delete passing a token it did not take
    (MW, MU, '                    pdb_departure_settle(pdb_relid("pdb_nodes"), entity_id, owner);\n',
     '                    pdb_departure_settle(pdb_relid("pdb_nodes"), entity_id, 0);\n',
     "a Cypher delete settling with a constant token",
     "exec_delete calls pdb_departure_settle with 0, not a token"),
    (MW, "src/engine/storage/plexaridb.c",
     "    uint64      owner = pdb_departure_owner();\n    Datum       args[3];",
     "    uint64      owner = 1;\n    Datum       args[3];",
     "the membership removal sharing one token across every call",
     "pdb_membership_remove calls pdb_departure_register with owner, not a token"),
    (MW, "src/engine/storage/plexaridb.c",
     "    pdb_departure_settle_many(edges_rel, frame.ids, frame.n, frame.owner);\n",
     "    pdb_departure_settle_many(edges_rel, frame.ids, frame.n, 0);\n",
     "the scope trigger's frame settling its batch under a constant token",
     "pdb_edge_scope_settle calls pdb_departure_settle_many with 0, not a token"),
    # check-membership-writers.sh: the guards that keep a confined session
    # from taking a row out of the default graph without its delete
    (MW, "src/engine/storage/plexaridb.c",
     '            if (!isnull && departure_caller_restricted() &&\n                !named_graph_holds(relid, DatumGetInt64(v)))\n                departure_refuse(relid, DatumGetInt64(v));\n',
     '',
     "the bit's UPDATE taken by a restricted session without refusal",
     "pdb_default_graph_departed does not refuse a restricted session's departure"),
    (MW, "src/engine/storage/plexaridb.c",
     '    if (state == 1 && departure_caller_restricted() && !named_graph_holds(relid, id))\n        departure_refuse(relid, id);\n',
     '',
     "a registered departure left in no graph settled without refusal",
     "pdb_departure_settle does not refuse a restricted session's departure"),
    (MW, "src/engine/storage/plexaridb.c",
     "            if (states[j] == -1 && restricted)\n                departure_refuse(relid, todo[j]);\n",
     "", None, None),
    (MW, "src/engine/storage/plexaridb.c",
     "            if (!held[j])\n                departure_refuse(relid, todo[j]);\n",
     "            if (!held[j])\n                (void) 0;\n",
     "a statement's departures left in no graph settled without refusal",
     "pdb_departure_settle_many does not refuse a restricted session's departure"),
    (MW, "sql/extension/002_core_crud.sql",
     '    AFTER DELETE ON pdb_node_graphs\n    REFERENCING OLD TABLE AS guard_old\n    FOR EACH STATEMENT EXECUTE FUNCTION pdb_membership_removal_guard();',
     '    AFTER DELETE ON pdb_node_graphs\n    FOR EACH STATEMENT EXECUTE FUNCTION pdb_membership_removal_guard();',
     "the junction's last-membership guard without its old rows",
     "pdb_node_graphs has no AFTER DELETE statement trigger with its old rows"),
    (MW, "sql/extension/002_core_crud.sql",
     '    BEFORE INSERT ON pdb_edges_topology\n',
     '    AFTER INSERT ON pdb_edges_topology\n',
     "the relationship insert's graph guard run after the row is written",
     "pdb_edges_topology has no BEFORE INSERT row trigger running pdb_graph_write_guard"),
    (MW, "sql/extension/002_core_crud.sql",
     ') RETURNS BIGINT\nSET search_path = plexaridb, pg_catalog, pg_temp\nAS \'MODULE_PATHNAME\', \'pdb_membership_remove\'',
     ') RETURNS BIGINT\nSECURITY DEFINER\nSET search_path = plexaridb, pg_catalog, pg_temp\nAS \'MODULE_PATHNAME\', \'pdb_membership_remove\'',
     "the membership removal run as its owner",
     "_pdb_membership_remove is SECURITY DEFINER"),
    (MW, SCH,
     '    INSERT INTO pdb_edge_scope (edge_id, graph_id)\n    SELECT e.edge_id, ng_from.graph_id\n    FROM new_edges e\n',
     '    UPDATE pdb_edges_topology e SET in_default = e.in_default WHERE false;\n    INSERT INTO pdb_edge_scope (edge_id, graph_id)\n    SELECT e.edge_id, ng_from.graph_id\n    FROM new_edges e\n',
     "the scope rows written after a relationship's bit is turned off",
     "turns a relationship's bit off before it writes the named graphs' scope rows"),
    (MW, SCH,
     "CREATE OR REPLACE FUNCTION _pdb_edge_scope_maintain() RETURNS trigger\nSET search_path",
     "CREATE OR REPLACE FUNCTION _pdb_edge_scope_maintain() RETURNS trigger\nSECURITY DEFINER\nSET search_path",
     "the scope trigger's settling frame run as the owner",
     "_pdb_edge_scope_maintain is SECURITY DEFINER and its C function pdb_edge_scope_settle reaches a departure decision"),
    (MW, "sql/extension/015_multigraph_ops.sql",
     ") RETURNS BOOLEAN\nLANGUAGE plpgsql VOLATILE \nSET search_path = plexaridb, pg_catalog, pg_temp\nAS $$",
     ") RETURNS BOOLEAN\nLANGUAGE plpgsql VOLATILE SECURITY DEFINER\nSET search_path = plexaridb, pg_catalog, pg_temp\nAS $$",
     "a delete function run as its owner around the removal primitive",
     "is SECURITY DEFINER and calls _pdb_membership_remove"),
    (MW, SCH,
     "        SELECT _pdb_scope_flip_register(array_agg(edge_id) FILTER (WHERE NOT in_default))\n          INTO v_registered\n          FROM flipped;",
     "        SELECT count(*) INTO v_registered FROM flipped;",
     "the scope trigger's flip leaving its departures unregistered",
     "without registering its departure in the same statement"),
    (MW, "src/engine/storage/plexaridb.c",
     "    scope_flip_frame = &frame;\n",
     "",
     "the scope trigger's frame never opened, so nothing it registers is settled",
     "which does not open the frame and call pdb_departure_settle"),
    (MW, SCH,
     "        SELECT _pdb_scope_flip_register(array_agg(edge_id) FILTER (WHERE NOT in_default))",
     "        SELECT _pdb_scope_flip_register(array_agg(edge_id) FILTER (WHERE in_default))",
     "the scope trigger's flip registering the rows that stay, not the rows that leave",
     "without registering its departure in the same statement"),
    (MW, "sql/extension/015_multigraph_ops.sql",
     "    p_edge_type  TEXT,\n    p_properties JSONB DEFAULT '{}'::jsonb,\n    p_graph_name TEXT DEFAULT NULL\n) RETURNS BIGINT\nLANGUAGE plpgsql VOLATILE \nSET search_path",
     "    p_edge_type  TEXT,\n    p_properties JSONB DEFAULT '{}'::jsonb,\n    p_graph_name TEXT DEFAULT NULL\n) RETURNS BIGINT\nLANGUAGE plpgsql VOLATILE SECURITY DEFINER\nSET search_path",
     "a relationship writer run as its owner, whose departures the trigger would judge as the owner",
     "pdb_create_edge_in_graph is SECURITY DEFINER and writes a graph table"),
    # check-merge-native-gate.sh: MERGE's own read and lock of a node
    (MG, MU, '        pdb_tenant_active() || pdb_external_graph(1) ||\n        XactReadOnly', '        pdb_external_graph(1) ||\n        XactReadOnly',
     'the native match under a tenant', 'does not refuse on the tenant'),
    (MG, MU, '        !pdb_ctx_default_graph(ctx) || pdb_session_restricted() ||', '        !pdb_ctx_default_graph(ctx) ||',
     'the native match in a restricted session', 'does not refuse on the restricted session'),
    (MG, MU, '        pg_class_aclcheck(relid, user, ACL_UPDATE) != ACLCHECK_OK ||\n        check_enable_rls', '        check_enable_rls',
     'the native lock without UPDATE on the table', 'does not refuse on UPDATE on the table'),
    (MG, MU, 'pg_class_aclcheck(relid, user, ACL_SELECT) != ACLCHECK_OK ||\n        pg_class_aclcheck(relid, user, ACL_UPDATE) != ACLCHECK_OK ||', 'pg_class_aclcheck(relid, user, ACL_SELECT | ACL_UPDATE) != ACLCHECK_OK ||',
     'the two privileges in one mask, which passes on either', 'does not refuse on SELECT on the table'),
    (MG, MU, 'check_enable_rls(relid, InvalidOid, true) != RLS_NONE)', 'check_enable_rls(relid, InvalidOid, true) == RLS_ENABLED)',
     'the native match for an owner or bypass role on a table with policies', 'does not refuse on row security in any form'),
    (MG, MU, 'RelnameGetRelid("pdb_nodes") != relid ||\n', '',
     "the native match on a table the statement's name does not resolve to", 'does not refuse on the table the name resolves to'),
    (MG, MU, 'if (r == WJB_VALUE &&\n                !(v.type == jbvString || v.type == jbvNumeric || v.type == jbvBool))', 'if (r == WJB_VALUE &&\n                v.type == jbvNull)',
     'a list or map in the pattern compared by containment', 'does not refuse on the scalar pattern values'),
    (MG, MU, '        rel->rd_rel->relhasrules ||\n', '',
     'the native match on a table with rules', 'does not require a table without rules'),
    (MG, MU, '        if (!merge_native_row_matches(slot, labels_att, props_att, labels, nlabels, props))\n            continue;\n', '',
     'a node locked before the pattern is checked on it', 'locks a row before the pattern is checked on it'),
    (MG, MU, '                    if (!merge_native_row_matches(lockslot, labels_att, props_att,\n                                                  labels, nlabels, props))\n                        continue;\n', '',
     'the version a lock followed an update to bound unchecked', 'does not check the pattern again'),
    (MG, MU, '    if (!IsolationUsesXactSnapshot())\n        flags |= TUPLE_LOCK_FLAG_FIND_LAST_VERSION;\n', '    flags |= TUPLE_LOCK_FLAG_FIND_LAST_VERSION;\n',
     'a transaction snapshot following an update instead of failing', 'does not lock as FOR UPDATE does'),
    (MG, MU, '    if (!merge_match_native_ok(props, ctx, &relid))\n        return false;\n\n    rel = table_open(relid, RowShareLock);', '    relid = pdb_relid("pdb_nodes");\n    rel = table_open(relid, RowShareLock);',
     'the native match without its gate', 'does not return false when merge_match_native_ok does'),
    (MG, MU, 'static bool\nmerge_fold_permitted(', 'static void\nmerge_teeth_lock(Relation rel, ItemPointer tid, TupleTableSlot *slot, TM_FailureData *f)\n{\n    table_tuple_lock(rel, tid, GetActiveSnapshot(), slot, 0, LockTupleExclusive, LockWaitBlock, 0, f);\n}\n\nstatic bool\nmerge_fold_permitted(',
     'a row lock taken by another function', 'merge_teeth_lock calls table_tuple_lock'),
    # check-store-row-security.sh: the readers under a visibility object
    (SRS, TRV, '    if (cypher_exec_scope_active(ctx) && native_filter(ctx) != NULL &&\n        !(exp->limit_hint',
     '    if (cypher_exec_scope_active(ctx) && native_filter(ctx) == NULL &&\n        !(exp->limit_hint',
     'the fused scan and hop asking for the store filter to serve, not to decline', 'other than declining'),
    (SRS, VISC, '    if (visible)\n        vis_admitted++;\n', '    vis_admitted++;\n',
     'a tally of judged nodes, hidden ones included', 'counts a node the filters hid'),
    (SRS, TRV, '        if (st->vis == NULL && --st->scans_left < 0)', '        if (--st->scans_left < 0)',
     'the chain charging its budget before the judgement', 'charges its scan budget for an entry before it is judged'),
    (SRS, TRV, '        if (meet_k > 0 || is_closure)\n            return false;\n    }\n    else\n        cypher_scope_assert_declined(ctx);',
     '        if (is_closure)\n            return false;\n    }\n    else\n        cypher_scope_assert_declined(ctx);',
     'the chain split at a meet under a visibility object', 'serves a meet split or a closure under a visibility object'),
    (SRS, TRV, '        if (nc_vis != NULL)\n            go_forward = (hash_get_num_entries(src_id_hash) < (long) nseeds);\n        else\n        {',
     '        {',
     "a restricted caller's direction priced from the store's fan-out", "prices a restricted caller's direction from the store's fan-out"),
    (SRS, TRV, '            if (st.vis != NULL &&\n                !cypher_visibility_node(st.vis, st.vis_view, seeds[p]))\n                continue;\n            st.seed = seeds[p];\n            native_chain_dfs(&st, 1, seeds[p], seed_idx ? seed_idx[p] : -1);\n        }\n        if (st.vis_view != NULL)\n        {\n            graph_store_delta_view_close(st.vis_view);\n            st.vis_view = NULL;\n        }\n    }\n    else if (meet_k > 0)',
     '            st.seed = seeds[p];\n            native_chain_dfs(&st, 1, seeds[p], seed_idx ? seed_idx[p] : -1);\n        }\n        if (st.vis_view != NULL)\n        {\n            graph_store_delta_view_close(st.vis_view);\n            st.vis_view = NULL;\n        }\n    }\n    else if (meet_k > 0)',
     'a terminal walked back from unjudged', 'walks from a seed it has not judged'),
    (SRS, TRV, '    if (pg_class_aclcheck(epoch_rel, GetUserId(), ACL_SELECT) != ACLCHECK_OK)\n', '    if (false)\n',
     "the chain's epoch read as a caller the grant withholds it from", 'reads the epoch as a caller that may not'),
    (SRS, TRV, '                            dfs_vis == NULL &&\n                            (tids_base', '                            (tids_base',
     "a restricted caller's path relationships fetched by TID", "fetches a restricted caller's path relationships by TID"),
    (SRS, TRV, ' ||\n                                    strnlen(etype_str, 64) >= 63)', ')',
     "an untyped hop's relationship named by a name that may be cut", "names an untyped hop's relationship by a name it has not checked"),
    (SRS, GS, '    if (vis == NULL)\n        gs_refuse_under_row_security();\n    gs_reject_if_dropped();\n    gs_refresh_if_stale();\n    if (vis == NULL)\n        return false;\n',
     '    gs_reject_if_dropped();\n    gs_refresh_if_stale();\n    if (vis == NULL)\n        return false;\n',
     'a filtered reader with no refusal', 'graph_store_raw_neighbors_filtered: does not raise the shared refusal'),
    (SRS, TRV, 'static inline bool\nlw_edge_hidden(', 'static bool\nteeth_run(struct GsVisibility *v, int64 **a, int16 **b, int64 **c, int8 **d, int32 *n, int64 *o)\n{\n    return graph_store_run_at_filtered(v, 0, a, b, c, d, n, o);\n}\n\nstatic inline bool\nlw_edge_hidden(',
     'another function reading under a visibility object', 'teeth_run calls graph_store_run_at_filtered'),
    (SRS, VISC, '"EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = pdb_edges_topology.from_node) "', '"EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = from_node) "',
     "an edge rule the generator does not write", 'vis_rule_endpoints is not a rule pdb_enable_rls writes'),
    (SRS, TRV, '            ? cypher_visibility_store_ready(gai_vis)\n', '            ? graph_store_ready_filtered(gai_vis)\n',
     'a tier asking the store for itself, apart from the statement', 'asks graph_store_ready_filtered'),
    (SRS, VISC, '        InSecurityRestrictedOperation() ||\n        GetSessionUserId() != GetAuthenticatedUserId())', '        InSecurityRestrictedOperation())',
     'a build that serves a changed session user', 'does not decline on GetSessionUserId() != GetAuthenticatedUserId()'),
    (SRS, VISC, '    if (IsParallelWorker() || InLocalUserIdChange() ||\n', '    if (IsParallelWorker() ||\n',
     'a build that serves a frame running as another user', 'does not decline on InLocalUserIdChange()'),
    (SRS, VISC, '    Oid         user = GetUserId();\n    Oid         nodes_id', '    Oid         user = GetOuterUserId();\n    Oid         nodes_id',
     'a build judged for the outer user', 'reads an identity other than the current user'),
    (SRS, VISC, '    if (IsParallelWorker() || InLocalUserIdChange() ||\n', '    if (InLocalUserIdChange() ||\n',
     'a build that serves a parallel worker', 'does not decline on IsParallelWorker()'),
    (SRS, VISC, '        InSecurityRestrictedOperation() ||\n        GetSessionUserId()', '        GetSessionUserId()',
     'a build that serves a restricted operation', 'does not decline on InSecurityRestrictedOperation()'),
    (SRS, VISC, '            check_enable_rls(types_id, InvalidOid, true) != RLS_NONE)', '            false)',
     'a build that reads the type registry past its row security', 'does not decline on row security over pdb_edge_types'),
    (SRS, VISC, '    if (vis_edges.valid && vis_edges.user == user)', '    if (vis_edges.valid)',
     "one role's verdict on the relationship rules given to the next", "the relationship rules' verdict is reused for another user"),
    (SRS, VISC, '    if (vis->user != GetUserId())\n        ereport(ERROR,\n                (errcode(ERRCODE_INTERNAL_ERROR),',
     '    if (false)\n        ereport(ERROR,\n                (errcode(ERRCODE_INTERNAL_ERROR),',
     'a visibility object used by another user', 'vis_check_user does not refuse another user'),
    (SRS, VISC, '        if (OidIsValid(typ) && typ != RECORDOID)\n        {\n            Param  *p = makeNode(Param);\n',
     '        if (OidIsValid(typ) && typ != RECORDOID && contain_var_clause(node))\n            return (Node *) evaluate_expr((Expr *) node, typ, exprTypmod(node), exprCollation(node));\n        if (OidIsValid(typ) && typ != RECORDOID)\n        {\n            Param  *p = makeNode(Param);\n',
     'a policy part folded when the filter is built', 'vis_fold_mutator evaluates a part when the filter is built'),
    (SRS, VISC, '    if (IsInParallelMode())\n        return NULL;            /* no subtransaction there */\n',
     '    if (IsInParallelMode())\n        ran = vis_sublink_run(s, typ, &dest);\n',
     "a policy's sub-select run unguarded", "a policy's sub-select runs outside a subtransaction"),
    (SRS, VISC, '/* The value of a part, evaluated the first time a row asks for it. */\n',
     '/* The value of a part, evaluated the first time a row asks for it. */\nstatic Datum\nvis_teeth_eval(ExprState *st, ExprContext *ec, bool *n)\n{\n    return ExecEvalExpr(st, ec, n);\n}\n\n',
     'a part evaluated by another function', 'a part is evaluated outside vis_part_fetch'),
    # check-store-row-security.sh: counts and algorithms under row security
    (SRS, "src/query/cypher/cypher_exec_agg.c", '            cypher_visibility_label(vis, scan->label, &visible) &&\n', '',
     'a count under row security served without the verdict on its label', 'serves a count under row security without'),
    (SRS, GS, '    return gs.loaded_build_time < snapshot_floor;\n}', '    return true;\n}',
     'a tally licence without the snapshot floor', 'does not hold gs.loaded_build_time < snapshot_floor'),
    (SRS, VISC, '    if (!vis->policies_only && vis->ctx->scope_tenant)\n        return false;\n', '',
     'a label verdict for a tenant scope, which reads the properties', 'cypher_visibility_label does not hold if (!vis->policies_only && vis->ctx->scope_tenant)'),
    (SRS, VISC, '    if (IsA(node, Var))\n        return true;            /* a column read where no operator vouches */',
     '    if (IsA(node, Var))\n        return false;',
     'a labels-only walker that admits any column', 'admits a column read no operator vouches for'),
    (SRS, GS, '            m->type_ok[t] = cypher_visibility_edge_type(m->vis, (int16) t) ? 1 : 2;', '            m->type_ok[t] = 1;',
     'the algorithms under row security admitting every relationship type', 'gs_masks_resolve_types: does not hold'),
    (SRS, GS, '        m->type_ok[t] = cypher_visibility_edge_type(m->vis, t) ? 1 : 2;\n    return m->type_ok[t] == 1;',
     '        m->type_ok[t] = 1;\n    return m->type_ok[t] == 1;',
     'a slot admitted without its type\'s verdict', 'gs_masks_slot: does not hold'),
    (SRS, GS, '        if (t > 0 && t < gs.header->node_type_count && gs.node_type_clean[t])\n',
     '        if (t > 0 && t < gs.header->node_type_count)\n',
     "PageRank giving a type's verdict to the nodes of a type that is not clean", 'does not hold if (t > 0 && t < gs.header->node_type_count && gs.node_type_clean[t])'),
    (SRS, GS, '                type_verdict[t] = !cypher_visibility_label(vis, name, &visible) ? 3\n',
     '                type_verdict[t] = !(visible = true) ? 3\n',
     "PageRank admitting a type without the object's verdict", 'does not hold type_verdict[t] = !cypher_visibility_label(vis, name, &visible) ? 3'),
    (SRS, GS, '                    (gs.neighbor_types[j] < 0 || m->type_ok[gs.neighbor_types[j]] != 1))',
     '                    false)',
     "PageRank under row security following a withheld relationship type", 'gs_pagerank_gds: does not hold'),
    # the node groups: the walker's one key, the groups' own licence, every
    # group judged by the object, and the section's readers
    (SRS, VISC, '    return strcmp(TextDatumGetCString(c->constvalue), VIS_GROUP_KEY) == 0;',
     '    return true;',
     'a group walker that vouches for any key of the properties', 'vis_group_key_read does not hold strcmp'),
    (SRS, VISC, '    if (vis->quals_expr != NULL && vis_labels_only_walker(vis->quals_expr, &r))\n        return false;\n    if (IsInParallelMode())\n        return false;           /* no subtransaction there */\n    return vis_judge_built_rows(vis, vis_fill_group,',
     '    if (IsInParallelMode())\n        return false;           /* no subtransaction there */\n    return vis_judge_built_rows(vis, vis_fill_group,',
     "a group's verdict given without the walker's proof", 'cypher_visibility_groups does not hold if (vis->quals_expr'),
    (SRS, GS, '        s->count == s->edge_count;', '        true;',
     "the groups' licence blind to another transaction's node write", 'graph_store_node_groups_ready: does not hold s->last_build_time'),
    (SRS, GS, '    if (gs_staged_count != gs_staged_edge_count)\n        return false;               /* this transaction\'s own node write */\n', '',
     "the groups' licence blind to this transaction's node write", 'graph_store_node_groups_ready: does not hold if (gs_staged_count'),
    (SRS, GS, '    if (g < 0 || g >= gs.node_group_count)\n        ereport(ERROR,', '    if (g < 0)\n        ereport(ERROR,',
     "a node's group id read past the section's groups", 'graph_store_node_group_of: answers for a group id'),
    (SRS, GS, '"tenant_id", 9, &vbuf);\n\n            if (v != NULL)\n            {\n                Jsonb      *tv',
     '"owner_id", 8, &vbuf);\n\n            if (v != NULL)\n            {\n                Jsonb      *tv',
     'groups keyed by a property the walker does not vouch for', 'gs_build_node_groups keys its groups by'),
    (SRS, GS, '        if (!has)\n            continue;\n        reached[nk] = g;', '        reached[nk] = g;',
     'a count judging groups it does not reach', 'graph_store_node_groups_count_filtered: does not hold if (!has)'),
    (SRS, GS, '                group_verdict[g] = visible[g] ? 1 : 2;', '                group_verdict[g] = 1;',
     "the masks admitting a group without the object's verdict", 'gs_visibility_masks: does not hold if (cypher_visibility_groups'),
    (SRS, GS, '    if (!gs.loaded || gs.header == NULL || gs.seg_count > 0 ||\n        gs.loaded_build_time != built)', '    if (!gs.loaded || gs.header == NULL || gs.seg_count > 0)',
     'PageRank reading a base the groups\' licence mapped under it', 'gs.seg_count > 0 || gs.loaded_build_time != built'),
    (SRS, GS, '/* The node-groups section\'s groups (0 without one). */\n',
     '/* The node-groups section\'s groups (0 without one). */\nstatic bool\nteeth_group(struct GsVisibility *v)\n{\n    bool        b;\n    int32       g = 0;\n\n    return cypher_visibility_groups(v, &g, 1, &b) && b;\n}\n\n',
     'another function judging a node group', 'teeth_group calls cypher_visibility_groups: not a listed reader'),
    (SRS, GS, '        if (m.key_off < (int64) keys_off || m.key_off > bytes ||\n            (int64) m.labels_len > bytes - m.key_off ||',
     '        if (m.key_off < (int64) keys_off ||\n            (int64) m.labels_len > bytes - m.key_off ||',
     'a group key offset read past the section', 'gs_node_groups_invalid does not bound m.key_off > bytes'),
    (SRS, GS, '        if (m.count > (int64) node_count - total)\n', '        if (false)\n',
     "group counts summed past the base's nodes", 'gs_node_groups_invalid does not bound if (m.count > (int64) node_count - total)'),
    (SRS, VISC, '            MemoryContextReset(rowcxt);\n', '',
     "every group's row kept until the call ends", 'vis_judge_built_rows holds every row'),
    (SRS, GS, '    if (gs.loaded_build_time != built)\n        ok = false;\n', '',
     'a count by group from a base mapped under it', 'does not hold if (gs.loaded_build_time != built) ok = false;'),
    (SRS, "src/query/cypher/cypher_exec_agg.c", '            graph_store_node_groups_count_filtered(vis, scan->label, &cnt))',
     '            graph_store_node_groups_ready(vis))',
     'a count by group outside the groups\' count', 'counts by group without the object'),
    ("scripts/check-store-snapshot-gate.sh", "src/engine/storage/graph_analytics.c",
     '    if (!(graph_store_ensure_loaded() && graph_store_answers_snapshot()))\n', '    if (!graph_store_ensure_loaded())\n',
     'the filtered PageRank loading the store without asking its snapshot', 'gates a store path without'),
    # check-store-tid-resolution.sh: a base address resolves under a segment
    ("scripts/check-store-tid-resolution.sh", GS,
     '    if (global_index < 0 || global_index >= gs.header->total_neighbors)\n        return -1;\n\n    /* offsets[i] <= global_index',
     '    if (gs.seg_count > 0)\n        return -1;\n    if (global_index < 0 || global_index >= gs.header->total_neighbors)\n        return -1;\n\n    /* offsets[i] <= global_index',
     'the base position lookup refusing under a segment', 'graph_store_run_containing reads segment state'),
    ("scripts/check-store-tid-resolution.sh", GS,
     '    if (gs.neighbor_edge_ids == NULL && gs.seg_count > 0)\n        return false;\n', '',
     'a base address without an edge id resolved under a segment', 'does not refuse a base without edge ids'),
    # check-store-row-security.sh: the overlay under a visibility object
    (SRS, GS, '    if (RecoveryInProgress())\n        return false;\n    if (!gs_ensure_mapped() || !gs.loaded)\n        return false;\n    if (gs.loaded_graph_id != get_current_graph_id())',
     '    if (!gs_ensure_mapped() || !gs.loaded)\n        return false;\n    if (gs.loaded_graph_id != get_current_graph_id())',
     'the filtered gate serving a standby', 'graph_store_ready_filtered: does not hold if (RecoveryInProgress())'),
    (SRS, GS, '    return gs_et.valid && !gs_et.over_cap && !gs_et.unknown_type &&\n        (!gs_et.has_props || !gs_et.props_unexempt);',
     '    return gs_et.valid && !gs_et.over_cap && !gs_et.unknown_type;',
     'the filtered overlay beside a pending property version of a base relationship', 'gs_filtered_overlay_ready: does not hold'),
    (SRS, GS, '    return gs_et.valid && !gs_et.over_cap && !gs_et.unknown_type &&\n        (!gs_et.has_props || !gs_et.props_unexempt);',
     '    return gs_et.valid && !gs_et.over_cap && !gs_et.unknown_type &&\n        !gs_et.props_unexempt;',
     'the filtered overlay asking the exemption flag alone', 'gs_filtered_overlay_ready: does not hold'),
    (SRS, GS, '        if (e->op == DELTA_OP_DEL && e->xid == p->xid)\n',
     '        if (e->op == DELTA_OP_DEL)\n',
     'a tombstone exempted beside another writer\'s delete', 'gs_et_shared_tombstone_exempt: does not hold'),
    (SRS, GS, '        if (gs_staged[ps[q]].op == DELTA_OP_DEL && gs_staged[ps[q]].cid == p->cid)\n',
     '        if (gs_staged[ps[q]].op == DELTA_OP_DEL)\n',
     'a staged tombstone exempted beside a delete of another command', 'gs_et_staged_tombstone_exempt: does not hold'),
    (SRS, GS, '            del = true;\n    }\n    return del && !gs_et_edge_add_pending(ix, p->edge_id);',
     '            del = true;\n    }\n    return del;',
     'a tombstone exempted while an add of its edge id is pending', 'gs_et_shared_tombstone_exempt: does not hold'),
    (SRS, GS, '    if (ps)\n        pfree(ps);\n    return del && !gs_et_edge_add_pending(ix, p->edge_id);',
     '    if (ps)\n        pfree(ps);\n    return del;',
     'a staged tombstone exempted while an add of its edge id is pending', 'gs_et_staged_tombstone_exempt: does not hold'),
    (SRS, GS, '        else if (e->op == DELTA_OP_ADD && e->edge_id != 0 &&\n                 graph_store_edge_index_lookup(e->edge_id, &bpos))\n            return true;\n', '',
     'a staged add of an edge id the base holds not counted', 'gs_et_staged_unexempt: does not hold'),
    (SRS, GS, '            if (ix->ents[pos].e.op == DELTA_OP_ADD)\n                return true;\n', '',
     'the pending-add test blind to the shared delta', 'gs_et_edge_add_pending: does not hold'),
    (SRS, GS, '    for (i = Max(from_ents, 0); i < ix->count; i++)\n        if (ix->ents[i].e.op == DELTA_OP_ADD && ix->ents[i].e.edge_id != 0 &&\n            graph_store_edge_index_lookup(ix->ents[i].e.edge_id, &bpos))\n            return true;\n', '',
     'an add of an edge id the base holds not counted', 'gs_et_shared_unexempt: does not hold'),
    (SRS, GS, '            if (graph_store_edge_index_lookup(ix->seg_props_eids[i], &bpos))\n                return true;',
     '            if (graph_store_edge_index_lookup(ix->seg_props_eids[i], &bpos) && false)\n                return true;',
     'a folded property version exempted', 'gs_et_shared_unexempt: does not hold'),
    (SRS, GS, '    gs_et.props_unexempt = gs_et_shared_unexempt(v->ix, 0, 0, true) ||\n                           gs_et_staged_unexempt(v->ix, 0);',
     '    gs_et.props_unexempt = gs_et_shared_unexempt(v->ix, 0, 0, false) ||\n                           gs_et_staged_unexempt(v->ix, 0);',
     'the rebuild skipping the folded versions', 'gs_etouched_refresh: does not compute props_unexempt'),
    (SRS, GS, '    gs_et.props_unexempt = gs_et_shared_unexempt(v->ix, 0, 0, true) ||\n                           gs_et_staged_unexempt(v->ix, 0);',
     '    gs_et.props_unexempt = gs_et_shared_unexempt(v->ix, 0, 0, true);',
     'the rebuild skipping the staging', 'gs_etouched_refresh: does not compute props_unexempt'),
    (SRS, GS, '        gs_et.has_props = false;\n        gs_et.props_unexempt = false;\n', '        gs_et.has_props = false;\n',
     'the flag outliving an emptied delta', 'gs_etouched_refresh: does not compute props_unexempt'),
    (SRS, GS, 'gs_et_shared_unexempt(ix, gs_et.ix_count, gs_et.ix_props, false);',
     'gs_et_shared_unexempt(ix, ix->count, ix->props_count, false);',
     'the shared extension reading past the new entries', 'gs_etouched_extend: does not compute props_unexempt'),
    (SRS, GS, 'gs_et.props_unexempt = gs_et_staged_unexempt(ix, gs_et.staged);',
     'gs_et.props_unexempt = gs_et_staged_unexempt(ix, gs_staged_count);',
     'the staged extension reading past the new entries', 'gs_etouched_extend_staged: does not compute props_unexempt'),
    (SRS, GS, '    gs_etouched_refresh();\n    return !gs_et.over_cap && !gs_et.unknown_type;\n}',
     '    gs_etouched_refresh();\n    return !gs_et.over_cap && !gs_et.unknown_type && !gs_et.props_unexempt;\n}',
     'the unrestricted overlay reading the filtered gate\'s flag', 'gs_etouched_use: reads a property-version flag'),
    (SRS, GS, '    if (gs_read_scope()->mode != GS_SCOPE_ALL)\n        return false;\n    gs_etouched_refresh();\n    return !gs_et.over_cap',
     '    gs_etouched_refresh();\n    return !gs_et.over_cap',
     'the unrestricted overlay under a read scope', 'gs_etouched_use: does not hold its read-scope test'),
    (SRS, GS, '    if (gs_et.over_cap || gs_et.has_props)\n        return false;\n    gs_et_fold_recent();',
     '    if (gs_et.over_cap || (gs_et.has_props && gs_et.props_unexempt))\n        return false;\n    gs_et_fold_recent();',
     'the native loaders taking the exemption', 'graph_store_edge_touched_indices: does not hold'),
    (SRS, GS, '    if (!gs_et.valid || gs_et.over_cap)\n        return true;\n    return idx >= 0 ? gs_etouched_has_idx(idx)',
     '    if (!gs_et.valid || gs_et.over_cap)\n        return false;\n    return idx >= 0 ? gs_etouched_has_idx(idx)',
     'a filtered read taking base runs once the touched set is past its cap', 'gs_filtered_touched: does not hold'),
    (SRS, GS, '            if (e->op == DELTA_OP_PROPS)\n                return false;\n', '',
     'the segment merge beside a relationship property version', 'gs_filtered_segments_ready: does not hold'),
    (SRS, GS, '        if (edges_pending || !gs_filtered_segments_ready())\n            return false;\n        *mode = GS_FILTERED_SEGMENTS;',
     '        *mode = GS_FILTERED_SEGMENTS;',
     'the filtered gate admitting segments beside pending relationship entries', 'graph_store_ready_filtered: does not hold'),
    (SRS, GS, '    if (mode == GS_FILTERED_OVERLAY && gs_filtered_touched(node_id, -1))\n',
     '    if (mode == GS_FILTERED_OVERLAY)\n',
     'a filtered reader merging a run outside the touched test', 'merges a run with graph_store_view_run_copy outside its mode'),
    (SRS, GS, '    if (!gs.loaded || (gs.seg_count > 0) != (mode == GS_FILTERED_SEGMENTS))\n        ereport(ERROR,\n                (errcode(ERRCODE_T_R_SERIALIZATION_FAILURE),\n                 errmsg("the graph store changed under a filtered read"),\n                 errhint("Run the statement again.")));\n\n    /* a node a pending',
     '    if (!gs.loaded)\n        ereport(ERROR,\n                (errcode(ERRCODE_T_R_SERIALIZATION_FAILURE),\n                 errmsg("the graph store changed under a filtered read"),\n                 errhint("Run the statement again.")));\n\n    /* a node a pending',
     'a filtered reader blind to segments that came or went under the statement', 'graph_store_raw_neighbors_filtered: does not raise when the base is gone'),
    (SRS, "src/engine/storage/graph_analytics.c", '    if (!cypher_visibility_store_base_alone(vis))\n        return false;\n    m = gs_visibility_masks(vis);',
     '    m = gs_visibility_masks(vis);',
     'the algorithms under row security over a store with pending relationship entries', 'without asking that the base'),
    (SRS, VISC, '    return cypher_visibility_store_ready(vis) &&\n        vis->store_mode == GS_FILTERED_BASE;',
     '    return cypher_visibility_store_ready(vis);',
     'a base-alone test that admits an overlaid store', 'cypher_visibility_store_base_alone admits'),
    (SRS, "src/engine/storage/graph_analytics.c", '(get_all_nodes, sql_directed_adjacency) */\n    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};',
     '(get_all_nodes, sql_directed_adjacency) */\n    static const char *const reads[] = {"pdb_nodes"};',
     'PageRank under row security without SELECT on a relation its SQL form reads', 'checks SELECT on'),
    ("scripts/check-store-snapshot-gate.sh", "src/engine/storage/graph_analytics.c",
     '    TriTypedMasked tm = {edge_type, -1};\n',
     '    TriTypedMasked tm = {edge_type, -1};\n    (void) tri_typed_masked_run(NULL, &tm);\n',
     'a masked runner called outside the row-security gate', 'named outside algo_under_row_security'),
    (SRS, "src/engine/storage/graph_analytics.c", 'static bool\npagerank_under_row_security(',
     'static bool\nteeth_pagerank(struct GsVisibility *v, int64 **i, double **s, int32 *n)\n{\n    return graph_store_pagerank_filtered(v, 0.85, 20, 0.0001, i, s, n);\n}\n\nstatic bool\npagerank_under_row_security(',
     'another function running PageRank under a visibility object', 'teeth_pagerank calls graph_store_pagerank_filtered'),
    (AR, "src/engine/algorithms/apoc/apoc_coll.c",
     "     * raises an ordinary error at the stack limit instead of crashing. */\n    check_stack_depth();\n",
     "     * raises an ordinary error at the stack limit instead of crashing. */\n",
     "an algorithm recursion with its depth check removed",
     "flatten_array recurses with no check_stack_depth()"),
    (AR, "src/query/cypher/cypher_query.c",
     "     * error at the stack limit instead of crashing the backend.\n     */\n    check_stack_depth();\n\n    if (node == NULL)",
     "     * error at the stack limit instead of crashing the backend.\n     */\n\n    if (node == NULL)",
     "a statement fingerprint walk with its depth check removed",
     "fp_node (cypher_query.c"),
    (AR, "src/query/cypher/cypher_planner.c",
     "is_trivially_true(CypherAstNode *expr)\n{\n    check_stack_depth();\n    CHECK_FOR_INTERRUPTS();\n\n",
     "is_trivially_true(CypherAstNode *expr)\n{\n    CHECK_FOR_INTERRUPTS();\n\n",
     "a planner walk over a WHERE with its depth check removed",
     "is_trivially_true recurses with no check_stack_depth()"),
    (AR, "src/query/cypher/cypher_analyze.c",
     "cypher_ast_expr_children(CypherAstNode *expr, CypherAstExprChildFn fn, void *arg)\n{\n    check_stack_depth();\n    CHECK_FOR_INTERRUPTS();\n\n",
     "cypher_ast_expr_children(CypherAstNode *expr, CypherAstExprChildFn fn, void *arg)\n{\n    CHECK_FOR_INTERRUPTS();\n\n",
     "the child visitor that walkers hand themselves to as its callback, its depth check removed",
     "cypher_ast_expr_children (cypher_analyze.c"),
    (AR, "src/query/cypher/cypher_exec_agg.c",
     "    JsonbIteratorToken tok;\n\n    check_stack_depth();\n\n    if (JsonContainerIsObject(c) && agg_canon_entity(out, c))",
     "    JsonbIteratorToken tok;\n\n    if (JsonContainerIsObject(c) && agg_canon_entity(out, c))",
     "two functions that call each other, neither checking the depth",
     "agg_canon_container (cypher_exec_agg.c"),
    (AR, "src/query/cypher/cypher_exec_agg.c",
     "conjunct_in(CypherAstNode *e, CypherAstNode *within)\n{\n    check_stack_depth();\n\n",
     "conjunct_in(CypherAstNode *e, CypherAstNode *within)\n{\n    if (e == NULL)\n        return conjunct_in(within, NULL);\n    check_stack_depth();\n\n",
     "a walk that recurses before its depth check",
     "conjunct_in recurses with no check_stack_depth() before its first recursive call"),
    (AR, "src/engine/algorithms/structure/directed_adjacency.c",
     "        if ((i & 0xFFFF) == 0)\n            CHECK_FOR_INTERRUPTS();\n",
     "        if ((i & 0xFFFF) == 0)\n            CHECK_FOR_INTERRUPTS();\n        pdb_adjacency_load(adj, mode, ids, id_count);\n",
     "a recursion inside the loop over its own SPI result",
     "pdb_adjacency_load calls itself inside a loop over an SPI result"),
    (APN, "src/engine/algorithms/optimization/k_core.c",
     "    /* the SQL path: the graph read once, every list from memory */\n",
     "    /* the SQL path: the graph read once, every list from memory */\n"
     "    appendStringInfo(&q, \"WHERE e.from_node = \" INT64_FORMAT, node_id);\n",
     "a neighbour read built per node again",
     "get_neighbors builds a query keyed on one node id"),
    (APN, "src/engine/storage/graph_analytics.c",
     "        /* the queue holds every node this source reached: reset only those */\n"
     "        for (i = 0; i < qtail; i++)\n            dist[queue[i]] = -1;\n",
     "        /* the queue holds every node this source reached: reset only those */\n"
     "        for (i = 0; i < qtail; i++)\n            dist[queue[i]] = -1;\n"
     "        (void) SPI_execute_with_args(\"SELECT e.to_node FROM pdb_edges e WHERE e.from_node = $1\",\n"
     "                                     1, NULL, NULL, NULL, true, 0);\n",
     "a storage algorithm's keyed read planned on every call",
     "compute_closeness_directed builds a query keyed on one node id"),
    # check-regress-worker-errors.sh: an error only a parallel worker raises,
    # expected from a bare statement
    ("scripts/check-regress-worker-errors.sh", "test/expected/plexaridb_graph_store.out",
     "NOTICE:  c_admitted hint: SET max_parallel_workers_per_gather = 0 for this query.\n",
     "NOTICE:  c_admitted hint: SET max_parallel_workers_per_gather = 0 for this query.\n"
     "CONTEXT:  parallel worker\n",
     "an expected error raised in a parallel worker",
     "holds an error raised in a parallel worker"),
    # check-bolt-switches.sh: an on/off setting read by one spelling of "on"
    ("scripts/check-bolt-switches.sh", "bolt/src/config.rs",
     '    let require_tls = g.switch("require-tls")?;\n',
     '    let require_tls = g.flag("require-tls")\n'
     '        || g.env.get("BOLT_REQUIRE_TLS").is_some_and(|v| v == "1");\n',
     "an on/off variable compared with one spelling",
     "--require-tls (BOLT_REQUIRE_TLS) is not read by g.switch"),
    ("scripts/check-bolt-switches.sh", "bolt/src/config.rs",
     "            _ => Err(ConfigError::Invalid(format!(\n"
     "                \"{var} (--{long}): '{}' is not 1 or 0",
     "            _ => Ok(false), _ if false => Err(ConfigError::Other(format!(\n"
     "                \"{var} (--{long}): '{}' is not 1 or 0",
     "the switch reader taking an unknown value as off",
     "Given::switch does not refuse a value it does not understand"),
    # check-bench-headline.sh: a README figure the record does not hold
    ("scripts/check-bench-headline.sh", "README.md",
     "| Bolt | 3.30× |", "| Bolt | 3.03× |",
     "a benchmark figure typed differently from the record",
     "Bolt geomean: the record says 3.30"),
    # check-version.sh: the release named in one place and not another
    ("scripts/check-version.sh", "bolt/Cargo.toml",
     f"version = \"{VER}\"\n",
     f"version = \"{OTHER_VER}\"\n",
     "the Bolt server's crate naming another release",
     f"bolt/Cargo.toml's version is not {VER}"),
    ("scripts/check-version.sh", "bolt/src/metrics.rs",
     "pub const VERSION: &str = env!(\"CARGO_PKG_VERSION\");",
     f"pub const VERSION: &str = \"{VER}\";",
     "the Bolt server's version typed apart from its crate",
     "VERSION is not the crate's"),
    ("scripts/check-version.sh", "bolt/src/metrics.rs",
     "vec![format!(\"plexaridb_build_info{{version=\\\"{VERSION}\\\",database=\\\"{db}\\\"}} 1\")]",
     "vec![format!(\"plexaridb_build_info{{version=\\\"" + VER + "\\\",database=\\\"{db}\\\"}} 1\")]",
     "the Bolt server's build_info version typed by hand",
     "a version typed by hand"),
    ("scripts/check-version.sh", "Makefile",
     f"DATA = plexaridb--{VER}.sql\n", f"DATA = plexaridb--{OTHER_VER}.sql\n",
     "the Makefile installing a script the control file does not name",
     "Makefile's DATA does not name"),
    ("scripts/check-version.sh", "tools/README.md",
     f"plexaridb--{VER}.sql", "plexaridb--1.0.sql",
     "a document naming a stale install script",
     "stale install-script name"),
    # check-changelog-breaking.sh: a released item gone with no breaking entry naming it
    ("scripts/check-changelog-breaking.sh", "sql/generated/released_surface.txt",
     f"version {VER}\n", f"version {VER}\nsetting plexaridb.planted_by_rule_teeth\n",
     "a released setting removed with no breaking entry",
     "setting plexaridb.planted_by_rule_teeth was in"),
    # check-changelog-breaking.sh: an added argument without a default breaks every released call
    ("scripts/check-changelog-breaking.sh", "sql/generated/released_surface.txt",
     f"version {VER}\n", f"version {VER}\nfunction pdb_bellman_ford(source_id bigint)\n",
     None, None),
    ("scripts/check-changelog-breaking.sh", "sql/generated/function_arguments.txt",
     "pdb_bellman_ford(source_id bigint, direction text DEFAULT 'outgoing'::text)\n",
     "pdb_bellman_ford(source_id bigint, direction text)\n",
     "a released function given a required argument",
     "function pdb_bellman_ford(source_id bigint) was in"),
    # check-changelog-breaking.sh: the surface file and the CHANGELOG name one release
    ("scripts/check-changelog-breaking.sh", "sql/generated/released_surface.txt",
     f"version {VER}\n", f"version {OTHER_VER}\n",
     "a surface recorded for a release the CHANGELOG does not show",
     "the CHANGELOG's last release is"),
    # check-release-script.sh: a release leaves the tree naming one version
    ("scripts/check-release-script.sh", "scripts/release.sh",
     "            git(\"mv\", a, b)\n",
     "            pass\n",
     "a release that leaves the install scripts under the old version's names",
     "failed"),
    # check-release-script.sh: a release ships the upgrade script written for it
    ("scripts/check-release-script.sh", "scripts/release.sh",
     "            git(\"mv\", upgrade_now, upgrade)\n",
     "            pass\n",
     "a release that leaves its upgrade script without a version",
     "upgrade script"),
    # check-release-script.sh: the documentation's examples move to the release
    ("scripts/check-release-script.sh", "scripts/release.sh",
     "                writes[path] = shown\n",
     "                pass\n",
     "a release that leaves the documentation's examples at the last one",
     "an example shows another release"),
    # check-version.sh: a build over the last release's objects reports the new one
    ("scripts/check-version.sh", "Makefile",
     "$(VERSION_SOURCES:.c=.o) $(VERSION_SOURCES:.c=.bc): plexaridb.control\n",
     "",
     "a build that keeps the objects holding the last version",
     "Makefile does not make the objects that hold the version again"),
    # check-version.sh: the upgrade scripts are installed
    ("scripts/check-version.sh", "Makefile",
     "DATA += $(filter-out %--unreleased.sql,$(wildcard sql/extension/versions/plexaridb--*--*.sql))\n",
     "",
     "a build that installs no upgrade script",
     "Makefile's DATA does not install the upgrade scripts"),
    # check-release-script.sh: the compatibility rule answers its own cases
    ("scripts/check-release-script.sh", "tools/public_surface.py",
     "    return all(opt for _, _, opt, _ in new[len(old):])\n",
     "    return True\n",
     "a function given a required argument counted as accepting the released calls",
     "the surface tool's own cases fail"),
    # check-version.sh: the chart labels what it deploys with the release
    ("scripts/check-version.sh", "deploy/helm/plexaridb/Chart.yaml",
     f"appVersion: \"{VER}\"\n", "appVersion: \"1.0.0\"\n",
     "a chart labelling its deployment with another release",
     "appVersion is not"),
    # check-version.sh: the documentation's examples show the release
    ("scripts/check-version.sh", "docs/src/content/docs/getting-started/installation.md",
     f" plexaridb | {VER}\n", f" plexaridb | {OTHER_VER}\n",
     "a page showing another release in pg_extension",
     "an example shows another release: docs/src/content/docs/getting-started/installation.md"),
    ("scripts/check-version.sh", "docs/src/content/docs/getting-started/quickstart.md",
     f"-------------\n {VER}\n", f"-------------\n {OTHER_VER}\n",
     "a page showing another release from pdb_version()",
     "an example shows another release: docs/src/content/docs/getting-started/quickstart.md"),
    ("scripts/check-version.sh", "docs/src/content/docs/protocols/http-api.md",
     f"\"version\":\"{VER}\"", f"\"version\":\"{OTHER_VER}\"",
     "a page showing another release from the health endpoint",
     "an example shows another release: docs/src/content/docs/protocols/http-api.md"),
    # check-public-tree.sh: what the public copy carries that its reader cannot use
    ("scripts/check-public-tree.sh", "examples/single_snapshot_acl_demo.sh",
     "Documentation:  docs/src/content/docs/concepts/snapshot-consistency.md",
     "Documentation:  /home/someone/notes/snapshot.md",
     "a path under a person's home directory", "[personal-path]"),
    ("scripts/check-public-tree.sh", "examples/single_snapshot_acl_demo.sh",
     "Documentation:  docs/src/content/docs/concepts/snapshot-consistency.md",
     "Documentation:  .internal/SNAPSHOT_NOTES.md",
     "a script naming a private document", "[private-doc]"),
    ("scripts/check-public-tree.sh", "docker-dev.sh",
     "Store-tier gates...", "Store-tier gates (ADR-022)...",
     "a gate message citing a decision id", "[tracking-id]"),
    ("scripts/check-public-tree.sh", "docs/security/playbook.md",
     "temporal sites — fixed.", "temporal sites — fixed in [af2f7cf6](../../commit/af2f7cf6).",
     "a link to a commit in the private history", "[commit-link]"),
    ("scripts/check-public-tree.sh", "LICENSE-BOUNDARY.md",
     "(.github/pull_request_template.md)", "(.github/PULL_REQUEST_TEMPLATE.md)",
     "a Markdown link to a file the copy does not carry", "[broken-link]"),
    ("scripts/check-public-tree.sh", "docs/security/playbook.md",
     "(https://docs.plexari.com/plexaridb/concepts/graph-model/#", "(/concepts/graph-model/#",
     "a link from the site's root in a document read on GitHub", "[broken-link]"),
    ("scripts/check-public-tree.sh", "CONTRIBUTING.md",
     "`src/query/cypher/cypher_parser.c`", "`src/cypher/cypher_parser.c`",
     "a document naming a source file from an old layout", "[stale-source]"),
    ("scripts/check-public-tree.sh", "scripts/ci/smoke.sh",
     '"$PROJECT_ROOT/src/include/plexaridb.h"', '"$PROJECT_ROOT/src/plexaridb.h"',
     "a script testing for a source file from an old layout", "[stale-source]"),
    # check-int-from-double.sh: an integer from a bare cast of a double
    ("scripts/check-int-from-double.sh", "src/query/cypher/cypher_func.c",
     "start_cp = cypher_float8_to_int64(start_raw);", "start_cp = (int64) start_raw;",
     "a Cypher integer taken from a double by a bare C cast",
     "(int64) start_raw"),
    ("scripts/check-int-from-double.sh", "src/query/cypher/cypher_func.c",
     "start_cp = cypher_float8_to_int64(start_raw);",
     "start_cp = (int64) floor(start_raw);",
     "a Cypher integer cast from a call that returns a double",
     "(int64) floor(start_raw)"),
    # check-container-variable.sh: a worktree given the main checkout's container
    ("scripts/check-container-variable.sh", "scripts/pdb-env.sh",
     "        if _pdb_env_is_worktree; then\n",
     "        if false; then\n",
     "a worktree with no container of its own given the default container",
     "the default container must be given only past the worktree test"),
    # check-container-variable.sh: the gate's steps no longer run every rule
    ("scripts/check-container-variable.sh", "docker-dev.sh",
     '    "rules;900;', '    "rulez;900;',
     "a gate whose steps after the build leave out the step that runs every other rule",
     "the gate does not run run_every_other_check"),
    ("scripts/check-container-variable.sh", "docker-dev.sh",
     'GATE_OWN_SERVERS="isolation:alone regress-alone:alone',
     'GATE_OWN_SERVERS="regress-alone:alone',
     "the isolation specs moved back onto the dev server, beside the other steps",
     "does not give isolation and regress-alone one server of their own"),
    ("scripts/check-container-variable.sh", "docker-dev.sh",
     '            PDB_CONTAINER=$(gate_server_of "$2")\n',
     '            PDB_CONTAINER=$(gate_server_of drivers)\n',
     "a step dispatcher that runs every step on the dev server",
     "does not point each step at its server"),
    # check-dump-manifest.sh: a table of the extension with no decision
    # about pg_dump, and marks that no longer follow the manifest
    ("scripts/check-dump-manifest.sh", "sql/dump_manifest.toml",
     '[[table]]\nname = "pdb_graph_variables"\nclass = "mark"\n',
     '[[table]]\nname = "pdb_graph_variables_gone"\nclass = "mark"\n',
     "a table of the extension whose entry is gone",
     "pdb_graph_variables (sql/modules/utilities/runtime.sql"),
    ("scripts/check-dump-manifest.sh", "sql/modules/utilities/runtime.sql",
     "CREATE TABLE IF NOT EXISTS pdb_graph_variables (",
     "CREATE TABLE IF NOT EXISTS pdb_unclassed_rows (v TEXT);\n"
     "CREATE TABLE IF NOT EXISTS pdb_graph_variables (",
     "a new table in the install script with no entry",
     "pdb_unclassed_rows (sql/modules/utilities/runtime.sql"),
    ("scripts/check-dump-manifest.sh", "sql/dump_manifest.toml",
     'name = "pdb_rate_limits"\nclass = "mark"\n',
     'name = "pdb_rate_limits"\nclass = "leave-out"\n',
     "a marked table reclassed without regenerating the marks",
     "is not what the manifest generates"),
    ("scripts/check-dump-manifest.sh", "sql/dump_manifest.toml",
     'name = "pdb_promoted_properties"\nclass = "leave-out"\n',
     'name = "pdb_promoted_properties"\nclass = "pending"\n',
     "a class that decides nothing",
     "class 'pending' is not one of"),
    # the same rule for the enterprise extension's tables
    ("scripts/check-dump-manifest.sh", "enterprise/sql/400_audit_siem.sql",
     "CREATE TABLE IF NOT EXISTS pdb_siem_confirmed (",
     "CREATE TABLE IF NOT EXISTS pdb_siem_unclassed (v TEXT);\n"
     "CREATE TABLE IF NOT EXISTS pdb_siem_confirmed (",
     "a new table in the enterprise install script with no entry",
     "pdb_siem_unclassed (enterprise/sql/400_audit_siem.sql"),
    ("scripts/check-dump-manifest.sh", "enterprise/sql/400_audit_siem.sql",
     "SELECT pg_catalog.pg_extension_config_dump('pdb_siem_endpoints', '');\n", "",
     "the SIEM endpoints no longer marked for pg_dump",
     "pdb_siem_endpoints says inline = true but no source file marks it"),
    # check-scan-roots.sh: a rule or build target scanning a path the tree
    # does not have, and an exemption that outlived its reason
    ("scripts/check-scan-roots.sh", "scripts/check-no-baked-cap-limit.sh",
     "src/services/ src/runtime/ \\\n", "src/services/ src/protocol/ src/runtime/ \\\n",
     "a rule's grep over a directory the tree does not have",
     "src/protocol/ is not in the tree"),
    ("scripts/check-scan-roots.sh", "scripts/check-key-paths.sh",
     'roots = ["src/query", "src/engine", "src/services", "src/runtime"]',
     'roots = ["src/query", "src/protocol", "src/engine", "src/services", "src/runtime"]',
     "a rule's list of source roots naming a directory the tree does not have",
     "src/protocol is not in the tree"),
    ("scripts/check-scan-roots.sh", "scripts/check-function-volatility.sh",
     'files = sorted(glob.glob("sql/extension/0*.sql"))',
     'files = sorted(glob.glob("sql/extensions/0*.sql"))',
     "a rule's glob whose directory the tree does not have",
     "sql/extensions/0*.sql is not in the tree"),
    ("scripts/check-scan-roots.sh", "Makefile",
     "bolt/src/packstream.rs Decoder::value", "bolt/srcx/packstream.rs Decoder::value",
     "a Makefile target naming a source path the tree does not have",
     "bolt/srcx/packstream.rs is not in the tree"),
    ("scripts/check-scan-roots.sh", "Makefile",
     "--report tck/results.json", "--report results.json",
     "an exemption for a path the Makefile no longer names",
     "Makefile no longer names tck/results.json"),
    # check-gate-step-times.sh: a gate step label with a count of steps
    ("scripts/check-gate-step-times.sh", "docker-dev.sh",
     'gate_step "[1] Membership-predicate gate..."',
     'gate_step "[1/24] Membership-predicate gate..."',
     "a gate step label carrying a count of steps",
     "a step label carries a count of steps"),
    # check-docker-dev-files.sh: a subcommand that runs a file the tree lost
    ("scripts/check-docker-dev-files.sh", "docker-dev.sh",
     "python3 test/readme/check_readme.py", "python3 test/readme/check_readme_gone.py",
     "a docker-dev.sh step running a file the tree does not have",
     "test/readme/check_readme_gone.py is not in the tree"),
    ("scripts/check-docker-dev-files.sh", "docker-dev.sh",
     "python3 test/readme/check_readme.py", "python3 benchmark/check_readme.py",
     "a docker-dev.sh step running a file in a directory the tree does not have",
     "benchmark/check_readme.py is not in the tree"),
    # check-bolt-sql-binding.sh: a client's value written into a statement
    ("scripts/check-bolt-sql-binding.sh", "bolt/src/session.rs",
     "client.query_typed(&self.shared.sql.cypher, &[(&query, Type::TEXT)])",
     "client.query_typed(&format!(\"SELECT r::text FROM plexaridb.pdb_cypher_bolt('{query}') r\"), &[])",
     "a client's Cypher formatted into the statement",
     ".query_typed passes a statement that is not"),
    ("scripts/check-bolt-sql-binding.sh", "bolt/src/sql.rs",
     "pub const BEGIN: &str = \"BEGIN\";",
     "pub fn begin_as(r: &str) -> String {\n    format!(\"BEGIN; SET LOCAL ROLE {r}\")\n}\npub const BEGIN: &str = \"BEGIN\";",
     "a statement builder beside the constants",
     "format! outside Statements::for_schema"),
    ("scripts/check-bolt-sql-binding.sh", "bolt/src/sql.rs",
     "session_forget: format!(\"SELECT {schema}._pdb_session_forget($1)\"),",
     "session_forget: format!(\"SELECT {schema}._pdb_session_forget('{}')\", schema),",
     "the schema statements formatting in a second value",
     "formats in something other than {schema}"),
    ("scripts/check-bolt-sql-binding.sh", "bolt/src/pool.rs",
     "    if is_true(c, sql::CLEAN).await {",
     "    if is_true(c, &format!(\"{} AND true\", sql::CLEAN)).await {",
     "a formatted statement through a function that passes it on",
     "is_true passes a statement that is not"),
    ("scripts/check-bolt-sql-binding.sh", "bolt/src/pool.rs",
     ".query_typed(sql::SET_ROLE, &[(&role, Type::TEXT)])",
     ".query_typed(\"SELECT pg_catalog.set_config('role', $1, false)\", &[(&role, Type::TEXT)])",
     "the role set by a second statement",
     "a statement that sets the role other than sql::SET_ROLE"),
    ("scripts/check-bolt-sql-binding.sh", "bolt/src/session.rs",
     "            c.query_typed(crate::sql::SET_TIMEOUT_LOCAL, &[(&text, Type::TEXT)]).await",
     "            c.batch_execute(&format!(\"SET LOCAL statement_timeout = {text}\")).await.map(|_| vec![])",
     "a client's timeout formatted into the statement",
     ".batch_execute passes a statement that is not"),
    ("scripts/check-bolt-sql-binding.sh", "bolt/src/session.rs",
     "            if let Err(e) = self.simple(crate::sql::BEGIN).await {",
     "            let begin = format!(\"BEGIN ISOLATION LEVEL {}\", self.id);\n            if let Err(e) = self.simple(&begin).await {",
     "a formatted statement through a method that passes it on",
     ".simple passes a statement that is not"),
    # check-settings-read.sh: a registered setting nothing reads
    ("scripts/check-settings-read.sh", "src/engine/wal/pdb_wal_apply_worker.c",
     "            if (plexaridb_wal_apply_auto_rebuild_csr &&\n"
     "                graph_store_is_stale())",
     "            if (graph_store_is_stale())",
     "a setting registered and read by nothing",
     "plexaridb.wal_apply_auto_rebuild_csr is registered and read by nothing"),
    # check-procedure-shown-name.sh: a CALL's message names the folded function
    ("scripts/check-procedure-shown-name.sh", "src/query/cypher/cypher_exec.c",
     "                            \"procedure '%s' is not registered, or is not \"\n"
     "                            \"available in a restricted session\",\n"
     "                            shown),",
     "                            \"procedure '%s' is not registered, or is not \"\n"
     "                            \"available in a restricted session\",\n"
     "                            procedure_name),",
     "a missing procedure named by its folded function",
     "an errmsg names a CALL's folded procedure_name"),
    # check-apoc-two-forms.sh: an APOC function written twice with no case comparing the two
    ("scripts/check-apoc-two-forms.sh", "test/sql/plexaridb_apoc.sql",
     "  ('apoc.text.replace', 'RETURN apoc.text.replace(\"a-b-c\", \"-\", \"+\") AS v', $$apoc_text_replace('a-b-c', '-', '+')$$);\n",
     "  ('apoc.text.join', 'RETURN 1 AS v', '1');\n",
     "an APOC function written twice and compared nowhere",
     "apoc.text.replace: written in C and in SQL, with no case"),
    # check-planner-count-alone.sh: a planner-run count run beside other tests
    ("scripts/check-planner-count-alone.sh", "test/run_regress.sh",
     '    "plexaridb_cypher_expand_cache:counts planner runs"\n',
     "",
     "a planner-count test left out of the alone list",
     "reads planner_runs but is not in ALONE_TESTS"),
    # check-audit-trigger-key.sh: an audit trigger that reads a fixed column
    ("scripts/check-audit-trigger-key.sh", "sql/modules/utilities/audit.sql",
     "        VALUES ('INSERT', TG_TABLE_NAME, v_key, v_row,",
     "        VALUES ('INSERT', TG_TABLE_NAME, NEW.id::text, v_row,",
     "the trigger reading NEW.id",
     "pdb_audit_trigger_func reads NEW.id"),
    # check-audit-unchained.sh: readers of the audit chain blind to rows the trigger never saw
    ("scripts/check-audit-unchained.sh", "enterprise/sql/200_audit_integrity.sql",
     '                  LEFT JOIN pdb_audit_chain_head h ON h.shard_id = a.shard_id\n                 WHERE',
     '                  JOIN pdb_audit_chain_head h ON h.shard_id = a.shard_id\n                 WHERE',
     "the verifier's break search reaching rows through an inner join",
     'an inner join to pdb_audit_chain_head'),
    ("scripts/check-audit-unchained.sh", "enterprise/sql/200_audit_integrity.sql",
     '                a.head_shard IS NULL OR a.row_hash IS NULL\n                -- (a) content mismatch\n                OR sha256(',
     '                -- (a) content mismatch\n                sha256(',
     'the verifier not treating an unchained row as a break',
     'does not treat an unchained row'),
    ("scripts/check-audit-unchained.sh", "enterprise/sql/200_audit_integrity.sql",
     '                OR a.siblings > 1 OR a.prev_id = a.head_last\n',
     '',
     'the verifier not treating a forked row as a break',
     'does not treat a forked row'),
    ("scripts/check-audit-unchained.sh", "enterprise/sql/200_audit_integrity.sql",
     "    IF _pdb_audit_chain_guard_problem() IS NOT NULL THEN\n        RETURN QUERY SELECT false, v_checked, NULL::BIGINT, NULL::BYTEA, NULL::BYTEA, 'unguarded';\n        RETURN;\n    END IF;\n",
     '',
     'the verifier not checking that the chain trigger is in force',
     "does not report 'unguarded'"),
    ("scripts/check-audit-unchained.sh", "enterprise/sql/420_audit_attach.sql",
     '    ALTER TABLE pdb_audit_log ENABLE ALWAYS TRIGGER pdb_audit_chain_trg;\n',
     '',
     'the chain trigger left to skip replica-mode sessions',
     'must enable pdb_audit_chain_trg always'),
    ("scripts/check-audit-unchained.sh", "enterprise/sql/200_audit_integrity.sql",
     "        IF v_trg.tgenabled <> 'A' THEN",
     "        IF v_trg.tgenabled = 'D' THEN",
     'the trigger check accepting a trigger that skips replica sessions',
     'that the trigger is enabled always'),
    ("scripts/check-audit-unchained.sh", "enterprise/sql/200_audit_integrity.sql",
     '           AND (t.tgtype & 7) = 7\n           AND t.tgqual IS NULL;',
     '           AND (t.tgtype & 7) = 7;',
     'the trigger check accepting a trigger with a WHEN condition',
     'no WHEN condition'),
    ("scripts/check-audit-unchained.sh", "enterprise/sql/200_audit_integrity.sql",
     '    v_unchained := _pdb_audit_first_unchained_id(NULL, NULL);\n',
     '    v_unchained := NULL;\n',
     'a seal taken over rows outside the chain',
     'pdb_audit_seal_export does not raise on a row written outside the chain'),
    ("scripts/check-audit-unchained.sh", "enterprise/sql/200_audit_integrity.sql",
     "    v_problem := _pdb_audit_chain_guard_problem();\n    IF v_problem IS NOT NULL THEN\n        RAISE EXCEPTION 'cannot re-anchor",
     "    PERFORM _pdb_audit_chain_guard_problem();\n    IF false THEN\n        RAISE EXCEPTION 'cannot re-anchor",
     'a reset that discards the trigger check',
     'pdb_audit_chain_reset does not raise'),
    ("scripts/check-audit-unchained.sh", "enterprise/sql/200_audit_integrity.sql",
     '        IF _pdb_audit_chain_guard_problem() IS NULL THEN\n            INSERT',
     '        IF true THEN\n            INSERT',
     'the alert writing its marker outside the chain',
     'does not write its marker only while'),
    ("scripts/check-audit-unchained.sh", "enterprise/sql/400_audit_siem.sql",
     '        SELECT MAX(a.id) INTO v_hi FROM pdb_audit_log a\n         WHERE a.id >= v_lo AND a.id < v_unchained;\n',
     '',
     'the SIEM batch running past a row outside the chain',
     'does not stop its batch before'),
    ("scripts/check-audit-unchained.sh", "enterprise/sql/200_audit_integrity.sql",
     "    IF NEW.id IS NULL OR v_drawn IS NULL OR NEW.id <> v_drawn THEN\n",
     "    IF NEW.id < 0 THEN\n",
     'the chain trigger accepting an id its default did not draw',
     "must refuse an id that is not the session's currval"),
    ("scripts/check-audit-unchained.sh", "enterprise/sql/200_audit_integrity.sql",
     "    EXCEPTION WHEN object_not_in_prerequisite_state THEN\n        v_drawn := NULL;\n",
     "    EXCEPTION WHEN OTHERS THEN\n        v_drawn := NEW.id;\n",
     'the chain trigger taking any id when reading currval fails',
     "must refuse an id that is not the session's currval"),
    # check-detach-hidden.sh: a confined DETACH DELETE beside a relationship row security hides
    # check-isolation-shared-output.sh: a setup or teardown printing a value
    # that depends on what other specs left in the shared database
    ("scripts/check-isolation-shared-output.sh", "test/isolation/specs/store_snapshot_gate.spec",
     "    SELECT pdb_graph_store_build() IS NOT NULL AS rebuilt;\n",
     "    SELECT pdb_graph_store_build();\n",
     "a teardown printing the build's own value",
     "the teardown block prints pdb_graph_store_build()'s value"),
    ("scripts/check-isolation-shared-output.sh", "test/isolation/specs/delta_full_insert.spec",
     "pdb_graph_store_build() IS NOT NULL AS built;",
     "pdb_graph_store_build();",
     "a setup printing the build's own value",
     "the setup block prints pdb_graph_store_build()'s value"),
    ("scripts/check-isolation-shared-output.sh", "test/isolation/specs/rls_store_count_snapshot.spec",
     "SELECT plexaridb.pdb_graph_store_build() IS NOT NULL AS rebuilt;",
     "SELECT plexaridb.pdb_graph_store_build() AS rebuilt;",
     "a schema-qualified build printed under an alias",
     "the teardown block prints pdb_graph_store_build()'s value"),
    ("scripts/check-detach-hidden.sh", "src/query/cypher/cypher_exec_mutate.c",
     "                        removed = detach_node_removal(sql.data, entity_id,\n"
     "                                                      del->detach && pdb_row_security_confines());\n",
     "                        SPI_execute(sql.data, false, 0);\n"
     "                        removed = SPI_processed;\n"
     "                        SPI_freetuptable(SPI_tuptable);\n",
     'the single-graph node DELETE run outside the store window',
     'runs without detach_node_removal'),
    ("scripts/check-detach-hidden.sh", "src/query/cypher/cypher_exec_mutate.c",
     "                        (void) detach_node_removal(sql.data, entity_id, confined);\n",
     "                        SPI_execute(sql.data, false, 0);\n"
     "                        SPI_freetuptable(SPI_tuptable);\n",
     'the collection run outside the store window',
     'runs without detach_node_removal'),
    ("scripts/check-detach-hidden.sh", "src/engine/tam/graph_tam.c",
     "            if (detach_hidden_node == nid)\n",
     "            if (detach_hidden_node != 0)\n",
     'the store converting its refusal for a node the window does not name',
     'without detach_hidden_node == nid'),
    ("scripts/check-detach-hidden.sh", "src/query/cypher/cypher_exec_mutate.c",
     '    if (pg_class_aclcheck(pdb_relid("pdb_nodes"), GetUserId(), ACL_DELETE) != ACLCHECK_OK)\n'
     '        return;\n',
     '',
     'the membership check asked of a role without DELETE on pdb_nodes',
     'asks the store before it finds DELETE'),
    ("scripts/check-detach-hidden.sh", "src/engine/tam/graph_tam.c",
     "    detach_hidden_node = save.node_id;\n    detach_hidden_level = save.level;\n",
     "    (void) save;\n    detach_hidden_node = 0;\n    detach_hidden_level = 0;\n",
     'the window cleared rather than restored',
     'does not restore the window it was given'),
    ("scripts/check-detach-hidden.sh", "src/query/cypher/cypher_exec_mutate.c",
     "    PG_FINALLY();\n    {\n        pdb_detach_hidden_pop(save);\n    }\n    PG_END_TRY();\n",
     "    PG_FINALLY();\n    {\n    }\n    PG_END_TRY();\n    pdb_detach_hidden_pop(save);\n",
     'the window closed outside PG_FINALLY',
     'does not close the window in PG_FINALLY'),
    ("scripts/check-detach-hidden.sh", "src/engine/tam/graph_tam.c",
     "        RegisterSubXactCallback(detach_hidden_subxact, NULL);\n",
     "",
     'the window left open by an aborted subtransaction',
     'the subtransaction callback'),
    # check-enterprise-ownership.sh: the enterprise install creating or changing the modules' objects
    ("scripts/check-enterprise-ownership.sh", "enterprise/sql/200_audit_integrity.sql",
     "REVOKE ALL ON pdb_audit_chain_config FROM PUBLIC;\n",
     "REVOKE ALL ON pdb_audit_chain_config FROM PUBLIC;\nCREATE TABLE IF NOT EXISTS pdb_audit_log (id BIGINT);\n",
     'a fallback CREATE of the audit log in the enterprise install',
     'creates pdb_audit_log, which sql/modules/utilities/audit.sql creates'),
    ("scripts/check-enterprise-ownership.sh", "enterprise/sql/350_break_glass.sql",
     "-- pdb_audit_integrity_attach (420_audit_attach.sql) creates.\n",
     "-- pdb_audit_integrity_attach (420_audit_attach.sql) creates.\nCREATE INDEX IF NOT EXISTS idx_x ON pdb_audit_log (row_id);\n",
     'an index on the audit log created at install time',
     'indexes pdb_audit_log, which a module creates, outside pdb_audit_integrity_attach'),
    ("scripts/check-enterprise-ownership.sh", "enterprise/sql/420_audit_attach.sql",
     "REVOKE EXECUTE ON FUNCTION pdb_audit_integrity_attach() FROM PUBLIC;\n",
     "REVOKE EXECUTE ON FUNCTION pdb_audit_integrity_attach() FROM PUBLIC;\nALTER TABLE pdb_audit_log ENABLE ALWAYS TRIGGER pdb_audit_chain_trg;\n",
     'the audit log altered outside the attach',
     'alters pdb_audit_log, which a module creates, outside pdb_audit_integrity_attach'),
    ("scripts/check-enterprise-ownership.sh", "sql/modules/utilities/audit.sql",
     "CREATE INDEX IF NOT EXISTS idx_pdb_audit_log_user ON pdb_audit_log (changed_by);\n",
     "CREATE INDEX IF NOT EXISTS idx_pdb_audit_log_user ON pdb_audit_log (changed_by);\nCREATE INDEX IF NOT EXISTS idx_x ON pdb_audit_log (row_hash);\n",
     'the community module naming a chain column',
     'names row_hash; the hash chain belongs to the enterprise extension'),
    # check-store-missing.sh: a lost store read as an empty graph
    ("scripts/check-store-missing.sh", "src/engine/csr/graph_store.c",
     "        gs_refuse_lost_store();     /* a graph whose files were left behind */\n",
     "",
     "the loader reading a missing base as empty without asking",
     "graph_store_load's no-base branch must call gs_refuse_lost_store"),
    # check-upgradable-columns.sh: a column pg_upgrade refuses
    ("scripts/check-upgradable-columns.sh", "sql/extension/001_schema.sql",
     "    config          TEXT      NOT NULL,",
     "    config          REGCONFIG NOT NULL,",
     "the full-text registry's config as a regconfig",
     "pdb_node_fulltext_indexes.config is a regconfig column"),
    # check-bulk-load-optional-columns.sh: a documented optional bulk-load column the loader or the tests require
    ("scripts/check-bulk-load-optional-columns.sh", "sql/extension/008_extended_functions.sql",
     "(4, 'edge_id', 'bigint', false)",
     "(4, 'edge_id', 'bigint', true)",
     "an optional edge id the loader requires",
     "the COMMENT calls edge_id optional"),
    ("scripts/check-bulk-load-optional-columns.sh", "sql/extension/008_extended_functions.sql",
     "edges_query: SELECT from_node, to_node, edge_type [, edge_id, properties, weight] FROM",
     "edges_query: SELECT from_node, to_node, edge_type [, edge_id, properties, weight, label] FROM",
     "a column documented as optional that the loader never reads",
     "the COMMENT documents label"),
    ("scripts/check-bulk-load-optional-columns.sh", "sql/extension/008_extended_functions.sql",
     "(5, 'vector_embedding', 'real[]')) AS c(ord, name, typ);",
     "(5, 'vector_embedding', 'real[]'), (6, 'tenant', 'text')) AS c(ord, name, typ);",
     "a node column the loader reads but the COMMENT does not document",
     "the loader reads tenant"),
    ("scripts/check-bulk-load-optional-columns.sh", "test/sql/plexaridb_graph_bulk_load.sql",
     "(1, ARRAY['edge_id']), (2, ARRAY['properties'])",
     "(2, ARRAY['properties'])",
     "an optional edge column no test leaves out",
     "leaves edge_id out on its own"),
    ("scripts/check-bulk-load-optional-columns.sh", "test/sql/plexaridb_graph_bulk_load.sql",
     "  (4, ARRAY['vector_embedding']),\n  (5, ARRAY['node_labels', 'node_type', 'properties', 'vector_embedding']);",
     "  (4, ARRAY['vector_embedding']);",
     "no test that leaves every optional node column out at once",
     "leaves every optional column out"),
    # check-fold-snapshot-judge.sh: a fold that takes in a change an older snapshot of the builder does not see, and a column frame removed from the top
    ("scripts/check-fold-snapshot-judge.sh", "src/engine/csr/graph_store.c",
     "    gs_live_remove(queryDesc);\n    if (gs_prev_ExecutorEnd)",
     "    if (gs_prev_ExecutorEnd)",
     "a finished query's snapshot left in the list",
     "does not remove its query's entry"),
    ("scripts/check-fold-snapshot-judge.sh", "src/engine/csr/graph_store.c",
     "    for (i = gs_live_n - 1; i >= 0; i--)\n        if (gs_live[i].qd == qd)\n        {\n            memmove(&gs_live[i], &gs_live[i + 1],\n                    (gs_live_n - i - 1) * sizeof(GsLiveQuery));\n            gs_live_n--;\n            return;\n        }",
     "    (void) qd;\n    (void) i;\n    if (gs_live_n > 0)\n        gs_live_n--;",
     "a removal from the top, which drops another open cursor's snapshot",
     "does not remove by query descriptor"),
    ("scripts/check-fold-snapshot-judge.sh", "src/engine/csr/graph_store.c",
     "    RegisterXactCallback(gs_live_xact_callback, NULL);\n",
     "",
     "a failed query's freed snapshot kept past the transaction",
     "RegisterXactCallback(gs_live_xact_callback"),
    ("scripts/check-fold-snapshot-judge.sh", "src/engine/csr/graph_store.c",
     "        if (gs_live[i].subid < mySubid)",
     "        if (gs_live[i].subid <= mySubid)",
     "an aborted subtransaction's own queries kept in the list",
     "does not drop an aborted subtransaction's entries"),
    ("scripts/check-fold-snapshot-judge.sh", "src/engine/csr/graph_store.c",
     "        if (XidInMVCCSnapshot(xid, gs_live[i].snapshot))",
     "        if (false && XidInMVCCSnapshot(xid, gs_live[i].snapshot))",
     "a fold judged by the active snapshot alone",
     "does not ask every running query's snapshot"),
    ("scripts/check-fold-snapshot-judge.sh", "src/engine/csr/graph_store.c",
     "        if (gs_live_n >= gs_live_cap)\n",
     "        if (gs_live_n == gs_live_cap)\n",
     "a capacity test that a start's own open queries can overrun",
     "does not grow the array after the executor starts"),
    # check-no-stored-credentials.sh: a table that keeps a credential
    ("scripts/check-no-stored-credentials.sh", "sql/modules/advanced/sessions.sql",
     "    client_ip    TEXT,\n    user_agent   TEXT,\n",
     "    client_ip    TEXT,\n    user_agent   TEXT,\n    auth_token   TEXT,\n",
     "a column that keeps a session's token", "column pdb_sessions.auth_token is named like a credential"),
    ("scripts/check-no-stored-credentials.sh", "sql/modules/advanced/sessions.sql",
     "CREATE TABLE IF NOT EXISTS pdb_sessions (",
     "CREATE TABLE IF NOT EXISTS pdb_session_secrets (",
     "a table named for the credentials it keeps", "table pdb_session_secrets is named like a credential"),
    ("scripts/check-no-stored-credentials.sh", "sql/modules/extensions/graph_features.sql",
     "ALTER TABLE pdb_mapped_graph_mappings ADD COLUMN IF NOT EXISTS source_label TEXT;\n",
     "ALTER TABLE pdb_mapped_graph_mappings ADD COLUMN IF NOT EXISTS source_label TEXT;\n"
     "ALTER TABLE pdb_mapped_graph_mappings ADD COLUMN IF NOT EXISTS source_password TEXT;\n",
     "a credential column added after the table", "column pdb_mapped_graph_mappings.source_password"),
    ("scripts/check-no-stored-credentials.sh", "enterprise/sql/400_audit_siem.sql",
     "    url             TEXT NOT NULL\n",
     "    url             TEXT NOT NULL,\n    auth_token      TEXT\n",
     "an enterprise table that keeps a SIEM key", "column pdb_siem_endpoints.auth_token is named like a credential"),
    ("scripts/check-no-stored-credentials.sh", "enterprise/sql/400_audit_siem.sql",
     "    p_url           TEXT,\n",
     "    p_url           TEXT,\n    p_api_key       TEXT,\n",
     "an enterprise function that takes a SIEM key",
     "function pdb_siem_register_endpoint, argument or result column p_api_key"),
    ("scripts/check-no-stored-credentials.sh", "enterprise/sql/410_audit_siem_metrics.sql",
     "    url           TEXT,\n",
     "    url           TEXT,\n    api_key       TEXT,\n",
     "an enterprise function that hands out a SIEM key",
     "function pdb_siem_endpoint_dispatch, argument or result column api_key"),
    # check-sql-program-calls.sh: a program or a connection outside the caller's privileges
    ("scripts/check-sql-program-calls.sh", "sql/modules/extensions/import.sql",
     "    EXECUTE format('COPY _pdb_cmd_out FROM PROGRAM %L', v_cmd);\n",
     "    EXECUTE format('COPY (SELECT 1) TO PROGRAM %L', v_cmd);\n",
     "a COPY that writes to a program", "COPY ... TO PROGRAM"),
    ("scripts/check-sql-program-calls.sh", "sql/modules/extensions/import.sql",
     "    EXECUTE format('COPY _pdb_cmd_out FROM PROGRAM %L', v_cmd);\n",
     "    PERFORM dblink_exec('dbname=' || current_database(), format('COPY _pdb_cmd_out FROM PROGRAM %L', v_cmd));\n",
     "a program run over a connection to the current database", "a dblink call (dblink_exec)"),
    ("scripts/check-sql-program-calls.sh", "sql/modules/extensions/import.sql",
     "RETURNS JSONB \nSET search_path = plexaridb, pg_catalog, pg_temp\nAS $$\nDECLARE\n    v_timeout INT;",
     "RETURNS JSONB \nSECURITY DEFINER\nSET search_path = plexaridb, pg_catalog, pg_temp\nAS $$\nDECLARE\n    v_timeout INT;",
     "a program run as the function's owner", "runs COPY ... FROM PROGRAM as SECURITY DEFINER"),
    ("scripts/check-sql-program-calls.sh", "sql/modules/extensions/import.sql",
     "    EXECUTE format('COPY _pdb_cmd_out FROM PROGRAM %L', v_cmd);\n\n    SELECT string_agg(line, E'\\n') INTO v_result FROM _pdb_cmd_out;\n",
     "    EXECUTE format('COPY _pdb_cmd_out FROM PROGRAM %L', v_cmd);\n\n    SELECT string_agg(line, E'\\n') INTO v_result FROM _pdb_cmd_out;\n"
     "    EXECUTE 'ALTER FUNCTION pdb_csv_fetch_url(text, jsonb) SECURITY DEFINER';\n",
     "a program runner altered to run as its owner", "is altered to SECURITY DEFINER"),
    ("scripts/check-fold-snapshot-judge.sh", "src/engine/tam/tam_columns.c",
     "            col_frames = list_delete_nth_cell(col_frames, i);\n",
     "            col_frames = list_delete_last(col_frames);\n",
     "a column frame popped from the top, dropping an open cursor's frame",
     "pops frames from the top of the list"),
    # check-test-cluster-roles.sh: regress output that depends on roles other tests made
    ("scripts/check-test-cluster-roles.sh", "test/sql/plexaridb_rls_node_only.sql",
     "SET plan_cache_mode = force_generic_plan;\nPREPARE w600_kept",
     "GRANT pdb_test_w598 TO CURRENT_USER;\nSET plan_cache_mode = force_generic_plan;\nPREPARE w600_kept",
     "a role granted to the superuser every test runs as",
     "grants a role to CURRENT_USER"),
    ("scripts/check-test-cluster-roles.sh", "test/sql/plexaridb_rls_node_only.sql",
     "SET plan_cache_mode = force_generic_plan;\nPREPARE w600_kept",
     "GRANT pdb_test_w598 TO postgres;\nSET plan_cache_mode = force_generic_plan;\nPREPARE w600_kept",
     "a role granted to the bootstrap superuser by name",
     "grants a role to postgres"),
    ("scripts/check-test-cluster-roles.sh", "test/sql/plexaridb_enterprise_capabilities.sql",
     "WHERE rolname IN ('pdb_graph_reader', 'pdb_graph_writer', 'pdb_graph_admin')",
     "WHERE rolname NOT LIKE 'pg\\_%'",
     "a read of pg_roles that lists every role in the cluster",
     "reads pg_roles without naming a role"),
    ("scripts/check-test-cluster-roles.sh", "test/sql/plexaridb_license_ungated.sql",
     "WHERE condition NOT LIKE 'tenant %' OR split_part(detail, ' ', 1) IN ('PUBLIC', 'w589_reader')",
     "WHERE condition NOT LIKE 'tenant %' OR ok",
     "a count of the masking check's rows that lets every tenant through",
     "calls pdb_masking_view_check"),
    ("scripts/check-test-cluster-roles.sh", "test/sql/plexaridb_rbac.sql",
     "WHERE condition = 'tenant cannot read the table' AND NOT ok AND detail LIKE 'w602\\_%';",
     "WHERE condition = 'tenant cannot read the table' AND NOT ok;",
     "a tenant condition of the masking check kept for every role",
     "calls pdb_masking_view_check"),
    # check-reset-callbacks.sh: a full cache reset read as news of the graph catalog
    ("scripts/check-reset-callbacks.sh", "src/engine/storage/plexaridb.c",
     "    if (relid == InvalidOid)\n        graph_catalog_reset = true;",
     "    if (relid == InvalidOid)\n        graph_catalog_stale = true;",
     "a reset turned into a no for the rest of the statement",
     "graph_catalog_relcache_callback must test relid == InvalidOid first"),
    ("scripts/check-reset-callbacks.sh", "src/engine/storage/plexaridb.c",
     "    if (graph_catalog_reset)\n        graph_catalog_revalidate();\n    return fastpath_value",
     "    return fastpath_value",
     "a pending reset never re-read",
     "junction_fastpath_answer must answer no on a stale cache"),
    ("scripts/check-reset-callbacks.sh", "src/engine/storage/plexaridb.c",
     "    if (!ActiveSnapshotSet() || IsInParallelMode())\n",
     "    if (!ActiveSnapshotSet())\n",
     "a re-read taking the latest snapshot in parallel mode",
     "refused in parallel mode"),
    ("scripts/check-reset-callbacks.sh", "src/engine/storage/plexaridb.c",
     "    graph_catalog_revalidated = true;\n\n    /* Condition 1: default graph */",
     "    graph_catalog_reset = false;\n    graph_catalog_revalidated = true;\n\n    /* Condition 1: default graph */",
     "a fill under the statement's snapshot taken as the answer to a reset",
     "its fill must leave a pending reset pending"),
    ("scripts/check-reset-callbacks.sh", "src/engine/storage/plexaridb.c",
     "    graph_catalog_reset = reset_pending;\n",
     "",
     "a statement's refresh dropping a pending reset with the caches",
     "pdb_graph_catalog_refresh must keep a pending reset"),
    ("scripts/check-reset-callbacks.sh", "src/engine/storage/plexaridb.c",
     "    snap = RegisterSnapshot(GetLatestSnapshot());\n    graphs = graph_catalog_rows_under(\"pdb_graphs\", 2, snap);\n    alone",
     "    snap = RegisterSnapshot(GetActiveSnapshot());\n    graphs = graph_catalog_rows_under(\"pdb_graphs\", 2, snap);\n    alone",
     "a re-read under the statement's snapshot, blind to a swallowed commit",
     "graph_catalog_revalidate must clear the reset flag before it reads"),
    ("scripts/check-reset-callbacks.sh", "src/engine/storage/plexaridb.c",
     "    graph_catalog_revalidated = graph_catalog_revalidated && alone;",
     "    graph_catalog_revalidated = graph_catalog_revalidated && alone;\n    fastpath_value = alone;",
     "a re-read overwriting the fill's answer, so a no turns yes",
     "never write fastpath_value"),
    ("scripts/check-reset-callbacks.sh", "src/engine/storage/plexaridb.c",
     "    graph_catalog_reset = false;\n    graph_catalog_revalidated = true;\n}",
     "    graph_catalog_revalidated = true;\n}",
     "a cache dropped with its reset still pending",
     "pdb_graph_catalog_caches_reset must clear the pending reset"),
    ("scripts/check-reset-callbacks.sh", "src/engine/storage/label_counts.c",
     "        CacheRegisterRelcacheCallback(lc_registry_callback, (Datum) 0);",
     "        CacheRegisterRelcacheCallback(lc_registry_callback, (Datum) 0);\n"
     "        CacheRegisterRelcacheCallback(lc_new_callback, (Datum) 0);",
     "a new cache callback no one reviewed for resets",
     "lc_new_callback is called at every full cache reset"),
    # check-node-insert-lock.sh: node inserts of different ids that queue or duplicate
    ("scripts/check-node-insert-lock.sh", "src/engine/tam/graph_tam.c",
     "        pdb_tam_payload_mark(pl_id);\n        if (graph_store_payload_held(pl_id))",
     "        if (graph_store_payload_held(pl_id))",
     "a payload insert that does not wait for another of the same id",
     "the payload insert must take the id's mark"),
    ("scripts/check-node-insert-lock.sh", "src/engine/tam/graph_tam.c",
     "        pdb_tam_payload_mark(pl_id);\n        graph_store_edge_props_stage(pl_id, NULL, true, 0, true, GS_PROPS_UPDATE);",
     "        graph_store_edge_props_stage(pl_id, NULL, true, 0, true, GS_PROPS_UPDATE);",
     "a payload delete an insert does not wait for",
     "the payload delete must take the id's mark"),
    ("scripts/check-node-insert-lock.sh", "src/engine/csr/graph_store.c",
     "                e->edge_id = *id + PDB_PAYLOAD_CLAIM_BIT;",
     "                e->edge_id = *id;",
     "payload claims pushed as plain relationship ids",
     "gs_publish_solo must push the transaction's payload claims"),
    ("scripts/check-node-insert-lock.sh", "src/include/plexaridb.h",
     "#define PDB_TAM_KIND_PAYLOAD  2\n",
     "#define PDB_TAM_KIND_PAYLOAD  2\n#define PDB_TAM_KIND_LABELS   3\n",
     "a new store kind with no insert identity check",
     "store kind LABELS has no insert identity check"),
    ("scripts/check-node-insert-lock.sh", "src/engine/csr/graph_store.c",
     "                gs_group_holds(r, ge->edge_id + PDB_PAYLOAD_CLAIM_BIT))",
     "                false)",
     "a group batch that lets two members insert one payload",
     "gs_group_check must compare the accepted members' payload inserts"),
    ("scripts/check-node-insert-lock.sh", "src/engine/csr/graph_store.c",
     "        (GS_PROPS_IS_TOMBSTONE(e) || !GS_PROPS_IS_INSERT(e->edge_type)))\n        return 0;",
     "        GS_PROPS_IS_TOMBSTONE(e))\n        return 0;",
     "a committed payload update refusing an insert beside it",
     "gs_claim_entry_meets must read only a payload's insert as a claim"),
    ("scripts/check-node-insert-lock.sh", "src/engine/csr/graph_store.c",
     "                GS_PROPS_IS_INSERT(ge->edge_type) &&\n",
     "",
     "a group member refused by an accepted member's payload update",
     "gs_group_check must compare the accepted members' payload inserts"),
    ("scripts/check-node-insert-lock.sh", "src/engine/tam/graph_tam.c",
     "                                              false, GS_PROPS_INSERT);",
     "                                              false, GS_PROPS_UPDATE);",
     "a payload insert staged as an update, claiming nothing in the journal",
     "the payload insert must stage its version as GS_PROPS_INSERT"),
    ("scripts/check-node-insert-lock.sh", "src/engine/tam/graph_tam.c",
     "    graph_store_edge_props_stage(edge_id, NULL, true, 0, true, GS_PROPS_UPDATE);",
     "    graph_store_edge_props_stage(edge_id, NULL, true, 0, true, -1);",
     "a property version staged with an unnamed kind",
     "must name the version's kind last"),
    ("scripts/check-node-insert-lock.sh", "src/engine/tam/graph_tam.c",
     "    pdb_tam_lock_edge_for_write(edge_id, true);\n    pdb_tam_payload_mark(edge_id);\n",
     "    pdb_tam_lock_edge_for_write(edge_id, true);\n",
     "pdb_edge_props_write giving a payload no table insert waits for",
     "pdb_tam_payload_write_begin must take the relationship's write lock"),
    ("scripts/check-node-insert-lock.sh", "src/engine/csr/graph_store.c",
     "    (void) pdb_tam_payload_write_begin(PG_GETARG_INT64(0), true);\n",
     "",
     "pdb_edge_props_delete removing a payload with no lock or mark",
     "pdb_edge_props_delete must call pdb_tam_payload_write_begin"),
    ("scripts/check-node-insert-lock.sh", "src/engine/wal/pdb_csr_rmgr.c",
     "    rec.provenance = (int32) seq;\n    rec.edge_type = edge_type;",
     "    rec.provenance = (int32) seq;\n    rec.edge_type = -1;",
     "a property version's kind lost on its way through the WAL",
     "pdb_csr_log_props must write the caller's kind"),
    ("scripts/check-node-insert-lock.sh", "src/engine/csr/graph_journal.c",
     "            if (!gs_journal_entry_declared(&buf[i]))\n",
     "            if (false)\n",
     "a journal scan guessing at a kind it does not know",
     "gs_journal_scan_file must refuse an entry of a kind it does not know"),
    ("scripts/check-node-insert-lock.sh", "src/engine/csr/graph_store.c",
     "        held = !gs_view_payload_in_progress(v, edge_id) &&\n",
     "        held = ",
     "pdb_edge_props_write staging an unclaimed update on an uncommitted writer's word",
     "graph_store_payload_write_kind must read the latest committed state"),
    ("scripts/check-node-insert-lock.sh", "src/engine/tam/graph_tam.c",
     "        (void) pdb_tam_node_lock(rel, nid, AccessShareLock, LockWaitBlock);",
     "        (void) pdb_tam_node_lock(rel, nid, ExclusiveLock, LockWaitBlock);",
     "the insert holding its stripe exclusively",
     "the node insert must take its stripe at AccessShareLock"),
    ("scripts/check-node-insert-lock.sh", "src/engine/storage/plexaridb.c",
     "        if (count == 0)",
     "        if (count >= 0)",
     "a mark past the kept ones never waiting on a holder",
     "pdb_lock_mark must keep at most cap marks"),
    ("scripts/check-node-insert-lock.sh", "src/engine/storage/plexaridb.c",
     "        (void) LockRelease(tag, ExclusiveLock, false);",
     "        (void) 0;",
     "every mark kept, filling the lock table",
     "pdb_lock_mark must keep at most cap marks"),
    ("scripts/check-ticket-refs.sh", "enterprise/sql/150_rls.sql",
     "-- Per-graph row-security policies built from the role grants.  The\n",
     "-- Extracted from enterprise_old.sql in Phase 3 of the split.\n-- Per-graph row-security policies built from the role grants.  The\n",
     "an enterprise header narrating the migration it came from (the public copy leaves enterprise/ out; its licensees get it)",
     "comment-hygiene findings, more than the baseline"),
    ("scripts/check-ticket-refs.sh", "enterprise/sql/150_rls.sql",
     "-- Per-graph row-security policies built from the role grants.  The\n",
     "-- Per-graph row-security policies built from the role grants.  The\n-- policies read the grants the way a Store v29 base reads them.\n",
     "an enterprise comment naming a store format version, a label only the project can resolve",
     "comment-hygiene findings, more than the baseline"),
    ("scripts/check-ticket-refs.sh", "sql/extension/001_schema.sql",
     "-- PlexariDB extension: the graph schema.  This file creates the graph\n",
     "-- PlexariDB extension: the graph schema.  This file creates the graph\n-- Extracted from schema_old.sql in Phase 3 of the split.\n",
     "a header narrating which file and migration phase the code came from",
     "comment-hygiene findings, more than the baseline"),
    ("scripts/check-ticket-refs.sh", "src/query/cypher/cypher_exec_agg.c",
     " * cypher_exec_agg.c - the Aggregate plan operator and its fast paths\n",
     " * cypher_exec_agg.c - the Aggregate plan operator and its fast paths\n * Split from cypher_exec.c for maintainability.\n",
     "a C header naming the file it was split from",
     "comment-hygiene findings, more than the baseline"),
    ("scripts/check-ticket-refs.sh", "src/engine/csr/graph_reader.c",
     "PG_FUNCTION_INFO_V1(pdb_graph_reader_test_null);\n",
     "PG_FUNCTION_INFO_V1(pdb_graph_reader_test_null);\n/* Store v29: a run may carry no id block. */\n",
     "a comment naming a store format version, which a reader cannot resolve",
     "comment-hygiene findings, more than the baseline"),
    ("scripts/check-ticket-refs.sh", "src/engine/csr/graph_reader.c",
     "PG_FUNCTION_INFO_V1(pdb_graph_reader_test_null);\n",
     "PG_FUNCTION_INFO_V1(pdb_graph_reader_test_null);\n/* On IC12's shape at SF100 the walk visits every hub. */\n",
     "a comment naming a benchmark query and scale instead of the shape it means",
     "comment-hygiene findings, more than the baseline"),
    ("scripts/check-ticket-refs.sh", "src/engine/csr/graph_reader.c",
     "PG_FUNCTION_INFO_V1(pdb_graph_reader_test_null);\n",
     "PG_FUNCTION_INFO_V1(pdb_graph_reader_test_null);\n/* Prepared plan cache ( - throughput) */\n",
     "the hole a deleted ticket id left in a comment",
     "comment-hygiene findings, more than the baseline"),
    ("scripts/check-ticket-refs.sh", "scripts/check-validator-emptiness.sh",
     "set -euo pipefail\n",
     "set -euo pipefail\n# On IC12 at SF100 the validator compared two empty sets.\n",
     "a rule script's comment naming a benchmark query and scale",
     "comment-hygiene findings, more than the baseline"),
    # User-visible text: COMMENT ON bodies and message format strings.
    ("scripts/check-ticket-refs.sh", "src/runtime/guc/plexaridb_guc.c",
     "\"Off is the diagnostic and differential setting; per-session.\",",
     "\"Off is the diagnostic and differential setting; LDBC ic5 built 3.7M rows.\",",
     "a setting description, which SHOW and pg_settings print, naming a benchmark query",
     "comment-hygiene findings, more than the baseline"),
    ("scripts/check-ticket-refs.sh", "sql/extension/002_core_crud.sql",
     "direction, neighbor), the layout the typed readers binary-search.';",
     "direction, neighbor) -- the v23 layout the typed readers binary-search.';",
     "a COMMENT ON body naming a store format version",
     "comment-hygiene findings, more than the baseline"),
    ("scripts/check-ticket-refs.sh", "sql/extension/002_core_crud.sql",
     "graph-wide and then discards the result, which costs far more than the\n",
     "graph-wide and then discards the result -- measured 898 ms per call;\n",
     "a COMMENT ON body quoting a measured time",
     "comment-hygiene findings, more than the baseline"),
    ("scripts/check-ticket-refs.sh", "src/engine/csr/projection_store.c",
     '"projection_store_build: sections written (nodes=%d edges=%lld)"',
     '"projection_store_build: v3 sections written (nodes=%d edges=%lld)"',
     "a log message naming a format version",
     "comment-hygiene findings, more than the baseline"),
    ("scripts/check-ticket-refs.sh", "src/query/cypher/cypher_parser.c",
     '"signature, and a CALL of the procedure returns no rows");',
     '"signature, and a CALL of the procedure returns no rows, as the previous version did");',
     "an error message narrating the code's history",
     "comment-hygiene findings, more than the baseline"),
    ("scripts/check-node-batch-direct.sh", "src/query/cypher/cypher_exec_mutate.c",
     "            ExecASInsertTriggers(estate, rri, tcs);",
     "            (void) tcs;",
     "a direct batch whose statement triggers never run: no keys, counts or epochs",
     "must call ExecASInsertTriggers"),
    ("scripts/check-node-batch-direct.sh", "src/query/cypher/cypher_exec_mutate.c",
     "                if (!ExecBRInsertTriggers(estate, rri, slot))",
     "                if (false)",
     "a direct batch past the tenant and membership guards",
     "must call ExecBRInsertTriggers"),
    ("scripts/check-node-batch-direct.sh", "src/query/cypher/cypher_exec_mutate.c",
     "        perm->requiredPerms = ACL_INSERT | ACL_SELECT;",
     "        perm->requiredPerms = ACL_SELECT;",
     "a direct batch written without INSERT privilege",
     "must ask INSERT and SELECT"),
    ("scripts/check-node-batch-direct.sh", "src/query/cypher/cypher_exec_mutate.c",
     "        !rel_runs_user_trigger(rel);",
     "        true;",
     "a user's trigger run once a batch instead of once a row",
     "must decline on a trigger outside the extension"),
    ("scripts/check-node-batch-direct.sh", "src/query/cypher/cypher_exec_mutate.c",
     "        rel->rd_rules == NULL &&",
     "",
     "a rule on the table skipped by the direct batch",
     "must decline on a rule"),
    ("scripts/check-node-batch-direct.sh", "src/query/cypher/cypher_exec_mutate.c",
     "    if (!plexaridb_create_node_batch_direct || pdb_tenant_active())",
     "    if (!plexaridb_create_node_batch_direct)",
     "a tenant's rows written directly",
     "must decline on the switch and a tenant"),
    ("scripts/check-tenant-stamp.sh", "src/query/cypher/cypher_exec_mutate.c",
     "    if (!plexaridb_create_node_batch_direct || pdb_tenant_active())",
     "    if (!plexaridb_create_node_batch_direct)",
     "a tenant's rows written directly",
     "must decline under a tenant"),
    ("scripts/check-node-insert-lock.sh", "src/engine/csr/graph_store.c",
     "                e->edge_id = -*id;",
     "                e->edge_id = *id;",
     "the publish pushing a node claim as an edge id",
     "gs_publish_solo must push the transaction's node claims"),
    # check-cdc-consumer-position.sh: a consumer position past what it acknowledged
    ("scripts/check-cdc-consumer-position.sh", "sql/modules/optional/cdc.sql",
     "           SET pending_state = v_next, pending_seq = v_last, updated_at = now()",
     "           SET feed_state = v_next, pending_seq = v_last, updated_at = now()",
     "the poll committing the batch it returns",
     "pdb_cdc_poll must move the committed position only when it returned"),
    ("scripts/check-cdc-consumer-position.sh", "sql/modules/optional/cdc.sql",
     "    IF p_seq_id IS DISTINCT FROM v_seq THEN",
     "    IF false THEN",
     "the commit taking any seq_id",
     "pdb_cdc_commit must refuse a seq_id other than"),
    # check-node-props-primitive.sh: a property write its row's readers read past
    ("scripts/check-node-props-primitive.sh", "src/engine/csr/graph_store.c",
     "    if (graph_store_node_held_as_record(node_id))\n    {\n        gs_node_props_update_row(node_id, props);\n        PG_RETURN_VOID();\n    }\n",
     "",
     "the write staging a version over a record",
     "pdb_node_props_write must write a node the delta holds as a record"),
    ("scripts/check-node-props-primitive.sh", "src/engine/csr/graph_store.c",
     "    if (graph_store_node_record(v, node_id, &bytes, &len))\n",
     "    if (false)\n",
     "the reader skipping the record",
     "pdb_node_props_read must read the node's record before its version"),
    ("scripts/check-node-props-primitive.sh", "src/engine/tam/graph_tam.c",
     "    if (graph_store_node_record(view, node_id, &bytes, &len))\n",
     "    if (false)\n",
     "a version read over a node the delta holds as a record",
     "must ask held-as-record before it reads"),
    ("scripts/check-node-props-primitive.sh", "src/query/cypher/cypher_exec_mutate.c",
     "        ok = set_versions_match(match, props, labels, n);\n",
     "        ok = ok && n >= 0;\n",
     "the versions written without proving each node its key named",
     "must prove each node its key named"),
    ("scripts/check-node-props-primitive.sh", "src/query/cypher/cypher_exec_mutate.c",
     "    cypher_merge_lock_all(descs, n);\n",
     "    (void) descs;\n",
     "the batch's keys looked up without the MERGE's pattern locks",
     "must lock the patterns, look up the keys"),
    # check-packed-params.sh: the packed parameters' two readers drift
    ("scripts/check-packed-params.sh", "src/query/cypher/cypher_packed.h",
     "#define CYPHER_PACKED_MAX_DEPTH     256\n",
     "#define CYPHER_PACKED_MAX_DEPTH     512\n",
     "the backend's depth limit raised past the server's",
     "CYPHER_PACKED_MAX_DEPTH is 512"),
    ("scripts/check-packed-params.sh", "src/query/cypher/cypher_packed.c",
     "    check_stack_depth();\n",
     "",
     "the walk recursing with no stack check",
     "packed_value must call check_stack_depth()"),
    ("scripts/check-packed-params.sh", "src/query/cypher/cypher_packed.c",
     "    if (n > w->len - w->pos)\n        return false;\n",
     "",
     "a list's count trusted past the bytes left",
     "packed_list must check its count"),
    ("scripts/check-packed-params.sh", "src/query/cypher/cypher_packed.c",
     "packed_ignore, NULL, &bad_at))",
     "packed_push, NULL, &bad_at))",
     "the bytes built before they are proved",
     "must prove the bytes (packed_ignore) before it builds"),
    ("scripts/check-packed-params.sh", "bolt/src/values.rs",
     "            Value::Float(_) | Value::Bytes(_) | Value::Struct(..) => false,\n",
     "            Value::Bytes(_) | Value::Struct(..) => false,\n            Value::Float(_) => true,\n",
     "a float sent packed",
     "keep floats, bytes and structures on the JSON path"),
    # check-int64-via-float8.sh: an integer read through a double
    ("scripts/check-int64-via-float8.sh", "src/query/cypher/cypher_exec_mutate.c",
     "    *id = cypher_jsonb_to_int64(d);\n",
     "    *id = (int64) cypher_jsonb_to_float8(d);\n",
     "a SET's target id read through float8",
     "an integer read through a double"),
    # check-node-id-allocation.sh rule 4: a node id drawn past no explicit one
    ("scripts/check-node-id-allocation.sh", "sql/extension/012_mapped_graph.sql",
     "SELECT pk, props, pdb_next_node_id() AS nid FROM src_prep",
     "SELECT pk, props, nextval(''pdb_node_id_seq'') AS nid FROM src_prep",
     "a registration drawing from the sequence in dynamic SQL",
     "nextval on pdb_node_id_seq"),
    ("scripts/check-node-id-allocation.sh", "sql/modules/utilities/writes.sql",
     "pdb_next_node_id()",
     "nextval('pdb_node_id_seq')",
     "a module drawing from the sequence",
     "nextval on pdb_node_id_seq"),
    # check-node-id-allocation.sh rule 3: Cypher's node insert drawing in SQL
    ("scripts/check-node-id-allocation.sh", "src/query/cypher/cypher_exec_mutate.c",
     "\"VALUES ($5, $1, $2::jsonb, $3, $4) \"",
     "\"SELECT nextval('pdb_node_id_seq'), $1, $2::jsonb, $3, $4 \"",
     "the node insert drawing its id from the sequence in SQL",
     "an id drawn from pdb_node_id_seq in SQL"),
    # check-node-id-allocation.sh rule 3 beyond the executor: C under src/
    ("scripts/check-node-id-allocation.sh", "src/engine/storage/mapped_graph_register.c",
     "COALESCE(m.node_id, pdb_next_node_id()) AS nid",
     "COALESCE(m.node_id, nextval('pdb_node_id_seq')) AS nid",
     "the registration's SQL drawing from the sequence",
     "a node id drawn from pdb_node_id_seq in SQL"),
    ("scripts/check-node-id-allocation.sh", "src/engine/storage/mapped_graph_register.c",
     "pdb_tam_next_node_ids(nid_arr, (int) nbatch);",
     "seq_nextval_batch(\"pdb_node_id_seq\", (int) nbatch, nid_arr);",
     "the registration's batch handing the sequence to a nextval helper",
     "the node id sequence handed to seq_nextval_batch()"),
    # check-node-id-allocation.sh rule 3: SPI_OK_INSERT_RETURNING tested only
    # by the node batch's run, while its statement is a plain INSERT
    ("scripts/check-node-id-allocation.sh", "src/query/cypher/cypher_exec_mutate.c",
     "    if (ret != SPI_OK_SELECT || SPI_processed != 1)\n        ereport(ERROR,\n"
     "                (errcode(ERRCODE_INTERNAL_ERROR),\n"
     "                 errmsg(\"%s: the relationship's insert wrote",
     "    if (ret != SPI_OK_INSERT_RETURNING || SPI_processed != 1)\n        ereport(ERROR,\n"
     "                (errcode(ERRCODE_INTERNAL_ERROR),\n"
     "                 errmsg(\"%s: the relationship's insert wrote",
     "the relationship insert testing SPI_OK_INSERT_RETURNING",
     "SPI_OK_INSERT_RETURNING tested"),
    ("scripts/check-node-id-allocation.sh", "src/query/cypher/cypher_exec_mutate.c",
     "        \"INSERT INTO %s.pdb_nodes \"\n",
     "        \"WITH i AS (INSERT INTO %s.pdb_nodes \"\n",
     "the node batch a CTE again while its run tests SPI_OK_INSERT_RETURNING",
     "may test SPI_OK_INSERT_RETURNING only"),
    # check-write-cte-rules.sh: a data-modifying CTE over a table no rule is
    # refused on, the list and the scan apart, the hook's call gone
    (WCR, "src/query/cypher/cypher_exec.c",
     "\"WITH d AS (DELETE FROM pdb_declared_constraints \"",
     "\"WITH d AS (DELETE FROM pdb_graph_hooks \"",
     "a C statement's CTE over an unlisted table",
     "pdb_graph_hooks is written by a data-modifying CTE"),
    (WCR, MUTC,
     "\"t AS (INSERT INTO %s.pdb_edges_topology \"",
     "\"t AS MATERIALIZED (INSERT INTO %s.pdb_graph_hooks \"",
     "a MATERIALIZED CTE over an unlisted table, schema by placeholder",
     "pdb_graph_hooks is written by a data-modifying CTE"),
    (WCR, "sql/extension/016_mapped_graph_incremental.sql",
     "        'node_insert AS ( '\n        '    INSERT INTO pdb_nodes (",
     "        'node_insert AS ( '\n        '    INSERT INTO pdb_graphs (",
     "a format() statement's CTE, split over literals, over an unlisted table",
     "pdb_graphs is written by a data-modifying CTE"),
    (WCR, "src/engine/storage/plexaridb.c",
     "\"WITH t AS (INSERT INTO pdb_edges_topology \"",
     "\"WITH t AS (INSERT INTO %s \"",
     "a CTE whose table the check cannot name",
     "which this check cannot read as a pdb_ table"),
    (WCR, "src/engine/storage/graph_rule_guard.c",
     "    \"pdb_edge_payload\",\n", "",
     "a written table dropped from the refused list",
     "pdb_edge_payload is written by a data-modifying CTE"),
    (WCR, "src/engine/storage/graph_rule_guard.c",
     "    \"pdb_nodes\",\n", "    \"pdb_nodes\",\n    \"pdb_graphs\",\n",
     "a refused-list entry no CTE writes",
     "lists pdb_graphs, which no data-modifying CTE writes"),
    (WCR, "src/engine/csr/graph_store.c",
     "    if (access == OAT_POST_CREATE && classId == RewriteRelationId)\n"
     "        pdb_rule_guard_post_create(objectId);\n", "",
     "the object access hook no longer refusing a rule",
     "no longer hands a new pg_rewrite row"),
    # check-blob-record-length.sh: a zeroed version record served as an empty one
    ("scripts/check-blob-record-length.sh", "src/engine/csr/graph_journal.c",
     "    return len > 0 && (uint64) len <= max;",
     "    return (uint64) len <= max;",
     "the length test letting zero through",
     "gs_blob_len_ok must refuse a length of zero"),
    ("scripts/check-blob-record-length.sh", "src/engine/csr/graph_journal.c",
     "        !gs_blob_len_ok(h.len, MaxAllocSize))\n",
     "        h.len > MaxAllocSize)\n",
     "the direct read without the length test",
     "gs_blob_read_keep reads a record header without gs_blob_len_ok"),
    ("scripts/check-blob-record-length.sh", "src/engine/csr/graph_journal.c",
     "    if (len == 0)               /* the readers refuse 0 as lost bytes */\n    {\n        errno = EINVAL;\n        return -1;\n    }\n    if (!b->started)",
     "    Assert(len > 0);\n    if (!b->started)",
     "a writer that refuses zero only in a debug build",
     "gs_blob_batch_add writes a record header without refusing len == 0"),
    # check-backup-hold.sh: a store file deleted or left short under a running backup
    ("scripts/check-backup-hold.sh", "src/engine/csr/graph_journal.c",
     "        if (gs_backup_hold_active(&backup_pid))\n",
     "        if (backup_pid != 0)\n",
     "a prune that no longer asks whether a backup is running",
     "gs_journal_prune deletes a segment without asking"),
    ("scripts/check-backup-hold.sh", "src/engine/csr/graph_store.c",
     "            gs_backup_hold_note_start();\n",
     "            ;\n",
     "pg_backup_start no longer taking the hold",
     "does not take the backup hold on pg_backup_start"),
    ("scripts/check-backup-hold.sh", "src/engine/wal/pdb_csr_rmgr.c",
     "            pdb_csr_redo_props_held++;\n            if (xlrec->in_default)\n",
     "            pdb_csr_redo_props_held++;\n            return;\n            if (xlrec->in_default)\n",
     "redo skipping a journaled property record whole",
     "redo skips a journaled property record without gs_blob_redo_restore"),
    # check-mapped-vector-props.sh: a pgvector column read as a string
    ("scripts/check-mapped-vector-props.sh", "sql/extension/016_mapped_graph_incremental.sql",
     "        v_props_expr := '(' || v_props_expr || ')' || _pdb_mapped_vector_props(\n            v_mapping.source_oid, 's',",
     "        v_props_expr := '(' || v_props_expr || ')' || ''; PERFORM pg_catalog.concat(\n            v_mapping.source_oid, 's',",
     "a copy-mode builder without the override",
     "_pdb_mapped_sync_nodes_keyed builds a source row's properties without"),
    ("scripts/check-mapped-vector-props.sh", "src/engine/tam/tam_external.c",
     "    if (values)\n        ext_append_vector_props(&q, m);\n",
     "",
     "the topology read without the override",
     "without ext_append_vector_props"),
    ("scripts/check-mapped-vector-props.sh", "src/query/cypher/cypher_func.c",
     "    if (nargs < 2 || vector_args_null(\"euclideanDistance\", args, nulls, 2))",
     "    if (nargs < 2 || nulls[0] || nulls[1])",
     "euclideanDistance returning null on a string",
     "func_euclidean_distance must check its arguments"),
    # check-version-matrix.sh
    ("scripts/check-version-matrix.sh", ".github/workflows/cross-version.yml",
     "        pg: [15, 16, 17, 18, 16-cassert]\n",
     "        pg: [15, 16, 17, 18]\n",
     "CI drops the assertion build the local script keeps",
     "variant builds"),
    ("scripts/check-version-matrix.sh", ".github/workflows/cross-version.yml",
     "  pull_request:\n\nconcurrency:",
     "  pull_request:\n    paths:\n      - 'src/**'\n\nconcurrency:",
     "the workflow not starting for a pull request outside a path filter",
     "filters its triggers by path"),
    ("scripts/check-version-matrix.sh", ".github/workflows/cross-version.yml",
     "    needs: [changes, matrix-version]\n",
     "    needs: matrix-version\n",
     "the summary job not waiting for the job that decides",
     "must run always() and need both"),
    ("scripts/check-version-matrix.sh", "scripts/ci/cross-version-needed.sh",
     "        docs/*|bench/*|",
     "        docs/*|test/*|bench/*|",
     "the builds left out for a change to the tests they run",
     "answers 'false'"),
    ("scripts/check-version-matrix.sh", "scripts/ci/cross-version-needed.sh",
     'git diff --name-only --no-renames "$base" "$head"',
     'git diff --name-only "$base" "$head"',
     "the builds left out for a source file renamed to a skippable name",
     "does not list a rename as the"),
    # check-gate-scope.sh: the documentation gate offered for more than prose
    ("scripts/check-gate-scope.sh", "scripts/ci/gate-scope.sh",
     'diff --name-only --no-renames "$base" HEAD',
     'diff --name-only "$base" HEAD',
     "a source file renamed to a Markdown name taken for prose",
     "does not list a rename as the path removed"),
    ("scripts/check-gate-scope.sh", "scripts/ci/gate-scope.sh",
     "        */*/*) return 1 ;;\n",
     "",
     "a Markdown name anywhere, the fuzzing corpus included, taken for prose",
     "answers 'docs' for the paths (fuzz/corpus/README.md)"),
    ("scripts/check-gate-scope.sh", "scripts/ci/gate-scope.sh",
     "    if [ \"$seen\" = 1 ]; then echo docs; else echo full; fi\n",
     "    echo docs\n",
     "a change with no paths given the documentation gate",
     "answers 'docs' for the paths ()"),
    ("scripts/check-gate-scope.sh", "docker-dev.sh",
     '        if [ "$scope" != docs ]; then\n',
     '        if [ "$scope" = none ]; then\n',
     "a documentation gate that runs whatever the scope script answers",
     "does not ask scripts/ci/gate-scope.sh"),
    ("scripts/check-gate-scope.sh", "docker-dev.sh",
     "        export GATE_DOCS_RUN=1\n", "",
     "a documentation gate in which the rules only its left-out steps name are run by nothing",
     "is run by nothing"),
    ("scripts/check-gate-scope.sh", "docker-dev.sh",
     'GATE_DOCS_STEPS="rules readme', 'GATE_DOCS_STEPS="readme',
     "a documentation gate that runs no rule",
     "leaves out the step that runs every rule"),
    # check-ci-org-guard.sh, check-runtime-images.sh
    ("scripts/check-ci-org-guard.sh", ".github/workflows/ci.yml",
     "  bolt:\n    # In the plexari organization only: a fork or copy elsewhere does not\n    # spend its owner's Actions minutes on it.\n    if: ${{ github.repository_owner == 'plexari' }}\n",
     "  bolt:\n",
     "a job that runs outside the plexari organization",
     "job bolt has no organization guard"),
    # check-docs-host-root.sh
    ("scripts/check-docs-host-root.sh", ".github/workflows/docs-site.yml",
     '> "$RUNNER_TEMP/site/index.html"',
     '> "$RUNNER_TEMP/index.html"',
     "a page for the host's root written where nothing publishes it",
     "the host's root does not send the reader to /plexaridb/"),
    ("scripts/check-docs-host-root.sh", ".github/workflows/docs-site.yml",
     'content=\\"0; url=$base/\\"',
     'content=\\"0; url=/docs/\\"',
     "a page at the host's root that leads elsewhere",
     "the host's root does not send the reader to /plexaridb/"),
    # check-ann-reach.sh
    ("scripts/check-ann-reach.sh", "sql/modules/advanced/hybrid_search.sql",
     "            v_previous := _pdb_ann_reach(v_cap);\n", "",
     "a search that takes the 40 rows an index scan returns by itself",
     "pdb_hybrid_search orders by a pgvector distance without _pdb_ann_reach"),
    # check-compose-loopback.sh
    ("scripts/check-compose-loopback.sh", "docker-compose.yml",
     '"${PDB_BIND_ADDRESS:-127.0.0.1}:${PDB_BOLT_PORT:-7687}:7687"',
     '"${PDB_BOLT_PORT:-7687}:7687"',
     "the Bolt port published on every interface",
     "is not published on ${PDB_BIND_ADDRESS:-127.0.0.1}"),
    # check-sign-offs.sh
    ("scripts/check-sign-offs.sh", "scripts/ci/sign-offs.sh",
     '"signed-off-by: "*" <${author,,}>") signed=yes ;;',
     '"signed-off-by: "*) signed=yes ;;',
     "a sign-off by somebody other than the author",
     "exits 0 for a sign-off by somebody else"),
    ("scripts/check-sign-offs.sh", ".github/workflows/sign-off.yml",
     "sign-offs.sh HEAD^1 HEAD^2\n",
     "sign-offs.sh HEAD HEAD\n",
     "a workflow that reads an empty range",
     "has no line"),
    # check-actions-pinned.sh
    ("scripts/check-actions-pinned.sh", ".github/workflows/license-boundary.yml",
     "      - name: Run boundary check\n",
     "      - uses: actions/setup-node@v4\n\n      - name: Run boundary check\n",
     "an action named by a tag its publisher can move",
     "is not pinned to a commit"),
    ("scripts/check-actions-pinned.sh", ".github/dependabot.yml",
     "    cooldown:\n      default-days: 7\n",
     "",
     "a new release of an action proposed on the day it appears",
     "has no cooldown"),
    ("scripts/check-tap-backend-kill-wait.sh", "test/tap/t/037_store_first_base.pl",
     "    $node->wait_for_log(qr/all server processes terminated; reinitializing/, $crash_off);\n",
     "",
     "a backend killed and the server polled before the restart began",
     "kills a process and does not wait for the restart"),
    ("scripts/check-pgvector-settings.sh", "sql/extension/006_vector_utilities.sql",
     "    SELECT s.setting::INTEGER INTO _ef FROM pdb_pgvector_setting('hnsw.ef_search') s;\n",
     "    _ef := COALESCE(current_setting('hnsw.ef_search', true)::INTEGER, 40);\n",
     "a pgvector setting read raw, with a remembered default for a new session",
     "reads a pgvector setting raw"),
    ("scripts/check-pgvector-settings.sh", "sql/extension/006_vector_utilities.sql",
     "    EXECUTE format('SELECT ''[0]''::%I.vector', vschema);\n\n    wanted :=", "    wanted :=",
     "a search that reads pgvector's settings before the library defines them",
     "reads a pgvector setting raw"),
    ("scripts/check-pgvector-versions.sh", "docker/Dockerfile.pg16-cassert",
     "ARG PGVECTOR_VERSION=0.8.6\n",
     "ARG PGVECTOR_VERSION=0.8.5\n",
     "the two images that build pgvector from source naming different releases",
     "build different pgvector releases"),
    ("scripts/check-pgvector-versions.sh", "docker/Dockerfile.pg16",
     "    postgresql-16-pgvector \\\n",
     "    postgresql-16-pgvector=0.8.6-1.pgdg120+1 \\\n",
     "a per-version image held at one pgvector package release",
     "no longer holds the current release"),
    ("scripts/check-pgvector-versions.sh", "scripts/ci/build-matrix.sh",
     "        for t in $main $also; do\n",
     "        for t in $main; do\n",
     "a cross-version run that leaves out the tests that install pgvector",
     "does not run the tests that install pgvector after its main schedule"),
    ("scripts/check-pgvector-versions.sh", "scripts/ci/build-matrix.sh",
     "| sort -V | sed -n 1p)\" != \"$PGVECTOR_OLDEST\" ]; then\n",
     "| sort -V | sed -n 1p)\" != \"${PGVECTOR[$V]}\" ]; then\n",
     "a cross-version entry passing on a pgvector newer than its own, never older than the named one",
     "does not fail an entry whose pgvector is older than the release named"),
    ("scripts/check-extension-bundle.sh", "tools/build_extension_sql.sh",
     "export LC_ALL=C\n",
     "",
     "an install script whose file order follows the builder's locale",
     "tools/build_extension_sql.sh does not set LC_ALL=C"),
    ("scripts/check-extension-bundle.sh", "scripts/load_runtime_modules.sh",
     "export LC_ALL=C\n",
     "",
     "a module load whose file order follows the caller's locale",
     "scripts/load_runtime_modules.sh does not set LC_ALL=C"),
    ("scripts/check-pgvector-versions.sh", "test/sql/plexaridb_vector_index.sql",
     "CREATE EXTENSION IF NOT EXISTS vector SCHEMA public;\n",
     "CREATE EXTENSION IF NOT EXISTS vector;\n",
     "a test that installs pgvector with a line the cross-version run does not find",
     "installs pgvector with a line the cross-version run does not look for"),
    ("scripts/check-tap-failure-names.sh", "scripts/ci/tap.sh",
     "\\.pl  *(Wstat:",
     "\\.pl (Wstat:",
     "a failed TAP file not named when prove pads its path",
     "from a summary with padded paths the names read are ''"),
    ("scripts/check-sanitizer-job.sh", ".github/workflows/ci.yml",
     "        run: bash scripts/ci/sanitizer.sh main\n",
     "        run: bash scripts/ci/sanitizer.sh\n",
     "a sanitizer job that runs the smoke statements only",
     "does not run `bash scripts/ci/sanitizer.sh main`"),
    ("scripts/check-sanitizer-job.sh", ".github/workflows/ci.yml",
     "    name: Sanitizer (ASan+UBSan)\n    runs-on: ubuntu-latest\n",
     "    name: Sanitizer (ASan+UBSan)\n    runs-on: ubuntu-latest\n    continue-on-error: true\n",
     "a sanitizer job whose failure does not fail the run",
     "carries continue-on-error"),
    ("scripts/check-sanitizer-job.sh", "tools/sanitizer_smoke.sh",
     "[ \"$UBSAN_FOUND\" -ne 0 ] || [ \"$LOG_FOUND\" -ne 0 ] || ",
     "[ \"$UBSAN_FOUND\" -ne 0 ] || ",
     "a verdict that passes with sanitizer reports in the server log",
     "does not count a report in the server log"),
    ("scripts/check-runtime-images.sh", "docker/Dockerfile",
     "COPY --from=production /plexaridb/sql/modules/optional /opt/plexaridb/sql/modules/optional\nCOPY --from=production /plexaridb/scripts/load_runtime_modules.sh /opt/plexaridb/scripts/load_runtime_modules.sh\n\n# A fresh volume",
     "COPY --from=production /plexaridb/scripts/load_runtime_modules.sh /opt/plexaridb/scripts/load_runtime_modules.sh\n\n# A fresh volume",
     "a runtime image without the optional modules",
     "runtime no longer copies sql/modules/optional"),
    ("scripts/check-runtime-images.sh", "docker/Dockerfile",
     "RUN echo \"shared_preload_libraries = 'plexaridb'\" >> /usr/local/share/postgresql/postgresql.conf.sample\n",
     "",
     "an image that does not preload the extension",
     "alpine-runtime no longer preloads plexaridb"),
    ("scripts/check-runtime-images.sh", "docker/Dockerfile",
     "HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \\\n    CMD PGDATABASE=\"${POSTGRES_DB:-${POSTGRES_USER:-postgres}}\" pg_isready -U \"${POSTGRES_USER:-postgres}\" || exit 1\n\nEXPOSE 5432 7687 8080\n\n# Alpine",
     "RUN echo 'psql -c \"ALTER EXTENSION plexaridb UPDATE\"' > /usr/local/bin/plexaridb-upgrade-check.sh\nHEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \\\n    CMD PGDATABASE=\"${POSTGRES_DB:-${POSTGRES_USER:-postgres}}\" pg_isready -U \"${POSTGRES_USER:-postgres}\" || exit 1\n\nEXPOSE 5432 7687 8080\n\n# Alpine",
     "an upgrade check nothing runs",
     "writes an upgrade check nothing runs"),
    ("scripts/check-runtime-images.sh", "docker/entrypoint.sh",
     "${PLEXARIDB_BOLT:-off}",
     "${PLEXARIDB_BOLT:-open}",
     "an image whose Bolt server is open to anyone by default",
     "starts the open Bolt server unasked"),
    ("scripts/check-runtime-images.sh", ".github/workflows/release-artifacts.yml",
     " --build-arg \"MARCH=${{ matrix.march }}\"",
     "",
     "a published image built for the runner's own processor",
     "builds the image for the runner's own processor"),
    ("scripts/check-runtime-images.sh", ".github/workflows/release-artifacts.yml",
     " --require-hashes",
     "",
     "packages from PyPI run beside the image without their hashes",
     "installs packages beside the image without their hashes"),
    # check-bolt-deps.sh (NOTICE), check-license-boundary.sh (bolt/), check-bolt-auth.sh (the wipe)
    ("scripts/check-bolt-deps.sh", "NOTICE",
     "  ring 0.17.14                  Apache-2.0 AND ISC\n",
     "",
     "NOTICE missing a crate the server links",
     "NOTICE does not name ring 0.17.14"),
    ("scripts/check-bolt-deps.sh", "bolt/Cargo.lock",
     "name = \"bytes\"\nversion = \"1.12.2\"",
     "name = \"bytes\"\nversion = \"1.12.3\"",
     "a crate updated without NOTICE",
     "NOTICE does not name bytes 1.12.3"),
    ("scripts/check-license-boundary.sh", "bolt/src/sql.rs",
     "pub const ROLE_REFUSAL: &str = \"SELECT plexaridb_auth.pdb_role_refusal($1)\";",
     "pub const ROLE_REFUSAL: &str = \"SELECT plexaridb_auth.pdb_role_refusal($1)\";\npub const AUDIT: &str = \"SELECT plexaridb_enterprise.pdb_audit_log($1)\";",
     "the Apache Bolt server calling the enterprise extension",
     "bolt/ references the enterprise tier"),
    ("scripts/check-license-boundary.sh", "src/runtime/init/plexaridb_init.c",
     "#include \"plexaridb_abi.h\"",
     "#include \"plexaridb_abi.h\"\n#include \"../../../enterprise/src/license.h\"",
     "a core source file including an enterprise header through parent directories",
     "src/ files #include enterprise/ headers"),
    ("scripts/check-bolt-auth.sh", "bolt/src/session.rs",
     "                let flow = self.logon(&f).await;\n                wipe_credentials(&mut f);\n                flow\n            }\n            (State::Authentication, t) => {",
     "                let flow = self.logon(&f).await;\n                flow\n            }\n            (State::Authentication, t) => {",
     "a login whose credential is left in memory",
     "a login's credential must be wiped"),
    # check-engine-keys.sh: the Bolt server's copy of the engine's keys
    ("scripts/check-engine-keys.sh", "bolt/src/values.rs",
     "\"_neo4j_labels\" | \"_rev\"",
     "\"_rev\"",
     "the Bolt server's key set missing one of the engine's",
     "missing ['_neo4j_labels']"),
    ("scripts/check-engine-keys.sh", "bolt/src/values.rs",
     ".filter(|(k, _)| !is_engine_key(k))",
     ".filter(|(k, _)| !k.is_empty())",
     "a Bolt property map that shows the engine's keys",
     "must hide through is_engine_key"),
    # check-bolt-thread-state.sh: process-wide state one session could leave for another
    ("scripts/check-bolt-thread-state.sh", "bolt/src/session.rs",
     "pub const SERVER_AGENT: &str = \"Neo4j/5.26.0\";",
     "pub const SERVER_AGENT: &str = \"Neo4j/5.26.0\";\nstatic LAST_ROLE: std::sync::Mutex<String> = std::sync::Mutex::new(String::new());",
     "a process-wide value written for one session",
     "static LAST_ROLE is not classified in STATE"),
    ("scripts/check-bolt-thread-state.sh", "bolt/src/session.rs",
     "pub const SERVER_AGENT: &str = \"Neo4j/5.26.0\";",
     "pub const SERVER_AGENT: &str = \"Neo4j/5.26.0\";\nstatic mut REFUSALS: u64 = 0;",
     "a static mut",
     "a static mut"),
    ("scripts/check-bolt-thread-state.sh", "bolt/src/log.rs",
     "static LEVEL: AtomicU8 = AtomicU8::new(Level::Info as u8);",
     "static LEVEL: std::sync::Mutex<u8> = std::sync::Mutex::new(Level::Info as u8);",
     "a listed atomic that is not",
     "listed atomic and is"),
    ("scripts/check-bolt-thread-state.sh", "bolt/src/pgtls.rs",
     "pub fn connector() -> PgTls {\n",
     "pub fn connector() -> PgTls {\n    let _ = CONNECTOR.set(PgTls { cfg: None });\n",
     "startup state set after start",
     "CONNECTOR.set in connector"),
    ("scripts/check-bolt-thread-state.sh", "bolt/src/session.rs",
     "    fn route(&mut self) -> Flow {",
     "    fn route(&mut self) -> Flow {\n        crate::pgtls::install(crate::pgtls::connector());",
     "the startup writer called from a session",
     "is called in route, not at start"),
    ("scripts/check-bolt-thread-state.sh", "bolt/src/session.rs",
     "fn now_secs() -> i64 {\n",
     "fn now_secs() -> i64 {\n    let _ = unsafe { std::mem::zeroed::<u8>() };\n",
     "unsafe outside the reviewed list",
     "unsafe in now_secs, which UNSAFE does not list"),
    # check-bolt-deps.sh: a crate the owner did not approve
    ("scripts/check-bolt-deps.sh", "bolt/Cargo.toml",
     "bytes = \"1\"\n", "bytes = \"1\"\nserde_json = \"1\"\n",
     "a direct dependency the list does not hold",
     "depends on serde_json, which bolt/deps-approved.list does not list"),
    ("scripts/check-bolt-deps.sh", "bolt/Cargo.toml",
     "[profile.release]", "[dev-dependencies]\nproptest = \"1\"\n\n[profile.release]",
     "a dev dependency the list does not hold",
     "depends on proptest, which bolt/deps-approved.list does not list"),
    ("scripts/check-bolt-deps.sh", "bolt/Cargo.toml",
     "bytes = \"1\"\n", "bytes = \"1\"\njson = { package = \"serde_json\", version = \"1\" }\n",
     "a dependency under another name",
     "depends on serde_json, which bolt/deps-approved.list does not list"),
    ("scripts/check-bolt-deps.sh", "bolt/Cargo.lock",
     " \"bytes\",\n \"ring\",\n \"rustls\",", " \"bytes\",\n \"itoa\",\n \"ring\",\n \"rustls\",",
     "a lock whose server package depends on another crate",
     "plexaridb-bolt depends on itoa, which is not approved"),
    ("scripts/check-bolt-deps.sh", "bolt/Cargo.lock",
     "[[package]]\nname = \"plexaridb-bolt\"",
     "[[package]]\nname = \"left-pad\"\nversion = \"1.0.0\"\nsource = \"registry+https://github.com/rust-lang/crates.io-index\"\n\n[[package]]\nname = \"plexaridb-bolt\"",
     "a locked crate nothing approved reaches",
     "left-pad 1.0.0, outside the approved crates' trees"),
    ("scripts/check-bolt-deps.sh", "bolt/Cargo.lock",
     "name = \"bytes\"\nversion = \"1.12.2\"\nsource = \"registry+https://github.com/rust-lang/crates.io-index\"",
     "name = \"bytes\"\nversion = \"1.12.2\"\nsource = \"git+https://example.invalid/bytes#0123\"",
     "a crate from a git source",
     "is not from crates.io"),
    # check-stripe-bounds.sh: a transaction's striped locks stay bounded
    ("scripts/check-stripe-bounds.sh", "src/include/plexaridb.h",
     "#define PDB_NODE_LOCK_STRIPES   256 ", "#define PDB_NODE_LOCK_STRIPES   1024 ",
     "the node stripes past the bound", "PDB_NODE_LOCK_STRIPES is 1024"),
    ("scripts/check-stripe-bounds.sh", "src/include/plexaridb.h",
     "#define PDB_EDGE_LOCK_STRIPES   256 ", "#define PDB_EDGE_LOCK_STRIPES   4096 ",
     "the edge stripes past the bound", "PDB_EDGE_LOCK_STRIPES is 4096"),
    ("scripts/check-stripe-bounds.sh", "src/include/plexaridb.h",
     "#define PDB_MERGE_LOCK_STRIPES  256 ", "#define PDB_MERGE_LOCK_STRIPES  1024 ",
     "MERGE's stripes past the bound", "PDB_MERGE_LOCK_STRIPES is 1024"),
    ("scripts/check-stripe-bounds.sh", "src/include/plexaridb.h",
     "#define PDB_STRIPE_BOUND        256", "#define PDB_STRIPE_BOUND        1024",
     "the bound itself raised", "PDB_STRIPE_BOUND must be a literal at most 256"),
    ("scripts/check-stripe-bounds.sh", TAM,
     "(((uint64) edge_id) % PDB_EDGE_LOCK_STRIPES),", "(((uint64) edge_id) % 4096),",
     "an edge stripe taken modulo a literal", "a stripe taken modulo the literal 4096"),
    ("scripts/check-stripe-bounds.sh", MLC,
     "(merge_desc_hash(d) % PDB_MERGE_LOCK_STRIPES);", "(merge_desc_hash(d) % 1024);",
     "a MERGE stripe taken modulo a literal", "takes no stripe modulo PDB_MERGE_LOCK_STRIPES"),
    ("scripts/check-stripe-bounds.sh", TAM,
     "static LOCKMODE\npdb_tam_node_lockmode(LockTupleMode mode)",
     "#define PDB_ROW_LOCK_STRIPES 4096\nstatic LOCKMODE\npdb_tam_node_lockmode(LockTupleMode mode)",
     "a stripe family sized in its own file", "defines PDB_ROW_LOCK_STRIPES"),
    ("scripts/check-stripe-bounds.sh", "src/include/plexaridb.h",
     "(PDB_NODE_LOCK_STRIPES + PDB_EDGE_LOCK_STRIPES + 64)", "(PDB_NODE_LOCK_STRIPES + 64)",
     "the start's warning leaving the edge stripes out", "must count PDB_NODE_LOCK_STRIPES and PDB_EDGE_LOCK_STRIPES"),
    ("scripts/check-stripe-bounds.sh", "src/runtime/init/plexaridb_init.c",
     "        pdb_lock_table_check();\n", "\n",
     "the start's warning never called", "does not call pdb_lock_table_check()"),
    # check-array-reads.sh: deconstruct_array's NULL flags asked for and never read
    ("scripts/check-array-reads.sh", "src/engine/tam/tam_external.c",
     "                      &keyvals, NULL, &nkeyvals);\n",
     "                      &keyvals, &keynulls, &nkeyvals);\n",
     "a node's key values decoded with their NULL flags ignored",
     "nulls output keynulls is never read"),
    ("scripts/check-array-reads.sh", "src/engine/storage/label_counts.c",
     "        bool        dup = nulls[i];\n",
     "        bool        dup = false;\n        pfree(nulls);\n",
     "a label array's NULL flags only freed, never read",
     "nulls output nulls is never read"),
    # check-regress-vacuous.sh: a regress assertion that cannot fail
    ("scripts/check-regress-vacuous.sh", "test/sql/plexaridb_multigraph.sql",
     "SELECT count(*) AS node_table_partitions FROM pdb_list_partitions('pdb_nodes');",
     "SELECT count(*) >= 0 AS node_table_partitions FROM pdb_list_partitions('pdb_nodes');",
     "a count asserted >= 0", "always-true comparisons, the baseline allows"),
    ("scripts/check-regress-vacuous.sh", "test/sql/plexaridb_plan_cache.sql",
     "SELECT (pdb_cypher_cache_stats() -> 'entries')::int AS entries;",
     "SELECT (pdb_cypher_cache_stats() -> 'entries')::int >= 0 AS entries;",
     "a counter cast and asserted >= 0", "always-true comparisons, the baseline allows"),
    ("scripts/check-regress-vacuous.sh", "test/sql/plexaridb_ttl.sql",
     "SELECT count(*) AS edges_after_cleanup FROM pdb_edges;",
     "SELECT count(*) IS NOT NULL AS edges_after_cleanup FROM pdb_edges;",
     "a count asserted not null", "always-true comparisons, the baseline allows"),
    ("scripts/check-regress-vacuous.sh", "test/sql/plexaridb_cypher_lex.sql",
     "SELECT pdb_cypher('UNWIND range(1, 30) AS i CREATE (:V396 {idx: i})');",
     "SELECT 1;",
     "a MATCH of a label the file no longer writes",
     "MATCH of label V396, which the file never writes"),
    ("scripts/check-regress-vacuous.sh", "test/sql/plexaridb_cypher_lex.sql",
     "SELECT pdb_cypher('UNWIND range(1, 30) AS i CREATE (:V396 {idx: i})');",
     "-- SELECT pdb_cypher('UNWIND range(1, 30) AS i CREATE (:V396 {idx: i})');",
     "a label written only in a comment",
     "MATCH of label V396, which the file never writes"),
    ("scripts/check-regress-vacuous.sh", "test/sql/plexaridb_errors.sql",
     "  -- label-absent: the case is a label no node carries",
     "  -- label-absent:",
     "the label marker without its reason",
     "MATCH of label MissingLabel1410, which the file never writes"),
    ("scripts/check-regress-vacuous.sh", "scripts/ci/regress-vacuous-baseline.txt",
     "# label-absent <file> <label>: a MATCH of a label the file never writes\n",
     "# label-absent <file> <label>: a MATCH of a label the file never writes\n"
     "label-absent test/sql/plexaridb_cypher_lex.sql V396\n",
     "a baseline entry for a label the file now writes", "is no longer found: remove the entry"),
    # check-var-table-stamps.sh: a runtime cache the fingerprint lint tags
    # whose key is not declared
    ("scripts/check-var-table-stamps.sh", "scripts/check-var-table-stamps.sh",
     '    "CypherAstLiteralBool.jsonb_built": "node",\n', "",
     "a runtime cache with no declared key",
     "runtime cache CypherAstLiteralBool.jsonb_built declares no key"),
    # check-scan-roots.sh: a Compose bind mount from a path the tree lacks
    ("scripts/check-scan-roots.sh", "docker-compose.benchmark.yml",
     "      - ./bench:/plexaridb/bench:rw\n", "      - ./benchmarks:/plexaridb/benchmarks:rw\n",
     "a bind mount of a directory the tree does not have",
     "the source ./benchmarks is not in the tree"),
    # check-sql-concat-json-precedence.sh: a field read concatenated unparenthesized
    ("scripts/check-sql-concat-json-precedence.sh", "sql/modules/utilities/explain.sql",
     "|| (v_plan->0->'Plan'->>'Total Cost') ||", "|| v_plan->0->'Plan'->>'Total Cost' ||",
     "a JSON field read concatenated without parentheses",
     "explain.sql"),
    # check-c-sql-interpolation.sh: a name formatted into SPI SQL unquoted
    ("scripts/check-c-sql-interpolation.sh", "src/engine/storage/mapped_graph_register.c",
     '        appendStringInfo(&buf, "s.%s::text", quote_identifier(cols[i]));',
     '        appendStringInfo(&buf, "s.%s::text", cols[i]);',
     "a column name formatted into SQL without quote_identifier",
     "mapped_graph_register.c"),
    ("scripts/check-c-sql-interpolation.sh", "scripts/check-c-sql-interpolation.sh",
     "ALLOW = {\n",
     'ALLOW = {\n    ("src/engine/storage/label_counts.c", "no_such_function", "x"): "gone",\n',
     "an allow-list entry that matches no site",
     "no_such_function: x is no longer found"),
    ("scripts/check-regress-vacuous.sh", "test/sql/plexaridb_cypher_mutation_stats.sql",
     " (3, $q$MATCH (n:V522Nobody) DELETE n$q$),  -- label-absent: a write that matches nothing counts nothing\n",
     " (3, $q$MATCH (n:V522Nobody) DELETE n$q$),\n",
     "a MATCH of an unwritten label inside a dollar quote, unmarked",
     "MATCH of label V522Nobody, which the file never writes"),
    # check-json-arg-shape.sh: a JSON argument read without a shape check
    ("scripts/check-json-arg-shape.sh", "sql/modules/utilities/traversal.sql",
     "    PERFORM pdb_json_require(p_sort_keys, 'array', 'p_sort_keys');\n",
     "",
     "a list argument's shape check removed",
     "pdb_multi_sort_nodes: p_sort_keys is read without a shape check"),
    ("scripts/check-json-arg-shape.sh", "sql/modules/utilities/geo.sql",
     "    PERFORM _pdb_require_geojson(p_geojson, 'p_geojson', ARRAY['LineString']);\n",
     "    IF jsonb_typeof(p_geojson) <> 'object' THEN RETURN 0; END IF;\n",
     "a shape check that answers a default instead of raising",
     "pdb_geojson_length_km: p_geojson is read without a shape check"),
    ("scripts/check-json-arg-shape.sh", "scripts/ci/json-arg-shape-exempt.txt",
     "pdb_map_hash p_data hashes the text of any JSON value\n",
     "pdb_map_hash p_data hashes the text of any JSON value\n"
     "pdb_no_such_function p_options a stale entry\n",
     "an exemption for a function that does not exist",
     "pdb_no_such_function p_options is no longer a shaped parameter"),
    ("scripts/check-json-arg-shape.sh", "sql/modules/advanced/large_graph.sql",
     "'walk_length', 'window_size', 'normalize']);\n",
     "'walk_length', 'window_size']);\n",
     "an options key list that leaves out an option the function reads",
     "pdb_large_graph_node2vec: config reads the option 'normalize' its key check refuses"),
    ("scripts/check-json-arg-shape.sh", "sql/modules/extensions/graph_features.sql",
     "    PERFORM pdb_json_require_keys(p_options, 'p_options', ARRAY['max_visits']);\n",
     "    PERFORM pdb_json_require(p_options, 'object', 'p_options');\n",
     "an options map checked for its shape but not its keys",
     "pdb_dfs_unique: p_options is not checked for its keys"),
    ("scripts/check-json-arg-shape.sh", "scripts/ci/json-option-keys-exempt.txt",
     "pdb_type_define p_schema a type's schema: its keys are the type's property names\n",
     "pdb_type_define p_schema a type's schema: its keys are the type's property names\n"
     "pdb_no_such_function config a stale entry\n",
     "a key-rule exemption for a function that does not exist",
     "pdb_no_such_function config is no longer an options map"),
    # check-undirected-view-counts.sh: a count over the two-way edge view
    ("scripts/check-undirected-view-counts.sh", "src/engine/algorithms/metrics/graph_stats.c",
     '"SELECT count(*) FROM pdb_edges e ");',
     '"SELECT count(*) FROM pdb_edges_undirected e ");',
     "the graph summary's edge count taken over the two-way view",
     "a count over pdb_edges_undirected"),
    ("scripts/check-undirected-view-counts.sh", "src/engine/algorithms/metrics/graph_stats.c",
     '"      SELECT e.from_node AS node_id FROM pdb_edges e ");',
     '"      SELECT e.from_node AS node_id FROM pdb_edges_undirected e ");',
     "a degree summed over both directions of the two-way view",
     "summed with UNION ALL"),
    # check-execute-using.sh: a dynamic statement's parameters never passed
    ("scripts/check-execute-using.sh", "sql/modules/utilities/search_security.sql",
     "            SELECT count(*) INTO estimated_expired FROM pdb_nodes n\n",
     "            EXECUTE 'SELECT count(*) FROM pdb_nodes WHERE node_type = $1' INTO estimated_expired;\n"
     "            SELECT count(*) INTO estimated_expired FROM pdb_nodes n\n",
     "a count run as dynamic SQL with its parameter never passed",
     "passes no USING values"),
    # check-interval-extract.sh: a duration read as one of its fields
    ("scripts/check-interval-extract.sh", "test/benchmark_ci.sql",
     "RAISE NOTICE 'pagerank_ms: %', (extract(epoch from t1 - t0) * 1000)::int;",
     "RAISE NOTICE 'pagerank_ms: %', extract(millisecond from t1 - t0)::int;",
     "a benchmark timing read as the milliseconds field of its interval",
     "reads one field of a duration"),
    # check-props-object.sh: a properties value staged without the object check
    ("scripts/check-props-object.sh", "src/engine/csr/graph_store.c",
     "    if (props != NULL)\n        pdb_props_require_object(JsonbPGetDatum(props), false);\n",
     "",
     "pdb_edge_props_write staging an unchecked value",
     "pdb_edge_props_write stages properties through graph_store_edge_props_write"),
    ("scripts/check-props-object.sh", "src/engine/tam/graph_tam.c",
     "    pdb_tam_require_object_properties(slot, kind, true);\n",
     "",
     "the access method's update staging an unchecked value",
     "pdb_tam_tuple_update stages properties through"),
    ("scripts/check-props-object.sh", "src/engine/csr/graph_store.c",
     "PG_FUNCTION_INFO_V1(pdb_edge_props_write);",
     "static void *gs_props_tooth[] = {(void *) delta_append_props};\nPG_FUNCTION_INFO_V1(pdb_edge_props_write);",
     "an appender named where no parsed function holds it",
     "delta_append_props is named "),
    # check-expr-walk.sh: a node kind the expression rewrite does not place,
    # and an expression matched by its text
    ("scripts/check-expr-walk.sh", "src/query/cypher/cypher_analyze.c",
     "        case CYP_AST_LITERAL_MAP:\n        {\n            CypherAstLiteralMap copy",
     "        {\n            CypherAstLiteralMap copy",
     "the rewrite missing map literals",
     "rewrite_node: no case for CYP_AST_LITERAL_MAP"),
    ("scripts/check-expr-walk.sh", "src/query/cypher/cypher_planner.c",
     "    if (r == NULL || r->return_star)\n        return expr;\n    return cypher_ast_items_to_aliases(expr, r, true);",
     "    if (r == NULL || r->return_star || cypher_ast_expr_to_text(expr) == NULL)\n        return expr;\n    return cypher_ast_items_to_aliases(expr, r, true);",
     "a sort key matched by its text",
     "substitute_grouping_keys_with_aliases reads an expression's text"),
    # check-fingerprint-fields.sh: a node field the plan cache's key leaves
    # out, and a node kind with no case in it
    ("scripts/check-fingerprint-fields.sh", "src/query/cypher/cypher_ast.h",
     "typedef struct CypherAstUnwind\n{\n    CypherAstNode   base;\n",
     "typedef struct CypherAstUnwind\n{\n    CypherAstNode   base;\n    bool            tooth_flag;\n",
     "a node field added without a line in the fingerprint",
     "case CYP_AST_UNWIND does not read CypherAstUnwind.tooth_flag"),
    ("scripts/check-fingerprint-fields.sh", "src/query/cypher/cypher_query.c",
     "        case CYP_AST_TYPE_CAST:\n        {\n            CypherAstTypeCast *tc",
     "        {\n            CypherAstTypeCast *tc",
     "the fingerprint missing type casts",
     "no case for CYP_AST_TYPE_CAST"),
    ("scripts/check-fingerprint-fields.sh", "src/query/cypher/cypher_query.c",
     "(q->union_all && q->union_all[i - 1])",
     "false",
     "a query field the helper fp_node hands the query to leaves unread",
     "case CYP_AST_QUERY does not read CypherAstQuery.union_all"),
    # check-fingerprint-fields.sh: a declared variable the walk does not
    # know (a later reference takes the next free number), and a sentinel
    # name numbered as a variable
    ("scripts/check-fingerprint-fields.sh", "src/query/cypher/cypher_query.c",
     "                fp_declare(fp, ri->alias);\n",
     "",
     "a RETURN item's alias written but not declared",
     "CypherAstReturnItem.alias declares a variable"),
    ("scripts/check-fingerprint-fields.sh", "src/query/cypher/cypher_query.c",
     "                    fp_declare(fp, c->yield_aliases && c->yield_aliases[i]\n"
     "                               ? c->yield_aliases[i]\n"
     "                               : c->yield_items[i]);\n",
     "",
     "a YIELD name written but not declared",
     "CypherAstCall.yield_items declares a variable"),
    ("scripts/check-fingerprint-fields.sh", "src/query/cypher/cypher_query.c",
     '            if (id->name != NULL && strcmp(id->name, "*") == 0)\n'
     '                appendStringInfoString(fp->buf, "*");\n'
     '            else\n'
     '                fp_ref(fp, id->name);',
     '            fp_ref(fp, id->name);',
     "count(*)'s star numbered as a variable",
     'an identifier named "*" is a sentinel'),
    ("scripts/check-fingerprint-fields.sh", "src/query/cypher/cypher_query.c",
     "                fp_ref(fp, np->variable);",
     "                appendStringInfoString(fp->buf, fp_intern(fp, np->variable));",
     "a node pattern's variable numbered where it can name an alias",
     "case CYP_AST_NODE_PATTERN numbers CypherAstNodePattern.variable with fp_intern"),
    # check-plan-cache-keys.sh: a plan cache hit that trusts a hash: the
    # stored text's comparison dropped from each lookup, and a new hashed
    # key field left unclassified
    ("scripts/check-plan-cache-keys.sh", "src/query/cypher/cypher_exec_traverse.c",
     "    if (found && entry != NULL && entry->plan != NULL &&\n"
     "        entry->sql != NULL && strcmp(entry->sql, sql) == 0)",
     "    if (found && entry != NULL && entry->plan != NULL)",
     "the multi-hop cache trusting the SQL's hash",
     "multihop_plan_cache_get finds a MultihopPlanCacheEntry"),
    ("scripts/check-plan-cache-keys.sh", "src/query/cypher/cypher_exec_traverse.c",
     "        if (entry->names_key != NULL && strcmp(entry->names_key, names_key) == 0)",
     "        if (entry->names_key != NULL)",
     "the expand cache trusting its name hashes",
     "expand_plan_cache_lookup_or_build finds a ExpandPlanCacheEntry"),
    ("scripts/check-plan-cache-keys.sh", "src/query/cypher/cypher_query.c",
     "            strcmp(cypher_plan_cache[i].fp_text, fp_text) == 0 &&\n"
     "            cypher_plan_cache[i].scope_text != NULL &&\n"
     "            strcmp(cypher_plan_cache[i].scope_text, scope_key) == 0)",
     "            strcmp(cypher_plan_cache[i].fp_text, fp_text) == 0)",
     "the Cypher plan cache trusting the scope's hash",
     "cypher_cache_lookup_structural finds a CypherPlanCacheEntry by CypherPlanCacheEntry.scope_fp"),
    ("scripts/check-plan-cache-keys.sh", "src/query/cypher/cypher_exec_helpers.c",
     "        ctx->scope_key != NULL && strcmp(checked_key, ctx->scope_key) == 0)",
     "        ctx->scope_key != NULL)",
     "the predicate check skipped on the scope's hash",
     "scope_check_predicates compares the scope's hash"),
    ("scripts/check-plan-cache-keys.sh", "src/query/cypher/cypher_exec_traverse.c",
     "    uint32     sort_keys_hash;        /* hash of (prop_name, ascending) tuples */\n",
     "    uint32     sort_keys_hash;        /* hash of (prop_name, ascending) tuples */\n"
     "    uint32     label_ids_hash;\n",
     "a hashed key field added unclassified",
     "ExpandPlanShapeKey.label_ids_hash is a hashed key"),
    # check-float-numeric.sh: a statistics value made a numeric straight
    # from its double, which drops a whole float's fraction digit
    ("scripts/check-float-numeric.sh", "src/query/cypher/cypher_exec.c",
     "kv.val.numeric = cypher_float_numeric(avg_degree);",
     "kv.val.numeric = DatumGetNumeric(DirectFunctionCall1(float8_numeric, Float8GetDatum(avg_degree)));",
     "a numeric made from a double outside the float printer",
     "exec_analyze_graph makes a numeric with float8_numeric"),
    # check-numeric-key-by-value.sh: a MERGE key read through its text,
    # so 7.0 is no integer and the constraint's lookup declines
    ("scripts/check-numeric-key-by-value.sh", "src/query/cypher/cypher_exec_mutate.c",
     "            if (!cypher_numeric_exact_int64(sv.val.numeric, &iv))\n                return NULL;",
     "            if (!cypher_numeric_exact_int64(sv.val.numeric, &iv) ||\n                DatumGetCString(DirectFunctionCall1(numeric_out, NumericGetDatum(sv.val.numeric))) == NULL)\n                return NULL;",
     "a key lookup reading a number through its text",
     "merge_batch_operator calls a key lookup and reads a number through numeric_out"),
    # check-id-property.sh: the id reader accepts a number whose text only
    # starts with an integer, so {id: 7.5} would match node 7
    ("scripts/check-id-property.sh", "src/query/cypher/cypher_exec_helpers.c",
     "ok = errno == 0 && end != NULL && end != txt && *end == '\\0';",
     "ok = errno == 0 && end != NULL && end != txt;",
     "the id reader stops checking that the whole number parsed",
     "inline_map_id_value does not take an integral id whole"),
    # check-float-jsonb.sh: a SQL module writing a float with the JSON
    # builder's own text, and a whole row the same way
    ("scripts/check-float-jsonb.sh", "sql/modules/utilities/geo.sql",
     "'coordinates', jsonb_build_array(_pdb_float_jsonb(p_lng), _pdb_float_jsonb(p_lat))",
     "'coordinates', jsonb_build_array(p_lng, p_lat)",
     "a float written to JSONB without its fraction digit",
     "pdb_geojson_point: jsonb_build_array writes the float 'p_lng'"),
    ("scripts/check-float-jsonb.sh", "sql/modules/utilities/runtime.sql",
     "jsonb_agg(_pdb_row_jsonb(t)), ''[]''::jsonb)",
     "jsonb_agg(row_to_json(t)), ''[]''::jsonb)",
     "a float written to JSONB without its fraction digit",
     "pdb_bulk_execute: 'row_to_json(t)' writes a whole row"),
    # check-float-numeric.sh: a real column read through CALL widened to a
    # double, so 0.1 would read as 0.10000000149011612
    ("scripts/check-float-numeric.sh", "src/query/cypher/cypher_exec.c",
     "return cypher_make_jsonb_float4(DatumGetFloat4(val));",
     "return cypher_make_jsonb_float((double) DatumGetFloat4(val));",
     "a real printed through the double printer",
     "spi_datum_to_jsonb prints a real through cypher_make_jsonb_float"),
    # check-ci-in-gate.sh: lint.sh left out of the gate again
    ("scripts/check-ci-in-gate.sh", "scripts/check-lint.sh",
     "bash scripts/ci/lint.sh 2>&1 | tee \"$out\"",
     "true 2>&1 | tee \"$out\"",
     "the rule that runs lint.sh no longer calls it",
     "scripts/ci/lint.sh is not run by the gate"),
    # check-ci-in-gate.sh: a CI script exempted without its reason
    ("scripts/check-ci-in-gate.sh", "docker-dev.sh",
     "    \"smoke:a compile sanity check; the gate builds the tree\"",
     "    \"smoke:\"",
     "an exemption from the gate with no reason",
     "exempts smoke.sh without a reason"),
    # check-dense-row-fill.sh: a self-loop written twice into one n-slot row
    ("scripts/check-dense-row-fill.sh", "src/engine/algorithms/embedding/node2vec.c",
     "        if (b != a)\n            adj_list[(Size) b * n + adj_count[b]++] = a;",
     "        adj_list[(Size) b * n + adj_count[b]++] = a;",
     "a self-loop listed twice in its node's row",
     "takes a self-loop a second time in one row"),
    # check-lint.sh: a cppcheck finding, and a suppression without its reason
    ("scripts/check-lint.sh", "src/engine/tam/tam_columns.c",
     "col_mark(ColWalk *w, Oid relid, bool props, const char *label)\n{\n",
     "col_mark(ColWalk *w, Oid relid, bool props, const char *label)\n{\n"
     "    int *planted = NULL; *planted = 1;\n",
     "a NULL pointer dereferenced",
     "cppcheck finding: src/engine/tam/tam_columns.c"),
    ("scripts/check-lint.sh", "src/engine/csr/graph_journal.c",
     "    /* cppcheck-suppress nullPointerRedundantCheck ;\n"
     "     * seqs is NULL only when n is 0, and it is read only when n > 0. */\n",
     "    /* cppcheck-suppress nullPointerRedundantCheck */\n",
     "a cppcheck suppression with no reason",
     "cppcheck suppression without its reason: src/engine/csr/graph_journal.c"),
    # check-cppcheck-flags-stamp.sh: a cppcheck flag changed without the
    # determinism instrument run on it
    ("scripts/check-cppcheck-flags-stamp.sh", "scripts/ci/lint.sh",
     "    --max-configs=1 -j 8 --inline-suppr", "    --max-configs=2 -j 8 --inline-suppr",
     "cppcheck's flags changed without a new stamp",
     "CPPCHECK_FLAGS changed since cppcheck-determinism.sh last agreed on them"),
    (CDU, "src/query/cypher/cypher_query.c",
     "            MemoryContextSwitchTo(oldcontext);\n"
     "            safe_error = error_msg ? pstrdup(error_msg) : NULL;\n",
     "            safe_error = error_msg ? pstrdup(error_msg) : NULL;\n"
     "            MemoryContextSwitchTo(oldcontext);\n",
     "a parse error copied while the parse context is current, then the context deleted",
     "safe_error was made in plan_ctx and is read after MemoryContextDelete(plan_ctx)"),
    (CDU, "src/query/cypher/cypher_udf.c",
     "        if (ast == NULL)\n        {\n"
     "            /* The message lives in parse_ctx: copy it before the delete. */\n"
     "            char *parse_error = pstrdup(error_msg ? error_msg : \"parse error\");\n\n"
     "            MemoryContextDelete(parse_ctx);\n",
     "        if (ast == NULL)\n        {\n"
     "            char *parse_error;\n\n"
     "            MemoryContextDelete(parse_ctx);\n"
     "            parse_error = pstrdup(error_msg ? error_msg : \"parse error\");\n",
     "a callee's error message read after the context it was written in is deleted",
     "error_msg was made in parse_ctx and is read after MemoryContextDelete(parse_ctx)"),
    (CDU, "src/query/cypher/cypher_parser.c",
     "    /* The message lives in parse_ctx: build the result before the delete. */\n",
     "    MemoryContextDelete(parse_ctx);\n"
     "    /* The message lives in parse_ctx: build the result before the delete. */\n",
     "a parse tree, the result of a call given the context, read after the context is deleted",
     "pdb_cypher_parse_check: ast was made in parse_ctx"),
    (CDU, "src/query/cypher/cypher_parser.c",
     "    MemoryContextDelete(parse_ctx);\n    pfree(query);\n\n    PG_RETURN_TEXT_P(result);\n",
     "    {\n"
     "        CypherAstNode *again = cypher_parse(query, query_len, parse_ctx, NULL);\n\n"
     "        MemoryContextDelete(parse_ctx);\n"
     "        if (again != NULL && again->type == CYP_AST_QUERY)\n"
     "            elog(LOG, \"parsed twice\");\n"
     "    }\n"
     "    pfree(query);\n\n    PG_RETURN_TEXT_P(result);\n",
     "a parse tree declared with its initializer, read after its context is deleted",
     "pdb_cypher_parse_check: again was made in parse_ctx"),
    (LLC, "src/query/cypher/cypher_query.c",
     "        plan_ctx = AllocSetContextCreate(CurrentMemoryContext,\n",
     "        plan_ctx = AllocSetContextCreate(TopMemoryContext,\n",
     "a statement's plan context made long-lived before the parse and plan that can fail",
     "pdb_cypher_guts: plan_ctx is made under TopMemoryContext into a local variable"),
    (LLC, "src/engine/csr/graph_store.c",
     "    MemoryContext cxt = AllocSetContextCreate(CurrentMemoryContext, \"graph store delta index\",\n",
     "    MemoryContext cxt = AllocSetContextCreate(TopMemoryContext, \"graph store delta index\",\n",
     "a store index made long-lived before it is built",
     "gs_delta_index_build: cxt is made under TopMemoryContext into a local variable"),
    (LLC, "src/engine/csr/graph_store.c",
     "    b->arr = MemoryContextAllocExtended(cxt, (size_t) b->cap * elem, MCXT_ALLOC_HUGE);\n    return b;\n",
     "    b->arr = MemoryContextAllocExtended(cxt, (size_t) b->cap * elem, MCXT_ALLOC_HUGE);\n"
     "    MemoryContextSetParent(b->cxt, TopMemoryContext);\n    return b;\n",
     "a store entry buffer made long-lived before its holder stores it",
     "the result of gs_entbuf_new (which moves its context under TopMemoryContext"),
    (LLC, "src/engine/csr/graph_store.c",
     "    *buf = gs_entbuf_keep(nb);\n",
     "    nb = gs_entbuf_keep(nb);\n    *buf = nb;\n",
     "a kept entry buffer held in a local before it is stored",
     "the result of gs_entbuf_keep (which moves its context under TopMemoryContext"),
    (LLC, "src/query/cypher/cypher_query.c",
     "    entry->plan_ctx = plan_ctx;\n",
     "",
     "a plan context moved under TopMemoryContext with no owner",
     "moves plan_ctx under TopMemoryContext and neither stores nor returns plan_ctx"),
    # check-query-statics.sh: a Cypher engine static left pointing into a failed statement
    ("scripts/check-query-statics.sh", "src/query/cypher/cypher_exec_traverse.c",
     "                    PG_FINALLY();\n                    {\n                        native_bound_rs = saved_rs;\n",
     "                    PG_FINALLY();\n                    {\n                        (void) saved_rs;\n",
     'the bound batch left set when the native chain raises',
     'sets native_bound_rs and does not restore it in PG_FINALLY'),
    ("scripts/check-query-statics.sh", "src/query/cypher/cypher_planner.c",
     "static const CypherPlanNode *plan_push_floor = NULL;\n",
     "static const CypherPlanNode *plan_push_floor = NULL;\nstatic CypherAstNode *refs_excluded_conjunct = NULL;\n",
     'a new static pointer nobody classified',
     'the static pointer refs_excluded_conjunct is not classified'),
    ("scripts/check-query-statics.sh", "src/query/cypher/cypher_planner.c",
     "    g_import_context = NULL;\n    g_import_base_layer = false;\n    g_import_count = imports != NULL ? imports->count : 0;\n\n"
     "    /* cypher_plan_query recurses",
     "    g_import_base_layer = false;\n    g_import_count = imports != NULL ? imports->count : 0;\n\n"
     "    /* cypher_plan_query recurses",
     'the import context taken only after the planner can raise',
     'cypher_plan_query does not clear g_import_context before its first call'),
    ("scripts/check-query-statics.sh", "src/query/cypher/cypher_analyze.c",
     "    g_analyze_outer_hidden = NULL;\n    g_analyze_base_layer = 0;\n",
     "    g_analyze_base_layer = 0;\n",
     "the analyzer's hidden names left set when it raises",
     'cypher_analyze does not clear g_analyze_outer_hidden before its first call'),
    ("scripts/check-query-statics.sh", "src/query/cypher/cypher_exec.c",
     "        cypher_set_window_context(saved_window_ctx);\n",
     "",
     "the window context not restored by the statement's run",
     'no PG_FINALLY in src/query calls cypher_set_window_context'),
    ("scripts/check-query-statics.sh", "src/query/cypher/cypher_planner.c",
     "static const CypherPlanNode *plan_push_floor = NULL;\n",
     "static const CypherPlanNode *plan_push_floor = NULL;\nstatic struct CypherAstNode *struct_typed_static = NULL;\n",
     'a new static pointer declared through its struct tag',
     'the static pointer struct_typed_static is not classified'),
    ("scripts/check-query-statics.sh", "src/query/cypher/cypher_planner.c",
     "static const CypherPlanNode *plan_push_floor = NULL;\n",
     "static const CypherPlanNode *plan_push_floor = NULL;\nstatic char *char_typed_static = NULL;\n",
     'a new static char pointer',
     'the static pointer char_typed_static is not classified'),
    ("scripts/check-query-statics.sh", "src/query/cypher/cypher_planner.c",
     "static const CypherPlanNode *plan_push_floor = NULL;\n",
     "static const CypherPlanNode *plan_push_floor = NULL;\nstatic int scalar_first = 0, *pointer_second = NULL;\n",
     'a static pointer declared second on a line',
     'the static pointer pointer_second is not classified'),
    ("scripts/check-query-statics.sh", "src/query/cypher/cypher_planner.c",
     "static const CypherPlanNode *plan_push_floor = NULL;\n",
     "static const CypherPlanNode *plan_push_floor = NULL;\nstatic CypherAstNode *pointer_array_static[8];\n",
     'a new static array of pointers',
     'the static pointer pointer_array_static is not classified'),
    ("scripts/check-query-statics.sh", "src/query/cypher/cypher_planner.c",
     "static const CypherPlanNode *plan_push_floor = NULL;\n",
     "static const CypherPlanNode *plan_push_floor = NULL;\nstatic struct\n{\n    int n;\n    char **items;\n} pointer_member_static;\n",
     'a new static struct whose members hold pointers',
     'the static pointer pointer_member_static is not classified'),
    ("scripts/check-query-statics.sh", "src/query/cypher/cypher_exec_traverse.c",
     "                    PG_FINALLY();\n                    {\n                        native_bound_rs = saved_rs;\n",
     "                    PG_FINALLY();\n                    {\n                        native_bound_rs = NULL;\n",
     'the bound batch cleared, not restored, when the native chain unwinds',
     'restores native_bound_rs in PG_FINALLY to NULL, not a local'),
    ("scripts/check-query-statics.sh", "src/query/cypher/cypher_exec.c",
     "        cypher_set_window_context(saved_window_ctx);\n",
     "        cypher_set_window_context(NULL);\n",
     "the window context cleared, not restored, by the statement's run",
     'restores window_ctx through cypher_set_window_context(NULL)'),
    ("scripts/check-query-statics.sh", "src/query/cypher/cypher_exec_agg.c",
     "    for (p = exec_agg_func_names; *p != NULL; p++)\n",
     "    exec_agg_func_names[0] = lower;\n    for (p = exec_agg_func_names; *p != NULL; p++)\n",
     'a table listed constant written at run time',
     'exec_agg_func_names is listed constant but is assigned here'),
    # check-filter-alias.sh: a translated destination filter read through an
    # alias its statement does not join
    ("scripts/check-filter-alias.sh", "src/query/cypher/cypher_exec_agg.c",
     "        append_exact_prop_cmp_sql(&frag, node_alias, prop->prop_name, binop->op, 's',",
     "        append_exact_prop_cmp_sql(&frag, \"n\", prop->prop_name, binop->op, 's',",
     "the translator choosing its own alias",
     "holds string literals"),
    ("scripts/check-filter-alias.sh", "src/query/cypher/cypher_exec_agg.c",
     "        filter_sql = try_translate_filter_to_sql(interposed_filter->predicate,\n"
     "                                                 exp->dst_var, \"dst\");",
     "        filter_sql = try_translate_filter_to_sql(interposed_filter->predicate,\n"
     "                                                 exp->dst_var, \"n\");",
     "the chained count's filter read through n while it joins dst",
     "try_count_chained_pushdown (line"),
    ("scripts/check-filter-alias.sh", "src/query/cypher/cypher_exec_agg.c",
     "            filter_sql = try_translate_filter_to_sql(interposed_filter->predicate,\n"
     "                                                      exp->dst_var, \"n\");",
     "            filter_sql = try_translate_filter_to_sql(interposed_filter->predicate,\n"
     "                                                      exp->dst_var, \"dst\");",
     "the grouped count's filter read through dst while its emitters join n",
     "but joins no \"pdb_nodes dst ON\""),
    ("scripts/check-filter-alias.sh", "src/query/cypher/cypher_exec_agg.c",
     "        filter_sql = try_translate_filter_to_sql(interposed_filter->predicate,\n"
     "                                                  exp->dst_var, \"dst\");",
     "        filter_sql = try_translate_filter_to_sql(interposed_filter->predicate,\n"
     "                                                  exp->dst_var, node_alias_of(exp));",
     "an alias passed as an expression the check cannot read",
     "as the alias; pass the"),
    ("scripts/check-filter-alias.sh", "src/query/cypher/cypher_exec_agg.c",
     "            appendStringInfoString(&sql, filter_sql);\n        }\n\n        /* Edge WHERE clause */",
     "            appendStringInfo(&sql, \" %s\", filter_sql);\n        }\n\n        /* Edge WHERE clause */",
     "the fragment appended through a format the check does not read",
     "in a form this check reads"),
    ("scripts/check-filter-alias.sh", "src/query/cypher/cypher_plan.h",
     "    CypherSpatialBox *spatial_box;  /* Geospatial pre-filter on the\n"
     "                                     * destination node (NULL = none). */\n",
     "    CypherSpatialBox *spatial_box;  /* Geospatial pre-filter on the\n"
     "                                     * destination node (NULL = none). */\n"
     "    char           *spatial_filter_sql;\n",
     "a plan node storing SQL text",
     "plan field spatial_filter_sql holds SQL text"),
    ("scripts/check-filter-alias.sh", "src/query/cypher/cypher_planner.c",
     "static bool\ntry_push_geo_predicate(",
     "static char *\nbbox_sql_n(const char *p)\n{\n"
     "    return psprintf(\" AND (n.properties->>%s)::float8 > 0\", p);\n}\n\n"
     "static bool\ntry_push_geo_predicate(",
     "a function returning a fragment under a fixed alias",
     "returns SQL text reading columns through the fixed alias(es) ['n']"),
    ("scripts/check-filter-alias.sh", "src/query/cypher/cypher_exec_traverse.c",
     "        cypher_append_spatial_box_sql(&sql, \"n_dst\", exp->spatial_box);",
     "        cypher_append_spatial_box_sql(&sql, \"n\", exp->spatial_box);",
     "the fusion's destination range rendered under an alias it does not join",
     "under alias n, which it gives no pdb_nodes row"),
    ("scripts/check-filter-alias.sh", "src/query/cypher/cypher_exec.c",
     "        cypher_append_spatial_box_sql(&sql, scan->scan_where_expr ? \"_s\" : \"pdb_nodes\",",
     "        cypher_append_spatial_box_sql(&sql, scan->scan_where_expr ? \"_s\" : \"m\",",
     "the scan's range rendered under an alias its unaliased FROM does not give",
     "under alias m, which it gives no pdb_nodes row"),
    ("scripts/check-filter-alias.sh", "src/query/cypher/cypher_exec_traverse.c",
     "                    cypher_append_spatial_box_sql(&sql, node_alias, e->spatial_box);",
     "                    cypher_append_spatial_box_sql(&sql, edge_alias, e->spatial_box);",
     "the multi-hop range rendered under the hop's relationship alias",
     "which is not formatted to a pattern its file joins as pdb_nodes"),
    ("scripts/check-filter-alias.sh", "src/query/cypher/cypher_exec_helpers.c",
     "        \"(CASE WHEN jsonb_typeof(%s.properties->%s) = 'number'\"",
     "        \"(CASE WHEN jsonb_typeof(n.properties->%s) = 'number'\"",
     "the range's coordinate read through a fixed alias",
     "append_spatial_coord (line"),
    ("scripts/check-filter-alias.sh", "src/query/cypher/cypher_exec_traverse.c",
     "        cypher_append_spatial_box_sql(&sql, \"n_src\", scan->spatial_box);",
     "        cypher_append_spatial_box_sql(&sql, \"n_dst\", scan->spatial_box);",
     "the fusion's source range rendered on the destination",
     "under alias n_dst, which names the other end"),
    ("scripts/check-filter-alias.sh", "src/query/cypher/cypher_exec_traverse.c",
     "        cypher_append_spatial_box_sql(&sql, \"n_dst\", exp->spatial_box);",
     "        cypher_append_spatial_box_sql(&sql, \"n_src\", exp->spatial_box);",
     "the fusion's destination range rendered on the source",
     "under alias n_src, which names the other end"),
    # check-fuzz-step-bound.sh: the parser's interrupt checks, and the fuzz
    # build's step bound on every parse
    (FSB, "src/query/cypher/cypher_lexer.c",
     "    CHECK_FOR_INTERRUPTS();\n\n    skip_whitespace_and_comments(lexer);\n",
     "    skip_whitespace_and_comments(lexer);\n",
     "the lexer scans tokens without an interrupt check",
     "cypher_lexer_next does not call CHECK_FOR_INTERRUPTS()"),
    (FSB, "src/query/cypher/cypher_parser.c",
     "    check_stack_depth();\n    CHECK_FOR_INTERRUPTS();\n",
     "    check_stack_depth();\n",
     "a recursive parser entry point without an interrupt check",
     "parse_clause_inner calls check_stack_depth() but not CHECK_FOR_INTERRUPTS()"),
    (FSB, "fuzz/pg_stubs.h",
     "        if (fuzz_step_limit > 0 && ++fuzz_steps > fuzz_step_limit) \\\n"
     "            fuzz_step_overrun(); \\\n",
     "        (void) 0; \\\n",
     "the fuzz build's interrupt check counts nothing",
     "CHECK_FOR_INTERRUPTS() does not count against fuzz_step_limit"),
    (FSB, "fuzz/fuzz_cypher_expr.c",
     "        fuzz_step_limit = FUZZ_STEP_LIMIT(size);\n",
     "",
     "a parse harness that sets no step bound",
     "fuzz/fuzz_cypher_expr.c: calls the parser without setting fuzz_step_limit"),
    (FSB, "fuzz/pg_stubs.h",
     "#define FUZZ_STEP_LIMIT(size) (64L * (long) (size) + 4096L)\n",
     "#define FUZZ_STEP_LIMIT(size) (640L * (long) (size) + 4096L)\n",
     "a step bound loosened until superlinear parses pass",
     "FUZZ_STEP_LIMIT allows 640 tokens a byte, over 64"),
    # check-plan-search-scope.sh: a predicate of an OPTIONAL MATCH's WHERE
    # placed on the input the pattern shares with the Optional
    ("scripts/check-plan-search-scope.sh", "src/query/cypher/cypher_planner.c",
     "static CypherPlanExpand *\nfind_expand_for_dst_var(CypherPlanNode *plan, const char *var_name,\n                        const CypherAstNode *reads)\n{\n    check_stack_depth();\n    CHECK_FOR_INTERRUPTS();\n\n    if (plan == NULL || plan == plan_push_floor",
     "static CypherPlanExpand *\nfind_expand_for_dst_var(CypherPlanNode *plan, const char *var_name,\n                        const CypherAstNode *reads)\n{\n    check_stack_depth();\n    CHECK_FOR_INTERRUPTS();\n\n    if (plan == NULL",
     "a finder going down into an OPTIONAL MATCH's shared input",
     "find_expand_for_dst_var does not stop at plan_push_floor"),
    ("scripts/check-plan-search-scope.sh", "src/query/cypher/cypher_planner.c",
     "        if (m->optional && input != NULL)\n            plan_push_floor = input;\n",
     "",
     "an OPTIONAL MATCH's WHERE placed with no floor",
     "plan_match does not set plan_push_floor"),
    ("scripts/check-plan-search-scope.sh", "src/query/cypher/cypher_planner.c",
     "            plan_push_floor = node->child;\n        cypher_optimize_plan(node->right_child);",
     "            plan_push_floor = NULL;\n        cypher_optimize_plan(node->right_child);",
     "the Filter pushdown inside an Optional's pattern with no floor",
     "cypher_optimize_plan does not hold plan_push_floor"),
    ("scripts/check-plan-search-scope.sh", "src/query/cypher/cypher_planner.c",
     "    while (walk && walk != plan_push_floor &&\n           walk->tag == CYP_PLAN_EXPAND && chain_len < 16)",
     "    while (walk &&\n           walk->tag == CYP_PLAN_EXPAND && chain_len < 16)",
     "the triadic chain walking into an OPTIONAL MATCH's shared input",
     "triadic closure's Expand chain does not stop"),
    # check-direction-args.sh: a direction or sort order used unchecked
    ("scripts/check-direction-args.sh", "sql/modules/utilities/traversal.sql",
     "    p_direction := _pdb_direction_arg(p_direction, 'outgoing');\n    IF p_direction IN ('outgoing', 'both') THEN\n",
     "    IF p_direction IN ('outgoing', 'both') THEN\n",
     "an adjacency list reading its direction unchecked",
     "pdb_adjacency_list does not pass p_direction to _pdb_direction_arg"),
    ("scripts/check-direction-args.sh", "sql/modules/utilities/traversal.sql",
     "    p_order := pdb_sql_keyword(coalesce(p_order, 'desc'), ARRAY['ASC', 'DESC']);\n",
     "",
     "a top-N reading its sort order unchecked",
     "pdb_topn_nodes does not pass p_order to _pdb_direction_arg"),
    ("scripts/check-direction-args.sh", "src/engine/storage/graph_projection.c",
     "    char   *direction = pdb_direction_text(dir_text, PDB_DIRECTION_WORDS_SHORT);\n",
     "    char   *direction = text_to_cstring(dir_text);\n",
     "a C function reading its direction raw",
     "pdb_mem_project_dijkstra (C pdb_mem_project_dijkstra in src/engine/storage/graph_projection.c) does not read its direction"),
    ("scripts/check-direction-args.sh", "src/engine/algorithms/traversal/dijkstra.c",
     "        direction = pdb_direction_text(direction_text, PDB_DIRECTION_WORDS_LONG);\n    }\n\n    /* Set up return tuple */",
     "        direction = text_to_cstring(direction_text);\n    }\n\n    /* Set up return tuple */",
     "a second direction read raw in a file whose other functions use the reader",
     "pdb_shortest_path_auto copies a text argument into direction without pdb_direction_text"),
    ("scripts/check-direction-args.sh", "src/engine/algorithms/structure/cycle_detection.c",
     "        else if (pg_strcasecmp(dir_str, \"undirected\") != 0)\n            ereport(ERROR,\n                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),\n",
     "        else if (pg_strcasecmp(dir_str, \"undirected\") != 0)\n            ereport(NOTICE,\n                    (errcode(ERRCODE_WARNING),\n",
     "a function with words of its own no longer refusing the rest",
     "pdb_has_cycle (C pdb_has_cycle) is listed in OWN_WORDS but does not refuse"),
    # check-merge-horizons.sh: a creator set's horizons by database
    ("scripts/check-merge-horizons.sh", "src/query/cypher/cypher_merge_lock.c",
     "    return &set->horizon[murmurhash32(dbid ^ murmurhash32(idx)) %",
     "    return &set->horizon[murmurhash32(murmurhash32(idx)) %",
     "one horizon a set for every database",
     "picks a horizon without the database"),
    ("scripts/check-merge-horizons.sh", "src/query/cypher/cypher_merge_lock.c",
     "        merge_horizon_fold(merge_horizon_of(set, slot->dbid), slot->creator);",
     "        merge_horizon_fold(merge_horizon_of(set, p->dbid), slot->creator);",
     "a displaced creator folded into the displacing database's horizon",
     "not folded into its own database's horizon"),
    ("scripts/check-merge-horizons.sh", "src/query/cypher/cypher_merge_lock.c",
     "    if (need_horizon && xmin_full < bound && merge_restart_hides_creator(snap, bound))\n        merge_refuse(true);\n",
     "",
     "a creator prepared before a restart missed by a MERGE under a transaction snapshot",
     "does not ask about a creator prepared before the restart"),
    # check-limited-fusion-jit.sh: the limited fused statement, compiled
    ("scripts/check-limited-fusion-jit.sh", "src/query/cypher/cypher_exec_traverse.c",
     "            ret = spi_execute_without_jit(sql.data, spi_limit);\n        else\n",
     "            ret = SPI_execute(sql.data, true, spi_limit);\n        else\n",
     "the limited fused statement planned with compilation left on",
     "is not run with just-in-time compilation off"),
    # check-siem-fence.sh: the pull's second ask reading the views again
    ("scripts/check-siem-fence.sh", "enterprise/sql/400_audit_siem.sql",
     "              FROM unnest(v_bxids) AS u(x)\n             WHERE u.x IN (SELECT pg_snapshot_xip(pg_current_snapshot()))\n",
     "              FROM pdb_siem_fence_blockers(v_ep.fence_xid) AS u(x)\n",
     "the pull asking the blocker list, and so the views, a second time",
     "asks pdb_siem_fence_blockers other than once"),
    # check-extension-bundle.sh: the enterprise build regenerates its bundle
    ("scripts/check-extension-bundle.sh", "enterprise/Makefile",
     f"all: plexaridb_enterprise--{VER}.sql\n",
     "",
     "a default build that installs the enterprise bundle as it found it",
     "does not make the bundle a prerequisite of all"),
    # check-gate-python-deps.sh: a package the gate imports, unlisted
    ("scripts/check-gate-python-deps.sh", "requirements-dev.txt",
     "psycopg2-binary>=2.9,<3  # import: psycopg2\n",
     "",
     "a package the gate's Python imports left out of the list",
     "  psycopg2 ("),
    ("scripts/check-gate-python-deps.sh", "docker-dev.sh",
     "    if gate_tck_wanted; then\n        (cd \"$(dirname \"$GATE_SELF\")\" && bash scripts/ci/tck-diff.sh --check-python) || return 1\n    fi\n",
     "",
     "the gate reaching its TCK step before asking for the step's Python",
     "must ask tck-diff.sh --check-python"),
    ("scripts/check-gate-python-deps.sh", "tck/requirements.txt",
     "tzdata<2024.2\n",
     "tzdata\n",
     "the TCK's Python requirement without its release bound",
     "must hold tzdata<2024.2"),
    # check-sql-scope-parsing.sh: a policy that tests a setting with IS NULL,
    # which the planner estimates at 0.5%, or a scope function left IMMUTABLE
    ("scripts/check-sql-scope-parsing.sh", "sql/extension/010_sql_functions.sql",
     "            $r$pdb_scope_unset(current_setting('plexaridb.allowed_labels', true))\n",
     "            $r$pdb_scope_names('plexaridb.allowed_labels', current_setting('plexaridb.allowed_labels', true)) IS NULL\n",
     "the label policy testing its setting with IS NULL",
     "a policy tests a setting with IS NULL or = ''"),
    ("scripts/check-sql-scope-parsing.sh", "sql/extension/010_sql_functions.sql",
     "        $r$(pdb_scope_unset(current_setting('plexaridb.current_user_id', true))\n",
     "        $r$(current_setting('plexaridb.current_user_id', true) IS NULL\n",
     "the user-isolation rule testing its setting with IS NULL",
     "a policy tests a setting with IS NULL or = ''"),
    ("scripts/check-sql-scope-parsing.sh", "sql/extension/010_sql_functions.sql",
     "        $r$(pdb_scope_unset(current_setting('plexaridb.current_user_id', true))\n",
     "        $r$(coalesce(current_setting('plexaridb.current_user_id', true), '') = ''\n",
     "the user-isolation rule testing its setting through coalesce",
     "a policy tests a setting with IS NULL or = ''"),
    # check-store-row-security.sh: the policy pass of the key rewrite
    ("scripts/check-store-row-security.sh", "src/engine/tam/tam_keys.c",
     "key_policy_mutator((Node *) rte->securityQuals, NULL);",
     "key_policy_mutator((Node *) query->jointree, NULL);",
     "the policy pass applied to the query's own quals",
     "key_rewrite_policy_quals must apply the policy pass"),
    ("scripts/check-store-row-security.sh", "src/engine/tam/tam_keys.c",
     "        missing_ok->consttype != BOOLOID || !DatumGetBool(missing_ok->constvalue))",
     "        missing_ok->consttype != BOOLOID)",
     "the setting form built for current_setting(name, false), which raises",
     "must match missing_ok true only"),
    ("scripts/check-store-row-security.sh", "src/engine/tam/tam_keys.c",
     "    if (tj->funcid != F_TO_JSONB || tj->funcresulttype != JSONBOID ||",
     "    if (tj->funcresulttype != JSONBOID ||",
     "the setting form built for any jsonb-valued function of current_setting",
     "must match to_jsonb only"),
    ("scripts/check-store-row-security.sh", "src/engine/tam/tam_keys.c",
     "    now = GetConfigOptionByName(cname, NULL, true);",
     "    now = pstrdup(GetConfigOption(cname, true, false));",
     "the setting read without current_setting's privilege check and its empty value",
     "must read the setting as current_setting(name, true) does"),
    ("scripts/check-store-row-security.sh", "src/engine/tam/tam_keys.c",
     "    if (c->setting == NULL || strcmp(c->setting, now) != 0)",
     "    if (c->setting == NULL || c->setting != now)",
     "the setting's cache compared by address",
     "must compare the setting by content"),
    ("scripts/check-store-row-security.sh", "src/engine/tam/tam_keys.c",
     "        if (t->constisnull || t->consttype != TEXTOID)",
     "        if (t->constisnull)",
     "the tenant filter's fold applied to to_jsonb of any constant",
     "must fold only to_jsonb(<text constant>)"),
    ("scripts/check-store-row-security.sh", "sql/extension/002_core_crud.sql",
     "LANGUAGE C STABLE STRICT PARALLEL RESTRICTED COST 5\nSUPPORT pdb_node_key_scan_eq_support;\n\nCOMMENT ON FUNCTION pdb_node_key_scan_eq_setting",
     "LANGUAGE C STABLE PARALLEL RESTRICTED COST 5\nSUPPORT pdb_node_key_scan_eq_support;\n\nCOMMENT ON FUNCTION pdb_node_key_scan_eq_setting",
     "the setting form not STRICT",
     "pdb_node_key_scan_eq_setting: must be STRICT"),
    ("scripts/check-store-row-security.sh", "src/engine/tam/tam_keys.c",
     "jsonb_eq, PG_GETARG_DATUM(0),",
     "jsonb_ne, PG_GETARG_DATUM(0),",
     "the engine's tenant filter computing something other than jsonb's =",
     "must be jsonb's = and nothing else"),
    ("scripts/check-store-row-security.sh", "src/engine/tam/tam_keys.c",
     "    else if (key_is_scan_read(read))",
     "    else if (read != NULL)",
     "the tenant filter's support estimating any call as a key read",
     "must decline a read that is not the key rewrite's"),
    ("scripts/check-store-row-security.sh", "src/engine/tam/tam_keys.c",
     "        if (!IsA(like, Var) || like->varattno != PDB_TAM_NODE_PROPS_ATTNO)",
     "        if (!IsA(like, Var))",
     "the tenant filter's support estimating an arrow over any column",
     "must decline a read of another column"),
    ("scripts/check-store-row-security.sh", "src/engine/tam/tam_keys.c",
     "    if (!key_is_policy_value(value))\n        PG_RETURN_POINTER(NULL);\n    rte = planner_rt_fetch(like->varno",
     "    rte = planner_rt_fetch(like->varno",
     "the tenant filter's support estimating a value that reads a column",
     "pdb_scope_key_eq_support must decline a value that reads a column"),
    ("scripts/check-store-row-security.sh", "src/engine/tam/tam_keys.c",
     "    read = (Node *) linitial(req->args);\n    value = (Node *) lsecond(req->args);",
     "    (void) key_resolve_policy_catalog();\n    read = (Node *) linitial(req->args);\n    value = (Node *) lsecond(req->args);",
     "the tenant filter's support resolving names",
     "resolves names"),
    ("scripts/check-store-row-security.sh", "sql/extension/002_core_crud.sql",
     "LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE\nSUPPORT pdb_scope_key_eq_support;",
     "LANGUAGE C IMMUTABLE STRICT LEAKPROOF PARALLEL SAFE\nSUPPORT pdb_scope_key_eq_support;",
     "the tenant filter declared LEAKPROOF",
     "must not be LEAKPROOF"),
    ("scripts/check-store-row-security.sh", "sql/extension/002_core_crud.sql",
     "LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE\nSUPPORT pdb_scope_key_eq_support;",
     "LANGUAGE C IMMUTABLE PARALLEL SAFE\nSUPPORT pdb_scope_key_eq_support;",
     "the tenant filter not STRICT",
     "must be STRICT, so a missing key"),
    ("scripts/check-store-row-security.sh", "src/query/cypher/cypher_exec.c",
     "\"plexaridb.pdb_scope_key_eq(properties->'tenant_id', \"",
     "\"pdb_scope_key_eq(properties->'tenant_id', \"",
     "the engine naming the tenant filter's function unqualified",
     "the tenant filter must be written"),
    ("scripts/check-store-row-security.sh", "src/query/cypher/cypher_exec.c",
     "psprintf(\"plexaridb.pdb_scope_key_eq(properties->'tenant_id', \"\n                         \"to_jsonb(%s::text))\", q);",
     "psprintf(\"properties->'tenant_id' = to_jsonb(%s::text)\", q);",
     "the engine writing its tenant filter with =",
     "the tenant filter must be written"),
    ("scripts/check-store-row-security.sh", "src/engine/tam/tam_keys.c",
     "    if (like->varlevelsup != 0 || like->varno < 1 ||",
     "    if (like->varno < 1 ||",
     "the tenant filter's support estimating a column of an outer query",
     "must decline a column of an outer query"),
    ("scripts/check-store-row-security.sh", "src/engine/tam/tam_keys.c",
     "        (int) like->varno >= req->root->simple_rel_array_size)",
     "        false)",
     "the tenant filter's support fetching a range-table entry past the planner's",
     "must decline a range-table index past the planner's"),
    ("scripts/check-store-row-security.sh", "src/engine/tam/tam_keys.c",
     "    if (!IsA(key, Const) || key->constisnull || key->consttype != TEXTOID)",
     "    if (!IsA(key, Const) || key->constisnull)",
     "the tenant filter's support taking a key of any type",
     "must decline a key that is not text"),
    ("scripts/check-store-row-security.sh", "src/query/cypher/cypher_exec.c",
     "            char       *q = quote_literal_cstr(plexaridb_tenant_id);",
     "            char       *q = pstrdup(plexaridb_tenant_id);",
     "the tenant value composed without quoting",
     "must reach the filter through quote_literal_cstr"),
    ("scripts/check-store-row-security.sh", "src/engine/tam/tam_keys.c",
     "    if (req->is_join || req->root == NULL",
     "    if (req->root == NULL",
     "the comparison's support function answering a join request",
     "must decline a join request"),
    ("scripts/check-store-row-security.sh", "src/engine/tam/tam_keys.c",
     "        ((Const *) token)->consttype != token_type)\n        PG_RETURN_POINTER(NULL);\n    /* The setting form passes",
     "        false)\n        PG_RETURN_POINTER(NULL);\n    /* The setting form passes",
     "the comparison's support function answering a call without the token",
     "must decline a call without the token"),
    ("scripts/check-store-row-security.sh", "src/engine/tam/tam_keys.c",
     "rte->rtekind != RTE_RELATION || !key_relid_is_node(rte->relid))",
     "rte->rtekind != RTE_RELATION)",
     "the comparison's support function answering for any table",
     "must decline a table that is not a store node table"),
    ("scripts/check-store-row-security.sh", "src/engine/tam/tam_keys.c",
     "    if (!key_is_policy_value(value))\n        PG_RETURN_POINTER(NULL);\n    rte =",
     "    rte =",
     "the comparison's support function estimating a value that reads a column",
     "must decline a value that reads a column"),
    ("scripts/check-store-row-security.sh", "src/engine/tam/tam_keys.c",
     "    if (IsA(node, SubLink) || IsA(node, Query))\n        return node;\n    if (IsA(node, OpExpr))\n    {\n        OpExpr *op = (OpExpr *) node;\n\n        if (op->opno == op_jsonb_eq",
     "    if (IsA(node, OpExpr))\n    {\n        OpExpr *op = (OpExpr *) node;\n\n        if (op->opno == op_jsonb_eq",
     "the policy pass walking into a sublink's query",
     "must stop at a SubLink and a Query"),
    ("scripts/check-store-row-security.sh", "sql/extension/002_core_crud.sql",
     "RETURNS BOOLEAN\nAS 'MODULE_PATHNAME', 'pdb_node_key_scan_eq'\nLANGUAGE C STABLE STRICT PARALLEL RESTRICTED COST 5",
     "RETURNS BOOLEAN\nAS 'MODULE_PATHNAME', 'pdb_node_key_scan_eq'\nLANGUAGE C STABLE PARALLEL RESTRICTED COST 5",
     "the policy comparison's reader not STRICT on its token",
     "pdb_node_key_scan_eq: must be STRICT"),
    ("scripts/check-sql-scope-parsing.sh", "sql/extension/004_cypher_engine.sql",
     "LANGUAGE C STABLE PARALLEL SAFE\nSUPPORT pdb_scope_unset_support;",
     "LANGUAGE C IMMUTABLE PARALLEL SAFE\nSUPPORT pdb_scope_unset_support;",
     "the unset test made IMMUTABLE",
     "pdb_scope_unset must be STABLE PARALLEL SAFE"),
    # check-store-row-security.sh: the store's filter admitting a scope
    # function that is not the extension's own C function
    ("scripts/check-store-row-security.sh", "src/query/cypher/cypher_visibility.c",
     "    ok = ((Form_pg_proc) GETSTRUCT(tup))->prolang == ClanguageId;\n",
     "    ok = true;\n",
     "a scope function admitted whatever its language",
     "vis_scope_fn_oid admits a scope function without checking"),
    # check-store-row-security.sh: the typed count under a caller's masks
    # raising for a changed base, trusting a base that changed under its
    # walk, counting a relationship from both ends, taking masks beside
    # pending writes or after a node write, or masks that judge rows
    ("scripts/check-store-row-security.sh", "src/engine/csr/graph_store.c",
     "    *count = 0;\n    if (!gs_masks_check(m, NULL))\n        return false;\n",
     "    *count = 0;\n    gs_masks_require(m);\n",
     "the typed count raising where the base changed",
     "graph_store_masked_type_count: takes masks without checking them first"),
    ("scripts/check-store-row-security.sh", "src/engine/csr/graph_store.c",
     "    if (!gs_masks_check(m, NULL))\n        return false;\n    *count = n;\n",
     "    *count = n;\n",
     "the typed count answering from a base that changed under its walk",
     "graph_store_masked_type_count: does not hold"),
    ("scripts/check-store-row-security.sh", "src/engine/csr/graph_store.c",
     "            if (gs.neighbor_dirs[j] != 0 || gs.neighbor_types[j] != type_id)\n",
     "            if (gs.neighbor_types[j] != type_id)\n",
     "the typed count taking a relationship at both of its entries",
     "graph_store_masked_type_count: does not hold"),
    ("scripts/check-store-row-security.sh", "src/engine/csr/graph_store.c",
     "            else if (!per_node)\n",
     "            else if (false)\n",
     "masks asked for by verdict alone judging a node on its own row",
     "judges a node on its own row"),
    ("scripts/check-store-row-security.sh", "src/engine/csr/graph_store.c",
     "            if (w >= 0 && w < m->node_count && gs_masks_node(m, w))\n",
     "            if (gs_masks_node(m, w))\n",
     "the typed count taking an entry whose other end the base does not hold",
     "graph_store_masked_type_count: does not hold"),
    ("scripts/check-store-row-security.sh", "src/query/cypher/cypher_exec_agg.c",
     "    counted = graph_store_node_tally_ready_filtered(vis) &&\n        (tid = graph_store_get_edge_type_id(exp->edge_types[0])) >= 0 &&\n",
     "    counted = (tid = graph_store_get_edge_type_id(exp->edge_types[0])) >= 0 &&\n",
     "the typed count under masks of a base its licence was not read from",
     "count_edge_type_masked does not hold, in its order"),
    ("scripts/check-store-row-security.sh", "src/query/cypher/cypher_exec_agg.c",
     "    if (vis == NULL ||\n        !cypher_visibility_store_base_alone(vis) ||\n        !graph_store_node_tally_ready_filtered(vis))\n        return NULL;\n",
     "    if (vis == NULL ||\n        !graph_store_node_tally_ready_filtered(vis))\n        return NULL;\n",
     "the typed count under masks beside pending relationship writes",
     "count_edge_type_masked does not hold, in its order"),
    ("scripts/check-store-row-security.sh", "src/query/cypher/cypher_exec_agg.c",
     "    if (vis == NULL ||\n        !cypher_visibility_store_base_alone(vis) ||\n        !graph_store_node_tally_ready_filtered(vis))\n        return NULL;\n",
     "    if (vis == NULL ||\n        !cypher_visibility_store_base_alone(vis))\n        return NULL;\n",
     "the typed count under masks after a node write",
     "count_edge_type_masked does not hold, in its order"),
    ("scripts/check-store-row-security.sh", "src/query/cypher/cypher_exec_agg.c",
     "    m = gs_visibility_masks_by_verdict(vis);\n",
     "    m = gs_visibility_masks(vis);\n",
     "the typed count building masks that run policies on rows",
     "count_edge_type_masked"),
    # check-fused-cap-steps-aside.sh: the fused scan and hop refusing a
    # result the store's tiers return whole
    ("scripts/check-fused-cap-steps-aside.sh", "src/query/cypher/cypher_exec_traverse.c",
     "            SPI_processed > (uint64) fusion_cap_rows &&\n            plexaridb_expand_csr_topology)\n",
     "            SPI_processed > (uint64) fusion_cap_rows &&\n            !plexaridb_expand_csr_topology)\n",
     "the fused statement refusing past its cap with the store in use",
     "refuses past its cap before it steps aside"),
    # check-bounded-rerun-reads-only.sh: a hop's input run again under a
    # wider bound in a statement that writes
    ("scripts/check-bounded-rerun-reads-only.sh", "src/query/cypher/cypher_exec_traverse.c",
     "    if (want > 0 && ctx->reads_only && exp->base.child != NULL &&",
     "    if (want > 0 && exp->base.child != NULL &&",
     "the bounded run of a hop's input in a statement that writes",
     "without testing ctx->reads_only"),
    # check-merge-lock.sh: a statement of many patterns taking its stripes
    # with no gate in front of them
    ("scripts/check-merge-lock.sh", "src/query/cypher/cypher_merge_lock.c",
     "            merge_gate(keys[first].graph_id, keys[first].tenant);",
     "            (void) 0;",
     "the gate of a bulk MERGE",
     "must take the gate before its first stripe"),
    # check-merge-lock.sh: a tenant taking the graph's gate exclusively
    ("scripts/check-merge-lock.sh", "src/query/cypher/cypher_merge_lock.c",
     "    (void) merge_lock_tag(&tag, tenant != 0 ? ShareLock : ExclusiveLock);",
     "    (void) merge_lock_tag(&tag, ExclusiveLock);",
     "a tenant's bulk MERGE holding the whole graph's gate",
     "in share mode under a tenant"),
    # check-expand-cache-limit.sh: a hop's prepared statement found by
    # whether a LIMIT is present, whatever its count
    ("scripts/check-expand-cache-limit.sh", "src/query/cypher/cypher_exec_traverse.c",
     "    key->limit_hint         = (exp->limit_hint > 0) ? exp->limit_hint : 0;",
     "    key->limit_hint         = (exp->limit_hint > 0) ? 1 : 0;",
     "the hop's plan key holding a flag for the LIMIT",
     "does not hold the LIMIT's count"),
    # check-guc-boot-values.sh: a setting's C variable initialized to a
    # value other than the boot value it is registered with
    ("scripts/check-guc-boot-values.sh", "src/runtime/guc/plexaridb_guc.c",
     "int plexaridb_cypher_max_list_size = 10000000;",
     "int plexaridb_cypher_max_list_size = 1000000;",
     "a setting's C variable starting at a tenth of its boot value",
     "plexaridb_cypher_max_list_size is initialized to 1000000"),
    # check-srf-first-call-context.sh: a set-returning function that closes
    # SPI inside its multi-call section and goes on allocating there, and
    # one that reads its row type before entering that section
    ("scripts/check-srf-first-call-context.sh", "src/engine/algorithms/embedding/node_embedding.c",
     "        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);\n\n        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)",
     "        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)",
     "the row descriptor built in the one-call context SPI_finish() leaves current",
     "SPI_finish() inside the multi-call section is not followed by a switch back"),
    ("scripts/check-srf-first-call-context.sh", "src/engine/algorithms/centrality/article_rank.c",
     "        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);\n        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)\n            elog(ERROR, \"return type must be a row type\");\n",
     "        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)\n            elog(ERROR, \"return type must be a row type\");\n        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);\n",
     "a row type read in the first call's own context and blessed in the multi-call one",
     "get_call_result_type() builds the row descriptor outside"),
    # check-planner-var-add.sh: a planner variable added straight to the
    # table, with no flag for it in var_bound
    ("scripts/check-planner-var-add.sh", "src/query/cypher/cypher_planner.c",
     "        planner_var_add(p, names[j], CYP_VAR_SCALAR);",
     "        cypher_var_table_add(p->vars, names[j], CYP_VAR_SCALAR);",
     "a variable added to the planner's table without growing var_bound",
     "cypher_var_table_add() on the planner's table outside"),
    # check-limit-walk-stops-at-hop.sh: a LIMIT handed to the hops below
    # the first one, which then stop among dead ends
    ("scripts/check-limit-walk-stops-at-hop.sh", "src/query/cypher/cypher_planner.c",
     "                                exp->limit_hint = plan_limit_as_int(adjusted);\n                                walk = NULL;\n",
     "                                exp->limit_hint = plan_limit_as_int(adjusted);\n                                walk = walk->child;\n",
     "the limit walk continuing through a chain of hops",
     "goes on below the hop"),
    ("scripts/check-limit-walk-stops-at-hop.sh", "src/query/cypher/cypher_planner.c",
     "                                if (exp->triadic_pred == NULL)\n                                    exp->limit_hint = plan_limit_as_int(adjusted);\n",
     "                                exp->limit_hint = plan_limit_as_int(adjusted);\n",
     "a hop with a folded closing pattern taking the limit",
     "folded closing pattern takes the limit"),
    ("scripts/check-limit-walk-stops-at-hop.sh", "src/query/cypher/cypher_planner.c",
     "                        if (exp_target->triadic_pred != NULL)\n                            prune_ok = false;\n",
     "",
     "the top-K walk pruning a hop with a folded closing pattern",
     "top-K walk prunes a hop"),
    ("scripts/check-limit-walk-stops-at-hop.sh", "test/fastpath/fastpath_diff.py",
     '    ap.add_argument("--limit-chain-reads", type=int, default=20,',
     '    ap.add_argument("--limit-chain-reads", type=int, default=0,',
     "the dead-end limit family dropped from the differential's default draw",
     "limit_chain family is not drawn"),
    # check-plan-graph-walks.sh: EXPLAIN printing a shared input under
    # every reader, which doubles the output at each OPTIONAL MATCH
    ("scripts/check-plan-graph-walks.sh", "src/query/cypher/cypher_planner.c",
     "    if (!plan_walk_first(node, gen))\n    {\n        /* A later reader of a node printed above: its label only. */\n",
     "    if (false)\n    {\n        /* A later reader of a node printed above: its label only. */\n",
     "EXPLAIN printing a shared input once per reader",
     "plan_print_walk follows a right child without plan_walk_first"),
    # check-plan-reference-walk.sh: a plan node kind with no case in the
    # reference walk, so a variable only that node reads would be pruned
    ("scripts/check-plan-reference-walk.sh", "src/query/cypher/cypher_planner.c",
     "        case CYP_PLAN_LOAD_JSONL:\n        {\n            CypherPlanLoadJsonl *lj = (CypherPlanLoadJsonl *) node;\n"
     "            if (lj->path_expr &&\n                ast_expr_references_var(lj->path_expr->ast_expr, var_name))\n",
     "        {\n            CypherPlanLoadJsonl *lj = (CypherPlanLoadJsonl *) node;\n"
     "            if (lj->path_expr &&\n                ast_expr_references_var(lj->path_expr->ast_expr, var_name))\n",
     "a plan node kind dropped from the reference walk",
     "CYP_PLAN_LOAD_JSONL: no case in plan_references_var_above"),
    # check-plan-graph-walks.sh: a plan walk reading an OPTIONAL MATCH's
    # shared input once per path, and a planner that cannot be cancelled
    ("scripts/check-plan-graph-walks.sh", "src/query/cypher/cypher_planner.c",
     "    if (node == NULL)\n        return;\n    if (!plan_pass_first_visit(node))\n        return;\n\n    column_pruning_at(root, node);",
     "    if (node == NULL)\n        return;\n\n    column_pruning_at(root, node);",
     "column pruning visiting a shared input once per path",
     "optimize_column_pruning follows a right child without"),
    ("scripts/check-plan-graph-walks.sh", "src/query/cypher/cypher_planner.c",
     "plan_subtree_mutates_walk(CypherPlanNode *node, uint64 gen)\n{\n    check_stack_depth();\n    CHECK_FOR_INTERRUPTS();\n    if (node != NULL && !plan_walk_first(node, gen))\n        return false;\n",
     "plan_subtree_mutates_walk(CypherPlanNode *node, uint64 gen)\n{\n    check_stack_depth();\n    CHECK_FOR_INTERRUPTS();\n",
     "a question walk reading a shared input once per path",
     "plan_subtree_mutates_walk follows a right child without"),
    ("scripts/check-plan-graph-walks.sh", "src/query/cypher/cypher_planner.c",
     "        if (plexaridb_opt_index_aware)\n            PLAN_PASS(optimize_index_aware(result));\n\n",
     "        if (plexaridb_opt_index_aware)\n            optimize_index_aware(result);\n\n",
     "a pass run outside PLAN_PASS",
     "calls the pass optimize_index_aware outside PLAN_PASS"),
    ("scripts/check-plan-graph-walks.sh", "src/query/cypher/cypher_planner.c",
     "            PLAN_PASS(optimize_dead_variables(result, result, parents));",
     "            PLAN_PASS(optimize_dead_variables(result, result, NULL));",
     "dead variables deciding without the plan's parents",
     "does not hand optimize_dead_variables"),
    ("scripts/check-plan-graph-walks.sh", "src/query/cypher/cypher_planner.c",
     "        while (walk != NULL && asked < SKIP_DST_CHAIN_MAX)",
     "        while (walk != NULL)",
     "property pruning asking about every Expand of a chain",
     "a chain of n hops costs n^3"),
    ("scripts/check-plan-graph-walks.sh", "src/query/cypher/cypher_planner.c",
     "            path = lappend(path, n);",
     "            path = lcons(n, path);",
     "a list built from the front in the planner",
     "lcons in the planner"),
    ("scripts/check-plan-graph-walks.sh", "src/query/cypher/cypher_analyze.c",
     "expr_is_pure_literal(CypherAstNode *expr)\n{\n    check_stack_depth();\n    CHECK_FOR_INTERRUPTS();\n",
     "expr_is_pure_literal(CypherAstNode *expr)\n{\n    check_stack_depth();\n",
     "an analyser recursion without an interrupt check",
     "check_stack_depth() without CHECK_FOR_INTERRUPTS()"),
    # check-am-rls-lock.sh: a way into the graph's rows past the record's lock
    ("scripts/check-am-rls-lock.sh", TAM,
     '    pdb_rls_lock_refuse(rel, "insert into");\n    kind = pdb_store_relation_require(rel, "An INSERT");',
     '    kind = pdb_store_relation_require(rel, "An INSERT");',
     "an insert without the row-security record's lock",
     ".tuple_insert = pdb_tam_tuple_insert reaches the graph's rows"),
    ("scripts/check-am-rls-lock.sh", "scripts/check-am-rls-lock.sh",
     '    "slot_callbacks": "names the slot type; reads no row",',
     '    "slot_callbacks": "names the slot type; reads no row",\n    "scan_shortcut": "gone",',
     "an exemption for an entry the method no longer has",
     "the exemption for .scan_shortcut names no entry"),
    ("scripts/check-am-rls-lock.sh", PD,
     "    if (pdb_rls_lock_holds())\n    {\n        restricts_by_privilege = false;\n        return true;\n    }\n    if (superuser())",
     "    if (superuser())",
     "the store gate not asking the lock",
     "pdb_row_security_restricts must ask pdb_rls_lock_holds()"),
    ("scripts/check-am-rls-lock.sh", VISC,
     "    if (pdb_rls_lock_holds())\n        return NULL;\n",
     "",
     "the policy-judging reader serving a locked graph",
     "cypher_visibility_build must decline"),
    ("scripts/check-am-rls-lock.sh", TAM,
     '    pdb_rls_lock_refuse(rel, "fetch from");\n    kind = pdb_store_relation_require(rel, "An index fetch");',
     '    if (!IsParallelWorker())\n        pdb_rls_lock_refuse(rel, "fetch from");\n    kind = pdb_store_relation_require(rel, "An index fetch");',
     "an index fetch that skips the lock in a parallel worker",
     ".index_fetch_begin = pdb_tam_index_fetch_begin skips pdb_rls_lock_refuse() in a parallel worker"),
    ("scripts/check-am-rls-lock.sh", TAM,
     '    if (!(flags & SO_TYPE_ANALYZE))\n        pdb_rls_lock_refuse(rel, "scan");',
     '    if (IsParallelWorker())\n        return pdb_tam_scan_begin_worker(rel, snapshot, pscan, flags);\n    if (!(flags & SO_TYPE_ANALYZE))\n        pdb_rls_lock_refuse(rel, "scan");',
     "a scan that returns early in a parallel worker, before the lock",
     ".scan_begin = pdb_tam_scan_begin skips pdb_rls_lock_refuse() in a parallel worker"),
    # check-dump-carrier.sh: a restore or a dump without a check it rests on
    ("scripts/check-dump-carrier.sh", "src/engine/storage/graph_dump.c",
     "                            gd_text(TextDatumGetCString(d)))));",
     "                            TextDatumGetCString(d))));",
     "a warning quoting the stream's relationship type names as they came",
     "a message quotes a text read from a query without gd_text or gd_name"),
    ("scripts/check-dump-carrier.sh", "src/engine/storage/graph_dump.c",
     "            err->detail = gd_text(err->detail);\n",
     "",
     "an apply error raised again with its detail as the stream wrote it",
     "raises the apply's error with its detail unescaped"),
    ("scripts/check-dump-carrier.sh", "src/engine/storage/graph_dump.c",
     "        gd_apply_escaped(end_body);\n    }\n    PG_FINALLY();",
     "        gd_apply_stream(end_body);\n    }\n    PG_FINALLY();",
     "the apply run without the escaping of its errors",
     "only gd_apply_escaped"),
    ("scripts/check-dump-carrier.sh", "src/engine/storage/graph_dump.c",
     "    gd_check(gd_after_check, end_body);\n",
     "",
     "a restore that writes what the stream says without comparing what it derived",
     "gd_apply_stream does not compare the derived rows with the stream"),
    ("scripts/check-dump-carrier.sh", "src/engine/storage/graph_dump.c",
     '    " WHEN EXISTS (SELECT edge_id, graph_id FROM x"\n'
     '    "              EXCEPT SELECT edge_id, graph_id FROM plexaridb.pdb_edge_scope) THEN"\n',
     '    " WHEN false THEN"\n',
     "a compare of the edge scope in one direction only",
     "gd_after_check does not compare pdb_edge_scope with the stream both ways"),
    ("scripts/check-dump-carrier.sh", "src/engine/storage/graph_dump.c",
     '    " WHEN EXISTS (SELECT graph_id, source_schema, source_table, source_pk, node_id, deleted_at"\n'
     '    "                FROM plexaridb.pdb_mapped_node_map"\n'
     '    "              EXCEPT SELECT graph_id, source_schema, source_table, source_pk, node_id,"\n'
     '    "                            deleted_at FROM nm) THEN"\n'
     '    "   \'the restore holds a node-map row the stream does not\'"\n',
     "",
     "a compare of the node map in one direction only",
     "gd_after_check does not compare pdb_mapped_node_map with the stream both ways"),
    ("scripts/check-dump-carrier.sh", "src/engine/storage/graph_dump.c",
     "    /* Under the scan's snapshot, as every read of the stream is; asked again\n"
     "     * before the end row. */\n"
     "    graph_store_refuse_waiting_nodes(GetActiveSnapshot(), false, \"the graph cannot be dumped\");\n",
     "",
     "a dump that leaves the nodes in pdb_nodes_staging out",
     "gd_scan_begin does not call graph_store_refuse_waiting_nodes()"),
    ("scripts/check-dump-carrier.sh", "src/engine/storage/graph_dump.c",
     "    graph_store_refuse_waiting_nodes(NULL, true, \"a graph cannot be restored\");\n",
     "",
     "a restore into a database whose waiting nodes would overwrite it later",
     "gd_apply_stream does not call graph_store_refuse_waiting_nodes() before it writes"),
    ("scripts/check-dump-carrier.sh", "src/engine/storage/graph_dump.c",
     "    gd_resolve_registration();\n",
     "",
     "a restore that writes a registered graph's rows without its registration resolved",
     "gd_apply_stream does not resolve the registrations"),
    ("scripts/check-dump-carrier.sh", "src/engine/storage/graph_dump.c",
     "    nspname = get_namespace_name(relnsp);\n",
     "    nspname = get_namespace_name(OidIsValid(get_namespace_oid(\"public\", true)) ? relnsp : relnsp);\n",
     "a second function that looks a name up",
     "gd_registration_problem looks a name up (get_namespace_oid)"),
    ("scripts/check-dump-carrier.sh", "src/engine/storage/graph_dump.c",
     '"       r.from_schema, r.from_table, r.properties_sources, $2, $3, $4, $5, false"',
     '"       r.from_schema, r.from_table, r.properties_sources, $2, $3, $4, $5, true"',
     "a restored registration written as verified",
     "gd_resolve_registration does not write its mappings unverified"),
    ("scripts/check-dump-carrier.sh", "src/engine/storage/graph_dump.c",
     "    PG_FINALLY();\n    {\n        AtEOXact_GUC(false, nest);\n    }\n",
     "    PG_FINALLY();\n    {\n    }\n",
     "a sync flag left on after the restore's writes",
     "gd_write_graph_rows does not hold the sync flag to a nesting level of its own"),
    ("scripts/check-dump-carrier.sh", "src/engine/storage/graph_dump.c",
     "    /* The registrations, before the rows of their graphs. */\n",
     "    /* The registrations, before the rows of their graphs. */\n"
     "    (void) set_config_option(\"plexaridb.mapped_sync_in_progress\", \"on\", PGC_SUSET,\n"
     "                             PGC_S_SESSION, GUC_ACTION_SAVE, true, 0, false);\n",
     "the sync flag set on around the resolution",
     "gd_apply_stream sets plexaridb.mapped_sync_in_progress on"),
    ("scripts/check-dump-carrier.sh", "src/engine/storage/mapped_graph_owner.c",
     '    if (strcmp(action, "verify") != 0)\n        require_verified(graph_id);\n',
     "",
     "a sync or refresh of a graph a restore brought back, before its verify",
     "as_owner_run does not refuse an unverified graph"),
    ("scripts/check-dump-carrier.sh", "src/engine/storage/mapped_graph_owner.c",
     "AND NOT uv.verified",
     "AND uv.verified IS NULL",
     "a worker that refreshes a graph a restore brought back",
     "pdb_mapped_refresh_isolated tries an unverified graph"),
    ("scripts/check-dump-carrier.sh", "src/engine/tam/tam_external.c",
     "    ext_require_verified(m);\n\n    /* Bring m->restricts",
     "    /* Bring m->restricts",
     "a topology value read from a source a restore resolved, before its verify",
     "ext_source_run reaches a source of an unverified graph"),
    ("scripts/check-dump-carrier.sh", "sql/extension/012_mapped_graph.sql",
     "    PERFORM _pdb_mapped_require_verified(NULL);\n",
     "",
     "a store build inside a sync of an unverified graph",
     "_pdb_mapped_build_if_behind does not refuse an unverified graph"),
    ("scripts/check-dump-carrier.sh", "sql/extension/016_mapped_graph_incremental.sql",
     "    IF _pdb_mapped_verified(v_graph_id) THEN\n        PERFORM _pdb_mapped_note_pending();\n    END IF;\n",
     "    PERFORM _pdb_mapped_note_pending();\n",
     "a change-log trigger that wakes a worker for an unverified graph",
     "wakes a worker for an unverified graph"),
    ("scripts/check-dump-carrier.sh", "sql/modules/advanced/hooks.sql",
     "    IF _pdb_graph_dump_applying() THEN\n        RETURN;\n    END IF;\n",
     "",
     "user graph hooks run again for a restore's writes",
     "_pdb_dispatch_hooks runs the user's hooks for a restore's writes"),
    ("scripts/check-dump-carrier.sh", "src/engine/storage/graph_dump.c",
     "    /* Again at every fetch: a cursor over the table outlives a SET ROLE. */\n    gd_require_reader();\n",
     "    /* Again at every fetch: a cursor over the table outlives a SET ROLE. */\n",
     "a fetch that does not ask who reads",
     "gd_fetch does not call gd_require_reader()"),
    ("scripts/check-dump-carrier.sh", "src/engine/storage/graph_dump.c",
     '    {"plexaridb.tenant_id", ""},\n',
     "",
     "a restore that keeps the session's tenant",
     "gd_scope_settings does not set back plexaridb.tenant_id"),
    ("scripts/check-dump-carrier.sh", "src/engine/storage/graph_dump.c",
     "    \" WHEN EXISTS (SELECT 1 FROM plexaridb.pdb_node_graphs) THEN 'a named-graph membership'\"\n",
     "",
     "a restore into a target that already holds memberships",
     "gd_target_check does not refuse a target holding a row of pdb_node_graphs"),
    # check-store-narrows.sh: the store is not asked under row security
    ("scripts/check-store-narrows.sh", "src/query/cypher/cypher_exec_helpers.h",
     "    return !pdb_row_security_restricts();\n}\n",
     "    return true;\n}\n",
     "the store's ids narrowing a scan under row security",
     "pdb_ctx_store_narrows is not the function this rule holds"),
    # check-store-narrows.sh: an inverted condition is not the test
    ("scripts/check-store-narrows.sh", "src/query/cypher/cypher_exec_helpers.h",
     "    if (cypher_exec_scope_active(ctx) || pdb_ctx_graph(ctx) != 1)\n        return false;\n    return !pdb_row_security_restricts();\n",
     "    if (!cypher_exec_scope_active(ctx) || pdb_ctx_graph(ctx) != 1)\n        return false;\n    return !pdb_row_security_restricts();\n",
     "the store's ids narrowing a scan only when a statement scope is active",
     "pdb_ctx_store_narrows is not the function this rule holds"),
    # check-store-narrows.sh: a tier with no scope clause does not take the weaker test
    ("scripts/check-store-narrows.sh", "src/query/cypher/cypher_exec_traverse.c",
     "    if (pdb_ctx_default_graph(ctx) &&\n        (eN->dst_inline_props != NULL || eN->dst_where_expr != NULL))\n",
     "    if (pdb_ctx_store_narrows(ctx) &&\n        (eN->dst_inline_props != NULL || eN->dst_where_expr != NULL))\n",
     "a chain's terminal narrowed by the store beside a named graph",
     "is not a listed site"),
    # check-store-narrows.sh: a MERGE's kept plan takes the pairs' nodes only where the store may narrow
    ("scripts/check-store-narrows.sh", MUTC,
     "            asked = pinned && (narrows || named);\n",
     "            asked = pinned;\n",
     "a node MERGE handing the pairs' nodes to its kept plan in a named graph",
     "a node MERGE hands the pairs' nodes to its kept plan without"),
    # check-store-narrows.sh: the store is not asked for an id's nodes in a named graph
    ("scripts/check-store-narrows.sh", "src/query/cypher/cypher_exec_traverse.c",
     "        else if (tlabel != NULL && pdb_ctx_store_narrows(ctx) &&\n",
     "        else if (tlabel != NULL &&\n",
     "a shortest path's target in a named graph resolved from the default graph's store",
     "the guard of a store lookup is not the one this rule holds"),
    # check-store-narrows.sh: an inverted guard is not the guard
    ("scripts/check-store-narrows.sh", "src/query/cypher/cypher_exec.c",
     "                if (pdb_ctx_store_narrows(ctx))\n                    map_resolved = pdb_hot_id_probe_resolve(",
     "                if (!pdb_ctx_store_narrows(ctx))\n                    map_resolved = pdb_hot_id_probe_resolve(",
     "the store asked for an id's nodes exactly where it may not narrow",
     "the guard of a store lookup is not the one this rule holds"),
    # check-store-narrows.sh: a MERGE's direct read tests no membership
    ("scripts/check-store-narrows.sh", MUTC,
     "        !pdb_ctx_default_graph(ctx) || pdb_session_restricted() ||\n        pdb_tenant_active() || pdb_external_graph(1) ||",
     "        pdb_session_restricted() ||\n        pdb_tenant_active() || pdb_external_graph(1) ||",
     "a node MERGE reading and locking its match directly beside a named graph",
     "the guard of a store lookup is not the one this rule holds"),
    # check-store-narrows.sh: a reader that takes the ids as its answer never asks for every graph's nodes
    ("scripts/check-store-narrows.sh", "src/query/cypher/cypher_exec_helpers.c",
     "    if (!pdb_hot_id_probe_resolve(label, map_id, &rids, &nrids))\n",
     "    if (!pdb_hot_id_probe_resolve_ex(label, map_id, true, &rids, &nrids))\n",
     "a reader answering with the node of another graph that holds the id",
     "as pdb_hot_id_probe_resolve_ex's any_graph"),
    # check-store-narrows.sh: the named test declines under row security
    ("scripts/check-store-narrows.sh", "src/query/cypher/cypher_exec_helpers.h",
     "        pdb_external_graph(pdb_ctx_graph(ctx)) || pdb_external_graph(1))\n        return false;\n    return !pdb_row_security_restricts();\n",
     "        pdb_external_graph(pdb_ctx_graph(ctx)) || pdb_external_graph(1))\n        return false;\n    return true;\n",
     "the store asked inside a named graph for a role row security binds",
     "pdb_ctx_store_narrows_named is not the function this rule holds"),
    # check-store-narrows.sh: the default graph's constraint keys never answer for a named graph
    ("scripts/check-store-narrows.sh", "src/query/cypher/cypher_exec_helpers.c",
     "        if (!use_keys || any_graph ||\n",
     "        if (!use_keys ||\n",
     "a named graph's lookup narrowed by the default graph's constraint keys",
     "scan_pairs_ids may ask the default graph's constraint keys"),
    # check-store-narrows.sh: the top-k reader keeps the default-graph test
    ("scripts/check-store-narrows.sh", "src/engine/csr/graph_store.c",
     "idxs[desc ? n - 1 - i : i], NULL, false);",
     "idxs[desc ? n - 1 - i : i], NULL, true);",
     "the first k by a key's value drawn from the nodes of every graph",
     "as gs_pairs_use_base's any_graph"),
    # check-store-narrows.sh: the named test is used only where the SQL tests the graph's membership
    ("scripts/check-store-narrows.sh", "src/query/cypher/cypher_exec_traverse.c",
     "    if (pdb_ctx_default_graph(ctx) &&\n        (eN->dst_inline_props != NULL || eN->dst_where_expr != NULL))\n",
     "    if ((pdb_ctx_default_graph(ctx) || pdb_ctx_store_narrows_named(ctx)) &&\n        (eN->dst_inline_props != NULL || eN->dst_where_expr != NULL))\n",
     "a chain's terminal, whose SQL tests no membership, narrowed inside a named graph",
     "uses pdb_ctx_store_narrows_named and is not a listed site"),
    # check-store-narrows.sh: a shortest path's target asks for every graph's nodes only under the named test
    ("scripts/check-store-narrows.sh", "src/query/cypher/cypher_exec_traverse.c",
     "        if (tlabel != NULL && pdb_ctx_store_narrows_named(ctx) &&\n",
     "        if (tlabel != NULL &&\n",
     "a shortest path's target asking for the nodes of every graph in the default graph and under row security",
     "as pdb_hot_id_probe_resolve_ex's any_graph"),
    # check-store-narrows.sh: any_graph is only ever handed down, never set
    ("scripts/check-store-narrows.sh", "src/query/cypher/cypher_exec_helpers.c",
     "    bool    external = !any_graph && pdb_external_graph(1);\n",
     "    bool    external = !any_graph && pdb_external_graph(1);\n\n    any_graph = true;\n",
     "every lookup asking for the nodes of every graph",
     "any_graph is assigned"),
    # check-store-narrows.sh: the default graph's id lookup keeps the default-graph test
    ("scripts/check-store-narrows.sh", "src/query/cypher/cypher_exec.c",
     "                if (pdb_ctx_store_narrows(ctx))\n                    map_resolved = pdb_hot_id_probe_resolve(probe_label, map_probe_id,\n",
     "                if (pdb_ctx_store_narrows(ctx))\n                    map_resolved = pdb_hot_id_probe_resolve_ex(probe_label, map_probe_id, true,\n",
     "the default graph's id lookup naming the nodes of every graph",
     "as pdb_hot_id_probe_resolve_ex's any_graph"),
    # check-store-narrows.sh: a named site asks the store only after its scope clause
    ("scripts/check-store-narrows.sh", "src/query/cypher/cypher_exec_traverse.c",
     "    initStringInfo(&sql);\n    appendStringInfoString(&sql, \"SELECT node_id FROM pdb_nodes WHERE true\");\n    cypher_scope_clause(&sql, \"pdb_nodes\", PDB_SCOPE_NODE, ctx);\n",
     "    initStringInfo(&sql);\n    appendStringInfoString(&sql, \"SELECT node_id FROM pdb_nodes WHERE true\");\n",
     "a shortest path's target asking for every graph's nodes in SQL with no membership test",
     "asks the store for every graph's nodes before it"),
    # check-store-narrows.sh: the variable holding the named test holds nothing else
    ("scripts/check-store-narrows.sh", MUTC,
     "                named = pdb_ctx_store_narrows_named(ctx);\n",
     "                named = true;\n",
     "every node MERGE outside the default graph asking for the nodes of every graph",
     "assigned something other than the test's result"),
    # check-mapped-graph-name.sh: the feature has one name
    ("scripts/check-mapped-graph-name.sh", "docs/src/content/docs/concepts/mapped-graph.md",
     "title: Mapped Graph\n",
     "title: Adaptive Graph\n",
     "a page that calls a mapped graph by its old name",
     "these lines use the old name"),
    # check-playbook-classes.sh: every class named has a section in the playbook
    ("scripts/check-playbook-classes.sh", "docs/security/playbook.md",
     "## SEC-12 \u2014 malloc/calloc with no NULL check\n",
     "## malloc/calloc with no NULL check\n",
     "a playbook section that lost its identifier while the tree still names it",
     "name a class that has no section"),
    # check-gate-scope.sh: only the documentation gate leaves mutations out
    ("scripts/check-gate-scope.sh", "scripts/check-rule-teeth.sh",
     'if os.environ.get("GATE_' + 'DOCS_RUN"):\n', "if True:\n",
     "the whole gate applying only the mutations of prose files",
     "applies only the mutations of prose files outside the documentation gate"),
    # check-gate-python-tests.sh: the gate runs the enterprise tree's tests it finds
    ("scripts/check-gate-python-tests.sh", "docker-dev.sh",
     '              python3 -m pytest "${enterprise_tests[@]}" -q --no-header; }; then\n',
     '              true; }; then\n',
     "the gate finding the enterprise tree's Python tests and running none of them",
     "no longer finds and runs the test_*.py files under enterprise/"),
]
# Not every tree holds every file a mutation names.  The core alone carries
# no enterprise/ nor the tests that need it, and with the enterprise
# extension's tree laid over it there are still files only the tree both
# came from held (its specs/).  A mutation of such a file goes, with the
# helper mutations applied with it.  Only such a file may be missing: a
# mutation of any other file that is not here is an error, since a file of
# this tree that was renamed or removed would otherwise take its rule's
# test with it and no one would be told.
MAY_BE_ABSENT = ("enterprise/", "specs/")
MAY_BE_ABSENT_FILES = {
    "bench/micro/bench_siem_forward_throughput.sh",
    "test/isolation/expected/break_glass_cap.out",
    "test/sql/plexaridb_enterprise_capabilities.sql",
    "test/sql/plexaridb_enterprise_definers.sql",
    "test/sql/plexaridb_license_ungated.sql",
    "test/sql/plexaridb_rbac.sql",
}
# check-host-lock.sh tries the lock only where it can: the lock itself with
# the flock program, and the name of the run waited for with Linux's /proc.
# check-rule-teeth-clock.sh can tell that mutations are left out for no
# reason only where none has to be.  On a host without them these rules pass
# the mutations below, so they are left out there, and the last line says how
# many; the text each replaces must still be there all the same.  By the
# finding each expects.
FLOCK = shutil.which("flock") is not None
NEEDS_OF_HOST = {
    "a second command did not wait for the first": FLOCK,
    "a command under the lock waited for itself": FLOCK,
    "another user cannot read a lock file made under umask 077": FLOCK,
    "the file the lock's name links to was written to": FLOCK,
    "the waiting command did not name the process it waited for":
        FLOCK and os.path.isdir("/proc/self/fdinfo"),
    "leaves mutations out on a host that can run their tests":
        FLOCK and os.path.isdir("/proc/self/fdinfo"),
}
unknown = set(NEEDS_OF_HOST) - {m[5] for m in MUTATIONS}
if unknown:
    print("check-rule-teeth: NEEDS_OF_HOST names findings no mutation expects: " + "; ".join(sorted(unknown)))
    sys.exit(1)
only = os.environ.get("RULE_TEETH_ONLY")
left_out = 0
kept, group, lost = [], [], set()
for m in MUTATIONS:
    group.append(m)
    if m[4] is not None:
        gone = [g[1] for g in group if not os.path.exists(os.path.join(root, g[1]))]
        lost.update(f for f in gone
                    if not f.startswith(MAY_BE_ABSENT) and f not in MAY_BE_ABSENT_FILES)
        if not NEEDS_OF_HOST.get(m[5], True):
            # With RULE_TEETH_ONLY, another rule's are neither counted nor read.
            if only in (None, "", m[0]):
                left_out += 1
                for g in group:
                    if g[2] not in open(os.path.join(root, g[1]), encoding="utf-8").read():
                        print(f"check-rule-teeth: stale mutation ({g[4] or 'helper'}): {g[1]} no longer has "
                              f"{g[2].strip()[:60]!r}: update the teeth")
                        sys.exit(1)
        elif not gone:
            kept.extend(group)
        group = []
if lost:
    print("check-rule-teeth: a mutation names a file this tree does not hold "
          "(renamed or removed? move the mutation with it):")
    for f in sorted(lost):
        print(f"  {f}")
    sys.exit(1)
MUTATIONS = kept + group
if only:
    MUTATIONS = [m for m in MUTATIONS if m[0] == only]
    if not MUTATIONS:
        print(f"check-rule-teeth: RULE_TEETH_ONLY names {only!r}, which no mutation is for")
        sys.exit(1)
# The documentation gate (docker-dev.sh check --docs sets GATE_DOCS_RUN)
# runs only for a change to the prose scripts/ci/gate-scope.sh lists, and
# such a change can make stale only a mutation of one of those files.  So
# there the mutations of prose are applied and the rest are left to the
# whole gate, which the change meets when it merges.  A group stays when
# any of its mutations names a prose file.
if os.environ.get("GATE_DOCS_RUN"):
    def is_prose(path):
        r = subprocess.run(["bash", os.path.join(root, "scripts/ci/gate-scope.sh"), "--paths"],
                           input=path + "\n", capture_output=True, text=True)
        return r.returncode == 0 and r.stdout.strip() == "docs"
    prose = {f for f in {m[1] for m in MUTATIONS} if is_prose(f)}
    kept, group = [], []
    for m in MUTATIONS:
        group.append(m)
        if m[4] is not None:
            if any(g[1] in prose for g in group):
                kept.extend(group)
            group = []
    MUTATIONS = kept
# The copy of the tree, and its working copies beside it (<copy>.w), are
# about a gigabyte and a half.  A run removes them when it ends, however it
# ends: normally, on an error, or on SIGTERM, SIGINT or SIGHUP, which a gate
# cut short or a stopped session sends.  A signal removes them at once and
# exits without waiting for the rules still running in the worker threads,
# since whoever sent it may follow with SIGKILL.  Only SIGKILL, or the
# machine going down, can leave a copy, so beside each copy its run's
# process id is written (<copy>.owner, outside the tree the rules read) and
# a run starting removes every copy whose run is
# gone.  Lanes run this check at the same moment, so a copy whose run is
# alive is never touched; a copy with no .owner, from before the id was
# written, is removed once it is a day old.
def remove_copy(path):
    shutil.rmtree(path, ignore_errors=True)
    shutil.rmtree(path + ".w", ignore_errors=True)
    try:
        os.unlink(path + ".owner")
    except OSError:
        pass


def run_gone(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    except PermissionError:
        return False
    return False


def sweep_stale_copies():
    base = tempfile.gettempdir()
    for name in os.listdir(base):
        path = os.path.join(base, name)
        if (not name.startswith("rule-teeth-") or name.endswith(".w")
                or not os.path.isdir(path) or os.stat(path).st_uid != os.getuid()):
            continue
        try:
            with open(path + ".owner", encoding="utf-8") as f:
                stale = run_gone(int(f.read().strip()))
        except (OSError, ValueError):
            stale = time.time() - os.stat(path).st_mtime > 86400
        if stale:
            remove_copy(path)


sweep_stale_copies()
tmp = tempfile.mkdtemp(prefix="rule-teeth-")
with open(tmp + ".owner", "w", encoding="utf-8") as f:
    f.write(str(os.getpid()))


def stop(signum, frame):
    remove_copy(tmp)
    os._exit(128 + signum)


for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
    signal.signal(sig, stop)
try:
    files = subprocess.run(["git", "-C", root, "ls-files", "-z"], capture_output=True,
                           env={k: v for k, v in os.environ.items()
                                if k not in ("GIT_DIR", "GIT_INDEX_FILE", "GIT_WORK_TREE")}
                           ).stdout.split(b"\0")
    for f in files:
        f = f.decode()
        if not f or f.startswith(".internal/") or not os.path.isfile(os.path.join(root, f)):
            continue
        dst = os.path.join(tmp, f)
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        shutil.copy2(os.path.join(root, f), dst)
    genv = {k: v for k, v in os.environ.items()
            if k not in ("GIT_DIR", "GIT_INDEX_FILE", "GIT_WORK_TREE")}
    subprocess.run(["git", "init", "-q", tmp], check=True, env=genv)
    # --force: the copy holds exactly the tracked files, some of them under a
    # .gitignore pattern (benchmark runs, generated lists); a plain add would
    # leave those out and the rules would read a different tree.
    subprocess.run(["git", "-C", tmp, "add", "-A", "--force"], check=True, capture_output=True,
                   env=genv)

    # GATE_VERDICTS is left out too: a rule run here on a mutated copy is
    # no verdict on the tree, and a note it wrote (a planted finding's
    # count) would reach the gate's summary as if it were.
    env = {k: v for k, v in os.environ.items()
           if k not in ("GIT_DIR", "GIT_INDEX_FILE", "GIT_WORK_TREE", "GATE_VERDICTS")}

    # The copy is a repository of its own with no docker-compose.override.yml
    # (the file is not tracked), so scripts/pdb-env.sh run there would answer
    # the default container, which runs the main checkout's build, and a rule
    # that reads the installed extension would judge this tree against
    # another tree's.  The container is therefore decided once, here, by the
    # real tree's resolver under the caller's environment, and handed to
    # every rule; a tree whose resolver refuses (a git worktree with no
    # container of its own) stops the run.  Then the copy's resolver is asked
    # under the environment the rules get, and any other answer fails: that
    # is the check that the copies reach the container this tree does.
    def container_of(tree, e):
        r = subprocess.run(["bash", os.path.join(tree, "scripts/pdb-env.sh")],
                           capture_output=True, text=True, cwd=tree, env=e)
        m = re.search(r"^PDB_CONTAINER=(.+)$", r.stdout, re.M)
        return (m.group(1) if r.returncode == 0 and m else None), r.stderr.strip()

    container, why = container_of(root, env)
    if container is None:
        print("check-rule-teeth: scripts/pdb-env.sh names no container for this tree, "
              "so the rules that read the installed extension have none to read:\n  "
              + (why or "it printed no PDB_CONTAINER line"))
        sys.exit(2)
    env["PDB_CONTAINER"] = container
    in_copy, _ = container_of(tmp, env)
    if in_copy != container:
        print(f"check-rule-teeth: a rule run in the copy of the tree would reach the "
              f"container {in_copy!r}, and this tree's is {container!r}: the copy "
              "must be handed this tree's container")
        sys.exit(1)

    def run(tree, rule):
        r = subprocess.run(["bash", os.path.join(tree, rule), tree], capture_output=True,
                           text=True, cwd=tree, env=env)
        return r.returncode, r.stdout + r.stderr

    # A mutation and the helpers applied with it form one group; the groups
    # are independent, so they split over workers, each on a copy of its
    # own (a mutation and its rule never meet another worker's file).
    groups, group = [], []
    for m in MUTATIONS:
        group.append(m)
        if m[4] is not None:
            groups.append(group)
            group = []
    if group:
        groups.append(group)
    jobs = max(1, min(int(os.environ.get("RULE_TEETH_JOBS", "8")), len(groups)))
    trees = [tmp] + [os.path.join(tmp + ".w", str(i)) for i in range(1, jobs)]
    for t in trees[1:]:
        shutil.copytree(tmp, t, symlinks=True)

    # Each rule's time on the clean tree orders the groups: the slowest
    # rules' groups go first, and a worker takes the next group as it
    # finishes one, so no worker is left with a run of slow ones at the end.
    rule_secs = {}

    def baseline(rule):
        t0 = time.monotonic()
        rc, out = run(tmp, rule)
        rule_secs[rule] = time.monotonic() - t0
        return None if rc == 0 else \
            f"{rule} fails on the tree as it is: fix that first\n" + \
            "\n".join("    " + line for line in out.strip().splitlines())

    def apply(tree, grp):
        out = []
        saved = []
        for rule, path, old, new, label, expect in grp:
            full = os.path.join(tree, path)
            text = open(full, encoding="utf-8").read()
            if old not in text:
                out.append(f"stale mutation ({label or 'helper'}): {path} no longer has "
                           f"{old.strip()[:60]!r}: update the teeth")
                continue
            saved.append((full, text))
            open(full, "w", encoding="utf-8").write(text.replace(old, new, 1))
            if label is None:
                continue
            rc, res = run(tree, rule)
            if rc == 0:
                out.append(f"{rule} passes {label} ({path})")
            elif expect not in res:
                out.append(f"{rule} fails {label} ({path}), but not with the finding expected "
                           f"({expect!r}):\n" +
                           "\n".join("    " + line[:160] for line in res.strip().splitlines()[-16:]))
        for full, text in reversed(saved):
            open(full, "w", encoding="utf-8").write(text)
        return out

    # The gate runs this check inside its rules step, which is stopped at
    # the limit docker-dev.sh gives it, with no rule reporting anything.  So
    # no mutation is started once a share of that limit has passed since the
    # step began (the gate says when, in GATE_RULES_STARTED; a run by hand
    # counts from its own start), and the check fails by name, with the rules
    # that took the most time.  The rest of the limit is for the mutations
    # still running then; the slowest rules' go first, so those are of the
    # quicker rules.  It is time that has passed, not an estimate from the runs on
    # the clean tree: those are made while the gate's other steps load the
    # host, and say how loaded it was more than what the mutations will take.
    # RULE_TEETH_BUDGET (seconds from this check's start) sets it by hand.
    BUDGET_SHARE = 0.9
    limit = re.search(r'"rules;(\d+);', open(os.path.join(root, "docker-dev.sh"),
                                              encoding="utf-8").read())
    if not limit:
        print("check-rule-teeth: docker-dev.sh gives the rules step no limit "
              "(\"rules;<seconds>;...\"): the time this check may take is read from it")
        sys.exit(1)
    if os.environ.get("RULE_TEETH_BUDGET"):
        stop_at = STARTED + float(os.environ["RULE_TEETH_BUDGET"])
        whence = f"{os.environ['RULE_TEETH_BUDGET']} s from its start, set by RULE_TEETH_BUDGET"
    else:
        stop_at = float(os.environ.get("GATE_RULES_STARTED") or STARTED) + int(limit.group(1)) * BUDGET_SHARE
        whence = f"{BUDGET_SHARE:.0%} of the rules step's {limit.group(1)} s limit"
    took = []

    def out_of_time(applied):
        if not took:
            return (f"check-rule-teeth: out of time ({whence}) after the runs on the clean tree, "
                    f"with none of {len(groups)} mutations applied")
        cost = {}
        for rule, secs in took:
            cost.setdefault(rule, []).append(secs)
        top = sorted(cost.items(), key=lambda x: -sum(x[1]))[:6]
        return (f"check-rule-teeth: out of time ({whence}) with {len(groups) - applied} of "
                f"{len(groups)} mutations not applied.  The rules that took the most time:\n" +
                "\n".join(f"    {rule}: {sum(secs):.0f} s over {len(secs)} mutations"
                          for rule, secs in top) +
                "\n  Make those rules faster, or drop mutations that test the same thing.")

    def worker(i):
        done = {}
        while time.time() < stop_at:
            try:
                g = pending.get_nowait()
            except queue.Empty:
                return done
            t0 = time.monotonic()
            done[g] = apply(trees[i], groups[g])
            took.append((groups[g][-1][0], time.monotonic() - t0))
        return done

    with ThreadPoolExecutor(max_workers=jobs) as ex:
        bad = [b for b in ex.map(baseline, sorted({m[0] for m in MUTATIONS})) if b]
        pending = queue.Queue()
        for g in sorted(range(len(groups)),
                        key=lambda g: -sum(rule_secs.get(m[0], 0.0)
                                           for m in groups[g] if m[4] is not None)):
            pending.put(g)
        found = {}
        for part in ex.map(worker, range(jobs)):
            found.update(part)
    # reported in the list's order, whatever the job count
    for g in range(len(groups)):
        bad += found.get(g, [])
    if bad:
        print("check-rule-teeth: a rule does not catch what it exists to catch:")
        for b in bad:
            print("  " + b)
    if len(found) < len(groups):
        print(out_of_time(len(found)))
    if bad or len(found) < len(groups):
        sys.exit(1)
    print(f"check-rule-teeth: OK ({sum(1 for m in MUTATIONS if m[4])} mutations, each failing its rule"
          + (f", those of {only} alone" if only else "")
          + (", those of prose files alone" if os.environ.get("GATE_DOCS_RUN") else "")
          + (f"; {left_out} left out, whose tests this host cannot run" if left_out and not os.environ.get("GATE_DOCS_RUN") else "") + ")")
finally:
    remove_copy(tmp)
PY
