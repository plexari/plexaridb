---
title: Cypher Functions
description: Scalar, string, numeric, list, temporal, spatial, and vector functions available in PlexariDB Cypher, plus the APOC compatibility surface.
---

Every function below is exercised by the regression suite, and every example runs on each test run of the docs with its result checked. Function names are case-insensitive (`toUpper` ≡ `toupper`). The examples run on the sample graph from [Querying](/cypher/querying/#sample-data).
<!-- examples: after cypher/querying.md -->

Run `SHOW FUNCTIONS` from Cypher to get the live catalog with signatures. For graph algorithms (PageRank, Leiden, centrality — %%code.algorithmsApprox%% algorithms) see the [core reference](/reference/core/); those are procedures invoked via `CALL pdb.* YIELD`, not expression functions.

## Scalar and graph functions

| Function | Returns |
|---|---|
| `id(n)` | Internal 64-bit ID of a node or relationship. A node's id is unique, not dense or ordered: each session draws node ids from a block of its own, so ids from different sessions interleave, and the rest of a block a session did not use is left as a gap. To sort by creation, store a property such as a timestamp. |
| `elementId(n)` | Same ID as a string (Neo4j 5 compat) |
| `labels(n)` | Label list of a node |
| `label(n)` | Primary (first) label — PlexariDB extension |
| `type(r)` | Relationship type string |
| `properties(x)` | All properties as a map |
| `keys(x)` / `values(x)` | Keys / values of a map or node |
| `startNode(r)` / `endNode(r)` | Endpoint nodes of a relationship |
| `nodes(p)` / `relationships(p)` | Elements of a named path |
| `length(p)` | Relationship count of a path |
| `coalesce(a, b, ...)` | First non-null argument |
| `nullIf(a, b)` | `null` if `a = b`, else `a` |
| `randomUUID()` | UUID v4 string |
| `timestamp()` | Current epoch milliseconds |
| `valueType(x)` | Type name with nullability, as in Neo4j 5 (`STRING NOT NULL`, `INTEGER NOT NULL`, `FLOAT NOT NULL`, `LIST`, `MAP`, ...) |
| `isEmpty(x)` | True for empty list/map/string |
| `isNaN(x)` | NaN test |

```cypher
MATCH (p:Person {name: "Alice"})-[r:KNOWS]->(f {name: "Bob"})
RETURN labels(p) AS labels, type(r) AS rel, startNode(r).name AS src
// {"labels": ["Person"], "rel": "KNOWS", "src": "Alice"}

RETURN coalesce(null, null, "fallback") AS val, valueType(1.5) AS t, isEmpty([]) AS empty
// {"val": "fallback", "t": "FLOAT NOT NULL", "empty": true}
```

### Type conversion

`toInteger`, `toFloat` and `toBoolean` return `null` for a string that does not convert (`toInteger` raises for one that names an integer outside 64 bits). They and `toString` raise a type error for a type they do not take, such as a list; the `...OrNull` variants (`toIntegerOrNull`, `toFloatOrNull`, `toBooleanOrNull`, `toStringOrNull`) return `null` instead. List-wise variants `toIntegerList`, `toFloatList`, `toBooleanList`, `toStringList` convert each element as the `...OrNull` variant does, so an element that does not convert is `null` and the result has the length of the list. Temporal values and points are maps inside PlexariDB, so `toString`, `toStringOrNull` and `toStringList` take a map with a field named `year`, `years`, `days` or `hour`, or with numbers in both `x` and `y` or both `longitude` and `latitude` (and in `z` or `height`, if present), for one of them and return text where Neo4j refuses the map.

`toString` writes a float as Neo4j does, except that `-0.0` loses its sign (`0.0`): positional from 0.001 up to (not including) 10,000,000 (`123456.7`, `1.0`), otherwise with an exponent (`1.0E20`, `1.5E-7`, `1.0E7`). String concatenation (`'x' + 1e20`) writes it the same way; an integer keeps its digits. `toString` writes a point as Neo4j does, with coordinates named `x`, `y` and `z` in every reference system: `point({x: 13.4, y: 52.5, crs: 'wgs-84'})`. Used in a query, that text makes the same point.

```cypher
RETURN toInteger("42") AS i, toFloat("2.5") AS f, toBoolean("true") AS b, toIntegerOrNull("abc") AS bad
// {"i": 42, "f": 2.5, "b": true, "bad": null}
```

## String functions

`toUpper`/`upper`, `toLower`/`lower`, `trim`, `ltrim`, `rtrim`, `btrim`, `split`, `substring`, `replace`, `left`, `right`, `reverse`, `size`, `toString`, `normalize` (Unicode), `char`.

```cypher
RETURN toUpper("plexari") AS up, replace("graph db", "db", "engine") AS repl, trim("  x  ") AS t
// {"up": "PLEXARI", "repl": "graph engine", "t": "x"}

RETURN split("a,b,c", ",") AS parts, substring("PlexariDB", 0, 7) AS sub,
       left("Cypher", 2) AS l, right("Cypher", 2) AS r, reverse("abc") AS rev
// {"parts": ["a", "b", "c"], "sub": "Plexari", "l": "Cy", "r": "er", "rev": "cba"}

RETURN size("héllo") AS chars
// {"chars": 5}
```

`substring` is 0-indexed, as in Neo4j. `size()`, `length()`, and `characterLength()` all count characters, not bytes, on multibyte input.

### Full-text and fuzzy search

| Function | Kind | Needs |
|---|---|---|
| `textSearch(text, query, config?)` | Boolean match | PostgreSQL FTS |
| `textSearchScore(text, query, config?)` | Rank | PostgreSQL FTS |
| `fuzzyMatch(text, pattern, threshold?)`, `fuzzyScore(text, pattern)` | Fuzzy matching | The `pg_trgm` extension; they error if it's absent |

These power [hybrid search](/hybrid/hybrid-search/) together with the vector functions below.

## Numeric and trigonometric functions

`abs`, `ceil`/`ceiling`, `floor`, `round(n, precision?)`, `sqrt`, `sign`, `exp`, `log` (natural), `ln`, `log10`, `pow`/`power` (also the `^` operator), `rand`, `pi`, `e`, `degrees`, `radians`, `haversin`, and the trig family `sin`, `cos`, `tan`, `cot`, `asin`, `acos`, `atan`, `atan2`, plus hyperbolic `sinh`, `cosh`, `tanh`, `coth`.

```cypher
RETURN abs(-3) AS a, round(2.5) AS r, sqrt(16) AS sq, 2 ^ 10 AS pw
// {"a": 3, "r": 3.0, "sq": 4.0, "pw": 1024.0}

RETURN pi() AS pi, log(e()) AS ln_e, log10(1000) AS lg
// {"pi": 3.141592653589793, "ln_e": 1.0, "lg": 3.0}
```

Integers are 64-bit and their arithmetic is exact: `+`, `-`, `*`, `/` (truncating toward
zero), `%` (the dividend's sign), unary `-`, `abs` and `sum` keep every digit past 2^53. A
result outside 64 bits raises an error, which a Bolt driver sees as
`Neo.ClientError.Statement.ArithmeticError`; so does an integer divided by zero. An operation
with a float operand is float arithmetic, following IEEE 754 as Neo4j does: a float divided by
zero is `Infinity` or `-Infinity` by the dividend's sign, `0.0 / 0.0` and a float remainder by
zero are `NaN`, and a float overflow (`1e308 * 10`) is `Infinity`. `toFloat` reads `'NaN'`,
`'Infinity'` and `'-Infinity'` as those values; `'inf'`, `'nan'` and `'infinity'` are no number,
as in Neo4j. These values compare, sort (the infinities past every finite number, `NaN` equal to
nothing) and print as floats, and reach a Bolt driver as floats. `pdb_cypher`'s JSONB shows them
as PostgreSQL's numeric words, which is not strict JSON; read one with `(r->>'x')::float8`. A
property cannot hold one (an error names the property): the properties are JSONB, whose text,
the form `pg_dump` writes, has no such value. (Tests: `plexaridb_cypher_functions`,
`test_nan_and_the_infinities_are_floats` in `drivers/python/tests/test_driver.py`.) `toInteger` reads an integer string exactly and
truncates a float toward zero. A float outside 64 bits gives the nearest 64-bit bound and NaN
gives 0, as in Neo4j, in `toInteger`, `toIntegerOrNull` and `toIntegerList` alike. A string
naming a number outside 64 bits (`'99999999999999999999'`, `'1e19'`) raises the same error
(`toIntegerOrNull` gives null), and a string that is not a number gives null. (Tests:
`plexaridb_cypher_crash_safety`, `drivers/python/tests/test_driver.py`.)

## List functions

| Function | Result |
|---|---|
| `size(list)` | Element count |
| `head(list)` / `last(list)` | First / last element |
| `tail(list)` | All but the first |
| `range(start, end, step?)` | Inclusive integer range |
| `reverse(list)` | Reversed copy |
| `enumerate(list)` | `[index, value]` pairs — PlexariDB extension |

```cypher
RETURN head([1,2,3]) AS h, tail([1,2,3]) AS t, range(1, 9, 2) AS odds
// {"h": 1, "t": [2, 3], "odds": [1, 3, 5, 7, 9]}

RETURN enumerate(["a", "b"]) AS pairs
// {"pairs": [[0, "a"], [1, "b"]]}
```

List *expressions* — comprehensions, `reduce`, and the predicates `any`/`all`/`none`/`single` — are language constructs rather than functions, and all work:

```cypher
RETURN [x IN range(1, 5) WHERE x % 2 = 0 | x * 10] AS evens_x10
// {"evens_x10": [20, 40]}

RETURN reduce(total = 0, x IN [1, 2, 3, 4] | total + x) AS sum
// {"sum": 10}

RETURN any(x IN [1, 2, 3] WHERE x > 2) AS some, single(x IN [1, 2, 3] WHERE x = 2) AS one
// {"some": true, "one": true}
```

## Aggregation functions

`count(expr)` / `count(*)`, `sum`, `avg`, `min`, `max`, `collect` — all support `DISTINCT`. Grouping is implicit by the non-aggregated return expressions; see [Querying](/cypher/querying/#aggregation).

## Temporal functions

Constructors accept ISO strings, component maps, or no argument (current time):

```cypher
RETURN date("2026-06-10") AS d
// {"d": {"day": 10, "year": 2026, "month": 6}}

WITH datetime({year: 2026, month: 6, day: 10, hour: 14, minute: 30}) AS dt
RETURN dt.year AS y, dt.hour AS h
// {"y": 2026, "h": 14}
```

| Function | Notes |
|---|---|
| `date`, `datetime`, `localdatetime`, `time`, `localtime` | Constructors; each also has `.transaction`, `.statement`, `.realtime` clock variants and `.truncate(unit, value)` |
| `duration(map_or_string)` | e.g. `duration({days: 5, hours: 3})` or `duration("1 year 2 months")` |
| `duration.between(a, b)` | Difference as a duration; also `duration.inDays`, `duration.inMonths`, `duration.inSeconds` |
| `datetime.fromepoch(s)`, `datetime.fromepochmillis(ms)` | Epoch conversion |
| `timestamp()` | Epoch milliseconds as an integer |
| `toDate`, `toDatetime`, `toDuration` | Conversions |

Temporal arithmetic works with `+` and `-`:

```cypher
RETURN date("2026-06-10") + duration({days: 30}) AS due
// {"due": {"day": 10, "year": 2026, "month": 7}}

WITH duration.between(date("2026-01-01"), date("2026-06-10")) AS d
RETURN d.months AS months, d.days AS days
// {"months": 5, "days": 9}

RETURN datetime.truncate("month", datetime("2026-06-10T14:30:00Z")) AS month_start
// {"month_start": {"day": 1, "hour": 0, "year": 2026, "month": 6, "minute": 0, "second": 0, "timezone": "Z"}}
```

Component access (`d.year`, `dt.hour`, `dur.days`, ...) works on all temporal values.

:::note[Divergence from Neo4j]
Over SQL, temporal values serialize as JSONB component maps, not ISO-8601 strings. Use `toString()` for string output, or read components directly.
:::

## Spatial functions

`point({x, y})` (Cartesian, SRID 7203) and `point({latitude, longitude})` (WGS-84, SRID 4326), each with a third coordinate as `z` or, for WGS-84, `height`. `crs` (`'cartesian'`, `'cartesian-3d'`, `'wgs-84'`, `'wgs-84-3d'`) or `srid` names the system instead: `point({x: 13.4, y: 52.5, crs: 'wgs-84'})` is the point at longitude 13.4 and latitude 52.5. A system that is unknown or does not fit the coordinates is an error, as are `crs` and `srid` together. A null coordinate, `crs` or `srid` gives a null point, and a coordinate that is not a number is an error. A longitude past 180 or -180 is taken around the globe (200 is -160), and a latitude past 90 or -90 is an error.

The functions on points are `point.distance`, `distance`, `point.withinBBox`, `point.withinDistance`, plus GeoJSON conversion (`toGeoJSON`, `fromGeoJSON`) and geometry helpers (`geo.area`, `geo.centroid`, `geo.contains`, `geo.intersects`, `geo.perimeter`, `bearing`). `point.distance` between WGS-84 points is in meters, on a sphere of radius 6,371,000 m (Neo4j's is 6,378,140 m, so its distances are about 0.1% longer). `point.distance` (also written `distance`), `point.withinDistance` and `point.withinBBox` take the third coordinate into account, and give null for points of different systems, two and three dimensions included.

The `geo.*` functions take a polygon as a list of points or as a GeoJSON `Polygon` or `MultiPolygon`. They take its corners as they are written, and refuse one with a null or non-numeric coordinate. For a polygon that crosses the 180th meridian, give its corners as maps, `{longitude: 190, latitude: 0}`, or as GeoJSON: both keep a longitude past 180, which `point()` takes around the globe. `geo.contains` finds a point in such a polygon by either longitude, 185 or -175. `geo.centroid` and `fromGeoJSON` make the point that `point()` does, with a longitude from -180 to 180, and refuse a latitude past a pole. A height or `z` is the third number of a GeoJSON position, both ways. The `geo.*` functions do not use heights, and the point `geo.centroid` gives has none. `geo.area` is 0 for a polygon of fewer than three points.

```cypher
RETURN point.distance(point({x: 0.0, y: 0.0}), point({x: 3.0, y: 4.0})) AS dist
// {"dist": 5.0}
```

## Vector functions

Vector math on lists of numbers, no pgvector required:

```cypher
RETURN cosineSimilarity([1.0, 0.0], [0.0, 1.0]) AS cos,
       dotProduct([1.0, 2.0], [3.0, 4.0]) AS dot,
       euclideanDistance([0.0, 0.0], [3.0, 4.0]) AS dist,
       l2Norm([3.0, 4.0]) AS norm
// {"cos": 0.0, "dot": 11.0, "dist": 5.0, "norm": 5.0}
```

The arguments must be lists: a null gives null, and anything else, such as a string, raises a `TypeError` naming the function (`plexaridb_mapped_graph`). A pgvector `vector` or `halfvec` column of a [registered table](/concepts/mapped-graph/) reads as a list, in topology mode and in a copy.

For nearest-neighbour search over stored embeddings, use `CALL pdb.vector_search_cypher(...) YIELD` or the functions in [Vector search](/hybrid/vector-search/).

## APOC compatibility surface

A subset of Neo4j's APOC library is built in. APOC functions are callable **inline as expressions**, no `CALL` needed. A sample by namespace; [APOC procedures](/tutorials/apoc-procedures/) covers the set, and `SHOW FUNCTIONS` and `SHOW PROCEDURES` list every one this install has:

| Namespace | Functions |
|---|---|
| `apoc.coll` | `avg`, `contains`, `distinct`, `flatten`, `indexOf`, `insert`, `intersection`, `max`, `min`, `remove`, `reverse`, `sort`, `subtract`, `sum`, `toSet`, `union`, `zip` |
| `apoc.text` | `capitalize`, `distance` (Levenshtein), `indexOf`, `join`, `lpad`, `rpad`, `regexGroups`, `repeat`, `replace` |
| `apoc.map` | `merge`, `fromPairs`, `values` |
| `apoc.convert` | `toJson`, `fromJson`, `fromJsonMap`, `fromJsonList` |
| `apoc.create` | `uuid` |

The `apoc.` prefix is optional for the `coll` namespace (`coll.union(...)` works too).

The collection functions compare elements as Cypher's `=` does, whether called from
Cypher or as their SQL functions (`apoc_coll_contains(...)`):

- `1` and `1.0` are one value at any depth of a list or map; `"1"` and `1` are two.
- A membership test (`contains`, `containsAll`, `indexOf`, `occurrences`, `split`)
  never matches a null element, and answers null for a null value.
- A set operation (`toSet`, `union`, `intersection`, `subtract`, `disjunction`,
  `removeAll`, `duplicates`, `frequencies`, `isEqualCollection`) keeps the first of
  each value, and counts null as one value.

Pinned in the `plexaridb_apoc` regression test.

```cypher
RETURN apoc.coll.union([1, 2], [2, 3]) AS u, apoc.coll.flatten([[1, 2], [3]]) AS flat
// {"u": [1, 2, 3], "flat": [1, 2, 3]}

RETURN apoc.text.join(["a", "b", "c"], "-") AS joined, apoc.text.lpad("7", 3, "0") AS padded
// {"joined": "a-b-c", "padded": "007"}

RETURN apoc.map.merge({a: 1}, {b: 2}) AS merged, apoc.text.distance("kitten", "sitting") AS lev
// {"merged": {"a": 1, "b": 2}, "lev": 3}
```

They also work via `CALL ... YIELD value` when you want procedure form:

```cypher
CALL apoc.coll.zip([1, 2], ["a", "b"]) YIELD value RETURN value
// {"value": [[1, "a"], [2, "b"]]}
```

Additional APOC-style *procedures* are exposed as SQL functions (`apoc_path_expand`, `apoc_path_expandConfig`, `apoc_path_subgraphNodes`, `apoc_do_when`, `apoc_do_case`, `apoc_periodic_iterate`, `apoc_date_format`, `apoc_date_parse`, `apoc_math_round`, `apoc_meta_type`, ...) and are callable from Cypher with `CALL apoc.path.expand(...) YIELD ...` or directly from SQL. `apoc.load.*` and `apoc.trigger.*` are **not implemented**, nor is much of the long tail of the real APOC library: check `SHOW PROCEDURES` for what you use. For loading data, use `LOAD CSV` or SQL `COPY`.

One behavioral note: `apoc.text.capitalize` uppercases only the first character of the string (matching real APOC), e.g. `"plexari db"` → `"Plexari db"`.

## Calling SQL and procedures from Cypher

Any of the %%code.publicFunctions%% public `pdb_*` SQL functions can be invoked with `CALL`, using dot-for-underscore naming:

```cypher
CALL pdb.degree_centrality("both", 3) YIELD node_id, degree_score
RETURN node_id, degree_score
```

Introspection stubs `db.labels()`, `db.relationshipTypes()`, `db.propertyKeys()`, `db.info()`, `dbms.components()` exist for driver and tooling compatibility.

## Next steps

- [Querying](/cypher/querying/) — where these functions get used
- [Cypher overview](/cypher/overview/) — support matrix and calling conventions
- [Core function reference](/reference/core/) — the full SQL-level API surface
