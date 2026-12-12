/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * PlexariDB Traversal Module
 * ===========================
 * Path finding and graph traversal algorithms: Dijkstra, A*,
 * Bellman-Ford, BFS, DFS, k-shortest paths, random walks,
 * Floyd-Warshall, widest path, and path analysis.
 */

#ifndef PLEXARIDB_TRAVERSAL_H
#define PLEXARIDB_TRAVERSAL_H

#include "plexaridb.h"

/* dijkstra.c */
extern Datum pdb_dijkstra(PG_FUNCTION_ARGS);
extern Datum pdb_dijkstra_path(PG_FUNCTION_ARGS);
extern Datum pdb_shortest_path_auto(PG_FUNCTION_ARGS);
extern Datum pdb_dijkstra_bidirectional(PG_FUNCTION_ARGS);
extern Datum pdb_sp_landmarks_build(PG_FUNCTION_ARGS);
extern Datum pdb_sp_landmarks_query(PG_FUNCTION_ARGS);
extern Datum pdb_sp_landmarks_stats(PG_FUNCTION_ARGS);
extern Datum pdb_dijkstra_turn_cost(PG_FUNCTION_ARGS);

/* astar.c */
extern Datum pdb_astar_path(PG_FUNCTION_ARGS);
extern Datum pdb_astar_distance(PG_FUNCTION_ARGS);

/* bellman_ford.c */
extern Datum pdb_bellman_ford(PG_FUNCTION_ARGS);
extern Datum pdb_has_negative_cycle(PG_FUNCTION_ARGS);

/* k_shortest_paths.c */
extern Datum pdb_k_shortest_paths(PG_FUNCTION_ARGS);
extern Datum pdb_k_shortest_distances(PG_FUNCTION_ARGS);

/* random_walk.c */
extern Datum pdb_random_walk(PG_FUNCTION_ARGS);
extern Datum pdb_random_walk_batch(PG_FUNCTION_ARGS);

/* random_walk_restart.c */
extern Datum pdb_random_walk_restart(PG_FUNCTION_ARGS);
extern Datum pdb_personalized_pagerank(PG_FUNCTION_ARGS);

/* graph_traversal.c */
extern Datum dfs_traversal_pg(PG_FUNCTION_ARGS);
extern Datum bfs_traversal_pg(PG_FUNCTION_ARGS);
extern Datum bfs_traversal_batched_pg(PG_FUNCTION_ARGS);
extern Datum find_shortest_path_pg(PG_FUNCTION_ARGS);

/* graph_traversal_filtered.c */
extern Datum pdb_bfs_filtered_pg(PG_FUNCTION_ARGS);
extern Datum pdb_dfs_filtered_pg(PG_FUNCTION_ARGS);
extern Datum pdb_dijkstra_jsonb_weight(PG_FUNCTION_ARGS);

/* floyd_warshall.c */
extern Datum pdb_floyd_warshall(PG_FUNCTION_ARGS);
extern Datum pdb_graph_eccentricity(PG_FUNCTION_ARGS);

/* avg_path_length.c */
extern Datum pdb_avg_path_length(PG_FUNCTION_ARGS);
extern Datum pdb_global_efficiency(PG_FUNCTION_ARGS);
extern Datum pdb_small_world_metrics(PG_FUNCTION_ARGS);

/* path_analysis.c */
extern Datum pdb_node_eccentricity(PG_FUNCTION_ARGS);
extern Datum pdb_path_count(PG_FUNCTION_ARGS);

/* widest_path.c */
extern Datum pdb_widest_path(PG_FUNCTION_ARGS);
extern Datum pdb_widest_path_width(PG_FUNCTION_ARGS);

#endif /* PLEXARIDB_TRAVERSAL_H */
