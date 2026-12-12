# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Every graph algorithm over 5,000 nodes with four edges a node, under a 1 s statement_timeout (AlgoSweep.pm).

use strict;
use warnings;
use FindBin;
use lib "$FindBin::RealBin/../perl";
use AlgoSweep;
use Test::More;

algo_sweep_phase('dense');
done_testing();
