`timescale 1ps / 1ps

// Behavioural model of the MIG native interface (app_*) for fast checks of
// the arbiter and the masters: seconds instead of hours with the real MIG+DDR3.
//
// What is modelled (and checked):
//   * ui_clk 83.33 MHz, ui_clk_sync_rst, init_calib_complete after a delay;
//   * app_rdy / app_wdf_rdy drop at random (backpressure);
//   * write data may come before the command (as in MIG): a data FIFO;
//   * memory like DDR3 x16 BL8: burst address = app_addr[27:3]; the 3 low
//     bits are ignored on WRITE (as by the device), and non-zero bits give
//     an ERROR because they mean a wrong address mapping;
//   * byte mask: 1 = the byte is not written;
//   * reads return after a random delay but strictly in issue order
//     (as MIG with ORDERING="NORM"); read-after-write coherency on the same
//     address holds (a write is applied when it is accepted).
module mig_ui_model #(
    parameter integer SEED       = 1,
    parameter integer RDY_PCT    = 75,   // % of cycles with app_rdy=1
    parameter integer WDF_PCT    = 80,   // % of cycles with app_wdf_rdy=1
    parameter integer LAT_MIN    = 12,   // min read latency, ui_clk cycles
    parameter integer LAT_RAND   = 16
) (
    output reg          ui_clk = 0,
    output reg          ui_clk_sync_rst = 1,
    output reg          init_calib_complete = 0,

    input  wire [27:0]  app_addr,
    input  wire [2:0]   app_cmd,
    input  wire         app_en,
    input  wire [127:0] app_wdf_data,
    input  wire         app_wdf_end,
    input  wire [15:0]  app_wdf_mask,
    input  wire         app_wdf_wren,
    output reg  [127:0] app_rd_data = 0,
    output reg          app_rd_data_valid = 0,
    output reg          app_rdy = 0,
    output reg          app_wdf_rdy = 0
);
    always #6000 ui_clk = ~ui_clk;   // 12 ns

    integer seed = SEED;
    integer cyc = 0;
    integer errors = 0;

    // memory: associative array indexed by burst number
    reg [127:0] mem [integer];

    // write data FIFO
    reg [127:0] wq_d [0:63];
    reg [15:0]  wq_m [0:63];
    integer wq_wp = 0, wq_rp = 0;
    // write commands waiting for data
    integer     pw_addr [0:63];
    integer     pw_wp = 0, pw_rp = 0;

    // read queue
    reg [127:0] rq_d [0:255];
    integer     rq_t [0:255];
    integer     rq_wp = 0, rq_rp = 0, rq_last_t = 0;

    integer n_wr = 0, n_rd = 0, lat;

    function [127:0] mem_get(input integer a);
        mem_get = mem.exists(a) ? mem[a] : 128'h0;
    endfunction

    task apply_write(input integer a, input [127:0] d, input [15:0] m);
        integer b; reg [127:0] v;
        begin
            v = mem_get(a);
            for (b = 0; b < 16; b = b + 1)
                if (!m[b]) v[b*8 +: 8] = d[b*8 +: 8];
            mem[a] = v;
            n_wr = n_wr + 1;
        end
    endtask

    always @(posedge ui_clk) begin
        cyc = cyc + 1;
        if (cyc == 5)  ui_clk_sync_rst <= 0;
        if (cyc == 40) init_calib_complete <= 1;

        app_rd_data_valid <= 0;

        if (!ui_clk_sync_rst) begin
            // --- accept write data ---
            if (app_wdf_wren && app_wdf_rdy) begin
                if (!app_wdf_end) begin
                    $display("%t MIG_MODEL ERROR: app_wdf_end=0 (expected 1 for 4:1 BL8)", $time);
                    errors = errors + 1;
                end
                wq_d[wq_wp % 64] = app_wdf_data;
                wq_m[wq_wp % 64] = app_wdf_mask;
                wq_wp = wq_wp + 1;
            end

            // --- accept a command ---
            if (app_en && app_rdy) begin
                if (!init_calib_complete) begin
                    $display("%t MIG_MODEL ERROR: command before init_calib_complete", $time);
                    errors = errors + 1;
                end
                if (app_addr[2:0] != 3'b000) begin
                    $display("%t MIG_MODEL ERROR: app_addr[2:0]=%0d != 0 (BL8: packets would merge)",
                             $time, app_addr[2:0]);
                    errors = errors + 1;
                end
                if (app_cmd == 3'b000) begin
                    pw_addr[pw_wp % 64] = app_addr[27:3];
                    pw_wp = pw_wp + 1;
                end else if (app_cmd == 3'b001) begin
                    // first complete the writes that already have data
                    // (otherwise read-after-write would break)
                    while (pw_rp < pw_wp && wq_rp < wq_wp) begin
                        apply_write(pw_addr[pw_rp % 64], wq_d[wq_rp % 64], wq_m[wq_rp % 64]);
                        pw_rp = pw_rp + 1; wq_rp = wq_rp + 1;
                    end
                    if (pw_rp != pw_wp) begin
                        $display("%t MIG_MODEL ERROR: read while a write has no data", $time);
                        errors = errors + 1;
                    end
                    lat = LAT_MIN + ({$random(seed)} % LAT_RAND);
                    rq_last_t = (cyc + lat > rq_last_t) ? cyc + lat : rq_last_t + 1;
                    rq_d[rq_wp % 256] = mem_get(app_addr[27:3]);
                    rq_t[rq_wp % 256] = rq_last_t;
                    rq_wp = rq_wp + 1;
                    n_rd = n_rd + 1;
                    if (rq_wp - rq_rp > 32) begin
                        $display("%t MIG_MODEL ERROR: > 32 reads in flight", $time);
                        errors = errors + 1;
                    end
                end else begin
                    $display("%t MIG_MODEL ERROR: unknown command %b", $time, app_cmd);
                    errors = errors + 1;
                end
            end

            // writes whose data came after the command
            while (pw_rp < pw_wp && wq_rp < wq_wp) begin
                apply_write(pw_addr[pw_rp % 64], wq_d[wq_rp % 64], wq_m[wq_rp % 64]);
                pw_rp = pw_rp + 1; wq_rp = wq_rp + 1;
            end
            if (wq_wp - wq_rp > 2 && pw_rp == pw_wp) begin
                // MIG allows data before the command, but not without limit
                $display("%t MIG_MODEL ERROR: more write data than commands", $time);
                errors = errors + 1;
            end

            // --- return read data, in order ---
            if (rq_rp < rq_wp && rq_t[rq_rp % 256] <= cyc) begin
                app_rd_data       <= rq_d[rq_rp % 256];
                app_rd_data_valid <= 1;
                rq_rp = rq_rp + 1;
            end

            // --- random backpressure ---
            app_rdy     <= ({$random(seed)} % 100) < RDY_PCT;
            app_wdf_rdy <= ({$random(seed)} % 100) < WDF_PCT;
        end
    end
endmodule
