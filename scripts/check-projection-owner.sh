#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-projection-owner.sh -- a memory projection belongs to the role that
# built it.
#
# THE CLASS
#
# A named memory projection is a file every backend of the database maps,
# built with its creator's privileges and policies.  Keyed by (database,
# name) alone, it would let any role read, drop, rebuild or squat another
# role's projection by name, and a file readable by everyone in /tmp
# would show its rows to any local user.  A mapping unmapped while a
# statement holds pointers into it crashes the backend.
#
# THE RULE (src/engine/csr/projection_store.c)
#
# 1. Every exported projection_store_* accessor resolves the name to the
#    caller's own projection: it calls projection_resolve_owner or
#    projection_cache_lookup (which does), or -- the build -- takes the
#    caller (GetUserId) as the creator, or -- the list -- asks
#    projection_may_list of every entry, the registry's and the
#    directory's.  The exceptions are listed in NOT_A_READ with why.
# 2. projection_cache_lookup resolves through projection_resolve_owner, and
#    both its hot paths (a slotted mapping, a slotless one) keep a mapping
#    only for the role it was resolved for (e->owner == key.user); the
#    slotless one only while the file is the same file (device, inode,
#    mtime, size).
# 3. projection_resolve_owner resolves to the caller (GetUserId) alone:
#    no other role's projection -- not a member's, not a superuser's
#    (another role reads one as its creator, SET ROLE).  Nothing in the
#    file asks has_privs_of_role.  projection_may_list admits a superuser
#    or the creator, for the list only.
# 4. The registry's slot match includes the creator, the eviction takes only
#    the caller's own slots, and the header check requires the creator the
#    file name names, the database's and the creator's lifetimes (an OID
#    is given out again after its database or role is dropped), and zero
#    reserved bytes.
# 5. Every file this source creates (open with O_CREAT) is mode 0600
#    (S_IRUSR | S_IWUSR), and the default directory is made 0700.
# 6. A file is opened only through projection_open_checked: no link, no
#    wait on a fifo (O_NONBLOCK), a regular file of the server's, readable
#    by no one else, by the descriptor -- whose size the mapping takes.
# 7. A role holds at most its share of the shared slots; the build claims
#    its slot before it publishes; it allocates the file's blocks
#    (posix_fallocate) before writing through the mapping, under a cap.
# 8. A mapping is never unmapped while a transaction may hold pointers into
#    it: get_csr, the one accessor that hands out pointers, marks the
#    mapping (handed_out); projection_cache_unmap unmaps a mapping at once
#    only when it is not marked, and otherwise retires it, under a cap
#    (an ERROR past it, which the build asks about before it publishes);
#    projection_retired_release (registered with RegisterXactCallback)
#    unmaps the retired at the transaction's end, commit or abort, and
#    alone clears the marks; no other accessor hands out a pointer into a
#    mapping.  munmap runs nowhere else but on a mapping remap
#    made and never wired, and on the build's own.
# 9. A reader never evicts: every slot claim but the build's passes
#    may_evict false, and the claim's eviction is behind may_evict.  The
#    build asks projection_claim_precheck before its scan (SPI_connect).
# 10. A caller holding a CSR handle asks nothing more of the name: no
#    function under src/ that calls projection_store_get_csr calls a
#    name-based projection accessor, before or after it, itself or through
#    a helper of its file, and indexes come from the handle
#    (projection_csr_idx_of) -- a second lookup may find a rebuilt file
#    whose indexes and counts do not fit the first's arrays.  The
#    projection GraphView takes the handle when made and answers every op
#    from it.
# The regress test plexaridb_projection_store and the TAP test
# test/tap/t/030_projection_owner.pl hold the behaviour.
# Pass a repository root to check another tree (the teeth do).
set -u
root="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

python3 - "$root" <<'PY'
import os, re, subprocess, sys

root = sys.argv[1]
P = "src/engine/csr/projection_store.c"
bad = []


def strip_c(t):
    t = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), t, flags=re.S)
    return re.sub(r"//[^\n]*", "", t)


