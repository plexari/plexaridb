# LDBC SNB real_sf100 — head-to-head

Methodology: 1 hot runs per query, median reported. Synthetic
loader (bench-internal), fresh data load each iteration so PREPAREd
statements and projections are populated.

Parameter set: 'ldbc_real_sf100.json', 10 sets per seeded
query; each set warmed and sampled five times per iteration, the query
time is the median over every set's samples, and p50 / p95 below are
over the same samples across all iterations.

Engines: neo4j neo4j 5.26.30, edition community, gds 2.13.12

| Query | PlexariDB | Neo4j | Winner |
|---|---|---|---|
| interactive.ic10_friend_recommendation | — | 3809.55ms | — |
| interactive.ic14_trusted_paths | — | 43622.51ms | — |
| performance.triangle_count | — | 19052.44ms | — |

### Percentiles over every sample (ms)

| Query | neo4j p50 | neo4j p95 |
|---|---|---|
| interactive.ic10_friend_recommendation | 3397.12 | 17784.50 |
| interactive.ic14_trusted_paths | 43577.05 | 568465.78 |
| performance.triangle_count | 19052.44 | 19419.56 |
