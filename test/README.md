# PlexariDB Test Suite

This directory contains the production-grade test suite for PlexariDB, implementing PostgreSQL-standard regression testing, isolation tests for concurrency, and algorithm validation.

## Directory Structure

```
test/
├── sql/                          # PostgreSQL regression test inputs
│   ├── plexaridb_basic.sql       # Core functionality (300 lines)
│   ├── plexaridb_types.sql       # Data type validation (200 lines)
│   ├── plexaridb_traversal.sql   # BFS/DFS/shortest path (400 lines)
│   ├── plexaridb_algorithms.sql  # PageRank/centrality/Leiden (500 lines)
│   ├── plexaridb_performance.sql # SIMD/OpenMP/optimization (300 lines)
│   ├── plexaridb_edge_cases.sql  # NULL/boundaries/empty graphs (250 lines)
│   └── plexaridb_errors.sql      # Error handling (200 lines)
├── expected/                     # Expected test outputs (.out files)
├── isolation/specs/              # Isolation test specifications
│   ├── leiden_concurrent.spec    # Concurrent Leiden execution
│   ├── pagerank_concurrent.spec  # Concurrent PageRank reads
│   └── graph_mutation.spec       # Concurrent graph modifications
├── tap/t/                        # TAP test scripts (Perl)
│   ├── 001_extension_lifecycle.pl     # CREATE/ALTER/DROP EXTENSION end-to-end
│   ├── 002_crash_recovery.pl          # Restart with WAL replay
│   ├── 003_server_restart.pl          # Graceful + abrupt restart
│   ├── 004_data_integrity.pl          # Verify graph state across restart
│   ├── 005_algorithm_edge_cases.pl    # Algorithm correctness in edge cases
│   ├── 050..053_algo_sweep_*.pl       # Every algorithm over 5,000 nodes, a graph per file (perl/AlgoSweep.pm)
│   ├── 006_resource_limits.pl         # GUC enforcement under load
│   ├── 007_multi_database.pl          # Same extension across multiple DBs
│   ├── 008_backup_restore.pl          # pg_dump / pg_restore round-trip
│   └── 009_cypher_parser_edge_cases.pl # Parser robustness
├── differential/                  # Cypher differential audit corpus
│   └── corpus.cypher              # Used by `make audit-diff` (vs Neo4j)
├── data/known_graphs/            # Reference datasets for validation
│   └── karate_club.json          # Zachary's Karate Club with expected results
└── data/                         # Reference datasets
```

## Running Tests

### Via Docker (Recommended)

```bash
# Run comprehensive regression tests
./docker-dev.sh test-regress

# Run isolation tests (concurrency)
./docker-dev.sh test-isolation

# Run memory safety tests (ASAN)
./docker-dev.sh test-asan

# Run the full pre-PR gate (regress + isolation + TAP + audit)
./docker-dev.sh check
```

### Via Makefile

```bash
# Run regression tests
make installcheck

# Run isolation tests
make isolationcheck

# Run TAP tests
make tapcheck

# Run memory safety tests
make check-asan

# Run complete test suite
make check-full
```

## Test Categories

### 1. Regression Tests (PostgreSQL pg_regress)

**plexaridb_basic.sql** - Foundation (42 tests)
- Extension metadata and version
- Node/edge creation (single, batch, with JSONB)
- Neighbor queries (in/out/both)
- Statistics functions
- NULL handling and empty graphs
- Boundary values and Unicode

**plexaridb_types.sql** - Data Types (47 tests)
- graph_node input/output functions
- graph_edge input/output functions
- graph_vector operations (1D to 32D)
- Type conversion and round-trip
- Binary format validation
- Integration with pdb_nodes/pdb_edges

**plexaridb_traversal.sql** - Graph Traversal (48 tests)
- BFS traversal (various depths)
- DFS traversal (various depths)
- Shortest path algorithms
- Edge cases (isolated nodes, cycles, self-loops)
- Dense and sparse graphs
- Bidirectional connections

**plexaridb_algorithms.sql** - Advanced Algorithms (26 tests)
- PageRank with different parameters
- Degree/betweenness/closeness centrality
- Leiden community detection
- Louvain community detection
- Triangle counting
- Clustering coefficient
- Algorithm correctness validation

**plexaridb_performance.sql** - Optimization (18 tests)
- Optimization tier selection
- SIMD vector operations
- OpenMP parallel processing
- Batch operations
- Memory efficiency
- Scalability testing

