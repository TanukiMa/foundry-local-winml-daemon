#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"

$RepoUrl = if ($env:FOUNDRY_DAEMON_REPO_URL) {
    $env:FOUNDRY_DAEMON_REPO_URL
} else {
    "https://github.com/Matan/foundry-local-winml-daemon.git"
}

$InstallDir = if ($env:FOUNDRY_DAEMON_HOME) {
    $env:FOUNDRY_DAEMON_HOME
} else {
    Join-Path $env:LOCALAPPDATA "foundry-local-winml-daemon"
}

Write-Host "=== Foundry Local WinML Daemon Installer ===" -ForegroundColor Cyan
Write-Host "Install directory: $InstallDir"

# 1. Ensure Git is available
if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
    Write-Error "Git is required but not found in PATH. Install it with: winget install Git.Git"
    exit 1
}

# 2. Ensure uv is available (install automatically if missing)
if (-not (Get-Command uv -ErrorAction SilentlyContinue)) {
    Write-Host "Installing uv..." -ForegroundColor Yellow
    Invoke-RestMethod https://astral.sh/uv/install.ps1 | Invoke-Expression
    $UvBin = Join-Path $env:USERPROFILE ".local\bin"
    if (Test-Path $UvBin) {
        $env:PATH = "$UvBin;$env:PATH"
    }
    if (-not (Get-Command uv -ErrorAction SilentlyContinue)) {
        Write-Error "uv was installed but is not in PATH. Restart your terminal and re-run the installer."
        exit 1
    }
}

# 3. Clone or update repository
if (Test-Path (Join-Path $InstallDir ".git")) {
    Write-Host "Updating existing repository in $InstallDir..."
    git -C $InstallDir pull --ff-only
}
elseif (Test-Path $InstallDir) {
    Write-Error "Target directory '$InstallDir' already exists and is not a git repository."
    exit 1
}
else {
    Write-Host "Cloning repository into $InstallDir..."
    git clone $RepoUrl $InstallDir
}

# 4. Sync Python dependencies via uv
Push-Location $InstallDir
try {
    Write-Host "Syncing Python dependencies with uv..."
    uv sync --frozen

    $ConfigPath = Join-Path $InstallDir "config\config.json"
    $ExamplePath = Join-Path $InstallDir "config\config.example.json"
    if (-not (Test-Path $ConfigPath) -and (Test-Path $ExamplePath)) {
        Copy-Item -Path $ExamplePath -Destination $ConfigPath
        Write-Host "Created default config at $ConfigPath"
    }
}
finally {
    Pop-Location
}

Write-Host "`nInstallation complete!" -ForegroundColor Green
Write-Host "Next steps:"
Write-Host "  1. cd `"$InstallDir`""
Write-Host "  2. (Optional) Select models interactively: uv run python -m foundry_daemon.main --select-models"
Write-Host "  3. (Admin) Setup LAN network: .\scripts\setup_network.ps1"
Write-Host "  4. Run daemon: .\scripts\run_daemon.ps1"
Write-Host "     Or register as Task Scheduler / Windows Service:"
Write-Host "       .\scripts\register_task.ps1"
Write-Host "       .\scripts\register_service.ps1  (Admin, requires NSSM)"
