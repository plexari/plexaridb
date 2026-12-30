#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-parallel-worker-base.sh -- every store read a parallel worker makes
# is on its leader's base, or refuses.
#
# A transaction reads the base it pinned until it ends; a parallel worker
# maps the store for itself and can get a newer base.  The worker's rows are
# the snapshot's, but its TIDs (tuple ids) are positions in a base the
# transaction does not read: a parallel scan's participants share a cursor
# over positions, so a ctid a worker emits from another base names another
# node when the leader resolves it.  A worker on another base cannot simply
# claim nothing and leave the positions to the leader either: a Parallel
# Append marks a partial branch finished once any participant completes it,
# so the leader skips that branch and its rows are lost.
#
#   1. The leader names its base before the plan starts: col_ExecutorStart
#      calls pdb_tam_note_parallel_leader, which pins and sets
#      plexaridb.parallel_leader_base.
#   2. pdb_tam_parallelscan_initialize records the leader's build id.
#   3. pdb_tam_scan_begin, in a worker: a parallel-aware scan on another base
#      refuses, unconditionally -- no claim-nothing path, no dependence on
#      the leader's participation; any other scan on another base
#      (pdb_tam_worker_base_differs) refuses.
#   4. pdb_tam_index_fetch_begin refuses on another base too.
#   5. No scan state lets a worker skip its claims (no claim_nothing,
#      leader_scans), and the claim loops (pdb_tam_node_next,
#      pdb_tam_payload_next) are reached from pdb_tam_scan_getnextslot
#      alone.
#   6. The setting is superuser-only (PGC_SUSET) and the leader sets it with
#      that context: the workers trust it, and a role that set it by hand to
#      a worker's newer base would turn the check off.
#   7. No participant keeps rows to itself.  A Parallel Append marks a
#      partial branch finished once any participant completes it, so rows
#      only one participant may return are lost when it never joins the
#      branch, as the nodes a transaction added would be if only the leader
#      returned them.  So the scans' next functions have no
#      branch on the process's role, the leader ships its uncommitted store
#      writes (pdb_tam_note_parallel_leader calls graph_store_ship_staging),
#      every worker adopts them before its first store read (gs_ensure_mapped
#      calls gs_worker_adopt_staging, which rebuilds the staging's index), a
#      worker discards rather than publishes them at commit, and a staging
#      too large to ship is refused with an error other than SQLSTATE 40001
#      (serialization failure), because a retry would repeat it.  And
#      a transaction with staged writes plans its store reads serially
#      (tam_keys.c's planner hook): a parallel plan run once per row would
#      otherwise ship the growing staging once per row.
#   8. A worker reads the leader's base even after a build superseded it.
#      - A transaction that may run a parallel plan registers the base it
#        pinned in the database's slot (graph_store_pin calls
#        gs_version_register, which skips a session that cannot run one),
#        at most once a transaction (gs_version_decided: the pin runs per
#        row, and deciding again would take the lock, and count an overflow
#        when the table is full, once per row).
#      - Only a process that can lead a parallel plan registers.  An
#        autovacuum worker never leads one: gs_version_register returns for
#        it (MyBackendType) before it decides.  ANALYZE's sample never runs
#        in one: pdb_tam_scan_begin pins an ANALYZE scan with
#        graph_store_pin_serial, which takes the pin, registers nothing and
#        leaves the registration undecided; no other caller uses the serial
#        pin, and the leader's pins are the registering one.  A registration
#        for a reader with no workers would hold a superseded base's link and
#        its journal for nothing and count in pinned_versions.  TAP test 055
#        holds an autovacuum worker after its pin, and TAP test 029 a
#        client's ANALYZE, to that.
#      - The build links a registered base under a pgsql_tmp_ name, which a
#        base backup skips, under the pin lock and before its rename.
#      - A worker whose leader names a superseded version maps that link
#        (graph_store_path through gs_worker_version_path); every worker
#        takes its leader's mapping time (graph_store_load), so it reads
#        the journal from the base's position when its leader does, not the
#        buffer a fold since emptied, and maps no more fold segments than
#        its leader named ("<build>/<segments>@<time>", gs_segments_load's
#        cap: a minor fold may write one after the leader mapped).
#      - The table has its own lock (pin_lock), taken after the slot lock
#        and never before it; registration, release, the floor, the drop
#        and the link-and-rename take it, so none waits behind a commit's
#        publish.
#      - The registration is released at commit, abort and prepare and at
#        backend exit (a before_shmem_exit callback); a slot's binding and a
#        database's drop remove the links.
#      - Journal pruning keeps what the oldest registered version needs, up
#        to plexaridb.csr_pin_journal_max_mb (a superuser's) past the
#        budget; past it graph_store_pin_drop_oldest drops that claim: no
#        links, no floor, no later link, and its workers refuse.
#      - A full table gives up an entry whose claim was dropped.
#      - A worker reads its leader's handoff whole or refuses: a name it
#        cannot read (gs_worker_leader_named), a writes segment it cannot
#        read or that claims more than it holds (gs_worker_adopt_staging)
#        is an ERROR, never a read without them.  The registration reads
#        the slot's generation under the pin lock before it touches the
#        table, and nothing is logged under the pin lock.
#   9. A PARALLEL SAFE function that reads the store outside a store
#      table's scan calls pdb_tam_worker_store_read_check: a plan that scans
#      no store table names no base and ships no writes, so a worker would
#      read without the leader's uncommitted writes (a degree count, for
#      example, would miss the transaction's new relationship; pdb_csr_degree
#      is PARALLEL RESTRICTED for that reason).  Every PARALLEL SAFE function
#      in sql/ is read: a
#      planner support function (internal) is exempt, a SQL body may call
#      no pdb_ function nor name a store table unless TABLE_READS lists
#      it with why every plan calling it scans a store table, and a C
#      symbol whose body or callees reach a store accessor must reach the
#      check; one whose SQL text (SPI) reads a store table must reach the
#      check or be listed in TABLE_READS too.
#  10. A PARALLEL SAFE function calls no function that is not.  A function
#      is PARALLEL RESTRICTED or UNSAFE (UNSAFE when it says nothing)
#      because it reads backend state a worker does not have, or writes;
#      called from a SAFE one, it runs in a worker anyway and answers from
#      the worker's own state.  A SQL body is held to it by rule 9 (it
#      names no pdb_ function).  A C symbol is held here: its call chain in
#      the tree reaches no C symbol of a function declared otherwise, and
#      no SQL text in it (outside error messages) names one.  Helpers the
#      two share are not traced: the state a RESTRICTED function reads is
#      the function's own call, and that is what is checked.
# The isolation specs tam_parallel_pinned_base and store_build_mid_parallel
# pin the answers; TAP 029 pins the link's lifetime and the base backup.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import os, re, sys

