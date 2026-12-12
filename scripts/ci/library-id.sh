#!/bin/sh
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# library-id.sh -- one hash over the installed plexaridb library and, where
# it is installed, the enterprise one.  Runs inside a server's container
# (docker exec <container> sh /plexaridb/scripts/ci/library-id.sh).  The
# regress template carries it as a stamp (test/run_regress.sh), and a
# database cloned from the template compares it with the library installed
# now: a template made by another build may lack a table or a function the
# installed library expects.
set -eu
cd "$(pg_config --pkglibdir)"
if [ -f plexaridb_enterprise.so ]; then
    cat plexaridb.so plexaridb_enterprise.so
else
    cat plexaridb.so
fi | sha256sum | cut -c1-64
