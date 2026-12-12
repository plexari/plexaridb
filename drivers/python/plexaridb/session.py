# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""PlexariDB Session — wraps a neo4j Session with graph-algorithm helpers."""

from .result import Result


class PlexariDBSession:
    """A session bound to a single connection from the pool.

    Provides the standard ``run`` / ``begin_transaction`` API plus
    convenience methods for PlexariDB graph algorithms.
    """

    def __init__(self, neo4j_session):
        self._session = neo4j_session

    # -- core API ------------------------------------------------------------

    def run(self, cypher, parameters=None, **kwargs):
        """Execute a Cypher statement and return a :class:`Result`."""
        neo4j_result = self._session.run(cypher, parameters=parameters, **kwargs)
        return Result(neo4j_result)

    def begin_transaction(self):
        """Start an explicit transaction, returning a :class:`PlexariDBTransaction`."""
        return PlexariDBTransaction(self._session.begin_transaction())

    def execute_read(self, fn, *args, **kwargs):
        """Run *fn* inside a managed read transaction.

        ``fn`` receives a :class:`PlexariDBTransaction` as its first argument.
        """
        def _wrapped(tx):
            return fn(PlexariDBTransaction(tx), *args, **kwargs)
        return self._session.execute_read(_wrapped)

    def execute_write(self, fn, *args, **kwargs):
        """Run *fn* inside a managed write transaction.

        ``fn`` receives a :class:`PlexariDBTransaction` as its first argument.
        """
        def _wrapped(tx):
            return fn(PlexariDBTransaction(tx), *args, **kwargs)
        return self._session.execute_write(_wrapped)

    # -- graph algorithm helpers ---------------------------------------------

    def pagerank(self, damping=0.85, max_iter=20, top_k=10):
        """Run PageRank and return the top-k results."""
        return self.run(
            "CALL plexaridb.pagerank($damping, $max_iter, $top_k)",
            {"damping": damping, "max_iter": max_iter, "top_k": top_k},
        )

    def shortest_path(self, start_id, end_id):
        """Find the shortest path between two nodes."""
        return self.run(
            "CALL plexaridb.shortest_path($start_id, $end_id)",
            {"start_id": int(start_id), "end_id": int(end_id)},
        )

    def neighbors(self, node_id, direction="both", edge_type=None):
        """Return immediate neighbours of a node."""
        params = {
            "node_id": int(node_id),
            "direction": direction,
        }
        if edge_type is not None:
            return self.run(
                "CALL plexaridb.neighbors($node_id, $direction, $edge_type)",
                {**params, "edge_type": edge_type},
            )
        return self.run(
            "CALL plexaridb.neighbors($node_id, $direction)",
            params,
        )

    def communities(self, node_ids, resolution=1.0, max_iter=10):
        """Run Leiden community detection on a set of nodes."""
        return self.run(
            "CALL plexaridb.communities($node_ids, $resolution, $max_iter)",
            {
                "node_ids": [int(n) for n in node_ids],
                "resolution": resolution,
                "max_iter": max_iter,
            },
        )

    # -- lifecycle -----------------------------------------------------------

    def close(self):
        self._session.close()

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc_val, exc_tb):
        self.close()
        return False


class PlexariDBTransaction:
    """Thin wrapper around a neo4j transaction."""

    def __init__(self, neo4j_tx):
        self._tx = neo4j_tx

    def run(self, cypher, parameters=None, **kwargs):
        neo4j_result = self._tx.run(cypher, parameters=parameters, **kwargs)
        return Result(neo4j_result)

    def commit(self):
        self._tx.commit()

    def rollback(self):
        self._tx.rollback()

    def close(self):
        self._tx.close()

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc_val, exc_tb):
        if exc_type is not None:
            self.rollback()
        self.close()
        return False