def strip(src):
    src = re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"), src, flags=re.S)
    return re.sub(r"//[^\n]*", "", src)

def functions(t):
    out = {}
    for m in re.finditer(r"^(\w+)\s*\([^;{]*\)\s*\{", t, re.M):
        i, depth = m.end() - 1, 0
        for j in range(i, len(t)):
            if t[j] == "{":
                depth += 1
            elif t[j] == "}":
                depth -= 1
                if depth == 0:
                    out[m.group(1)] = t[i:j + 1]
                    break
    return out

TAM = "src/engine/tam/graph_tam.c"
COLS = "src/engine/tam/tam_columns.c"
tam = strip(open(TAM).read())
cols = strip(open(COLS).read())
tf, cf = functions(tam), functions(cols)
bad = []

def need(cond, msg):
    if not cond:
        bad.append(msg)

# 1
need(re.search(r"pdb_tam_pin_parallel_leader\s*\(\s*queryDesc\s*,\s*eflags\s*\)",
               cf.get("col_ExecutorStart", "")),
     f"{COLS}: col_ExecutorStart does not pin the leader's base (pdb_tam_pin_parallel_leader)")
# Named as the plan runs, before its Gather launches workers, and the name
# before restored after: a portal started later would otherwise rename the
# base under one whose workers had not launched.
need(re.search(r"before\s*=\s*pdb_tam_note_parallel_leader\s*\(.*?(prev_ExecutorRun|standard_ExecutorRun)\s*\(.*?"
               r"pdb_tam_restore_parallel_leader\s*\(\s*before\s*\)", cf.get("col_ExecutorRun", ""), re.S),
     f"{COLS}: col_ExecutorRun must name the base before the run and restore the name after")
need("ExecutorRun_hook = col_ExecutorRun" in cols,
     f"{COLS}: col_ExecutorRun is not installed")
note = tf.get("pdb_tam_note_parallel_leader", "")
need("graph_store_pin()" in note and "set_config_option" in note and "pdb_tam_parallel_leader_plan(" in note
     and "parallelModeNeeded" in tf.get("pdb_tam_parallel_leader_plan", ""),
     f"{TAM}: pdb_tam_note_parallel_leader does not pin and name the base for a parallel plan")
need("graph_store_pin()" in tf.get("pdb_tam_pin_parallel_leader", ""),
     f"{TAM}: pdb_tam_pin_parallel_leader does not pin")
# A store read in a worker whose leader named no base refuses: a scan, an
# index fetch and a function's own read alike.
for fn in ("pdb_tam_scan_begin", "pdb_tam_index_fetch_begin", "pdb_tam_worker_store_read_check"):
    need("pdb_tam_worker_require_named(" in tf.get(fn, ""),
         f"{TAM}: {fn} reads the store in a worker whose leader named no base")
need(re.search(r"pdb_tam_parallel_leader_base\[0\]\s*==\s*'\\0'\s*\)\s*ereport\s*\(\s*ERROR",
               tf.get("pdb_tam_worker_require_named", "")),
     f"{TAM}: pdb_tam_worker_require_named must refuse an empty name")
# 2
init = tf.get("pdb_tam_parallelscan_initialize", "")
need(re.search(r"graph_store_mapped_build_id\s*\(\s*&p->build_id\s*\)", init),
     f"{TAM}: pdb_tam_parallelscan_initialize does not record the leader's build id")
