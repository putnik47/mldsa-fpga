`timescale 1ns / 1ps

// Мост PicoRV32 -> порт 0 ddr3_arbiter с мини-кэшем.
//
// Кэш (домен CPU, CLK100MHZ — попадание НЕ пересекает границу доменов):
//   * direct-mapped, 2^IDX строк по 16 байт (= один 128-битный пакет DDR3),
//     по умолчанию 256 строк = 4 КБ; данные — в BRAM (4 банка по 32 бита с
//     побайтовой записью), теги — в BRAM, биты valid — в триггерах, чтобы
//     сбрасывать весь кэш за один такт;
//   * чтение: попадание — ответ через 2 такта после mem_valid; промах —
//     пакет целиком читается из DDR3, кладётся в кэш, CPU получает слово;
//   * запись: write-through без allocate. Если строка в кэше — она
//     обновляется по wstrb; в DDR3 запись уходит ВСЕГДА. Запись
//     «отложенная» (posted): CPU получает ready сразу, как только запрос
//     передан в домен ui_clk, и не ждёт ответа арбитра. Следующий промах
//     или следующая запись ждут, пока предыдущая транзакция не уйдёт
//     (busy) — порядок обращений CPU к DDR3 сохраняется;
//   * когерентность с DMA: inv_all (импульс) обнуляет все valid. Его
//     подаёт ddr3_dma по окончании любой операции и по команде программы.
//     Если inv_all пришёл во время подкачки строки, строка CPU отдаётся,
//     но в кэше НЕ помечается валидной (могла быть прочитана до записи DMA);
//   * busy наружу — чтобы DMA не стартовал, пока отложенная запись CPU ещё
//     не дошла до арбитра.
//
// Отображение адреса: окно 256 МБ с базы DDR3_BASE. mem_addr[3:2] — слово
// в пакете, mem_addr[27:4] — номер пакета (line), из них [IDX+3:4] —
// индекс строки кэша, [27:IDX+4] — тег. Перевод line -> app_addr делает
// арбитр.
//
// CDC: toggle-синхронизатор, как в mii_tx/mii_rx/eth_periph. Поля tx_*
// квази-статичны: меняются только при busy=0.
module ddr3_adapter #(
    parameter [31:0] DDR3_BASE = 32'h1000_0000,
    parameter integer IDX      = 8            // 2^IDX строк кэша
) (
    input  wire        clk,       // CLK100MHZ — домен CPU
    input  wire        resetn,

    input  wire        mem_valid,
    input  wire [31:0] mem_addr,
    input  wire [31:0] mem_wdata,
    input  wire [3:0]  mem_wstrb,
    output wire        mem_ready,
    output wire [31:0] mem_rdata,

    input  wire        inv_all,     // импульс: сбросить весь кэш
    output reg         busy,        // транзакция CPU в домене ui_clk ещё не завершена
    output reg  [31:0] hit_cnt,
    output reg  [31:0] miss_cnt,

    input  wire          ui_clk,
    input  wire          ui_clk_sync_rst,

    output reg           p_valid,
    input  wire          p_ready,
    output reg           p_write,
    output reg  [23:0]   p_line,
    output reg  [127:0]  p_wdata,
    output reg  [15:0]   p_wmask,
    input  wire          p_rsp_valid,
    input  wire [127:0]  p_rsp_data
);

    localparam integer LINES = 1 << IDX;
    localparam integer TAGW  = 24 - IDX;

    wire ddr3_sel = mem_valid && (mem_addr[31:28] == DDR3_BASE[31:28]);

    // ---------------------------------------------------------------
    // Память кэша
    // ---------------------------------------------------------------
    reg [31:0]     d0 [0:LINES-1];
    reg [31:0]     d1 [0:LINES-1];
    reg [31:0]     d2 [0:LINES-1];
    reg [31:0]     d3 [0:LINES-1];
    reg [TAGW-1:0] tag_ram [0:LINES-1];
    reg [LINES-1:0] valid = {LINES{1'b0}};

    // порт чтения: адрес — прямо с шины (в такт mem_valid), выход — в C_LOOK
    wire [IDX-1:0] r_idx = mem_addr[IDX+3:4];
    reg  [31:0]    q0, q1, q2, q3;
    reg  [TAGW-1:0] tag_q;
    reg             valid_q;

    // порт записи
    reg  [IDX-1:0] w_idx;
    reg  [3:0]     w_lane_en;      // какие 32-битные слова пишем
    reg  [3:0]     w_be;           // байты внутри слова
    reg  [127:0]   w_data;
    reg            w_tag_en;
    reg  [TAGW-1:0] w_tag;

    integer b;
    always @(posedge clk) begin
        for (b = 0; b < 4; b = b + 1) begin
            if (w_lane_en[0] && w_be[b]) d0[w_idx][b*8 +: 8] <= w_data[ 0 + b*8 +: 8];
            if (w_lane_en[1] && w_be[b]) d1[w_idx][b*8 +: 8] <= w_data[32 + b*8 +: 8];
            if (w_lane_en[2] && w_be[b]) d2[w_idx][b*8 +: 8] <= w_data[64 + b*8 +: 8];
            if (w_lane_en[3] && w_be[b]) d3[w_idx][b*8 +: 8] <= w_data[96 + b*8 +: 8];
        end
        if (w_tag_en) tag_ram[w_idx] <= w_tag;

        q0 <= d0[r_idx];
        q1 <= d1[r_idx];
        q2 <= d2[r_idx];
        q3 <= d3[r_idx];
        tag_q <= tag_ram[r_idx];
    end

    // ---------------------------------------------------------------
    // Домен CPU: FSM кэша
    // ---------------------------------------------------------------
    localparam C_IDLE = 3'd0, C_LOOK = 3'd1, C_WWAIT = 3'd2, C_MWAIT = 3'd3, C_FILL = 3'd4;
    reg [2:0]  cs = C_IDLE;

    reg [23:0] lat_line  = 24'h0;
    reg [1:0]  lat_lane  = 2'h0;
    reg [31:0] lat_wdata = 32'h0;
    reg [3:0]  lat_wstrb = 4'h0;
    wire       lat_write = |lat_wstrb;
    wire [IDX-1:0]  lat_idx = lat_line[IDX-1:0];
    wire [TAGW-1:0] lat_tag = lat_line[23:IDX];

    // транзакция в домен ui_clk (квази-статична, пока busy)
    reg         start_tog = 1'b0;
    reg  [23:0] tx_line   = 24'h0;
    reg  [1:0]  tx_lane   = 2'h0;
    reg  [31:0] tx_wdata  = 32'h0;
    reg  [3:0]  tx_wstrb  = 4'h0;
    reg         tx_write  = 1'b0;

    reg         poison      = 1'b0;
    reg  [31:0] rdata_reg   = 32'h0;
    reg         mem_ready_r = 1'b0;

    reg          done_toggle = 1'b0;   // домен ui_clk
    reg  [127:0] rd_line     = 128'h0; // домен ui_clk, квази-статичен к done

    reg d_ff1=1'b0, d_ff2=1'b0, d_ff2_d=1'b0;
    always @(posedge clk) begin
        d_ff1   <= done_toggle;
        d_ff2   <= d_ff1;
        d_ff2_d <= d_ff2;
    end
    wire done_pulse = d_ff2 ^ d_ff2_d;

    wire hit = valid_q && (tag_q == lat_tag);
    reg [31:0] q_lane;
    always @* begin
        case (lat_lane)
            2'd0: q_lane = q0;
            2'd1: q_lane = q1;
            2'd2: q_lane = q2;
            default: q_lane = q3;
        endcase
    end

    initial begin busy = 1'b0; hit_cnt = 32'h0; miss_cnt = 32'h0; end

    always @(posedge clk) begin
        mem_ready_r <= 1'b0;
        w_lane_en   <= 4'h0;
        w_tag_en    <= 1'b0;
        valid_q     <= valid[r_idx];

        if (!resetn) begin
            cs       <= C_IDLE;
            busy     <= 1'b0;
            valid    <= {LINES{1'b0}};
            hit_cnt  <= 32'h0;
            miss_cnt <= 32'h0;
        end else begin
            if (done_pulse) busy <= 1'b0;

            case (cs)
                C_IDLE: if (ddr3_sel && !mem_ready_r) begin
                    lat_line  <= mem_addr[27:4];
                    lat_lane  <= mem_addr[3:2];
                    lat_wdata <= mem_wdata;
                    lat_wstrb <= mem_wstrb;
                    cs        <= C_LOOK;
                end

                C_LOOK: begin
                    if (lat_write) begin
                        if (hit) begin
                            w_idx     <= lat_idx;
                            w_lane_en <= 4'b0001 << lat_lane;
                            w_be      <= lat_wstrb;
                            w_data    <= {4{lat_wdata}};
                        end
                        if (!busy || done_pulse) begin
                            tx_line  <= lat_line;  tx_lane  <= lat_lane;
                            tx_wdata <= lat_wdata; tx_wstrb <= lat_wstrb;
                            tx_write <= 1'b1;
                            start_tog   <= ~start_tog;
                            busy        <= 1'b1;
                            mem_ready_r <= 1'b1;
                            cs          <= C_IDLE;
                        end else
                            cs <= C_WWAIT;
                    end else if (hit) begin
                        rdata_reg   <= q_lane;
                        mem_ready_r <= 1'b1;
                        hit_cnt     <= hit_cnt + 1'b1;
                        cs          <= C_IDLE;
                    end else begin
                        miss_cnt <= miss_cnt + 1'b1;
                        cs       <= C_MWAIT;
                    end
                end

                C_WWAIT: if (!busy || done_pulse) begin
                    tx_line  <= lat_line;  tx_lane  <= lat_lane;
                    tx_wdata <= lat_wdata; tx_wstrb <= lat_wstrb;
                    tx_write <= 1'b1;
                    start_tog   <= ~start_tog;
                    busy        <= 1'b1;
                    mem_ready_r <= 1'b1;
                    cs          <= C_IDLE;
                end

                C_MWAIT: if (!busy || done_pulse) begin
                    tx_line   <= lat_line;
                    tx_lane   <= lat_lane;
                    tx_wstrb  <= 4'h0;
                    tx_write  <= 1'b0;
                    start_tog <= ~start_tog;
                    busy      <= 1'b1;
                    poison    <= 1'b0;
                    cs        <= C_FILL;
                end

                C_FILL: if (done_pulse) begin
                    w_idx     <= lat_idx;
                    w_lane_en <= 4'b1111;
                    w_be      <= 4'b1111;
                    w_data    <= rd_line;
                    w_tag_en  <= 1'b1;
                    w_tag     <= lat_tag;
                    if (!poison && !inv_all) valid[lat_idx] <= 1'b1;
                    rdata_reg   <= rd_line[lat_lane*32 +: 32];
                    mem_ready_r <= 1'b1;
                    cs          <= C_IDLE;
                end

                default: cs <= C_IDLE;
            endcase

            if (inv_all) begin
                valid <= {LINES{1'b0}};
                if (cs == C_FILL) poison <= 1'b1;
            end
        end
    end

    assign mem_ready = mem_ready_r;
    assign mem_rdata = rdata_reg;

    // ---------------------------------------------------------------
    // Домен ui_clk: запрос в арбитр
    // ---------------------------------------------------------------
    reg s_ff1=1'b0, s_ff2=1'b0;
    always @(posedge ui_clk) begin
        s_ff1 <= start_tog;
        s_ff2 <= s_ff1;
    end
    reg last_seen_tog = 1'b0;
    wire req_pending = (s_ff2 != last_seen_tog);

    localparam S_IDLE = 2'd0, S_REQ = 2'd1, S_RWAIT = 2'd2, S_DONE = 2'd3;
    reg [1:0] state = S_IDLE;

    always @(posedge ui_clk) begin
        if (ui_clk_sync_rst) begin
            state   <= S_IDLE;
            p_valid <= 1'b0;
        end else begin
            case (state)
                S_IDLE: if (req_pending) begin
                    last_seen_tog <= s_ff2;
                    p_valid <= 1'b1;
                    p_write <= tx_write;
                    p_line  <= tx_line;
                    p_wdata <= {tx_wdata, tx_wdata, tx_wdata, tx_wdata};
                    p_wmask <= 16'hFFFF;
                    case (tx_lane)
                        2'd0: p_wmask[3:0]   <= ~tx_wstrb;
                        2'd1: p_wmask[7:4]   <= ~tx_wstrb;
                        2'd2: p_wmask[11:8]  <= ~tx_wstrb;
                        2'd3: p_wmask[15:12] <= ~tx_wstrb;
                    endcase
                    state <= S_REQ;
                end

                S_REQ: if (p_ready) begin
                    p_valid <= 1'b0;
                    state   <= p_write ? S_DONE : S_RWAIT;
                end

                S_RWAIT: if (p_rsp_valid) begin
                    rd_line <= p_rsp_data;
                    state   <= S_DONE;
                end

                S_DONE: begin
                    done_toggle <= ~done_toggle;
                    state       <= S_IDLE;
                end
            endcase
        end
    end

endmodule
