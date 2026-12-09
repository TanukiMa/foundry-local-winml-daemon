#Requires -RunAsAdministrator
[CmdletBinding()]
param(
    [ValidateSet("Enable", "Disable", "Uninstall")]
    [string]$Action = "Enable",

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
$RuleName = "FoundryLocalWinMLDaemon-TCP-$PublicPort"

if ($Action -eq "Disable") {
    Write-Host "Disabling external access on port $PublicPort..."
    netsh interface portproxy delete v4tov4 listenaddress=0.0.0.0 listenport=$PublicPort 2>$null | Out-Null
    $ExistingRule = Get-NetFirewallRule -DisplayName $RuleName -ErrorAction SilentlyContinue
    if ($ExistingRule) {
        Disable-NetFirewallRule -DisplayName $RuleName | Out-Null
        Write-Host "Disabled firewall rule '$RuleName'."
    }
    Write-Host "External access disabled."
    exit 0
}

if ($Action -eq "Uninstall") {
    Write-Host "Removing network configuration for port $PublicPort..."
    netsh interface portproxy delete v4tov4 listenaddress=0.0.0.0 listenport=$PublicPort 2>$null | Out-Null
    $ExistingRule = Get-NetFirewallRule -DisplayName $RuleName -ErrorAction SilentlyContinue
    if ($ExistingRule) {
        Remove-NetFirewallRule -DisplayName $RuleName | Out-Null
        Write-Host "Removed firewall rule '$RuleName'."
    }
    Write-Host "Network configuration uninstalled."
    exit 0
}

# Action -eq "Enable"
Write-Host "Enabling portproxy: 0.0.0.0:$PublicPort -> ${InternalHost}:$InternalPort"
netsh interface portproxy delete v4tov4 listenaddress=0.0.0.0 listenport=$PublicPort 2>$null | Out-Null
netsh interface portproxy add v4tov4 listenaddress=0.0.0.0 listenport=$PublicPort connectaddress=$InternalHost connectport=$InternalPort

if ($LASTEXITCODE -ne 0) {
    Write-Error "Failed to add netsh portproxy rule (exit code: $LASTEXITCODE)."
    exit $LASTEXITCODE
}

$ExistingRule = Get-NetFirewallRule -DisplayName $RuleName -ErrorAction SilentlyContinue
if ($ExistingRule) {
    Write-Host "Enabling and updating firewall rule '$RuleName'..."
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

Write-Host "External access enabled successfully."
