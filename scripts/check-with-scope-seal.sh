#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-with-scope-seal.sh -- a WITH ends the scope of every name it does
# not hand on, and nothing may let a later clause read such a name's slot.
#
# THE CLASS
#
# The variable table keeps one slot per name.  A WITH that drops a name
# and leaves its slot holding the old value (or the WITH's own item)
# misleads the readers that take a non-null slot as a binding: an
# OPTIONAL MATCH that matches nothing emits the stale value, the
# Cartesian merge lets one side's value win, a variable-length match
# takes a stale list as an already-bound relationship, and a path
# extends the old path.  So the WITH seals its scope on its topmost
# node (with_scope_seal in the planner, cypher_exec_scope_seal in the
# executor): every slot it does not hand on is null in the rows leaving
# it.  The seal holds only if every path that runs the node applies it,
# every pass that removes the node first proves the seal unneeded, and a
# re-binding above the WITH is recognised wherever a node kind binds.
#
# WHAT IT CHECKS
#
#   1. Every plan node kind is a case in plan_node_binds_var (the walk
#      that sees a dropped name bound again above a WITH) or is listed
#      below as binding no name in the rows it emits, with the reason.
#      A binder the walk does not know lets the identity-WITH pass drop
#      the seal the re-binding needs.
#   2. plan_with seals (with_scope_seal), which marks the WITH's own
#      stack down to its Project or Aggregate (scope_seal_top), and every
#      site that plans an EMPTY result in place of an input releases the
#      seals in it (release_scope_seals) -- the plan-time registry raises
#      on a seal that is neither in the plan nor released.
#   3. Every identity-Project test in optimize_dead_variables is joined to
#      scope_seal_needed_above, which judges the Project by its WITH's
#      seal wherever that seal sits (scope_seal_of: a Filter, Sort or
#      Distinct may top the Project); the pass releases that seal when it
#      removes the Project, and the executor skips a released seal.
#   4. check_scope_seals runs after the last optimizer pass of
#      cypher_plan_query, and refuses a seal with no Project or Aggregate
#      of its WITH under it: the executor nulls in place, which is safe
#      only for rows the WITH built.
#   5. Every exit of cypher_exec_plan that returns a node's rows applies
#      the seal; each other return is listed below with its reason.  Every
#      direct call of cypher_exec_plan_inner outside it (USE's child)
#      applies the seal too.
#   6. Each Cartesian merge checks a slot both sides set
#      (cartesian_check_slot) before the right side overwrites it, under
#      plexaridb.verify_slot_merge.
#   7. The vector-search rewrite removes no Filter, so no seal a WITH's
#      WHERE carries goes with one (check-pruning-liveness.sh holds why:
#      the search has no threshold).
#
# Exit 0 when clean, 1 with the findings otherwise.
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/.."

plan_h=src/query/cypher/cypher_plan.h
planner=src/query/cypher/cypher_planner.c
exec_c=src/query/cypher/cypher_exec.c

