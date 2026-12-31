#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Load LDBC SNB dataset into PlexariDB
# Usage: ./bench/load_ldbc.sh [sf1|sf10|sf30|sf100]
#
# ID namespacing (avoids collisions between entity types):
#   Person:   raw LDBC ID                 (0 — 10^14)
#   Post:     LDBC ID + 1×10^14   (100000000000000+)
#   Comment:  LDBC ID + 2×10^14   (200000000000000+)
#   Forum:    LDBC ID + 3×10^14   (300000000000000+)
#   Place:    LDBC ID + 4×10^14   (400000000000000+)
#   Org:      LDBC ID + 5×10^14   (500000000000000+)
#   Tag:      LDBC ID + 6×10^14   (600000000000000+)
#   TagClass: LDBC ID + 7×10^14   (700000000000000+)

#
# The default load builds the graph store from ordinary tables, and no WAL
# record carries the store it builds: a standby, or a restore of a base backup
# taken before the load finished, ends without the graph.  Take a new base
# backup once a load has finished.

set -e

SF="${1:-sf1}"
CONTAINER="${PDB_CONTAINER:-plexaridb-dev}"
DB="${PDB_DATABASE:-plexaridb}"
# LDBC_DATA_ROOT: where the datasets live (default data/ldbc; point it at
# a fast disk on a benchmark host).
DATA_ROOT="${LDBC_DATA_ROOT:-data/ldbc}"
BASE="$DATA_ROOT/${SF}/social_network-${SF}-CsvBasic-LongDateFormatter"
# LDBC_SUBSET=hybrid loads what the hybrid benchmark reads and nothing
# else: every Person and KNOWS edge, the first MESSAGE_LIMIT Posts and
# Comments of their files WITH their content, and the HAS_CREATOR edges
# of those messages.  The rest of the graph is absent, so this is a
# database for bench/run_hybrid.sh, not for the LDBC interactive set.
SUBSET="${LDBC_SUBSET:-}"
MESSAGE_LIMIT="${MESSAGE_LIMIT:-5000000}"
if [ "$SUBSET" = "hybrid" ]; then
    LOAD_CONTENT=1
    SUBSET_IDS_DIR=$(mktemp -d "${TMPDIR:-/tmp}/ldbc_subset_XXXXXX")
fi

# Check if extracted
if [ ! -d "$BASE" ]; then
    ARCHIVE="$DATA_ROOT/${SF}.tar.zst"
    if [ -f "$ARCHIVE" ]; then
        echo "Extracting $ARCHIVE..."
        mkdir -p "$DATA_ROOT/${SF}"
        ( cd "$DATA_ROOT/${SF}" && tar --use-compress-program=unzstd -xf "../${SF}.tar.zst" )
    else
        echo "ERROR: Dataset not found. Download from https://ldbcouncil.org/benchmarks/snb/datasets/"
        exit 1
    fi
fi


# Tables live in the plexaridb schema; bench SQL uses bare `pdb_nodes` etc.
# Pass search_path via PGOPTIONS so every psql invocation below resolves
# without each command having to prefix `SET search_path = ...; `.
PSQL="docker exec -i -e PGOPTIONS=-csearch_path=plexaridb,public,pg_catalog $CONTAINER psql -U postgres -d $DB"

# Namespace offsets (10^14 per type)
P_OFF=0                    # Person: raw ID
POST_OFF=100000000000000   # Post
COMM_OFF=200000000000000   # Comment
FORUM_OFF=300000000000000  # Forum
PLACE_OFF=400000000000000  # Place
ORG_OFF=500000000000000    # Org
TAG_OFF=600000000000000    # Tag
TAGCLASS_OFF=700000000000000  # TagClass

echo "=== Loading LDBC SNB $SF ==="
START_TIME=$(date +%s)

# --- phase timing -----------------------------------------------------------
#
# A total alone ("Loaded in N s") says how long a load took and nothing about
# WHERE the time went, so no decision about a faster path can be grounded in
# it.  The per-phase split is that attribution: a storage or load-cost
# estimate made from reading the code rather than measuring a load is not
# evidence.
#
# PHASE_LOG is a TSV of phase<TAB>seconds, so a run can be attributed after the
# fact without re-reading the console output.
PHASE_LOG="${LDBC_PHASE_LOG:-/tmp/ldbc_load_phases_${SF}.tsv}"
: > "$PHASE_LOG"
_PHASE_NAME=""
_PHASE_START=0

phase_begin() {
    phase_end
    _PHASE_NAME="$1"
    _PHASE_START=$(date +%s)
}
phase_end() {
    [ -z "$_PHASE_NAME" ] && return 0
    printf '%s\t%s\n' "$_PHASE_NAME" "$(( $(date +%s) - _PHASE_START ))" >> "$PHASE_LOG"
    _PHASE_NAME=""
}
trap phase_end EXIT

# Clear and disable indexes
phase_begin prepare
echo "Preparing database..."
# TRUNCATE every table the load fills, so prior runs don't leak junction
# rows (pdb_node_graphs/pdb_edge_scope rebuilt at the end).  The load ends
# here when that is refused: the next step would turn tables that still hold
# a graph into ordinary ones.
# The triggers are enabled before the TRUNCATE: the store is emptied by
# pdb_nodes' truncate trigger, and a load that died after the DISABLE below
# left them off -- a TRUNCATE then gives the tables new files while the
# store keeps every row the previous load journaled, and the next COPY
# refuses the first edge id as a duplicate.
cat << 'SQL' | $PSQL -q -v ON_ERROR_STOP=1
ALTER TABLE pdb_edges_topology ENABLE TRIGGER ALL;
ALTER TABLE pdb_edge_payload ENABLE TRIGGER ALL;
ALTER TABLE pdb_nodes ENABLE TRIGGER ALL;
TRUNCATE pdb_edges_topology, pdb_edge_payload, pdb_nodes, pdb_node_graphs, pdb_edge_scope CASCADE;
SQL
{
  echo "ALTER TABLE pdb_edges_topology DISABLE TRIGGER ALL;"
  echo "ALTER TABLE pdb_edge_payload DISABLE TRIGGER ALL;"
  echo "ALTER TABLE pdb_nodes DISABLE TRIGGER ALL;"
  # Not in the manifest (strict prefixes of an old covering pair): the DROP
  # clears them from a volume that still carries them.
  echo "DROP INDEX IF EXISTS idx_pdb_edges_from;"
  echo "DROP INDEX IF EXISTS idx_pdb_edges_to;"
} | $PSQL -q 2>/dev/null

