# LDBC SNB real_sf100 — head-to-head

Methodology: 3 hot runs per query, median reported. Synthetic
loader (bench-internal), fresh data load each iteration so PREPAREd
statements and projections are populated.

Parameter set: 'ldbc_real_sf100.json', 10 sets per seeded
query; each set warmed and sampled five times per iteration, the query
time is the median over every set's samples, and p50 / p95 below are
over the same samples across all iterations.

Engines: neo4j neo4j 5.26.30, edition community, gds 2.13.12; plexaridb postgresql PostgreSQL 16.16 (Debian 16.16-1.pgdg13+1) on x86_64-pc-linux-gnu, compiled by gcc (Debian 14.2.0-19) 14.2.0, 64-bit, plexaridb 0.1.0; plexaridb-bolt PlexariDB Cypher ['0.1.0']

| Query | PG (native SQL) | PG (Bolt/Cypher) | Neo4j | SQL vs Neo4j | Bolt vs Neo4j |
|---|---|---|---|---|---|
| interactive.ic10_friend_recommendation | 1482.72ms | 2713.97ms | 3779.62ms | **PG 2.5x** | **PG 1.4x** |
| interactive.ic11_friends_at_company | 90.50ms | 62.24ms | 142.68ms | **PG 1.6x** | **PG 2.3x** |
| interactive.ic12_expert_search | 450.29ms | 278.09ms | 755.07ms | **PG 1.7x** | **PG 2.7x** |
| interactive.ic13_shortest_path | 0.74ms | 1.10ms | 1.53ms | **PG 2.1x** | **PG 1.4x** |
| interactive.ic14_trusted_paths | 17702.08ms | 2833.59ms | -1.00ms | Neo4j -17702.1x | Neo4j -2833.6x |
| interactive.ic1_friends_by_name | 324.71ms | 145.23ms | 1169.35ms | **PG 3.6x** | **PG 8.1x** |
| interactive.ic2_recent_messages | 7.92ms | 9.07ms | 141.40ms | **PG 17.9x** | **PG 15.6x** |
| interactive.ic3_friends_in_countries | 52.94ms | 32.23ms | 79.64ms | **PG 1.5x** | **PG 2.5x** |
| interactive.ic4_new_topics | 76.30ms | 128.71ms | 190.74ms | **PG 2.5x** | **PG 1.5x** |
| interactive.ic5_forum_activity | 116.53ms | 107.16ms | 2071.64ms | **PG 17.8x** | **PG 19.3x** |
| interactive.ic6_tag_cooccurrence | 63.79ms | 61.47ms | 135.03ms | **PG 2.1x** | **PG 2.2x** |
| interactive.ic7_recent_likers | 1.45ms | 2.00ms | 2.50ms | **PG 1.7x** | **PG 1.3x** |
| interactive.ic8_recent_replies | 1.05ms | 1.60ms | 2.16ms | **PG 2.1x** | **PG 1.3x** |
| interactive.ic9_recent_messages_fof | 1222.20ms | 1554.93ms | 28816.89ms | **PG 23.6x** | **PG 18.5x** |
| interactive.is1_person_profile | 0.33ms | 0.82ms | 1.03ms | **PG 3.1x** | **PG 1.3x** |
| interactive.is2_person_recent_messages | 1.03ms | 1.42ms | 1.83ms | **PG 1.8x** | **PG 1.3x** |
| interactive.is3_person_friends | 1.56ms | 3.61ms | 3.68ms | **PG 2.4x** | **PG 1.0x** |
| interactive.is4_message_content | 0.19ms | 0.51ms | 1.01ms | **PG 5.2x** | **PG 2.0x** |
| interactive.is5_message_creator | 0.26ms | 0.77ms | 0.99ms | **PG 3.8x** | **PG 1.3x** |
| interactive.is6_message_forum | 0.52ms | 0.59ms | 1.01ms | **PG 1.9x** | **PG 1.7x** |
| interactive.is7_message_replies | 0.73ms | 0.71ms | 1.19ms | **PG 1.6x** | **PG 1.7x** |
| performance.community_detection | 4421.94ms | 4561.16ms | 13239.61ms | **PG 3.0x** | **PG 2.9x** |
| performance.pagerank_social | 199.50ms | 197.72ms | 20501.90ms | **PG 102.8x** | **PG 103.7x** |
| performance.triangle_count | 588.92ms | 589.72ms | 18116.82ms | **PG 30.8x** | **PG 30.7x** |

