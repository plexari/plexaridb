-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- pdb_cypher_bolt_packed: a statement's parameters in the packed form (the
-- PackStream subset the Bolt server sends), decoded straight into jsonb.
--
-- Every case below is one line, `SELECT pk('<hex>', '<json>');` for bytes
-- the decoder accepts (json: the text the Bolt server would send for the
-- same parameters) and `SELECT pk('<hex>', NULL);` for bytes it refuses.
-- The Bolt server's own tests read these lines too (bolt/src/values.rs), so
-- the encoder and the decoder hold to one list.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- 'same: <row>' when the packed bytes and the JSON give the same row;
-- 'refused: <detail>' when the decoder refuses the bytes.
CREATE FUNCTION pk(hex text, js text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    a text;
    b text;
    d text;
BEGIN
    BEGIN
        SELECT string_agg(r::text, ',') INTO a
          FROM plexaridb.pdb_cypher_bolt_packed('RETURN $p AS p', decode(hex, 'hex')) r;
    EXCEPTION WHEN invalid_parameter_value THEN
        GET STACKED DIAGNOSTICS d = PG_EXCEPTION_DETAIL;
        RETURN 'refused: ' || d;
    END;
    IF js IS NULL THEN
        RETURN 'ACCEPTED, expected a refusal: ' || a;
    END IF;
    SELECT string_agg(r::text, ',') INTO b
      FROM plexaridb.pdb_cypher_bolt('RETURN $p AS p', js::jsonb) r;
    RETURN CASE WHEN a = b THEN 'same: ' || left(a, 120)
                ELSE 'DIFFERENT: ' || a || ' vs ' || b END;
END $$;

-- ============================================================================
-- 1. The cases
-- ============================================================================
SELECT pk('a18170c0', '{"p":null}');  -- null
SELECT pk('a18170c2', '{"p":false}');  -- false
SELECT pk('a18170c3', '{"p":true}');  -- true
SELECT pk('a1817000', '{"p":0}');  -- integer 0
SELECT pk('a1817001', '{"p":1}');  -- integer 1
SELECT pk('a181707f', '{"p":127}');  -- integer 127
SELECT pk('a18170ff', '{"p":-1}');  -- integer -1
SELECT pk('a18170f0', '{"p":-16}');  -- integer -16
SELECT pk('a18170c8ef', '{"p":-17}');  -- integer -17
SELECT pk('a18170c880', '{"p":-128}');  -- integer -128
SELECT pk('a18170c90080', '{"p":128}');  -- integer 128
SELECT pk('a18170c9ff7f', '{"p":-129}');  -- integer -129
SELECT pk('a18170c97fff', '{"p":32767}');  -- integer 32767
SELECT pk('a18170c98000', '{"p":-32768}');  -- integer -32768
SELECT pk('a18170ca00008000', '{"p":32768}');  -- integer 32768
SELECT pk('a18170caffff7fff', '{"p":-32769}');  -- integer -32769
SELECT pk('a18170ca7fffffff', '{"p":2147483647}');  -- integer 2147483647
SELECT pk('a18170ca80000000', '{"p":-2147483648}');  -- integer -2147483648
SELECT pk('a18170cb0000000080000000', '{"p":2147483648}');  -- integer 2147483648
SELECT pk('a18170cbffffffff7fffffff', '{"p":-2147483649}');  -- integer -2147483649
SELECT pk('a18170cb7fffffffffffffff', '{"p":9223372036854775807}');  -- integer 9223372036854775807
SELECT pk('a18170cb8000000000000000', '{"p":-9223372036854775808}');  -- integer -9223372036854775808
SELECT pk('a18170c90005', '{"p":5}');  -- a tiny value in 16 bits
SELECT pk('a18170cbfffffffffffffffd', '{"p":-3}');  -- a tiny value in 64 bits
SELECT pk('a1817080', '{"p":""}');  -- empty string
SELECT pk('a181708f68c3a96c6c6f20e29c9320f09d849e', '{"p":"héllo ✓ 𝄞"}');  -- multibyte string
SELECT pk('a181708f787878787878787878787878787878', '{"p":"xxxxxxxxxxxxxxx"}');  -- 15-byte string
SELECT pk('a18170d01079797979797979797979797979797979', '{"p":"yyyyyyyyyyyyyyyy"}');  -- 16-byte string, 8-bit length
SELECT pk('a18170d1012c7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a', '{"p":"zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz"}');  -- 300-byte string, 16-bit length
SELECT pk('a18170d0026162', '{"p":"ab"}');  -- a short string in an 8-bit length
SELECT pk('a18170d2000000026162', '{"p":"ab"}');  -- a short string in a 32-bit length
SELECT pk('a1817090', '{"p":[]}');  -- empty list
SELECT pk('a18170a0', '{"p":{}}');  -- empty map
SELECT pk('a181709501c0816190a0', '{"p":[1,null,"a",[],{}]}');  -- a mixed list with a null
SELECT pk('a18170a2816202816101', '{"p":{"b":2,"a":1}}');  -- a map's keys out of order
SELECT pk('a18170a2816b01816b02', '{"p":{"k":1,"k":2}}');  -- a repeated key in a nested map
SELECT pk('a2817001817002', '{"p":1,"p":2}');  -- a repeated key at the top
SELECT pk('a18170a18001', '{"p":{"":1}}');  -- an empty key
SELECT pk('a18170a18a5f7064625f6c69745f3001', '{"p":{"_pdb_lit_0":1}}');  -- a key shaped like a literal's
SELECT pk('a18170d414000102030405060708090a0b0c0d0e0f10111213', '{"p":[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19]}');  -- a list of 20, 8-bit count
SELECT pk('a18170d811836b303000836b303101836b303202836b303303836b303404836b303505836b303606836b303707836b303808836b303909836b31300a836b31310b836b31320c836b31330d836b31340e836b31350f836b313610', '{"p":{"k00":0,"k01":1,"k02":2,"k03":3,"k04":4,"k05":5,"k06":6,"k07":7,"k08":8,"k09":9,"k10":10,"k11":11,"k12":12,"k13":13,"k14":14,"k15":15,"k16":16}}');  -- a map of 17, 8-bit count
SELECT pk('a18170d60000000105', '{"p":[5]}');  -- a list's count in 32 bits
SELECT pk('a18170da00000001816101', '{"p":{"a":1}}');  -- a map's count in 32 bits
SELECT pk('a1817091919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919107', '{"p":[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[7]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]}');  -- nesting at the limit (256)
SELECT pk('a181709191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919191919107', NULL);  -- nesting past the limit (257)
SELECT pk('', NULL);  -- no bytes
SELECT pk('90', NULL);  -- a list at the top
SELECT pk('01', NULL);  -- an integer at the top
SELECT pk('a18170c13ff8000000000000', NULL);  -- a float
SELECT pk('a18170cc0100', NULL);  -- bytes
SELECT pk('a18170b14401', NULL);  -- a structure (a date)
SELECT pk('a18170c4', NULL);  -- an unknown marker
SELECT pk('a1817083610062', NULL);  -- a NUL in a string
SELECT pk('a182610001', NULL);  -- a NUL in a key
SELECT pk('a1817082c328', NULL);  -- invalid UTF-8
SELECT pk('a1817082c0af', NULL);  -- an overlong form
SELECT pk('a1817083eda080', NULL);  -- a surrogate
SELECT pk('a1817084f4908080', NULL);  -- past U+10FFFF
SELECT pk('a10101', NULL);  -- a key that is not a string
SELECT pk('a181700100', NULL);  -- a byte after the map
SELECT pk('a18170856162', NULL);  -- a string past the end
SELECT pk('a18170d405', NULL);  -- a list claiming more than is left
SELECT pk('a18170d8038161', NULL);  -- a map claiming more than is left
SELECT pk('a18170d6ffffffff', NULL);  -- a list claiming 2^32-1
SELECT pk('a18170ca0001', NULL);  -- an integer cut short

-- ============================================================================
-- 2. Around the cases
-- ============================================================================

-- No parameters: a NULL runs as none, and an empty map binds none.
SELECT * FROM plexaridb.pdb_cypher_bolt_packed('RETURN 1 AS x', NULL);
SELECT * FROM plexaridb.pdb_cypher_bolt_packed('RETURN 1 AS x', '\xa0'::bytea);
SELECT * FROM plexaridb.pdb_cypher_bolt_packed('RETURN 1 AS x');
-- A NULL query is refused as pdb_cypher_bolt refuses it.
SELECT * FROM plexaridb.pdb_cypher_bolt_packed(NULL, '\xa0'::bytea);

-- The column order the Bolt server reads back is the same on both paths.
SELECT (SELECT string_agg(r::text, ',') FROM plexaridb.pdb_cypher_bolt_packed(
            'RETURN $b AS b, $a AS a', '\xa2816101816202'::bytea) r)
     = (SELECT string_agg(r::text, ',') FROM plexaridb.pdb_cypher_bolt(
            'RETURN $b AS b, $a AS a', '{"a":1,"b":2}'::jsonb) r) AS same_order;

-- Every proper prefix of a valid message is refused.
SELECT count(*) AS prefixes,
       count(*) FILTER (WHERE pk(left(h, 2 * k), NULL) LIKE 'refused:%') AS refused
  FROM (SELECT encode('\xa281610181629301a0c0'::bytea, 'hex') AS h) s,
       generate_series(0, 9) AS k;

-- The value cap, the Bolt server's 4,194,304 values (keys and the top map
-- counted; check-packed-params.sh holds the two caps equal): one list of
-- tiny integers past it is refused, before anything is built.
SELECT pk('a18170d6003ffffe' || repeat('01', 4194302), NULL) AS one_past_the_cap;
-- A list of 100,000 is taken.
SELECT * FROM plexaridb.pdb_cypher_bolt_packed(
    'RETURN size($p) AS n',
    '\xa18170d6000186a0'::bytea || decode(repeat('01', 100000), 'hex'));