# --- a store-backed topology loads through heap tables --------------------
#
# An edge written through the graph access method is staged and probed
# for a duplicate id against the store's delta; once the delta
# (plexaridb.delta_capacity entries) overflows, the journal is the
# delta, and every transaction's first probe reads and sorts the whole
# journal, so each chunk costs more than the last and a full load at the
# largest scale factors would run for days.  The build at the end
# absorbs everything anyway, so the two edge tables load as heap tables
# and move back onto the access method through the
# same migrations that moved them the first time (scripts/migrate-*-tam.sh,
# see swap_back below), after the heap-sourced build.
# LDBC_HEAP_LOAD=0 keeps the access-method path (small scales, tests).
# The node table goes to heap as well: the build reads its nodes from
# the store when pdb_nodes is store-backed and refuses a heap topology
# beside it, so a heap-sourced build needs all three tables on heap
# (the layout the migrations were written for, in their order:
# topology, payload, nodes).
EDGES_ON_HEAP=0
TOPOLOGY_AM=$($PSQL -Atc "SELECT am.amname FROM pg_class c JOIN pg_am am ON am.oid = c.relam WHERE c.oid = 'pdb_edges_topology'::regclass")
if [ "$TOPOLOGY_AM" = "pdb_graph_am" ] && [ "${LDBC_HEAP_LOAD:-1}" != "0" ]; then
    echo "  edges and nodes load through heap tables (the access-method path is O(journal) per transaction)"
    cat << 'SQL' | $PSQL -q -v ON_ERROR_STOP=1
ALTER TABLE pdb_edges_topology SET ACCESS METHOD heap;
ALTER TABLE pdb_edge_payload SET ACCESS METHOD heap;
ALTER TABLE pdb_nodes SET ACCESS METHOD heap;
-- the migrations back expect the heap tables' primary keys as constraints
DROP INDEX IF EXISTS pdb_edge_payload_pkey;
ALTER TABLE pdb_edge_payload ADD CONSTRAINT pdb_edge_payload_pkey PRIMARY KEY (edge_id);
DROP INDEX IF EXISTS pdb_nodes_pkey;
ALTER TABLE pdb_nodes ADD CONSTRAINT pdb_nodes_pkey PRIMARY KEY (node_id);
SQL
    n_left=$($PSQL -Atc "SELECT (SELECT count(*) FROM pdb_edges_topology) + (SELECT count(*) FROM pdb_edge_payload) + (SELECT count(*) FROM pdb_nodes)")
    if [ "${n_left:-1}" != "0" ]; then
        echo "FATAL: the graph tables carried $n_left rows into the heap switch; expected none after the TRUNCATE" >&2
        exit 1
    fi
    EDGES_ON_HEAP=1
fi

# ============================================================================
# NODES
# ============================================================================

# jesc() — make an arbitrary LDBC text field safe to paste inside a JSON
# string literal that is itself being COPY'd in TEXT format.
#
# TWO escaping layers apply in sequence, and both consume backslashes:
#   COPY TEXT: backslash is the escape char; it halves every run of
#              backslashes before the value ever reaches the JSON parser.
#   JSON:      the surviving text must then be a legal string literal,
#              so \ and " each need their own backslash.
#
# So a literal `\` in the source must be emitted as FOUR backslashes:
#   file  \\\\  -> COPY yields  \\  -> JSON yields  \
# and a literal `"` must be emitted as `\\"`:
#   file  \\"   -> COPY yields  \"  -> JSON yields  "
# Emitting only two for a backslash is the subtle failure: COPY reduces
# it to `\`, and JSON then rejects the invalid escape (e.g. `\s`).
#
# Tabs/newlines are replaced rather than escaped — they are COPY's field
# and row terminators, and the FTS/embedding use has no need of them.
#
# Order is load-bearing: backslashes first, or we would re-escape the
# backslashes just inserted for the quotes.
#
# In awk's gsub, the replacement string itself processes `\\` as an
# escaped backslash, so each literal backslash needs two here — hence
# the 8-backslash and 5-backslash replacement literals below.
AWK_JESC='
function jesc(s) {
    gsub(/\\/, "\\\\\\\\\\\\\\\\", s)   # \ -> \\\\ in file -> \ after both layers
    gsub(/"/,  "\\\\\\\\\"",       s)   # " -> \\"   in file -> " after both layers
    gsub(/\t/, " ",                s)   # COPY field separator
    gsub(/\r/, " ",                s)
    gsub(/\n/, " ",                s)   # COPY row separator
    return s
}
'

