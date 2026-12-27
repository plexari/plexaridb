# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

use strict;
use warnings;
use Digest::SHA;
use File::Basename;
use File::Spec;
use File::Temp qw(tempdir);
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

# ============================================================================
# The installer's safeguards: it installs a tarball only when the release's
# checksum file vouches for it, and only on a system and a server that can
# load it; it adds to the preloaded libraries and keeps the others; and
# --update brings the extension in every database to the version of the
# installed files.  And
# where it downloads from: the GitHub release it was asked for, or the
# latest one, under the names the release build gives the files, which the
# release workflow's publish step puts there.
#
# The checksum cases run the installer with --check, which verifies and
# changes nothing, so they need no write access to PostgreSQL's
# directories.  The --update cases run it against a cluster of this test.
# An update that succeeds is 087_extension_update.pl's to check: here a
# database whose catalog is made to record an
# older version shows that the installer tries the update, reports the
# database it could not update, goes on to the others and exits non-zero.
# ============================================================================

my $installer = File::Spec->rel2abs(
    File::Spec->catfile(dirname(__FILE__), '..', '..', '..', 'install-remote.sh'));
my $dir = tempdir(CLEANUP => 1);

# ---------------------------------------------------------------------------
# The checksum file decides whether a tarball is installed.
# ---------------------------------------------------------------------------
my $pkg = "$dir/plexaridb-9.9.9-pg16-linux-amd64.tar.gz";
open(my $fh, '>', $pkg) or die $!;
print $fh "not a real tarball; only its bytes matter here\n";
close($fh);
my $sum = Digest::SHA->new(256)->addfile($pkg)->hexdigest;

sub sums_file
{
    my ($name, $content) = @_;
    open(my $s, '>', "$dir/$name") or die $!;
    print $s $content;
    close($s);
    return "$dir/$name";
}

my $good = sums_file('SHA256SUMS-good',
    ('0' x 64) . "  plexaridb-9.9.9-pg15-linux-amd64.tar.gz\n$sum  " . basename($pkg) . "\n");
my $wrong = sums_file('SHA256SUMS-wrong', ('a' x 64) . '  ' . basename($pkg) . "\n");
my $absent = sums_file('SHA256SUMS-absent', "$sum  plexaridb-9.9.9-pg15-linux-amd64.tar.gz\n");

my ($out, $err) = run_command(['bash', $installer, '--check', '--package', $pkg, '--checksums', $good]);
like($out, qr/Verified \Q@{[basename($pkg)]}\E \(SHA-256 $sum\)/, 'a tarball the checksum file vouches for is verified');

my $res = IPC::Run::run(['bash', $installer, '--check', '--package', $pkg, '--checksums', $wrong],
                        '>', \$out, '2>', \$err);
ok(!$res, 'a tarball with another checksum is refused');
like($out, qr/checksum mismatch for \Q@{[basename($pkg)]}\E; not installing it/, 'and the installer says why');

$res = IPC::Run::run(['bash', $installer, '--check', '--package', $pkg, '--checksums', $absent],
                     '>', \$out, '2>', \$err);
ok(!$res, 'a tarball the checksum file does not name is refused');
like($out, qr/has no checksum for \Q@{[basename($pkg)]}\E/, 'and the installer says why');

# Without --check the refusal comes before anything is unpacked or copied.
$res = IPC::Run::run(['bash', $installer, '--package', $pkg, '--checksums', $wrong],
                     '>', \$out, '2>', \$err);
ok(!$res, 'an install of a tarball with another checksum stops');
unlike($out, qr/Installing core extension/, 'before it installs a file');

# ---------------------------------------------------------------------------
# The download: which files the installer asks GitHub for.  A stand-in for
# curl, first in PATH, answers from a directory that holds the files of a
# release and records each address.  The served tarball is not an archive, so
# the install stops when it is unpacked, before any file is copied.
# ---------------------------------------------------------------------------
my $root = dirname($installer);
my $arch = `uname -m` =~ /aarch64/ ? 'arm64' : 'amd64';

# The names come from build-release.sh, so that a rename there fails here.
my $build = slurp_file("$root/build-release.sh");
my ($tarball_name) = $build =~ /^\s*TARBALL="([^"]+)"/m;
my ($sums_name) = $build =~ /> "(SHA256SUMS-[^"]+)"/;
ok($tarball_name && $sums_name, 'build-release.sh names a tarball and a checksum file');

