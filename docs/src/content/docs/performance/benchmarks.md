---
title: Benchmarks vs Neo4j
description: Head-to-head results against Neo4j Community on a workload derived from LDBC SNB, on real LDBC data at SF10 and SF100 and on synthetic data at SF1, SF10 and SF100 — per-query tables generated from the archived records, the methodology, the conditions, and how to rerun each one.
---

PlexariDB is benchmarked head-to-head against Neo4j Community on a workload
derived from the LDBC Social Network Benchmark (SNB). These are self-run,
unaudited figures, not official LDBC Benchmark Results. Every figure on this
page is generated from a dated JSON record in `bench/comparisons/` in the
repository, and every run can be repeated with the harness there. Where a
result has a caveat (a single-iteration estimate, a suspected outlier on the
Neo4j side, a query Neo4j wins), it is stated beside the result.

Treat speed as evidence that the engine is competitive, not as the main
advantage. A benchmark is a snapshot of two engines' optimizers at one point
in time, and a competitor can close a speed gap. What a separate graph
database cannot match is graph traversal, vector search, full-text search
and relational filters under one MVCC snapshot; see
[Snapshot consistency](/concepts/snapshot-consistency/).

## Headline results

Each figure is how many times faster PlexariDB is than Neo4j, as a geometric
mean (geomean) over the queries. Two paths are measured:

- **SQL** is PlexariDB queried over PostgreSQL's wire protocol.
- **Bolt** is PlexariDB queried in Cypher over its built-in Bolt server, the
  protocol and language Neo4j uses. It is the closest like-for-like pairing.

Each figure comes from the newest record for that dataset and path. A record
that measured only one path leaves the other path's figure and date as they
were.

| Dataset | Scale | SQL geomean | SQL wins | Bolt geomean | Bolt wins |
|---|---|---|---|---|---|
| **Real LDBC SF100** | 282.6M nodes / 1.76B edges | **%%bench.real_sf100.sql_geomean%%** (%%bench.real_sf100.sql_date%%) | %%bench.real_sf100.sql_wins%% | %%bench.real_sf100.bolt_geomean%% (%%bench.real_sf100.bolt_date%%) | %%bench.real_sf100.bolt_wins%% |
| **Real LDBC SF10** | 30M nodes / 174.5M edges | **%%bench.real_sf10.sql_geomean%%** (%%bench.real_sf10.sql_date%%) | %%bench.real_sf10.sql_wins%% | %%bench.real_sf10.bolt_geomean%% (%%bench.real_sf10.bolt_date%%) | %%bench.real_sf10.bolt_wins%% |
| Synthetic SF100 | ~1.31M nodes / ~131M edges | **%%bench.sf100.sql_geomean%%** (%%bench.sf100.sql_date%%) | %%bench.sf100.sql_wins%% | not measured | — |
| Synthetic SF10 | ~131K nodes / ~830K edges | **%%bench.sf10.sql_geomean%%** (%%bench.sf10.sql_date%%) | %%bench.sf10.sql_wins%% | %%bench.sf10.bolt_geomean%% (%%bench.sf10.bolt_date%%) | %%bench.sf10.bolt_wins%% |
| Synthetic SF1 | ~11K nodes / ~70K edges | **%%bench.sf1.sql_geomean%%** (%%bench.sf1.sql_date%%) | %%bench.sf1.sql_wins%% | %%bench.sf1.bolt_geomean%% (%%bench.sf1.bolt_date%%) | %%bench.sf1.bolt_wins%% |

How to read the table:

- **Real SF100 is the most representative row.** It is the largest dataset,
  it runs every LDBC Interactive read (IC1 to IC14 and IS1 to IS7) plus three
  graph algorithms, and each query runs over ten parameter sets chosen from
  the data. The other rows run seven IC queries and the three algorithms with
  one seed, on older engines.
- **The geomean is the number to trust.** A sum of runtimes is dominated by
  the one query where an engine does worst; the geometric mean weights every
  query equally.
- **"Wins" counts the queries PlexariDB answers faster at the median.** A
  query with no Neo4j result (Neo4j failed or did not run it) is not counted
  either way, and the record says which.

## Methodology

The harness is `bench/run_ldbc.sh`, which drives the runners in
`bench/comparisons/` against both engines:

- **Median of hot runs.** Both engines are warmed up before measurement.
  Synthetic scales run three iterations per query and report the median.
  Real scales report the median of five hot samples after warm-ups, because
  single samples were unstable on queries that take a few milliseconds.
- **Same data on both sides.** Synthetic scales load the bench's own
  generated data into both engines, afresh for each iteration. Real scales
  load the same LDBC SNB dataset into both once (`bench/load_ldbc.sh` and
  `bench/load_ldbc_neo4j.sh`), and the harness runs with `--skip-load`.
- **Parameter sets on real SF100.** Latency depends on how connected the
  seed is, so `bench/comparisons/params/ldbc_real_sf100.json` holds ten
  Persons at fixed points of the KNOWS-degree distribution, from the 5th to
  the 99th percentile, and the values the other queries take, derived from
  the data by `bench/comparisons/ldbc_params.py`. Every seeded query runs
  once per set on each engine, each set warmed and sampled five times; the
  query's time is the median over all the samples, and the per-set medians
  stay in the run files.
- **The same subgraph for the algorithms.** PageRank, community detection
  and triangle count run on a Person and KNOWS projection in PlexariDB
  (`pdb_projection_create`) and on the equivalent GDS projection
  (`ldbcGraph`) in Neo4j.
- **Results are compared, not only timed.**
  `bench/comparisons/validate_ldbc.py` diffs each query's rows between the
  engines after the timed runs, for every parameter set; the accuracy line
  under each table gives the record's result. IC13 (shortest path) is
  compared by path length, because several shortest paths of equal length
  can join two people and each engine may return a different one.
