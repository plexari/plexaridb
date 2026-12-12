#!/usr/bin/env bash
#
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# ============================================================================
# Every install path must create the pdb_logical output-plugin alias.
#
# THE HAZARD THIS EXISTS FOR
#
# The WAL-apply freshness mode of mapped graphs (Mode 3 in
# docs/src/content/docs/operations/freshness.md) asks PostgreSQL for an
# output plugin named `pdb_logical`.  PostgreSQL resolves an output-plugin
# NAME to a library FILE of that exact name in pkglibdir.
# `_PG_output_plugin_init` is compiled into plexaridb.so, so the symbol is
# present either way; without a file called pdb_logical.so the WAL-apply
# background worker restarts in a loop on every install:
#
#     ERROR:  could not access file "pdb_logical": No such file or directory
#
# and the mode is documented and configurable but unreachable.
#
# WHAT THIS GATE CHECKS, AND WHY IT IS NOT THE TAP TEST
#
# test/tap/t/015_logical_plugin.pl proves the plugin LOADS AND DECODES —
# the behavioural property, on the path production takes. But it proves it
# for exactly one install path: whatever put the file there on that machine.
#
# There are three install paths, and each one can forget independently:
#
#   1. `make install`      (PGXS)              -> Makefile
#   2. source install      (calls make install)-> install.sh
#   3. binary tarball      (install -m 755)    -> install-remote.sh
#
# Path 3 matters most and is the least likely to be noticed: `install`
# DEREFERENCES symlinks, so shipping a symlink in the tarball staging dir
# would silently produce a second full copy of the library rather than an
# alias, and the alias would still be missing.
#
# So this gate names each install path and checks that each one creates
# the alias, comparing the two lists mechanically: a check that reads the
# prose instead can stop verifying while it still passes.
#
# Removing the alias line from any one of the three files fails this
# gate, and the stock tree passes it.
# ============================================================================

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

FAILURES=0
PLUGIN_NAME="pdb_logical.so"

fail() { printf '  \033[0;31mFAIL\033[0m  %s\n' "$1"; FAILURES=$((FAILURES + 1)); }
pass() { printf '  \033[0;32mok\033[0m    %s\n' "$1"; }

echo "Checking every install path creates the $PLUGIN_NAME alias..."

# --- 1. the name the C code asks Postgres for --------------------------------
#
# Derived, not hardcoded: if someone renames the plugin in the worker, the
# alias must be renamed with it. Reading the name from the source is what
# makes this gate track the code rather than a copy of it.
DECODER_SRC="src/engine/wal/pdb_wal_apply_worker.c"
if [ ! -f "$DECODER_SRC" ]; then
    fail "$DECODER_SRC not found — has the WAL-apply worker moved?"
else
    # The worker calls pg_create_logical_replication_slot($1, '<plugin>').
    ASKED_FOR=$(grep -oE "pg_create_logical_replication_slot\([^)]*'([a-z_]+)'" \
                     "$DECODER_SRC" | grep -oE "'[a-z_]+'\s*$" | tr -d "'" | sed -n 1p)
    if [ -z "$ASKED_FOR" ]; then
        fail "could not determine the plugin name from $DECODER_SRC"
    elif [ "${ASKED_FOR}.so" != "$PLUGIN_NAME" ]; then
        fail "the worker asks for plugin '$ASKED_FOR' but this gate guards $PLUGIN_NAME"
    else
        pass "worker asks Postgres for plugin '$ASKED_FOR'"
    fi
fi

# --- 2. the symbol really is in the main library, not a separate module ------
#
# If someone later builds the decoder as its own module, the alias becomes
# wrong rather than merely redundant, and this gate should say so.
if grep -rq "_PG_output_plugin_init" src/engine/wal/pdb_logical_decoder.c; then
    pass "_PG_output_plugin_init is defined in the decoder source"
else
    fail "no _PG_output_plugin_init in src/engine/wal/pdb_logical_decoder.c"
fi

if grep -qE "^MODULE_big\s*=\s*plexaridb" Makefile; then
    pass "decoder links into plexaridb.so (MODULE_big), so an alias is the right fix"
else
    fail "MODULE_big is no longer plexaridb — re-check whether the alias still applies"
fi

