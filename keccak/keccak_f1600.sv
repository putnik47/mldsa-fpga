// Keccak-f[1600] permutation (FIPS 202), one round per clock, 24 cycles.
// Lane (x,y) = state[64*(x+5*y) +: 64], bytes little-endian (same as FIPS 202).
module keccak_f1600 (
    input  logic          clk,
    input  logic          rst,
    input  logic          start,      // pulse: load state_in and run
    input  logic [1599:0] state_in,
    output logic [1599:0] state_out,
    output logic          busy,
    output logic          done        // one-cycle pulse when state_out is valid
);
    logic [1599:0] st, nxt;
    logic [4:0]    rnd;

    keccak_round u_round (.st(st), .rnd(rnd), .nxt(nxt));

    always_ff @(posedge clk) begin
        done <= 1'b0;
        if (rst) begin
            busy <= 1'b0; rnd <= '0;
        end else if (start && !busy) begin
            st <= state_in; rnd <= '0; busy <= 1'b1;
        end else if (busy) begin
            st <= nxt;
            if (rnd == 5'd23) begin busy <= 1'b0; done <= 1'b1; end
            else rnd <= rnd + 1'b1;
        end
    end

    assign state_out = st;
endmodule