sub release_name
{
    my ($name, $pg) = @_;
    my %value = (VERSION => '9.9.9', PG_VER => $pg, OS => 'linux', ARCH_LABEL => $arch);
    $name =~ s/\$\{(\w+)\}/$value{$1}/g;
    return $name;
}

my $served = "$dir/served";
my $bin = "$dir/bin";
mkdir $_ or die $! for ($served, $bin);
my $tar17 = release_name($tarball_name, 17);
my $sums = release_name($sums_name, 17);
append_to_file("$served/$tar17", "not a real tarball\n");
my $sum17 = Digest::SHA->new(256)->addfile("$served/$tar17")->hexdigest;
append_to_file("$served/$sums",
    ('0' x 64) . '  ' . release_name($tarball_name, 16) . "\n$sum17  $tar17\n");
append_to_file("$bin/curl", <<'CURL');
#!/bin/bash
# Called as: curl -fsSL URL -o FILE
echo "$2" >> "$FAKE_CURL_LOG"
cp "$FAKE_CURL_DIR/${2##*/}" "$4" 2>/dev/null || exit 22
CURL
chmod 0755, "$bin/curl" or die $!;

# Runs the installer over the stand-in; returns whether it succeeded, what it
# printed and the addresses it asked for.
sub run_download
{
    my @args = @_;
    my $log = "$dir/urls";
    unlink $log;
    local $ENV{PATH} = "$bin:$ENV{PATH}";
    local $ENV{FAKE_CURL_LOG} = $log;
    local $ENV{FAKE_CURL_DIR} = $served;
    my ($o, $e);
    my $ok = IPC::Run::run(['bash', $installer, @args], '>', \$o, '2>', \$e);
    return ($ok, $o, -e $log ? slurp_file($log) : '');
}

my $releases = 'https://github.com/plexari/plexaridb/releases';
my ($ok, $urls);

($ok, $out, $urls) = run_download('--pg-version', '17');
is($urls, "$releases/latest/download/$sums\n$releases/download/v9.9.9/$tar17\n",
   'with no version, the latest release says which version it is, and its tarball is downloaded');
like($out, qr/Verified \Q$tar17\E/, 'and verified');
ok(!$ok, 'and a tarball that is no archive stops the install');
unlike($out, qr/Installing core extension/, 'before it installs a file');

for my $asked ('9.9.9', 'v9.9.9')
{
    ($ok, $out, $urls) = run_download('--pg-version', '17', '--version', $asked);
    is($urls, "$releases/download/v9.9.9/$sums\n$releases/download/v9.9.9/$tar17\n",
       "--version $asked downloads from that release");
}

($ok, $out, $urls) = run_download('--pg-version', '14');
ok(!$ok, 'a PostgreSQL version the latest release has no build for is refused');
like($out, qr/no build for PostgreSQL 14/, 'and the installer says so');
unlike($urls, qr/\.tar\.gz/, 'without downloading a tarball');

for my $bad (['--pg-version', '1.'], ['--version', '../9.9.9'])
{
    ($ok, $out, $urls) = run_download(@$bad);
    ok(!$ok && $out =~ /Error: $bad->[0] takes/ && $urls eq '', "$bad->[0] $bad->[1] is refused before any download");
}

# As users run it: the script arrives on standard input.  And with wget,
# on a PATH that has every tool the installer uses but no curl.
{
    my $log = "$dir/urls";
    my $tools = "$dir/tools";
    mkdir $tools or die $!;
    for my $tool (qw(bash uname tr grep sed awk id basename mktemp rm cut cp mkdir tar gzip sha256sum pg_config))
    {
        chomp(my $path = `sh -c 'command -v $tool'`);
        symlink($path, "$tools/$tool") or die "$tool: $!";
    }
    append_to_file("$tools/wget", <<'WGET');
#!/bin/bash
# Called as: wget -q URL -O FILE
echo "$2" >> "$FAKE_CURL_LOG"
cp "$FAKE_CURL_DIR/${2##*/}" "$4" 2>/dev/null || exit 8
WGET
    chmod 0755, "$tools/wget" or die $!;
    unlink $log;
    local $ENV{PATH} = $tools;
    local $ENV{FAKE_CURL_LOG} = $log;
    local $ENV{FAKE_CURL_DIR} = $served;
    my ($o, $e);
    IPC::Run::run(['bash', '-s', '--', '--pg-version', '17'], '<', $installer, '>', \$o, '2>', \$e);
    is(slurp_file($log), "$releases/latest/download/$sums\n$releases/download/v9.9.9/$tar17\n",
       'piped to bash, with wget, it downloads the same files');
    like($o, qr/Verified \Q$tar17\E/, 'and verifies the tarball');
}

