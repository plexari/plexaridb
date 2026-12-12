-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Tests variable shadowing and scope in CALL subqueries.
-- The cases follow those reported in Neo4j issue 13651 and Apache AGE
-- issue 1690: a variable in a nested CALL subquery must not be reported
-- as shadowing an outer one when it is not.

-- Clean up and set up.
SELECT pdb_cypher('MATCH (n) DETACH DELETE n RETURN count(*)');
SELECT pdb_cypher('CREATE (a:Person {name: "Alice"}), (b:Person {name: "Bob"}), (c:Person {name: "Charlie"}), (a)-[:KNOWS]->(b), (b)-[:KNOWS]->(c), (a)-[:KNOWS]->(c) RETURN count(*)');

-- ============================================================
-- Section 1: Basic correlated CALL subquery with outer variable
-- ============================================================

SELECT pdb_cypher('
  MATCH (n:Person)
  CALL { WITH n MATCH (n)-[:KNOWS]->(m) RETURN count(m) AS cnt }
  RETURN n.name AS name, cnt
  ORDER BY name
');

-- ============================================================
-- Section 2: Nested CALL subquery (double nesting)
-- ============================================================

SELECT pdb_cypher('
  MATCH (n:Person)
  CALL {
    WITH n
    CALL {
      With n
      MATCH (n)-[:KNOWS]->(m)
      RETURN count(m) AS inner_cnt
    }
    RETURN inner_cnt
  }
  RETURN n.name AS name, inner_cnt
  ORDER BY name
');

-- ============================================================
-- Section 3: Triple-nested CALL
-- ============================================================

SELECT pdb_cypher('
  MATCH (a:Person {name: "Alice"})
  CALL {
    With a
    CALL {
      With a
      CALL {
        With a
        RETURN a.name AS deep_name
      }
      RETURN deep_name
    }
    RETURN deep_name
  }
  RETURN a.name AS name, deep_name
');

-- ============================================================
-- Section 4: CALL returns variable that shadows outer
-- ============================================================

SELECT pdb_cypher('
  MATCH (n:Person {name: "Alice"})
  CALL { With n RETURN n.name AS n }
  RETURN n
');

-- ============================================================
-- Section 5: Multiple variables imported into CALL
-- ============================================================

SELECT pdb_cypher('
  MATCH (a:Person {name: "Alice"})-[:KNOWS]->(b:Person)
  CALL {
    With a, b
    RETURN a.name + " knows " + b.name AS sentence
  }
  RETURN sentence
  ORDER BY sentence
');

-- ============================================================
-- Section 6: Scalar variable import into CALL
-- ============================================================

SELECT pdb_cypher('
  With 5 AS x
  CALL {
    With x
    RETURN x * 2 AS doubled
  }
  RETURN x, doubled
');

-- ============================================================
-- Section 7: Uncorrelated CALL with same variable name
-- ============================================================

SELECT pdb_cypher('
  MATCH (n:Person {name: "Alice"})
  CALL {
    MATCH (n:Person {name: "Bob"})
    RETURN n.name AS other_name
  }
  RETURN n.name AS name, other_name
');

-- ============================================================
-- Section 8: Sequential CALL subqueries
-- ============================================================

SELECT pdb_cypher('
  MATCH (n:Person {name: "Alice"})
  CALL { With n RETURN n.name AS x }
  CALL { With x RETURN x + "!" AS y }
  RETURN x, y
');

-- ============================================================
-- Section 9: Multiple CALL subqueries referencing same outer var
-- ============================================================

SELECT pdb_cypher('
  MATCH (n:Person {name: "Alice"})
  CALL { With n MATCH (n)-[:KNOWS]->(a) RETURN count(a) AS out_count }
  CALL { With n MATCH (b)-[:KNOWS]->(n) RETURN count(b) AS in_count }
  RETURN n.name AS name, out_count, in_count
');

-- ============================================================
-- Section 10: WITH and aggregation inside CALL return the count, not NULL
-- ============================================================

SELECT pdb_cypher('
  MATCH (n:Person)
  CALL {
    With n
    MATCH (n)-[:KNOWS]->(m)
    With n, count(m) AS cnt
    RETURN cnt
  }
  RETURN n.name AS person, cnt
  ORDER BY person
');

-- ============================================================
-- Section 11: WITH count(m) AS cnt, aggregated over a relationship match
-- ============================================================

SELECT pdb_cypher('
  MATCH (n:Person)-[:KNOWS]->(m)
  With count(m) AS cnt
  RETURN cnt
');

-- ============================================================
-- Section 12: Grouped WITH aggregation
-- ============================================================

SELECT pdb_cypher('
  MATCH (n:Person)-[:KNOWS]->(m)
  With n.name AS person, count(m) AS cnt
  RETURN person, cnt
  ORDER BY person
');

-- ============================================================
-- Section 13: CASE with aggregation through WITH in CALL
-- ============================================================

SELECT pdb_cypher('
  MATCH (n:Person)
  CALL {
    With n
    MATCH (n)-[:KNOWS]->(m)
    With n, count(m) AS cnt
    RETURN CASE WHEN cnt > 1 THEN "popular" ELSE "normal" END AS status
  }
  RETURN n.name AS person, status
  ORDER BY person
');

-- ============================================================
-- Section 14: Edge variable import into CALL
-- ============================================================

SELECT pdb_cypher('
  MATCH (a:Person)-[r:KNOWS]->(b:Person)
  CALL {
    With r, b
    RETURN type(r) AS rel_type, b.name AS target
  }
  RETURN a.name AS src, rel_type, target
  ORDER BY src, target
');

-- ============================================================
-- Section 15: WITH alias rename in CALL import
-- ============================================================

SELECT pdb_cypher('
  MATCH (n:Person {name: "Alice"})
  CALL {
    With n AS x
    RETURN x.name AS inner_name
  }
  RETURN n.name AS outer_name, inner_name
');

-- ============================================================
-- Section 16: CALL output used in subsequent MATCH
-- ============================================================

SELECT pdb_cypher('
  MATCH (n:Person {name: "Alice"})
  CALL {
    With n
    MATCH (n)-[:KNOWS]->(m)
    RETURN m
  }
  MATCH (m)-[:KNOWS]->(target)
  RETURN m.name AS hop1, target.name AS hop2
  ORDER BY hop1, hop2
');

-- ============================================================
-- Section 17: List comprehension in CALL with imported var
-- ============================================================

SELECT pdb_cypher('
  MATCH (n:Person)
  CALL {
    With n
    MATCH (n)-[:KNOWS]->(m)
    With n, m ORDER BY m.name
    With n, collect(m.name) AS names
    RETURN [x IN names WHERE x > n.name] AS filtered
  }
  RETURN n.name AS person, filtered
  ORDER BY person
');

-- ============================================================
-- Section 18: OPTIONAL MATCH + collect in CALL
-- ============================================================

SELECT pdb_cypher('
  MATCH (n:Person)
  CALL {
    With n
    OPTIONAL MATCH (n)-[:KNOWS]->(friend:Person)
    RETURN collect(friend.name) AS friends
  }
  RETURN n.name AS person, friends
  ORDER BY person
');

-- ============================================================
-- Section 19: COUNT {} subquery expression inside CALL
-- ============================================================

SELECT pdb_cypher('
  MATCH (n:Person)
  CALL {
    With n
    RETURN COUNT { (n)-[:KNOWS]->() } AS friend_count
  }
  RETURN n.name AS name, friend_count
  ORDER BY name
');

-- ============================================================
-- Section 20: EXISTS {} with outer variable reference
-- ============================================================

SELECT pdb_cypher('
  MATCH (n:Person)
  WHERE EXISTS { MATCH (n)-[:KNOWS]->() }
  RETURN n.name AS has_friends
  ORDER BY has_friends
');

-- Clean up.
SELECT pdb_cypher('MATCH (n) DETACH DELETE n RETURN count(*)');
