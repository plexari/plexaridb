-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- APOC date / temporal / uuid Compatibility Functions
-- ============================================================================
-- Implements the apoc.date.*, apoc.temporal.* and apoc.create.uuid* function
-- surface (expression position).  Behavior is matched against APOC 5.15 on
-- Neo4j 5.15, including null handling and integer-division truncation.
--
-- Temporal values cross the Cypher->SQL bridge as JSONB component maps
-- (date: {year,month,day}, datetime: + {hour,minute,second[,nanosecond],
-- timezone}, duration: {years,months,days,hours,minutes,seconds
-- [,nanosecondsOfSecond]}), so the ANY-typed APOC parameters map to JSONB.

-- ---------- helpers ----------

-- Java DateTimeFormatter pattern -> PostgreSQL to_char/to_timestamp pattern.
-- A fuller translator than _apoc_java_fmt (007_apoc.sql): a real tokenizer
-- that handles runs of pattern letters, quoted literals ('T' -> "T"),
-- single-letter (unpadded) fields, month/day names, fractional seconds and
-- AM/PM.
CREATE OR REPLACE FUNCTION _apoc_java_fmt2(fmt TEXT)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    i INT := 1;
    len INT;
    c TEXT;
    n INT;
    j INT;
    out_fmt TEXT := '';
