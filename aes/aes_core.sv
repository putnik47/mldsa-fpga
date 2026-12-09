// AES-256 encryption (FIPS 197), one round per cycle: 14 cycles per block after start. Only the forward
// cipher: AES-GCM and CTR_DRBG never use the inverse.
// The round keys are made on the fly: a 256-bit window holds round keys r-1 and r, and each cycle the next
// one is computed from them (FIPS 197 5.2 for Nk = 8: RotWord + SubWord + Rcon for even round keys, SubWord
// only for odd ones). 16 S-boxes for SubBytes and 4 for the key schedule.
// Byte order: byte 0 of the block and of the key is bits [127:120] / [255:248], as in the FIPS 197 examples.
module aes_core (
    input  logic         clk,
    input  logic         rst,
    input  logic [255:0] key,            // held stable while busy
    input  logic [127:0] din,
    input  logic         start,          // one cycle; din and key are taken now
    output logic         busy,
    output logic         done,           // one cycle, dout valid from then on
    output logic [127:0] dout
);
    logic [127:0] st, ka, kb;            // state, round keys r-1 and r
    logic [3:0]   r;
    logic [7:0]   rcon;

    function automatic logic [7:0] xt(input logic [7:0] a);
        return {a[6:0], 1'b0} ^ (a[7] ? 8'h1b : 8'h00);
    endfunction

    // ---------------- round function ----------------
    logic [127:0] sb, sr, mc, rnd_out;
    genvar i;
    generate
        for (i = 0; i < 16; i++) begin : g_sb
            aes_sbox u_sb (.a(st[127 - 8 * i -: 8]), .y(sb[127 - 8 * i -: 8]));
        end
        // ShiftRows: byte 4c + r of the output is byte 4((c + r) mod 4) + r of the input
        for (i = 0; i < 16; i++) begin : g_sr
            localparam int C = i / 4, R = i % 4;
            assign sr[127 - 8 * i -: 8] = sb[127 - 8 * (4 * ((C + R) % 4) + R) -: 8];
        end
        for (i = 0; i < 4; i++) begin : g_mc
            logic [7:0] a0, a1, a2, a3;
            assign {a0, a1, a2, a3} = sr[127 - 32 * i -: 32];
            assign mc[127 - 32 * i -: 32] = {xt(a0) ^ xt(a1) ^ a1 ^ a2 ^ a3,
                                             a0 ^ xt(a1) ^ xt(a2) ^ a2 ^ a3,
                                             a0 ^ a1 ^ xt(a2) ^ xt(a3) ^ a3,
                                             xt(a0) ^ a0 ^ a1 ^ a2 ^ xt(a3)};
        end
    endgenerate
    assign rnd_out = ((r == 4'd14) ? sr : mc) ^ kb;   // no MixColumns in the last round

    // ---------------- key schedule ----------------
    logic        rot;                                  // the next round key r + 1 is even
    logic [31:0] t_in, t_sb, t;
    logic [127:0] kn;
    assign rot  = r[0];
    assign t_in = rot ? {kb[23:0], kb[31:24]} : kb[31:0];   // RotWord of the last word of round key r
    generate
        for (i = 0; i < 4; i++) begin : g_ksb
            aes_sbox u_ksb (.a(t_in[31 - 8 * i -: 8]), .y(t_sb[31 - 8 * i -: 8]));
        end
    endgenerate
    assign t = rot ? t_sb ^ {rcon, 24'b0} : t_sb;
    assign kn[127:96] = ka[127:96] ^ t;
    assign kn[95:64]  = ka[95:64]  ^ kn[127:96];
    assign kn[63:32]  = ka[63:32]  ^ kn[95:64];
    assign kn[31:0]   = ka[31:0]   ^ kn[63:32];

    always_ff @(posedge clk) begin
        done <= 1'b0;
        if (rst) begin
            busy <= 1'b0;
        end else if (start) begin
            st   <= din ^ key[255:128];
            ka   <= key[255:128];
            kb   <= key[127:0];
            r    <= 4'd1;
            rcon <= 8'h01;
            busy <= 1'b1;
        end else if (busy) begin
            st <= rnd_out;
            ka <= kb;
            kb <= kn;
            if (rot) rcon <= xt(rcon);
            r <= r + 1'b1;
            if (r == 4'd14) begin
                busy <= 1'b0;
                done <= 1'b1;
            end
        end
    end
    assign dout = st;
endmodule
