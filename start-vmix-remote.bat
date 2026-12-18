<# :
@echo off
setlocal
set "VMIX_REPO=%~dp0"
set "VMIX_SELF=%~f0"
set "VMIX_ARG=%~1"
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Invoke-Expression (Get-Content -LiteralPath $env:VMIX_SELF -Raw)"
exit /b %errorlevel%
#>

$ErrorActionPreference = 'Stop'
$repoDir = $env:VMIX_REPO.TrimEnd('\')
$selfBat = $env:VMIX_SELF
$mode = ($env:VMIX_ARG | Out-String).Trim().ToLowerInvariant()

function Get-VmixEnv {
    param([switch]$CreateIfMissing)
    $defaults = [ordered]@{
        NGINX_DIR      = 'auto'
        WEB_ROOT       = './html'
        HTTP_PORT      = '8080'
        ALLOWED_SUBNET = '192.168.0.0/16'
        VMIX_HOST      = '127.0.0.1'
        VMIX_PORT      = '8088'
        SNAPS_DIR      = './snaps'
        SNAP_DELAY_MS  = '80'
        SNAP_UI_MS     = '120'
        POLL_MS        = '500'
    }
    $envFile = Join-Path $repoDir '.env'
    $exampleFile = Join-Path $repoDir '.env.example'
    if ($CreateIfMissing -and -not (Test-Path $envFile) -and (Test-Path $exampleFile)) {
        Copy-Item -Path $exampleFile -Destination $envFile
    }
    $sourceFile = if (Test-Path $envFile) { $envFile } elseif (Test-Path $exampleFile) { $exampleFile } else { $null }
    if ($sourceFile) {
        foreach ($rawLine in (Get-Content -Path $sourceFile -Encoding UTF8)) {
            $line = $rawLine.Trim()
            if (-not $line -or $line.StartsWith('#')) { continue }
            $idx = $line.IndexOf('=')
            if ($idx -lt 1) { continue }
            $key = $line.Substring(0, $idx).Trim()
            $val = $line.Substring($idx + 1).Trim()
            if (($val.StartsWith('"') -and $val.EndsWith('"')) -or ($val.StartsWith("'") -and $val.EndsWith("'"))) {
                $val = $val.Substring(1, $val.Length - 2)
            }
            $defaults[$key] = $val
        }
    }
    return $defaults
}

function Resolve-VmixPath {
    param([string]$RawPath)
    $expanded = [Environment]::ExpandEnvironmentVariables(($RawPath -replace '/', '\').Trim())
    if ([System.IO.Path]::IsPathRooted($expanded)) {
        return [System.IO.Path]::GetFullPath($expanded).TrimEnd('\')
    }
    return [System.IO.Path]::GetFullPath((Join-Path $repoDir $expanded)).TrimEnd('\')
}

function Resolve-NginxDir {
    param([hashtable]$EnvCfg)
    $raw = ($EnvCfg['NGINX_DIR'] | Out-String).Trim()
    if (-not $raw -or $raw -ieq 'auto') {
        $candidates = New-Object System.Collections.Generic.List[string]
        $candidates.Add($repoDir)
        $parent = Split-Path -Parent $repoDir
        if ($parent -and (Test-Path $parent)) {
            Get-ChildItem -Path $parent -Filter 'nginx*' -Directory -ErrorAction SilentlyContinue | ForEach-Object {
                $candidates.Add($_.FullName)
                Get-ChildItem -Path $_.FullName -Filter 'nginx*' -Directory -ErrorAction SilentlyContinue | ForEach-Object {
                    $candidates.Add($_.FullName)
                }
            }
        }
        foreach ($p in @('C:\nginx', 'C:\tools\nginx', 'C:\Program Files\nginx')) { $candidates.Add($p) }
        Get-ChildItem -Path 'C:\' -Filter 'nginx*' -Directory -ErrorAction SilentlyContinue | ForEach-Object { $candidates.Add($_.FullName) }
        foreach ($c in $candidates) {
            if ($c -and (Test-Path (Join-Path $c 'nginx.exe'))) { return $c.TrimEnd('\') }
        }
        $cmd = Get-Command 'nginx.exe' -ErrorAction SilentlyContinue
        if ($cmd) { return (Split-Path -Parent $cmd.Source).TrimEnd('\') }
        return $null
    }
    $resolved = Resolve-VmixPath $raw
    if (Test-Path (Join-Path $resolved 'nginx.exe')) { return $resolved }
    return $null
}

function Get-VmixSnapProcesses {
    return @(Get-CimInstance Win32_Process -Filter "name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -match '(?i)powershell\.exe"?\s+-NoProfile\s+-ExecutionPolicy\s+Bypass\s+-WindowStyle\s+Hidden\s+-Command\s+.*VMIX_ARG=''-snaps''' })
}

# ================= MODE: -snaps (background snapshot daemon) =================
if ($mode -eq '-snaps') {
    $ErrorActionPreference = 'SilentlyContinue'
    $envCfg = Get-VmixEnv
    $snapDelayMs = [Math]::Max(20, [int]$envCfg['SNAP_DELAY_MS'])
    $apiBase = if ($env:VMIX_API_URL) { $env:VMIX_API_URL } else { "http://$($envCfg['VMIX_HOST']):$($envCfg['VMIX_PORT'])/api/" }

    $outDir = Resolve-VmixPath $envCfg['SNAPS_DIR']
    $tmpDir = Join-Path $outDir 'tmp'
    $progTmp = Join-Path $tmpDir 'program.jpg'
    $prevTmp = Join-Path $tmpDir 'preview.jpg'
    $progDst = Join-Path $outDir 'program.jpg'
    $prevDst = Join-Path $outDir 'preview.jpg'

    Add-Type -AssemblyName System.Net.Http
    $client = New-Object System.Net.Http.HttpClient
    $client.Timeout = [TimeSpan]::FromSeconds(2)

    function Ensure-SnapDirs { if (-not (Test-Path $tmpDir)) { New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null } }
    function Remove-SnapDir { if (Test-Path $outDir) { Remove-Item -Path $outDir -Recurse -Force -ErrorAction SilentlyContinue } }
    function Publish-Snap($src, $dst) {
        if (-not (Test-Path $src)) { return }
        try {
            if (Test-Path $dst) { [System.IO.File]::Replace($src, $dst, [NullString]::Value) }
            else { Move-Item -Path $src -Destination $dst -Force }
        } catch { }
    }

    $null = Register-EngineEvent -SourceIdentifier ([System.Management.Automation.PsEngineEvent]::Exiting) -MessageData $outDir -Action {
        if ($Event.MessageData -and (Test-Path $Event.MessageData)) {
            Remove-Item -Path $Event.MessageData -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    try {
        while ($true) {
            try {
                $xml = [xml]($client.GetStringAsync($apiBase).GetAwaiter().GetResult())
                if (-not $xml.vmix) { throw 'Invalid vMix XML' }
                Ensure-SnapDirs
                $pv = $xml.vmix.preview

                $r1 = $client.GetAsync("${apiBase}?Function=Snapshot&Value=$([uri]::EscapeDataString($progTmp))").GetAwaiter().GetResult()
                $r1.EnsureSuccessStatusCode() | Out-Null
                Start-Sleep -Milliseconds $snapDelayMs
                Publish-Snap $progTmp $progDst

                if ($pv) {
                    $r2 = $client.GetAsync("${apiBase}?Function=SnapshotInput&Input=$pv&Value=$([uri]::EscapeDataString($prevTmp))").GetAwaiter().GetResult()
                    $r2.EnsureSuccessStatusCode() | Out-Null
                    Start-Sleep -Milliseconds $snapDelayMs
                    Publish-Snap $prevTmp $prevDst
                } else {
                    Start-Sleep -Milliseconds $snapDelayMs
                }
            } catch {
                Remove-SnapDir
                Start-Sleep -Milliseconds 1000
            }
        }
    } finally {
        Remove-SnapDir
    }
    exit 0
}

# ================= MODE: -stop =================
if ($mode -eq '-stop') {
    $ErrorActionPreference = 'SilentlyContinue'
    $envCfg = Get-VmixEnv
    $nginxDir = Resolve-NginxDir $envCfg
    $snapsDir = Resolve-VmixPath $envCfg['SNAPS_DIR']

    Get-VmixSnapProcesses | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }

    if ($nginxDir -and (Get-Process -Name 'nginx')) {
        $nginxExe = Join-Path $nginxDir 'nginx.exe'
        $nginxPrefix = ($repoDir -replace '\\', '/').TrimEnd('/') + '/'
        & $nginxExe -p $nginxPrefix -c conf/nginx.conf -s quit *> $null
        Start-Sleep -Milliseconds 300
    }
    Get-Process -Name 'nginx' | Stop-Process -Force

    if (Test-Path $snapsDir) { Remove-Item -Path $snapsDir -Recurse -Force }
    Write-Host 'Stopped Nginx and vMix snapshot watcher.'
    exit 0
}

# ================= MODE: default (start / reload) =================
$envCfg = Get-VmixEnv -CreateIfMissing
$nginxDir = Resolve-NginxDir $envCfg
if (-not $nginxDir) {
    Write-Error 'nginx.exe not found. Set NGINX_DIR in .env to the folder containing nginx.exe.'
    exit 1
}

$nginxExe = Join-Path $nginxDir 'nginx.exe'
$webRoot = Resolve-VmixPath $envCfg['WEB_ROOT']
$snapsDir = Resolve-VmixPath $envCfg['SNAPS_DIR']

if (-not (Test-Path (Join-Path $webRoot 'index.html'))) {
    Write-Error "index.html not found in WEB_ROOT ($webRoot). Check WEB_ROOT in .env."
    exit 1
}

$allowLines = @()
foreach ($cidr in ($envCfg['ALLOWED_SUBNET'] -split ',')) {
    $c = $cidr.Trim()
    if ($c) { $allowLines += "        allow $c;" }
}

$tplPath = Join-Path $repoDir 'conf\nginx.conf.template'
$repoConfDir = Join-Path $repoDir 'conf'
$repoConfOut = Join-Path $repoConfDir 'nginx.conf'
New-Item -ItemType Directory -Path $repoConfDir -Force | Out-Null

$confText = Get-Content -Path $tplPath -Raw -Encoding UTF8
$confText = $confText.Replace('{{NGINX_DIR}}', ($nginxDir -replace '\\', '/'))
$confText = $confText.Replace('{{HTTP_PORT}}', $envCfg['HTTP_PORT'])
$confText = $confText.Replace('{{ALLOW_RULES}}', ($allowLines -join "`r`n"))
$confText = $confText.Replace('{{WEB_ROOT}}', ($webRoot -replace '\\', '/'))
$confText = $confText.Replace('{{VMIX_HOST}}', $envCfg['VMIX_HOST'])
$confText = $confText.Replace('{{VMIX_PORT}}', $envCfg['VMIX_PORT'])
$confText = $confText.Replace('{{SNAPS_DIR}}', ($snapsDir -replace '\\', '/'))
[System.IO.File]::WriteAllText($repoConfOut, $confText, (New-Object System.Text.UTF8Encoding($false)))

$snapUiMs = [Math]::Max(50, [int]$envCfg['SNAP_UI_MS'])
$pollMs = [Math]::Max(150, [int]$envCfg['POLL_MS'])
$configJs = "window.VMIX_CFG = { pollMs: $pollMs, snapMs: $snapUiMs };`r`n"
[System.IO.File]::WriteAllText((Join-Path $webRoot 'config.js'), $configJs, (New-Object System.Text.UTF8Encoding($false)))

New-Item -ItemType Directory -Path (Join-Path $repoDir 'logs') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $repoDir 'temp') -Force | Out-Null

$nginxPrefix = ($repoDir -replace '\\', '/').TrimEnd('/') + '/'
$nginxArgs = @('-p', $nginxPrefix, '-c', 'conf/nginx.conf')

& $nginxExe @nginxArgs -t
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

$nginxProcs = Get-CimInstance Win32_Process -Filter "name='nginx.exe'" -ErrorAction SilentlyContinue
if (-not $nginxProcs) {
    Start-Process -FilePath $nginxExe -ArgumentList $nginxArgs -WorkingDirectory $repoDir -WindowStyle Hidden
    Start-Sleep -Milliseconds 300
    Write-Host "Started Nginx (binary: $nginxDir, prefix: $repoDir)."
} else {
    & $nginxExe @nginxArgs -s reload
    Write-Host "Reloaded Nginx with latest .env config (prefix: $repoDir)."
}

Get-VmixSnapProcesses | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
Start-Sleep -Milliseconds 150

$safeRepo = $repoDir.Replace("'", "''")
$safeSelf = $selfBat.Replace("'", "''")
$snapCmd = "`$env:VMIX_REPO='$safeRepo'; `$env:VMIX_SELF='$safeSelf'; `$env:VMIX_ARG='-snaps'; Invoke-Expression (Get-Content -LiteralPath `$env:VMIX_SELF -Raw) # vmix-remote-snaps"
Start-Process -FilePath 'powershell.exe' -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-Command', $snapCmd -WorkingDirectory $repoDir -WindowStyle Hidden
Start-Sleep -Milliseconds 400

Write-Host "Started vMix snapshot watcher (SNAPS_DIR=$snapsDir, SNAP_DELAY_MS=$($envCfg['SNAP_DELAY_MS']))."
Write-Host "vMix Remote ready at http://localhost:$($envCfg['HTTP_PORT'])/"
