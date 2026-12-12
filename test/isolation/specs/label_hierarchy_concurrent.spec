# Isolation test: label hierarchy changes beside reads and writes.
# Verifies label hierarchy changes don't deadlock with reads, and that a
# hierarchy entry is transactional: while s1's pdb_label_extends is
# uncommitted, s2 does not see it, and sees it after the commit; a
# second session declaring the same entry waits for the first.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;

    DELETE FROM pdb_label_hierarchy WHERE child_label LIKE 'IsoLbl%';
    DELETE FROM pdb_nodes WHERE node_type LIKE 'IsoLbl%';

    INSERT INTO pdb_nodes (node_id, node_type, properties)
    SELECT 4400 + i, 'IsoLblAnimal',
           jsonb_build_object('name', 'animal_' || i)
    FROM generate_series(1, 5) i
    WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = 4400 + i);
}

teardown
{
    DELETE FROM pdb_label_hierarchy WHERE child_label LIKE 'IsoLbl%';
    DELETE FROM pdb_nodes WHERE node_type LIKE 'IsoLbl%';
}

session s1
step s1_begin { BEGIN; }
step s1_commit { COMMIT; }
step s1_rollback { ROLLBACK; }
step s1_extend {
    SELECT pdb_label_extends('IsoLblDog', 'IsoLblAnimal');
}
step s1_extend2 {
    SELECT pdb_label_extends('IsoLblCat', 'IsoLblAnimal');
}

session s2
step s2_query {
    SELECT count(*) AS cnt FROM pdb_nodes WHERE node_type = 'IsoLblAnimal';
}
step s2_parents {
    SELECT count(*) AS dog_entries FROM pdb_label_hierarchy
    WHERE child_label = 'IsoLblDog';
}
step s2_extend_same {
    SELECT pdb_label_extends('IsoLblDog', 'IsoLblAnimal') IS NOT NULL AS extended;
}
step s2_insert {
    INSERT INTO pdb_nodes (node_id, node_type, properties)
    SELECT 4410, 'IsoLblDog', jsonb_build_object('name', 'fido')
    WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes WHERE node_id = 4410);
}

permutation s1_extend s2_insert s2_query
permutation s2_query s1_extend s1_extend2 s2_insert
permutation s1_extend s1_extend2 s2_query s2_insert
permutation s1_begin s1_extend s2_parents s2_insert s2_query s1_commit s2_parents
permutation s1_begin s1_extend s2_extend_same s1_commit s2_parents
permutation s1_begin s1_extend s2_extend_same s1_rollback s2_parents
