`timescale 1ns / 1ps

// ==============================================================================
// 模块名称 : app_time
// 模块功能 : PCF8563 实时时钟 (RTC) 读取与 6 位数码管时间/日期显示应用模块
//   1. 由 PCF8563 驱动屏蔽底层 I2C 与寄存器细节，每 POLL_MS 自动输出 BCD 时间与日期
//   2. 默认显示时分秒 (HH.MM.SS)，按下 key[0] 切换显示年月日 (YY.MM.DD)，带小数点分隔
//   3. led[0]: I2C NACK, led[1]: VL 标志, led[2]: 显示模式(0=时间,1=日期), led[3]: 心跳
// ==============================================================================

module app_time #(
    parameter integer       CLK_FREQ    = 50_000_000, // 系统时钟频率 (Hz)
    parameter integer       I2C_FREQ    = 100_000,    // I2C SCL 频率 (Hz)
    parameter         [6:0] SLAVE_ADDR  = 7'h51,      // PCF8563 7 位从机地址
    parameter integer       PWR_WAIT_MS = 200,        // 上电等待时间 (ms)
    parameter integer       POLL_MS     = 200         // 周期读取时间/日期间隔 (ms)
) (
    input  wire       sys_clk,    // 50MHz 板载系统时钟
    input  wire       sys_rst_n,  // 全局异步复位 (低电平有效)
    input  wire [3:0] key,        // 按键输入 (key[0] 切换显示时间/日期)
    output wire [3:0] led,        // 板载 LED 状态指示
    inout  wire       iic_scl,    // I2C 时钟线
    inout  wire       iic_sda,    // I2C 数据线
    output wire [5:0] seg_sel,    // 6 位数码管位选 (低电平有效)
    output wire [7:0] seg_led     // 数码管段选 (低电平有效)
);

    wire       rst_n;
    wire       key0_edge;
    wire [7:0] sec;
    wire [7:0] min;
    wire [7:0] hour;
    wire [7:0] day;
    wire [7:0] month;
    wire [7:0] year;
    wire       vl_flag;
    wire       time_valid;
    wire       err_nack;
    reg        disp_mode;     // 0: 显示 HH.MM.SS, 1: 显示 YY.MM.DD
    reg        alive_toggle;

    // 6 位数码管左到右对应 [23:20]~[3:0]：在十位/个位后的第 4 位与第 2 位点亮小数点
    wire [23:0] disp_data = disp_mode ? {year, month, day} : {hour, min, sec};
    wire [ 5:0] dp_en     = 6'b01_0100;
    assign led = {alive_toggle, disp_mode, vl_flag, err_nack};

    always @(posedge sys_clk or negedge rst_n) begin
        if (!rst_n) begin
            disp_mode    <= 1'b0;
            alive_toggle <= 1'b0;
        end else begin
            if (key0_edge) begin
                disp_mode <= ~disp_mode;
            end
            if (time_valid) begin
                alive_toggle <= ~alive_toggle;
            end
        end
    end

    rst_sync u_rst_sync (
        .clk        (sys_clk),
        .async_rst_n(sys_rst_n),
        .ext_en     (1'b1),
        .sync_rst_n (rst_n)
    );

    ax_debounce #(
        .CLK_FREQ    (CLK_FREQ),
        .DEBOUNCE_MS (20),
        .ACTIVE_LEVEL(1'b0)
    ) u_key0_debounce (
        .sys_clk  (sys_clk),
        .sys_rst_n(rst_n),
        .btn_in   (key[0]),
        .btn_out  (),
        .btn_edge (key0_edge)
    );

    PCF8563 #(
        .CLK_FREQ   (CLK_FREQ),
        .I2C_FREQ   (I2C_FREQ),
        .SLAVE_ADDR (SLAVE_ADDR),
        .PWR_WAIT_MS(PWR_WAIT_MS),
        .POLL_MS    (POLL_MS)
    ) u_PCF8563 (
        .clk       (sys_clk),
        .rst_n     (rst_n),
        .scl       (iic_scl),
        .sda       (iic_sda),
        .set_en    (1'b0),
        .set_sec   (7'd0),
        .set_min   (7'd0),
        .set_hour  (6'd0),
        .set_day   (6'h01),
        .set_week  (3'd0),
        .set_month (5'h01),
        .set_year  (8'h26),
        .sec       (sec),
        .min       (min),
        .hour      (hour),
        .day       (day),
        .weekday   (),
        .month     (month),
        .year      (year),
        .vl_flag   (vl_flag),
        .time_valid(time_valid),
        .busy      (),
        .set_done  (),
        .err_nack  (err_nack)
    );

    seg_led #(
        .CLK_FREQ          (CLK_FREQ),
        .SCAN_HZ           (1000),
        .LEADING_ZERO_BLANK(1'b0)
    ) u_seg_led (
        .clk      (sys_clk),
        .rst_n    (rst_n),
        .disp_data(disp_data),
        .dp_en    (dp_en),
        .seg_sel  (seg_sel),
        .seg_led  (seg_led)
    );

endmodule
