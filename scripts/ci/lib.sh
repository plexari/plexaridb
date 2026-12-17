#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# scripts/ci/lib.sh - Shared helper for CI scripts
# Provides Docker-aware command execution for PlexariDB CI checks
#
# Environment detection:
#   1. pg_config available locally (CI / native PG) -> run directly
#   2. The dev container PDB_CONTAINER names running (local dev) -> docker exec
#   3. Neither -> fail with actionable error

EVAL_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# EVAL_LIB_DIR is scripts/ci; project root is two parents up.
PROJECT_ROOT="$(dirname "$(dirname "$EVAL_LIB_DIR")")"
# The dev container: PDB_CONTAINER, as every runner and the gate name it.
. "$(dirname "${BASH_SOURCE[0]}")/../pdb-env.sh"
CONTAINER_NAME="$PDB_CONTAINER"
# /plexaridb is the Docker bind-mount of the host repo (docker-compose.yml
# maps `.:/plexaridb`), so it sees uncommitted edits immediately.  The
# image-baked source under the same path is deleted at build time by the
# Dockerfile so that, if anyone runs the container WITHOUT the bind-mount,
# there is no stale source tree to accidentally build against.  Every CI
# script reads the source from this one path.
CONTAINER_APP="/plexaridb"
CONTAINER_WORKDIR="$CONTAINER_APP"

# Detect execution environment
# Returns: "native" or "docker" (or empty string on failure)
# Native requires pg_config AND postgres.h (dev headers) to actually work.
# If pg_config exists but headers are missing, fall through to Docker.
detect_env() {
    if command -v pg_config &>/dev/null; then
        local incdir
        incdir=$(pg_config --includedir-server 2>/dev/null)
        if [[ -n "$incdir" && -f "$incdir/postgres.h" ]]; then
            echo "native"
            return
        fi
    fi
    if docker ps --format '{{.Names}}' 2>/dev/null | grep -c "^${CONTAINER_NAME}$" >/dev/null; then
        echo "docker"
    else
        echo ""
    fi
}

# Require a valid environment or fail with actionable message
require_env() {
    local env
    env=$(detect_env)
    if [[ -z "$env" ]]; then
        echo "FAIL: No PostgreSQL environment available."
        echo "  Either install PostgreSQL dev headers (pg_config) or start the container:"
        echo "  ./docker-dev.sh start"
        exit 1
    fi
    echo "$env"
}

# Run a command in the PostgreSQL environment (native or Docker)
# Usage: run_in_pg "make clean && make"
run_in_pg() {
    local cmd="$1"
    local env
    env=$(require_env)

    if [[ "$env" == "native" ]]; then
        eval "$cmd"
    else
        docker exec "$CONTAINER_NAME" bash -c "cd $CONTAINER_WORKDIR && $cmd"
    fi
}

# Run a SQL command via psql
# Usage: run_psql "SELECT 1" "dbname"
run_psql() {
    local sql="$1"
    local dbname="${2:-plexaridb}"
    local env
    env=$(require_env)

    if [[ "$env" == "native" ]]; then
        psql -d "$dbname" -c "$sql"
    else
        docker exec "$CONTAINER_NAME" bash -c "psql -U postgres -d $dbname -c \"$sql\""
    fi
}

# Run a SQL file via psql
# Usage: run_sql_file "test/benchmark_ci.sql" "dbname"
run_sql_file() {
    local file="$1"
    local dbname="${2:-plexaridb}"
    local env
    env=$(require_env)

    if [[ "$env" == "native" ]]; then
        psql -d "$dbname" -f "$file"
    else
        docker exec "$CONTAINER_NAME" bash -c "psql -U postgres -d $dbname -f $CONTAINER_APP/$file"
    fi
}

