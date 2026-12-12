#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-gate-python-deps.sh -- every package the gate's Python imports on
# the host is listed in requirements-dev.txt.
#
# THE CLASS
#
# The gate (./docker-dev.sh check) runs Python suites on the host, with
# whatever interpreter is first on PATH.  A package one of them imports
# that no file in the repository declares is found only by a gate that
# fails at import, and on a machine that happens to have the package it is
# never found: the suite passes there and fails on the next machine.
#
# THE RULE
#
# The entry points are the tracked .py files docker-dev.sh names, the ones
# the rules and CI scripts run with python3, and drivers/python/tests/.
# From each, the repository's own modules are followed the way the files
# load them: an import resolved in the file's own directory, in the
# directory the gate runs it from (python3 -m puts that on sys.path:
# drivers/python for the driver suite, the repository root for the rest),
# or in one it adds to sys.path with os.path.join, and a .py file named by
# a string literal (importlib.util.spec_from_file_location).  Every other
# import that is not in the standard library is a third-party package, and
# it must be listed in requirements-dev.txt.  An import is optional, and not
# required, when it sits in a try whose ImportError handler neither exits
# nor raises (a fallback or a pytest.skip), or when it is
# pytest.importorskip.  A listed package that nothing reached imports fails
# as well, so the list stays the gate's and nothing else's.
#
# docker-dev.sh check reads the same list and refuses to start while a
# package on it cannot be imported.
#
# The openCypher TCK step runs under a Python of its own, since it needs
# an old release of tzdata no other step may be held to.  That requirement
# is declared too (tck/requirements.txt, holding tzdata below the release
# scripts/ci/tck-diff.sh refuses), tck-diff.sh names the file when it
# refuses, and the gate asks tck-diff.sh --check-python before it creates
# its run directory, so a host without that Python fails at once and not
# after the build.
#
# Pass a repository root to check another tree (check-rule-teeth.sh does).
set -euo pipefail
root="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

unset GIT_DIR GIT_INDEX_FILE GIT_WORK_TREE
python3 -I - "$root" <<'PY'
import ast, os, re, subprocess, sys

root = sys.argv[1]
os.chdir(root)
REQS = "requirements-dev.txt"

tracked = subprocess.run(["git", "ls-files", "-co", "--exclude-standard", "*.py"],
                         capture_output=True, text=True, check=True).stdout.split()
tracked_set = set(tracked)

# The entry points: .py paths named in docker-dev.sh, files the rules and
# CI scripts hand to python3, and the Bolt driver suite run as a directory.
entries = set()
gate = open("docker-dev.sh").read()
entries |= {f for f in tracked if f in gate}
entries |= {f for f in tracked if f.startswith("drivers/python/tests/")}
run_py = re.compile(r'python3?(?:\s+-I)?\s+"?(?:\$[A-Za-z_{}]+/)?([\w./-]+\.py)')
scripts = subprocess.run(["git", "ls-files", "-co", "--exclude-standard",
                          "scripts/check-*.sh", "scripts/ci/*.sh"],
                         capture_output=True, text=True, check=True).stdout.split()
for s in scripts:
    for line in open(s):
        if line.lstrip().startswith("#"):
            continue
        for p in run_py.findall(line):
            if p in tracked_set:
                entries.add(p)


def path_literals(call):
    """The string parts of an os.path.join(...) argument, or of a plain
    string, in order; None when the argument holds no string."""
    parts = []
    for n in ast.walk(call):
        if isinstance(n, ast.Constant) and isinstance(n.value, str):
            parts.append(n.value)
    return parts or None


def search_dirs(path, tree, cwd):
    """The directories a file's own imports are resolved in: its own, the
    directory its process runs in, and each one it puts on sys.path.  A
    path starting with '..' is taken from the file's directory, the
    container's /plexaridb/ mount from the repository root, and any other
    from the repository root (the files build those from a ROOT they
    derive from __file__)."""
    here = os.path.dirname(path)
    dirs = [here, cwd]
    for n in ast.walk(tree):
        if (isinstance(n, ast.Call) and isinstance(n.func, ast.Attribute)
                and n.func.attr in ("insert", "append")
                and isinstance(n.func.value, ast.Attribute)
                and n.func.value.attr == "path" and n.args):
            parts = path_literals(n.args[-1])
            if not parts:
                continue
            if parts[0] == "..":
                d = os.path.normpath(os.path.join(here, *parts))
            elif parts[0].startswith("/plexaridb/"):
                d = os.path.normpath(parts[0][len("/plexaridb/"):])
            else:
                d = os.path.normpath(os.path.join(*parts))
            dirs.append(d)
    return dirs


def local_module(name, dirs):
    for d in dirs:
        for cand in (os.path.join(d, name + ".py"),
                     os.path.join(d, name, "__init__.py")):
            cand = os.path.normpath(cand)
            if cand in tracked_set:
                return cand
    return None


def handler_is_fatal(handler):
    for n in ast.walk(handler):
        if isinstance(n, ast.Raise):
            return True
        if isinstance(n, ast.Call):
            f = n.func
            name = f.attr if isinstance(f, ast.Attribute) else getattr(f, "id", "")
            if name in ("exit", "_exit"):
                return True
    return False


