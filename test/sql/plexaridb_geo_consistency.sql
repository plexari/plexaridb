-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- plexaridb_geo_consistency.sql
-- Verifies: Geo function consistency
--
-- Covers:
--   1. geo.intersects() edge-crossing detection (not only vertex containment)
--   2. Coordinate system validation in polygon functions
--   3. withinBBox antimeridian handling for WGS-84

-- Setup.  CREATE EXTENSION IF NOT EXISTS is safe to repeat; a regress
-- test never drops the extension.
CREATE EXTENSION IF NOT EXISTS plexaridb;

-- ============================================================
-- 1. geo.intersects - Edge crossing (cross-shaped polygons)
-- Two rectangles forming a cross: no vertices inside each other,
-- but edges cross, so they intersect: a vertex-only test misses this.
-- ============================================================
SELECT pdb_cypher('
  WITH point({x: 0.0, y: 2.0}) AS h1, point({x: 10.0, y: 2.0}) AS h2,
       point({x: 10.0, y: 4.0}) AS h3, point({x: 0.0, y: 4.0}) AS h4,
       point({x: 4.0, y: 0.0}) AS v1, point({x: 6.0, y: 0.0}) AS v2,
       point({x: 6.0, y: 6.0}) AS v3, point({x: 4.0, y: 6.0}) AS v4
  RETURN geo.intersects([h1, h2, h3, h4], [v1, v2, v3, v4]) AS crosses
');

-- ============================================================
-- 2. geo.intersects - Non-overlapping (still false)
-- ============================================================
SELECT pdb_cypher('
  WITH point({x: 0.0, y: 0.0}) AS a1, point({x: 1.0, y: 0.0}) AS a2,
       point({x: 1.0, y: 1.0}) AS a3, point({x: 0.0, y: 1.0}) AS a4,
       point({x: 5.0, y: 5.0}) AS b1, point({x: 6.0, y: 5.0}) AS b2,
       point({x: 6.0, y: 6.0}) AS b3, point({x: 5.0, y: 6.0}) AS b4
  RETURN geo.intersects([a1, a2, a3, a4], [b1, b2, b3, b4]) AS apart
');

-- ============================================================
-- 3. geo.intersects - WGS-84 overlapping rectangles
-- ============================================================
SELECT pdb_cypher('
  WITH point({latitude: 35.0, longitude: -80.0}) AS e1,
       point({latitude: 35.0, longitude: -70.0}) AS e2,
       point({latitude: 45.0, longitude: -70.0}) AS e3,
       point({latitude: 45.0, longitude: -80.0}) AS e4,
       point({latitude: 38.0, longitude: -85.0}) AS w1,
       point({latitude: 38.0, longitude: -65.0}) AS w2,
       point({latitude: 42.0, longitude: -65.0}) AS w3,
       point({latitude: 42.0, longitude: -85.0}) AS w4
  RETURN geo.intersects([e1, e2, e3, e4], [w1, w2, w3, w4]) AS wgs_overlap
');

-- ============================================================
-- 4. geo.contains - Cartesian point inside polygon
-- ============================================================
SELECT pdb_cypher('
  WITH point({x: 0.0, y: 0.0}) AS p1, point({x: 10.0, y: 0.0}) AS p2,
       point({x: 10.0, y: 10.0}) AS p3, point({x: 0.0, y: 10.0}) AS p4,
       point({x: 5.0, y: 5.0}) AS pt
  RETURN geo.contains([p1, p2, p3, p4], pt) AS inside
');

-- ============================================================
-- 5. withinBBox - Normal case
-- ============================================================
SELECT pdb_cypher('
  RETURN point.withinBBox(
    point({latitude: 40.0, longitude: -74.0}),
    point({latitude: 35.0, longitude: -80.0}),
    point({latitude: 45.0, longitude: -70.0})
  ) AS in_box
');

-- ============================================================
-- 6. withinBBox - Antimeridian crossing (170E to 170W)
-- A point at 175E should be inside a bbox spanning the dateline
-- ============================================================
SELECT pdb_cypher('
  RETURN point.withinBBox(
    point({latitude: 0.0, longitude: 175.0}),
    point({latitude: -10.0, longitude: 170.0}),
    point({latitude: 10.0, longitude: -170.0})
  ) AS across_dateline
');

-- ============================================================
-- 7. withinBBox - Point NOT in antimeridian bbox
-- Greenwich (lon=0) should NOT be inside 170E-170W bbox
-- ============================================================
SELECT pdb_cypher('
  RETURN point.withinBBox(
    point({latitude: 0.0, longitude: 0.0}),
    point({latitude: -10.0, longitude: 170.0}),
    point({latitude: 10.0, longitude: -170.0})
  ) AS not_across
');

-- ============================================================
-- 8. geo.intersects - Shared edge (touching polygons)
-- ============================================================
SELECT pdb_cypher('
  WITH point({x: 0.0, y: 0.0}) AS a1, point({x: 1.0, y: 0.0}) AS a2,
       point({x: 1.0, y: 1.0}) AS a3, point({x: 0.0, y: 1.0}) AS a4,
       point({x: 1.0, y: 0.0}) AS b1, point({x: 2.0, y: 0.0}) AS b2,
       point({x: 2.0, y: 1.0}) AS b3, point({x: 1.0, y: 1.0}) AS b4
  RETURN geo.intersects([a1, a2, a3, a4], [b1, b2, b3, b4]) AS touching
');

-- ============================================================
-- 9. geo.intersects - One polygon completely inside another
-- ============================================================
SELECT pdb_cypher('
  WITH point({x: 0.0, y: 0.0}) AS a1, point({x: 10.0, y: 0.0}) AS a2,
       point({x: 10.0, y: 10.0}) AS a3, point({x: 0.0, y: 10.0}) AS a4,
       point({x: 3.0, y: 3.0}) AS b1, point({x: 7.0, y: 3.0}) AS b2,
       point({x: 7.0, y: 7.0}) AS b3, point({x: 3.0, y: 7.0}) AS b4
  RETURN geo.intersects([a1, a2, a3, a4], [b1, b2, b3, b4]) AS contained
');

-- ============================================================
-- 10. geo.intersects - Overlapping triangles via edge crossing
-- ============================================================
SELECT pdb_cypher('
  WITH point({x: 0.0, y: 0.0}) AS a1, point({x: 4.0, y: 0.0}) AS a2,
       point({x: 0.0, y: 4.0}) AS a3,
       point({x: 1.0, y: 1.0}) AS b1, point({x: 5.0, y: 1.0}) AS b2,
       point({x: 1.0, y: 5.0}) AS b3
  RETURN geo.intersects([a1, a2, a3], [b1, b2, b3]) AS tri_overlap
');

-- Cleanup.  The test leaves the extension installed: a regress test never
-- drops it.
