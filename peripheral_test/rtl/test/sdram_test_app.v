`timescale 1ns / 1ps

module sdram_test_app #(
    parameter [23:0] TEST_ADDR = 24'h000000,  // 测试读写线性起始地址
    parameter [9:0] TEST_BURST_LEN = 10'd512,  // 读写长度 (1~1023 个 16 位字)
    parameter integer AUTO_START_WAIT = 100_000  // 上电初始化完成后延时约 1ms (100MHz) 自动触发测试
) (
    input wire clk,   // 100MHz SDRAM 控制器工作时钟
    input wire rst_n, // 异步复位同步释放信号

    // 外部控制触发
    input wire btn_trigger,  // 手动重新触发测试脉冲 (1拍高电平脉冲)

    // SDRAM 控制器原生接口 (连接 sdram_top，单命令通道 valid/ready 握手)
    input wire        init_done,  // SDRAM 初始化完成标志
    input wire        cmd_ready,  // SDRAM 命令就绪
    input wire        rw_done,    // 单次突发读写完成脉冲
    input wire        wr_ready,   // 写数据消费应答
    input wire        rd_valid,   // 读数据有效标志
    input wire [15:0] rd_data,    // 读回数据

    output reg         cmd_valid,  // 突发命令有效
    output reg         cmd_wr,     // 操作方向 (1: 写; 0: 读)
    output reg  [23:0] cmd_addr,   // 突发起始地址
    output wire [ 9:0] cmd_len,    // 突发长度
    output reg  [15:0] wr_data,    // 写入数据流
    output wire        wr_valid,
    output wire [ 1:0] wr_strb,
    output wire        rd_ready,

    // 测试状态与结果指示
    output reg        test_busy,       // 测试正在进行中
    output reg        test_done,       // 测试完成
    output reg        test_pass,       // 测试通过 (读写数据完全一致)
    output reg        test_err,        // 测试失败 (检测到数据不匹配)
    output reg [15:0] error_cnt,       // 错误计数
    output reg [15:0] first_exp_data,  // 首个出错数据的期望值
    output reg [15:0] first_rd_data,   // 首个出错数据的实际读回值
    output reg        done_toggle      // 跨时钟域翻转指示脉冲
);

    assign cmd_len = TEST_BURST_LEN;

    // 状态机编码
    localparam [2:0] ST_POWER_WAIT = 3'd0;  // 上电等待初始化完成与稳定期
    localparam [2:0] ST_IDLE = 3'd1;  // 空闲待命
    localparam [2:0] ST_WRITE_REQ = 3'd2;  // 发起突发写请求
    localparam [2:0] ST_WRITE_DATA = 3'd3;  // 流式写入递增特征数据
    localparam [2:0] ST_READ_WAIT = 3'd4;  // 读前短暂缓冲等待
    localparam [2:0] ST_READ_REQ = 3'd5;  // 发起突发读请求
    localparam [2:0] ST_READ_DATA = 3'd6;  // 流式读取并实时核对数据
    localparam [2:0] ST_CHECK = 3'd7;  // 结算测试结果

    reg [ 2:0] state;
    reg [ 2:0] next_state;

    // 接收完最后一个写数据后停止提供新字，等待写恢复完成。
    reg [9:0] wr_left;
    assign wr_valid = state == ST_WRITE_DATA && wr_left != 0;
    assign wr_strb  = 2'b11;
    assign rd_ready = state == ST_READ_DATA;

    reg [23:0] cnt_wait;
    reg [ 3:0] cnt_gap;
    reg [15:0] expected_data;
    reg        error_latch;

    // 上电延时计数器
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) cnt_wait <= 24'd0;
        else if (state == ST_POWER_WAIT) begin
            if (init_done) cnt_wait <= cnt_wait + 1'b1;
        end else cnt_wait <= 24'd0;
    end

    // 读前间隙等待计数器
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) cnt_gap <= 4'd0;
        else if (state == ST_READ_WAIT) cnt_gap <= cnt_gap + 1'b1;
        else cnt_gap <= 4'd0;
    end

    // 外部按键触发信号跨时钟域边沿检测 (从 50MHz 到 100MHz)
    reg btn_trig_d0, btn_trig_d1, btn_trig_d2;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            btn_trig_d0 <= 1'b0;
            btn_trig_d1 <= 1'b0;
            btn_trig_d2 <= 1'b0;
        end else begin
            btn_trig_d0 <= btn_trigger;
            btn_trig_d1 <= btn_trig_d0;
            btn_trig_d2 <= btn_trig_d1;
        end
    end
    wire btn_trig_pulse = btn_trig_d1 && !btn_trig_d2;

    // 状态转移逻辑
    always @(*) begin
        case (state)
            ST_POWER_WAIT: begin
                if (init_done && (cnt_wait >= AUTO_START_WAIT)) next_state = ST_WRITE_REQ;
                else next_state = ST_POWER_WAIT;
            end

            ST_IDLE: begin
                if (btn_trig_pulse && cmd_ready) next_state = ST_WRITE_REQ;
                else next_state = ST_IDLE;
            end

            ST_WRITE_REQ: begin
                if (cmd_valid && cmd_ready) next_state = ST_WRITE_DATA;
                else next_state = ST_WRITE_REQ;
            end

            ST_WRITE_DATA: begin
                if (rw_done) next_state = ST_READ_WAIT;
                else next_state = ST_WRITE_DATA;
            end

            ST_READ_WAIT: begin
                if (cnt_gap >= 4'd10 && cmd_ready) next_state = ST_READ_REQ;
                else next_state = ST_READ_WAIT;
            end

            ST_READ_REQ: begin
                if (cmd_valid && cmd_ready) next_state = ST_READ_DATA;
                else next_state = ST_READ_REQ;
            end

            ST_READ_DATA: begin
                if (rw_done) next_state = ST_CHECK;
                else next_state = ST_READ_DATA;
            end

            ST_CHECK: begin
                next_state = ST_IDLE;
            end

            default: next_state = ST_IDLE;
        endcase
    end

    // 业务与时序控制逻辑
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state          <= ST_POWER_WAIT;
            cmd_valid      <= 1'b0;
            cmd_wr         <= 1'b0;
            cmd_addr       <= 24'd0;
            wr_data        <= 16'd0;
            wr_left        <= 10'd0;
            expected_data  <= 16'd0;
            error_cnt      <= 16'd0;
            error_latch    <= 1'b0;
            test_busy      <= 1'b0;
            test_done      <= 1'b0;
            test_pass      <= 1'b0;
            test_err       <= 1'b0;
            first_exp_data <= 16'h5A01;
            first_rd_data  <= 16'h0000;
            done_toggle    <= 1'b0;
        end else begin
            state <= next_state;

            case (state)
                ST_POWER_WAIT: begin
                    test_busy <= 1'b1;
                    test_done <= 1'b0;
                    test_pass <= 1'b0;
                    test_err  <= 1'b0;
                end

                ST_IDLE: begin
                    test_busy <= 1'b0;
                    cmd_valid <= 1'b0;
                    if (btn_trig_pulse && cmd_ready) begin
                        test_busy      <= 1'b1;
                        test_done      <= 1'b0;
                        test_pass      <= 1'b0;
                        test_err       <= 1'b0;
                        error_cnt      <= 16'd0;
                        error_latch    <= 1'b0;
                        first_exp_data <= 16'h5A01;
                        first_rd_data  <= 16'h0000;
                    end
                end

                ST_WRITE_REQ: begin
                    test_busy      <= 1'b1;
                    cmd_valid      <= !(cmd_valid && cmd_ready);
                    cmd_wr         <= 1'b1;
                    cmd_addr       <= TEST_ADDR;
                    wr_left        <= TEST_BURST_LEN;
                    wr_data        <= 16'h5A01;  // 起始写入特征数据
                    error_latch    <= 1'b0;
                    error_cnt      <= 16'd0;
                    first_exp_data <= 16'h5A01;
                    first_rd_data  <= 16'h0000;
                end

                ST_WRITE_DATA: begin
                    cmd_valid <= 1'b0;
                    if (wr_valid && wr_ready) begin
                        wr_left <= wr_left - 1'b1;
                        wr_data <= wr_data + 1'b1;
                    end
                end

                ST_READ_WAIT: begin
                    cmd_valid <= 1'b0;
                end

                ST_READ_REQ: begin
                    cmd_valid     <= !(cmd_valid && cmd_ready);
                    cmd_wr        <= 1'b0;
                    cmd_addr      <= TEST_ADDR;
                    expected_data <= 16'h5A01;  // 期望第 1 个读回的数据
                end

                ST_READ_DATA: begin
                    cmd_valid <= 1'b0;
                    // 接收有效读数据并实时比对
                    if (rd_valid && rd_ready) begin
                        if (rd_data != expected_data) begin
                            error_latch <= 1'b1;
                            if (error_cnt == 16'd0) begin
                                first_exp_data <= expected_data;
                                first_rd_data  <= rd_data;
                            end
                            error_cnt <= error_cnt + 1'b1;
                        end
                        expected_data <= expected_data + 1'b1;
                    end
                end

                ST_CHECK: begin
                    test_busy   <= 1'b0;
                    test_done   <= 1'b1;
                    done_toggle <= ~done_toggle;
                    if (error_latch || (error_cnt != 16'd0)) begin
                        test_pass <= 1'b0;
                        test_err  <= 1'b1;
                    end else begin
                        test_pass      <= 1'b1;
                        test_err       <= 1'b0;
                        first_exp_data <= 16'h5A01;
                        first_rd_data  <= 16'h5A01;
                    end
                end
            endcase
        end
    end

endmodule
