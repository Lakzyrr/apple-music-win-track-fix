param(
    [ValidateSet('Install', 'Update', 'Check', 'EnableAutoUpdate', 'DisableAutoUpdate', 'Uninstall')]
    [string]$Action = 'Install',
    [switch]$Force,
    [switch]$SkipIfRunning,
    [switch]$NoLaunch,
    [switch]$EnableAutoUpdate
)

$ErrorActionPreference = 'Stop'

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$PackageName = 'AppleInc.AppleMusicWin'
$PackageFamilyName = 'AppleInc.AppleMusicWin_nzyj5cx40ttqa'
$StoreProductId = '9PFHDD62MXS1'
$TaskName = 'AppleMusicTrackFix-AutoUpdate'

$BaseDir = Join-Path $env:LOCALAPPDATA 'AppleMusicTrackFix'
$AppDir = Join-Path $BaseDir 'App'
$AppPrevDir = Join-Path $BaseDir 'App.prev'
$BackupDir = Join-Path $BaseDir 'AppDataBackup'
$InstalledScriptsDir = Join-Path $BaseDir 'scripts'
$LogFile = Join-Path $BaseDir 'updater.log'
$LocalDataDir = Join-Path $env:LOCALAPPDATA "Packages\$PackageFamilyName"

. (Join-Path $ScriptDir 'StoreClient.ps1')

function Write-Log {
    param([string]$Message)
    $line = "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] $Message"
    Write-Host $line
    try {
        if (-not (Test-Path $BaseDir)) {
            New-Item -ItemType Directory -Path $BaseDir -Force | Out-Null
        }
        Add-Content -Path $LogFile -Value $line -Encoding UTF8
    } catch {
        # Logging failure should not abort the operation.
    }
}

function Initialize-Patcher {
    if (-not ('AppleMusicTrackFix.PePatcher' -as [type])) {
        $csPath = Join-Path $ScriptDir 'PePatcher.cs'
        Add-Type -Path $csPath
    }
}

