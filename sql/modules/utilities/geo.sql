-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0
--
-- geo.sql -- Geospatial helpers: coordinate parsing, GeoJSON, distances and radius
-- searches over node properties.

-- ============================================================================

-- Geospatial Format Support

-- ============================================================================

-- A GeoJSON argument, checked before a function reads its coordinates: a
-- value that is not GeoJSON, or a geometry the function does not handle,
-- reads as NULL coordinates and would come back as NULL or 0 as though it
-- were an answer.  The value comes back unchanged when it is a valid
-- GeoJSON geometry of one of p_types (any type when p_types is NULL); NULL
-- comes back as NULL; anything else is refused, naming the argument.
CREATE OR REPLACE FUNCTION _pdb_require_geojson(p_value JSONB, p_name TEXT, p_types TEXT[])
RETURNS JSONB
LANGUAGE plpgsql IMMUTABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF p_value IS NULL THEN
        RETURN NULL;
    END IF;
    PERFORM pdb_json_require(p_value, 'object', p_name);
    IF NOT pdb_geojson_valid(p_value) THEN
        RAISE EXCEPTION '% must be a GeoJSON geometry, not %', p_name, p_value
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF p_types IS NOT NULL AND NOT (p_value->>'type' = ANY (p_types)) THEN
        RAISE EXCEPTION '% must be a GeoJSON %, not a %', p_name,
                        array_to_string(p_types, ' or '), p_value->>'type'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    RETURN p_value;
END
$$;

-- Every position of a GeoJSON value, as (lon, lat) and the position
-- itself: each point of each
-- part of a Multi* geometry, each ring of each polygon, each member of a
-- GeometryCollection, and the geometry of each Feature.  The bounding box
-- and the nearest-vertex functions read their argument through this, so
-- no part, ring or member is skipped.
CREATE OR REPLACE FUNCTION _pdb_geojson_positions(p_geojson JSONB)
RETURNS TABLE(lon DOUBLE PRECISION, lat DOUBLE PRECISION, pos JSONB)
LANGUAGE sql IMMUTABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    WITH RECURSIVE geoms(geom) AS (
        SELECT p_geojson
        UNION ALL
        SELECT m.member
          FROM geoms g,
               LATERAL (SELECT e AS member
                          FROM jsonb_array_elements(
                                   CASE g.geom->>'type'
                                       WHEN 'GeometryCollection' THEN g.geom->'geometries'
                                       WHEN 'FeatureCollection' THEN g.geom->'features'
                                       WHEN 'Feature' THEN jsonb_build_array(g.geom->'geometry')
                                   END) e
                         WHERE jsonb_typeof(e) = 'object') m
    ), arrays(arr) AS (
        SELECT geom->'coordinates' FROM geoms
         WHERE jsonb_typeof(geom->'coordinates') = 'array'
        UNION ALL
        SELECT e
          FROM arrays a, jsonb_array_elements(a.arr) e
         WHERE jsonb_typeof(a.arr->0) = 'array' AND jsonb_typeof(e) = 'array'
    )
    SELECT (arr->>0)::double precision, (arr->>1)::double precision, arr
      FROM arrays
     WHERE jsonb_typeof(arr->0) = 'number'
$$;

