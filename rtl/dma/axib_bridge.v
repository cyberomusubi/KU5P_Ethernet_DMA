// ============================================================================
// axib_bridge.v -- async bridge between cmd (125MHz) and XDMA S_AXI_B (axi_aclk)
//
// Role:
//   * hands ctrl(op/addr/len) to the axi domain with a 2FF toggle handshake
//   * WRITE data: 125MHz side -> axis_async_fifo(128bit) -> axi domain -> AXI W
//   * READ  data: AXI R -> axis_async_fifo(128bit) -> 125MHz side
//   * auto-splits bursts so they never cross a 4KB boundary
//   * ctrl_op=2/3 do a 32-bit write/read of the XDMA AXI-Lite config registers
//     (AXIBAR2PCIBAR_0 = 0x208 (hi32) / 0x20C (lo32, 1MB granularity): AXI BAR -> PCIe address translation)
//     Confirmed 2026-12-25: mem_pc.set_window readback verification matches on 0x208/0x20C. 0xEE4/0xEE0 was a typo.
//   * returns status=1 (no AXI response) on timeout
//
// ctrl_op: 0=mem read, 1=mem write, 2=AXI-Lite write, 3=AXI-Lite read
// status : 0=OK, 1=AXI timeout, 2=link/reset (no ack: decided on the cmd side),
//          3=bad length, 4=BRESP/RRESP error,
//          5=protocol abort (channel imbalance / cleanup cannot close: added in build11)
//
// build11 (2026-12-25): hardening (A_RD_FLUSH after a read timeout, A_WR_FIN for writes)
// build12 (2026-12-25): separation of the two pathologies
//   * rd_out/wr_out are per-command monitors: cleared unconditionally when a command is accepted,
//     snapshotted into dbg_pend at the end. imbal/drain_bad/saw_r are debug-only and never affect status
//   * status separation: timeout with 0 R beats consumed = status 1 (plain no-completion);
//     remaining beats were drained yet it still will not close (fl_cnt>0 and tmo[16]) = status 5 (protocol abort)
//   * A_RD_PRE is back to a best-effort fixed-count drain (as in build10).
//     Register reads (AXI-Lite) never look at the DMA counters/flags
// ============================================================================
module axib_bridge #(
    parameter AXI_DATA_WIDTH = 128,
    parameter AXI_ADDR_WIDTH = 32,
    parameter FIFO_DEPTH     = 64,     // 128bit x 64 = 1KB
    parameter TIMEOUT_BITS   = 24      // ~67ms @250MHz (longer than the RC completion timeout)
)(
    // ---------------- command side ----------------
    input  wire                        clk_c,
    input  wire                        rst_c,
    input  wire                        req_tgl,
    output wire                        ack_tgl,
    output wire [7:0]                  status,
    input  wire [1:0]                  ctrl_op,
    input  wire [AXI_ADDR_WIDTH-1:0]   ctrl_addr,
    input  wire [15:0]                 ctrl_len,      // bytes, multiple of 16, 16..1024
    input  wire                        ctrl_write,
    input  wire                        flush_c,
    // write data (cmd -> axi)
    input  wire [127:0]                wd_tdata,
    input  wire                        wd_tvalid,
    output wire                        wd_tready,
    // read data (axi -> cmd)
    output wire [127:0]                rd_tdata,
    output wire                        rd_tvalid,
    input  wire                        rd_tready,
    // ---------------- AXI memory side ----------------
    input  wire                        clk_a,
    input  wire                        rst_a,
    output wire [AXI_ADDR_WIDTH-1:0]   m_axi_awaddr,
    output wire [7:0]                  m_axi_awlen,
    output wire [2:0]                  m_axi_awsize,
    output wire [1:0]                  m_axi_awburst,
    output wire                        m_axi_awvalid,
    input  wire                        m_axi_awready,
    output wire [AXI_DATA_WIDTH-1:0]   m_axi_wdata,
    output wire [AXI_DATA_WIDTH/8-1:0] m_axi_wstrb,
    output wire                        m_axi_wlast,
    output wire                        m_axi_wvalid,
    input  wire                        m_axi_wready,
    output wire [AXI_ADDR_WIDTH-1:0]   m_axi_araddr,
    output wire [7:0]                  m_axi_arlen,
    output wire [2:0]                  m_axi_arsize,
    output wire [1:0]                  m_axi_arburst,
    output wire                        m_axi_arvalid,
    input  wire                        m_axi_arready,
    input  wire [AXI_DATA_WIDTH-1:0]   m_axi_rdata,
    input  wire [1:0]                  m_axi_rresp,
    input  wire                        m_axi_rvalid,
    output wire                        m_axi_rready,
    input  wire [1:0]                  m_axi_bresp,
    input  wire                        m_axi_bvalid,
    output wire                        m_axi_bready,
    // ---------------- AXI-Lite master (XDMA config registers) ----------------
    output wire [31:0]                 axil_awaddr,
    output wire [2:0]                  axil_awprot,
    output wire                        axil_awvalid,
    input  wire                        axil_awready,
    output wire [31:0]                 axil_wdata,
    output wire [3:0]                  axil_wstrb,
    output wire                        axil_wvalid,
    input  wire                        axil_wready,
    input  wire [1:0]                  axil_bresp,
    input  wire                        axil_bvalid,
    output wire                        axil_bready,
    output wire [31:0]                 axil_araddr,
    output wire [2:0]                  axil_arprot,
    output wire                        axil_arvalid,
    input  wire                        axil_arready,
    input  wire [31:0]                 axil_rdata,
    input  wire [1:0]                  axil_rresp,
    input  wire                        axil_rvalid,
    output wire                        axil_rready,
    output wire [3:0]                  dbg_state,
    output wire [7:0]                  dbg_pend,      // rd_out[7:0] (unconsumed R beats)
    output wire [7:0]                  dbg_flags      // {5'b0, drain_bad, abort_f, imbal}
);

    // ---------------------------------------------------------------
    // the ack toggle is driven directly from ack_a in the axi domain (2FF-synced on the cmd side)
    // ---------------------------------------------------------------

    // ---------------------------------------------------------------
    // 2FF synchronisation of req (cmd -> axi)
    // ---------------------------------------------------------------
    reg req_a1, req_a2;
    always @(posedge clk_a or posedge rst_a) begin
        if (rst_a) begin req_a1 <= 1'b0; req_a2 <= 1'b0; end
        else       begin req_a1 <= req_tgl; req_a2 <= req_a1; end
    end

    // ---------------------------------------------------------------
    // data FIFOs (asynchronous clocks)
    // ---------------------------------------------------------------
    wire        wd_fifo_tready_a;
    wire [127:0] wd_fifo_tdata_a;
    wire        wd_fifo_tvalid_a;
    wire        rd_fifo_tready_a;
    wire        rd_fifo_tvalid_a;
    wire [127:0] rd_fifo_tdata_s;

    axis_async_fifo #(
        .DEPTH(FIFO_DEPTH), .DATA_WIDTH(128), .KEEP_ENABLE(0), .KEEP_WIDTH(16),
        .LAST_ENABLE(0), .ID_ENABLE(0), .DEST_ENABLE(0), .USER_ENABLE(0),
        .FRAME_FIFO(0)
    ) u_wd_fifo (
        .s_clk(clk_c), .s_rst(rst_c | flush_c),
        .s_axis_tdata(wd_tdata), .s_axis_tkeep(16'hffff), .s_axis_tvalid(wd_tvalid),
        .s_axis_tready(wd_tready), .s_axis_tlast(1'b0), .s_axis_tid(8'd0),
        .s_axis_tdest(8'd0), .s_axis_tuser(1'b0),
        .m_clk(clk_a), .m_rst(rst_a | flush_c),
        .m_axis_tdata(wd_fifo_tdata_a), .m_axis_tkeep(), .m_axis_tvalid(wd_fifo_tvalid_a),
        .m_axis_tready(wd_fifo_tready_a), .m_axis_tlast(), .m_axis_tid(),
        .m_axis_tdest(), .m_axis_tuser(),
        .s_pause_req(1'b0), .s_pause_ack(), .m_pause_req(1'b0), .m_pause_ack(),
        .s_status_depth(), .s_status_depth_commit(), .s_status_overflow(),
        .s_status_bad_frame(), .s_status_good_frame(),
        .m_status_depth(), .m_status_depth_commit(), .m_status_overflow(),
        .m_status_bad_frame(), .m_status_good_frame()
    );

    wire [127:0] rd_fifo_tdata_c;

    axis_async_fifo #(
        .DEPTH(FIFO_DEPTH), .DATA_WIDTH(128), .KEEP_ENABLE(0), .KEEP_WIDTH(16),
        .LAST_ENABLE(0), .ID_ENABLE(0), .DEST_ENABLE(0), .USER_ENABLE(0),
        .FRAME_FIFO(0)
    ) u_rd_fifo (
        .s_clk(clk_a), .s_rst(rst_a | flush_c),
        .s_axis_tdata(rd_fifo_tdata_s), .s_axis_tkeep(16'hffff),
        .s_axis_tvalid(rd_fifo_tvalid_a), .s_axis_tready(rd_fifo_tready_a),
        .s_axis_tlast(1'b0), .s_axis_tid(8'd0), .s_axis_tdest(8'd0), .s_axis_tuser(1'b0),
        .m_clk(clk_c), .m_rst(rst_c | flush_c),
        .m_axis_tdata(rd_fifo_tdata_c), .m_axis_tkeep(), .m_axis_tvalid(rd_tvalid),
        .m_axis_tready(rd_tready), .m_axis_tlast(), .m_axis_tid(),
        .m_axis_tdest(), .m_axis_tuser(),
        .s_pause_req(1'b0), .s_pause_ack(), .m_pause_req(1'b0), .m_pause_ack(),
        .s_status_depth(), .s_status_depth_commit(), .s_status_overflow(),
        .s_status_bad_frame(), .s_status_good_frame(),
        .m_status_depth(), .m_status_depth_commit(), .m_status_overflow(),
        .m_status_bad_frame(), .m_status_good_frame()
    );
    assign rd_tdata = rd_fifo_tdata_c;

    // ---------------------------------------------------------------
    // AXI domain FSM
    // ---------------------------------------------------------------
    localparam [3:0]
        A_IDLE   = 4'd0,
        A_RD_AR  = 4'd1,
        A_RD_R   = 4'd2,
        A_WR_AW  = 4'd3,
        A_WR_W   = 4'd4,
        A_WR_B   = 4'd5,
        A_XL_W   = 4'd6,
        A_XL_B   = 4'd7,
        A_XL_R   = 4'd8,
        A_DONE   = 4'd9,
        A_RD_PRE = 4'd10,   // drain stale XDMA rvalid beats before AR
        A_RD_FLUSH = 4'd11, // consume the remaining R beats after a read timeout
        A_WR_FIN = 4'd12;   // remaining W beats after a write timeout (wstrb=0) -> WLAST

    reg [5:0]  drain_cnt;
    reg        rerr;
    reg        drain_bad;    // A_RD_PRE exited on its cap (monitor only)
    reg        abort_f;      // the write was aborted by timeout (A_WR_FIN->A_WR_B)
    reg        imbal;        // rd_out/wr_out != 0 at A_DONE (monitor only)
    reg        saw_r;        // m_axi_rvalid seen with no AR outstanding (sticky monitor)
    reg [7:0]  pend_snap;    // snapshot of rd_out[7:0] at A_DONE
    reg [7:0]  fl_cnt;       // R beats drained in A_RD_FLUSH
    reg [15:0] rd_out;       // AR beats issued - R beats consumed (per-command)
    reg [15:0] wr_out;       // AW beats issued - W beats sent (per-command)

    reg [3:0]  astate;
    reg        ack_a;              // ack toggle (axi domain)
    assign ack_tgl = ack_a;        // to the cmd domain (2FF-synced in cmd_engine_v2)
    reg [7:0]  status_a;
    reg [AXI_ADDR_WIDTH-1:0] cur_addr;
    reg        cur_axil;
    reg        xl_aw_done, xl_w_done;
    reg [15:0] remaining;          // beats remaining (16B each)
    reg [15:0] beats_burst;
    reg [15:0] beats_all;
    reg        is_write;
    reg [TIMEOUT_BITS:0] tmo;

    wire [12:0] to4k0  = 13'd4096 - {1'b0, ctrl_addr[11:0]};
    wire [15:0] max_b0 = {3'b0, to4k0[12:4]};
    wire [15:0] b_th0  = (ctrl_len[15:4] > max_b0) ? max_b0 : ctrl_len[15:4];
    wire [12:0] to_4k  = 13'd4096 - {1'b0, cur_addr[11:0]};
    wire [15:0] max_b  = {3'b0, to_4k[12:4]};   // 16B beats until 4KB boundary
    wire [15:0] b_this = (remaining > max_b) ? max_b : remaining;

    assign m_axi_araddr  = cur_addr;
    assign m_axi_arlen   = beats_burst[7:0] - 8'd1;
    assign m_axi_arsize  = 3'd4;      // 16 bytes/beat
    assign m_axi_arburst = 2'b01;     // INCR
    assign m_axi_arvalid = (astate == A_RD_AR);

    assign m_axi_awaddr  = cur_addr;
    assign m_axi_awlen   = beats_burst[7:0] - 8'd1;
    assign m_axi_awsize  = 3'd4;
    assign m_axi_awburst = 2'b01;
    assign m_axi_awvalid = (astate == A_WR_AW);

    assign m_axi_wdata   = (astate == A_WR_FIN) ? {AXI_DATA_WIDTH{1'b0}} : wd_fifo_tdata_a;
    assign m_axi_wstrb   = (astate == A_WR_FIN) ? {(AXI_DATA_WIDTH/8){1'b0}} : {(AXI_DATA_WIDTH/8){1'b1}};
    assign m_axi_wvalid  = ((astate == A_WR_W) && wd_fifo_tvalid_a) || (astate == A_WR_FIN);
    assign m_axi_wlast   = m_axi_wvalid && (beats_burst == 16'd1);
    assign wd_fifo_tready_a = ((astate == A_WR_W) && m_axi_wready) ||
                              ((astate == A_XL_W) && !xl_w_done && axil_wready);

    assign m_axi_rready  = (astate == A_RD_PRE) || (astate == A_RD_FLUSH) ||
                           ((astate == A_RD_R) && rd_fifo_tready_a);
    assign rd_fifo_tvalid_a = ((astate == A_RD_R) && m_axi_rvalid) ||
                              ((astate == A_XL_R) && axil_rvalid);
    assign rd_fifo_tdata_s  = (astate == A_XL_R) ? {96'd0, axil_rdata} : m_axi_rdata;

    assign m_axi_bready  = (astate == A_WR_B);

    assign axil_awaddr   = cur_addr;
    assign axil_awprot   = 3'b000;
    assign axil_awvalid  = (astate == A_XL_W) && !xl_aw_done;
    assign axil_wdata    = wd_fifo_tdata_a[31:0];
    assign axil_wstrb    = 4'hF;
    assign axil_wvalid   = (astate == A_XL_W) && !xl_w_done && wd_fifo_tvalid_a;
    assign axil_bready   = (astate == A_XL_B);
    assign axil_araddr   = cur_addr;
    assign axil_arprot   = 3'b000;
    assign axil_arvalid  = (astate == A_XL_R);
    assign axil_rready   = (astate == A_XL_R) && rd_fifo_tready_a;

    // ---- counters for incomplete transactions (build11; per-command monitor since build12) ----
    // cleared unconditionally when a command is accepted (req toggle change in A_IDLE) -> no stickiness across commands
    wire ar_hs = (astate == A_RD_AR) && m_axi_arready;
    wire aw_hs = (astate == A_WR_AW) && m_axi_awready;
    wire r_beat = m_axi_rvalid && m_axi_rready;
    wire w_beat = m_axi_wvalid && m_axi_wready;
    wire cmd_acc = (astate == A_IDLE) && (req_a2 != ack_a);
    wire [15:0] rd_out_n = rd_out + (ar_hs ? beats_burst : 16'd0);
    wire [15:0] wr_out_n = wr_out + (aw_hs ? beats_burst : 16'd0);

    always @(posedge clk_a or posedge rst_a) begin
        if (rst_a) begin
            rd_out <= 16'd0;
            wr_out <= 16'd0;
        end else if (cmd_acc) begin
            rd_out <= 16'd0;
            wr_out <= 16'd0;
        end else begin
            rd_out <= (r_beat && (rd_out_n != 16'd0)) ? (rd_out_n - 16'd1) : rd_out_n;
            wr_out <= (w_beat && (wr_out_n != 16'd0)) ? (wr_out_n - 16'd1) : wr_out_n;
        end
    end

    // ---- monitor: rvalid seen with no AR outstanding (sticky, per-command) ----
    always @(posedge clk_a or posedge rst_a) begin
        if (rst_a) saw_r <= 1'b0;
        else if (cmd_acc) saw_r <= 1'b0;
        else if (m_axi_rvalid && (astate != A_RD_R) && (astate != A_RD_FLUSH)) saw_r <= 1'b1;
    end

    assign dbg_pend  = pend_snap;
    assign dbg_flags = {4'b0, saw_r, drain_bad, abort_f, imbal};

    always @(posedge clk_a or posedge rst_a) begin
        if (rst_a) begin
            astate      <= A_IDLE;
            ack_a       <= 1'b0;
            status_a    <= 8'd0;
            cur_addr    <= {AXI_ADDR_WIDTH{1'b0}};
            cur_axil    <= 1'b0;
            xl_aw_done  <= 1'b0;
            xl_w_done   <= 1'b0;
            remaining   <= 8'd0;
            beats_burst <= 8'd0;
            beats_all   <= 8'd0;
            is_write    <= 1'b0;
            tmo         <= {(TIMEOUT_BITS+1){1'b0}};
            drain_cnt   <= 6'd0;
            rerr        <= 1'b0;
            drain_bad   <= 1'b0;
            abort_f     <= 1'b0;
            imbal       <= 1'b0;
            pend_snap   <= 8'd0;
            fl_cnt      <= 8'd0;
        end else begin
            case (astate)
                A_IDLE: begin
                    tmo <= {(TIMEOUT_BITS+1){1'b0}};
                    if (req_a2 != ack_a) begin
                        // ctrl_* are stable on the cmd side (unchanged from the req toggle until ack)
                        cur_addr  <= ctrl_addr;
                        remaining <= ctrl_len[15:4];          // in 16B units
                        beats_all <= ctrl_len[15:4];
                        is_write  <= ctrl_write;
                        xl_aw_done <= 1'b0;
                        xl_w_done  <= 1'b0;
                        rerr       <= 1'b0;
                        drain_cnt  <= 6'd0;
                        drain_bad  <= 1'b0;
                        abort_f    <= 1'b0;
                        imbal      <= 1'b0;
                        if (ctrl_op == 2'd2) begin
                            astate    <= A_XL_W;              // AXI-Lite write
                        end else if (ctrl_op == 2'd3) begin
                            astate    <= A_XL_R;              // AXI-Lite read
                        end else if (ctrl_len[15:4] == 12'd0) begin
                            status_a <= 8'd3;             // bad length
                            astate   <= A_DONE;
                        end else if (ctrl_write) begin
                            beats_burst <= b_th0;
                            astate      <= A_WR_AW;
                        end else begin
                            beats_burst <= b_th0;
                            astate      <= A_RD_PRE;
                        end
                    end
                end

                // -------- READ --------
                // Before AR, drain stale rvalid beats from the XDMA S_AXI_B.
                // (stops an rready right after AR from picking up an old completion when rvalid is stuck at 1)
                A_RD_PRE: begin
                    // build12: best-effort fixed-count drain as in build10.
                    // 8 consecutive idle cycles -> AR (unconditional). Exiting on the cap tmo[TIMEOUT_BITS] still goes to AR.
                    // drain_bad is a monitor flag only (does not change status).
                    if (tmo[TIMEOUT_BITS]) begin
                        drain_bad <= 1'b1;
                        astate    <= A_RD_AR;
                        drain_cnt <= 6'd0;
                        tmo       <= {(TIMEOUT_BITS+1){1'b0}};
                    end else if (m_axi_rvalid) begin
                        drain_cnt <= 6'd0;
                        tmo       <= tmo + 1'b1;
                    end else if (drain_cnt == 6'd7) begin
                        astate    <= A_RD_AR;
                        drain_cnt <= 6'd0;
                        tmo       <= {(TIMEOUT_BITS+1){1'b0}};
                    end else begin
                        drain_cnt <= drain_cnt + 1'b1;
                        tmo       <= tmo + 1'b1;
                    end
                end

                A_RD_AR: begin
                    if (m_axi_arready) begin
                        cur_addr  <= cur_addr + (beats_burst << 4);
                        remaining <= remaining - beats_burst;
                        astate    <= A_RD_R;
                        tmo       <= {(TIMEOUT_BITS+1){1'b0}};
                    end else if (tmo[TIMEOUT_BITS]) begin
                        status_a <= 8'd1;
                        astate   <= A_DONE;
                    end else tmo <= tmo + 1'b1;
                end

                A_RD_R: begin
                    if (rd_fifo_tvalid_a && rd_fifo_tready_a) begin
                        beats_burst <= beats_burst - 1'b1;
                        tmo <= {(TIMEOUT_BITS+1){1'b0}};
                        if (m_axi_rresp != 2'b00) rerr <= 1'b1;
                        if (beats_burst == 16'd1) begin
                            if (remaining == 16'd0) begin
                                status_a <= (rerr || (m_axi_rresp != 2'b00)) ? 8'd4 : 8'd0;
                                astate   <= A_DONE;
                            end else begin
                                beats_burst <= b_this;
                                astate      <= A_RD_PRE;
                            end
                        end
                    end else if (tmo[TIMEOUT_BITS]) begin
                        status_a  <= 8'd1;
                        drain_cnt <= 6'd0;
                        fl_cnt    <= 8'd0;
                        tmo       <= {(TIMEOUT_BITS+1){1'b0}};
                        astate    <= A_RD_FLUSH;   // discard the remaining R beats and close the channel
                    end else tmo <= tmo + 1'b1;
                end

                // build11/build12: cleanup after a read timeout. Consume all remaining beats with rready=1
                // (they are not pushed into the FIFO). Complete when rd_out is 0 and 16 idle cycles have passed.
                // When giving up at tmo[16]: if at least one beat was drained -> status=5 (protocol abort);
                // if not a single beat arrived -> stays status=1 (plain no-completion: BME=0, etc.)
                A_RD_FLUSH: begin
                    if (tmo[16]) begin
                        status_a  <= (fl_cnt != 8'd0) ? 8'd5 : 8'd1;
                        drain_cnt <= 6'd0;
                        tmo       <= {(TIMEOUT_BITS+1){1'b0}};
                        astate    <= A_DONE;
                    end else if (m_axi_rvalid) begin
                        drain_cnt <= 6'd0;
                        fl_cnt    <= (fl_cnt == 8'hFF) ? fl_cnt : (fl_cnt + 1'b1);
                        tmo       <= tmo + 1'b1;
                    end else if ((rd_out == 16'd0) && (drain_cnt == 6'd15)) begin
                        drain_cnt <= 6'd0;
                        tmo       <= {(TIMEOUT_BITS+1){1'b0}};
                        astate    <= A_DONE;
                    end else begin
                        drain_cnt <= drain_cnt + 1'b1;
                        tmo       <= tmo + 1'b1;
                    end
                end

                // -------- WRITE --------
                A_WR_AW: begin
                    if (m_axi_awready) begin
                        cur_addr  <= cur_addr + (beats_burst << 4);
                        remaining <= remaining - beats_burst;
                        astate    <= A_WR_W;
                        tmo       <= {(TIMEOUT_BITS+1){1'b0}};
                    end else if (tmo[TIMEOUT_BITS]) begin
                        status_a <= 8'd1;
                        astate   <= A_DONE;
                    end else tmo <= tmo + 1'b1;
                end

                A_WR_W: begin
                    if (m_axi_wvalid && m_axi_wready) begin
                        beats_burst <= beats_burst - 1'b1;
                        tmo <= {(TIMEOUT_BITS+1){1'b0}};
                        if (beats_burst == 16'd1) astate <= A_WR_B;
                    end else if (tmo[TIMEOUT_BITS]) begin
                        // build11: send the remaining W beats with wstrb=0 up to WLAST to keep the channel balanced
                        status_a <= 8'd1;
                        abort_f  <= 1'b1;
                        tmo      <= {(TIMEOUT_BITS+1){1'b0}};
                        astate   <= A_WR_FIN;
                    end else tmo <= tmo + 1'b1;
                end

                // build11: W-channel-completing abort. AW has already been accepted, so push the remaining
                // beats (wvalid=1/wstrb=0) for beats_burst and assert WLAST.
                // Then wait for B (A_WR_B). Stalling there gives status=5.
                A_WR_FIN: begin
                    if (m_axi_wvalid && m_axi_wready) begin
                        beats_burst <= beats_burst - 1'b1;
                        tmo <= {(TIMEOUT_BITS+1){1'b0}};
                        if (beats_burst == 16'd1) astate <= A_WR_B;
                    end else if (tmo[TIMEOUT_BITS]) begin
                        status_a <= 8'd5;
                        astate   <= A_DONE;
                    end else tmo <= tmo + 1'b1;
                end

                A_WR_B: begin
                    if (m_axi_bvalid) begin
                        if (abort_f) begin
                            // already aborted: do not continue the burst, finish in the timeout state
                            status_a <= 8'd1;
                            astate   <= A_DONE;
                        end else if (remaining == 16'd0) begin
                            status_a <= (m_axi_bresp == 2'b00) ? 8'd0 : 8'd4;
                            astate   <= A_DONE;
                        end else begin
                            beats_burst <= b_this;
                            astate      <= A_WR_AW;
                        end
                    end else if (tmo[TIMEOUT_BITS]) begin
                        // no B arrives: if the abort flag is set, the notification path is not closed either
                        status_a <= abort_f ? 8'd5 : 8'd1;
                        astate   <= A_DONE;
                    end else tmo <= tmo + 1'b1;
                end

                // -------- AXI-Lite write --------
                A_XL_W: begin
                    if ((axil_awvalid && axil_awready) || (axil_wvalid && axil_wready))
                        tmo <= {(TIMEOUT_BITS+1){1'b0}};
                    else
                        tmo <= tmo + 1'b1;
                    if (axil_awvalid && axil_awready) xl_aw_done <= 1'b1;
                    if (axil_wvalid  && axil_wready)  xl_w_done  <= 1'b1;
                    if ((xl_aw_done || axil_awready) && (xl_w_done || axil_wready)) begin
                        astate <= A_XL_B;
                        tmo    <= {(TIMEOUT_BITS+1){1'b0}};
                    end else if (tmo[TIMEOUT_BITS]) begin
                        status_a <= 8'd1;
                        astate   <= A_DONE;
                    end
                end

                A_XL_B: begin
                    if (axil_bvalid) begin
                        status_a <= (axil_bresp == 2'b00) ? 8'd0 : 8'd4;
                        astate   <= A_DONE;
                    end else if (tmo[TIMEOUT_BITS]) begin
                        status_a <= 8'd1;
                        astate   <= A_DONE;
                    end else tmo <= tmo + 1'b1;
                end

                // -------- AXI-Lite read --------
                A_XL_R: begin
                    if (rd_fifo_tvalid_a && rd_fifo_tready_a) begin
                        status_a <= (axil_rresp == 2'b00) ? 8'd0 : 8'd4;
                        astate   <= A_DONE;
                    end else if (tmo[TIMEOUT_BITS]) begin
                        status_a <= 8'd1;
                        astate   <= A_DONE;
                    end else tmo <= tmo + 1'b1;
                end

                A_DONE: begin
                    // build12: counters/flags are monitor-only (dbg). status_a is not overwritten.
                    // Do not let the DMA path kill the status of other paths (AXI-Lite register reads, etc.).
                    pend_snap <= rd_out[7:0];
                    if ((rd_out != 16'd0) || (wr_out != 16'd0)) imbal <= 1'b1;
                    ack_a  <= req_a2;
                    astate <= A_IDLE;
                end

                default: astate <= A_IDLE;
            endcase
        end
    end

    // status_a settles before the ack toggle and stays stable for the 2FF delay, so reading it directly
    // when ack is observed is safe (quasi-static crossing).
    assign status = status_a;

    assign dbg_state = astate;

endmodule
