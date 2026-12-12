-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- plexaridb_geojson.sql
-- Verifies: GeoJSON functions and spatial predicates
--
-- Functions tested:
--   toGeoJSON(point) - Convert point to GeoJSON format
--   fromGeoJSON(geojson) - Convert GeoJSON Point to PlexariDB point
--   geo.contains(polygon, point) - Point-in-polygon test
--   geo.intersects(polygon1, polygon2) - Polygon intersection test

-- Setup
CREATE EXTENSION IF NOT EXISTS plexaridb;

-- Create test data
SELECT pdb_create_node(96001, 'Place', '{"name": "NYC", "lat": 40.7128, "lon": -74.0060}'::jsonb);
SELECT pdb_create_node(96002, 'Place', '{"name": "LA", "lat": 34.0522, "lon": -118.2437}'::jsonb);
SELECT pdb_create_node(96003, 'Place', '{"name": "Chicago", "lat": 41.8781, "lon": -87.6298}'::jsonb);

-- ============================================================
-- 1. toGeoJSON - WGS-84 point to GeoJSON
-- ============================================================
SELECT pdb_cypher('
  RETURN toGeoJSON(point({latitude: 40.7128, longitude: -74.0060})) AS g
');

-- ============================================================
-- 2. toGeoJSON - Cartesian point to GeoJSON
-- ============================================================
SELECT pdb_cypher('
  RETURN toGeoJSON(point({x: 3.0, y: 4.0})) AS g
');

-- ============================================================
-- 3. toGeoJSON - null returns null
-- ============================================================
SELECT pdb_cypher('
  RETURN toGeoJSON(null) AS g
');

-- ============================================================
-- 4. fromGeoJSON - GeoJSON Point to PlexariDB point
-- ============================================================
SELECT pdb_cypher('
  RETURN fromGeoJSON({type: "Point", coordinates: [-74.006, 40.7128]}) AS p
');

-- ============================================================
-- 5. fromGeoJSON - null returns null
-- ============================================================
SELECT pdb_cypher('
  RETURN fromGeoJSON(null) AS p
');

-- ============================================================
-- 6. Round-trip: point -> toGeoJSON -> fromGeoJSON
-- ============================================================
SELECT pdb_cypher('
  WITH point({latitude: 51.5074, longitude: -0.1278}) AS london
  RETURN fromGeoJSON(toGeoJSON(london)) AS roundtrip
');

-- ============================================================
-- 7. geo.contains - point inside triangle (Cartesian)
-- ============================================================
SELECT pdb_cypher('
  WITH point({x: 0.0, y: 0.0}) AS p1,
       point({x: 10.0, y: 0.0}) AS p2,
       point({x: 5.0, y: 10.0}) AS p3,
       point({x: 5.0, y: 3.0}) AS pt
  RETURN geo.contains([p1, p2, p3], pt) AS inside
');

-- ============================================================
-- 8. geo.contains - point outside triangle
-- ============================================================
SELECT pdb_cypher('
  WITH point({x: 0.0, y: 0.0}) AS p1,
       point({x: 10.0, y: 0.0}) AS p2,
       point({x: 5.0, y: 10.0}) AS p3,
       point({x: 20.0, y: 5.0}) AS pt
  RETURN geo.contains([p1, p2, p3], pt) AS inside
');

-- ============================================================
-- 9. geo.contains - point inside square
-- ============================================================
SELECT pdb_cypher('
  WITH point({x: 0.0, y: 0.0}) AS p1,
       point({x: 10.0, y: 0.0}) AS p2,
       point({x: 10.0, y: 10.0}) AS p3,
       point({x: 0.0, y: 10.0}) AS p4,
       point({x: 5.0, y: 5.0}) AS pt
  RETURN geo.contains([p1, p2, p3, p4], pt) AS inside
');

-- ============================================================
-- 10. geo.contains - null returns null
-- ============================================================
SELECT pdb_cypher('
  RETURN geo.contains(null, point({x: 0.0, y: 0.0})) AS r
');

-- ============================================================
-- 11. geo.contains - WGS-84 polygon (Manhattan bounding area)
-- ============================================================
SELECT pdb_cypher('
  WITH point({latitude: 40.70, longitude: -74.02}) AS sw,
       point({latitude: 40.70, longitude: -73.97}) AS se,
       point({latitude: 40.80, longitude: -73.97}) AS ne,
       point({latitude: 40.80, longitude: -74.02}) AS nw,
       point({latitude: 40.758, longitude: -73.9855}) AS times_sq
  RETURN geo.contains([sw, se, ne, nw], times_sq) AS in_manhattan
');

-- ============================================================
-- 12. geo.intersects - overlapping triangles
-- ============================================================
SELECT pdb_cypher('
  WITH point({x: 0.0, y: 0.0}) AS a1,
       point({x: 10.0, y: 0.0}) AS a2,
       point({x: 5.0, y: 10.0}) AS a3,
       point({x: 3.0, y: 2.0}) AS b1,
       point({x: 8.0, y: 2.0}) AS b2,
       point({x: 5.0, y: 8.0}) AS b3
  RETURN geo.intersects([a1, a2, a3], [b1, b2, b3]) AS overlap
');

-- ============================================================
-- 13. geo.intersects - non-overlapping polygons
-- ============================================================
SELECT pdb_cypher('
  WITH point({x: 0.0, y: 0.0}) AS a1,
       point({x: 5.0, y: 0.0}) AS a2,
       point({x: 5.0, y: 5.0}) AS a3,
       point({x: 0.0, y: 5.0}) AS a4,
       point({x: 20.0, y: 20.0}) AS b1,
       point({x: 25.0, y: 20.0}) AS b2,
       point({x: 25.0, y: 25.0}) AS b3,
       point({x: 20.0, y: 25.0}) AS b4
  RETURN geo.intersects([a1, a2, a3, a4], [b1, b2, b3, b4]) AS overlap
');

-- ============================================================
-- 14. geo.intersects - null returns null
-- ============================================================
SELECT pdb_cypher('
  RETURN geo.intersects(null, null) AS r
');

-- ============================================================
-- 15. Graph query: find places in bounding polygon
-- ============================================================
SELECT pdb_cypher('
  WITH point({latitude: 34.0, longitude: -119.0}) AS sw,
       point({latitude: 34.0, longitude: -73.0}) AS se,
       point({latitude: 42.0, longitude: -73.0}) AS ne,
       point({latitude: 42.0, longitude: -119.0}) AS nw
  MATCH (p:Place)
  WITH p, [sw, se, ne, nw] AS region,
       point({latitude: p.lat, longitude: p.lon}) AS loc
  WHERE geo.contains(region, loc)
  RETURN p.name AS city ORDER BY city
');

-- ============================================================
-- 16. Graph query: toGeoJSON on node locations
-- ============================================================
SELECT pdb_cypher('
  MATCH (p:Place)
  WITH p, toGeoJSON(point({latitude: p.lat, longitude: p.lon})) AS geojson
  RETURN p.name AS name, geojson.type AS type
  ORDER BY name
');

-- ==============================================================================
-- GeoJSON polygon/bbox/linestring functions
-- ==============================================================================
SELECT pdb_geojson_valid('{"type": "Point", "coordinates": [1.0, 2.0]}');
SELECT pdb_geojson_valid('{"coordinates": [1.0, 2.0]}');
SELECT pdb_geojson_valid('{"type": "Bogus"}');
SELECT pdb_geojson_valid('{"type": "Polygon", "coordinates": [[[0,0],[1,0],[1,1],[0,1],[0,0]]]}');
SELECT pdb_geojson_bbox('{"type": "LineString", "coordinates": [[0,0],[10,5],[3,8]]}');
SELECT pdb_geojson_bbox('{"type": "Point", "coordinates": [5, 10]}');
SELECT pdb_point_in_bbox(5.0, 5.0, '[0, 0, 10, 10]'::jsonb);
SELECT pdb_point_in_bbox(15.0, 5.0, '[0, 0, 10, 10]'::jsonb);
SELECT pdb_geojson_length_km('{"type": "LineString", "coordinates": [[-73.935,40.730],[-118.243,34.052]]}') > 3000 AS nyc_la_over_3000km;

-- closest point functions
SELECT (pdb_closest_point(0, 0, '{"type":"Point","coordinates":[0,0]}'))::jsonb->>'type' AS closest_type;
SELECT pdb_closest_point_distance(0, 0, '{"type":"Point","coordinates":[0,0]}') AS closest_dist_zero;
SELECT pdb_closest_point_distance(-73.9, 40.7, '{"type":"LineString","coordinates":[[-74.0,40.7],[-73.8,40.8]]}') > 0 AS closest_line_positive;
-- A geometry type GeoJSON does not define is refused, not answered NULL.
SELECT pdb_closest_point_distance(0, 0, '{"type":"Unknown","coordinates":[]}');


-- The bounding box covers every part, ring and member, not the first
-- point of each part.
SELECT pdb_geojson_bbox('{"type": "MultiLineString", "coordinates": [[[0,0],[1,5]], [[-3,2],[4,-1]]]}') AS multiline_box;
SELECT pdb_geojson_bbox('{"type": "MultiPolygon", "coordinates": [[[[0,0],[2,0],[2,2],[0,0]]], [[[10,10],[12,10],[12,13],[10,10]]]]}') AS multipolygon_box;
SELECT pdb_geojson_bbox('{"type": "MultiPoint", "coordinates": [[1,1],[-2,7]]}') AS multipoint_box;
SELECT pdb_geojson_bbox('{"type": "GeometryCollection", "geometries": [{"type": "Point", "coordinates": [-5,1]}, {"type": "LineString", "coordinates": [[0,0],[3,7]]}]}') AS collection_box;
SELECT pdb_geojson_bbox('{"type": "Feature", "geometry": {"type": "Point", "coordinates": [1,2]}, "properties": {}}') AS feature_box;
SELECT pdb_geojson_bbox('{"type": "LineString", "coordinates": []}') AS empty_line_box;

-- The nearest vertex is looked for on every ring: (4, 4) is a corner of
-- the hole, so the distance is 0 and the hole's corner is the answer.
SELECT pdb_closest_point_distance(4, 4, '{"type":"Polygon","coordinates":[[[0,0],[10,0],[10,10],[0,10],[0,0]],[[4,4],[6,4],[6,6],[4,6],[4,4]]]}') AS hole_corner_dist;
SELECT pdb_closest_point(4.1, 4.1, '{"type":"Polygon","coordinates":[[[0,0],[10,0],[10,10],[0,10],[0,0]],[[4,4],[6,4],[6,6],[4,6],[4,4]]]}')->'coordinates' AS hole_corner;

-- The Cypher geometry functions read every ring and every polygon: a
-- hole takes its area away, moves the centroid and adds its length to the
-- perimeter; a MultiPolygon's polygons all count.
SELECT pdb_cypher($$
  WITH {type: 'Polygon', coordinates: [[[0,0],[4,0],[4,4],[0,4],[0,0]]]} AS solid,
       {type: 'Polygon', coordinates: [[[0,0],[4,0],[4,4],[0,4],[0,0]], [[1,1],[2,1],[2,2],[1,2],[1,1]]]} AS holed,
       {type: 'Polygon', coordinates: [[[1,1],[2,1],[2,2],[1,2],[1,1]]]} AS hole
  RETURN round(geo.area(holed) / geo.area(solid) * 10000) / 10000 AS area_ratio,
         round(geo.centroid(holed).longitude * 10000) / 10000 AS centroid_lon,
         round(geo.centroid(holed).latitude * 10000) / 10000 AS centroid_lat,
         round(geo.perimeter(holed) - geo.perimeter(solid) - geo.perimeter(hole)) AS perimeter_gap
$$);
SELECT pdb_cypher($$
  WITH {type: 'MultiPolygon', coordinates: [[[[0,0],[1,0],[1,1],[0,1],[0,0]]], [[[10,0],[11,0],[11,1],[10,1],[10,0]]]]} AS two,
       {type: 'Polygon', coordinates: [[[0,0],[1,0],[1,1],[0,1],[0,0]]]} AS one
  RETURN round(geo.area(two) / geo.area(one) * 10000) / 10000 AS multi_area_ratio,
         round(geo.centroid(two).longitude * 10000) / 10000 AS multi_centroid_lon,
         round(geo.perimeter(two) / geo.perimeter(one) * 10000) / 10000 AS multi_perimeter_ratio
$$);
-- A polygon lying wholly in another's hole does not meet it; a
-- MultiPolygon meets a polygon one of its parts overlaps.
SELECT pdb_cypher($$
  WITH {type: 'Polygon', coordinates: [[[0,0],[10,0],[10,10],[0,10],[0,0]], [[2,2],[8,2],[8,8],[2,8],[2,2]]]} AS frame,
       {type: 'Polygon', coordinates: [[[4,4],[5,4],[5,5],[4,5],[4,4]]]} AS inner,
       {type: 'MultiPolygon', coordinates: [[[[20,20],[21,20],[21,21],[20,21],[20,20]]], [[[9,9],[11,9],[11,11],[9,11],[9,9]]]]} AS pair
  RETURN geo.intersects(frame, inner) AS in_the_hole,
         geo.intersects(frame, pair) AS multi_meets
$$);
-- A geometry that is no polygon is refused, naming the function.
SELECT pdb_cypher($$ RETURN geo.area({type: 'Point', coordinates: [1, 2]}) AS a $$);

-- coordinate parsing and formatting
SELECT format FROM pdb_parse_coordinates('40.7128, -74.0060');
SELECT round(latitude::numeric, 4) AS lat FROM pdb_parse_coordinates('40.7128, -74.0060');
SELECT pdb_format_dms(40.7128, -74.006) LIKE '%°%' AS has_degree;
SELECT pdb_format_dms(40.7128, -74.006) LIKE '%N%' AS has_north;
SELECT pdb_geojson_point(40.7128, -74.006)->>'type' AS point_type;
SELECT round(latitude::numeric, 4) AS roundtrip_lat FROM pdb_geojson_to_latlon(pdb_geojson_point(40.7128, -74.006));

-- haversine distance
SELECT round(pdb_haversine_km(40.7128, -74.006, 34.0522, -118.2437)::numeric, 0) BETWEEN 3900 AND 4000 AS nyc_la_distance;
SELECT pdb_haversine_km(0, 0, 0, 0) AS same_point_zero;

-- The shared helpers the functions above call: the argument check passes
-- a geometry of an accepted type through unchanged, and the position walk
-- reads every position of a collection, nested ones included.
SELECT _pdb_require_geojson('{"type": "Point", "coordinates": [1, 2]}'::jsonb, 'g', ARRAY['Point']) ->> 'type' AS checked_type;
SELECT count(*) AS positions, min(lon) AS min_lon, max(lat) AS max_lat
  FROM _pdb_geojson_positions('{"type": "GeometryCollection", "geometries": [
          {"type": "Point", "coordinates": [1, 2]},
          {"type": "MultiLineString", "coordinates": [[[3, 4], [5, 6]], [[-7, 8]]]}]}'::jsonb);

-- Cleanup
