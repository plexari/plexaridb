# PlexariDB Development Environment
# Multi-stage build for development and testing
#
# Security: the base images are pinned by digest, so a build starts from
# the same image until a pin moves.  Moving a pin to a newer digest is
# also what brings in the base image's security fixes, PostgreSQL's own
# among them: each stage that starts from a PostgreSQL image refuses to
# build on a minor release older than PG_MIN_MINOR, so a pin cannot move
# back, or be copied from an old file, unnoticed.  Raise PG_MIN_MINOR when
# a pin moves to a newer minor.
ARG PG_MIN_MINOR=16

FROM postgres:16@sha256:8c56a5f8982cf54400049fdfa1887ac6c3894f9a3c2e1c96646a69a7b9751084 AS base
ARG PG_MIN_MINOR
RUN postgres --version | awk -v min="$PG_MIN_MINOR" '{ split($3, v, "."); if (v[1] != 16 || v[2] + 0 < min + 0) { print "PostgreSQL " $3 " is not 16." min " or a later 16 minor" > "/dev/stderr"; exit 1 } }'

# Install build dependencies including OpenMP for both GCC and Clang
RUN apt-get update && apt-get install -y \
    build-essential \
    postgresql-server-dev-16 \
    postgresql-16-pgvector \
    git \
    make \
    gcc \
    clang \
    libc6-dev \
    libomp-dev \
    libomp5 \
    libgomp1 \
    libclang-dev \
    vim \
    curl \
    htop \
    valgrind \
    gdb \
    strace \
    cppcheck \
    libipc-run-perl \
    pgbackrest \
    && rm -rf /var/lib/apt/lists/*
# pgbackrest: test/tap/t/080_pgbackrest_restore.pl backs a graph up and
# restores it with pgBackRest, and reports itself skipped without it.
# libipc-run-perl: PostgreSQL::Test::Cluster requires IPC::Run, and every
# test/tap/t/*.pl loads it.  Without the package the whole TAP suite aborts
# at BEGIN and reports as a test failure rather than as "the harness is
# missing" -- 16 tests went dark that way when this image was rebuilt.

# Create development user
RUN useradd -m -s /bin/bash developer && \
    usermod -a -G postgres developer

# Rust, for the Bolt server: rustup checked against its pinned hash, and the
# toolchain bolt/rust-toolchain.toml pins.  Cargo's home is writable so the
# developer user's build can fetch the crates Cargo.lock pins.
ENV RUSTUP_HOME=/usr/local/rustup CARGO_HOME=/usr/local/cargo PATH=/usr/local/cargo/bin:$PATH
COPY scripts/install-rust.sh bolt/rust-toolchain.toml /tmp/rust/
RUN sh /tmp/rust/install-rust.sh /tmp/rust/rust-toolchain.toml && \
    chmod -R a+rwX /usr/local/cargo && rm -rf /tmp/rust

# Development stage
FROM base AS development

# Set up working directory
WORKDIR /plexaridb

# Copy source files
COPY . .

# Set ownership
RUN chown -R developer:developer /plexaridb

# Switch to developer user for building
USER developer

# Set environment variables for PostgreSQL
ENV PGUSER=postgres
ENV PGDATABASE=postgres
ENV PGHOST=localhost
ENV PGPORT=5432

# Build the extension in development mode
RUN make clean && make DEBUG=1

# Build the Bolt protocol server
RUN make bolt

# Switch back to root for installation
USER root

# Wipe any pre-existing plexaridb extension files from the base image's
# extension directory before installing the current source.  PGXS's
# `make install` only copies the files listed in DATA= — it does NOT
# delete other files in the destination, so stale migration scripts
# from an earlier image build linger and shadow the new install.
#
# A leftover install or upgrade script is not harmless: CREATE EXTENSION
# can pick the highest version it finds there and run scripts that name
# C functions the new library no longer has.
#
# Glob includes the *bare* version files (plexaridb--*.sql) and the
# unpackaged-upgrade file.  The enterprise extension (plexaridb_enterprise)
# is NOT matched — it has its own step below and its own Makefile.
RUN find /usr/share/postgresql/16/extension/ \
        -maxdepth 1 -type f \
        \( -name 'plexaridb--*.sql' -o -name 'plexaridb.control' \) \
        ! -name 'plexaridb_enterprise*' \
        -delete 2>/dev/null || true

# Install the extension
RUN make install

# Build + install the enterprise extension (plexaridb_enterprise) where its
# source is present: the public tree carries the core only.  Same shape as
# core: its own Makefile, its own .so, a .control with
# `requires = 'plexaridb'`, and a SQL bundle generated from enterprise/sql.
RUN if [ -d enterprise ]; then make enterprise && make enterprise-install; fi

# Move bolt out of /plexaridb so we can remove the staging source tree.
RUN cp /plexaridb/plexaridb-bolt /usr/local/bin/plexaridb-bolt && \
    chmod +x /usr/local/bin/plexaridb-bolt

# Delete /plexaridb entirely.  A source copy baked into the image would
# drift from every host-side edit, and a build run in it would use frozen
# code.  The .so and the Bolt binary are already installed system-wide
# above, so the source tree is no longer needed.  docker-compose.yml
# bind-mounts the host checkout at /plexaridb in its place.
RUN rm -rf /plexaridb

# Create initialization script
RUN echo '#!/bin/bash\n\
set -e\n\
\n\
# Start PostgreSQL in background\n\
gosu postgres pg_ctl start -D "$PGDATA" -o "-c listen_addresses=\"*\" -c port=5432"\n\
\n\
# Wait for PostgreSQL to be ready\n\
until gosu postgres pg_isready; do\n\
  echo "Waiting for PostgreSQL to be ready..."\n\
  sleep 1\n\
done\n\
\n\
# Create extension if it doesn'\''t exist, or upgrade if version mismatched.\n\
# Target the plexaridb database when it exists (compose creates it via\n\
# POSTGRES_DB); otherwise the postgres default.\n\
DB=postgres\n\
if gosu postgres psql -tAc "SELECT 1 FROM pg_database WHERE datname='\''plexaridb'\''" | grep -q 1; then DB=plexaridb; fi\n\
gosu postgres psql -d "$DB" -c "CREATE EXTENSION IF NOT EXISTS plexaridb;" || true\n\
gosu postgres psql -d "$DB" -c "ALTER EXTENSION plexaridb UPDATE;" 2>/dev/null || true\n\
\n\
# The audit log is created on first use and belongs to the database;\n\
# a development database has it from the start.\n\
gosu postgres psql -d "$DB" -q -c "SELECT plexaridb.pdb_audit_log_create();" >/dev/null 2>&1 || true\n\
\n\
# CREATE EXTENSION created the default modules (sql/modules/). The\n\
# optional modules are not part of the extension and load on request:\n\
# PDB_OPTIONAL_MODULES=cdc turns on change capture, "all" loads each\n\
# one. The sed substitutes MODULE_PATHNAME exactly as CREATE EXTENSION\n\
# would; loading is idempotent (CREATE OR REPLACE throughout).\n\
for moddir in /app/sql/modules /plexaridb/sql/modules; do\n\
  [ -d "$moddir" ] || continue\n\
  n=0\n\
  for name in ${PDB_OPTIONAL_MODULES:-}; do\n\
    if [ "$name" = all ]; then files=$(ls "$moddir"/optional/*.sql 2>/dev/null); else files="$moddir/optional/$name.sql"; fi\n\
    for f in $files; do\n\
      [ -f "$f" ] || { echo "No optional module $name in $moddir/optional" >&2; continue; }\n\
      sed '\''s|MODULE_PATHNAME|$libdir/plexaridb|g'\'' "$f" | gosu postgres psql -d "$DB" -q -v ON_ERROR_STOP=1 -f - >/dev/null || echo "Optional module $name failed to load into $DB" >&2\n\
      n=$((n+1))\n\
    done\n\
  done\n\
  echo "Loaded $n optional module files into $DB from $moddir"\n\
  break\n\
done\n\
\n\
echo "PlexariDB development environment ready"\n\
echo "PostgreSQL running on port 5432"\n\
echo ""\n\
echo "Quick start:"\n\
echo "  psql -h localhost -U postgres -c \"SELECT pdb_version();\""\n\
echo ""\n\
\n\
# Start the Bolt protocol server and its metrics port if available\n\
if [ -x /usr/local/bin/plexaridb-bolt ]; then\n\
  echo "Starting Bolt server on port 7687..."\n\
  /usr/local/bin/plexaridb-bolt --port 7687 --metrics-port 8080 --metrics-bind-address 0.0.0.0 --pg-connstr "dbname=plexaridb host=/var/run/postgresql user=postgres" --log-level info &\n\
  echo "Bolt server started (bolt://localhost:7687)"\n\
  echo "Health and metrics on http://localhost:8080 (/health, /metrics)"\n\
fi\n\
\n\
# Keep container running and tail logs\n\
tail -f "$PGDATA/log"/*.log 2>/dev/null || tail -f /dev/null\n\
' > /docker-entrypoint-dev.sh && chmod +x /docker-entrypoint-dev.sh

# Production build stage
#
# MARCH: defaults to native (fastest on the build machine). The bench kit
# overrides it to x86-64-v3 so one image runs
# identically on any AVX2-capable host — same rule as build-release.sh:
# never ship -march=native, it encodes the build machine's CPU.
FROM base AS production
ARG MARCH=native

WORKDIR /plexaridb
COPY . .
# The hash of the C sources this stage builds from, kept for the benchmark
# image: its drift check compares it with the tree a benchmark is run from.
RUN bash scripts/source-digest.sh > /tmp/plexaridb.sources.sha256
# Wipe stale extension files from base image's extension dir before
# installing fresh.  The matching block in the development stage above
# says why.  The same find ! -name guards keep sibling
# extensions clear in case a previous bake left them in the image.
RUN find /usr/share/postgresql/16/extension/ \
        -maxdepth 1 -type f \
        \( -name 'plexaridb--*.sql' -o -name 'plexaridb.control' \) \
        ! -name 'plexaridb_enterprise*' \
        -delete 2>/dev/null || true
RUN make clean && make MARCH=$MARCH && make MARCH=$MARCH install && make MARCH=$MARCH bolt
RUN if [ -d enterprise ]; then make enterprise && make enterprise-install; fi

# Runtime stage
FROM postgres:16@sha256:8c56a5f8982cf54400049fdfa1887ac6c3894f9a3c2e1c96646a69a7b9751084 AS runtime
ARG PG_MIN_MINOR
RUN postgres --version | awk -v min="$PG_MIN_MINOR" '{ split($3, v, "."); if (v[1] != 16 || v[2] + 0 < min + 0) { print "PostgreSQL " $3 " is not 16." min " or a later 16 minor" > "/dev/stderr"; exit 1 } }'

# The production image the deploy manifests run as plexaridb:latest:
#   docker build -f docker/Dockerfile --target runtime -t plexaridb:latest .
# A release publishes it as ghcr.io/plexari/plexaridb, built for amd64
# processors with AVX2 (x86-64-v3) and for arm64
# (.github/workflows/release-artifacts.yml).
LABEL org.opencontainers.image.source="https://github.com/plexari/plexaridb" \
      org.opencontainers.image.description="PostgreSQL 16 with PlexariDB and pgvector" \
      org.opencontainers.image.licenses="Apache-2.0"

# libgomp1: the extension is built with OpenMP.  pgvector: the hybrid-search
# modules' vector type.
RUN apt-get update && apt-get install -y --no-install-recommends \
    postgresql-16-pgvector \
    libgomp1 \
    && rm -rf /var/lib/apt/lists/*

# The extension, the Bolt server, and the optional modules with their
# loader.  The extension's install script creates the default modules; the
# optional ones are files the loader reads when PDB_OPTIONAL_MODULES names
# them.
COPY --from=production /usr/lib/postgresql/16/lib/plexaridb.so /usr/lib/postgresql/16/lib/
COPY --from=production /usr/share/postgresql/16/extension/plexaridb* /usr/share/postgresql/16/extension/
COPY --from=production /plexaridb/plexaridb-bolt /usr/local/bin/plexaridb-bolt
COPY --from=production /plexaridb/sql/modules/optional /opt/plexaridb/sql/modules/optional
COPY --from=production /plexaridb/scripts/load_runtime_modules.sh /opt/plexaridb/scripts/load_runtime_modules.sh

# A fresh volume preloads the extension (without it every graph write is
# refused) and, on its first init, creates the extension and the audit log
# and loads the optional modules PDB_OPTIONAL_MODULES names (docker/initdb/).
RUN echo "shared_preload_libraries = 'plexaridb'" >> /usr/share/postgresql/postgresql.conf.sample
COPY docker/initdb/01-plexaridb.sql docker/initdb/02-load-modules.sh /docker-entrypoint-initdb.d/

# The entrypoint starts the Bolt server beside PostgreSQL when PLEXARIDB_BOLT
# asks for it.  Naming an entrypoint clears the base image's command, so the
# command is named again.
COPY docker/entrypoint.sh /usr/local/bin/plexaridb-entrypoint.sh
ENTRYPOINT ["plexaridb-entrypoint.sh"]
CMD ["postgres"]

# The licence, and the notices of the libraries the Bolt server links.
COPY LICENSE NOTICE /usr/share/doc/plexaridb/

HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
    CMD PGDATABASE="${POSTGRES_DB:-${POSTGRES_USER:-postgres}}" pg_isready -U "${POSTGRES_USER:-postgres}" || exit 1

EXPOSE 5432 7687 8080

# Alpine-based production build (minimal image size)
FROM postgres:16-alpine@sha256:e7642ac3e515e24afb33f63eb6a21f3326e4c0ae6110129f5ef206ee48502c93 AS alpine-builder
ARG PG_MIN_MINOR
RUN postgres --version | awk -v min="$PG_MIN_MINOR" '{ split($3, v, "."); if (v[1] != 16 || v[2] + 0 < min + 0) { print "PostgreSQL " $3 " is not 16." min " or a later 16 minor" > "/dev/stderr"; exit 1 } }'

# python3: the build generates the extension's install script with it.
RUN apk add --no-cache \
    build-base \
    curl \
    linux-headers \
    openssl-dev \
    python3

ENV RUSTUP_HOME=/usr/local/rustup CARGO_HOME=/usr/local/cargo PATH=/usr/local/cargo/bin:$PATH
COPY scripts/install-rust.sh bolt/rust-toolchain.toml /tmp/rust/
RUN sh /tmp/rust/install-rust.sh /tmp/rust/rust-toolchain.toml && rm -rf /tmp/rust

WORKDIR /plexaridb
COPY . .
# with_llvm=no skips LLVM bitcode generation (requires clang, not needed at runtime)
RUN make clean && make with_llvm=no && make with_llvm=no install && make bolt

# pgvector for the alpine image's own PostgreSQL (the distribution's package
# targets another build): its release source, checked against a pinned hash.
ARG PGVECTOR_VERSION=0.8.6
ARG PGVECTOR_SHA256=10bf9938906e5d643bbc4a7eea104b6f57ba4898e5b76b20e60484ea1d5a7f8f
RUN curl -fsSL --proto '=https' --tlsv1.2 -o /tmp/pgvector.tgz \
        "https://github.com/pgvector/pgvector/archive/refs/tags/v${PGVECTOR_VERSION}.tar.gz" && \
    echo "${PGVECTOR_SHA256}  /tmp/pgvector.tgz" | sha256sum -c - && \
    tar xzf /tmp/pgvector.tgz -C /tmp && \
    make -C /tmp/pgvector-${PGVECTOR_VERSION} with_llvm=no OPTFLAGS="" && \
    make -C /tmp/pgvector-${PGVECTOR_VERSION} with_llvm=no install

# Alpine minimal runtime: the smallest image, with runtime dependencies only.
FROM postgres:16-alpine@sha256:e7642ac3e515e24afb33f63eb6a21f3326e4c0ae6110129f5ef206ee48502c93 AS alpine-runtime
ARG PG_MIN_MINOR
RUN postgres --version | awk -v min="$PG_MIN_MINOR" '{ split($3, v, "."); if (v[1] != 16 || v[2] + 0 < min + 0) { print "PostgreSQL " $3 " is not 16." min " or a later 16 minor" > "/dev/stderr"; exit 1 } }'

# Install only runtime dependencies and apply security patches
RUN apk upgrade --no-cache && \
    apk add --no-cache libgomp

# The extension, pgvector, the Bolt server, and the optional modules with
# their loader
COPY --from=alpine-builder /usr/local/lib/postgresql/plexaridb.so /usr/local/lib/postgresql/
COPY --from=alpine-builder /usr/local/lib/postgresql/vector.so /usr/local/lib/postgresql/
COPY --from=alpine-builder /usr/local/share/postgresql/extension/plexaridb* /usr/local/share/postgresql/extension/
COPY --from=alpine-builder /usr/local/share/postgresql/extension/vector* /usr/local/share/postgresql/extension/
COPY --from=alpine-builder /plexaridb/plexaridb-bolt /usr/local/bin/plexaridb-bolt
COPY --from=alpine-builder /plexaridb/sql/modules/optional /opt/plexaridb/sql/modules/optional
COPY --from=alpine-builder /plexaridb/scripts/load_runtime_modules.sh /opt/plexaridb/scripts/load_runtime_modules.sh

# Preload, and the first-init hooks, as the runtime image has them
RUN echo "shared_preload_libraries = 'plexaridb'" >> /usr/local/share/postgresql/postgresql.conf.sample
COPY docker/initdb/01-plexaridb.sql docker/initdb/02-load-modules.sh /docker-entrypoint-initdb.d/

# The entrypoint starts the Bolt server beside PostgreSQL when PLEXARIDB_BOLT
# asks for it.  Naming an entrypoint clears the base image's command, so the
# command is named again.
COPY docker/entrypoint.sh /usr/local/bin/plexaridb-entrypoint.sh
ENTRYPOINT ["plexaridb-entrypoint.sh"]
CMD ["postgres"]

# The licence, and the notices of the libraries the Bolt server links.
COPY LICENSE NOTICE /usr/share/doc/plexaridb/

HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
    CMD PGDATABASE="${POSTGRES_DB:-${POSTGRES_USER:-postgres}}" pg_isready -U "${POSTGRES_USER:-postgres}" || exit 1

EXPOSE 5432 7687 8080

# Benchmark-kit runtime (bench/kit/) — a self-contained engine image for
# reproducible benchmark runs on machines other than the development host.
#
# Differs from `runtime` above in exactly the ways benchmarks get burned:
#   - copies both extension .so files (plexaridb, plexaridb_enterprise) —
#     `runtime` copies only plexaridb.so
#   - creates the audit log on first init, before anything installs the
#     enterprise extension, which attaches its hash chain to the log it finds
#   - includes fio so the kit can probe the storage actually backing PGDATA
#   - includes pgvector (hybrid benchmark dependency)
# Memory/config tuning is NOT baked in; the kit's compose file passes it as
# postgres -c flags so hot vs constrained runs differ only in environment.
FROM postgres:16@sha256:8c56a5f8982cf54400049fdfa1887ac6c3894f9a3c2e1c96646a69a7b9751084 AS bench-runtime
ARG PG_MIN_MINOR
RUN postgres --version | awk -v min="$PG_MIN_MINOR" '{ split($3, v, "."); if (v[1] != 16 || v[2] + 0 < min + 0) { print "PostgreSQL " $3 " is not 16." min " or a later 16 minor" > "/dev/stderr"; exit 1 } }'

# libgomp1: the engine .so is built with OpenMP; without the runtime lib
# every backend FATALs at preload on a clean postgres base image.
RUN apt-get update && apt-get install -y \
    postgresql-16-pgvector \
    libgomp1 \
    fio \
    && rm -rf /var/lib/apt/lists/*

COPY --from=production /usr/lib/postgresql/16/lib/plexaridb*.so /usr/lib/postgresql/16/lib/
COPY --from=production /tmp/plexaridb.sources.sha256 /usr/lib/postgresql/16/lib/plexaridb.sources.sha256
COPY --from=production /usr/share/postgresql/16/extension/plexaridb* /usr/share/postgresql/16/extension/
COPY --from=production /plexaridb/plexaridb-bolt /usr/local/bin/plexaridb-bolt
COPY --from=production /plexaridb/sql/modules/optional /opt/plexaridb/sql/modules/optional
COPY --from=production /plexaridb/scripts/load_runtime_modules.sh /opt/plexaridb/scripts/load_runtime_modules.sh

# First-init hooks (initdb.d runs once per fresh volume, in filename order).
# The second is the runtime image's (docker/initdb/02-load-modules.sh): it
# creates the audit log and loads the optional modules PDB_OPTIONAL_MODULES
# names in the container's environment: `docker run -e
# PDB_OPTIONAL_MODULES=cdc` turns on change capture, which a default
# install leaves out.
RUN printf '%s\n' \
        "CREATE EXTENSION IF NOT EXISTS plexaridb;" \
        "-- Companions the dev environment carries in the plexaridb schema:" \
        "-- vector is the hybrid-search benchmark dependency; pgcrypto and" \
        "-- fuzzystrmatch back utility functions in sql/modules." \
        "CREATE EXTENSION IF NOT EXISTS vector SCHEMA plexaridb;" \
        "CREATE EXTENSION IF NOT EXISTS pg_trgm SCHEMA plexaridb;" \
        "CREATE EXTENSION IF NOT EXISTS pgcrypto SCHEMA plexaridb;" \
        "CREATE EXTENSION IF NOT EXISTS fuzzystrmatch SCHEMA plexaridb;" \
        > /docker-entrypoint-initdb.d/01-plexaridb.sql
COPY docker/initdb/02-load-modules.sh /docker-entrypoint-initdb.d/

HEALTHCHECK --interval=10s --timeout=5s --start-period=30s --retries=5 \
    CMD PGDATABASE="${POSTGRES_DB:-${POSTGRES_USER:-postgres}}" pg_isready -U "${POSTGRES_USER:-postgres}" || exit 1

EXPOSE 5432

# Default to development environment
FROM development AS default