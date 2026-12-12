# LDBC SNB real_sf100 — head-to-head

Methodology: 3 hot runs per query, median reported. Synthetic
loader (bench-internal), fresh data load each iteration so PREPAREd
statements and projections are populated.

Parameter set: 'ldbc_real_sf100.json', 10 sets per seeded
query; each set warmed and sampled five times per iteration, the query
time is the median over every set's samples, and p50 / p95 below are
over the same samples across all iterations.

Engines: neo4j neo4j 5.26.30, edition community, gds 2.13.12; plexaridb postgresql PostgreSQL 16.11 (Debian 16.11-1.pgdg13+1) on x86_64-pc-linux-gnu, compiled by gcc (Debian 14.2.0-19) 14.2.0, 64-bit, plexaridb 1.0; plexaridb-bolt PlexariDB Cypher ['1.0']

| Query | PG (native SQL) | PG (Bolt/Cypher) | Neo4j | SQL vs Neo4j | Bolt vs Neo4j |
|---|---|---|---|---|---|
| interactive.ic10_friend_recommendation | 1491.18ms | 3094.88ms | 3837.01ms | **PG 2.6x** | **PG 1.2x** |
| interactive.ic11_friends_at_company | 84.84ms | 61.49ms | 141.43ms | **PG 1.7x** | **PG 2.3x** |
| interactive.ic12_expert_search | 435.03ms | 275.61ms | 738.28ms | **PG 1.7x** | **PG 2.7x** |
| interactive.ic13_shortest_path | 0.72ms | 1.09ms | 1.52ms | **PG 2.1x** | **PG 1.4x** |
| interactive.ic14_trusted_paths | 18386.62ms | 1134.80ms | -1.00ms | Neo4j -18386.6x | Neo4j -1134.8x |
| interactive.ic1_friends_by_name | 346.72ms | 141.22ms | 1256.17ms | **PG 3.6x** | **PG 8.9x** |
| interactive.ic2_recent_messages | 7.99ms | 9.39ms | 144.82ms | **PG 18.1x** | **PG 15.4x** |
| interactive.ic3_friends_in_countries | 53.96ms | 32.01ms | 92.30ms | **PG 1.7x** | **PG 2.9x** |
| interactive.ic4_new_topics | 67.21ms | 123.52ms | 170.42ms | **PG 2.5x** | **PG 1.4x** |
| interactive.ic5_forum_activity | 107.92ms | 103.31ms | 2133.67ms | **PG 19.8x** | **PG 20.7x** |
| interactive.ic6_tag_cooccurrence | 57.32ms | 60.15ms | 133.33ms | **PG 2.3x** | **PG 2.2x** |
| interactive.ic7_recent_likers | 1.29ms | 1.98ms | 2.19ms | **PG 1.7x** | **PG 1.1x** |
| interactive.ic8_recent_replies | 0.99ms | 1.56ms | 1.95ms | **PG 2.0x** | **PG 1.2x** |
| interactive.ic9_recent_messages_fof | 1263.70ms | 1661.51ms | 28856.38ms | **PG 22.8x** | **PG 17.4x** |
| interactive.is1_person_profile | 0.29ms | 0.79ms | 0.89ms | **PG 3.1x** | **PG 1.1x** |
| interactive.is2_person_recent_messages | 0.98ms | 1.37ms | 1.53ms | **PG 1.6x** | **PG 1.1x** |
| interactive.is3_person_friends | 1.43ms | 3.53ms | 3.55ms | **PG 2.5x** | **PG 1.0x** |
| interactive.is4_message_content | 0.17ms | 0.52ms | 0.80ms | **PG 4.8x** | **PG 1.5x** |
| interactive.is5_message_creator | 0.21ms | 0.76ms | 0.83ms | **PG 3.8x** | **PG 1.1x** |
| interactive.is6_message_forum | 0.46ms | 0.59ms | 0.85ms | **PG 1.8x** | **PG 1.4x** |
| interactive.is7_message_replies | 0.68ms | 0.71ms | 0.99ms | **PG 1.5x** | **PG 1.4x** |
| performance.community_detection | 4944.77ms | 5304.34ms | 13029.62ms | **PG 2.6x** | **PG 2.5x** |
| performance.pagerank_social | 190.44ms | 188.35ms | 20022.22ms | **PG 105.1x** | **PG 106.3x** |
| performance.triangle_count | 580.76ms | 579.91ms | 19070.32ms | **PG 32.8x** | **PG 32.9x** |

