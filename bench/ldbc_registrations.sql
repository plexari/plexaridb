-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0
--
-- The store columns and indexes an LDBC SNB graph carries: one list, read
-- by bench/load_ldbc.sh (inside or just before its build's transaction, so
-- that build captures them) and by the LDBC harness
-- (bench/comparisons/workloads/ldbc_snb.py, HOT_PROPERTY_REGISTRATIONS).
-- A registered property is read from its store column, not the node's
-- JSONB; a registration made after a build is invisible until the next.
-- One statement per line; a registration is idempotent.

-- Message creationDate: ic2's top-k (pdb_csr_topk, Cypher's bounded
-- chain) and ic4's date window read it per message.
SELECT pdb_store_register_hot_property('creationDate', 'Post');
SELECT pdb_store_register_hot_property('creationDate', 'Comment');
SELECT pdb_store_register_hot_property('id', 'Person');
-- Forum.id: the two-hop degree arm (the store's walk of the middle hop of
-- a count(DISTINCT ...) grouped by the middle node's keys) serves ic5's
-- aggregate only when a key is a store column the build has proved
-- unique; without it the Bolt path materialises every forum row.
SELECT pdb_store_register_hot_property('id', 'Forum');
-- Person.firstName as a str column with its value-sorted pairs, which
-- ic1's SQL form looks the name up through.
SELECT pdb_store_register_node_index('Person', 'firstName', 'str');
-- The LDBC reference schema's id indexes (Neo4j's person_id, post_id and
-- the rest): a Cypher {id: N} anchor resolves through the value-sorted
-- pairs instead of a pass over the label.
SELECT pdb_store_register_node_index('Person', 'id', 'int64');
SELECT pdb_store_register_node_index('Post', 'id', 'int64');
SELECT pdb_store_register_node_index('Comment', 'id', 'int64');
SELECT pdb_store_register_node_index('Forum', 'id', 'int64');
SELECT pdb_store_register_node_index('Tag', 'id', 'int64');
SELECT pdb_store_register_node_index('TagClass', 'id', 'int64');
SELECT pdb_store_register_node_index('Place', 'id', 'int64');
SELECT pdb_store_register_node_index('Organisation', 'id', 'int64');
-- More scalar properties of the node types, as typed columns: the store
-- then keeps each value once, in a column of its type (an integer, a
-- string block, or a dictionary of the distinct values), instead of
-- repeating the key and the value in every node's JSONB record.  A node
-- whose every property is a column keeps no record at all.  What is not
-- listed stays in the node's record: a message's text, a Post's image
-- file name, and the properties of the small types.
-- A message's address is a dictionary and not a string block: a string
-- block is addressed with 32-bit offsets, and the addresses of every
-- Comment of the largest scale factor together pass two gigabytes.
SELECT pdb_store_register_node_column('Comment', 'creationDate', 'int64');
SELECT pdb_store_register_node_column('Comment', 'length', 'int64');
SELECT pdb_store_register_node_column('Comment', 'browserUsed', 'interned');
SELECT pdb_store_register_node_column('Comment', 'locationIP', 'interned');
SELECT pdb_store_register_node_column('Post', 'creationDate', 'int64');
SELECT pdb_store_register_node_column('Post', 'length', 'int64');
SELECT pdb_store_register_node_column('Post', 'browserUsed', 'interned');
SELECT pdb_store_register_node_column('Post', 'locationIP', 'interned');
SELECT pdb_store_register_node_column('Post', 'language', 'interned');
SELECT pdb_store_register_node_column('Person', 'creationDate', 'int64');
SELECT pdb_store_register_node_column('Person', 'lastName', 'str');
SELECT pdb_store_register_node_column('Person', 'birthday', 'str');
SELECT pdb_store_register_node_column('Person', 'locationIP', 'str');
SELECT pdb_store_register_node_column('Person', 'gender', 'interned');
SELECT pdb_store_register_node_column('Person', 'browserUsed', 'interned');
SELECT pdb_store_register_node_column('Forum', 'creationDate', 'int64');
SELECT pdb_store_register_node_column('Forum', 'title', 'str');
SELECT pdb_store_register_node_column('Organisation', 'name', 'str');
SELECT pdb_store_register_node_column('Organisation', 'url', 'str');
SELECT pdb_store_register_node_column('Tag', 'name', 'str');
SELECT pdb_store_register_node_column('Tag', 'url', 'str');
-- ic11's sort key.
SELECT pdb_store_register_hot_edge_property('workFrom', 'WORKS_AT');
-- An edge whose every property is a registered hot property with an
-- exact int64 value keeps no other record of its properties at the build
-- (a covered edge); these four, with workFrom above, cover every LDBC
-- edge that carries properties.
SELECT pdb_store_register_hot_edge_property('creationDate', 'LIKES');
SELECT pdb_store_register_hot_edge_property('creationDate', 'KNOWS');
SELECT pdb_store_register_hot_edge_property('joinDate', 'HAS_MEMBER');
SELECT pdb_store_register_hot_edge_property('classYear', 'STUDY_AT');
