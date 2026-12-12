#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-label-disjunction-reads.sh -- every reader of a node pattern's
# labels reads its label disjunction too.
#
# The parser keeps `(n:A:B)` in np->labels and `(n:A|B)`, `(n:A&B|C)` in
# np->label_or_groups instead (AND-groups, OR'd); np->labels is then
# empty.  A reader that tests np->labels alone takes a disjunction for no
# label at all, and one that takes label_or_groups.items[0] keeps only its
# first group: MATCH (a)-[:R]->(b:Missing|B) would answer 0, COUNT {} and a
# pattern comprehension would ignore the labels, and a walk's rows would
# carry a node's type for all its labels.
#
#   1. A function that reads a node pattern's labels (->labels.count or
#      ->labels.items, in a function naming CypherAstNodePattern) handles
#      the disjunction: it reads label_or_groups or renders the labels
#      through node_pattern_label_pred(), bound_node_pattern_pred() or
#      append_node_pattern_labels_sql().  The exceptions are listed with a
#      reason.
#   2. Only the functions listed below read the first group alone
#      (label_or_groups.items[0]), each with its reason.
#   3. No node row is built from pdb_nodes.node_type, which is one label:
#      a row's labels come from node_labels.
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/.."

files=$(git ls-files 'src/query/*.c')
if [ -z "$files" ]; then
    echo "check-label-disjunction-reads: no source under src/query"
    exit 1
fi

# rule 1 exceptions: function -- reason
rule1_exempt="
try_push_anti_join   pushable_hop_pattern declines a pattern whose end carries a disjunction
"
# rule 2: the functions that may read the first OR group alone
rule2_allowed="
plan_create          a write: every group's labels are created
plan_merge           a write's labels, not a match test
merge_pattern_labels a path MERGE lock's labels; merge_node_pattern_supported refuses a second group
"

fail=0
report=$(for f in $files; do
    awk -v file="$f" '
        /^[A-Za-z_][A-Za-z0-9_]*\(/ { name = $0; sub(/\(.*/, "", name); start = FNR; body = ""; on = 1 }
        on { body = body "\n" $0 }
        /^\}/ && on {
            on = 0
            if (body ~ /CypherAstNodePattern/ && body ~ /->labels\.(count|items)/) {
                ok = (body ~ /label_or_groups|node_pattern_label_pred\(|bound_node_pattern_pred\(|append_node_pattern_labels_sql\(/)
                if (!ok) printf "R1 %s:%d %s\n", file, start, name
            }
            if (body ~ /label_or_groups\.items\[0\]/)
                printf "R2 %s:%d %s\n", file, start, name
        }' "$f"
done)

if [ -z "$(printf '%s\n' "$files" | xargs grep -l 'label_or_groups' 2>/dev/null)" ]; then
    echo "check-label-disjunction-reads: no reader of label_or_groups found; the patterns no longer match the source"
    exit 1
fi

while read -r kind loc name; do
    [ -n "${kind:-}" ] || continue
    case "$kind" in
        R1)
            if ! printf '%s\n' "$rule1_exempt" | awk '{print $1}' | grep -qx "$name"; then
                echo "  $loc $name: reads a node pattern's labels but not its disjunction (label_or_groups)"
                fail=1
            fi ;;
        R2)
            if ! printf '%s\n' "$rule2_allowed" | awk '{print $1}' | grep -qx "$name"; then
                echo "  $loc $name: reads the first label group alone (label_or_groups.items[0])"
                fail=1
            fi ;;
    esac
done <<< "$report"

# rule 3: a node row's labels come from node_labels
node_type_rows=$(printf '%s\n' "$files" | xargs grep -n 'SELECT n\.node_id, n\.node_type, n\.properties' 2>/dev/null)
if [ -n "$node_type_rows" ]; then
    printf '%s\n' "$node_type_rows" | sed 's/^/  /; s/$/: builds a node row from node_type (one label); read node_labels/'
    fail=1
fi

if [ "$fail" -ne 0 ]; then
    echo "check-label-disjunction-reads: FAIL -- a node pattern's label expression is read in part"
    exit 1
fi
echo "check-label-disjunction-reads: OK (every node-pattern label reader reads the disjunction; first-group reads only where listed)"
