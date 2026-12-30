<# :
:: =========================================================================
:: Firefox Portable Updater
:: Author: SeriousHoax
:: GitHub: https://github.com/SeriousHoax
:: License: MIT
::
:: Dependencies:
:: - Dependencies\7zr.exe    (Required for extraction)
:: - Dependencies\aria2c.exe (Optional for faster downloading)
::
:: Usage:
::   Firefox-Portable-Updater.cmd                   -- install/update to latest
::   Firefox-Portable-Updater.cmd --version 160.0   -- install/downgrade to 160.0
::   Firefox-Portable-Updater.cmd -v 160.0          -- same, short form
:: =========================================================================
@echo off
setlocal DisableDelayedExpansion
set "TARGET_VERSION="
:parse_args
if "%~1"=="" goto done_args
if /i "%~1"=="--version" (
    set "TARGET_VERSION=%~2"
    shift & shift & goto parse_args
)
if /i "%~1"=="-v" (
    set "TARGET_VERSION=%~2"
    shift & shift & goto parse_args
)
shift & goto parse_args
:done_args
set "SCRIPT_DIR=%~dp0"
set "SCRIPT_PATH=%~f0"
set "PS_EXE=powershell"
where pwsh >nul 2>&1 && set "PS_EXE=pwsh"
%PS_EXE% -NoProfile -ExecutionPolicy Bypass -Command "& ([ScriptBlock]::Create((Get-Content -LiteralPath $env:SCRIPT_PATH -Raw)))"
exit /b %errorlevel%
#>

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch {}

$LatestUrl = "https://download.mozilla.org/?product=firefox-latest-ssl&os=win64&lang=en-US"
$VersionedUrlTemplate = "https://releases.mozilla.org/pub/firefox/releases/{0}/win64/en-US/Firefox%20Setup%20{0}.exe"
$TargetVersion = $env:TARGET_VERSION

function Find-Dependency {
    param($BaseDir, $Name)
    $path = Join-Path $BaseDir "Dependencies\$Name"
    if (Test-Path -LiteralPath $path) { return $path }
    return $null
}

function Get-LocalVersion {
    param($ExePath)
    $ini = Join-Path (Split-Path $ExePath) "application.ini"
    Write-Host "Debug Local: Checking '$ini'"
    if (Test-Path -LiteralPath $ini) {
        $content = Get-Content -LiteralPath $ini -Raw -ErrorAction SilentlyContinue
        if ($content -match '(?m)^Version=(.+)$') {
            $ver = $matches[1].Trim()
            Write-Host "Debug Local: Found version '$ver'"
            return $ver
        }
        Write-Host "Debug Local: No Version= line found"
    } else {
        Write-Host "Debug Local: File not found"
    }
    return $null
}

function Get-RemoteVersion {
    param($Url)
    try {
        $request = [Net.HttpWebRequest]::Create($Url)
        $request.UserAgent = "Mozilla/5.0"
        $request.Method = "HEAD"
        $request.Timeout = 10000
        $request.AllowAutoRedirect = $true
        $response = $request.GetResponse()
        $finalUrl = $response.ResponseUri.AbsoluteUri
        $response.Close()
        Write-Host "Debug Remote: URL='$finalUrl'"
        if ($finalUrl -match '(\d+\.\d+(?:\.\d+)?)') {
            $ver = $matches[1]
            Write-Host "Debug Remote: Found version '$ver'"
            return $ver
        }
        Write-Host "Debug Remote: Regex did not match"
    } catch {
        Write-Host "Debug Remote: Error - $_"
    }
    return $null
}

function Compare-Versions {
    param($Ver1, $Ver2)
    if (-not $Ver1 -or -not $Ver2) { return $false }
    $v1 = @($Ver1 -split '\.' | ForEach-Object { [int]$_ })
    $v2 = @($Ver2 -split '\.' | ForEach-Object { [int]$_ })
    $maxLen = [Math]::Max($v1.Length, $v2.Length)
    for ($i = 0; $i -lt $maxLen; $i++) {
        $p1 = if ($i -lt $v1.Length) { $v1[$i] } else { 0 }
        $p2 = if ($i -lt $v2.Length) { $v2[$i] } else { 0 }
        if ($p1 -ne $p2) { return $false }
    }
    return $true
}

function Invoke-Aria2Download {
    param($Url, $Dest, $Aria2Path)
    try {
        $argLine = '"{0}" -o "{1}" -d "{2}" -x 8 -s 8 -k 1M --file-allocation=none --allow-overwrite=true --auto-file-renaming=false --summary-interval=0 --user-agent=Mozilla/5.0' -f `
            $Url, (Split-Path $Dest -Leaf), (Split-Path $Dest)
        Write-Host "Downloading with aria2 (8 connections)...`n"
        # Start-Process keeps aria2 output out of the function's return value
        $proc = Start-Process -FilePath $Aria2Path -ArgumentList $argLine -NoNewWindow -Wait -PassThru
        return ($proc.ExitCode -eq 0)
    } catch {
        Write-Host "aria2 download failed: $_"
        return $false
    }
}

