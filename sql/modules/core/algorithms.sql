-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Graph algorithms written in SQL and PL/pgSQL, and the state tables of the
-- incremental ones.

-- ============================================================================
-- EDGE BETWEENNESS CENTRALITY
-- ============================================================================
-- Ranks edges by the fraction of shortest paths that pass through them.
-- Uses Brandes-style BFS from each node with edge-level backpropagation.
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_edge_betweenness_centrality(
    top_k INTEGER DEFAULT 10,
    directed BOOLEAN DEFAULT false,
    sample_size INTEGER DEFAULT NULL
) RETURNS TABLE (
    edge_id BIGINT,
    from_node BIGINT,
    to_node BIGINT,
    edge_type TEXT,
    betweenness FLOAT8
)
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    n_nodes BIGINT;
    src RECORD;
    src_count INTEGER := 0;
BEGIN
    SELECT COUNT(*) INTO n_nodes FROM plexaridb._pdb_scope_nodes();
    IF n_nodes = 0 THEN
        RETURN;
    END IF;

    -- Temp tables for BFS and accumulation
    CREATE TEMP TABLE IF NOT EXISTS _ebc_scores (
        eid BIGINT PRIMARY KEY,
        score FLOAT8 DEFAULT 0.0
    ) ON COMMIT DROP;
    CREATE TEMP TABLE IF NOT EXISTS _ebc_dist (
        nid BIGINT PRIMARY KEY,
        dist INTEGER,
        sigma FLOAT8  -- number of shortest paths
    ) ON COMMIT DROP;
    CREATE TEMP TABLE IF NOT EXISTS _ebc_pred (
        nid BIGINT,
        pred_nid BIGINT
    ) ON COMMIT DROP;
    CREATE TEMP TABLE IF NOT EXISTS _ebc_delta (
        nid BIGINT PRIMARY KEY,
        delta FLOAT8 DEFAULT 0.0
    ) ON COMMIT DROP;

    TRUNCATE _ebc_scores;

    -- Initialize edge scores
    INSERT INTO _ebc_scores (eid, score)
    SELECT e.edge_id, 0.0 FROM plexaridb._pdb_scope_topology() e;

    -- BFS from each source node (or a sample)
    FOR src IN
        SELECT n.node_id
        FROM plexaridb._pdb_scope_nodes() n
        ORDER BY CASE WHEN sample_size IS NOT NULL THEN random() ELSE n.node_id END
        LIMIT COALESCE(sample_size, n_nodes)
    LOOP
        src_count := src_count + 1;

        -- Clear per-source tables
        TRUNCATE _ebc_dist;
        TRUNCATE _ebc_pred;
        TRUNCATE _ebc_delta;

        -- BFS initialization
        INSERT INTO _ebc_dist (nid, dist, sigma) VALUES (src.node_id, 0, 1.0);

        -- BFS layer expansion
        LOOP
            -- Expand frontier: find neighbors at distance d+1
            INSERT INTO _ebc_dist (nid, dist, sigma)
            SELECT nbr.nid, nbr.d + 1, SUM(nbr.sigma)
            FROM (
                -- Forward edges
                SELECT e.to_node AS nid, d.dist AS d, d.sigma
                FROM _ebc_dist d
                JOIN plexaridb._pdb_scope_topology() e ON e.from_node = d.nid
                WHERE NOT EXISTS (SELECT 1 FROM _ebc_dist x WHERE x.nid = e.to_node)
                UNION ALL
                -- Reverse edges (undirected mode)
                SELECT e.from_node AS nid, d.dist AS d, d.sigma
                FROM _ebc_dist d
                JOIN plexaridb._pdb_scope_topology() e ON e.to_node = d.nid
                WHERE NOT directed
                  AND NOT EXISTS (SELECT 1 FROM _ebc_dist x WHERE x.nid = e.from_node)
            ) nbr
            GROUP BY nbr.nid, nbr.d;

            EXIT WHEN NOT FOUND;

            -- Record predecessors for this layer
            INSERT INTO _ebc_pred (nid, pred_nid)
            SELECT e.to_node, e.from_node
            FROM plexaridb._pdb_scope_topology() e
            JOIN _ebc_dist d1 ON d1.nid = e.from_node
            JOIN _ebc_dist d2 ON d2.nid = e.to_node AND d2.dist = d1.dist + 1;

            IF NOT directed THEN
                INSERT INTO _ebc_pred (nid, pred_nid)
                SELECT e.from_node, e.to_node
                FROM plexaridb._pdb_scope_topology() e
                JOIN _ebc_dist d1 ON d1.nid = e.to_node
                JOIN _ebc_dist d2 ON d2.nid = e.from_node AND d2.dist = d1.dist + 1;
            END IF;
        END LOOP;

        -- Initialize delta for all discovered nodes
        INSERT INTO _ebc_delta (nid, delta)
        SELECT d.nid, 0.0 FROM _ebc_dist d;

        -- Backpropagate: process nodes in reverse BFS order
        -- For each node w (farthest first), propagate delta to predecessors
        -- delta[v] += (sigma[v]/sigma[w]) * (1 + delta[w])
        -- edge_score[v->w] += (sigma[v]/sigma[w]) * (1 + delta[w])
        UPDATE _ebc_delta del SET delta = del.delta + contrib.total_contrib
        FROM (
            SELECT p.pred_nid AS nid,
                   SUM(
                       (dp.sigma / dw.sigma) * (1.0 + COALESCE(dw_delta.delta, 0.0))
                   ) AS total_contrib
            FROM _ebc_pred p
            JOIN _ebc_dist dp ON dp.nid = p.pred_nid
            JOIN _ebc_dist dw ON dw.nid = p.nid
            LEFT JOIN _ebc_delta dw_delta ON dw_delta.nid = p.nid
            GROUP BY p.pred_nid
        ) contrib
        WHERE del.nid = contrib.nid;

        -- Accumulate edge betweenness scores
        -- Each edge (v->w) where v is predecessor of w gets:
        -- (sigma[v]/sigma[w]) * (1 + delta[w])
        UPDATE _ebc_scores es SET score = es.score + edge_contrib.contrib
        FROM (
            SELECT e.edge_id AS eid,
                   (dp.sigma / dw.sigma) * (1.0 + COALESCE(dw_delta.delta, 0.0)) AS contrib
            FROM plexaridb._pdb_scope_topology() e
            JOIN _ebc_pred p ON (p.pred_nid = e.from_node AND p.nid = e.to_node)
            JOIN _ebc_dist dp ON dp.nid = e.from_node
            JOIN _ebc_dist dw ON dw.nid = e.to_node
            LEFT JOIN _ebc_delta dw_delta ON dw_delta.nid = e.to_node
            WHERE dw.sigma > 0
        ) edge_contrib
        WHERE es.eid = edge_contrib.eid;

        -- For undirected, also check reverse direction
        IF NOT directed THEN
            UPDATE _ebc_scores es SET score = es.score + edge_contrib.contrib
            FROM (
                SELECT e.edge_id AS eid,
                       (dp.sigma / dw.sigma) * (1.0 + COALESCE(dw_delta.delta, 0.0)) AS contrib
                FROM plexaridb._pdb_scope_topology() e
                JOIN _ebc_pred p ON (p.pred_nid = e.to_node AND p.nid = e.from_node)
                JOIN _ebc_dist dp ON dp.nid = e.to_node
                JOIN _ebc_dist dw ON dw.nid = e.from_node
                LEFT JOIN _ebc_delta dw_delta ON dw_delta.nid = e.from_node
                WHERE dw.sigma > 0
            ) edge_contrib
            WHERE es.eid = edge_contrib.eid;
        END IF;
    END LOOP;

    -- Normalize: for undirected graphs, divide by 2
    IF NOT directed THEN
        UPDATE _ebc_scores SET score = score / 2.0;
    END IF;

    -- If sampling, scale up
    IF sample_size IS NOT NULL AND src_count > 0 AND src_count < n_nodes THEN
        UPDATE _ebc_scores SET score = score * (n_nodes::FLOAT8 / src_count);
    END IF;

    -- Return top-k results
    RETURN QUERY
    SELECT e.edge_id, e.from_node, e.to_node, e.edge_type, es.score AS betweenness
    FROM _ebc_scores es
    JOIN plexaridb._pdb_scope_edges() e ON e.edge_id = es.eid
    ORDER BY es.score DESC, e.edge_id
    LIMIT top_k;

    -- Clean up
    DROP TABLE IF EXISTS _ebc_scores;
    DROP TABLE IF EXISTS _ebc_dist;
    DROP TABLE IF EXISTS _ebc_pred;
    DROP TABLE IF EXISTS _ebc_delta;
