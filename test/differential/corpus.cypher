# PlexariDB / Neo4j differential test corpus.
#
# One Cypher query per line, lines starting with # are comments.
# The harness sorts result rows before diffing, so RETURN order is
# not significant — but RETURN columns and column names ARE significant.
#
# Run:
#   make audit-diff           # against a running neo4j
#   make audit-diff-baseline  # plexaridb-only, capture for later compare
#
# When adding a query:
#   1. Add it here.
#   2. Run `make audit-diff` against a Neo4j with the same dataset.
#   3. If results match, you've added a regression check.
#   4. If results differ, INVESTIGATE — is it a known semantic
#      divergence (document in docs/cypher/divergence.md), or is it
#      a bug?

# ---- Smoke tests (engine-agnostic constants) ----
RETURN 1 + 1 AS sum
RETURN [1, 2, 3] AS list
RETURN size([1, 2, 3, 4, 5]) AS sz
RETURN length('hello world') AS len
RETURN toUpper('foo') AS up

# ---- MATCH / pattern (require seeded graph: Person/Company) ----
MATCH (n:Person) RETURN n.name AS name LIMIT 5
MATCH (n:Person) WHERE n.age > 30 RETURN n.name AS name
MATCH (a:Person)-[:KNOWS]->(b:Person) RETURN a.name AS a, b.name AS b LIMIT 5

# ---- Path semantics (TRAIL / SHORTEST — known divergence area) ----
# These are likely to diverge from Neo4j because GQL TRAIL semantics
# are recent in Neo4j 5 and our implementation may differ.  Captured
# here so a divergence is *visible*, not silent.
MATCH p = (a:Person)-[*1..3]-(b:Person) RETURN length(p) AS hops LIMIT 5

# ---- Aggregation ----
MATCH (n:Person) RETURN count(n) AS cnt
MATCH (n:Person) RETURN avg(n.age) AS avg_age
MATCH (n:Person) RETURN collect(n.name) AS names

# ---- NULL handling (edge case, common divergence source) ----
RETURN null IS NULL AS yes
RETURN 1 + null AS one_plus_null
RETURN coalesce(null, 'fallback') AS r
