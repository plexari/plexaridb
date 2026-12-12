/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * simd_vector_ops.c — cosine similarity and Euclidean distance over
 * float4 arrays, with SIMD (single instruction, multiple data) loops
 *
 * pdb_simd_cosine_similarity() and pdb_simd_euclidean_distance() pick, on
 * each call, an AVX2 loop (eight floats at a time) on x86-64, a NEON loop
 * (four at a time) on AArch64, or a plain scalar loop.  The hybrid search
 * and the vector helpers in plexaridb.c call them.  pdb_simd_init(), run at
 * load time, asks the CPU for AVX2 once.  The Makefile compiles x86-64
 * builds with -mavx2, so that check only chooses among this file's loops;
 * it does not let the library run on a CPU without AVX2.
 */

#include "plexaridb.h"
#include <math.h>

/* CPU feature detection */
#ifdef __x86_64__
#include <cpuid.h>
#include <immintrin.h>
#define PDB_HAS_X86_64 1
#endif

#ifdef __aarch64__
#include <arm_neon.h>
#define PDB_HAS_NEON 1
#endif

/* SIMD capability flags */
static bool simd_avx2_available = false;
static bool simd_neon_available = false;
static bool simd_initialized = false;

/* Function prototypes */
static void detect_simd_capabilities(void);
static float4 vector_dot_product_avx2(const float4 *a, const float4 *b, int len);
static float4 vector_dot_product_neon(const float4 *a, const float4 *b, int len);
static float4 vector_dot_product_scalar(const float4 *a, const float4 *b, int len);
static float4 vector_magnitude_avx2(const float4 *vec, int len);
static float4 vector_magnitude_neon(const float4 *vec, int len);
static float4 vector_magnitude_scalar(const float4 *vec, int len);

/*
 * Detect the CPU's SIMD support once per backend and log what was found.
 * The distance functions call this themselves if nothing has yet.
 */
void
pdb_simd_init(void)
{
    if (simd_initialized)
        return;
    
    detect_simd_capabilities();
    simd_initialized = true;
    
    elog(LOG, "PlexariDB SIMD: Initialized with AVX2=%s, NEON=%s",
         simd_avx2_available ? "YES" : "NO",
         simd_neon_available ? "YES" : "NO");
}

/*
 * Set the capability flags: AVX2 from CPUID leaf 7, NEON whenever the
 * build targets AArch64.
 */
static void
detect_simd_capabilities(void)
{
#ifdef PDB_HAS_X86_64
    unsigned int eax, ebx, ecx, edx;
    
    /* Check for AVX2 support */
    if (__get_cpuid_count(7, 0, &eax, &ebx, &ecx, &edx))
    {
        if (ebx & (1 << 5))  /* AVX2 bit */
        {
            simd_avx2_available = true;
        }
    }
#endif

#ifdef PDB_HAS_NEON
    /* NEON is standard on AArch64 */
    simd_neon_available = true;
#endif
}

/*
 * Cosine similarity of two float4 arrays of length len.  Returns 0 when
 * either vector has zero length.
 */
float4
pdb_simd_cosine_similarity(const float4 *vec1, const float4 *vec2, int len)
{
    float4 dot_product, norm1, norm2;
    
    if (!simd_initialized)
        pdb_simd_init();
    
    /* Choose best available implementation */
#ifdef PDB_HAS_X86_64
    if (simd_avx2_available)
    {
        dot_product = vector_dot_product_avx2(vec1, vec2, len);
        norm1 = vector_magnitude_avx2(vec1, len);
        norm2 = vector_magnitude_avx2(vec2, len);
    }
    else
#endif
#ifdef PDB_HAS_NEON
    if (simd_neon_available)
    {
        dot_product = vector_dot_product_neon(vec1, vec2, len);
        norm1 = vector_magnitude_neon(vec1, len);
        norm2 = vector_magnitude_neon(vec2, len);
    }
    else
#endif
    {
        /* Scalar fallback */
        dot_product = vector_dot_product_scalar(vec1, vec2, len);
        norm1 = vector_magnitude_scalar(vec1, len);
        norm2 = vector_magnitude_scalar(vec2, len);
    }
    
    if (norm1 == 0.0f || norm2 == 0.0f)
        return 0.0f;
    
    return dot_product / (norm1 * norm2);
}

