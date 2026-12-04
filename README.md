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
