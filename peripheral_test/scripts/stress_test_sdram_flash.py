"""
FPGA 串口 -> SDRAM 缓存 -> Flash 写入与回读 压力测试脚本
"""

import sys
import time
import random
import serial
import serial.tools.list_ports

DEFAULT_PORT = "COM5"
DEFAULT_BAUD = 115200


def build_frame(packet_type: int, subcmd: int, flash_addr: int, data_payload: bytes, force_bad_checksum: bool = False) -> bytes:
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
        checksum = (checksum + 1) & 0xFF

    return bytes([0x55, 0x55, 0x55]) + body + bytes([checksum])


def hex_str(data: bytes) -> str:
    return " ".join(f"{b:02X}" for b in data)


def run_stress_test(port: str = DEFAULT_PORT, baud: int = DEFAULT_BAUD, rounds: int = 50):
    print("=" * 75)
    print("   FPGA 串口 -> SDRAM 缓存 -> Flash 固化与自动回读 全链路压力测试")
    print(f"   目标串口: {port} | 波特率: {baud} | 测试轮数: {rounds}")
    print("=" * 75)

    try:
        ser = serial.Serial(port, baud, timeout=1.5)
    except Exception as e:
        print(f"[错误] 无法连接串口 {port}: {e}")
        return False

    time.sleep(0.1)
    ser.reset_input_buffer()
    ser.reset_output_buffer()

    passed_rounds = 0
    failed_rounds = 0
    latencies = []

    print("\n>>> 开始执行高频自动化读写回传压力测试 (逐轮校验)...")
    for r in range(1, rounds + 1):
        # 构造随机 4 字节特征数据，逐轮递增测试不同地址（跨 4KB 扇区环形覆盖）
        test_payload = bytes([random.randint(0, 255) for _ in range(4)])
        target_addr = ((r - 1) * 4) & 0x000FFF

        frame = build_frame(
            packet_type=0x01,
            subcmd=0x00,
            flash_addr=target_addr,
            data_payload=test_payload
        )

        t_start = time.perf_counter()
        ser.reset_input_buffer()
        ser.write(frame)

        # 读取自动回传的 4 字节
        recv = ser.read(4)
        t_elapsed = (time.perf_counter() - t_start) * 1000.0  # ms
        latencies.append(t_elapsed)

        STATE_NAMES = {
            0: "S_IDLE",
            1: "S_SDRAM_FEED",
            2: "S_FLASH_ERASE",
            3: "S_FLASH_ERASE_W",
            4: "S_SDRAM_RD_0",
            5: "S_SDRAM_RD_W0",
            6: "S_SDRAM_RD_1",
            7: "S_SDRAM_RD_W1",
            8: "S_FLASH_WRITE",
            9: "S_FLASH_WRITE_W",
            10: "S_DRAIN_FIFO",
            11: "S_FLASH_READ_TRIG",
            12: "S_FLASH_READ_W",
            13: "S_TX_BYTE_0",
            14: "S_TX_BYTE_1",
            15: "S_TX_BYTE_2",
            16: "S_TX_BYTE_3",
        }

        if recv == test_payload:
            passed_rounds += 1
            if r <= 5 or r % 10 == 0 or r == rounds:
                print(f"  [第 {r:03d} 轮] √ PASS | 发送: {hex_str(test_payload)} -> 回读: {hex_str(recv)} | 往返耗时: {t_elapsed:.1f}ms")
        else:
            failed_rounds += 1
            diag = ""
            if len(recv) == 4 and recv[0] == 0xEE and recv[3] == 0xFF:
                st_id = recv[1] & 0x1F
                flags = recv[2]
                st_name = STATE_NAMES.get(st_id, f"UNKNOWN_{st_id}")
                rd_empty = (flags >> 7) & 1
                wr_rdy = (flags >> 6) & 1
                rd_rdy = (flags >> 5) & 1
                wr_full = (flags >> 3) & 1
                diag = f" [FPGA看门狗自愈触发: 卡死在 {st_name}(0x{st_id:02X}) | rd_empty={rd_empty}, wr_rdy={wr_rdy}, rd_rdy={rd_rdy}, wr_full={wr_full}]"
            print(f"  [第 {r:03d} 轮] × FAIL | 发送: {hex_str(test_payload)} -> 预期: {hex_str(test_payload)} 实际: {hex_str(recv)}{diag} | 耗时: {t_elapsed:.1f}ms")

        # 短暂微延时保证 Flash 状态机完全平稳回到 IDLE
        time.sleep(0.02)

    print("\n>>> 执行异常注入容错压力测试 (坏校验和拦截验证)...")
    bad_payload = bytes([0xAA, 0xBB, 0xCC, 0xDD])
    bad_frame = build_frame(0x01, 0x00, 0x000000, bad_payload, force_bad_checksum=True)

    ser.reset_input_buffer()
    ser.write(bad_frame)
    # 期望被 FPGA 校验拦截，不触发 Flash 编程，零字节回发
    ser.timeout = 0.5
    recv_bad = ser.read(4)

    err_intercept_pass = (len(recv_bad) == 0)
    if err_intercept_pass:
        print("  √ PASS | 坏校验和报文成功被 FPGA 硬件拦截（未产生脏数据回发）")
    else:
        print(f"  × FAIL | 坏校验和报文未被拦截，收到了: {hex_str(recv_bad)}")

    # 恢复合法包测试
    recovery_payload = bytes([0x5A, 0xA5, 0x12, 0x34])
    recovery_frame = build_frame(0x01, 0x00, 0x000000, recovery_payload)
    ser.timeout = 1.5
    ser.reset_input_buffer()
    ser.write(recovery_frame)
    recv_recovery = ser.read(4)
    recovery_pass = (recv_recovery == recovery_payload)

    if recovery_pass:
        print("  √ PASS | 异常拦截后状态机自愈恢复正常，后续合法数据写入与回读成功！")
    else:
        print(f"  × FAIL | 自愈恢复失败！预期: {hex_str(recovery_payload)}, 实际: {hex_str(recv_recovery)}")

    ser.close()

    avg_latency = sum(latencies) / len(latencies) if latencies else 0.0
    min_latency = min(latencies) if latencies else 0.0
    max_latency = max(latencies) if latencies else 0.0

    print("\n" + "=" * 75)
    print("                     压力测试综合汇总报告")
    print("=" * 75)
    print(f"  测试总轮数: {rounds} 轮")
    print(f"  成功轮数:   {passed_rounds} 轮 (成功率: {passed_rounds/rounds*100:.1f}%)")
    print(f"  失败轮数:   {failed_rounds} 轮")
    print(f"  硬件往返平均耗时: {avg_latency:.2f} ms (最低: {min_latency:.2f} ms, 最高: {max_latency:.2f} ms)")
    print(f"  异常拦截测试: {'√ 通过' if err_intercept_pass else '× 失败'}")
    print(f"  异常后自愈测试: {'√ 通过' if recovery_pass else '× 失败'}")
    print("=" * 75)

    return (failed_rounds == 0 and err_intercept_pass and recovery_pass)


if __name__ == "__main__":
    r = int(sys.argv[1]) if len(sys.argv) > 1 else 30
    run_stress_test(rounds=r)