def functions(t):
    funcs = {}
    for m in re.finditer(r"^(?=[A-Za-z_])(?:static\s+)?[\w\s\*]+?\b(\w+)\s*\([^;{]*\)\s*\{", t, re.M):
        if m.group(1) in ("if", "for", "while", "switch", "return"):
            continue
        i, d = m.end() - 1, 0
        for j in range(i, len(t)):
            if t[j] == "{":
                d += 1
            elif t[j] == "}":
                d -= 1
                if d == 0:
                    funcs.setdefault(m.group(1), (t[m.start():i], t[i:j + 1]))
                    break
    return funcs


raw = open(os.path.join(root, P), encoding="utf-8").read()
t = strip_c(raw)
f = functions(t)

NOT_A_READ = {
    "projection_store_register_shmem_hooks": "registers the settings and shared memory at load",
    "projection_store_reclaim_orphaned_slots": "frees slots whose files are gone; withheld from PUBLIC",
    "projection_store_note_drop": "records a dropped database or role, from the object-access hook",
    "projection_store_purge_new_oid": "removes a new database's or role's OID's leftovers, from the object-access hook",
    "projection_store_reclaim_dead": "frees the slots and files of databases and roles that are gone, from the janitor launcher",
    "projection_store_reclaim_forget": "forgets the janitor launcher's last pass; reads nothing",
}
RESOLVE = re.compile(r"\b(projection_resolve_owner|projection_cache_lookup)\s*\(")
exported = [n for n, (head, _) in f.items()
            if n.startswith("projection_store_") and not head.lstrip().startswith("static")]
if not exported:
    bad.append(f"{P}: no projection_store_* accessor found")
for n in exported:
    head, body = f[n]
    if n in NOT_A_READ:
        continue
    if n == "projection_store_list":
        # every entry, the registry's and the directory's, is one it may list
        if len(re.findall(r"projection_may_list\s*\(", body)) < 2:
            bad.append(f"{P}: projection_store_list does not ask projection_may_list of both "
                       "the registry's entries and the directory's")
        continue
    if n == "projection_store_build":
        if not re.search(r"\bOid\s+owner\s*=\s*GetUserId\s*\(\s*\)", body):
            bad.append(f"{P}: projection_store_build does not build as the caller (owner = GetUserId())")
        continue
    if not RESOLVE.search(body):
        bad.append(f"{P}: {n} reads a projection without resolving the name to one the caller "
                   "may use (projection_resolve_owner / projection_cache_lookup)")
for n in NOT_A_READ:
    if n not in exported:
        bad.append(f"NOT_A_READ lists {n}, which is gone: remove it")

lookup = f.get("projection_cache_lookup", ("", ""))[1]
if "projection_resolve_owner" not in lookup:
    bad.append(f"{P}: projection_cache_lookup does not resolve the owner")
# both hot paths (every return of a kept entry before the name is resolved)
# return a mapping only for the role it was resolved for
ri = lookup.find("projection_resolve_owner(")
hot = [m for m in re.finditer(r"\breturn\s+e\s*;", lookup) if ri < 0 or m.start() < ri]
for m in hot:
    k = lookup.rfind("if (e != NULL", 0, m.start())
    if k < 0 or "e->owner == key.user" not in lookup[k:m.start()]:
        line = lookup.count("\n", 0, m.start())
        bad.append(f"{P}: projection_cache_lookup keeps a mapping (return e, +{line}) without "
                   "checking it was resolved for this role (e->owner == key.user)")
if len(hot) < 2:
    bad.append(f"{P}: projection_cache_lookup has fewer than two hot paths (slotted, slotless)")
if not re.search(r"e->slot\s*==\s*NULL\s*&&\s*e->owner\s*==\s*key\.user", lookup) or \
        not re.search(r"st\.st_dev\s*==\s*e->dev\s*&&\s*st\.st_ino\s*==\s*e->inode\s*&&"
                      r"\s*st\.st_mtime\s*==\s*e->mtime", lookup):
    bad.append(f"{P}: projection_cache_lookup's slotless hot path does not keep its mapping "
               "only while the file is the same file (inode, mtime) for the same role")

resolve = f.get("projection_resolve_owner", ("", ""))[1]
if not re.search(r"\bOid\s+me\s*=\s*GetUserId\s*\(\s*\)", resolve) or \
        re.findall(r"\*owner\s*=\s*([^;]+);", resolve) != ["me"] or \
        re.search(r"\bsuperuser\s*\(|has_privs_of_role|is_member_of_role", resolve):
    bad.append(f"{P}: projection_resolve_owner resolves to a creator other than the caller "
               "(GetUserId) alone")
