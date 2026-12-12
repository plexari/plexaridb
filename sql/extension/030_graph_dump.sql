-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- The graph in a logical dump: one carrier table
-- ============================================================================
-- pg_dump writes the data of an extension's tables only when they are
-- marked with pg_extension_config_dump, and marking the graph tables
-- themselves cannot restore: pg_dump orders marked tables by foreign keys
-- alone, so the relationships load before their nodes and are refused.  So
-- one table, pdb_graph_dump, is marked instead.  It sits on an access
-- method of its own (pdb_graph_dump_am) and holds no rows:
--
--   * reading it (pg_dump's COPY ... TO) streams the graph as rows of
--     (kind, body), from the one snapshot the read runs under: a header
--     row, then the named graphs, the registrations of graphs over the
--     database's own tables with their node maps and pending changes, the
--     property graphs, the relationship types, the nodes, their named-graph
--     memberships, the nodes that left the default graph, the
--     relationships and their named-graph rows, then an end row holding
--     the count of each kind;
--   * writing it (pg_restore's COPY ... FROM, or psql running a plain
--     dump's INSERTs) parks each row in _pdb_graph_dump_park, and the end
--     row checks the parked stream and writes the graph in the end row's
--     transaction.
--
-- Both are a superuser's: the table and the park are revoked from PUBLIC,
-- and a read or a write refuses any other role.  A confined role would
-- dump part of the graph, or all of it past its confinement, and would
-- judge a restore's target empty from the part of it that it sees.  A
-- write into the table is a restore and nothing else.  Session graphs are
-- never carried.  A registered graph comes back unverified: nothing syncs
-- it or reads its sources until pdb_mapped_graph_verify, below, has
-- checked it against the restored tables.
-- The relationships' named-graph rows travel only to be compared with what
-- the restore derives.  The counts, full-text documents and the store's
-- base are rebuilt from the rows rather than carried; the row-security
-- record travels as a table of its own.

CREATE OR REPLACE FUNCTION pdb_graph_dump_am_handler(internal)
RETURNS table_am_handler
AS 'MODULE_PATHNAME', 'pdb_graph_dump_am_handler'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_graph_dump_am_handler(internal) IS
'Handler for pdb_graph_dump_am, the access method of pdb_graph_dump: a read
streams the graph for pg_dump, a write parks a restored stream and its end
row writes the graph.';

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_am WHERE amname = 'pdb_graph_dump_am') THEN
        CREATE ACCESS METHOD pdb_graph_dump_am
            TYPE TABLE HANDLER pdb_graph_dump_am_handler;
    END IF;
END $$;

-- The carrier.  The kinds are listed in the order a stream holds them.
CREATE TABLE IF NOT EXISTS pdb_graph_dump (
    kind TEXT NOT NULL
        CHECK (kind IN ('header', 'graph', 'registration', 'node_map', 'change',
                        'property_graph', 'edge_type', 'node', 'membership', 'departure',
                        'relationship', 'scope', 'end')),
    body JSONB NOT NULL
) USING pdb_graph_dump_am;

REVOKE ALL ON pdb_graph_dump FROM PUBLIC;
SELECT pg_catalog.pg_extension_config_dump('pdb_graph_dump', '');

COMMENT ON TABLE pdb_graph_dump IS
'The graph as pg_dump carries it.  Reading it streams the graph; writing it
is a restore, which its end row applies.  A superuser''s table: see the
backups page of the documentation.';

-- The park: the rows of a stream being restored, in arrival order, until
-- its end row.  A restore without a single transaction (a plain dump run by
-- psql, or pg_restore without -1) commits each row on its own, so the park
-- outlives a statement; a stream's header empties it, and the janitor
-- empties a park nothing has written to for a day
-- (_pdb_graph_dump_park_sweep).  Not marked for pg_dump.  A second restore
-- run beside the first empties its park at the second header, and the first
-- then refuses at its end row: restore one dump into a database at a time.
CREATE SEQUENCE IF NOT EXISTS _pdb_graph_dump_park_pos;
CREATE TABLE IF NOT EXISTS _pdb_graph_dump_park (
    pos       BIGINT NOT NULL DEFAULT nextval('_pdb_graph_dump_park_pos'),
    kind      TEXT NOT NULL,
    body      JSONB NOT NULL,
    parked_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    -- The login whose restore parked the row: an end row applies only rows
    -- its own login parked.
    parked_by NAME NOT NULL DEFAULT SESSION_USER
);
REVOKE ALL ON _pdb_graph_dump_park FROM PUBLIC;
REVOKE ALL ON SEQUENCE _pdb_graph_dump_park_pos FROM PUBLIC;

COMMENT ON TABLE _pdb_graph_dump_park IS
'The rows of a graph stream being restored through pdb_graph_dump, until its
end row applies them.  Readable by the extension''s owner only.';

-- Empty a park nothing has written to for a day: a restore that stopped
-- before its end row.  A restore still running writes a row at least as
-- often as its client sends one, and a header empties the park anyway, so
-- the sweep only frees the space of an abandoned one.
CREATE OR REPLACE FUNCTION _pdb_graph_dump_park_sweep()
RETURNS BIGINT
LANGUAGE plpgsql
SET search_path = pg_catalog, plexaridb, pg_temp
AS $$
DECLARE
    n BIGINT := 0;
BEGIN
    IF (SELECT max(parked_at) FROM plexaridb._pdb_graph_dump_park)
           < clock_timestamp() - interval '1 day' THEN
        DELETE FROM plexaridb._pdb_graph_dump_park;
        GET DIAGNOSTICS n = ROW_COUNT;
        RAISE LOG 'pdb_graph_dump: emptied an abandoned restore''s park of % rows', n;
    END IF;
    RETURN n;
END $$;
REVOKE ALL ON FUNCTION _pdb_graph_dump_park_sweep() FROM PUBLIC;

COMMENT ON FUNCTION _pdb_graph_dump_park_sweep() IS
'Empty the graph restore park when nothing has written to it for a day.
The janitor calls it; it returns the number of rows removed.';

-- ============================================================================
-- A registered graph after a restore
-- ============================================================================
-- A restore brings a registered graph back as the dump read it, its
-- mappings unverified (pdb_mapped_graph_mappings.verified): the carrier
-- resolved each source by name but could not read the sources, which load
-- beside it, nor judge the owner's privileges, which are granted after it.
-- Until a superuser verifies the graph nothing syncs it, no worker refreshes
-- it, and no read or write reaches a topology graph's sources; a copying
-- graph's rows stay readable.

-- Whether an end row is being applied in this session: the graph hooks'
-- dispatch asks, so the restore's writes do not run them again.
CREATE OR REPLACE FUNCTION _pdb_graph_dump_applying()
RETURNS BOOLEAN
AS 'MODULE_PATHNAME', '_pdb_graph_dump_applying' LANGUAGE C VOLATILE;
REVOKE EXECUTE ON FUNCTION _pdb_graph_dump_applying() FROM PUBLIC;

-- What is wrong with a mapping by the object ids it holds now, or NULL: the
-- check the restore ran when it resolved the mapping (graph_dump.c).
CREATE OR REPLACE FUNCTION _pdb_mapped_registration_problem(p_mapping_id INTEGER)
RETURNS TEXT
AS 'MODULE_PATHNAME', '_pdb_mapped_registration_problem' LANGUAGE C VOLATILE STRICT;
REVOKE EXECUTE ON FUNCTION _pdb_mapped_registration_problem(INTEGER) FROM PUBLIC;

-- Text for a message, with every control character written as \xNN, and
-- a name for one, quoted as an identifier first.  A registration's names
-- come from a dump file, which is untrusted text: a name holding a newline
-- would otherwise forge a line of the server log or of a report.  The
-- carrier's C side spells names the same way (gd_name in graph_dump.c).
CREATE OR REPLACE FUNCTION _pdb_dump_text(p_text TEXT)
RETURNS TEXT
LANGUAGE sql IMMUTABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT COALESCE(string_agg(CASE WHEN ascii(t.c) < 32 OR ascii(t.c) = 127
                                    THEN '\x' || lpad(to_hex(ascii(t.c)), 2, '0')
                                    ELSE t.c END, '' ORDER BY t.o), '')
      FROM regexp_split_to_table(COALESCE(p_text, ''), '') WITH ORDINALITY t(c, o)
$$;
REVOKE EXECUTE ON FUNCTION _pdb_dump_text(TEXT) FROM PUBLIC;

CREATE OR REPLACE FUNCTION _pdb_dump_name(p_name TEXT)
RETURNS TEXT
LANGUAGE sql IMMUTABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT _pdb_dump_text(quote_ident(COALESCE(p_name, ''))) $$;
REVOKE EXECUTE ON FUNCTION _pdb_dump_name(TEXT) FROM PUBLIC;

-- The part of the verify that reads the sources, run as the graph's owner
-- inside the owner switch (_pdb_mapped_as_owner's 'verify' action): each
-- source is named from its object id (_pdb_mapped_source_rel, which also
-- refuses one whose row security applies to the owner), and each node
-- source's keys are compared with the node map both ways.  A key a pending
-- change names is left out of the compare: the first refresh takes it.
-- With p_resync nothing is compared, since the resync rebuilds the graph
-- from the sources.  Returns the mismatches as [{check, detail}].
CREATE OR REPLACE FUNCTION _pdb_mapped_verify_body(p_graph_name TEXT, p_resync BOOLEAN)
RETURNS JSONB
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_m       RECORD;
    v_src     TEXT;
    v_missing BIGINT;
    v_extra   BIGINT;
    v_out     JSONB := '[]';
BEGIN
    PERFORM _pdb_mapped_owner_guard(p_graph_name);
    FOR v_m IN
        SELECT DISTINCT ON (m.source_schema, m.source_table)
               m.graph_id, m.source_schema, m.source_table, m.mapping_type,
               COALESCE(m.id_columns, ARRAY[m.id_column]) AS cols
          FROM pdb_mapped_graph_mappings m
         WHERE m.graph_name = p_graph_name
         ORDER BY m.source_schema, m.source_table, (m.mapping_type = 'node') DESC
    LOOP
        BEGIN
            v_src := _pdb_mapped_source_rel(v_m.graph_id, v_m.source_schema, v_m.source_table);
            IF v_m.mapping_type = 'node' AND NOT p_resync THEN
                EXECUTE format(
                    'WITH s AS MATERIALIZED (SELECT %s AS k FROM %s src),
                          mm AS MATERIALIZED (
                              SELECT nm.source_pk AS k FROM pdb_mapped_node_map nm
                               WHERE nm.graph_id = $1 AND nm.source_schema = $2
                                 AND nm.source_table = $3 AND nm.deleted_at IS NULL),
                          pend AS MATERIALIZED (
                              SELECT l.source_pk FROM pdb_mapped_change_log l
                               WHERE l.graph_id = $1 AND l.source_schema = $2
                                 AND l.source_table = $3 AND l.applied_at IS NULL)
                     SELECT (SELECT count(*) FROM s
                              WHERE NOT EXISTS (SELECT 1 FROM mm WHERE mm.k = s.k)
                                AND NOT EXISTS (SELECT 1 FROM pend
                                                 WHERE pend.source_pk = array_to_string(s.k, chr(31)))),
                            (SELECT count(*) FROM mm
                              WHERE NOT EXISTS (SELECT 1 FROM s WHERE s.k = mm.k)
                                AND NOT EXISTS (SELECT 1 FROM pend
                                                 WHERE pend.source_pk = array_to_string(mm.k, chr(31))))',
                    _pdb_composite_pk_expr(v_m.cols), v_src)
                    INTO v_missing, v_extra
                    USING v_m.graph_id, v_m.source_schema, v_m.source_table;
                PERFORM _pdb_mapped_source_held(v_m.graph_id, v_m.source_schema, v_m.source_table,
                                                  v_src);
                IF v_missing > 0 THEN
                    v_out := v_out || jsonb_build_object('check', 'node_map', 'detail',
                        format('%s rows of %s.%s have no node in the graph',
                               v_missing, _pdb_dump_name(v_m.source_schema),
                               _pdb_dump_name(v_m.source_table)));
                END IF;
                IF v_extra > 0 THEN
                    v_out := v_out || jsonb_build_object('check', 'node_map', 'detail',
                        format('%s nodes of %s.%s have no row in the source',
                               v_extra, _pdb_dump_name(v_m.source_schema),
                               _pdb_dump_name(v_m.source_table)));
                END IF;
            END IF;
        EXCEPTION
            WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
            WHEN OTHERS THEN
            v_out := v_out || jsonb_build_object('check', 'source', 'detail',
                format('%s.%s: %s', _pdb_dump_name(v_m.source_schema),
                       _pdb_dump_name(v_m.source_table), _pdb_dump_text(SQLERRM)));
        END;
    END LOOP;
    RETURN v_out;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_mapped_verify_body(TEXT, BOOLEAN) FROM PUBLIC;

-- Whether the WAL apply worker follows this database's sources.  Its slot
-- is the server's and never travels in a dump.
CREATE OR REPLACE FUNCTION _pdb_mapped_wal_followed()
RETURNS BOOLEAN
LANGUAGE sql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT COALESCE(current_setting('plexaridb.wal_apply_enabled', true), 'off') = 'on'
       AND current_database() = ANY (string_to_array(
               replace(COALESCE(current_setting('plexaridb.wal_apply_database', true), ''), ' ', ''),
               ','))
$$;
REVOKE EXECUTE ON FUNCTION _pdb_mapped_wal_followed() FROM PUBLIC;

CREATE OR REPLACE FUNCTION pdb_mapped_graph_verify(p_graph_name TEXT, p_resync BOOLEAN DEFAULT false,
                                                     p_privileged_owner BOOLEAN DEFAULT false)
RETURNS TABLE(check_name TEXT, detail TEXT)
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_gid   INTEGER;
    v_owner RECORD;
    v_m     RECORD;
    v_s     RECORD;
    v_why   TEXT;
    v_bad   JSONB := '[]';
BEGIN
    IF NOT COALESCE((SELECT r.rolsuper FROM pg_roles r WHERE r.rolname = current_user), false)
       OR NOT COALESCE((SELECT r.rolsuper FROM pg_roles r WHERE r.rolname = session_user), false) THEN
        RAISE EXCEPTION 'only a superuser may verify a registered graph'
            USING ERRCODE = 'insufficient_privilege';
    END IF;
    SELECT m.graph_id INTO v_gid FROM pdb_mapped_graph_mappings m
     WHERE m.graph_name = p_graph_name LIMIT 1;
    IF v_gid IS NULL THEN
        RAISE EXCEPTION 'Mapped graph "%" does not exist', p_graph_name
            USING ERRCODE = 'undefined_object';
    END IF;

    -- The row-security record (pdb_rls_record) is met: a restore applies
    -- it after the data, and until it is met the graph is refused to every
    -- role but a superuser.
    IF EXISTS (SELECT 1 FROM pdb_rls_record_unmet()) THEN
        v_bad := v_bad || jsonb_build_object('check', 'row_security',
            'detail', 'the row-security record is not met; run pdb_rls_reapply()');
    END IF;

    -- The owner is the role the dump named, by name and by object id.
    SELECT o.owner_oid, o.owner_name, r.rolname, r.rolsuper, r.rolbypassrls INTO v_owner
      FROM pdb_mapped_graph_owner o LEFT JOIN pg_roles r ON r.oid = o.owner_oid
     WHERE o.graph_id = v_gid;
    IF NOT FOUND OR v_owner.rolname IS DISTINCT FROM v_owner.owner_name::text THEN
        v_bad := v_bad || jsonb_build_object('check', 'owner',
            'detail', 'the graph has no owner, or its owner role is gone');
    -- The dump names the owner, and every sync and source read runs as
    -- it: a superuser or a role that bypasses row security would read any
    -- table the dump points a mapping at, past its grants and policies.
    -- Accepting one is the verifying superuser's explicit choice.
    ELSIF (v_owner.rolsuper OR v_owner.rolbypassrls) AND NOT p_privileged_owner THEN
        v_bad := v_bad || jsonb_build_object('check', 'owner_privileged',
            'detail', format('the owner, role %s, is a superuser or bypasses row security; '
                             'verify with p_privileged_owner => true to accept it', _pdb_dump_name(v_owner.rolname)));
    END IF;

    -- Each mapping, by the object ids it holds now.
    FOR v_m IN SELECT m.mapping_id, m.source_schema, m.source_table
                 FROM pdb_mapped_graph_mappings m WHERE m.graph_id = v_gid
                ORDER BY m.mapping_id LOOP
        v_why := _pdb_mapped_registration_problem(v_m.mapping_id);
        IF v_why IS NOT NULL THEN
            v_bad := v_bad || jsonb_build_object('check', 'registration',
                'detail', format('mapping %s (%s.%s): %s', v_m.mapping_id,
                                 _pdb_dump_name(v_m.source_schema),
                                 _pdb_dump_name(v_m.source_table), _pdb_dump_text(v_why)));
        END IF;
    END LOOP;

    -- Each source: the owner may read the columns the graph reads (every
    -- column for a copying source that lists no properties); a topology
    -- source's owner role is one the graph's owner belongs to, row security
    -- is not forced on it, and its policies do not apply to the role that
    -- owns the graph's tables -- the conditions a registration holds.
    IF v_owner.rolname IS NOT NULL THEN
        FOR v_s IN
            SELECT m.source_oid, m.source_schema, m.source_table,
                   bool_or(m.storage = 'topology') AS topology,
                   bool_or(m.mapping_type = 'node' AND m.storage = 'copy'
                           AND m.properties_columns IS NULL) AS all_columns,
                   array_agg(DISTINCT c.col) FILTER (WHERE c.col IS NOT NULL) AS cols
              FROM pdb_mapped_graph_mappings m
              LEFT JOIN LATERAL unnest(COALESCE(m.id_columns, ARRAY[m.id_column])
                                       || COALESCE(m.fk_columns, ARRAY[m.fk_column])
                                       || COALESCE(m.properties_sources, m.properties_columns)) c(col)
                     ON true
             WHERE m.graph_id = v_gid AND m.source_oid IS NOT NULL
               AND EXISTS (SELECT 1 FROM pg_class pc WHERE pc.oid = m.source_oid)
             GROUP BY m.source_oid, m.source_schema, m.source_table
        LOOP
            IF NOT has_table_privilege(v_owner.owner_oid, v_s.source_oid, 'SELECT')
               AND (v_s.all_columns OR EXISTS (
                        SELECT 1 FROM unnest(v_s.cols) c(col)
                         WHERE NOT EXISTS (SELECT 1 FROM pg_attribute a
                                            WHERE a.attrelid = v_s.source_oid AND a.attname = c.col
                                              AND a.attnum > 0 AND NOT a.attisdropped
                                              AND has_column_privilege(v_owner.owner_oid, v_s.source_oid,
                                                                       a.attnum, 'SELECT')))) THEN
                v_bad := v_bad || jsonb_build_object('check', 'owner',
                    'detail', format('the owner, role %s, may not read the columns of %s.%s the graph reads',
                                     _pdb_dump_name(v_owner.rolname), _pdb_dump_name(v_s.source_schema),
                                     _pdb_dump_name(v_s.source_table)));
            END IF;
            IF v_s.topology THEN
                IF NOT pg_has_role(v_owner.owner_oid,
                                   (SELECT pc.relowner FROM pg_class pc WHERE pc.oid = v_s.source_oid),
                                   'MEMBER') THEN
                    v_bad := v_bad || jsonb_build_object('check', 'owner',
                        'detail', format('the owner, role %s, is not a member of the role owning %s.%s',
                                         _pdb_dump_name(v_owner.rolname), _pdb_dump_name(v_s.source_schema),
                                     _pdb_dump_name(v_s.source_table)));
                END IF;
                IF EXISTS (SELECT 1 FROM pg_partition_tree(v_s.source_oid) t
                             JOIN pg_class pc ON pc.oid = t.relid
                            WHERE pc.relrowsecurity AND pc.relforcerowsecurity) THEN
                    v_bad := v_bad || jsonb_build_object('check', 'row_security',
                        'detail', format('row security is forced on %s.%s for its owner',
                                         _pdb_dump_name(v_s.source_schema),
                                         _pdb_dump_name(v_s.source_table)));
                ELSIF EXISTS (SELECT 1 FROM pg_class pc WHERE pc.oid = v_s.source_oid AND pc.relrowsecurity)
                      AND NOT EXISTS (
                          SELECT 1 FROM pg_class nm JOIN pg_roles r ON r.oid = nm.relowner
                           WHERE nm.oid = 'pdb_mapped_node_map'::regclass
                             AND (r.rolsuper OR r.rolbypassrls
                                  OR pg_has_role(nm.relowner,
                                                 (SELECT pc.relowner FROM pg_class pc
                                                   WHERE pc.oid = v_s.source_oid), 'USAGE'))) THEN
                    v_bad := v_bad || jsonb_build_object('check', 'row_security',
                        'detail', format('row security on %s.%s would apply to the role that owns the graph''s tables',
                                         _pdb_dump_name(v_s.source_schema),
                                         _pdb_dump_name(v_s.source_table)));
                END IF;
            END IF;
        END LOOP;
    END IF;

    -- The WAL apply worker's slot is the server's and was not carried: the
    -- changes between the dump and the new slot are in no log, so the graph
    -- is rebuilt from its sources, on request.
    IF _pdb_mapped_wal_followed() AND NOT p_resync THEN
        v_bad := v_bad || jsonb_build_object('check', 'wal',
            'detail', 'the WAL apply worker follows this database, and its slot was not carried; '
                      'verify with p_resync => true to rebuild the graph from its sources');
    END IF;

    -- The sources themselves, read as the owner, once the registration,
    -- the owner's grants and the row-security conditions hold.  The
    -- compare only reads, so it runs beside a privileged owner or a WAL
    -- finding still to be accepted, and its mismatches are reported with
    -- them.
    IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_bad) x
                    WHERE x->>'check' NOT IN ('owner_privileged', 'wal')) THEN
        v_bad := v_bad || COALESCE(
            _pdb_mapped_as_owner(p_graph_name, 'verify', ARRAY[p_resync::text])::jsonb,
            '[{"check": "source", "detail": "the sources could not be read"}]');
    END IF;

    -- Each source's registered name beside the name its object id has now:
    -- the dump chose the first, every read goes to the second.
    RETURN QUERY
    SELECT 'source_name'::text,
           format('registered as %s.%s; reads %s',
                  _pdb_dump_name(m.source_schema), _pdb_dump_name(m.source_table),
                  COALESCE((SELECT _pdb_dump_name(n.nspname) || '.' || _pdb_dump_name(c.relname)
                              FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
                             WHERE c.oid = m.source_oid), 'nothing: the source is gone'))
      FROM (SELECT DISTINCT mm.source_schema, mm.source_table, mm.source_oid
              FROM pdb_mapped_graph_mappings mm
             WHERE mm.graph_id = v_gid AND mm.source_table IS NOT NULL) m
     ORDER BY 2;

    IF v_bad IS DISTINCT FROM '[]'::jsonb THEN
        RETURN QUERY SELECT x->>'check', x->>'detail' FROM jsonb_array_elements(v_bad) x;
        RETURN;
    END IF;

    UPDATE pdb_mapped_graph_mappings m SET verified = true
     WHERE m.graph_id = v_gid AND NOT m.verified;
    INSERT INTO pdb_mapped_refresh_state AS rs (graph_id) VALUES (v_gid)
        ON CONFLICT (graph_id) DO UPDATE SET failures = 0, retry_after = NULL;
    IF p_resync THEN
        PERFORM count(*) FROM pdb_mapped_graph_refresh(p_graph_name);
    END IF;
    check_name := 'verified';
    detail := CASE WHEN p_resync THEN 'verified and rebuilt from its sources'
                   ELSE 'verified; its pending changes reach it at the next refresh' END;
    RETURN NEXT;
END $$;
REVOKE EXECUTE ON FUNCTION pdb_mapped_graph_verify(TEXT, BOOLEAN, BOOLEAN) FROM PUBLIC;

COMMENT ON FUNCTION pdb_mapped_graph_verify(TEXT, BOOLEAN, BOOLEAN) IS
'Check a registered graph a restore brought back against the restored database, and let it sync again. A superuser''s. Returns one ''source_name'' row per source, its registered name beside the name it reads now, then one row per mismatch and changes nothing, or one row ''verified'' and marks the graph verified. It checks each mapping''s source, anchor and key types, the owner''s privileges and the row-security conditions, and compares each node source''s keys with the node map both ways; it does not compare labels or relationship endpoints, which pdb_mapped_graph_refresh rebuilds. With p_resync it compares no keys and rebuilds the graph from its sources instead, which a graph the WAL apply worker follows needs. An owner that is a superuser or bypasses row security is refused unless p_privileged_owner accepts it: every sync and source read runs as the owner the dump named.';
