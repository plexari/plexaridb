#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Load LDBC SNB dataset into Neo4j via `neo4j-admin database import full`.
# Mirrors bench/load_ldbc.sh on the PG side — same node/edge types so a
# head-to-head comparison sees identical graphs on both engines.
#
# Usage: ./bench/load_ldbc_neo4j.sh [sf1|sf10|sf30|sf100]
#
# How this works:
#   1. LDBC ships CSVs with `|` separator and pipe-separated headers like
#      `id|firstName|lastName|...`. neo4j-admin wants header rows like
#      `id:ID(Person)|firstName|...|:LABEL`.
#   2. The data files are too large to rewrite. Instead the loader
#      builds a tiny header-only file per source CSV and passes both to
#      --nodes/--relationships=HEADER,DATA. neo4j-admin reads them in order.
#   3. ID spaces (`:ID(Person)`, `:ID(Comment)`, ...) keep IDs scoped per
#      label, so the per-type 10^14 offset that load_ldbc.sh uses on the
#      PG side is not needed. Cypher `MATCH (p:Person {id: 933})` resolves
#      against the per-label space either way.

set -e

SF="${1:-sf10}"
CONTAINER="${NEO4J_CONTAINER:-benchmark-neo4j}"
DATABASE="${NEO4J_DATABASE:-neo4j}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/data/ldbc/${SF}/social_network-${SF}-CsvBasic-LongDateFormatter"
HOST_HEADERS="$ROOT/data/ldbc_neo4j_headers/${SF}"
CONTAINER_IMPORT="/var/lib/neo4j/import/ldbc_${SF}"

if [ ! -d "$SRC" ]; then
    echo "ERROR: dataset not found at $SRC"
    echo "       Run: ./bench/load_ldbc.sh $SF first to extract the archive"
    exit 1
fi

if ! docker ps --format '{{.Names}}' | grep -q "^${CONTAINER}$"; then
    echo "ERROR: container '$CONTAINER' is not running"
    echo "       Run: docker compose -f docker-compose.benchmark.yml up -d neo4j"
    exit 1
fi

mkdir -p "$HOST_HEADERS"

# ---------------------------------------------------------------------------
# Header generation. Each entry is `<header_path>:<data_path>:<label_or_type>`.
# Data files come straight from the LDBC dump; headers are tiny per-file
# files we write here. We tell neo4j-admin to read header,data as one input.
# ---------------------------------------------------------------------------

write_header() {
    local file="$1"; shift
    printf '%s\n' "$*" > "$file"
}

# Use the same delimiter LDBC uses (|), array-delim is comma (default for
# neo4j-admin), and we don't quote — LDBC data has none.

echo "=== Writing neo4j-admin header files for $SF ==="

# Nodes
write_header "$HOST_HEADERS/h_person.csv"        'id:ID(Person)|firstName|lastName|gender|birthday|creationDate:long|locationIP|browserUsed'
write_header "$HOST_HEADERS/h_post.csv"          'id:ID(Post)|imageFile|creationDate:long|locationIP|browserUsed|language|content|length:int'
write_header "$HOST_HEADERS/h_comment.csv"       'id:ID(Comment)|creationDate:long|locationIP|browserUsed|content|length:int'
write_header "$HOST_HEADERS/h_forum.csv"         'id:ID(Forum)|title|creationDate:long'
write_header "$HOST_HEADERS/h_place.csv"         'id:ID(Place)|name|url|type'
write_header "$HOST_HEADERS/h_organisation.csv"  'id:ID(Organisation)|type|name|url'
write_header "$HOST_HEADERS/h_tag.csv"           'id:ID(Tag)|name|url'
write_header "$HOST_HEADERS/h_tagclass.csv"      'id:ID(TagClass)|name|url'