# Node kinds that bind no name in the rows they emit.
binds_nothing="
CYP_PLAN_ANALYZE_GRAPH       admin statement, stands alone
CYP_PLAN_CARTESIAN           joins rows its two children bound
CYP_PLAN_CREATE_CONSTRAINT   DDL, stands alone
CYP_PLAN_CREATE_DATABASE     admin statement, stands alone
CYP_PLAN_CREATE_INDEX        DDL, stands alone
CYP_PLAN_CREATE_PROCEDURE    DDL, stands alone
CYP_PLAN_DELETE_NODE         a write over bound names
CYP_PLAN_DETACH_DELETE       a write over bound names
CYP_PLAN_DISTINCT            filters the rows its child projected
CYP_PLAN_DROP_CONSTRAINT     DDL, stands alone
CYP_PLAN_DROP_DATABASE       admin statement, stands alone
CYP_PLAN_DROP_INDEX          DDL, stands alone
CYP_PLAN_DROP_PROCEDURE      DDL, stands alone
CYP_PLAN_EMPTY               produces no rows
CYP_PLAN_FILTER              filters its child's rows
CYP_PLAN_FOREACH             passes its input rows through; the loop and body bindings stay in its iterations
CYP_PLAN_FOREACH_INPUT       the FOREACH feed row, bound by its parent's input
CYP_PLAN_LIMIT               cuts its child's rows
CYP_PLAN_NODE_BY_ID          never planned
CYP_PLAN_OPTIONAL            joins rows its two children bound
CYP_PLAN_PRODUCE_RESULTS     renders the final rows
CYP_PLAN_REMOVE_LABELS       a write over bound names
CYP_PLAN_REMOVE_PROPERTY     a write over bound names
CYP_PLAN_SCAN_ALL_NODES      never planned
CYP_PLAN_SET_LABELS          a write over bound names
CYP_PLAN_SET_PROPERTY        a write over bound names
CYP_PLAN_PATH_SELECT         keeps the selected paths among its child's rows; the pattern below it binds
CYP_PLAN_SHOW_CONSTRAINTS    admin listing, stands alone
CYP_PLAN_SHOW_DATABASES      admin listing, stands alone
CYP_PLAN_SHOW_FUNCTIONS      admin listing, stands alone
CYP_PLAN_SHOW_INDEXES        admin listing, stands alone
CYP_PLAN_SHOW_PROCEDURES     admin listing, stands alone
CYP_PLAN_SHOW_SETTINGS       admin listing, stands alone
CYP_PLAN_SHOW_TRANSACTIONS   admin listing, stands alone
CYP_PLAN_SKIP                cuts its child's rows
CYP_PLAN_SORT                orders its child's rows
CYP_PLAN_TERMINATE_TRANSACTIONS  admin statement, stands alone
CYP_PLAN_UNION               concatenates its branches' rows
CYP_PLAN_USE_GRAPH           runs its child under another graph
"

fail=0
finding() { echo "  $1"; fail=1; }

# Print a C function's body, from the line that starts its definition
# (name at column 0) to its closing brace at column 0.
fn_body() {
    awk -v f="$1" '$0 ~ "^"f"\\(" {w=1} w {print} w && /^}/ {exit}' "$2"
}

# --- 1. Every node kind is a binder case or listed --------------------
kinds=$(awk '/^typedef enum CypherPlanTag/ {e=1} e && /^}/ {exit} e' "$plan_h" \
        | sed 's#/\*.*##' | grep -oE 'CYP_PLAN_[A-Z_]+' | sort -u)
walk=$(fn_body plan_node_binds_var "$planner" \
       | grep -oE 'case CYP_PLAN_[A-Z_]+' | sed 's/case //' | sort -u)
listed=$(printf '%s\n' "$binds_nothing" | awk 'NF {print $1}' | sort -u)

if [ -z "$kinds" ]; then
    echo "check-with-scope-seal: could not read the plan node kinds from $plan_h"
    exit 1
fi
if [ -z "$walk" ]; then
    finding "plan_node_binds_var: no such function, or it has no node-kind cases"
fi
for k in $kinds; do
    if ! printf '%s\n' "$walk" | grep -qx "$k" && ! printf '%s\n' "$listed" | grep -qx "$k"; then
        finding "$k: no case in plan_node_binds_var, not listed as binding no name"
    fi
done
for k in $listed; do
    if printf '%s\n' "$walk" | grep -qx "$k"; then
        finding "$k: listed as binding no name but plan_node_binds_var has a case for it"
    fi
    if ! printf '%s\n' "$kinds" | grep -qx "$k"; then
        finding "$k: listed but no longer a plan node kind"
    fi
done

# --- 2. plan_with seals; EMPTY-in-place-of-input releases --------------
if ! fn_body plan_with "$planner" | grep -q 'with_scope_seal(p, w, result, input);'; then
    finding "plan_with: no with_scope_seal(p, w, result, input) -- a WITH no longer seals its scope"
fi
if ! fn_body with_scope_seal "$planner" | grep -q 'scope_seal_top = top;'; then
    finding "with_scope_seal: the WITH's own stack is not marked (scope_seal_top) -- the identity pass cannot find a seal above the Project"
