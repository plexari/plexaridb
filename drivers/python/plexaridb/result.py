# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""Result wrappers for ergonomic access to query output."""


class Node:
    """Lightweight wrapper around a node returned by Bolt.

    Supports dict-like property access via ``node["key"]`` and attribute
    access via ``node.id``, ``node.labels``, ``node.properties``.
    """

    def __init__(self, raw):
        if isinstance(raw, dict):
            self._id = raw.get("id")
            self._labels = raw.get("labels", [])
            self._properties = {
                k: v for k, v in raw.items() if k not in ("id", "labels")
            }
        else:
            # neo4j.graph.Node
            self._id = raw.id if hasattr(raw, "id") else raw.element_id
            self._labels = list(raw.labels) if hasattr(raw, "labels") else []
            self._properties = dict(raw) if hasattr(raw, "items") else {}

    @property
    def id(self):
        return self._id

    @property
    def labels(self):
        return self._labels

    @property
    def properties(self):
        return dict(self._properties)

    def get(self, key, default=None):
        return self._properties.get(key, default)

    def __getitem__(self, key):
        return self._properties[key]

    def __contains__(self, key):
        return key in self._properties

    def __repr__(self):
        return f"Node(id={self._id}, labels={self._labels}, properties={self._properties})"


class Relationship:
    """Lightweight wrapper around a relationship returned by Bolt."""

    def __init__(self, raw):
        if isinstance(raw, dict):
            self._id = raw.get("id")
            self._type = raw.get("type", "")
            self._start_node = raw.get("start_node")
            self._end_node = raw.get("end_node")
            self._properties = {
                k: v
                for k, v in raw.items()
                if k not in ("id", "type", "start_node", "end_node")
            }
        else:
            self._id = raw.id if hasattr(raw, "id") else raw.element_id
            self._type = raw.type if hasattr(raw, "type") else ""
            self._start_node = raw.start_node if hasattr(raw, "start_node") else None
            self._end_node = raw.end_node if hasattr(raw, "end_node") else None
            self._properties = dict(raw) if hasattr(raw, "items") else {}

    @property
    def id(self):
        return self._id

    @property
    def type(self):
        return self._type

    @property
    def start_node(self):
        return self._start_node

    @property
    def end_node(self):
        return self._end_node

    @property
    def properties(self):
        return dict(self._properties)

    def get(self, key, default=None):
        return self._properties.get(key, default)

    def __getitem__(self, key):
        return self._properties[key]

    def __repr__(self):
        return (
            f"Relationship(id={self._id}, type={self._type}, "
            f"properties={self._properties})"
        )


class Record:
    """A single row from a query result.

    Supports both index and key-based access::

        record[0]       # first column
        record["name"]  # by column name
    """

    def __init__(self, neo4j_record):
        self._record = neo4j_record

    def keys(self):
        return list(self._record.keys())

    def values(self):
        return list(self._record.values())

    def items(self):
        return list(zip(self.keys(), self.values()))

    def data(self):
        """Return the record as a plain dict."""
        return self._record.data()

    def get(self, key, default=None):
        try:
            return self[key]
        except (KeyError, IndexError):
            return default

    def __getitem__(self, key):
        return self._record[key]

    def __contains__(self, key):
        return key in self._record.keys()

    def __len__(self):
        return len(self._record.keys())

    def __repr__(self):
        return f"Record({dict(zip(self.keys(), self.values()))})"


class Result:
    """Iterable wrapper around a neo4j Result.

    Provides ``single()``, ``peek()``, ``consume()``, iteration,
    and ``keys()`` for column names.
    """

    def __init__(self, neo4j_result):
        self._result = neo4j_result

    def keys(self):
        """Return column names."""
        return list(self._result.keys())

    def single(self):
        """Return the single record, or raise if not exactly one."""
        raw = self._result.single()
        return Record(raw) if raw is not None else None

    def peek(self):
        """Peek at the next record without consuming it."""
        raw = self._result.peek()
        return Record(raw) if raw is not None else None

    def consume(self):
        """Consume and discard remaining records, returning summary info."""
        return self._result.consume()

    def fetch(self, n):
        """Fetch up to *n* records as a list of :class:`Record`."""
        return [Record(r) for r in self._result.fetch(n)]

    def __iter__(self):
        for raw_record in self._result:
            yield Record(raw_record)

    def __next__(self):
        return Record(next(self._result))
