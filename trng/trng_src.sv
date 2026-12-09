// Entropy source: N_RO free-running ring oscillators of different lengths (3, 5, 7, ... stages), XOR-ed and
// sampled by the system clock every DIV cycles through a two-flop synchroniser. The jitter of the rings is
// the entropy; how much there is per sample must be measured on the device (SP 800-90B assessment of the
// raw samples, see trng/README.md), not assumed.
// The lengths differ on purpose. A first version had 8 rings of 3 stages each: in one of three builds
// they locked to each other within about a millisecond of being enabled (coupling through the supply and
// the routing), and the XOR of 8 rings in phase is a constant 0. The health tests caught it and the board
// refused to make keys. Rings of different lengths run at clearly different frequencies and do not lock.
// Synthesis (Xilinx 7 series): every inverter is a LUT primitive with DONT_TOUCH, so the tools keep the
// loops; the first stage is a NAND with the enable, so the rings stop when the source is off. The board
// constraints allow the combinational loops (LUTLP-1).
// Simulation: rings cannot be simulated, so the raw bit is $urandom. This model has no entropy; it only
// exercises the logic around it.
module trng_src #(
    parameter int N_RO   = 8,           // ring r has 3 + 2r stages: 3, 5, ..., 17 (80 LUTs)
    parameter int DIV    = 16           // one sample every DIV clock cycles
) (
    input  logic clk,
    input  logic rst,
    input  logic en,
    output logic valid,                 // one raw sample this cycle
    output logic bit_out
);
    logic raw;

`ifdef SYNTHESIS
    logic [N_RO-1:0] ring_out;
    genvar r, s;
    generate
        for (r = 0; r < N_RO; r++) begin : g_ro
            localparam int STAGES = 3 + 2 * r;
            (* DONT_TOUCH = "true" *) wire [STAGES-1:0] n;
            (* DONT_TOUCH = "true" *) LUT2 #(.INIT(4'b0111)) u_nand (.O(n[0]), .I0(en), .I1(n[STAGES-1]));
            for (s = 1; s < STAGES; s++) begin : g_inv
                (* DONT_TOUCH = "true" *) LUT1 #(.INIT(2'b01)) u_inv (.O(n[s]), .I0(n[s-1]));
            end
            assign ring_out[r] = n[STAGES-1];
        end
    endgenerate
    assign raw = ^ring_out;
`else
    always_ff @(posedge clk) raw <= en ? 1'($urandom) : 1'b0;
`endif

    // two-flop synchroniser: the XOR of the rings is asynchronous to clk
    (* ASYNC_REG = "TRUE" *) logic s1, s2;
    always_ff @(posedge clk) begin
        s1 <= raw;
        s2 <= s1;
    end

    logic [$clog2(DIV)-1:0] cnt;
    always_ff @(posedge clk) begin
        valid <= 1'b0;
        if (rst || !en) begin
            cnt <= '0;
        end else begin
            cnt <= cnt + 1'b1;
            if (cnt == DIV - 1) begin
                valid   <= 1'b1;
                bit_out <= s2;
            end
        end
    end
endmodule
