# Foundry Local WinML Daemon

A Windows 11 background daemon powered by the official PyPI `foundry-local-sdk-winml` package. It loads local LLMs (NPU / GPU / CPU) in-process and exposes an OpenAI-compatible REST API (`/v1/chat/completions`, `/v1/models`, etc.) to hosts on the local network (LAN).

> 日本語版ドキュメント: [README_ja.md](README_ja.md)

## Architecture

- **OS Control Layer (PowerShell)**: Scripts in `scripts/` handle Windows Task Scheduler registration, synchronous daemon launching, `netsh interface portproxy` rules, and Windows Defender Firewall configuration.
- **LLM Runtime Control Layer (Python)**: `src/foundry_daemon/` handles `config/config.json` validation, Execution Provider (EP) registration & discovery (`discover_eps()`), automatic device selection (`auto` / `npu` / `gpu` / `cpu`), per-device model alias resolution (`device_aliases`), context length & inference parameter control, and OpenAI-compatible web service lifecycle management.
- **Single Source of Truth (SSOT)**: Both PowerShell scripts and the Python daemon read from the same `config/config.json`.

## Prerequisites

- Windows 11
- Python 3.11+
- [`uv`](https://docs.astral.sh/uv/) (dependency and virtual environment management)
- PowerShell 7 (`pwsh.exe`) or Windows PowerShell (`powershell.exe`)

## Setup

### Quick Install (One-Liner)

```powershell
irm https://raw.githubusercontent.com/Matan/foundry-local-winml-daemon/master/scripts/install.ps1 | iex
```

> **Note**: This installs `uv` (if missing), clones the repository to `%LOCALAPPDATA%\foundry-local-winml-daemon` (override with `$env:FOUNDRY_DAEMON_HOME`), runs `uv sync --frozen`, and creates `config/config.json`.

### 1. Manual Install Dependencies

```powershell
uv sync
```

> **Note**: Never install `foundry-local-sdk` alongside `foundry-local-sdk-winml` in the same environment due to conflicting dependencies.

### 2. Create Configuration

Copy the template and edit it for your environment:

```powershell
Copy-Item config\config.example.json config\config.json
```

Key configuration options (`config/config.json`):

| Section | Key | Description | Default Example |
| :--- | :--- | :--- | :--- |
| `server` | `internal_host` / `internal_port` | Bind address for the SDK web service | `127.0.0.1` / `8001` |
| `server` | `public_port` | Public LAN port forwarded via `portproxy` | `8000` |
| `runtime` | `device` | Target hardware (`auto` / `npu` / `gpu` / `cpu`). `auto` detects registered EPs via `discover_eps()` and prioritizes `npu` (OpenVINO/QNN) -> `gpu` (CUDA/DML/WebGPU/TensorRT) -> `cpu`. | `auto` |
| `runtime` | `strict_device` | Fail with non-zero exit if no matching variant exists | `false` |
| `runtime` | `log_level` | Log level (`DEBUG` / `INFO` / `WARNING` / `ERROR` / `CRITICAL`) for both the daemon (`foundry_daemon.log`) and the SDK (`foundry.core<date>.log`). Both are written to `logging.dir`. For troubleshooting, set `DEBUG` and restart the daemon. | `INFO` |
| `model` | `alias` | Default catalog model alias | `phi-4-mini` |
| `model` | `device_aliases` | Per-device model alias map (e.g. `npu`, `gpu`, `cpu`) | `{"npu": "phi-4-mini", "gpu": "qwen2.5-7b-instruct"}` |
| `model` | `variant_id` | Explicit variant ID override (takes precedence over `alias` / `device_aliases`) | `null` |
| `model` | `auto_download` | Automatically download via `model.download()` if not cached | `true` |
| `parameters` | `context_length` | Override `search.max_length` in `genai_config.json` (input + output tokens). `null` keeps the model's own limit; larger values are clamped to it. | `null` |
| `parameters` | `max_tokens` | Not applied: `genai_config.json` has no equivalent setting. Send `max_tokens` in each API request instead. | `null` |

## Operations

### Network Setup (Requires Administrator)

Configure `portproxy` and Windows Defender Firewall so LAN hosts can reach `public_port`:

```powershell
# Enable external access (default)
.\scripts\setup_network.ps1 -Action Enable

# Disable external access (removes portproxy and disables the firewall rule)
.\scripts\setup_network.ps1 -Action Disable

# Uninstall network rules (removes portproxy and deletes the firewall rule)
.\scripts\setup_network.ps1 -Action Uninstall
```

To restrict access to a specific subnet:

```powershell
.\scripts\setup_network.ps1 -RemoteAddress "192.168.1.0/24"
```

### Manual Foreground Run

```powershell
.\scripts\run_daemon.ps1
```

### Parallel Multi-Device Operation (NPU / GPU / CPU)

You can run separate daemon instances concurrently for NPU, GPU, and CPU by creating dedicated config files (e.g. `config/config.npu.json`, `config/config.gpu.json`, `config/config.cpu.json`) with distinct `runtime.device` and `server.internal_port` / `server.public_port` values:

```powershell
.\scripts\run_daemon.ps1 -ConfigPath .\config\config.npu.json
.\scripts\run_daemon.ps1 -ConfigPath .\config\config.gpu.json
```

Use `uv run -m foundry_daemon.main --select-models` to interactively configure `model.device_aliases` with per-model `[NPU, GPU, CPU]` support indicators.

### Task Scheduler Registration (Auto-Start at Boot)

> **Important (NPU Driver Access)**: Intel NPU (Intel AI Boost) drivers often fail to initialize in Session 0 (`SYSTEM` account). `register_task.ps1` registers the task under a local user account with NPU driver access.

```powershell
# Register
.\scripts\register_task.ps1

# Unregister
.\scripts\register_task.ps1 -Unregister
```

### Windows Service Registration (Dedicated Non-Interactive User)

To run as a Windows Service under a dedicated least-privilege account (interactive/RDP logon denied, `SeServiceLogonRight` granted) using [NSSM](https://nssm.cc/):

```powershell
# Register (run as Administrator)
.\scripts\register_service.ps1

# Unregister (optionally remove the dedicated user with -RemoveUser)
.\scripts\register_service.ps1 -Unregister -RemoveUser
```

> **Important (NPU not supported)**: The service registered by `register_service.ps1` does **not** support the NPU. The dedicated non-interactive account cannot initialize the Intel NPU (Intel AI Boost) driver, so `runtime.device` = `npu` (or `auto` resolving to NPU) will not work under this service. To use the NPU, register with `register_task.ps1` under a local user account instead.

## API Usage

Once running, connect from any OpenAI-compatible client on your LAN:

```bash
# List models
curl http://<Windows_IP>:8000/v1/models

# Chat completions
curl http://<Windows_IP>:8000/v1/chat/completions \
  -H "Content-Type: application/json" \
  -d '{
    "model": "phi-4-mini",
    "messages": [{"role": "user", "content": "Hello!"}],
    "stream": false
  }'
```
