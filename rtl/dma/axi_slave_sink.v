// axi_slave_sink.v -- AXI4 slave that absorbs XDMA M_AXI_B (host BAR0 MMIO)
//
// Purpose: return a minimal set of EHCI registers on BAR0 so that the Windows inbox
//          EHCI driver (usbehci.sys) can start. Used with class code 0C0320 (EHCI).
//          Start succeeds -> pci.sys writes Command(MSE|BME) -> XDMA may issue TLPs.
//
// Registers returned (BAR0 byte offset):
//   0x00 CAPLENGTH=0x40 / HCIVERSION=0x0100   (1 dword: 0x0100_0040)
//   0x04 HCSPARAMS = N_PORTS=2, N_CC=0, PPC=0
//   0x08 HCCPARAMS = 0 (no 64-bit, no EECP -> no BIOS handoff)
//   0x0C HCSP-PORTROUTE = 0
//   0x40 USBCMD (RW, HCRESET bit1 always reads back 0 = self-clearing)
//   0x44 USBSTS (HCHalted = inverse of USBCMD.RS: RS=0 -> 0x1000, RS=1 -> 0)
//   0x48 USBINTR / 0x4C FRINDEX / 0x50 CTRLDSSEGMENT /
//   0x54 PERIODICLISTBASE / 0x58 ASYNCLISTADDR / 0x60 CONFIGFLAG  (RW)
//   0x64, 0x68 PORTSC1/2 = 0x0000_0200 (PP=1, CCS=0 = nothing attached)
//
// Clock axi_aclk / reset axi_rst (active high).
// Data is a 128-bit bus: the AXI lane is selected by byte address [3:0] (XDMA issues
// 32-bit MMIO as a single beat and places the data on the natural lane).

