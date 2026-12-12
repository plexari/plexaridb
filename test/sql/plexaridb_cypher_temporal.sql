-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- plexaridb_cypher_temporal.sql - Tests for temporal functions
--
-- Tests date(), datetime(), localtime(), duration() functions
-- and property access on temporal values

-- Setup
CREATE EXTENSION IF NOT EXISTS plexaridb;
ALTER SEQUENCE IF EXISTS pdb_edge_id_seq RESTART WITH 1;
ALTER SEQUENCE IF EXISTS pdb_node_id_seq RESTART WITH 1;

-- Test 1: date() with map construction
SELECT * FROM pdb_cypher(
    'RETURN date({year: 2024, month: 3, day: 15}) AS d',
    NULL);

-- Test 2: date() property access
SELECT * FROM pdb_cypher(
    'WITH date({year: 2024, month: 3, day: 15}) AS d
     RETURN d.year, d.month, d.day',
    NULL);

-- Test 3: datetime() with map construction
SELECT * FROM pdb_cypher(
    'RETURN datetime({year: 2024, month: 6, day: 15, hour: 14, minute: 30, second: 45}) AS dt',
    NULL);

-- Test 4: datetime() property access
SELECT * FROM pdb_cypher(
    'WITH datetime({year: 2024, month: 6, day: 15, hour: 14, minute: 30, second: 45}) AS dt
     RETURN dt.year, dt.month, dt.day, dt.hour, dt.minute, dt.second',
    NULL);

-- Test 5: date() from ISO string
SELECT * FROM pdb_cypher(
    'RETURN date("2024-12-25") AS christmas',
    NULL);

-- Test 6: datetime() from ISO string
SELECT * FROM pdb_cypher(
    'WITH datetime("2024-12-25 10:30:00") AS dt
     RETURN dt.year, dt.month, dt.day, dt.hour',
    NULL);

-- Test 7: duration() with map
SELECT * FROM pdb_cypher(
    'RETURN duration({days: 5, hours: 3, minutes: 30}) AS dur',
    NULL);

-- Test 8: duration() property access
SELECT * FROM pdb_cypher(
    'WITH duration({years: 1, months: 6, days: 15}) AS dur
     RETURN dur.years, dur.months, dur.days',
    NULL);

-- Test 9: date() with no arguments returns current date (just check it has fields)
SELECT * FROM pdb_cypher(
    'WITH date() AS today
     RETURN today.year > 2000 AS valid_year',
    NULL);

-- Test 10: duration from interval string
SELECT * FROM pdb_cypher(
    'WITH duration("1 year 2 months 3 days") AS dur
     RETURN dur.years, dur.months, dur.days',
    NULL);

-- ==============================================================================
-- Date formatting functions
-- ==============================================================================
SELECT pdb_day_name('2024-01-01'::date);
SELECT pdb_month_name('2024-03-15'::date);
SELECT length(pdb_date_format_locale('2024-01-15'::date, 'en_US')) > 0 AS date_format_ok;

-- ==============================================================================
-- Working days functions
-- ==============================================================================
SELECT pdb_is_working_day('2024-01-15'::date) AS monday_is_workday;
SELECT pdb_is_working_day('2024-01-13'::date) AS saturday_is_workday;
SELECT pdb_working_days('2024-01-01'::date, '2024-01-31'::date) AS jan_working_days;
SELECT pdb_add_working_days('2024-01-15'::date, 5) AS five_working_days_later;

-- ==============================================================================
-- Date arithmetic functions
-- Signatures: pdb_date_add/subtract take (TIMESTAMPTZ, INTEGER, unit TEXT);
--             pdb_date_diff takes (unit TEXT, TIMESTAMPTZ, TIMESTAMPTZ).
-- ==============================================================================
SELECT pdb_date_add('2024-01-15'::timestamptz, 10, 'day');
SELECT pdb_date_subtract('2024-01-15'::timestamptz, 5, 'day');
SELECT pdb_date_diff('day', '2024-01-01'::timestamptz, '2024-01-31'::timestamptz);

-- ==============================================================================
-- 12-hour time format functions
-- Signature: pdb_to_12hour(hour INTEGER); pdb_is_am(ts TIMESTAMP).
-- ==============================================================================
SELECT pdb_to_12hour(14);
SELECT pdb_is_am('2024-01-01 09:00:00'::timestamp);
SELECT pdb_is_am('2024-01-01 14:00:00'::timestamp);

-- ==============================================================================
-- Timezone conversion functions
-- ==============================================================================
SELECT pdb_timezone_offset('America/New_York') IS NOT NULL AS tz_offset_ok;
SELECT count(*) > 0 AS has_timezones FROM pdb_list_timezones();

-- ==============================================================================
-- Safe date arithmetic
-- ==============================================================================
SELECT pdb_is_leap_year(2024);
SELECT pdb_is_leap_year(2023);
SELECT pdb_date_add_months('2024-01-31'::date, 1);
-- pdb_date_add_safe(DATE, INTERVAL): the 2-arg form.
SELECT pdb_date_add_safe('2024-01-31'::date, '1 month'::interval);

-- ==============================================================================
-- localtime() with arguments: parses ISO time strings and
-- {hour,minute,second} maps rather than returning the current time.
-- ==============================================================================
SELECT pdb_cypher('RETURN localtime("12:34:56") AS t');
SELECT pdb_cypher('RETURN localtime("00:00:00") AS t');
SELECT pdb_cypher('RETURN localtime({hour: 9, minute: 30}) AS t');

