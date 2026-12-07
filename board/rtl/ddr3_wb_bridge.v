`timescale 1ns / 1ps

// Wishbone bridge (VexRiscv caches, CPU clock domain, 100 MHz) -> one ddr3_arbiter port (ui_clk domain).
// From github.com/putnik47/arty35t-vexriscv (src/ddr3_wb_bridge.v), logic unchanged; it replaces ddr3_adapter
// of the PicoRV32 SoC: no cache of its own is needed, the core has an I-cache and a D-cache.
//
// What the core sends (DDR3 window 0x1000_0000, 256 MB, cached):
//   * cache line read: a burst (CTI = 010 ... 111), always from the start of the line. The bridge reads the
//     whole line, PKTS packets of 128 bits, all requests go to the arbiter back to back (several reads in
//     flight), and hands out one word per ACK. PKTS = 2: 32-byte lines (VexRiscv standard);
//   * single read (CTI = 000): the whole line is read as well (the core makes no uncached DDR3 accesses);
//   * word write (write-through D-cache): posted, ACK as soon as the request has been passed to the ui_clk
//     domain; one 128-bit packet with a byte mask. The next access waits until the previous transaction
//     has finished (busy), so the order is kept.
//
// busy goes out for a DMA engine's hold input (not used on this board).
// CDC: toggle synchronisers; tx_* and rd_buf are quasi-static: they change only while the other side does
// not read them.

module ddr3_wb_bridge #(
    parameter PKTS = 2              // 128-bit packets per line: 2 or 4
) (
    input  wire          clk,       // CPU clock domain
    input  wire          reset,     // active high

    input  wire          wb_cyc,
    input  wire          wb_stb,
    input  wire          wb_we,
    input  wire [29:0]   wb_adr,    // word address (byte address >> 2)
    input  wire [31:0]   wb_dat_w,
    input  wire [3:0]    wb_sel,
    input  wire [2:0]    wb_cti,
    output reg           wb_ack,
    output reg  [31:0]   wb_dat_r,

    output reg           busy,

    input  wire          ui_clk,
    input  wire          ui_rst,

    output reg           p_valid,
    input  wire          p_ready,
    output reg           p_write,
    output reg  [23:0]   p_line,
    output reg  [127:0]  p_wdata,
    output reg  [15:0]   p_wmask,
    input  wire          p_rsp_valid,
    input  wire [127:0]  p_rsp_data
);
    localparam WB = (PKTS == 4) ? 4 : 3;    // bits of the word number in the line
    localparam PB = WB - 2;                 // bits of the packet number in the line
    localparam BW = 26 - WB;                // bits of the line number (256 MB)
    // line number = wb_adr[25:WB] (wb_adr is a word address)
    wire [BW-1:0] blk   = wb_adr[25:WB];
    wire        req     = wb_cyc && wb_stb && !wb_ack;

    // ---------------------------------------------------------------
    // CPU clock domain
    // ---------------------------------------------------------------
    localparam C_IDLE = 2'd0, C_FETCH = 2'd1, C_SERVE = 2'd2;
    reg [1:0]   cs = C_IDLE;

    reg         start_tog = 1'b0;
    reg  [BW-1:0] tx_blk  = {BW{1'b0}};
    reg  [WB-1:0] tx_word = {WB{1'b0}};
    reg  [31:0] tx_wdata  = 32'h0;
    reg  [3:0]  tx_sel    = 4'h0;
    reg         tx_write  = 1'b0;

    reg  [BW-1:0] buf_blk = {BW{1'b0}};             // which line rd_buf holds
    reg  [PKTS*128-1:0] rd_buf = {PKTS*128{1'b0}};  // ui_clk domain, quasi-static at done
    reg         done_tog  = 1'b0;       // ui_clk domain

    reg d1 = 1'b0, d2 = 1'b0, d3 = 1'b0;
    always @(posedge clk) begin d1 <= done_tog; d2 <= d1; d3 <= d2; end
    wire done_pulse = d2 ^ d3;

    initial begin busy = 1'b0; wb_ack = 1'b0; wb_dat_r = 32'h0; end

    always @(posedge clk) begin
        wb_ack <= 1'b0;
        if (reset) begin
            cs   <= C_IDLE;
            busy <= 1'b0;
        end else begin
            if (done_pulse) busy <= 1'b0;

            case (cs)
                C_IDLE: if (req && (!busy || done_pulse)) begin
                    tx_blk    <= blk;
                    tx_word   <= wb_adr[WB-1:0];
                    tx_wdata  <= wb_dat_w;
                    tx_sel    <= wb_sel;
                    tx_write  <= wb_we;
                    start_tog <= ~start_tog;
                    busy      <= 1'b1;
                    if (wb_we) begin
                        wb_ack <= 1'b1;          // posted write
                    end else begin
                        buf_blk <= blk;
                        cs      <= C_FETCH;
                    end
                end

                C_FETCH: if (done_pulse) cs <= C_SERVE;

                // words of the line, one per ACK, while the burst stays in this line
                C_SERVE: begin
                    if (!wb_cyc) begin
                        cs <= C_IDLE;
                    end else if (req) begin
                        if (!wb_we && wb_adr[25:WB] == buf_blk) begin
                            wb_dat_r <= rd_buf[wb_adr[WB-1:0]*32 +: 32];
                            wb_ack   <= 1'b1;
                            if (wb_cti == 3'b111 || wb_cti == 3'b000) cs <= C_IDLE;
                        end else begin
                            cs <= C_IDLE;        // another access: start again
                        end
                    end
                end

                default: cs <= C_IDLE;
            endcase
        end
    end

    // ---------------------------------------------------------------
    // ui_clk domain
    // ---------------------------------------------------------------
    reg s1 = 1'b0, s2 = 1'b0, last_seen = 1'b0;
    always @(posedge ui_clk) begin s1 <= start_tog; s2 <= s1; end
    wire pending = (s2 != last_seen);

    localparam U_IDLE = 2'd0, U_REQ = 2'd1, U_RSP = 2'd2, U_DONE = 2'd3;
    reg [1:0] us = U_IDLE;
    reg [PB-1:0] nreq = {PB{1'b0}};   // number of the last requested packet
    reg [PB-1:0] nrsp = {PB{1'b0}};   // number of the next expected response

    always @(posedge ui_clk) begin
        if (ui_rst) begin
            us      <= U_IDLE;
            p_valid <= 1'b0;
        end else begin
            case (us)
                U_IDLE: if (pending) begin
                    last_seen <= s2;
                    p_valid   <= 1'b1;
                    p_write   <= tx_write;
                    nreq      <= {PB{1'b0}};
                    nrsp      <= {PB{1'b0}};
                    if (tx_write) begin
                        p_line  <= {tx_blk, tx_word[WB-1:2]};
                        p_wdata <= {4{tx_wdata}};
                        p_wmask <= 16'hFFFF;
                        p_wmask[tx_word[1:0]*4 +: 4] <= ~tx_sel;
                    end else begin
                        p_line  <= {tx_blk, {PB{1'b0}}};
                    end
                    us <= U_REQ;
                end

                U_REQ: if (p_ready) begin
                    if (p_write) begin
                        p_valid <= 1'b0;
                        us      <= U_DONE;
                    end else if (nreq != PKTS - 1) begin
                        p_line <= {tx_blk, nreq + 1'b1};   // next packet of the line, right away
                        nreq   <= nreq + 1'b1;
                    end else begin
                        p_valid <= 1'b0;
                        us      <= U_RSP;
                    end
                end

                U_RSP: ;
                U_DONE: begin
                    done_tog <= ~done_tog;
                    us       <= U_IDLE;
                end
            endcase

            // read responses come in order: packet 0, 1, ...
            if (p_rsp_valid) begin
                rd_buf[nrsp*128 +: 128] <= p_rsp_data;
                nrsp <= nrsp + 1'b1;
                if (nrsp == PKTS - 1) us <= U_DONE;
            end
        end
    end

endmodule
