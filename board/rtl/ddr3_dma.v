`timescale 1ns / 1ps

// Hardware DDR3 traffic generator, the second master of ddr3_arbiter. In
// spirit it is the bandwidth monitor and scoreboard of the HSSDRC testbench,
// but in hardware: the CPU sets the region, pattern and pipeline depth, the
// engine streams 128-bit packets and measures the time in ui_clk cycles.
//
//   FILL  - write LEN packets with the pattern pat(line, SEED);
//   CHECK - read LEN packets, compare with the pattern, count the
//           errors (in packets) and keep the address of the first one.
//
// MAXOUT limits the number of reads in flight (1..32): MAXOUT=1 behaves
// like a simple adapter (request, wait for the answer, next request),
// MAXOUT=32 is the full pipeline. Comparing CYCLES shows the gain directly.
//
// Pattern of word k (0..3) of packet line, i.e. of the CPU address
// DDR3_BASE + line*16 + k*4:   word = SEED ^ {k[1:0], 6'h2A, line[23:0]}
// Unique for every address, so it catches address aliasing.
//
// Registers (CPU, base 0x0300_0000):
//   0x00 CTRL    write: [0]=start, [1]=op (0 FILL, 1 CHECK)
//                read:  [0]=busy, [1]=done (since the last start)
//   0x04 ADDR    start byte address (inside the DDR3 window, 16-byte aligned)
//   0x08 LEN     number of 16-byte packets
//   0x0C SEED
//   0x10 MAXOUT  1..32
//   0x14 ERRORS  (r) packets with errors
//   0x18 CYCLES  (r) ui_clk cycles from start to the last event
//   0x1C FIRST   (r) CPU address of the first bad packet (0xFFFFFFFF: none)
//   0x20 C_HITS  (r) CPU cache hits (ddr3_adapter), counter since reset
//   0x24 C_MISS  (r) CPU cache misses
// CTRL write [2]=1 invalidates the CPU cache (inv_all). The cache is also
// invalidated at the end of every DMA operation. Start waits (the bus is
// held) until a posted CPU write (hold = adapter busy) has reached the
// arbiter. While busy=1, writes to the parameter registers are ignored (they
// are quasi-static for the ui_clk domain).
module ddr3_dma #(
    parameter [31:0] BASE = 32'h0300_0000
) (
    input  wire        clk,       // CLK100MHZ
    input  wire        resetn,

    input  wire        mem_valid,
    input  wire [31:0] mem_addr,
    input  wire [31:0] mem_wdata,
    input  wire [3:0]  mem_wstrb,
    output reg         mem_ready,
    output reg  [31:0] mem_rdata,

    input  wire        hold,        // ddr3_adapter.busy
    output reg         inv_all = 1'b0, // pulse: invalidate the CPU cache
    input  wire [31:0] c_hits,
    input  wire [31:0] c_miss,

    input  wire          ui_clk,
    input  wire          ui_clk_sync_rst,

    output wire          p_valid,
    input  wire          p_ready,
    output wire          p_write,
    output wire [23:0]   p_line,
    output wire [127:0]  p_wdata,
    output wire [15:0]   p_wmask,
    input  wire          p_rsp_valid,
    input  wire [127:0]  p_rsp_data
);

    function [127:0] pat;
        input [23:0] line;
        input [31:0] seed;
        begin
            pat = { seed ^ {2'd3, 6'h2A, line},
                    seed ^ {2'd2, 6'h2A, line},
                    seed ^ {2'd1, 6'h2A, line},
                    seed ^ {2'd0, 6'h2A, line} };
        end
    endfunction

    // ---------------------------------------------------------------
    // CPU domain: registers
    // ---------------------------------------------------------------
    wire       sel = mem_valid && (mem_addr[31:8] == BASE[31:8]);
    wire [3:0] ra  = mem_addr[5:2];
    wire       wr  = |mem_wstrb;

    reg [23:0] r_line   = 24'h0;
    reg [23:0] r_len    = 24'h0;
    reg [31:0] r_seed   = 32'h0;
    reg [5:0]  r_maxout = 6'd1;
    reg        r_op     = 1'b0;
    reg        busy     = 1'b0;
    reg        done     = 1'b0;
    reg        start_tog = 1'b0;
    reg [31:0] res_err  = 32'h0, res_cyc = 32'h0, res_first = 32'h0;
    // start while a CPU write is pending: hold the bus until hold drops
    wire       stall = sel && wr && (ra == 4'd0) && mem_wdata[0] && !busy && hold;

    // results from the ui_clk domain (quasi-static by the time of done)
    reg [31:0] u_err = 32'h0, u_cyc = 32'h0;
    reg [23:0] u_first = 24'h0;
    reg        u_has_err = 1'b0;
    reg        done_tog = 1'b0;

    reg d1=1'b0, d2=1'b0, d3=1'b0;
    always @(posedge clk) begin d1 <= done_tog; d2 <= d1; d3 <= d2; end
    wire done_pulse = d2 ^ d3;

    always @(posedge clk) begin
        mem_ready <= sel && !mem_ready && !stall;
        inv_all   <= 1'b0;
        if (!resetn) begin
            busy <= 1'b0;
            done <= 1'b0;
        end else begin
            if (sel && !mem_ready && wr && !stall && (ra == 4'd0) && mem_wdata[2])
                inv_all <= 1'b1;
            if (sel && !mem_ready && wr && !busy && !stall) begin
                case (ra)
                    4'd0: if (mem_wdata[0]) begin
                              r_op      <= mem_wdata[1];
                              busy      <= 1'b1;
                              done      <= 1'b0;
                              start_tog <= ~start_tog;
                          end
                    4'd1: r_line   <= mem_wdata[27:4];
                    4'd2: r_len    <= mem_wdata[23:0];
                    4'd3: r_seed   <= mem_wdata;
                    4'd4: r_maxout <= (mem_wdata[5:0] == 0) ? 6'd1 :
                                      (mem_wdata[31:5] != 0) ? 6'd32 : mem_wdata[5:0];
                    default: ;
                endcase
            end
            if (busy && done_pulse) begin
                busy      <= 1'b0;
                done      <= 1'b1;
                res_err   <= u_err;
                res_cyc   <= u_cyc;
                res_first <= u_has_err ? {4'h1, u_first, 4'h0} : 32'hFFFF_FFFF;
                inv_all   <= 1'b1;
            end
        end

        case (ra)
            4'd0: mem_rdata <= {30'h0, done, busy};
            4'd1: mem_rdata <= {4'h1, r_line, 4'h0};
            4'd2: mem_rdata <= {8'h0, r_len};
            4'd3: mem_rdata <= r_seed;
            4'd4: mem_rdata <= {26'h0, r_maxout};
            4'd5: mem_rdata <= res_err;
            4'd6: mem_rdata <= res_cyc;
            4'd7: mem_rdata <= res_first;
            4'd8: mem_rdata <= c_hits;
            4'd9: mem_rdata <= c_miss;
            default: mem_rdata <= 32'h0;
        endcase
    end

    // ---------------------------------------------------------------
    // ui_clk domain: the engine
    // ---------------------------------------------------------------
    reg s1=1'b0, s2=1'b0, last_seen=1'b0;
    always @(posedge ui_clk) begin s1 <= start_tog; s2 <= s1; end
    wire pending = (s2 != last_seen);

    reg        run      = 1'b0;
    reg        op       = 1'b0;
    reg [23:0] iss_line = 24'h0;   // next packet to issue
    reg [24:0] iss_left = 25'h0;   // packets left to issue
    reg [24:0] rsp_left = 25'h0;   // responses still expected (CHECK)
    reg [23:0] exp_line = 24'h0;   // packet expected next
    reg [5:0]  outst    = 6'h0;    // reads in flight
    reg [31:0] seed     = 32'h0;
    reg [5:0]  maxout   = 6'd1;

    assign p_valid = run && (iss_left != 0) && (!op || (outst < maxout));
    assign p_write = !op;
    assign p_line  = iss_line;
    assign p_wdata = pat(iss_line, seed);
    assign p_wmask = 16'h0;

    wire issue = p_valid && p_ready;
    wire got   = run && p_rsp_valid;
    wire bad   = got && (p_rsp_data != pat(exp_line, seed));

    wire [24:0] iss_left_n = iss_left - issue;
    wire [24:0] rsp_left_n = rsp_left - got;

    always @(posedge ui_clk) begin
        if (ui_clk_sync_rst) begin
            run <= 1'b0;
        end else if (!run) begin
            if (pending) begin
                last_seen <= s2;
                op        <= r_op;
                seed      <= r_seed;
                maxout    <= r_maxout;
                iss_line  <= r_line;
                exp_line  <= r_line;
                iss_left  <= {1'b0, r_len};
                rsp_left  <= r_op ? {1'b0, r_len} : 25'h0;
                outst     <= 6'h0;
                u_err     <= 32'h0;
                u_cyc     <= 32'h0;
                u_has_err <= 1'b0;
                run       <= 1'b1;
            end
        end else begin
            u_cyc <= u_cyc + 1'b1;

            if (issue) iss_line <= iss_line + 1'b1;
            iss_left <= iss_left_n;
            rsp_left <= rsp_left_n;
            outst    <= outst + (issue && op) - got;

            if (got) exp_line <= exp_line + 1'b1;
            if (bad) begin
                u_err <= u_err + 1'b1;
                if (!u_has_err) begin
                    u_has_err <= 1'b1;
                    u_first   <= exp_line;
                end
            end

            if (iss_left_n == 0 && rsp_left_n == 0) begin
                run      <= 1'b0;
                done_tog <= ~done_tog;
            end
        end
    end

endmodule
