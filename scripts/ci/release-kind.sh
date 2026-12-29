#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# release-kind.sh TAG -- how GitHub is to list the release of TAG: prints the
# option for `gh release create`.  Standard input holds the tags already
# released, one a line, pre-releases left out.
#
#   --prerelease     a version with a hyphen, such as v0.2.0-rc.1
#   --latest         the highest version
#   --latest=false   a fix to an older version
#
# Installers and the container image's `latest` tag follow the release GitHub
# calls the latest, so it has to be the highest version and not the newest
# date.  scripts/check-release-script.sh holds this to its cases.
set -euo pipefail
tag=$1
[[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-.+)?$ ]] || { echo "release-kind: $tag is not a version tag" >&2; exit 1; }
released=$(cat)
if [[ "$tag" == *-* ]]; then
    echo --prerelease
elif [ "$(printf '%s\n' "$released" "$tag" | sort -V | tail -n 1)" = "$tag" ]; then
    echo --latest
else
    echo --latest=false
fi