# Parallel mode: LDBC_PARALLEL=N runs the transform+COPY stage of up to N
# files concurrently (each COPY is its own connection; PG handles concurrent
# COPY into one table). Counting and edge-id assignment stay in the parent,
# so id ranges are byte-identical to a serial load. Default 1 = serial.
# Sized for the machine's IO, not its cores — the COPY
# backends bottleneck on disk long before awk does.
PAR="${LDBC_PARALLEL:-1}"
throttle() {
    while [ "$(jobs -rp | wc -l)" -ge "$PAR" ]; do wait -n || true; done
}
run_stage() {
    if [ "$PAR" -gt 1 ]; then throttle; { "$@" || touch "$STAGE_DIR/failed"; } & else "$@" || stage_failed; fi
}
# Waits for every running stage, and stops the load if one failed: a file in
# several COPYs can otherwise end up loaded in part, with nothing said.
# A stage that fails in the background leaves a file in STAGE_DIR.
STAGE_DIR="$(mktemp -d)" || { echo "FATAL: cannot make a temporary directory" >&2; exit 1; }
trap 'phase_end; rm -f "$STAGE_DIR/failed"; rmdir "$STAGE_DIR"' EXIT
stage_failed() {
    echo "FATAL: a COPY failed (see the error above)" >&2
    [ "$EDGES_ON_HEAP" != "1" ] || \
        echo "The graph's tables are now ordinary tables: load into a new database." >&2
    exit 1
}
stage_barrier() {
    wait
    [ ! -e "$STAGE_DIR/failed" ] || stage_failed
}

# Nodes load into pdb_nodes itself, NODE_CHUNK rows to a COPY.  On the graph
# access method a transaction holds its new nodes in memory until it commits,
# so the chunk bounds what each connection needs.
NODE_CHUNK="${NODE_CHUNK:-500000}"
case "$NODE_CHUNK" in ''|*[!0-9]*|0*)
    echo "FATAL: NODE_CHUNK must be a positive integer, not '$NODE_CHUNK'" >&2; exit 1;;
esac

# A row cap (0 = all) takes the first rows of a file for the subset load,
# and the raw ids loaded are written to a file for the edge filter.
_nodes_stream() {
    local file="$1" offset="$2" type="$3" awk_props="$4" cap="${5:-0}" ids_out="${6:-}"
    { if [ "$cap" -gt 0 ]; then head -n $((cap + 1)) "$file" | tail -n +2; else tail -n +2 "$file"; fi; } | \
        awk -F'|' -v off="$offset" -v t="$type" -v ids="$ids_out" \
            "$AWK_JESC $awk_props"' { if (ids != "") print $1 > ids }' | \
        awk -v n="$NODE_CHUNK" \
            '(NR - 1) % n == 0 { if (NR > 1) print "\\."
                                 print "COPY pdb_nodes(node_id, node_type, node_labels, properties) FROM STDIN;" }
             { print }
             END { if (NR) print "\\." }' | \
        $PSQL -q -v ON_ERROR_STOP=1
}

load_nodes() {
    local file="$1" type="$2" offset="$3" awk_props="$4" cap="${5:-0}" ids_out="${6:-}"
    local count=$(tail -n +2 "$file" | wc -l)
    if [ "$cap" -gt 0 ] && [ "$count" -gt "$cap" ]; then count=$cap; fi
    echo "  $type: $count"
    run_stage _nodes_stream "$file" "$offset" "$type" "$awk_props" "$cap" "$ids_out"
}

phase_begin load_nodes
echo "Loading nodes..."
# Each entity stores ALL LDBC properties the bench queries reference,
# matching the property surface bench/load_ldbc_neo4j.sh exposes via
# neo4j-admin import. Without this, queries that ORDER BY creationDate
# (ic2, ic5) sort PG by NULL while Neo4j sorts by the actual timestamp
# — silent disagreement at the validator layer.
#
# `id` is the raw LDBC id (matches Neo4j's :ID(Label) value). PG's
# offset namespacing (id+POST_OFF for the node_id PK) keeps types
# globally unique inside pdb_nodes; the `id` property under JSONB
# stays raw so `(p:Post {id: $rawId})` resolves the same on both.

# Person: id|firstName|lastName|gender|birthday|creationDate|locationIP|browserUsed
load_nodes "$BASE/dynamic/person_0_0.csv" "Person" $P_OFF \
    '{printf "%s\t%s\t{%s}\t{\"id\":%s,\"firstName\":\"%s\",\"lastName\":\"%s\",\"gender\":\"%s\",\"birthday\":\"%s\",\"creationDate\":%s,\"locationIP\":\"%s\",\"browserUsed\":\"%s\"}\n", off+$1, t, t, $1, $2, $3, $4, $5, $6, $7, $8}'

