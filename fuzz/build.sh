#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Build script for oss-fuzz integration.
#
# When run inside the oss-fuzz build environment, the following env vars are set:
#   CC, CXX, CFLAGS, LIB_FUZZING_ENGINE, OUT, SRC
#
# For local testing (without libFuzzer):
#   CC=clang CFLAGS="-g -O1" OUT=./out SRC=.. ./build.sh
#
# For local testing (with libFuzzer):
#   CC=clang CFLAGS="-fsanitize=fuzzer,address -g" LIB_FUZZING_ENGINE="" \
#     OUT=./out SRC=.. ./build.sh
set -euo pipefail

: "${CC:=clang}"
: "${CFLAGS:=-g -O1}"
: "${LIB_FUZZING_ENGINE:=}"
: "${OUT:=./out}"
: "${SRC:=$(cd "$(dirname "$0")/.." && pwd)}"

FUZZ_DIR="$(cd "$(dirname "$0")" && pwd)"

mkdir -p "$OUT"

# Include paths: fuzz stub headers FIRST (override postgres.h et al),
# then project source directories
INCLUDES="-I${FUZZ_DIR}/include -I${SRC}/src/query/cypher -I${SRC}/src/include -I${SRC}/src -include ${FUZZ_DIR}/pg_stubs.h"

# Suppress warnings from PG macro stubs
WARNS="-Wno-unused-parameter -Wno-unused-function -Wno-missing-prototypes -Wno-switch"

COMMON_FLAGS="${CFLAGS} ${INCLUDES} -DFUZZ_BUILD ${WARNS} -c"

# Stack-depth-guard globals — always linked, both libFuzzer and standalone.
$CC ${CFLAGS} ${INCLUDES} -DFUZZ_BUILD -c \
    "${FUZZ_DIR}/fuzz_stack_globals.c" -o "${OUT}/fuzz_stack_globals.o"

# Determine if we have a fuzzing engine or need the standalone driver
USE_STANDALONE=0
if [ -z "${LIB_FUZZING_ENGINE}" ]; then
    # Check if CFLAGS includes -fsanitize=fuzzer
    if ! echo "${CFLAGS}" | grep -c 'fsanitize=.*fuzzer' >/dev/null; then
        USE_STANDALONE=1
        $CC ${CFLAGS} ${INCLUDES} -DFUZZ_BUILD -c \
            "${FUZZ_DIR}/standalone_driver.c" -o "${OUT}/standalone_driver.o"
    fi
fi
DRIVER_OBJS="${OUT}/fuzz_stack_globals.o"
if [ "$USE_STANDALONE" -eq 1 ]; then
    DRIVER_OBJS="${DRIVER_OBJS} ${OUT}/standalone_driver.o"
fi

# The packed-parameter walk (pdb_cypher_bolt_packed's): plain C on its own,
# so it builds without the lexer and parser.  FUZZ_TARGETS=packed builds it
# alone.
$CC $COMMON_FLAGS "${SRC}/src/query/cypher/cypher_packed.c" -o "${OUT}/cypher_packed.o"
$CC ${CFLAGS} ${INCLUDES} -DFUZZ_BUILD -Wno-unused-parameter \
    "${FUZZ_DIR}/fuzz_cypher_packed.c" "${OUT}/cypher_packed.o" ${DRIVER_OBJS} \
    ${LIB_FUZZING_ENGINE} -o "${OUT}/fuzz_cypher_packed"

if [ "${FUZZ_TARGETS:-all}" != packed ]; then
# Source files needed for lexer and parser
LEXER_SRC="${SRC}/src/query/cypher/cypher_lexer.c"
PARSER_SRC="${SRC}/src/query/cypher/cypher_parser.c"

$CC $COMMON_FLAGS "$LEXER_SRC" -o "${OUT}/cypher_lexer.o"
$CC $COMMON_FLAGS "$PARSER_SRC" -o "${OUT}/cypher_parser.o"

# Build each fuzz target
for target in fuzz_cypher_lex fuzz_cypher_parse fuzz_cypher_expr; do
    $CC ${CFLAGS} ${INCLUDES} -DFUZZ_BUILD -Wno-unused-parameter \
        "${FUZZ_DIR}/${target}.c" \
        "${OUT}/cypher_lexer.o" "${OUT}/cypher_parser.o" ${DRIVER_OBJS} \
        ${LIB_FUZZING_ENGINE} \
        -o "${OUT}/${target}"
done
fi

# Copy seed corpus
for target in cypher_lex cypher_parse cypher_expr cypher_packed; do
    if [ -d "${FUZZ_DIR}/corpus/${target}" ]; then
        cp -r "${FUZZ_DIR}/corpus/${target}" "${OUT}/${target}_corpus" 2>/dev/null || true
        # Zip for oss-fuzz (expects <target>_seed_corpus.zip)
        if command -v zip >/dev/null 2>&1; then
            (cd "${FUZZ_DIR}/corpus/${target}" && zip -q "${OUT}/fuzz_${target}_seed_corpus.zip" ./* 2>/dev/null || true)
        fi
    fi
done

echo "Fuzz targets built in ${OUT}/"
ls -la "${OUT}"/fuzz_cypher_*
