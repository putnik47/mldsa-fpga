// Minimal SoC: PicoRV32 (RV32IM) + RAM + console + ML-DSA accelerators (poly_arith, shake).
// Memory map
//   0x0000_0000  RAM, MEM_WORDS x 32 bit, loaded from FIRMWARE
//   0x1000_0000  console: write = print a character (simulation)
//   0x1000_0010  exit:    write = end of simulation, value = exit code (0 = pass)
//   0x2000_0000  poly CTRL   W: bit8 start, bits1:0 op (0 NTT, 1 INTT, 2 PWM)   R: bit0 busy, bit1 done (sticky)
//   0x2000_0004  poly SEL    0 = RAM A, 1 = RAM B for the coefficient window
//   0x2000_1000  poly coefficient window, word i = coefficient i (idle only)
//   0x3000_0000  shake CTRL  W: bit0 start, bit1 mode (0 SHAKE128, 1 SHAKE256)
//   0x3000_0004  shake IN_LO, 0x3000_0008 IN_HI
//   0x3000_000C  shake PUSH  W: bits3:0 bytes, bit8 last  (push IN_HI:IN_LO)
//   0x3000_0010  shake STAT  R: bit0 in_ready, bit1 out_valid
//   0x3000_0014  shake OUT_LO, 0x3000_0018 OUT_HI (read)
//   0x3000_001C  shake POP   W: take the current output word
module soc #(
    parameter string FIRMWARE  = "firmware/firmware.hex",
    parameter string ZETA_FILE = "../ntt/zetas.mem",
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

    // ---------------- RAM (block RAM, 1-cycle registered read) ----------------
    logic [31:0] ram_rdata, bus_rdata;
    logic        ram_sel_q;                      // last completed access was RAM
    wire         ram_en = mem_valid && !mem_ready && (mem_addr[31:28] == 4'h0);

    soc_ram #(.WORDS(MEM_WORDS), .INIT(FIRMWARE)) u_ram (
        .clk, .en(ram_en), .we(mem_wstrb), .addr(mem_addr[$clog2(MEM_WORDS)+1:2]),
        .wdata(mem_wdata), .rdata(ram_rdata));

    assign mem_rdata = ram_sel_q ? ram_rdata : bus_rdata;

    // ---------------- poly_arith ----------------
    logic        p_start, p_busy, p_done, p_done_sticky, p_sel, p_we;
    logic [1:0]  p_op;
    logic [22:0] p_rdata;

    poly_arith #(.ZETA_FILE(ZETA_FILE)) u_poly (
        .clk, .rst, .start(p_start), .op(p_op), .busy(p_busy), .done(p_done),
        .ext_sel(p_sel), .ext_we(p_we), .ext_addr(mem_addr[9:2]), .ext_wdata(mem_wdata[22:0]),
        .ext_rdata(p_rdata));

    // ---------------- shake ----------------
    logic        s_start, s_mode, s_in_valid, s_in_last, s_in_ready, s_out_valid, s_out_ready;
    logic [3:0]  s_in_bytes;
    logic [63:0] s_in_data, s_out_data;

    shake u_shake (
        .clk, .rst, .start(s_start), .mode(s_mode),
        .in_valid(s_in_valid), .in_data(s_in_data), .in_bytes(s_in_bytes), .in_last(s_in_last),
        .in_ready(s_in_ready), .out_valid(s_out_valid), .out_data(s_out_data), .out_ready(s_out_ready));

    // ---------------- bus ----------------
    wire        req     = mem_valid && !mem_ready;
    wire        is_write = |mem_wstrb;
    wire [3:0]  region  = mem_addr[31:28];
    wire        is_coef = (region == 4'h2) && mem_addr[12];
    logic       coef_wait;                       // second cycle of a coefficient read

    assign p_we = req && is_coef && is_write;    // RAM write happens in the request cycle

    always_ff @(posedge clk) begin
        mem_ready   <= 1'b0;
        p_start     <= 1'b0;
        s_start     <= 1'b0;
        s_in_valid  <= 1'b0;
        s_out_ready <= 1'b0;
        con_valid   <= 1'b0;
        ram_sel_q   <= 1'b0;
        if (p_done) p_done_sticky <= 1'b1;

        if (rst) begin
            exit_valid <= 1'b0; exit_code <= '0; coef_wait <= 1'b0;
            p_done_sticky <= 1'b0; p_sel <= 1'b0; p_op <= '0; s_mode <= 1'b0;
        end else if (req) begin
            case (region)
                4'h0: begin
                    ram_sel_q <= 1'b1;               // u_ram does the access, data valid next cycle
                    mem_ready <= 1'b1;
                end
                4'h1: begin
                    if (is_write && mem_addr[7:0] == 8'h00) begin
                        con_valid <= 1'b1; con_char <= mem_wdata[7:0];
`ifndef SYNTHESIS
                        $write("%c", mem_wdata[7:0]);
                        $fflush();
`endif
                    end
                    if (is_write && mem_addr[7:0] == 8'h10) begin
                        exit_valid <= 1'b1; exit_code <= mem_wdata;
                    end
                    bus_rdata <= '0; mem_ready <= 1'b1;
                end
                4'h2: begin
                    if (is_coef) begin
                        if (is_write) begin
                            mem_ready <= 1'b1;
                        end else if (!coef_wait) begin
                            coef_wait <= 1'b1;               // RAM registers the address now
                        end else begin
                            coef_wait <= 1'b0;
                            bus_rdata <= {9'b0, p_rdata}; mem_ready <= 1'b1;
                        end
                    end else begin
                        case (mem_addr[3:2])
                            2'd0: if (is_write) begin
                                      p_op <= mem_wdata[1:0];
                                      if (mem_wdata[8]) begin p_start <= 1'b1; p_done_sticky <= 1'b0; end
                                  end
                            2'd1: if (is_write) p_sel <= mem_wdata[0];
                            default: ;
                        endcase
                        bus_rdata <= (mem_addr[3:2] == 2'd0) ? {30'b0, p_done_sticky, p_busy} : {31'b0, p_sel};
                        mem_ready <= 1'b1;
                    end
                end
                4'h3: begin
                    if (is_write) begin
                        case (mem_addr[4:2])
                            3'd0: begin s_start <= mem_wdata[0]; s_mode <= mem_wdata[1]; end
                            3'd1: s_in_data[31:0]  <= mem_wdata;
                            3'd2: s_in_data[63:32] <= mem_wdata;
                            3'd3: begin s_in_bytes <= mem_wdata[3:0]; s_in_last <= mem_wdata[8]; s_in_valid <= 1'b1; end
                            3'd7: s_out_ready <= 1'b1;
                            default: ;
                        endcase
                    end
                    case (mem_addr[4:2])
                        3'd4:    bus_rdata <= {30'b0, s_out_valid, s_in_ready};
                        3'd5:    bus_rdata <= s_out_data[31:0];
                        3'd6:    bus_rdata <= s_out_data[63:32];
                        default: bus_rdata <= '0;
                    endcase
                    mem_ready <= 1'b1;
                end
                default: begin bus_rdata <= '0; mem_ready <= 1'b1; end
            endcase
        end
    end
endmodule
