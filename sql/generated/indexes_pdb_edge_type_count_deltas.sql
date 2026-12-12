-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

--   pdb_edge_type_counts sums each type's delta rows by type_id. Each write
--   statement appends rows of its own, so the table has no key whose prefix
--   could serve the sum: a key on (type_id, xid) made every statement update
--   its transaction's row, and the N-th update walk the N-1 versions before
--   it.
CREATE INDEX IF NOT EXISTS pdb_edge_type_count_deltas_type ON pdb_edge_type_count_deltas(type_id);
