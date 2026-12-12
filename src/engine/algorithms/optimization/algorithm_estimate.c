/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Algorithm Cost Estimator
 * ========================
 * Predict memory and time cost before running expensive graph algorithms.
 *
 * Two SQL functions:
 *   pdb_estimate(algorithm_name TEXT) → single row with detailed estimate
 *   pdb_estimate_all()               → one row per algorithm catalog entry
 *
 * Uses current graph size (node/edge count) to compute estimates.
 * No data is loaded — only COUNT(*) queries are issued.
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/memutils.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include "utils/tuplestore.h"

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */

#include <string.h>
#include <ctype.h>
#include <math.h>

PG_FUNCTION_INFO_V1(pdb_estimate);
PG_FUNCTION_INFO_V1(pdb_estimate_all);

/* ----------------------------------------------------------------
 * Enums
 * ---------------------------------------------------------------- */

typedef enum {
    MEM_V,          /* O(V)       — linear arrays                     */
    MEM_V_PLUS_E,   /* O(V + E)   — adjacency list representation    */
    MEM_V2,         /* O(V^2)     — distance/similarity matrix       */
    MEM_V3,         /* O(V^3)     — all-pairs with intermediates     */
    MEM_2V          /* O(2^V)     — exponential (clique, etc.)       */
} ComplexityClass;

typedef enum {
    TIME_V,         /* O(V)                                           */
    TIME_V_PLUS_E,  /* O(V + E)                                       */
    TIME_V2,        /* O(V^2)                                         */
    TIME_V3,        /* O(V^3)                                         */
    TIME_V2_LOG,    /* O(V^2 log V)                                   */
    TIME_2V         /* O(2^V)                                         */
} TimeClass;

typedef enum {
    CAT_TRAVERSAL,
    CAT_CENTRALITY,
    CAT_COMMUNITY,
    CAT_PATHFINDING,
    CAT_SIMILARITY,
    CAT_STRUCTURE,
    CAT_FLOW,
    CAT_SPECTRAL,
    CAT_ADVANCED
} AlgorithmCategory;

/* ----------------------------------------------------------------
 * Algorithm metadata
 * ---------------------------------------------------------------- */

typedef struct {
    const char         *name;           /* lookup key (lowercase)      */
    const char         *display_name;   /* human-readable              */
    ComplexityClass     mem_class;
    TimeClass           time_class;
    int                 num_matrices;   /* how many V-sized arrays     */
    int                 elem_bytes;     /* sizeof element              */
    AlgorithmCategory   category;
    const char         *alternative;    /* cheaper suggestion or NULL  */
} AlgorithmMeta;

static const char *
category_name(AlgorithmCategory cat)
{
    switch (cat) {
        case CAT_TRAVERSAL:   return "Traversal";
        case CAT_CENTRALITY:  return "Centrality";
        case CAT_COMMUNITY:   return "Community Detection";
        case CAT_PATHFINDING: return "Pathfinding";
        case CAT_SIMILARITY:  return "Similarity";
        case CAT_STRUCTURE:   return "Structure";
        case CAT_FLOW:        return "Flow";
        case CAT_SPECTRAL:    return "Spectral";
        case CAT_ADVANCED:    return "Advanced";
    }
    return "Unknown";
}

static const char *
complexity_string(ComplexityClass mc, TimeClass tc)
{
    /* Build a combined string like "Memory: O(V+E), Time: O(V+E)" */
    static char buf[128];
    const char *mem_str, *time_str;

    switch (mc) {
        case MEM_V:        mem_str = "O(V)";     break;
        case MEM_V_PLUS_E: mem_str = "O(V+E)";   break;
        case MEM_V2:       mem_str = "O(V^2)";   break;
        case MEM_V3:       mem_str = "O(V^3)";   break;
        case MEM_2V:       mem_str = "O(2^V)";   break;
        default:           mem_str = "Unknown";   break;
    }
    switch (tc) {
        case TIME_V:        time_str = "O(V)";       break;
        case TIME_V_PLUS_E: time_str = "O(V+E)";     break;
        case TIME_V2:       time_str = "O(V^2)";     break;
        case TIME_V3:       time_str = "O(V^3)";     break;
        case TIME_V2_LOG:   time_str = "O(V^2 logV)"; break;
        case TIME_2V:       time_str = "O(2^V)";     break;
        default:            time_str = "Unknown";     break;
    }

    snprintf(buf, sizeof(buf), "Mem %s, Time %s", mem_str, time_str);
    return buf;
}

/* ----------------------------------------------------------------
 * Static algorithm catalog: one entry per name, aliases included
 * ---------------------------------------------------------------- */

