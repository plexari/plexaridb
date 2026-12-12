-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Test Cypher temporal arithmetic: duration+duration, datetime+duration,
-- datetime-datetime, duration.between, temporal comparisons

-- Load extension
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- ==============================================================================
-- datetime + duration
-- ==============================================================================

-- Add 1 year 2 months to a date
SELECT pdb_cypher('RETURN datetime(''2024-01-15 10:30:00'') + duration(''P1Y2M'') AS result');

-- Add days and hours
SELECT pdb_cypher('RETURN datetime(''2024-03-01'') + duration(''P10DT5H'') AS result');

-- ==============================================================================
-- datetime - duration
-- ==============================================================================

-- Subtract 1 month
SELECT pdb_cypher('RETURN datetime(''2024-03-15'') - duration(''P1M'') AS result');

-- Subtract hours
SELECT pdb_cypher('RETURN datetime(''2024-01-01 03:00:00'') - duration(''PT5H'') AS result');

-- ==============================================================================
-- duration + duration
-- ==============================================================================

-- Combine two durations
SELECT pdb_cypher('RETURN duration(''P1Y'') + duration(''P2M3D'') AS result');

-- Combine time durations
SELECT pdb_cypher('RETURN duration(''PT2H30M'') + duration(''PT1H45M'') AS result');

-- ==============================================================================
-- datetime - datetime → duration
-- ==============================================================================

-- Simple date difference
SELECT pdb_cypher('RETURN datetime(''2024-06-15'') - datetime(''2024-01-01'') AS result');

-- With time component
SELECT pdb_cypher('RETURN datetime(''2024-06-15 10:00:00'') - datetime(''2024-01-01 08:00:00'') AS result');

-- ==============================================================================
-- duration.between(d1, d2)
-- ==============================================================================

-- Same as datetime subtraction but as a function call
SELECT pdb_cypher('RETURN duration.between(datetime(''2024-01-01''), datetime(''2024-06-15'')) AS result');

-- With time components
SELECT pdb_cypher('RETURN duration.between(datetime(''2024-01-01 08:00:00''), datetime(''2024-01-01 14:30:00'')) AS result');

-- ==============================================================================
-- Temporal comparisons
-- ==============================================================================

-- Greater than
SELECT (pdb_cypher('RETURN datetime(''2024-06-01'') > datetime(''2024-01-01'') AS r')::jsonb->>'r')::boolean AS later_is_greater;

-- Less than
SELECT (pdb_cypher('RETURN datetime(''2024-01-01'') < datetime(''2024-06-01'') AS r')::jsonb->>'r')::boolean AS earlier_is_less;

-- Equality
SELECT (pdb_cypher('RETURN datetime(''2024-01-01'') = datetime(''2024-01-01'') AS r')::jsonb->>'r')::boolean AS same_dates_equal;

-- Inequality
SELECT (pdb_cypher('RETURN datetime(''2024-01-01'') <> datetime(''2024-06-01'') AS r')::jsonb->>'r')::boolean AS diff_dates_unequal;

-- ==============================================================================
-- Date arithmetic across month and year ends.  Dates are computed as Julian
-- day numbers, so extra days carry into the month and year and no result is
-- an invalid date such as the 32nd.
-- ==============================================================================
SELECT pdb_cypher('RETURN date("2024-12-31") + duration({days:1}) AS d');
SELECT pdb_cypher('RETURN date("2024-01-01") - duration({days:1}) AS d');
SELECT pdb_cypher('RETURN date("2024-01-31") + duration({months:1}) AS d');
SELECT pdb_cypher('RETURN date("2024-02-29") + duration({years:1}) AS d');

-- ==============================================================================
-- date.truncate to the week and the quarter.  A week truncates to its
-- Monday (the ISO week start); a quarter to its first day.
-- ==============================================================================
SELECT pdb_cypher('RETURN date.truncate("week", date("2024-07-15")) AS d');
SELECT pdb_cypher('RETURN date.truncate("week", date("2024-07-21")) AS d');
SELECT pdb_cypher('RETURN date.truncate("quarter", date("2024-05-15")) AS d');
SELECT pdb_cypher('RETURN date.truncate("quarter", date("2024-12-31")) AS d');

-- ==============================================================================
-- epochSeconds and epochMillis on a datetime count from the Unix epoch.
-- ==============================================================================
SELECT pdb_cypher('RETURN datetime("1970-01-01T00:00:00Z").epochSeconds AS e');
SELECT pdb_cypher('RETURN datetime("2024-01-01T12:00:00Z").epochSeconds AS e');
SELECT pdb_cypher('RETURN datetime("2024-01-01T12:00:00Z").epochMillis AS e');

-- ==============================================================================
-- datetime.fromEpoch and fromEpochMillis invert epochSeconds and epochMillis.
-- ==============================================================================
SELECT pdb_cypher('RETURN datetime.fromEpoch(0) AS d');
SELECT pdb_cypher('RETURN datetime.fromEpoch(1704110400) AS d');
SELECT pdb_cypher('RETURN datetime.fromEpochMillis(1704110400000) AS d');