-- The plan the JSON path cached serves the packed path's run of the same
-- statement in this session.
SELECT plexaridb.pdb_cypher_cache_stats()->'hits' AS hits_before \gset
SELECT * FROM plexaridb.pdb_cypher_bolt('RETURN $p + 1 AS q', '{"p":41}'::jsonb);
SELECT * FROM plexaridb.pdb_cypher_bolt_packed('RETURN $p + 1 AS q', '\xa181702a'::bytea);
SELECT (plexaridb.pdb_cypher_cache_stats()->>'hits')::bigint - :hits_before >= 1 AS reused;

-- A role with no privilege beyond PUBLIC's calls it like any other Cypher
-- entry point, and its refusals are the same.
SET client_min_messages = warning;
DROP ROLE IF EXISTS w550_packed_caller;
RESET client_min_messages;
CREATE ROLE w550_packed_caller NOLOGIN;
GRANT USAGE ON SCHEMA plexaridb TO w550_packed_caller;
SET ROLE w550_packed_caller;
SELECT * FROM plexaridb.pdb_cypher_bolt_packed('RETURN $p AS p', '\xa181700b'::bytea);
SELECT pk('a18170c1', NULL) AS float_refused;
RESET ROLE;
DROP OWNED BY w550_packed_caller;
DROP ROLE w550_packed_caller;

DROP FUNCTION pk(text, text);