# 3
begin = tf.get("pdb_tam_scan_begin", "")
m = re.search(r"if\s*\(\s*pscan\s*!=\s*NULL\s*&&\s*IsParallelWorker\(\)\s*\)\s*\{(.*?)\n    \}\s*else\s+if\s*\(\s*pdb_tam_worker_base_differs\(\)\s*\)\s*\{(.*?)\n    \}",
              begin, re.S)
if not m:
    bad.append(f"{TAM}: pdb_tam_scan_begin lacks the worker branches (parallel-aware, then any other scan)")
else:
    aware, other = m.group(1), m.group(2)
    need(re.search(r"if\s*\(\s*mapped\s*!=\s*p->leader_mapped\s*\|\|\s*mine\s*!=\s*p->build_id\s*\)\s*pdb_tam_worker_base_refuse\(\)\s*;", aware),
         f"{TAM}: a parallel-aware worker on another base does not refuse unconditionally")
    need("pdb_tam_worker_base_refuse()" in other,
         f"{TAM}: a worker scan that is not parallel-aware on another base does not refuse")
# 4
fetch = tf.get("pdb_tam_index_fetch_begin", "")
need(re.search(r"if\s*\(\s*pdb_tam_worker_base_differs\(\)\s*\)\s*pdb_tam_worker_base_refuse\(\)\s*;", fetch),
     f"{TAM}: pdb_tam_index_fetch_begin does not refuse a worker on another base")
# 5
for word in ("claim_nothing", "leader_scans"):
    need(not re.search(r"\b" + word + r"\b", tam),
         f"{TAM}: names {word} -- a worker on another base skipping its claims lost a Parallel Append branch")
for loop in ("pdb_tam_node_next", "pdb_tam_payload_next"):
    callers = [f for f, b in tf.items() if f != loop and re.search(r"\b" + loop + r"\s*\(", b)]
    need(callers == ["pdb_tam_scan_getnextslot"],
         f"{TAM}: {loop} is reached from {callers}, not from pdb_tam_scan_getnextslot alone")
# 6
define = tf.get("pdb_tam_define_parallel_leader_setting", "")
need(re.search(r'DefineCustomStringVariable\(\s*"plexaridb\.parallel_leader_base".*?\bPGC_SUSET\b', define, re.S)
     and not re.search(r"\bPGC_(USERSET|BACKEND|SU_BACKEND)\b", define),
     f"{TAM}: plexaridb.parallel_leader_base is not superuser-only (PGC_SUSET)")
need(re.search(r'DefineCustomEnumVariable\(\s*"plexaridb\.debug_parallel_handoff".*?\bPGC_SUSET\b\s*,\s*[^,]*GUC_DISALLOW_IN_FILE', define, re.S),
     f"{TAM}: plexaridb.debug_parallel_handoff must be a superuser's, and never set from a file")
need(re.search(r'set_config_option\s*\(\s*"plexaridb\.parallel_leader_base"\s*,\s*\w+\s*,\s*PGC_SUSET\b', note),
     f"{TAM}: pdb_tam_note_parallel_leader does not set the base with PGC_SUSET")

# 7
for fn in ("pdb_tam_node_next", "pdb_tam_payload_next", "pdb_tam_scan_getnextslot"):
    need(not re.search(r"\b(IsParallelWorker|ParallelWorkerNumber|IsInParallelMode)\b", tf.get(fn, "")),
         f"{TAM}: {fn} branches on the process's parallel role -- rows one participant keeps "
         "are lost when a Parallel Append completes the branch without it")
need("graph_store_ship_staging(" in note,
     f"{TAM}: pdb_tam_note_parallel_leader does not ship the transaction's staged writes to its workers")
GS = "src/engine/csr/graph_store.c"
gs = strip(open(GS).read())
gf = functions(gs)
need(re.search(r"if\s*\(\s*IsParallelWorker\(\)\s*\)\s*gs_worker_adopt_staging\(\)\s*;", gf.get("gs_ensure_mapped", "")),
     f"{GS}: gs_ensure_mapped does not adopt the leader's staging in a worker")
adopt = gf.get("gs_worker_adopt_staging", "")
need(all(x in adopt for x in ("dsm_attach", "gs_staged_ix_add", "gs_staged_ix_skip", "gs_staged_note_last")),
     f"{GS}: gs_worker_adopt_staging does not copy the staging and rebuild its index")
cb = gf.get("gs_xact_callback", "")
need(re.search(r"if\s*\(\s*IsParallelWorker\(\)\s*\)\s*\{\s*gs_discard_staged\(\)\s*;\s*break\s*;", cb),
     f"{GS}: a worker would publish its leader's shipped staging at commit")
need(re.search(r'DefineCustomIntVariable\(\s*"plexaridb\.parallel_ship_max_kb".*?\bPGC_SUSET\b',
               tf.get("pdb_tam_define_parallel_leader_setting", ""), re.S),
     f"{TAM}: plexaridb.parallel_ship_max_kb is not a superuser's setting")
need(re.search(r"#define\s+GS_SHIP_MAX_BYTES\s+\(\(Size\)\s*pdb_parallel_ship_max_kb", gs),
     f"{GS}: the shipping limit does not come from plexaridb.parallel_ship_max_kb")