END;
$$;

COMMENT ON FUNCTION pdb_edge_betweenness_centrality(INTEGER, BOOLEAN, INTEGER) IS
'Calculate edge betweenness centrality — ranks edges by shortest path traffic.

Edge betweenness measures how many shortest paths between all pairs of nodes
pass through a given edge. High-betweenness edges are bridges/bottlenecks.

Algorithm: Brandes-style BFS from each source with edge-level backpropagation.
Complexity: O(V * E) for unweighted graphs.

Parameters:
  top_k: Number of top-ranked edges to return (default 10)
  directed: Treat graph as directed (default false = undirected)
  sample_size: Sample N random source nodes for approximation (NULL = exact)

Returns: Table (edge_id, from_node, to_node, edge_type, betweenness)

Examples:
  -- Top 10 bridge edges
  SELECT * FROM pdb_edge_betweenness_centrality();

  -- Top 5 in directed mode
  SELECT * FROM pdb_edge_betweenness_centrality(5, true);

  -- Approximate with 100 random sources
  SELECT * FROM pdb_edge_betweenness_centrality(10, false, 100);

Use Cases:
  - Community detection (Girvan-Newman method)
  - Network vulnerability (which edges to protect?)
  - Traffic bottleneck identification
  - Bridge detection in social networks
';

-- ============================================================================
-- ONLINE/INCREMENTAL PAGERANK
-- ============================================================================

-- ============================================================================
-- Personalized PageRank allows non-uniform initial scores and teleportation
-- vectors. Standard PageRank teleports uniformly to all nodes; PPR teleports
-- back to a specified set of source nodes (seeded/biased PageRank).
-- ============================================================================

-- Personalized PageRank with configurable initial distribution
CREATE OR REPLACE FUNCTION pdb_pagerank_personalized(
    source_nodes BIGINT[] DEFAULT NULL,
    source_weights FLOAT8[] DEFAULT NULL,
    damping FLOAT8 DEFAULT 0.85,
    max_iters INTEGER DEFAULT 20,
    top_k INTEGER DEFAULT 10,
    use_weights BOOLEAN DEFAULT false
) RETURNS TABLE (node_id BIGINT, pagerank_score FLOAT8)
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    n_nodes BIGINT;
    n_sources INTEGER;
    iter INTEGER;
    delta FLOAT8;
