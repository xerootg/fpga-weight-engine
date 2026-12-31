# XCKU5P board-planning probes (Vivado 2026.1, projectless)

Scripts behind `docs/ku5p-custom-board-max-ddr4.md`. Each runs in a few minutes with no synthesis and about
3 GB of RAM: `vivado -mode batch -nolog -nojournal -source <script>` from a scratch directory that contains the
CSV files in a scratch directory and export `PROBE_DIR` pointing at it. They only call `create_project -in_memory`, `create_ip`,
`set_property`, `validate_ip`, `open_io_design` and `generate_target instantiation_template`.

| Script | What it records |
|---|---|
| `01_packages_and_ddr4.tcl` | per package: HP/HD/MGT banks, pins and byte groups per bank, MMCM/GTY/PCIE4/CMAC sites and clock regions; first pass over DDR4 IP configurations |
| `02_ddr4_configs.tcl` | DDR4 IP configurations one property at a time (components, clamshell, TwinDie, SODIMM/UDIMM/RDIMM/LRDIMM, dual slot, 3DS) with model parameters, AXI width and accepted clock periods |
| `03_pcie_rootport_licence.tcl` | IP catalogue licence flags; PCIe hard block and DMA/Bridge root-port settings |
| `04_sodimm_custom_parts.tcl` | SO-DIMM one and two slots with custom 16 Gb-based parts, invalid-part rejection reasons, generated port list |
| `05_pcie_quads_cmac.tcl` | which GTY quad the root port accepts per width; whether the CMAC generates under the Basic licence |
| `custom_parts.csv` | custom memory parts that the IP accepts (PG150 / AR 63462 format) |
| `custom_parts_all_including_invalid.csv` | the same plus the rows the rule set rejects, and one accepted row for a die that does not exist (see report §10.3) |
| `06_lrdimm_64gb_4rx4.tcl` | the 64 GB 4Rx4 8 Gb-DDP LRDIMM, one and two slots, 512-bit AXI (scale-out study §11) |
| `prove_1tb_cluster.py` | every table of `docs/ku5p-1tb-scaleout-study.md`; `test` runs the calibration proofs, `write`/`check` fill and verify the doc's table blocks |
| `tables.py` | the derived numbers (GB/s, GiB, byte groups, configuration times) |
| `cp_ok.csv`, `cp_CUSTOM_*.csv` | the exact per-run inputs of probe 4 (`04_sodimm_custom_parts.tcl` reads them from `$PROBE_DIR`) |

Gotchas: do not define a Tcl proc named `try` (Vivado's own apps use it and fail with "Unable to load Tcl app
xilinx::xsim"); `get_iobanks` needs `open_io_design` after `set_property design_mode PinPlanning`; set
`C0.DDR4_TimePeriod` to a slow value before changing memory type or part, or the set fails on the period rule;
`list_property_value` returns nothing for the DDR4 IP's parameters, the valid list only appears in the error
when you set an invalid value.
