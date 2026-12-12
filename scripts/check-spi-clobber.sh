#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-spi-clobber.sh — no SPI call between an execute and its reads.
#
# THE CLASS
#
# Every SPI_execute* call REPLACES the global SPI_tuptable and
# SPI_processed.  Running ANY SPI command -- a bare SET LOCAL restore
# included -- between executing a statement and reading its results
# silently swaps the result set for the later command's (usually empty)
# one.  The failure is hard to diagnose: a SELECT that produced rows
# arrives as zero rows, which reads as planner or index corruption, not
# as a two-line ordering mistake.  A setting restored with SET between a
# statement and the read of its rows is the usual form.  A comment at one
# site naming the trap does not protect the next site; this check does.
#
# WHAT IT FLAGS
#
# A read of SPI_tuptable / SPI_processed / SPI_getvalue / SPI_getbinval
# whose nearest preceding SPI_execute* (in the same function, linear
# scan) is a SET/RESET/utility command.  A `return` or `break` between
# the utility execute and the read clears the pairing -- that is the
# early-exit restore arm, which never reaches the read at runtime.
#
# False positives are possible in principle (goto-heavy flow); if one
# appears, restructure so the restore follows the reads -- the fix the
# rule wants -- rather than annotating around it.
#
# THE INDIRECT FORM
#
# A loop that walks a result set through the globals (its bound reads
# SPI_processed, or its body indexes SPI_tuptable->vals with the loop's
# own variable) must not evaluate a Cypher expression or run a plan in
# its body: a pattern comprehension, an EXISTS/COUNT subquery or a
# procedure in that expression runs its own statement and replaces both
# globals for the next iteration: the loop then reads the inner
# statement's rows as its own (a crash when it takes them for edges, or
# a wrong count from nested pattern comprehensions).  Such a loop fails
# here; the fix is to take the result into locals right
# after the execute (SPITupleTable *tt = SPI_tuptable; uint64 nrows =
# SPI_processed;) and read only those.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re, glob, sys
bad=[]
for f in glob.glob('src/**/*.c', recursive=True):
    lines=open(f, errors='replace').read().split('\n')
    last=None  # (lineno, was_utility)
    for i,ln in enumerate(lines,1):
        m=re.search(r'\bSPI_(execute|execute_plan|execute_with_args|exec)\s*\(\s*"?([^,")]*)', ln)
        if m:
            arg=m.group(2).strip()
            last=(i, bool(re.match(r'(SET|RESET|ANALYZE|TRUNCATE|DROP|CREATE|VACUUM|EXPLAIN|DISCARD)\b', arg)))
        elif re.search(r'^\s*(return\b|break;)', ln):
            last=None
        elif last and last[1] and re.search(r'SPI_(tuptable|processed|getvalue|getbinval)', ln):
            bad.append((f, last[0], i, lines[last[0]-1].strip()[:72]))
            last=None
# The indirect form: a loop over a result set read through the globals
# whose body evaluates an expression or runs a plan.
EVAL = re.compile(r'\b(cypher_eval_expr\w*|cypher_exec_plan)\s*\(')
loops = []
for f in sorted(glob.glob('src/**/*.c', recursive=True)):
    lines = open(f, errors='replace').read().split('\n')
    for i, ln in enumerate(lines):
        m = re.match(r'\s*(for|while)\s*\((.*)', ln)
        if not m:
            continue
        j, hdr = i, ln
        while '{' not in lines[j] and not lines[j].rstrip().endswith(';') and j + 1 < len(lines):
            j += 1
            hdr += lines[j]
        if '{' not in lines[j]:
            continue
        hdr = hdr[:hdr.index('{')]
        depth, end = 0, j
        for k in range(j, len(lines)):
            depth += lines[k].count('{') - lines[k].count('}')
            if depth == 0:
                end = k
                break
        body = '\n'.join(lines[j:end + 1])
        var = re.match(r'\s*for\s*\(\s*(?:\w+\s+)?(\w+)\s*=', ln)
        walks = 'SPI_processed' in hdr or (
            var and re.search(r'SPI_tuptable->vals\[\s*%s\s*\]' % re.escape(var.group(1)), body))
        if walks and EVAL.search(body):
            loops.append((f, i + 1))
if loops:
    print("SPI RESULT CLOBBER (indirect): these loops walk a result through")
    print("SPI_tuptable/SPI_processed while their body evaluates an expression or")
    print("runs a plan, which can execute its own statement and replace both:\n")
    for f, n in loops:
        print(f"  {f}:{n}")
    print("\nTake the result into locals right after the execute and read only those.")
    if not bad:
        sys.exit(1)
if bad:
    print("SPI RESULT CLOBBER: these reads are served by a SET/utility execute,")
    print("not by the data statement the code believes it is reading:\n")
    for f,e,r,txt in bad:
        print(f"  {f}:{r}  (nearest execute at :{e} is: {txt})")
    print("\nMove the SET/utility call to AFTER the results are consumed.")
    sys.exit(1)
print("check-spi-clobber: clean — every SPI result read is served by a data statement")
PY
