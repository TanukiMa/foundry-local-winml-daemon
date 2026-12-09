#Requires -RunAsAdministrator
[CmdletBinding()]
param(
    [string]$ConfigPath,
    [string[]]$RemoteAddress = @("LocalSubnet")
)

$ErrorActionPreference = "Stop"

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
    $ConfigPath = Join-Path $RepoRoot "config\config.json"
}

if (-not (Test-Path -Path $ConfigPath -PathType Leaf)) {
    Write-Error "Configuration file not found: $ConfigPath"
    exit 1
}

$Config = Get-Content -Path $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
$InternalHost = [string]$Config.server.internal_host
$InternalPort = [int]$Config.server.internal_port
$PublicPort = [int]$Config.server.public_port

Write-Host "Configuring portproxy: 0.0.0.0:$PublicPort -> ${InternalHost}:$InternalPort"
# Idempotently remove any existing rule on PublicPort
netsh interface portproxy delete v4tov4 listenaddress=0.0.0.0 listenport=$PublicPort 2>$null | Out-Null
netsh interface portproxy add v4tov4 listenaddress=0.0.0.0 listenport=$PublicPort connectaddress=$InternalHost connectport=$InternalPort

if ($LASTEXITCODE -ne 0) {
    Write-Error "Failed to add netsh portproxy rule (exit code: $LASTEXITCODE)."
    exit $LASTEXITCODE
}

$RuleName = "FoundryLocalWinMLDaemon-TCP-$PublicPort"
$ExistingRule = Get-NetFirewallRule -DisplayName $RuleName -ErrorAction SilentlyContinue
if ($ExistingRule) {
    Write-Host "Updating existing firewall rule '$RuleName'..."
    Set-NetFirewallRule -DisplayName $RuleName -Enabled True -Direction Inbound -Action Allow -RemoteAddress $RemoteAddress | Out-Null
}
else {
    Write-Host "Creating firewall rule '$RuleName' (RemoteAddress: $($RemoteAddress -join ', '))..."
    New-NetFirewallRule `
        -DisplayName $RuleName `
        -Direction Inbound `
        -Protocol TCP `
        -LocalPort $PublicPort `
        -Action Allow `
        -RemoteAddress $RemoteAddress `
        -Profile Private,Domain | Out-Null
}

Write-Host "Network setup completed successfully."
