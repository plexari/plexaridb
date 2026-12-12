# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
"""LDBC SNB Interactive update streams, replayed as PlexariDB writes
(based on LDBC SNB, not official LDBC results).

The two streams (`updateStream_0_0_person.csv`, `updateStream_0_0_forum.csv`)
carry the eight update types of SNB Interactive v0.3, one event a line,
`|`-separated: scheduled time, dependent time, type, then the type's
fields.  `decode` turns one line into the node and edge rows the bench
loader would have written for the same entity -- the same namespace
offsets (10^14 per type), the same property names and value shapes, the
same edge types -- so a replayed event lands exactly as the base load
did.  `replay` writes them, one transaction per event, at a set rate.

Kept as the loader keeps it: a forum's tags are not loaded (the loader
carries no forum_hasTag file), a post's or comment's content, image and
language ride along when the event carries them (the base load the
streams are replayed onto carries content), and a person's emails and
languages are not node
properties (the loader drops them).
"""
import json
import os
import time

OFFS = dict(Person=0, Post=10 ** 14, Comment=2 * 10 ** 14, Forum=3 * 10 ** 14,
            Place=4 * 10 ** 14, Org=5 * 10 ** 14, Tag=6 * 10 ** 14)

# One event type, one row shape.  Field indexes are AFTER the three
# leading columns (scheduled time, dependent time, type).
TYPE_NAMES = {1: "AddPerson", 2: "AddPostLike", 3: "AddCommentLike",
              4: "AddForum", 5: "AddForumMembership", 6: "AddPost",
              7: "AddComment", 8: "AddFriendship"}


def _ids(field):
    return [int(x) for x in field.split(";") if x != ""]


def _pairs(field):
    """'547,2007;548,1999' -> [(547, 2007), (548, 1999)]"""
    out = []
    for part in field.split(";"):
        if part == "":
            continue
        a, b = part.split(",")
        out.append((int(a), int(b)))
    return out


def node(kind, raw_id, props):
    return ("node", OFFS[kind] + raw_id, kind, props)


def edge(src, dst, etype, props=None):
    return ("edge", src, dst, etype, props or {})


