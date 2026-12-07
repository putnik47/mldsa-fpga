`timescale 1ns / 1ps

// Arty A7-35T SoC for ML-DSA, everything except the clocking and the MIG IP (those are in board_top.v),
// so the same core runs in simulation with the behavioural MIG model (sim/mig_ui_model.v).
//
// Based on github.com/putnik47/arty35t-picorv32 (CPU, BRAM, UART, DDR3 arbiter, cache, traffic DMA);
// the Ethernet MAC is left out and the ML-DSA accelerators (soc/mldsa_accel.sv) are added.
//
// Memory map (CPU clock 100 MHz)
//   0x0000_0000  BRAM 64 KB: 0x0000 UART boot loader, 0x0100 application, stack below 0x1_0000
//   0x0200_0000  GPIO -> LEDs
//   0x0200_0004  UART divider, 0x0200_0008 UART data (115200 baud)
//   0x0300_0000  DDR3 traffic DMA registers (ddr3_dma.v) and CPU cache counters
//   0x0400_0000  ML-DSA / ML-KEM accelerators: poly_arith, shake, rej_sampler, kem_poly, kem_sampler
//                (register map in mldsa_accel.sv)
//   0x1000_0000  DDR3 256 MB through ddr3_adapter (4 KB cache) and ddr3_arbiter
module board_core #(
    parameter FIRMWARE_FILE = "firmware.hex",
    parameter ZETA_FILE     = "zetas.mem",
    parameter KEM_ZETA_FILE = "kem_zetas.mem",
    parameter integer MEM_WORDS = 16384
) (
    input  wire         clk,              // CLK100MHZ
    output wire [3:0]   led,
    output wire         uart_tx,
    input  wire         uart_rx,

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
    localparam [31:0] STACKADDR     = 4 * MEM_WORDS;
    localparam [31:0] GPIO_ADDR     = 32'h0200_0000;
    localparam [31:0] UART_DIV_ADDR = 32'h0200_0004;
    localparam [31:0] UART_DAT_ADDR = 32'h0200_0008;

    // ---------------- reset after configuration ----------------
    reg [3:0] rst_cnt = 0;
    reg       resetn  = 1'b0;
    always @(posedge clk) begin
        if (rst_cnt != 4'hF) begin
            rst_cnt <= rst_cnt + 1'b1;
            resetn  <= 1'b0;
        end else begin
            resetn <= 1'b1;
        end
    end

    // ---------------- CPU bus ----------------
    wire        mem_valid, mem_instr, mem_ready;
    wire [31:0] mem_addr, mem_wdata, mem_rdata;
    wire [3:0]  mem_wstrb;
    wire        mem_la_read;
    wire [31:0] mem_la_addr;

    // BRAM, no wait state (look-ahead address from PicoRV32)
    wire        ram_ready;
    wire [31:0] ram_rdata;

    board_ram #(.WORDS(MEM_WORDS), .INIT_FILE(FIRMWARE_FILE), .ZERO_WAIT(1)) u_ram (
        .clk (clk), .mem_valid (mem_valid), .mem_ready_any (mem_ready),
        .mem_addr (mem_addr), .mem_wdata (mem_wdata), .mem_wstrb (mem_wstrb),
        .mem_la_read (mem_la_read), .mem_la_addr (mem_la_addr),
        .ready (ram_ready), .rdata (ram_rdata));

    // GPIO
    wire        gpio_sel   = mem_valid && (mem_addr == GPIO_ADDR);
    reg         gpio_ready = 1'b0;
    reg  [31:0] gpio_reg   = 32'h0;
    always @(posedge clk) begin
        gpio_ready <= gpio_sel && !mem_ready;
        if (gpio_sel && !mem_ready && mem_wstrb[0]) gpio_reg[7:0] <= mem_wdata[7:0];
    end
    assign led = gpio_reg[3:0];

    // UART (simpleuart from PicoRV32)
    wire        uart_div_sel = mem_valid && (mem_addr == UART_DIV_ADDR);
    wire        uart_dat_sel = mem_valid && (mem_addr == UART_DAT_ADDR);
    wire [31:0] uart_div_do, uart_dat_do;
    wire        uart_dat_wait;

    simpleuart #(.DEFAULT_DIV(868)) u_uart (     // 100 MHz / 115200
        .clk (clk), .resetn (resetn), .ser_tx (uart_tx), .ser_rx (uart_rx),
        .reg_div_we (uart_div_sel ? mem_wstrb : 4'b0), .reg_div_di (mem_wdata), .reg_div_do (uart_div_do),
        .reg_dat_we (uart_dat_sel ? mem_wstrb[0] : 1'b0), .reg_dat_re (uart_dat_sel && !mem_wstrb),
        .reg_dat_di (mem_wdata), .reg_dat_do (uart_dat_do), .reg_dat_wait (uart_dat_wait));

    // ML-DSA accelerators
    wire        acc_ready;
    wire [31:0] acc_rdata;

    mldsa_accel #(.ZETA_FILE(ZETA_FILE), .KEM_ZETA_FILE(KEM_ZETA_FILE)) u_mldsa (
        .clk (clk), .rst (!resetn),
        .sel (mem_valid && mem_addr[31:24] == 8'h04), .mem_ready_any (mem_ready),
        .addr (mem_addr[21:0]), .wdata (mem_wdata), .wstrb (mem_wstrb),
        .ready (acc_ready), .rdata (acc_rdata));

    // ---------------- DDR3: CPU port (adapter with cache) and DMA port, round-robin arbiter ----------------
    wire [1:0]   arb_req_valid, arb_req_ready, arb_req_write, arb_rsp_valid;
    wire [47:0]  arb_req_line;
    wire [255:0] arb_req_wdata;
    wire [31:0]  arb_req_wmask;
    wire [127:0] arb_rsp_data;

    ddr3_arbiter #(.NPORTS(2), .MAX_RD(32)) u_ddr3_arb (
        .clk (ui_clk), .rst (ui_clk_sync_rst), .calib_done (calib_done),
        .req_valid (arb_req_valid), .req_ready (arb_req_ready), .req_write (arb_req_write),
        .req_line (arb_req_line), .req_wdata (arb_req_wdata), .req_wmask (arb_req_wmask),
        .rsp_valid (arb_rsp_valid), .rsp_data (arb_rsp_data),
        .app_addr (app_addr), .app_cmd (app_cmd), .app_en (app_en),
        .app_wdf_data (app_wdf_data), .app_wdf_end (app_wdf_end), .app_wdf_mask (app_wdf_mask),
        .app_wdf_wren (app_wdf_wren), .app_rd_data (app_rd_data), .app_rd_data_valid (app_rd_data_valid),
        .app_rdy (app_rdy), .app_wdf_rdy (app_wdf_rdy));

    wire        cache_inv, ddr3_cpu_busy;
    wire [31:0] cache_hits, cache_miss;
    wire        ddr3_mem_ready, dma_mem_ready;
    wire [31:0] ddr3_mem_rdata, dma_mem_rdata;

    ddr3_adapter u_ddr3_adapter (
        .clk (clk), .resetn (resetn),
        .mem_valid (mem_valid), .mem_addr (mem_addr), .mem_wdata (mem_wdata), .mem_wstrb (mem_wstrb),
        .mem_ready (ddr3_mem_ready), .mem_rdata (ddr3_mem_rdata),
        .inv_all (cache_inv), .busy (ddr3_cpu_busy), .hit_cnt (cache_hits), .miss_cnt (cache_miss),
        .ui_clk (ui_clk), .ui_clk_sync_rst (ui_clk_sync_rst),
        .p_valid (arb_req_valid[0]), .p_ready (arb_req_ready[0]), .p_write (arb_req_write[0]),
        .p_line (arb_req_line[23:0]), .p_wdata (arb_req_wdata[127:0]), .p_wmask (arb_req_wmask[15:0]),
        .p_rsp_valid (arb_rsp_valid[0]), .p_rsp_data (arb_rsp_data));

    ddr3_dma u_ddr3_dma (
        .clk (clk), .resetn (resetn),
        .mem_valid (mem_valid), .mem_addr (mem_addr), .mem_wdata (mem_wdata), .mem_wstrb (mem_wstrb),
        .mem_ready (dma_mem_ready), .mem_rdata (dma_mem_rdata),
        .hold (ddr3_cpu_busy), .inv_all (cache_inv), .c_hits (cache_hits), .c_miss (cache_miss),
        .ui_clk (ui_clk), .ui_clk_sync_rst (ui_clk_sync_rst),
        .p_valid (arb_req_valid[1]), .p_ready (arb_req_ready[1]), .p_write (arb_req_write[1]),
        .p_line (arb_req_line[47:24]), .p_wdata (arb_req_wdata[255:128]), .p_wmask (arb_req_wmask[31:16]),
        .p_rsp_valid (arb_rsp_valid[1]), .p_rsp_data (arb_rsp_data));

    // ---------------- bus read mux ----------------
    assign mem_ready = ram_ready || gpio_ready || uart_div_sel || (uart_dat_sel && !uart_dat_wait) ||
                       acc_ready || ddr3_mem_ready || dma_mem_ready;
    assign mem_rdata = ram_ready      ? ram_rdata      :
                       gpio_ready     ? gpio_reg       :
                       uart_div_sel   ? uart_div_do    :
                       uart_dat_sel   ? uart_dat_do    :
                       acc_ready      ? acc_rdata      :
                       ddr3_mem_ready ? ddr3_mem_rdata :
                       dma_mem_ready  ? dma_mem_rdata  : 32'h0;

    // ---------------- CPU ----------------
    picorv32 #(
        .STACKADDR       (STACKADDR),
        .PROGADDR_RESET  (32'h0000_0000),
        .ENABLE_COUNTERS (1),
        .ENABLE_MUL      (0),
        .ENABLE_FAST_MUL (1),
        .ENABLE_DIV      (1),
        .ENABLE_IRQ      (0),
        .COMPRESSED_ISA  (0),
        .BARREL_SHIFTER  (1)
    ) u_cpu (
        .clk (clk), .resetn (resetn), .trap (),
        .mem_valid (mem_valid), .mem_instr (mem_instr), .mem_ready (mem_ready),
        .mem_addr (mem_addr), .mem_wdata (mem_wdata), .mem_wstrb (mem_wstrb), .mem_rdata (mem_rdata),
        .mem_la_read (mem_la_read), .mem_la_write (), .mem_la_addr (mem_la_addr),
        .mem_la_wdata (), .mem_la_wstrb (),
        .pcpi_valid (), .pcpi_insn (), .pcpi_rs1 (), .pcpi_rs2 (),
        .pcpi_wr (1'b0), .pcpi_rd (32'd0), .pcpi_wait (1'b0), .pcpi_ready (1'b0),
        .irq (32'h0), .eoi (), .trace_valid (), .trace_data ());
endmodule