ship = gf.get("graph_store_ship_staging", "")
need("ERRCODE_PROGRAM_LIMIT_EXCEEDED" in ship and "SERIALIZATION_FAILURE" not in ship,
     f"{GS}: a staging too large to ship is not refused with a non-retryable error")

KEYS = "src/engine/tam/tam_keys.c"
kf = functions(strip(open(KEYS).read()))
need(re.search(r"graph_store_has_staged_writes\(\)\s*&&\s*key_reads_store_walker\([^;]*\)\s*\)\s*cursorOptions\s*&=\s*~CURSOR_OPT_PARALLEL_OK\s*;",
               kf.get("key_planner", "")),
     f"{KEYS}: key_planner does not plan store reads serially in a transaction with staged writes")

# 8
need(re.search(r'#define\s+GS_VERSION_PREFIX_FMT\s+"pgsql_tmp_', gs)
     and re.search(r'#define\s+GS_VERSION_PATH_FMT\s+"%s/pgsql_tmp_', gs),
     f"{GS}: a superseded version's link is not named pgsql_tmp_ (a base backup would copy it)")
need("gs_version_register()" in gf.get("graph_store_pin", ""),
     f"{GS}: graph_store_pin does not register the pinned version for its parallel workers")
reg = gf.get("gs_version_register", "")
need(re.search(r"if\s*\(\s*max_parallel_workers_per_gather\s*<=\s*0\s*\|\|\s*max_parallel_workers\s*<=\s*0\s*\)\s*return\s*;", reg),
     f"{GS}: gs_version_register registers a session that cannot run a parallel plan")
need(re.search(r"before_shmem_exit\s*\(\s*gs_version_exit\b", reg)
     and "gs_version_release()" in gf.get("gs_version_exit", ""),
     f"{GS}: a backend that exits holding a version registration does not release it")
need("pin_overflows++" in reg,
     f"{GS}: a registration refused for a full table is not counted")
for ev in ("XACT_EVENT_ABORT", "XACT_EVENT_COMMIT", "XACT_EVENT_PREPARE"):
    m = re.search(r"case\s+" + ev + r"\s*:(.*?)\bbreak\s*;", cb, re.S)
    need(m and "gs_version_release()" in m.group(1),
         f"{GS}: gs_xact_callback does not release the version registration at {ev}")
need(re.search(r"LWLockAcquire\s*\(\s*s->pin_lock\s*,\s*LW_EXCLUSIVE\s*\)\s*;\s*"
               r"if\s*\(\s*gs_file_build_id\s*\(\s*graph_store_path\(\)\s*,\s*&old_id\s*\)\s*\)\s*"
               r"gs_version_link_locked\s*\(\s*s\s*,\s*old_id\s*,\s*&link_fail\s*\)\s*;\s*\}\s*"
               r"if\s*\(\s*rename\s*\(\s*graph_store_tmp_path\(\)\s*,\s*graph_store_path\(\)\s*\)\s*!=\s*0\s*\)", gs)
     and len(re.findall(r"rename\s*\(\s*graph_store_tmp_path\(\)", gs)) == 1,
     f"{GS}: a build does not link the superseded base under the pin lock before every rename over it")
need(re.search(r"if\s*\(\s*IsParallelWorker\(\)\s*\)\s*\{\s*const\s+char\s*\*\s*v\s*=\s*gs_worker_version_path\(\)\s*;",
               gf.get("graph_store_path", "")),
     f"{GS}: graph_store_path does not send a worker to its leader's superseded version")
need(re.search(r"if\s*\(\s*IsParallelWorker\(\)\s*&&\s*gs_worker_leader_time\(&gs\.loaded_build_time\)\s*\)",
               gf.get("graph_store_load", "")),
     f"{GS}: a worker keys its view by its own mapping time, not its leader's (it reads the buffer a fold since emptied)")
need(re.search(r"if\s*\(\s*gs_version_registered\s*\|\|\s*gs_version_decided\s*\|\|\s*IsParallelWorker\(\)\s*\)\s*return\s*;", reg)
     and re.search(r"gs_version_decided\s*=\s*true\s*;.*?LWLockAcquire\s*\(\s*s->pin_lock", reg, re.S)
     and re.search(r"^\s*gs_version_decided\s*=\s*false\s*;", gf.get("gs_version_release", ""), re.M),
     f"{GS}: gs_version_register may try more than once a transaction (a refusal would take the lock and count per row)")
# only a process that can lead a parallel plan registers
need(re.search(r"if\s*\(\s*MyBackendType\s*==\s*B_AUTOVAC_WORKER\s*\)\s*return\s*;"
               r"(?:(?!gs_version_decided\s*=\s*true).)*gs_version_decided\s*=\s*true", reg, re.S),
     f"{GS}: gs_version_register registers an autovacuum worker (it never leads a parallel plan)")