def decode(line):
    """One stream line -> (scheduled_time, type_name, [writes]).

    A write is ('node', node_id, node_type, props) or
    ('edge', from_node, to_node, edge_type, props).  Nodes come before
    the edges that need them.
    """
    f = line.rstrip("\n").split("|")
    sched, etype = int(f[0]), int(f[2])
    a = f[3:]
    w = []
    if etype == 1:
        pid = int(a[0])
        w.append(node("Person", pid, {
            "id": pid, "firstName": a[1], "lastName": a[2], "gender": a[3],
            "birthday": a[4], "creationDate": int(a[5]),
            "locationIP": a[6], "browserUsed": a[7]}))
        w.append(edge(pid, OFFS["Place"] + int(a[8]), "IS_LOCATED_IN"))
        for t in _ids(a[11]):
            w.append(edge(pid, OFFS["Tag"] + t, "HAS_INTEREST"))
        for org, year in _pairs(a[12]):
            w.append(edge(pid, OFFS["Org"] + org, "STUDY_AT", {"classYear": year}))
        for org, year in _pairs(a[13]):
            w.append(edge(pid, OFFS["Org"] + org, "WORKS_AT", {"workFrom": year}))
    elif etype == 2:
        w.append(edge(int(a[0]), OFFS["Post"] + int(a[1]), "LIKES",
                      {"creationDate": int(a[2])}))
    elif etype == 3:
        w.append(edge(int(a[0]), OFFS["Comment"] + int(a[1]), "LIKES",
                      {"creationDate": int(a[2])}))
    elif etype == 4:
        fid = int(a[0])
        w.append(node("Forum", fid, {"id": fid, "title": a[1],
                                     "creationDate": int(a[2])}))
        w.append(edge(OFFS["Forum"] + fid, int(a[3]), "HAS_MODERATOR"))
    elif etype == 5:
        w.append(edge(OFFS["Forum"] + int(a[0]), int(a[1]), "HAS_MEMBER",
                      {"joinDate": int(a[2])}))
    elif etype == 6:
        pid = int(a[0])
        props = {"id": pid, "creationDate": int(a[2]), "locationIP": a[3],
                 "browserUsed": a[4], "length": int(a[7])}
        if a[5] != "":
            props["language"] = a[5]
        if a[6] != "":
            props["content"] = a[6]
        if a[1] != "":
            props["imageFile"] = a[1]
        w.append(node("Post", pid, props))
        w.append(edge(OFFS["Post"] + pid, int(a[8]), "HAS_CREATOR"))
        w.append(edge(OFFS["Forum"] + int(a[9]), OFFS["Post"] + pid, "CONTAINER_OF"))
        w.append(edge(OFFS["Post"] + pid, OFFS["Place"] + int(a[10]), "IS_LOCATED_IN"))
        for t in _ids(a[11]):
            w.append(edge(OFFS["Post"] + pid, OFFS["Tag"] + t, "HAS_TAG"))
    elif etype == 7:
        cid = int(a[0])
        props = {"id": cid, "creationDate": int(a[1]), "locationIP": a[2],
                 "browserUsed": a[3], "length": int(a[5])}
        if a[4] != "":
            props["content"] = a[4]
        w.append(node("Comment", cid, props))
        w.append(edge(OFFS["Comment"] + cid, int(a[6]), "HAS_CREATOR"))
        w.append(edge(OFFS["Comment"] + cid, OFFS["Place"] + int(a[7]), "IS_LOCATED_IN"))
        reply_post, reply_comment = int(a[8]), int(a[9])
        if reply_post >= 0:
            w.append(edge(OFFS["Comment"] + cid, OFFS["Post"] + reply_post, "REPLY_OF"))
        else:
            w.append(edge(OFFS["Comment"] + cid, OFFS["Comment"] + reply_comment, "REPLY_OF"))
        for t in _ids(a[10]):
            w.append(edge(OFFS["Comment"] + cid, OFFS["Tag"] + t, "HAS_TAG"))
    elif etype == 8:
        w.append(edge(int(a[0]), int(a[1]), "KNOWS", {"creationDate": int(a[2])}))
    else:
        raise ValueError("unknown update type %d" % etype)
    return sched, TYPE_NAMES[etype], w


def merged_events(person_path, forum_path):
    """The two streams merged by scheduled time, each already sorted.

    The forum stream's events depend on persons the person stream adds
    (the dependent time is earlier than the scheduled time by
    construction), so a replay that honours the merge never writes an
    edge to a person it has not added yet.
    """
    def lines(path):
        if path is None or not os.path.exists(path):
            return
        with open(path, encoding="utf-8", errors="replace") as fh:
            for ln in fh:
                if ln.strip():
                    yield ln

    a, b = lines(person_path), lines(forum_path)
    la, lb = next(a, None), next(b, None)
    while la is not None or lb is not None:
        if lb is None or (la is not None and int(la.split("|", 1)[0]) <= int(lb.split("|", 1)[0])):
            yield la
            la = next(a, None)
        else:
            yield lb
            lb = next(b, None)


def event_sql(writes):
    """The statements of one event: nodes (idempotent on the id) then
    edges, each a parameterised statement for psycopg2."""
    stmts = []
    for w in writes:
        if w[0] == "node":
            _, nid, kind, props = w
            # Idempotent on the id without ON CONFLICT: the nodes table
            # is a table access method whose primary key does not arbitrate
            # ON CONFLICT (SQLSTATE 42P10 on every node event), so the
            # existence test is explicit.
            stmts.append((
                "INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels, properties) "
                "SELECT %s, %s, ARRAY[%s], %s::jsonb "
                "WHERE NOT EXISTS (SELECT 1 FROM plexaridb.pdb_nodes n WHERE n.node_id = %s)",
                (nid, kind, kind, json.dumps(props), nid)))
        else:
            _, src, dst, etype, props = w
            stmts.append((
                "INSERT INTO plexaridb.pdb_edges (from_node, to_node, edge_type, properties) "
                "VALUES (%s, %s, %s, %s::jsonb)",
                (src, dst, etype, json.dumps(props))))
    return stmts