- **Neo4j calls are capped at 300 s** (`NEO4J_QUERY_TIMEOUT_S`). Only IC14
  on real SF100 has exceeded it; its record also measures it separately with
  a one-hour cap.

### Conditions

Each record's `conditions` field states the configuration it ran under.

- **Real SF100 (2026-12-19):** one host, an AMD EPYC 7302 (16 cores, 32
  threads) with 251 GB of memory. PlexariDB on PostgreSQL 16 in the bench
  kit's image, built for `x86-64-v3`, with `shared_buffers = 64GB`,
  `effective_cache_size = 160GB` and `work_mem = 64MB`. Neo4j 5.26.30
  Community with GDS 2.13.12, a 16 GB heap and a 64 GB page cache, in
  Community's store format; the Enterprise edition's block format was not
  measured. Both engines were up during every timed pass, and one was
  measured at a time.
- **The other records (May and June 2026):** PlexariDB on PostgreSQL 16 in
  the dev container with `shared_buffers = 16GB` and `work_mem = 512MB`
  (`effective_cache_size = 32GB` at synthetic SF100 and real SF10); Neo4j
  5.15 Community with a 16 GB heap and a 16 GB page cache, on the same host.
  These records do not name the host's CPU or memory.

Absolute times will differ on your hardware; the ratios are the comparable
part, and the harness is there so you can measure both engines on a machine
you control. The bench kit (`bench/kit/README.md`) pins the engine's image
and settings for a run.

What this is not: a multi-machine, audited LDBC submission, or an official
LDBC Benchmark Result. It is a single-host comparison written by
PlexariDB's authors, with its records archived and the harness published.

## Real LDBC SF100 — 2026-12-19

The real LDBC SNB SF100 dataset: 448,626 Persons, 282.6 million nodes and
1.76 billion edges, every Post and Comment carrying its content on both
engines. For this record PlexariDB's copy was loaded into an empty database
by the bench kit, from the commit the record names. Both engines' counts
were compared label by label and relationship type by type (8 labels, 15 types), and all 23
were equal. Three iterations; each query's time is the median over its ten
parameter sets' samples. The two engines were timed a day apart on the same
host: Neo4j on 2026-12-18, PlexariDB on 2026-12-19.
Record: `bench/comparisons/ldbc_real_sf100_comparison.json`; run files:
`bench/comparisons/results/ldbc_real_sf100_20261219_142243`.

<!-- bench-table: median ldbc_real_sf100_comparison.json -->

| Query | PlexariDB SQL | PlexariDB Bolt | Neo4j | SQL vs Neo4j | Bolt vs Neo4j |
|---|---:|---:|---:|---:|---:|
| IC1 friends by name | 324.7 ms | 145.2 ms | 1,169.4 ms | 3.6x | 8.1x |
| IC2 recent messages | 7.92 ms | 9.07 ms | 141.4 ms | 17.9x | 15.6x |
| IC3 friends in countries | 52.9 ms | 32.2 ms | 79.6 ms | 1.5x | 2.5x |
| IC4 new topics | 76.3 ms | 128.7 ms | 190.7 ms | 2.5x | 1.5x |
| IC5 forum activity | 116.5 ms | 107.2 ms | 2,071.6 ms | 17.8x | 19.3x |
| IC6 tag co-occurrence | 63.8 ms | 61.5 ms | 135.0 ms | 2.1x | 2.2x |
| IC7 recent likers | 1.45 ms | 2.00 ms | 2.50 ms | 1.7x | 1.3x |
| IC8 recent replies | 1.05 ms | 1.60 ms | 2.16 ms | 2.1x | 1.4x |
| IC9 messages of friends of friends | 1,222.2 ms | 1,554.9 ms | 28,816.9 ms | 23.6x | 18.5x |
| IC10 friend recommendation | 1,482.7 ms | 2,714.0 ms | 3,779.6 ms | 2.5x | 1.4x |
| IC11 friends at company | 90.5 ms | 62.2 ms | 142.7 ms | 1.6x | 2.3x |
| IC12 expert search | 450.3 ms | 278.1 ms | 755.1 ms | 1.7x | 2.7x |
| IC13 shortest path | 0.74 ms | 1.10 ms | 1.53 ms | 2.1x | 1.4x |
| IC14 trusted paths | 17,702.1 ms | 2,833.6 ms | failed | Neo4j failed | Neo4j failed |
| IS1 person profile | 0.33 ms | 0.82 ms | 1.03 ms | 3.1x | 1.3x |
| IS2 person recent messages | 1.03 ms | 1.42 ms | 1.83 ms | 1.8x | 1.3x |
| IS3 person friends | 1.56 ms | 3.61 ms | 3.68 ms | 2.4x | 1.0x |
| IS4 message content | 0.19 ms | 0.51 ms | 1.01 ms | 5.3x | 2.0x |
| IS5 message creator | 0.26 ms | 0.77 ms | 0.99 ms | 3.8x | 1.3x |
| IS6 message forum | 0.52 ms | 0.59 ms | 1.01 ms | 1.9x | 1.7x |
| IS7 message replies | 0.73 ms | 0.71 ms | 1.19 ms | 1.6x | 1.7x |
| Community detection | 4,421.9 ms | 4,561.2 ms | 13,239.6 ms | 3.0x | 2.9x |
| PageRank | 199.5 ms | 197.7 ms | 20,501.9 ms | 102.8x | 103.7x |
| Triangle count | 588.9 ms | 589.7 ms | 18,116.8 ms | 30.8x | 30.7x |
| **Geomean, the 23 with a Neo4j result** | **17.4 ms** | | **70.1 ms** | **4.03x** | |
| **Geomean, the 23 both ran over Bolt** | | **21.3 ms** | **70.1 ms** | | **3.30x** |

