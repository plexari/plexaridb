#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# pdb-env.sh -- the dev container a runner talks to, and the host ports it
# publishes, decided one way for every runner.
#
#   PDB_CONTAINER   the environment's; else the container_name this
#                   worktree's docker-compose.override.yml gives the
#                   plexaridb-dev service (a worktree's own container); else
#                   plexaridb-dev, but only in the repository's main checkout:
#                   in a git worktree with neither, it refuses (below).
#   PDB_PORT        the environment's; else the host port that container
#                   publishes for PostgreSQL (5432); else the one the
#                   compose files map to it.
#   PDB_BOLT_PORT   the same for Bolt (7687).
#
# A worktree whose override names its own container gets that container:
# a runner started there without PDB_CONTAINER reaches it, not the main
# checkout's.  A worktree with no override and no PDB_CONTAINER is refused
# rather than given the default: the default container runs the main
# checkout's build, so a check there would read another tree's catalog,
# pass or fail for the wrong tree, and reach a container that is not this
# checkout's.  Sourced, the refusal exits the caller with status 2; run, it
# prints nothing on stdout and exits 2.
#
# Sourced (`. <root>/scripts/pdb-env.sh`), it exports the three.  Run
# (`bash scripts/pdb-env.sh`), it prints them as KEY=VALUE lines, which
# is how the Python runners read them (tools/pdb_env.py).

_pdb_env_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# The value of `key` under the plexaridb-dev service of a compose file.
_pdb_env_compose_value() {
    [ -f "$1" ] || return 0
    awk -v want="$2" '
        /^[^[:space:]#]/ { in_services = ($0 ~ /^services:/); svc = ""; next }
        in_services && /^  [A-Za-z0-9_.-]+:/ { svc = $1; sub(/:$/, "", svc); next }
        svc == "plexaridb-dev" && $1 == want ":" {
            v = $2; gsub(/["'\'']/, "", v); print v; exit
        }' "$1"
}

# The host port a compose file maps to `inner` under the plexaridb-dev
# service ("- \"5439:5432\"").
_pdb_env_compose_port() {
    [ -f "$1" ] || return 0
    awk -v inner="$2" '
        /^[^[:space:]#]/ { in_services = ($0 ~ /^services:/); svc = ""; next }
        in_services && /^  [A-Za-z0-9_.-]+:/ { svc = $1; sub(/:$/, "", svc); next }
        svc == "plexaridb-dev" && /^ *- *"?[0-9.:]*[0-9]+:[0-9]+"?/ {
            m = $0; gsub(/[-" ]/, "", m); n = split(m, p, ":")
            if (p[n] == inner) { print p[n - 1]; exit }
        }' "$1"
}

# The host port the running container publishes for `inner`, else the
# override's mapping, else the base compose file's.
_pdb_env_port() {
    local p
    p="$(docker port "$PDB_CONTAINER" "$1/tcp" 2>/dev/null | sed -n '1p' | sed -E 's/.*:([0-9]+)$/\1/')"
    [ -n "$p" ] || p="$(_pdb_env_compose_port "$_pdb_env_root/docker-compose.override.yml" "$1")"
    [ -n "$p" ] || p="$(_pdb_env_compose_port "$_pdb_env_root/docker-compose.yml" "$1")"
    echo "$p"
}

# Is this checkout a git worktree rather than the repository's main
# checkout: its git directory is not the common one.  Outside git (the
# container's mount, an exported tree) it is not.
_pdb_env_is_worktree() {
    local dir common
    dir="$(git -C "$_pdb_env_root" rev-parse --absolute-git-dir 2>/dev/null)" || return 1
    common="$(cd "$_pdb_env_root" && cd "$(git rev-parse --git-common-dir 2>/dev/null)" 2>/dev/null && pwd -P)" || return 1
    [ -n "$dir" ] && [ -n "$common" ] && [ "$(cd "$dir" && pwd -P)" != "$common" ]
}

if [ -z "${PDB_CONTAINER:-}" ]; then
    PDB_CONTAINER="$(_pdb_env_compose_value "$_pdb_env_root/docker-compose.override.yml" container_name)"
    if [ -z "$PDB_CONTAINER" ]; then
        if _pdb_env_is_worktree; then
            echo "pdb-env: $_pdb_env_root is a git worktree with no container of its own" \
                 "(no docker-compose.override.yml naming one): set PDB_CONTAINER to the" \
                 "container that runs this tree's build; the default container runs the" \
                 "main checkout's." >&2
            exit 2
        fi
        PDB_CONTAINER="plexaridb-dev"
    fi
fi
export PDB_CONTAINER

# The ports are worked out only when asked (pdb_env_ports, or a run that
# prints them): `docker port` is a round trip most runners do not need.
pdb_env_ports() {
    [ -n "${PDB_PORT:-}" ] || PDB_PORT="$(_pdb_env_port 5432)"
    [ -n "${PDB_BOLT_PORT:-}" ] || PDB_BOLT_PORT="$(_pdb_env_port 7687)"
    export PDB_PORT PDB_BOLT_PORT
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    pdb_env_ports
    echo "PDB_CONTAINER=$PDB_CONTAINER"
    echo "PDB_PORT=$PDB_PORT"
    echo "PDB_BOLT_PORT=$PDB_BOLT_PORT"
fi
