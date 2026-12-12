---
title: "Tutorial: Recommendation Engine"
description: Build a user-product purchase graph and generate recommendations with Jaccard similarity, Adamic-Adar, collaborative filtering, and link prediction.
---

Build a bipartite user-product graph, then generate "customers who bought X also bought Y" recommendations two ways: graph similarity functions in SQL, and a collaborative-filtering query in Cypher.

## The Graph

Four users, five products, eleven purchases:

| User | Purchases |
|------|-----------|
| Alice | Laptop, Headphones, Book: Graph Theory |
| Bob | Laptop, Headphones, Book: Algorithms |
| Charlie | Book: Graph Theory, Book: Algorithms, Coffee Maker |
| Diana | Laptop, Coffee Maker |

## Setup

```sql
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (955001, 'TutRecUser', ARRAY['TutRecUser'], '{"name": "Alice"}'),
  (955002, 'TutRecUser', ARRAY['TutRecUser'], '{"name": "Bob"}'),
  (955003, 'TutRecUser', ARRAY['TutRecUser'], '{"name": "Charlie"}'),
  (955004, 'TutRecUser', ARRAY['TutRecUser'], '{"name": "Diana"}'),
  (955011, 'TutRecProduct', ARRAY['TutRecProduct'], '{"name": "Laptop",             "category": "electronics"}'),
  (955012, 'TutRecProduct', ARRAY['TutRecProduct'], '{"name": "Headphones",         "category": "electronics"}'),
  (955013, 'TutRecProduct', ARRAY['TutRecProduct'], '{"name": "Book: Graph Theory", "category": "books"}'),
  (955014, 'TutRecProduct', ARRAY['TutRecProduct'], '{"name": "Book: Algorithms",   "category": "books"}'),
  (955015, 'TutRecProduct', ARRAY['TutRecProduct'], '{"name": "Coffee Maker",       "category": "kitchen"}');

INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
  (955501, 955001, 955011, 'TUTREC_PURCHASED'),
  (955502, 955001, 955012, 'TUTREC_PURCHASED'),
  (955503, 955001, 955013, 'TUTREC_PURCHASED'),
  (955504, 955002, 955011, 'TUTREC_PURCHASED'),
  (955505, 955002, 955012, 'TUTREC_PURCHASED'),
  (955506, 955002, 955014, 'TUTREC_PURCHASED'),
  (955507, 955003, 955013, 'TUTREC_PURCHASED'),
  (955508, 955003, 955014, 'TUTREC_PURCHASED'),
  (955509, 955003, 955015, 'TUTREC_PURCHASED'),
  (955510, 955004, 955011, 'TUTREC_PURCHASED'),
  (955511, 955004, 955015, 'TUTREC_PURCHASED');
```

Sanity check — Alice's purchase history:

```sql
SELECT * FROM pdb_cypher('MATCH (u:TutRecUser {name: "Alice"})-[:TUTREC_PURCHASED]->(p) RETURN p.name AS product ORDER BY product');
```

```
            pdb_cypher
-----------------------------------
 {"product": "Book: Graph Theory"}
 {"product": "Headphones"}
 {"product": "Laptop"}
(3 rows)
```

## 1. Common Neighbors

The simplest similarity signal: how many products do Alice and Bob both own?

```sql
SELECT pdb_common_neighbors(955001, 955002) AS shared_purchases;
```

```
 shared_purchases
------------------
                2
(1 row)
```

Laptop and Headphones.

## 2. Jaccard Similarity

Common neighbors divided by the union of neighbors — normalized to 0..1, so users with different activity levels are comparable:

```sql
SELECT pdb_jaccard_similarity(955001, 955002) AS alice_bob,
       pdb_jaccard_similarity(955001, 955003) AS alice_charlie,
       pdb_jaccard_similarity(955001, 955004) AS alice_diana;
```

```
 alice_bob | alice_charlie | alice_diana
-----------+---------------+-------------
       0.5 |           0.2 |        0.25
(1 row)
```

Alice and Bob share 2 of 4 distinct products → 0.5. Bob is Alice's most similar user.

## 3. Adamic-Adar

Like common neighbors, but each shared item is weighted by `1 / log(degree)` — sharing a *rarely* purchased product says more than sharing a bestseller:

```sql
SELECT pdb_adamic_adar(955001, 955002) AS alice_bob,
       pdb_adamic_adar(955001, 955004) AS alice_diana;
```

