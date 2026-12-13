`ifndef UART_PROTOCOL_DEF_VH
`define UART_PROTOCOL_DEF_VH

        // 帧格式 55 55 TYPE LEN_H LEN_L CMD DATA... SUM，LEN 包含 CMD。
`define UART_TYPE_CMD  8'h00
`define UART_TYPE_DATA 8'h01

        // 命令号仅由应用分发层解释。
`define UART_CMD_LED_CTRL 8'h01
`define UART_CMD_LED_kill 8'h02
`endif
