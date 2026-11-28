// RejNTTPoly sampler (FIPS 204, Algorithm 30, the part after the hash):
// takes the SHAKE128 output stream (64-bit words, little-endian bytes), cuts it into 3-byte groups,
// z = b0 | b1 << 8 | (b2 & 0x7F) << 16, keeps z if z < q, and writes the 256 kept values in order
// to a coefficient RAM (one write per cycle). The leftover bytes after the 256th value are dropped.
// One step per cycle: either one 3-byte group is checked, or (with fewer than 3 bytes buffered)
// one input word is taken. About 360 cycles per polynomial when the input never stalls.
module rej_sampler (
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
    output logic [22:0] wdata
);
    localparam logic [22:0] Q = 23'd8380417;

    logic [79:0] buf_q;              // up to 2 + 8 bytes
    logic [3:0]  cnt;                // bytes in buf_q
    logic [7:0]  idx;                // next coefficient index

    wire have3 = (cnt >= 4'd3);
    wire [22:0] z = buf_q[22:0];     // bit 23 (top bit of b2) is masked off
    wire keep  = have3 && (z < Q);

    assign in_ready = busy && !have3;
    assign we       = busy && keep;
    assign addr     = idx;
    assign wdata    = z;

    always_ff @(posedge clk) begin
        done <= 1'b0;
        if (rst) begin
            busy <= 1'b0;
        end else if (start) begin
            busy <= 1'b1; cnt <= '0; idx <= '0; buf_q <= '0;
        end else if (busy) begin
            if (have3) begin
                buf_q <= buf_q >> 24;
                cnt   <= cnt - 4'd3;
                if (keep) begin
                    idx <= idx + 1'b1;
                    if (idx == 8'd255) begin busy <= 1'b0; done <= 1'b1; end
                end
            end else if (in_valid) begin
                buf_q <= buf_q | ({16'b0, in_data} << (8 * cnt));   // cnt is 0, 1 or 2 here
                cnt   <= cnt + 4'd8;
            end
        end
    end
endmodule
