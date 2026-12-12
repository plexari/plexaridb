-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0
--
-- First init of a runtime image's volume (docker-entrypoint-initdb.d runs
-- once, in filename order): the extension, and the companions the runtime
-- modules use, in the plexaridb schema: vector (hybrid search), pg_trgm,
-- pgcrypto and fuzzystrmatch (utility functions).
CREATE EXTENSION IF NOT EXISTS plexaridb;
CREATE EXTENSION IF NOT EXISTS vector SCHEMA plexaridb;
CREATE EXTENSION IF NOT EXISTS pg_trgm SCHEMA plexaridb;
CREATE EXTENSION IF NOT EXISTS pgcrypto SCHEMA plexaridb;
CREATE EXTENSION IF NOT EXISTS fuzzystrmatch SCHEMA plexaridb;
DO $$
BEGIN
    EXECUTE format('ALTER DATABASE %I SET search_path = plexaridb, public, pg_catalog',
                   current_database());
END
$$;
