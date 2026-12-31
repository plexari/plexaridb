# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# A PostgreSQL installation in which a test chooses the extension's scripts.
#
# CREATE EXTENSION and ALTER EXTENSION read their scripts from PostgreSQL's
# share directory.  PostgreSQL finds that directory from the place of its own
# binary, so a copy of the binaries beside a copy of the directory reads the
# copy, and the installed files stay as they are.  The library is the
# installed one.

package UpdateInstall;

use strict;
use warnings;
use Exporter 'import';
use File::Basename;
use File::Path qw(make_path);
use IO::Uncompress::Gunzip qw(gunzip $GunzipError);
use PostgreSQL::Test::Utils;

our @EXPORT = qw(copied_installation release_script);

# The copy, as PostgreSQL::Test::Cluster's install_path takes it, and the
# directory of its extension scripts.
sub copied_installation
{
	my $copy = PostgreSQL::Test::Utils::tempdir();
	my %place;
	for my $what (qw(bindir sharedir pkglibdir))
	{
		my ($path) = run_command([ 'pg_config', "--$what" ]);
		$place{$what} = $path;
		make_path(dirname("$copy$path"));
	}
	system_or_bail('cp', '-rL', $place{bindir}, "$copy$place{bindir}");
	system_or_bail('cp', '-rL', $place{sharedir}, "$copy$place{sharedir}");
	symlink($place{pkglibdir}, "$copy$place{pkglibdir}") or die "symlink: $!";
	return (dirname("$copy$place{bindir}"), "$copy$place{sharedir}/extension");
}

# A release's install script, which test/upgrade/ keeps compressed.
sub release_script
{
	my ($root, $version) = @_;
	my $gz = "$root/test/upgrade/plexaridb--$version.sql.gz";
	my $sql;
	gunzip($gz => \$sql) or die "$gz: $GunzipError";
	return $sql;
}

1;
