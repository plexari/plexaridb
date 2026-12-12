# Isolation test: a walk under row security answered from the store while
# another session writes relationships.
#
# The store's filtered readers overlay the pending relationship entries per
# node, as the snapshot sees them, and judge each entry as a base entry is
# judged: its type admitted and both its ends visible.  Another session
# removes a base relationship and adds three: one to a visible node, one to
# a node of another tenant, and one on from that node to a visible node.
# Uncommitted, none of it is seen; committed, a statement that begins after
# sees the removal and the visible addition, and never reaches the node
# behind the hidden one.  A REPEATABLE READ snapshot taken before the commit
# keeps the graph as it was, also once another session has rebuilt the
# store with the commit in it.  Every answer is printed beside the SQL form's
# (plexaridb.store_row_filter off).

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    SET client_min_messages = warning;
    DROP ROLE IF EXISTS pdb_test_rlso_iso;
    CREATE ROLE pdb_test_rlso_iso;
    SELECT plexaridb.pdb_grant_tenant_access('pdb_test_rlso_iso') IS NOT NULL AS granted;
    DELETE FROM plexaridb.pdb_edges WHERE edge_id BETWEEN 927100 AND 927199;
    DELETE FROM plexaridb.pdb_nodes WHERE node_id BETWEEN 927000 AND 927099;
    INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels, properties) VALUES
        (927001, 'IsoRlsOverlay', ARRAY['IsoRlsOverlay'], jsonb_build_object('tenant_id', 'ta', 'k', 1)),
        (927002, 'IsoRlsOverlay', ARRAY['IsoRlsOverlay'], jsonb_build_object('tenant_id', 'ta')),
        (927003, 'IsoRlsOverlay', ARRAY['IsoRlsOverlay'], jsonb_build_object('tenant_id', 'tb')),
        (927004, 'IsoRlsOverlay', ARRAY['IsoRlsOverlay'], jsonb_build_object('tenant_id', 'ta')),
        (927005, 'IsoRlsOverlay', ARRAY['IsoRlsOverlay'], jsonb_build_object('tenant_id', 'ta')),
        (927006, 'IsoRlsOverlay', ARRAY['IsoRlsOverlay'], jsonb_build_object('tenant_id', 'ta'));
    INSERT INTO plexaridb.pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
        (927101, 927001, 927002, 'ISO_RLSO'),
        (927102, 927001, 927005, 'ISO_RLSO');
    SELECT plexaridb.pdb_enable_rls(enforce_tenant := false) IS NOT NULL AS rls_on;
    CREATE POLICY iso_rlso_tenant ON plexaridb.pdb_nodes AS RESTRICTIVE FOR SELECT
        TO pdb_test_rlso_iso
        USING (properties->'tenant_id' = to_jsonb(current_setting('rlso.tenant', true)));
}
setup
{
    -- Its own transaction: a build takes in committed writes only.
    SELECT plexaridb.pdb_graph_store_build() IS NOT NULL AS built;
}

teardown
{
    SET client_min_messages = warning;
    DROP POLICY iso_rlso_tenant ON plexaridb.pdb_nodes;
    SELECT plexaridb.pdb_disable_rls() IS NOT NULL AS rls_off;
    DELETE FROM plexaridb.pdb_edges WHERE edge_id BETWEEN 927100 AND 927199;
    DELETE FROM plexaridb.pdb_nodes WHERE node_id BETWEEN 927000 AND 927099;
    DROP OWNED BY pdb_test_rlso_iso;
    DROP ROLE pdb_test_rlso_iso;
    SELECT plexaridb.pdb_graph_store_build() IS NOT NULL AS rebuilt;
}

