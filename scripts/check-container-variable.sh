#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-container-variable.sh — every runner, and the gate, reach the dev
# container and its ports one way; the gate tests the build it installed;
# and the gate runs every rule.
#
# THE CLASS
#
# Several checkouts (git worktrees) can each run a dev container of their
# own.  A runner that names its container any other way than the shared
# one -- its own environment variable, or the default container's name
# written in -- reaches the wrong container: it drops and re-creates
# databases in another checkout's container and tests another build, and
# a runner that connects from the host with a port written in reaches that
# port's server whatever the checkout.  A gate that installs a new build
# without restarting the server tests the library the server loaded at its
# last start.  A gate that runs its rules from a hand-kept list lets a rule
# left off the list fail unseen.
#
# scripts/pdb-env.sh decides the container (PDB_CONTAINER, else
# the worktree's compose override, else the default) and its host ports
# (PDB_PORT, PDB_BOLT_PORT, else what the container publishes); the shell
# runners source it, the Python ones read it through tools/pdb_env.py.
#
# WHAT IT FLAGS (in docker-dev.sh and every .sh/.py under scripts/, test/,
# tools/ and drivers/python/tests; the tree root is $1, default this
# checkout)
#
# - the default container's name anywhere but in scripts/pdb-env.sh
#   and as the compose service key PDB_COMPOSE_SERVICE in docker-dev.sh (a
#   compose service, not a container name);
# - scripts/pdb-env.sh giving the default container to a git worktree:
#   its default is reached only past the worktree test
#   (_pdb_env_is_worktree), which refuses with exit 2, so a check run in a
#   worktree without PDB_CONTAINER never reads the main checkout's build;
# - a shell script that reads PDB_CONTAINER without sourcing
#   scripts/pdb-env.sh (or scripts/ci/lib.sh, which does), and a
#   Python one that reads it from the environment rather than pdb_env;
# - an environment variable naming a container read other than
#   PDB_CONTAINER, or the bench's PDB_BENCH_CONTAINER (another container):
#   a shell default (`${X_CONTAINER:-...}`), a shell read of one the script
#   (or scripts/ci/lib.sh, when it sources it) does not set, or a Python
#   os.environ / os.getenv read;
# - a host port for the dev container written into a runner: PLEXARIDB_PORT
#   read (not set for a bench tool), or 5432/5434/5435/7687 after localhost, as a URI's port or as a
#   PORT's value (a line about Neo4j is another server and stays);
# - docker-dev.sh not sourcing scripts/pdb-env.sh (which exports
#   PDB_CONTAINER to the runners it starts);
# - the gate (run_full_check) installing a build without restarting the
#   server (gate_restart_server) and checking that it runs the installed
#   library (gate_loaded_library_is_installed) before the next step;
# - the gate calling a rule other than through run_check, not running
#   run_every_other_check, or an exemption in GATE_EXEMPT_CHECKS that names
#   no scripts/check-*.sh or gives no reason.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

ROOT="${1:-.}"

python3 - "$ROOT" <<'PY'
import os, re, sys

root = sys.argv[1]
DEFAULT = "plexaridb" + "-dev"          # spelled apart: this file is a script too
RESOLVER = "scripts/pdb-env.sh"
ALLOWED_VARS = {"PDB_CONTAINER", "PDB_BENCH_CONTAINER"}
SKIP_DIRS = {"expected", "results", "failures", "__pycache__", "node_modules",
             ".venv", "venv", "output_iso"}
bad = []

files = []
if os.path.exists(os.path.join(root, "docker-dev.sh")):
    files.append("docker-dev.sh")
for top in ("scripts", "test", "tools", "drivers/python/tests"):
    for dirpath, dirnames, filenames in os.walk(os.path.join(root, top)):
        dirnames[:] = [d for d in dirnames if d not in SKIP_DIRS]
        for fn in filenames:
            if fn.endswith((".sh", ".py")):
                files.append(os.path.relpath(os.path.join(dirpath, fn), root))
files.sort()

