-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Cypher Query Language Functions
-- ============================================================================

-- Lexer debugging: tokenize a Cypher query string
CREATE OR REPLACE FUNCTION pdb_cypher_lex(
    query TEXT
) RETURNS TABLE (
    token_type TEXT,
    token_value TEXT,
    line INTEGER,
    col INTEGER
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_cypher_lex'
LANGUAGE C STRICT;

-- Parser debugging: parse a Cypher query and return the AST
CREATE OR REPLACE FUNCTION pdb_cypher_parse(
    query TEXT
) RETURNS TABLE (
    node_type TEXT,
    detail TEXT,
    depth INTEGER
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_cypher_parse'
LANGUAGE C STRICT;

-- Parser validation: check if a Cypher query is syntactically valid
CREATE OR REPLACE FUNCTION pdb_cypher_parse_check(
    query TEXT
) RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_cypher_parse_check'
LANGUAGE C STRICT;

-- Extract node labels and relationship types from a Cypher query without executing it
CREATE OR REPLACE FUNCTION pdb_cypher_labels(
    query TEXT
) RETURNS TEXT[]
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_cypher_labels'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_cypher_labels(TEXT) IS
'Parse a Cypher query, without running it, and return the node labels and relationship types it names.';

-- Query planner debugging: show the execution plan for a Cypher query
CREATE OR REPLACE FUNCTION pdb_cypher_explain(
    query TEXT
) RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_cypher_explain'
LANGUAGE C STRICT;

-- Execute a Cypher query and return results as JSONB rows
CREATE OR REPLACE FUNCTION pdb_cypher(
    query TEXT,
    params JSONB DEFAULT NULL
) RETURNS SETOF JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_cypher'
LANGUAGE C;

-- Bolt-only variant: each row's JSONB carries an extra "" key holding a
-- JSON array of column names in user-RETURN order. JSONB sorts keys
-- length-then-lex, so the empty key always sorts first. The Bolt server
-- peels it off the front to recover the user's column order (which JSONB
-- otherwise drops) and strips it from the streamed RECORD. SQL and REST
-- callers should keep using pdb_cypher().
CREATE OR REPLACE FUNCTION pdb_cypher_bolt(
    query TEXT,
    params JSONB DEFAULT NULL
) RETURNS SETOF JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_cypher_bolt'
LANGUAGE C;

COMMENT ON FUNCTION pdb_cypher_bolt(TEXT, JSONB) IS
'The Bolt server''s entry point: the rows pdb_cypher returns for the same query and params (a JSON object mapping each parameter name to its value), each carrying an extra "" key holding the RETURN columns'' names in the query''s order. SQL callers should use pdb_cypher.';

-- pdb_cypher_bolt with its parameters in the packed form: the subset of
-- PackStream (nulls, booleans, integers, strings, lists, maps) the Bolt
-- server sends when every parameter is one of those, decoded straight into
-- the jsonb rather than through JSON text.  A UTF-8 database only.
CREATE OR REPLACE FUNCTION pdb_cypher_bolt_packed(
    query TEXT,
    params BYTEA DEFAULT NULL
) RETURNS SETOF JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_cypher_bolt_packed'
LANGUAGE C;

COMMENT ON FUNCTION pdb_cypher_bolt_packed(TEXT, BYTEA) IS
'The Bolt server''s entry point when every parameter is a null, boolean, integer, string, list or map: the rows pdb_cypher_bolt returns, with params as a PackStream map from parameter name to value rather than JSON. Bytes that are not such a map are refused; UTF-8 databases only.';

-- Profile a Cypher query with execution timing and row counts
CREATE OR REPLACE FUNCTION pdb_cypher_profile(
    query TEXT,
    params JSONB DEFAULT NULL
) RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_cypher_profile'
LANGUAGE C;

-- Cypher plan cache statistics
CREATE OR REPLACE FUNCTION pdb_cypher_cache_stats()
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_cypher_cache_stats'
LANGUAGE C STRICT;

-- Flush the Cypher plan cache
CREATE OR REPLACE FUNCTION pdb_cypher_cache_clear()
RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_cypher_cache_clear'
LANGUAGE C STRICT;

-- Per-template Cypher plan cache breakdown.
-- Returns one row per cached entry: query_text, structural fingerprint
-- (variable-name-normalized), last-access LRU clock, schema generation
-- at insert, tracked memory, and api_version stamp.  Useful for
-- shape-distribution measurement and diagnosing cache thrashing.
CREATE OR REPLACE FUNCTION pdb_cypher_template_stats(
    OUT query_text       TEXT,
    OUT fp_text          TEXT,
    OUT last_used_clock  BIGINT,
    OUT schema_gen       BIGINT,
    OUT mem_bytes        BIGINT,
    OUT api_version      INT,
    OUT hit_count        BIGINT
) RETURNS SETOF RECORD
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_cypher_template_stats'
LANGUAGE C STRICT;

-- Expand SPI plan cache statistics.
-- Returns hits/misses/builds/evictions/entries/hit_rate/enabled as JSONB,
-- with planner_runs, how many times this backend has run the planner, so
-- a test can check that a repeated read reuses its cached plans and plans
-- nothing new.
CREATE OR REPLACE FUNCTION pdb_expand_cache_stats()
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_expand_cache_stats'
LANGUAGE C STRICT;

-- Drop all cached Expand plans and reset counters.  Used by tests to
-- start from a known-empty cache, and by ops to reclaim memory.
CREATE OR REPLACE FUNCTION pdb_expand_cache_clear()
RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_expand_cache_clear'
LANGUAGE C STRICT;

-- ============================================================================

-- Cypher's order over jsonb, as a btree operator class.  A pushdown that
-- writes an ORDER BY for a Cypher key with a LIMIT lets the SQL choose the
-- rows, so the SQL must order as the executor's Sort does: type order
-- (maps, lists, strings, booleans, numbers, then null), byte-order strings,
-- lists element by element, temporals by component.  jsonb's own order and
-- the database collation do neither.  The comparison is the executor's,
-- cypher_jsonb_compare.  Not the default class for jsonb: only the SQL the
-- engine writes names it, as ORDER BY ... USING OPERATOR(plexaridb.~<~).
-- No SET clause: the comparison runs once per pair of rows a sort compares.
CREATE OR REPLACE FUNCTION pdb_cypher_order_cmp(jsonb, jsonb)
RETURNS integer
AS 'MODULE_PATHNAME', 'pdb_cypher_order_cmp'
LANGUAGE C STRICT IMMUTABLE PARALLEL SAFE;

CREATE OR REPLACE FUNCTION pdb_cypher_order_lt(jsonb, jsonb)
RETURNS boolean
AS 'MODULE_PATHNAME', 'pdb_cypher_order_lt'
LANGUAGE C STRICT IMMUTABLE PARALLEL SAFE;

CREATE OR REPLACE FUNCTION pdb_cypher_order_le(jsonb, jsonb)
RETURNS boolean
AS 'MODULE_PATHNAME', 'pdb_cypher_order_le'
LANGUAGE C STRICT IMMUTABLE PARALLEL SAFE;

CREATE OR REPLACE FUNCTION pdb_cypher_order_eq(jsonb, jsonb)
RETURNS boolean
AS 'MODULE_PATHNAME', 'pdb_cypher_order_eq'
LANGUAGE C STRICT IMMUTABLE PARALLEL SAFE;

CREATE OR REPLACE FUNCTION pdb_cypher_order_ge(jsonb, jsonb)
RETURNS boolean
AS 'MODULE_PATHNAME', 'pdb_cypher_order_ge'
LANGUAGE C STRICT IMMUTABLE PARALLEL SAFE;

CREATE OR REPLACE FUNCTION pdb_cypher_order_gt(jsonb, jsonb)
RETURNS boolean
AS 'MODULE_PATHNAME', 'pdb_cypher_order_gt'
LANGUAGE C STRICT IMMUTABLE PARALLEL SAFE;

-- Guarded like the store's classes: the file may be applied by hand to a
-- database that already holds them.
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_operator o
                   JOIN pg_namespace n ON n.oid = o.oprnamespace
                   WHERE n.nspname = 'plexaridb' AND o.oprname = '~<~'
                     AND o.oprleft = 'jsonb'::regtype) THEN
        CREATE OPERATOR ~<~ (LEFTARG = jsonb, RIGHTARG = jsonb,
            FUNCTION = pdb_cypher_order_lt, COMMUTATOR = ~>~, NEGATOR = ~>=~);
        CREATE OPERATOR ~<=~ (LEFTARG = jsonb, RIGHTARG = jsonb,
            FUNCTION = pdb_cypher_order_le, COMMUTATOR = ~>=~, NEGATOR = ~>~);
        CREATE OPERATOR ~=~ (LEFTARG = jsonb, RIGHTARG = jsonb,
            FUNCTION = pdb_cypher_order_eq, COMMUTATOR = ~=~);
        CREATE OPERATOR ~>=~ (LEFTARG = jsonb, RIGHTARG = jsonb,
            FUNCTION = pdb_cypher_order_ge, COMMUTATOR = ~<=~, NEGATOR = ~<~);
        CREATE OPERATOR ~>~ (LEFTARG = jsonb, RIGHTARG = jsonb,
            FUNCTION = pdb_cypher_order_gt, COMMUTATOR = ~<~, NEGATOR = ~<=~);
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_opclass c JOIN pg_am a ON a.oid = c.opcmethod
                   JOIN pg_namespace n ON n.oid = c.opcnamespace
                   WHERE a.amname = 'btree' AND n.nspname = 'plexaridb'
                     AND c.opcname = 'pdb_cypher_order_ops') THEN
        CREATE OPERATOR CLASS pdb_cypher_order_ops
            FOR TYPE jsonb USING btree AS
                OPERATOR 1 ~<~,
                OPERATOR 2 ~<=~,
                OPERATOR 3 ~=~,
                OPERATOR 4 ~>=~,
                OPERATOR 5 ~>~,
                FUNCTION 1 pdb_cypher_order_cmp(jsonb, jsonb);
    END IF;