```
 alice_bob | alice_diana
-----------+-------------
 2.3529344 |   0.9102392
(1 row)
```

Diana only shares the Laptop with Alice — and the Laptop is the most popular item (3 buyers), so it contributes little evidence.

## 4. Collaborative Filtering in Cypher

The classic recommendation pattern: find products purchased by users who share purchases with Alice, excluding what Alice already owns. Collect Alice's purchases first, then filter with `NOT ... IN`:

```sql
SELECT * FROM pdb_cypher('
  MATCH (alice:TutRecUser {name: "Alice"})-[:TUTREC_PURCHASED]->(mine)
  WITH alice, collect(mine.name) AS already
  MATCH (alice)-[:TUTREC_PURCHASED]->(p)<-[:TUTREC_PURCHASED]-(other)-[:TUTREC_PURCHASED]->(rec)
  WHERE NOT rec.name IN already
  RETURN rec.name AS recommendation, count(*) AS strength
  ORDER BY strength DESC, recommendation');
```

```
                      pdb_cypher
-------------------------------------------------------
 {"strength": 3, "recommendation": "Book: Algorithms"}
 {"strength": 2, "recommendation": "Coffee Maker"}
(2 rows)
```

"Book: Algorithms" wins: Bob (who shares 2 products with Alice) and Charlie (1 shared) both bought it, producing 3 co-purchase paths.

## 5. All Similar Pairs at Once

Instead of pairwise calls, score every pair among a set of users in one pass:

```sql
SELECT * FROM pdb_jaccard_similarity_pairs(ARRAY[955001,955002,955003,955004], 'both', 0.1)
ORDER BY similarity DESC, node1_id, node2_id;
```

```
 node1_id | node2_id | similarity
----------+----------+------------
   955001 |   955002 |        0.5
   955001 |   955004 |       0.25
   955002 |   955004 |       0.25
   955003 |   955004 |       0.25
   955001 |   955003 |        0.2
   955002 |   955003 |        0.2
(6 rows)
```

The third argument is a minimum-similarity threshold for pruning.

## 6. Link Prediction

`pdb_link_prediction(top_k)` scores likely *future* edges across the whole graph. Filter to this tutorial's ID range (raise `top_k` if your database holds more data):

```sql
SELECT * FROM pdb_link_prediction(200)
WHERE node_a BETWEEN 955001 AND 955999
  AND node_b BETWEEN 955001 AND 955999
ORDER BY score DESC, node_a, node_b LIMIT 8;
```

```
 node_a | node_b |       score
--------+--------+--------------------
 955001 | 955002 | 1.0882625686964744
 955011 | 955012 | 0.9984206250842351
 955001 | 955003 | 0.7547687746704943
 955002 | 955003 | 0.7547687746704943
 955003 | 955004 | 0.7216251719534978
 955011 | 955015 | 0.7216251719534978
 955001 | 955004 |  0.655987437118861
 955002 | 955004 |  0.655987437118861
(8 rows)
```

The top pair is Alice-Bob (similar users), followed by Laptop-Headphones (products frequently bought together) — both useful signals: the first for "people you may know", the second for bundle suggestions.

## Choosing a Method

| Method | Function | Best for |
|--------|----------|----------|
| Common neighbors | `pdb_common_neighbors` | Quick check, interpretable counts |
| Jaccard | `pdb_jaccard_similarity`, `_pairs` | Comparing users with different activity levels |
| Adamic-Adar | `pdb_adamic_adar` | Recommendations where rare co-purchases matter |
| Collaborative filtering | Cypher pattern | Explainable "bought together" recommendations |
| Link prediction | `pdb_link_prediction` | Batch candidate generation |

## Cleanup

```sql
SELECT * FROM pdb_cypher('MATCH (n) WHERE n:TutRecUser OR n:TutRecProduct DETACH DELETE n');
```

```
                                            pdb_cypher
---------------------------------------------------------------------------------------------------------
 {"labels_added": 0, "nodes_created": 0, "nodes_deleted": 9, "labels_removed": 0, "properties_set": 0, "_mutation_stats": true, "relationships_created": 0, "relationships_deleted": 11}
(1 row)
```

## Next Steps

- [Network Analysis](/tutorials/network-analysis/) — find influential nodes with centrality measures
- [Community Detection](/tutorials/community-detection/) — segment users into clusters
- [Cypher Functions](/cypher/functions/) — `collect()`, list predicates, and more
- [Core Function Reference](/reference/core/) — all similarity functions