static const AlgorithmMeta algorithm_catalog[] = {
    /* ---- Traversal ---- */
    {"bfs",                     "BFS Traversal",                MEM_V_PLUS_E, TIME_V_PLUS_E, 1, 4,  CAT_TRAVERSAL,   NULL},
    {"dfs",                     "DFS Traversal",                MEM_V_PLUS_E, TIME_V_PLUS_E, 1, 4,  CAT_TRAVERSAL,   NULL},
    {"bfs_traversal",           "BFS Traversal",                MEM_V_PLUS_E, TIME_V_PLUS_E, 1, 4,  CAT_TRAVERSAL,   NULL},
    {"dfs_traversal",           "DFS Traversal",                MEM_V_PLUS_E, TIME_V_PLUS_E, 1, 4,  CAT_TRAVERSAL,   NULL},
    {"random_walk",             "Random Walk",                  MEM_V,        TIME_V,        1, 4,  CAT_TRAVERSAL,   NULL},
    {"random_walk_restart",     "Random Walk with Restart",     MEM_V,        TIME_V2,       2, 8,  CAT_TRAVERSAL,   "random_walk"},
    {"topological_sort",        "Topological Sort",             MEM_V_PLUS_E, TIME_V_PLUS_E, 1, 4,  CAT_TRAVERSAL,   NULL},

    /* ---- Pathfinding ---- */
    {"shortest_path",           "Shortest Path (BFS)",          MEM_V_PLUS_E, TIME_V_PLUS_E, 2, 4,  CAT_PATHFINDING, NULL},
    {"dijkstra",                "Dijkstra",                     MEM_V,        TIME_V2_LOG,   2, 8,  CAT_PATHFINDING, NULL},
    {"astar",                   "A* Search",                    MEM_V,        TIME_V2_LOG,   2, 8,  CAT_PATHFINDING, NULL},
    {"bellman_ford",            "Bellman-Ford",                 MEM_V,        TIME_V2,       2, 8,  CAT_PATHFINDING, "dijkstra"},
    {"floyd_warshall",          "Floyd-Warshall",               MEM_V2,       TIME_V3,       1, 4,  CAT_PATHFINDING, "dijkstra"},
    {"widest_path",             "Widest Path",                  MEM_V,        TIME_V2_LOG,   2, 8,  CAT_PATHFINDING, NULL},
    {"k_shortest_paths",        "K Shortest Paths",             MEM_V,        TIME_V2_LOG,   3, 8,  CAT_PATHFINDING, "dijkstra"},
    {"avg_path_length",         "Average Path Length",          MEM_V2,       TIME_V3,       1, 8,  CAT_PATHFINDING, NULL},
    {"graph_diameter",          "Graph Diameter",               MEM_V2,       TIME_V3,       1, 4,  CAT_PATHFINDING, NULL},
    {"distance_distribution",   "Distance Distribution",        MEM_V2,       TIME_V3,       1, 4,  CAT_PATHFINDING, NULL},

    /* ---- Centrality ---- */
    {"pagerank",                "PageRank",                     MEM_V,        TIME_V_PLUS_E, 2, 8,  CAT_CENTRALITY,  NULL},
    {"betweenness_centrality",  "Betweenness Centrality",       MEM_V2,       TIME_V3,       2, 8,  CAT_CENTRALITY,  "approx_centrality"},
    {"closeness_centrality",    "Closeness Centrality",         MEM_V2,       TIME_V3,       1, 8,  CAT_CENTRALITY,  "harmonic_centrality"},
    {"eigenvector_centrality",  "Eigenvector Centrality",       MEM_V,        TIME_V_PLUS_E, 2, 8,  CAT_CENTRALITY,  NULL},
    {"katz_centrality",         "Katz Centrality",              MEM_V,        TIME_V_PLUS_E, 2, 8,  CAT_CENTRALITY,  NULL},
    {"harmonic_centrality",     "Harmonic Centrality",          MEM_V,        TIME_V2,       1, 8,  CAT_CENTRALITY,  NULL},
    {"hits",                    "HITS (Hubs & Authorities)",    MEM_V,        TIME_V_PLUS_E, 4, 8,  CAT_CENTRALITY,  NULL},
    {"article_rank",            "ArticleRank",                  MEM_V,        TIME_V_PLUS_E, 2, 8,  CAT_CENTRALITY,  NULL},
    {"degree_centrality",       "Degree Centrality",            MEM_V,        TIME_V_PLUS_E, 1, 4,  CAT_CENTRALITY,  NULL},
    {"centrality_ranking",      "Centrality Ranking",           MEM_V,        TIME_V_PLUS_E, 3, 8,  CAT_CENTRALITY,  NULL},
    {"graph_centralization",    "Graph Centralization",         MEM_V,        TIME_V_PLUS_E, 1, 8,  CAT_CENTRALITY,  NULL},
    {"approx_centrality",       "Approximate Centrality",       MEM_V,        TIME_V_PLUS_E, 2, 8,  CAT_CENTRALITY,  NULL},

    /* ---- Community Detection ---- */
    {"louvain",                 "Louvain Communities",          MEM_V_PLUS_E, TIME_V_PLUS_E, 2, 4,  CAT_COMMUNITY,   NULL},
    {"leiden",                  "Leiden Communities",           MEM_V_PLUS_E, TIME_V_PLUS_E, 2, 4,  CAT_COMMUNITY,   NULL},
    {"louvain_communities",     "Louvain Communities",          MEM_V_PLUS_E, TIME_V_PLUS_E, 2, 4,  CAT_COMMUNITY,   NULL},
    {"leiden_communities",      "Leiden Communities",           MEM_V_PLUS_E, TIME_V_PLUS_E, 2, 4,  CAT_COMMUNITY,   NULL},
    {"label_propagation",       "Label Propagation",            MEM_V,        TIME_V_PLUS_E, 1, 4,  CAT_COMMUNITY,   NULL},
    {"connected_components",    "Connected Components",         MEM_V,        TIME_V_PLUS_E, 1, 4,  CAT_COMMUNITY,   NULL},
    {"strongly_connected_components", "Strongly Connected Components", MEM_V_PLUS_E, TIME_V_PLUS_E, 2, 4, CAT_COMMUNITY, NULL},
    {"k_core",                  "K-Core Decomposition",         MEM_V_PLUS_E, TIME_V_PLUS_E, 1, 4,  CAT_COMMUNITY,   NULL},
    {"overlap_communities",     "Overlapping Communities",      MEM_V_PLUS_E, TIME_V2,       2, 4,  CAT_COMMUNITY,   "label_propagation"},
    {"clique_percolation",      "Clique Percolation",           MEM_V_PLUS_E, TIME_2V,       2, 4,  CAT_COMMUNITY,   "louvain"},
    {"community_quality",       "Community Quality",            MEM_V,        TIME_V_PLUS_E, 2, 8,  CAT_COMMUNITY,   NULL},
    {"modularity",              "Modularity",                   MEM_V_PLUS_E, TIME_V_PLUS_E, 1, 8,  CAT_COMMUNITY,   NULL},
    {"core_periphery",          "Core-Periphery Detection",     MEM_V,        TIME_V2,       2, 4,  CAT_COMMUNITY,   NULL},
    {"community_bridges",       "Community Bridge Detection",   MEM_V_PLUS_E, TIME_V_PLUS_E, 2, 4,  CAT_COMMUNITY,   NULL},
    {"role_extraction",         "Structural Role Extraction",   MEM_V2,       TIME_V2,       1, 8,  CAT_COMMUNITY,   NULL},

    /* ---- Similarity ---- */
    {"jaccard_similarity",      "Jaccard Similarity",           MEM_V,        TIME_V2,       1, 8,  CAT_SIMILARITY,  NULL},
    {"cosine_similarity",       "Cosine Similarity",            MEM_V,        TIME_V2,       1, 8,  CAT_SIMILARITY,  NULL},
    {"pearson_similarity",      "Pearson Similarity",           MEM_V,        TIME_V2,       1, 8,  CAT_SIMILARITY,  NULL},
    {"adamic_adar",             "Adamic-Adar Index",            MEM_V,        TIME_V2,       1, 8,  CAT_SIMILARITY,  NULL},
    {"common_neighbors",        "Common Neighbors",             MEM_V,        TIME_V2,       1, 4,  CAT_SIMILARITY,  NULL},
    {"resource_allocation",     "Resource Allocation",          MEM_V,        TIME_V2,       1, 8,  CAT_SIMILARITY,  NULL},
    {"preferential_attachment", "Preferential Attachment",       MEM_V,        TIME_V,        1, 8,  CAT_SIMILARITY,  NULL},
    {"simrank",                 "SimRank",                      MEM_V2,       TIME_V3,       1, 8,  CAT_SIMILARITY,  "jaccard_similarity"},
    {"node_similarity_matrix",  "Node Similarity Matrix",       MEM_V2,       TIME_V3,       1, 8,  CAT_SIMILARITY,  "jaccard_similarity"},
    {"link_prediction",         "Link Prediction",              MEM_V,        TIME_V2,       2, 8,  CAT_SIMILARITY,  NULL},
    {"neighbor_overlap",        "Neighbor Overlap",             MEM_V,        TIME_V2,       1, 8,  CAT_SIMILARITY,  NULL},
    {"vertex_similarity",       "Vertex Similarity",            MEM_V,        TIME_V2,       1, 8,  CAT_SIMILARITY,  NULL},
    {"graph_similarity",        "Graph Similarity",             MEM_V2,       TIME_V3,       1, 8,  CAT_SIMILARITY,  NULL},

    /* ---- Structure ---- */
    {"triangle_count",          "Triangle Count",               MEM_V_PLUS_E, TIME_V2,       1, 4,  CAT_STRUCTURE,   NULL},
    {"clustering_coefficient",  "Clustering Coefficient",       MEM_V_PLUS_E, TIME_V2,       1, 8,  CAT_STRUCTURE,   NULL},
    {"clique_detection",        "Clique Detection",             MEM_2V,       TIME_2V,       0, 0,  CAT_STRUCTURE,   "k_core"},
    {"bridges_articulation",    "Bridges & Articulation",       MEM_V_PLUS_E, TIME_V_PLUS_E, 3, 4,  CAT_STRUCTURE,   NULL},
    {"bipartite",               "Bipartite Check",              MEM_V,        TIME_V_PLUS_E, 1, 4,  CAT_STRUCTURE,   NULL},
    {"eulerian",                "Eulerian Path/Circuit",        MEM_V_PLUS_E, TIME_V_PLUS_E, 2, 4,  CAT_STRUCTURE,   NULL},
    {"graph_coloring",          "Graph Coloring",               MEM_V,        TIME_V2,       1, 4,  CAT_STRUCTURE,   NULL},
    {"cycle_detection",         "Cycle Detection",              MEM_V,        TIME_V_PLUS_E, 1, 4,  CAT_STRUCTURE,   NULL},
    {"biconnected_components",  "Biconnected Components",       MEM_V_PLUS_E, TIME_V_PLUS_E, 3, 4,  CAT_STRUCTURE,   NULL},
    {"chordal",                 "Chordal Graph Check",          MEM_V,        TIME_V_PLUS_E, 1, 4,  CAT_STRUCTURE,   NULL},
    {"planarity",               "Planarity Test",               MEM_V_PLUS_E, TIME_V_PLUS_E, 2, 4,  CAT_STRUCTURE,   NULL},
    {"tree_recognition",        "Tree Recognition",             MEM_V,        TIME_V_PLUS_E, 1, 4,  CAT_STRUCTURE,   NULL},
    {"graph_isomorphism",       "Graph Isomorphism",            MEM_V2,       TIME_2V,       1, 4,  CAT_STRUCTURE,   NULL},
    {"assortativity",           "Assortativity",                MEM_V,        TIME_V_PLUS_E, 2, 8,  CAT_STRUCTURE,   NULL},
    {"reciprocity",             "Reciprocity",                  MEM_V,        TIME_V_PLUS_E, 1, 4,  CAT_STRUCTURE,   NULL},
    {"graph_density",           "Graph Density",                MEM_V,        TIME_V,        0, 0,  CAT_STRUCTURE,   NULL},
    {"rich_club",               "Rich Club Coefficient",        MEM_V,        TIME_V_PLUS_E, 2, 4,  CAT_STRUCTURE,   NULL},
    {"structural_holes",        "Structural Holes",             MEM_V,        TIME_V2,       2, 8,  CAT_STRUCTURE,   NULL},
    {"local_efficiency",        "Local Efficiency",             MEM_V,        TIME_V2,       1, 8,  CAT_STRUCTURE,   NULL},
    {"motif_counting",          "Motif Counting",               MEM_V_PLUS_E, TIME_V2,       2, 4,  CAT_STRUCTURE,   NULL},
    {"graphlet_counting",       "Graphlet Counting",            MEM_V_PLUS_E, TIME_V2,       2, 4,  CAT_STRUCTURE,   NULL},
    {"degree_sequence",         "Degree Sequence",              MEM_V,        TIME_V_PLUS_E, 1, 4,  CAT_STRUCTURE,   NULL},
    {"graph_complement",        "Graph Complement",             MEM_V2,       TIME_V2,       1, 1,  CAT_STRUCTURE,   NULL},
    {"graph_union",             "Graph Union",                  MEM_V_PLUS_E, TIME_V_PLUS_E, 1, 4,  CAT_STRUCTURE,   NULL},
    {"neighborhood_diversity",  "Neighborhood Diversity",       MEM_V2,       TIME_V2,       1, 4,  CAT_STRUCTURE,   NULL},
    {"graph_boundary",          "Graph Boundary Detection",     MEM_V,        TIME_V_PLUS_E, 2, 4,  CAT_STRUCTURE,   NULL},

    /* ---- Flow ---- */
    {"max_flow",                "Max Flow (Ford-Fulkerson)",    MEM_V2,       TIME_V3,       1, 4,  CAT_FLOW,        NULL},
    {"minimum_spanning_tree",   "Minimum Spanning Tree",        MEM_V_PLUS_E, TIME_V2_LOG,   1, 8,  CAT_FLOW,        NULL},
    {"vertex_cover",            "Vertex Cover",                 MEM_V,        TIME_2V,       1, 1,  CAT_FLOW,        "k_core"},
    {"independent_set",         "Independent Set",              MEM_V,        TIME_2V,       1, 1,  CAT_FLOW,        "k_core"},
    {"bipartite_matching",      "Bipartite Matching",           MEM_V2,       TIME_V3,       1, 4,  CAT_FLOW,        NULL},
    {"dominating_set",          "Dominating Set",               MEM_V,        TIME_2V,       1, 1,  CAT_FLOW,        NULL},
    {"steiner_tree",            "Steiner Tree",                 MEM_V2,       TIME_2V,       1, 8,  CAT_FLOW,        "minimum_spanning_tree"},
    {"tsp",                     "Traveling Salesman",           MEM_2V,       TIME_2V,       0, 0,  CAT_FLOW,        NULL},
    {"feedback_sets",           "Feedback Sets",                MEM_V_PLUS_E, TIME_2V,       1, 4,  CAT_FLOW,        NULL},
    {"vertex_connectivity",     "Vertex Connectivity",          MEM_V2,       TIME_V3,       1, 4,  CAT_FLOW,        NULL},
    {"network_flow_ext",        "Network Flow (Extended)",      MEM_V2,       TIME_V3,       1, 8,  CAT_FLOW,        NULL},
    {"flow_analysis",           "Flow Analysis",                MEM_V2,       TIME_V3,       1, 8,  CAT_FLOW,        NULL},

    /* ---- Spectral ---- */
    {"spectral",                "Spectral Analysis",            MEM_V2,       TIME_V3,       2, 8,  CAT_SPECTRAL,    NULL},
    {"spectral_clustering",     "Spectral Clustering",          MEM_V2,       TIME_V3,       2, 8,  CAT_SPECTRAL,    "louvain"},
    {"graph_polynomials",       "Graph Polynomials",            MEM_V2,       TIME_V3,       1, 8,  CAT_SPECTRAL,    NULL},
    {"graph_wavelets",          "Graph Wavelets",               MEM_V2,       TIME_V3,       2, 8,  CAT_SPECTRAL,    NULL},
    {"diffusion_kernel",        "Diffusion Kernels",            MEM_V2,       TIME_V3,       1, 8,  CAT_SPECTRAL,    NULL},

    /* ---- Advanced ---- */
    {"influence_maximization",  "Influence Maximization",       MEM_V,        TIME_V2,       2, 4,  CAT_ADVANCED,    NULL},
    {"influence_propagation",   "Influence Propagation",        MEM_V,        TIME_V_PLUS_E, 2, 8,  CAT_ADVANCED,    NULL},
    {"network_resilience",      "Network Resilience",           MEM_V_PLUS_E, TIME_V2,       2, 4,  CAT_ADVANCED,    NULL},
    {"network_robustness",      "Network Robustness",           MEM_V_PLUS_E, TIME_V2,       2, 4,  CAT_ADVANCED,    NULL},
    {"graph_partition",         "Graph Partition",              MEM_V_PLUS_E, TIME_V2,       2, 4,  CAT_ADVANCED,    NULL},
    {"transitive_closure",      "Transitive Closure",           MEM_V2,       TIME_V3,       1, 1,  CAT_ADVANCED,    NULL},
    {"graph_condensation",      "Graph Condensation",           MEM_V_PLUS_E, TIME_V_PLUS_E, 2, 4,  CAT_ADVANCED,    NULL},
    {"graph_sampling",          "Graph Sampling",               MEM_V,        TIME_V_PLUS_E, 1, 4,  CAT_ADVANCED,    NULL},
    {"graph_sparsification",    "Graph Sparsification",         MEM_V_PLUS_E, TIME_V_PLUS_E, 1, 8,  CAT_ADVANCED,    NULL},
    {"graph_coarsening",        "Graph Coarsening",             MEM_V_PLUS_E, TIME_V_PLUS_E, 2, 4,  CAT_ADVANCED,    NULL},
    {"percolation",             "Percolation",                  MEM_V,        TIME_V_PLUS_E, 1, 4,  CAT_ADVANCED,    NULL},
    {"graph_decomposition",     "Graph Decomposition",          MEM_V_PLUS_E, TIME_V_PLUS_E, 2, 4,  CAT_ADVANCED,    NULL},
    {"node_embedding",          "Node Embedding",               MEM_V,        TIME_V2,       2, 8,  CAT_ADVANCED,    NULL},
    {"node2vec",                "Node2Vec",                     MEM_V,        TIME_V2,       2, 8,  CAT_ADVANCED,    "node_embedding"},
    {"knn_graph",               "KNN Graph",                    MEM_V2,       TIME_V2,       1, 8,  CAT_ADVANCED,    NULL},
    {"graph_kernel",            "Graph Kernel",                 MEM_V2,       TIME_V3,       1, 8,  CAT_ADVANCED,    NULL},
    {"graph_entropy",           "Graph Entropy",                MEM_V,        TIME_V_PLUS_E, 1, 8,  CAT_ADVANCED,    NULL},
    {"network_signature",       "Network Signature",            MEM_V,        TIME_V_PLUS_E, 2, 8,  CAT_ADVANCED,    NULL},
    {"network_diffusion",       "Network Diffusion",            MEM_V,        TIME_V_PLUS_E, 2, 8,  CAT_ADVANCED,    NULL},
    {"graph_transform",         "Graph Transform",              MEM_V_PLUS_E, TIME_V_PLUS_E, 1, 4,  CAT_ADVANCED,    NULL},
    {"structural_features",     "Structural Features",          MEM_V,        TIME_V2,       3, 8,  CAT_ADVANCED,    NULL},
    {"edge_scoring",            "Edge Scoring",                 MEM_V_PLUS_E, TIME_V_PLUS_E, 2, 8,  CAT_ADVANCED,    NULL},
    {"graph_matching",          "Graph Matching",               MEM_V2,       TIME_V3,       1, 4,  CAT_ADVANCED,    NULL},
    {"graph_generators",        "Graph Generators",             MEM_V_PLUS_E, TIME_V_PLUS_E, 0, 0,  CAT_ADVANCED,    NULL},
    {"subgraph",                "Subgraph Extraction",          MEM_V_PLUS_E, TIME_V_PLUS_E, 1, 4,  CAT_ADVANCED,    NULL},
    {"graph_compression",       "Graph Compression",            MEM_V_PLUS_E, TIME_V_PLUS_E, 2, 4,  CAT_ADVANCED,    NULL},
    {"temporal_graph",          "Temporal Graph",               MEM_V_PLUS_E, TIME_V_PLUS_E, 2, 8,  CAT_ADVANCED,    NULL},
    {"hypergraph",              "Hypergraph",                   MEM_V_PLUS_E, TIME_V_PLUS_E, 2, 4,  CAT_ADVANCED,    NULL},
    {"clustering_comparison",   "Clustering Comparison",        MEM_V,        TIME_V,        2, 4,  CAT_ADVANCED,    NULL},
    {"edge_coloring",           "Edge Coloring",                MEM_V_PLUS_E, TIME_V2,       1, 4,  CAT_ADVANCED,    NULL},
    {"edge_metrics",            "Edge Metrics",                 MEM_V_PLUS_E, TIME_V_PLUS_E, 1, 8,  CAT_ADVANCED,    NULL},
    {"dag_analysis",            "DAG Analysis",                 MEM_V_PLUS_E, TIME_V_PLUS_E, 2, 4,  CAT_ADVANCED,    NULL},
    {"weighted_graph",          "Weighted Graph Operations",    MEM_V_PLUS_E, TIME_V_PLUS_E, 1, 8,  CAT_ADVANCED,    NULL},
    {"graph_metrics",           "Graph Metrics",                MEM_V,        TIME_V_PLUS_E, 2, 8,  CAT_ADVANCED,    NULL},
    {"path_analysis",           "Path Analysis",                MEM_V,        TIME_V2,       2, 4,  CAT_ADVANCED,    NULL},
    {"network_hierarchy",       "Network Hierarchy",            MEM_V,        TIME_V_PLUS_E, 2, 4,  CAT_ADVANCED,    NULL},
    {"network_motifs",          "Network Motifs",               MEM_V_PLUS_E, TIME_V2,       2, 4,  CAT_ADVANCED,    NULL},
    {"embedding_quality",       "Embedding Quality",            MEM_V,        TIME_V_PLUS_E, 2, 8,  CAT_ADVANCED,    NULL},
    {"graph_curvature",         "Graph Curvature (Ricci)",      MEM_V_PLUS_E, TIME_V2,       2, 8,  CAT_ADVANCED,    NULL},
    {"persistence_homology",    "Persistent Homology",          MEM_V2,       TIME_V3,       1, 8,  CAT_ADVANCED,    NULL},
    {"graph_symmetry",          "Graph Symmetry",               MEM_V2,       TIME_2V,       1, 4,  CAT_ADVANCED,    NULL},

    /* Statistics */
    {"graph_stats",             "Graph Summary Statistics",     MEM_V_PLUS_E, TIME_V_PLUS_E, 2, 4,  CAT_STRUCTURE,   NULL},
    {"graph_summary",           "Graph Summary",                MEM_V_PLUS_E, TIME_V_PLUS_E, 2, 4,  CAT_STRUCTURE,   NULL},
    {"degree_distribution",     "Degree Distribution",          MEM_V,        TIME_V_PLUS_E, 2, 4,  CAT_STRUCTURE,   NULL},
};

