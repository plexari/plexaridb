/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * graph_analytics.c — whole-graph algorithms callable from SQL
 *
 * PageRank (pdb_pagerank, pdb_pagerank_stream), betweenness, closeness and
 * degree centrality, triangle counts and clustering coefficients, and the
 * graph's diameter and radius.  Most functions answer from the graph store
 * when it is loaded and answers for the caller's snapshot, and otherwise
 * read pdb_nodes and pdb_edges through SPI (Server Programming Interface).
 * Where a function has both paths they compute the same formula, so they
 * return the same rows.  A caller that row security restricts is answered
 * by the SQL path, or by a store reader that applies the caller's
 * policies.
 *
 * The file also holds pdb_effective_memory_budget_mb(), the memory budget
 * the Cypher executor enforces, and its memory detection.
 */

#include "plexaridb.h"
#include "catalog/pg_type.h"
#include "funcapi.h"
#include "graphview.h"
#include "miscadmin.h"
#include <stdint.h>
#include <string.h>
#ifdef HAVE_OPENMP
#include <omp.h>
#endif
#include "utils/hsearch.h"
#include "common/hashfn.h"
#include "storage/lwlock.h"
#include "storage/shmem.h"
#include "storage/ipc.h"
#include "utils/timestamp.h"
#include "utils/guc.h"
#include "utils/memutils.h"
#include "access/xact.h"  /* For GetCurrentTransactionStartTimestamp */
#include "utils/acl.h"
#include <math.h>
#include <string.h>
#include <stdio.h>

/* PDB_TUPLESTORE_DONESTORING comes from plexaridb.h. */

/* Headers for reading total memory on macOS and Windows. */
#ifdef __APPLE__
#include <sys/types.h>
#include <sys/sysctl.h>
#elif defined(_WIN32)
#include <windows.h>
#endif

#include <sys/time.h>
#include <unistd.h>

/* OpenMP, when the compiler has it. */
#if defined(_OPENMP) && defined(__has_include)
  #if __has_include(<omp.h>)
    #include <omp.h>
    #define HAVE_OPENMP 1
  #endif
#elif defined(_OPENMP)
  #include <omp.h>
  #define HAVE_OPENMP 1
#endif

/*
 * USE_SIMD in this file means "AVX2 is available" — the intrinsics below
 * are all _mm256_* (x86-only). Force-disable on non-x86 even if the build
 * system defines USE_SIMD, so ARM/other arches fall through to scalar paths.
 */
#if defined(USE_SIMD) && !(defined(__x86_64__) || defined(_M_X64))
  #undef USE_SIMD
#endif

/* Every x86-64 build turns USE_SIMD on. */
#if !defined(USE_SIMD) && (defined(__x86_64__) || defined(_M_X64))
  #define USE_SIMD 1
  #define SIMD_AUTO_ENABLED 1
#endif

#ifdef USE_SIMD
#include <immintrin.h>  /* AVX2 SIMD intrinsics — x86 only */
#endif

/* POSIX headers for mmap(); not included on Windows. */
#ifndef _WIN32
#include <sys/mman.h>
#include <sys/stat.h>
#include <fcntl.h>
#endif

#include <limits.h>

/* Configuration parameters (GUCs) for the memory budget, registered in
 * src/runtime/guc/plexaridb_guc.c and set with SET plexaridb.<name>.
 */
extern int plexaridb_max_memory_mb;        /* the budget in MB; 0 detects it */
extern double plexaridb_memory_safety_factor; /* share of memory used */
extern bool plexaridb_respect_container_limits; /* cgroup limit */

/* The node count from which pdb_pagerank logs one more line; 0 computes it. */
extern int plexaridb_debug_threshold;

/* PageRank configuration */
#define DEFAULT_PAGERANK_DAMPING 0.85
#define DEFAULT_PAGERANK_ITERATIONS 50
#define PAGERANK_CONVERGENCE_THRESHOLD 0.0001


/* The settings optimize_for_graph() picks for a graph's size and density. */
typedef struct AdaptiveConfig {
    bool use_enterprise_cache;
    bool use_single_allocation;
    double convergence_multiplier;
    int min_iterations;
} AdaptiveConfig;

/*
 * Settings by node count and edge density.  pdb_pagerank calls this and
 * discards the result, so its only effect is the LOG lines it writes.
 */
static AdaptiveConfig optimize_for_graph(int32 node_count, int64 edge_count) {
    AdaptiveConfig config = {0};
    double edge_density = 0;
    size_t cache_memory;
    size_t memory_threshold;
    bool memory_feasible, size_beneficial, safe_from_overflow;
    size_t base_threshold;
    
    if (node_count <= 0 || edge_count < 0) {
        elog(LOG, "PlexariDB ADAPTIVE: Invalid parameters - using standard algorithm");
        return config; // all false and zero
    }
    
    // Density over n(n-1) possible edges, computed in double.
    if (node_count > 0) {
        if (node_count > 1) {
            double max_edges_approx = (double)node_count * (node_count - 1);
            edge_density = (max_edges_approx > 0) ? (double)edge_count / max_edges_approx : 0;
        }
    }
    
    // A cache of n*n flags, allowed when it fits the threshold below.
    cache_memory = (size_t)node_count * (size_t)node_count * sizeof(bool);
    
    /* The threshold grows with the node count: 2, 4 or 8 GB. */

    base_threshold = 2048UL * 1024UL * 1024UL;
    memory_threshold = base_threshold;
    
    if (node_count >= 50000) {
        memory_threshold = 8192UL * 1024UL * 1024UL;
        elog(LOG, "PlexariDB SCALE-ADAPTIVE: Very large graph - increased memory threshold to %zu GB", 
             memory_threshold / (1024*1024*1024));
    } else if (node_count >= 10000) {
        memory_threshold = 4096UL * 1024UL * 1024UL;
        elog(LOG, "PlexariDB SCALE-ADAPTIVE: Large graph - increased memory threshold to %zu GB", 
             memory_threshold / (1024*1024*1024));
    }
    
    /* The cache is chosen for 200 to 49,999 nodes when it fits. */
    memory_feasible = (cache_memory < memory_threshold);
    size_beneficial = (node_count >= 200);
    safe_from_overflow = (node_count < 50000);
    
    if (size_beneficial && memory_feasible && safe_from_overflow) {
        config.use_enterprise_cache = true;
        elog(LOG, "PlexariDB ADAPTIVE: Enterprise cache enabled (nodes=%d, memory=%zu MB, density=%.6f, forced=%s)", 
             node_count, cache_memory / (1024*1024), edge_density, 
             memory_feasible ? "no" : "yes");
    } else {
        config.use_enterprise_cache = false;
        elog(LOG, "PlexariDB ADAPTIVE: Standard algorithm (memory=%zu MB, threshold=%zu MB)", 
             cache_memory / (1024*1024), memory_threshold / (1024*1024));
    }
    
    // One allocation for the cache above 3,000 nodes.
    config.use_single_allocation = (node_count > 3000 && config.use_enterprise_cache);
    
    // Looser convergence and more minimum iterations for larger or
    // sparser graphs.
    if (node_count >= 50000) {
        config.convergence_multiplier = 10.0;
        config.min_iterations = 8;
        elog(LOG, "PlexariDB SCALE-ADAPTIVE: Very large graph convergence tuning (relaxed)");
    } else if (node_count >= 10000) {
        config.convergence_multiplier = 5.0;
        config.min_iterations = 6;
        elog(LOG, "PlexariDB SCALE-ADAPTIVE: Large graph convergence tuning (balanced)");
    } else if (edge_density > 0.1) {
        config.convergence_multiplier = 2.0;
        config.min_iterations = 2;
    } else if (edge_density < 0.01) {
        config.convergence_multiplier = 8.0;
        config.min_iterations = 5;
    } else {
        config.convergence_multiplier = 4.0;
        config.min_iterations = 3;
    }
    
    return config;
}

/* One node's PageRank score, for sorting. */
typedef struct PageRankResult
{
    int64 node_id;
    float8 pagerank_score;
} PageRankResult;

/* One node's centrality score, for sorting. */
typedef struct CentralityResult
{
    int64 node_id;
    float8 centrality_score;
} CentralityResult;

/* A hash table entry from a node id to its position in the node array. */
typedef struct NodeIndexEntry
{
    int64 node_id;      /* the hash key */
    int32 array_index;
} NodeIndexEntry;

/* The three memory settings above, read together. */
typedef struct ResourceLimits {
    int32 max_memory_mb;
    float memory_safety_factor;
    bool respect_container_limits;
} ResourceLimits;

static float8 *compute_pagerank_edge_centric_ultra(int64 *node_ids, int32 node_count,
                                                  float8 damping_factor, int32 max_iterations);
static int32 get_system_memory_mb(void);
static ResourceLimits get_effective_resource_limits(void);

static int cmp_int64(const void *a, const void *b);
static int64 *get_all_nodes(int32 *count);
static int compare_pagerank_desc(const void *a, const void *b);
static int compare_centrality_desc(const void *a, const void *b);


/* Returns total system memory in MB, from /proc/meminfo on Linux, sysctl
 * on macOS or GlobalMemoryStatusEx on Windows, with 4 GB when none
 * answers, clamped to between 512 MB and 128 GB.
 */
static int32
get_system_memory_mb(void)
{
    int32 memory_mb = 4096;
    
#ifdef __linux__
    FILE *meminfo = fopen("/proc/meminfo", "r");
    if (meminfo != NULL) {
        char line[256];
        while (fgets(line, sizeof(line), meminfo)) {
            if (strncmp(line, "MemTotal:", 9) == 0) {
                long memory_kb = 0;
                if (sscanf(line, "MemTotal: %ld kB", &memory_kb) == 1) {
                    memory_mb = (int32)(memory_kb / 1024);
                    break;
                }
            }
        }
        fclose(meminfo);
    }
#elif defined(__APPLE__)
    size_t size = sizeof(memory_mb);
    int64_t memory_bytes = 0;
    if (sysctlbyname("hw.memsize", &memory_bytes, &size, NULL, 0) == 0) {
        memory_mb = (int32)(memory_bytes / (1024 * 1024));
    }
#elif defined(_WIN32)
    MEMORYSTATUSEX statex;
    statex.dwLength = sizeof(statex);
    if (GlobalMemoryStatusEx(&statex)) {
        memory_mb = (int32)(statex.ullTotalPhys / (1024 * 1024));
    }
#endif
    
    if (memory_mb < 512) memory_mb = 512;
    if (memory_mb > 131072) memory_mb = 131072;
    
    return memory_mb;
}

/*
 * ===== PageRank size classes and timing profiles =====
 *
 * pdb_pagerank classifies the graph by node count, picks an algorithm kind
 * from fixed thresholds or from the times it recorded earlier in this
 * backend, and records how long the computation took.  The choice changes
 * only which timing field the time is recorded in and what is logged:
 * the SQL path always runs compute_pagerank_edge_centric_ultra().
 */

/* The timings recorded for one range of node counts, kept per backend as
 * an exponential moving average.
 */
typedef struct {
    int32 node_count_min;              /* the range this profile covers */
    int32 node_count_max;
    double avg_cache_build_time_ms;    /* time when classed as cached */
    double avg_direct_compute_time_ms; /* time when classed as direct */
    double cache_hit_ratio;            /* never set */
    double memory_efficiency;          /* never set */
    int32 sample_count;
    double confidence_score;          /* 0.1 after one sample, +0.1 each */
    TimestampTz last_updated;
} PerformanceProfile;

/* One profile per range of node counts. */
static PerformanceProfile performance_profiles[] = {
    {1, 100, 0.0, 0.0, 0.0, 0.0, 0, 0.0, 0},                    /* Small graphs */
    {101, 1000, 0.0, 0.0, 0.0, 0.0, 0, 0.0, 0},                 /* Medium graphs */
    {1001, 10000, 0.0, 0.0, 0.0, 0.0, 0, 0.0, 0},               /* Large graphs */
    {10001, 100000, 0.0, 0.0, 0.0, 0.0, 0, 0.0, 0},             /* Very large graphs */
    {100001, 1000000, 0.0, 0.0, 0.0, 0.0, 0, 0.0, 0},           /* Enterprise-scale graphs */
    {1000001, 10000000, 0.0, 0.0, 0.0, 0.0, 0, 0.0, 0},         /* High-volume graphs */
    {10000001, 50000000, 0.0, 0.0, 0.0, 0.0, 0, 0.0, 0},        /* Very high-volume graphs (streaming) */
    {50000001, 200000000, 0.0, 0.0, 0.0, 0.0, 0, 0.0, 0},       /* Extreme-volume graphs (approximate) */
    {200000001, 1000000000ULL, 0.0, 0.0, 0.0, 0.0, 0, 0.0, 0}   /* Distributed-scale graphs (guidance) */
};

#define PERFORMANCE_PROFILE_COUNT (sizeof(performance_profiles) / sizeof(PerformanceProfile))

/*
 * The algorithm kinds select_optimal_algorithm() names.  They are labels
 * for logging and for the cached-or-direct split; no kind has its own
 * implementation.
 */
typedef enum {
    ALGORITHM_SIMPLE,           /* n log2(n + 1) below 1,000 */
    ALGORITHM_CACHED,           /* the remaining case */
    ALGORITHM_MEMORY_EFFICIENT, /* estimated memory above 80% of available */
    ALGORITHM_PARALLEL,         /* density above 0.1 with four or more cores */
    ALGORITHM_ENTERPRISE,       /* more than 10,000 nodes */
    ALGORITHM_STREAMING,        /* 10 to 50 million nodes */
    ALGORITHM_APPROXIMATE,      /* 50 to 200 million nodes */
    ALGORITHM_DISTRIBUTED_REQUIRED  /* 200 million nodes or more */
} AlgorithmType;

/* The profile whose range holds node_count; the last one past them all. */
static PerformanceProfile *
get_performance_profile(int32 node_count)
{
    int32 i;
    for (i = 0; i < PERFORMANCE_PROFILE_COUNT; i++) {
        if (node_count >= performance_profiles[i].node_count_min && 
            node_count <= performance_profiles[i].node_count_max) {
            return &performance_profiles[i];
        }
    }
    return &performance_profiles[PERFORMANCE_PROFILE_COUNT - 1];
}

/* Fold one timing into the profile of its node count. */
static void
update_performance_profile(int32 node_count, double cache_time_ms, double direct_time_ms)
{
    PerformanceProfile *profile = get_performance_profile(node_count);
    
    /* Each new sample weighs 0.3 in the moving average. */
    double alpha = 0.3;
    
    if (profile->sample_count == 0) {
        profile->avg_cache_build_time_ms = cache_time_ms;
        profile->avg_direct_compute_time_ms = direct_time_ms;
        profile->confidence_score = 0.1;
    } else {
        profile->avg_cache_build_time_ms = 
            (1.0 - alpha) * profile->avg_cache_build_time_ms + alpha * cache_time_ms;
        profile->avg_direct_compute_time_ms = 
            (1.0 - alpha) * profile->avg_direct_compute_time_ms + alpha * direct_time_ms;
        
        profile->confidence_score = Min(1.0, profile->confidence_score + 0.1);
    }
    
    profile->sample_count++;
    profile->last_updated = GetCurrentTransactionStartTimestamp();
    
    elog(LOG, "PlexariDB: Performance profile updated - node_count=%d, cache_time=%.1fms, direct_time=%.1fms, confidence=%.2f", 
         node_count, profile->avg_cache_build_time_ms, profile->avg_direct_compute_time_ms, 
         profile->confidence_score);
}

/*
 * The algorithm kind for a graph, from fixed thresholds on node count,
 * density and an estimate of PageRank's memory against available memory.
 */
static AlgorithmType
select_optimal_algorithm(int32 node_count, int64 edge_count, int32 available_memory_mb, int32 cpu_cores)
{
    double graph_density = (edge_count > 0) ? (double)edge_count / ((double)node_count * (node_count - 1)) : 0.0;
    double complexity_factor = node_count * log2(node_count + 1);
    double memory_pressure = 0.0;
    
    /* Two score arrays, one int32 per edge and four per node. */
    size_t estimated_memory_bytes = 
        (size_t)node_count * sizeof(float8) * 2 +
        (size_t)edge_count * sizeof(int32) +
        (size_t)node_count * sizeof(int32) * 4;
    
    memory_pressure = (double)estimated_memory_bytes / ((double)available_memory_mb * 1024 * 1024);
    
    elog(LOG, "PlexariDB: Algorithm selection - nodes=%d, edges=%ld, density=%.6f, complexity=%.0f, memory_pressure=%.3f", 
         node_count, edge_count, graph_density, complexity_factor, memory_pressure);
    
    if (node_count >= 200000000) {
        elog(LOG, "PlexariDB: DISTRIBUTED_REQUIRED algorithm selected - node_count=%d exceeds single machine capacity", node_count);
        elog(LOG, "PlexariDB: Recommendation - Use distributed computing (Apache Spark GraphX, Neo4j Fabric) or cloud graph databases");
        return ALGORITHM_DISTRIBUTED_REQUIRED;
    } else if (node_count >= 50000000) {
        elog(LOG, "PlexariDB: APPROXIMATE algorithm selected - node_count=%d requires Monte Carlo sampling for performance", node_count);
        return ALGORITHM_APPROXIMATE;
    } else if (node_count >= 10000000) {
        elog(LOG, "PlexariDB: STREAMING algorithm selected - node_count=%d requires chunk-based processing", node_count);
        return ALGORITHM_STREAMING;
    } else if (complexity_factor < 1000) {
        return ALGORITHM_SIMPLE;
    } else if (memory_pressure > 0.8) {
        return ALGORITHM_MEMORY_EFFICIENT;
    } else if (graph_density > 0.1 && cpu_cores >= 4) {
        return ALGORITHM_PARALLEL;
    } else if (node_count > 10000) {
        return ALGORITHM_ENTERPRISE;
    } else {
        return ALGORITHM_CACHED;
    }
}

/*
 * The node count from which pdb_pagerank writes its closing LOG line:
 * plexaridb.debug_threshold when set, otherwise 100 * log2(n + 1) *
 * log2(memory in GB + 1), kept between sqrt(n) and n / 2.
 */
static int32
calculate_mathematical_debug_threshold(int32 node_count, int32 available_memory_mb)
{
    if (plexaridb_debug_threshold > 0) {
        return plexaridb_debug_threshold;
    }
    
    double log_nodes = log2(node_count + 1);
    double memory_gb = available_memory_mb / 1024.0;
    double log_memory = log2(memory_gb + 1);
    
    double base_threshold = 100.0 * log_nodes * log_memory;
    double adjusted_threshold = base_threshold;
    
    int32 min_threshold = (int32)sqrt(node_count);
    int32 max_threshold = node_count / 2;
    int32 final_threshold = (int32)Max(min_threshold, Min(adjusted_threshold, max_threshold));
    
    elog(LOG, "PlexariDB: Debug threshold calculation - base_threshold=%.0f, bounds=[%d,%d], final_threshold=%d", 
         base_threshold, min_threshold, max_threshold, final_threshold);
    
    return final_threshold;
}

/*
 * Whether pdb_pagerank classes this run as cached (true) or direct.  With
 * three or more samples for the size class, the recorded times decide;
 * otherwise select_optimal_algorithm()'s kind does, called with no edge
 * count and no core count.  The answer picks the timing field and the log
 * lines; it does not change the computation.
 */
