`timescale 1ns / 1ps

// ==============================================================================
// 模块名称 : tb_lcd_driver
// 模块功能 : lcd_driver 与 lcd_colorbar 自检仿真平台
//   1. 验证 DE_MODE=1, CLK_DIV=2 下 frame_start、pixel_req、0-based 坐标与像素对齐
//   2. 验证 DE_MODE=0, CLK_DIV=4 下 HV 同步脉宽、4 分频占空比及严格单拍响应契约
//   3. 验证 lcd_colorbar (lcd_driver + lcd_display) 五等分彩条输出与颜色定义
//   4. 验证默认参数 (800x480 / ATK-4384) 实例化无异常
//
// 编译运行示例 (iverilog):
//   iverilog -Wall -o tb_lcd_driver.vvp -s tb_lcd_driver \
//       sim/tb_lcd_driver.v rtl/drv/lcd/lcd_driver.v \
//       rtl/test/lcd_display.v rtl/test/lcd_colorbar.v
//   vvp tb_lcd_driver.vvp
// ==============================================================================

module tb_lcd_driver;

    reg clk   = 1'b0;
    reg rst_n = 1'b0;
    reg bl_en = 1'b0;

    always #10 clk = ~clk;  // 50MHz 系统时钟 (周期 20ns)

    integer fail_cnt = 0;

    task fail_msg(input [8*80-1:0] msg);
        begin
            $display("  [FAIL @ %0t] %0s", $time, msg);
            fail_cnt = fail_cnt + 1;
        end
    endtask

    // =========================================================================
    // DUT 1: DE_MODE = 1, CLK_DIV = 2 (10x4 缩小分辨率，完整校验 2 帧)
    // =========================================================================
    localparam [10:0] DE_H_SYNC  = 11'd3;
    localparam [10:0] DE_H_BACK  = 11'd2;
    localparam [10:0] DE_H_DISP  = 11'd10;
    localparam [10:0] DE_H_FRONT = 11'd2;
    localparam [10:0] DE_V_SYNC  = 11'd2;
    localparam [10:0] DE_V_BACK  = 11'd2;
    localparam [10:0] DE_V_DISP  = 11'd4;
    localparam [10:0] DE_V_FRONT = 11'd1;
    localparam integer DE_FRAME_PIX = DE_H_DISP * DE_V_DISP;

    wire        de_frame_start;
    wire        de_pixel_req;
    wire [10:0] de_pixel_x;
    wire [10:0] de_pixel_y;
    reg  [15:0] de_pixel_data;
    wire        de_lcd_bl;
    wire        de_lcd_clk;
    wire        de_lcd_rst;
    wire        de_lcd_de;
    wire        de_lcd_hs;
    wire        de_lcd_vs;
    wire [15:0] de_lcd_rgb;

    lcd_driver #(
        .CLK_DIV(2),
        .H_SYNC (DE_H_SYNC),
        .H_BACK (DE_H_BACK),
        .H_DISP (DE_H_DISP),
        .H_FRONT(DE_H_FRONT),
        .V_SYNC (DE_V_SYNC),
        .V_BACK (DE_V_BACK),
        .V_DISP (DE_V_DISP),
        .V_FRONT(DE_V_FRONT),
        .DE_MODE(1'b1)
    ) u_dut_de (
        .clk        (clk),
        .rst_n      (rst_n),
        .bl_en      (bl_en),
        .frame_start(de_frame_start),
        .pixel_req  (de_pixel_req),
        .pixel_x    (de_pixel_x),
        .pixel_y    (de_pixel_y),
        .pixel_data (de_pixel_data),
        .lcd_bl     (de_lcd_bl),
        .lcd_clk    (de_lcd_clk),
        .lcd_rst    (de_lcd_rst),
        .lcd_de     (de_lcd_de),
        .lcd_hs     (de_lcd_hs),
        .lcd_vs     (de_lcd_vs),
        .lcd_rgb    (de_lcd_rgb)
    );

    // 严格单拍响应数据源：仅在 pixel_req 下一拍输出合法编码像素，其余拍注入毒化值 16'hDEAD
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            de_pixel_data <= 16'hDEAD;
        end else if (de_pixel_req) begin
            de_pixel_data <= {1'b1, de_pixel_y[3:0], de_pixel_x[10:0]};
        end else begin
            de_pixel_data <= 16'hDEAD;
        end
    end

    // DUT 1: 请求侧与帧脉冲校验
    integer de_frame_cnt     = 0;
    integer de_req_cnt       = 0;
    integer de_disp_cnt      = 0;
    integer de_disp_frames   = 0;
    reg     de_prev_req      = 1'b0;
    reg     de_prev_fstart   = 1'b0;
    time    de_last_rise     = 0;
    time    de_last_fall     = 0;

    always @(posedge clk) begin
        if (!rst_n) begin
            de_prev_req    <= 1'b0;
            de_prev_fstart <= 1'b0;
            if (de_lcd_rst !== 1'b0 || de_lcd_bl !== 1'b0 || de_lcd_de !== 1'b0 || de_lcd_rgb !== 16'd0) begin
                fail_msg("DUT1 reset state mismatch");
            end
        end else begin
            if (de_lcd_bl !== bl_en) fail_msg("DUT1 lcd_bl does not follow bl_en");
            if (de_lcd_rst !== 1'b1) fail_msg("DUT1 lcd_rst should be high after reset");

            // frame_start 必须为单拍脉冲且位于消隐期
            if (de_frame_start) begin
                if (de_prev_fstart) fail_msg("DUT1 frame_start wider than 1 clk");
                if (de_lcd_de || de_pixel_req) fail_msg("DUT1 frame_start asserted during active");
                de_frame_cnt = de_frame_cnt + 1;
            end
            de_prev_fstart <= de_frame_start;

            // pixel_req 单拍校验与坐标严格 0-based 校验
            if (de_pixel_req) begin
                if (de_prev_req) fail_msg("DUT1 pixel_req wider than 1 clk");
                if (de_pixel_x !== (de_req_cnt % DE_H_DISP) || de_pixel_y !== ((de_req_cnt / DE_H_DISP) % DE_V_DISP)) begin
                    $display("  [FAIL @ %0t] DUT1 req coord=(%0d,%0d), expect=(%0d,%0d)",
                             $time, de_pixel_x, de_pixel_y,
                             de_req_cnt % DE_H_DISP, (de_req_cnt / DE_H_DISP) % DE_V_DISP);
                    fail_cnt = fail_cnt + 1;
                end
                de_req_cnt = de_req_cnt + 1;
            end else begin
                if (de_pixel_x !== 11'd0 || de_pixel_y !== 11'd0) begin
                    fail_msg("DUT1 pixel_x/y non-zero when pixel_req=0");
                end
            end
            de_prev_req <= de_pixel_req;
        end
    end

    // DUT 1: 时钟周期与占空比校验
    always @(posedge de_lcd_clk) begin
        if (rst_n) begin
            if (de_last_rise != 0 && ($time - de_last_rise) != 40) begin
                fail_msg("DUT1 lcd_clk period != 40ns (CLK_DIV=2)");
            end
            de_last_rise = $time;
        end
    end

    // DUT 1: 屏端下降沿锁存校验
    always @(negedge de_lcd_clk) begin
        if (rst_n) begin
            if (de_last_rise != 0 && ($time - de_last_rise) != 20) begin
                fail_msg("DUT1 lcd_clk high width != 20ns");
            end
            de_last_fall = $time;

            if (de_lcd_hs !== 1'b1 || de_lcd_vs !== 1'b1) begin
                fail_msg("DUT1 DE_MODE=1 requires hs=1 and vs=1");
            end

            if (de_lcd_de) begin : de_rgb_chk
                reg [10:0] exp_x;
                reg [10:0] exp_y;
                reg [15:0] exp_rgb;
                exp_x   = de_disp_cnt % DE_H_DISP;
                exp_y   = (de_disp_cnt / DE_H_DISP) % DE_V_DISP;
                exp_rgb = {1'b1, exp_y[3:0], exp_x[10:0]};
                if (de_lcd_rgb !== exp_rgb) begin
                    $display("  [FAIL @ %0t] DUT1 lcd_rgb=%h, expect=%h at (%0d,%0d)",
                             $time, de_lcd_rgb, exp_rgb, exp_x, exp_y);
                    fail_cnt = fail_cnt + 1;
                end
                de_disp_cnt = de_disp_cnt + 1;
                if ((de_disp_cnt % DE_FRAME_PIX) == 0) begin
                    de_disp_frames = de_disp_frames + 1;
                end
            end else begin
                if (de_lcd_rgb !== 16'd0) begin
                    fail_msg("DUT1 lcd_rgb non-zero during blanking");
                end
            end
        end
    end

    // =========================================================================
    // DUT 2: DE_MODE = 0 (HV 模式), CLK_DIV = 4 (6x3 缩小分辨率)
    // =========================================================================
    localparam [10:0] HV_H_SYNC  = 11'd3;
    localparam [10:0] HV_H_BACK  = 11'd2;
    localparam [10:0] HV_H_DISP  = 11'd6;
    localparam [10:0] HV_H_FRONT = 11'd2;
    localparam [10:0] HV_V_SYNC  = 11'd2;
    localparam [10:0] HV_V_BACK  = 11'd1;
    localparam [10:0] HV_V_DISP  = 11'd3;
    localparam [10:0] HV_V_FRONT = 11'd1;
    localparam integer HV_H_TOTAL   = HV_H_SYNC + HV_H_BACK + HV_H_DISP + HV_H_FRONT;
    localparam integer HV_V_TOTAL   = HV_V_SYNC + HV_V_BACK + HV_V_DISP + HV_V_FRONT;
    localparam integer HV_FRAME_PIX = HV_H_DISP * HV_V_DISP;

    wire        hv_frame_start;
    wire        hv_pixel_req;
    wire [10:0] hv_pixel_x;
    wire [10:0] hv_pixel_y;
    reg  [15:0] hv_pixel_data;
    wire        hv_lcd_bl;
    wire        hv_lcd_clk;
    wire        hv_lcd_rst;
    wire        hv_lcd_de;
    wire        hv_lcd_hs;
    wire        hv_lcd_vs;
    wire [15:0] hv_lcd_rgb;

    lcd_driver #(
        .CLK_DIV(4),
        .H_SYNC (HV_H_SYNC),
        .H_BACK (HV_H_BACK),
        .H_DISP (HV_H_DISP),
        .H_FRONT(HV_H_FRONT),
        .V_SYNC (HV_V_SYNC),
        .V_BACK (HV_V_BACK),
        .V_DISP (HV_V_DISP),
        .V_FRONT(HV_V_FRONT),
        .DE_MODE(1'b0)
    ) u_dut_hv (
        .clk        (clk),
        .rst_n      (rst_n),
        .bl_en      (1'b1),
        .frame_start(hv_frame_start),
        .pixel_req  (hv_pixel_req),
        .pixel_x    (hv_pixel_x),
        .pixel_y    (hv_pixel_y),
        .pixel_data (hv_pixel_data),
        .lcd_bl     (hv_lcd_bl),
        .lcd_clk    (hv_lcd_clk),
        .lcd_rst    (hv_lcd_rst),
        .lcd_de     (hv_lcd_de),
        .lcd_hs     (hv_lcd_hs),
        .lcd_vs     (hv_lcd_vs),
        .lcd_rgb    (hv_lcd_rgb)
    );

    // 毒化测试：仅在 pixel_req 下一拍给出有效值，证明 CLK_DIV=4 下也严格在下一拍锁存
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            hv_pixel_data <= 16'hBEEF;
        end else if (hv_pixel_req) begin
            hv_pixel_data <= {1'b1, hv_pixel_y[3:0], hv_pixel_x[10:0]};
        end else begin
            hv_pixel_data <= 16'hBEEF;
        end
    end

    integer hv_pix_total   = 0;
    integer hv_disp_cnt    = 0;
    integer hv_hs_low_cnt  = 0;
    integer hv_vs_low_cnt  = 0;
    integer hv_frames_done = 0;
    time    hv_last_rise   = 0;

    always @(posedge hv_lcd_clk) begin
        if (rst_n) begin
            if (hv_last_rise != 0 && ($time - hv_last_rise) != 80) begin
                fail_msg("DUT2 lcd_clk period != 80ns (CLK_DIV=4)");
            end
            hv_last_rise = $time;
        end
    end

    always @(negedge hv_lcd_clk) begin
        if (rst_n) begin
            if (hv_last_rise != 0 && ($time - hv_last_rise) != 40) begin
                fail_msg("DUT2 lcd_clk high width != 40ns");
            end

            begin : hv_chk
                integer cur_h;
                integer cur_v;
                reg [10:0] exp_x;
                reg [10:0] exp_y;
                reg [15:0] exp_rgb;

                cur_h = hv_pix_total % HV_H_TOTAL;
                cur_v = (hv_pix_total / HV_H_TOTAL) % HV_V_TOTAL;

                if (hv_lcd_hs !== (cur_h >= HV_H_SYNC)) begin
                    $display("  [FAIL @ %0t] DUT2 lcd_hs=%b at h=%0d", $time, hv_lcd_hs, cur_h);
                    fail_cnt = fail_cnt + 1;
                end
                if (hv_lcd_vs !== (cur_v >= HV_V_SYNC)) begin
                    $display("  [FAIL @ %0t] DUT2 lcd_vs=%b at v=%0d", $time, hv_lcd_vs, cur_v);
                    fail_cnt = fail_cnt + 1;
                end

                if (!hv_lcd_hs) hv_hs_low_cnt = hv_hs_low_cnt + 1;
                if (!hv_lcd_vs) hv_vs_low_cnt = hv_vs_low_cnt + 1;

                if (hv_lcd_de) begin
                    exp_x   = hv_disp_cnt % HV_H_DISP;
                    exp_y   = (hv_disp_cnt / HV_H_DISP) % HV_V_DISP;
                    exp_rgb = {1'b1, exp_y[3:0], exp_x[10:0]};
                    if (hv_lcd_rgb !== exp_rgb) begin
                        $display("  [FAIL @ %0t] DUT2 lcd_rgb=%h, expect=%h at (%0d,%0d)",
                                 $time, hv_lcd_rgb, exp_rgb, exp_x, exp_y);
                        fail_cnt = fail_cnt + 1;
                    end
                    hv_disp_cnt = hv_disp_cnt + 1;
                end else if (hv_lcd_rgb !== 16'd0) begin
                    fail_msg("DUT2 lcd_rgb non-zero during blanking");
                end

                hv_pix_total = hv_pix_total + 1;
                if ((hv_pix_total % (HV_H_TOTAL * HV_V_TOTAL)) == 0) begin
                    hv_frames_done = hv_frames_done + 1;
                end
            end
        end
    end

    // =========================================================================
    // DUT 3: lcd_colorbar 联调 (H_DISP=10, V_DISP=2，校验 5 等分彩条颜色)
    // =========================================================================
    localparam [15:0] COLOR_WHITE = 16'b11111_111111_11111;
    localparam [15:0] COLOR_BLACK = 16'b00000_000000_00000;
    localparam [15:0] COLOR_RED   = 16'b11111_000000_00000;
    localparam [15:0] COLOR_GREEN = 16'b00000_111111_00000;
    localparam [15:0] COLOR_BLUE  = 16'b00000_000000_11111;

    wire        cb_lcd_bl;
    wire        cb_lcd_clk;
    wire        cb_lcd_rst;
    wire        cb_lcd_de;
    wire        cb_lcd_hs;
    wire        cb_lcd_vs;
    wire [15:0] cb_lcd_rgb;

    lcd_colorbar #(
        .CLK_DIV(2),
        .H_SYNC (11'd2),
        .H_BACK (11'd2),
        .H_DISP (11'd10),
        .H_FRONT(11'd2),
        .V_SYNC (11'd1),
        .V_BACK (11'd1),
        .V_DISP (11'd2),
        .V_FRONT(11'd1),
        .DE_MODE(1'b1)
    ) u_colorbar (
        .clk    (clk),
        .rst_n  (rst_n),
        .lcd_bl (cb_lcd_bl),
        .lcd_clk(cb_lcd_clk),
        .lcd_rst(cb_lcd_rst),
        .lcd_de (cb_lcd_de),
        .lcd_hs (cb_lcd_hs),
        .lcd_vs (cb_lcd_vs),
        .lcd_rgb(cb_lcd_rgb)
    );

    integer cb_disp_cnt = 0;

    always @(negedge cb_lcd_clk) begin
        if (rst_n && cb_lcd_de) begin
            begin : cb_chk
                integer x;
                reg [15:0] exp_color;
                x = cb_disp_cnt % 10;
                if      (x < 2) exp_color = COLOR_WHITE;
                else if (x < 4) exp_color = COLOR_BLACK;
                else if (x < 6) exp_color = COLOR_RED;
                else if (x < 8) exp_color = COLOR_GREEN;
                else            exp_color = COLOR_BLUE;

                if (cb_lcd_rgb !== exp_color) begin
                    $display("  [FAIL @ %0t] DUT3 colorbar x=%0d rgb=%h expect=%h",
                             $time, x, cb_lcd_rgb, exp_color);
                    fail_cnt = fail_cnt + 1;
                end
                cb_disp_cnt = cb_disp_cnt + 1;
            end
        end
    end

    // =========================================================================
    // DUT 4: 默认 4.3 寸 800x480 (ATK-4384) 参数实例化烟雾检查
    // =========================================================================
    wire def_frame_start;
    wire def_lcd_clk;
    wire def_lcd_de;

    lcd_driver u_dut_default (
        .clk        (clk),
        .rst_n      (rst_n),
        .bl_en      (1'b1),
        .frame_start(def_frame_start),
        .pixel_req  (),
        .pixel_x    (),
        .pixel_y    (),
        .pixel_data (16'hA5A5),
        .lcd_bl     (),
        .lcd_clk    (def_lcd_clk),
        .lcd_rst    (),
        .lcd_de     (def_lcd_de),
        .lcd_hs     (),
        .lcd_vs     (),
        .lcd_rgb    ()
    );

    // =========================================================================
    // 主测试流程
    // =========================================================================
    initial begin
        rst_n = 1'b0;
        bl_en = 1'b0;
        repeat (5) @(posedge clk);

        rst_n = 1'b1;
        repeat (4) @(posedge clk);
        bl_en = 1'b1;

        // 等待 DUT 1 和 DUT 2 都至少跑完 2 个完整帧
        wait (de_disp_frames >= 2 && hv_frames_done >= 2 && cb_disp_cnt >= 40);
        repeat (20) @(posedge clk);

        $display("DUT1 (DE_MODE=1, CLK_DIV=2): frames=%0d, frame_start=%0d, req=%0d, disp_pix=%0d",
                 de_disp_frames, de_frame_cnt, de_req_cnt, de_disp_cnt);
        $display("DUT2 (DE_MODE=0, CLK_DIV=4): frames=%0d, disp_pix=%0d, hs_low=%0d, vs_low=%0d",
                 hv_frames_done, hv_disp_cnt, hv_hs_low_cnt, hv_vs_low_cnt);
        $display("DUT3 (lcd_colorbar 10x2)   : disp_pix=%0d", cb_disp_cnt);

        if (de_frame_cnt < 2) fail_msg("DUT1 frame_start count < 2");
        if (de_disp_cnt < 2 * DE_FRAME_PIX) fail_msg("DUT1 displayed pixels too few");
        if (hv_disp_cnt < 2 * HV_FRAME_PIX) fail_msg("DUT2 displayed pixels too few");
        if (hv_vs_low_cnt < 2 * HV_V_SYNC * HV_H_TOTAL) fail_msg("DUT2 vsync low count mismatch");
        if (cb_disp_cnt < 40) fail_msg("DUT3 colorbar pixels too few");

        if (fail_cnt == 0) begin
            $display("ALL PASS");
        end else begin
            $display("FAILED: %0d error(s)", fail_cnt);
        end
        $finish;
    end

    initial begin
        #500000;
        $display("TIMEOUT");
        $finish;
    end

endmodule