#define CATALOG_SIZE (sizeof(algorithm_catalog) / sizeof(algorithm_catalog[0]))

/* ----------------------------------------------------------------
 * Helpers
 * ---------------------------------------------------------------- */

/* Convert a string to lowercase in-place (on a palloc'd copy) */
static char *
str_to_lower(const char *src)
{
    int   len = strlen(src);
    char *dst = palloc(len + 1);
    int   i;

    for (i = 0; i < len; i++)
        dst[i] = (char) tolower((unsigned char) src[i]);
    dst[len] = '\0';
    return dst;
}

/*
 * Fuzzy lookup: case-insensitive, strips "pdb_" prefix, tries substring match.
 * Returns index into algorithm_catalog, or -1 if not found.
 */
static int
find_algorithm(const char *raw_name)
{
    char  *lower;
    const char *search;
    int    i;
    size_t slen;

    lower = str_to_lower(raw_name);

    /* Strip "pdb_" prefix if present */
    if (strncmp(lower, "pdb_", 4) == 0)
        search = lower + 4;
    else
        search = lower;

    slen = strlen(search);

    /* Exact match first */
    for (i = 0; i < (int) CATALOG_SIZE; i++) {
        if (strcmp(search, algorithm_catalog[i].name) == 0) {
            pfree(lower);
            return i;
        }
    }

    /* Substring / prefix match */
    for (i = 0; i < (int) CATALOG_SIZE; i++) {
        if (strstr(algorithm_catalog[i].name, search) != NULL) {
            pfree(lower);
            return i;
        }
    }

    /* Try matching against display name (case-insensitive substring) */
    for (i = 0; i < (int) CATALOG_SIZE; i++) {
        char *disp_lower = str_to_lower(algorithm_catalog[i].display_name);
        bool found = (strstr(disp_lower, search) != NULL);
        CHECK_FOR_INTERRUPTS();
        pfree(disp_lower);
        if (found) {
            pfree(lower);
            return i;
        }
    }

    /* Partial match: search string is prefix of catalog name */
    for (i = 0; i < (int) CATALOG_SIZE; i++) {
        if (strncmp(algorithm_catalog[i].name, search, slen) == 0) {
            pfree(lower);
            return i;
        }
    }

    pfree(lower);
    return -1;
}

