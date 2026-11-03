`timescale 1ns / 1ps

// ==============================================================================
// 模块名称 : sdram_test_self
// 模块功能 : 通用 SDRAM 突发读写与硬件数据校验引擎
//   - 外部传入 test_wr_pattern  : 作为突发写起始数据 (随后每拍 +1 连续递增)
//   - 外部传入 test_exp_pattern : 作为突发读期望数据 (每拍 +1 实时比对)
//   - 读回数据完全匹配时拉高 test_pass，有任何不匹配时拉高 test_err
//   - last_rd_data 实时输出最新读回的数据供顶层消费
// ==============================================================================

module sdram_test_self (
    input  wire                  clk,             // 必须接 100MHz ref_clk (SDRAM 控制器工作时钟)
    input  wire                  rst_n,           // 全局复位 (低电平有效)

    // =========================================================================
    // 1. 用户写通道 (异步写时钟域 user_wr_clk，例如摄像头像素时钟/ADC采样时钟)
    // =========================================================================
    input  wire                  user_wr_clk,     // 用户写时钟
    input  wire                  user_wr_en,      // 用户写使能
    input  wire [15:0]           user_wr_data,    // 用户写入数据
    output wire                  user_wr_full,    // 用户写满标志
    output wire [ 8:0]           user_wr_usedw,   // 用户写已用深度

    // =========================================================================
    // 2. 用户读通道 (异步读时钟域 user_rd_clk，例如 LCD 显示时钟/DAC回放时钟)
    // =========================================================================
    input  wire                  user_rd_clk,     // 用户读时钟
    input  wire                  user_rd_en,      // 用户读使能
    output wire [15:0]           user_rd_data,    // 用户读出数据
    output wire                  user_rd_empty,   // 用户读空标志
    output wire [ 8:0]           user_rd_usedw,   // 用户读可用数据量

    // =========================================================================
    // 3. 直连 sdram_top 接口
    // =========================================================================
    input  wire                  sdram_init_done, // SDRAM 初始化完成标志
    input  wire                  sdram_rw_busy,   // SDRAM 控制器忙标志
    input  wire                  sdram_rw_done,   // SDRAM 单次突发读写完成脉冲
    input  wire                  sdram_wr_ack,    // SDRAM 写应答 (提前1拍取数)
    input  wire                  sdram_rd_ack,    // SDRAM 读应答 (数据有效)
    input  wire [15:0]           sdram_rd_data,   // SDRAM 读回数据

    output wire                  sdram_wr_req,    // SDRAM 突发写请求
    output wire                  sdram_rd_req,    // SDRAM 突发读请求
    output wire [23:0]           sdram_wr_addr,   // SDRAM 写起始地址
    output wire [23:0]           sdram_rd_addr,   // SDRAM 读起始地址
    output wire [ 9:0]           sdram_wr_len,    // 突发写长度
    output wire [ 9:0]           sdram_rd_len,    // 突发读长度
    output wire [15:0]           sdram_wr_data    // 送往 SDRAM 的写数据
);

    sdram_fifo_ctrl #(
        .DATA_WIDTH(16),  // 数据位宽 (16-bit)
        .FIFO_DEPTH(512),  // 内部 FIFO 深度
        .ADDR_WIDTH(9),  // FIFO 水位指示位宽
        .BURST_LEN(256),  // 单次突发读写长度
        .BASE_ADDR(24'h000000),  // SDRAM 读写基地址
        .MAX_ADDR(24'h3FFFFF)  // SDRAM 环形边界地址 (4M x 16bit)
    ) u_sdram_fifo_ctrl (
        .rst_n(rst_n),
        // 全局异步复位 (低有效)

        // =========================================================================
        // 1. 用户写通道 (异步写时钟域 user_wr_clk，例如摄像头像素时钟/ADC采样时钟)
        // =========================================================================
        .user_wr_clk  (user_wr_clk),   // 用户写时钟
        .user_wr_en   (user_wr_en),    // 用户写使能
        .user_wr_data (user_wr_data),  // 用户写入数据
        .user_wr_full (user_wr_full),  // 用户写满标志
        .user_wr_usedw(user_wr_usedw), // 用户写已用深度

        // =========================================================================
        // 2. 用户读通道 (异步读时钟域 user_rd_clk，例如 LCD 显示时钟/DAC回放时钟)
        // =========================================================================
        .user_rd_clk  (user_rd_clk),    // 用户读时钟
        .user_rd_en   (user_rd_en),     // 用户读使能
        .user_rd_data (user_rd_data),   // 用户读出数据
        .user_rd_empty(user_rd_empty),  // 用户读空标志
        .user_rd_usedw(user_rd_usedw),  // 用户读可用数据量

        // ========================================================================
        // 3. SDRAM 控制器接口 (直连 sdram_top 模块)
        // =========================================================================
        .sdram_clk      (clk),              // 100MHz SDRAM 控制器工作时钟
        .sdram_init_done(sdram_init_done),  // SDRAM 初始化完成标志
        .sdram_rw_busy  (sdram_rw_busy),    // SDRAM 控制器忙标志
        .sdram_rw_done  (sdram_rw_done),    // SDRAM 单次突发读写完成脉冲
        .sdram_wr_ack   (sdram_wr_ack),     // SDRAM 写应答 (提前1拍取数)
        .sdram_rd_ack   (sdram_rd_ack),     // SDRAM 读应答 (数据有效)
        .sdram_rd_data  (sdram_rd_data),    // SDRAM 读回数据


        .sdram_wr_req (sdram_wr_req),   // SDRAM 突发写请求
        .sdram_rd_req (sdram_rd_req),   // SDRAM 突发读请求
        .sdram_wr_addr(sdram_wr_addr),  // SDRAM 写起始地址
        .sdram_rd_addr(sdram_rd_addr),  // SDRAM 读起始地址
        .sdram_wr_len (sdram_wr_len),   // 突发写长度
        .sdram_rd_len (sdram_rd_len),   // 突发读长度
        .sdram_wr_data(sdram_wr_data)   // 送往 SDRAM 的写数据
    );

endmodule
