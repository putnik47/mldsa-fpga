// SampleNTT sampler (FIPS 203, Algorithm 7, the part after the hash): takes the SHAKE128 output stream
// (64-bit words, little-endian bytes) and writes 256 coefficients of an NTT-domain polynomial.
// Algorithm 7 cuts each 3-byte group into d1 = C0 + 256 (C1 mod 16) and d2 = floor(C1 / 16) + 16 C2:
// these are simply the low and the high 12 bits of the group, so the stream is a sequence of 12-bit
// candidates, each kept if it is < q, until 256 are kept. Leftover candidates are dropped (as Algorithm 7
// drops d2 when d1 was the 256th coefficient).
// One step per cycle: either one candidate is checked, or (with fewer than 12 bits buffered) one input
// word is taken. About 380 cycles per polynomial when the input never stalls.
module kem_sampler (
    input  logic        clk,
    input  logic        rst,
    input  logic        start,      // pulse: begin a new polynomial
    output logic        busy,
    output logic        done,       // one-cycle pulse after the 256th coefficient
    input  logic        in_valid,
    input  logic [63:0] in_data,
    output logic        in_ready,
    output logic        we,
    output logic [7:0]  addr,
    output logic [11:0] wdata
);
    localparam logic [11:0] Q = 12'd3329;

    logic [71:0] buf_q;              // up to 8 leftover bits + 64
    logic [4:0]  cnt;                // buffered 4-bit nibbles (every amount here is a multiple of 4 bits)
    logic [7:0]  idx;                // next coefficient index

    wire have12 = (cnt >= 5'd3);
    wire [11:0] d = buf_q[11:0];
    wire keep   = have12 && (d < Q);

    assign in_ready = busy && !have12;
    assign we       = busy && keep;
    assign addr     = idx;
    assign wdata    = d;

    always_ff @(posedge clk) begin
        done <= 1'b0;
        if (rst) begin
            busy <= 1'b0;
        end else if (start) begin
            busy <= 1'b1; cnt <= '0; idx <= '0; buf_q <= '0;
        end else if (busy) begin
            if (have12) begin
                buf_q <= buf_q >> 12;
                cnt   <= cnt - 5'd3;
                if (keep) begin
                    idx <= idx + 1'b1;
                    if (idx == 8'd255) begin busy <= 1'b0; done <= 1'b1; end
                end
            end else if (in_valid) begin
                buf_q <= buf_q | ({8'b0, in_data} << (4 * cnt));    // cnt is 0, 1 or 2 here
                cnt   <= cnt + 5'd16;
            end
        end
    end
endmodule
