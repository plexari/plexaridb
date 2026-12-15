# Comment style

Read this before writing, changing or reviewing a comment, under `src/`,
`bolt/`, `sql/`, `tools/`, `scripts/`, `test/`, `drivers/`, `fuzz/` and the
CI and Docker files.

## What this is

[`docs/COMMENT_STYLE.md`](../../docs/COMMENT_STYLE.md) is the rule, with
its reasons and examples.  This guide is the procedure: what to check, in
what order, and which scripts check part of it for you.  The rule in one
line: a first-time reader learns something useful about the code in front
of them, and nothing about how it got that way.

That reader knows PostgreSQL and Cypher (a snapshot, a heap tuple, SPI, an
`Expand`) and has never seen this repository, its issues or its test
fixtures.  For the shape and the voice, match
[`src/engine/csr/graph_reader.c`](../../src/engine/csr/graph_reader.c) and
[`src/include/graphreader.h`](../../src/include/graphreader.h).

Generated files are out of scope: `sql/extension/versions/` is
concatenated from `sql/extension/*.sql` by `tools/build_extension_sql.sh`,
so edit the sources and run `make`.

## Procedure

For every comment you write, and every comment in the lines a diff touches:

1. **Is it needed?**  A comment earns its place by saying what the code
   cannot: why this design, a hidden assumption ("the caller holds the
   lock"), an external constraint (wire format, on-disk layout, an upstream
   API quirk), the math or the Cypher semantics, or a public contract
   (what it returns, refuses, raises, and what the caller owns).  If it
   restates the code, delete it.  When in doubt, delete: no comment beats
   a stale one.

2. **Is it still true?**  Check each claim against the code: counts,
   "always", "only", who calls it, what it returns, which setting turns it
   on.  A comment next to changed code is the likeliest to be wrong.

3. **Does it tell history?**  Session narrative ("today's commit moves"),
   bug archaeology ("previously this caused"), and failed-attempt
   postmortems go to the commit message.  State the invariant that holds
   now.  "Previously" is fine for runtime state ("previously visited
   nodes"); the test is whether dropping the word loses anything.

4. **Does it carry a label only the project can resolve?**  An issue or
   work-order id, a store format version, a fixture from another file, a
   benchmark query or scale, or the gap a deleted id left.  Say what is true
   of the code; describe a query by its Cypher shape.

5. **Does it carry a number from a run?**  Timings and speed-ups go stale;
   describe the shape of the optimization.  A cost coefficient or domain
   math is not a run figure.

6. **Can the reader decode every word?**  Project words ("tier",
   "decline", "touched", "delta") are used exactly as the
   [glossary](../../docs/src/content/docs/contributing/glossary.md) defines
   them, or replaced with plain words.  A word one file coined is replaced,
   never added to the glossary.  Spell an abbreviation out at its first use
   in the file, even if the glossary has it.

7. **Is it a sentence?**  A note without a verb makes the reader rebuild
   the sentence you skipped.  Present tense, third person about the code;
   no "we", "I", "you"; "the caller", not "the user".  No hedges ("we
   probably want to"): commit to a position or write a one-line invariant
   someone can verify.

8. **Is a TODO actionable?**  `TODO(#123): ...` links an issue, or
   `TODO: revisit when <precondition>` names what would make it
   actionable; otherwise fix the thing or delete the line.  `HACK` and
   `XXX` are not allowed in `src/`.

9. **Mechanics.**  Wrap at about 76 columns.  `/* ... */` for a block,
   `//` for one statement's annotation; SQL uses `--` and `/* ... */`.
   Rust in `bolt/` opens a module with a `//!` block and documents items
   with `///`.  Every C file opens with a banner: the file name, a one-line
   summary, and a paragraph when the role is not obvious from the
   directory.  Section banners (`/* ===== Name ===== */`) are for
   navigation in long files; keep them few.

10. **Who reads a public item?**  A C function other files call, a `pub`
    Rust item, and a SQL function's `COMMENT ON` text are written for the
    caller: what it returns, refuses and owns, with an example where one
    helps.  `COMMENT ON` bodies are SQL strings: double an apostrophe
    (`Node2Vec''s`), and run the statement against a live database, since
    `make` does not catch a lone one.

## Tests

The same rules apply, with one allowance: a label, node id or table the
test file itself defines is data the reader can see, so a comment may name
it.  A test comment says what behaviour the test holds and why its setup
shows it: "An edge deleted in the same transaction is not counted, so the
count stays at two."  Section headers say what the section checks.

## Before and after

From the style guide:

```c
/* Today's commit moves the validation up here so we don't repeat
 * the work three times. */
/* Validate once at entry — three downstream call sites assume the
 * argument has already been bounds-checked. */
```

```c
/* Previously we used a static buffer here which caused all sessions
 * to share state; switched to per-context alloc. */
/* Per-context alloc.  Static here would cross-contaminate sessions. */
```

```c
/* Decline unless the tier's touched set is clean. */
/* Return no result, so the caller runs the SQL path, when a node this
 * read needs has changed since the base was built. */
```

```c
/* Store v29: a run's neighbor id may live behind GS_RUN_ID. */
/* A run's neighbor ids may be absent from the base; GS_RUN_ID reads
 * one either way. */
```

Naming Neo4j, openCypher or LDBC for semantics is fine ("matches Neo4j
and the openCypher TCK"); quoting their benchmark results is not.

## Checks

Run these after editing comments; the gate (`./docker-dev.sh check`) runs
all of them.

```bash
python3 scripts/check_comment_hygiene.py [path ...]   # one line per finding
python3 scripts/check_comment_hygiene.py --count      # the tree's total
bash scripts/check-ticket-refs.sh                     # the ratchet below
python3 tools/comment_smell.py [path ...]             # or --staged
bash scripts/ci/lint.sh                               # runs comment_smell and more
```

- `scripts/check_comment_hygiene.py` reads the comments of every tracked
  source file (C, SQL, Rust, Python, shell, YAML and the rest) and flags a
  comment that cites an internal tracking id, narrates past code, asserts a
  measured speed, or, in `src/`, `bolt/src/` and `sql/`, names a label a
  reader cannot resolve (a store format version, a fixture, a benchmark
  query or scale).  In C and SQL it reads trailing comments too, never
  strings.  It also reads every line of tracked Markdown for tracking ids
  and private links outside `docs/`, so this guide is held to it.  A line
  holding `keep-id: <why>` exempts an id-shaped value that is data.
- `scripts/check-ticket-refs.sh` fails on a work-order number in a C
  string literal under `src/` (an error message, a hint, a GUC description)
  or in a `COMMENT ON` body, and on any rise in the hygiene count over
  `scripts/ci/ticket-refs-baseline.txt`.  The baseline is 0, so any new
  finding fails.
- `tools/comment_smell.py` flags a TODO or FIXME with neither an issue
  link nor a precondition, a `HACK` or `XXX` marker, and a reference to a
  private scope document, in comment text only.  `scripts/ci/lint.sh` runs
  it over `src/`, `sql/` and `tools/`.
- `python3 tools/add_license_headers.py --check` lists source files
  missing the license header that opens every file; `lint.sh` runs it.
  Without `--check` the tool writes headers into files.

None of these decides the judgement calls: whether a comment is needed,
true, a sentence, or in the reader's words.  Those are steps 1, 2, 6 and 7
above, and a reviewer applies them to every comment a diff touches.

## Where the rest goes

History, the bug a change fixed, how it was found, and run figures go in
the commit message.  Issue references go in the commit message or the pull
request, not in source.
