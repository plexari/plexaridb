/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Fuzz harness for the Cypher expression parser (cypher_parse_expression).
 * Target: LLVMFuzzerTestOneInput for use with libFuzzer / oss-fuzz.
 *
 * Parses arbitrary input as a Cypher expression (subset of full query
 * grammar covering literals, operators, function calls, list/map
 * comprehensions, CASE expressions, etc.).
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

    char *expr = (char *)malloc(size + 1);
    if (!expr)
        return 0;
    memcpy(expr, data, size);
    expr[size] = '\0';

    char *error_msg = NULL;
    CypherAstNode *ast = NULL;
    fuzz_stack_base = FUZZ_STACK_HERE();
    fuzz_stack_jmp_set = 1;
    if (sigsetjmp(fuzz_stack_jmp, 1) == 0) {
        fuzz_steps = 0;
        fuzz_step_limit = FUZZ_STEP_LIMIT(size);
        ast = cypher_parse_expression(expr, (int)size, NULL, &error_msg);
    }
    fuzz_stack_jmp_set = 0;
    fuzz_step_limit = 0;

    /* error_msg and the AST both live in the arena — see fuzz_cypher_parse.c */
    (void)error_msg;
    (void)ast;
    fuzz_arena_reset();

    free(expr);
    return 0;
}
