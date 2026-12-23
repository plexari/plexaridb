#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-image-pins.sh -- every stage of docker/Dockerfile that starts from
# PostgreSQL is pinned by digest and refuses an old minor release.  The
# other Dockerfiles in docker/ build test images and are not read here.
#
# THE CLASS
#
# docker/Dockerfile pins its PostgreSQL base images by digest, so a build
# is repeatable.  A digest says nothing a reader can see about the minor
# release it holds, and a pin that is never moved keeps shipping a server
# without the fixes of the minors since.
#
# THE RULE
#
#  1. Every `FROM postgres:` line names a digest.
#  2. Each is followed at once by `ARG PG_MIN_MINOR` and a RUN that reads
#     `postgres --version` and fails below that minor, so the build itself
#     states and checks the oldest minor an image may hold.
#  3. The file sets PG_MIN_MINOR once, before the first stage.
#
# Pass a repository root to check another tree (check-rule-teeth.sh does,
# on a mutated copy).
set -u
root="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

python3 - "$root" <<'PY'
import os, re, sys

root = sys.argv[1]
rel = "docker/Dockerfile"
lines = open(os.path.join(root, rel), encoding="utf-8").read().split("\n")
bad = []
stages = 0
first_from = next((i for i, l in enumerate(lines) if l.startswith("FROM ")), len(lines))
if not any(re.match(r"ARG PG_MIN_MINOR=\d+\s*$", l) for l in lines[:first_from]):
    bad.append(f"{rel}: PG_MIN_MINOR is not set before the first stage")
if sum(1 for l in lines if re.match(r"\s*ARG\s+PG_MIN_MINOR\s*=", l)) != 1:
    bad.append(f"{rel}: PG_MIN_MINOR is given a value more than once: the stages would not all "
               "check the same minor")
for i, l in enumerate(lines):
    if not re.match(r"FROM\s+postgres:", l):
        continue
    stages += 1
    if not re.match(r"FROM\s+postgres:[\w.-]+@sha256:[0-9a-f]{64}\s", l + " "):
        bad.append(f"{rel}:{i + 1}: a PostgreSQL base image is not pinned by digest")
    nxt = lines[i + 1:i + 3]
    if len(nxt) < 2 or nxt[0].strip() != "ARG PG_MIN_MINOR" or not (
            nxt[1].startswith("RUN postgres --version") and "PG_MIN_MINOR" in nxt[1]
            and re.search(r"v\[2\] \+ 0 < min \+ 0\) \{[^}]*exit 1", nxt[1])):
        bad.append(f"{rel}:{i + 1}: the stage does not check the server's minor release "
                   "against PG_MIN_MINOR on its first two lines")
if stages == 0:
    bad.append(f"{rel}: no PostgreSQL stage found: this rule reads nothing")
if bad:
    print("check-image-pins: an image may hold an old PostgreSQL minor unnoticed:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-image-pins: OK ({stages} PostgreSQL stages pinned by digest, each checking its minor)")
PY
