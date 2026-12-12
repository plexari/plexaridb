# PlexariDB: unified graph, vector, and full-text search in PostgreSQL
# Makefile for extension build system

MODULE_big = plexaridb
# Source files: derived from the layered src/ tree.  Every .c under
# src/ compiles into the extension; adding a new file just means
# dropping it in the right subdir.  The layout is
# engine / services / query / runtime / include.
SOURCES := $(shell find src -name '*.c')
OBJS := $(SOURCES:.c=.o)

EXTENSION = plexaridb
# The install script for plexaridb.control's default_version (the names
# here and below are held to it by scripts/check-version.sh).  A later
# schema change appends its upgrade script here.
DATA = plexaridb--0.1.0.sql
# pg_upgrade for a cluster that holds a graph: installed beside pg_upgrade
# in the server's bin directory (operations/upgrades.md).
SCRIPTS = scripts/pg_upgrade_plexaridb.sh

# The regression tests `make installcheck` runs through PGXS.
REGRESS = plexaridb_basic plexaridb_types plexaridb_traversal plexaridb_algorithms \
          plexaridb_performance plexaridb_edge_cases plexaridb_errors \
          plexaridb_cypher_lex plexaridb_cypher_parse \
          plexaridb_cypher_plan plexaridb_cypher_read \
          plexaridb_cypher_write plexaridb_cypher_advanced \
          plexaridb_cypher_functions plexaridb_cypher_call \
          plexaridb_cypher_comprehensions plexaridb_cypher_vector \
          plexaridb_cypher_unwind plexaridb_cypher_correlated_anchor \
          plexaridb_cypher_optional \
          plexaridb_cypher_patterncomp \
          plexaridb_cypher_reduce plexaridb_cypher_temporal \
          plexaridb_cypher_foreach \
          plexaridb_foreach_match \
           \
          plexaridb_cypher_hardening \
          plexaridb_cypher_udf \
          plexaridb_apoc \
          plexaridb_multigraph plexaridb_cypher_subqueries plexaridb_matview \
          plexaridb_cypher_exists_multi plexaridb_cypher_pattern_bugs \
          plexaridb_cypher_delete_set plexaridb_cypher_null_merge \
          plexaridb_cypher_case_agg plexaridb_cypher_case_lazy \
          plexaridb_cypher_list_agg \
          plexaridb_cypher_nullif \
          plexaridb_cypher_crash_safety \
          plexaridb_cypher_var_scope \
          plexaridb_cypher_label_bugs \
          plexaridb_cypher_dos_guards \
          plexaridb_memory_cleanup \
          plexaridb_cypher_varexpand_opt \
          plexaridb_path_traversal \
          plexaridb_cypher_query_consistency \
          plexaridb_cypher_list_ops \
          plexaridb_cypher_where_clause \
          plexaridb_cypher_nested_set \
          plexaridb_cypher_boolean_tautology \
          plexaridb_cypher_sort_types \
          plexaridb_sort_nulls \
          plexaridb_cypher_unwind_call \
          plexaridb_cypher_skip_expr \
           \
          plexaridb_cypher_agg_types \
          plexaridb_cypher_merge_remove \
          plexaridb_rls_store \
          plexaridb_cypher_set_ops \
          plexaridb_vector_index \
          plexaridb_batch_import \
          plexaridb_multi_source \
          plexaridb_pgq \
          plexaridb_semantic_layer \
          plexaridb_ann_search \
          plexaridb_cypher_filter_pushdown \
          plexaridb_cypher_or_pushdown \
          plexaridb_cypher_neq_pushdown \
          plexaridb_cypher_size_pattern \
          plexaridb_cypher_call_splice \
          plexaridb_cypher_dup_alias \
          plexaridb_neo4j_migrate \
          plexaridb_equiv_queries \
          plexaridb_union_correctness \
          plexaridb_cypher_ergonomics \
          plexaridb_orderby_patterncomp \
          plexaridb_index_relation \
          plexaridb_where_return_corruption \
          plexaridb_ann_search_api \
          plexaridb_multi_edge_types \
          plexaridb_traversal_filtered \
          plexaridb_cypher_agg_sort_pushdown \
          plexaridb_in_operator \
          plexaridb_null_handling \
          plexaridb_predicate_funcs \
          plexaridb_text_search \
          plexaridb_trgm_index \
          plexaridb_cache_isolation \
          plexaridb_slow_query_log \
          plexaridb_starts_with_pushdown \
          plexaridb_sort_pushdown \
          plexaridb_collect_subquery \
          plexaridb_tostring_lists \
          plexaridb_nonexistent_object \
          plexaridb_in_empty_list \
          plexaridb_window_functions \
          plexaridb_path_return \
          plexaridb_schema_functions \
          plexaridb_null_where \
          plexaridb_in_subquery \
          plexaridb_geospatial \
          plexaridb_geojson \
          plexaridb_geo_consistency \
          plexaridb_estimate_count \
          plexaridb_unicode \
          plexaridb_merge_errors \
          plexaridb_memory_loops \
          plexaridb_cypher_constraints \
          plexaridb_plan_cache \
          plexaridb_orderby_perf \
          plexaridb_mixed_types_anchor \
          plexaridb_schema_property_types \
          plexaridb_ttl \
          plexaridb_hungarian \
          plexaridb_count_pushdown \
          plexaridb_composite_where \
          plexaridb_limit_dedup_pushdown \
          plexaridb_skip_dst_props \
          plexaridb_error_codes \
          plexaridb_array_index_opt \
          plexaridb_path_node_filter \
          plexaridb_opt_rule_toggles \
          plexaridb_column_pruning \
          plexaridb_index_aware \
          plexaridb_selectivity \
          plexaridb_count_predicate \
          plexaridb_fulltext_search \
          plexaridb_union_views \
          plexaridb_rel_prop_index \
          plexaridb_skip_scan \
          plexaridb_view_concurrent \
          plexaridb_list_null_eq \
          plexaridb_bfs_zero_hop \
          plexaridb_ornull_funcs \
          plexaridb_cypher_regression

