# Differential Neo4j-parity testing

Runs identical Cypher/APOC statements against **PlexariDB** (via its Bolt
server) and a **real Neo4j + APOC** instance using the same official
`neo4j` Python driver, then diffs the typed results. Because both engines
speak Bolt to the same client, no translation layer can hide divergences —
if a value, type, row count, or multiplicity differs, the case fails.

This complements the openCypher TCK (which covers the Cypher language spec,
`tck/`, 3897/3897 as of the dated 2026-08-12 run) for everything the TCK does *not* cover: APOC,
result typing over Bolt, aggregation numerics, and engine-specific surface.

## Running

```bash
# Engines (both already exist in this repo's tooling):
#   PlexariDB Bolt  : plexaridb-dev container, port 7687
#   Neo4j 5.15+APOC : benchmark-neo4j container (docker-compose.benchmark.yml),
#                     host port 17687, auth neo4j/benchmark
docker compose -f docker-compose.benchmark.yml up -d neo4j   # if not running

./test/differential/run_differential.py            # all categories
./test/differential/run_differential.py --filter apoc-coll
./test/differential/run_differential.py -v         # show diffs
./test/differential/run_differential.py --report parity.json
```

Connection overrides: `PDB_BOLT`, `PDB_AUTH`, `NEO4J_BOLT`, `NEO4J_AUTH`.

## Status (2026-06-10, vs Neo4j 5.15 / APOC 5.15)

148 pass · 0 fail · 11 xfail (documented divergences) · 3 skip
(nondeterministic). The xfails are either PlexariDB *supersets* (functions
absent in APOC/Neo4j 5.15: `apoc.coll.reverse`, `apoc.math.round`,
`apoc.meta.type`, `apoc.text.isEmpty`, `characterLength`), the Bolt
temporal-type gap (temporals serialize as component maps, see the bug
inventory), or cosmetic JSON text spacing.

## Writing cases

Case files live in `cases/*.json`:

```json
{
  "category": "apoc-coll",
  "seed":    ["CREATE (:DiffT {...})"],
  "cleanup": ["MATCH (n:DiffT) DETACH DELETE n"],
  "cases": [
    {"name": "...", "query": "RETURN ...",
     "params": {},
     "ordered": false,
     "float_tol": 1e-9,
     "xfail": "reason — known divergence",
     "skip": "reason — nondeterministic"}
  ]
}
```

Rules:
- **Deterministic only** — no `rand()`, `timestamp()`, `elementId()`,
  internal `id()` values.
- **Scoped data** — unique `DiffT*` labels / `DIFFT_*` edge types; cleanup
  runs on both engines even on error.
- **Unordered by default** — rows compare as multisets; set
  `"ordered": true` only with an `ORDER BY`.
- **xfail, don't delete** — a known divergence stays in the corpus with a
  reason; when it starts passing the runner prints `XPASS` so the xfail
  gets removed (that's how fixes are noticed).
- An error on **both** engines counts as parity.

## Coverage matrix

`coverage_report.py` probes both engines live and reports which of
Neo4j's built-in functions and APOC surface PlexariDB resolves
(`SHOW FUNCTIONS`/`SHOW PROCEDURES` as the reference inventory, an
argument battery against PlexariDB so arity differences don't read as
missing). Committed snapshot: `COVERAGE.md`. Use
`./coverage_report.py --missing apoc.date` to list gaps in a namespace.

CI: `scripts/ci/differential.sh` (skips cleanly when either engine is
unreachable, so it's safe in environments without the Neo4j container).