-- toString() of a localtime, time, date, datetime or duration returns its
-- ISO 8601 text (P5DT3H for a duration), not its JSON form.
SELECT pdb_cypher('RETURN toString(localtime("12:34:56")) AS s');
SELECT pdb_cypher('RETURN toString(time("12:34:56+02:00")) AS s');
SELECT pdb_cypher('RETURN toString(date("2024-01-15")) AS s');
SELECT pdb_cypher('RETURN toString(datetime("2024-01-15T10:30:00Z")) AS s');
SELECT pdb_cypher('RETURN toString(duration({days:5, hours:3})) AS s');

-- Zoned datetimes order by instant.  A zone name takes its offset at the
-- value's local time: Berlin is UTC+1 in January and UTC+2 in July, so
-- each Berlin 10:00 comes before the 'Z' value half an hour after it.  A
-- name the time zone database does not know cannot be placed in time, and
-- comparing it is an error.
SELECT string_agg(r->>'s', ' < ' ORDER BY o) AS zoned_order
FROM pdb_cypher($$
UNWIND [datetime('2024-01-15T09:30Z'), datetime('2024-01-15T10:00[Europe/Berlin]'),
        datetime('2024-07-15T08:30Z'), datetime('2024-07-15T10:00[Europe/Berlin]')] AS d
RETURN toString(d) AS s ORDER BY d$$) WITH ORDINALITY AS t (r, o);
SELECT count(*) FROM pdb_cypher($$
UNWIND [datetime({year: 2024, month: 1, day: 15, hour: 10, timezone: 'Mars/Base'}),
        datetime('2024-01-15T09:30Z')] AS d
RETURN d ORDER BY d$$);

-- A constructor given a map holding only a timezone answers the current
-- instant in that zone, not the first of January 1970.  pdb_cypher reads
-- the same transaction clock as now(), so each value is compared exactly
-- with the one SQL computes in the same statement; every column is true
-- whatever the wall clock says.  A date reads the day in its own offset:
-- +14:00 and -12:00 are always on different days.
SELECT (r->>'u')::bigint = floor(extract(epoch FROM now()))::bigint AS utc_instant,
       (r->>'o')::bigint = floor(extract(epoch FROM now()))::bigint AS offset_instant,
       (r->>'l')::bigint = floor(extract(epoch FROM now()))::bigint AS named_instant,
       (r->>'year')::int >= 2026 AS year_now,
       r->>'utz' AS utc_zone, r->>'ooff' AS offset_offset,
       r->>'loff' = to_char(now() AT TIME ZONE 'America/Los_Angeles'
                             - (now() AT TIME ZONE 'UTC'), 'FMHH24:MI') OR
       r->>'loff' = '-' || to_char((now() AT TIME ZONE 'UTC')
                             - (now() AT TIME ZONE 'America/Los_Angeles'), 'HH24:MI')
           AS named_offset
FROM pdb_cypher($$
WITH datetime({timezone: 'UTC'}) AS u, datetime({timezone: '+05:30'}) AS o,
     datetime({timezone: 'America/Los_Angeles'}) AS l
RETURN u.epochSeconds AS u, o.epochSeconds AS o, l.epochSeconds AS l,
       u.year AS year, u.timezone AS utz, o.offset AS ooff, l.offset AS loff$$) AS r;
SELECT r->>'d_east' = to_char((now() AT TIME ZONE 'UTC') + interval '14 hours', 'YYYY-MM-DD')
           AS date_east,
       r->>'d_west' = to_char((now() AT TIME ZONE 'UTC') - interval '12 hours', 'YYYY-MM-DD')
           AS date_west,
       r->>'d_east' <> r->>'d_west' AS dates_differ,
       r->>'ldt' = to_char(now() AT TIME ZONE 'Asia/Tokyo', 'YYYY-MM-DD"T"HH24:MI:SS')
           AS localdatetime_now,
       r->>'t' = to_char((now() AT TIME ZONE 'UTC') + interval '1 hour', 'HH24:MI:SS')
           AS time_now,
       r->>'tz' AS time_zone,
       r->>'lt' = to_char((now() AT TIME ZONE 'UTC') + interval '1 hour', 'HH24:MI:SS')
           AS localtime_now,
       r->>'c' = to_char((now() AT TIME ZONE 'UTC') + interval '5 hours 30 minutes',
                         'YYYY-MM-DD"T"HH24:MI:SS') AS compact_offset_now
FROM pdb_cypher($$
WITH localdatetime({timezone: 'Asia/Tokyo'}) AS ldt, time({timezone: '+01:00'}) AS t,
     localtime({timezone: '+01:00'}) AS lt, datetime({timezone: '+0530'}) AS c
RETURN toString(date({timezone: '+14:00'})) AS d_east,
       toString(date({timezone: '-12:00'})) AS d_west,
       toString(localdatetime({year: ldt.year, month: ldt.month, day: ldt.day,
                               hour: ldt.hour, minute: ldt.minute, second: ldt.second})) AS ldt,
       toString(localtime({hour: t.hour, minute: t.minute, second: t.second})) AS t,
       t.offset AS tz,
       toString(localtime({hour: lt.hour, minute: lt.minute, second: lt.second})) AS lt,
       toString(localdatetime({year: c.year, month: c.month, day: c.day,
                               hour: c.hour, minute: c.minute, second: c.second})) AS c$$) AS r;
-- With any other field present the map is a value, as before: missing
-- fields take their defaults, not the current time.
SELECT * FROM pdb_cypher($$
RETURN toString(datetime({year: 1984, timezone: '+01:00'})) AS dt,
       toString(time({hour: 12, timezone: '+01:00'})) AS t,
       toString(date({year: 1984, timezone: '+01:00'})) AS d$$);
-- A zone the time zone database does not know is an error.
\set VERBOSITY terse
SELECT * FROM pdb_cypher($$RETURN datetime({timezone: 'Mars/Base'}) AS d$$);
\set VERBOSITY default

-- Cleanup
