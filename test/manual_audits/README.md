# Manual security audits

Scripts that simulate adversarial scenarios against PlexariDB
deployments.  Not part of the automated regression suite — they
require specific environment setup (multiple PG roles, fresh logins,
docker access) and are run by hand during security reviews.

## Scripts

| Script | What it tests | Findings doc |
|---|---|---|
| `multi_tenant_isolation.sql` | RLS + per-role-GUC isolation across two tenants; cross-tenant read/write attempts, `SET ROLE` bypass, APOC bypass, auxiliary-table leaks | [`docs/security/multi-tenant.md`](../../docs/security/multi-tenant.md) |

## Running

The scripts assume a PlexariDB container at `plexaridb-dev`.  Adjust
container name in commands if different.

```bash
docker cp test/manual_audits/multi_tenant_isolation.sql plexaridb-dev:/tmp/
docker exec plexaridb-dev psql -U postgres -d plexaridb \
    -f /tmp/multi_tenant_isolation.sql
```

The script cleans up after itself (DROP ROLE + DELETE the test
nodes/edges).  If it errors out partway, run the cleanup block at
the top manually.

## Why not in test/sql/

The pg_regress harness can't easily test multi-role / multi-connection
scenarios — it runs everything as one superuser session.  These
audits need fresh PG connections per role to exercise per-role GUC
defaults correctly (which is itself one of the things being tested:
a role's own tenant setting does not reach a session that switches to
the role).
