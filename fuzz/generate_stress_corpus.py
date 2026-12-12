#!/usr/bin/env python3
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""
Generate a stress corpus for the Cypher fuzz harnesses.

Targets the classes of inputs most likely to surface UB / OOB / DoS:
  - Deep nesting (parens, brackets, maps)
  - Trailing escape sequences at buffer end
  - Embedded NULs, high bytes, all 256 byte values
  - Long identifiers / strings
  - Many tokens (lots of commas, lots of fields)
  - Pathological unicode / hex escapes
  - Quote storms, backslash storms
  - Boundary integers (INT_MAX, INT_MIN, etc.)

Run:  python3 fuzz/generate_stress_corpus.py fuzz/corpus
Outputs to fuzz/corpus/<target>/stress_*.cypher

Re-running is idempotent — files are overwritten.
"""
import os
import sys


def write(path, content):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    if isinstance(content, str):
        content = content.encode("utf-8", errors="replace")
    with open(path, "wb") as f:
        f.write(content)


def emit_for_target(corpus_dir, target):
    base = os.path.join(corpus_dir, target)

    # ---- Deep nesting ----
    write(f"{base}/stress_deep_parens.cypher",
          "(" * 1000 + "1" + ")" * 1000)
    write(f"{base}/stress_deep_brackets.cypher",
          "[" * 1000 + "1" + "]" * 1000)
    write(f"{base}/stress_deep_maps.cypher",
          "{a:" * 500 + "1" + "}" * 500)
    write(f"{base}/stress_deep_call.cypher",
          "f(" * 500 + "1" + ")" * 500)

    # ---- Trailing escape at end ----
    write(f"{base}/stress_trail_bs.cypher",       'RETURN "\\')
    write(f"{base}/stress_trail_bs_quote.cypher", 'RETURN "abc\\"')
    write(f"{base}/stress_trail_double_bs.cypher",'RETURN "abc\\\\')
    write(f"{base}/stress_trail_unicode.cypher",  'RETURN "\\u')
    write(f"{base}/stress_trail_unicode4.cypher", 'RETURN "\\u00')

    # ---- Byte-level fuzz ----
    write(f"{base}/stress_all_bytes.cypher",  bytes(range(256)) * 4)
    write(f"{base}/stress_all_nuls.cypher",   b"\x00" * 64)
    write(f"{base}/stress_high_bytes.cypher", bytes([0xff]) * 256)

    # Mix of valid syntax + binary garbage
    write(f"{base}/stress_binary_in_query.cypher",
          b"MATCH (n) \xff\xfe\xfd\x00\x01 RETURN n")

    # ---- Long identifiers / strings ----
    write(f"{base}/stress_long_label.cypher",
          "MATCH (n:" + "A" * 50000 + ") RETURN n")
    write(f"{base}/stress_long_string.cypher",
          'RETURN "' + "x" * 50000 + '"')
    write(f"{base}/stress_long_property.cypher",
          'MATCH (n {' + "a" * 30000 + ': 1}) RETURN n')

    # ---- Many tokens ----
    write(f"{base}/stress_many_args.cypher",
          "RETURN " + ",".join(str(i) for i in range(10000)))
    write(f"{base}/stress_many_fields.cypher",
          "MATCH (n) RETURN " + ",".join(f"n.f{i}" for i in range(2000)))
    write(f"{base}/stress_many_match.cypher",
          " ".join(f"MATCH (n{i}) " for i in range(500)) + "RETURN 1")

    # ---- Unicode / hex escape patterns ----
    write(f"{base}/stress_many_unicode.cypher",
          'RETURN "' + "\\u0041" * 2000 + '"')
    write(f"{base}/stress_bad_unicode.cypher",
          'RETURN "\\u00ZZ"')
    write(f"{base}/stress_bad_unicode_short.cypher",
          'RETURN "\\u0"')

    # ---- Storm tests ----
    write(f"{base}/stress_quote_storm.cypher",     '"' * 2000)
    write(f"{base}/stress_backslash_storm.cypher", "\\" * 5000)
    write(f"{base}/stress_brace_storm.cypher",     "{" * 1000 + "}" * 1000)
    write(f"{base}/stress_colon_storm.cypher",     ":" * 2000)

    # ---- Boundary numbers ----
    write(f"{base}/stress_int_max.cypher",     "RETURN 9223372036854775807")
    write(f"{base}/stress_int_min.cypher",     "RETURN -9223372036854775808")
    write(f"{base}/stress_int_overflow.cypher","RETURN 99999999999999999999999")
    write(f"{base}/stress_float_huge.cypher",  "RETURN 1e999")
    write(f"{base}/stress_float_neg.cypher",   "RETURN -1.7976931348623157e+308")

    # ---- Comment patterns ----
    write(f"{base}/stress_comment_inside_string.cypher",
          'RETURN "// not a comment /* also not */"')
    write(f"{base}/stress_unterminated_block_comment.cypher",
          "/* unterminated")

    # ---- Combinations that often break parsers ----
    write(f"{base}/stress_match_after_match.cypher",
          "MATCH (a) MATCH (b) MATCH (c) " * 200 + "RETURN 1")
    write(f"{base}/stress_chained_relationships.cypher",
          "MATCH (n)" + "-[:R]->()" * 500 + " RETURN n")


def main():
    corpus_dir = sys.argv[1] if len(sys.argv) > 1 else "fuzz/corpus"
    for target in ("cypher_lex", "cypher_parse", "cypher_expr"):
        emit_for_target(corpus_dir, target)
    # Count files
    total = 0
    for target in ("cypher_lex", "cypher_parse", "cypher_expr"):
        d = os.path.join(corpus_dir, target)
        if os.path.isdir(d):
            n = len([f for f in os.listdir(d) if f.startswith("stress_")])
            total += n
            print(f"  {target}: {n} stress inputs")
    print(f"Total: {total} stress inputs written under {corpus_dir}/")


if __name__ == "__main__":
    main()