/*
 * Euclidean distance between two float4 arrays of length len.
 */
float4
pdb_simd_euclidean_distance(const float4 *vec1, const float4 *vec2, int len)
{
    float4 sum_squares = 0.0f;
    int i;
    
    if (!simd_initialized)
        pdb_simd_init();
    
#ifdef PDB_HAS_X86_64
    if (simd_avx2_available)
    {
        __m256 sum_vec = _mm256_setzero_ps();
        const int simd_len = len & ~7;  /* Process 8 floats at a time */
        
        /* SIMD loop - process 8 elements at once */
        for (i = 0; i < simd_len; i += 8)
        {
            __m256 a = _mm256_loadu_ps(&vec1[i]);
            __m256 b = _mm256_loadu_ps(&vec2[i]);
            __m256 diff = _mm256_sub_ps(a, b);
            __m256 squared = _mm256_mul_ps(diff, diff);
            sum_vec = _mm256_add_ps(sum_vec, squared);
        }
        
        /* Horizontal sum of SIMD result */
        float temp[8];
        _mm256_storeu_ps(temp, sum_vec);
        for (int j = 0; j < 8; j++)
            sum_squares += temp[j];
        
        /* Handle remaining elements */
        for (i = simd_len; i < len; i++)
        {
            float4 diff = vec1[i] - vec2[i];
            sum_squares += diff * diff;
        }
    }
    else
#endif
#ifdef PDB_HAS_NEON
    if (simd_neon_available)
    {
        float32x4_t sum_vec = vdupq_n_f32(0.0f);
        const int simd_len = len & ~3;  /* Process 4 floats at a time */
        
        /* SIMD loop - process 4 elements at once */
        for (i = 0; i < simd_len; i += 4)
        {
            float32x4_t a = vld1q_f32(&vec1[i]);
            float32x4_t b = vld1q_f32(&vec2[i]);
            float32x4_t diff = vsubq_f32(a, b);
            float32x4_t squared = vmulq_f32(diff, diff);
            sum_vec = vaddq_f32(sum_vec, squared);
        }
        
        /* Horizontal sum of SIMD result */
        float temp[4];
        vst1q_f32(temp, sum_vec);
        for (int j = 0; j < 4; j++)
            sum_squares += temp[j];
        
        /* Handle remaining elements */
        for (i = simd_len; i < len; i++)
        {
            float4 diff = vec1[i] - vec2[i];
            sum_squares += diff * diff;
        }
    }
    else
#endif
    {
        /* Scalar fallback */
        for (i = 0; i < len; i++)
        {
            float4 diff = vec1[i] - vec2[i];
            sum_squares += diff * diff;
        }
    }
    
    return sqrtf(sum_squares);
}

/*
 * AVX2 dot product and magnitude, eight floats at a time.  Without
 * x86-64 they are stubs that return 0 and are never called.
 */
#ifdef PDB_HAS_X86_64
static float4
vector_dot_product_avx2(const float4 *a, const float4 *b, int len)
{
    __m256 sum_vec = _mm256_setzero_ps();
    const int simd_len = len & ~7;
    int i;
    
    /* SIMD loop */
    for (i = 0; i < simd_len; i += 8)
    {
        __m256 va = _mm256_loadu_ps(&a[i]);
        __m256 vb = _mm256_loadu_ps(&b[i]);
        __m256 mul = _mm256_mul_ps(va, vb);
        sum_vec = _mm256_add_ps(sum_vec, mul);
    }
    
    /* Horizontal sum */
    float temp[8];
    _mm256_storeu_ps(temp, sum_vec);
    float result = 0.0f;
    for (int j = 0; j < 8; j++)
        result += temp[j];
    
    /* Handle remaining elements */
    for (i = simd_len; i < len; i++)
        result += a[i] * b[i];
    
    return result;
}

