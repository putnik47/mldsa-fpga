`timescale 1ps / 1ps

// Simulation of the whole board SoC (board_core.v) with the behavioural MIG model (mig_ui_model.v):
// the RAM starts with the application image (fw: make sim, "j 0x100" at address 0 instead of the boot loader),
// the test bench plays the host: waits for READY, sends the case file over the UART (sim_uart.hex,
// made by host/make_cases.py) and prints everything the board sends until the RESULT line.
// The UART runs with divider 60 in this build (fw/Makefile, target sim); one bit = divider + 2 cycles.
module tb_board;
    localparam integer BIT_PS   = 62 * 10000;      // (60 + 2) cycles of 10 ns
    localparam integer NBYTES   = 8177;            // size of sim_uart.hex: "T", length, case file
    localparam integer MAX_CYC  = 40_000_000;

    reg clk = 0;
    always #5000 clk = ~clk;                       // 100 MHz

    wire [3:0] led;
    wire       board_tx;
    reg        board_rx = 1'b1;

    wire         ui_clk, ui_rst, calib;
    wire [27:0]  app_addr;
    wire [2:0]   app_cmd;
    wire         app_en, app_wdf_end, app_wdf_wren, app_rd_data_valid, app_rdy, app_wdf_rdy;
    wire [127:0] app_wdf_data, app_rd_data;
    wire [15:0]  app_wdf_mask;

    board_core #(
        .FIRMWARE_FILE ("../../fw/sim_app.hex"),
        .ZETA_FILE     ("../../../ntt/zetas.mem"),
        .KEM_ZETA_FILE ("../../../kem/kem_zetas.mem")
    ) dut (
        .clk (clk), .led (led), .uart_tx (board_tx), .uart_rx (board_rx),
        .device_temp (12'd2626),            // 50 degrees C
        .ui_clk (ui_clk), .ui_clk_sync_rst (ui_rst), .calib_done (calib),
        .app_addr (app_addr), .app_cmd (app_cmd), .app_en (app_en),
        .app_wdf_data (app_wdf_data), .app_wdf_end (app_wdf_end), .app_wdf_mask (app_wdf_mask),
        .app_wdf_wren (app_wdf_wren), .app_rd_data (app_rd_data), .app_rd_data_valid (app_rd_data_valid),
        .app_rdy (app_rdy), .app_wdf_rdy (app_wdf_rdy));

    mig_ui_model #(.SEED(1)) u_mig (
        .ui_clk (ui_clk), .ui_clk_sync_rst (ui_rst), .init_calib_complete (calib),
        .app_addr (app_addr), .app_cmd (app_cmd), .app_en (app_en),
        .app_wdf_data (app_wdf_data), .app_wdf_end (app_wdf_end), .app_wdf_mask (app_wdf_mask),
        .app_wdf_wren (app_wdf_wren), .app_rd_data (app_rd_data), .app_rd_data_valid (app_rd_data_valid),
        .app_rdy (app_rdy), .app_wdf_rdy (app_wdf_rdy));

    // ---------------- host -> board ----------------
    reg [7:0] stream [0:NBYTES-1];
    initial $readmemh("../sim_uart.hex", stream);

    task send_byte(input [7:0] b);
        integer i;
        begin
            board_rx = 1'b0; #(BIT_PS);
            for (i = 0; i < 8; i = i + 1) begin board_rx = b[i]; #(BIT_PS); end
            board_rx = 1'b1; #(BIT_PS);
        end
    endtask

    // ---------------- board -> host: decode the UART, print, watch for READY and RESULT ----------------
    reg [8*8-1:0] last8 = 0;                       // last 8 characters
    reg           ready_seen = 0, result_seen = 0, line_end = 0;
    reg [7:0]     ch;
    integer       k;

    initial begin
        forever begin
            @(negedge board_tx);
            #(BIT_PS / 2);
            for (k = 0; k < 8; k = k + 1) begin #(BIT_PS); ch[k] = board_tx; end
            #(BIT_PS);
            if (ch != 8'h0d) $write("%c", ch);
            last8 = {last8[8*7-1:0], ch};
            if (last8[8*5-1:0] == "READY") ready_seen = 1;
            if (last8[8*7-1:0] == "RESULT:") result_seen = 1;
            if (result_seen && ch == 8'h0a) line_end = 1;
        end
    end

    integer n, cyc = 0;
    always @(posedge clk) begin
        cyc <= cyc + 1;
        if (cyc == MAX_CYC) begin
            $display("\nTB FAIL: timeout after %0d cycles", MAX_CYC);
            $finish;
        end
    end

    initial begin
        wait (ready_seen);
        #(BIT_PS * 20);
        for (n = 0; n < NBYTES; n = n + 1) send_byte(stream[n]);
        wait (line_end);
        if (u_mig.errors != 0) $display("TB FAIL: %0d MIG model errors", u_mig.errors);
        else if (led == 4'hF)  $display("TB PASS: board firmware reports PASS, LEDs = F, %0d cycles", cyc);
        else                   $display("TB FAIL: LEDs = %h", led);
        $finish;
    end
endmodule