# Pipes a file to bash with the given options, as curl would the script.
# Returns what it printed and what bash had not read when it exited: with
# curl on the other side, that remainder is a write that fails.
sub run_piped
{
    my ($file, @options) = @_;
    my $unread = "$dir/unread";
    my ($o, $e);
    IPC::Run::run(['bash', '-c', 'cat "$1" | { bash -s -- "${@:3}"; cat > "$2"; }', 'pipe', $file, $unread, @options],
                  '>', \$o, '2>', \$e);
    return ($o, slurp_file($unread));
}

# A run that stops at its first check has still read the whole script.
my ($piped, $unread) = run_piped($installer, '--pg-version', '1.');
like($piped, qr/Error: --pg-version takes/, 'piped to bash, a wrong option is refused');
is($unread, '', 'after the whole script is read');

# --help prints the options whether the script is a file or arrives in a pipe,
# and names every option the installer takes but --help itself.
{
    my ($from_file, $e) = run_command(['bash', $installer, '--help']);
    ($piped) = run_piped($installer, '--help');
    is($piped, "$from_file\n", 'piped to bash, --help prints what it prints from a file');
    my @taken = slurp_file($installer) =~ /^        (--[a-z-]+)\)/mg;
    ok(@taken >= 7, 'the installer\'s options are found');
    like($piped, qr/^  \Q$_\E /m, "--help describes $_") for @taken;
}

# A connection that breaks off: whatever part arrives, none of it runs.
{
    my @lines = split /^/, slurp_file($installer);
    for my $kept (int(@lines / 4), int(@lines / 2), $#lines)
    {
        my $part = "$dir/part-$kept.sh";
        append_to_file($part, join('', @lines[0 .. $kept - 1]));
        ($piped) = run_piped($part, '--pg-version', '1.');
        is($piped, '', "the first $kept lines of the installer alone run nothing");
    }
}

# A version with a hyphen is read whole from the checksum file.
(my $tar_rc = $tar17) =~ s/9\.9\.9/9.9.10-rc.1/;
rename("$served/$tar17", "$served/$tar_rc") or die $!;
unlink "$served/$sums" or die $!;
append_to_file("$served/$sums", "$sum17  $tar_rc\n");
($ok, $out, $urls) = run_download('--pg-version', '17');
like($urls, qr{\Q/download/v9.9.10-rc.1/$tar_rc\E\n}, 'a version with a hyphen is read whole');

unlink "$served/$sums" or die $!;
($ok, $out, $urls) = run_download('--pg-version', '17', '--version', '8.8.8');
ok(!$ok, 'a release that is not there is refused');
like($out, qr{could not download \Q$releases/download/v8.8.8/$sums\E}, 'and the installer names the address');

# ---------------------------------------------------------------------------
# A package this server could not load is refused before any file is
# replaced: with the library preloaded, PostgreSQL would not start.  The
# package here is an archive with an empty library, and stand-ins for
# pg_config and ldd answer for the system.
# ---------------------------------------------------------------------------
like($build, qr{--version \| awk '\{ print \$2 \}' > "\$STAGING/built-for-postgresql"},
     'the release build records the PostgreSQL it compiled against');
{
    my $staging = "$dir/staging";
    my $sys = "$dir/sys";
    mkdir $_ or die $! for ($staging, $sys);
    append_to_file("$staging/plexaridb.so", '');
    # No PostgreSQL 96 is installed anywhere, so the installer finds no
    # directory of that version's packages and takes the stand-in from PATH.
    append_to_file("$staging/built-for-postgresql", "96.16\n");
    my $archive = "$dir/plexaridb-9.9.9-pg96.tar.gz";
    system('tar', 'czf', $archive, '-C', $staging, '.') == 0 or die 'tar';
    # A directory that is not there: were a check to let the package
    # through, the copy would fail and nothing outside this test be touched.
    append_to_file("$sys/pg_config", <<"PGCONFIG");
#!/bin/bash
case "\$1" in
    --version) echo "PostgreSQL \$FAKE_PG (Debian \$FAKE_PG-1)" ;;
    --bindir) echo "\${FAKE_BINDIR:-$dir/not-there}" ;;
    *) echo "\${FAKE_PREFIX:-$dir/not-there}" ;;
