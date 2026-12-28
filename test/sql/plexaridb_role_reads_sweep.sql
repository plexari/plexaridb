-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file

-- ============================================================================
-- Every function that reads graph data, run as roles that may read less
--
-- The functions are the extension inventory's graph-data class: those whose
-- C entry lives in the engine's graph code, or whose SQL body reads a graph
-- table or Cypher.  scripts/check-algorithm-role-reads.sh derives the class
-- and holds the list below to it (--regenerate rewrites it).  Each function
-- is called with arguments made from its required parameters' types (small
-- integers for ids and depths, a type name for text), every call in a
-- subtransaction rolled back after its answer is read, so no call changes
-- what the next one reads.
--
-- 1. The role switch: under row security that hides one edge from rr_few,
--    each reader answers rr_few in a backend that first ran it as rr_all
--    exactly what it answers rr_few in a fresh backend.  The readers are
--    the class less its writers and its randomised algorithms (by name, in
--    rr_sweep); a function whose answer still differs between two fresh
--    runs is left out of the comparison.
-- 2. A role with no privilege on any graph table: every function refuses,
--    fails, or answers nothing -- or is listed below with why its answer is
--    no graph data.
-- The rr_* roles and the RR* labels are this file's.
-- ============================================================================
SET client_min_messages = warning;
DROP ROLE IF EXISTS rr_all;
DROP ROLE IF EXISTS rr_few;
DROP ROLE IF EXISTS rr_none;
DROP ROLE IF EXISTS rr_reader;
RESET client_min_messages;
CREATE ROLE rr_reader BYPASSRLS;
CREATE ROLE rr_all;
CREATE ROLE rr_few;
CREATE ROLE rr_none;
SELECT pdb_grant_tenant_access('rr_reader') IS NOT NULL AS reader_granted,
       pdb_grant_tenant_access('rr_all') IS NOT NULL AS all_granted,
       pdb_grant_tenant_access('rr_few') IS NOT NULL AS few_granted;
GRANT USAGE ON SCHEMA plexaridb TO rr_none;

-- four nodes: a triangle 1 -> 2 -> 3 -> 1 and a spoke 777 -> 1, the spoke
-- and its node hidden from rr_few (777: an id no count or depth mistakes)
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT g, 'RR', ARRAY['RR'], jsonb_build_object('id', g, 'name', 'n' || g)
  FROM unnest(ARRAY[1, 2, 3, 777]) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (1, 1, 2, 'RRE', '{"w": 1}'), (2, 2, 3, 'RRE', '{"w": 1}'),
    (3, 3, 1, 'RRE', '{"w": 1}'), (4, 777, 1, 'RRE', '{"w": 1}');
SET client_min_messages = warning;
SELECT public.test_store_build() IS NOT NULL AS built;
RESET client_min_messages;
ALTER TABLE pdb_edges_topology ENABLE ROW LEVEL SECURITY;
CREATE POLICY rr_all_edges ON pdb_edges_topology TO rr_all USING (true);
CREATE POLICY rr_few_edges ON pdb_edges_topology TO rr_few USING (edge_id <> 4);
ALTER TABLE pdb_nodes ENABLE ROW LEVEL SECURITY;
CREATE POLICY rr_all_nodes ON pdb_nodes TO rr_all USING (true);
CREATE POLICY rr_few_nodes ON pdb_nodes TO rr_few USING (node_id <> 777);