if re.search(r"\bhas_privs_of_role\s*\(|\bis_member_of_role\s*\(", t):
    bad.append(f"{P}: a projection is resolved through role membership (has_privs_of_role): "
               "another role reads one as its creator, SET ROLE")
may = f.get("projection_may_list", ("", ""))[1]
if not ("superuser()" in may and re.search(r"owner\s*==\s*GetUserId\s*\(\s*\)", may)):
    bad.append(f"{P}: projection_may_list is not superuser or creator")
if "projection_may_use" in f:
    bad.append(f"{P}: projection_may_use is back: resolution is the caller's own alone")

# 8. munmap at once only of a mapping get_csr handed nothing out of; the
#    rest at the transaction's end, under a cap
unmap = f.get("projection_cache_unmap", ("", ""))[1]
um = [m.start() for m in re.finditer(r"\bmunmap\s*\(", unmap)]
if len(um) != 1 or not re.search(r"if\s*\([^{;]*!\s*e->handed_out\s*\)\s*\{\s*\(void\)\s*munmap", unmap) \
        or "projection_retired[" not in unmap:
    bad.append(f"{P}: projection_cache_unmap unmaps a mapping get_csr may have handed out "
               "pointers into (unmap now only when !e->handed_out; retire the rest)")
refusal = f.get("projection_retire_refusal", ("", ""))[1]
if not re.search(r"projection_retired_n\s*>=\s*PROJECTION_RETIRED_MAX", refusal) or \
        not re.search(r"projection_retired_bytes\s*\+\s*e->size\s*>", refusal) or \
        not re.search(r"why\s*=\s*projection_retire_refusal\s*\(\s*e\s*\)\s*;\s*if\s*\(\s*why\s*!=\s*0\s*\)\s*"
                      r"projection_retire_error\s*\(", unmap) or \
        "ereport(ERROR" not in f.get("projection_retire_error", ("", ""))[1]:
    bad.append(f"{P}: projection_cache_unmap retires without a cap (count and bytes, an ERROR "
               "past it): a loop of rebuilds pins unlinked files and map entries")
csr = f.get("projection_store_get_csr", ("", ""))[1]
if not re.search(r"e->handed_out\s*=\s*true", csr):
    bad.append(f"{P}: projection_store_get_csr does not mark the mapping it hands out")
rel = f.get("projection_retired_release", ("", ""))[1]
if not (re.search(r"\bmunmap\s*\(", rel) and re.search(r"e->handed_out\s*=\s*false", rel)):
    bad.append(f"{P}: projection_retired_release does not unmap the retired and clear the marks")
if "RegisterXactCallback(projection_retired_release" not in t:
    bad.append(f"{P}: projection_retired_release is never registered")
for ev in ("XACT_EVENT_COMMIT", "XACT_EVENT_ABORT", "XACT_EVENT_PARALLEL_COMMIT",
           "XACT_EVENT_PARALLEL_ABORT", "XACT_EVENT_PREPARE"):
    if ev not in rel:
        bad.append(f"{P}: projection_retired_release does not act on {ev}: retired mappings "
                   "and the marks would outlive the transaction")
for fn, (_, body) in f.items():
    if fn != "projection_retired_release" and re.search(r"handed_out\s*=\s*false", body):
        bad.append(f"{P}: {fn} clears a mapping's mark (handed_out = false): only the "
                   "transaction's end may")
# the one accessor handing out pointers into a mapping is get_csr; the rest
# copy, or index a value out
for fn, (head, body) in f.items():
    if not fn.startswith("projection_store_") or head.lstrip().startswith("static") or \
            fn == "projection_store_get_csr":
        continue
    for m in re.finditer(r"\be->(node_ids|fwd_\w+|rev_\w+|base)\b(?!\s*\[)", body):
        stmt = body[body.rfind(";", 0, m.start()) + 1:m.start()]
        if "memcpy(" not in stmt:
            bad.append(f"{P}: {fn} hands out e->{m.group(1)}, a pointer into the mapping: only "
                       "get_csr may, which marks it")
