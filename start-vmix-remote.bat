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
        INPUT_SNAP_W   = '320'
        INPUT_SNAP_Q   = '72'
        INPUT_SNAP_LIVE_MS   = '2000'
        INPUT_SNAP_STATIC_MS = '10000'
        POLL_MS        = '500'
        SCRIPTS_DIR    = './scripts'
        SCRIPT_API_PORT = '8089'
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
        Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -match "(?i)(vmix-remote-snaps|VMIX_ARG='-snaps')" })
}

function Get-VmixScriptDaemonProcesses {
    return @(Get-CimInstance Win32_Process -Filter "name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -match "(?i)(vmix-remote-scripts-api|VMIX_ARG='-scripts')" })
}

function Get-VmixRunningScriptProcesses {
    param([string]$ScriptName = '')
    $pattern = if ($ScriptName) { '(?i)#\s*vmix-remote-script:' + [regex]::Escape($ScriptName) + '(\s|$)' } else { '(?i)#\s*vmix-remote-script:' }
    return @(Get-CimInstance Win32_Process -Filter "name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -match $pattern })
}

function Convert-StringArrayToJson {
    param([string[]]$Items)
    if (-not $Items -or $Items.Count -eq 0) { return '[]' }
    $encoded = foreach ($item in $Items) { ConvertTo-Json -InputObject ([string]$item) -Compress }
    return '[' + ($encoded -join ',') + ']'
}

function Get-LocalScriptFiles {
    param([string]$ScriptsDir)
    if (-not (Test-Path -LiteralPath $ScriptsDir)) { return @() }
    return @(Get-ChildItem -LiteralPath $ScriptsDir -Filter '*.ps1' -File -ErrorAction SilentlyContinue |
        Where-Object { $_.BaseName -notlike '_*' -and $_.BaseName -match '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$' } |
        Sort-Object BaseName)
}

function Get-ScriptDescription {
    param([string]$FilePath)
    try {
        $lines = Get-Content -LiteralPath $FilePath -TotalCount 5 -Encoding UTF8 -ErrorAction SilentlyContinue
        foreach ($line in $lines) {
            if ($line -match '^\s*#\s*Description\s*:\s*(.+)$') {
                return $Matches[1].Trim()
            }
        }
    } catch { }
    return ''
}

function Read-SharedTailLines {
    param(
        [string]$FilePath,
        [int]$MaxLines = 80
    )
    if (-not (Test-Path -LiteralPath $FilePath -PathType Leaf)) { return @() }
    $fs = $null
    $sr = $null
    try {
        $fs = New-Object System.IO.FileStream($FilePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        if ($fs.Length -gt 65536) { [void]$fs.Seek(-65536, [System.IO.SeekOrigin]::End) }
        $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8, $true)
        $text = $sr.ReadToEnd()
        if ([string]::IsNullOrEmpty($text)) { return @() }
        $all = @($text -split "`r?`n" | Where-Object { $_ -ne '' })
        if ($all.Count -gt $MaxLines) {
            return @($all[($all.Count - $MaxLines)..($all.Count - 1)])
        }
        return $all
    } catch {
        return @()
    } finally {
        if ($sr) { $sr.Dispose() }
        if ($fs) { $fs.Dispose() }
    }
}

# ================= MODE: -scripts (local script controller API) =================
if ($mode -eq '-scripts') {
    $ErrorActionPreference = 'SilentlyContinue'
    $envCfg = Get-VmixEnv
    $scriptsDir = Resolve-VmixPath $envCfg['SCRIPTS_DIR']
    $logsDir = Join-Path $repoDir 'logs'
    $scriptApiPort = [int]$envCfg['SCRIPT_API_PORT']
    if ($scriptApiPort -lt 1024 -or $scriptApiPort -gt 65535) { $scriptApiPort = 8089 }
    $apiBase = "http://$($envCfg['VMIX_HOST']):$($envCfg['VMIX_PORT'])/api/"

    New-Item -ItemType Directory -Path $scriptsDir -Force | Out-Null
    New-Item -ItemType Directory -Path $logsDir -Force | Out-Null

    $managed = @{}
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)

    function Test-ScriptRunning([string]$Name) {
        if ($managed.ContainsKey($Name)) {
            $entry = $managed[$Name]
            if ($entry.Process -and -not $entry.Process.HasExited) { return $true }
        }
        return $false
    }

    function Start-ManagedScript([string]$Name) {
        if ($Name -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$') { return $false }
        $filePath = Join-Path $scriptsDir ($Name + '.ps1')
        if (-not (Test-Path -LiteralPath $filePath -PathType Leaf)) { return $false }
        if (Test-ScriptRunning $Name) { return $true }

        $outLog = Join-Path $logsDir ("script-$Name.log")
        $errLog = Join-Path $logsDir ("script-$Name.err.log")
        [System.IO.File]::WriteAllText($outLog, '', $utf8NoBom)
        [System.IO.File]::WriteAllText($errLog, '', $utf8NoBom)

        $safeFile = $filePath.Replace("'", "''")
        $safeApi = $apiBase.Replace("'", "''")
        $cmd = "& '$safeFile' -VmixApi '$safeApi' 2>&1 | ForEach-Object { [Console]::Out.WriteLine(`$_); [Console]::Out.Flush() } # vmix-remote-script:$Name"
        $proc = Start-Process -FilePath 'powershell.exe' `
            -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-Command', $cmd) `
            -WorkingDirectory $scriptsDir `
            -WindowStyle Hidden `
            -RedirectStandardOutput $outLog `
            -RedirectStandardError $errLog `
            -PassThru

        $managed[$Name] = @{
            Process   = $proc
            StartedAt = [DateTime]::UtcNow.ToString('o')
        }
        return $true
    }

    function Stop-ManagedScript([string]$Name) {
        if ($Name -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$') { return $false }
        if ($managed.ContainsKey($Name)) {
            $entry = $managed[$Name]
            if ($entry.Process -and -not $entry.Process.HasExited) {
                Stop-Process -Id $entry.Process.Id -Force -ErrorAction SilentlyContinue
            }
            $managed.Remove($Name)
        }
        Get-VmixRunningScriptProcesses -ScriptName $Name | ForEach-Object {
            Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
        }
        return $true
    }

    function Get-ScriptLogs([string]$Name) {
        $outLog = Join-Path $logsDir ("script-$Name.log")
        $errLog = Join-Path $logsDir ("script-$Name.err.log")
        $lines = New-Object System.Collections.Generic.List[string]
        foreach ($l in (Read-SharedTailLines -FilePath $outLog -MaxLines 80)) { $lines.Add($l) }
        foreach ($l in (Read-SharedTailLines -FilePath $errLog -MaxLines 20)) { $lines.Add("[ERR] $l") }
        return ,([string[]]$lines.ToArray())
    }

    function Get-ScriptsListJson {
        $files = Get-LocalScriptFiles -ScriptsDir $scriptsDir
        $parts = New-Object System.Collections.Generic.List[string]
        foreach ($f in $files) {
            $name = $f.BaseName
            $running = Test-ScriptRunning $name
            $startedAt = if ($running -and $managed.ContainsKey($name)) { [string]$managed[$name].StartedAt } else { '' }
            $desc = Get-ScriptDescription -FilePath $f.FullName
            $obj = [ordered]@{
                name        = $name
                description = $desc
                running     = $running
                startedAt   = $startedAt
            }
            $parts.Add((ConvertTo-Json -InputObject $obj -Compress))
        }
        return '[' + ($parts -join ',') + ']'
    }

    function Send-HttpJson($stream, [int]$statusCode, [string]$statusText, [string]$jsonBody) {
        $bodyBytes = $utf8NoBom.GetBytes($jsonBody)
        $hdr = "HTTP/1.1 $statusCode $statusText`r`nContent-Type: application/json; charset=utf-8`r`nCache-Control: no-store`r`nContent-Length: $($bodyBytes.Length)`r`nConnection: close`r`n`r`n"
        $hdrBytes = [System.Text.Encoding]::ASCII.GetBytes($hdr)
        $stream.Write($hdrBytes, 0, $hdrBytes.Length)
        $stream.Write($bodyBytes, 0, $bodyBytes.Length)
        $stream.Flush()
    }

    function Parse-QueryString([string]$qs) {
        $map = @{}
        if (-not $qs) { return $map }
        foreach ($pair in ($qs -split '&')) {
            if (-not $pair) { continue }
            $idx = $pair.IndexOf('=')
            if ($idx -lt 0) {
                $map[[uri]::UnescapeDataString($pair.Replace('+', ' '))] = ''
            } else {
                $k = [uri]::UnescapeDataString($pair.Substring(0, $idx).Replace('+', ' '))
                $v = [uri]::UnescapeDataString($pair.Substring($idx + 1).Replace('+', ' '))
                $map[$k] = $v
            }
        }
        return $map
    }

    $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $scriptApiPort)
    $listener.Start()

    try {
        while ($true) {
            if (-not $listener.Pending()) {
                Start-Sleep -Milliseconds 25
                continue
            }
            $tcp = $null
            try {
                $tcp = $listener.AcceptTcpClient()
                $tcp.ReceiveTimeout = 2000
                $tcp.SendTimeout = 2000
                $stream = $tcp.GetStream()
                $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::ASCII, $false, 1024, $true)
                $reqLine = $reader.ReadLine()
                if (-not $reqLine) { continue }
                while ($true) {
                    $hLine = $reader.ReadLine()
                    if ([string]::IsNullOrEmpty($hLine)) { break }
                }
                $parts = $reqLine.Split(' ')
                $rawTarget = if ($parts.Length -ge 2) { $parts[1] } else { '/' }
                $qIdx = $rawTarget.IndexOf('?')
                $path = if ($qIdx -ge 0) { $rawTarget.Substring(0, $qIdx) } else { $rawTarget }
                $qs = if ($qIdx -ge 0) { $rawTarget.Substring($qIdx + 1) } else { '' }
                $query = Parse-QueryString $qs
                $path = $path.TrimEnd('/').ToLowerInvariant()
                if (-not $path) { $path = '/list' }

                switch ($path) {
                    '/list' {
                        Send-HttpJson $stream 200 'OK' ('{"ok":true,"scripts":' + (Get-ScriptsListJson) + '}')
                    }
                    '/start' {
                        $name = ($query['name'] | Out-String).Trim()
                        if (Start-ManagedScript $name) {
                            Start-Sleep -Milliseconds 80
                            Send-HttpJson $stream 200 'OK' ('{"ok":true,"scripts":' + (Get-ScriptsListJson) + '}')
                        } else {
                            Send-HttpJson $stream 404 'Not Found' '{"ok":false,"error":"Script not found"}'
                        }
                    }
                    '/stop' {
                        $name = ($query['name'] | Out-String).Trim()
                        if ($name -and (Stop-ManagedScript $name)) {
                            Send-HttpJson $stream 200 'OK' ('{"ok":true,"scripts":' + (Get-ScriptsListJson) + '}')
                        } else {
                            Send-HttpJson $stream 400 'Bad Request' '{"ok":false,"error":"Invalid script name"}'
                        }
                    }
                    '/start-all' {
                        foreach ($f in (Get-LocalScriptFiles -ScriptsDir $scriptsDir)) {
                            [void](Start-ManagedScript $f.BaseName)
                        }
                        Start-Sleep -Milliseconds 100
                        Send-HttpJson $stream 200 'OK' ('{"ok":true,"scripts":' + (Get-ScriptsListJson) + '}')
                    }
                    '/stop-all' {
                        foreach ($k in @($managed.Keys)) { [void](Stop-ManagedScript $k) }
                        Get-VmixRunningScriptProcesses | ForEach-Object {
                            Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
                        }
                        Send-HttpJson $stream 200 'OK' ('{"ok":true,"scripts":' + (Get-ScriptsListJson) + '}')
                    }
                    '/logs' {
                        $name = ($query['name'] | Out-String).Trim()
                        if ($name -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$') {
                            Send-HttpJson $stream 400 'Bad Request' '{"ok":false,"error":"Invalid script name"}'
                        } else {
                            $lines = Get-ScriptLogs -Name $name
                            $running = Test-ScriptRunning $name
                            $json = '{"ok":true,"name":' + (ConvertTo-Json -InputObject $name -Compress) + ',"running":' + ($running.ToString().ToLowerInvariant()) + ',"lines":' + (Convert-StringArrayToJson -Items $lines) + '}'
                            Send-HttpJson $stream 200 'OK' $json
                        }
                    }
                    default {
                        Send-HttpJson $stream 404 'Not Found' '{"ok":false,"error":"Not found"}'
                    }
                }
            } catch {
                try { if ($stream) { Send-HttpJson $stream 500 'Internal Server Error' '{"ok":false,"error":"Internal error"}' } } catch { }
            } finally {
                if ($tcp) { $tcp.Close() }
            }
        }
    } finally {
        try { $listener.Stop() } catch { }
        foreach ($k in @($managed.Keys)) {
            $p = $managed[$k].Process
            if ($p -and -not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
        }
        Get-VmixRunningScriptProcesses | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    }
    exit 0
}

# ================= MODE: -snaps (background snapshot daemon) =================
if ($mode -eq '-snaps') {
    $ErrorActionPreference = 'SilentlyContinue'
    $envCfg = Get-VmixEnv
    $snapDelayMs = [Math]::Max(20, [int]$envCfg['SNAP_DELAY_MS'])
    $thumbW = [Math]::Max(120, [Math]::Min(1280, [int]$envCfg['INPUT_SNAP_W']))
    $thumbQ = [Math]::Max(30, [Math]::Min(95, [int]$envCfg['INPUT_SNAP_Q']))
    $liveIntervalMs = [Math]::Max(500, [int]$envCfg['INPUT_SNAP_LIVE_MS'])
    $staticIntervalMs = [Math]::Max(2000, [int]$envCfg['INPUT_SNAP_STATIC_MS'])
    $apiBase = if ($env:VMIX_API_URL) { $env:VMIX_API_URL } else { "http://$($envCfg['VMIX_HOST']):$($envCfg['VMIX_PORT'])/api/" }

    $outDir = Resolve-VmixPath $envCfg['SNAPS_DIR']
    $tmpDir = Join-Path $outDir 'tmp'
    $inputsDir = Join-Path $outDir 'inputs'
    $progTmp = Join-Path $tmpDir 'program.jpg'
    $prevTmp = Join-Path $tmpDir 'preview.jpg'
    $inRawTmp = Join-Path $tmpDir 'input_raw.jpg'
    $inThumbTmp = Join-Path $tmpDir 'input_thumb.jpg'
    $manifestTmp = Join-Path $tmpDir 'manifest.json'
    $progDst = Join-Path $outDir 'program.jpg'
    $prevDst = Join-Path $outDir 'preview.jpg'
    $manifestDst = Join-Path $inputsDir 'manifest.json'

    Add-Type -AssemblyName System.Net.Http
    Add-Type -AssemblyName System.Drawing
    $client = New-Object System.Net.Http.HttpClient
    $client.Timeout = [TimeSpan]::FromSeconds(2)
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)

    $jpegCodec = [System.Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() |
        Where-Object { $_.MimeType -eq 'image/jpeg' } | Select-Object -First 1
    $jpegParams = New-Object System.Drawing.Imaging.EncoderParameters(1)
    $jpegParams.Param[0] = New-Object System.Drawing.Imaging.EncoderParameter([System.Drawing.Imaging.Encoder]::Quality, [long]$thumbQ)

    $inputMeta = @{}
    $manifest = @{}
    $lastExtraSnap = [DateTime]::MinValue

    function Ensure-SnapDirs {
        if (-not (Test-Path $tmpDir)) { New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null }
        if (-not (Test-Path $inputsDir)) { New-Item -ItemType Directory -Path $inputsDir -Force | Out-Null }
    }
    function Remove-SnapDir { if (Test-Path $outDir) { Remove-Item -Path $outDir -Recurse -Force -ErrorAction SilentlyContinue } }
    function Publish-Snap($src, $dst) {
        if (-not (Test-Path $src)) { return $false }
        for ($attempt = 0; $attempt -lt 2; $attempt++) {
            try {
                if (Test-Path $dst) { [System.IO.File]::Replace($src, $dst, [NullString]::Value) }
                else { Move-Item -Path $src -Destination $dst -Force }
                return $true
            } catch {
                Start-Sleep -Milliseconds 15
            }
        }
        return $false
    }
    function Save-ResizedThumb($srcPath, $dstPath) {
        if (-not (Test-Path -LiteralPath $srcPath)) { return $false }
        $ms = $null; $img = $null; $bmp = $null; $g = $null
        try {
            $bytes = [System.IO.File]::ReadAllBytes($srcPath)
            if (-not $bytes -or $bytes.Length -lt 64) { return $false }
            $ms = New-Object System.IO.MemoryStream(,$bytes)
            $img = [System.Drawing.Image]::FromStream($ms)
            if ($img.Width -le 0 -or $img.Height -le 0) { return $false }
            $tw = [Math]::Min($thumbW, $img.Width)
            $th = [Math]::Max(1, [int][Math]::Round($tw * ($img.Height / [double]$img.Width)))
            $bmp = New-Object System.Drawing.Bitmap($tw, $th)
            $g = [System.Drawing.Graphics]::FromImage($bmp)
            $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBilinear
            $g.CompositingQuality = [System.Drawing.Drawing2D.CompositingQuality]::HighSpeed
            $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::HighSpeed
            $g.DrawImage($img, 0, 0, $tw, $th)
            if ($jpegCodec) { $bmp.Save($inThumbTmp, $jpegCodec, $jpegParams) }
            else { $bmp.Save($inThumbTmp, [System.Drawing.Imaging.ImageFormat]::Jpeg) }
            return (Publish-Snap $inThumbTmp $dstPath)
        } catch {
            return $false
        } finally {
            if ($g) { $g.Dispose() }
            if ($bmp) { $bmp.Dispose() }
            if ($img) { $img.Dispose() }
            if ($ms) { $ms.Dispose() }
        }
    }
    function Publish-Manifest {
        $entries = New-Object System.Collections.Generic.List[string]
        foreach ($k in $manifest.Keys) {
            $entries.Add((ConvertTo-Json -InputObject ([string]$k) -Compress) + ':' + [long]$manifest[$k])
        }
        $json = '{' + ($entries -join ',') + '}'
        [System.IO.File]::WriteAllText($manifestTmp, $json, $utf8NoBom)
        [void](Publish-Snap $manifestTmp $manifestDst)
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
                $ac = ($xml.vmix.active | Out-String).Trim()
                $pv = ($xml.vmix.preview | Out-String).Trim()

                $r1 = $client.GetAsync("${apiBase}?Function=Snapshot&Value=$([uri]::EscapeDataString($progTmp))").GetAwaiter().GetResult()
                $r1.EnsureSuccessStatusCode() | Out-Null
                Start-Sleep -Milliseconds $snapDelayMs
                [void](Publish-Snap $progTmp $progDst)

                if ($pv) {
                    $r2 = $client.GetAsync("${apiBase}?Function=SnapshotInput&Input=$pv&Value=$([uri]::EscapeDataString($prevTmp))").GetAwaiter().GetResult()
                    $r2.EnsureSuccessStatusCode() | Out-Null
                    Start-Sleep -Milliseconds $snapDelayMs
                    [void](Publish-Snap $prevTmp $prevDst)
                } else {
                    Start-Sleep -Milliseconds $snapDelayMs
                }

                # Per-input resized thumbnails (smart priority + round-robin)
                $now = [DateTime]::UtcNow
                $currentKeys = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
                $best = $null
                $bestScore = -1.0
                $manifestDirty = $false

                foreach ($inp in $xml.SelectNodes('/vmix/inputs/input')) {
                    $rawKey = if ($inp.Attributes['key']) { $inp.Attributes['key'].Value.Trim() } else { '' }
                    if (-not $rawKey -or $rawKey -notmatch '^[A-Za-z0-9-]+$') { continue }
                    $inType = if ($inp.Attributes['type']) { $inp.Attributes['type'].Value.Trim().ToLowerInvariant() } else { '' }
                    if ($inType -eq 'audio' -or $inType -eq 'audiofile') { continue }

                    [void]$currentKeys.Add($rawKey)
                    $num = if ($inp.Attributes['number']) { $inp.Attributes['number'].Value.Trim() } else { '' }
                    $state = if ($inp.Attributes['state']) { $inp.Attributes['state'].Value.Trim() } else { '' }
                    $selIdx = if ($inp.Attributes['selectedIndex']) { $inp.Attributes['selectedIndex'].Value.Trim() } else { '' }
                    $pos = if ($inp.Attributes['position']) { $inp.Attributes['position'].Value.Trim() } else { '' }
                    $title = if ($inp.Attributes['title']) { $inp.Attributes['title'].Value.Trim() } else { '' }

                    $isDynamic = ($inType -in @('capture', 'ndi', 'srt', 'desktopcapture', 'browser', 'virtualset', 'replay', 'mix', 'stream', 'zoom', 'call')) -or
                                 (($inType -eq 'video' -or $inType -eq 'videolist') -and $state -eq 'Running')
                    $sig = if ($isDynamic) { "$state|$selIdx|$title" } else { "$state|$selIdx|$pos|$title" }
                    $intervalMs = if ($isDynamic) { $liveIntervalMs } else { $staticIntervalMs }

                    $meta = $inputMeta[$rawKey]
                    $thumbPath = Join-Path $inputsDir ($rawKey + '.jpg')
                    $exists = Test-Path -LiteralPath $thumbPath

                    $score = -1.0
                    if (-not $meta -or (-not $exists -and -not $meta.Failed)) {
                        $score = 1000000.0
                    } elseif ($meta.Failed) {
                        $ageMs = ($now - $meta.LastSnap).TotalMilliseconds
                        if ($ageMs -ge $staticIntervalMs) { $score = 1.0 }
                    } elseif ($meta.Sig -ne $sig) {
                        $score = 500000.0
                    } else {
                        $ageMs = ($now - $meta.LastSnap).TotalMilliseconds
                        if ($ageMs -ge $intervalMs) {
                            $score = $ageMs - $intervalMs + 1.0
                        }
                    }

                    if ($score -gt $bestScore) {
                        $bestScore = $score
                        $best = @{ Key = $rawKey; Num = $num; Sig = $sig; Dst = $thumbPath; IsInitial = ($score -ge 500000.0) }
                    }
                }

                # Clean up removed inputs
                foreach ($k in @($manifest.Keys)) {
                    if (-not $currentKeys.Contains($k)) {
                        $oldPath = Join-Path $inputsDir ($k + '.jpg')
                        if (Test-Path -LiteralPath $oldPath) { Remove-Item -LiteralPath $oldPath -Force -ErrorAction SilentlyContinue }
                        $manifest.Remove($k)
                        $inputMeta.Remove($k)
                        $manifestDirty = $true
                    }
                }

                if ($best) {
                    $reusedSrc = $null
                    if ($best.Num -eq $ac -and (Test-Path -LiteralPath $progDst)) { $reusedSrc = $progDst }
                    elseif ($best.Num -eq $pv -and (Test-Path -LiteralPath $prevDst)) { $reusedSrc = $prevDst }

                    $updated = $false
                    $attempted = $false
                    if ($reusedSrc) {
                        $attempted = $true
                        $updated = Save-ResizedThumb $reusedSrc $best.Dst
                    } elseif ($best.IsInitial -or ($now - $lastExtraSnap).TotalMilliseconds -ge 350) {
                        $attempted = $true
                        $r3 = $client.GetAsync("${apiBase}?Function=SnapshotInput&Input=$([uri]::EscapeDataString($best.Key))&Value=$([uri]::EscapeDataString($inRawTmp))").GetAwaiter().GetResult()
                        if ($r3.IsSuccessStatusCode) {
                            Start-Sleep -Milliseconds $snapDelayMs
                            $updated = Save-ResizedThumb $inRawTmp $best.Dst
                            if (Test-Path -LiteralPath $inRawTmp) { Remove-Item -LiteralPath $inRawTmp -Force -ErrorAction SilentlyContinue }
                            $lastExtraSnap = [DateTime]::UtcNow
                        }
                    }

                    if ($updated) {
                        $epochMs = [long][DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
                        $manifest[$best.Key] = $epochMs
                        $inputMeta[$best.Key] = @{ LastSnap = [DateTime]::UtcNow; Sig = $best.Sig; Failed = $false }
                        $manifestDirty = $true
                    } elseif ($attempted) {
                        $inputMeta[$best.Key] = @{ LastSnap = [DateTime]::UtcNow; Sig = $best.Sig; Failed = $true }
                    }
                }

                if ($manifestDirty -or -not (Test-Path -LiteralPath $manifestDst)) {
                    Publish-Manifest
                }
            } catch {
                $manifest.Clear()
                $inputMeta.Clear()
                Remove-SnapDir
                Start-Sleep -Milliseconds 1000
            }
        }
    } finally {
        $jpegParams.Dispose()
        $client.Dispose()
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
    Get-VmixScriptDaemonProcesses | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
    Get-VmixRunningScriptProcesses | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }

    if ($nginxDir -and (Get-Process -Name 'nginx')) {
        $nginxExe = Join-Path $nginxDir 'nginx.exe'
        $nginxPrefix = ($repoDir -replace '\\', '/').TrimEnd('/') + '/'
        & $nginxExe -p $nginxPrefix -c conf/nginx.conf -s quit *> $null
        Start-Sleep -Milliseconds 300
    }
    Get-Process -Name 'nginx' | Stop-Process -Force

    if (Test-Path $snapsDir) { Remove-Item -Path $snapsDir -Recurse -Force }
    Write-Host 'Stopped Nginx, snapshot watcher, and local scripts.'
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
$scriptsDir = Resolve-VmixPath $envCfg['SCRIPTS_DIR']
New-Item -ItemType Directory -Path $scriptsDir -Force | Out-Null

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
$confText = $confText.Replace('{{SCRIPT_API_PORT}}', $envCfg['SCRIPT_API_PORT'])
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
Get-VmixScriptDaemonProcesses | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
Get-VmixRunningScriptProcesses | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
Start-Sleep -Milliseconds 150

$safeRepo = $repoDir.Replace("'", "''")
$safeSelf = $selfBat.Replace("'", "''")
$snapCmd = "`$env:VMIX_REPO='$safeRepo'; `$env:VMIX_SELF='$safeSelf'; `$env:VMIX_ARG='-snaps'; Invoke-Expression (Get-Content -LiteralPath `$env:VMIX_SELF -Raw) # vmix-remote-snaps"
Start-Process -FilePath 'powershell.exe' -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-Command', $snapCmd -WorkingDirectory $repoDir -WindowStyle Hidden

$scriptsCmd = "`$env:VMIX_REPO='$safeRepo'; `$env:VMIX_SELF='$safeSelf'; `$env:VMIX_ARG='-scripts'; Invoke-Expression (Get-Content -LiteralPath `$env:VMIX_SELF -Raw) # vmix-remote-scripts-api"
Start-Process -FilePath 'powershell.exe' -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-Command', $scriptsCmd -WorkingDirectory $repoDir -WindowStyle Hidden
Start-Sleep -Milliseconds 400

$localScripts = @(Get-LocalScriptFiles -ScriptsDir $scriptsDir | ForEach-Object { $_.BaseName })
Write-Host "Started vMix snapshot watcher (SNAPS_DIR=$snapsDir, SNAP_DELAY_MS=$($envCfg['SNAP_DELAY_MS']))."
Write-Host "Started local script controller (127.0.0.1:$($envCfg['SCRIPT_API_PORT']), SCRIPTS_DIR=$scriptsDir, scripts=$($localScripts.Count))."
if ($localScripts.Count -gt 0) {
    Write-Host "Available local scripts: $($localScripts -join ', ')"
}
Write-Host "vMix Remote ready at http://localhost:$($envCfg['HTTP_PORT'])/"
