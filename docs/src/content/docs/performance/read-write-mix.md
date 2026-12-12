---
title: "Reads under writes"
description: "How read latency at LDBC SF100 changes while the SNB update streams write to the graph, on the SQL path and over Bolt, and whether the answers stay right."
sidebar:
  order: 3
---

Graph reads are fastest on the graph store's base, which a rebuild writes.
Between rebuilds, writes collect in the store's delta, and every read
combines the base with the delta its snapshot sees
([The graph store](/operations/graph-store/)). This page measures what that
costs a read while writes keep arriving, on the real LDBC SNB SF100 dataset,
and checks that the answers on a large delta are the answers a rebuilt store
gives.

The measurement was taken on 2026-09-28. It is not an official LDBC result:
the parameters are unofficial and the queries carry the deviations
`bench/snb/queries.py` lists. Every table below is generated from its
record, `bench/comparisons/snb_read_write_sf100.json`.

## What was measured

- **The reads:** 20 LDBC Interactive reads (IC1 to IC11, IC13, IC14 and IS1
  to IS7), cycled one after another, on the SQL path and over Bolt, every
  read capped at 60 s.
- **The writes:** the official SNB update streams replayed at a fixed rate,
  one transaction per event. An event that names a node the loaded data
  does not hold (a tag or place the loader skipped) fails its foreign key
  (SQL state 23503), is rolled back, and is counted in the writers table;
  the replay goes on.
- **The runs,** each starting from a freshly built store:
  - `r0`: no writes, 5 minutes, the baseline;
  - `r10`: 10 events a second from one writer, 10 minutes;
  - `r50`: 50 events a second from two writers, 8 minutes;
  - `r50full`: the same for 10 minutes, until the delta held 91,250 changes.

  The bench ran with `plexaridb.delta_capacity` at 100,000, a tenth of the
  default, so `r50full` brings the delta near full.
- **The check:** after each writer run, with the writers stopped, every
  query was read on the accumulated delta, then the store was rebuilt and
  every query read again. The same data, so the answers must agree. The
  reads during the run were not checked one by one: the only independent
  answer would be the plain row path with the store off, and at SF100 it
  answered no query within 120 s.

## How much slower reads get

Each read's median latency during a run, against the same read's median
with no writes (the `r0` column). The `widest` row is the largest ratio in
the column.

On the SQL path:

<!-- bench-table: rw snb_read_write_sf100.json sql-ratio -->

| query | r0 fresh | r10 p50 (n) | x fresh | r50 p50 (n) |
|---|---|---|---|---|
| ic1_friends_with_name | 329.9 | 344.6 (66) | 1.0x | 366.3 (38) |
| ic2_recent_messages | 9.0 | 9.2 (65) | 1.0x | 16.2 (39) |
| ic3_country_visitors | 244.1 | 292.8 (66) | 1.2x | 674.1 (39) |
| ic4_new_topics | 4.3 | 6.0 (66) | 1.4x | 10.6 (39) |
| ic5_new_groups | 11.7 | 14.3 (66) | 1.2x | 15.8 (39) |
| ic6_tag_cooccurrence | 222.4 | 238.5 (66) | 1.1x | 231.5 (39) |
| ic7_recent_likers | 2.4 | 2.7 (66) | 1.1x | 4.5 (39) |
| ic8_recent_replies | 0.9 | 1.1 (66) | 1.2x | 1.5 (39) |
| ic9_recent_by_fof | 1741.7 | 2036.3 (66) | 1.2x | 3378.8 (39) |
| ic10_friend_recommendation | 19.2 | 23.7 (66) | 1.2x | 27.8 (38) |
| ic11_job_referral | 33.8 | 42.3 (66) | 1.3x | 49.8 (38) |
| ic13_shortest_path | 3.3 | 4.1 (66) | 1.2x | 5.7 (38) |
| ic14_paths_approx | 3.0 | 3.5 (66) | 1.2x | 4.0 (38) |
| is1_person_profile | 0.4 | 0.4 (66) | 1.0x | 0.5 (38) |
| is2_person_recent_messages | 1.0 | 1.2 (66) | 1.2x | 1.4 (38) |
| is3_person_friends | 2.3 | 2.4 (66) | 1.0x | 2.5 (38) |
| is4_message_content | 0.3 | 0.3 (66) | 1.0x | 0.4 (38) |
| is5_message_creator | 0.3 | 0.3 (66) | 1.0x | 0.4 (38) |
| is6_message_forum | 0.2 | 0.2 (66) | 1.0x | 0.2 (38) |
| is7_message_replies | 0.2 | 0.2 (66) | 1.0x | 0.2 (38) |
| widest | |  | 1.4x |  |

