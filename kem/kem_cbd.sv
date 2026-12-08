// SamplePolyCBD_eta (FIPS 203, Algorithm 8): takes the SHAKE256 output stream PRF_eta(s, b) (64-bit words,
// little-endian bytes) and writes the 256 coefficients of a noise polynomial into kem_poly RAM A.
// Coefficient i uses bits 2*eta*i .. 2*eta*i + 2*eta - 1 of the stream: x = number of ones in the low eta
// bits, y = number of ones in the high eta bits, f[i] = x - y mod q. eta is 2 (4 bits per coefficient,
// 16 words) or 3 (6 bits, 24 words); the stream is used up exactly, nothing is left over.
// One step per cycle: one coefficient, or (with fewer than 2 eta bits buffered) one input word.
// 272 cycles (eta = 2) or 280 (eta = 3) per polynomial when the input never stalls.
module kem_cbd (
    input  logic        clk,
    input  logic        rst,
    input  logic        start,      // pulse: begin a new polynomial
    input  logic        eta3,       // 0: eta = 2, 1: eta = 3 (sampled with start)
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

    logic [68:0] buf_q;              // up to 5 leftover bits + 64
    logic [6:0]  cnt;                // buffered bits
    logic [7:0]  idx;                // next coefficient index
    logic        e3;

    wire [6:0] need = e3 ? 7'd6 : 7'd4;
    wire       have = (cnt >= need);

    // x and y: ones in the low and the high eta bits of the next 2 eta bits
    logic [1:0] x, y;
    always_comb begin
        if (e3) begin
            x = 2'(buf_q[0]) + 2'(buf_q[1]) + 2'(buf_q[2]);
            y = 2'(buf_q[3]) + 2'(buf_q[4]) + 2'(buf_q[5]);
        end else begin
            x = 2'(buf_q[0]) + 2'(buf_q[1]);
            y = 2'(buf_q[2]) + 2'(buf_q[3]);
        end
    end

    assign in_ready = busy && !have;
    assign we       = busy && have;
    assign addr     = idx;
    assign wdata    = (x >= y) ? 12'(x - y) : Q - 12'(y - x);

    always_ff @(posedge clk) begin
        done <= 1'b0;
        if (rst) begin
            busy <= 1'b0;
        end else if (start) begin
            busy <= 1'b1; cnt <= '0; idx <= '0; buf_q <= '0; e3 <= eta3;
        end else if (busy) begin
            if (have) begin
                buf_q <= e3 ? buf_q >> 6 : buf_q >> 4;
                cnt   <= cnt - need;
                idx   <= idx + 1'b1;
                if (idx == 8'd255) begin busy <= 1'b0; done <= 1'b1; end
            end else if (in_valid) begin
                buf_q <= buf_q | ({5'b0, in_data} << cnt);       // cnt < 6 here
                cnt   <= cnt + 7'd64;
            end
        end
    end
endmodule
