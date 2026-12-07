`timescale 1ns / 1ps

// ==============================================================================
// 模块名称 : ad_app
// 模块功能 : PCF8591 I2C 数据采集与 6 位数码管显示应用模块
//   1. 定时 (默认 100ms) 或按键 key[0] 切换通道 (AIN0~AIN3) 时触发 PCF8591 ADC 采集
//   2. PCF8591 驱动内部已屏蔽控制字编码与双读丢旧值规则，本模块仅做业务调度与显示
//   3. 将 8 位无符号采样值 (0~255) 转为 3 位 BCD 码后驱动 seg_led 数码管显示
//   4. led[1:0] 指示当前通道，led[2] 指示 I2C NACK 异常，led[3] 每次成功采样翻转
// ==============================================================================

module ad_app #(
    parameter integer       CLK_FREQ   = 50_000_000, // 系统时钟频率 (Hz)
    parameter integer       I2C_FREQ   = 100_000,    // I2C SCL 频率 (Hz)
    parameter integer       SAMPLE_MS  = 100,        // ADC 定时采样周期 (ms)
    parameter         [6:0] SLAVE_ADDR = 7'h48       // PCF8591 7 位从机地址 (1001_A2A1A0)
) (
    input  wire       sys_clk,    // 50MHz 板载系统时钟
    input  wire       sys_rst_n,  // 全局异步复位 (低电平有效)
    input  wire [3:0] key,        // 按键输入 (key[0] 切换通道 AIN0~AIN3)
    output wire [3:0] led,        // 板载 LED 状态指示
    inout  wire       iic_scl,    // I2C 时钟线 (EEPROM 总线 PIN_D8)
    inout  wire       iic_sda,    // I2C 数据线 (EEPROM 总线 PIN_C8)
    output wire [5:0] seg_sel,    // 6 位数码管位选 (低电平有效)
    output wire [7:0] seg_led     // 数码管段选 (低电平有效)
);

    // ================= 1. 参数与信号前置声明 =================
    localparam integer RAW_SAMPLE_CYCLES = (SAMPLE_MS <= 0) ? 1 : ((CLK_FREQ / 1000) * SAMPLE_MS);
    localparam integer SAMPLE_CYCLES     = (RAW_SAMPLE_CYCLES < 1) ? 1 : RAW_SAMPLE_CYCLES;

    wire        rst_n;
    wire        key0_edge;
    wire        sample_tick;

    // 通道与业务控制信号
    reg  [ 1:0] adc_ch;
    reg         sample_pending;
    reg         pcf_sample_en;
    reg  [ 7:0] adc_data;
    reg         err_flag;
    reg         alive_toggle;

    // PCF8591 驱动接口信号
    wire [ 7:0] pcf_adc_data;
    wire        pcf_adc_valid;
    wire        pcf_busy;
    wire        pcf_done;
    wire        pcf_err_nack;

    // BCD 转换与数码管显示信号
    wire [11:0] adc_bcd;
    wire [23:0] disp_data;

    // 8 位二进制 (0~255) 转 3 位 BCD 码 (Double Dabble 算法)
    function [11:0] bin8_to_bcd;
        input [7:0] bin;
        integer        i;
        reg     [19:0] shift_reg;
        begin
            shift_reg = {12'd0, bin};
            for (i = 0; i < 8; i = i + 1) begin
                if (shift_reg[11:8] >= 4'd5) shift_reg[11:8] = shift_reg[11:8] + 4'd3;
                if (shift_reg[15:12] >= 4'd5) shift_reg[15:12] = shift_reg[15:12] + 4'd3;
                if (shift_reg[19:16] >= 4'd5) shift_reg[19:16] = shift_reg[19:16] + 4'd3;
                shift_reg = shift_reg << 1;
            end
            bin8_to_bcd = shift_reg[19:8];
        end
    endfunction

    assign adc_bcd   = bin8_to_bcd(adc_data);
    assign disp_data = {12'd0, adc_bcd};
    assign led       = {alive_toggle, err_flag, adc_ch};

    // ================= 2. 通道切换、采样调度与状态更新 =================
    always @(posedge sys_clk or negedge rst_n) begin
        if (!rst_n) begin
            adc_ch         <= 2'd0;
            sample_pending <= 1'b1;
            pcf_sample_en  <= 1'b0;
            adc_data       <= 8'h00;
            err_flag       <= 1'b0;
            alive_toggle   <= 1'b0;
        end else begin
            pcf_sample_en <= 1'b0;

            if (key0_edge) begin
                adc_ch <= adc_ch + 2'd1;
            end

            if (sample_tick || key0_edge) begin
                sample_pending <= 1'b1;
            end else if (sample_pending && (!pcf_busy)) begin
                pcf_sample_en  <= 1'b1;
                sample_pending <= 1'b0;
            end

            if (pcf_done) begin
                err_flag <= pcf_err_nack;
            end

            if (pcf_adc_valid) begin
                adc_data     <= pcf_adc_data;
                alive_toggle <= ~alive_toggle;
            end
        end
    end

    // ================= 3. 子模块例化 =================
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

    tick_gen #(
        .MAX_COUNT(SAMPLE_CYCLES - 1)
    ) u_sample_tick (
        .clk  (sys_clk),
        .rst_n(rst_n),
        .tick (sample_tick)
    );

    PCF8591 #(
        .CLK_FREQ  (CLK_FREQ),
        .I2C_FREQ  (I2C_FREQ),
        .SLAVE_ADDR(SLAVE_ADDR)
    ) u_pcf8591 (
        .clk       (sys_clk),
        .rst_n     (rst_n),
        .scl       (iic_scl),
        .sda       (iic_sda),
        .sample_en (pcf_sample_en),
        .adc_ch    (adc_ch),
        .adc_data  (pcf_adc_data),
        .adc_valid (pcf_adc_valid),
        .dac_en    (1'b0),
        .dac_out_en(1'b0),
        .dac_data  (8'h00),
        .busy      (pcf_busy),
        .done      (pcf_done),
        .err_nack  (pcf_err_nack)
    );

    seg_led #(
        .CLK_FREQ          (CLK_FREQ),
        .SCAN_HZ           (1000),
        .LEADING_ZERO_BLANK(1'b1)
    ) u_seg_led (
        .clk      (sys_clk),
        .rst_n    (rst_n),
        .disp_data(disp_data),
        .dp_en    (6'b00_0000),
        .seg_sel  (seg_sel),
        .seg_led  (seg_led)
    );

endmodule
