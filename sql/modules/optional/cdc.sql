-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- cdc.sql
--
-- Apache 2.0, part of the core extension (not the enterprise add-on).
--
-- Change capture, an optional module: scripts/load_runtime_modules.sh loads
-- it when PDB_OPTIONAL_MODULES names cdc.  Every graph write copies its rows
-- into pdb_cdc_log here, a cost every bulk write pays, so an install that
-- reads no change stream leaves it out.  The consumer functions, the feed
-- below and the collaboration functions at the end read the log.
-- =============================================================================

-- ============================================================================
-- CDC (Change Data Capture) for Kafka/streaming integration
--
-- Provides a durable change log for graph mutations, delivered in commit
-- order to Kafka Connect, custom consumers, or any polling client.
--
-- Architecture:
--   pdb_nodes/pdb_edges triggers → pdb_cdc_log table → consumer polls
--
-- Unlike LISTEN/NOTIFY (transient, max 8KB payload, lost on disconnect),
-- the CDC log is WAL-backed, survives restarts, and keeps each consumer's
-- position: every committed change is delivered at least once, and once per
-- consumer that commits each batch it polls.
-- ============================================================================

-- CDC change log table: ordered, partitionable stream of graph mutations
CREATE TABLE IF NOT EXISTS pdb_cdc_log (
    seq_id      BIGSERIAL PRIMARY KEY,
    topic       TEXT NOT NULL,           -- 'nodes' or 'edges'
    op          TEXT NOT NULL,           -- 'created', 'updated', 'deleted'
    entity_id   BIGINT NOT NULL,         -- node_id or edge_id
    entity_type TEXT,                    -- node label or edge type
    source_id   BIGINT,                 -- from_node (edges only)
    target_id   BIGINT,                 -- to_node (edges only)
    properties  JSONB DEFAULT '{}'::jsonb,
    graph_id    INT DEFAULT 0,
    txid        BIGINT NOT NULL,
    ts          TIMESTAMPTZ NOT NULL DEFAULT now(),
    weight      REAL                     -- the relationship's weight, as pdb_edges reads it (edges only)
);
ALTER TABLE pdb_cdc_log ADD COLUMN IF NOT EXISTS weight REAL;

-- Index for consumer polling: WHERE seq_id > last_offset AND topic = ?
CREATE INDEX IF NOT EXISTS idx_cdc_log_topic_seq
    ON pdb_cdc_log (topic, seq_id);

-- Index for retention cleanup
CREATE INDEX IF NOT EXISTS idx_cdc_log_ts
    ON pdb_cdc_log (ts);

-- Index for the feed's snapshot pairs (pdb_cdc_feed_read): the rows of the
-- transactions that became visible between two snapshots.
CREATE INDEX IF NOT EXISTS idx_cdc_log_txid
    ON pdb_cdc_log (txid);

-- Consumer offset tracking: each consumer group remembers its position
CREATE TABLE IF NOT EXISTS pdb_cdc_offsets (
    consumer_group TEXT NOT NULL,
    topic          TEXT NOT NULL,
    last_seq_id    BIGINT NOT NULL DEFAULT 0,
    updated_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (consumer_group, topic)
);
-- A consumer's position is a feed state (pdb_cdc_feed_read's): feed_state the
-- committed one, pending_state the state after the batch last polled and
-- pending_seq that batch's last seq_id, which pdb_cdc_commit names.
ALTER TABLE pdb_cdc_offsets ADD COLUMN IF NOT EXISTS feed_state TEXT;
ALTER TABLE pdb_cdc_offsets ADD COLUMN IF NOT EXISTS pending_state TEXT;
ALTER TABLE pdb_cdc_offsets ADD COLUMN IF NOT EXISTS pending_seq BIGINT;

-- ============================================================================
-- Trigger functions: write mutations to CDC log
-- ============================================================================