def optional_imports(tree):
    """Import nodes a try guards with an ImportError handler that neither
    exits nor raises."""
    opt = set()
    for t in ast.walk(tree):
        if not isinstance(t, ast.Try):
            continue
        guards = False
        for h in t.handlers:
            names = []
            if h.type is None:
                names = ["BaseException"]
            else:
                for n in ast.walk(h.type):
                    if isinstance(n, ast.Name):
                        names.append(n.id)
            if any(x in ("ImportError", "ModuleNotFoundError", "Exception",
                         "BaseException") for x in names) and not handler_is_fatal(h):
                guards = True
        if guards:
            for stmt in t.body:
                for n in ast.walk(stmt):
                    if isinstance(n, (ast.Import, ast.ImportFrom)):
                        opt.add(id(n))
    return opt


# Each file is followed with the directory its process runs in: the
# gate runs the driver suite from drivers/python, everything else from the
# repository root.
DRIVER_TESTS = "drivers/python/tests/"
required = {}       # module -> files importing it unguarded
seen = set()
todo = [(e, "drivers/python" if e.startswith(DRIVER_TESTS) else ".")
        for e in sorted(entries)]
while todo:
    f, cwd = todo.pop()
    if (f, cwd) in seen or not os.path.exists(f):
        continue
    seen.add((f, cwd))
    try:
        tree = ast.parse(open(f, encoding="utf-8").read(), f)
    except SyntaxError as e:
        print(f"check-gate-python-deps: cannot parse {f}: {e}", file=sys.stderr)
        sys.exit(1)
    dirs = search_dirs(f, tree, cwd)
    optional = optional_imports(tree)
    for n in ast.walk(tree):
        names = []
        if isinstance(n, ast.Import):
            names = [a.name for a in n.names]
        elif isinstance(n, ast.ImportFrom) and n.level == 0 and n.module:
            names = [n.module]
        elif isinstance(n, ast.ImportFrom) and n.level > 0:
            continue
        elif (isinstance(n, ast.Constant) and isinstance(n.value, str)
              and n.value.endswith(".py") and "/" not in n.value.strip("./")):
            # A file loaded by its path: the literal is its name, joined
            # onto a directory the code builds; take the tracked files
            # with that name in the file's search directories, else any.
            hits = [t for t in tracked if os.path.basename(t) == n.value
                    and os.path.dirname(t) in dirs]
            if not hits:
                hits = [t for t in tracked if os.path.basename(t) == n.value]
            todo.extend((h, cwd) for h in hits)
            continue
        for m in names:
            top = m.split(".")[0]
            if top in sys.stdlib_module_names or top == "__future__":
                continue
            loc = local_module(top, dirs)
            if loc:
                todo.append((loc, cwd))
                continue
            if id(n) in optional:
                continue
            required.setdefault(top, set()).add(f)

if not os.path.exists(REQS):
    print(f"check-gate-python-deps: {REQS} is missing; the gate's packages are listed there")
    sys.exit(1)
listed = {}         # module -> requirement line
for line in open(REQS):
    body, _, comment = line.partition("#")
    pkg = body.strip()
    if not pkg:
        continue
    m = re.search(r"import:\s*([\w.]+)", comment)
    mod = m.group(1) if m else re.split(r"[<>=!~;\[ ]", pkg)[0].lower().replace("-", "_")
    listed[mod] = pkg

bad = False
missing = sorted(set(required) - set(listed))
if missing:
    bad = True
    print(f"check-gate-python-deps: the gate imports these and {REQS} does not list them:")
    for m in missing:
        files = sorted(required[m])
        more = f", and {len(files) - 3} more" if len(files) > 3 else ""
        print(f"  {m} ({', '.join(files[:3])}{more})")
unused = sorted(set(listed) - set(required))
if unused:
    bad = True
    print(f"check-gate-python-deps: {REQS} lists these and nothing the gate runs imports them:")
    for m in unused:
        print(f"  {listed[m]}")
# The TCK step's own Python: declared, named by the refusal, asked for early.
TCK_REQS = "tck/requirements.txt"
tck_lines = ([l.split("#")[0].strip() for l in open(TCK_REQS)]
             if os.path.exists(TCK_REQS) else [])
if "tzdata<2024.2" not in tck_lines:
    bad = True
    print(f"check-gate-python-deps: {TCK_REQS} must hold tzdata<2024.2, the release "
          "the TCK's expected results were recorded with")
tck_diff = open("scripts/ci/tck-diff.sh").read()
if f"pip install -r {TCK_REQS}" not in tck_diff or "--check-python" not in tck_diff:
    bad = True
    print(f"check-gate-python-deps: scripts/ci/tck-diff.sh must name {TCK_REQS} when it "
          "refuses its Python, and take --check-python")
early = gate.find("tck-diff.sh --check-python")
if early < 0 or early > gate.find('GATE_RUN_DIR="${PDB_GATE_ROOT'):
    bad = True
    print("check-gate-python-deps: docker-dev.sh check must ask tck-diff.sh --check-python "
          "before it creates its run directory")
if bad:
    sys.exit(1)
print(f"check-gate-python-deps: OK ({len(listed)} packages, {len({f for f, _ in seen})} files from {len(entries)} entry points)")
PY
