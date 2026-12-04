import subprocess, urllib.request, json, os

# 1. Ollama VRAM
try:
    with urllib.request.urlopen("http://127.0.0.1:11434/api/ps", timeout=2) as r:
        models = json.load(r).get("models", [])
        print("1. Ollama /api/ps:", [m.get("name") for m in models] or "EMPTY (OK)")
except Exception as e:
    print("1. Ollama /api/ps error:", e)

# 2. GPU util
gpu = subprocess.run(["nvidia-smi", "--query-gpu=utilization.gpu", "--format=csv,noheader,nounits"], capture_output=True, text=True)
print("2. GPU util (%):", gpu.stdout.strip() or "N/A")

# 3. CPU load
print("3. 1m CPU load:", f"{os.getloadavg()[0]:.2f} (current threshold: 0.60)")

# 4. SSH
ssh = subprocess.run(["ss", "-tn", "state", "established", "( sport = :22 )"], capture_output=True, text=True)
print("4. SSH port 22:", "ACTIVE" if "ESTAB" in ssh.stdout else "NONE (OK)")

# 5. loginctl sessions
sessions = subprocess.run(["loginctl", "list-sessions", "--no-legend"], capture_output=True, text=True).stdout.splitlines()
for line in sessions:
    parts = line.split()
    if parts:
        sid = parts[0]
        hint = subprocess.run(["loginctl", "show-session", sid, "-p", "IdleHint", "--value"], capture_output=True, text=True).stdout.strip()
        print(f"5. Session {sid} ({parts[2] if len(parts)>2 else '?'}): IdleHint={hint}")
