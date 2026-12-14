"""
FPGA LCD / UART 串口测试脚本（适配 2 字节 RGB565 与 1Mbps 默认波特率）
------------------------------------------------------------
支持测试模式：
  1. cycle : 依次发送 2 字节 RGB565 纯色（白/红/绿/蓝/黄/青/紫/黑），每次发送 2 字节后停留观察
  2. color : 发送指定的 16 位 RGB565 颜色（高字节在前，如 F800 -> F8 00）；加 --stream 可持续发送
  3. proto : 发送当前协议控制帧 55 55 TYPE LEN_H LEN_L CMD DATA... SUM（注意 u_uart_core 默认 115200）
  4. data  : 发送 UART_TYPE_DATA 像素数据包（供后续协议驱动 LCD 联调）

使用示例：
  python scripts/lcd_uart_test.py --list
  python scripts/lcd_uart_test.py --mode cycle
  python scripts/lcd_uart_test.py --mode cycle --stream --duration 1.5
  python scripts/lcd_uart_test.py --mode color --color F800
  python scripts/lcd_uart_test.py --mode color --color 07E0 --stream --duration 2
  python scripts/lcd_uart_test.py --mode proto --baud 115200
"""

import argparse
import sys
import time
import serial
import serial.tools.list_ports

DEFAULT_BAUD = 1000000

# 当前协议定义（对应 rtl/protocol/uart_protocol_def.vh）
UART_TYPE_CMD = 0x00
UART_TYPE_DATA = 0x01
UART_CMD_LED_CTRL = 0x01
UART_CMD_LED_KILL = 0x02

RGB565_PALETTE = [
    (0xFFFF, "纯白 (FF FF)"),
    (0xF800, "纯红 (F8 00)"),
    (0x07E0, "纯绿 (07 E0)"),
    (0x001F, "纯蓝 (00 1F)"),
    (0xFFE0, "纯黄 (FF E0)"),
    (0x07FF, "纯青 (07 FF)"),
    (0xF81F, "纯紫 (F8 1F)"),
    (0x0000, "纯黑 (00 00)"),
]


def hex_str(data: bytes) -> str:
    return " ".join(f"{b:02X}" for b in data)


def rgb565_to_bytes(rgb565: int) -> bytes:
    """大端序 2 字节：{rx_color_byte1(高), rx_color_byte2(低)}"""
    return bytes([(rgb565 >> 8) & 0xFF, rgb565 & 0xFF])


def build_frame(packet_type: int, cmd: int, data: bytes = b"") -> bytes:
    """构造协议帧: 55 55 TYPE LEN_H LEN_L CMD DATA... SUM"""
    payload = bytes([cmd]) + data
    length = len(payload)
    raw_len = 0 if (packet_type == UART_TYPE_DATA and length == 65536) else length
    body = bytes([packet_type, (raw_len >> 8) & 0xFF, raw_len & 0xFF]) + payload
    checksum = sum(body) & 0xFF
    return bytes([0x55, 0x55]) + body + bytes([checksum])


def detect_port(explicit_port: str | None) -> str:
    """优先使用指定串口；未指定时自动匹配 USB-SERIAL/CH340/CP210x/FTDI。"""
    if explicit_port:
        return explicit_port

    ports = list(serial.tools.list_ports.comports())
    for keyword in ("CH340", "USB-SERIAL", "CP210", "FTDI", "USB"):
        for p in ports:
            desc = f"{p.description} {p.hwid}".upper()
            if keyword in desc:
                return p.device

    if ports:
        return ports[0].device

    raise RuntimeError("未检测到可用串口，请检查 USB-TTL 连接或使用 --port 指定。")


def list_ports() -> None:
    ports = list(serial.tools.list_ports.comports())
    if not ports:
        print("未检测到任何串口。")
        return
    print("当前可用串口：")
    for p in ports:
        print(f"  - {p.device}: {p.description}")