END $$;

COMMENT ON OPERATOR CLASS pdb_cypher_order_ops USING btree IS
'Cypher''s order over jsonb (the executor''s comparator), for the ORDER BY a
Cypher pushdown writes with a LIMIT: ORDER BY NULLIF(v, ''null''::jsonb)
USING OPERATOR(plexaridb.~<~) NULLS LAST, or ~>~ NULLS FIRST descending.';

-- The graph the running Cypher statement reads and writes: its USE, or the
-- session's plexaridb.current_graph; outside a statement, the session's.
-- SQL a statement calls (the APOC procedures) acts in this graph, as the
-- engine's own clauses do.  STABLE: the graph cannot change while one SQL
-- query runs.  No SET search_path, and executable by PUBLIC: row-security
-- policies call it per row, where the clause would cost every row.  Its
-- only SQL, the graph registry read, runs behind the pinned owner switch
-- (graphs_read), so the caller's search_path reaches nothing it runs
-- (docs/security/playbook.md, SEC-14, the second exception).
-- PARALLEL RESTRICTED: the running Cypher statement's graph is the
-- leader's own state (cypher_running_ctx), which a parallel worker does not
-- have; a worker would answer the session's current graph instead.  Run in
-- the leader only, the rest of a plan calling it may still be parallel.
CREATE OR REPLACE FUNCTION pdb_statement_graph_id()
RETURNS INTEGER
AS 'MODULE_PATHNAME', 'pdb_statement_graph_id'
LANGUAGE C STABLE PARALLEL RESTRICTED;

