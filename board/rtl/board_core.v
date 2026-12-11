`timescale 1ns / 1ps

// Board SoC for the Arty A7-35T: VexRiscv + 128 KB BRAM + UART + GPIO + DDR3 + ML-DSA / ML-KEM accelerators.
// The MIG and the DDR3 clocking are in board_top.v, so the same module runs in sim/tb_board.v with the
// behavioural MIG model.
//
// CPU: VexRiscv "standard" (RV32IM, 5-stage pipeline, 4 KB I-cache and D-cache, Wishbone), the same core and
// bus structure as github.com/putnik47/arty35t-vexriscv (src/vex_soc.v). Until 2026-12 this SoC used
// PicoRV32; VexRiscv needs about 3x fewer cycles for ML-KEM and ML-DSA (soc/soc_vex.sv vs soc/soc.sv).
//
// Memory map (CPU clock 100 MHz). The core treats byte addresses with bit 31 set as uncached IO.
//   0x0000_0000  BRAM 128 KB: 0x0000 secure boot ROM (24 KB, fw/boot.c; writes from the CPU and the DMA
//                are ignored, so not even an application can change the ROM or its public key),
//                0x6000 application, stack below 0x2_0000
//                (64 KB until ML-DSA-65 and 87, whose buffers need about 80 and 100 KB)
//                (port A: iBus, port B: dBus)
//   0x1000_0000  DDR3 256 MB, cached by the core (write-through D-cache), ddr3_wb_bridge -> ddr3_arbiter
//   0x8200_0000  GPIO -> LEDs
//   0x8200_0004  UART divider, 0x8200_0008 UART data (115200 baud)
//   0x8200_000C  cycle counter (the cycle CSR reads as 0 in this core variant)
//   0x8200_0010  die temperature, 12-bit XADC code: T = code * 503.975 / 4096 - 273.15 degrees C. The only
//                XADC of the device belongs to the MIG (its temperature monitor), which passes the code on.
//   0x8400_0000  accelerators: poly_arith, shake, rej_sampler, kem_poly, kem_sampler (map in mldsa_accel.sv)
//   0x9000_0020  cycle counter again, at the address of the simulation SoC soc_vex.sv (mldsa_regs.h)
//   other IO addresses read as 0
module board_core #(
    parameter FIRMWARE_FILE = "firmware.hex",
    parameter ZETA_FILE     = "zetas.mem",
    parameter KEM_ZETA_FILE = "kem_zetas.mem",
    parameter integer MEM_WORDS = 32768,
    parameter integer ROM_WORDS = 6144    // 24 KB at the start of the BRAM, write-protected
) (
    input  wire         clk,              // CLK100MHZ
    output wire [3:0]   led,
    output wire         uart_tx,
    input  wire         uart_rx,
    input  wire [11:0]  device_temp,      // from the MIG temperature monitor, another clock domain

    // MIG native interface (ui_clk domain)
    input  wire         ui_clk,
    input  wire         ui_clk_sync_rst,
    input  wire         calib_done,
    output wire [27:0]  app_addr,
    output wire [2:0]   app_cmd,
    output wire         app_en,
    output wire [127:0] app_wdf_data,
    output wire         app_wdf_end,
    output wire [15:0]  app_wdf_mask,
    output wire         app_wdf_wren,
    input  wire [127:0] app_rd_data,
    input  wire         app_rd_data_valid,
    input  wire         app_rdy,
    input  wire         app_wdf_rdy
);
    localparam integer AW = $clog2(MEM_WORDS);

    // ---------------- reset after configuration ----------------
    reg [3:0] rst_cnt = 0;
    reg       reset   = 1'b1;
    always @(posedge clk) begin
        if (rst_cnt != 4'hF) begin
            rst_cnt <= rst_cnt + 1'b1;
            reset   <= 1'b1;
        end else begin
            reset   <= 1'b0;
        end
    end

    // ---------------- CPU ----------------
    wire        i_cyc, i_stb, i_we;
    wire [29:0] i_adr;
    wire [31:0] i_dat_w;
    wire [3:0]  i_sel;
    wire [2:0]  i_cti;
    wire [1:0]  i_bte;
    wire        i_ack;
    wire [31:0] i_dat_r;

    wire        d_cyc, d_stb, d_we;
    wire [29:0] d_adr;
    wire [31:0] d_dat_w;
    wire [3:0]  d_sel;
    wire [2:0]  d_cti;
    wire [1:0]  d_bte;
    wire        d_ack;
    reg  [31:0] d_dat_r;

    VexRiscv u_cpu (
        .externalResetVector    (32'h0000_0000),
        .timerInterrupt         (1'b0),
        .softwareInterrupt      (1'b0),
        .externalInterruptArray (32'h0),
        .iBusWishbone_CYC (i_cyc), .iBusWishbone_STB (i_stb), .iBusWishbone_ACK (i_ack),
        .iBusWishbone_WE  (i_we),  .iBusWishbone_ADR (i_adr), .iBusWishbone_DAT_MISO (i_dat_r),
        .iBusWishbone_DAT_MOSI (i_dat_w), .iBusWishbone_SEL (i_sel), .iBusWishbone_ERR (1'b0),
        .iBusWishbone_CTI (i_cti), .iBusWishbone_BTE (i_bte),
        .dBusWishbone_CYC (d_cyc), .dBusWishbone_STB (d_stb), .dBusWishbone_ACK (d_ack),
        .dBusWishbone_WE  (d_we),  .dBusWishbone_ADR (d_adr), .dBusWishbone_DAT_MISO (d_dat_r),
        .dBusWishbone_DAT_MOSI (d_dat_w), .dBusWishbone_SEL (d_sel), .dBusWishbone_ERR (1'b0),
        .dBusWishbone_CTI (d_cti), .dBusWishbone_BTE (d_bte),
        .clk (clk), .reset (reset));

    // address decoding (word address: byte address [31:28] = adr[29:26])
    wire i_ddr = (i_adr[29:26] == 4'h1);
    wire d_io  =  d_adr[29];
    wire d_ddr = !d_io && (d_adr[29:26] == 4'h1);
    wire d_ram = !d_io && !d_ddr;

    // ---------------- BRAM: port A = iBus, port B = dBus and the accelerator DMA (dBus first) ----------------
    wire        dma_req, dma_we;
    wire [29:0] dma_addr;
    wire [31:0] dma_wdata;
    reg [31:0] mem [0:MEM_WORDS-1];
    initial if (FIRMWARE_FILE != "") $readmemh(FIRMWARE_FILE, mem);

    reg [31:0] mem_qa, mem_qb;
    reg        i_ram_ack = 1'b0, d_ram_ack = 1'b0;
    wire i_ram_req = i_cyc && i_stb && !i_ddr && !i_ram_ack;
    wire d_ram_req = d_cyc && d_stb && d_ram  && !d_ram_ack;
    wire dma_gnt   = dma_req && !d_ram_req;
    // one write port for both masters, so that synthesis still infers block RAM
    wire [AW-1:0] b_addr  = dma_gnt ? dma_addr[AW-1:0] : d_adr[AW-1:0];
    // the boot ROM is read-only: the address is the one the BRAM sees, so aliases above 128 KB are covered too
    wire          b_rom   = b_addr < ROM_WORDS;
    wire [3:0]    b_we    = b_rom ? 4'b0 : (d_ram_req && d_we) ? d_sel : {4{dma_gnt && dma_we}};
    wire [31:0]   b_wdata = dma_gnt ? dma_wdata : d_dat_w;

    always @(posedge clk) begin
        mem_qa    <= mem[i_adr[AW-1:0]];
        i_ram_ack <= i_ram_req && !reset;
    end
    integer b;
    always @(posedge clk) begin
        for (b = 0; b < 4; b = b + 1)
            if (b_we[b]) mem[b_addr][b*8 +: 8] <= b_wdata[b*8 +: 8];
        mem_qb    <= mem[b_addr];
        d_ram_ack <= d_ram_req && !reset;
    end

    // ---------------- DDR3: iBus and dBus share one bridge (the owner keeps it while CYC is high) ----------------
    localparam O_NONE = 2'd0, O_I = 2'd1, O_D = 2'd2;
    reg [1:0] owner = O_NONE;
    wire i_ddr_req = i_cyc && i_stb && i_ddr;
    wire d_ddr_req = d_cyc && d_stb && d_ddr;
    always @(posedge clk) begin
        if (reset) owner <= O_NONE;
        else case (owner)
            O_NONE: if (d_ddr_req) owner <= O_D; else if (i_ddr_req) owner <= O_I;
            O_I:    if (!i_cyc) owner <= O_NONE;
            O_D:    if (!d_cyc) owner <= O_NONE;
            default: owner <= O_NONE;
        endcase
    end

    wire        br_cyc = (owner == O_I) ? (i_cyc && i_ddr) : (owner == O_D) ? (d_cyc && d_ddr) : 1'b0;
    wire        br_stb = (owner == O_I) ? i_stb : d_stb;
    wire        br_we  = (owner == O_I) ? 1'b0  : d_we;
    wire [29:0] br_adr = (owner == O_I) ? i_adr : d_adr;
    wire [2:0]  br_cti = (owner == O_I) ? i_cti : d_cti;
    wire        br_ack;
    wire [31:0] br_dat_r;

    wire [1:0]   rq_v, rq_r, rq_w, rs_v;
    wire [47:0]  rq_l;
    wire [255:0] rq_d;
    wire [31:0]  rq_m;
    wire [127:0] rs_d;

    ddr3_wb_bridge u_bridge (
        .clk (clk), .reset (reset),
        .wb_cyc (br_cyc), .wb_stb (br_stb), .wb_we (br_we), .wb_adr (br_adr),
        .wb_dat_w (d_dat_w), .wb_sel (d_sel), .wb_cti (br_cti),
        .wb_ack (br_ack), .wb_dat_r (br_dat_r), .busy (),
        .ui_clk (ui_clk), .ui_rst (ui_clk_sync_rst),
        .p_valid (rq_v[0]), .p_ready (rq_r[0]), .p_write (rq_w[0]),
        .p_line (rq_l[23:0]), .p_wdata (rq_d[127:0]), .p_wmask (rq_m[15:0]),
        .p_rsp_valid (rs_v[0]), .p_rsp_data (rs_d));

    // port 1 of the arbiter is unused (the PicoRV32 SoC had a traffic DMA engine there)
    assign rq_v[1] = 1'b0;
    assign rq_w[1] = 1'b0;
    assign rq_l[47:24] = 24'h0;
    assign rq_d[255:128] = 128'h0;
    assign rq_m[31:16] = 16'h0;

    ddr3_arbiter #(.NPORTS(2), .MAX_RD(32)) u_arb (
        .clk (ui_clk), .rst (ui_clk_sync_rst), .calib_done (calib_done),
        .req_valid (rq_v), .req_ready (rq_r), .req_write (rq_w),
        .req_line (rq_l), .req_wdata (rq_d), .req_wmask (rq_m),
        .rsp_valid (rs_v), .rsp_data (rs_d),
        .app_addr (app_addr), .app_cmd (app_cmd), .app_en (app_en),
        .app_wdf_data (app_wdf_data), .app_wdf_end (app_wdf_end),
        .app_wdf_mask (app_wdf_mask), .app_wdf_wren (app_wdf_wren),
        .app_rd_data (app_rd_data), .app_rd_data_valid (app_rd_data_valid),
        .app_rdy (app_rdy), .app_wdf_rdy (app_wdf_rdy));

    assign i_ack   = i_ram_ack || (owner == O_I && br_ack);
    assign i_dat_r = i_ram_ack ? mem_qa : br_dat_r;

    // ---------------- IO (bit 31 set; the peripherals see the address without it) ----------------
    wire [31:0] io_addr  = {1'b0, d_adr[28:0], 2'b00};
    wire        io_valid = d_cyc && d_stb && d_io;
    wire [3:0]  io_wstrb = d_we ? d_sel : 4'b0;

    // GPIO, UART, cycle counter: 0x0200_0000..0x0200_000F, cycle counter also at 0x1000_0020
    wire        loc_sel = io_valid && (io_addr[31:4] == 28'h020_0000);
    wire        cyc_sel = io_valid && (io_addr == 32'h1000_0020);
    wire        tmp_sel = io_valid && (io_addr == 32'h0200_0010);
    wire [1:0]  loc_reg = io_addr[3:2];
    reg         loc_ack = 1'b0;
    reg  [31:0] loc_q   = 32'h0;
    wire        loc_req = loc_sel && !loc_ack;

    // die temperature: changes every few ms, so two flops and "the same value twice" are enough
    (* ASYNC_REG = "TRUE" *) reg [11:0] temp_s1 = 12'h0, temp_s2 = 12'h0;
    reg [11:0] temp_s3 = 12'h0, temp_q = 12'h0;
    always @(posedge clk) begin
        temp_s1 <= device_temp;
        temp_s2 <= temp_s1;
        temp_s3 <= temp_s2;
        if (temp_s2 == temp_s3) temp_q <= temp_s3;
    end

    reg  [31:0] gpio_reg  = 32'h0;
    reg  [31:0] cycle_cnt = 32'h0;
    always @(posedge clk) cycle_cnt <= cycle_cnt + 1'b1;
    assign led = gpio_reg[3:0];

    wire [31:0] uart_div_do, uart_dat_do;
    wire        uart_dat_wait;
    wire        uart_dat_we = loc_req && loc_reg == 2'd2 &&  d_we && d_sel[0];
    wire        uart_dat_re = loc_req && loc_reg == 2'd2 && !d_we;

    simpleuart #(.DEFAULT_DIV(868)) u_uart (     // 100 MHz / 115200
        .clk (clk), .resetn (!reset), .ser_tx (uart_tx), .ser_rx (uart_rx),
        .reg_div_we ((loc_req && loc_reg == 2'd1 && d_we) ? d_sel : 4'b0),
        .reg_div_di (d_dat_w), .reg_div_do (uart_div_do),
        .reg_dat_we (uart_dat_we), .reg_dat_re (uart_dat_re),
        .reg_dat_di (d_dat_w), .reg_dat_do (uart_dat_do), .reg_dat_wait (uart_dat_wait));

    always @(posedge clk) begin
        loc_ack <= 1'b0;
        if (reset) gpio_reg <= 32'h0;
        else if (loc_req) case (loc_reg)
            2'd0: begin
                if (d_we) for (b = 0; b < 4; b = b + 1)
                    if (d_sel[b]) gpio_reg[b*8 +: 8] <= d_dat_w[b*8 +: 8];
                loc_q <= gpio_reg; loc_ack <= 1'b1;
            end
            2'd1: begin loc_q <= uart_div_do; loc_ack <= 1'b1; end
            2'd2: if (!(uart_dat_we && uart_dat_wait)) begin loc_q <= uart_dat_do; loc_ack <= 1'b1; end
            2'd3: begin loc_q <= cycle_cnt; loc_ack <= 1'b1; end
        endcase
        else if (cyc_sel && !loc_ack) begin loc_q <= cycle_cnt; loc_ack <= 1'b1; end
        else if (tmp_sel && !loc_ack) begin loc_q <= {20'h0, temp_q}; loc_ack <= 1'b1; end
    end

    // accelerators: 0x0400_0000..0x04FF_FFFF
    wire        acc_sel = io_valid && (io_addr[31:24] == 8'h04);
    wire        acc_ready;
    wire [31:0] acc_rdata;

    mldsa_accel #(.ZETA_FILE(ZETA_FILE), .KEM_ZETA_FILE(KEM_ZETA_FILE)) u_mldsa (
        .clk (clk), .rst (reset),
        .sel (acc_sel), .mem_ready_any (d_ack),
        .addr (io_addr[21:0]), .wdata (d_dat_w), .wstrb (io_wstrb),
        .ready (acc_ready), .rdata (acc_rdata),
        .dma_req (dma_req), .dma_we (dma_we), .dma_addr (dma_addr), .dma_wdata (dma_wdata),
        .dma_gnt (dma_gnt), .dma_rdata (mem_qb));

    // IO addresses with no device answer 0 instead of hanging the core
    reg nul_ack = 1'b0;
    always @(posedge clk)
        nul_ack <= io_valid && !loc_sel && !cyc_sel && !tmp_sel && !acc_sel && !nul_ack;

    // ---------------- dBus response ----------------
    assign d_ack = d_ram_ack || (owner == O_D && br_ack) || loc_ack || acc_ready || nul_ack;
    always @* begin
        if      (owner == O_D && br_ack) d_dat_r = br_dat_r;
        else if (loc_ack)                d_dat_r = loc_q;
        else if (acc_ready)              d_dat_r = acc_rdata;
        else if (nul_ack)                d_dat_r = 32'h0;
        else                             d_dat_r = mem_qb;
    end
endmodule