-- Node CDC trigger: once a statement on INSERT/UPDATE/DELETE of pdb_nodes,
-- one log row for each row the statement wrote, in the statement's order
-- (its transition table's).
CREATE OR REPLACE FUNCTION pdb_cdc_node_trigger_rows() RETURNS trigger
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM _pdb_trigger_forwarded('pdb_cdc_node_trigger_rows');
    IF TG_OP = 'INSERT' THEN
        INSERT INTO pdb_cdc_log (topic, op, entity_id, entity_type, properties, graph_id, txid)
        SELECT 'nodes', 'created', n.node_id, n.node_type,
               COALESCE(n.properties, '{}'::jsonb), COALESCE(n.graph_id, 0),
               txid_current()
          FROM new_rows n;
    ELSIF TG_OP = 'UPDATE' THEN
        INSERT INTO pdb_cdc_log (topic, op, entity_id, entity_type, properties, graph_id, txid)
        SELECT 'nodes', 'updated', n.node_id, n.node_type,
               COALESCE(n.properties, '{}'::jsonb), COALESCE(n.graph_id, 0),
               txid_current()
          FROM new_rows n;
    ELSE
        INSERT INTO pdb_cdc_log (topic, op, entity_id, entity_type, properties, graph_id, txid)
        SELECT 'nodes', 'deleted', o.node_id, o.node_type,
               COALESCE(o.properties, '{}'::jsonb), COALESCE(o.graph_id, 0),
               txid_current()
          FROM old_rows o;
    END IF;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;
REVOKE EXECUTE ON FUNCTION pdb_cdc_node_trigger_rows() FROM PUBLIC;

-- The trigger's function: it checks where the trigger is attached and what
-- transition tables it names, then hands the call to pdb_cdc_node_trigger_rows.
-- The library is named in full, so this file also loads when applied by hand.
CREATE OR REPLACE FUNCTION pdb_cdc_node_trigger() RETURNS trigger
AS '$libdir/plexaridb', 'pdb_definer_trigger' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION pdb_cdc_node_trigger() FROM PUBLIC;

-- Edge CDC trigger.  The edge row is split: the trigger lives on the
-- topology table and reads the properties and the weight from the payload
-- by id.  An insert is logged once a statement, in the statement's order;
-- the type is a scalar lookup and the payload a lateral one, so nothing
-- reorders the rows.  A delete is logged a row at a time, BEFORE the row
-- goes, so its payload is still readable.
CREATE OR REPLACE FUNCTION pdb_cdc_edge_trigger_rows() RETURNS trigger
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM _pdb_trigger_forwarded('pdb_cdc_edge_trigger_rows');
    IF TG_LEVEL = 'STATEMENT' THEN
        INSERT INTO pdb_cdc_log (topic, op, entity_id, entity_type, source_id, target_id, properties, weight, graph_id, txid)
        SELECT 'edges', 'created', n.edge_id,
               (SELECT c.edge_type FROM pdb_edge_type_counts c
                 WHERE c.type_id = n.edge_type_id),
               n.from_node, n.to_node,
               COALESCE(p.properties, '{}'::jsonb), COALESCE(p.weight, 1.0::real),
               COALESCE(n.graph_id, 0), txid_current()
          FROM new_rows n
          LEFT JOIN LATERAL (SELECT q.properties, q.weight FROM pdb_edge_payload q
                              WHERE q.edge_id = n.edge_id) p ON true;
        RETURN NULL;
    END IF;

    INSERT INTO pdb_cdc_log (topic, op, entity_id, entity_type, source_id, target_id, properties, weight, graph_id, txid)
    VALUES ('edges', 'deleted', OLD.edge_id, _pdb_edge_type_name(OLD.edge_type_id),
            OLD.from_node, OLD.to_node,
            _pdb_edge_props(OLD.edge_id),
            COALESCE((SELECT q.weight FROM pdb_edge_payload q WHERE q.edge_id = OLD.edge_id), 1.0::real),
            COALESCE(OLD.graph_id, 0),
            txid_current());

    RETURN OLD;
END;
$$ LANGUAGE plpgsql;
REVOKE EXECUTE ON FUNCTION pdb_cdc_edge_trigger_rows() FROM PUBLIC;

-- The trigger's function: it checks where the trigger is attached and what
-- transition tables it names, then hands the call to pdb_cdc_edge_trigger_rows.
-- The library is named in full, so this file also loads when applied by hand.
CREATE OR REPLACE FUNCTION pdb_cdc_edge_trigger() RETURNS trigger
AS '$libdir/plexaridb', 'pdb_definer_trigger' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION pdb_cdc_edge_trigger() FROM PUBLIC;

-- Install CDC triggers (idempotent).  One statement trigger an event: a
-- transition table belongs to one event.
DROP TRIGGER IF EXISTS pdb_cdc_node_trigger ON pdb_nodes;
CREATE TRIGGER pdb_cdc_node_trigger
    AFTER INSERT ON pdb_nodes REFERENCING NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_cdc_node_trigger();
DROP TRIGGER IF EXISTS pdb_cdc_node_update_trigger ON pdb_nodes;
CREATE TRIGGER pdb_cdc_node_update_trigger
    AFTER UPDATE ON pdb_nodes REFERENCING NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_cdc_node_trigger();
DROP TRIGGER IF EXISTS pdb_cdc_node_delete_trigger ON pdb_nodes;
CREATE TRIGGER pdb_cdc_node_delete_trigger
    AFTER DELETE ON pdb_nodes REFERENCING OLD TABLE AS old_rows
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_cdc_node_trigger();

DROP TRIGGER IF EXISTS pdb_cdc_edge_trigger ON pdb_edges_topology;
CREATE TRIGGER pdb_cdc_edge_trigger
    AFTER INSERT ON pdb_edges_topology REFERENCING NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_cdc_edge_trigger();
DROP TRIGGER IF EXISTS pdb_cdc_edge_delete_trigger ON pdb_edges_topology;
CREATE TRIGGER pdb_cdc_edge_delete_trigger
    BEFORE DELETE ON pdb_edges_topology
    FOR EACH ROW EXECUTE FUNCTION pdb_cdc_edge_trigger();

-- ============================================================================
-- Consumer API functions
-- ============================================================================

-- Poll changes: the next batch after the consumer's committed position, in
-- commit order (a transaction's rows arrive together, in the batch of the
-- snapshot pair it committed between, whatever seq_id it drew), at most
-- p_batch_size rows.  The poll commits nothing: it records the batch as
-- pending, and pdb_cdc_commit(group, topic, <its last seq_id>) acknowledges
-- it.  Polled again before that, it reads from the committed position again
-- (at least once: a lost answer loses no change).  A new consumer starts at
-- the log's beginning; pdb_cdc_consumer_start starts one now.  A poll that
-- finds no change moves the position on at once.
-- Usage: SELECT * FROM pdb_cdc_poll('my-kafka-consumer', 'nodes', 100);
CREATE OR REPLACE FUNCTION pdb_cdc_poll(
    p_consumer_group TEXT,
    p_topic TEXT DEFAULT NULL,    -- NULL = all topics
    p_batch_size INT DEFAULT 100
)
RETURNS TABLE (
    seq_id      BIGINT,
    topic       TEXT,
    op          TEXT,
    entity_id   BIGINT,
    entity_type TEXT,
    source_id   BIGINT,
    target_id   BIGINT,
    properties  JSONB,
    graph_id    INT,
    txid        BIGINT,
    ts          TIMESTAMPTZ
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
#variable_conflict use_column
DECLARE
    v_topic  TEXT := COALESCE(p_topic, '__all__');
    v_state  TEXT;
    v_next   TEXT;
    v_last   BIGINT;
    r        RECORD;
BEGIN
    IF p_batch_size IS NULL OR p_batch_size < 1 THEN
        RAISE EXCEPTION 'a poll needs a batch of at least one change'
              USING ERRCODE = 'invalid_parameter_value';
    END IF;
    PERFORM _pdb_cdc_check_sequence();
    INSERT INTO pdb_cdc_offsets AS o (consumer_group, topic, last_seq_id, feed_state)
    VALUES (p_consumer_group, v_topic, 0, '1:1:;;0')
    ON CONFLICT (consumer_group, topic) DO NOTHING;
    -- one poll of a consumer at a time
    SELECT COALESCE(o.feed_state, '1:1:;;0') INTO v_state
      FROM pdb_cdc_offsets o
     WHERE o.consumer_group = p_consumer_group AND o.topic = v_topic
       FOR UPDATE;
    FOR r IN SELECT * FROM _pdb_cdc_read(v_state, p_batch_size, 4194304, p_topic)
    LOOP
        IF r.seq_id IS NULL THEN
            v_next := r.state;
            EXIT;
        END IF;
        v_last := r.seq_id;
        seq_id := r.seq_id; topic := r.topic; op := r.op; entity_id := r.entity_id;
        entity_type := r.entity_type; source_id := r.source_id; target_id := r.target_id;
        properties := r.properties; graph_id := r.graph_id; txid := r.txid; ts := r.ts;
        RETURN NEXT;
    END LOOP;
    IF v_last IS NULL THEN
        -- nothing to deliver: nothing to lose by moving on
        UPDATE pdb_cdc_offsets o
           SET feed_state = v_next, pending_state = NULL, pending_seq = NULL, updated_at = now()
         WHERE o.consumer_group = p_consumer_group AND o.topic = v_topic;
    ELSE
        UPDATE pdb_cdc_offsets o
           SET pending_state = v_next, pending_seq = v_last, updated_at = now()
         WHERE o.consumer_group = p_consumer_group AND o.topic = v_topic;
    END IF;
END;
$$ LANGUAGE plpgsql;

-- A consumer that starts now: it is delivered every change committed from
-- here on (a transaction open now, when it commits), and none before.
CREATE OR REPLACE FUNCTION pdb_cdc_consumer_start(
    p_consumer_group TEXT,
    p_topic TEXT DEFAULT NULL
) RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
#variable_conflict use_column
DECLARE
    v_state TEXT := pdb_cdc_feed_start();
BEGIN
    INSERT INTO pdb_cdc_offsets AS o (consumer_group, topic, last_seq_id, feed_state, updated_at)
    VALUES (p_consumer_group, COALESCE(p_topic, '__all__'),
            COALESCE((SELECT max(l.seq_id) FROM pdb_cdc_log l), 0), v_state, now())
    ON CONFLICT (consumer_group, topic)
    DO UPDATE SET feed_state = EXCLUDED.feed_state, last_seq_id = EXCLUDED.last_seq_id,
                  pending_state = NULL, pending_seq = NULL, updated_at = now();
END;
$$ LANGUAGE plpgsql;

-- Peek at changes without advancing offset (for monitoring/debugging)
CREATE OR REPLACE FUNCTION pdb_cdc_peek(
    p_topic TEXT DEFAULT NULL,
    p_limit INT DEFAULT 20,
    p_after_seq BIGINT DEFAULT 0
)
RETURNS TABLE (
    seq_id      BIGINT,
    topic       TEXT,
    op          TEXT,
    entity_id   BIGINT,
    entity_type TEXT,
    source_id   BIGINT,
    target_id   BIGINT,
    properties  JSONB,
    graph_id    INT,
    txid        BIGINT,
    ts          TIMESTAMPTZ
) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT l.seq_id, l.topic, l.op, l.entity_id, l.entity_type,
           l.source_id, l.target_id, l.properties, l.graph_id,
           l.txid, l.ts
    FROM pdb_cdc_log l
    WHERE l.seq_id > p_after_seq
      AND (p_topic IS NULL OR l.topic = p_topic)
    ORDER BY l.seq_id
    LIMIT p_limit;
END;
$$ LANGUAGE plpgsql;

-- Acknowledge the batch the consumer last polled: p_seq_id names its last
-- change, as the poll returned it.  The consumer's position moves past the
-- batch, and the next poll reads the changes after it.  Any other seq_id, or
-- a consumer with no batch pending, is refused: a position set to an
-- arbitrary seq_id would skip changes.
CREATE OR REPLACE FUNCTION pdb_cdc_commit(
    p_consumer_group TEXT,
    p_topic TEXT,
    p_seq_id BIGINT
) RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
#variable_conflict use_column
DECLARE
    v_topic  TEXT := COALESCE(p_topic, '__all__');
    v_seq    BIGINT;
    v_state  TEXT;
BEGIN
    SELECT o.pending_seq, o.pending_state INTO v_seq, v_state
      FROM pdb_cdc_offsets o
     WHERE o.consumer_group = p_consumer_group AND o.topic = v_topic
       FOR UPDATE;
    IF v_seq IS NULL THEN
        RAISE EXCEPTION 'consumer % has no batch pending on %', p_consumer_group, v_topic
              USING ERRCODE = 'invalid_parameter_value',
                    HINT = 'Poll with pdb_cdc_poll, then commit the last seq_id it returned.';
    END IF;
    IF p_seq_id IS DISTINCT FROM v_seq THEN
        RAISE EXCEPTION 'seq_id % is not the last change of the batch % polled on % (%)',
                        p_seq_id, p_consumer_group, v_topic, v_seq
              USING ERRCODE = 'invalid_parameter_value';
    END IF;
    UPDATE pdb_cdc_offsets o
       SET feed_state = v_state, last_seq_id = v_seq,
           pending_state = NULL, pending_seq = NULL, updated_at = now()
     WHERE o.consumer_group = p_consumer_group AND o.topic = v_topic;
END;
$$ LANGUAGE plpgsql;

-- Consumer status: the last seq_id committed (the last change of the last
-- batch acknowledged, which a later batch can follow with a lower one: the
-- order is commit order), the topic's latest seq_id, and the lag -- the
-- committed changes the consumer has not committed yet.
CREATE OR REPLACE FUNCTION pdb_cdc_status(
    p_consumer_group TEXT DEFAULT NULL
)
RETURNS TABLE (
    consumer_group TEXT,
    topic          TEXT,
    last_seq_id    BIGINT,
    latest_seq_id  BIGINT,
    lag            BIGINT,
    updated_at     TIMESTAMPTZ
) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT o.consumer_group, o.topic, o.last_seq_id,
           CASE WHEN o.topic = '__all__'
                THEN COALESCE((SELECT MAX(l.seq_id) FROM pdb_cdc_log l), 0)
                ELSE COALESCE((SELECT MAX(l.seq_id) FROM pdb_cdc_log l WHERE l.topic = o.topic), 0)
           END AS latest_seq_id,
           -- committed changes the consumer's position has not passed
           -- (inside a batch being paged, cur and after mark what it passed)
           (SELECT count(*)
              FROM pdb_cdc_log l,
                   LATERAL (SELECT string_to_array(COALESCE(o.feed_state, '1:1:;;0'), ';') AS a) st,
                   LATERAL (SELECT st.a[1]::pg_snapshot AS prev,
                                   NULLIF(st.a[2], '')::pg_snapshot AS cur,
                                   st.a[3]::bigint AS after) f
             WHERE l.txid >= pg_snapshot_xmin(f.prev)::text::bigint
               AND (o.topic = '__all__' OR l.topic = o.topic)
               AND NOT pg_visible_in_snapshot(l.txid::text::xid8, f.prev)
               AND pg_visible_in_snapshot(l.txid::text::xid8, pg_current_snapshot())
               AND NOT (f.cur IS NOT NULL AND l.seq_id <= f.after
                        AND pg_visible_in_snapshot(l.txid::text::xid8, f.cur))
           ) AS lag,
           o.updated_at
    FROM pdb_cdc_offsets o
    WHERE p_consumer_group IS NULL OR o.consumer_group = p_consumer_group
    ORDER BY o.consumer_group, o.topic;
END;
$$ LANGUAGE plpgsql;

-- ============================================================================
-- Feed: the changes committed since a snapshot, for a reader that keeps its
-- own position
-- ============================================================================

-- A feed's state is three fields joined by ';': prev, the snapshot the last
-- batch ended at; cur, the snapshot of the batch being paged through (empty
-- between batches); after, the last seq_id read inside that batch.  A batch
-- is every row whose transaction is visible in cur and not in prev.  A
-- transaction that commits between two snapshots lands in exactly one batch,
-- whatever seq_id it drew and whenever it drew it, so batches follow commit
-- order, and an open or prepared transaction holds back only its own rows.
-- Inside a batch the rows go in seq_id order, which is one entity's order as
-- long as the log's sequence hands its values out in time: a writer that
-- waited on another's row lock logs after the holder committed.  So the feed
-- refuses a sequence that caches values.

-- The feed orders a batch's rows by seq_id, one entity's order only while the
-- sequence hands its values out in time: refuse one that caches values.
CREATE OR REPLACE FUNCTION _pdb_cdc_check_sequence() RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_cache BIGINT;
BEGIN
    SELECT s.seqcache INTO v_cache
      FROM pg_sequence s
     WHERE s.seqrelid = pg_get_serial_sequence('pdb_cdc_log', 'seq_id')::regclass;
    IF v_cache IS DISTINCT FROM 1 THEN
        RAISE EXCEPTION 'the change log''s sequence caches % values; the feed needs 1',
                        COALESCE(v_cache::text, 'an unknown number of')
              USING ERRCODE = 'object_not_in_prerequisite_state',
                    HINT = 'ALTER SEQUENCE ' || pg_get_serial_sequence('pdb_cdc_log', 'seq_id') || ' CACHE 1';
    END IF;
END;
$$ LANGUAGE plpgsql STABLE;

-- The state of a feed that starts now: a transaction already open is
-- delivered when it commits.
CREATE OR REPLACE FUNCTION pdb_cdc_feed_start() RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM _pdb_cdc_check_sequence();
    RETURN pg_current_snapshot()::text || ';;0';
END;
$$ LANGUAGE plpgsql VOLATILE;
REVOKE EXECUTE ON FUNCTION pdb_cdc_feed_start() FROM PUBLIC;

-- The next rows of a feed, at most p_rows of them and about p_bytes of
-- properties, each with the state after it, then one row with no change
-- (seq_id NULL) carrying the state to pass next.  That state names a batch
-- still being paged (cur not empty) when this one stopped at a bound: read
-- again at once.  Run it in its own statement: a snapshot older than the
-- state would not see rows the state has already passed, and is refused.
CREATE OR REPLACE FUNCTION _pdb_cdc_read(p_state TEXT, p_rows INT, p_bytes INT, p_topic TEXT)
RETURNS TABLE (
    seq_id      BIGINT,
    topic       TEXT,
    op          TEXT,
    entity_id   BIGINT,
    entity_type TEXT,
    source_id   BIGINT,
    target_id   BIGINT,
    properties  JSONB,
    weight      REAL,
    graph_id    INT,
    txid        BIGINT,
    ts          TIMESTAMPTZ,
    state       TEXT
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    f        TEXT[] := string_to_array(p_state, ';');
    v_prev   pg_snapshot;
    v_cur    pg_snapshot;
    v_after  BIGINT;
    v_now    pg_snapshot;
    v_n      INT := 0;
    v_bytes  BIGINT := 0;
    v_last   BIGINT;
    v_more   BOOLEAN := false;
    r        RECORD;
BEGIN
    IF p_state IS NULL OR array_length(f, 1) IS DISTINCT FROM 3 THEN
        RAISE EXCEPTION 'not a feed state: %', left(COALESCE(p_state, 'NULL'), 80)
              USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF p_rows IS NULL OR p_rows < 1 OR p_bytes IS NULL OR p_bytes < 1 THEN
        RAISE EXCEPTION 'a feed read needs at least one row and one byte'
              USING ERRCODE = 'invalid_parameter_value';
    END IF;
    v_prev := f[1]::pg_snapshot;
    v_cur := NULLIF(f[2], '')::pg_snapshot;
    v_after := f[3]::bigint;
    v_now := pg_current_snapshot();
    IF v_cur IS NULL THEN
        v_cur := v_now;
        v_after := 0;
    ELSIF pg_snapshot_xmax(v_now) < pg_snapshot_xmax(v_cur)
          OR EXISTS (SELECT 1 FROM pg_snapshot_xip(v_now) x
                      WHERE x < pg_snapshot_xmax(v_cur)
                        AND x NOT IN (SELECT pg_snapshot_xip(v_cur))) THEN
        RAISE EXCEPTION 'the feed is read under a snapshot older than its state'
              USING ERRCODE = 'object_not_in_prerequisite_state',
                    HINT = 'Read the feed in a transaction of its own.';
    END IF;

    -- EXECUTE plans with the values: the txid range is what keeps the read
    -- to the rows of the pair.
    FOR r IN EXECUTE
        'SELECT l.seq_id, l.topic, l.op, l.entity_id, l.entity_type, l.source_id, l.target_id,
                l.properties, l.weight, l.graph_id, l.txid, l.ts
           FROM pdb_cdc_log l
          WHERE l.txid >= $1 AND l.txid < $2 AND l.seq_id > $3
            AND pg_visible_in_snapshot(l.txid::text::xid8, $4)
            AND NOT pg_visible_in_snapshot(l.txid::text::xid8, $5)
            AND ($7::text IS NULL OR l.topic = $7)
          ORDER BY l.seq_id
          LIMIT $6'
        USING pg_snapshot_xmin(v_prev)::text::bigint, pg_snapshot_xmax(v_cur)::text::bigint,
              v_after, v_cur, v_prev, p_rows, p_topic
    LOOP
        v_n := v_n + 1;
        v_last := r.seq_id;
        v_bytes := v_bytes + COALESCE(pg_column_size(r.properties), 0) + 64;
        seq_id := r.seq_id; topic := r.topic; op := r.op; entity_id := r.entity_id;
        entity_type := r.entity_type; source_id := r.source_id; target_id := r.target_id;
        properties := r.properties; weight := r.weight; graph_id := r.graph_id; txid := r.txid; ts := r.ts;
        state := v_prev::text || ';' || v_cur::text || ';' || r.seq_id;
        RETURN NEXT;
        IF v_bytes >= p_bytes THEN
            v_more := true;
            EXIT;
        END IF;
    END LOOP;
    IF v_n >= p_rows THEN
        v_more := true;
    END IF;

    seq_id := NULL; topic := NULL; op := NULL; entity_id := NULL; entity_type := NULL;
    source_id := NULL; target_id := NULL; properties := NULL; weight := NULL;
    graph_id := NULL; txid := NULL; ts := NULL;
    state := CASE WHEN v_more THEN v_prev::text || ';' || v_cur::text || ';' || v_last
                  ELSE v_cur::text || ';;0' END;
    RETURN NEXT;
END;
$$ LANGUAGE plpgsql VOLATILE;
REVOKE EXECUTE ON FUNCTION _pdb_cdc_read(TEXT, INT, INT, TEXT) FROM PUBLIC;

CREATE OR REPLACE FUNCTION pdb_cdc_feed_read(p_state TEXT, p_rows INT DEFAULT 1000,
                                             p_bytes INT DEFAULT 4194304)
RETURNS TABLE (
    seq_id      BIGINT,
    topic       TEXT,
    op          TEXT,
    entity_id   BIGINT,
    entity_type TEXT,
    source_id   BIGINT,
    target_id   BIGINT,
    properties  JSONB,
    weight      REAL,
    graph_id    INT,
    txid        BIGINT,
    state       TEXT
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT r.seq_id, r.topic, r.op, r.entity_id, r.entity_type, r.source_id, r.target_id,
           r.properties, r.weight, r.graph_id, r.txid, r.state
      FROM _pdb_cdc_read(p_state, p_rows, p_bytes, NULL) r;
$$ LANGUAGE sql VOLATILE;
REVOKE EXECUTE ON FUNCTION pdb_cdc_feed_read(TEXT, INT, INT) FROM PUBLIC;

-- ============================================================================
-- pdb_cdc_offsets — Read-only summary of consumer offsets
-- ============================================================================
-- A read-only view of the offsets table defined above: consumer_group,
-- topic, last_seq_id and updated_at (the feed-state columns stay out).  Do
-- NOT define a second pdb_cdc_offsets table here: CREATE TABLE IF NOT
-- EXISTS would let whichever ran first win, non-deterministically
-- shadowing the canonical schema.
CREATE OR REPLACE FUNCTION pdb_cdc_offsets()
RETURNS TABLE(consumer_group text, topic text, last_seq_id bigint, updated_at timestamptz)
LANGUAGE plpgsql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT o.consumer_group, o.topic, o.last_seq_id, o.updated_at
    FROM pdb_cdc_offsets o
    ORDER BY o.consumer_group, o.topic;
END;
$$;

COMMENT ON FUNCTION pdb_cdc_offsets() IS
'Show last processed seq_id per (consumer_group, topic).  Read-only
view of the pdb_cdc_offsets table; advance an offset by calling
pdb_cdc_commit() rather than UPDATE-ing the table directly.';

-- ============================================================================
-- Real-time CDC via LISTEN/NOTIFY
-- A wake-up for poll-based consumers: after a transaction that wrote the
-- graph commits, LISTEN clients on 'pdb_cdc' (all changes) or
-- 'pdb_cdc_nodes' / 'pdb_cdc_edges' hear that the log moved, and then read
-- it with pdb_cdc_poll() or pdb_cdc_peek().  A notification carries no row
-- data: any role that can connect may LISTEN, and the log itself is its
-- owner's to read.  'pdb_cdc' carries the topic; the topic channels carry
-- nothing.  PostgreSQL folds a transaction's identical notifications, so a
-- statement of any size sends one per channel.
-- Off unless plexaridb.cdc_notify is on.  A transaction that notifies holds
-- a server-wide lock across its commit record's flush, so with it on every
-- writer commits one at a time.  pdb_cdc_poll needs none of this.
-- Usage:
--   ALTER DATABASE mydb SET plexaridb.cdc_notify = on;
--   LISTEN pdb_cdc;          -- all graph mutations
-- ============================================================================

-- Notify trigger: a wake-up per channel after a change-log insert
CREATE OR REPLACE FUNCTION pdb_cdc_notify_trigger() RETURNS trigger
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF NEW.topic = 'nodes' THEN
        PERFORM pg_notify('pdb_cdc_nodes', '');
    ELSIF NEW.topic = 'edges' THEN
        PERFORM pg_notify('pdb_cdc_edges', '');
    END IF;
    PERFORM pg_notify('pdb_cdc', CASE NEW.topic WHEN 'nodes' THEN 'nodes'
                                                WHEN 'edges' THEN 'edges' ELSE '' END);
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- NOTIFY trigger on the CDC log.  The WHEN clause keeps a write off the lock
-- at no more than a setting's read when nobody asked for the push.
DROP TRIGGER IF EXISTS pdb_cdc_notify_trigger ON pdb_cdc_log;
CREATE TRIGGER pdb_cdc_notify_trigger
    AFTER INSERT ON pdb_cdc_log
    FOR EACH ROW
    WHEN (current_setting('plexaridb.cdc_notify', true) = 'on')
    EXECUTE FUNCTION pdb_cdc_notify_trigger();

-- Helper: list available CDC channels and their descriptions
CREATE OR REPLACE FUNCTION pdb_cdc_channels()
RETURNS TABLE (
    channel TEXT,
    description TEXT
) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY VALUES
        ('pdb_cdc'::text,       'All graph mutations (nodes + edges)'::text),
        ('pdb_cdc_nodes'::text,  'Node mutations only (INSERT/UPDATE/DELETE on pdb_nodes)'::text),
        ('pdb_cdc_edges'::text,  'Edge mutations only (INSERT/DELETE on pdb_edges)'::text);
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_cdc_channels() IS
'Lists available CDC LISTEN/NOTIFY channels.

Clients can subscribe to real-time graph mutation events using
PostgreSQL LISTEN command on these channels, once plexaridb.cdc_notify is
on.  It is off by default: with it on, every writer commits one at a time.

Example:
  SELECT * FROM pdb_cdc_channels();
  ALTER DATABASE mydb SET plexaridb.cdc_notify = on;
  LISTEN pdb_cdc;  -- then poll with SELECT 1; to receive notifications
';

-- Summary view of CDC capabilities
CREATE OR REPLACE FUNCTION pdb_cdc_info()
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_log_count BIGINT;
    v_consumer_count BIGINT;
    v_oldest_entry TIMESTAMPTZ;
    v_newest_entry TIMESTAMPTZ;
    v_notify_enabled BOOLEAN;
BEGIN
    SELECT count(*), min(ts), max(ts) INTO v_log_count, v_oldest_entry, v_newest_entry
    FROM pdb_cdc_log;

    SELECT count(DISTINCT consumer_group) INTO v_consumer_count
    FROM pdb_cdc_offsets;

    v_notify_enabled := coalesce(current_setting('plexaridb.cdc_notify', true), 'off') = 'on';

    RETURN jsonb_build_object(
        'poll_api', jsonb_build_object(
            'functions', jsonb_build_array('pdb_cdc_consumer_start', 'pdb_cdc_poll', 'pdb_cdc_commit',
                                           'pdb_cdc_status', 'pdb_cdc_peek'),
            'log_entries', v_log_count,
            'active_consumers', v_consumer_count,
            'oldest_entry', v_oldest_entry,
            'newest_entry', v_newest_entry
        ),
        'notify_api', jsonb_build_object(
            'enabled', v_notify_enabled,
            'channels', jsonb_build_array('pdb_cdc', 'pdb_cdc_nodes', 'pdb_cdc_edges')
        ),
        'feed_api', jsonb_build_array('pdb_cdc_feed_start', 'pdb_cdc_feed_read'),
        'cleanup', 'pdb_cdc_cleanup(retention_hours)'
    );
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_cdc_info() IS
'Summary of all CDC capabilities: the consumer functions, the feed, the NOTIFY
channels and the retention cleanup.

Example:
  SELECT pdb_cdc_info();
';

-- ============================================================================
-- Collaborative Knowledge Graph Functions
--
-- Built on the CDC log to provide real-time collaboration awareness:
-- who is editing what, conflict detection, and recent-activity review.
-- ============================================================================

-- Recent changes feed: human-readable activity log for collaboration
CREATE OR REPLACE FUNCTION pdb_recent_changes(
    p_minutes INT DEFAULT 60,
    p_limit INT DEFAULT 50
)
RETURNS TABLE (
    change_id   BIGINT,
    action      TEXT,
    entity      TEXT,
    detail      TEXT,
    changed_at  TIMESTAMPTZ,
    session_id  BIGINT
) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT
        l.seq_id,
        l.op,
        l.topic || ':' || l.entity_id,
        CASE
            WHEN l.topic = 'nodes' THEN
                l.op || ' ' || COALESCE(l.entity_type, 'node') ||
                ' (' || COALESCE(l.properties->>'name', '#' || l.entity_id::text) || ')'
            WHEN l.topic = 'edges' THEN
                l.op || ' ' || COALESCE(l.entity_type, 'edge') ||
                ' [' || COALESCE(l.source_id::text, '?') || ' → ' || COALESCE(l.target_id::text, '?') || ']'
            ELSE l.op || ' ' || l.topic || ':' || l.entity_id
        END,
        l.ts,
        l.txid
    FROM pdb_cdc_log l
    WHERE l.ts >= now() - (p_minutes || ' minutes')::interval
    ORDER BY l.seq_id DESC
    LIMIT p_limit;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_recent_changes(INT, INT) IS
'Human-readable activity feed for collaborative knowledge graph editing.

Shows recent node/edge mutations with readable summaries.
Built on the CDC log — requires CDC triggers to be active.

Parameters:
  p_minutes — Look back window (default: 60 minutes)
  p_limit   — Max results (default: 50)

Examples:
  SELECT * FROM pdb_recent_changes();
  SELECT * FROM pdb_recent_changes(1440, 100);  -- last 24 hours
';

-- Collaborative status: who's editing, what changed, conflict detection
CREATE OR REPLACE FUNCTION pdb_collaborative_status(
    p_window_minutes INT DEFAULT 15
)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_active_sessions BIGINT;
    v_recent_changes BIGINT;
    v_nodes_changed BIGINT;
    v_edges_changed BIGINT;
    v_hot_entities JSONB;
    v_result JSONB;
BEGIN
    -- Count distinct sessions (transactions) in window
    SELECT count(DISTINCT txid) INTO v_active_sessions
    FROM pdb_cdc_log
    WHERE ts >= now() - (p_window_minutes || ' minutes')::interval;

    -- Count total changes
    SELECT count(*) INTO v_recent_changes
    FROM pdb_cdc_log
    WHERE ts >= now() - (p_window_minutes || ' minutes')::interval;

    -- Breakdown by topic
    SELECT count(*) INTO v_nodes_changed
    FROM pdb_cdc_log
    WHERE ts >= now() - (p_window_minutes || ' minutes')::interval
      AND topic = 'nodes';

    SELECT count(*) INTO v_edges_changed
    FROM pdb_cdc_log
    WHERE ts >= now() - (p_window_minutes || ' minutes')::interval
      AND topic = 'edges';

    -- Hot entities: entities modified by multiple sessions (conflict risk)
    SELECT COALESCE(jsonb_agg(hot), '[]'::jsonb) INTO v_hot_entities
    FROM (
        SELECT jsonb_build_object(
            'entity', topic || ':' || entity_id,
            'type', entity_type,
            'sessions', count(DISTINCT txid),
            'edits', count(*)
        ) AS hot
        FROM pdb_cdc_log
        WHERE ts >= now() - (p_window_minutes || ' minutes')::interval
        GROUP BY topic, entity_id, entity_type
        HAVING count(DISTINCT txid) > 1
        ORDER BY count(DISTINCT txid) DESC
        LIMIT 10
    ) sub;

    v_result := jsonb_build_object(
        'window_minutes', p_window_minutes,
        'active_sessions', v_active_sessions,
        'total_changes', v_recent_changes,
        'node_changes', v_nodes_changed,
        'edge_changes', v_edges_changed,
        'hot_entities', v_hot_entities,
        'status', CASE
            WHEN v_recent_changes = 0 THEN 'idle'
            WHEN v_active_sessions = 1 THEN 'single_editor'
            ELSE 'collaborative'
        END
    );

    RETURN v_result;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_collaborative_status(INT) IS
'Collaborative editing awareness for knowledge graph teams.

Shows: active editors (sessions), change counts, and "hot entities"
(nodes/edges modified by multiple sessions — potential conflict indicators).

Parameters:
  p_window_minutes — Look-back window (default: 15 minutes)

Status values:
  idle             — no changes in window
  single_editor    — one session active
  collaborative    — multiple sessions editing concurrently

Examples:
  SELECT pdb_collaborative_status();
  SELECT pdb_collaborative_status(60);  -- last hour
';

-- Retention cleanup: delete changes older than retention period
CREATE OR REPLACE FUNCTION pdb_cdc_cleanup(
    p_retention_hours INT DEFAULT 168  -- 7 days default
) RETURNS BIGINT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    deleted_count BIGINT;
BEGIN
    -- Nothing a consumer has not been delivered: a row is kept while some
    -- consumer's committed position (its feed state's prev snapshot) does
    -- not see its transaction, whatever its age.  A consumer with no position
    -- yet starts at the log's beginning and keeps every row.
    DELETE FROM pdb_cdc_log l
    WHERE l.ts < now() - (p_retention_hours || ' hours')::interval
      AND NOT EXISTS (
          SELECT 1 FROM pdb_cdc_offsets o
           WHERE NOT pg_visible_in_snapshot(
                     l.txid::text::xid8,
                     split_part(COALESCE(o.feed_state, '1:1:;;0'), ';', 1)::pg_snapshot));

    GET DIAGNOSTICS deleted_count = ROW_COUNT;
    RETURN deleted_count;
END;
$$ LANGUAGE plpgsql;

