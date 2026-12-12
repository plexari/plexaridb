# PlexariDB examples

Two runnable demonstrations of the one-snapshot property, each racing a
writer session against a reader session, which the documentation's
examples (one session per page) cannot show.  Each creates its own
database in the dev container (`./docker-dev.sh start`), checks what it
claims, exits non-zero when a check fails, and drops the database when it
finishes.  The gate (`./docker-dev.sh check`) runs both.

The asserted proof of the property, across graph, relational, vector and
full-text reads, is the TAP test `test/tap/t/012_single_snapshot_cross_store.pl`;
these demos make it visible.

## `single_snapshot_acl_demo.sh`

A graph walk that filters by an ordinary SQL ACL table through `pdb_sql()`,
in one `pdb_cypher()` statement.  A reader opens a transaction, a second
session commits a revoke, and the reader's query still returns what its
snapshot holds: the ACL is read under the same snapshot as the walk.  A new
transaction then sees the revoke.

```bash
./examples/single_snapshot_acl_demo.sh
```

## `stitched_vs_snapshot_demo.sh`

What a stack that keeps the graph and the vectors in separate stores gets
wrong after the usual mitigations (re-validating each row, over-fetching
candidates), measured against the same retrieval in one snapshot: under a
concurrent revoke, over-fetching by M returns a full page only while
`M*k >= revoked + k`, and just below that boundary it returns a short page
with nothing reporting the shortfall.

```bash
./examples/stitched_vs_snapshot_demo.sh
```
