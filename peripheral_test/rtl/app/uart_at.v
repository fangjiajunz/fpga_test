module uart_at #(
    parameter UART_BPS = 115200,
    parameter CLK_FREQ = 50_000_000,
    parameter I2C_FREQ = 100_000
) (
    input  wire       sys_clk,
    input  wire       rst_n_sys,
    input  wire       uart_rxd,
    output wire       uart_txd,
    inout  wire       iic_scl,
    inout  wire       iic_sda,
    output wire [3:0] led,
    input  wire [3:0] key
);
    // ================= 1. 参数与信号统一前置声明 =================
    localparam [2:0] S_HEAD1 = 3'd0;  // 等待第 1 个 8'hAA
    localparam [2:0] S_HEAD2 = 3'd1;  // 等待第 2 个 8'hAA
    localparam [2:0] S_CMD = 3'd2;  // 等待命令字节 (0xCC 写 / 0x55 读)
    localparam [2:0] S_WR_ADDR_H = 3'd3;  // 写命令：接收高字节地址
    localparam [2:0] S_WR_ADDR_L = 3'd4;  // 写命令：接收低字节地址
    localparam [2:0] S_WR_DATA = 3'd5;  // 写命令：接收写入数据
    localparam [2:0] S_RD_ADDR_H = 3'd6;  // 读命令：接收高字节地址
    localparam [2:0] S_RD_ADDR_L = 3'd7;  // 读命令：接收低字节地址

    // UART 信号
    wire [ 7:0] uart_rx_data;
    wire        uart_rx_valid;
    wire [ 7:0] uart_tx_data;
    wire        uart_tx_wrreq;
    wire        uart_tx_full;

    // 帧解析状态机信号 (四段式)
    reg  [ 2:0] state_c;
    reg  [ 2:0] state_n;

    wire        head1_to_head2;
    wire        head2_to_cmd;
    wire        head2_to_head1;
    wire        cmd_to_wr;
    wire        cmd_to_rd;
    wire        cmd_to_head1;
    wire        wr_addr_h_done;
    wire        wr_addr_l_done;
    wire        wr_data_done;
    wire        rd_addr_h_done;
    wire        rd_addr_l_done;

    // AT24 驱动信号
    reg         at24_wr_en;
    reg  [ 7:0] at24_wr_din;
    reg  [15:0] at24_wr_addr;
    reg         at24_rd_en;
    reg  [15:0] at24_rd_addr;
    wire [ 7:0] at24_rd_dout;
    wire        at24_rd_valid;
    wire        at24_busy;
    wire        at24_done;
    wire        at24_err_nack;


    assign uart_tx_data  = at24_rd_dout;
    assign uart_tx_wrreq = at24_rd_valid & ~uart_tx_full;
    assign led           = {1'b0, at24_err_nack, at24_done, at24_busy};  // 顺便用 LED 指示状态


    // ================= 2. 第一段：现态寄存 (时序逻辑) =================
    always @(posedge sys_clk or negedge rst_n_sys) begin
        if (!rst_n_sys) begin
            state_c <= S_HEAD1;
        end else begin
            state_c <= state_n;
        end
    end


    // ================= 3. 第二段：状态转移条件 (组合逻辑) =================
    assign head1_to_head2 = (state_c == S_HEAD1) && uart_rx_valid && (uart_rx_data == 8'hAA);
    assign head2_to_cmd   = (state_c == S_HEAD2) && uart_rx_valid && (uart_rx_data == 8'hAA);
    assign head2_to_head1 = (state_c == S_HEAD2) && uart_rx_valid && (uart_rx_data != 8'hAA);
    assign cmd_to_wr      = (state_c == S_CMD) && uart_rx_valid && (uart_rx_data == 8'hCC);
    assign cmd_to_rd      = (state_c == S_CMD) && uart_rx_valid && (uart_rx_data == 8'h55);
    assign cmd_to_head1   = (state_c == S_CMD) && uart_rx_valid && (uart_rx_data != 8'hCC) && (uart_rx_data != 8'h55);
    assign wr_addr_h_done = (state_c == S_WR_ADDR_H) && uart_rx_valid;
    assign wr_addr_l_done = (state_c == S_WR_ADDR_L) && uart_rx_valid;
    assign wr_data_done   = (state_c == S_WR_DATA) && uart_rx_valid;
    assign rd_addr_h_done = (state_c == S_RD_ADDR_H) && uart_rx_valid;
    assign rd_addr_l_done = (state_c == S_RD_ADDR_L) && uart_rx_valid;


    // ================= 4. 第三段：次态译码 (组合逻辑) =================
    always @(*) begin
        state_n = state_c;

        case (state_c)
            S_HEAD1: begin
                if (head1_to_head2) begin
                    state_n = S_HEAD2;
                end
            end

            S_HEAD2: begin
                if (head2_to_cmd) begin
                    state_n = S_CMD;
                end else if (head2_to_head1) begin
                    state_n = S_HEAD1;
                end
            end

            S_CMD: begin
                if (cmd_to_wr) begin
                    state_n = S_WR_ADDR_H;
                end else if (cmd_to_rd) begin
                    state_n = S_RD_ADDR_H;
                end else if (cmd_to_head1) begin
                    state_n = S_HEAD1;
                end
            end

            S_WR_ADDR_H: begin
                if (wr_addr_h_done) begin
                    state_n = S_WR_ADDR_L;
                end
            end

            S_WR_ADDR_L: begin
                if (wr_addr_l_done) begin
                    state_n = S_WR_DATA;
                end
            end

            S_WR_DATA: begin
                if (wr_data_done) begin
                    state_n = S_HEAD1;
                end
            end

            S_RD_ADDR_H: begin
                if (rd_addr_h_done) begin
                    state_n = S_RD_ADDR_L;
                end
            end

            S_RD_ADDR_L: begin
                if (rd_addr_l_done) begin
                    state_n = S_HEAD1;
                end
            end

            default: begin
                state_n = S_HEAD1;
            end
        endcase
    end


    // ================= 5. 第四段：输出与数据通路 (时序逻辑) =================
    always @(posedge sys_clk or negedge rst_n_sys) begin
        if (!rst_n_sys) begin
            at24_wr_addr <= 16'd0;
            at24_wr_din  <= 8'd0;
            at24_wr_en   <= 1'b0;
            at24_rd_addr <= 16'd0;
            at24_rd_en   <= 1'b0;
        end else begin
            at24_wr_en <= wr_data_done;
            at24_rd_en <= rd_addr_l_done;

            if (wr_addr_h_done) at24_wr_addr[15:8] <= uart_rx_data;
            if (wr_addr_l_done) at24_wr_addr[7:0] <= uart_rx_data;
            if (wr_data_done) at24_wr_din <= uart_rx_data;

            if (rd_addr_h_done) at24_rd_addr[15:8] <= uart_rx_data;
            if (rd_addr_l_done) at24_rd_addr[7:0] <= uart_rx_data;
        end
    end


    // ================= 6. 子模块例化 =================
    uart_core #(
        .UART_BPS(UART_BPS),
        .CLK_FREQ(CLK_FREQ)
    ) u_uart_core (
        .clk             (sys_clk),
        .rst_n           (rst_n_sys),
        .rxd             (uart_rxd),
        .txd             (uart_txd),
        .rx_data         (uart_rx_data),
        .rx_valid        (uart_rx_valid),
        .rx_empty        (),
        .rx_full         (),
        .rx_overflow     (),
        .rx_frame_error  (),
        .rx_overflow_clr (1'b0),
        .rx_frame_err_clr(1'b0),
        .tx_data         (uart_tx_data),
        .tx_wrreq        (uart_tx_wrreq),
        .tx_full         (uart_tx_full)
    );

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
        .wr_en   (at24_wr_en),
        .wr_addr (at24_wr_addr),
        .wr_din  (at24_wr_din),
        .rd_en   (at24_rd_en),
        .rd_addr (at24_rd_addr),
        .rd_dout (at24_rd_dout),
        .rd_valid(at24_rd_valid),
        .busy    (at24_busy),
        .done    (at24_done),
        .err_nack(at24_err_nack)
    );

endmodule
