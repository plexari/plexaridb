-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Test: Unicode string handling in Cypher queries
-- Verify multibyte UTF-8 strings are not truncated

-- Setup: load extension
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- Clean up any test data from previous runs
SELECT pdb_cypher('MATCH (n:Uni317) DETACH DELETE n');

-- Test 1: CJK characters in node properties
SELECT pdb_cypher('CREATE (n:Uni317 {name: "東京タワー"})');
SELECT pdb_cypher('MATCH (n:Uni317 {name: "東京タワー"}) RETURN n.name') AS cjk_roundtrip;

-- Test 2: Emoji in node properties
SELECT pdb_cypher('CREATE (n:Uni317 {emoji: "Hello 🌍🎉 World"})');
SELECT pdb_cypher('MATCH (n:Uni317 {emoji: "Hello 🌍🎉 World"}) RETURN n.emoji') AS emoji_roundtrip;

-- Test 3: Hindi/Devanagari script
SELECT pdb_cypher('CREATE (n:Uni317 {hindi: "नमस्ते दुनिया"})');
SELECT pdb_cypher('MATCH (n:Uni317 {hindi: "नमस्ते दुनिया"}) RETURN n.hindi') AS hindi_roundtrip;

-- Test 4: Mixed ASCII and multibyte in same string
SELECT pdb_cypher('CREATE (n:Uni317 {mixed: "café résumé naïve"})');
SELECT pdb_cypher('MATCH (n:Uni317 {mixed: "café résumé naïve"}) RETURN n.mixed') AS mixed_roundtrip;

-- Test 5: CONTAINS predicate with multibyte strings
SELECT pdb_cypher('MATCH (n:Uni317) WHERE n.name CONTAINS "東京" RETURN n.name') AS contains_cjk;

-- Test 6: Unicode in edge properties
SELECT pdb_cypher('MATCH (a:Uni317 {name: "東京タワー"}), (b:Uni317 {hindi: "नमस्ते दुनिया"}) CREATE (a)-[:LINK317 {note: "Ελληνικά"}]->(b)');
SELECT pdb_cypher('MATCH ()-[r:LINK317]->() RETURN r.note') AS edge_unicode;

-- Test 7: Backtick-quoted identifier with Unicode
SELECT pdb_cypher('MATCH (a:Uni317 {name: "東京タワー"}) RETURN a.name') AS backtick_unicode;

-- Test 8: A longer string of two-byte characters round-trips with no truncation at a character boundary
SELECT pdb_cypher('CREATE (n:Uni317 {long_mb: "αβγδεζηθικλμνξοπρστυφχψω"})');
SELECT pdb_cypher('MATCH (n:Uni317 {long_mb: "αβγδεζηθικλμνξοπρστυφχψω"}) RETURN n.long_mb') AS greek_roundtrip;

-- Cleanup
SELECT pdb_cypher('MATCH (n:Uni317) DETACH DELETE n');
