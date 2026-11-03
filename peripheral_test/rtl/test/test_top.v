`timescale 1ns / 1ps

// ==============================================================================
// 模块名称 : test_top
// 模块功能 : 串口-SDRAM-Flash 转存与校验系统测试顶层
//   1. 串口接收上位机数据，通过 decode 解码并由 sdram_flash_bridge 写入 SDRAM
//   2. 采用 sdram_test_self 实现 SDRAM 读写分离 (双异步 FIFO 隔离)
//   3. 校验通过 (check_ok) 后，自动触发将 SDRAM 中的数据读取并写入 Flash (W25Q16)
//   4. 按键 key[1] 触发时，直接从 Flash 读取数据并通过串口 TX 发送回上位机
// ==============================================================================

module test_top #(
    parameter UART_BPS = 115200,
    parameter CLK_FREQ = 50_000_000
) (
    input wire sys_clk,    // 50MHz 板载系统时钟
    input wire sys_rst_n,  // 全局异步复位 (低有效)

    // 串口物理接口
    input  wire uart_rxd,
    output wire uart_txd,

    // 板载外设接口
    output wire [3:0] led,
    input  wire [3:0] key,

    // SPI Flash 物理引脚 (W25Q16)
    output wire spi_cs_n,
    output wire spi_sclk,
    output wire spi_mosi,
    input  wire spi_miso,

    // SDRAM 物理芯片接口
    output wire        sdram_clk,    // SDRAM 芯片时钟 (-75° 相位偏移)
    output wire        sdram_cke,    // SDRAM 时钟使能
    output wire        sdram_cs_n,   // SDRAM 片选
    output wire        sdram_ras_n,  // SDRAM 行有效
    output wire        sdram_cas_n,  // SDRAM 列有效
    output wire        sdram_we_n,   // SDRAM 写有效
    output wire [ 1:0] sdram_ba,     // SDRAM Bank 地址
    output wire [12:0] sdram_addr,   // SDRAM 行/列地址
    output wire [ 1:0] sdram_dqm,    // SDRAM 数据掩码
    inout  wire [15:0] sdram_data    // SDRAM 双向数据总线
);

    // ================================================================
    // 1. PLL 时钟与复位同步管理
    // ================================================================
    wire clk_100m;
    wire clk_100m_shift;
    wire pll_locked;

    pll_100m u_pll_100m (
        .areset(!sys_rst_n),
        .inclk0(sys_clk),
        .c0    (clk_100m),
        .c1    (clk_100m_shift),
        .locked(pll_locked)
    );

    wire rst_n_100m;
    rst_sync u_rst_sync_100m (
        .clk        (clk_100m),
        .async_rst_n(sys_rst_n),
        .ext_en     (pll_locked),
        .sync_rst_n (rst_n_100m)
    );

    wire rst_n_sys;
    rst_sync u_rst_sync_sys (
        .clk        (sys_clk),
        .async_rst_n(sys_rst_n),
        .ext_en     (pll_locked),
        .sync_rst_n (rst_n_sys)
    );

    // ================================================================
    // 2. 板载按键消抖
    // key[0]: 预留复位/调试按键
    // key[1]: 手动触发从 Flash 读取数据并通过串口 TX 发送回上位机
    // ================================================================
    wire btn_edge_0;
    wire btn_edge_1;

    ax_debounce #(
        .CLK_FREQ   (CLK_FREQ),
        .DEBOUNCE_MS(20)
    ) u_ax_debounce_0 (
        .sys_clk  (sys_clk),
        .sys_rst_n(rst_n_sys),
        .btn_in   (key[0]),
        .btn_out  (),
        .btn_edge (btn_edge_0)
    );

    ax_debounce #(
        .CLK_FREQ   (CLK_FREQ),
        .DEBOUNCE_MS(20)
    ) u_ax_debounce_1 (
        .sys_clk  (sys_clk),
        .sys_rst_n(rst_n_sys),
        .btn_in   (key[1]),
        .btn_out  (),
        .btn_edge (btn_edge_1)
    );

    // ================================================================
    // 3. 串口收发驱动 (uart_core)
    // ================================================================
    wire [7:0] uart_rx_data;
    wire       uart_rx_valid;
    wire [7:0] uart_tx_data;
    wire       uart_tx_wrreq;
    wire       uart_tx_full;

    uart_core #(
        .UART_BPS(UART_BPS),
        .CLK_FREQ(CLK_FREQ)
    ) u_uart_core (
        .clk  (sys_clk),
        .rst_n(rst_n_sys),
        .rxd  (uart_rxd),
        .txd  (uart_txd),

        .rx_data         (uart_rx_data),
        .rx_valid        (uart_rx_valid),
        .rx_empty        (),
        .rx_full         (),
        .rx_overflow     (),
        .rx_frame_error  (),
        .rx_overflow_clr (1'b0),
        .rx_frame_err_clr(1'b0),

        .tx_data (uart_tx_data),
        .tx_wrreq(uart_tx_wrreq),
        .tx_full (uart_tx_full)
    );

    // ================================================================
    // 4. 串口协议解析层 (decode)
    // ================================================================
    wire        data_out_valid;
    wire [ 7:0] data_out;
    wire [16:0] data_out_addr;
    wire [ 7:0] packet_type;
    wire [16:0] packet_len;
    wire        packet_done;
    wire        packet_error;
    wire        check_ok;

    decode u_decode (
        .sys_clk       (sys_clk),
        .sys_rst_n     (rst_n_sys),
        .in_data       (uart_rx_data),
        .data_ready    (uart_rx_valid),
        .data_out_valid(data_out_valid),
        .data_out      (data_out),
        .data_out_addr (data_out_addr),
        .packet_type   (packet_type),
        .packet_len    (packet_len),
        .packet_done   (packet_done),
        .packet_error  (packet_error),
        .check_ok      (check_ok)
    );

    // ================================================================
    // 5. 串口应用层 (uart_app): 提取报文起始、Flash 地址与数据流
    // ================================================================
    wire        flash_start;
    wire [16:0] flash_data_len;
    wire        flash_wr_en;
    wire [ 7:0] flash_data;
    wire [23:0] flash_addr;
    wire        flash_check_ok;
    wire [ 3:0] app_led;

    uart_app u_uart_app (
        .clk           (sys_clk),
        .rst_n         (rst_n_sys),
        .data_out_valid(data_out_valid),
        .data_out      (data_out),
        .data_out_addr (data_out_addr),
        .packet_type   (packet_type),
        .packet_len    (packet_len),
        .packet_done   (packet_done),
        .packet_error  (packet_error),
        .check_ok      (check_ok),

        .tx_data       (),
        .tx_wrreq      (),

        .flash_start   (flash_start),
        .flash_data_len(flash_data_len),
        .flash_wr_en   (flash_wr_en),
        .flash_data    (flash_data),
        .flash_addr    (flash_addr),
        .flash_check_ok(flash_check_ok),

        .led(app_led),
        .key(key)
    );

    // ================================================================
    // 6. SDRAM 控制器底层 (sdram_top)
    // ================================================================
    wire        sdram_wr_req;
    wire        sdram_rd_req;
    wire [23:0] sdram_wr_addr;
    wire [23:0] sdram_rd_addr;
    wire [ 9:0] sdram_wr_len;
    wire [ 9:0] sdram_rd_len;
    wire [15:0] sdram_wr_data;
    wire        sdram_wr_ack;
    wire        sdram_rd_ack;
    wire [15:0] sdram_rd_data;
    wire        sdram_rw_busy;
    wire        sdram_rw_done;
    wire        sdram_init_done;

    sdram_top #(
        .CLK_FREQ_MHZ(100)
    ) u_sdram_top (
        .ref_clk(clk_100m),
        .out_clk(clk_100m_shift),
        .rst_n  (rst_n_100m),

        .wr_req   (sdram_wr_req),
        .rd_req   (sdram_rd_req),
        .wr_addr  (sdram_wr_addr),
        .rd_addr  (sdram_rd_addr),
        .wr_len   (sdram_wr_len),
        .rd_len   (sdram_rd_len),
        .wr_data  (sdram_wr_data),
        .wr_ack   (sdram_wr_ack),
        .rd_ack   (sdram_rd_ack),
        .rd_data  (sdram_rd_data),
        .rw_busy  (sdram_rw_busy),
        .rw_done  (sdram_rw_done),
        .init_done(sdram_init_done),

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

    // ================================================================
    // 7. SDRAM 读写分离抽象层 (sdram_test_self)
    //    双异步 FIFO 实现用户时钟域 (50MHz) 与 SDRAM 控制器 (100MHz) 解耦
    // ================================================================
    wire        sdram_user_wr_en;
    wire [15:0] sdram_user_wr_data;
    wire        sdram_user_wr_full;
    wire [ 8:0] sdram_user_wr_usedw;

    wire        sdram_user_rd_en;
    wire [15:0] sdram_user_rd_data;
    wire        sdram_user_rd_empty;
    wire [ 8:0] sdram_user_rd_usedw;

    sdram_test_self #(
        .DATA_WIDTH(16),
        .FIFO_DEPTH(512),
        .ADDR_WIDTH(9),
        .BURST_LEN (4),
        .BASE_ADDR (24'h000000),
        .MAX_ADDR  (24'h3FFFFF)
    ) u_sdram_test_self (
        .clk            (clk_100m),
        .rst_n          (rst_n_100m),

        // 用户写通道 (50MHz sys_clk)
        .user_wr_clk    (sys_clk),
        .user_wr_en     (sdram_user_wr_en),
        .user_wr_data   (sdram_user_wr_data),
        .user_wr_full   (sdram_user_wr_full),
        .user_wr_usedw  (sdram_user_wr_usedw),

        // 用户读通道 (50MHz sys_clk)
        .user_rd_clk    (sys_clk),
        .user_rd_en     (sdram_user_rd_en),
        .user_rd_data   (sdram_user_rd_data),
        .user_rd_empty  (sdram_user_rd_empty),
        .user_rd_usedw  (sdram_user_rd_usedw),

        // 直连底层 sdram_top 控制器
        .sdram_init_done(sdram_init_done),
        .sdram_rw_busy  (sdram_rw_busy),
        .sdram_rw_done  (sdram_rw_done),
        .sdram_wr_ack   (sdram_wr_ack),
        .sdram_rd_ack   (sdram_rd_ack),
        .sdram_rd_data  (sdram_rd_data),

        .sdram_wr_req   (sdram_wr_req),
        .sdram_rd_req   (sdram_rd_req),
        .sdram_wr_addr  (sdram_wr_addr),
        .sdram_rd_addr  (sdram_rd_addr),
        .sdram_wr_len   (sdram_wr_len),
        .sdram_rd_len   (sdram_rd_len),
        .sdram_wr_data  (sdram_wr_data)
    );

    // ================================================================
    // 8. Flash 控制器子系统 (flash_top, 基于至简设计法分层架构)
    // ================================================================
    wire        flash_user_wr_trig;
    wire [ 1:0] flash_user_op_type;
    wire [23:0] flash_user_wr_addr;
    wire [31:0] flash_user_wr_data;
    wire        flash_user_wr_rdy;
    wire        flash_user_wr_done;

    wire        flash_user_rd_trig;
    wire [23:0] flash_user_rd_addr;
    wire        flash_user_rd_rdy;
    wire [31:0] flash_user_rd_data;
    wire        flash_user_rd_vld;

    flash_top u_flash_top (
        .clk          (sys_clk),
        .rst_n        (rst_n_sys),

        // 写通道
        .user_wr_trig (flash_user_wr_trig),
        .user_op_type (flash_user_op_type),
        .user_wr_addr (flash_user_wr_addr),
        .user_wr_data (flash_user_wr_data),
        .user_wr_rdy  (flash_user_wr_rdy),
        .user_wr_done (flash_user_wr_done),

        // 读通道
        .user_rd_trig (flash_user_rd_trig),
        .user_rd_addr (flash_user_rd_addr),
        .user_rd_rdy  (flash_user_rd_rdy),
        .user_rd_data (flash_user_rd_data),
        .user_rd_vld  (flash_user_rd_vld),

        // 外部 SPI 物理引脚
        .spi_cs_n     (spi_cs_n),
        .spi_sclk     (spi_sclk),
        .spi_mosi     (spi_mosi),
        .spi_miso     (spi_miso)
    );

    // ================================================================
    // 9. 串口 - SDRAM - Flash 转存与回读业务桥接器 (sdram_flash_bridge)
    // ================================================================
    wire status_success;
    wire status_error;
    wire status_busy;

    sdram_flash_bridge u_sdram_flash_bridge (
        .clk            (sys_clk),
        .rst_n          (rst_n_sys),

        // 串口应用层接口
        .flash_start    (flash_start),
        .flash_addr     (flash_addr),
        .flash_data_len (flash_data_len),
        .flash_wr_en    (flash_wr_en),
        .flash_data     (flash_data),
        .flash_check_ok (flash_check_ok),
        .packet_error   (packet_error),

        // SDRAM 读写分离用户端口
        .sdram_wr_en    (sdram_user_wr_en),
        .sdram_wr_data  (sdram_user_wr_data),
        .sdram_wr_full  (sdram_user_wr_full),
        .sdram_wr_usedw (sdram_user_wr_usedw),

        .sdram_rd_en    (sdram_user_rd_en),
        .sdram_rd_data  (sdram_user_rd_data),
        .sdram_rd_empty (sdram_user_rd_empty),
        .sdram_rd_usedw (sdram_user_rd_usedw),

        // Flash 用户业务端口
        .flash_wr_trig  (flash_user_wr_trig),
        .flash_op_type  (flash_user_op_type),
        .flash_wr_addr  (flash_user_wr_addr),
        .flash_wr_data  (flash_user_wr_data),
        .flash_wr_rdy   (flash_user_wr_rdy),
        .flash_wr_done  (flash_user_wr_done),

        .flash_rd_trig  (flash_user_rd_trig),
        .flash_rd_addr  (flash_user_rd_addr),
        .flash_rd_rdy   (flash_user_rd_rdy),
        .flash_rd_data  (flash_user_rd_data),
        .flash_rd_vld   (flash_user_rd_vld),

        // 按键读触发 (key[1] 触发读 Flash 回发串口)
        .btn_read_trig  (btn_edge_1),

        // 串口发送端
        .tx_data        (uart_tx_data),
        .tx_wrreq       (uart_tx_wrreq),
        .tx_full        (uart_tx_full),

        // 状态指示
        .status_success (status_success),
        .status_error   (status_error),
        .status_busy    (status_busy)
    );

    // ================================================================
    // 10. 板载 LED 状态展示
    //   led[0]: PLL 时钟锁定指示 (常亮表示时钟稳态)
    //   led[1]: SDRAM 初始化完成指示 (常亮表示 SDRAM 就绪)
    //   led[2]: 转存 Flash 成功指示 (高电平点亮)
    //   led[3]: 校验错误指示 (高电平点亮)
    // ================================================================
    assign led[0] = pll_locked;
    assign led[1] = sdram_init_done;
    assign led[2] = status_success;
    assign led[3] = status_error;

endmodule
