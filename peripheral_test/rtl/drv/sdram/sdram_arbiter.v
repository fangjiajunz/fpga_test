`timescale 1ns / 1ps
`include "sdram_cmd_def.vh"

// 初始化 > 刷新 > 队首请求。发令条件与引脚寄存器共享同一个时钟边沿，
// 只有 issue_read/issue_write 才消耗一个字。空闲时保留各 Bank 的行。
module sdram_arbiter #(
    parameter integer TRCD_CLK = 2,
    parameter integer TRP_CLK  = 2,
    parameter integer TRC_CLK  = 6,
    parameter integer TRAS_CLK = 5,
    parameter integer TWR_CLK  = 2
) (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        init_done,
    input  wire [ 3:0] init_cmd,
    input  wire [12:0] init_addr,
    input  wire [ 1:0] init_ba,
    input  wire        init_cke,
    input  wire [ 1:0] init_dqm,
    input  wire        ref_req,
    output wire        ref_ack,

    input  wire [23:0] req_addr,
    input  wire        want_read,
    input  wire        want_write,
    input  wire [ 1:0] wr_strb,
    input  wire        rd_inflight,
    output wire        issue_read,
    output wire        issue_write,

    output reg  [ 3:0] phy_cmd,
    output reg  [12:0] phy_addr,
    output reg  [ 1:0] phy_ba,
    output reg         phy_cke,
    output reg  [ 1:0] phy_dqm,
    output reg         phy_data_out_en
);
    wire [ 1:0] bank;
    wire [12:0] row;
    wire [ 8:0] col;
    sdram_addr_map u_map (
        .sys_addr(req_addr), .bank_addr(bank), .row_addr(row), .col_addr(col)
    );

    reg [3:0] bank_open;
    reg [12:0] active_row [0:3];
    // 各 Bank 先并行比较行号，避免选择 13 位行号后再做整行比较。
    wire [3:0] hit;
    genvar b;
    generate
        for (b = 0; b < 4; b = b + 1) begin : gen_hit
            assign hit[b] = bank_open[b] && active_row[b] == row;
        end
    endgenerate
    wire row_hit = hit[bank];

    // 计数值表示后续必须空出的拍数。全局按最近一次 ACT/WRITE 计时，
    // 保守约束其它 Bank 的关行，但不限制已打开行的同向连续列访问。
    localparam integer ACT_TO_PRE = (TRAS_CLK + TRP_CLK < TRC_CLK) ?
                                     TRC_CLK - TRP_CLK : TRAS_CLK;
    reg [3:0] cmd_wait;
    reg [3:0] ras_wait;
    reg [3:0] wr_wait;
    wire available = init_done && cmd_wait == 0;
    wire can_close = ras_wait == 0 && wr_wait == 0 && !rd_inflight;
    wire access = available && !ref_req;
    wire need_access = access && (want_read || want_write);
    wire activate = need_access && !bank_open[bank];
    wire close_bank = need_access && bank_open[bank] && !row_hit && can_close;
    wire close_all = available && ref_req && (|bank_open) && can_close;

    // 刷新先关所有已开行并等足 tRP。判断只依赖物理流水线，不等待用户取数。
    assign ref_ack = available && ref_req && !(|bank_open) && can_close;
    assign issue_read = access && row_hit && want_read && wr_wait == 0;
    assign issue_write = access && row_hit && want_write && !rd_inflight;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            bank_open <= 4'b0000;
            cmd_wait  <= 0;
            ras_wait  <= 0;
            wr_wait   <= 0;
        end else begin
            if (cmd_wait != 0) cmd_wait <= cmd_wait - 1'b1;
            if (ras_wait != 0) ras_wait <= ras_wait - 1'b1;
            if (wr_wait  != 0) wr_wait  <= wr_wait  - 1'b1;

            if (activate) begin
                bank_open[bank] <= 1'b1;
                cmd_wait <= TRCD_CLK[3:0] - 1'b1;
                ras_wait <= ACT_TO_PRE[3:0] - 1'b1;
            end else if (close_all || close_bank) begin
                if (close_all) bank_open <= 4'b0000;
                else bank_open[bank] <= 1'b0;
                cmd_wait <= TRP_CLK[3:0] - 1'b1;
            end else if (ref_ack) begin
                cmd_wait <= TRC_CLK[3:0] - 1'b1;
            end else if (issue_write) begin
                wr_wait <= TWR_CLK[3:0] - 1'b1;
            end
        end
    end

    // bank_open 是行号有效位，未打开时无需复位行号寄存器。
    always @(posedge clk) begin
        if (activate) active_row[bank] <= row;
    end

    // 命令、地址、DQM 和 DQ 输出使能与 PHY 写数据同时寄存。
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            {phy_cke, phy_cmd} <= `CMD_INIT;
            phy_addr <= 0;
            phy_ba <= 0;
            phy_dqm <= 2'b11;
            phy_data_out_en <= 1'b0;
        end else if (!init_done) begin
            {phy_cke, phy_cmd} <= {init_cke, init_cmd};
            phy_addr <= init_addr;
            phy_ba <= init_ba;
            phy_dqm <= init_dqm;
            phy_data_out_en <= 1'b0;
        end else begin
            // 预充电只看 A10，空操作和刷新忽略地址。地址选择与比较并行，
            // 使列地址到引脚的路径不依赖行命中及读写 FIFO 的状态。
            phy_addr <= ref_req ? 13'h0400 :
                        bank_open[bank] ? {4'b0000, col} : row;
            phy_ba <= bank;
            phy_dqm <= issue_write ? ~wr_strb : 2'b00;
            phy_data_out_en <= issue_write;
            {phy_cke, phy_cmd} <= `CMD_NOP;
            if (close_all || close_bank)
                {phy_cke, phy_cmd} <= `CMD_PRGE;
            else if (ref_ack)
                {phy_cke, phy_cmd} <= `CMD_A_REF;
            else if (activate)
                {phy_cke, phy_cmd} <= `CMD_ACTIVE;
            else if (issue_read || issue_write)
                {phy_cke, phy_cmd} <= issue_write ? `CMD_WRITE : `CMD_READ;
        end
    end
endmodule
