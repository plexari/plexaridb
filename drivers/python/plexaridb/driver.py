# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""PlexariDB Driver — wraps the neo4j driver with PlexariDB defaults."""

from neo4j import GraphDatabase

from .session import PlexariDBSession


class PlexariDBDriver:
    """Connection manager for PlexariDB's Bolt-compatible server.

    Wraps the official neo4j Python driver, providing sensible defaults
    for PlexariDB (port 7687, optional auth) and connection pooling.

    Usage::

        driver = PlexariDBDriver("localhost")
        with driver.session() as session:
            result = session.run("MATCH (n) RETURN n LIMIT 10")
            for record in result:
                print(record["n"])
        driver.close()

    Or as a context manager::

        with PlexariDBDriver("localhost") as driver:
            with driver.session() as session:
                ...
    """

    def __init__(
        self,
        host="localhost",
        port=7687,
        auth=("neo4j", "password"),
        *,
        max_connection_pool_size=50,
        connection_acquisition_timeout=60.0,
        **kwargs,
    ):
        uri = f"bolt://{host}:{port}"
        # TLS default: encrypted=True for non-localhost hosts to prevent
        # plaintext credential transmission (CWE-319).  Callers
        # connecting to localhost (the typical dev case) get plaintext
        # by default to avoid TLS handshake hassle.  Either default can
        # be overridden by passing encrypted=True/False explicitly.
        if "encrypted" not in kwargs:
            is_localhost = host in ("localhost", "127.0.0.1", "::1", "")
            kwargs["encrypted"] = not is_localhost
        self._neo4j_driver = GraphDatabase.driver(
            uri,
            auth=auth,
            max_connection_pool_size=max_connection_pool_size,
            connection_acquisition_timeout=connection_acquisition_timeout,
            **kwargs,
        )

    # -- public API ----------------------------------------------------------

    def session(self, **kwargs):
        """Return a new PlexariDBSession (wraps a neo4j Session)."""
        neo4j_session = self._neo4j_driver.session(**kwargs)
        return PlexariDBSession(neo4j_session)

    def verify_connectivity(self):
        """Check that the server is reachable."""
        self._neo4j_driver.verify_connectivity()

    def close(self):
        """Shut down the driver and release all pooled connections."""
        self._neo4j_driver.close()

    # -- context manager -----------------------------------------------------

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc_val, exc_tb):
        self.close()
        return False
