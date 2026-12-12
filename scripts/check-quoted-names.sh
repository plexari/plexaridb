#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-quoted-names.sh -- a name a schema or admin command stores is the
# name, without its backticks.
#
# THE CLASS
#
# Cypher quotes a name with backticks (`my constraint`).  A parser that
# reads a CREATE CONSTRAINT's or DROP INDEX's name as the token's raw text
# stores a quoted name with its backticks: SHOW CONSTRAINTS answers "`c`",
# DROP CONSTRAINT c does not find it, and a create statement read back
# from SHOW does not re-create the same constraint.  ident_value() removes
# the quotes and undoubles a doubled backtick, as every other name read
# does.
#
# THE RULE
#
# In src/query/cypher/cypher_parser.c, a value assigned to a constraint,
# index, database, graph or procedure name is never a token's raw text:
# no token_to_string(...) and no `text` local (the raw text) on the right
# of `<x>_name =`.
#
# Pass a repository root to check another tree (the teeth do).
set -u
root="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

python3 - "$root" <<'PY'
import os, re, sys

root = sys.argv[1]
P = "src/query/cypher/cypher_parser.c"
src = open(os.path.join(root, P), encoding="utf-8").read()
src = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), src, flags=re.S)
bad = []
ASSIGN = re.compile(r"\b(?:\w+->)?(constraint_name|index_name|db_name|graph_name|procedure_name)"
                    r"\s*=\s*([^;]*);")
for m in ASSIGN.finditer(src):
    rhs = m.group(2)
    if "token_to_string(" in rhs or re.search(r"(^|\()\s*text\s*(\)|$)", rhs.strip()):
        line = src.count("\n", 0, m.start()) + 1
        bad.append(f"{P}:{line}: {m.group(1)} takes a token's raw text ({rhs.strip()}); "
                   "use ident_value(), which removes the backticks")
if bad:
    print("check-quoted-names: a quoted name would keep its backticks:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-quoted-names: OK (every stored command name read through ident_value)")
PY
