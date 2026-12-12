-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0
--
-- temporal.sql -- Dates and times: temporal arithmetic, working days, locale names,
-- time zones and date validation.

-- ============================================================================

-- Temporal Type Operations

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_temporal_diff(p_value1 TEXT, p_value2 TEXT)
RETURNS INTERVAL
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    -- Try timestamp diff
    BEGIN
        RETURN p_value1::TIMESTAMPTZ - p_value2::TIMESTAMPTZ;
    EXCEPTION
        WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
        WHEN OTHERS THEN NULL;
    END;
    -- Try date diff
    BEGIN
        RETURN (p_value1::DATE - p_value2::DATE) * INTERVAL '1 day';
    EXCEPTION
        WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
        WHEN OTHERS THEN NULL;
    END;
    -- Try time diff
    BEGIN
        RETURN p_value1::TIME - p_value2::TIME;
    EXCEPTION
        WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
        WHEN OTHERS THEN NULL;
    END;
    RAISE EXCEPTION 'Cannot compute difference between "%" and "%"', p_value1, p_value2;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_temporal_type(p_value TEXT)
RETURNS TEXT
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    -- Try specific types in order of specificity
    BEGIN PERFORM p_value::TIME; RETURN 'time'; EXCEPTION WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE; WHEN OTHERS THEN NULL; END;
    BEGIN PERFORM p_value::DATE;
        -- Distinguish date from timestamp
        IF p_value !~ '[T ]' OR p_value ~ '^\d{4}-\d{2}-\d{2}$' THEN RETURN 'date'; END IF;
    EXCEPTION WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE; WHEN OTHERS THEN NULL; END;
    BEGIN PERFORM p_value::TIMESTAMPTZ; RETURN 'timestamp'; EXCEPTION WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE; WHEN OTHERS THEN NULL; END;
    BEGIN PERFORM p_value::INTERVAL; RETURN 'interval'; EXCEPTION WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE; WHEN OTHERS THEN NULL; END;
    RETURN 'unknown';
END;
$$;
COMMENT ON FUNCTION pdb_temporal_diff(TEXT, TEXT) IS 'Compute interval difference between two temporal values.';
COMMENT ON FUNCTION pdb_temporal_type(TEXT) IS 'Detect temporal type of a string value.';

-- ============================================================================

-- Working Days Between Dates

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_working_days(p_start DATE, p_end DATE)
RETURNS INTEGER
LANGUAGE sql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT COUNT(*)::INTEGER
    FROM generate_series(
        LEAST(p_start, p_end),
        GREATEST(p_start, p_end) - INTERVAL '1 day',
        '1 day'::INTERVAL
    ) d
    WHERE EXTRACT(DOW FROM d) NOT IN (0, 6);
$$;

CREATE OR REPLACE FUNCTION pdb_add_working_days(p_start DATE, p_days INTEGER)
RETURNS DATE
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_current DATE := p_start;
    v_remaining INTEGER := ABS(p_days);
    v_direction INTEGER := CASE WHEN p_days >= 0 THEN 1 ELSE -1 END;
BEGIN
    IF p_start IS NULL OR p_days IS NULL THEN RETURN NULL; END IF;
    WHILE v_remaining > 0 LOOP
        v_current := v_current + (v_direction || ' day')::INTERVAL;
        IF EXTRACT(DOW FROM v_current) NOT IN (0, 6) THEN
            v_remaining := v_remaining - 1;
        END IF;
    END LOOP;
    RETURN v_current;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_is_working_day(p_date DATE)
RETURNS BOOLEAN
LANGUAGE sql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT EXTRACT(DOW FROM p_date) NOT IN (0, 6);
$$;

COMMENT ON FUNCTION pdb_working_days(DATE, DATE) IS 'Count working days (Mon-Fri) between two dates, excluding end date.';
COMMENT ON FUNCTION pdb_add_working_days(DATE, INTEGER) IS 'Add N working days to a date (negative for subtraction).';
COMMENT ON FUNCTION pdb_is_working_day(DATE) IS 'Check if a date is a working day (Mon-Fri).';

CREATE OR REPLACE FUNCTION pdb_is_am(p_ts TIMESTAMP)
RETURNS BOOLEAN
LANGUAGE sql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT EXTRACT(HOUR FROM p_ts) < 12;
$$;

CREATE OR REPLACE FUNCTION pdb_to_12hour(p_hour INTEGER)
RETURNS JSONB
LANGUAGE sql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT jsonb_build_object(
        'hour', CASE
            WHEN p_hour = 0 THEN 12
            WHEN p_hour > 12 THEN p_hour - 12
            ELSE p_hour
        END,
        'period', CASE WHEN p_hour < 12 THEN 'AM' ELSE 'PM' END
    );
$$;
COMMENT ON FUNCTION pdb_is_am(TIMESTAMP) IS 'Check if timestamp is in AM (before noon).';
COMMENT ON FUNCTION pdb_to_12hour(INTEGER) IS 'Convert 24-hour value (0-23) to 12-hour with AM/PM.';