static bool
should_use_cached_algorithm(int32 node_count, int32 available_memory_mb, int32 estimated_iterations)
{
    PerformanceProfile *profile = get_performance_profile(node_count);
    
    if (profile->confidence_score > 0.5 && profile->sample_count >= 3) {
        double predicted_cache_time = profile->avg_cache_build_time_ms + 
                                     (estimated_iterations * profile->avg_direct_compute_time_ms * 0.3);
        double predicted_direct_time = estimated_iterations * profile->avg_direct_compute_time_ms;
        
        bool use_cache = (predicted_cache_time < predicted_direct_time);
        
        elog(LOG, "PlexariDB: Performance-based algorithm selection - cache_time=%.1fms, direct_time=%.1fms, decision=%s, confidence=%.2f", 
             predicted_cache_time, predicted_direct_time, 
             use_cache ? "CACHE" : "DIRECT", profile->confidence_score);
        
        return use_cache;
    }
    
    AlgorithmType optimal_algorithm = select_optimal_algorithm(node_count, 0, available_memory_mb, 
                                                              0 /* cores */);
    
    bool use_cache = false;
    const char* algorithm_name = "UNKNOWN";
    
    switch (optimal_algorithm) {
        case ALGORITHM_SIMPLE:
        case ALGORITHM_MEMORY_EFFICIENT:
            use_cache = false;
            algorithm_name = "DIRECT";
            break;
            
        case ALGORITHM_CACHED:
        case ALGORITHM_PARALLEL:
        case ALGORITHM_ENTERPRISE:
            use_cache = true;
            algorithm_name = "CACHED";
            break;
            
        case ALGORITHM_STREAMING:
            use_cache = false;
            algorithm_name = "STREAMING";
            elog(LOG, "PlexariDB: STREAMING algorithm selected - processing graph in memory-efficient chunks");
            break;
            
        case ALGORITHM_APPROXIMATE:
            use_cache = false;
            algorithm_name = "APPROXIMATE";
            elog(LOG, "PlexariDB: APPROXIMATE algorithm selected - using Monte Carlo sampling for large graph estimation");
            break;
            
        case ALGORITHM_DISTRIBUTED_REQUIRED:
            use_cache = false;
            algorithm_name = "DISTRIBUTED_REQUIRED";
            elog(LOG, "PlexariDB: DISTRIBUTED_REQUIRED algorithm selected - graph too large for single machine");
            elog(LOG, "PlexariDB: Recommendation - Apache Spark GraphX, Neo4j Fabric, or cloud graph databases");
            elog(LOG, "PlexariDB: Alternative - Use approximate sampling on subset of nodes");
            break;
    }
    
    elog(LOG, "PlexariDB: Mathematical algorithm decision - algorithm_type=%d (%s), cache_decision=%s, learned_data=false", 
         optimal_algorithm, algorithm_name, use_cache ? "CACHE" : "DIRECT");
    
    return use_cache;
}

/* The memory settings' current values. */
static ResourceLimits
get_effective_resource_limits(void)
{
    ResourceLimits limits;
    
    limits.max_memory_mb = plexaridb_max_memory_mb;
    limits.memory_safety_factor = (float)plexaridb_memory_safety_factor;
    limits.respect_container_limits = plexaridb_respect_container_limits;
    
    return limits;
}

/*
 * Container memory limit in MB, or 0 when none is discoverable.  Reads
 * cgroup v2 (memory.max) with a v1 (memory.limit_in_bytes) fallback;
 * v2 writes the literal "max" for unlimited, which fails the numeric
 * parse, and v1 reports unlimited as a huge number, screened by the
 * 1 PB ceiling.
 */
static int32
get_container_memory_limit_mb(void)
{
#ifdef __linux__
    const char *paths[] = {
        "/sys/fs/cgroup/memory.max",
        "/sys/fs/cgroup/memory/memory.limit_in_bytes",
    };
    int         i;

    for (i = 0; i < 2; i++)
    {
        FILE       *f = fopen(paths[i], "r");
        long long   limit_bytes;

        if (f == NULL)
            continue;
        if (fscanf(f, "%lld", &limit_bytes) == 1)
        {
            fclose(f);
            if (limit_bytes > 0 && limit_bytes < (1LL << 50))
                return (int32) (limit_bytes / (1024 * 1024));
            return 0;
        }
        fclose(f);
    }
#endif
    return 0;
}

/*
 * The memory budget the Cypher executor's materialization guards
 * enforce.  plexaridb.max_memory_mb > 0 is the explicit budget; 0 (the
 * default) detects it, as the setting's description says: total memory
 * -- the container limit when one is set and respected -- times
 * plexaridb.memory_safety_factor, floored at 512 MB.  Detection is
 * cached per backend; the explicit GUC and the factor are read on every
 * call so a SET takes effect immediately.
 */
int32
pdb_effective_memory_budget_mb(void)
{
    static int32 detected_mb = 0;
    static int32 container_mb = -1;
    int32       base_mb;
    int32       budget_mb;

    if (plexaridb_max_memory_mb > 0)
        return plexaridb_max_memory_mb;

    if (detected_mb == 0)
        detected_mb = get_system_memory_mb();
    if (container_mb < 0)
        container_mb = get_container_memory_limit_mb();

    base_mb = detected_mb;
    if (plexaridb_respect_container_limits &&
        container_mb > 100 && container_mb < base_mb)
        base_mb = container_mb;

    budget_mb = (int32) (base_mb * plexaridb_memory_safety_factor);
    if (budget_mb < 512)
        budget_mb = 512;
    return budget_mb;
}

PG_FUNCTION_INFO_V1(pdb_memory_budget_mb_pg);
Datum
pdb_memory_budget_mb_pg(PG_FUNCTION_ARGS)
{
    PG_RETURN_INT32(pdb_effective_memory_budget_mb());
}

/*
 * The algorithms a restricted caller may have answered from the store, and
 * how many calls of each the store answered in this backend
 * (algo_store_served_count, reported by pdb_expand_cache_stats()), so a test
 * shows which algorithm answered, not only that one did.
 */
#define ALGO_SERVED_MAX 256
static struct
{
    const char *name;
    int64       served;
}           algo_served[ALGO_SERVED_MAX];
static int  algo_served_n = 0;
static int64 algo_served_all = 0;      /* every served call, named or not */

static void
algo_served_note(const char *name)
{
    int         i;

    algo_served_all++;
    for (i = 0; i < algo_served_n; i++)
        if (strcmp(algo_served[i].name, name) == 0)
        {
            algo_served[i].served++;
            return;
        }
    if (algo_served_n < ALGO_SERVED_MAX)
    {
        algo_served[algo_served_n].name = name;
        algo_served[algo_served_n++].served = 1;
    }
}

/* The calls of the named algorithm the store answered for a restricted
 * caller in this backend; 0 for one it never answered. */
int64
algo_store_served_count(const char *name)
{
    int         i;

    for (i = 0; i < algo_served_n; i++)
        if (strcmp(algo_served[i].name, name) == 0)
            return algo_served[i].served;
    return 0;
}

/* The calls the store answered for a restricted caller in this backend,
 * every algorithm together. */
int64
algo_store_served_total(void)
{
    return algo_served_all;
}

typedef struct AlgoMaskedCall
{
    bool        (*run) (GsMasks *m, void *arg);
    void       *arg;
} AlgoMaskedCall;

/* Run by cypher_visibility_with_call() with the call's visibility object:
 * the masks cover only the base's own rows, so this answers only when the
 * statement's delta holds nothing the base lacks; otherwise, and wherever
 * the masks cannot be built, the SQL form answers. */
static bool
algo_masked_run(struct GsVisibility *vis, void *arg)
{
    AlgoMaskedCall *call = arg;
    GsMasks    *m;

    if (!cypher_visibility_store_base_alone(vis))
        return false;
    m = gs_visibility_masks(vis);
    if (m == NULL)
        return false;
    return call->run(m, call->arg);
}

/*
 * algo_under_row_security — one algorithm call for a caller row security
 * restricts, from the store, over what the caller's policies admit
 * (gs_visibility_masks); run computes over the masks and emit writes the
 * answer.  Returns false, having written nothing, where the SQL form must
 * answer: plexaridb.store_row_filter is off, row security does not
 * restrict the caller, the caller lacks SELECT on one of reads (every
 * relation the algorithm's SQL form reads, so the SQL form raises the
 * error), the store is not loaded or its base does not answer the
 * caller's snapshot, the visibility object cannot answer, or run declines.
 * run and emit work in a memory context of this call, deleted before it
 * returns.
 */
bool
algo_under_row_security(const char *name, const char *const *reads, int nreads,
                        bool (*run) (GsMasks *m, void *arg),
                        void (*emit) (void *arg), void *arg)
{
    MemoryContext cxt;
    MemoryContext old;
    AlgoMaskedCall call;
    bool        served;
    int         i;

    if (!plexaridb_store_row_filter || !pdb_row_security_restricts())
        return false;
    for (i = 0; i < nreads; i++)
    {
        Oid     relid = pdb_relid(reads[i]);

        if (!OidIsValid(relid) ||
            pg_class_aclcheck(relid, GetUserId(), ACL_SELECT) != ACLCHECK_OK)
            return false;
    }
    if (!(graph_store_ensure_loaded() && graph_store_answers_snapshot()))
        return false;

    call.run = run;
    call.arg = arg;
    cxt = AllocSetContextCreate(CurrentMemoryContext, "algorithm row filter",
                                ALLOCSET_DEFAULT_SIZES);
    old = MemoryContextSwitchTo(cxt);
    served = cypher_visibility_with_call(cxt, algo_masked_run, &call);
    if (served)
    {
        emit(arg);
        algo_served_note(name);
    }
    MemoryContextSwitchTo(old);
    MemoryContextDelete(cxt);
    return served;
}

/* The masked view one restricted call reads (algo_view_under_row_security). */
typedef struct AlgoViewCall
{
    GraphView  *gv;
} AlgoViewCall;

static bool
view_masked_run(GsMasks *m, void *arg)
{
    ((AlgoViewCall *) arg)->gv = graphview_for_caller(m);
    return true;
}

/*
 * algo_view_under_row_security — for an algorithm that reads a GraphView:
 * the masked view of what a restricted caller's policies admit, through
 * the same gate as algo_under_row_security (the same checks, reads naming
 * every relation the algorithm's SQL form reads), or NULL where the SQL
 * form must answer.  The view, its masks with every verdict asked, lives
 * in a memory context under the caller's current one, so it lasts the
 * call: the algorithm computes over it as over the default view.
 */
GraphView *
algo_view_under_row_security(const char *name, const char *const *reads, int nreads)
{
    MemoryContext cxt;
    MemoryContext old;
    AlgoMaskedCall call;
    AlgoViewCall vc;
    int         i;

    if (!plexaridb_store_row_filter || !pdb_row_security_restricts())
        return NULL;
    for (i = 0; i < nreads; i++)
    {
        Oid     relid = pdb_relid(reads[i]);

        if (!OidIsValid(relid) ||
            pg_class_aclcheck(relid, GetUserId(), ACL_SELECT) != ACLCHECK_OK)
            return NULL;
    }
    if (!(graph_store_ensure_loaded() && graph_store_answers_snapshot()))
        return NULL;

    vc.gv = NULL;
    call.run = view_masked_run;
    call.arg = &vc;
    cxt = AllocSetContextCreate(CurrentMemoryContext, "algorithm masked view",
                                ALLOCSET_DEFAULT_SIZES);
    old = MemoryContextSwitchTo(cxt);
    if (!cypher_visibility_with_call(cxt, algo_masked_run, &call))
        vc.gv = NULL;
    MemoryContextSwitchTo(old);
    if (vc.gv == NULL)
    {
        MemoryContextDelete(cxt);
        return NULL;
    }
    algo_served_note(name);
    return vc.gv;
}

typedef struct PageRankFiltered
{
    float8      damping;
    int32       max_iterations;
    int32       top_k;
    Tuplestorestate *tupstore;
    TupleDesc   tupdesc;
    int64      *ids;
    float8     *scores;
    int32       count;
} PageRankFiltered;

static bool
pagerank_masked_run(GsMasks *m, void *arg)
{
    PageRankFiltered *pf = arg;

    return graph_store_pagerank_filtered(m, pf->damping, pf->max_iterations,
                                         PAGERANK_CONVERGENCE_THRESHOLD,
                                         &pf->ids, &pf->scores, &pf->count);
}

/* The admitted nodes' scores, ranked as the SQL path ranks them. */
static void
pagerank_masked_emit(void *arg)
{
    PageRankFiltered *pf = arg;
    PageRankResult *ranked;
    int32       i, top_count;

    ranked = palloc_extended(Max(pf->count, 1) * sizeof(PageRankResult), MCXT_ALLOC_HUGE);
    for (i = 0; i < pf->count; i++)
    {
        ranked[i].node_id = pf->ids[i];
        ranked[i].pagerank_score = pf->scores[i];
    }
    qsort(ranked, pf->count, sizeof(PageRankResult), compare_pagerank_desc);
    top_count = (pf->top_k > 0 && pf->top_k < pf->count) ? pf->top_k : pf->count;
    for (i = 0; i < top_count; i++)
    {
        Datum vals[2];
        bool  nulls[2] = {false, false};

        vals[0] = Int64GetDatum(ranked[i].node_id);
        vals[1] = Float8GetDatum(ranked[i].pagerank_score);
        tuplestore_putvalues(pf->tupstore, pf->tupdesc, vals, nulls);
    }
}

/*
 * PageRank for a caller row security restricts, from the store: over the
 * nodes the caller's policies admit and the relationships between them
 * that it reads (graph_store_pagerank_filtered), on the SQL path's formula
 * and ranking.  False, and no rows, where the SQL path must answer
 * (algo_under_row_security).
 */
static bool
pagerank_under_row_security(float8 damping, int32 max_iterations, int32 top_k,
                            Tuplestorestate *tupstore, TupleDesc tupdesc)
{
    /* every relation the SQL path reads (get_all_nodes, sql_directed_adjacency) */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    PageRankFiltered pf;

    memset(&pf, 0, sizeof(pf));
    pf.damping = damping;
    pf.max_iterations = max_iterations;
    pf.top_k = top_k;
    pf.tupstore = tupstore;
    pf.tupdesc = tupdesc;
    return algo_under_row_security("pagerank", reads, lengthof(reads),
                                   pagerank_masked_run, pagerank_masked_emit, &pf);
}

/*
 * pdb_pagerank(damping_factor, max_iterations, top_k)
 *     -> SETOF (node_id bigint, pagerank_score float8)
 *
 * PageRank over the current graph, with Neo4j GDS's formula.  Refuses a
 * damping factor outside [0, 1] and max_iterations outside 1..1000.  Rows
 * come highest score first, top_k of them when 0 < top_k < node count.
 * The exception is the SQL path on more than 10,000 nodes with top_k at
 * or above the node count, which returns every node unsorted.
 *
 * Example: SELECT * FROM pdb_pagerank(0.85, 20, 10);
 */