name_re = re.compile(re.escape(DEFAULT) + r"(?![-\w])")
compose_ok = re.compile(r'^PDB_COMPOSE_SERVICE="' + re.escape(DEFAULT) + r'"$')
sources_resolver = re.compile(r"^\s*(?:source|\.)\s+.*(?:/pdb-env\.sh|/lib\.sh)\"?\s*$", re.M)

sh_default_read = re.compile(r"\$\{([A-Za-z_][A-Za-z0-9_]*CONTAINER[A-Za-z0-9_]*)(?::?[-=?+])")
sh_plain_read = re.compile(r"\$\{?([A-Za-z_][A-Za-z0-9_]*CONTAINER[A-Za-z0-9_]*)\b")
sh_assign = re.compile(r"(?:^|[\s;(])(?:export\s+|local\s+(?:-[a-zA-Z]+\s+)?|readonly\s+)?"
                       r"([A-Za-z_][A-Za-z0-9_]*CONTAINER[A-Za-z0-9_]*)=")
sh_for = re.compile(r"\bfor\s+([A-Za-z_][A-Za-z0-9_]*CONTAINER[A-Za-z0-9_]*)\s+in\b")
py_read = re.compile(r"""os\.(?:environ\.get|getenv)\(\s*["']([A-Za-z0-9_]*CONTAINER[A-Za-z0-9_]*)["']"""
                     r"""|os\.environ\[\s*["']([A-Za-z0-9_]*CONTAINER[A-Za-z0-9_]*)["']\s*\]""")
DEV_PORTS = r"(?:5432|5434|5435|7687)"
port_res = [
    re.compile(r"""(?:getenv|environ\.get|environ\[)\(?\s*["']PLEXARIDB_PORT|\$\{?PLEXARIDB_PORT\b"""),
    re.compile(r"(?:localhost|127\.0\.0\.1)(?::|[\"']?\s*,\s*[\"']?)" + DEV_PORTS + r"\b"),
    re.compile(r"\b[A-Z_]*PORT\s*=\s*[\"']?" + DEV_PORTS + r"\b"),
    re.compile(r"""getenv\([^)]*PORT[^)]*,\s*["']""" + DEV_PORTS + r"""["']\)"""),
]

def read(rel):
    with open(os.path.join(root, rel), encoding="utf-8", errors="replace") as f:
        return f.read()

def assigned(text):
    return set(sh_assign.findall(text)) | set(sh_for.findall(text))

def is_comment(line, is_sh):
    s = line.lstrip()
    return s.startswith("#")

res_path = os.path.join(root, RESOLVER)
if os.path.exists(res_path):
    rt = read(RESOLVER)
    if not re.search(r'if _pdb_env_is_worktree; then[^\n]*\n(?:[^\n]*\n){0,5}?\s*exit 2\s*\n\s*fi\s*\n\s*'
                     r'PDB_CONTAINER="' + re.escape(DEFAULT) + r'"', rt) \
            or "--git-common-dir" not in rt:
        bad.append(f"{RESOLVER}: the default container must be given only past the worktree "
                   "test (_pdb_env_is_worktree, comparing the git directory with the common "
                   "one), which refuses a worktree with exit 2")

lib_rel = "scripts/ci/lib.sh"
lib_assigned = assigned(read(lib_rel)) if os.path.exists(os.path.join(root, lib_rel)) else set()

