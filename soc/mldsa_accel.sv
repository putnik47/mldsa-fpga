// ML-DSA and ML-KEM accelerators as one PicoRV32 bus slave: poly_arith, shake and rej_sampler (ML-DSA),
// kem_poly and kem_sampler (ML-KEM); shake (SHAKE / SHA3) serves both.
// Used by the simulation SoC (soc.sv) and by the Arty A7 board SoC (board/rtl/board_core.v).
//
// The slave answers when sel = mem_valid && (address in its region); ready is a one-cycle pulse,
// as for the other slaves on a PicoRV32 bus where mem_ready is the OR of all slave ready signals.
// Register map, offsets from the base (0x0400_0000 on both SoCs), addr[21:20] selects the block:
//   0x00_0000  poly CTRL   W: bit8 start, bits1:0 op (0 NTT, 1 INTT, 2 PWM)   R: bit0 busy, bit1 done (sticky)
//   0x00_0004  poly SEL    0 = RAM A, 1 = RAM B for the coefficient window
//   0x00_1000  poly coefficient window, word i = coefficient i (idle only)
//   0x10_0000  shake CTRL  W: bit0 start, bits2:1 mode (0 SHAKE128, 1 SHAKE256, 2 SHA3-256, 3 SHA3-512)
//   0x10_0004  shake IN_LO, 0x10_0008 IN_HI
//   0x10_000C  shake PUSH  W: bits3:0 bytes, bit8 last  (push IN_HI:IN_LO)
//   0x10_0010  shake STAT  R: bit0 in_ready, bit1 out_valid
//   0x10_0014  shake OUT_LO, 0x10_0018 OUT_HI (read)
//   0x10_001C  shake POP   W: take the current output word
//   0x20_0000  sampler CTRL W: bit0 start   R: bit0 busy
//              RejNTTPoly: takes the SHAKE output (start SHAKE128 and absorb the seed first) and writes
//              256 coefficients to poly RAM B; poly must be idle and the CPU must not use the window
//   0x20_0010  TRNG CTRL   W: bit0 enable the entropy source, bit1 clear the health-test failures
//   0x20_0014  TRNG STAT   R: bit0 a word of 32 raw samples is ready, bit1 repetition count failure,
//                          bit2 adaptive proportion failure (SP 800-90B 4.4; trng/trng.sv)
//   0x20_0018  TRNG DATA   R: the 32 raw samples; reading takes the word
//   0x20_0100  AES KEY0..7 W: the AES-256 key, 32 bytes as in memory (write only, never read back)
//   0x20_0120  AES IN0..3  W: a 16-byte block as in memory; AES and GHASH take it when started
//   0x20_0130  AES OUT0..3 R: the last AES-256 result
//   0x20_0140  AES Y0..3   R: the GHASH accumulator
//   0x20_0150  AES CTRL    W: bit0 encrypt IN, bit1 GHASH step Y = (Y xor IN) * H, bit2 Y = 0,
//                             bit3 H = OUT (the hash subkey, after encrypting the zero block)
//                          R: bit0 AES busy, bit1 GHASH busy (aes/aes_core.sv, aes/ghash.sv)
//   0x30_0000  kem poly CTRL W: bit8 start, bits1:0 op (0 NTT, 1 INTT, 2 BaseCaseMultiply)
//                            R: bit0 busy, bit1 done (sticky)
//   0x30_0004  kem poly SEL  0 = RAM A, 1 = RAM B for the coefficient window
//   0x30_0008  kem sampler CTRL W: bit0 start   R: bit0 busy
//              SampleNTT: takes the SHAKE output (start SHAKE128 and absorb rho || j || i first) and writes
//              256 coefficients to kem poly RAM A; kem poly must be idle and the CPU must not use the window
//   0x30_0014  kem CBD CTRL W: bit0 start, bit1 eta = 3 (0: eta = 2)   R: bit0 busy
//              SamplePolyCBD: takes the SHAKE output (start SHAKE256 and absorb s || b first) and writes
//              256 coefficients to kem poly RAM A (kem_cbd.sv); same rules as the kem sampler
//   0x30_000C  DMA ADDR     byte address in RAM (word-aligned)
//   0x30_0010  DMA CTRL     W: start; bits1:0 op (0 MEM2SHAKE, 1 MEM2POLY, 2 POLY2MEM, 3 POLYADD),
//                           bit2 RAM (MEM2POLY: 0 = A, 1 = B), bit3 last (MEM2SHAKE), bit4 polynomial
//                           unit (0 = kem_poly, 1 = poly_arith), bits27:16 length
//                           in bytes (MEM2SHAKE)   R: bit0 busy   (accel_dma.sv)
//   0x30_1000  kem poly coefficient window, word i = coefficient i (idle only)
module mldsa_accel #(
    parameter string ZETA_FILE     = "../ntt/zetas.mem",
    parameter string KEM_ZETA_FILE = "../kem/kem_zetas.mem"
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        sel,            // mem_valid and the address is in this slave's region
    input  logic        mem_ready_any,  // mem_ready of the whole bus
    input  logic [21:0] addr,
    input  logic [31:0] wdata,
    input  logic [3:0]  wstrb,
    output logic        ready,
    output logic [31:0] rdata,
    // DMA master port on the SoC RAM (accel_dma.sv); tie dma_gnt to 0 in a SoC without DMA
    output logic        dma_req,
    output logic        dma_we,
    output logic [29:0] dma_addr,
    output logic [31:0] dma_wdata,
    input  logic        dma_gnt,
    input  logic [31:0] dma_rdata
);
    wire       req      = sel && !mem_ready_any;
    wire       is_write = |wstrb;
    wire [1:0] blk      = addr[21:20];
    wire       is_coef  = (blk == 2'd0 || blk == 2'd3) && addr[12];
    logic      coef_wait;                        // second cycle of a coefficient read

    // ---------------- poly_arith ----------------
    logic        p_start, p_busy, p_done, p_done_sticky, p_sel;
    logic [1:0]  p_op;
    logic        p_mac_first, p_mac_last;
    logic [22:0] p_rdata;
    wire         p_we = req && is_coef && is_write && blk == 2'd0;   // RAM write happens in the request cycle

    // the sampler owns the coefficient port (RAM B) while it runs
    logic        r_start, r_busy, r_we, r_in_ready;
    logic [7:0]  r_addr;
    logic [22:0] r_wdata;

    // DMA engine signals (accel_dma.sv), declared here because poly_arith uses them
    logic        d_start, d_busy, d_sh_valid, d_sh_last, d_kp_own, d_dp_own, d_kp_sel, d_kp_we;
    logic [1:0]  d_op;
    logic        d_ram, d_last, d_dsa;
    logic [31:0] d_addr;
    logic [11:0] d_len;
    logic [63:0] d_sh_data;
    logic [3:0]  d_sh_bytes;
    logic [7:0]  d_kp_addr;
    logic [22:0] d_kp_wdata;

    poly_arith #(.ZETA_FILE(ZETA_FILE)) u_poly (
        .clk, .rst, .start(p_start), .op(p_op), .mac_first(p_mac_first), .mac_last(p_mac_last),
        .busy(p_busy), .done(p_done),
        .ext_sel(r_busy | (d_dp_own ? d_kp_sel : p_sel)),
        .ext_we(r_busy ? r_we : d_dp_own ? d_kp_we : p_we),
        .ext_addr(r_busy ? r_addr : d_dp_own ? d_kp_addr : addr[9:2]),
        .ext_wdata(r_busy ? r_wdata : d_dp_own ? d_kp_wdata : wdata[22:0]),
        .ext_rdata(p_rdata));

    logic        ks_in_ready;                        // kem_sampler takes SHAKE output (declared below)
    logic        kc_in_ready;                        // kem_cbd takes SHAKE output (declared below)


    // ---------------- shake ----------------
    logic        s_start, s_in_valid, s_in_last, s_in_ready, s_out_valid, s_out_ready;
    logic [1:0]  s_mode;
    logic [3:0]  s_in_bytes;
    logic [63:0] s_in_data, s_out_data;

    shake u_shake (
        .clk, .rst, .start(s_start), .mode(s_mode),
        .in_valid(d_busy ? d_sh_valid : s_in_valid), .in_data(d_busy ? d_sh_data : s_in_data),
        .in_bytes(d_busy ? d_sh_bytes : s_in_bytes), .in_last(d_busy ? d_sh_last : s_in_last),
        .in_ready(s_in_ready), .out_valid(s_out_valid), .out_data(s_out_data),
        .out_ready(s_out_ready | r_in_ready | ks_in_ready | kc_in_ready));

    // ---------------- rej_sampler ----------------
    rej_sampler u_smp (
        .clk, .rst, .start(r_start), .busy(r_busy), .done(),
        .in_valid(s_out_valid), .in_data(s_out_data), .in_ready(r_in_ready),
        .we(r_we), .addr(r_addr), .wdata(r_wdata));

    // ---------------- kem_poly and kem_sampler (ML-KEM) ----------------
    logic        k_start, k_busy, k_done, k_done_sticky, k_sel;
    logic [1:0]  k_op;
    logic [11:0] k_rdata;
    wire         k_we = req && is_coef && is_write && blk == 2'd3;

    // the sampler owns the coefficient port (RAM A) while it runs
    logic        ks_start, ks_busy, ks_we;
    logic [7:0]  ks_addr;
    logic [11:0] ks_wdata;
    // the CBD sampler owns it too while it runs
    logic        kc_start, kc_eta3, kc_busy, kc_we;
    logic [7:0]  kc_addr;
    logic [11:0] kc_wdata;
    wire         smp_busy  = ks_busy | kc_busy;
    wire         smp_we    = ks_busy ? ks_we    : kc_we;
    wire  [7:0]  smp_addr  = ks_busy ? ks_addr  : kc_addr;
    wire  [11:0] smp_wdata = ks_busy ? ks_wdata : kc_wdata;

    kem_poly #(.ZETA_FILE(KEM_ZETA_FILE)) u_kpoly (
        .clk, .rst, .start(k_start), .op(k_op), .busy(k_busy), .done(k_done),
        .ext_sel(smp_busy ? 1'b0 : d_kp_own ? d_kp_sel : k_sel),
        .ext_we(smp_busy ? smp_we : d_kp_own ? d_kp_we : k_we),
        .ext_addr(smp_busy ? smp_addr : d_kp_own ? d_kp_addr : addr[9:2]),
        .ext_wdata(smp_busy ? smp_wdata : d_kp_own ? d_kp_wdata[11:0] : wdata[11:0]),
        .ext_rdata(k_rdata));

    accel_dma u_dma (
        .clk, .rst, .start(d_start), .op(d_op), .ram(d_ram), .last(d_last), .dsa(d_dsa),
        .addr(d_addr), .len(d_len),
        .busy(d_busy),
        .mem_req(dma_req), .mem_we(dma_we), .mem_addr(dma_addr), .mem_wdata(dma_wdata),
        .mem_gnt(dma_gnt), .mem_rdata(dma_rdata),
        .sh_valid(d_sh_valid), .sh_data(d_sh_data), .sh_bytes(d_sh_bytes), .sh_last(d_sh_last),
        .sh_ready(s_in_ready),
        .kp_own(d_kp_own), .dp_own(d_dp_own), .kp_sel(d_kp_sel), .kp_we(d_kp_we), .kp_addr(d_kp_addr),
        .kp_wdata(d_kp_wdata), .kp_rdata(k_rdata), .dp_rdata(p_rdata));

    kem_sampler u_ksmp (
        .clk, .rst, .start(ks_start), .busy(ks_busy), .done(),
        .in_valid(s_out_valid), .in_data(s_out_data), .in_ready(ks_in_ready),
        .we(ks_we), .addr(ks_addr), .wdata(ks_wdata));

    kem_cbd u_kcbd (
        .clk, .rst, .start(kc_start), .eta3(kc_eta3), .busy(kc_busy), .done(),
        .in_valid(s_out_valid), .in_data(s_out_data), .in_ready(kc_in_ready),
        .we(kc_we), .addr(kc_addr), .wdata(kc_wdata));

    // ---------------- TRNG ----------------
    logic        t_en, t_clear, t_take, t_ready, t_rct, t_apt;
    logic [31:0] t_data;

    trng u_trng (
        .clk, .rst, .en(t_en), .clear(t_clear), .take(t_take),
        .ready(t_ready), .data(t_data), .rct_fail(t_rct), .apt_fail(t_apt));

    // ---------------- AES-256 and GHASH ----------------
    // Registers hold blocks as memory does (byte 0 in bits [7:0] of word 0); the cores use FIPS 197 order
    // (byte 0 in the top bits), so each word is byte-swapped on the way.
    function automatic logic [31:0] bswap(input logic [31:0] w);
        return {w[7:0], w[15:8], w[23:16], w[31:24]};
    endfunction
    logic [31:0]  a_key [8];
    logic [31:0]  a_in  [4];
    logic [255:0] a_key_v;
    logic [127:0] a_in_v, a_out, a_h, g_y;
    logic         a_start, a_busy, g_start, g_clear, g_busy;
    always_comb begin
        for (int j = 0; j < 8; j++) a_key_v[255 - 32 * j -: 32] = bswap(a_key[j]);
        for (int j = 0; j < 4; j++) a_in_v[127 - 32 * j -: 32]  = bswap(a_in[j]);
    end

    aes_core u_aes (
        .clk, .rst, .key(a_key_v), .din(a_in_v), .start(a_start), .busy(a_busy), .done(), .dout(a_out));

    ghash u_ghash (
        .clk, .rst, .h(a_h), .din(a_in_v), .start(g_start), .clear(g_clear), .busy(g_busy), .y(g_y));

    // ---------------- registers ----------------
    always_ff @(posedge clk) begin
        ready       <= 1'b0;
        p_start     <= 1'b0;
        s_start     <= 1'b0;
        s_in_valid  <= 1'b0;
        s_out_ready <= 1'b0;
        r_start     <= 1'b0;
        k_start     <= 1'b0;
        ks_start    <= 1'b0;
        d_start     <= 1'b0;
        kc_start    <= 1'b0;
        t_clear     <= 1'b0;
        t_take      <= 1'b0;
        a_start     <= 1'b0;
        g_start     <= 1'b0;
        g_clear     <= 1'b0;
        if (p_done) p_done_sticky <= 1'b1;
        if (k_done) k_done_sticky <= 1'b1;

        if (rst) begin
            coef_wait <= 1'b0; p_done_sticky <= 1'b0; p_sel <= 1'b0; p_op <= '0; p_mac_first <= 1'b0; p_mac_last <= 1'b0; s_mode <= '0;
            k_done_sticky <= 1'b0; k_sel <= 1'b0; k_op <= '0; t_en <= 1'b0;
        end else if (req) begin
            case (blk)
                2'd0: begin
                    if (is_coef) begin
                        if (is_write) begin
                            ready <= 1'b1;
                        end else if (!coef_wait) begin
                            coef_wait <= 1'b1;               // RAM registers the address now
                        end else begin
                            coef_wait <= 1'b0;
                            rdata <= {9'b0, p_rdata}; ready <= 1'b1;
                        end
                    end else begin
                        case (addr[3:2])
                            2'd0: if (is_write) begin
                                      p_op <= wdata[1:0];
                                      p_mac_first <= wdata[2]; p_mac_last <= wdata[3];
                                      if (wdata[8]) begin p_start <= 1'b1; p_done_sticky <= 1'b0; end
                                  end
                            2'd1: if (is_write) p_sel <= wdata[0];
                            default: ;
                        endcase
                        rdata <= (addr[3:2] == 2'd0) ? {30'b0, p_done_sticky, p_busy} : {31'b0, p_sel};
                        ready <= 1'b1;
                    end
                end
                2'd1: begin
                    if (is_write) begin
                        case (addr[4:2])
                            3'd0: begin s_start <= wdata[0]; s_mode <= wdata[2:1]; end
                            3'd1: s_in_data[31:0]  <= wdata;
                            3'd2: s_in_data[63:32] <= wdata;
                            3'd3: begin s_in_bytes <= wdata[3:0]; s_in_last <= wdata[8]; s_in_valid <= 1'b1; end
                            3'd7: s_out_ready <= 1'b1;
                            default: ;
                        endcase
                    end
                    case (addr[4:2])
                        3'd4:    rdata <= {30'b0, s_out_valid, s_in_ready};
                        3'd5:    rdata <= s_out_data[31:0];
                        3'd6:    rdata <= s_out_data[63:32];
                        default: rdata <= '0;
                    endcase
                    ready <= 1'b1;
                end
                2'd2: if (addr[8]) begin                     // AES
                    case (addr[6:5])
                        2'd0: if (is_write) a_key[addr[4:2]] <= wdata;
                        2'd1: if (!addr[4]) begin
                                  if (is_write) a_in[addr[3:2]] <= wdata;
                              end else begin
                                  rdata <= bswap(a_out[127 - 32 * addr[3:2] -: 32]);
                              end
                        2'd2: if (!addr[4]) begin
                                  rdata <= bswap(g_y[127 - 32 * addr[3:2] -: 32]);
                              end else begin
                                  if (is_write) begin
                                      a_start <= wdata[0];
                                      g_start <= wdata[1];
                                      g_clear <= wdata[2];
                                      if (wdata[3]) a_h <= a_out;
                                  end
                                  rdata <= {30'b0, g_busy | g_start, a_busy | a_start};
                              end
                        default: ;
                    endcase
                    ready <= 1'b1;
                end else begin
                    case (addr[4:2])
                        3'd4: begin
                            if (is_write) begin t_en <= wdata[0]; t_clear <= wdata[1]; end
                            rdata <= {31'b0, t_en};
                        end
                        3'd5: rdata <= {29'b0, t_apt, t_rct, t_ready};
                        3'd6: begin rdata <= t_data; t_take <= !is_write; end
                        default: begin
                            if (is_write) r_start <= wdata[0];
                            rdata <= {31'b0, r_busy | r_start};   // busy from the start write on
                        end
                    endcase
                    ready <= 1'b1;
                end
                default: begin                               // 3: kem_poly, kem_sampler
                    if (is_coef) begin
                        if (is_write) begin
                            ready <= 1'b1;
                        end else if (!coef_wait) begin
                            coef_wait <= 1'b1;
                        end else begin
                            coef_wait <= 1'b0;
                            rdata <= {20'b0, k_rdata}; ready <= 1'b1;
                        end
                    end else begin
                        if (is_write) begin
                            case (addr[4:2])
                                3'd0: begin
                                          k_op <= wdata[1:0];
                                          if (wdata[8]) begin k_start <= 1'b1; k_done_sticky <= 1'b0; end
                                      end
                                3'd1: k_sel <= wdata[0];
                                3'd2: ks_start <= wdata[0];
                                3'd3: d_addr <= wdata;
                                3'd5: begin kc_start <= wdata[0]; kc_eta3 <= wdata[1]; end
                                3'd4: begin
                                          d_op <= wdata[1:0]; d_ram <= wdata[2]; d_last <= wdata[3];
                                          d_dsa <= wdata[4];
                                          d_len <= wdata[27:16]; d_start <= 1'b1;
                                      end
                                default: ;
                            endcase
                        end
                        case (addr[4:2])
                            3'd0:    rdata <= {30'b0, k_done_sticky, k_busy};
                            3'd1:    rdata <= {31'b0, k_sel};
                            3'd2:    rdata <= {31'b0, ks_busy | ks_start};
                            3'd4:    rdata <= {31'b0, d_busy | d_start};   // busy from the start write on
                            3'd5:    rdata <= {31'b0, kc_busy | kc_start};
                            default: rdata <= '0;
                        endcase
                        ready <= 1'b1;
                    end
                end
            endcase
        end
    end
endmodule