esac
PGCONFIG
    append_to_file("$sys/ldd", <<'LDD');
#!/bin/bash
printf '%b\n' "$FAKE_LDD"
LDD
    append_to_file("$sys/ldconfig", <<'LDCONFIG');
#!/bin/bash
echo "$FAKE_LDCONFIG"
LDCONFIG
    # The processor, by the one question the installer has for grep.
    chomp(my $grep = `sh -c 'command -v grep'`);
    append_to_file("$sys/grep", <<"GREP");
#!/bin/bash
[ "\$1 \$2" = "-q avx2" ] && exit \${FAKE_NO_AVX2:-0}
exec $grep "\$@"
GREP
    append_to_file("$sys/uname", "#!/bin/bash\n[ \"\$1\" = -m ] && echo x86_64 || echo Linux\n");
    # The server that is running, by what psql answers.
    append_to_file("$sys/psql", <<'PSQL');
#!/bin/bash
# The statement is the last argument.  Records it with the port it went to.
sql=${!#}
echo "${PGPORT:-default} $sql" >> "$FAKE_PSQL_LOG"
[ -n "$FAKE_RUNNING" ] || exit 2
case "$sql" in
    *server_version_num*) echo "$FAKE_RUNNING" ;;
    "SHOW shared_preload_libraries") echo "$FAKE_PRELOAD" ;;
    *datname*) echo somedb ;;
    *"SELECT match"*) echo t ;;
    *default_version*|*extversion*|*binary_version*) echo 9.9.9 ;;