function Test-DeveloperMode {
    $val = (Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\AppModelUnlock' -ErrorAction SilentlyContinue).AllowDevelopmentWithoutDevLicense
    return ($val -eq 1)
}

function Enable-DeveloperMode {
    if (Test-DeveloperMode) { return }
    Write-Log 'Windows Developer Mode is required for loose-file MSIX registration.'
    Write-Log 'Requesting elevation to enable AllowDevelopmentWithoutDevLicense...'
    Start-Process -FilePath 'reg.exe' -Verb RunAs -Wait -ArgumentList @(
        'add', 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\AppModelUnlock',
        '/t', 'REG_DWORD', '/v', 'AllowDevelopmentWithoutDevLicense', '/d', '1', '/f'
    )
    if (-not (Test-DeveloperMode)) {
        throw 'Developer Mode is still disabled. Enable it in Settings -> System -> For developers -> Developer Mode and retry.'
    }
    Write-Log 'Developer Mode enabled.'
}

function Stop-AppleMusic {
    Stop-Process -Name 'AppleMusic', 'AMPLibraryAgent' -Force -ErrorAction SilentlyContinue
    for ($i = 0; $i -lt 20; $i++) {
        if (-not (Get-Process -Name 'AppleMusic', 'AMPLibraryAgent' -ErrorAction SilentlyContinue)) {
            break
        }
        Start-Sleep -Milliseconds 250
    }
}

function Backup-AppData {
    if (-not (Test-Path $LocalDataDir)) { return }
    New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null
    robocopy $LocalDataDir $BackupDir /E /COPY:DAT /R:2 /W:1 /NFL /NDL /NJH /NJS | Out-Null
    if ($LASTEXITCODE -ge 8) {
        throw "App data backup failed (robocopy exit code $LASTEXITCODE)."
    }
}

function Restore-AppDataIfMissing {
    $localState = Join-Path $LocalDataDir 'LocalState'
    $count = 0
    if (Test-Path $localState) {
        $count = (Get-ChildItem -Path $localState -Recurse -File -ErrorAction SilentlyContinue).Count
    }
    if ($count -gt 0 -or -not (Test-Path (Join-Path $BackupDir 'LocalState'))) { return }

    Write-Log 'Restoring app data from backup...'
    foreach ($sub in @('LocalState', 'LocalCache', 'RoamingState', 'Settings', 'AppData')) {
        $src = Join-Path $BackupDir $sub
        $dst = Join-Path $LocalDataDir $sub
        if (Test-Path $src) {
            robocopy $src $dst /E /COPY:DAT /R:2 /W:1 /NFL /NDL /NJH /NJS | Out-Null
            if ($LASTEXITCODE -ge 8) {
                throw "Failed to restore $sub (robocopy exit code $LASTEXITCODE)."
            }
        }
    }
}

function Install-StagedPackage {
    param([Parameter(Mandatory = $true)][string]$StagingDir)

    Initialize-Patcher
    $agentPath = Join-Path $StagingDir 'AMPLibraryAgent.exe'
    if (-not (Test-Path $agentPath)) {
        throw "AMPLibraryAgent.exe not found in staging directory: $StagingDir"
    }

    Write-Log 'Patching AMPLibraryAgent.exe...'
    $tmpOut = "$agentPath.patched"
    $result = [AppleMusicTrackFix.PePatcher]::PatchFile($agentPath, $tmpOut)
    Write-Log "Patch status: $($result.Status) - $($result.Message)"

    if ($result.Status -eq [AppleMusicTrackFix.PatchStatus]::UpstreamFixedOrChanged) {
        Write-Log 'Aborting install to avoid registering an incompatible binary. Your current Apple Music install was left untouched.'
        return $false
    }

    if ($result.Status -eq [AppleMusicTrackFix.PatchStatus]::Patched) {
        Move-Item -Path $tmpOut -Destination $agentPath -Force
    } elseif (Test-Path $tmpOut) {
        Remove-Item -Path $tmpOut -Force
    }

    # Remove Store signature files that fail validation after modifying AMPLibraryAgent.exe.
    foreach ($rel in @('AppxSignature.p7x', 'AppxBlockMap.xml', 'AppxMetadata\CodeIntegrity.cat')) {
        $fp = Join-Path $StagingDir $rel
        if (Test-Path $fp) {
            Remove-Item -Path $fp -Force
        }
    }

    # Grant AppContainer SIDs (locale-independent) read/execute access.
    icacls $StagingDir /grant '*S-1-15-2-1:(OI)(CI)(RX)' /grant '*S-1-15-2-2:(OI)(CI)(RX)' /T /Q | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "icacls failed with exit code $LASTEXITCODE."
    }

    Stop-AppleMusic
    Backup-AppData

    New-Item -ItemType Directory -Path $BaseDir -Force | Out-Null
    if (Test-Path $AppPrevDir) {
        Remove-Item -Path $AppPrevDir -Recurse -Force
    }

    $existingPkg = Get-AppxPackage -Name $PackageName -ErrorAction SilentlyContinue
    $hadPrevApp = $false
    if (Test-Path $AppDir) {
        Move-Item -Path $AppDir -Destination $AppPrevDir
        $hadPrevApp = $true
    }
    Move-Item -Path $StagingDir -Destination $AppDir

    try {
        if ($existingPkg) {
            try {
                Remove-AppxPackage -Package $existingPkg.PackageFullName -PreserveApplicationData -ErrorAction Stop
            } catch {
                Remove-AppxPackage -Package $existingPkg.PackageFullName -ErrorAction Stop
            }
        }
        Add-AppxPackage -Register (Join-Path $AppDir 'AppxManifest.xml') -ErrorAction Stop
    } catch {
        Write-Log "Registration failed, rolling back: $($_.Exception.Message)"
        if (Test-Path $AppDir) {
            Remove-Item -Path $AppDir -Recurse -Force -ErrorAction SilentlyContinue
        }
        if ($hadPrevApp -and (Test-Path $AppPrevDir)) {
            Move-Item -Path $AppPrevDir -Destination $AppDir
            try {
                Add-AppxPackage -Register (Join-Path $AppDir 'AppxManifest.xml') -ErrorAction Stop
            } catch {
                Write-Log "Rollback re-register failed: $($_.Exception.Message)"
            }
        }
        throw
    }

    Restore-AppDataIfMissing

    if (Test-Path $AppPrevDir) {
        Remove-Item -Path $AppPrevDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    return $true
}

function Start-AndVerifyAppleMusic {
    explorer.exe "shell:AppsFolder\$PackageFamilyName!App"
    Start-Sleep -Seconds 5
    $procs = Get-Process -Name 'AppleMusic', 'AMPLibraryAgent' -ErrorAction SilentlyContinue
    if (-not $procs) {
        Write-Log 'WARNING: Apple Music did not stay running after launch. Check Event Viewer (CodeIntegrity / Application).'
        return
    }
    foreach ($p in $procs) {
        Write-Log "Running: $($p.Name) (PID $($p.Id)) -> $($p.Path)"
    }
}

function Enable-AutoUpdateTask {
    New-Item -ItemType Directory -Path $InstalledScriptsDir -Force | Out-Null
    Copy-Item -Path (Join-Path $ScriptDir '*') -Destination $InstalledScriptsDir -Force

    $runner = Join-Path $InstalledScriptsDir 'Patch-AppleMusic.ps1'
    $taskAction = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$runner`" -Action Update -SkipIfRunning"
    $triggerLogon = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
    $triggerLogon.Delay = 'PT2M'
    $triggerWeekly = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Sunday -At 12:00
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 1)

    Register-ScheduledTask -TaskName $TaskName -Action $taskAction -Trigger @($triggerLogon, $triggerWeekly) -Settings $settings -Force | Out-Null
    Write-Log "Scheduled task '$TaskName' enabled (runs at logon + weekly when Apple Music is closed)."
}

function Disable-AutoUpdateTask {
    $t = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($t) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Write-Log "Scheduled task '$TaskName' removed."
    } else {
        Write-Log "Scheduled task '$TaskName' was not registered."
    }
}

switch ($Action) {
    'Check' {
        $pkg = Get-AppxPackage -Name $PackageName -ErrorAction SilentlyContinue
        if ($pkg) {
            Write-Host "Installed version: $($pkg.Version) (DevMode=$($pkg.IsDevelopmentMode))"
            Write-Host "Install location:  $($pkg.InstallLocation)"
        } else {
            Write-Host 'Apple Music is not currently installed.'
        }
        $rel = Get-LatestAppleMusicRelease
        Write-Host "Latest Store ver:  $($rel.Version) ($([Math]::Round($rel.SizeBytes / 1MB, 1)) MB)"
        if ($pkg -and [version]$rel.Version -gt [version]$pkg.Version) {
            Write-Host 'Update available.'
        } elseif ($pkg) {
            Write-Host 'Up to date.'
        }
    }

    'Install' {
        Enable-DeveloperMode
        $staging = Join-Path $BaseDir ('staging-' + [Guid]::NewGuid().ToString('N'))
        try {
            $pkg = Get-AppxPackage -Name $PackageName -ErrorAction SilentlyContinue
            if ($pkg -and -not $Force) {
                Write-Log "Copying installed Apple Music $($pkg.Version) from $($pkg.InstallLocation)..."
                robocopy $pkg.InstallLocation $staging /E /COPY:DAT /R:2 /W:1 /NFL /NDL /NJH /NJS | Out-Null
                if ($LASTEXITCODE -ge 8) {
                    throw "Package copy failed (robocopy exit code $LASTEXITCODE)."
                }
            } else {
                $rel = Get-LatestAppleMusicRelease
                Write-Log "Latest Store version: $($rel.Version)"
                Expand-AppleMusicPackage -Release $rel -DestinationDir $staging
            }

            $ok = Install-StagedPackage -StagingDir $staging
            if ($ok) {
                if ($EnableAutoUpdate) {
                    Enable-AutoUpdateTask
                }
                if (-not $NoLaunch) {
                    Start-AndVerifyAppleMusic
                }
                Write-Log 'Done.'
            }
        } finally {
            if (Test-Path $staging) {
                Remove-Item -Path $staging -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }

    'Update' {
        if ($SkipIfRunning -and (Get-Process -Name 'AppleMusic' -ErrorAction SilentlyContinue)) {
            Write-Log 'Apple Music is currently running; skipping automatic update check.'
            exit 0
        }

        Enable-DeveloperMode
        $pkg = Get-AppxPackage -Name $PackageName -ErrorAction SilentlyContinue
        $rel = Get-LatestAppleMusicRelease
        Write-Log "Installed: $(if ($pkg) { $pkg.Version } else { 'none' }) | Latest Store: $($rel.Version)"

        if ($pkg -and -not $Force -and [version]$rel.Version -le [version]$pkg.Version) {
            Write-Log 'Already up to date.'
            exit 0
        }

        $staging = Join-Path $BaseDir ('staging-' + [Guid]::NewGuid().ToString('N'))
        try {
            Expand-AppleMusicPackage -Release $rel -DestinationDir $staging
            $ok = Install-StagedPackage -StagingDir $staging
            if ($ok -and -not $NoLaunch -and -not $SkipIfRunning) {
                Start-AndVerifyAppleMusic
            }
        } finally {
            if (Test-Path $staging) {
                Remove-Item -Path $staging -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }

    'EnableAutoUpdate' {
        Enable-AutoUpdateTask
    }

    'DisableAutoUpdate' {
        Disable-AutoUpdateTask
    }

    'Uninstall' {
        Disable-AutoUpdateTask
        Stop-AppleMusic
        Backup-AppData
        $pkg = Get-AppxPackage -Name $PackageName -ErrorAction SilentlyContinue
        if ($pkg) {
            Remove-AppxPackage -Package $pkg.PackageFullName
            Write-Log "Removed package $($pkg.PackageFullName)."
        }
        if (Test-Path $AppDir) {
            Remove-Item -Path $AppDir -Recurse -Force
            Write-Log "Removed $AppDir."
        }
        Write-Log "App data backup retained at $BackupDir."
        if (-not $NoLaunch) {
            Start-Process "ms-windows-store://pdp/?ProductId=$StoreProductId"
        }
    }
}