need(len(re.findall(r"\bgs_version_register\s*\(\s*\)\s*;", gs)) == 1
     and "gs_version_register()" not in gf.get("graph_store_pin_serial", "-gs_version_register()")
     and "gs_version_decided" not in gf.get("graph_store_pin_serial", "")
     and "gs_pin_take()" in gf.get("graph_store_pin_serial", "")
     and "gs_pin_take()" in gf.get("graph_store_pin", ""),
     f"{GS}: graph_store_pin_serial must take the pin, register nothing and leave the registration "
     "undecided, and only graph_store_pin may call gs_version_register")
need(re.search(r"if\s*\(\s*flags\s*&\s*SO_TYPE_ANALYZE\s*\)\s*graph_store_pin_serial\s*\(\s*\)\s*;"
               r"\s*else\s*graph_store_pin\s*\(\s*\)\s*;", tf.get("pdb_tam_scan_begin", "")),
     f"{TAM}: pdb_tam_scan_begin registers a version for ANALYZE's sample (it never runs in a parallel plan)")
serial_callers = []
# The tracked C sources only: a checkout may hold untracked build leftovers
# under src/ from an older layout.
import subprocess
for path in subprocess.run(["git", "ls-files", "src"], capture_output=True, text=True,
                           check=True).stdout.split():
    if not path.endswith(".c"):
        continue
    for name, body in functions(strip(open(path, errors="replace").read())).items():
        if re.search(r"\bgraph_store_pin_serial\s*\(\s*\)\s*;", body):
            serial_callers.append(f"{path}:{name}")
need(serial_callers == [f"{TAM}:pdb_tam_scan_begin"],
     f"graph_store_pin_serial is called outside pdb_tam_scan_begin's ANALYZE scan: {serial_callers}")
# the pin table's lock, and the order: the slot lock, then the pin lock
for fn in ("gs_version_register", "gs_version_release", "graph_store_pinned_journal_floor",
           "graph_store_pin_drop_oldest", "gs_pinned_version_count"):
    b = gf.get(fn, "")
    need("LWLockAcquire(s->pin_lock" in b and not re.search(r"LWLockAcquire\s*\(\s*\w+->lock\b", b),
         f"{GS}: {fn} must take the pin lock, and not the slot lock")
for fn, b in gf.items():
    for m in re.finditer(r"LWLockAcquire\s*\(\s*(\w+)->pin_lock", b):
        r = re.search(r"LWLockRelease\s*\(\s*" + m.group(1) + r"->pin_lock", b[m.end():])
        held = b[m.end():m.end() + (r.start() if r else len(b))]
        if re.search(r"LWLockAcquire\s*\(\s*\w+->lock\b", held):
            bad.append(f"{GS}: {fn} takes the slot lock while it holds the pin lock (the order is slot, then pin)")
JR0 = "src/engine/csr/graph_journal.c"
prune0 = functions(strip(open(JR0).read())).get("gs_journal_prune", "")
need(re.search(r"pin_bytes\s*<=\s*pin_max\s*\)\s*break\s*;", prune0) and "graph_store_pin_drop_oldest(" in prune0,
     f"{JR0}: gs_journal_prune does not cap the pinned versions' journal claim")
JAN = "src/engine/csr/csr_janitor.c"
need(re.search(r'"plexaridb\.csr_pin_journal_max_mb".*?\bPGC_SUSET\b', strip(open(JAN).read()), re.S),
     f"{JAN}: plexaridb.csr_pin_journal_max_mb is not a superuser's setting")
drop = gf.get("graph_store_pin_drop_oldest", "")
need(re.search(r"oldest->dropped\s*=\s*true\s*;", drop) and "gs_version_unlink_locked(" in drop
     and re.search(r"\bv->dropped\b", gf.get("graph_store_pinned_journal_floor", ""))
     and re.search(r"\bv->dropped\b", gf.get("gs_version_link_locked", "")),
     f"{GS}: a dropped claim must lose its links, its floor and any later link")
need(re.search(r"if\s*\(\s*IsParallelWorker\(\)\s*&&\s*gs_worker_leader_segments\(\)\s*>=\s*0\s*\)\s*cap\s*=\s*gs_worker_leader_segments\(\)\s*;",
               gf.get("gs_segments_load", "")),
     f"{GS}: a worker maps fold segments its leader does not read")
need(re.search(r'"%u/%d@" INT64_FORMAT, id,\s*graph_store_mapped_seg_count\(\), graph_store_mapped_build_time\(\)', note)
     and '"%u/%d", id, graph_store_mapped_seg_count()' in tf.get("pdb_tam_worker_base_differs", ""),
     f"{TAM}: the leader's name must carry its fold segment count and mapping time, and a worker compare the count")
need(re.search(r"LWLockRelease\s*\(\s*s->pin_lock\s*\)\s*;(?:(?!LWLockAcquire).)*?LWLockRelease\s*\(\s*s->lock\s*\)\s*;"
               r"(?:(?!LWLockAcquire).)*?gs_version_link_report\s*\(\s*&link_fail\s*\)\s*;",
               gf.get("gs_build_place_base", ""), re.S),
     f"{GS}: a failed version link must be logged after the pin lock is released")
