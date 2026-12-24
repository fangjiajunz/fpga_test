`timescale 1ns / 1ps
`include "sdram_cmd_def.vh"

module sdram_rw_ctrl #(
    parameter integer CLK_FREQ_MHZ = 100,
    parameter integer TRCD_CLK     = 2,    // 行选通周期 (tRCD)
    parameter integer TCL_CLK      = 3,    // CAS 潜伏期 (CL)
    parameter integer TRP_CLK      = 4,    // 预充电周期 (tRP)
    parameter integer TWR_CLK      = 2     // 写恢复周期 (tWR)
) (
    input wire clk,
    input wire rst_n,
    input wire init_done,

    // 用户命令与数据流接口 (valid/ready 握手)
    input  wire        cmd_valid,  // 命令有效
    output wire        cmd_ready,  // 控制器就绪 (cmd_valid && cmd_ready 上升沿锁存命令)
    input  wire        cmd_wr,     // 操作方向 (1: 突发写; 0: 突发读)
    input  wire [23:0] cmd_addr,   // 线性起始地址
    input  wire [ 9:0] cmd_len,    // 以字计，写至少 2 字，读至少 CL+1 字，不跨 512 字行

    output wire wr_ready,  // 写数据消费应答 (从写数据源拉取下一拍数据)
    output reg  rd_valid,  // 读数据有效标志 (向读数据端输出一拍数据)
    output wire rw_busy,   // 读写控制器忙碌标志
    output reg  rw_done,   // 本次突发读/写完成脉冲

    // 仲裁器接口
    output reg  rw_bus_req,  // 向仲裁器申请总线
    input  wire rw_bus_ack,  // 仲裁器授权使用总线

    // 输出到仲裁器的 SDRAM 引脚信号
    output reg [ 3:0] rw_cmd,       // {cs_n, ras_n, cas_n, we_n}
    output reg [12:0] rw_addr_out,  // 驱动 SDRAM 的地址总线
    output reg [ 1:0] rw_ba,        // 驱动 SDRAM 的 Bank 地址
    output reg [ 1:0] rw_dqm,       // 数据掩码
    output reg        rw_cke,       // 时钟有效
    output reg        data_out_en   // 通知 PHY 输出使能 (三态门方向)
);

    // 工作状态机定义 (符合 sdram_cmd_def.vh 约定)
    reg [ 3:0] state;
    reg [ 3:0] next_state;

    reg [ 9:0] cnt_clk;
    reg        rd_or_wr;  // 0: 写操作; 1: 读操作
    reg [23:0] cur_addr;
    reg [ 9:0] cur_len;

    assign rw_busy   = (state != `W_IDLE) || rw_bus_req;
    assign cmd_ready = init_done && !rw_busy;

    // synthesis translate_off
    // 全页模式在行内回绕，必须在发令时检查末地址。加法扩位，避免非法长度溢出。
    always @(posedge clk) begin
        if (rst_n && cmd_valid && cmd_ready) begin
            if ((cmd_wr && cmd_len < 2) || (!cmd_wr && cmd_len <= TCL_CLK))
                $fatal(1, "SDRAM burst too short: wr=%b len=%d", cmd_wr, cmd_len);
            if ({2'b00, cmd_addr[8:0]} + {1'b0, cmd_len} > 11'd512)
                $fatal(1, "SDRAM burst crosses row: addr=%h len=%d", cmd_addr, cmd_len);
        end
    end
    // synthesis translate_on

    // 单命令通道 valid/ready 握手与总线请求生成
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rw_bus_req <= 1'b0;
            rd_or_wr   <= 1'b0;
            cur_addr   <= 24'd0;
            cur_len    <= 10'd0;
        end else if (rw_bus_ack) begin
            rw_bus_req <= 1'b0;  // 已经拿到总线许可，撤销请求
        end else if (cmd_valid && cmd_ready) begin
            rw_bus_req <= 1'b1;
            rd_or_wr   <= ~cmd_wr;
            cur_addr   <= cmd_addr;
            cur_len    <= cmd_len;
        end
    end

    // 时钟计数器 (各阶段延时及突发长度计数)
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) cnt_clk <= 10'd0;
        else
            case (state)
                `W_ACTIVE: cnt_clk <= 10'd0;
                `W_TRCD: cnt_clk <= (`end_trcd) ? 10'd0 : cnt_clk + 1'b1;
                `W_CL: cnt_clk <= (`end_tcl) ? 10'd0 : cnt_clk + 1'b1;
                `W_RD: cnt_clk <= (cnt_clk == cur_len + 10'd2) ? 10'd0 : cnt_clk + 1'b1;
                `W_WD: cnt_clk <= (cnt_clk == cur_len - 10'd2) ? 10'd0 : cnt_clk + 1'b1;
                `W_TWR: cnt_clk <= (`end_twr) ? 10'd0 : cnt_clk + 1'b1;
                `W_TRP: cnt_clk <= (`end_trp) ? 10'd0 : cnt_clk + 1'b1;
                default: cnt_clk <= 10'd0;
            endcase
    end

    // 状态转移逻辑
    always @(*) begin
        case (state)
            `W_IDLE: begin
                if (rw_bus_ack) next_state = `W_ACTIVE;
                else next_state = `W_IDLE;
            end

            `W_ACTIVE: next_state = `W_TRCD;

            `W_TRCD: begin
                if (cnt_clk == TRCD_CLK - 1) next_state = rd_or_wr ? `W_READ : `W_WRITE;
                else next_state = `W_TRCD;
            end

            // 读支路
            `W_READ: next_state = `W_CL;

            `W_CL: begin
                if (cnt_clk == TCL_CLK - 1) next_state = `W_RD;
                else next_state = `W_CL;
            end

            `W_RD: begin
                if (cnt_clk == cur_len + 10'd2) next_state = `W_PRE;
                else next_state = `W_RD;
            end

            // 写支路
            `W_WRITE: next_state = `W_WD;

            `W_WD: begin
                if (cnt_clk == cur_len - 10'd2) next_state = `W_TWR;
                else next_state = `W_WD;
            end

            `W_TWR: begin
                if (cnt_clk == TWR_CLK) next_state = `W_PRE;
                else next_state = `W_TWR;
            end

            // 统一收尾预充电
            `W_PRE: next_state = `W_TRP;

            `W_TRP: begin
                if (cnt_clk == TRP_CLK) next_state = `W_IDLE;
                else next_state = `W_TRP;
            end

            default: next_state = `W_IDLE;
        endcase
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) state <= `W_IDLE;
        else state <= next_state;
    end

    // PHY 在进入 W_WRITE 的边沿锁存首字，同一边沿消费 show-ahead 数据。
    // WRITE 命令本身已写入一个字，后续只需要 len-1 拍 W_WD。
    assign wr_ready = (state == `W_TRCD && next_state == `W_WRITE) ||
                      (state == `W_WRITE) ||
                      (state == `W_WD && cnt_clk < cur_len - 10'd2);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rd_valid <= 1'b0;
            rw_done  <= 1'b0;
        end else begin
            // 读响应：在进入 W_RD 的边沿 PHY 锁存 DOUT0，同步拉高 rd_valid 持续 cur_len 拍
            rd_valid <= (state == `W_CL && next_state == `W_RD) ||
                        (state == `W_RD && cnt_clk < cur_len - 10'd1);

            // 操作完成指示脉冲
            rw_done <= (state == `W_TRP && next_state == `W_IDLE);
        end
    end

    // 命令与物理地址总线驱动
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            {rw_cke, rw_cmd} <= `CMD_INIT;
            rw_addr_out      <= 13'h1FFF;
            rw_ba            <= 2'b11;
            rw_dqm           <= 2'b11;
            data_out_en      <= 1'b0;
        end else begin
            rw_cke <= 1'b1;
            rw_dqm <= 2'b00;

            case (next_state)
                `W_ACTIVE: begin
                    {rw_cke, rw_cmd} <= `CMD_ACTIVE;
                    rw_ba            <= cur_addr[23:22];
                    rw_addr_out      <= cur_addr[21:9];  // 行地址
                    data_out_en      <= 1'b0;
                end

                `W_READ: begin
                    {rw_cke, rw_cmd} <= `CMD_READ;
                    rw_ba            <= cur_addr[23:22];
                    rw_addr_out      <= {4'b0000, cur_addr[8:0]};  // 列地址
                    data_out_en      <= 1'b0;
                end

                `W_RD: begin
                    // 全页读的 STOP 与 READ 间隔 len 拍，两条命令具有相同 CAS 延迟。
                    if ((state == `W_CL && cur_len == TCL_CLK + 1) ||
                        (state == `W_RD && cnt_clk + TCL_CLK + 2 == cur_len)) begin
                        {rw_cke, rw_cmd} <= `CMD_B_STOP;
                    end else begin
                        {rw_cke, rw_cmd} <= `CMD_NOP;
                    end
                    rw_ba       <= 2'b11;
                    rw_addr_out <= 13'h1FFF;
                    data_out_en <= 1'b0;
                end

                `W_WRITE: begin
                    {rw_cke, rw_cmd} <= `CMD_WRITE;
                    rw_ba            <= cur_addr[23:22];
                    rw_addr_out      <= {4'b0000, cur_addr[8:0]};  // 列地址
                    data_out_en      <= 1'b1;  // 启动写数据输出使能
                end

                `W_WD: begin
                    {rw_cke, rw_cmd} <= `CMD_NOP;
                    rw_ba       <= 2'b11;
                    rw_addr_out <= 13'h1FFF;
                    data_out_en <= 1'b1;
                end

                `W_TWR: begin
                    if (state == `W_WD) begin
                        {rw_cke, rw_cmd} <= `CMD_B_STOP;  // 在进入 W_TWR 的首拍精确发出写突发终止
                    end else begin
                        {rw_cke, rw_cmd} <= `CMD_NOP;
                    end
                    rw_ba       <= 2'b11;
                    rw_addr_out <= 13'h1FFF;
                    data_out_en <= 1'b0;
                end

                `W_PRE: begin
                    {rw_cke, rw_cmd} <= `CMD_PRGE;
                    rw_ba            <= cur_addr[23:22];
                    rw_addr_out      <= 13'h0400;  // A10=1: 全/当前 Bank 预充电
                    data_out_en      <= 1'b0;
                end

                default: begin
                    {rw_cke, rw_cmd} <= `CMD_NOP;
                    rw_ba            <= 2'b11;
                    rw_addr_out      <= 13'h1FFF;
                    data_out_en      <= 1'b0;
                end
            endcase
        end
    end

endmodule
