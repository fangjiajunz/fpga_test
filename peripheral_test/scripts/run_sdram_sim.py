"""在独立的临时目录中运行 ModelSim SDRAM 回归。"""
import argparse
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--altera-mf", type=Path,
                    default=Path("D:/intelFPGA/18.1/quartus/eda/sim_lib/altera_mf.v"))
args = parser.parse_args()
if not args.altera_mf.is_file():
    parser.error("请通过 --altera-mf 指定 Quartus 的 altera_mf.v 路径")

drv = root / "rtl/drv/sdram"
sources = [*sorted(drv.glob("*.v")), root / "rtl/common/rst_sync.v",
           root / "rtl/common/sync_fifo.v", root / "rtl/common/async_fifo_wrapper.v",
           root / "prj/ipcore/fifo_ip/async_fifo_16x512.v", root / "rtl/app/sdram_vram_top.v",
           root / "sim/sdram_bl1_model.v", root / "sim/tb_sdram_top.v",
           root / "sim/tb_sdram_fifo_top.v", root / "sim/tb_sdram_vram_top.v",
           args.altera_mf.resolve()]

with tempfile.TemporaryDirectory(prefix="sdram_") as work:
    subprocess.run(["vlib", "work"], cwd=work, check=True)
    subprocess.run(["vlog", "-quiet", f"+incdir+{drv.as_posix()}",
                    *(p.as_posix() for p in sources)], cwd=work, check=True)
    for top, options in [("tb_sdram_top", ["-GDQ_DELAY_NS=3"]),
                         ("tb_sdram_top", ["-GDQ_DELAY_NS=6"]),
                         ("tb_sdram_fifo_top", ["-GRING_TEST=0"]),
                         ("tb_sdram_fifo_top", ["-GRING_TEST=1"]),
                         ("tb_sdram_vram_top", [])]:
        print(top, *options, flush=True)
        # ModelSim 在 $fatal 后可能返回零，因此同时检查自检结果和错误计数。
        result = subprocess.run(["vsim", "-c", "-t", "ps", *options, f"work.{top}",
                                 "-do", "run -all; quit -f"], cwd=work, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, text=True, errors="replace", timeout=120)
        if result.returncode or "# PASS " not in result.stdout or "Errors: 0," not in result.stdout:
            raise SystemExit(result.stdout)
        for line in result.stdout.splitlines():
            if line.startswith(("# PASS ", "# Errors:")):
                print(line)
