/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Vehicle Routing Problem (VRP) Solver
 * =====================================
 * Find approximate solutions to the Capacitated Vehicle Routing Problem
 * (CVRP) using the Clarke-Wright savings heuristic.
 *
 * Given a weighted graph with a depot node, a number of vehicles, and
 * optional demand/capacity constraints, assign nodes to vehicle routes
 * that minimize total travel cost.
 *
 * Algorithm (Clarke-Wright Savings):
 * 1. Start with each customer on its own route (depot -> customer -> depot)
 * 2. Compute savings s(i,j) = d(depot,i) + d(depot,j) - d(i,j)
 * 3. Sort savings in decreasing order
 * 4. Merge routes when doing so respects vehicle capacity and count
 *
 * Complexity: O(V^2 log V) for savings computation and sorting
 *
 * Use Cases:
 * - Delivery route planning
 * - Field service scheduling
 * - School bus routing
 * - Waste collection optimization
 *
 * References:
 * - Clarke & Wright (1964): Scheduling of vehicles from a central depot
 * - Toth & Vigo (2014): Vehicle Routing: Problems, Methods, Applications
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/memutils.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <float.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "pdb_args.h"
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

/* Forward declarations */
PG_FUNCTION_INFO_V1(pdb_vrp_routes);
PG_FUNCTION_INFO_V1(pdb_vrp_cost);

/* One route step, a row of the set-returning function's output */
typedef struct VRPStep {
    int32 vehicle_id;
    int32 route_step;
    int64 node_id;
    float8 cost;
} VRPStep;

/* State kept across calls of the set-returning function */
typedef struct VRPState {
    VRPStep *steps;
    int32 step_count;
} VRPState;

/* Savings entry for Clarke-Wright */
typedef struct Saving {
    int32 i;        /* node index */
    int32 j;        /* node index */
    float8 value;   /* saving amount */
} Saving;

/* Route representation */
typedef struct Route {
    int32 *nodes;       /* node indices in visit order (excl depot) */
    int32 node_count;
    float8 demand;      /* total demand on this route */
    bool active;        /* false = merged into another route */
} Route;

/*
 * Build a weight matrix from edges (same pattern as tsp.c).
 * weights[i * n + j] = weight of edge from node_ids[i] to node_ids[j]
 * DBL_MAX means no direct edge.
 */
static float8 *
vrp_build_weight_matrix(int64 *node_ids, int32 node_count, MemoryContext result_ctx)
{
    float8 *weights;
    int i, j, ret;

    weights = (float8 *) pdb_dense_alloc(result_ctx, node_count, sizeof(float8), false, "vehicle routing");

    for (i = 0; i < node_count * node_count; i++)
        weights[i] = DBL_MAX;

    for (i = 0; i < node_count; i++)
        weights[i * node_count + i] = 0.0;

    {
        int gid = get_current_graph_id();
        StringInfoData q;
        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node, "
            "CAST(COALESCE(e.weight, 1.0) AS DOUBLE PRECISION) AS w FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        ret = SPI_execute(q.data, true, 0);
        pfree(q.data);
    }

    if (ret == SPI_OK_SELECT) {
        for (i = 0; i < (int) SPI_processed; i++) {
            bool isnull;
            HeapTuple tuple = SPI_tuptable->vals[i];
            int64 from_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
            int64 to_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));
            float8 weight = DatumGetFloat8(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 3, &isnull));
            int32 from_idx = -1, to_idx = -1;
            CHECK_FOR_INTERRUPTS();

            if (isnull) weight = 1.0;

            for (j = 0; j < node_count; j++) {
                if (node_ids[j] == from_id) from_idx = j;
                if (node_ids[j] == to_id) to_idx = j;
            }

            if (from_idx >= 0 && to_idx >= 0) {
                if (weight < weights[from_idx * node_count + to_idx])
                    weights[from_idx * node_count + to_idx] = weight;
                if (weight < weights[to_idx * node_count + from_idx])
                    weights[to_idx * node_count + from_idx] = weight;
            }
        }
    }

    return weights;
}

/*
 * Load demand values from node properties.
 * Looks for a "demand" key in the JSONB properties column.
 * Defaults to 1.0 if not present (unit demand).
 */
