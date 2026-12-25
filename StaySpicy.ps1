<#
.SYNOPSIS
  Keeps Spicetify up to date and re-applies it whenever Spotify updates itself.

.DESCRIPTION
  With no switches it does one check and exits; the scheduled task runs it that way.

  -Install    Copy to %LOCALAPPDATA%\StaySpicy and schedule it (no admin needed).
  -Uninstall  Remove the scheduled task and the installed files. Spicetify is left alone.
  -Status     Show what the updater currently sees, plus recent log lines.
  -Now        Check immediately, ignoring the check interval and any retry delay.
  -Preview    Show what a check would do right now, without changing anything.
#>
[CmdletBinding()]
param(
    [switch]$Install,
    [switch]$Uninstall,
    [switch]$Status,
    [switch]$Now,
    [switch]$Preview
)

Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$Version        = '0.9.0'
$AppName        = 'StaySpicy'      # install folder and lock name
$TaskName       = 'StaySpicy'
$DataDir        = Join-Path $env:LOCALAPPDATA $AppName
$StatePath      = Join-Path $DataDir 'state.json'
$LogPath        = Join-Path $DataDir 'updater.log'
$SettingsPath   = Join-Path $DataDir 'settings.json'
$ReleaseApi     = 'https://api.github.com/repos/spicetify/cli/releases/latest'
$PrefsGraceMin  = 30
$SourceScript   = $PSCommandPath
$ToastKey       = "HKCU:\Software\Classes\AppUserModelId\$AppName"

#region Logging, settings, state

function Write-Log([string]$Message, [string]$Level = 'INFO') {
    if ($Preview) { Write-Host $Message; return }
    if (-not (Test-Path -LiteralPath $DataDir)) { New-Item -ItemType Directory -Path $DataDir -Force | Out-Null }
    if ((Test-Path -LiteralPath $LogPath) -and (Get-Item -LiteralPath $LogPath).Length -gt 1MB) {
        Move-Item -LiteralPath $LogPath -Destination "$LogPath.old" -Force
    }
    $line = '{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}' -f (Get-Date), $Level, $Message
    [IO.File]::AppendAllText($LogPath, "$line`r`n", (New-Object Text.UTF8Encoding $false))
    Write-Host $line
}

# For conditions that persist across runs: logged once, not every five minutes.
function Write-Note($State, [string]$Message, [string]$Level = 'INFO') {
    if ($State.LastNote -ne $Message) { Write-Log $Message $Level } else { Write-Host $Message }
    $State.LastNote = $Message
}

function Get-Settings {
    $settings = [ordered]@{
        WhenSpotifyIsRunning = 'RestartIfIdle'
        WhenSpotifyIsTooNew  = 'TryAnyway'
        UpdateSpicetify      = $true
        UpdateCheckHours     = 6
        CheckEveryMinutes    = 5
        Notifications        = $true
    }
    if (Test-Path -LiteralPath $SettingsPath) {
        try {
            $json = Get-Content -LiteralPath $SettingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($p in $json.PSObject.Properties) { if ($settings.Contains($p.Name)) { $settings[$p.Name] = $p.Value } }
        } catch { Write-Log "settings.json is not valid JSON; using defaults. $_" 'WARN' }
    }
    if ('RestartIfIdle', 'WaitUntilClosed', 'AlwaysRestart' -notcontains $settings.WhenSpotifyIsRunning) {
        Write-Log "Unknown WhenSpotifyIsRunning value '$($settings.WhenSpotifyIsRunning)'; using WaitUntilClosed." 'WARN'
        $settings.WhenSpotifyIsRunning = 'WaitUntilClosed'
    }
    if ('TryAnyway', 'WaitForSupport' -notcontains $settings.WhenSpotifyIsTooNew) {
        Write-Log "Unknown WhenSpotifyIsTooNew value '$($settings.WhenSpotifyIsTooNew)'; using TryAnyway." 'WARN'
        $settings.WhenSpotifyIsTooNew = 'TryAnyway'
    }
    $settings
}

function Get-State {
    $state = @{
        AppliedFingerprint = ''   # Spotify build we last saw patched
        NextCheckTicks     = [long]0
        LatestVersion      = ''; LatestUrl = ''; LatestSha256 = ''
        LatestMaxSpotify   = ''   # newest Spotify that release says it supports
        WarnedFor          = ''
        PrefsWaitKey       = ''; PrefsWaitTicks = [long]0
        LastNote           = ''
        Failures           = @()  # { Key, Count, RetryTicks }
    }
    if (Test-Path -LiteralPath $StatePath) {
        try {
            $json = Get-Content -LiteralPath $StatePath -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($p in $json.PSObject.Properties) { if ($state.ContainsKey($p.Name)) { $state[$p.Name] = $p.Value } }
        } catch { Write-Log "state.json was unreadable and has been reset. $_" 'WARN' }
    }
    $state.Failures = @($state.Failures | Where-Object { $_ })
    $state
}