CREATE TABLE public.rr_graph_functions (name text PRIMARY KEY);
\set ECHO none
-- BEGIN GRAPH FUNCTIONS (generated: scripts/check-algorithm-role-reads.sh --regenerate)
INSERT INTO public.rr_graph_functions VALUES
    ('_apoc_atomic_exec'),
    ('_apoc_cypher_rows'),
    ('_pdb_count_deltas_note'),
    ('_pdb_count_fold_lock'),
    ('_pdb_departure_collectable'),
    ('_pdb_derived_truncate_reset'),
    ('_pdb_drop_declared_constraint'),
    ('_pdb_drop_store_node_index'),
    ('_pdb_edge_after_hook'),
    ('_pdb_edge_before_hook'),
    ('_pdb_edge_cascade_delete'),
    ('_pdb_edge_cascade_delete_rows'),
    ('_pdb_edge_creator_stamp'),
    ('_pdb_edge_props'),
    ('_pdb_edge_scope_due'),
    ('_pdb_edge_scope_maintain'),
    ('_pdb_edge_scope_rows'),
    ('_pdb_edge_type_counts_apply'),
    ('_pdb_edge_type_counts_maintain_del'),
    ('_pdb_edge_type_counts_maintain_del_rows'),
    ('_pdb_edge_type_counts_maintain_ins'),
    ('_pdb_edge_type_counts_maintain_upd'),
    ('_pdb_edge_type_counts_maintain_upd_rows'),
    ('_pdb_edge_type_counts_rows_ins'),
    ('_pdb_edge_type_name'),
    ('_pdb_edge_type_name_of'),
    ('_pdb_edge_type_register'),
    ('_pdb_edges_view_flush'),
    ('_pdb_edges_view_insert'),
    ('_pdb_edges_view_update'),
    ('_pdb_float_jsonb'),
    ('_pdb_gds_projection_enter'),
    ('_pdb_gds_projection_leave'),
    ('_pdb_hooks_attach'),
    ('_pdb_hooks_changed'),
    ('_pdb_label_counts_maintain_del'),
    ('_pdb_label_counts_maintain_del_rows'),
    ('_pdb_label_counts_maintain_ins'),
    ('_pdb_label_counts_maintain_upd'),
    ('_pdb_label_counts_stage'),
    ('_pdb_label_counts_stage_reset'),
    ('_pdb_mapped_anchor_bound'),
    ('_pdb_mapped_anchor_held'),
    ('_pdb_mapped_anchor_set'),
    ('_pdb_mapped_anchor_spec'),
    ('_pdb_mapped_build_if_behind'),
    ('_pdb_mapped_edge_payload_guard'),
    ('_pdb_mapped_edge_payload_rows'),
    ('_pdb_mapped_edge_write_guard'),
    ('_pdb_mapped_follow_node'),
    ('_pdb_mapped_follow_renames'),
    ('_pdb_mapped_forget_dropped'),
    ('_pdb_mapped_graph_refresh_body'),
    ('_pdb_mapped_graph_refresh_incremental_body'),
    ('_pdb_mapped_mappings_forget'),
    ('_pdb_mapped_note_pending'),
    ('_pdb_mapped_register_oid'),
    ('_pdb_mapped_reserve_edge_type'),
    ('_pdb_mapped_source_arg'),
    ('_pdb_mapped_source_rel'),
    ('_pdb_mapped_sync_edges_body'),
    ('_pdb_mapped_sync_edges_keyed'),
    ('_pdb_mapped_sync_edges_of'),
    ('_pdb_mapped_sync_join'),
    ('_pdb_mapped_sync_nodes_body'),
    ('_pdb_mapped_sync_nodes_keyed'),
    ('_pdb_mapped_verify_body'),
    ('_pdb_membership_remove'),
    ('_pdb_merge_upsert'),
    ('_pdb_node_fulltext_maintain_ins'),
    ('_pdb_node_fulltext_maintain_upd'),
    ('_pdb_node_fulltext_rows_ins'),
    ('_pdb_node_fulltext_rows_upd'),
    ('_pdb_node_graphs_maintain'),
    ('_pdb_node_graphs_maintain_rows'),
    ('_pdb_nodes_delete_guard'),
    ('_pdb_nodes_embedding_guard'),
    ('_pdb_registry_changed'),
    ('_pdb_rls_record_entries'),
    ('_pdb_rls_record_entries_valid'),
    ('_pdb_rls_record_put'),
    ('_pdb_rls_settle'),
    ('_pdb_rls_tenant_statistics'),
    ('_pdb_row_jsonb'),
    ('_pdb_scope_edge_text'),
    ('_pdb_scope_edges'),
    ('_pdb_scope_edges_undirected'),
    ('_pdb_scope_end_visible'),
    ('_pdb_scope_ends_unenforced'),
    ('_pdb_scope_flip_register'),
    ('_pdb_scope_graph'),
    ('_pdb_scope_nodes'),
    ('_pdb_scope_nodes_hidden'),
    ('_pdb_scope_refuse_restricted'),
    ('_pdb_scope_topology'),
    ('_pdb_store_declare_node_index'),
    ('_pdb_store_eprop_epoch_bump'),
    ('_pdb_store_eprop_epoch_rows'),
    ('_pdb_store_node_epoch_bump'),
    ('_pdb_store_node_epoch_bump_del'),
    ('_pdb_store_node_epoch_bump_del_rows'),
    ('_pdb_store_node_epoch_bump_ins'),
    ('_pdb_store_node_epoch_bump_upd'),
    ('_pdb_store_node_epoch_touch'),
    ('_pdb_store_note_index_declared'),
    ('_pdb_store_prop_epoch_bump'),
    ('_pdb_store_resolve_index_kinds'),
    ('_pdb_trigger_forwarded'),
    ('_pdb_triple_counts_apply'),
    ('_pdb_triple_counts_maintain_del'),
    ('_pdb_triple_counts_maintain_del_rows'),
    ('_pdb_triple_counts_maintain_ins'),
    ('_pdb_triple_counts_maintain_upd'),
    ('_pdb_triple_counts_maintain_upd_rows'),
    ('_pdb_triple_counts_rows_ins'),
    ('_pdb_vchange_drop_all'),
    ('_pdb_vchange_drop_statements'),
    ('_pdb_vchange_source'),
    ('_pdb_vchange_stmt_delete'),
    ('_pdb_vchange_stmt_delete_rows'),
    ('_pdb_vchange_stmt_insert'),
    ('_pdb_vchange_stmt_insert_rows'),
    ('_pdb_vchange_stmt_update'),
    ('_pdb_vchange_stmt_update_rows'),
    ('_pdb_view_tracking_sync'),
    ('_pdb_visible_edges'),
    ('_pdb_visible_topology'),
    ('apoc__crm_insert_edge'),
    ('apoc__crm_insert_node'),
    ('apoc__crm_node_yield'),
    ('apoc__crm_rel_yield'),
    ('apoc__crm_relabel_nodes'),
    ('apoc__crm_setprop_nodes'),
    ('apoc__crm_setprop_rels'),
    ('apoc__crm_update_nodes'),
    ('apoc__crm_update_rels'),
    ('apoc__graph_copy_edge'),
    ('apoc__graph_delete_edge'),
    ('apoc__graph_delete_node'),
    ('apoc__mg_bfs'),
    ('apoc__mg_node_json'),
    ('apoc__mg_search'),
    ('apoc_algo_allsimplepaths'),
    ('apoc_algo_astar'),
    ('apoc_algo_dijkstra'),
    ('apoc_algo_dijkstrawithdefaultweight'),
    ('apoc_algo_shortestpath'),
    ('apoc_atomic_add'),
    ('apoc_atomic_concat'),
    ('apoc_atomic_insert'),
    ('apoc_atomic_remove'),
    ('apoc_atomic_subtract'),
    ('apoc_atomic_update'),
    ('apoc_case'),
    ('apoc_coll_flatten'),
    ('apoc_coll_runningtotal'),
    ('apoc_collapse_nodes'),
    ('apoc_convert_totree'),
    ('apoc_create_addlabels'),
    ('apoc_create_node'),
    ('apoc_create_nodes'),
    ('apoc_create_relationship'),
    ('apoc_create_removelabels'),
    ('apoc_create_removeproperties'),
    ('apoc_create_removerelproperties'),
    ('apoc_create_setlabels'),
    ('apoc_create_setproperties'),
    ('apoc_create_setproperty'),
    ('apoc_create_setrelproperties'),
    ('apoc_create_setrelproperty'),
    ('apoc_create_vnode_from'),
    ('apoc_cypher_doit'),
    ('apoc_cypher_run'),
    ('apoc_cypher_runfirstcolumnmany'),
    ('apoc_cypher_runfirstcolumnsingle'),
    ('apoc_cypher_runmany'),
    ('apoc_cypher_runmanyreadonly'),
    ('apoc_cypher_runschema'),
    ('apoc_cypher_runwrite'),
    ('apoc_do_case'),
    ('apoc_do_when'),
    ('apoc_label_exists'),
    ('apoc_map_fromlists'),
    ('apoc_map_fromnodes'),
    ('apoc_map_frompairs'),
    ('apoc_math_regr'),
    ('apoc_merge_node'),
    ('apoc_merge_node_eager'),
    ('apoc_merge_relationship'),
    ('apoc_merge_relationship_eager'),
    ('apoc_meta_data'),
    ('apoc_meta_nodes_count'),
    ('apoc_meta_nodetypeproperties'),
    ('apoc_meta_reltypeproperties'),
    ('apoc_meta_schema'),
    ('apoc_meta_stats'),
    ('apoc_neighbors_athop'),
    ('apoc_neighbors_athop_count'),
    ('apoc_neighbors_byhop'),
    ('apoc_neighbors_byhop_count'),
    ('apoc_neighbors_tohop'),
    ('apoc_neighbors_tohop_count'),
    ('apoc_node_degree'),
    ('apoc_node_degree_in'),
    ('apoc_node_degree_out'),
    ('apoc_node_degreein'),
    ('apoc_node_degreeout'),
    ('apoc_node_labels'),
    ('apoc_node_relationship_exists'),
    ('apoc_node_relationship_types'),
    ('apoc_node_relationships_exist'),
    ('apoc_nodes_connected'),
    ('apoc_nodes_delete'),
    ('apoc_nodes_get'),
    ('apoc_nodes_isdense'),
    ('apoc_nodes_link'),
    ('apoc_nodes_relationship_types'),
    ('apoc_nodes_relationships_exist'),
    ('apoc_path_expand'),
    ('apoc_path_expandconfig'),
    ('apoc_path_subgraphnodes'),
    ('apoc_periodic_commit'),
    ('apoc_periodic_iterate'),
    ('apoc_refactor_categorize'),
    ('apoc_refactor_clonenodes'),
    ('apoc_refactor_collapsenode'),
    ('apoc_refactor_deleteandreconnect'),
    ('apoc_refactor_extractnode'),
    ('apoc_refactor_from'),
    ('apoc_refactor_invert'),
    ('apoc_refactor_mergenodes'),
    ('apoc_refactor_mergerelationships'),
    ('apoc_refactor_normalizeasboolean'),
    ('apoc_refactor_rename_label'),
    ('apoc_refactor_rename_nodeproperty'),
    ('apoc_refactor_rename_type'),
    ('apoc_refactor_rename_typeproperty'),
    ('apoc_refactor_settype'),
    ('apoc_refactor_to'),
    ('apoc_rel_endnode'),
    ('apoc_rel_startnode'),
    ('apoc_rel_type'),
    ('apoc_search_node'),
    ('apoc_search_nodeall'),
    ('apoc_search_nodeallreduced'),
    ('apoc_search_nodereduced'),
    ('apoc_stats_degrees'),
    ('apoc_virtual_subgraph'),
    ('pdb_adamic_adar'),
    ('pdb_adamic_adar_pairs'),
    ('pdb_add_node_to_graph'),
    ('pdb_add_node_to_graph_id'),
    ('pdb_adjacency_list'),
    ('pdb_algebraic_connectivity'),
    ('pdb_algorithm_capacity_report'),
    ('pdb_all_simple_paths'),
    ('pdb_allsp_spi_dag_hits'),
    ('pdb_anchored_hop_hits'),
    ('pdb_anchored_skip_hits'),
    ('pdb_ann_search'),
    ('pdb_ann_search_cypher'),
    ('pdb_ann_search_masked'),
    ('pdb_ann_status'),
    ('pdb_apoc_rf_node'),
    ('pdb_apoc_rf_rel'),
    ('pdb_assert_no_reserved_keys'),
    ('pdb_astar_distance'),
    ('pdb_astar_path'),
    ('pdb_auto_embed_setup'),
    ('pdb_auto_embed_teardown'),
    ('pdb_avg_degree'),
    ('pdb_avg_local_efficiency'),
    ('pdb_avg_path_length'),
    ('pdb_band_copies'),
    ('pdb_bellman_ford'),
    ('pdb_betweenness_centrality'),
    ('pdb_bfs_filtered'),
    ('pdb_bfs_traversal'),
    ('pdb_bfs_traversal_original'),
    ('pdb_bipartite_matching'),
    ('pdb_bipartite_matching_size'),
    ('pdb_bipartite_sets'),
    ('pdb_bound_dst_anchor_hits'),
    ('pdb_bulk_execute'),
    ('pdb_bulk_execute_text'),
    ('pdb_bulk_load_edges'),
    ('pdb_bulk_load_nodes'),
    ('pdb_burt_constraint'),
    ('pdb_cache_hit_ratio'),
    ('pdb_cache_metrics'),
    ('pdb_can_reach'),
    ('pdb_centrality_ranking'),
    ('pdb_chain_frontier_fused_hits'),
    ('pdb_chain_fusion_hits'),
    ('pdb_chained_native_hits'),
    ('pdb_check_algorithm_capacity'),
    ('pdb_check_edge_unique'),
    ('pdb_check_existence_violations'),
    ('pdb_check_immutable_edge'),
    ('pdb_check_index_coverage'),
    ('pdb_check_operation_allowed'),
    ('pdb_check_unique_violations'),
    ('pdb_check_version'),
    ('pdb_chromatic_number'),
    ('pdb_cleanup_temp_graphs'),
    ('pdb_clear_node_ttl'),
    ('pdb_closeness_centrality'),
    ('pdb_closure_split_hits'),
    ('pdb_clustering_coefficient'),
    ('pdb_common_neighbors'),
    ('pdb_common_neighbors_pairs'),
    ('pdb_community_metrics'),
    ('pdb_complement_edge_count'),
    ('pdb_component_count'),
    ('pdb_component_sizes'),
    ('pdb_compute_node_structural'),
    ('pdb_condensation_edges'),
    ('pdb_conductance'),
    ('pdb_connected_components'),
    ('pdb_constraint_violations'),
    ('pdb_copy_edges_from'),
    ('pdb_copy_nodes_from'),
    ('pdb_core_numbers'),
    ('pdb_core_periphery'),
    ('pdb_core_periphery_quality'),
    ('pdb_cosine_similarity'),
    ('pdb_cosine_similarity_neighbors'),
    ('pdb_count_distinct_edges'),
    ('pdb_count_distinct_nodes'),
    ('pdb_count_dst_in_emitter'),
    ('pdb_count_squares'),
    ('pdb_count_store_compact'),
    ('pdb_count_store_hits'),
    ('pdb_count_store_rebuild'),
    ('pdb_create_edge'),
    ('pdb_create_edge_constraint'),
    ('pdb_create_edge_in_graph'),
    ('pdb_create_fulltext_index'),
    ('pdb_create_fuzzy_index'),
    ('pdb_create_graph'),
    ('pdb_create_label_index'),
    ('pdb_create_materialized_view'),
    ('pdb_create_node'),
    ('pdb_create_node_constraint'),
    ('pdb_create_node_if_not_exists'),
    ('pdb_create_node_in_graph'),
    ('pdb_create_property_graph_ddl'),
    ('pdb_create_property_index'),
    ('pdb_create_property_index_async'),
    ('pdb_create_snapshot'),
    ('pdb_create_temp_graph'),
    ('pdb_create_undirected_edge'),
    ('pdb_create_union_view'),
    ('pdb_create_vector_index'),
    ('pdb_csr_degree'),
    ('pdb_csr_degree_support'),
    ('pdb_csr_expand'),
    ('pdb_csr_expand_support'),
    ('pdb_csr_label_elisions'),
    ('pdb_csr_scan_entries'),
    ('pdb_csr_topk'),
    ('pdb_csr_topk_hits'),
    ('pdb_csr_topk_id_reads'),
    ('pdb_csr_topk_key_reads'),
    ('pdb_csr_topk_support'),
    ('pdb_csr_topo_hits'),
    ('pdb_csv_admin_import'),
    ('pdb_cypher'),
    ('pdb_cypher_batch_with_stats'),
    ('pdb_cypher_bolt'),
    ('pdb_cypher_bolt_packed'),
    ('pdb_cypher_cache_clear'),
    ('pdb_cypher_cache_stats'),
    ('pdb_cypher_cursor_open'),
    ('pdb_cypher_explain'),
    ('pdb_cypher_labels'),
    ('pdb_cypher_lex'),
    ('pdb_cypher_order_cmp'),
    ('pdb_cypher_order_eq'),
    ('pdb_cypher_order_ge'),
    ('pdb_cypher_order_gt'),
    ('pdb_cypher_order_le'),
    ('pdb_cypher_order_lt'),
    ('pdb_cypher_parse'),
    ('pdb_cypher_parse_check'),
    ('pdb_cypher_profile'),
    ('pdb_cypher_require'),
    ('pdb_cypher_sort_distinct_cuts'),
    ('pdb_cypher_sort_distinct_extends'),
    ('pdb_cypher_sort_jsonb_compares'),
    ('pdb_cypher_template_stats'),
    ('pdb_cypher_timed'),
    ('pdb_cypher_with_stats'),
    ('pdb_datetime_create_index'),
    ('pdb_datetime_index_audit'),
    ('pdb_datetime_range'),
    ('pdb_default_graph_departed'),
    ('pdb_default_graph_rederive'),
    ('pdb_degree_assortativity'),
    ('pdb_degree_centrality'),
    ('pdb_degree_correlation'),
    ('pdb_degree_distribution'),
    ('pdb_degree_histogram'),
    ('pdb_degree_sequence'),
    ('pdb_degree_two_hop_hits'),
    ('pdb_degree_write'),
    ('pdb_delete_edge_in_graph'),
    ('pdb_delete_incoming_edges'),
    ('pdb_delete_node_if_exists'),
    ('pdb_delete_node_in_graph'),
    ('pdb_delete_nodes_by_type'),
    ('pdb_delete_nodes_limited'),
    ('pdb_delete_outgoing_edges'),
    ('pdb_delta_index_builds'),
    ('pdb_delta_index_extends'),
    ('pdb_delta_index_reuses'),
    ('pdb_delta_read_stats'),
    ('pdb_demote_property'),
    ('pdb_detach_node'),
    ('pdb_dfs_filtered'),
    ('pdb_dfs_find_root'),
    ('pdb_dfs_iterative_deepening'),
    ('pdb_dfs_profile'),
    ('pdb_dfs_traversal'),
    ('pdb_dfs_unique'),
    ('pdb_dice_coefficient'),
    ('pdb_dijkstra'),
    ('pdb_dijkstra_bidirectional'),
    ('pdb_dijkstra_jsonb_weight'),
    ('pdb_dijkstra_path'),
    ('pdb_dijkstra_turn_cost'),
    ('pdb_disable_immutable_checks'),
    ('pdb_disable_rls'),
    ('pdb_disable_user_isolation'),
    ('pdb_disk_metrics'),
    ('pdb_dominating_set'),
    ('pdb_dominating_set_size'),
    ('pdb_drop_edge_constraint'),
    ('pdb_drop_fuzzy_index'),
    ('pdb_drop_graph'),
    ('pdb_drop_materialized_view'),
    ('pdb_drop_node_constraint'),
    ('pdb_drop_property_index'),
    ('pdb_drop_temp_graph'),
    ('pdb_dst_bitmap_paths'),
    ('pdb_dump_nodes_cypher'),
    ('pdb_dyad_census'),
    ('pdb_eccentricity'),
    ('pdb_edge_betweenness_centrality'),
    ('pdb_edge_committed'),
    ('pdb_edge_connectivity'),
    ('pdb_edge_creator_admits'),
    ('pdb_edge_creator_guard'),
    ('pdb_edge_creator_owns'),
    ('pdb_edge_endpoint_check'),
    ('pdb_edge_endpoint_types'),
    ('pdb_edge_graphs_of'),
    ('pdb_edge_in_graph_id'),
    ('pdb_edge_jaccard'),
    ('pdb_edge_jsonb_check'),
    ('pdb_edge_props_delete'),
    ('pdb_edge_props_read'),
    ('pdb_edge_props_weight'),
    ('pdb_edge_props_write'),
    ('pdb_edge_quant_decided_rows'),
    ('pdb_edge_tenant_delete_guard'),
    ('pdb_edge_type_id'),
    ('pdb_edges_total'),
    ('pdb_eigenvector_centrality'),
    ('pdb_embedding_edge_trigger'),
    ('pdb_embedding_node_trigger'),
    ('pdb_embedding_status'),
    ('pdb_enable_audit'),
    ('pdb_enable_change_notifications'),
    ('pdb_enable_immutable_checks'),
    ('pdb_enable_rls'),
    ('pdb_enable_user_isolation'),
    ('pdb_enforce_schema'),
    ('pdb_ensure_analyzed'),
    ('pdb_ensure_array'),
    ('pdb_estimate_edge_count'),
    ('pdb_estimate_node_count'),
    ('pdb_estimate_query_memory'),
    ('pdb_estimated_counts'),
    ('pdb_etouched_extends'),
    ('pdb_etouched_rebuilds'),
    ('pdb_eulerian_path'),
    ('pdb_expand_cache_clear'),
    ('pdb_expand_cache_stats'),
    ('pdb_expire_ttl'),
    ('pdb_export_cypher'),
    ('pdb_export_json'),
    ('pdb_export_nodes_jsonb'),
    ('pdb_faceted_search'),
    ('pdb_fast_insert_nodes'),
    ('pdb_fastrp'),
    ('pdb_federated_import'),
    ('pdb_find_articulation_points'),
    ('pdb_find_bridges'),
    ('pdb_find_cliques'),
    ('pdb_find_duplicates'),
    ('pdb_find_exact_duplicates'),
    ('pdb_find_shortest_path'),
    ('pdb_floyd_warshall'),
    ('pdb_fof_anti_count_hits'),
    ('pdb_fof_meet_hits'),
    ('pdb_friends_within'),
    ('pdb_friends_within_support'),
    ('pdb_fulltext_create_index'),
    ('pdb_fulltext_search_edges'),
    ('pdb_fulltext_search_nodes'),
    ('pdb_functional_count_hits'),
    ('pdb_fuzzy_search_edges'),
    ('pdb_fuzzy_search_nodes'),
    ('pdb_gai_hub_hits'),
    ('pdb_gai_stats'),
    ('pdb_gai_stats_hits'),
    ('pdb_gai_stats_misses'),
    ('pdb_gai_stats_reset'),
    ('pdb_gds_demo'),
    ('pdb_gds_fastrp'),
    ('pdb_gds_graph_project'),
    ('pdb_gds_node_classification'),
    ('pdb_gds_run'),
    ('pdb_generate_ba_graph'),
    ('pdb_generate_id'),
    ('pdb_generate_watts_strogatz'),
    ('pdb_geojson_bbox'),
    ('pdb_geojson_point'),
    ('pdb_get_edge_ttl'),
    ('pdb_get_node_ttl'),
    ('pdb_global_clustering_coefficient'),
    ('pdb_global_efficiency'),
    ('pdb_gql_create_property_graph'),
    ('pdb_gql_validate_graph'),
    ('pdb_grant_tenant_access'),
    ('pdb_graph_am_handler'),
    ('pdb_graph_bulk_load'),
    ('pdb_graph_catalog_changed'),
    ('pdb_graph_catalog_guard'),
    ('pdb_graph_coloring'),
    ('pdb_graph_complement'),
    ('pdb_graph_constraints_validate'),
    ('pdb_graph_counts'),
    ('pdb_graph_density'),
    ('pdb_graph_diameter'),
    ('pdb_graph_eccentricity'),
    ('pdb_graph_edit_distance'),
    ('pdb_graph_fingerprint'),
    ('pdb_graph_girth'),
    ('pdb_graph_hash'),
    ('pdb_graph_idx_handler'),
    ('pdb_graph_info'),
    ('pdb_graph_members'),
    ('pdb_graph_partition'),
    ('pdb_graph_partition_cut'),
    ('pdb_graph_project'),
    ('pdb_graph_project_estimate'),
    ('pdb_graph_radius'),
    ('pdb_graph_reader_stats'),
    ('pdb_graph_reader_test_csr'),
    ('pdb_graph_reader_test_heap'),
    ('pdb_graph_reader_test_null'),
    ('pdb_graph_reader_test_overlay'),
    ('pdb_graph_schema'),
    ('pdb_graph_store_bfs'),
    ('pdb_graph_store_build'),
    ('pdb_graph_store_build_phases'),
    ('pdb_graph_store_delta_add'),
    ('pdb_graph_store_delta_remove'),
    ('pdb_graph_store_edge_delta_del'),
    ('pdb_graph_store_edge_delta_ins'),
    ('pdb_graph_store_edge_delta_upd'),
    ('pdb_graph_store_health'),
    ('pdb_graph_store_info'),
    ('pdb_graph_store_minor_fold'),
    ('pdb_graph_store_neighbor_tids'),
    ('pdb_graph_store_note_edge_update'),
    ('pdb_graph_store_pagerank'),
    ('pdb_graph_store_pool_info'),
    ('pdb_graph_store_rebuild'),
    ('pdb_graph_store_record_selftest'),
    ('pdb_graph_store_run'),
    ('pdb_graph_store_segment_peek'),
    ('pdb_graph_store_segment_plant'),
    ('pdb_graph_store_segment_selftest'),
    ('pdb_graph_store_stage_capacity_selftest'),
    ('pdb_graph_store_tids_fresh'),
    ('pdb_graph_store_truncate'),
    ('pdb_graph_store_typed_runs'),
    ('pdb_graph_summary'),
    ('pdb_graph_table'),
    ('pdb_graph_write_guard'),
    ('pdb_graphview_filter_neighbor_count'),
    ('pdb_graphview_filter_node_count'),
    ('pdb_graphview_projection_neighbor_count'),
    ('pdb_graphview_projection_node_count'),
    ('pdb_harmonic_centrality'),
    ('pdb_has_cycle'),
    ('pdb_has_negative_cycle'),
    ('pdb_hits'),
    ('pdb_hot_id_probe_hits'),
    ('pdb_hybrid_search'),
    ('pdb_iddfs'),
    ('pdb_iddfs_find'),
    ('pdb_import_benchmark'),
    ('pdb_import_edges_batch'),
    ('pdb_import_edges_from_query'),
    ('pdb_import_fast'),
    ('pdb_import_graphml_nodes'),
    ('pdb_import_nodes_batch'),
    ('pdb_import_nodes_csv'),
    ('pdb_import_nodes_from_query'),
    ('pdb_import_plan'),
    ('pdb_import_status'),
    ('pdb_import_turbo'),
    ('pdb_independent_set'),
    ('pdb_independent_set_size'),
    ('pdb_index_report'),
    ('pdb_index_suggestions'),
    ('pdb_indexes_drop_secondary'),
    ('pdb_influence_maximization'),
    ('pdb_is_bipartite'),
    ('pdb_is_dag'),
    ('pdb_is_eulerian'),
    ('pdb_is_self_complementary'),
    ('pdb_jaccard_similarity'),
    ('pdb_jaccard_similarity_pairs'),
    ('pdb_journal_dir_scans'),
    ('pdb_jsonb_direct_verified'),
    ('pdb_k_core'),
    ('pdb_k_hop_sample'),
    ('pdb_k_shortest_distances'),
    ('pdb_k_shortest_paths'),
    ('pdb_katz_centrality'),
    ('pdb_key_probe_batch_rows'),
    ('pdb_keyset_paginate'),
    ('pdb_kmeans'),
    ('pdb_label_counts_staged'),
    ('pdb_label_nodes'),
    ('pdb_label_propagation_communities'),
    ('pdb_label_propagation_seeded'),
    ('pdb_laplacian_spectrum'),
    ('pdb_large_graph_demo'),
    ('pdb_large_graph_embedding'),
    ('pdb_large_graph_node2vec'),
    ('pdb_leiden_communities'),
    ('pdb_leiden_init'),
    ('pdb_leiden_update'),
    ('pdb_leiden_write'),
    ('pdb_link_prediction'),
    ('pdb_link_prediction_pair'),
    ('pdb_list_fuzzy_indexes'),
    ('pdb_list_graph_indexes'),
    ('pdb_list_graphs'),
    ('pdb_list_property_indexes'),
    ('pdb_list_temp_graphs'),
    ('pdb_list_ttl'),
    ('pdb_load_csv_batch_plan'),
    ('pdb_load_csv_batched'),
    ('pdb_load_csv_from_url'),
    ('pdb_load_csv_from_zip'),
    ('pdb_local_efficiency'),
    ('pdb_louvain_communities'),
    ('pdb_lowest_common_ancestor'),
    ('pdb_mandatory_match_count'),
    ('pdb_mandatory_match_nodes'),
    ('pdb_mapped_graph_add_join_table'),
    ('pdb_mapped_graph_add_relation'),
    ('pdb_mapped_graph_auto_register'),
    ('pdb_mapped_graph_auto_register_incremental'),
    ('pdb_mapped_graph_create'),
    ('pdb_mapped_graph_create_topology'),
    ('pdb_mapped_graph_drop'),
    ('pdb_mapped_graph_install_triggers'),
    ('pdb_mapped_graph_list'),
    ('pdb_mapped_graph_sync_edges'),
    ('pdb_mapped_graph_sync_nodes'),
    ('pdb_mapped_graph_verify'),
    ('pdb_mapped_mappings_changed'),
    ('pdb_mapped_source_bind'),
    ('pdb_mapped_source_release'),
    ('pdb_mapped_source_unregister'),
    ('pdb_max_flow'),
    ('pdb_maximum_clique_size'),
    ('pdb_median'),
    ('pdb_mem_project'),
    ('pdb_mem_project_degree'),
    ('pdb_mem_project_dijkstra'),
    ('pdb_mem_project_drop'),
    ('pdb_mem_project_list'),
    ('pdb_mem_project_pagerank'),
    ('pdb_mem_project_stats'),
    ('pdb_mem_project_triangle_count'),
    ('pdb_mem_project_wcc'),
    ('pdb_membership_migrate'),
    ('pdb_membership_removal_guard'),
    ('pdb_membership_tenant_guard'),
    ('pdb_membership_user_guard'),
    ('pdb_memory_budget_mb'),
    ('pdb_memory_cleanup'),
    ('pdb_merge_batch'),
    ('pdb_merge_lock_node'),
    ('pdb_merge_lock_relationship'),
    ('pdb_merge_nodes'),
    ('pdb_merge_upsert'),
    ('pdb_merge_upsert_changed'),
    ('pdb_metrics'),
    ('pdb_metrics_json'),
    ('pdb_min_cut'),
    ('pdb_minimum_spanning_tree'),
    ('pdb_missing_indexes'),
    ('pdb_modularity'),
    ('pdb_modularity_components'),
    ('pdb_motif_counts'),
    ('pdb_mst_total_weight'),
    ('pdb_multi_sort_nodes'),
    ('pdb_multi_source_bfs'),
    ('pdb_native_chain_hits'),
    ('pdb_native_eclass_hits'),
    ('pdb_native_fetch_nodes'),
    ('pdb_native_fetch_queries'),
    ('pdb_native_frontier_hits'),
    ('pdb_native_topk_hits'),
    ('pdb_native_verdict_edges'),
    ('pdb_neighborhood_json'),
    ('pdb_neighborhood_similarity'),
    ('pdb_neighbors'),
    ('pdb_neighbors_undirected'),
    ('pdb_neighbors_with_direction'),
    ('pdb_neighbour_listings'),
    ('pdb_neo4j_compat_report'),
    ('pdb_neo4j_import'),
    ('pdb_network_robustness'),
    ('pdb_next_edge_id'),
    ('pdb_next_node_id'),
    ('pdb_node_cas'),
    ('pdb_node_creator_guard'),
    ('pdb_node_fingerprint'),
    ('pdb_node_fulltext_rebuild'),
    ('pdb_node_graphs_of'),
    ('pdb_node_has_label'),
    ('pdb_node_in_graph_id'),
    ('pdb_node_incr'),
    ('pdb_node_is_in_graph'),
    ('pdb_node_jsonb_check'),
    ('pdb_node_key'),
    ('pdb_node_key_scan'),
    ('pdb_node_key_scan_eq'),
    ('pdb_node_key_scan_eq_setting'),
    ('pdb_node_key_scan_eq_support'),
    ('pdb_node_key_scan_text'),
    ('pdb_node_key_text'),
    ('pdb_node_patch'),
    ('pdb_node_pop'),
    ('pdb_node_props_delete'),
    ('pdb_node_props_read'),
    ('pdb_node_props_write'),
    ('pdb_node_push'),
    ('pdb_node_reciprocity'),
    ('pdb_node_ref_action'),
    ('pdb_node_ref_check'),
    ('pdb_node_setnx'),
    ('pdb_node_tenant_guard'),
    ('pdb_node_touched_extends'),
    ('pdb_node_touched_index_extends'),
    ('pdb_node_touched_index_rebuilds'),
    ('pdb_node_touched_rebuilds'),
    ('pdb_node_triangle_count'),
    ('pdb_node_vulnerability'),
    ('pdb_nodes_total'),
    ('pdb_nodes_within_radius'),
    ('pdb_normalized_cut'),
    ('pdb_overlap_coefficient'),
    ('pdb_pagerank'),
    ('pdb_pagerank_init'),
    ('pdb_pagerank_personalized'),
    ('pdb_pagerank_stream'),
    ('pdb_pagerank_update'),
    ('pdb_pagerank_weighted'),
    ('pdb_pagerank_weighted_init'),
    ('pdb_pagerank_weighted_update'),
    ('pdb_pagerank_write'),
    ('pdb_paginate'),
    ('pdb_paginate_cursor'),
    ('pdb_partial_collapse_hits'),
    ('pdb_pattern_comp_native_hits'),
    ('pdb_payload_creator_guard'),
    ('pdb_pearson_similarity'),
    ('pdb_percentile'),
    ('pdb_personalized_pagerank'),
    ('pdb_personalized_pagerank_safe'),
    ('pdb_pgq_to_cypher'),
    ('pdb_pick_random_nodes'),
    ('pdb_plan_cache_status'),
    ('pdb_postgis_setup'),
    ('pdb_preferential_attachment'),
    ('pdb_preferential_attachment_pairs'),
    ('pdb_prewarm'),
    ('pdb_profile_memory'),
    ('pdb_projection_create'),
    ('pdb_projection_drop'),
    ('pdb_projection_edge_count_persistent'),
    ('pdb_projection_list'),
    ('pdb_projection_node_count_persistent'),
    ('pdb_projection_reclaim_orphaned_slots'),
    ('pdb_projection_runs_sorted'),
    ('pdb_promote_property'),
    ('pdb_property_size_audit'),
    ('pdb_property_size_check'),
    ('pdb_property_size_stats'),
    ('pdb_property_truncate'),
    ('pdb_props_drop_nulls'),
    ('pdb_purge_edge'),
    ('pdb_purge_node'),
    ('pdb_query_profile'),
    ('pdb_random_walk'),
    ('pdb_random_walk_batch'),
    ('pdb_random_walk_restart'),
    ('pdb_random_walk_restart_safe'),
    ('pdb_ranking_audit'),
    ('pdb_ranking_cleanup_dangling'),
    ('pdb_ranking_dangling_edges'),
    ('pdb_reciprocity'),
    ('pdb_redact_query'),
    ('pdb_redact_query_properties'),
    ('pdb_refresh_embeddings'),
    ('pdb_refresh_materialized_view'),
    ('pdb_refresh_union_view'),
    ('pdb_register_cypher_function'),
    ('pdb_reindex_async'),
    ('pdb_remove_node_from_graph'),
    ('pdb_remove_node_from_graph_id'),
    ('pdb_remove_property_index'),
    ('pdb_rerank'),
    ('pdb_reserved_key_check'),
    ('pdb_reservoir_sample_nodes'),
    ('pdb_reset_plan_cache'),
    ('pdb_resource_allocation'),
    ('pdb_resource_allocation_pairs'),
    ('pdb_restore_snapshot'),
    ('pdb_reverse_collapse_hits'),
    ('pdb_rich_club_coefficient'),
    ('pdb_rich_club_spectrum'),
    ('pdb_rls_policies_remain'),
    ('pdb_rls_reapply'),
    ('pdb_rls_record_unmet'),
    ('pdb_run_ttl_cleanup'),
    ('pdb_sample_edges'),
    ('pdb_sample_edges_fast'),
    ('pdb_sample_neighbors'),
    ('pdb_sample_neighbors_batch'),
    ('pdb_sample_nodes'),
    ('pdb_sample_nodes_fast'),
    ('pdb_sample_nodes_fraction'),
    ('pdb_scan_probe_hits'),
    ('pdb_scan_probes'),
    ('pdb_scan_token_in'),
    ('pdb_scan_token_out'),
    ('pdb_scc_members'),
    ('pdb_schema'),
    ('pdb_schema_assert'),
    ('pdb_schema_changes_preview'),
    ('pdb_schema_edge_properties'),
    ('pdb_schema_edge_types'),
    ('pdb_schema_edges'),
    ('pdb_schema_info'),
    ('pdb_schema_json'),
    ('pdb_schema_labels'),
    ('pdb_schema_node_properties'),
    ('pdb_schema_overview'),
    ('pdb_schema_property_types'),
    ('pdb_schema_report'),
    ('pdb_schema_summary'),
    ('pdb_scope_backfill'),
    ('pdb_scope_check'),
    ('pdb_scope_gc'),
    ('pdb_scope_gc_edge'),
    ('pdb_scope_gc_node'),
    ('pdb_scope_key_eq'),
    ('pdb_scope_key_eq_support'),
    ('pdb_scope_names'),
    ('pdb_scope_operations'),
    ('pdb_scope_truncate_guard'),
    ('pdb_scope_unset'),
    ('pdb_scope_unset_support'),
    ('pdb_search_highlighted'),
    ('pdb_search_scored'),
    ('pdb_semantic_auto_annotate'),
    ('pdb_semantic_context'),
    ('pdb_semantic_expand'),
    ('pdb_semantic_relationships'),
    ('pdb_semantic_search'),
    ('pdb_set_edge_ttl'),
    ('pdb_set_location'),
    ('pdb_set_node_ttl'),
    ('pdb_set_node_uuid'),
    ('pdb_shortest_csr_hits'),
    ('pdb_shortest_path_auto'),
    ('pdb_simrank'),
    ('pdb_simrank_pair'),
    ('pdb_skip_scan_analyze'),
    ('pdb_skip_scan_optimize'),
    ('pdb_slow_query_log'),
    ('pdb_small_world_metrics'),
    ('pdb_snapshot_graph_builds'),
    ('pdb_sort_nodes'),
    ('pdb_sp_landmarks_build'),
    ('pdb_sp_landmarks_query'),
    ('pdb_sp_landmarks_stats'),
    ('pdb_spatial_index_create'),
    ('pdb_spectral_gap'),
    ('pdb_statement_graph_id'),
    ('pdb_steiner_tree'),
    ('pdb_steiner_tree_cost'),
    ('pdb_store_edge_type_counts'),
    ('pdb_store_fresh_for_tallies'),
    ('pdb_store_hot_eprop_report'),
    ('pdb_store_hot_prop_report'),
    ('pdb_store_identity_stamp'),
    ('pdb_store_label_counts'),
    ('pdb_store_max_edge_id'),
    ('pdb_store_max_node_id'),
    ('pdb_store_node_index_online'),
    ('pdb_store_node_lookup'),
    ('pdb_store_publish_stats'),
    ('pdb_store_register_node_index'),
    ('pdb_store_triple_counts'),
    ('pdb_strongly_connected_components'),
    ('pdb_structural_holes'),
    ('pdb_structural_similarity'),
    ('pdb_subq_csr_probe_hits'),
    ('pdb_suggest_index'),
    ('pdb_suggest_indexes'),
    ('pdb_suggest_property_indexes'),
    ('pdb_table_scan_stats'),
    ('pdb_table_sizes'),
    ('pdb_table_to_nodes'),
    ('pdb_tail_edges'),
    ('pdb_tail_nodes'),
    ('pdb_tam_node_props_reads'),
    ('pdb_tam_node_scans'),
    ('pdb_tam_topology_scans'),
    ('pdb_tenant_refuse_statement'),
    ('pdb_tenant_refuse_tool'),
    ('pdb_top_nodes'),
    ('pdb_topn_nodes'),
    ('pdb_topological_sort'),
    ('pdb_topology_key_lookups'),
    ('pdb_trail_tid_fetches'),
    ('pdb_transitive_closure'),
    ('pdb_triangle_count'),
    ('pdb_triangle_count_typed'),
    ('pdb_triangle_count_write'),
    ('pdb_tsp_cost'),
    ('pdb_tsp_tour'),
    ('pdb_ttl_preview'),
    ('pdb_ttl_status'),
    ('pdb_type_validate'),
    ('pdb_update_node'),
    ('pdb_upsert_node'),
    ('pdb_validate_cypher'),
    ('pdb_validate_graph_schema'),
    ('pdb_value_map_decodes'),
    ('pdb_value_probe_evals'),
    ('pdb_varexpand_level_hits'),
    ('pdb_varexpand_trail_floor'),
    ('pdb_vector_ddl_alter_index'),
    ('pdb_vector_ddl_create_index'),
    ('pdb_vector_ddl_execute'),
    ('pdb_vector_index_info'),
    ('pdb_vector_search'),
    ('pdb_vector_search_cypher'),
    ('pdb_vector_search_scoped'),
    ('pdb_vector_similarity'),
    ('pdb_vector_similarity_cypher'),
    ('pdb_vector_similarity_masked'),
    ('pdb_vector_validate_all'),
    ('pdb_version'),
    ('pdb_vertex_cover'),
    ('pdb_vertex_cover_size'),
    ('pdb_view_auto_refresh'),
    ('pdb_view_refresh_concurrent'),
    ('pdb_view_track_edges_changes'),
    ('pdb_view_track_nodes_changes'),
    ('pdb_vrp_cost'),
    ('pdb_vrp_routes'),
    ('pdb_wcc_add_edge'),
    ('pdb_wcc_add_node'),
    ('pdb_wcc_init'),
    ('pdb_wcc_lookup'),
    ('pdb_wcc_write'),
    ('pdb_weighted_sample_neighbors'),
    ('pdb_weisfeiler_leman'),
    ('pdb_widest_path'),
    ('pdb_widest_path_width'),
    ('pdb_write_with_stats'),
    ('pdb_zone_maps');
