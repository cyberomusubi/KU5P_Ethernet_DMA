// ============================================================================
// cmd_engine_v2.v -- Ethernet command <-> DMA bridge control (125MHz local clk)
//
// Frame (EtherType 0xCAFE, payload follows the 14B header):
//   req : CA FE <op> <flags> addr[63:0] len[15:0] [data]
//         op 01=READ 02=WRITE 03=REG_WRITE(XDMA AXI-Lite) 04=REG_READ
//   rsp : CA FE <11=READ 12=WRITE 13=REG_WRITE 14=REG_READ> <status>
//         addr[63:0] len[15:0] [read data]
//
//   len   : 0 is treated as 16 / transfer rounded to a multiple of 16 / capped at MAX_LEN(1024)
//   addr  : 16-byte alignment required (low 4 bits ignored)
//   the request source MAC is captured and used as the response destination
// ============================================================================
module cmd_engine_v2 #(
    parameter ETH_DATA_WIDTH    = 8,
    parameter AXI_ADDR_WIDTH    = 32,
    parameter BUF_BYTES         = 2048,
    parameter MAX_LEN           = 1024,
    parameter CMD_TIMEOUT_BITS  = 25
)(
    input  wire                        clk,
    input  wire                        rst,

    input  wire [ETH_DATA_WIDTH-1:0]   rx_tdata,
    input  wire                        rx_tvalid,
    output wire                        rx_tready,
    input  wire                        rx_tlast,

    output wire [ETH_DATA_WIDTH-1:0]   tx_tdata,
    output wire                        tx_tvalid,
    input  wire                        tx_tready,
    output wire                        tx_tlast,

    output reg                         req_tgl,
    input  wire                        ack_tgl,
    output wire [AXI_ADDR_WIDTH-1:0]   ctrl_addr,
    output wire [15:0]                 ctrl_len,
    output wire                        ctrl_write,
    output wire [1:0]                  ctrl_op,
    input  wire [7:0]                  status,
    output wire                        flush,

    output wire [127:0]                wd_tdata,
    output wire                        wd_tvalid,
    input  wire                        wd_tready,

    input  wire [127:0]                rd_tdata,
    input  wire                        rd_tvalid,
    output wire                        rd_tready,

    output wire [7:0]                  dbg_state
);

    localparam [3:0]
        S_IDLE   = 4'd0,
        S_RX     = 4'd1,
        S_DEC    = 4'd2,
        S_WPREP  = 4'd3,
        S_WPUSH  = 4'd4,
        S_START  = 4'd5,
        S_WAIT   = 4'd6,
        S_DRAIN  = 4'd7,
        S_TXH    = 4'd8,
        S_TXD    = 4'd9,
        S_TXP    = 4'd10,
        S_TXE    = 4'd11,
        S_FLUSH  = 4'd12;

    reg [3:0]  state;
    reg [10:0] bcnt;
    reg [7:0]  rxbuf [0:BUF_BYTES-1];
    reg [7:0]  fbuf  [0:31];
    reg [47:0] req_src;

    reg [63:0] r_addr64;
    reg [15:0] r_len;          // transfer byte count (multiple of 16)
    reg [6:0]  r_nbeats;
    reg        r_write;
    reg [1:0]  r_op;           // 0=mem read, 1=mem write, 2=axil write, 3=axil read
    reg [7:0]  r_status;
    reg [15:0] r_datalen;      // data length carried in the response

    // ---------------- RX ----------------
    assign rx_tready = (state == S_RX);

    // ---------------- buffer readout ----------------
    reg  [10:0] raddr;
    wire [7:0]  rdbyte = rxbuf[raddr[10:0]];

    // fields for DEC
    wire [7:0]  op_w   = fbuf[2];
    wire [63:0] adr_w  = {fbuf[4],fbuf[5],fbuf[6],fbuf[7],fbuf[8],fbuf[9],fbuf[10],fbuf[11]};
    wire [15:0] len_w  = {fbuf[12], fbuf[13]};
    wire [15:0] len_cl = (len_w == 16'd0) ? 16'd16 :
                         (len_w > MAX_LEN)  ? MAX_LEN[15:0] : {len_w[15:4], 4'b0000} + ((len_w[3:0] != 4'd0) ? 16'd16 : 16'd0);
    wire [15:0] nb_w   = (len_cl + 16'd15) >> 4;

    // ---------------- write buffer assembly ----------------
    reg [127:0] wd_hold;
    reg [15:0]  wbeat;
    reg [3:0]   wbc;

    assign wd_tdata  = wd_hold;
    assign wd_tvalid = (state == S_WPUSH);

    // ---------------- read data output ----------------
    reg [127:0] tx_hold;
    reg         have_beat;
    reg [15:0]  tbeat;
    reg [3:0]   tbc;

    assign rd_tready = ((state == S_TXD) && !have_beat) || (state == S_DRAIN);
    assign flush = (state == S_FLUSH);

    // ---------------- TX ----------------
    reg [5:0]  hidx;
    reg [10:0] txn;            // bytes sent so far
    reg [7:0]  rsp_type;

    wire [10:0] total_len = 11'd14 + 11'd14 + r_datalen[10:0];
    wire [10:0] last_idx  = (total_len < 11'd60) ? 11'd59 : (total_len - 11'd1);

    reg [7:0] tx_byte;
    always @* begin
        tx_byte = 8'd0;
        if (state == S_TXH) begin
            case (hidx)
                6'd0:  tx_byte = req_src[47:40];
                6'd1:  tx_byte = req_src[39:32];
                6'd2:  tx_byte = req_src[31:24];
                6'd3:  tx_byte = req_src[23:16];
                6'd4:  tx_byte = req_src[15:8];
                6'd5:  tx_byte = req_src[7:0];
                6'd6:  tx_byte = 8'h00;
                6'd7:  tx_byte = 8'h11;
                6'd8:  tx_byte = 8'h22;
                6'd9:  tx_byte = 8'h33;
                6'd10: tx_byte = 8'h44;
                6'd11: tx_byte = 8'h55;
                6'd12: tx_byte = 8'hCA;
                6'd13: tx_byte = 8'hFE;
                6'd14: tx_byte = 8'hCA;
                6'd15: tx_byte = 8'hFE;
                6'd16: tx_byte = rsp_type;
                6'd17: tx_byte = r_status;
                6'd18: tx_byte = r_addr64[63:56];
                6'd19: tx_byte = r_addr64[55:48];
                6'd20: tx_byte = r_addr64[47:40];
                6'd21: tx_byte = r_addr64[39:32];
                6'd22: tx_byte = r_addr64[31:24];
                6'd23: tx_byte = r_addr64[23:16];
                6'd24: tx_byte = r_addr64[15:8];
                6'd25: tx_byte = r_addr64[7:0];
                6'd26: tx_byte = r_datalen[15:8];
                6'd27: tx_byte = r_datalen[7:0];
                default: tx_byte = 8'd0;
            endcase
        end else if (state == S_TXD) begin
            tx_byte = tx_hold[8*tbc +: 8];
        end else begin
            tx_byte = 8'd0;
        end
    end

    assign tx_tvalid = (state == S_TXH) || ((state == S_TXD) && have_beat) || (state == S_TXP);
    assign tx_tdata  = tx_byte;
    assign tx_tlast  = tx_tvalid && (txn == last_idx);

    // ---------------- bridge control ----------------
    // REG ops (r_op[1]=1) need 4B-granular addresses, so they are not masked
    assign ctrl_addr  = r_op[1] ? r_addr64[AXI_ADDR_WIDTH-1:0]
                                : (r_addr64[AXI_ADDR_WIDTH-1:0] & ~32'hF);
    assign ctrl_len   = r_len;
    assign ctrl_write = r_write;
    assign ctrl_op    = r_op;

    // ---------------- timeout (waiting for ack) ----------------
    reg [CMD_TIMEOUT_BITS:0] ctmo;
    reg [3:0] fcnt;
    reg [11:0] dnbeats;        // build11: beats discarded in S_DRAIN (capped)
    reg ack_s1, ack_s2;
    always @(posedge clk or posedge rst) begin
        if (rst) begin ack_s1 <= 1'b0; ack_s2 <= 1'b0; end
        else     begin ack_s1 <= ack_tgl; ack_s2 <= ack_s1; end
    end

    // ---------------- main FSM ----------------
    always @(posedge clk or posedge rst) begin
        if (rst) begin
            state      <= S_IDLE;
            bcnt       <= 11'd0;
            req_src    <= 48'd0;
            r_addr64   <= 64'd0;
            r_len      <= 16'd0;
            r_nbeats   <= 7'd0;
            r_write    <= 1'b0;
            r_op       <= 2'd0;
            r_status   <= 8'd0;
            r_datalen  <= 16'd0;
            raddr      <= 11'd0;
            wd_hold    <= 128'd0;
            wbeat      <= 16'd0;
            wbc        <= 4'd0;
            tx_hold    <= 128'd0;
            have_beat  <= 1'b0;
            tbeat      <= 16'd0;
            tbc        <= 4'd0;
            hidx       <= 6'd0;
            txn        <= 11'd0;
            rsp_type   <= 8'h11;
            req_tgl    <= 1'b0;
            ctmo       <= {(CMD_TIMEOUT_BITS+1){1'b0}};
            fcnt       <= 4'd0;
            dnbeats    <= 12'd0;
        end else begin
            case (state)
                // ------------------------------------------------
                S_IDLE: begin
                    tx_hold   <= 128'd0;
                    have_beat <= 1'b0;
                    req_src   <= 48'd0;
                    if (rx_tvalid) begin
                        bcnt  <= 11'd0;
                        state <= S_RX;
                    end
                end

                // ------------------------------------------------
                S_RX: begin
                    if (rx_tvalid) begin
                        if (bcnt >= 11'd6 && bcnt < 11'd12)
                            req_src <= {req_src[39:0], rx_tdata};
                        if (bcnt >= 11'd14) begin
                            rxbuf[bcnt - 11'd14] <= rx_tdata;
                            if (bcnt < 11'd46) fbuf[bcnt - 11'd14] <= rx_tdata;
                        end
                        bcnt <= bcnt + 11'd1;
                        if (rx_tlast) state <= S_DEC;
                    end
                end

                // ------------------------------------------------
                S_DEC: begin
                    if (fbuf[0] == 8'hCA && fbuf[1] == 8'hFE &&
                        (op_w == 8'h01 || op_w == 8'h02 ||
                         op_w == 8'h03 || op_w == 8'h04)) begin
                        r_addr64  <= adr_w;
                        r_len     <= (op_w == 8'h03 || op_w == 8'h04) ? 16'd16 : len_cl;
                        r_nbeats  <= (op_w == 8'h03 || op_w == 8'h04) ? 7'd1  : nb_w[6:0];
                        r_write   <= (op_w == 8'h02) || (op_w == 8'h03);
                        r_op      <= (op_w == 8'h01) ? 2'd0 :
                                     (op_w == 8'h02) ? 2'd1 :
                                     (op_w == 8'h03) ? 2'd2 : 2'd3;
                        r_status  <= 8'd0;
                        r_datalen <= 16'd0;
                        rsp_type  <= (op_w == 8'h01) ? 8'h11 :
                                     (op_w == 8'h02) ? 8'h12 :
                                     (op_w == 8'h03) ? 8'h13 : 8'h14;
                        wbeat     <= 16'd0;
                        wbc       <= 4'd0;
                        tbeat     <= 16'd0;
                        tbc       <= 4'd0;
                        raddr     <= 11'd14;
                        ctmo      <= {(CMD_TIMEOUT_BITS+1){1'b0}};
                        if (op_w == 8'h02 || op_w == 8'h03) state <= S_WPREP;
                        else                                state <= S_START;
                    end else begin
                        state <= S_IDLE;
                    end
                end

                // ------------------------------------------------
                S_WPREP: begin
                    // +1: first byte to read next cycle (wbc is the byte index finished on this clock)
                    raddr[10:0]        <= 11'd14 + {wbeat[5:0], 4'b0000} + {7'd0, wbc} + 11'd1;
                    wd_hold[8*wbc +: 8] <= rdbyte;
                    if (wbc == 4'd15) begin
                        wbc   <= 4'd0;
                        state <= S_WPUSH;
                    end else begin
                        wbc <= wbc + 4'd1;
                    end
                end

                S_WPUSH: begin
                    if (wd_tready) begin
                        if (wbeat + 16'd1 == {9'd0, r_nbeats}) begin
                            state <= S_START;
                        end else begin
                            wbeat <= wbeat + 16'd1;
                            raddr <= 11'd14 + {(wbeat[5:0] + 6'd1), 4'b0000};
                            state <= S_WPREP;
                        end
                    end else if (ctmo[CMD_TIMEOUT_BITS]) begin
                        // build11: the wd FIFO is not draining (capacity/stall) -> abort while the W channel
                        // is still incomplete. Flush the FIFO and answer with status=5 (protocol abort).
                        // req_tgl has not toggled, so the bridge side never started.
                        r_status  <= 8'd5;
                        r_datalen <= 16'd0;
                        fcnt      <= 4'd4;         // hold flush for 5 clocks
                        hidx      <= 6'd0;
                        txn       <= 11'd0;
                        state     <= S_FLUSH;
                    end else ctmo <= ctmo + 1'b1;
                end

                // ------------------------------------------------
                S_START: begin
                    req_tgl <= ~req_tgl;
                    ctmo    <= {(CMD_TIMEOUT_BITS+1){1'b0}};
                    state   <= S_WAIT;
                end

                S_WAIT: begin
                    if (ack_s2 == req_tgl) begin
                        r_status <= status;
                        hidx     <= 6'd0;
                        txn      <= 11'd0;
                        ctmo     <= {(CMD_TIMEOUT_BITS+1){1'b0}};
                        if (!r_write && status == 8'd0) begin
                            r_datalen <= r_len;
                            state     <= S_TXH;
                        end else begin
                            r_datalen <= 16'd0;
                            dnbeats   <= 12'd0;     // build11: start monitoring the drained-beat cap
                            state     <= S_DRAIN;   // discard remaining data, then respond
                        end
                    end else if (ctmo[CMD_TIMEOUT_BITS]) begin
                        // the bridge is not being clocked (PCIe link down, etc.)
                        r_status  <= 8'd2;
                        r_datalen <= 16'd0;
                        req_tgl   <= ack_s2;      // cancel the incomplete request
                        fcnt      <= 4'd8;
                        hidx      <= 6'd0;
                        txn       <= 11'd0;
                        state     <= S_FLUSH;
                    end else begin
                        ctmo <= ctmo + 1'b1;
                    end
                end

                // ------------------------------------------------
                S_DRAIN: begin
                    // build11: wait up to 32 idle clocks for the next beat; stop after 2048 beats total
                    if (rd_tvalid) begin
                        ctmo    <= {(CMD_TIMEOUT_BITS+1){1'b0}};
                        dnbeats <= dnbeats + 12'd1;
                        if (dnbeats == 12'd2047) begin
                            hidx  <= 6'd0;
                            txn   <= 11'd0;
                            state <= S_TXH;
                        end
                    end else if (ctmo[7:0] == 8'd32) begin
                        hidx  <= 6'd0;
                        txn   <= 11'd0;
                        state <= S_TXH;
                    end else begin
                        ctmo <= ctmo + 1'b1;
                    end
                end

                S_FLUSH: begin
                    if (fcnt == 4'd0) begin
                        hidx  <= 6'd0;
                        txn   <= 11'd0;
                        state <= S_TXH;
                    end else begin
                        fcnt <= fcnt - 4'd1;
                    end
                end

                // ------------------------------------------------
                S_TXH: begin
                    if (tx_tready) begin
                        txn <= txn + 11'd1;
                        if (hidx == 6'd27) begin
                            if (r_datalen != 16'd0) begin
                                tbeat     <= 16'd0;
                                tbc       <= 4'd0;
                                have_beat <= 1'b0;
                                state     <= S_TXD;
                            end else begin
                                state     <= S_TXP;
                            end
                        end else begin
                            hidx <= hidx + 6'd1;
                        end
                    end
                end

                S_TXD: begin
                    if (!have_beat) begin
                        if (rd_tvalid) begin
                            tx_hold   <= rd_tdata;
                            have_beat <= 1'b1;
                        end
                    end else if (tx_tready) begin
                        txn <= txn + 11'd1;
                        if (tbc == 4'd15) begin
                            tbc  <= 4'd0;
                            have_beat <= 1'b0;
                            if (tbeat + 16'd1 == {9'd0, r_nbeats}) begin
                                if (total_len < 11'd60) state <= S_TXP;
                                else                    state <= S_TXE;
                            end else begin
                                tbeat <= tbeat + 16'd1;
                            end
                        end else begin
                            tbc <= tbc + 4'd1;
                        end
                    end
                end

                S_TXP: begin
                    if (tx_tready) begin
                        txn <= txn + 11'd1;
                        if (txn == 11'd59) state <= S_TXE;
                    end
                end

                S_TXE: begin
                    state <= S_IDLE;
                end

                default: state <= S_IDLE;
            endcase
        end
    end

    assign dbg_state = {4'd0, state};

endmodule
