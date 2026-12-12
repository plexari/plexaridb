# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# StartAfterCrash.pm — start a node whose postmaster the test killed.
#
# kill9 kills the postmaster alone.  Its children leave by themselves, but
# one can still be attached to the shared memory block when the next start
# looks -- a backend whose client has just disconnected, still in its exit
# -- and that start fails: "pre-existing shared memory block ... is still
# in use".  PostgreSQL's own tests retry the start (recovery/t/017_shm.pl);
# so does start_after_crash: a tenth of a second apart, for the suite's
# default timeout, then once more without fail_ok, which bails out as a
# plain start does.  scripts/check-tap-crash-start.sh holds every TAP test
# to it.

package StartAfterCrash;

use strict;
use warnings;
use Exporter 'import';
use PostgreSQL::Test::Utils;
use Time::HiRes qw(usleep);

our @EXPORT = qw(start_after_crash);

sub start_after_crash
{
	my ($node) = @_;
	my $attempts = 10 * $PostgreSQL::Test::Utils::timeout_default;

	for (1 .. $attempts)
	{
		return 1 if $node->start(fail_ok => 1);
		usleep(100_000);
		# A start that timed out can leave a postmaster behind.
		$node->stop('fast', fail_ok => 1);
	}
	return $node->start;
}

1;