module axi_slave_sink #(
    parameter AXI_DATA_WIDTH = 128,
    parameter AXI_ADDR_WIDTH = 32,
    parameter AXI_ID_WIDTH   = 4
)(
    input  wire                          clk,
    input  wire                          rst,

    // AXI4 slave (write)
    input  wire [AXI_ID_WIDTH-1:0]       s_axi_awid,
    input  wire [AXI_ADDR_WIDTH-1:0]     s_axi_awaddr,
    input  wire [7:0]                    s_axi_awlen,
    input  wire [2:0]                    s_axi_awsize,
    input  wire [1:0]                    s_axi_awburst,
    input  wire [2:0]                    s_axi_awprot,
    input  wire                          s_axi_awlock,
    input  wire [3:0]                    s_axi_awcache,
    input  wire                          s_axi_awvalid,
    output wire                          s_axi_awready,

    input  wire [AXI_DATA_WIDTH-1:0]     s_axi_wdata,
    input  wire [(AXI_DATA_WIDTH/8)-1:0] s_axi_wstrb,
    input  wire                          s_axi_wlast,
    input  wire                          s_axi_wvalid,
    output wire                          s_axi_wready,

    output wire [AXI_ID_WIDTH-1:0]       s_axi_bid,
    output wire [1:0]                    s_axi_bresp,
    output wire                          s_axi_bvalid,
    input  wire                          s_axi_bready,

    // AXI4 slave (read)
    input  wire [AXI_ID_WIDTH-1:0]       s_axi_arid,
    input  wire [AXI_ADDR_WIDTH-1:0]     s_axi_araddr,
    input  wire [7:0]                    s_axi_arlen,
    input  wire [2:0]                    s_axi_arsize,
    input  wire [1:0]                    s_axi_arburst,
    input  wire [2:0]                    s_axi_arprot,
    input  wire                          s_axi_arlock,
    input  wire [3:0]                    s_axi_arcache,
    input  wire                          s_axi_arvalid,
    output wire                          s_axi_arready,

    output wire [AXI_ID_WIDTH-1:0]       s_axi_rid,
    output wire [AXI_DATA_WIDTH-1:0]     s_axi_rdata,
    output wire [1:0]                    s_axi_rresp,
    output wire                          s_axi_rlast,
    output wire                          s_axi_rvalid,
    input  wire                          s_axi_rready
);

  localparam [1:0] W_IDLE = 2'd0, W_DATA = 2'd1, W_RESP = 2'd2;
  localparam [1:0] R_IDLE = 2'd0, R_DATA = 2'd1;

  // ---- EHCI register state ------------------------------------------
  reg [31:0] r_cmd;      // USBCMD  (0x40)
  reg [31:0] r_intr;     // USBINTR (0x48)
  reg [31:0] r_fridx;    // FRINDEX (0x4C)
  reg [31:0] r_seg;      // CTRLDSSEGMENT (0x50)
  reg [31:0] r_perlist;  // PERIODICLISTBASE (0x54)
  reg [31:0] r_async;    // ASYNCLISTADDR (0x58)
  reg [31:0] r_cfg;      // CONFIGFLAG (0x60)

  function [31:0] ehci_read;
    input [11:0] off;
    input [31:0] cmd;
    input [31:0] intr;
    input [31:0] fridx;
    input [31:0] seg;
    input [31:0] perlist;
    input [31:0] asyncp;
    input [31:0] cfgflag;
    begin
      case (off[11:2])
        10'h000: ehci_read = 32'h0100_0040;        // HCIVERSION=0100, CAPLENGTH=40
        10'h001: ehci_read = 32'h0000_0002;        // HCSPARAMS: N_PORTS=2
        10'h002: ehci_read = 32'h0000_0000;        // HCCPARAMS
        10'h003: ehci_read = 32'h0000_0000;        // HCSP-PORTROUTE
        10'h010: ehci_read = {cmd[31:2], 1'b0, cmd[0]};   // USBCMD (HCRESET reads 0)
        10'h011: ehci_read = cmd[0] ? 32'h0000_0000 : 32'h0000_1000; // USBSTS
        10'h012: ehci_read = intr;
        10'h013: ehci_read = fridx;
        10'h014: ehci_read = seg;
        10'h015: ehci_read = perlist;
        10'h016: ehci_read = asyncp;
        10'h018: ehci_read = cfgflag;              // CONFIGFLAG
        10'h019: ehci_read = 32'h0000_0200;        // PORTSC1: PP=1, CCS=0
        10'h01A: ehci_read = 32'h0000_0200;        // PORTSC2
        default: ehci_read = 32'h0000_0000;
      endcase
    end
  endfunction

  // 128-bit line (16 bytes). Lays out the dwords of the four lanes.
  function [127:0] line_data;
    input [11:0] line;   // line index = byte address [11:4] (units of 16B)
    input [31:0] cmd;
    input [31:0] intr;
    input [31:0] fridx;
    input [31:0] seg;
    input [31:0] perlist;
    input [31:0] asyncp;
    input [31:0] cfgflag;
    reg [11:0] base;
    begin
      base = {line, 4'b0000};
      line_data = {
        ehci_read(base + 12'd12, cmd, intr, fridx, seg, perlist, asyncp, cfgflag),
        ehci_read(base + 12'd8,  cmd, intr, fridx, seg, perlist, asyncp, cfgflag),
        ehci_read(base + 12'd4,  cmd, intr, fridx, seg, perlist, asyncp, cfgflag),
        ehci_read(base + 12'd0,  cmd, intr, fridx, seg, perlist, asyncp, cfgflag)
      };
    end
  endfunction

  // ---- write drive ------------------------------------------
  // Select and store the single dword of a write beat according to its offset
  task apply_write;
    input [11:0] off;
    input [31:0] d;
    begin
      case (off[11:2])
        // build13: USBCMD.HCRESET(bit1) = 1 -> reset the operational registers and self-clear HCRESET
        10'h010: begin
          if (d[1]) begin
            r_cmd     <= 32'd0;
            r_intr    <= 32'd0;
            r_fridx   <= 32'd0;
            r_seg     <= 32'd0;
            r_perlist <= 32'd0;
            r_async   <= 32'd0;
            r_cfg     <= 32'd0;
          end else begin
            r_cmd <= d;
          end
        end
        10'h012: r_intr    <= d;
        10'h013: r_fridx   <= d;
        10'h014: r_seg     <= d;
        10'h015: r_perlist <= d;
        10'h016: r_async   <= d;
        10'h018: r_cfg     <= d;
        default: ;
      endcase
    end
  endtask

  // ---- write path ------------------------------------------------
  reg [1:0]              wst;
  reg [AXI_ID_WIDTH-1:0] bid_q;
  reg [7:0]              wbeats_q;
  reg [7:0]              widx_q;     // beat index
  reg [AXI_ADDR_WIDTH-1:0] waddr_q;
  reg [2:0]              wsize_q;

  assign s_axi_awready = (wst == W_IDLE);
  assign s_axi_wready  = (wst == W_DATA);
  assign s_axi_bvalid  = (wst == W_RESP);
  assign s_axi_bid     = bid_q;
  assign s_axi_bresp   = 2'b00;   // OKAY

  wire [AXI_ADDR_WIDTH-1:0] wbeat_addr =
      waddr_q + ({ {(AXI_ADDR_WIDTH-8){1'b0}}, widx_q } << wsize_q);

  integer wl;
  reg [31:0] wd;
  reg [3:0]  ws;

  always @(posedge clk) begin
    if (rst) begin
      wst      <= W_IDLE;
      bid_q    <= {AXI_ID_WIDTH{1'b0}};
      wbeats_q <= 8'd0;
      widx_q   <= 8'd0;
      waddr_q  <= {AXI_ADDR_WIDTH{1'b0}};
      wsize_q  <= 3'd2;
      r_cmd    <= 32'd0;
      r_intr   <= 32'd0;
      r_fridx  <= 32'd0;
      r_seg    <= 32'd0;
      r_perlist<= 32'd0;
      r_async  <= 32'd0;
      r_cfg    <= 32'd0;
    end else begin
      case (wst)
        W_IDLE: begin
          if (s_axi_awvalid) begin
            bid_q    <= s_axi_awid;
            wbeats_q <= s_axi_awlen;
            widx_q   <= 8'd0;
            waddr_q  <= s_axi_awaddr;
            wsize_q  <= s_axi_awsize;
            wst      <= W_DATA;
          end
        end
        W_DATA: begin
          if (s_axi_wvalid) begin
            // store the dword of this beat's lane (byte offset [3:2])
            wl = wbeat_addr[3:2];
            wd = s_axi_wdata[32*wl +: 32];
            ws = s_axi_wstrb[4*wl +: 4];
            if (ws != 4'd0) apply_write(wbeat_addr[11:0], wd);
            if (wbeats_q != 8'd0) wbeats_q <= wbeats_q - 8'd1;
            widx_q <= widx_q + 8'd1;
            if (s_axi_wlast) wst <= W_RESP;
          end
        end
        W_RESP: begin
          if (s_axi_bready) wst <= W_IDLE;
        end
        default: wst <= W_IDLE;
      endcase
    end
  end

  // ---- read path -------------------------------------------------
  reg [1:0]              rst_q;
  reg [AXI_ID_WIDTH-1:0] rid_q;
  reg [7:0]              rbeats_q;
  reg [AXI_ADDR_WIDTH-1:0] raddr_q;
  reg [127:0]            rline_q;

  assign s_axi_arready = (rst_q == R_IDLE);
  assign s_axi_rvalid  = (rst_q == R_DATA);
  assign s_axi_rid     = rid_q;
  assign s_axi_rdata   = rline_q;
  assign s_axi_rresp   = 2'b00;   // OKAY
  assign s_axi_rlast   = (rst_q == R_DATA) && (rbeats_q == 8'd0);

  always @(posedge clk) begin
    if (rst) begin
      rst_q    <= R_IDLE;
      rid_q    <= {AXI_ID_WIDTH{1'b0}};
      rbeats_q <= 8'd0;
      raddr_q  <= {AXI_ADDR_WIDTH{1'b0}};
      rline_q  <= 128'd0;
    end else begin
      case (rst_q)
        R_IDLE: begin
          if (s_axi_arvalid) begin
            rid_q    <= s_axi_arid;
            rbeats_q <= s_axi_arlen;
            raddr_q  <= s_axi_araddr;
            rline_q  <= line_data(s_axi_araddr[11:4], r_cmd, r_intr, r_fridx,
                                  r_seg, r_perlist, r_async, r_cfg);
            rst_q    <= R_DATA;
          end
        end
        R_DATA: begin
          if (s_axi_rready) begin
            if (rbeats_q == 8'd0) begin
              rst_q <= R_IDLE;
            end else begin
              rbeats_q <= rbeats_q - 8'd1;
              raddr_q  <= raddr_q + 16;
              rline_q  <= line_data(raddr_q[11:4] + 12'd1, r_cmd, r_intr, r_fridx,
                                    r_seg, r_perlist, r_async, r_cfg);
            end
          end
        end
        default: rst_q <= R_IDLE;
      endcase
    end
  end

  // unused inputs (kept so synthesis does not warn about unconnected ports)
  wire _unused_ok = &{1'b0, s_axi_awsize, s_axi_awburst, s_axi_awprot, s_axi_awlock,
                      s_axi_awcache, s_axi_arsize, s_axi_arburst, s_axi_arprot,
                      s_axi_arlock, s_axi_arcache};

endmodule
