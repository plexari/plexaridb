#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-tap-failure-names.sh -- a failed TAP file is named in the output.
#
# THE CLASS
#
# When a TAP file fails, scripts/ci/tap.sh prints the end of that file's
# log and of no other, and it learns which file failed from prove's
# summary.  If it reads no name there it prints the end of every log
# instead, and the output is then cut off long before the one that
# matters: the run says a TAP test failed and not which, or why.  prove
# pads the paths in its summary to one width, so a line may have one
# space before "(Wstat:" or many, and a pattern written against one
# layout reads nothing from the other.
#
# THE RULE
#
# The expression tap.sh reads the names with (TAP_FAILED_NAME_SED) gives
# the name of every failed file in a summary where the paths are padded
# and in one where they are not, and nothing for the lines that are not
# a file's.
#
# Pass a repository root to check another tree.  Exit 0 when clean, 1
# otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

expr=$(sed -n "s/^TAP_FAILED_NAME_SED='\(.*\)'\$/\1/p" scripts/ci/tap.sh 2>/dev/null)
if [ -z "$expr" ]; then
    echo "check-tap-failure-names: scripts/ci/tap.sh sets no TAP_FAILED_NAME_SED"
    exit 1
fi
if ! grep -F 'sed -n "$TAP_FAILED_NAME_SED"' scripts/ci/tap.sh >/dev/null; then
    echo "check-tap-failure-names: scripts/ci/tap.sh does not read the failed names with TAP_FAILED_NAME_SED"
    exit 1
fi

# prove's summary, as it prints it: the paths padded to the longest, then
# each file's status; a second summary where the one path needs no padding.
padded='Test Summary Report
-------------------
/plexaridb/test/tap/t/037_store_first_base.pl           (Wstat: 8192 (exited 32) Tests: 26 Failed: 0)
  Non-zero exit status: 32
  Parse errors: No plan found in TAP output
/plexaridb/test/tap/t/078_enterprise_siem_restore.pl    (Wstat: 7424 (exited 29) Tests: 0 Failed: 0)
  Non-zero exit status: 29
/plexaridb/test/tap/t/067_siem_fence_other_database.pl  (Wstat: 256 (exited 1) Tests: 9 Failed: 1)
  Failed test:  4
Files=76, Tests=1997, 164 wallclock secs
Result: FAIL'
single='Test Summary Report
-------------------
/plexaridb/test/tap/t/002_crash_recovery.pl (Wstat: 256 (exited 1) Tests: 12 Failed: 1)
  Failed test:  7
Files=1, Tests=12,  9 wallclock secs
Result: FAIL'

rc=0
got=$(printf '%s\n' "$padded" | sed -n "$expr" | tr '\n' ' ')
want='037_store_first_base 078_enterprise_siem_restore 067_siem_fence_other_database '
if [ "$got" != "$want" ]; then
    echo "check-tap-failure-names: from a summary with padded paths the names read are '$got', not '$want'"
    rc=1
fi
got=$(printf '%s\n' "$single" | sed -n "$expr" | tr '\n' ' ')
want='002_crash_recovery '
if [ "$got" != "$want" ]; then
    echo "check-tap-failure-names: from a summary of one file the names read are '$got', not '$want'"
    rc=1
fi
[ $rc -eq 0 ] && echo "check-tap-failure-names: ok (padded and unpadded summaries both name their failed files)"
exit $rc
