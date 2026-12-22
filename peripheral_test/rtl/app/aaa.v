`timescale 1ns / 1ps

module aaa #(
    parameter integer CLK_FREQ = 50_000_000,
    parameter integer UART_BPS = 1_000_000,
    parameter integer H_DISP = 800,
    parameter integer V_DISP = 480,
    parameter [23:0] BASE_ADDR = 24'h000000,
    parameter integer CLK_FREQ_MHZ = 100,
    parameter integer TOTAL_PIXELS = H_DISP * V_DISP,
    parameter integer WAIT_200US_MAX = CLK_FREQ_MHZ * 200,
    parameter [9:0] RD_BURST_LEN = 10'd256
) (
    // 时钟与复位
    input wire sys_clk,
    input wire sys_rst_n,

    // 控制与串口输入
    input wire uart_rxd,

    output reg uart_err_seen,
    output reg rd_underflow_seen,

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
    // 1. PLL 时钟与双时钟域同步复位
    // ================================================================
    wire clk_100m;
    wire clk_100m_shift;
    wire pll_locked;
    wire rst_n_50m;
    wire rst_n_100m;

    pll_100m u_pll_100m (
        .areset(!sys_rst_n),
        .inclk0(sys_clk),
        .c0    (clk_100m),
        .c1    (clk_100m_shift),
        .locked(pll_locked)
    );

    rst_sync u_rst_sync_50m (
        .clk        (sys_clk),
        .async_rst_n(sys_rst_n),
        .ext_en     (pll_locked),
        .sync_rst_n (rst_n_50m)
    );

    rst_sync u_rst_sync_100m (
        .clk        (clk_100m),
        .async_rst_n(sys_rst_n),
        .ext_en     (pll_locked),
        .sync_rst_n (rst_n_100m)
    );

    // ================================================================
    // 2. 串口接收与 16-bit 像素拼装 (50MHz 域)
    // ================================================================
    wire [7:0] rx_data;
    wire       rx_valid;
    wire       rx_frame_err;

    uart_rx #(
        .CLK_FREQ(CLK_FREQ),
        .UART_BPS(UART_BPS),
        .FIFO_EA (8)
    ) u_uart_rx (
        .clk           (sys_clk),
        .rst_n         (rst_n_50m),
        .i_uart_rx     (uart_rxd),
        .o_tready      (1'b1),
        .o_tvalid      (rx_valid),
        .o_tdata       (rx_data),
        .o_frame_error (rx_frame_err),
        .o_parity_error(),
        .o_overflow    ()
    );

    reg [15:0] vram_wr_data;
    reg [ 7:0] hi_byte_buf;
    reg        byte_half;
    reg        vram_wr_en;

    always @(posedge sys_clk or negedge rst_n_50m) begin
        if (!rst_n_50m) begin
            vram_wr_data  <= 16'd0;
            hi_byte_buf   <= 8'd0;
            byte_half     <= 1'b0;
            vram_wr_en    <= 1'b0;  // 什么时候开始写fifo
            uart_err_seen <= 1'b0;
        end else begin
            vram_wr_en <= 1'b0;
            if (rx_valid) begin
                if (rx_frame_err) begin
                    byte_half     <= 1'b0;
                    uart_err_seen <= 1'b1;
                    vram_wr_en    <= 1'b0;
                end else if (!byte_half) begin
                    hi_byte_buf <= rx_data;
                    byte_half   <= 1'b1;
                end else begin
                    vram_wr_data <= {hi_byte_buf, rx_data};
                    byte_half    <= 1'b0;
                    vram_wr_en   <= 1'b1;
                end
            end
        end
    end

    // ================================================================
    // 3. SDRAM 底层物理控制器 (100MHz 域)
    // ================================================================
    wire        init_done;
    reg  [23:0] wr_addr;
    reg  [23:0] rd_addr;
    reg  [19:0] rd_pix_rem;
    reg  [ 9:0] cur_rd_len;
    wire        rw_busy;
    wire        rw_done;
    wire        wr_req;
    wire        rd_req;

    localparam [9:0] WR_BURST_LEN = 10'd4;
    wire        wr_ack;
    wire [15:0] wr_data;
    wire        rd_ack;
    wire [15:0] rd_data;



    sdram_top #(
        .CLK_FREQ_MHZ  (CLK_FREQ_MHZ),
        .WAIT_200US_MAX(WAIT_200US_MAX)
    ) u_sdram_top (
        .ref_clk    (clk_100m),
        .out_clk    (clk_100m_shift),
        .rst_n      (rst_n_100m),
        .init_done  (init_done),
        .rw_busy    (rw_busy),
        .rw_done    (rw_done),
        .wr_req     (wr_req),
        .wr_addr    (wr_addr),
        .wr_ack     (wr_ack),
        .wr_len     (WR_BURST_LEN),
        .wr_data    (wr_data),
        .rd_req     (rd_req),
        .rd_addr    (rd_addr),
        .rd_ack     (rd_ack),
        .rd_len     (cur_rd_len),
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

    // ================================================================
    // 4. 写侧异步 FIFO (50MHz -> 100MHz)
    // ================================================================
    wire       init_done_50m;
    wire       wr_fifo_almost_full;
    wire       wr_fifo_empty;
    wire [8:0] wr_fifo_rdusedw;
    wire       user_wr_full = !init_done_50m || wr_fifo_almost_full;


    localparam [23:0] WR_END_ADDR = BASE_ADDR + TOTAL_PIXELS[23:0] - {14'd0, WR_BURST_LEN};
    localparam [1:0] S_IDLE = 2'd0, S_WRITE = 2'd1, S_READ = 2'd2;

    reg [1:0] state;

    wire can_start = (state == S_IDLE) && init_done && !rw_busy;
    wire can_write = !wr_fifo_empty && (wr_fifo_rdusedw >= WR_BURST_LEN[8:0]);

    assign wr_req = can_start && can_write;
    assign rd_req = 1'b0;

    always @(posedge clk_100m or negedge rst_n_100m) begin
        if (!rst_n_100m) begin
            state      <= S_IDLE;
            wr_addr    <= BASE_ADDR;
            rd_addr    <= BASE_ADDR;
            rd_pix_rem <= TOTAL_PIXELS[19:0];
            cur_rd_len <= RD_BURST_LEN;
        end else begin
            case (state)
                S_IDLE: begin
                    if (wr_req) begin
                        state <= S_WRITE;
                    end
                end

                S_WRITE: begin
                    if (rw_done) begin
                        state   <= S_IDLE;
                        wr_addr <= (wr_addr >= WR_END_ADDR) ? BASE_ADDR : (wr_addr + {14'd0, WR_BURST_LEN});
                    end
                end

                default: state <= S_IDLE;
            endcase
        end
    end


    rst_sync u_init_done_50m (
        .clk        (sys_clk),
        .async_rst_n(rst_n_50m),
        .ext_en     (init_done),
        .sync_rst_n (init_done_50m)
    );

    async_fifo_wrapper #(
        .DATA_WIDTH        (16),
        .FIFO_DEPTH        (512),
        .ADDR_WIDTH        (9),
        .ALMOST_FULL_THRESH(500)
    ) u_wr_fifo (
        .rst_n          (rst_n_100m),
        .wr_clk         (sys_clk),
        .wr_rst_n       (),
        .wr_en          (vram_wr_en && !user_wr_full),
        .wr_data        (vram_wr_data),                 // 串口过来的拼接之后的16位数据
        .wr_full        (),
        .wr_almost_full (wr_fifo_almost_full),
        .wr_usedw       (),
        .wr_burst_ready (),
        .rd_clk         (clk_100m),
        .rd_rst_n       (),
        .rd_en          (wr_ack),
        .rd_data        (wr_data),
        .rd_empty       (wr_fifo_empty),
        .rd_almost_empty(),
        .rd_usedw       (wr_fifo_rdusedw),
        .rd_burst_ready ()
    );

    // ================================================================
    // 5. RGB TFT-LCD 时序驱动 (50MHz 域)
    // ================================================================
    wire        lcd_frame_start;
    wire        lcd_pixel_req;
    wire [15:0] lcd_pixel_data;
    wire        rd_underflow;

    lcd_driver #(
        .H_DISP(H_DISP[10:0]),
        .V_DISP(V_DISP[10:0])
    ) u_lcd_driver (
        .clk        (sys_clk),
        .rst_n      (rst_n_50m),
        .bl_en      (init_done_50m),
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
endmodule
