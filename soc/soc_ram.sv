// Single-port RAM with byte write enables, written in the Vivado block RAM template style
// (one clocked process, registered read, read-first), so it maps to RAMB36 instead of LUT RAM.
module soc_ram #(
    parameter int    WORDS = 4096,
    parameter string INIT  = ""
) (
    input  logic                     clk,
    input  logic                     en,
    input  logic [3:0]               we,
    input  logic [$clog2(WORDS)-1:0] addr,
    input  logic [31:0]              wdata,
    output logic [31:0]              rdata
);
    (* ram_style = "block" *) logic [31:0] mem [WORDS];
    initial if (INIT != "") $readmemh(INIT, mem);

    always_ff @(posedge clk) begin
        if (en) begin
            for (int b = 0; b < 4; b++)
                if (we[b]) mem[addr][8*b +: 8] <= wdata[8*b +: 8];
            rdata <= mem[addr];
        end
    end
endmodule
