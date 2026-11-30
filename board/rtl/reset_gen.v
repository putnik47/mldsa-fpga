`timescale 1ns / 1ps

// Holds rstn_out low for at least ~10 ms after the MMCM has locked.
// Here it drives the MIG system reset (board_top.v, u_ddr3_rst).
module reset_gen #(
    parameter integer HOLD_CYCLES = 1_050_000  // ~10.5 ms at 100 MHz
) (
    input  wire clk,
    input  wire locked_in,
    output reg  rstn_out = 1'b0
);

    reg [20:0] cnt = 0;

    always @(posedge clk) begin
        if (!locked_in) begin
            cnt      <= 0;
            rstn_out <= 1'b0;
        end else if (cnt < HOLD_CYCLES) begin
            cnt      <= cnt + 1'b1;
            rstn_out <= 1'b0;
        end else begin
            rstn_out <= 1'b1;
        end
    end

endmodule
