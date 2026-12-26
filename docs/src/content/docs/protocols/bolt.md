---
title: Bolt Protocol
description: Connect any Neo4j driver to PlexariDB using the built-in Bolt protocol server. Same wire protocol, same drivers, PostgreSQL underneath.
---

PlexariDB ships `plexaridb-bolt`, a standalone daemon written in Rust (the cargo workspace in `bolt/`) that speaks the Neo4j Bolt wire protocol. Point a Neo4j driver at PlexariDB's host and port instead of Neo4j's.

The server turns Bolt messages into `pdb_cypher()` calls on pooled PostgreSQL connections, so every query runs inside a PostgreSQL transaction.

The official Python driver is tested. The JavaScript, Java, Go and .NET drivers speak the same protocol and should connect the same way, but are not tested.

If you're moving an existing Neo4j application, start with the [Neo4j migration guide](/getting-started/neo4j-migration/).

## Supported Bolt versions

The server negotiates the protocol version during the Bolt handshake:

| Version | Status |
|---------|--------|
| Bolt 5.0 – 5.6 | Supported |
| Bolt 4.4 | Supported |
| Bolt 4.3 | Supported |
| Bolt 4.1 | Supported |

The accepted versions are listed in `bolt/src/wire.rs`; the server takes the highest one a driver proposes. From Bolt 5.1 the credentials travel in `LOGON` rather than `HELLO`, and `LOGOFF` returns the connection to the unauthenticated state; `TELEMETRY` is accepted and answered. Bolt 5.7 and later are not offered: they report failures in a format the server does not send. The Python driver's test suite runs with `neo4j` 5.28.

One Neo4j concept does not carry over: the session `database` selector. The server always uses the PostgreSQL database from its `--pg-connstr`. The `db` field in HELLO/BEGIN/RUN is accepted but ignored. To target multiple graphs, use PlexariDB's named graphs via Cypher/SQL.

## Starting the server

`plexaridb-bolt` runs as a separate process alongside PostgreSQL (it is not a background worker). Build it from the repository root:

```bash
bash scripts/install-rust.sh   # once: the Rust toolchain bolt/rust-toolchain.toml pins
make bolt                      # cargo build --release --locked; installs ./plexaridb-bolt
```

The build needs only the Rust toolchain: the server reaches PostgreSQL through tokio-postgres and does TLS through rustls, so it needs neither libpq nor OpenSSL. Its crates are pinned by `bolt/Cargo.lock`.

Start it with a connection string to the database where the `plexaridb` extension is installed:

```bash
plexaridb-bolt \
  --port 7687 \
  --pg-connstr "dbname=plexaridb host=/var/run/postgresql user=postgres" \
  --log-level info
```

Key options (see `plexaridb-bolt --help` for the full list):

