// Simulation SoC with VexRiscv (RV32IM, 5-stage pipeline, 4 KB I$ and D$) instead of PicoRV32; same ports
// as soc.sv, so the cocotb tests run on either. The core treats addresses with bit 31 set as uncached IO,
// so the accelerators and the console sit at the PicoRV32 addresses with bit 31 added:
//   0x0000_0000  RAM, MEM_WORDS x 32 bit, loaded from FIRMWARE (iBus on port A, dBus and the
//                accelerator DMA on port B, dBus first)
//   0x8400_0000  ML-DSA / ML-KEM accelerators (mldsa_accel.sv)
//   0x9000_0000  console: write = print a character (simulation)
//   0x9000_0010  exit:    write = end of simulation, value = exit code (0 = pass)
//   0x9000_0020  cycle counter (read); the cycle CSR reads as 0 in this VexRiscv variant
// Firmware for this SoC is built with -DCPU_VEX (mldsa_regs.h, start.S).
module soc_vex #(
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
    localparam int AW = $clog2(MEM_WORDS);
    assign trap = 1'b0;                 // no trap output on VexRiscv; a hang ends in the test timeout

    // ---------------- CPU ----------------
    logic        i_cyc, i_stb, i_we, i_ack;
    logic [29:0] i_adr;
    logic [31:0] i_dat_w, i_dat_r;
    logic [3:0]  i_sel;
    logic [2:0]  i_cti;
    logic [1:0]  i_bte;
    logic        d_cyc, d_stb, d_we, d_ack;
    logic [29:0] d_adr;
    logic [31:0] d_dat_w, d_dat_r;
    logic [3:0]  d_sel;
    logic [2:0]  d_cti;
    logic [1:0]  d_bte;

    VexRiscv u_cpu (
        .externalResetVector(32'h0), .timerInterrupt(1'b0), .softwareInterrupt(1'b0),
        .externalInterruptArray(32'h0),
        .iBusWishbone_CYC(i_cyc), .iBusWishbone_STB(i_stb), .iBusWishbone_ACK(i_ack),
        .iBusWishbone_WE(i_we), .iBusWishbone_ADR(i_adr), .iBusWishbone_DAT_MISO(i_dat_r),
        .iBusWishbone_DAT_MOSI(i_dat_w), .iBusWishbone_SEL(i_sel), .iBusWishbone_ERR(1'b0),
        .iBusWishbone_CTI(i_cti), .iBusWishbone_BTE(i_bte),
        .dBusWishbone_CYC(d_cyc), .dBusWishbone_STB(d_stb), .dBusWishbone_ACK(d_ack),
        .dBusWishbone_WE(d_we), .dBusWishbone_ADR(d_adr), .dBusWishbone_DAT_MISO(d_dat_r),
        .dBusWishbone_DAT_MOSI(d_dat_w), .dBusWishbone_SEL(d_sel), .dBusWishbone_ERR(1'b0),
        .dBusWishbone_CTI(d_cti), .dBusWishbone_BTE(d_bte),
        .clk, .reset(rst));

    wire d_io = d_adr[29];              // byte address bit 31

    // ---------------- RAM: port A = iBus, port B = dBus; registered read, one access per two cycles ----------------
    (* ram_style = "block" *) logic [31:0] mem [MEM_WORDS];
    initial if (FIRMWARE != "") $readmemh(FIRMWARE, mem);

    logic [31:0] mem_qa, mem_qb;
    logic        i_ram_ack, d_ram_ack;
    wire         i_ram_req = i_cyc && i_stb && !i_ram_ack;
    wire         d_ram_req = d_cyc && d_stb && !d_io && !d_ram_ack;

    // the accelerator DMA uses port B in cycles the dBus leaves free
    logic        dma_req, dma_we;
    logic [29:0] dma_addr;
    logic [31:0] dma_wdata;
    wire         dma_gnt = dma_req && !d_ram_req;
    // one write port for both masters, so that synthesis still infers block RAM
    wire [AW-1:0] b_addr  = dma_gnt ? dma_addr[AW-1:0] : d_adr[AW-1:0];
    wire [3:0]    b_we    = (d_ram_req && d_we) ? d_sel : {4{dma_gnt && dma_we}};
    wire [31:0]   b_wdata = dma_gnt ? dma_wdata : d_dat_w;

    always_ff @(posedge clk) begin
        mem_qa    <= mem[i_adr[AW-1:0]];
        i_ram_ack <= i_ram_req && !rst;
    end
    always_ff @(posedge clk) begin
        for (int b = 0; b < 4; b++)
            if (b_we[b]) mem[b_addr][8*b +: 8] <= b_wdata[8*b +: 8];
        mem_qb    <= mem[b_addr];
        d_ram_ack <= d_ram_req && !rst;
    end
    assign i_ack   = i_ram_ack;
    assign i_dat_r = mem_qa;

    // ---------------- IO ----------------
    wire [31:0] io_addr  = {d_adr, 2'b00};
    wire        io_valid = d_cyc && d_stb && d_io;
    wire [3:0]  io_wstrb = d_we ? d_sel : 4'b0;
    wire [7:0]  region   = io_addr[31:24];

    logic        acc_ready;
    logic [31:0] acc_rdata;

    mldsa_accel #(.ZETA_FILE(ZETA_FILE), .KEM_ZETA_FILE(KEM_ZETA_FILE)) u_accel (
        .clk, .rst, .sel(io_valid && region == 8'h84), .mem_ready_any(d_ack),
        .addr(io_addr[21:0]), .wdata(d_dat_w), .wstrb(io_wstrb),
        .ready(acc_ready), .rdata(acc_rdata),
        .dma_req, .dma_we, .dma_addr, .dma_wdata, .dma_gnt, .dma_rdata(mem_qb));

    // console, exit, cycle counter, unmapped
    logic        other_ack;
    logic [31:0] other_rdata, cyc_cnt;

    always_ff @(posedge clk) begin
        other_ack <= 1'b0;
        con_valid <= 1'b0;
        cyc_cnt   <= rst ? 32'd0 : cyc_cnt + 1'b1;
        if (rst) begin
            exit_valid <= 1'b0; exit_code <= '0;
        end else if (io_valid && region != 8'h84 && !other_ack) begin
            if (region == 8'h90 && |io_wstrb && io_addr[7:0] == 8'h00) begin
                con_valid <= 1'b1; con_char <= d_dat_w[7:0];
`ifndef SYNTHESIS
                $write("%c", d_dat_w[7:0]);
                $fflush();
`endif
            end
            if (region == 8'h90 && |io_wstrb && io_addr[7:0] == 8'h10) begin
                exit_valid <= 1'b1; exit_code <= d_dat_w;
            end
            other_rdata <= (region == 8'h90 && io_addr[7:0] == 8'h20) ? cyc_cnt : 32'h0;
            other_ack   <= 1'b1;
        end
    end

    assign d_ack   = d_ram_ack | acc_ready | other_ack;
    assign d_dat_r = d_ram_ack ? mem_qb : acc_ready ? acc_rdata : other_rdata;
endmodule