# --- 3. each install path creates it -----------------------------------------
#
# Checked by exclusion of nothing: all three paths are named explicitly,
# because an inclusion list that silently covers two of three is exactly
# the failure mode here (scan by exclusion, never fail open).
check_path() {   # check_path <file> <human name>
    local file="$1" name="$2"
    if [ ! -f "$file" ]; then
        fail "$name: $file does not exist"
        return
    fi
    if grep -q "$PLUGIN_NAME" "$file"; then
        pass "$name creates the alias ($file)"
    else
        fail "$name does NOT create $PLUGIN_NAME ($file) — Mode 3 will not start for users of this path"
    fi
}

check_path "Makefile"           "make install"
check_path "install.sh"         "source install"
check_path "install-remote.sh"  "binary tarball install"

# --- 4. the tarball must NOT ship a dereferenced copy -------------------------
#
# build-release.sh stages files with cp and then tars them. If someone
# "helpfully" adds the alias to staging, `install -m 755` in
# install-remote.sh dereferences it into a duplicate copy of the library.
# The alias belongs in the installer, not the payload.
if grep -q "$PLUGIN_NAME" build-release.sh 2>/dev/null; then
    fail "build-release.sh stages $PLUGIN_NAME — install(1) would dereference it into a 15MB copy; create the alias in install-remote.sh instead"
else
    pass "release staging does not ship the alias (installer creates it)"
fi

# --- 5. the behavioural guard still exists -----------------------------------
#
# This gate is static. It cannot tell whether the plugin actually loads,
# which is why the TAP test exists. If that test is deleted, this gate is
# all that remains and it is not enough — so it fails rather than let the
# coverage silently drop.
TAP_GUARD="test/tap/t/015_logical_plugin.pl"
if [ -f "$TAP_GUARD" ]; then
    pass "behavioural guard present ($TAP_GUARD)"
else
    fail "$TAP_GUARD is gone — nothing verifies the plugin actually LOADS"
fi

# --- 6. the allowlist GUC is set conditionally, never unconditionally --------
#
# output_plugin_libraries was backported into every live PostgreSQL branch at
# once (14.24, 15.19, 16.15, 17.11, 18.6), so it is
# NOT a major-version boundary and cannot be gated on one.
#
# An unrecognized parameter is FATAL at startup, not ignored; a 16.14
# server, for example, says:
#
#     LOG:  unrecognized configuration parameter "output_plugin_libraries"
#     FATAL:  configuration file ... contains errors
#
# So a TAP test that writes the GUC unconditionally does not merely skip a
# check on an older server: it fails at startup, and the failure reads as
# "the plugin is broken" rather than "this server has no allowlist". Both TAP
# tests must probe pg_settings before writing it.
for t in test/tap/t/015_logical_plugin.pl test/tap/t/016_wal_apply_monitoring.pl; do
    [ -f "$t" ] || continue
    if grep -q "output_plugin_libraries" "$t"; then
        if grep -q "pg_settings WHERE name = 'output_plugin_libraries'" "$t"; then
            pass "$(basename "$t") probes for the allowlist GUC before setting it"
        else
            fail "$(basename "$t") sets output_plugin_libraries without probing pg_settings first — FATAL on any release before the backport (14.24/15.19/16.15/17.11/18.6)"
        fi
    fi
done

# The documented version table must name all five branches. A table that
# drifts to a single threshold ("16.11 or later", say) is wrong in both
# directions: the backport landed at a different minor on every branch.
SLA="docs/src/content/docs/operations/freshness.md"
if [ -f "$SLA" ] && grep -q "output_plugin_libraries" "$SLA"; then
    missing=""
    for v in 14.24 15.19 16.15 17.11 18.6; do
        grep -q "$v" "$SLA" || missing="$missing $v"
    done
    if [ -z "$missing" ]; then
        pass "the freshness page names the backport version on all five branches"
    else
        fail "the freshness page is missing the backport version for:$missing — a single-version claim is wrong for at least one branch"
    fi
fi

echo ""
if [ "$FAILURES" -eq 0 ]; then
    echo "OK — every install path creates the Mode 3 output-plugin alias."
    exit 0
fi
echo "FAILED — $FAILURES check(s). Mode 3 (docs/src/content/docs/operations/freshness.md) is"
echo "unreachable on any install path that does not create $PLUGIN_NAME."
exit 1
