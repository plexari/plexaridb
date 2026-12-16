# Fuzzing

This directory holds coverage-guided libFuzzer harnesses for the Cypher
lexer, parser, expression grammar and packed parameters. The gate is
what runs them.  The files an [OSS-Fuzz](https://google.github.io/oss-fuzz/)
enrolment would start from are here too (`project.yaml`, `Dockerfile`,
and a `build.sh` that reads OSS-Fuzz's environment variables), but the
project is not enrolled and that build has not been run there.

> **Other fuzzers.** These harnesses mutate raw bytes. The repository also
> has generators of plausible Cypher that run against a server
> (`scripts/ci/fuzz_cypher.sh`, `make audit-smith`).
> `make cypher-fuzz` (below) runs these harnesses as the gate does; use
> this folder's build directly when working on a target or reproducing a
> crash.

## Targets

| Harness | Exercises |
|---|---|
| `fuzz_cypher_lex` | Tokenizes arbitrary input until EOF or a hard iteration cap (guards against infinite loops on pathological input). |
| `fuzz_cypher_parse` | Parses arbitrary input into a Cypher AST; covers both valid and invalid parse paths (parser returns NULL via an error out-param). |
| `fuzz_cypher_expr` | Parses input as a Cypher expression (literals, operators, function calls, list/map comprehensions). |
| `fuzz_cypher_packed` | Walks input as the packed parameters `pdb_cypher_bolt_packed` reads; builds without the lexer and parser (`FUZZ_TARGETS=packed`). |

Each harness exposes `LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)`.

## In the gate

`make cypher-fuzz` (`gate.sh`) is a gate step.  For each target it replays the
corpus under ASan and UBSan, then runs 30 s of libFuzzer from a copy of the
corpus, the four side by side, and fails if a target's coverage after loading
its corpus falls under the floor `gate.sh` sets for it.  The floor catches a
harness that runs but returns before the code it fuzzes, which a replay and a
fuzz run both pass.  Raise a floor when the corpus grows; never lower one to
pass.

A harness that runs the parser also bounds its work.  In the fuzz build
`CHECK_FOR_INTERRUPTS()` (`pg_stubs.h`) counts its calls, one per token the
lexer scans and one per recursive parser entry, and aborts past
`FUZZ_STEP_LIMIT(size)`, a bound linear in the input's length.  A parse that
backtracks without bound fails the target as a crash does; the corpus keeps a
seed of each shape it has caught (`nested_*`), and
`scripts/check-fuzz-step-bound.sh` holds the bound in place.

A harness records the stack's top with `fuzz_stack_base = FUZZ_STACK_HERE();`
before it calls the parser, so the stub `check_stack_depth` measures from a
frame address.  The address of a local variable does not work: under ASan it
may sit on the sanitizer's heap-allocated fake stack.

## How the build works

PlexariDB's parser normally compiles against the PostgreSQL backend. To fuzz
it standalone (outside a running server), the build shims out the backend:

- **`include/` + `pg_stubs.h`** — minimal stand-ins for `postgres.h`, `fmgr.h`,
  `funcapi.h`, `miscadmin.h`, `utils/*`, etc. `build.sh` puts `include/` on the
  include path *first* and force-includes `pg_stubs.h`, so the parser sources
  compile without the real PG headers. The `-DFUZZ_BUILD` define gates the
  fuzz-only code paths.
- **`fuzz_stack_globals.c`** — stack-depth-guard globals, always linked (both
  libFuzzer and standalone) so deep-recursion guards work under fuzzing.
- **`standalone_driver.c`** — a `main()` that feeds files/stdin to
  `LLVMFuzzerTestOneInput`. `build.sh` links it only when **no** libFuzzer
  engine is present (i.e. when `CFLAGS` lacks `-fsanitize=fuzzer` and
  `LIB_FUZZING_ENGINE` is empty), so you can build and replay corpus files with
  a plain clang and no fuzzing runtime.

`build.sh` reads the standard OSS-Fuzz environment variables (`CC`, `CXX`,
`CFLAGS`, `LIB_FUZZING_ENGINE`, `OUT`, `SRC`) and falls back to sane local
defaults when they're unset.

The Cypher sources it compiles live in `src/query/cypher/` and the public
headers (`plexaridb.h`, `pdb_error_codes.h`, …) in `src/include/`; both are on
the include path in `build.sh`. If the source tree is restructured, update the
`LEXER_SRC`/`PARSER_SRC` and `-I` paths there to match, or the standalone build
will fail to find the parser sources/headers.

## Build & run locally

**With libFuzzer** (coverage-guided; the gate's second step, after a replay of the corpus):

```bash
cd fuzz
CC=clang \
CFLAGS="-fsanitize=fuzzer,address,undefined -g" \
LIB_FUZZING_ENGINE="" \
OUT=./out SRC=.. ./build.sh

# Fuzz the parser, seeded from the checked-in corpus:
./out/fuzz_cypher_parse out/cypher_parse_corpus
```

**Without a fuzzing engine** (just replay/regression — builds the standalone
driver):

```bash
cd fuzz
CC=clang CFLAGS="-g -O1" OUT=./out SRC=.. ./build.sh

# Replay one input or a whole directory:
./out/fuzz_cypher_parse corpus/cypher_parse/some_case.cypher
./out/fuzz_cypher_parse corpus/cypher_parse/
```

Build outputs land in `out/` (git-ignored). For each target, `build.sh` also
copies the seed corpus to `out/<target>_corpus/` and, if `zip` is available,
produces `out/fuzz_<target>_seed_corpus.zip` in the layout OSS-Fuzz expects.

## Corpus

```
corpus/
  cypher_lex/     seed inputs for the lexer harness
  cypher_parse/   seed inputs for the parser harness
  cypher_expr/    seed inputs for the expression harness
  cypher_packed/  seed inputs for the packed-parameter harness
```

Seeds are real/minimized inputs that give the fuzzer a head start. To
regenerate the stress seeds (deep nesting, trailing escapes at buffer end, and
other UB/OOB/DoS-prone shapes):

```bash
python3 fuzz/generate_stress_corpus.py
```

When the fuzzer finds new coverage it writes new inputs into the corpus dir you
pass on the command line; worthwhile additions can be minimized and committed
back under `corpus/<target>/`.

## Reproducing a crash

A crash leaves a testcase file. To reproduce it:

```bash
cd fuzz
CC=clang CFLAGS="-fsanitize=fuzzer,address,undefined -g" \
  LIB_FUZZING_ENGINE="" OUT=./out SRC=.. ./build.sh

# Run the single crashing input through the relevant target:
./out/fuzz_cypher_parse /path/to/testcase
```

The sanitizer (ASan or UBSan) prints the stack at the point
of failure. For a non-libFuzzer build, the standalone driver replays the same
file the same way.

## OSS-Fuzz project config

The project is not enrolled; these files are what an enrolment would
use.  `project.yaml` is the project definition that would live at
`projects/plexaridb/project.yaml` in the upstream `oss-fuzz` repo:

- **Sanitizers:** address, undefined, memory
- **Engines:** libfuzzer, afl, honggfuzz
- **Architecture:** x86_64
- **Language:** c

`Dockerfile` is a draft of the OSS-Fuzz build image: it starts from
`gcr.io/oss-fuzz-base/base-builder`, copies the repo into `$SRC/plexaridb` and
stages `build.sh`.  It has not been built; expect to adjust paths before
it works there.
