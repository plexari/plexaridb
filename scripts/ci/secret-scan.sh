#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Scan the full git history for secrets with gitleaks, in a container,
# under .gitleaks.toml.  usage: scripts/ci/secret-scan.sh [repo-dir]
# Exits non-zero on any finding the configuration does not allowlist.
set -euo pipefail
repo="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
image="zricethezav/gitleaks:v8.30.1"
docker run --rm -v "$repo":/repo "$image" \
    detect --source /repo --config /repo/.gitleaks.toml --no-banner --redact