# the build checks the limit before it publishes; its forget comes after
bb = f.get("projection_store_build", ("", ""))[1]
pr, cl, rn, fg = (bb.find("projection_cache_forget_refusal("),
                  bb.find("projection_registry_find_or_claim_locked("),
                  bb.find("rename(tmp_path, live_path)"), bb.rfind("projection_cache_forget(name)"))
if pr < 0 or cl < 0 or rn < 0 or pr > cl or pr > rn or fg < rn:
    bad.append(f"{P}: the build does not check the retired mappings' limit "
               "(projection_cache_forget_refusal) before it claims its slot and publishes: "
               "its forget after the rename could fail the statement with the new projection live")
for fn, (_, body) in f.items():
    if re.search(r"\bmunmap\s*\(", body) and fn not in (
            "projection_retired_release", "projection_cache_unmap", "projection_cache_remap",
            "projection_store_build"):
        bad.append(f"{P}: {fn} calls munmap: a mapping is unmapped only at the transaction's "
                   "end (projection_retired_release)")
remap = f.get("projection_cache_remap", ("", ""))[1]
if re.search(r"munmap\s*\(\s*e->", remap):
    bad.append(f"{P}: projection_cache_remap unmaps the entry's mapping, not the one it made")

# 9. readers never evict; the build checks its claim before its work
for fn, (_, body) in f.items():
    for m in re.finditer(r"projection_registry_find_or_claim_locked\s*\(([^;]*)\)\s*;", body, re.S):
        args = [a.strip() for a in m.group(1).split(",")]
        if fn == "projection_store_build":
            continue
        if len(args) != 4 or args[3] != "false":
            bad.append(f"{P}: {fn} claims a slot that may evict (may_evict not false): a reader "
                       "goes slotless rather than remove the creator's other projection")
claimb = f.get("projection_registry_find_or_claim_locked", ("", ""))[1]
if not re.search(r"free_slot\s*<\s*0\s*&&\s*!\s*may_evict", claimb):
    bad.append(f"{P}: the claim's eviction is not behind may_evict")
buildb = f.get("projection_store_build", ("", ""))[1]
pi, si = buildb.find("projection_claim_precheck("), buildb.find("SPI_connect(")
if pi < 0 or si < 0 or pi > si:
    bad.append(f"{P}: the build does not check its slot claim (projection_claim_precheck) before "
               "its scan")

find = f.get("projection_registry_find_locked", ("", ""))[1]
if "s->owner == owner" not in find:
    bad.append(f"{P}: the registry's slot match does not include the creator")
claim = f.get("projection_registry_find_or_claim_locked", ("", ""))[1]
if not re.search(r"s->db_oid\s*!=\s*MyDatabaseId\s*\|\|\s*s->owner\s*!=\s*owner", claim):
    bad.append(f"{P}: the eviction may take another role's slot")
hdr = f.get("projection_header_valid", ("", ""))[1]
if not ("hdr->creator == owner" in hdr and "hdr->reserved3 == 0" in hdr and "hdr->build_id != 0" in hdr):
    bad.append(f"{P}: the header check does not require the file's creator, a build id and zero reserved bytes")
# The OIDs in a file's name are given out again once their database or role
# is gone: the header names the lifetimes the file was built in, and the
# check requires this database's and this creator's.
if not ("hdr->database == MyDatabaseId" in hdr and
        "projection_row_xmin(DATABASEOID, MyDatabaseId)" in hdr and
        "projection_row_xmin(AUTHOID, owner)" in hdr):
    bad.append(f"{P}: the header check does not require the database's and the creator's lifetimes")

for m in re.finditer(r"\bopen\s*\(([^;]*?O_CREAT[^;]*?)\)\s*;", t, re.S):
    if not re.search(r"S_IRUSR\s*\|\s*S_IWUSR\s*$", m.group(1).strip()):
        line = t.count("\n", 0, m.start()) + 1
        bad.append(f"{P}:{line}: a projection file is created with a mode other than 0600 (S_IRUSR | S_IWUSR)")
if not re.search(r"mkdir\s*\(\s*dir\s*,\s*S_IRWXU\s*\)", t):
    bad.append(f"{P}: the default directory is not created 0700 (mkdir(dir, S_IRWXU))")