CREATE OR REPLACE FUNCTION pdb_temporal_diff(p_ts1 TIMESTAMPTZ, p_ts2 TIMESTAMPTZ)
RETURNS INTERVAL 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF p_ts1 IS NULL OR p_ts2 IS NULL THEN RETURN NULL; END IF;
    RETURN p_ts1 - p_ts2;
END;
$$ LANGUAGE plpgsql IMMUTABLE;
COMMENT ON FUNCTION pdb_temporal_diff(TIMESTAMPTZ, TIMESTAMPTZ) IS 'Null-safe timestamp difference.';

-- ============================================================================

-- Date Validation Utilities

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_date_valid(p_date TEXT, p_format TEXT DEFAULT 'YYYY-MM-DD')
RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF p_date IS NULL THEN RETURN FALSE; END IF;
    PERFORM to_date(p_date, p_format);
    IF p_format = 'YYYY-MM-DD' THEN
        IF substring(p_date FROM 9 FOR 2) = '00' THEN RETURN FALSE; END IF;
        IF substring(p_date FROM 6 FOR 2) = '00' THEN RETURN FALSE; END IF;
    END IF;
    RETURN TRUE;
EXCEPTION
    WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
    WHEN OTHERS THEN
    RETURN FALSE;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

COMMENT ON FUNCTION pdb_date_valid(TEXT, TEXT) IS 'Validate date string including zero day/month check.';

-- ============================================================================

-- Locale-Sensitive Temporal Functions

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_date_format_locale(p_ts TIMESTAMPTZ, p_format TEXT DEFAULT 'YYYY-MM-DD HH24:MI:SS',
    p_locale TEXT DEFAULT 'en_US')
RETURNS TEXT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM set_config('lc_time', p_locale, true);
    RETURN to_char(p_ts, p_format);
EXCEPTION
    WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
    WHEN OTHERS THEN
    RETURN to_char(p_ts, p_format);
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_day_name(p_ts TIMESTAMPTZ, p_locale TEXT DEFAULT 'en_US')
RETURNS TEXT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM set_config('lc_time', p_locale, true);
    RETURN trim(to_char(p_ts, 'TMDay'));
EXCEPTION
    WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
    WHEN OTHERS THEN
    RETURN trim(to_char(p_ts, 'TMDay'));
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_month_name(p_ts TIMESTAMPTZ, p_locale TEXT DEFAULT 'en_US')
RETURNS TEXT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM set_config('lc_time', p_locale, true);
    RETURN trim(to_char(p_ts, 'TMMonth'));
EXCEPTION
    WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
    WHEN OTHERS THEN
    RETURN trim(to_char(p_ts, 'TMMonth'));
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_date_format_locale(TIMESTAMPTZ, TEXT, TEXT) IS 'Format timestamp with locale support.';
COMMENT ON FUNCTION pdb_day_name(TIMESTAMPTZ, TEXT) IS 'Get day name with locale support.';
COMMENT ON FUNCTION pdb_month_name(TIMESTAMPTZ, TEXT) IS 'Get month name with locale support.';

-- ============================================================================

-- Consistent DATE_DIFF and DATE_ADD

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_date_diff(p_unit TEXT, p_start TIMESTAMPTZ, p_end TIMESTAMPTZ)
RETURNS BIGINT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_diff INTERVAL;
BEGIN
    v_diff := p_end - p_start;
    RETURN CASE upper(p_unit)
        WHEN 'MILLISECOND' THEN (EXTRACT(EPOCH FROM v_diff) * 1000)::bigint
        WHEN 'SECOND' THEN EXTRACT(EPOCH FROM v_diff)::bigint
        WHEN 'MINUTE' THEN (EXTRACT(EPOCH FROM v_diff) / 60)::bigint
        WHEN 'HOUR' THEN (EXTRACT(EPOCH FROM v_diff) / 3600)::bigint
        WHEN 'DAY' THEN (EXTRACT(EPOCH FROM v_diff) / 86400)::bigint
        WHEN 'WEEK' THEN (EXTRACT(EPOCH FROM v_diff) / 604800)::bigint
        WHEN 'MONTH' THEN ((EXTRACT(YEAR FROM age(p_end, p_start)) * 12) + EXTRACT(MONTH FROM age(p_end, p_start)))::bigint
        WHEN 'YEAR' THEN EXTRACT(YEAR FROM age(p_end, p_start))::bigint
        ELSE NULL
    END;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