# Edges
write_header "$HOST_HEADERS/h_knows.csv"           ':START_ID(Person)|:END_ID(Person)|creationDate:long'
write_header "$HOST_HEADERS/h_likes_post.csv"      ':START_ID(Person)|:END_ID(Post)|creationDate:long'
write_header "$HOST_HEADERS/h_likes_comment.csv"   ':START_ID(Person)|:END_ID(Comment)|creationDate:long'
write_header "$HOST_HEADERS/h_replyOf_comment.csv" ':START_ID(Comment)|:END_ID(Comment)'
write_header "$HOST_HEADERS/h_replyOf_post.csv"    ':START_ID(Comment)|:END_ID(Post)'
write_header "$HOST_HEADERS/h_post_creator.csv"    ':START_ID(Post)|:END_ID(Person)'
write_header "$HOST_HEADERS/h_comment_creator.csv" ':START_ID(Comment)|:END_ID(Person)'
write_header "$HOST_HEADERS/h_forum_member.csv"    ':START_ID(Forum)|:END_ID(Person)|joinDate:long'
write_header "$HOST_HEADERS/h_forum_container.csv" ':START_ID(Forum)|:END_ID(Post)'
write_header "$HOST_HEADERS/h_forum_moderator.csv" ':START_ID(Forum)|:END_ID(Person)'
write_header "$HOST_HEADERS/h_person_locin.csv"    ':START_ID(Person)|:END_ID(Place)'
write_header "$HOST_HEADERS/h_post_locin.csv"      ':START_ID(Post)|:END_ID(Place)'
write_header "$HOST_HEADERS/h_comment_locin.csv"   ':START_ID(Comment)|:END_ID(Place)'
write_header "$HOST_HEADERS/h_person_interest.csv" ':START_ID(Person)|:END_ID(Tag)'
write_header "$HOST_HEADERS/h_post_tag.csv"        ':START_ID(Post)|:END_ID(Tag)'
write_header "$HOST_HEADERS/h_comment_tag.csv"     ':START_ID(Comment)|:END_ID(Tag)'
write_header "$HOST_HEADERS/h_person_works.csv"    ':START_ID(Person)|:END_ID(Organisation)|workFrom:int'
write_header "$HOST_HEADERS/h_person_studies.csv"  ':START_ID(Person)|:END_ID(Organisation)|classYear:int'
write_header "$HOST_HEADERS/h_org_locin.csv"       ':START_ID(Organisation)|:END_ID(Place)'
write_header "$HOST_HEADERS/h_place_part.csv"      ':START_ID(Place)|:END_ID(Place)'
write_header "$HOST_HEADERS/h_tag_type.csv"        ':START_ID(Tag)|:END_ID(TagClass)'
write_header "$HOST_HEADERS/h_tagclass_sub.csv"    ':START_ID(TagClass)|:END_ID(TagClass)'

# ---------------------------------------------------------------------------
# Stage files into the container's import dir
# ---------------------------------------------------------------------------

echo "=== Staging files inside $CONTAINER ==="
docker exec --user root "$CONTAINER" rm -rf "$CONTAINER_IMPORT"
docker exec --user root "$CONTAINER" mkdir -p "$CONTAINER_IMPORT/headers" "$CONTAINER_IMPORT/data"
# Copy headers (tiny)
docker cp "$HOST_HEADERS/." "$CONTAINER:$CONTAINER_IMPORT/headers/"
# Copy data — large but only once per scale factor
docker cp "$SRC/dynamic/." "$CONTAINER:$CONTAINER_IMPORT/data/"
docker cp "$SRC/static/." "$CONTAINER:$CONTAINER_IMPORT/data/"