Datum
pdb_pagerank(PG_FUNCTION_ARGS)
{
    float8 damping_factor = PG_GETARG_FLOAT8(0);
    int32 max_iterations = PG_GETARG_INT32(1);
    int32 top_k = PG_GETARG_INT32(2);
    
    ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext per_query_ctx;
    MemoryContext oldcontext;
    
    int64 *node_ids;
    int32 node_count;
    float8 *pagerank_scores;
    PageRankResult *results;
    int32 i;
    int32 result_count;
    bool use_ultra_mode;
    int32 available_memory_mb;
    
    if (damping_factor < 0.0 || damping_factor > 1.0)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("damping factor must be between 0.0 and 1.0")));
    
    if (max_iterations <= 0 || max_iterations > 1000)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("max iterations must be between 1 and 1000")));
    
    if (rsinfo == NULL || !IsA(rsinfo, ReturnSetInfo))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("function returning record called in context that cannot accept a set")));
    
    rsinfo->returnMode = SFRM_Materialize;
    
    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);
    
    tupdesc = CreateTemplateTupleDesc(2);
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_id", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "pagerank_score", FLOAT8OID, -1, 0);
    
    rsinfo->setDesc = tupdesc;
    /* Random access only when the caller asks for it
     * (SFRM_Materialize_Random).  A random-access tuplestore keeps a
     * costlier structure whose per-row cost dominates large outputs, and
     * the executor reads a function's result forward only. */
    tupstore = tuplestore_begin_heap(
        (rsinfo->allowedModes & SFRM_Materialize_Random) != 0,
        false, work_mem);
    rsinfo->setResult = tupstore;

    MemoryContextSwitchTo(oldcontext);

    elog(LOG, "PlexariDB PageRank: Starting computation with damping=%.3f, iterations=%d",
         damping_factor, max_iterations);

    /* The store answers when it is loaded and row security does not
     * restrict the caller, on the same Neo4j GDS formula as the SQL path:
     * serial, and a node with no outgoing edge passes its score on to
     * nobody.  It reads the base when the base answers for the caller's
     * snapshot, and otherwise the snapshot graph, a copy of the graph as
     * the snapshot sees it.  A restricted caller goes to
     * pagerank_under_row_security(); everything else goes on to the SQL
     * path below. */
    const GsSnapshotGraph *sg = NULL;

    if (!pdb_row_security_restricts() && graph_store_ensure_loaded() &&
        (graph_store_answers_snapshot() ||
         (sg = graph_store_snapshot_graph()) != NULL))
    {
        int32 csr_node_count = sg ? graph_store_sg_index_count(sg) : graph_store_node_count();
        if (csr_node_count > 0)
        {
            float8 *csr_scores;
            int64  *csr_node_ids;
            int32   top_count;
            int32   csr_i;
            PageRankResult *ranked;

            /* The SQL path's formula, max_iterations and tolerance
             * (graph_store_pagerank_compute_gds), so the two paths give the
             * same scores, ranked as the SQL path ranks them. */
            csr_scores = palloc_extended(csr_node_count * sizeof(float8), MCXT_ALLOC_HUGE);
            graph_store_pagerank_compute_gds(sg, damping_factor,
                                             max_iterations,
                                             PAGERANK_CONVERGENCE_THRESHOLD,
                                             csr_scores);
            csr_node_ids = graph_store_sg_index_ids(sg, csr_scores, &csr_node_count);

            ranked = palloc_extended(csr_node_count * sizeof(PageRankResult), MCXT_ALLOC_HUGE);
            for (csr_i = 0; csr_i < csr_node_count; csr_i++)
            {
                ranked[csr_i].node_id = csr_node_ids[csr_i];
                ranked[csr_i].pagerank_score = csr_scores[csr_i];
            }
            qsort(ranked, csr_node_count, sizeof(PageRankResult), compare_pagerank_desc);
            top_count = (top_k > 0 && top_k < csr_node_count) ? top_k : csr_node_count;

            for (csr_i = 0; csr_i < top_count; csr_i++)
            {
                Datum vals[2];
                bool  nulls[2] = {false, false};
                vals[0] = Int64GetDatum(ranked[csr_i].node_id);
                vals[1] = Float8GetDatum(ranked[csr_i].pagerank_score);
                tuplestore_putvalues(tupstore, tupdesc, vals, nulls);
            }

            elog(LOG, "PlexariDB PageRank: CSR fastpath, %d nodes, returned top %d",
                 csr_node_count, top_count);

            pfree(csr_scores);
            if (csr_node_ids) pfree(csr_node_ids);
            pfree(ranked);

            PDB_TUPLESTORE_DONESTORING(tupstore);
            PG_RETURN_VOID();
        }
    }
    else if (pagerank_under_row_security(damping_factor, max_iterations, top_k,
                                         tupstore, tupdesc))
    {
        PDB_TUPLESTORE_DONESTORING(tupstore);
        PG_RETURN_VOID();
    }

    /* Total memory, for the size classing and the log threshold. */
    available_memory_mb = get_system_memory_mb();

    /* One SPI connection for every read below. */
    if (SPI_connect() != SPI_OK_CONNECT)
    {
        elog(ERROR, "PlexariDB PageRank: SPI_connect failed");
    }
    
    node_ids = get_all_nodes(&node_count);
    if (node_count == 0)
    {
        SPI_finish();
        ereport(NOTICE, (errmsg("No nodes found in graph")));
        PDB_TUPLESTORE_DONESTORING(tupstore);
        PG_RETURN_VOID();
    }
    
    elog(LOG, "PlexariDB PageRank: Computing for %d nodes", node_count);
    
    /* Count the edges, class the graph for the timing profiles, and run
     * the computation. */
    {
        StringInfoData ec_q;
        int ret;
        int64 edge_count = 0;
        initStringInfo(&ec_q);
        if (pdb_scope_elidable())
        {
            appendStringInfoString(&ec_q,
                "SELECT COUNT(*)::int8 FROM pdb_edges");
        }
        else
        {
            int gid = get_current_graph_id();
            appendStringInfoString(&ec_q,
                "SELECT COUNT(*)::int8 FROM pdb_edges e ");
            pdb_scope_join(&ec_q, "e", PDB_SCOPE_EDGE, gid);
        }
        ret = SPI_execute(ec_q.data, true, 0);
        pfree(ec_q.data);
        if (ret == SPI_OK_SELECT && SPI_processed > 0) {
            bool isnull;
            Datum edge_datum = SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull);
            if (!isnull) {
                edge_count = DatumGetInt64(edge_datum);
            }
        }
        
        /* Logged only: the settings it returns are not used. */
        (void)optimize_for_graph(node_count, edge_count);
        
        elog(LOG, "PlexariDB: Computing PageRank with resource-aware optimization");
        
        /* Classes the run for the timing profile; the computation below
         * is the same either way. */
        use_ultra_mode = should_use_cached_algorithm(node_count, available_memory_mb, max_iterations);
        clock_t algorithm_start = clock();
        
        /* Every relationship read once, then iterated in memory, at every
         * size: per-node reads every iteration made a large graph one
         * query per node per iteration. */
        pagerank_scores = compute_pagerank_edge_centric_ultra(node_ids, node_count, damping_factor, max_iterations);
        
        /* Record the CPU time under the class chosen above. */
        clock_t algorithm_end = clock();
        double cache_time_ms = use_ultra_mode ? ((double)(algorithm_end - algorithm_start) / CLOCKS_PER_SEC * 1000.0) : 0.0;
        double direct_time_ms = !use_ultra_mode ? ((double)(algorithm_end - algorithm_start) / CLOCKS_PER_SEC * 1000.0) : 0.0;
        
        if (cache_time_ms > 0.0 || direct_time_ms > 0.0) {
            update_performance_profile(node_count, cache_time_ms, direct_time_ms);
        }
    }
    
    results = palloc_extended(node_count * sizeof(PageRankResult), MCXT_ALLOC_HUGE);
    
    elog(LOG, "PlexariDB PageRank: Creating results, first few node_ids: [0]=" INT64_FORMAT ", [1]=" INT64_FORMAT ", [2]=" INT64_FORMAT, 
         node_count > 0 ? node_ids[0] : -999,
         node_count > 1 ? node_ids[1] : -999,
         node_count > 2 ? node_ids[2] : -999);
    
    for (i = 0; i < node_count; i++)
    {
        results[i].node_id = node_ids[i];
        results[i].pagerank_score = pagerank_scores[i];
    }
    
    /* More than 10,000 nodes and every one wanted: rows go out unsorted. */
    if (node_count > 10000 && top_k >= node_count) {
        elog(LOG, "PlexariDB PageRank: Skipping sort for large result set (%d nodes)", node_count);
        
        result_count = node_count;
        elog(LOG, "PlexariDB PageRank: Processing %d results with batch optimization", result_count);
        
        /* Rows go out in batches sized by total memory; between batches
         * the loop checks for interrupts and may log progress. */
        int32 available_memory_mb;
        int32 adaptive_batch_size;
        
        available_memory_mb = get_system_memory_mb();
        adaptive_batch_size = (available_memory_mb >= 8192) ? 2000 : 
                             (available_memory_mb >= 4096) ? 1500 : 
                             (available_memory_mb >= 2048) ? 1000 : 500;
        
        for (i = 0; i < result_count; i += adaptive_batch_size)
        {
            int32 batch_end = (i + adaptive_batch_size < result_count) ? i + adaptive_batch_size : result_count;
            CHECK_FOR_INTERRUPTS();
            
            for (int32 j = i; j < batch_end; j++)
            {
                Datum values[2];
                bool nulls[2] = {false, false};
                
                values[0] = Int64GetDatum(results[j].node_id);
                values[1] = Float8GetDatum(results[j].pagerank_score);
                
                tuplestore_putvalues(tupstore, tupdesc, values, nulls);
            }
            
            /* Log progress at an interval scaled to graph size. */
            int32 adaptive_log_interval = (node_count >= 100000) ? 10000 : 
                                         (node_count >= 10000) ? 5000 : 2000;
            if ((i + adaptive_batch_size) % adaptive_log_interval == 0 || batch_end == result_count)
            {
                elog(LOG, "PlexariDB PageRank: Processed %d/%d results", batch_end, result_count);
            }
        }
    } else {
        /* Highest score first, cut to top_k. */
        qsort(results, node_count, sizeof(PageRankResult), compare_pagerank_desc);
        
        result_count = (top_k > 0 && top_k < node_count) ? top_k : node_count;
        
        for (i = 0; i < result_count; i++)
        {
            Datum values[2];
            bool nulls[2] = {false, false};
            
            values[0] = Int64GetDatum(results[i].node_id);
            values[1] = Float8GetDatum(results[i].pagerank_score);
            
            tuplestore_putvalues(tupstore, tupdesc, values, nulls);
        }
    }
    
    elog(LOG, "PlexariDB PageRank: Completed! Top node " INT64_FORMAT " has score %.6f", 
         results[0].node_id, results[0].pagerank_score);
    
    SPI_finish();
    
    /* The arrays are freed with the function's memory context. */
    int32 adaptive_debug_threshold;
    adaptive_debug_threshold = calculate_mathematical_debug_threshold(node_count, available_memory_mb);
    if (node_count >= adaptive_debug_threshold)
    {
        elog(LOG, "ADAPTIVE DEBUG: Letting PostgreSQL auto-cleanup memory contexts (threshold=%d)", adaptive_debug_threshold);
    }
    
    PDB_TUPLESTORE_DONESTORING(tupstore);
    PG_RETURN_VOID();
}

/*
 * pdb_pagerank_stream(damping_factor, max_iterations)
 *     -> TABLE(node_id bigint, score float8)
 *
 * Every node's PageRank, one row per node in node id order, the shape of
 * Neo4j's gds.pageRank.stream().  It always computes on the SQL path,
 * with compute_pagerank_edge_centric_ultra(), on the first call, and hands
 * out one row per call after that.  Raises an error when the graph has no
 * node.
 */
Datum
pdb_pagerank_stream(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;
    int32 call_cntr;
    int32 max_calls;
    TupleDesc tupdesc;
    
    /* The first call computes every score; later calls return them. */
    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        float8 damping_factor = PG_GETARG_FLOAT8(0);
        int32 max_iterations = PG_GETARG_INT32(1);
        
        float8 *pagerank_scores;
        int64 *node_ids;
        int32 node_count;
        
        funcctx = SRF_FIRSTCALL_INIT();
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        /* The rows are an int8 and a float8, so a result type of any
         * other shape is refused before anything is computed. */
        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE) {
            ereport(ERROR, (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                           errmsg("function returning record called in context that cannot accept a record")));
        }
        pdb_require_record_result(tupdesc, (const Oid[]) {INT8OID, FLOAT8OID}, 2,
                                  "pdb_pagerank_stream");
        
        elog(LOG, "STREAM MODE: Zero-I/O PageRank (matching Neo4j stream mode)");
        
        if (SPI_connect() != SPI_OK_CONNECT) {
            elog(ERROR, "STREAM MODE: Failed to connect to SPI");
        }
        
        node_ids = get_all_nodes(&node_count);
        if (node_ids == NULL || node_count <= 0) {
            SPI_finish();
            elog(ERROR, "STREAM MODE: Failed to load nodes");
        }
        
        /* Compute PageRank entirely in memory; no further SPI calls. */
        pagerank_scores = compute_pagerank_edge_centric_ultra(node_ids, node_count, damping_factor, max_iterations);

        if (pagerank_scores == NULL) {
            SPI_finish();
            elog(ERROR, "STREAM MODE: PageRank computation failed");
        }
        
        /* The ids and scores, kept in the multi-call context for the
         * calls that return them. */
        typedef struct {
            float8 *scores;
            int64 *node_ids;
        } stream_data;
        
        stream_data *data = (stream_data *) MemoryContextAlloc(funcctx->multi_call_memory_ctx, sizeof(stream_data));
        data->scores = (float8 *) MemoryContextAllocExtended(funcctx->multi_call_memory_ctx, node_count * sizeof(float8), MCXT_ALLOC_HUGE);
        data->node_ids = (int64 *) MemoryContextAllocExtended(funcctx->multi_call_memory_ctx, node_count * sizeof(int64), MCXT_ALLOC_HUGE);
        
        /* Copy the scores out of the SPI connection's memory before
         * SPI_finish frees it (the ids are the caller's: get_all_nodes). */
        memcpy(data->scores, pagerank_scores, node_count * sizeof(float8));
        memcpy(data->node_ids, node_ids, node_count * sizeof(int64));
        pfree(node_ids);

        SPI_finish();
        
        funcctx->user_fctx = data;
        funcctx->max_calls = node_count;
        
        /* The (node_id, score) descriptor checked above. */
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        MemoryContextSwitchTo(oldcontext);
        
        elog(LOG, "STREAM MODE: Ready to stream %d results (ZERO database writes)", node_count);
    }
    
    funcctx = SRF_PERCALL_SETUP();
    call_cntr = funcctx->call_cntr;
    max_calls = funcctx->max_calls;
    
    if (call_cntr < max_calls) {
        HeapTuple tuple;
        Datum result;
        Datum values[2];
        bool nulls[2] = {false, false};
        
        typedef struct {
            float8 *scores;
            int64 *node_ids;
        } stream_data;
        
        stream_data *data = (stream_data *) funcctx->user_fctx;
        float8 *scores = data->scores;
        int64 *node_ids = data->node_ids;
        
        values[0] = Int64GetDatum(node_ids[call_cntr]);
        values[1] = Float8GetDatum(scores[call_cntr]);
        
        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        result = HeapTupleGetDatum(tuple);
        
        SRF_RETURN_NEXT(funcctx, result);
    } else {
        /* The arrays go with the multi-call memory context. */
        
        elog(LOG, "STREAM MODE: Completed streaming %d results (Neo4j-style zero I/O)", max_calls);
        SRF_RETURN_DONE(funcctx);
    }
}

/*
 * The graph's directed adjacency over node_ids, read under the caller's
 * snapshot and scope: the SQL paths of betweenness and closeness compute
 * over it what the store paths compute over the CSR.  node_ids is sorted
 * in place; offsets[n + 1] index targets[], which holds one slot per
 * relationship from the node (parallel relationships each count, as they
 * do in the CSR), as positions in node_ids.  A relationship whose end is
 * not among node_ids is left out.  Allocated in the current context.
 */
static void
sql_directed_adjacency(int64 *node_ids, int32 node_count,
                       int64 **offsets_out, int32 **targets_out)
{
    StringInfoData q;
    int     ret;
    uint64  r, nrows;
    int32  *src;
    int32  *dst;
    int64  *offsets;
    int32  *targets;
    int64  *cursor;
    int64   kept = 0;
    int32   i;

    qsort(node_ids, node_count, sizeof(int64), cmp_int64);

    initStringInfo(&q);
    if (pdb_scope_elidable())
        appendStringInfoString(&q, "SELECT from_node, to_node FROM pdb_edges");
    else
    {
        appendStringInfoString(&q, "SELECT e.from_node, e.to_node FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, get_current_graph_id());
    }
    ret = SPI_execute(q.data, true, 0);
    pfree(q.data);
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "PlexariDB: reading the relationships failed");

    nrows = SPI_processed;
    src = palloc_extended(Max(nrows, 1) * sizeof(int32), MCXT_ALLOC_HUGE);
    dst = palloc_extended(Max(nrows, 1) * sizeof(int32), MCXT_ALLOC_HUGE);
    offsets = palloc_extended((node_count + 1) * sizeof(int64), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    for (r = 0; r < nrows; r++)
    {
        bool    n1, n2;
        int64   f = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[r], SPI_tuptable->tupdesc, 1, &n1));
        int64   t = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[r], SPI_tuptable->tupdesc, 2, &n2));
        int64  *pf, *pt;

        if (n1 || n2)
            continue;
        pf = bsearch(&f, node_ids, node_count, sizeof(int64), cmp_int64);
        pt = bsearch(&t, node_ids, node_count, sizeof(int64), cmp_int64);
        if (pf == NULL || pt == NULL)
            continue;
        src[kept] = (int32) (pf - node_ids);
        dst[kept] = (int32) (pt - node_ids);
        offsets[src[kept] + 1]++;
        kept++;
    }
    SPI_freetuptable(SPI_tuptable);

    for (i = 0; i < node_count; i++)
        offsets[i + 1] += offsets[i];
    targets = palloc_extended(Max(kept, 1) * sizeof(int32), MCXT_ALLOC_HUGE);
    cursor = palloc_extended(node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < node_count; i++)
        cursor[i] = offsets[i];
    for (r = 0; r < (uint64) kept; r++)
        targets[cursor[src[r]]++] = dst[r];

    pfree(cursor);
    pfree(src);
    pfree(dst);
    *offsets_out = offsets;
    *targets_out = targets;
}

/*
 * Betweenness over the SQL path: Brandes (2001) over directed shortest
 * paths, unnormalised, each parallel relationship a path of its own -- the
 * store path's semantics (graph_store_betweenness_compute_sampled), so the
 * two paths give the same scores.  Index i of the result is node_ids[i]
 * after sql_directed_adjacency sorted it.  A sampling_size between 1 and
 * node_count - 1 runs from that many sources, picked and scaled by the
 * store's sampler (the same xorshift shuffle over the index space, the
 * scores times node_count / sampling_size), so where the store indexes the
 * nodes in id order the two paths pick the same sources.  After each source
 * only the nodes it reached are reset.
 */
static float8 *
compute_betweenness_brandes(int64 *node_ids, int32 node_count, int32 sampling_size)
{
    int64  *offsets;
    int32  *targets;
    float8 *betweenness = palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    int32  *dist = palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    float8 *sigma = palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE);
    float8 *delta = palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE);
    int32  *stack = palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    int32  *queue = palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    int32   s, i;

    int32  *sources = NULL;
    int32   num_sources = node_count;
    int32   si;

    sql_directed_adjacency(node_ids, node_count, &offsets, &targets);

    if (sampling_size > 0 && sampling_size < node_count)
    {
        uint32  rng = 0x12345678u;

        sources = palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
        for (i = 0; i < node_count; i++)
            sources[i] = i;
        for (i = 0; i < sampling_size; i++)
        {
            int32   j, tmp;

            rng ^= rng << 13;
            rng ^= rng >> 17;
            rng ^= rng << 5;
            j = i + (int32) (rng % (uint32) (node_count - i));
            tmp = sources[i];
            sources[i] = sources[j];
            sources[j] = tmp;
        }
        num_sources = sampling_size;
    }

    for (i = 0; i < node_count; i++)
    {
        dist[i] = -1;
        sigma[i] = 0.0;
        delta[i] = 0.0;
    }

    for (si = 0; si < num_sources; si++)
    {
        int32   qhead = 0, qtail = 0, stack_top = 0;

        s = sources ? sources[si] : si;
        CHECK_FOR_INTERRUPTS();
        dist[s] = 0;
        sigma[s] = 1.0;
        queue[qtail++] = s;
        while (qhead < qtail)
        {
            int32   v = queue[qhead++];
            int64   jj;

            CHECK_FOR_INTERRUPTS();
            stack[stack_top++] = v;
            for (jj = offsets[v]; jj < offsets[v + 1]; jj++)
            {
                int32   w = targets[jj];

                if (dist[w] < 0)
                {
                    dist[w] = dist[v] + 1;
                    queue[qtail++] = w;
                }
                if (dist[w] == dist[v] + 1)
                    sigma[w] += sigma[v];
            }
        }
        /* Accumulate in reverse BFS order; v's predecessors are the
         * sources of its relationships one step nearer s, one per
         * relationship, as sigma counted them. */
        while (stack_top > 0)
        {
            int32   v = stack[--stack_top];
            int64   jj;

            CHECK_FOR_INTERRUPTS();
            for (jj = offsets[v]; jj < offsets[v + 1]; jj++)
            {
                int32   w = targets[jj];

                if (dist[w] == dist[v] + 1 && sigma[w] > 0.0)
                    delta[v] += (sigma[v] / sigma[w]) * (1.0 + delta[w]);
            }
            if (v != s)
                betweenness[v] += delta[v];
        }
        /* the queue holds every node this source reached: reset only those */
        for (i = 0; i < qtail; i++)
        {
            dist[queue[i]] = -1;
            sigma[queue[i]] = 0.0;
            delta[queue[i]] = 0.0;
        }
    }
    if (sources != NULL)
    {
        float8  scale = (float8) node_count / (float8) num_sources;

        for (i = 0; i < node_count; i++)
            betweenness[i] *= scale;
        pfree(sources);
    }

    pfree(dist);
    pfree(sigma);
    pfree(delta);
    pfree(stack);
    pfree(queue);
    pfree(offsets);
    pfree(targets);
    return betweenness;
}

/*
 * Closeness over the SQL path: for each node, the nodes its directed
 * relationships reach divided by the sum of their distances, 0 when it
 * reaches none -- the store path's semantics (graph_store_closeness_compute).
 * Index i of the result is node_ids[i] after sql_directed_adjacency sorted it.
 */
static float8 *
compute_closeness_directed(int64 *node_ids, int32 node_count)
{
    int64  *offsets;
    int32  *targets;
    float8 *closeness = palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    int32  *dist = palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    int32  *queue = palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    int32   s, i;

    sql_directed_adjacency(node_ids, node_count, &offsets, &targets);

    for (i = 0; i < node_count; i++)
        dist[i] = -1;

    for (s = 0; s < node_count; s++)
    {
        int32   qhead = 0, qtail = 0, reachable = 0;
        int64   total_dist = 0;

        CHECK_FOR_INTERRUPTS();
        dist[s] = 0;
        queue[qtail++] = s;
        while (qhead < qtail)
        {
            int32   v = queue[qhead++];
            int64   jj;

            CHECK_FOR_INTERRUPTS();
            for (jj = offsets[v]; jj < offsets[v + 1]; jj++)
            {
                int32   w = targets[jj];

                if (dist[w] < 0)
                {
                    dist[w] = dist[v] + 1;
                    total_dist += dist[w];
                    reachable++;
                    queue[qtail++] = w;
                }
            }
        }
        closeness[s] = (total_dist > 0) ? (float8) reachable / (float8) total_dist : 0.0;
        /* the queue holds every node this source reached: reset only those */
        for (i = 0; i < qtail; i++)
            dist[queue[i]] = -1;
    }

    pfree(dist);
    pfree(queue);
    pfree(offsets);
    pfree(targets);
    return closeness;
}

/*
 * A GraphView over the graph read by SQL, under the caller's snapshot,
 * scope and policies.  The triangle and clustering functions run the same
 * computation over it that they run over the store's default view, so
 * their SQL path and store path agree by construction.  Its neighbors are
 * both directions, one entry per relationship, as the store's are; the
 * computations read them as the undirected simple graph
 * (simple_neighbor_set).  Built inside the caller's SPI connection and
 * freed with it.
 */
typedef struct SqlGraphState
{
    int64  *node_ids;           /* sorted */
    int32   node_count;
    int64  *offsets;            /* node_count + 1 */
    int64  *neighbors;          /* node ids, both directions */
} SqlGraphState;

static int32
sqlgv_node_count(const GraphView *gv)
{
    return ((const SqlGraphState *) gv->state)->node_count;
}