# Test SQL and expected output live under test/, not the repo root, so
# point PGXS's pg_regress at it. Without this, `make installcheck` (and
# `make check` / `check-full`) default --inputdir to '.' and bail with
# "cannot open ./sql/plexaridb_basic.sql". The canonical runner
# test/run_regress.sh uses the same --inputdir=test.
REGRESS_OPTS = --inputdir=test

# Isolation tests for concurrency
ISOLATION = leiden_concurrent pagerank_concurrent graph_mutation \
            traversal_concurrent write_conflict algorithm_mutation heavy_concurrent \
            cypher_concurrent \
            cypher_sort_concurrent cypher_mvcc \
            apoc_do_concurrent

# TAP tests for server lifecycle and resilience
# Note: TAP_TESTS not set here because pgxs uses 'ifdef' (not ifeq 1),
# so even TAP_TESTS=0 triggers prove. Use 'make tapcheck' instead,
# which drops to the postgres user (initdb refuses to run as root).

# SOURCES is defined at the top of this Makefile by `find`, which reaches
# every depth of src/ (engine/algorithms/centrality and the like), so it
# is not redefined here.  HEADERS lists the headers under src/include/.
HEADERS := $(shell find src/include -name '*.h')

# PostgreSQL configuration
PG_CONFIG = pg_config
PGXS := $(shell $(PG_CONFIG) --pgxs)

# Include paths:
# -I $(srcdir)/src           — for headers beside their sources (query/cypher,
#                              engine/storage and the like).
# -I $(srcdir)/src/include   — for the headers shared across the tree
#                              (plexaridb.h, graphreader.h, graphview.h,
#                              projection_store.h, pdb_error_codes.h, util.h).
PG_CPPFLAGS = -I$(srcdir)/src -I$(srcdir)/src/include -I$(includedir_server) -I$(includedir)
SHLIB_LINK = -lm -ldl

# Platform-specific optimizations
# USE_SIMD is an AVX2-only compile switch (graph_analytics.c AVX kernels).
# NEON code in simd_vector_ops.c gates on __aarch64__ directly and does not
# depend on USE_SIMD. Do NOT define USE_SIMD on aarch64.
ifeq ($(shell uname -m), x86_64)
    PG_CPPFLAGS += -DUSE_AVX2 -mavx2 -mfma -DUSE_SIMD
endif

ifeq ($(shell uname -m), aarch64)
    PG_CPPFLAGS += -DUSE_NEON
    # Some aarch64 toolchains (Debian 13 + gcc-12 on Grace) emit a redundant
    # `retaa` after `autiasp` when -mbranch-protection=standard is inherited
    # from pg_config CFLAGS. The double-authenticate fault is observed at
    # plexaridb _PG_init time on NVIDIA Grace. Force-disable so the extension
    # uses plain ret/leaf returns; PG's own binary keeps its branch protection.
    PG_CPPFLAGS += -mbranch-protection=none
