-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- plexaridb_geospatial.sql
-- Verifies: Advanced geospatial data types and functions
--
-- Functions tested:
--   point({latitude, longitude}) - WGS-84 with SRID 4326
--   point({x, y}) - Cartesian with SRID 7203
--   distance(p1, p2) - Haversine (WGS-84) or Euclidean (Cartesian)
--   point.withinBBox(point, lowerLeft, upperRight) - bounding box check
--   point.withinDistance(point, center, maxDist) - radius check
--   bearing(p1, p2) - initial compass bearing in degrees

-- Setup
CREATE EXTENSION IF NOT EXISTS plexaridb;

-- Create test data: cities as graph nodes
SELECT pdb_create_node(97001, 'City', '{"name": "New York", "lat": 40.7128, "lon": -74.0060}'::jsonb);
SELECT pdb_create_node(97002, 'City', '{"name": "Los Angeles", "lat": 34.0522, "lon": -118.2437}'::jsonb);
SELECT pdb_create_node(97003, 'City', '{"name": "Chicago", "lat": 41.8781, "lon": -87.6298}'::jsonb);
SELECT pdb_create_node(97004, 'City', '{"name": "London", "lat": 51.5074, "lon": -0.1278}'::jsonb);
SELECT pdb_create_node(97005, 'City', '{"name": "Tokyo", "lat": 35.6762, "lon": 139.6503}'::jsonb);

SELECT pdb_create_edge(97001, 97002, 'FLIGHT', '{"miles": 2451}'::jsonb);
SELECT pdb_create_edge(97001, 97003, 'FLIGHT', '{"miles": 790}'::jsonb);
SELECT pdb_create_edge(97001, 97004, 'FLIGHT', '{"miles": 3459}'::jsonb);
SELECT pdb_create_edge(97004, 97005, 'FLIGHT', '{"miles": 5974}'::jsonb);