-- END GRAPH FUNCTIONS
\set ECHO all

-- What this backend did, not what the graph holds: its counters, its
-- caches and its last build.  They differ from backend to backend, so no
-- pass compares them.
CREATE TABLE public.rr_backend_state (fn text PRIMARY KEY);
INSERT INTO public.rr_backend_state VALUES
    ('pdb_cypher_cache_stats()'), ('pdb_expand_cache_stats()'),
    ('pdb_graph_reader_stats()'), ('pdb_delta_index_builds()'), ('pdb_delta_index_extends()'),
    ('pdb_delta_read_stats()'),
    ('pdb_journal_dir_scans()'), ('pdb_store_publish_stats()'), ('pdb_tam_topology_scans()'),
    ('pdb_tam_node_scans()'), ('pdb_tam_node_props_reads()'), ('pdb_graph_store_build_phases()'),
    ('pdb_topology_key_lookups()'), ('pdb_neighbour_listings()');

-- The answers a privilege-less role gets that are no graph data.
CREATE TABLE public.rr_no_graph_data (fn text PRIMARY KEY, why text NOT NULL);
INSERT INTO public.rr_no_graph_data VALUES
    ('pdb_ann_status()', 'the vector index settings'),
    ('pdb_cypher_explain(text)', 'a parse of its argument'),
    ('pdb_cypher_lex(text)', 'a lex of its argument'),
    ('pdb_cypher_parse_check(text)', 'a parse of its argument'),
    ('pdb_cypher_parse(text)', 'a parse of its argument'),
    ('pdb_graphview_filter_neighbor_count(jsonb,bigint)', 'no view: -1'),
    ('pdb_graphview_filter_node_count(jsonb)', 'no view: -1'),
    ('pdb_membership_migrate()', 'the migration''s state: already migrated'),
    ('pdb_memory_budget_mb()', 'the memory setting'),
    ('pdb_redact_query(text)', 'a function of its argument'),
    ('pdb_scope_key_eq(jsonb,jsonb)', 'a function of its arguments'),
    ('pdb_scope_names(text,text)', 'a function of its arguments'),
    ('pdb_skip_scan_analyze()', 'index statistics the caller''s catalogue reads give'),
    ('pdb_skip_scan_optimize(jsonb)', 'nothing to do: as the caller, it drops only what the caller owns'),
    ('pdb_statement_graph_id()', 'the session''s graph setting'),
    ('_pdb_scope_graph(integer)', 'the session''s graph setting, or its argument'),
    ('pdb_vector_index_info()', 'the vector index settings'),
    ('pdb_version()', 'the version'),
    ('pdb_check_version()', 'the version of the library and of the catalog'),
    ('_pdb_float_jsonb(double precision)', 'a float written as JSON: a function of its argument'),
    ('_pdb_float_jsonb(real)', 'a float written as JSON: a function of its argument'),
    ('pdb_cypher_order_eq(jsonb,jsonb)', 'a comparison of its arguments'),
    ('pdb_cypher_order_ge(jsonb,jsonb)', 'a comparison of its arguments'),
    ('pdb_cypher_order_le(jsonb,jsonb)', 'a comparison of its arguments'),
    ('pdb_edge_creator_admits(bigint)', 'true with no user set: a policy''s answer, no data'),
    ('pdb_edge_creator_owns(bigint)', 'true with no user set: a policy''s answer, no data'),
    ('pdb_ensure_analyzed(integer)', 'whether statistics are fresh, which ANALYZE as the caller keeps'),
    ('pdb_graph_reader_test_null()', 'the empty reader'),
    ('pdb_graph_store_typed_runs()', 'whether the store has typed runs'),
    ('pdb_store_fresh_for_tallies()', 'whether the store is current'),
    ('pdb_graphview_projection_neighbor_count(text,bigint)', 'no projection the caller may use: -1'),
    ('pdb_graphview_projection_node_count(text)', 'no projection the caller may use: -1'),
    ('pdb_mem_project_triangle_count(text)', 'no projection the caller may use: -1'),
    ('pdb_cypher_cache_stats()', 'this backend''s plan cache: its counters and its capacity setting, and the database''s default-graph departure marker, withheld from a caller row security restricts'),
    ('pdb_expand_cache_stats()', 'this backend''s expand cache: its counters and its capacity setting'),
    ('_pdb_scope_nodes_hidden()', 'whether row security restricts the caller itself on pdb_nodes or a topology source'),
    ('_pdb_scope_ends_unenforced(regrole,boolean)', 'whether the ends probe is needed for the caller itself: its own row security and the relationship table''s policies as they apply to it, which pg_policies shows anyone');

