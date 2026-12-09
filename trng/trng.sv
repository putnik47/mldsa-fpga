// TRNG block: entropy source (trng_src.sv), continuous SP 800-90B health tests (trng_health.sv) on every raw
// sample, and a 32-bit word of raw samples for the CPU. The conditioning (SHA3-256 over enough raw words,
// SP 800-90B 3.1.5.1.1) runs in firmware on the SHAKE accelerator.
// Registers (word offsets, see mldsa_accel.sv):
//   CTRL W: bit0 enable the source, bit1 clear the failure flags and restart the tests
//   STAT R: bit0 a word is ready, bit1 repetition count failure, bit2 adaptive proportion failure
//   DATA R: the 32 raw samples (sample 0 in bit 0); reading takes the word, the next one starts
module trng #(
    parameter int RCT_C = 41,
    parameter int APT_C = 793,
    parameter int DIV   = 16
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        en,
    input  logic        clear,
    input  logic        take,           // pulse: the CPU read the word
    output logic        ready,
    output logic [31:0] data,
    output logic        rct_fail,
    output logic        apt_fail
);
    logic valid, b;

    trng_src #(.DIV(DIV)) u_src (.clk, .rst, .en, .valid, .bit_out(b));

    trng_health #(.RCT_C(RCT_C), .APT_C(APT_C)) u_health (
        .clk, .rst, .clear, .valid, .bit_in(b), .rct_fail, .apt_fail);

    logic [5:0] n;                      // samples in the word
    always_ff @(posedge clk) begin
        if (rst || clear || take) begin
            n <= '0;
        end else if (valid && n != 6'd32) begin
            data[n[4:0]] <= b;
            n <= n + 1'b1;
        end
    end
    assign ready = (n == 6'd32);
endmodule