static int64 *
sqlgv_get_all_nodes(const GraphView *gv, int32 *count)
{
    const SqlGraphState *st = (const SqlGraphState *) gv->state;
    int64  *out = palloc_extended(Max(st->node_count, 1) * sizeof(int64), MCXT_ALLOC_HUGE);

    memcpy(out, st->node_ids, st->node_count * sizeof(int64));
    *count = st->node_count;
    return out;
}

static int64 *
sqlgv_get_neighbors(const GraphView *gv, int64 node_id, int32 *count)
{
    const SqlGraphState *st = (const SqlGraphState *) gv->state;
    int64  *p = bsearch(&node_id, st->node_ids, st->node_count, sizeof(int64), cmp_int64);
    int32   idx, n;
    int64  *out;

    *count = 0;
    if (p == NULL)
        return NULL;
    idx = (int32) (p - st->node_ids);
    n = (int32) (st->offsets[idx + 1] - st->offsets[idx]);
    if (n == 0)
        return NULL;
    out = palloc_extended(n * sizeof(int64), MCXT_ALLOC_HUGE);
    memcpy(out, &st->neighbors[st->offsets[idx]], n * sizeof(int64));
    *count = n;
    return out;
}

static int64 *
sqlgv_get_typed_neighbors(const GraphView *gv, int64 node_id, const int16 *types,
                          int type_count, int32 *count)
{
    (void) gv; (void) node_id; (void) types; (void) type_count;
    *count = 0;
    return NULL;                /* no consumer of this view reads by type */
}

static int16
sqlgv_get_edge_type_id(const GraphView *gv, const char *type_name)
{
    (void) gv; (void) type_name;
    return -1;
}

static int64
sqlgv_total_neighbors(const GraphView *gv)
{
    const SqlGraphState *st = (const SqlGraphState *) gv->state;

    return st->offsets[st->node_count];
}

static const char *
sqlgv_name(const GraphView *gv)
{
    (void) gv;
    return "graphview:sql";
}

static const GraphViewOps sql_graphview_ops = {
    .node_count          = sqlgv_node_count,
    .get_all_nodes       = sqlgv_get_all_nodes,
    .get_neighbors       = sqlgv_get_neighbors,
    .get_typed_neighbors = sqlgv_get_typed_neighbors,
    .get_edge_type_id    = sqlgv_get_edge_type_id,
    .total_neighbors     = sqlgv_total_neighbors,
    .name                = sqlgv_name,
    .destroy             = NULL,
    /* Its lists are undirected; a directed reader reads SQL itself. */
    .get_directed_neighbors = NULL,
};

/* The SQL-read graph as a view, or NULL when it has no node.  The caller
 * holds an SPI connection. */
static GraphView *
sql_graphview(void)
{
    SqlGraphState *st;
    GraphView *gv;
    int64  *out_off;
    int32  *out_tgt;
    int64  *cursor;
    int32   n, i;
    int64   j;
    int64  *node_ids = get_all_nodes(&n);

    if (node_ids == NULL || n <= 0)
        return NULL;
    sql_directed_adjacency(node_ids, n, &out_off, &out_tgt);

    st = palloc0(sizeof(SqlGraphState));
    st->node_ids = node_ids;
    st->node_count = n;
    st->offsets = palloc_extended((n + 1) * sizeof(int64), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    for (i = 0; i < n; i++)
    {
        CHECK_FOR_INTERRUPTS();
        for (j = out_off[i]; j < out_off[i + 1]; j++)
        {
            st->offsets[i + 1]++;               /* i -> t, read from i */
            st->offsets[out_tgt[j] + 1]++;      /* and from t */
        }
    }
    for (i = 0; i < n; i++)
        st->offsets[i + 1] += st->offsets[i];
    st->neighbors = palloc_extended(Max(st->offsets[n], 1) * sizeof(int64), MCXT_ALLOC_HUGE);
    cursor = palloc_extended(n * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < n; i++)
        cursor[i] = st->offsets[i];
    for (i = 0; i < n; i++)
    {
        CHECK_FOR_INTERRUPTS();
        for (j = out_off[i]; j < out_off[i + 1]; j++)
        {
            int32 t = out_tgt[j];

            st->neighbors[cursor[i]++] = node_ids[t];
            st->neighbors[cursor[t]++] = node_ids[i];
        }
    }
    pfree(cursor);
    pfree(out_off);
    pfree(out_tgt);

    gv = palloc0(sizeof(GraphView));
    gv->ops = &sql_graphview_ops;
    gv->state = st;
    return gv;
}

/*
 * A centrality for a caller row security restricts, from the store
 * (algo_under_row_security): the kernel computes over the caller's masks,
 * the admitted nodes' scores are taken in ascending id -- the order the
 * SQL path lists the nodes it reads -- and ranked as the SQL path ranks
 * them, the top top_k when 0 < top_k < their count.
 */
typedef enum
{
    CENTRALITY_BETWEENNESS,
    CENTRALITY_CLOSENESS
} CentralityKind;

typedef struct CentralityMasked
{
    CentralityKind kind;
    int32       sampling_size;
    int32       top_k;
    Tuplestorestate *tupstore;
    TupleDesc   tupdesc;
    CentralityResult *results;
    int32       count;
} CentralityMasked;

static bool
centrality_masked_run(GsMasks *m, void *arg)
{
    CentralityMasked *cm = arg;
    int32       n = gs_masks_node_count(m);
    int32       i, w = 0, nids;
    float8     *scores;
    int64      *ids;
    bool        ok;

    scores = palloc_extended((size_t) Max(n, 1) * sizeof(float8), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    if (cm->kind == CENTRALITY_BETWEENNESS)
        ok = graph_store_betweenness_compute_sampled(NULL, m, true, cm->sampling_size, 0,
                                                     scores);
    else
        ok = graph_store_closeness_compute(NULL, m, true, scores);
    if (!ok)
        return false;
    /* the admitted ids, ascending: the admitted indices in order */
    ids = graph_store_masked_all_nodes(m, &nids);
    cm->results = palloc_extended((size_t) Max(nids, 1) * sizeof(CentralityResult),
                                  MCXT_ALLOC_HUGE);
    for (i = 0; i < n && w < nids; i++)
    {
        if (!gs_masks_admits_node(m, i))
            continue;
        cm->results[w].node_id = ids[w];
        cm->results[w].centrality_score = scores[i];
        w++;
    }
    cm->count = w;
    return true;
}

static void
centrality_masked_emit(void *arg)
{
    CentralityMasked *cm = arg;
    int32       i, top;

    if (cm->count == 0)
    {
        ereport(NOTICE, (errmsg("No nodes found in graph")));
        return;
    }
    qsort(cm->results, cm->count, sizeof(CentralityResult), compare_centrality_desc);
    top = (cm->top_k > 0 && cm->top_k < cm->count) ? cm->top_k : cm->count;
    for (i = 0; i < top; i++)
    {
        Datum       vals[2];
        bool        nulls[2] = {false, false};

        vals[0] = Int64GetDatum(cm->results[i].node_id);
        vals[1] = Float8GetDatum(cm->results[i].centrality_score);
        tuplestore_putvalues(cm->tupstore, cm->tupdesc, vals, nulls);
    }
}

/*
 * pdb_betweenness_centrality(top_k [, sampling_size])
 *     -> SETOF (node_id bigint, betweenness_score float8)
 *
 * How often each node lies on a shortest directed path between two
 * others, by Brandes' algorithm, unnormalized.  A sampling_size between 1
 * and the node count minus one runs from that many sources and scales the
 * scores; 0 runs from every node.  Rows come highest score first, top_k of
 * them when 0 < top_k < node count.
 *
 * Example: SELECT * FROM pdb_betweenness_centrality(10);
 */
Datum
pdb_betweenness_centrality(PG_FUNCTION_ARGS)
{
    int32 top_k = PG_GETARG_INT32(0);
    /* sampling_size: 0 runs Brandes from every source; above 0 it samples
     * that many sources and scales the scores.  A call with one argument
     * reads it as 0. */
    int32 sampling_size = (PG_NARGS() >= 2) ? PG_GETARG_INT32(1) : 0;

    ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext per_query_ctx;
    MemoryContext oldcontext;
    
    CentralityResult *results;
    int32 i;
    int32 result_count;
    
    if (rsinfo == NULL || !IsA(rsinfo, ReturnSetInfo))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("function returning record called in context that cannot accept a set")));
    
    rsinfo->returnMode = SFRM_Materialize;
    
    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);
    
    tupdesc = CreateTemplateTupleDesc(2);
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_id", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "betweenness_score", FLOAT8OID, -1, 0);
    
    rsinfo->setDesc = tupdesc;
    tupstore = tuplestore_begin_heap(
        (rsinfo->allowedModes & SFRM_Materialize_Random) != 0,
        false, work_mem);
    rsinfo->setResult = tupstore;

    MemoryContextSwitchTo(oldcontext);

    /* The store answers when it is loaded and row security does not
     * restrict the caller: from the base when it answers for the caller's
     * snapshot, otherwise from the snapshot graph.  Brandes' algorithm
     * there costs O(V * E).  Otherwise the SQL path below reads the
     * adjacency once (sql_directed_adjacency) under the caller's policies
     * and snapshot, and computes the same scores. */
    const GsSnapshotGraph *sg = NULL;

    if (!pdb_row_security_restricts() && graph_store_ensure_loaded() &&
        (graph_store_answers_snapshot() ||
         (sg = graph_store_snapshot_graph()) != NULL))
    {
        int32 csr_node_count = sg ? graph_store_sg_index_count(sg) : graph_store_node_count();
        if (csr_node_count > 0)
        {
            float8 *csr_scores;
            CentralityResult *csr_results;
            int32 csr_top_k;
            int32 csr_i;
            int64 *csr_node_ids;

            csr_scores = palloc_extended(csr_node_count * sizeof(float8), MCXT_ALLOC_HUGE);
            /* A seed of 0 selects the sampler's fixed default seed, so a
             * sampled run is reproducible. */
            graph_store_betweenness_compute_sampled(sg, GS_MASKS_NONE, true, sampling_size, 0,
                                                    csr_scores);
            csr_node_ids = graph_store_sg_index_ids(sg, csr_scores, &csr_node_count);

            csr_results = palloc_extended(csr_node_count * sizeof(CentralityResult), MCXT_ALLOC_HUGE);
            for (csr_i = 0; csr_i < csr_node_count; csr_i++)
            {
                csr_results[csr_i].node_id = csr_node_ids[csr_i];
                csr_results[csr_i].centrality_score = csr_scores[csr_i];
            }
            qsort(csr_results, csr_node_count, sizeof(CentralityResult),
                  compare_centrality_desc);

            csr_top_k = (top_k > 0 && top_k < csr_node_count)
                ? top_k : csr_node_count;

            for (csr_i = 0; csr_i < csr_top_k; csr_i++)
            {
                Datum vals[2];
                bool  nulls[2] = {false, false};
                vals[0] = Int64GetDatum(csr_results[csr_i].node_id);
                vals[1] = Float8GetDatum(csr_results[csr_i].centrality_score);
                tuplestore_putvalues(tupstore, tupdesc, vals, nulls);
            }

            elog(LOG, "PlexariDB Betweenness: CSR fastpath, %d nodes, returned top %d",
                 csr_node_count, csr_top_k);

            pfree(csr_results);
            pfree(csr_scores);
            if (csr_node_ids) pfree(csr_node_ids);

            PDB_TUPLESTORE_DONESTORING(tupstore);
            PG_RETURN_VOID();
        }
    }

    {
        /* every relation the SQL path reads (the node count, get_all_nodes,
         * sql_directed_adjacency) */
        static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
        CentralityMasked cm;

        memset(&cm, 0, sizeof(cm));
        cm.kind = CENTRALITY_BETWEENNESS;
        cm.sampling_size = sampling_size;
        cm.top_k = top_k;
        cm.tupstore = tupstore;
        cm.tupdesc = tupdesc;
        if (algo_under_row_security("betweenness", reads, lengthof(reads),
                                    centrality_masked_run, centrality_masked_emit, &cm))
        {
            PDB_TUPLESTORE_DONESTORING(tupstore);
            PG_RETURN_VOID();
        }
    }

    MemoryContext computation_ctx;
    MemoryContext old_ctx;
    int ret;
    int32 node_count = 0;
    elog(LOG, "PlexariDB Betweenness Centrality: Starting with PROPER memory management");
    
    /* The SQL path computes in a memory context deleted at the end. */
    computation_ctx = AllocSetContextCreate(CurrentMemoryContext,
                                           "BetweennessCentrality", 
                                           ALLOCSET_DEFAULT_SIZES);
    old_ctx = MemoryContextSwitchTo(computation_ctx);
    
    /* One SPI connection for every read below. */
    if (SPI_connect() != SPI_OK_CONNECT)
    {
        MemoryContextSwitchTo(old_ctx);
        MemoryContextDelete(computation_ctx);
        elog(ERROR, "PlexariDB Betweenness: SPI_connect failed");
    }
    
    /* Count the nodes first, to stop early on an empty graph. */
    {
        int gid = get_current_graph_id();
        StringInfoData nc_q;
        initStringInfo(&nc_q);
        appendStringInfoString(&nc_q,
            "SELECT COUNT(*) FROM pdb_nodes n ");
        pdb_scope_join(&nc_q, "n", PDB_SCOPE_NODE, gid);
        ret = SPI_execute(nc_q.data, true, 0);
        pfree(nc_q.data);
    }

    if (ret == SPI_OK_SELECT && SPI_processed > 0) {
        bool isnull;
        node_count = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull));
        if (isnull) node_count = 0;
    }
    
    if (node_count == 0)
    {
        SPI_finish();
        MemoryContextSwitchTo(old_ctx);
        MemoryContextDelete(computation_ctx);
        ereport(NOTICE, (errmsg("No nodes found in graph")));
        PDB_TUPLESTORE_DONESTORING(tupstore);
        PG_RETURN_VOID();
    }
    
    elog(LOG, "PlexariDB Betweenness: Found %d nodes, using Brandes' algorithm", node_count);

    int64 *node_ids = get_all_nodes(&node_count);
    if (node_ids == NULL || node_count == 0) {
        SPI_finish();
        MemoryContextSwitchTo(old_ctx);
        MemoryContextDelete(computation_ctx);
        ereport(NOTICE, (errmsg("No nodes found in graph")));
        PDB_TUPLESTORE_DONESTORING(tupstore);
        PG_RETURN_VOID();
    }

    elog(LOG, "PlexariDB Betweenness: Computing centrality using Brandes' algorithm");
    float8 *betweenness_scores = compute_betweenness_brandes(node_ids, node_count, sampling_size);

    results = palloc_extended(node_count * sizeof(CentralityResult), MCXT_ALLOC_HUGE);
    for (i = 0; i < node_count; i++) {
        results[i].node_id = node_ids[i];
        results[i].centrality_score = betweenness_scores[i];
    }

    pfree(betweenness_scores);
    pfree(node_ids);

    elog(LOG, "PlexariDB Betweenness: Successfully computed for %d nodes", node_count);
    
    qsort(results, node_count, sizeof(CentralityResult), compare_centrality_desc);
    
    result_count = (top_k > 0 && top_k < node_count) ? top_k : node_count;
    
    for (i = 0; i < result_count; i++)
    {
        Datum values[2];
        bool nulls[2] = {false, false};
        
        values[0] = Int64GetDatum(results[i].node_id);
        values[1] = Float8GetDatum(results[i].centrality_score);
        
        tuplestore_putvalues(tupstore, tupdesc, values, nulls);
    }
    
    elog(LOG, "PlexariDB Betweenness Centrality: Completed! Top node " INT64_FORMAT " has score %.6f", 
         result_count > 0 ? results[0].node_id : 0, 
         result_count > 0 ? results[0].centrality_score : 0.0);
    
    SPI_finish();
    
    MemoryContextSwitchTo(old_ctx);
    MemoryContextDelete(computation_ctx);
    
    PDB_TUPLESTORE_DONESTORING(tupstore);
    PG_RETURN_VOID();
}

/*
 * pdb_closeness_centrality(top_k)
 *     -> SETOF (node_id bigint, closeness_score float8)
 *
 * For each node, the number of nodes its directed relationships reach
 * divided by the sum of their distances, 0 when it reaches none.  Rows
 * come highest score first, top_k of them when 0 < top_k < node count.
 *
 * Example: SELECT * FROM pdb_closeness_centrality(10);
 */
Datum
pdb_closeness_centrality(PG_FUNCTION_ARGS)
{
    int32 top_k = PG_GETARG_INT32(0);
    
    ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext per_query_ctx;
    MemoryContext oldcontext;
    
    int64 *node_ids;
    int32 node_count;
    CentralityResult *results;
    int32 i;
    int32 result_count;
    
    if (rsinfo == NULL || !IsA(rsinfo, ReturnSetInfo))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("function returning record called in context that cannot accept a set")));
    
    rsinfo->returnMode = SFRM_Materialize;
    
    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);
    
    tupdesc = CreateTemplateTupleDesc(2);
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_id", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "closeness_score", FLOAT8OID, -1, 0);
    
    rsinfo->setDesc = tupdesc;
    tupstore = tuplestore_begin_heap(
        (rsinfo->allowedModes & SFRM_Materialize_Random) != 0,
        false, work_mem);
    rsinfo->setResult = tupstore;

    MemoryContextSwitchTo(oldcontext);

    elog(LOG, "PlexariDB Closeness Centrality: Starting computation");

    /* The store answers when it is loaded and row security does not
     * restrict the caller: from the base when it answers for the caller's
     * snapshot, otherwise from the snapshot graph, with a breadth-first
     * search per source, O(V * (V + E)) in all.  Otherwise the SQL path
     * below reads the adjacency once (sql_directed_adjacency) under the
     * caller's policies and snapshot and runs the same searches. */
    const GsSnapshotGraph *sg = NULL;

    if (!pdb_row_security_restricts() && graph_store_ensure_loaded() &&
        (graph_store_answers_snapshot() ||
         (sg = graph_store_snapshot_graph()) != NULL))
    {
        int32 csr_node_count = sg ? graph_store_sg_index_count(sg) : graph_store_node_count();
        if (csr_node_count > 0)
        {
            float8 *csr_scores;
            CentralityResult *csr_results;
            int32 csr_top_k;
            int32 csr_i;
            int64 *csr_node_ids;

            csr_scores = palloc_extended(csr_node_count * sizeof(float8), MCXT_ALLOC_HUGE);
            graph_store_closeness_compute(sg, GS_MASKS_NONE, true, csr_scores);
            csr_node_ids = graph_store_sg_index_ids(sg, csr_scores, &csr_node_count);

            csr_results = palloc_extended(csr_node_count * sizeof(CentralityResult), MCXT_ALLOC_HUGE);
            for (csr_i = 0; csr_i < csr_node_count; csr_i++)
            {
                csr_results[csr_i].node_id = csr_node_ids[csr_i];
                csr_results[csr_i].centrality_score = csr_scores[csr_i];
            }
            qsort(csr_results, csr_node_count, sizeof(CentralityResult),
                  compare_centrality_desc);

            csr_top_k = (top_k > 0 && top_k < csr_node_count)
                ? top_k : csr_node_count;

            for (csr_i = 0; csr_i < csr_top_k; csr_i++)
            {
                Datum vals[2];
                bool  nulls[2] = {false, false};
                vals[0] = Int64GetDatum(csr_results[csr_i].node_id);
                vals[1] = Float8GetDatum(csr_results[csr_i].centrality_score);
                tuplestore_putvalues(tupstore, tupdesc, vals, nulls);
            }

            elog(LOG, "PlexariDB Closeness: CSR fastpath, %d nodes, returned top %d",
                 csr_node_count, csr_top_k);

            pfree(csr_results);
            pfree(csr_scores);
            if (csr_node_ids) pfree(csr_node_ids);

            PDB_TUPLESTORE_DONESTORING(tupstore);
            PG_RETURN_VOID();
        }
    }

    {
        /* every relation the SQL path reads (get_all_nodes,
         * sql_directed_adjacency) */
        static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
        CentralityMasked cm;

        memset(&cm, 0, sizeof(cm));
        cm.kind = CENTRALITY_CLOSENESS;
        cm.top_k = top_k;
        cm.tupstore = tupstore;
        cm.tupdesc = tupdesc;
        if (algo_under_row_security("closeness", reads, lengthof(reads),
                                    centrality_masked_run, centrality_masked_emit, &cm))
        {
            PDB_TUPLESTORE_DONESTORING(tupstore);
            PG_RETURN_VOID();
        }
    }

    /* One SPI connection for every read below. */
    if (SPI_connect() != SPI_OK_CONNECT)
    {
        elog(ERROR, "PlexariDB Closeness: SPI_connect failed");
    }

    node_ids = get_all_nodes(&node_count);
    if (node_count == 0)
    {
        SPI_finish();
        ereport(NOTICE, (errmsg("No nodes found in graph")));
        PDB_TUPLESTORE_DONESTORING(tupstore);
        PG_RETURN_VOID();
    }
    
    results = palloc_extended(node_count * sizeof(CentralityResult), MCXT_ALLOC_HUGE);
    {
        float8 *closeness = compute_closeness_directed(node_ids, node_count);

        for (i = 0; i < node_count; i++)
        {
            results[i].node_id = node_ids[i];
            results[i].centrality_score = closeness[i];
        }
        pfree(closeness);
    }
    
    qsort(results, node_count, sizeof(CentralityResult), compare_centrality_desc);
    
    result_count = (top_k > 0 && top_k < node_count) ? top_k : node_count;
    
    for (i = 0; i < result_count; i++)
    {
        Datum values[2];
        bool nulls[2] = {false, false};
        
        values[0] = Int64GetDatum(results[i].node_id);
        values[1] = Float8GetDatum(results[i].centrality_score);
        
        tuplestore_putvalues(tupstore, tupdesc, values, nulls);
    }
    
    elog(LOG, "PlexariDB Closeness Centrality: Completed! Top node " INT64_FORMAT " has score %.6f", 
         results[0].node_id, results[0].centrality_score);
    
    SPI_finish();

        
    PDB_TUPLESTORE_DONESTORING(tupstore);
    PG_RETURN_VOID();
}


