# Comment style

> A first-time reader should be able to read a comment and learn
> something useful about the code in front of them.  They should not
> have to learn anything about how we got there.

This document is the bar for comments in every file the public copy
ships: `src/`, `sql/`, `bolt/`, `enterprise/`, `tools/`, `scripts/`, the
tests under `test/`, `bench/`, `drivers/`, `fuzz/`, and the CI, Docker and
deploy files.  It is short on purpose.
When in doubt, follow the example in
[`src/engine/csr/graph_reader.c`](../src/engine/csr/graph_reader.c) and
its header [`src/include/graphreader.h`](../src/include/graphreader.h):
the file header says what the file holds and who calls it, and every
comment is a sentence a newcomer can read.

## Who reads a comment

Write every comment for one reader: a developer who knows PostgreSQL
and Cypher and has never seen this repository.  They know what a
snapshot, a heap tuple, SPI and an `Expand` are.  They don't know what
this project calls things, which test fixture a number came from, or
which version of the store file a field arrived in.

That reader needs three things from a comment:

- **Whole sentences.**  Say what happens and why, with a subject and a
  verb: "A merged run is a copy in the current memory context, so the
  ids are in it."  A note such as "v29: ids behind GS_RUN_ID" makes
  the reader reconstruct the sentence you skipped.
- **Names they already have.**  Name things the way PostgreSQL, Neo4j,
  the Cypher spec or the caller would: a statement, a row, a
  transaction, the caller, the planner.  A word that only this project
  uses is either defined in the
  [glossary](src/content/docs/contributing/glossary.md), and used
  exactly as the glossary defines it, or replaced with plain words.
  A word that only one file coined is replaced, never added to the
  glossary.
- **Abbreviations spelled out.**  Write an abbreviation out the first
  time a file uses it ("GAI (graph adjacency index)"), even if it's in
  the glossary.

Public items are documented for the person who calls them: a `pub`
item in `bolt/`, a SQL function's `COMMENT ON` text, and a C function
other files call.  Say what it returns, what it refuses and what the
caller owns, and give an example where one helps.  Say how it works
only where that changes what the caller must do.

SQL files use the same rules; substitute `--` and `/* … */` as the
comment markers.  The Rust Bolt server in `bolt/` uses them too: a
module opens with a `//!` block saying what it holds, items carry `///`
doc comments, and `//` marks an inline note.  Auto-generated files (e.g. `sql/extension/versions/`,
which is concatenated from `sql/extension/*.sql` by
`tools/build_extension_sql.sh`) are out of scope — edit the source
files and regenerate.

## Comments in tests

A test's reader wants to know what behaviour it holds and why its setup
shows that behaviour: "An edge deleted in the same transaction is not
counted, so the count stays at two."  The same rules apply, with one
allowance: a node label, id or table that the test file itself defines
(`W495M`, node id `928001`) is data the reader can see, so a comment may
name it.  A work-order id, a fixture or label from another file, a
benchmark run, or the history of the bug the test was written for is not.
Keep section headers to what the section checks.

## What a good comment does

A comment is justified when it explains something the code can't:

- **Why this design** — non-obvious invariants, ordering constraints,
  why we picked algorithm A over the obvious algorithm B.
- **Hidden assumptions** — "caller holds the lock", "input is
  guaranteed non-null by the parser", "this runs inside a memory
  context that's reset per-row".