-- ============================================================
-- 1. point() with latitude/longitude returns WGS-84 with srid
-- ============================================================
SELECT pdb_cypher('
  RETURN point({latitude: 40.7128, longitude: -74.0060}) AS p
');

-- ============================================================
-- 2. point() with x/y returns Cartesian with srid 7203
-- ============================================================
SELECT pdb_cypher('
  RETURN point({x: 3.0, y: 4.0}) AS p
');

-- ============================================================
-- 3. point() refuses a srid Cypher does not have
-- ============================================================
SELECT pdb_cypher('
  RETURN point({x: 10.0, y: 20.0, srid: 9999}) AS p
');

-- ============================================================
-- 4. point() with null returns null
-- ============================================================
SELECT pdb_cypher('
  RETURN point(null) AS p
');

-- ============================================================
-- 5. distance() WGS-84 (NYC to LA ~3936km)
-- ============================================================
SELECT pdb_cypher('
  WITH point({latitude: 40.7128, longitude: -74.0060}) AS nyc,
       point({latitude: 34.0522, longitude: -118.2437}) AS la
  RETURN distance(nyc, la) > 3900000 AND distance(nyc, la) < 3970000 AS ok
');

-- ============================================================
-- 6. distance() Cartesian (3-4-5 triangle)
-- ============================================================
SELECT pdb_cypher('
  RETURN distance(point({x: 0.0, y: 0.0}), point({x: 3.0, y: 4.0})) AS d
');

-- ============================================================
-- 7. distance() with null returns null
-- ============================================================
SELECT pdb_cypher('
  RETURN distance(null, point({x: 1.0, y: 1.0})) AS d
');

-- ============================================================
-- 8. distance() zero distance (same point)
-- ============================================================
SELECT pdb_cypher('
  WITH point({latitude: 51.5074, longitude: -0.1278}) AS p
  RETURN distance(p, p) AS d
');

-- ============================================================
-- 9. point.withinBBox - point inside box
-- ============================================================
SELECT pdb_cypher('
  WITH point({latitude: 40.758, longitude: -73.9855}) AS ts,
       point({latitude: 40.6, longitude: -74.1}) AS ll,
       point({latitude: 40.8, longitude: -73.9}) AS ur
  RETURN point.withinBBox(ts, ll, ur) AS inside
');

-- ============================================================
-- 10. point.withinBBox - point outside box
-- ============================================================
SELECT pdb_cypher('
  WITH point({latitude: 34.0522, longitude: -118.2437}) AS la,
       point({latitude: 40.6, longitude: -74.1}) AS ll,
       point({latitude: 40.8, longitude: -73.9}) AS ur
  RETURN point.withinBBox(la, ll, ur) AS inside
');

-- ============================================================
-- 11. point.withinBBox - Cartesian coordinates
-- ============================================================
SELECT pdb_cypher('
  WITH point({x: 5.0, y: 5.0}) AS p,
       point({x: 0.0, y: 0.0}) AS ll,
       point({x: 10.0, y: 10.0}) AS ur
  RETURN point.withinBBox(p, ll, ur) AS inside
');

-- ============================================================
-- 12. point.withinDistance - within radius
-- ============================================================
SELECT pdb_cypher('
  WITH point({latitude: 40.7128, longitude: -74.0060}) AS nyc,
       point({latitude: 40.758, longitude: -73.9855}) AS ts
  RETURN point.withinDistance(ts, nyc, 10000) AS within10km
');

-- ============================================================
-- 13. point.withinDistance - outside radius
-- ============================================================
SELECT pdb_cypher('
  WITH point({latitude: 40.7128, longitude: -74.0060}) AS nyc,
       point({latitude: 34.0522, longitude: -118.2437}) AS la
  RETURN point.withinDistance(la, nyc, 100000) AS within100km
');

-- ============================================================
-- 14. point.withinDistance - Cartesian
-- ============================================================
SELECT pdb_cypher('
  WITH point({x: 3.0, y: 4.0}) AS p,
       point({x: 0.0, y: 0.0}) AS origin
  RETURN point.withinDistance(p, origin, 5.0) AS within5,
         point.withinDistance(p, origin, 4.9) AS within4_9
');

-- ============================================================
-- 15. bearing() NYC to LA (westward ~274 degrees)
-- ============================================================
SELECT pdb_cypher('
  WITH point({latitude: 40.7128, longitude: -74.0060}) AS nyc,
       point({latitude: 34.0522, longitude: -118.2437}) AS la
  RETURN bearing(nyc, la) > 270 AND bearing(nyc, la) < 280 AS westward
');

-- ============================================================
-- 16. bearing() with null returns null
-- ============================================================
SELECT pdb_cypher('
  RETURN bearing(null, point({latitude: 0.0, longitude: 0.0})) AS b
');

-- ============================================================
-- 17. Graph query: find cities within 5000km of NYC
-- ============================================================
SELECT pdb_cypher('
  MATCH (c:City)
  WITH c, point({latitude: c.lat, longitude: c.lon}) AS loc,
       point({latitude: 40.7128, longitude: -74.0060}) AS nyc
  WHERE point.withinDistance(loc, nyc, 5000000)
  RETURN c.name AS city ORDER BY city
');

-- ============================================================
-- 18. Graph query: distance between connected cities
-- ============================================================
SELECT pdb_cypher('
  MATCH (a:City)-[:FLIGHT]->(b:City)
  WITH a, b,
       distance(point({latitude: a.lat, longitude: a.lon}),
                point({latitude: b.lat, longitude: b.lon})) AS dist_m
  RETURN a.name AS from_city, b.name AS to_city,
         dist_m > 0 AS has_distance
  ORDER BY from_city, to_city
');

-- ============================================================
-- 19. bearing() due north (0 degrees)
-- ============================================================
SELECT pdb_cypher('
  WITH point({latitude: 0.0, longitude: 0.0}) AS equator,
       point({latitude: 90.0, longitude: 0.0}) AS pole
  RETURN bearing(equator, pole) AS north_bearing
');

-- ============================================================
-- 20. point.withinBBox with null returns null
-- ============================================================
SELECT pdb_cypher('
  RETURN point.withinBBox(null, point({x: 0.0, y: 0.0}), point({x: 1.0, y: 1.0})) AS r
');

-- Cypher point() with latitude/longitude
SELECT pdb_cypher('RETURN point({latitude: 40.7128, longitude: -74.0060}) AS p');
SELECT pdb_cypher('RETURN point({x: 3.0, y: 4.0}) AS p');

-- distance() function
SELECT pdb_cypher('RETURN distance(point({x: 0.0, y: 0.0}), point({x: 3.0, y: 4.0})) AS d');

-- point with SRID
SELECT pdb_cypher('RETURN point({x: 10.0, y: 20.0, srid: 7203}) AS p');

-- point(null) returns null
SELECT pdb_cypher('RETURN point(null) AS p');

-- toGeoJSON / fromGeoJSON roundtrip
SELECT pdb_cypher('RETURN toGeoJSON(point({latitude: 40.7128, longitude: -74.006})) AS g');
SELECT pdb_cypher('RETURN fromGeoJSON({type: "Point", coordinates: [-74.006, 40.7128]}) AS p');
SELECT pdb_cypher('RETURN toGeoJSON(null) AS g');
SELECT pdb_cypher('RETURN fromGeoJSON(null) AS p');

-- roundtrip through toGeoJSON then fromGeoJSON
SELECT pdb_cypher('
  WITH point({latitude: 51.5074, longitude: -0.1278}) AS p
  RETURN fromGeoJSON(toGeoJSON(p)) AS rt
');

-- geo.contains polygon test
SELECT pdb_cypher('
  WITH point({x: 0.0, y: 0.0}) AS p1,
       point({x: 10.0, y: 0.0}) AS p2,
       point({x: 5.0, y: 10.0}) AS p3,
       point({x: 5.0, y: 3.0}) AS pt
  RETURN geo.contains([p1, p2, p3], pt) AS r
');

-- set_location and radius search
INSERT INTO pdb_nodes(node_id, node_type, properties) VALUES
    (86001, 'GeoRadTest', '{"name": "NYC"}'),
    (86002, 'GeoRadTest', '{"name": "LA"}'),
    (86003, 'GeoRadTest', '{"name": "Chicago"}');
SELECT pdb_set_location(86001, 40.7128, -74.006);
SELECT pdb_set_location(86002, 34.0522, -118.2437);
SELECT pdb_set_location(86003, 41.8781, -87.6298);

SELECT count(*) AS within_1500km FROM pdb_nodes_within_radius(40.7128, -74.006, 1500, 'GeoRadTest');
SELECT count(*) AS within_100km FROM pdb_nodes_within_radius(40.7128, -74.006, 100, 'GeoRadTest');

DELETE FROM pdb_nodes WHERE node_type = 'GeoRadTest';

-- ====================================================================
-- Geospatial index pushdown — bounding-box pre-filter
-- distance() < N, point.withinDistance(), point.withinBBox(), reversed args.
-- ====================================================================

-- Setup: Geo423 city nodes with lat and lon properties.
SELECT pdb_create_node(42301, 'Geo423', '{"name": "New York", "lat": 40.7128, "lon": -74.0060}'::jsonb);
SELECT pdb_create_node(42302, 'Geo423', '{"name": "Los Angeles", "lat": 34.0522, "lon": -118.2437}'::jsonb);
SELECT pdb_create_node(42303, 'Geo423', '{"name": "London", "lat": 51.5074, "lon": -0.1278}'::jsonb);
SELECT pdb_create_node(42304, 'Geo423', '{"name": "Tokyo", "lat": 35.6762, "lon": 139.6503}'::jsonb);
SELECT pdb_create_node(42305, 'Geo423', '{"name": "Paris", "lat": 48.8566, "lon": 2.3522}'::jsonb);

-- distance(var, const) < N
SELECT pdb_cypher('
    MATCH (c:Geo423)
    WHERE distance(point({latitude: c.lat, longitude: c.lon}),
                   point({latitude: 40.7128, longitude: -74.0060})) < 1000
    RETURN c.name ORDER BY c.name
');

-- point.withinBBox — European cities
SELECT pdb_cypher('
    MATCH (c:Geo423)
    WHERE point.withinBBox(
        point({latitude: c.lat, longitude: c.lon}),
        point({latitude: 35.0, longitude: -15.0}),
        point({latitude: 60.0, longitude: 45.0}))
    RETURN c.name ORDER BY c.name
');

-- point.withinDistance
SELECT pdb_cypher('
    MATCH (c:Geo423)
    WHERE point.withinDistance(
        point({latitude: c.lat, longitude: c.lon}),
        point({latitude: 40.7128, longitude: -74.0060}), 1000)
    RETURN c.name ORDER BY c.name
');

-- Cleanup of the Geo423 nodes.
DELETE FROM pdb_nodes WHERE node_id BETWEEN 42301 AND 42305;

-- Cleanup

-- ==============================================================================
-- 3D points keep z (Cartesian) and height (WGS-84).
-- Cartesian 3D uses SRID 9157, WGS-84 3D uses SRID 4979.
-- ==============================================================================
SELECT pdb_cypher('RETURN point({x:1, y:2, z:3}) AS p');
SELECT pdb_cypher('RETURN point({longitude:13.4, latitude:52.5, height:100}) AS p');

-- toString(point) gives Neo4j's text: x, y and z in every reference system,
-- each coordinate in full as a float, and the system's name.
SELECT pdb_cypher('RETURN toString(point({x:1, y:2})) AS s');
SELECT pdb_cypher('RETURN toString(point({x:1, y:2, z:3})) AS s');
SELECT pdb_cypher('RETURN toString(point({longitude:13.4, latitude:52.5})) AS s');
SELECT pdb_cypher('RETURN toString(point({longitude:13.4, latitude:52.5, height:100})) AS s');
SELECT pdb_cypher('RETURN toString(point({longitude: 13.4049540123, latitude: 52.5200065999})) AS s');
SELECT pdb_cypher('RETURN toString(point({x: 123456789.125, y: 1.5e-7})) AS s');
SELECT pdb_cypher('RETURN toStringOrNull(point({x: 1, y: 2})) AS s, toStringList([point({x: 0.1, y: 1e20, z: 3})]) AS l');

-- ==============================================================================
-- crs and srid name the coordinate reference system, as in Neo4j.  Each
-- expected text is Neo4j 5.26's toString of the same point, and "error"
-- stands where Neo4j refuses it.
-- ==============================================================================
CREATE FUNCTION public.point_answer(p_map text) RETURNS text LANGUAGE plpgsql AS $f$
DECLARE
    r jsonb;
BEGIN
    SELECT c INTO r FROM plexaridb.pdb_cypher(
        'WITH point({' || p_map || '}) AS p RETURN toString(p) AS s, p.srid AS i, p.crs AS c') c;
    RETURN coalesce(r->>'s', 'null') || coalesce(' ' || (r->>'i') || ' ' || (r->>'c'), '');
EXCEPTION WHEN invalid_parameter_value THEN
    RETURN 'error';
END
$f$;
CREATE TEMP TABLE point_cases (map text, neo4j text);
INSERT INTO point_cases VALUES
    ($$x: 1, y: 2$$, $$point({x: 1.0, y: 2.0, crs: 'cartesian'}) 7203 cartesian$$),
    ($$x: 1, y: 2, crs: 'cartesian'$$, $$point({x: 1.0, y: 2.0, crs: 'cartesian'}) 7203 cartesian$$),
    ($$x: 1, y: 2, crs: 'cartesian-3d'$$, $$error$$),
    ($$x: 1, y: 2, crs: 'wgs-84'$$, $$point({x: 1.0, y: 2.0, crs: 'wgs-84'}) 4326 wgs-84$$),
    ($$x: 1, y: 2, crs: 'wgs-84-3d'$$, $$error$$),
    ($$x: 1, y: 2, srid: 7203$$, $$point({x: 1.0, y: 2.0, crs: 'cartesian'}) 7203 cartesian$$),
    ($$x: 1, y: 2, srid: 9157$$, $$error$$),
    ($$x: 1, y: 2, srid: 4326$$, $$point({x: 1.0, y: 2.0, crs: 'wgs-84'}) 4326 wgs-84$$),
    ($$x: 1, y: 2, srid: 4979$$, $$error$$),
    ($$x: 1, y: 2, z: 3$$, $$point({x: 1.0, y: 2.0, z: 3.0, crs: 'cartesian-3d'}) 9157 cartesian-3d$$),
    ($$x: 1, y: 2, z: 3, crs: 'cartesian'$$, $$error$$),
    ($$x: 1, y: 2, z: 3, crs: 'cartesian-3d'$$, $$point({x: 1.0, y: 2.0, z: 3.0, crs: 'cartesian-3d'}) 9157 cartesian-3d$$),
    ($$x: 1, y: 2, z: 3, crs: 'wgs-84'$$, $$error$$),
    ($$x: 1, y: 2, z: 3, crs: 'wgs-84-3d'$$, $$point({x: 1.0, y: 2.0, z: 3.0, crs: 'wgs-84-3d'}) 4979 wgs-84-3d$$),
    ($$x: 1, y: 2, z: 3, srid: 7203$$, $$error$$),
    ($$x: 1, y: 2, z: 3, srid: 9157$$, $$point({x: 1.0, y: 2.0, z: 3.0, crs: 'cartesian-3d'}) 9157 cartesian-3d$$),
    ($$x: 1, y: 2, z: 3, srid: 4326$$, $$error$$),
    ($$x: 1, y: 2, z: 3, srid: 4979$$, $$point({x: 1.0, y: 2.0, z: 3.0, crs: 'wgs-84-3d'}) 4979 wgs-84-3d$$),
    ($$longitude: 1, latitude: 2$$, $$point({x: 1.0, y: 2.0, crs: 'wgs-84'}) 4326 wgs-84$$),
    ($$longitude: 1, latitude: 2, crs: 'cartesian'$$, $$error$$),
    ($$longitude: 1, latitude: 2, crs: 'cartesian-3d'$$, $$error$$),
    ($$longitude: 1, latitude: 2, crs: 'wgs-84'$$, $$point({x: 1.0, y: 2.0, crs: 'wgs-84'}) 4326 wgs-84$$),
    ($$longitude: 1, latitude: 2, crs: 'wgs-84-3d'$$, $$error$$),
    ($$longitude: 1, latitude: 2, srid: 7203$$, $$error$$),
    ($$longitude: 1, latitude: 2, srid: 9157$$, $$error$$),
    ($$longitude: 1, latitude: 2, srid: 4326$$, $$point({x: 1.0, y: 2.0, crs: 'wgs-84'}) 4326 wgs-84$$),
    ($$longitude: 1, latitude: 2, srid: 4979$$, $$error$$),
    ($$longitude: 1, latitude: 2, height: 3$$, $$point({x: 1.0, y: 2.0, z: 3.0, crs: 'wgs-84-3d'}) 4979 wgs-84-3d$$),
    ($$longitude: 1, latitude: 2, height: 3, crs: 'cartesian'$$, $$error$$),
    ($$longitude: 1, latitude: 2, height: 3, crs: 'cartesian-3d'$$, $$error$$),
    ($$longitude: 1, latitude: 2, height: 3, crs: 'wgs-84'$$, $$error$$),
    ($$longitude: 1, latitude: 2, height: 3, crs: 'wgs-84-3d'$$, $$point({x: 1.0, y: 2.0, z: 3.0, crs: 'wgs-84-3d'}) 4979 wgs-84-3d$$),
    ($$longitude: 1, latitude: 2, height: 3, srid: 7203$$, $$error$$),
    ($$longitude: 1, latitude: 2, height: 3, srid: 9157$$, $$error$$),
    ($$longitude: 1, latitude: 2, height: 3, srid: 4326$$, $$error$$),
    ($$longitude: 1, latitude: 2, height: 3, srid: 4979$$, $$point({x: 1.0, y: 2.0, z: 3.0, crs: 'wgs-84-3d'}) 4979 wgs-84-3d$$),
    ($$longitude: 1, latitude: 2, z: 3$$, $$point({x: 1.0, y: 2.0, z: 3.0, crs: 'wgs-84-3d'}) 4979 wgs-84-3d$$),
    ($$longitude: 1, latitude: 2, z: 3, crs: 'cartesian'$$, $$error$$),
    ($$longitude: 1, latitude: 2, z: 3, crs: 'cartesian-3d'$$, $$error$$),
    ($$longitude: 1, latitude: 2, z: 3, crs: 'wgs-84'$$, $$error$$),
    ($$longitude: 1, latitude: 2, z: 3, crs: 'wgs-84-3d'$$, $$point({x: 1.0, y: 2.0, z: 3.0, crs: 'wgs-84-3d'}) 4979 wgs-84-3d$$),
    ($$longitude: 1, latitude: 2, z: 3, srid: 7203$$, $$error$$),
    ($$longitude: 1, latitude: 2, z: 3, srid: 9157$$, $$error$$),
    ($$longitude: 1, latitude: 2, z: 3, srid: 4326$$, $$error$$),
    ($$longitude: 1, latitude: 2, z: 3, srid: 4979$$, $$point({x: 1.0, y: 2.0, z: 3.0, crs: 'wgs-84-3d'}) 4979 wgs-84-3d$$),
    ($$x: 1, y: 2, height: 3$$, $$point({x: 1.0, y: 2.0, crs: 'cartesian'}) 7203 cartesian$$),
    ($$x: 1, y: 2, height: 3, crs: 'cartesian'$$, $$point({x: 1.0, y: 2.0, crs: 'cartesian'}) 7203 cartesian$$),
    ($$x: 1, y: 2, height: 3, crs: 'cartesian-3d'$$, $$error$$),
    ($$x: 1, y: 2, height: 3, crs: 'wgs-84'$$, $$point({x: 1.0, y: 2.0, crs: 'wgs-84'}) 4326 wgs-84$$),
    ($$x: 1, y: 2, height: 3, crs: 'wgs-84-3d'$$, $$error$$),
    ($$x: 1, y: 2, height: 3, srid: 7203$$, $$point({x: 1.0, y: 2.0, crs: 'cartesian'}) 7203 cartesian$$),
    ($$x: 1, y: 2, height: 3, srid: 9157$$, $$error$$),
    ($$x: 1, y: 2, height: 3, srid: 4326$$, $$point({x: 1.0, y: 2.0, crs: 'wgs-84'}) 4326 wgs-84$$),
    ($$x: 1, y: 2, height: 3, srid: 4979$$, $$error$$),
    ($$x: 1, y: 2, crs: 'WGS-84'$$, $$point({x: 1.0, y: 2.0, crs: 'wgs-84'}) 4326 wgs-84$$),
    ($$x: 1, y: 2, crs: 'Cartesian'$$, $$point({x: 1.0, y: 2.0, crs: 'cartesian'}) 7203 cartesian$$),
    ($$x: 1, y: 2, crs: 'WGS-84-3D'$$, $$error$$),
    ($$x: 1, y: 2, crs: 'bogus'$$, $$error$$),
    ($$x: 1, y: 2, crs: ''$$, $$error$$),
    ($$x: 1, y: 2, crs: 4326$$, $$error$$),
    ($$x: 1, y: 2, crs: null$$, $$null$$),
    ($$x: 1, y: 2, srid: null$$, $$null$$),
    ($$x: 1, y: 2, srid: 9999$$, $$error$$),
    ($$x: 1, y: 2, srid: 0$$, $$error$$),
    ($$x: 1, y: 2, srid: 4326.5$$, $$error$$),
    ($$x: 1, y: 2, srid: '4326'$$, $$error$$),
    ($$x: 1, y: 2, srid: true$$, $$error$$),
    ($$x: 1, y: 2, crs: 'wgs-84', srid: 4326$$, $$error$$),
    ($$x: 1, y: 2, crs: 'wgs-84', srid: 7203$$, $$error$$),
    ($$x: 1, y: 2, crs: 'cartesian', srid: 4326$$, $$error$$),
    ($$longitude: 1, latitude: 2, crs: 'wgs-84', srid: 4326$$, $$error$$),
    ($$longitude: 1, latitude: 2, crs: 'bogus'$$, $$error$$),
    ($$longitude: 1, latitude: 2, srid: 9999$$, $$error$$),
    ($$x: 1, y: 2, longitude: 3, latitude: 4$$, $$point({x: 1.0, y: 2.0, crs: 'cartesian'}) 7203 cartesian$$),
    ($$x: 1, y: 2, longitude: 3, latitude: 4, crs: 'cartesian'$$, $$point({x: 1.0, y: 2.0, crs: 'cartesian'}) 7203 cartesian$$),
    ($$x: 1, y: 2, longitude: 3, latitude: 4, crs: 'wgs-84'$$, $$point({x: 1.0, y: 2.0, crs: 'wgs-84'}) 4326 wgs-84$$),
    ($$x: 1, y: 2, foo: 3$$, $$point({x: 1.0, y: 2.0, crs: 'cartesian'}) 7203 cartesian$$),
    ($$x: 1, y: 2, z: 3, height: 4$$, $$point({x: 1.0, y: 2.0, z: 3.0, crs: 'cartesian-3d'}) 9157 cartesian-3d$$),
    ($$longitude: 1, latitude: 2, z: 3, height: 4$$, $$point({x: 1.0, y: 2.0, z: 3.0, crs: 'wgs-84-3d'}) 4979 wgs-84-3d$$),
    ($$x: 180, y: 52, crs: 'wgs-84'$$, $$point({x: 180.0, y: 52.0, crs: 'wgs-84'}) 4326 wgs-84$$),
    ($$x: -180, y: 52, crs: 'wgs-84'$$, $$point({x: -180.0, y: 52.0, crs: 'wgs-84'}) 4326 wgs-84$$),
    ($$x: 1, y: 2, CRS: 'wgs-84'$$, $$point({x: 1.0, y: 2.0, crs: 'wgs-84'}) 4326 wgs-84$$),
    ($$x: 1, y: 2, SRID: 4326$$, $$point({x: 1.0, y: 2.0, crs: 'wgs-84'}) 4326 wgs-84$$);
-- Coordinates: a null one makes the point null, one that is not a finite
-- number is an error, a longitude past the antimeridian is the same
-- meridian's from -180 to 180, and a latitude past a pole is an error.
INSERT INTO point_cases VALUES
    ($$x: null, y: 2$$, $$null$$),
    ($$x: 1, y: null$$, $$null$$),
    ($$x: 1, y: 2, z: null$$, $$null$$),
    ($$x: null, y: 2, crs: 'bogus'$$, $$null$$),
    ($$x: null, y: 2, crs: 'cartesian-3d'$$, $$null$$),
    ($$x: null, y: 'a'$$, $$null$$),
    ($$longitude: null, latitude: 91$$, $$null$$),
    ($$longitude: 1, latitude: 2, height: null$$, $$null$$),
    ($$longitude: 1, latitude: 2, z: null, height: 3$$, $$null$$),
    ($$x: '1', y: 2$$, $$error$$),
    ($$x: true, y: 2$$, $$error$$),
    ($$x: [1], y: 2$$, $$error$$),
    ($$x: 1, y: 2, z: '3'$$, $$error$$),
    ($$latitude: 'north', longitude: 1$$, $$error$$),
    ($$longitude: 180, latitude: 0$$, $$point({x: 180.0, y: 0.0, crs: 'wgs-84'}) 4326 wgs-84$$),
    ($$longitude: -180, latitude: 0$$, $$point({x: -180.0, y: 0.0, crs: 'wgs-84'}) 4326 wgs-84$$),
    ($$longitude: 180.5, latitude: 0$$, $$point({x: -179.5, y: 0.0, crs: 'wgs-84'}) 4326 wgs-84$$),
    ($$longitude: -180.5, latitude: 0$$, $$point({x: 179.5, y: 0.0, crs: 'wgs-84'}) 4326 wgs-84$$),
    ($$longitude: 200, latitude: 52$$, $$point({x: -160.0, y: 52.0, crs: 'wgs-84'}) 4326 wgs-84$$),
    ($$longitude: -200, latitude: 52$$, $$point({x: 160.0, y: 52.0, crs: 'wgs-84'}) 4326 wgs-84$$),
    ($$longitude: 360, latitude: 0$$, $$point({x: 0.0, y: 0.0, crs: 'wgs-84'}) 4326 wgs-84$$),
    ($$longitude: 540, latitude: 0$$, $$point({x: 180.0, y: 0.0, crs: 'wgs-84'}) 4326 wgs-84$$),
    ($$longitude: -540, latitude: 0$$, $$point({x: -180.0, y: 0.0, crs: 'wgs-84'}) 4326 wgs-84$$),
    ($$longitude: 541, latitude: 0$$, $$point({x: -179.0, y: 0.0, crs: 'wgs-84'}) 4326 wgs-84$$),
    ($$longitude: 725.25, latitude: 0$$, $$point({x: 5.25, y: 0.0, crs: 'wgs-84'}) 4326 wgs-84$$),
    ($$longitude: -900, latitude: 0$$, $$point({x: -180.0, y: 0.0, crs: 'wgs-84'}) 4326 wgs-84$$),
    ($$longitude: 1e10, latitude: 0$$, $$point({x: -80.0, y: 0.0, crs: 'wgs-84'}) 4326 wgs-84$$),
    ($$longitude: 200, latitude: 52, height: 5$$, $$point({x: -160.0, y: 52.0, z: 5.0, crs: 'wgs-84-3d'}) 4979 wgs-84-3d$$),
    ($$longitude: 1, latitude: 90$$, $$point({x: 1.0, y: 90.0, crs: 'wgs-84'}) 4326 wgs-84$$),
    ($$longitude: 1, latitude: -90$$, $$point({x: 1.0, y: -90.0, crs: 'wgs-84'}) 4326 wgs-84$$),
    ($$longitude: 1, latitude: 90.0000001$$, $$error$$),
    ($$longitude: 1, latitude: -91, height: 2$$, $$error$$),
    ($$x: 200, y: 95$$, $$point({x: 200.0, y: 95.0, crs: 'cartesian'}) 7203 cartesian$$),
    ($$x: 0.0/0.0, y: 1$$, $$error$$),
    ($$x: 1.0/0.0, y: 1$$, $$error$$),
    ($$longitude: 1, latitude: 0.0/0.0$$, $$error$$),
    ($$longitude: 0.0/0.0, latitude: 1$$, $$error$$),
    ($$longitude: 1.0/0.0, latitude: 1$$, $$error$$);
SELECT count(*) AS cases,
       count(*) FILTER (WHERE neo4j = 'error') AS refused,
       count(*) FILTER (WHERE public.point_answer(map) = neo4j) AS agree
  FROM point_cases;
SELECT map, neo4j, public.point_answer(map) AS ours
  FROM point_cases WHERE public.point_answer(map) <> neo4j ORDER BY map;
DROP TABLE point_cases;
DROP FUNCTION public.point_answer(text);

-- toString's text, used in a query, makes the same point.
SELECT pdb_cypher('RETURN toString(point({longitude: 13.4, latitude: 52.5})) AS s, point({x: 13.4, y: 52.5, crs: ''wgs-84''}) = point({longitude: 13.4, latitude: 52.5}) AS same');

-- What the refusals say.
SELECT pdb_cypher('RETURN point({x: 1, y: 2, crs: "mercator"}) AS p');
SELECT pdb_cypher('RETURN point({x: 1, y: 2, crs: 4326}) AS p');
SELECT pdb_cypher('RETURN point({x: 1, y: 2, srid: "4326"}) AS p');
SELECT pdb_cypher('RETURN point({x: 1, y: 2, crs: "wgs-84", srid: 4326}) AS p');
SELECT pdb_cypher('RETURN point({x: 1, y: 2, z: 3, crs: "wgs-84"}) AS p');
SELECT pdb_cypher('RETURN point({longitude: 1, latitude: 2, crs: "cartesian"}) AS p');

-- A WGS-84 point is the same point however it was written: the distance is
-- in meters, and the two spellings are equal, as literals, from a parameter
-- and stored.
SELECT pdb_cypher('
  WITH point({longitude: 13.4, latitude: 52.5}) AS berlin, point({longitude: 2.35, latitude: 48.85}) AS paris
  RETURN point.distance(point({x: 13.4, y: 52.5, crs: "wgs-84"}), point({x: 2.35, y: 48.85, crs: "wgs-84"})) = point.distance(berlin, paris) AS crs,
         point.distance(point({x: 13.4, y: 52.5, srid: 4326}), paris) = point.distance(berlin, paris) AS srid,
         point.distance(berlin, paris) > 870000 AS meters,
         point({x: 13.4, y: 52.5, crs: "wgs-84"}) = berlin AS equal
');
SELECT pdb_cypher('RETURN point($m) = point({longitude: 13.4, latitude: 52.5}) AS equal',
                  '{"m": {"x": 13.4, "y": 52.5, "crs": "WGS-84"}}');
SELECT pdb_cypher('CREATE (:PtCrs {id: 1, a: point({x: 13.4, y: 52.5, crs: "wgs-84"}), b: point({x: 1, y: 2, z: 3})})') IS NOT NULL AS made;
SELECT pdb_cypher('MATCH (n:PtCrs) WHERE n.a = point({longitude: 13.4, latitude: 52.5}) RETURN n.id AS id');

-- x, y, z and crs read every point; a map that is not exactly a point has
-- only what it holds.
SELECT pdb_cypher('MATCH (n:PtCrs) RETURN n.a.x AS ax, n.a.y AS ay, n.a.longitude AS alon, n.a.crs AS acrs, n.b.z AS bz, n.b.crs AS bcrs');
SELECT pdb_cypher('MATCH (n:PtCrs) WHERE n.a.x > 13 AND n.a.crs = "wgs-84" RETURN n.id AS id');
SELECT pdb_cypher('WITH point({longitude: 1, latitude: 2, height: 3}) AS p RETURN p.x AS x, p.y AS y, p.z AS z, p.crs AS crs');
SELECT pdb_cypher('RETURN {longitude: 1, latitude: 2}.x AS no_srid, {longitude: 1, latitude: 2, srid: 4326, q: 1}.x AS other_key, {longitude: 1, latitude: 2, srid: 1}.crs AS unknown');

-- A map with x, y and srid 4326, as a stored value can be, is measured in meters.
SELECT pdb_cypher('RETURN point.distance($p, point({longitude: 13.4, latitude: 52.5})) AS d, toGeoJSON($p) AS g',
                  '{"p": {"x": 13.4, "y": 52.5, "srid": 4326}}');

-- The coordinate range is pushed for a crs or srid beside the coordinates,
-- on either side, as it is without one: the scan returns one row of three.
-- A crs that contradicts the center's leaves the call to the evaluator.
SELECT pdb_cypher('CREATE (:PtBox {id: 1, x: 10, y: 20}), (:PtBox {id: 2, x: 50, y: 60}), (:PtBox {id: 3, x: 20, y: 10})') IS NOT NULL AS made;
CREATE FUNCTION public.point_scan_rows(p_point text, p_center text) RETURNS text LANGUAGE sql AS $f$
    SELECT substring(c->>'profile' FROM 'ScanNodes[^,]*, ([0-9]+) rows')
      FROM plexaridb.pdb_cypher('PROFILE MATCH (n:PtBox) WHERE point.withinDistance(point({' || p_point
           || '}), point({' || p_center || '}), 5) RETURN n.id AS id') c
$f$;
SELECT p.point, c.center, public.point_scan_rows(p.point, c.center) AS scanned
  FROM (VALUES ('longitude: n.x, latitude: n.y'), ('x: n.x, y: n.y, crs: "wgs-84"'), ('srid: 4326, y: n.y, x: n.x')) p(point),
       (VALUES ('longitude: 10, latitude: 20'), ('x: 10, y: 20, crs: "WGS-84"'), ('x: 10, y: 20, srid: 4326')) c(center)
 ORDER BY 1, 2;
SELECT public.point_scan_rows('x: n.x, y: n.y, crs: "cartesian"', 'x: 10, y: 20, srid: 7203') AS cartesian;
SELECT public.point_scan_rows('x: n.x, y: n.y, crs: "wgs-84"', 'x: 10, y: 20') AS mixed;
SELECT public.point_scan_rows('x: n.x, y: n.y, crs: "wgs-84-3d"', 'longitude: 10, latitude: 20') AS dimensions;
SELECT public.point_scan_rows('x: n.x, y: n.y, crs: "mercator"', 'longitude: 10, latitude: 20') AS unknown_crs;
SELECT public.point_scan_rows('x: n.x, y: n.y', 'x: 10, y: 20, srid: 1') AS unknown_srid;
DROP FUNCTION public.point_scan_rows(text, text);
-- Statements that differ only in the system each keep their own plan.
SELECT pdb_cypher('MATCH (n:PtBox) WHERE point.withinDistance(point({x: n.x, y: n.y, crs: "cartesian"}), point({x: 10, y: 21, crs: "cartesian"}), 5) RETURN n.id AS id');
SELECT pdb_cypher('MATCH (n:PtBox) WHERE point.withinDistance(point({x: n.x, y: n.y, crs: "wgs-84"}), point({x: 10, y: 21, crs: "wgs-84"}), 5) RETURN n.id AS id');
SELECT pdb_cypher('MATCH (n:PtBox) WHERE point.withinDistance(point({x: n.x, y: n.y, crs: "cartesian"}), point({x: 10, y: 21, crs: "cartesian"}), 5) RETURN n.id AS id');
SELECT pdb_cypher('MATCH (n) WHERE n:PtCrs OR n:PtBox DETACH DELETE n') IS NOT NULL AS removed;

-- ==============================================================================
-- distance() and point.withinBBox() take every coordinate a point has, and
-- give null for points of different systems, two and three dimensions
-- included.  The answers are Neo4j 5.26's.  It measures the globe with a
-- radius of 6,378,140 m and this extension with 6,371,000 m, so a WGS-84
-- distance is compared through the formula both use: it gives Neo4j's answer
-- with Neo4j's radius and this extension's with its own.
-- ==============================================================================
CREATE TEMP TABLE distance_cases (a text, b text, neo4j float8);
INSERT INTO distance_cases VALUES
    ($$point({x: 1, y: 2})$$, $$point({x: 1, y: 2})$$, 0.0),
    ($$point({x: 1, y: 2})$$, $$point({x: 4, y: 6})$$, 5.0),
    ($$point({x: 1, y: 2})$$, $$point({x: 1, y: 2, z: 3})$$, NULL),
    ($$point({x: 1, y: 2})$$, $$point({x: 3, y: 5, z: 9})$$, NULL),
    ($$point({x: 1, y: 2})$$, $$point({longitude: 1, latitude: 2})$$, NULL),
    ($$point({x: 1, y: 2})$$, $$point({longitude: 13.4, latitude: 52.5})$$, NULL),
    ($$point({x: 1, y: 2})$$, $$point({longitude: 1, latitude: 2, height: 100})$$, NULL),
    ($$point({x: 1, y: 2})$$, $$point({longitude: 1, latitude: 2, height: 5100})$$, NULL),
    ($$point({x: 1, y: 2})$$, $$point({longitude: 13.4, latitude: 52.5, height: 20000})$$, NULL),
    ($$point({x: 1, y: 2})$$, $$point({x: null, y: 1})$$, NULL),
    ($$point({x: 4, y: 6})$$, $$point({x: 4, y: 6})$$, 0.0),
    ($$point({x: 4, y: 6})$$, $$point({x: 1, y: 2, z: 3})$$, NULL),
    ($$point({x: 4, y: 6})$$, $$point({x: 3, y: 5, z: 9})$$, NULL),
    ($$point({x: 4, y: 6})$$, $$point({longitude: 1, latitude: 2})$$, NULL),
    ($$point({x: 4, y: 6})$$, $$point({longitude: 13.4, latitude: 52.5})$$, NULL),
    ($$point({x: 4, y: 6})$$, $$point({longitude: 1, latitude: 2, height: 100})$$, NULL),
    ($$point({x: 4, y: 6})$$, $$point({longitude: 1, latitude: 2, height: 5100})$$, NULL),
    ($$point({x: 4, y: 6})$$, $$point({longitude: 13.4, latitude: 52.5, height: 20000})$$, NULL),
    ($$point({x: 4, y: 6})$$, $$point({x: null, y: 1})$$, NULL),
    ($$point({x: 1, y: 2, z: 3})$$, $$point({x: 1, y: 2, z: 3})$$, 0.0),
    ($$point({x: 1, y: 2, z: 3})$$, $$point({x: 3, y: 5, z: 9})$$, 7.0),
    ($$point({x: 1, y: 2, z: 3})$$, $$point({longitude: 1, latitude: 2})$$, NULL),
    ($$point({x: 1, y: 2, z: 3})$$, $$point({longitude: 13.4, latitude: 52.5})$$, NULL),
    ($$point({x: 1, y: 2, z: 3})$$, $$point({longitude: 1, latitude: 2, height: 100})$$, NULL),
    ($$point({x: 1, y: 2, z: 3})$$, $$point({longitude: 1, latitude: 2, height: 5100})$$, NULL),
    ($$point({x: 1, y: 2, z: 3})$$, $$point({longitude: 13.4, latitude: 52.5, height: 20000})$$, NULL),
    ($$point({x: 1, y: 2, z: 3})$$, $$point({x: null, y: 1})$$, NULL),
    ($$point({x: 3, y: 5, z: 9})$$, $$point({x: 3, y: 5, z: 9})$$, 0.0),
    ($$point({x: 3, y: 5, z: 9})$$, $$point({longitude: 1, latitude: 2})$$, NULL),
    ($$point({x: 3, y: 5, z: 9})$$, $$point({longitude: 13.4, latitude: 52.5})$$, NULL),
    ($$point({x: 3, y: 5, z: 9})$$, $$point({longitude: 1, latitude: 2, height: 100})$$, NULL),
    ($$point({x: 3, y: 5, z: 9})$$, $$point({longitude: 1, latitude: 2, height: 5100})$$, NULL),
    ($$point({x: 3, y: 5, z: 9})$$, $$point({longitude: 13.4, latitude: 52.5, height: 20000})$$, NULL),
    ($$point({x: 3, y: 5, z: 9})$$, $$point({x: null, y: 1})$$, NULL),
    ($$point({longitude: 1, latitude: 2})$$, $$point({longitude: 1, latitude: 2})$$, 0.0),
    ($$point({longitude: 1, latitude: 2})$$, $$point({longitude: 13.4, latitude: 52.5})$$, 5738079.321583059),
    ($$point({longitude: 1, latitude: 2})$$, $$point({longitude: 1, latitude: 2, height: 100})$$, NULL),
    ($$point({longitude: 1, latitude: 2})$$, $$point({longitude: 1, latitude: 2, height: 5100})$$, NULL),
    ($$point({longitude: 1, latitude: 2})$$, $$point({longitude: 13.4, latitude: 52.5, height: 20000})$$, NULL),
    ($$point({longitude: 1, latitude: 2})$$, $$point({x: null, y: 1})$$, NULL),
    ($$point({longitude: 13.4, latitude: 52.5})$$, $$point({longitude: 13.4, latitude: 52.5})$$, 0.0),
    ($$point({longitude: 13.4, latitude: 52.5})$$, $$point({longitude: 1, latitude: 2, height: 100})$$, NULL),
    ($$point({longitude: 13.4, latitude: 52.5})$$, $$point({longitude: 1, latitude: 2, height: 5100})$$, NULL),
    ($$point({longitude: 13.4, latitude: 52.5})$$, $$point({longitude: 13.4, latitude: 52.5, height: 20000})$$, NULL),
    ($$point({longitude: 13.4, latitude: 52.5})$$, $$point({x: null, y: 1})$$, NULL),
    ($$point({longitude: 1, latitude: 2, height: 100})$$, $$point({longitude: 1, latitude: 2, height: 100})$$, 0.0),
    ($$point({longitude: 1, latitude: 2, height: 100})$$, $$point({longitude: 1, latitude: 2, height: 5100})$$, 5000.0),
    ($$point({longitude: 1, latitude: 2, height: 100})$$, $$point({longitude: 13.4, latitude: 52.5, height: 20000})$$, 5747155.234304909),
    ($$point({longitude: 1, latitude: 2, height: 100})$$, $$point({x: null, y: 1})$$, NULL),
    ($$point({longitude: 1, latitude: 2, height: 5100})$$, $$point({longitude: 1, latitude: 2, height: 5100})$$, 0.0),
    ($$point({longitude: 1, latitude: 2, height: 5100})$$, $$point({longitude: 13.4, latitude: 52.5, height: 20000})$$, 5749389.20818838),
    ($$point({longitude: 1, latitude: 2, height: 5100})$$, $$point({x: null, y: 1})$$, NULL),
    ($$point({longitude: 13.4, latitude: 52.5, height: 20000})$$, $$point({longitude: 13.4, latitude: 52.5, height: 20000})$$, 0.0),
    ($$point({longitude: 13.4, latitude: 52.5, height: 20000})$$, $$point({x: null, y: 1})$$, NULL),
    ($$point({x: null, y: 1})$$, $$point({x: null, y: 1})$$, NULL);
CREATE FUNCTION public.globe_distance(radius float8, a jsonb, b jsonb) RETURNS float8 LANGUAGE sql AS $f$
    SELECT sqrt(((radius + ((a->>'z')::float8 + (b->>'z')::float8) / 2)
                 * 2 * asin(sqrt(sin(radians((b->>'y')::float8 - (a->>'y')::float8) / 2) ^ 2
                                 + cos(radians((a->>'y')::float8)) * cos(radians((b->>'y')::float8))
                                   * sin(radians((b->>'x')::float8 - (a->>'x')::float8) / 2) ^ 2))) ^ 2
                + ((b->>'z')::float8 - (a->>'z')::float8) ^ 2)
$f$;
CREATE TEMP TABLE distance_answers AS
SELECT c.a, c.b, c.neo4j, (r->>'d')::float8 AS ours, r->>'crs' LIKE 'wgs%' AS globe,
       public.globe_distance(6378140, r->'a', r->'b') AS formula_neo4j,
       public.globe_distance(6371000, r->'a', r->'b') AS formula_ours,
       (r->>'within')::boolean AS within
  FROM distance_cases c,
       LATERAL pdb_cypher('WITH ' || c.a || ' AS a, ' || c.b || ' AS b RETURN point.distance(a, b) AS d, a.crs AS crs, '
           || 'point.withinDistance(a, b, 6000000) AS within, '
           || '{x: a.x, y: a.y, z: coalesce(a.z, 0)} AS a, {x: b.x, y: b.y, z: coalesce(b.z, 0)} AS b') r;
SELECT count(*) AS cases,
       count(*) FILTER (WHERE neo4j IS NULL) AS nulls,
       bool_and((neo4j IS NULL) = (ours IS NULL)) AS nulls_agree,
       bool_and((neo4j IS NULL) = (within IS NULL)) AS within_nulls_agree,
       count(*) FILTER (WHERE NOT globe AND ours = neo4j) AS cartesian_agree,
       count(*) FILTER (WHERE globe AND abs(formula_neo4j - neo4j) < 1e-6) AS formula_is_neo4js,
       count(*) FILTER (WHERE globe AND abs(formula_ours - ours) < 1e-6) AS globe_agree
  FROM distance_answers;
DROP TABLE distance_answers, distance_cases;
DROP FUNCTION public.globe_distance(float8, jsonb, jsonb);

CREATE TEMP TABLE box_cases (p text, lower_left text, upper_right text, neo4j boolean);
INSERT INTO box_cases VALUES
    ($${x: 1, y: 2, z: 3}$$, $${x: 0, y: 0, z: 0}$$, $${x: 4, y: 4, z: 4}$$, true),
    ($${x: 1, y: 2, z: 9}$$, $${x: 0, y: 0, z: 0}$$, $${x: 4, y: 4, z: 4}$$, false),
    ($${x: 1, y: 2, z: -1}$$, $${x: 0, y: 0, z: 0}$$, $${x: 4, y: 4, z: 4}$$, false),
    ($${x: 1, y: 2, z: 4}$$, $${x: 0, y: 0, z: 0}$$, $${x: 4, y: 4, z: 4}$$, true),
    ($${x: 1, y: 2}$$, $${x: 0, y: 0, z: 0}$$, $${x: 4, y: 4, z: 4}$$, null),
    ($${x: 1, y: 2, z: 3}$$, $${x: 0, y: 0}$$, $${x: 4, y: 4}$$, null),
    ($${x: 1, y: 2}$$, $${x: 0, y: 0}$$, $${x: 4, y: 4, z: 1}$$, null),
    ($${x: 1, y: 2}$$, $${x: 0, y: 0}$$, $${longitude: 4, latitude: 4}$$, null),
    ($${x: 1, y: 2}$$, $${longitude: 0, latitude: 0}$$, $${longitude: 4, latitude: 4}$$, null),
    ($${longitude: 1, latitude: 2, height: 3}$$, $${longitude: 0, latitude: 0, height: 0}$$, $${longitude: 4, latitude: 4, height: 2}$$, false),
    ($${longitude: 1, latitude: 2, height: 1}$$, $${longitude: 0, latitude: 0, height: 0}$$, $${longitude: 4, latitude: 4, height: 2}$$, true),
    ($${longitude: 200, latitude: 2}$$, $${longitude: -170, latitude: 0}$$, $${longitude: -150, latitude: 4}$$, true),
    ($${longitude: -160, latitude: 2}$$, $${longitude: 190, latitude: 0}$$, $${longitude: 210, latitude: 4}$$, true),
    ($${x: null, y: 2}$$, $${x: 0, y: 0}$$, $${x: 4, y: 4}$$, null),
    ($${x: 1, y: 2}$$, $${x: null, y: 0}$$, $${x: 4, y: 4}$$, null),
    ($${x: 1, y: 2, z: 1}$$, $${x: 0, y: 0, z: 4}$$, $${x: 4, y: 4, z: 0}$$, false);
SELECT count(*) AS cases, count(*) FILTER (WHERE (r->>'v')::boolean IS NOT DISTINCT FROM neo4j) AS agree
  FROM box_cases,
       LATERAL pdb_cypher('RETURN point.withinBBox(point(' || p || '), point(' || lower_left || '), point(' || upper_right || ')) AS v') r;
DROP TABLE box_cases;

-- The other functions on points give null for a null coordinate too, and a
-- polygon refuses one.
SELECT pdb_cypher('WITH {x: null, y: 1} AS n, point({longitude: 1, latitude: 1}) AS p
  RETURN bearing(n, p) AS bearing, toGeoJSON(n) AS geojson, geo.contains([{x: 0, y: 0}, {x: 4, y: 0}, {x: 0, y: 4}], n) AS contains');
-- A polygon across the 180th meridian, as maps or GeoJSON, keeps its
-- longitudes: it has the area and contains the point of the same one moved
-- 100 degrees west.  A box, a distance and geo.contains take a point on
-- either side's longitude; a hole counts for both.
SELECT pdb_cypher('WITH [{longitude: 170, latitude: 0}, {longitude: 190, latitude: 0}, {longitude: 190, latitude: 10}, {longitude: 170, latitude: 10}] AS maps,
       [{longitude: 70, latitude: 0}, {longitude: 90, latitude: 0}, {longitude: 90, latitude: 10}, {longitude: 70, latitude: 10}] AS west,
       {longitude: 185, latitude: 5} AS p
  RETURN geo.area(maps) = geo.area(west) AS area, geo.contains(maps, p) AS contains, toGeoJSON(p) AS geojson,
         point.withinBBox(p, {longitude: 170, latitude: 0}, {longitude: 190, latitude: 10}) AS box,
         point.distance(p, point({longitude: -175, latitude: 5})) < 0.001 AS same');
SELECT pdb_cypher('WITH [{longitude: 170, latitude: 0}, {longitude: 190, latitude: 0}, {longitude: 190, latitude: 10}, {longitude: 170, latitude: 10}] AS maps,
       {type: "Polygon", coordinates: [[[170, 0], [190, 0], [190, 10], [170, 10], [170, 0]], [[186, 4], [188, 4], [188, 6], [186, 6], [186, 4]]]} AS east,
       {type: "Polygon", coordinates: [[[-190, 0], [-170, 0], [-170, 10], [-190, 10], [-190, 0]]]} AS west
  UNWIND [175, 185, 187, 195, -175, -173, -165, 535] AS lon
  WITH maps, east, west, lon, point({longitude: lon, latitude: 5}) AS p
  RETURN lon, geo.contains(maps, p) AS maps, geo.contains(east, p) AS east_with_hole, geo.contains(west, p) AS west,
         geo.contains({type: "MultiPolygon", coordinates: [east.coordinates]}, p) AS multi');
SELECT pdb_cypher('WITH {type: "Polygon", coordinates: [[[170, 0], [190, 0], [190, 10], [170, 10], [170, 0]]]} AS east,
       {type: "Polygon", coordinates: [[[70, 0], [90, 0], [90, 10], [70, 10], [70, 0]]]} AS west
  RETURN geo.area(east) = geo.area(west) AS geojson_area, geo.area(east) > 0 AS some_area');
-- fromGeoJSON and geo.centroid make the point that point() makes: the same
-- longitude for a place past the meridian, and none past a pole.
SELECT pdb_cypher('UNWIND [-540, -200, -180, 0, 180, 200, 535] AS lon
  WITH lon, fromGeoJSON({type: "Point", coordinates: [lon, 5]}) AS g, point({longitude: lon, latitude: 5}) AS p
  RETURN lon, g.longitude AS longitude, g = p AS same');
-- A height is the third number of a position, both ways, and counts in a
-- distance; numbers after it are left out.  A polygon's heights are not used.
SELECT pdb_cypher('WITH fromGeoJSON({type: "Point", coordinates: [1, 2, 100]}) AS g, point({longitude: 1, latitude: 2, height: 100}) AS p
  RETURN g, g = p AS same, point.distance(g, point({longitude: 1, latitude: 2, height: 130})) AS up, point.distance(g, point({longitude: 1, latitude: 2})) AS flat,
         toGeoJSON(p) AS geojson, fromGeoJSON(toGeoJSON(p)) = p AS back, toGeoJSON(point({x: 1, y: 2, z: 3})) AS cartesian,
         fromGeoJSON({type: "Point", coordinates: [1, 2, 100, 7]}) = p AS longer');
SELECT pdb_cypher('WITH {type: "Polygon", coordinates: [[[0, 0, 5], [4, 0, 6], [4, 4, 7], [0, 4, 8], [0, 0, 5]]]} AS high,
       {type: "Polygon", coordinates: [[[0, 0], [4, 0], [4, 4], [0, 4], [0, 0]]]} AS flat
  RETURN geo.area(high) = geo.area(flat) AS area, geo.centroid(high) = geo.centroid(flat) AS centroid,
         geo.contains(high, {type: "Point", coordinates: [1, 1, 9]}) AS contains');
SELECT pdb_cypher('WITH geo.centroid([{longitude: 180, latitude: 0}, {longitude: 200, latitude: 0}, {longitude: 200, latitude: 10}, {longitude: 180, latitude: 10}]) AS maps,
       geo.centroid({type: "Polygon", coordinates: [[[-200, 0], [-180, 0], [-180, 10], [-200, 10], [-200, 0]]]}) AS geojson,
       geo.centroid([{x: 180, y: 0}, {x: 200, y: 0}, {x: 200, y: 100}, {x: 180, y: 100}]) AS cartesian
  RETURN round(maps.longitude) AS maps, round(geojson.longitude) AS geojson, round(cartesian.x) AS x, round(cartesian.y) AS y');
SELECT pdb_cypher('WITH {type: "Polygon", coordinates: [[[0, 0], [1000, 0], [1000, 10], [0, 10], [0, 0]]]} AS wide
  RETURN geo.contains([{x: 170, y: 0}, {x: 190, y: 0}, {x: 190, y: 10}], {x: -172, y: 1}) AS cartesian_ring,
         geo.contains(wide, point({x: -100, y: 5})) AS cartesian_outside, geo.contains(wide, point({x: 100, y: 5})) AS cartesian_inside,
         geo.contains({type: "MultiPolygon", coordinates: [wide.coordinates]}, point({x: -100, y: 5})) AS cartesian_multi');
SELECT pdb_cypher('RETURN point.withinBBox(point({x: 1, y: 1}), point({x: 4, y: 0}), point({x: 0, y: 4})) AS corners_swapped');
SELECT pdb_cypher('RETURN geo.area([{x: 0, y: 0}, {x: 4, y: null}, {x: 0, y: 4}]) AS a');
CREATE FUNCTION public.shape_answer(p_expr text) RETURNS text LANGUAGE plpgsql AS $f$
DECLARE
    r text;
BEGIN
    SELECT c->>'v' INTO r FROM plexaridb.pdb_cypher('RETURN ' || p_expr || ' AS v') c;
    RETURN coalesce(r, 'null');
EXCEPTION WHEN invalid_parameter_value THEN
    RETURN 'error: ' || SQLERRM;
END
$f$;
SELECT f.name, s.shape, public.shape_answer(replace(f.call, '?', s.value)) AS answer
  FROM (VALUES ('area', 'geo.area(?)'), ('centroid', 'geo.centroid(?)'), ('perimeter', 'geo.perimeter(?)'),
               ('intersects', 'geo.intersects(?, [{longitude: 0, latitude: 0}, {longitude: 4, latitude: 0}, {longitude: 0, latitude: 4}])'),
               ('contains', 'geo.contains(?, {longitude: 1, latitude: 1})')) f(name, call),
       (VALUES
         ('list, null point', '[point({longitude: 0, latitude: 0}), point({longitude: 4, latitude: null}), point({longitude: 4, latitude: 4}), point({longitude: 0, latitude: 4})]'),
         ('list, a number', '[{longitude: 0, latitude: 0}, 7, {longitude: 4, latitude: 4}, {longitude: 0, latitude: 4}]'),
         ('null position', '{type: "Polygon", coordinates: [[[0, 0], null, [4, 4], [0, 4], [0, 0]]]}'),
         ('null longitude', '{type: "Polygon", coordinates: [[[0, 0], [null, 2, 5], [4, 4], [0, 4], [0, 0]]]}'),
         ('text latitude', '{type: "Polygon", coordinates: [[[0, 0], [4, "0"], [4, 4], [0, 4], [0, 0]]]}'),
         ('one coordinate', '{type: "Polygon", coordinates: [[[0, 0], [4], [4, 4], [0, 4], [0, 0]]]}'),
         ('null hole', '{type: "Polygon", coordinates: [[[0, 0], [4, 0], [4, 4], [0, 4], [0, 0]], null]}'),
         ('null polygon last', '{type: "MultiPolygon", coordinates: [[[[0, 0], [4, 0], [4, 4], [0, 4], [0, 0]]], null]}'),
         ('coordinates a map', '{type: "Polygon", coordinates: {}}'),
         ('a line', '{type: "LineString", coordinates: [[0, 0], [4, 4]]}'),
         ('a map', '{a: 1}'),
         ('a number', '5'),
         ('null polygon', '{type: "MultiPolygon", coordinates: [null, [[[0, 0], [4, 0], [4, 4], [0, 4], [0, 0]]]]}')) s(shape, value)
 ORDER BY s.shape, f.name;
SELECT public.shape_answer('fromGeoJSON({type: "Point", coordinates: [null, 2, 5]})') AS from_null,
       public.shape_answer('fromGeoJSON({type: "Point", coordinates: [1, 2, null]})') AS from_null_height,
       public.shape_answer('geo.contains([{x: 0, y: 0}, {x: 4, y: 0}, {x: 0, y: 4}], {type: "Point", coordinates: [null, 1, 1]})') AS contains_null,
       public.shape_answer('distance({a: 1}, {x: 1, y: 2})') AS no_keys;
SELECT public.shape_answer('fromGeoJSON({type: "Point", coordinates: [0, 95]})') AS from_past_pole,
       public.shape_answer('geo.centroid([{longitude: 0, latitude: 92}, {longitude: 4, latitude: 92}, {longitude: 4, latitude: 96}])') AS centroid_past_pole;
-- The centroid of a small shape far from 0, 0: a square's is its middle and a
-- triangle's is the mean of its corners, also with one at a pole or past the
-- meridian, with a hole in the middle, and for two squares together.
SELECT pdb_cypher('UNWIND [[-74.006, 40.7128], [179.99995, 5], [0, 89.9999], [151.2, -33.86], [0, 0]] AS at
  WITH at, at[0] AS lon, at[1] AS lat, 0.0001 AS d
  WITH at, lon, lat, d, [[lon, lat], [lon + d, lat], [lon + d, lat + d], [lon, lat + d], [lon, lat]] AS outer,
       [[lon + 0.4 * d, lat + 0.4 * d], [lon + 0.6 * d, lat + 0.4 * d], [lon + 0.6 * d, lat + 0.6 * d], [lon + 0.4 * d, lat + 0.6 * d], [lon + 0.4 * d, lat + 0.4 * d]] AS hole,
       [[lon + 2 * d, lat], [lon + 3 * d, lat], [lon + 3 * d, lat + d], [lon + 2 * d, lat + d], [lon + 2 * d, lat]] AS second
  WITH at, point({longitude: lon + d / 2, latitude: lat + d / 2}) AS middle, point({longitude: lon + 1.5 * d, latitude: lat + d / 2}) AS between,
       point({longitude: lon + d / 3, latitude: lat + 2 * d / 3}) AS mean, outer, hole, second, lon, lat, d
  RETURN at, distance(geo.centroid({type: "Polygon", coordinates: [outer]}), middle) < 0.001 AS square,
         distance(geo.centroid({type: "Polygon", coordinates: [outer, hole]}), middle) < 0.001 AS holed,
         distance(geo.centroid({type: "MultiPolygon", coordinates: [[outer], [second]]}), between) < 0.001 AS two,
         distance(geo.centroid([{longitude: lon, latitude: lat}, {longitude: lon + d, latitude: lat + d}, {longitude: lon, latitude: lat + d}]), mean) < 0.001 AS triangle');
-- A polygon of too few points for an area is not refused by every function.
SELECT s.shape, public.shape_answer('geo.area(' || s.value || ')') AS area,
       public.shape_answer('geo.perimeter(' || s.value || ')') AS perimeter,
       public.shape_answer('geo.centroid(' || s.value || ')') AS centroid,
       public.shape_answer('geo.contains(' || s.value || ', {longitude: 1, latitude: 1})') AS contains
  FROM (VALUES ('list, no points', '[]'),
               ('list, two points', '[{longitude: 0, latitude: 0}, {longitude: 4, latitude: 0}]'),
               ('GeoJSON, no rings', '{type: "Polygon", coordinates: []}'),
               ('GeoJSON, two positions', '{type: "Polygon", coordinates: [[[0, 0], [4, 0]]]}')) s(shape, value)
 ORDER BY s.shape;
DROP FUNCTION public.shape_answer(text);
SELECT pdb_cypher('RETURN point({x: "1", y: 2}) AS p');
SELECT pdb_cypher('RETURN point({longitude: 1, latitude: 91}) AS p');

-- A node without a location is not at 0, 0.  One stored with a longitude
-- past the antimeridian is found where it is, and one whose latitude is
-- text, or past a pole, is an error, with the range pushed and without.
SELECT pdb_cypher('CREATE (:PtHome {id: 1}), (:PtHome {id: 2, lon: 0.5}), (:PtHome {id: 3, lon: 0.1, lat: 0.1}), (:PtHome {id: 4, lon: 360.2, lat: 0.1}), (:PtHome {id: 5, lon: 90, lat: 0})') IS NOT NULL AS made;
CREATE FUNCTION public.pt_home(p_where text) RETURNS text LANGUAGE plpgsql AS $f$
DECLARE
    r text;
BEGIN
    SELECT string_agg(c->>'id', ' ') INTO r FROM plexaridb.pdb_cypher(
        'MATCH (n:PtHome) WHERE ' || p_where || ' RETURN n.id AS id ORDER BY id') c;
    RETURN r;
EXCEPTION WHEN invalid_parameter_value THEN
    RETURN SQLERRM;
END
$f$;
CREATE FUNCTION public.pt_home_unpushed(p_where text) RETURNS text LANGUAGE sql
SET plexaridb.optimizer_predicate_pushdown = off
AS $f$ SELECT public.pt_home(p_where) $f$;
CREATE VIEW public.pt_home_answers AS
SELECT q.shape, public.pt_home(q.w) AS pushed, public.pt_home_unpushed(q.w) AS unpushed
  FROM (VALUES
    ('radius', 'point.withinDistance(point({longitude: n.lon, latitude: n.lat}), point({longitude: 0, latitude: 0}), 100000)'),
    ('distance', 'distance(point({longitude: n.lon, latitude: n.lat}), point({longitude: 0, latitude: 0})) < 100000'),
    ('box', 'point.withinBBox(point({longitude: n.lon, latitude: n.lat}), point({longitude: -1, latitude: -1}), point({longitude: 1, latitude: 1}))'),
    ('box, corner past the antimeridian', 'point.withinBBox(point({longitude: n.lon, latitude: n.lat}), point({longitude: 359, latitude: -1}), point({longitude: 361, latitude: 1}))')
  ) q(shape, w);
SELECT * FROM public.pt_home_answers ORDER BY shape;
SELECT pdb_cypher('MATCH (n:PtHome {id: 5}) SET n.lat = "north"') IS NOT NULL AS set_text;
SELECT * FROM public.pt_home_answers ORDER BY shape;
SELECT pdb_cypher('MATCH (n:PtHome {id: 5}) SET n.lat = 95') IS NOT NULL AS set_past_pole;
SELECT * FROM public.pt_home_answers ORDER BY shape;
DROP VIEW public.pt_home_answers;
DROP FUNCTION public.pt_home_unpushed(text);
DROP FUNCTION public.pt_home(text);
SELECT pdb_cypher('MATCH (n:PtHome) DETACH DELETE n') IS NOT NULL AS removed;

-- ==============================================================================
-- A geospatial pre-filter reads the node through the alias each statement
-- gives it.  The planner records the coordinate range a predicate implies
-- on the variable's scan or on the hop binding it, and the scan, the
-- scan-and-hop fusion (source and destination), the hop's own statement and
-- the multi-hop collapse each render it under their own alias.  Each answer
-- is compared with the same question in plain SQL over the tables (the box
-- test and the haversine distance as the Cypher functions compute them), at
-- the defaults and with the pushdown off, on the whole graph, under a row
-- security policy hiding a node and after a node leaves the default graph.
-- The shapes include a box across the antimeridian, a radius across it, a
-- radius around a pole, a Cartesian radius, a latitude stored with more
-- digits than a double holds on the box's edge (the function compares the
-- rounded double), and a hop reaching a node with no latitude, which is
-- nowhere.
-- ==============================================================================
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
SET client_min_messages = warning;
\i :test_store_build_file
RESET client_min_messages;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9630101, 'W630GA', ARRAY['W630GA'], '{"lat": 11, "lon": 21}'),
    (9630102, 'W630GB', ARRAY['W630GB'], '{"lat": 13, "lon": 23}'),
    (9630103, 'W630GB', ARRAY['W630GB'], '{"lat": 14, "lon": 24}'),
    (9630104, 'W630GB', ARRAY['W630GB'], '{"lat": 13.2, "lon": 22.8}'),
    (9630105, 'W630GB', ARRAY['W630GB'], '{"lat": 10, "lon": 179.9}'),
    (9630106, 'W630GB', ARRAY['W630GB'], '{"lat": 10, "lon": -179.9}'),
    (9630107, 'W630GB', ARRAY['W630GB'], '{"lat": 89.9, "lon": 0}'),
    (9630108, 'W630GB', ARRAY['W630GB'], '{"lat": 89.9, "lon": 179}'),
    (9630109, 'W630GX', ARRAY['W630GX'], '{"lat": null, "lon": 23}'),
    (9630110, 'W630GC', ARRAY['W630GC'], '{"x": 50, "y": 50}'),
    (9630111, 'W630GC', ARRAY['W630GC'], '{"x": 0.5, "y": -0.5}'),
    (9630112, 'W630GC', ARRAY['W630GC'], '{"x": 90, "y": 90}'),
    (9630113, 'W630GB', ARRAY['W630GB'], '{"lat": 13.50000000000000001, "lon": 23}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (9630121, 9630101, 9630102, 'W630GR'), (9630122, 9630101, 9630103, 'W630GR'),
    (9630123, 9630101, 9630104, 'W630GR'), (9630124, 9630101, 9630105, 'W630GR'),
    (9630125, 9630101, 9630106, 'W630GR'), (9630126, 9630103, 9630102, 'W630GR'),
    (9630127, 9630103, 9630104, 'W630GR'), (9630128, 9630102, 9630107, 'W630GR'),
    (9630129, 9630104, 9630108, 'W630GR'), (9630130, 9630101, 9630103, 'W630GS'),
    (9630131, 9630101, 9630102, 'W630GS'), (9630132, 9630101, 9630109, 'W630GR'),
    (9630133, 9630101, 9630113, 'W630GR');
SELECT public.test_store_build() IS NOT NULL AS w630g_built;

-- The box test and the distance as func_point_within_bbox and func_distance
-- compute them (on doubles), over the nodes in the default graph the
-- session can see.
CREATE FUNCTION public.w630g_in_box(lat float8, lon float8, lllat float8,
    lllon float8, urlat float8, urlon float8) RETURNS boolean
LANGUAGE sql IMMUTABLE AS $f$
    SELECT lat BETWEEN lllat AND urlat
       AND CASE WHEN lllon <= urlon THEN lon BETWEEN lllon AND urlon
                ELSE lon >= lllon OR lon <= urlon END
$f$;
CREATE FUNCTION public.w630g_dist(lat1 float8, lon1 float8, lat2 float8, lon2 float8)
RETURNS float8 LANGUAGE sql IMMUTABLE AS $f$
    SELECT 6371000.0 * 2 * atan2(sqrt(a), sqrt(1 - a))
      FROM (SELECT sin(radians(lat2 - lat1) / 2) ^ 2
                 + cos(radians(lat1)) * cos(radians(lat2)) * sin(radians(lon2 - lon1) / 2) ^ 2 AS a) s
$f$;
CREATE FUNCTION public.w630g_nodes(p_label text) RETURNS TABLE (id bigint, lat numeric, lon numeric)
LANGUAGE sql AS $f$
    SELECT n.node_id,
           CASE WHEN jsonb_typeof(n.properties->'lat') = 'number' THEN (n.properties->>'lat')::numeric END,
           CASE WHEN jsonb_typeof(n.properties->'lon') = 'number' THEN (n.properties->>'lon')::numeric END
      FROM plexaridb.pdb_nodes n
     WHERE n.in_default AND p_label = ANY (n.node_labels)
$f$;
CREATE FUNCTION public.w630g_hops(p_type text) RETURNS TABLE (src bigint, dst bigint)
LANGUAGE sql AS $f$
    SELECT e.from_node, e.to_node
      FROM plexaridb.pdb_edges e
      JOIN plexaridb.pdb_nodes a ON a.node_id = e.from_node AND a.in_default
      JOIN plexaridb.pdb_nodes b ON b.node_id = e.to_node AND b.in_default
     WHERE e.edge_type = p_type
$f$;
CREATE FUNCTION public.w630g_ids(ids bigint[]) RETURNS text
LANGUAGE sql IMMUTABLE AS $f$
    SELECT coalesce(string_agg(format('{"v": %s}', i), ' ' ORDER BY format('{"v": %s}', i)), '')
      FROM unnest(ids) i
$f$;
CREATE FUNCTION public.w630g_cypher(p_q text) RETURNS text
LANGUAGE sql AS $f$
    SELECT coalesce(string_agg(r::text, ' ' ORDER BY r::text), '')
      FROM plexaridb.pdb_cypher(p_q) r
$f$;
CREATE FUNCTION public.w630g_cypher_unpushed(p_q text) RETURNS text
LANGUAGE sql
SET plexaridb.optimizer_predicate_pushdown = off
AS $f$
    SELECT public.w630g_cypher(p_q)
$f$;
CREATE FUNCTION public.w630g_cypher_unfused(p_q text) RETURNS text
LANGUAGE sql
SET plexaridb.scan_expand_fusion = off
AS $f$
    SELECT public.w630g_cypher(p_q)
$f$;
CREATE FUNCTION public.w630g_shapes(OUT shape text, OUT cypher text, OUT reference text)
RETURNS SETOF record LANGUAGE sql AS $f$
    SELECT 'scan, box',
        'MATCH (b:W630GB) WHERE point.withinBBox(point({latitude: b.lat, longitude: b.lon}), point({latitude: 12.5, longitude: 22.5}), point({latitude: 13.5, longitude: 23.5})) RETURN id(b) AS v',
        public.w630g_ids(ARRAY(SELECT id FROM public.w630g_nodes('W630GB')
            WHERE public.w630g_in_box(lat, lon, 12.5, 22.5, 13.5, 23.5)))
    UNION ALL
    SELECT 'scan, box, count',
        'MATCH (b:W630GB) WHERE point.withinBBox(point({latitude: b.lat, longitude: b.lon}), point({latitude: 12.5, longitude: 22.5}), point({latitude: 13.5, longitude: 23.5})) RETURN count(*) AS v',
        (SELECT format('{"v": %s}', count(*)) FROM public.w630g_nodes('W630GB')
            WHERE public.w630g_in_box(lat, lon, 12.5, 22.5, 13.5, 23.5))
    UNION ALL
    SELECT 'scan, box, grouped',
        'MATCH (b:W630GB) WHERE point.withinBBox(point({latitude: b.lat, longitude: b.lon}), point({latitude: 12.5, longitude: 22.5}), point({latitude: 13.5, longitude: 23.5})) RETURN b.lon AS k, count(*) AS v',
        (SELECT coalesce(string_agg(t, ' ' ORDER BY t), '') FROM (
            SELECT format('{"k": %s, "v": %s}', lon, count(*)) AS t FROM public.w630g_nodes('W630GB')
             WHERE public.w630g_in_box(lat, lon, 12.5, 22.5, 13.5, 23.5) GROUP BY lon) g)
    UNION ALL
    SELECT 'hop, destination box',
        'MATCH (a:W630GA)-[:W630GR]->(b) WHERE point.withinBBox(point({latitude: b.lat, longitude: b.lon}), point({latitude: 12.5, longitude: 22.5}), point({latitude: 13.5, longitude: 23.5})) RETURN id(b) AS v',
        public.w630g_ids(ARRAY(SELECT h.dst FROM public.w630g_hops('W630GR') h
            JOIN public.w630g_nodes('W630GA') a ON a.id = h.src
            JOIN public.w630g_nodes('W630GB') b ON b.id = h.dst
            WHERE public.w630g_in_box(b.lat, b.lon, 12.5, 22.5, 13.5, 23.5)))
    UNION ALL
    SELECT 'hop, destination box, count',
        'MATCH (a:W630GA)-[:W630GR]->(b) WHERE point.withinBBox(point({latitude: b.lat, longitude: b.lon}), point({latitude: 12.5, longitude: 22.5}), point({latitude: 13.5, longitude: 23.5})) RETURN count(*) AS v',
        (SELECT format('{"v": %s}', count(*)) FROM public.w630g_hops('W630GR') h
            JOIN public.w630g_nodes('W630GA') a ON a.id = h.src
            JOIN public.w630g_nodes('W630GB') b ON b.id = h.dst
            WHERE public.w630g_in_box(b.lat, b.lon, 12.5, 22.5, 13.5, 23.5))
    UNION ALL
    SELECT 'hop, source box',
        'MATCH (a:W630GB)-[:W630GR]->(b) WHERE point.withinBBox(point({latitude: a.lat, longitude: a.lon}), point({latitude: 12.5, longitude: 22.5}), point({latitude: 14.5, longitude: 24.5})) RETURN id(b) AS v',
        public.w630g_ids(ARRAY(SELECT h.dst FROM public.w630g_hops('W630GR') h
            JOIN public.w630g_nodes('W630GB') a ON a.id = h.src
            WHERE public.w630g_in_box(a.lat, a.lon, 12.5, 22.5, 14.5, 24.5)))
    UNION ALL
    SELECT 'hop, source box, count',
        'MATCH (a:W630GB)-[:W630GR]->(b) WHERE point.withinBBox(point({latitude: a.lat, longitude: a.lon}), point({latitude: 12.5, longitude: 22.5}), point({latitude: 14.5, longitude: 24.5})) RETURN count(*) AS v',
        (SELECT format('{"v": %s}', count(*)) FROM public.w630g_hops('W630GR') h
            JOIN public.w630g_nodes('W630GB') a ON a.id = h.src
            WHERE public.w630g_in_box(a.lat, a.lon, 12.5, 22.5, 14.5, 24.5))
    UNION ALL
    SELECT 'two hops, last box',
        'MATCH (x:W630GA)-[:W630GS]->(a)-[:W630GR]->(b) WHERE point.withinBBox(point({latitude: b.lat, longitude: b.lon}), point({latitude: 12.5, longitude: 22.5}), point({latitude: 13.5, longitude: 23.5})) RETURN id(b) AS v',
        public.w630g_ids(ARRAY(SELECT r.dst FROM public.w630g_hops('W630GS') s
            JOIN public.w630g_hops('W630GR') r ON r.src = s.dst
            JOIN public.w630g_nodes('W630GA') x ON x.id = s.src
            JOIN public.w630g_nodes('W630GB') b ON b.id = r.dst
            WHERE public.w630g_in_box(b.lat, b.lon, 12.5, 22.5, 13.5, 23.5)))
    UNION ALL
    SELECT 'box across the antimeridian',
        'MATCH (b:W630GB) WHERE point.withinBBox(point({latitude: b.lat, longitude: b.lon}), point({latitude: 0, longitude: 170}), point({latitude: 20, longitude: -170})) RETURN id(b) AS v',
        public.w630g_ids(ARRAY(SELECT id FROM public.w630g_nodes('W630GB')
            WHERE public.w630g_in_box(lat, lon, 0, 170, 20, -170)))
    UNION ALL
    SELECT 'radius across the antimeridian',
        'MATCH (a:W630GA)-[:W630GR]->(b) WHERE point.withinDistance(point({latitude: b.lat, longitude: b.lon}), point({latitude: 10, longitude: 179.95}), 50000) RETURN id(b) AS v',
        public.w630g_ids(ARRAY(SELECT h.dst FROM public.w630g_hops('W630GR') h
            JOIN public.w630g_nodes('W630GA') a ON a.id = h.src
            JOIN public.w630g_nodes('W630GB') b ON b.id = h.dst
            WHERE public.w630g_dist(b.lat, b.lon, 10, 179.95) <= 50000))
    UNION ALL
    SELECT 'radius around a pole',
        'MATCH (b:W630GB) WHERE distance(point({latitude: b.lat, longitude: b.lon}), point({latitude: 89.95, longitude: 90})) < 50000 RETURN id(b) AS v',
        public.w630g_ids(ARRAY(SELECT id FROM public.w630g_nodes('W630GB')
            WHERE public.w630g_dist(lat, lon, 89.95, 90) < 50000))
    UNION ALL
    SELECT 'scan, box beside a pushed comparison',
        'MATCH (b:W630GB) WHERE b.lon > 0 AND point.withinBBox(point({latitude: b.lat, longitude: b.lon}), point({latitude: 12.5, longitude: 22.5}), point({latitude: 13.5, longitude: 23.5})) RETURN id(b) AS v',
        public.w630g_ids(ARRAY(SELECT id FROM public.w630g_nodes('W630GB')
            WHERE lon > 0 AND public.w630g_in_box(lat, lon, 12.5, 22.5, 13.5, 23.5)))
    UNION ALL
    SELECT 'two hops, first box',
        'MATCH (x:W630GA)-[:W630GS]->(a)-[:W630GR]->(b) WHERE point.withinBBox(point({latitude: a.lat, longitude: a.lon}), point({latitude: 12.5, longitude: 22.5}), point({latitude: 13.5, longitude: 23.5})) RETURN id(b) AS v',
        public.w630g_ids(ARRAY(SELECT r.dst FROM public.w630g_hops('W630GS') s
            JOIN public.w630g_hops('W630GR') r ON r.src = s.dst
            JOIN public.w630g_nodes('W630GA') x ON x.id = s.src
            JOIN public.w630g_nodes('W630GB') a ON a.id = s.dst
            WHERE public.w630g_in_box(a.lat, a.lon, 12.5, 22.5, 13.5, 23.5)))
    UNION ALL
    SELECT 'hop, any label, box',
        'MATCH (a:W630GA)-[:W630GR]->(b) WHERE point.withinBBox(point({latitude: b.lat, longitude: b.lon}), point({latitude: -1, longitude: 22.5}), point({latitude: 13.5, longitude: 23.5})) RETURN id(b) AS v',
        public.w630g_ids(ARRAY(SELECT h.dst FROM public.w630g_hops('W630GR') h
            JOIN public.w630g_nodes('W630GA') a ON a.id = h.src
            JOIN plexaridb.pdb_nodes b ON b.node_id = h.dst
            WHERE public.w630g_in_box(
                (b.properties->>'lat')::float8, (b.properties->>'lon')::float8,
                -1, 22.5, 13.5, 23.5)))
    UNION ALL
    SELECT 'radius across the antimeridian, x and y with crs',
        'MATCH (a:W630GA)-[:W630GR]->(b) WHERE point.withinDistance(point({x: b.lon, y: b.lat, crs: "wgs-84"}), point({x: 179.95, y: 10, srid: 4326}), 50000) RETURN id(b) AS v',
        public.w630g_ids(ARRAY(SELECT h.dst FROM public.w630g_hops('W630GR') h
            JOIN public.w630g_nodes('W630GA') a ON a.id = h.src
            JOIN public.w630g_nodes('W630GB') b ON b.id = h.dst
            WHERE public.w630g_dist(b.lat, b.lon, 10, 179.95) <= 50000))
    UNION ALL
    SELECT 'scan, box, x and y with srid',
        'MATCH (b:W630GB) WHERE point.withinBBox(point({x: b.lon, y: b.lat, srid: 4326}), point({latitude: 12.5, longitude: 22.5}), point({x: 23.5, y: 13.5, crs: "WGS-84"})) RETURN id(b) AS v',
        public.w630g_ids(ARRAY(SELECT id FROM public.w630g_nodes('W630GB')
            WHERE public.w630g_in_box(lat, lon, 12.5, 22.5, 13.5, 23.5)))
    UNION ALL
    SELECT 'Cartesian radius',
        'MATCH (c:W630GC) WHERE distance(point({x: c.x, y: c.y}), point({x: 0, y: 0})) < 100 RETURN id(c) AS v',
        public.w630g_ids(ARRAY(SELECT n.node_id FROM plexaridb.pdb_nodes n
            WHERE n.in_default AND 'W630GC' = ANY (n.node_labels)
              AND sqrt((n.properties->>'x')::float8 ^ 2 + (n.properties->>'y')::float8 ^ 2) < 100))
$f$;
CREATE FUNCTION public.w630g_probes(OUT shape text, OUT cypher text, OUT agrees boolean,
    OUT unpushed_agrees boolean, OUT unfused_agrees boolean)
RETURNS SETOF record LANGUAGE sql AS $f$
    SELECT s.shape, a.v, a.v = s.reference,
           public.w630g_cypher_unpushed(s.cypher) = s.reference,
           public.w630g_cypher_unfused(s.cypher) = s.reference
      FROM public.w630g_shapes() s
      CROSS JOIN LATERAL (SELECT public.w630g_cypher(s.cypher) AS v) a
$f$;

SELECT * FROM public.w630g_probes() ORDER BY shape;

SET client_min_messages TO warning;
DROP ROLE IF EXISTS pdb_test_w630g;
RESET client_min_messages;
CREATE ROLE pdb_test_w630g;
GRANT USAGE ON SCHEMA plexaridb TO pdb_test_w630g;
GRANT SELECT ON ALL TABLES IN SCHEMA plexaridb TO pdb_test_w630g;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA plexaridb TO pdb_test_w630g;
ALTER TABLE pdb_nodes ENABLE ROW LEVEL SECURITY;
CREATE POLICY w630g_all ON pdb_nodes USING (true);
CREATE POLICY w630g_hide ON pdb_nodes AS RESTRICTIVE USING (node_id <> 9630104);
SET ROLE pdb_test_w630g;
SELECT * FROM public.w630g_probes() ORDER BY shape;
RESET ROLE;
DROP POLICY w630g_all ON pdb_nodes;
DROP POLICY w630g_hide ON pdb_nodes;
ALTER TABLE pdb_nodes DISABLE ROW LEVEL SECURITY;
REVOKE ALL ON ALL TABLES IN SCHEMA plexaridb FROM pdb_test_w630g;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA plexaridb FROM pdb_test_w630g;
REVOKE ALL ON SCHEMA plexaridb FROM pdb_test_w630g;
DROP ROLE pdb_test_w630g;

UPDATE pdb_nodes SET in_default = false WHERE node_id = 9630102;
SELECT count(*) AS w630g_marker FROM pdb_default_graph_partial;
SELECT * FROM public.w630g_probes() ORDER BY shape;

DROP FUNCTION public.w630g_probes();
DROP FUNCTION public.w630g_shapes();
DROP FUNCTION public.w630g_cypher_unfused(text);
DROP FUNCTION public.w630g_cypher_unpushed(text);
DROP FUNCTION public.w630g_cypher(text);
DROP FUNCTION public.w630g_ids(bigint[]);
DROP FUNCTION public.w630g_hops(text);
DROP FUNCTION public.w630g_nodes(text);
DROP FUNCTION public.w630g_dist(float8, float8, float8, float8);
DROP FUNCTION public.w630g_in_box(float8, float8, float8, float8, float8, float8);
DELETE FROM pdb_edges WHERE edge_type IN ('W630GR', 'W630GS');
DELETE FROM pdb_nodes WHERE node_type IN ('W630GA', 'W630GB', 'W630GX', 'W630GC');
