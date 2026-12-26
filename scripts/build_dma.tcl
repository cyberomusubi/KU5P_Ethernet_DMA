# ============================================================
#  build_dma.tcl  --  KU5P PCIe DMA PoC (XDMA AXI_Bridge)
#  Reused from an earlier scratch kusp_pcie_dma (2026-12-13, synthesis only)
#  Changes:
#    1. IBUFDS_GTE3 -> IBUFDS_GTE4 (KU5P uses GTE4; fixes the [Netlist 29-180] black box)
#    2. split refclk into refclk_gt (100MHz=sys_clk_gt) and refclk_div (50MHz=ODIV2=sys_clk)
#       (PG195 UltraScale+ recommended wiring)
#  Run: cwd = vivado/dma2
#       vivado -mode batch -source ../../scripts/build_dma.tcl
# ============================================================
# ============================================================
# Vivado version pin
#   This bitstream is verified only with Vivado 2023.1.2. XDMA IP CONFIG names and defaults,
#   and the class code (0C0320), can change between releases, so it will not reproduce elsewhere.
#   Set KU5P_ALLOW_OTHER_VIVADO=1 only when intentionally trying a different version.
# ============================================================
set _kv [version -short]
if {[string first "2023.1" $_kv] != 0} {
  if {![info exists ::env(KU5P_ALLOW_OTHER_VIVADO)]} {
    error "Vivado 2023.1.x is required (found $_kv). Set KU5P_ALLOW_OTHER_VIVADO=1 to override (unsupported, re-verify XDMA CONFIG, class code and timing)."
  }
  puts "WARNING: running with untested Vivado $_kv (KU5P_ALLOW_OTHER_VIVADO set)"
}

set part xcku5p-ffvb676-2-i
set proj dma_poc
set bd   kusp_pcie_dma_bd
set root [file normalize ../..]

create_project -force $proj -part $part .
set_property target_language Verilog [current_project]

# ---------------- Block Design ----------------
create_bd_design $bd
current_bd_design $bd

# XDMA : PCIe Gen3 x4, AXI_Bridge mode
set xdma [create_bd_cell -type ip -vlnv xilinx.com:ip:xdma:4.1 xdma_0]
set_property -dict [list \
  CONFIG.functional_mode {AXI_Bridge} \
  CONFIG.en_bridge_slv {true} \
  CONFIG.pl_link_cap_max_link_speed {8.0_GT/s} \
  CONFIG.pl_link_cap_max_link_width {X4} \
] $xdma

# Clocking wizard : 200MHz osc -> 125MHz + 125MHz@90deg
set cw [create_bd_cell -type ip -vlnv xilinx.com:ip:clk_wiz:6.0 cw_0]
set_property -dict [list \
  CONFIG.PRIM_SOURCE {No_buffer} \
  CONFIG.PRIM_IN_FREQ {200.000} \
  CONFIG.CLKOUT1_REQUESTED_OUT_FREQ {125.000} \
  CONFIG.CLKOUT2_USED {true} \
  CONFIG.CLKOUT2_REQUESTED_OUT_FREQ {125.000} \
  CONFIG.CLKOUT2_REQUESTED_PHASE {90.000} \
  CONFIG.CLKOUT1_DRIVES {BUFG} \
  CONFIG.CLKOUT2_DRIVES {BUFG} \
] $cw

# Expose XDMA interfaces / scalar ports
make_bd_intf_pins_external [get_bd_intf_pins xdma_0/pcie_mgt]
make_bd_intf_pins_external [get_bd_intf_pins xdma_0/S_AXI_B]
make_bd_intf_pins_external [get_bd_intf_pins xdma_0/S_AXI_LITE]

# PCIe refclk : GT 100MHz (sys_clk_gt) and /2 50MHz (sys_clk) are received on separate ports
set refgt [create_bd_port -dir I -type clk -freq_hz 100000000 refclk_gt]
connect_bd_net [get_bd_ports refclk_gt] [get_bd_pins xdma_0/sys_clk_gt]
set refdiv [create_bd_port -dir I -type clk -freq_hz 50000000 refclk_div]
connect_bd_net [get_bd_ports refclk_div] [get_bd_pins xdma_0/sys_clk]

