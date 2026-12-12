# openCypher TCK runner

Runs the openCypher Technology Compatibility Kit against PlexariDB and
reports per-category pass/fail/skip.  Single-file Python with stdlib
only.

## Current status

**3897 / 3897 scenarios pass** — measured 2026-11-21
([`reports/plexaridb_2026-11-21.json`](./reports/plexaridb_2026-11-21.json)), on
the build of 8a6c70665, with result tables, side effects and error categories
asserted.  481 of them pass on the error's category without its subcode (see
*The known gap* below).  The 12 failures of the 2026-09-17 run (3885 / 3897,
itemized under [Known gaps](#known-gaps)) were fixed on 2026-10-08 and 09
(`LIMIT 0` after a write, `DETACH DELETE` on a path, the semantic error
categories); `tck/baseline_pass.txt` has listed every scenario since.  Neo4j
5.26.30 scored 3778 / 3897 on this runner in September 2026; that run left no
report in the repository.  A conformance number is only meaningful with the
run that produced it, so cite the dated report rather than this heading.
Re-run with `./run_tck.py --report <path>.json` and record a new dated report
under `reports/` whenever the claim changes.

**What the number asserts.**  Result tables, **side effects**, and error
**categories**.  That matters because the previous 3897/3897 figure —
which reproduces exactly on this build, verified — asserted result
tables alone: `expects_no_side_effects` was a dead variable, so 1180
scenarios declaring "no side effects" checked nothing, and the 244
scenarios carrying explicit `+nodes`/`-properties` tables had those
tables parsed and discarded.  The 12 point drop is those assertions
catching real engine behaviour, not a regression.

**Coverage, counted.**  3202 scenarios declare side effects; **3169 are
asserted and 33 are not** (`Temporal4` 18, `Create5` 5, `Create2` 4,
`Merge6` 4, `Merge7` 2).  Those 33 use the two-`When` control-query form,
where the first query is demoted to setup and its declared deltas
therefore describe work that happens before the snapshot; asserting them
against the second query reported `observed +0` for writes that ran
correctly.  They are back to result-tables-only on the side-effect axis
until the runner takes a snapshot before *each* `When`.

**The known gap, counted.**  481 scenarios pass with a recorded advisory
because the engine emits no subcode distinguishing them: every parse
failure emits `PDB.Parse.SyntaxError`, so `VariableTypeConflict`,
`VariableAlreadyBound` and `UndefinedVariable` are indistinguishable at
the wire.  Failing all 481 would report one engine gap as 481
conformance failures; closing it needs the engine to emit the subcodes.

| Category    | Pass   | Fail | Total | %      |
|-------------|--------|------|-------|--------|
| clauses     | 1251   | 0    | 1251  | 100.0 %|
| expressions | 2616   | 0    | 2616  | 100.0 %|
| useCases    | 30     | 0    | 30    | 100.0 %|

The 2026-09-17 run's 12 failures, since fixed, were engine findings, each
reproduced by hand and itemized in [Known gaps](#known-gaps) below: **eight** are `LIMIT 0`
suppressing the write entirely (`CREATE (n) RETURN n LIMIT 0` creates
nothing, while the `SKIP` and `LIMIT 1` controls both create the node),
**two** are `DETACH DELETE` on a path variable deleting nothing, and
**two** raise `SyntaxError` where the TCK expects `SemanticError`.

The earlier 2026-08-12 run superseded one on the same date measuring
3895/3897: two `clauses/merge` scenarios failed because whole-entity
`SET r = a` serialized the system `_id` field into the property map and
tripped the reserved-key guard.  The engine now strips the system fields
from an entity-valued right-hand side before the guard.

One environmental requirement: install the pip `tzdata` package
(`pip install 'tzdata<2024.2'`; 2024b restored pre-1970 zone history the
fixtures do not carry, and a run on this host without the package -- or
with a later one -- reads the 1818 Stockholm scenario as a failure that
is not the engine's) so the runner normalizes named-timezone offsets
with the IANA-default tz database.  Debian/Ubuntu system zoneinfo is
compiled with `backzone` (restoring pre-1970 per-zone history), while
the TCK fixtures follow Neo4j's JDK tzdb, which uses IANA upstream
defaults — e.g. `Europe/Stockholm` is a link to `Europe/Berlin` since
tzdata 2022f, so its 1818 LMT offset is `+00:53:28`, not the backzone
`+01:12:12`.  Without the package the runner falls back to system
zoneinfo and pre-1879 named-zone scenarios may diverge.

## Usage

```bash
# Full run, ~3.5 min on a typical host
./run_tck.py --report results.json

# Subset by feature filename or directory
./run_tck.py --filter Match1
./run_tck.py --category clauses/match

# Quick first-N scenarios
./run_tck.py --limit 50 --verbose

# Single-page HTML report (filters, sortable, scenario detail)
./run_tck.py --report results.json --html report.html
```

The runner needs the `plexaridb-dev` Docker container running.
Override with `PDB_CONTAINER=name`.

## How it works

The runner spawns one long-lived `psql` process inside the container
and frames each query with a sentinel echo (`\echo` + `RAISE NOTICE`)
so it can demarcate result boundaries on a single TCP stream.  That
keeps overhead low: ~50 ms per scenario instead of the ~600 ms a
fresh-`docker exec` per query would cost.  Full TCK runs in ~3.5 min
(down from ~13 min before the persistent-process refactor).

Data is reset between scenarios by `TRUNCATE … RESTART IDENTITY
CASCADE` rather than a full `CREATE DATABASE` cycle — keeps the
extension's catalog state warm.

## What the report tells you

The summary breaks down by top-level category (clauses, expressions,
useCases) with per-row counts.  A `pass` means our output matched the
TCK's expected table after JSONB → TCK normalization.  A `fail` means
either an engine gap, formatting drift, or test-runner limitation —
inspect `results.json[].detail` (or click the row in the HTML report)
to triage.

`skip` is reserved for scenarios the runner refuses to interpret
(unknown Gherkin step, etc.).  At the current commit the count is 0:
every scenario the upstream TCK ships either passes, fails, or is
listed in [Known gaps](#known-gaps).

## Known gaps

Twelve as of the 2026-08-15 run cited above, all engine findings rather
than runner limitations, and each reproduced by hand:

| Scenarios | Gap |
|---|---|
| `Create6` [1] [8], `Delete6` [1] [8], `Remove3` [1] [8] [15], `Set6` [8] | **`LIMIT 0` suppresses the write.** `CREATE (n:N {num:42}) RETURN n LIMIT 0` returns 0 rows *and creates 0 nodes*; `LIMIT` must bound the result set, not skip execution. `SKIP 1` on the same query correctly creates the node, and `LIMIT 1` creates it too, so this is a `LIMIT 0` short-circuit rather than a general choice. |
| `Delete3` [1], `Delete5` [7] | **`DETACH DELETE` on a path variable deletes nothing.** `MATCH p = (:X)-->()-->()-->() DETACH DELETE p` leaves all four nodes in place; the `DETACH` does not reach nodes bound through the path, and a later cleanup then trips the relationship guard. Neither scenario contains `LIMIT` — this is a distinct gap. |
| `Merge1` [17], `Merge5` [29] | Expect `SemanticError`; the engine raises `PDB.Parse.SyntaxError`. |

Plus one gap that is counted rather than failed: 481 scenarios declare
an error subcode the engine does not emit (all parse failures surface as
`PDB.Parse.SyntaxError`).  See *The known gap, counted* under the
current status for why failing them would report one gap as 481.

Before 2026-08-15 this section read "None" — accurately for what the
runner then asserted, which was result tables only.

The last six fails were closed in the var-length fix series (PRs #10-#12
plus the harness tzdata fix):

| Scenario | What was wrong | Fixed by |
|---|---|---|
| `Match4 [8]` | `(first)-[rs*]->(second)` ignored a bound relationship list and expanded freely (the dead-variable pruner also dropped the list's WITH projection) | bound-list path in `exec_var_expand` + pruner counting `edge_var`/`dst_var` as uses |
| `Match4 [7]` | Var-length segments re-traversed a relationship bound by a sibling `[r]` element (84 rows vs 32) | planner attaches sibling rel slots; expansion excludes their bound edge ids |
| `Match5 [27]` | Mixed `<-…->` directions over-matched | same sibling exclusion (the anonymous fixed hop's synthetic variable participates) |
| `Match6 [14]` | Named TRAIL path returned 0 when every valid trail revisits a node — path reconstruction used a node-keyed parent map | `trail_paths` mode: emissions carry their full edge sequence; paths chain-walked from it |
| `Match7 [12]` | Optional var-length self-loop deduplicated by node id in the SPI/BFS expander | DFS per-path edge-trail handling |
| `Temporal2 [6]` | Harness truncated seconds-precision offsets and normalized with backzone-built system zoneinfo; the engine's `toString()` was already correct | runner uses the pip `tzdata` package (IANA default, matching the fixtures) and renders `+HH:MM:SS` offsets |

## Caveats

The openCypher project doesn't issue a certification badge; every
implementation (Neo4j, Memgraph, Apache AGE, PlexariDB) self-reports
its pass rate against the same upstream feature files in
`opencypher/openCypher`.  We pin our copy to the commit in
`UPSTREAM_COMMIT` and run the entire suite — no scenarios are
filtered out or skipped.  The caveats below are things the runner
parses but doesn't yet assert with full strictness:

* **Result formatting:** TCK uses a textual form like `(:Foo {p: 1})`
  for nodes; we normalize JSONB output to that form before comparing.
  Edge cases in formatting (special characters in strings, exotic
  numeric forms, infinity / NaN) may produce false negatives — we've
  fixed the ones the upstream TCK actually exercises but the
  normalizer is not exhaustive.

* **Side-effect counters:** `the side effects should be: <table>` is
  parsed but not asserted.  We don't yet surface per-statement
  counters in the form the openCypher spec uses.  These scenarios
  pass if the query succeeds and the result table matches — partial
  credit.

## Supported Gherkin steps

For reference, here's how the runner handles the less-obvious step
types — these are wired through end-to-end, not skipped:

* **Test procedures:** Gherkin scenarios that declare
  `there exists a procedure name(args) :: (yields)` are translated
  to `CREATE PROCEDURE` against PlexariDB's `pdb_user_procedures`
  catalog; body rows are attached via a `__SQL__:` setup hatch.
  Implicit-argument forms (`CALL proc.name` without parens) resolve
  arg names against the query parameter map.

* **Parameter substitution:** `parameters are: <table>` is parsed,
  textual `$name` references are substituted into the query source,
  and the full parameter map is also forwarded to `pdb_cypher` as a
  JSONB second argument so implicit `CALL` can resolve names.

## Source

Feature files and graphs are mirrored from
[opencypher/openCypher](https://github.com/opencypher/openCypher) at
the commit listed in `UPSTREAM_COMMIT`.  Re-sync by re-cloning
upstream and copying `tck/features/` and `tck/graphs/`.

## The same scenarios on Neo4j

`./run_tck.py --engine neo4j --bolt-url bolt://host:port` runs the parsed
scenarios over Bolt with the Neo4j Python driver, reshaping driver values
into the forms the renderer already prints, so the comparison code is
shared and a delta between the two runs is the engines' and not the
renderer's. Point it at a throwaway `neo4j:5.26-community` container and
nothing else: Community edition has one database and every scenario
clears it. `./compare_runs.py a.json b.json --md delta.md` sets two runs
side by side (both pass, one engine only, both fail) and classifies each
one-sided failure from the runner's detail.
