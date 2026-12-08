// Minimal simulation SoC: PicoRV32 (RV32IM) + RAM + console + ML-DSA / ML-KEM accelerators (mldsa_accel.sv).
// Memory map
//   0x0000_0000  RAM, MEM_WORDS x 32 bit, loaded from FIRMWARE
//   0x0400_0000  ML-DSA accelerators, register map in mldsa_accel.sv (same base as the board SoC)
//   0x1000_0000  console: write = print a character (simulation)
//   0x1000_0010  exit:    write = end of simulation, value = exit code (0 = pass)
module soc #(
    parameter string FIRMWARE  = "firmware/firmware.hex",
    parameter string ZETA_FILE = "../ntt/zetas.mem",
    parameter string KEM_ZETA_FILE = "../kem/kem_zetas.mem",
    parameter int    MEM_WORDS = 4096
) (
    input  logic        clk,
    input  logic        rst,
    output logic        exit_valid,
    output logic [31:0] exit_code,
    output logic        con_valid,
    output logic [7:0]  con_char,
    output logic        trap
);
    // ---------------- CPU ----------------
    logic        mem_valid, mem_instr, mem_ready;
    logic [31:0] mem_addr, mem_wdata, mem_rdata;
    logic [3:0]  mem_wstrb;

    picorv32 #(
        .ENABLE_COUNTERS (1),
        .ENABLE_MUL      (1),
        .ENABLE_DIV      (1),
        .ENABLE_IRQ      (0),
        .PROGADDR_RESET  (32'h0000_0000),
        .STACKADDR       (MEM_WORDS * 4)
    ) u_cpu (
        .clk, .resetn(~rst), .trap,
        .mem_valid, .mem_instr, .mem_ready, .mem_addr, .mem_wdata, .mem_wstrb, .mem_rdata,
        .mem_la_read(), .mem_la_write(), .mem_la_addr(), .mem_la_wdata(), .mem_la_wstrb(),
        .pcpi_valid(), .pcpi_insn(), .pcpi_rs1(), .pcpi_rs2(),
        .pcpi_wr(1'b0), .pcpi_rd(32'd0), .pcpi_wait(1'b0), .pcpi_ready(1'b0),
        .irq(32'd0), .eoi(), .trace_valid(), .trace_data()
    );

    wire req = mem_valid && !mem_ready;
    wire [7:0] region = mem_addr[31:24];

    // ---------------- RAM (block RAM, 1-cycle registered read) ----------------
    logic [31:0] ram_rdata;
    logic        ram_ready;
    wire         ram_en = req && (region == 8'h00);

    // the accelerator DMA uses the RAM in cycles the CPU leaves free
    logic        dma_req, dma_we;
    logic [29:0] dma_addr;
    logic [31:0] dma_wdata;
    wire         dma_gnt = dma_req && !ram_en;

    soc_ram #(.WORDS(MEM_WORDS), .INIT(FIRMWARE)) u_ram (
        .clk, .en(ram_en | dma_gnt),
        .we(ram_en ? mem_wstrb : {4{dma_gnt && dma_we}}),
        .addr(ram_en ? mem_addr[$clog2(MEM_WORDS)+1:2] : dma_addr[$clog2(MEM_WORDS)-1:0]),
        .wdata(ram_en ? mem_wdata : dma_wdata), .rdata(ram_rdata));

    // ---------------- ML-DSA accelerators ----------------
    logic        acc_ready;
    logic [31:0] acc_rdata;

    mldsa_accel #(.ZETA_FILE(ZETA_FILE), .KEM_ZETA_FILE(KEM_ZETA_FILE)) u_accel (
        .clk, .rst, .sel(mem_valid && region == 8'h04), .mem_ready_any(mem_ready),
        .addr(mem_addr[21:0]), .wdata(mem_wdata), .wstrb(mem_wstrb),
        .ready(acc_ready), .rdata(acc_rdata),
        .dma_req, .dma_we, .dma_addr, .dma_wdata, .dma_gnt, .dma_rdata(ram_rdata));

    // ---------------- console, exit, unmapped ----------------
    logic other_ready;

    always_ff @(posedge clk) begin
        ram_ready   <= 1'b0;
        other_ready <= 1'b0;
        con_valid   <= 1'b0;
        if (rst) begin
            exit_valid <= 1'b0; exit_code <= '0;
        end else if (req) begin
            if (region == 8'h00) begin
                ram_ready <= 1'b1;                   // u_ram does the access, data valid next cycle
            end else if (region != 8'h04) begin
                if (region == 8'h10 && |mem_wstrb && mem_addr[7:0] == 8'h00) begin
                    con_valid <= 1'b1; con_char <= mem_wdata[7:0];
`ifndef SYNTHESIS
                    $write("%c", mem_wdata[7:0]);
                    $fflush();
`endif
                end
                if (region == 8'h10 && |mem_wstrb && mem_addr[7:0] == 8'h10) begin
                    exit_valid <= 1'b1; exit_code <= mem_wdata;
                end
                other_ready <= 1'b1;
            end
        end
    end

    assign mem_ready = ram_ready | acc_ready | other_ready;
    assign mem_rdata = ram_ready ? ram_rdata : acc_ready ? acc_rdata : 32'h0;
endmodule
