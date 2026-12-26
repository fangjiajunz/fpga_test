`timescale 1ns / 1ps

// 变长包 FIFO。写入在 wr_en && !wr_full 时接受，读取为 show-ahead。
// 非空包最后一字置 last。keep=11 表示双字节，末字允许 10（仅高字节有效）。
// 输出只包含有效字，空闲间隔不结束包。两个用户时钟应在复位期间及运行时持续提供。
module sdram_fifo_top #(
    parameter integer CLK_FREQ_MHZ = 100,
    parameter integer WAIT_200US_MAX = CLK_FREQ_MHZ * 200,
    parameter [23:0] BASE_ADDR = 24'h000000,
    parameter [23:0] MAX_ADDR  = 24'h3fffff
) (
    input  wire        ref_clk,
    input  wire        out_clk,
    input  wire        rst_n,
    output wire        init_done,

    input  wire        user_wr_clk,
    input  wire        user_wr_en,
    input  wire [15:0] user_wr_data,
    input  wire        user_wr_last,
    input  wire [1:0]  user_wr_keep,
    output wire        user_wr_full,

    input  wire        user_rd_clk,
    input  wire        user_rd_en,
    output wire [15:0] user_rd_data,
    output wire        user_rd_last,
    output wire [1:0]  user_rd_keep,
    output wire        user_rd_empty,

    output wire        sdram_clk,
    output wire        sdram_cke,
    output wire        sdram_cs_n,
    output wire        sdram_ras_n,
    output wire        sdram_cas_n,
    output wire        sdram_we_n,
    output wire [1:0]  sdram_ba,
    output wire [12:0] sdram_addr,
    output wire [1:0]  sdram_dqm,
    inout  wire [15:0] sdram_data
);
    wire in_full, in_empty, in_pop, in_last, in_odd;
    wire [15:0] in_data;
    wire out_push, out_full, out_last, out_odd, rd_odd;
    wire [8:0] out_used;
    wire [1:0] fill_idx, wr_idx;
    wire wr_pad, cmd_valid, cmd_ready, cmd_wr, sdram_wr_valid, sdram_wr_ready, rd_valid, rw_done;
    wire [23:0] cmd_addr;
    wire [15:0] rd_data;
    wire wr_ready;

    rst_sync u_wr_ready (
        .clk(user_wr_clk), .async_rst_n(rst_n), .ext_en(init_done), .sync_rst_n(wr_ready)
    );
    assign user_wr_full = !wr_ready || in_full;
    async_fifo_wrapper #(.DATA_WIDTH(18)) u_wr_fifo (
        .rst_n(rst_n),
        .wr_clk(user_wr_clk), .wr_en(user_wr_en && !user_wr_full),
        .wr_data({user_wr_last, user_wr_last && !user_wr_keep[0], user_wr_data}),
        .wr_full(in_full),
        .rd_clk(ref_clk), .rd_en(in_pop), .rd_empty(in_empty),
        .rd_data({in_last, in_odd, in_data})
    );

    reg [15:0] block_data [0:3];
    always @(posedge ref_clk) begin
        if (in_pop)
            block_data[fill_idx] <= {in_data[15:8], in_odd ? 8'd0 : in_data[7:0]};
    end
    wire [15:0] wr_data = wr_pad ? 16'd0 : block_data[wr_idx];

    // 在启动读事务前预留完整突发空间，满标志单独判断以覆盖水位计数饱和。
    wire out_room = !out_full && out_used <= 9'd508;
    async_fifo_wrapper #(.DATA_WIDTH(18)) u_rd_fifo (
        .rst_n(rst_n),
        .wr_clk(ref_clk), .wr_en(out_push), .wr_full(out_full), .wr_usedw(out_used),
        .wr_data({out_last, out_odd, rd_data}),
        .rd_clk(user_rd_clk), .rd_en(user_rd_en && !user_rd_empty),
        .rd_empty(user_rd_empty), .rd_data({user_rd_last, rd_odd, user_rd_data})
    );
    assign user_rd_keep = rd_odd ? 2'b10 : 2'b11;

    sdram_fifo_ctrl #(.BASE_ADDR(BASE_ADDR), .MAX_ADDR(MAX_ADDR)) u_ctrl (
        .clk(ref_clk), .rst_n(rst_n),
        .in_empty(in_empty), .in_pop(in_pop), .in_last(in_last), .in_odd(in_odd),
        .fill_idx(fill_idx), .wr_idx(wr_idx), .wr_pad(wr_pad),
        .out_room(out_room), .out_push(out_push), .out_last(out_last), .out_odd(out_odd),
        .cmd_ready(cmd_ready), .rw_done(rw_done),
        .wr_valid(sdram_wr_valid), .wr_ready(sdram_wr_ready), .rd_valid(rd_valid),
        .cmd_valid(cmd_valid), .cmd_wr(cmd_wr), .cmd_addr(cmd_addr)
    );

    sdram_top #(.CLK_FREQ_MHZ(CLK_FREQ_MHZ), .WAIT_200US_MAX(WAIT_200US_MAX)) u_sdram_top (
        .ref_clk(ref_clk), .out_clk(out_clk), .rst_n(rst_n),
        .init_done(init_done), .rw_busy(), .rw_done(rw_done),
        .cmd_valid(cmd_valid), .cmd_ready(cmd_ready), .cmd_wr(cmd_wr), .cmd_addr(cmd_addr), .cmd_len(10'd4),
        // u_ctrl 接受命令前已备齐整块数据、预留整块读空间。
        .wr_valid(sdram_wr_valid), .wr_data(wr_data), .wr_strb(2'b11), .wr_ready(sdram_wr_ready),
        .rd_ready(1'b1), .rd_valid(rd_valid), .rd_data(rd_data), .rd_last(), .wr_done(),
        .sdram_clk(sdram_clk), .sdram_cke(sdram_cke), .sdram_cs_n(sdram_cs_n),
        .sdram_ras_n(sdram_ras_n), .sdram_cas_n(sdram_cas_n), .sdram_we_n(sdram_we_n),
        .sdram_ba(sdram_ba), .sdram_addr(sdram_addr), .sdram_dqm(sdram_dqm), .sdram_data(sdram_data)
    );
endmodule
