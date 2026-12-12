/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/* Decode cost of delta+varint compressed CSR adjacency vs the zero-copy read
 * of fixed-width int64 targets.  Standalone — no PostgreSQL — so it
 * measures the encoding, not the engine. */
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <time.h>

static inline int vput(uint8_t *p, uint64_t v) {
    int n = 0;
    while (v >= 128) { p[n++] = (uint8_t)(v | 128); v >>= 7; }
    p[n++] = (uint8_t)v;
    return n;
}
static inline const uint8_t *vget(const uint8_t *p, uint64_t *out) {
    uint64_t r = 0; int s = 0;
    for (;;) { uint8_t b = *p++; r |= (uint64_t)(b & 127) << s;
               if (!(b & 128)) break; s += 7; }
    *out = r; return p;
}
static double now(void) {
    struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec / 1e9;
}

int main(int argc, char **argv) {
    const char *path = argc > 1 ? argv[1] : "adj_sample.csv";
    FILE *f = fopen(path, "r");
    if (!f) { perror("open"); return 1; }

    size_t cap = 24000000, n = 0;
    int64_t *src = malloc(cap * sizeof(int64_t));
    int64_t *from = malloc(cap * sizeof(int64_t));
    char line[128];
    while (fgets(line, sizeof line, f)) {
        char *c = strchr(line, ',');
        if (!c) continue;
        *c = 0;
        char *e1, *e2;
        int64_t a = strtoll(line, &e1, 10), b = strtoll(c + 1, &e2, 10);
        if (e1 == line || e2 == c + 1) continue;
        if (n >= cap) break;
        from[n] = a; src[n] = b; n++;
    }
    fclose(f);
    printf("entries: %zu\n", n);

    /* encode: delta within each list, zigzag varint */
    uint8_t *enc = malloc(n * 10);
    size_t *list_off = malloc(n * sizeof(size_t));   /* byte offset per list start */
    size_t elen = 0, lists = 0;
    int64_t cur = -1, prev = 0;
    for (size_t i = 0; i < n; i++) {
        if (from[i] != cur) { cur = from[i]; list_off[lists++] = elen;
                              elen += vput(enc + elen, (uint64_t)src[i]); }
        else { int64_t d = src[i] - prev; uint64_t z = (d << 1) ^ (d >> 63);
               elen += vput(enc + elen, z); }
        prev = src[i];
    }
    printf("encoded: %.2f MB (%.2f B/entry) over %zu lists\n",
           elen / 1048576.0, (double)elen / n, lists);
    printf("raw    : %.2f MB (8.00 B/entry)\n", n * 8 / 1048576.0);

    /* baseline: the current zero-copy walk — just read int64s in order */
    volatile int64_t sink = 0;
    double t0 = now();
    for (int rep = 0; rep < 5; rep++)
        for (size_t i = 0; i < n; i++) sink += src[i];
    double t_raw = (now() - t0) / 5;

    /* decode: sequential walk of the whole encoded stream */
    t0 = now();
    for (int rep = 0; rep < 5; rep++) {
        const uint8_t *p = enc; const uint8_t *end = enc + elen;
        int64_t acc = 0; size_t li = 0, next = 1;
        while (p < end) {
            uint64_t v;
            int is_start = (li < lists && (size_t)(p - enc) == list_off[li]);
            p = vget(p, &v);
            if (is_start) { acc = (int64_t)v; li++; }
            else { int64_t d = (int64_t)((v >> 1) ^ (~(v & 1) + 1)); acc += d; }
            sink += acc;
            (void)next;
        }
    }
    double t_dec = (now() - t0) / 5;

    printf("\nzero-copy int64 walk : %8.1f ms  (%.2f ns/entry)\n",
           t_raw * 1000, t_raw * 1e9 / n);
    printf("delta+varint decode  : %8.1f ms  (%.2f ns/entry)\n",
           t_dec * 1000, t_dec * 1e9 / n);
    printf("decode overhead      : %.2fx\n", t_dec / t_raw);
    return 0;
}