Result accuracy against Neo4j, from the record: SQL 23 match, 0 reorder, 0 subset, 0 mismatch, 0 error, 1 unvalidated (213 parameter sets, a query matches only when every set matches); Bolt 23 match, 0 reorder, 0 subset, 0 mismatch, 0 error, 1 unvalidated (213 parameter sets).

<!-- /bench-table -->

The median and the 95th percentile of each query's samples, in
milliseconds:

<!-- bench-table: p95 ldbc_real_sf100_comparison.json -->

| Query | SQL p50 / p95 | Bolt p50 / p95 | Neo4j p50 / p95 |
|---|---:|---:|---:|
| IC1 friends by name | 325.1 / 468.5 | 145.0 / 266.0 | 1,173.2 / 3,052.8 |
| IC2 recent messages | 7.69 / 36.4 | 9.04 / 36.3 | 137.8 / 702.4 |
| IC3 friends in countries | 52.7 / 146.4 | 32.0 / 101.6 | 79.5 / 265.2 |
| IC4 new topics | 75.4 / 385.1 | 128.2 / 575.1 | 173.4 / 807.8 |
| IC5 forum activity | 116.2 / 426.2 | 107.0 / 433.3 | 2,037.5 / 11,111.0 |
| IC6 tag co-occurrence | 62.4 / 261.4 | 61.3 / 123.6 | 132.1 / 615.1 |
| IC7 recent likers | 1.44 / 14.4 | 2.01 / 4.24 | 2.51 / 11.1 |
| IC8 recent replies | 1.06 / 2.51 | 1.62 / 3.06 | 2.16 / 6.60 |
| IC9 messages of friends of friends | 1,198.5 / 4,689.6 | 1,554.2 / 8,045.8 | 28,604.0 / 109,221.3 |
| IC10 friend recommendation | 1,471.8 / 8,316.5 | 2,532.3 / 15,513.7 | 3,723.7 / 18,082.8 |
| IC11 friends at company | 89.7 / 222.0 | 62.1 / 159.5 | 141.6 / 422.4 |
| IC12 expert search | 440.0 / 2,080.1 | 277.6 / 1,794.9 | 755.3 / 4,624.4 |
| IC13 shortest path | 0.73 / 1.37 | 1.10 / 1.72 | 1.56 / 2.75 |
| IC14 trusted paths | 17,684.7 / 47,248.8 | 2,823.0 / 21,474.1 | failed |
| IS1 person profile | 0.33 / 0.36 | 0.81 / 0.92 | 1.10 / 1.25 |
| IS2 person recent messages | 1.03 / 1.08 | 1.43 / 1.51 | 1.83 / 3.53 |
| IS3 person friends | 1.55 / 7.90 | 3.61 / 19.9 | 3.65 / 17.6 |
| IS4 message content | 0.19 / 0.21 | 0.51 / 0.60 | 1.00 / 1.10 |
| IS5 message creator | 0.27 / 0.30 | 0.77 / 0.87 | 0.99 / 1.13 |
| IS6 message forum | 0.53 / 0.59 | 0.59 / 0.68 | 1.01 / 1.14 |
| IS7 message replies | 0.75 / 0.90 | 0.71 / 0.84 | 1.17 / 1.43 |
| Community detection | 4,441.6 / 4,580.8 | 4,593.3 / 5,113.4 | 12,819.1 / 15,056.2 |
| PageRank | 202.7 / 488.6 | 198.7 / 519.5 | 20,521.7 / 21,867.3 |
| Triangle count | 590.6 / 609.0 | 589.7 / 607.0 | 18,152.6 / 18,568.2 |

<!-- /bench-table -->

Notes on this run:

- **Neo4j's IC14 failed.** It exceeded the 300 s cap on a heavy parameter
  set. Measured alone with a one-hour cap on 2026-10-05, Neo4j answers it
  more slowly
  than PlexariDB's SQL path on nine of the ten sets and more slowly than the
  Bolt path on all ten; the record's `notes.ic14_neo4j` gives each set's time.
- **IC7's lightest set** (a Person with three friends) returns no rows on
  either engine, so it is reported unvalidated rather than matched.
- **Where Neo4j is faster.** At the median, nowhere. At the 95th percentile,
  Neo4j is faster on IC7 over SQL and on IS3 over Bolt, both in their
  heaviest sets. IS3 over Bolt is within 2% of Neo4j at the median.
- **Against the 2026-10-04 record.** IC14 over Bolt is slower, 2,834 ms
  where it was 1,135 ms: a pattern with two or more relationships inside an
  expression now keeps them distinct, as `MATCH` does. The record's
  `notes.regressions` lists the movements on the SQL path.
- **On disk**, PlexariDB's graph store file is %%bench.real_sf100.store_gb%%
  GB and Neo4j's database directory %%bench.real_sf100.neo4j_gb%% GB, both
  measured with `du -sb`: %%bench.real_sf100.footprint_ratio%% of Neo4j's.
  With each engine's logs counted, PostgreSQL's whole data directory is
  0.89x of Neo4j's database and transaction logs; the record's `footprint`
  gives the bytes.

### Repeat the SF100 comparison

:::caution
Run this only on a machine others cannot reach. The bench kit publishes every
port on every network interface: a Bolt server that asks for no credentials and
works as the Postgres superuser, and Postgres and Neo4j with the passwords in
`bench/kit/docker-compose.yml`.
:::

Before you start:

- Stop every other PlexariDB container, the quickstart's included
  (`docker compose down`). The kit's Postgres uses the same port, 5434, and the
  record was taken with the other PlexariDB containers stopped.
- Install `zstd`, and the Python drivers the harness needs on the host, with
  `(cd bench/kit && ./run.sh deps)`. If the drivers are missing, the runs fail
  but the script carries on.
