// True dual-port RAM, synchronous read (1 cycle). Vivado maps it to block RAM.
module tdp_ram #(
    parameter int W = 23,
    parameter int D = 256
) (
    input  logic                 clk,
    input  logic [$clog2(D)-1:0] addr_a, addr_b,
    input  logic                 we_a,   we_b,
    input  logic [W-1:0]         wd_a,   wd_b,
    output logic [W-1:0]         rd_a,   rd_b
);
    logic [W-1:0] mem [D];

    always_ff @(posedge clk) begin
        if (we_a) mem[addr_a] <= wd_a;
        rd_a <= mem[addr_a];
    end

    always_ff @(posedge clk) begin
        if (we_b) mem[addr_b] <= wd_b;
        rd_b <= mem[addr_b];
    end
endmodule
