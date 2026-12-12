/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Fuzz harness for the Cypher lexer (cypher_lexer_init + cypher_lexer_next).
 * Target: LLVMFuzzerTestOneInput for use with libFuzzer / oss-fuzz.
 *
 * Tokenizes arbitrary input until EOF or a hard iteration cap (prevents
 * infinite loops on pathological inputs).
 */
#include "pg_stubs.h"

/* Pull in cypher headers — pg_stubs.h has already defined the PG types */
#include "cypher_token.h"

#include <stdint.h>
#include <stddef.h>

#define MAX_TOKENS 100000

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)
{
    /* Limit input size to prevent OOM on huge corpus entries */
    if (size > 1024 * 64)
        return 0;

    /* Null-terminate the input (lexer expects C string) */
    char *query = (char *)malloc(size + 1);
    if (!query)
        return 0;
    memcpy(query, data, size);
    query[size] = '\0';

    CypherLexer lexer;
    cypher_lexer_init(&lexer, query, (int)size, NULL);

    int count = 0;
    CypherToken tok;
    do {
        tok = cypher_lexer_next(&lexer);
        count++;
    } while (tok.type != CYP_TOK_EOF && tok.type != CYP_TOK_ERROR &&
             count < MAX_TOKENS);

    /* Drain any palloc'd lexer scratch buffers (string literals,
     * error messages) before the next iteration. */
    fuzz_arena_reset();

    free(query);
    return 0;
}