- **External constraints** — protocol wire format, on-disk layout,
  upstream API quirks ("`SPI_execute` returns SPI_OK_SELECT for
  RETURNING clauses too — check `SPI_processed`").
- **Math or domain logic** — formula derivations, Cypher semantics
  references, IEEE 754 corner cases.
- **Public API contracts** — what the function returns, what it
  doesn't, what it can ereport, what allocations the caller owns.

A comment is **not** justified when it restates the code.  Naming
should do that work.

## What a good comment does not do

The patterns below are the things to avoid.  Every one of them has
shown up in this codebase and been removed.

### ❌ Session narrative

```c
/* Today's commit moves the validation up here so we don't repeat
 * the work three times. */
```

A reader doesn't know what "today" was.  Either the rationale is
obvious from the code, in which case delete; or it's not, in which
case state the invariant directly:

```c
/* Validate once at entry — three downstream call sites assume the
 * argument has already been bounds-checked. */
```

### ❌ Bug archaeology

```c
/* Previously we used a static buffer here which caused all sessions
 * to share state; switched to per-context alloc. */
```

The bug is in the git history; the comment should describe what the
code does *now*:

```c
/* Per-context alloc — each session needs its own state. */
```

If the underlying mistake is subtle enough that a future maintainer
might re-introduce it, a one-line warning is appropriate:

```c
/* Per-context alloc.  Static here would cross-contaminate sessions. */
```

### ❌ Benchmark numbers from a specific run

```c
/* Drops community_detection from 465ms to 132ms on SF100. */
```

Numbers go stale on the next hardware generation.  Performance
characteristics belong in the commit message and the benchmark
record, not in the source.  The source should describe the *shape*
of the optimization:

```c
/* Process queue slices in parallel via OpenMP atomics on the
 * shared community state.  Saturation point depends on the highest-
 * degree node (one un-parallelizable iteration sets the floor). */
```

### ❌ Forward-looking TODOs without a tracking link

```c
/* TODO: fix in a future session */
/* FIXME: this is broken for the X case, will address later */
```

Open-source readers cannot act on "future session" or "later".
Every TODO comment in `src/` must do one of:

1. Link to a tracked issue: `/* TODO(#123): explain ... */`
2. State the precondition that would make it actionable:
   `/* TODO: revisit when PG 18 ships native MERGE RETURNING */`
3. Be deleted in favor of either fixing the thing or removing the
   pretense that anyone will fix it.

`HACK` and `XXX` markers are not allowed in `src/`.  Either it's
intentional (rename to a normal comment explaining the constraint)
or it's a real bug (file it).

### ❌ References to internal scope docs

```c
/* See .internal/LEIDEN_PARALLEL_LOCAL_MOVE_SCOPE.md for the
 * design rationale. */
```

`.internal/` paths are not in the public repo.  Either pull the
relevant rationale into the comment, or reference a public-facing
file under `docs/`.

### ❌ Failed-attempt postmortems

```c
/* Why not bulk-synchronous (parallel decide, serial apply):
 *   At pass 0 every node starts in its own singleton community.
 *   Bulk-sync decisions against the unmoved snapshot cause mass
 *   conflicting merges that never converge — empirically 100K
 *   communities and 279s instead of 52 and 0.5s. */
```

The code documents what the code does.  Approaches that were tried
and discarded don't exist in the file and shouldn't be described in
it.  If the wrong approach is genuinely tempting (a future maintainer
might re-try it), one line is enough:

```c
/* Atomic-with-staleness, not bulk-synchronous: the latter doesn't
 * converge from a singleton starting partition. */
```

### ❌ Conversational hedges

```c
/* We probably want to think about whether this should be cached. */
/* I think this is right but not 100% sure. */
/* Note that we might want to revisit this. */
```

Either commit to a position or stay silent.  "We", "I", "you" rarely
belong in C source.  If uncertainty is real, write a one-line
invariant the future maintainer can verify:

```c
/* Cache is correct because <X>.  If <Y> changes, audit this. */
```

### ❌ Shorthand the reader can't decode

```c
/* Decline unless the tier's touched set is clean. */
```

"Decline", "tier" and "touched" are this project's words.  Use them as
the glossary defines them, and say what the reader needs to know:

```c
/* Return no result, so the caller runs the SQL path, when a node this
 * read needs has changed since the base was built. */
```

### ❌ Labels only we can resolve

```c
/* Store v29: a run's neighbor id may live behind GS_RUN_ID. */
/* the fof anti-join count under the W219 hub fixture */
/* IC12's shape walks the whole first label. */
/* Prepared SPI Plan Cache ( - throughput optimization) */
```

A store format version, a fixture's name, a benchmark query's name and
the hole a deleted ticket id left all point at something the reader
doesn't have.  Say what is true of the code: "A run's neighbor ids may
be absent from the base; `GS_RUN_ID` reads one either way."  Describe a
query by its shape (`MATCH (a:Person)-[:KNOWS]->(b) WHERE ...`), not by
the benchmark that contains it.

### ❌ Comment-restatement of obvious code

```c
/* Increment i */
i++;

/* If x is null, return -1 */
if (x == NULL) return -1;
```

The code already says this.  Delete.

## Style mechanics

- **Tense:** present tense, declarative.  "This computes…" not "This
  will compute…" or "We compute…".
- **Voice:** third person about the code.  Avoid "we", "I", "you".
- **Pronouns:** "the caller", "the parser", "this function" — never
  "the user" (ambiguous: end-user or API caller?).
- **Width:** wrap at ~76 columns to match the rest of `src/`.
- **Block style:** `/* … */` for multi-line; `//` for end-of-line
  annotation when the body is one statement.
- **File headers:** every C file starts with a banner: filename,
  one-line summary, longer paragraph if the file's role isn't
  obvious from the directory.  See
  [`graphview_property_filter.c`](../src/engine/storage/graphview_property_filter.c) for the
  shape.
- **Section banners:** `/* ===== Name ===== */` to separate logical
  sections within a long file.  Keep them sparse — they're for
  navigation, not decoration.

## Legitimate uses of "previously"

The word itself is fine when it describes algorithmic state:

```c
/* Exclude previously-visited nodes to prevent revisits. */
```

The smell is "previously this code was broken" / "previously we did
X" — i.e. *change* history rather than *runtime* history.  Apply the
substitution: if you could rewrite the comment without the word
"previously" and lose nothing, the original was telling change
history.  Cut it.

## Legitimate references to other engines / benchmarks

Naming Neo4j, openCypher, or LDBC for compatibility / semantic
reference is fine:

```c
/* Cypher's bag (not set) semantics for COUNT: a pattern matched
 * twice produces two count contributions.  Matches Neo4j and the
 * openCypher TCK. */
```

The smell is benchmark *results* in source comments ("matches Neo4j
205ms", "3.5x faster than"), which belong in commit messages and
benchmark records, not the C file.

## Enforcement

- `scripts/check_comment_hygiene.py` refuses ticket ids, change
  history and measured speeds in every comment the public copy ships,
  and, in `src/`, `bolt/src/` and `sql/`, labels a reader can't resolve:
  store format versions, fixture names, benchmark queries and scales, and
  the hole a deleted id leaves.
- `tools/comment_smell.py` deterministically
  flags the regex-decidable smells — untracked TODO/FIXME, HACK/XXX,
  and `.internal/` references — in `src/`, `sql/`, and `tools/`.  Run
  it with `--staged` for a pre-commit check.
- Review covers the judgement smells the linter can't decide (shorthand,
  notes without a verb, session narrative, bug archaeology, benchmark
  numbers, hedges): [`agents/skills/comment-style.md`](../agents/skills/comment-style.md)
  is the procedure, for a person or an agent.

When in doubt: **delete the comment**.  Code with no comment is
better than code with a misleading or stale one.
