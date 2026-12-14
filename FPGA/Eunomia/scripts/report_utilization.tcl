# Per-component utilization of the routed design.
#
# In the Vivado GUI: open Eunomia_1RX.xpr (or Eunomia_2RX.xpr), Open
# Implemented Design, then in the Tcl console:
#     source scripts/report_utilization.tcl
# In batch mode (opens impl_1 of the given project and writes reports/):
#     vivado -mode batch -source scripts/report_utilization.tcl -tclargs Eunomia_1RX.xpr
#
# Rows are Vivado's own per-cell numbers (report_utilization -cells). The
# "receiver path" row is packet driver + HD bitmap engines + memory controller.
namespace eval eunomia_util {
    variable keys {
        LUT      {CLB LUTs}
        LUTLOGIC {LUT as Logic}
        LUTRAM   {LUT as Memory}
        FF       {CLB Registers}
        CARRY8   {CARRY8}
        BRAM     {Block RAM Tile}
    }

    proc cell_util {cell} {
        variable keys
        set rpt [report_utilization -cells $cell -return_string]
        set row {}
        foreach {k label} $keys {
            set v 0
            regexp -line "^\\|\\s*[string map {( \\( ) \\)} $label]\\*?\\s*\\|\\s*(\[0-9.\]+)" $rpt -> v
            dict set row $k $v
        }
        return $row
    }

    proc fmt {label row} {
        return [format "%-34s %8s %8s %8s %8s %8s %7s" $label \
            [dict get $row LUT] [dict get $row LUTLOGIC] [dict get $row LUTRAM] \
            [dict get $row FF] [dict get $row CARRY8] [dict get $row BRAM]]
    }

    proc sum_rows {rows} {
        set out [dict create LUT 0 LUTLOGIC 0 LUTRAM 0 FF 0 CARRY8 0 BRAM 0]
        foreach r $rows { dict for {k v} $r { dict set out $k [expr {[dict get $out $k] + $v}] } }
        return $out
    }

    proc run {{out_file ""}} {
        set lines {}
        set rx [llength [get_cells -quiet {core/engines[*].hd_bitmap}]]
        lappend lines "Eunomia utilization: [get_property PART [current_design]], RX_ENGINES=$rx, design [current_design]"
        lappend lines [format "%-34s %8s %8s %8s %8s %8s %7s" Component LUT LUTLogic LUTRAM FF CARRY8 BRAM36]
        lappend lines [string repeat - 87]

        set total [cell_util [get_cells core]]
        lappend lines [fmt "core (eunomia_core)" $total]
        set parts {}
        foreach {label path} {
            "  sender"            core/sender
            "  packet_driver"     core/packet_driver
        } {
            set r [cell_util [get_cells $path]]
            lappend lines [fmt $label $r]
            dict set parts $path $r
        }
        set engine_rows {}
        foreach c [lsort -dictionary [get_cells {core/engines[*].hd_bitmap}]] {
            set r [cell_util $c]
            lappend engine_rows $r
            regexp {engines\[(\d+)\]} $c -> idx
            lappend lines [fmt "  engines\[$idx\].hd_bitmap" $r]
        }
        foreach {label path} {
            "  memory_controller" core/memory_controller
            "  app_memory"        core/app_memory
        } {
            set r [cell_util [get_cells $path]]
            lappend lines [fmt $label $r]
            dict set parts $path $r
        }
        lappend lines [string repeat - 87]
        set rxpath [sum_rows [concat [list [dict get $parts core/packet_driver]] $engine_rows \
                                     [list [dict get $parts core/memory_controller]]]]
        lappend lines [fmt "receiver path (driver+engines+mc)" $rxpath]
        variable keys
        set all [report_utilization -return_string]
        set row [dict create]
        foreach {k label} $keys {
            set v 0
            regexp -line "^\\|\\s*$label\\*?\\s*\\|\\s*(\[0-9.\]+)" $all -> v
            dict set row $k $v
        }
        lappend lines [fmt "whole design incl. test harness" $row]
        set wns "n/a"
        catch {set wns [get_property SLACK [get_timing_paths -max_paths 1 -setup]]}
        lappend lines "Setup WNS at 8.000 ns (125 MHz): $wns ns"
        set text [join $lines "\n"]
        puts $text
        if {$out_file ne ""} {
            set fp [open $out_file w]; puts $fp $text; close $fp
        }
        return $text
    }
}

# Batch use: open the routed run of the project named in argv.
if {[catch {current_design}]} {
    set root [file normalize [file join [file dirname [info script]] ..]]
    set proj [expr {[llength $argv] ? [lindex $argv 0] : "Eunomia_1RX.xpr"}]
    open_project [file join $root $proj]
    open_run impl_1
    set name [file rootname [file tail $proj]]
    file mkdir [file join $root reports]
    eunomia_util::run [file join $root reports ${name}_component_utilization.txt]
    report_utilization -hierarchical -hierarchical_depth 4 -file [file join $root reports ${name}_hierarchical_utilization.rpt]
    report_timing_summary -file [file join $root reports ${name}_timing_summary.rpt]
    close_project
} else {
    eunomia_util::run
}