# Post: id|imageFile|creationDate|locationIP|browserUsed|language|content|length
# Comment: id|creationDate|locationIP|browserUsed|content|length
#
# `content` is the real message text.  It is left out by default, because
# loading it makes the node records substantially larger at every scale
# factor.  Without it, the queries that return a message's text or image
# file name answer NULL there, so their rows differ from Neo4j's.
#
# Set LOAD_CONTENT=1 for a load whose results are compared with Neo4j's,
# and for the hybrid benchmark, which needs the text to build full-text
# vectors and embeddings (see bench/augment_ldbc_hybrid.sh).
# The quote/escape hazards that motivated skipping it are handled by
# jesc() above rather than by dropping the column.
if [ "${LOAD_CONTENT:-0}" = "1" ]; then
    echo "  (LOAD_CONTENT=1 — including message text)"
    MSG_CAP=0; POST_IDS=""; COMM_IDS=""
    if [ "$SUBSET" = "hybrid" ]; then
        MSG_CAP=$MESSAGE_LIMIT; POST_IDS="$SUBSET_IDS_DIR/post_ids"; COMM_IDS="$SUBSET_IDS_DIR/comment_ids"
        echo "  (LDBC_SUBSET=hybrid — the first $MESSAGE_LIMIT Posts and Comments)"
    fi
    # A Post is text (content, language) or a photo (imageFile); the
    # empty column is left out, as neo4j-admin import leaves an empty
    # field out, so coalesce(content, imageFile) answers the same on
    # both engines.
    load_nodes "$BASE/dynamic/post_0_0.csv" "Post" $POST_OFF \
        '{s = sprintf("\"id\":%s,\"creationDate\":%s,\"locationIP\":\"%s\",\"browserUsed\":\"%s\",\"length\":%s", $1, $3, $4, $5, $8);
          if ($6 != "") s = s ",\"language\":\"" $6 "\"";
          if ($7 != "") s = s ",\"content\":\"" jesc($7) "\"";
          if ($2 != "") s = s ",\"imageFile\":\"" $2 "\"";
          printf "%s\t%s\t{%s}\t{%s}\n", off+$1, t, t, s}' \
        "$MSG_CAP" "$POST_IDS"

    load_nodes "$BASE/dynamic/comment_0_0.csv" "Comment" $COMM_OFF \
        '{s = sprintf("\"id\":%s,\"creationDate\":%s,\"locationIP\":\"%s\",\"browserUsed\":\"%s\",\"length\":%s", $1, $2, $3, $4, $6);
          if ($5 != "") s = s ",\"content\":\"" jesc($5) "\"";
          printf "%s\t%s\t{%s}\t{%s}\n", off+$1, t, t, s}' \
        "$MSG_CAP" "$COMM_IDS"
else
    load_nodes "$BASE/dynamic/post_0_0.csv" "Post" $POST_OFF \
        '{printf "%s\t%s\t{%s}\t{\"id\":%s,\"creationDate\":%s,\"locationIP\":\"%s\",\"browserUsed\":\"%s\",\"language\":\"%s\",\"length\":%s}\n", off+$1, t, t, $1, $3, $4, $5, $6, $8}'

    load_nodes "$BASE/dynamic/comment_0_0.csv" "Comment" $COMM_OFF \
        '{printf "%s\t%s\t{%s}\t{\"id\":%s,\"creationDate\":%s,\"locationIP\":\"%s\",\"browserUsed\":\"%s\",\"length\":%s}\n", off+$1, t, t, $1, $2, $3, $4, $6}'
fi

# Forum: id|title|creationDate
if [ "$SUBSET" != "hybrid" ]; then
load_nodes "$BASE/dynamic/forum_0_0.csv" "Forum" $FORUM_OFF \
    '{gsub(/"/, "\\\"", $2); printf "%s\t%s\t{%s}\t{\"id\":%s,\"title\":\"%s\",\"creationDate\":%s}\n", off+$1, t, t, $1, $2, $3}'

# Place: id|name|url|type
load_nodes "$BASE/static/place_0_0.csv" "Place" $PLACE_OFF \
    '{printf "%s\t%s\t{%s}\t{\"id\":%s,\"name\":\"%s\",\"url\":\"%s\",\"type\":\"%s\"}\n", off+$1, t, t, $1, $2, $3, $4}'

# Organisation: id|type|name|url
load_nodes "$BASE/static/organisation_0_0.csv" "Organisation" $ORG_OFF \
    '{printf "%s\t%s\t{%s}\t{\"id\":%s,\"type\":\"%s\",\"name\":\"%s\",\"url\":\"%s\"}\n", off+$1, t, t, $1, $2, $3, $4}'

# Tag: id|name|url
load_nodes "$BASE/static/tag_0_0.csv" "Tag" $TAG_OFF \
    '{printf "%s\t%s\t{%s}\t{\"id\":%s,\"name\":\"%s\",\"url\":\"%s\"}\n", off+$1, t, t, $1, $2, $3}'

# TagClass: id|name|url (the tag-class ontology IC12 walks)
load_nodes "$BASE/static/tagclass_0_0.csv" "TagClass" $TAGCLASS_OFF \
    '{printf "%s\t%s\t{%s}\t{\"id\":%s,\"name\":\"%s\",\"url\":\"%s\"}\n", off+$1, t, t, $1, $2, $3}'
fi   # SUBSET

# ============================================================================
# EDGES — each edge type gets a unique edge_id range
# ============================================================================

stage_barrier    # all node COPYs must land before edge loading begins

EDGE_ID=1

# A file is loaded in chunks of EDGE_CHUNK rows (default 4,000,000), each
# its own session and transaction: the store stages a transaction's edges
# in memory, and a COPY of tens of millions of rows asks for a staging
# array larger than one palloc may request (1 GB).  The edge ids advance
# by the file's row count either way, so a filtered chunk leaves gaps.
EDGE_CHUNK="${EDGE_CHUNK:-4000000}"
load_edges() {
    local file="$1" type="$2" from_off="$3" to_off="$4" from_filter="${6:-}"
    local default_awk='{printf "%s\t%s\t%s\t%s\t{}\n", eid+NR-1, foff+$1, toff+$2, t}'
    local awk_script="${5:-$default_awk}"
    local count=$(tail -n +2 "$file" | wc -l)
    echo "  $type: $count"
    local tid=$($PSQL -Atc "SELECT pdb_edge_type_id('$type')")
    case "$tid" in ''|*[!0-9]*)
        echo "FATAL: could not intern edge type $type (got '$tid')" >&2; exit 1;;
    esac
    local start=0
    while [ "$start" -lt "$count" ]; do
        run_stage _edges_stream "$file" "$((EDGE_ID + start))" "$from_off" "$to_off" "$type" "$awk_script" "$tid" "$from_filter" "$start" "$EDGE_CHUNK"
        start=$((start + EDGE_CHUNK))
    done
    EDGE_ID=$((EDGE_ID + count))
}

