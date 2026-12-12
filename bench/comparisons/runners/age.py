# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""
Apache AGE Benchmark Runner
Runner for Apache AGE (A Graph Extension) PostgreSQL extension
"""

import os
import time
import json
from typing import List, Dict, Any, Optional
from .base import DatabaseRunner

try:
    import psycopg2
    import psycopg2.extras

    PSYCOPG2_AVAILABLE = True
except ImportError:
    PSYCOPG2_AVAILABLE = False


class AgeRunner(DatabaseRunner):
    """Runner for Apache AGE Docker container"""

    def __init__(self, benchmark_context):
        super().__init__(benchmark_context)
        self.container_name = "benchmark-age"
        self.host = os.getenv("AGE_HOST", "localhost")
        self.port = int(os.getenv("AGE_PORT", "15432"))
        self.database_name = os.getenv("AGE_DB", "age_bench")
        self.user = os.getenv("AGE_USER", "postgres")
        self.password = os.getenv("AGE_PASSWORD", "age")
        self.graph_name = "benchmark"
        self.connection = None

    def initialize(self):
        """Initialize AGE for benchmarking"""
        self._ensure_connection()
        self._setup_age()

    def _ensure_connection(self):
        """Ensure AGE container is accessible"""
        if not PSYCOPG2_AVAILABLE:
            raise RuntimeError("psycopg2 not available. pip install psycopg2-binary")


        for attempt in range(12):
            try:
                self.connection = psycopg2.connect(
                    host=self.host,
                    port=self.port,
                    dbname=self.database_name,
                    user=self.user,
                    password=self.password,
                )
                self.connection.autocommit = True
                cur = self.connection.cursor()
                cur.execute("SELECT 1")
                cur.fetchone()
                cur.close()
                return
            except Exception:
                if self.connection:
                    try:
                        self.connection.close()
                    except Exception:
                        pass
                    self.connection = None

            if attempt < 11:
                time.sleep(5)

        raise RuntimeError("AGE connection failed after 60 seconds")

    def _setup_age(self):
        """Set up AGE extension and graph"""
        cur = self.connection.cursor()
        try:
            cur.execute("CREATE EXTENSION IF NOT EXISTS age")
            cur.execute("LOAD 'age'")
            cur.execute("SET search_path = ag_catalog, public")

            # Drop existing graph if present
            try:
                cur.execute(
                    f"SELECT * FROM ag_catalog.drop_graph('{self.graph_name}', true)"
                )
            except Exception:
                self.connection.rollback()

            # Create fresh graph
            cur.execute(f"SELECT * FROM ag_catalog.create_graph('{self.graph_name}')")
        except Exception as e:
            pass
        finally:
            cur.close()

    def execute_query(self, query: str, params: Dict[str, Any]) -> List[Dict[str, Any]]:
        """Execute Cypher query via AGE's ag_catalog.cypher function"""
        try:
            cur = self.connection.cursor()

            # AGE doesn't support parameterized Cypher -- inline parameters.
            # Use cursor.mogrify() so the values are escaped by the same
            # rules Postgres uses (E'...' with backslash escapes when
            # needed) and the connection's client_encoding is respected.
            # Pasting the raw value between quotes would break, or be
            # injected into, on any `'` in it.
            if params:
                def _lit(v):
                    # mogrify('%s', (v,)) returns the SQL-quoted form of v
                    # honoring the connection's encoding.
                    return cur.mogrify("%s", (v,)).decode(cur.connection.encoding or "utf-8")

                for key, val in params.items():
                    placeholder = f"${key}"
                    if isinstance(val, (list, tuple)):
                        list_str = ", ".join(_lit(v) for v in val)
                        query = query.replace(placeholder, f"[{list_str}]")
                    elif val is None:
                        query = query.replace(placeholder, "null")
                    else:
                        query = query.replace(placeholder, _lit(val))

            # AGE requires wrapping Cypher in SQL:
            # SELECT * FROM ag_catalog.cypher('graph_name', $$ CYPHER $$) as (col agtype);
            #
            # For queries that return data, we need to specify the output columns.
            # AGE uses 'agtype' for all return values.

            # Detect if it's a write query (CREATE/DELETE/SET/MERGE) vs read query
            query_upper = query.strip().upper()
            is_write = any(
                query_upper.startswith(kw) or f"\n{kw}" in query_upper
                for kw in ["CREATE", "DELETE", "DETACH", "SET", "MERGE", "REMOVE"]
            )

            # For write queries with no RETURN, use void return
            has_return = "RETURN" in query_upper

            if has_return:
                # Count the number of return items to build column spec
                # Simple heuristic: count commas in the RETURN clause
                return_clause = query[query.upper().rfind("RETURN") + 6 :].strip()
                # Remove ORDER BY, LIMIT etc
                for kw in ["ORDER BY", "LIMIT", "SKIP"]:
                    idx = return_clause.upper().find(kw)
                    if idx >= 0:
                        return_clause = return_clause[:idx]

                num_cols = return_clause.count(",") + 1
                col_spec = ", ".join(f"c{i} agtype" for i in range(num_cols))

                age_sql = f"""
                    SELECT * FROM ag_catalog.cypher('{self.graph_name}',
                    $age_cypher${query}$age_cypher$) as ({col_spec})
                """
            else:
                age_sql = f"""
                    SELECT * FROM ag_catalog.cypher('{self.graph_name}',
                    $age_cypher${query}$age_cypher$) as (result agtype)
                """

            cur.execute("SET search_path = ag_catalog, public")
            cur.execute("LOAD 'age'")
            cur.execute(age_sql)

            if has_return:
                rows = cur.fetchall()
                records = []
                for row in rows:
                    record = {}
                    for i, val in enumerate(row):
                        record[f"c{i}"] = val
                    records.append(record)
                return records
            else:
                try:
                    cur.fetchall()
                except Exception:
                    pass
                return []

        except Exception as e:
            # Rollback on error to keep connection usable
            try:
                self.connection.rollback()
            except Exception:
                pass
            raise RuntimeError(f"AGE query failed: {str(e)}")
        finally:
            cur.close()

    def cleanup(self, **kwargs):
        """Cleanup after benchmarking"""
        try:
            if self.connection:
                cur = self.connection.cursor()
                try:
                    cur.execute("SET search_path = ag_catalog, public")
                    cur.execute("LOAD 'age'")
                    cur.execute(
                        f"SELECT * FROM ag_catalog.drop_graph('{self.graph_name}', true)"
                    )
                except Exception:
                    pass
                finally:
                    cur.close()
                self.connection.close()
                self.connection = None
        except Exception as e:
            pass

    def get_version(self) -> str:
        """Get AGE version"""
        try:
            cur = self.connection.cursor()
            cur.execute("SELECT extversion FROM pg_extension WHERE extname = 'age'")
            row = cur.fetchone()
            cur.close()
            return row[0] if row else "unknown"
        except Exception:
            return "unknown"

    def get_performance_stats(self) -> Dict[str, Any]:
        """Get performance statistics"""
        return {"version": self.get_version()}
