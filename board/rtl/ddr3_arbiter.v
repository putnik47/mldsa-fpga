`timescale 1ns / 1ps

// Многоканальный арбитр перед native-интерфейсом MIG (домен ui_clk).
//
// Идеи взяты из HSSDRC (opencores.org/projects/hssdrc, hssdrc_arbiter_in +
// sys_chid_i/sys_chid_o), но перенесены на уровень выше: банками, refresh
// и таймингами DDR3 и так управляет MIG (у него свои bank machines), а
// наша задача — НЕ ДАВАТЬ ЕМУ ПРОСТАИВАТЬ и раздавать доступ нескольким
// мастерам:
//
//   * NPORTS запросных портов, round-robin между ними (как arbiter_in у
//     HSSDRC выбирает декодер), чтобы DMA не мог «задушить» CPU и наоборот;
//   * конвейер команд: порт может выдавать новые запросы, не дожидаясь
//     данных предыдущих чтений, — до MAX_RD чтений одновременно «в полёте»
//     (у MIG 32 буфера чтения, DATA_BUF_ADDR_WIDTH = 5);
//   * аналог chid: на каждое выданное чтение в tag-FIFO кладётся номер
//     порта. MIG (ORDERING = "NORM") возвращает данные чтений в порядке
//     выдачи команд, поэтому голова FIFO всегда говорит, чей это ответ.
//     Ответы идут без обратного давления (как sys_vld_rdata у HSSDRC) —
//     порт обязан принять rsp_valid в любой такт.
//
// Один пакет = 128 бит = полный BL8-бёрст микросхемы x16 (8 бит-тактов по
// 16 бит). app_addr у MIG адресует 16-битные слова (столбцы), поэтому
// номер пакета (line) надо сдвигать на 3: app_addr = {rank, line, 3'b000}.
// Для BL8 младшие 3 бита столбца при записи микросхема игнорирует, а при
// чтении они задают порядок слов в бёрсте (critical word first) — так что
// без сдвига соседние пакеты 0..7 попадали бы в ОДИН бёрст.
//
// Порт: valid/ready, valid не должен зависеть от ready. ready даётся
// только в такт, когда запрос действительно забирается в выходной слот.
module ddr3_arbiter #(
    parameter integer NPORTS = 2,
    parameter integer MAX_RD = 32   // степень двойки, <= 32
) (
    input  wire                   clk,          // ui_clk
    input  wire                   rst,          // ui_clk_sync_rst (активный ВЫСОКИЙ)
    input  wire                   calib_done,   // init_calib_complete

    input  wire [NPORTS-1:0]      req_valid,
    output reg  [NPORTS-1:0]      req_ready,
    input  wire [NPORTS-1:0]      req_write,
    input  wire [NPORTS*24-1:0]   req_line,     // номер 16-байтного пакета (256 МБ окно)
    input  wire [NPORTS*128-1:0]  req_wdata,
    input  wire [NPORTS*16-1:0]   req_wmask,    // 1 = НЕ писать байт (как app_wdf_mask)

    output reg  [NPORTS-1:0]      rsp_valid,    // один такт, без backpressure
    output reg  [127:0]           rsp_data,     // общая шина данных, valid — по порту

    output wire [27:0]            app_addr,
    output wire [2:0]             app_cmd,
    output wire                   app_en,
    output wire [127:0]           app_wdf_data,
    output wire                   app_wdf_end,
    output wire [15:0]            app_wdf_mask,
    output wire                   app_wdf_wren,
    input  wire [127:0]           app_rd_data,
    input  wire                   app_rd_data_valid,
    input  wire                   app_rdy,
    input  wire                   app_wdf_rdy
);

    localparam integer PW  = (NPORTS > 1) ? $clog2(NPORTS) : 1;
    localparam integer TW  = $clog2(MAX_RD);

    localparam [2:0] CMD_WRITE = 3'b000;
    localparam [2:0] CMD_READ  = 3'b001;

    // ---------------------------------------------------------------
    // Выходной слот: одна команда, выставленная в MIG
    // ---------------------------------------------------------------
    reg          s_valid = 1'b0;
    reg          s_write = 1'b0;
    reg  [23:0]  s_line  = 24'h0;
    reg  [127:0] s_wdata = 128'h0;
    reg  [15:0]  s_wmask = 16'h0;
    reg  [PW-1:0] s_port = {PW{1'b0}};

    // Запись принимается атомарно: команда и данные в ОДИН такт. app_en
    // держим только когда готов и FIFO данных записи, а app_wdf_wren —
    // только когда готов приём команд. Снимать app_en/app_wdf_wren до
    // принятия интерфейс MIG позволяет (это обычный valid/ready).
    wire fire = s_valid && app_rdy && (!s_write || app_wdf_rdy);

    assign app_en       = s_valid && (!s_write || app_wdf_rdy);
    assign app_cmd      = s_write ? CMD_WRITE : CMD_READ;
    assign app_addr     = {1'b0, s_line, 3'b000};
    assign app_wdf_wren = s_valid && s_write && app_rdy;
    assign app_wdf_end  = app_wdf_wren;           // 4:1 + BL8: один бит-такт UI на пакет
    assign app_wdf_data = s_wdata;
    assign app_wdf_mask = s_wmask;

    wire slot_load = !s_valid || fire;

    // ---------------------------------------------------------------
    // Учёт чтений «в полёте». Резервируем место в момент загрузки чтения
    // в слот (а не при выдаче в MIG), освобождаем по app_rd_data_valid —
    // тогда tag-FIFO никогда не переполнится.
    // ---------------------------------------------------------------
    reg  [TW:0] rd_cnt = {(TW+1){1'b0}};
    wire        rd_room = (rd_cnt < MAX_RD);

    // ---------------------------------------------------------------
    // Round-robin: перебираем порты, начиная со следующего за последним
    // получившим доступ.
    // ---------------------------------------------------------------
    reg  [PW-1:0] last = {PW{1'b0}};
    reg  [NPORTS-1:0] cand;
    reg  [PW-1:0] gidx;
    reg           gfound;
    integer i, k;

    always @* begin
        for (i = 0; i < NPORTS; i = i + 1)
            cand[i] = req_valid[i] && calib_done && slot_load &&
                      (req_write[i] || rd_room);

        gfound = 1'b0;
        gidx   = {PW{1'b0}};
        for (i = 1; i <= NPORTS; i = i + 1) begin
            k = (last + i) % NPORTS;
            if (!gfound && cand[k]) begin
                gfound = 1'b1;
                gidx   = k[PW-1:0];
            end
        end

        req_ready = {NPORTS{1'b0}};
        if (gfound) req_ready[gidx] = 1'b1;
    end

    wire rd_reserve = gfound && !req_write[gidx];

    // ---------------------------------------------------------------
    // tag-FIFO: номер порта для каждого выданного чтения
    // ---------------------------------------------------------------
    reg [PW-1:0] tag_mem [0:MAX_RD-1];
    reg [TW-1:0] tag_wp = {TW{1'b0}};
    reg [TW-1:0] tag_rp = {TW{1'b0}};

    always @(posedge clk) begin
        rsp_valid <= {NPORTS{1'b0}};

        if (rst) begin
            s_valid <= 1'b0;
            rd_cnt  <= {(TW+1){1'b0}};
            tag_wp  <= {TW{1'b0}};
            tag_rp  <= {TW{1'b0}};
            last    <= {PW{1'b0}};
        end else begin
            if (slot_load) begin
                s_valid <= gfound;
                if (gfound) begin
                    s_write <= req_write[gidx];
                    s_line  <= req_line [gidx*24  +: 24];
                    s_wdata <= req_wdata[gidx*128 +: 128];
                    s_wmask <= req_wmask[gidx*16  +: 16];
                    s_port  <= gidx;
                    last    <= gidx;
                end
            end

            if (fire && !s_write) begin
                tag_mem[tag_wp] <= s_port;
                tag_wp          <= tag_wp + 1'b1;
            end

            if (app_rd_data_valid) begin
                rsp_valid[tag_mem[tag_rp]] <= 1'b1;
                tag_rp <= tag_rp + 1'b1;
            end

            rd_cnt <= rd_cnt + rd_reserve - app_rd_data_valid;
        end

        rsp_data <= app_rd_data;
    end

`ifndef SYNTHESIS
    // защитные проверки только для симуляции
    always @(posedge clk) if (!rst) begin
        if (app_rd_data_valid && rd_cnt == 0)
            $display("%t ERROR ddr3_arbiter: read data without outstanding tag", $time);
    end
`endif

endmodule
