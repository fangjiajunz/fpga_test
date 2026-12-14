`timescale 1ns / 1ps

// ==============================================================================
// 模块名称 : lcd_driver
// 模块功能 : RGB565 TFT-LCD 时序驱动（单时钟域参数化设计）
//   1. 默认参数适配 4.3 寸 800x480 屏（ATK-4384），50MHz 系统时钟下 2 分频为 25MHz
//   2. 全模块及用户像素接口均运行在 clk 单时钟域，无门控时钟与跨时钟域问题
//   3. 物理引脚 lcd_clk 在像素周期起始上升沿随数据同步发射，半周期后下降沿供屏稳定锁存
//   4. 用户接口时序契约（全部 0-based 坐标）：
//      - frame_start : 每帧起始拉高 1 个 clk 周期（位于场消隐期）
//      - pixel_req   : 拉高 1 个 clk 周期，同拍输出有效坐标 pixel_x/pixel_y
//      - pixel_data  : 用户须在 pixel_req 后的下一拍 clk 提供对应 RGB565 数据
// ==============================================================================

module lcd_driver #(
    parameter integer        CLK_DIV = 2,        // 像素时钟分频比（须 >= 2 且为偶数，50MHz/2 = 25MHz）
    parameter         [10:0] H_SYNC  = 11'd128,  // 行同步脉宽
    parameter         [10:0] H_BACK  = 11'd88,   // 行显示后沿
    parameter         [10:0] H_DISP  = 11'd800,  // 行有效像素宽度
    parameter         [10:0] H_FRONT = 11'd40,   // 行显示前沿
    parameter         [10:0] V_SYNC  = 11'd2,    // 场同步脉宽
    parameter         [10:0] V_BACK  = 11'd33,   // 场显示后沿
    parameter         [10:0] V_DISP  = 11'd480,  // 场有效显示高度
    parameter         [10:0] V_FRONT = 11'd10,   // 场显示前沿
    parameter                DE_MODE = 1'b1      // 1: DE 模式（HS/VS 恒高）; 0: HV 同步模式（低有效）
) (
    // 系统控制接口
    input wire clk,    // 系统时钟（默认 50MHz）
    input wire rst_n,  // 异步复位，低有效
    input wire bl_en,  // 背光使能（1: 开启, 0: 关闭；可接 PWM）

    // 用户像素接口（同步于 clk 时钟域）
    output reg         frame_start,  // 帧起始脉冲（1 个 clk 周期，位于消隐期）
    output reg         pixel_req,    // 像素请求脉冲（1 个 clk 周期，与 pixel_x/y 同拍对齐）
    output reg  [10:0] pixel_x,      // 列坐标（0 ~ H_DISP-1，非请求期为 0）
    output reg  [10:0] pixel_y,      // 行坐标（0 ~ V_DISP-1，非请求期为 0）
    input  wire [15:0] pixel_data,   // RGB565 像素数据（pixel_req 后的下一拍有效）

    // LCD 物理接口（直连开发板引脚）
    output wire        lcd_bl,   // 背光控制
    output reg         lcd_clk,  // 像素时钟输出（clk / CLK_DIV）
    output wire        lcd_rst,  // LCD 硬件复位（低有效）
    output reg         lcd_de,   // 数据使能（高有效）
    output reg         lcd_hs,   // 行同步
    output reg         lcd_vs,   // 场同步
    output reg  [15:0] lcd_rgb   // RGB565 数据输出
);

    // =========================================================================
    // 内部时序派生常量
    // =========================================================================
    localparam integer             EFF_DIV    = (CLK_DIV < 2) ? 2 : CLK_DIV;
    localparam integer             DIV_W      = (EFF_DIV <= 2) ? 1 : $clog2(EFF_DIV);
    localparam integer             DIV_LAST_I = EFF_DIV - 1;
    localparam integer             DIV_HALF_I = (EFF_DIV / 2) - 1;
    localparam integer             REQ_PRE_I  = (EFF_DIV > 2) ? (EFF_DIV - 3) : 0;

    localparam         [DIV_W-1:0] DIV_LAST   = DIV_LAST_I                           [DIV_W-1:0];
    localparam         [DIV_W-1:0] DIV_HALF   = DIV_HALF_I                           [DIV_W-1:0];
    localparam         [DIV_W-1:0] REQ_PRE    = REQ_PRE_I                            [DIV_W-1:0];
    localparam         [DIV_W-1:0] DIV_ONE    = 1;

    localparam         [     10:0] H_START    = H_SYNC + H_BACK;
    localparam         [     10:0] H_END      = H_START + H_DISP;
    localparam         [     10:0] H_TOTAL    = H_END + H_FRONT;

    localparam         [     10:0] V_START    = V_SYNC + V_BACK;
    localparam         [     10:0] V_END      = V_START + V_DISP;
    localparam         [     10:0] V_TOTAL    = V_END + V_FRONT;

    // =========================================================================
    // 像素节拍分频计数器与行/场扫描计数器
    //   说明：
    //   1. (h_cnt, v_cnt) 表示当前像素周期在 tick_pix 沿即将发射到 LCD 引脚的坐标
    //   2. div_cnt == DIV_HALF 沿：lcd_clk 产生下降沿，屏幕在数据稳态中央锁存上一像素
    //   3. div_cnt == DIV_LAST 沿：lcd_clk 产生上升沿，同步发射当前像素并推进坐标
    //   4. 提前 2 拍（req_fire）寄存拉高 pixel_req，用户在下一拍（div_cnt == DIV_LAST）
    //      提供 pixel_data，并在 tick_pix 沿被 lcd_rgb 同步锁存发射
    // =========================================================================
    reg  [DIV_W-1:0] div_cnt;
    reg  [     10:0] h_cnt;
    reg  [     10:0] v_cnt;
    reg              first_frame_sent;

    wire             tick_pix = (div_cnt == DIV_LAST);
    wire             tick_half = (div_cnt == DIV_HALF);

    wire             h_last = (h_cnt >= H_TOTAL - 11'd1);
    wire             v_last = (v_cnt >= V_TOTAL - 11'd1);

    wire [     10:0] h_next = h_last ? 11'd0 : (h_cnt + 11'd1);
    wire [     10:0] v_next = h_last ? (v_last ? 11'd0 : (v_cnt + 11'd1)) : v_cnt;

    wire             disp_active = (h_cnt >= H_START) && (h_cnt < H_END) && (v_cnt >= V_START) && (v_cnt < V_END);

    wire             req_fire = (EFF_DIV == 2) ? tick_pix : (div_cnt == REQ_PRE);
    wire [     10:0] req_h = (EFF_DIV == 2) ? h_next : h_cnt;
    wire [     10:0] req_v = (EFF_DIV == 2) ? v_next : v_cnt;

    wire             req_active = (req_h >= H_START) && (req_h < H_END) && (req_v >= V_START) && (req_v < V_END);

    // 复位期间关闭背光，避免上电花屏；释放后由外部 bl_en 控制
    assign lcd_bl  = rst_n ? bl_en : 1'b0;
    assign lcd_rst = rst_n;

    // 像素周期分频计数与物理时钟输出
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            div_cnt <= {DIV_W{1'b0}};
            lcd_clk <= 1'b0;
        end else if (tick_pix) begin
            div_cnt <= {DIV_W{1'b0}};
            lcd_clk <= 1'b1;
        end else begin
            div_cnt <= div_cnt + DIV_ONE;
            if (tick_half) begin
                lcd_clk <= 1'b0;
            end
        end
    end

    // 行/场扫描计数器（每像素周期推进一次）
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            h_cnt <= 11'd0;
            v_cnt <= 11'd0;
        end else if (tick_pix) begin
            h_cnt <= h_next;
            v_cnt <= v_next;
        end
    end

    // 帧起始脉冲（每帧一次，持续 1 个 clk 周期，位于消隐期起始）
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            first_frame_sent <= 1'b0;
            frame_start      <= 1'b0;
        end else if (!first_frame_sent) begin
            first_frame_sent <= 1'b1;
            frame_start      <= 1'b1;
        end else if (tick_pix && h_last && v_last) begin
            frame_start <= 1'b1;
        end else begin
            frame_start <= 1'b0;
        end
    end

    // 用户像素请求与 0-based 坐标输出（严格同拍对齐，非请求期清零）
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pixel_req <= 1'b0;
            pixel_x   <= 11'd0;
            pixel_y   <= 11'd0;
        end else if (req_fire && req_active) begin
            pixel_req <= 1'b1;
            pixel_x   <= req_h - H_START;
            pixel_y   <= req_v - V_START;
        end else begin
            pixel_req <= 1'b0;
            pixel_x   <= 11'd0;
            pixel_y   <= 11'd0;
        end
    end

    // LCD 物理同步信号与 RGB565 数据寄存输出（与 lcd_clk 上升沿严格对齐）
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            lcd_de  <= 1'b0;
            lcd_hs  <= 1'b1;
            lcd_vs  <= 1'b1;
            lcd_rgb <= 16'd0;
        end else if (tick_pix) begin
            lcd_de  <= disp_active;
            lcd_hs  <= DE_MODE ? 1'b1 : ~(h_cnt < H_SYNC);
            lcd_vs  <= DE_MODE ? 1'b1 : ~(v_cnt < V_SYNC);
            lcd_rgb <= disp_active ? pixel_data : 16'd0;
        end
    end

endmodule
