# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""
Memgraph Benchmark Runner
Professional runner for Memgraph benchmarks
"""

import os
import time
import json
from typing import List, Dict, Any, Optional
from .base import DatabaseRunner

# Import Neo4j driver (Memgraph is Bolt-compatible)
try:
    from neo4j import GraphDatabase

    MEMGRAPH_DRIVER_AVAILABLE = True
except ImportError:
    MEMGRAPH_DRIVER_AVAILABLE = False


class MemgraphRunner(DatabaseRunner):
    """Runner for Memgraph Docker container"""

    def __init__(self, benchmark_context):
        super().__init__(benchmark_context)
        from .base import detect_docker_port

        self.container_name = "benchmark-memgraph"
        self.host = os.getenv("MEMGRAPH_HOST", "localhost")
        self.bolt_port = int(
            os.getenv(
                "MEMGRAPH_PORT",
                detect_docker_port("memgraph", 7687) or "7687",
            )
        )
        self.username = os.getenv("MEMGRAPH_USER", "memgraph")
        self.password = os.getenv("MEMGRAPH_PASSWORD", "benchmark")
        self.database_name = os.getenv("MEMGRAPH_DB", "memgraph")
        self.driver = None

    def initialize(self):
        """Initialize Memgraph for benchmarking"""

        # Ensure container is running
        self._ensure_container_running()

        # Clear any existing test data
        self._cleanup_test_data()

    def _ensure_container_running(self):
        """Ensure Memgraph container is running and accessible"""
        if not MEMGRAPH_DRIVER_AVAILABLE:
            raise RuntimeError(
                "Neo4j Python driver not available. Please install: pip install neo4j"
            )

        # Wait for Memgraph to be ready with retries
        for attempt in range(12):  # 12 attempts * 5 seconds = 60 seconds max
            try:
                # Create driver and test connection
                uri = f"bolt://{self.host}:{self.bolt_port}"
                self.driver = GraphDatabase.driver(
                    uri, auth=(self.username, self.password)
                )

                # Test connection with a simple query
                with self.driver.session() as session:
                    result = session.run("RETURN 1 as health_check")
                    result.single()

                return

            except Exception:
                if self.driver:
                    try:
                        self.driver.close()
                    except:
                        pass
                    self.driver = None

            if attempt < 11:
                time.sleep(5)

        raise RuntimeError("Memgraph container not accessible after 60 seconds")

    def _cleanup_test_data(self):
        """Clean up any existing test data"""
        try:
            # Clear all nodes and relationships
            self.execute_query("MATCH (n) DETACH DELETE n", {})

        except Exception as e:
            # Ignore cleanup errors - database might be empty
            pass

    def execute_query(self, query: str, params: Dict[str, Any]) -> List[Dict[str, Any]]:
        """Execute query in Memgraph using Bolt protocol"""
        try:
            if not self.driver:
                raise RuntimeError("Memgraph driver not initialized")

            with self.driver.session() as session:
                result = session.run(query, params)

                # Convert Neo4j result format to list of dictionaries
                records = []
                for record in result:
                    # Convert record to dictionary
                    record_dict = {}
                    for key in record.keys():
                        value = record[key]
                        # Handle Neo4j types that might need conversion
                        if hasattr(value, "value"):
                            record_dict[key] = value.value
                        else:
                            record_dict[key] = value
                    records.append(record_dict)

                return records

        except Exception as e:
            raise RuntimeError(f"Memgraph query failed: {str(e)}")

    def _ensure_connection(self):
        """Ensure connection without cleanup (for --skip-load)."""
        self._ensure_container_running()

    def cleanup(self, **kwargs):
        """Cleanup after benchmarking (data preserved for --skip-load reuse)."""
        try:
            if self.driver:
                self.driver.close()
                self.driver = None

        except Exception as e:
            pass

    def get_version(self) -> str:
        """Get Memgraph version"""
        try:
            result = self.execute_query("SHOW VERSION", {})
            return result[0]["result"] if result else "unknown"
        except:
            return "unknown"

    def get_performance_stats(self) -> Dict[str, Any]:
        """Get performance statistics"""
        try:
            # Get node and relationship counts
            nodes = self.execute_query("MATCH (n) RETURN count(n) as count", {})
            edges = self.execute_query("MATCH ()-[r]->() RETURN count(r) as count", {})

            return {
                "node_count": nodes[0]["count"] if nodes else 0,
                "edge_count": edges[0]["count"] if edges else 0,
                "version": self.get_version(),
            }
        except:
            return {"error": "Failed to get stats"}
