`timescale 1ns / 1ps

// W9825G6KH-6，BL=1。接口均在 ref_clk 域，按 16 位字寻址。
// 命令可提前排队，读写均按命令顺序交付。读、写通道只在 valid && ready 时传输。
module sdram_top #(
    parameter integer CLK_FREQ_MHZ   = 100,
    parameter integer WAIT_200US_MAX = CLK_FREQ_MHZ * 200,
    parameter integer TRCD_CLK       = (15 * CLK_FREQ_MHZ + 999) / 1000,
    parameter integer TCL_CLK        = 3,
    parameter integer TRP_CLK        = (15 * CLK_FREQ_MHZ + 999) / 1000,
    parameter integer TRC_CLK        = (60 * CLK_FREQ_MHZ + 999) / 1000,
    parameter integer TWR_CLK        = 2,
    parameter integer TRAS_CLK       = (42 * CLK_FREQ_MHZ + 999) / 1000
) (
    input  wire        ref_clk,
    input  wire        out_clk,
    input  wire        rst_n,

    input  wire        cmd_valid,
    output wire        cmd_ready,  // 命令队列有空间，不表示空闲
    input  wire        cmd_wr,
    input  wire [23:0] cmd_addr,
    input  wire [ 9:0] cmd_len,    // 1~1023 字，允许跨行、跨 Bank，不得超过芯片末地址
    input  wire        wr_valid,
    output wire        wr_ready,   // 只为已受理的写请求接收数据
    input  wire [15:0] wr_data,
    input  wire [ 1:0] wr_strb,    // 高有效，位 0 对应低字节
    output wire        rd_valid,
    input  wire        rd_ready,
    output wire [15:0] rd_data,
    output wire        rd_last,
    output wire        wr_done,    // 请求末字写恢复完成
    output wire        rw_busy,    // 有未完成的用户请求，空闲时可保留开行
    output wire        rw_done,    // 本拍写完成或读末字握手，允许连续多拍
    output wire        init_done,

    // 外部 SDRAM 芯片物理引脚
    output wire        sdram_clk,   // SDRAM 芯片时钟引脚
    output wire        sdram_cke,   // SDRAM 时钟使能
    output wire        sdram_cs_n,  // SDRAM 片选
    output wire        sdram_ras_n, // SDRAM 行有效
    output wire        sdram_cas_n, // SDRAM 列有效
    output wire        sdram_we_n,  // SDRAM 写有效
    output wire [ 1:0] sdram_ba,    // SDRAM Bank 地址
    output wire [12:0] sdram_addr,  // SDRAM 行/列地址
    output wire [ 1:0] sdram_dqm,   // SDRAM 数据掩码
    inout  wire [15:0] sdram_data   // SDRAM 双向数据线
);

    wire [3:0] init_cmd, phy_cmd;
    wire [12:0] init_addr, phy_addr;
    wire [1:0] init_ba, init_dqm, phy_ba, phy_dqm, phy_wr_strb;
    wire init_cke, phy_cke, phy_data_out_en;
    wire ref_req, ref_ack;
    wire [23:0] req_addr;
    wire want_read, want_write, rd_inflight, issue_read, issue_write;
    wire [15:0] phy_wr_data, phy_rd_data;
    assign sdram_clk = out_clk;

    // 给最迟一条列命令的读流水线排空、写恢复和关行留足提前量。
    localparam integer REF_MARGIN = TRC_CLK + TRAS_CLK + TRP_CLK + TWR_CLK + TCL_CLK + 4;
    // synthesis translate_off
    initial begin
        if (WAIT_200US_MAX < 1 || WAIT_200US_MAX > 65535 || TCL_CLK < 2 || TCL_CLK > 3 ||
            TRCD_CLK < 1 || TRP_CLK < 1 ||
            TRC_CLK < 1 || TWR_CLK < 2 || TRAS_CLK < 1 || TRCD_CLK > 15 ||
            TRP_CLK > 15 || TRC_CLK > 15 || TRAS_CLK > 15 || TWR_CLK > 15)
            $fatal(1, "Unsupported SDRAM timing parameters");
    end
    // synthesis translate_on

    sdram_init #(
        .CLK_FREQ_MHZ(CLK_FREQ_MHZ), .WAIT_200US_MAX(WAIT_200US_MAX),
        .TRP_CLK(TRP_CLK), .TRC_CLK(TRC_CLK), .TRSC_CLK(6), .CAS_LATENCY(TCL_CLK)
    ) u_sdram_init (
        .clk(ref_clk), .rst_n(rst_n), .init_done(init_done),
        .init_cmd(init_cmd), .init_addr(init_addr), .init_ba(init_ba),
        .init_cke(init_cke), .init_dqm(init_dqm)
    );

    sdram_refresh #(
        .CLK_FREQ_MHZ(CLK_FREQ_MHZ), .REF_MARGIN_CLK(REF_MARGIN)
    ) u_sdram_refresh (
        .clk(ref_clk), .rst_n(rst_n), .init_done(init_done),
        .ref_req(ref_req), .ref_ack(ref_ack)
    );

    sdram_rw_ctrl #(.TCL_CLK(TCL_CLK), .TWR_CLK(TWR_CLK)) u_sdram_rw_ctrl (
        .clk(ref_clk), .rst_n(rst_n), .init_done(init_done),
        .cmd_valid(cmd_valid), .cmd_ready(cmd_ready), .cmd_wr(cmd_wr),
        .cmd_addr(cmd_addr), .cmd_len(cmd_len),
        .wr_valid(wr_valid), .wr_ready(wr_ready), .wr_data(wr_data), .wr_strb(wr_strb),
        .rd_valid(rd_valid), .rd_ready(rd_ready), .rd_data(rd_data), .rd_last(rd_last),
        .wr_done(wr_done), .rw_busy(rw_busy), .rw_done(rw_done),
        .req_addr(req_addr), .want_read(want_read), .want_write(want_write),
        .rd_inflight(rd_inflight), .issue_read(issue_read), .issue_write(issue_write),
        .phy_wr_data(phy_wr_data), .phy_wr_strb(phy_wr_strb), .phy_rd_data(phy_rd_data)
    );

    sdram_arbiter #(
        .TRCD_CLK(TRCD_CLK), .TRP_CLK(TRP_CLK), .TRC_CLK(TRC_CLK),
        .TRAS_CLK(TRAS_CLK), .TWR_CLK(TWR_CLK)
    ) u_sdram_arbiter (
        .clk(ref_clk), .rst_n(rst_n), .init_done(init_done),
        .init_cmd(init_cmd), .init_addr(init_addr), .init_ba(init_ba),
        .init_cke(init_cke), .init_dqm(init_dqm),
        .ref_req(ref_req), .ref_ack(ref_ack),
        .req_addr(req_addr), .want_read(want_read), .want_write(want_write),
        .wr_strb(phy_wr_strb), .rd_inflight(rd_inflight),
        .issue_read(issue_read), .issue_write(issue_write),
        .phy_cmd(phy_cmd), .phy_addr(phy_addr), .phy_ba(phy_ba),
        .phy_cke(phy_cke), .phy_dqm(phy_dqm), .phy_data_out_en(phy_data_out_en)
    );

    sdram_phy u_sdram_phy (
        .clk            (ref_clk),
        .rst_n          (rst_n),
        .phy_cmd        (phy_cmd),
        .phy_addr       (phy_addr),
        .phy_ba         (phy_ba),
        .phy_cke        (phy_cke),
        .phy_dqm        (phy_dqm),
        .phy_data_out_en(phy_data_out_en),
        .wr_data        (phy_wr_data),
        .rd_data        (phy_rd_data),
        // 外部芯片引脚
        .sdram_cke      (sdram_cke),
        .sdram_cs_n     (sdram_cs_n),
        .sdram_ras_n    (sdram_ras_n),
        .sdram_cas_n    (sdram_cas_n),
        .sdram_we_n     (sdram_we_n),
        .sdram_ba       (sdram_ba),
        .sdram_addr     (sdram_addr),
        .sdram_dqm      (sdram_dqm),
        .sdram_data     (sdram_data)
    );

endmodule