def test_send_color(ser: serial.Serial, rgb565: int, stream: bool, duration: float) -> None:
    """发送 2 字节 RGB565 颜色（单次触发或持续高速流）。"""
    pair = rgb565_to_bytes(rgb565)
    if not stream:
        ser.write(pair)
        ser.flush()
        print(f"[COLOR] 已发送 RGB565=0x{rgb565:04X} (HEX: {hex_str(pair)})")
        return

    chunk = pair * 64  # 128 字节（严格偶数，保持高低字节对齐）
    print(f"[STREAM] 持续发送 RGB565=0x{rgb565:04X} ({hex_str(pair)})，持续 {duration:.1f}s ...")
    sent = 0
    t_end = time.monotonic() + duration
    while time.monotonic() < t_end:
        ser.write(chunk)
        sent += len(chunk)
    ser.flush()
    print(f"[STREAM] 发送完成，共 {sent} 字节（{sent // 2} 次 RGB565）。")


def test_color_cycle(ser: serial.Serial, hold_sec: float, rounds: int, stream: bool) -> None:
    """循环发送标准 RGB565 纯色（2 字节大端）。"""
    mode_desc = "持续发流" if stream else "单次发 2B 后停留"
    print(f"[CYCLE] 开始 RGB565 颜色轮询（{mode_desc}），每色 {hold_sec:.1f}s，共 {rounds} 轮（Ctrl+C 停止）")
    for r in range(1, rounds + 1):
        print(f"\n--- 第 {r}/{rounds} 轮 ---")
        for rgb565, label in RGB565_PALETTE:
            pair = rgb565_to_bytes(rgb565)
            print(f"  发送 {hex_str(pair)} -> {label}")
            if not stream:
                ser.write(pair)
                ser.flush()
                time.sleep(hold_sec)
            else:
                chunk = pair * 64
                t_end = time.monotonic() + hold_sec
                while time.monotonic() < t_end:
                    ser.write(chunk)
                ser.flush()


def test_protocol_led(ser: serial.Serial, interval: float) -> None:
    """发送当前 uart_app.v 协议帧验证串口链路（LED_CTRL + LED_kill）。"""
    steps = [
        ("LED = 0001", build_frame(UART_TYPE_CMD, UART_CMD_LED_CTRL, bytes([0x01]))),
        ("LED = 0010", build_frame(UART_TYPE_CMD, UART_CMD_LED_CTRL, bytes([0x02]))),
        ("LED = 0100", build_frame(UART_TYPE_CMD, UART_CMD_LED_CTRL, bytes([0x04]))),
        ("LED = 1000", build_frame(UART_TYPE_CMD, UART_CMD_LED_CTRL, bytes([0x08]))),
        ("LED_kill (1111)", build_frame(UART_TYPE_CMD, UART_CMD_LED_KILL)),
        ("LED = 0101", build_frame(UART_TYPE_CMD, UART_CMD_LED_CTRL, bytes([0x05]))),
    ]
    print("[PROTO] 开始发送协议控制帧（注意：app.v 中 u_uart_core 默认 115200）：")
    for desc, frame in steps:
        ser.write(frame)
        ser.flush()
        print(f"  发送 {desc:<16} | HEX: {hex_str(frame)}")
        time.sleep(interval)


def test_data_frame(ser: serial.Serial, cmd: int, rgb565: int, pixels: int) -> None:
    """发送一帧 UART_TYPE_DATA 像素数据包（大端 RGB565），供后续协议驱动 LCD 联调用。"""
    pix_bytes = rgb565_to_bytes(rgb565) * pixels
    frame = build_frame(UART_TYPE_DATA, cmd, pix_bytes)
    ser.write(frame)
    ser.flush()
    preview = hex_str(frame[:16]) + (" ..." if len(frame) > 16 else "")
    print(f"[DATA] 已发送 TYPE=0x01 CMD=0x{cmd:02X}，{pixels} 像素 (RGB565=0x{rgb565:04X})，总帧长 {len(frame)}B")
    print(f"       帧头预览: {preview}")


