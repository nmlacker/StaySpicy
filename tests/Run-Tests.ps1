# Runs every test group in parallel, each in its own temporary profile. Takes under a minute.
#   -SkipDesktop  leaves out the groups that need a normal, non-administrator desktop session
#                 (11, 15, 21, 28: a Spotify window, 14, 18: scheduled tasks). CI uses this.
param([switch]$SkipDesktop)
$ErrorActionPreference = 'Stop'
$script = Join-Path (Split-Path -Parent $PSScriptRoot) 'StaySpicy.ps1'
$suite = Join-Path $PSScriptRoot 'Suite.ps1'
$logs = Join-Path ([IO.Path]::GetTempPath()) ('stayspicy-logs-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory $logs | Out-Null

# Groups that build on each other stay together (2 and 3 need 1, 14 needs 13).
$groups = @('1,2,3', '4,5', '6,7', '8', '9,10,12', '16', '17', '19', '22', '26', '27')
if ($SkipDesktop) { $groups += '13' } else { $groups += '11', '13,14', '15', '18', '21', '28' }

$jobs = foreach ($g in $groups) {
    $log = Join-Path $logs ($g -replace ',', '-')
    $p = Start-Process powershell.exe -PassThru -WindowStyle Hidden -RedirectStandardOutput "$log.out" -RedirectStandardError "$log.err" `
        -ArgumentList "-NoProfile -ExecutionPolicy Bypass -Command `"& '$suite' -Script '$script' -Group $g; exit `$LASTEXITCODE`""
    $null = $p.Handle   # keeps ExitCode readable after the process ends
    [pscustomobject]@{ Group = $g; Process = $p; Log = $log }
}

$failed = 0
foreach ($j in $jobs) {
    if (-not $j.Process.WaitForExit(240000)) { "TIMEOUT in group $($j.Group)"; $j.Process.Kill(); $failed++ }
    elseif ($j.Process.ExitCode -ne 0) { "FAILED: group $($j.Group)"; $failed++ }
    Get-Content "$($j.Log).out", "$($j.Log).err" | Where-Object { $_.Trim() }
}
Remove-Item -LiteralPath $logs -Recurse -Force -ErrorAction SilentlyContinue
"`n$($groups.Count - $failed) of $($groups.Count) groups passed."
exit $failed