static float4
vector_magnitude_avx2(const float4 *vec, int len)
{
    __m256 sum_vec = _mm256_setzero_ps();
    const int simd_len = len & ~7;
    int i;
    
    /* SIMD loop */
    for (i = 0; i < simd_len; i += 8)
    {
        __m256 v = _mm256_loadu_ps(&vec[i]);
        __m256 squared = _mm256_mul_ps(v, v);
        sum_vec = _mm256_add_ps(sum_vec, squared);
    }
    
    /* Horizontal sum */
    float temp[8];
    _mm256_storeu_ps(temp, sum_vec);
    float result = 0.0f;
    for (int j = 0; j < 8; j++)
        result += temp[j];
    
    /* Handle remaining elements */
    for (i = simd_len; i < len; i++)
        result += vec[i] * vec[i];
    
    return sqrtf(result);
}
#else
static float4 vector_dot_product_avx2(const float4 *a, const float4 *b, int len) { return 0.0f; }
static float4 vector_magnitude_avx2(const float4 *vec, int len) { return 0.0f; }
#endif

/*
 * NEON dot product and magnitude, four floats at a time.  Without
 * AArch64 they are stubs that return 0 and are never called.
 */
#ifdef PDB_HAS_NEON
static float4
vector_dot_product_neon(const float4 *a, const float4 *b, int len)
{
    float32x4_t sum_vec = vdupq_n_f32(0.0f);
    const int simd_len = len & ~3;
    int i;
    
    /* SIMD loop */
    for (i = 0; i < simd_len; i += 4)
    {
        float32x4_t va = vld1q_f32(&a[i]);
        float32x4_t vb = vld1q_f32(&b[i]);
        float32x4_t mul = vmulq_f32(va, vb);
        sum_vec = vaddq_f32(sum_vec, mul);
    }
    
    /* Horizontal sum */
    float temp[4];
    vst1q_f32(temp, sum_vec);
    float result = temp[0] + temp[1] + temp[2] + temp[3];
    
    /* Handle remaining elements */
    for (i = simd_len; i < len; i++)
        result += a[i] * b[i];
    
    return result;
}

static float4
vector_magnitude_neon(const float4 *vec, int len)
{
    float32x4_t sum_vec = vdupq_n_f32(0.0f);
    const int simd_len = len & ~3;
    int i;
    
    /* SIMD loop */
    for (i = 0; i < simd_len; i += 4)
    {
        float32x4_t v = vld1q_f32(&vec[i]);
        float32x4_t squared = vmulq_f32(v, v);
        sum_vec = vaddq_f32(sum_vec, squared);
    }
    
    /* Horizontal sum */
    float temp[4];
    vst1q_f32(temp, sum_vec);
    float result = temp[0] + temp[1] + temp[2] + temp[3];
    
    /* Handle remaining elements */
    for (i = simd_len; i < len; i++)
        result += vec[i] * vec[i];
    
    return sqrtf(result);
}
#else
static __attribute__((unused)) float4 vector_dot_product_neon(const float4 *a, const float4 *b, int len) { return 0.0f; }
static __attribute__((unused)) float4 vector_magnitude_neon(const float4 *vec, int len) { return 0.0f; }
#endif

/*
 * Scalar fallback implementations
 */
static float4
vector_dot_product_scalar(const float4 *a, const float4 *b, int len)
{
    float4 result = 0.0f;
    int i;
    
    for (i = 0; i < len; i++)
        result += a[i] * b[i];
    
    return result;
}

static float4
vector_magnitude_scalar(const float4 *vec, int len)
{
    float4 sum = 0.0f;
    int i;
    
    for (i = 0; i < len; i++)
        sum += vec[i] * vec[i];
    
    return sqrtf(sum);
}
