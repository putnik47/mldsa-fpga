// GHASH step of AES-GCM (SP 800-38D 6.4): Y <= (Y xor X) * H in GF(2^128), D bits of the multiplier per
// cycle, so 128 / D cycles per block (16 with D = 8). Algorithm 1 of SP 800-38D, D steps unrolled:
//   for each bit of X, first bit first:  if bit: Z ^= V;  V = V >> 1, xor R if the bit shifted out was 1
// Bit order as in the standard: bit 0 of a block is the MSB of its first byte, here bit [127].
module ghash #(
    parameter int D = 8                  // 1, 2, 4, 8 or 16
) (
    input  logic         clk,
    input  logic         rst,
    input  logic [127:0] h,              // hash subkey E(K, 0), held stable while busy
    input  logic [127:0] din,
    input  logic         start,          // Y <= (Y xor din) * H; din is taken now
    input  logic         clear,          // Y <= 0
    output logic         busy,
    output logic [127:0] y
);
    localparam logic [127:0] R = {8'hE1, 120'b0};
    localparam int N = 128 / D;

    logic [127:0] x, z, v;
    logic [$clog2(N + 1)-1:0] n;

    logic [127:0] zs [D+1];
    logic [127:0] vs [D+1];
    always_comb begin
        zs[0] = z;
        vs[0] = v;
        for (int k = 0; k < D; k++) begin
            zs[k + 1] = x[127 - k] ? zs[k] ^ vs[k] : zs[k];
            vs[k + 1] = vs[k][0] ? (vs[k] >> 1) ^ R : vs[k] >> 1;
        end
    end

    always_ff @(posedge clk) begin
        if (rst || clear) begin
            y    <= '0;
            busy <= 1'b0;
        end else if (start) begin
            x    <= y ^ din;
            z    <= '0;
            v    <= h;
            n    <= '0;
            busy <= 1'b1;
        end else if (busy) begin
            z <= zs[D];
            v <= vs[D];
            x <= x << D;
            n <= n + 1'b1;
            if (n == N - 1) begin
                y    <= zs[D];
                busy <= 1'b0;
            end
        end
    end
endmodule