**plexaridb_edge_cases.sql** - Edge Cases (25 tests)
- NULL handling in properties
- Empty graph operations
- Single node graphs
- Boundary values (max int, empty strings)
- Sparse/dense graphs
- Disconnected components
- Special graph patterns (star, chain, cycle)

**plexaridb_errors.sql** - Error Handling (40 tests)
- Invalid node IDs
- Invalid parameters (negative, zero, out of range)
- Empty arrays
- Duplicate creation
- Type mismatches
- Resource limits

### 2. Isolation Tests (Concurrency)

**leiden_concurrent.spec** - Concurrent Leiden Execution
- Multiple simultaneous Leiden algorithm runs
- Concurrent Leiden + PageRank
- Thread safety verification

**pagerank_concurrent.spec** - Concurrent PageRank Reads
- Multiple simultaneous PageRank executions
- PageRank + BFS traversal concurrency
- Read-only operation safety

**graph_mutation.spec** - Graph Modification Concurrency
- Concurrent node/edge additions
- Read operations during mutations
- Algorithm execution during graph changes

### 3. TAP Tests

`test/tap/t/` holds the TAP tests: each starts its own cluster for what a
shared database cannot exercise (crash recovery, restarts, replicas,
backup and restore, store recovery and format compatibility).

## Test Coverage Targets

| Category | Phase 1 | Phase 6 (Final) |
|----------|---------|-----------------|
| Functional Coverage | 85% | 95% |
| Concurrency Tests | 70% | 90% |
| Memory Safety | 60% | 85% |
| Error Handling | 80% | 95% |
| Algorithm Validation | 100% | 100% |
| Scale Tests | 70% | 90% |

## Expected Output Format

Regression tests use PostgreSQL's standard pg_regress format:
- Test input: `test/sql/test_name.sql`
- Expected output: `test/expected/test_name.out`
- Actual output: `results/test_name.out`
- Differences: `regression.diffs`

## Creating New Tests

### Adding a Regression Test

1. Create SQL file in `test/sql/`
2. Add test name to `REGRESS` variable in `Makefile`
3. Run test to generate expected output:
   ```bash
   make installcheck
   cp results/new_test.out test/expected/
   ```

### Adding an Isolation Test

1. Create spec file in `test/isolation/specs/`
2. Add test name to `ISOLATION` variable in `Makefile`
3. Follow pg_isolation_regress specification format

### Adding a TAP Test

1. Create Perl test in `test/tap/t/`
2. Follow PostgreSQL TAP testing conventions
3. Tests run automatically via `make tapcheck`

## Algorithm Validation

`plexaridb_algo_accuracy` (algorithms schedule) checks the advertised
algorithms against NetworkX on Zachary's karate club, a small weighted
directed graph and a disconnected graph.  The reference values are
literals in the test; `test/accuracy/gen_reference.py` regenerates them
and needs NetworkX only for that.  Each check reports the nodes or pairs
compared and the mismatches (1e-6 for exact quantities, 1e-4 for iterative
ones); Louvain, Leiden and label propagation are checked for a valid
partition and a modularity floor.  An algorithm not in that test is checked
for behaviour (it runs, refuses bad input, respects scope), not against a
reference.

## Continuous Integration

GitHub Actions runs `scripts/ci/build-matrix.sh` one entry per job: a cold
build and the main schedule on PostgreSQL 15-18, and the assertion build
(PostgreSQL 16 with assertions), which also runs the isolation specs and the
TAP tests.  The sanitizer build runs the main schedule under AddressSanitizer
and UndefinedBehaviorSanitizer (`scripts/ci/sanitizer.sh main`).  The local
gate (`./docker-dev.sh check`) runs more, and CI does not replace it.

## Legacy Tests

## Test Coverage

Test counts per tier, and how to run each, are in `CONTRIBUTING.md`.

**Phase 4** - Memory Safety:
- ASAN integration
- Valgrind test suite
- Leak detection automation

**Phase 5** - Scale Testing:
- 10K, 100K, 1M node tests
- Resource limit validation
- Performance regression guards

## References

- PostgreSQL Testing: https://www.postgresql.org/docs/current/regress.html
- pg_regress: https://www.postgresql.org/docs/current/regress-run.html
- Isolation Testing: https://www.postgresql.org/docs/current/isolation.html
- TAP Testing: https://www.postgresql.org/docs/current/regress-tap.html
