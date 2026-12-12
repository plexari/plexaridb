#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# gate.sh -- the Cypher fuzz targets as the gate runs them (make cypher-fuzz).
#
# For each target (lexer, parser, expression parser, packed parameters):
#   1. its corpus replayed under ASan and UBSan (the standalone driver);
#   2. 30 s of coverage-guided libFuzzer from a copy of that corpus, the
#      four side by side;
#   3. the coverage libFuzzer reports once the corpus is loaded, held to a
#      floor below.
#
# The floor is the rule for a harness that runs but reaches nothing: a
# stack guard measured from the wrong address, for one, sends every input
# out before the parser reads it, and the replay and the fuzz run both
# still pass.
# The floors sit about a quarter under what the corpus reaches; a change
# that drops a target under its floor is that kind of break, or a corpus
# that lost its seeds.  Raise a floor when the corpus grows, never lower it
# to pass.
#
# Needs clang.  Writes under OUT (default /tmp/cypherfuzz), never the tree.
# Exit 0 when every step passes.

set -euo pipefail

FUZZ_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$(cd "${FUZZ_DIR}/.." && pwd)"
OUT="${OUT:-/tmp/cypherfuzz}"
SECONDS_EACH="${FUZZ_SECONDS:-30}"

declare -A FLOOR=(
    [cypher_lex]=240
    [cypher_parse]=1450
    [cypher_expr]=830
    [cypher_packed]=260
)
TARGETS=(cypher_lex cypher_parse cypher_expr cypher_packed)

rm -rf "${OUT}"
mkdir -p "${OUT}/replay" "${OUT}/libfuzz"

echo "[cypher-fuzz] building (ASan+UBSan, then libFuzzer)..."
CC=clang CFLAGS='-g -O1 -fsanitize=undefined,address -fno-omit-frame-pointer' \
    OUT="${OUT}/replay" SRC="${SRC}" bash "${FUZZ_DIR}/build.sh" >/dev/null
CC=clang CFLAGS='-fsanitize=fuzzer,address,undefined -g -O1 -fno-omit-frame-pointer' \
    LIB_FUZZING_ENGINE='' OUT="${OUT}/libfuzz" SRC="${SRC}" bash "${FUZZ_DIR}/build.sh" >/dev/null

echo "[cypher-fuzz] replaying each corpus..."
for t in "${TARGETS[@]}"; do
    ASAN_OPTIONS='halt_on_error=1:detect_leaks=0' \
        UBSAN_OPTIONS='print_stacktrace=1:halt_on_error=1' \
        "${OUT}/replay/fuzz_${t}" "${FUZZ_DIR}/corpus/${t}"/* >"${OUT}/replay/${t}.log" 2>&1 \
        || { tail -40 "${OUT}/replay/${t}.log"; echo "FAIL: ${t}: its corpus under ASan+UBSan"; exit 1; }
done

echo "[cypher-fuzz] ${SECONDS_EACH} s of libFuzzer per target, side by side..."
pids=()
for t in "${TARGETS[@]}"; do
    mkdir -p "${OUT}/libfuzz/c_${t}"
    cp "${FUZZ_DIR}/corpus/${t}"/* "${OUT}/libfuzz/c_${t}/"
    UBSAN_OPTIONS='halt_on_error=1:print_stacktrace=1' \
        "${OUT}/libfuzz/fuzz_${t}" -max_total_time="${SECONDS_EACH}" -rss_limit_mb=2048 \
        -timeout=10 -artifact_prefix="${OUT}/libfuzz/${t}-" "${OUT}/libfuzz/c_${t}" \
        >"${OUT}/libfuzz/${t}.log" 2>&1 &
    pids+=($!)
done
rc=0
for i in "${!TARGETS[@]}"; do
    t="${TARGETS[$i]}"
    if ! wait "${pids[$i]}"; then
        tail -40 "${OUT}/libfuzz/${t}.log"
        echo "FAIL: ${t}: libFuzzer found an input (${OUT}/libfuzz/${t}-*)"
        rc=1
        continue
    fi
    cov=$(sed -n 's/.*INITED cov: \([0-9]*\).*/\1/p' "${OUT}/libfuzz/${t}.log" | sed -n '1p')
    if [ -z "${cov}" ] || [ "${cov}" -lt "${FLOOR[$t]}" ]; then
        echo "FAIL: ${t}: its corpus reaches coverage ${cov:-none}, under its floor ${FLOOR[$t]}:" \
             "the harness stops before the code it fuzzes, or the corpus lost its seeds"
        rc=1
        continue
    fi
    echo "  ${t}: corpus coverage ${cov} (floor ${FLOOR[$t]}); $(grep -E '^Done ' "${OUT}/libfuzz/${t}.log" | tail -1)"
done
[ "${rc}" -eq 0 ] && echo "[cypher-fuzz] OK"
exit "${rc}"
