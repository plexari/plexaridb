#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-masking-views.sh -- property masking holds beside row security.
#
# THE CLASS
#
# Property masks (pdb_apply_property_mask, enterprise/sql/100_rbac.sql)
# are applied by a view a masked tenant reads instead of pdb_nodes.  Two
# ways to build that view each break one of the two guarantees:
#   - a view with the caller's rights (security_invoker) needs the
#     tenant's SELECT on pdb_nodes, and with it the tenant reads the
#     properties unmasked;
#   - a view owned by a superuser, or by the table's owner, reads with
#     rights row security does not bind, and shows every tenant every row.
# The construction that keeps both is an owner-rights security_barrier
# view owned by a role row security binds (the function's comment and
# pdb_masking_view_check).  And the masks themselves must follow both the
# current role and the login role, or SET ROLE drops a login's masks.
#
# THE RULES
#
# 1. Every view over the graph tables (pdb_nodes, pdb_edges,
#    pdb_edges_undirected, pdb_edges_topology, pdb_edge_payload) that SQL
#    or guidance under enterprise/ or docs/ creates is either
#      - security_invoker, and applies no mask; or
#      - WITH (security_barrier), with an ALTER VIEW ... OWNER TO naming a
#        role in the same block (within the lines that follow it).
#    A listed exemption gives its reason; one matching no view fails.
# 2. Each mask function -- pdb_apply_property_mask (nodes),
#    pdb_apply_relationship_mask and pdb_apply_relationship_weight
#    (relationships) -- is not SECURITY DEFINER, reads the masks through
#    pdb_my_property_masks, and reads only the masks of its own kind, so a
#    label and a relationship type of the same name keep their masks apart.
# 3. pdb_my_property_masks keys the masks on both current_user and
#    session_user.
# Rules 2 and 3 read enterprise/sql/100_rbac.sql and apply where it is; a
# tree that holds only the core is held to rule 1.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import os
import re
import subprocess
import sys

# view name -> why it may read the graph tables without the construction
EXEMPT = {}

GRAPH = re.compile(r"(?<![\w$])(?:plexaridb\.)?(pdb_nodes|pdb_edges_undirected|pdb_edges_topology"
                   r"|pdb_edge_payload|pdb_edges)(?!\w)")
VIEW = re.compile(r"CREATE\s+(?:OR\s+REPLACE\s+)?(?:TEMP(?:ORARY)?\s+)?(?:RECURSIVE\s+)?"
                  r"(?:MATERIALIZED\s+)?VIEW\s+(?:IF\s+NOT\s+EXISTS\s+)?"
                  r"(?:([A-Za-z_]\w*)\.)?([A-Za-z_]\w*)\s*(?:\([^)]*\)\s*)?"
                  r"(WITH\s*\(([^)]*)\))?\s*AS\b", re.I)
# An owner that row security does not bind, named in the guidance itself.
UNBOUND_OWNER = re.compile(r"^(postgres|current_user|session_user|current_role)$", re.I)
OFF = r"\s*=\s*(?:false|off|0|no)\b"
OWNER_LINES = 30

files = subprocess.run(["git", "ls-files", "enterprise/sql/*.sql", "enterprise/docs", "docs"],
                       capture_output=True, text=True, check=True).stdout.split()
files = [f for f in files if f.endswith((".sql", ".md", ".mdx"))
         and not f.startswith("docs/src/content/docs/reference/")]

bad = []
used = set()
views = 0
for path in files:
    with open(path, encoding="utf-8", errors="replace") as f:
        text = f.read()
    for m in VIEW.finditer(text):
        name = m.group(2)
        semi = text.find(";", m.end())
        body = text[m.end():semi if semi >= 0 else len(text)]
        if not GRAPH.search(body):
            continue
        views += 1
        line = text.count("\n", 0, m.start()) + 1
        if name in EXEMPT:
            used.add(name)
            continue
        opts = (m.group(4) or "").lower()
        masks = re.search(r"pdb_apply_(property_mask|relationship_mask|relationship_weight)", body)
        if "security_invoker" in opts and not re.search(r"security_invoker" + OFF, opts):
            if masks:
                bad.append(f"{path}:{line}: view {name} applies the property mask with the caller's "
                           "rights: the caller then needs SELECT on the table and reads it unmasked")
            continue
        if "security_barrier" not in opts or re.search(r"security_barrier" + OFF, opts):
            bad.append(f"{path}:{line}: view {name} reads the graph tables with its owner's rights "
                       "and is not WITH (security_barrier)")
        after = "\n".join(text[m.start():].split("\n")[:OWNER_LINES])
        om = re.search(r"ALTER\s+VIEW\s+(?:[A-Za-z_]\w*\.)?" + re.escape(name)
                       + r"\s+OWNER\s+TO\s+\"?([A-Za-z_]\w*)", after, re.I)
        if not om:
            bad.append(f"{path}:{line}: view {name} reads the graph tables with its owner's rights "
                       "and its block names no ALTER VIEW ... OWNER TO a role row security binds")
        elif UNBOUND_OWNER.match(om.group(1)):
            bad.append(f"{path}:{line}: view {name} is handed to {om.group(1)}, an owner row "
                       "security does not bind")

