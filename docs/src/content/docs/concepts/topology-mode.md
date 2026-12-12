---
title: Topology mode
description: Register your tables as a graph that keeps only the connections; every value is read from your table, current at the next statement.
sidebar:
  order: 5
---

An [Mapped Graph](/concepts/mapped-graph/) registration by copy puts your rows'
values into the graph store. **Topology mode** does not: the store keeps each node's id, label
and graph, the connections between nodes and a map to each row's key, and `n.name`
reads your table. A graph registered this way is a *topology graph*.

## Register two tables and a foreign key

```sql
CREATE SCHEMA shop;
CREATE TABLE shop.customers (
  customer_id bigint PRIMARY KEY,
  name        text NOT NULL,
  city        text
);
CREATE TABLE shop.orders (
  order_id    bigint PRIMARY KEY,
  customer_id bigint NOT NULL REFERENCES shop.customers (customer_id),
  total       numeric
);
INSERT INTO shop.customers VALUES (1, 'Ada', 'London'), (2, 'Grace', 'New York');
INSERT INTO shop.orders VALUES (10, 1, 19.99), (11, 1, 42.00), (12, 2, 8.50);

SELECT * FROM pdb_mapped_graph_create_topology('default', 'shop.customers',
       ARRAY['customer_id'], NULL, ARRAY['customer_id', 'name', 'city']);
SELECT * FROM pdb_mapped_graph_create_topology('default', 'shop.orders',
       ARRAY['order_id'], NULL, ARRAY['order_id', 'total']);
SELECT pdb_mapped_graph_add_relation('default', 'shop.orders', ARRAY['customer_id'],
                                       'shop.customers', 'PLACED_BY');
SELECT pdb_graph_store_build();
```

The arguments of `pdb_mapped_graph_create_topology` are the graph, the table, its key
columns, the label (`NULL` names it after the table: `Customers`, `Orders`), and the
columns a query can read. `pdb_mapped_graph_add_relation` turns the foreign key into
`PLACED_BY`, and `pdb_graph_store_build()` builds the store now rather than waiting for
the janitor. Query it as any graph:

```cypher
MATCH (o:Orders)-[:PLACED_BY]->(c:Customers)
RETURN c.name AS customer, count(o) AS orders ORDER BY customer
// {"customer": "Ada", "orders": 2}
// {"customer": "Grace", "orders": 1}
```

## Values are read at each statement

An `UPDATE` to the table is what the next statement reads, with no refresh:

```sql
UPDATE shop.customers SET name = 'Ada Lovelace' WHERE customer_id = 1;
```

```cypher
MATCH (o:Orders)-[:PLACED_BY]->(c:Customers)
RETURN c.name AS customer, count(o) AS orders ORDER BY customer
// {"customer": "Ada Lovelace", "orders": 2}
// {"customer": "Grace", "orders": 1}
```

The read runs under the statement's snapshot, so a transaction sees its own
uncommitted change, a rollback takes it back, and `REPEATABLE READ` keeps the value it
began with.

**A pgvector column reads as a list.** A `vector` or `halfvec` column is a list of
floats to Cypher, in topology mode and in a copy alike, so `cosineSimilarity` and
`euclideanDistance` score it, and a list written to it with `SET` is stored as a vector.
These functions refuse an argument that is neither null nor a list with a `TypeError`.
(`plexaridb_mapped_graph` pins each.)

**The connections follow a refresh.** A new row or a new foreign key value reaches the
graph as it does for a copy: by `pdb_mapped_graph_refresh()`, or by the automatic
mode in [Freshness](/operations/freshness/). A deleted row stops being read at once
where values are read, and is still counted where they are not, so `count(n)` can
exceed `count(n.name)` until the graph catches up.

## Writing through Cypher

A Cypher write to a topology graph goes to your table, in your transaction. A rollback
undoes the row and the graph together.

### Properties

`SET n.p = v`, `SET n += {...}`, `SET n = {...}` and `REMOVE n.p` update the node's
row. The statement returns what the table holds afterwards, a trigger's rewrite
included:

```cypher
MATCH (c:Customers {customer_id: 1}) SET c.city = 'Cambridge' RETURN c.city AS city
// {"city": "Cambridge"}
```

