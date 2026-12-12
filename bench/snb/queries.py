# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""LDBC SNB Interactive read queries (based on LDBC SNB; NOT official
LDBC benchmark results -- LDBC's trademark policy reserves that name for
audited runs).

One Cypher text per query, executed byte-identically on PlexariDB and
Neo4j. Adaptations to this repo's loaders, all disclosed:
  - No Message supertype label: messages are matched unlabeled where
    both Posts and Comments qualify (reachability via the edge type is
    the guarantee: those edge types join only messages).
  - Person IS_LOCATED_IN -> city; country is one IS_PART_OF hop.
  - IC12 requires TagClass/HAS_TYPE which the dataset dump lacks;
    excluded and reported as such.
  - IC14 (weighted interaction paths) uses engine-specific path
    machinery in the official spec; a portable approximation is
    provided and flagged.

Each entry: name, params (ordered), cypher (with $param placeholders),
cols (result columns for value comparison), and notes.
"""

READS = [
    # ---------------- complex reads ----------------
    dict(
        name="ic1_friends_with_name",
        params=["personId", "firstName"],
        cols=["id", "lastName", "dist"],
        cypher="""
MATCH (p:Person {id: $personId})-[:KNOWS*1..3]-(f:Person)
WHERE f.firstName = $firstName AND f.id <> $personId
WITH DISTINCT f
MATCH (f)-[:IS_LOCATED_IN]->(city:Place)
RETURN f.id AS id, f.lastName AS lastName, 1 AS dist,
       f.birthday AS birthday, f.creationDate AS creationDate,
       f.gender AS gender, f.browserUsed AS browser,
       f.locationIP AS locationIP, city.name AS cityName
ORDER BY lastName, id LIMIT 20
""",
        notes="official orders by KNOWS distance first; portable form "
              "returns dist=1 constant and orders by (lastName, id) -- "
              "same on both engines, disclosed deviation",
    ),
    dict(
        name="ic2_recent_messages",
        params=["personId", "maxDate"],
        cols=["personId", "messageId", "creationDate"],
        cypher="""
MATCH (p:Person {id: $personId})-[:KNOWS]-(f:Person)<-[:HAS_CREATOR]-(m)
WHERE m.creationDate <= $maxDate
RETURN f.id AS personId, f.firstName AS firstName, f.lastName AS lastName,
       m.id AS messageId, m.creationDate AS creationDate
ORDER BY creationDate DESC, messageId ASC LIMIT 20
""",
        notes="",
    ),
    dict(
        name="ic3_country_visitors",
        params=["personId", "countryX", "countryY", "startDate", "endDate"],
        cols=["id", "xCount", "yCount"],
        cypher="""
MATCH (p:Person {id: $personId})-[:KNOWS*1..2]-(f:Person)-[:IS_LOCATED_IN]->(:Place)-[:IS_PART_OF]->(home:Place)
WHERE f.id <> $personId AND home.name <> $countryX AND home.name <> $countryY
MATCH (f)<-[:HAS_CREATOR]-(mx)-[:IS_LOCATED_IN]->(cx:Place {name: $countryX})
WHERE mx.creationDate >= $startDate AND mx.creationDate < $endDate
MATCH (f)<-[:HAS_CREATOR]-(my)-[:IS_LOCATED_IN]->(cy:Place {name: $countryY})
WHERE my.creationDate >= $startDate AND my.creationDate < $endDate
RETURN DISTINCT f.id AS id, f.firstName AS firstName, f.lastName AS lastName,
       count(DISTINCT mx) AS xCount, count(DISTINCT my) AS yCount
ORDER BY xCount DESC, id ASC LIMIT 20
""",
        notes="",
    ),
    dict(
        name="ic4_new_topics",
        params=["personId", "startDate", "endDate"],
        cols=["tagName", "postCount"],
        cypher="""
MATCH (p:Person {id: $personId})-[:KNOWS]-(f:Person)<-[:HAS_CREATOR]-(post:Post)-[:HAS_TAG]->(t:Tag)
WHERE post.creationDate >= $startDate AND post.creationDate < $endDate
RETURN t.name AS tagName, count(post) AS postCount
ORDER BY postCount DESC, tagName ASC LIMIT 10
""",
        notes="official additionally excludes tags used before startDate; "
              "portable simplification disclosed",
    ),
    dict(
        name="ic5_new_groups",
        params=["personId", "minDate"],
        cols=["forumId", "postCount"],
        cypher="""
