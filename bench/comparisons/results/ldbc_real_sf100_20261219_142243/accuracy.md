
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

