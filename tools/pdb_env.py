# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
"""The dev container a runner talks to and the host ports it publishes.

scripts/pdb-env.sh decides them -- PDB_CONTAINER, PDB_PORT and
PDB_BOLT_PORT from the environment, else this worktree's compose override
(a container of the worktree's own), else the default, which a git worktree
is refused -- and this reads its answer, so the Python runners and the
shell ones resolve them one way.  A refusal ends the runner with its
message.  A runner
outside tools/ puts this directory on sys.path from its own __file__.
"""

import os
import subprocess
from pathlib import Path

_ROOT = Path(__file__).resolve().parents[1]
_answer = None


def _env():
    global _answer
    if _answer is None:
        res = subprocess.run(
            ["bash", str(_ROOT / "scripts" / "pdb-env.sh")],
            capture_output=True, text=True,
        )
        if res.returncode != 0:
            raise SystemExit(res.stderr.strip() or
                             f"scripts/pdb-env.sh failed with status {res.returncode}")
        out = res.stdout
        _answer = dict(line.split("=", 1) for line in out.splitlines() if "=" in line)
    return _answer


def container() -> str:
    """The dev container's name."""
    return _env()["PDB_CONTAINER"]


def port() -> int:
    """The host port the container publishes for PostgreSQL."""
    return int(_env()["PDB_PORT"])


def bolt_port() -> int:
    """The host port the container publishes for Bolt."""
    return int(_env()["PDB_BOLT_PORT"])


def bolt_bin() -> str:
    """The Bolt server binary a suite starts, as the container runs it from
    /plexaridb: PLEXARIDB_BOLT_BIN, else the build's ./plexaridb-bolt.  One
    name, so the same tests hold any server build to the same protocol."""
    return os.environ.get("PLEXARIDB_BOLT_BIN", "./plexaridb-bolt")


def bolt_bin_pattern() -> str:
    """bolt_bin() as a full-command-line process pattern that cannot match
    the command line of the search itself (each '.' as '[.]')."""
    return bolt_bin().replace(".", "[.]")
