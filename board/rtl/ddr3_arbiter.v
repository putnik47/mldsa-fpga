`timescale 1ns / 1ps

// Multi-port arbiter in front of the MIG native interface (ui_clk domain).
//
// Ideas taken from HSSDRC (opencores.org/projects/hssdrc, hssdrc_arbiter_in +
// sys_chid_i/sys_chid_o), moved one level up: MIG already handles banks,
// refresh and DDR3 timing (it has its own bank machines), so the job here is
// to KEEP MIG BUSY and share it between several masters:
//
//   * NPORTS request ports with round-robin between them (as HSSDRC's
//     arbiter_in picks a decoder), so the DMA cannot starve the CPU and
//     the other way round;
//   * command pipelining: a port can issue new requests without waiting for
//     the data of earlier reads, up to MAX_RD reads in flight
//     (MIG has 32 read buffers, DATA_BUF_ADDR_WIDTH = 5);
//   * the chid idea: for every issued read the port number goes into a
//     tag FIFO. MIG (ORDERING = "NORM") returns read data in command order,
//     so the head of the FIFO always tells whose response it is.
//     Responses have no backpressure (like HSSDRC's sys_vld_rdata): a port
//     must accept rsp_valid in any cycle.
//
// One packet = 128 bits = a full BL8 burst of the x16 device (8 beats of
// 16 bits). MIG app_addr addresses 16-bit words (columns), so the packet
// number (line) is shifted by 3: app_addr = {rank, line, 3'b000}.
// For BL8 the device ignores the 3 low column bits on writes, and on reads
// they set the word order in the burst (critical word first), so without the
// shift neighbouring packets 0..7 would land in ONE burst.
//
// Port: valid/ready, valid must not depend on ready. ready is given only in
// the cycle when the request is really taken into the output slot.
module ddr3_arbiter #(
    parameter integer NPORTS = 2,
    parameter integer MAX_RD = 32   // power of two, <= 32
) (
    input  wire                   clk,          // ui_clk
    input  wire                   rst,          // ui_clk_sync_rst (active HIGH)
    input  wire                   calib_done,   // init_calib_complete

    input  wire [NPORTS-1:0]      req_valid,
    output reg  [NPORTS-1:0]      req_ready,
    input  wire [NPORTS-1:0]      req_write,
    input  wire [NPORTS*24-1:0]   req_line,     // 16-byte packet number (256 MB window)
    input  wire [NPORTS*128-1:0]  req_wdata,
    input  wire [NPORTS*16-1:0]   req_wmask,    // 1 = do NOT write the byte (as app_wdf_mask)

    output reg  [NPORTS-1:0]      rsp_valid,    // one cycle, no backpressure
    output reg  [127:0]           rsp_data,     // shared data bus, valid per port

    output wire [27:0]            app_addr,
    output wire [2:0]             app_cmd,
    output wire                   app_en,
    output wire [127:0]           app_wdf_data,
    output wire                   app_wdf_end,
    output wire [15:0]            app_wdf_mask,
    output wire                   app_wdf_wren,
    input  wire [127:0]           app_rd_data,
    input  wire                   app_rd_data_valid,
    input  wire                   app_rdy,
    input  wire                   app_wdf_rdy
);

    localparam integer PW  = (NPORTS > 1) ? $clog2(NPORTS) : 1;
    localparam integer TW  = $clog2(MAX_RD);

    localparam [2:0] CMD_WRITE = 3'b000;
    localparam [2:0] CMD_READ  = 3'b001;

    // ---------------------------------------------------------------
    // Output slot: one command presented to MIG
    // ---------------------------------------------------------------
    reg          s_valid = 1'b0;
    reg          s_write = 1'b0;
    reg  [23:0]  s_line  = 24'h0;
    reg  [127:0] s_wdata = 128'h0;
    reg  [15:0]  s_wmask = 16'h0;
    reg  [PW-1:0] s_port = {PW{1'b0}};

    // A write is accepted atomically: command and data in ONE cycle. app_en is
    // asserted only when the write data FIFO is ready too, and app_wdf_wren
    // only when the command input is ready. The MIG interface allows dropping
    // app_en/app_wdf_wren before acceptance (plain valid/ready).
    wire fire = s_valid && app_rdy && (!s_write || app_wdf_rdy);

    assign app_en       = s_valid && (!s_write || app_wdf_rdy);
    assign app_cmd      = s_write ? CMD_WRITE : CMD_READ;
    assign app_addr     = {1'b0, s_line, 3'b000};
    assign app_wdf_wren = s_valid && s_write && app_rdy;
    assign app_wdf_end  = app_wdf_wren;           // 4:1 + BL8: one UI beat per packet
    assign app_wdf_data = s_wdata;
    assign app_wdf_mask = s_wmask;

    wire slot_load = !s_valid || fire;

    // ---------------------------------------------------------------
    // Reads in flight. A place is reserved when a read is loaded into the slot
    // (not when it is issued to MIG) and freed on app_rd_data_valid, so the
    // tag FIFO can never overflow.
    // ---------------------------------------------------------------
    reg  [TW:0] rd_cnt = {(TW+1){1'b0}};
    wire        rd_room = (rd_cnt < MAX_RD);

    // ---------------------------------------------------------------
    // Round-robin: scan the ports starting after the one that was granted
    // last.
    // ---------------------------------------------------------------
    reg  [PW-1:0] last = {PW{1'b0}};
    reg  [NPORTS-1:0] cand;
    reg  [PW-1:0] gidx;
    reg           gfound;
    integer i, k;

    always @* begin
        for (i = 0; i < NPORTS; i = i + 1)
            cand[i] = req_valid[i] && calib_done && slot_load &&
                      (req_write[i] || rd_room);

        gfound = 1'b0;
        gidx   = {PW{1'b0}};
        for (i = 1; i <= NPORTS; i = i + 1) begin
            k = (last + i) % NPORTS;
            if (!gfound && cand[k]) begin
                gfound = 1'b1;
                gidx   = k[PW-1:0];
            end
        end

        req_ready = {NPORTS{1'b0}};
        if (gfound) req_ready[gidx] = 1'b1;
    end

    wire rd_reserve = gfound && !req_write[gidx];

    // ---------------------------------------------------------------
    // tag FIFO: port number for every issued read
    // ---------------------------------------------------------------
    reg [PW-1:0] tag_mem [0:MAX_RD-1];
    reg [TW-1:0] tag_wp = {TW{1'b0}};
    reg [TW-1:0] tag_rp = {TW{1'b0}};

    always @(posedge clk) begin
        rsp_valid <= {NPORTS{1'b0}};

        if (rst) begin
            s_valid <= 1'b0;
            rd_cnt  <= {(TW+1){1'b0}};
            tag_wp  <= {TW{1'b0}};
            tag_rp  <= {TW{1'b0}};
            last    <= {PW{1'b0}};
        end else begin
            if (slot_load) begin
                s_valid <= gfound;
                if (gfound) begin
                    s_write <= req_write[gidx];
                    s_line  <= req_line [gidx*24  +: 24];
                    s_wdata <= req_wdata[gidx*128 +: 128];
                    s_wmask <= req_wmask[gidx*16  +: 16];
                    s_port  <= gidx;
                    last    <= gidx;
                end
            end

            if (fire && !s_write) begin
                tag_mem[tag_wp] <= s_port;
                tag_wp          <= tag_wp + 1'b1;
            end

            if (app_rd_data_valid) begin
                rsp_valid[tag_mem[tag_rp]] <= 1'b1;
                tag_rp <= tag_rp + 1'b1;
            end

            rd_cnt <= rd_cnt + rd_reserve - app_rd_data_valid;
        end

        rsp_data <= app_rd_data;
    end

`ifndef SYNTHESIS
    // safety checks, simulation only
    always @(posedge clk) if (!rst) begin
        if (app_rd_data_valid && rd_cnt == 0)
            $display("%t ERROR ddr3_arbiter: read data without outstanding tag", $time);
    end
`endif

endmodule
