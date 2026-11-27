// SHAKE128 / SHAKE256 (FIPS 202) with 64-bit stream interfaces.
// Input:  words of 8 bytes, little-endian; only the last word may be partial (in_bytes 0..8).
//         An empty message is one word with in_last=1, in_bytes=0.
// Output: endless stream of 64-bit words until the next start.
module shake (
    input  logic        clk,
    input  logic        rst,
    input  logic        start,       // pulse: clear state, begin a new message
    input  logic        mode,        // 0 = SHAKE128 (rate 168 B), 1 = SHAKE256 (rate 136 B)
    input  logic        in_valid,
    input  logic [63:0] in_data,
    input  logic [3:0]  in_bytes,    // valid bytes in the last word
    input  logic        in_last,
    output logic        in_ready,
    output logic        out_valid,
    output logic [63:0] out_data,
    input  logic        out_ready
);
    typedef enum logic [2:0] {IDLE, ABSORB, PAD, PERM, SQUEEZE} state_t;
    state_t fsm, after;               // after = where to go when the permutation ends

    logic [1599:0] st, nxt;
    logic [4:0]    rnd, widx;         // round counter, word index inside the rate
    logic [7:0]    pad_byte;          // byte position of the 0x1F padding
    logic          md;

    wire [4:0] rw     = md ? 5'd17 : 5'd21;  // rate in 64-bit words
    wire [7:0] rbytes = {rw, 3'b000};        // rate in bytes

    keccak_round u_round (.st(st), .rnd(rnd), .nxt(nxt));

    function automatic logic [63:0] keep_bytes(input logic [63:0] d, input logic [3:0] n);
        for (int i = 0; i < 8; i++)
            keep_bytes[8*i +: 8] = (i < n) ? d[8*i +: 8] : 8'h00;
    endfunction

    assign in_ready  = (fsm == ABSORB);
    assign out_valid = (fsm == SQUEEZE);
    assign out_data  = st[64*widx +: 64];

    always_ff @(posedge clk) begin
        logic [1599:0] t;
        if (rst) begin
            fsm <= IDLE;
        end else if (start) begin
            st <= '0; widx <= '0; md <= mode; fsm <= ABSORB;
        end else begin
            case (fsm)
                ABSORB: if (in_valid) begin
                    st[64*widx +: 64] <= st[64*widx +: 64] ^ (in_last ? keep_bytes(in_data, in_bytes) : in_data);
                    if (in_last) begin
                        if ({widx, 3'b000} + {4'b0, in_bytes} == rbytes) begin
                            // message ends exactly on a block boundary: permute, then pad a fresh block
                            pad_byte <= '0; widx <= '0; rnd <= '0; after <= PAD; fsm <= PERM;
                        end else begin
                            pad_byte <= {widx, 3'b000} + {4'b0, in_bytes}; fsm <= PAD;
                        end
                    end else if (widx == rw - 1) begin
                        widx <= '0; rnd <= '0; after <= ABSORB; fsm <= PERM;
                    end else begin
                        widx <= widx + 1'b1;
                    end
                end
                PAD: begin
                    t = st;
                    t[8*pad_byte +: 8]   = t[8*pad_byte +: 8] ^ 8'h1F;
                    t[8*(rbytes-1) +: 8] = t[8*(rbytes-1) +: 8] ^ 8'h80;
                    st <= t; widx <= '0; rnd <= '0; after <= SQUEEZE; fsm <= PERM;
                end
                PERM: begin
                    st <= nxt;
                    if (rnd == 5'd23) fsm <= after;
                    else rnd <= rnd + 1'b1;
                end
                SQUEEZE: if (out_ready) begin
                    if (widx == rw - 1) begin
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
