# penr-oz-lan-ai-stack

An idempotent Bash orchestrator for running a privilege-isolated, multi-user local AI stack on **Ubuntu Linux (`systemd`)** and **macOS (`launchd`)**. Designed for single-GPU home lab workstations (tested on an NVIDIA RTX 5060 Ti 16 GB + 32 GB RAM and Apple Silicon Macs with 16–32+ GB unified memory), it provisions dedicated non-login service accounts, per-user Hermes Agent profiles with optional air-gapped Docker sandboxes, an Nginx TLS reverse proxy (or loopback-only localhost mode), and activity-aware idle auto-suspend.

Read the full architecture and hardware write-ups on [Handmade Coding](https://handmadebot.com).

---

## Architecture

```text
LAN Browser (Trusted SAN Cert)
  │  HTTP :80 (301) ──▶ HTTPS :443 (Nginx TLS 1.2/1.3, LAN_IP only)
  ▼
Open WebUI (127.0.0.1:8080, user: openwebui-svc, zero elevated capabilities)
  ├──▶ Hermes Profile: alice (127.0.0.1:8642, user: hermes-svc) ──┬──▶ Ollama (127.0.0.1:11434, Gemma 4)
  └──▶ Hermes Profile: bob   (127.0.0.1:8643, user: hermes-svc) ──┴──▶ Docker Sandbox (python:3.12-slim, --network=none)
```

### Repository Layout (Cross-Platform Refactor)

All user-facing script names remain unchanged. Each script detects the host OS via `lib/common.sh` and loads the matching OS adapter (`lib/linux.sh` or `lib/macos.sh`), which reuses shared configuration, TLS, profile, and verification helpers:

```text
.
├── deploy-lan-ai-stack.sh       # Main idempotent orchestrator (Linux & macOS)
├── lib/
│   ├── common.sh                # Shared constants, env/cert/Nginx/Hermes/WebUI/verification logic
│   ├── linux.sh                 # Ubuntu adapters: apt, UFW, useradd, systemd, nvidia-smi, ss
│   └── macos.sh                 # macOS adapters: Homebrew, PF anchor, dscl, launchd, caffeinate, lsof
├── verify.sh                    # Loopback/LAN port, Nginx, TLS key, and redirect verification
├── test-svc-isolation.sh        # Non-sudo shell & cross-account secret isolation audit
├── discover-hermes-profiles.sh  # Lists registered Hermes profile URLs, API keys, and ports
├── e2e-test.sh                  # Authenticated /v1/chat/completions probe across all profiles
├── nginx-troubleshoot.sh        # Dumps active Nginx server/listen directives
├── open-webui-backup.sh         # Stops-checked SQLite WAL-safe backup of webui.db
├── open-webui-upgrade.sh        # Stops Open WebUI, backs up DB, upgrades via uv, restarts & tails logs
├── open-webui-troubleshoot.sh   # SQLite integrity check + process socket/syscall/log diagnostics
├── idle-check.py                # Cross-platform idle-suspend blocker check
├── idle-delay-gnome-check.sh    # Linux: GNOME/logind/inhibitors | macOS: pmset/HIDIdleTime/assertions
└── idle-hint-gnome-set.sh       # Linux: GNOME idle-delay=300 & no-suspend | macOS: pmset -c displaysleep 5, sleep 0
```

---

## Supported Platforms & Prerequisites

### Ubuntu Linux (22.04 / 24.04 LTS)
* Standard `sudo`-capable admin user (do not run directly as `root`).
* NVIDIA GPU with proprietary CUDA drivers installed (`nvidia-smi` working).
* Package/service stack: `apt`, `ufw`, `systemd`, `docker.io` (auto-installed if Sandbox Mode `2` is selected).

### macOS (Apple Silicon M1–M4 & Intel, macOS 13+)
* Standard `sudo`-capable admin user (do not run directly as `root`; Homebrew commands run unprivileged as the admin user while `dscl`, `launchd`, and `pfctl` run via `sudo`).
* **[Homebrew](https://brew.sh)** installed (`/opt/homebrew` on Apple Silicon or `/usr/local` on Intel).
* **Xcode Command Line Tools** (`xcode-select --install`) for `python3`, `git`, and build tooling.
* **Recommended memory:**
  * **16–24 GB unified memory:** `gemma4:12b` (1 parallel slot @ 16K–32K context).
  * **32 GB+ unified memory (e.g., Apple M4 32 GB):** `gemma4:26b` MoE fits fully in unified Metal memory (up to 2 parallel slots) or `gemma4:12b` (up to 3 parallel slots).
* **Supported macOS configurations:**
  * **Service management:** Root-managed `LaunchDaemons` under `/Library/LaunchDaemons/com.lan-ai-stack.*.plist` with logs in `/var/log/lan-ai-stack/`.
  * **Privilege isolation:** Hidden system users (`ollama`, `hermes-svc`, `openwebui-svc`) created via `dscl` with `/usr/bin/false` shells and `UniqueID < 500`.
  * **Ollama:** Managed via `com.lan-ai-stack.ollama` (Homebrew `ollama` binary). Quit **Ollama.app** if installed so port `127.0.0.1:11434` is free.
  * **Nginx TLS edge (`--lan` mode):** Uses a standalone root-managed `/etc/lan-ai-stack/nginx.conf` (`com.lan-ai-stack.nginx`) to avoid conflicts with Homebrew's default port `8080` server block.
  * **Firewall (`--lan` mode):** Uses a scoped PF anchor (`/etc/pf.anchors/com.lan-ai-stack`) loaded from `/etc/pf.conf` (original backed up to `/etc/pf.conf.pre-lan-ai-stack`).
  * **Air-gapped Docker Sandbox (Option `2`):** Requires a Linux container runtime — **OrbStack**, **Colima** (auto-installed via Homebrew when Option `2` is selected), or **Docker Desktop**. The installer detects the active socket, grants scoped macOS ACL (`chmod +a`) access solely to the socket for `hermes-svc`, and sets `DOCKER_HOST` in each Hermes profile.
  * **Power management:** `com.lan-ai-stack.idle-watchdog` runs every 2 minutes, checking Ollama `/api/ps`, core-scaled 1-minute CPU load (`sysctl vm.loadavg`), SSH port `22` (`lsof`), and local HID idle time (`ioreg -c IOHIDSystem`). It holds `caffeinate -i -t 150` while active, then evicts Ollama models and calls `pmset sleepnow` once idle exceeds the configured threshold. Run `./idle-delay-gnome-check.sh` to inspect `pmset` settings, `HIDIdleTime`, and active sleep assertions, or `./idle-hint-gnome-set.sh` to configure AC power (`pmset -c displaysleep 5 sleep 0`) so the watchdog is the sole sleep trigger.

---

## Quick Start

```bash
git clone https://github.com/derinworks/penr-oz-lan-ai-stack.git
cd penr-oz-lan-ai-stack
chmod +x *.sh lib/*.sh
./deploy-lan-ai-stack.sh
```

Verify the stack after deployment:

```bash
./verify.sh
./test-svc-isolation.sh
./e2e-test.sh
```

---

## Localhost-only mode

For a single workstation with no LAN exposure (works on both Linux and macOS):

```bash
./deploy-lan-ai-stack.sh --localhost   # --lan switches back
./verify.sh                            # fails if a stack port is not loopback only
```

Open WebUI is served at `http://127.0.0.1:8080`. Nginx and TLS are skipped, and any LAN site and firewall web rules (UFW on Linux, PF anchor on macOS) from an earlier run are removed. The choice is saved, so later runs keep it unless you change it (`--reset` wipes it).

"Localhost only" restricts inbound access. Outbound traffic (model downloads, web search) is unaffected, SSH rules are left alone, and other accounts on the same machine can still reach the loopback ports.

To use it from another machine, tunnel over SSH with the same local port:

```bash
ssh -L 8080:127.0.0.1:8080 <admin>@<host>
```