_edges_stream() {
    local file="$1" eid="$2" from_off="$3" to_off="$4" type="$5" awk_script="$6" tid="$7" from_filter="${8:-}" skip="${9:-0}" take="${10:-0}"
    # The edge row is split: every edge lands in pdb_edges_topology
    # with its interned type id (the COPY carries it, so no backfill UPDATE
    # ever touches the heap), and only the edges that carry properties get
    # a pdb_edge_payload row.  Both COPYs run in ONE session and ONE
    # transaction, the topology first: the payload is served by the graph
    # store, which refuses a property version for an edge the writing
    # transaction has not created, so a payload COPY on a second
    # connection is refused row by row ("edge N does not exist").
    # One awk pass emits the topology rows to the session and the payload
    # rows to a temp file that follows them.
    # from_filter: a file of raw ids; only the rows whose first column is
    # among them are loaded (the subset load's HAS_CREATOR edges).
    local paytmp failed=0
    # set -e does not reach in here from a parallel stage (run_stage).
    paytmp=$(mktemp "${TMPDIR:-/tmp}/ldbc_payload_XXXXXX") || return 1
    {
        echo "BEGIN;"
        echo "COPY pdb_edges_topology(edge_id, from_node, to_node, edge_type_id) FROM STDIN WITH (DELIMITER E'\t');"
        { if [ "$take" -gt 0 ]; then rows="tail -n +$((skip + 2)) \"$file\" | head -n $take"; else rows="tail -n +2 \"$file\""; fi
          if [ -n "$from_filter" ]; then
              eval "$rows" | awk -F'|' 'NR==FNR { keep[$1]=1; next } ($1 in keep)' "$from_filter" -
          else eval "$rows"; fi; } | \
            awk -F'|' -v eid="$eid" -v foff="$from_off" -v toff="$to_off" -v t="$type" "$awk_script" | \
            awk -F'\t' -v tid="$tid" -v pay="$paytmp" '
                { printf "%s\t%s\t%s\t%s\n", $1, $2, $3, tid
                  if ($5 != "{}") { printf "%s\t%s\n", $1, $5 > pay; opened = 1 } }
                END { if (opened && close(pay) != 0) exit 1 }' || failed=1
        echo '\.'
        # An error, so that psql fails and the transaction is rolled back.
        [ "$failed" = 0 ] || { echo "DO 'BEGIN RAISE EXCEPTION ''could not write $paytmp''; END';"; exit 1; }
        echo "COPY pdb_edge_payload(edge_id, properties) FROM STDIN WITH (DELIMITER E'\t');"
        # A read that stops early can end within a row: the newline ends it.
        cat "$paytmp" || { failed=1; echo; }
        echo '\.'
        [ "$failed" = 0 ] || { echo "DO 'BEGIN RAISE EXCEPTION ''could not read $paytmp''; END';"; exit 1; }
        echo "COMMIT;"
    } | $PSQL -v ON_ERROR_STOP=1 -q || { rm -f "$paytmp"; return 1; }
    rm -f "$paytmp"
}

phase_begin load_edges
echo "Loading edges..."
# Per-edge-type awk emitters for the property-bearing edge types.
# Each must emit:  eid<TAB>from<TAB>to<TAB>type<TAB>props_json
# Numeric-valued props (creationDate, joinDate, workFrom, classYear) ship
# as raw JSON numbers so SQL casts (::int / ::bigint) and ORDER BY work
# without parsing.
KNOWS_PROPS='{printf "%s\t%s\t%s\t%s\t{\"creationDate\":%s}\n", eid+NR-1, foff+$1, toff+$2, t, $3}'
LIKES_PROPS='{printf "%s\t%s\t%s\t%s\t{\"creationDate\":%s}\n", eid+NR-1, foff+$1, toff+$2, t, $3}'
HAS_MEMBER_PROPS='{printf "%s\t%s\t%s\t%s\t{\"joinDate\":%s}\n", eid+NR-1, foff+$1, toff+$2, t, $3}'
WORKS_AT_PROPS='{printf "%s\t%s\t%s\t%s\t{\"workFrom\":%s}\n", eid+NR-1, foff+$1, toff+$2, t, $3}'
STUDY_AT_PROPS='{printf "%s\t%s\t%s\t%s\t{\"classYear\":%s}\n", eid+NR-1, foff+$1, toff+$2, t, $3}'

# Person → Person
load_edges "$BASE/dynamic/person_knows_person_0_0.csv" "KNOWS" $P_OFF $P_OFF "$KNOWS_PROPS"

# Person → Post/Comment (LIKES)
if [ "$SUBSET" != "hybrid" ]; then
load_edges "$BASE/dynamic/person_likes_post_0_0.csv" "LIKES" $P_OFF $POST_OFF "$LIKES_PROPS"
load_edges "$BASE/dynamic/person_likes_comment_0_0.csv" "LIKES" $P_OFF $COMM_OFF "$LIKES_PROPS"

# Comment → Comment/Post (REPLY_OF) — no edge properties in LDBC
load_edges "$BASE/dynamic/comment_replyOf_comment_0_0.csv" "REPLY_OF" $COMM_OFF $COMM_OFF
load_edges "$BASE/dynamic/comment_replyOf_post_0_0.csv" "REPLY_OF" $COMM_OFF $POST_OFF
fi   # SUBSET

# Post/Comment → Person (HAS_CREATOR) — no edge properties
load_edges "$BASE/dynamic/post_hasCreator_person_0_0.csv" "HAS_CREATOR" $POST_OFF $P_OFF "" "${POST_IDS:-}"
load_edges "$BASE/dynamic/comment_hasCreator_person_0_0.csv" "HAS_CREATOR" $COMM_OFF $P_OFF "" "${COMM_IDS:-}"

