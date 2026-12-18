# Description: Cut to Preview when ANY video finishes naturally
param(
    [string]$VmixApi = 'http://127.0.0.1:8088/api/'
)

# Settings
$pollMs           = 100     # polling interval (ms)
$requireActive    = $true   # only cut if the finished video is currently on Program
$allowPausedAtEnd = $true   # fallback: Paused with position at the end counts as ended
$endToleranceMs   = 40      # "at the end" tolerance (ms)
$minDurationMs    = 500     # ignore inputs shorter than this

Add-Type -AssemblyName System.Net.Http
$client = New-Object System.Net.Http.HttpClient
$client.Timeout = [TimeSpan]::FromSeconds(2)

function Write-Log([string]$msg) {
    $ts = (Get-Date).ToString('HH:mm:ss')
    [Console]::Out.WriteLine("[$ts] $msg")
    [Console]::Out.Flush()
}

$lastStates = @{}
Write-Log 'Auto-cut on video end: started'

try {
    while ($true) {
        try {
            $cutNeeded = $false
            $finishedNum = ''
            $finishedTitle = ''

            $xmlText = $client.GetStringAsync($VmixApi).GetAwaiter().GetResult()
            $doc = New-Object System.Xml.XmlDocument
            $doc.LoadXml($xmlText)

            foreach ($inp in $doc.SelectNodes('/vmix/inputs/input')) {
                $key      = if ($inp.Attributes['key'])      { $inp.Attributes['key'].Value }      else { '' }
                $inType   = if ($inp.Attributes['type'])     { $inp.Attributes['type'].Value }     else { '' }
                $curState = if ($inp.Attributes['state'])    { $inp.Attributes['state'].Value }    else { '' }
                $loopVal  = if ($inp.Attributes['loop'])     { $inp.Attributes['loop'].Value }     else { '' }
                $num      = if ($inp.Attributes['number'])   { $inp.Attributes['number'].Value }   else { '' }
                $title    = if ($inp.Attributes['title'])    { $inp.Attributes['title'].Value }    else { '' }
                $posStr   = if ($inp.Attributes['position']) { $inp.Attributes['position'].Value } else { '0' }
                $durStr   = if ($inp.Attributes['duration']) { $inp.Attributes['duration'].Value } else { '0' }

                [long]$pos = 0
                [long]$dur = 0
                [void][long]::TryParse($posStr, [ref]$pos)
                [void][long]::TryParse($durStr, [ref]$dur)

                $prevState = if ($lastStates.ContainsKey($key)) { $lastStates[$key] } else { '' }

                # Only a Running -> finished transition counts (never pause/stop/restart/loop)
                if ($prevState -eq 'Running' -and ($inType -eq 'Video' -or $inType -eq 'VideoList') -and $loopVal -ne 'True' -and $dur -ge $minDurationMs) {
                    $ended = $false
                    if ($curState -eq 'Completed') { $ended = $true }
                    if ($allowPausedAtEnd -and $curState -eq 'Paused' -and $pos -ge ($dur - $endToleranceMs)) { $ended = $true }
                    if ($ended) {
                        Write-Log "Video ended: #$num $title"
                        if (-not $cutNeeded) {
                            $cutNeeded = $true
                            $finishedNum = $num
                            $finishedTitle = $title
                        } else {
                            Write-Log 'Second video ended in same cycle - single cut only'
                        }
                    }
                }

                $lastStates[$key] = $curState
            }

            if ($cutNeeded) {
                # Re-read XML so the LATEST Preview/Active are used
                $xmlText2 = $client.GetStringAsync($VmixApi).GetAwaiter().GetResult()
                $doc2 = New-Object System.Xml.XmlDocument
                $doc2.LoadXml($xmlText2)

                $nActive  = $doc2.SelectSingleNode('/vmix/active')
                $nPreview = $doc2.SelectSingleNode('/vmix/preview')
                $activeNum  = if ($nActive)  { $nActive.InnerText.Trim() }  else { '' }
                $previewNum = if ($nPreview) { $nPreview.InnerText.Trim() } else { '' }

                if ($requireActive -and $activeNum -ne $finishedNum) {
                    Write-Log "Skipped: #$finishedNum $finishedTitle is not on Program"
                } elseif ([string]::IsNullOrEmpty($previewNum) -or $previewNum -eq $finishedNum -or $previewNum -eq $activeNum) {
                    Write-Log 'Skipped: no valid Preview target'
                } else {
                    $res = $client.GetAsync("${VmixApi}?Function=Cut").GetAwaiter().GetResult()
                    $res.EnsureSuccessStatusCode() | Out-Null
                    Write-Log "CUT to Preview input #$previewNum"
                    Start-Sleep -Milliseconds 300
                }
            }
        } catch {
            Write-Log "Auto-cut error: $($_.Exception.Message)"
            Start-Sleep -Milliseconds 1000
        }
        Start-Sleep -Milliseconds $pollMs
    }
} finally {
    $client.Dispose()
}