/*
 * Query current graph size via SPI.
 * Caller must have an active SPI connection.
 */
static void
get_graph_size(int64 *node_count, int64 *edge_count)
{
    int ret;
    int gid = get_current_graph_id();
    StringInfoData q;

    *node_count = 0;
    *edge_count = 0;

    initStringInfo(&q);
    appendStringInfoString(&q,
        "SELECT COUNT(*) FROM pdb_nodes n ");
    pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
    ret = SPI_execute(q.data, true, 0);
    pfree(q.data);
    if (ret == SPI_OK_SELECT && SPI_processed > 0) {
        bool isnull;
        *node_count = DatumGetInt64(
            SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull));
    }

    initStringInfo(&q);
    appendStringInfoString(&q,
        "SELECT COUNT(*) FROM pdb_edges e ");
    pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
    ret = SPI_execute(q.data, true, 0);
    pfree(q.data);
    if (ret == SPI_OK_SELECT && SPI_processed > 0) {
        bool isnull;
        *edge_count = DatumGetInt64(
            SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull));
    }
}

/*
 * Estimate memory in bytes.
 */
static uint64
estimate_memory(const AlgorithmMeta *algo, int64 V, int64 E)
{
    uint64 mem = 0;

    switch (algo->mem_class) {
        case MEM_V:
            mem = (uint64) algo->num_matrices * (uint64) V * (uint64) algo->elem_bytes;
            break;
        case MEM_V_PLUS_E:
            mem = (uint64) V * 16 + (uint64) E * 16;
            break;
        case MEM_V2:
            mem = (uint64) algo->num_matrices * (uint64) V * (uint64) V * (uint64) algo->elem_bytes;
            break;
        case MEM_V3:
            mem = (uint64) algo->num_matrices * (uint64) V * (uint64) V * (uint64) V * (uint64) algo->elem_bytes;
            break;
        case MEM_2V:
            if (V > 30)
                mem = (uint64) 1ULL << 30;  /* cap at ~1 billion */
            else
                mem = ((uint64) 1ULL << V) * Max(algo->elem_bytes, 1);
            break;
    }

    /* Minimum 1 KB for overhead */
    if (mem < 1024)
        mem = 1024;

    return mem;
}

