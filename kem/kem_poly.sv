// Polynomial arithmetic for ML-KEM (FIPS 203), n = 256, q = 3329, one shared multiplier.
// The same unit serves ML-KEM-512, -768 and -1024: the parameter sets differ only in how often the
// firmware calls it.
//   op 0 NTT : NTT of RAM A in place (Algorithm 9: 7 layers, Cooley-Tukey butterflies)
//   op 1 INTT: inverse NTT of RAM A in place (Algorithm 10: Gentleman-Sande butterflies, then * 128^-1 = 3303)
//   op 2 BCM : RAM A = RAM A x RAM B in the NTT domain (Algorithms 11, 12): for each pair i
//              c0 = a0*b0 + (a1*b1 mod q)*gamma_i,  c1 = a0*b1 + a1*b0
//
// Pipelined: one multiply per cycle. A butterfly reads two coefficients and writes two, four accesses for
// a two-port block RAM, so the layers go back and forth between RAM A and a scratch RAM C (even layers read
// A and write C). Seven layers end in C; a last element pass brings the result back to A: a copy for NTT
// (multiply by 1), the scaling by 128^-1 for INTT. RAM B is only read.
// BaseCaseMultiply is five element passes over the 128 pairs, ordered so that no input is overwritten
// before its last use and the results land in A:
//   1: C[2k+1] = a1*b1        2: C[2k+1] = C[2k+1]*gamma_k      3: C[2k] = a0*b1
//   4: A[2k+1] = a1*b0 + C[2k]  (c1)                             5: A[2k] = a0*b0 + C[2k+1]  (c0)
// Each pass reads A, B and C through port a and writes through port b. Between passes the pipeline
// drains, since the next pass reads what this one wrote.
//
//   cycle  t    t+1          t+2       t+3       t+4           t+5           t+6
//          addr RAM/ROM out  operands  multiply  Barrett est.  x - e*q       reduce, write
//
// Reduction: Barrett for any x < 2^25 (kem_ref.py checks every such x).
// Cycles from start to done: NTT and INTT 7*(128+6) + (256+6) + 1 = 1 201, BCM 5*(128+6) + 1 = 671.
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
    localparam int          LAT    = 6;             // issue to write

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

    // ---------------- control state ----------------
    typedef enum logic [1:0] {IDLE, RUN, DRAIN} state_t;
    state_t fsm;

    logic [1:0] op_r;
    logic       elem;               // the last pass of NTT / INTT: C -> A, times 1 or 128^-1
    logic [2:0] layer;              // butterfly layer 0..6
    logic [2:0] bp;                 // BaseCaseMultiply pass 0..4
    logic [7:0] k;                  // butterfly or pair index 0..127, or element index 0..255
    logic [3:0] wait_n;
    logic [7:0] len, grp, j, jb, m;
    wire        bcm  = (op_r == OP_BCM);
    wire        bfly = !elem && !bcm;  // butterfly pass

    always_comb begin
        if (op_r == OP_NTT) begin    // len = 128, 64, ... 2;  m = 1 .. 127
            len = 8'd128 >> layer;
            grp = {1'b0, k[6:0]} >> (3'd7 - layer);
            j   = (grp << (4'd8 - {1'b0, layer})) | ({1'b0, k[6:0]} & (len - 1'b1));
            m   = (8'd1 << layer) + grp;
        end else begin               // len = 2, 4, ... 128;  m = 127 .. 1
            len = 8'd2 << layer;
            grp = {1'b0, k[6:0]} >> (layer + 3'd1);
            j   = (grp << (4'd2 + {1'b0, layer})) | ({1'b0, k[6:0]} & (len - 1'b1));
            m   = 8'((8'd128 >> layer) - 8'd1 - grp);
        end
        jb = j | len;
    end

    // element passes: operand sources and destination (constant during a pass)
    localparam logic [1:0] MX_B = 2'd0, MX_G = 2'd1, MX_F = 2'd2, MX_ONE = 2'd3;
    logic       my_c, add_en, dst_c;   // multiplicand from C, add C[...] to the result, write C
    logic [1:0] mx_sel;
    logic       pa, pb, pc, pd;        // pair element (0 = 2k, 1 = 2k+1) read from A, B, C, written
    always_comb begin
        my_c = 1'b0; add_en = 1'b0; dst_c = 1'b0; mx_sel = MX_B;
        pa = 1'b0; pb = 1'b0; pc = 1'b0; pd = 1'b0;
        if (elem) begin
            my_c = 1'b1; mx_sel = (op_r == OP_NTT) ? MX_ONE : MX_F;
        end else unique case (bp)
            3'd0: begin pa = 1'b1; pb = 1'b1; dst_c = 1'b1; pd = 1'b1; end                  // a1*b1
            3'd1: begin my_c = 1'b1; pc = 1'b1; mx_sel = MX_G; dst_c = 1'b1; pd = 1'b1; end  // *gamma
            3'd2: begin pa = 1'b0; pb = 1'b1; dst_c = 1'b1; pd = 1'b0; end                  // a0*b1
            3'd3: begin pa = 1'b1; pb = 1'b0; add_en = 1'b1; pc = 1'b0; pd = 1'b1; end      // c1
            default: begin pa = 1'b0; pb = 1'b0; add_en = 1'b1; pc = 1'b1; pd = 1'b0; end   // c0
        endcase
    end
    wire [7:0] ea = elem ? k : {k[6:0], pa};
    wire [7:0] eb = {k[6:0], pb};
    wire [7:0] ec = elem ? k : {k[6:0], pc};
    wire [7:0] ed = elem ? k : {k[6:0], pd};

    wire issue = (fsm == RUN);
    wire last  = elem ? (k == 8'd255) : (k == 8'd127);

    // ---------------- pipeline ----------------
    logic [LAT:1] v_p;              // valid, indexed by the cycle in which it is used
    logic [7:0]   ja_p [LAT:1];     // first write address (the destination of an element pass)
    logic [7:0]   jb_p [LAT:1];

    logic [11:0] z_q;               // ROM output, t+1
    logic [11:0] mx;                // t+2
    logic [12:0] my;                // up to 2q - 1 (INTT operand a + q - b)
    logic [11:0] a2, b2, d2;        // butterfly inputs, addend
    logic [24:0] p3;                // t+3, < 2^25
    logic [11:0] a3, b3, d3;
    logic [13:0] e4;                // t+4, Barrett estimate < 2^25 / q
    logic [24:0] p4;
    logic [11:0] a4, b4, d4;
    logic [12:0] r5;                // t+5, x - e*q < 2q
    logic [11:0] a5, b5, d5;
    logic [11:0] t6, a6, b6, d6;    // t+6

    // ---------------- memories ----------------
    logic [7:0]  a_addr_a, a_addr_b, b_addr_a, c_addr_a, c_addr_b;
    logic        a_we_a, a_we_b, b_we_a, c_we_a, c_we_b;
    logic [11:0] a_wd_a, a_wd_b, b_wd_a, c_wd_a, c_wd_b;
    logic [11:0] a_rd_a, a_rd_b, b_rd_a, b_rd_b, c_rd_a, c_rd_b;
    logic [11:0] out0, out1, eout;

    always_comb begin
        out0 = (op_r == OP_NTT) ? add_mod(a6, t6) : add_mod(a6, b6);
        out1 = (op_r == OP_NTT) ? sub_mod(a6, t6) : t6;
        eout = add_en ? add_mod(t6, d6) : t6;
    end

    wire wr      = v_p[LAT];
    wire wr_bf_a = wr &&  bfly &&  layer[0];       // odd layer writes A
    wire wr_bf_c = wr &&  bfly && !layer[0];       // even layer writes C
    wire wr_el_a = wr && !bfly && !dst_c;
    wire wr_el_c = wr && !bfly &&  dst_c;

    always_comb begin
        // RAM A
        if (fsm == IDLE) begin
            a_addr_a = ext_addr; a_we_a = ext_we & ~ext_sel; a_wd_a = ext_wdata;
        end else if (wr_bf_a) begin
            a_addr_a = ja_p[LAT]; a_we_a = 1'b1; a_wd_a = out0;
        end else begin
            a_addr_a = bfly ? j : ea; a_we_a = 1'b0; a_wd_a = out0;
        end
        if (wr_bf_a) begin
            a_addr_b = jb_p[LAT]; a_we_b = 1'b1; a_wd_b = out1;
        end else if (wr_el_a) begin
            a_addr_b = ja_p[LAT]; a_we_b = 1'b1; a_wd_b = eout;
        end else begin
            a_addr_b = jb; a_we_b = 1'b0; a_wd_b = out1;
        end
        // RAM C
        if (wr_bf_c) begin
            c_addr_a = ja_p[LAT]; c_we_a = 1'b1; c_wd_a = out0;
        end else begin
            c_addr_a = bfly ? j : ec; c_we_a = 1'b0; c_wd_a = out0;
        end
        if (wr_bf_c) begin
            c_addr_b = jb_p[LAT]; c_we_b = 1'b1; c_wd_b = out1;
        end else if (wr_el_c) begin
            c_addr_b = ja_p[LAT]; c_we_b = 1'b1; c_wd_b = eout;
        end else begin
            c_addr_b = jb; c_we_b = 1'b0; c_wd_b = out1;
        end
        // RAM B: external access, read by BCM
        b_addr_a = (fsm == IDLE) ? ext_addr : eb;
        b_we_a   = (fsm == IDLE) & ext_we & ext_sel;
        b_wd_a   = ext_wdata;
    end

    tdp_ram #(.W(12), .D(256)) u_ram_a (
        .clk, .addr_a(a_addr_a), .addr_b(a_addr_b), .we_a(a_we_a), .we_b(a_we_b),
        .wd_a(a_wd_a), .wd_b(a_wd_b), .rd_a(a_rd_a), .rd_b(a_rd_b));

    tdp_ram #(.W(12), .D(256)) u_ram_b (
        .clk, .addr_a(b_addr_a), .addr_b(8'd0), .we_a(b_we_a), .we_b(1'b0),
        .wd_a(b_wd_a), .wd_b(12'd0), .rd_a(b_rd_a), .rd_b(b_rd_b));

    tdp_ram #(.W(12), .D(256)) u_ram_c (
        .clk, .addr_a(c_addr_a), .addr_b(c_addr_b), .we_a(c_we_a), .we_b(c_we_b),
        .wd_a(c_wd_a), .wd_b(c_wd_b), .rd_a(c_rd_a), .rd_b(c_rd_b));

    assign ext_rdata = ext_sel ? b_rd_a : a_rd_a;
    assign busy      = (fsm != IDLE);

    // ---------------- datapath ----------------
    logic [11:0] ra, rb;            // butterfly inputs read at t+1
    assign ra = layer[0] ? c_rd_a : a_rd_a;
    assign rb = layer[0] ? c_rd_b : a_rd_b;

    logic [38:0] est;
    logic [24:0] eq, rem;
    logic [12:0] rq;
    assign est = {14'd0, p3} * {25'd0, BM};
    assign eq  = {11'd0, e4} * {13'd0, Q};
    assign rem = p4 - eq;
    assign rq  = r5 - {1'b0, Q};

    always_ff @(posedge clk) begin
        z_q <= zrom[bcm ? {1'b1, k[6:0]} : {1'b0, m[6:0]}];
        // t+1 -> t+2: multiplier operands
        a2 <= ra; b2 <= rb; d2 <= c_rd_a;
        if (!bfly) begin
            my <= {1'b0, my_c ? c_rd_a : a_rd_a};
            unique case (mx_sel)
                MX_B:    mx <= b_rd_a;
                MX_G:    mx <= z_q;
                MX_F:    mx <= F;
                default: mx <= 12'd1;
            endcase
        end else if (op_r == OP_NTT) begin
            mx <= z_q;                           // t = zeta * b
            my <= {1'b0, rb};
        end else begin
            // t = -zeta * (a - b) = (q - zeta) * (a + q - b): no compare or mux on the RAM output path;
            // the reduction removes the extra multiples of q
            mx <= Q - z_q;
            my <= {1'b0, ra} + {1'b0, Q} - {1'b0, rb};
        end
        // t+2 .. t+6
        p3 <= {13'd0, mx} * {12'd0, my};         a3 <= a2; b3 <= b2; d3 <= d2;
        e4 <= est[38:25]; p4 <= p3;              a4 <= a3; b4 <= b3; d4 <= d3;
        r5 <= rem[12:0];                         a5 <= a4; b5 <= b4; d5 <= d4;
        t6 <= (r5 >= {1'b0, Q}) ? rq[11:0] : r5[11:0];
        a6 <= a5; b6 <= b5; d6 <= d5;
    end

    always_ff @(posedge clk) begin
        done <= 1'b0;
        v_p  <= {v_p[LAT-1:1], issue};
        ja_p[1] <= bfly ? j : ed;
        jb_p[1] <= jb;
        for (int s = 2; s <= LAT; s++) begin
            ja_p[s] <= ja_p[s-1];
            jb_p[s] <= jb_p[s-1];
        end
        if (rst) begin
            fsm <= IDLE;
            v_p <= '0;
        end else begin
            case (fsm)
                IDLE: if (start) begin
                    op_r <= op; layer <= '0; bp <= '0; k <= '0; elem <= 1'b0; fsm <= RUN;
                end
                RUN: begin
                    k <= k + 1'b1;
                    if (last) begin fsm <= DRAIN; wait_n <= 4'(LAT); end
                end
                DRAIN: begin                 // the last write of the pass is in the cycle with wait_n = 1
                    wait_n <= wait_n - 1'b1;
                    if (wait_n == 4'd1) begin
                        k   <= '0;
                        fsm <= RUN;
                        if (elem || (bcm && bp == 3'd4)) begin
                            fsm <= IDLE; done <= 1'b1;
                        end else if (bcm) begin
                            bp <= bp + 1'b1;
                        end else if (layer == 3'd6) begin
                            elem <= 1'b1;
                        end else begin
                            layer <= layer + 1'b1;
                        end
                    end
                end
                default: fsm <= IDLE;
            endcase
        end
    end
endmodule