-- The functions the sweep's arguments do not exercise as rr_all: an error
-- or no answer from made-up arguments, each with why.
-- The default modules' functions that answer a role without privilege.
INSERT INTO public.rr_no_graph_data VALUES
    ('pdb_cache_hit_ratio()', 'buffer statistics by table, which PostgreSQL shows every role'),
    ('pdb_cache_metrics()', 'the server''s buffer and background writer statistics'),
    ('pdb_check_index_coverage(text,text)', 'index advice for the names it is given'),
    ('pdb_csv_admin_import(text[],text[],text,jsonb)', 'refuses its arguments, in its answer'),
    ('pdb_datetime_index_audit(text,jsonb)', 'which indexes exist, from the catalog'),
    ('pdb_disk_metrics()', 'table and index sizes, which PostgreSQL gives every role'),
    ('pdb_drop_fuzzy_index(text,text)', 'says it dropped an index that never existed'),
    ('pdb_enable_audit(text,text)', 'refuses its arguments, in its answer'),
    ('pdb_geojson_point(double precision,double precision)', 'its arguments, as GeoJSON'),
    ('pdb_import_plan(bigint,bigint)', 'advice worked out from its arguments'),
    ('pdb_list_graph_indexes()', 'index definitions, from the catalog'),
    ('pdb_median(text,text,text)', 'refuses its arguments, in its answer'),
    ('pdb_percentile(text,text,double precision,text)', 'refuses its arguments, in its answer'),
    ('pdb_plan_cache_status()', 'this backend''s plan cache counters'),
    ('pdb_reset_plan_cache()', 'this backend''s plan cache counters'),
    ('pdb_schema_assert(jsonb)', 'a report of nothing asserted'),
    ('pdb_table_scan_stats()', 'scan statistics by table, which PostgreSQL shows every role'),
    ('pdb_table_sizes()', 'table sizes, which PostgreSQL gives every role'),
    ('pdb_validate_cypher(text)', 'a parse of its argument');

