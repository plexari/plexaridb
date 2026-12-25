#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# PlexariDB's development helper: starts and drives the dev container,
# builds and installs the extension in it, and runs the pre-PR gate
# (`./docker-dev.sh check`).  `./docker-dev.sh help` lists the commands.

set -e

# The dev container (and its ports) every command, the gate and every
# runner it starts use: PDB_CONTAINER, else this worktree's compose
# override, else the default (scripts/pdb-env.sh).  It is exported, so the
# test runners read the same container.
. "$(dirname "${BASH_SOURCE[0]}")/scripts/pdb-env.sh"
# The service key in docker-compose.yml, for compose commands.  Compose
# resolves it to the container its files name (a lane's gitignored override
# names the lane's own); it is not a container name.
PDB_COMPOSE_SERVICE="plexaridb-dev"
# This script, by its full path: the gate starts each step after the build
# as a process of its own running it (__gate-step).
GATE_SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
PURPLE='\033[0;35m'
NC='\033[0m' # No Color

print_header() {
    echo -e "${PURPLE}🐳 PlexariDB Docker Development Environment${NC}"
    echo -e "${PURPLE}==============================================${NC}"
}

print_status() {
    echo -e "${BLUE}[INFO]${NC} $1"
}

print_success() {
    echo -e "${GREEN}[SUCCESS]${NC} $1"
}

print_warning() {
    echo -e "${YELLOW}[WARNING]${NC} $1"
}

print_error() {
    echo -e "${RED}[ERROR]${NC} $1"
}

# Execute command in container
execute_in_container() {
    local cmd="$1"
    docker exec "$PDB_CONTAINER" bash -c "cd /plexaridb && $cmd"
}

# Execute SQL query
execute_query() {
    local query="$1"
    docker exec -it "$PDB_CONTAINER" gosu postgres psql -d plexaridb -c "$query"
}

# Execute SQL query from file
execute_query_from_file() {
    local file="$1"
    docker exec -i "$PDB_CONTAINER" gosu postgres psql -d plexaridb -f "/plexaridb/$file"
}

# Check if PlexariDB containers are running
is_running() {
    if docker ps --format "{{.Names}}" | grep -qx "$PDB_CONTAINER"; then
        return 0  # Container is running
    else
        return 1  # Container is not running
    fi
}

# Detect docker compose command
DOCKER_COMPOSE_CMD=""
detect_docker_compose() {
    # Try legacy docker-compose first
    if command -v docker-compose &> /dev/null; then
        DOCKER_COMPOSE_CMD="docker-compose"
        return 0
    # Try modern docker compose plugin
    elif docker compose version &> /dev/null 2>&1; then
        DOCKER_COMPOSE_CMD="docker compose"
        return 0
    # Also try just checking if docker compose command exists
    elif docker compose --help &> /dev/null 2>&1; then
        DOCKER_COMPOSE_CMD="docker compose"
        return 0
    else
        return 1
    fi
}

# Check if Docker is installed
check_docker() {
    if ! command -v docker &> /dev/null; then
        print_error "Docker is not installed!"
        echo "Please install Docker: https://docs.docker.com/get-docker/"
        exit 1
    fi
    
    if ! detect_docker_compose; then
        print_error "Docker Compose is not available!"
        echo "Please install Docker Compose:"
        echo "  • Legacy: https://docs.docker.com/compose/install/"
        echo "  • Modern: 'docker compose' plugin (comes with Docker Desktop)"
        echo "  • Check: 'docker compose version' or 'docker-compose version'"
        exit 1
    fi
    
    print_success "Docker environment available (using $DOCKER_COMPOSE_CMD)"
}

# CREATE EXTENSION IF NOT EXISTS <extension> in <database>, tried again
# when it fails.  On a fresh volume the container's own start-up creates
# the extension too (scripts/init_database.sh), and IF NOT EXISTS does not
# make two sessions take turns: the one that loses fails on a unique index
# while the extension is being installed by the other.  A second try then
# finds it installed and does nothing.  An error that is still there after
# the last try is printed.
ensure_extension() {
    local db="$1" ext="$2" try err
    for try in 1 2 3 4 5; do
        if err=$(docker exec "$PDB_CONTAINER" gosu postgres psql -d "$db" -v ON_ERROR_STOP=1 -q \
                     -c "CREATE EXTENSION IF NOT EXISTS $ext" 2>&1); then
            return 0
        fi
        sleep 1
    done
    printf '%s\n' "$err" >&2
    return 1
}

# Start development environment
start_dev() {
    print_status "Starting PlexariDB development environment..."
    $DOCKER_COMPOSE_CMD up -d "$PDB_COMPOSE_SERVICE"
    
    print_status "Waiting for PostgreSQL to be ready..."
    # The development image has no HEALTHCHECK (only the production/alpine
    # stages do), so poll pg_isready directly instead of waiting on a
    # container health status that never becomes "healthy". Bounded so a
    # boot failure surfaces instead of looping forever.
    local waited=0
    until docker exec "$PDB_CONTAINER" pg_isready -U postgres -q 2>/dev/null; do
        echo -n "."
        sleep 1
        waited=$((waited + 1))
        if [ "$waited" -ge 60 ]; then
            echo ""
            print_error "PostgreSQL did not become ready within 60s. Recent logs:"
            docker logs --tail 20 "$PDB_CONTAINER" 2>&1
            return 1
        fi
    done
    echo ""

    # A fresh volume's initdb creates plexaridb (POSTGRES_DB) and the compose
    # command creates the extension; a volume made before that has neither.
    # Create both idempotently; safe to re-run on an existing volume.
    print_status "Ensuring plexaridb database and extensions exist..."
    docker exec "$PDB_CONTAINER" bash -c "
        gosu postgres psql -tAc \"SELECT 1 FROM pg_database WHERE datname = 'plexaridb'\" | grep -q 1 \
            || gosu postgres createdb plexaridb
    " || { print_error "Failed to create the plexaridb database"; return 1; }
    ensure_extension plexaridb plexaridb \
        || { print_error "Failed to create the plexaridb extension"; return 1; }
    # The enterprise extension only when asked, and only where it was built
    # (the public tree carries the core only): PDB_ENTERPRISE=1.
    if [ "${PDB_ENTERPRISE:-0}" = "1" ]; then
        ensure_extension plexaridb plexaridb_enterprise \
            || { print_error "PDB_ENTERPRISE=1: plexaridb_enterprise did not install"; return 1; }
    fi

    print_success "Development environment is ready!"
    echo ""
    echo "🎯 Quick start commands:"
    echo "  ./docker-dev.sh connect     # Connect to PostgreSQL"
    echo "  ./docker-dev.sh shell       # Shell into development container"
    echo "  ./docker-dev.sh build       # Rebuild extension"
    echo "  ./docker-dev.sh check       # Pre-PR gate (regress + isolation + TAP)"
    echo "  ./docker-dev.sh logs        # View logs"
    echo ""
    echo "📊 Management interfaces:"
    pdb_env_ports
    echo "  PostgreSQL: localhost:$PDB_PORT (user: postgres, password: postgres)"
    echo "  pgAdmin: http://localhost:8080 (dev@plexari.com / plexaridb)"
    echo ""
}

# Connect to PostgreSQL
connect_db() {
    print_status "Connecting to PlexariDB database..."
    docker exec -it "$PDB_CONTAINER" gosu postgres psql -d plexaridb
}

# Shell into development container
dev_shell() {
    print_status "Opening development shell..."
    docker exec -it "$PDB_CONTAINER" bash
}

# Rebuild extension
rebuild() {
    print_status "Rebuilding PlexariDB extension..."
    local reload_sql
    reload_sql=$(extension_reload_sql)
    docker exec -it "$PDB_CONTAINER" bash -c "
        cd /plexaridb && 
        make clean && 
        make DEBUG=1 && 
        make install &&
        # Create database if it doesn't exist
        gosu postgres psql -c \"SELECT 1 FROM pg_database WHERE datname = 'plexaridb'\" | grep -q 1 || gosu postgres createdb plexaridb &&
        # Restart PostgreSQL to fully reload the C shared library
        echo 'Restarting PostgreSQL...' &&
        gosu postgres pg_ctl restart -D /var/lib/postgresql/data -l /var/lib/postgresql/data/logfile &&
        echo 'PostgreSQL restarted successfully' &&
        sleep 3 &&
        gosu postgres psql -d plexaridb -c '$reload_sql' &&
        gosu postgres psql -c 'ALTER DATABASE plexaridb SET search_path = plexaridb, public, pg_catalog;'
    "
    print_success "Extension rebuilt and reloaded!"
}

# Rebuild extension with full container restart
rebuild_with_restart() {
    print_status "Rebuilding PlexariDB extension with container restart..."
    
    # Ensure docker compose command is detected
    if ! detect_docker_compose; then
        print_error "Docker Compose is not available!"
        return 1
    fi
    
    # Check if container is running
    if ! is_running; then
        print_error "PlexariDB containers are not running. Use '$0 start' first."
        return 1
    fi
    
    # Build the extension first
    docker exec -it "$PDB_CONTAINER" bash -c "
        cd /plexaridb && 
        make clean && 
        make DEBUG=1 && 
        make install
    "
    
    if [ $? -ne 0 ]; then
        print_error "Build failed!"
        return 1
    fi
    
    # Restart the entire container
    print_status "Restarting container to reload extension..."
    $DOCKER_COMPOSE_CMD restart "$PDB_COMPOSE_SERVICE"
    
    # Wait for container to be ready
    print_status "Waiting for PostgreSQL to be ready..."
    sleep 5
    
    # Wait for health check
    while [ "$(docker inspect --format='{{.State.Health.Status}}' "$PDB_CONTAINER" 2>/dev/null)" != "healthy" ]; do
        echo -n "."
        sleep 2
    done
    echo ""
    
    # The serving database keeps its data: the restart loads the new
    # library under the extension already there (never DROP EXTENSION
    # ... CASCADE, which drops the graph with it).
    execute_query "CREATE EXTENSION IF NOT EXISTS plexaridb;" > /dev/null 2>&1
    docker exec "$PDB_CONTAINER" gosu postgres psql -c \
        "ALTER DATABASE plexaridb SET search_path = plexaridb, public, pg_catalog;" > /dev/null 2>&1 || true
    
    print_success "Extension rebuilt with container restart!"
}

# Run PostgreSQL regression test suite
run_regression_tests() {
    print_status "Running PlexariDB PostgreSQL regression test suite..."

    if ! is_running; then
        print_error "PlexariDB containers are not running. Use '$0 start' first."
        return 1
    fi

    print_status "Executing pg_regress test suite..."
    echo ""

    # Delegate to the canonical runner (test/run_regress.sh). It owns the
    # correct pg_regress invocation (--inputdir=/plexaridb/test, fresh DB,
    # module preloading) and auto-discovers the test list, so this command
    # never drifts from the actual test tree. Defaults to the main schedule;
    # pass a schedule/test name through as an argument (e.g. `test all`).
    local schedule="${1:-main}"
    if ./test/run_regress.sh "$schedule"; then
        echo ""
        print_success "✅ REGRESSION TEST SUITE PASSED!"
        echo ""
    else
        echo ""
        print_error "❌ Regression tests failed"
        print_warning "Check the output above for specific failures (results/*.diff)"
        return 1
    fi
}