/*
 * Format byte count as human-readable string.
 */
static const char *
format_bytes(uint64 bytes)
{
    static char buf[64];

    if (bytes < 1024ULL)
        snprintf(buf, sizeof(buf), "%llu B", (unsigned long long) bytes);
    else if (bytes < 1024ULL * 1024)
        snprintf(buf, sizeof(buf), "%.1f KB", (double) bytes / 1024.0);
    else if (bytes < 1024ULL * 1024 * 1024)
        snprintf(buf, sizeof(buf), "%.1f MB", (double) bytes / (1024.0 * 1024.0));
    else if (bytes < 1024ULL * 1024 * 1024 * 1024)
        snprintf(buf, sizeof(buf), "%.2f GB", (double) bytes / (1024.0 * 1024.0 * 1024.0));
    else
        snprintf(buf, sizeof(buf), "%.2f TB", (double) bytes / (1024.0 * 1024.0 * 1024.0 * 1024.0));

    return buf;
}

/*
 * Estimate time category based on operations count.
 * Calibration: ~1e8 ops/sec (conservative for graph workloads).
 */
static const char *
estimate_time(const AlgorithmMeta *algo, int64 V, int64 E)
{
    double ops = 0;
    double seconds;

    switch (algo->time_class) {
        case TIME_V:
            ops = (double) V;
            break;
        case TIME_V_PLUS_E:
            ops = (double) V + (double) E;
            break;
        case TIME_V2:
            ops = (double) V * (double) V;
            break;
        case TIME_V3:
            ops = (double) V * (double) V * (double) V;
            break;
        case TIME_V2_LOG:
            ops = (double) V * (double) V * log2(Max(V, 2));
            break;
        case TIME_2V:
            if (V > 50)
                return "infeasible";
            ops = pow(2.0, (double) V);
            break;
    }

    seconds = ops / 1e8;

    if (seconds < 1.0)
        return "< 1 second";
    else if (seconds < 60.0)
        return "seconds";
    else if (seconds < 3600.0)
        return "minutes";
    else if (seconds < 86400.0)
        return "hours";
    else if (seconds < 86400.0 * 365)
        return "days";
    else
        return "infeasible";
}

