/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Pearson Correlation Coefficient (Pearson Similarity)
 * ====================================================
 * Measures linear correlation between two vectors of values.
 *
 * The Pearson correlation coefficient measures the strength and direction of
 * linear relationship between two variables. It's widely used in recommendation
 * systems for collaborative filtering.
 *
 * Formula:
 *   r = Σ((Xi - X̄)(Yi - Ȳ)) / √(Σ(Xi - X̄)² × Σ(Yi - Ȳ)²)
 *
 * Where:
 *   Xi, Yi = individual values
 *   X̄, Ȳ = means of X and Y
 *
 * Result Range: [-1, 1]
 *   +1 = perfect positive correlation (both increase together)
 *    0 = no correlation
 *   -1 = perfect negative correlation (one increases, other decreases)
 *
 * Key Differences from Other Similarities:
 * - Jaccard: Set overlap (presence/absence)
 * - Cosine: Angle between vectors (direction)
 * - Pearson: Linear correlation (trend agreement)
 *
 * Pearson vs Cosine:
 * - Pearson is mean-centered (accounts for different rating scales)
 * - Cosine is not mean-centered (raw vector angles)
 * - Pearson better for ratings with different baselines
 * - Example: User A rates 4-5, User B rates 1-2 (same preferences, different scales)
 *   - Cosine: Low similarity (different magnitudes)
 *   - Pearson: High correlation (same trend)
 *
 * Use Cases:
 * - Collaborative filtering (user-user, item-item similarity)
 * - Recommendation systems (Netflix, Amazon)
 * - Feature correlation analysis
 * - Anomaly detection (items that don't correlate with expectations)
 * - A/B testing (correlation between variants)
 *
 * References:
 * - Pearson (1895): "Correlation coefficient"
 * - Herlocker et al. (2004): "Evaluating collaborative filtering recommender systems"
 * - Ricci et al. (2011): "Recommender Systems Handbook"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/array.h"
#include "catalog/pg_type.h"
#include <math.h>
#include "pdb_args.h"

/* Forward declarations */
PG_FUNCTION_INFO_V1(pdb_pearson_similarity);

/*
 * Compute Pearson correlation coefficient between two arrays
 */
static float8
compute_pearson(float4 *vec1, int32 len1, float4 *vec2, int32 len2)
{
    float8 mean1 = 0.0;
    float8 mean2 = 0.0;
    float8 sum_sq1 = 0.0;
    float8 sum_sq2 = 0.0;
    float8 sum_coproduct = 0.0;
    int i;

    /* Vectors must be same length */
    if (len1 != len2)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("vectors must have the same length: %d vs %d", len1, len2)));

    if (len1 == 0)
        return 0.0;  /* Empty vectors */

    if (len1 == 1)
        return 0.0;  /* Need at least 2 points for correlation */

    /* Compute means */
    for (i = 0; i < len1; i++) {
        mean1 += (float8)vec1[i];
        mean2 += (float8)vec2[i];
    }
    mean1 /= (float8)len1;
    mean2 /= (float8)len1;

    /* Compute sum of squared differences and coproduct */
    for (i = 0; i < len1; i++) {
        float8 diff1 = (float8)vec1[i] - mean1;
        float8 diff2 = (float8)vec2[i] - mean2;

        sum_sq1 += diff1 * diff1;
        sum_sq2 += diff2 * diff2;
        sum_coproduct += diff1 * diff2;
    }

    /* Handle zero variance (constant vectors) */
    if (sum_sq1 == 0.0 || sum_sq2 == 0.0)
        return 0.0;

    /* Compute correlation coefficient */
    return sum_coproduct / sqrt(sum_sq1 * sum_sq2);
}

