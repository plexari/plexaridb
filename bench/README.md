# PlexariDB Benchmarks

Two benchmark suites for different purposes.

## Layout

```
bench/
  run.sh            # entrypoint: run engine microbenchmarks
  compare.sh        # entrypoint: vendor comparison (Neo4j / Memgraph / AGE)
  run_ldbc.sh       # entrypoint: LDBC SNB head-to-head
  load_ldbc*.sh     # LDBC dataset loaders (PlexariDB + Neo4j sides)
  demo_schema_load.sh
  micro/            # engine microbenchmarks (one bench_*.sh per optimization)
  comparisons/      # vendor comparison suite (runners/, workloads/, results)
```

## Engine Microbenchmarks (`bench/micro/`)

Fast microbenchmarks validating engine optimizations. Each `bench_*.sh`
targets one optimization (edge-filter pushdown, expand cache, WAL apply
latency, …) and is self-contained against the dev container.

```bash
# Run all
./bench/run.sh

# Run one (with or without the bench_ prefix)
./bench/run.sh edge_filter_pushdown
```

## Vendor Comparisons (`bench/comparisons/`)

Reproducible performance comparisons against Neo4j, Memgraph, and Apache AGE.

### Quick Start

```bash
# List available workloads
python3 bench/comparisons/benchmark.py --list

# Compare PlexariDB vs Neo4j (fair: both use Bolt protocol)
./bench/compare.sh --workload pagerank_small

# Include native psycopg2 numbers alongside Bolt comparison
./bench/compare.sh --workload pagerank_small --native

# Run a single vendor
python3 bench/comparisons/benchmark.py plexaridb -w pagerank_small

# Three-way comparison
./bench/compare.sh --vendors plexaridb-bolt,neo4j,memgraph
```

The default comparison uses **Bolt protocol for both sides** (same driver, same
wire format) for a fair apples-to-apples benchmark. Use `--native` to also see
PlexariDB's native psycopg2 performance.

### Available Workloads

| Workload | Nodes | Description |
|----------|------:|-------------|
| `pagerank_small` | 1,000 | PageRank, degree centrality, community detection |
| `pagerank_medium` | 10,000 | Same algorithms at medium scale |
| `pagerank_large` | 100,000 | Large-scale stress test |
| `ldbc_snb` | 10,000+ | LDBC Social Network Benchmark (IC queries) |
| `pattern_match_small` | 750 | Multi-hop Cypher, triangles, aggregation |
| `pattern_match_medium` | 7,500 | Same patterns at medium scale |
| `write_throughput_small` | -- | Bulk ingestion: single, batch, merge, edges |
| `mixed_workload_small` | 750 | 70/30 read/write realistic workload |
| `centrality` | varies | Betweenness, closeness, eigenvector centrality |
| `community` | varies | Leiden, label propagation, modularity |
| `traversal` | varies | BFS, DFS, shortest path, variable-length |
| `all` | -- | Run every workload |

### Supported Databases

| Database | Flag | Default Connection |
|----------|------|--------------------|
| PlexariDB | `plexaridb` | `PLEXARIDB_HOST=localhost PLEXARIDB_PORT=5434` |
| PlexariDB Bolt | `plexaridb-bolt` | `localhost:7687` |
| Neo4j | `neo4j` | `NEO4J_URI=bolt://localhost:7687` |
| Memgraph | `memgraph` | `MEMGRAPH_URI=bolt://localhost:7688` |
| Apache AGE | `age` | `AGE_HOST=localhost AGE_PORT=5432` |

### Options

```
--workload, -w    Workload to run (required)
--export, -o      Export results to JSON
--warm-up         cold (default), hot (3 rounds), vulcanic (10 rounds)
--skip-load       Reuse data from previous run
--list, -l        List available workloads
```

### Results

Pre-computed results in `bench/comparisons/ldbc_sf1_comparison.json`.