need(re.search(r"if\s*\(\s*i\s*==\s*GS_PIN_VERSIONS\s*&&\s*free_i\s*<\s*0\s*\)\s*\{.*?s->pinned\[i\]\.dropped", reg, re.S),
     f"{GS}: a full table must give up an entry whose claim was dropped (stuck readers would block every later registration)")
need(re.search(r"LWLockAcquire\s*\(\s*s->pin_lock[^;]*;\s*gen\s*=\s*pg_atomic_read_u64\s*\(\s*&s->generation\s*\)\s*;", reg)
     and re.search(r"gs_version_slot_gen\s*=\s*gen\s*;", reg),
     f"{GS}: the registration must read the slot's generation under the pin lock before it touches the table")
need(re.search(r"gs_version_decided\s*=\s*true\s*;\s*s\s*=\s*graph_store_get_my_slot\(\)\s*;", reg),
     f"{GS}: gs_version_register must decide before it can return for a missing slot")
for fn in ("gs_version_link_locked", "gs_version_register", "gs_version_release", "graph_store_pinned_journal_floor",
           "graph_store_pin_drop_oldest"):
    b = gf.get(fn, "")
    need(not re.search(r"\b(ereport|elog)\s*\(", b),
         f"{GS}: {fn} logs under the pin lock (record it, log after the release)")
adopt2 = gf.get("gs_worker_adopt_staging", "")
need("strtoul(colon" in adopt2 and not re.search(r"\breturn\s*;", adopt2.split("strtoul(colon", 1)[-1])
     and adopt2.count("ereport(ERROR") >= 4,
     f"{GS}: gs_worker_adopt_staging must refuse a named writes segment it cannot read whole, never return without it")
named2 = gf.get("gs_worker_leader_named", "")
need(re.search(r"if\s*\(\s*named\s*!=\s*NULL\s*&&\s*parsed\s*!=\s*1\s*&&\s*IsParallelWorker\(\)\s*\)\s*ereport\s*\(\s*ERROR", named2),
     f"{GS}: a worker must refuse a leader name it cannot read")
# 9
import glob as _glob
CHECK = "pdb_tam_worker_store_read_check"
# A string literal that reads a store table as SQL: the C side of a read
# through SPI, which goes through the table's scan.
STORE_TEXT = re.compile(r'"[^"\n]*\b(?:FROM|JOIN)\s+(?:plexaridb\.)?(pdb_nodes|pdb_edges_topology|pdb_edges_undirected|pdb_edge_payload|pdb_edges)\b', re.I)
STORE = re.compile(r"\b(graph_store_\w+|gs_\w+|pdb_tam_(?!worker_store_read_check)\w+|store_table_require|csr_\w+)\s*\(")
csrc = {}
for f in _glob.glob("src/**/*.c", recursive=True) + _glob.glob("enterprise/**/*.c", recursive=True):
    t = strip(open(f, errors="replace").read())
    for name, body in functions(t).items():
        csrc.setdefault(name, body)
def reach(name):
    """Whether a function, or any function it reaches in the tree (the
    whole call chain, not a fixed depth), reads the store, whether the
    chain calls the worker check, and whether it reads a store table
    through SQL text."""
    seen, todo = set(), [name]
    hit_store = hit_check = False
    hit_text = set()
    while todo:
        fn = todo.pop()
        if fn in seen:
            continue
        seen.add(fn)
        body = csrc.get(fn, "")
        hit_store |= bool(STORE.search(body))
        hit_check |= (CHECK + "(") in body
        hit_text |= set(t.lower() for t in STORE_TEXT.findall(body))
        for callee in set(re.findall(r"\b([A-Za-z_][A-Za-z0-9_]*)\s*\(", body)):
            if callee in csrc and callee not in seen and \
               not callee.startswith(("graph_store_", "gs_", "pdb_tam_", "csr_")):
                todo.append(callee)
    return hit_store, hit_check, hit_text

DOLLAR_TAG = re.compile(r"\$[A-Za-z_]*\$")

def sql_statements(text):
    """Split SQL into statements on top-level semicolons, past comments,
    quoted strings and dollar-quoted bodies; each with its bodies and
    literals blanked (for the attributes) and its dollar bodies (for the
    SQL ones)."""
    stmts, cur, plain, bodies, lits = [], [], [], [], []
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if text.startswith("--", i):
            j = text.find("\n", i)
            i = n if j < 0 else j
            continue
        if text.startswith("/*", i):
            j = text.find("*/", i + 2)
            i = n if j < 0 else j + 2
            continue
        if c == "'":
            j = i + 1
            while j < n:
                if text[j] == "'" and text.startswith("''", j):
                    j += 2
                    continue
                if text[j] == "'":
                    break
                j += 1
            cur.append(text[i:j + 1])
            plain.append("''")
            lits.append(text[i + 1:j].replace("''", "'"))
            i = j + 1
            continue
        m = DOLLAR_TAG.match(text, i) if c == "$" else None
        if m:
            tag = m.group(0)
            j = text.find(tag, i + len(tag))
            j = n if j < 0 else j
            bodies.append(text[i + len(tag):j])
            cur.append(text[i:j + len(tag)])
            plain.append("$$")
            i = j + len(tag)
            continue
        if c == ";":
            stmts.append(("".join(cur), "".join(plain), bodies, lits))
            cur, plain, bodies, lits = [], [], [], []
            i += 1
            continue
        cur.append(c)
        plain.append(c)
        i += 1
    if "".join(plain).strip():
        stmts.append(("".join(cur), "".join(plain), bodies, lits))
    return stmts

