/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * cypher_visibility.h — the rows of the store a restricted statement may
 * see (cypher_visibility.c).
 */
#ifndef CYPHER_VISIBILITY_H
#define CYPHER_VISIBILITY_H

#include "postgres.h"

struct CypherExecContext;
struct GsDeltaView;
typedef struct GsVisibility GsVisibility;

extern GsVisibility *cypher_visibility_build(struct CypherExecContext *ctx,
                                             bool read_only);
extern bool cypher_visibility_types_open(const GsVisibility *vis);
extern bool cypher_visibility_node(GsVisibility *vis,
                                   const struct GsDeltaView *view, int64 node_id);
extern bool cypher_visibility_edge_type(GsVisibility *vis, int16 type_id);
extern bool cypher_visibility_store_ready(GsVisibility *vis);
extern int8 cypher_visibility_store_mode(const GsVisibility *vis);
extern bool cypher_visibility_store_base_alone(GsVisibility *vis);
extern bool cypher_visibility_label(GsVisibility *vis, const char *label,
                                    bool *visible);
extern bool cypher_visibility_groups(GsVisibility *vis, const int32 *groups, int n,
                                     bool *visible);
extern void cypher_visibility_count_served(void);
extern int64 cypher_visibility_count_served_count(void);
/* Runs of a sub-select of a row policy that used a plan kept from an
 * earlier statement. */
extern int64 cypher_visibility_plan_hit_count(void);
/* A scan's node by id, read and judged by the filter: 1 with the row, 0
 * for none (cypher_visibility.c). */
extern int cypher_visibility_fetch_node(GsVisibility *vis, const struct GsDeltaView *view,
                                        int64 node_id, const char *label,
                                        char **labels_csv, Datum *props, bool *props_null);
/* Did the statement's filter already admit the node (its memo only)? */
extern bool cypher_visibility_node_admitted(GsVisibility *vis, int64 node_id);
/* Scans' nodes by id read that way, counted before each read. */
extern int64 cypher_visibility_anchor_read_count(void);
extern int64 cypher_visibility_algorithm_served_count(void);
extern int64 cypher_visibility_build_count(void);
extern int64 cypher_visibility_decline_count(void);
extern int64 cypher_visibility_admitted_count(void);

#endif
