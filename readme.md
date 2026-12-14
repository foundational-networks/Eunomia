# Eunomia

Eunomia tracks out-of-order packets using a hybrid-dynamic bitmap. This repository contains the FPGA feasibility study and the plotting scripts for the APNet 2025 submission.

## Repository layout

| Directory | Contents |
| --- | --- |
| [FPGA/Eunomia](FPGA/Eunomia/) | Current SystemVerilog implementation, one- and two-receiver Vivado projects, simulation tests and build scripts |
| [APNet_Graphs](APNet_Graphs/) | Scripts for the APNet 2025 figures |
| [FPGA/chip_graph](FPGA/chip_graph/) | Original FPGA sources for the chip area figure |
| [FPGA/TestBench](FPGA/TestBench/) | Earlier standalone testbenches |
| [FPGA/Misc](FPGA/Misc/) | Earlier bitmap experiment |

## FPGA quick start

See the [FPGA guide](FPGA/Eunomia/README.md) for the architecture, simulation sets and implementation commands. The two Vivado projects share the same RTL. The earlier files outside `FPGA/Eunomia/` are retained for the original CoNEXT 2025 work.

To see two connections reorder while a third stays in order, run the following from the repository root in a Vivado 2025.2 shell.

```sh
cd FPGA/Eunomia
vivado -mode batch -source scripts/run_all_tests.tcl -tclargs Eunomia_2RX.xpr quick_two_connections
```

Look for `TEST PASS quick_two_connections`. The example prints the selected engine, cumulative ACK and memory occupancy for each packet.
