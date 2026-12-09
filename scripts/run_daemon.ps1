[CmdletBinding()]
param(
    [string]$ConfigPath
)

$ErrorActionPreference = "Stop"

# 1. Pin working directory to repository root (prevents Task Scheduler C:\Windows\System32 issue)
$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
Set-Location -Path $RepoRoot

if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
    $ConfigPath = Join-Path $RepoRoot "config\config.json"
}

# 2. Pre-flight validation
if (-not (Test-Path -Path $ConfigPath -PathType Leaf)) {
    Write-Error "Configuration file not found: $ConfigPath. Copy config\config.example.json to config\config.json and edit it."
    exit 1
}

$VenvPython = Join-Path $RepoRoot ".venv\Scripts\python.exe"
if (-not (Test-Path -Path $VenvPython -PathType Leaf)) {
    Write-Error "Virtual environment Python not found at $VenvPython. Run 'uv sync --frozen' in $RepoRoot first."
    exit 1
}

try {
    $Config = Get-Content -Path $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
}
catch {
    Write-Error "Failed to parse JSON configuration at ${ConfigPath}: $_"
    exit 1
}

$LogDir = if ($Config.logging -and $Config.logging.dir) { $Config.logging.dir } else { "logs" }
$ResolvedLogDir = if ([System.IO.Path]::IsPathRooted($LogDir)) { $LogDir } else { Join-Path $RepoRoot $LogDir }
if (-not (Test-Path -Path $ResolvedLogDir)) {
    New-Item -ItemType Directory -Path $ResolvedLogDir -Force | Out-Null
}

# 3. Network consistency check (warning only)
$InternalHost = if ($Config.server.internal_host) { $Config.server.internal_host } else { "127.0.0.1" }
$InternalPort = if ($Config.server.internal_port) { [string]$Config.server.internal_port } else { "8001" }
$PublicPort = if ($Config.server.public_port) { [string]$Config.server.public_port } else { "8000" }

try {
    $PortProxyOutput = netsh interface portproxy show v4tov4 2>$null | Out-String
    $HasRule = ($PortProxyOutput -match [regex]::Escape($PublicPort)) -and ($PortProxyOutput -match [regex]::Escape($InternalPort))
    if (-not $HasRule) {
        Write-Warning "No netsh portproxy rule found for public port $PublicPort -> ${InternalHost}:${InternalPort}. Run scripts\setup_network.ps1 as Administrator to expose the API on the LAN."
    }
}
catch {
    Write-Warning "Could not inspect netsh portproxy rules: $_"
}

# 4. Synchronous Python process execution (foreground, propagates exit code)
& $VenvPython -m foundry_daemon.main --config $ConfigPath
$ExitCode = $LASTEXITCODE
exit $ExitCode