static float8 *
load_demands(int64 *node_ids, int32 node_count, MemoryContext result_ctx)
{
    float8 *demands;
    int i, j, ret;

    demands = (float8 *) MemoryContextAllocExtended(result_ctx, node_count * sizeof(float8), MCXT_ALLOC_HUGE);
    for (i = 0; i < node_count; i++)
        demands[i] = 1.0;

    {
        int gid = get_current_graph_id();
        StringInfoData q;
        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT n.node_id, "
            "CAST(COALESCE((n.properties->>'demand')::double precision, 1.0) "
            "AS DOUBLE PRECISION) FROM pdb_nodes n ");
        pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&q,
            "ORDER BY n.node_id");
        ret = SPI_execute(q.data, true, 0);
        pfree(q.data);
    }

    if (ret == SPI_OK_SELECT) {
        for (i = 0; i < (int) SPI_processed; i++) {
            bool isnull;
            HeapTuple tuple = SPI_tuptable->vals[i];
            int64 nid = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
            float8 demand = DatumGetFloat8(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));
            CHECK_FOR_INTERRUPTS();
            if (isnull) demand = 1.0;

            for (j = 0; j < node_count; j++) {
                if (node_ids[j] == nid) {
                    demands[j] = demand;
                    break;
                }
            }
        }
    }

    return demands;
}

/* Comparison function for sorting savings in decreasing order */
static int
saving_cmp(const void *a, const void *b)
{
    float8 sa = ((const Saving *) a)->value;
    float8 sb = ((const Saving *) b)->value;
    if (sa > sb) return -1;
    if (sa < sb) return 1;
    return 0;
}

/*
 * Find which route a node belongs to.
 * Returns route index or -1 if not found.
 */
static int32
find_route(Route *routes, int32 num_routes, int32 node_idx)
{
    int r, k;

    for (r = 0; r < num_routes; r++) {
        CHECK_FOR_INTERRUPTS();
        if (!routes[r].active)
            continue;
        for (k = 0; k < routes[r].node_count; k++) {
            if (routes[r].nodes[k] == node_idx)
                return r;
        }
    }
    return -1;
}

/*
 * Check if node_idx is at the start or end of its route.
 * Returns: 1 = start, 2 = end, 3 = both (single node), 0 = interior
 */
static int
route_position(Route *route, int32 node_idx)
{
    int pos = 0;

    if (route->node_count == 0)
        return 0;
    if (route->nodes[0] == node_idx)
        pos |= 1;
    if (route->nodes[route->node_count - 1] == node_idx)
        pos |= 2;
    return pos;
}

/*
 * Clarke-Wright savings heuristic for CVRP.
 *
 * depot_idx: index of depot node in node_ids array
 * num_vehicles: max number of vehicles
 * vehicle_capacity: max demand per vehicle
 * weights: weight matrix
 * demands: demand per node
 * node_count: number of nodes
 *
 * Returns array of Routes. Caller must free.
 */
