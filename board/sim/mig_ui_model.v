`timescale 1ps / 1ps

// Поведенческая модель native-интерфейса MIG (app_*) для быстрой проверки
// логики арбитра/мастеров — секунды вместо часов с настоящим MIG+DDR3.
//
// Что моделируется (и что проверяется):
//   * ui_clk 83.33 МГц, ui_clk_sync_rst, init_calib_complete с задержкой;
//   * app_rdy / app_wdf_rdy случайно пропадают (backpressure);
//   * данные записи можно подать раньше команды (как у MIG) — FIFO данных;
//   * память как у DDR3 x16 BL8: адрес бёрста = app_addr[27:3], младшие
//     3 бита при ЗАПИСИ игнорируются (как микросхема) — ненулевые биты
//     дают ERROR, т. к. это признак неверного отображения адреса;
//   * маска байтов: 1 = байт не пишется;
//   * чтения возвращаются со случайной задержкой, но строго в порядке
//     выдачи (как MIG с ORDERING="NORM"); когерентность read-after-write
//     по одному адресу соблюдается (запись применяется при приёме).
module mig_ui_model #(
    parameter integer SEED       = 1,
    parameter integer RDY_PCT    = 75,   // % тактов с app_rdy=1
    parameter integer WDF_PCT    = 80,   // % тактов с app_wdf_rdy=1
    parameter integer LAT_MIN    = 12,   // мин. задержка чтения, тактов ui_clk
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
    always #6000 ui_clk = ~ui_clk;   // 12 нс

    integer seed = SEED;
    integer cyc = 0;
    integer errors = 0;

    // память: ассоциативный массив по номеру бёрста
    reg [127:0] mem [integer];

    // FIFO данных записи
    reg [127:0] wq_d [0:63];
    reg [15:0]  wq_m [0:63];
    integer wq_wp = 0, wq_rp = 0;
    // команды записи, ждущие данных
    integer     pw_addr [0:63];
    integer     pw_wp = 0, pw_rp = 0;

    // очередь чтений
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
            // --- приём данных записи ---
            if (app_wdf_wren && app_wdf_rdy) begin
                if (!app_wdf_end) begin
                    $display("%t MIG_MODEL ERROR: app_wdf_end=0 (ожидается 1 для 4:1 BL8)", $time);
                    errors = errors + 1;
                end
                wq_d[wq_wp % 64] = app_wdf_data;
                wq_m[wq_wp % 64] = app_wdf_mask;
                wq_wp = wq_wp + 1;
            end

            // --- приём команды ---
            if (app_en && app_rdy) begin
                if (!init_calib_complete) begin
                    $display("%t MIG_MODEL ERROR: команда до init_calib_complete", $time);
                    errors = errors + 1;
                end
                if (app_addr[2:0] != 3'b000) begin
                    $display("%t MIG_MODEL ERROR: app_addr[2:0]=%0d != 0 (BL8: пакеты сольются)",
                             $time, app_addr[2:0]);
                    errors = errors + 1;
                end
                if (app_cmd == 3'b000) begin
                    pw_addr[pw_wp % 64] = app_addr[27:3];
                    pw_wp = pw_wp + 1;
                end else if (app_cmd == 3'b001) begin
                    // сначала довыполняем записи, у которых уже есть данные
                    // (иначе нарушили бы read-after-write)
                    while (pw_rp < pw_wp && wq_rp < wq_wp) begin
                        apply_write(pw_addr[pw_rp % 64], wq_d[wq_rp % 64], wq_m[wq_rp % 64]);
                        pw_rp = pw_rp + 1; wq_rp = wq_rp + 1;
                    end
                    if (pw_rp != pw_wp) begin
                        $display("%t MIG_MODEL ERROR: чтение при записи без данных", $time);
                        errors = errors + 1;
                    end
                    lat = LAT_MIN + ({$random(seed)} % LAT_RAND);
                    rq_last_t = (cyc + lat > rq_last_t) ? cyc + lat : rq_last_t + 1;
                    rq_d[rq_wp % 256] = mem_get(app_addr[27:3]);
                    rq_t[rq_wp % 256] = rq_last_t;
                    rq_wp = rq_wp + 1;
                    n_rd = n_rd + 1;
                    if (rq_wp - rq_rp > 32) begin
                        $display("%t MIG_MODEL ERROR: > 32 чтений в полёте", $time);
                        errors = errors + 1;
                    end
                end else begin
                    $display("%t MIG_MODEL ERROR: неизвестная команда %b", $time, app_cmd);
                    errors = errors + 1;
                end
            end

            // записи, для которых данные пришли позже команды
            while (pw_rp < pw_wp && wq_rp < wq_wp) begin
                apply_write(pw_addr[pw_rp % 64], wq_d[wq_rp % 64], wq_m[wq_rp % 64]);
                pw_rp = pw_rp + 1; wq_rp = wq_rp + 1;
            end
            if (wq_wp - wq_rp > 2 && pw_rp == pw_wp) begin
                // MIG допускает данные раньше команды, но не бесконечно
                $display("%t MIG_MODEL ERROR: данных записи больше, чем команд", $time);
                errors = errors + 1;
            end

            // --- выдача прочитанных данных, по порядку ---
            if (rq_rp < rq_wp && rq_t[rq_rp % 256] <= cyc) begin
                app_rd_data       <= rq_d[rq_rp % 256];
                app_rd_data_valid <= 1;
                rq_rp = rq_rp + 1;
            end

            // --- случайный backpressure ---
            app_rdy     <= ({$random(seed)} % 100) < RDY_PCT;
            app_wdf_rdy <= ({$random(seed)} % 100) < WDF_PCT;
        end
    end
endmodule
