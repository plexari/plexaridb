-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- The graph store's identity
-- ============================================================================
-- The store's files are named by the database's OID, and an OID comes back:
-- a database dropped while its files were left behind (a crash before their
-- removal, a standby, which never removes them) can be followed by a new
-- database with the same OID.  The OID cannot tell the two apart, so each
-- database's store carries an identity of its own: a random 128-bit value
-- in this row, written into the header of every base and journal file the
-- store creates.  A file whose header names another identity belongs to
-- some earlier database and is never read (graph_store.c, the store
-- identity section).
--
-- The row records the database OID it was made for.  A database copied
-- from a template copies the row with the template's OID, so the first use
-- of the copy's store replaces the identity with a new one; pg_upgrade,
-- base backups and replication carry the row unchanged, with the files.
-- legacy_ok is true only for a database whose store already held a graph
-- before identities existed: its files written in the older formats, which
-- have no identity, are its own.  It is always stated, never inferred: this
-- script states false, and an operator applying the script again over such
-- a database states true in the same transaction:
--   BEGIN; <this script>; SELECT plexaridb.pdb_store_identity_stamp(legacy_ok => true); COMMIT;
-- An update script that brings this file in states it too
-- (scripts/check-store-identity.sh).
--
-- One row, written only by the extension's own code: an identity a user
-- could set would let them name another database's files as their own.
CREATE TABLE IF NOT EXISTS pdb_store_identity (
    lock      CHAR(1) PRIMARY KEY DEFAULT 'x' CHECK (lock = 'x'),
    db_oid    OID NOT NULL,
    store_id  UUID NOT NULL,
    legacy_ok BOOLEAN NOT NULL
);
REVOKE ALL ON pdb_store_identity FROM PUBLIC;
-- The seed names no database (OID 0); the call below gives it this one.
INSERT INTO pdb_store_identity (lock, db_oid, store_id, legacy_ok)
VALUES ('x', 0, '00000000-0000-0000-0000-000000000000', false)
ON CONFLICT DO NOTHING;

COMMENT ON TABLE pdb_store_identity IS
'The graph store''s identity: the random value every base and journal file of
this database''s store carries in its header, and the database OID it was
made for.  A store file with another identity is never read.';

-- Gives the seeded row this database's OID and a new identity, inside the
-- transaction that runs this script, with the legacy_ok the caller states;
-- on a row already this database's, it sets legacy_ok alone.  Under CREATE
-- EXTENSION nothing else can see the store yet.  Returns the identity.
CREATE OR REPLACE FUNCTION pdb_store_identity_stamp(legacy_ok BOOLEAN)
RETURNS UUID
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_store_identity_stamp'
LANGUAGE C VOLATILE;
REVOKE EXECUTE ON FUNCTION pdb_store_identity_stamp(BOOLEAN) FROM PUBLIC;

COMMENT ON FUNCTION pdb_store_identity_stamp(BOOLEAN) IS
'Gives pdb_store_identity this database''s OID and a new identity when it
names none, with the stated legacy_ok: whether the database''s files of the
formats older than identities are its own.  On a row already this
database''s it sets legacy_ok alone.  Run by the install script with false;
a database copied from a template gets its own identity at the first use of
its store.';

SELECT pdb_store_identity_stamp(legacy_ok => false) IS NOT NULL AS store_identity_stamped;