static Route *
clarke_wright(int32 depot_idx, int32 num_vehicles, float8 vehicle_capacity,
              float8 *weights, float8 *demands, int32 node_count,
              int32 *out_num_routes)
{
    int32 num_customers = node_count - 1;
    int32 num_routes;
    Route *routes;
    Saving *savings;
    int32 num_savings;
    int32 ci, cj, s;
    int32 customer_idx;

    if (num_customers <= 0) {
        *out_num_routes = 0;
        return NULL;
    }

    /* Initialize one route per customer */
    routes = (Route *) palloc_extended(num_customers * sizeof(Route), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    num_routes = num_customers;

    customer_idx = 0;
    for (ci = 0; ci < node_count; ci++) {
        if (ci == depot_idx)
            continue;
        routes[customer_idx].nodes = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
        routes[customer_idx].nodes[0] = ci;
        routes[customer_idx].node_count = 1;
        routes[customer_idx].demand = demands[ci];
        routes[customer_idx].active = true;
        customer_idx++;
    }

    /* Compute savings: s(i,j) = d(depot,i) + d(depot,j) - d(i,j) */
    num_savings = num_customers * (num_customers - 1) / 2;
    if (num_savings <= 0) {
        *out_num_routes = num_routes;
        return routes;
    }

    savings = (Saving *) palloc(num_savings * sizeof(Saving));
    s = 0;
    for (ci = 0; ci < node_count; ci++) {
        if (ci == depot_idx)
            continue;
        for (cj = ci + 1; cj < node_count; cj++) {
            if (cj == depot_idx)
                continue;

            float8 d_depot_i = weights[depot_idx * node_count + ci];
            float8 d_depot_j = weights[depot_idx * node_count + cj];
            float8 d_i_j = weights[ci * node_count + cj];

            /* Skip if any edge doesn't exist */
            if (d_depot_i >= DBL_MAX || d_depot_j >= DBL_MAX || d_i_j >= DBL_MAX) {
                continue;
            }

            savings[s].i = ci;
            savings[s].j = cj;
            savings[s].value = d_depot_i + d_depot_j - d_i_j;
            s++;
        }
        CHECK_FOR_INTERRUPTS();
    }
    num_savings = s;

    /* Sort savings in decreasing order */
    if (num_savings > 0)
        qsort(savings, num_savings, sizeof(Saving), saving_cmp);

    /* Merge routes using savings */
    for (s = 0; s < num_savings; s++) {
        int32 ri, rj;
        int pos_i, pos_j;
        Route *route_i, *route_j;
        int32 active_count;
        int k;

        CHECK_FOR_INTERRUPTS();

        if (savings[s].value <= 0)
            break;

        ri = find_route(routes, num_routes, savings[s].i);
        rj = find_route(routes, num_routes, savings[s].j);

        /* Must be on different active routes */
        if (ri < 0 || rj < 0 || ri == rj)
            continue;

        route_i = &routes[ri];
        route_j = &routes[rj];

        /* Both nodes must be at route endpoints (not interior) */
        pos_i = route_position(route_i, savings[s].i);
        pos_j = route_position(route_j, savings[s].j);
        if (!(pos_i & 3) || !(pos_j & 3))
            continue;  /* at least one is interior */

        /* Check capacity constraint */
        if (vehicle_capacity > 0 &&
            route_i->demand + route_j->demand > vehicle_capacity)
            continue;

        /* Merging stops once no more than num_vehicles routes remain.
         * Merging is the only way routes go away, so when capacity
         * blocks it the answer keeps more routes than vehicles. */
        active_count = 0;
        for (k = 0; k < num_routes; k++) {
            if (routes[k].active)
                active_count++;
        }

        if (active_count <= num_vehicles)
            break;

        /* Merge route_j into route_i */
        /* Orient the routes so the merge endpoints are adjacent:
         * route_i: ... -> i  and  route_j: j -> ...
         * i must be at end of route_i and j at start of route_j */

        /* If i is at start of route_i, reverse route_i */
        if ((pos_i & 1) && !(pos_i & 2)) {
            int left = 0, right = route_i->node_count - 1;
            while (left < right) {
                int32 tmp = route_i->nodes[left];
                route_i->nodes[left] = route_i->nodes[right];
                route_i->nodes[right] = tmp;
                left++;
                right--;
            }
        }

        /* If j is at end of route_j, reverse route_j */
        if ((pos_j & 2) && !(pos_j & 1)) {
            int left = 0, right = route_j->node_count - 1;
            while (left < right) {
                int32 tmp = route_j->nodes[left];
                route_j->nodes[left] = route_j->nodes[right];
                route_j->nodes[right] = tmp;
                left++;
                right--;
            }
        }

        /* Append route_j nodes to route_i */
        for (k = 0; k < route_j->node_count; k++) {
            route_i->nodes[route_i->node_count] = route_j->nodes[k];
            route_i->node_count++;
        }
        route_i->demand += route_j->demand;

        /* Deactivate route_j */
        route_j->active = false;
    }

    pfree(savings);

    *out_num_routes = num_routes;
    return routes;
}

/*
 * Compute total cost of all routes (sum of depot->route->depot distances).
 */
static float8
compute_total_cost(Route *routes, int32 num_routes, int32 depot_idx,
                   float8 *weights, int32 node_count)
{
    float8 total = 0.0;
    int r;

    for (r = 0; r < num_routes; r++) {
        Route *rt;
        int k;
        int32 prev;
        CHECK_FOR_INTERRUPTS();

        if (!routes[r].active)
            continue;

        rt = &routes[r];
        if (rt->node_count == 0)
            continue;

        /* depot -> first customer */
        prev = depot_idx;
        for (k = 0; k < rt->node_count; k++) {
            float8 d = weights[prev * node_count + rt->nodes[k]];
            if (d >= DBL_MAX)
                return DBL_MAX;
            total += d;
            prev = rt->nodes[k];
        }
        /* last customer -> depot */
        {
            float8 d = weights[prev * node_count + depot_idx];
            if (d >= DBL_MAX)
                return DBL_MAX;
            total += d;
        }
    }

    return total;
}

/*
 * pdb_vrp_routes
 *
 * Solve the Capacitated Vehicle Routing Problem using Clarke-Wright
 * savings heuristic. Returns the route assignments for each vehicle.
 *
 * Parameters:
 *   depot_id          - Node ID of the depot/warehouse (BIGINT)
 *   num_vehicles      - Number of vehicles (INTEGER, default 2)
 *   vehicle_capacity  - Max demand per vehicle (FLOAT8, default 0 = unlimited)
 *
 * Returns:
 *   SET OF (vehicle_id INTEGER, route_step INTEGER, node_id BIGINT,
 *           cost DOUBLE PRECISION)
 */
Datum
pdb_vrp_routes(PG_FUNCTION_ARGS)
{
    PDB_REQUIRE_ARGS(0, "depot_id");
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        MemoryContext caller_ctx;
        TupleDesc tupdesc;
        int64 depot_id = PG_GETARG_INT64(0);
        int32 num_vehicles = PG_NARGS() > 1 && !PG_ARGISNULL(1) ? PG_GETARG_INT32(1) : 2;
        float8 vehicle_capacity = PG_NARGS() > 2 && !PG_ARGISNULL(2) ? PG_GETARG_FLOAT8(2) : 0.0;
        int64 *node_ids;
        int32 node_count;
        float8 *weights;
        float8 *demands;
        int32 depot_idx = -1;
        Route *routes;
        int32 num_routes;
        VRPState *state;
        int32 total_steps;
        int32 step_idx;
        int32 vehicle_id;
        int i, ret, r;

        funcctx = SRF_FIRSTCALL_INIT();
        caller_ctx = CurrentMemoryContext;

        if (num_vehicles < 1)
            ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                    errmsg("num_vehicles must be at least 1")));

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        {
            int gid = get_current_graph_id();
            StringInfoData q;
            initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT n.node_id FROM pdb_nodes n ");
            pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
            appendStringInfoString(&q,
                "ORDER BY n.node_id");
            ret = SPI_execute(q.data, true, 0);
            pfree(q.data);
        }
        if (ret != SPI_OK_SELECT)
            elog(ERROR, "Failed to fetch nodes");

        node_count = SPI_processed;
        if (node_count == 0) {
            SPI_finish();
            funcctx->max_calls = 0;
            SRF_RETURN_DONE(funcctx);
        }

        node_ids = (int64 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int64), MCXT_ALLOC_HUGE);
        for (i = 0; i < node_count; i++) {
            bool isnull;
            HeapTuple tuple = SPI_tuptable->vals[i];
            node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
            if (node_ids[i] == depot_id)
                depot_idx = i;
        }

        if (depot_idx < 0) {
            SPI_finish();
            ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                    errmsg("depot node " INT64_FORMAT " not found", depot_id)));
        }

        weights = vrp_build_weight_matrix(node_ids, node_count, caller_ctx);
        demands = load_demands(node_ids, node_count, caller_ctx);

        SPI_finish();

        /* Depot has no demand */
        demands[depot_idx] = 0.0;

        /* Solve VRP */
        routes = clarke_wright(depot_idx, num_vehicles, vehicle_capacity,
                               weights, demands, node_count, &num_routes);

        /* Count total output steps: for each route, depot + customers + depot */
        total_steps = 0;
        for (r = 0; r < num_routes; r++) {
            if (routes && routes[r].active && routes[r].node_count > 0)
                total_steps += routes[r].node_count + 2;  /* depot + customers + depot */
        }

        if (total_steps == 0) {
            if (routes) pfree(routes);
            pfree(node_ids);
            pfree(weights);
            pfree(demands);
            funcctx->max_calls = 0;
            SRF_RETURN_DONE(funcctx);
        }

        /* Build output steps in multi_call context */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = (VRPState *) palloc(sizeof(VRPState));
        state->steps = (VRPStep *) palloc_extended(total_steps * sizeof(VRPStep), MCXT_ALLOC_HUGE);
        state->step_count = total_steps;

        step_idx = 0;
        vehicle_id = 1;
        for (r = 0; r < num_routes; r++) {
            Route *rt;
            int k;
            int32 prev_idx;
            CHECK_FOR_INTERRUPTS();

            if (!routes || !routes[r].active || routes[r].node_count == 0)
                continue;

            rt = &routes[r];

            /* Depot start */
            state->steps[step_idx].vehicle_id = vehicle_id;
            state->steps[step_idx].route_step = 0;
            state->steps[step_idx].node_id = node_ids[depot_idx];
            state->steps[step_idx].cost = 0.0;
            step_idx++;

            /* Customer visits */
            prev_idx = depot_idx;
            for (k = 0; k < rt->node_count; k++) {
                float8 d = weights[prev_idx * node_count + rt->nodes[k]];
                state->steps[step_idx].vehicle_id = vehicle_id;
                state->steps[step_idx].route_step = k + 1;
                state->steps[step_idx].node_id = node_ids[rt->nodes[k]];
                state->steps[step_idx].cost = (d < DBL_MAX) ? d : 0.0;
                step_idx++;
                prev_idx = rt->nodes[k];
            }

            /* Return to depot */
            {
                float8 d = weights[prev_idx * node_count + depot_idx];
                state->steps[step_idx].vehicle_id = vehicle_id;
                state->steps[step_idx].route_step = rt->node_count + 1;
                state->steps[step_idx].node_id = node_ids[depot_idx];
                state->steps[step_idx].cost = (d < DBL_MAX) ? d : 0.0;
                step_idx++;
            }

            vehicle_id++;
        }

        state->step_count = step_idx;

        tupdesc = CreateTemplateTupleDesc(4);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "vehicle_id", INT4OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "route_step", INT4OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 3, "node_id", INT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 4, "cost", FLOAT8OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);

        funcctx->user_fctx = state;
        funcctx->max_calls = state->step_count;

        MemoryContextSwitchTo(oldcontext);

        /* Cleanup */
        if (routes) {
            for (r = 0; r < num_routes; r++) {
                if (routes[r].nodes) pfree(routes[r].nodes);
            }
            pfree(routes);
        }
        pfree(node_ids);
        pfree(weights);
        pfree(demands);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        VRPState *state = (VRPState *) funcctx->user_fctx;
        int32 idx = funcctx->call_cntr;

        values[0] = Int32GetDatum(state->steps[idx].vehicle_id);
        values[1] = Int32GetDatum(state->steps[idx].route_step);
        values[2] = Int64GetDatum(state->steps[idx].node_id);
        values[3] = Float8GetDatum(state->steps[idx].cost);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_vrp_cost
 *
 * Return just the total cost of the VRP solution.
 *
 * Parameters:
 *   depot_id          - Node ID of the depot/warehouse (BIGINT)
 *   num_vehicles      - Number of vehicles (INTEGER, default 2)
 *   vehicle_capacity  - Max demand per vehicle (FLOAT8, default 0 = unlimited)
 *
 * Returns:
 *   DOUBLE PRECISION - Total cost of all routes, or NULL if infeasible.
 */