for rel in files:
    text = read(rel)
    is_sh = rel.endswith(".sh")
    lines = text.splitlines()
    # 1. the default container named only by the resolver
    if rel != RESOLVER:
        for n, line in enumerate(lines, 1):
            if not name_re.search(line):
                continue
            if rel == "docker-dev.sh" and compose_ok.match(line.strip()):
                continue
            bad.append(f"{rel}:{n}: names the default container; it comes from "
                       f"{RESOLVER} (PDB_CONTAINER, else the compose override, else "
                       f"the default): {line.strip()[:100]}")
    # 2. the container read through the resolver
    if is_sh and rel != RESOLVER:
        reads = [n for n, line in enumerate(lines, 1)
                 if not is_comment(line, True) and re.search(r"\$\{?PDB_CONTAINER\b", line)]
        if reads and not sources_resolver.search(text):
            bad.append(f"{rel}:{reads[0]}: reads PDB_CONTAINER without sourcing "
                       f"{RESOLVER} (or scripts/ci/lib.sh): unset, it would not "
                       f"find a lane's own container")
    if not is_sh:
        for n, line in enumerate(lines, 1):
            if re.search(r"""os\.(?:environ\.get|getenv)\(\s*["']PDB_CONTAINER["']|os\.environ\[\s*["']PDB_CONTAINER""", line):
                bad.append(f"{rel}:{n}: reads PDB_CONTAINER from the environment; "
                           f"pdb_env.container() resolves it (tools/pdb_env.py)")
    # 3. no other container variable read
    if is_sh:
        mine = assigned(text)
        if re.search(r"(?:source|\.)\s+\S*lib\.sh", text):
            mine |= lib_assigned
        for n, line in enumerate(lines, 1):
            if is_comment(line, True):
                continue
            for v in sh_default_read.findall(line):
                if v not in ALLOWED_VARS:
                    bad.append(f"{rel}:{n}: reads the container from {v}; "
                               f"the variable is PDB_CONTAINER")
            for v in sh_plain_read.findall(line):
                if v not in ALLOWED_VARS and v not in mine:
                    bad.append(f"{rel}:{n}: reads {v}, which it does not set; "
                               f"the container variable is PDB_CONTAINER")
    else:
        for n, line in enumerate(lines, 1):
            for a, b in py_read.findall(line):
                v = a or b
                if v not in ALLOWED_VARS:
                    bad.append(f"{rel}:{n}: reads the container from {v}; "
                               f"the variable is PDB_CONTAINER")
    # 4. no host port for the dev container written into a runner
    if rel != RESOLVER:
        for n, line in enumerate(lines, 1):
            if is_comment(line, is_sh) or re.search(r"neo4j", line, re.I):
                continue
            if any(r.search(line) for r in port_res):
                bad.append(f"{rel}:{n}: writes a host port for the dev container; "
                           f"PDB_PORT / PDB_BOLT_PORT (pdb_env.port(), "
                           f"pdb_env.bolt_port()) are the container's: {line.strip()[:90]}")

# 5. and 6. docker-dev.sh: sources the resolver; the gate tests what it
# installed; the gate runs every rule
dd = os.path.join(root, "docker-dev.sh")
if not os.path.exists(dd):
    bad.append("docker-dev.sh not found")
