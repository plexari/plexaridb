#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-runtime-images.sh -- the production images carry what a database
# they create needs.
#
# THE CLASS
#
# The extension's install script creates the default modules, but the
# optional modules (sql/modules/optional) are files outside the extension:
# an image that copies only the extension and its SQL ignores
# PDB_OPTIONAL_MODULES.  An image that does not preload the extension
# refuses every graph write.  The extension also links the OpenMP runtime,
# which the image must carry.
#
# WHAT IT CHECKS (docker/Dockerfile, stages runtime and alpine-runtime)
#
#  1. sql/modules/optional and scripts/load_runtime_modules.sh are copied
#     in, and the first-init hooks docker/initdb/01-plexaridb.sql and
#     docker/initdb/02-load-modules.sh go to /docker-entrypoint-initdb.d/.
#  2. postgresql.conf.sample preloads plexaridb.
#  3. pgvector and the OpenMP runtime are in the image (runtime: the
#     postgresql-16-pgvector and libgomp1 packages; alpine-runtime: vector.so
#     and libgomp).
#  4. No upgrade-check script is written.
#  5. The hooks create the extension, vector and the audit log, and run
#     the loader on the directory the image copied the optional modules to.
#
#  6. The images start through docker/entrypoint.sh, which starts the Bolt
#     server that checks no credentials only when PLEXARIDB_BOLT asks for
#     it, and carry LICENSE and NOTICE.
#  7. The release workflow builds the published image for x86-64-v3 and
#     armv8-a, not for the build machine's own processor (the Dockerfile's
#     default, which crashes on one that lacks an instruction it has).
#  8. The packages the workflow installs beside the image it is about to
#     publish are held to their hashes (test/readme/requirements.txt).
#
# scripts/ci/runtime-image-check.sh builds both and checks a fresh volume.
# Pass a repository root to check another tree.  Exit 0 when clean, 1
# otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 -I - <<'PY'
import re, sys

D = "docker/Dockerfile"
text = open(D, encoding="utf-8").read()
stages = {}
for m in re.finditer(r"^FROM\s+\S+\s+AS\s+([\w-]+)\s*$", text, re.M):
    stages[m.group(1)] = m.end()
order = sorted(stages.items(), key=lambda kv: kv[1])
bodies = {}
for i, (name, start) in enumerate(order):
    end = order[i + 1][1] if i + 1 < len(order) else len(text)
    nxt = text.rfind("\nFROM", start, end)
    bodies[name] = text[start:nxt if nxt > start else end]

bad = []
ENTRY = [
    (r'COPY docker/entrypoint\.sh /usr/local/bin/plexaridb-entrypoint\.sh\nENTRYPOINT \["plexaridb-entrypoint\.sh"\]\nCMD \["postgres"\]',
     "starts through docker/entrypoint.sh"),
    (r"COPY LICENSE NOTICE /usr/share/doc/plexaridb/", "carries the licence and the notices"),
]
NEEDS = {
    "runtime": [
        (r"COPY --from=\S+ /plexaridb/sql/modules/optional /opt/plexaridb/sql/modules/optional\s", "copies sql/modules/optional"),
        (r"COPY --from=\S+ /plexaridb/scripts/load_runtime_modules\.sh /opt/plexaridb/scripts/", "copies the loader"),
        (r"COPY docker/initdb/01-plexaridb\.sql docker/initdb/02-load-modules\.sh /docker-entrypoint-initdb\.d/", "installs the first-init hooks"),
        (r"shared_preload_libraries = 'plexaridb'\" >> /usr/share/postgresql/postgresql\.conf\.sample", "preloads plexaridb"),
        (r"postgresql-16-pgvector", "installs pgvector"),
        (r"libgomp1", "installs the OpenMP runtime"),
        *ENTRY,
    ],
    "alpine-runtime": [
        (r"COPY --from=\S+ /plexaridb/sql/modules/optional /opt/plexaridb/sql/modules/optional\s", "copies sql/modules/optional"),
        (r"COPY --from=\S+ /plexaridb/scripts/load_runtime_modules\.sh /opt/plexaridb/scripts/", "copies the loader"),
        (r"COPY docker/initdb/01-plexaridb\.sql docker/initdb/02-load-modules\.sh /docker-entrypoint-initdb\.d/", "installs the first-init hooks"),
        (r"shared_preload_libraries = 'plexaridb'\" >> /usr/local/share/postgresql/postgresql\.conf\.sample", "preloads plexaridb"),
        (r"COPY --from=\S+ /usr/local/lib/postgresql/vector\.so", "copies pgvector"),
        (r"apk add --no-cache libgomp", "installs the OpenMP runtime"),
        *ENTRY,
    ],
}
for stage, needs in NEEDS.items():
    body = bodies.get(stage)
    if body is None:
        bad.append(f"{D}: stage {stage} is gone")
        continue
    for pat, what in needs:
        if not re.search(pat, body):
            bad.append(f"{D}: {stage} no longer {what}")
    if "upgrade-check" in body:
        bad.append(f"{D}: {stage} writes an upgrade check nothing runs")

hook1 = open("docker/initdb/01-plexaridb.sql", encoding="utf-8").read()
hook2 = open("docker/initdb/02-load-modules.sh", encoding="utf-8").read()
for pat, what in ((r"^CREATE EXTENSION IF NOT EXISTS plexaridb;", "creates the extension"),
                  (r"^CREATE EXTENSION IF NOT EXISTS vector SCHEMA plexaridb;", "creates vector")):
    if not re.search(pat, hook1, re.M):
        bad.append(f"docker/initdb/01-plexaridb.sql no longer {what}")
if not re.search(r"^\s*/opt/plexaridb/scripts/load_runtime_modules\.sh local \S+ /opt/plexaridb/sql/modules$", hook2, re.M):
    bad.append("docker/initdb/02-load-modules.sh no longer runs the loader on /opt/plexaridb/sql/modules")
if not re.search(r"^\s*-c \"SELECT plexaridb\.pdb_audit_log_create\(\);\"", hook2, re.M):
    bad.append("docker/initdb/02-load-modules.sh no longer creates the audit log")

W = ".github/workflows/release-artifacts.yml"
workflow = open(W, encoding="utf-8").read()
for arch, march in (("amd64", "x86-64-v3"), ("arm64", "armv8-a")):
    if not re.search(rf"arch: {arch}, runner: \S+, march: {march} ", workflow):
        bad.append(f"{W} no longer builds the {arch} image for {march}")
if '--build-arg "MARCH=${{ matrix.march }}"' not in workflow:
    bad.append(f"{W} builds the image for the runner's own processor")
if any("--require-hashes" not in line for line in re.findall(r'^.*\bpip[\d.]*"?\s(?:.*\s)?install\b.*$', workflow, re.M)):
    bad.append(f"{W} installs packages beside the image without their hashes")
entry = open("docker/entrypoint.sh", encoding="utf-8").read()
if not re.search(r'^case "\$\{PLEXARIDB_BOLT:-off\}" in\n    off\) exec docker-entrypoint\.sh "\$@" ;;', entry, re.M):
    bad.append("docker/entrypoint.sh starts the open Bolt server unasked")

if bad:
    print("check-runtime-images: a production image lacks what its databases need:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-runtime-images: ok (runtime, alpine-runtime)")
PY