BEGIN
    SELECT COUNT(*) INTO n_nodes FROM plexaridb._pdb_scope_nodes();
    IF n_nodes = 0 THEN
        RETURN;
    END IF;

    -- Create temp tables
    CREATE TEMP TABLE IF NOT EXISTS _ppr_cur (nid BIGINT PRIMARY KEY, score FLOAT8) ON COMMIT DROP;
    CREATE TEMP TABLE IF NOT EXISTS _ppr_next (nid BIGINT PRIMARY KEY, score FLOAT8) ON COMMIT DROP;
    CREATE TEMP TABLE IF NOT EXISTS _ppr_teleport (nid BIGINT PRIMARY KEY, prob FLOAT8) ON COMMIT DROP;
    TRUNCATE _ppr_cur;
    TRUNCATE _ppr_next;
    TRUNCATE _ppr_teleport;

    -- Build teleportation vector
    IF source_nodes IS NULL OR array_length(source_nodes, 1) IS NULL THEN
        -- Uniform teleportation (standard PageRank)
        INSERT INTO _ppr_teleport (nid, prob)
        SELECT n.node_id, 1.0 / n_nodes FROM plexaridb._pdb_scope_nodes() n;
    ELSIF source_weights IS NOT NULL AND array_length(source_weights, 1) = array_length(source_nodes, 1) THEN
        -- Custom weighted teleportation
        INSERT INTO _ppr_teleport (nid, prob)
        SELECT s.nid, s.w / NULLIF(total.s, 0.0)
        FROM (
            SELECT unnest(source_nodes) AS nid, unnest(source_weights) AS w
        ) s
        CROSS JOIN (SELECT SUM(unnest) AS s FROM unnest(source_weights)) total
        WHERE EXISTS (SELECT 1 FROM plexaridb._pdb_scope_nodes() n WHERE n.node_id = s.nid);
    ELSE
        -- Uniform over source nodes
        n_sources := array_length(source_nodes, 1);
        INSERT INTO _ppr_teleport (nid, prob)
        SELECT unnest(source_nodes), 1.0 / n_sources;
    END IF;

    -- Initialize: use teleportation vector as initial distribution
    -- (personalized PageRank starts with mass on source nodes)
    INSERT INTO _ppr_cur (nid, score)
    SELECT n.node_id, COALESCE(t.prob, 0.0)
    FROM plexaridb._pdb_scope_nodes() n
    LEFT JOIN _ppr_teleport t ON t.nid = n.node_id;

    -- Power iteration with personalized teleportation
    FOR iter IN 1..max_iters LOOP
        TRUNCATE _ppr_next;

        INSERT INTO _ppr_next (nid, score)
        SELECT
            n.node_id,
            (1.0 - damping) * COALESCE(tp.prob, 0.0)
            + damping * COALESCE(incoming.contrib, 0.0)
        FROM plexaridb._pdb_scope_nodes() n
        LEFT JOIN _ppr_teleport tp ON tp.nid = n.node_id
        LEFT JOIN (
            SELECT
                e.to_node AS nid,
                SUM(
                    c.score
                    * CASE WHEN use_weights THEN e.weight ELSE 1.0 END
                    / NULLIF(ow.total_w, 0.0)
                ) AS contrib
            FROM plexaridb._pdb_scope_edges() e
            JOIN _ppr_cur c ON c.nid = e.from_node
            JOIN (
                SELECT e2.from_node AS nid,
                       SUM(CASE WHEN use_weights THEN e2.weight ELSE 1.0 END) AS total_w
                FROM plexaridb._pdb_scope_edges() e2
                GROUP BY e2.from_node
            ) ow ON ow.nid = e.from_node
            GROUP BY e.to_node
        ) incoming ON incoming.nid = n.node_id;

        SELECT SUM(ABS(nx.score - COALESCE(cu.score, 0.0))) INTO delta
        FROM _ppr_next nx
        LEFT JOIN _ppr_cur cu ON cu.nid = nx.nid;

        TRUNCATE _ppr_cur;
        INSERT INTO _ppr_cur SELECT * FROM _ppr_next;

        IF delta < 1e-10 THEN
            EXIT;
        END IF;
    END LOOP;

    RETURN QUERY
    SELECT c.nid AS node_id, c.score AS pagerank_score
    FROM _ppr_cur c
    ORDER BY c.score DESC, c.nid
    LIMIT top_k;

    DROP TABLE IF EXISTS _ppr_cur;
    DROP TABLE IF EXISTS _ppr_next;
    DROP TABLE IF EXISTS _ppr_teleport;
END;
$$;

COMMENT ON FUNCTION pdb_pagerank_personalized(BIGINT[], FLOAT8[], FLOAT8, INTEGER, INTEGER, BOOLEAN) IS
'Personalized PageRank with configurable initial distribution.

Standard PageRank teleports uniformly to all nodes. Personalized PageRank
teleports to a specified set of source nodes, biasing the ranking toward
nodes reachable from those sources.

Parameters:
  source_nodes: Array of seed node IDs for teleportation (NULL = uniform/standard PageRank)
  source_weights: Optional weights for source nodes (NULL = uniform over sources)
  damping: Damping factor (default 0.85)
  max_iters: Maximum iterations (default 20)
  top_k: Number of top results (default 10)
  use_weights: Whether to use edge weights (default false)

Examples:
  -- Standard PageRank (no personalization)
  SELECT * FROM pdb_pagerank_personalized();

  -- Personalized from a single source
  SELECT * FROM pdb_pagerank_personalized(ARRAY[42]);

  -- Personalized with custom source weights
  SELECT * FROM pdb_pagerank_personalized(ARRAY[1, 2, 3], ARRAY[0.5, 0.3, 0.2]);

  -- Personalized + edge weights
  SELECT * FROM pdb_pagerank_personalized(ARRAY[42], NULL, 0.85, 20, 10, true);

