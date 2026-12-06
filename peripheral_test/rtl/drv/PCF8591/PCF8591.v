`timescale 1ns / 1ps

// ==============================================================================
// 模块名称 : PCF8591
// 模块功能 : PCF8591 8 位 ADC/DAC 芯片级专用驱动 (四段式状态机)
//   1. 对上层屏蔽 I2C 细节、控制字编码与 ADC 双读丢旧值规则
//   2. ADC 通道 (sample_en + adc_ch): 自动连续两次读取 (第 1 次写控制字启动新转换，
//      丢弃旧数据；第 2 次取回本次最新采样值)，通过 adc_valid + adc_data 输出
//   3. DAC 通道 (dac_en + dac_out_en + dac_data): 自动配置控制字并记住 dac_active，
//      确保后续 ADC 采样不会意外关闭已使能的模拟输出 AOUT
// ==============================================================================

module PCF8591 #(
    parameter integer       CLK_FREQ   = 50_000_000, // 系统时钟频率 (Hz)
    parameter integer       I2C_FREQ   = 100_000,    // I2C SCL 频率 (Hz)
    parameter         [6:0] SLAVE_ADDR = 7'h48       // PCF8591 7 位从机地址 (1001_A2A1A0，默认 0x48)
) (
    input  wire       clk,
    input  wire       rst_n,
    inout  wire       scl,
    inout  wire       sda,

    // ADC 采样通道 (上升沿或单拍脉冲触发)
    input  wire       sample_en,
    input  wire [1:0] adc_ch,     // 采样通道选择: 00=AIN0, 01=AIN1, 10=AIN2, 11=AIN3
    output reg  [7:0] adc_data,   // 最近一次有效 ADC 采样结果
    output reg        adc_valid,  // 有效采样结果输出脉冲 (拉高 1 拍)

    // DAC 输出通道 (上升沿或单拍脉冲触发，不用时可接 0)
    input  wire       dac_en,
    input  wire       dac_out_en, // 1: 使能 AOUT 并输出 dac_data, 0: 关闭 AOUT
    input  wire [7:0] dac_data,   // 8 位 DAC 输出数值

    // 状态反馈
    output wire       busy,
    output reg        done,       // 一次 ADC 采集或 DAC 设置完成后拉高 1 拍
    output reg        err_nack    // 最近一次 I2C 传输是否收到 NACK
);

    // ================= 1. 参数与信号统一前置声明 =================
    localparam [1:0] S_IDLE = 2'd0; // 空闲，等待采样或 DAC 请求
    localparam [1:0] S_REQ  = 2'd1; // 向 i2c_master 输出 1 拍 start 请求
    localparam [1:0] S_WAIT = 2'd2; // 等待单次 I2C 事务完成
    localparam [1:0] S_DONE = 2'd3; // 输出 1 拍完成标志并更新数据/错误状态

    // 四段式状态机信号
    reg  [1:0] state_c;
    reg  [1:0] state_n;

    wire       idle_to_req;
    wire       req_to_wait;
    wire       wait_to_req;
    wire       wait_to_done;
    wire       done_to_idle;

    // 外部请求上升沿检测与锁存
    reg        sample_en_d;
    reg        dac_en_d;
    wire       sample_en_pos;
    wire       dac_en_pos;
    reg        sample_pending;
    reg        dac_pending;

    // 请求参数锁存与控制字生成
    reg        op_dac;
    reg        rd_step;       // 0: 第 1 次读(启动转换/丢弃旧值), 1: 第 2 次读(取回新值)
    reg  [1:0] adc_ch_q;
    reg        dac_out_en_q;
    reg  [7:0] dac_data_q;
    reg        dac_active;    // 记录当前芯片 DAC 使能状态，防止 ADC 读取时误关闭 AOUT

    wire       ctrl_dac_bit = op_dac ? dac_out_en_q : dac_active;
    wire [7:0] ctrl_byte    = {1'b0, ctrl_dac_bit, 2'b00, 1'b0, 1'b0, adc_ch_q};

    // i2c_master 交互信号
    reg        start;
    wire       i2c_busy;
    wire       i2c_done;
    wire       i2c_nack;
    wire [7:0] i2c_rd_data;

    assign busy          = (state_c != S_IDLE) || i2c_busy;
    assign sample_en_pos = sample_en && !sample_en_d;
    assign dac_en_pos    = dac_en && !dac_en_d;

    // ================= 2. 第一段：现态寄存 (时序逻辑) =================
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state_c <= S_IDLE;
        end else begin
            state_c <= state_n;
        end
    end

    // ================= 3. 第二段：状态转移条件 (组合逻辑) =================
    assign idle_to_req  = (state_c == S_IDLE) && (!i2c_busy) && (dac_pending || sample_pending);
    assign req_to_wait  = (state_c == S_REQ);
    assign wait_to_req  = (state_c == S_WAIT) && i2c_done && (!i2c_nack) && (!op_dac) && (!rd_step);
    assign wait_to_done = (state_c == S_WAIT) && i2c_done && (i2c_nack || op_dac || rd_step);
    assign done_to_idle = (state_c == S_DONE);

    // ================= 4. 第三段：次态译码 (组合逻辑) =================
    always @(*) begin
        state_n = state_c;

        case (state_c)
            S_IDLE: begin
                if (idle_to_req) begin
                    state_n = S_REQ;
                end
            end

            S_REQ: begin
                if (req_to_wait) begin
                    state_n = S_WAIT;
                end
            end

            S_WAIT: begin
                if (wait_to_req) begin
                    state_n = S_REQ;
                end else if (wait_to_done) begin
                    state_n = S_DONE;
                end
            end

            S_DONE: begin
                if (done_to_idle) begin
                    state_n = S_IDLE;
                end
            end

            default: begin
                state_n = S_IDLE;
            end
        endcase
    end

    // ================= 5. 第四段：输出与数据通路 (时序逻辑) =================
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            sample_en_d    <= 1'b0;
            dac_en_d       <= 1'b0;
            sample_pending <= 1'b0;
            dac_pending    <= 1'b0;
            op_dac         <= 1'b0;
            rd_step        <= 1'b0;
            adc_ch_q       <= 2'd0;
            dac_out_en_q   <= 1'b0;
            dac_data_q     <= 8'h00;
            dac_active     <= 1'b0;
            start          <= 1'b0;
            adc_data       <= 8'h00;
            adc_valid      <= 1'b0;
            done           <= 1'b0;
            err_nack       <= 1'b0;
        end else begin
            sample_en_d <= sample_en;
            dac_en_d    <= dac_en;
            start       <= 1'b0;
            adc_valid   <= 1'b0;
            done        <= 1'b0;

            if (dac_en_pos) begin
                dac_pending  <= 1'b1;
                dac_out_en_q <= dac_out_en;
                dac_data_q   <= dac_data;
            end else if (idle_to_req && dac_pending) begin
                dac_pending <= 1'b0;
            end

            if (sample_en_pos) begin
                sample_pending <= 1'b1;
                adc_ch_q       <= adc_ch;
            end else if (idle_to_req && (!dac_pending) && sample_pending) begin
                sample_pending <= 1'b0;
            end

            if (idle_to_req) begin
                op_dac   <= dac_pending;
                rd_step  <= 1'b0;
                start    <= 1'b1;
                err_nack <= 1'b0;
            end else if (wait_to_req) begin
                rd_step <= 1'b1;
                start   <= 1'b1;
            end else if (wait_to_done) begin
                done     <= 1'b1;
                err_nack <= i2c_nack;
                if (!i2c_nack) begin
                    if (op_dac) begin
                        dac_active <= dac_out_en_q;
                    end else begin
                        adc_data  <= i2c_rd_data;
                        adc_valid <= 1'b1;
                    end
                end
            end
        end
    end

    // ================= 6. 子模块例化 =================
    i2c_master #(
        .CLK_FREQ(CLK_FREQ),
        .I2C_FREQ(I2C_FREQ)
    ) u_i2c_master (
        .clk         (clk),
        .rst_n       (rst_n),
        .scl         (scl),
        .sda         (sda),
        .start       (start),
        .slave_addr  (SLAVE_ADDR),
        .rw          (!op_dac),
        .reg_addr_en (1'b1),
        .reg_addr_len(1'b0),
        .reg_addr    ({8'h00, ctrl_byte}),
        .wr_data     (dac_data_q),
        .busy        (i2c_busy),
        .done        (i2c_done),
        .nack        (i2c_nack),
        .rd_data     (i2c_rd_data)
    );

endmodule
