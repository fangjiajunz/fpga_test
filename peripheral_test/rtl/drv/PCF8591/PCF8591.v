`timescale 1ns / 1ps

// ==============================================================================
// 模块名称 : PCF8591
// 模块功能 : PCF8591 8 位 ADC/DAC I2C 读写驱动 (四段式状态机)
//   1. 写通道 (DAC) : wr_en 上升沿锁存控制字 wr_addr 与数据 wr_din，发送写帧后拉高 done 1 拍
//   2. 读通道 (ADC) : rd_en 上升沿锁存控制字 rd_addr，先写控制字再 ReSTART 读 1 字节，
//                     完成后拉高 done 与 rd_valid 1 拍并输出 rd_dout
//   3. 底层复用 i2c_master，支持 7 位从机地址 (默认 A2A1A0 全接地 7'h48) 与 NACK 检测
// ==============================================================================

module PCF8591 #(
    parameter integer       CLK_FREQ   = 50_000_000,  // 系统时钟频率 (Hz)
    parameter integer       I2C_FREQ   = 100_000,     // I2C SCL 频率 (Hz)
    parameter         [6:0] SLAVE_ADDR = 7'h48        // PCF8591 7 位从机地址 (1001_A2A1A0，默认 0x48)
) (
    input wire clk,
    input wire rst_n,
    inout wire scl,
    inout wire sda,

    // 外部写通道 (上升沿或单拍脉冲触发)
    input wire       wr_en,
    input wire [7:0] wr_addr,  // 控制字 (Control Byte，使能 DAC 输出时 bit6=1)
    input wire [7:0] wr_din,   // DAC 输出数据

    // 外部读通道 (上升沿或单拍脉冲触发)
    input  wire       rd_en,
    input  wire [7:0] rd_addr,  // 控制字 (Control Byte，bit[1:0] 选择 ADC 通道)
    output reg  [7:0] rd_dout,
    output reg        rd_valid,

    // 状态反馈
    output wire busy,
    output reg  done,
    output reg  err_nack
);

    // ================= 1. 参数与信号统一前置声明 =================
    localparam [1:0] S_IDLE = 2'd0;  // 空闲，等待读写使能上升沿
    localparam [1:0] S_REQ = 2'd1;  // 向 i2c_master 输出 1 拍 start 请求
    localparam [1:0] S_WAIT = 2'd2;  // 等待 i2c_master 完成整帧传输
    localparam [1:0] S_DONE = 2'd3;  // 输出 1 拍完成标志并更新输出数据/错误标志

    // 四段式状态机信号
    reg  [1:0] state_c;
    reg  [1:0] state_n;

    wire       idle_to_req;
    wire       req_to_wait;
    wire       wait_to_done;
    wire       done_to_idle;

    // 外部使能上升沿检测
    reg        wr_en_d;
    reg        rd_en_d;
    wire       wr_en_pos;
    wire       rd_en_pos;

    // i2c_master 交互信号
    reg        start;
    reg        rw;
    reg        reg_addr_en;
    reg  [7:0] reg_addr;
    reg  [7:0] wr_data;
    wire       i2c_busy;
    wire       i2c_done;
    wire       i2c_nack;
    wire [7:0] i2c_rd_data;

    assign busy      = (state_c != S_IDLE) || i2c_busy;
    assign wr_en_pos = wr_en && !wr_en_d;
    assign rd_en_pos = rd_en && !rd_en_d;

    // ================= 2. 第一段：现态寄存 (时序逻辑) =================
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state_c <= S_IDLE;
        end else begin
            state_c <= state_n;
        end
    end

    // ================= 3. 第二段：状态转移条件 (组合逻辑) =================
    assign idle_to_req  = (state_c == S_IDLE) && (!i2c_busy) && (wr_en_pos || rd_en_pos);
    assign req_to_wait  = (state_c == S_REQ);
    assign wait_to_done = (state_c == S_WAIT) && i2c_done;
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
                if (wait_to_done) begin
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
            wr_en_d     <= 1'b0;
            rd_en_d     <= 1'b0;
            start       <= 1'b0;
            rw          <= 1'b0;
            reg_addr_en <= 1'b0;
            reg_addr    <= 8'h00;
            wr_data     <= 8'h00;
            rd_dout     <= 8'h00;
            rd_valid    <= 1'b0;
            done        <= 1'b0;
            err_nack    <= 1'b0;
        end else begin
            wr_en_d  <= wr_en;
            rd_en_d  <= rd_en;
            start    <= 1'b0;
            rd_valid <= 1'b0;
            done     <= 1'b0;

            if (idle_to_req) begin
                if (wr_en_pos) begin
                    rw          <= 1'b0;
                    reg_addr_en <= 1'b1;
                    reg_addr    <= wr_addr;
                    wr_data     <= wr_din;
                end else begin
                    rw          <= 1'b1;
                    reg_addr_en <= 1'b1;
                    reg_addr    <= rd_addr;
                end
                start    <= 1'b1;
                err_nack <= 1'b0;
            end else if (wait_to_done) begin
                done     <= 1'b1;
                err_nack <= i2c_nack;
                if (rw && !i2c_nack) begin
                    rd_dout  <= i2c_rd_data;
                    rd_valid <= 1'b1;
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
        .rw          (rw),
        .reg_addr_en (reg_addr_en),
        .reg_addr_len(1'b0),
        .reg_addr    ({8'h00, reg_addr}),
        .wr_data     (wr_data),
        .busy        (i2c_busy),
        .done        (i2c_done),
        .nack        (i2c_nack),
        .rd_data     (i2c_rd_data)
    );

endmodule