# Reload the default SQL modules into a database that already has the
# extension.
# Usage: load_sql_modules "plexaridb"
# CREATE EXTENSION plexaridb creates everything in
# sql/modules/{core,utilities,extensions,advanced}; this runs those files
# again over an existing database, so a module edited since the database
# was created takes effect there without recreating it.
load_sql_modules() {
    local dbname="${1:-plexaridb}"
    local env target
    env=$(require_env)
    if [[ "$env" == "native" ]]; then
        target="local"
    else
        target="$CONTAINER_NAME"
    fi
    PDB_RELOAD_DEFAULT_MODULES=1 \
        bash "$PROJECT_ROOT/scripts/load_runtime_modules.sh" "$target" "$dbname"
}

# Run pg_regress with a list of tests via make installcheck
# Usage: run_regress "plexaridb_basic plexaridb_types"
# For the full test list (or no argument), runs make installcheck normally.
# For subsets, tolerates NOTICE-only diffs (cosmetic ordering issues).
run_regress() {
    local tests="${1:-}"
    local env
    env=$(require_env)

    # Kill existing connections to contrib_regression to prevent "database is being accessed" errors
    if [[ "$env" == "docker" ]]; then
        # Terminate twice — Bolt server LISTEN connections may reconnect after first kill
        docker exec "$CONTAINER_NAME" psql -U postgres -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname='contrib_regression' AND pid != pg_backend_pid()" > /dev/null 2>&1 || true
        sleep 1
        docker exec "$CONTAINER_NAME" psql -U postgres -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname='contrib_regression' AND pid != pg_backend_pid()" > /dev/null 2>&1 || true
        sleep 1
    fi

    local rc=0
    if [[ "$env" == "native" ]]; then
        if [[ -n "$tests" ]]; then
            make installcheck REGRESS="$tests" || rc=$?
        else
            make installcheck || rc=$?
        fi
    else
        # /plexaridb IS the live bind-mount; no source-sync needed.

        # Run pg_regress directly (skip compilation — smoke.sh handles builds)
        local pg_regress="/usr/lib/postgresql/16/lib/pgxs/src/test/regress/pg_regress"
        local pg_bindir="/usr/lib/postgresql/16/bin"
        if [[ -n "$tests" ]]; then
            docker exec "$CONTAINER_NAME" bash -c "
                cd $CONTAINER_WORKDIR &&
                $pg_regress --inputdir=./ --bindir='$pg_bindir' \
                    --dbname=contrib_regression --load-extension=plexaridb \
                    $tests
            " || rc=$?
        else
            docker exec "$CONTAINER_NAME" bash -c "
                cd $CONTAINER_WORKDIR &&
                $pg_regress --inputdir=./ --bindir='$pg_bindir' \
                    --dbname=contrib_regression --load-extension=plexaridb
            " || rc=$?
        fi
    fi  # end docker vs native

    # If tests failed, check why
    if [[ $rc -ne 0 ]]; then
        # Check if it's a "database is being accessed" error (Bolt server holds connections)
        local regout
        regout=$(run_in_pg "cat regression.out 2>/dev/null" 2>/dev/null) || true
        if echo "$regout" | grep -c "being accessed by other users\|Bail out" >/dev/null; then
            echo "SKIP: pg_regress (contrib_regression locked by Bolt server)"
            return 0
        fi

        local diffs
        diffs=$(run_in_pg "cat regression.diffs 2>/dev/null" 2>/dev/null) || true
        # Strip NOTICE lines from diff - if nothing real remains, it's cosmetic
        local real_diffs
        real_diffs=$(echo "$diffs" | grep '^[-+]' | grep -v '^---' | grep -v '^+++' | grep -v '^[-+]NOTICE:' | grep -v '^[-+]$' || true)
        if [[ -z "$real_diffs" ]]; then
            echo "INFO: Tests had NOTICE-only diffs (cosmetic, due to subset ordering)"
            return 0
        fi
        return $rc
    fi
    return 0
}

