`timescale 1ns / 1ps

// ==============================================================================
// 模块名称 : at24
// 模块功能 : AT24 系列 EEPROM 纯外部接口读写控制器
//   1. 写通道：wr_en 上升沿锁存 wr_addr/wr_din -> I2C 字节写 -> 等待 WR_DELAY_MS -> done 脉冲
//   2. 读通道：rd_en 上升沿锁存 rd_addr -> I2C 随机读 -> done 与 rd_valid 脉冲并输出 rd_dout
//   3. 写地址、写数据与读地址全部由外部传入，读出数据通过 rd_dout 输出
// ==============================================================================

module at24 #(
    parameter integer CLK_FREQ    = 50_000_000, // 系统时钟频率 (Hz)
    parameter integer I2C_FREQ    = 100_000,    // I2C SCL 频率 (Hz)
    parameter integer WR_DELAY_MS = 10,         // EEPROM 写周期等待 (ms, AT24C64 最大 tWR=5ms)
    parameter [ 6:0]  SLAVE_ADDR  = 7'h50,      // AT24C64 7 位从机地址 (1010_A2A1A0, 默认全接地 0x50)
    parameter         ADDR_16BIT  = 1'b1        // 0: 8 位字地址 (AT24C02), 1: 16 位字地址 (AT24C64)
) (
    input  wire        clk,
    input  wire        rst_n,
    inout  wire        scl,
    inout  wire        sda,

    // 外部写通道 (上升沿或单拍脉冲触发)
    input  wire        wr_en,
    input  wire [15:0] wr_addr,
    input  wire [ 7:0] wr_din,

    // 外部读通道 (上升沿或单拍脉冲触发)
    input  wire        rd_en,
    input  wire [15:0] rd_addr,
    output reg  [ 7:0] rd_dout,
    output reg         rd_valid,

    // 状态反馈
    output wire        busy,
    output reg         done,
    output reg         err_nack
);

    // -------------------------------------------------------------------------
    // 1. I2C 主机控制器例化
    // -------------------------------------------------------------------------
    reg         start;
    reg         rw;
    reg         reg_addr_en;
    reg  [15:0] reg_addr;
    reg  [ 7:0] wr_data;
    wire        i2c_busy;
    wire        i2c_done;
    wire        i2c_nack;
    wire [ 7:0] i2c_rd_data;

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
        .reg_addr_len(ADDR_16BIT),
        .reg_addr    (reg_addr),
        .wr_data     (wr_data),
        .busy        (i2c_busy),
        .done        (i2c_done),
        .nack        (i2c_nack),
        .rd_data     (i2c_rd_data)
    );

    // -------------------------------------------------------------------------
    // 2. 外部写/读使能上升沿检测 (兼容单拍脉冲与电平信号)
    // -------------------------------------------------------------------------
    reg wr_en_d;
    reg rd_en_d;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wr_en_d <= 1'b0;
            rd_en_d <= 1'b0;
        end else begin
            wr_en_d <= wr_en;
            rd_en_d <= rd_en;
        end
    end

    wire wr_en_pos = wr_en && !wr_en_d;
    wire rd_en_pos = rd_en && !rd_en_d;

    // -------------------------------------------------------------------------
    // 3. 状态机与写等待计时器 (复用 common/counter_mod_n)
    // -------------------------------------------------------------------------
    localparam [2:0] S_IDLE     = 3'd0,
                     S_WR_REQ   = 3'd1,
                     S_WR_WAIT  = 3'd2,
                     S_WR_DELAY = 3'd3,
                     S_RD_REQ   = 3'd4,
                     S_RD_WAIT  = 3'd5,
                     S_DONE     = 3'd6;

    reg [2:0] state;
    reg [2:0] next_state;

    assign busy = (state != S_IDLE) || i2c_busy;

    localparam integer RAW_DELAY_CYCLES = (CLK_FREQ / 1000) * WR_DELAY_MS;
    localparam integer WR_DELAY_CYCLES  = (RAW_DELAY_CYCLES < 1) ? 1 : RAW_DELAY_CYCLES;
    localparam integer DELAY_W          = (WR_DELAY_CYCLES <= 1) ? 1 : $clog2(WR_DELAY_CYCLES + 1);
    localparam [DELAY_W-1:0] DELAY_LIMIT_CFG = WR_DELAY_CYCLES[DELAY_W-1:0];

    wire [DELAY_W-1:0] delay_cnt_unused;
    wire               delay_done;

    counter_mod_n #(
        .WIDTH(DELAY_W)
    ) u_wr_delay_cnt (
        .clk   (clk),
        .rst_n (rst_n),
        .clear (state != S_WR_DELAY),
        .enable(state == S_WR_DELAY),
        .limit (DELAY_LIMIT_CFG),
        .count (delay_cnt_unused),
        .tick  (delay_done)
    );

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= S_IDLE;
        end else begin
            state <= next_state;
        end
    end

    always @* begin
        next_state = state;
        case (state)
            S_IDLE: begin
                if (!i2c_busy) begin
                    if (wr_en_pos) begin
                        next_state = S_WR_REQ;
                    end else if (rd_en_pos) begin
                        next_state = S_RD_REQ;
                    end
                end
            end

            S_WR_REQ: begin
                next_state = S_WR_WAIT;
            end

            S_WR_WAIT: begin
                if (i2c_done) begin
                    next_state = i2c_nack ? S_DONE : S_WR_DELAY;
                end
            end

            S_WR_DELAY: begin
                if (delay_done && !i2c_busy) begin
                    next_state = S_DONE;
                end
            end

            S_RD_REQ: begin
                next_state = S_RD_WAIT;
            end

            S_RD_WAIT: begin
                if (i2c_done) begin
                    next_state = S_DONE;
                end
            end

            S_DONE: begin
                next_state = S_IDLE;
            end

            default: begin
                next_state = S_IDLE;
            end
        endcase
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            start       <= 1'b0;
            rw          <= 1'b0;
            reg_addr_en <= 1'b0;
            reg_addr    <= 16'h0000;
            wr_data     <= 8'h00;
            rd_dout     <= 8'h00;
            rd_valid    <= 1'b0;
            done        <= 1'b0;
            err_nack    <= 1'b0;
        end else begin
            start    <= 1'b0;
            rd_valid <= 1'b0;
            done     <= 1'b0;

            if ((state == S_IDLE) && !i2c_busy) begin
                if (wr_en_pos) begin
                    rw          <= 1'b0;
                    reg_addr_en <= 1'b1;
                    reg_addr    <= wr_addr;
                    wr_data     <= wr_din;
                    start       <= 1'b1;
                    err_nack    <= 1'b0;
                end else if (rd_en_pos) begin
                    rw          <= 1'b1;
                    reg_addr_en <= 1'b1;
                    reg_addr    <= rd_addr;
                    start       <= 1'b1;
                    err_nack    <= 1'b0;
                end
            end else if (next_state == S_DONE) begin
                done     <= 1'b1;
                err_nack <= (state == S_WR_DELAY) ? 1'b0 : i2c_nack;
                if (rw && !i2c_nack) begin
                    rd_dout  <= i2c_rd_data;
                    rd_valid <= 1'b1;
                end
            end
        end
    end

endmodule
