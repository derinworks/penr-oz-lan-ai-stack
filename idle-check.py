#!/usr/bin/env python3
"""Cross-platform (Linux & macOS) idle-suspend diagnostic check."""
import json
import os
import platform
import subprocess
import urllib.request

OS_NAME = platform.system()
CPU_COUNT = os.cpu_count() or 4
LOAD_THRESHOLD = CPU_COUNT * 0.40


def run_cmd(args):
    try:
        return subprocess.run(args, capture_output=True, text=True)
    except FileNotFoundError:
        return None


# 1. Ollama VRAM / Unified Memory
try:
    with urllib.request.urlopen("http://127.0.0.1:11434/api/ps", timeout=2) as r:
        models = json.load(r).get("models", [])
        print("1. Ollama /api/ps:", [m.get("name") for m in models] or "EMPTY (OK)")
except Exception as e:
    print("1. Ollama /api/ps error:", e)

# 2. GPU utilization
if OS_NAME == "Linux":
    gpu = run_cmd(["nvidia-smi", "--query-gpu=utilization.gpu", "--format=csv,noheader,nounits"])
    print("2. GPU util (%):", (gpu.stdout.strip() or "N/A") if gpu else "N/A (nvidia-smi not found)")
elif OS_NAME == "Darwin":
    print("2. GPU util (%): Unified Metal GPU (tracked via Ollama /api/ps)")
else:
    print(f"2. GPU util (%): Unsupported OS ({OS_NAME})")

# 3. 1-minute CPU load (scaled to core count)
load_1m = os.getloadavg()[0]
load_state = "ACTIVE" if load_1m >= LOAD_THRESHOLD else "IDLE (OK)"
print(f"3. 1m CPU load: {load_1m:.2f} (threshold: {LOAD_THRESHOLD:.2f} for {CPU_COUNT} cores -> {load_state})")

# 4. Established SSH connections
if OS_NAME == "Linux":
    ssh = run_cmd(["ss", "-tn", "state", "established", "( sport = :22 )"])
    if ssh is None:
        print("4. SSH port 22: N/A (ss not found)")
    else:
        print("4. SSH port 22:", "ACTIVE" if "ESTAB" in ssh.stdout else "NONE (OK)")
elif OS_NAME == "Darwin":
    ssh = run_cmd(["lsof", "-nP", "-iTCP:22", "-sTCP:ESTABLISHED"])
    if ssh is None:
        print("4. SSH port 22: N/A (lsof not found)")
    else:
        print("4. SSH port 22:", "ACTIVE" if "ESTABLISHED" in ssh.stdout else "NONE (OK)")

# 5. Local user session activity
if OS_NAME == "Linux":
    res = run_cmd(["loginctl", "list-sessions", "--no-legend"])
    if res is None:
        print("5. Local sessions: N/A (loginctl not found)")
    else:
        sessions = res.stdout.splitlines()
        if not sessions:
            print("5. Local sessions: NONE (OK)")
        for line in sessions:
            parts = line.split()
            if parts:
                sid = parts[0]
                user = parts[2] if len(parts) > 2 else "?"
                c_res = run_cmd(["loginctl", "show-session", sid, "-p", "Class", "--value"])
                h_res = run_cmd(["loginctl", "show-session", sid, "-p", "IdleHint", "--value"])
                s_class = c_res.stdout.strip() if c_res else "?"
                hint = h_res.stdout.strip() if h_res else "?"
                print(f"5. Session {sid} ({user}, class={s_class}): IdleHint={hint}")
elif OS_NAME == "Darwin":
    hid = run_cmd(["ioreg", "-c", "IOHIDSystem"])
    hid_sec = None
    if hid:
        for line in hid.stdout.splitlines():
            if "HIDIdleTime" in line:
                try:
                    hid_sec = int(line.split()[-1]) // 1_000_000_000
                except ValueError:
                    pass
                break
    if hid_sec is not None:
        state = "ACTIVE" if hid_sec < 300 else "IDLE (OK)"
        print(f"5. Local HID idle time: {hid_sec}s (threshold: 300s -> {state})")
    else:
        print("5. Local HID idle time: N/A")