session s1
setup { SET search_path = plexaridb, public; }
step s1_walk
{
    BEGIN;
    SET LOCAL ROLE pdb_test_rlso_iso;
    SET LOCAL rlso.tenant = 'ta';
    SELECT coalesce(array_agg(r::text ORDER BY r::text), ARRAY[]::text[]) AS store_walk
      FROM pdb_cypher('MATCH (a)-[:ISO_RLSO*1..3]->(c) WHERE id(a) = 927001 RETURN DISTINCT id(c)') r;
    SET LOCAL plexaridb.store_row_filter = off;
    SELECT coalesce(array_agg(r::text ORDER BY r::text), ARRAY[]::text[]) AS sql_walk
      FROM pdb_cypher('MATCH (a)-[:ISO_RLSO*1..3]->(c) WHERE id(a) = 927001 RETURN DISTINCT id(c)') r;
    COMMIT;
}
# The snapshot is taken by a statement that reads no graph table.
step s1_begin_rr
{
    BEGIN ISOLATION LEVEL REPEATABLE READ;
    SET LOCAL ROLE pdb_test_rlso_iso;
    SET LOCAL rlso.tenant = 'ta';
    SELECT 1 AS snapshot_taken;
}
step s1_walk_rr
{
    SELECT coalesce(array_agg(r::text ORDER BY r::text), ARRAY[]::text[]) AS store_walk
      FROM pdb_cypher('MATCH (a)-[:ISO_RLSO*1..3]->(c) WHERE id(a) = 927001 RETURN DISTINCT id(c)') r;
    SET LOCAL plexaridb.store_row_filter = off;
    SELECT coalesce(array_agg(r::text ORDER BY r::text), ARRAY[]::text[]) AS sql_walk
      FROM pdb_cypher('MATCH (a)-[:ISO_RLSO*1..3]->(c) WHERE id(a) = 927001 RETURN DISTINCT id(c)') r;
    SET LOCAL plexaridb.store_row_filter = on;
}
step s1_shapes_rr
{
    CREATE TEMP TABLE rlso_admitted AS SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS n;
    SELECT 'hop' AS shape,
           (SELECT coalesce(array_agg(r::text ORDER BY r::text), ARRAY[]::text[])
              FROM pdb_cypher('MATCH (a)-[:ISO_RLSO]->(b) WHERE id(a) = 927001 RETURN id(b)') r) AS store_answer;
    SELECT 'hop2' AS shape,
           (SELECT coalesce(array_agg(r::text ORDER BY r::text), ARRAY[]::text[])
              FROM pdb_cypher('MATCH (a)-[:ISO_RLSO]->()-[:ISO_RLSO]->(c) WHERE id(a) = 927001 RETURN DISTINCT id(c)') r) AS store_answer;
    SELECT 'walk' AS shape,
           (SELECT coalesce(array_agg(r::text ORDER BY r::text), ARRAY[]::text[])
              FROM pdb_cypher('MATCH (a)-[:ISO_RLSO*1..3]->(c) WHERE id(a) = 927001 RETURN DISTINCT id(c)') r) AS store_answer;
    SELECT 'level' AS shape,
           (SELECT coalesce(array_agg(r::text ORDER BY r::text), ARRAY[]::text[])
              FROM pdb_cypher('MATCH (a:IsoRlsOverlay)-[:ISO_RLSO*1..3]->(c) WHERE a.k = 1 RETURN DISTINCT id(c)') r) AS store_answer;
    SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint > n AS store_served FROM rlso_admitted;
}
step s1_shapes_rr_sql
{
    SET LOCAL plexaridb.store_row_filter = off;
    SELECT 'hop' AS shape,
           (SELECT coalesce(array_agg(r::text ORDER BY r::text), ARRAY[]::text[])
              FROM pdb_cypher('MATCH (a)-[:ISO_RLSO]->(b) WHERE id(a) = 927001 RETURN id(b)') r) AS sql_answer;
    SELECT 'hop2' AS shape,
           (SELECT coalesce(array_agg(r::text ORDER BY r::text), ARRAY[]::text[])
              FROM pdb_cypher('MATCH (a)-[:ISO_RLSO]->()-[:ISO_RLSO]->(c) WHERE id(a) = 927001 RETURN DISTINCT id(c)') r) AS sql_answer;
    SELECT 'walk' AS shape,
           (SELECT coalesce(array_agg(r::text ORDER BY r::text), ARRAY[]::text[])
              FROM pdb_cypher('MATCH (a)-[:ISO_RLSO*1..3]->(c) WHERE id(a) = 927001 RETURN DISTINCT id(c)') r) AS sql_answer;
    SELECT 'level' AS shape,
           (SELECT coalesce(array_agg(r::text ORDER BY r::text), ARRAY[]::text[])
              FROM pdb_cypher('MATCH (a:IsoRlsOverlay)-[:ISO_RLSO*1..3]->(c) WHERE a.k = 1 RETURN DISTINCT id(c)') r) AS sql_answer;
    SET LOCAL plexaridb.store_row_filter = on;
}
step s1_commit { COMMIT; }

session s2
setup { SET search_path = plexaridb, public; }
step s2_begin { BEGIN; }
step s2_write
{
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
        (927110, 927002, 927006, 'ISO_RLSO'),
        (927111, 927001, 927003, 'ISO_RLSO'),
        (927112, 927003, 927004, 'ISO_RLSO');
    DELETE FROM pdb_edges WHERE edge_id = 927102;
}
step s2_write_node
{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
        (927007, 'IsoRlsOverlay', ARRAY['IsoRlsOverlay'], jsonb_build_object('tenant_id', 'ta'));
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
        (927113, 927001, 927007, 'ISO_RLSO');
}
step s2_commit { COMMIT; }
# The build runs in its own transaction, after the write commits.  It takes
# in only the changes every open snapshot already sees, and held_back says
# whether it left some in the delta for an older snapshot.
step s2_build
{
    SELECT pdb_graph_store_build() IS NOT NULL AS rebuilt;
    SELECT pdb_graph_store_info() ~ 'build_fold_held=[1-9]' AS held_back;
}

# Uncommitted: 2 and 5, as built; committed: 2 and 6, and never 4.
permutation s2_begin s2_write s1_walk s2_commit s1_walk
# A snapshot from before the commit keeps 2 and 5 on both paths.
permutation s1_begin_rr s2_begin s2_write s2_commit s1_walk_rr s1_commit
# A snapshot from before a commit (relationships and a new node) and a
# rebuild after it: the build holds back what the open snapshot cannot see
# (build_fold_held), so every shape, served by the store (store_filter_admitted
# grows),
# answers the snapshot's graph (2 and 5) as the SQL form does.
permutation s1_begin_rr s2_begin s2_write s2_write_node s2_commit s2_build s1_shapes_rr s1_shapes_rr_sql s1_commit