CREATE TABLE public.rr_unexercised (fn text PRIMARY KEY, why text NOT NULL);
\set ECHO none
-- BEGIN UNEXERCISED
-- The functions of the default modules, which are the extension's too.
-- A granted reader holds the graph and no privilege on the modules' own
-- tables, so many refuse; the others meet arguments that mean nothing.
INSERT INTO public.rr_unexercised VALUES
    ('pdb_register_cypher_function(text,text,integer,text)', 'refuses the made-up arguments (22023)'),
    ('_pdb_drop_declared_constraint(text,text)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('_pdb_hooks_attach()', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('_pdb_merge_upsert(text,text,jsonb,boolean)', 'refuses the made-up arguments (P0001)'),
    ('pdb_algorithm_capacity_report()', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_bulk_execute(text[])', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_bulk_execute_text(text,text)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_bulk_load_edges(jsonb)', 'refuses the made-up arguments (22023)'),
    ('pdb_bulk_load_nodes(jsonb,text)', 'refuses the made-up arguments (22023)'),
    ('pdb_check_algorithm_capacity(text,bigint)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_check_existence_violations(text,text)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_clear_node_ttl(bigint)', 'answers nothing for the made-up arguments'),
    ('pdb_constraint_violations()', 'answers nothing for the made-up arguments'),
    ('pdb_copy_edges_from(text,jsonb)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_copy_nodes_from(text,jsonb)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_create_edge_constraint(text,text,boolean)', 'refuses the made-up arguments (P0001)'),
    ('pdb_create_fulltext_index(text,text,text,text)', 'refuses the made-up arguments (0A000)'),
    ('pdb_create_fuzzy_index(text,text)', 'refuses the made-up arguments (0A000)'),
    ('pdb_create_node_constraint(text,text,text)', 'refuses the made-up arguments (0A000)'),
    ('pdb_create_property_graph_ddl(text)', 'refuses the made-up arguments (P0001)'),
    ('pdb_create_snapshot(text,jsonb)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_create_undirected_edge(text,bigint,bigint,jsonb)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_cypher_batch_with_stats(text[])', 'refuses the made-up arguments (42601)'),
    ('pdb_cypher_cursor_open(text,text,jsonb)', 'refuses the made-up arguments (22023)'),
    ('pdb_cypher_timed(text,double precision,integer)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_cypher_with_stats(text)', 'refuses the made-up arguments (42601)'),
    ('pdb_datetime_create_index(text,jsonb)', 'refuses the made-up arguments (0A000)'),
    ('pdb_delete_nodes_limited(text,jsonb,integer,boolean,text)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_disable_immutable_checks()', 'answers nothing for the made-up arguments'),
    ('pdb_drop_edge_constraint(text)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_drop_node_constraint(text)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_enable_change_notifications(text)', 'refuses the made-up arguments (P0001)'),
    ('pdb_enable_immutable_checks()', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_estimate_query_memory(text)', 'refuses the made-up arguments (22023)'),
    ('pdb_fast_insert_nodes(text,jsonb)', 'refuses the made-up arguments (22023)'),
    ('pdb_federated_import(text,text,text)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_find_duplicates(text,text,double precision)', 'answers nothing for the made-up arguments'),
    ('pdb_find_exact_duplicates(text,text[])', 'answers nothing for the made-up arguments'),
    ('pdb_fuzzy_search_edges(text,text,real,integer,text)', 'answers nothing for the made-up arguments'),
    ('pdb_fuzzy_search_nodes(text,text,real,integer,text)', 'answers nothing for the made-up arguments'),
    ('pdb_gds_demo(jsonb)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_generate_ba_graph(integer,integer,integer)', 'refuses the made-up arguments (P0001)'),
    ('pdb_generate_id(text)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_generate_watts_strogatz(integer,integer,double precision,text,text,integer)', 'refuses the made-up arguments (P0001)'),
    ('pdb_geojson_bbox(jsonb)', 'refuses the made-up arguments (22023)'),
    ('pdb_get_edge_ttl(bigint)', 'answers nothing for the made-up arguments'),
    ('pdb_get_node_ttl(bigint)', 'answers nothing for the made-up arguments'),
    ('pdb_gql_create_property_graph(text,text)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_gql_validate_graph(text,text)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_hybrid_search(text,real[],integer,integer)', 'answers nothing for the made-up arguments'),
    ('pdb_import_benchmark(integer,integer)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_import_edges_batch(jsonb,text,uuid)', 'refuses the made-up arguments (22023)'),
    ('pdb_import_edges_from_query(text,text,text,text)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_import_fast(jsonb,jsonb)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_import_graphml_nodes(text,text)', 'refuses the made-up arguments (2200M)'),
    ('pdb_import_nodes_batch(jsonb,text,uuid)', 'refuses the made-up arguments (22023)'),
    ('pdb_import_nodes_csv(text,text,integer,text,boolean)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_import_nodes_from_query(text,text,text)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_import_turbo(jsonb,jsonb)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_indexes_drop_secondary()', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_keyset_paginate(text,text,text,text,integer)', 'refuses the made-up arguments (42P01)'),
    ('pdb_kmeans(integer,integer,integer,text)', 'refuses the made-up arguments (P0001)'),
    ('pdb_large_graph_demo(jsonb)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_list_fuzzy_indexes()', 'answers nothing for the made-up arguments'),
    ('pdb_list_property_indexes()', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_list_ttl()', 'answers nothing for the made-up arguments'),
    ('pdb_load_csv_batch_plan(text,text,jsonb,integer,jsonb)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_load_csv_batched(text,text,jsonb,integer,jsonb)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_load_csv_from_url(text,jsonb)', 'refuses the made-up arguments (P0001)'),
    ('pdb_load_csv_from_zip(text,text,jsonb)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_mandatory_match_count(text,jsonb)', 'refuses the made-up arguments (P0001)'),
    ('pdb_mandatory_match_nodes(text,jsonb)', 'refuses the made-up arguments (P0001)'),
    ('pdb_merge_batch(jsonb)', 'refuses the made-up arguments (P0001)'),
    ('pdb_merge_nodes(bigint[],text)', 'refuses the made-up arguments (P0001)'),
    ('pdb_merge_upsert(text,text,jsonb)', 'refuses the made-up arguments (P0001)'),
    ('pdb_merge_upsert_changed(text,text,jsonb)', 'refuses the made-up arguments (P0001)'),
    ('pdb_multi_sort_nodes(text,jsonb,integer)', 'refuses the made-up arguments (22023)'),
    ('pdb_neighbors_undirected(bigint,text)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_node_patch(bigint,jsonb)', 'refuses the made-up arguments (22023)'),
    ('pdb_node_pop(bigint,text)', 'answers nothing for the made-up arguments'),
    ('pdb_nodes_within_radius(double precision,double precision,double precision,text)', 'answers nothing for the made-up arguments'),
    ('pdb_pagerank_weighted_init(double precision,integer,text)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_pagerank_weighted_update(bigint[],double precision,integer,text)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_paginate(text,integer,integer)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_paginate_cursor(text,text,text,integer,text)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_profile_memory(text)', 'refuses the made-up arguments (22023)'),
    ('pdb_property_size_audit(integer,numeric,integer)', 'answers nothing for the made-up arguments'),
    ('pdb_query_profile(text)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_ranking_dangling_edges(integer)', 'answers nothing for the made-up arguments'),
    ('pdb_redact_query_properties(text)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_remove_property_index(text)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_rerank(jsonb,text,text)', 'refuses the made-up arguments (22023)'),
    ('pdb_restore_snapshot(text)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_run_ttl_cleanup(boolean)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_sample_edges_fast(numeric)', 'a random sample, empty or not at this size'),
    ('pdb_sample_nodes_fast(numeric)', 'a random sample, empty or not at this size'),
    ('pdb_sample_nodes_fraction(double precision,text,text)', 'answers nothing for the made-up arguments'),
    ('pdb_schema_changes_preview(text,text,text,text)', 'refuses the made-up arguments (P0001)'),
    ('pdb_search_highlighted(text,text[],text,integer,text,text)', 'answers nothing for the made-up arguments'),
    ('pdb_search_scored(text,text[],text,integer)', 'answers nothing for the made-up arguments'),
    ('pdb_set_edge_ttl(bigint,integer)', 'answers nothing for the made-up arguments'),
    ('pdb_set_location(bigint,double precision,double precision)', 'answers nothing for the made-up arguments'),
    ('pdb_set_node_ttl(bigint,integer)', 'answers nothing for the made-up arguments'),
    ('pdb_slow_query_log(integer)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_sort_nodes(text,text,text,text,integer)', 'answers nothing for the made-up arguments'),
    ('pdb_suggest_index(text)', 'refuses the made-up arguments (22023)'),
    ('pdb_table_to_nodes(text,text,text,text[])', 'refuses the made-up arguments (42P01)'),
    ('pdb_topn_nodes(text,integer,text)', 'answers nothing for the made-up arguments'),
    ('pdb_ttl_preview(integer)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_ttl_status(text)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_type_validate(bigint,text)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_vector_ddl_alter_index(text,jsonb)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_vector_ddl_create_index(text,jsonb)', 'refuses the made-up arguments (P0001)'),
    ('pdb_vector_ddl_execute(text)', 'refuses the made-up arguments (P0001)'),
    ('pdb_vector_validate_all(jsonb)', 'a module function over tables a granted reader holds no privilege on, refused'),
    ('pdb_write_with_stats(text)', 'a module function over tables a granted reader holds no privilege on, refused');

INSERT INTO public.rr_unexercised VALUES
    ('_apoc_atomic_exec(jsonb,text,text,numeric,text,bigint,jsonb,text)', 'refuses the made-up arguments (P0001)'),
    ('_apoc_cypher_rows(text,jsonb)', 'made-up text is no query'),
    ('_pdb_trigger_forwarded(text)', 'answers only a trigger function the extension is handing a call to, and refuses every other caller'),
    ('_pdb_vchange_drop_all(integer)', 'drops a graph''s change-log triggers and returns nothing: an empty answer'),
    ('_pdb_vchange_drop_statements(integer,oid)', 'the made-up table has no change-log trigger: a null answer'),
    ('_pdb_mapped_anchor_held(integer,text,text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('_pdb_mapped_anchor_set(integer,text,text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('_pdb_mapped_anchor_spec(integer,text,text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('_pdb_mapped_build_if_behind()', 'an owner''s or operator''s call, refused to a granted reader'),
    ('_pdb_mapped_follow_node(integer,oid,text,text,text[])', 'an owner''s or operator''s call, refused to a granted reader'),
    ('_pdb_mapped_follow_renames()', 'an event trigger''s function, refused to a granted reader'),
    ('_pdb_mapped_forget_dropped()', 'an event trigger''s function, refused to a granted reader'),
    ('_pdb_mapped_graph_refresh_body(text)', 'a refresh body: runs only inside its graph owner''s switch, refused to a granted reader'),
    ('_pdb_mapped_graph_refresh_incremental_body(text)', 'a refresh body: runs only inside its graph owner''s switch, refused to a granted reader'),
    ('_pdb_mapped_mappings_forget(integer,integer[])', 'an owner''s or operator''s call, refused to a granted reader'),
    ('_pdb_mapped_note_pending()', 'sets a flag in the caller''s own backend: an empty answer'),
    ('_pdb_mapped_register_oid(text,text,text)', 'a registration step: the made-up names name no relation'),
    ('_pdb_mapped_reserve_edge_type(text,integer,text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('_pdb_mapped_source_arg(text,text,boolean)', 'refuses the made-up arguments (22023)'),
    ('_pdb_mapped_source_rel(integer,text,text)', 'resolves a mapping''s source: the made-up graph has no mapping, refused'),
    ('_pdb_mapped_sync_edges_body(text,text,text,text[],text,text,text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('_pdb_mapped_sync_edges_keyed(text,text,text,text[],text,text,text,text[])', 'an owner''s or operator''s call, refused to a granted reader'),
    ('_pdb_mapped_sync_edges_of(text,jsonb,boolean)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('_pdb_mapped_sync_join(integer,text[])', 'an owner''s or operator''s call, refused to a granted reader'),
    ('_pdb_mapped_sync_nodes_body(text,text,text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('_pdb_mapped_sync_nodes_keyed(text,text,text,text[])', 'an owner''s or operator''s call, refused to a granted reader'),
    ('_pdb_mapped_verify_body(text,boolean)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('_pdb_count_deltas_note(bigint)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('_pdb_count_fold_lock()', 'an owner''s or operator''s call, refused to a granted reader'),
    ('_pdb_drop_store_node_index(text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('_pdb_edge_type_counts_apply(smallint[],bigint[])', 'an owner''s or operator''s call, refused to a granted reader'),
    ('_pdb_edge_type_name(smallint)', 'nothing for made-up arguments: an empty answer'),
    ('_pdb_float_jsonb(double precision[])', 'nothing for made-up arguments: an empty answer'),
    ('_pdb_float_jsonb(real[])', 'nothing for made-up arguments: an empty answer'),
    ('_pdb_gds_projection_enter(regclass,regclass)', 'narrows the caller''s own reads to a projection it may read: an empty answer'),
    ('_pdb_gds_projection_leave()', 'refused with no restriction set: the sweep sets none for it'),
    ('_pdb_membership_remove(text,bigint,integer,boolean)', 'refuses the made-up arguments (22023)'),
    ('_pdb_rls_record_entries(text,text)', 'reads the policy and trigger catalogs for pdb_enable_rls, refused to a granted reader'),
    ('_pdb_rls_record_entries_valid(text[])', 'the row-security record''s CHECK, refused to a granted reader'),
    ('_pdb_rls_record_put(text,boolean,boolean,boolean,boolean,boolean,boolean,text,boolean)', 'writes the row-security record, refused to a granted reader'),
    ('_pdb_row_jsonb(record)', 'nothing for made-up arguments: an empty answer'),
    ('_pdb_scope_flip_register(bigint[])', 'an owner''s or operator''s call, refused to a granted reader'),
    ('_pdb_store_declare_node_index(text,text,text,text,text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('_pdb_store_resolve_index_kinds()', 'an owner''s or operator''s call, refused to a granted reader'),
    ('_pdb_store_note_index_declared()', 'an owner''s or operator''s call, refused to a granted reader'),
    ('_pdb_label_counts_stage(text[],bigint[])', 'an owner''s or operator''s call, refused to a granted reader'),
    ('_pdb_label_counts_stage_reset()', 'an owner''s or operator''s call, refused to a granted reader'),
    ('_pdb_rls_settle()', 'an owner''s or operator''s call, refused to a granted reader'),
    ('_pdb_rls_tenant_statistics(boolean)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('_pdb_scope_edge_text(text,text)', 'a test helper withheld from PUBLIC, refused to a granted reader'),
    ('_pdb_store_node_epoch_touch()', 'an owner''s or operator''s call, refused to a granted reader'),
    ('_pdb_triple_counts_apply(text[],text[],text[],bigint[])', 'an owner''s or operator''s call, refused to a granted reader'),
    ('_pdb_vchange_source(integer,text,text,oid)', 'a change-log trigger''s check, withheld from PUBLIC: refused to a granted reader'),
    ('apoc__crm_relabel_nodes(bigint[],text[],text)', 'refuses the made-up arguments (P0001)'),
    ('apoc__crm_setprop_nodes(jsonb,text,jsonb)', 'refuses the made-up arguments (P0001)'),
    ('apoc__crm_setprop_rels(jsonb,text,jsonb)', 'refuses the made-up arguments (P0001)'),
    ('apoc__crm_update_nodes(bigint[],jsonb)', 'refuses the made-up arguments (P0001)'),
    ('apoc__mg_search(jsonb,text,jsonb)', 'nothing for made-up arguments: an empty answer'),
    ('apoc_atomic_add(jsonb,text,numeric,bigint)', 'refuses the made-up arguments (P0001)'),
    ('apoc_atomic_concat(jsonb,text,text,bigint)', 'refuses the made-up arguments (P0001)'),
    ('apoc_atomic_insert(jsonb,text,bigint,boolean,bigint)', 'refuses the made-up arguments (P0001)'),
    ('apoc_atomic_insert(jsonb,text,bigint,jsonb,bigint)', 'refuses the made-up arguments (P0001)'),
    ('apoc_atomic_insert(jsonb,text,bigint,numeric,bigint)', 'refuses the made-up arguments (P0001)'),
    ('apoc_atomic_insert(jsonb,text,bigint,text,bigint)', 'refuses the made-up arguments (P0001)'),
    ('apoc_atomic_remove(jsonb,text,bigint,bigint)', 'refuses the made-up arguments (P0001)'),
    ('apoc_atomic_subtract(jsonb,text,numeric,bigint)', 'refuses the made-up arguments (P0001)'),
    ('apoc_atomic_update(jsonb,text,text,bigint)', 'refuses the made-up arguments (P0001)'),
    ('apoc_case(jsonb,text,jsonb)', 'refuses the made-up arguments (P0001)'),
    ('apoc_coll_runningtotal(jsonb)', 'nothing for made-up arguments: an empty answer'),
    ('apoc_create_addlabels(bigint,jsonb)', 'refuses the made-up arguments (P0001)'),
    ('apoc_create_addlabels(text,jsonb)', 'refuses the made-up arguments (P0001)'),
    ('apoc_create_node(jsonb,jsonb)', 'refuses the made-up arguments (P0001)'),
    ('apoc_create_nodes(jsonb,jsonb)', 'refuses the made-up arguments (P0001)'),
    ('apoc_create_relationship(jsonb,text,jsonb,jsonb)', 'refuses the made-up arguments (P0001)'),
    ('apoc_create_removelabels(bigint,jsonb)', 'refuses the made-up arguments (P0001)'),
    ('apoc_create_removelabels(text,jsonb)', 'refuses the made-up arguments (P0001)'),
    ('apoc_create_removeproperties(bigint,jsonb)', 'refuses the made-up arguments (P0001)'),
    ('apoc_create_removeproperties(text,jsonb)', 'refuses the made-up arguments (P0001)'),
    ('apoc_create_removerelproperties(bigint,jsonb)', 'refuses the made-up arguments (P0001)'),
    ('apoc_create_removerelproperties(text,jsonb)', 'refuses the made-up arguments (P0001)'),
    ('apoc_create_setlabels(bigint,jsonb)', 'refuses the made-up arguments (P0001)'),
    ('apoc_create_setlabels(text,jsonb)', 'refuses the made-up arguments (P0001)'),
    ('apoc_create_setproperties(bigint,jsonb,jsonb)', 'refuses the made-up arguments (P0001)'),
    ('apoc_create_setproperties(text,jsonb,jsonb)', 'refuses the made-up arguments (P0001)'),
    ('apoc_create_setproperty(text,text,boolean)', 'refuses the made-up arguments (P0001)'),
    ('apoc_create_setproperty(text,text,numeric)', 'refuses the made-up arguments (P0001)'),
    ('apoc_create_setproperty(text,text,text)', 'refuses the made-up arguments (P0001)'),
    ('apoc_create_setrelproperties(bigint,jsonb,jsonb)', 'refuses the made-up arguments (P0001)'),
    ('apoc_create_setrelproperties(text,jsonb,jsonb)', 'refuses the made-up arguments (P0001)'),
    ('apoc_create_setrelproperty(text,text,boolean)', 'refuses the made-up arguments (P0001)'),
    ('apoc_create_setrelproperty(text,text,numeric)', 'refuses the made-up arguments (P0001)'),
    ('apoc_create_setrelproperty(text,text,text)', 'refuses the made-up arguments (P0001)'),
    ('apoc_cypher_doit(text,jsonb)', 'made-up text is no query'),
    ('apoc_cypher_run(text,jsonb)', 'made-up text is no query'),
    ('apoc_cypher_runfirstcolumnmany(text,jsonb)', 'made-up text is no query'),
    ('apoc_cypher_runfirstcolumnsingle(text,jsonb)', 'made-up text is no query'),
    ('apoc_cypher_runmany(text,jsonb,jsonb)', 'nothing for made-up arguments: an empty answer'),
    ('apoc_cypher_runmanyreadonly(text,jsonb,jsonb)', 'nothing for made-up arguments: an empty answer'),
    ('apoc_cypher_runschema(text,jsonb)', 'made-up text is no query'),
    ('apoc_cypher_runwrite(text,jsonb)', 'made-up text is no query'),
    ('apoc_do_case(jsonb,text,jsonb)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('apoc_do_when(boolean,text,text,jsonb)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('apoc_map_fromlists(jsonb,jsonb)', 'refuses the made-up arguments (XX000)'),
    ('apoc_map_frompairs(jsonb)', 'refuses the made-up arguments (XX000)'),
    ('apoc_merge_node(jsonb,jsonb,jsonb,jsonb)', 'refuses the made-up arguments (P0001)'),
    ('apoc_merge_node_eager(jsonb,jsonb,jsonb,jsonb)', 'refuses the made-up arguments (P0001)'),
    ('apoc_merge_relationship(jsonb,text,jsonb,jsonb,jsonb,jsonb)', 'refuses the made-up arguments (P0001)'),
    ('apoc_merge_relationship_eager(jsonb,text,jsonb,jsonb,jsonb,jsonb)', 'refuses the made-up arguments (P0001)'),
    ('apoc_neighbors_athop(jsonb,text,bigint)', 'nothing for made-up arguments: an empty answer'),
    ('apoc_neighbors_byhop(jsonb,text,bigint)', 'nothing for made-up arguments: an empty answer'),
    ('apoc_neighbors_tohop(jsonb,text,bigint)', 'nothing for made-up arguments: an empty answer'),
    ('apoc_nodes_get(jsonb)', 'nothing for made-up arguments: an empty answer'),
    ('apoc_nodes_link(jsonb,text,jsonb)', 'nothing for made-up arguments: an empty answer'),
    ('apoc_periodic_commit(text,jsonb)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('apoc_periodic_iterate(text,text,jsonb)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('apoc_refactor_categorize(text,text,boolean,text,text,jsonb,bigint)', 'nothing for made-up arguments: an empty answer'),
    ('apoc_refactor_clonenodes(jsonb,boolean,jsonb)', 'nothing for made-up arguments: an empty answer'),
    ('apoc_refactor_collapsenode(jsonb,text)', 'nothing for made-up arguments: an empty answer'),
    ('apoc_refactor_deleteandreconnect(jsonb,jsonb,jsonb)', 'refuses the made-up arguments (P0001)'),
    ('apoc_refactor_extractnode(jsonb,jsonb,text,text)', 'nothing for made-up arguments: an empty answer'),
    ('apoc_refactor_from(jsonb,jsonb)', 'nothing for made-up arguments: an empty answer'),
    ('apoc_refactor_invert(jsonb)', 'nothing for made-up arguments: an empty answer'),
    ('apoc_refactor_mergenodes(jsonb,jsonb)', 'nothing for made-up arguments: an empty answer'),
    ('apoc_refactor_mergerelationships(jsonb,jsonb)', 'nothing for made-up arguments: an empty answer'),
    ('apoc_refactor_normalizeasboolean(jsonb,text,jsonb,jsonb)', 'nothing for made-up arguments: an empty answer'),
    ('apoc_refactor_settype(jsonb,text)', 'nothing for made-up arguments: an empty answer'),
    ('apoc_refactor_to(jsonb,jsonb)', 'nothing for made-up arguments: an empty answer'),
    ('apoc_search_node(jsonb,text,text)', 'nothing for made-up arguments: an empty answer'),
    ('apoc_search_nodeall(jsonb,text,text)', 'nothing for made-up arguments: an empty answer'),
    ('apoc_search_nodeallreduced(jsonb,text,boolean)', 'nothing for made-up arguments: an empty answer'),
    ('apoc_search_nodeallreduced(jsonb,text,jsonb)', 'nothing for made-up arguments: an empty answer'),
    ('apoc_search_nodeallreduced(jsonb,text,numeric)', 'nothing for made-up arguments: an empty answer'),
    ('apoc_search_nodeallreduced(jsonb,text,text)', 'nothing for made-up arguments: an empty answer'),
    ('apoc_search_nodereduced(jsonb,text,text)', 'nothing for made-up arguments: an empty answer'),
    ('pdb_mapped_graph_add_join_table(text,text,text[],text,text[],text,text,boolean)', 'refuses the made-up arguments (22023)'),
    ('pdb_mapped_graph_add_relation(text,text,text,text,text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_mapped_graph_add_relation(text,text,text[],text,text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_mapped_graph_auto_register(text,text[])', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_mapped_graph_auto_register_incremental(text,text[])', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_mapped_graph_create(text,text,text,text,text[])', 'refuses the made-up arguments (P0001)'),
    ('pdb_mapped_graph_create(text,text,text[],text,text[])', 'refuses the made-up arguments (P0001)'),
    ('pdb_mapped_graph_create_topology(text,text,text[],text,text[])', 'refuses the made-up arguments (22023)'),
    ('pdb_mapped_graph_drop(text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_mapped_graph_install_triggers(text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_mapped_graph_list()', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_mapped_graph_refresh(text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_mapped_graph_refresh_incremental(text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_mapped_graph_sync_edges(text,text,text,text,text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_mapped_graph_sync_edges(text,text,text,text[],text,text,text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_mapped_graph_sync_nodes(text,text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_mapped_graph_sync_nodes(text,text,text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_mapped_graph_verify(text,boolean,boolean)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_mapped_refresh_pending()', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_mapped_source_bind(text,text)', 'refuses the made-up arguments (22023)'),
    ('pdb_mapped_source_release(text,text)', 'refuses the made-up arguments (22023)'),
    ('pdb_mapped_source_unregister(text,text)', 'refuses the made-up arguments (22023)'),
    ('pdb_add_node_to_graph(bigint,text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_add_node_to_graph_id(bigint,integer)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_ann_search(real[],integer,text,jsonb)', 'nothing for made-up arguments: an empty answer'),
    ('pdb_ann_search_cypher(jsonb,integer,text,jsonb)', 'refuses the made-up arguments (22023)'),
    ('pdb_ann_search_masked(real[],integer,integer[],text)', 'nothing for made-up arguments: an empty answer'),
    ('pdb_assert_no_reserved_keys(jsonb)', 'nothing for made-up arguments: an empty answer'),
    ('pdb_auto_embed_setup(text,integer)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_auto_embed_teardown()', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_bipartite_matching()', 'refuses the made-up arguments (22023)'),
    ('pdb_bipartite_matching_size()', 'refuses the made-up arguments (22023)'),
    ('pdb_bipartite_sets(bigint[])', 'refuses the made-up arguments (22000)'),
    ('pdb_check_operation_allowed(text)', 'refuses the made-up arguments (22023)'),
    ('pdb_cleanup_temp_graphs()', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_cosine_similarity(real[],real[])', 'nothing for made-up arguments: an empty answer'),
    ('pdb_count_store_compact()', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_count_store_rebuild()', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_create_edge(bigint,bigint,text,jsonb)', 'nothing for made-up arguments: an empty answer'),
    ('pdb_create_graph(text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_create_label_index(text)', 'not supported on this build'),
    ('pdb_create_materialized_view(text,text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_create_node(bigint,text,jsonb)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_create_node_in_graph(bigint,text,jsonb,text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_create_property_index(text,text)', 'ambiguous for made-up arguments'),
    ('pdb_create_property_index(text,text,text,jsonb)', 'ambiguous for made-up arguments'),
    ('pdb_create_property_index_async(text,text,text,jsonb)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_create_temp_graph(text)', 'refuses the made-up arguments (P0001)'),
    ('pdb_create_union_view(text,text[])', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_create_vector_index(text,text,text,text,jsonb)', 'refuses the made-up arguments (22004)'),
    ('pdb_create_vector_index(text,text[],jsonb,integer,text,text)', 'refuses the made-up arguments (P0001)'),
    ('pdb_csr_degree(bigint[],text,integer)', 'refuses the made-up arguments (22023)'),
    ('pdb_csr_expand(bigint[],text,integer,text)', 'refuses the made-up arguments (22023)'),
    ('pdb_csr_topk(bigint[],text,integer,text,integer,boolean,bigint)', 'refuses the made-up arguments (22023)'),
    ('pdb_cypher(text,jsonb)', 'made-up text is no query'),
    ('pdb_cypher_bolt(text,jsonb)', 'made-up text is no query'),
    ('pdb_cypher_bolt_packed(text,bytea)', 'made-up text is no query'),
    ('pdb_cypher_cache_clear()', 'nothing for made-up arguments: an empty answer'),
    ('pdb_cypher_labels(text)', 'made-up text is no query'),
    ('pdb_cypher_profile(text,jsonb)', 'made-up text is no query'),
    ('pdb_cypher_require(text,text)', 'made-up text is no query'),
    ('pdb_cypher_template_stats()', 'nothing for made-up arguments: an empty answer'),
    ('pdb_default_graph_rederive()', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_degree_write(text,text,text)', 'refuses the made-up arguments (XX000)'),
    ('pdb_demote_property(text,text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_dijkstra_turn_cost(bigint,bigint,text,text)', 'names a function the arguments make up'),
    ('pdb_disable_rls()', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_disable_user_isolation()', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_drop_graph(text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_drop_graph(text,boolean)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_drop_materialized_view(text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_drop_property_index(text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_drop_property_index(text,text)', 'refuses the made-up arguments (P0001)'),
    ('pdb_drop_temp_graph(text)', 'refuses the made-up arguments (P0001)'),
    ('pdb_edge_graphs_of(bigint)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_edge_jsonb_check(bigint)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_edge_props_delete(bigint)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_edge_props_weight(bigint)', 'nothing for made-up arguments: an empty answer'),
    ('pdb_edge_props_write(bigint,jsonb,real)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_embedding_status()', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_enable_rls(boolean,boolean,boolean,boolean,boolean,boolean,text,boolean)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_enable_user_isolation(boolean)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_enforce_schema(integer,boolean)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_expand_cache_clear()', 'nothing for made-up arguments: an empty answer'),
    ('pdb_fulltext_create_index(text,text,text[])', 'refuses the made-up arguments (P0001)'),
    ('pdb_fulltext_list_indexes()', 'nothing for made-up arguments: an empty answer'),
    ('pdb_fulltext_search_edges(text,text,text,integer)', 'nothing for made-up arguments: an empty answer'),
    ('pdb_fulltext_search_edges(text[],text,text)', 'nothing for made-up arguments: an empty answer'),
    ('pdb_fulltext_search_nodes(text,text,text,integer)', 'nothing for made-up arguments: an empty answer'),
    ('pdb_fulltext_search_nodes(text[],text,text)', 'nothing for made-up arguments: an empty answer'),
    ('pdb_gai_stats_reset()', 'nothing for made-up arguments: an empty answer'),
    ('pdb_gds_fastrp(text,jsonb)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_gds_graph_project(text,jsonb,jsonb,jsonb)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_gds_link_prediction(text,jsonb)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_gds_node_classification(text,jsonb)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_gds_run(text,text,text,jsonb)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_grant_tenant_access(text)', 'names an object the arguments make up'),
    ('pdb_graph_am_handler(internal)', 'an access method handler, not a callable function'),
    ('pdb_graph_bulk_load(text,text,text,text,boolean)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_graph_idx_handler(internal)', 'an access method handler, not a callable function'),
    ('pdb_graph_members(text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_graph_project(text,jsonb)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_graph_store_build()', 'an owner''s or operator''s call, refused to a granted reader'),  -- bare-build: the call is text another statement runs
    ('pdb_graph_store_build_phases()', 'nothing for made-up arguments: an empty answer'),
    ('pdb_graph_store_delta_add(bigint,bigint,text,bigint,smallint,integer,boolean)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_graph_store_delta_remove(bigint,bigint,text,bigint,smallint,integer,boolean)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_graph_store_minor_fold()', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_graph_store_neighbor_tids(bigint)', 'needs a state the fixture lacks'),
    ('pdb_graph_store_note_edge_update()', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_graph_store_pool_info()', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_graph_store_rebuild()', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_graph_store_segment_plant(bigint,bigint,smallint,bigint,integer)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_graph_store_record_selftest()', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_graph_store_segment_selftest(integer)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_graph_store_stage_capacity_selftest(bigint,bigint)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_graph_table(text,text,text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_label_counts_staged()', 'nothing for made-up arguments: an empty answer'),
    ('pdb_label_nodes(text)', 'nothing for made-up arguments: an empty answer'),
    ('pdb_leiden_communities(text,real,real,integer)', 'refuses the made-up arguments (XX000)'),
    ('pdb_leiden_init(real,real,integer)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_leiden_update(bigint[],real,real,integer)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_leiden_write(text,text,real,real,integer)', 'refuses the made-up arguments (XX000)'),
    ('pdb_list_graphs()', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_list_schema_constraints(integer,text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_list_temp_graphs()', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_list_vector_indexes()', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_mem_project_drop(text)', 'refuses the made-up arguments (XX000)'),
    ('pdb_mem_project_list()', 'nothing for made-up arguments: an empty answer'),
    ('pdb_mem_project_pagerank(text,double precision,integer,double precision)', 'refuses the made-up arguments (XX000)'),
    ('pdb_mem_project_stats(text)', 'refuses the made-up arguments (XX000)'),
    ('pdb_mem_project_wcc(text)', 'refuses the made-up arguments (XX000)'),
    ('pdb_memory_cleanup()', 'nothing for made-up arguments: an empty answer'),
    ('pdb_neo4j_import(jsonb,jsonb)', 'refuses the made-up arguments (P0001)'),
    ('pdb_node_fulltext_rebuild()', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_node_graphs_of(bigint)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_node_is_in_graph(bigint,text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_node_jsonb_check(bigint)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_node_key(bigint,text)', 'nothing for made-up arguments: an empty answer'),
    ('pdb_node_key_scan(bigint,text,pdb_scan_token)', 'nothing for made-up arguments: an empty answer'),
    ('pdb_node_key_scan_text(bigint,text,pdb_scan_token)', 'nothing for made-up arguments: an empty answer'),
    ('pdb_node_key_scan_eq(bigint,text,pdb_scan_token,jsonb)', 'nothing for made-up arguments: an empty answer'),
    ('pdb_node_key_scan_eq_setting(bigint,text,pdb_scan_token,text)', 'nothing for made-up arguments: an empty answer'),
    ('pdb_node_key_text(bigint,text)', 'nothing for made-up arguments: an empty answer'),
    ('pdb_node_props_delete(bigint)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_node_props_write(bigint,jsonb)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_pagerank_init(double precision,integer)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_pagerank_update(bigint[],double precision,integer)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_pagerank_write(text,text,double precision,integer,double precision)', 'refuses the made-up arguments (XX000)'),
    ('pdb_pearson_similarity(real[],real[])', 'nothing for made-up arguments: an empty answer'),
    ('pdb_pgq_to_cypher(text,text)', 'made-up text is no query'),
    ('pdb_postgis_setup(integer)', 'not supported on this build'),
    ('pdb_projection_list()', 'nothing for made-up arguments: an empty answer'),
    ('pdb_projection_reclaim_orphaned_slots()', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_projection_runs_sorted(text)', 'nothing for made-up arguments: an empty answer'),
    ('pdb_promote_property(text,text,text)', 'not supported on this build'),
    ('pdb_refresh_embeddings(text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_refresh_materialized_view(text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_refresh_union_view(text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_remove_node_from_graph(bigint,text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_rls_reapply()', 'a superuser''s call, refused to a granted reader'),
    ('pdb_rls_record_unmet()', 'reads the row-security record, refused to a granted reader'),
    ('pdb_reindex_async(text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_reserved_key_check()', 'nothing for made-up arguments: an empty answer'),
    ('pdb_rls_policies_remain(regclass)', 'nothing for made-up arguments: an empty answer'),
    ('pdb_safe_cast_bigint(text)', 'made-up text is no number: NULL, an empty answer'),
    ('pdb_scan_token_in(cstring)', 'nothing for made-up arguments: an empty answer'),
    ('pdb_scan_token_out(pdb_scan_token)', 'nothing for made-up arguments: an empty answer'),
    ('pdb_schema_report(integer)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_scope_backfill()', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_scope_check()', 'nothing for made-up arguments: an empty answer'),
    ('pdb_scope_gc_edge(bigint)', 'refuses a row no delete of the transaction took out of a graph (55000)'),
    ('pdb_scope_gc_node(bigint)', 'refuses a row no delete of the transaction took out of a graph (55000)'),
    ('pdb_scope_operations(text,text)', 'refuses the made-up arguments (22023)'),
    ('pdb_semantic_auto_annotate()', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_semantic_context(boolean,boolean,integer)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_semantic_expand(real[],bigint,integer,double precision,integer)', 'nothing for made-up arguments: an empty answer'),
    ('pdb_semantic_search(text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_sp_landmarks_build(integer)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_sp_landmarks_stats()', 'names a relation the arguments make up'),
    ('pdb_spatial_index_create(text)', 'not supported on this build'),
    ('pdb_steiner_tree(bigint[])', 'refuses the made-up arguments (22023)'),
    ('pdb_steiner_tree_cost(bigint[])', 'refuses the made-up arguments (22023)'),
    ('pdb_store_hot_eprop_report()', 'nothing for made-up arguments: an empty answer'),
    ('pdb_store_hot_prop_report()', 'nothing for made-up arguments: an empty answer'),
    ('pdb_store_identity_stamp(boolean)', 'the install script''s call, withheld from PUBLIC, refused to a granted reader'),
    ('pdb_store_node_lookup(text,text,bigint,bigint)', 'needs a state the fixture lacks'),
    ('pdb_store_node_lookup(text,text,text)', 'needs a state the fixture lacks'),
    ('pdb_store_register_node_index(text,text,text)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_suggest_property_indexes()', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_tenant_refuse_tool(text)', 'nothing for made-up arguments: an empty answer'),
    ('pdb_topological_sort(bigint[])', 'refuses the made-up arguments (22000)'),
    ('pdb_triangle_count_write(text,text)', 'refuses the made-up arguments (XX000)'),
    ('pdb_tsp_cost()', 'nothing for made-up arguments: an empty answer'),
    ('pdb_tsp_tour(bigint)', 'nothing for made-up arguments: an empty answer'),
    ('pdb_update_node(bigint,text,jsonb)', 'nothing for made-up arguments: an empty answer'),
    ('pdb_validate_graph_schema(integer)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_vector_search(real[],integer,text)', 'nothing for made-up arguments: an empty answer'),
    ('pdb_vector_search(text,text,text,integer,text)', 'refuses the made-up arguments (22004)'),
    ('pdb_vector_search_cypher(jsonb,integer,text)', 'refuses the made-up arguments (22023)'),
    ('pdb_vector_search_scoped(real[],integer,text[],jsonb,text)', 'nothing for made-up arguments: an empty answer'),
    ('pdb_vector_similarity(real[],real[],text)', 'nothing for made-up arguments: an empty answer'),
    ('pdb_vector_similarity_cypher(jsonb,jsonb,text)', 'refuses the made-up arguments (22023)'),
    ('pdb_vector_similarity_masked(real[],real[],integer[],text)', 'nothing for made-up arguments: an empty answer'),
    ('pdb_view_auto_refresh(text,jsonb)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_view_refresh_concurrent(text,jsonb)', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_wcc_add_edge(bigint,bigint)', 'names a relation the arguments make up'),
    ('pdb_wcc_add_node(bigint)', 'names a relation the arguments make up'),
    ('pdb_wcc_init()', 'an owner''s or operator''s call, refused to a granted reader'),
    ('pdb_wcc_lookup(bigint)', 'names a relation the arguments make up'),
    ('pdb_wcc_write(text,text)', 'refuses the made-up arguments (XX000)');
-- END UNEXERCISED
\set ECHO all
CREATE TABLE public.rr_answers (fn text, pass text, answer text);
GRANT SELECT ON public.rr_graph_functions, public.rr_no_graph_data, public.rr_backend_state,
    public.rr_unexercised TO rr_reader, rr_all, rr_few, rr_none;
GRANT INSERT, SELECT ON public.rr_answers TO rr_reader, rr_all, rr_few, rr_none;

-- One pass: every listed function the pass takes, called once in byte
-- order, its answer (a refusal or an error by SQLSTATE) recorded, its
-- effects rolled back.
CREATE FUNCTION public.rr_sweep(p_pass text, p_readers_only boolean) RETURNS void
LANGUAGE plpgsql AS $sweep$
DECLARE
    p       record;
    args    text;
    call    text;
    res     text;
    i       int;
    t       oid;
    lit     text;
    st      text;
BEGIN
    -- A named projection is a file, which the rollback below leaves: each
    -- pass starts without the role's own, and builds it (pdb_mem_project
    -- sorts before its readers) before they read it.
    PERFORM pdb_projection_drop('RRE');
    FOR p IN
        SELECT pr.oid, pr.proname, pr.pronargs, pr.pronargdefaults, pr.proargtypes,
               pr.proretset, pr.prorettype, pr.proallargtypes
          FROM pg_proc pr JOIN pg_namespace n ON n.oid = pr.pronamespace
         WHERE n.nspname = 'plexaridb' AND pr.prokind = 'f'
           AND pr.prorettype NOT IN ('trigger'::regtype, 'internal'::regtype)
           AND pr.proname IN (SELECT name FROM public.rr_graph_functions)
           AND NOT (p_readers_only AND pr.proname ~
               '(create|delete|drop|write|set_|update|insert|merge|import|load|build|refresh|register|grant|revoke|enable|disable|reset|cleanup|truncate|generate|add_|remove|attach|detach|rename|migrate|sync|compact|fold|optimize|prewarm|analyze|lock|plant|stage|demo)')
         ORDER BY pr.oid::regprocedure::text COLLATE "C"
    LOOP
        args := '';
        FOR i IN 0 .. p.pronargs - p.pronargdefaults - 1 LOOP
            t := p.proargtypes[i];
            lit := CASE t
                WHEN 'int2'::regtype THEN (i + 1) || '::int2'
                WHEN 'int4'::regtype THEN (i + 1)::text
                WHEN 'int8'::regtype THEN (i + 1) || '::bigint'
                WHEN 'float8'::regtype THEN '0.85::float8'
                WHEN 'float4'::regtype THEN '0.5::float4'
                WHEN 'numeric'::regtype THEN '1::numeric'
                WHEN 'text'::regtype THEN quote_literal('RRE')
                WHEN 'bool'::regtype THEN 'true'
                WHEN 'jsonb'::regtype THEN quote_literal('{}') || '::jsonb'
                WHEN 'int4[]'::regtype THEN quote_literal('{1,2,3,4}') || '::int4[]'
                WHEN 'int8[]'::regtype THEN quote_literal('{1,2,3,4}') || '::int8[]'
                WHEN 'text[]'::regtype THEN quote_literal('{RR}') || '::text[]'
                ELSE 'NULL::' || format_type(t, NULL) END;
            args := args || CASE WHEN i > 0 THEN ', ' ELSE '' END || lit;
        END LOOP;
        IF p.proretset AND p.prorettype = 'record'::regtype AND p.proallargtypes IS NULL THEN
            CONTINUE;           -- a record set with no columns of its own
        END IF;
        IF p.proretset THEN
            call := format('SELECT md5(coalesce(string_agg(s::text, %L ORDER BY s::text), %L)) || %L || coalesce(string_agg(s::text, %L ORDER BY s::text), %L) FROM %I(%s) s',
                           '|', '', ' ', '|', '', p.proname, args);
        ELSE
            call := format('SELECT md5(coalesce((%I(%s))::text, %L)) || %L || coalesce((%I(%s))::text, %L)',
                           p.proname, args, '', ' ', p.proname, args, '');
        END IF;
        BEGIN
            BEGIN
                EXECUTE call INTO res;
                st := NULL;
            EXCEPTION WHEN OTHERS THEN
                GET STACKED DIAGNOSTICS st = RETURNED_SQLSTATE;
                res := NULL;
            END;
            -- roll the call's effects back, keeping what it answered
            RAISE EXCEPTION USING ERRCODE = 'P0RR1', MESSAGE = coalesce(st, '') || chr(1) || coalesce(res, '');
        EXCEPTION WHEN SQLSTATE 'P0RR1' THEN
            GET STACKED DIAGNOSTICS res = MESSAGE_TEXT;
            st := nullif(split_part(res, chr(1), 1), '');
            res := substr(res, strpos(res, chr(1)) + 1);
        END;
        INSERT INTO public.rr_answers VALUES (p.oid::regprocedure::text, p_pass,
            CASE WHEN st = '42501' THEN 'refused'
                 WHEN st IS NOT NULL THEN 'error ' || st
                 ELSE res END);
    END LOOP;
END $sweep$;
GRANT EXECUTE ON FUNCTION public.rr_sweep(text, boolean) TO rr_reader, rr_all, rr_few, rr_none;
SET statement_timeout = '120s';
SET client_min_messages = error;

-- ----------------------------------------------------------------------------
-- 1. The role switch
-- ----------------------------------------------------------------------------
SET ROLE rr_all;
SELECT public.rr_sweep('all', true);
RESET ROLE;
SET ROLE rr_few;
SELECT public.rr_sweep('few after all', true);
RESET ROLE;
\c
SET search_path = plexaridb, public;
SET statement_timeout = '120s';
SET client_min_messages = error;
SET ROLE rr_few;
SELECT public.rr_sweep('few fresh', true);
SELECT public.rr_sweep('few fresh again', true);
RESET ROLE;

SELECT count(DISTINCT fn) > 100 AS many_readers_swept
  FROM public.rr_answers WHERE pass = 'few fresh';
-- the readers whose answers differ between rr_all and rr_few: the hidden
-- edge and node reached them (the comparison below is not empty-handed)
SELECT count(*) > 10 AS readers_answer_the_role
  FROM public.rr_answers a JOIN public.rr_answers f USING (fn)
 WHERE a.pass = 'all' AND f.pass = 'few fresh' AND a.answer IS DISTINCT FROM f.answer;
-- no answer rr_few gets, a randomised algorithm's included, names the node
-- it may not see
SELECT fn AS named_a_hidden_node, pass
  FROM public.rr_answers
 WHERE pass LIKE 'few%' AND answer ~ '\m777\M'
 ORDER BY 1, 2;
-- every deterministic reader answers rr_few after rr_all as it answers a
-- fresh rr_few; the randomised algorithms (by name) cannot be compared,
-- nor the readers that report the time they took, and backend state
-- differs from backend to backend
SELECT s.fn AS answered_another_role
  FROM public.rr_answers s
  JOIN public.rr_answers f1 ON f1.fn = s.fn AND f1.pass = 'few fresh'
  JOIN public.rr_answers f2 ON f2.fn = s.fn AND f2.pass = 'few fresh again'
 WHERE s.pass = 'few after all'
   AND s.fn NOT IN (SELECT fn FROM public.rr_backend_state)
   AND s.fn !~ '(random|sample|approx|walk|node2vec|embedding|label_propagation|louvain|leiden|shuffle|_timed|dfs_find_root|dfs_profile|dfs_iterative_deepening)'
   AND f1.answer IS NOT DISTINCT FROM f2.answer
   AND s.answer IS DISTINCT FROM f1.answer
 ORDER BY 1;

-- Every function, writers included, as rr_reader, who may read everything
-- (granted, and bypassing row security): each answers -- a non-NULL,
-- non-empty answer, no error -- or is listed as not exercised by the
-- sweep's made-up arguments, with why.  The list may only shrink.
SET ROLE rr_reader;
SELECT public.rr_sweep('all, every function', false);
RESET ROLE;
SELECT a.fn AS not_exercised_unlisted, a.answer
  FROM public.rr_answers a
 WHERE a.pass = 'all, every function'
   AND (a.answer IS NULL OR a.answer LIKE 'error %' OR a.answer = 'refused'
        OR substr(a.answer, 34) = '')
   AND NOT EXISTS (SELECT 1 FROM public.rr_unexercised u WHERE u.fn = a.fn)
 ORDER BY 1;
SELECT u.fn AS listed_but_exercised
  FROM public.rr_unexercised u
 WHERE EXISTS (SELECT 1 FROM public.rr_answers a
                WHERE a.pass = 'all, every function' AND a.fn = u.fn
                  AND a.answer NOT LIKE 'error %' AND a.answer <> 'refused'
                  AND substr(a.answer, 34) <> '')
   -- a sample this small is sometimes empty and sometimes not
   AND u.why NOT LIKE 'a random sample%'
 ORDER BY 1;
SELECT count(*) AS not_exercised FROM public.rr_unexercised;

-- pdb_default_graph_rederive() writes the departure marker as the marker's
-- owner, so the sweep's made-up call above only meets its refusal.  Called
-- here as it would be, under each of the sweep's roles: every one is
-- refused, and the marker is as it was.
SELECT count(*) AS marker_before FROM pdb_default_graph_partial;
CREATE TABLE public.rr_rederive (role text, answer text);
GRANT INSERT ON public.rr_rederive TO rr_reader, rr_all, rr_few, rr_none;
DO $$
DECLARE
    r text;
BEGIN
    FOREACH r IN ARRAY ARRAY['rr_reader', 'rr_all', 'rr_few', 'rr_none'] LOOP
        EXECUTE format('SET ROLE %I', r);
        BEGIN
            INSERT INTO public.rr_rederive
            SELECT r, 'ran: ' || plexaridb.pdb_default_graph_rederive()::text;
        EXCEPTION WHEN insufficient_privilege THEN
            INSERT INTO public.rr_rederive VALUES (r, 'refused');
        END;
        RESET ROLE;
    END LOOP;
END $$;
SELECT role, answer FROM public.rr_rederive ORDER BY role;
-- The plan cache's answer carries the marker, a fact about every tenant's
-- rows: null for a role row security restricts, the bit for one it does
-- not (rr_reader bypasses it).
SET ROLE rr_few;
SELECT 'rr_few' AS role, pdb_cypher_cache_stats() -> 'default_graph_partial' AS marker_bit;
RESET ROLE;
SET ROLE rr_reader;
SELECT 'rr_reader' AS role, pdb_cypher_cache_stats() -> 'default_graph_partial' AS marker_bit;
RESET ROLE;
SELECT count(*) AS marker_after FROM pdb_default_graph_partial;

-- The APOC wrappers the sweep's made-up arguments do not exercise, called
-- with real ones: each asks for the hidden node by id, from it, or by its
-- name.  rr_all's answers name it (the probe is not empty-handed); rr_few's
-- name it nowhere.
CREATE FUNCTION public.rr_apoc_probe() RETURNS TABLE (probe text, answers bigint, names_hidden boolean)
LANGUAGE sql AS $probe$
    SELECT 'nodes_get', count(*), coalesce(bool_or(n::text ~ '\m777\M'), false)
      FROM apoc_nodes_get('[1, 777]') n
    UNION ALL
    SELECT 'neighbors_tohop from 777', count(*), coalesce(bool_or(n::text ~ '\m777\M'), false)
      FROM apoc_neighbors_tohop('777', 'RRE', 2) n
    UNION ALL
    SELECT 'neighbors_tohop from 1', count(*), coalesce(bool_or(n::text ~ '\m777\M'), false)
      FROM apoc_neighbors_tohop('1', 'RRE', 2) n
    UNION ALL
    SELECT 'neighbors_athop from 1', count(*), coalesce(bool_or(n::text ~ '\m777\M'), false)
      FROM apoc_neighbors_athop('1', 'RRE', 1) n
    UNION ALL
    SELECT 'neighbors_byhop from 1', count(*), coalesce(bool_or(n::text ~ '\m777\M'), false)
      FROM apoc_neighbors_byhop('1', 'RRE', 2) n
    UNION ALL
    SELECT 'search_node', count(*), coalesce(bool_or(n::text ~ '\m777\M'), false)
      FROM apoc_search_node('{"RR": "name"}', '=', 'n777') n
    UNION ALL
    SELECT 'search_nodeall', count(*), coalesce(bool_or(n::text ~ '\m777\M'), false)
      FROM apoc_search_nodeall('{"RR": "name"}', '=', 'n777') n
$probe$;
GRANT EXECUTE ON FUNCTION public.rr_apoc_probe() TO rr_all, rr_few;
SET ROLE rr_all;
SELECT * FROM public.rr_apoc_probe();
RESET ROLE;
SET ROLE rr_few;
SELECT * FROM public.rr_apoc_probe();
RESET ROLE;
DROP FUNCTION public.rr_apoc_probe();

-- ----------------------------------------------------------------------------
-- 2. No privilege at all, in a fresh backend: its own counters start at
--    zero and must stay there (a refused call scans nothing)
-- ----------------------------------------------------------------------------
\c
SET search_path = plexaridb, public;
SET statement_timeout = '120s';
SET client_min_messages = error;
SET ROLE rr_none;
SELECT public.rr_sweep('none', false);
RESET ROLE;
SELECT count(*) > 300 AS many_functions_swept FROM public.rr_answers WHERE pass = 'none';
-- an answer with a digit other than 0, or any letter outside false and
-- null -- true included: a yes is an answer -- is data; each must be listed
-- with why it is not the graph's.  A backend counter is held to zero.
SELECT a.fn AS answered_a_role_without_privilege, left(substr(a.answer, 34), 60) AS answer
  FROM public.rr_answers a
 WHERE a.pass = 'none'
   AND a.answer NOT LIKE 'refused' AND a.answer NOT LIKE 'error %'
   AND CASE WHEN a.fn IN (SELECT fn FROM public.rr_backend_state)
            THEN substr(a.answer, 34) ~ '[1-9]'
            ELSE substr(a.answer, 34) !~ '^[(),{}\[\]" |0]*$|^(f|false|null)$' END
   AND NOT EXISTS (SELECT 1 FROM public.rr_no_graph_data n WHERE n.fn = a.fn)
 ORDER BY 1;
-- A listed function that refuses or fails needs no entry in the list.
SELECT n.fn AS listed_but_not_answering
  FROM public.rr_no_graph_data n
 WHERE NOT EXISTS (SELECT 1 FROM public.rr_answers a
                    WHERE a.pass = 'none' AND a.fn = n.fn
                      AND a.answer NOT LIKE 'refused' AND a.answer NOT LIKE 'error %')
 ORDER BY 1;
-- the named-projection readers were swept too: a projection is its
-- creator's, so rr_none found none (rr_all's and rr_few's are theirs)
SELECT count(*) >= 10 AS projection_readers_swept
  FROM public.rr_answers WHERE pass = 'none' AND fn ~ '^pdb_mem_project|^pdb_projection_';

-- ----------------------------------------------------------------------------
-- Cleanup
-- ----------------------------------------------------------------------------
RESET statement_timeout;
RESET client_min_messages;
-- the projections the role passes built, by their builders
SET ROLE rr_all;
SELECT count(*) AS all_projections_left FROM pdb_mem_project_list() WHERE projection_name = 'RRE';
SELECT pdb_projection_drop('RRE') AS all_dropped;
RESET ROLE;
SET ROLE rr_few;
SELECT pdb_projection_drop('RRE') AS few_dropped;
RESET ROLE;
SET ROLE rr_reader;
SELECT pdb_projection_drop('RRE') AS reader_dropped;
RESET ROLE;
DROP POLICY rr_all_edges ON pdb_edges_topology;
DROP POLICY rr_few_edges ON pdb_edges_topology;
ALTER TABLE pdb_edges_topology DISABLE ROW LEVEL SECURITY;
DROP POLICY rr_all_nodes ON pdb_nodes;
DROP POLICY rr_few_nodes ON pdb_nodes;
ALTER TABLE pdb_nodes DISABLE ROW LEVEL SECURITY;
DELETE FROM pdb_edges WHERE edge_type = 'RRE';
DELETE FROM pdb_nodes WHERE node_type = 'RR';

-- ----------------------------------------------------------------------------
-- 3. One answer on either path
--
-- A reader answers from the store or from SQL depending on what the backend
-- has mapped, so two sessions on one snapshot must agree.  The graph is
-- connected, since a disconnected one answers 0 on every connectivity reader,
-- and holds parallel, reciprocal and self relationships.  The store pass has the
-- store mapped and nothing pending; the SQL pass has a write and its undo pending
-- and the snapshot graph off, so the view declines.  Each pass runs twice: a
-- reader that differs from itself is random and must say so below.  A reader
-- rr_path_kinds does not name is compared exactly.
-- ----------------------------------------------------------------------------
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT g, 'RR', ARRAY['RR'], jsonb_build_object('id', g, 'name', 'n' || g, 'age', g % 7)
  FROM generate_series(1, 30) g;
INSERT INTO pdb_edges (from_node, to_node, edge_type, properties)
SELECT a, b, 'RRE', jsonb_build_object('weight', (a + b) % 9 + 1)
  FROM (SELECT i AS a, i + 1 AS b FROM generate_series(1, 29) i
        UNION ALL SELECT i, i * 7 % 30 + 1 FROM generate_series(1, 30) i WHERE i * 7 % 30 + 1 <> i
        UNION ALL SELECT i, (i * 11 + 3) % 30 + 1 FROM generate_series(1, 30) i
                   WHERE (i * 11 + 3) % 30 + 1 <> i
        -- reciprocal
        UNION ALL SELECT i + 1, i FROM generate_series(5, 25, 5) i
        -- parallel
        UNION ALL SELECT i, i + 1 FROM generate_series(7, 28, 7) i
        -- self
        UNION ALL VALUES (5, 5), (17, 17)) AS e (a, b);
SELECT public.test_store_build() IS NOT NULL AS path_fixture_built;
-- pdb_degree_centrality's default top_k (10) cuts through a tie in degree, so
-- the sweep below holds both paths to one tie-break (the lower node id)
SELECT d[10] = d[11] AS degree_tie_at_top_k
  FROM (SELECT array_agg(degree_score ORDER BY degree_score DESC) AS d
          FROM pdb_degree_centrality('both', 1000)) x;
CREATE TABLE public.rr_path_kinds (fn text PRIMARY KEY, kind text NOT NULL, why text NOT NULL);
INSERT INTO public.rr_path_kinds VALUES
    ('apoc_periodic_commit(text,jsonb)', 'status', 'reports the time it took'),
    ('pdb_gds_graph_project(text,jsonb,jsonb,jsonb)', 'status', 'reports the time it took'),
    ('pdb_bellman_ford(bigint,text)', 'no predecessor',
     'equal-cost predecessors tie by the path''s neighbour order; distances may not'),
    ('pdb_betweenness_centrality(integer,integer)', 'random', 'a sampled estimate at this sampling size'),
    ('pdb_bfs_traversal(bigint,integer,text)', 'order-free', 'visit order within a level follows the neighbour list'),
    ('pdb_bfs_traversal_original(bigint,integer)', 'order-free', 'visit order within a level follows the neighbour list'),
    ('pdb_csr_scan_entries()', 'status', 'counts this backend''s store reads'),
    ('pdb_graph_project(text,jsonb)', 'status', 'answers the time it was built'),
    ('pdb_graph_store_bfs(bigint,integer)', 'order-free', 'visit order within a level follows the neighbour list'),
    ('pdb_graph_store_health()', 'status', 'reports the store itself'),
    ('pdb_graph_store_info()', 'status', 'reports the store itself'),
    ('pdb_graph_store_pool_info()', 'status', 'reports the store itself'),
    ('pdb_graphview_filter_neighbor_count(jsonb,bigint)', 'status', 'a test helper over the store: -1 without one'),
    ('pdb_graphview_filter_node_count(jsonb)', 'status', 'a test helper over the store: -1 without one'),
    ('pdb_hits(integer,double precision)', 'rounded', 'a float sum in neighbour order'),
    ('pdb_label_propagation_communities(bigint[],integer,integer)', 'random', 'unseeded by default'),
    ('pdb_laplacian_spectrum()', 'rounded', 'a float sum in neighbour order'),
    ('pdb_mem_project_list()', 'status', 'answers the time each was built'),
    ('pdb_next_edge_id()', 'status', 'a sequence'),
    ('pdb_next_node_id()', 'status', 'a sequence'),
    ('pdb_personalized_pagerank(bigint,double precision,integer,double precision,integer)', 'rounded',
     'a float sum in neighbour order'),
    ('pdb_projection_list()', 'status', 'answers the time each was built'),
    ('pdb_random_walk(bigint,integer)', 'random', 'a walk'),
    ('pdb_random_walk_batch(bigint,integer,integer)', 'random', 'a walk'),
    ('pdb_random_walk_restart(bigint,integer,double precision,integer)', 'random',
     'a seeded walk takes the n-th neighbour, and the paths list them in their own order'),
    ('pdb_simrank(double precision,integer,double precision)', 'rounded', 'a float sum in neighbour order'),
    ('pdb_store_fresh_for_tallies()', 'status', 'reports the store itself'),
    ('pdb_store_max_node_id()', 'status', 'reports the store itself');
-- The default modules' readers that are not compared exactly.
INSERT INTO public.rr_path_kinds VALUES
    ('apoc_collapse_nodes(bigint[],text,jsonb)', 'status', 'numbers its virtual node from a session counter'),
    ('pdb_cache_metrics()', 'status', 'reports server statistics, which move'),
    ('pdb_disk_metrics()', 'status', 'reports server statistics, which move'),
    ('pdb_index_report()', 'status', 'reports server statistics, which move'),
    ('pdb_metrics()', 'status', 'reports server statistics, which move'),
    ('pdb_metrics_json()', 'status', 'reports server statistics, which move'),
    ('pdb_table_scan_stats()', 'status', 'reports server statistics, which move'),
    ('pdb_cypher_timed(text,double precision,integer)', 'status', 'reports the time it took'),
    ('pdb_dfs_profile(bigint,integer,jsonb)', 'status', 'reports the time it took'),
    ('pdb_dfs_iterative_deepening(bigint,bigint,integer,jsonb)', 'status', 'reports the time it took'),
    ('pdb_dfs_find_root(bigint,text,text,integer,jsonb)', 'status', 'reports the time it took'),
    ('pdb_neighborhood_json(bigint,integer)', 'order-free', 'lists nodes and links in the order the scan gives them'),
    ('pdb_k_hop_sample(bigint[],integer,integer,text)', 'random', 'a random sample'),
    ('pdb_pick_random_nodes(integer,text)', 'random', 'a random sample'),
    ('pdb_reservoir_sample_nodes(integer,text)', 'random', 'a random sample'),
    ('pdb_sample_edges(integer,text,integer)', 'random', 'a random sample'),
    ('pdb_sample_edges_fast(numeric)', 'random', 'a random sample'),
    ('pdb_sample_neighbors_batch(bigint[],integer,text)', 'random', 'a random sample'),
    ('pdb_sample_nodes(integer,text,integer)', 'random', 'a random sample'),
    ('pdb_sample_nodes_fast(numeric)', 'random', 'a random sample'),
    ('pdb_sample_nodes_fraction(double precision,text,text)', 'random', 'a random sample'),
    ('pdb_large_graph_node2vec(jsonb)', 'random', 'embeddings from random walks');

CREATE FUNCTION public.rr_path_canon(p_kind text, p_answer text) RETURNS text
LANGUAGE sql IMMUTABLE AS $canon$
    SELECT CASE p_kind
        WHEN 'order-free' THEN
            (SELECT string_agg(t, ',' ORDER BY t)
               FROM regexp_split_to_table(substr(p_answer, 34), '[^0-9.-]+') t)
        WHEN 'rounded' THEN
            (SELECT string_agg(CASE WHEN t ~ '^-?[0-9]+(\.[0-9]+)?(e-?[0-9]+)?$'
                                    THEN round(t::numeric, 9)::text ELSE t END,
                               ',' ORDER BY n)
               FROM regexp_split_to_table(substr(p_answer, 34), '[(),|{}]+')
                    WITH ORDINALITY AS r (t, n))
        WHEN 'no predecessor' THEN regexp_replace(substr(p_answer, 34), ',[^,()]*\)', ')', 'g')
        ELSE substr(p_answer, 34) END
$canon$;
\c
SET search_path = plexaridb, public;
SET statement_timeout = '120s';
SET client_min_messages = error;
SELECT count(*) AS mapped FROM pdb_nodes;
SELECT public.rr_sweep('path store', true);
SELECT public.rr_sweep('path store again', true);
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (999, 'RR', ARRAY['RR']);
DELETE FROM pdb_nodes WHERE node_id = 999;
SET plexaridb.snapshot_graph = off;
SELECT public.rr_sweep('path sql', true);
-- A build between the two SQL passes, which the janitor (the background
-- build worker) may run here under load, is run here on purpose.
SELECT public.test_store_build() IS NOT NULL AS built_between_sql_passes;
SELECT public.rr_sweep('path sql again', true);
RESET plexaridb.snapshot_graph;
RESET client_min_messages;
RESET statement_timeout;
-- the two passes did take two paths: this helper reads the store or answers -1
SELECT pass, substr(answer, 34) AS filter_nodes
  FROM public.rr_answers
 WHERE fn = 'pdb_graphview_filter_node_count(jsonb)' AND pass IN ('path store', 'path sql')
 ORDER BY 1 DESC;
SELECT count(DISTINCT fn) > 200 AS readers_on_both_paths
  FROM public.rr_answers WHERE pass = 'path sql' AND answer NOT LIKE 'error %';
-- a reader that differs from itself is random, and says so.  The two passes
-- are compared as the paths are, by kind: the janitor may build the store
-- between them (the SQL pass has a write pending), and a build changes the
-- order the SQL path lists neighbours in, so a float sum taken in that order
-- moves in its last digits.
SELECT a.fn AS differs_from_itself
  FROM public.rr_answers a
  JOIN public.rr_answers b ON b.fn = a.fn
  LEFT JOIN public.rr_path_kinds k ON k.fn = a.fn
 WHERE (a.pass, b.pass) IN (('path store', 'path store again'), ('path sql', 'path sql again'))
   AND public.rr_path_canon(k.kind, a.answer) IS DISTINCT FROM public.rr_path_canon(k.kind, b.answer)
   AND a.fn NOT IN (SELECT fn FROM public.rr_backend_state)
   AND coalesce(k.kind, 'exact') NOT IN ('random', 'status')
 GROUP BY 1 ORDER BY 1;
-- the rule: every other reader answers alike on both paths
SELECT s.fn AS answers_differ, left(substr(s.answer, 34), 48) AS on_store,
       left(substr(q.answer, 34), 48) AS on_sql
  FROM public.rr_answers s
  JOIN public.rr_answers q ON q.fn = s.fn AND q.pass = 'path sql'
  LEFT JOIN public.rr_path_kinds k ON k.fn = s.fn
 WHERE s.pass = 'path store'
   AND s.fn NOT IN (SELECT fn FROM public.rr_backend_state)
   AND coalesce(k.kind, 'exact') NOT IN ('random', 'status')
   AND public.rr_path_canon(k.kind, s.answer) IS DISTINCT FROM public.rr_path_canon(k.kind, q.answer)
 ORDER BY 1;
-- every listed reader is one, and says why
SELECT k.fn AS listed_but_gone FROM public.rr_path_kinds k
 WHERE k.why = '' OR NOT EXISTS (SELECT 1 FROM public.rr_answers a WHERE a.fn = k.fn)
 ORDER BY 1;
DELETE FROM pdb_edges WHERE edge_type = 'RRE';
DELETE FROM pdb_nodes WHERE node_type = 'RR';
DROP FUNCTION public.rr_path_canon(text, text);
DROP FUNCTION public.rr_sweep(text, boolean);
DROP TABLE public.rr_answers, public.rr_no_graph_data, public.rr_graph_functions,
    public.rr_backend_state, public.rr_unexercised, public.rr_path_kinds;
SET client_min_messages = warning;
DROP OWNED BY rr_reader, rr_all, rr_few, rr_none;
DROP ROLE rr_reader;
DROP ROLE rr_all;
DROP ROLE rr_few;
DROP ROLE rr_none;
RESET client_min_messages;