/*
 * pdb_pearson_similarity
 *
 * Compute Pearson correlation coefficient between two vectors.
 *
 * Pearson correlation measures the strength and direction of linear relationship
 * between two variables. It's mean-centered, making it better than cosine similarity
 * for comparing ratings or features with different baselines.
 *
 * Parameters:
 *   vector1: First vector (REAL[])
 *   vector2: Second vector (REAL[])
 *
 * Returns:
 *   Pearson correlation coefficient [-1, 1] (REAL)
 *
 * Interpretation:
 *   +1.0 = Perfect positive correlation (both increase together)
 *    0.0 = No correlation
 *   -1.0 = Perfect negative correlation (one increases, other decreases)
 *
 * Common Thresholds:
 *   |r| > 0.7 = Strong correlation
 *   |r| > 0.4 = Moderate correlation
 *   |r| > 0.2 = Weak correlation
 *   |r| < 0.2 = No correlation
 *
 * Examples:
 *   -- Perfect positive correlation
 *   SELECT pdb_pearson_similarity(
 *     ARRAY[1,2,3,4,5]::real[],
 *     ARRAY[2,4,6,8,10]::real[]
 *   );  -- Returns: 1.0
 *
 *   -- Perfect negative correlation
 *   SELECT pdb_pearson_similarity(
 *     ARRAY[1,2,3,4,5]::real[],
 *     ARRAY[5,4,3,2,1]::real[]
 *   );  -- Returns: -1.0
 *
 *   -- No correlation
 *   SELECT pdb_pearson_similarity(
 *     ARRAY[1,2,3,4,5]::real[],
 *     ARRAY[1,1,1,1,1]::real[]
 *   );  -- Returns: 0.0
 *
 *   -- User-User similarity (collaborative filtering)
 *   WITH user_ratings AS (
 *     SELECT
 *       user_id,
 *       array_agg(rating ORDER BY item_id) AS ratings
 *     FROM ratings
 *     WHERE user_id IN (1, 2)
 *     GROUP BY user_id
 *   )
 *   SELECT pdb_pearson_similarity(
 *     (SELECT ratings FROM user_ratings WHERE user_id = 1),
 *     (SELECT ratings FROM user_ratings WHERE user_id = 2)
 *   ) AS similarity;
 *
 *   -- Item-Item similarity
 *   WITH item_ratings AS (
 *     SELECT
 *       item_id,
 *       array_agg(rating ORDER BY user_id) AS ratings
 *     FROM ratings
 *     WHERE item_id IN (101, 102)
 *     GROUP BY item_id
 *   )
 *   SELECT pdb_pearson_similarity(
 *     (SELECT ratings FROM item_ratings WHERE item_id = 101),
 *     (SELECT ratings FROM item_ratings WHERE item_id = 102)
 *   ) AS similarity;
 *
 * Use Cases:
 *   - Collaborative filtering recommendation systems
 *   - User similarity for personalized recommendations
 *   - Item similarity for "customers also bought" features
 *   - Feature correlation analysis
 *   - Anomaly detection (items with unexpected correlations)
 *
 * Performance:
 *   - O(n) where n = vector length
 *   - Two passes: one for means, one for correlation
 *   - Memory: O(1) additional space
 */
Datum
pdb_pearson_similarity(PG_FUNCTION_ARGS)
{
    ArrayType *array1, *array2;
    float4 *vec1, *vec2;
    int32 len1, len2;
    float8 correlation;

    /* Get parameters */
    if (PG_ARGISNULL(0) || PG_ARGISNULL(1))
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("vectors cannot be NULL")));

    array1 = PG_GETARG_ARRAYTYPE_P(0);
    array2 = PG_GETARG_ARRAYTYPE_P(1);

    /* Extract vectors */
    vec1 = (float4 *) pdb_array_values(array1, FLOAT4OID, "the first vector", &len1);
    vec2 = (float4 *) pdb_array_values(array2, FLOAT4OID, "the second vector", &len2);

    /* Compute Pearson correlation */
    correlation = compute_pearson(vec1, len1, vec2, len2);

    PG_RETURN_FLOAT4((float4)correlation);
}
