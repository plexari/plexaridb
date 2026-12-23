#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Benchmark-kit entrypoint. Wraps the existing bench harness (bench/*.sh,
# bench/comparisons/benchmark.py) so it targets the kit's pinned containers
# instead of the dev container — the harness itself is unchanged; this
# script only sets the environment the runners and loaders already accept
# (PDB_CONTAINER / PDB_DATABASE for the docker-exec loaders,
# PLEXARIDB_* for the TCP runners).
#
# Usage:
#   ./run.sh build                  build the engine image (MARCH=x86-64-v3)
#   ./run.sh up [--neo4j]           start engine (+ Neo4j for head-to-heads)
#   ./run.sh down                   stop containers, KEEP data volumes
#   ./run.sh destroy                stop and DELETE data volumes
#   ./run.sh status                 containers, config, dataset sizes
#   ./run.sh psql [args...]         psql into the engine
#   ./run.sh probe                  fio storage probes against PGDATA's disk
#   ./run.sh load <sf>              load an LDBC dataset (e.g. sf1, sf30)
#   ./run.sh bench <scale> [runs] [vendor]   run the LDBC head-to-head
#   ./run.sh constrain <size>       clamp engine memory, e.g. 64g
#   ./run.sh unconstrain            remove the memory clamp
#
# Memory tuning is via environment (see docker-compose.yml header), e.g.:
#   PDB_SHARED_BUFFERS=64GB PDB_EFFECTIVE_CACHE=160GB ./run.sh up --neo4j

set -euo pipefail

KIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$KIT_DIR/../.." && pwd)"
COMPOSE=(docker compose -f "$KIT_DIR/docker-compose.yml")

ENGINE=plexaridb-bench
export PDB_CONTAINER="$ENGINE"

# Arch-aware build default: the compose default (x86-64-v3) is an x86
# assumption; on aarch64 hosts (Grace / DGX Spark, Graviton, Ampere)
# gcc rejects it. armv8-a matches build-release.sh's release floor.
# The Makefile already gates SIMD correctly per arch (NEON on aarch64).
if [ -z "${PDB_MARCH:-}" ] && [ "$(uname -m)" = "aarch64" ]; then
    export PDB_MARCH=armv8-a
fi

# Version-aware output-plugin allowlist. `output_plugin_libraries` is FATAL
# at startup on a server that lacks it, and the backport landed in
# 14.24 / 15.19 / 16.15 / 17.11 / 18.6 -- and the kit's image is whatever
# minor docker/Dockerfile pins by digest, or an image built before a pin
# moved. Against an older minor the compose default is fatal: a bare
# `./run.sh up` crash-loops on `FATAL: unrecognized configuration parameter`.
#
# A comment telling operators to set PDB_OUTPUT_PLUGINS by hand is not a
# mechanism -- an unset variable silently falls back to the compose
# default, the failure inherit_live_tuning below guards against for
# shared_buffers. So detect it instead: ask the image what version it is,
# and pick a default that starts.
if [ -z "${PDB_OUTPUT_PLUGINS:-}" ]; then
    # `postgres --version` prints e.g.
    #     postgres (PostgreSQL) 16.11 (Debian 16.11-1.pgdg13+1)
    # so take the first bare MAJOR.MINOR by PATTERN, not by field position:
    # $NF is the distro suffix "16.11-1.pgdg13+1)", whose minor parses as
    # "11-1" and silently fails the numeric comparison below.
    pg_ver=$(docker run --rm --entrypoint postgres \
                 plexaridb-bench:latest --version 2>/dev/null \
             | grep -oE '[0-9]+\.[0-9]+' | sed -n '1p' || true)
    pg_major=${pg_ver%%.*}
    pg_minor=${pg_ver##*.}
    backport_minor=""
    case "$pg_major" in
        14) backport_minor=24 ;; 15) backport_minor=19 ;;
        16) backport_minor=15 ;; 17) backport_minor=11 ;;
        18) backport_minor=6  ;;
    esac

    # Default to the value that STARTS. Leaving the variable unset -- i.e.
    # falling back to the compose default, so as not to disable an
    # allowlist a server might support -- is the wrong direction for this
    # kit: when the probe cannot tell (no image yet, an unreadable
    # version), the unset path is the one that may not boot. Assume
    # unsupported unless the probe positively proves otherwise.
    if [ -n "$backport_minor" ] && [ "$pg_minor" -ge "$backport_minor" ] 2>/dev/null
    then
        : # server has the GUC -- leave unset, compose applies the allowlist
    else
        # Freshness Mode 3 (WAL-apply) needs no allowlist on these
        # releases -- there is none.
        # Restate a parameter that exists at its own default instead.
        export PDB_OUTPUT_PLUGINS=log_min_messages=warning
        if [ -n "$pg_ver" ]; then
            echo "note: PG ${pg_ver} predates the output_plugin_libraries" \
                 "backport (${pg_major}.${backport_minor}); using" \
                 "log_min_messages=warning" >&2
        else
            echo "note: could not read the image's PG version; assuming no" \
                 "output_plugin_libraries GUC. Set PDB_OUTPUT_PLUGINS to" \
                 "override." >&2
        fi
    fi
