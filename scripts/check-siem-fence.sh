#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-siem-fence.sh -- the audit pull decides its fence without a race.
#
# The pull ships audit rows up to its endpoint's fence once no transaction
# of this database below the fence is running.  It tells databases apart
# by matching its snapshot's running transactions to pg_stat_activity, and
# a transaction that ends between the snapshot and that read matches
# nothing.  Asking the view again runs the same race, and under load a
# pull came back empty though nothing of its database was running.  So:
#   - the pull calls pdb_siem_fence_blockers once, taking every blocker;
#   - what matched nothing is asked about again only against a new
#     snapshot's running list, with no view read;
#   - the pull is not declared STABLE or IMMUTABLE, since the second ask
#     needs a snapshot of its own.
# The public tree carries no enterprise/ and has nothing to check.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
[ -d enterprise ] || { echo "check-siem-fence: no enterprise/ here; nothing to check"; exit 0; }

python3 - enterprise/sql/400_audit_siem.sql <<'PY'
import re, sys

path = sys.argv[1]
src = open(path, encoding="utf-8").read()
bad = []
m = re.search(r"CREATE OR REPLACE FUNCTION pdb_siem_pending_batch\((.*?)^AS \$\$(.*?)^END;?\s*\$\$;", src, re.S | re.M)
if not m:
    bad.append(f"{path}: pdb_siem_pending_batch not found")
else:
    head, body = m.group(1), m.group(2)
    code = re.sub(r"--[^\n]*", "", body)
    if re.search(r"\b(STABLE|IMMUTABLE)\b", head):
        bad.append(f"{path}: pdb_siem_pending_batch is not VOLATILE; its second ask needs a snapshot of its own")
    if len(re.findall(r"\bpdb_siem_fence_blockers\s*\(", code)) != 1:
        bad.append(f"{path}: the pull asks pdb_siem_fence_blockers other than once; "
                   "a second read of the views runs the race again")
    if re.search(r"pdb_siem_fence_blockers\s*\([^)]*\)[^;]*\bLIMIT\b", code, re.S):
        bad.append(f"{path}: the pull takes one blocker of the list, not all")
    again = re.search(r"FROM unnest\(v_bxids\).*?pg_snapshot_xip\(pg_current_snapshot\(\)\)", code, re.S)
    if not again:
        bad.append(f"{path}: the unmatched blockers are not asked about again against a new snapshot")
    if re.search(r"\bpg_stat_activity\b|\bpg_prepared_xacts\b", code):
        bad.append(f"{path}: the pull reads a process view itself; only pdb_siem_fence_blockers may")
if bad:
    print("check-siem-fence: FAILED")
    print("\n".join(bad))
    sys.exit(1)
print("check-siem-fence: the pull takes every blocker once and asks about the unmatched "
      "ones again without the views")
PY