# Forum edges
if [ "$SUBSET" != "hybrid" ]; then
load_edges "$BASE/dynamic/forum_hasMember_person_0_0.csv" "HAS_MEMBER" $FORUM_OFF $P_OFF "$HAS_MEMBER_PROPS"
load_edges "$BASE/dynamic/forum_containerOf_post_0_0.csv" "CONTAINER_OF" $FORUM_OFF $POST_OFF
load_edges "$BASE/dynamic/forum_hasModerator_person_0_0.csv" "HAS_MODERATOR" $FORUM_OFF $P_OFF

# Location edges (no edge properties)
load_edges "$BASE/dynamic/person_isLocatedIn_place_0_0.csv" "IS_LOCATED_IN" $P_OFF $PLACE_OFF
load_edges "$BASE/dynamic/post_isLocatedIn_place_0_0.csv" "IS_LOCATED_IN" $POST_OFF $PLACE_OFF
load_edges "$BASE/dynamic/comment_isLocatedIn_place_0_0.csv" "IS_LOCATED_IN" $COMM_OFF $PLACE_OFF

# Person → Tag (HAS_INTEREST) — no edge properties
load_edges "$BASE/dynamic/person_hasInterest_tag_0_0.csv" "HAS_INTEREST" $P_OFF $TAG_OFF

# Post/Comment → Tag (HAS_TAG) — no edge properties
load_edges "$BASE/dynamic/post_hasTag_tag_0_0.csv" "HAS_TAG" $POST_OFF $TAG_OFF
load_edges "$BASE/dynamic/comment_hasTag_tag_0_0.csv" "HAS_TAG" $COMM_OFF $TAG_OFF

# Person → Organisation (WORKS_AT carries workFrom, STUDY_AT carries classYear)
load_edges "$BASE/dynamic/person_workAt_organisation_0_0.csv" "WORKS_AT" $P_OFF $ORG_OFF "$WORKS_AT_PROPS"
load_edges "$BASE/dynamic/person_studyAt_organisation_0_0.csv" "STUDY_AT" $P_OFF $ORG_OFF "$STUDY_AT_PROPS"

# Person → Language (SPEAKS) — skip, not a node type
# Organisation → Place
load_edges "$BASE/static/organisation_isLocatedIn_place_0_0.csv" "IS_LOCATED_IN" $ORG_OFF $PLACE_OFF

# Place → Place (IS_PART_OF)
load_edges "$BASE/static/place_isPartOf_place_0_0.csv" "IS_PART_OF" $PLACE_OFF $PLACE_OFF

# Tag → TagClass (HAS_TYPE), TagClass → TagClass (IS_SUBCLASS_OF).  The
# subset loads no Tag or TagClass node, so it loads none of their edges
# either: an edge whose endpoints are absent is in the heap and not in the
# store, and the move back onto the store refuses the two counts differing.
load_edges "$BASE/static/tag_hasType_tagclass_0_0.csv" "HAS_TYPE" $TAG_OFF $TAGCLASS_OFF
load_edges "$BASE/static/tagclass_isSubclassOf_tagclass_0_0.csv" "IS_SUBCLASS_OF" $TAGCLASS_OFF $TAGCLASS_OFF
fi   # SUBSET

# ============================================================================
# REBUILD INDEXES
# ============================================================================

stage_barrier    # all edge COPYs must land before indexes rebuild

# ============================================================================
# TYPE-ID GUARD — the COPY above already carries edge_type_id
# ============================================================================
# edge_type_id is interned in load_edges and shipped in the COPY stream, so
# no full-table backfill UPDATE runs here: one would rewrite every edge row
# and roughly double the edge heap.
# pdb_edge_type_backfill() is the repair path: if any row missed
# interning (a future COPY caller bypassing the tid stage), repair it
# loudly here rather than letting the store build's edge-type guard kill
# the load hours later.  The verification count is one parallel seq scan,
# minutes on a multi-hour load -- the price of the guard.
phase_begin verify_types
echo "Verifying COPY-time edge type ids..."
untyped=$($PSQL -Atc "SELECT count(*) FROM pdb_edges_topology WHERE edge_type_id IS NULL")
if [ "${untyped:-1}" -gt 0 ]; then
    echo "  WARNING: ${untyped:-?} edges missed COPY-time interning -- repairing via backfill"
    # No driving index to build first: the topology is a pdb_graph_am
    # table, which carries no B-tree, so the backfill's per-type UPDATEs
    # run against the store's type tally.
    echo "SELECT pdb_edge_type_backfill();" | $PSQL -q 2>/dev/null
fi

phase_begin rebuild_indexes
echo "Rebuilding indexes..."
# The tables are pdb_graph_am, whose indexes the store serves: nothing to
# rebuild, only the triggers to turn back on.
cat << 'SQL' | $PSQL -q 2>/dev/null
ALTER TABLE pdb_edges_topology ENABLE TRIGGER ALL;
ALTER TABLE pdb_edge_payload ENABLE TRIGGER ALL;
ALTER TABLE pdb_nodes ENABLE TRIGGER ALL;
SQL