/*
 * One call's adjacency: the out-neighbours of the call's nodes, read
 * through SPI as the caller under the caller's snapshot, in a context the
 * call owns and deletes.  It never outlives the call: an adjacency kept
 * across calls would answer one role's edges to another after a SET ROLE,
 * and an edge set older than a later statement's snapshot.
 */
typedef struct CallAdjacency {
    bool is_valid;               /* true once the build completes */
    int32 node_count;            /* number of nodes */
    int32 edge_count;            /* number of edges */
    int64 *node_ids;             /* the node ids, in the caller's order */
    int32 *out_degrees;          /* out_degrees[i] = outgoing edge count for node i */
    int32 **neighbors;           /* neighbors[i] = neighbour indices of node i */
    int32 *neighbor_data;        /* one block holding every neighbour array */
    HTAB *node_hash_table;       /* node id -> index */
    MemoryContext cache_context; /* the call's context: everything above lives here */
    size_t total_memory_bytes;
} CallAdjacency;

static void build_call_adjacency(CallAdjacency *cache, int64 *node_ids, int32 node_count);


/*
 * Fill *cache with the out-neighbors of node_ids, read through the
 * caller's SPI connection: first each node's out-degree, then the edges
 * into one block of neighbor arrays.  Everything is allocated in
 * cache->cache_context, which the caller creates and deletes.
 */
static void
build_call_adjacency(CallAdjacency *cache, int64 *node_ids, int32 node_count)
{
    int32 i, ret;
    int64 max_node_id = 0;
    int64 min_node_id = node_ids[0];
    int32 total_edges = 0;
    int32 *edge_counts;
    int32 edge_idx = 0;
    bool isnull;
    HASHCTL hash_ctl;
    NodeIndexEntry *hash_entry;
    bool found;
    
    cache->node_count = node_count;
    cache->is_valid = false;
    
    /* The id range, used only for logging. */
    for (i = 0; i < node_count; i++) {
        if (node_ids[i] > max_node_id) max_node_id = node_ids[i];
        if (node_ids[i] < min_node_id) min_node_id = node_ids[i];
    }
    
    cache->node_ids = MemoryContextAllocExtended(cache->cache_context, node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    memcpy(cache->node_ids, node_ids, node_count * sizeof(int64));
    
    /* A hash table from node id to array position. */
    MemSet(&hash_ctl, 0, sizeof(hash_ctl));
    hash_ctl.keysize = sizeof(int64);
    hash_ctl.entrysize = sizeof(NodeIndexEntry);
    hash_ctl.hcxt = cache->cache_context;
    
    cache->node_hash_table = hash_create("PageRank call adjacency", 
                                        node_count * 2,
                                        &hash_ctl, 
                                        HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    
    for (i = 0; i < node_count; i++)
    {
        hash_entry = (NodeIndexEntry *) hash_search(cache->node_hash_table, 
                                                   &node_ids[i], 
                                                   HASH_ENTER, 
                                                   &found);
        hash_entry->array_index = i;
    }
    
    /* Out-degrees first, so each neighbor array can be sized. */
    elog(LOG, "PERSISTENT CACHE: Loading out-degrees (using existing SPI connection)");
    
    {
        StringInfoData pc_q;
        initStringInfo(&pc_q);
        if (pdb_scope_elidable())
        {
            appendStringInfoString(&pc_q,
                "SELECT from_node, COUNT(*) as out_degree "
                "FROM pdb_edges "
                "GROUP BY from_node "
                "ORDER BY from_node");
        }
        else
        {
            int gid_pc = get_current_graph_id();
            appendStringInfoString(&pc_q,
                "SELECT e.from_node, COUNT(*) as out_degree "
                "FROM pdb_edges e ");
            pdb_scope_join(&pc_q, "e", PDB_SCOPE_EDGE, gid_pc);
            appendStringInfoString(&pc_q,
                "GROUP BY e.from_node "
                "ORDER BY e.from_node");
        }
        ret = SPI_execute(pc_q.data, true, 0);
        pfree(pc_q.data);
    }
    
    if (ret != SPI_OK_SELECT)
        ereport(ERROR, (errmsg("Failed to load out-degrees for persistent cache")));
    
    cache->out_degrees = MemoryContextAllocExtended(cache->cache_context, node_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    
    for (i = 0; i < SPI_processed; i++)
    {
        int64 from_node = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                      SPI_tuptable->tupdesc, 1, &isnull));
        int32 out_degree = (int32)DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                              SPI_tuptable->tupdesc, 2, &isnull));
        
        hash_entry = (NodeIndexEntry *) hash_search(cache->node_hash_table, &from_node, HASH_FIND, &found);
        if (found)
        {
            cache->out_degrees[hash_entry->array_index] = out_degree;
            total_edges += out_degree;
        }
    }
    
    cache->edge_count = total_edges;
    
    /* One block holds every neighbor array. */
    cache->neighbor_data = MemoryContextAllocExtended(cache->cache_context, total_edges * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    cache->neighbors = MemoryContextAllocExtended(cache->cache_context, node_count * sizeof(int32*), MCXT_ALLOC_HUGE);
    
    edge_idx = 0;
    for (i = 0; i < node_count; i++)
    {
        cache->neighbors[i] = &cache->neighbor_data[edge_idx];
        edge_idx += cache->out_degrees[i];
    }
    
    /* Read every edge and append it to its source's array. */
    elog(LOG, "PERSISTENT CACHE: Loading %d edges into adjacency lists", total_edges);
    {
        StringInfoData pc2_q;
        initStringInfo(&pc2_q);
        if (pdb_scope_elidable())
        {
            appendStringInfoString(&pc2_q,
                "SELECT from_node, to_node FROM pdb_edges "
                "ORDER BY from_node");
        }
        else
        {
            int gid_pc2 = get_current_graph_id();
            appendStringInfoString(&pc2_q,
                "SELECT e.from_node, e.to_node FROM pdb_edges e ");
            pdb_scope_join(&pc2_q, "e", PDB_SCOPE_EDGE, gid_pc2);
            appendStringInfoString(&pc2_q,
                "ORDER BY e.from_node");
        }
        ret = SPI_execute(pc2_q.data, true, 0);
        pfree(pc2_q.data);
    }
    
    if (ret != SPI_OK_SELECT)
        ereport(ERROR, (errmsg("Failed to load edges for persistent cache")));
    
    /* edge_counts now counts the entries filled per node. */
    edge_counts = palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    
    for (i = 0; i < SPI_processed; i++)
    {
        int64 from_node = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                      SPI_tuptable->tupdesc, 1, &isnull));
        int64 to_node = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 2, &isnull));
        
        /* Get from_node index */
        hash_entry = (NodeIndexEntry *) hash_search(cache->node_hash_table, &from_node, HASH_FIND, &found);
        if (found)
        {
            int32 from_idx = hash_entry->array_index;
            
            /* Get to_node index */
            hash_entry = (NodeIndexEntry *) hash_search(cache->node_hash_table, &to_node, HASH_FIND, &found);
            if (found)
            {
                int32 to_idx = hash_entry->array_index;
                
                /* Add neighbor */
                if (edge_counts[from_idx] < cache->out_degrees[from_idx])
                {
                    cache->neighbors[from_idx][edge_counts[from_idx]] = to_idx;
                    edge_counts[from_idx]++;
                }
            }
        }
    }
    
    /*
     * Each node's out-degree is the edges filled into its list.  The count
     * above read every edge the role may read from it; an edge whose other
     * end the role may not read (a node policy) is not walked, and counted
     * it would leave a slot unfilled and divide the node's score among
     * neighbours it does not have.
     */
    total_edges = 0;
    for (i = 0; i < node_count; i++)
    {
        cache->out_degrees[i] = edge_counts[i];
        total_edges += edge_counts[i];
    }
    cache->edge_count = total_edges;
    pfree(edge_counts);
    
    cache->total_memory_bytes = node_count * sizeof(int32) * 2 + total_edges * sizeof(int32);
    cache->is_valid = true;
}


/*
 * PageRank over the call's own adjacency (build_call_adjacency), which it
 * deletes before returning.  Every node starts at 1.0 and each iteration
 * gives it (1 - damping) plus damping times its in-neighbors' scores over
 * their out-degrees, as Neo4j GDS does; scores are not normalized.  It
 * stops after max_iterations, or earlier once no score moves by
 * PAGERANK_CONVERGENCE_THRESHOLD.  Returns an array parallel to node_ids,
 * palloc'd in the caller's context.  The caller holds an SPI connection.
 */
static float8 *
compute_pagerank_edge_centric_ultra(int64 *node_ids, int32 node_count,
                                   float8 damping_factor, int32 max_iterations)
{
    float8 *pagerank_scores;
    float8 *new_scores;
    float8 tolerance;
    /* Neo4j GDS's unnormalized form: every node starts at 1.0, not 1/n. */
    float8 random_jump_prob = (1.0 - damping_factor);
    float8 initial_score = 1.0;
    int32 iteration;
    int32 i, j;
    int32 max_iterations_adjusted;
    
    CallAdjacency adj_store;
    CallAdjacency *adj = &adj_store;

    /* the adjacency lives in a child of the caller's context, deleted
     * below (and with the caller's context on an error) */
    memset(adj, 0, sizeof(*adj));
    adj->cache_context = AllocSetContextCreate(CurrentMemoryContext,
                                               "PageRank call adjacency",
                                               ALLOCSET_DEFAULT_SIZES);
    build_call_adjacency(adj, node_ids, node_count);
    if (!adj->is_valid)
        ereport(ERROR, (errmsg("pagerank: the adjacency could not be built")));
    
    /* max_iterations exactly, stopping early once no score moves by
     * PAGERANK_CONVERGENCE_THRESHOLD -- as the store path does. */
    tolerance = PAGERANK_CONVERGENCE_THRESHOLD;
    max_iterations_adjusted = max_iterations;
    
    pagerank_scores = palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE);
    new_scores = palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE);
    
    for (i = 0; i < node_count; i++) {
        pagerank_scores[i] = initial_score;
    }
    
    for (iteration = 0; iteration < max_iterations_adjusted; iteration++) {
        
        /* Every new score starts at 1 - damping, written with AVX2 stores
         * when the build has them. */
        #ifdef USE_SIMD
        {
            __m256d teleport_vec = _mm256_set1_pd(random_jump_prob);
            int32 simd_count = (node_count / 4) * 4;
            
            for (i = 0; i < simd_count; i += 4) {
                _mm256_storeu_pd(&new_scores[i], teleport_vec);
            }
            for (i = simd_count; i < node_count; i++) {
                new_scores[i] = random_jump_prob;
            }
        }
        #else
        {
            for (i = 0; i < node_count; i++) {
                new_scores[i] = random_jump_prob;
            }
        }
        #endif
        
        /* Each node passes damping * score / out-degree to each out-neighbor. */
        for (i = 0; i < node_count; i++) {
            int32 out_degree = adj->out_degrees[i];
            CHECK_FOR_INTERRUPTS();
            
            if (out_degree > 0) {
                float8 contribution = damping_factor * pagerank_scores[i] / out_degree;
                
                /* Unrolled by eight, prefetching two groups ahead. */
                int32 unroll_neighbors = (out_degree / 8) * 8;
                for (j = 0; j < unroll_neighbors; j += 8) {
                    if (j + 16 < out_degree) {
                        __builtin_prefetch(&adj->neighbors[i][j + 16], 0, 3);
                    }
                    
                    int32 n0 = adj->neighbors[i][j];
                    int32 n1 = adj->neighbors[i][j+1];
                    int32 n2 = adj->neighbors[i][j+2];
                    int32 n3 = adj->neighbors[i][j+3];
                    int32 n4 = adj->neighbors[i][j+4];
                    int32 n5 = adj->neighbors[i][j+5];
                    int32 n6 = adj->neighbors[i][j+6];
                    int32 n7 = adj->neighbors[i][j+7];
                    
                    /* An index outside the array is skipped. */
                    if (__builtin_expect(n0 >= 0 && n0 < node_count, 1)) new_scores[n0] += contribution;
                    if (__builtin_expect(n1 >= 0 && n1 < node_count, 1)) new_scores[n1] += contribution;
                    if (__builtin_expect(n2 >= 0 && n2 < node_count, 1)) new_scores[n2] += contribution;
                    if (__builtin_expect(n3 >= 0 && n3 < node_count, 1)) new_scores[n3] += contribution;
                    if (__builtin_expect(n4 >= 0 && n4 < node_count, 1)) new_scores[n4] += contribution;
                    if (__builtin_expect(n5 >= 0 && n5 < node_count, 1)) new_scores[n5] += contribution;
                    if (__builtin_expect(n6 >= 0 && n6 < node_count, 1)) new_scores[n6] += contribution;
                    if (__builtin_expect(n7 >= 0 && n7 < node_count, 1)) new_scores[n7] += contribution;
                }
                
                /* The neighbors left over from the groups of eight. */
                for (; j < out_degree; j++) {
                    int32 neighbor_idx = adj->neighbors[i][j];
                    
                    if (__builtin_expect(neighbor_idx >= 0 && neighbor_idx < node_count, 1)) {
                        new_scores[neighbor_idx] += contribution;
                    }
                }
            }
        }
        
        /* Copy the new scores back and find the largest change. */
        float8 max_diff = 0.0;
        
        #ifdef USE_SIMD
        {
            __m256d max_vec = _mm256_setzero_pd();
            int32 simd_count = (node_count / 4) * 4;
            
            for (i = 0; i < simd_count; i += 4) {
                __m256d new_vec = _mm256_loadu_pd(&new_scores[i]);
                __m256d old_vec = _mm256_loadu_pd(&pagerank_scores[i]);
                __m256d diff_vec = _mm256_sub_pd(new_vec, old_vec);
                __m256d abs_diff = _mm256_andnot_pd(_mm256_set1_pd(-0.0), diff_vec);
                
                _mm256_storeu_pd(&pagerank_scores[i], new_vec);
                max_vec = _mm256_max_pd(max_vec, abs_diff);
            }
            
            double simd_max[4];
            _mm256_storeu_pd(simd_max, max_vec);
            max_diff = fmax(fmax(simd_max[0], simd_max[1]), fmax(simd_max[2], simd_max[3]));
            
            for (i = simd_count; i < node_count; i++) {
                float8 diff = fabs(new_scores[i] - pagerank_scores[i]);
                if (diff > max_diff) max_diff = diff;
                pagerank_scores[i] = new_scores[i];
            }
        }
        #else
        {
            for (i = 0; i < node_count; i++) {
                float8 diff = fabs(new_scores[i] - pagerank_scores[i]);
                if (diff > max_diff) max_diff = diff;
                pagerank_scores[i] = new_scores[i];
            }
        }
        #endif
        
        /* Stop once the largest change of any score is below tolerance. */
        if (__builtin_expect(max_diff < tolerance, 0)) {
            break;
        }
    }
    
    /* The scores stay unnormalized, as Neo4j GDS returns them. */
    
    MemoryContextDelete(adj->cache_context);
    return pagerank_scores;
}

/*
 * SPI_palloc for an array the graph sizes: the same context, past its 1 GB
 * limit.  SPI names that context only through the chunks it hands out.
 */
void *
pdb_spi_palloc_huge(Size size)
{
    void         *probe = SPI_palloc(1);
    MemoryContext upper = GetMemoryChunkContext(probe);

    pfree(probe);
    return MemoryContextAllocHuge(upper, size);
}

/*
 * Every node id of the current graph, in id order, in the memory context
 * the caller had before SPI_connect, so the array outlives SPI_finish.
 * The caller holds an SPI connection.  *count is 0 for an empty graph.
 */
static int64 *
get_all_nodes(int32 *count)
{
    int64 *result = NULL;
    int ret;
    uint64 i;
    bool isnull;
    int64 node_id_64;

    *count = 0;

    /* Read the ids from the store without SQL when graphview_default()
     * offers a view.  It returns NULL when the store is not loaded, when
     * row security restricts the caller, or when neither the base nor a
     * snapshot graph answers for the caller's snapshot. */
    {
        GraphView *gv = graphview_default();
        if (gv != NULL)
        {
            result = graphview_get_all_nodes(gv, count);
            if (result && *count > 0)
            {
                /* The view's array is in the SPI connection's memory,
                 * which SPI_finish frees: the caller's copy is not. */
                int64  *upper = pdb_spi_palloc_huge(*count * sizeof(int64));

                memcpy(upper, result, *count * sizeof(int64));
                pfree(result);
                elog(LOG, "get_all_nodes: %d nodes from graph view (zero SQL)", *count);
                return upper;
            }
        }
    }


    if (pdb_scope_elidable())
    {
        /* With only the default graph, every node belongs to it, so the
         * graph-membership join is left out. */
        ret = SPI_execute(
            "SELECT node_id FROM pdb_nodes ORDER BY node_id",
            true, 0);
    }
    else
    {
        int gid = get_current_graph_id();
        StringInfoData gn_q;
        initStringInfo(&gn_q);
        appendStringInfoString(&gn_q,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&gn_q, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&gn_q,
            "ORDER BY n.node_id");
        ret = SPI_execute(gn_q.data, true, 0);
        pfree(gn_q.data);
    }

    elog(LOG, "get_all_nodes: SPI_execute returned %d, processed %lu rows", ret, SPI_processed);
    
    if (ret == SPI_OK_SELECT && SPI_processed > 0)
    {
        /* Allocate full size initially, then compact.  In the context the
         * caller had before SPI_connect: the caller reads the array after
         * SPI_finish, which frees the connection's memory. */
        result = pdb_spi_palloc_huge(SPI_processed * sizeof(int64));
        
        if (SPI_tuptable == NULL || SPI_tuptable->vals == NULL)
        {
            elog(ERROR, "get_all_nodes: SPI_tuptable is NULL after successful query!");
            return NULL;
        }
        
        *count = 0;
        
        for (i = 0; i < SPI_processed; i++)
        {
            if (SPI_tuptable->vals[i] == NULL)
            {
                elog(WARNING, "get_all_nodes: SPI_tuptable->vals[%lu] is NULL, skipping", i);
                continue;
            }
            
            node_id_64 = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                     SPI_tuptable->tupdesc,
                                                     1,
                                                     &isnull));
            
            if (isnull)
            {
                elog(WARNING, "get_all_nodes: NULL node_id at row %lu, skipping", i);
                continue;
            }
            
            /* A non-positive id is no node: skipped */
            if (node_id_64 <= 0)
            {
                elog(WARNING, "get_all_nodes: Invalid node ID " INT64_FORMAT " at row %lu, skipping", node_id_64, i);
                continue;
            }
            
            result[*count] = node_id_64;
            (*count)++;
        }
    }
    else if (ret == SPI_OK_SELECT && SPI_processed == 0)
    {
        elog(LOG, "get_all_nodes: Query successful but returned 0 rows");
        *count = 0;
    }
    else
    {
        elog(ERROR, "get_all_nodes: SPI_execute failed with return code %d", ret);
    }
    
    return result;
}


