-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- PlexariDB Text Search Tests
-- Tests textSearch, textSearchScore, fuzzyMatch, fuzzyScore functions

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;
CREATE EXTENSION IF NOT EXISTS pg_trgm;

-- ============================================================================
-- Setup: Create test graph with text content
-- ============================================================================

SELECT pdb_cypher('CREATE (d:TextDoc {title: "Introduction to Graph Databases", content: "Graph databases store data as nodes and edges, enabling powerful traversal queries."}) RETURN d.title');
SELECT pdb_cypher('CREATE (d:TextDoc {title: "SQL Performance Tuning", content: "Learn how to optimize SQL queries for better database performance."}) RETURN d.title');
SELECT pdb_cypher('CREATE (d:TextDoc {title: "Machine Learning Basics", content: "An introduction to neural networks, deep learning, and artificial intelligence."}) RETURN d.title');
SELECT pdb_cypher('CREATE (d:TextDoc {title: "PostgreSQL Extensions", content: "PostgreSQL supports custom extensions for graph analytics and full-text search."}) RETURN d.title');

-- ============================================================================
-- Section 1: textSearch() - Full-text search boolean function
-- ============================================================================

-- 1a. Basic match
SELECT pdb_cypher('RETURN textSearch("Graph databases store data as nodes", "graph database") AS result');

-- 1b. No match
SELECT pdb_cypher('RETURN textSearch("hello world", "database") AS result');

-- 1c. textSearch in WHERE clause
SELECT * FROM pdb_cypher('MATCH (d:TextDoc) WHERE textSearch(d.content, "graph traversal") RETURN d.title');

-- 1d. textSearch with custom config
SELECT pdb_cypher('RETURN textSearch("El motor de base de datos", "motor datos", "spanish") AS result');

-- 1e. Null handling
SELECT pdb_cypher('RETURN textSearch(null, "test") AS result');

-- ============================================================================
-- Section 2: textSearchScore() - Relevance scoring
-- ============================================================================

-- 2a. Score for matching content
SELECT * FROM pdb_cypher('MATCH (d:TextDoc) RETURN d.title, textSearchScore(d.content, "database") AS score ORDER BY score DESC LIMIT 2');

-- 2b. Score for non-matching content
SELECT pdb_cypher('RETURN textSearchScore("hello world", "database") AS score');

-- ============================================================================
-- Section 3: fuzzyMatch() - Trigram-based fuzzy matching
-- ============================================================================

-- 3a. Close match (default threshold 0.3)
SELECT pdb_cypher('RETURN fuzzyMatch("Alice", "Alic") AS result');

-- 3b. No match (too different)
SELECT pdb_cypher('RETURN fuzzyMatch("Alice", "xyz") AS result');

-- 3c. Custom threshold
SELECT pdb_cypher('RETURN fuzzyMatch("PostgreSQL", "Postges", 0.3) AS result');

-- 3d. fuzzyMatch in WHERE clause
SELECT * FROM pdb_cypher('MATCH (d:TextDoc) WHERE fuzzyMatch(d.title, "Introdution Graph", 0.2) RETURN d.title');

-- ============================================================================
-- Section 4: fuzzyScore() - Trigram similarity score
-- ============================================================================

-- 4a. High similarity
SELECT pdb_cypher('RETURN fuzzyScore("PostgreSQL", "PostgreSQ") AS score');

-- 4b. Low similarity
SELECT pdb_cypher('RETURN fuzzyScore("PostgreSQL", "MongoDB") AS score');

-- 4c. fuzzyScore in RETURN with ORDER BY
SELECT * FROM pdb_cypher('MATCH (d:TextDoc) RETURN d.title, fuzzyScore(d.title, "Machine Learn") AS sim ORDER BY sim DESC LIMIT 2');

-- ============================================================================
-- Section 5: Combined text search with graph patterns
-- ============================================================================

-- 5a. Create relationships between documents
SELECT pdb_cypher('MATCH (a:TextDoc {title: "Introduction to Graph Databases"}), (b:TextDoc {title: "PostgreSQL Extensions"}) CREATE (a)-[:RELATED_TO]->(b) RETURN a.title');
SELECT pdb_cypher('MATCH (a:TextDoc {title: "SQL Performance Tuning"}), (b:TextDoc {title: "PostgreSQL Extensions"}) CREATE (a)-[:RELATED_TO]->(b) RETURN a.title');

-- 5b. Graph traversal + text search
SELECT * FROM pdb_cypher('MATCH (a:TextDoc)-[:RELATED_TO]->(b:TextDoc) WHERE textSearch(b.content, "graph analytics") RETURN a.title AS source, b.title AS target');

-- 5c. Graph traversal + fuzzy match
SELECT * FROM pdb_cypher('MATCH (d:TextDoc) WHERE fuzzyMatch(d.title, "Machin Learnng Bascs", 0.3) RETURN d.title');

-- textSearch with custom language config
SELECT pdb_cypher('RETURN textSearch("El motor de base de datos", "motor datos", "spanish") AS result');

-- null input returns null
SELECT pdb_cypher('RETURN textSearch(null, "test") AS result');

-- textSearchScore zero for non-matching
SELECT pdb_cypher('RETURN textSearchScore("hello world", "database optimization") AS score');

-- fuzzyMatch with custom threshold
SELECT pdb_cypher('RETURN fuzzyMatch("PostgreSQL", "Postges", 0.3) AS result');

-- fuzzyMatch null handling
SELECT pdb_cypher('RETURN fuzzyMatch(null, "test") AS result');

-- fuzzyScore zero for dissimilar strings
SELECT pdb_cypher('RETURN fuzzyScore("PostgreSQL", "MongoDB") AS score');

-- stemming match (optimize matches optimizing)
SELECT * FROM pdb_cypher('MATCH (d:TextDoc) WHERE textSearch(d.content, "optimize") RETURN d.title AS title');

-- ============================================================================
-- Cleanup
-- ============================================================================
SELECT pdb_cypher('MATCH (d:TextDoc) DETACH DELETE d RETURN count(d)');
