-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- Regression test: Schema Enforcement / Ontology Constraints
-- Tests: pdb_create_node_type(), pdb_create_edge_type(),
--        pdb_drop_schema_constraint(), pdb_list_schema_constraints(),
--        pdb_enforce_schema(), pdb_validate_graph_schema(),
--        pdb_schema_report()
-- ============================================================================

-- ===== Setup: clean state =====
DELETE FROM pdb_edges WHERE edge_id >= 800000;
DELETE FROM pdb_nodes WHERE node_id >= 800000;
DELETE FROM pdb_schema_constraints;
DROP TRIGGER IF EXISTS trg_pdb_schema_validate_node ON pdb_nodes;
DROP TRIGGER IF EXISTS trg_pdb_schema_validate_edge ON pdb_edges;

-- ===== 1. Create Node Type Constraints =====

-- 1a. Create Person node type with property schema
SELECT (pdb_create_node_type('Person',
    '{"required_properties": ["name"], "property_types": {"name": "string", "age": "number"}, "description": "A person entity"}'::jsonb
))->>'status' AS create_person_status;

-- 1b. Create Company node type
SELECT (pdb_create_node_type('Company',
    '{"required_properties": ["name", "industry"]}'::jsonb
))->>'status' AS create_company_status;

-- ===== 2. Create Edge Type Constraints =====

-- 2a. Create WORKS_AT with endpoint constraints
SELECT (pdb_create_edge_type('WORKS_AT',
    ARRAY['Person'], ARRAY['Company'],
    '{"required_properties": ["since"]}'::jsonb
))->>'status' AS create_works_at_status;

-- 2b. Create KNOWS with Person-to-Person constraint
SELECT (pdb_create_edge_type('KNOWS',
    ARRAY['Person'], ARRAY['Person']
))->>'status' AS create_knows_status;

-- ===== 3. List Schema Constraints =====

-- 3a. Total constraint count
SELECT (pdb_list_schema_constraints())->>'total_constraints' AS total_constraints;

-- 3b. Node type count
SELECT (pdb_list_schema_constraints())->>'node_type_constraints' AS node_type_count;

-- 3c. Edge type count
SELECT (pdb_list_schema_constraints())->>'edge_type_constraints' AS edge_type_count;

-- 3d. Filter by node_type only
SELECT (pdb_list_schema_constraints(1, 'node_type'))->>'total_constraints' AS node_only_count;

-- ===== 4. Enable Enforcement =====

-- 4a. Enable schema enforcement
SELECT (pdb_enforce_schema(1, TRUE))->>'status' AS enforce_status;

-- ===== 5. Test Enforcement: Valid Inserts =====

-- 5a. Valid Person node
INSERT INTO pdb_nodes (node_id, node_type, properties, graph_id)
VALUES (800001, 'Person', '{"name": "Alice", "age": 30}'::jsonb, 1);
SELECT 'PASS' AS valid_person_insert;

-- 5b. Valid Company node
INSERT INTO pdb_nodes (node_id, node_type, properties, graph_id)
VALUES (800002, 'Company', '{"name": "Acme Corp", "industry": "Technology"}'::jsonb, 1);
SELECT 'PASS' AS valid_company_insert;

-- 5c. Valid WORKS_AT edge
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties, graph_id)
VALUES (800001, 800001, 800002, 'WORKS_AT', '{"since": "2020"}'::jsonb, 1);
SELECT 'PASS' AS valid_works_at_insert;

-- 5d. Valid KNOWS edge (Person-to-Person)
INSERT INTO pdb_nodes (node_id, node_type, properties, graph_id)
VALUES (800003, 'Person', '{"name": "Bob"}'::jsonb, 1);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties, graph_id)
VALUES (800002, 800001, 800003, 'KNOWS', '{}'::jsonb, 1);
SELECT 'PASS' AS valid_knows_insert;

-- ===== 6. Test Enforcement: Invalid Inserts (should fail) =====

-- 6a. Unknown node type should be rejected
DO $$
BEGIN
    INSERT INTO pdb_nodes (node_id, node_type, properties, graph_id)
    VALUES (800099, 'Animal', '{"name": "Rex"}'::jsonb, 1);
    RAISE NOTICE 'FAIL: should have rejected unknown node type';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'PASS: rejected unknown node type: %', SQLERRM;
END;
$$;

-- 6b. Missing required property should be rejected
DO $$
BEGIN
    INSERT INTO pdb_nodes (node_id, node_type, properties, graph_id)
    VALUES (800099, 'Person', '{"age": 25}'::jsonb, 1);
    RAISE NOTICE 'FAIL: should have rejected missing required property';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'PASS: rejected missing property: %', SQLERRM;
END;
$$;

-- 6c. Wrong property type should be rejected
DO $$
BEGIN
    INSERT INTO pdb_nodes (node_id, node_type, properties, graph_id)
    VALUES (800099, 'Person', '{"name": "Test", "age": "twenty"}'::jsonb, 1);
    RAISE NOTICE 'FAIL: should have rejected wrong property type';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'PASS: rejected wrong property type: %', SQLERRM;
