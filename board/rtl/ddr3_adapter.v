`timescale 1ns / 1ps

// Bridge PicoRV32 -> port 0 of ddr3_arbiter with a small cache.
//
// Cache (CPU domain, CLK100MHZ: a hit does NOT cross the clock domains):
//   * direct-mapped, 2^IDX lines of 16 bytes (= one 128-bit DDR3 packet),
//     256 lines = 4 KB by default; data in BRAM (4 banks of 32 bits with
//     byte writes), tags in BRAM, valid bits in flip-flops so the whole
//     cache can be invalidated in one cycle;
//   * read: a hit answers 2 cycles after mem_valid; on a miss the whole
//     packet is read from DDR3, put into the cache, and the CPU gets its word;
//   * write: write-through, no allocate. If the line is cached it is
//     updated by wstrb; the write ALWAYS goes to DDR3. Writes are posted:
//     the CPU gets ready as soon as the request is handed to the ui_clk
//     domain and does not wait for the arbiter. The next miss or write
//     waits until the previous transaction has left (busy), so the order of
//     CPU accesses to DDR3 is kept;
//   * coherency with the DMA: inv_all (a pulse) clears all valid bits.
//     ddr3_dma sends it at the end of every operation and on a software
//     command. If inv_all arrives while a line is being filled, the word is
//     given to the CPU but the line is NOT marked valid (it may have been
//     read before the DMA write);
//   * busy goes out so the DMA does not start while a posted CPU write has
//     not yet reached the arbiter.
//
// Address mapping: a 256 MB window from DDR3_BASE. mem_addr[3:2] is the word
// in the packet, mem_addr[27:4] the packet number (line); of these,
// [IDX+3:4] is the cache index and [27:IDX+4] the tag. The arbiter converts
// line -> app_addr.
//
// CDC: toggle synchronizer. The tx_* fields are quasi-static: they change
// only while busy=0.
module ddr3_adapter #(
    parameter [31:0] DDR3_BASE = 32'h1000_0000,
    parameter integer IDX      = 8            // 2^IDX cache lines
) (
    input  wire        clk,       // CLK100MHZ, CPU domain
    input  wire        resetn,

    input  wire        mem_valid,
    input  wire [31:0] mem_addr,
    input  wire [31:0] mem_wdata,
    input  wire [3:0]  mem_wstrb,
    output wire        mem_ready,
    output wire [31:0] mem_rdata,

    input  wire        inv_all,     // pulse: invalidate the whole cache
    output reg         busy,        // a CPU transaction in the ui_clk domain is not finished yet
    output reg  [31:0] hit_cnt,
    output reg  [31:0] miss_cnt,

    input  wire          ui_clk,
    input  wire          ui_clk_sync_rst,

    output reg           p_valid,
    input  wire          p_ready,
    output reg           p_write,
    output reg  [23:0]   p_line,
    output reg  [127:0]  p_wdata,
    output reg  [15:0]   p_wmask,
    input  wire          p_rsp_valid,
    input  wire [127:0]  p_rsp_data
);

    localparam integer LINES = 1 << IDX;
    localparam integer TAGW  = 24 - IDX;

    wire ddr3_sel = mem_valid && (mem_addr[31:28] == DDR3_BASE[31:28]);

    // ---------------------------------------------------------------
    // Cache memory
    // ---------------------------------------------------------------
    reg [31:0]     d0 [0:LINES-1];
    reg [31:0]     d1 [0:LINES-1];
    reg [31:0]     d2 [0:LINES-1];
    reg [31:0]     d3 [0:LINES-1];
    reg [TAGW-1:0] tag_ram [0:LINES-1];
    reg [LINES-1:0] valid = {LINES{1'b0}};

    // read port: address straight from the bus (in the mem_valid cycle), output in C_LOOK
    wire [IDX-1:0] r_idx = mem_addr[IDX+3:4];
    reg  [31:0]    q0, q1, q2, q3;
    reg  [TAGW-1:0] tag_q;
    reg             valid_q;

    // write port
    reg  [IDX-1:0] w_idx;
    reg  [3:0]     w_lane_en;      // which 32-bit words are written
    reg  [3:0]     w_be;           // bytes inside the word
    reg  [127:0]   w_data;
    reg            w_tag_en;
    reg  [TAGW-1:0] w_tag;

    integer b;
    always @(posedge clk) begin
        for (b = 0; b < 4; b = b + 1) begin
            if (w_lane_en[0] && w_be[b]) d0[w_idx][b*8 +: 8] <= w_data[ 0 + b*8 +: 8];
            if (w_lane_en[1] && w_be[b]) d1[w_idx][b*8 +: 8] <= w_data[32 + b*8 +: 8];
            if (w_lane_en[2] && w_be[b]) d2[w_idx][b*8 +: 8] <= w_data[64 + b*8 +: 8];
            if (w_lane_en[3] && w_be[b]) d3[w_idx][b*8 +: 8] <= w_data[96 + b*8 +: 8];
        end
        if (w_tag_en) tag_ram[w_idx] <= w_tag;

        q0 <= d0[r_idx];
        q1 <= d1[r_idx];
        q2 <= d2[r_idx];
        q3 <= d3[r_idx];
        tag_q <= tag_ram[r_idx];
    end

    // ---------------------------------------------------------------
    // CPU domain: cache FSM
    // ---------------------------------------------------------------
    localparam C_IDLE = 3'd0, C_LOOK = 3'd1, C_WWAIT = 3'd2, C_MWAIT = 3'd3, C_FILL = 3'd4;
    reg [2:0]  cs = C_IDLE;

    reg [23:0] lat_line  = 24'h0;
    reg [1:0]  lat_lane  = 2'h0;
    reg [31:0] lat_wdata = 32'h0;
    reg [3:0]  lat_wstrb = 4'h0;
    wire       lat_write = |lat_wstrb;
    wire [IDX-1:0]  lat_idx = lat_line[IDX-1:0];
    wire [TAGW-1:0] lat_tag = lat_line[23:IDX];

    // transaction to the ui_clk domain (quasi-static while busy)
    reg         start_tog = 1'b0;
    reg  [23:0] tx_line   = 24'h0;
    reg  [1:0]  tx_lane   = 2'h0;
    reg  [31:0] tx_wdata  = 32'h0;
    reg  [3:0]  tx_wstrb  = 4'h0;
    reg         tx_write  = 1'b0;

    reg         poison      = 1'b0;
    reg  [31:0] rdata_reg   = 32'h0;
    reg         mem_ready_r = 1'b0;

    reg          done_toggle = 1'b0;   // ui_clk domain
    reg  [127:0] rd_line     = 128'h0; // ui_clk domain, quasi-static by done

    reg d_ff1=1'b0, d_ff2=1'b0, d_ff2_d=1'b0;
    always @(posedge clk) begin
        d_ff1   <= done_toggle;
        d_ff2   <= d_ff1;
        d_ff2_d <= d_ff2;
    end
    wire done_pulse = d_ff2 ^ d_ff2_d;

    wire hit = valid_q && (tag_q == lat_tag);
    reg [31:0] q_lane;
    always @* begin
        case (lat_lane)
            2'd0: q_lane = q0;
            2'd1: q_lane = q1;
            2'd2: q_lane = q2;
            default: q_lane = q3;
        endcase
    end

    initial begin busy = 1'b0; hit_cnt = 32'h0; miss_cnt = 32'h0; end

    always @(posedge clk) begin
        mem_ready_r <= 1'b0;
        w_lane_en   <= 4'h0;
        w_tag_en    <= 1'b0;
        valid_q     <= valid[r_idx];

        if (!resetn) begin
            cs       <= C_IDLE;
            busy     <= 1'b0;
            valid    <= {LINES{1'b0}};
            hit_cnt  <= 32'h0;
            miss_cnt <= 32'h0;
        end else begin
            if (done_pulse) busy <= 1'b0;

            case (cs)
                C_IDLE: if (ddr3_sel && !mem_ready_r) begin
                    lat_line  <= mem_addr[27:4];
                    lat_lane  <= mem_addr[3:2];
                    lat_wdata <= mem_wdata;
                    lat_wstrb <= mem_wstrb;
                    cs        <= C_LOOK;
                end

                C_LOOK: begin
                    if (lat_write) begin
                        if (hit) begin
                            w_idx     <= lat_idx;
                            w_lane_en <= 4'b0001 << lat_lane;
                            w_be      <= lat_wstrb;
                            w_data    <= {4{lat_wdata}};
                        end
                        if (!busy || done_pulse) begin
                            tx_line  <= lat_line;  tx_lane  <= lat_lane;
                            tx_wdata <= lat_wdata; tx_wstrb <= lat_wstrb;
                            tx_write <= 1'b1;
                            start_tog   <= ~start_tog;
                            busy        <= 1'b1;
                            mem_ready_r <= 1'b1;
                            cs          <= C_IDLE;
                        end else
                            cs <= C_WWAIT;
                    end else if (hit) begin
                        rdata_reg   <= q_lane;
                        mem_ready_r <= 1'b1;
                        hit_cnt     <= hit_cnt + 1'b1;
                        cs          <= C_IDLE;
                    end else begin
                        miss_cnt <= miss_cnt + 1'b1;
                        cs       <= C_MWAIT;
                    end
                end

                C_WWAIT: if (!busy || done_pulse) begin
                    tx_line  <= lat_line;  tx_lane  <= lat_lane;
                    tx_wdata <= lat_wdata; tx_wstrb <= lat_wstrb;
                    tx_write <= 1'b1;
                    start_tog   <= ~start_tog;
                    busy        <= 1'b1;
                    mem_ready_r <= 1'b1;
                    cs          <= C_IDLE;
                end

                C_MWAIT: if (!busy || done_pulse) begin
                    tx_line   <= lat_line;
                    tx_lane   <= lat_lane;
                    tx_wstrb  <= 4'h0;
                    tx_write  <= 1'b0;
                    start_tog <= ~start_tog;
                    busy      <= 1'b1;
                    poison    <= 1'b0;
                    cs        <= C_FILL;
                end

                C_FILL: if (done_pulse) begin
                    w_idx     <= lat_idx;
                    w_lane_en <= 4'b1111;
                    w_be      <= 4'b1111;
                    w_data    <= rd_line;
                    w_tag_en  <= 1'b1;
                    w_tag     <= lat_tag;
                    if (!poison && !inv_all) valid[lat_idx] <= 1'b1;
                    rdata_reg   <= rd_line[lat_lane*32 +: 32];
                    mem_ready_r <= 1'b1;
                    cs          <= C_IDLE;
                end

                default: cs <= C_IDLE;
            endcase

            if (inv_all) begin
                valid <= {LINES{1'b0}};
                if (cs == C_FILL) poison <= 1'b1;
            end
        end
    end

    assign mem_ready = mem_ready_r;
    assign mem_rdata = rdata_reg;

    // ---------------------------------------------------------------
    // ui_clk domain: request to the arbiter
    // ---------------------------------------------------------------
    reg s_ff1=1'b0, s_ff2=1'b0;
    always @(posedge ui_clk) begin
        s_ff1 <= start_tog;
        s_ff2 <= s_ff1;
    end
    reg last_seen_tog = 1'b0;
    wire req_pending = (s_ff2 != last_seen_tog);

    localparam S_IDLE = 2'd0, S_REQ = 2'd1, S_RWAIT = 2'd2, S_DONE = 2'd3;
    reg [1:0] state = S_IDLE;

    always @(posedge ui_clk) begin
        if (ui_clk_sync_rst) begin
            state   <= S_IDLE;
            p_valid <= 1'b0;
        end else begin
            case (state)
                S_IDLE: if (req_pending) begin
                    last_seen_tog <= s_ff2;
                    p_valid <= 1'b1;
                    p_write <= tx_write;
                    p_line  <= tx_line;
                    p_wdata <= {tx_wdata, tx_wdata, tx_wdata, tx_wdata};
                    p_wmask <= 16'hFFFF;
                    case (tx_lane)
                        2'd0: p_wmask[3:0]   <= ~tx_wstrb;
                        2'd1: p_wmask[7:4]   <= ~tx_wstrb;
                        2'd2: p_wmask[11:8]  <= ~tx_wstrb;
                        2'd3: p_wmask[15:12] <= ~tx_wstrb;
                    endcase
                    state <= S_REQ;
                end

                S_REQ: if (p_ready) begin
                    p_valid <= 1'b0;
                    state   <= p_write ? S_DONE : S_RWAIT;
                end

                S_RWAIT: if (p_rsp_valid) begin
                    rd_line <= p_rsp_data;
                    state   <= S_DONE;
                end

                S_DONE: begin
                    done_toggle <= ~done_toggle;
                    state       <= S_IDLE;
                end
            endcase
        end
    end

endmodule