function Get-FileDownload {
    param($Url, $Dest, $Aria2Path)
    if ($Aria2Path) {
        if (Invoke-Aria2Download $Url $Dest $Aria2Path) { return }
        Write-Host "Falling back to default download method..."
    }
    $request = [Net.HttpWebRequest]::Create($Url)
    $request.UserAgent = "Mozilla/5.0"
    $request.Timeout = 60000
    $request.ReadWriteTimeout = 60000
    $response = $null; $stream = $null; $file = $null
    try {
        $response = $request.GetResponse()
        $total = $response.ContentLength
        $stream = $response.GetResponseStream()
        $file = [IO.File]::Create($Dest)
        $buffer = New-Object byte[] 65536
        $done = [long]0
        $last = -1
        while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $file.Write($buffer, 0, $read)
            $done += $read
            if ($total -gt 0) {
                $percent = [int][Math]::Floor($done * 100 / $total)
                if ($percent -ne $last) {
                    Write-Host "`rDownloading: $percent%" -NoNewline
                    $last = $percent
                }
            }
        }
        if ($total -gt 0) {
            Write-Host ""
            if ($done -ne $total) { throw "Incomplete download ($done of $total bytes)" }
        }
    } finally {
        if ($file) { $file.Close() }
        if ($stream) { $stream.Close() }
        if ($response) { $response.Close() }
    }
}

function Disable-Updates {
    param($BaseDir)
    $coreDir = Join-Path $BaseDir "Firefox\core"
    $profileDir = Join-Path $BaseDir "Firefox\profile"
    $distDir = Join-Path $coreDir "distribution"
    New-Item -ItemType Directory -Force -Path $distDir | Out-Null
    $policies = @{
        policies = @{
            DisableAppUpdate = $true
            ManualAppUpdateOnly = $true
        }
    } | ConvertTo-Json -Depth 3
    Set-Content -LiteralPath (Join-Path $distDir "policies.json") -Value $policies
    Write-Host "Enterprise policies configured (updates disabled)"

    $prefsContent = @'
user_pref("browser.shell.checkDefaultBrowser", false);
user_pref("app.update.enabled", false);
user_pref("app.update.auto", false);
user_pref("app.update.checkInstallTime", false);
user_pref("app.update.service.enabled", false);
user_pref("app.update.staging.enabled", false);
user_pref("app.update.silent", false);
'@
    New-Item -ItemType Directory -Force -Path $profileDir | Out-Null
    $userJs = Join-Path $profileDir "user.js"
    if (Test-Path -LiteralPath $userJs) {
        $existing = Get-Content -LiteralPath $userJs -Raw
        if ($existing -notmatch "app.update.enabled") {
            Add-Content -LiteralPath $userJs -Value "`n$prefsContent"
        }
    } else {
        Set-Content -LiteralPath $userJs -Value $prefsContent
    }
    Write-Host "Profile preferences configured (updates disabled via user.js)"
}

