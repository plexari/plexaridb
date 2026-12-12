# PG version build matrix — 2026-07-25 (run b: real main schedule)

Command: `bash scripts/ci/build-matrix.sh`. Per version: cold-build
install, CREATE EXTENSION, then the full 23-test main pg_regress
schedule (not the smoke check the earlier run used — the instrument was
upgraded in the same change). Isolation/TAP are not run per version:
they exercise version-independent concurrency/lifecycle logic carried
by the PG-16 daily gate, and the matrix images lack their harness.

| Version | Verdict |
|---|---|
| PG 14 | pass — All 23 tests passed (main schedule) |
| PG 15 | pass — All 23 tests passed (main schedule) |
| PG 16 | full 9-step daily gate (dev container): 201 regress + 29 isolation + 13 TAP |
| PG 17 | pass — All 23 tests passed (main schedule) |
| PG 18 | pass — All 23 tests passed (main schedule) |

Instrument fixes shipped with this run: cold-build install (stale
PG-16 objects previously linked into other versions' servers),
shared_preload_libraries configured per container (delta-slot pool
warnings otherwise diverge every write), per-version pgvector in the
matrix images. Supersedes pg_matrix_2026_07_25.md (smoke-level run).

## Appendix — raw run output

```
============================================================
Multi-PG-version build matrix
============================================================
Versions: 14 15 17 18

============================================================
PostgreSQL 14
============================================================
[1/3] Building image plexaridb-build-test:pg14 ...
  done
[2/3] Building plexaridb.so against PG 14 ...
  done
[3/3] Cold-build install + CREATE EXTENSION + main pg_regress schedule ...
  done — All 23 tests passed (main schedule)

============================================================
PostgreSQL 15
============================================================
[1/3] Building image plexaridb-build-test:pg15 ...
  done
[2/3] Building plexaridb.so against PG 15 ...
  done
[3/3] Cold-build install + CREATE EXTENSION + main pg_regress schedule ...
  done — All 23 tests passed (main schedule)

============================================================
PostgreSQL 17
============================================================
[1/3] Building image plexaridb-build-test:pg17 ...
  done
[2/3] Building plexaridb.so against PG 17 ...
  done
[3/3] Cold-build install + CREATE EXTENSION + main pg_regress schedule ...
  done — All 23 tests passed (main schedule)

============================================================
PostgreSQL 18
============================================================
[1/3] Building image plexaridb-build-test:pg18 ...
  done
[2/3] Building plexaridb.so against PG 18 ...
  done
[3/3] Cold-build install + CREATE EXTENSION + main pg_regress schedule ...
  done — All 23 tests passed (main schedule)

============================================================
Summary
============================================================
  PG 14: ✓ pass
  PG 15: ✓ pass
  PG 17: ✓ pass
  PG 18: ✓ pass
```
