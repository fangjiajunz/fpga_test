`timescale 1ns / 1ps

// ==============================================================================
// 模块名称 : ax_debounce
// 模块功能 : 可配极性连续稳定计数消抖模块 (融合 debounce_v1 思想与 counter_mod_n)
//   1. 外部机械按键输入经两级同步寄存器打拍消除亚稳态 (标注 ASYNC_REG 属性)
//   2. 当同步输入与当前已确认输出 btn_out 不同时启动连续稳定计时；
//      期间若发生抖动回跳则立刻清零重计，仅当连续保持 DEBOUNCE_MS 时长后更新状态
//   3. 支持配置有效电平 ACTIVE_LEVEL (0: 低电平按下有效, 1: 高电平按下有效)
//   4. 输出稳定电平 btn_out 及按下瞬间的单时钟周期脉冲 btn_edge
// ==============================================================================

module ax_debounce #(
    parameter integer CLK_FREQ     = 50_000_000, // 系统工作时钟频率 (Hz)
    parameter integer DEBOUNCE_MS  = 20,         // 消抖稳定时间 (ms)
    parameter         ACTIVE_LEVEL = 1'b0        // 按键有效电平 (0: 低有效, 1: 高有效)
) (
    input  wire sys_clk,
    input  wire sys_rst_n,
    input  wire btn_in,                          // 外部机械按键输入

    output reg  btn_out,                         // 消抖后的稳定物理电平
    output reg  btn_edge                         // 按键按下的单拍高电平脉冲
);

    localparam integer RAW_CYCLES    = (CLK_FREQ / 1000) * DEBOUNCE_MS;
    localparam integer STABLE_CYCLES = (RAW_CYCLES < 1) ? 1 : RAW_CYCLES;
    localparam integer CNT_WIDTH     = (STABLE_CYCLES <= 1) ? 1 : $clog2(STABLE_CYCLES + 1);
    localparam [CNT_WIDTH-1:0] LIMIT_CFG  = STABLE_CYCLES[CNT_WIDTH-1:0];
    localparam                 IDLE_LEVEL = ~ACTIVE_LEVEL;

    // 1. 两级同步器消除跨时钟域亚稳态 (Quartus 异步同步器识别属性)
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *) reg btn_sync_d0;
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *) reg btn_sync_d1;

    always @(posedge sys_clk or negedge sys_rst_n) begin
        if (!sys_rst_n) begin
            btn_sync_d0 <= IDLE_LEVEL;
            btn_sync_d1 <= IDLE_LEVEL;
        end else begin
            btn_sync_d0 <= btn_in;
            btn_sync_d1 <= btn_sync_d0;
        end
    end

    // 2. 差异检测与连续稳定计时器 (输入一旦回弹即清零重计)
    wire                 input_differs = (btn_sync_d1 != btn_out);
    wire [CNT_WIDTH-1:0] count_unused;
    wire                 stable_tick;

    counter_mod_n #(
        .WIDTH(CNT_WIDTH)
    ) u_stable_cnt (
        .clk   (sys_clk),
        .rst_n (sys_rst_n),
        .clear (!input_differs),
        .enable(input_differs),
        .limit (LIMIT_CFG),
        .count (count_unused),
        .tick  (stable_tick)
    );

    // 3. 稳定状态确认与单拍触发脉冲输出
    always @(posedge sys_clk or negedge sys_rst_n) begin
        if (!sys_rst_n) begin
            btn_out  <= IDLE_LEVEL;
            btn_edge <= 1'b0;
        end else begin
            btn_edge <= 1'b0;

            if (input_differs && stable_tick) begin
                btn_out  <= btn_sync_d1;
                btn_edge <= (btn_sync_d1 == ACTIVE_LEVEL);
            end
        end
    end

endmodule