Datum
pdb_vrp_cost(PG_FUNCTION_ARGS)
{
    PDB_REQUIRE_ARGS(0, "depot_id");
    int64 depot_id = PG_GETARG_INT64(0);
    int32 num_vehicles = PG_NARGS() > 1 && !PG_ARGISNULL(1) ? PG_GETARG_INT32(1) : 2;
    float8 vehicle_capacity = PG_NARGS() > 2 && !PG_ARGISNULL(2) ? PG_GETARG_FLOAT8(2) : 0.0;
    int64 *node_ids;
    int32 node_count;
    float8 *weights;
    float8 *demands;
    int32 depot_idx = -1;
    Route *routes;
    int32 num_routes;
    float8 total_cost;
    MemoryContext caller_ctx;
    int i, ret, r;

    if (num_vehicles < 1)
        ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                errmsg("num_vehicles must be at least 1")));

    caller_ctx = CurrentMemoryContext;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    {
        int gid = get_current_graph_id();
        StringInfoData q;
        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&q,
            "ORDER BY n.node_id");
        ret = SPI_execute(q.data, true, 0);
        pfree(q.data);
    }
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "Failed to fetch nodes");

    node_count = SPI_processed;
    if (node_count == 0) {
        SPI_finish();
        PG_RETURN_NULL();
    }

    node_ids = (int64 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < node_count; i++) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
        if (node_ids[i] == depot_id)
            depot_idx = i;
    }

    if (depot_idx < 0) {
        SPI_finish();
        ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                errmsg("depot node " INT64_FORMAT " not found", depot_id)));
    }

    weights = vrp_build_weight_matrix(node_ids, node_count, caller_ctx);
    demands = load_demands(node_ids, node_count, caller_ctx);

    SPI_finish();

    demands[depot_idx] = 0.0;

    routes = clarke_wright(depot_idx, num_vehicles, vehicle_capacity,
                           weights, demands, node_count, &num_routes);

    total_cost = compute_total_cost(routes, num_routes, depot_idx, weights, node_count);

    /* Cleanup */
    if (routes) {
        for (r = 0; r < num_routes; r++) {
            if (routes[r].nodes) pfree(routes[r].nodes);
        }
        pfree(routes);
    }
    pfree(node_ids);
    pfree(weights);
    pfree(demands);

    if (total_cost >= DBL_MAX)
        PG_RETURN_NULL();

    PG_RETURN_FLOAT8(total_cost);
}
