#Requires -RunAsAdministrator
[CmdletBinding(DefaultParameterSetName = "Register")]
param(
    [Parameter(ParameterSetName = "Register")]
    [string]$ServiceName = "FoundryLocalWinMLDaemon",

    [Parameter(ParameterSetName = "Register")]
    [string]$ServiceUser = "foundry-daemon",

    [Parameter(ParameterSetName = "Register")]
    [string]$ConfigPath,

    [Parameter(ParameterSetName = "Register")]
    [string]$NssmPath = "nssm.exe",

    [Parameter(ParameterSetName = "Unregister", Mandatory = $true)]
    [switch]$Unregister,

    [Parameter(ParameterSetName = "Unregister")]
    [string]$UnregisterServiceName = "FoundryLocalWinMLDaemon",

    [Parameter(ParameterSetName = "Unregister")]
    [switch]$RemoveUser,

    [Parameter(ParameterSetName = "Unregister")]
    [string]$UnregisterServiceUser = "foundry-daemon",

    [Parameter(ParameterSetName = "Unregister")]
    [string]$UnregisterNssmPath = "nssm.exe"
)

$ErrorActionPreference = "Stop"

function Set-UserLogonRights {
    param(
        [Parameter(Mandatory = $true)]
        [string]$AccountName
    )
    $Sid = (New-Object System.Security.Principal.NTAccount($AccountName)).Translate([System.Security.Principal.SecurityIdentifier]).Value
    $TempInf = Join-Path $env:TEMP "foundry_secpol_$([guid]::NewGuid().ToString('N')).inf"
    $TempDb = Join-Path $env:TEMP "foundry_secpol_$([guid]::NewGuid().ToString('N')).sdb"

    try {
        secedit /export /cfg $TempInf /areas USER_RIGHTS | Out-Null
        $Lines = Get-Content -Path $TempInf -Encoding Unicode

        $RightsToAdd = @{
            "SeServiceLogonRight"           = "*$Sid"
            "SeDenyInteractiveLogonRight"   = "*$Sid"
            "SeDenyRemoteInteractiveLogonRight" = "*$Sid"
        }

        $UpdatedLines = @()
        $SeenKeys = @{}
        foreach ($Line in $Lines) {
            $Matched = $false
            foreach ($Key in $RightsToAdd.Keys) {
                if ($Line -match "^\s*$Key\s*=\s*(.*)$") {
                    $SeenKeys[$Key] = $true
                    $Existing = $Matches[1].Trim()
                    $SidToken = $RightsToAdd[$Key]
                    if ($Existing -notmatch [regex]::Escape($SidToken)) {
                        $NewVal = if ([string]::IsNullOrWhiteSpace($Existing)) { $SidToken } else { "$Existing,$SidToken" }
                        $UpdatedLines += "$Key = $NewVal"
                    }
                    else {
                        $UpdatedLines += $Line
                    }
                    $Matched = $true
                    break
                }
            }
            if (-not $Matched) {
                $UpdatedLines += $Line
            }
        }

        foreach ($Key in $RightsToAdd.Keys) {
            if (-not $SeenKeys.ContainsKey($Key)) {
                $UpdatedLines += "$Key = $($RightsToAdd[$Key])"
            }
        }

        $UpdatedLines | Set-Content -Path $TempInf -Encoding Unicode
        secedit /configure /db $TempDb /cfg $TempInf /areas USER_RIGHTS | Out-Null
    }
    finally {
        Remove-Item -Path $TempInf, $TempDb -Force -ErrorAction SilentlyContinue
    }
}

if ($Unregister) {
    $NssmCmd = Get-Command $UnregisterNssmPath -ErrorAction SilentlyContinue
    if ($NssmCmd) {
        & $NssmCmd.Source stop $UnregisterServiceName 2>$null | Out-Null
        & $NssmCmd.Source remove $UnregisterServiceName confirm | Out-Null
        Write-Host "Removed Windows service '$UnregisterServiceName'."
    }
    else {
        sc.exe stop $UnregisterServiceName 2>$null | Out-Null
        sc.exe delete $UnregisterServiceName | Out-Null
        Write-Host "Deleted Windows service '$UnregisterServiceName' via sc.exe."
    }

    if ($RemoveUser) {
        $ExistingUser = Get-LocalUser -Name $UnregisterServiceUser -ErrorAction SilentlyContinue
        if ($ExistingUser) {
            Remove-LocalUser -Name $UnregisterServiceUser
            Write-Host "Removed local user '$UnregisterServiceUser'."
        }
    }
    exit 0
}

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
    $ConfigPath = Join-Path $RepoRoot "config\config.json"
}

if (-not (Test-Path -Path $ConfigPath -PathType Leaf)) {
    Write-Error "Configuration file not found: $ConfigPath"
    exit 1
}

$VenvPython = Join-Path $RepoRoot ".venv\Scripts\python.exe"
if (-not (Test-Path -Path $VenvPython -PathType Leaf)) {
    Write-Error "Virtual environment Python not found at $VenvPython. Run 'uv sync --frozen' first."
    exit 1
}

