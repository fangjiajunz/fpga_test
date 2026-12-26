`timescale 1ns / 1ps

// ==============================================================================
// 模块名称 : sdram_vram_top
// 模块功能 : 基于 SDRAM 的单缓冲显存顶层封装 (串口/用户写入 -> SDRAM -> LCD 刷屏)
//   1. 写侧 (user_wr_clk): 接收 16-bit RGB565 像素，按 4 字突发顺序写入 [BASE_ADDR, BASE_ADDR + TOTAL_PIXELS - 1]
//   2. 读侧 (user_rd_clk): 每当 frame_start 拉高时复位读地址与剩余计数，并按像素请求预读/输出 RGB565
//   3. 内部在 ref_clk (100MHz) 域完成双异步 FIFO 桥接、读优先仲裁与 sdram_top 例化
// ==============================================================================

module sdram_vram_top #(
    parameter integer CLK_FREQ_MHZ = 100,  // SDRAM 控制器参考时钟频率 (MHz)
    parameter integer WAIT_200US_MAX = CLK_FREQ_MHZ * 200,  // 上电等待计数 (仿真可改小)
    parameter [23:0] BASE_ADDR = 24'h000000,  // 显存起始字地址 (4 字对齐)
    parameter integer H_DISP = 800,  // 水平分辨率
    parameter integer V_DISP = 480,  // 垂直分辨率
    parameter integer TOTAL_PIXELS = H_DISP * V_DISP,  // 单帧总像素数 (须为 4 的正整数倍且能用 20 位表示)
    parameter [9:0] RD_BURST_LEN = 10'd256  // 单次读突发长度 (1 ~ 256，底层处理跨行)
) (
    // =========================================================================
    // SDRAM 控制器时钟与复位 (来自 top.v / pll_100m)
    // =========================================================================
    input  wire ref_clk,   // 100MHz SDRAM 控制基准时钟
    input  wire out_clk,   // 100MHz 相移时钟 (-75°，直接输出至 sdram_clk)
    input  wire rst_n,     // 低有效复位 (同步于 ref_clk 域)
    output wire init_done, // SDRAM 初始化完成标志 (高有效)

    // =========================================================================
    // 用户写像素接口 (同步于 user_wr_clk，如 50MHz sys_clk)
    // =========================================================================
    input  wire        user_wr_clk,   // 写端口时钟 (复位及运行期间须持续提供)
    input  wire        user_wr_en,    // 写使能 (user_wr_en && !user_wr_full 时写入有效)
    input  wire [15:0] user_wr_data,  // 写入的 16-bit RGB565 像素数据
    input  wire        user_wr_sof,   // 可选: 帧起始同步脉冲 (1 拍强制写地址归零，不用可接 1'b0)
    output wire        user_wr_full,  // 写 FIFO 满或 SDRAM 未初始化完成 (反压指示)

    // =========================================================================
    // 用户读像素接口 (同步于 user_rd_clk，如 50MHz sys_clk，对接 lcd_driver)
    // =========================================================================
    input  wire        user_rd_clk,  // 读端口时钟 (复位及运行期间须持续提供)
    input  wire        frame_start,  // 帧起始脉冲 (1 拍，触发读地址复位回 BASE_ADDR，不清空读缓存)
    input  wire        pixel_req,    // 像素请求脉冲 (1 拍，与 lcd_driver 同名信号直连)
    output reg  [15:0] pixel_data,   // RGB565 像素输出 (契约: pixel_req 拉高后的下一拍有效)
    output reg         rd_underflow, // 读空欠载告警 (调试指示: 读 FIFO 为空时仍收到 pixel_req)

    // =========================================================================
    // 外部 SDRAM 芯片物理引脚
    // =========================================================================
    output wire        sdram_clk,
    output wire        sdram_cke,
    output wire        sdram_cs_n,
    output wire        sdram_ras_n,
    output wire        sdram_cas_n,
    output wire        sdram_we_n,
    output wire [ 1:0] sdram_ba,
    output wire [12:0] sdram_addr,
    output wire [ 1:0] sdram_dqm,
    inout  wire [15:0] sdram_data
);

    localparam [23:0] WR_END_ADDR = BASE_ADDR + TOTAL_PIXELS[23:0] - 24'd4;
    localparam [9:0] WR_BURST_LEN = 10'd4;
    // synthesis translate_off
    initial begin
        if (BASE_ADDR[1:0] != 0 || TOTAL_PIXELS <= 0 || TOTAL_PIXELS % 4 != 0 ||
            TOTAL_PIXELS > 16777216 - BASE_ADDR)
            $fatal(1, "Invalid SDRAM frame: base=%h pixels=%d", BASE_ADDR, TOTAL_PIXELS);
        if (TOTAL_PIXELS > 1048575 || RD_BURST_LEN < 1 || RD_BURST_LEN > 256)
            $fatal(1, "Invalid VRAM read size: pixels=%d burst=%d", TOTAL_PIXELS, RD_BURST_LEN);
    end
    // synthesis translate_on

    localparam [8:0] RD_ROOM_LIMIT = 9'd511 - RD_BURST_LEN[8:0];

    // =========================================================================
    // 1. 写侧异步 FIFO (user_wr_clk -> ref_clk)
    // =========================================================================
    wire        wr_ready;
    wire        wr_fifo_almost_full;
    wire        wr_fifo_empty;
    wire [ 8:0] wr_fifo_rdusedw;
    wire [15:0] wr_data;
    wire        sdram_wr_ready;

    rst_sync u_wr_ready (
        .clk        (user_wr_clk),
        .async_rst_n(rst_n),
        .ext_en     (init_done),
        .sync_rst_n (wr_ready)
    );
    assign user_wr_full = !wr_ready || wr_fifo_almost_full;

    async_fifo_wrapper #(
        .DATA_WIDTH        (16),
        .FIFO_DEPTH        (512),
        .ADDR_WIDTH        (9),
        .ALMOST_FULL_THRESH(500)
    ) u_wr_fifo (
        .rst_n          (rst_n),
        .wr_clk         (user_wr_clk),
        .wr_rst_n       (),
        .wr_en          (user_wr_en && !user_wr_full),
        .wr_data        (user_wr_data),
        .wr_full        (),
        .wr_almost_full (wr_fifo_almost_full),
        .wr_usedw       (),
        .wr_burst_ready (),
        .rd_clk         (ref_clk),
        .rd_rst_n       (),
        .rd_en          (sdram_wr_ready && !wr_fifo_empty),
        .rd_data        (wr_data),
        .rd_empty       (wr_fifo_empty),
        .rd_almost_empty(),
        .rd_usedw       (wr_fifo_rdusedw),
        .rd_burst_ready ()
    );

    // =========================================================================
    // 2. 跨时钟域同步: frame_start / user_wr_sof -> ref_clk
    // =========================================================================
    reg fs_toggle;
    always @(posedge user_rd_clk or negedge rst_n) begin
        if (!rst_n) fs_toggle <= 1'b0;
        else if (frame_start) fs_toggle <= ~fs_toggle;
    end

    reg [2:0] fs_sync;
    always @(posedge ref_clk or negedge rst_n) begin
        if (!rst_n) fs_sync <= 3'b000;
        else fs_sync <= {fs_sync[1:0], fs_toggle};
    end
    wire fs_pulse = fs_sync[2] ^ fs_sync[1];

    reg  sof_toggle;
    always @(posedge user_wr_clk or negedge rst_n) begin
        if (!rst_n) sof_toggle <= 1'b0;
        else if (user_wr_sof) sof_toggle <= ~sof_toggle;
    end

    reg [2:0] sof_sync;
    always @(posedge ref_clk or negedge rst_n) begin
        if (!rst_n) sof_sync <= 3'b000;
        else sof_sync <= {sof_sync[1:0], sof_toggle};
    end
    wire        sof_pulse = sof_sync[2] ^ sof_sync[1];

    // =========================================================================
    // 3. 读侧异步 FIFO (ref_clk -> user_rd_clk, Show-Ahead 模式)
    //    说明: 每帧严格读出 TOTAL_PIXELS 并由 lcd_driver 全部弹出，无需每帧脉冲 aclr
    // =========================================================================
    wire        rd_fifo_wr_rst_n;
    wire        rd_fifo_full;
    wire [ 8:0] rd_fifo_wrusedw;
    wire [15:0] rd_fifo_q;
    wire        rd_fifo_empty;
    wire        rd_valid;
    wire [15:0] rd_data;

    async_fifo_wrapper #(
        .DATA_WIDTH(16),
        .FIFO_DEPTH(512),
        .ADDR_WIDTH(9)
    ) u_rd_fifo (
        .rst_n          (rst_n),
        .wr_clk         (ref_clk),
        .wr_rst_n       (rd_fifo_wr_rst_n),
        .wr_en          (rd_valid),
        .wr_data        (rd_data),
        .wr_full        (rd_fifo_full),
        .wr_almost_full (),
        .wr_usedw       (rd_fifo_wrusedw),
        .wr_burst_ready (),
        .rd_clk         (user_rd_clk),
        .rd_rst_n       (),
        .rd_en          (pixel_req && !rd_fifo_empty),
        .rd_data        (rd_fifo_q),
        .rd_empty       (rd_fifo_empty),
        .rd_almost_empty(),
        .rd_usedw       (),
        .rd_burst_ready ()
    );

    // 对接 lcd_driver 时序契约: pixel_req 拉高后的下一拍输出有效 pixel_data
    always @(posedge user_rd_clk or negedge rst_n) begin
        if (!rst_n) begin
            pixel_data   <= 16'd0;
            rd_underflow <= 1'b0;
        end else if (pixel_req) begin
            pixel_data   <= rd_fifo_empty ? 16'd0 : rd_fifo_q;
            rd_underflow <= rd_fifo_empty;
        end else begin
            rd_underflow <= 1'b0;
        end
    end

    // =========================================================================
    // 4. 显存读写调度器 (ref_clk 域，读优先 + 单命令通道 valid/ready 握手)
    // =========================================================================
    reg         frame_armed;
    reg         frame_rst_pending;
    reg         wr_sof_pending;
    reg  [23:0] wr_addr;
    reg  [23:0] rd_addr;
    reg  [19:0] rd_pix_rem;
    wire        queue_ready, rw_busy;
    // 本适配器一次只预留一条命令的数据和空间，等上次请求完全交付。
    wire        cmd_ready = queue_ready && !rw_busy;

    wire [19:0] rd_burst_ext = {10'd0, RD_BURST_LEN};
    wire [ 9:0] next_rd_len  = (rd_pix_rem < rd_burst_ext) ? rd_pix_rem[9:0] : RD_BURST_LEN;

    wire can_read  = frame_armed && rd_fifo_wr_rst_n && (rd_pix_rem != 20'd0) && !rd_fifo_full && (rd_fifo_wrusedw <= RD_ROOM_LIMIT);
    wire can_write = !wr_fifo_empty && (wr_fifo_rdusedw >= 9'd4);

    // 读优先仲裁：帧复位挂起期间暂停发新命令，等待 cmd_ready 空闲窗口执行地址归零
    wire        cmd_valid = cmd_ready && !frame_rst_pending && !wr_sof_pending &&
                            !fs_pulse && !sof_pulse && (can_read || can_write);
    wire        cmd_wr    = !can_read;
    wire [23:0] cmd_addr  = can_read ? rd_addr : wr_addr;
    wire [ 9:0] cmd_len   = can_read ? next_rd_len : WR_BURST_LEN;

    always @(posedge ref_clk or negedge rst_n) begin
        if (!rst_n) begin
            frame_armed       <= 1'b0;
            frame_rst_pending <= 1'b0;
            wr_sof_pending    <= 1'b0;
            wr_addr           <= BASE_ADDR;
            rd_addr           <= BASE_ADDR;
            rd_pix_rem        <= TOTAL_PIXELS[19:0];
        end else begin
            if (fs_pulse) frame_rst_pending <= 1'b1;
            if (sof_pulse) wr_sof_pending <= 1'b1;

            // 在无在途突发时执行帧复位 (cmd_ready == 1 表示初始化完成且控制器空闲)
            if (cmd_ready && frame_rst_pending) begin
                frame_rst_pending <= 1'b0;
                frame_armed       <= 1'b1;
                rd_addr           <= BASE_ADDR;
                rd_pix_rem        <= TOTAL_PIXELS[19:0];
            end else if (cmd_ready && wr_sof_pending) begin
                wr_sof_pending <= 1'b0;
                wr_addr        <= BASE_ADDR;
            end else if (cmd_valid && cmd_ready) begin
                // 握手成功当拍即推进地址与剩余像素计数
                if (cmd_wr) begin
                    wr_addr <= (wr_addr >= WR_END_ADDR) ? BASE_ADDR : (wr_addr + {14'd0, WR_BURST_LEN});
                end else begin
                    rd_addr    <= rd_addr + {14'd0, next_rd_len};
                    rd_pix_rem <= rd_pix_rem - {10'd0, next_rd_len};
                end
            end
        end
    end

    // =========================================================================
    // 5. 底层 SDRAM 物理控制器
    // =========================================================================
    sdram_top #(
        .CLK_FREQ_MHZ  (CLK_FREQ_MHZ),
        .WAIT_200US_MAX(WAIT_200US_MAX)
    ) u_sdram_top (
        .ref_clk    (ref_clk),
        .out_clk    (out_clk),
        .rst_n      (rst_n),
        .init_done  (init_done),
        .rw_busy    (rw_busy),
        .rw_done    (),
        .cmd_valid  (cmd_valid),
        .cmd_ready  (queue_ready),
        .cmd_wr     (cmd_wr),
        .cmd_addr   (cmd_addr),
        .cmd_len    (cmd_len),
        .wr_valid   (!wr_fifo_empty),
        .wr_strb    (2'b11),
        .wr_done    (),
        .rd_ready   (1'b1),
        .rd_last    (),
        .wr_data    (wr_data),
        .wr_ready   (sdram_wr_ready),
        .rd_valid   (rd_valid),
        .rd_data    (rd_data),
        .sdram_clk  (sdram_clk),
        .sdram_cke  (sdram_cke),
        .sdram_cs_n (sdram_cs_n),
        .sdram_ras_n(sdram_ras_n),
        .sdram_cas_n(sdram_cas_n),
        .sdram_we_n (sdram_we_n),
        .sdram_ba   (sdram_ba),
        .sdram_addr (sdram_addr),
        .sdram_dqm  (sdram_dqm),
        .sdram_data (sdram_data)
    );

endmodule
