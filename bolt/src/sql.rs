// Copyright (c) The PlexariDB Authors
//
// This file is part of PlexariDB and is licensed under
// the Apache License 2.0. See LICENSE and NOTICE in the repository root.
//
// SPDX-License-Identifier: Apache-2.0

//! Every statement the server sends PostgreSQL.  Each is a constant, built at
//! compile time, and every value a client or a credential supplies reaches
//! PostgreSQL as a bound parameter ($1 ...).  The one runtime part is the
//! extension's schema, read from the catalog at start (regnamespace text,
//! quoted as an identifier) and formatted in by `Statements::for_schema`
//! alone.  scripts/check-bolt-sql-binding.sh holds every query call in
//! bolt/src to a constant from here, a literal, or a `Statements` field.

/// The settings that make up a statement's scope.  When a role's stored
/// defaults hold any of them, the server applies them as the pool's login
/// role before SET ROLE, so the role can neither change nor clear them.
macro_rules! scope_settings {
    () => {
        "ARRAY['plexaridb.tenant_id', 'plexaridb.current_user_id', \
         'plexaridb.allowed_labels', 'plexaridb.allowed_edge_types', \
         'plexaridb.allowed_operations', 'plexaridb.acl_node_predicate', \
         'plexaridb.acl_edge_predicate', 'plexaridb.acl_traversal_mode']"
    };
}
pub const SCOPE_SETTINGS_MAX: usize = 8;

/// Returns whether the session is back at the pool's login role with no
/// scope setting in force.
macro_rules! clean {
    () => {
        concat!(
            "SELECT current_user = session_user \
                AND NOT EXISTS (SELECT 1 FROM pg_catalog.unnest(",
            scope_settings!(),
            ") n WHERE COALESCE(pg_catalog.current_setting(n, true), '') NOT IN \
                      ('', CASE WHEN n = 'plexaridb.acl_traversal_mode' \
                                THEN 'filter' ELSE '' END))"
        )
    };
}
pub const CLEAN: &str = clean!();

/// Clears every scope setting the pool login may clear.
pub const SCOPE_CLEAR: &str = concat!(
    "SELECT pg_catalog.count(pg_catalog.set_config(n, NULL, false)) \
       FROM pg_catalog.unnest(",
    scope_settings!(),
    ") n WHERE COALESCE(pg_catalog.current_setting(n, true), '') <> '' \
        AND pg_catalog.has_parameter_privilege(n, 'SET')"
);

/// Lists a role's stored settings in this database ($1 is the role), with
/// names folded to lower case.  Each row says whether the setting is a scope
/// setting and whether the pool's login role may set it, and every row
/// carries whether the session is clean.
pub const ROLE_SETTINGS: &str = concat!(
    "WITH stored AS (\
       SELECT DISTINCT ON (1) \
              pg_catalog.translate(p.name, 'ABCDEFGHIJKLMNOPQRSTUVWXYZ', 'abcdefghijklmnopqrstuvwxyz') AS name, \
              p.value \
         FROM pg_catalog.pg_db_role_setting s \
         JOIN pg_catalog.pg_roles r ON r.oid = s.setrole \
        CROSS JOIN LATERAL pg_catalog.unnest(s.setconfig) c \
        CROSS JOIN LATERAL (SELECT pg_catalog.substr(c, 1, pg_catalog.strpos(c, '=') - 1) AS name, \
                                   pg_catalog.substr(c, pg_catalog.strpos(c, '=') + 1) AS value) p \
        WHERE r.rolname = $1 \
          AND s.setdatabase IN (0, (SELECT d.oid FROM pg_catalog.pg_database d \
                                    WHERE d.datname = pg_catalog.current_database())) \
        ORDER BY 1, s.setdatabase DESC) \
     SELECT (",
    clean!(),
    ") AS clean, st.name, \
            st.name = ANY (",
    scope_settings!(),
    ") AS scope, \
            CASE WHEN st.name = ANY (",
    scope_settings!(),
    ") THEN pg_catalog.has_parameter_privilege(st.name, 'SET') END AS may_set, \
            st.value \
       FROM (SELECT 1) one LEFT JOIN stored st ON true \
      ORDER BY st.name"
);

/// Returns whether a scope setting ($1) holds its stored value ($2) and
/// neither the current role nor any role it is a member of may set it.
pub const ROLE_SETTING_BOUND: &str = "SELECT pg_catalog.current_setting($1) = $2 \
    AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles g \
                     WHERE pg_catalog.pg_has_role(current_user, g.oid, 'MEMBER') \
                       AND pg_catalog.has_parameter_privilege(g.oid, $1, 'SET'))";

