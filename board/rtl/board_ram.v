`timescale 1ns / 1ps

// PicoRV32 on-chip BRAM together with its bus glue: one module for board_core
// and the board testbench (sim/tb_board.v), so the simulation checks exactly
// the code that goes into the FPGA.
//
// ZERO_WAIT = 0: as in the official picosoc.v. The BRAM reads at mem_addr and
//   ready is registered one cycle after mem_valid (one wait cycle on EVERY
//   access, including every instruction fetch).
// ZERO_WAIT = 1: uses the look-ahead interface of the core. mem_la_read and
//   mem_la_addr are valid exactly one cycle before mem_valid (picorv32.v:
//   mem_addr <= mem_la_addr on the same edge as mem_valid <= 1), so the BRAM
//   starts the read one cycle earlier and ready is combinational in the first
//   cycle of mem_valid. A write happens in the mem_valid cycle at mem_addr
//   (in that cycle the core is in mem_state 2 and does not assert mem_la_read,
//   so the port is free).
module board_ram #(
    parameter integer WORDS     = 8192,
    parameter         INIT_FILE = "",
    parameter         ZERO_WAIT = 1
) (
    input  wire        clk,
    input  wire        mem_valid,
    input  wire        mem_ready_any,   // shared bus mem_ready (for ZERO_WAIT=0)
    input  wire [31:0] mem_addr,
    input  wire [31:0] mem_wdata,
    input  wire [3:0]  mem_wstrb,
    input  wire        mem_la_read,
    input  wire [31:0] mem_la_addr,
    output wire        ready,
    output wire [31:0] rdata
);
    localparam integer AW = $clog2(WORDS);

    wire sel = mem_valid && (mem_addr < 4 * WORDS);

    wire [AW-1:0] addr;
    wire [3:0]    wen;
    generate
        if (ZERO_WAIT) begin : g_zw
            assign addr  = (mem_valid && |mem_wstrb) ? mem_addr[AW+1:2] : mem_la_addr[AW+1:2];
            assign wen   = sel ? mem_wstrb : 4'b0;
            assign ready = sel;
        end else begin : g_reg
            reg ready_r = 1'b0;
            always @(posedge clk) ready_r <= sel && !mem_ready_any;
            assign addr  = mem_addr[AW+1:2];
            assign wen   = (sel && !mem_ready_any) ? mem_wstrb : 4'b0;
            assign ready = ready_r;
        end
    endgenerate

    picosoc_mem #(
        .WORDS     (WORDS),
        .INIT_FILE (INIT_FILE)
    ) u_mem (
        .clk   (clk),
        .wen   (wen),
        .addr  (addr),
        .wdata (mem_wdata),
        .rdata (rdata)
    );

`ifndef SYNTHESIS
    // checks the key assumption of ZERO_WAIT: every RAM read was preceded by
    // mem_la_read with the same address in the previous cycle
    reg        la_q = 1'b0;
    reg [31:0] la_addr_q = 32'h0;
    reg        valid_q = 1'b0;
    always @(posedge clk) begin
        la_q      <= mem_la_read;
        la_addr_q <= mem_la_addr;
        valid_q   <= mem_valid;
        if (ZERO_WAIT && sel && !(|mem_wstrb) && !valid_q &&
            !(la_q && la_addr_q[31:2] == mem_addr[31:2]))
            $display("%t ERROR soc_ram: read without matching mem_la_read (addr %h)", $time, mem_addr);
    end
`endif
endmodule