- Have well over 500 GB of disk free, counting the volumes Docker keeps: the
  archive is 26 GB, its files are unpacked and then copied for Neo4j, and the
  two databases came to 278 GB in the record.

Then run these from the repository's top directory, in one shell:

```bash
mkdir -p data/ldbc
wget -c https://datasets.ldbcouncil.org/snb-interactive-v1/social_network-sf100-CsvBasic-LongDateFormatter.tar.zst \
     -O data/ldbc/sf100.tar.zst

# The memory settings of the record. Without them the kit starts both
# engines with 4 GB caches.
export PDB_SHARED_BUFFERS=64GB PDB_EFFECTIVE_CACHE=160GB PDB_MAINT_MEM=8GB PDB_SHM_SIZE=48gb
export NEO4J_HEAP=16G NEO4J_PAGECACHE=64G

# Load PlexariDB, then start both engines with their normal settings.
(cd bench/kit && ./run.sh build && LOAD_CONTENT=1 ./run.sh load-fast sf100 6 && ./run.sh up --neo4j)
# Load the same files into the kit's Neo4j. The script stops Neo4j for the
# import and starts it again itself.
NEO4J_CONTAINER=plexaridb-bench-neo4j ./bench/load_ldbc_neo4j.sh sf100
# Three runs of each engine.
./bench/run_ldbc.sh real_sf100 3 all
```

- The sizes are for the record's host, which has 251 GB of memory and had a
  160 GB swap file. On a smaller machine, lower them for both engines; the
  ratios may then differ from the record's.
- `LOAD_CONTENT=1` loads the message text, which PlexariDB's loader leaves out
  by default and Neo4j's always loads.
- On its default path PlexariDB's load ends by writing the store a second time,
  in its final form. If it warns that this second build failed, run
  `SELECT pdb_graph_store_build()` before measuring the store's size.
- Do not restart Neo4j between its load and the runs. The graph its algorithm
  queries use (`ldbcGraph`) is held in memory and is lost with a restart.
- The kit uses the latest Neo4j 5.26 release. The record used 5.26.30; export
  `NEO4J_IMAGE=5.26.30-community` with the settings above to match it. The kit
  does not pin Neo4j's Graph Data Science plugin; the record used 2.13.12.

## Real LDBC SF100 under row security — 2026-12-04

The comparisons above read as a superuser. This record times the same kind
of reads on the same real SF100 data with row security on, against the
same reads as a superuser. Neo4j is not part of it. The policies are the
core ones `pdb_enable_rls()` writes, and the reads run as one role granted
tenant access. Record: `bench/comparisons/rls_sf100_2026-12-04.json`.

The passes:

- **superuser**: row security on, read by a superuser, which bypasses it.
- **role, policies, no scope**: the role, under the policies, with no label
  scope set, so it sees every row.
- **role, policies, allowed_labels = Person**: the same role with
  `plexaridb.allowed_labels` set to `Person`, so it sees Persons only.
- **role, policies, no scope, SQL form**: the unscoped role with the graph
  store's row filter off (`plexaridb.store_row_filter = off`), so each read
  takes the SQL form it takes when the store cannot answer it. This is the
  speed row security had at this scale before the store applied the
  policies itself.

Hops start from five fixed Persons (three for the walk). Each hop's time is
the median over them, after one warm-up run per Person (the walk takes no
warm-up). A count's time is the median of the runs after its first, which
maps the store into memory. PageRank runs once.

<!-- bench-table: rls rls_sf100_2026-12-04.json -->

| read | superuser | role, policies, no scope | role, policies, allowed_labels = Person | role, policies, no scope, SQL form |
|---|---|---|---|---|
| one hop | 0.55 ms | 0.62 ms (1.13x) | 0.65 ms (1.18x) | 5.00 ms (9.09x) |
| two hops | 77.0 ms | 130.1 ms (1.69x) | 89.2 ms (1.16x) | 2.8 s (35.8x) |
| walk of 1 to 3 hops | 177.8 s | 176.9 s (0.99x) | 178.5 s (1.00x) | 286.8 s (1.61x, 2 of 3 finished) |
| count of Persons | 0.29 ms | 0.33 ms (1.14x) | 0.25 ms (0.84x) | 350.1 s (1,207,150x) |
| count of Comments | 0.16 ms | 0.25 ms (1.53x) | 0.24 ms (1.50x) | not run |
| PageRank, top 10 | 332.6 s | 328.4 s (0.99x) | 69.1 s (0.21x) | not run |

<!-- /bench-table -->

The rows each pass saw:

<!-- bench-table: rls-values rls_sf100_2026-12-04.json -->

| label | superuser | role, policies, no scope | role, policies, allowed_labels = Person |
|---|---|---|---|
| Person | 448,626 | 448,626 | 448,626 |
| Comment | 220,096,052 | 220,096,052 | 0 |
| Post | 57,987,023 | 57,987,023 | 0 |

<!-- /bench-table -->

How to read it:

- **Under the policies, the walk, the counts and PageRank cost what they
  cost a superuser; hops cost more.** The store applies the policies
  itself, so all of these answer from it. Counts stay under a millisecond
  either way. A hop's extra cost is largest on two hops with no scope (the
  table gives each ratio). The unscoped role's policies admit every row,
  since LDBC nodes carry no tenant id; the Person scope rejects every
  Comment and Post. A tenant split that rejects most rows of every label
  was not measured (see below) and may cost differently.
- **A label scope makes whole-graph reads smaller, not slower.** PageRank
  scoped to Persons ranks only the Persons, so it finishes sooner.
- **The SQL form is the slow path.** Reads the store cannot answer under
  row security (the reads listed in
  [known issues](/reference/known-issues/)) run at about this speed. The
  walk's third run passed the harness's time limit, so its cell is the
  median of the two that finished.
- **The walk itself is slow at this scale, superuser or not.** Three hops
  from a well-connected Person reach hundreds of thousands of Persons; the
  time is the walk's, not row security's.