-- Parse lat/lng from various formats
CREATE OR REPLACE FUNCTION pdb_parse_coordinates(p_input TEXT)
RETURNS TABLE(latitude FLOAT, longitude FLOAT, format TEXT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_parts TEXT[];
    v_lat FLOAT;
    v_lng FLOAT;
    v_fmt TEXT;
BEGIN
    -- Try decimal degrees: "40.7128, -74.0060"
    IF p_input ~ '^\s*-?[0-9]+\.?[0-9]*\s*,\s*-?[0-9]+\.?[0-9]*\s*$' THEN
        v_parts := string_to_array(replace(p_input, ' ', ''), ',');
        v_lat := v_parts[1]::FLOAT;
        v_lng := v_parts[2]::FLOAT;
        v_fmt := 'decimal';
        IF v_lat BETWEEN -90 AND 90 AND v_lng BETWEEN -180 AND 180 THEN
            latitude := v_lat;
            longitude := v_lng;
            format := v_fmt;
            RETURN NEXT;
        END IF;
    END IF;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Format coordinates as DMS string
CREATE OR REPLACE FUNCTION pdb_format_dms(p_lat FLOAT, p_lng FLOAT)
RETURNS TEXT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_lat_d INTEGER; v_lat_m INTEGER; v_lat_s FLOAT; v_lat_dir TEXT;
    v_lng_d INTEGER; v_lng_m INTEGER; v_lng_s FLOAT; v_lng_dir TEXT;
    v_abs FLOAT;
BEGIN
    v_lat_dir := CASE WHEN p_lat >= 0 THEN 'N' ELSE 'S' END;
    v_abs := abs(p_lat);
    v_lat_d := floor(v_abs)::INTEGER;
    v_lat_m := floor((v_abs - v_lat_d) * 60)::INTEGER;
    v_lat_s := round((((v_abs - v_lat_d) * 60 - v_lat_m) * 60)::numeric, 1)::float;

    v_lng_dir := CASE WHEN p_lng >= 0 THEN 'E' ELSE 'W' END;
    v_abs := abs(p_lng);
    v_lng_d := floor(v_abs)::INTEGER;
    v_lng_m := floor((v_abs - v_lng_d) * 60)::INTEGER;
    v_lng_s := round((((v_abs - v_lng_d) * 60 - v_lng_m) * 60)::numeric, 1)::float;

    RETURN format('%s°%s''%s"%s %s°%s''%s"%s',
        v_lat_d, v_lat_m, v_lat_s, v_lat_dir,
        v_lng_d, v_lng_m, v_lng_s, v_lng_dir);
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Create a GeoJSON Point from lat/lng
CREATE OR REPLACE FUNCTION pdb_geojson_point(p_lat FLOAT, p_lng FLOAT)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT jsonb_build_object(
        'type', 'Point',
        'coordinates', jsonb_build_array(_pdb_float_jsonb(p_lng), _pdb_float_jsonb(p_lat))
    );
$$ LANGUAGE sql IMMUTABLE;

-- Extract lat/lng from a GeoJSON Point
CREATE OR REPLACE FUNCTION pdb_geojson_to_latlon(p_geojson JSONB)
RETURNS TABLE(latitude FLOAT, longitude FLOAT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT (g->'coordinates'->>1)::FLOAT,
           (g->'coordinates'->>0)::FLOAT
      FROM (SELECT _pdb_require_geojson(p_geojson, 'p_geojson', ARRAY['Point']) AS g) AS s;
$$ LANGUAGE sql IMMUTABLE;

-- Haversine distance in kilometers
CREATE OR REPLACE FUNCTION pdb_haversine_km(
    p_lat1 FLOAT, p_lng1 FLOAT,
    p_lat2 FLOAT, p_lng2 FLOAT
) RETURNS FLOAT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_r FLOAT := 6371.0;
    v_dlat FLOAT;
    v_dlng FLOAT;
    v_a FLOAT;
BEGIN
    v_dlat := radians(p_lat2 - p_lat1);
    v_dlng := radians(p_lng2 - p_lng1);
    v_a := sin(v_dlat/2) * sin(v_dlat/2)
         + cos(radians(p_lat1)) * cos(radians(p_lat2))
         * sin(v_dlng/2) * sin(v_dlng/2);
    RETURN v_r * 2 * asin(sqrt(v_a));
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Set geolocation on a node
CREATE OR REPLACE FUNCTION pdb_set_location(
    p_node_id BIGINT,
    p_lat FLOAT,
    p_lng FLOAT
) RETURNS VOID 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    UPDATE pdb_nodes SET properties = properties || jsonb_build_object(
        '_lat', _pdb_float_jsonb(p_lat), '_lng', _pdb_float_jsonb(p_lng),
        '_geojson', pdb_geojson_point(p_lat, p_lng)
    ) WHERE node_id = p_node_id;
END;
$$ LANGUAGE plpgsql;

-- Find nodes within radius (km)
CREATE OR REPLACE FUNCTION pdb_nodes_within_radius(
    p_lat FLOAT, p_lng FLOAT,
    p_radius_km FLOAT,
    p_node_type TEXT DEFAULT NULL
) RETURNS TABLE(node_id BIGINT, node_type TEXT, distance_km FLOAT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT n.node_id, n.node_type,
           pdb_haversine_km(p_lat, p_lng,
                           (n.properties->>'_lat')::FLOAT,
                           (n.properties->>'_lng')::FLOAT) AS distance_km
    FROM pdb_nodes n
    WHERE n.properties ? '_lat' AND n.properties ? '_lng'
      AND (p_node_type IS NULL OR n.node_type = p_node_type)
      AND pdb_haversine_km(p_lat, p_lng,
                          (n.properties->>'_lat')::FLOAT,
                          (n.properties->>'_lng')::FLOAT) <= p_radius_km
    ORDER BY distance_km;
$$ LANGUAGE sql STABLE;

COMMENT ON FUNCTION pdb_parse_coordinates(TEXT) IS 'Parse lat/lng from decimal format.';
COMMENT ON FUNCTION pdb_format_dms(FLOAT, FLOAT) IS 'Format lat/lng as DMS string.';
COMMENT ON FUNCTION pdb_geojson_point(FLOAT, FLOAT) IS 'Create a GeoJSON Point from lat/lng.';
COMMENT ON FUNCTION pdb_haversine_km(FLOAT, FLOAT, FLOAT, FLOAT) IS 'Haversine distance in km between two points.';
COMMENT ON FUNCTION pdb_set_location(BIGINT, FLOAT, FLOAT) IS 'Set geolocation on a node.';
COMMENT ON FUNCTION pdb_nodes_within_radius(FLOAT, FLOAT, FLOAT, TEXT) IS 'Find nodes within a radius (km) of a point.';

-- ============================================================================

-- GeoJSON Polygon Operations

-- ============================================================================

-- Validate a GeoJSON object
CREATE OR REPLACE FUNCTION pdb_geojson_valid(
    p_geojson JSONB
) RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    -- Must have type field
    IF p_geojson->>'type' IS NULL THEN
        RETURN FALSE;
    END IF;

    -- Check known types
    IF p_geojson->>'type' NOT IN ('Point', 'LineString', 'Polygon', 'MultiPoint', 'MultiLineString', 'MultiPolygon', 'GeometryCollection', 'Feature', 'FeatureCollection') THEN
        RETURN FALSE;
    END IF;

    -- Geometry types need coordinates (except GeometryCollection and Feature types)
    IF p_geojson->>'type' IN ('Point', 'LineString', 'Polygon', 'MultiPoint', 'MultiLineString', 'MultiPolygon') THEN
        IF p_geojson->'coordinates' IS NULL THEN
            RETURN FALSE;
        END IF;
    END IF;

    -- Point must have 2-3 coordinates
    IF p_geojson->>'type' = 'Point' THEN
        IF jsonb_array_length(p_geojson->'coordinates') < 2 THEN
            RETURN FALSE;
        END IF;
    END IF;

    RETURN TRUE;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Get bounding box of a GeoJSON geometry
CREATE OR REPLACE FUNCTION pdb_geojson_bbox(
    p_geojson JSONB
) RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_box JSONB;
BEGIN
    PERFORM _pdb_require_geojson(p_geojson, 'p_geojson', NULL);
    -- The box covers every position: each part, ring and member.  A
    -- geometry with no positions has no box: NULL.
    SELECT CASE WHEN count(*) > 0
                THEN jsonb_build_array(_pdb_float_jsonb(min(p.lon)), _pdb_float_jsonb(min(p.lat)),
                                       _pdb_float_jsonb(max(p.lon)), _pdb_float_jsonb(max(p.lat)))
           END
      INTO v_box
      FROM _pdb_geojson_positions(p_geojson) p;
    RETURN v_box;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Check if a point is within a bounding box
CREATE OR REPLACE FUNCTION pdb_point_in_bbox(
    p_lon DOUBLE PRECISION,
    p_lat DOUBLE PRECISION,
    p_bbox JSONB
) RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM pdb_json_require(p_bbox, 'array', 'p_bbox');
    RETURN p_lon >= (p_bbox->0)::double precision
       AND p_lat >= (p_bbox->1)::double precision
       AND p_lon <= (p_bbox->2)::double precision
       AND p_lat <= (p_bbox->3)::double precision;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Calculate approximate length of a LineString in kilometers (Haversine)
CREATE OR REPLACE FUNCTION pdb_geojson_length_km(
    p_geojson JSONB
) RETURNS DOUBLE PRECISION 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_total DOUBLE PRECISION := 0;
    v_coords JSONB;
    v_lon1 DOUBLE PRECISION;
    v_lat1 DOUBLE PRECISION;
    v_lon2 DOUBLE PRECISION;
    v_lat2 DOUBLE PRECISION;
    v_dlat DOUBLE PRECISION;
    v_dlon DOUBLE PRECISION;
    v_a DOUBLE PRECISION;
BEGIN
    PERFORM _pdb_require_geojson(p_geojson, 'p_geojson', ARRAY['LineString']);
    v_coords := p_geojson->'coordinates';
    IF v_coords IS NULL OR jsonb_array_length(v_coords) < 2 THEN
        RETURN 0;
    END IF;

    FOR i IN 0..jsonb_array_length(v_coords) - 2 LOOP
        v_lon1 := (v_coords->i->0)::double precision;
        v_lat1 := (v_coords->i->1)::double precision;
        v_lon2 := (v_coords->(i+1)->0)::double precision;
        v_lat2 := (v_coords->(i+1)->1)::double precision;

        v_dlat := radians(v_lat2 - v_lat1);
        v_dlon := radians(v_lon2 - v_lon1);
        v_a := sin(v_dlat/2) * sin(v_dlat/2) +
               cos(radians(v_lat1)) * cos(radians(v_lat2)) *
               sin(v_dlon/2) * sin(v_dlon/2);
        v_total := v_total + 6371.0 * 2 * atan2(sqrt(v_a), sqrt(1-v_a));
    END LOOP;

    RETURN round(v_total::numeric, 3)::double precision;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

COMMENT ON FUNCTION pdb_geojson_valid(JSONB) IS 'Validate a GeoJSON object.';
COMMENT ON FUNCTION pdb_geojson_bbox(JSONB) IS 'Get bounding box [minLon, minLat, maxLon, maxLat] of a GeoJSON geometry.';
COMMENT ON FUNCTION pdb_point_in_bbox(DOUBLE PRECISION, DOUBLE PRECISION, JSONB) IS 'Check if a point is within a bounding box.';
COMMENT ON FUNCTION pdb_geojson_length_km(JSONB) IS 'Calculate approximate length of a LineString in km (Haversine).';

-- ============================================================================

-- GeoJSON / PostGIS Property Utilities

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_geo_distance(p_geo1 JSONB, p_geo2 JSONB)
RETURNS DOUBLE PRECISION 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_lon1 DOUBLE PRECISION;
    v_lat1 DOUBLE PRECISION;
    v_lon2 DOUBLE PRECISION;
    v_lat2 DOUBLE PRECISION;
    v_dlat DOUBLE PRECISION;
    v_dlon DOUBLE PRECISION;
    v_a DOUBLE PRECISION;
BEGIN
    PERFORM _pdb_require_geojson(p_geo1, 'p_geo1', ARRAY['Point']);
    PERFORM _pdb_require_geojson(p_geo2, 'p_geo2', ARRAY['Point']);
    v_lon1 := (p_geo1->'coordinates'->>0)::double precision;
    v_lat1 := (p_geo1->'coordinates'->>1)::double precision;
    v_lon2 := (p_geo2->'coordinates'->>0)::double precision;
    v_lat2 := (p_geo2->'coordinates'->>1)::double precision;

    v_dlat := radians(v_lat2 - v_lat1);
    v_dlon := radians(v_lon2 - v_lon1);
    v_a := sin(v_dlat/2) * sin(v_dlat/2) +
           cos(radians(v_lat1)) * cos(radians(v_lat2)) *
           sin(v_dlon/2) * sin(v_dlon/2);
    RETURN 6371000 * 2 * asin(sqrt(v_a));
END;
$$ LANGUAGE plpgsql IMMUTABLE;
COMMENT ON FUNCTION pdb_geo_distance(JSONB, JSONB) IS 'Haversine distance between two GeoJSON Points (meters).';

-- =============================================================================

-- GeoJSON Closest Point (not centroid)

-- =============================================================================

CREATE OR REPLACE FUNCTION pdb_closest_point_distance(
    p_point_lon FLOAT8, p_point_lat FLOAT8,
    p_geojson JSONB
) RETURNS FLOAT8 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_dist FLOAT8;
BEGIN
    PERFORM _pdb_require_geojson(p_geojson, 'p_geojson', ARRAY['Point', 'LineString', 'Polygon']);
    -- The nearest vertex of every ring, holes included.
    SELECT min(pdb_haversine_km(p_point_lat, p_point_lon, p.lat, p.lon))
      INTO v_dist
      FROM _pdb_geojson_positions(p_geojson) p;
    RETURN v_dist;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

CREATE OR REPLACE FUNCTION pdb_closest_point(
    p_point_lon FLOAT8, p_point_lat FLOAT8,
    p_geojson JSONB
) RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_best JSONB;
BEGIN
    PERFORM _pdb_require_geojson(p_geojson, 'p_geojson', ARRAY['Point', 'LineString', 'Polygon']);
    IF p_geojson->>'type' = 'Point' THEN
        RETURN p_geojson;
    END IF;
    -- The nearest vertex of every ring, holes included.
    SELECT p.pos INTO v_best
      FROM _pdb_geojson_positions(p_geojson) p
     ORDER BY pdb_haversine_km(p_point_lat, p_point_lon, p.lat, p.lon)
     LIMIT 1;
    IF v_best IS NULL THEN
        RETURN NULL;
    END IF;
    RETURN jsonb_build_object('type', 'Point', 'coordinates', v_best);
END;
$$ LANGUAGE plpgsql IMMUTABLE;

COMMENT ON FUNCTION pdb_closest_point_distance(FLOAT8, FLOAT8, JSONB) IS 'Distance from point to nearest vertex of a GeoJSON geometry.';
COMMENT ON FUNCTION pdb_closest_point(FLOAT8, FLOAT8, JSONB) IS 'Find the closest vertex of a GeoJSON geometry to a given point.';
