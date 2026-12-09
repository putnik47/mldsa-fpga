// Continuous health tests of NIST SP 800-90B section 4.4 on a stream of 1-bit raw samples.
//   Repetition Count Test (4.4.1): fail when one value repeats RCT_C times in a row.
//   Adaptive Proportion Test (4.4.2, binary source, window W = 1024): the first sample of each window is the
//   reference; fail when the reference value occurs APT_C or more times in the window (itself included).
// The cutoffs come from the assessed min-entropy H per sample and the false-alarm probability alpha = 2^-20:
//   RCT_C = 1 + ceil(20 / H),  APT_C = 1 + CRITBINOM(1024, 2^-H, 1 - 2^-20)   (trng/cutoffs.py)
// A failure is sticky until clear: the firmware must not use samples after a failure.
module trng_health #(
    parameter int RCT_C = 41,           // H = 0.5 (assessed 0.52 to 0.81, trng/README.md)
    parameter int APT_C = 793
) (
    input  logic clk,
    input  logic rst,
    input  logic clear,                 // restart both tests and clear the failure flags
    input  logic valid,                 // one raw sample this cycle
    input  logic bit_in,
    output logic rct_fail,
    output logic apt_fail
);
    localparam int W = 1024;

    // Repetition Count Test
    logic       rct_a;
    logic [7:0] rct_b;

    // Adaptive Proportion Test
    logic        apt_a;
    logic [10:0] apt_b;                 // occurrences of the reference in the window, up to 1024
    logic [9:0]  apt_n;                 // samples seen in the window

    always_ff @(posedge clk) begin
        if (rst || clear) begin
            rct_b <= '0; rct_fail <= 1'b0;
            apt_n <= '0; apt_fail <= 1'b0;
        end else if (valid) begin
            // RCT
            if (rct_b != 0 && bit_in == rct_a) begin
                if (rct_b + 1 >= RCT_C) rct_fail <= 1'b1;
                if (rct_b != 8'hFF) rct_b <= rct_b + 1'b1;
            end else begin
                rct_a <= bit_in;
                rct_b <= 8'd1;
            end
            // APT
            if (apt_n == 0) begin
                apt_a <= bit_in;
                apt_b <= 11'd1;
            end else if (bit_in == apt_a) begin
                if (apt_b + 1 >= APT_C) apt_fail <= 1'b1;
                apt_b <= apt_b + 1'b1;
            end
            apt_n <= apt_n + 1'b1;      // wraps at W = 1024: a new window
        end
    end
endmodule
