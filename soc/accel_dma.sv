// DMA engine of the accelerator block: moves data between system memory and the SHAKE input or the
// polynomial units, so that the CPU does not copy bytes or coefficients through the register window.
// Memory side: one master port on the SoC's RAM data port, word accesses, read data one cycle after the
// grant (registered block RAM). The SoC grants the port only when the CPU does not use it.
// Two polynomial targets (dsa = 0 / 1):
//   ML-KEM kem_poly:   uint16_t[256] in memory, two coefficients per word (coefficient 2w in bits 15:0), q = 3329
//   ML-DSA poly_arith: uint32_t[256] in memory, one coefficient per word (bits 22:0), q = 8380417
//   op 0 MEM2SHAKE: len bytes from addr into the SHAKE input, 8-byte words; with 'last' the final word
//                   ends the message (it may be partial). Without 'last' len must be a multiple of 8.
//   op 1 MEM2POLY : 256 coefficients from addr into RAM A (ram = 0) or RAM B (ram = 1)
//   op 2 POLY2MEM : RAM A -> 256 coefficients at addr
//   op 3 POLYADD  : addr[i] = addr[i] + RAM A[i] mod q (accumulate a product)
// addr must be word-aligned and in the RAM. The polynomial unit must be idle (the firmware waits for 'done').
// Cycles per word when the CPU leaves the port free: MEM2SHAKE 2.5 per 4 bytes when SHAKE keeps up,
// MEM2POLY 2, POLY2MEM 3 (ML-DSA) or 4 (ML-KEM), POLYADD 5 or 6.
module accel_dma (
    input  logic        clk,
    input  logic        rst,
    // control
    input  logic        start,
    input  logic [1:0]  op,
    input  logic        ram,            // MEM2POLY target: 0 = RAM A, 1 = RAM B
    input  logic        last,           // MEM2SHAKE: the data ends the message
    input  logic        dsa,            // polynomial target: 0 = kem_poly, 1 = poly_arith
    input  logic [31:0] addr,
    input  logic [11:0] len,            // MEM2SHAKE length in bytes
    output logic        busy,
    // memory master
    output logic        mem_req,
    output logic        mem_we,
    output logic [29:0] mem_addr,       // word address
    output logic [31:0] mem_wdata,
    input  logic        mem_gnt,        // the access happens in this cycle
    input  logic [31:0] mem_rdata,      // read data, the cycle after a granted read
    // SHAKE input
    output logic        sh_valid,
    output logic [63:0] sh_data,
    output logic [3:0]  sh_bytes,
    output logic        sh_last,
    input  logic        sh_ready,
    // coefficient port of the selected polynomial unit (read latency 1); the unit is chosen by dsa_own
    output logic        kp_own,         // the DMA drives the kem_poly port
    output logic        dp_own,         // the DMA drives the poly_arith port
    output logic        kp_sel,         // RAM B
    output logic        kp_we,
    output logic [7:0]  kp_addr,
    output logic [22:0] kp_wdata,
    input  logic [11:0] kp_rdata,       // kem_poly
    input  logic [22:0] dp_rdata        // poly_arith
);
    localparam logic [1:0]  MEM2SHAKE = 2'd0, MEM2POLY = 2'd1, POLY2MEM = 2'd2, POLYADD = 2'd3;
    localparam logic [12:0] QK = 13'd3329;
    localparam logic [23:0] QD = 24'd8380417;

    typedef enum logic [3:0] {
        IDLE,
        S_RLO, S_WLO, S_RHI, S_WHI, S_PUSH,      // MEM2SHAKE
        P_RD, P_W0, P_W1,                        // MEM2POLY
        K_A0, K_A1, K_A2, K_RD, K_ADD, K_WR      // POLY2MEM, POLYADD
    } state_t;
    state_t st;

    logic [1:0]  op_r;
    logic        ram_r, last_r, dsa_r;
    logic [29:0] base;
    logic [7:0]  w;                     // word index: 0..127 (ML-KEM) or 0..255 (ML-DSA)
    logic [11:0] left;                  // MEM2SHAKE bytes left
    logic [8:0]  sw;                    // MEM2SHAKE word index (pairs of 32-bit words)
    logic [31:0] lo, hi;
    logic [22:0] c0;                    // ML-KEM coefficient 2w, or the ML-DSA coefficient w
    logic [11:0] c1;                    // ML-KEM coefficient 2w + 1
    logic [31:0] wreg;

    function automatic logic [11:0] addq_k(input logic [11:0] a, input logic [11:0] b);
        logic [12:0] s;
        s = {1'b0, a} + {1'b0, b};
        return (s >= QK) ? 12'(s - QK) : s[11:0];
    endfunction
    function automatic logic [22:0] addq_d(input logic [22:0] a, input logic [22:0] b);
        logic [23:0] s;
        s = {1'b0, a} + {1'b0, b};
        return (s >= QD) ? 23'(s - QD) : s[22:0];
    endfunction

    wire [7:0] wlast = dsa_r ? 8'd255 : 8'd127;
    wire [7:0] wnext = w + 1'b1;

    // bytes in the current 8-byte word and the matching data mask
    wire  [3:0]  nbytes = (left >= 12'd8) ? 4'd8 : left[3:0];
    logic [63:0] mask;
    always_comb begin
        for (int b = 0; b < 8; b++) mask[8*b +: 8] = (b < nbytes) ? 8'hFF : 8'h00;
    end

    assign busy      = (st != IDLE);
    assign sh_valid  = (st == S_PUSH);
    assign sh_data   = {hi, lo} & mask;
    assign sh_bytes  = nbytes;
    assign sh_last   = last_r && (left <= 12'd8);
    assign kp_own    = (st != IDLE) && (op_r != MEM2SHAKE) && !dsa_r;
    assign dp_own    = (st != IDLE) && (op_r != MEM2SHAKE) &&  dsa_r;
    assign kp_sel    = (op_r == MEM2POLY) ? ram_r : 1'b0;

    always_comb begin
        mem_req   = 1'b0;
        mem_we    = 1'b0;
        mem_addr  = base + {22'd0, w};
        mem_wdata = wreg;
        kp_we     = 1'b0;
        kp_addr   = dsa_r ? w : {w[6:0], 1'b0};
        kp_wdata  = c0;
        case (st)
            S_RLO:  begin mem_req = 1'b1; mem_addr = base + {20'd0, sw, 1'b0}; end
            S_RHI:  begin mem_req = 1'b1; mem_addr = base + {20'd0, sw, 1'b1}; end
            P_RD:   mem_req = 1'b1;
            P_W0:   begin
                        kp_we = 1'b1;
                        if (dsa_r) begin          // one coefficient per word: also read the next word
                            kp_addr = w; kp_wdata = mem_rdata[22:0];
                            if (w != wlast) begin mem_req = 1'b1; mem_addr = base + {22'd0, wnext}; end
                        end else begin
                            kp_addr = {w[6:0], 1'b0}; kp_wdata = {11'd0, mem_rdata[11:0]};
                        end
                    end
            P_W1:   begin
                        kp_we = 1'b1; kp_addr = {w[6:0], 1'b1}; kp_wdata = {11'd0, c1};
                        if (w != wlast) begin mem_req = 1'b1; mem_addr = base + {22'd0, wnext}; end
                    end
            K_A0:   kp_addr = dsa_r ? w : {w[6:0], 1'b0};
            K_A1:   kp_addr = {w[6:0], 1'b1};
            K_RD:   mem_req = 1'b1;
            K_WR:   begin mem_req = 1'b1; mem_we = 1'b1; end
            default: ;
        endcase
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            st <= IDLE;
        end else begin
            case (st)
                IDLE: if (start) begin
                    op_r <= op; ram_r <= ram; last_r <= last; dsa_r <= dsa;
                    base <= addr[31:2]; left <= len; w <= '0; sw <= '0;
                    case (op)
                        MEM2SHAKE: st <= S_RLO;
                        MEM2POLY:  st <= P_RD;
                        default:   st <= K_A0;
                    endcase
                end
                // ---- MEM2SHAKE ----
                S_RLO:  if (mem_gnt) st <= S_WLO;
                S_WLO:  begin lo <= mem_rdata; st <= S_RHI; end
                S_RHI:  if (mem_gnt) st <= S_WHI;
                S_WHI:  begin hi <= mem_rdata; st <= S_PUSH; end
                S_PUSH: if (sh_ready) begin
                    sw <= sw + 1'b1;
                    if (left <= 12'd8) begin left <= '0; st <= IDLE; end
                    else begin left <= left - 12'd8; st <= S_RLO; end
                end
                // ---- MEM2POLY: read word w, write its coefficient(s) ----
                P_RD:   if (mem_gnt) st <= P_W0;
                P_W0:   if (dsa_r) begin
                    w <= wnext;
                    if (w == wlast)   st <= IDLE;
                    else if (mem_gnt) st <= P_W0;    // next word already read
                    else              st <= P_RD;
                end else begin
                    c1 <= mem_rdata[27:16]; st <= P_W1;
                end
                P_W1:   begin
                    w <= wnext;
                    if (w == wlast)   st <= IDLE;
                    else if (mem_gnt) st <= P_W0;
                    else              st <= P_RD;
                end
                // ---- POLY2MEM / POLYADD: read the coefficient(s) of word w from RAM A ----
                K_A0:   st <= K_A1;
                K_A1:   if (dsa_r) begin
                    c0 <= dp_rdata;
                    if (op_r == POLY2MEM) begin wreg <= {9'd0, dp_rdata}; st <= K_WR; end
                    else st <= K_RD;
                end else begin
                    c0 <= {11'd0, kp_rdata}; st <= K_A2;
                end
                K_A2:   begin
                    c1 <= kp_rdata;
                    if (op_r == POLY2MEM) begin wreg <= {4'd0, kp_rdata, 4'd0, c0[11:0]}; st <= K_WR; end
                    else st <= K_RD;
                end
                K_RD:   if (mem_gnt) st <= K_ADD;
                K_ADD:  begin
                    wreg <= dsa_r ? {9'd0, addq_d(mem_rdata[22:0], c0)}
                                  : {4'd0, addq_k(mem_rdata[27:16], c1), 4'd0, addq_k(mem_rdata[11:0], c0[11:0])};
                    st <= K_WR;
                end
                K_WR:   if (mem_gnt) begin
                    w <= wnext;
                    st <= (w == wlast) ? IDLE : K_A0;
                end
                default: st <= IDLE;
            endcase
        end
    end
endmodule