esac
PSQL
    # The installer runs as root, and then asks through sudo, which does not
    # hand on the port of its caller's environment.
    append_to_file("$sys/id", "#!/bin/bash\n[ \"\$1\" = -u ] && echo 0\nexit 0\n");
    append_to_file("$sys/sudo", "#!/bin/bash\nunset PGPORT\nshift 2\nexec \"\$@\"\n");
    chmod 0755, map { "$sys/$_" } qw(pg_config ldd ldconfig psql id sudo grep uname) or die $!;
    my $psql_log = "$dir/psql_log";
    my $server_bin = "$dir/server_bin";
    mkdir $server_bin or die $!;
    append_to_file("$server_bin/postgres", "#!/bin/bash\necho 'postgres (PostgreSQL) 96.16'\n");
    chmod 0755, "$server_bin/postgres" or die $!;

    my $all = '\tlibgomp.so.1 => /lib/libgomp.so.1 (0x1)\n\tlibc.so.6 => /lib/libc.so.6 (0x1)';
    my $install = sub {
        my ($pg, $ldd, %o) = @_;
        local $ENV{PATH} = "$sys:$ENV{PATH}";
        local $ENV{FAKE_PG} = $pg;
        local $ENV{FAKE_LDD} = $ldd;
        local $ENV{FAKE_LDCONFIG} = $o{ldconfig} // '';
        local $ENV{FAKE_RUNNING} = $o{running} // '';
        local $ENV{FAKE_BINDIR} = $o{bindir} // '';
        local $ENV{FAKE_PREFIX} = $o{prefix} // '';
        local $ENV{FAKE_NO_AVX2} = $o{no_avx2} // 0;
        local $ENV{FAKE_PRELOAD} = $o{preload} // '';
        local $ENV{FAKE_PSQL_LOG} = $psql_log;
        local $ENV{PGPORT} = $o{port} // '';
        unlink $psql_log;
        my ($o, $e);
        my $done = IPC::Run::run(['bash', $installer, '--package', $archive, @{ $o{args} // [ '--pg-version', '96' ] }],
                                 '>', \$o, '2>', \$e);
        return ($done, $o);
    };
    my $refused = sub {
        my ($what, $why, @call) = @_;
        my ($done, $o) = $install->(@call);
        ok(!$done, "$what is refused");
        like($o, $why, 'and the installer says why');
        unlike($o, qr/Installing core extension/, 'before it installs a file');
    };
    my $passes = sub {
        my ($what, @call) = @_;
        my (undef, $o) = $install->(@call);
        like($o, qr/Installing core extension/, "$what passes the checks");
        return $o;
    };

    $refused->('a server older than the one the package was built against',
               qr/needs PostgreSQL 96\.16 or a later 96 release; this is 96\.15/, '96.15', $all);
    $refused->('an older server with a vendor\'s version', qr/this is 96\.15-vendor1/, '96.15-vendor1', $all);
    $refused->('a pg_config of another major version', qr/is for PostgreSQL 96, but \S+ is PostgreSQL 97\.1's/, '97.1', $all);
    $refused->('a system without a library the package needs',
               qr/not installed: libgomp\.so\.1\n.*package libgomp1/, '96.16', '\tlibgomp.so.1 => not found');
    $refused->('a system whose C library is too old', qr/needs the GNU C library, glibc, 2\.34 or later/, '96.16',
               "/x/plexaridb.so: /lib/libc.so.6: version `GLIBC_2.33' not found\\n$all");
    $refused->('a processor without AVX2', qr/does not run on this CPU/, '96.16', $all, no_avx2 => 1);
    $refused->('a system with another C library, as Alpine has', qr/needs the GNU C library/, '96.16',
               "\\t/lib/ld-musl-x86_64.so.1 (0x1)\\n$all");
    # On a /tmp mounted noexec, ldd cannot read the library.
    my $noexec = '\tnot a dynamic executable';
    $refused->('a missing libgomp where ldd cannot answer', qr/not installed: libgomp\.so\.1/, '96.16', $noexec,
               ldconfig => 'libc.so.6 (libc6,x86-64) => /lib/libc.so.6');
    $passes->('a libgomp only ldconfig finds', '96.16', $noexec,
              ldconfig => 'libgomp.so.1 (libc6,x86-64) => /lib/libgomp.so.1');
    $passes->("PostgreSQL $_ with the libraries", $_, $all) for ('96.16', '96.17');
    $passes->('a client library\'s pg_config beside the right server', '13.23', $all, bindir => $server_bin);

    # The running server decides what is installed for, and is never told to
    # preload a library that another version gets.
    like($passes->('the running server\'s version', '96.16', $all, running => '960016', args => []),
         qr/Target:   PostgreSQL 96\n/, 'and is taken when no version is given');
    $refused->('--configure-preload with a server of another version running',
               qr/running server, which is PostgreSQL 95, not 96/, '96.16', $all, running => '950016',
               args => [ '--pg-version', '96', '--configure-preload' ]);

    # The installer runs as root, and what answers on the server's socket may
    # be anyone's: bash would run a command found in a number's place.
    my $ran = "$dir/ran_as_root";
    $passes->('an answer that is no version number', '96.16', $all, running => "HOME[\$(touch $ran)]");
    ok(!-e $ran, 'and nothing in it is run');

    # A whole install, into directories of this test, with --configure-preload.
    append_to_file("$staging/$_", '') for ('plexaridb.control', 'plexaridb--any.sql');
    system('tar', 'czf', $archive, '-C', $staging, '.') == 0 or die 'tar';
    my $prefix = "$dir/prefix";
    mkdir $_ or die $! for ($prefix, "$prefix/extension");
    my $configure = sub {
        my ($preload, %o) = @_;
        my ($done, $o) = $install->('96.16', $all, running => '960016', prefix => $prefix, preload => $preload,
                                    args => [ '--pg-version', '96', '--configure-preload' ], %o);
        ok($done, "an install with '$preload' preloaded succeeds") or diag($o);
        my ($set) = slurp_file($psql_log) =~ /ALTER SYSTEM SET shared_preload_libraries = (.*)/;
        return ($set, $o);
    };
    my ($set, $said) = $configure->('');
    is($set, "'plexaridb'", 'and names plexaridb alone');
    # Each library in quotes of its own: PostgreSQL takes one quoted string for
    # one library's name.
    ($set) = $configure->('pg_stat_statements,auto_explain , my-lib');
    is($set, "'pg_stat_statements', 'auto_explain', 'my-lib', 'plexaridb'", 'and adds plexaridb to the list');
    for my $odd ("x\$(touch $ran)", "x`touch $ran`", "x'; SELECT 1; --", 'x"y')
    {
        ($set, $said) = $configure->($odd);
        is($set, undef, 'and leaves the setting alone');
        like($said, qr/Could not safely edit .*add plexaridb manually/, 'and says so');
    }
    ok(!-e $ran, 'and nothing in any of them is run');
    (undef, $said) = $install->('96.16', $all, running => '960016', prefix => $prefix, preload => 'auto_explain');
    like($said, qr/ALTER SYSTEM SET shared_preload_libraries = 'auto_explain', 'plexaridb';/,
         'without the option, the statement to run is printed');

    # The port reaches every question asked, through sudo.
    $configure->('', port => 5433);
    my @asked = split /\n/, slurp_file($psql_log);
    ok(@asked >= 3 && !grep({ !/^5433 / } @asked), 'PGPORT names the server an install configures');
    (my $done_update, $said) = $install->('96.16', $all, running => '960016', port => 5433, args => ['--update']);
    ok($done_update, '--update succeeds') or diag($said);
    @asked = split /\n/, slurp_file($psql_log);
    ok(@asked >= 5 && !grep({ !/^5433 / } @asked), 'and the server whose databases --update brings up to date');
}

# ---------------------------------------------------------------------------
# The release workflow's publish step, run as the workflow has it, with a
# stand-in for gh that holds two builds' files and two container images, hands
# over the ones --pattern names, and records the release it is asked to create.
# ---------------------------------------------------------------------------
my $workflow = slurp_file("$root/.github/workflows/release-artifacts.yml");
like($workflow, qr{publish:\n\s+name: publish\n\s+needs: \[build, install, image\]\n},
     'a release is published once every tarball has been installed and the images checked');
my ($publish) = $workflow =~ /- name: Publish the release\n\s+run: \|\n((?:(?: {10}.*)?\n)+)/;
ok($publish, 'the release workflow has a publish step');
$publish =~ s/^ {10}//mg;

my $gh_bin = "$dir/gh_bin";
mkdir $gh_bin or die $!;
append_to_file("$gh_bin/gh", <<'GH');
#!/bin/bash
if [ "$1 $2" = "run download" ]; then
    # Called as: gh run download ID [--pattern GLOB] --dir DIR.  Each of the
    # run's artifacts that the pattern matches gets a directory of its own.
    shift 3
    pattern='*'
    while [ $# -gt 0 ]; do
        case "$1" in
            --pattern) pattern=$2 ;;
            --dir) dir=$2 ;;
            *) echo "gh run download: unexpected $1" >&2; exit 1 ;;
        esac
        shift 2
    done
    for arch in amd64 arm64; do
        build="plexaridb-9.9.9-$arch"
        # shellcheck disable=SC2053  # the pattern is a glob
        if [[ $build == $pattern ]]; then
            mkdir -p "$dir/$build"
            touch "$dir/$build/plexaridb-$arch.tar.gz" "$dir/$build/SHA256SUMS-linux-$arch"
        fi
        # shellcheck disable=SC2053
        if [[ image-$arch == $pattern ]]; then
            mkdir -p "$dir/image-$arch"
            touch "$dir/image-$arch/image-$arch.tar.gz"
        fi
    done
