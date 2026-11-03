`timescale 1ns / 1ps

module test_top #(
    parameter UART_BPS = 115200,
    parameter CLK_FREQ = 50_000_000
) (
    input wire sys_clk,
    input wire sys_rst_n,

    // 串口物理接口
    input  wire uart_rxd,
    output wire uart_txd,

    // 板载外设接口
    output wire [3:0] led,
    input  wire [3:0] key,

    // SDRAM 物理芯片接口
    output wire        sdram_clk,    // SDRAM 芯片时钟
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
    // 1. PLL 时钟与复位同步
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

    // ================================================================
    // 2. SDRAM 控制器例化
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
    // 3. 用户按键消抖 (跑在 100MHz 消除跨时钟域风险)
    // key[0]: 触发写
    // key[1]: 触发读与校验
    // ================================================================
    wire btn_edge_0;
    wire btn_edge_1;

    ax_debounce #(
        .CLK_FREQ   (100_000_000),
        .DEBOUNCE_MS(20)
    ) u_ax_debounce_0 (
        .sys_clk  (clk_100m),
        .sys_rst_n(rst_n_100m),
        .btn_in   (key[0]),
        .btn_out  (),
        .btn_edge (btn_edge_0)
    );

    ax_debounce #(
        .CLK_FREQ   (100_000_000),
        .DEBOUNCE_MS(20)
    ) u_ax_debounce_1 (
        .sys_clk  (clk_100m),
        .sys_rst_n(rst_n_100m),
        .btn_in   (key[1]),
        .btn_out  (),
        .btn_edge (btn_edge_1)
    );

    // ================================================================
    // 4. 自测控制逻辑与状态机例化 (顶层指定写入与读出比对数据)
    // ================================================================
    reg         do_write_trig;
    reg         do_read_trig;
    reg  [23:0] target_addr;
    wire [ 9:0] target_len = 10'd4;

    // 顶层自定义数据模板配置
    reg  [15:0] test_wr_pattern = 16'h1000;  // 顶层指定：起始写 16'h1111
    reg  [15:0] test_exp_pattern = 16'h1000;  // 顶层指定：期望读 16'h1111

    wire        test_pass;
    wire        test_err;
    wire [15:0] read_back_data;  // 读回的最后有效数据

    sdram_test_self u_sdram_test_self (
        .clk             (clk_100m),
        .rst_n           (rst_n_100m),
        .do_write_trig   (do_write_trig),
        .do_read_trig    (do_read_trig),
        .target_addr     (target_addr),
        .target_len      (target_len),
        .test_wr_pattern (test_wr_pattern),
        .test_exp_pattern(test_exp_pattern),

        .init_done(sdram_init_done),
        .rw_busy  (sdram_rw_busy),
        .rw_done  (sdram_rw_done),
        .wr_ack   (sdram_wr_ack),
        .rd_ack   (sdram_rd_ack),
        .rd_data  (sdram_rd_data),
        .wr_req   (sdram_wr_req),
        .rd_req   (sdram_rd_req),
        .wr_addr  (sdram_wr_addr),
        .rd_addr  (sdram_rd_addr),
        .wr_len   (sdram_wr_len),
        .rd_len   (sdram_rd_len),
        .wr_data  (sdram_wr_data),

        .test_pass   (test_pass),
        .test_err    (test_err),
        .last_rd_data(read_back_data)
    );




    (* keep = "true" *)wire       uart_rx_empty;
    (* keep = "true" *)wire       uart_rx_full;
    (* keep = "true" *)wire       uart_rx_overflow;
    (* keep = "true" *)wire       uart_rx_frame_error;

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
        .rst_n(sys_rst_n),
        .rxd  (uart_rxd),
        .txd  (uart_txd),

        .rx_data         (uart_rx_data),
        .rx_valid        (uart_rx_valid),
        .rx_empty        (uart_rx_empty),
        .rx_full         (uart_rx_full),
        .rx_overflow     (uart_rx_overflow),
        .rx_frame_error  (uart_rx_frame_error),
        .rx_overflow_clr (1'b0),
        .rx_frame_err_clr(1'b0),

        .tx_data (uart_tx_data),
        .tx_wrreq(uart_tx_wrreq),
        .tx_full (uart_tx_full)
    );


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
        .sys_rst_n     (sys_rst_n),
        .in_data       (uart_rx_data),
        .data_ready    (uart_rx_valid),
        .data_out_valid(data_out_valid),

        .data_out     (data_out),
        .data_out_addr(data_out_addr),

        .packet_type (packet_type),
        .packet_len  (packet_len),
        .packet_done (packet_done),
        .packet_error(packet_error),
        .check_ok    (check_ok)
    );



    wire flash_start;
    wire [16:0] flash_data_len;
    wire flash_wr_en;
    wire [7:0] flash_data;
    wire [23:0] flash_addr;
    wire flash_check_ok;


    uart_app u_uart_app (
        .clk           (sys_clk),
        .rst_n         (sys_rst_n),
        // 协议解析层输入接口 (来自 decode)
        .data_out_valid(data_out_valid),
        .data_out      (data_out),
        .data_out_addr (data_out_addr),
        .packet_type   (packet_type),
        .packet_len    (packet_len),
        .packet_done   (packet_done),
        .packet_error  (packet_error),
        .check_ok      (check_ok),

        // 物理 TX FIFO 发送接口 (去往 uart_core)
        .tx_data       (uart_tx_data),
        .tx_wrreq      (uart_tx_wrreq),
        // Flash 控制接口
        .flash_start   (flash_start),
        // 启动 Flash 写入脉冲（指示地址和长度已就绪）
        .flash_data_len(flash_data_len),
        // 实际写入 Flash 的数据总字节数 (packet_len - 4)
        .flash_wr_en   (flash_wr_en),
        // 写入数据流使能脉冲
        .flash_data    (flash_data),
        // 写入数据
        .flash_addr    (flash_addr),
        // Flash 24 位起始写入地址
        .flash_check_ok(flash_check_ok),
        // 发送/接收完毕且校验成功脉冲 (通知下游提交/固化)

        // 板载外设接口
        .led(led),
        // .key(key)
    );



endmodule