# Run isolation tests for concurrency
run_isolation_tests() {
    print_status "Running PlexariDB isolation tests for concurrency..."

    if ! is_running; then
        print_error "PlexariDB containers are not running. Use '$0 start' first."
        return 1
    fi

    print_status "Executing isolation test suite..."
    echo ""

    # List of isolation specs
    local SPECS="leiden_concurrent pagerank_concurrent graph_mutation traversal_concurrent write_conflict algorithm_mutation heavy_concurrent"

    # Copy spec files into the container
    docker exec "$PDB_CONTAINER" bash -c "mkdir -p /plexaridb/specs /plexaridb/expected /plexaridb/output_iso"
    for spec in $SPECS; do
        docker cp "test/isolation/specs/${spec}.spec" "$PDB_CONTAINER:/plexaridb/specs/${spec}.spec"
    done

    # Copy expected output files if they exist
    if [ -d "test/isolation/expected" ]; then
        for f in test/isolation/expected/*.out; do
            [ -f "$f" ] && docker cp "$f" "$PDB_CONTAINER:/plexaridb/expected/"
        done
    fi

    # The extension's tables (pdb_nodes, pdb_edges) live in the `plexaridb`
    # schema, not public, so the specs' setup blocks can't see them unless
    # search_path includes plexaridb. pg_isolation_regress creates a fresh DB
    # without the per-database search_path that run_regress.sh sets, so set it
    # on the connecting role instead — that applies to every connection it
    # makes, into whatever DB it creates. Idempotent.
    docker exec "$PDB_CONTAINER" psql -U postgres -qc \
        "ALTER ROLE postgres SET search_path = plexaridb, public, pg_catalog;" >/dev/null 2>&1

    # Run pg_isolation_regress against a dedicated throwaway database, NOT
    # the live `plexaridb` DB. pg_isolation_regress does DROP DATABASE +
    # CREATE DATABASE at startup; the dev container's Bolt server holds an
    # open connection to plexaridb, so dropping it fails with "database
    # is being accessed by other users". contrib_regression is the same
    # disposable DB test/run_regress.sh uses, and nothing keeps it open.
    if docker exec "$PDB_CONTAINER" bash -c "\
        /usr/lib/postgresql/16/lib/pgxs/src/test/isolation/pg_isolation_regress \
            --inputdir=/plexaridb \
            --outputdir=/plexaridb/output_iso \
            --bindir=/usr/lib/postgresql/16/bin \
            --dbname=contrib_regression \
            --load-extension=plexaridb \
            $SPECS \
        "; then
        echo ""
        print_success "ISOLATION TESTS PASSED!"
        print_success "All concurrency tests completed successfully"
        echo ""
        print_status "Tests executed:"
        echo "  - leiden_concurrent     (concurrent Leiden community detection)"
        echo "  - pagerank_concurrent   (concurrent PageRank reads)"
        echo "  - graph_mutation        (mutations during algorithm execution)"
        echo "  - traversal_concurrent  (concurrent BFS/DFS/shortest path)"
        echo "  - write_conflict        (concurrent write operations)"
        echo "  - algorithm_mutation    (algorithms during graph changes)"
        echo "  - heavy_concurrent      (PageRank + Leiden + triangles)"
        echo ""
    else
        echo ""
        print_error "Isolation tests failed"
        print_warning "Check the output above for specific failures"

        # Show diffs on failure
        if docker exec "$PDB_CONTAINER" test -f /plexaridb/output_iso/regression.diffs 2>/dev/null; then
            print_status "Showing test differences:"
            docker exec "$PDB_CONTAINER" cat /plexaridb/output_iso/regression.diffs
        fi

        return 1
    fi
}

# Run memory safety tests with AddressSanitizer
run_asan_tests() {
    print_status "Running PlexariDB memory safety tests with AddressSanitizer..."

    if ! is_running; then
        print_error "PlexariDB containers are not running. Use '$0 start' first."
        return 1
    fi

    print_status "Building with AddressSanitizer and running tests..."
    echo ""

    # Run the ASAN tests via make check-asan
    if execute_in_container "make check-asan"; then
        echo ""
        print_success "✅ MEMORY SAFETY TESTS PASSED!"
        print_success "No memory leaks or safety issues detected"
        echo ""
    else
        echo ""
        print_error "❌ Memory safety tests failed"
        print_warning "Check the output above for memory leaks or safety violations"
        return 1
    fi
}

# The pre-PR local gate: the checks a contributor should pass before
# opening a pull request.  It covers more than the CI workflows do.  For
# the inner loop use `test-main`; the targeted suites (test-tck,
# test-pg-all, sanitizers, fuzz) are for when you touch their area -- see
# CONTRIBUTING.md.
#
# Before the build, one after another: the static rules (scope predicates
# written only through pdb_scope_clause and the pdb_*_in_graph* helpers,
# system entity keys only through the PDB_KEY_SYS_* macros, the index
# manifest, the README's suite counts against the files, and the rest
# named in run_full_check).  Then the
# build, which installs the library and restarts the server.  After it,
# side by side, the steps in GATE_POST_STEPS and the lists below it: the
# full regression suite, every isolation spec, the TAP suite, the security
# audit (advisory), the instrument-liveness check
# (scripts/ci/verify-instruments.sh: a suite that silently stopped running
# still reports green), the TCK, the fast-path differential, the Bolt and
# health/metrics suites, and the docs checks.
# The gate runs every rule (scripts/check-*.sh).  Most it names in its
# steps, through run_check; run_every_other_check runs the rest, so a new
# rule runs in the gate without a line here.  A rule the gate
# does not run is listed in GATE_EXEMPT_CHECKS with the reason.
GATE_EXEMPT_CHECKS=(
    "bench-schema-drift:reads the bench container, which a gate run does not touch; run it against the bench after a bench refresh"
)

# Every script in scripts/ci/ is run by the gate (a step here, or a rule or
# a script the gate runs invokes it) or is listed here with the reason it
# is not; scripts/check-ci-in-gate.sh holds it, so a script of checks the
# gate leaves out fails the gate instead of failing on main unseen.
GATE_EXEMPT_CI_SCRIPTS=(
    "benchmark:times queries against thresholds, which needs a quiet host; run it by hand"
    "build-matrix:five cold builds and the main schedule per PostgreSQL version, about 20 minutes; run it when the build or portability changes"
    "build:a cold build from a clean tree; the gate builds the tree, and build-matrix builds it cold"
    "cppcheck-determinism:runs lint's cppcheck twenty times, quiet or under load, about 15 to 75 minutes; run it when CPPCHECK_FLAGS changes"
    "crash_safety:runs each Cypher pattern in a process of its own; run it by hand, or through crash_safety_full"
    "crash_safety_full:every pdb_* function and Cypher pattern in a process of its own, a long run; run it by hand"
    "differential:needs a Neo4j server with APOC, which the gate does not start"
    "fuzz_cypher:random queries, so no two runs agree; run it by hand"
    "gate-modes:compares a parallel and a serial gate run's verdicts; run it after both"
    "lib:helpers the CI scripts source; holds no checks"
    "library-id:prints the installed library's hash inside a server's container for test/run_regress.sh's template stamp and the loader check; holds no checks"
    "memleak_check:watches a backend's memory over many calls, a long run; run it by hand"
    "pre-commit-audit:prints the security playbook's checks for a staged diff; advice at commit time, not a verdict"
    "runner-parity:runs the regress and TCK runners serially and in parallel and compares them, a long run; run it when a runner changes"
    "release-install-test:installs the release tarballs on Debian and Rocky Linux, which needs them built; release-artifacts.yml runs it before it publishes"
    "run:an older entry point that runs build, lint, typecheck, test, tap and smoke; the gate runs each of those or a stronger form"
    "runtime-image-check:builds and starts the production images; run it when docker/ changes"
    "sanitizer:a build of its own under AddressSanitizer and UndefinedBehaviorSanitizer, with the main schedule; CI runs it"
    "secret-scan:reads the whole history for keys, in a container of its own; CI runs it"
    "smoke:a compile sanity check; the gate builds the tree"
    "test:the main regress schedule; the gate runs the full suite"
    "typecheck:compiles four files with strict flags; the gate's build and compile matrix compile every file"
    "upgrade-matrix:pg_upgrade from PostgreSQL 15 to 18, about 15 minutes; run it when the store format or the upgrade script changes"
)

# Run the rule scripts/check-<name>.sh.  Its exit code is its verdict; a
# rule that prints a FAIL line and still exits 0 is a broken rule, and the
# gate fails it rather than read its output as a pass.  In a gate run the
# verdict also goes to GATE_VERDICTS, one line a rule.
run_check() {
    local out rc
    out="$(mktemp)"
    bash "scripts/check-$1.sh" 2>&1 | tee "$out"
    rc=${PIPESTATUS[0]}
    if [ "$rc" -eq 0 ] && grep -qE '(^|[[:space:]:])FAIL([[:space:]:]|$)' "$out"; then
        print_error "check-$1 printed FAIL and exited 0: its exit code must say what it found"
        rc=1
    fi
    rm -f "$out"
    if [ -n "${GATE_VERDICTS:-}" ]; then
        if [ "$rc" -eq 0 ]; then echo "rule $1 pass"; else echo "rule $1 fail"; fi >> "$GATE_VERDICTS"
    fi
    return "$rc"
}

# The extension after a rebuild.  By default the database keeps its graph:
# the server restarts onto the installed library and the extension is
# created only where it is missing (SQL definitions that changed are applied
# with CREATE OR REPLACE).  PDB_RESET_EXTENSION=1 drops and re-creates it
# instead, which deletes every node and relationship in the database and the
# sibling extensions with them.
extension_reload_sql() {
    if [ "${PDB_RESET_EXTENSION:-}" = 1 ]; then
        print_warning "PDB_RESET_EXTENSION=1: dropping the extension deletes the database's graph" >&2
        echo "DROP EXTENSION IF EXISTS plexaridb CASCADE; CREATE EXTENSION plexaridb;"
    else
        echo "CREATE EXTENSION IF NOT EXISTS plexaridb;"
    fi
}

# Restart the server so it runs the library just installed: plexaridb is in
# shared_preload_libraries, so every backend runs the library the
# postmaster loaded at its last start.  PID 1 in the container ignores the
# stop signal, so PostgreSQL stops inside first; the container's entrypoint
# then starts PostgreSQL and the Bolt server afresh.
gate_restart_server() {
    docker exec -u postgres "$PDB_CONTAINER" pg_ctl stop -D /var/lib/postgresql/data -m fast >/dev/null 2>&1
    docker restart -t 5 "$PDB_CONTAINER" >/dev/null || return 1
    for _ in $(seq 1 120); do
        docker exec "$PDB_CONTAINER" pg_isready -U postgres >/dev/null 2>&1 && return 0
        sleep 1
    done
    return 1
}

# The servers of their own some steps run on: a container each, from the
# dev container's image, the same tree mounted, the dev container's
# library and share directories in place of the image's (so each holds
# the build just installed, and no extension the dev server does not
# offer), a fresh cluster on tmpfs with the dev
# server's locale and command-line settings (shared_buffers capped, as four
# run at once).  A step on a server of its own meets no other step's
# databases, sessions, delta slots or checkpoints: on one shared server a
# DROP DATABASE waits for a checkpoint that flushes every other step's
# writes, and the isolation specs and the planner-count tests read what a
# whole server shares.  GATE_OWN_SERVERS maps a step to its server's
# suffix; the steps that share one run one after the other on it
# (GATE_ALONE_ONE_AT_A_TIME).  Started after the build, removed after the
# steps, and on any exit of the gate.  Each logs with a prefix naming the
# process and the database, and its log is copied into the run's servers/
# directory before it is removed.
GATE_OWN_SERVERS="isolation:alone regress-alone:alone regress:regress tck:tck fastpath:fastpath"
GATE_DEV_CONTAINER="$PDB_CONTAINER"
gate_server_of() {
    local e
    for e in $GATE_OWN_SERVERS; do
        [ "${e%%:*}" = "$1" ] && { echo "${GATE_DEV_CONTAINER}-${e#*:}"; return; }
    done
    echo "$GATE_DEV_CONTAINER"
}
gate_server_names() {
    local e
    for e in $GATE_OWN_SERVERS; do echo "${GATE_DEV_CONTAINER}-${e#*:}"; done | sort -u
}
gate_server_start() {
    local name=$1 img repo lib share locale settings
    img=$(docker inspect -f '{{.Config.Image}}' "$GATE_DEV_CONTAINER") || return 1
    repo=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/plexaridb"}}{{.Source}}{{end}}{{end}}' "$GATE_DEV_CONTAINER")
    [ -n "$repo" ] || { print_error "$GATE_DEV_CONTAINER mounts no tree at /plexaridb"; return 1; }
    lib=$(docker exec "$GATE_DEV_CONTAINER" pg_config --pkglibdir) || return 1
    share=$(docker exec "$GATE_DEV_CONTAINER" pg_config --sharedir) || return 1
    locale=$(docker exec "$GATE_DEV_CONTAINER" psql -U postgres -d postgres -tAc \
            "SELECT datcollate FROM pg_database WHERE datname = 'template1'" | tr -d '[:space:]')
    settings=$(docker exec "$GATE_DEV_CONTAINER" psql -U postgres -d postgres -tAc \
            "SELECT string_agg('-c ' || name || '=' || setting, ' ' ORDER BY name)
               FROM pg_settings WHERE source = 'command line'")
    case "$settings" in *[!-A-Za-z0-9_.=,\ ]*|'')
        print_error "the dev server's command-line settings are not plain words: $settings"; return 1 ;;
    esac
    settings="$settings -c shared_buffers=4GB"
    docker rm -f -v "$name" >/dev/null 2>&1 || true
    # The library and share directories are empty mounts, filled from the
    # dev container below, and not the image's copies with the dev
    # container's files written over them: copying adds and replaces files
    # and removes none, so a file the image holds and the dev container
    # does not (an extension built into the image and since removed there)
    # would stay, and a step on this server would be offered an extension
    # the dev server does not have.  The library mount allows execution,
    # which a tmpfs mount does not by default and loading a library needs.
    docker run -d --name "$name" --network none --shm-size 4g \
        --tmpfs /var/lib/postgresql/data:rw,size=32g \
        --tmpfs "$lib:rw,exec,size=2g" --tmpfs "$share:rw,size=1g" \
        -v "$repo:/plexaridb" --entrypoint sleep "$img" infinity >/dev/null || return 1
    docker exec "$GATE_DEV_CONTAINER" tar -C / -cf - "${lib#/}" "${share#/}" |
        docker exec -i "$name" tar -C / -xf - || return 1
    if [ "$(docker exec "$GATE_DEV_CONTAINER" ls "$lib" "$share/extension")" != \
         "$(docker exec "$name" ls "$lib" "$share/extension")" ]; then
        print_error "$name does not hold the libraries and extensions $GATE_DEV_CONTAINER holds"
        return 1
    fi
    docker exec "$name" chown postgres:postgres /var/lib/postgresql/data || return 1
    docker exec -u postgres "$name" bash -c "
        initdb -D /var/lib/postgresql/data -U postgres --auth=trust --locale='$locale' \
            > /tmp/initdb.log 2>&1 &&
        echo \"log_line_prefix = '%m [%p] %d '\" >> /var/lib/postgresql/data/postgresql.conf &&
        pg_ctl -D /var/lib/postgresql/data -l /tmp/postgres.log -w -t 120 -o '$settings' start \
            > /dev/null &&
        createdb -U postgres plexaridb" || {
        docker exec "$name" sh -c 'cat /tmp/initdb.log /tmp/postgres.log' 2>&1 | tail -20
        return 1
    }
}
# Every server of its own, started side by side.
gate_servers_start() {
    local name rc=0 d
    d=$(mktemp -d)
    for name in $(gate_server_names); do
        ( gate_server_start "$name" > "$d/$name.log" 2>&1; echo $? > "$d/$name.rc" ) &
    done
    wait
    for name in $(gate_server_names); do
        if [ "$(cat "$d/$name.rc")" != 0 ]; then
            print_error "$name did not start:"; cat "$d/$name.log"; rc=1
        fi
    done
    rm -rf "$d"
    [ "$rc" = 0 ] && print_status "Started $(gate_server_names | tr '\n' ' ')for the steps that run on a server of their own"
    return $rc
}
gate_servers_stop() {
    local name
    for name in $(gate_server_names); do
        # The server's log goes with the container, and a failing step's
        # cause may only be in it: keep a copy in the run's directory.
        if [ -n "${GATE_SERVER_LOG_DIR:-}" ] && [ ! -s "$GATE_SERVER_LOG_DIR/$name.log" ]; then
            docker exec "$name" cat /tmp/postgres.log > "$GATE_SERVER_LOG_DIR/$name.log" 2>/dev/null ||
                rm -f "$GATE_SERVER_LOG_DIR/$name.log"
        fi
        docker rm -f -v "$name" >/dev/null 2>&1 || true
    done
}

# Whether the restarted container's Bolt server answers on its metrics port.
# The entrypoint starts it with the options the container was created with:
# a container made from an older docker-compose.yml can pass one the binary
# no longer has, and the server exits at once -- the Bolt suite and the
# health/metrics suite then fail without saying why.
gate_metrics_port_serves() {
    for _ in $(seq 1 20); do
        [ "$(docker exec "$PDB_CONTAINER" curl -s -o /dev/null -w '%{http_code}' \
                localhost:8080/health 2>/dev/null)" = 200 ] && return 0
        sleep 1
    done
    return 1
}

# Whether the running postmaster maps the plexaridb.so make install wrote:
# install writes a new file, so a mapping of the one before shows
# "(deleted)" and another inode.
gate_loaded_library_is_installed() {
    docker exec "$PDB_CONTAINER" bash -c '
        pid=$(head -1 /var/lib/postgresql/data/postmaster.pid 2>/dev/null) || exit 1
        lib=$(pg_config --pkglibdir)/plexaridb.so
        m=$(grep -F "/plexaridb.so" /proc/$pid/maps | head -1)
        [ -n "$m" ] || exit 1
        case "$m" in *"(deleted)"*) exit 1 ;; esac
        [ "$(stat -c %i "$lib")" = "$(echo "$m" | awk "{print \$5}")" ]'
}

# The rules the gate runs by name, read from its own steps.  The
# documentation gate (GATE_DOCS_RUN, set by check --docs) runs only the
# steps in GATE_DOCS_STEPS after the build, so there a rule named only by
# a step it leaves out is not run by name, and run_every_other_check
# takes it.
gate_named_checks() {
    local -a posts=()
    local id
    if [ -n "${GATE_DOCS_RUN:-}" ]; then
        for id in $GATE_DOCS_STEPS; do posts+=("gate_post_$id"); done
    else
        posts=($(compgen -A function gate_post_))
    fi
    declare -f run_full_check "${posts[@]}" |
        grep -o 'run_check [a-z0-9-]*' | awk '{print $2}' | sort -u
}

# Run every scripts/check-*.sh the gate does not name and does not exempt,
# GATE_RULE_JOBS at a time (default 8), each once; each rule's output
# prints whole, in the directory's order.  An exemption naming a script
# that does not exist fails.
run_every_other_check() {
    local f name entry reason rc=0 ran=0 d
    local named
    local -a todo=()
    local -A exempt=()

    named=" $(gate_named_checks | tr '\n' ' ') "
    for entry in "${GATE_EXEMPT_CHECKS[@]}"; do
        name="${entry%%:*}"
        reason="${entry#*:}"
        if [ ! -f "scripts/check-$name.sh" ]; then
            print_error "GATE_EXEMPT_CHECKS names check-$name, which does not exist"
            rc=1
        fi
        exempt[$name]="$reason"
    done
    for f in scripts/check-*.sh; do
        name="${f#scripts/check-}"
        name="${name%.sh}"
        case "$named" in *" $name "*) continue ;; esac
        if [ -n "${exempt[$name]:-}" ]; then
            print_status "  not run: check-$name -- ${exempt[$name]}"
            continue
        fi
        todo+=("$name")
    done
    d=$(mktemp -d)
    # check-rule-teeth.sh stops by itself before this step's limit does.
    local GATE_RULES_STARTED
    GATE_RULES_STARTED=$(date +%s)
    export GATE_RULES_STARTED
    # Set by hand, it would leave the other rules' mutations out.
    unset RULE_TEETH_ONLY
    for name in "${todo[@]}"; do
        while [ "$(jobs -rp | wc -l)" -ge "${GATE_RULE_JOBS:-8}" ]; do wait -n || true; done
        ( run_check "$name" > "$d/$name.log" 2>&1; echo $? > "$d/$name.rc" ) &
    done
    wait
    for name in "${todo[@]}"; do
        print_status "  check-$name"
        cat "$d/$name.log"
        if [ "$(cat "$d/$name.rc" 2>/dev/null)" = 0 ]; then
            ran=$((ran + 1))
        else
            print_error "check-$name failed"
            rc=1
        fi
    done
    rm -rf "$d"
    print_status "  $ran rule(s) run here; $(echo "$named" | wc -w) run by name in the steps"
    return $rc
}

# The gate's steps and the wall time each took: every step starts with
# gate_step "<label>", which closes the one before; gate_times prints them
# all at the end, so a slow step shows where the gate's time goes.
GATE_STEP_LABEL=""
GATE_STEP_STARTED=0
GATE_STEP_TIMES=()
gate_step_close() {
    local took
    [ -n "$GATE_STEP_LABEL" ] || return 0
    took=$((SECONDS - GATE_STEP_STARTED))
    GATE_STEP_TIMES+=("$(printf '%6ds  %s' "$took" "$GATE_STEP_LABEL")")
    print_status "  (${took}s)"
    GATE_STEP_LABEL=""
}
gate_step() {
    gate_step_close
    GATE_STEP_LABEL="$1"
    GATE_STEP_STARTED=$SECONDS
    print_status "$1"
}
gate_times() {
    local line total=0
    gate_step_close
    print_status "Wall time by step:"
    for line in "${GATE_STEP_TIMES[@]}"; do
        echo "  $line"
        total=$((total + ${line%%s *}))
    done
    echo "  $(printf '%6ds' "$total")  the steps' times added"
    echo "  $(printf '%6ds' "$((SECONDS - GATE_STARTED))")  the gate's own wall time"
}

# ---------------------------------------------------------------------------
# The steps after the build.  Each is a function, gate_post_<id>, that
# prints its own output and returns its verdict; none restarts the server
# or writes the tree, and each works in databases of its own, so the gate
# runs them side by side (gate_run_steps).  GATE_POST_STEPS lists
# them in the order their logs print:
#   <id>;<wall limit, s>;<its databases, a regex>;<container programs>;<label>
# The wall limit is about three times the step's time alone, and never under
# five minutes: past it the step fails, its databases' statements go into
# its log, their backends end, and the container programs named (pkill -x)
# stop, so a hang fails the gate instead of holding it.
GATE_POST_STEPS=(
    "compile-matrix;300;;;[15b] Every supported PostgreSQL version compiles the tree"
    "fuzz;300;;;[15c] Cypher lexer, parser and packed-parameter fuzz"
    "bench-parity;300;;;[16] Bench two-box endpoint parity"
    "validator;300;;;[17] Validator emptiness semantics"
    "inventory;300;^pdb_inv_check_;;[18] Extension function inventory"
    "rules;900;^pdb_[a-z]+_check_;;[18b] Every other rule (each scripts/check-*.sh the other steps do not name)"
    "regress;1200;^contrib_regression(_w[0-9]+b?|_template)?\$;pg_regress;[19] Regression suite (full; the tests that count planner runs at [34])"
    "audit;300;;;[22] Security audit (advisory -- review the output)"
    "spi-clobber;300;;;[23] SPI result-clobber check (static, return-aware)"
    "instruments;300;;;[24] Instrument liveness (are our verifiers verifying?)"
    "tck;1200;^tck_;;[25] openCypher TCK against tck/baseline_pass.txt (when src/query/ changed)"
    "fastpath;1000;^(fastpath_diff_|td_topo_|td_copy_);;[26] Fast-path differential (test/fastpath, the gate's seeds)"
    "drivers;900;;;[27] Bolt and health/metrics suites (drivers/python/tests, test/test_rest_api.py)"
    "bench-harness;300;^ldbc_loader_check\$;;[28] Bench harness, LDBC loader and Bolt smoke tests"
    "readme;300;^readme_check_;;[29] README examples (test/readme/check_readme.py)"
    "demos;300;^(acl_snapshot_demo|stitched_vs_snapshot_demo)\$;;[30] Snapshot demos (examples/*.sh)"
    "docs-examples;300;^docs_ex_;;[31] Docs site examples (test/docs/check_examples.py)"
    "docs-build;300;;;[32] Docs site build (scripts/ci/docs.sh)"
)
# The longest steps start first, so no long one starts last.
GATE_POST_START_ORDER="fastpath tck regress rules drivers"
# Beside the steps above, on a server of their own (GATE_OWN_SERVERS).
# The isolation specs read what a whole server shares: MERGE's record of
# recent creators, kept for every database in a table of fixed size, where
# another database's creations displace an entry and a MERGE under
# REPEATABLE READ refuses for safety; and the oldest snapshot any database
# holds, which decides what a store fold may drop.  The regress tests that
# count planner runs count the planning a role change in any database
# causes.  On the dev server beside the other steps they fail by chance; on
# a server of their own nothing else is there.  They run one after the
# other on it (GATE_ALONE_ONE_AT_A_TIME).
GATE_ALONE_SERVER_STEPS=(
    "isolation;900;^contrib_regression_iso\$;pg_isolation_regress;[33] Isolation suite (all concurrency specs; on a server of its own)"
    "regress-alone;600;^contrib_regression\$;pg_regress;[34] Regression tests that count planner runs (on a server of their own)"
)
GATE_ALONE_SERVER_IDS="isolation regress-alone"
GATE_ALONE_ONE_AT_A_TIME="isolation regress-alone"
# The TAP suite's clusters are its own, but its files time a server's
# background work, and beside every other step (a load average twice the
# cores) they fail by chance.  So it starts once the steps that load the
# host most are done (GATE_STEP_AFTER), beside the rest.
GATE_LAST_STEPS=(
    "tap;900;;prove;[35] TAP suite (server lifecycle; clusters of its own, after the steps that load the host most)"
)
# <id>:<ids it starts after>, each list comma-separated.  The docs build
# regenerates the reference pages in place (each page removed and written
# again) and the docs examples read every page: one after the other.
GATE_STEP_AFTER="tap:fastpath,tck,rules,compile-matrix,fuzz docs-examples:docs-build"
# The steps after the build that the documentation gate runs (check
# --docs): the rules, which read the prose for claims, counts and links,
# and the three steps that run the examples in the README and on the
# documentation site and build the site.
GATE_DOCS_STEPS="rules readme docs-examples docs-build"
# The delta slots the steps side by side hold at most at once on the dev
# server: the rules', the inventory's and the examples' scratch databases,
# with room to spare.  The steps on servers of their own (GATE_OWN_SERVERS)
# start each on a fresh one, with all of its slots free.
GATE_SLOTS_NEEDED=16
# The server sessions the steps side by side hold at most at once, more
# than the default 100: with too few, the Bolt suite's servers find no
# free connection.
GATE_CONNECTIONS_NEEDED=250

gate_post_compile-matrix() {
    # The dev container is one version; the README claims every one in
    # build-matrix.sh.  Compile only, against each version's headers.
    if bash scripts/ci/compile-matrix.sh; then
        print_success "The tree compiles, and loads its symbols, on every supported version"
    else
        print_error "FAIL: a supported PostgreSQL version does not compile or resolve the tree"
        return 1
    fi
}

gate_post_fuzz() {
    # The lexer, the parsers and the packed-parameter decoder read any
    # role's text and bytes: each corpus under ASan+UBSan, then a short
    # coverage-guided run held to a coverage floor (make cypher-fuzz).
    if execute_in_container "make cypher-fuzz"; then
        print_success "The lexer, the parsers and the packed decoder survive their corpora and a fuzz run"
    else
        print_error "FAIL: a fuzz target crashed, broke a promise or reached under its floor -- see above"
        return 1
    fi
}

gate_post_bench-parity() {
    if run_check bench-endpoint-parity; then
        print_success "Bench endpoint parity OK"
    else
        print_error "the two-box runbook does not work as written -- see above"
        return 1
    fi
}

gate_post_validator() {
    if run_check validator-emptiness; then
        print_success "Validator emptiness OK"
    else
        print_error "the accuracy validator can score a vacuous comparison as a match -- see above"
        return 1
    fi
}

gate_post_inventory() {
    if run_check extension-inventory; then
        print_success "Extension inventory OK"
    else
        print_error "extension function inventory changed -- see above"
        return 1
    fi
}

gate_post_rules() {
    if run_every_other_check; then
        print_success "Every rule ran: none is left to fail on main unseen"
    else
        print_error "A rule failed, or the exemption list names a script that is gone -- see above"
        return 1
    fi
}

gate_post_regress() {
    # No separate step runs the suite with the graph store on: the topology
    # is kept in the store and csr_wal_enabled defaults to on, so this suite
    # already runs with it.
    if REGRESS_ALONE=skip ./test/run_regress.sh all; then
        print_success "Regression suite passed"
    else
        print_error "Regression suite failed"
        return 1
    fi
}

gate_post_regress-alone() {
    if REGRESS_ALONE=only ./test/run_regress.sh all; then
        print_success "The tests that count planner runs passed"
    else
        print_error "A test that counts planner runs failed"
        return 1
    fi
}

gate_post_isolation() {
    if bash scripts/ci/isolation.sh; then
        print_success "Isolation suite passed"
    else
        print_error "Isolation suite failed"
        return 1
    fi
}

gate_post_tap() {
    if bash scripts/ci/tap.sh; then
        print_success "TAP suite passed"
    else
        print_error "TAP suite failed"
        return 1
    fi
}

gate_post_audit() {
    # Advisory only: audit.sh is a heuristic grep scan that always exits 0
    # and prints pattern hits for manual review (per
    # docs/security/tooling.md).  It never fails the gate -- read its
    # output after a change to parsers, SQL composition or authentication.
    bash scripts/ci/audit.sh || true
}

gate_post_spi-clobber() {
    if run_check spi-clobber; then
        print_success "SPI reads clean"
    else
        print_error "FAIL: an SPI result read is served by the wrong statement"
        return 1
    fi
}

gate_post_instruments() {
    # Instrument liveness.  Every other step is a claim that something is
    # verified; this one asks whether the verifiers are alive to make the
    # claim.  It fails the gate ONLY for locally-fixable staleness (a Bolt
    # binary older than the .so, a serving database that cannot resolve
    # pdb_cypher_bolt, an emptied count store) -- conditions under which a
    # green protocol suite is reporting on the wrong artifact.  Dead CI is
    # reported as a NOTICE and never fails: you cannot fix an org's billing
    # from here, and a gate that is red for something you cannot act on is
    # a gate people learn to ignore, which is how instruments go dark in
    # the first place.
    if bash scripts/ci/verify-instruments.sh; then
        print_success "Instruments live"
    else
        print_error "FAIL: an instrument is dead or stale -- see above"
        return 1
    fi
}

# Does this run hold the TCK step?  It does whenever the query engine
# differs from origin/main (committed or not), or GATE_TCK=always.
gate_tck_wanted() {
    [ "${GATE_TCK:-}" = always ] ||
        ! git diff --quiet origin/main -- src/query/ 2>/dev/null ||
        ! git diff --quiet -- src/query/ 2>/dev/null
}

gate_post_tck() {
    # The TCK against its committed pass list (gate_tck_wanted).
    if ! gate_tck_wanted; then
        print_status "skipped: src/query/ matches origin/main"
        return 0
    fi
    if bash scripts/ci/tck-diff.sh; then
        print_success "No TCK scenario lost"
    else
        print_error "FAIL: a TCK scenario that passed no longer does -- see above"
        return 1
    fi
}

gate_post_fastpath() {
    # Generated Cypher at the default switches against every fallback,
    # each piece in a database of its own.
    if bash scripts/ci/fastpath-diff.sh; then
        print_success "Every fast path agrees with its fallback"
    else
        print_error "FAIL: a fast path answered differently from its fallback -- see above"
        return 1
    fi
}

gate_post_drivers() {
    # The suites a driver sees: they run against the server step 15 restarted,
    # the two side by side, each one's output printed whole.
    local d brc rrc
    d=$(mktemp -d)
    (cd drivers/python && python3 -m pytest tests/ -q --no-header) > "$d/bolt.log" 2>&1 &
    python3 -m pytest test/test_rest_api.py -q --no-header > "$d/rest.log" 2>&1
    rrc=$?
    wait $!
    brc=$?
    cat "$d/bolt.log" "$d/rest.log"
    rm -rf "$d"
    if [ "$brc" -eq 0 ] && [ "$rrc" -eq 0 ]; then
        print_success "The Bolt and health/metrics suites pass"
    else
        print_error "FAIL: a Bolt or health/metrics test failed -- see above"
        return 1
    fi
}

gate_post_bench-harness() {
    # The bench harness's and the LDBC loader's contracts (the loader runs
    # a tiny load into a scratch database; BENCH_LOADER_DB=1 makes a
    # missing container a failure, not a skip), and the Bolt smoke test.
    # The contributor tools' tests.
    # Every tracked test_*.py is named here (check-gate-python-tests.sh):
    # test/test_bench_harness.py, test/bolt/test_bolt.py, test/test_tools.py.
    # Where the enterprise extension's tree is laid over this one, its
    # Python tests run too.  They are found, not named: this tree does not
    # hold them, and this script names no file the tree does not hold.
    local enterprise_tests=()
    if [ -d enterprise ]; then
        mapfile -t enterprise_tests < <(git ls-files -- enterprise | grep -E '(^|/)test_[^/]*\.py$')
    fi
    if BENCH_LOADER_DB=1 python3 -m pytest test/test_bench_harness.py -q --no-header &&
            python3 -m pytest test/bolt/test_bolt.py -q --no-header &&
            python3 -m pytest test/test_tools.py -q --no-header &&
            { [ "${#enterprise_tests[@]}" -eq 0 ] ||
              python3 -m pytest "${enterprise_tests[@]}" -q --no-header; }; then
        print_success "The bench harness, loader, Bolt smoke and tools tests pass (enterprise test files: ${#enterprise_tests[@]})"
    else
        print_error "FAIL: a bench harness, loader, Bolt smoke, tools or enterprise Python test failed -- see above"
        return 1
    fi
}

gate_post_readme() {
    # The README's "Try it" examples, in order, on a fresh database with a
    # Bolt server of its own (--fresh-volume runs them on a new compose
    # stack instead, as a visitor would; too slow for every gate).
    if python3 test/readme/check_readme.py; then
        print_success "The README's examples run and show what they print"
    else
        print_error "FAIL: a README example failed or printed something else -- see above"
        return 1
    fi
}

gate_post_demos() {
    # The two snapshot demos race a writer session against a reader, which
    # the docs examples (one session a page) cannot; each checks its claim.
    local demo ok=0 log
    for demo in examples/single_snapshot_acl_demo.sh examples/stitched_vs_snapshot_demo.sh; do
        log="$GATE_LOG_DIR/demo-$(basename "$demo" .sh).log"
        if ! bash "$demo" > "$log" 2>&1; then
            print_error "FAIL: $demo -- see $log"
            ok=1
        fi
    done
    [ "$ok" = 0 ] && print_success "Both snapshot demos hold under a concurrent writer"
    return "$ok"
}

gate_post_docs-examples() {
    # The docs site's SQL and Cypher examples, page by page in one session
    # each, on a fresh install; every result row a page shows is compared.
    if python3 test/docs/check_examples.py; then
        print_success "Every docs example runs and shows what it returns"
    else
        print_error "FAIL: a docs example failed or returned something else -- see above"
        return 1
    fi
}

gate_post_docs-build() {
    # The site builds in a pinned-Node container: generated pages current,
    # every internal link resolves, llms.txt lists every page, and npm
    # audit finds no advisory against the lockfile (needs the registry).
    local log="$GATE_LOG_DIR/docs-build-full.log"
    if bash scripts/ci/docs.sh > "$log" 2>&1; then
        print_success "The docs site builds; its links resolve, llms.txt lists every page, npm audit is clean"
    else
        tail -40 "$log"
        print_error "FAIL: the docs site build, its checks or its npm audit failed -- see above"
        return 1
    fi
}

# Whether the server has the delta slots the steps side by side need.  A
# database that has used the graph store holds a slot until it is
# dropped or the server restarts; a step that finds none fails with "delta
# slot pool exhausted", far from the cause.  So count first, and refuse
# naming the holders.
gate_slots_free() {
    local need=$1 conns_need=$2 max held conns
    conns=$(docker exec "$PDB_CONTAINER" psql -U postgres -d plexaridb -tAc \
            "SHOW max_connections" 2>/dev/null | tr -d '[:space:]')
    case "$conns" in ''|*[!0-9]*) print_error "could not read the server's max_connections"; return 1 ;; esac
    if [ "$conns" -lt "$conns_need" ]; then
        print_error "the server allows $conns connections; the steps side by side need $conns_need"
        print_error "Set PDB_MAX_CONNECTIONS=300 in .env and recreate the container"
        print_error "(docker compose up -d --force-recreate); --serial needs fewer."
        return 1
    fi
    max=$(docker exec "$PDB_CONTAINER" psql -U postgres -d plexaridb -tAc \
            "SHOW plexaridb.delta_max_dbs" 2>/dev/null | tr -d '[:space:]')
    held=$(docker exec "$PDB_CONTAINER" psql -U postgres -d plexaridb -tAc \
            "SELECT count(*) FROM plexaridb.pdb_graph_store_pool_info()" 2>/dev/null | tr -d '[:space:]')
    case "$max$held" in
        ''|*[!0-9]*) print_error "could not count the server's free delta slots"; return 1 ;;
    esac
    if [ $((max - held)) -lt "$need" ]; then
        print_error "the server has $((max - held)) free delta slot(s) of $max; the steps need $need"
        docker exec "$PDB_CONTAINER" psql -U postgres -d plexaridb -tAc \
            "SELECT '  held by ' || db_name FROM plexaridb.pdb_graph_store_pool_info() ORDER BY 1" 2>/dev/null
        print_error "Drop the scratch databases that hold them, or set PDB_DELTA_MAX_DBS=64 in .env"
        print_error "and recreate the container (docker compose up -d --force-recreate); a container"
        print_error "created before that setting keeps its pool until it is recreated.  --serial needs fewer."
        return 1
    fi
    print_status "$((max - held)) of $max delta slots free; the steps need $need"
}

# A step past its wall limit: its databases' statements into its log, their
# backends ended, the container programs it runs stopped, its own process
# group ended.
gate_step_overrun() {
    local id=$1 pid=$2 limit=$3 dbs=$4 progs=$5 log=$6 p c
    c=$(gate_server_of "$id")
    {
        echo ""
        echo "=== [$id] still running after ${limit}s: stopped ==="
        if [ -n "$dbs" ]; then
            echo "Its databases' statements (then their backends ended):"
            docker exec "$c" psql -U postgres -X -d postgres -c "
                SELECT datname, pid, state, wait_event_type, wait_event,
                       now() - query_start AS running, left(query, 300) AS query
                  FROM pg_stat_activity
                 WHERE datname ~ '$dbs' AND pid <> pg_backend_pid() ORDER BY 1, 2" 2>&1
            docker exec "$c" psql -U postgres -X -q -d postgres -tAc "
                SELECT pg_terminate_backend(pid) FROM pg_stat_activity
                 WHERE datname ~ '$dbs' AND pid <> pg_backend_pid()" >/dev/null 2>&1
        fi
        for p in ${progs//,/ }; do
            docker exec "$c" pkill -TERM -x "$p" 2>/dev/null || true
        done
    } >> "$log" 2>&1
    kill -TERM -- "-$pid" 2>/dev/null || true
    sleep 10
    kill -KILL -- "-$pid" 2>/dev/null || true
}

# Whether every step that step $1 starts after (GATE_STEP_AFTER) is done:
# reads the caller's ids and status arrays; a step not in this call is
# not waited for.
gate_step_ready() {
    local e dep i
    for e in $GATE_STEP_AFTER; do
        [ "${e%%:*}" = "$1" ] || continue
        for dep in $(echo "${e#*:}" | tr ',' ' '); do
            for i in "${!ids[@]}"; do
                [ "${ids[$i]}" = "$dep" ] && [ -z "${status[$i]:-}" ] && return 1
            done
        done
    done
    return 0
}

# Run the steps listed (each an entry of GATE_POST_STEPS' form), $1 at a
# time, the ones named in $2 first; of the ones named in $3, one at a
# time.  Each step runs in a process group of its own (setsid), its output
# in a log of its own; the logs print whole, in the listed order, as soon
# as every step before them is done, each with its wall time.  Every
# step's exit status comes from wait on its own pid.  Its verdict goes to
# GATE_VERDICTS.  Returns 1 if any step failed.
gate_run_steps() {
    local jobs=$1 order=$2 solo=$3; shift 3
    local -a ids=() limits=() dbs=() progs=() labels=() pids=() started=() status=() took=()
    local entry i n rest id next=0 printed=0 running now rc=0 queue=() q solo_running
    for entry in "$@"; do
        IFS=';' read -r id i n rest <<<"$entry"
        ids+=("$id"); limits+=("$i"); dbs+=("$n")
        progs+=("${rest%%;*}"); labels+=("${rest#*;}")
    done
    n=${#ids[@]}
    # the start order: the listed long steps first, then the rest as listed
    for id in $order; do
        for i in "${!ids[@]}"; do [ "${ids[$i]}" = "$id" ] && queue+=("$i"); done
    done
    for i in "${!ids[@]}"; do
        case " $order " in *" ${ids[$i]} "*) ;; *) queue+=("$i") ;; esac
    done
    while [ "$printed" -lt "$n" ]; do
        running=0
        solo_running=0
        for i in "${!pids[@]}"; do
            [ -z "${status[$i]:-}" ] || continue
            running=$((running + 1))
            case " $solo " in *" ${ids[$i]} "*) solo_running=1 ;; esac
        done
        # the next steps in the start order not yet started; a step listed
        # in $solo waits while another of them runs
        for q in "${queue[@]}"; do
            [ "$running" -lt "$jobs" ] || break
            [ -z "${pids[$q]:-}" ] || continue
            case " $solo " in
                *" ${ids[$q]} "*) [ "$solo_running" = 0 ] || continue; solo_running=1 ;;
            esac
            gate_step_ready "${ids[$q]}" || continue
            setsid -w bash "$GATE_SELF" __gate-step "${ids[$q]}" > "$GATE_LOG_DIR/${ids[$q]}.log" 2>&1 < /dev/null &
            pids[$q]=$!
            started[$q]=$SECONDS
            next=$((next + 1)); running=$((running + 1))
        done
        now=$SECONDS
        for i in "${!pids[@]}"; do
            [ -z "${status[$i]:-}" ] || continue
            if ! kill -0 "${pids[$i]}" 2>/dev/null; then
                if wait "${pids[$i]}"; then status[$i]=0; else status[$i]=$?; fi
                took[$i]=$((SECONDS - started[$i]))
            elif [ $((now - started[$i])) -ge "${limits[$i]}" ]; then
                gate_step_overrun "${ids[$i]}" "${pids[$i]}" "${limits[$i]}" "${dbs[$i]}" \
                    "${progs[$i]}" "$GATE_LOG_DIR/${ids[$i]}.log"
                wait "${pids[$i]}" || true
                status[$i]=124
                took[$i]=$((SECONDS - started[$i]))
            fi
        done
        while [ "$printed" -lt "$n" ] && [ -n "${status[$printed]:-}" ]; do
            i=$printed
            print_status "${labels[$i]}..."
            cat "$GATE_LOG_DIR/${ids[$i]}.log"
            case "${status[$i]}" in
                0) echo "step ${ids[$i]} pass" >> "$GATE_VERDICTS" ;;
                124) print_error "[${ids[$i]}] still running after ${limits[$i]}s: stopped, and failed"
                     echo "step ${ids[$i]} timeout" >> "$GATE_VERDICTS"; rc=1 ;;
                *) echo "step ${ids[$i]} fail" >> "$GATE_VERDICTS"; rc=1 ;;
            esac
            print_status "  (${took[$i]}s)"
            GATE_STEP_TIMES+=("$(printf '%6ds  %s' "${took[$i]}" "${labels[$i]}")")
            echo ""
            printed=$((printed + 1))
        done
        if [ $((SECONDS - GATE_SAMPLED)) -ge 5 ]; then
            gate_sample
            GATE_SAMPLED=$SECONDS
        fi
        [ "$printed" -lt "$n" ] && sleep 1
    done
    return $rc
}

# The peaks the steps reach: the server's sessions, the host's load
# average and its memory in use, sampled every few seconds.
GATE_PEAK_SESSIONS=0
GATE_PEAK_LOAD=0
GATE_PEAK_MEM_GB=0
GATE_SAMPLED=0
gate_sample() {
    local n load mem
    n=$(docker exec "$PDB_CONTAINER" psql -U postgres -d postgres -tAc \
            "SELECT count(*) FROM pg_stat_activity WHERE backend_type = 'client backend'" 2>/dev/null |
        tr -d '[:space:]')
    case "$n" in ''|*[!0-9]*) ;; *) [ "$n" -gt "$GATE_PEAK_SESSIONS" ] && GATE_PEAK_SESSIONS=$n ;; esac
    load=$(cut -d' ' -f1 /proc/loadavg 2>/dev/null)
    [ -n "$load" ] && awk -v a="$load" -v b="$GATE_PEAK_LOAD" 'BEGIN{exit !(a > b)}' && GATE_PEAK_LOAD=$load
    mem=$(awk '/^MemTotal/{t=$2} /^MemAvailable/{a=$2} END{printf "%d", (t - a) / 1048576}' /proc/meminfo 2>/dev/null)
    case "$mem" in ''|*[!0-9]*) ;; *) [ "$mem" -gt "$GATE_PEAK_MEM_GB" ] && GATE_PEAK_MEM_GB=$mem ;; esac
    return 0
}

# The notes rules left in the verdicts ("note <rule> <text>"): a check a
# rule could not run, or a count of advisory findings, which pass or fail
# alone would not show.
gate_notes() {
    local n
    n=$(grep -c '^note ' "$GATE_VERDICTS" 2>/dev/null || true)
    [ "${n:-0}" -gt 0 ] || return 0
    print_warning "Notes ($n), advisory:"
    sed -n 's/^note \([^ ]*\) /  \1: /p' "$GATE_VERDICTS"
}

# The gate runs Python suites on the host with the python3 first on PATH.
# Each package requirements-dev.txt lists must import there, or those
# suites fail at import after the build has already run; this stops the
# gate before it starts instead, naming the packages and the install
# command.  A line's "# import: name" gives the module name where it
# differs from the package's (scripts/check-gate-python-deps.sh reads the
# list the same way).  The check runs python3 as the suites do, so it finds
# what they find, packages installed with pip --user among them (isolated
# mode, -I, would skip those); it runs from / so that no file in the
# current directory can stand in for a package.
gate_python_packages() {
    local missing reqs
    reqs="$(dirname "$GATE_SELF")/requirements-dev.txt"
    missing=$(cd / && python3 - "$reqs" <<'PY'
import importlib.util, re, sys
for line in open(sys.argv[1]):
    body, _, comment = line.partition("#")
    pkg = body.strip()
    if not pkg:
        continue
    m = re.search(r"import:\s*([\w.]+)", comment)
    mod = m.group(1) if m else re.split(r"[<>=!~;\[ ]", pkg)[0].lower().replace("-", "_")
    if importlib.util.find_spec(mod) is None:
        print(pkg)
PY
    ) || { print_error "Could not read $reqs with $(command -v python3)"; return 1; }
    if [ -n "$missing" ]; then
        print_error "The gate's Python suites need packages $(command -v python3) cannot import:"
        printf '%s\n' "$missing" | sed 's/^/  /'
        echo "Install them into that interpreter's environment:"
        echo "  python3 -m pip install -r $reqs"
        return 1
    fi
}

# The gate.  The steps up to the build run one after another (they take
# under a minute, and the build restarts the server); the steps after it
# run side by side, GATE_JOBS at a time (default 6).  --serial runs them
# one at a time through the same code, so the two modes differ only in
# when a step starts.  Each run writes to a directory of its own,
# <PDB_GATE_ROOT>/<container>/<UTC time>-<mode>-<process id>/ (the root
# defaulting to /tmp/pdb_gate): its verdicts, a line a step and a line a
# rule, to verdicts.txt, each later step's output to steps/, and each
# server of its own's log to servers/.  Two gates, on two containers or on
# one, never write the same files; scripts/ci/gate-modes.sh compares two
# runs' verdicts.
#
# --docs is the documentation gate, for a change that touches prose only.
# It runs the steps up to the build and the build as the whole gate does,
# then only the steps in GATE_DOCS_STEPS, on the dev server.  It refuses
# to start unless scripts/ci/gate-scope.sh says every path that differs
# from the base (GATE_BASE, origin/main by default) is prose, so it cannot
# stand in for the whole gate on a change to code or tests.  GATE_BASE is
# read here and nowhere else in the gate.  It names the commit the change
# will merge into, for a branch that targets something other than
# origin/main; a base that already holds the change, such as HEAD, hides
# the committed part of it, so the gate prints the base it compared with.
run_full_check() {
    local mode=parallel jobs="${GATE_JOBS:-6}" need="$GATE_SLOTS_NEEDED" order
    local conns_need="$GATE_CONNECTIONS_NEEDED"
    local -a docs_steps=()
    local entry scope
    case "${1:-}" in
        --serial) mode=serial; jobs=1; need=8; conns_need=100 ;;
        --docs) mode=docs ;;
        '') ;;
        *) print_error "check takes --serial, --docs or nothing"; return 2 ;;
    esac
    if [ "$mode" = docs ]; then
        scope=$(cd "$(dirname "$GATE_SELF")" && bash scripts/ci/gate-scope.sh "${GATE_BASE:-origin/main}")
        if [ "$scope" != docs ]; then
            print_error "check --docs is for a change to prose only.  This tree differs from"
            print_error "${GATE_BASE:-origin/main} in other files, or in none (scripts/ci/gate-scope.sh):"
            print_error "run the whole gate"
            return 2
        fi
        for entry in "${GATE_POST_STEPS[@]}"; do
            case " $GATE_DOCS_STEPS " in *" ${entry%%;*} "*) docs_steps+=("$entry") ;; esac
        done
        if [ "${#docs_steps[@]}" -ne "$(echo $GATE_DOCS_STEPS | wc -w)" ]; then
            print_error "GATE_DOCS_STEPS names a step that GATE_POST_STEPS does not list"
            return 2
        fi
    fi
    case "$jobs" in ''|*[!0-9]*|0) print_error "GATE_JOBS takes a positive number"; return 2 ;; esac
    # One long run at a time on this host: the gate starts itself again under
    # the host's lock, waiting while another gate or matrix holds it.  A run
    # refused above does not wait to be told so.
    if [ -z "${PDB_HOST_LOCK_HELD:-}" ]; then
        exec bash "$(dirname "$GATE_SELF")/scripts/with-host-lock.sh" bash "$GATE_SELF" check "$@"
    fi
    GATE_STARTED=$SECONDS
    if [ "$mode" = docs ]; then
        print_status "Running the documentation gate (rules + build + README and docs examples + docs build)..."
        print_status "Every path that differs from ${GATE_BASE:-origin/main} is prose"
    else
        print_status "Running the pre-PR local gate (scope + build + regress + isolation + tap + audit), $mode..."
    fi

    if ! is_running; then
        print_error "PlexariDB containers are not running. Use '$0 start' first."
        return 1
    fi
    gate_python_packages || return 1
    # The TCK step's Python is one of its own (tck/requirements.txt): a
    # run that will reach the step asks for it now, not after the build.
    if gate_tck_wanted; then
        (cd "$(dirname "$GATE_SELF")" && bash scripts/ci/tck-diff.sh --check-python) || return 1
    fi

    GATE_RUN_DIR="${PDB_GATE_ROOT:-/tmp/pdb_gate}/$PDB_CONTAINER/$(date -u +%Y%m%dT%H%M%SZ)-$mode-$$"
    GATE_LOG_DIR="$GATE_RUN_DIR/steps"
    GATE_SERVER_LOG_DIR="$GATE_RUN_DIR/servers"
    GATE_VERDICTS="$GATE_RUN_DIR/verdicts.txt"
    mkdir -p "$GATE_LOG_DIR" "$GATE_SERVER_LOG_DIR" || return 1
    : > "$GATE_VERDICTS"
    export GATE_RUN_DIR GATE_VERDICTS GATE_LOG_DIR GATE_SERVER_LOG_DIR
    print_status "This run's output: $GATE_RUN_DIR"

    local rc=0

    gate_step "[1] Membership-predicate gate..."
    if run_check membership-predicates; then
        print_success "Membership predicates OK"
    else
        print_error "Hand-written scope predicate found — route it through pdb_scope_clause"
        return 1   # a scope predicate outside the builder is a build failure
    fi
    echo ""

    gate_step "[2] Entity-identity gate..."
    if run_check entity-identity; then
        print_success "Entity identity OK"
    else
        print_error "System entity key named outside PDB_KEY_SYS_* — use the macros"
        return 1
    fi
    echo ""

    gate_step "[4] Index-manifest gate..."
    if run_check index-manifest; then
        print_success "Index manifest OK"
    else
        print_error "index manifest drifted — see above"
        return 1
    fi
    echo ""

    gate_step "[4b3] Materialization-alloc gate..."
    if run_check materialization-alloc; then
        print_success "Rows arrays allocate through the reserve door"
    else
        print_error "plain palloc of a CypherExecRow array — see above"
        return 1
    fi
    echo ""

    gate_step "[4b4] No-baked-cap-limit gate..."
    if run_check no-baked-cap-limit; then
        print_success "No safety-cap GUC is baked into emitted SQL"
    else
        print_error "cap GUC baked as a SQL LIMIT — truncates silently, see above"
        return 1
    fi
    echo ""

    gate_step "[4b5] Store-huge-alloc gate..."
    if run_check store-huge-alloc; then
        print_success "No node-sized palloc in the store readers"
    else
        print_error "node-sized palloc in src/engine/csr/ — caps at 1 GB, dies at SF100"
        return 1
    fi
    echo ""

    gate_step "[4b6] Tuple-attr-access gate..."
    if run_check tuple-attr-access; then
        print_success "Tuple attributes are read through heap_getattr"
    else
        print_error "fastgetattr in src/ — reads page bytes for a column added after the load, see above"
        return 1
    fi
    echo ""

    gate_step "[4b7] Relaxed-gate gate (an overlay-admitting tier checks every node it reads)..."
    if run_check relaxed-gate; then
        print_success "Every overlay-admitting tier checks the nodes it reads"
    else
        print_error "a tier admits pending edge ops without the per-node touched check, see above"
        return 1
    fi
    echo ""

    gate_step "[4b8] Tally hash-drop gate (a late decline frees no table twice)..."
    if run_check agg-hash-drop; then
        print_success "Every tally frees its hash tables through agg_hash_drop()"
    else
        print_error "a bare hash_destroy() in the aggregate tiers, see above"
        return 1
    fi
    echo ""

    gate_step "[4b9] Blob-read stamp gate (a record cache never outlives its store)..."
    if run_check blob-read-stamped; then
        print_success "Every store blob read goes through gs_store_blob_read()"
    else
        print_error "a blob read that skips the record cache's stamp, see above"
        return 1
    fi
    echo ""

    gate_step "[4b10] Store-relation lookup gate (the engine reads only the extension's own tables)..."
    if run_check store-relation-lookup; then
        print_success "Every relation the engine opens by name resolves in the extension's schema"
    else
        print_error "a relation resolved through public or namespace 0, see above"
        return 1
    fi
    echo ""

    gate_step "[4b11] SPI search_path gate (pg_catalog first, no re-path of a pinned function)..."
    if run_check spi-search-path; then
        print_success "Every search_path the engine sets keeps pg_catalog first"
    else
        print_error "a search_path with public ahead of pg_catalog, or a pinned function re-pathed, see above"
        return 1
    fi
    echo ""

    gate_step "[4b12] Ticket-number gate (no work-order number in text a user reads)..."
    if run_check ticket-refs; then
        print_success "No work-order number in GUC descriptions, messages or COMMENTs"
    else
        print_error "a work-order number in text a user reads, see above"
        return 1
    fi
    echo ""

    gate_step "[4b13] Constraint enforcement gate (checks on the tables alone)..."
    if run_check constraint-enforcement; then
        print_success "Constraints are checked on the tables, for every writer"
    else
        print_error "a constraint check outside graph_constraints.c, see above"
        return 1
    fi
    echo ""

    gate_step "[4b14] Settings-defined gate (every plexaridb setting named is one the engine defines)..."
    if run_check settings-defined; then
        print_success "Every plexaridb setting the tree names is defined"
    else
        print_error "a plexaridb setting named but not defined (a placeholder any session can set), see above"
        return 1
    fi
    echo ""

    gate_step "[4b15] Store row-security gate (no store reader answers, and no store writer serves, a role its policies restrict)..."
    if run_check store-row-security; then
        print_success "Every store reader refuses under row security; every store writer is the owner's"
    else
        print_error "a store reader that does not refuse, or a store writer open to PUBLIC, see above"
        return 1
    fi
    echo ""

    gate_step "[4b16] Query log guard (the query path logs only when tracing is on)..."
    if run_check query-log-guard; then
        print_success "Every LOG message in the query path is guarded or once per event"
    else
        print_error "a LOG message the query path writes on every call, see above"
        return 1
    fi
    echo ""

    gate_step "[4b2] Worker-SPI-qualified gate..."
    if run_check worker-spi-qualified; then
        print_success "Worker SPI is schema-qualified"
    else
        print_error "background worker references pdb_* without plexaridb. — see above"
        return 1
    fi
    echo ""

    gate_step "[4b] Install-does-no-data-work gate..."
    if run_check install-no-data-work; then
        print_success "Install path does schema, not data"
    else
        print_error "top-level data-dependent DML in sql/extension/ — see above"
        return 1
    fi
    echo ""

    gate_step "[5] Doc-count gate..."
    if run_check doc-counts; then
        print_success "Doc counts OK"
    else
        print_error "README suite counts drifted from the filesystem — regenerate them"
        return 1
    fi
    if run_check bench-headline; then
        print_success "README's SF100 lead states the record's figures"
    else
        print_error "README's SF100 lead differs from bench/comparisons/ldbc_real_sf100_comparison.json"
        return 1
    fi
    if run_check fastpath-manifest; then
        print_success "Every switch is classified for the fast-path differential"
    else
        print_error "test/fastpath/switches.txt or known.txt is out of step with the source — see above"
        return 1
    fi
    echo ""

    gate_step "[6] Doc-claims gate..."
    if run_check doc-claims; then
        print_success "Doc claims OK"
    else
        print_error "shipped prose reintroduced a retired Mapped Graph claim"
        return 1
    fi
    echo ""

    gate_step "[7] Module-shadowing gate..."
    if run_check module-shadowing; then
        print_success "Module shadowing OK"
    else
        print_error "a function is defined in more than one place — a sql/modules/ copy replaces the extension's at runtime"
        return 1
    fi
    echo ""

    gate_step "[8] Transition-table CTE gate..."
    if run_check transition-table-ctes; then
        print_success "Transition-table CTEs are materialized"
    else
        print_error "a CTE over a transition table is not MATERIALIZED"
        FAILED=1
    fi

    gate_step "[9] SQL self-containment gate..."
    if run_check sql-self-contained; then
        print_success "SQL files stand alone"
    else
        print_error "a sql/extension/ file only parses after concatenation; each file must stand alone"
        return 1
    fi
    echo ""

    gate_step "[10] Test-isolation ratchet..."
    if run_check test-isolation; then
        print_success "Test isolation OK"
    else
        print_error "a shared-state habit grew, a baseline went stale, or a test is unwatched"
        return 1
    fi
    echo ""

    gate_step "[11] PG version-matrix consistency..."
    if run_check version-matrix; then
        print_success "Version matrix consistent"
    else
        print_error "the supported-version set and the tested-version set disagree"
        return 1
    fi
    echo ""

    gate_step "[12] Mode 3 output-plugin alias (every install path)..."
    if run_check logical-plugin; then
        print_success "Mode 3 plugin alias present on every install path"
    else
        print_error "an install path does not create pdb_logical.so — Mode 3 will not start"
        return 1
    fi
    echo ""

    gate_step "[13] Mapped edge-deletion scope..."
    if run_check mapped-edge-deletes; then
        print_success "no unannotated graph_id-only delete against pdb_edges"
    else
        print_error "a pdb_edges deletion can reach user-owned edges the reserved-type guard protects"
        return 1
    fi
    # The gate above is a text matcher, and a clean run cannot show that it
    # misses an evasion: it returns OK either way.  Probe it with inputs it
    # must catch.
    if bash scripts/test-check-mapped-edge-deletes.sh; then
        print_success "edge-delete gate still catches its known evasions"
    else
        print_error "the edge-delete gate stopped catching an evasion it used to catch"
        return 1
    fi
    echo ""

    gate_step "[12b] Edge-view DDL gate (pdb_edges is a view)..."
    if run_check edge-view-ddl; then
        print_success "no DDL, TRUNCATE, ANALYZE, lock or catalog probe addresses pdb_edges as a table"
    else
        print_error "a statement still treats pdb_edges as a table -- address pdb_edges_topology / pdb_edge_payload"
        return 1
    fi
    echo ""

    gate_step "[12c] Store-tier gates..."
    if run_check store-gates; then
        print_success "every default-graph store gate carries the single-graph proof"
    else
        print_error "a store-serving tier is gated on the bare default-graph comparison -- it would read another graph's edges"
        return 1
    fi
    if run_check plan-reference-walk; then
        print_success "every plan node kind is classified by the variable-reference walk"
    else
        print_error "a plan node kind is unknown to the variable-reference walk -- a variable read only there is pruned"
        return 1
    fi
    if run_check with-scope-seal; then
        print_success "every WITH seals its scope and every path applies the seal"
    else
        print_error "a WITH's scope seal can be skipped -- a name it dropped would read the slot it left"
        return 1
    fi
    if run_check pruning-liveness; then
        print_success "every pass across a WITH asks every reader of what it prunes or matches"
    else
        print_error "a pass reads a binding across a WITH without asking the WITH -- a value it projects comes back null"
        return 1
    fi
    if run_check vector-search; then
        print_success "the vector search applies the scan it replaces before the k, and declines under scope"
    else
        print_error "the vector search can skip the scan's conditions -- it would answer another label's or another tenant's nodes"
        return 1
    fi
    if run_check distinct-slots; then
        print_success "every deduplication over a WITH compares its items where they are"
    else
        print_error "a deduplication can read a projection's overwritten positions -- WITH DISTINCT would drop rows"
        return 1
    fi
    if run_check window-carry; then
        print_success "every node between a Sort and its projection carries the window values"
    else
        print_error "window values can be lost between a Sort and its projection -- row_number() would answer null"
        return 1
    fi
    if run_check subquery-scope; then
        print_success "subquery bodies keep the outer scope through their own WITH; FOREACH keeps its names"
    else
        print_error "a subquery body can lose the outer scope, or a FOREACH's names leak -- COUNT/EXISTS/COLLECT would answer uncorrelated"
        return 1
    fi
    if run_check column-names; then
        print_success "every statement answers under its own column names, cached plan or not"
    else
        print_error "a plan-cache hit can answer another statement's column names"
        return 1
    fi
    if run_check id-property; then
        print_success "{id: N} and n.id are the id property everywhere; only id() and _id are the node id"
    else
        print_error "a property named id can be read as the node id -- {id: N} would match another node"
        return 1
    fi
    if run_check store-relation-identity; then
        print_success "the graph store is served to the extension's own tables only, known by OID"
    else
        print_error "a relation that is not the extension's own can read or write the graph store"
        return 1
    fi
    if run_check drop-extension; then
        print_success "DROP EXTENSION plexaridb runs only in TAP tests against their own clusters"
    else
        print_error "a test or a CI step drops the extension where a shared database can be in use"
        return 1
    fi
    if run_check record-result; then
        print_success "every C function returning a caller-typed record refuses a list that is not its own row type"
    else
        print_error "a function builds rows of a type the caller chose"
        return 1
    fi
    if run_check merge-lock; then
        print_success "every MERGE takes its pattern's lock in the extension's own space and checks its snapshot before it creates"
    else
        print_error "a MERGE path takes its own lock, or none, or a lock in the user's advisory space"
        return 1
    fi
    echo ""

    gate_step "[14] TCK assertion helpers (both directions)..."
    if python3 tck/test_assertions.py; then
        print_success "TCK assertions discriminate"
    else
        print_error "a TCK assertion stopped being able to fail"
        return 1
    fi
    echo ""

    gate_step "[15] Build (compile + install), restart, and check the server runs it..."
    # The Bolt server is built and its own tests run too (make bolt-test):
    # the entrypoint starts /usr/local/bin/plexaridb-bolt, and the copy the
    # image holds can be older than bolt/.  The new binary is moved into
    # place, so the running one keeps its file until the restart.  The enterprise extension
    # too, where its source is (the public tree carries the core only): every
    # regression clone creates it, and one built against another ABI version
    # refuses to load (plexaridb_abi.h).
    if ! execute_in_container "make all && make install &&
            { [ ! -d enterprise ] || { make enterprise && make enterprise-install; }; } && make bolt && make bolt-test &&
            install -m 755 plexaridb-bolt /usr/local/bin/plexaridb-bolt.new &&
            mv /usr/local/bin/plexaridb-bolt.new /usr/local/bin/plexaridb-bolt"; then
        print_error "Build failed — fix this before running the rest"
        return 1   # nothing downstream is meaningful if the build is broken
    fi
    if ! gate_restart_server; then
        print_error "The server did not come back after the restart"
        return 1
    fi
    if ! gate_loaded_library_is_installed; then
        print_error "The server does not run the plexaridb.so just installed"
        return 1   # every test below would test another build
    fi
    if ! gate_metrics_port_serves; then
        print_error "The Bolt server does not answer /health on the container's metrics port (8080):"
        print_error "a container created from an older docker-compose.yml may start it with an"
        print_error "option this binary refuses -- recreate it (docker compose up -d --force-recreate)"
        return 1   # the Bolt and health/metrics suites below would test no server
    fi
    print_success "Build OK; the restarted server runs the tree's library"
    echo ""

    gate_step_close
    if ! gate_slots_free "$need" "$conns_need"; then
        return 1
    fi
    echo ""
    print_status "The steps after the build, $jobs at a time (their output prints whole, in order):"
    echo ""
    order="$GATE_ALONE_SERVER_IDS $GATE_POST_START_ORDER"
    if [ "$mode" = docs ]; then
        # The documentation gate's steps all run on the dev server, so it
        # starts no server of its own.  Each step is a process of its
        # own, which reads GATE_DOCS_RUN to know which gate it is in.
        export GATE_DOCS_RUN=1
        gate_run_steps "$jobs" "$order" "" "${docs_steps[@]}" || rc=1
    else
        if ! gate_servers_start; then
            gate_servers_stop
            return 1
        fi
        trap gate_servers_stop EXIT
        gate_run_steps "$jobs" "$order" "$GATE_ALONE_ONE_AT_A_TIME" "${GATE_POST_STEPS[@]}" "${GATE_ALONE_SERVER_STEPS[@]}" "${GATE_LAST_STEPS[@]}" || rc=1
        gate_servers_stop
    fi
    print_status "Peak while the steps ran: $GATE_PEAK_SESSIONS server sessions, load $GATE_PEAK_LOAD on $(nproc) cores, $GATE_PEAK_MEM_GB GB of memory in use"
    gate_notes
    print_status "Verdicts: $GATE_VERDICTS (compare two runs with scripts/ci/gate-modes.sh)"
    print_status "Step output: $GATE_LOG_DIR; the own servers' logs: $GATE_SERVER_LOG_DIR"

    gate_times

    if [ "$rc" -eq 0 ] && [ "$mode" = docs ]; then
        print_success "✅ DOCUMENTATION GATE PASSED — safe to open a PR for a change to prose only"
    elif [ "$rc" -eq 0 ]; then
        print_success "✅ LOCAL GATE PASSED — safe to open a PR"
        print_status "If you touched build/portability, also run: make test-pg-all"
    else
        print_error "❌ LOCAL GATE FAILED — see the per-suite output above"
    fi
    return $rc
}

# Run Smoke Test - Exercise all exported functions
run_smoke_tests() {
    print_status "Running PlexariDB smoke test (all exported functions)..."

    if ! is_running; then
        print_error "PlexariDB containers are not running. Use '$0 start' first."
        return 1
    fi

    if [ ! -f "test/smoke_test.py" ]; then
        print_error "Smoke test not found: test/smoke_test.py"
        return 1
    fi

    if python3 test/smoke_test.py; then
        echo ""
        print_success "Smoke test passed!"
    else
        echo ""
        print_error "Smoke test had failures (see output above)"
        return 1
    fi
}

# View logs
view_logs() {
    $DOCKER_COMPOSE_CMD logs -f "$PDB_COMPOSE_SERVICE"
}

# View PostgreSQL internal logs
view_postgres_logs() {
    print_status "Viewing PostgreSQL internal logs..."
    docker exec "$PDB_CONTAINER" bash -c "
        if [ -f /var/lib/postgresql/data/logfile ]; then
            tail -f /var/lib/postgresql/data/logfile
        else
            echo 'PostgreSQL logfile not found'
            echo 'Available log files:'
            find /var/lib/postgresql/data -name '*.log' -o -name 'logfile*' 2>/dev/null
        fi
    "
}

# Stop environment
stop_env() {
    print_status "Stopping development environment..."
    $DOCKER_COMPOSE_CMD down
    print_success "Environment stopped"
}

# Clean everything
clean_all() {
    print_warning "This will remove all PlexariDB containers and volumes!"
    read -p "Are you sure? (y/N): " -n 1 -r
    echo
    if [[ $REPLY =~ ^[Yy]$ ]]; then
        print_status "Cleaning up PlexariDB environment..."
        $DOCKER_COMPOSE_CMD down -v --remove-orphans
        print_success "PlexariDB environment cleaned up"
    fi
}

# Clean everything including system-wide Docker resources
clean_system() {
    print_warning "This will remove all PlexariDB containers/volumes AND clean system-wide Docker resources!"
    read -p "Are you sure? (y/N): " -n 1 -r
    echo
    if [[ $REPLY =~ ^[Yy]$ ]]; then
        print_status "Cleaning up everything..."
        $DOCKER_COMPOSE_CMD down -v --remove-orphans
        docker system prune -f
        print_success "Everything cleaned up"
    fi
}

# Development file watcher for auto-rebuild
watch_files() {
    print_status "Starting development watch mode..."
    print_status "Monitoring source files for changes..."
    print_warning "Press Ctrl+C to exit watch mode"
    
    # Function to check if source files changed
    check_and_rebuild() {
        local current_checksum
        current_checksum=$(find src/ -name "*.c" -o -name "*.h" | xargs sha256sum 2>/dev/null | sha256sum | cut -d' ' -f1)
        
        if [ ! -f .last_build_checksum ]; then
            echo "$current_checksum" > .last_build_checksum
            return
        fi
        
        local last_checksum
        last_checksum=$(cat .last_build_checksum 2>/dev/null || echo "")
        
        if [ "$current_checksum" != "$last_checksum" ]; then
            echo ""
            print_status "🔄 Source files changed! Auto-rebuilding..."
            echo ""
            
            rebuild_internal
            
            if [ $? -eq 0 ]; then
                print_success "✅ Auto-rebuild completed successfully!"
                echo ""
            else
                print_error "❌ Auto-rebuild failed!"
                echo ""
            fi
            
            echo "$current_checksum" > .last_build_checksum
        fi
    }
    
    # Watch loop
    echo ""
    while true; do
        check_and_rebuild
        sleep 2  # Check every 2 seconds
    done
}

# Internal rebuild function (no header/status)
rebuild_internal() {
    if ! is_running; then
        print_error "PlexariDB containers are not running. Use '$0 start' first."
        return 1
    fi
    
    execute_in_container "make clean && make all && make install"
    if [ $? -ne 0 ]; then
        return 1
    fi
    
    # Load the new library (plexaridb is preloaded), then the extension.
    gate_restart_server || return 1
    execute_query "$(extension_reload_sql)" > /dev/null
    docker exec "$PDB_CONTAINER" gosu postgres psql -c \
        "ALTER DATABASE plexaridb SET search_path = plexaridb, public, pg_catalog;" > /dev/null 2>&1 || true

    return 0
}

# Watch command wrapper
watch_mode() {
    print_header
    check_docker
    
    if ! is_running; then
        print_error "PlexariDB containers are not running."
        print_status "Starting containers first..."
        start_environment
    fi
    
    watch_files
}

# Show usage
usage() {
    print_header
    echo ""
    echo "Usage: $0 [COMMAND]"
    echo ""
    echo "Commands:"
    echo "  start       Start development environment"
    echo "  stop        Stop development environment"
    echo "  connect     Connect to PostgreSQL database"
    echo "  shell       Open development shell"
    echo "  build       Rebuild and reload extension (restart PostgreSQL only)"
    echo "  build-restart Rebuild with full container restart (for better logging)"
    echo "  check       Pre-PR local gate: build + full regress + all isolation + TAP + audit"
    echo "              (the steps after the build side by side, GATE_JOBS at a time; --serial: one at a time;"
    echo "              --docs: the documentation gate, for a change to prose only)"
    echo "  test-regress Run PostgreSQL regression test suite (full or by schedule)"
    echo "  test-isolation Run concurrency isolation tests"
    echo "  test-asan   Run memory safety tests with AddressSanitizer"
    echo "  test-smoke  Run smoke test for ALL exported functions (auto-generated)"
    echo "              (for the ~7s inner loop, use: make test-main)"
    echo "  logs        View container logs"
    echo "  logs-postgres View PostgreSQL internal logs (helpful for debugging)"
    echo "  clean       Clean up PlexariDB environment only"
    echo "  clean-system Clean up everything including system Docker resources"
    echo "  test-docker Test Docker/Docker Compose detection"
    echo "  docs        Start documentation dev server (localhost:4321)"
    echo "  docs-build  Build documentation site for production"
    echo "  docs-generate Regenerate API reference from plexaridb--0.1.0.sql"
    echo "  help        Show this help"
    echo ""
    echo "First time setup:"
    echo "  ./docker-dev.sh start"
    echo ""
    echo "Development commands:"
    echo "  build    - Rebuild extension (fast, restart PostgreSQL only)"
    echo "  build-restart - Rebuild with container restart (for logging visibility)"
    echo "  check    - Pre-PR local gate (build + regress + isolation + TAP + audit)"
    echo "  test-smoke - Smoke test ALL exported functions (auto-generated from SQL)"
    echo "  watch    - Watch for changes and auto-rebuild (DEV MODE)"
    echo ""
}

# Main execution
main() {
    case "${1:-help}" in
        "start")
            print_header
            check_docker
            start_dev
            ;;
        "stop")
            check_docker
            stop_env
            ;;
        "connect" | "psql")
            connect_db
            ;;
        "shell" | "bash")
            dev_shell
            ;;
        "build" | "rebuild")
            rebuild
            ;;
        "build-restart")
            check_docker
            rebuild_with_restart
            ;;
        "test-regress")
            run_regression_tests "$2"
            ;;
        "test-isolation")
            run_isolation_tests
            ;;
        "test-asan")
            run_asan_tests
            ;;
        "check")
            run_full_check "${2:-}"
            ;;
        "__gate-step")
            # one step after the build, as gate_run_steps starts it
            cd "$(dirname "${BASH_SOURCE[0]}")"
            set +e
            # the step's server: the dev server, or one of its own
            PDB_CONTAINER=$(gate_server_of "$2")
            export PDB_CONTAINER
            "gate_post_$2"
            exit $?
            ;;
    "test-smoke")
        run_smoke_tests
        ;;

        "logs")
            check_docker
            view_logs
            ;;
        "logs-postgres")
            view_postgres_logs
            ;;
        "clean")
            check_docker
            clean_all
            ;;
        "clean-system")
            check_docker
            clean_system
            ;;
        "watch")
            watch_mode
            ;;
        "test-docker")
            print_header
            print_status "Testing Docker environment..."
            check_docker
            print_success "Docker environment is working correctly!"
            print_status "Using: $DOCKER_COMPOSE_CMD"
            ;;
        "docs")
            print_header
            print_status "Starting documentation dev server..."
            cd docs && npm run dev
            ;;
        "docs-build")
            print_header
            print_status "Building documentation site..."
            cd docs && npm run build
            print_success "Documentation built to docs/dist/"
            ;;
        "docs-generate")
            print_header
            print_status "Regenerating API reference from plexaridb--0.1.0.sql..."
            node docs/scripts/generate-reference.mjs
            print_success "API reference pages regenerated!"
            ;;
        "help" | "--help" | "-h")
            usage
            ;;
        *)
            usage
            ;;
    esac
}

main "$@" 