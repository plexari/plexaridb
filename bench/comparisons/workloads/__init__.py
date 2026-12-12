# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# PlexariDB Professional Benchmark Workloads

# Import all workload modules for automatic discovery
from . import pagerank
from . import centrality
from . import traversal
from . import community
from . import real_world
from . import ldbc_snb

__all__ = [
    'pagerank',
    'centrality',
    'traversal',
    'community',
    'real_world',
    'ldbc_snb',
]