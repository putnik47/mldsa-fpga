// Polynomial arithmetic for ML-DSA (FIPS 204), n = 256, q = 8380417, one shared multiplier.
//   op 0 NTT : forward NTT of RAM A in place (Algorithm 41, Cooley-Tukey butterflies)
//   op 1 INTT: inverse NTT of RAM A in place (Algorithm 42, Gentleman-Sande butterflies, then * 256^-1)
//   op 2 PWM : RAM A[i] = RAM A[i] * RAM B[i] mod q (pointwise product in the NTT domain)
//   op 3 MAC : sum = (mac_first ? 0 : RAM D[i]) + RAM A[i] * RAM B[i] mod q, written to the accumulator
//              RAM D, or to RAM A with mac_last (ready for INTT). A row of the matrix product A * v takes
//              one MAC per entry and never leaves the unit.
// Pipelined: one butterfly or element per cycle. A butterfly reads two coefficients and writes two, which
// is four accesses, and a block RAM has two ports, so the layers go back and forth between RAM A and a
// scratch RAM C: layer 0 reads A and writes C, layer 1 reads C and writes A, and so on. Eight layers end
// in A. The element passes (PWM, the INTT scaling) read and write A in place, one port each. RAM B is
// only read. Between passes the pipeline drains, since the next layer reads what this one wrote.
//
//   cycle  t    t+1          t+2           t+3        t+4          t+5
//          addr RAM/ROM out  operands reg  multiply   reduce 1     reduce 2 -> t, write a +- t
//
// Cycles from start to done: NTT 8*(128+5) + 1 = 1 065, INTT 8*(128+5) + (256+5) + 1 = 1 326,
// PWM and MAC 256 + 5 + 1 = 262.
module poly_arith #(
    parameter string ZETA_FILE = "zetas.mem"
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        start,
    input  logic [1:0]  op,
    input  logic        mac_first,  // MAC: start a new sum (RAM D is taken as 0)
    input  logic        mac_last,   // MAC: write the sum to RAM A instead of RAM D
    output logic        busy,
    output logic        done,       // one-cycle pulse
    // external access while idle: ext_sel 0 = RAM A, 1 = RAM B; read latency 1 cycle
    input  logic        ext_sel,
    input  logic        ext_we,
    input  logic [7:0]  ext_addr,
    input  logic [22:0] ext_wdata,
    output logic [22:0] ext_rdata
);
    localparam logic [1:0]  OP_NTT = 2'd0, OP_INTT = 2'd1, OP_PWM = 2'd2, OP_MAC = 2'd3;
    localparam logic [22:0] Q      = 23'd8380417;
    localparam logic [22:0] F      = 23'd8347681;   // 256^-1 mod q
    localparam int          LAT    = 5;             // issue to write

    // ---------------- modular arithmetic ----------------
    // 2^23 = 2^13 - 1 (mod q), so x = a*2^23 + b  ->  a*2^13 - a + b
    // Input is a 23 x 24 bit product (< 2q^2 < 2^47), see the INTT operand below.
    function automatic logic [37:0] red_stage1(input logic [46:0] x);
        logic [23:0] a, b;
        a = x[46:23]; b = {1'b0, x[22:0]};
        return {a, 13'b0} - {14'b0, a} + {14'b0, b};
    endfunction

    function automatic logic [22:0] red_stage2(input logic [37:0] y);
        logic [37:0] v;
        logic [14:0] c;
        v = y;
        for (int n = 0; n < 2; n++) begin          // < 2^29 after the first pass, < 2^24 after the second
            c = v[37:23];
            v = {10'b0, c, 13'b0} - {23'b0, c} + {15'b0, v[22:0]};
        end
        return (v[23:0] >= {1'b0, Q}) ? 23'(v[23:0] - {1'b0, Q}) : v[22:0];
    endfunction

    function automatic logic [22:0] add_mod(input logic [22:0] a, input logic [22:0] b);
        logic [23:0] s;
        s = {1'b0, a} + {1'b0, b};
        return (s >= {1'b0, Q}) ? 23'(s - {1'b0, Q}) : s[22:0];
    endfunction

    function automatic logic [22:0] sub_mod(input logic [22:0] a, input logic [22:0] b);
        return (a >= b) ? a - b : a + Q - b;
    endfunction

    // ---------------- twiddle ROM: zetas[m] = 1753^brv8(m) mod q ----------------
    logic [22:0] zrom [256];
    initial $readmemh(ZETA_FILE, zrom);

    // ---------------- control state ----------------
    typedef enum logic [1:0] {IDLE, RUN, DRAIN} state_t;
    state_t fsm;

    logic [1:0] op_r;
    logic       first_r, last_r;    // MAC flags
    logic       elem;               // element-wise pass: PWM, MAC, or the final scaling of INTT
    logic [2:0] layer;              // butterfly layer 0..7; even layers read A and write C
    logic [7:0] k;                  // butterfly index 0..127, or element index 0..255
    logic [7:0] len, grp, j, jb, m;
    logic [3:0] wait_n;

    always_comb begin
        if (op_r == OP_NTT) begin    // len = 128, 64, ... 1;  m = 1 .. 255
            len = 8'd128 >> layer;
            grp = {1'b0, k[6:0]} >> (3'd7 - layer);
            j   = (grp << (4'd8 - {1'b0, layer})) | ({1'b0, k[6:0]} & (len - 1'b1));
            m   = (8'd1 << layer) + grp;
        end else begin               // len = 1, 2, ... 128;  m = 255 .. 1
            len = 8'd1 << layer;
            grp = {1'b0, k[6:0]} >> layer;
            j   = (grp << (4'd1 + {1'b0, layer})) | ({1'b0, k[6:0]} & (len - 1'b1));
            m   = 8'((9'd256 >> layer) - 9'd1 - {1'b0, grp});
        end
        jb = j | len;
    end

    wire issue = (fsm == RUN);
    wire last  = elem ? (k == 8'd255) : (k == 8'd127);

    // ---------------- pipeline registers ----------------
    // control, indexed by the cycle in which it is used: [1] = t+1 ... [LAT] = t+5 (write)
    logic [LAT:1]  v_p;             // valid
    logic [LAT:1]  c_p;             // butterfly of an odd layer: reads RAM C, writes RAM A
    logic [LAT:1]  e_p;             // element pass
    logic [7:0]    ja_p [LAT:1];    // first address (the element index in an element pass)
    logic [7:0]    jb_p [LAT:1];

    logic [22:0] z_q;               // ROM output, t+1
    logic [22:0] mx, a2, b2;        // t+2
    logic [23:0] my;                // up to 2q - 1 (INTT operand a + q - b)
    logic [46:0] p_r;               // t+3
    logic [22:0] a3, b3;
    logic [37:0] y_r;               // t+4
    logic [22:0] a4, b4;
    logic [22:0] t_r, a5, b5;       // t+5
    logic [22:0] d2, d3, d4, d5;    // MAC addend: RAM D, or 0 for the first product

    // ---------------- memories ----------------
    logic [7:0]  a_addr_a, a_addr_b, c_addr_a, c_addr_b, b_addr_a, d_addr_b;
    logic        a_we_a, a_we_b, c_we, b_we_a, d_we;
    logic [22:0] a_wd_a, a_wd_b, c_wd_a, c_wd_b, b_wd_a;
    logic [22:0] a_rd_a, a_rd_b, c_rd_a, c_rd_b, b_rd_a, b_rd_b, d_rd_a, d_rd_b;
    logic [22:0] out0, out1;        // butterfly outputs, written at t+5
    logic [22:0] eout;              // element pass output: the product, or the MAC sum

    always_comb begin
        out0 = (op_r == OP_NTT) ? add_mod(a5, t_r) : add_mod(a5, b5);
        out1 = (op_r == OP_NTT) ? sub_mod(a5, t_r) : t_r;
        eout = (op_r == OP_MAC) ? add_mod(t_r, d5) : t_r;
    end

    wire wr      = v_p[LAT];
    wire wr_a_bf = wr && !e_p[LAT] &&  c_p[LAT];   // butterfly writes A (odd layer)
    wire wr_c    = wr && !e_p[LAT] && !c_p[LAT];   // butterfly writes C (even layer)
    wire wr_d    = wr &&  e_p[LAT] && (op_r == OP_MAC) && !last_r;   // MAC writes the accumulator
    wire wr_el   = wr &&  e_p[LAT] && !wr_d;      // other element passes write A through port b

    always_comb begin
        // RAM A port a: external access, butterfly write (odd layer), or read (even layer, element pass)
        if (fsm == IDLE) begin
            a_addr_a = ext_addr; a_we_a = ext_we & ~ext_sel; a_wd_a = ext_wdata;
        end else if (wr_a_bf) begin
            a_addr_a = ja_p[LAT]; a_we_a = 1'b1; a_wd_a = out0;
        end else begin
            a_addr_a = elem ? k : j; a_we_a = 1'b0; a_wd_a = out0;
        end
        // RAM A port b: butterfly write, element write, or butterfly read of jb
        if (wr_a_bf) begin
            a_addr_b = jb_p[LAT]; a_we_b = 1'b1; a_wd_b = out1;
        end else if (wr_el) begin
            a_addr_b = ja_p[LAT]; a_we_b = 1'b1; a_wd_b = eout;
        end else begin
            a_addr_b = jb; a_we_b = 1'b0; a_wd_b = out1;
        end
        // RAM C: read in odd layers, written in even layers
        c_we     = wr_c;
        c_addr_a = wr_c ? ja_p[LAT] : j;
        c_addr_b = wr_c ? jb_p[LAT] : jb;
        c_wd_a   = out0;
        c_wd_b   = out1;
        // RAM D (accumulator): read through port a, written through port b
        d_we     = wr_d;
        d_addr_b = ja_p[LAT];
        // RAM B: external access, read by PWM and MAC
        b_addr_a = (fsm == IDLE) ? ext_addr : k;
        b_we_a   = (fsm == IDLE) & ext_we & ext_sel;
        b_wd_a   = ext_wdata;
    end

    tdp_ram #(.W(23), .D(256)) u_ram_a (
        .clk, .addr_a(a_addr_a), .addr_b(a_addr_b), .we_a(a_we_a), .we_b(a_we_b),
        .wd_a(a_wd_a), .wd_b(a_wd_b), .rd_a(a_rd_a), .rd_b(a_rd_b));

    tdp_ram #(.W(23), .D(256)) u_ram_b (
        .clk, .addr_a(b_addr_a), .addr_b(8'd0), .we_a(b_we_a), .we_b(1'b0),
        .wd_a(b_wd_a), .wd_b(23'd0), .rd_a(b_rd_a), .rd_b(b_rd_b));

    tdp_ram #(.W(23), .D(256)) u_ram_c (
        .clk, .addr_a(c_addr_a), .addr_b(c_addr_b), .we_a(c_we), .we_b(c_we),
        .wd_a(c_wd_a), .wd_b(c_wd_b), .rd_a(c_rd_a), .rd_b(c_rd_b));

    tdp_ram #(.W(23), .D(256)) u_ram_d (
        .clk, .addr_a(k), .addr_b(d_addr_b), .we_a(1'b0), .we_b(d_we),
        .wd_a(23'd0), .wd_b(eout), .rd_a(d_rd_a), .rd_b(d_rd_b));

    assign ext_rdata = ext_sel ? b_rd_a : a_rd_a;
    assign busy      = (fsm != IDLE);

    // ---------------- datapath ----------------
    logic [22:0] ra, rb;            // the two coefficients read, t+1
    assign ra = c_p[1] ? c_rd_a : a_rd_a;
    assign rb = c_p[1] ? c_rd_b : a_rd_b;

    always_ff @(posedge clk) begin
        z_q <= zrom[m];
        // t+1 -> t+2: multiplier operands
        a2 <= ra; b2 <= rb;
        d2 <= first_r ? 23'd0 : d_rd_a;
        d3 <= d2; d4 <= d3; d5 <= d4;
        if (e_p[1]) begin
            mx <= (op_r == OP_INTT) ? F : b_rd_a;
            my <= {1'b0, a_rd_a};
        end else if (op_r == OP_NTT) begin
            mx <= z_q;                           // t = zeta * b
            my <= {1'b0, rb};
        end else begin
            // t = -zeta * (a - b) = (q - zeta) * (a + q - b): a + q - b is in [1, 2q) and needs no
            // compare on the RAM output path; the reduction removes the extra q
            mx <= Q - z_q;
            my <= {1'b0, ra} + {1'b0, Q} - {1'b0, rb};
        end
        // t+2 -> t+3 -> t+4 -> t+5
        p_r <= mx * my;          a3 <= a2; b3 <= b2;
        y_r <= red_stage1(p_r);  a4 <= a3; b4 <= b3;
        t_r <= red_stage2(y_r);  a5 <= a4; b5 <= b4;
    end

    always_ff @(posedge clk) begin
        done <= 1'b0;
        v_p  <= {v_p[LAT-1:1], issue};
        c_p  <= {c_p[LAT-1:1], layer[0] & ~elem};
        e_p  <= {e_p[LAT-1:1], elem};
        ja_p[1] <= elem ? k : j;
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
                    op_r <= op; layer <= '0; k <= '0;
                    first_r <= mac_first; last_r <= mac_last;
                    elem <= (op == OP_PWM) || (op == OP_MAC); fsm <= RUN;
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
                        if (elem) begin
                            fsm <= IDLE; done <= 1'b1;
                        end else if (layer == 3'd7) begin
                            if (op_r == OP_INTT) elem <= 1'b1;     // scaling pass
                            else begin fsm <= IDLE; done <= 1'b1; end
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
