// Polynomial arithmetic for ML-KEM (FIPS 203), n = 256, q = 3329, one shared multiplier.
// The same unit serves ML-KEM-512, -768 and -1024: the parameter sets differ only in how often the
// firmware calls it.
//   op 0 NTT : NTT of RAM A in place (Algorithm 9: 7 layers, Cooley-Tukey butterflies)
//   op 1 INTT: inverse NTT of RAM A in place (Algorithm 10: Gentleman-Sande butterflies, then * 128^-1 = 3303)
//   op 2 BCM : RAM A = RAM A x RAM B in the NTT domain (Algorithms 11, 12): for each pair i
//              c0 = a0*b0 + (a1*b1 mod q)*gamma_i,  c1 = a0*b1 + a1*b0
// Not pipelined. Reduction: Barrett for any x < 2^25 (kem_ref.py checks every such x).
// Cycles: NTT 896*7, INTT 896*7 + 256*7, BCM 128*17 (+1 each).
module kem_poly #(
    parameter string ZETA_FILE = "kem_zetas.mem"
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        start,
    input  logic [1:0]  op,
    output logic        busy,
    output logic        done,       // one-cycle pulse
    // external access while idle: ext_sel 0 = RAM A, 1 = RAM B; read latency 1 cycle
    input  logic        ext_sel,
    input  logic        ext_we,
    input  logic [7:0]  ext_addr,
    input  logic [11:0] ext_wdata,
    output logic [11:0] ext_rdata
);
    localparam logic [1:0]  OP_NTT = 2'd0, OP_INTT = 2'd1, OP_BCM = 2'd2;
    localparam logic [11:0] Q      = 12'd3329;
    localparam logic [11:0] F      = 12'd3303;      // 128^-1 mod q
    localparam logic [13:0] BM     = 14'd10079;     // floor(2^25 / q)

    function automatic logic [11:0] add_mod(input logic [11:0] a, input logic [11:0] b);
        logic [12:0] s;
        s = {1'b0, a} + {1'b0, b};
        return (s >= {1'b0, Q}) ? 12'(s - {1'b0, Q}) : s[11:0];
    endfunction

    function automatic logic [11:0] sub_mod(input logic [11:0] a, input logic [11:0] b);
        return (a >= b) ? a - b : a + Q - b;
    endfunction

    // ---------------- twiddle ROM: [0..127] zeta^BitRev7(m), [128..255] gamma_m = zeta^(2 BitRev7(m) + 1) ----------------
    logic [11:0] zrom [256];
    initial $readmemh(ZETA_FILE, zrom);

    // ---------------- control ----------------
    // RD -> LATCH -> MUL [-> RED1 -> RED2 -> RED3] -> ... -> WR
    // A butterfly or a scaling step is one multiply + reduce. BCM runs five multiplies per pair (bstep 0..4),
    // accumulating two products before a reduction where the formula adds them:
    //   0: a1*b1 -> reduce -> r1      1: a0*b0           2: + r1*gamma -> reduce -> c0
    //   3: a0*b1                      4: + a1*b0 -> reduce -> c1
    typedef enum logic [2:0] {IDLE, RD, LATCH, MUL, RED1, RED2, RED3, WR} state_t;
    state_t fsm;

    logic [1:0]  op_r;
    logic        elem;              // element-wise pass: the final scaling of INTT
    logic [2:0]  layer;             // butterfly layer 0..6
    logic [6:0]  k;                 // butterfly index inside the layer, or BCM pair index
    logic [7:0]  i;                 // element index (scaling pass)
    logic [2:0]  bstep;
    logic [7:0]  len, grp, j, jb, m;

    always_comb begin
        if (op_r == OP_NTT) begin    // len = 128, 64, ... 2;  m = 1 .. 127
            len = 8'd128 >> layer;
            grp = {1'b0, k} >> (3'd7 - layer);
            j   = (grp << (4'd8 - {1'b0, layer})) | ({1'b0, k} & (len - 1'b1));
            m   = (8'd1 << layer) + grp;
        end else begin               // len = 2, 4, ... 128;  m = 127 .. 1
            len = 8'd2 << layer;
            grp = {1'b0, k} >> (layer + 3'd1);
            j   = (grp << (4'd2 + {1'b0, layer})) | ({1'b0, k} & (len - 1'b1));
            m   = 8'((8'd128 >> layer) - 8'd1 - grp);
        end
        jb = j | len;
    end

    logic [11:0] a_r, b_r, a1_r, b1_r, z_q, g_q, g_r, r1_r, c0_r, t_r;
    logic [11:0] mx;
    logic [12:0] my;                // up to 2q - 1 (INTT operand a + q - b)
    logic [24:0] p_r;               // product or sum of two products, < 2^25
    logic [13:0] e_r;               // Barrett estimate, < 2^25 / q
    logic [12:0] r_r;               // x - e*q, < 2q

    // ---------------- memories ----------------
    logic [7:0]  a_addr_a, a_addr_b, b_addr_a, b_addr_b;
    logic        a_we_a, a_we_b, b_we_a;
    logic [11:0] a_wd_a, a_wd_b, b_wd_a;
    logic [11:0] a_rd_a, a_rd_b, b_rd_a, b_rd_b;
    wire         bcm = (op_r == OP_BCM);

    always_comb begin
        if (fsm == IDLE) begin
            a_addr_a = ext_addr; a_we_a = ext_we & ~ext_sel; a_wd_a = ext_wdata;
            b_addr_a = ext_addr; b_we_a = ext_we &  ext_sel; b_wd_a = ext_wdata;
        end else begin
            a_addr_a = elem ? i : bcm ? {k, 1'b0} : j;
            a_we_a   = (fsm == WR);
            a_wd_a   = elem              ? t_r  :
                       bcm               ? c0_r :
                       (op_r == OP_NTT)  ? add_mod(a_r, t_r) : add_mod(a_r, b_r);
            b_addr_a = {k, 1'b0}; b_we_a = 1'b0; b_wd_a = '0;
        end
        a_addr_b = bcm ? {k, 1'b1} : jb;
        a_we_b   = (fsm == WR) && !elem;
        a_wd_b   = (op_r == OP_NTT) ? sub_mod(a_r, t_r) : t_r;
        b_addr_b = {k, 1'b1};
    end

    tdp_ram #(.W(12), .D(256)) u_ram_a (
        .clk, .addr_a(a_addr_a), .addr_b(a_addr_b), .we_a(a_we_a), .we_b(a_we_b),
        .wd_a(a_wd_a), .wd_b(a_wd_b), .rd_a(a_rd_a), .rd_b(a_rd_b));

    tdp_ram #(.W(12), .D(256)) u_ram_b (
        .clk, .addr_a(b_addr_a), .addr_b(b_addr_b), .we_a(b_we_a), .we_b(1'b0),
        .wd_a(b_wd_a), .wd_b(12'd0), .rd_a(b_rd_a), .rd_b(b_rd_b));

    assign ext_rdata = ext_sel ? b_rd_a : a_rd_a;
    assign busy      = (fsm != IDLE);

    // Barrett: e = floor(x * m / 2^25) is floor(x / q) or one less, so x - e*q < 2q
    logic [38:0] est;
    logic [24:0] eq, rem;
    assign est = {14'd0, p_r} * {25'd0, BM};
    assign eq  = {11'd0, e_r} * {13'd0, Q};
    assign rem = p_r - eq;
    logic [12:0] rq;
    logic [11:0] red;                // fully reduced result
    assign rq  = r_r - {1'b0, Q};
    assign red = (r_r >= {1'b0, Q}) ? rq[11:0] : r_r[11:0];

    // multiplier operands for the BCM steps (all from registers)
    logic [11:0] bx, by;
    always_comb begin
        unique case (bstep)
            3'd0:    begin bx = a1_r; by = b1_r; end
            3'd1:    begin bx = a_r;  by = b_r;  end
            3'd2:    begin bx = r1_r; by = g_r;  end
            3'd3:    begin bx = a_r;  by = b1_r; end
            default: begin bx = a1_r; by = b_r;  end
        endcase
    end
    wire acc    = bcm && (bstep == 3'd2 || bstep == 3'd4);   // add to the previous product
    wire reduce = !bcm || bstep != 3'd1 && bstep != 3'd3;    // a reduction follows this multiply

    // ---------------- FSM and datapath ----------------
    always_ff @(posedge clk) begin
        z_q  <= zrom[{1'b0, m[6:0]}];
        g_q  <= zrom[{1'b1, k}];
        done <= 1'b0;
        if (rst) begin
            fsm <= IDLE;
        end else begin
            case (fsm)
                IDLE: if (start) begin
                    op_r <= op; layer <= '0; k <= '0; i <= '0; bstep <= '0;
                    elem <= 1'b0; fsm <= RD;
                end
                RD: fsm <= LATCH;
                LATCH: begin                // choose multiplier operands
                    a_r <= a_rd_a; b_r <= a_rd_b;
                    bstep <= '0;
                    if (bcm) begin           // a0 = A[2k], a1 = A[2k+1], b0 = B[2k], b1 = B[2k+1]
                        a1_r <= a_rd_b; b_r <= b_rd_a; b1_r <= b_rd_b;
                        g_r  <= g_q;            // ROM output registered before the multiplier
                    end else if (elem) begin
                        mx <= F;
                        my <= {1'b0, a_rd_a};
                    end else if (op_r == OP_NTT) begin
                        mx <= z_q;                       // t = zeta * b
                        my <= {1'b0, a_rd_b};
                    end else begin
                        // t = -zeta * (a - b) = (q - zeta) * (a + q - b): no compare or mux on the RAM
                        // output path; the reduction removes the extra multiples of q.
                        mx <= Q - z_q;
                        my <= {1'b0, a_rd_a} + {1'b0, Q} - {1'b0, a_rd_b};
                    end
                    fsm <= MUL;
                end
                MUL: begin
                    if (bcm) p_r <= (acc ? p_r : 25'd0) + ({13'd0, bx} * {13'd0, by});
                    else     p_r <= {12'd0, mx} * {12'd0, my};
                    if (reduce) fsm <= RED1;
                    else        bstep <= bstep + 1'b1;
                end
                RED1: begin e_r <= est[38:25];   fsm <= RED2; end
                RED2: begin r_r <= rem[12:0];    fsm <= RED3; end
                RED3: begin
                    t_r <= red;
                    fsm <= WR;
                    if (bcm && bstep != 3'd4) begin
                        if (bstep == 3'd0) r1_r <= red;
                        if (bstep == 3'd2) c0_r <= red;
                        bstep <= bstep + 1'b1;
                        fsm   <= MUL;
                    end
                end
                WR: begin
                    fsm <= RD;
                    if (elem) begin
                        if (i == 8'd255) begin fsm <= IDLE; done <= 1'b1; end
                        else i <= i + 1'b1;
                    end else if (k == 7'd127) begin
                        k <= '0;
                        if (bcm || layer == 3'd6) begin
                            if (op_r == OP_INTT) begin elem <= 1'b1; i <= '0; end   // scaling pass
                            else begin fsm <= IDLE; done <= 1'b1; end
                        end else begin
                            layer <= layer + 1'b1;
                        end
                    end else begin
                        k <= k + 1'b1;
                    end
                end
                default: fsm <= IDLE;
            endcase
        end
    end
endmodule
