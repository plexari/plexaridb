#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-shared-catalog-callbacks.sh -- a cache never drops what it holds at
# every change to a catalog all databases share.
#
# THE CLASS
#
# pg_authid, pg_auth_members, pg_database and the other shared catalogs are
# one for the whole cluster, so their invalidations reach every backend of
# every database.  A syscache callback on one of them that drops a cache
# outright drops it whenever any session anywhere creates a role, grants
# one or changes a database: the store filter's kept plans went that way,
# so a test asserting their reuse failed whenever a test in another
# database touched a role.
#
# THE RULE
#
# Every CacheRegisterSyscacheCallback on a shared catalog's cache in src/ or
# enterprise/ names a function listed in SETTLED below, with how it limits
# itself to the changes that concern what its cache holds.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re, subprocess, sys

# The syscaches of shared catalogs (pg_authid, pg_auth_members, pg_database,
# pg_tablespace, pg_db_role_setting, pg_shdescription, pg_shseclabel,
# pg_replication_origin, pg_subscription, pg_parameter_acl).
SHARED = {"AUTHOID", "AUTHNAME", "AUTHMEMROLEMEM", "AUTHMEMMEMROLE", "DATABASEOID",
          "TABLESPACEOID", "DBROLESETTING", "REPLORIGIDENT", "REPLORIGNAME",
          "SUBSCRIPTIONOID", "SUBSCRIPTIONNAME", "PARAMETERACLOID", "PARAMETERACLNAME"}
SETTLED = {
    "vis_roles_changed": "cypher_visibility.c: marks the roles unsettled; the next read of "
                         "the invalidation count drops the caches only when a user they were "
                         "filled for now has other attributes or memberships (vis_gen)",
}
errors = []
n = 0
tracked = subprocess.run(["git", "ls-files", "src/*.c", "src/**/*.c", "enterprise/*.c",
                          "enterprise/**/*.c"], capture_output=True, text=True).stdout.split()
for path in sorted(set(tracked)):
    src = open(path, encoding="utf-8", errors="replace").read()
    for m in re.finditer(r"CacheRegisterSyscacheCallback\(\s*(\w+)\s*,\s*(\w+)", src):
        cache, fn = m.group(1), m.group(2)
        if cache not in SHARED:
            continue
        n += 1
        if fn not in SETTLED:
            line = src.count("\n", 0, m.start()) + 1
            errors.append(f"{path}:{line}: {fn} is called at every change to {cache}, a shared "
                          "catalog's cache, in any database; list it in SETTLED with how it limits "
                          "itself to the changes its cache depends on")
if errors:
    print("check-shared-catalog-callbacks: FAIL")
    for e in errors:
        print("  " + e)
    sys.exit(1)
print(f"check-shared-catalog-callbacks: OK ({n} callbacks on shared catalogs, each settled)")
PY