/*
 * Build recommendation string.
 */
static char *
build_recommendation(const AlgorithmMeta *algo, int64 V, uint64 mem_bytes)
{
    StringInfoData buf;

    initStringInfo(&buf);

    if (mem_bytes > 10ULL * 1024 * 1024 * 1024)
        appendStringInfo(&buf, "WARNING: estimated memory > 10 GB. ");
    else if (mem_bytes > 1ULL * 1024 * 1024 * 1024)
        appendStringInfo(&buf, "Caution: estimated memory > 1 GB. ");

    if (algo->alternative && V > 10000) {
        appendStringInfo(&buf, "Consider '%s' for better scalability. ",
                         algo->alternative);
    }

    if (algo->mem_class == MEM_2V || algo->time_class == TIME_2V) {
        if (V > 25)
            appendStringInfo(&buf, "Exponential complexity - only feasible for small graphs (< 25 nodes). ");
    }

    if (algo->mem_class == MEM_V3 || algo->time_class == TIME_V3) {
        if (V > 5000)
            appendStringInfo(&buf, "Cubic complexity - may be slow for graphs > 5000 nodes. ");
    }

    if (buf.len == 0)
        appendStringInfoString(&buf, "OK");

    return buf.data;
}

/* ----------------------------------------------------------------
 * pdb_estimate(algorithm_name TEXT)
 *
 * Returns one row:
 *   (algorithm, category, nodes, edges, estimated_memory,
 *    estimated_time, complexity, recommendation)
 * ---------------------------------------------------------------- */
