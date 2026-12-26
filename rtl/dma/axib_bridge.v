// ============================================================================
// axib_bridge.v -- cmd(125MHz) <-> XDMA S_AXI_B (axi_aclk) の非同期ブリッジ
//
// 役割:
//   * ctrl(op/addr/len) を 2FF トグル・ハンドシェイクで axi ドメインへ渡す
//   * WRITE データ: 125MHz 側 -> axis_async_fifo(128bit) -> axi ドメイン -> AXI W
//   * READ  データ: AXI R -> axis_async_fifo(128bit) -> 125MHz 側
//   * 4KB 境界を越えないようバーストを自動分割
//   * ctrl_op=2/3 で XDMA の AXI-Lite 設定レジスタへの 32bit 書込/読出
//     (AXIBAR2PCIBAR_0 = 0x208 (hi32) / 0x20C (lo32, 1MB 粒度): AXI BAR → PCIe アドレス変換)
//     2026-12-25 実測確定: mem_pc.set_window の読戻し検証が 0x208/0x20C で一致。0xEE4/0xEE0 は誤記。
//   * タイムアウトで status=1 (AXI 応答なし) を返す
//
// ctrl_op: 0=mem read, 1=mem write, 2=AXI-Lite write, 3=AXI-Lite read
// status : 0=OK, 1=AXI timeout, 2=link/reset (ack が返らない: cmd 側で判定),
//          3=bad length, 4=BRESP/RRESP error,
//          5=protocol abort (チャネル非平衡/後始末が閉じない: build11で追加)
//
// build11 (2026-12-25): 堅牢化 (読みタイムアウト後の A_RD_FLUSH、書き A_WR_FIN)
// build12 (2026-12-25): 二つの病理の分離
//   * rd_out/wr_out は per-command monitor。コマンド受理時に無条件 0 クリア、
//     終端で dbg_pend にスナップショット。imbal/drain_bad/saw_r は dbg のみで status 非干渉
//   * status 分離: R ビート 0 消費のまま timeout = status 1 (素の no-completion)
//     残留ビートを排水したのに閉じない (fl_cnt>0 かつ tmo[16]) = status 5 (protocol abort)
//   * A_RD_PRE は best-effort の固定カウント排水 (build10 相当) に戻す。
//     レジスタ読み (AXI-Lite) は DMA カウンタ/フラグを一切参照しない
// ============================================================================
module axib_bridge #(
    parameter AXI_DATA_WIDTH = 128,
    parameter AXI_ADDR_WIDTH = 32,
    parameter FIFO_DEPTH     = 64,     // 128bit × 64 = 1KB
    parameter TIMEOUT_BITS   = 24      // ~67ms @250MHz (RC completion timeout より長く)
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
    // ---------------- AXI-Lite master (XDMA 設定レジスタ) ----------------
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
    output wire [7:0]                  dbg_pend,      // rd_out[7:0] (未消費 R ビート数)
    output wire [7:0]                  dbg_flags      // {5'b0, drain_bad, abort_f, imbal}
);

    // ---------------------------------------------------------------
    // ack トグルは axi ドメインの ack_a から直接出力 (cmd 側で 2FF 同期)
    // ---------------------------------------------------------------

    // ---------------------------------------------------------------
    // req の 2FF 同期 (cmd -> axi)
    // ---------------------------------------------------------------
    reg req_a1, req_a2;
    always @(posedge clk_a or posedge rst_a) begin
        if (rst_a) begin req_a1 <= 1'b0; req_a2 <= 1'b0; end
        else       begin req_a1 <= req_tgl; req_a2 <= req_a1; end
    end

    // ---------------------------------------------------------------
    // データ FIFO (非対称クロック)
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
    // AXI ドメイン FSM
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
        A_RD_PRE = 4'd10,   // AR 前に XDMA の rvalid 滞留ビートを drain
        A_RD_FLUSH = 4'd11, // 読みタイムアウト後の残り R ビート消費
        A_WR_FIN = 4'd12;   // 書きタイムアウト後の残り W ビート (wstrb=0) → WLAST

    reg [5:0]  drain_cnt;
    reg        rerr;
    reg        drain_bad;    // A_RD_PRE が上限で抜けた (monitor only)
    reg        abort_f;      // 書きが timeout で中断された (A_WR_FIN→A_WR_B)
    reg        imbal;        // A_DONE で rd_out/wr_out != 0 だった (monitor only)
    reg        saw_r;        // AR 未発行状態で m_axi_rvalid を見た (sticky monitor)
    reg [7:0]  pend_snap;    // A_DONE 時点の rd_out[7:0] スナップショット
    reg [7:0]  fl_cnt;       // A_RD_FLUSH で排水した R ビート数
    reg [15:0] rd_out;       // AR 発行ビート数 - R 消費ビート数 (per-command)
    reg [15:0] wr_out;       // AW 発行ビート数 - W 送信ビート数 (per-command)

    reg [3:0]  astate;
    reg        ack_a;              // ack toggle (axi domain)
    assign ack_tgl = ack_a;        // cmd ドメインへ (cmd_engine_v2 で 2FF 同期)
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

    // ---- 未完了トランザクションのカウンタ (build11; build12 で per-command monitor 化) ----
    // コマンド受理 (A_IDLE で req トグル変化) で無条件 0 クリア → コマンド跨ぎ粘着なし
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

    // ---- monitor: AR 未発行状態で rvalid を見た (sticky, per-command) ----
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
                        // ctrl_* は cmd 側で安定している (req トグル後 ack まで不変)
                        cur_addr  <= ctrl_addr;
                        remaining <= ctrl_len[15:4];          // 16B 単位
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
                            astate    <= A_XL_W;              // AXI-Lite 書込
                        end else if (ctrl_op == 2'd3) begin
                            astate    <= A_XL_R;              // AXI-Lite 読出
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
                // AR の前に XDMA S_AXI_B の rvalid 滞留ビートを drain する。
                // (rvalid が常時 1 のとき AR 直後の rready が古い完了を拾うのを防ぐ)
                A_RD_PRE: begin
                    // build12: build10 相当の best-effort 固定カウント排水。
                    // 8 連続アイドルで AR へ (無条件)。上限 tmo[TIMEOUT_BITS] で抜けても AR へ進む。
                    // drain_bad は monitor フラグのみ (status は変えない)。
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
                        astate    <= A_RD_FLUSH;   // 残り R ビートを捨ててチャネルを閉じる
                    end else tmo <= tmo + 1'b1;
                end

                // build11/build12: 読みタイムアウト後の後始末。rready=1 で残留ビートを消費し切る
                // (FIFO へは流さない)。rd_out が 0 になり、かつ 16 アイドルで完了。
                // tmo[16] で断念したとき: 1 拍でも排水していたら status=5 (protocol abort)、
                // 1 拍も来ていなければ status=1 のまま (素の no-completion: BME=0 等)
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
                        // build11: 残りの W ビートを wstrb=0 で WLAST まで流して平衡を保つ
                        status_a <= 8'd1;
                        abort_f  <= 1'b1;
                        tmo      <= {(TIMEOUT_BITS+1){1'b0}};
                        astate   <= A_WR_FIN;
                    end else tmo <= tmo + 1'b1;
                end

                // build11: W チャネル完結型 abort。AW は受諾済みなので、残りビートを
                // wvalid=1/wstrb=0 で beats_burst 個送り切り WLAST を出す。
                // 完了したら B 待ち (A_WR_B) へ。ここで停滞したら status=5。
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
                            // 中断済み: 残りバーストへ進まず、タイムアウト状態のまま終える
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
                        // B が来ない: 中断フラグがあれば通知経路も閉じられていない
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
                    // build12: カウンタ/フラグは monitor 専用 (dbg のみ)。status_a は書き換えない。
                    // 他の経路 (AXI-Lite レジスタ読み等) の status を DMA パスの状態で殺さない。
                    pend_snap <= rd_out[7:0];
                    if ((rd_out != 16'd0) || (wr_out != 16'd0)) imbal <= 1'b1;
                    ack_a  <= req_a2;
                    astate <= A_IDLE;
                end

                default: astate <= A_IDLE;
            endcase
        end
    end

    // status_a は ack トグルより先に確定し 2FF 遅延分のあいだ不変なので、
    // ack を観測した時点での直接読み出しは安全 (準静的クロシング)。
    assign status = status_a;

    assign dbg_state = astate;

endmodule
