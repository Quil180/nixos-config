#!/usr/bin/env python3
"""Profile and log PolyStrata throughput, trace breakdowns, clocks, and thermals."""
from __future__ import annotations

import argparse
import json
import os
import signal
import statistics
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any


def read_text(path: Path) -> str | None:
    try:
        return path.read_text().strip()
    except OSError:
        return None


def read_int(path: Path) -> int | None:
    txt = read_text(path)
    if txt is None:
        return None
    try:
        return int(txt)
    except ValueError:
        return None


def active_dpm_mhz(path: Path) -> int | None:
    txt = read_text(path)
    if not txt:
        return None
    for line in txt.splitlines():
        if line.rstrip().endswith("*"):
            for tok in line.split():
                if tok.lower().endswith("mhz"):
                    try:
                        return int(tok[:-3])
                    except ValueError:
                        pass
    return None


def find_sensors() -> dict[str, Path]:
    """Locate discrete amdgpu hwmon, drm device, k10temp, and asus fan hwmon dynamically."""
    found: dict[str, Path] = {}
    for hw in sorted(Path("/sys/class/hwmon").glob("hwmon*")):
        name = read_text(hw / "name")
        if name == "amdgpu" and (hw / "temp2_input").exists():
            found["dgpu_hwmon"] = hw
            dev = hw / "device"
            if dev.exists():
                found["dgpu_dev"] = dev
        elif name == "k10temp":
            found["k10temp"] = hw
        elif name == "asus":
            found["asus"] = hw
    return found


def read_cpu_mhz() -> dict[str, float | int | None]:
    mhzs: list[float] = []
    txt = read_text(Path("/proc/cpuinfo"))
    if txt:
        for line in txt.splitlines():
            if line.startswith("cpu MHz"):
                try:
                    mhzs.append(float(line.split(":", 1)[1].strip()))
                except ValueError:
                    pass
    boost = read_int(Path("/sys/devices/system/cpu/cpufreq/boost"))
    gov = read_text(Path("/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor"))
    epp = read_text(Path("/sys/devices/system/cpu/cpu0/cpufreq/energy_performance_preference"))
    return {
        "boost": boost,
        "governor": gov,
        "epp": epp,
        "mhz_mean": round(statistics.mean(mhzs), 1) if mhzs else None,
        "mhz_max": round(max(mhzs), 1) if mhzs else None,
    }


def read_hardware_sample(sensors: dict[str, Path]) -> dict[str, Any]:
    out: dict[str, Any] = {"cpu": read_cpu_mhz()}
    dgpu_hw = sensors.get("dgpu_hwmon")
    if dgpu_hw:
        edge = read_int(dgpu_hw / "temp1_input")
        junc = read_int(dgpu_hw / "temp2_input")
        mem = read_int(dgpu_hw / "temp3_input")
        pwr = read_int(dgpu_hw / "power1_average") or read_int(dgpu_hw / "power1_input")
        out["dgpu"] = {
            "edge_c": round(edge / 1000.0, 1) if edge is not None else None,
            "junction_c": round(junc / 1000.0, 1) if junc is not None else None,
            "mem_c": round(mem / 1000.0, 1) if mem is not None else None,
            "power_w": round(pwr / 1_000_000.0, 2) if pwr is not None else None,
        }
        dgpu_dev = sensors.get("dgpu_dev")
        if dgpu_dev:
            out["dgpu"]["sclk_mhz"] = active_dpm_mhz(dgpu_dev / "pp_dpm_sclk")
            out["dgpu"]["mclk_mhz"] = active_dpm_mhz(dgpu_dev / "pp_dpm_mclk")
            vram_used = read_int(dgpu_dev / "mem_info_vram_used")
            if vram_used is not None:
                out["dgpu"]["vram_used_mib"] = round(vram_used / (1024 * 1024), 1)
    k10 = sensors.get("k10temp")
    if k10:
        tctl = read_int(k10 / "temp1_input")
        out["cpu"]["tctl_c"] = round(tctl / 1000.0, 1) if tctl is not None else None
    asus = sensors.get("asus")
    if asus:
        out["fans"] = {
            "cpu_rpm": read_int(asus / "fan1_input"),
            "gpu_rpm": read_int(asus / "fan2_input"),
        }
    return out


