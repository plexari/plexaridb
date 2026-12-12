# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""
Base Database Runner for PlexariDB Benchmarks
Abstract base class for database-specific runners
"""

import subprocess
from abc import ABC, abstractmethod
from typing import List, Dict, Any, Optional


def detect_docker_port(container_pattern: str, internal_port: int) -> Optional[str]:
    """Auto-detect host port from Docker port mapping.

    Searches for running containers matching the pattern and returns
    the host port mapped to the given internal port.

    Args:
        container_pattern: Substring to match container name (e.g. "neo4j", "memgraph")
        internal_port: Internal container port (e.g. 7687)

    Returns:
        Host port as string, or None if not found.
    """
    try:
        result = subprocess.run(
            ["docker", "ps", "--format", "{{.Names}} {{.Ports}}"],
            capture_output=True,
            text=True,
            timeout=5,
        )
        for line in result.stdout.strip().split("\n"):
            if not line or container_pattern not in line.lower():
                continue
            # Parse port mappings like "0.0.0.0:17687->7687/tcp"
            for part in line.split():
                if f"->{internal_port}/tcp" in part:
                    # Extract host port: "0.0.0.0:17687->7687/tcp" -> "17687"
                    host_part = part.split("->")[0]
                    return host_part.rsplit(":", 1)[-1]
    except Exception:
        pass
    return None


class DatabaseRunner(ABC):
    """Abstract base class for database runners"""

    def __init__(self, benchmark_context):
        self.benchmark_context = benchmark_context

    @abstractmethod
    def initialize(self):
        """Initialize database for benchmarking"""
        pass

    @abstractmethod
    def execute_query(self, query: str, params: Dict[str, Any]) -> List[Dict[str, Any]]:
        """Execute a query and return results"""
        pass

    @abstractmethod
    def cleanup(self):
        """Cleanup after benchmarking"""
        pass

    @abstractmethod
    def get_version(self) -> str:
        """Get database version"""
        pass

    @abstractmethod
    def get_performance_stats(self) -> Dict[str, Any]:
        """Get performance statistics"""
        pass


def resolve_neo4j_endpoint():
    """Resolve the Neo4j host and Bolt port, from one place.

    runners/neo4j.py and validate_ldbc.py both call this, so every script
    reads the same variables, including NEO4J_URI, the one
    bench/kit/README.md documents.  Scripts that resolve the endpoint each
    on their own drift to different variable names.  On one box everything
    defaults to localhost:7687 and the divergence is invisible.  On the
    two-box topology the README exists to document, the operator sets the
    documented variable, a script ignores it, and the run fails against
    localhost after the whole engine-side setup has already completed.

    Precedence, most specific first:
      1. NEO4J_URI          -- bolt://host:port, the form the runbook documents
                               and the Neo4j driver's own convention
      2. NEO4J_HOST / NEO4J_BOLT_PORT
      3. NEO4J_PORT         -- deprecated alias for NEO4J_BOLT_PORT; warns
      4. docker port detection, then 7687

    Returns (host, port) as strings.
    """
    import os
    import sys
    from urllib.parse import urlparse

    uri = os.getenv("NEO4J_URI")
    if uri:
        # urlparse needs a scheme it knows to populate hostname/port; bolt://
        # and neo4j:// both parse correctly since they are netloc-style.
        parsed = urlparse(uri)
        if parsed.hostname:
            return parsed.hostname, str(parsed.port or 7687)
        print(f"warning: NEO4J_URI={uri!r} is not parseable as bolt://host:port"
              " -- falling back to NEO4J_HOST/NEO4J_BOLT_PORT", file=sys.stderr)

    host = os.getenv("NEO4J_HOST", "localhost")

    port = os.getenv("NEO4J_BOLT_PORT")
    if port is None:
        port = os.getenv("NEO4J_PORT")
        if port is not None:
            print("warning: NEO4J_PORT is deprecated; use NEO4J_BOLT_PORT",
                  file=sys.stderr)
    if port is None:
        port = detect_docker_port("neo4j", 7687) or "7687"

    return host, str(port)