# neo4j-admin's --nodes=HEADER,DATA expects DATA files to contain ONLY rows
# (no header row). LDBC dumps have a header row at the top of every CSV, so
# strip it. Doing this in-container with `tail -n +2` lets neo4j-admin
# stream-read the result without us needing to materialize new copies on the
# host. Overwriting in place since we already copied — re-copying on the
# next run is the cost of a clean re-load.
echo "Stripping LDBC header rows from data files (in-container, ~10GB)..."
docker exec --user root "$CONTAINER" bash -c "
    set -e
    for f in $CONTAINER_IMPORT/data/*.csv; do
        tail -n +2 \"\$f\" > \"\$f.tmp\" && mv \"\$f.tmp\" \"\$f\"
    done
"
docker exec --user root "$CONTAINER" chown -R neo4j:neo4j "$CONTAINER_IMPORT"

# ---------------------------------------------------------------------------
# Stop Neo4j (admin import requires database offline) and run the import
#
# Neo4j is the container's main process, so `neo4j stop` inside it ends the
# container, and a restart policy brings it back with the database online,
# which the import refuses.  The container is stopped instead, and the import
# runs in a temporary container of the same image on the same volumes.
# ---------------------------------------------------------------------------

IMAGE=$(docker inspect --format '{{.Config.Image}}' "$CONTAINER")
echo "=== Stopping Neo4j for offline import ==="
docker stop --time 120 "$CONTAINER" > /dev/null
# Whatever happens next, do not leave the container stopped.
trap 'docker start "$CONTAINER" > /dev/null' EXIT

echo "=== Running neo4j-admin database import full ==="
START_TIME=$(date +%s)

H="$CONTAINER_IMPORT/headers"
D="$CONTAINER_IMPORT/data"

# The database name comes first: after --nodes or --relationships it would be
# read as one more input file.
docker run --rm --volumes-from "$CONTAINER" "$IMAGE" \
    neo4j-admin database import full "$DATABASE" \
    --overwrite-destination \
    --id-type=integer \
    --delimiter='|' \
    --array-delimiter=';' \
    --skip-bad-relationships=true \
    --skip-duplicate-nodes=true \
    --nodes="Person=$H/h_person.csv,$D/person_0_0.csv" \
    --nodes="Post=$H/h_post.csv,$D/post_0_0.csv" \
    --nodes="Comment=$H/h_comment.csv,$D/comment_0_0.csv" \
    --nodes="Forum=$H/h_forum.csv,$D/forum_0_0.csv" \
    --nodes="Place=$H/h_place.csv,$D/place_0_0.csv" \
    --nodes="Organisation=$H/h_organisation.csv,$D/organisation_0_0.csv" \
    --nodes="Tag=$H/h_tag.csv,$D/tag_0_0.csv" \
    --nodes="TagClass=$H/h_tagclass.csv,$D/tagclass_0_0.csv" \
    --relationships="KNOWS=$H/h_knows.csv,$D/person_knows_person_0_0.csv" \
    --relationships="LIKES=$H/h_likes_post.csv,$D/person_likes_post_0_0.csv" \
    --relationships="LIKES=$H/h_likes_comment.csv,$D/person_likes_comment_0_0.csv" \
    --relationships="REPLY_OF=$H/h_replyOf_comment.csv,$D/comment_replyOf_comment_0_0.csv" \
    --relationships="REPLY_OF=$H/h_replyOf_post.csv,$D/comment_replyOf_post_0_0.csv" \
    --relationships="HAS_CREATOR=$H/h_post_creator.csv,$D/post_hasCreator_person_0_0.csv" \
    --relationships="HAS_CREATOR=$H/h_comment_creator.csv,$D/comment_hasCreator_person_0_0.csv" \
    --relationships="HAS_MEMBER=$H/h_forum_member.csv,$D/forum_hasMember_person_0_0.csv" \
    --relationships="CONTAINER_OF=$H/h_forum_container.csv,$D/forum_containerOf_post_0_0.csv" \
    --relationships="HAS_MODERATOR=$H/h_forum_moderator.csv,$D/forum_hasModerator_person_0_0.csv" \
    --relationships="IS_LOCATED_IN=$H/h_person_locin.csv,$D/person_isLocatedIn_place_0_0.csv" \
    --relationships="IS_LOCATED_IN=$H/h_post_locin.csv,$D/post_isLocatedIn_place_0_0.csv" \
    --relationships="IS_LOCATED_IN=$H/h_comment_locin.csv,$D/comment_isLocatedIn_place_0_0.csv" \
    --relationships="HAS_INTEREST=$H/h_person_interest.csv,$D/person_hasInterest_tag_0_0.csv" \
    --relationships="HAS_TAG=$H/h_post_tag.csv,$D/post_hasTag_tag_0_0.csv" \
    --relationships="HAS_TAG=$H/h_comment_tag.csv,$D/comment_hasTag_tag_0_0.csv" \
    --relationships="WORKS_AT=$H/h_person_works.csv,$D/person_workAt_organisation_0_0.csv" \
    --relationships="STUDY_AT=$H/h_person_studies.csv,$D/person_studyAt_organisation_0_0.csv" \
    --relationships="IS_LOCATED_IN=$H/h_org_locin.csv,$D/organisation_isLocatedIn_place_0_0.csv" \
    --relationships="IS_PART_OF=$H/h_place_part.csv,$D/place_isPartOf_place_0_0.csv" \
    --relationships="HAS_TYPE=$H/h_tag_type.csv,$D/tag_hasType_tagclass_0_0.csv" \
    --relationships="IS_SUBCLASS_OF=$H/h_tagclass_sub.csv,$D/tagclass_isSubclassOf_tagclass_0_0.csv"

END_TIME=$(date +%s)
ELAPSED=$((END_TIME - START_TIME))
echo ""
echo "=== Import done in ${ELAPSED}s, starting Neo4j ==="

trap - EXIT
docker start "$CONTAINER" > /dev/null

# Wait for Bolt to accept connections
for i in $(seq 1 60); do
    if docker exec "$CONTAINER" cypher-shell -u neo4j -p benchmark 'RETURN 1' >/dev/null 2>&1; then
        break
    fi
    sleep 2
done
echo "Neo4j ready"

# Recreate the indexes the bench's interactive queries depend on. Without
# person_id, every `MATCH (p:Person {id: 933})` is a label-scan over every
# Person node and the bench doesn't measure planner work fairly.
# IF NOT EXISTS so re-running the loader is idempotent.
echo "=== Creating indexes ==="
docker exec "$CONTAINER" cypher-shell -u neo4j -p benchmark \
    "CREATE INDEX person_id IF NOT EXISTS FOR (p:Person) ON (p.id);" 2>&1 | tail -1
docker exec "$CONTAINER" cypher-shell -u neo4j -p benchmark \
    "CREATE INDEX person_first IF NOT EXISTS FOR (p:Person) ON (p.firstName);" 2>&1 | tail -1
# The short reads anchor on a message id (IS4 to IS7): without these an
# anchor is a label scan over every Comment, which measures nothing but
# the absence of an index.  The reference LDBC schema declares both.
docker exec "$CONTAINER" cypher-shell -u neo4j -p benchmark \
    "CREATE INDEX post_id IF NOT EXISTS FOR (p:Post) ON (p.id);" 2>&1 | tail -1
docker exec "$CONTAINER" cypher-shell -u neo4j -p benchmark \
    "CREATE INDEX comment_id IF NOT EXISTS FOR (c:Comment) ON (c.id);" 2>&1 | tail -1
docker exec "$CONTAINER" cypher-shell -u neo4j -p benchmark \
    "CREATE INDEX tag_id IF NOT EXISTS FOR (t:Tag) ON (t.id);" 2>&1 | tail -1
docker exec "$CONTAINER" cypher-shell -u neo4j -p benchmark \
    "CREATE INDEX tagclass_id IF NOT EXISTS FOR (t:TagClass) ON (t.id);" 2>&1 | tail -1
docker exec "$CONTAINER" cypher-shell -u neo4j -p benchmark \
    "CALL db.awaitIndexes()" 2>&1 | tail -1

# GDS projection of the Person+KNOWS subgraph. The bench's PageRank /
# community_detection / triangle_count queries call gds.*.stream('ldbcGraph')
# — without this projection they error out at runtime.
echo "=== Creating GDS projection 'ldbcGraph' (Person + KNOWS, undirected) ==="
docker exec "$CONTAINER" cypher-shell -u neo4j -p benchmark \
    "CALL gds.graph.drop('ldbcGraph', false) YIELD graphName RETURN graphName" 2>&1 | tail -1
docker exec "$CONTAINER" cypher-shell -u neo4j -p benchmark \
    "CALL gds.graph.project('ldbcGraph', 'Person', {KNOWS: {orientation: 'UNDIRECTED'}}) YIELD nodeCount, relationshipCount" 2>&1 | tail -3

echo ""
echo "=== Counts ==="
docker exec "$CONTAINER" cypher-shell -u neo4j -p benchmark \
    "MATCH (n) RETURN labels(n)[0] AS label, count(n) AS n ORDER BY n DESC" 2>/dev/null
echo ""
docker exec "$CONTAINER" cypher-shell -u neo4j -p benchmark \
    "MATCH ()-[r]->() RETURN type(r) AS type, count(r) AS n ORDER BY n DESC" 2>/dev/null
