#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-optional-libraries.sh -- nothing here needs a library this
# repository does not build, and no default module calls an optional one.
#
# A C file that dlopen()s a library by name depends on something no build
# here produces: its functions fail on every server that lacks it.  No C
# file in src/ or enterprise/ may open one, whatever module would declare
# its functions.
#
# sql/modules/optional/ is loaded on request (scripts/load_runtime_modules.sh,
# PDB_OPTIONAL_MODULES), so a function in sql/extension/ or a default module
# directory that calls one only an optional module declares fails whenever
# that module is not loaded.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re
import subprocess
import sys

# the tree as it stands: tracked files and untracked ones git does not ignore
files = subprocess.run(["git", "ls-files", "--cached", "--others", "--exclude-standard"],
                       capture_output=True, text=True, check=True).stdout.split()
# libraries this repository builds
OURS = {"plexaridb.so", "plexaridb_enterprise.so", "pdb_logical.so"}

bad = []
for f in files:
    if not (f.startswith(("src/", "enterprise/")) and f.endswith(".c")):
        continue
    src = open(f, encoding="utf-8", errors="replace").read()
    libs = {m.split("/")[-1] for m in re.findall(r'dlopen\(\s*"([^"]+\.so[^"]*)"', src)}
    for lib in sorted(l for l in libs if l not in OURS):
        bad.append(f"{f}: opens {lib}, which no build here makes")

DEFAULT = ("sql/extension/", "sql/modules/core/", "sql/modules/utilities/",
           "sql/modules/extensions/", "sql/modules/advanced/")

# A default-install function that calls one only an optional module
# declares fails whenever the module is not loaded: the call is resolved
# when it runs, not when it is created.
DECL = r"CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+(?:\w+\.)?(\w+)\s*\("
optional, default_decl, default_text = set(), set(), {}
for f in files:
    if not f.endswith(".sql") or "/versions/" in f:
        continue
    if f.startswith("sql/modules/optional/"):
        optional |= set(re.findall(DECL, open(f, encoding="utf-8").read(), re.I))
    elif f.startswith(DEFAULT):
        text = open(f, encoding="utf-8", errors="replace").read()
        default_decl |= set(re.findall(DECL, text, re.I))
        default_text[f] = re.sub(r"--[^\n]*", "", text)
# A table of the same name with its column list is not a call.
RELATION = re.compile(r"(?:\bTABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?|\bINSERT\s+INTO\s+)(?:\w+\.)?$", re.I)
for f, text in sorted(default_text.items()):
    for name in sorted(optional - default_decl):
        for m in re.finditer(r"\b" + name + r"\s*\(", text):
            if RELATION.search(text[max(0, m.start() - 40):m.start()]):
                continue
            bad.append(f"{f}: calls {name}, which only sql/modules/optional/ declares")
            break

if bad:
    print("check-optional-libraries: something needs what a default install lacks:")
    for b in sorted(set(bad)):
        print("  " + b)
    print("Build the library here or drop the code that opens it; declare a function a "
          "default module calls outside sql/modules/optional/.")
    sys.exit(1)
print(f"check-optional-libraries: OK (no outside library opened; {len(optional)} optional "
      "functions, none called by a default module)")
PY