COMMENT ON FUNCTION pdb_statement_graph_id() IS
'The graph id the running Cypher statement reads and writes (its USE, or
plexaridb.current_graph); outside a statement, the session''s current graph.';

-- The engine's parsers of the scope settings, for SQL: the row-security
-- policies and the SQL helpers read a setting through these, so a value
-- means there what it means to the engine.  Functions of their arguments
-- alone, which a policy calls with current_setting(...).  STABLE, not
-- IMMUTABLE: never folded into a plan that a later SET LOCAL would make
-- stale.  PARALLEL SAFE: a parallel scan under the policies survives.
--
-- pdb_scope_names(name, value): the entries of a name list (allowed_labels,
-- allowed_edge_types), trimmed; NULL for NULL or ''; an empty entry raises.
CREATE OR REPLACE FUNCTION pdb_scope_names(name TEXT, value TEXT)
RETURNS TEXT[]
AS 'MODULE_PATHNAME', 'pdb_scope_names'
LANGUAGE C STABLE PARALLEL SAFE;

COMMENT ON FUNCTION pdb_scope_names(TEXT, TEXT) IS
'The entries of a scope name list (plexaridb.allowed_labels or
allowed_edge_types), parsed as the engine parses it: split on commas and
trimmed. NULL when the value is NULL or empty; an empty entry raises.';

-- pdb_scope_unset(value): whether a setting's value leaves it unset (NULL
-- or ''), never NULL.  The generated policies test a setting through it,
-- pdb_scope_unset(current_setting(name, true)), and not with IS NULL: its
-- support function tells the planner the share of rows the test passes,
-- all of them or none by the session's value, where an IS NULL on a
-- setting takes PostgreSQL's 0.5% default.  The support function must
-- exist before the function that names it.
CREATE OR REPLACE FUNCTION pdb_scope_unset_support(internal)
RETURNS internal
AS 'MODULE_PATHNAME', 'pdb_scope_unset_support'
LANGUAGE C STRICT IMMUTABLE PARALLEL SAFE;

COMMENT ON FUNCTION pdb_scope_unset_support(internal) IS
'Planner support for pdb_scope_unset: its selectivity from the setting''s
value as the statement is planned (all rows when unset, none when set).
Not callable directly.';

CREATE OR REPLACE FUNCTION pdb_scope_unset(value TEXT)
RETURNS BOOLEAN
AS 'MODULE_PATHNAME', 'pdb_scope_unset'
LANGUAGE C STABLE PARALLEL SAFE
SUPPORT pdb_scope_unset_support;

COMMENT ON FUNCTION pdb_scope_unset(TEXT) IS
'Whether a scope setting''s value leaves the setting unset: true for NULL or
empty, false otherwise. The row-security policies test a setting with it so
the planner can estimate the rows they pass.';

-- pdb_scope_operations(name, value): the write operations an
-- allowed_operations value grants (create, delete, merge, set, remove, and
-- all); empty for a read-only list in any spelling; NULL for NULL or '';
-- an unknown entry raises.
CREATE OR REPLACE FUNCTION pdb_scope_operations(name TEXT, value TEXT)
RETURNS TEXT[]
AS 'MODULE_PATHNAME', 'pdb_scope_operations'
LANGUAGE C STABLE PARALLEL SAFE;

COMMENT ON FUNCTION pdb_scope_operations(TEXT, TEXT) IS
'The write operations a plexaridb.allowed_operations value grants, parsed as
the engine parses it: create, delete, merge, set, remove, and all. Empty for
a read-only list; NULL when the value is NULL or empty; an unknown entry
raises.';
