// One Keccak-f[1600] round (theta, rho, pi, chi, iota), purely combinational.
// Lane (x,y) = st[64*(x+5*y) +: 64], bytes little-endian (same as FIPS 202).
module keccak_round (
    input  logic [1599:0] st,
    input  logic [4:0]    rnd,
    output logic [1599:0] nxt
);
    localparam int R [5][5] = '{        // rotation offsets R[x][y]
        '{ 0, 36,  3, 41, 18},
        '{ 1, 44, 10, 45,  2},
        '{62,  6, 43, 15, 61},
        '{28, 55, 25, 21, 56},
        '{27, 20, 39,  8, 14}};

    localparam logic [63:0] RC [24] = '{
        64'h0000000000000001, 64'h0000000000008082, 64'h800000000000808A, 64'h8000000080008000,
        64'h000000000000808B, 64'h0000000080000001, 64'h8000000080008081, 64'h8000000000008009,
        64'h000000000000008A, 64'h0000000000000088, 64'h0000000080008009, 64'h000000008000000A,
        64'h000000008000808B, 64'h800000000000008B, 64'h8000000000008089, 64'h8000000000008003,
        64'h8000000000008002, 64'h8000000000000080, 64'h000000000000800A, 64'h800000008000000A,
        64'h8000000080008081, 64'h8000000000008080, 64'h0000000080000001, 64'h8000000080008008};

    function automatic logic [63:0] rotl(input logic [63:0] v, input int n);
        return (n == 0) ? v : ((v << n) | (v >> (64 - n)));
    endfunction

    // One combinational round: theta, rho+pi, chi, iota
    always_comb begin
        logic [63:0] a [5][5], b [5][5], c [5], d [5];
        for (int x = 0; x < 5; x++)
            for (int y = 0; y < 5; y++)
                a[x][y] = st[64*(x+5*y) +: 64];
        for (int x = 0; x < 5; x++)
            c[x] = a[x][0] ^ a[x][1] ^ a[x][2] ^ a[x][3] ^ a[x][4];
        for (int x = 0; x < 5; x++)
            d[x] = c[(x+4)%5] ^ rotl(c[(x+1)%5], 1);
        for (int x = 0; x < 5; x++)
            for (int y = 0; y < 5; y++)
                b[y][(2*x+3*y)%5] = rotl(a[x][y] ^ d[x], R[x][y]);
        for (int x = 0; x < 5; x++)
            for (int y = 0; y < 5; y++)
                a[x][y] = b[x][y] ^ (~b[(x+1)%5][y] & b[(x+2)%5][y]);
        a[0][0] = a[0][0] ^ RC[rnd];
        for (int x = 0; x < 5; x++)
            for (int y = 0; y < 5; y++)
                nxt[64*(x+5*y) +: 64] = a[x][y];
    end

endmodule
