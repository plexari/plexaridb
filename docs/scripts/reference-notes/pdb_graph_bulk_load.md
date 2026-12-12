:::caution[`mode: 'replace'` is not supported on a Mapped Graph holding synced rows]
Replace-mode clears the target graph's rows before loading. On a graph
registered with `pdb_mapped_graph_auto_register()`, the nodes and edges
generated from your source tables belong to the sync (see
[Mapped Graph](/concepts/mapped-graph/)), so "wipe and reload this
graph" has no meaning for the part of it that registration regenerates.

The call is refused up front, before anything is touched:

```
ERROR:  pdb_graph_bulk_load: replace mode is not supported on
        mapped graph "crm"
DETAIL:  It holds rows synced from the source tables, and the Mapped
        Graph write guard refuses to delete them.
HINT:  Write to the source tables and run pdb_mapped_graph_refresh(),
        or drop the registration with pdb_mapped_graph_drop() first.
```

Nothing is loaded and nothing is lost: the refusal comes before the
loader writes anything, so a rejected call leaves no side effects at all.

The test is whether the graph **actually holds synced rows**, not merely
whether it is registered. A graph registered over source tables that were
empty at the time has mappings but nothing the sync owns, and replace-mode
keeps working there — including for rows you appended yourself.

**`mode: 'append'` is not a general workaround.** It also fails whenever a
loaded edge's endpoints are rows the sync owns, because the loader inserts
its endpoints and those inserts are refused the same way:

```
ERROR:  cannot insert node 2: it is synced from app.parent
        by mapped graph "crm"
```

Append succeeds only for endpoints the sync does *not* own — nodes you
created yourself in the registered graph. In practice: **bulk-load into a
registered Mapped Graph is limited to your own nodes and your own
relationship types.** To load over imported data, write to the source
tables and refresh, or drop the registration first.

Loading into an ordinary (non-mapped) graph is unaffected — both modes
work there as documented.

The *limitation* is long-standing rather than a recent regression: on a
graph holding synced rows, replace-mode was already refused — by the
pre-existing graph-wide edge rule where the sync owns edges, and by the
node guard where it owns only nodes. What changed is only the diagnosis:
the call used to abort deep inside the load with an error naming whichever
row it reached first (`cannot modify ORDERS_CUSTOMER_ID_FKEY edges`, or
`cannot delete node 1: it is synced from …`) instead of naming the cause.
:::
