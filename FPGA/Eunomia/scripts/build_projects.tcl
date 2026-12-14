# Synthesizes and implements (place and route) both projects, then writes the
# utilization and timing reports to reports/.
#   vivado -mode batch -source scripts/build_projects.tcl [-tclargs Eunomia_1RX.xpr ...]
set root [file normalize [file join [file dirname [info script]] ..]]
set projects [expr {[llength $argv] ? $argv : {Eunomia_1RX.xpr Eunomia_2RX.xpr}}]
file mkdir [file join $root reports]
foreach proj $projects {
    open_project [file join $root $proj]
    reset_run synth_1
    launch_runs impl_1 -to_step route_design -jobs 8
    wait_on_run impl_1
    if {[get_property PROGRESS [get_runs impl_1]] ne "100%"} {
        error "$proj: implementation did not complete ([get_property STATUS [get_runs impl_1]])"
    }
    close_project
    set argv [list $proj]
    source [file join $root scripts report_utilization.tcl]
}
