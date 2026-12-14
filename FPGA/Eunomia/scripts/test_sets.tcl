# Simulation sets created in both projects. Each entry:
#   name  top  {generics}  {required final marker}
# The token @R is replaced by the project's RX_ENGINES (1 or 2). Apart from
# that token the two projects are identical.
set eunomia_test_sets {
    mc_basic_pool1024          tb_memory_controller  {POOL_WORDS=1024}                         {PASS tb_memory_controller}
    mc_exhaustion_pool64       tb_memory_controller  {POOL_WORDS=64}                           {PASS tb_memory_controller}
    hdb_directed_random        tb_hd_bitmap          {POOL_WORDS=1024 SEED=7}                  {PASS tb_hd_bitmap}
    hdb_random_long            tb_hd_bitmap          {POOL_WORDS=1024 SEED=99 MSG_PKTS=1500 ROUNDS=3} {PASS tb_hd_bitmap}
    hdb_no_memory_pool64       tb_hd_bitmap          {POOL_WORDS=64}                           {PASS tb_hd_bitmap}
    quick_growth               tb_quick_scenarios    {RX_ENGINES=@R SCENARIO=0}                {PASS tb_quick_scenarios}
    quick_two_connections      tb_quick_scenarios    {RX_ENGINES=@R SCENARIO=1}                {PASS tb_quick_scenarios}
    core_in_order              tb_eunomia_core       {RX_ENGINES=@R N_CONN=@C N_REORDER=0}     {PASS tb_eunomia_core}
    core_reorder               tb_eunomia_core       {RX_ENGINES=@R N_CONN=@C N_REORDER=@K}    {PASS tb_eunomia_core}
    core_engine_overflow       tb_eunomia_core       {RX_ENGINES=@R N_CONN=@C N_REORDER=@O}    {PASS tb_eunomia_core}
    implementation_harness     tb_implementation_top {RX_ENGINES=@R}                           {PASS tb_implementation_top}
}

# Expand the @ tokens for a project with rx engines (4 connections per engine).
proc eunomia_expand_generics {generics rx} {
    set cap [expr {$rx * 4}]
    return [string map [list @R $rx @C [expr {2 * $cap}] @K $cap @O [expr {$cap + 2}]] $generics]
}