function Save-State($State) {
    if (-not (Test-Path -LiteralPath $DataDir)) { New-Item -ItemType Directory -Path $DataDir -Force | Out-Null }
    [IO.File]::WriteAllText("$StatePath.tmp", ($State | ConvertTo-Json -Depth 4), (New-Object Text.UTF8Encoding $false))
    Move-Item -LiteralPath "$StatePath.tmp" -Destination $StatePath -Force
}

# Failed work is retried after 1h, 2h, 4h ... 24h, so a Spotify build that Spicetify
# can't handle yet never turns into a restart loop.
function Test-BackingOff($State, [string]$Key) {
    $f = $State.Failures | Where-Object { $_.Key -eq $Key } | Select-Object -First 1
    [bool]($f -and (Get-Date).Ticks -lt [long]$f.RetryTicks)
}

function Add-Failure($State, [string]$Key, [string]$Notice) {
    $f = $State.Failures | Where-Object { $_.Key -eq $Key } | Select-Object -First 1
    $count = 1
    if ($f) { $count = [int]$f.Count + 1 }
    $hours = [Math]::Min(24, [Math]::Pow(2, $count - 1))
    $entry = [pscustomobject]@{ Key = $Key; Count = $count; RetryTicks = (Get-Date).AddHours($hours).Ticks }
    $State.Failures = @(@($State.Failures | Where-Object { $_.Key -ne $Key }) + $entry | Select-Object -Last 10)
    Write-Log "Will retry in $hours hour(s)." 'WARN'
    if ($count -eq 1) { Show-Notification 'Spicetify needs a moment' "$Notice StaySpicy will keep retrying." }
}

function Clear-Failure($State, [string]$Key) {
    $State.Failures = @($State.Failures | Where-Object { $_.Key -ne $Key })
}

# A notification is a courtesy: if Windows can't show it, the update still counts.
function Show-Notification([string]$Title, [string]$Text) {
    if ($Preview -or -not (Get-Settings).Notifications) { return }
    try {
        $null = [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
        $null = [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime]
        $xml = New-Object Windows.Data.Xml.Dom.XmlDocument
        $xml.LoadXml(('<toast><visual><binding template="ToastGeneric"><text>{0}</text><text>{1}</text></binding></visual><audio silent="true"/></toast>' -f
            [Security.SecurityElement]::Escape($Title), [Security.SecurityElement]::Escape($Text)))
        $toast = New-Object Windows.UI.Notifications.ToastNotification $xml
        [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($AppName).Show($toast)
    } catch { Write-Log "Could not show a notification: $($_.Exception.Message)" 'WARN' }
}

#endregion

#region Reading Spicetify and Spotify

function Find-Spicetify {
    $default = Join-Path $env:LOCALAPPDATA 'spicetify\spicetify.exe'
    if (Test-Path -LiteralPath $default) { return $default }
    $cmd = Get-Command spicetify -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
}

function Test-PackageManaged([string]$Exe) { $Exe -match '\\(scoop|chocolatey|WinGet)\\' }

function Invoke-Spicetify([string]$Exe, [string[]]$Arguments, [int]$TimeoutSec = 300) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.Arguments = $Arguments -join ' '
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $psi.RedirectStandardOutput = $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    $p = [Diagnostics.Process]::Start($psi)
    try {
        $p.StandardInput.Close()   # any unexpected prompt gets EOF instead of hanging
        $out = $p.StandardOutput.ReadToEndAsync()
        $err = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit($TimeoutSec * 1000)) {
            $p.Kill()
            throw "spicetify $($psi.Arguments) did not finish within $TimeoutSec seconds."
        }
        $p.WaitForExit()
        # Strip colour codes and spinner frames.
        $lines = @((($out.Result + "`n" + $err.Result) -replace '\x1B\[[0-9;?]*[A-Za-z]', '') -split '[\r\n]+' |
            ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -notmatch '^[-\\|/] ' })
        [pscustomobject]@{ ExitCode = $p.ExitCode; Lines = $lines }
    } finally { $p.Dispose() }
}

function Get-SpicetifyVersion([string]$Exe) {
    $r = Invoke-Spicetify $Exe @('-v') 30
    foreach ($l in $r.Lines) { if ($l -match '^v?(\d+\.\d+\.\d+)$') { return $Matches[1] } }
}

function Get-SpicetifyConfigDir {
    if ($env:SPICETIFY_CONFIG) { $env:SPICETIFY_CONFIG } else { Join-Path $env:APPDATA 'spicetify' }
}
function Get-SpicetifyBackupDir {
    # Spicetify uses SPICETIFY_STATE itself, without a "Backup" subfolder.
    if ($env:SPICETIFY_STATE) { $env:SPICETIFY_STATE } else { Join-Path $env:APPDATA 'spicetify\Backup' }
}