# The names a PARALLEL SAFE SQL body may carry that read no relation: the
# store's access method and its index method.
SQL_NAME_OK = {"pdb_graph_am", "pdb_graph_idx"}
# A PARALLEL SAFE function that reads a store table by name -- a SQL body,
# or a C function whose SQL text (SPI) does -- each with the names it may
# carry and why its read in a worker is safe.  Its scan of a store table
# goes through the access method, which refuses in a worker whose leader
# named no base or another one; what matters is that every plan calling it
# scans a store table, so its leader names one.
TABLE_READS = {
    "pdb_edge_in_graph_id": ({"pdb_edges_topology", "pdb_edge_scope"},
        "a filter on relationship ids: every SQL caller applies it to a scan "
        "of pdb_edges or the scope helpers' relationships, which scans "
        "pdb_edges_topology; the C caller checking a Cypher statement's "
        "created relationships applies it to an id array, a plan with no "
        "store scan, where a worker's read refuses because its leader named "
        "no base: an error, never a wrong answer.  Kept PARALLEL SAFE so the "
        "filter leaves the relationship scan parallel"),
    "_pdb_scope_end_visible": ({"pdb_nodes"},
        "emitted by the scope helpers' condition on a relationship alias, "
        "in a plan that scans pdb_edges_topology (directly or through "
        "pdb_edges and pdb_edges_undirected); kept PARALLEL SAFE so that "
        "condition leaves the scan parallel.  A direct call from a plan over "
        "other tables reaches a worker whose leader named no base, which "
        "refuses: an error, never a wrong answer"),
}
table_reads_seen = set()
safe_seen = 0
sql_files = sorted(_glob.glob("sql/extension/[0-9]*.sql") + _glob.glob("sql/modules/**/*.sql", recursive=True)
                   + _glob.glob("sql/generated/*.sql") + _glob.glob("enterprise/sql/*.sql"))
need(not os.path.isdir("enterprise") or any(f.startswith("enterprise/") for f in sql_files),
     "rule 9 found no enterprise/ SQL to read -- update this check")
for f in sql_files:
    for raw, plain, bodies, lits in sql_statements(open(f, errors="replace").read()):
        flat = " ".join(plain.split())
        if re.match(r"ALTER\s+FUNCTION\b", flat, re.I) and re.search(r"\bPARALLEL\s+SAFE\b", flat, re.I):
            bad.append(f"{f}: an ALTER FUNCTION makes a function PARALLEL SAFE "
                       "(declare it in its CREATE, where rule 9 reads it)")
            continue
        m = re.match(r"CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+([\w.\"]+)\s*\((.*?)\)\s*(.*)$", flat, re.I | re.S)
        if not m or not re.search(r"\bPARALLEL\s+SAFE\b", m.group(3), re.I):
            continue
        safe_seen += 1
        name, args = m.group(1), m.group(2)
        if re.search(r"\binternal\b", args):
            continue                  # a planner support function
        # A C function: AS '<any library>', '<symbol>', or the library
        # alone, when the symbol is the function's own name.
        flat_raw = " ".join(raw.split())
        sym = re.search(r"\bAS\s+'[^']+'\s*,\s*'(\w+)'", flat_raw, re.I)
        sym_name = sym.group(1) if sym else None
        if sym_name is None and re.search(r"\bLANGUAGE\s+'?c'?\b", flat, re.I):
            sym_name = name.split(".")[-1].strip('"')
        if sym_name is None:
            # A SQL body, dollar-quoted or a string literal.
            names = set(t.lower() for b in bodies + lits for t in re.findall(r"\b_?pdb_\w+", b, re.I)) - SQL_NAME_OK
            short = name.split(".")[-1].strip('"')
            if short in TABLE_READS:
                table_reads_seen.add(short)
                names -= TABLE_READS[short][0]
            need(not names,
                 f"{f}: {name} is PARALLEL SAFE and its SQL body names {sorted(names)} "
                 "(a store relation or an extension function)")
            continue
        hit_store, hit_check, hit_text = reach(sym_name)
        short = name.split(".")[-1].strip('"')
        if hit_text and not hit_check:
            if short in TABLE_READS:
                table_reads_seen.add(short)
                extra = hit_text - TABLE_READS[short][0]
                need(not extra,
                     f"{f}: {name} reads {sorted(extra)} through SQL text, which "
                     "TABLE_READS does not list for it")
            else:
                bad.append(f"{f}: {name} is PARALLEL SAFE and its C code reads a store table "
                           "through SQL text (list it in TABLE_READS with why every plan "
                           "calling it scans a store table, or mark it PARALLEL RESTRICTED)")
        need(not hit_store or hit_check,
             f"{f}: {name} is PARALLEL SAFE and reads the store without {CHECK} "
             "(mark it PARALLEL RESTRICTED or call the check)")
