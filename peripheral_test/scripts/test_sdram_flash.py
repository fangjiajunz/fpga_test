"""
SDRAM 缓存与 Flash 固化回读测试脚本
--------------------------------------------------------------------------------
功能说明：
1. 向 FPGA 串口发送数据帧（类型 0x01）：
   [55 55 55] + [01] + [长度高] + [长度低] + [子命令(1B)] + [Flash地址(3B)] + [数据载荷(NB)] + [校验和]
2. FPGA 内部行为：
   - 接收数据流实时存入 SDRAM（经由 sdram_test_self 读写分离模块）
   - 帧尾校验通过后，自动擦除 Flash 扇区并将 SDRAM 中的数据写入 Flash
3. 按下板载 key[1] 或通过本脚本监听：
   - FPGA 读出 Flash 中的数据并由串口回传 4 字节
   - 脚本核对回传数据与最初发送的是否完全一致
"""

import sys
import time
import serial
import serial.tools.list_ports

DEFAULT_PORT = "COM3"
DEFAULT_BAUD = 115200


def build_frame(packet_type: int, subcmd: int, flash_addr: int, data_payload: bytes, force_bad_checksum: bool = False) -> bytes:
    # 负载由 1 字节子命令 + 3 字节 Flash 地址 + 数据载荷组成
    addr_bytes = [
        (flash_addr >> 16) & 0xFF,
        (flash_addr >> 8) & 0xFF,
        flash_addr & 0xFF
    ]
    payload = bytes([subcmd] + addr_bytes) + data_payload
    
    length = len(payload)
    len_h = (length >> 8) & 0xFF
    len_l = length & 0xFF

    body = bytes([packet_type, len_h, len_l]) + payload
    checksum = sum(body) & 0xFF
    if force_bad_checksum:
        checksum = (checksum + 1) & 0xFF  # 注入错误校验和

    return bytes([0x55, 0x55, 0x55]) + body + bytes([checksum])


def hex_str(data: bytes) -> str:
    return " ".join(f"{b:02X}" for b in data)


def main():
    port = sys.argv[1] if len(sys.argv) > 1 else DEFAULT_PORT
    baud = int(sys.argv[2]) if len(sys.argv) > 2 else DEFAULT_BAUD

    print("=" * 70)
    print(" FPGA 串口 -> SDRAM 缓存 -> 校验写入 Flash -> 回读测试")
    print(f" 串口配置: 端口 = {port}, 波特率 = {baud}")
    print("=" * 70)

    try:
        ser = serial.Serial(port, baud, timeout=2.0)
    except Exception as e:
        print(f"[错误] 无法打开串口 {port}: {e}")
        print("请检查串口号连接，可用串口如下:")
        for p in serial.tools.list_ports.comports():
            print(f"  - {p.device}: {p.description}")
        return

    # 待写入的测试特征数据 (4 字节: 0x12 0x34 0x56 0x78)
    test_data = bytes([0x12, 0x34, 0x56, 0x78])
    target_addr = 0x000000

    print("\n[步骤 1] 构造并发送数据包至 FPGA...")
    frame = build_frame(
        packet_type=0x01,
        subcmd=0x00,
        flash_addr=target_addr,
        data_payload=test_data
    )
    print(f"发送数据帧: {hex_str(frame)}")
    ser.reset_input_buffer()
    ser.write(frame)

    print("\n[步骤 2] 数据已送入 FPGA！")
    print("  - 数据已通过 sdram_test_self 写入 SDRAM 缓存")
    print("  - 校验通过后，FPGA 正在自动擦除并编程写入 Flash...")
    print("  - 请观察板载 LED[2] 是否点亮（表示 Flash 转存写入成功）")

    time.sleep(0.5)

    print("\n[步骤 3] 触发回读 Flash 数据：")
    print("  -> 请按一下板载按键 key[1] (PIN_E15) 触发 FPGA 从 Flash 回读数据")
    print("  -> 正在等待串口回传 (超时 5 秒)...")

    ser.timeout = 5.0
    recv = ser.read(4)

    if len(recv) == 4:
        print(f"\n[收到回传数据]: {hex_str(recv)}")
        if recv == test_data:
            print("  √ 验证通过 (PASS)！回读的 Flash 数据与发送的数据完全一致！")
        else:
            print(f"  × 校验失败 (FAIL)！预期: {hex_str(test_data)}, 实际: {hex_str(recv)}")
    else:
        print(f"\n[超时未接收到完整 4 字节，实际收到 {len(recv)} 字节: {hex_str(recv)}]")
        print("提示：若未按下 key[1]，请按下后重试；或检查硬件连接。")

    ser.close()


if __name__ == "__main__":
    main()
