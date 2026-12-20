---
title: Health and metrics
description: The one HTTP listener on plexaridb-bolt — GET /health and GET /metrics on --metrics-port, loopback by default, with optional mTLS.
---

`plexaridb-bolt` serves Bolt. Beside it, it can open one HTTP listener for health checks and Prometheus scraping. That listener serves two paths, `GET /health` and `GET /metrics`, and nothing else. There is no REST API.

## Options

| Option | Environment variable | Default | Meaning |
|--------|---------------------|---------|---------|
| `--metrics-port PORT` | `PLEXARIDB_METRICS_PORT` | `0` (disabled) | Port serving `/health` and `/metrics` |
| `--metrics-bind-address ADDR` | `PLEXARIDB_METRICS_BIND_ADDRESS` | `127.0.0.1` | Address the metrics socket binds |
| `--metrics-tls-cert FILE` | `PLEXARIDB_METRICS_TLS_CERT` | — | TLS certificate for the metrics port |
| `--metrics-tls-key FILE` | `PLEXARIDB_METRICS_TLS_KEY` | — | TLS private key for the metrics port |
| `--metrics-tls-ca FILE` | `PLEXARIDB_METRICS_TLS_CA` | — | Require a client certificate signed by this CA |

The metrics socket binds loopback unless `--metrics-bind-address` gives another address. `--bind-address` applies to the Bolt socket only, and turning Bolt authentication on or off does not change the metrics bind. When the metrics socket binds beyond loopback without mTLS, the server logs a `WARN` at start.

The install paths (`docker-compose.yml`, `docker/Dockerfile`, the Helm chart and `deploy/k8s`) start the server with `--metrics-port 8080 --metrics-bind-address 0.0.0.0`, because probes and scrapers reach the container or pod address. The Helm and Kubernetes liveness and readiness probes hit `/health` on port 8080, the port named `metrics`.

```bash
plexaridb-bolt \
  --port 7687 \
  --metrics-port 8080 \
  --pg-connstr "dbname=plexaridb host=/var/run/postgresql user=postgres"
```

## Requests

- `GET /health` and `GET /metrics` match exactly. A query string is allowed (`/health?x=1`).
- Any other path answers `404`, including `/healthzzz` and `/metrics/x`.
- Another method on `/health` or `/metrics` answers `405`.
- A request is capped at 64 KB. A larger request, or a `Content-Length` that is negative, non-numeric or too large, answers `400`.
- No CORS header is sent. Responses carry `X-Content-Type-Options: nosniff`, `X-Frame-Options: DENY`, `Cache-Control: no-store`, `Referrer-Policy: no-referrer`, and `Strict-Transport-Security` over TLS.

## Securing the port

The listener checks no credential. The `--api-key*` and `--jwt-*` options authenticate Bolt sessions only.

**mTLS** is the supported way to authenticate a scrape. `--metrics-tls-cert` and `--metrics-tls-key` give the metrics port its own TLS context. `--metrics-tls-ca` makes it require a client certificate signed by that CA; given without the metrics port's own certificate and key it stops the server at start. `--tls-min-version` applies to the metrics port too.

Without `--metrics-tls-cert`/`--metrics-tls-key`, the metrics port uses the main TLS context (`--tls-cert`/`--tls-key`, with its `--tls-client-auth` mode) if one is configured. Otherwise it is plaintext.

Without mTLS, restrict the port by network: leave it on loopback, or put it behind a Kubernetes NetworkPolicy and keep it off any Ingress.

## `GET /health`

```bash
curl http://localhost:8080/health
```

```json
{"status":"ok","uptime_seconds":57905,"version":"0.1.0",
 "connections":{"bolt":0,"http":1},
 "pool":{"total":2,"idle":2,"max":100,"checkouts":1}}
```

`status` is `ok`, or `degraded` when the connection pool is exhausted (no idle connection, and the pool at its maximum). A degraded answer has HTTP status `503`.

## `GET /metrics`

Prometheus text format. A request whose `Accept` header asks for `application/openmetrics-text` gets OpenMetrics.

The series, by what they describe:

- **The server process:** `process_start_time_seconds`, `process_resident_memory_bytes`,
  `process_open_fds`.
- **Build and liveness:** `plexaridb_build_info`, `plexaridb_up`,
  `plexaridb_uptime_seconds`.
- **Open connections:** `plexaridb_connections_active{type="bolt"|"http"}`.
- **The PostgreSQL connection pool:** `plexaridb_pool_total`, `plexaridb_pool_idle`,
  `plexaridb_pool_max`, `plexaridb_pool_checkouts_total`.
- **Connections accepted, by type, and errors:** `plexaridb_requests_total{type}`,
  `plexaridb_errors_total`.
