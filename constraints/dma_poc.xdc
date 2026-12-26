# ============================================================
#  RK-XCKU5P-F V1.2  : PCIe DMA PoC (XDMA AXI_Bridge + verilog-ethernet)
#  Part: xcku5p-ffvb676-2-i
#  Source: tommythorn/rk-xcku5p-f-v1.2 (pin definition spreadsheet, designs/pcie_test,
#          designs/12_UDP_TEST). Ported from an older scratch constraint file; the GT refclk
#          IOSTANDARD line was dropped (MGTREFCLK is fixed).
# ============================================================

# ---------- CONFIG / BITSTREAM ----------
set_property CONFIG_VOLTAGE 1.8 [current_design]
set_property BITSTREAM.CONFIG.SPI_BUSWIDTH 4 [current_design]
set_property CONFIG_MODE SPIx4 [current_design]
set_property BITSTREAM.CONFIG.CONFIGRATE 51.0 [current_design]
set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
set_property BITSTREAM.CONFIG.UNUSEDPIN Pullup [current_design]

# ---------- 200 MHz on-board oscillator -> clk_wiz (Ethernet) ----------
# sys_clk_p = T24 / sys_clk_n = U24 (bank 65, 200 MHz, differential)
create_clock -name sys_clk -period 5.000 [get_ports sys_clk_p]
set_property PACKAGE_PIN T24 [get_ports sys_clk_p]
set_property PACKAGE_PIN U24 [get_ports sys_clk_n]
set_property IOSTANDARD LVDS [get_ports {sys_clk_p sys_clk_n}]

# ---------- Reset button KEY1 ----------
set_property PACKAGE_PIN K9 [get_ports btn_reset]
set_property IOSTANDARD LVCMOS33 [get_ports btn_reset]

# ---------- PCIe Gen3 x4 (XDMA, UltraScale+ GT) ----------
# 100 MHz PCIe refclk from host slot (MGTREFCLK0_224, AB7/AB6)
create_clock -name pcie_refclk -period 10.000 [get_ports pcie_refclk_p]
set_property PACKAGE_PIN AB7 [get_ports pcie_refclk_p]
set_property PACKAGE_PIN AB6 [get_ports pcie_refclk_n]
# TX lanes (positive sides; RX/negative pairs auto-derived by the GT)
set_property PACKAGE_PIN AC5 [get_ports {pcie_txp[0]}]
set_property PACKAGE_PIN AD7 [get_ports {pcie_txp[1]}]
set_property PACKAGE_PIN AE9 [get_ports {pcie_txp[2]}]
set_property PACKAGE_PIN AF7 [get_ports {pcie_txp[3]}]
# XDMA reset = PERST# (PCIE_RESET_FPGA = T19, bank 65) -> pcie_perst_n
set_property IOSTANDARD LVCMOS12 [get_ports pcie_perst_n]
set_property PACKAGE_PIN T19 [get_ports pcie_perst_n]

# ---------- Ethernet RGMII (RTL8211F-CG, 1G) ----------
# Bank 66, LVCMOS18 (per udp_test constraints)
set_property IOSTANDARD LVCMOS18 [get_ports {rgmii_txd[3]}]
set_property IOSTANDARD LVCMOS18 [get_ports {rgmii_txd[2]}]
set_property IOSTANDARD LVCMOS18 [get_ports {rgmii_txd[1]}]
set_property IOSTANDARD LVCMOS18 [get_ports {rgmii_txd[0]}]
set_property IOSTANDARD LVCMOS18 [get_ports {rgmii_rxd[3]}]
set_property IOSTANDARD LVCMOS18 [get_ports {rgmii_rxd[2]}]
set_property IOSTANDARD LVCMOS18 [get_ports {rgmii_rxd[1]}]
set_property IOSTANDARD LVCMOS18 [get_ports {rgmii_rxd[0]}]
set_property IOSTANDARD LVCMOS18 [get_ports rgmii_rx_ctl]
set_property IOSTANDARD LVCMOS18 [get_ports rgmii_tx_ctl]
set_property IOSTANDARD LVCMOS18 [get_ports rgmii_rxc]
set_property IOSTANDARD LVCMOS18 [get_ports rgmii_txc]

set_property PACKAGE_PIN K20 [get_ports {rgmii_txd[3]}]
set_property PACKAGE_PIN L20 [get_ports {rgmii_txd[2]}]
set_property PACKAGE_PIN L22 [get_ports {rgmii_txd[1]}]
set_property PACKAGE_PIN L23 [get_ports {rgmii_txd[0]}]
set_property PACKAGE_PIN K26 [get_ports {rgmii_rxd[3]}]
set_property PACKAGE_PIN K25 [get_ports {rgmii_rxd[2]}]
set_property PACKAGE_PIN L25 [get_ports {rgmii_rxd[1]}]
set_property PACKAGE_PIN L24 [get_ports {rgmii_rxd[0]}]
set_property PACKAGE_PIN K22 [get_ports rgmii_rxc]
set_property PACKAGE_PIN K23 [get_ports rgmii_rx_ctl]
set_property PACKAGE_PIN M26 [get_ports rgmii_tx_ctl]
set_property PACKAGE_PIN M25 [get_ports rgmii_txc]

# ---------- PCIe link-up LED (J9) ----------
set_property PACKAGE_PIN J9 [get_ports user_lnk_up]
set_property IOSTANDARD LVCMOS33 [get_ports user_lnk_up]

# ---------- Status LED (LED1 = H9) ----------
set_property PACKAGE_PIN H9 [get_ports led0]
set_property IOSTANDARD LVCMOS33 [get_ports led0]