/* qsort comparators: highest score first. */
static int
compare_pagerank_desc(const void *a, const void *b)
{
    const PageRankResult *pa = (const PageRankResult *) a;
    const PageRankResult *pb = (const PageRankResult *) b;
    
    if (pa->pagerank_score > pb->pagerank_score) return -1;
    if (pa->pagerank_score < pb->pagerank_score) return 1;
    /* equal scores by node id, on the store path and the SQL path alike */
    return (pa->node_id > pb->node_id) - (pa->node_id < pb->node_id);
}

static int
compare_centrality_desc(const void *a, const void *b)
{
    const CentralityResult *pa = (const CentralityResult *) a;
    const CentralityResult *pb = (const CentralityResult *) b;
    
    if (pa->centrality_score > pb->centrality_score) return -1;
    if (pa->centrality_score < pb->centrality_score) return 1;
    /* equal scores by node id, on the store path and the SQL path alike */
    return (pa->node_id > pb->node_id) - (pa->node_id < pb->node_id);
}


/*
 * ============================================================================
 * DEGREE CENTRALITY
 * ============================================================================
 * A node's degree in one direction: out (relationships it starts), in
 * (relationships it ends) or both.  Each is one GROUP BY over the edges,
 * O(E), on the SQL path only.
 */

/*
 * Every node's degree in the direction, highest first, as an array of
 * CentralityResult palloc'd in caller_ctx.  The caller holds an SPI
 * connection.
 */
static CentralityResult *
compute_degree_centrality(MemoryContext caller_ctx, const char *direction, int32 *result_count)
{
    StringInfoData query;
    int ret;
    CentralityResult *results;
    int32 i;
    int gid = get_current_graph_id();

    elog(LOG, "PlexariDB Degree Centrality: Computing %s degree", direction);

    initStringInfo(&query);

    /* 'out' and 'in' count the stored, directed edges; 'both' counts each
     * edge at both ends.  A node with no edge in the direction has no row.
     * Ties in degree go to the lower node id, so the rows top_k keeps are
     * the same whatever order the plan produces them in. */
    if (strcmp(direction, "out") == 0)
    {
        appendStringInfoString(&query,
            "SELECT e.from_node AS node_id, COUNT(*) AS degree "
            "FROM pdb_edges e ");
        pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
        appendStringInfoString(&query,
            "GROUP BY e.from_node "
            "ORDER BY degree DESC, node_id");
    }
    else if (strcmp(direction, "in") == 0)
    {
        appendStringInfoString(&query,
            "SELECT e.to_node AS node_id, COUNT(*) AS degree "
            "FROM pdb_edges e ");
        pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
        appendStringInfoString(&query,
            "GROUP BY e.to_node "
            "ORDER BY degree DESC, node_id");
    }
    else /* "both" or total degree */
    {
        /* pdb_edges_undirected lists each edge from both ends, so
         * counting by from_node gives the undirected degree. */
        appendStringInfoString(&query,
            "SELECT e.from_node AS node_id, COUNT(*)::BIGINT AS degree "
            "FROM pdb_edges_undirected e ");
        pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
        appendStringInfoString(&query,
            "GROUP BY e.from_node "
            "ORDER BY degree DESC, node_id");
    }

    ret = SPI_execute(query.data, true, 0);

    if (ret != SPI_OK_SELECT)
    {
        pfree(query.data);
        elog(ERROR, "PlexariDB Degree: Query failed with code %d", ret);
    }

    *result_count = SPI_processed;

    if (*result_count == 0)
    {
        pfree(query.data);
        elog(WARNING, "No edges found in graph");
        return NULL;
    }

    results = MemoryContextAllocExtended(caller_ctx, *result_count * sizeof(CentralityResult), MCXT_ALLOC_HUGE);

    for (i = 0; i < *result_count; i++)
    {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        TupleDesc tupdesc = SPI_tuptable->tupdesc;

        results[i].node_id = DatumGetInt64(SPI_getbinval(tuple, tupdesc, 1, &isnull));
        results[i].centrality_score = (float8)DatumGetInt64(SPI_getbinval(tuple, tupdesc, 2, &isnull));
    }

    pfree(query.data);

    elog(LOG, "PlexariDB Degree Centrality: Found %d nodes with %s degree",
         *result_count, direction);

    return results;
}

/*
 * pdb_degree_centrality(direction text, top_k integer)
 *     -> TABLE(node_id bigint, degree_score float8)
 *
 * direction is 'in', 'out' or 'both'; anything else is refused.  Rows come
 * highest degree first, top_k of them when 0 < top_k < row count.  A node
 * with no relationship in the direction has no row.
 *
 * Example: SELECT * FROM pdb_degree_centrality('out', 5);
 */
Datum
pdb_degree_centrality(PG_FUNCTION_ARGS)
{
    text *direction_text = PG_GETARG_TEXT_PP(0);
    int32 top_k = PG_GETARG_INT32(1);
    char *direction = pdb_direction_text(direction_text, PDB_DIRECTION_WORDS_SHORT);

    ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext per_query_ctx;
    MemoryContext oldcontext;

    CentralityResult *results;
    int32 result_count;
    int32 i;
    int32 return_count;

    if (rsinfo == NULL || !IsA(rsinfo, ReturnSetInfo))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("function returning record called in context that cannot accept a set")));

    rsinfo->returnMode = SFRM_Materialize;

    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(2);
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_id", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "degree_score", FLOAT8OID, -1, 0);

    rsinfo->setDesc = tupdesc;
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->setResult = tupstore;

    MemoryContextSwitchTo(oldcontext);

    elog(LOG, "PlexariDB Degree Centrality: Starting computation (direction=%s, top_k=%d)",
         direction, top_k);

    /* The results go in the caller's context, which SPI_finish leaves alone. */
    MemoryContext caller_ctx = CurrentMemoryContext;

    if (SPI_connect() != SPI_OK_CONNECT)
    {
        elog(ERROR, "PlexariDB Degree: SPI_connect failed");
    }

    results = compute_degree_centrality(caller_ctx, direction, &result_count);

    if (results == NULL || result_count == 0)
    {
        SPI_finish();
        ereport(NOTICE, (errmsg("No edges found in graph")));
        PDB_TUPLESTORE_DONESTORING(tupstore);
        PG_RETURN_VOID();
    }

    return_count = (top_k > 0 && top_k < result_count) ? top_k : result_count;

    for (i = 0; i < return_count; i++)
    {
        Datum values[2];
        bool nulls[2] = {false, false};

        values[0] = Int64GetDatum(results[i].node_id);
        values[1] = Float8GetDatum(results[i].centrality_score);

        tuplestore_putvalues(tupstore, tupdesc, values, nulls);
    }

    elog(LOG, "PlexariDB Degree Centrality: Completed! Top node " INT64_FORMAT " has %s degree %.0f",
         results[0].node_id, direction, results[0].centrality_score);

    SPI_finish();

    PDB_TUPLESTORE_DONESTORING(tupstore);

    PG_RETURN_VOID();
}

/*
 * ============================================================================
 * END OF DEGREE CENTRALITY
 * ============================================================================
 */

/*
 * ============================================================================
 * TRIANGLE COUNTING
 * ============================================================================
 * A triangle is three nodes, each pair joined by a relationship in either
 * direction.  The counts treat the graph as undirected and simple: one
 * adjacency per pair of nodes however many relationships join them, and
 * no self-relationship.  The undirected argument the functions take is
 * accepted and ignored.  pdb_triangle_count runs one SQL join;
 * pdb_triangle_count_typed and the per-node counts intersect sorted
 * neighbor lists, from the store when it answers and over SQL otherwise.
 */


/*
 * The graph's triangle count from one SQL query: each edge, in either
 * direction, becomes the pair (a, b) with a < b, deduplicated, and a
 * triangle is pairs (a, b), (b, c) and (a, c).  A self-relationship makes
 * no pair, as on the store paths.  The argument is ignored.
 * The caller holds an SPI connection.
 */
static int64
count_all_triangles(bool undirected)
{
    StringInfoData query;
    int ret;
    int64 total_triangles = 0;
    bool isnull;

    initStringInfo(&query);

    /*
     * Both directed and undirected use symmetric edge normalization: an
     * edge counts in either direction, so the two cases count alike.
     */
    (void) undirected;

    {
        int gid = get_current_graph_id();
        appendStringInfoString(&query,
            "WITH edges AS ("
            " SELECT DISTINCT LEAST(ue.from_node, ue.to_node) AS a,"
            "     GREATEST(ue.from_node, ue.to_node) AS b"
            " FROM pdb_edges_undirected ue ");
        pdb_scope_join(&query, "ue", PDB_SCOPE_EDGE, gid);
        appendStringInfoString(&query,
            " WHERE ue.from_node <> ue.to_node) "
            "SELECT count(*) FROM edges e1 "
            "JOIN edges e2 ON e2.a = e1.b "
            "JOIN edges e3 ON e3.a = e1.a AND e3.b = e2.b");
    }

    ret = SPI_execute(query.data, true, 0);
    pfree(query.data);

    if (ret != SPI_OK_SELECT || SPI_processed == 0)
        return 0;

    total_triangles = DatumGetInt64(
        SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc,
                      1, &isnull));
    if (isnull)
        total_triangles = 0;

    return total_triangles;
}

/*
 * pdb_triangle_count(undirected boolean) -> bigint
 *
 * The number of triangles in the current graph, on the SQL path only.
 * undirected is ignored: relationships count in either direction.
 */
Datum
pdb_triangle_count(PG_FUNCTION_ARGS)
{
    bool undirected = PG_GETARG_BOOL(0);
    int64 triangle_count;

    elog(LOG, "PlexariDB Triangle Count: Starting computation (undirected=%s)",
         undirected ? "true" : "false");

    if (SPI_connect() != SPI_OK_CONNECT)
    {
        elog(ERROR, "PlexariDB Triangle: SPI_connect failed");
    }

    triangle_count = count_all_triangles(undirected);

    SPI_finish();

    elog(LOG, "PlexariDB Triangle Count: Completed! Found %ld triangles", triangle_count);

    PG_RETURN_INT64(triangle_count);
}

/* One restricted call's typed triangle count: the parallel kernel over the
 * caller's masks; the count is a plain integer, so nothing is copied out. */
typedef struct TriTypedMasked
{
    const char *edge_type;
    int64       count;
} TriTypedMasked;

static bool
tri_typed_masked_run(GsMasks *m, void *arg)
{
    TriTypedMasked *tm = arg;

    tm->count = graph_store_triangle_count_typed(NULL, m, tm->edge_type);
    return tm->count >= 0;
}

static void
tri_typed_masked_emit(void *arg)
{
    (void) arg;
}

/*
 * pdb_triangle_count_typed(edge_type text) -> bigint
 *
 * The number of triangles whose three relationships all have edge_type.
 * The store's typed count answers first; then the default graph view; then
 * an SQL path that reads the type's edges, builds sorted adjacency lists
 * and intersects them, O(E * sqrt(E)) in the worst case.
 */

/* qsort comparator for int64, ascending. */
static int
cmp_int64(const void *a, const void *b)
{
    int64 va = *(const int64 *) a;
    int64 vb = *(const int64 *) b;
    return (va > vb) - (va < vb);
}

/* Compare (a, b) pairs of int64 for qsort: by a, then by b.  Deduplicating
 * a pair list needs equal pairs adjacent, which ordering by a alone does
 * not give: (1,2) (1,3) (1,2) stays as it is, and the duplicate survives. */
static int
cmp_int64_pair(const void *a, const void *b)
{
    const int64 *pa = (const int64 *) a;
    const int64 *pb = (const int64 *) b;

    if (pa[0] != pb[0])
        return (pa[0] > pb[0]) - (pa[0] < pb[0]);
    return (pa[1] > pb[1]) - (pa[1] < pb[1]);
}

/* The number of values two ascending int64 arrays have in common. */
static int64
sorted_intersect_count(const int64 *a, int na, const int64 *b, int nb)
{
    int64 count = 0;
    int i = 0, j = 0;

    while (i < na && j < nb)
    {
        if (a[i] < b[j])
            i++;
        else if (a[i] > b[j])
            j++;
        else
        {
            count++;
            i++;
            j++;
        }
    }
    return count;
}

/*
 * A node's neighbors as the triangle and clustering counts read them: the
 * undirected simple graph -- sorted, one entry per neighbor (relationships
 * in either direction, and parallel ones, are one adjacency), and never
 * the node itself (a self-relationship closes no triangle and adds no
 * degree).  Compacts nbrs in place and returns the new count; the SQL
 * paths read the same graph.
 */
static int32
simple_neighbor_set(int64 *nbrs, int32 count, int64 self)
{
    int32   r, w = 0;

    if (nbrs == NULL || count <= 0)
        return 0;
    qsort(nbrs, count, sizeof(int64), cmp_int64);
    for (r = 0; r < count; r++)
    {
        if (nbrs[r] == self)
            continue;
        if (w > 0 && nbrs[w - 1] == nbrs[r])
            continue;
        nbrs[w++] = nbrs[r];
    }
    return w;
}

/*
 * The triangle count of one edge type over a graph view, with no SQL.
 * Returns 0 when the view has no node; the caller has already checked
 * that the view knows the type.
 *
 * For each edge (u, v) with u < v it intersects adj(u) and adj(v),
 * counting only neighbors w > v, so each triangle counts once.
 * graphview_get_typed_neighbors() filters by type and reads what the
 * view sees (the base, plus the delta for a snapshot view).
 */
static int64
triangle_count_csr(GraphView *gv, int16 etype_id)
{
    int32 node_count = 0;
    int64 *node_ids = graphview_get_all_nodes(gv, &node_count);
    int64 total = 0;
    int32 i;

    if (!node_ids || node_count == 0)
    {
        if (node_ids) pfree(node_ids);
        return 0;
    }

    /* For each node u, sort its typed neighbors.  For each neighbor v > u,
     * intersect with v's typed neighbors, counting only w > v.  The SQL
     * path runs the same scheme over edges it reads with SQL. */
    for (i = 0; i < node_count; i++)
    {
        int64 u = node_ids[i];
        int32 u_count = 0;
        int64 *u_nbrs = graphview_get_typed_neighbors(gv,u, &etype_id, 1, &u_count);
        int32 j;

        if (!u_nbrs || u_count == 0)
        {
            if (u_nbrs) pfree(u_nbrs);
            continue;
        }

        u_count = simple_neighbor_set(u_nbrs, u_count, u);

        for (j = 0; j < u_count; j++)
        {
            int64 v = u_nbrs[j];
            int32 v_count = 0;
            int64 *v_nbrs;
            int32 a, b;
            CHECK_FOR_INTERRUPTS();

            if (v <= u)
                continue;

            v_nbrs = graphview_get_typed_neighbors(gv,v, &etype_id, 1, &v_count);
            if (!v_nbrs || v_count == 0)
            {
                if (v_nbrs) pfree(v_nbrs);
                continue;
            }

            v_count = simple_neighbor_set(v_nbrs, v_count, v);

            /* Sorted-merge intersection of u_nbrs (≥j+1) and v_nbrs,
             * counting only matches > v. */
            a = j + 1;
            b = 0;
            while (a < u_count && b < v_count)
            {
                int64 ua = u_nbrs[a];
                int64 vb = v_nbrs[b];
                if (ua < vb)
                    a++;
                else if (ua > vb)
                    b++;
                else
                {
                    if (ua > v)
                        total++;
                    a++;
                    b++;
                }
            }
            pfree(v_nbrs);
        }
        pfree(u_nbrs);
    }
    pfree(node_ids);
    return total;
}