fi

# Inherit the LIVE container's tuning rather than re-typing it.
#
# `docker compose up -d` RECREATES the container, and every PDB_* knob that
# is not in the environment at that moment silently reverts to the compose
# default. A `load-fast` run after a recreation that drops shared_buffers
# back to the 4GB default runs with a fraction of the cache the profile
# names, and its timings measure the lost cache, not the load.
#
# A list naming the variables one by one drifts as knobs are added, and a
# knob added later is a knob a future recreation drops. So read them back
# from the running server instead. The compose header
# already promises the flags are visible in `docker inspect`; this makes
# something depend on that.
inherit_live_tuning() {
    # /dev/shm is container configuration, not a server flag: read it from
    # HostConfig, in whole GiB as the compose default spells it.
    local shm
    shm=$(docker inspect "$ENGINE" --format '{{.HostConfig.ShmSize}}' 2>/dev/null || true)
    if [ -n "$shm" ] && [ "$shm" -gt 0 ] 2>/dev/null; then
        if [ $((shm % 1073741824)) -eq 0 ]; then
            echo "PDB_SHM_SIZE=$((shm / 1073741824))gb"
        else
            echo "PDB_SHM_SIZE=${shm}b"
        fi
    fi
    docker inspect "$ENGINE" --format '{{range .Config.Cmd}}{{println .}}{{end}}' \
        2>/dev/null | while read -r flag; do
        case "$flag" in
            shared_buffers=*)        echo "PDB_SHARED_BUFFERS=${flag#*=}" ;;
            effective_cache_size=*)  echo "PDB_EFFECTIVE_CACHE=${flag#*=}" ;;
            maintenance_work_mem=*)  echo "PDB_MAINT_MEM=${flag#*=}" ;;
            work_mem=*)              echo "PDB_WORK_MEM=${flag#*=}" ;;
            max_wal_size=*)          echo "PDB_MAX_WAL=${flag#*=}" ;;
            shared_preload_libraries=*) echo "PDB_PRELOAD=${flag#*=}" ;;
            log_min_messages=*)      echo "PDB_OUTPUT_PLUGINS=${flag}" ;;
            output_plugin_libraries=*) echo "PDB_OUTPUT_PLUGINS=${flag}" ;;
        esac
    done
}