function New-Shortcut {
    param($BaseDir)
    $shortcutPath = Join-Path $BaseDir "Firefox Portable.lnk"
    $exePath = Join-Path $BaseDir "Firefox\core\firefox.exe"
    $profilePath = Join-Path $BaseDir "Firefox\profile"
    if (-not (Test-Path -LiteralPath $exePath)) { return }
    try {
        $ws = New-Object -ComObject WScript.Shell
        $shortcut = $ws.CreateShortcut($shortcutPath)
        $shortcut.TargetPath = $exePath
        $shortcut.Arguments = "-profile `"$profilePath`" -no-remote"
        $shortcut.WorkingDirectory = Split-Path $exePath
        $shortcut.IconLocation = $exePath
        $shortcut.Save()
        Write-Host "Shortcut created: $shortcutPath"
    } catch {
        Write-Host "Warning: Could not create shortcut"
    }
}

function Expand-Package {
    param($SevenZip, $Archive, $Dest)
    New-Item -ItemType Directory -Force -Path $Dest | Out-Null
    & $SevenZip x $Archive "-o$Dest" -y | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "7zr exited with code $LASTEXITCODE" }
}

function Install-Firefox {
    param($BaseDir, $SevenZip, $Aria2Path)
    $installDir = Join-Path $BaseDir "Firefox"
    $coreDir = Join-Path $installDir "core"
    $backupDir = Join-Path $installDir "core_backup"
    $profileDir = Join-Path $installDir "profile"
    $exe = Join-Path $coreDir "firefox.exe"
    $currentVer = if (Test-Path -LiteralPath $exe) { Get-LocalVersion $exe } else { $null }

    if ($TargetVersion) {
        $url = $VersionedUrlTemplate -f $TargetVersion
        Write-Host "Target version: $TargetVersion"
        if ($currentVer) {
            Write-Host "Installed: $currentVer"
            if (Compare-Versions $currentVer $TargetVersion) {
                Write-Host "Firefox $TargetVersion is already installed"
                Disable-Updates $BaseDir
                return $true
            }
        }
        $action = if ($currentVer) { "Downgrading" } else { "Installing" }
        Write-Host "$action Firefox to $TargetVersion..."
    } else {
        $url = $LatestUrl
        $remoteVer = Get-RemoteVersion $url
        Write-Host "Debug: Current='$currentVer' Remote='$remoteVer'"
        if ($currentVer) {
            Write-Host "Installed: $currentVer, Remote: $remoteVer"
            if (-not $remoteVer) {
                Write-Host "Error: Could not check the latest version. Nothing was changed."
                return $false
            }
            $match = Compare-Versions $currentVer $remoteVer
            Write-Host "Debug: Version match = $match"
            if ($match) {
                Write-Host "Firefox is up to date"
                Disable-Updates $BaseDir
                return $true
            }
            Write-Host "Updating Firefox..."
        } else {
            Write-Host "Installing Firefox..."
        }
    }

    $tempDir = Join-Path $BaseDir "temp"
    $backedUp = $false
    try {
        if (Test-Path -LiteralPath $tempDir) { Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue }
        New-Item -ItemType Directory -Force -Path $tempDir | Out-Null
        $installer = Join-Path $tempDir "installer.exe"
        Get-FileDownload $url $installer $Aria2Path

        Write-Host "Extracting..."
        $extractDir = Join-Path $tempDir "extract"
        Expand-Package $SevenZip $installer $extractDir
        $found = Get-ChildItem -LiteralPath $extractDir -Recurse -File -Filter "firefox.exe" | Select-Object -First 1
        if (-not $found) {
            Write-Host "Error: Firefox core not found"
            return $false
        }

        New-Item -ItemType Directory -Force -Path $installDir | Out-Null
        if (Test-Path -LiteralPath $coreDir) {
            if (Test-Path -LiteralPath $backupDir) { Remove-Item -LiteralPath $backupDir -Recurse -Force }
            try {
                # All-or-nothing rename, fails cleanly if Firefox is running
                [IO.Directory]::Move($coreDir, $backupDir)
            } catch {
                Write-Host "Cannot update: close Firefox completely and run the script again."
                return $false
            }
            $backedUp = $true
        }
        [IO.Directory]::Move($found.DirectoryName, $coreDir)
        New-Item -ItemType Directory -Force -Path $profileDir | Out-Null

        $newVer = Get-LocalVersion $exe
        Write-Host "Success! Firefox version: $newVer"
        Disable-Updates $BaseDir
        Remove-Item -LiteralPath $backupDir -Recurse -Force -ErrorAction SilentlyContinue
        return $true
    } catch {
        Write-Host "Error: $_"
        if ($backedUp) {
            if (Test-Path -LiteralPath $coreDir) { Remove-Item -LiteralPath $coreDir -Recurse -Force -ErrorAction SilentlyContinue }
            [IO.Directory]::Move($backupDir, $coreDir)
        }
        return $false
    } finally {
        if (Test-Path -LiteralPath $tempDir) {
            Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

# --- Main ---
$psName = if ($PSVersionTable.PSVersion.Major -ge 7) { "PowerShell 7+" } else { "Windows PowerShell" }
Write-Host "Using: $psName`n"
$baseDir = $env:SCRIPT_DIR.TrimEnd('\')
$sevenZip = Find-Dependency $baseDir "7zr.exe"
if (-not $sevenZip) {
    Write-Host "Error: 7zr.exe not found in Dependencies folder." -ForegroundColor Red
    Read-Host "Press Enter to exit"
    exit 1
}
$aria2Path = Find-Dependency $baseDir "aria2c.exe"
if ($aria2Path) {
    Write-Host "Found aria2: $aria2Path"
} else {
    Write-Host "aria2 not found, using default download method"
}
Write-Host "Working directory: $baseDir`n"

$success = $false
try {
    $success = Install-Firefox $baseDir $sevenZip $aria2Path
    New-Shortcut $baseDir
} catch {
    Write-Host "Error: $_"
    $success = $false
}

if ($success) {
    Write-Host "`nSuccess! Closing in 3 seconds..." -ForegroundColor Green
    Write-Host "Press Enter to close immediately" -ForegroundColor Gray
    for ($i = 3; $i -gt 0; $i--) {
        Write-Host "$i..." -NoNewline
        $until = [DateTime]::Now.AddSeconds(1)
        while ([DateTime]::Now -lt $until) {
            $enter = $false
            try { $enter = [Console]::KeyAvailable -and [Console]::ReadKey($true).Key -eq 'Enter' } catch {}
            if ($enter) {
                Write-Host "`nClosing now..."
                exit 0
            }
            Start-Sleep -Milliseconds 50
        }
    }
    Write-Host ""
    exit 0
}
Write-Host "`nErrors occurred. Press Enter to exit." -ForegroundColor Red
Read-Host | Out-Null
exit 1