function Get-IniValue([string]$Path, [string]$Section, [string]$Key) {
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    $in = ($Section -eq '')
    foreach ($line in [IO.File]::ReadAllLines($Path)) {
        if ($line -match '^\s*\[(.+?)\]\s*$') { $in = ($Matches[1] -eq $Section); continue }
        if ($in -and $line -match ('^\s*' + [regex]::Escape($Key) + '\s*=\s*(.*?)\s*$')) {
            return $Matches[1].Trim('"', '`')
        }
    }
    ''
}

function Set-IniValue([string]$Path, [string]$Section, [string]$Key, [string]$Value) {
    $in = $false
    $lines = @(foreach ($line in [IO.File]::ReadAllLines($Path)) {
        if ($line -match '^\s*\[(.+?)\]\s*$') { $in = ($Matches[1] -eq $Section) }
        if ($in -and $line -match ('^(\s*' + [regex]::Escape($Key) + '\s*=)')) { "$($Matches[1]) $Value" } else { $line }
    })
    [IO.File]::WriteAllLines($Path, [string[]]$lines, (New-Object Text.UTF8Encoding $false))
}

# Spicetify allows $NAME environment references in its path settings.
function Expand-SpicetifyPath([string]$Path) {
    if ($Path -notlike '*$*') { return $Path }
    foreach ($v in Get-ChildItem env: | Sort-Object { $_.Name.Length } -Descending) { $Path = $Path.Replace('$' + $v.Name, $v.Value) }
    $Path
}

function Get-Spotify {
    $ini = Join-Path (Get-SpicetifyConfigDir) 'config-xpui.ini'
    $dir = Expand-SpicetifyPath (Get-IniValue $ini 'Setting' 'spotify_path')
    if (-not $dir -or -not (Test-Path -LiteralPath (Join-Path $dir 'Apps'))) { $dir = Join-Path $env:APPDATA 'Spotify' }
    $prefs = Expand-SpicetifyPath (Get-IniValue $ini 'Setting' 'prefs_path')
    if (-not $prefs -or -not (Test-Path -LiteralPath $prefs)) { $prefs = Join-Path $env:APPDATA 'Spotify\prefs' }

    $exe = Join-Path $dir 'Spotify.exe'
    $version = ''; $fingerprint = ''
    if (Test-Path -LiteralPath $exe) {
        $item = Get-Item -LiteralPath $exe
        if ("$($item.VersionInfo.FileVersion)" -match '^\d+(\.\d+)+') { $version = $Matches[0] }
        $fingerprint = '{0}|{1}' -f $version, $item.LastWriteTimeUtc.Ticks
    }
    [pscustomobject]@{
        Dir = $dir; Exe = $exe; Apps = Join-Path $dir 'Apps'; Prefs = $prefs; Config = $ini
        Installed   = (Test-Path -LiteralPath $exe)
        IsStoreApp  = ($dir -like '*SpotifyAB.SpotifyMusic*')
        Version     = $version
        Fingerprint = $fingerprint
    }
}

# Same rules Spicetify uses: packed .spa files are stock, unpacked folders are patched,
# both together means Spotify updated over a patched install.
function Get-AppsState([string]$Apps) {
    if (-not (Test-Path -LiteralPath $Apps)) { return 'Invalid' }
    $spa = @(Get-ChildItem -LiteralPath $Apps -Filter *.spa -File -Force).Count
    $dirs = @(Get-ChildItem -LiteralPath $Apps -Directory -Force).Count
    if ($spa -and $dirs) { 'Mixed' } elseif ($spa) { 'Stock' } elseif ($dirs) { 'Applied' } else { 'Invalid' }
}

function Get-PrefsVersion($Spotify) { Get-IniValue $Spotify.Prefs '' 'app.last-launched-version' }

function Test-BackupExists {
    $dir = Get-SpicetifyBackupDir
    (Test-Path -LiteralPath $dir) -and @(Get-ChildItem -LiteralPath $dir -Filter *.spa -File).Count -gt 0
}

# Each Spicetify release lists the newest Spotify it was made for. Newer ones often still
# work, but this is the usual cause of a blank window.
function Test-SpotifyTooNew($State, $Spotify) {
    if ($Spotify.Version -notmatch '^\d+\.\d+\.\d+') { return $false }
    $have = [version]$Matches[0]
    [bool]($State.LatestMaxSpotify -and $have -gt [version]$State.LatestMaxSpotify)
}

# True once two samples taken a few seconds apart match, i.e. no installer is mid-write.
function Test-SpotifySettled($Spotify) {
    if (Get-Process -Name 'SpotifySetup', 'SpotifyFullSetup*', 'SpotifyInstaller' -ErrorAction SilentlyContinue) { return $false }
    $sample = {
        (@(Get-Item -LiteralPath $Spotify.Exe) + @(Get-ChildItem -LiteralPath $Spotify.Apps -Force) |
            ForEach-Object { '{0}|{1}|{2}' -f $_.Name, $_.LastWriteTimeUtc.Ticks, $(if ($_ -is [IO.FileInfo]) { $_.Length }) }) -join "`n"
    }
    try { $a = & $sample; Start-Sleep -Seconds 3; $a -eq (& $sample) } catch { $false }
}

