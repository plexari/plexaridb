# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""Times graph reads under the two row-security setups a multi-tenant
deployment runs, on the generated graph bench/rls/load_scale.sh builds:

  tenant  the core policies (pdb_enable_rls), one role reading as tenant
          ta (1% of the nodes), tb (10%) and tc (50%);
  grant   the enterprise grant policies (pdb_enable_graph_rls), with roles
          granted label P, labels P and Q, and every label with
          relationship type L withheld.

Each setup installs its policies and roles, rebuilds the graph store (a
store records the policies' node groups only when built with them on), and
times the reads run.py times as a superuser, as each role, and as each role
with the store's row filter off, so the reads take their SQL form.  Each
setup also records what every role should see, counted by plain SQL as the
superuser, so the counts the passes return can be checked.  The watchdog
and memory limits are run.py's.

    python3 bench/rls/scale.py --container NAME --port PORT --dbname DB \\
        --setup tenant|grant --out FILE [--pass NAME] [--cleanup]

--cleanup drops the roles the setups create (the database is the caller's).
"""
import argparse
import json
import time

import run

# Anchors are P nodes of one tenant: 300 * k + r has label P and lies in
# the tenant of residue r.  A tenant's passes hop from its own anchors (a
# role cannot see another tenant's), and a superuser pass hops from the
# same ones, for the ratio; the grant roles all see tenant ta's.
ANCHOR_STEPS = [7, 4099, 21011, 55003, 99991]
RESIDUE = {'ta': 0, 'tb': 5, 'tc': 30}


def anchors(n, tenant):
    return [300 * (k % (n // 300) or 1) + RESIDUE[tenant] for k in ANCHOR_STEPS]

run.HOPS = {
    'one hop': ("SELECT count(*) FROM pdb_cypher('MATCH (a:P)-[:K]->(b) "
                "WHERE id(a) = {x} RETURN b')", 5, True),
    'two hops': ("SELECT count(*) FROM pdb_cypher('MATCH (a:P)-[:K]->()-[:K]->(c) "
                 "WHERE id(a) = {x} RETURN DISTINCT c')", 5, True),
    'walk *1..3': ("SELECT count(*) FROM pdb_cypher('MATCH (a:P)-[:K*1..3]->(c) "
                   "WHERE id(a) = {x} RETURN DISTINCT c')", 3, False),
}
run.WHOLE = {
    'count P': "SELECT * FROM pdb_cypher('MATCH (n:P) RETURN count(n)')",
    'count Q': "SELECT * FROM pdb_cypher('MATCH (n:Q) RETURN count(n)')",
}
run.PR_S = 1800

TENANT_ROLE = 'rls_scale_tenant'
GRANT_ROLES = {
    # role: (labels granted, relationship types granted)
    'rls_scale_one': (['P'], ['K', 'L']),
    'rls_scale_several': (['P', 'Q'], ['K', 'L']),
    'rls_scale_withheld': (['P', 'Q', 'R'], ['K']),
}
SQL_FORM = 'SET plexaridb.store_row_filter = off'
WHOLE = list(run.WHOLE)


def passes(setup):
    """name: (session settings, whole-graph counts, run PageRank, anchor
    tenant).  The SQL-form passes leave PageRank out, as run.py's do."""
    p = {'superuser': ([], WHOLE, True, 'ta')}
    if setup == 'tenant':
        for t, share in (('ta', '1%'), ('tb', '10%'), ('tc', '50%')):
            if t != 'ta':
                p[f'superuser, {t} anchors'] = ([], [], False, t)
            s = [f"SET plexaridb.tenant_id = '{t}'", f'SET ROLE {TENANT_ROLE}']
            p[f'tenant {t} ({share})'] = (s, WHOLE, True, t)
            p[f'tenant {t} ({share}), SQL form'] = ([SQL_FORM] + s, WHOLE, False, t)
    else:
        for role, (labels, types) in GRANT_ROLES.items():
            name = f"{'+'.join(labels)} granted, {'+'.join(types)} types"
            p[name] = ([f'SET ROLE {role}'], WHOLE, True, 'ta')
            p[f'{name}, SQL form'] = ([SQL_FORM, f'SET ROLE {role}'], WHOLE, False, 'ta')
    return p


def sql(args, *stmts):
    conn = run.connect(args)
    cur = conn.cursor()
    cur.execute('SET search_path = plexaridb, public, pg_catalog')
    out = None
    for s in stmts:
        cur.execute(s)
        out = cur.fetchall() if cur.description else out
    conn.close()
    return out


def drop_roles(args):
    for r in [TENANT_ROLE] + list(GRANT_ROLES):
        sql(args, f"""DO $$ BEGIN
            IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '{r}') THEN
              DROP OWNED BY {r}; DROP ROLE {r};
            END IF; END $$""")


def setup(args, record):
    """Installs one setup's policies and roles on the scratch database and
    rebuilds the store.  The other setup's policies are taken off first."""
    drop_roles(args)
    have_ent = sql(args, "SELECT count(*) FROM pg_extension WHERE extname = 'plexaridb_enterprise'")[0][0]
    if args.setup == 'tenant':
        if have_ent:
            sql(args, 'SELECT pdb_disable_graph_rls()')
        sql(args, 'SELECT pdb_enable_rls()', f'CREATE ROLE {TENANT_ROLE} NOLOGIN',
            f"SELECT pdb_grant_tenant_access('{TENANT_ROLE}')")
    else:
        sql(args, 'SELECT pdb_disable_rls()')
        if not have_ent:
            # The enterprise extension attaches its hash chain to the audit
            # log it finds, so the log is created first.
            sql(args, 'SELECT plexaridb.pdb_audit_log_create()',
                'CREATE EXTENSION plexaridb_enterprise')
        for role, (labels, types) in GRANT_ROLES.items():
            sql(args, f'CREATE ROLE {role} NOLOGIN', f"SELECT pdb_grant_tenant_access('{role}')",
                *[f"SELECT pdb_grant_label('{role}', '{l}', 'SELECT')" for l in labels],
                *[f"SELECT pdb_grant_relationship('{role}', '{t}', 'SELECT')" for t in types])
        sql(args, 'SELECT pdb_enable_graph_rls()')
    record['policies'] = sql(args, "SELECT tablename, policyname FROM pg_policies "
                                   "WHERE schemaname = 'plexaridb' ORDER BY 1, 2")
    t = time.time()
    sql(args, 'SELECT pdb_graph_store_build()')
    record['store_build_s'] = round(time.time() - t)
    run.log('store built', record['store_build_s'], 's')


def expected(args, record):
    """What each pass should count, from plain SQL as the superuser."""
    rows = sql(args, "SELECT properties->>'tenant_id', node_type, count(*) FROM pdb_nodes GROUP BY 1, 2")
    by = {(t, l): n for t, l, n in rows}
    def count(label, tenants=None):
        return sum(n for (t, l), n in by.items() if l == label and (tenants is None or t in tenants))
    exp = {}
    for name, (_, whole, _, _) in passes(args.setup).items():
        tenant = name.split()[1] if name.startswith('tenant ') else None
        role = next((r for r, (labels, types) in GRANT_ROLES.items()
                     if name.startswith(f"{'+'.join(labels)} granted, {'+'.join(types)} ")), None)
        exp[name] = {}
        for k in whole:
            label = k.split()[1]
            if role and label not in GRANT_ROLES[role][0]:
                exp[name][k] = 0
            else:
                exp[name][k] = count(label, [tenant] if tenant else None)
    record['nodes_by_tenant_and_label'] = {f'{t} {l}': n for (t, l), n in sorted(by.items())}
    record['expected_counts'] = exp


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--setup', choices=['tenant', 'grant'])
    ap.add_argument('--out')
    ap.add_argument('--pass', dest='only')
    ap.add_argument('--skip-setup', action='store_true',
                    help='the policies, roles and store are already in place')
    ap.add_argument('--cleanup', action='store_true')
    ap.add_argument('--host', default='localhost')
    ap.add_argument('--port', type=int, required=True)
    ap.add_argument('--user', default='postgres')
    ap.add_argument('--password', default='postgres')
    ap.add_argument('--dbname', required=True)
    ap.add_argument('--container', required=True)
    ap.add_argument('--repeat', type=int, default=1,
                    help='timed runs per anchor after the warm-ups (steady state)')
    ap.add_argument('--algorithms', action='store_true',
                    help='also time the whole-graph algorithms (run.ALGORITHMS) where PageRank runs')
    ap.add_argument('--warmups', type=int, default=5,
                    help='warm-up runs per anchor when --repeat is above 1')
    ap.add_argument('--mem-cap-gb', type=float, default=80)
    ap.add_argument('--host-floor-gb', type=float, default=40)
    args = ap.parse_args()
    if args.cleanup:
        drop_roles(args)
        return
    if not (args.setup and args.out):
        ap.error('--setup and --out are required')

    n = sql(args, 'SELECT max(node_id) FROM pdb_nodes')[0][0]
    all_passes = passes(args.setup)
    # run.run_pass reads (settings, counts, PageRank) and the anchors from
    # run's globals; the anchors are set per pass below.
    run.PASSES = {k: v[:3] for k, v in all_passes.items()}
    if args.only and args.only not in run.PASSES:
        ap.error(f'--pass is one of: {", ".join(run.PASSES)}')
    record = {'started': time.strftime('%Y-%m-%d %H:%M:%S'), 'setup': args.setup,
              'method': {'repeat': args.repeat, 'warmups': args.warmups if args.repeat > 1 else 1,
                         'algorithms': args.algorithms},
              'mem_cap_gb': args.mem_cap_gb,
              'anchors': {t: anchors(n, t) for t in RESIDUE}, 'passes': {}}
    record['graph'] = dict(zip(('nodes', 'edges'), sql(
        args, 'SELECT (SELECT count(*) FROM pdb_nodes), (SELECT count(*) FROM pdb_edges_topology)')[0]))
    if not args.skip_setup:
        setup(args, record)
    run.check_server(args, record)
    expected(args, record)
    run.save(args, record)
    for name in run.PASSES:
        if args.only in (None, name):
            run.ANCHORS = anchors(n, all_passes[name][3])
            record['passes'].setdefault(name, {})['anchor_tenant'] = all_passes[name][3]
            run.run_pass(args, record, name)
    record['finished'] = time.strftime('%Y-%m-%d %H:%M:%S')
    run.save(args, record)
    run.log('done')


if __name__ == '__main__':
    main()