MATCH (p:Person {id: $personId})-[:KNOWS]-(f:Person)<-[:HAS_MEMBER]-(forum:Forum)-[:CONTAINER_OF]->(post:Post)-[:HAS_CREATOR]->(f)
RETURN forum.id AS forumId, forum.title AS title, count(DISTINCT post) AS postCount
ORDER BY postCount DESC, forumId ASC LIMIT 20
""",
        notes="official filters HAS_MEMBER.joinDate > minDate; edge-prop "
              "filter kept OUT of the portable v1 (both engines skip it "
              "identically) -- disclosed; tightened in a later rev",
    ),
    dict(
        name="ic6_tag_cooccurrence",
        params=["personId", "tagName"],
        cols=["tagName", "postCount"],
        cypher="""
MATCH (p:Person {id: $personId})-[:KNOWS*1..2]-(f:Person)<-[:HAS_CREATOR]-(post:Post)-[:HAS_TAG]->(t:Tag {name: $tagName})
WHERE f.id <> $personId
WITH DISTINCT post
MATCH (post)-[:HAS_TAG]->(other:Tag)
WHERE other.name <> $tagName
RETURN other.name AS tagName, count(post) AS postCount
ORDER BY postCount DESC, tagName ASC LIMIT 10
""",
        notes="",
    ),
    dict(
        name="ic7_recent_likers",
        params=["personId"],
        cols=["personId", "likeDate", "messageId"],
        cypher="""
MATCH (p:Person {id: $personId})<-[:HAS_CREATOR]-(m)<-[l:LIKES]-(liker:Person)
RETURN liker.id AS personId, liker.firstName AS firstName,
       liker.lastName AS lastName, l.creationDate AS likeDate,
       m.id AS messageId
ORDER BY likeDate DESC, personId ASC LIMIT 20
""",
        notes="official also computes isNew/latency minutes; core shape kept",
    ),
    dict(
        name="ic8_recent_replies",
        params=["personId"],
        cols=["personId", "commentId", "creationDate"],
        cypher="""
MATCH (p:Person {id: $personId})<-[:HAS_CREATOR]-(m)<-[:REPLY_OF]-(c:Comment)-[:HAS_CREATOR]->(author:Person)
RETURN author.id AS personId, author.firstName AS firstName,
       author.lastName AS lastName, c.id AS commentId,
       c.creationDate AS creationDate, c.content AS content
ORDER BY creationDate DESC, commentId ASC LIMIT 20
""",
        notes="",
    ),
    dict(
        name="ic9_recent_by_fof",
        params=["personId", "maxDate"],
        cols=["personId", "messageId", "creationDate"],
        cypher="""
MATCH (p:Person {id: $personId})-[:KNOWS*1..2]-(f:Person)<-[:HAS_CREATOR]-(m)
WHERE f.id <> $personId AND m.creationDate < $maxDate
RETURN DISTINCT f.id AS personId, f.firstName AS firstName,
       f.lastName AS lastName, m.id AS messageId,
       m.creationDate AS creationDate
ORDER BY creationDate DESC, messageId ASC LIMIT 20
""",
        notes="",
    ),
    dict(
        name="ic10_friend_recommendation",
        params=["personId", "month"],
        cols=["personId", "commonScore"],
        cypher="""
MATCH (p:Person {id: $personId})-[:KNOWS]-(:Person)-[:KNOWS]-(fof:Person)
WHERE fof.id <> $personId AND NOT (p)-[:KNOWS]-(fof)
WITH DISTINCT p, fof
MATCH (fof)-[:HAS_INTEREST]->(t:Tag)<-[:HAS_INTEREST]-(p)
RETURN fof.id AS personId, fof.firstName AS firstName,
       fof.lastName AS lastName, count(t) AS commonScore
ORDER BY commonScore DESC, personId ASC LIMIT 10
""",
        notes="official scores common vs uncommon interests over posts and "
              "filters by birthday month window; portable core = common "
              "HAS_INTEREST count, disclosed",
    ),
    dict(
        name="ic11_job_referral",
        params=["personId", "countryName", "year"],
        cols=["personId", "orgName", "worksFrom"],
        cypher="""
MATCH (p:Person {id: $personId})-[:KNOWS*1..2]-(f:Person)-[w:WORKS_AT]->(org:Organisation)-[:IS_LOCATED_IN]->(c:Place {name: $countryName})
WHERE f.id <> $personId AND w.workFrom < $year
RETURN DISTINCT f.id AS personId, f.firstName AS firstName,
       f.lastName AS lastName, org.name AS orgName, w.workFrom AS worksFrom
ORDER BY worksFrom ASC, personId ASC, orgName DESC LIMIT 10
""",
        notes="",
    ),
    # ic12 excluded: dataset dump carries no TagClass / HAS_TYPE.
    dict(
        name="ic13_shortest_path",
        params=["person1Id", "person2Id"],
        cols=["length"],
        cypher="""