endif

# Optimization: -O3 with debug symbols.  -march=native works on both
# x86_64 and aarch64 with gcc and clang.
#
# MARCH: dev builds default to the build machine's ISA. Release tarballs
# must run on other people's CPUs — build-release.sh overrides this to
# x86-64-v3 (Haswell 2013+, the floor the unconditional -mavx2 above
# already imposes) / armv8-a.
MARCH ?= native
PG_CPPFLAGS += -O3 -march=$(MARCH) -g -Wall -Wextra -std=c99 -fno-strict-aliasing
# A printf-style call whose arguments do not match its format (an int64
# printed with %d, say) fails the build: the mismatch would print a wrong
# number, into an error message or into SQL the extension composes.
PG_CPPFLAGS += -Werror=format

# OpenMP: enabled when the compiler named gcc accepts -fopenmp; without it the
# parallel algorithms run single-threaded.
ifneq ($(shell echo 'int main(){return 0;}' | gcc -fopenmp -x c -o /dev/null - 2>/dev/null && echo yes),)
    PG_CPPFLAGS += -fopenmp
    SHLIB_LINK += -lgomp
    $(info ✅ OpenMP support enabled - GCC gets full OpenMP, Clang uses intelligent fallback)
    $(info 🔧 Runtime performance: Full multi-core parallelism available)
else
    $(info ⚠️  OpenMP not available - parallel operations will use single-threaded fallback)
endif

# The version's one definition is plexaridb.control's default_version: it
# names the install script and is built into the extension and the Bolt
# server (scripts/check-version.sh).
EXTVERSION := $(shell sed -n "s/^default_version = '\(.*\)'/\1/p" plexaridb.control)
PG_CPPFLAGS += -DPLEXARIDB_VERSION_STRING=\"$(EXTVERSION)\"

# Cross-extension ABI: PLEXARIDB_BUILDING_DSO=1 flips the
# PLEXARIDB_ABI_EXPORT macro in src/include/plexaridb_abi.h from
# PGDLLIMPORT (consumer side, what enterprise.so sees) to
# PGDLLEXPORT (producer side, what we're building right here).  See
# the header comment for the full handshake.
PG_CPPFLAGS += -DPLEXARIDB_BUILDING_DSO=1

# The oldest PostgreSQL major version the version-check target accepts: the
# lowest of the supported versions the CI matrix builds
# (scripts/check-version-matrix.sh holds the two together).
PG_MAJOR_VERSION = $(shell $(PG_CONFIG) --version | grep -oE '[0-9]+' | head -1)
PG_MIN_VERSION = 15

