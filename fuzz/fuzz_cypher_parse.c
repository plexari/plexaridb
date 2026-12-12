/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Fuzz harness for the Cypher parser (cypher_parse).
 * Target: LLVMFuzzerTestOneInput for use with libFuzzer / oss-fuzz.
 *
 * Parses arbitrary input into a Cypher AST. The parser returns NULL
 * on error (via error_msg out-param) — this harness exercises both
 * valid and invalid parse paths.
 */
#include "pg_stubs.h"

#include "cypher_token.h"
#include "cypher_ast.h"

#include <stdint.h>
#include <stddef.h>

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)
{
    if (size > 1024 * 64)
        return 0;

    char *query = (char *)malloc(size + 1);
    if (!query)
        return 0;
    memcpy(query, data, size);
    query[size] = '\0';

    char *error_msg = NULL;
    CypherAstNode *ast = NULL;
    /* Capture stack base HERE so check_stack_depth measures parser usage
     * relative to the top of LLVMFuzzerTestOneInput, not from inside
     * parse_primary's first call. */
    fuzz_stack_base = FUZZ_STACK_HERE();
    /* setjmp before the parser so the stub check_stack_depth can longjmp
     * out on deep recursion (matching production check_stack_depth's
     * ereport(ERROR, ...) behavior). */
    fuzz_stack_jmp_set = 1;
    if (sigsetjmp(fuzz_stack_jmp, 1) == 0) {
        fuzz_steps = 0;
        fuzz_step_limit = FUZZ_STEP_LIMIT(size);
        ast = cypher_parse(query, (int)size, NULL, &error_msg);
    }
    fuzz_stack_jmp_set = 0;
    fuzz_step_limit = 0;

    /* error_msg comes from the arena (psprintf → palloc), so it gets
     * freed by fuzz_arena_reset along with the AST. */
    (void)error_msg;
    (void)ast;

    /* AST nodes are palloc'd (routed to malloc via stubs) — production
     * frees them via MemoryContextReset on SPI exit.  We mirror that
     * here so libFuzzer's hot loop doesn't accumulate state and OOM. */
    fuzz_arena_reset();

    free(query);
    return 0;
}