Use Cases:
  - Topic-sensitive ranking: Seed with topic-representative nodes
  - Recommendation: Seed with user''s liked items → find related items
  - Influence propagation: How much influence does node X have?
  - Local community detection: Find cluster around source nodes
';

-- ============================================================================
-- WEIGHTED PAGERANK
-- ============================================================================
-- Weighted PageRank uses pdb_edges.weight column to bias rank propagation.
-- Each edge's contribution is proportional to its weight relative to the
-- total outgoing weight of the source node.
-- ============================================================================

-- Weighted PageRank: full computation using edge weights
CREATE OR REPLACE FUNCTION pdb_pagerank_weighted(
    damping FLOAT8 DEFAULT 0.85,
    max_iters INTEGER DEFAULT 20,
    top_k INTEGER DEFAULT 10,
    weight_property TEXT DEFAULT NULL
) RETURNS TABLE (node_id BIGINT, pagerank_score FLOAT8)
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    n_nodes BIGINT;
    iter INTEGER;
    delta FLOAT8;
BEGIN
    -- Count nodes
    SELECT COUNT(*) INTO n_nodes FROM plexaridb._pdb_scope_nodes();
    IF n_nodes = 0 THEN
        RETURN;
    END IF;

    -- Create temp tables for iterative computation
    CREATE TEMP TABLE IF NOT EXISTS _pr_cur (nid BIGINT PRIMARY KEY, score FLOAT8) ON COMMIT DROP;
    CREATE TEMP TABLE IF NOT EXISTS _pr_next (nid BIGINT PRIMARY KEY, score FLOAT8) ON COMMIT DROP;
    TRUNCATE _pr_cur;
    TRUNCATE _pr_next;

    -- Initialize uniform scores
    INSERT INTO _pr_cur (nid, score)
    SELECT n.node_id, 1.0 / n_nodes FROM plexaridb._pdb_scope_nodes() n;

    -- Iterative weighted PageRank
    FOR iter IN 1..max_iters LOOP
        TRUNCATE _pr_next;

        -- Compute new scores:
        -- PR(v) = (1-d)/N + d * SUM( PR(u) * w(u,v) / out_weight(u) )
        -- where out_weight(u) = sum of weights on all outgoing edges from u
        INSERT INTO _pr_next (nid, score)
        SELECT
            n.node_id,
            (1.0 - damping) / n_nodes
            + damping * COALESCE(incoming.contrib, 0.0)
        FROM plexaridb._pdb_scope_nodes() n
        LEFT JOIN (
            SELECT
                e.to_node AS nid,
                SUM(
                    c.score
                    * CASE WHEN weight_property IS NOT NULL
                           THEN COALESCE((e.properties->>weight_property)::float8, e.weight)
                           ELSE e.weight END
                    / NULLIF(ow.total_w, 0.0)
                ) AS contrib
            FROM plexaridb._pdb_scope_edges() e
            JOIN _pr_cur c ON c.nid = e.from_node
            JOIN (
                -- Precompute total outgoing weight per source node
                SELECT e2.from_node AS nid,
                       SUM(CASE WHEN weight_property IS NOT NULL
                                THEN COALESCE((e2.properties->>weight_property)::float8, e2.weight)
                                ELSE e2.weight END) AS total_w
                FROM plexaridb._pdb_scope_edges() e2
                GROUP BY e2.from_node
            ) ow ON ow.nid = e.from_node
            GROUP BY e.to_node
        ) incoming ON incoming.nid = n.node_id;

        -- Check convergence (L1 norm)
        SELECT SUM(ABS(nx.score - COALESCE(cu.score, 0.0))) INTO delta
        FROM _pr_next nx
        LEFT JOIN _pr_cur cu ON cu.nid = nx.nid;

        -- Swap: cur <- next
        TRUNCATE _pr_cur;
        INSERT INTO _pr_cur SELECT * FROM _pr_next;

        IF delta < 1e-10 THEN
            EXIT;
        END IF;
    END LOOP;

    -- Return results
    RETURN QUERY
    SELECT c.nid AS node_id, c.score AS pagerank_score
    FROM _pr_cur c
    ORDER BY c.score DESC, c.nid
    LIMIT top_k;

    -- Clean up
    DROP TABLE IF EXISTS _pr_cur;
    DROP TABLE IF EXISTS _pr_next;
END;
$$;

COMMENT ON FUNCTION pdb_pagerank_weighted(FLOAT8, INTEGER, INTEGER, TEXT) IS
'Compute weighted PageRank using edge weights from the weight column.

Each edge''s contribution is proportional to its weight relative to the
total outgoing weight of the source node.

Parameters:
  damping: Damping factor (default 0.85)
  max_iters: Maximum iterations (default 20)
  top_k: Number of top results to return (default 10)
  weight_property: Optional JSONB property key to use as weight instead of weight column

Examples:
  SELECT * FROM pdb_pagerank_weighted();
  SELECT * FROM pdb_pagerank_weighted(0.85, 30, 100);
  SELECT * FROM pdb_pagerank_weighted(0.85, 20, 10, ''importance'');
';

-- State table for weighted PageRank (separate from unweighted)
CREATE TABLE IF NOT EXISTS pdb_pagerank_weighted_state (
    node_id     BIGINT PRIMARY KEY,
    score       FLOAT8 NOT NULL DEFAULT 0.0
);