# Generate extension SQL from source files in sql/extension/.
# Two-stage chain against a drift hazard:
#
#   sql/extension/*.sql  →  sql/extension/versions/plexaridb--0.1.0.sql
#                                   (via build_extension_sql.sh)
#                                   ↓
#                              plexaridb--0.1.0.sql  (repo root, what DATA= ships)
#
# With two rules, running build_extension_sql.sh by hand (it writes only
# the versions/ file) leaves the root file out of date in a way make can
# see: the next `make` finds the versions file newer than the root copy
# and copies it again.  A single rule would let `make install` ship an
# older root file, which then fails at CREATE EXTENSION.
sql/extension/versions/plexaridb--0.1.0.sql: $(sort $(wildcard sql/extension/[0-9]*.sql)) \
		$(sort $(wildcard sql/modules/core/*.sql sql/modules/utilities/*.sql sql/modules/extensions/*.sql sql/modules/advanced/*.sql)) \
		sql/dump_manifest.toml
	@./tools/build_extension_sql.sh

plexaridb--0.1.0.sql: sql/extension/versions/plexaridb--0.1.0.sql
	@cp $< $@

# Ensure 'all' is the default goal (PGXS defines the all recipe via include below)
.DEFAULT_GOAL := all

# The Bolt protocol server, plexaridb-bolt: a standalone daemon with its
# metrics listener for /health and /metrics.  It is the Rust workspace in
# bolt/, built by cargo with the toolchain bolt/rust-toolchain.toml pins and
# the dependencies Cargo.lock pins (--locked: a build never re-resolves
# them).  scripts/install-rust.sh installs the toolchain.  cargo decides
# what is stale, so the target always runs it.
CARGO ?= $(shell command -v cargo 2>/dev/null || echo $(HOME)/.cargo/bin/cargo)

.PHONY: plexaridb-bolt
plexaridb-bolt:
	cd bolt && $(CARGO) build --release --locked
	install -m 755 bolt/target/release/plexaridb-bolt plexaridb-bolt

.PHONY: bolt bolt-test bolt-clean
bolt: plexaridb-bolt
	@echo "Built plexaridb-bolt server"

# The server's own tests: unit tests, and the decoders fed generated input.
bolt-test:
	cd bolt && $(CARGO) test --release --locked

bolt-clean:
	rm -f plexaridb-bolt
	cd bolt && $(CARGO) clean

# Enterprise extension (BSL 1.1) — built as a separate plexaridb_enterprise.so.
# Reaches into the community .so via the small ABI surface declared in
# src/include/plexaridb_abi.h (PGDLLEXPORT/PGDLLIMPORT, ABI version
# handshake at _PG_init).  See enterprise/Makefile for the build details.
#
# `make oss` is an alias for the default `all` target, kept as a name to
# emphasise the dual-extension layout in scripts/docs.
.PHONY: oss enterprise enterprise-install enterprise-clean enterprise-check
oss: all
	@echo "Built plexaridb.so (Apache 2.0 community extension)"

enterprise:
	@$(MAKE) -C enterprise
	@echo "Built plexaridb_enterprise.so (BSL 1.1)"

enterprise-install:
	@$(MAKE) -C enterprise install
	@echo "Installed plexaridb_enterprise.so + plexaridb_enterprise.control"

enterprise-clean:
	@$(MAKE) -C enterprise clean
	@rm -f enterprise/plexaridb_enterprise--0.1.0.sql

enterprise-check:
	@./tools/build_enterprise_sql.sh --check

# Custom targets
.PHONY: format clean-all install-dev check check-local installcheck isolationcheck tapcheck check-asan check-sanitizer cypher-fuzz fuzz-all libfuzz-all check-full reload-sql test-main test-all

# Reload SQL modules into running database (no restart needed)
reload-sql:
	@PDB_RELOAD_DEFAULT_MODULES=1 bash scripts/reload-sql.sh

# pg_regress tests (fast, isolated)
test-main:
	@./test/run_regress.sh main

test-all:
	@./test/run_regress.sh all

# Pre-PR local gate: the checks a contributor should pass before opening a
# pull request.  It covers more than the CI workflows do: the build, the
# full regression suite, every isolation spec, the TAP tests, the security
# audit and the Bolt and health/metrics suites.  It delegates to
# docker-dev.sh, which drives the dev container.  For the inner loop use
# `make test-main`; for targeted suites (TCK, PostgreSQL version matrix,
# sanitizers) see CONTRIBUTING.md.
check-local:
	@./docker-dev.sh check

# openCypher TCK conformance — runs the Gherkin scenarios of the
# upstream openCypher Technology Compatibility Kit and reports per-
# category pass rate.  See tck/README.md for what this measures and
# what it doesn't.
test-tck:
	@python3 tck/run_tck.py --report tck/results.json

test-tck-quick:
	@python3 tck/run_tck.py --category clauses/match --limit 100

# PG version matrix — build the per-PG image and run main schedule against it.
# Lets you reproduce CI matrix failures locally without GitHub Actions.
# Usage: make test-pg15 | test-pg16 | test-pg17 | test-pg18 | test-pg-all
test-pg15: PG_VERSION=15
test-pg16: PG_VERSION=16
test-pg17: PG_VERSION=17
test-pg18: PG_VERSION=18
test-pg15 test-pg16 test-pg17 test-pg18:
	@./test/run_pg_version.sh $(PG_VERSION)

test-pg-all:
	@for v in 15 16 17 18; do \
		echo "=== PG$$v ==="; \
		./test/run_pg_version.sh $$v || exit 1; \
	done

# Format source code
format:
	@if command -v clang-format >/dev/null 2>&1; then \
		find src/ -name '*.c' -o -name '*.h' | xargs clang-format -i; \
		echo "Source code formatted"; \
	else \
		echo "clang-format not found, skipping formatting"; \
	fi

# Extended clean
clean-all: clean bolt-clean
	rm -f src/*/*.o *.so *.bc regression.out regression.diffs
	rm -rf results/ expected/

# Development installation with debugging
install-dev: DEBUG=1
install-dev: clean all install
	@echo "PlexariDB development build installed"

# Version check
version-check:
	@if [ $(PG_MAJOR_VERSION) -lt $(PG_MIN_VERSION) ]; then \
		echo "Error: PostgreSQL $(PG_MIN_VERSION)+ required, found version $(shell $(PG_CONFIG) --version)"; \
		exit 1; \
	fi

# Pre-build setup
# plexaridb--0.1.0.sql (root, gitignored, listed in DATA=) is generated from
# the committed sql/extension/versions/ copy. Without it as an `all`
# prerequisite, a clean build never generates it and `make install` fails
# with "cannot stat './/plexaridb--0.1.0.sql'". Existing trees only worked
# because a prior build left the file behind.
all: version-check plexaridb--0.1.0.sql

# Test targets
check: installcheck

installcheck: all
	@echo "Running PostgreSQL regression tests..."

isolationcheck: all
	@echo "Running isolation tests for concurrency..."
	/usr/lib/postgresql/16/lib/pgxs/src/test/isolation/pg_isolation_regress \
		--inputdir=./ --outputdir=./output_iso \
		--bindir='/usr/lib/postgresql/16/bin' \
		--dbname=plexaridb --load-extension=plexaridb \
		$(ISOLATION)

tapcheck: all
	@echo "Running TAP tests for server lifecycle validation..."
	@if [ "$$(id -u)" = "0" ]; then \
		su - postgres -c "cd /plexaridb && PATH=/usr/lib/postgresql/16/bin:\$$PATH PG_REGRESS=/usr/lib/postgresql/16/lib/pgxs/src/test/regress/pg_regress prove -I /usr/lib/postgresql/16/lib/pgxs/src/test/perl test/tap/t/*.pl"; \
	else \
		prove -I /usr/lib/postgresql/16/lib/pgxs/src/test/perl test/tap/t/*.pl; \
	fi

check-asan: CFLAGS += -fsanitize=address -fno-omit-frame-pointer
check-asan: clean all installcheck
	@echo "Memory safety tests completed with AddressSanitizer"

# ASan + UBSan combined (matches CI sanitizer job)
check-sanitizer: CFLAGS += -fsanitize=address,undefined -fno-omit-frame-pointer -g -O1
check-sanitizer: LDFLAGS += -fsanitize=address,undefined
check-sanitizer: clean all installcheck
	@echo "Sanitizer tests completed (ASan+UBSan)"

# Cypher engine fuzz: the lexer, the parser, the expression parser and the
# packed-parameter walk.  Each corpus replayed under ASan+UBSan, then 30 s
# of coverage-guided libFuzzer per target side by side, each held to a
# coverage floor (fuzz/gate.sh says why).  The gate runs it.
cypher-fuzz:
	@bash fuzz/gate.sh

# libFuzzer-mode build for coverage-guided fuzzing.  Use these for active
# bug-hunting (long-running runs); the targets above are CI-style one-shot
# corpus replays.  Each libfuzz-* target builds the harness with
# -fsanitize=fuzzer,address,undefined and -DFUZZ_LIBFUZZER (which gates
# the seeded main() out and exposes LLVMFuzzerTestOneInput).
#
# Run e.g.:
#   /tmp/libfuzz/fuzz_cypher_parse -max_total_time=300 fuzz/corpus/cypher_parse/
#
# Requires clang (not gcc — libFuzzer is an LLVM runtime).
FUZZ_LIBFUZZ_CFLAGS = -fsanitize=fuzzer,address,undefined -g -O1 -fno-omit-frame-pointer

.PHONY: cypher-libfuzz libfuzz-all

cypher-libfuzz:
	@echo "[cypher-libfuzz] building..."
	@CC=clang CFLAGS='$(FUZZ_LIBFUZZ_CFLAGS)' \
	    LIB_FUZZING_ENGINE='' OUT=/tmp/libfuzz SRC=$(CURDIR) bash fuzz/build.sh
	@echo "[cypher-libfuzz] built: /tmp/libfuzz/fuzz_cypher_{lex,parse,expr,packed}"

libfuzz-all: cypher-libfuzz
	@echo "All libFuzzer harnesses built in /tmp/libfuzz/.  Run with e.g.:"
	@echo "  /tmp/libfuzz/fuzz_<name> -max_total_time=300 -rss_limit_mb=2048 [corpus_dir]"

fuzz-all: cypher-fuzz bolt-test
	@echo "All parser fuzz harnesses passed."

# Source audit: detect patterns that historically caused real bugs.
# Advisory — not a CI gate, since the grep is heuristic.  Review the
# listed lines and confirm each is either guarded (preceding INT_MAX / 2
# check) or unreachable (size_t, server-trusted input, etc.).
.PHONY: audit audit-deep audit-precommit audit-codeql audit-matrix audit-smith audit-pgspot audit-diff audit-diff-baseline audit-memory audit-full security-docs
# Deep audit — runs scripts/ci/audit.sh.  Each section's output references
# the matching playbook section (docs/security/playbook.md#sec-NN).
audit-deep:
	@bash scripts/ci/audit.sh

# Pre-commit audit — shows which playbook sections apply to current
# changes.  Reads either staged + unstaged diff, or a git revision range.
# Usage:
#   make audit-precommit                 # current changes
#   make audit-precommit REV=HEAD~5      # last N commits
audit-precommit:
	@bash scripts/ci/pre-commit-audit.sh $(REV)

# CodeQL queries — for bug classes grep can't catch (data-flow,
# missing-check).  Requires CodeQL CLI installed (see
# docs/security/codeql/README.md for setup).
audit-codeql:
	@if [ ! -d plexaridb.db ]; then \
		echo "CodeQL database not built.  Run:"; \
		echo "  codeql database create plexaridb.db --language=cpp --command='make clean && make'"; \
		exit 1; \
	fi
	@for q in docs/security/codeql/*.ql; do \
		echo "=== $$(basename $$q) ==="; \
		codeql query run "$$q" -d plexaridb.db --output=/tmp/r.bqrs 2>&1 | tail -5; \
		codeql bqrs decode /tmp/r.bqrs --format=text 2>/dev/null || true; \
	done

# Multi-PG-version build matrix — local.  Cold build + CREATE EXTENSION +
# the main pg_regress schedule against each docker/Dockerfile.pgN (PG 15,
# 16, 17, 18).  Not a smoke test: a version that builds and loads but
# fails the suite fails here.  Same instrument the CI matrix runs — see
# scripts/ci/build-matrix.sh.
# Usage: make audit-matrix             # all four versions
#        make audit-matrix VERS="15 17" # subset
audit-matrix:
	@bash scripts/ci/build-matrix.sh $(VERS)

# Random-Cypher fuzz via tools/cypher_smith.py — exercises the
# executor end-to-end through pdb_cypher.  Complements the
# parser-only libFuzzer harnesses.
# Usage: make audit-smith              # 1000 iterations
#        make audit-smith N=5000       # longer run
audit-smith:
	@python3 tools/cypher_smith.py -n $(or $(N),1000)

# pgspot — PostgreSQL-extension-specific SQL safety checker.
# Catches SECURITY DEFINER misuse, missing SET search_path,
# unsafe permissions, etc.  Documented as acceptable third-party in
# docs/security/audit-2026-05.md ("Tools we DO use" section).
#
# pgspot is pip-installable.  First run:
#   pip install --user pgspot
# Or in a venv to keep the dep isolated:
#   python3 -m venv .venv-ci && .venv-ci/bin/pip install pgspot
audit-pgspot:
	@if ! command -v pgspot >/dev/null 2>&1; then \
		echo "pgspot not installed.  Install with:"; \
		echo "  pip install --user pgspot   # or pipx install pgspot"; \
		echo "Then re-run 'make audit-pgspot'.  See docs/security/playbook.md."; \
		exit 1; \
	fi
	@for f in plexaridb*.sql sql/extension/versions/*.sql; do \
		[ -f "$$f" ] || continue; \
		echo "=== pgspot: $$f ==="; \
		pgspot "$$f" || true; \
	done

# Differential testing harness: PlexariDB vs Neo4j.  Catches *silent
# wrong answers* (semantic divergence between engines on the same query),
# which is the security-relevant class that cypher_smith misses (smith
# only finds crashes).  Requires a running Neo4j; set NEO4J_URI / USER
# / PASSWORD env vars or pass on the command line.
#
# Optional dep: `pip install neo4j` for the bolt driver.  If absent,
# the harness says so and exits 2 before running any query.
audit-diff:
	@python3 tools/cypher_differential.py \
		--query-file test/differential/corpus.cypher

# Baseline mode: PlexariDB-only, no Neo4j required.  Captures a
# normalized JSON of every corpus query's output so a later diff
# (against Neo4j or against a future PlexariDB version) is meaningful.
audit-diff-baseline:
	@python3 tools/cypher_differential.py --mode=plexaridb-only \
		--query-file test/differential/corpus.cypher

# Memory profile under load — runs N Cypher queries against a single
# long-lived backend and measures RSS slope.  A slope > 0.5 KB/query
# (default threshold) is a leak.  N defaults to 5000; run with N=20000
# before release.
audit-memory:
	@python3 tools/memory_profile.py --iterations $(or $(N),5000)

# Full local audit pipeline.  Runs every check we have locally:
# audit script, fuzz corpus replay, sanitizer suite, random-Cypher,
# main test suite.  It skips CodeQL (its command-line tool has no aarch64
# build) and Coverity (which uploads the source to a cloud service).
#
# Run it before any commit that touches security-sensitive paths.
audit-full:
	@echo "==========================================================="
	@echo "Full local security audit"
	@echo "==========================================================="
	@echo
	@echo "[1/6] make audit-deep (grep-based pattern scan)"
	@$(MAKE) audit-deep | grep -E "^===|FAIL|FIX|ERROR" || true
	@echo
	@echo "[2/6] make cypher-fuzz (libFuzzer corpus replay)"
	@$(MAKE) cypher-fuzz 2>&1 | tail -10
	@echo
	@echo "[3/6] make fuzz-all (other parser harnesses)"
	@$(MAKE) fuzz-all 2>&1 | tail -10 || echo "(some fuzz harnesses skipped — verify)"
	@echo
	@echo "[4/6] make audit-smith N=500 (random-Cypher executor fuzz)"
	@$(MAKE) audit-smith N=500 2>&1 | tail -10
	@echo
	@echo "[5/6] make test-main (pg_regress main schedule)"
	@bash test/run_regress.sh main 2>&1 | tail -5
	@echo
	@echo "[6/6] make test-tenant-isolation (multi-tenant regression)"
	@bash test/run_regress.sh plexaridb_tenant_isolation 2>&1 | tail -3
	@echo
	@echo "==========================================================="
	@echo "Full audit complete.  Review output for any FIX / FAIL hits."
	@echo "==========================================================="

# Regenerate doc cross-references.  Currently a placeholder — the
# playbook is hand-edited; this target exists for future automation
# (e.g. extracting SEC-NN anchors and re-running audit.sh's section
# headers if they go out of sync).
security-docs:
	@echo "Security docs are hand-edited; no generation required."
	@echo ""
	@echo "Files in docs/security/:"
	@ls -la docs/security/
	@echo ""
	@echo "Quick sanity check — audit.sh sections that reference SEC-NN:"
	@grep -E "playbook: SEC-" scripts/ci/audit.sh || echo "(none)"

audit:
	@echo "=== Audit: unguarded p++ after backslash (should be empty) ==="
	@grep -rnE "if \(\*[a-zA-Z_>.]+ == '\\\\\\\\'\) [a-zA-Z_>.]+\+\+;\$$" src/ 2>/dev/null \
	    || echo "(none)"
	@echo ""
	@echo "=== Audit: recursive parsers — verify each has a depth limit ==="
	@echo "  Known guarded:"
	@echo "    bolt/src/packstream.rs Decoder::value (packstream::MAX_DEPTH)"
	@echo "    bolt/src/json.rs Parser::value (json::MAX_DEPTH)"
	@echo "    bolt/src/values.rs Encoder::stream, param (MAX_DEPTH)"
	@echo "  Indirect-safe (bounded by upstream depth cap):"
	@echo "    bolt/src/values.rs Encoder::value_in, write_in (walk a tree json::parse capped)"
	@echo "  When adding a new recursive parser function, add it here."
	@echo ""
	@echo "=== Audit: snprintf pos-overshoot pattern (review each) ==="
	@grep -rnE 'pos \+= snprintf\([a-z_]+ \+ pos, [a-z_]+ - pos' src/ 2>/dev/null \
	    || echo "(none)"
	@echo ""
	@echo "=== Audit: %s formatted into SQL text, quoted or listed (the gate fails otherwise) ==="
	@bash scripts/check-c-sql-interpolation.sh || true

check-full: clean all installcheck isolationcheck tapcheck
	@echo "Full test suite completed"

# Security: scan container image for CVEs using Grype
# Usage: make scan [IMAGE=plexaridb:alpine-runtime]
# Install: https://github.com/anchore/grype#installation
IMAGE ?= plexaridb:alpine-runtime
scan:
	@command -v grype >/dev/null 2>&1 || { echo "ERROR: grype not found. Install: https://github.com/anchore/grype#installation"; exit 1; }
	grype $(IMAGE) --only-fixed --fail-on critical

scan-full:
	@command -v grype >/dev/null 2>&1 || { echo "ERROR: grype not found. Install: https://github.com/anchore/grype#installation"; exit 1; }
	grype $(IMAGE)

include $(PGXS)

# ============================================================================
# Logical-decoding output plugin alias: pdb_logical.so -> plexaridb.so
#
# WAL-apply, Mode 3 of mapped graph freshness (operations/freshness.md),
# asks Postgres for an output plugin named `pdb_logical`:
#
#     SELECT pg_create_logical_replication_slot('pdb_apply_<db>', 'pdb_logical')
#
# Postgres resolves an output-plugin NAME to a library FILE of that exact
# name in pkglibdir. `_PG_output_plugin_init` is compiled into plexaridb.so
# (src/engine/wal/pdb_logical_decoder.c, part of MODULE_big), so the symbol
# is present, but Postgres still needs a file called pdb_logical.so.
# Without one, the WAL-apply background worker fails at every start with:
#
#     ERROR:  could not access file "pdb_logical": No such file or directory
#
# A symlink to plexaridb.so supplies that file.  It is a symlink rather
# than a second MODULE because the decoder shares the engine's code and
# state: building it twice would ship a second copy of the whole library
# that could drift from the first.  The rule uses `ln -sf`, not `install`,
# because `install` dereferences symlinks and would copy the library;
# install-remote.sh creates the same symlink after it installs the
# tarball's files.  scripts/check-logical-plugin.sh checks the alias.
# ============================================================================
.PHONY: install-logical-plugin-alias
install-logical-plugin-alias:
	@ln -sf plexaridb.so "$(DESTDIR)$(pkglibdir)/pdb_logical.so"
	@echo "Installed pdb_logical.so -> plexaridb.so (Mode 3 output plugin)"

install: install-logical-plugin-alias

# ============================================================================
# Header-aware automatic dependency tracking.
#
# PGXS ships a GCC-aware %.o : %.c rule that emits .deps/<file>.Po, but it's
# gated by `autodepend = yes` which is hard-set to empty in Makefile.global
# and isn't trivially overridable from an extension Makefile.
#
# This Makefile does it itself: it emits per-object .d files alongside the .o,
# then -include them so subsequent builds know that e.g. cypher_exec_agg.c
# depends on cypher_plan.h.  Without this, adding a struct field doesn't
# rebuild the consumers that use that struct, and the resulting .so has
# files compiled against incompatible struct layouts — silent crashes at
# runtime when one .o reads a field at the wrong offset.
#
# We use $(*D)/.deps/$(*F).d so deps land in a hidden subdir per source
# directory, keeping the source tree tidy.  The pattern rule overrides
# both GNU Make's built-in %.o : %.c and PGXS's (when not autodepend-gated).
# ============================================================================
DEPDIR_LOCAL = .deps
%.o : %.c
	@mkdir -p $(@D)/$(DEPDIR_LOCAL)
	$(COMPILE.c) -MMD -MP -MF $(@D)/$(DEPDIR_LOCAL)/$(*F).d -o $@ $<

# Pull in any previously generated dep files.  Collect all existing .d
# files in any .deps subdir under src/.  -include (with leading -)
# silently ignores missing files (first build).
-include $(shell find src -path 'src/*/$(DEPDIR_LOCAL)/*.d' 2>/dev/null)

# An object with no record of the headers it read -- built before the
# records existed, or its record lost -- is invisible to the includes
# above: no header change rebuilds it, so a struct it shares can change
# layout under it and the link mixes the two: an object compiled against
# the smaller layout allocates too little, and code that writes the new
# field corrupts the heap.  Such an object is made out
# of date here, so it is rebuilt and gains a record.  Removing it would not
# do: PGXS declares every target .SECONDARY, and a missing secondary object
# whose source is older than the program it went into is not remade.
PDB_UNTRACKED_OBJS := $(shell for o in $(sort $(OBJS)); do \
    [ -f "$${o%.o}.d" ] || [ -f "$$(dirname $$o)/$(DEPDIR_LOCAL)/$$(basename $${o%.o}).d" ] || echo "$$o"; \
  done)
ifneq ($(strip $(PDB_UNTRACKED_OBJS)),)
$(PDB_UNTRACKED_OBJS): pdb-untracked-object
.PHONY: pdb-untracked-object
pdb-untracked-object: ;
endif

clean: clean-deps
.PHONY: clean-deps
clean-deps:
	@find src -type d -name '$(DEPDIR_LOCAL)' -exec rm -rf {} + 2>/dev/null || true