RBAC = "enterprise/sql/100_rbac.sql"


def mask_rules(rbac):
    """Rules 2 and 3, over the text of the file that defines the mask functions."""
    # Each mask function, and the kind of mask it reads.
    MASK_FUNCTIONS = {"pdb_apply_property_mask": "node",
                      "pdb_apply_relationship_mask": "relationship",
                      "pdb_apply_relationship_weight": "relationship"}
    for fname, kind in MASK_FUNCTIONS.items():
        defs = list(re.finditer(r"CREATE\s+OR\s+REPLACE\s+FUNCTION\s+" + fname + r"\s*\((.*?)\$\$(.*?)\$\$"
                                r"([^;]*);", rbac, re.S | re.I))
        if not defs:
            bad.append(f"{RBAC}: {fname} is missing -- has it moved?")
        for fm in defs:
            header = fm.group(1) + fm.group(3)
            if re.search(r"\bSECURITY\s+DEFINER\b", header, re.I):
                bad.append(f"{RBAC}: {fname} is SECURITY DEFINER: current_user inside is "
                           "its owner, so the masks cannot follow the caller's role")
        reading = [fm for fm in defs if re.search(r"\bpdb_my_property_masks\b", fm.group(2))]
        if defs and not reading:
            bad.append(f"{RBAC}: {fname} does not read the masks through pdb_my_property_masks")
        for fm in reading:
            if not re.search(r"\bkind\s*=\s*'" + kind + r"'", fm.group(2)):
                bad.append(f"{RBAC}: {fname} does not keep to the masks of kind '{kind}': a "
                           "label and a relationship type of the same name would share masks")
        for path in files:
            if not path.endswith(".sql"):
                continue
            with open(path, encoding="utf-8", errors="replace") as f:
                if re.search(r"ALTER\s+FUNCTION\s+(?:\w+\.)?" + fname + r"\b[^;]*\bSECURITY\s+DEFINER",
                             f.read(), re.I):
                    bad.append(f"{path}: an ALTER FUNCTION makes {fname} SECURITY DEFINER")
    vm = re.search(r"CREATE\s+OR\s+REPLACE\s+VIEW\s+pdb_my_property_masks\b(.*?);", rbac, re.S | re.I)
    if not vm:
        bad.append(f"{RBAC}: the view pdb_my_property_masks is missing -- has it moved?")
    else:
        if not re.search(r"WITH\s*\(\s*security_barrier\s*\)", vm.group(0), re.I):
            bad.append(f"{RBAC}: pdb_my_property_masks is not WITH (security_barrier): a caller's "
                       "condition could see other roles' masks")
        for who in ("current_user", "session_user"):
            if not re.search(r"\b" + who + r"\b", vm.group(1)):
                bad.append(f"{RBAC}: pdb_my_property_masks does not key the masks on {who}: "
                           + ("SET ROLE would not add the new role's masks" if who == "current_user"
                              else "SET ROLE to a role with fewer masks would drop the login's masks"))


# The mask functions are the enterprise extension's: rules 2 and 3 apply
# where its SQL is, and rule 1 everywhere.
have_rbac = os.path.isfile(RBAC)
if have_rbac:
    with open(RBAC, encoding="utf-8") as f:
        mask_rules(f.read())

for k in sorted(set(EXEMPT) - used):
    bad.append(f"EXEMPT lists {k}, which no longer reads the graph tables: remove it")

if bad:
    print("check-masking-views: FAIL -- property masking would not hold beside row security")
    for b in bad:
        print("  " + b)
    print("Build masking views as pdb_apply_property_mask's comment says "
          "(enterprise/sql/100_rbac.sql), and key the masks on both roles.")
    sys.exit(1)
print(f"check-masking-views: OK -- {views} views over the graph tables, "
      + ("the mask keyed on both roles" if have_rbac
         else "no enterprise/ in this tree, so no mask functions to check"))
PY
