#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-cdc-consumer-position.sh -- a change-capture consumer's position moves
# only past what it acknowledged.
#
# THE CLASS
#
# A poll that returns a batch and, in the same call, moves the consumer
# group's offset to the newest pending seq_id loses changes: a batch
# smaller than the backlog skips the rest, a transaction that drew a lower
# seq_id and commits later is skipped, and a batch whose answer never
# reaches the consumer is lost.  A commit that accepts any seq_id it is
# given can move the offset past changes nobody received.
#
# THE RULE (sql/modules/optional/cdc.sql)
#
#  1. pdb_cdc_poll reads through _pdb_cdc_read (which returns the changes
#     committed between the two snapshots the feed's state carries)
#     and writes the committed position (feed_state) only in the branch
#     where it returned no change; a batch it returned is only pending.
#  2. pdb_cdc_commit refuses a seq_id other than the pending batch's last.
#  3. pdb_cdc_cleanup keeps a change while a group's committed position does
#     not see its transaction.
#
# The isolation spec cdc_concurrent and the regress test
# plexaridb_write_triggers test the delivery itself.
# Pass a repository root to check another tree.  Exit 0 when clean, 1
# otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 -I - <<'PY'
import re, sys

F = "sql/modules/optional/cdc.sql"
t = open(F, encoding="utf-8").read()
t = re.sub(r"--[^\n]*", "", t)


def body(name):
    m = re.search(r"CREATE OR REPLACE FUNCTION " + name + r"\(.*?AS \$\$(.*?)\$\$", t, re.S)
    return m.group(1) if m else None


bad = []
p = body("pdb_cdc_poll")
if p is None:
    bad.append(f"{F}: pdb_cdc_poll is gone")
else:
    if "_pdb_cdc_read(" not in p:
        bad.append(f"{F}: pdb_cdc_poll must read through _pdb_cdc_read, the feed's snapshot pairs")
    m = re.search(r"IF v_last IS NULL THEN(.*?)ELSE(.*?)END IF;", p, re.S)
    if not m or "feed_state" not in m.group(1) or "feed_state" in m.group(2) \
       or p.count("feed_state =") != 1:
        bad.append(f"{F}: pdb_cdc_poll must move the committed position only when it returned "
                   "no change; a returned batch is pending until pdb_cdc_commit")
c = body("pdb_cdc_commit")
if c is None or not re.search(r"IF p_seq_id IS DISTINCT FROM v_seq THEN\s*RAISE EXCEPTION", c):
    bad.append(f"{F}: pdb_cdc_commit must refuse a seq_id other than the pending batch's last")
k = body("pdb_cdc_cleanup")
if k is None or not re.search(r"NOT EXISTS\s*\(\s*SELECT 1 FROM pdb_cdc_offsets o\s*WHERE NOT "
                              r"pg_visible_in_snapshot\(", k):
    bad.append(f"{F}: pdb_cdc_cleanup must keep a change a group's committed position does not see")

if bad:
    print("check-cdc-consumer-position: a consumer's position can pass an undelivered change:")
    for x in bad:
        print("  " + x)
    sys.exit(1)
print("check-cdc-consumer-position: ok")
PY