### Percentiles over every sample (ms)

| Query | plexaridb p50 | plexaridb p95 | plexaridb-bolt p50 | plexaridb-bolt p95 | neo4j p50 | neo4j p95 |
|---|---|---|---|---|---|---|
| interactive.ic10_friend_recommendation | 1362.47 | 8010.82 | 3052.18 | 17114.78 | 3787.48 | 18031.86 |
| interactive.ic11_friends_at_company | 73.31 | 214.35 | 51.78 | 158.62 | 126.87 | 428.54 |
| interactive.ic12_expert_search | 347.58 | 1970.74 | 214.99 | 1787.29 | 717.51 | 4580.39 |
| interactive.ic13_shortest_path | 0.71 | 1.34 | 1.09 | 1.74 | 1.44 | 2.30 |
| interactive.ic14_trusted_paths | 17490.35 | 48423.05 | 1134.20 | 7211.97 | — | — |
| interactive.ic1_friends_by_name | 343.24 | 492.72 | 141.26 | 262.71 | 1256.25 | 3161.41 |
| interactive.ic2_recent_messages | 6.40 | 37.32 | 8.05 | 38.04 | 121.40 | 756.14 |
| interactive.ic3_friends_in_countries | 46.44 | 148.85 | 30.22 | 101.93 | 79.73 | 276.32 |
| interactive.ic4_new_topics | 61.60 | 367.76 | 105.93 | 542.13 | 148.09 | 799.03 |
| interactive.ic5_forum_activity | 103.20 | 429.21 | 97.49 | 417.19 | 2052.13 | 11434.45 |
| interactive.ic6_tag_cooccurrence | 52.74 | 236.11 | 59.08 | 116.67 | 118.20 | 626.27 |
| interactive.ic7_recent_likers | 1.29 | 14.00 | 1.99 | 4.05 | 2.21 | 9.47 |
| interactive.ic8_recent_replies | 1.00 | 2.19 | 1.57 | 2.77 | 1.97 | 6.16 |
| interactive.ic9_recent_messages_fof | 1208.87 | 4844.42 | 1661.88 | 8513.31 | 28181.02 | 110648.61 |
| interactive.is1_person_profile | 0.29 | 0.34 | 0.79 | 0.90 | 0.90 | 1.03 |
| interactive.is2_person_recent_messages | 0.98 | 1.03 | 1.36 | 1.45 | 1.62 | 3.44 |
| interactive.is3_person_friends | 1.24 | 7.48 | 2.96 | 19.64 | 3.50 | 17.14 |
| interactive.is4_message_content | 0.17 | 0.20 | 0.53 | 0.63 | 0.81 | 0.94 |
| interactive.is5_message_creator | 0.22 | 0.24 | 0.75 | 0.83 | 0.83 | 0.94 |
| interactive.is6_message_forum | 0.46 | 0.51 | 0.59 | 0.68 | 0.85 | 1.08 |
| interactive.is7_message_replies | 0.68 | 0.83 | 0.68 | 0.84 | 0.98 | 1.20 |
| performance.community_detection | 4816.02 | 5154.85 | 5263.47 | 5497.23 | 13073.68 | 14672.68 |
| performance.pagerank_social | 190.80 | 382.40 | 189.69 | 342.54 | 20441.92 | 21311.95 |
| performance.triangle_count | 580.76 | 603.79 | 580.32 | 592.00 | 19026.97 | 19368.14 |