Datum
pdb_triangle_count_typed(PG_FUNCTION_ARGS)
{
    text *edge_type_text = PG_GETARG_TEXT_PP(0);
    char *edge_type = text_to_cstring(edge_type_text);
    int64 triangle_count = 0;
    MemoryContext caller_ctx = CurrentMemoryContext;
    MemoryContext work_ctx;
    StringInfoData query;
    int ret;
    bool isnull;

    /* graph_store_triangle_count_typed() builds each node's typed
     * neighbors above it once, sorted, and intersects them in parallel
     * with OpenMP.  It reads the base, or the snapshot graph after a
     * write since the build, and returns -1 when it cannot answer (for
     * example, an edge type it does not know).  For a caller row security
     * restricts it counts over the nodes and relationships the caller's
     * policies admit (algo_under_row_security). */
    const GsSnapshotGraph *sg = NULL;
    /* every relation the SQL path reads */
    static const char *const reads[] = {"pdb_edges_undirected"};
    TriTypedMasked tm = {edge_type, -1};

    if (!pdb_row_security_restricts() && graph_store_ensure_loaded() &&
        (graph_store_answers_snapshot() ||
         (sg = graph_store_snapshot_graph()) != NULL))
    {
        int64 fast_count = graph_store_triangle_count_typed(sg, GS_MASKS_NONE, edge_type);
        if (fast_count >= 0)
        {
            pfree(edge_type);
            PG_RETURN_INT64(fast_count);
        }
    }
    if (algo_under_row_security("triangle_count_typed", reads, lengthof(reads), tri_typed_masked_run,
                                tri_typed_masked_emit, &tm))
    {
        pfree(edge_type);
        PG_RETURN_INT64(tm.count);
    }

    /* Next, the default graph view, when there is one and it knows the
     * edge type: triangle_count_csr() over its typed neighbors. */
    {
        GraphView *gv = graphview_default();

        if (gv != NULL)
        {
            int16 etype_id = graphview_get_edge_type_id(gv, edge_type);
            if (etype_id >= 0)
            {
                int64 csr_count = triangle_count_csr(gv, etype_id);
                pfree(edge_type);
                PG_RETURN_INT64(csr_count);
            }
        }
    }

    /* The SQL path.  Each edge as (a, b) with a < b. */
    int64 *edge_a = NULL;
    int64 *edge_b = NULL;
    int edge_count = 0;
    int edge_capacity = 0;

    int64 *nodes = NULL;
    int node_count = 0;

    /* Adjacency lists, indexed by position in the sorted node ids. */
    int *adj_offset = NULL;  /* start offset into adj_list for node i */
    int *adj_count = NULL;   /* number of neighbors for node i */
    int64 *adj_list = NULL;  /* flat neighbor array (node IDs, sorted) */
    int adj_total = 0;

    int i;

    /* Everything below lives in a work context deleted at the end. */
    work_ctx = AllocSetContextCreate(caller_ctx,
                                     "TriangleCountTyped",
                                     ALLOCSET_DEFAULT_SIZES);

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "PlexariDB Triangle: SPI_connect failed");

    /* Phase 1: read every edge of the type, as (a, b) with a < b. */
    {
        initStringInfo(&query);
        {
            char *q = quote_literal_cstr(edge_type);
            if (pdb_scope_elidable())
            {
                appendStringInfo(&query,
                    "SELECT LEAST(from_node, to_node), GREATEST(from_node, to_node) "
                    "FROM pdb_edges_undirected "
                    "WHERE edge_type = %s",
                    q);
            }
            else
            {
                int gid = get_current_graph_id();
                appendStringInfoString(&query,
                    "SELECT LEAST(e.from_node, e.to_node), GREATEST(e.from_node, e.to_node) "
                    "FROM pdb_edges_undirected e ");
                pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
                appendStringInfo(&query,
                    "WHERE e.edge_type = %s",
                    q);
            }
            pfree(q);
        }
    }

    ret = SPI_execute(query.data, true, 0);
    pfree(query.data);

    if (ret != SPI_OK_SELECT || SPI_processed == 0)
    {
        pfree(edge_type);
        SPI_finish();
        MemoryContextDelete(work_ctx);
        PG_RETURN_INT64(0);
    }

    {
        MemoryContext old = MemoryContextSwitchTo(work_ctx);
        int nrows = (int) SPI_processed;

        edge_capacity = nrows;
        edge_a = palloc_extended(edge_capacity * sizeof(int64), MCXT_ALLOC_HUGE);
        edge_b = palloc_extended(edge_capacity * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < nrows; i++)
        {
            int64 a_val = DatumGetInt64(
                SPI_getbinval(SPI_tuptable->vals[i],
                              SPI_tuptable->tupdesc, 1, &isnull));
            int64 b_val = DatumGetInt64(
                SPI_getbinval(SPI_tuptable->vals[i],
                              SPI_tuptable->tupdesc, 2, &isnull));

            /* a self-relationship closes no triangle */
            if (a_val == b_val)
                continue;
            edge_a[edge_count] = a_val;
            edge_b[edge_count] = b_val;
            edge_count++;
        }
        MemoryContextSwitchTo(old);
    }

    pfree(edge_type);
    SPI_finish();

    if (edge_count == 0)
    {
        MemoryContextDelete(work_ctx);
        PG_RETURN_INT64(0);
    }

    /* Phase 2: deduplicate the edges and collect the distinct node ids. */
    {
        MemoryContext old = MemoryContextSwitchTo(work_ctx);
        int64 *all_ids;
        int unique_out, dedup_out;

        /* The node ids: every endpoint, sorted, then made unique. */
        all_ids = palloc_extended(edge_count * 2 * sizeof(int64), MCXT_ALLOC_HUGE);
        for (i = 0; i < edge_count; i++)
        {
            all_ids[i * 2] = edge_a[i];
            all_ids[i * 2 + 1] = edge_b[i];
        }
        qsort(all_ids, edge_count * 2, sizeof(int64), cmp_int64);

        nodes = palloc_extended(edge_count * 2 * sizeof(int64), MCXT_ALLOC_HUGE);
        unique_out = 0;
        for (i = 0; i < edge_count * 2; i++)
        {
            if (unique_out == 0 || all_ids[i] != nodes[unique_out - 1])
                nodes[unique_out++] = all_ids[i];
        }
        node_count = unique_out;
        pfree(all_ids);

        /* The edges: sorted by (a, b), then made unique. */
        {
            typedef struct { int64 a; int64 b; } EdgePair;
            EdgePair *pairs = palloc_extended(edge_count * sizeof(EdgePair), MCXT_ALLOC_HUGE);
            for (i = 0; i < edge_count; i++)
            {
                pairs[i].a = edge_a[i];
                pairs[i].b = edge_b[i];
            }
            qsort(pairs, edge_count, sizeof(EdgePair), cmp_int64_pair);
            /* keep a pair unless it equals the last one kept */
            dedup_out = 0;
            for (i = 0; i < edge_count; i++)
            {
                if (dedup_out == 0 ||
                    pairs[i].a != edge_a[dedup_out - 1] ||
                    pairs[i].b != edge_b[dedup_out - 1])
                {
                    edge_a[dedup_out] = pairs[i].a;
                    edge_b[dedup_out] = pairs[i].b;
                    dedup_out++;
                }
            }
            edge_count = dedup_out;
            pfree(pairs);
        }

        MemoryContextSwitchTo(old);
    }

    /* Phase 3: adjacency lists, each edge entered at both ends. */
    {
        MemoryContext old = MemoryContextSwitchTo(work_ctx);
        int *degree;

        degree = palloc_extended(node_count * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        for (i = 0; i < edge_count; i++)
        {
            /* Each endpoint's position, by binary search. */
            int64 *pa = (int64 *) bsearch(&edge_a[i], nodes, node_count,
                                           sizeof(int64), cmp_int64);
            int64 *pb = (int64 *) bsearch(&edge_b[i], nodes, node_count,
                                           sizeof(int64), cmp_int64);

            CHECK_FOR_INTERRUPTS();
            if (pa) degree[pa - nodes]++;
            if (pb) degree[pb - nodes]++;
        }

        adj_offset = palloc_extended(node_count * sizeof(int), MCXT_ALLOC_HUGE);
        adj_count = palloc_extended(node_count * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        adj_total = 0;
        for (i = 0; i < node_count; i++)
        {
            adj_offset[i] = adj_total;
            adj_total += degree[i];
        }

        adj_list = palloc_extended(adj_total * sizeof(int64), MCXT_ALLOC_HUGE);
        for (i = 0; i < edge_count; i++)
        {
            int64 *pa, *pb;

            CHECK_FOR_INTERRUPTS();
            pa = (int64 *) bsearch(&edge_a[i], nodes, node_count,
                                   sizeof(int64), cmp_int64);
            pb = (int64 *) bsearch(&edge_b[i], nodes, node_count,
                                   sizeof(int64), cmp_int64);
            if (pa && pb)
            {
                int ai = (int)(pa - nodes);
                int bi = (int)(pb - nodes);
                adj_list[adj_offset[ai] + adj_count[ai]++] = edge_b[i];
                adj_list[adj_offset[bi] + adj_count[bi]++] = edge_a[i];
            }
        }
        pfree(degree);

        for (i = 0; i < node_count; i++)
        {
            CHECK_FOR_INTERRUPTS();
            if (adj_count[i] > 1)
                qsort(&adj_list[adj_offset[i]], adj_count[i],
                       sizeof(int64), cmp_int64);
        }

        MemoryContextSwitchTo(old);
    }

    /* Phase 4: Count triangles using node-iterator + sorted intersection.
     * For each edge (u, v) with u < v, count common neighbors > v
     * in the neighbor lists of u and v.  This counts each triangle once. */
    for (i = 0; i < edge_count; i++)
    {
        int64 u = edge_a[i];  /* u < v guaranteed by normalization */
        int64 v = edge_b[i];
        int64 *pu, *pv;
        int ui, vi;
        int u_start, v_start;
        int u_len, v_len;

        /* Checked per edge: an edge at a high-degree node intersects two
         * long lists. */
        CHECK_FOR_INTERRUPTS();

        pu = (int64 *) bsearch(&u, nodes, node_count, sizeof(int64), cmp_int64);
        pv = (int64 *) bsearch(&v, nodes, node_count, sizeof(int64), cmp_int64);
        if (!pu || !pv) continue;

        ui = (int)(pu - nodes);
        vi = (int)(pv - nodes);

        /* Skip each list to its first neighbor above v, then count what
         * the remaining parts share. */
        u_start = adj_offset[ui];
        u_len = adj_count[ui];
        v_start = adj_offset[vi];
        v_len = adj_count[vi];

        {
            const int64 *u_adj = &adj_list[u_start];
            const int64 *v_adj = &adj_list[v_start];
            int iu = 0, iv = 0;

            while (iu < u_len && u_adj[iu] <= v) iu++;
            while (iv < v_len && v_adj[iv] <= v) iv++;

            triangle_count += sorted_intersect_count(
                &u_adj[iu], u_len - iu,
                &v_adj[iv], v_len - iv);
        }
    }

    MemoryContextDelete(work_ctx);

    PG_RETURN_INT64(triangle_count);
}

/* One node's triangle count, for pdb_node_triangle_count. */
typedef struct {
    int64 node_id;
    int32 triangle_count;
} NodeTriangleResult;

static int
cmp_node_triangle_desc(const void *a, const void *b)
{
    const NodeTriangleResult *ra = (const NodeTriangleResult *) a;
    const NodeTriangleResult *rb = (const NodeTriangleResult *) b;
    if (rb->triangle_count > ra->triangle_count) return 1;
    if (rb->triangle_count < ra->triangle_count) return -1;
    /* Equal counts list by node id, so a top-k cut is the same every run. */
    if (ra->node_id < rb->node_id) return -1;
    if (ra->node_id > rb->node_id) return 1;
    return 0;
}

/* One node's triangle count and degree, for the clustering
 * coefficients. */
typedef struct {
    int64 node_id;
    int32 triangle_count;
    int32 degree;
} NodeClusteringResult;

/*
 * Each node's triangle count and degree over a graph view (the store's
 * default view or sql_graphview()).  results[] holds .node_id on entry;
 * this fills .triangle_count and .degree.  The clustering coefficients
 * compute from both.  It is the walk of node_triangle_count_csr(), also
 * recording each node's |adj(u)|.
 */
static void
node_clustering_csr(GraphView *gv, NodeClusteringResult *results,
                    int32 node_count)
{
    int32  i;
    HASHCTL ctl;
    HTAB   *id_to_idx;
    bool    found;

    memset(&ctl, 0, sizeof(ctl));
    ctl.keysize   = sizeof(int64);
    ctl.entrysize = sizeof(struct { int64 nid; uint32 status; int32 idx; });
    ctl.hcxt      = CurrentMemoryContext;
    id_to_idx = hash_create("node_clustering_idx",
                            node_count * 2, &ctl,
                            HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    for (i = 0; i < node_count; i++)
    {
        struct { int64 nid; uint32 status; int32 idx; } *e;
        int64 nid = results[i].node_id;
        e = hash_search(id_to_idx, &nid, HASH_ENTER, &found);
        e->idx = i;
    }

    for (i = 0; i < node_count; i++)
    {
        int64  u = results[i].node_id;
        int32  u_count = 0;
        int64 *u_nbrs;
        int32  j;

        u_nbrs = graphview_get_neighbors(gv, u, &u_count);
        if (!u_nbrs || u_count == 0)
        {
            if (u_nbrs) pfree(u_nbrs);
            results[i].degree = 0;
            continue;
        }
        u_count = simple_neighbor_set(u_nbrs, u_count, u);
        results[i].degree = u_count;

        for (j = 0; j < u_count; j++)
        {
            int64  v = u_nbrs[j];
            int32  v_count = 0;
            int64 *v_nbrs;
            int32  a, b;
            CHECK_FOR_INTERRUPTS();

            if (v <= u)
                continue;

            v_nbrs = graphview_get_neighbors(gv, v, &v_count);
            if (!v_nbrs || v_count == 0)
            {
                if (v_nbrs) pfree(v_nbrs);
                continue;
            }
            v_count = simple_neighbor_set(v_nbrs, v_count, v);

            a = j + 1;
            b = 0;
            while (a < u_count && b < v_count)
            {
                int64 ua = u_nbrs[a];
                int64 vb = v_nbrs[b];
                if (ua < vb) { a++; continue; }
                if (ua > vb) { b++; continue; }
                if (ua > v)
                {
                    int64 w = ua;
                    struct { int64 nid; uint32 status; int32 idx; } *e;

                    results[i].triangle_count++;

                    e = hash_search(id_to_idx, &v, HASH_FIND, &found);
                    if (found) results[e->idx].triangle_count++;

                    e = hash_search(id_to_idx, &w, HASH_FIND, &found);
                    if (found) results[e->idx].triangle_count++;
                }
                a++; b++;
            }
            pfree(v_nbrs);
        }
        pfree(u_nbrs);
    }

    hash_destroy(id_to_idx);
}

/*
 * Each node's triangle count over a graph view (the store's default view
 * or sql_graphview()).  results[] has one slot per node, .node_id filled
 * in; this fills .triangle_count.
 *
 * Algorithm: for each pair (u, v) with v in adj(u) and v > u, intersect
 * sorted adj(u) with sorted adj(v), counting each match w > v as one
 * triangle. Each triangle (u,v,w) contributes +1 to triangles[u],
 * triangles[v], and triangles[w].
 *
 * Complexity: O(sum over edges (u,v) of |adj(u)| + |adj(v)|), which is
 * bounded by sqrt(E) * E in the worst case.  It makes no SPI call of its
 * own; a view built by sql_graphview() read its edges earlier.
 */
static void
node_triangle_count_csr(GraphView *gv, NodeTriangleResult *results,
                        int32 node_count)
{
    int32  i;
    HASHCTL ctl;
    HTAB   *id_to_idx;
    bool    found;

    /* Build node_id -> index hash so triangle increments can be
     * applied to results[] in O(1). */
    memset(&ctl, 0, sizeof(ctl));
    ctl.keysize   = sizeof(int64);
    ctl.entrysize = sizeof(struct { int64 nid; uint32 status; int32 idx; });
    ctl.hcxt      = CurrentMemoryContext;
    id_to_idx = hash_create("node_triangle_idx",
                            node_count * 2, &ctl,
                            HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    for (i = 0; i < node_count; i++)
    {
        struct { int64 nid; uint32 status; int32 idx; } *e;
        int64 nid = results[i].node_id;
        e = hash_search(id_to_idx, &nid, HASH_ENTER, &found);
        e->idx = i;
    }

    for (i = 0; i < node_count; i++)
    {
        int64  u = results[i].node_id;
        int32  u_count = 0;
        int64 *u_nbrs;
        int32  j;

        u_nbrs = graphview_get_neighbors(gv, u, &u_count);
        if (!u_nbrs || u_count == 0)
        {
            if (u_nbrs) pfree(u_nbrs);
            continue;
        }
        u_count = simple_neighbor_set(u_nbrs, u_count, u);

        for (j = 0; j < u_count; j++)
        {
            int64  v = u_nbrs[j];
            int32  v_count = 0;
            int64 *v_nbrs;
            int32  a, b;
            CHECK_FOR_INTERRUPTS();

            if (v <= u)
                continue;   /* count each unordered triangle once */

            v_nbrs = graphview_get_neighbors(gv, v, &v_count);
            if (!v_nbrs || v_count == 0)
            {
                if (v_nbrs) pfree(v_nbrs);
                continue;
            }
            v_count = simple_neighbor_set(v_nbrs, v_count, v);

            /* Intersect u_nbrs[j+1..] with v_nbrs, take only w > v.
             * Each match is one triangle (u,v,w) — credit all three. */
            a = j + 1;
            b = 0;
            while (a < u_count && b < v_count)
            {
                int64 ua = u_nbrs[a];
                int64 vb = v_nbrs[b];
                if (ua < vb) { a++; continue; }
                if (ua > vb) { b++; continue; }
                if (ua > v)
                {
                    int64 w = ua;
                    struct { int64 nid; uint32 status; int32 idx; } *e;

                    /* +1 to u and v always (they are by construction in
                     * results[]); +1 to w only if w is also in results[]. */
                    results[i].triangle_count++;

                    e = hash_search(id_to_idx, &v, HASH_FIND, &found);
                    if (found) results[e->idx].triangle_count++;

                    e = hash_search(id_to_idx, &w, HASH_FIND, &found);
                    if (found) results[e->idx].triangle_count++;
                }
                a++; b++;
            }
            pfree(v_nbrs);
        }
        pfree(u_nbrs);
    }

    hash_destroy(id_to_idx);
}

/*
 * pdb_node_triangle_count(undirected boolean, top_k integer)
 *     -> TABLE(node_id bigint, triangle_count bigint)
 *
 * Each node's triangle count, highest first, top_k rows when
 * 0 < top_k < node count.  undirected is ignored.
 */
Datum
pdb_node_triangle_count(PG_FUNCTION_ARGS)
{
    bool undirected = PG_GETARG_BOOL(0);
    int32 top_k = PG_GETARG_INT32(1);

    ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext per_query_ctx;
    MemoryContext oldcontext;

    int32 i;
    int64 *node_ids;
    int32 node_count;
    int32 return_count;
    GraphView *gv = NULL;
    bool own_spi = false;

    NodeTriangleResult *results;

    if (rsinfo == NULL || !IsA(rsinfo, ReturnSetInfo))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("function returning record called in context that cannot accept a set")));

    rsinfo->returnMode = SFRM_Materialize;

    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(2);
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_id", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "triangle_count", INT8OID, -1, 0);

    rsinfo->setDesc = tupdesc;
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->setResult = tupstore;

    MemoryContextSwitchTo(oldcontext);

    elog(LOG, "PlexariDB Node Triangle Count: Starting computation");

    /* The store's default view when there is one, otherwise a view over
     * the graph read by SQL; both go through node_triangle_count_csr().
     * graph_store_ensure_loaded() maps the store in this backend if it
     * exists, since graphview_default() returns NULL until it is mapped. */
    (void) graph_store_ensure_loaded();
    gv = graphview_default();
    if (gv == NULL)
    {
        /* every relation the SQL path reads (sql_graphview) */
        static const char *const reads[] = {"pdb_nodes", "pdb_edges"};

        /* a caller row security restricts: the masked view of what its
         * policies admit, where the store can give one */
        gv = algo_view_under_row_security("node_triangle_count", reads, lengthof(reads));
    }
    if (gv == NULL)
    {
        /* The SQL path: the same computation over the graph read by SQL
         * (sql_graphview), so both paths give the same rows. */
        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "PlexariDB Triangle: SPI_connect failed");
        own_spi = true;
        gv = sql_graphview();
    }
    node_ids = gv ? graphview_get_all_nodes(gv, &node_count) : NULL;
    if (node_ids == NULL || node_count == 0)
    {
        if (own_spi)
            SPI_finish();
        ereport(NOTICE, (errmsg("No nodes found")));
        PDB_TUPLESTORE_DONESTORING(tupstore);
        PG_RETURN_VOID();
    }

    results = palloc_extended(node_count * sizeof(NodeTriangleResult), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    for (i = 0; i < node_count; i++)
        results[i].node_id = node_ids[i];

    node_triangle_count_csr(gv, results, node_count);
    (void) undirected;   /* the undirected simple graph, on both paths */

    /* Highest count first. */
    qsort(results, node_count, sizeof(NodeTriangleResult), cmp_node_triangle_desc);

    return_count = (top_k > 0 && top_k < node_count) ? top_k : node_count;

    for (i = 0; i < return_count; i++)
    {
        Datum values[2];
        bool nulls[2] = {false, false};

        values[0] = Int64GetDatum(results[i].node_id);
        values[1] = Int64GetDatum(results[i].triangle_count);

        tuplestore_putvalues(tupstore, tupdesc, values, nulls);
    }

    elog(LOG, "PlexariDB Node Triangle Count: Completed (path=%s)",
         own_spi ? "SQL" : "store");

    /* Freed before SPI_finish: on the SQL path they are in the
     * connection's memory, which SPI_finish frees. */
    pfree(node_ids);
    pfree(results);

    if (own_spi)
        SPI_finish();
    PDB_TUPLESTORE_DONESTORING(tupstore);

    PG_RETURN_VOID();
}

/*
 * ============================================================================
 * END OF TRIANGLE COUNTING
 * ============================================================================
 */

/*
 * ============================================================================
 * CLUSTERING COEFFICIENT
 * ============================================================================
 * The local clustering coefficient of node v is
 *   C(v) = (2 * triangles through v) / (degree(v) * (degree(v) - 1)),
 * the share of v's neighbor pairs that are themselves joined, between 0
 * and 1.  The global coefficient here is the average of the local ones
 * over every node.
 */


/*
 * pdb_clustering_coefficient(undirected boolean, top_k integer)
 *     -> TABLE(node_id bigint, clustering_coefficient float8)
 *
 * Each node's local clustering coefficient, highest first, top_k rows
 * when 0 < top_k < node count.  undirected is ignored.
 */
Datum
pdb_clustering_coefficient(PG_FUNCTION_ARGS)
{
    bool undirected = PG_GETARG_BOOL(0);
    int32 top_k = PG_GETARG_INT32(1);

    ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext per_query_ctx;
    MemoryContext oldcontext;

    int32 i;
    int32 node_count;
    int32 return_count;

    typedef struct {
        int64 node_id;
        float8 coefficient;
    } ClusteringResult;

    ClusteringResult *results;

    if (rsinfo == NULL || !IsA(rsinfo, ReturnSetInfo))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("function returning record called in context that cannot accept a set")));

    rsinfo->returnMode = SFRM_Materialize;

    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(2);
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_id", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "clustering_coefficient", FLOAT8OID, -1, 0);

    rsinfo->setDesc = tupdesc;
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->setResult = tupstore;

    MemoryContextSwitchTo(oldcontext);

    elog(LOG, "PlexariDB Clustering Coefficient: Starting computation");

    /* The results go in the caller's context, which SPI_finish leaves alone. */
    MemoryContext caller_ctx = CurrentMemoryContext;

    /* The store's default view when its base answers for the caller's
     * snapshot; otherwise the same computation over the graph read by SQL
     * (sql_graphview), so both paths give the same rows. */
    {
        GraphView *gv = NULL;
        bool own_spi = false;

        (void) graph_store_ensure_loaded();
        gv = graphview_default();
        if (gv == NULL)
        {
            /* every relation the SQL path reads (sql_graphview) */
            static const char *const reads[] = {"pdb_nodes", "pdb_edges"};

            /* a caller row security restricts: the masked view of what its
             * policies admit, where the store can give one */
            gv = algo_view_under_row_security("clustering_coefficient", reads, lengthof(reads));
        }
        if (gv == NULL)
        {
            if (SPI_connect() != SPI_OK_CONNECT)
                elog(ERROR, "PlexariDB Clustering: SPI_connect failed");
            own_spi = true;
            gv = sql_graphview();
        }
        if (gv != NULL)
        {
            int64 *gv_nodes;
            int32  gv_node_count;
            NodeClusteringResult *cresults;

            gv_nodes = graphview_get_all_nodes(gv, &gv_node_count);
            if (gv_nodes != NULL && gv_node_count > 0)
            {
                cresults = MemoryContextAllocExtended(caller_ctx, gv_node_count *
                                                   sizeof(NodeClusteringResult), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
                for (i = 0; i < gv_node_count; i++)
                    cresults[i].node_id = gv_nodes[i];

                node_clustering_csr(gv, cresults, gv_node_count);
                pfree(gv_nodes);
                (void) undirected;  /* the undirected simple graph, on both paths */

                /* Compute each coefficient; the rows go in the caller's
                 * context. */
                node_count = gv_node_count;
                results = MemoryContextAllocExtended(caller_ctx, node_count * sizeof(ClusteringResult), MCXT_ALLOC_HUGE);
                for (i = 0; i < node_count; i++)
                {
                    int32  d = cresults[i].degree;
                    int32  t = cresults[i].triangle_count;
                    int64  max_t = (int64) d * (int64) (d - 1) / 2;

                    results[i].node_id = cresults[i].node_id;
                    results[i].coefficient = (max_t > 0)
                        ? (float8) t / (float8) max_t : 0.0;
                }
                pfree(cresults);

                /* Highest coefficient first. */
                {
                    int32 j;
                    for (i = 0; i < node_count - 1; i++)
                    {
                        CHECK_FOR_INTERRUPTS();
                        for (j = 0; j < node_count - i - 1; j++)
                        {
                            if (results[j].coefficient < results[j + 1].coefficient)
                            {
                                ClusteringResult tmp = results[j];
                                results[j] = results[j + 1];
                                results[j + 1] = tmp;
                            }
                        }
                    }
                }

                return_count = (top_k > 0 && top_k < node_count)
                    ? top_k : node_count;
                for (i = 0; i < return_count; i++)
                {
                    Datum vals[2];
                    bool nulls[2] = {false, false};
                    vals[0] = Int64GetDatum(results[i].node_id);
                    vals[1] = Float8GetDatum(results[i].coefficient);
                    tuplestore_putvalues(tupstore, tupdesc, vals, nulls);
                }

                elog(LOG, "PlexariDB Clustering Coefficient: %s path, %d nodes",
                     own_spi ? "SQL" : "store", node_count);
                if (own_spi)
                    SPI_finish();
                PDB_TUPLESTORE_DONESTORING(tupstore);
                PG_RETURN_VOID();
            }
            if (gv_nodes) pfree(gv_nodes);
        }
        if (own_spi)
            SPI_finish();
    }

    ereport(NOTICE, (errmsg("No nodes found")));
    PDB_TUPLESTORE_DONESTORING(tupstore);
    PG_RETURN_VOID();
}