#endregion

#region Spotify process

function Get-SpotifyProcess($Spotify) {
    @(Get-Process -Name Spotify -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $Spotify.Exe })
}

# Asks Windows' media controls, which also work while Spotify is hidden in the tray.
# Returns Playing, Paused, or Unknown when Spotify has no media session.
function Get-MediaState {
    try {
        Add-Type -AssemblyName System.Runtime.WindowsRuntime
        $type = [Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager, Windows.Media.Control, ContentType = WindowsRuntime]
        $asTask = [WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
            $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
        } | Select-Object -First 1
        $task = $asTask.MakeGenericMethod($type).Invoke($null, @($type::RequestAsync()))
        if (-not $task.Wait(5000)) { return 'Unknown' }
        $states = @($task.Result.GetSessions() | Where-Object { $_.SourceAppUserModelId -like '*Spotify*' } |
            ForEach-Object { "$($_.GetPlaybackInfo().PlaybackStatus)" })
        if (-not $states) { 'Unknown' }
        elseif (@($states | Where-Object { 'Paused', 'Stopped', 'Closed' -notcontains $_ })) { 'Playing' }
        else { 'Paused' }
    } catch { 'Unknown' }
}

# The window title is a second opinion: "Artist - Track" while playing, "Spotify Free/Premium"
# when paused, nothing when in the tray. If either says music is playing, or neither knows, wait.
function Test-SpotifyIdle($Spotify) {
    $titles = @(Get-SpotifyProcess $Spotify | ForEach-Object { $_.MainWindowTitle } | Where-Object { $_ })
    if (@($titles | Where-Object { $_ -notmatch '^Spotify( (Free|Premium))?$' })) { return $false }
    switch (Get-MediaState) { 'Playing' { $false } 'Paused' { $true } default { $titles.Count -gt 0 } }
}

function Stop-Spotify($Spotify) {
    foreach ($p in Get-SpotifyProcess $Spotify) { try { $p.CloseMainWindow() | Out-Null } catch { } }
    $deadline = (Get-Date).AddSeconds(15)
    $forceAt = (Get-Date).AddSeconds(4)
    while (Get-SpotifyProcess $Spotify) {
        if ((Get-Date) -gt $deadline) { throw 'Spotify could not be closed.' }
        if ((Get-Date) -gt $forceAt) { Get-SpotifyProcess $Spotify | Stop-Process -Force -ErrorAction SilentlyContinue }
        Start-Sleep -Milliseconds 300
    }
    Start-Sleep -Milliseconds 500   # let Windows release file handles
}