| query | x fresh | r50full p50 (n) | x fresh |
|---|---|---|---|
| ic1_friends_with_name | 1.1x | 370.0 (48) | 1.1x |
| ic2_recent_messages | 1.8x | 19.6 (48) | 2.2x |
| ic3_country_visitors | 2.8x | 675.0 (48) | 2.8x |
| ic4_new_topics | 2.5x | 8.7 (49) | 2.0x |
| ic5_new_groups | 1.4x | 16.6 (49) | 1.4x |
| ic6_tag_cooccurrence | 1.0x | 230.6 (49) | 1.0x |
| ic7_recent_likers | 1.9x | 5.5 (49) | 2.3x |
| ic8_recent_replies | 1.7x | 1.8 (49) | 2.0x |
| ic9_recent_by_fof | 1.9x | 3260.8 (49) | 1.9x |
| ic10_friend_recommendation | 1.4x | 27.8 (48) | 1.4x |
| ic11_job_referral | 1.5x | 53.0 (48) | 1.6x |
| ic13_shortest_path | 1.7x | 5.4 (48) | 1.6x |
| ic14_paths_approx | 1.3x | 3.9 (48) | 1.3x |
| is1_person_profile | 1.2x | 0.5 (48) | 1.2x |
| is2_person_recent_messages | 1.4x | 1.5 (48) | 1.5x |
| is3_person_friends | 1.1x | 2.5 (48) | 1.1x |
| is4_message_content | 1.3x | 0.4 (48) | 1.3x |
| is5_message_creator | 1.3x | 0.4 (48) | 1.3x |
| is6_message_forum | 1.0x | 0.2 (48) | 1.0x |
| is7_message_replies | 1.0x | 0.2 (48) | 1.0x |
| widest | 2.8x |  | 2.8x |

<!-- /bench-table -->

Over Bolt:

<!-- bench-table: rw snb_read_write_sf100.json bolt-ratio -->

| query | r0 fresh | r10 p50 (n) | x fresh | r50 p50 (n) |
|---|---|---|---|---|
| ic1_friends_with_name | 359.2 | 378.8 (66) | 1.1x | 397.3 (38) |
| ic2_recent_messages | 11.0 | 11.6 (65) | 1.1x | 15.7 (39) |
| ic3_country_visitors | 304.7 | 350.3 (66) | 1.1x | 714.0 (39) |
| ic4_new_topics | 7.3 | 9.7 (66) | 1.3x | 11.1 (39) |
| ic5_new_groups | 13.9 | 16.7 (66) | 1.2x | 18.1 (39) |
| ic6_tag_cooccurrence | 1479.6 | 1551.6 (66) | 1.0x | 1582.5 (39) |
| ic7_recent_likers | 3.4 | 4.3 (66) | 1.3x | 5.2 (39) |
| ic8_recent_replies | 1.8 | 2.7 (66) | 1.5x | 3.0 (39) |
| ic9_recent_by_fof | 2016.3 | 2296.2 (66) | 1.1x | 3489.3 (39) |
| ic10_friend_recommendation | 424.0 | 1106.3 (66) | 2.6x | 1232.1 (38) |
| ic11_job_referral | 39.4 | 48.4 (66) | 1.2x | 53.2 (38) |
| ic13_shortest_path | 3.7 | 5.1 (66) | 1.4x | 11.0 (38) |
| ic14_paths_approx | 3.4 | 4.6 (66) | 1.4x | 4.8 (38) |
| is1_person_profile | 0.8 | 1.4 (66) | 1.7x | 1.4 (38) |
| is2_person_recent_messages | 1.5 | 2.3 (66) | 1.5x | 2.5 (38) |
| is3_person_friends | 3.8 | 4.5 (66) | 1.2x | 4.6 (38) |
| is4_message_content | 0.7 | 1.3 (66) | 1.9x | 1.3 (38) |
| is5_message_creator | 0.7 | 1.2 (66) | 1.7x | 1.3 (38) |
| is6_message_forum | 0.5 | 1.1 (66) | 2.2x | 1.1 (38) |
| is7_message_replies | 0.5 | 1.1 (66) | 2.2x | 1.1 (38) |
| widest | |  | 2.6x |  |

