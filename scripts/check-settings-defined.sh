#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-settings-defined.sh — every plexaridb.* setting the tree names is
# one the engine defines.
#
# THE CLASS
#
# PostgreSQL accepts SET of any dotted name.  A name no loaded library
# defines becomes a placeholder: a string any session can set to anything.
# A name read with current_setting('plexaridb.<name>', true) and never
# defined is such a placeholder: a license key read that way lets a
# database owner SET a key of their own, and a switch read that way (the
# count-store triggers, for example) lets any session turn it off.
#
# The core defines every name either extension reads, and reserves the
# prefix (PostgreSQL 15+), so an undefined name is refused at SET.  A read
# of an undefined name is not: current_setting(name, true) returns NULL.
# This check refuses the read, and every other mention.
#
# WHAT IT READS
#
#   Defined: DefineCustom{Bool,Int,Real,String,Enum}Variable("plexaridb.<name>"
#   in the tracked C sources.
#
#   Named, in every tracked file outside specs/, .internal/, deploy/helm/,
#   CHANGELOG.md, HISTORY.md and this script:
#     current_setting / set_config / GetConfigOption / SetConfigOption /
#       set_config_option ( 'plexaridb.<name>'
#     SET [LOCAL|SESSION] / RESET / SHOW / ALTER SYSTEM SET|RESET plexaridb.<name>
#     -c plexaridb.<name>=            (PGOPTIONS, postgres -c)
#     plexaridb.<name> = at the start of a line (postgresql.conf, append_conf)
#     a string literal that is exactly 'plexaridb.<name>' or "plexaridb.<name>"
#   A name starting pdb_ is one of the extension's objects (plexaridb.pdb_nodes),
#   and a literal naming a file (plexaridb.h, .so, .control) or a Helm
#   template is not a setting; both are skipped.
#
# ALLOWED: a name in ALLOWED below, in the file it is listed with -- a test
# that pins the refusal of a name the engine does not define, or a record of
# code that no longer ships.
#
# KNOWN LIMITS: a name assembled at run time (format('plexaridb.%s', ...))
# is not seen.
#
# Exit 0 when clean, 1 with each undefined name and where it is named.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

# name<TAB>file: named on purpose, and only there
ALLOWED=$(cat <<'EOF'
schema_name	test/sql/plexaridb_graph_store.sql
schema_name	test/expected/plexaridb_graph_store.out
max_traversal_dept	test/sql/plexaridb_graph_store.sql
max_traversal_dept	test/expected/plexaridb_graph_store.out
contract_enforcement	test/sql/plexaridb_graph_store.sql
contract_enforcement	test/expected/plexaridb_graph_store.out
max_traversal_depth	test/sql/plexaridb_multigraph.sql
max_traversal_depth	test/expected/plexaridb_multigraph.out
cluster_region	docs/security/enterprise_audit.md
swizzle_node_offset	test/sql/plexaridb_tenant_isolation.sql
swizzle_node_offset	test/expected/plexaridb_tenant_isolation.out
EOF
)

defined=$(git ls-files -z -- '*.c' | xargs -0 perl -0777 -ne '
    while (/DefineCustom(?:Bool|Int|Real|String|Enum)Variable\s*\(\s*"plexaridb\.([A-Za-z0-9_]+)"/g) {
        print "$1\n";
    }' | sort -u)

named=$(git ls-files -z -- . ':!specs' ':!CHANGELOG.md' ':!HISTORY.md' ':!.internal' ':!deploy/helm' \
            ':!scripts/check-settings-defined.sh' |
    xargs -0 perl -ne '
        if ($. == 1 && -B $ARGV) { close ARGV; next; }
        my @n;
        push @n, $1 while /(?:current_setting|set_config|GetConfigOption|SetConfigOption|set_config_option)\s*\(\s*[\x27"]plexaridb\.([A-Za-z0-9_]+)/gi;
        push @n, $1 while /\b(?:SET(?:\s+LOCAL|\s+SESSION)?|RESET|SHOW|ALTER\s+SYSTEM\s+(?:SET|RESET))\s+plexaridb\.([A-Za-z0-9_]+)/gi;
        push @n, $1 while /-c\s*[\x27"]?plexaridb\.([A-Za-z0-9_]+)\s*=/g;
        push @n, $1 while /^\s*[\x27"]?plexaridb\.([A-Za-z0-9_]+)\s*=/g;
        push @n, $1 while /(?<![\w.])[\x27"]plexaridb\.([a-z][a-z0-9_]*)[\x27"]/g;
        for my $name (@n) {
            next if $name =~ /^_?pdb_/ || $name =~ /^(h|so|control|sql)$/;
            print "$name\t$ARGV\t$.\n";
        }
        close ARGV if eof;' | sort -u)

bad=$(DEFINED="$defined" ALLOWED="$ALLOWED" awk -F'\t' '
    BEGIN {
        n = split(ENVIRON["DEFINED"], d, "\n"); for (i = 1; i <= n; i++) def[d[i]] = 1
        n = split(ENVIRON["ALLOWED"], a, "\n"); for (i = 1; i <= n; i++) ok[a[i]] = 1
    }
    !($1 in def) && !(($1 "\t" $2) in ok) { printf "  plexaridb.%s  %s:%s\n", $1, $2, $3 }
' <<<"$named")

if [ -n "$bad" ]; then
    echo "check-settings-defined: a plexaridb setting named but not defined -- define it in runtime/guc/plexaridb_guc.c, or remove the name:"
    echo "$bad"
    exit 1
fi
echo "check-settings-defined: every plexaridb setting the tree names is one the engine defines ($(wc -l <<<"$defined") defined)"
