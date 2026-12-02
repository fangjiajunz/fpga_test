`timescale 1ns / 1ps

// ==============================================================================
// 模块名称 : i2c_master
// 模块功能 : 单主机开漏 I2C 控制器 (迁移自 zynq_test/i2cMaster 并优化)
//   1. 支持标准模式 (100kHz) 与快速模式 (400kHz)，SCL/SDA 由外部电阻上拉
//   2. 支持 8 位或 16 位寄存器/字地址 (reg_addr_en + reg_addr_len)，兼容 AT24C02/C64 等器件
//   3. 支持从机时钟延展 (Clock Stretching)，释放 SCL 后等待真实高电平反馈
//   4. 适配 Quartus 异步同步器属性与自适应位宽，消除 32 位截取告警
// ==============================================================================

module i2c_master #(
    parameter integer CLK_FREQ = 50_000_000, // 系统时钟频率 (Hz)
    parameter integer I2C_FREQ = 100_000     // SCL 目标频率 (Hz)
) (
    input  wire        clk,
    input  wire        rst_n,
    inout  wire        scl,
    inout  wire        sda,

    input  wire        start,        // busy 为低时拉高一个 clk，锁存本次请求
    input  wire [ 6:0] slave_addr,   // 7 位从机地址，不含读写位
    input  wire        rw,           // 0: 写, 1: 读
    input  wire        reg_addr_en,  // 置 1 时先写入寄存器/字地址
    input  wire        reg_addr_len, // 0: 8 位地址 (reg_addr[7:0]), 1: 16 位地址 (高字节在前)
    input  wire [15:0] reg_addr,
    input  wire [ 7:0] wr_data,

    output reg         busy,
    output reg         done,         // STOP 完成后拉高一个 clk
    output reg         nack,         // 从机未应答，保持到下一次请求
    output reg  [ 7:0] rd_data       // 最近一次成功读取的数据
);

    // -------------------------------------------------------------------------
    // 1. 时序参数计算与自适应位宽推导
    // -------------------------------------------------------------------------
    // 向上取整，保证分频后的 SCL 不超过目标频率。
    localparam integer HALF_CYCLES   = (CLK_FREQ - 1) / (2 * I2C_FREQ) + 1;
    localparam integer HALF_LAST     = (HALF_CYCLES > 1) ? (HALF_CYCLES - 1) : 1;
    localparam integer PERIOD_LAST   = 2 * HALF_CYCLES - 1;
    // SCL 拉低后保持 SDA 至少约 500ns 再切换下一位；高速或低主频时钳位避免超过半周期
    localparam integer RAW_HOLD_LAST = (CLK_FREQ - 1) / 2_000_000;
    localparam integer HOLD_LAST     = (RAW_HOLD_LAST >= HALF_LAST) ? (HALF_LAST / 2) : RAW_HOLD_LAST;
    localparam integer PHASE_WIDTH   = $clog2(2 * HALF_CYCLES + 1);

    localparam [PHASE_WIDTH-1:0] PHASE_ZERO    = {PHASE_WIDTH{1'b0}};
    localparam [PHASE_WIDTH-1:0] PHASE_ONE     = {{(PHASE_WIDTH-1){1'b0}}, 1'b1};
    localparam [PHASE_WIDTH-1:0] HALF_LAST_U   = HALF_LAST[PHASE_WIDTH-1:0];
    localparam [PHASE_WIDTH-1:0] PERIOD_LAST_U = PERIOD_LAST[PHASE_WIDTH-1:0];
    localparam [PHASE_WIDTH-1:0] HOLD_LAST_U   = HOLD_LAST[PHASE_WIDTH-1:0];

    // -------------------------------------------------------------------------
    // 2. 状态定义与内部寄存器
    // -------------------------------------------------------------------------
    localparam [3:0] S_IDLE         = 4'd0,
                     S_BUS_FREE     = 4'd1,
                     S_START        = 4'd2,
                     S_ADDR         = 4'd3,
                     S_REG_ADDR     = 4'd4,
                     S_RESTART      = 4'd5,
                     S_RESTART_HOLD = 4'd6,
                     S_READ_ADDR    = 4'd7,
                     S_WRITE        = 4'd8,
                     S_READ         = 4'd9,
                     S_STOP         = 4'd10,
                     S_STOP_WAIT    = 4'd11;

    reg [            3:0] state;
    reg [            3:0] next_state;
    reg [PHASE_WIDTH-1:0] phase_count;
    reg [            3:0] bit_count;
    reg [            6:0] slave_addr_q;
    reg                   rw_q;
    reg                   reg_addr_en_q;
    reg                   reg_addr_len_q;
    reg                   reg_addr_hi_done;
    reg [           15:0] reg_addr_q;
    reg [            7:0] wr_data_q;
    reg [            7:0] rx_shift;
    reg                   scl_low;
    reg                   sda_low;

    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *) reg [1:0] scl_sync;
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *) reg [1:0] sda_sync;

    // 开漏输出：仅主动拉低，释放时呈现高阻由外部电阻上拉
    assign scl = scl_low ? 1'b0 : 1'bz;
    assign sda = sda_low ? 1'b0 : 1'bz;

    wire bus_high     = scl_sync[1] && sda_sync[1];
    wire start_hold   = (state == S_START) || (state == S_RESTART_HOLD);
    wire sending_byte = (state == S_ADDR) || (state == S_REG_ADDR) || (state == S_READ_ADDR) || (state == S_WRITE);
    wire byte_active  = sending_byte || (state == S_READ);
    wire scl_active   = byte_active || (state == S_RESTART) || (state == S_STOP);
    wire timer_active = scl_active || start_hold || (state == S_BUS_FREE);

    // 释放 SCL 后等待实际高电平，允许从机通过拉低 SCL 进行时钟延展
    wire scl_released = scl_active && (phase_count > HALF_LAST_U);
    wire timer_ready  = (state == S_BUS_FREE) ? bus_high :
                        (!scl_released || ((state == S_RESTART) ? bus_high : scl_sync[1]));
    wire half_done    = timer_ready && (phase_count == HALF_LAST_U);
    wire period_done  = timer_ready && (phase_count == PERIOD_LAST_U);
    wire ack_bit      = (bit_count == 4'd8);
    wire byte_done    = period_done && ack_bit;

    wire [7:0] reg_addr_byte = (reg_addr_len_q && !reg_addr_hi_done) ? reg_addr_q[15:8] : reg_addr_q[7:0];
    wire [7:0] tx_data       = (state == S_REG_ADDR) ? reg_addr_byte :
                               (state == S_WRITE)    ? wr_data_q :
                               {slave_addr_q, (state == S_READ_ADDR) || (rw_q && !reg_addr_en_q)};

    // -------------------------------------------------------------------------
    // 3. 第一段：状态寄存器
    // -------------------------------------------------------------------------
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= S_IDLE;
        end else begin
            state <= next_state;
        end
    end

    // -------------------------------------------------------------------------
    // 4. 第二段：次态组合逻辑
    // -------------------------------------------------------------------------
    always @* begin
        next_state = state;
        case (state)
            S_IDLE: begin
                if (start) begin
                    next_state = S_BUS_FREE;
                end
            end

            S_BUS_FREE: begin
                if (half_done) begin
                    next_state = S_START;
                end
            end

            S_START: begin
                if (half_done) begin
                    next_state = S_ADDR;
                end
            end

            S_ADDR: begin
                if (byte_done) begin
                    if (sda_sync[1]) begin
                        next_state = S_STOP;
                    end else if (reg_addr_en_q) begin
                        next_state = S_REG_ADDR;
                    end else begin
                        next_state = rw_q ? S_READ : S_WRITE;
                    end
                end
            end

            S_REG_ADDR: begin
                if (byte_done) begin
                    if (sda_sync[1]) begin
                        next_state = S_STOP;
                    end else if (reg_addr_len_q && !reg_addr_hi_done) begin
                        next_state = S_REG_ADDR;
                    end else begin
                        next_state = rw_q ? S_RESTART : S_WRITE;
                    end
                end
            end

            S_RESTART: begin
                if (period_done) begin
                    next_state = S_RESTART_HOLD;
                end
            end

            S_RESTART_HOLD: begin
                if (half_done) begin
                    next_state = S_READ_ADDR;
                end
            end

            S_READ_ADDR: begin
                if (byte_done) begin
                    next_state = sda_sync[1] ? S_STOP : S_READ;
                end
            end

            S_WRITE, S_READ: begin
                if (byte_done) begin
                    next_state = S_STOP;
                end
            end

            S_STOP: begin
                if (period_done) begin
                    next_state = S_STOP_WAIT;
                end
            end

            S_STOP_WAIT: begin
                if (bus_high) begin
                    next_state = S_IDLE;
                end
            end

            default: begin
                next_state = S_IDLE;
            end
        endcase
    end

    // -------------------------------------------------------------------------
    // 5. 第三段：请求锁存、时序计数器、收发移位与开漏驱动
    // -------------------------------------------------------------------------
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            scl_sync         <= 2'b00;
            sda_sync         <= 2'b00;
            phase_count      <= PHASE_ZERO;
            bit_count        <= 4'd0;
            slave_addr_q     <= 7'd0;
            rw_q             <= 1'b0;
            reg_addr_en_q    <= 1'b0;
            reg_addr_len_q   <= 1'b0;
            reg_addr_hi_done <= 1'b0;
            reg_addr_q       <= 16'd0;
            wr_data_q        <= 8'd0;
            rx_shift         <= 8'd0;
            scl_low          <= 1'b0;
            sda_low          <= 1'b0;
            busy             <= 1'b0;
            done             <= 1'b0;
            nack             <= 1'b0;
            rd_data          <= 8'd0;
        end else begin
            scl_sync <= {scl_sync[0], scl};
            sda_sync <= {sda_sync[0], sda};
            busy     <= (next_state != S_IDLE);
            done     <= (state == S_STOP_WAIT) && bus_high;

            if ((state == S_IDLE) && start) begin
                slave_addr_q     <= slave_addr;
                rw_q             <= rw;
                reg_addr_en_q    <= reg_addr_en;
                reg_addr_len_q   <= reg_addr_len;
                reg_addr_hi_done <= 1'b0;
                reg_addr_q       <= reg_addr;
                wr_data_q        <= wr_data;
                nack             <= 1'b0;
            end else if ((state == S_REG_ADDR) && byte_done && !sda_sync[1] && reg_addr_len_q && !reg_addr_hi_done) begin
                reg_addr_hi_done <= 1'b1;
            end

            if (!timer_active || (state != next_state) || period_done || ((state == S_BUS_FREE) && !timer_ready)) begin
                phase_count <= PHASE_ZERO;
            end else if (timer_ready) begin
                phase_count <= phase_count + PHASE_ONE;
            end

            if (byte_active && period_done) begin
                bit_count <= ack_bit ? 4'd0 : (bit_count + 4'd1);
                if (sending_byte && ack_bit) begin
                    nack <= sda_sync[1];
                end
                if ((state == S_READ) && !ack_bit) begin
                    rx_shift <= {rx_shift[6:0], sda_sync[1]};
                end
            end

            if ((state == S_STOP_WAIT) && bus_high && rw_q && !nack) begin
                rd_data <= rx_shift;
            end

            if ((start_hold && half_done) || (byte_active && period_done)) begin
                scl_low <= 1'b1;
            end else if (scl_active && half_done) begin
                scl_low <= 1'b0;
            end

            if ((state != next_state) && ((next_state == S_START) || (next_state == S_RESTART_HOLD))) begin
                sda_low <= 1'b1;
            end else if ((state == S_STOP) && period_done) begin
                sda_low <= 1'b0;
            end else if (scl_active && (phase_count == HOLD_LAST_U)) begin
                // 发送完 8 位后在 ack_bit 释放 SDA 供从机应答；读完一字节在 ack_bit 释放 SDA 输出主机 NACK
                sda_low <= (state == S_STOP) || (sending_byte && !ack_bit && !tx_data[3'd7 - bit_count[2:0]]);
            end
        end
    end

endmodule
