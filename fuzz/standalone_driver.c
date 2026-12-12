/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Standalone driver for fuzz harnesses — provides main() when not using
 * libFuzzer (-fsanitize=fuzzer). Reads each command-line file and feeds
 * it to LLVMFuzzerTestOneInput. If no args, reads stdin.
 */
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>

/* Stack-depth-guard globals live in fuzz_stack_globals.c so libFuzzer
 * and standalone builds both pick them up. */

extern int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size);

static int run_one(FILE *f)
{
    uint8_t *buf = NULL;
    size_t cap = 0, len = 0;
    int ch;
    while ((ch = fgetc(f)) != EOF) {
        if (len >= cap) {
            size_t new_cap = cap ? cap * 2 : 4096;
            /* Defensive: cap_*=2 on size_t wraps to 0 at SIZE_MAX/2.
             * Realistically unreachable from a fuzz corpus, but the
             * fuzzer is exactly where we should be most paranoid. */
            if (new_cap < cap) { free(buf); return 1; }
            uint8_t *tmp = realloc(buf, new_cap);
            if (!tmp) { free(buf); return 1; }
            buf = tmp;
            cap = new_cap;
        }
        buf[len++] = (uint8_t)ch;
    }
    if (buf) {
        LLVMFuzzerTestOneInput(buf, len);
        free(buf);
    }
    return 0;
}

int main(int argc, char **argv)
{
    if (argc < 2) {
        return run_one(stdin);
    }
    for (int i = 1; i < argc; i++) {
        FILE *f = fopen(argv[i], "rb");
        if (!f) {
            fprintf(stderr, "Cannot open %s\n", argv[i]);
            return 1;
        }
        run_one(f);
        fclose(f);
    }
    return 0;
}