/*
 * pdb_global_clustering_coefficient(undirected boolean) -> float8
 *
 * The average local clustering coefficient over every node.  undirected
 * is ignored.
 */
Datum
pdb_global_clustering_coefficient(PG_FUNCTION_ARGS)
{
    bool undirected = PG_GETARG_BOOL(0);
    int32 i;

    elog(LOG, "PlexariDB Global Clustering Coefficient: Starting computation");

    /* The store's default view when its base answers for the caller's
     * snapshot; otherwise the same computation over the graph read by SQL
     * (sql_graphview).  The average is over every node. */
    {
        GraphView *gv = NULL;
        bool own_spi = false;

        (void) graph_store_ensure_loaded();
        gv = graphview_default();
        if (gv == NULL)
        {
            /* every relation the SQL path reads (sql_graphview) */
            static const char *const reads[] = {"pdb_nodes", "pdb_edges"};

            /* a caller row security restricts: the masked view of what its
             * policies admit, where the store can give one */
            gv = algo_view_under_row_security("global_clustering_coefficient", reads, lengthof(reads));
        }
        if (gv == NULL)
        {
            if (SPI_connect() != SPI_OK_CONNECT)
                elog(ERROR, "PlexariDB Clustering: SPI_connect failed");
            own_spi = true;
            gv = sql_graphview();
        }
        if (gv != NULL)
        {
            int64 *gv_nodes;
            int32  gv_node_count;
            NodeClusteringResult *cresults;
            float8 sum = 0.0;

            gv_nodes = graphview_get_all_nodes(gv, &gv_node_count);
            if (gv_nodes != NULL && gv_node_count > 0)
            {
                cresults = palloc_extended(gv_node_count *
                                    sizeof(NodeClusteringResult), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
                for (i = 0; i < gv_node_count; i++)
                    cresults[i].node_id = gv_nodes[i];

                node_clustering_csr(gv, cresults, gv_node_count);
                pfree(gv_nodes);
                (void) undirected;

                for (i = 0; i < gv_node_count; i++)
                {
                    int32 d = cresults[i].degree;
                    int32 t = cresults[i].triangle_count;
                    int64 max_t = (int64) d * (int64) (d - 1) / 2;
                    if (max_t > 0)
                        sum += (float8) t / (float8) max_t;
                }
                pfree(cresults);

                elog(LOG, "PlexariDB Global Clustering: %s path, %d nodes",
                     own_spi ? "SQL" : "store", gv_node_count);
                if (own_spi)
                    SPI_finish();
                PG_RETURN_FLOAT8(sum / (float8) gv_node_count);
            }
            if (gv_nodes) pfree(gv_nodes);
        }
        if (own_spi)
            SPI_finish();
    }

    ereport(WARNING, (errmsg("No nodes found")));
    PG_RETURN_FLOAT8(0.0);
}

/*
 * ============================================================================
 * END OF CLUSTERING COEFFICIENT
 * ============================================================================
 */

/* pdb_connected_components is in connected_components.c. */


/* ============================================================================
 * GRAPH DIAMETER AND RADIUS
 * ============================================================================
 * A node's eccentricity is the longest shortest-path distance from it to a
 * node it reaches, treating relationships as undirected.  The diameter is
 * the largest eccentricity and the radius the smallest.  Both run on the
 * SQL path only, with a breadth-first search from every node that has a
 * relationship, O(V * (V + E)).
 */

/* One node's neighbors, as positions in GraphStructure.node_ids. */
typedef struct {
    int32 *neighbors;
    int32 neighbor_count;
    int32 neighbor_capacity;
} AdjacencyList;

typedef struct {
    AdjacencyList *adj_lists;  /* indexed by position, not by node id */
    int64 *node_ids;           /* position -> node id */
    int32 node_count;
    HTAB *node_id_to_index;    /* node id -> position (NodeIndexEntry) */
} GraphStructure;


/*
 * The current graph's undirected adjacency, read through the caller's SPI
 * connection.  Only nodes with a relationship are included.  Returns NULL
 * when a query fails.
 */
static GraphStructure *
load_graph_structure(void)
{
    GraphStructure *graph;
    StringInfoData query;
    int ret, i;
    HASHCTL hash_ctl;
    int gid = get_current_graph_id();

    graph = palloc0(sizeof(GraphStructure));

    /* Every node at either end of a relationship. */
    initStringInfo(&query);
    appendStringInfoString(&query,
        "SELECT DISTINCT node_id FROM ("
        " SELECT e.from_node AS node_id FROM pdb_edges_undirected e ");
    pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
    appendStringInfoString(&query,
        " UNION"
        " SELECT e2.to_node AS node_id FROM pdb_edges_undirected e2 ");
    pdb_scope_join(&query, "e2", PDB_SCOPE_EDGE, gid);
    appendStringInfoString(&query,
        ") AS nodes ORDER BY node_id");

    ret = SPI_execute(query.data, true, 0);
    pfree(query.data);

    if (ret != SPI_OK_SELECT)
        return NULL;

    graph->node_count = SPI_processed;
    if (graph->node_count == 0)
        return graph;

    graph->node_ids = palloc_extended(graph->node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    graph->adj_lists = palloc_extended(graph->node_count * sizeof(AdjacencyList), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    memset(&hash_ctl, 0, sizeof(hash_ctl));
    hash_ctl.keysize = sizeof(int64);
    hash_ctl.entrysize = sizeof(NodeIndexEntry);
    hash_ctl.hcxt = CurrentMemoryContext;
    graph->node_id_to_index = hash_create("node_id_to_index",
                                          graph->node_count,
                                          &hash_ctl,
                                          HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);

    for (i = 0; i < graph->node_count; i++)
    {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        NodeIndexEntry *entry;
        bool found;

        graph->node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));

        entry = (NodeIndexEntry *) hash_search(graph->node_id_to_index,
                                               &graph->node_ids[i],
                                               HASH_ENTER,
                                               &found);
        entry->array_index = i;
    }

    /* Read every edge and enter it at both ends. */
    initStringInfo(&query);
    appendStringInfoString(&query,
        "SELECT e.from_node, e.to_node FROM pdb_edges_undirected e ");
    pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);

    ret = SPI_execute(query.data, true, 0);
    pfree(query.data);

    if (ret == SPI_OK_SELECT)
    {
        for (i = 0; i < SPI_processed; i++)
        {
            bool isnull;
            HeapTuple tuple = SPI_tuptable->vals[i];
            int64 from_node = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
            int64 to_node = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));
            NodeIndexEntry *from_entry, *to_entry;
            AdjacencyList *from_list, *to_list;

            from_entry = (NodeIndexEntry *) hash_search(graph->node_id_to_index, &from_node, HASH_FIND, NULL);
            to_entry = (NodeIndexEntry *) hash_search(graph->node_id_to_index, &to_node, HASH_FIND, NULL);

            if (!from_entry || !to_entry)
                continue;

            /* Add edge from_node -> to_node */
            from_list = &graph->adj_lists[from_entry->array_index];
            if (from_list->neighbor_count >= from_list->neighbor_capacity)
            {
                from_list->neighbor_capacity = (from_list->neighbor_capacity == 0) ? 8 : from_list->neighbor_capacity * 2;
                from_list->neighbors = (from_list->neighbors == NULL)
                    ? palloc_extended(from_list->neighbor_capacity * sizeof(int32), MCXT_ALLOC_HUGE)
                    : repalloc_huge(from_list->neighbors, from_list->neighbor_capacity * sizeof(int32));
            }
            from_list->neighbors[from_list->neighbor_count++] = to_entry->array_index;

            /* Add reverse edge to_node -> from_node (undirected) */
            to_list = &graph->adj_lists[to_entry->array_index];
            if (to_list->neighbor_count >= to_list->neighbor_capacity)
            {
                to_list->neighbor_capacity = (to_list->neighbor_capacity == 0) ? 8 : to_list->neighbor_capacity * 2;
                to_list->neighbors = (to_list->neighbors == NULL)
                    ? palloc_extended(to_list->neighbor_capacity * sizeof(int32), MCXT_ALLOC_HUGE)
                    : repalloc_huge(to_list->neighbors, to_list->neighbor_capacity * sizeof(int32));
            }
            to_list->neighbors[to_list->neighbor_count++] = from_entry->array_index;
        }
    }

    return graph;
}

/* Free a GraphStructure and everything it holds. */
static void
free_graph_structure(GraphStructure *graph)
{
    int i;

    if (!graph)
        return;

    for (i = 0; i < graph->node_count; i++)
    {
        if (graph->adj_lists[i].neighbors)
            pfree(graph->adj_lists[i].neighbors);
    }

    if (graph->adj_lists)
        pfree(graph->adj_lists);
    if (graph->node_ids)
        pfree(graph->node_ids);
    if (graph->node_id_to_index)
        hash_destroy(graph->node_id_to_index);
    pfree(graph);
}

/*
 * The eccentricity of the node at node_index: the largest breadth-first
 * distance to a node it reaches.  Returns -1 when it reaches no other node.
 */
static int32
compute_eccentricity(GraphStructure *graph, int32 node_index)
{
    int32 *queue;
    int32 *distances;
    bool *visited;
    int32 queue_start = 0;
    int32 queue_end = 0;
    int32 max_distance = 0;
    int32 i;

    if (!graph || node_index < 0 || node_index >= graph->node_count)
        return -1;

    queue = palloc_extended(graph->node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    distances = palloc_extended(graph->node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    visited = palloc_extended(graph->node_count * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    queue[queue_end++] = node_index;
    visited[node_index] = true;
    distances[node_index] = 0;

    while (queue_start < queue_end)
    {
        int32 current_idx = queue[queue_start];
        int32 current_distance = distances[current_idx];
        AdjacencyList *adj_list = &graph->adj_lists[current_idx];
        CHECK_FOR_INTERRUPTS();

        queue_start++;

        for (i = 0; i < adj_list->neighbor_count; i++)
        {
            int32 neighbor_idx = adj_list->neighbors[i];

            if (!visited[neighbor_idx])
            {
                visited[neighbor_idx] = true;
                distances[neighbor_idx] = current_distance + 1;
                queue[queue_end++] = neighbor_idx;

                if (current_distance + 1 > max_distance)
                    max_distance = current_distance + 1;
            }
        }
    }

    pfree(queue);
    pfree(distances);
    pfree(visited);

    /* If only the starting node was visited, it's isolated */
    if (queue_end <= 1)
        return -1;

    return max_distance;
}

/*
 * pdb_graph_diameter() -> integer
 *
 * The largest eccentricity of any node.  On a disconnected graph that is
 * the largest within any component, since eccentricity counts only the
 * nodes a node reaches.  Returns -1 when no node has a relationship.
 */
Datum
pdb_graph_diameter(PG_FUNCTION_ARGS)
{
    GraphStructure *graph;
    int32 i;
    int32 diameter = 0;

    elog(LOG, "PlexariDB Graph Diameter: Starting computation");

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "PlexariDB Diameter: SPI_connect failed");

    graph = load_graph_structure();

    if (!graph || graph->node_count == 0)
    {
        if (graph)
            free_graph_structure(graph);
        SPI_finish();
        ereport(NOTICE, (errmsg("No nodes with edges found")));
        PG_RETURN_INT32(-1);
    }

    elog(LOG, "PlexariDB Diameter: Loaded graph with %d nodes", graph->node_count);

    /* Compute eccentricity for each node, track maximum */
    for (i = 0; i < graph->node_count; i++)
    {
        int32 eccentricity = compute_eccentricity(graph, i);
        CHECK_FOR_INTERRUPTS();

        if (eccentricity > diameter)
            diameter = eccentricity;

        if ((i + 1) % 10 == 0 || i == graph->node_count - 1)
            elog(LOG, "PlexariDB Diameter: Processed %d/%d nodes, current diameter: %d",
                 i + 1, graph->node_count, diameter);
    }

    elog(LOG, "PlexariDB Graph Diameter: Computed diameter = %d across %d nodes",
         diameter, graph->node_count);

    free_graph_structure(graph);
    SPI_finish();

    PG_RETURN_INT32(diameter);
}

/*
 * pdb_graph_radius() -> integer
 *
 * The smallest eccentricity of any node that reaches another.  Returns -1
 * when no node has a relationship.
 */
Datum
pdb_graph_radius(PG_FUNCTION_ARGS)
{
    GraphStructure *graph;
    int32 i;
    int32 radius = INT32_MAX;

    elog(LOG, "PlexariDB Graph Radius: Starting computation");

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "PlexariDB Radius: SPI_connect failed");

    graph = load_graph_structure();

    if (!graph || graph->node_count == 0)
    {
        if (graph)
            free_graph_structure(graph);
        SPI_finish();
        ereport(NOTICE, (errmsg("No nodes with edges found")));
        PG_RETURN_INT32(-1);
    }

    elog(LOG, "PlexariDB Radius: Loaded graph with %d nodes", graph->node_count);

    /* Compute eccentricity for each node, track minimum */
    for (i = 0; i < graph->node_count; i++)
    {
        int32 eccentricity = compute_eccentricity(graph, i);
        CHECK_FOR_INTERRUPTS();

        /* Skip isolated nodes (eccentricity = -1) */
        if (eccentricity >= 0 && eccentricity < radius)
            radius = eccentricity;

        if ((i + 1) % 10 == 0 || i == graph->node_count - 1)
            elog(LOG, "PlexariDB Radius: Processed %d/%d nodes, current radius: %d",
                 i + 1, graph->node_count, radius == INT32_MAX ? -1 : radius);
    }

    /* If radius is still INT32_MAX, all nodes were isolated */
    if (radius == INT32_MAX)
        radius = -1;

    elog(LOG, "PlexariDB Graph Radius: Computed radius = %d across %d nodes",
         radius, graph->node_count);

    free_graph_structure(graph);
    SPI_finish();

    PG_RETURN_INT32(radius);
}

/*
 * ============================================================================
 * END OF GRAPH DIAMETER AND RADIUS
 * ============================================================================
 */


/* The version-1 calling convention records for this file's SQL functions. */
PG_FUNCTION_INFO_V1(pdb_pagerank);
PG_FUNCTION_INFO_V1(pdb_pagerank_stream);
PG_FUNCTION_INFO_V1(pdb_betweenness_centrality);
PG_FUNCTION_INFO_V1(pdb_closeness_centrality);
PG_FUNCTION_INFO_V1(pdb_degree_centrality);
PG_FUNCTION_INFO_V1(pdb_triangle_count);
PG_FUNCTION_INFO_V1(pdb_triangle_count_typed);
PG_FUNCTION_INFO_V1(pdb_node_triangle_count);
PG_FUNCTION_INFO_V1(pdb_clustering_coefficient);
PG_FUNCTION_INFO_V1(pdb_global_clustering_coefficient);
PG_FUNCTION_INFO_V1(pdb_graph_diameter);
PG_FUNCTION_INFO_V1(pdb_graph_radius);