| Option | Default | Purpose |
|--------|---------|---------|
| `--port PORT` | `7687` | Bolt listen port |
| `--metrics-port PORT` | `0` (disabled) | HTTP port serving only `/health` and `/metrics` ([Health and metrics](/protocols/http-api/)); binds `127.0.0.1` unless `--metrics-bind-address` is given |
| `--pg-connstr STR` | `dbname=contrib_regression` | PostgreSQL connection string — **always set this** |
| `--bind-address ADDR` | `::` (dual-stack) | Bind address for the Bolt socket |
| `--max-connections N` | `100` | Maximum concurrent client connections |
| `--pool-min N` / `--pool-max N` | `2` / max-connections | PostgreSQL connection pool bounds |
| `--pool-wait-ms N` | `3000` | How long a login waits for a pool connection when none is free, before it is refused with a retryable error; `0` refuses at once |
| `--threads N` | `0` (a quarter of the processors, at least 1 and at most 4) | Worker threads serving Bolt connections, 0 to 64; see [Threads](#threads) |
| `--eager-begin` | off | Send a transaction's `BEGIN` to PostgreSQL when it arrives; see [When a transaction starts](#when-a-transaction-starts) |
| `--packed-params on\|off` | `on` | Send all-scalar/list/map parameters in PackStream form rather than JSON text; see below |
| `--unix-socket PATH` | — | Additionally listen on a Unix-domain socket |
| `--log-level LEVEL` | `info` | `error`, `warn`, `info`, `debug`, `trace` |
| `--require-tls` | off | Refuse plaintext connections (needs `--tls-cert`/`--tls-key`) |
| `--rate-limit N` | `0` (unlimited) | Max queries/second per client IP |
| `--rate-limit-burst N` | 5 × `--rate-limit` | Queries a client IP may send at once before the rate limit applies |
| `--max-conns-per-ip N` | `0` (unlimited) | Concurrent connection cap per IP |
| `--client-idle-timeout N` | `300` | Close idle client connections after N seconds |
| `--cursor-ttl N` | `120` | Expire a result cursor idle for N seconds; each `PULL` or `DISCARD` resets it; `0` = never |
| `--auth-timeout N` | `10` | Close a connection not authenticated within N seconds |
| `--tls-handshake-timeout N` | `10` | Close a connection whose TLS handshake takes longer than N seconds |
| `--statement-timeout N` | `30` | `statement_timeout` for the pooled backends, in seconds; `0` = none |
| `--max-result-bytes N` | `268435456` | Largest result one statement may buffer, in bytes |
| `--advertised-address HOST:PORT` | `localhost:<port>` | Address returned in ROUTE responses |
| `--read-addresses LIST` | — | More READ addresses for ROUTE responses, comma-separated |
| `--slow-log-threshold N` | `0` (off) | Log operations slower than N milliseconds |
| `--slow-log-no-query` | off | Leave the query text out of the slow log |

With `--packed-params on`, a statement whose parameters are all nulls, booleans, integers, strings, lists and maps reaches PostgreSQL through `pdb_cypher_bolt_packed`, which decodes them straight into the engine's parameter map; any other value (a float, bytes, a temporal or spatial value, a string holding a NUL) sends that statement's parameters as JSON text, and so does every statement on a database without that function or not in UTF-8. `BOLT_PACKED_PARAMS` sets the same. `drivers/python/tests/test_bolt_packed_params.py` checks both forms give a client the same replies.

Most options have environment-variable equivalents (`PLEXARIDB_BIND_ADDRESS`, `PLEXARIDB_USER_FILE`, `BOLT_REQUIRE_TLS`, …); a flag given on the command line wins over its variable, and a number outside its range stops the server at start with a message naming the setting. Secrets have file-based variants (`--pg-user-file`, `--pg-password-file`, `--api-key-file`, `--jwt-secret-file`) suitable for Docker/Kubernetes secrets. The [deployment guide](/operations/deployment/) covers the Helm chart and StatefulSet, which expose Bolt on 7687 and the metrics port on 8080.

In the Docker environment the server is already running with `--port 7687 --metrics-port 8080 --metrics-bind-address 0.0.0.0 --insecure-open-access`: no authentication, reachable from outside the container. That is for development only; see [Authentication](#authentication). Compose publishes the port on the host's `127.0.0.1`, unless `PDB_BIND_ADDRESS` names another address; Docker Engine older than 28.0.0 still lets other machines on the same local network reach it there.

### When a transaction starts

By default the server answers a driver's `BEGIN` at once, but holds it back and sends
it to PostgreSQL together with the transaction's first statement. The backend is then
woken once for the two. As a result:

- Until the first statement, an open Bolt transaction holds no PostgreSQL transaction.
  Its session shows in `pg_stat_activity` as idle, not idle in transaction.
- The PostgreSQL transaction starts with the first statement.
- A transaction that runs nothing commits or rolls back without reaching PostgreSQL.

Two kinds of `BEGIN` go to PostgreSQL when they arrive: one that carries a timeout,
and every `BEGIN` under `--eager-begin`. `drivers/python/tests/test_bolt_begin.py` runs
each of these with and without the flag.

### Threads

The server runs its connections on `--threads` worker threads of one scheduler
(`BOLT_THREADS` in the environment; the flag wins). `--threads 1` is the server on one
thread.

- **Sessions.** Each connection is one task, which holds its PostgreSQL session while
  it is authenticated. So a session's statements run in order, and no two sessions
  share a PostgreSQL session or a transaction
  (`drivers/python/tests/test_bolt_threads.py`).
- **Limits.** `--max-connections`, `--max-conns-per-ip` and the pool bounds count
  across all threads.
- **Metrics.** `plexaridb_bolt_loop_connections_total` on the metrics port counts the
  connections served; with one scheduler it reports them all under `loop="0"`.

A thread is worth a processor when many clients write at once; the PostgreSQL backends
need the rest, which is why the default stops at 4.

## Connecting with Neo4j drivers

The Python example mirrors the driver test suite; the JavaScript and Java ones show the same calls in those drivers, untested.

### Python (`neo4j`)

```python
from neo4j import GraphDatabase

driver = GraphDatabase.driver("bolt://localhost:7687", auth=("neo4j", "password"))
driver.verify_connectivity()

with driver.session() as session:
    result = session.run(
        "MATCH (n:Person) RETURN n.name AS name ORDER BY name"
    )
    for record in result:
        print(record["name"])

driver.close()
```

When no authentication is configured on the server, any credentials are accepted (see [Authentication](#authentication)).

### JavaScript (`neo4j-driver`)

```javascript
const neo4j = require('neo4j-driver');

const driver = neo4j.driver(
  'bolt://localhost:7687',
  neo4j.auth.basic('neo4j', 'password')
);

const session = driver.session();
try {
  const result = await session.run(
    'MATCH (n:Person) RETURN n.name AS name ORDER BY name'
  );
  for (const record of result.records) {
    console.log(record.get('name'));
  }
} finally {
  await session.close();
  await driver.close();
}
```

### Java

```java
import org.neo4j.driver.*;

try (Driver driver = GraphDatabase.driver(
        "bolt://localhost:7687",
        AuthTokens.basic("neo4j", "password"))) {
    try (Session session = driver.session()) {
        Result result = session.run(
            "MATCH (n:Person) RETURN n.name AS name ORDER BY name");
        while (result.hasNext()) {
            System.out.println(result.next().get("name").asString());
        }
    }
}
```

Use plain `bolt://` URIs (or `bolt+s://` with TLS). PlexariDB is a single server, not a cluster, so the routing-table machinery behind `neo4j://` URIs isn't needed; the server does answer ROUTE requests with its own `--advertised-address`.

### LangChain, LlamaIndex and MCP

PlexariDB ships no LangChain or LlamaIndex adapter and no MCP server.
LangChain's and LlamaIndex's own Neo4j integrations use the Neo4j driver over
Bolt, but they are not tested with PlexariDB, and they may call Neo4j
procedures that PlexariDB does not implement.

## Parameters

Cypher `$parameters` work as in Neo4j. The server converts PackStream values to JSONB and binds them into `pdb_cypher()`:

```python
with driver.session() as session:
    result = session.run(
        "MATCH (n:Person) WHERE n.name = $name RETURN n.age AS age",
        {"name": "Alice"},
    )
    print(result.single()["age"])

    # Lists too
    result = session.run("UNWIND $items AS x RETURN x", {"items": [10, 20, 30]})
    print([r["x"] for r in result])   # [10, 20, 30]
```

A driver's WGS-84 point is stored as the one `point()` makes from the same coordinates: a longitude past 180 or -180 is taken around the globe, and a latitude past 90 or -90 is refused (`test_driver.py`: `test_a_point_parameter_is_the_point_that_point_makes`).

Returned values map back to driver-native types; full nodes and relationships are returned as Bolt Node/Relationship structures with their labels and properties.

## Transactions

Bolt transactions map directly onto PostgreSQL transactions — `BEGIN`/`COMMIT`/`ROLLBACK` messages become the corresponding SQL on the pooled connection, so you get real MVCC atomicity.

```python
# Explicit transaction
with driver.session() as session:
    tx = session.begin_transaction()
    tx.run("CREATE (n:Person {name: 'Diana', age: 28})")
    tx.run(
        "MATCH (a:Person {name: 'Alice'}), (d:Person {name: 'Diana'}) "
        "CREATE (a)-[:KNOWS]->(d)"
    )
    tx.commit()   # both statements commit atomically, or neither

# Managed transaction functions (with driver-side retry)
def create_friendship(tx, n1, n2):
    tx.run(
        "MATCH (a:Person {name: $n1}), (b:Person {name: $n2}) "
        "CREATE (a)-[:KNOWS]->(b)",
        n1=n1, n2=n2,
    )

with driver.session() as session:
    session.execute_write(create_friendship, "Bob", "Charlie")
    count = session.execute_read(
        lambda tx: tx.run("MATCH (n:Person) RETURN count(n) AS c").single()["c"]
    )
```

Error recovery follows Bolt semantics: after a failed statement the connection enters the FAILURE state, the driver sends RESET, and the session keeps working. This holds inside explicit transactions too — after a failed transaction you can `begin_transaction()` again on the same session.

```python
with driver.session() as session:
    try:
        session.run("MATCH (n RETURN n").single()   # syntax error
    except Exception:
        pass
    print(session.run("RETURN 99 AS val").single()["val"])   # 99 — session survives
```

## Error codes

Query and protocol failures are reported with Neo4j-compatible status codes, so driver-side error classification (including retry of `TransientError`) works unchanged:

- `Neo.ClientError.Statement.SyntaxError` — Cypher parse failure
- `Neo.ClientError.Statement.TypeError` — type mismatch
- `Neo.ClientError.Schema.ConstraintValidationFailed` — constraint violation
- `Neo.ClientError.Security.Unauthorized` — authentication failure
- `Neo.ClientError.Request.Invalid` — protocol violation
- `Neo.TransientError.Transaction.DeadlockDetected` — retryable deadlock
- `Neo.TransientError.General.DatabaseUnavailable` — PostgreSQL connection lost

## Authentication

By default no authentication is configured and the server accepts any credentials ("open access"), on loopback only.

To enable authentication, the server's pool login (the user in `--pg-connstr`) must be an authenticator role that holds nothing itself and may switch to each mapped role:

<!-- example: needs roles -->
```sql
-- the pool login holds nothing; it may switch to each mapped role
CREATE ROLE plexaridb_authenticator LOGIN NOINHERIT;
GRANT tenant_a, tenant_b TO plexaridb_authenticator;
```

Then start the server with API keys, JWT, or both:

```bash
# API keys: drivers authenticate with basic auth, password = the key;
# /run/secrets/api_keys holds lines "ROLE KEY"
plexaridb-bolt --pg-connstr 'host=... user=plexaridb_authenticator' \
    --api-key-map /run/secrets/api_keys ...

# JWT: drivers authenticate with bearer tokens (HMAC-SHA256) carrying
# {"role": "tenant_a", "aud": "plexaridb", "exp": ...}
plexaridb-bolt --pg-connstr 'host=... user=plexaridb_authenticator' \
    --jwt-secret-file /run/secrets/jwt_secret --jwt-audience plexaridb ...
```

A credential proves a PostgreSQL role, and the session runs as that role or not at all. The driver's user name (the principal) is never a role.

- **API keys.** `--api-key-map FILE` lists one key per line as `ROLE KEY`; the basic-auth password in `HELLO`/`LOGON` is compared, in constant time, against every key, and the session runs as the matching key's role. A single `--api-key` (or `--api-key-file`) needs `--api-key-role ROLE`.
- **JWT.** With `--jwt-secret`, a bearer token proves the string in its top-level `role` claim. `exp` is required, and `--jwt-audience` must be set: a token is honoured only when issued for this server. A token without a `role`, or with `"none"`, is refused. `--jwt-issuer ISS` also refuses a token whose `iss` is not `ISS`, and `--jwt-no-nbf-check` stops checking `nbf` (not before).
- **Kerberos** (GSSAPI) is not supported. With authentication configured, a login with the `kerberos` scheme, like any scheme but `basic` and `bearer`, is refused. The old `--gssapi-keytab`, `--gssapi-service` and `--gssapi-role-map` settings stop the server at start, so a deployment that sets them is not left open.
- **The pool login** (`--pg-connstr`'s user) must be an authenticator that holds nothing, or the server refuses to start:
  - not a superuser, and not `BYPASSRLS`;
  - a member of each mapped role `WITH INHERIT FALSE`;
  - no privilege on the graph tables, and owner of none of the extension's objects.
- **The mapped roles.** After `SET ROLE` the server checks `current_user` and refuses a role that is:
  - a superuser, `BYPASSRLS` or `CREATEROLE`;
  - the authenticator itself, or the graph tables' owner;
  - a member of `pg_read_all_data`, `pg_write_all_data`, the server-file roles or `pg_signal_backend`;
  - under the role backstop, a role without the tenant prefix.
- **A role's stored settings.** PostgreSQL applies `ALTER ROLE ... SET` only at a login, and a Bolt session reaches its role by `SET ROLE`, so the server applies the role's stored scope settings itself: `plexaridb.tenant_id`, `current_user_id`, `allowed_labels`, `allowed_edge_types`, `allowed_operations`, `acl_node_predicate`, `acl_edge_predicate` and `acl_traversal_mode`. It sets them before the switch, checks they are in force and out of the role's reach after it, and clears them before the connection is reused.
  - Grant the pool login `SET` on each setting a mapped role stores: `GRANT SET ON PARAMETER plexaridb.tenant_id TO plexaridb_authenticator;`.
  - The logon is refused, with the setting named in the server's log, if the pool login lacks that grant, if the role (or a role it belongs to) holds `SET` on the setting itself, or if the role stores any other setting.
  - Store the settings per role: one stored for the whole database or for all roles reaches the pool login too, and the server then refuses every logon.
- **Re-login, LOGOFF and RESET.** A `LOGON` resets the session to the authenticator before judging the new credential, and clears every result the earlier login left unread; a failed one leaves no role. `LOGOFF` returns the PostgreSQL connection to the pool and the session to the unauthenticated state. `RESET` keeps the role; if it cannot roll back, the connection is closed.
- **Failed logins.** A connection is closed after repeated failed logins, and an address with many recent failures is refused for a while (`bolt/src/limits.rs`). A connection must authenticate within `--auth-timeout` seconds, and before it does it holds no PostgreSQL connection.
- **Message size.** Before login, a message may be at most 64 KiB. After login, it may be at most 16 MiB, which bounds a statement's text and its parameters together (`bolt/src/wire.rs`). A larger message closes the connection. A statement a driver sends in the same write as its login gets the larger limit once the login succeeds. A large message behind a failed login is held to 64 KiB, so the connection closes without answering it (`test_bolt_auth.py`: `test_a_large_first_query_pipelined_behind_the_login_is_answered`, `test_a_large_message_before_any_login_is_closed`, `test_a_large_message_behind_a_failed_login_is_closed_unread`). For a larger load, split the rows across several statements.
- **Open access.** With no credential configured, every client runs as the pool login, so the server listens on loopback (or a unix socket) only, unless `--insecure-open-access` is given. That flag is for development: the Helm chart and the Kubernetes manifest leave it off, so an install with no credential is unreachable rather than open.
- **TLS client certificates** (`--tls-client-auth`) gate the connection; a certificate proves no role.

These credentials authenticate Bolt sessions only; the metrics port checks none (see [Health and metrics](/protocols/http-api/#securing-the-port)). Failed auth returns `Neo.ClientError.Security.Unauthorized`; a credential whose role cannot serve a session is refused the same way.

For network security, the server supports TLS (`--tls-cert`/`--tls-key`, minimum version 1.2 or 1.3 with `--tls-min-version`), mutual TLS (`--tls-ca`, `--tls-client-auth required`), and `--require-tls` to refuse plaintext. TLS is rustls with its fixed modern cipher suites; `--tls-ciphers` is refused at start. See [TLS hardening](https://github.com/plexari/plexaridb/blob/main/docs/security/tls.md).

The server's own connections to PostgreSQL honour libpq's `sslmode` (`disable`, `allow`, `prefer`, `require`, `verify-ca`, `verify-full`) and `sslrootcert` in `--pg-connstr`, and `PGSSLMODE`, `PGSSLROOTCERT`, `PGHOST`, `PGPORT`, `PGUSER`, `PGPASSWORD` and `PGDATABASE` as libpq does; a Unix socket takes no TLS. SCRAM channel binding (`-PLUS`) is not offered. PostgreSQL's own `pg_hba.conf` rules still apply to the server's backend connection.

## Conformance status

The Bolt server is exercised by the Python driver suite in `drivers/python/tests/` (%%tests.boltTests%% tests; `test_driver.py` is the conformance part), which the local pre-merge gate runs. It covers:

- **Connectivity** — connect, `verify_connectivity()`, context managers, direct connection with the official `neo4j` driver
- **Queries** — MATCH with properties, parameterized queries, UNWIND, aggregation (`count`, `avg`), result keys, record access by key/index/`data()`, full node returns, relationship patterns
- **Transactions** — explicit begin/commit, `execute_read`, `execute_write` (create + delete lifecycle)
- **Concurrency** — 10 simultaneous sessions from one pool, multiple sequential queries per session, connection reuse with `max_connection_pool_size=1`
- **Error recovery** — RESET after query errors, new transactions after failed transactions, 5 consecutive error/recovery cycles in one session, pool recovery after errors
- **Robustness** — 100-row results, 20 rapid connect/query/close cycles, CREATE with and without RETURN, invalid Cypher returning errors instead of dropping the connection

Run it yourself against a live server:

```bash
cd drivers/python && python -m pytest tests/ -v
```

On real LDBC SNB SF100 data against Neo4j 5.26 Community on the same host, recorded %%bench.real_sf100.bolt_date%%, the Bolt path measured a %%bench.real_sf100.bolt_geomean%% geometric-mean speedup, faster on %%bench.real_sf100.bolt_wins%% queries; self-run and unaudited. See [Benchmarks](/performance/benchmarks/) for the method and the losses.

## Architecture

```
┌────────────────────┐      ┌──────────────────────────┐
│  Your application  │      │    PostgreSQL server     │
│  (Neo4j driver)    │      │  ┌────────────────────┐  │
└─────────┬──────────┘      │  │ plexaridb extension│  │
          │ Bolt (TCP 7687) │  │   pdb_cypher()     │  │
          ▼                 │  └────────────────────┘  │
┌────────────────────┐      └────────────┬─────────────┘
│  plexaridb-bolt    │ tokio-postgres    │
│  (Rust) handshake ·├───────────────────┘
│  PackStream codec ·│
│  tokio I/O · pool  │
└────────────────────┘
```

1. The driver sends a Bolt `RUN` message (Cypher + parameters).
2. The server decodes PackStream parameters to JSONB.
3. It executes `pdb_cypher($1, $2::jsonb)` on a pooled PostgreSQL connection, the query and parameters bound, never spliced into the statement text (`bolt/src/sql.rs`).
4. JSONB rows are encoded back to Bolt `RECORD` messages (nodes/relationships become Bolt structs), followed by `SUCCESS`.

Because the data lives in PostgreSQL, physical backups and streaming replication cover it, and the same data is queryable with SQL at the same time. (`pg_dump` carries the graph's nodes, relationships and named graphs, not yet every table the graph uses: see [Backups](/operations/backups/#logical-backups-pg_dump).)

## Next steps

- [Neo4j migration guide](/getting-started/neo4j-migration/) — moving an existing app and its data
- [Cypher overview](/cypher/overview/) — supported language surface
- [Health and metrics](/protocols/http-api/) — `/health` and `/metrics` on the same daemon
- [Deployment](/operations/deployment/) — Docker, Helm, Kubernetes