def interactive_shell(ser: serial.Serial) -> None:
    """交互菜单模式。"""
    print("\n进入交互测试模式，输入命令编号：")
    print("  1 - RGB565 2 字节纯色轮询（单次发 2B 停留观察）")
    print("  2 - RGB565 2 字节纯色轮询（持续发流压力测试）")
    print("  3 - 发送指定 RGB565 颜色（2 字节，如 F800 / 07E0 / 001F / FFFF）")
    print("  4 - 协议 LED 测试（需以 --baud 115200 启动）")
    print("  5 - 发送 UART_TYPE_DATA RGB565 数据帧")
    print("  6 - 发送自定义 HEX（空格分隔，如 F8 00）")
    print("  q - 退出")

    while True:
        choice = input("\n选择> ").strip().lower()
        if choice == "q":
            break
        elif choice == "1":
            test_color_cycle(ser, hold_sec=1.2, rounds=2, stream=False)
        elif choice == "2":
            test_color_cycle(ser, hold_sec=1.2, rounds=1, stream=True)
        elif choice == "3":
            col_s = input("输入 RGB565 HEX (默认 F800 红): ").strip() or "F800"
            test_send_color(ser, int(col_s, 16) & 0xFFFF, stream=False, duration=0.0)
        elif choice == "4":
            test_protocol_led(ser, interval=0.5)
        elif choice == "5":
            cmd_s = input("CMD HEX (默认 01): ").strip() or "01"
            col_s = input("RGB565 HEX (默认 F800 红): ").strip() or "F800"
            cnt_s = input("像素数 (默认 128): ").strip() or "128"
            test_data_frame(ser, int(cmd_s, 16) & 0xFF, int(col_s, 16) & 0xFFFF, int(cnt_s))
        elif choice == "6":
            raw_s = input("HEX 字节流: ").strip()
            if raw_s:
                data = bytes(int(tok, 16) for tok in raw_s.split())
                ser.write(data)
                ser.flush()
                print(f"  已发送 ({len(data)}B): {hex_str(data)}")
        else:
            print("无效选项，请输入 1~6 或 q。")


def main() -> None:
    parser = argparse.ArgumentParser(description="FPGA LCD / UART 串口测试脚本 (RGB565 2B)")
    parser.add_argument("--list", action="store_true", help="列出本机所有可用串口")
    parser.add_argument("--port", default=None, help="串口号，例如 COM5（默认自动探测 CH340）")
    parser.add_argument("--baud", type=int, default=DEFAULT_BAUD, help=f"波特率（默认 {DEFAULT_BAUD}）")
    parser.add_argument(
        "--mode",
        choices=["interactive", "cycle", "color", "proto", "data"],
        default="interactive",
        help="测试模式（默认 interactive 交互菜单）",
    )
    parser.add_argument("--color", default="F800", help="color/data 模式的 RGB565 颜色 HEX（默认 F800）")
    parser.add_argument("--stream", action="store_true", help="cycle/color 模式下改为持续高速发流（默认单次发 2B）")
    parser.add_argument("--duration", type=float, default=1.5, help="cycle 每色停留/发流秒数，或 color --stream 持续秒数")
    parser.add_argument("--rounds", type=int, default=2, help="cycle 模式轮数（默认 2）")
    parser.add_argument("--cmd", default="01", help="data 模式 CMD 字节 HEX（默认 01）")
    parser.add_argument("--pixels", type=int, default=128, help="data 模式像素数量（默认 128）")
    args = parser.parse_args()

    if args.list:
        list_ports()
        return

    try:
        port = detect_port(args.port)
    except RuntimeError as e:
        print(f"[错误] {e}")
        sys.exit(1)

    print(f"正在打开串口 {port} @ {args.baud} 8N1 ...")
    try:
        ser = serial.Serial(
            port=port,
            baudrate=args.baud,
            bytesize=serial.EIGHTBITS,
            parity=serial.PARITY_NONE,
            stopbits=serial.STOPBITS_ONE,
            timeout=0.3,
        )
    except serial.SerialException as e:
        print(f"[错误] 无法打开串口 {port}: {e}")
        print("提示：请先在串口助手中关闭该端口，避免端口占用。")
        list_ports()
        sys.exit(1)

    try:
        with ser:
            print(f"串口 {port} 打开成功。")
            if args.mode == "interactive":
                interactive_shell(ser)
            elif args.mode == "cycle":
                test_color_cycle(ser, hold_sec=args.duration, rounds=args.rounds, stream=args.stream)
            elif args.mode == "color":
                test_send_color(ser, int(args.color, 16) & 0xFFFF, stream=args.stream, duration=args.duration)
            elif args.mode == "proto":
                test_protocol_led(ser, interval=0.5)
            elif args.mode == "data":
                test_data_frame(ser, int(args.cmd, 16) & 0xFF, int(args.color, 16) & 0xFFFF, args.pixels)
    except KeyboardInterrupt:
        print("\n已手动停止发送。")


if __name__ == "__main__":
    main()