---


⚠️  **SEED COVERAGE: 1 query return 0 rows at real_sf100**
   - interactive.ic7_recent_likers [q05]
   These validate nothing and their timings measure how fast each
   engine determines a result set is empty. A seed picked at a
   smaller scale does not necessarily cover the same query at this
   one -- check the fixture before reading the numbers below.

# LDBC SNB REAL_SF100 accuracy comparison

_Both engines have 448,626 Persons (matches expected for real_sf100)._


24 queries, 213 parameter sets to validate (a query matches only when every set matches).

| Query | PG-SQL rows | PG-Bolt rows | Neo4j rows | SQL/Neo4j | Bolt/Neo4j |
|---|---|---|---|---|---|
| interactive.ic10_friend_recommendation | 100 | 100 | 100 | ✅ match | ✅ match |
| interactive.ic11_friends_at_company | 100 | 100 | 100 | ✅ match | ✅ match |
| interactive.ic12_expert_search | 170 | 170 | 170 | ✅ match | ✅ match |
| interactive.ic13_shortest_path | 10 | 10 | 10 | ✅ match | ✅ match |
| interactive.ic14_trusted_paths | 316 | 316 | 316 | ✅ match | ✅ match |
| interactive.ic1_friends_by_name | 200 | 200 | 200 | ✅ match | ✅ match |
| interactive.ic2_recent_messages | 200 | 200 | 200 | ✅ match | ✅ match |
| interactive.ic3_friends_in_countries | 200 | 200 | 200 | ✅ match | ✅ match |
| interactive.ic4_new_topics | 87 | 87 | 87 | ✅ match | ✅ match |
| interactive.ic5_forum_activity | 200 | 200 | 200 | ✅ match | ✅ match |
| interactive.ic6_tag_cooccurrence | 100 | 100 | 100 | ✅ match | ✅ match |
| interactive.ic7_recent_likers | 161 | 161 | 161 | ⚠ unvalidated | ⚠ unvalidated |
| interactive.ic8_recent_replies | 199 | 199 | 199 | ✅ match | ✅ match |
| interactive.ic9_recent_messages_fof | 200 | 200 | 200 | ✅ match | ✅ match |
| interactive.is1_person_profile | 10 | 10 | 10 | ✅ match | ✅ match |
| interactive.is2_person_recent_messages | 100 | 100 | 100 | ✅ match | ✅ match |
| interactive.is3_person_friends | 1302 | 1302 | 1302 | ✅ match | ✅ match |
| interactive.is4_message_content | 10 | 10 | 10 | ✅ match | ✅ match |
| interactive.is5_message_creator | 10 | 10 | 10 | ✅ match | ✅ match |
| interactive.is6_message_forum | 10 | 10 | 10 | ✅ match | ✅ match |
| interactive.is7_message_replies | 25 | 25 | 25 | ✅ match | ✅ match |
| performance.community_detection | 1 | 1 | 1 | ✅ match | ✅ match |
| performance.pagerank_social | 1 | 1 | 1 | ✅ match | ✅ match |
| performance.triangle_count | 1 | 1 | 1 | ✅ match | ✅ match |

**PG-SQL vs Neo4j**: 23 match, 0 reorder, 0 subset, 0 mismatch, 0 error, **1 unvalidated**

> ⚠ **1 query returned 0 rows from BOTH engines and validated nothing.** These are excluded from the match tally. An empty result on an aggregation query is usually a stale seed -- the fixture, not the engine. Any timing reported for such a query measures how fast each engine determines a result set is empty.

**PG-Bolt vs Neo4j**: 23 match, 0 reorder, 0 subset, 0 mismatch, 0 error, **1 unvalidated**

> ⚠ **1 query returned 0 rows from BOTH engines and validated nothing.** These are excluded from the match tally. An empty result on an aggregation query is usually a stale seed -- the fixture, not the engine. Any timing reported for such a query measures how fast each engine determines a result set is empty.