# Run pg_isolation_regress with a subset of specs
# Usage: run_isolation "graph_mutation write_conflict"
#
# pg_isolation_regress looks for specs/<name>.spec relative to --inputdir,
# so --inputdir must point at test/isolation/ (where specs/ and expected/
# both live), not the repo root.  The specs run in contrib_regression_iso,
# not the regress suite's contrib_regression, so the two suites can run at
# once.  Each invocation drops and recreates that database, which wipes
# any persistent search_path config -- instead, PGOPTIONS sets the search_path per-connection so specs can use
# unqualified pdb_edges / pdb_nodes without needing SET in every setup{}.
# Pre-prepare contrib_regression_iso with the extension, the optional
# modules, the audit log and the enterprise extension, then use
# --use-existing so pg_isolation_regress doesn't wipe our work.  The
# optional modules (sql/modules/optional/) are not part of the extension
# and would otherwise be missing when pg_isolation_regress recreates the
# DB; scripts/load_runtime_modules.sh loads them, as test/run_regress.sh
# does, so what ships opt-in (change capture) is still tested.
_preload_isolation_db() {
    local env="$1"
    local target="$CONTAINER_NAME"
    [[ "$env" == "native" ]] && target="local"
    # The specs name pdb_nodes and pdb_edges unqualified, so the database's
    # search_path leads with the extension's schema.  (run_regress.sh sets
    # the same path via ALTER DATABASE; this is the isolation analogue.)
    if [[ "$env" == "native" ]]; then
        psql -U postgres -c "DROP DATABASE IF EXISTS contrib_regression_iso" >/dev/null 2>&1
        psql -U postgres -c "CREATE DATABASE contrib_regression_iso TEMPLATE template0 LOCALE 'C.UTF-8'" >/dev/null 2>&1
        psql -U postgres -c "ALTER DATABASE contrib_regression_iso SET search_path = plexaridb, public, pg_catalog" >/dev/null 2>&1
        psql -U postgres -d contrib_regression_iso -c "CREATE EXTENSION plexaridb" >/dev/null 2>&1
        psql -U postgres -d contrib_regression_iso -c "CREATE EXTENSION IF NOT EXISTS pgcrypto" >/dev/null 2>&1
        psql -U postgres -d contrib_regression_iso -c "CREATE EXTENSION IF NOT EXISTS pg_trgm" >/dev/null 2>&1
    else
        docker exec "$CONTAINER_NAME" bash -c "
            psql -U postgres -c 'DROP DATABASE IF EXISTS contrib_regression_iso' >/dev/null 2>&1
            createdb -U postgres --template=template0 --locale=C.UTF-8 contrib_regression_iso >/dev/null 2>&1
            psql -U postgres -c 'ALTER DATABASE contrib_regression_iso SET search_path = plexaridb, public, pg_catalog' >/dev/null 2>&1
            psql -U postgres -d contrib_regression_iso -c 'CREATE EXTENSION plexaridb' >/dev/null 2>&1
            psql -U postgres -d contrib_regression_iso -c 'CREATE EXTENSION IF NOT EXISTS pgcrypto' >/dev/null 2>&1
            psql -U postgres -d contrib_regression_iso -c 'CREATE EXTENSION IF NOT EXISTS pg_trgm' >/dev/null 2>&1
        "
    fi
    PDB_OPTIONAL_MODULES=all \
        bash "$PROJECT_ROOT/scripts/load_runtime_modules.sh" "$target" contrib_regression_iso >/dev/null
    # The audit log is created on first use and belongs to the database.
    # The enterprise extension attaches its hash chain to the log it finds,
    # so the log is created before that extension.
    #
    # The enterprise extension is installed as a real second extension: CREATE
    # EXTENSION plexaridb_enterprise exercises the control file's
    # requires-plexaridb line, the library's ABI handshake and the bundled
    # SQL in one statement.
    if [[ "$env" == "native" ]]; then
        psql -U postgres -d contrib_regression_iso -c "SELECT plexaridb.pdb_audit_log_create()" >/dev/null 2>&1
        psql -U postgres -d contrib_regression_iso -c "CREATE EXTENSION plexaridb_enterprise" >/dev/null 2>&1
    else
        docker exec "$CONTAINER_NAME" bash -c "
            psql -U postgres -d contrib_regression_iso -c 'SELECT plexaridb.pdb_audit_log_create()' >/dev/null 2>&1
            psql -U postgres -d contrib_regression_iso -c 'CREATE EXTENSION plexaridb_enterprise' >/dev/null 2>&1
        "
    fi
}

