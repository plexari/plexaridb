#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-scan-subquery-render.sh -- every function that renders a node
# scan's filters into its own SQL renders the scan's pdb_sql() subquery
# too, or declines (returns no result, so the next tier runs) on it.
#
# The planner moves `id(n) [NOT] IN pdb_sql(...)` onto the scan
# (id_subquery_sql) and out of every Filter, so the subquery is applied
# only where SQL built from the scan names it.  A tier (one of the
# strategies an operator tries, cheapest first) that renders the scan's
# labels, pushed WHERE and id list into its own SQL and forgets the
# subquery answers for every node of the label: a count under the filter
# counts the whole label.  A function here renders a scan when it hands a
# scan's pushed WHERE (->scan_where_expr) or inline map (->inline_props)
# to an SQL emitter, or writes its id list (->id_list_filter[i]); it then
# calls append_scan_id_subquery(), or returns on a condition that reads
# id_subquery_sql.  test/fastpath (gen.id_sql) checks the answers; this
# checks the renderers before they run.
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/.."

files=$(git ls-files 'src/query/*.c')
if [ -z "$files" ]; then
    echo "check-scan-subquery-render: no source under src/query"
    exit 1
fi

# One line per top-level function that renders a scan: file:line name ok|MISSING
report=$(for f in $files; do
    awk -v file="$f" '
        /^[A-Za-z_][A-Za-z0-9_]*\(/ { name = $0; sub(/\(.*/, "", name); start = FNR }
        /^\{/ { infn = 1; body = "" }
        infn { body = body "\n" $0 }
        /^\}/ && infn {
            infn = 0
            renders = (body ~ /append_(composite_where_sql|inline_props_sql)[a-z_]*\([^;]*->(scan_where_expr|inline_props)/ ||
                       body ~ /->id_list_filter\[/)
            if (!renders)
                next
            # applied: the helper call; declined: a condition naming the
            # field that leads straight to a return (no block, no other
            # statement between) -- a mention guarding some other path
            # does not count
            handled = (body ~ /append_scan_id_subquery\(/ ||
                       body ~ /[^_]id_subquery_sql[^;{}]*\)[ \t\n]*return /)
            printf "%s:%d %s %s\n", file, start, name, handled ? "ok" : "MISSING"
        }' "$f"
done)

if [ -z "$report" ]; then
    echo "check-scan-subquery-render: found no scan renderer; the patterns no longer match the source"
    exit 1
fi

missing=$(printf '%s\n' "$report" | awk '$3 == "MISSING"')
if [ -n "$missing" ]; then
    echo "check-scan-subquery-render: FAIL -- these render a scan into SQL without its pdb_sql() subquery:"
    printf '%s\n' "$missing" | awk '{print "  " $1 " " $2}'
    echo "  Call append_scan_id_subquery() where the scan's other filters are rendered,"
    echo "  or decline when scan->id_subquery_sql or id_subquery_sql_param_name is set."
    exit 1
fi
echo "check-scan-subquery-render: OK ($(printf '%s\n' "$report" | wc -l) scan renderers apply or decline the subquery)"
