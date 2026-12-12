-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Test Cypher aggregate functions: percentileCont, percentileDisc, stDev, stDevP
-- Uses unique label AggStat1750 to avoid conflicts with other tests

-- Load extension
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- ==============================================================================
-- Setup: Create test data with known values [10, 20, 30, 40, 50]
-- ==============================================================================

SELECT pdb_cypher('CREATE (n:AggStat1750 {val: 10, grp: ''A''})');
SELECT pdb_cypher('CREATE (n:AggStat1750 {val: 20, grp: ''A''})');
SELECT pdb_cypher('CREATE (n:AggStat1750 {val: 30, grp: ''A''})');
SELECT pdb_cypher('CREATE (n:AggStat1750 {val: 40, grp: ''B''})');
SELECT pdb_cypher('CREATE (n:AggStat1750 {val: 50, grp: ''B''})');

-- ==============================================================================
-- stDev: sample standard deviation (N-1 denominator)
-- ==============================================================================

-- stDev([10,20,30,40,50]) = sqrt(250) ≈ 15.8114
SELECT round((pdb_cypher('MATCH (n:AggStat1750) RETURN stDev(n.val) AS sd')::jsonb->>'sd')::numeric, 4) AS stdev_all;

-- ==============================================================================
-- stDevP: population standard deviation (N denominator)
-- ==============================================================================

-- stDevP([10,20,30,40,50]) = sqrt(200) ≈ 14.1421
SELECT round((pdb_cypher('MATCH (n:AggStat1750) RETURN stDevP(n.val) AS sdp')::jsonb->>'sdp')::numeric, 4) AS stdevp_all;

-- ==============================================================================
-- percentileCont: continuous percentile (interpolated)
-- ==============================================================================

-- Median (0.5) of [10,20,30,40,50] = 30
SELECT (pdb_cypher('MATCH (n:AggStat1750) RETURN percentileCont(n.val, 0.5) AS p50')::jsonb->>'p50')::numeric AS pct_cont_50;

-- 25th percentile = 20
SELECT (pdb_cypher('MATCH (n:AggStat1750) RETURN percentileCont(n.val, 0.25) AS p25')::jsonb->>'p25')::numeric AS pct_cont_25;

-- 75th percentile = 40
SELECT (pdb_cypher('MATCH (n:AggStat1750) RETURN percentileCont(n.val, 0.75) AS p75')::jsonb->>'p75')::numeric AS pct_cont_75;

-- 0th percentile = min = 10
SELECT (pdb_cypher('MATCH (n:AggStat1750) RETURN percentileCont(n.val, 0.0) AS p0')::jsonb->>'p0')::numeric AS pct_cont_0;

-- 100th percentile = max = 50
SELECT (pdb_cypher('MATCH (n:AggStat1750) RETURN percentileCont(n.val, 1.0) AS p100')::jsonb->>'p100')::numeric AS pct_cont_100;

-- ==============================================================================
-- percentileDisc: discrete percentile (nearest value)
-- ==============================================================================

-- Discrete median of [10,20,30,40,50] = 30
SELECT (pdb_cypher('MATCH (n:AggStat1750) RETURN percentileDisc(n.val, 0.5) AS p50')::jsonb->>'p50')::numeric AS pct_disc_50;

-- 0th percentile = 10
SELECT (pdb_cypher('MATCH (n:AggStat1750) RETURN percentileDisc(n.val, 0.0) AS p0')::jsonb->>'p0')::numeric AS pct_disc_0;

-- 100th percentile = 50
SELECT (pdb_cypher('MATCH (n:AggStat1750) RETURN percentileDisc(n.val, 1.0) AS p100')::jsonb->>'p100')::numeric AS pct_disc_100;

-- ==============================================================================
-- GROUP BY: aggregates work with grouping
-- ==============================================================================

-- stDev per group: A=[10,20,30], B=[40,50]
SELECT pdb_cypher('MATCH (n:AggStat1750) RETURN n.grp AS grp, stDev(n.val) AS sd ORDER BY grp');

-- percentileCont per group
SELECT pdb_cypher('MATCH (n:AggStat1750) RETURN n.grp AS grp, percentileCont(n.val, 0.5) AS median ORDER BY grp');

-- ==============================================================================
-- Cleanup
-- ==============================================================================

SELECT pdb_cypher('MATCH (n:AggStat1750) DETACH DELETE n');
