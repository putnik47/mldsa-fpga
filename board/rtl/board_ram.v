`timescale 1ns / 1ps

// Внутренняя BRAM PicoRV32 вместе со «склейкой» шины — один модуль на
// soc_top и тестбенч (sim/tb_core.v), чтобы проверялся ровно тот код,
// что идёт в железо.
//
// ZERO_WAIT = 0 — как в официальном picosoc.v: BRAM читает по mem_addr,
//   ready регистрируется на такт позже mem_valid (1 такт ожидания на
//   КАЖДОЕ обращение, включая выборку каждой инструкции).
// ZERO_WAIT = 1 — через look-ahead интерфейс ядра: mem_la_read и
//   mem_la_addr выставляются ровно за такт до mem_valid (picorv32.v:
//   mem_addr <= mem_la_addr в том же фронте, где mem_valid <= 1), поэтому
//   BRAM начинает чтение на такт раньше, и ready выдаётся комбинационно
//   в первый же такт mem_valid. Запись идёт в такт mem_valid по mem_addr
//   (в этот такт ядро в mem_state=2 и mem_la_read не выставляет — порт
//   свободен).
module board_ram #(
    parameter integer WORDS     = 8192,
    parameter         INIT_FILE = "",
    parameter         ZERO_WAIT = 1
) (
    input  wire        clk,
    input  wire        mem_valid,
    input  wire        mem_ready_any,   // общий mem_ready шины (для ZERO_WAIT=0)
    input  wire [31:0] mem_addr,
    input  wire [31:0] mem_wdata,
    input  wire [3:0]  mem_wstrb,
    input  wire        mem_la_read,
    input  wire [31:0] mem_la_addr,
    output wire        ready,
    output wire [31:0] rdata
);
    localparam integer AW = $clog2(WORDS);

    wire sel = mem_valid && (mem_addr < 4 * WORDS);

    wire [AW-1:0] addr;
    wire [3:0]    wen;
    generate
        if (ZERO_WAIT) begin : g_zw
            assign addr  = (mem_valid && |mem_wstrb) ? mem_addr[AW+1:2] : mem_la_addr[AW+1:2];
            assign wen   = sel ? mem_wstrb : 4'b0;
            assign ready = sel;
        end else begin : g_reg
            reg ready_r = 1'b0;
            always @(posedge clk) ready_r <= sel && !mem_ready_any;
            assign addr  = mem_addr[AW+1:2];
            assign wen   = (sel && !mem_ready_any) ? mem_wstrb : 4'b0;
            assign ready = ready_r;
        end
    endgenerate

    picosoc_mem #(
        .WORDS     (WORDS),
        .INIT_FILE (INIT_FILE)
    ) u_mem (
        .clk   (clk),
        .wen   (wen),
        .addr  (addr),
        .wdata (mem_wdata),
        .rdata (rdata)
    );

`ifndef SYNTHESIS
    // проверка ключевого допущения ZERO_WAIT: чтение из RAM всегда
    // предварялось mem_la_read с тем же адресом в предыдущем такте
    reg        la_q = 1'b0;
    reg [31:0] la_addr_q = 32'h0;
    reg        valid_q = 1'b0;
    always @(posedge clk) begin
        la_q      <= mem_la_read;
        la_addr_q <= mem_la_addr;
        valid_q   <= mem_valid;
        if (ZERO_WAIT && sel && !(|mem_wstrb) && !valid_q &&
            !(la_q && la_addr_q[31:2] == mem_addr[31:2]))
            $display("%t ERROR soc_ram: read without matching mem_la_read (addr %h)", $time, mem_addr);
    end
`endif
endmodule