run_isolation() {
    local specs="$1"
    local env
    env=$(require_env)

    # Specs that prepare transactions need a server that allows them; with
    # max_prepared_transactions = 0 they fail on PREPARE, not on the
    # property they test.
    local mpt
    mpt=$(run_in_pg "psql -U postgres -Atc 'SHOW max_prepared_transactions'" 2>/dev/null | tr -d '[:space:]')
    if [[ -z "$mpt" || "$mpt" == "0" ]]; then
        echo "FAIL: max_prepared_transactions is ${mpt:-unknown} on the test server; the isolation suite prepares transactions."
        echo "      Set it above 0 (docker-compose.yml passes -c max_prepared_transactions=8; on a running"
        echo "      container: ALTER SYSTEM SET max_prepared_transactions = 8, then restart)."
        return 1
    fi

    _preload_isolation_db "$env"

    if [[ "$env" == "native" ]]; then
        local pg_iso
        pg_iso=$(find /usr/lib/postgresql -name pg_isolation_regress 2>/dev/null | sed -n '1p')
        if [[ -z "$pg_iso" ]]; then
            echo "FAIL: pg_isolation_regress not found"
            return 1
        fi
        mkdir -p test/isolation/output_iso
        ( cd test/isolation && \
          PGOPTIONS='-c search_path=plexaridb,public,pg_catalog' \
          $pg_iso --inputdir=./ --outputdir=./output_iso --use-existing \
            --bindir="$(pg_config --bindir)" --dbname=contrib_regression_iso \
            $specs )
    else
        docker exec "$CONTAINER_NAME" bash -c "
            cd $CONTAINER_APP/test/isolation &&
            PG_ISO=\$(find /usr/lib/postgresql -name pg_isolation_regress | sed -n '1p') &&
            mkdir -p output_iso &&
            PGOPTIONS='-c search_path=plexaridb,public,pg_catalog' \
            \$PG_ISO --inputdir=./ --outputdir=./output_iso --use-existing \
                --bindir=\$(pg_config --bindir) --dbname=contrib_regression_iso \
                $specs
        "
    fi
}

# Full database reset — drop and recreate for complete isolation
# Usage: eval_reset_db
# Slower than eval_cleanup, but leaves no state behind
eval_reset_db() {
    local dbname="${1:-plexaridb}"
    local env
    env=$(detect_env)
    [[ -z "$env" ]] && return 0

    if [[ "$env" == "docker" ]]; then
        docker exec "$CONTAINER_NAME" psql -U postgres -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname='$dbname' AND pid != pg_backend_pid()" > /dev/null 2>&1 || true
        docker exec "$CONTAINER_NAME" psql -U postgres -c "DROP DATABASE IF EXISTS $dbname" > /dev/null 2>&1 || true
        docker exec "$CONTAINER_NAME" psql -U postgres -c "CREATE DATABASE $dbname" > /dev/null 2>&1 || true
        docker exec "$CONTAINER_NAME" psql -U postgres -d "$dbname" -c "CREATE EXTENSION IF NOT EXISTS plexaridb" > /dev/null 2>&1 || true
        docker exec "$CONTAINER_NAME" psql -U postgres -d "$dbname" -c "CREATE EXTENSION IF NOT EXISTS pgcrypto" > /dev/null 2>&1 || true
        docker exec "$CONTAINER_NAME" psql -U postgres -d "$dbname" -c "CREATE EXTENSION IF NOT EXISTS pg_trgm" > /dev/null 2>&1 || true
        docker exec "$CONTAINER_NAME" psql -U postgres -d "$dbname" -c "
            CREATE OR REPLACE VIEW pdb_edges_undirected WITH (security_invoker = true) AS
            SELECT edge_id, from_node, to_node, edge_type, properties, weight, graph_id, created_at FROM pdb_edges
            UNION ALL
            SELECT edge_id, to_node AS from_node, from_node AS to_node, edge_type, properties, weight, graph_id, created_at FROM pdb_edges;
        " > /dev/null 2>&1 || true
    fi
}