| query | x fresh | r50full p50 (n) | x fresh |
|---|---|---|---|
| ic1_friends_with_name | 1.1x | 397.9 (48) | 1.1x |
| ic2_recent_messages | 1.4x | 24.5 (48) | 2.2x |
| ic3_country_visitors | 2.3x | 725.0 (48) | 2.4x |
| ic4_new_topics | 1.5x | 11.8 (49) | 1.6x |
| ic5_new_groups | 1.3x | 19.3 (49) | 1.4x |
| ic6_tag_cooccurrence | 1.1x | 1602.9 (49) | 1.1x |
| ic7_recent_likers | 1.5x | 5.4 (49) | 1.6x |
| ic8_recent_replies | 1.7x | 3.1 (49) | 1.7x |
| ic9_recent_by_fof | 1.7x | 3428.4 (49) | 1.7x |
| ic10_friend_recommendation | 2.9x | 1224.9 (48) | 2.9x |
| ic11_job_referral | 1.4x | 55.8 (48) | 1.4x |
| ic13_shortest_path | 3.0x | 6.2 (48) | 1.7x |
| ic14_paths_approx | 1.4x | 4.8 (48) | 1.4x |
| is1_person_profile | 1.7x | 1.4 (48) | 1.7x |
| is2_person_recent_messages | 1.7x | 2.7 (48) | 1.8x |
| is3_person_friends | 1.2x | 4.5 (48) | 1.2x |
| is4_message_content | 1.9x | 1.3 (48) | 1.9x |
| is5_message_creator | 1.9x | 1.3 (48) | 1.9x |
| is6_message_forum | 2.2x | 1.1 (48) | 2.2x |
| is7_message_replies | 2.2x | 1.1 (48) | 2.2x |
| widest | 3.0x |  | 2.9x |

<!-- /bench-table -->

The same SQL samples grouped by the delta's size when each read ran, in
thousands of changes, as `median ms (samples)`. IC9, which walks the most of
the graph, and IC2 slow as the delta grows; IC3 is slower from the start of
the 50-a-second runs, whatever the delta's size; the short reads (IS1 to
IS7) barely move.

<!-- bench-table: rw snb_read_write_sf100.json sql-growth -->

| query | r0 0k | r10 0k | r50 0k | r50 20k |
|---|---|---|---|---|
| ic1_friends_with_name | 329.9 (41) | 344.7 (67) | 357.2 (13) | 365.2 (11) |
| ic2_recent_messages | 9.0 (41) | 9.2 (66) | 16.3 (13) | 12.1 (11) |
| ic3_country_visitors | 244.1 (41) | 292.8 (66) | 637.9 (13) | 695.3 (11) |
| ic4_new_topics | 4.3 (41) | 6.0 (66) | 12.0 (13) | 11.0 (11) |
| ic5_new_groups | 11.7 (41) | 14.3 (66) | 15.2 (13) | 15.4 (11) |
| ic6_tag_cooccurrence | 222.4 (41) | 238.5 (66) | 228.8 (13) | 225.1 (11) |
| ic7_recent_likers | 2.4 (41) | 2.7 (66) | 6.1 (13) | 4.2 (11) |
| ic8_recent_replies | 0.9 (41) | 1.1 (66) | 1.2 (13) | 1.5 (11) |
| ic9_recent_by_fof | 1741.7 (41) | 2036.3 (66) | 2458.0 (13) | 3297.5 (11) |
| ic10_friend_recommendation | 19.2 (40) | 23.7 (66) | 26.0 (12) | 26.8 (11) |
| ic11_job_referral | 33.8 (40) | 42.3 (66) | 44.8 (12) | 48.8 (11) |
| ic13_shortest_path | 3.3 (40) | 4.1 (66) | 4.9 (12) | 10.2 (11) |
| ic14_paths_approx | 3.0 (40) | 3.5 (66) | 3.8 (12) | 3.9 (11) |
| is1_person_profile | 0.4 (40) | 0.4 (66) | 0.5 (12) | 0.5 (11) |
| is2_person_recent_messages | 1.0 (40) | 1.2 (66) | 1.2 (12) | 1.4 (11) |
| is3_person_friends | 2.3 (40) | 2.4 (66) | 2.5 (12) | 2.5 (11) |
| is4_message_content | 0.3 (40) | 0.3 (66) | 0.4 (12) | 0.4 (11) |
| is5_message_creator | 0.3 (40) | 0.3 (66) | 0.4 (12) | 0.4 (11) |
| is6_message_forum | 0.2 (40) | 0.2 (66) | 0.2 (12) | 0.2 (11) |
| is7_message_replies | 0.2 (40) | 0.2 (66) | 0.2 (12) | 0.2 (11) |

