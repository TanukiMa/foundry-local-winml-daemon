# AGENTS.md - Foundry Local WinML OpenAI-Compatible Daemon

## 1. Project Overview
A background daemon service running on Windows 11 that utilizes the official PyPI `foundry-local-sdk-winml` package to load general-purpose local LLMs in-process and expose an OpenAI-compatible REST API (`/v1/chat/completions`, `/v1/models`, etc.) to external hosts on the local network.

- **Version Control:** Managed via GitHub repository (`pyproject.toml` and `uv.lock` are committed; operational `config/config.json`, `logs/`, and `data/model_cache/` are excluded via `.gitignore`).
- **Separation of Concerns:**
  - **OS Control Layer (PowerShell):** Windows Task Scheduler registration, daemon launcher wrapper (`run_daemon.ps1`), `netsh interface portproxy` rules, and Windows Defender Firewall configuration.
  - **LLM Runtime Control Layer (Python):** `config.json` validation, Execution Provider (EP) registration, hardware device (`npu`/`gpu`/`cpu`) and model variant selection, context length and inference parameter control, and OpenAI-compatible Web service lifecycle management.
- **Single Source of Truth (SSOT):** Both PowerShell scripts and the Python application read from the exact same `config/config.json` to prevent port or path configuration drift.

## 2. Python Dependency & Engineering Rules (STRICT)
- **Package Manager (`uv` Only):**
  - The Python project, virtual environment (`.venv`), and all dependencies must be managed exclusively via **`uv` (PEP 621 `pyproject.toml` + `uv.lock`)**.
  - Always use `uv add`, `uv remove`, and `uv sync` to manage dependencies. Never use `pip install` or manually maintain `requirements.txt`.
  - Execute scripts using `uv run` or directly via `.venv\Scripts\python.exe`.