- **Reads from and writes to Bolt clients' sockets:**
  `plexaridb_bolt_socket_reads_total`, `plexaridb_bolt_socket_writes_total`.
- **Statements with parameters, by the form they went to PostgreSQL in:**
  `plexaridb_bolt_params_total{form="packed"|"json"}`.  Parameters that are all
  nulls, booleans, integers, strings, lists and maps go packed (see
  `--packed-params`); the rest go as JSON text.
- **Bolt connections served:** `plexaridb_bolt_loop_connections_total`, all under
  `loop="0"` (the server runs every connection on one scheduler; see
  [Threads](/protocols/bolt/#threads)).
- **Per-operation counts and latency**, each with `op="cypher"|"algorithm"|"bolt"`:
  `plexaridb_op_success_total`, `plexaridb_op_errors_total`,
  `plexaridb_op_duration_ms` (histogram).
- **Cypher plan-cache aggregates**, read by `pdb_cypher_cache_stats()` on a pool
  connection:
  - `plexaridb_plan_cache_hits_total`, `plexaridb_plan_cache_misses_total`,
    `plexaridb_plan_cache_hit_ratio`;
  - `plexaridb_plan_cache_entries`, `plexaridb_plan_cache_memory_bytes`,
    `plexaridb_plan_cache_max_memory_bytes`;
  - `plexaridb_plan_cache_stale_evictions_total`, `plexaridb_plan_cache_lru_evictions_total`.

Every series carries `database="<name>"`, taken from the connection string and escaped per the exposition format. No label value holds graph data: `scripts/check-metrics-labels.sh` holds that rule.

Node counts by label and relationship counts by type are not exported: label and type names are graph data, and anyone who reached the port could read them. Read the graph's composition over SQL, as a role allowed to see it:

```sql
SELECT node_type, count(*) FROM pdb_nodes GROUP BY 1;
SELECT * FROM pdb_cypher('MATCH (n) RETURN labels(n) AS labels, count(*) AS nodes');
```

## Queries over HTTP

The server has no REST API for queries. Instead:

- **Neo4j drivers and tools** connect over [Bolt](/protocols/bolt/).
- **PostgreSQL clients** call `pdb_cypher(query text, params jsonb)` over SQL. To offer that over HTTP, [PostgREST](https://postgrest.org/) can expose the function as an RPC endpoint; requests then run under PostgreSQL's own roles and row security.
- **Neo4j's HTTP Query API** (`/db/{name}/query/v2`) is not served.

## Change capture

The optional `cdc` module (`sql/modules/optional/cdc.sql`) keeps a log of graph changes that consumers read with SQL functions.

The change log is opt-in, because every graph write copies its rows into it. Turn it on with `PDB_OPTIONAL_MODULES=cdc` (see [Deployment](/operations/deployment/)).

Consumer groups read it with:

- `pdb_cdc_consumer_start(p_consumer_group text, p_topic text DEFAULT NULL)` starts a group now: it is delivered the changes committed from then on. A group never started reads from the log's beginning.
- `pdb_cdc_poll(p_consumer_group text, p_topic text DEFAULT NULL, p_batch_size int DEFAULT 100)` returns the next batch of changes after the group's position, at most `p_batch_size` of them. Batches follow commit order: a transaction's changes come together, in the order it wrote them, whatever sequence numbers they drew. A poll does not move the position, so polling again before a commit returns the same batch, and a lost answer loses nothing.
- `pdb_cdc_commit(p_consumer_group text, p_topic text, p_seq_id bigint)` acknowledges the batch, named by the `seq_id` of its last change, and moves the position past it. Any other `seq_id`, or a commit with no batch polled, is refused.
- `pdb_cdc_status(p_consumer_group text DEFAULT NULL)` reports each group's last committed `seq_id` and its lag: the committed changes it has not acknowledged yet.
- `pdb_cdc_cleanup(p_retention_hours int DEFAULT 168)` deletes changes older than the retention period that every group has acknowledged.

The isolation spec `cdc_concurrent` and the regress test `plexaridb_write_triggers` check these: a transaction committed after a later one is still delivered, a batch smaller than the backlog leaves the rest for the next poll, and a repeated poll returns the same batch.

A reader that keeps its own position can read the log by snapshot pairs with `pdb_cdc_feed_start()` and `pdb_cdc_feed_read()`.

## Next steps

- [Bolt protocol](/protocols/bolt/) — Neo4j driver compatibility and authentication
- [Quickstart](/getting-started/quickstart/) — install the extension and load data
- [Deployment](/operations/deployment/) — Helm chart and Kubernetes manifests (Bolt 7687, metrics 8080)
