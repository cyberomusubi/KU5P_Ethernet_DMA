# flash_dma.tcl -- write the DMA bitstream into QSPI flash (MX25U51245G, 512Mb).
# Purpose: the FPGA self-configures at power-on, the BIOS enumerates it as a PCIe device and
#          sets Bus Master Enable (in EP mode Command cannot be written from AXI-Lite).
# Note: same steps as the GUI: after creating cfgmem, match PROGRAM.HW_CFGMEM_TYPE and
#       program (if needed, first stream the SPI-access bitstream via HW_CFGMEM_BITFILE).
#       If a design is already loaded you get Labtools 27-3347 "Failure to set flash parameters",
#       so switch to the cfgmem bitstream.
# Assumes it is run from vivado/dma2 (locates the repo root relatively, like build_dma.tcl).
# To run from elsewhere, set the KU5P_ROOT environment variable.
if {[info exists ::env(KU5P_ROOT)]} {
  set root $::env(KU5P_ROOT)
} else {
  set root [file normalize ../..]
}
set project_dir [file join $root vivado dma2]
set bit [file join $project_dir dma_poc.runs impl_1 top_kusp_pcie_dma.bit]
set outdir [file join $project_dir flash]
file mkdir $outdir
set part {mx25u51245g-spi-x1_x2_x4}
set mcs [file join $outdir dma_boot]
puts "BIT: $bit [file size $bit]"
if {[catch {file delete -force $mcs.mcs $mcs.prm} msg]} {puts "mcs delete: $msg"}
write_cfgmem -force -format mcs -size 64 -interface SPIx4 \
  -loadbit "up 0 $bit" -file $mcs
puts "CFGMEM FILE: $mcs.mcs [file size $mcs.mcs]"

open_hw_manager
connect_hw_server -url localhost:3121
open_hw_target
set dev [lindex [get_hw_devices] 0]
current_hw_device $dev
refresh_hw_device -update_hw_probes false $dev
puts "DEV: [get_property PART $dev] / [get_property NAME $dev]"
foreach p {PROGRAM.HW_CFGMEM_TYPE PROGRAM.HW_CFGMEM_BITFILE PROGRAM.HW_CFGMEM PROGRAM.FILE} {
  if {[catch {get_property $p $dev} v]} {puts "  $p = <err> $v"} else {puts "  $p = $v"}
}

set cfgmem [create_hw_cfgmem -hw_device $dev \
  -mem_dev [lindex [get_cfgmem_parts $part] 0]]
set_property PROGRAM.ADDRESS_RANGE {use_file} $cfgmem
set_property PROGRAM.FILES [list "$mcs.mcs"] $cfgmem
set_property PROGRAM.BLANK_CHECK 0 $cfgmem
set_property PROGRAM.ERASE 1 $cfgmem
set_property PROGRAM.CFG_PROGRAM 1 $cfgmem
set_property PROGRAM.VERIFY 1 $cfgmem
set_property PROGRAM.CHECKSUM 0 $cfgmem
set_property PROGRAM.UNUSED_PIN_TERMINATION {pull-none} $cfgmem
puts "CFGMEM: [get_property PROGRAM.FILES $cfgmem]"

foreach p {PROGRAM.HW_CFGMEM_TYPE PROGRAM.HW_CFGMEM_BITFILE PROGRAM.HW_CFGMEM} {
  if {[catch {get_property $p $dev} v]} {puts "  after-create $p = <err> $v"} else {puts "  after-create $p = $v"}
}
set memtype [get_property MEM_TYPE [get_property CFGMEM_PART $cfgmem]]
puts "MEM_TYPE(cfgmem)=$memtype"
set devtype ""
catch {set devtype [get_property PROGRAM.HW_CFGMEM_TYPE $dev]}
puts "devtype=$devtype"
if {![string equal $devtype $memtype]} {
  puts "TYPE MISMATCH -> program HW_CFGMEM_BITFILE stub"
  set bf ""
  catch {set bf [get_property PROGRAM.HW_CFGMEM_BITFILE $dev]}
  puts "stub bitfile=$bf"
  if {$bf ne "" && [file exists $bf]} {
    create_hw_bitstream -hw_device $dev $bf
    program_hw_devices $dev
    refresh_hw_device -update_hw_probes false $dev
    puts "stub programmed"
  } else {
    puts "NO STUB BITFILE"
  }
}

program_hw_cfgmem -hw_cfgmem $cfgmem
puts "FLASH PROGRAMMED [clock format [clock seconds] -gmt 0]"
puts "FLASH_DMA_DONE"
close_hw_manager
