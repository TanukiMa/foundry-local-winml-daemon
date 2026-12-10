#Requires -RunAsAdministrator
[CmdletBinding(DefaultParameterSetName = "Register")]
param(
    [Parameter(ParameterSetName = "Register")]
    [string]$ServiceName = "FoundryLocalWinMLDaemon",

    [Parameter(ParameterSetName = "Register")]
    [string]$ServiceUser = "foundry-daemon",

    [Parameter(ParameterSetName = "Register")]
    [string]$DeployDir = "$env:ProgramData\FoundryLocalWinMLDaemon",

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
            "SeServiceLogonRight"               = "*$Sid"
            "SeDenyInteractiveLogonRight"       = "*$Sid"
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

if ($Unregister) {
    $NssmExe = Find-NssmExecutable -RequestedPath $UnregisterNssmPath
    if ($NssmExe) {
        & $NssmExe stop $UnregisterServiceName 2>$null | Out-Null
        & $NssmExe remove $UnregisterServiceName confirm | Out-Null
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

$UvCmd = Get-Command uv -ErrorAction SilentlyContinue
if (-not $UvCmd) {
    Write-Error "'uv' command not found. Install uv before running register_service.ps1."
    exit 1
}

if (-not (Test-Path -Path $ConfigPath -PathType Leaf)) {
    if ([Environment]::UserInteractive) {
        $SelectAnswer = Read-Host "Configuration file '$ConfigPath' not found. Run interactive model selection ('--select-models') to generate it? [Y/n]"
        if ([string]::IsNullOrWhiteSpace($SelectAnswer) -or $SelectAnswer -match "^[Yy]") {
            Push-Location $RepoRoot
            try {
                & $UvCmd.Source run -m foundry_daemon.main --select-models --config $ConfigPath
            }
            finally {
                Pop-Location
            }
        }

        if (-not (Test-Path -Path $ConfigPath -PathType Leaf)) {
            $ExampleConfig = Join-Path $RepoRoot "config\config.example.json"
            if (Test-Path -Path $ExampleConfig -PathType Leaf) {
                $CopyAnswer = Read-Host "Copy '$ExampleConfig' to '$ConfigPath' as a baseline? [y/N]"
                if ($CopyAnswer -match "^[Yy]") {
                    $ConfigParent = Split-Path -Path $ConfigPath -Parent
                    if (-not [string]::IsNullOrWhiteSpace($ConfigParent)) {
                        New-Item -ItemType Directory -Path $ConfigParent -Force | Out-Null
                    }
                    Copy-Item -Path $ExampleConfig -Destination $ConfigPath -Force
                    Write-Host "Copied '$ExampleConfig' to '$ConfigPath'."
                }
            }
        }
    }

    if (-not (Test-Path -Path $ConfigPath -PathType Leaf)) {
        Write-Error "Configuration file not found: $ConfigPath"
        exit 1
    }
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

# 1. Deploy application files to dedicated production directory
Write-Host "Deploying application files to '$DeployDir'..."
New-Item -ItemType Directory -Path $DeployDir -Force | Out-Null

foreach ($FileName in @("pyproject.toml", "uv.lock", ".python-version", "README.md")) {
    $SrcFile = Join-Path $RepoRoot $FileName
    if (Test-Path -Path $SrcFile -PathType Leaf) {
        Copy-Item -Path $SrcFile -Destination (Join-Path $DeployDir $FileName) -Force
    }
}

foreach ($DirName in @("src", "scripts")) {
    $SrcDir = Join-Path $RepoRoot $DirName
    $DstDir = Join-Path $DeployDir $DirName
    if (Test-Path -Path $SrcDir -PathType Container) {
        Copy-Item -Path $SrcDir -Destination $DeployDir -Recurse -Force
    }
}

$DeployConfigDir = Join-Path $DeployDir "config"
New-Item -ItemType Directory -Path $DeployConfigDir -Force | Out-Null
$DeployConfigPath = Join-Path $DeployConfigDir "config.json"
Copy-Item -Path $ConfigPath -Destination $DeployConfigPath -Force

# 2. Build self-contained uv Python + venv inside DeployDir (no dependency on user profile)
Write-Host "Provisioning self-contained Python & venv in '$DeployDir'..."
$PrevPythonDir = $env:UV_PYTHON_INSTALL_DIR
$PrevCacheDir = $env:UV_CACHE_DIR
try {
    $env:UV_PYTHON_INSTALL_DIR = Join-Path $DeployDir "python"
    $env:UV_CACHE_DIR = Join-Path $DeployDir ".uv-cache"
    Push-Location $DeployDir
    & $UvCmd.Source sync --frozen --no-dev
    if ($LASTEXITCODE -ne 0) {
        throw "uv sync failed with exit code $LASTEXITCODE"
    }
}
finally {
    Pop-Location
    $env:UV_PYTHON_INSTALL_DIR = $PrevPythonDir
    $env:UV_CACHE_DIR = $PrevCacheDir
}

$DeployPython = Join-Path $DeployDir ".venv\Scripts\python.exe"
if (-not (Test-Path -Path $DeployPython -PathType Leaf)) {
    Write-Error "Deployed virtual environment Python not found at $DeployPython."
    exit 1
}

# 3. Create dedicated non-interactive local user with a strong random password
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

# 4. Grant SeServiceLogonRight and deny interactive / RDP logon
Write-Host "Configuring logon rights for '$ServiceUser' (service logon only, interactive/RDP denied)..."
Set-UserLogonRights -AccountName $ServiceUser

# 5. Grant NTFS permissions on DeployDir
Write-Host "Granting NTFS permissions on '$DeployDir'..."
icacls $DeployDir /grant "${ServiceUser}:(OI)(CI)RX" /T /Q | Out-Null
foreach ($WritableDir in @("logs", "data")) {
    $DirPath = Join-Path $DeployDir $WritableDir
    if (-not (Test-Path $DirPath)) {
        New-Item -ItemType Directory -Path $DirPath -Force | Out-Null
    }
    icacls $DirPath /grant "${ServiceUser}:(OI)(CI)M" /T /Q | Out-Null
}

# 6. Register Windows Service via NSSM
$AppArgs = "-m foundry_daemon.main --config `"$DeployConfigPath`""
& $NssmExe install $ServiceName $DeployPython $AppArgs | Out-Null
& $NssmExe set $ServiceName AppDirectory $DeployDir | Out-Null
& $NssmExe set $ServiceName ObjectName ".\$ServiceUser" $PlainPassword | Out-Null
& $NssmExe set $ServiceName Start SERVICE_AUTO_START | Out-Null
& $NssmExe set $ServiceName AppStdout (Join-Path $DeployDir "logs\service_stdout.log") | Out-Null
& $NssmExe set $ServiceName AppStderr (Join-Path $DeployDir "logs\service_stderr.log") | Out-Null
& $NssmExe set $ServiceName AppEnvironmentExtra "PYTHONUTF8=1" "PYTHONIOENCODING=utf-8" | Out-Null

$Svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
$SvcStatus = if ($Svc) { $Svc.Status } else { "Unknown" }
$CfgJson = Get-Content -Path $DeployConfigPath -Raw | ConvertFrom-Json
$InternalHost = $CfgJson.server.internal_host
$InternalPort = $CfgJson.server.internal_port
$PublicPort = $CfgJson.server.public_port

Write-Host ""
Write-Host "Registered Windows service '$ServiceName' running as '.\$ServiceUser' from '$DeployDir'."
Write-Host "  Service Status : $SvcStatus (not started automatically upon registration)"
Write-Host "  Listen Endpoint: http://${InternalHost}:${InternalPort} (public_port: $PublicPort)"
Write-Host "  Logs           : $(Join-Path $DeployDir 'logs\service_stdout.log') / service_stderr.log"
Write-Host ""
Write-Host "Next steps:"
Write-Host "  Start : Start-Service -Name $ServiceName"
Write-Host "  Status: Get-Service -Name $ServiceName"