pub const SET_SETTING: &str = "SELECT pg_catalog.set_config($1, $2, false)";
pub const SET_ROLE: &str = "SELECT pg_catalog.set_config('role', $1, false)";
pub const IS_CURRENT_USER: &str = "SELECT current_user::text = $1";
pub const RESET_ROLE: &str = "RESET ROLE";
pub const ROLE_REFUSAL: &str = "SELECT plexaridb_auth.pdb_role_refusal($1)";

pub const BEGIN: &str = "BEGIN";
pub const COMMIT: &str = "COMMIT";
pub const ROLLBACK: &str = "ROLLBACK";
pub const DISCARD_ALL: &str = "DISCARD ALL";

/// Sets the statement timeout in milliseconds ($1), for the session or for
/// the current transaction alone.
pub const SET_TIMEOUT: &str = "SELECT pg_catalog.set_config('statement_timeout', $1, false)";
pub const SET_TIMEOUT_LOCAL: &str = "SELECT pg_catalog.set_config('statement_timeout', $1, true)";

/// A pooled connection's session settings, set on open and after each reset.
pub const POOL_SESSION: &str = "SET idle_in_transaction_session_timeout = '60s'";
pub const CREATE_EXTENSION: &str = "CREATE EXTENSION IF NOT EXISTS plexaridb";

pub const SERVER_VERSION: &str = "SHOW server_version";
/// Returns whether the packed entry point exists ($1 is its
/// schema-qualified signature) and the database stores UTF-8, the only
/// encoding that entry point accepts.
pub const PACKED_PROBE: &str = "SELECT pg_catalog.to_regprocedure($1) IS NOT NULL \
     AND pg_catalog.current_setting('server_encoding') = 'UTF8'";

pub const EXTENSION_SCHEMA: &str =
    "SELECT extnamespace::regnamespace::text FROM pg_catalog.pg_extension WHERE extname = 'plexaridb'";

/// The statements that name the extension's schema.
pub struct Statements {
    /// Runs Cypher text ($1) and returns one jsonb column, one row per
    /// result row.  The server reads the column in jsonb's binary form, a
    /// version byte followed by the text, rather than casting it to text,
    /// which would cost PostgreSQL a projection per statement.
    pub cypher: String,
    /// Runs Cypher text ($1) with its parameters as JSON text ($2).
    pub cypher_params: String,
    /// Runs Cypher text ($1) with its parameters in the packed binary form
    /// (bytea, $2).
    pub cypher_packed: String,
    /// The packed entry point's signature, which PACKED_PROBE looks up.
    pub packed_signature: String,
    /// Records a new Bolt session: $1 is the session id, $2 the client
    /// address, $3 the application name.
    pub session_connect: String,
    /// Forgets the session whose id is $1.
    pub session_forget: String,
    pub cache_stats: String,
}

impl Statements {
    /// Builds the statements for the extension's schema.  `schema` is the
    /// catalog's regnamespace text: an identifier, already quoted where it
    /// needs quoting.
    pub fn for_schema(schema: &str) -> Statements {
        Statements {
            cypher: format!("SELECT * FROM {schema}.pdb_cypher_bolt($1)"),
            cypher_params: format!("SELECT * FROM {schema}.pdb_cypher_bolt($1, $2::text::jsonb)"),
            cypher_packed: format!("SELECT * FROM {schema}.pdb_cypher_bolt_packed($1, $2)"),
            packed_signature: format!("{schema}.pdb_cypher_bolt_packed(text,bytea)"),
            session_connect: format!("SELECT {schema}._pdb_session_connect($1, $2, $3)"),
            session_forget: format!("SELECT {schema}._pdb_session_forget($1)"),
            cache_stats: format!("SELECT {schema}.pdb_cypher_cache_stats()::text"),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_composed_statements_hold_their_parts() {
        assert!(CLEAN.contains("'plexaridb.acl_traversal_mode']) n WHERE"));
        assert_eq!(ROLE_SETTINGS.matches("plexaridb.tenant_id").count(), 3);
        assert!(ROLE_SETTINGS.contains("SELECT (SELECT current_user = session_user"));
        assert!(SCOPE_CLEAR.contains("unnest(ARRAY['plexaridb.tenant_id'"));
        assert_eq!(scope_settings!().matches("'plexaridb.").count(), SCOPE_SETTINGS_MAX);
        let s = Statements::for_schema("\"my schema\"");
        assert_eq!(s.cypher, "SELECT * FROM \"my schema\".pdb_cypher_bolt($1)");
    }
}
