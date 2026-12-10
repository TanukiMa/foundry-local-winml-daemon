[CmdletBinding(DefaultParameterSetName = "Register")]
param(
    [Parameter(ParameterSetName = "Register")]
    [string]$TaskName = "FoundryLocalWinMLDaemon",

    [Parameter(ParameterSetName = "Register")]
    [string]$User = "$env:USERDOMAIN\$env:USERNAME",

    [Parameter(ParameterSetName = "Register")]
    [string]$ConfigPath,

    [Parameter(ParameterSetName = "Unregister", Mandatory = $true)]
    [switch]$Unregister,

    [Parameter(ParameterSetName = "Unregister")]
    [string]$UnregisterTaskName = "FoundryLocalWinMLDaemon"
)

$ErrorActionPreference = "Stop"

if ($Unregister) {
    $Existing = Get-ScheduledTask -TaskName $UnregisterTaskName -ErrorAction SilentlyContinue
    if ($Existing) {
        Unregister-ScheduledTask -TaskName $UnregisterTaskName -Confirm:$false
        Write-Host "Unregistered scheduled task '$UnregisterTaskName'."
    }
    else {
        Write-Warning "Scheduled task '$UnregisterTaskName' does not exist."
    }
    exit 0
}

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$RunScript = Join-Path $RepoRoot "scripts\run_daemon.ps1"
if (-not (Test-Path -Path $RunScript -PathType Leaf)) {
    Write-Error "Daemon launcher script not found: $RunScript"
    exit 1
}

$PwshCmd = Get-Command pwsh.exe -ErrorAction SilentlyContinue
$ShellExe = if ($PwshCmd) { $PwshCmd.Source } else { (Get-Command powershell.exe).Source }

$Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$RunScript`""
if (-not [string]::IsNullOrWhiteSpace($ConfigPath)) {
    $Arguments += " -ConfigPath `"$ConfigPath`""
}

$Action = New-ScheduledTaskAction -Execute $ShellExe -Argument $Arguments -WorkingDirectory $RepoRoot
$Trigger = New-ScheduledTaskTrigger -AtLogOn -User $User
$Settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit (New-TimeSpan -Seconds 0) `
    -RestartCount 3 `
    -RestartInterval (New-TimeSpan -Minutes 1) `
    -StartWhenAvailable

# Run under the current user's interactive session so standard users can register without admin rights and NPU drivers remain accessible.
$Principal = New-ScheduledTaskPrincipal -UserId $User -LogonType InteractiveToken -RunLevel Limited

Register-ScheduledTask `
    -TaskName $TaskName `
    -Action $Action `
    -Trigger $Trigger `
    -Settings $Settings `
    -Principal $Principal `
    -Force | Out-Null

Write-Host "Registered scheduled task '$TaskName' for user '$User' (AtLogOn, InteractiveToken, Limited) using '$ShellExe'."