BEGIN
    IF fmt IS NULL THEN
        RETURN NULL;
    END IF;
    len := length(fmt);
    WHILE i <= len LOOP
        c := substr(fmt, i, 1);
        IF c = '''' THEN
            -- Java quoted literal; '' is a literal single quote
            IF substr(fmt, i + 1, 1) = '''' THEN
                out_fmt := out_fmt || '"''"';
                i := i + 2;
            ELSE
                j := i + 1;
                WHILE j <= len AND substr(fmt, j, 1) <> '''' LOOP
                    j := j + 1;
                END LOOP;
                out_fmt := out_fmt || '"' || substr(fmt, i + 1, j - i - 1) || '"';
                i := j + 1;
            END IF;
        ELSIF c ~ '[A-Za-z]' THEN
            n := 1;
            WHILE i + n <= len AND substr(fmt, i + n, 1) = c LOOP
                n := n + 1;
            END LOOP;
            out_fmt := out_fmt ||
                CASE c
                    WHEN 'y' THEN CASE WHEN n = 2 THEN 'YY' ELSE 'YYYY' END
                    WHEN 'u' THEN CASE WHEN n = 2 THEN 'YY' ELSE 'YYYY' END
                    WHEN 'M' THEN CASE WHEN n = 1 THEN 'FMMM'
                                       WHEN n = 2 THEN 'MM'
                                       WHEN n = 3 THEN 'Mon'
                                       ELSE 'FMMonth' END
                    WHEN 'd' THEN CASE WHEN n = 1 THEN 'FMDD' ELSE 'DD' END
                    WHEN 'H' THEN CASE WHEN n = 1 THEN 'FMHH24' ELSE 'HH24' END
                    WHEN 'h' THEN CASE WHEN n = 1 THEN 'FMHH12' ELSE 'HH12' END
                    WHEN 'm' THEN CASE WHEN n = 1 THEN 'FMMI' ELSE 'MI' END
                    WHEN 's' THEN CASE WHEN n = 1 THEN 'FMSS' ELSE 'SS' END
                    WHEN 'S' THEN 'MS'
                    WHEN 'E' THEN CASE WHEN n >= 4 THEN 'FMDay' ELSE 'Dy' END
                    WHEN 'a' THEN 'AM'
                    WHEN 'D' THEN 'DDD'
                    WHEN 'G' THEN 'AD'
                    -- unknown letters (incl. zone tokens, which callers
                    -- substitute before translation) become literals
                    ELSE '"' || repeat(c, n) || '"'
                END;
            i := i + n;
        ELSE
            out_fmt := out_fmt || c;
            i := i + 1;
        END IF;
    END LOOP;
    RETURN out_fmt;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Named date formats (elasticsearch-style lowercase names used by
-- apoc.date.convertFormat plus java.time DateTimeFormatter constants used by
-- apoc.temporal.format) -> Java pattern.  NULL when not a named format.
CREATE OR REPLACE FUNCTION _apoc_named_fmt(name TEXT)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE name
        WHEN 'basic_date'                     THEN 'yyyyMMdd'
        WHEN 'basic_date_time'                THEN 'yyyyMMdd''T''HHmmss.SSSZ'
        WHEN 'basic_date_time_no_millis'      THEN 'yyyyMMdd''T''HHmmssZ'
        WHEN 'basic_time'                     THEN 'HHmmss.SSSZ'
        WHEN 'basic_time_no_millis'           THEN 'HHmmssZ'
        WHEN 'date'                           THEN 'yyyy-MM-dd'
        WHEN 'iso_date'                       THEN 'yyyy-MM-dd'
        WHEN 'iso_local_date'                 THEN 'yyyy-MM-dd'
        WHEN 'ISO_DATE'                       THEN 'yyyy-MM-dd'
        WHEN 'ISO_LOCAL_DATE'                 THEN 'yyyy-MM-dd'
        WHEN 'date_hour_minute_second'        THEN 'yyyy-MM-dd''T''HH:mm:ss'
        WHEN 'date_hour_minute_second_millis' THEN 'yyyy-MM-dd''T''HH:mm:ss.SSS'
        WHEN 'date_time'                      THEN 'yyyy-MM-dd''T''HH:mm:ss.SSSXXX'
        WHEN 'date_time_no_millis'            THEN 'yyyy-MM-dd''T''HH:mm:ssXXX'
        WHEN 'iso_local_date_time'            THEN 'yyyy-MM-dd''T''HH:mm:ss'
        WHEN 'ISO_LOCAL_DATE_TIME'            THEN 'yyyy-MM-dd''T''HH:mm:ss'
        WHEN 'ISO_DATE_TIME'                  THEN 'yyyy-MM-dd''T''HH:mm:ssXXX'
        WHEN 'ISO_OFFSET_DATE_TIME'           THEN 'yyyy-MM-dd''T''HH:mm:ssXXX'
        WHEN 'ISO_ZONED_DATE_TIME'            THEN 'yyyy-MM-dd''T''HH:mm:ssXXX'
        WHEN 'hour_minute_second'             THEN 'HH:mm:ss'
        WHEN 'time'                           THEN 'HH:mm:ss.SSSXXX'
        WHEN 'time_no_millis'                 THEN 'HH:mm:ssXXX'
        WHEN 'iso_local_time'                 THEN 'HH:mm:ss'
        WHEN 'ISO_LOCAL_TIME'                 THEN 'HH:mm:ss'
        WHEN 'ISO_TIME'                       THEN 'HH:mm:ssXXX'
        ELSE NULL
    END;
$$ LANGUAGE sql IMMUTABLE STRICT;

-- Unit name -> milliseconds-per-unit.  Unlike _apoc_unit_ms (007_apoc.sql),
-- NULL defaults to 'ms' (like APOC's Util.unit) and an unknown unit raises
-- rather than silently meaning ms.
CREATE OR REPLACE FUNCTION _apoc_unit_ms2(unit TEXT)
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    CASE lower(COALESCE(unit, 'ms'))
        WHEN 'ms', 'milli', 'millis', 'millisecond', 'milliseconds' THEN RETURN 1;
        WHEN 's', 'second', 'seconds' THEN RETURN 1000;
        WHEN 'm', 'minute', 'minutes' THEN RETURN 60000;
        WHEN 'h', 'hour', 'hours' THEN RETURN 3600000;
        WHEN 'd', 'day', 'days' THEN RETURN 86400000;
        ELSE RAISE EXCEPTION 'apoc.date: the unit % is not supported', unit;
    END CASE;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Format a Neo4j duration component map with a Java pattern.  APOC maps
-- pattern fields straight onto duration components (hours are NOT capped at
-- 24: duration({seconds: 93784}) with 'HH:mm:ss' -> '26:03:04'); field width
-- is the token length, except 'yy' which truncates to 2 digits.
CREATE OR REPLACE FUNCTION _apoc_dur_format(dur JSONB, fmt TEXT)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    i INT := 1;
    len INT;
    c TEXT;
    n INT;
    j INT;
    out_txt TEXT := '';
    y  BIGINT;
    mo BIGINT;
    dd BIGINT := COALESCE((dur->>'days')::bigint, 0);
    hh BIGINT;
    mi BIGINT;
    ss BIGINT;
    ns BIGINT := COALESCE((dur->>'nanosecondsOfSecond')::bigint,
                          COALESCE((dur->>'nanosecond')::bigint, 0));
    tot_mo BIGINT;
    tot_s  BIGINT;
    v BIGINT;
    vt TEXT;
BEGIN
    -- normalize like Neo4j's duration accessors: months roll into years,
    -- seconds roll into minutes/hours (hours stay uncapped — they never
    -- roll into days), since component maps may arrive unnormalized
    -- (e.g. duration({months: 14}) or duration({seconds: 93784}))
    tot_mo := COALESCE((dur->>'years')::bigint, 0) * 12 +
              COALESCE((dur->>'months')::bigint, 0);
    tot_s  := COALESCE((dur->>'hours')::bigint, 0) * 3600 +
              COALESCE((dur->>'minutes')::bigint, 0) * 60 +
              COALESCE((dur->>'seconds')::bigint, 0);
    y  := tot_mo / 12;
    mo := tot_mo % 12;
    hh := tot_s / 3600;
    mi := (tot_s % 3600) / 60;
    ss := tot_s % 60;
    len := length(fmt);
    WHILE i <= len LOOP
        c := substr(fmt, i, 1);
        IF c = '''' THEN
            IF substr(fmt, i + 1, 1) = '''' THEN
                out_txt := out_txt || '''';
                i := i + 2;
            ELSE
                j := i + 1;
                WHILE j <= len AND substr(fmt, j, 1) <> '''' LOOP
                    j := j + 1;
                END LOOP;
                out_txt := out_txt || substr(fmt, i + 1, j - i - 1);
                i := j + 1;
            END IF;
        ELSIF c ~ '[A-Za-z]' THEN
            n := 1;
            WHILE i + n <= len AND substr(fmt, i + n, 1) = c LOOP
                n := n + 1;
            END LOOP;
            v := CASE c
                WHEN 'y' THEN CASE WHEN n = 2 THEN y % 100 ELSE y END
                WHEN 'u' THEN y
                WHEN 'M' THEN mo
                WHEN 'd' THEN dd
                WHEN 'H' THEN hh
                WHEN 'm' THEN mi
                WHEN 's' THEN ss
                WHEN 'S' THEN ns / (10 ^ (9 - LEAST(n, 9)))::bigint
                ELSE NULL
            END;
            IF v IS NULL THEN
                out_txt := out_txt || repeat(c, n);
            ELSE
                vt := v::text;
                IF length(vt) < n THEN
                    vt := lpad(vt, n, '0');
                END IF;
                out_txt := out_txt || vt;
            END IF;
            i := i + n;
        ELSE
            out_txt := out_txt || c;
            i := i + 1;
        END IF;
    END LOOP;
    RETURN out_txt;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- ---------- apoc.date ----------

-- apoc.date.add(time, unit, addValue, addUnit) — add in addUnit, result in
-- unit, truncating toward zero (Java long division).  APOC raises on null
-- time/addValue.
CREATE OR REPLACE FUNCTION apoc_date_add(time_val BIGINT, unit TEXT,
                                         add_value BIGINT, add_unit TEXT)
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    u  BIGINT;
    au BIGINT;
BEGIN
    IF time_val IS NULL OR add_value IS NULL THEN
        RAISE EXCEPTION 'apoc.date.add: time and addValue must not be null';
    END IF;
    u  := _apoc_unit_ms2(unit);
    au := _apoc_unit_ms2(add_unit);
    RETURN (time_val * u + add_value * au) / u;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- apoc.date.convert(time, unit, toUnit) — truncates toward zero
-- (e.g. -3599999 ms -> 0 h), like java.util.concurrent.TimeUnit.
CREATE OR REPLACE FUNCTION apoc_date_convert(time_val BIGINT, unit TEXT,
                                             to_unit TEXT)
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF time_val IS NULL THEN
        RAISE EXCEPTION 'apoc.date.convert: time must not be null';
    END IF;
    RETURN (time_val * _apoc_unit_ms2(unit)) / _apoc_unit_ms2(to_unit);
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- apoc.date.convertFormat(temporal, currentFormat, convertTo) — both named
-- formats ('date', 'basic_date', 'iso_local_date_time', ...) and Java
-- patterns are accepted.  Null input -> null.
CREATE OR REPLACE FUNCTION apoc_date_convertformat(temporal TEXT,
                                                   current_format TEXT,
                                                   convert_to TEXT DEFAULT 'yyyy-MM-dd')
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT to_char(
        to_timestamp(temporal,
            _apoc_java_fmt2(COALESCE(_apoc_named_fmt(current_format),
                                     current_format)))::timestamp,
        _apoc_java_fmt2(COALESCE(_apoc_named_fmt(convert_to), convert_to)));
$$ LANGUAGE sql IMMUTABLE STRICT;

-- apoc.date.currentTimestamp() — Unix epoch milliseconds, NOW (volatile).
CREATE OR REPLACE FUNCTION apoc_date_currenttimestamp()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT (extract(epoch FROM clock_timestamp()) * 1000)::bigint;
$$ LANGUAGE sql VOLATILE;

-- apoc.date.field(time, unit, timezone) — one calendar field of an epoch-ms
-- timestamp, evaluated in the given zone.  Null time -> null; null
-- unit/timezone raises (like APOC).
CREATE OR REPLACE FUNCTION apoc_date_field(time_val BIGINT,
                                           unit TEXT DEFAULT 'd',
                                           timezone TEXT DEFAULT 'UTC')
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    ts TIMESTAMP;
BEGIN
    IF time_val IS NULL THEN
        RETURN NULL;
    END IF;
    IF unit IS NULL OR timezone IS NULL THEN
        RAISE EXCEPTION 'apoc.date.field: unit and timezone must not be null';
    END IF;
    ts := to_timestamp(time_val / 1000.0) AT TIME ZONE timezone;
    CASE lower(unit)
        WHEN 'year', 'years' THEN
            RETURN extract(year FROM ts)::bigint;
        WHEN 'month', 'months' THEN
            RETURN extract(month FROM ts)::bigint;
        WHEN 'd', 'day', 'days' THEN
            RETURN extract(day FROM ts)::bigint;
        WHEN 'w', 'weekday', 'weekdays' THEN
            RETURN extract(isodow FROM ts)::bigint;
        WHEN 'h', 'hour', 'hours' THEN
            RETURN extract(hour FROM ts)::bigint;
        WHEN 'm', 'minute', 'minutes' THEN
            RETURN extract(minute FROM ts)::bigint;
        WHEN 's', 'second', 'seconds' THEN
            RETURN floor(extract(second FROM ts))::bigint;
        WHEN 'ms', 'milli', 'millis', 'millisecond', 'milliseconds' THEN
            RETURN (extract(microseconds FROM ts)::bigint % 1000000) / 1000;
        ELSE
            RAISE EXCEPTION 'apoc.date.field: the unit % is not supported', unit;
    END CASE;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- apoc.date.fields(date, pattern) — MAP of the fields named in the pattern
-- (years/months/days+weekdays/hours/minutes/seconds) plus zoneid (parsed
-- 'z' token, default 'UTC').  Null date -> {} (empty map); null pattern uses
-- the default pattern.
CREATE OR REPLACE FUNCTION apoc_date_fields(date_str TEXT,
                                            pattern TEXT DEFAULT 'yyyy-MM-dd HH:mm:ss')
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    p TEXT;
    s TEXT;
    zone TEXT := 'UTC';
    m TEXT[];
    ts TIMESTAMP;
    res JSONB;
BEGIN
    IF date_str IS NULL THEN
        RETURN '{}'::jsonb;
    END IF;
    p := COALESCE(pattern, 'yyyy-MM-dd HH:mm:ss');
    s := date_str;
    IF strpos(p, 'z') > 0 THEN
        -- zone token: strip from pattern, take the trailing token of the
        -- input as the zone id (kept verbatim, not converted)
        p := btrim(regexp_replace(p, 'z+', '', 'g'));
        m := regexp_match(s, '^(.*\S)\s+(\S+)\s*$');
        IF m IS NOT NULL THEN
            s := m[1];
            zone := m[2];
        END IF;
    END IF;
    ts := to_timestamp(s, _apoc_java_fmt2(COALESCE(_apoc_named_fmt(p), p)))::timestamp;
    res := jsonb_build_object('zoneid', zone);
    IF strpos(p, 'y') > 0 THEN
        res := res || jsonb_build_object('years', extract(year FROM ts)::bigint);
    END IF;
    IF strpos(p, 'M') > 0 THEN
        res := res || jsonb_build_object('months', extract(month FROM ts)::bigint);
    END IF;
    IF strpos(p, 'd') > 0 THEN
        res := res || jsonb_build_object('days', extract(day FROM ts)::bigint,
                                         'weekdays', extract(isodow FROM ts)::bigint);
    END IF;
    IF strpos(p, 'H') > 0 THEN
        res := res || jsonb_build_object('hours', extract(hour FROM ts)::bigint);
    END IF;
    IF strpos(p, 'm') > 0 THEN
        res := res || jsonb_build_object('minutes', extract(minute FROM ts)::bigint);
    END IF;
    IF strpos(p, 's') > 0 THEN
        res := res || jsonb_build_object('seconds', floor(extract(second FROM ts))::bigint);
    END IF;
    RETURN res;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- apoc.date.fromISO8601(time) — ISO8601 datetime string (offset required,
-- like java.time: naive strings raise) -> epoch milliseconds.
CREATE OR REPLACE FUNCTION apoc_date_fromiso8601(time_str TEXT)
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF time_str IS NULL THEN
        RETURN NULL;
    END IF;
    IF time_str !~ '(Z|z|[+-][0-9]{2}:?[0-9]{2}|[+-][0-9]{2})\s*$' THEN
        RAISE EXCEPTION 'apoc.date.fromISO8601: % could not be parsed (zone offset required)', time_str;
    END IF;
    RETURN (extract(epoch FROM time_str::timestamptz) * 1000)::bigint;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- apoc.date.systemTimezone() — display name of the system time zone.
CREATE OR REPLACE FUNCTION apoc_date_systemtimezone()
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT current_setting('TimeZone');
$$ LANGUAGE sql STABLE;

-- apoc.date.toISO8601(time, unit) — always UTC, millisecond precision
-- ('yyyy-MM-ddTHH:mm:ss.SSSZ').
CREATE OR REPLACE FUNCTION apoc_date_toiso8601(time_val BIGINT,
                                               unit TEXT DEFAULT 'ms')
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT to_char(to_timestamp((time_val * _apoc_unit_ms2(unit)) / 1000.0)
                       AT TIME ZONE 'UTC',
                   'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"');
$$ LANGUAGE sql IMMUTABLE STRICT;

-- apoc.date.toYears(value[, format]) — numbers are epoch ms over a 365-day
-- year; strings are parsed with the format and yield 1970 + ms/year
-- (APOC quirk, reproduced exactly).
CREATE OR REPLACE FUNCTION apoc_date_toyears(value BIGINT,
                                             format TEXT DEFAULT NULL)
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF value IS NULL THEN
        RAISE EXCEPTION 'apoc.date.toYears: value must not be null';
    END IF;
    -- format is ignored for numeric input, like APOC
    RETURN value::float8 / 31536000000.0::float8;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

CREATE OR REPLACE FUNCTION apoc_date_toyears(value TEXT,
                                             format TEXT DEFAULT 'yyyy-MM-dd HH:mm:ss')
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF value IS NULL THEN
        RAISE EXCEPTION 'apoc.date.toYears: value must not be null';
    END IF;
    RETURN 1970.0::float8 +
           (extract(epoch FROM (to_timestamp(value,
                _apoc_java_fmt2(COALESCE(_apoc_named_fmt(format), format))
            )::timestamp AT TIME ZONE 'UTC')) * 1000)::float8
           / 31536000000.0::float8;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- ---------- apoc.temporal ----------

-- apoc.temporal.format(temporal, format) — formats a temporal component map
-- (date / datetime / time / localdatetime / duration) with a Java pattern or
-- a named format.  Durations delegate to the duration formatter (APOC does
-- the same: duration components map straight onto pattern fields).
CREATE OR REPLACE FUNCTION apoc_temporal_format(temporal JSONB,
                                                format TEXT DEFAULT 'yyyy-MM-dd')
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    jfmt TEXT;
    ts TIMESTAMP;
    tz TEXT;
    off_secs INT;
    off_abs INT;
    sign TEXT;
    off_colon TEXT;
    off_nocolon TEXT;
    z_disp TEXT;
BEGIN
    IF temporal IS NULL OR format IS NULL THEN
        RAISE EXCEPTION 'apoc.temporal.format: temporal and format must not be null';
    END IF;
    IF jsonb_typeof(temporal) = 'object' AND
       (temporal ? 'years' OR temporal ? 'months' OR
        temporal ? 'nanosecondsOfSecond') THEN
        RETURN _apoc_dur_format(temporal, format);
    END IF;

    jfmt := COALESCE(_apoc_named_fmt(format), format);
    ts := make_timestamp(
        COALESCE((temporal->>'year')::int, 1970),
        COALESCE((temporal->>'month')::int, 1),
        COALESCE((temporal->>'day')::int, 1),
        COALESCE((temporal->>'hour')::int, 0),
        COALESCE((temporal->>'minute')::int, 0),
        (COALESCE((temporal->>'second')::numeric, 0) +
         COALESCE((temporal->>'nanosecond')::numeric, 0) / 1e9)::float8);

    -- zone / offset pattern tokens: substitute the rendered offset (or zone
    -- name) as a literal before pattern translation
    IF jfmt ~ '[zZX]' THEN
        tz := temporal->>'timezone';
        IF tz IS NULL OR tz = 'Z' THEN
            off_secs := 0;
        ELSIF tz ~ '^[+-]' THEN
            off_secs := (CASE WHEN left(tz, 1) = '-' THEN -1 ELSE 1 END) *
                        (substr(tz, 2, 2)::int * 3600 +
                         COALESCE(NULLIF(regexp_replace(substr(tz, 4), '[^0-9]', '', 'g'), ''), '0')::int * 60);
        ELSE
            off_secs := extract(epoch FROM
                (ts - ((ts AT TIME ZONE tz) AT TIME ZONE 'UTC')))::int;
        END IF;
        off_abs := abs(off_secs);
        sign := CASE WHEN off_secs < 0 THEN '-' ELSE '+' END;
        off_colon := CASE WHEN off_secs = 0 THEN 'Z'
                          ELSE sign || lpad((off_abs / 3600)::text, 2, '0') ||
                               ':' || lpad(((off_abs % 3600) / 60)::text, 2, '0') END;
        off_nocolon := sign || lpad((off_abs / 3600)::text, 2, '0') ||
                       lpad(((off_abs % 3600) / 60)::text, 2, '0');
        z_disp := CASE WHEN tz IS NULL THEN ''
                       WHEN tz = 'Z' THEN 'Z'
                       WHEN tz ~ '^[+-]' THEN
                           CASE WHEN off_secs = 0 THEN 'Z' ELSE off_colon END
                       ELSE tz END;
        -- placeholder pass first so a substituted literal (e.g. 'Z') is not
        -- re-matched by a later zone-token regex
        jfmt := regexp_replace(jfmt, 'z+', chr(1), 'g');
        jfmt := regexp_replace(jfmt, 'X{3,}', chr(2), 'g');
        jfmt := regexp_replace(jfmt, 'X{1,2}', chr(3), 'g');
        jfmt := regexp_replace(jfmt, 'Z+', chr(4), 'g');
        jfmt := replace(jfmt, chr(1), '''' || z_disp || '''');
        jfmt := replace(jfmt, chr(2), '''' || off_colon || '''');
        jfmt := replace(jfmt, chr(3),
                    '''' || CASE WHEN off_secs = 0 THEN 'Z' ELSE off_nocolon END || '''');
        jfmt := replace(jfmt, chr(4), '''' || off_nocolon || '''');
    END IF;

    RETURN to_char(ts, _apoc_java_fmt2(jfmt));
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- apoc.temporal.formatDuration(input, format) — APOC raises on null input
-- or format.
CREATE OR REPLACE FUNCTION apoc_temporal_formatduration(input JSONB, format TEXT)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF input IS NULL OR format IS NULL THEN
        RAISE EXCEPTION 'apoc.temporal.formatDuration: input and format must not be null';
    END IF;
    RETURN _apoc_dur_format(input, format);
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- apoc.temporal.toZonedTemporal(time, format, timezone) — parse a local
-- datetime string with a Java pattern and attach the zone; returns a zoned
-- datetime (component map).  Null time -> null.
CREATE OR REPLACE FUNCTION apoc_temporal_tozonedtemporal(time_str TEXT,
                                                         format TEXT DEFAULT 'yyyy-MM-dd HH:mm:ss',
                                                         timezone TEXT DEFAULT 'UTC')
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    ts TIMESTAMP;
BEGIN
    IF time_str IS NULL THEN
        RETURN NULL;
    END IF;
    IF format IS NULL OR timezone IS NULL THEN
        RAISE EXCEPTION 'apoc.temporal.toZonedTemporal: format and timezone must not be null';
    END IF;
    ts := to_timestamp(time_str,
        _apoc_java_fmt2(COALESCE(_apoc_named_fmt(format), format)))::timestamp;
    RETURN jsonb_build_object(
        'year',     extract(year FROM ts)::int,
        'month',    extract(month FROM ts)::int,
        'day',      extract(day FROM ts)::int,
        'hour',     extract(hour FROM ts)::int,
        'minute',   extract(minute FROM ts)::int,
        'second',   floor(extract(second FROM ts))::int,
        'timezone', timezone);
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- ---------- apoc.create.uuid* ----------

-- apoc.create.uuidBase64() — random UUID, base64-encoded (standard alphabet,
-- unpadded; 22 chars), like APOC.
CREATE OR REPLACE FUNCTION apoc_create_uuidbase64()
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT rtrim(encode(uuid_send(gen_random_uuid()), 'base64'), '=');
$$ LANGUAGE sql VOLATILE;

-- apoc.create.uuidBase64ToHex(base64Uuid) — base64 (unpadded ok) -> dashed
-- hexadecimal UUID string.  APOC raises on null.
CREATE OR REPLACE FUNCTION apoc_create_uuidbase64tohex(base64_uuid TEXT)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    h TEXT;
BEGIN
    IF base64_uuid IS NULL THEN
        RAISE EXCEPTION 'apoc.create.uuidBase64ToHex: input must not be null';
    END IF;
    h := encode(decode(base64_uuid ||
                       repeat('=', (4 - length(base64_uuid) % 4) % 4),
                       'base64'), 'hex');
    RETURN substr(h, 1, 8) || '-' || substr(h, 9, 4) || '-' ||
           substr(h, 13, 4) || '-' || substr(h, 17, 4) || '-' ||
           substr(h, 21, 12);
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- apoc.create.uuidHexToBase64(uuid) — dashed hexadecimal UUID -> unpadded
-- standard-alphabet base64 (22 chars).  APOC raises on null.
CREATE OR REPLACE FUNCTION apoc_create_uuidhextobase64(uuid_str TEXT)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF uuid_str IS NULL THEN
        RAISE EXCEPTION 'apoc.create.uuidHexToBase64: input must not be null';
    END IF;
    RETURN rtrim(encode(decode(replace(uuid_str, '-', ''), 'hex'), 'base64'), '=');
END;
$$ LANGUAGE plpgsql IMMUTABLE;