| query | r50 40k | r50 60k | r50full 0k | r50full 20k |
|---|---|---|---|---|
| ic1_friends_with_name | 378.6 (10) | 381.6 (5) | 346.4 (14) | 362.2 (12) |
| ic2_recent_messages | 15.7 (10) | 28.4 (5) | 18.1 (14) | 16.4 (12) |
| ic3_country_visitors | 666.1 (10) | 675.4 (5) | 661.2 (14) | 676.4 (12) |
| ic4_new_topics | 8.8 (10) | 10.6 (5) | 7.3 (14) | 10.3 (11) |
| ic5_new_groups | 16.2 (10) | 17.2 (5) | 15.2 (14) | 23.3 (11) |
| ic6_tag_cooccurrence | 234.3 (10) | 238.2 (5) | 223.6 (14) | 228.4 (11) |
| ic7_recent_likers | 7.9 (10) | 4.1 (5) | 4.8 (14) | 5.1 (11) |
| ic8_recent_replies | 1.7 (10) | 2.2 (5) | 1.3 (14) | 1.5 (11) |
| ic9_recent_by_fof | 3922.4 (10) | 4497.7 (5) | 2255.1 (14) | 2904.2 (11) |
| ic10_friend_recommendation | 28.0 (10) | 28.5 (5) | 25.5 (13) | 27.0 (12) |
| ic11_job_referral | 50.4 (10) | 56.2 (5) | 45.0 (13) | 49.0 (12) |
| ic13_shortest_path | 5.2 (10) | 6.8 (5) | 5.1 (13) | 4.8 (12) |
| ic14_paths_approx | 4.1 (10) | 4.8 (5) | 3.7 (13) | 4.0 (12) |
| is1_person_profile | 0.5 (10) | 0.6 (5) | 0.5 (13) | 0.4 (12) |
| is2_person_recent_messages | 1.6 (10) | 1.6 (5) | 1.2 (13) | 1.4 (12) |
| is3_person_friends | 3.0 (10) | 2.5 (5) | 2.4 (13) | 2.4 (12) |
| is4_message_content | 0.7 (10) | 0.4 (5) | 0.4 (13) | 0.3 (12) |
| is5_message_creator | 0.4 (10) | 0.4 (5) | 0.4 (13) | 0.3 (12) |
| is6_message_forum | 0.2 (10) | 0.2 (5) | 0.2 (13) | 0.2 (12) |
| is7_message_replies | 0.2 (10) | 0.2 (5) | 0.2 (13) | 0.2 (12) |