need(safe_seen >= 10, f"rule 9 read only {safe_seen} PARALLEL SAFE functions -- update this check")
# 10
par_class, sym_class = {}, {}
for f in sql_files:
    for raw, plain, bodies, lits in sql_statements(open(f, errors="replace").read()):
        flat = " ".join(plain.split())
        m = re.match(r"CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+([\w.\"]+)\s*\((.*?)\)\s*(.*)$", flat, re.I | re.S)
        if not m:
            continue
        short = m.group(1).split(".")[-1].strip('"')
        p = re.search(r"\bPARALLEL\s+(SAFE|RESTRICTED|UNSAFE)\b", m.group(3), re.I)
        k = p.group(1).upper() if p else "UNSAFE"
        par_class.setdefault(short, set()).add(k)
        flat_raw = " ".join(raw.split())
        sym = re.search(r"\bAS\s+'[^']+'\s*,\s*'(\w+)'", flat_raw, re.I)
        sym_name = sym.group(1) if sym else (
            short if re.search(r"\bLANGUAGE\s+'?c'?\b", flat, re.I) else None)
        if sym_name:
            sym_class.setdefault(sym_name, set()).add(k)
# A name with a SAFE overload is not refused: the overloads are told apart
# by their arguments, which this reading does not follow.
not_safe_syms = {s for s, ks in sym_class.items() if "SAFE" not in ks}
not_safe_names = {n for n, ks in par_class.items() if "SAFE" not in ks}
need(len(not_safe_syms) >= 10 and "pdb_statement_graph_id" in not_safe_syms,
     "rule 10 found too few PARALLEL RESTRICTED or UNSAFE C functions -- update this check")
MESSAGE_CALL = re.compile(r"\b(?:errmsg|errdetail|errhint|errcontext|elog|errmsg_internal)\s*\(")
def without_messages(body):
    """The body with each error-message call's arguments blanked, so a
    message that names a function is not taken for SQL that calls it."""
    out, i = [], 0
    for m in MESSAGE_CALL.finditer(body):
        if m.start() < i:
            continue
        out.append(body[i:m.end()])
        depth, j = 1, m.end()
        while j < len(body) and depth:
            depth += {"(": 1, ")": -1}.get(body[j], 0)
            j += 1
        i = j
    out.append(body[i:])
    return "".join(out)
for sym_name, ks in sorted(sym_class.items()):
    if "SAFE" not in ks:
        continue
    seen, todo = set(), [sym_name]
    while todo:
        fn = todo.pop()
        if fn in seen:
            continue
        seen.add(fn)
        body = csrc.get(fn, "")
        for callee in set(re.findall(r"\b([A-Za-z_]\w*)\s*\(", body)):
            if callee in not_safe_syms and callee != sym_name:
                bad.append(f"{sym_name} is PARALLEL SAFE and reaches {callee} (through {fn}), "
                           "the C function of a function that is not")
            if callee in csrc and callee not in seen:
                todo.append(callee)
        for lit in re.findall(r'"([^"\n]*)"', without_messages(body)):
            for n in set(re.findall(r"\b_?pdb_\w+", lit)) & not_safe_names:
                bad.append(f"{sym_name} is PARALLEL SAFE and its SQL text in {fn} names {n}, "
                           "a function that is not")
for fn in sorted(set(TABLE_READS) - table_reads_seen):
    bad.append(f"TABLE_READS lists {fn}, which no longer reads a store table by name "
               "while PARALLEL SAFE: remove it")
# A plan that scans no store table clears the name an earlier statement of
# the transaction left, so a worker's store read refuses rather than pass
# the check without this statement's base and writes.
need(re.search(r"if\s*\(\s*!reads_store\s*\)\s*buf\[0\]\s*=\s*'\\0'\s*;", note)
     and re.search(r'set_config_option\s*\(\s*"plexaridb\.parallel_leader_base"\s*,\s*buf\s*,\s*PGC_SUSET', note),
     f"{TAM}: a parallel plan that scans no store table must clear plexaridb.parallel_leader_base")
for fn in ("gs_slot_rebind_locked", "graph_store_drop_database_stores"):
    need(re.search(r"gs_remove_files_with_prefix\s*\([^;]*GS_VERSION_PREFIX_FMT", gf.get(fn, "")),
         f"{GS}: {fn} does not remove the database's version links")
JR = "src/engine/csr/graph_journal.c"
prune = functions(strip(open(JR).read())).get("gs_journal_prune", "")
need(re.search(r"held\s*=\s*graph_store_pinned_journal_floor\s*\(", prune)
     and re.search(r"if\s*\(\s*held\s*&&[^{]*seqs\[i\]\s*>=\s*floor\.seq[^{]*\)\s*\{.*?continue\s*;", prune, re.S),
     f"{JR}: gs_journal_prune does not keep the journal a registered version needs")

if bad:
    print("check-parallel-worker-base: FAIL -- a parallel worker could read or hand out positions of another base:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-parallel-worker-base: OK (the leader names its base; a worker on another base refuses)")
PY
