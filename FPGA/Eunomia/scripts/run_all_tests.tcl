# Runs every simulation set of one project and prints TEST PASS / FAIL.
#   vivado -mode batch -source scripts/run_all_tests.tcl -tclargs Eunomia_1RX.xpr [set-name-patterns...]
set root [file normalize [file join [file dirname [info script]] ..]]
source [file join $root scripts test_sets.tcl]
set project_file [file join $root Eunomia_1RX.xpr]
if {[llength $argv] && [string match *.xpr [lindex $argv 0]]} {
    set project_file [file join $root [lindex $argv 0]]
    set argv [lrange $argv 1 end]
}
open_project $project_file
set sim_dir [file join $root [file rootname [file tail $project_file]].sim]
set startup_sim [current_fileset -simset]

set failures {}
set passed 0
foreach {name top generics expected} $eunomia_test_sets {
    if {[llength $argv]} {
        set hit 0
        foreach f $argv { if {[string match $f $name]} { set hit 1 } }
        if {!$hit} { continue }
    }
    puts "\n=== $name ==="
    current_fileset -simset [get_filesets $name]
    if {[catch {launch_simulation -simset $name -mode behavioral} failure]} {
        puts stderr "FAIL $name: $failure"
        lappend failures $name
        catch {close_sim -force}
        continue
    }
    close_sim -force
    set log [file join $sim_dir $name behav xsim simulate.log]
    set fp [open $log r]
    set contents [read $fp]
    close $fp
    foreach line [split $contents "\n"] {
        if {[string match "STATS*" $line] || [string match "PASS*" $line]} { puts "  $line" }
    }
    if {[string first $expected $contents] < 0 || [regexp -line {^Fatal:|^ERROR:|^FATAL_ERROR} $contents]} {
        puts stderr "FAIL $name: see $log"
        lappend failures $name
    } else {
        puts "TEST PASS $name"
        incr passed
    }
}
current_fileset -simset $startup_sim
close_project
puts "\nSUMMARY [file tail $project_file]: $passed passed, [llength $failures] failed"
if {[llength $failures]} {
    puts "FAILED: $failures"
    exit 1
}
