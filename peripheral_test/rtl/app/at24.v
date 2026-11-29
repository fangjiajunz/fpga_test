`timescale 1ns / 1ps

// ==============================================================================
// 模块名称 : at24
// 模块功能 : AT24 系列 EEPROM 读写自检应用 (迁移自 zynq_test 并优化)
//   1. 检测到 flag 上升沿后，递增地址与数据并写入 EEPROM
//   2. 等待内部写周期 (WR_DELAY_MS，复用 common/counter_mod_n 实现精确延时)
//   3. 随后发起随机读回读同一地址数据并比对，一致则点亮 flag_led
//   4. 移除 Vivado 专属 ILA IP，参数化 CLK_FREQ/I2C_FREQ/WR_DELAY_MS/ADDR_16BIT
// ==============================================================================

module at24 #(
    parameter integer CLK_FREQ    = 50_000_000, // 系统时钟频率 (Hz)
    parameter integer I2C_FREQ    = 100_000,    // I2C SCL 频率 (Hz)
    parameter integer WR_DELAY_MS = 10,         // EEPROM 写周期等待 (ms, AT24C64 最大 tWR=5ms)
    parameter [ 6:0]  SLAVE_ADDR  = 7'h50,      // AT24C64 7 位从机地址 (1010_A2A1A0, 默认全接地 0x50)
    parameter         ADDR_16BIT  = 1'b1        // 0: 8 位字地址 (AT24C02), 1: 16 位字地址 (AT24C64)
) (
    input  wire clk,
    input  wire rst_n,
    inout  wire scl,
    inout  wire sda,
    input  wire flag,

    output reg  flag_led
);

    localparam [15:0] INIT_ADDR = 16'h0011;
    localparam [ 7:0] INIT_DATA = 8'hA5;

    // -------------------------------------------------------------------------
    // 1. I2C 主机控制器例化
    // -------------------------------------------------------------------------
    reg         start;
    reg         rw;
    reg         reg_addr_en;
    reg  [15:0] reg_addr;
    reg  [ 7:0] wr_data;
    wire        busy;
    wire        done;
    wire        nack;
    wire [ 7:0] rd_data;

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
        .busy        (busy),
        .done        (done),
        .nack        (nack),
        .rd_data     (rd_data)
    );

    // -------------------------------------------------------------------------
    // 2. 触发信号上升沿检测
    // -------------------------------------------------------------------------
    reg flag_d;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            flag_d <= 1'b0;
        end else begin
            flag_d <= flag;
        end
    end

    wire flag_pos = flag && !flag_d;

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
                if (flag_pos && !busy) begin
                    next_state = S_WR_REQ;
                end
            end

            S_WR_REQ: begin
                next_state = S_WR_WAIT;
            end

            S_WR_WAIT: begin
                if (done) begin
                    next_state = nack ? S_IDLE : S_WR_DELAY;
                end
            end

            S_WR_DELAY: begin
                if (delay_done && !busy) begin
                    next_state = S_RD_REQ;
                end
            end

            S_RD_REQ: begin
                next_state = S_RD_WAIT;
            end

            S_RD_WAIT: begin
                if (done) begin
                    next_state = nack ? S_IDLE : S_DONE;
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
            reg_addr    <= INIT_ADDR;
            wr_data     <= INIT_DATA;
            flag_led    <= 1'b0;
        end else begin
            start <= 1'b0;

            case (next_state)
                S_WR_REQ: begin
                    flag_led    <= 1'b0;
                    rw          <= 1'b0;
                    reg_addr_en <= 1'b1;
                    reg_addr    <= reg_addr + 16'h0001;
                    wr_data     <= wr_data + 8'h01;
                    start       <= 1'b1;
                end

                S_RD_REQ: begin
                    rw          <= 1'b1;
                    reg_addr_en <= 1'b1;
                    start       <= 1'b1;
                end

                S_DONE: begin
                    flag_led <= (rd_data == wr_data);
                end

                default: begin
                end
            endcase
        end
    end

endmodule
