// SHAKE128 / SHAKE256 and SHA3-256 / SHA3-512 (FIPS 202) with 64-bit stream interfaces.
// The SHA3 modes differ only in the pad byte (0x06 instead of 0x1F) and the rate; the output is the
// same endless stream, the reader takes the first 32 (SHA3-256) or 64 (SHA3-512) bytes.
// Input:  words of 8 bytes, little-endian; only the last word may be partial (in_bytes 0..8).
//         An empty message is one word with in_last=1, in_bytes=0.
// Output: endless stream of 64-bit words until the next start.
//
// Lane shifting: input words are always XORed into lane 0 and output is always read from lane 0.
// After each word the rate lanes rotate by one (lane i <- lane i+1, last rate lane <- lane 0 ^ word),
// so after a full block of rw words the lanes are back in their original order for the permutation.
// This replaces the variable-index read/write of the state (st[64*widx], st[8*pad_byte]) with a
// fixed shift, and the padding is applied word by word as the lanes pass lane 0.
module shake (
    input  logic        clk,
    input  logic        rst,
    input  logic        start,       // pulse: clear state, begin a new message
    input  logic [1:0]  mode,        // 0 SHAKE128 (rate 168 B), 1 SHAKE256 (136 B), 2 SHA3-256 (136 B), 3 SHA3-512 (72 B)
    input  logic        in_valid,
    input  logic [63:0] in_data,
    input  logic [3:0]  in_bytes,    // valid bytes in the last word
    input  logic        in_last,
    output logic        in_ready,
    output logic        out_valid,
    output logic [63:0] out_data,
    input  logic        out_ready
);
    typedef enum logic [2:0] {IDLE, ABSORB, PADF, PERM, SQUEEZE} state_t;
    state_t fsm, after;               // after = where to go when the permutation ends

    logic [1599:0] st, nxt;
    logic [4:0]    rnd, widx;         // round counter, word index inside the block
    logic [1:0]    md;                // latched mode
    logic          pendpad;           // the pad byte still has to go into the next word

    wire [4:0] rw    = (md == 2'd0) ? 5'd21 : (md == 2'd3) ? 5'd9 : 5'd17;   // rate in 64-bit words
    wire       lastw = (widx == rw - 1);     // current word is the last one of the block
    wire [7:0] pad   = md[1] ? 8'h06 : 8'h1F; // domain bits + first padding bit: SHA3 01, SHAKE 1111

    keccak_round u_round (.st(st), .rnd(rnd), .nxt(nxt));

    // Rate lanes rotate by one; lane 0 (XOR word w) moves to the last rate lane (8, 16 or 20).
    function automatic logic [1599:0] shift(input logic [1599:0] s, input logic [63:0] w, input logic [1:0] m);
        logic [63:0] l [25];
        logic [63:0] o [25];
        for (int i = 0; i < 25; i++) l[i] = s[64*i +: 64];
        o = l;
        for (int i = 0; i < 8; i++) o[i] = l[i+1];
        if (m == 2'd3) begin                  // SHA3-512: 9 rate lanes
            o[8] = l[0] ^ w;
        end else begin
            for (int i = 8; i < 16; i++) o[i] = l[i+1];
            if (m != 2'd0) begin              // SHAKE256, SHA3-256: 17 rate lanes
                o[16] = l[0] ^ w;
            end else begin                    // SHAKE128: 21 rate lanes
                for (int i = 16; i < 20; i++) o[i] = l[i+1];
                o[20] = l[0] ^ w;
            end
        end
        for (int i = 0; i < 25; i++) shift[64*i +: 64] = o[i];
    endfunction

    // Last input word: keep the valid bytes and add the pad byte right after them.
    function automatic logic [63:0] last_word(input logic [63:0] d, input logic [3:0] n, input logic [7:0] p);
        for (int i = 0; i < 8; i++)
            last_word[8*i +: 8] = (i < int'(n)) ? d[8*i +: 8] : ((i == int'(n)) ? p : 8'h00);
    endfunction

    localparam logic [63:0] PAD_END = 64'h80 << 56;   // 0x80 in the last byte of the block

    logic [63:0] w_in;
    always_comb begin
        w_in = in_last ? last_word(in_data, in_bytes, pad) : in_data;
        if (in_last && in_bytes != 4'd8 && lastw) w_in = w_in ^ PAD_END;
    end
    wire [63:0] w_pad = (pendpad ? {56'h0, pad} : 64'h0) ^ (lastw ? PAD_END : 64'h0);

    assign in_ready  = (fsm == ABSORB);
    assign out_valid = (fsm == SQUEEZE);
    assign out_data  = st[63:0];

    always_ff @(posedge clk) begin
        if (rst) begin
            fsm <= IDLE;
        end else if (start) begin
            st <= '0; widx <= '0; md <= mode; pendpad <= 1'b0; fsm <= ABSORB;
        end else begin
            case (fsm)
                ABSORB: if (in_valid) begin
                    st     <= shift(st, w_in, md);
                    pendpad <= in_last && (in_bytes == 4'd8);  // full last word: the pad byte goes into the next one
                    if (lastw) begin
                        widx <= '0; rnd <= '0; fsm <= PERM;
                        after <= !in_last ? ABSORB : (in_bytes == 4'd8) ? PADF : SQUEEZE;
                    end else begin
                        widx <= widx + 1'b1;
                        if (in_last) fsm <= PADF;
                    end
                end
                PADF: begin                                    // remaining words of the final block
                    st     <= shift(st, w_pad, md);
                    pendpad <= 1'b0;
                    if (lastw) begin
                        widx <= '0; rnd <= '0; after <= SQUEEZE; fsm <= PERM;
                    end else begin
                        widx <= widx + 1'b1;
                    end
                end
                PERM: begin
                    st <= nxt;
                    if (rnd == 5'd23) fsm <= after;
                    else rnd <= rnd + 1'b1;
                end
                SQUEEZE: if (out_ready) begin
                    st <= shift(st, 64'h0, md);
                    if (lastw) begin
                        widx <= '0; rnd <= '0; after <= SQUEEZE; fsm <= PERM;
                    end else begin
                        widx <= widx + 1'b1;
                    end
                end
                default: ;
            endcase
        end
    end
endmodule