A property is a column, so these are refused:

- a name the table has no column for;
- a key column or a generated column;
- a path inside a column (`n.doc.a`);
- `SET n = {...}` when it would clear a `NOT NULL` column.

### Creating and deleting rows

`CREATE (n:Customers {...})` inserts a row into the table the label names. The map
gives the columns, keys included. A column it leaves out takes its default, and the
statement returns the row the table holds:

```cypher
CREATE (c:Customers {customer_id: 3, name: 'Linus'}) RETURN c.name AS name, c.city AS city
// {"name": "Linus", "city": null}
```

`DELETE n` and `DETACH DELETE n` delete the row. The graph follows in the same
transaction: the new node, the deleted one and their own relationships are there, or
gone, for the rest of the statement.

- A plain `DELETE` of a node with a relationship raises, as for any node.
- So does a plain `DELETE` on a table that another table's foreign key cascades or
  sets null from. `DETACH DELETE` lets that key act, and a key that restricts raises
  its own error.
- Rows a cascade changes in other tables reach the graph at its next refresh.

### What is refused

Relabelling nodes, `MERGE`, writing relationships, and a `CREATE` with no label or
more than one are refused. Write those to the source table:

<!-- example: error reads its rows from its source tables -->
```cypher
MERGE (:Customers {customer_id: 4, name: "Linus"})
```

