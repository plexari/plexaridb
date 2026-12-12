---
title: Writing Data with Cypher
description: Creating, upserting, updating, and deleting nodes and relationships in PlexariDB, including label semantics and transactional behavior.
---

All Cypher writes go through the same `pdb_cypher()` entry point as reads and execute inside the surrounding PostgreSQL transaction — a `ROLLBACK` undoes Cypher mutations along with any SQL changes. Every example runs on each test run of the docs, in order, and the results shown as comments are checked.

A write query without a `RETURN` clause yields a single mutation-stats row (`nodes_created`, `relationships_created`, `properties_set`, ...), every counter zero when it changed nothing — see the [overview](/cypher/overview/#write-statements-return-mutation-stats).

## CREATE

The examples continue from the sample graph on [Querying](/cypher/querying/#sample-data).
<!-- examples: after cypher/querying.md -->

Create a node and return it in one statement:

```cypher
CREATE (p:Person {name: "Frank", age: 31}) RETURN p
// {"p": {"_id": 9, "age": 31, "name": "Frank", "_labels": ["Person"]}}
```

Create several nodes and relationships in one pattern:

```cypher
CREATE (g:Person {name: "Grace"})-[:LEADS]->(pr:Project {name: "Apollo"})
RETURN g.name AS lead, pr.name AS project
// {"lead": "Grace", "project": "Apollo"}
```

Connect existing nodes by matching first:

```cypher
MATCH (f:Person {name: "Frank"}), (g:Person {name: "Grace"})
CREATE (f)-[r:KNOWS {since: 2026}]->(g)
RETURN type(r) AS created
// {"created": "KNOWS"}
```

Parameters work everywhere a literal does:

```sql
SELECT * FROM pdb_cypher(
  'CREATE (n:Person {name: $name, age: $age}) RETURN n.name AS name',
  '{"name": "Heidi", "age": 27}'::jsonb);
-- {"name": "Heidi"}
```

For bulk ingestion, `UNWIND $rows AS row CREATE ...` with a JSONB array parameter is far faster than one `pdb_cypher()` call per row; for very large loads use [`pdb_graph_bulk_load`](/getting-started/neo4j-migration/#roll-your-own-bulk-load).

A relationship `CREATE` over many rows checks every row before it writes any. A row
that fails writes nothing of the clause. The rows are then written together, ids drawn in
row order.

The clause writes one row at a time instead, with the same result, in two cases:

- a row could see what the rows before it wrote, such as a property computed by a
  subquery;
- `plexaridb.create_edge_batch = off`.

The regress suite `plexaridb_create_endpoints` tests both paths.

A `MERGE` of a path over many rows matches each row in turn, and writes the paths of the rows
that matched nothing together, as the `CREATE` above writes its rows. A row whose pattern
repeats one not yet written waits for that write, so it matches the path the earlier row
created. The nodes and relationships created are the same as when each row's path is created
before the next row is matched; their ids are drawn in another order (every row's first node,
then every row's second, as a `CREATE` draws them), and a change log or an audit trail lists
the statement's nodes before its relationships.

Each row's path is created in its turn instead when the pattern has:

- a node or relationship bound by an earlier clause, or a variable named twice;
- an undirected relationship;
- a path variable;
- an `ON CREATE` or `ON MATCH` action;
- a function call or a subquery in a property map.

It is also created in its turn where the `CREATE` above writes a row at a time: under a tenant
or row security, or with a create hook or a trigger outside the extension. And it is with
`plexaridb.merge_path_batch = off`.

The regress suite `plexaridb_merge_errors` compares the two paths' rows.

New nodes written together, by a `CREATE` or by a `MERGE` that creates, are written the way `COPY` writes rows. Each of the extension's triggers on the node table runs as an `INSERT` statement would run it, and the same privileges are checked: `INSERT` on each column written. The rows written, and any error, are the same as the statement's.

An `INSERT` statement writes them instead when the node table has any of these:

- row security;
- a `CHECK` constraint;
- a generated column;
- a trigger outside the extension.

It also writes them when a tenant is set, or when `plexaridb.create_node_batch_direct = off`.

The regress suite `plexaridb_create_endpoints` compares the two paths' rows. The TAP test `049_node_batch_privileges` holds the privilege checks.

### Rules and auditing

The extension writes its tables with statements that a rule cannot apply to, so `CREATE RULE` (and `CREATE OR REPLACE RULE`) on the node, relationship and other graph tables is refused, with an error naming the table. A write that finds a rule anyway (one put in place where the library was not loaded, or written into the catalog directly) fails with an error naming the table and the rule. To audit writes, use an `AFTER` trigger on the table: every Cypher write runs it, whether it writes one row or many. Triggers do not fire under `session_replication_role = replica`. The regress suite `plexaridb_create_endpoints` tests the refusal, the write-time error and the trigger audit.

A relationship id is unique. A `CREATE` that draws an id a loader already used fails
with a unique violation (the isolation spec `edge_identity_concurrent`). So if you load
relationships with ids of your own, keep them out of the range `pdb_edge_id_seq` draws
from, or move the sequence past them before other writers run.

## MERGE

`MERGE` matches the pattern if it exists, creates it if it doesn't — the upsert primitive. `ON CREATE SET` runs only when it creates, `ON MATCH SET` only when it matches.

The first run finds no node, so `ON CREATE` fires:

```cypher
MERGE (p:Person {name: "Ivan"})
ON CREATE SET p.created = true
ON MATCH  SET p.seen = true
RETURN p.name AS name, p.created AS created, p.seen AS seen
// {"name": "Ivan", "created": true, "seen": null}
```

The same statement again finds the node, so `ON MATCH` fires:

```cypher
MERGE (p:Person {name: "Ivan"})
ON CREATE SET p.created = true
ON MATCH  SET p.seen = true
RETURN p.name AS name, p.created AS created, p.seen AS seen
// {"name": "Ivan", "created": true, "seen": true}
```

`MERGE` on a relationship is the idempotent way to connect nodes — re-running it never duplicates the edge:

```cypher
MATCH (f:Person {name: "Frank"}), (i:Person {name: "Ivan"})
MERGE (f)-[r:KNOWS]->(i)
RETURN type(r) AS rel
// {"rel": "KNOWS"}
```

The whole property map in `MERGE (p:Person {name: "Ivan"})` participates in matching: a node only matches if *all* listed properties are equal. Keep the merge key minimal and set the rest with `ON CREATE SET`. A uniqueness constraint is what makes the key unique under concurrent writers (see [Schema commands](#schema-commands)).

For a load, merge on the key and set the rest in a `SET` clause:

<!-- example: not-runnable a load: $rows is the client's parameter -->
```cypher
UNWIND $rows AS r
MERGE (p:Person {id: r.id})
SET p.name = r.name
```

Over many rows, this form writes in a few statements. The `MERGE` creates the nodes it needs together, and a later row with the same key binds the node an earlier row created. The `SET` writes every row's value in one statement. A `MERGE` with `ON CREATE` or `ON MATCH` writes one row at a time instead, with the same result. So does a `SET` whose value reads a node, such as `SET p.n = p.n + 1`. So does a write under a graph scope or row security, or to nodes with a user trigger, and so does the load with `plexaridb.merge_node_batch = off` or `plexaridb.set_row_batch = off`. The regress suite `plexaridb_cypher_merge_remove` runs every shape both ways and compares the answers.

When the nodes the `SET` writes were in the graph at its last build, their new properties are staged as store versions rather than updated through the node table, each under its row lock. This happens only when no trigger the update would fire has work to do: the session has neither a tenant nor a user scope set, no constraint naming the key, no typed column or full-text index for it, and none of the optional triggers on the node table (immutable properties, schema validation, automatic embeddings, change capture). A node another transaction has changed since the statement began sends the whole `SET` back to the update, which answers it as before. Either way, every read, through Cypher or SQL on `pdb_nodes`, sees the new values. Off: `plexaridb.set_row_version`. The regress suite `plexaridb_cypher_merge_remove` compares both paths' answers and reads, and the isolation spec `set_row_version` holds the concurrent cases.

The load above can also run as passes over its rows rather than a row at a time. It takes the `MERGE`'s locks for the whole batch, looks up every key at once under one snapshot, writes the nodes it finds as store versions under the conditions above, and creates the rest together. It applies when:

- the statement ends at the `SET`, with no `RETURN`;
- the `MERGE` has one label and one key, and a uniqueness constraint holds that key;
- there is one `SET` item, and it is not the key;
- the rows are a parameter or a literal list, and the key and the value are each a field of the row;
- every key is a string or a whole number. A key with no node gets one, holding the last value its rows set, when that value is a string, number or boolean and the `MERGE` would create it in a batch (`plexaridb.merge_node_batch` on, no `ON CREATE`, no create hook).

Otherwise, or when a node is not what its key named once it is locked, the batch goes unwritten to the row-at-a-time path. The answers are the same either way: a key that repeats takes its last row's value, and every row counts one property set. Off: `plexaridb.merge_batch_operator`. The regress suite `plexaridb_cypher_merge_remove` runs each case with the switch on and off and compares the answers and the nodes, and the isolation spec `merge_batch_operator` holds the concurrent cases.

### Concurrent MERGE

Two concurrent `MERGE`s of the same pattern never both create it. Each `MERGE` locks its pattern before it looks for it, and holds the lock to the end of its transaction:

- Under READ COMMITTED, the second `MERGE` waits, then matches what the first created.
- Under REPEATABLE READ and SERIALIZABLE, a `MERGE` that would create a pattern another transaction created after this transaction's snapshot was taken fails with SQLSTATE `40001` (serialization failure). It fails whether or not it had to wait. Retry the transaction.
- PostgreSQL's serializable snapshot isolation does not cover the graph tables: their access method takes no predicate locks. This check, not SSI, keeps a `MERGE` from creating a duplicate there.

What counts as "the same pattern":

- The labels in any order, the properties by value (`1` and `1.0` are one key).
- A relationship's endpoints either way round, so `(a)-[:T]->(b)`, `(b)<-[:T]-(a)` and `(a)-[:T]-(b)` are one pattern.
- The statement's graph (its `USE`, or `plexaridb.current_graph`). `MERGE`s in different graphs never wait for each other.
- `apoc.merge.node` and `apoc.merge.relationship` take the same lock as the Cypher `MERGE` of their pattern, and match and create in the statement's graph.
- `pdb_merge_upsert(label, key, items)` and `pdb_merge_upsert_changed` treat each item as `MERGE (n:<label> {<key>: <value>})` followed by `SET n += <item>`. They take that pattern's lock, compare the key by value (`1` and `"1"` are two keys), match and create in the statement's graph, and take new ids from the node sequence.
  - A batch takes its items' locks sorted by key before its first item, so two batches do not deadlock each other.
  - A batch beside a Cypher `MERGE` over many rows of the same keys can still meet `40P01`, because the two sort differently.

The guarantee is for identical patterns. `MERGE` matches by containment, so `MERGE (n:A {k: 1})` and `MERGE (n:A:B {k: 1})` can each create a node of their own.

#### Limits of the lock

The lock is in the extension's own advisory-lock space, so a `pg_advisory_lock` in your application neither blocks a `MERGE` nor is blocked by one. It is striped: a transaction holds at most 256 `MERGE` locks per graph, however many patterns it merges. Two different patterns share a stripe once in 256, and then one waits for the other needlessly. That figure is for two single patterns: a statement that merges a hundred distinct patterns holds about a third of the stripes, and two such statements share one almost surely.

A `MERGE` over many rows takes its locks in one sorted order before its first row. So two statements that merge overlapping patterns in different orders do not deadlock each other.

A statement that will take 32 stripes or more first takes a gate on its graph, also held to the end of the transaction. Transactions that load with `MERGE` in bulk therefore run one after another in a graph, and each commits, whatever their patterns; a `MERGE` of a few patterns takes no gate and waits only for the stripes it shares. Under `plexaridb.tenant_id` the gate is the tenant's own, so one tenant's load does not hold up another's; a load with no tenant takes its turn with every tenant's.

Two transactions can still deadlock across statements; that fails with SQLSTATE `40P01`, which is retryable like `40001` (over Bolt it is `Neo.TransientError.Transaction.DeadlockDetected`, which a driver's managed transaction retries). The cases:

- a transaction that merges a few patterns and later runs a bulk `MERGE`, beside another bulk transaction; the same holds within one statement that has a small `MERGE` clause before a bulk one;
- a superuser session that changes `plexaridb.tenant_id` between two bulk statements of one transaction, beside another that does the same;
- transactions of many statements that each stay under 32 stripes;
- `apoc.merge.node` and `apoc.merge.relationship` called many times in a transaction: they lock one pattern a call and take no gate;
- a multi-statement `MERGE` with no tenant beside a tenant's bulk load;
- a bulk transaction that waits for a row another transaction has locked, when that transaction then runs a bulk `MERGE` itself.

A bulk transaction left open, or prepared and not resolved, holds its graph's gate: other bulk `MERGE` statements in the graph wait for it.

The REPEATABLE READ check keeps a table of recent creators in shared memory: 16,384 entries in sets of four, about 420 kB, allocated at server start. When the table cannot rule a creation out, the check fails safe with `40001`.

A restart clears the table. No transaction's snapshot survives a restart, but a prepared transaction does. So where prepared transactions are enabled (`max_prepared_transactions` above 0), the first `MERGE` check after a restart treats every earlier creation as unknown. A REPEATABLE READ transaction that spans that moment may get a retryable `40001`.

Pinned by the isolation specs `merge_lock` and `merge_snapshot` and by `plexaridb_merge_errors`.

## SET

Update individual properties, several at a time:

```cypher
MATCH (p:Person {name: "Frank"})
SET p.age = 32, p.title = "staff engineer"
RETURN p.age AS age, p.title AS title
// {"age": 32, "title": "staff engineer"}
```

`+=` merges a map into existing properties (upserting keys, leaving others intact); `=` replaces all properties:

```cypher
MATCH (p:Person {name: "Frank"})
SET p += {city: "Berlin", title: "principal engineer"}
RETURN p.city AS city, p.title AS title, p.age AS age
// {"age": 32, "city": "Berlin", "title": "principal engineer"}

MATCH (p:Person {name: "Heidi"})
SET p = {name: "Heidi", team: "platform"}
RETURN p
// {"p": {"_id": 12, "name": "Heidi", "team": "platform", "_labels": ["Person"]}}
```

Setting a property to `null` removes it, same as Neo4j.

## Label semantics

Nodes carry a list of labels. `CREATE` accepts multiple labels, `SET` **adds** a label (it never replaces existing ones), and `REMOVE` takes one away:

```cypher
CREATE (a:Person:Alumni {name: "Judy"}) RETURN labels(a) AS labels
// {"labels": ["Person", "Alumni"]}

MATCH (p:Person {name: "Frank"}) SET p:Contractor RETURN labels(p) AS labels
// {"labels": ["Person", "Contractor"]}

MATCH (p:Person {name: "Frank"}) REMOVE p:Contractor RETURN labels(p) AS labels
// {"labels": ["Person"]}
```

`MATCH (n:Label)` matches any node whose label list *contains* that label, so `MATCH (n:Person)` still finds `Person:Contractor` nodes. Under the hood labels live in the `node_labels` array of `pdb_nodes`, with the first label doubling as the primary `node_type` — relevant when you mix Cypher with direct SQL access. See the [graph data model](/concepts/graph-model/).

## REMOVE

Removes properties or labels (label form shown above):

```cypher
MATCH (p:Person {name: "Frank"})
REMOVE p.title
RETURN p.title AS title, p.city AS city
// {"title": null, "city": "Berlin"}
```

## DELETE and DETACH DELETE

`DELETE` removes relationships, or nodes that have no relationships left. Deleting a connected node is an error — exactly Neo4j's behavior:

```cypher
MATCH (f:Person {name: "Frank"})-[r:KNOWS]->(i:Person {name: "Ivan"})
DELETE r
// {"labels_added": 0, "nodes_created": 0, "nodes_deleted": 0, "labels_removed": 0, "properties_set": 0, "_mutation_stats": true, "relationships_created": 0, "relationships_deleted": 1}
```

<!-- example: error DeleteConnectedNode -->
```cypher
MATCH (g:Person {name: "Grace"}) DELETE g
// ERROR: ConstraintVerificationFailed: DeleteConnectedNode — cannot delete
//        node … because it still has relationships; use DETACH DELETE
```

`DETACH DELETE` removes the node together with all of its relationships, regardless of direction:

```cypher
MATCH (g:Person {name: "Grace"}) DETACH DELETE g
// {"labels_added": 0, "nodes_created": 0, "nodes_deleted": 1, "labels_removed": 0, "properties_set": 0, "_mutation_stats": true, "relationships_created": 0, "relationships_deleted": 2}
```

Scope your deletes — `MATCH (n) DETACH DELETE n` wipes the entire current graph:

```cypher
MATCH (p:Person) WHERE p.name IN ["Frank", "Heidi", "Ivan", "Judy"]
DETACH DELETE p
// {"labels_added": 0, "nodes_created": 0, "nodes_deleted": 4, "labels_removed": 0, "properties_set": 0, "_mutation_stats": true, "relationships_created": 0, "relationships_deleted": 0}
```

## FOREACH

Runs update clauses (`CREATE`, `SET`, `DELETE`, `MERGE`, nested `FOREACH`) once per list element. Useful for data-driven mutations without `UNWIND`:

```cypher
FOREACH (x IN ["Trent", "Wendy"] | CREATE (:Person {name: x, source: "import"}))
// {"labels_added": 2, "nodes_created": 2, "nodes_deleted": 0, "labels_removed": 0, "properties_set": 4, "_mutation_stats": true, "relationships_created": 0, "relationships_deleted": 0}
```

A common pattern is flagging every node along a path: `MATCH p = ... FOREACH (n IN nodes(p) | SET n.on_route = true)`. Note `FOREACH` variables are only visible inside the parentheses; use `UNWIND` when you need the elements as rows afterwards.

## Batched writes: CALL { ... } IN TRANSACTIONS

Large mutations can be committed in batches of subtransactions, bounding memory and lock lifetimes:

```cypher
MATCH (p:Person)
CALL { WITH p SET p.audited = true } IN TRANSACTIONS OF 2 ROWS
RETURN count(p) AS updated
// {"updated": 7}
```

`IN TRANSACTIONS` without `OF n ROWS` uses the default batch size.

A subquery without `RETURN` runs for its effects: every outer row goes on
once, whether the body matched nothing or several rows.

A failed batch rolls back: its writes and deletes are undone. `ON ERROR`
decides what follows:

- `ON ERROR FAIL` (the default) raises. The batches are subtransactions of
  the statement's transaction, so the whole statement rolls back.
- `ON ERROR CONTINUE` runs the next batch. Every outer row stays; for the
  rows of the failed batch, the subquery's variables are null.
- `ON ERROR BREAK` stops at the failed batch. Its rows, and those of the
  batches that did not run, stay with the subquery's variables null.

```cypher
UNWIND [1, 0, 2, 4] AS i
CALL { WITH i CREATE (n:Item {num: 100 / i}) RETURN n }
  IN TRANSACTIONS OF 1 ROWS ON ERROR CONTINUE
RETURN i, n.num AS num
// {"i": 1, "num": 100}
// {"i": 0, "num": null}
// {"i": 2, "num": 50}
// {"i": 4, "num": 25}
```

Under `ON ERROR CONTINUE` or `BREAK`, `REPORT STATUS AS s` binds each row's
status, as Neo4j does. `s` is a map with these keys:

- `started`;
- `committed`;
- `transactionId`, the batch's;
- `errorMessage`, null unless the batch failed.

Under `BREAK`, the rows after the failure never started.

```cypher
UNWIND [1, 0, 2] AS i
CALL { WITH i CREATE (n:Item {num: 100 / i}) }
  IN TRANSACTIONS OF 1 ROW ON ERROR CONTINUE REPORT STATUS AS s
RETURN i, s.committed AS committed, s.errorMessage AS error
// {"i": 1, "error": null, "committed": true}
// {"i": 0, "error": "/ by zero", "committed": false}
// {"i": 2, "error": null, "committed": true}
```

The clauses after the `CALL` see the statement as the batches that
committed left it (`plexaridb_cypher_call_intx` pins these answers).

## Schema commands

Constraint and index DDL is available through Cypher as well:

```cypher
CREATE CONSTRAINT customer_email FOR (c:Customer) REQUIRE c.email IS NOT NULL

CREATE CONSTRAINT FOR (p:Person) REQUIRE p.age IS :: INTEGER

CREATE CONSTRAINT FOR ()-[r:BOUGHT]-() REQUIRE r.since IS NOT NULL

DROP CONSTRAINT customer_email IF EXISTS

CREATE INDEX IF NOT EXISTS FOR (n:Person) ON (n.email)

SHOW CONSTRAINTS

SHOW INDEXES

CREATE DATABASE sales IF NOT EXISTS

USE sales SHOW CONSTRAINTS
```

- **`IF EXISTS` and `IF NOT EXISTS`** go after the name, as in Neo4j 5. PlexariDB also
  takes `IF EXISTS` before it.
- **`CREATE DATABASE`** creates a named graph. Without `IF NOT EXISTS` it fails when the
  graph exists.
- **Each command is a statement on its own.** A `USE` may come first to name the graph
  the command runs in. `CREATE`, `DROP` and `SHOW DATABASE` take no `USE`, as in Neo4j.

### Constraints

- **Names.** A constraint keeps the name you give it, or gets `constraint_<8 hex>`;
  `DROP CONSTRAINT` takes that name.
- **Every writer is checked.** A constraint is checked on every write to its label or
  relationship type, by Cypher (every `CREATE`, `MERGE`, `SET` and `REMOVE`, and a label
  added to an existing node), SQL and Bolt alike. A node is checked against the
  constraints of each of its labels.
- **Existing data is checked first.** `CREATE CONSTRAINT` refuses a constraint the data
  already breaks.
- **A constraint belongs to a graph**: the one `plexaridb.current_graph` or a `USE`
  names. One declared in the default graph governs everything in the default graph; one
  declared in a named graph governs what is created in that graph, and a node added to
  the graph later answers to the graph it was created in.
- **Uniqueness.** `IS UNIQUE` and `IS NODE KEY` hold on nodes. Of two transactions
  writing one key, the second waits for the first and fails only if the first commits,
  with the driver's `ConstraintError`. A node missing a member of a unique key is not
  checked, as in Neo4j, and numbers compare by value, so `1` and `1.0` are one key.
  Creating a uniqueness constraint holds off writers while it reads the existing nodes.
  Relationship uniqueness is refused.
- **Where a constraint's keys live.** A new uniqueness constraint on one property keeps
  its keys in the graph store, as the node values the store already holds, so a write
  under it adds no row to a key table. Of two transactions writing the same key, for a
  transaction's first 256 keys the second writer waits for the first, as above. Beyond
  those, both writes go through and the second transaction to commit fails at its commit.
  A constraint on a label that already has nodes in the store's last build keeps its keys
  in the `pdb_node_unique_keys` table, until a build holds them and they are moved.
  `pdb_graph_constraint_keys_home('name', true)` moves a constraint's keys into the store,
  and `false` moves them back to the table. It is withheld from `PUBLIC`: the extension's
  owner or a superuser runs it, or grants `EXECUTE` on it.
  `plexaridb.constraint_keys_in_store = off` keeps new constraints' keys in the table.
  The isolation spec `node_unique_keys_store`, the regress suite
  `plexaridb_cypher_merge_remove` and the TAP test `048_store_unique_keys` (a crash and a
  standby) test this.

### Indexes

`CREATE INDEX FOR (n:Person) ON (n.email)` declares an index on one node property.

- **It is not ready at once.** The next graph store build fills it, and the janitor runs
  that build after the declaration commits, so no `pdb_graph_store_build()` call is
  needed. Until then `SHOW INDEXES` reports `POPULATING`, then `ONLINE`, and lookups scan
  the label with the same answer.
- **Its type comes from the values**: all integers or all strings. If the values are a
  mix, lookups keep scanning the label.
- **A `TEXT` index** serves equality, not `CONTAINS`.
- **A uniqueness constraint** on one property declares its index under the constraint's
  name, and `DROP CONSTRAINT` removes it. `DROP INDEX` of a constraint's index is
  refused.
- **`DROP INDEX <name>`** removes a declared index at the next build.
- **Refused:** `POINT` indexes, indexes on more than one property, and indexes on
  relationships.
- `SHOW INDEXES` lists declared indexes only: a property registered as a typed column
  with `pdb_store_register_node_column` is not an index.

The TAP test `044_janitor_builds_index` and the regress suite `plexaridb_cypher_show`
test this.

### How MERGE uses an index

In the default graph of a database with one graph, three things make `MERGE` faster
without changing what it does: the node, the rows returned and the counters are the
same. Each has an off switch, and the regress suite `plexaridb_cypher_merge_remove` and
the isolation specs `node_unique_keys` and `merge_match_native` test them.

- **Lookup by index.** `MERGE (p:Person {id: $id})` on an indexed property finds its node
  through the index rather than reading every node of the label, including nodes written
  since the last build. On a label with no nodes in the last build, such as a load into a new
  label, the lookup reads only the nodes written since the build, this transaction's included.
  Under a uniqueness constraint on the property, the build keeps each node's key, and the
  lookup reads those keys and the nodes written since.
  The default graph is looked up this way whether or not the database also holds named
  graphs; a statement in a named graph reads the label's nodes.
  Off: `plexaridb.merge_key_pairs`, `plexaridb.pairs_unbuilt_label` for the new label,
  `plexaridb.store_key_section` for the constraint's keys, and `plexaridb.scan_key_pairs`
  for the same lookup in a `MATCH`.
- **Locking the match directly.** The nodes found are checked and locked by the `MERGE`
  itself, with the row lock `SELECT ... FOR UPDATE` takes. A concurrent writer is waited
  for as before. This needs `SELECT` and `UPDATE` on the node table, no row security, no
  label scope or tenant, and pattern values that are strings, numbers or booleans. The
  lock takes the row the match read and asks only whether a newer committed version
  exists. Off: `plexaridb.merge_match_native`, and `plexaridb.merge_lock_read_row` to
  read the row again.
- **Create with the properties.** `MERGE (p:Person {id: $id}) SET p.name = $name`, when
  it creates the node, inserts it with `name` set rather than inserting and then
  updating. Not when the node table has a trigger of yours (or the change-capture
  module's, graph hooks or automatic embeddings), which still see an insert then an
  update, nor when the label requires a property. Over many rows (`UNWIND $rows AS r
  MERGE (p:Person {id: r.id}) SET p.name = r.name`), each node the `MERGE` creates is
  inserted with its first row's value. A node it matched is not written again when it
  already holds the value and no other row of the `SET` names it. A later row whose key an
  earlier row created still writes its own value. Off: `plexaridb.merge_set_on_create`.

## Ending another session's transaction

`TERMINATE TRANSACTIONS` ends the transactions you name by the `transactionId`s that
`SHOW TRANSACTIONS` prints. A `transactionId` is a client backend's process id.

- It takes the ids as strings, integers, or a parameter holding one or a list.
- It answers Neo4j's `transactionId`, `username` and `message` for each.
- Any other id is refused, and only a backend with an open transaction is signalled. The regress suite
`plexaridb_cypher_write` tests it.

## Next steps

- [Querying](/cypher/querying/) — reading back what you wrote
- [Functions](/cypher/functions/) — expression toolbox for SET and CREATE values
- [Quickstart](/getting-started/quickstart/) — end-to-end build-and-query walkthrough
