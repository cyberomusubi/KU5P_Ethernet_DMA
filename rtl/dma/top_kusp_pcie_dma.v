// ============================================================
//  RK-XCKU5P-F V1.2 : KU5P PCIe AXI-Bridge + free Ethernet control plane
//  TOP-LEVEL - wires the generated BD wrapper (XDMA AXI_Bridge + clk_wiz)
//  with verilog-ethernet eth_mac_1g_rgmii_fifo and cmd_engine.
//
//  Data path:  control PC --Ethernet--> RTL8211F (RGMII, strapped 1G)
//            -> eth_mac_1g_rgmii_fifo -> cmd_engine (AXI4-MM master)
//            -> XDMA S_AXI_B (PCIe slave bridge) -> Memory TLP -> host mem
//
//  Clocking:  200MHz osc (T24/U24) -> clk_wiz -> 125MHz (gtx) + 90deg (gtx90)
//             XDMA axi_aclk (250MHz) runs the whole fabric (MAC logic + cmd_engine)
//             MAC FIFOs cross RGMII 125MHz <-> axi_aclk internally.
//  NOTE:  RTL8211F is strap-configured for RGMII 1000M (12_UDP_TEST example
//         uses no MDIO), so no PHY software config is required for the PoC.
// ============================================================
`timescale 1ns / 1ps

module top_kusp_pcie_dma (
    input  wire        sys_clk_p,        // 200MHz on-board osc diff +
    input  wire        sys_clk_n,        // 200MHz on-board osc diff -
    input  wire        pcie_refclk_p,    // PCIe refclk diff + (AB7, MGTREFCLK0_224)
    input  wire        pcie_refclk_n,    // PCIe refclk diff - (AB6)
    input  wire        pcie_perst_n,     // PCIe PERST# (T19)
    input  wire        btn_reset,        // reset button (K9), active low
    output wire [3:0]  pcie_txp,         // PCIe TX lanes
    output wire [3:0]  pcie_txn,
    input  wire [3:0]  pcie_rxp,         // PCIe RX lanes
    input  wire [3:0]  pcie_rxn,
    output wire        rgmii_txc,        // RGMII TX clock (M25)
    output wire [3:0]  rgmii_txd,        // RGMII TX data (L23 L22 L20 K20)
    output wire        rgmii_tx_ctl,     // RGMII TX control (M26)
    input  wire        rgmii_rxc,        // RGMII RX clock (K22)
    input  wire [3:0]  rgmii_rxd,        // RGMII RX data (L24 L25 K25 K26)
    input  wire        rgmii_rx_ctl,     // RGMII RX control (K23)
    output wire        user_lnk_up,      // PCIe link up (J9, LED)
    output wire        led0              // status LED (H9)
);

  // ---- clocks --------------------------------------------------
  wire mac_clk;        // 125MHz (clk_wiz clk_out1)  -> MAC gtx_clk
  wire mac_clk90;      // 125MHz @90deg (clk_out2)    -> MAC gtx_clk90
  wire clk_locked;     // clk_wiz locked
  wire axi_aclk;       // XDMA AXI clock (250MHz) -> whole fabric
  wire axi_aresetn;    // XDMA active-low reset
  wire refclk_gt;      // PCIe refclk 100MHz (IBUFDS_GTE4.O)    -> XDMA sys_clk_gt
  wire refclk_div;     // PCIe refclk/2 50MHz (ODIV2)              -> XDMA sys_clk
   wire [5:0] cfg_ltssm_state;  // XDMA LTSSM state (debug)     // PCIe refclk/2 50MHz (IBUFDS_GTE4.ODIV2) -> XDMA sys_clk

   // ---- M_AXI_B (XDMA -> host BAR0 MMIO access): goes to the dummy slave ----
   // Even when Windows binds its driver (usbxhci.sys) and starts reading BAR0,
   // axi_slave_sink always returns OKAY so the AXI channel never stalls.
  wire [31:0]  mxb_awaddr, mxb_araddr;
  wire [7:0]   mxb_awlen, mxb_arlen;
  wire [2:0]   mxb_awsize, mxb_arsize, mxb_awprot, mxb_arprot;
  wire [1:0]   mxb_awburst, mxb_arburst, mxb_bresp, mxb_rresp;
  wire [3:0]   mxb_awid, mxb_arid, mxb_bid, mxb_rid, mxb_awcache, mxb_arcache;
  wire         mxb_awlock, mxb_arlock;
  wire         mxb_awvalid, mxb_awready, mxb_wlast, mxb_wvalid, mxb_wready;
  wire         mxb_bvalid, mxb_bready, mxb_arvalid, mxb_arready;
  wire         mxb_rlast, mxb_rvalid, mxb_rready;
  wire [127:0] mxb_wdata, mxb_rdata;
  wire [15:0]  mxb_wstrb;

  // ---- resets (active-high for verilog-ethernet & cmd_engine) ---
  wire gtx_rst  = ~clk_locked | ~btn_reset;   // 125MHz domain
  wire axi_rst  = ~axi_aresetn | ~btn_reset;  // axi_aclk domain

   // AXI-Lite master (XDMA config registers) / bridge operation type
  wire [1:0]   ctrl_op;
  wire [31:0]  axil_awaddr, axil_araddr, axil_wdata, axil_rdata;
  wire [2:0]   axil_awprot, axil_arprot;
  wire [3:0]   axil_wstrb;
  wire [1:0]   axil_bresp, axil_rresp;
  wire         axil_awvalid, axil_awready, axil_wvalid, axil_wready;
  wire         axil_bvalid, axil_bready, axil_arvalid, axil_arready;
  wire         axil_rvalid, axil_rready;

  // ---- RGMII / MAC AXI-Stream interconnect ----------------------
  wire [7:0]  mac_tx_tdata;
  wire        mac_tx_tvalid, mac_tx_tready, mac_tx_tlast, mac_tx_tuser;
  wire [7:0]  mac_rx_tdata;
  wire        mac_rx_tvalid, mac_rx_tready, mac_rx_tlast, mac_rx_tuser;

  // ---- cmd_engine <-> XDMA S_AXI_B (AXI4-MM, 128-bit, 32-bit addr) --
  wire [31:0]  s_axib_awaddr;  wire [7:0] s_axib_awlen;
  wire [2:0]   s_axib_awsize;  wire [1:0] s_axib_awburst;
  wire         s_axib_awvalid; wire s_axib_awready;
  wire [127:0] s_axib_wdata;   wire [15:0] s_axib_wstrb;
  wire         s_axib_wlast;   wire s_axib_wvalid; wire s_axib_wready;
  wire [31:0]  s_axib_araddr;  wire [7:0] s_axib_arlen;
  wire [2:0]   s_axib_arsize;  wire [1:0] s_axib_arburst;
  wire         s_axib_arvalid; wire s_axib_arready;
  wire [127:0] s_axib_rdata;   wire [1:0] s_axib_rresp;
  wire         s_axib_rvalid;  wire s_axib_rready;
  wire [1:0]   s_axib_bresp;   wire s_axib_bvalid; wire s_axib_bready;

  // ---- 200MHz osc -> single-ended (clk_wiz input) ----------------
  wire sys_clk_1se;
  IBUFDS #(.IOSTANDARD("DEFAULT")) osc_ibuf (
    .I(sys_clk_p), .IB(sys_clk_n), .O(sys_clk_1se)
  );

   // ---- PCIe refclk (GT) ------------------------------------------
   // The KU5P (Kintex UltraScale+) GT is GTE4. The older IBUFDS_GTE3 got black-boxed
   // with [Netlist 29-180], so it was changed to GTE4.
   // .O = 100MHz (sys_clk_gt), .ODIV2 = 50MHz (sys_clk; the wiring recommended by PG195).
  IBUFDS_GTE4 #(.REFCLK_HROW_CK_SEL(2'b00)) refclk_ibuf (
    .I(pcie_refclk_p), .IB(pcie_refclk_n), .O(refclk_gt), .CEB(1'b0), .ODIV2(refclk_div)
  );

  // ---- BD wrapper (XDMA AXI_Bridge + clk_wiz) --------------------
  kusp_pcie_dma_bd_wrapper bd_inst (
    .S_AXI_B_0_awaddr(s_axib_awaddr),
    .S_AXI_B_0_awlen(s_axib_awlen),
    .S_AXI_B_0_awsize(s_axib_awsize),
    .S_AXI_B_0_awburst(s_axib_awburst),
    .S_AXI_B_0_awvalid(s_axib_awvalid),
    .S_AXI_B_0_awready(s_axib_awready),
    .S_AXI_B_0_wdata(s_axib_wdata),
    .S_AXI_B_0_wstrb(s_axib_wstrb),
    .S_AXI_B_0_wlast(s_axib_wlast),
    .S_AXI_B_0_wvalid(s_axib_wvalid),
    .S_AXI_B_0_wready(s_axib_wready),
    .S_AXI_B_0_araddr(s_axib_araddr),
    .S_AXI_B_0_arlen(s_axib_arlen),
    .S_AXI_B_0_arsize(s_axib_arsize),
    .S_AXI_B_0_arburst(s_axib_arburst),
    .S_AXI_B_0_arvalid(s_axib_arvalid),
    .S_AXI_B_0_arready(s_axib_arready),
    .S_AXI_B_0_rdata(s_axib_rdata),
    .S_AXI_B_0_rresp(s_axib_rresp),
    .S_AXI_B_0_rvalid(s_axib_rvalid),
    .S_AXI_B_0_rready(s_axib_rready),
    .S_AXI_B_0_bresp(s_axib_bresp),
    .S_AXI_B_0_bvalid(s_axib_bvalid),
    .S_AXI_B_0_bready(s_axib_bready),
    // unused S_AXI_B control/id inputs -> tie off (cmd_engine drives none)
    .S_AXI_B_0_arid(4'b0000),
    .S_AXI_B_0_awid(4'b0000),
    .S_AXI_B_0_arregion(4'b0000),
    .S_AXI_B_0_awregion(4'b0000),
     // S_AXI_LITE: an AXI-Lite master inside the fabric drives the XDMA config registers
    .S_AXI_LITE_0_araddr(axil_araddr),
    .S_AXI_LITE_0_arprot(axil_arprot),
    .S_AXI_LITE_0_arready(axil_arready),
    .S_AXI_LITE_0_arvalid(axil_arvalid),
    .S_AXI_LITE_0_awaddr(axil_awaddr),
    .S_AXI_LITE_0_awprot(axil_awprot),
    .S_AXI_LITE_0_awready(axil_awready),
    .S_AXI_LITE_0_awvalid(axil_awvalid),
    .S_AXI_LITE_0_bready(axil_bready),
    .S_AXI_LITE_0_bresp(axil_bresp),
    .S_AXI_LITE_0_bvalid(axil_bvalid),
    .S_AXI_LITE_0_rdata(axil_rdata),
    .S_AXI_LITE_0_rready(axil_rready),
    .S_AXI_LITE_0_rresp(axil_rresp),
    .S_AXI_LITE_0_rvalid(axil_rvalid),
    .S_AXI_LITE_0_wdata(axil_wdata),
    .S_AXI_LITE_0_wready(axil_wready),
    .S_AXI_LITE_0_wstrb(axil_wstrb),
    .S_AXI_LITE_0_wvalid(axil_wvalid),
    // clocks / resets / PCIe
    .axi_aclk_0(axi_aclk),
    .axi_aresetn_0(axi_aresetn),
    .clk_in1_0(sys_clk_1se),
    .clk_out1_0(mac_clk),
    .clk_out2_0(mac_clk90),
    .locked_0(clk_locked),
    .pcie_mgt_0_txp(pcie_txp),
    .pcie_mgt_0_txn(pcie_txn),
    .pcie_mgt_0_rxp(pcie_rxp),
    .pcie_mgt_0_rxn(pcie_rxn),
    .refclk_gt(refclk_gt),
    .refclk_div(refclk_div),
    .sys_rst_n_0(pcie_perst_n),
    .user_lnk_up_0(user_lnk_up),
    .cfg_ltssm_state_0(cfg_ltssm_state),
     // M_AXI_B: XDMA master -> axi_slave_sink (absorbs host BAR0 MMIO)
    .M_AXI_B_0_awaddr(mxb_awaddr),
    .M_AXI_B_0_awlen(mxb_awlen),
    .M_AXI_B_0_awsize(mxb_awsize),
    .M_AXI_B_0_awburst(mxb_awburst),
    .M_AXI_B_0_awcache(mxb_awcache),
    .M_AXI_B_0_awid(mxb_awid),
    .M_AXI_B_0_awlock(mxb_awlock),
    .M_AXI_B_0_awprot(mxb_awprot),
    .M_AXI_B_0_awvalid(mxb_awvalid),
    .M_AXI_B_0_awready(mxb_awready),
    .M_AXI_B_0_wdata(mxb_wdata),
    .M_AXI_B_0_wstrb(mxb_wstrb),
    .M_AXI_B_0_wlast(mxb_wlast),
    .M_AXI_B_0_wvalid(mxb_wvalid),
    .M_AXI_B_0_wready(mxb_wready),
    .M_AXI_B_0_bid(mxb_bid),
    .M_AXI_B_0_bresp(mxb_bresp),
    .M_AXI_B_0_bvalid(mxb_bvalid),
    .M_AXI_B_0_bready(mxb_bready),
    .M_AXI_B_0_araddr(mxb_araddr),
    .M_AXI_B_0_arlen(mxb_arlen),
    .M_AXI_B_0_arsize(mxb_arsize),
    .M_AXI_B_0_arburst(mxb_arburst),
    .M_AXI_B_0_arcache(mxb_arcache),
    .M_AXI_B_0_arid(mxb_arid),
    .M_AXI_B_0_arlock(mxb_arlock),
    .M_AXI_B_0_arprot(mxb_arprot),
    .M_AXI_B_0_arvalid(mxb_arvalid),
    .M_AXI_B_0_arready(mxb_arready),
    .M_AXI_B_0_rdata(mxb_rdata),
    .M_AXI_B_0_rid(mxb_rid),
    .M_AXI_B_0_rresp(mxb_rresp),
    .M_AXI_B_0_rlast(mxb_rlast),
    .M_AXI_B_0_rvalid(mxb_rvalid),
    .M_AXI_B_0_rready(mxb_rready)
  );

  // ---- verilog-ethernet 1G RGMII MAC ----------------------------
  eth_mac_1g_rgmii_fifo #(
    .TARGET("XILINX"),
    .IODDR_STYLE("IODDR"),
    .CLOCK_INPUT_STYLE("BUFG"),
    .USE_CLK90("TRUE"),
    .AXIS_DATA_WIDTH(8)
  ) eth_mac_inst (
    .gtx_clk(mac_clk),
    .gtx_clk90(mac_clk90),
    .gtx_rst(gtx_rst),
    .logic_clk(mac_clk),
    .logic_rst(gtx_rst),
    .tx_axis_tdata(mac_tx_tdata),
    .tx_axis_tkeep(1'b1),
    .tx_axis_tvalid(mac_tx_tvalid),
    .tx_axis_tready(mac_tx_tready),
    .tx_axis_tlast(mac_tx_tlast),
    .tx_axis_tuser(mac_tx_tuser),
    .rx_axis_tdata(mac_rx_tdata),
    .rx_axis_tkeep(),
    .rx_axis_tvalid(mac_rx_tvalid),
    .rx_axis_tready(mac_rx_tready),
    .rx_axis_tlast(mac_rx_tlast),
    .rx_axis_tuser(mac_rx_tuser),
    .rgmii_rx_clk(rgmii_rxc),
    .rgmii_rxd(rgmii_rxd),
    .rgmii_rx_ctl(rgmii_rx_ctl),
    .rgmii_tx_clk(rgmii_txc),
    .rgmii_txd(rgmii_txd),
    .rgmii_tx_ctl(rgmii_tx_ctl),
    .tx_error_underflow(),
    .tx_fifo_overflow(),
    .tx_fifo_bad_frame(),
    .tx_fifo_good_frame(),
    .rx_error_bad_frame(),
    .rx_error_bad_fcs(),
    .rx_fifo_overflow(),
    .rx_fifo_bad_frame(),
    .rx_fifo_good_frame(),
    .speed(),
    .cfg_ifg(8'd12),
    .cfg_tx_enable(1'b1),
    .cfg_rx_enable(1'b1)
  );

   // ---- cmd_engine (125MHz local clock; independent of the PCIe link) ------
  wire         cmd_req_tgl, cmd_ack_tgl, cmd_flush;
  wire [31:0]  bctrl_addr;
  wire [15:0]  bctrl_len;
  wire         bctrl_write;
  wire [7:0]   bstatus;
  wire [127:0] wd_tdata, rd_tdata;
  wire         wd_tvalid, wd_tready, rd_tvalid, rd_tready;
  wire [7:0]   cmd_dbg_state;
  wire [3:0]   br_dbg_state;
  wire [7:0]   br_pend;
  wire [7:0]   br_flags;

  cmd_engine_v2 #(
    .ETH_DATA_WIDTH(8),
    .AXI_ADDR_WIDTH(32)
  ) cmd_engine_inst (
    .clk(mac_clk),
    .rst(gtx_rst),
    .rx_tdata(mac_rx_tdata),
    .rx_tvalid(mac_rx_tvalid),
    .rx_tready(mac_rx_tready),
    .rx_tlast(mac_rx_tlast),
    .tx_tdata(mac_tx_tdata),
    .tx_tvalid(mac_tx_tvalid),
    .tx_tready(mac_tx_tready),
    .tx_tlast(mac_tx_tlast),
    .req_tgl(cmd_req_tgl),
    .ack_tgl(cmd_ack_tgl),
    .ctrl_addr(bctrl_addr),
    .ctrl_len(bctrl_len),
    .ctrl_write(bctrl_write),
    .ctrl_op(ctrl_op),
    .status(bstatus),
    .flush(cmd_flush),
    .wd_tdata(wd_tdata),
    .wd_tvalid(wd_tvalid),
    .wd_tready(wd_tready),
    .rd_tdata(rd_tdata),
    .rd_tvalid(rd_tvalid),
    .rd_tready(rd_tready),
    .dbg_state(cmd_dbg_state)
  );

   // ---- 125MHz <-> axi_aclk async bridge -> XDMA S_AXI_B ---------
  axib_bridge #(
    .AXI_DATA_WIDTH(128),
    .AXI_ADDR_WIDTH(32)
  ) bridge_inst (
    .clk_c(mac_clk),
    .rst_c(gtx_rst),
    .req_tgl(cmd_req_tgl),
    .ack_tgl(cmd_ack_tgl),
    .status(bstatus),
    .ctrl_addr(bctrl_addr),
    .ctrl_len(bctrl_len),
    .ctrl_write(bctrl_write),
    .ctrl_op(ctrl_op),
    .flush_c(cmd_flush),
    .wd_tdata(wd_tdata),
    .wd_tvalid(wd_tvalid),
    .wd_tready(wd_tready),
    .rd_tdata(rd_tdata),
    .rd_tvalid(rd_tvalid),
    .rd_tready(rd_tready),
    .clk_a(axi_aclk),
    .rst_a(axi_rst),
    .m_axi_awaddr(s_axib_awaddr),
    .m_axi_awlen(s_axib_awlen),
    .m_axi_awsize(s_axib_awsize),
    .m_axi_awburst(s_axib_awburst),
    .m_axi_awvalid(s_axib_awvalid),
    .m_axi_awready(s_axib_awready),
    .m_axi_wdata(s_axib_wdata),
    .m_axi_wstrb(s_axib_wstrb),
    .m_axi_wlast(s_axib_wlast),
    .m_axi_wvalid(s_axib_wvalid),
    .m_axi_wready(s_axib_wready),
    .m_axi_araddr(s_axib_araddr),
    .m_axi_arlen(s_axib_arlen),
    .m_axi_arsize(s_axib_arsize),
    .m_axi_arburst(s_axib_arburst),
    .m_axi_arvalid(s_axib_arvalid),
    .m_axi_arready(s_axib_arready),
    .m_axi_rdata(s_axib_rdata),
    .m_axi_rresp(s_axib_rresp),
    .m_axi_rvalid(s_axib_rvalid),
    .m_axi_rready(s_axib_rready),
    .m_axi_bresp(s_axib_bresp),
    .m_axi_bvalid(s_axib_bvalid),
    .m_axi_bready(s_axib_bready),
    .axil_awaddr(axil_awaddr),
    .axil_awprot(axil_awprot),
    .axil_awvalid(axil_awvalid),
    .axil_awready(axil_awready),
    .axil_wdata(axil_wdata),
    .axil_wstrb(axil_wstrb),
    .axil_wvalid(axil_wvalid),
    .axil_wready(axil_wready),
    .axil_bresp(axil_bresp),
    .axil_bvalid(axil_bvalid),
    .axil_bready(axil_bready),
    .axil_araddr(axil_araddr),
    .axil_arprot(axil_arprot),
    .axil_arvalid(axil_arvalid),
    .axil_arready(axil_arready),
    .axil_rdata(axil_rdata),
    .axil_rresp(axil_rresp),
    .axil_rvalid(axil_rvalid),
    .axil_rready(axil_rready),
    .dbg_state(br_dbg_state),
    .dbg_pend(br_pend),
    .dbg_flags(br_flags)
  );

  assign led0 = (cmd_dbg_state != 8'd0) || (br_dbg_state != 4'd0);

   // ---- M_AXI_B dummy slave (absorbs host BAR0 accesses with OKAY) ----
  axi_slave_sink #(
    .AXI_DATA_WIDTH(128),
    .AXI_ADDR_WIDTH(32),
    .AXI_ID_WIDTH(4)
  ) mxb_sink (
    .clk(axi_aclk),
    .rst(axi_rst),
    .s_axi_awaddr(mxb_awaddr),
    .s_axi_awlen(mxb_awlen),
    .s_axi_awsize(mxb_awsize),
    .s_axi_awburst(mxb_awburst),
    .s_axi_awid(mxb_awid),
    .s_axi_awprot(mxb_awprot),
    .s_axi_awlock(mxb_awlock),
    .s_axi_awcache(mxb_awcache),
    .s_axi_awvalid(mxb_awvalid),
    .s_axi_awready(mxb_awready),
    .s_axi_wdata(mxb_wdata),
    .s_axi_wstrb(mxb_wstrb),
    .s_axi_wlast(mxb_wlast),
    .s_axi_wvalid(mxb_wvalid),
    .s_axi_wready(mxb_wready),
    .s_axi_bid(mxb_bid),
    .s_axi_bresp(mxb_bresp),
    .s_axi_bvalid(mxb_bvalid),
    .s_axi_bready(mxb_bready),
    .s_axi_araddr(mxb_araddr),
    .s_axi_arlen(mxb_arlen),
    .s_axi_arsize(mxb_arsize),
    .s_axi_arburst(mxb_arburst),
    .s_axi_arid(mxb_arid),
    .s_axi_arprot(mxb_arprot),
    .s_axi_arlock(mxb_arlock),
    .s_axi_arcache(mxb_arcache),
    .s_axi_arvalid(mxb_arvalid),
    .s_axi_arready(mxb_arready),
    .s_axi_rid(mxb_rid),
    .s_axi_rdata(mxb_rdata),
    .s_axi_rresp(mxb_rresp),
    .s_axi_rlast(mxb_rlast),
    .s_axi_rvalid(mxb_rvalid),
    .s_axi_rready(mxb_rready)
  );

   // ---- ILA (debug: PCIe link + bridge state) --------------------
  wire [3:0] ar_hs = {s_axib_arvalid, s_axib_arready, s_axib_rvalid, s_axib_rready};
  wire [5:0] aw_hs = {s_axib_awvalid, s_axib_awready, s_axib_wvalid,
                      s_axib_wready, s_axib_bvalid, s_axib_bready};
  wire [1:0] tgl_hs = {cmd_req_tgl, cmd_ack_tgl};

   // ---- build12: R-channel observation at the m_axi boundary (captured in axi_aclk, read by the mac_clk ILA) ----
  wire [3:0]  r_obs = {s_axib_rvalid, s_axib_rready, s_axib_rresp};
  reg  [63:0] rdata_cap_lo;
  reg  [63:0] rdata_cap_hi;
  reg  [1:0]  rresp_cap;
  reg  [7:0]  rbeat_cnt;
  always @(posedge axi_aclk or posedge axi_rst) begin
    if (axi_rst) begin
      rdata_cap_lo <= 64'd0; rdata_cap_hi <= 64'd0;
      rresp_cap    <= 2'd0;  rbeat_cnt    <= 8'd0;
    end else if (s_axib_rvalid && s_axib_rready) begin
      rdata_cap_lo <= s_axib_rdata[63:0];
      rdata_cap_hi <= s_axib_rdata[127:64];
      rresp_cap    <= s_axib_rresp;
      if (rbeat_cnt != 8'hFF) rbeat_cnt <= rbeat_cnt + 8'd1;
    end
  end

  dma_ila u_ila (
    .clk(mac_clk),
    .probe0(cfg_ltssm_state),
    .probe1(user_lnk_up),
    .probe2(axi_aresetn),
    .probe3(cmd_dbg_state),
    .probe4(br_dbg_state),
    .probe5(ar_hs),
    .probe6(aw_hs),
    .probe7(bstatus),
    .probe8(tgl_hs),
    .probe9({rd_tvalid, rd_tready}),
    .probe10({wd_tvalid, wd_tready}),
    .probe11(axi_rst),
    .probe12(br_pend),
    .probe13(br_flags),
    .probe14(r_obs),
    .probe15(rdata_cap_lo),
    .probe16(rdata_cap_hi),
    .probe17({rresp_cap, rbeat_cnt})
  );

endmodule