- **Not measured here:** tenant policies with tenant ids on the nodes (LDBC
  nodes carry none, and adding them would change the data) and the
  enterprise policies built from role grants, both measured on a generated
  graph in the next section; and reads beside writes not yet in the store.
- **Conditions.** The store was rebuilt with row security on before the run;
  a store built with it off answers the role's reads in their
  SQL form. Same host as the comparison above, with Neo4j stopped.

To repeat it, on a database holding real SF100, served from a Docker
container (the harness reads the server's memory there to cancel a query
that would exhaust the host, and stops at the start if it cannot):

```bash
psql -d <database> -f bench/rls/setup.sql
psql -d <database> -c 'SELECT plexaridb.pdb_graph_store_build()'
python3 bench/rls/run.py --container <container> --port <port> --dbname <database> --out rls.json
psql -d <database> -f bench/rls/cleanup.sql
```

## Tenants and role grants at 30 million nodes — 2026-12-05 and 2026-12-06

The SF100 record above measures policies that admit nearly every row. These
two records measure the setups a multi-tenant deployment runs, where a role
sees part of the graph: a tenant split under the core policies, and the
enterprise policies built from role grants. LDBC nodes carry no tenant id,
so both run on a generated graph of 30 million nodes and 180 million edges,
about the size of LDBC SF10. The graph has three labels (P, Q and R, a third
each) and two relationship types (K on nine edges in ten, L on the rest).
It has four tenants holding 1%, 10%, 50% and 39% of the nodes, and seven
edges in ten stay inside their tenant. Records for the reads:
`bench/comparisons/rls_scale_tenant_warm_2026-12-05.json` and
`bench/comparisons/rls_scale_grant_warm_2026-12-05.json`; for the
whole-graph algorithms, a later run of the same harness with its
algorithms on: `bench/comparisons/rls_scale_tenant_algorithms_2026-12-06.json`
and `bench/comparisons/rls_scale_grant_algorithms_2026-12-06.json`.

Each pass times the reads the SF100 harness times, over K relationships,
from P nodes the pass's role can see: hops from five nodes (the walk from
three), counts of label P, and PageRank. A tenant's role cannot see
another tenant's nodes, so each tenant's hops start from its own nodes, and
its ratio is to a superuser hopping from the same ones. A pass ending in
"SQL form" is the same role with the store's row filter off. The last
column says what was checked. "Counts" means every count equals the count
plain SQL took as the superuser. "Rows" means every hop returned the same
rows as the role's SQL form. Each one- and two-hop read runs five times
untimed from each starting node, then twenty times timed; a cell is the
median over the starting nodes of each node's median, so it shows a read a
busy server repeats, with its caches warm. The walk runs once from each of
its three nodes, and a count three times, as in the SF100 record.

### Tenants under the core policies

`pdb_enable_rls()`, with one role reading with `plexaridb.tenant_id` set to
the tenant holding 1%, 10% or 50% of the nodes:

<!-- bench-table: rls-scale rls_scale_tenant_warm_2026-12-05.json -->

| pass | one hop | two hops | walk 1..3 | count of P | PageRank | checked |
|---|---:|---:|---:|---:|---:|---|
| superuser | 0.29 ms | 0.38 ms | 5.83 ms | 0.19 ms | 81.9 s | counts |
| tenant ta (1%) | 0.30 ms (1.02x) | 0.44 ms (1.16x) | 4.31 ms (0.74x) | 0.26 ms (1.37x) | 7.5 s (0.09x) | counts, rows |
| tenant ta (1%), SQL form | 2.10 ms (7.24x) | 4.06 ms (10.8x) | 25.8 ms (4.42x) | 64.4 s (338,945x) | — | counts |
| tenant tb (10%) | 0.28 ms (1.04x) | 0.40 ms (0.96x) | 4.50 ms (0.69x) | 0.22 ms (1.13x) | 14.5 s (0.18x) | counts, rows |
| tenant tb (10%), SQL form | 2.13 ms (7.89x) | 4.23 ms (10.3x) | 36.3 ms (5.54x) | 65.8 s (346,119x) | — | counts |
| tenant tc (50%) | 0.28 ms (1.08x) | 0.44 ms (1.13x) | 7.94 ms (0.84x) | 0.27 ms (1.42x) | 47.5 s (0.58x) | counts, rows |
| tenant tc (50%), SQL form | 2.03 ms (7.81x) | 4.11 ms (10.5x) | 56.8 ms (6.02x) | 70.2 s (369,626x) | — | counts |

<!-- /bench-table -->

The superuser row hops from tenant ta's nodes; the other tenants' hop
ratios are to a superuser hopping from theirs.

The whole-graph algorithms, each run once per pass, with the ratio to the
superuser's run over the whole graph (the 2026-12-06 record):

<!-- bench-table: rls-algorithms rls_scale_tenant_algorithms_2026-12-06.json -->

| pass | PageRank | components | betweenness, 8 sources | global clustering |
|---|---:|---:|---:|---:|
| superuser | 88.2 s | 1.7 s | 310.7 s | 286.7 s |
| tenant ta (1%) | 4.5 s (0.05x) | 396.4 ms (0.23x) | 9.3 s (0.03x) | 2.1 s (0.01x) |
| tenant tb (10%) | 14.2 s (0.16x) | 618.1 ms (0.36x) | 40.8 s (0.13x) | 20.2 s (0.07x) |
| tenant tc (50%) | 53.3 s (0.60x) | 1.6 s (0.96x) | 186.3 s (0.60x) | 124.1 s (0.43x) |