# ============================================================================
# DEFAULT-GRAPH MEMBERSHIP
# ============================================================================
# Raw COPY into pdb_nodes/pdb_edges with the triggers disabled leaves every
# row's in_default at its column default, true: the rows are members of the
# default graph with nothing to backfill, since default-graph membership is
# that bit on the row.  The junction tables hold named-graph rows only, so a
# fresh load writes none.  The check below is the loader's proof that it
# left the database in the migrated state rather than assuming it.
phase_begin membership_check
echo "Checking default-graph membership..."
cat << 'SQL' | $PSQL -q
DO $$
DECLARE v_nodes BIGINT; v_edges BIGINT; v_rows BIGINT;
BEGIN
    SELECT count(*) INTO v_nodes FROM pdb_nodes WHERE NOT in_default;
    SELECT count(*) INTO v_edges FROM pdb_edges_topology WHERE NOT in_default;
    SELECT (SELECT count(*) FROM pdb_node_graphs WHERE graph_id = 1)
         + (SELECT count(*) FROM pdb_edge_scope WHERE graph_id = 1) INTO v_rows;
    IF v_nodes <> 0 OR v_edges <> 0 OR v_rows <> 0 THEN
        RAISE EXCEPTION 'membership check failed: % nodes and % edges outside the default graph, % graph-1 junction rows',
            v_nodes, v_edges, v_rows;
    END IF;
END $$;
SQL

# Fresh stats: nothing above runs ANALYZE (CREATE INDEX doesn't either), so
# without this the planner sees a bulk-loaded half-billion-row table through
# whatever stale stats predate the TRUNCATE — first-query plans go feral
# until autoanalyze catches up.
phase_begin analyze
echo "Analyzing tables..."
echo "ANALYZE pdb_nodes; ANALYZE pdb_edges_topology; ANALYZE pdb_edge_payload;" | $PSQL -q

# --- freeze the bulk-loaded heap --------------------------------------------
#
# A bulk load leaves every tuple unfrozen, so the first autovacuum to reach
# these tables pays a full-table freeze -- and it will reach them, because
# TRUNCATE + reload resets the age and half a billion rows crosses
# autovacuum_freeze_max_age quickly.  Paying it here, once, at a known time is
# better than having it start unannounced during a measurement run.
#
# COPY FREEZE would have avoided the work entirely, but it requires the table
# to be created or truncated in the SAME transaction as the COPY, and this
# loader streams many COPYs (optionally in parallel) into tables truncated at
# the start.  Restructuring for that is a larger change than the saving
# justifies; VACUUM FREEZE afterwards reaches the same end state.
#
# A freeze of the edge table costs minutes at the larger scale factors,
# against next to nothing on an already-frozen table.  That is the cost
# being moved, not removed: it is spent here instead of arriving later
# inside somebody's benchmark.
#
# Skip with LDBC_SKIP_FREEZE=1 when loading a scratch database that will be
# dropped rather than measured.
if [ "${LDBC_SKIP_FREEZE:-0}" != "1" ]; then
    phase_begin freeze
    echo "Freezing bulk-loaded heap (moves autovacuum's freeze cost here)..."
    echo "VACUUM (FREEZE, ANALYZE) pdb_nodes;
          VACUUM (FREEZE, ANALYZE) pdb_edges_topology;
          VACUUM (FREEZE, ANALYZE) pdb_edge_payload;
          VACUUM (FREEZE, ANALYZE) pdb_node_graphs;
          VACUUM (FREEZE, ANALYZE) pdb_edge_scope;" | $PSQL -q
fi

# The CSR graph store backs the fast-path functions the bench queries use
# (pdb_friends_within, pdb_find_shortest_path, ...). It is normally
# maintained incrementally by the edge triggers — which this loader
# disables — so a bulk load leaves it absent/stale and those functions
# fail with "graph store not loaded". Build it once here; it is
# disk-backed (mmap'd CSR file), so the cost is one scan + file write,
# not resident memory.
# Guarded: the build stages ~34 bytes/edge in memory (tens of GB at the
# larger scale factors) and an OOM kill here must not sink a load that took
# hours: the loaded rows are safe without the build, and the message below
# says how to finish.
phase_begin csr_build
echo "Building graph store (CSR)..."
# The failure is still reported at the END, as a non-zero exit, so a
# calling script cannot mistake a store-less load for a complete one and
# measure against it.
STORE_BUILD_FAILED=0
# ON_ERROR_STOP: without it psql exits 0 on an ERROR, the guard below
# never fires, and the swap runs over a refused build.
# The store columns and indexes the LDBC reads use (bench/ldbc_registrations.sql,
# the list the LDBC harness reads too) are declared in the build's own
# transaction: the one build captures them, and the janitor, told of a
# declaration at commit, finds them built and builds nothing beside it.
REGISTRATIONS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/ldbc_registrations.sql"
# A build answers false, with no error, while another one runs, such as the
# janitor's after a delta overflow; that one may have begun before the
# declarations.  So it is retried until one of this loader's own ran.
build_store() {
    local try out
    for try in $(seq 1 "${LDBC_BUILD_TRIES:-240}"); do
        [ "$try" -eq 1 ] || sleep 30
        out=$({ echo "BEGIN;"; cat "$REGISTRATIONS"; echo "SELECT 'built: ' || pdb_graph_store_build();"; echo "COMMIT;"; } \
            | $PSQL -qtA -v ON_ERROR_STOP=1) || return 1
        case "$out" in *"built: true"*) return 0 ;; esac
        echo "  try $try: another build was running"
    done
    return 1
}
if ! build_store; then
    STORE_BUILD_FAILED=1
    echo "WARN: no graph store build of this loader's succeeded (see above)."
    if [ "$EDGES_ON_HEAP" = "1" ]; then
        # A second load would find heap tables, and leave them so.
        echo "      The graph tables are still ordinary tables: load again into a new database."
    else
        echo "      To finish the load: run bench/ldbc_registrations.sql, then SELECT pdb_graph_store_build();"
        echo "      until it returns t, then SELECT * FROM pdb_count_store_rebuild();"
    fi
fi

