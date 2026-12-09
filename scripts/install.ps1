#Requires -Version 5.1
[CmdletBinding()]
param(
    [switch]$Uninstall
)

$ErrorActionPreference = "Stop"

$RepoUrl = if ($env:FOUNDRY_DAEMON_REPO_URL) {
    $env:FOUNDRY_DAEMON_REPO_URL
} else {
    "https://github.com/TanukiMa/foundry-local-winml-daemon.git"
}

$InstallDir = if ($env:FOUNDRY_DAEMON_HOME) {
    $env:FOUNDRY_DAEMON_HOME
} else {
    Join-Path $env:LOCALAPPDATA "foundry-local-winml-daemon"
}

function Invoke-ElevatedScript {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ScriptPath,
        [string[]]$Arguments = @()
    )
    $IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator
    )
    if ($IsAdmin) {
        & $ScriptPath @Arguments
        return
    }
    $PwshExe = (Get-Process -Id $PID).Path
    $ArgList = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$ScriptPath`"") + $Arguments
    Start-Process -FilePath $PwshExe -ArgumentList $ArgList -Verb RunAs -Wait
}

if ($Uninstall) {
    Write-Host "=== Uninstalling Foundry Local WinML Daemon ===" -ForegroundColor Yellow
    if (Test-Path $InstallDir) {
        $NetScript = Join-Path $InstallDir "scripts\setup_network.ps1"
        if (Test-Path $NetScript) {
            Invoke-ElevatedScript -ScriptPath $NetScript -Arguments @("-Action", "Uninstall")
        }
        Remove-Item -Path $InstallDir -Recurse -Force
        Write-Host "Removed $InstallDir" -ForegroundColor Green
    }
    else {
        Write-Host "Install directory not found: $InstallDir"
    }
    exit 0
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

# 5. Ask whether to expose the API externally (configure portproxy & firewall)
if ([Environment]::UserInteractive) {
    $Answer = Read-Host "外部公開しますか？ (Configure portproxy & Windows Firewall) [Y/n]"
    if ([string]::IsNullOrWhiteSpace($Answer) -or $Answer -match "^[Yy]") {
        $NetScript = Join-Path $InstallDir "scripts\setup_network.ps1"
        if (Test-Path $NetScript) {
            Invoke-ElevatedScript -ScriptPath $NetScript -Arguments @("-Action", "Enable")
        }
    }
    else {
        Write-Host "Skipped external network exposure. You can enable it later via .\scripts\setup_network.ps1 -Action Enable"
    }
}

Write-Host "`nInstallation complete!" -ForegroundColor Green
Write-Host "Next steps:"
Write-Host "  1. cd `"$InstallDir`""
Write-Host "  2. (Optional) Select models interactively: uv run python -m foundry_daemon.main --select-models"
Write-Host "  3. Run daemon: .\scripts\run_daemon.ps1"
Write-Host "     Or register as Task Scheduler / Windows Service:"
Write-Host "       .\scripts\register_task.ps1"
Write-Host "       .\scripts\register_service.ps1  (Admin, requires NSSM)"
