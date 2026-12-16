`timescale 1ns / 1ps

// ==============================================================================
// 模块名称 : app
// 模块功能 : 应用业务编排核心 (Application Core)
//   1. 接收 top.v 提供的干净同步时钟与同步释放复位
//   2. UART 字节流由 decode 解帧，uart_app 按 TYPE + CMD 分发
//   3. 保留 SDRAM 初始化和系统状态显示
// ==============================================================================

module app #(
    parameter UART_BPS = 115200,
    parameter CLK_FREQ = 50_000_000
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

    // 预留 I2C 总线引脚
    inout wire iic_scl,
    inout wire iic_sda,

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
    inout  wire [15:0] sdram_data,

    // RGB TFT-LCD 物理接口
    output wire        lcd_bl,
    output wire        lcd_clk,
    output wire        lcd_rst,
    output wire        lcd_de,
    output wire        lcd_hs,
    output wire        lcd_vs,
    output wire [15:0] lcd_rgb
);

    // ================================================================
    // 1. 板载按键消抖
    // key[0]: 恢复系统状态显示
    // key[1]: 复位显存写地址与半像素对齐状态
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
    wire       uart_overflow;
    wire       uart_frame_error;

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
        .rx_overflow     (uart_overflow),
        .rx_frame_error  (uart_frame_error),
        .rx_overflow_clr (uart_overflow),
        .rx_frame_err_clr(uart_frame_error),

        .tx_data (8'd0),
        .tx_wrreq(1'b0),
        .tx_full ()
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
    wire        packet_start;

    decode #(
        .CLK_FREQ(CLK_FREQ)
    ) u_decode (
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
        .packet_start  (packet_start),
        .in_error      (uart_overflow || uart_frame_error)
    );

    // ================================================================
    // 4. 应用层命令分发
    // ================================================================
    wire [3:0] app_led;
    wire       led_update;
    wire       cmd_error;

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
        .packet_start  (packet_start),
        .cmd_error     (cmd_error),
        .led_update    (led_update),
        .led           (app_led)
    );

    // ================================================================
    // 5. 串口接收 16-bit RGB565 像素 (1000000bps) -> SDRAM 单缓冲显存 -> LCD 刷屏
    // ================================================================
    wire [7:0] lcd_uart_data;
    wire       lcd_uart_valid;
    wire       lcd_uart_frame_err;

    uart_rx #(
        .CLK_FREQ(CLK_FREQ),
        .UART_BPS(1000000),
        .FIFO_EA (8)
    ) u_lcd_uart_rx (
        .clk           (sys_clk),
        .rst_n         (rst_n_sys),
        .i_uart_rx     (uart_rxd),
        .o_tready      (1'b1),
        .o_tvalid      (lcd_uart_valid),
        .o_tdata       (lcd_uart_data),
        .o_frame_error (lcd_uart_frame_err),
        .o_parity_error(),
        .o_overflow    ()
    );

    reg        vram_wr_en;
    reg [15:0] vram_wr_data;
    reg [ 7:0] vram_hi_buf;
    reg        vram_byte_half;
    reg        lcd_uart_err_seen;

    wire       sdram_init_done;
    wire       vram_wr_full;
    wire       vram_rd_underflow;

    always @(posedge sys_clk or negedge rst_n_sys) begin
        if (!rst_n_sys) begin
            vram_wr_en        <= 1'b0;
            vram_wr_data      <= 16'd0;
            vram_hi_buf       <= 8'd0;
            vram_byte_half    <= 1'b0;
            lcd_uart_err_seen <= 1'b0;
        end else begin
            vram_wr_en <= 1'b0;
            if (btn_edge_1) begin
                vram_byte_half    <= 1'b0;
                lcd_uart_err_seen <= 1'b0;
            end else if (lcd_uart_valid) begin
                if (lcd_uart_frame_err) begin
                    vram_byte_half    <= 1'b0;
                    lcd_uart_err_seen <= 1'b1;
                end else if (!vram_byte_half) begin
                    vram_hi_buf    <= lcd_uart_data;
                    vram_byte_half <= 1'b1;
                end else begin
                    vram_wr_data   <= {vram_hi_buf, lcd_uart_data};
                    vram_wr_en     <= 1'b1;
                    vram_byte_half <= 1'b0;
                end
            end
        end
    end

    wire        lcd_frame_start;
    wire        lcd_pixel_req;
    wire [15:0] lcd_pixel_data;

    sdram_vram_top u_sdram_vram_top (
        .ref_clk     (clk_100m),
        .out_clk     (clk_100m_shift),
        .rst_n       (rst_n_100m),
        .init_done   (sdram_init_done),
        .user_wr_clk (sys_clk),
        .user_wr_en  (vram_wr_en),
        .user_wr_data(vram_wr_data),
        .user_wr_sof (btn_edge_1),
        .user_wr_full(vram_wr_full),
        .user_rd_clk (sys_clk),
        .frame_start (lcd_frame_start),
        .pixel_req   (lcd_pixel_req),
        .pixel_data  (lcd_pixel_data),
        .rd_underflow(vram_rd_underflow),
        .sdram_clk   (sdram_clk),
        .sdram_cke   (sdram_cke),
        .sdram_cs_n  (sdram_cs_n),
        .sdram_ras_n (sdram_ras_n),
        .sdram_cas_n (sdram_cas_n),
        .sdram_we_n  (sdram_we_n),
        .sdram_ba    (sdram_ba),
        .sdram_addr  (sdram_addr),
        .sdram_dqm   (sdram_dqm),
        .sdram_data  (sdram_data)
    );

    // ================================================================
    // 6. RGB TFT-LCD 显存刷屏驱动
    // ================================================================
    lcd_driver u_lcd_driver (
        .clk        (sys_clk),
        .rst_n      (rst_n_sys),
        .bl_en      (sdram_init_done),
        .frame_start(lcd_frame_start),
        .pixel_req  (lcd_pixel_req),
        .pixel_x    (),
        .pixel_y    (),
        .pixel_data (lcd_pixel_data),
        .lcd_bl     (lcd_bl),
        .lcd_clk    (lcd_clk),
        .lcd_rst    (lcd_rst),
        .lcd_de     (lcd_de),
        .lcd_hs     (lcd_hs),
        .lcd_vs     (lcd_vs),
        .lcd_rgb    (lcd_rgb)
    );

    // ================================================================
    // 7. Flash 未使用，保持片选无效，SPI 时钟空闲。
    assign spi_cs_n = 1'b1;
    assign spi_sclk = 1'b0;
    assign spi_mosi = 1'b0;

    // ================================================================
    // 预留 I2C 接口，释放两条总线。
    assign iic_scl = 1'bz;
    assign iic_sda = 1'bz;

    // ================================================================
    // 8. 上电显示系统状态。有效 LED 命令接管显示，key[0] 恢复状态显示。
    reg show_uart_led;
    reg uart_error;
    always @(posedge sys_clk or negedge rst_n_sys) begin
        if (!rst_n_sys) begin
            show_uart_led <= 0;
            uart_error    <= 0;
        end else begin
            if (btn_edge_0) show_uart_led <= 0;
            else if (led_update) show_uart_led <= 1;

            if (packet_error || cmd_error) uart_error <= 1;
            else if (led_update || btn_edge_0) uart_error <= 0;
        end
    end

    reg vram_underflow_seen;
    always @(posedge sys_clk or negedge rst_n_sys) begin
        if (!rst_n_sys) vram_underflow_seen <= 1'b0;
        else if (btn_edge_1) vram_underflow_seen <= 1'b0;
        else if (vram_rd_underflow) vram_underflow_seen <= 1'b1;
    end

    assign led = show_uart_led ? app_led : {uart_error, lcd_uart_err_seen, vram_underflow_seen, pll_locked && sdram_init_done};
endmodule
