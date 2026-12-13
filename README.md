# penr-oz-lan-ai-stack

An idempotent Bash and `systemd` orchestrator for running a privilege-isolated, multi-user local AI stack on Ubuntu Linux. Designed for single-GPU home lab workstations (tested on an NVIDIA RTX 5060 Ti 16 GB + 32 GB RAM), it provisions dedicated `nologin` service accounts, per-user agent profiles with optional air-gapped Docker sandboxes, an Nginx TLS reverse proxy, and activity-aware idle auto-suspend.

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

---

## Localhost-only mode

For a single workstation with no LAN exposure:

```bash
./deploy-lan-ai-stack.sh --localhost   # --lan switches back
./verify.sh                            # fails if a stack port is not loopback only
```

Open WebUI is served at `http://127.0.0.1:8080`. Nginx and TLS are skipped, and any LAN site and UFW web rules from an earlier run are removed. The choice is saved, so later runs keep it unless you change it (`--reset` wipes it).

"Localhost only" restricts inbound access. Outbound traffic (model downloads, web search) is unaffected, SSH rules are left alone, and other accounts on the same machine can still reach the loopback ports.

To use it from another machine, tunnel over SSH with the same local port:

```bash
ssh -L 8080:127.0.0.1:8080 <admin>@<host>
```
