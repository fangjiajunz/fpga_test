`timescale 1ns / 1ps

// ==============================================================================
// 模块名称 : app
// 模块功能 : 应用业务编排核心 (Application Core)
//   1. 接收 top.v 提供的干净同步时钟与同步释放复位
//   2. 串口接收上位机数据，通过 decode 解码并由 sdram_flash_bridge 写入 SDRAM
//   3. 采用 sdram_fifo_ctrl 实现 SDRAM 读写分离 (双异步 FIFO 隔离)
//   4. 校验通过 (check_ok) 后，自动触发将 SDRAM 中的数据读取并写入 Flash (W25Q16)
//   5. 按键 key[1] 触发时，直接从 Flash 读取数据并通过串口 TX 发送回上位机
// ==============================================================================

module app #(
    parameter UART_BPS = 115200,
    parameter CLK_FREQ = 50_000_000,
    parameter I2C_FREQ = 100_000
) (
    // 时钟与复位基础设施输入 (来自 top.v)
    input wire sys_clk,
    input wire rst_n_sys,
    input wire clk_100m,
    input wire clk_100m_shift,
    input wire rst_n_100m,
    input wire pll_locked,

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

    // IIC 总线物理引脚 (EEPROM AT24)
    inout  wire iic_scl,
    inout  wire iic_sda,

    // SDRAM 物理芯片接口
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

    // ================================================================
    // 1. 板载按键消抖
    // key[0]: 手动触发 AT24 EEPROM I2C 读写校验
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
    // 2. 串口收发驱动 (uart_core)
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
    // 3. 串口协议解析层 (decode)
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
    // 4. 串口应用层 (uart_app): 提取报文起始、Flash 地址与数据流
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

        .tx_data (),
        .tx_wrreq(),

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
    // 5. SDRAM 控制器底层 (sdram_top)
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
    // 6. SDRAM 读写分离抽象层 (sdram_fifo_ctrl)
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

    sdram_fifo_ctrl #(
        .DATA_WIDTH(16),
        .FIFO_DEPTH(512),
        .ADDR_WIDTH(9),
        .BURST_LEN (4),
        .BASE_ADDR (24'h000000),
        .MAX_ADDR  (24'h3FFFFF)
    ) u_sdram_fifo_ctrl (
        .rst_n(rst_n_100m),

        // 用户写通道 (50MHz sys_clk)
        .user_wr_clk  (sys_clk),
        .user_wr_en   (sdram_user_wr_en),
        .user_wr_data (sdram_user_wr_data),
        .user_wr_full (sdram_user_wr_full),
        .user_wr_usedw(sdram_user_wr_usedw),

        // 用户读通道 (50MHz sys_clk)
        .user_rd_clk  (sys_clk),
        .user_rd_en   (sdram_user_rd_en),
        .user_rd_data (sdram_user_rd_data),
        .user_rd_empty(sdram_user_rd_empty),
        .user_rd_usedw(sdram_user_rd_usedw),

        // 直连底层 sdram_top 控制器
        .sdram_clk      (clk_100m),
        .sdram_init_done(sdram_init_done),
        .sdram_rw_busy  (sdram_rw_busy),
        .sdram_rw_done  (sdram_rw_done),
        .sdram_wr_ack   (sdram_wr_ack),
        .sdram_rd_ack   (sdram_rd_ack),
        .sdram_rd_data  (sdram_rd_data),

        .sdram_wr_req (sdram_wr_req),
        .sdram_rd_req (sdram_rd_req),
        .sdram_wr_addr(sdram_wr_addr),
        .sdram_rd_addr(sdram_rd_addr),
        .sdram_wr_len (sdram_wr_len),
        .sdram_rd_len (sdram_rd_len),
        .sdram_wr_data(sdram_wr_data)
    );

    // ================================================================
    // 7. Flash 控制器子系统 (flash_top, 基于至简设计法分层架构)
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
        .clk  (sys_clk),
        .rst_n(rst_n_sys),

        // 写通道
        .user_wr_trig(flash_user_wr_trig),
        .user_op_type(flash_user_op_type),
        .user_wr_addr(flash_user_wr_addr),
        .user_wr_data(flash_user_wr_data),
        .user_wr_rdy (flash_user_wr_rdy),
        .user_wr_done(flash_user_wr_done),

        // 读通道
        .user_rd_trig(flash_user_rd_trig),
        .user_rd_addr(flash_user_rd_addr),
        .user_rd_rdy (flash_user_rd_rdy),
        .user_rd_data(flash_user_rd_data),
        .user_rd_vld (flash_user_rd_vld),

        // 外部 SPI 物理引脚
        .spi_cs_n(spi_cs_n),
        .spi_sclk(spi_sclk),
        .spi_mosi(spi_mosi),
        .spi_miso(spi_miso)
    );

    // ================================================================
    // 8. 串口 - SDRAM - Flash 转存与回读业务桥接器 (sdram_flash_bridge)
    // ================================================================
    wire status_success;
    wire status_error;
    wire status_busy;

    sdram_flash_bridge u_sdram_flash_bridge (
        .clk  (sys_clk),
        .rst_n(rst_n_sys),

        // 串口应用层接口
        .flash_start   (flash_start),
        .flash_addr    (flash_addr),
        .flash_data_len(flash_data_len),
        .flash_wr_en   (flash_wr_en),
        .flash_data    (flash_data),
        .flash_check_ok(flash_check_ok),
        .packet_error  (packet_error),

        // SDRAM 读写分离用户端口
        .sdram_wr_en   (sdram_user_wr_en),
        .sdram_wr_data (sdram_user_wr_data),
        .sdram_wr_full (sdram_user_wr_full),
        .sdram_wr_usedw(sdram_user_wr_usedw),

        .sdram_rd_en   (sdram_user_rd_en),
        .sdram_rd_data (sdram_user_rd_data),
        .sdram_rd_empty(sdram_user_rd_empty),
        .sdram_rd_usedw(sdram_user_rd_usedw),

        // Flash 用户业务端口
        .flash_wr_trig(flash_user_wr_trig),
        .flash_op_type(flash_user_op_type),
        .flash_wr_addr(flash_user_wr_addr),
        .flash_wr_data(flash_user_wr_data),
        .flash_wr_rdy (flash_user_wr_rdy),
        .flash_wr_done(flash_user_wr_done),

        .flash_rd_trig(flash_user_rd_trig),
        .flash_rd_addr(flash_user_rd_addr),
        .flash_rd_rdy (flash_user_rd_rdy),
        .flash_rd_data(flash_user_rd_data),
        .flash_rd_vld (flash_user_rd_vld),

        // 按键读触发 (key[1] 触发读 Flash 回发串口)
        .btn_read_trig(btn_edge_1),

        // 串口发送端
        .tx_data (uart_tx_data),
        .tx_wrreq(uart_tx_wrreq),
        .tx_full (uart_tx_full),

        // 状态指示
        .status_success(status_success),
        .status_error  (status_error),
        .status_busy   (status_busy)
    );

    // ================================================================
    // 9. AT24C64 EEPROM I2C 读写驱动与 key[0] 自检编排
    // ================================================================
    localparam [15:0] IIC_TEST_INIT_ADDR = 16'h0011;
    localparam [ 7:0] IIC_TEST_INIT_DATA = 8'hA5;
    localparam [ 1:0] IIC_TEST_IDLE      = 2'd0,
                      IIC_TEST_WR_WAIT   = 2'd1,
                      IIC_TEST_RD_WAIT   = 2'd2;

    reg  [ 1:0] iic_test_state;
    reg  [15:0] iic_wr_addr;
    reg  [ 7:0] iic_wr_din;
    reg         iic_wr_en;
    reg  [15:0] iic_rd_addr;
    reg         iic_rd_en;
    reg         iic_led_flag;

    wire [ 7:0] iic_rd_dout;
    wire        iic_rd_valid;
    wire        iic_busy;
    wire        iic_done;
    wire        iic_err_nack;

    always @(posedge sys_clk or negedge rst_n_sys) begin
        if (!rst_n_sys) begin
            iic_test_state <= IIC_TEST_IDLE;
            iic_wr_addr    <= IIC_TEST_INIT_ADDR;
            iic_wr_din     <= IIC_TEST_INIT_DATA;
            iic_wr_en      <= 1'b0;
            iic_rd_addr    <= IIC_TEST_INIT_ADDR;
            iic_rd_en      <= 1'b0;
            iic_led_flag   <= 1'b0;
        end else begin
            iic_wr_en <= 1'b0;
            iic_rd_en <= 1'b0;

            case (iic_test_state)
                IIC_TEST_IDLE: begin
                    if (btn_edge_0 && !iic_busy) begin
                        iic_led_flag   <= 1'b0;
                        iic_wr_addr    <= iic_wr_addr + 16'h0001;
                        iic_wr_din     <= iic_wr_din + 8'h01;
                        iic_rd_addr    <= iic_wr_addr + 16'h0001;
                        iic_wr_en      <= 1'b1;
                        iic_test_state <= IIC_TEST_WR_WAIT;
                    end
                end

                IIC_TEST_WR_WAIT: begin
                    if (iic_done) begin
                        if (iic_err_nack) begin
                            iic_test_state <= IIC_TEST_IDLE;
                        end else begin
                            iic_rd_en      <= 1'b1;
                            iic_test_state <= IIC_TEST_RD_WAIT;
                        end
                    end
                end

                IIC_TEST_RD_WAIT: begin
                    if (iic_done) begin
                        iic_led_flag   <= (!iic_err_nack) && iic_rd_valid && (iic_rd_dout == iic_wr_din);
                        iic_test_state <= IIC_TEST_IDLE;
                    end
                end

                default: begin
                    iic_test_state <= IIC_TEST_IDLE;
                end
            endcase
        end
    end

    at24 #(
        .CLK_FREQ   (CLK_FREQ),
        .I2C_FREQ   (I2C_FREQ),
        .WR_DELAY_MS(10),
        .SLAVE_ADDR (7'h50),
        .ADDR_16BIT (1'b1)
    ) u_at24 (
        .clk     (sys_clk),
        .rst_n   (rst_n_sys),
        .scl     (iic_scl),
        .sda     (iic_sda),
        .wr_en   (iic_wr_en),
        .wr_addr (iic_wr_addr),
        .wr_din  (iic_wr_din),
        .rd_en   (iic_rd_en),
        .rd_addr (iic_rd_addr),
        .rd_dout (iic_rd_dout),
        .rd_valid(iic_rd_valid),
        .busy    (iic_busy),
        .done    (iic_done),
        .err_nack(iic_err_nack)
    );

    // ================================================================
    // 10. 板载 LED 状态展示
    //   led[0]: 系统就绪指示 (PLL 锁定且 SDRAM 初始化完成常亮)
    //   led[1]: AT24 EEPROM I2C 读写校验通过指示 (高电平点亮)
    //   led[2]: 转存 Flash 成功指示 (高电平点亮)
    //   led[3]: 校验错误指示 (高电平点亮)
    // ================================================================
    assign led[0] = pll_locked && sdram_init_done;
    assign led[1] = iic_led_flag;
    assign led[2] = status_success;
    assign led[3] = status_error;

endmodule
