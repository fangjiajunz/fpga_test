`timescale 1ns / 1ps

// ==============================================================================
// 模块名称 : top
// 模块功能 : 板级芯片外壳顶层 (Chip / Board Shell)
//   1. 声明与 QSF 引脚约束一一对应的物理芯片引脚
//   2. 例化时钟与复位等底层硬件基础设施 (pll_100m / rst_sync)
//   3. 例化唯一的应用业务核心模块 u_app
// ==============================================================================

module top #(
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

    // IIC 总线物理引脚 (EEPROM AT24)
    inout  wire iic_scl,
    inout  wire iic_sda,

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
    inout  wire [15:0] sdram_data,   // SDRAM 双向数据总线

    // RGB TFT-LCD 物理引脚
    output wire        lcd_bl,       // LCD 背光控制
    output wire        lcd_clk,      // LCD 像素时钟
    output wire        lcd_rst,      // LCD 复位 (低有效)
    output wire        lcd_de,       // LCD 数据使能
    output wire        lcd_hs,       // LCD 行同步
    output wire        lcd_vs,       // LCD 场同步
    output wire [15:0] lcd_rgb       // LCD RGB565 数据
);

    // ================================================================
    // 1. PLL 时钟与复位同步管理
    //    说明: u_pll_100m 保持在顶层，确保与 system.sdc 中时钟组约束路径一致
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
    // 2. 应用业务核心层
    // ================================================================
    app #(
        .UART_BPS(UART_BPS),
        .CLK_FREQ(CLK_FREQ)
    ) u_app (
        .sys_clk       (sys_clk),
        .rst_n_sys     (rst_n_sys),
        .clk_100m      (clk_100m),
        .clk_100m_shift(clk_100m_shift),
        .rst_n_100m    (rst_n_100m),
        .pll_locked    (pll_locked),

        .uart_rxd      (uart_rxd),
        .uart_txd      (uart_txd),

        .led           (led),
        .key           (key),

        .spi_cs_n      (spi_cs_n),
        .spi_sclk      (spi_sclk),
        .spi_mosi      (spi_mosi),
        .spi_miso      (spi_miso),

        .iic_scl       (iic_scl),
        .iic_sda       (iic_sda),

        .sdram_clk     (sdram_clk),
        .sdram_cke     (sdram_cke),
        .sdram_cs_n    (sdram_cs_n),
        .sdram_ras_n   (sdram_ras_n),
        .sdram_cas_n   (sdram_cas_n),
        .sdram_we_n    (sdram_we_n),
        .sdram_ba      (sdram_ba),
        .sdram_addr    (sdram_addr),
        .sdram_dqm     (sdram_dqm),
        .sdram_data    (sdram_data),

        .lcd_bl        (lcd_bl),
        .lcd_clk       (lcd_clk),
        .lcd_rst       (lcd_rst),
        .lcd_de        (lcd_de),
        .lcd_hs        (lcd_hs),
        .lcd_vs        (lcd_vs),
        .lcd_rgb       (lcd_rgb)
    );

endmodule