function Start-Spotify($Spotify) {
    $flags = @((Get-IniValue $Spotify.Config 'Setting' 'spotify_launch_flags') -split '\|' | Where-Object { $_ })
    if ($flags) { Start-Process -FilePath $Spotify.Exe -ArgumentList $flags }
    # Via Explorer, so Spotify is not a child of the scheduled task and can't be ended with it.
    else { Start-Process -FilePath "$env:WINDIR\explorer.exe" -ArgumentList "`"$($Spotify.Exe)`"" }
}

#endregion

#region Updating Spicetify itself

function Get-LatestRelease {
    $release = Invoke-RestMethod -Uri $ReleaseApi -Headers @{ 'User-Agent' = 'StaySpicy' } -TimeoutSec 30
    $version = $release.tag_name -replace '^v', ''
    $arch = switch ($env:PROCESSOR_ARCHITECTURE) { 'AMD64' { 'x64' } 'ARM64' { 'arm64' } default { 'x32' } }
    $asset = $release.assets | Where-Object { $_.name -eq "spicetify-$version-windows-$arch.zip" } | Select-Object -First 1
    if (-not $asset) { throw "Release $version has no Windows $arch download." }
    if ("$($asset.digest)" -notmatch '^sha256:([0-9a-f]{64})$') { throw "Release $version has no SHA-256 checksum to verify against." }
    $sha = $Matches[1]
    $max = if ("$($release.body)" -match 'Windows[^\r\n]*->\s*`?(\d+\.\d+\.\d+)') { $Matches[1] } else { '' }
    [pscustomobject]@{ Version = $version; Url = $asset.browser_download_url; Sha256 = $sha; MaxSpotify = $max }
}

function Save-ReleaseAsset([string]$Url, [string]$OutFile) {
    Invoke-WebRequest -Uri $Url -OutFile $OutFile -UseBasicParsing -TimeoutSec 300 -Headers @{ 'User-Agent' = 'StaySpicy' }
}

# Returns the newer version number, or nothing.
function Get-AvailableUpdate($State, $Settings, [string]$Current, [switch]$Now) {
    if ($Now -or (Get-Date).Ticks -ge [long]$State.NextCheckTicks) {
        try {
            $latest = Get-LatestRelease
            $State.LatestVersion = $latest.Version; $State.LatestUrl = $latest.Url; $State.LatestSha256 = $latest.Sha256; $State.LatestMaxSpotify = $latest.MaxSpotify
            $State.NextCheckTicks = (Get-Date).AddHours([double]$Settings.UpdateCheckHours).Ticks
        } catch {
            Write-Log "Could not check for a Spicetify update, trying again in 30 minutes. $($_.Exception.Message)" 'WARN'
            $State.NextCheckTicks = (Get-Date).AddMinutes(30).Ticks
        }
    }
    if ($State.LatestVersion -and [version]$State.LatestVersion -gt [version]$Current) { $State.LatestVersion }
}

# Downloads, verifies and unpacks the release without touching the live install.
function Get-StagedRelease($State) {
    $dir = Join-Path $DataDir "staging\$($State.LatestVersion)"
    $exe = Join-Path $dir 'spicetify.exe'
    if (Test-Path -LiteralPath $exe) { return $dir }

    Remove-Item -LiteralPath (Join-Path $DataDir 'staging') -Recurse -Force -ErrorAction Ignore
    $tmp = "$dir.partial"
    New-Item -ItemType Directory -Path $tmp -Force | Out-Null
    $zip = "$dir.zip"
    Write-Log "Downloading Spicetify $($State.LatestVersion)."
    Save-ReleaseAsset $State.LatestUrl $zip
    $hash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash
    if ($hash -ne $State.LatestSha256) { throw "Checksum mismatch: expected $($State.LatestSha256), got $hash." }
    Expand-Archive -LiteralPath $zip -DestinationPath $tmp -Force
    Remove-Item -LiteralPath $zip -Force
    $actual = Get-SpicetifyVersion (Join-Path $tmp 'spicetify.exe')
    if ($actual -ne $State.LatestVersion) { throw "Downloaded build reports version '$actual', expected $($State.LatestVersion)." }
    Move-Item -LiteralPath $tmp -Destination $dir   # only a complete download gets the final name
    $dir
}

# Copies the release over the live folder, keeping the files it replaces. Anything the user
# added (themes, extensions, apps) is untouched. The exe goes last and is swapped atomically,
# so an interrupted copy still looks like the old version and is simply redone.
function Install-Release([string]$From, [string]$Exe, [string]$Rollback) {
    $target = Split-Path -Parent $Exe
    Remove-Item -LiteralPath $Rollback -Recurse -Force -ErrorAction Ignore
    New-Item -ItemType Directory -Path $Rollback -Force | Out-Null
    $files = Get-ChildItem -LiteralPath $From -Recurse -File -Force | Sort-Object { $_.Name -eq 'spicetify.exe' }
    foreach ($f in $files) {
        $rel = $f.FullName.Substring($From.Length).TrimStart('\')
        $dest = Join-Path $target $rel
        $keep = Join-Path $Rollback $rel
        New-Item -ItemType Directory -Path (Split-Path -Parent $dest), (Split-Path -Parent $keep) -Force | Out-Null
        if (Test-Path -LiteralPath $dest) { Copy-Item -LiteralPath $dest -Destination $keep -Force }
        if ($rel -eq 'spicetify.exe') {
            Copy-Item -LiteralPath $f.FullName -Destination "$dest.new" -Force
            [IO.File]::Replace("$dest.new", $dest, [NullString]::Value)
        } else {
            Copy-Item -LiteralPath $f.FullName -Destination $dest -Force
        }
    }
}

function Undo-Release([string]$Exe, [string]$Rollback) {
    Copy-Item -Path (Join-Path $Rollback '*') -Destination (Split-Path -Parent $Exe) -Recurse -Force
}

#endregion

#region Patching Spotify

function Invoke-Patch($State, $Spotify, [string]$Exe) {
    $version = Get-SpicetifyVersion $Exe
    $steps = @('backup', 'apply')
    if ((Get-AppsState $Spotify.Apps) -eq 'Applied') {
        if (-not (Test-BackupExists)) {
            throw 'Spotify is patched but Spicetify has no backup of the original. Reinstall Spotify, and the updater will take it from there.'
        }
        # Spicetify labels its backup with the version Spotify last *launched* as. Patch before
        # the first launch of a new build and the label goes stale, after which Spicetify refuses
        # to restore. If this is the very build we patched, the backup is right: fix the label.
        $prefsVersion = Get-PrefsVersion $Spotify
        $label = Get-IniValue $Spotify.Config 'Backup' 'version'
        if ($label -ne $prefsVersion) {
            if ($State.AppliedFingerprint -ne $Spotify.Fingerprint) {
                throw "Spicetify's backup ($label) does not match Spotify ($prefsVersion). Reinstall Spotify, and the updater will take it from there."
            }
            Write-Log "Correcting stale backup label $label to $prefsVersion."
            Set-IniValue $Spotify.Config 'Backup' 'version' $prefsVersion
        }
        $steps = @('restore') + $steps
    }

    # -n: this script decides when Spotify is restarted.
    $r = Invoke-Spicetify $Exe (@('-n') + $steps)
    $after = Get-AppsState $Spotify.Apps
    $with = Get-IniValue $Spotify.Config 'Backup' 'with'
    # Check the result on disk too; the exit code alone doesn't prove Spotify was patched.
    if ($r.ExitCode -ne 0 -or $after -ne 'Applied' -or $with -ne $version) {
        $r.Lines | Select-Object -Last 15 | ForEach-Object { Write-Log "  spicetify: $_" 'WARN' }
        throw "spicetify $($steps -join ' ') failed (exit code $($r.ExitCode), Spotify is now $after)."
    }
    $State.AppliedFingerprint = $Spotify.Fingerprint
    Write-Log "Applied Spicetify $version to Spotify $($Spotify.Version)."
}

# After a failed patch, put stock Spotify back so it at least opens.
function Restore-StockSpotify($State, $Spotify, [string]$Exe) {
    $State.AppliedFingerprint = ''   # otherwise stock would look like a deliberate restore
    if ((Get-AppsState $Spotify.Apps) -eq 'Stock' -or -not (Test-BackupExists)) { return }
    try { Invoke-Spicetify $Exe @('-n', 'restore') | Out-Null } catch { }
    $now = Get-AppsState $Spotify.Apps
    if ($now -eq 'Stock') { Write-Log 'Put Spotify back to its original, unpatched state.' 'WARN' }
    else { Write-Log "Spotify could not be restored (state: $now). If it won't open, reinstall Spotify." 'ERROR' }
}

#endregion

function Invoke-Updater([switch]$Now) {
    $settings = Get-Settings
    $state = Get-State
    try {
        $exe = Find-Spicetify
        if (-not $exe) { Write-Note $state 'Spicetify is not installed; nothing to do.' 'WARN'; return }
        $spotify = Get-Spotify
        if ($spotify.IsStoreApp) { Write-Note $state 'The Microsoft Store version of Spotify is not supported. Install Spotify from spotify.com instead.' 'WARN'; return }
        if (-not $spotify.Installed) { Write-Note $state "Spotify was not found in $($spotify.Dir)." 'WARN'; return }
        if (-not (Test-Path -LiteralPath $spotify.Prefs)) { Write-Note $state 'Spotify has not been opened yet; waiting for its first launch.'; return }
        $current = Get-SpicetifyVersion $exe
        if (-not $current) { Write-Note $state "Could not read a version number from $exe (development build?); leaving it alone." 'WARN'; return }

        # --- What needs doing? ---
        $update = Get-AvailableUpdate $state $settings $current -Now:$Now
        if ($update -and (Test-PackageManaged $exe)) {
            Write-Note $state "Spicetify $update is out, but yours was installed by a package manager. Upgrade it there and it will be re-applied automatically."
            $update = $null
        }
        if (-not $settings.UpdateSpicetify) { $update = $null }
        $updateKey = "update|$update"
        if ($update -and -not $Now -and (Test-BackingOff $state $updateKey)) { $update = $null }

        $apps = Get-AppsState $spotify.Apps
        $with = Get-IniValue $spotify.Config 'Backup' 'with'
        $patchReason = $null
        $leaveStock = $false   # Spotify stays unpatched; only Spicetify itself may be updated
        switch ($apps) {
            'Invalid' { Write-Note $state "Spotify's Apps folder is empty. Reinstall Spotify." 'ERROR'; return }
            'Mixed'   { $patchReason = "Spotify updated to $($spotify.Version)" }
            'Stock'   {
                # Same build we patched earlier but stock again: the user ran "spicetify restore".
                if ($state.AppliedFingerprint -eq $spotify.Fingerprint) { $leaveStock = $true }
                else { $patchReason = "Spotify $($spotify.Version) is not patched" }
            }
            'Applied' {
                if ($with -ne $current) { $patchReason = "Spotify was patched by Spicetify $with, installed version is $current" }
                elseif (-not $state.AppliedFingerprint -and (Get-IniValue $spotify.Config 'Backup' 'version') -eq (Get-PrefsVersion $spotify)) {
                    $state.AppliedFingerprint = $spotify.Fingerprint
                }
            }
        }
        $tooNew = Test-SpotifyTooNew $state $spotify
        $limits = "Spotify $($spotify.Version) is newer than Spicetify supports (up to $($state.LatestMaxSpotify))"
        if ($tooNew -and $patchReason -and $apps -ne 'Applied' -and $settings.WhenSpotifyIsTooNew -eq 'WaitForSupport') {
            Write-Note $state "$limits. Leaving it unpatched until a release supports it."
            $leaveStock = $true
            $patchReason = $null
        } elseif ($tooNew -and $state.WarnedFor -ne $limits) {
            Write-Log "$limits. If it looks broken, run: spicetify restore" 'WARN'
            $state.WarnedFor = $limits
        }
        $advice = if ($tooNew) { ' This Spotify is newer than Spicetify supports; if it looks broken, run "spicetify restore".' } else { '' }

        $patchKey = "patch|$($spotify.Fingerprint)|$current"
        if ($patchReason -and -not $Now -and (Test-BackingOff $state $patchKey)) { $patchReason = $null }
        if (-not $update -and -not $patchReason) {
            if ($Now) { Write-Log "Nothing to do. Spicetify $current, Spotify $($spotify.Version) ($apps)." }
            return
        }

        if ($Preview) {
            if ($update) { Write-Host "Would update Spicetify $current to $update." }
            if (-not $leaveStock) { Write-Host "Would apply Spicetify to Spotify $($spotify.Version)$(if ($patchReason) { " ($patchReason)" })." }
            if (-not $leaveStock -and (Get-SpotifyProcess $spotify)) {
                Write-Host "Spotify is open ($(if (Test-SpotifyIdle $spotify) { 'not playing' } else { 'playing, or in the tray with nothing to read' })); setting: $($settings.WhenSpotifyIsRunning)."
            }
            return
        }

        # --- Is now a good time? ---
        $prefsVersion = Get-PrefsVersion $spotify
        if ($apps -ne 'Applied' -and -not $leaveStock -and $spotify.Version -and
            ($prefsVersion -split '\.' | Select-Object -First 3) -join '.' -ne (($spotify.Version -split '\.' | Select-Object -First 3) -join '.')) {
            # Spicetify picks its patches by this value, so give Spotify a chance to record it.
            if ($state.PrefsWaitKey -ne $spotify.Fingerprint) {
                $state.PrefsWaitKey = $spotify.Fingerprint
                $state.PrefsWaitTicks = (Get-Date).AddMinutes($PrefsGraceMin).Ticks
            }
            if (-not $Now -and (Get-Date).Ticks -lt [long]$state.PrefsWaitTicks) {
                Write-Note $state "$patchReason. Waiting for its first launch to finish."
                return
            }
        }
        if (-not (Test-SpotifySettled $spotify)) { Write-Note $state 'Spotify is being installed or updated; waiting.'; return }

        $staged = $null
        if ($update) {
            try { $staged = Get-StagedRelease $state }
            catch {
                Write-Log "Could not prepare Spicetify ${update}: $($_.Exception.Message)" 'ERROR'
                Add-Failure $state $updateKey "Spicetify $update could not be downloaded."
                $update = $null
                if (-not $patchReason) { return }
            }
        }

        $running = @(Get-SpotifyProcess $spotify).Count -gt 0
        $needsClose = $running -and -not $leaveStock
        if ($needsClose) {
            $ok = switch ($settings.WhenSpotifyIsRunning) {
                'AlwaysRestart' { $true }
                'RestartIfIdle' { Test-SpotifyIdle $spotify }
                default         { $false }
            }
            if (-not $ok) {
                $what = if ($update) { "Spicetify $update is ready" } else { $patchReason }
                Write-Note $state "$what. Waiting until Spotify is $(if ($settings.WhenSpotifyIsRunning -eq 'RestartIfIdle') { 'paused or closed' } else { 'closed' })."
                return
            }
        }

        # --- Do it ---
        $state.LastNote = ''
        try {
            if ($needsClose) { Write-Log 'Closing Spotify.'; Stop-Spotify $spotify }

            if ($update) {
                $rollback = Join-Path $DataDir 'rollback'
                Write-Log "Updating Spicetify $current to $update."
                try {
                    Install-Release $staged $exe $rollback
                    if ((Get-SpicetifyVersion $exe) -ne $update) { throw 'The new version does not run.' }
                    if (-not $leaveStock) { Invoke-Patch $state $spotify $exe }
                    Clear-Failure $state $updateKey
                    Write-Log "Spicetify is now $update."
                    Show-Notification "Spicetify updated to $update" $(if ($leaveStock) { 'Spotify was left unpatched.' } else { "Your customizations are applied.$advice" })
                    Remove-Item -LiteralPath $rollback, (Join-Path $DataDir 'staging') -Recurse -Force -ErrorAction Ignore
                    return
                } catch {
                    Write-Log "Update to $update failed: $($_.Exception.Message)" 'ERROR'
                    if (-not $leaveStock) { Restore-StockSpotify $state $spotify $exe }
                    Undo-Release $exe $rollback
                    Write-Log "Went back to Spicetify $(Get-SpicetifyVersion $exe)." 'WARN'
                    Add-Failure $state $updateKey "Spicetify $update did not work, so you are back on $current."
                    if ($leaveStock) { return }
                    $patchReason = "Re-applying Spicetify $current"
                }
            }

            Write-Log "$patchReason."
            try {
                Invoke-Patch $state $spotify $exe
                Clear-Failure $state $patchKey
                Show-Notification 'Spicetify is back' "Applied to Spotify $($spotify.Version).$advice"
            } catch {
                Write-Log $_.Exception.Message 'ERROR'
                Restore-StockSpotify $state $spotify $exe
                Add-Failure $state $patchKey "Spicetify could not be applied to Spotify $($spotify.Version)."
            }
        } finally {
            if ($needsClose -and -not (Get-SpotifyProcess $spotify)) { Write-Log 'Starting Spotify.'; Start-Spotify $spotify }
        }
    } finally { if (-not $Preview) { Save-State $state } }
}

#region Install, uninstall, status

function New-UpdaterTask([string]$Script, [int]$Minutes = 5) {
    # conhost --headless keeps a console window from flashing up on every run.
    $action = New-ScheduledTaskAction -Execute "$env:WINDIR\System32\conhost.exe" -Argument (
        '--headless "{0}\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{1}"' -f $env:WINDIR, $Script)
    $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes $Minutes)
    $principal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
    $set = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
        -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 30)
    New-ScheduledTask -Action $action -Trigger $trigger -Principal $principal -Settings $set `
        -Description 'Updates Spicetify and re-applies it after Spotify updates.'
}

function Install-Updater {
    if (-not (Find-Spicetify)) { throw 'Spicetify is not installed yet. Install it from https://spicetify.app first, then run this again.' }
    New-Item -ItemType Directory -Path $DataDir -Force | Out-Null
    $script = Join-Path $DataDir 'StaySpicy.ps1'
    if ($SourceScript -ne $script) { Copy-Item -LiteralPath $SourceScript -Destination $script -Force }
    Unblock-File -LiteralPath $script
    $settings = Get-Settings   # existing choices, plus defaults for anything new
    $settings | ConvertTo-Json | Set-Content -LiteralPath $SettingsPath -Encoding UTF8
    $minutes = [Math]::Max(1, [Math]::Min(1440, [int]$settings.CheckEveryMinutes))
    New-Item -Path $ToastKey -Force | Out-Null   # gives notifications the right name
    Set-ItemProperty -LiteralPath $ToastKey -Name DisplayName -Value $AppName
    Register-ScheduledTask -TaskName $TaskName -InputObject (New-UpdaterTask $script $minutes) -Force | Out-Null
    Write-Log "Installed version $Version. Checking every $minutes minute(s)."
}

function Uninstall-Updater {
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    }
    if (Test-Path -LiteralPath $ToastKey) { Remove-Item -LiteralPath $ToastKey -Recurse -Force }
    if (Test-Path -LiteralPath $DataDir) { Remove-Item -LiteralPath $DataDir -Recurse -Force }
    Write-Host 'StaySpicy removed. Spicetify itself was not changed.'
}

function Show-Status {
    $exe = Find-Spicetify
    $spotify = Get-Spotify
    $state = Get-State
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    $info = if ($task) { $task | Get-ScheduledTaskInfo }
    [pscustomobject][ordered]@{
        'Updater'        = $Version
        'Scheduled task' = $(if ($task) { "$($task.State), last run $($info.LastRunTime)" } else { 'not installed' })
        'Spicetify'      = $(if ($exe) { "$(Get-SpicetifyVersion $exe)  ($exe)" } else { 'not found' })
        'Latest release' = $(if ($state.LatestVersion) { $state.LatestVersion } else { 'not checked yet' })
        'Spotify'        = $(if ($spotify.Installed) { "$($spotify.Version), $(Get-AppsState $spotify.Apps)" } else { 'not found' })
        'Supported'      = $(if (-not $state.LatestMaxSpotify) { 'not checked yet' } elseif (Test-SpotifyTooNew $state $spotify) { "up to Spotify $($state.LatestMaxSpotify); yours is newer" } else { 'yes' })
        'Log file'       = $LogPath
    } | Format-List | Out-Host
    if (Test-Path -LiteralPath $LogPath) { Get-Content -LiteralPath $LogPath -Tail 15 | Out-Host }
}

#endregion

function Test-Elevated {
    ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# Dot-sourcing loads the functions without running anything (used by the tests).
if ($MyInvocation.InvocationName -eq '.') { return }

try {
    if ($Status) { Show-Status; exit 0 }
    # Spicetify refuses to run elevated: files it writes that way leave Spotify with a black window.
    if (Test-Elevated) { throw 'Do not run this as administrator. Use a normal PowerShell window.' }

    $mutex = New-Object Threading.Mutex $false, "Local\$AppName"
    $owned = $false
    try { $owned = $mutex.WaitOne($(if ($Install -or $Uninstall -or $Now) { 120000 } else { 0 })) }
    catch [Threading.AbandonedMutexException] { $owned = $true }
    if (-not $owned) { Write-Host 'Another check is already running.'; exit 0 }
    try {
        if ($Uninstall) { Uninstall-Updater }
        elseif ($Install) { Install-Updater; Invoke-Updater -Now }
        else { Invoke-Updater -Now:($Now -or $Preview) }
    } finally { $mutex.ReleaseMutex() }
    exit 0
} catch {
    if ($Install -or $Uninstall) { Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red }
    else { Write-Log "$($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))" 'ERROR' }
    exit 1
}
