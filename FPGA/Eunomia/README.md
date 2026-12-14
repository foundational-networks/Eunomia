# Eunomia FPGA prototype

This SystemVerilog prototype tracks reordered packet descriptors, places accepted data directly into a model of application memory and signals completion when the missing packets arrive. The sender and receiver use a simulated network link. No physical board is required.

## Choose a project

Open either project in Vivado 2025.2 with Kintex UltraScale+ device support. Run the commands below from `FPGA/Eunomia/` with `vivado` on your PATH.

| Project | Receiver engines | Connection IDs | Concurrent flows with a bitmap |
| --- | ---: | ---: | ---: |
| [Eunomia_1RX.xpr](Eunomia_1RX.xpr) | 1 | 8 | 4 |
| [Eunomia_2RX.xpr](Eunomia_2RX.xpr) | 2 | 16 | 8 |

Both projects use the same [RTL](src/) and [testbenches](tb/). The `RX_ENGINES` parameter controls the number of receiver instances. By default, each engine serves four connection contexts and the total number of connection IDs is twice the available bitmap contexts.

## Follow a packet

1. [The sender](src/eunomia_sender.sv) assigns packet sequence numbers (PSNs), retains packets for Go-Back-N replay and holds the final WRITE packet until the preceding packets have been acknowledged.
2. [The packet driver](src/eunomia_packet_driver.sv) compares each incoming PSN with the next expected PSN for its connection. An in-order packet on an unbound connection bypasses the bitmap engines. A gap within the tracking window binds the connection to an available engine. If all contexts are occupied, the driver returns a NACK.
3. [The bitmap engine](src/eunomia_hd_bitmap.sv) uses a circular region and grows a linear extension when needed. It merges the regions after the head passes the frozen tail. Duplicate packets do not generate a second placement.
4. [The memory controller](src/eunomia_memory_controller.sv) shares 1,024 16-bit words across the engines. An initial allocation reserves 19 metadata words and one bitmap word. Growth adds one 16-bit bitmap word at a time up to 256 bits per flow. Completion releases the allocation when no later packet remains tracked.
5. [The core](src/eunomia_core.sv) sends feedback to the sender and writes accepted data into [application memory](src/eunomia_app_memory.sv). Each flow has a 256-slot tagged ring for checking placement.

## Run simulations

For a short waveform example, open **Run Behavioral Simulation** with the default `quick_two_connections` set. Connections 1 and 5 share engine 0 in 1RX and use different engines in 2RX. Connection 2 takes the bypass path. At the end, `words_used` and `conn_bound` return to zero.

To run all 11 sets in each project, run these commands sequentially.

```sh
vivado -mode batch -source scripts/run_all_tests.tcl -tclargs Eunomia_1RX.xpr
vivado -mode batch -source scripts/run_all_tests.tcl -tclargs Eunomia_2RX.xpr
```

Each run prints a summary. For a shorter check, append one or more set names after the project filename. [The test list](scripts/test_sets.tcl) records the parameters and expected pass markers.

| Testbench | Simulation sets |
| --- | --- |
| [Short packet traces](tb/tb_quick_scenarios.sv) | `quick_growth`, `quick_two_connections` |
| [Allocation and reuse](tb/tb_memory_controller.sv) | `mc_basic_pool1024`, `mc_exhaustion_pool64` |
| [Bitmap reference model](tb/tb_hd_bitmap.sv) | `hdb_directed_random`, `hdb_random_long`, `hdb_no_memory_pool64` |
| [End-to-end placement and recovery](tb/tb_eunomia_core.sv) | `core_in_order`, `core_reorder`, `core_engine_overflow` |
| [Implementation harness](tb/tb_implementation_top.sv) | `implementation_harness` |

## Synthesize and implement

The [implementation harness](src/eunomia_implementation_top.sv) supplies traffic and combines outputs into an observation bit. The [constraints](src/eunomia_implementation.xdc) target an 8 ns clock (125 MHz) on `xcku5p-ffvb676-2-e`.

```sh
vivado -mode batch -source scripts/build_projects.tcl -tclargs Eunomia_1RX.xpr
vivado -mode batch -source scripts/build_projects.tcl -tclargs Eunomia_2RX.xpr
```

Each command resets the selected project's synthesis run, builds through routing and writes utilization and timing reports to `reports/`. The component report lists the receiver path separately from the sender, application memory and traffic harness. The receiver path includes the driver, all bitmap engines and the shared controller.

## Scope

The experiments check functional behavior and FPGA resource fit at the descriptor level. Allocation and prefix scanning can take multiple cycles. The test network models reordering, loss and duplication. Its cycle and retry counts do not measure physical network throughput. The completion logic tracks one outstanding message boundary per connection. The projects omit Ethernet framing, board pins and bitstream generation.