def fetch_json(url: str, timeout: float = 2.0) -> dict[str, Any] | None:
    try:
        with urllib.request.urlopen(url, timeout=timeout) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except (urllib.error.URLError, TimeoutError, json.JSONDecodeError, OSError):
        return None


def default_log_path() -> Path:
    base = Path(os.environ.get("XDG_STATE_HOME") or (Path.home() / ".local" / "state"))
    out_dir = base / "strata-profile"
    out_dir.mkdir(parents=True, exist_ok=True)
    ts = time.strftime("%Y%m%d-%H%M%S")
    return out_dir / f"profile-{ts}.jsonl"


def summarize_records(records: list[dict[str, Any]]) -> None:
    samples = [r for r in records if r.get("type") == "sample"]
    traces = [r["event"] for r in records if r.get("type") == "trace" and isinstance(r.get("event"), dict)]

    print(f"Samples: {len(samples)} | Trace events: {len(traces)}")
    if samples:
        juncs = [s["hw"].get("dgpu", {}).get("junction_c") for s in samples]
        juncs = [x for x in juncs if x is not None]
        edges = [s["hw"].get("dgpu", {}).get("edge_c") for s in samples]
        edges = [x for x in edges if x is not None]
        pwrs = [s["hw"].get("dgpu", {}).get("power_w") for s in samples]
        pwrs = [x for x in pwrs if x is not None]
        tctls = [s["hw"].get("cpu", {}).get("tctl_c") for s in samples]
        tctls = [x for x in tctls if x is not None]
        mhzs = [s["hw"].get("cpu", {}).get("mhz_max") for s in samples]
        mhzs = [x for x in mhzs if x is not None]
        cpu_fans = [s["hw"].get("fans", {}).get("cpu_rpm") for s in samples]
        cpu_fans = [x for x in cpu_fans if x is not None]
        gpu_fans = [s["hw"].get("fans", {}).get("gpu_rpm") for s in samples]
        gpu_fans = [x for x in gpu_fans if x is not None]
        tok_s = [s.get("metrics", {}).get("live", {}).get("tok_s") for s in samples]
        tok_s = [x for x in tok_s if isinstance(x, (int, float)) and x > 0]

        if tok_s:
            print(f"Live decode tok/s: mean={statistics.mean(tok_s):.1f} max={max(tok_s):.1f}")
        if juncs or edges:
            print(
                f"dGPU temp (C): edge max={max(edges) if edges else '-'} "
                f"| junction max={max(juncs) if juncs else '-'} "
                f"| power mean/max={statistics.mean(pwrs):.1f}/{max(pwrs):.1f} W"
                if pwrs
                else ""
            )
        if tctls or mhzs:
            print(
                f"CPU: Tctl max={max(tctls) if tctls else '-'} C "
                f"| max clock={max(mhzs) if mhzs else '-'} MHz "
                f"| fans max cpu/gpu={max(cpu_fans) if cpu_fans else '-'}/{max(gpu_fans) if gpu_fans else '-'} RPM"
            )

    req_done = [t for t in traces if t.get("kind") == "request_done"]
    if not req_done:
        print("No TTRACE request_done events yet (enable STRATA_TRACE_EVENTS=1 in strata.nix for cpu_ms/stage_wait_ms breakdown).")
        return

    print("\nRequest trace breakdown (TTRACE):")
    for idx, ev in enumerate(req_done, 1):
        dur = float(ev.get("dur_ms") or 0.0)
        cpu_ms = float(ev.get("cpu_ms") or 0.0)
        rw_ms = float(ev.get("route_wait_ms") or 0.0)
        sw_ms = float(ev.get("stage_wait_ms") or 0.0)
        gpu_e = int(ev.get("gpu_experts") or 0)
        cpu_e = int(ev.get("cpu_experts") or 0)
        tot_e = gpu_e + cpu_e
        hit_pct = (100.0 * gpu_e / tot_e) if tot_e else 0.0
        htod_mb = float(ev.get("htod_bytes") or 0) / (1024.0 * 1024.0)
        p_ms = float(ev.get("prompt_ms") or 0.0)
        d_ms = float(ev.get("decode_ms") or 0.0)
        p_read = int(ev.get("prompt_read") or 0)
        gen = int(ev.get("generated") or 0)
        pp_rate = (1000.0 * p_read / p_ms) if p_ms > 0 else 0.0
        tg_rate = (1000.0 * gen / d_ms) if d_ms > 0 else 0.0
        cpu_pct = (100.0 * cpu_ms / dur) if dur > 0 else 0.0
        print(
            f"  #{idx}: prompt={p_read}tok ({pp_rate:.1f} tok/s, {p_ms:.0f}ms) "
            f"| gen={gen}tok ({tg_rate:.1f} tok/s, {d_ms:.0f}ms) "
            f"| cpu_experts_time={cpu_ms:.0f}ms ({cpu_pct:.1f}% of total) "
            f"| route_wait={rw_ms:.1f}ms | stage_wait={sw_ms:.1f}ms "
            f"| vram_hit={hit_pct:.1f}% ({gpu_e}/{tot_e}) | H2D={htod_mb:.1f} MiB"
        )