# 6. Opening: a projection file is opened only through projection_open_checked,
#    which refuses a link (O_NOFOLLOW) and, by the descriptor (fstat), a file
#    that is not regular, not the server's, or readable by others -- and the
#    mapping takes the descriptor's size, never a stat() taken before open.
oc = f.get("projection_open_checked", ("", ""))[1]
if not ("O_NOFOLLOW" in oc and "O_NONBLOCK" in oc and re.search(r"\bfstat\s*\(", oc) and "geteuid()" in oc
        and "S_ISREG" in oc and re.search(r"S_IRWXG\s*\|\s*S_IRWXO", oc)):
    bad.append(f"{P}: projection_open_checked does not refuse links, non-regular files, "
               "other owners and group/other access by the descriptor")
for fn in ("projection_cache_remap", "projection_stats_of"):
    b = f.get(fn, ("", ""))[1]
    if "projection_open_checked(" not in b or re.search(r"\bopen\s*\(\s*path\s*,\s*O_RDONLY", b) \
            or re.search(r"\bstat\s*\(\s*path", b):
        bad.append(f"{P}: {fn} opens a projection file other than through projection_open_checked")
# 7. The pool: a role's share (the claim counts the role's slots against a
#    quota the build passes from plexaridb.projection_slots_per_role), and the
#    build claims its slot before it publishes (the rename), so a refused
#    claim leaves the role's previous file; every block is allocated before
#    the mapping is written (posix_fallocate, never ftruncate), under a cap.
claim = f.get("projection_registry_find_or_claim_locked", ("", ""))[1]
if not re.search(r"held\s*>=\s*quota", claim):
    bad.append(f"{P}: the slot claim does not hold a role to its share of the pool")
build = f.get("projection_store_build", ("", ""))[1]
if "plexaridb_projection_slots_per_role" not in build:
    bad.append(f"{P}: the build does not pass the per-role quota to the claim")
ci, ri = build.find("projection_registry_find_or_claim_locked("), build.find("rename(tmp_path, live_path)")
if ci < 0 or ri < 0 or ci > ri:
    bad.append(f"{P}: the build publishes (rename) before it claims its slot: a refused claim "
               "would leave the caller without its previous projection")
if re.search(r"\bftruncate\s*\(", build) or not re.search(r"\bposix_fallocate\s*\(", build):
    bad.append(f"{P}: the build writes through a mapping without allocating its blocks "
               "(posix_fallocate): a full volume kills the backend")
if not re.search(r"if\s*\(\s*file_size\s*>\s*\(size_t\)\s*plexaridb_projection_max_file_mb\b", build):
    bad.append(f"{P}: the build does not cap the file's size")

# 10. a function holding a CSR handle -- one that reaches projection_store_get_csr
#     or graphview_projection through any chain of calls, in any file --
#     makes no other lookup by name in all it reaches: one lookup, the
#     handle's.  Bare names count (a function pointer is a call), macros are
#     followed, and a macro or a bare mention of a lookup is refused.
NAMED_NAMES = ("projection_store_(?:exists|node_count|edge_count|get_all_nodes|get_neighbors|"
               "stats|get_csr|idx_of|drop|build|list|reclaim_orphaned_slots)|graphview_projection|"
               "pdb_projection_(?:exists|node_count|edge_count|get_all_nodes|get_neighbors)")
NAMED = re.compile(r"\b(%s)\s*\(" % NAMED_NAMES)
NAMED_BARE = re.compile(r"\b(%s)\b(?!\s*\()" % NAMED_NAMES)
HANDLE = {"projection_store_get_csr", "graphview_projection"}
if "projection_store_idx_of" in t or not f.get("projection_csr_idx_of"):
    bad.append(f"{P}: a name-based index lookup (projection_store_idx_of) is back; "
               "indexes come from the handle (projection_csr_idx_of)")
srcs = subprocess.run(["git", "-C", root, "ls-files", "src/*.c", "src/*.h"], capture_output=True,
                      text=True).stdout.split()
