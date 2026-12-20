#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# source-digest.sh -- one hash over the C sources the engine's shared library
# is built from: every .c, .h and .inc file under src/, by path and content.
#
# The image build records it beside the library (docker/Dockerfile), and
# scripts/check-bench-schema-drift.sh compares that record with this tree's.
# A file's modification time says when it was written to this disk, which a
# fresh checkout sets to now; the content says whether the library was built
# from it.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

find src -type f \( -name '*.c' -o -name '*.h' -o -name '*.inc' \) -print0 \
    | LC_ALL=C sort -z \
    | xargs -0 sha256sum \
    | sha256sum \
    | cut -d' ' -f1