-- Initialize weighted PageRank state from full graph
CREATE OR REPLACE FUNCTION pdb_pagerank_weighted_init(
    damping FLOAT8 DEFAULT 0.85,
    max_iters INTEGER DEFAULT 20,
    weight_property TEXT DEFAULT NULL
) RETURNS TABLE (nodes INTEGER)
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    n_nodes INTEGER;
BEGIN
    TRUNCATE pdb_pagerank_weighted_state;

    INSERT INTO pdb_pagerank_weighted_state (node_id, score)
    SELECT pr.node_id, pr.pagerank_score
    FROM pdb_pagerank_weighted(damping, max_iters, 2147483647, weight_property) pr;

    -- Ensure all nodes have an entry
    INSERT INTO pdb_pagerank_weighted_state (node_id, score)
    SELECT n.node_id, 0.0
    FROM pdb_nodes n
    WHERE NOT EXISTS (SELECT 1 FROM pdb_pagerank_weighted_state s WHERE s.node_id = n.node_id)
    ON CONFLICT (node_id) DO NOTHING;

    SELECT COUNT(*) INTO n_nodes FROM pdb_pagerank_weighted_state;
    RETURN QUERY SELECT n_nodes;
END;
$$;

COMMENT ON FUNCTION pdb_pagerank_weighted_init(FLOAT8, INTEGER, TEXT) IS
'Initialize persistent weighted PageRank state from the full graph.

Examples:
  SELECT * FROM pdb_pagerank_weighted_init();
  SELECT * FROM pdb_pagerank_weighted_init(0.9, 50);
';

-- Incrementally update weighted PageRank after graph changes
CREATE OR REPLACE FUNCTION pdb_pagerank_weighted_update(
    affected_nodes BIGINT[],
    damping FLOAT8 DEFAULT 0.85,
    max_iters INTEGER DEFAULT 20,
    weight_property TEXT DEFAULT NULL
) RETURNS TABLE (nodes_recomputed INTEGER)
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    neighborhood BIGINT[];
    n_recomputed INTEGER;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pdb_pagerank_weighted_state LIMIT 1) THEN
        RAISE EXCEPTION 'Weighted PageRank state not initialized. Call pdb_pagerank_weighted_init() first.';
    END IF;

    -- Collect affected nodes + their 1-hop neighbors
    SELECT array_agg(DISTINCT nid) INTO neighborhood
    FROM (
        SELECT unnest(affected_nodes) AS nid
        UNION
        SELECT DISTINCT e.to_node FROM plexaridb._pdb_scope_edges() e WHERE e.from_node = ANY(affected_nodes::BIGINT[])
        UNION
        SELECT DISTINCT e.from_node FROM plexaridb._pdb_scope_edges() e WHERE e.to_node = ANY(affected_nodes::BIGINT[])
    ) sub
    WHERE EXISTS (SELECT 1 FROM plexaridb._pdb_scope_nodes() n WHERE n.node_id = sub.nid);

    IF neighborhood IS NULL OR array_length(neighborhood, 1) = 0 THEN
        RETURN QUERY SELECT 0;
        RETURN;
    END IF;

    -- Full recompute and update affected neighborhood
    WITH fresh AS (
        SELECT pr.node_id AS nid, pr.pagerank_score AS sc
        FROM pdb_pagerank_weighted(damping, max_iters, 2147483647, weight_property) pr
    )
    INSERT INTO pdb_pagerank_weighted_state (node_id, score)
    SELECT f.nid, f.sc FROM fresh f WHERE f.nid = ANY(neighborhood)
    ON CONFLICT (node_id) DO UPDATE SET score = EXCLUDED.score;

    INSERT INTO pdb_pagerank_weighted_state (node_id, score)
    SELECT unnest(neighborhood), 0.0
    ON CONFLICT (node_id) DO NOTHING;

    n_recomputed := array_length(neighborhood, 1);
    RETURN QUERY SELECT n_recomputed;
END;
$$;

COMMENT ON FUNCTION pdb_pagerank_weighted_update(BIGINT[], FLOAT8, INTEGER, TEXT) IS
'Incrementally update weighted PageRank scores after graph changes.

Parameters:
  affected_nodes: Node IDs that were added/modified/had edges changed
  damping, max_iters, weight_property: Same as pdb_pagerank_weighted

Examples:
  SELECT * FROM pdb_pagerank_weighted_update(ARRAY[1, 5, 10]);
';

-- Query weighted PageRank state
CREATE OR REPLACE FUNCTION pdb_pagerank_weighted_query(
    target_node_id BIGINT DEFAULT NULL
) RETURNS TABLE (node_id BIGINT, score FLOAT8)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF target_node_id IS NOT NULL THEN
        RETURN QUERY
            SELECT s.node_id, s.score
            FROM pdb_pagerank_weighted_state s
            WHERE s.node_id = target_node_id;
    ELSE
        RETURN QUERY
            SELECT s.node_id, s.score
            FROM pdb_pagerank_weighted_state s
            ORDER BY s.score DESC, s.node_id;
    END IF;
END;
$$;

COMMENT ON FUNCTION pdb_pagerank_weighted_query(BIGINT) IS
'Query the persistent weighted PageRank state.

Examples:
  SELECT * FROM pdb_pagerank_weighted_query();
  SELECT * FROM pdb_pagerank_weighted_query(42);
';

-- Clear weighted PageRank state
CREATE OR REPLACE FUNCTION pdb_pagerank_weighted_clear()
RETURNS VOID
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    TRUNCATE pdb_pagerank_weighted_state;
END;
$$;

COMMENT ON FUNCTION pdb_pagerank_weighted_clear() IS
'Clear the persistent weighted PageRank state table.';

-- ============================================================================
-- Incremental/Online Leiden
-- ============================================================================

CREATE INDEX IF NOT EXISTS idx_leiden_state_comm ON pdb_leiden_state(community_id);