| query | r50full 40k | r50full 60k | r50full 80k |
|---|---|---|---|
| ic1_friends_with_name | 370.8 (10) | 388.7 (9) | 392.8 (4) |
| ic2_recent_messages | 19.9 (10) | 31.5 (9) | 39.8 (4) |
| ic3_country_visitors | 669.5 (10) | 685.5 (9) | 689.4 (4) |
| ic4_new_topics | 7.9 (11) | 8.8 (9) | 9.7 (4) |
| ic5_new_groups | 16.6 (11) | 24.9 (9) | 22.6 (4) |
| ic6_tag_cooccurrence | 230.4 (11) | 236.8 (9) | 230.2 (4) |
| ic7_recent_likers | 3.6 (10) | 10.5 (10) | 5.7 (4) |
| ic8_recent_replies | 1.8 (10) | 2.0 (10) | 2.0 (4) |
| ic9_recent_by_fof | 3611.5 (10) | 4253.1 (10) | 4786.0 (4) |
| ic10_friend_recommendation | 27.2 (10) | 31.0 (9) | 28.9 (4) |
| ic11_job_referral | 58.0 (10) | 57.2 (9) | 59.1 (4) |
| ic13_shortest_path | 5.2 (10) | 5.5 (9) | 6.9 (4) |
| ic14_paths_approx | 4.3 (10) | 4.0 (9) | 4.4 (4) |
| is1_person_profile | 0.5 (10) | 0.5 (9) | 0.5 (4) |
| is2_person_recent_messages | 1.6 (10) | 1.7 (9) | 1.8 (4) |
| is3_person_friends | 2.5 (10) | 2.5 (9) | 3.4 (4) |
| is4_message_content | 0.4 (10) | 0.5 (9) | 0.4 (4) |
| is5_message_creator | 0.4 (10) | 0.4 (9) | 0.4 (4) |
| is6_message_forum | 0.2 (10) | 0.2 (9) | 0.2 (4) |
| is7_message_replies | 0.2 (10) | 0.2 (9) | 0.2 (4) |

<!-- /bench-table -->

## Whether the answers stay right

<!-- bench-table: rw snb_read_write_sf100.json final -->

| run | rebuild s | agreed | timed out on the delta | disagreed |
|---|---|---|---|---|
| r0 | - | - | - | not run |
| r10 | 876.1 | 20 | 0 | 0 |
| r50 | 1064.7 | 20 | 0 | 0 |
| r50full | 1091.3 | 20 | 0 | 0 |

<!-- /bench-table -->

Every query agreed in every writer run: the answers read on a delta of up
to 91,250 changes were the rebuilt store's. The `rebuild s` column is how
long the rebuild took at SF100 with the run's writes in it. What was and
was not checked, run by run:

<!-- bench-table: rw snb_read_write_sf100.json checked -->

| run | samples | read cap s | samples checked against the row path |
|---|---|---|---|
| r0 | 1618 | not recorded | 0 |
| r10 | 2642 | not recorded | 0 |
| r50 | 1538 | not recorded | 0 |
| r50full | 1938 | not recorded | 0 |

| run | their mismatches | final-state comparisons | final-state disagreed |
|---|---|---|---|
| r0 | unchecked | not run | - |
| r10 | unchecked | 20 | 0 |
| r50 | unchecked | 20 | 0 |
| r50full | unchecked | 20 | 0 |

<!-- /bench-table -->

## The writers

<!-- bench-table: rw snb_read_write_sf100.json writers -->

| run | rate asked | achieved | events |
|---|---|---|---|
| r0 | 0.0 | - | - |
| r10 | 10.0 | 10.0 | 5990 |
| r50 | 50.0 | 50.0 | 24206 |
| r50full | 50.0 | 50.0 | 30316 |

| run | nodes | edges | errors |
|---|---|---|---|
| r0 | - | - | - |
| r10 | 473 | 6492 | 916 {"23503": 916} |
| r50 | 2040 | 25883 | 3843 {"23503": 3843} |
| r50full | 2790 | 32972 | 5036 {"23503": 5036} |

<!-- /bench-table -->

`errors` counts the events rolled back for a foreign key, by SQL state, as
described above. Both rates held.

## What it means for you

- **Reads stay within about three times their no-write latency** in these
  runs, on both paths, with the delta up to nine tenths full. The heaviest
  walks pay the most.
- **A rebuild brings reads back to the baseline.** The janitor rebuilds
  the store in the background after writes, and starts a rebuild at once
  when the delta fills; [The graph store](/operations/graph-store/) covers
  how rebuilds keep every snapshot's answer, and
  [Tuning](/performance/tuning/#keep-the-graph-store-built) the janitor's
  and the delta's settings.
- **Past a full delta, graph reads take a slower path** until the next
  rebuild. These runs stayed below it; size `plexaridb.delta_capacity` for
  the writes you expect between rebuilds.

To repeat the measurement, `bench/snb/readwrite.py` runs one read-write
run against a loaded SF100 database, `bench/snb/updates.py` replays the
update streams, and `bench/snb/rw_artifact.py` folds the runs into the
record and prints these tables.
