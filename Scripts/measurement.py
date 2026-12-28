"""Validate one uninterrupted BarSpace sampler trace and report interval-weighted results."""
import argparse
import csv
from datetime import datetime, timedelta, timezone
import math
import statistics
from pathlib import Path

ZONE = timezone(timedelta(hours=8))


def summary(path, duration):
    with path.open(encoding='utf-8') as stream:
        data = [{k: float(v) for k, v in row.items()} for row in csv.DictReader(stream)]
    if len(data) < 2 or data[0]["elapsed_s"] != 0 or data[0]["window_s"] != 0:
        raise ValueError("缺少起始记录")
    if data[-1]["elapsed_s"] + 0.025 < duration:
        raise ValueError(f"采样没有跑满 {duration} 秒")
    for a, b in zip(data, data[1:]):
        if b["window_s"] <= 0 or not all(math.isfinite(v) and v >= 0 for v in b.values()):
            raise ValueError("存在无效数据")
        if abs(b["elapsed_s"] - a["elapsed_s"] - b["window_s"]) > 0.003:
            raise ValueError("时间序列中断")
        if b["logical_writes"] < a["logical_writes"]:
            raise ValueError("磁盘计数回退")
    measured = data[1:]
    elapsed = sum(row["window_s"] for row in measured)
    def average(field):
        return sum(row[field] * row["window_s"] for row in measured) / elapsed

    sizes = [row["footprint_mib"] for row in data]
    times = [row["threads"] for row in data]
    cpu = sorted(row["cpu_one_core_pct"] for row in measured)
    start = datetime.fromtimestamp(data[0]["epoch"], tz=ZONE)
    end = datetime.fromtimestamp(data[-1]["epoch"], tz=ZONE)
    print(f"{start:%Y-%m-%d %H:%M:%S}–{end:%H:%M:%S} SGT · {elapsed:.2f} 秒 · {len(measured)} 个区间")
    print(f"CPU 单核时间占比 · 均值 {average('cpu_one_core_pct'):.3f}% / "
          f"中位数 {statistics.median(cpu):.3f}% / 区间 P95 {cpu[math.ceil(len(cpu)*.95)-1]:.3f}%")
    print(f"物理占用 MiB · 起止 {sizes[0]:.2f} → {sizes[-1]:.2f} / 大小范围 {min(sizes):.2f}–{max(sizes):.2f}")
    print(f"RSS MiB · 起止 {data[0]['rss_mib']:.2f} → {data[-1]['rss_mib']:.2f}")
    print(f"每秒中断唤醒 {average('interrupt_wakes_s'):.3f} · 空闲唤醒 {average('idle_wakes_s'):.3f} · "
          f"线程 {min(times):.0f}–{max(times):.0f} · 新增逻辑写入 {data[-1]['logical_writes']-data[0]['logical_writes']:.0f} B")


def summarize_collector(path, duration):
    """Report the isolated active sensor test separately from UI process measurements."""
    with path.open(encoding="utf-8") as stream:
        rows = list(csv.DictReader(stream))
    if len(rows) < 3 or rows[0]["phase"] != "idle" or rows[-1]["phase"] != "stopped":
        raise ValueError("缺少开始前或停止后的完整对照窗口")
    sensors = ("cpu_ok", "memory_ok", "disk_ok", "network_ok", "battery_ok")
    for row in rows:
        for name in ["window_s", "cpu_one_core_pct", "footprint_mib"]:
            value = float(row[name])
            if not math.isfinite(value) or value < 0 or (name != "cpu_one_core_pct" and value == 0):
                raise ValueError("窗口耗时或资源数据无效")
        count = int(row["samples"])
        if not all(0 <= int(row[field]) <= count for field in sensors + ("gaps",)):
            raise ValueError("可用性计数越界")
        if not 0 <= int(row["max_history"]) <= 61:
            raise ValueError("一秒采样的历史长度越界")
    active = rows[1:-1]
    if any(row["phase"] != "active" or int(row["samples"]) < 1 for row in active):
        raise ValueError("主动采集窗口中断")
    if int(rows[0]["samples"]) or int(rows[-1]["samples"]):
        raise ValueError("未启用时意外采样")
    elapsed = sum(float(row["window_s"]) for row in active)
    if elapsed < duration - 0.25:
        raise ValueError("验证进程的实际运行时间未达到要求")
    total = sum(int(row["samples"]) for row in active)
    counts = [sum(int(row[field]) for row in active) for field in sensors]
    if min(counts) == 0:
        raise ValueError("整个运行期存在从未取得有效数据的指标")
    usage = sum(float(r["cpu_one_core_pct"]) * float(r["window_s"]) for r in active) / elapsed
    footprint = [float(row["footprint_mib"]) for row in active]
    gaps = sum(int(row["gaps"]) for row in active)
    longest = max(int(row["max_history"]) for row in active)
    start = datetime.fromtimestamp(int(rows[0]["epoch"]), tz=ZONE)
    end = datetime.fromtimestamp(int(active[-1]["epoch"]), tz=ZONE)
    print(f"只读采集程序 · {start:%Y-%m-%d %H:%M:%S}–{end:%H:%M:%S} SGT · {elapsed:.2f} 秒 · {total} 次")
    print("有效次数 · " + " / ".join(f"{name} {n}" for name, n in zip(("CPU", "内存", "磁盘", "网络", "电池"), counts)))
    print(f"超过或等于 6 秒的间隔 {gaps} 次 · 每一类历史最长 {longest} 点")
    print(f"单核 CPU 均值 {usage:.3f}% · 采集窗口末物理占用范围 {min(footprint):.2f}–{max(footprint):.2f} MiB")
    print(f"采集前 / 停止后单核均值 {rows[0]['cpu_one_core_pct']}% / {rows[-1]['cpu_one_core_pct']}%")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("csv", type=Path)
    parser.add_argument("seconds", type=int)
    parser.add_argument("--collector", action="store_true", help="分析 check-readings --sustain 采集器记录")
    options = parser.parse_args()
    if options.seconds <= 0:
        parser.error("预期总秒数必须为正")
    if options.collector:
        summarize_collector(options.csv, options.seconds)
    else:
        summary(options.csv, options.seconds)
