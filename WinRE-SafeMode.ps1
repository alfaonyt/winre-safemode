#requires -Version 5.1
#requires -RunAsAdministrator
<#
Manage Safe Mode through Windows Recovery Environment (Windows 10/11).
All explicit BCD writes are performed in WinRE on the existing default loader.
REAgentC itself changes recovery-related boot configuration in running Windows.
Safe Mode remains set until cleared in WinRE. No duplicate loader is created.
Persistent preferences survive successful WinRE boots; repeated automatic
recovery while Safe Mode is already set opens stock recovery as a loop guard.
Only configuration and an original recovery image backup are retained.
Keep a verified system backup and independent recovery media. Encrypted OS volumes are not supported.
#>
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
    throw 'Use the native 64-bit Windows PowerShell, not the x86 version.'
}
if ($env:windir -ine "$($env:SystemDrive)\Windows") {
    throw 'Windows must be installed in the standard Windows directory.'
}
$DataName = 'WinRESafeMode'
$CompatibilityName = 'WinRESafeModeLab'
$Root = Join-Path $env:windir $DataName
$compatibilityRoot = Join-Path $env:windir $CompatibilityName
# Retain the data path of an existing installation so its embedded wrapper still works.
if (Test-Path -LiteralPath $compatibilityRoot) {
    if (Test-Path -LiteralPath $Root) { throw 'Multiple recovery configuration directories exist. Inspect them before continuing.' }
    $DataName = $CompatibilityName
    $Root = $compatibilityRoot
}
$WrapperName = $DataName + '.cmd'
$StatePath = Join-Path $Root 'state.json'
$Schema = 5
$ReAgent = Join-Path $env:windir 'System32\reagentc.exe'
$Dism = Join-Path $env:windir 'System32\dism.exe'
$Bcd = Join-Path $env:windir 'System32\bcdedit.exe'
$GuidPattern = '\{[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\}'

