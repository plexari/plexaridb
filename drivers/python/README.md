# PlexariDB Python Driver

A Python driver for [PlexariDB](https://github.com/plexari/plexaridb), the PostgreSQL-native graph database extension. Wraps the official [neo4j Python driver](https://neo4j.com/docs/python-manual/current/) to communicate via PlexariDB's Bolt-compatible server.

## Installation

From a checkout of the repository:

```bash
pip install ./drivers/python
```

To work on the driver itself, install it in editable mode:

```bash
cd drivers/python
pip install -e .
```

Requires `neo4j>=5.0` (installed automatically).

## Quick Start

```python
from plexaridb import PlexariDBDriver

# Connect to PlexariDB Bolt server
with PlexariDBDriver("localhost", 7687) as driver:
    with driver.session() as session:
        # Create nodes
        session.run("CREATE (n:Person {name: $name, age: $age})",
                     {"name": "Alice", "age": 30})

        # Query
        result = session.run("MATCH (n:Person) RETURN n.name AS name ORDER BY name")
        for record in result:
            print(record["name"])
```

## Connection

```python
from plexaridb import PlexariDBDriver

driver = PlexariDBDriver(
    host="localhost",           # default
    port=7687,                  # default Bolt port
    auth=("neo4j", "password"), # any value is accepted while the server has no authentication configured
    max_connection_pool_size=50,
    connection_acquisition_timeout=60.0,
)

# Health check
driver.verify_connectivity()

# Don't forget to close when done
driver.close()
```

## Sessions and Queries

```python
with driver.session() as session:
    # Simple query
    result = session.run("MATCH (n:Person) RETURN n.name AS name")
    names = [record["name"] for record in result]

    # Parameterized query
    result = session.run(
        "MATCH (n:Person) WHERE n.age > $min_age RETURN n.name AS name",
        {"min_age": 25}
    )

    # Single result
    record = session.run("RETURN 42 AS answer").single()
    print(record["answer"])  # 42
```

## Transactions

```python
# Explicit transaction
with driver.session() as session:
    tx = session.begin_transaction()
    tx.run("CREATE (n:Person {name: 'Eve'})")
    tx.commit()  # or tx.rollback()

# Managed transactions (auto-retry on transient errors)
with driver.session() as session:
    def create_person(tx, name, age):
        tx.run("CREATE (n:Person {name: $name, age: $age})",
               {"name": name, "age": age})

    session.execute_write(create_person, "Dave", 28)
```

## Graph Algorithm Helpers

```python
with driver.session() as session:
    # PageRank
    for record in session.pagerank(damping=0.85, top_k=5):
        print(record["node_id"], record["score"])

    # Shortest path
    for record in session.shortest_path(start_id=1, end_id=42):
        print(record["node_id"])

    # Neighbors
    for record in session.neighbors(node_id=1, direction="out"):
        print(record["neighbor_id"])
```

## Result Types

```python
result = session.run("RETURN 1 AS a, 'hello' AS b")

# Column names
result.keys()  # ["a", "b"]

# Record access
record = result.single()
record["a"]     # by name
record[0]       # by index
record.keys()   # ["a", "b"]
record.data()   # {"a": 1, "b": "hello"}
```

## License

Apache-2.0
