`timescale 1ns / 1ps

// ==============================================================================
// 模块名称 : seg_led
// 模块功能 : 6 位共阳极数码管动态扫描与 BCD 段码驱动
//   1. 纯外设显示驱动：接收外部传入的 24-bit 6 位 BCD 数据 disp_data[23:0]
//   2. 支持参数化时钟频率、单管扫描刷新率与高位前导零消隐控制
//   3. 位选 seg_sel 与段选 seg_led 同拍同步输出，消除切位鬼影
// ==============================================================================

module seg_led #(
    parameter integer CLK_FREQ           = 50_000_000, // 系统时钟频率 (Hz)
    parameter integer SCAN_HZ            = 1000,       // 单管扫描切换频率 (Hz)
    parameter         LEADING_ZERO_BLANK = 1'b1        // 1: 高位前导零熄灭, 0: 全部位显示
) (
    input  wire        clk,       // 时钟信号
    input  wire        rst_n,     // 异步复位信号（低电平有效）
    input  wire [23:0] disp_data, // 6 位 BCD 显示数据 (disp_data[23:20] 为最高位)
    input  wire [ 5:0] dp_en,     // 小数点使能 (高有效，dp_en[5] 对应最高位，dp_en[0] 对应最低位)

    output reg  [ 5:0] seg_sel,   // 数码管位选 (低电平有效)
    output reg  [ 7:0] seg_led    // 数码管段选 (低电平有效)
);

    localparam integer RAW_SCAN_CYCLES = (SCAN_HZ <= 0) ? 1 : (CLK_FREQ / SCAN_HZ);
    localparam integer SCAN_CYCLES     = (RAW_SCAN_CYCLES < 1) ? 1 : RAW_SCAN_CYCLES;
    localparam integer SCAN_W          = (SCAN_CYCLES <= 1) ? 1 : $clog2(SCAN_CYCLES + 1);
    localparam [SCAN_W-1:0] SCAN_LIMIT_CFG = SCAN_CYCLES[SCAN_W-1:0];

    wire [SCAN_W-1:0] scan_cnt_unused;
    wire              scan_tick;

    counter_mod_n #(
        .WIDTH(SCAN_W)
    ) u_scan_cnt (
        .clk   (clk),
        .rst_n (rst_n),
        .clear (1'b0),
        .enable(1'b1),
        .limit (SCAN_LIMIT_CFG),
        .count (scan_cnt_unused),
        .tick  (scan_tick)
    );

    reg [2:0] scan_idx;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            scan_idx <= 3'd0;
        end else if (scan_tick) begin
            scan_idx <= (scan_idx == 3'd5) ? 3'd0 : (scan_idx + 3'd1);
        end
    end

    wire [3:0] display_dig [5:0];

    // 个位常显，高位按 LEADING_ZERO_BLANK 配置消隐 (4'hF 表示熄灭)
    assign display_dig[0] = disp_data[3:0];
    assign display_dig[1] = (LEADING_ZERO_BLANK && (disp_data[23:4]  == 20'd0)) ? 4'hF : disp_data[7:4];
    assign display_dig[2] = (LEADING_ZERO_BLANK && (disp_data[23:8]  == 16'd0)) ? 4'hF : disp_data[11:8];
    assign display_dig[3] = (LEADING_ZERO_BLANK && (disp_data[23:12] == 12'd0)) ? 4'hF : disp_data[15:12];
    assign display_dig[4] = (LEADING_ZERO_BLANK && (disp_data[23:16] == 8'd0))  ? 4'hF : disp_data[19:16];
    assign display_dig[5] = (LEADING_ZERO_BLANK && (disp_data[23:20] == 4'd0))  ? 4'hF : disp_data[23:20];

    wire [3:0] current_num = display_dig[scan_idx];
    reg  [7:0] seg_led_next;

    always @(*) begin
        case (current_num)
            4'h0: seg_led_next = 8'b1100_0000;
            4'h1: seg_led_next = 8'b1111_1001;
            4'h2: seg_led_next = 8'b1010_0100;
            4'h3: seg_led_next = 8'b1011_0000;
            4'h4: seg_led_next = 8'b1001_1001;
            4'h5: seg_led_next = 8'b1001_0010;
            4'h6: seg_led_next = 8'b1000_0010;
            4'h7: seg_led_next = 8'b1111_1000;
            4'h8: seg_led_next = 8'b1000_0000;
            4'h9: seg_led_next = 8'b1001_0000;
            default: seg_led_next = 8'b1111_1111;  // 包含 4'hF (熄灭)
        endcase
    end

    wire       current_dp  = dp_en[scan_idx] && (current_num != 4'hF);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            seg_sel <= 6'b11_1111;  // 复位时不选通任何位数码管
            seg_led <= 8'b1111_1111;  // 复位时全灭
        end else begin
            seg_sel <= ~(6'b00_0001 << scan_idx);
            seg_led <= {~current_dp, seg_led_next[6:0]};
        end
    end

endmodule
