// Polynomial arithmetic for ML-DSA (FIPS 204), n = 256, q = 8380417, one shared multiplier.
//   op 0 NTT : forward NTT of RAM A in place (Algorithm 41, Cooley-Tukey butterflies)
//   op 1 INTT: inverse NTT of RAM A in place (Algorithm 42, Gentleman-Sande butterflies, then * 256^-1)
//   op 2 PWM : RAM A[i] = RAM A[i] * RAM B[i] mod q (pointwise product in the NTT domain)
// Not pipelined: 6 cycles per butterfly or per element.
// Cycles: NTT 1024*6, INTT 1024*6 + 256*6, PWM 256*6 (+1).
module poly_arith #(
    parameter string ZETA_FILE = "zetas.mem"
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
    input  logic [22:0] ext_wdata,
    output logic [22:0] ext_rdata
);
    localparam logic [1:0]  OP_NTT = 2'd0, OP_INTT = 2'd1, OP_PWM = 2'd2;
    localparam logic [22:0] Q      = 23'd8380417;
    localparam logic [22:0] F      = 23'd8347681;   // 256^-1 mod q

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

    // ---------------- control ----------------
    typedef enum logic [2:0] {IDLE, RD, LATCH, MUL, RED1, RED2, WR} state_t;
    state_t fsm;

    logic [1:0] op_r;
    logic       elem;               // element-wise pass: PWM, or the final scaling of INTT
    logic [2:0] layer;              // butterfly layer 0..7
    logic [6:0] k;                  // butterfly index inside the layer
    logic [7:0] i;                  // element index
    logic [7:0] len, grp, j, jb, m;

    always_comb begin
        if (op_r == OP_NTT) begin    // len = 128, 64, ... 1;  m = 1 .. 255
            len = 8'd128 >> layer;
            grp = {1'b0, k} >> (3'd7 - layer);
            j   = (grp << (4'd8 - {1'b0, layer})) | ({1'b0, k} & (len - 1'b1));
            m   = (8'd1 << layer) + grp;
        end else begin               // len = 1, 2, ... 128;  m = 255 .. 1
            len = 8'd1 << layer;
            grp = {1'b0, k} >> layer;
            j   = (grp << (4'd1 + {1'b0, layer})) | ({1'b0, k} & (len - 1'b1));
            m   = 8'((9'd256 >> layer) - 9'd1 - {1'b0, grp});
        end
        jb = j | len;
    end

    logic [22:0] a_r, b_r, z_q, mx, t_r;
    logic [23:0] my;                // up to 2q - 1 (INTT operand a + q - b)
    logic [46:0] p_r;
    logic [37:0] y_r;

    // ---------------- memories ----------------
    logic [7:0]  a_addr_a, a_addr_b, b_addr_a;
    logic        a_we_a, a_we_b, b_we_a;
    logic [22:0] a_wd_a, a_wd_b, b_wd_a;
    logic [22:0] a_rd_a, a_rd_b, b_rd_a, b_rd_b;

    always_comb begin
        if (fsm == IDLE) begin
            a_addr_a = ext_addr; a_we_a = ext_we & ~ext_sel; a_wd_a = ext_wdata;
            b_addr_a = ext_addr; b_we_a = ext_we &  ext_sel; b_wd_a = ext_wdata;
        end else begin
            a_addr_a = elem ? i : j;
            a_we_a   = (fsm == WR);
            a_wd_a   = elem              ? t_r :
                       (op_r == OP_NTT)  ? add_mod(a_r, t_r) : add_mod(a_r, b_r);
            b_addr_a = i; b_we_a = 1'b0; b_wd_a = '0;
        end
        a_addr_b = jb;
        a_we_b   = (fsm == WR) && !elem;
        a_wd_b   = (op_r == OP_NTT) ? sub_mod(a_r, t_r) : t_r;
    end

    tdp_ram #(.W(23), .D(256)) u_ram_a (
        .clk, .addr_a(a_addr_a), .addr_b(a_addr_b), .we_a(a_we_a), .we_b(a_we_b),
        .wd_a(a_wd_a), .wd_b(a_wd_b), .rd_a(a_rd_a), .rd_b(a_rd_b));

    tdp_ram #(.W(23), .D(256)) u_ram_b (
        .clk, .addr_a(b_addr_a), .addr_b(8'd0), .we_a(b_we_a), .we_b(1'b0),
        .wd_a(b_wd_a), .wd_b(23'd0), .rd_a(b_rd_a), .rd_b(b_rd_b));

    assign ext_rdata = ext_sel ? b_rd_a : a_rd_a;
    assign busy      = (fsm != IDLE);

    // ---------------- FSM and datapath ----------------
    always_ff @(posedge clk) begin
        z_q  <= zrom[m];
        done <= 1'b0;
        if (rst) begin
            fsm <= IDLE;
        end else begin
            case (fsm)
                IDLE: if (start) begin
                    op_r <= op; layer <= '0; k <= '0; i <= '0;
                    elem <= (op == OP_PWM); fsm <= RD;
                end
                RD: fsm <= LATCH;
                LATCH: begin                // choose multiplier operands
                    a_r <= a_rd_a; b_r <= a_rd_b;
                    if (elem) begin
                        mx <= (op_r == OP_PWM) ? b_rd_a : F;
                        my <= {1'b0, a_rd_a};
                    end else if (op_r == OP_NTT) begin
                        mx <= z_q;                       // t = zeta * b
                        my <= {1'b0, a_rd_b};
                    end else begin
                        // t = -zeta * (a - b). a + q - b is in [1, 2q) and needs no compare or mux,
                        // which keeps the RAM output -> DSP input path short; the reduction removes the extra q.
                        mx <= Q - z_q;
                        my <= {1'b0, a_rd_a} + {1'b0, Q} - {1'b0, a_rd_b};
                    end
                    fsm <= MUL;
                end
                MUL:  begin p_r <= mx * my;           fsm <= RED1; end
                RED1: begin y_r <= red_stage1(p_r);   fsm <= RED2; end
                RED2: begin t_r <= red_stage2(y_r);   fsm <= WR;   end
                WR: begin
                    fsm <= RD;
                    if (elem) begin
                        if (i == 8'd255) begin fsm <= IDLE; done <= 1'b1; end
                        else i <= i + 1'b1;
                    end else if (k == 7'd127) begin
                        k <= '0;
                        if (layer == 3'd7) begin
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