def poll_once(base_url: str, sensors: dict[str, Path], seen_traces: set[str], fh: Any) -> list[dict[str, Any]]:
    ts = time.time()
    metrics = fetch_json(f"{base_url}/metrics")
    trace = fetch_json(f"{base_url}/v1/trace")
    hw = read_hardware_sample(sensors)

    sample = {"type": "sample", "ts": ts, "hw": hw, "metrics": metrics or {}}
    fh.write(json.dumps(sample) + "\n")
    emitted: list[dict[str, Any]] = [sample]

    if trace and isinstance(trace.get("events"), list):
        for ev in trace["events"]:
            key = json.dumps(ev, sort_keys=True)
            if key not in seen_traces:
                seen_traces.add(key)
                rec = {"type": "trace", "ts": ts, "event": ev}
                fh.write(json.dumps(rec) + "\n")
                emitted.append(rec)
    fh.flush()
    return emitted


def cmd_watch(args: argparse.Namespace) -> int:
    sensors = find_sensors()
    log_path = Path(args.out) if args.out else default_log_path()
    log_path.parent.mkdir(parents=True, exist_ok=True)
    seen_traces: set[str] = set()
    records: list[dict[str, Any]] = []
    stop = False

    def handle_sig(_signum: int, _frame: Any) -> None:
        nonlocal stop
        stop = True

    signal.signal(signal.SIGINT, handle_sig)
    signal.signal(signal.SIGTERM, handle_sig)

    print(f"Logging strata profile to {log_path} (interval={args.interval}s, Ctrl-C to stop)...")
    t_end = time.monotonic() + args.duration if args.duration > 0 else None
    with log_path.open("w", encoding="utf-8") as fh:
        while not stop and (t_end is None or time.monotonic() < t_end):
            emitted = poll_once(args.url, sensors, seen_traces, fh)
            records.extend(emitted)
            s = emitted[0]
            live = (s.get("metrics") or {}).get("live") or {}
            dgpu = s["hw"].get("dgpu") or {}
            cpu = s["hw"].get("cpu") or {}
            fans = s["hw"].get("fans") or {}
            state = live.get("state") or "offline"
            tok_s = live.get("tok_s")
            tok_str = f"{tok_s:.1f} tok/s" if isinstance(tok_s, (int, float)) else "-"
            junc = dgpu.get("junction_c")
            print(
                f"[{time.strftime('%H:%M:%S')}] state={state:<10} speed={tok_str:<11} "
                f"dGPU={dgpu.get('edge_c')}C/{junc}C {dgpu.get('power_w')}W {dgpu.get('sclk_mhz')}MHz | "
                f"CPU={cpu.get('tctl_c')}C {cpu.get('mhz_max')}MHz | "
                f"fans={fans.get('cpu_rpm')}/{fans.get('gpu_rpm')} RPM",
                flush=True,
            )
            if isinstance(junc, (int, float)) and args.warn_temp > 0 and junc >= args.warn_temp:
                print(f"WARNING: dGPU junction temperature {junc} C >= {args.warn_temp} C", file=sys.stderr)
            time.sleep(args.interval)

    print("\n--- Summary ---")
    summarize_records(records)
    print(f"Saved: {log_path}")
    return 0


