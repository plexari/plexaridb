# Isolation test: the change feed (pdb_cdc_feed_start / pdb_cdc_feed_read)
# delivers every committed change once, by snapshot pairs: a batch is the
# rows of the transactions that became visible since the last one, so a
# writer holding a lower seq_id that commits after a higher one is
# delivered when it commits, as is one open when the feed starts, one
# prepared, and one whose first write is a relationship delete (it draws
# its seq_id before its xid).  The reader keeps its state in a temp table;
# reads return at most 2 rows, so a batch of 3 pages.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    SELECT * FROM pdb_cypher('MATCH (n:IsoFeedA) DETACH DELETE n');
    DELETE FROM pdb_nodes WHERE node_type = 'IsoFeed';
}
setup
{
    SELECT pdb_create_node(4790101, 'IsoFeedA', jsonb_build_object());
    SELECT pdb_create_node(4790102, 'IsoFeedA', jsonb_build_object());
}
setup
{
    SELECT pdb_create_edge(4790101, 4790102, 'ISOFEED');
}

teardown
{
    SELECT * FROM pdb_cypher('MATCH (n:IsoFeedA) DETACH DELETE n');
    DELETE FROM pdb_nodes WHERE node_type = 'IsoFeed';
    DELETE FROM pdb_cdc_log WHERE entity_type IN ('IsoFeed', 'IsoFeedA', 'ISOFEED');
}

session w1
step w1_begin  { BEGIN; }
step w1_write  { SELECT pdb_create_node(4790001, 'IsoFeed', jsonb_build_object()); }
step w1_commit { COMMIT; }

session w2
step w2_write  { SELECT pdb_create_node(4790002, 'IsoFeed', jsonb_build_object()); }
step w2_three  { SELECT pdb_create_node(i, 'IsoFeed', jsonb_build_object()) FROM generate_series(4790011, 4790013) i; }

session w3
step w3_begin  { BEGIN; }
step w3_del    { SELECT * FROM pdb_cypher('MATCH (:IsoFeedA)-[r:ISOFEED]->(:IsoFeedA) DELETE r RETURN count(*) AS deleted'); }
step w3_commit { COMMIT; }

session w4
step w4_begin   { BEGIN; }
step w4_write   { SELECT pdb_create_node(4790004, 'IsoFeed', jsonb_build_object()); }
step w4_prepare { PREPARE TRANSACTION 'iso_cdc_feed_w4'; }
step w4_commit  { COMMIT PREPARED 'iso_cdc_feed_w4'; }

session f
setup
{
    SET client_min_messages = warning;
    CREATE TEMP TABLE IF NOT EXISTS feed_state (s text);
    TRUNCATE feed_state;
    INSERT INTO feed_state VALUES (NULL);
}
step f_start { UPDATE feed_state SET s = pdb_cdc_feed_start(); }
step f_read
{
    WITH r AS MATERIALIZED (SELECT * FROM pdb_cdc_feed_read((SELECT s FROM feed_state), 2)),
         u AS (UPDATE feed_state SET s = (SELECT r.state FROM r WHERE r.seq_id IS NULL))
    SELECT r.op, r.entity_type, CASE WHEN r.topic = 'nodes' THEN r.entity_id END AS node
      FROM r WHERE r.seq_id IS NOT NULL ORDER BY r.seq_id;
}

# A writer open across two reads with the lower seq_id: the later writer
# first, then the open one once it commits, never lost.
permutation f_start w1_begin w1_write w2_write f_read f_read w1_commit f_read f_read

# A transaction open when the feed starts is delivered when it commits.
permutation w1_begin w1_write f_start w2_write f_read w1_commit f_read

# A relationship delete as a transaction's first write.
permutation f_start w3_begin w3_del f_read w3_commit f_read

# Three rows in one transaction page 2 then 1, then nothing.
permutation f_start w2_three f_read f_read f_read

# A prepared transaction holds back its own rows alone.
permutation f_start w4_begin w4_write w4_prepare w2_write f_read w4_commit f_read