else:
    t = read("docker-dev.sh")
    if not re.search(r'^\. "\$\(dirname "\$\{BASH_SOURCE\[0\]\}"\)/scripts/pdb-env\.sh"$', t, re.M):
        bad.append("docker-dev.sh does not source scripts/pdb-env.sh (which "
                   "exports PDB_CONTAINER to the runners it starts)")
    for fn in ("gate_restart_server", "gate_loaded_library_is_installed"):
        if not re.search(r"^" + fn + r"\(\) \{", t, re.M):
            bad.append(f"docker-dev.sh: {fn} not defined")
    m = re.search(r"^run_full_check\(\) \{\n(.*?)\n\}\n", t, re.M | re.S)
    if not m:
        bad.append("docker-dev.sh: run_full_check not found")
    else:
        gate = m.group(1)
        steps = re.split(r"\n\s*gate_step ", gate)
        installs = [s for s in steps if "make install" in s]
        if not installs:
            bad.append("docker-dev.sh: the gate installs no build")
        for s in installs:
            i = s.index("make install")
            rest = s[i:]
            if "gate_restart_server" not in rest or "gate_loaded_library_is_installed" not in rest:
                bad.append("docker-dev.sh: a gate step installs a build without "
                           "restarting the server and checking that it runs the "
                           "installed library before the next step")
        # The steps after the build are functions (gate_post_<id>) the gate
        # runs side by side; they are the gate as much as its own body.
        posts = dict(re.findall(r"^gate_post_([a-z0-9-]+)\(\) \{\n(.*?)\n\}\n", t, re.M | re.S))
        for c in re.findall(r"scripts/check-[a-z0-9-]+\.sh", gate + "\n".join(posts.values())):
            bad.append(f"docker-dev.sh: the gate calls {c} other than through "
                       f"run_check (run_every_other_check reads the rules the "
                       f"gate names from its run_check calls)")
        listed = re.search(r"^GATE_POST_STEPS=\((.*?)^\)", t, re.M | re.S)
        listed = re.findall(r'^\s*"([a-z0-9-]+);', listed.group(1), re.M) if listed else []
        if not re.search(r'^\s*gate_run_steps [^\n]*"\$\{GATE_POST_STEPS\[@\]\}"', gate, re.M) or \
                "rules" not in listed or \
                not re.search(r"^\s*if run_every_other_check; then", posts.get("rules", ""), re.M):
            bad.append("docker-dev.sh: the gate does not run "
                       "run_every_other_check (every rule it does not name): "
                       "run_full_check runs GATE_POST_STEPS, which lists the step "
                       "rules, whose gate_post_rules runs it")
        for sid in listed:
            if sid not in posts:
                bad.append(f"docker-dev.sh: GATE_POST_STEPS lists {sid}, and no gate_post_{sid} runs it")
        # The steps that read what a whole server shares run on a server of
        # their own, one after the other: GATE_OWN_SERVERS gives isolation
        # and the planner-count tests one server, every step it names is a
        # step the gate runs, and the step dispatcher points each step at
        # its server; a step does not choose its own.
        own = re.search(r'^GATE_OWN_SERVERS="([^"]*)"', t, re.M)
        own = dict(e.split(":", 1) for e in own.group(1).split()) if own else {}
        alone = re.search(r'^GATE_ALONE_ONE_AT_A_TIME="([^"]*)"', t, re.M)
        alone = alone.group(1).split() if alone else []
        steps = set(re.findall(r'^\s*"([a-z0-9-]+);[0-9]+;', t, re.M))
        if not own.get("isolation") or own.get("isolation") != own.get("regress-alone"):
            bad.append("docker-dev.sh: GATE_OWN_SERVERS does not give isolation and "
                       "regress-alone one server of their own")
        if not {"isolation", "regress-alone"} <= set(alone):
            bad.append("docker-dev.sh: GATE_ALONE_ONE_AT_A_TIME does not run isolation "
                       "and regress-alone one after the other")
        for sid in own:
            if sid not in steps:
                bad.append(f"docker-dev.sh: GATE_OWN_SERVERS names {sid}, which is no step")
        if not re.search(r'PDB_CONTAINER=\$\(gate_server_of "\$2"\)\s*\n\s*export PDB_CONTAINER\s*\n\s*"gate_post_\$2"', t):
            bad.append("docker-dev.sh: the step dispatcher does not point each step at "
                       "its server (gate_server_of) before it runs it")
        for sid, body in posts.items():
            if "PDB_CONTAINER=" in body:
                bad.append(f"docker-dev.sh: gate_post_{sid} sets PDB_CONTAINER; "
                           "GATE_OWN_SERVERS chooses a step's server")
    if not re.search(r"^run_every_other_check\(\) \{", t, re.M) or \
            "scripts/check-*.sh" not in t:
        bad.append("docker-dev.sh: run_every_other_check does not loop over "
                   "scripts/check-*.sh")
    ex = re.search(r"^GATE_EXEMPT_CHECKS=\((.*?)^\)", t, re.M | re.S)
    if not ex:
        bad.append("docker-dev.sh: GATE_EXEMPT_CHECKS not found")
    else:
        for entry in re.findall(r'"([^"]*)"', ex.group(1)):
            name, _, reason = entry.partition(":")
            if not os.path.exists(os.path.join(root, "scripts", f"check-{name}.sh")):
                bad.append(f"docker-dev.sh: GATE_EXEMPT_CHECKS names check-{name}, "
                           f"which does not exist")
            if not reason.strip():
                bad.append(f"docker-dev.sh: GATE_EXEMPT_CHECKS exempts check-{name} "
                           f"without a reason")

if bad:
    print("check-container-variable: FAIL -- a runner reaches the dev container "
          "or its ports another way, the gate tests another build, or it skips "
          "a rule")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-container-variable: OK ({len(files)} scripts reach the container "
      f"through {RESOLVER}; the gate restarts onto its build and runs every rule)")
PY