| pass | k-core 2 | triangles of K | average degree |
|---|---:|---:|---:|
| superuser | 756.5 s | 5.9 s | 0.39 ms |
| tenant ta (1%) | 59.8 s (0.08x) | 793.3 ms (0.13x) | 111.8 ms (287x) |
| tenant tb (10%) | 97.6 s (0.13x) | 1.9 s (0.32x) | 157.0 ms (402x) |
| tenant tc (50%) | 316.3 s (0.42x) | 5.7 s (0.96x) | 340.3 ms (872x) |

<!-- /bench-table -->

### Role grants under the enterprise policies

These policies come with the separately licensed enterprise extension
([installation](/getting-started/installation/#the-enterprise-extension)),
not the Apache 2.0 core, so this part cannot be repeated from the public
repository. They are installed with `pdb_enable_graph_rls()`, for three
roles: one granted label P, one granted P and Q, and one granted every
label with relationship type L withheld. All three are granted SELECT on
the labels and types listed:

<!-- bench-table: rls-scale rls_scale_grant_warm_2026-12-05.json -->

| pass | one hop | two hops | walk 1..3 | count of P | PageRank | checked |
|---|---:|---:|---:|---:|---:|---|
| superuser | 0.33 ms | 0.45 ms | 5.57 ms | 0.24 ms | 81.2 s | counts |
| P granted, K+L types | 0.39 ms (1.20x) | 0.40 ms (0.89x) | 2.82 ms (0.51x) | 0.44 ms (1.87x) | 27.8 s (0.34x) | counts, rows |
| P granted, K+L types, SQL form | 5.70 ms (17.5x) | 13.2 ms (29.3x) | 21.4 ms (3.83x) | 16.6 s (70,512x) | — | counts |
| P+Q granted, K+L types | 0.47 ms (1.45x) | 0.53 ms (1.18x) | 4.36 ms (0.78x) | 0.42 ms (1.77x) | 60.1 s (0.74x) | counts, rows |
| P+Q granted, K+L types, SQL form | 5.87 ms (18.1x) | 13.6 ms (30.2x) | 67.1 ms (12.0x) | 17.2 s (73,234x) | — | counts |
| P+Q+R granted, K types | 0.40 ms (1.23x) | 0.54 ms (1.20x) | 7.02 ms (1.26x) | 0.45 ms (1.91x) | 89.9 s (1.11x) | counts, rows |
| P+Q+R granted, K types, SQL form | 5.72 ms (17.6x) | 13.4 ms (29.9x) | 162.0 ms (29.1x) | 17.3 s (73,636x) | — | counts |

<!-- /bench-table -->

The whole-graph algorithms for the same roles (the 2026-12-06 record):

<!-- bench-table: rls-algorithms rls_scale_grant_algorithms_2026-12-06.json -->

| pass | PageRank | components | betweenness, 8 sources | global clustering |
|---|---:|---:|---:|---:|
| superuser | 88.5 s | 1.7 s | 309.3 s | 292.0 s |
| P granted, K+L types | 37.3 s (0.42x) | 1.0 s (0.64x) | 76.0 s (0.25x) | 28.5 s (0.10x) |
| P+Q granted, K+L types | 77.2 s (0.87x) | 2.0 s (1.22x) | 251.1 s (0.81x) | 126.6 s (0.43x) |
| P+Q+R granted, K types | 111.2 s (1.26x) | 3.0 s (1.81x) | 393.8 s (1.27x) | 275.6 s (0.94x) |

| pass | k-core 2 | triangles of K | average degree |
|---|---:|---:|---:|
| superuser | 723.3 s | 5.6 s | 0.45 ms |
| P granted, K+L types | 176.3 s (0.24x) | 3.5 s (0.62x) | 243.9 ms (542x) |
| P+Q granted, K+L types | 434.9 s (0.60x) | 7.5 s (1.33x) | 432.8 ms (962x) |
| P+Q+R granted, K types | 658.1 s (0.91x) | 11.3 s (2.00x) | 635.3 ms (1,412x) |

<!-- /bench-table -->

How to read it:

- **A tenant's reads cost about what a superuser's do.** Every hop stays
  under twice the superuser's time from the same nodes, counts stay under a
  millisecond, and PageRank ranks only the tenant's nodes, so a smaller
  tenant finishes sooner. The SQL form rows show what the same reads cost
  when the store cannot answer them.
- **Under role grants, reads cost about what a superuser's do too.**
  One and two hops stay under twice the superuser's time from the same
  nodes, and a count of a granted label stays under a millisecond: the
  store answers it for a label whose nodes carry no other label, and each
  node in this graph carries one label. These are warm figures: a
  session's first read, and its first after a grant, role or schema change,
  plans the policies' sub-selects again and costs more.
- **The whole-graph algorithms answer from the store under both
  setups.** Each computes over only the nodes and relationships the role's
  policies admit. Under the tenant policies every algorithm but average
  degree finishes within the superuser's time over the whole graph. Under
  role grants each node is judged on its own row once per call, which
  shows where the algorithm itself is fast and the role sees much of the
  graph (components, the triangle count). Average degree is the store's
  stored total for a superuser and a sum over the admitted relationships
  for a role, so a role's takes a fraction of a second. The answers are
  compared with the SQL forms' on a small graph for every role kind by
  `plexaridb_rls_store` and `plexaridb_rls_store_algorithms`; at this size
  the SQL forms take hours and were not run.
- **Not measured:** reads beside writes not yet in the store, and real
  (non-generated) data at this size.
- **Conditions.** The development container on the same host as the
  comparisons above, with the benchmark containers and Neo4j running but
  idle. The store was rebuilt with each setup's policies on before its
  passes.

To repeat it, on a server in a Docker container (the harness reads the
server's memory there, as the SF100 harness does):

```bash
bash bench/rls/load_scale.sh <container> <database> 30000000 6
python3 bench/rls/scale.py --container <container> --port <port> --dbname <database> --setup tenant --repeat 20 --out tenant.json
# needs the enterprise extension installed on the server:
python3 bench/rls/scale.py --container <container> --port <port> --dbname <database> --setup grant --repeat 20 --out grant.json
python3 bench/rls/scale.py --container <container> --port <port> --dbname <database> --cleanup
docker exec <container> psql -U postgres -c 'DROP DATABASE <database>'
```

## Real LDBC SF10 — 2026-05-05

The real LDBC SNB SF10 dataset: 65,645 Persons, 30 million nodes and 174.5
million edges. PlexariDB's times are the median of five hot samples after
three warm-ups. Neo4j's side of this record holds a single hot sample per
query, not a median of five. The Bolt path was measured on the three
algorithms and IC13 only. Record:
`bench/comparisons/ldbc_real_sf10_comparison.json`.

<!-- bench-table: median ldbc_real_sf10_comparison.json -->

| Query | PlexariDB SQL | PlexariDB Bolt | Neo4j | SQL vs Neo4j | Bolt vs Neo4j |
|---|---:|---:|---:|---:|---:|
| IC1 friends by name | 99.3 ms | — | 304.4 ms | 3.1x | — |
| IC2 recent messages | 69.1 ms | — | 104.7 ms | 1.5x | — |
| IC3 friends in countries | 8.00 ms | — | 30.5 ms | 3.8x | — |
| IC5 forum activity | 293.0 ms | — | 416.8 ms | 1.4x | — |
| IC6 tag co-occurrence | 38.7 ms | — | 82.0 ms | 2.1x | — |
| IC11 friends at company | 65.9 ms | — | 117.1 ms | 1.8x | — |
| IC13 shortest path | 0.41 ms | 41.3 ms | 8.27 ms | 20.3x | **0.20x (Neo4j wins)** |
| Community detection | 1,004.6 ms | 1,407.1 ms | 1,516.8 ms | 1.5x | 1.1x |
| PageRank | 33.7 ms | 221.8 ms | 1,165.9 ms | 34.6x | 5.3x |
| Triangle count | 46.4 ms | 62.6 ms | 846.8 ms | 18.2x | 13.5x |
| **Geomean** | **43.8 ms** | **168.5 ms** | **185.5 ms** | **4.23x** | **1.98x** |

<!-- /bench-table -->

To repeat it, load both engines first (`bench/load_ldbc.sh`,
`bench/load_ldbc_neo4j.sh`), then:

```bash
./bench/run_ldbc.sh real_sf10 1
```

## Synthetic SF100 — 2026-05-25 (one iteration)

The bench's generated data: 100K Persons, ~836K KNOWS, ~1.31M nodes and
~131M edges, most of them forum memberships. **One iteration only**, so
these are point estimates, not medians. SQL path only; Bolt was not measured
at this scale. Record: `bench/comparisons/ldbc_sf100_comparison.json`.

<!-- bench-table: median ldbc_sf100_comparison.json -->

| Query | PlexariDB SQL | Neo4j | SQL vs Neo4j |
|---|---:|---:|---:|
| IC1 friends by name | 185.9 ms | 307.7 ms | 1.7x |
| IC2 recent messages | 1.29 ms | 8.24 ms | 6.4x |
| IC3 friends in countries | 38.6 ms | 130.2 ms | 3.4x |
| IC5 forum activity | 64.9 ms | 485.5 ms | 7.5x |
| IC6 tag co-occurrence | 5.53 ms | 6.52 ms | 1.2x |
| IC11 friends at company | 32.5 ms | 104.9 ms | 3.2x |
| IC13 shortest path | 4.18 ms | 8.45 ms | 2.0x |
| Community detection | 123.6 ms | 215.9 ms | 1.8x |
| PageRank | 84.8 ms | 548.6 ms | 6.5x |
| Triangle count | 157.6 ms | 16,423.9 ms | 104.2x |
| **Geomean** | **30.7 ms** | **133.5 ms** | **4.35x** (3.06x without triangle count) |

<!-- /bench-table -->

Treat the triangle-count row as an outlier: Neo4j's time in this iteration
is far above its times in the earlier runs at this scale, most likely a
pause on its first cold call, so the record gives the geomean both with and
without it. The record's notes report SQL results matching Neo4j's on all
ten queries.

```bash
NEO4J_QUERY_TIMEOUT_S=300 ./bench/run_ldbc.sh sf100 1
```

## Synthetic SF10 — 2026-05-03

10K Persons, ~83.6K KNOWS, ~131K nodes and ~830K edges; three iterations per
query, median reported. Record: `bench/comparisons/ldbc_sf10_comparison.json`.

<!-- bench-table: median ldbc_sf10_comparison.json -->

| Query | PlexariDB SQL | PlexariDB Bolt | Neo4j | SQL vs Neo4j | Bolt vs Neo4j |
|---|---:|---:|---:|---:|---:|
| IC1 friends by name | 17.9 ms | 0.66 ms | 23.2 ms | 1.3x | 35.1x |
| IC2 recent messages | 1.62 ms | 0.64 ms | 47.5 ms | 29.3x | 74.2x |
| IC3 friends in countries | 9.78 ms | 0.78 ms | 26.0 ms | 2.7x | 33.4x |
| IC5 forum activity | 711.5 ms | 0.97 ms | 22,102.2 ms | 31.1x | 22,785.8x |
| IC6 tag co-occurrence | 42.0 ms | 0.97 ms | 114.3 ms | 2.7x | 117.9x |
| IC11 friends at company | 8.90 ms | 0.90 ms | 31.3 ms | 3.5x | 34.8x |
| IC13 shortest path | 1.22 ms | 20.8 ms | 7.30 ms | 6.0x | **0.35x (Neo4j wins)** |
| Community detection | 12.6 ms | 15.1 ms | 78.6 ms | 6.2x | 5.2x |
| PageRank | 19.2 ms | 23.8 ms | 116.8 ms | 6.1x | 4.9x |
| Triangle count | 9.44 ms | 10.3 ms | 45.4 ms | 4.8x | 4.4x |
| **Geomean** | **13.6 ms** | **2.71 ms** | **76.5 ms** | **5.6x** | **28.2x** |

Result accuracy against Neo4j, from the record: SQL 10 match, 0 reorder, 0 subset, 0 mismatch, 0 error; Bolt 10 match, 0 reorder, 0 subset, 0 mismatch, 0 error.

<!-- /bench-table -->

IC5's ratios are large because Neo4j took over 20 seconds on it at this
scale; that is why the geomean, not the sum, is the headline. The Bolt path
loses IC13.

```bash
NEO4J_QUERY_TIMEOUT_S=300 ./bench/run_ldbc.sh sf10 3 all
```

## Synthetic SF1 — 2026-06-11

1K Persons, ~8.3K KNOWS, ~11K nodes and ~70K edges; three iterations per
query, median reported. This run re-timed the SQL path only; the Bolt
timings in the headline table are from the 2026-05-03 record
(`bench/comparisons/ldbc_sf1_comparison.json`). Record:
`bench/comparisons/ldbc_sf1_comparison_2026_06_11.json`.

<!-- bench-table: median ldbc_sf1_comparison_2026_06_11.json -->

| Query | PlexariDB SQL | Neo4j | SQL vs Neo4j |
|---|---:|---:|---:|
| IC1 friends by name | 4.86 ms | 9,634.7 ms | 1,982.5x |
| IC2 recent messages | 8.74 ms | 66.0 ms | 7.6x |
| IC3 friends in countries | 8.77 ms | 82.4 ms | 9.4x |
| IC5 forum activity | 166.8 ms | 385.2 ms | 2.3x |
| IC6 tag co-occurrence | 29.8 ms | 50.8 ms | 1.7x |
| IC11 friends at company | 6.09 ms | 91.4 ms | 15.0x |
| IC13 shortest path | 1.42 ms | 30.6 ms | 21.6x |
| Community detection | 17.5 ms | 431.5 ms | 24.7x |
| PageRank | 4.92 ms | 351.2 ms | 71.4x |
| Triangle count | 21.7 ms | 107.7 ms | 5.0x |
| **Geomean** | **11.2 ms** | **185.0 ms** | **16.6x** |

Result accuracy against Neo4j, from the record: SQL 10 match, 0 reorder, 0 subset, 0 mismatch, 0 error; Bolt 8 match, 1 subset (ic3), 1 mismatch (ic11).

<!-- /bench-table -->

IC1's ratio says more about Neo4j's plan for that query shape at this size
than about typical workloads: Neo4j takes seconds on it. This run also
compared the Bolt path's rows with Neo4j's, and two differed (the accuracy
line above). The real SF100 record of 2026-12-19 matches Neo4j over Bolt on
every query it could validate.

```bash
NEO4J_QUERY_TIMEOUT_S=300 ./bench/run_ldbc.sh sf1 3 all
```

## Hybrid retrieval on an SF100 subset — 2026-09-16

`bench/run_hybrid.sh` times one statement that walks the graph, ranks by
vector similarity and matches full text under one snapshot, beside each of
those parts alone. There is no Neo4j side: the point is what the combined
statement costs against its parts.

The data is a subset of real SF100 in its own database: every Person and
KNOWS edge, the first five million Posts and five million Comments with
their text and creators, a full-text index over the message content, and a
384-dimension embedding of every message (`all-MiniLM-L6-v2`, by
`bench/augment_ldbc_hybrid.sh`) under an HNSW index. The seed is a Person
with 16 friends, the term `great`; five hot iterations after two warm-ups,
20 rows each. The query vector is a fixed one the runner generates, not an
encoded phrase, so H2 and H4 rank against a vector unrelated to any text.
Record: `bench/comparisons/hybrid_sf100_2026-09-16.json`.

<!-- bench-table: hybrid hybrid_sf100_2026-09-16.json -->

| Query | Median | p95 |
|---|---:|---:|
| H1 graph (2 hops) + vector + full-text, one statement | 309.7 ms | 311.2 ms |
| H5 graph alone (the neighbourhood's messages, counted) | 41.6 ms | 41.8 ms |
| H2 vector alone (HNSW) | 1.94 ms | 1.99 ms |
| H3 full-text alone (the registered index's GIN, ranked) | 231.1 ms | 233.0 ms |
| H4 `pdb_hybrid_search` (RRF over text, vector and degree) | 252.3 ms | 256.5 ms |

<!-- /bench-table -->

H1 costs a little more than its parts together (H5, H2 and H3): running the
walk, the vector ranking and the text match in one statement is close to
running them separately, and the result needs no stitching.
`bench/check_embedding_retrieval.py` checks that the embeddings rank
messages about a topic first, if you load your own.

## What would make these numbers wrong for you

- **Different hardware.** On a host with less memory than the working set,
  the ratios shift, in whose favor depends on the workload.
- **Different queries.** The LDBC Interactive reads and three algorithms are
  not your workload. The runners in `bench/comparisons/` take new queries
  for both engines.
- **Neo4j Enterprise.** The comparison is against Community. Enterprise has
  not been measured.
- **The authors wrote the benchmark.** The mitigations are the archived
  records, the result comparison against Neo4j, and the published harness;
  the strongest is running it yourself.

## Where the speed comes from

Traversals read the graph store's adjacency directly rather than joining
edge rows. The algorithms run on a projection, a stored adjacency structure
of the subgraph they need: the bench builds a Person and KNOWS projection
before PageRank, community detection and triangle count, and you should do
the same for algorithms you run repeatedly. See
[Projections](/concepts/projections/) and [Tuning](/performance/tuning/),
which also lists the PostgreSQL settings used in these runs.