def replay(conn, events, rate=None, count=None, dry_run=False, on_event=None, reconnect=None):
    """Write the events, one transaction each, pacing to `rate` events
    per second (None: as fast as they go), stopping after `count`.

    Returns the tally: events, nodes, edges, errors by SQL state, the
    elapsed seconds and the achieved rate.  An event whose transaction
    fails (a foreign key to a node the base never held -- a tag or place
    the loader did not load, an entity a skipped earlier window added)
    is rolled back and counted; the replay goes on.
    """
    tally = dict(events=0, nodes=0, edges=0, errors=0, errors_by_state={},
                 by_type={}, elapsed_s=0.0, rate_achieved=0.0)
    cur = None if dry_run else conn.cursor()
    t0 = time.perf_counter()
    for ln in events:
        if count is not None and tally["events"] >= count:
            break
        if rate:
            due = t0 + tally["events"] / float(rate)
            now = time.perf_counter()
            if due > now:
                time.sleep(due - now)
        sched, tname, writes = decode(ln)
        tally["by_type"][tname] = tally["by_type"].get(tname, 0) + 1
        nn = sum(1 for w in writes if w[0] == "node")
        ne = len(writes) - nn
        if not dry_run:
            try:
                for sql, args in event_sql(writes):
                    cur.execute(sql, args)
                conn.commit()
                tally["nodes"] += nn
                tally["edges"] += ne
            except Exception as e:          # psycopg2.Error carries pgcode
                tally["errors"] += 1
                code = getattr(e, "pgcode", None) or type(e).__name__
                tally["errors_by_state"][code] = tally["errors_by_state"].get(code, 0) + 1
                try:
                    conn.rollback()
                except Exception:
                    # The server went away under the write: reconnect
                    # when it is back (a backend crash restarts every
                    # backend) and go on; the tally records the loss.
                    tally["server_lost"] = tally.get("server_lost", 0) + 1
                    if reconnect is None:
                        raise
                    conn = None
                    while conn is None:
                        time.sleep(5)
                        try:
                            conn = reconnect()
                        except Exception:
                            conn = None
                    cur = conn.cursor()
        else:
            tally["nodes"] += nn
            tally["edges"] += ne
        tally["events"] += 1
        if on_event is not None:
            on_event(tally)
    tally["elapsed_s"] = time.perf_counter() - t0
    if tally["elapsed_s"] > 0:
        tally["rate_achieved"] = tally["events"] / tally["elapsed_s"]
    return tally


def main():
    import argparse
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--dir", required=True, help="directory holding updateStream_0_0_*.csv")
    ap.add_argument("--offset", type=int, default=0, help="events to skip first")
    ap.add_argument("--count", type=int, default=None)
    ap.add_argument("--rate", type=float, default=None, help="events per second")
    ap.add_argument("--dry-run", action="store_true", help="decode and tally, write nothing")
    ap.add_argument("--pg-port", type=int, default=5434)
    ap.add_argument("--out", default=None)
    args = ap.parse_args()

    ev = merged_events(os.path.join(args.dir, "updateStream_0_0_person.csv"),
                       os.path.join(args.dir, "updateStream_0_0_forum.csv"))
    for _ in range(args.offset):
        next(ev, None)
    conn = None
    if not args.dry_run:
        import psycopg2
        conn = psycopg2.connect(host="localhost", port=args.pg_port, user="postgres",
                                password="postgres", dbname="plexaridb")
    tally = replay(conn, ev, rate=args.rate, count=args.count, dry_run=args.dry_run)
    tally["offset"] = args.offset
    tally["dry_run"] = args.dry_run
    print(json.dumps(tally, indent=1))
    if args.out:
        with open(args.out, "w") as f:
            json.dump(tally, f, indent=1)


if __name__ == "__main__":
    main()