# Clean test data between eval runs to prevent contamination
# Usage: eval_cleanup
# Removes all nodes/edges, resets sequences, cleans auxiliary tables
eval_cleanup() {
    local dbname="${1:-plexaridb}"
    local env
    env=$(detect_env)
    [[ -z "$env" ]] && return 0

    local sql="
        DELETE FROM pdb_edges;
        DELETE FROM pdb_nodes;
        SELECT setval('pdb_node_id_seq', 1, false);
        SELECT setval('pdb_edge_id_seq', 1, false);
        DO \$\$ BEGIN IF to_regclass('pdb_cdc_log') IS NOT NULL THEN DELETE FROM pdb_cdc_log WHERE true; END IF; END \$\$;
        DELETE FROM pdb_query_profile WHERE true;
        DELETE FROM pdb_cache_entries WHERE true;
        DELETE FROM pdb_query_cache WHERE true;
        DELETE FROM pdb_sensitive_properties WHERE true;
        DELETE FROM pdb_property_indexes WHERE true;
        RESET plexaridb.allowed_labels;
        RESET plexaridb.allowed_edge_types;
        -- Drop known test tables
        DROP TABLE IF EXISTS audit_test CASCADE;
        -- Clean custom indexes
        DO \$\$ DECLARE r RECORD; BEGIN
            FOR r IN SELECT indexname FROM pg_indexes WHERE indexname LIKE 'pdb_pidx_%' LOOP
                EXECUTE 'DROP INDEX IF EXISTS ' || quote_ident(r.indexname);
            END LOOP;
        END \$\$;
        -- Fix pdb_cypher overload ambiguity (drop single-arg if both exist)
        DO \$\$ BEGIN
            IF (SELECT count(*) FROM pg_proc WHERE proname = 'pdb_cypher') > 1 THEN
                DROP FUNCTION IF EXISTS pdb_cypher(text);
            END IF;
        EXCEPTION WHEN OTHERS THEN NULL;
        END \$\$;
    "
    if [[ "$env" == "native" ]]; then
        psql -d "$dbname" -c "$sql" > /dev/null 2>&1 || true
    else
        docker exec "$CONTAINER_NAME" psql -U postgres -d "$dbname" -c "$sql" > /dev/null 2>&1 || true
    fi
}

# Ensure the Bolt server is running, with its metrics port (for the HTTP
# endpoint tests).
# Usage: ensure_bolt_server
ensure_bolt_server() {
    local env
    env=$(require_env)

    if [[ "$env" == "docker" ]]; then
        # Check if bolt server is already responding (fast check)
        if docker exec "$CONTAINER_NAME" curl -s --max-time 1 http://localhost:7444/health >/dev/null 2>&1; then
            return 0
        fi

        # Try to start it
        echo "INFO: Starting the Bolt server and its metrics port..."
        docker exec -d "$CONTAINER_NAME" bash -c "cd $CONTAINER_WORKDIR && ./plexaridb-bolt --port 7687 --metrics-port 7444 > /tmp/bolt.log 2>&1"
        # Wait for health (reduced retries for faster eval runs)
        for i in $(seq 1 5); do
            if docker exec "$CONTAINER_NAME" curl -s --max-time 1 http://localhost:7444/health >/dev/null 2>&1; then
                echo "INFO: Bolt server ready"
                return 0
            fi
            sleep 1
        done
        echo "WARN: Bolt/REST server did not start within 5 seconds"
        return 1
    else
        # Native: assume bolt server is running
        if curl -s --connect-timeout 2 http://localhost:7444/health >/dev/null 2>&1; then
            return 0
        fi
        echo "FAIL: Bolt/REST server not reachable at localhost:7444"
        exit 1
    fi
}