# The edge tables go back onto the access method: the swap creates a
# store-backed table over the base the build just wrote, re-applies the
# extension bundle and the modules, and verifies; the heap copies are
# then this loader's scaffolding, dropped.  Only after a successful
# build: the swap refuses a store that is not fresh.
if [ "$EDGES_ON_HEAP" = "1" ] && [ "$STORE_BUILD_FAILED" = "0" ]; then
    phase_begin swap_back
    echo "Moving the edge tables back onto the graph store..."
    LOADER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    # A migration exits 2 for "swapped and verified, bundle errors to
    # review": expected while the other tables are still heap (the bundle
    # refuses a heap pdb_nodes), so only another status stops the load.
    # The bundle and the modules are re-applied once, by the last migration
    # (MIGRATE_SKIP_REAPPLY on the first two); the first two tables are then
    # verified by their own post scripts, over the re-applied bundle.
    for m in topology payload nodes; do
        skip=1; [ "$m" = nodes ] && skip=0
        MIGRATE_SKIP_BUILD=1 MIGRATE_SKIP_REAPPLY=$skip \
            bash "$LOADER_DIR/../scripts/migrate-$m-tam.sh" "$CONTAINER" "$DB" \
            || { rc=$?; [ "$rc" -eq 2 ] || { echo "FATAL: migrate-$m-tam.sh exited $rc" >&2; exit 1; }; }
    done
    for m in topology payload; do
        $PSQL -q -v ON_ERROR_STOP=1 < "$LOADER_DIR/../sql/migrations/${m}_tam_post.sql" \
            || { echo "FATAL: ${m}_tam_post.sql failed after the re-applied bundle" >&2; exit 1; }
    done
    echo "DROP TABLE pdb_edges_topology_heap; DROP TABLE pdb_edge_payload_heap; DROP TABLE pdb_nodes_heap;" | $PSQL -q -v ON_ERROR_STOP=1
    # The store build before the swap read the tables while they were heap
    # tables and wrote, beside every edge, the location of its row in them.
    # Those tables are gone now, so the locations serve no reader and only
    # make the store file larger.  One
    # more build writes the store without them; it carries what it can from
    # the store just written, so it costs a small part of the first build.
    # A failure here leaves the larger store in place, which answers the
    # same queries.
    phase_begin store_trim
    echo "Rewriting the graph store without the heap copies' row locations..."
    echo "SELECT pdb_graph_store_build();" | $PSQL -q -tA -v ON_ERROR_STOP=1 >/dev/null \
        || echo "WARN: the second store build failed; the store keeps the row locations (a larger file, the same answers)"
fi

# The count store (label, edge-type and triple counts the Cypher planner
# reads) is kept by triggers the COPY ran without: rebuild it from the store,
# or the planner plans every Cypher query against empty counts.
if [ "$STORE_BUILD_FAILED" = "0" ]; then
    phase_begin count_store
    echo "SELECT * FROM pdb_count_store_rebuild();" | $PSQL -q -v ON_ERROR_STOP=1
fi

# ============================================================================
# REPORT
# ============================================================================

END_TIME=$(date +%s)
ELAPSED=$((END_TIME - START_TIME))

echo ""
phase_end
echo "=== LDBC SNB $SF Loaded in ${ELAPSED}s ==="
echo ""
echo "--- phase attribution ---"
awk -F'\t' -v tot="$ELAPSED" \
    '{printf "  %-20s %7ds  %5.1f%%\n", $1, $2, (tot>0 ? $2*100.0/tot : 0)}' \
    "$PHASE_LOG"
echo "  (also written to $PHASE_LOG)"
# LDBC_SKIP_INTEGRITY=1 skips the counts and the orphan joins below: over
# a store-backed layout each is a full assembly of every row (hours at
# the largest scale factors), and the build has already verified the
# store against its sources.
if [ "${LDBC_SKIP_INTEGRITY:-0}" = "1" ]; then
    echo "Counts and the orphan check skipped (LDBC_SKIP_INTEGRITY=1): $(echo "SELECT pdb_graph_store_info();" | $PSQL -t -A)"
    if [ "$STORE_BUILD_FAILED" = "1" ]; then
        echo "ERROR: the data loaded but the graph store is not complete (see the WARN above)." >&2
        exit 1
    fi
    exit 0
fi
echo "Nodes: $(echo "SELECT count(*) FROM pdb_nodes;" | $PSQL -t -A)"
echo "Edges: $(echo "SELECT count(*) FROM pdb_edges;" | $PSQL -t -A)"
echo ""
echo "SELECT node_type, count(*) FROM pdb_nodes GROUP BY node_type ORDER BY count(*) DESC;" | $PSQL
echo "SELECT edge_type, count(*) FROM pdb_edges GROUP BY edge_type ORDER BY count(*) DESC;" | $PSQL

# Verify: check that all edge endpoints exist as nodes.
# Disable parallelism: at the larger scale factors the parallel hash join
# needs shmem segments that exceed Docker's default /dev/shm allocation and
# fail with "could not resize shared memory segment". Sequential scan is plenty
# fast for a verification query that runs once at end-of-load.
ORPHAN_FROM=$(echo "SET max_parallel_workers_per_gather = 0; SELECT count(*) FROM pdb_edges e WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = e.from_node);" | $PSQL -t -A)
ORPHAN_TO=$(echo "SET max_parallel_workers_per_gather = 0; SELECT count(*) FROM pdb_edges e WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = e.to_node);" | $PSQL -t -A)
echo ""
echo "Integrity check: $ORPHAN_FROM orphan from_nodes, $ORPHAN_TO orphan to_nodes"
if [ "$STORE_BUILD_FAILED" = "1" ]; then
    echo ""
    echo "ERROR: the data loaded but the graph store is not complete (see the WARN above)." >&2
    echo "       Exiting non-zero so this is not mistaken for a full load." >&2
    exit 1
fi