function Find-NssmExecutable {
    param([string]$RequestedPath)
    $Cmd = Get-Command $RequestedPath -ErrorAction SilentlyContinue
    if ($Cmd) { return $Cmd.Source }

    if ($RequestedPath -eq "nssm.exe") {
        $Candidates = @(
            "$env:ProgramFiles\WinGet\Links\nssm.exe",
            "$env:LOCALAPPDATA\Microsoft\WinGet\Links\nssm.exe"
        )
        foreach ($Candidate in $Candidates) {
            if (Test-Path -Path $Candidate -PathType Leaf) { return $Candidate }
        }
        $PkgRoots = @("$env:ProgramFiles\WinGet\Packages", "$env:LOCALAPPDATA\Microsoft\WinGet\Packages")
        foreach ($Root in $PkgRoots) {
            if (Test-Path $Root) {
                $Found = Get-ChildItem -Path $Root -Filter "nssm.exe" -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
                if ($Found) { return $Found.FullName }
            }
        }
    }
    return $null
}

$NssmExe = Find-NssmExecutable -RequestedPath $NssmPath
if (-not $NssmExe -and (Get-Command winget -ErrorAction SilentlyContinue) -and [Environment]::UserInteractive) {
    $Answer = Read-Host "NSSM ('$NssmPath') was not found. Install it via 'winget install --scope machine NSSM.NSSM'? [Y/n]"
    if ([string]::IsNullOrWhiteSpace($Answer) -or $Answer -match "^[Yy]") {
        winget install --id NSSM.NSSM --scope machine -e --accept-source-agreements --accept-package-agreements
        $MachinePath = [Environment]::GetEnvironmentVariable("Path", "Machine")
        $UserPath = [Environment]::GetEnvironmentVariable("Path", "User")
        $env:PATH = "$MachinePath;$UserPath"
        $NssmExe = Find-NssmExecutable -RequestedPath $NssmPath
    }
}
if (-not $NssmExe) {
    Write-Error "NSSM ('$NssmPath') not found. Install it (e.g., 'winget install --scope machine NSSM.NSSM') or pass -NssmPath."
    exit 1
}

# 1. Create dedicated non-interactive local user with a strong random password
$RngBytes = New-Object byte[] 24
[System.Security.Cryptography.RandomNumberGenerator]::Fill($RngBytes)
$PlainPassword = [Convert]::ToBase64String($RngBytes) + "!a1A"
$SecurePassword = ConvertTo-SecureString $PlainPassword -AsPlainText -Force

$ExistingUser = Get-LocalUser -Name $ServiceUser -ErrorAction SilentlyContinue
if (-not $ExistingUser) {
    New-LocalUser `
        -Name $ServiceUser `
        -Password $SecurePassword `
        -FullName "Foundry Local WinML Daemon Service Account" `
        -Description "Foundry Local WinML Daemon service account" `
        -PasswordNeverExpires `
        -UserMayNotChangePassword | Out-Null
    Write-Host "Created dedicated local user '$ServiceUser'."
}
else {
    Set-LocalUser -Name $ServiceUser -Password $SecurePassword -PasswordNeverExpires $true
    Write-Host "Updated password for existing local user '$ServiceUser'."
}

# 2. Grant SeServiceLogonRight and deny interactive / RDP logon
Write-Host "Configuring logon rights for '$ServiceUser' (service logon only, interactive/RDP denied)..."
Set-UserLogonRights -AccountName $ServiceUser

# 3. Grant NTFS permissions on repository directories and base Python (uv trampoline target)
Write-Host "Granting NTFS permissions on '$RepoRoot'..."
icacls $RepoRoot /grant "${ServiceUser}:(OI)(CI)RX" /T /Q | Out-Null
$PyVenvCfg = Join-Path $RepoRoot ".venv\pyvenv.cfg"
if (Test-Path -Path $PyVenvCfg -PathType Leaf) {
    $HomeLine = Get-Content -Path $PyVenvCfg | Where-Object { $_ -match '^\s*home\s*=\s*(.+)$' } | Select-Object -First 1
    if ($HomeLine -match '^\s*home\s*=\s*(.+)$') {
        $BasePythonDir = $Matches[1].Trim()
        if (Test-Path -Path $BasePythonDir -PathType Container) {
            Write-Host "Granting NTFS RX permissions on base Python '$BasePythonDir'..."
            icacls $BasePythonDir /grant "${ServiceUser}:(OI)(CI)RX" /T /Q | Out-Null
        }
    }
}
foreach ($WritableDir in @("logs", "data")) {
    $DirPath = Join-Path $RepoRoot $WritableDir
    if (-not (Test-Path $DirPath)) {
        New-Item -ItemType Directory -Path $DirPath -Force | Out-Null
    }
    icacls $DirPath /grant "${ServiceUser}:(OI)(CI)M" /T /Q | Out-Null
}

# 4. Register Windows Service via NSSM
$AppArgs = "-m foundry_daemon.main --config `"$ConfigPath`""
& $NssmExe install $ServiceName $VenvPython $AppArgs | Out-Null
& $NssmExe set $ServiceName AppDirectory $RepoRoot | Out-Null
& $NssmExe set $ServiceName ObjectName ".\$ServiceUser" $PlainPassword | Out-Null
& $NssmExe set $ServiceName Start SERVICE_AUTO_START | Out-Null
& $NssmExe set $ServiceName AppStdout (Join-Path $RepoRoot "logs\service_stdout.log") | Out-Null
& $NssmExe set $ServiceName AppStderr (Join-Path $RepoRoot "logs\service_stderr.log") | Out-Null

Write-Host "Registered Windows service '$ServiceName' running as '.\$ServiceUser'."
Write-Host "Start the service with: Start-Service -Name $ServiceName"
