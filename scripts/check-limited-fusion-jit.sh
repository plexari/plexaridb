#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# The fused scan and hop composes one SQL statement for a labeled scan and
# its hop, and SPI plans that statement on every call.  When the statement
# carries a pushed-down LIMIT it is built to stop early, and PostgreSQL's
# just-in-time compilation -- asked for whenever the planner's estimate of
# the whole statement is high -- costs it several hundred milliseconds a
# call for a run of a few.  So:
#   - the limited statement is run through spi_execute_without_jit(), and
#     a plain SPI_execute in the fusion stays behind the same test's else;
#   - that function switches jit off as a saved setting and restores it.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - src/query/cypher/cypher_exec_traverse.c <<'PY'
import re, sys

path = sys.argv[1]
src = open(path).read()
bad = []

def body_of(name):
    m = re.search(r"^" + name + r"\([^)]*\)\n\{\n(.*?)^\}", src, re.S | re.M)
    return m.group(1) if m else ""

fusion = body_of("try_scan_expand_fusion")
if not fusion:
    bad.append(f"{path}: try_scan_expand_fusion not found")
guarded = re.search(
    r"if \(exp->limit_hint > 0 && !exp->dedup_hint\)\s*\n\s*ret = spi_execute_without_jit\(sql\.data, spi_limit\);"
    r"\s*\n\s*else\s*\n\s*ret = SPI_execute\(sql\.data, true, spi_limit\);", fusion)
if not guarded:
    bad.append(f"{path}: the fused statement with a LIMIT is not run with just-in-time compilation off")
if len(re.findall(r"\bSPI_execute\s*\(", fusion)) != 1:
    bad.append(f"{path}: try_scan_expand_fusion runs a statement outside the limit test")
helper = body_of("spi_execute_without_jit")
if not re.search(r'set_config_option\("jit", "off",[^;]*GUC_ACTION_SAVE', helper, re.S):
    bad.append(f"{path}: spi_execute_without_jit does not switch jit off as a saved setting")
if not re.search(r"NewGUCNestLevel\(\).*SPI_execute\(.*AtEOXact_GUC\(true, nest\)", helper, re.S):
    bad.append(f"{path}: spi_execute_without_jit does not restore the setting after the statement")

if bad:
    print("check-limited-fusion-jit: FAILED")
    print("\n".join(bad))
    sys.exit(1)
print("check-limited-fusion-jit: the fused scan and hop plans its limited statement "
      "with just-in-time compilation off, and restores the setting")
PY