fi
# Every EMPTY planned in a planner or optimizer source has a
# release_scope_seals( within the three lines before it -- but an
# Optional's null-fill (opt->right_child = EmptyResult), which replaces no
# input: the input stays the Optional's child, its seals with it
# (check-zero-row-shortcuts.sh holds that shape).
for f in src/query/cypher/*.c; do
    bad=$(awk '/release_scope_seals\(/ {last=NR}
               /opt->right_child = make_plan_node\(CYP_PLAN_EMPTY/ {next}
               /make_plan_node\(CYP_PLAN_EMPTY/ && (last == 0 || NR - last > 3) {print FILENAME":"NR": "$0}' "$f")
    [ -n "$bad" ] && finding "EMPTY planned without releasing the seals of the input it replaces: $bad"
done

# --- 3. Identity elimination asks for the seal ------------------------
dv=$(fn_body optimize_dead_variables "$planner")
if [ -z "$dv" ]; then
    finding "optimize_dead_variables: not found"
else
    # Each identity test is followed, within its condition (eight lines),
    # by the seal question.
    bad=$(printf '%s\n' "$dv" | awk '/is_identity_(project|after_dead_pruning)\(/ {pend[NR]=$0}
              /scope_seal_needed_above\(root, node\)/ {for (k in pend) if (NR - k <= 8) delete pend[k]}
              END {for (k in pend) print k": "pend[k]}')
    [ -n "$bad" ] && finding "optimize_dead_variables: an identity Project test without scope_seal_needed_above: $bad"
    if printf '%s\n' "$dv" | grep -qE 'is_identity_(project|after_dead_pruning)\(' &&
       ! printf '%s\n' "$dv" | grep -q 'scope_seal_of(node)->scope_seal_released = true'; then
        finding "optimize_dead_variables: an eliminated Project's seal (scope_seal_of) is not marked released"
    fi
fi
if ! fn_body scope_seal_needed_above "$planner" | grep -q 'scope_seal_of(node)'; then
    finding "scope_seal_needed_above: does not resolve the WITH's seal (scope_seal_of) -- a seal on a Filter, Sort or Distinct above the Project goes unseen"
fi
if ! fn_body cypher_exec_scope_seal "$exec_c" | grep -q 'scope_seal_released'; then
    finding "cypher_exec_scope_seal: does not skip a released seal -- it would null the input's rows of a WITH whose Project was removed"
fi
# No other function in the planner decides on an identity Project.
other=$(awk '/^[a-z_]+\(/ {fn=$0} /is_identity_(project|after_dead_pruning)\(/ && fn !~ /^(optimize_dead_variables|is_identity_project|is_identity_after_dead_pruning)\(/ {print FILENAME":"NR": "$0}' "$planner")
[ -n "$other" ] && finding "an identity Project test outside optimize_dead_variables (it must ask scope_seal_needed_above): $other"

# --- 4. The registry runs after the last pass -------------------------
pq=$(fn_body cypher_plan_query "$planner")
chk=$(printf '%s\n' "$pq" | grep -n 'check_scope_seals(&p, result);' | head -1 | cut -d: -f1)
lastpass=$(printf '%s\n' "$pq" | grep -nE '(^|[^a-z_])(cypher_)?optimize_[a-z_]+\(result' | tail -1 | cut -d: -f1)
if [ -z "$chk" ]; then
    finding "cypher_plan_query: check_scope_seals(&p, result) is not called"
elif [ -n "$lastpass" ] && [ "$lastpass" -gt "$chk" ]; then
    finding "cypher_plan_query: an optimizer pass runs after check_scope_seals"
fi
if ! fn_body check_scope_seals "$planner" | grep -q 'scope_seal_top == seal'; then
    finding "check_scope_seals: does not refuse a seal with no Project or Aggregate of its WITH under it"
fi

# --- 5. Every dispatcher exit applies the seal ------------------------
ep=$(fn_body cypher_exec_plan "$exec_c")
if [ -z "$ep" ]; then
    finding "cypher_exec_plan: not found"
else
    # Each `return result;` is directly preceded by the seal; any other
    # return is one of these, with its reason.
    #   return NULL;                    no plan
    #   return ctx->foreach_feed_rs;    no plan: the feed row
    #   return copy;                    a lent input: copies of rows the
    #                                   dispatcher sealed when it lent them
    #   return rs;                      the CREATE-chain unroll: its stack
    #                                   holds only CREATE nodes, never a
    #                                   WITH's top
    bad=$(printf '%s\n' "$ep" | awk '/return result;/ && prev !~ /cypher_exec_scope_seal\(plan, result(, ctx)?\);/ {print NR": "$0} {if ($0 ~ /[^ \t]/) prev=$0}')
    [ -n "$bad" ] && finding "cypher_exec_plan: a return of a node's rows without cypher_exec_scope_seal: $bad"
    bad=$(printf '%s\n' "$ep" | grep -nE '(^|[^a-z_])return[ (]' \
          | grep -vE 'return (result|NULL|ctx->foreach_feed_rs|copy|rs);' || true)
    [ -n "$bad" ] && finding "cypher_exec_plan: a return that is neither sealed nor listed: $bad"
    nret=$(printf '%s\n' "$ep" | grep -c 'cypher_exec_plan_inner(plan, ctx)')
    nseal=$(printf '%s\n' "$ep" | grep -cE 'cypher_exec_scope_seal\(plan, result(, ctx)?\);')
    if [ "$nseal" -lt "$nret" ]; then
        finding "cypher_exec_plan: $nret dispatch calls, $nseal seals"
    fi
fi
# A direct dispatch outside cypher_exec_plan seals within three lines.
bad=$(awk '/^[a-z_]+\(/ {fn=$0}
           /=[ \t]*cypher_exec_plan_inner\(/ && fn !~ /^cypher_exec_plan\(/ {want=NR; line=$0; next}
           want && /cypher_exec_scope_seal\(/ {want=0}
           want && NR - want > 3 {print FILENAME":"want": "line; want=0}
           END {if (want) print FILENAME":"want": "line}' "$exec_c")
[ -n "$bad" ] && finding "a direct cypher_exec_plan_inner call without cypher_exec_scope_seal: $bad"

# --- 6. Cartesian merges check a doubly-set slot -----------------------
nmerge=$(grep -cE 'combined\.values\[k\] = right' "$exec_c")
bad=$(awk '/cartesian_check_slot\(/ {last=NR}
           /combined\.values\[k\] = right/ && (last == 0 || NR - last > 6) {print FILENAME":"NR": "$0}' "$exec_c")
ncheck=$(grep -c 'cartesian_check_slot(ctx, k,' "$exec_c")
if [ "$ncheck" -lt "$nmerge" ]; then
    finding "$nmerge Cartesian merges, $ncheck slot checks"
fi
if [ "$nmerge" -eq 0 ]; then
    finding "no Cartesian merge found in $exec_c (the check reads 'combined.values[k] = right...')"
fi
[ -n "$bad" ] && finding "a Cartesian merge overwrites a slot without cartesian_check_slot: $bad"
if ! grep -q 'if (!plexaridb_verify_slot_merge' "$exec_c"; then
    finding "cartesian_check_slot: not switched by plexaridb.verify_slot_merge"
fi

# --- 7. The vector-search rewrite removes no Filter -------------------
bad=$(grep -nE -- '->child = filter_node->base\.child' "$planner" || true)
if [ -n "$bad" ]; then
    while IFS=: read -r ln _; do
        finding "$planner:$ln: a Filter is removed (a WITH's sealed WHERE would go with it)"
    done <<< "$bad"
fi

if [ "$fail" -ne 0 ]; then
    echo "check-with-scope-seal: a WITH's scope seal can be skipped (above)"
    exit 1
fi
echo "check-with-scope-seal: every WITH seals its scope, every path applies it, every binder is known"