index, macros = {}, {}
for rel_path in srcs:
    path = os.path.join(root, rel_path)
    if not os.path.exists(path):
        continue
    src = re.sub(r'"(?:\\.|[^"\\\n])*"', '""',
                 strip_c(open(path, encoding="utf-8", errors="replace").read()))
    for m in re.finditer(r"^#\s*define\s+(\w+)(?:\([^)]*\))?[ \t]*((?:.*\\\n)*.*)$", src, re.M):
        macros[m.group(1)] = m.group(2)
        if re.search(r"\b(%s)\b" % NAMED_NAMES, m.group(2)):
            bad.append(f"{rel_path}: macro {m.group(1)} names a projection lookup: call it "
                       "where it can be seen")
        if "##" in m.group(2) and re.search(r"projection_store_|graphview_|pdb_projection_",
                                            m.group(2)):
            bad.append(f"{rel_path}: macro {m.group(1)} pastes tokens into a projection name: "
                       "a lookup built by ## is one this rule cannot see")
    if not rel_path.endswith(".c"):
        continue
    for fn, (head, body) in functions(src).items():
        index.setdefault(fn, []).append((rel_path, head.lstrip().startswith("static"), body))
    for m in NAMED_BARE.finditer(src):
        line = src.count("\n", 0, m.start()) + 1
        bad.append(f"{rel_path}:{line}: {m.group(1)} named without a call (a pointer to a "
                   "lookup hides it from this rule)")


def resolve(name, from_file):
    cands = index.get(name, [])
    same = [c for c in cands if c[0] == from_file]
    if same:
        return same[0]
    glob = [c for c in cands if not c[1]]
    return glob[0] if glob else None


IDENT = re.compile(r"\b([A-Za-z_]\w*)\b")
LOOKUP_RE = re.compile(NAMED_NAMES)
callees = {}            # (file, name) -> identifiers it names that are functions or macros
for name, defs in index.items():
    for (fl, _, body) in defs:
        callees[(fl, name)] = [c for c in IDENT.findall(body)
                               if c != name and (c in index or c in macros)]
for name, body in macros.items():
    callees[("#", name)] = [c for c in IDENT.findall(body) if c != name and (c in index or c in macros)]


def node(n, fl):
    if n in macros and n not in index:
        return ("#", n)
    hit = resolve(n, fl)
    return (hit[0], n) if hit else None


# the functions that reach a handle, by name over the reversed call graph
holders = set()
rev = {}
for (fl, n), cs in callees.items():
    for c in cs:
        rev.setdefault(c, set()).add(n)
todo = list(HANDLE)
while todo:
    c = todo.pop()
    for caller in rev.get(c, ()):
        if caller not in holders and not LOOKUP_RE.fullmatch(caller):
            holders.add(caller)
            todo.append(caller)


def lookups(fn, file, stack=()):
    """The lookups fn makes, one entry per call site: a helper called twice
    counts its lookups twice.  The lookups themselves are not entered; a
    cycle adds nothing more."""
    nd = node(fn, file)
    if nd is None or nd in stack:
        return []
    fl, n = nd
    body = macros[n] if fl == "#" else resolve(n, fl)[2]
    sites = []
    for c in IDENT.findall(body):
        if c == n:
            continue
        if LOOKUP_RE.fullmatch(c):
            sites.append(c)
        elif c in index or c in macros:
            sites += lookups(c, fl if fl != "#" else file, stack + (nd,))
    return sites


for fn in sorted(holders):
    for (fl, _, _) in index.get(fn, []):
        sites = lookups(fn, fl)
        if HANDLE & set(sites) and len(sites) > 1:
            bad.append(f"{fl}: {fn} holds a CSR handle and makes {len(sites)} lookups by name "
                       f"({', '.join(sorted(set(sites)))}): a second lookup may find another "
                       "file; take everything from the handle")

# the projection GraphView answers every op from the handle it took
gvp = "src/engine/storage/graphview.c"
gvs = strip_c(open(os.path.join(root, gvp), encoding="utf-8").read())
gvf = functions(gvs)
if "projection_store_get_csr(" not in gvf.get("graphview_projection", ("", ""))[1]:
    bad.append(f"{gvp}: graphview_projection does not take the projection's CSR handle")
for fn, (_, body) in gvf.items():
    if fn.startswith("projection_") and NAMED.search(body):
        bad.append(f"{gvp}: the projection view's {fn} looks the name up again: answer from "
                   "the handle the view took")

if bad:
    print("check-projection-owner: a projection may be used by a role other than its creator, or unmapped under a statement:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-projection-owner: OK ({len(exported)} accessors; each resolves a name to the caller's own projection)")
PY
