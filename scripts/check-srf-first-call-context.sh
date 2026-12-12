#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-srf-first-call-context.sh -- a set-returning function builds its row
# descriptor in the multi-call memory context.
#
# THE CLASS
#
# A set-returning function's first call stores a row descriptor in
# funcctx->tuple_desc, and every later call forms a row from it.  The first
# call's own memory context is reset when that call returns, so a descriptor
# built there is freed before the second call reads it.  BlessTupleDesc()
# does not copy: it registers the descriptor it is given and returns it.
# Two shapes of the mistake:
#
#   - get_call_result_type() or CreateTemplateTupleDesc() called before the
#     switch into funcctx->multi_call_memory_ctx, or after the switch back;
#   - SPI_finish() called inside the multi-call section of a function that
#     connected to SPI before entering it.  SPI_finish() makes current the
#     context that was current at SPI_connect(), the first call's own, and
#     deletes SPI's, which is the one the function saved at its switch; the
#     descriptor built next is in the wrong context and the switch "back"
#     makes a deleted context current.
#
# A PostgreSQL built without assertions leaves freed memory unchanged often
# enough that such a function seems to work.
#
# THE RULE
#
# In src/ and enterprise/, inside a first-call section (SRF_FIRSTCALL_INIT
# to SRF_PERCALL_SETUP):
#
#   1. get_call_result_type(), CreateTemplateTupleDesc() and
#      CreateTupleDescCopy() are called while funcctx->multi_call_memory_ctx
#      (or a variable assigned from it) is the current context;
#   2. where SPI was connected before the switch into that context, the
#      statement after SPI_finish() is another switch into it that saves the
#      context it leaves.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re, subprocess, sys

files = subprocess.check_output(["git", "ls-files", "src/*.c", "enterprise/*.c"],
                                text=True).split()
MULTI = r"funcctx->multi_call_memory_ctx"
alias = re.compile(r"(\w+)\s*=\s*" + MULTI + r"\s*;")
switch = re.compile(r"(?:(\w+)\s*=\s*)?MemoryContextSwitchTo\(\s*([\w>-]+)\s*\)")
descriptor = re.compile(r"\b(get_call_result_type|CreateTemplateTupleDesc|CreateTupleDescCopy)\(")
bad = []
descriptors = closes = 0
for path in files:
    lines = open(path, errors="replace").read().split("\n")
    first = False           # inside a first-call section
    inside = False          # the multi-call context is current
    connected = False       # SPI is connected
    spi_outside = False     # ... and was connected before the switch in
    saved = None            # the variable the switch in saved the old context to
    names = {MULTI}
    for i, line in enumerate(lines):
        if re.match(r"^\w[\w\s\*]*\(.*\)\s*$", line) or line.startswith("}"):
            first = inside = connected = spi_outside = False
            saved, names = None, {MULTI}
        if "SRF_FIRSTCALL_INIT" in line:
            first = True
        if "SRF_PERCALL_SETUP" in line:
            first = False
        if not first:
            continue
        m = alias.search(line)
        if m:
            names.add(m.group(1))
        if "SPI_connect" in line:
            connected = True
        m = switch.search(line)
        if m:
            if m.group(2) in names:
                inside, saved, spi_outside = True, m.group(1), connected
            else:
                inside = False
            continue
        if "SPI_finish()" in line and inside and spi_outside:
            closes += 1
            rest = "\n".join(lines[i + 1:i + 12])
            rest = re.sub(r"/\*.*?\*/", "", rest, flags=re.S).strip()
            m = switch.match(rest)
            if not (m and m.group(1) and m.group(2) in names):
                bad.append(f"{path}:{i + 1}: SPI_finish() inside the multi-call section is not "
                           f"followed by a switch back into funcctx->multi_call_memory_ctx")
                inside = False
            spi_outside = False
            continue
        m = descriptor.search(line)
        if m:
            descriptors += 1
            if not inside:
                bad.append(f"{path}:{i + 1}: {m.group(1)}() builds the row descriptor outside "
                           f"funcctx->multi_call_memory_ctx")
for b in bad:
    print(b)
if bad:
    sys.exit(1)
print(f"check-srf-first-call-context: {descriptors} row descriptors built in the multi-call "
      f"context, {closes} of them after an SPI_finish() that returns to it")
PY
