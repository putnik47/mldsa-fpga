// Forward NTT for ML-DSA (FIPS 204, Algorithm 41): n = 256, q = 8380417.
// One Cooley-Tukey butterfly, not pipelined: 6 cycles per butterfly, 1024 butterflies. This is the first,
// stand-alone version, kept with its test (make in ntt/); the SoC uses the pipelined ntt/poly_arith.sv.
// Coefficients live in a dual-port RAM; the external port works only while the core is idle.
module ntt #(
    parameter string ZETA_FILE = "zetas.mem"
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        start,
    output logic        busy,
    output logic        done,       // one-cycle pulse
    // external access to the coefficient RAM (idle only), read latency 1 cycle
    input  logic        ext_we,
    input  logic [7:0]  ext_addr,
    input  logic [22:0] ext_wdata,
    output logic [22:0] ext_rdata
);
    localparam logic [22:0] Q   = 23'd8380417;
    localparam logic [22:0] M23 = 23'h7FFFFF;

    // ---------------- modular arithmetic ----------------
    // 2^23 = 2^13 - 1 (mod q), so x = a*2^23 + b  ->  a*2^13 - a + b
    function automatic logic [36:0] red_stage1(input logic [45:0] x);
        logic [22:0] a, b;
        a = x[45:23]; b = x[22:0];
        return {a, 13'b0} - {14'b0, a} + {14'b0, b};
    endfunction

    function automatic logic [22:0] red_stage2(input logic [36:0] y);
        logic [36:0] v;
        logic [13:0] c;
        v = y;
        for (int i = 0; i < 2; i++) begin
            c = v[36:23];
            v = {10'b0, c, 13'b0} - {23'b0, c} + {14'b0, v[22:0]};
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

    logic [2:0] layer;              // 0..7, len = 128 >> layer
    logic [6:0] k;                  // butterfly index inside the layer, 0..127
    logic [7:0] len, grp, j, jb, m;

    always_comb begin
        len = 8'd128 >> layer;
        grp = {1'b0, k} >> (3'd7 - layer);          // group number
        j   = (grp << (4'd8 - layer)) | ({1'b0, k} & (len - 1'b1));
        jb  = j | len;
        m   = (8'd1 << layer) + grp;
    end

    logic [22:0] a_r, b_r, z_r, z_q, t_r;
    logic [45:0] p_r;
    logic [36:0] y_r;

    // RAM ports: external port A while idle, butterfly otherwise
    logic [7:0]  addr_a, addr_b;
    logic        we_a, we_b;
    logic [22:0] wd_a, wd_b, rd_a, rd_b;

    always_comb begin
        if (fsm == IDLE) begin
            addr_a = ext_addr; we_a = ext_we; wd_a = ext_wdata;
        end else begin
            addr_a = j; we_a = (fsm == WR); wd_a = add_mod(a_r, t_r);
        end
        addr_b = jb; we_b = (fsm == WR); wd_b = sub_mod(a_r, t_r);
    end

    tdp_ram #(.W(23), .D(256)) u_ram (
        .clk, .addr_a, .addr_b, .we_a, .we_b, .wd_a, .wd_b, .rd_a, .rd_b);

    assign ext_rdata = rd_a;
    assign busy      = (fsm != IDLE);

    always_ff @(posedge clk) begin
        z_q  <= zrom[m];                 // synchronous ROM read, ready one cycle after RD
        done <= 1'b0;
        if (rst) begin
            fsm <= IDLE;
        end else begin
            case (fsm)
                IDLE:  if (start) begin layer <= '0; k <= '0; fsm <= RD; end
                RD:    fsm <= LATCH;                                   // RAM and ROM are read
                LATCH: begin a_r <= rd_a; b_r <= rd_b; z_r <= z_q; fsm <= MUL; end
                MUL:   begin p_r <= z_r * b_r;          fsm <= RED1; end
                RED1:  begin y_r <= red_stage1(p_r);    fsm <= RED2; end
                RED2:  begin t_r <= red_stage2(y_r);    fsm <= WR;   end
                WR: begin                                              // a+t and a-t written
                    if (k == 7'd127) begin
                        k <= '0;
                        if (layer == 3'd7) begin fsm <= IDLE; done <= 1'b1; end
                        else begin layer <= layer + 1'b1; fsm <= RD; end
                    end else begin
                        k <= k + 1'b1; fsm <= RD;
                    end
                end
                default: fsm <= IDLE;
            endcase
        end
    end
endmodule