function Invoke-Tool {
    param([string]$File, [string[]]$Arguments, [switch]$Quiet)
    $ErrorActionPreference = 'Continue'
    $result = & $File @Arguments 2>&1
    $code = $LASTEXITCODE
    $message = ($result | Out-String).Trim()
    if (-not $Quiet -and $message) { Write-Host $message }
    if ($code -ne 0) { throw "$(Split-Path $File -Leaf) exited $code. $message" }
    return $message
}
function Get-ReLocation {
    $info = Invoke-Tool $ReAgent @('/info') -Quiet
    $m = [regex]::Match($info, '(?im)\\\\\?\\GLOBALROOT\\[^\r\n]+')
    if ($m.Success) { return $m.Value.Trim() }
    return ''
}
function Copy-RecoveryFile([string]$Source, [string]$Destination) {
    # XCOPY /H includes hidden and system files without changing the source.
    # Copy to a unique existing directory to avoid localized file/folder prompts.
    $stage = Join-Path (Split-Path -Parent $Destination) ('copy-' + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $stage
    try {
        $null = Invoke-Tool (Join-Path $env:windir 'System32\xcopy.exe') @($Source, $stage, '/H', '/R', '/Y', '/I') -Quiet
        $copy = Join-Path $stage 'winre.wim'
        if (-not (Test-Path -LiteralPath $copy -PathType Leaf)) { throw 'XCOPY did not create winre.wim.' }
        $item = Get-Item -LiteralPath $copy -Force
        if ($item.Length -le 0) { throw 'Copied recovery image is empty.' }
        $item.Attributes = [IO.FileAttributes]::Normal
        Copy-Item -LiteralPath $copy -Destination $Destination -Force
        if ((Get-FileHash -LiteralPath $copy -Algorithm SHA256).Hash -ne (Get-FileHash -LiteralPath $Destination -Algorithm SHA256).Hash) {
            throw 'Backup does not match the copied recovery image.'
        }
    } finally {
        Assert-PlainTree $stage
        Remove-Item -LiteralPath $stage -Recurse -Force
    }
}
function Backup-RegisteredImage([string]$Location, [string]$Destination, [switch]$SkipImageInfo) {
    # Capture the active image before changing recovery registration.
    $m = [regex]::Match($Location, '(?i)^\\\\\?\\GLOBALROOT\\device\\harddisk(\d+)\\partition(\d+)(\\.+)$')
    if (-not $m.Success) { throw "Unrecognized registered recovery path: $Location" }
    $disk = [uint32]$m.Groups[1].Value
    $number = [uint32]$m.Groups[2].Value
    $relative = $m.Groups[3].Value.TrimEnd('\') + '\winre.wim'
    $source = $Location.TrimEnd('\') + '\winre.wim'
    $part = $null
    $paths = @()
    try {
        $part = Get-Partition -DiskNumber $disk -PartitionNumber $number
        if ($part.DriveLetter -match '^[A-Za-z]$') {
            $paths += ('{0}:{1}' -f $part.DriveLetter, $relative)
        }
    } catch { Write-Host 'No ordinary partition mapping; trying the registered device path.' }
    $paths += $source
    if ($null -ne $part) {
        foreach ($access in @($part.AccessPaths)) {
            if ($access -and $access -match '^(?:[A-Za-z]:\\|\\\\\?\\Volume\{[0-9a-fA-F-]+\}\\)') {
                $paths += ($access.TrimEnd('\') + $relative)
            }
        }
    }
    $copied = $false
    $failures = @()
    foreach ($path in @($paths | Select-Object -Unique)) {
        try {
            if ($path -match '^[A-Za-z]:\\') {
                $src = Get-Item -LiteralPath $path -Force
                if ($src.PSIsContainer -or $src.Length -le 0) { throw 'Recovery image is not a nonempty file.' }
                Copy-Item -LiteralPath $path -Destination $Destination -Force
                if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ne (Get-FileHash -LiteralPath $Destination -Algorithm SHA256).Hash) {
                    throw 'Backup does not match the registered source image.'
                }
            } else {
                Copy-RecoveryFile $path $Destination
            }
            $copied = $true
            break
        } catch { $failures += "$path : $_" }
    }
    if (-not $copied -and $null -ne $part -and $part.DriveLetter -notmatch '^[A-Za-z]$') {
        # Last resort: temporarily mount the exact registered partition, without
        # altering its type, contents, visibility flags or existing access paths.
        $used = @([IO.DriveInfo]::GetDrives() | ForEach-Object { $_.Name.Substring(0,1) })
        $used += @(Get-PSDrive -PSProvider FileSystem | ForEach-Object { $_.Name })
        $used += @(Get-Partition | Where-Object { $_.DriveLetter -match '^[A-Za-z]$' } | ForEach-Object { [string]$_.DriveLetter })
        $letter = @(90..68 | ForEach-Object { [string][char]$_ } | Where-Object { $_ -notin $used } | Select-Object -First 1)
        if ($letter.Count -eq 1) {
            $access = $letter[0] + ':'
            $added = $false
            try {
                Add-PartitionAccessPath -DiskNumber $disk -PartitionNumber $number -AccessPath $access -ErrorAction Stop
                $added = $true
                $check = Get-Partition -DriveLetter $letter[0]
                if ($check.DiskNumber -ne $disk -or $check.PartitionNumber -ne $number) { throw 'Temporary drive does not map to the registered partition.' }
                $path = $access + $relative
                Copy-Item -LiteralPath $path -Destination $Destination -Force
                if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ne (Get-FileHash -LiteralPath $Destination -Algorithm SHA256).Hash) {
                    throw 'Backup does not match the registered source image.'
                }
                $copied = $true
            } catch { $failures += "Temporary recovery access: $_" }
            finally {
                if ($added) {
                    Remove-PartitionAccessPath -DiskNumber $disk -PartitionNumber $number -AccessPath $access -ErrorAction Stop
                }
            }
        }
    }
    if (-not $copied) {
        throw ('Cannot read the registered winre.wim. Check its location with REAgentC and DISM. ' + ($failures -join ' | '))
    }
    if (-not (Test-Path -LiteralPath $Destination -PathType Leaf)) { throw 'Backup image was not created.' }
    $file = Get-Item -LiteralPath $Destination -Force
    if ($file.Length -le 0) { throw 'Backup image is empty.' }
    $file.Attributes = [IO.FileAttributes]::Normal
    if (-not $SkipImageInfo) { $null = Invoke-Tool $Dism @('/Get-ImageInfo', "/ImageFile:$Destination", '/Index:1') -Quiet }
    Write-Host "Backed up registered WinRE image to $Destination"
}
function Assert-PlainVolume {
    # Fail closed if encryption status cannot be established.
    if (Get-Command Get-BitLockerVolume -ErrorAction SilentlyContinue) {
        $v = Get-BitLockerVolume -MountPoint $env:SystemDrive
        if ($v.VolumeStatus -ne 'FullyDecrypted' -or $v.ProtectionStatus -ne 'Off') {
            throw 'OS volume is encrypted or protected. A fully decrypted OS volume is required.'
        }
    } else {
        $v = @(Get-CimInstance -Namespace 'root/CIMV2/Security/MicrosoftVolumeEncryption' `
            -ClassName Win32_EncryptableVolume | Where-Object DriveLetter -eq $env:SystemDrive)
        if ($v.Count -ne 1) { throw 'Cannot establish OS encryption status. Aborting.' }
        $r = Invoke-CimMethod -InputObject $v[0] -MethodName GetConversionStatus
        if ($r.ReturnValue -ne 0 -or $r.ConversionStatus -ne 0) {
            throw 'OS volume is not confirmed fully decrypted. Aborting.'
        }
    }
}
function Read-LoaderGuid([string]$Alias) {
    # Read-only: never change the normal Windows BCD here.
    $text = Invoke-Tool $Bcd @('/enum', $Alias, '/v') -Quiet
    $m = [regex]::Match($text, $GuidPattern)
    if (-not $m.Success) { throw "No loader identifier found for $Alias." }
    return $m.Value.ToLowerInvariant()
}
function Save-State($s) {
    $s | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $StatePath -Encoding UTF8
}
function Read-State {
    if (Test-Path -LiteralPath $Root) {
        if ((Get-Item -LiteralPath $Root -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'Unexpected reparse point at configuration directory.'
        }
    }
    if (-not (Test-Path -LiteralPath $StatePath -PathType Leaf)) { return $null }
    return Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json
}
function Session-Path($s) {
    if ($s.Session -notmatch '^[0-9a-f]{32}$') { throw 'Invalid session identifier.' }
    $path = Join-Path $Root $s.Session
    if (Test-Path -LiteralPath $path) {
        if ((Get-Item -LiteralPath $path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'Unexpected reparse point at session directory.'
        }
    }
    return $path
}
function Confirm-Action([string]$Prompt) {
    $answer = (Read-Host "$Prompt Type YES to continue").Trim()
    if ($answer -ieq 'YES') { return $true }
    Write-Host 'Cancelled.'
    return $false
}
function Assert-RecoveryActive($s) {
    # The registered partition number is not an identity: REAgentC may relocate
    # the WIM. Verify the actual image instead of trusting or rejecting a path.
    Assert-WrapperRegistered $s
}
function Has-SupportedState($s) {
    return ($null -ne $s -and $null -ne $s.PSObject.Properties['Schema'] -and $s.Schema -eq $Schema)
}
function Get-LoaderText([string]$Target) {
    if ($Target -notmatch ('^' + $GuidPattern + '$')) { throw 'Invalid loader GUID.' }
    return Invoke-Tool $Bcd @('/enum', $Target, '/v') -Quiet
}
function Test-SafeFlags([string]$Target) {
    return ((Get-LoaderText $Target) -match '(?im)^\s*safeboot(?:alternateshell)?\s+\S')
}
function Assert-DefaultLoader([string]$Target) {
    if ((Read-LoaderGuid '{current}') -ne $Target -or (Read-LoaderGuid '{default}') -ne $Target) {
        throw 'Boot the original default Windows loader first; other loaders are not supported.'
    }
}
function Assert-NoDuplicateEntries {
    $entries = Invoke-Tool $Bcd @('/enum','osloader','/v') -Quiet
    if ($entries -match '(?im)^\s*description\s+WinRE Safe Mode Lab\b') {
        throw 'A duplicate managed boot entry exists. Inspect and remove it in WinRE before continuing.'
    }
}
function Test-ManagedLocation([string]$Location) {
    return ($Location -match ('(?i)\\Windows\\' + [regex]::Escape($DataName) + '(?:\\|$)'))
}
function Assert-PlainTree([string]$Path) {
    # Never recursively delete a tree containing a junction or mounted directory.
    $item = Get-Item -LiteralPath $Path -Force
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Refusing cleanup of reparse point: $Path" }
    if ($item.PSIsContainer) {
        foreach ($child in @(Get-ChildItem -LiteralPath $Path -Force)) {
            if ($child.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Refusing cleanup of reparse point: $($child.FullName)" }
            if ($child.PSIsContainer) { Assert-PlainTree $child.FullName }
        }
    }
}
function Remove-ConfigurationTree {
    $loc = Get-ReLocation
    if (-not $loc -or (Test-ManagedLocation $loc)) { throw 'Recovery is disabled or its registered image is inside the configuration directory. Keeping files.' }
    if (Test-Path -LiteralPath $Root) {
        # Also refuse if DISM reports any image mounted at the configuration path.
        $mounts = Invoke-Tool $Dism @('/Get-MountedImageInfo') -Quiet
        if ($mounts.IndexOf($Root, [StringComparison]::OrdinalIgnoreCase) -ge 0) { throw 'A managed recovery image is still mounted. Keeping files.' }
        Assert-PlainTree $Root
        if ($PSCommandPath -and $PSCommandPath.StartsWith($Root + '\', [StringComparison]::OrdinalIgnoreCase)) {
            throw 'Move this management script outside the configuration directory and rerun cleanup.'
        }
        Remove-Item -LiteralPath $Root -Recurse -Force
        if (Test-Path -LiteralPath $Root) { throw 'Configuration directory was not fully removed.' }
    }
    # Subsequent installations use the standard configuration name.
    $script:DataName = 'WinRESafeMode'
    $script:Root = Join-Path $env:windir $script:DataName
    $script:WrapperName = $script:DataName + '.cmd'
    $script:StatePath = Join-Path $script:Root 'state.json'
}
function Remove-Marker([string]$Path) {
    if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force }
    if (Test-Path -LiteralPath $Path) { throw "Cannot remove marker: $Path" }
}
function Set-Marker([string]$Path, [string]$Mode) {
    if ($Mode -notin @('minimal','network','command','clear','stock')) { throw 'Invalid mode.' }
    # Write a complete marker before replacing the previous preference.
    $temp = "$Path.tmp"
    try {
        [IO.File]::WriteAllText($temp, $Mode + "`r`n", [Text.Encoding]::ASCII)
        if ([IO.File]::Exists($Path)) { [IO.File]::Replace($temp, $Path, [NullString]::Value) }
        else { [IO.File]::Move($temp, $Path) }
    } finally { if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force } }
}
function Get-Marker([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
    $mode = (Get-Content -LiteralPath $Path -Raw).Trim()
    if ($mode -notin @('minimal','network','command','clear','stock')) { return 'INVALID' }
    return $mode
}
function Assert-OriginalRegistered($s) {
    $loc = Get-ReLocation
    if (-not $loc) { throw 'WinRE is not enabled.' }
    if (Test-ManagedLocation $loc) { throw 'Restored WinRE is still registered inside the configuration directory. Keeping backup and state.' }
    $session = Session-Path $s
    $check = Join-Path $session 'verify-stock.wim'
    try {
        Backup-RegisteredImage $loc $check -SkipImageInfo
        if ((Get-FileHash -LiteralPath $check -Algorithm SHA256).Hash -ne $s.OriginalHash) {
            throw 'Active recovery image does not match the saved original. Keeping backup and state.'
        }
    } finally { if (Test-Path -LiteralPath $check) { Remove-Item -LiteralPath $check -Force } }
}
function Assert-WrapperRegistered($s) {
    $location = Get-ReLocation
    if (-not $location) {
        throw 'WinRE has no active registered location. Use option 9 to inspect or attempt re-enable from normal Windows. No request was armed.'
    }
    $session = Session-Path $s
    $check = Join-Path $session 'verify-current.wim'
    try {
        Backup-RegisteredImage $location $check -SkipImageInfo
        if ((Get-FileHash -LiteralPath $check -Algorithm SHA256).Hash -ne $s.CustomHash) {
            throw 'The active WinRE image is not the installed wrapper (possibly a Windows update). No request was armed. Inspect option 9; do not overwrite a newer recovery image blindly.'
        }
        if ($location -ine $s.Location) {
            Write-Host "Verified wrapper at new location: $location"
            $s.Location = $location
            Save-State $s
        }
    } finally { if (Test-Path -LiteralPath $check) { Remove-Item -LiteralPath $check -Force } }
}
function Restore-Image($s) {
    $session = Session-Path $s
    $backup = Join-Path $session 'original.wim'
    if (-not (Test-Path -LiteralPath $backup -PathType Leaf)) { throw 'Original WIM backup is missing.' }
    if ((Get-FileHash -LiteralPath $backup -Algorithm SHA256).Hash -ne $s.OriginalHash) { throw 'Original WIM backup hash mismatch.' }
    # Prepare a second copy before disabling the active recovery image.
    $restoreDir = Join-Path $session ('restore-' + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $restoreDir
    Copy-Item -LiteralPath $backup -Destination (Join-Path $restoreDir 'winre.wim') -Force
    (Get-Item -LiteralPath (Join-Path $restoreDir 'winre.wim') -Force).Attributes = [IO.FileAttributes]::Normal
    if (Get-ReLocation) { $null = Invoke-Tool $ReAgent @('/disable') }
    # If disable returned our customized WIM to the standard staging directory,
    # replace only a known managed WIM, never an unidentified recovery image.
    $standard = Join-Path $env:windir 'System32\Recovery'
    $standardWim = Join-Path $standard 'winre.wim'
    $useStandard = $true
    if (Test-Path -LiteralPath $standardWim) {
        $hash = (Get-FileHash -LiteralPath $standardWim -Algorithm SHA256).Hash
        $useStandard = ($hash -eq $s.OriginalHash -or ($s.CustomHash -and $hash -eq $s.CustomHash))
    }
    if ($useStandard) {
        if (-not (Test-Path -LiteralPath $standard)) { $null = New-Item -ItemType Directory -Path $standard }
        if (Test-Path -LiteralPath $standardWim) { (Get-Item -LiteralPath $standardWim -Force).Attributes = [IO.FileAttributes]::Normal }
        Copy-Item -LiteralPath $backup -Destination $standardWim -Force
        $restoreDir = $standard
    } else {
        # Do not overwrite an unidentified standard WIM. Use an ordinary stock
        # recovery staging path outside the configuration directory instead.
        $restoreDir = Join-Path $standard ('StockWinRE-' + $s.Session)
        $null = New-Item -ItemType Directory -Path $restoreDir -Force
        Copy-Item -LiteralPath $backup -Destination (Join-Path $restoreDir 'winre.wim') -Force
    }
    $null = Invoke-Tool $ReAgent @('/setreimage','/path',$restoreDir)
    $null = Invoke-Tool $ReAgent @('/enable')
    $s.Location = Get-ReLocation
    if (-not $s.Location) { throw 'REAgentC did not report an enabled recovery location.' }
    # Do not delete the only copy of a registered image or a mismatched backup.
    Assert-OriginalRegistered $s
    if ($restoreDir -ne $standard -and $s.Location -notmatch ('(?i)\\StockWinRE-' + $s.Session + '(?:\\|$)')) {
        # REAgentC relocated the original image, so this staging copy is unused.
        Assert-PlainTree $restoreDir
        Remove-Item -LiteralPath $restoreDir -Recurse -Force
    }
    $s.Status = 'Restored'
    Save-State $s
}

# WinRE payload. No logging file is created. BCDEdit output is parsed in a
# temporary RAM-drive file only; it is deleted before returning or rebooting.
$RecoveryScript = @'
@echo off
setlocal EnableExtensions DisableDelayedExpansion
set "rel=\Windows\__DATANAME__\__SESSION__"
set "target=__TARGET__"
set "count=0"
set "drive="
set "mode="
set "explicit=0"
set "stage=Initialize devices"
set "tmp=%TEMP%\wrsm-%RANDOM%-%RANDOM%.txt"
wpeinit.exe
if errorlevel 1 goto fail
for %%D in (C D E F G H I J K L M N O P Q R S T U V W X Y Z) do if /i not "%%D:"=="%SystemDrive%" call :probe %%D:
if not "%count%"=="1" exit /b 0
set "work=%drive%%rel%"
set "request=%work%\request.flag"
set "persistent=%work%\persistent.flag"
set "stage=Read recovery request"
if not exist "%drive%\Windows\System32\Config\SYSTEM" goto fail
if exist "%request%" goto explicitmode
if not exist "%persistent%" exit /b 0
call :readmode "%persistent%" || goto fail
if "%mode%"=="clear" goto fail
if "%mode%"=="stock" goto fail
goto selected
:explicitmode
set "explicit=1"
call :readmode "%request%" || goto invalidrequest
rem Consume one-shot override before changing anything. Persistent is retained.
del /f /q "%request%" >nul 2>&1
if exist "%request%" goto fail
if "%mode%"=="stock" exit /b 0
goto selected
:invalidrequest
del /f /q "%request%" >nul 2>&1
goto fail
:selected
set "stage=Validate default Windows loader"
bcdedit.exe /enum {default} /v >"%tmp%" 2>&1 || goto fail
call :field identifier "%target%" || goto fail
bcdedit.exe /enum %target% /v >"%tmp%" 2>&1 || goto fail
call :field identifier "%target%" || goto fail
call :field osdevice "partition=%drive%" || goto fail
call :field path "\Windows\system32\winload.exe"
if errorlevel 1 call :field path "\Windows\system32\winload.efi"
if errorlevel 1 goto fail
set "stage=Read current Safe Mode settings"
call :getstate || goto fail
rem Automatic recovery can mean a failed Safe Mode boot. Avoid an endless
rem recovery/reboot loop. Explicit requests can still change or reapply mode.
if "%explicit%"=="0" if defined prevsafe goto fallback
if "%explicit%"=="0" if defined prevalt goto fallback
set "stage=Apply requested boot mode"
if "%mode%"=="clear" goto clear
set "safe=%mode%"
if "%mode%"=="command" set "safe=minimal"
bcdedit.exe /set %target% safeboot %safe% >nul 2>&1 || goto rollback
if "%mode%"=="command" goto commandmode
if not defined prevalt goto verify
bcdedit.exe /deletevalue %target% safebootalternateshell >nul 2>&1 || goto rollback
goto verify
:commandmode
bcdedit.exe /set %target% safebootalternateshell yes >nul 2>&1 || goto rollback
goto verify
:clear
if not defined prevalt goto clearsafe
bcdedit.exe /deletevalue %target% safebootalternateshell >nul 2>&1 || goto rollback
:clearsafe
if not defined prevsafe goto verify
bcdedit.exe /deletevalue %target% safeboot >nul 2>&1 || goto rollback
goto verify
:verify
set "stage=Verify boot mode"
bcdedit.exe /enum %target% /v >"%tmp%" 2>&1 || goto rollback
if "%mode%"=="clear" goto verifyclear
call :field safeboot "%safe%" || goto rollback
if "%mode%"=="command" goto verifycommand
call :field safebootalternateshell && goto rollback
goto reboot
:verifycommand
call :field safebootalternateshell Yes || goto rollback
goto reboot
:verifyclear
call :field safeboot && goto rollback
call :field safebootalternateshell && goto rollback
:reboot
set "stage=Restart"
del /f /q "%tmp%" >nul 2>&1
wpeutil.exe reboot >nul 2>&1
if errorlevel 1 goto rollback
exit /b 0
:fallback
echo Safe Mode already configured. Opening recovery tools to avoid a reboot loop.
goto finish
:rollback
echo WinRE Safe Mode operation failed at: %stage%. Restoring previous values.
rem Restore only the two options owned by this wrapper, not the entire store.
set "rollbackfailed="
bcdedit.exe /enum %target% /v >"%tmp%" 2>&1 || goto rollbackbad
if defined prevsafe goto restoreSafe
call :field safeboot
if errorlevel 1 goto restoreAlt
bcdedit.exe /deletevalue %target% safeboot >nul 2>&1 || set "rollbackfailed=1"
goto restoreAlt
:restoreSafe
bcdedit.exe /set %target% safeboot %prevsafe% >nul 2>&1 || set "rollbackfailed=1"
:restoreAlt
if defined prevalt goto restoreAltValue
call :field safebootalternateshell
if errorlevel 1 goto verifyrollback
bcdedit.exe /deletevalue %target% safebootalternateshell >nul 2>&1 || set "rollbackfailed=1"
goto verifyrollback
:restoreAltValue
bcdedit.exe /set %target% safebootalternateshell %prevalt% >nul 2>&1 || set "rollbackfailed=1"
:verifyrollback
bcdedit.exe /enum %target% /v >"%tmp%" 2>&1 || goto rollbackbad
if defined prevsafe goto checkprevsafe
call :field safeboot && set "rollbackfailed=1"
goto checkprevAlt
:checkprevsafe
call :field safeboot "%prevsafe%" || set "rollbackfailed=1"
:checkprevAlt
if defined prevalt goto checkprevAltValue
call :field safebootalternateshell && set "rollbackfailed=1"
goto rollbackresult
:checkprevAltValue
call :field safebootalternateshell "%prevalt%" || set "rollbackfailed=1"
:rollbackresult
if defined rollbackfailed goto rollbackbad
goto finish
:rollbackbad
echo WARNING: Could not verify rollback. Use recovery Command Prompt or restore from a verified backup.
goto finish
:fail
echo WinRE Safe Mode request skipped at: %stage%.
:finish
if exist "%tmp%" del /f /q "%tmp%" >nul 2>&1
exit /b 0

:probe
if exist "%~1%rel%\request.flag" goto found
if exist "%~1%rel%\persistent.flag" goto found
exit /b 0
:found
set /a count+=1 >nul
set "drive=%~1"
exit /b 0

:readmode
setlocal EnableDelayedExpansion
set "raw="
set /p raw=<"%~1"
for %%M in (minimal network command clear stock) do if "!raw!"=="%%M" (
    endlocal & set "mode=%%M" & exit /b 0
)
endlocal & exit /b 1

:getstate
set "prevsafe="
set "prevalt="
call :field safeboot
if errorlevel 1 goto getalt
for %%M in (Minimal Network) do call :rememberSafe %%M
if not defined prevsafe exit /b 1
:getalt
call :field safebootalternateshell
if errorlevel 1 exit /b 0
for %%M in (Yes No) do call :rememberAlt %%M
if not defined prevalt exit /b 1
exit /b 0
:rememberSafe
call :field safeboot "%~1" || exit /b 0
set "prevsafe=%~1"
exit /b 0
:rememberAlt
call :field safebootalternateshell "%~1" || exit /b 0
set "prevalt=%~1"
exit /b 0

:field
rem Exact field and optional value, compatible with observed French BCDEdit.
setlocal EnableDelayedExpansion
set "key=%~1"
set "expected=%~2"
for /f "usebackq tokens=1,*" %%A in ("%tmp%") do (
    set "k=%%A"
    set "v=%%B"
    if /i "!k!"=="identificateur" set "k=identifier"
    if /i "!k!"=="!key!" (
        if not defined expected exit /b 0
        if /i "!v!"=="!expected!" exit /b 0
    )
)
exit /b 1
'@

function Assert-RecoveryParser {
    # Validate the local CMD parser with representative French/English
    # field names. It does not invoke BCDEdit or modify boot configuration.
    $i = $RecoveryScript.LastIndexOf(":field`n")
    if ($i -lt 0) { $i = $RecoveryScript.LastIndexOf(":field`r`n") }
    if ($i -lt 0) { throw 'Embedded field parser is missing.' }
    $field = $RecoveryScript.Substring($i)
    $parserInput = @'
@echo off
setlocal EnableExtensions DisableDelayedExpansion
set "tmp=%TEMP%\wrsm-parser-%RANDOM%-%RANDOM%.txt"
>"%tmp%" echo identificateur          {12345678-1234-1234-1234-123456789abc}
>>"%tmp%" echo osdevice                partition=D:
>>"%tmp%" echo safeboot                Network
>>"%tmp%" echo safebootalternateshell  Yes
call :field identifier "{12345678-1234-1234-1234-123456789abc}" || goto bad
call :field osdevice "partition=D:" || goto bad
call :field safeboot network || goto bad
call :field safebootalternateshell yes || goto bad
call :field safeboot minimal && goto bad
call :field nonexistent && goto bad
>"%tmp%" echo identifier {12345678-1234-1234-1234-123456789abc}
call :field identifier "{12345678-1234-1234-1234-123456789abc}" || goto bad
call :field safeboot && goto bad
del /q "%tmp%"
exit /b 0
:bad
del /q "%tmp%"
exit /b 1
'@
    $parserFile = Join-Path $env:TEMP ('wrsm-parser-' + [guid]::NewGuid().ToString('N') + '.cmd')
    try {
        ($parserInput + "`r`n" + $field) | Set-Content -LiteralPath $parserFile -Encoding ASCII
        $null = Invoke-Tool $env:ComSpec @('/d','/c',('"' + $parserFile + '"'))
        Write-Host 'Recovery command parser validated.' -ForegroundColor Green
    } finally { Remove-Item -LiteralPath $parserFile -Force -ErrorAction SilentlyContinue }
}

function Install-Wrapper {
    $existing = Read-State
    if ($null -ne $existing -and -not (Has-SupportedState $existing)) { throw 'An existing recovery configuration needs restoration. Remove duplicate managed boot entries in WinRE, then use option 10.' }
    if ($null -ne $existing -and $existing.Status -ne 'Restored') {
        throw 'An installation or interrupted installation already exists. Use status or uninstall first.'
    }
    Assert-RecoveryParser
    Assert-PlainVolume
    $loc = Get-ReLocation
    if (-not $loc) { throw 'WinRE must already be enabled before installation.' }
    $target = Read-LoaderGuid '{current}'
    if ($target -ne (Read-LoaderGuid '{default}')) { throw 'Current loader is not the default. Multi-boot configuration not supported.' }
    Assert-NoDuplicateEntries
    if (Test-SafeFlags $target) { throw 'Current loader already has Safe Mode configured. Clear it in WinRE first.' }
    if ((Get-PSDrive -Name ($env:SystemDrive.Substring(0,1))).Free -lt 6GB) { throw 'At least 6 GiB free on the OS volume is required.' }
    Write-Host "Existing WinRE: $loc`nDefault Windows loader: $target"
    if (-not (Confirm-Action 'Install WinRE Safe Mode? Confirm you have a verified backup and recovery media.')) { return }
    if (Test-Path -LiteralPath $Root) {
        if ($null -eq $existing) { throw 'Unrecognized configuration directory. Inspect it before installing.' }
        # Keep previous backup until new installation completes. Remove old
        # sessions only after verifying the newly registered wrapper.
        if (Test-ManagedLocation $loc) { throw 'The recovery image is inside the configuration directory. Restore the original image before reinstalling.' }
    } else { $null = New-Item -ItemType Directory -Path $Root }
    if ((Get-Item -LiteralPath $Root -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Unexpected reparse point at configuration directory.' }
    $null = Invoke-Tool (Join-Path $env:windir 'System32\icacls.exe') @($Root, '/inheritance:r', '/grant:r', '*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F')
    $s = [pscustomobject]@{
        Schema = $Schema; Session = [guid]::NewGuid().ToString('N'); Target = $target;
        Status = 'Installing'; Location = $loc; OriginalHash = ''; CustomHash = ''
    }
    $session = Session-Path $s
    $stage = Join-Path $session 'custom'
    $mount = Join-Path $session 'mount'
    $backup = Join-Path $session 'original.wim'
    $custom = Join-Path $stage 'winre.wim'
    $null = New-Item -ItemType Directory -Path $session, $stage, $mount
    Save-State $s
    $mounted = $false
    $mountAttempted = $false
    $disableAttempted = $false
    try {
        Backup-RegisteredImage $loc $backup
        $s.OriginalHash = (Get-FileHash -LiteralPath $backup -Algorithm SHA256).Hash
        Save-State $s
        Copy-Item -LiteralPath $backup -Destination $custom -Force
        (Get-Item -LiteralPath $custom -Force).Attributes = [IO.FileAttributes]::Normal
        $mountAttempted = $true
        $null = Invoke-Tool $Dism @('/Mount-Image', "/ImageFile:$custom", '/Index:1', "/MountDir:$mount")
        $mounted = $true
        $sys32 = Join-Path $mount 'Windows\System32'
        $ini = Join-Path $sys32 'winpeshl.ini'
        foreach ($name in @('cmd.exe','bcdedit.exe','wpeutil.exe','wpeinit.exe','winpeshl.ini')) {
            if (-not (Test-Path -LiteralPath (Join-Path $sys32 $name) -PathType Leaf)) { throw "Required WinRE component missing: $name" }
        }
        if (-not (Test-Path -LiteralPath (Join-Path $mount 'sources\recovery\recenv.exe') -PathType Leaf)) { throw 'Stock recovery application not found.' }
        $lines = @(Get-Content -LiteralPath $ini | ForEach-Object { $_.Trim() } | Where-Object { $_ -and -not $_.StartsWith(';') })
        if ($lines.Count -ne 2 -or $lines[0] -ine '[LaunchApp]') {
            throw 'Unexpected winpeshl.ini format. Will not overwrite an unknown recovery shell.'
        }
        $appMatch = [regex]::Match($lines[1], '(?i)^AppPath\s*=\s*((?:X:|%SYSTEMDRIVE%)\\sources\\recovery\\recenv\.exe)$')
        if (-not $appMatch.Success) { throw 'Unexpected recovery application; refusing to replace the shell.' }
        $originalApp = $appMatch.Groups[1].Value
        $payload = $RecoveryScript.Replace('__DATANAME__', $DataName).Replace('__SESSION__', $s.Session).Replace('__TARGET__', $target)
        $payload | Set-Content -LiteralPath (Join-Path $sys32 $WrapperName) -Encoding ASCII
        @('[LaunchApps]', ('%SYSTEMROOT%\System32\cmd.exe, /d /c %SYSTEMROOT%\System32\' + $WrapperName), $originalApp) | Set-Content -LiteralPath $ini -Encoding ASCII
        $null = Invoke-Tool $Dism @('/Unmount-Image', "/MountDir:$mount", '/Commit')
        $mounted = $false
        $mountAttempted = $false
        $s.CustomHash = (Get-FileHash -LiteralPath $custom -Algorithm SHA256).Hash
        Save-State $s
        # Do not disable stock WinRE until the custom image is built and committed.
        if ((Get-ReLocation) -ine $loc) { throw 'Registered WinRE location changed during preparation.' }
        $disableAttempted = $true
        $null = Invoke-Tool $ReAgent @('/disable')
        if (Get-ReLocation) { throw 'WinRE still reports an active location after disable.' }
        $null = Invoke-Tool $ReAgent @('/setreimage', '/path', $stage)
        $null = Invoke-Tool $ReAgent @('/enable')
        $s.Location = Get-ReLocation
        if (-not $s.Location) { throw 'Custom WinRE registration did not report an active location.' }
        $active = Join-Path $session 'verify-custom.wim'
        try {
            Backup-RegisteredImage $s.Location $active
            if ((Get-FileHash -LiteralPath $active -Algorithm SHA256).Hash -ne $s.CustomHash) {
                throw 'Active WinRE image does not match the newly built wrapper.'
            }
        } finally { if (Test-Path -LiteralPath $active) { Remove-Item -LiteralPath $active -Force } }
        $s.Status = 'Installed'
        Save-State $s
        Write-Host 'Installed. No request or persistent preference is armed.' -ForegroundColor Green
        # Staging files may have been moved by REAgentC. Avoid deleting anything
        # under an actively registered configuration location. Uninstall removes it.
        if (-not (Test-ManagedLocation $s.Location)) {
            try {
                if (Test-Path -LiteralPath $stage) { Assert-PlainTree $stage; Remove-Item -LiteralPath $stage -Recurse -Force }
                if (Test-Path -LiteralPath $mount) { Assert-PlainTree $mount; Remove-Item -LiteralPath $mount -Recurse -Force }
                $mounts = Invoke-Tool $Dism @('/Get-MountedImageInfo') -Quiet
                foreach ($old in @(Get-ChildItem -LiteralPath $Root -Directory -Force)) {
                    if ($old.Name -eq $s.Session -or $old.Name -notmatch '^[0-9a-f]{32}$') { continue }
                    if ($mounts.IndexOf($old.FullName, [StringComparison]::OrdinalIgnoreCase) -ge 0) { continue }
                    Assert-PlainTree $old.FullName
                    Remove-Item -LiteralPath $old.FullName -Recurse -Force
                }
            } catch { Write-Warning 'Some unused staging files remain; uninstall will retry cleanup.' }
        }
    } catch {
        Write-Warning "Installation failed: $_"
        if ($mounted -or $mountAttempted) {
            try { $null = Invoke-Tool $Dism @('/Unmount-Image', "/MountDir:$mount", '/Discard') } catch { Write-Warning "DISM discard failed: $_" }
        }
        try {
            if (-not $disableAttempted) {
                $s.Status = 'Restored'; $s.Location = Get-ReLocation; Save-State $s
                Write-Host 'Original recovery registration was not changed.'
            } elseif ($s.OriginalHash -and (Test-Path -LiteralPath $backup)) {
                Restore-Image $s
            } elseif ($disableAttempted) {
                if (-not (Get-ReLocation)) { $null = Invoke-Tool $ReAgent @('/enable') }
                if (-not (Get-ReLocation)) { throw 'Original WinRE could not be re-enabled.' }
                $s.Status = 'Restored'; $s.Location = Get-ReLocation; Save-State $s
            }
            if ($disableAttempted) { Write-Warning 'Recovery registration rollback completed. Verify with reagentc /info.' }
        } catch {
            $s.Status = 'RecoveryNeeded'; Save-State $s
            Write-Warning "Automatic recovery rollback failed: $_. Keep the backup and use independent recovery media if necessary."
        }
        throw 'Installation did not complete.'
    }
}

function Get-InstalledState {
    $s = Read-State
    if (-not (Has-SupportedState $s) -or $s.Status -ne 'Installed') { throw 'Install the wrapper first or finish the pending uninstall.' }
    Assert-DefaultLoader $s.Target
    Assert-NoDuplicateEntries
    Assert-RecoveryActive $s
    return $s
}
function Select-Mode {
    Write-Host '1. Minimal / 2. Networking / 3. Command Prompt / 0. Cancel'
    switch (Read-Host 'Safe Mode type') {
        '1' { return 'minimal' }
        '2' { return 'network' }
        '3' { return 'command' }
        '0' { return '' }
        default { throw 'Invalid Safe Mode selection.' }
    }
}
function Request-RecoveryRestart {
    # REAgentC is the only boot-scheduling interface used in running Windows.
    # If it fails, leave the marker in place for an alternative manual WinRE entry.
    try { $null = Invoke-Tool $ReAgent @('/boottore') }
    catch { throw "Could not schedule WinRE. The request remains saved; try Shift+Restart or Advanced startup; option 7 cancels the request. $_" }
    try { $null = Invoke-Tool (Join-Path $env:windir 'System32\shutdown.exe') @('/r','/t','0') }
    catch { throw "WinRE is scheduled; restart manually. $_" }
}
function Apply-Once {
    $s = Get-InstalledState
    Assert-PlainVolume
    $mode = Select-Mode
    if (-not $mode) { return }
    if (-not (Confirm-Action "Apply $mode through WinRE now? Safe Mode will remain until cleared. Save your work.")) { return }
    $session = Session-Path $s
    Set-Marker (Join-Path $session 'request.flag') $mode
    Request-RecoveryRestart
}
function Set-Persistent {
    $s = Get-InstalledState
    Assert-PlainVolume
    $mode = Select-Mode
    if (-not $mode) { return }
    Write-Host 'This preference intercepts future WinRE boots, including automatic recovery. If Safe Mode is already configured, stock recovery opens as a loop guard.'
    Write-Host '1. Save and boot now / 2. Save for future WinRE boots / 0. Cancel'
    $when = Read-Host 'Activation'
    if ($when -eq '0') { return }
    if ($when -notin @('1','2')) { throw 'Invalid activation choice.' }
    if (-not (Confirm-Action 'Save persistent recovery preference?')) { return }
    $session = Session-Path $s
    Set-Marker (Join-Path $session 'persistent.flag') $mode
    Remove-Marker (Join-Path $session 'request.flag')
    if ($when -eq '1') {
        # Explicit override allows changing mode even when safeboot is set.
        Set-Marker (Join-Path $session 'request.flag') $mode
        Request-RecoveryRestart
    } else { Write-Host "Saved persistent mode: $mode. Boot configuration has not been changed." }
}
function Clear-Mode {
    $s = Get-InstalledState
    $session = Session-Path $s
    Write-Host '1. Return to normal Windows, keep persistent preference for future WinRE boots'
    Write-Host '2. Return to normal Windows and disable persistent preference'
    Write-Host '0. Cancel'
    $choice = Read-Host 'Selection'
    if ($choice -eq '0') { return }
    if ($choice -notin @('1','2')) { throw 'Invalid selection.' }
    if (-not (Confirm-Action 'Clear Safe Mode via WinRE if configured? Save your work.')) { return }
    if ($choice -eq '2') { Remove-Marker (Join-Path $session 'persistent.flag') }
    Remove-Marker (Join-Path $session 'request.flag')
    if (Test-SafeFlags $s.Target) {
        Set-Marker (Join-Path $session 'request.flag') 'clear'
        Request-RecoveryRestart
    } else { Write-Host 'No Safe Mode options are set on the default loader.' }
}
function Open-StockRecovery {
    $s = Get-InstalledState
    if (-not (Confirm-Action 'Open stock WinRE on the next boot, without changing the loader? Save your work.')) { return }
    Set-Marker (Join-Path (Session-Path $s) 'request.flag') 'stock'
    Request-RecoveryRestart
}
function Show-Status {
    $null = Invoke-Tool $ReAgent @('/info')
    $s = Read-State
    if ($null -eq $s) { Write-Host 'No installation recorded.'; return }
    if (-not (Has-SupportedState $s)) { Write-Host "Existing recovery configuration: $($s.Status). Use option 10 after removing duplicate managed boot entries in WinRE."; return }
    $session = Session-Path $s
    Write-Host "Installation: $($s.Status)"
    Write-Host "Saved WinRE location: $($s.Location)"
    Write-Host "Current WinRE location: $(Get-ReLocation)"
    Write-Host "Default loader: $($s.Target)"
    Write-Host "Safe Mode configured: $(Test-SafeFlags $s.Target)"
    $bcd = Get-LoaderText $s.Target
    $bcd -split '\r?\n' | Where-Object { $_ -match '^\s*safeboot(?:alternateshell)?\s' } | ForEach-Object { Write-Host $_ }
    $pref = Get-Marker (Join-Path $session 'persistent.flag')
    $request = Get-Marker (Join-Path $session 'request.flag')
    if (-not $pref) { $pref = 'Off' }
    if (-not $request) { $request = 'None' }
    Write-Host "Persistent mode: $pref"
    Write-Host "Next WinRE override: $request"
}
function Cancel-Requests {
    $s = Read-State
    if (-not (Has-SupportedState $s)) { throw 'No supported installation is recorded.' }
    if (-not (Confirm-Action 'Delete pending request and persistent preference? This does not clear an already configured Safe Mode or cancel a scheduled WinRE boot.')) { return }
    $session = Session-Path $s
    Remove-Marker (Join-Path $session 'request.flag')
    Remove-Marker (Join-Path $session 'persistent.flag')
    Write-Host 'Automatic requests disabled. Use option 4 to clear Safe Mode if it is already set.'
}
function Uninstall-Wrapper {
    $s = Read-State
    if ($null -eq $s) { Write-Host 'No installation recorded.'; return }
    if (-not (Has-SupportedState $s)) { throw 'Remove duplicate managed boot entries in WinRE and use option 10 to restore the existing recovery configuration.' }
    Assert-DefaultLoader $s.Target
    Assert-NoDuplicateEntries
    if ($s.Status -notin @('Installed','UninstallPending','Restored','RecoveryNeeded','Installing')) { throw 'Unknown installation state.' }
    if (-not (Confirm-Action 'Fully uninstall wrapper, restore stock WinRE, remove its configuration and backups after verification?')) { return }
    $session = Session-Path $s
    Remove-Marker (Join-Path $session 'persistent.flag')
    Remove-Marker (Join-Path $session 'request.flag')
    if (Test-SafeFlags $s.Target) {
        if ($s.Status -notin @('Installed','UninstallPending')) { throw 'Clear Safe Mode from recovery Command Prompt before restoring the original WIM.' }
        Assert-RecoveryActive $s
        $s.Status = 'UninstallPending'
        Save-State $s
        Set-Marker (Join-Path $session 'request.flag') 'clear'
        Write-Host 'After the two reboots, run this script again and choose Uninstall to finish removing the original backup and all configuration files.'
        Request-RecoveryRestart
        return
    }
    # If a previous clear operation succeeded, do not reinstall a boot hook or
    # schedule a task. Finish here in running Windows, using REAgentC only.
    if (Test-Path 'HKLM:\SYSTEM\CurrentControlSet\Control\SafeBoot\Option') {
        $opt = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\SafeBoot\Option' -ErrorAction SilentlyContinue
        if ($null -ne $opt -and $null -ne $opt.PSObject.Properties['OptionValue'] -and $opt.OptionValue -in @(1,2,3)) {
            throw 'Still running in Safe Mode. Restart normally before finishing uninstall.'
        }
    }
    if ($s.Status -in @('Installed','UninstallPending')) { Assert-WrapperRegistered $s }
    try {
        if ($s.Status -eq 'Restored') {
            if ($s.OriginalHash) { Assert-OriginalRegistered $s }
            elseif ((Get-ReLocation) -ine $s.Location) { throw 'Recovery location changed; keep files for inspection.' }
        } else {
            Restore-Image $s
        }
    } catch { $s.Status = 'RecoveryNeeded'; Save-State $s; throw }
    if (Test-SafeFlags $s.Target) { throw 'Safe Mode still configured. Keeping backup.' }
    # The standard recovery image is active and verified before files are removed.
    Remove-ConfigurationTree
    Write-Host 'Uninstalled. Stock WinRE is enabled; configuration, backups and session files have been removed.' -ForegroundColor Green
}

function Inspect-OrRepairRegistration {
    $s = Read-State
    if ($null -eq $s) { $null = Invoke-Tool $ReAgent @('/info'); return }
    $null = Invoke-Tool $ReAgent @('/info')
    Write-Host "Saved registration: $($s.Location)"
    if (-not (Has-SupportedState $s)) {
        Write-Host 'An existing recovery configuration needs restoration. Use option 10 after removing duplicate managed boot entries in WinRE.'
        return
    }
    if ($s.Status -notin @('Installed','UninstallPending')) { throw 'Installation is not active. Use uninstall or inspect the original backup.' }
    Assert-DefaultLoader $s.Target
    if (-not (Get-ReLocation)) {
        if (Test-SafeFlags $s.Target) { throw 'Return to normal Windows using recovery Command Prompt before attempting REAgentC /enable.' }
        if (-not (Confirm-Action 'WinRE is not reporting an active location. Attempt REAgentC /enable and verify the resulting image?')) { return }
        $null = Invoke-Tool $ReAgent @('/enable')
    }
    Assert-WrapperRegistered $s
    Write-Host 'The registered recovery image matches this installation.' -ForegroundColor Green
}
function Restore-ExistingConfiguration {
    $s = Read-State
    if ($null -eq $s -or (Has-SupportedState $s)) { throw 'No separate recovery configuration requires restoration. Use option 8 to uninstall the active wrapper.' }
    Assert-PlainVolume
    Assert-DefaultLoader $s.Target
    Assert-NoDuplicateEntries
    if (Test-SafeFlags $s.Target) { throw 'Clear existing Safe Mode flags from WinRE before restoring the recovery configuration.' }
    $session = Session-Path $s
    $backup = Join-Path $session 'original.wim'
    if (-not (Test-Path -LiteralPath $backup -PathType Leaf)) { throw 'Original WIM backup is missing. Keep the existing files.' }
    if ((Get-FileHash -LiteralPath $backup -Algorithm SHA256).Hash -ne $s.OriginalHash) { throw 'Original WIM backup hash mismatch.' }
    $location = Get-ReLocation
    if (-not $location) { throw 'WinRE is disabled. Re-enable it from normal Windows and inspect before restoring the recovery configuration.' }
    if (-not (Confirm-Action 'Verify the recovery image, restore the saved original WIM if necessary, and remove its configuration files?')) { return }
    Remove-Marker (Join-Path $session 'request.flag')
    $check = Join-Path $session ('restore-check-' + [guid]::NewGuid().ToString('N') + '.wim')
    $mount = Join-Path $session ('restore-mount-' + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $mount
    $hash = ''
    $mounted = $false
    try {
        Backup-RegisteredImage $location $check
        $hash = (Get-FileHash -LiteralPath $check -Algorithm SHA256).Hash
        if ($hash -ne $s.OriginalHash) {
            $null = Invoke-Tool $Dism @('/Mount-Image', "/ImageFile:$check", '/Index:1', "/MountDir:$mount", '/ReadOnly')
            $mounted = $true
            $cmd = Join-Path $mount ('Windows\System32\' + $WrapperName)
            $ini = Join-Path $mount 'Windows\System32\winpeshl.ini'
            if (-not (Test-Path -LiteralPath $cmd -PathType Leaf) -or -not (Test-Path -LiteralPath $ini -PathType Leaf)) { throw 'Current image is neither the saved original nor a recognized wrapper. It may be newer. Keeping all files.' }
            $payload = Get-Content -LiteralPath $cmd -Raw
            $shell = Get-Content -LiteralPath $ini -Raw
            if ($payload.IndexOf(('set "rel=\Windows\' + $DataName + '\' + $s.Session + '"'), [StringComparison]::OrdinalIgnoreCase) -lt 0 -or
                $payload.IndexOf(('set "target=' + $s.Target + '"'), [StringComparison]::OrdinalIgnoreCase) -lt 0 -or
                $shell -notmatch ([regex]::Escape($WrapperName))) { throw 'The wrapper identity does not match the recorded session. Keeping all files.' }
        }
    } finally {
        if ($mounted) { $null = Invoke-Tool $Dism @('/Unmount-Image', "/MountDir:$mount", '/Discard') }
        if (Test-Path -LiteralPath $check) { Remove-Item -LiteralPath $check -Force }
        if (Test-Path -LiteralPath $mount) { Assert-PlainTree $mount; Remove-Item -LiteralPath $mount -Force }
    }
    if ((Get-ReLocation) -ine $location) { throw 'Recovery registration changed during inspection. Retry.' }
    # Normalize the verified configuration metadata only after checking the active image.
    $s | Add-Member -NotePropertyName Schema -NotePropertyValue $Schema -Force
    $s | Add-Member -NotePropertyName CustomHash -NotePropertyValue $hash -Force
    $s.Location = $location
    if ($hash -eq $s.OriginalHash -and -not (Test-ManagedLocation $location)) {
        $s.Status = 'Restored'; Save-State $s; Assert-OriginalRegistered $s
    } else {
        $s.Status = 'RecoveryNeeded'; Save-State $s
        Restore-Image $s
    }
    Remove-ConfigurationTree
    Write-Host 'Configuration removed; verified stock WinRE is active. Select option 1 to install the wrapper.' -ForegroundColor Green
}

while ($true) {
    Write-Host "`nWinRE Safe Mode" -ForegroundColor Cyan
    Write-Host '1. Install wrapper'
    Write-Host '2. Apply Safe Mode through WinRE (one request, BCD remains set)'
    Write-Host '3. Save persistent WinRE Safe Mode preference'
    Write-Host '4. Restore normal boot (keep or disable persistent preference)'
    Write-Host '5. Open stock WinRE once (override persistent preference)'
    Write-Host '6. Status'
    Write-Host '7. Cancel all automatic requests/preferences (does not clear BCD)'
    Write-Host '8. Full uninstall / finish pending uninstall'
    Write-Host '9. Inspect or repair WinRE registration'
    Write-Host '10. Restore existing recovery configuration'
    Write-Host '0. Exit'
    try {
        switch (Read-Host 'Selection') {
            '1' { Install-Wrapper }
            '2' { Apply-Once }
            '3' { Set-Persistent }
            '4' { Clear-Mode }
            '5' { Open-StockRecovery }
            '6' { Show-Status }
            '7' { Cancel-Requests }
            '8' { Uninstall-Wrapper }
            '9' { Inspect-OrRepairRegistration }
            '10' { Restore-ExistingConfiguration }
            '0' { return }
            default { Write-Warning 'Invalid menu selection.' }
        }
    } catch { Write-Warning $_.Exception.Message }
}
