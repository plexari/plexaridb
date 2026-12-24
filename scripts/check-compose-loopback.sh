#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-compose-loopback.sh -- the trial environment is reachable from its
# own machine only, unless its user says otherwise.
#
# THE CLASS
#
# docker-compose.yml starts PostgreSQL with a password written in this
# repository and a Bolt server that takes any credentials.  Compose
# publishes a port given without an address on every interface, and Docker's
# rules let it past a host firewall such as ufw, so anyone on the network
# could read and write a visitor's database.
#
# THE RULE
#
# Every published port in docker-compose.yml names its host address as
# ${PDB_BIND_ADDRESS:-127.0.0.1}, in the short form this rule reads.
#
# Usage: scripts/check-compose-loopback.sh [root]   (the root defaults to
# the repository; scripts/check-rule-teeth.sh runs it on a mutated copy)

set -uo pipefail
ROOT="${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 - "$ROOT/docker-compose.yml" <<'PY'
import re
import sys

ports, bad, inside = 0, [], None
for number, line in enumerate(open(sys.argv[1], encoding="utf-8"), 1):
    body = line.strip()
    if not body or body.startswith("#"):
        continue
    indent = len(line) - len(line.lstrip())
    if body.startswith("ports:"):
        inside = indent
        if body != "ports:":
            bad.append(f"line {number}: ports not written one to a line")
        continue
    if inside is None:
        continue
    if indent < inside or (indent == inside and not body.startswith("-")):
        inside = None
        continue
    ports += 1
    if not re.fullmatch(r'- "\$\{PDB_BIND_ADDRESS:-127\.0\.0\.1\}:\$\{\w+:-\d+\}:\d+"', body):
        bad.append(f"line {number}: {body} is not published on ${{PDB_BIND_ADDRESS:-127.0.0.1}}")
if not ports:
    bad.append("no published port found; this rule no longer reads the file")
for b in bad:
    print(f"check-compose-loopback: docker-compose.yml {b}")
if bad:
    sys.exit(1)
print(f"check-compose-loopback: OK ({ports} ports, on 127.0.0.1 unless PDB_BIND_ADDRESS is set)")
PY