# Export any of those the caller did NOT set explicitly. An explicit value
# always wins; this only fills gaps that would otherwise become defaults.
adopt_live_tuning() {
    local kv name val
    while read -r kv; do
        [ -n "$kv" ] || continue
        name=${kv%%=*}; val=${kv#*=}
        if [ -z "$(eval "printf '%s' \"\${$name:-}\"")" ]; then
            export "$name=$val"
        fi
    done < <(inherit_live_tuning)
}

# Host-side Python drivers. benchmark.py runs on the HOST and talks to the
# engine over TCP, so a missing driver is a HOST problem the pinned image
# cannot fix. Checked up-front because the failure is otherwise silent and
# expensive: run_ldbc.sh redirects the runner's stderr to a per-run log and
# continues, so a missing psycopg2 yields an empty results table, an exit
# status of 0, and -- at the largest scale factors -- hours of wall clock
# spent proving nothing.
require_bench_deps() {
    local missing=""
    python3 -c "import psycopg2" 2>/dev/null || missing="psycopg2"
    if [ "${1:-}" = "--with-neo4j" ]; then
        python3 -c "import neo4j" 2>/dev/null || missing="$missing neo4j"
    fi
    [ -z "$missing" ] && return 0
    cat >&2 <<EOF
error: missing host Python driver(s):$missing

  These run on the host, not in the container. Install with:
      ./run.sh deps

  or by hand, from $KIT_DIR/requirements.txt:
      pip install -r "$KIT_DIR/requirements.txt"

  On a distro whose system Python is externally managed (PEP 668 --
  Ubuntu 24.04+, Debian 12+), either use a virtualenv that is ACTIVE when
  you run this script (the harness invokes a bare \`python3\`), or install
  the distro packages: apt install python3-psycopg2.
EOF
    return 1
}
export PDB_DATABASE=plexaridb
export PLEXARIDB_HOST="${PLEXARIDB_HOST:-localhost}"
export PLEXARIDB_DB=plexaridb
export PLEXARIDB_USER=postgres
export PLEXARIDB_PASSWORD=postgres

# Resolve the engine's host port from the live container when it's up —
# an env default that disagrees with the actual mapping (e.g. because
# PDB_PORT was set at `up` time but not for this invocation, or another
# container owns the default port) would silently point the runners at
# the wrong database.
live_port=$(docker port "$ENGINE" 5432/tcp 2>/dev/null | sed -n '1p' | awk -F: '{print $NF}' || true)
export PLEXARIDB_PORT="${live_port:-${PLEXARIDB_PORT:-${PDB_PORT:-5434}}}"

cmd="${1:-}"
shift || true

case "$cmd" in
    build)
        "${COMPOSE[@]}" build plexaridb
        ;;

    up)
        # `up` recreates the container when the image or the knobs change:
        # adopt the live tuning first, or every knob not in the
        # environment reverts to the compose default.
        adopt_live_tuning
        if [ "${1:-}" = "--neo4j" ]; then
            "${COMPOSE[@]}" --profile neo4j up -d
        else
            "${COMPOSE[@]}" up -d plexaridb bolt
        fi
        port=$(docker port "$ENGINE" 5432/tcp 2>/dev/null | sed -n '1p' | awk -F: '{print $NF}')
        echo
        echo "Engine:  psql -h localhost -p ${port:-$PLEXARIDB_PORT} -U postgres -d plexaridb"
        echo "Bolt:    bolt://localhost:${PDB_BOLT_PORT:-7688}"
        ;;

    down)
        "${COMPOSE[@]}" --profile neo4j down
        ;;

    destroy)
        echo "This DELETES the loaded datasets (pgdata + neo4j volumes)."
        read -r -p "Type 'destroy' to confirm: " ans
        [ "$ans" = "destroy" ] || { echo "aborted"; exit 1; }
        "${COMPOSE[@]}" --profile neo4j down -v
        ;;

    verify)
        # `pg_isready` (the image's HEALTHCHECK) only proves the postmaster
        # accepts connections. It passes on a cluster whose first boot died
        # before /docker-entrypoint-initdb.d ran -- which is exactly what
        # happens if the engine crash-loops on a bad postgres -c flag: initdb
        # created the data directory, the hooks never ran, and the volume is
        # now permanently "initialized" with no extension in it. A later
        # `up` then reports Healthy on a cluster that cannot serve a
        # benchmark. Check the things a run actually needs.
        fail=0
        chk() {  # chk <label> <sql> <expected-substring>
            local got
            got=$(docker exec "$ENGINE" psql -U postgres -d plexaridb -Atc "$2" 2>&1) || true
            case "$got" in
                *"$3"*) printf '  ok    %s\n' "$1" ;;
                *)      printf '  FAIL  %s (%s)\n' "$1" "${got%%$'\n'*}"; fail=1 ;;
            esac
        }
        echo "Verifying the engine is benchmark-ready:"
        chk "extension installed" \
            "SELECT extname FROM pg_extension WHERE extname='plexaridb'" "plexaridb"
        chk "preloaded" "SHOW shared_preload_libraries" "plexaridb"
        chk "runtime modules loaded" \
            "SELECT count(*)>100 FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname='plexaridb'" "t"
        # The host-TCP path is the one the harness uses; exec'ing into the
        # container would test a different path and pass when it cannot.
        if python3 -c "import psycopg2" 2>/dev/null; then
            if PGPASSWORD=postgres python3 -c "
import psycopg2, sys
psycopg2.connect(host='${PLEXARIDB_HOST}', port=${PLEXARIDB_PORT}, user='postgres',
                 password='postgres', dbname='plexaridb', connect_timeout=5).close()
" 2>/dev/null; then
                echo "  ok    host TCP connect (${PLEXARIDB_HOST}:${PLEXARIDB_PORT})"
            else
                echo "  FAIL  host TCP connect (${PLEXARIDB_HOST}:${PLEXARIDB_PORT})" \
                     "-- check POSTGRES_HOST_AUTH_METHOD / pg_hba.conf"
                fail=1
            fi
        else
            echo "  skip  host TCP connect (psycopg2 not installed; ./run.sh deps)"
        fi
        if [ "$fail" -ne 0 ]; then
            echo
            echo "The engine is running but NOT benchmark-ready. If the first" >&2
            echo "boot of this volume failed, the initdb.d hooks never ran and" >&2
            echo "the volume must be recreated (nothing is preserved):" >&2
            echo "    ./run.sh destroy && ./run.sh up" >&2
            exit 1
        fi
        echo "Engine is benchmark-ready."
        ;;

    status)
        "${COMPOSE[@]}" --profile neo4j ps
        echo
        docker exec "$ENGINE" psql -U postgres -d plexaridb -Atc "
            SELECT 'PG ' || version();
            SHOW shared_buffers;
            SHOW effective_cache_size;
            SHOW shared_preload_libraries;
            SELECT 'db size: ' || pg_size_pretty(pg_database_size('plexaridb'));
        " 2>/dev/null || echo "(engine not running)"
        ;;

    psql)
        docker exec -it "$ENGINE" psql -U postgres -d plexaridb "$@"
        ;;

    probe)
        # Storage probes against the disk actually backing PGDATA — the
        # same three numbers bench/kit/README.md asks a host for.
        # Thresholds: <1ms mean latency (p1), >10k IOPS (p2), >500MB/s (p3)
        # are the floor for the disk-resident phases; see bench/kit/README.md.
        PROBE_DIR=/var/lib/postgresql/data/fio-probe
        docker exec "$ENGINE" mkdir -p "$PROBE_DIR"
        for spec in \
            "p1-latency  --rw=randread --bs=8k --iodepth=1" \
            "p2-iops     --rw=randread --bs=8k --iodepth=32" \
            "p3-seq      --rw=read     --bs=1M --iodepth=8"; do
            name=$(echo "$spec" | awk '{print $1}')
            args=$(echo "$spec" | cut -d' ' -f2-)
            echo "=== $name ==="
            # shellcheck disable=SC2086
            docker exec "$ENGINE" fio --name="$name" \
                --filename="$PROBE_DIR/testfile" --size=4G $args \
                --runtime=30 --time_based --direct=1 --group_reporting \
                | grep -E "read:|lat \(usec\)|lat \(msec\)|clat percentiles" | sed -n '1,4p'
        done
        docker exec "$ENGINE" rm -rf "$PROBE_DIR"
        ;;

    load)
        sf="${1:?usage: run.sh load <sf1|sf10|sf30|sf100>}"
        cd "$ROOT" && ./bench/load_ldbc.sh "$sf"
        ;;

    load-fast)
        # Bulk-load profile: parallel COPY streams + relaxed durability.
        # wal_level=minimal (no replication WAL), synchronous_commit=off,
        # sparse checkpoints. Benchmark data is reloadable, so losing it in
        # a crash mid-load costs a rerun, not data. NOT for measurement runs
        # — restore the normal profile with `./run.sh up` afterward.
        sf="${1:?usage: run.sh load-fast <sf1|sf10|sf30|sf100> [jobs]}"
        jobs_n="${2:-6}"
        echo "Restarting engine in load profile (wal_level=minimal, sync_commit=off, $jobs_n COPY streams)..."
        # Carry the running server's tuning across the recreation. See
        # inherit_live_tuning() above for why this is read back from the
        # live container instead of being re-typed here: a hardcoded
        # memory figure is one box's value, and on any other box it is
        # silently wrong in whichever direction that box differs.
        adopt_live_tuning
        PDB_WAL_LEVEL=minimal PDB_WAL_SENDERS=0 PDB_SYNC_COMMIT=off \
            PDB_CKPT_TIMEOUT=30min "${COMPOSE[@]}" up -d plexaridb
        echo "  shared_buffers=${PDB_SHARED_BUFFERS:-4GB}" \
             "effective_cache=${PDB_EFFECTIVE_CACHE:-12GB}" \
             "maint_mem=${PDB_MAINT_MEM:-2GB} max_wal=${PDB_MAX_WAL:-8GB}"
        until docker exec "$ENGINE" pg_isready -U postgres -q 2>/dev/null; do sleep 2; done
        cd "$ROOT" && LDBC_PARALLEL="$jobs_n" ./bench/load_ldbc.sh "$sf"
        echo
        echo "Load finished. Restore the durable profile before benchmarking:"
        echo "  ./run.sh up        # recreates the engine with default WAL settings"
        ;;

    deps)
        # --versions: print the resolved driver versions for the results
        # JSON `conditions` field. Two runs are comparable only if their
        # environments are stated, and the client drivers are part of that.
        if [ "${1:-}" = "--versions" ]; then
            python3 - <<'PYEOF'
import importlib
for mod in ("psycopg2", "neo4j"):
    try:
        m = importlib.import_module(mod)
        print(f"{mod}=={getattr(m, '__version__', 'unknown')}")
    except ImportError:
        print(f"{mod}==MISSING")
PYEOF
            exit 0
        fi
        echo "Installing host-side bench drivers from requirements.txt..."
        # Resolve pip: a minimal Ubuntu/Debian image ships neither `pip` nor
        # the pip MODULE (python3-pip is a separate package), so `pip` not
        # being on PATH does not mean `python3 -m pip` works either.
        PIP=""
        if command -v pip >/dev/null 2>&1; then PIP="pip"
        elif command -v pip3 >/dev/null 2>&1; then PIP="pip3"
        elif python3 -m pip --version >/dev/null 2>&1; then PIP="python3 -m pip"
        fi
        if [ -z "$PIP" ]; then
            cat >&2 <<EOF
error: no pip on this host (neither \`pip\`/\`pip3\` nor \`python3 -m pip\`).

  psycopg2 has a distro package, but the Neo4j driver does NOT -- it is
  not in the Ubuntu/Debian archive -- so pip is required for a
  head-to-head run either way:
      sudo apt install -y python3-psycopg2 python3-pip
      pip install --break-system-packages 'neo4j>=5.0,<6'

  Or use a virtualenv, which bundles its own pip. It must be ACTIVE for
  every ./run.sh bench -- the harness invokes a bare \`python3\`:
      python3 -m venv .venv && . .venv/bin/activate
      pip install -r "$KIT_DIR/requirements.txt"
EOF
            exit 1
        fi
        if ! $PIP install -r "$KIT_DIR/requirements.txt" 2>/dev/null; then
            echo
            echo "pip refused (likely PEP 668: externally-managed environment)."
            echo "Pick ONE:"
            echo "  a) distro packages, then pip for the rest (the Neo4j"
            echo "     driver has no distro package, so pip is unavoidable):"
            echo "       sudo apt install -y python3-psycopg2 python3-pip"
            echo "       $PIP install --break-system-packages 'neo4j>=5.0,<6'"
            echo "  b) a virtualenv -- must be ACTIVE for every ./run.sh bench,"
            echo "     because the harness invokes a bare \`python3\`:"
            echo "       python3 -m venv .venv && . .venv/bin/activate"
            echo "       pip install -r \"$KIT_DIR/requirements.txt\""
            exit 1
        fi
        "$0" deps --versions
        ;;

    bench)
        scale="${1:?usage: run.sh bench <sf1|sf10|real_sf30|real_sf100> [runs] [vendor]}"
        shift
        # Fail here, not four hours in. Neo4j's driver is only required when
        # this run actually involves Neo4j -- a plexaridb-only pass on a box
        # with no Neo4j installed is a legitimate configuration.
        # `case ... esac || exit 1` would bind the || to the case statement,
        # which exits 0 regardless of what ran inside it. Capture the
        # helper's status explicitly.
        case " $* " in
            *" neo4j "*|*" both "*) require_bench_deps --with-neo4j || exit 1 ;;
            *)                      require_bench_deps || exit 1 ;;
        esac
        cd "$ROOT" && ./bench/run_ldbc.sh "$scale" "$@"
        ;;

    constrain)
        size="${1:?usage: run.sh constrain <size, e.g. 64g>}"
        docker update --memory "$size" --memory-swap "$size" "$ENGINE"
        echo "Engine clamped to $size. Restart to re-warm from cold:"
        echo "  docker restart $ENGINE"
        ;;

    unconstrain)
        docker update --memory 0 --memory-swap -1 "$ENGINE" 2>/dev/null \
            || docker update --memory 0 "$ENGINE"
        echo "Memory clamp removed."
        ;;

    *)
        grep '^#   \./run.sh' "$0" | sed 's/^#   //'
        exit 1
        ;;
esac
