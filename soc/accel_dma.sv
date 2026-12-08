// DMA engine of the accelerator block: moves data between system memory and the SHAKE input or the
// kem_poly memories, so that the CPU does not copy bytes or coefficients through the register window.
// Memory side: one master port on the SoC's RAM data port, word accesses, read data one cycle after the
// grant (registered block RAM). The SoC grants the port only when the CPU does not use it.
// Polynomials in memory are uint16_t[256], two coefficients per word (coefficient 2w in bits 15:0).
//   op 0 MEM2SHAKE: len bytes from addr into the SHAKE input, 8-byte words; with 'last' the final word
//                   ends the message (it may be partial). Without 'last' len must be a multiple of 8.
//   op 1 MEM2POLY : 256 coefficients from addr into kem_poly RAM A (ram = 0) or RAM B (ram = 1)
//   op 2 POLY2MEM : kem_poly RAM A -> 256 coefficients at addr
//   op 3 POLYADD  : addr[i] = addr[i] + RAM A[i] mod q (accumulate a BaseCaseMultiply result)
// addr must be word-aligned and in the RAM. kem_poly must be idle (the firmware waits for 'done').
// Cycles: MEM2SHAKE 5 per 8 bytes when SHAKE keeps up, MEM2POLY 2 per word, POLY2MEM 4, POLYADD 6
// (128 words), when the CPU leaves the port free.
module accel_dma (
    input  logic        clk,
    input  logic        rst,
    // control
    input  logic        start,
    input  logic [1:0]  op,
    input  logic        ram,            // MEM2POLY target: 0 = RAM A, 1 = RAM B
    input  logic        last,           // MEM2SHAKE: the data ends the message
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
    // kem_poly coefficient port (read latency 1)
    output logic        kp_own,         // the DMA drives the port
    output logic        kp_sel,
    output logic        kp_we,
    output logic [7:0]  kp_addr,
    output logic [11:0] kp_wdata,
    input  logic [11:0] kp_rdata
);
    localparam logic [1:0]  MEM2SHAKE = 2'd0, MEM2POLY = 2'd1, POLY2MEM = 2'd2, POLYADD = 2'd3;
    localparam logic [12:0] Q = 13'd3329;

    typedef enum logic [3:0] {
        IDLE,
        S_RLO, S_WLO, S_RHI, S_WHI, S_PUSH,      // MEM2SHAKE
        P_RD, P_W0, P_W1,                        // MEM2POLY
        K_A0, K_A1, K_A2, K_RD, K_ADD, K_WR      // POLY2MEM, POLYADD
    } state_t;
    state_t st;

    logic [1:0]  op_r;
    logic        ram_r, last_r;
    logic [29:0] base;
    logic [6:0]  w;                     // word index (polynomials)
    logic [11:0] left;                  // MEM2SHAKE bytes left
    logic [8:0]  sw;                    // MEM2SHAKE word index (pairs of 32-bit words)
    logic [31:0] lo, hi;
    logic [11:0] c0, c1;                // coefficients 2w, 2w+1
    logic [31:0] wreg;

    function automatic logic [11:0] addq(input logic [11:0] a, input logic [11:0] b);
        logic [12:0] s;
        s = {1'b0, a} + {1'b0, b};
        return (s >= Q) ? 12'(s - Q) : s[11:0];
    endfunction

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
    assign kp_own    = (st != IDLE) && (op_r != MEM2SHAKE);
    assign kp_sel    = (op_r == MEM2POLY) ? ram_r : 1'b0;

    always_comb begin
        mem_req   = 1'b0;
        mem_we    = 1'b0;
        mem_addr  = base + {23'd0, w};
        mem_wdata = wreg;
        kp_we     = 1'b0;
        kp_addr   = {w, 1'b0};
        kp_wdata  = c0;
        case (st)
            S_RLO:  begin mem_req = 1'b1; mem_addr = base + {20'd0, sw, 1'b0}; end
            S_RHI:  begin mem_req = 1'b1; mem_addr = base + {20'd0, sw, 1'b1}; end
            P_RD:   mem_req = 1'b1;
            P_W0:   begin kp_we = 1'b1; kp_addr = {w, 1'b0}; kp_wdata = mem_rdata[11:0]; end
            P_W1:   begin
                        kp_we = 1'b1; kp_addr = {w, 1'b1}; kp_wdata = c1;
                        if (w != 7'd127) begin mem_req = 1'b1; mem_addr = base + {23'd0, w} + 30'd1; end
                    end
            K_A0:   kp_addr = {w, 1'b0};
            K_A1:   kp_addr = {w, 1'b1};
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
                    op_r <= op; ram_r <= ram; last_r <= last;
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
                // ---- MEM2POLY: read word w, write its two coefficients ----
                P_RD:   if (mem_gnt) st <= P_W0;
                P_W0:   begin c1 <= mem_rdata[27:16]; st <= P_W1; end
                P_W1:   begin
                    w <= w + 1'b1;
                    if (w == 7'd127)  st <= IDLE;
                    else if (mem_gnt) st <= P_W0;    // next word already read
                    else              st <= P_RD;
                end
                // ---- POLY2MEM / POLYADD: read coefficients 2w, 2w+1 of RAM A ----
                K_A0:   st <= K_A1;
                K_A1:   begin c0 <= kp_rdata; st <= K_A2; end
                K_A2:   begin
                    c1 <= kp_rdata;
                    if (op_r == POLY2MEM) begin wreg <= {4'd0, kp_rdata, 4'd0, c0}; st <= K_WR; end
                    else st <= K_RD;
                end
                K_RD:   if (mem_gnt) st <= K_ADD;
                K_ADD:  begin
                    wreg <= {4'd0, addq(mem_rdata[27:16], c1), 4'd0, addq(mem_rdata[11:0], c0)};
                    st <= K_WR;
                end
                K_WR:   if (mem_gnt) begin
                    w <= w + 1'b1;
                    st <= (w == 7'd127) ? IDLE : K_A0;
                end
                default: st <= IDLE;
            endcase
        end
    end
endmodule
