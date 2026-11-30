`timescale 1ns / 1ps

// Single-port synchronous memory (BRAM) for PicoRV32: address and write on the
// clk edge, registered read (1 cycle latency), as the core's memory FSM expects
// (the ready logic in board_ram.v is timed for this read latency). The same
// circuit as picosoc_mem in the official PicoRV32 example (picosoc/picosoc.v).
module picosoc_mem #(
    parameter integer WORDS     = 256,
    parameter         INIT_FILE = ""
) (
    input                        clk,
    input      [3:0]             wen,
    input      [$clog2(WORDS)-1:0] addr,
    input      [31:0]            wdata,
    output reg [31:0]            rdata
);
    reg [31:0] mem [0:WORDS-1];

    initial begin
        if (INIT_FILE != "")
            $readmemh(INIT_FILE, mem);
    end

    always @(posedge clk) begin
        rdata <= mem[addr];
        if (wen[0]) mem[addr][ 7: 0] <= wdata[ 7: 0];
        if (wen[1]) mem[addr][15: 8] <= wdata[15: 8];
        if (wen[2]) mem[addr][23:16] <= wdata[23:16];
        if (wen[3]) mem[addr][31:24] <= wdata[31:24];
    end
endmodule