Datum
pdb_estimate(PG_FUNCTION_ARGS)
{
    ReturnSetInfo  *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    Tuplestorestate *tupstore;
    TupleDesc       tupdesc;
    MemoryContext   per_query_ctx;
    MemoryContext   oldcontext;
    text           *alg_text;
    char           *alg_name;
    int             idx;
    int64           node_count, edge_count;
    uint64          mem_bytes;
    const char     *time_est;
    char           *recommendation;
    Datum           values[8];
    bool            nulls[8];

    alg_text = PG_GETARG_TEXT_PP(0);
    alg_name = text_to_cstring(alg_text);

    /* Lookup algorithm */
    idx = find_algorithm(alg_name);
    if (idx < 0)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("unknown algorithm: \"%s\"", alg_name),
                 errhint("Use pdb_estimate_all() to see all available algorithms.")));

    /* Query graph size */
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    get_graph_size(&node_count, &edge_count);
    SPI_finish();

    /* Compute estimates */
    mem_bytes = estimate_memory(&algorithm_catalog[idx], node_count, edge_count);
    time_est = estimate_time(&algorithm_catalog[idx], node_count, edge_count);
    recommendation = build_recommendation(&algorithm_catalog[idx], node_count, mem_bytes);

    /* Set up tuplestore */
    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(8);
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "algorithm",          TEXTOID,  -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "category",           TEXTOID,  -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 3, "nodes",              INT8OID,  -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 4, "edges",              INT8OID,  -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 5, "estimated_memory",   TEXTOID,  -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 6, "estimated_time",     TEXTOID,  -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 7, "complexity",         TEXTOID,  -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 8, "recommendation",     TEXTOID,  -1, 0);
    tupdesc = BlessTupleDesc(tupdesc);

    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->returnMode = SFRM_Materialize;
    rsinfo->setResult = tupstore;
    rsinfo->setDesc = tupdesc;

    /* Build the single result row */
    memset(nulls, 0, sizeof(nulls));
    values[0] = CStringGetTextDatum(algorithm_catalog[idx].display_name);
    values[1] = CStringGetTextDatum(category_name(algorithm_catalog[idx].category));
    values[2] = Int64GetDatum(node_count);
    values[3] = Int64GetDatum(edge_count);
    values[4] = CStringGetTextDatum(format_bytes(mem_bytes));
    values[5] = CStringGetTextDatum(time_est);
    values[6] = CStringGetTextDatum(complexity_string(algorithm_catalog[idx].mem_class,
                                                       algorithm_catalog[idx].time_class));
    values[7] = CStringGetTextDatum(recommendation);

    tuplestore_putvalues(tupstore, tupdesc, values, nulls);

    pfree(recommendation);
    pfree(alg_name);

    MemoryContextSwitchTo(oldcontext);

    return (Datum) 0;
}

