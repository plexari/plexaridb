#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-fused-cap-steps-aside.sh -- the fused scan and hop does not refuse
# a result another tier returns whole.
#
# THE CLASS
#
# A labelled scan and its hop run as one SQL statement, which
# materializes its rows and so is capped (a hundred times
# plexaridb.cypher_supernode_degree_cap); a cap refuses, never shortens.
# But that statement is one tier of several: with the store's topology in
# use the hop's own tiers answer, from the store at any size where it can
# serve the hop, else per source under the setting itself.  Refusing
# there made `MATCH (a:L)-[:T]->(b:L) RETURN ...` an error on any graph
# with more relationships of the type than the cap, with a hint naming a
# setting that was already on.
#
# THE RULE
#
# In try_scan_expand_fusion, a result past the cap returns NULL (the next
# tier) when plexaridb_expand_csr_topology is on, its rows freed, before
# cap_truncation_refuse is reached; the refusal stays for the store's
# topology off.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
python3 - src/query/cypher/cypher_exec_traverse.c <<'PY'
import re, sys

path = sys.argv[1]
src = re.sub(r"/\*.*?\*/", "", open(path, encoding="utf-8").read(), flags=re.S)
m = re.search(r"^try_scan_expand_fusion\(.*?^}", src, re.S | re.M)
if not m:
    print(f"check-fused-cap-steps-aside: FAILED\n{path}: try_scan_expand_fusion not found")
    sys.exit(1)
body = re.sub(r"\s+", " ", m.group(0))
aside = ("if (ret == SPI_OK_SELECT && fusion_cap_rows > 0 && SPI_processed > (uint64) fusion_cap_rows && "
         "plexaridb_expand_csr_topology) { SPI_freetuptable(SPI_tuptable); pfree(sql.data); return NULL; }")
refuse = "cap_truncation_refuse(SPI_processed, fusion_cap_rows,"
i, j = body.find(aside), body.find(refuse)
bad = []
if j < 0:
    bad.append(f"{path}: try_scan_expand_fusion no longer refuses past its cap with the store's topology off")
if i < 0 or (j >= 0 and i > j):
    bad.append(f"{path}: try_scan_expand_fusion refuses past its cap before it steps aside for the "
               "tiers that read the store")
if bad:
    print("check-fused-cap-steps-aside: FAILED")
    print("\n".join(bad))
    sys.exit(1)
print("check-fused-cap-steps-aside: past its cap the fused scan and hop steps aside where the store answers")
PY