def post_chat(url: str, prompt: str, max_tokens: int, timeout: float = 600.0) -> tuple[dict[str, Any], float]:
    payload = json.dumps(
        {
            "model": "default",
            "messages": [{"role": "user", "content": prompt}],
            "max_tokens": max_tokens,
            "temperature": 0.0,
            "stream": False,
        }
    ).encode("utf-8")
    req = urllib.request.Request(
        f"{url}/v1/chat/completions",
        data=payload,
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    t0 = time.monotonic()
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8")), time.monotonic() - t0


def calibrate_tokens_per_chunk(url: str) -> tuple[str, int, int]:
    """Measure prompt overhead and tokens per 100-word unit so bench hits target token counts."""
    unit = " ".join(f"w{i:02d}" for i in range(100))
    header = "Benchmark run 0000000000 step 0. Ignore the tokens below and write a concise technical explanation of MoE offloading.\n\n"
    b1, _ = post_chat(url, header + unit, max_tokens=1, timeout=120.0)
    b2, _ = post_chat(url, header + (unit + " ") * 3 + unit, max_tokens=1, timeout=120.0)
    t1 = int((b1.get("usage") or {}).get("prompt_tokens") or 120)
    t4 = int((b2.get("usage") or {}).get("prompt_tokens") or 420)
    per_unit = max(1, round((t4 - t1) / 3.0))
    overhead = max(0, t1 - per_unit)
    return unit, overhead, per_unit


def cmd_bench(args: argparse.Namespace) -> int:
    import threading

    sensors = find_sensors()
    log_path = Path(args.out) if args.out else default_log_path()
    log_path.parent.mkdir(parents=True, exist_ok=True)
    seen_traces: set[str] = set()
    records: list[dict[str, Any]] = []

    steps = [int(s.strip()) for s in args.steps.split(",") if s.strip()]
    if not steps:
        print("No benchmark token steps specified.", file=sys.stderr)
        return 1

    print("Calibrating prompt tokenizer...")
    try:
        unit, overhead, per_unit = calibrate_tokens_per_chunk(args.url)
    except Exception as exc:  # noqa: BLE001
        print(f"Calibration failed: {exc}", file=sys.stderr)
        return 1
    print(f"Calibrated: overhead={overhead} tok, ~{per_unit} tok per 100-word block -> logging to {log_path}")

    # Seed seen_traces with calibration requests so summary only shows actual bench steps.
    pre_trace = fetch_json(f"{args.url}/v1/trace")
    if pre_trace and isinstance(pre_trace.get("events"), list):
        for ev in pre_trace["events"]:
            seen_traces.add(json.dumps(ev, sort_keys=True))

    seed = int(time.time())
    with log_path.open("w", encoding="utf-8") as fh:
        for idx, target_tok in enumerate(steps, 1):
            hw_now = read_hardware_sample(sensors)
            junc_now = (hw_now.get("dgpu") or {}).get("junction_c")
            if idx > 1 and isinstance(junc_now, (int, float)) and junc_now > args.cooldown_target:
                print(f"Cooling down before step {idx} (dGPU junction {junc_now} C > {args.cooldown_target} C)...")
                t_cool = time.monotonic()
                while time.monotonic() - t_cool < args.cooldown_max_s:
                    time.sleep(1.0)
                    hw_now = read_hardware_sample(sensors)
                    junc_now = (hw_now.get("dgpu") or {}).get("junction_c")
                    if not isinstance(junc_now, (int, float)) or junc_now <= args.cooldown_target:
                        break

            n_units = max(1, round((target_tok - overhead) / per_unit))
            filler = " ".join(unit for _ in range(n_units))
            prompt = (
                f"Benchmark run {seed} step {idx}. Ignore the random words below and write a concise "
                f"technical explanation of mixture-of-experts CPU/GPU offloading.\n\n{filler}"
            )
            print(f"\n[Step {idx}/{len(steps)}] Target ~{target_tok} prompt tokens, max_tokens={args.max_tokens}...")

            done_result: dict[str, Any] = {}

            def run_req() -> None:
                try:
                    body, elapsed = post_chat(args.url, prompt, args.max_tokens, timeout=600.0)
                    done_result["usage"] = body.get("usage")
                    done_result["elapsed_s"] = round(elapsed, 2)
                except Exception as exc:  # noqa: BLE001
                    done_result["error"] = str(exc)

            th = threading.Thread(target=run_req, daemon=True)
            th.start()
            while th.is_alive():
                emitted = poll_once(args.url, sensors, seen_traces, fh)
                records.extend(emitted)
                junc = ((emitted[0].get("hw") or {}).get("dgpu") or {}).get("junction_c")
                if isinstance(junc, (int, float)) and args.abort_temp > 0 and junc >= args.abort_temp:
                    print(
                        f"WARNING: dGPU junction {junc} C >= abort threshold {args.abort_temp} C; "
                        f"stopping further steps after this request.",
                        file=sys.stderr,
                    )
                    done_result["thermal_abort"] = junc
                time.sleep(0.5)
            time.sleep(0.2)
            records.extend(poll_once(args.url, sensors, seen_traces, fh))

            if "error" in done_result:
                print(f"Step {idx} error: {done_result['error']}", file=sys.stderr)
                return 1
            print(f"Step {idx} finished in {done_result.get('elapsed_s')}s | usage={done_result.get('usage')}")
            if "thermal_abort" in done_result:
                break

    print("\n--- Summary ---")
    summarize_records(records)
    print(f"Saved: {log_path}")
    return 0


def cmd_report(args: argparse.Namespace) -> int:
    records = [json.loads(line) for line in Path(args.logfile).read_text(encoding="utf-8").splitlines() if line.strip()]
    summarize_records(records)
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description="PolyStrata system & trace profiler")
    ap.add_argument("--url", default="http://127.0.0.1:8080", help="PolyStrata server base URL")
    sub = ap.add_subparsers(dest="cmd", required=False)

    w = sub.add_parser("watch", help="Continuously sample /metrics, /v1/trace, and hardware sensors")
    w.add_argument("--interval", type=float, default=1.0, help="Sample interval in seconds")
    w.add_argument("--duration", type=float, default=0.0, help="Stop after N seconds (0 = until Ctrl-C)")
    w.add_argument("--warn-temp", type=float, default=92.0, help="Warn if GPU junction reaches N C")
    w.add_argument("--out", default=None, help="Output JSONL path")

    b = sub.add_parser("bench", help="Run cold-prefill + decode benchmarks up to 20k tokens and profile them")
    b.add_argument("--steps", default="2000,8000,20000", help="Comma-separated target prompt token counts")
    b.add_argument("--max-tokens", type=int, default=256, help="Max output tokens per step")
    b.add_argument("--cooldown-target", type=float, default=85.0, help="Cool down between steps until GPU junction <= N C")
    b.add_argument("--cooldown-max-s", type=float, default=20.0, help="Max seconds to wait cooling between steps")
    b.add_argument("--abort-temp", type=float, default=103.0, help="Stop further steps if GPU junction reaches N C")
    b.add_argument("--out", default=None, help="Output JSONL path")

    r = sub.add_parser("report", help="Summarize a saved JSONL profile log")
    r.add_argument("logfile", help="Path to JSONL file")

    args = ap.parse_args()
    if args.cmd in (None, "watch"):
        if args.cmd is None:
            args = ap.parse_args(["watch"])
        return cmd_watch(args)
    if args.cmd == "bench":
        return cmd_bench(args)
    return cmd_report(args)


if __name__ == "__main__":
    sys.exit(main())
