# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""PlexariDB Python Driver — a convenience wrapper around the neo4j driver."""

__version__ = "0.1.0"

from .driver import PlexariDBDriver
from .session import PlexariDBSession
from .result import Result, Record, Node, Relationship

__all__ = [
    "PlexariDBDriver",
    "PlexariDBSession",
    "Result",
    "Record",
    "Node",
    "Relationship",
    "__version__",
]