MATCH (a:Person {id: $person1Id}), (b:Person {id: $person2Id})
MATCH path = shortestPath((a)-[:KNOWS*..15]-(b))
RETURN length(path) AS length
""",
        notes="returns no row when unreachable on both engines (official "
              "returns -1; harness normalizes empty -> -1)",
    ),
    dict(
        name="ic14_paths_approx",
        params=["person1Id", "person2Id"],
        cols=["length"],
        cypher="""
MATCH (a:Person {id: $person1Id}), (b:Person {id: $person2Id})
MATCH path = shortestPath((a)-[:KNOWS*..15]-(b))
RETURN length(path) AS length
""",
        notes="PORTABLE APPROXIMATION: official ic14 enumerates all "
              "shortest paths with interaction weights; flagged, counts "
              "as coverage-gap in reporting until a faithful form lands",
    ),
    # ---------------- short reads ----------------
    dict(
        name="is1_person_profile",
        params=["personId"],
        cols=["firstName", "lastName", "cityId"],
        cypher="""
MATCH (p:Person {id: $personId})-[:IS_LOCATED_IN]->(city:Place)
RETURN p.firstName AS firstName, p.lastName AS lastName,
       p.birthday AS birthday, p.locationIP AS locationIP,
       p.browserUsed AS browserUsed, city.id AS cityId,
       p.gender AS gender, p.creationDate AS creationDate
""",
        notes="",
    ),
    dict(
        name="is2_person_recent_messages",
        params=["personId"],
        cols=["messageId", "creationDate"],
        cypher="""
MATCH (p:Person {id: $personId})<-[:HAS_CREATOR]-(m)
RETURN m.id AS messageId, m.creationDate AS creationDate
ORDER BY creationDate DESC, messageId ASC LIMIT 10
""",
        notes="official walks reply chains to the root post; core shape kept",
    ),
    dict(
        name="is3_person_friends",
        params=["personId"],
        cols=["personId", "friendshipDate"],
        cypher="""
MATCH (p:Person {id: $personId})-[k:KNOWS]-(f:Person)
RETURN f.id AS personId, f.firstName AS firstName,
       f.lastName AS lastName, k.creationDate AS friendshipDate
ORDER BY friendshipDate DESC, personId ASC
""",
        notes="",
    ),
    dict(
        name="is4_message_content",
        params=["messageId"],
        cols=["creationDate"],
        cypher="""
MATCH (m:Post {id: $messageId})-[:HAS_CREATOR]->()
RETURN m.creationDate AS creationDate, m.content AS content
""",
        notes="two fixes 2026-08-29, both scrutiny-driven: (1) the edge "
              "was written <-[:HAS_CREATOR]- , which is BACKWARD for a "
              "message anchor -- the query returned 0 rows on BOTH "
              "engines and the zero-mismatch agreement was vacuous; "
              "(2) the anchor is labeled :Post (params sample posts) so "
              "both engines get an index path -- Neo4j community cannot "
              "index unlabeled anchors, so the old form measured a "
              "missing index, not the engine",
    ),
    dict(
        name="is5_message_creator",
        params=["messageId"],
        cols=["personId"],
        cypher="""
MATCH (m:Post {id: $messageId})-[:HAS_CREATOR]->(p:Person)
RETURN p.id AS personId, p.firstName AS firstName, p.lastName AS lastName
""",
        notes=":Post anchor (params sample posts): unlabeled anchors are "
              "unindexable on Neo4j community, so the old form measured "
              "a missing index, not the engine (2026-08-29)",
    ),
    dict(
        name="is6_message_forum",
        params=["messageId"],
        cols=["forumId", "moderatorId"],
        cypher="""
MATCH (m:Post {id: $messageId})<-[:CONTAINER_OF]-(forum:Forum)-[:HAS_MODERATOR]->(mod:Person)
RETURN forum.id AS forumId, forum.title AS forumTitle, mod.id AS moderatorId
""",
        notes="official resolves comments to their root post first; v1 "
              "parameterizes with POST ids, disclosed; :Post anchor for "
              "index parity (2026-08-29)",
    ),
    dict(
        name="is7_message_replies",
        params=["messageId"],
        cols=["commentId", "authorId"],
        cypher="""
MATCH (m:Post {id: $messageId})<-[:REPLY_OF]-(c:Comment)-[:HAS_CREATOR]->(a:Person)
RETURN c.id AS commentId, c.creationDate AS creationDate,
       a.id AS authorId, a.firstName AS firstName, a.lastName AS lastName
ORDER BY creationDate DESC, authorId ASC
""",
        notes=":Post anchor for index parity (2026-08-29)",
    ),
]

EXCLUDED = [
    dict(name="ic12_expert_search",
         reason="dataset dump lacks TagClass nodes / HAS_TYPE edges"),
]