/* ----------------------------------------------------------------
 * pdb_estimate_all()
 *
 * Returns one row per catalog entry (deduped by display_name):
 *   (algorithm, category, estimated_memory, estimated_time,
 *    complexity, recommendation)
 * ---------------------------------------------------------------- */
Datum
pdb_estimate_all(PG_FUNCTION_ARGS)
{
    ReturnSetInfo  *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    Tuplestorestate *tupstore;
    TupleDesc       tupdesc;
    MemoryContext   per_query_ctx;
    MemoryContext   oldcontext;
    int64           node_count, edge_count;
    int             i;

    /* Track which display_names were already emitted to dedup aliases */
    const char    **seen_names;
    int             seen_count = 0;

    /* Query graph size */
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    get_graph_size(&node_count, &edge_count);
    SPI_finish();

    /* Set up tuplestore */
    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(6);
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "algorithm",          TEXTOID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "category",           TEXTOID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 3, "estimated_memory",   TEXTOID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 4, "estimated_time",     TEXTOID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 5, "complexity",         TEXTOID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 6, "recommendation",     TEXTOID, -1, 0);
    tupdesc = BlessTupleDesc(tupdesc);

    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->returnMode = SFRM_Materialize;
    rsinfo->setResult = tupstore;
    rsinfo->setDesc = tupdesc;

    seen_names = (const char **) palloc(CATALOG_SIZE * sizeof(const char *));

    for (i = 0; i < (int) CATALOG_SIZE; i++) {
        const AlgorithmMeta *algo = &algorithm_catalog[i];
        uint64      mem_bytes;
        const char *time_est;
        char       *recommendation;
        Datum       values[6];
        bool        nulls[6];
        bool        duplicate = false;
        int         j;
        CHECK_FOR_INTERRUPTS();

        /* Skip duplicate display names (aliases like bfs / bfs_traversal) */
        for (j = 0; j < seen_count; j++) {
            if (strcmp(seen_names[j], algo->display_name) == 0) {
                duplicate = true;
                break;
            }
        }
        if (duplicate)
            continue;

        seen_names[seen_count++] = algo->display_name;

        mem_bytes = estimate_memory(algo, node_count, edge_count);
        time_est = estimate_time(algo, node_count, edge_count);
        recommendation = build_recommendation(algo, node_count, mem_bytes);

        memset(nulls, 0, sizeof(nulls));
        values[0] = CStringGetTextDatum(algo->display_name);
        values[1] = CStringGetTextDatum(category_name(algo->category));
        values[2] = CStringGetTextDatum(format_bytes(mem_bytes));
        values[3] = CStringGetTextDatum(time_est);
        values[4] = CStringGetTextDatum(complexity_string(algo->mem_class, algo->time_class));
        values[5] = CStringGetTextDatum(recommendation);

        tuplestore_putvalues(tupstore, tupdesc, values, nulls);

        pfree(recommendation);
    }

    pfree(seen_names);

    MemoryContextSwitchTo(oldcontext);

    return (Datum) 0;
}