CREATE OR REPLACE FUNCTION pdb_date_add(p_ts TIMESTAMPTZ, p_amount INTEGER, p_unit TEXT)
RETURNS TIMESTAMPTZ 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN CASE upper(p_unit)
        WHEN 'MILLISECOND' THEN p_ts + (p_amount || ' milliseconds')::interval
        WHEN 'SECOND' THEN p_ts + (p_amount || ' seconds')::interval
        WHEN 'MINUTE' THEN p_ts + (p_amount || ' minutes')::interval
        WHEN 'HOUR' THEN p_ts + (p_amount || ' hours')::interval
        WHEN 'DAY' THEN p_ts + (p_amount || ' days')::interval
        WHEN 'WEEK' THEN p_ts + (p_amount || ' weeks')::interval
        WHEN 'MONTH' THEN p_ts + (p_amount || ' months')::interval
        WHEN 'YEAR' THEN p_ts + (p_amount || ' years')::interval
        ELSE NULL
    END;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

CREATE OR REPLACE FUNCTION pdb_date_subtract(p_ts TIMESTAMPTZ, p_amount INTEGER, p_unit TEXT)
RETURNS TIMESTAMPTZ 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN pdb_date_add(p_ts, -p_amount, p_unit);
END;
$$ LANGUAGE plpgsql IMMUTABLE;

COMMENT ON FUNCTION pdb_date_diff(TEXT, TIMESTAMPTZ, TIMESTAMPTZ) IS 'Consistent date difference in specified units.';
COMMENT ON FUNCTION pdb_date_add(TIMESTAMPTZ, INTEGER, TEXT) IS 'Add time units to timestamp consistently.';
COMMENT ON FUNCTION pdb_date_subtract(TIMESTAMPTZ, INTEGER, TEXT) IS 'Subtract time units from timestamp consistently.';

-- ============================================================================

-- Better Timezone Handling

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_timezone_offset(p_tz TEXT, p_at TIMESTAMPTZ DEFAULT now())
RETURNS INTERVAL 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_utc TIMESTAMP;
    v_local TIMESTAMP;
BEGIN
    v_utc := p_at AT TIME ZONE 'UTC';
    v_local := p_at AT TIME ZONE p_tz;
    RETURN v_local - v_utc;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_list_timezones(p_filter TEXT DEFAULT NULL)
RETURNS TABLE(tz_name TEXT, utc_offset INTERVAL, is_dst BOOLEAN) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT t.name::text, t.utc_offset, t.is_dst
    FROM pg_timezone_names t
    WHERE (p_filter IS NULL OR t.name ILIKE '%' || p_filter || '%')
    ORDER BY t.utc_offset, t.name
    LIMIT 200;
END;
$$ LANGUAGE plpgsql;
COMMENT ON FUNCTION pdb_timezone_offset(TEXT, TIMESTAMPTZ) IS 'Get UTC offset for a timezone.';
COMMENT ON FUNCTION pdb_list_timezones(TEXT) IS 'List available timezones with optional filter.';

-- =============================================================================

-- DATE_ADD Edge Cases

-- =============================================================================

CREATE OR REPLACE FUNCTION pdb_date_add_safe(p_date DATE, p_interval INTERVAL)
RETURNS DATE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_result DATE;
BEGIN
    v_result := p_date + p_interval;
    RETURN v_result;
EXCEPTION
    WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
    WHEN OTHERS THEN
    -- Handle overflow (e.g., adding to max date)
    RETURN NULL;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

CREATE OR REPLACE FUNCTION pdb_date_add_months(p_date DATE, p_months INTEGER)
RETURNS DATE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_result DATE;
    v_year INTEGER;
    v_month INTEGER;
    v_day INTEGER;
    v_max_day INTEGER;
BEGIN
    v_year := extract(year FROM p_date);
    v_month := extract(month FROM p_date) + p_months;
    v_day := extract(day FROM p_date);
    -- Normalize month
    WHILE v_month > 12 LOOP v_year := v_year + 1; v_month := v_month - 12; END LOOP;
    WHILE v_month < 1 LOOP v_year := v_year - 1; v_month := v_month + 12; END LOOP;
    -- Clamp day to last day of target month
    v_max_day := extract(day FROM (make_date(v_year, v_month, 1) + INTERVAL '1 month - 1 day'));
    IF v_day > v_max_day THEN v_day := v_max_day; END IF;
    RETURN make_date(v_year, v_month, v_day);
END;
$$ LANGUAGE plpgsql IMMUTABLE;

CREATE OR REPLACE FUNCTION pdb_is_leap_year(p_year INTEGER)
RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN (p_year % 4 = 0 AND p_year % 100 != 0) OR (p_year % 400 = 0);
END;
$$ LANGUAGE plpgsql IMMUTABLE;

COMMENT ON FUNCTION pdb_date_add_safe(DATE, INTERVAL) IS 'Safe date addition that returns NULL on overflow.';
COMMENT ON FUNCTION pdb_date_add_months(DATE, INTEGER) IS 'Add months to a date, clamping to end of month (e.g., Jan 31 + 1 month = Feb 28).';
COMMENT ON FUNCTION pdb_is_leap_year(INTEGER) IS 'Check if a year is a leap year.';
