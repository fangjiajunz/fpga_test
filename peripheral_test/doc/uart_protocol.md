# UART 帧与命令

本说明适用于 `top → app → uart_core → decode → uart_app`。Quartus 工程当前顶层为 `top`。串口默认 115200、8N1，按十六进制字节发送。

```text
55 55 | TYPE | LEN_H LEN_L | CMD DATA... | SUM
```

- LEN 为大端载荷字节数，包含 CMD。SUM 为 TYPE 到载荷末字节的累加和低 8 位。
- TYPE 00 为控制帧，LEN 为 1 到 8。TYPE 01 为数据帧，长度字段 0000 代表 65536 字节。
- `decode` 在收到合法长度时产生 `packet_start`，按索引输出包含 CMD 的载荷。只有 `packet_done` 表示校验成功。帧错误、接收溢出、类型或长度非法、校验失败、字节间超时（默认 100 ms）触发 `packet_error`。
- `uart_app` 按 TYPE 和载荷首字节 CMD 分发。未知组合或参数长度错误触发 `cmd_error`。目前没有数据帧处理业务，UART TX 保持空闲。

## LED 控制

TYPE 00、CMD 01、LEN 0002。参数低四位直接输出到 LED。发送 `55 55 00 00 02 01 05 08` 显示 0101，发送 `55 55 00 00 02 01 0F 12` 显示 1111。按 key[0] 恢复系统状态显示。

原单字节 LED 帧、Flash 转存、按键回读及字节回显均不适用于本链路。旧版串口脚本中的回显和 Flash 测试不能用于验收。

## 添加业务

在 `rtl/protocol/uart_protocol_def.vh` 定义命令号，在 `rtl/app/uart_app.v` 增加对应的参数暂存和分发分支，校验成功后再提交。增加现有类型下的命令不需要修改解帧器。若新增 TYPE，同时在 `decode.v` 明确合法类型和长度编码。

在 peripheral_test 下执行以下命令可独立验证协议和分发。

```powershell
iverilog -g2012 -Irtl/protocol -s tb_uart_dispatch -o "$env:TEMP/uart_dispatch.vvp" rtl/protocol/decode.v rtl/app/uart_app.v sim/tb_uart_dispatch.v
vvp "$env:TEMP/uart_dispatch.vvp"
```