else
    printf '%s\n' "$@" > "$RUNNER_TEMP/release_args"
fi
GH
chmod 0755, "$gh_bin/gh" or die $!;

# Runs the publish step for a tag; returns the arguments gh was given.
sub publish_args
{
    my ($tag) = @_;
    my $temp = tempdir(CLEANUP => 1);
    local $ENV{PATH} = "$gh_bin:$ENV{PATH}";
    local $ENV{RUNNER_TEMP} = $temp;
    local $ENV{GITHUB_RUN_ID} = '1';
    local $ENV{GITHUB_REF_NAME} = $tag;
    my ($o, $e);
    IPC::Run::run(['bash', '-e', '-c', "cd '$root'\n$publish"], '>', \$o, '2>', \$e)
        or diag("the publish step failed: $e");
    return map { s/^\Q$temp\E\/release\///r } split /\n/, slurp_file("$temp/release_args");
}

my @args = publish_args('v9.9.9');
is("@args[0..2]", 'release create v9.9.9', 'the publish step creates the release of the tag');
my @files = grep { /^(?:plexaridb-|SHA256SUMS-|image-|install\.sh$)/ } @args;
is(join(' ', sort @files),
   'SHA256SUMS-linux-amd64 SHA256SUMS-linux-arm64 install.sh plexaridb-amd64.tar.gz plexaridb-arm64.tar.gz',
   'with every build\'s files, the installer as install.sh and no container image');
ok(!grep({ $_ eq '--prerelease' } @args), 'a version without a hyphen is an ordinary release');
ok(scalar(grep { $_ eq '--prerelease' } publish_args('v9.9.10-rc.1')),
   'a version with a hyphen is a pre-release, which is never the latest');

# ---------------------------------------------------------------------------
# --update: every database that has the extension, and only those.
# ---------------------------------------------------------------------------
my $node = PostgreSQL::Test::Cluster->new('installer_update');
$node->init;
$node->append_conf('postgresql.conf', qq{
shared_preload_libraries = 'plexaridb'
plexaridb.csr_wal_enabled = on
plexaridb.csr_janitor_enabled = off
});
$node->start;
$node->safe_psql('postgres', 'CREATE DATABASE upd_a');
$node->safe_psql('postgres', 'CREATE DATABASE upd_b');
$node->safe_psql('postgres', 'CREATE DATABASE upd_none');
$node->safe_psql($_, 'CREATE EXTENSION plexaridb') for qw(upd_a upd_b);
my $version = $node->safe_psql('upd_a', q{SELECT extversion FROM pg_extension WHERE extname = 'plexaridb'});
# A database whose sessions start with a search_path of its owner's choosing,
# naming a schema that holds an empty table called pg_extension ahead of the
# system catalogs.  The installer reads the catalogs all the same: it finds
# the extension there and reports the database as current.
$node->safe_psql('upd_b', q{
    CREATE SCHEMA upd_elsewhere;
    CREATE TABLE upd_elsewhere.pg_extension (extname text, extversion text);
    ALTER DATABASE upd_b SET search_path = upd_elsewhere, pg_catalog;
});

local $ENV{PGHOST} = $node->host;
local $ENV{PGPORT} = $node->port;
local $ENV{PGDATABASE} = 'postgres';

($out, $err) = run_command(['bash', $installer, '--update']);
like($out, qr/upd_a: already at \Q$version\E/, '--update reports a database that is current');
like($out, qr/upd_b: already at \Q$version\E/, 'and the other');
unlike($out, qr/upd_none/, 'and leaves a database without the extension alone');
like($out, qr/Every database with PlexariDB is at \Q$version\E/, 'and says all are current');

($out, $unread) = run_piped($installer, '--update');
like($out, qr/Every database with PlexariDB is at \Q$version\E/, 'piped to bash, --update does the same');
is($unread, '', 'and has read the whole script when it exits');

# A catalog that records an older version, from which this tree has no
# upgrade script: the update is tried, fails there, and the run fails.
$node->safe_psql('upd_a', q{UPDATE pg_extension SET extversion = '0.0.1' WHERE extname = 'plexaridb'});
$res = IPC::Run::run(['bash', $installer, '--update'], '>', \$out, '2>', \$err);
ok(!$res, '--update fails when a database cannot be updated');
like($out, qr/upd_a: ALTER EXTENSION plexaridb UPDATE failed; the database is still at 0\.0\.1/,
     'naming the database and the version it is left at');
like($out, qr/upd_b: already at \Q$version\E/, 'after going on to the other databases');
like($out, qr/1 database\(s\) were not updated/, 'and counting the failures');
is($node->safe_psql('upd_a', q{SELECT match FROM plexaridb.pdb_check_version()}), 'f',
   'pdb_check_version() agrees that the database is behind');
$node->safe_psql('upd_a', qq{UPDATE pg_extension SET extversion = '$version' WHERE extname = 'plexaridb'});

# No server: nothing to update, and the installer says so.
$node->stop;
$res = IPC::Run::run(['bash', $installer, '--update'], '>', \$out, '2>', \$err);
ok(!$res, '--update fails without a running server');
like($out, qr/no running PostgreSQL server/, 'and says so');

done_testing();