### Percentiles over every sample (ms)

| Query | plexaridb p50 | plexaridb p95 | plexaridb-bolt p50 | plexaridb-bolt p95 | neo4j p50 | neo4j p95 |
|---|---|---|---|---|---|---|
| interactive.ic10_friend_recommendation | 1362.39 | 8311.93 | 2528.79 | 15513.44 | 3659.85 | 18067.53 |
| interactive.ic11_friends_at_company | 76.89 | 221.76 | 52.89 | 159.51 | 140.49 | 422.30 |
| interactive.ic12_expert_search | 358.87 | 2079.36 | 214.64 | 1794.74 | 755.20 | 4620.11 |
| interactive.ic13_shortest_path | 0.73 | 1.36 | 1.10 | 1.72 | 1.56 | 2.74 |
| interactive.ic14_trusted_paths | 16979.02 | 47229.47 | 2242.58 | 21472.71 | — | — |
| interactive.ic1_friends_by_name | 324.91 | 468.41 | 144.96 | 265.81 | 1171.84 | 3051.24 |
| interactive.ic2_recent_messages | 6.39 | 36.44 | 9.03 | 36.28 | 119.29 | 701.83 |
| interactive.ic3_friends_in_countries | 52.64 | 146.36 | 30.37 | 101.62 | 79.48 | 261.31 |
| interactive.ic4_new_topics | 66.69 | 384.90 | 108.72 | 575.04 | 155.36 | 806.78 |
| interactive.ic5_forum_activity | 107.14 | 426.13 | 98.08 | 433.25 | 2035.85 | 11105.34 |
| interactive.ic6_tag_cooccurrence | 54.89 | 261.37 | 58.27 | 123.61 | 131.94 | 614.89 |
| interactive.ic7_recent_likers | 1.44 | 14.42 | 2.01 | 4.24 | 2.51 | 11.04 |
| interactive.ic8_recent_replies | 1.06 | 2.51 | 1.62 | 3.06 | 2.16 | 6.58 |
| interactive.ic9_recent_messages_fof | 1194.45 | 4689.50 | 1554.02 | 8036.26 | 28590.13 | 109078.06 |
| interactive.is1_person_profile | 0.33 | 0.36 | 0.81 | 0.92 | 1.10 | 1.25 |
| interactive.is2_person_recent_messages | 1.03 | 1.07 | 1.43 | 1.51 | 1.83 | 3.52 |
| interactive.is3_person_friends | 1.37 | 7.86 | 3.04 | 19.92 | 3.23 | 17.59 |
| interactive.is4_message_content | 0.19 | 0.21 | 0.51 | 0.60 | 1.00 | 1.10 |
| interactive.is5_message_creator | 0.27 | 0.30 | 0.77 | 0.87 | 0.99 | 1.13 |
| interactive.is6_message_forum | 0.53 | 0.58 | 0.59 | 0.68 | 1.01 | 1.13 |
| interactive.is7_message_replies | 0.75 | 0.90 | 0.71 | 0.84 | 1.17 | 1.42 |
| performance.community_detection | 4441.58 | 4552.11 | 4593.34 | 5064.97 | 12819.11 | 13991.43 |
| performance.pagerank_social | 202.68 | 304.93 | 198.71 | 382.34 | 20521.74 | 21601.74 |
| performance.triangle_count | 590.57 | 605.18 | 589.72 | 605.54 | 18152.59 | 18536.22 |
