#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# The security playbook (docs/security/playbook.md) describes classes of
# vulnerability, each in a section whose heading opens with an identifier of
# the form SEC-nn.  Scripts, the review instructions, tests and other
# documents point a reviewer at a class by that identifier.  A class that is
# removed or renumbered leaves those pointers naming nothing, and a reviewer
# sent to a section that is not there reviews nothing.
#
# This check fails when a tracked file names an identifier that has no
# section in the playbook, and when a section has no row in the table at the
# head of the playbook or a row has no section.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
PLAYBOOK=docs/security/playbook.md

sections=$(sed -n 's/^## \(SEC-[0-9][0-9]*[a-z]\{0,1\}\) .*/\1/p' "$PLAYBOOK" | sort -u)
rows=$(sed -n 's/^| \(SEC-[0-9][0-9]*[a-z]\{0,1\}\) |.*/\1/p' "$PLAYBOOK" | sort -u)
[ -n "$sections" ] || { echo "check-playbook-classes: $PLAYBOOK has no class section"; exit 1; }

fail=0
only_rows=$(comm -23 <(echo "$rows") <(echo "$sections"))
only_sections=$(comm -13 <(echo "$rows") <(echo "$sections"))
if [ -n "$only_rows" ]; then
    echo "check-playbook-classes: the table in $PLAYBOOK lists classes with no section:"
    echo "$only_rows" | sed 's/^/  /'
    fail=1
fi
if [ -n "$only_sections" ]; then
    echo "check-playbook-classes: sections of $PLAYBOOK missing from its table:"
    echo "$only_sections" | sed 's/^/  /'
    fail=1
fi

# The changelog and the recorded surface of a release describe the past.
# This check and the test that plants a missing class to prove it name
# identifiers that are not classes.
named=$(git grep -n -I -o -E 'SEC-[0-9]+[a-z]?' -- . \
            ':!CHANGELOG.md' ':!sql/generated/released_surface.txt' \
            ':!scripts/check-playbook-classes.sh' ':!scripts/check-rule-teeth.sh' || true)
bad=""
while IFS= read -r line; do
    [ -n "$line" ] || continue
    id=${line##*:}
    grep -qxF -- "$id" <<< "$sections" || bad+="$line"$'\n'
done <<< "$named"
if [ -n "$bad" ]; then
    echo "check-playbook-classes: these lines name a class that has no section in $PLAYBOOK:"
    printf '%s' "$bad" | sed 's/^/  /'
    fail=1
fi

[ "$fail" = 0 ] || exit 1
echo "check-playbook-classes: OK ($(echo "$sections" | wc -l) classes, each with a section and a table row; every identifier named in the tree is one of them)"