END;
$$;

-- 6d. Wrong edge endpoint should be rejected
DO $$
BEGIN
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties, graph_id)
    VALUES (800099, 800002, 800001, 'WORKS_AT', '{"since": "2020"}'::jsonb, 1);
    RAISE NOTICE 'FAIL: should have rejected wrong endpoint type';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'PASS: rejected wrong endpoint: %', SQLERRM;
END;
$$;

-- 6e. Missing required edge property should be rejected
DO $$
BEGIN
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties, graph_id)
    VALUES (800099, 800001, 800002, 'WORKS_AT', '{}'::jsonb, 1);
    RAISE NOTICE 'FAIL: should have rejected missing edge property';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'PASS: rejected missing edge property: %', SQLERRM;
END;
$$;

-- 6f. Unknown edge type should be rejected
DO $$
BEGIN
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties, graph_id)
    VALUES (800099, 800001, 800002, 'MANAGES', '{}'::jsonb, 1);
    RAISE NOTICE 'FAIL: should have rejected unknown edge type';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'PASS: rejected unknown edge type: %', SQLERRM;
END;
$$;

-- ===== 7. Validate Graph Schema =====

-- 7a. Validation passes for compliant data
SELECT (pdb_validate_graph_schema(1))->>'valid' AS validation_result;

-- 7b. Zero violations
SELECT (pdb_validate_graph_schema(1))->'summary'->>'violation_count' AS violation_count;

-- ===== 8. Schema Report =====

-- 8a. Report has expected top-level keys.  has_neo4j_comparison
-- must be false: the report carries no 'neo4j_comparison' marketing
-- block.  Vendor comparisons belong in docs/, not in JSONB query
-- outputs.
SELECT (pdb_schema_report(1) ? 'ontology') AS has_ontology,
       (pdb_schema_report(1) ? 'undeclared_types') AS has_undeclared,
       (pdb_schema_report(1) ? 'neo4j_comparison') AS has_neo4j_comparison;

-- 8b. Ontology has 2 node types
SELECT jsonb_array_length(pdb_schema_report(1)->'ontology'->'node_types') AS node_type_count;

-- 8c. Ontology has 2 edge types
SELECT jsonb_array_length(pdb_schema_report(1)->'ontology'->'edge_types') AS edge_type_count;

-- (endpoint_type_constraints is exercised end-to-end by tests further
-- up in this file.)

-- ===== 9. Drop Constraint =====

-- 9a. Drop by name
SELECT (pdb_drop_schema_constraint('edge_type_knows_g1'))->>'status' AS drop_by_name_status;

-- 9b. Verify count reduced
SELECT (pdb_list_schema_constraints())->>'total_constraints' AS after_drop_count;

-- ===== 10. Disable Enforcement =====

-- 10a. Disable enforcement
SELECT (pdb_enforce_schema(1, FALSE))->>'status' AS disable_status;

-- 10b. Unknown type should now succeed (enforcement off)
INSERT INTO pdb_nodes (node_id, node_type, properties, graph_id)
VALUES (800004, 'Animal', '{"name": "Rex"}'::jsonb, 1);
SELECT 'PASS' AS unenforced_insert;

-- ===== 11. Validate After Adding Non-compliant Data =====

-- 11a. Validation should now show violations (Animal is undeclared)
SELECT (pdb_validate_graph_schema(1))->>'valid' AS has_violations;

-- edge type definition and enforcement
SELECT pdb_create_edge_type('TEST_LINK_602', ARRAY['Person'], ARRAY['Company']) IS NOT NULL AS edge_type_created;
-- The listing holds the new edge type and counts every constraint of the graph
SELECT (l->>'total_constraints')::int = (SELECT count(*) FROM pdb_schema_constraints WHERE graph_id = 1)
       AS total_is_every_constraint,
       EXISTS (SELECT 1 FROM jsonb_array_elements(l->'constraints') c
               WHERE c->>'constraint_name' = 'edge_type_test_link_602_g1'
                 AND c->'definition'->'from_types' = '["Person"]'::jsonb) AS new_edge_type_listed
FROM pdb_list_schema_constraints() AS l;

-- Uniqueness constraints cannot be built over the store-backed tables:
-- both creators refuse, so the listings hold none.
SELECT pdb_create_edge_constraint('one_link', 'TEST_LINK_602');
SELECT pdb_create_node_constraint('unique_name', 'name', 'Person');
SELECT count(*) AS edge_constraints FROM pdb_list_edge_constraints();
SELECT count(*) AS node_constraints FROM pdb_list_node_constraints();
SELECT count(*) AS all_constraints FROM pdb_list_constraints();

-- ===== Cleanup =====
DELETE FROM pdb_edges WHERE edge_id >= 800000;
DELETE FROM pdb_nodes WHERE node_id >= 800000;
DELETE FROM pdb_schema_constraints;
DROP TRIGGER IF EXISTS trg_pdb_schema_validate_node ON pdb_nodes;
DROP TRIGGER IF EXISTS trg_pdb_schema_validate_edge ON pdb_edges;