- **PyPI Source & Package Selection:**
  - All third-party Python libraries must be sourced from the official **PyPI (https://pypi.org/)**. Do not use direct Git URLs or vendor unpublished binaries.
  - **Core Package:** `foundry-local-sdk-winml` (imported in Python as `from foundry_local_sdk import ...`).
  - **CRITICAL:** The standard `foundry-local-sdk` and Windows ML `foundry-local-sdk-winml` have conflicting dependencies (e.g., `onnxruntime-core`). **Never install both in the same environment.** Do not confuse them with the unrelated third-party `foundry-local` package.
  - Do not rely on external CLI binaries (`foundry.exe`). Everything must run self-contained within the Python SDK.
- **No Reinventing the Wheel:**
  - Use standard library features and established PyPI packages instead of writing custom implementations:
    - **HTTP / OpenAI-Compatible REST Server:** Use the built-in server via `FoundryLocalManager.start_web_service()`. Do not build a custom API server or proxy wrapper using FastAPI or Flask.
    - **Configuration Validation & Parsing:** Use `pydantic` (PyPI) `BaseModel` schemas. Do not write manual `dict.get()` chains or custom validators.
    - **Log Rotation:** Use Python standard library `logging.handlers.RotatingFileHandler`.
    - **CLI Argument Parsing:** Use Python standard library `argparse`.
    - **Signal Handling & Shutdown Hooks:** Use Python standard library `signal`.

## 3. Repository Structure
```text
.
├── AGENTS.md                  # This specification document
├── .python-version            # Python version pin managed by uv
├── pyproject.toml             # PEP 621 project and dependency definition
├── uv.lock                    # uv lockfile (tracked in Git)
├── config/
│   ├── config.example.json    # Configuration template (tracked in Git)
│   └── config.json            # Operational configuration (gitignored)
├── src/
│   └── foundry_daemon/
│       ├── __init__.py
│       ├── config.py          # Pydantic JSON configuration validation
│       ├── engine.py          # FoundryLocalManager, device selection, context control
│       └── main.py            # Daemon entry point and signal handling
├── scripts/
│   ├── run_daemon.ps1         # Launcher wrapper invoked by Task Scheduler (thin OS layer)
│   ├── setup_network.ps1      # portproxy & Windows Firewall setup (requires Admin)
│   ├── register_task.ps1      # Task Scheduler daemon registration/unregistration script
│   └── register_service.ps1   # Windows Service registration with dedicated non-interactive user
└── logs/                      # Runtime log output directory (gitignored)
```

## 4. OS Control Layer Specification (PowerShell)

### 4.1 Daemon Launcher Wrapper (`scripts/run_daemon.ps1`)
A thin wrapper invoked by Windows Task Scheduler that prepares the working environment and synchronously executes the Python daemon.
- **Parameters:** `-ConfigPath` (Default: `<RepoRoot>\config\config.json`)
- **Execution Flow (Mandatory):**
  1. **Pin Working Directory:** Resolve the repository root from `$PSScriptRoot` and execute `Set-Location` (prevents Task Scheduler's default `C:\Windows\System32` working directory issue).
  2. **Pre-flight Validation:**
     - Verify the existence of `config.json` and `.venv\Scripts\python.exe`. If missing, log an actionable error (prompting `uv sync --frozen` if `.venv` is missing) and exit immediately with `exit 1`.
     - Parse `config.json` via `Get-Content $ConfigPath -Raw | ConvertFrom-Json` and ensure the log output directory (`logs/`) exists.
  3. **Network Consistency Check (Warning Only):**
     - Inspect `netsh interface portproxy show v4tov4`. If no forwarding rule exists for `public_port` -> `internal_host:internal_port`, log a warning advising the operator to run `setup_network.ps1` (do not abort execution so non-admin testing remains possible).
  4. **Synchronous Python Process Execution (CRITICAL):**
     - Do **not** use `Start-Process`. Use the call operator `&` for foreground synchronous execution (invoking `.venv\Scripts\python.exe` directly avoids extra wrapper processes or console window artifacts):
       ```powershell
       & $VenvPython -m foundry_daemon.main --config $ConfigPath
       $ExitCode = $LASTEXITCODE
       exit $ExitCode
       ```
     - This ensures Task Scheduler accurately tracks daemon liveness and propagates non-zero exit codes to trigger automatic restart policies.
     - Use `python.exe` (not `pythonw.exe`) so `stdout`/`stderr` can be captured; window suppression is handled by Task Scheduler's non-interactive logon settings.

### 4.2 Network Setup (`scripts/setup_network.ps1`)
- Must include `#Requires -RunAsAdministrator`.
- Read `server.internal_host`, `server.internal_port`, and `server.public_port` from `config.json`.
- Idempotently remove any existing `portproxy` rule on `public_port`, then add:
  `netsh interface portproxy add v4tov4 listenaddress=0.0.0.0 listenport=<public_port> connectaddress=<internal_host> connectport=<internal_port>`
- Idempotently create or update a Windows Defender Firewall inbound rule (`New-NetFirewallRule`) allowing TCP traffic on `public_port` (support an optional `-RemoteAddress` parameter to restrict access to trusted LAN subnets).

### 4.3 Task Scheduler Registration (`scripts/register_task.ps1`)
- Register a scheduled task executing `pwsh.exe` (falling back to `powershell.exe` if PowerShell 7 is absent) with arguments:
  `-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "<RepoRoot>\scripts\run_daemon.ps1"`
- **Triggers & Settings:**
  - Trigger: At system startup (`AtStartup`).
  - Settings: Auto-restart on failure (1-minute interval, up to 3 retries) and unlimited execution duration (`ExecutionTimeLimit = 0`).
  - **CRITICAL (NPU Driver Access):** Intel NPU (Intel AI Boost) drivers often fail to initialize in Session 0 (`SYSTEM` account). Configure the task to run whether the user is logged on or not under a standard or admin local user account that has valid NPU driver access.

## 5. LLM Runtime Control Specification (Python)

### 5.1 Hardware / Device Selection (`runtime.device`)
- Allowed values: `"auto" | "npu" | "gpu" | "cpu"`
- **Implementation Rules:**
  1. Call `manager.download_and_register_eps()` at startup to provision and register Execution Providers (Windows ML / OpenVINO / DirectML / QNN), then inspect `manager.discover_eps()`.
  2. If `"auto"`: Inspect registered EPs from `manager.discover_eps()` and automatically select the best available target device in priority order (`npu` -> `gpu` -> `cpu`), treating `OpenVINOExecutionProvider` / `QNN` as NPU-capable first, followed by `CUDA` / `DML` / `WebGpu` / `TensorRT` as GPU, and `cpu` as fallback.
  3. Select the hardware-matching model variant (`NPU`: `openvino-npu` / `qnn-npu`; `GPU`: `cuda` / `dml` / `openvino-gpu`; `CPU`: `cpu`) via `model.select_variant(...)`. When `strict_device` is `true`, raise an exception and exit with a non-zero status code if no matching variant exists rather than silently falling back.

### 5.2 Model Selection (`model`)
- `alias`: Default catalog model alias (e.g., `"qwen2.5-7b-instruct"`, `"phi-4-mini"`).
- `device_aliases`: Optional per-device model alias mapping (e.g., `{"npu": "phi-4-mini", "gpu": "qwen2.5-7b-instruct", "cpu": "phi-4-mini"}`) resolved after target device detection. Falls back to `alias` if the target device is not mapped. Can be configured interactively via `uv run -m foundry_daemon.main --select-models`, which displays `[NPU, GPU, CPU]` support per model.
- `variant_id`: Optional explicit variant ID override (if non-null, takes precedence over `alias` / `device_aliases` + `device` resolution using `catalog.get_model_variant(variant_id)`).
- `auto_download`: When `true`, automatically download the model via `model.download()` if `not model.is_cached`.

### 5.3 Context Length & Inference Parameters (`parameters`)
1. **Context Length Control (`context_length`):**
   - If `parameters.context_length` is specified, back up `genai_config.json` (`.bak`) inside the cached model directory prior to loading, update `search.max_length` to the configured value (clamped to the model's supported maximum), and then invoke `model.load()`. Always compute values from the `.bak` file so that raising or removing an override takes effect on the next start.
2. **Default Inference Parameters (`temperature`, `top_p`, `top_k`, `repetition_penalty`, `seed`):**
   - Apply configured defaults into the `search` section of `genai_config.json` so they take effect whenever incoming REST API requests omit those parameters. Write `seed` as `random_seed`.
   - **CRITICAL:** Only write `search` keys that ONNX Runtime GenAI recognizes. Unknown keys such as `max_new_tokens` or `seed` make model loading fail.
   - Models whose `genai_config.json` sets `do_sample: false` always decode greedily, so `temperature`, `top_p`, and `top_k` have no effect on them.
3. **`max_tokens`:** Not applied, because `genai_config.json` has no equivalent setting. Log a warning when it is set; clients must send `max_tokens` in each request.

### 5.4 Lifecycle & Graceful Shutdown
- Initialize the SDK via `Configuration(app_name=..., model_cache_dir=..., logs_dir=..., log_level=..., web=Configuration.WebService(urls=f"http://{internal_host}:{internal_port}"))` and start the server with `manager.start_web_service()`. Convert `runtime.log_level` to the SDK's `LogLevel` names (e.g., `INFO` -> `Information`) via `SDK_LOG_LEVELS`.
- Multiple instances (e.g., NPU, GPU, and CPU daemons running concurrently) are supported by launching each with its own `--config` file (`runtime.device` and distinct `server.internal_port` / `server.public_port`).
- Upon receiving `SIGINT`, `SIGTERM`, or `SIGBREAK`, execute cleanup strictly in the order: `manager.stop_web_service()` -> `model.unload()` -> `manager.close()` to prevent NPU/GPU memory leaks, then exit with code `0`.

## 6. Verification Checklist (Definition of Done)
1. `uv sync` cleanly resolves and installs all dependencies (`foundry-local-sdk-winml`, `pydantic`, etc.) from PyPI and produces a reproducible `uv.lock`.
2. Switching `runtime.device` in `config.json` between `"npu"`, `"gpu"`, and `"cpu"` loads the corresponding hardware-optimized model variant.
3. After running `scripts/setup_network.ps1`, external hosts on the LAN can successfully query `GET http://<Windows_IP>:<public_port>/v1/models` and `POST http://<Windows_IP>:<public_port>/v1/chat/completions` (both `stream: true` and `false`).
4. Running `scripts/run_daemon.ps1` directly or via Task Scheduler works regardless of the initial working directory and propagates Python non-zero exit codes to Task Scheduler's "Last Run Result".
5. Stopping the daemon cleanly releases NPU/GPU memory and leaves zero orphaned processes.