-- ============================================================================
-- Property-based node embedding
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_property_embedding(
    included_properties TEXT[]
)
RETURNS TABLE(node_id BIGINT, dim1 DOUBLE PRECISION, dim2 DOUBLE PRECISION,
              dim3 DOUBLE PRECISION, dim4 DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_property_embedding'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_property_embedding(TEXT[]) IS '
Compute property-based node embeddings using only the specified property keys.
Each included property becomes one embedding dimension (up to 4 dimensions).
Numeric properties are used directly; text properties are hashed to a numeric value;
boolean properties map to 0/1.

Make embeddings using a set of included properties

Parameters:
  included_properties - TEXT array of property key names to use as embedding dimensions

Examples:
  SELECT * FROM pdb_property_embedding(ARRAY[''age'', ''salary'']);
  SELECT * FROM pdb_property_embedding(ARRAY[''name'', ''department'', ''level'', ''score'']);
';

-- ============================================================================
-- FastRP (fast random projection): graph embedding via sparse random
-- projections.  It needs no random walks, so it is far cheaper than
-- Node2Vec on large graphs.  Produces fixed-dimension vectors per node.
--
-- Algorithm (Chen et al. 2019, "Fast Graph Representation Learning"):
--   1. Generate sparse random initial vectors (very sparse: √3 scheme)
--   2. At each iteration, average neighbors' current embeddings
--   3. Concatenate (or weight-sum) vectors from each iteration level
--   4. L2-normalize final embeddings
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_fastrp(
    embedding_dim INTEGER DEFAULT 64,
    iterations INTEGER DEFAULT 3,
    normalization_strength FLOAT8 DEFAULT 0.0,
    use_weights BOOLEAN DEFAULT false,
    seed INTEGER DEFAULT 42
) RETURNS TABLE (node_id BIGINT, embedding FLOAT8[])
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    n_nodes BIGINT;
    iter INTEGER;
    dim_per_iter INTEGER;
BEGIN
    SELECT COUNT(*) INTO n_nodes FROM plexaridb._pdb_scope_nodes();
    IF n_nodes = 0 THEN
        RETURN;
    END IF;

    -- Dimension per iteration level (concatenated at end)
    dim_per_iter := embedding_dim / GREATEST(iterations, 1);
    IF dim_per_iter < 1 THEN
        dim_per_iter := 1;
    END IF;

    -- Temp tables for computation
    CREATE TEMP TABLE IF NOT EXISTS _frp_nodes (
        nid BIGINT PRIMARY KEY,
        ord INTEGER
    ) ON COMMIT DROP;
    CREATE TEMP TABLE IF NOT EXISTS _frp_cur (
        nid BIGINT PRIMARY KEY,
        vec FLOAT8[]
    ) ON COMMIT DROP;
    CREATE TEMP TABLE IF NOT EXISTS _frp_next (
        nid BIGINT PRIMARY KEY,
        vec FLOAT8[]
    ) ON COMMIT DROP;
    CREATE TEMP TABLE IF NOT EXISTS _frp_result (
        nid BIGINT PRIMARY KEY,
        vec FLOAT8[]
    ) ON COMMIT DROP;

    TRUNCATE _frp_nodes;
    TRUNCATE _frp_cur;
    TRUNCATE _frp_next;
    TRUNCATE _frp_result;

    -- Assign ordinal to each node (deterministic ordering)
    INSERT INTO _frp_nodes (nid, ord)
    SELECT n.node_id, ROW_NUMBER() OVER (ORDER BY n.node_id)
    FROM plexaridb._pdb_scope_nodes() n;

    -- Step 1: Generate sparse random initial vectors
    -- Using very sparse random projection: entry = {-1, 0, +1} with
    -- probabilities {1/6, 2/3, 1/6} (Achlioptas 2003, scaled by sqrt(3))
    -- Uses a seeded hash for reproducibility
    INSERT INTO _frp_cur (nid, vec)
    SELECT fn.nid,
           (SELECT array_agg(
               CASE
                   WHEN abs(hashint4(seed * 1000000 + fn.ord * 10000 + gs.i)) % 6 = 0 THEN  1.7320508  -- sqrt(3)
                   WHEN abs(hashint4(seed * 1000000 + fn.ord * 10000 + gs.i)) % 6 = 5 THEN -1.7320508
                   ELSE 0.0
               END
           ) FROM generate_series(1, dim_per_iter) gs(i))
    FROM _frp_nodes fn;

    -- Initialize result with iteration-0 embeddings
    INSERT INTO _frp_result (nid, vec)
    SELECT nid, vec FROM _frp_cur;

    -- Step 2: Iterative neighbor averaging
    FOR iter IN 1..iterations - 1 LOOP
        TRUNCATE _frp_next;

        -- Each node's new vector = normalized average of neighbors' current vectors
        -- Neighbors are gathered from both edge directions (undirected)
        INSERT INTO _frp_next (nid, vec)
        SELECT
            fn.nid,
            (SELECT array_agg(
                COALESCE(avg_vals.v, 0.0)
                ORDER BY avg_vals.i
            )
            FROM (
                SELECT gs.i,
                       AVG(nbr.vec_i * nbr.w) AS v
                FROM generate_series(1, dim_per_iter) gs(i)
                LEFT JOIN LATERAL (
                    -- All neighbors (both directions)
                    SELECT c.vec[gs.i] AS vec_i,
                           CASE WHEN use_weights THEN e.weight ELSE 1.0 END AS w
                    FROM plexaridb._pdb_scope_edges() e
                    JOIN _frp_cur c ON c.nid = e.from_node
                    WHERE e.to_node = fn.nid
                    UNION ALL
                    SELECT c.vec[gs.i] AS vec_i,
                           CASE WHEN use_weights THEN e.weight ELSE 1.0 END AS w
                    FROM plexaridb._pdb_scope_edges() e
                    JOIN _frp_cur c ON c.nid = e.to_node
                    WHERE e.from_node = fn.nid
                ) nbr ON true
                GROUP BY gs.i
            ) avg_vals)
        FROM _frp_nodes fn;

        -- Apply normalization strength (degree normalization)
        IF normalization_strength != 0.0 THEN
            UPDATE _frp_next nx SET vec = (
                SELECT array_agg(nx.vec[gs.i] / NULLIF(
                    POWER(GREATEST(deg_val, 1), normalization_strength), 0.0
                ) ORDER BY gs.i)
                FROM generate_series(1, dim_per_iter) gs(i)
                CROSS JOIN (
                    SELECT COUNT(*)::float8 AS deg_val
                    FROM (
                        SELECT 1 FROM plexaridb._pdb_scope_edges() e WHERE e.from_node = nx.nid
                        UNION ALL
                        SELECT 1 FROM plexaridb._pdb_scope_edges() e WHERE e.to_node = nx.nid
                    ) edges
                ) dg
            );
        END IF;

        -- Accumulate this iteration's embeddings into result (concatenate)
        UPDATE _frp_result r SET vec = r.vec || COALESCE(nx.vec,
            (SELECT array_agg(0.0) FROM generate_series(1, dim_per_iter)))
        FROM _frp_next nx
        WHERE nx.nid = r.nid;

        -- Also handle nodes not in _frp_next (isolated)
        UPDATE _frp_result r SET vec = r.vec ||
            (SELECT array_agg(0.0) FROM generate_series(1, dim_per_iter))
        WHERE NOT EXISTS (SELECT 1 FROM _frp_next nx WHERE nx.nid = r.nid);

        -- Swap cur <- next
        TRUNCATE _frp_cur;
        INSERT INTO _frp_cur SELECT * FROM _frp_next;
    END LOOP;

    -- Step 3: L2-normalize final embeddings
    RETURN QUERY
    SELECT r.nid AS node_id,
           (SELECT array_agg(r.vec[gs.i] / NULLIF(norm.l2, 0.0))
            FROM generate_series(1, array_length(r.vec, 1)) gs(i)) AS embedding
    FROM _frp_result r
    CROSS JOIN LATERAL (
        SELECT SQRT(SUM(v * v)) AS l2
        FROM unnest(r.vec) AS v
    ) norm
    ORDER BY r.nid;

    -- Clean up
    DROP TABLE IF EXISTS _frp_nodes;
    DROP TABLE IF EXISTS _frp_cur;
    DROP TABLE IF EXISTS _frp_next;
    DROP TABLE IF EXISTS _frp_result;
END;
$$;

COMMENT ON FUNCTION pdb_fastrp(INTEGER, INTEGER, FLOAT8, BOOLEAN, INTEGER) IS
'Fast Random Projection (FastRP) graph embeddings.

Produces fixed-dimension embedding vectors for each node using sparse random
projections of the adjacency matrix. Linear-time construction, unlike
Node2Vec''s random-walk sampling plus skip-gram training.

Algorithm: Generate sparse random initial vectors, iteratively average
neighbor embeddings, concatenate across iteration levels, L2-normalize.

Parameters:
  embedding_dim: Total embedding dimension (default 64)
  iterations: Number of propagation iterations (default 3)
  normalization_strength: Degree normalization power (0=none, default 0.0)
  use_weights: Use edge weights in averaging (default false)
  seed: Random seed for reproducibility (default 42)

Returns: Table (node_id, embedding FLOAT8[])

Examples:
  -- Default 64-dim embeddings
  SELECT * FROM pdb_fastrp();

  -- Higher-dimensional with more iterations
  SELECT * FROM pdb_fastrp(128, 4);

  -- With degree normalization and edge weights
  SELECT * FROM pdb_fastrp(64, 3, -0.5, true);

  -- Cosine similarity between two nodes
  WITH emb AS (SELECT * FROM pdb_fastrp(64, 3))
  SELECT
    a.node_id AS node_a, b.node_id AS node_b,
    (SELECT SUM(a.embedding[i] * b.embedding[i])
     FROM generate_series(1, array_length(a.embedding, 1)) i) AS cosine_sim
  FROM emb a, emb b
  WHERE a.node_id = 1 AND b.node_id = 2;

Use Cases:
  - Node classification (ML features)
  - Link prediction
  - Community detection via clustering embeddings
  - Similarity search (nearest neighbors in embedding space)
  - Visualization (reduce to 2D/3D)

References:
  - Chen et al. (2019): "Fast Graph Representation Learning with PyTorch Geometric"
  - Achlioptas (2003): "Database-friendly random projections"
';

-- ============================================================================
-- K-Means Clustering
-- ============================================================================
-- Lloyd's k-means algorithm on node vector embeddings (REAL[]).
-- Groups nodes into k clusters based on their embedding vectors.
-- Requires nodes to have an embedding in pdb_node_embeddings (via pdb_fastrp, Node2Vec, etc).
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_kmeans(
    p_k INTEGER DEFAULT 5,
    p_max_iterations INTEGER DEFAULT 50,
    p_seed INTEGER DEFAULT 42,
    p_label_filter TEXT DEFAULT NULL
)
RETURNS TABLE(node_id BIGINT, cluster_id INTEGER, distance FLOAT8)
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    n_dims INTEGER;
    n_nodes BIGINT;
    iter INTEGER;
    changed BIGINT;
BEGIN
    -- Get embedding dimension from first node
    SELECT array_length(ne.embedding, 1) INTO n_dims
    FROM pdb_nodes n
    JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
    WHERE array_length(ne.embedding, 1) > 0
      AND (p_label_filter IS NULL OR p_label_filter = ANY(n.node_labels))
    LIMIT 1;

    IF n_dims IS NULL THEN
        RAISE EXCEPTION 'No nodes with vector embeddings found. Run pdb_fastrp() or similar first.';
    END IF;

    -- Create temp tables
    CREATE TEMP TABLE IF NOT EXISTS _km_points (
        nid BIGINT PRIMARY KEY,
        embedding REAL[]
    ) ON COMMIT DROP;

    CREATE TEMP TABLE IF NOT EXISTS _km_assignments (
        nid BIGINT PRIMARY KEY,
        cid INTEGER NOT NULL,
        dist FLOAT8
    ) ON COMMIT DROP;

    CREATE TEMP TABLE IF NOT EXISTS _km_centroids (
        cid INTEGER PRIMARY KEY,
        centroid REAL[]
    ) ON COMMIT DROP;

    TRUNCATE _km_points;
    TRUNCATE _km_assignments;
    TRUNCATE _km_centroids;

    -- Load points
    INSERT INTO _km_points (nid, embedding)
    SELECT n.node_id, ne.embedding
    FROM pdb_nodes n
    JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
    WHERE array_length(ne.embedding, 1) = n_dims
      AND (p_label_filter IS NULL OR p_label_filter = ANY(n.node_labels));

    SELECT COUNT(*) INTO n_nodes FROM _km_points;

    IF n_nodes < p_k THEN
        RAISE EXCEPTION 'Not enough nodes (%) for k=% clusters', n_nodes, p_k;
    END IF;

    -- Initialize centroids using k random points (deterministic via seed)
    INSERT INTO _km_centroids (cid, centroid)
    SELECT row_number() OVER () AS cid, p.embedding
    FROM _km_points p
    ORDER BY hashint4((p.nid + p_seed)::integer)
    LIMIT p_k;

    -- Lloyd's iteration
    FOR iter IN 1..p_max_iterations LOOP
        -- Assign each point to nearest centroid (Euclidean distance)
        TRUNCATE _km_assignments;
        INSERT INTO _km_assignments (nid, cid, dist)
        SELECT DISTINCT ON (p.nid)
            p.nid,
            c.cid,
            SQRT((
                SELECT SUM((p.embedding[gs] - c.centroid[gs])^2)
                FROM generate_series(1, n_dims) gs
            )) AS dist
        FROM _km_points p
        CROSS JOIN _km_centroids c
        ORDER BY p.nid, dist;

        -- Recompute centroids as mean of assigned points
        CREATE TEMP TABLE _km_new_centroids ON COMMIT DROP AS
        SELECT
            a.cid,
            (SELECT array_agg(avg_val::real ORDER BY dim)
             FROM (
                SELECT gs.dim, AVG(p.embedding[gs.dim]) AS avg_val
                FROM _km_assignments a2
                JOIN _km_points p ON p.nid = a2.nid
                CROSS JOIN generate_series(1, n_dims) gs(dim)
                WHERE a2.cid = a.cid
                GROUP BY gs.dim
             ) sub
            ) AS centroid
        FROM (SELECT DISTINCT cid FROM _km_assignments) a;

        -- Check convergence: count how many centroids changed
        SELECT COUNT(*) INTO changed
        FROM _km_centroids old
        JOIN _km_new_centroids new ON old.cid = new.cid
        WHERE old.centroid != new.centroid;

        -- Update centroids
        TRUNCATE _km_centroids;
        INSERT INTO _km_centroids SELECT * FROM _km_new_centroids;
        DROP TABLE _km_new_centroids;

        IF changed = 0 THEN
            EXIT;  -- Converged
        END IF;
    END LOOP;

    -- Final assignment with distances
    RETURN QUERY
    SELECT a.nid AS node_id, a.cid AS cluster_id, a.dist AS distance
    FROM _km_assignments a
    ORDER BY a.cid, a.dist;

    DROP TABLE IF EXISTS _km_points;
    DROP TABLE IF EXISTS _km_assignments;
    DROP TABLE IF EXISTS _km_centroids;
END;
$$;

COMMENT ON FUNCTION pdb_kmeans(INTEGER, INTEGER, INTEGER, TEXT) IS
'K-means clustering on node vector embeddings.

Groups nodes into k clusters using Lloyd''s algorithm on their
embeddings in pdb_node_embeddings. Nodes must have embeddings set (via
pdb_fastrp, refresh_embeddings, or external embedding).

Parameters:
  p_k              — number of clusters (default 5)
  p_max_iterations — maximum iterations (default 50)
  p_seed           — random seed for centroid initialization (default 42)
  p_label_filter   — optional node label filter (default NULL = all nodes)

Returns:
  node_id    — the node
  cluster_id — assigned cluster (1..k)
  distance   — Euclidean distance to cluster centroid

Examples:
  -- Cluster all embedded nodes into 5 groups
  SELECT * FROM pdb_kmeans(5);

  -- Cluster only Person nodes into 3 groups
  SELECT * FROM pdb_kmeans(3, 50, 42, ''Person'');

  -- Cluster with FastRP embeddings
  SELECT node_id, embedding INTO TEMP fastrp FROM pdb_fastrp(64, 3);
  INSERT INTO pdb_node_embeddings (nid, embedding) SELECT node_id, embedding FROM fastrp
    ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;
  SELECT * FROM pdb_kmeans(10);
';