foreach p {sys_rst_n axi_aclk axi_aresetn user_lnk_up cfg_ltssm_state} {
  make_bd_pins_external [get_bd_pins xdma_0/$p]
}
foreach p {clk_in1 clk_out1 clk_out2 locked} {
  make_bd_pins_external [get_bd_pins cw_0/$p]
}

catch {assign_bd_address [get_bd_addr_segs xdma_0/S_AXI_B/BAR0]} msg
puts "ADDR S_AXI_B: $msg"
catch {assign_bd_address [get_bd_addr_segs xdma_0/S_AXI_LITE/CTL0]} msg
puts "ADDR S_AXI_LITE: $msg"

validate_bd_design
save_bd_design

# ---------------- Wrapper ----------------
set bdfile [get_files $bd.bd]
set wrapper [make_wrapper -files $bdfile -top]
puts "WRAPPER: $wrapper"
add_files -norecurse -fileset sources_1 $wrapper

# ---------------- RTL / constraints ----------------
add_files -norecurse -fileset sources_1 [list \
  [file join $root rtl dma top_kusp_pcie_dma.v] \
  [file join $root rtl dma cmd_engine_v2.v] \
  [file join $root rtl dma axib_bridge.v] ]
foreach f [glob -directory [file join $root rtl dma ve_eth] *.v] {
  add_files -norecurse -fileset sources_1 $f
}
foreach f [glob -directory [file join $root rtl dma ve_axis] *.v] {
  add_files -norecurse -fileset sources_1 $f
}
add_files -norecurse -fileset constrs_1 [file join $root constraints dma_poc.xdc]

# ---------------- ILA IP (debug: PCIe link state + bridge state) ----------------
file mkdir [file normalize ip]
create_ip -name ila -vendor xilinx.com -library ip -module_name dma_ila   -dir [file normalize ip]
set_property -dict [list   CONFIG.C_NUM_OF_PROBES {12}   CONFIG.C_DATA_DEPTH {8192}   CONFIG.C_ENABLE_ILA_AXI_MON {false}   CONFIG.C_TRIGOUT_EN {false}   CONFIG.C_TRIGIN_EN {false}   CONFIG.C_MONITOR_TYPE {Native}   CONFIG.C_ADV_TRIGGER {false}   CONFIG.C_PROBE0_WIDTH {6}   CONFIG.C_PROBE1_WIDTH {1}   CONFIG.C_PROBE2_WIDTH {1}   CONFIG.C_PROBE3_WIDTH {8}   CONFIG.C_PROBE4_WIDTH {4}   CONFIG.C_PROBE5_WIDTH {4}   CONFIG.C_PROBE6_WIDTH {6}   CONFIG.C_PROBE7_WIDTH {8}   CONFIG.C_PROBE8_WIDTH {2}   CONFIG.C_PROBE9_WIDTH {2}   CONFIG.C_PROBE10_WIDTH {2}   CONFIG.C_PROBE11_WIDTH {1} ] [get_ips dma_ila]
set_property top top_kusp_pcie_dma [current_fileset]
update_compile_order -fileset sources_1
puts "SOURCES ADDED; TOP = top_kusp_pcie_dma"

# ---------------- Synthesis ----------------
if {[llength [get_runs synth_1]] == 0} {
  create_run -name synth_1 -part $part -flow {Vivado Synthesis 2023}
}
reset_run synth_1
launch_runs synth_1 -jobs 8
wait_on_run synth_1
set f [get_property STATS.STATUS [get_runs synth_1]]
puts "SYNTH STATUS: $f"
if {[get_property PROGRESS [get_runs synth_1]] ne "100%"} {
  error "SYNTH FAILED"
}

# ---------------- Implementation ----------------
if {[llength [get_runs impl_1]] == 0} {
  create_run -name impl_1 -parent_run synth_1 -part $part -flow {Vivado Implementation 2023}
}
launch_runs impl_1 -to_step write_bitstream -jobs 8
wait_on_run impl_1
puts "IMPL PROGRESS: [get_property PROGRESS [get_runs impl_1]]"
puts "IMPL STATUS  : [get_property STATS.STATUS [get_runs impl_1]]"

open_run impl_1
report_timing_summary -file timing_dma.rpt -max_paths 10
report_drc -file drc_dma.rpt
report_utilization -file util_dma.rpt
report_cdc -file cdc_dma.rpt
close_project
puts "DMA BUILD DONE"