A tenant session (`plexaridb.tenant_id`) cannot create or delete these nodes, and a
table under row security takes no Cypher writes (see
[Privileges and row security](#privileges-and-row-security)).

### Whose rights a write uses

The write runs as the table's owner with `search_path` set to `pg_catalog, pg_temp`,
as PostgreSQL runs its own maintenance commands. So the table's triggers see the owner
as `current_user`, and must schema-qualify the objects they use.

The writer still needs the table's rights:

| Write | Rights |
|---|---|
| `SET`, `REMOVE` | `UPDATE` on each column written, `SELECT` on the values read back |
| `CREATE` | `INSERT` on each column given |
| `DELETE`, `DETACH DELETE` | `DELETE` on the table |

Inside a `SECURITY DEFINER` function, the function's owner also needs the `SET` and
`REMOVE` rights.

## Privileges and row security

**Your table's privileges decide its values.** A role without `SELECT` on the source
gets `permission denied` when a query reads a value, including through column grants.
The privileges on the store's own tables decide who can see that a node exists, its
label and its connections, as they do for a copy.

**Your table's row security decides which nodes exist.** Row security on a source
table applies to the graph as it does to the table. For a role a policy restricts, a
node whose row the policy hides is not there:

- it is not counted, and its id and key match nothing;
- every relationship with it at either end is gone too;
- this holds in Cypher and in `pdb_nodes` and `pdb_edges` alike.

For example, this policy shows the role `analyst` only the London customers:

<!-- example: not-runnable names a role the reader creates -->
```sql
ALTER TABLE shop.customers ENABLE ROW LEVEL SECURITY;
CREATE POLICY own_city ON shop.customers FOR SELECT TO analyst USING (city = 'London');
```

`analyst` then sees one customer, and only that customer's orders reach a customer:
`MATCH (o:Orders)-[:PLACED_BY]->(c:Customers) RETURN count(*)` counts the rows a join
of the two tables under the same policy returns. The policy is read under the
statement's snapshot, so a row that moves into the role's view shows at the next
statement once committed.

- **What it costs.** A restricted role's reads go through SQL: the store's own
  readers, its counts and its algorithms decline or refuse for it, in every graph of
  the database. Each node and each end of a relationship a scan meets, of any label or
  graph, is checked against its source a window at a time. Roles the policies do not
  restrict, and the table's owner, read as before.
- **A role not granted the table.** A role a source's policy restricts, but with no
  `SELECT` on the table or its key columns, sees none of that source's nodes rather
  than an error, as row security shows nothing to a role it gives no policy.
- **One role is judged.** A `SECURITY DEFINER` function that runs as a role other than
  its caller raises when either role is restricted, rather than combine two roles'
  policies.
- **Writes and refreshes.** Cypher writes to a source under row security are refused:
  they run as the table's owner, whom the policies do not bind. A refresh, a sync or
  `pdb_graph_store_build()` run by a role a source policy restricts is refused, since
  it would drop the rows it cannot see. The janitor and the owner run them.
- **What registration refuses.** A source under `FORCE ROW LEVEL SECURITY`, a policy
  that would bind the role owning the graph's tables, and a join table with row
  security on: a join table's row is a relationship with no map back to its row. A
  policy enabled later on a join table makes a restricted role's reads of that
  relationship type raise.
- **What still shows a count.** Planner estimates, table statistics and gaps in node
  ids carry totals, as they do for any table under row security.

The regress suite `plexaridb_topology_rls` and the isolation spec `topology_rls` test
this.

## Lookups by key

An equality on the key, `{customer_id: 2}` or `WHERE c.customer_id = 2`, goes straight
to the node through the key map rather than reading the label from the source:

```cypher
MATCH (c:Customers {customer_id: 2}) RETURN c.name AS name, c.city AS city
// {"name": "Grace", "city": "New York"}
```

That needs:

- a key of one column, of an integer, `text`, `varchar` or `uuid` type, compared with a
  value of the same kind;
- the key listed among the properties, as above. A filter on a key that is not a
  property matches nothing.

An equality on another property goes through the source's own index when the source
has one: `WHERE c.city = 'Paris'` asks the source's index on `city` for the matching
rows, then the key map for their nodes. That needs:

- a plain btree index on the source that leads with that column, neither partial nor on
  an expression;
- a `text` or `varchar` column compared with a string, or an integer column compared with
  an integer;
- every table the label spans to have such an index. With one that lacks it, the label is
  read in full.

Past 1,000 matching rows, the label is read in full instead.

Any other filter reads every row of the label and gives the same answer, more slowly.
A role without `SELECT` on the source gets the same error whether or not the key
exists. `plexaridb.scan_topology_key` turns both lookups off. Both work in the default
graph only, and only outside row security on the source. The regress suite
`plexaridb_topology_key` tests them.

## A table of connections

A table whose rows each connect one row to another can be registered as the
relationships themselves:

```sql
CREATE TABLE shop.people (person_id bigint PRIMARY KEY, name text NOT NULL);
CREATE TABLE shop.follows (
  follower_id bigint NOT NULL REFERENCES shop.people,
  followed_id bigint NOT NULL REFERENCES shop.people,
  since       date
);
INSERT INTO shop.people VALUES (1, 'Ada'), (2, 'Grace'), (3, 'Linus');
INSERT INTO shop.follows VALUES (1, 2, '2024-01-05'), (2, 3, '2024-03-01'), (3, 1, '2025-02-11');

SELECT * FROM pdb_mapped_graph_create_topology('default', 'shop.people',
       ARRAY['person_id'], NULL, ARRAY['person_id', 'name']);
SELECT pdb_mapped_graph_add_join_table('default', 'shop.follows',
       ARRAY['follower_id'], 'shop.people', ARRAY['followed_id'], 'shop.people',
       'FOLLOWS', p_other_columns_stay => true);
SELECT pdb_graph_store_build();
```

Each row is one relationship, from the node its first columns name to the node its
second columns name, and the row gets no node, so `(a)-[:FOLLOWS]->(b)` is one hop
rather than two through a node for the row:

```cypher
MATCH (a:People {person_id: 1})-[:FOLLOWS*1..2]->(b)
RETURN b.name AS reached ORDER BY reached
// {"reached": "Grace"}
// {"reached": "Linus"}
```

- Two rows between the same pair are two relationships.
- A row with a null end, or an end that names no row, makes none.
- Both ends must be tables registered in the graph, and the columns must match the types
  of the keys they name, a numeric's scale included: a key is matched by its text, so
  `5` and `5.00` are different keys.
- A relationship type has one source in a graph, so a second relation of the same type
  is refused.

Such a relationship reads none of the row's columns, so `r.since` reads null.
Registration refuses a table with other columns unless `p_other_columns_stay => true`
says that is understood. To read them, register the table as a node source instead, at
the cost of the extra hop:

```cypher
MATCH (:People)-[r:FOLLOWS]->(:People) RETURN r.since AS since LIMIT 1
// {"since": null}
```

Run `pdb_graph_store_build()` once the registration has committed, as above. Until
then the connections are read from the store's pending changes, which is slower. A
refresh and the change triggers keep a join table as they keep the rest. The regress
suite `plexaridb_topology_join` tests it.

## The default graph or a named one

Registered into the graph named `default`, as here, a topology graph reads through the
store's fast paths. Those serve only the default graph, and only while the database has
no other graph.
Every row in it then comes from a source table, so registration refuses a default graph
that holds nodes of its own, or nodes staged for a build.
`pdb_mapped_graph_drop('default')` removes what the registration added and leaves the
default graph empty and usable.

Any other name makes a named graph, which queries select with
`plexaridb.current_graph`. Creating one, even an empty one, closes the fast paths for
every graph in the database, and graph queries answer through SQL. The regress suite
`plexaridb_topology_default` tests this.

A query in a named graph meets the nodes of every graph that share its labels before it
tests their membership. Their source tables are not read for values, so a role needs
`SELECT` only on the sources of the graph it queries, and on those of any node added to
that graph with `pdb_add_node_to_graph`. That holds for a parallel plan too, whether its
membership join runs in the workers or above them. The regress suite
`plexaridb_topology_key` tests serial plans and all three parallel shapes.

A query whose node scan reaches its answer in a way other than a membership join on one
graph still reads the sources of every graph that shares the label, as the querying role.
A source under row security is read for its keys even when its values are not needed.

## Changing the source tables

Registration gives each source table an anchor: a view in the schema
`plexaridb_sources`, named `a` and a number, over the columns the graph reads (the
key, the foreign keys of its relations, a join table's two ends, and the listed
properties). It returns no row and grants nothing. Through it, PostgreSQL itself
knows the graph depends on those columns, so DDL that would break the graph is
refused with PostgreSQL's own message, and what `CASCADE` drops the graph follows in
the same transaction.

| On a source table | What happens |
|---|---|
| `DROP TABLE` | Refused: `cannot drop table ... because other objects depend on it`. |
| `DROP TABLE ... CASCADE`, `DROP SCHEMA ... CASCADE` | The table leaves the graph in the same transaction: its nodes, its relationships, and the relations and join tables that lead to it. |
| `DROP COLUMN` of a column the graph reads | Refused. |
| `DROP COLUMN ... CASCADE` of a listed property | The property leaves the label, with a notice. The nodes stay. |
| `DROP COLUMN ... CASCADE` of a foreign key | That relation's relationships leave the graph. The nodes stay. |
| `DROP COLUMN ... CASCADE` of a key, or of a join table's column | The table leaves the graph, as for `DROP TABLE ... CASCADE`. |
| `ALTER COLUMN ... TYPE` of a column the graph reads | Refused, even to a wider type. See below. |
| `RENAME COLUMN` | Followed. A property keeps the name Cypher reads it by, and reads and writes reach the renamed column. Two columns that swap names keep their properties. |
| `RENAME` the table, `SET SCHEMA` | Followed: the graph holds the table by its OID. |
| `TRUNCATE` | Allowed. The next refresh empties the label. |
| `ATTACH` / `DETACH PARTITION`, dropping a partition | Allowed. Only the parent's columns are anchored, and reads follow the parent. |
| `DROP VIEW` of the anchor itself | Refused. |

The regress suite `plexaridb_topology_ddl` has a case for each row, and
`scripts/check-topology-ddl.sh` fails the build when a row has none. The isolation
spec `topology_ddl` tests a drop beside a read. A `DROP ... CASCADE` waits for a read
of the table's values to finish, and a count beside it sees all of the table's nodes
until the drop commits and none after.

### Changing a column the graph reads

To change a column's type, or drop a listed property without `CASCADE`, release the
table, change it, and bind it again in one transaction:

```sql
BEGIN;
SELECT pdb_mapped_source_release('default', 'shop.customers');
ALTER TABLE shop.customers ALTER COLUMN city TYPE varchar(80);
SELECT pdb_mapped_source_bind('default', 'shop.customers');
COMMIT;
```

`pdb_mapped_source_bind` checks the table against the graph. A key column and a
foreign-key column must still be there. The key must keep its type and its unique
index. A listed property whose column is gone leaves the label, with a notice. Then
the anchor is made again. A transaction that releases a table and does not bind it
fails at commit. While a table is released, reads of its values and refreshes refuse
it.

A key cannot change type, because the graph finds a node by the text of its key. To
change it, remove the table with `pdb_mapped_source_unregister`, change the key,
and register the table again. Its nodes get new ids.

### Removing one table

`pdb_mapped_source_unregister('default', 'shop.orders')` takes one table out of
the graph: its nodes, its relationships, the relations and join tables that lead to
it, and its anchor. The table and its rows stay, and it can be registered again.
`pdb_mapped_graph_drop` removes every table's anchor with the graph.

### Who may

Release, bind and unregister take the graph's owner (or a superuser). Release and
bind also take a member of the role that owns the table. The anchor belongs to the
graph's owner, and only these functions make or drop one.

### When the event triggers do not run

The graph follows `CASCADE` and renames through event triggers, which do not run
under `session_replication_role = replica`, in single-user mode, or with
`event_triggers = off` (PostgreSQL 17 and later). A change made then is not followed,
so what reads the table refuses instead. A read of its values fails with
`... has no anchor` or `... is not the column its topology graph registered as ...`,
and so do a refresh and a bind. Counts the store serves keep their old answer until
the table is removed with `pdb_mapped_source_unregister`.

### After a restore

`pg_dump` writes the anchors as views, after their tables, by their columns' names,
so a restore binds them to the right columns. It does not write the graph, so a
restored anchor is held by no graph and still refuses DDL on its table.
`pdb_mapped_anchors_orphaned()` lists such anchors with their tables, and
`pdb_mapped_anchors_drop_orphaned()` drops them. Registering a table drops an
orphaned anchor over it. The TAP test `068_topology_anchor_restore` tests this.

## Limits

- The source is named as `schema.table`, is a table rather than a view, and has a
  unique index on `NOT NULL` key columns of an integer, `numeric`, `text`, `varchar` or
  `uuid` type (not `char(n)`, whose padding the change log keeps and the node map drops). You
  must own it.
- A `SECURITY DEFINER` function that reads these values needs both its owner and its
  caller to hold `SELECT` on the source, and so does a materialized view's refresh, for
  its owner and the role running it. Otherwise it gets `permission denied`.
- Tenant ownership in `properties` is not available for these nodes, as the store holds
  no values to read it from.
- A graph holds its nodes one way: a copying and a topology source do not mix in one
  graph.
- A column, index, hot property (`pdb_store_register_hot_property`) or constraint on a
  topology label is refused, and
  registration refuses a label that has one. Index the source table instead. Full-text
  indexes see no values for these nodes.
- A filter on a property with no index on the source reads every row of the label, as does
  a range or a pattern: `WHERE n.email = 'x'` uses an index on `email`, and
  `WHERE n.email STARTS WITH 'x'` does not.
- In a database that holds a topology graph, `properties ->> 'k'` on any node is read
  through the whole row rather than one key, so reads of a native graph's properties in
  that database are slower. Their answers do not change.
- `MERGE`, label changes and relationship writes are refused, as are writes to
  `pdb_nodes` and `pdb_edges` that reach the graph. Property writes, `CREATE` and
  `DELETE` go to the source row: see [Writing through Cypher](#writing-through-cypher).
- After a Cypher `CREATE` or `DELETE`, the next refresh syncs the same rows again and
  gives their relationships new ids; the relationships themselves do not change.
- A `REPEATABLE READ` transaction open across a `pdb_mapped_graph_drop()` of a
  topology graph can read nulls for that graph's nodes.

The tests for this page: `plexaridb_mapped_graph`, `plexaridb_topology_default`,
`plexaridb_topology_key`, `plexaridb_topology_join`, `plexaridb_topology_writes`,
`plexaridb_topology_rls`, `plexaridb_topology_ddl`, the isolation specs
`mapped_refresh_open_txn`, `topology_write_conflict`, `topology_rls` and `topology_ddl`,
and the TAP test `068_topology_anchor_restore`.
