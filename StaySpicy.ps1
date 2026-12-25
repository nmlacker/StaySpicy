<#
.SYNOPSIS
  Keeps Spicetify, a Spotify version it supports, and StaySpicy itself up to date.

.DESCRIPTION
  With no switches it does one check and exits; the scheduled task runs it that way.

  -Install    Copy to %LOCALAPPDATA%\StaySpicy and schedule it (no admin needed).
              Installs Spicetify first if it is missing, or updates it if it is old.
  -Uninstall  Remove the scheduled task and the installed files. Spicetify is left alone.
  -Status     Show what the updater currently sees, plus recent log lines.
  -Now        Check immediately, ignoring the check interval and any retry delay.
  -Restore    Ask, then put normal Spotify back (what the notification button runs).
  -TurnOff    Put normal Spotify back and leave it alone until -Apply (the window's switch).
  -Apply      Turn Spicetify on and apply it now, also after a restore.
  -Downgrade  Ask, then switch Spotify to the newest version Spicetify supports right away.
  -AllowSpotifyUpdates  Use the newest Spotify from now on, supported or not.
  -Yes        Skip the question of -Restore and -Downgrade.
  -RestartNow With -Now: don't wait for music to stop.
  -KeepTrying Used by the scheduled task: if work has to wait, look again every few minutes.
  -Preview    Show what a check would do right now, without changing anything.
  -Updating   Used by StaySpicy when it installs its own update.
#>
[CmdletBinding()]
param(
    [switch]$Install,
    [switch]$Uninstall,
    [switch]$Status,
    [switch]$Now,
    [switch]$Restore,
    [switch]$TurnOff,
    [switch]$Apply,
    [switch]$Downgrade,
    [switch]$AllowSpotifyUpdates,
    [switch]$Yes,
    [switch]$RestartNow,
    [switch]$Updating,
    [switch]$KeepTrying,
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
$SelfApi        = 'https://api.github.com/repos/nmlacker/StaySpicy/releases?per_page=10'   # not /latest, which skips pre-releases
$SpotifyApi     = 'https://versions-spotify.robyrew.com/api/v2/releases'   # lists old Spotify installers
$PrefsGraceMin  = 30
$RetryMinutes   = 5
$InstalledPath  = Join-Path $DataDir 'StaySpicy.ps1'
$WindowPath     = Join-Path $DataDir 'StaySpicy.exe'   # optional: status and settings window
$ShortcutPath   = Join-Path $env:APPDATA "Microsoft\Windows\Start Menu\Programs\$AppName.lnk"
$ProtocolKey    = "HKCU:\Software\Classes\$($AppName.ToLower())"
$script:Pending = $false   # set when a check found work it has to come back for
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
        SpotifyVersion       = 'Supported'   # or Newest
        UpdateSpicetify      = $true
        UpdateStaySpicy      = $true
        CheckEveryHours      = 6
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
    if ('Supported', 'Newest' -notcontains $settings.SpotifyVersion) {
        Write-Log "Unknown SpotifyVersion value '$($settings.SpotifyVersion)'; using Newest, which leaves Spotify alone." 'WARN'
        $settings.SpotifyVersion = 'Newest'
    }
    $settings
}

function Save-Settings($Settings) { $Settings | ConvertTo-Json | Set-Content -LiteralPath $SettingsPath -Encoding UTF8 }

function Get-State {
    $state = @{
        AppliedFingerprint = ''   # Spotify build we last saw patched
        Seen               = $null      # what the last check found, for the StaySpicy window
        LastCheckTicks     = [long]0
        NextCheckTicks     = [long]0
        LatestVersion      = ''; LatestUrl = ''; LatestSha256 = ''
        LatestMaxSpotify   = ''   # newest Spotify that release says it supports
        WarnedFor          = ''
        HeldSpotify        = ''   # Spotify version whose updates are paused after a downgrade
        BetterSpotify      = ''   # newer version that became supported while updates are paused
        SwitchBlockedFor   = ''   # Spotify version that got past the pause; not switched again by itself
        TurnedOff          = $false   # the user switched Spicetify off; only they switch it on again
        LatestSelf         = ''; SelfCheckTicks = [long]0   # StaySpicy's own releases
        WaitForSupport     = $false   # the user restored a Spotify that was too new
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

# True once the time has come. A time further ahead than it could have been set means the PC's
# clock was moved back since (common when dual-booting), so don't wait for it.
function Test-Due([long]$Ticks, [double]$MaxHours) {
    $now = Get-Date
    $now.Ticks -ge $Ticks -or $Ticks -gt $now.AddHours($MaxHours).AddMinutes(1).Ticks
}

# Failed work is retried after 1h, 2h, 4h ... 24h, so a Spotify build that Spicetify
# can't handle yet never turns into a restart loop.
function Test-BackingOff($State, [string]$Key) {
    $f = $State.Failures | Where-Object { $_.Key -eq $Key } | Select-Object -First 1
    [bool]($f -and -not (Test-Due $f.RetryTicks 24))
}

function Add-Failure($State, [string]$Key, [string]$Notice) {
    $f = $State.Failures | Where-Object { $_.Key -eq $Key } | Select-Object -First 1
    $count = 1
    if ($f) { $count = [int]$f.Count + 1 }
    $hours = [Math]::Min(24, [Math]::Pow(2, $count - 1))
    $entry = [pscustomobject]@{ Key = $Key; Count = $count; RetryTicks = (Get-Date).AddHours($hours).Ticks }
    $State.Failures = @(@($State.Failures | Where-Object { $_.Key -ne $Key }) + $entry | Select-Object -Last 10)
    Write-Log "Will retry in $hours hour(s)." 'WARN'
    if ($count -eq 1 -and $Notice) { Show-Notification 'Spicetify needs a moment' "$Notice StaySpicy will keep retrying." }
}

function Clear-Failure($State, [string]$Key) {
    $State.Failures = @($State.Failures | Where-Object { $_.Key -ne $Key })
}

# A notification is a courtesy: if Windows can't show it, the update still counts.
function Show-Notification([string]$Title, [string]$Text, [switch]$OfferRestore) {
    if ($Preview -or -not (Get-Settings).Notifications) { return }
    try {
        $null = [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
        $null = [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime]
        $xml = New-Object Windows.Data.Xml.Dom.XmlDocument
        $buttons = ''
        if ($OfferRestore) {
            $buttons = '<actions><action content="Restore Spotify" activationType="protocol" arguments="{0}:restore"/><action content="Looks fine" activationType="system" arguments="dismiss"/></actions>' -f $AppName.ToLower()
        }
        $xml.LoadXml(('<toast duration="{3}"><visual><binding template="ToastGeneric"><text>{0}</text><text>{1}</text></binding></visual>{2}<audio silent="true"/></toast>' -f
            [Security.SecurityElement]::Escape($Title), [Security.SecurityElement]::Escape($Text), $buttons, $(if ($OfferRestore) { 'long' } else { 'short' })))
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

# Whether an open Spotify may be closed now. If not, notes what is waiting.
function Test-MayClose($State, $Spotify, $Settings, [string]$What) {
    if ($RestartNow) { return $true }
    $ok = switch ($Settings.WhenSpotifyIsRunning) {
        'AlwaysRestart' { $true }
        'RestartIfIdle' { Test-SpotifyIdle $Spotify }
        default         { $false }
    }
    if ($ok) { return $true }
    $script:Pending = $true
    Write-Note $State "$What. Waiting until Spotify is $(if ($Settings.WhenSpotifyIsRunning -eq 'RestartIfIdle') { 'paused or closed' } else { 'closed' })."
    $false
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

function Set-LatestRelease($State, $Latest) {
    $State.LatestVersion = $Latest.Version
    $State.LatestUrl = $Latest.Url
    $State.LatestSha256 = $Latest.Sha256
    $State.LatestMaxSpotify = $Latest.MaxSpotify
}

# Returns the newer version number, or nothing.
function Get-AvailableUpdate($State, [string]$Current, [switch]$Now) {
    if ($Now -or (Test-Due $State.NextCheckTicks 1)) {
        try {
            $latest = Get-LatestRelease
            Set-LatestRelease $State $latest
            $State.NextCheckTicks = (Get-Date).AddHours(1).Ticks   # don't ask GitHub again on every retry
            Update-SpotifyHold $State
        } catch {
            # Common right after logon, before the network is up.
            Write-Note $State "Could not check for a Spicetify update; will try again. $($_.Exception.Message)" 'WARN'
            $script:Pending = $true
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

# Spicetify labels its backup with the version Spotify last *launched* as. Patch before the first
# launch of a new build and the label goes stale, after which Spicetify refuses to restore. If this
# is the very build we patched, the backup is right: fix the label.
function Repair-BackupLabel($State, $Spotify) {
    if (-not (Test-BackupExists)) {
        throw 'Spotify is patched but Spicetify has no backup of the original. Reinstall Spotify, and the updater will take it from there.'
    }
    $prefsVersion = Get-PrefsVersion $Spotify
    $label = Get-IniValue $Spotify.Config 'Backup' 'version'
    if ($label -eq $prefsVersion) { return }
    if ($State.AppliedFingerprint -ne $Spotify.Fingerprint) {
        throw "Spicetify's backup ($label) does not match Spotify ($prefsVersion). Reinstall Spotify, and the updater will take it from there."
    }
    Write-Log "Correcting stale backup label $label to $prefsVersion."
    Set-IniValue $Spotify.Config 'Backup' 'version' $prefsVersion
}

function Invoke-Patch($State, $Spotify, [string]$Exe) {
    $version = Get-SpicetifyVersion $Exe
    $steps = @('backup', 'apply')
    if ((Get-AppsState $Spotify.Apps) -eq 'Applied') {
        Repair-BackupLabel $State $Spotify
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
    $State.WaitForSupport = $false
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

function Save-Seen($State) {
    try {
        $exe = Find-Spicetify
        $spotify = Get-Spotify
        $apps = if ($spotify.Installed) { Get-AppsState $spotify.Apps } else { '' }
        $State.Seen = [pscustomobject]@{
            StaySpicy = $Version
            Off       = [bool]($State.TurnedOff -or ($apps -eq 'Stock' -and ($State.WaitForSupport -or $State.AppliedFingerprint -eq $spotify.Fingerprint)))
            Spicetify = $(if ($exe) { "$(Get-SpicetifyVersion $exe)" } else { '' })
            Spotify   = $(if ($spotify.Installed) { $spotify.Version } else { '' })
            Applied   = ($apps -eq 'Applied')
            TooNew    = (Test-SpotifyTooNew $State $spotify)
            Held      = $State.HeldSpotify
            Blocked   = [bool]($spotify.Version -and $State.SwitchBlockedFor -eq $spotify.Version)
            Waiting   = [bool]$script:Pending
        }
    } catch { $State.Seen = $null }
    $State.LastCheckTicks = (Get-Date).Ticks
    Save-State $State
}

function Invoke-Updater([switch]$Now, [switch]$Apply) {
    $settings = Get-Settings
    $state = Get-State
    if ($Apply) { $state.TurnedOff = $false }
    try {
        $exe = Find-Spicetify
        if (-not $exe) { Write-Note $state 'Spicetify is not installed; nothing to do.' 'WARN'; return }
        $spotify = Get-Spotify
        if ($spotify.IsStoreApp) { Write-Note $state 'The Microsoft Store version of Spotify is not supported. Install Spotify from spotify.com instead.' 'WARN'; return }
        if (-not $spotify.Installed) { Write-Note $state "Spotify was not found in $($spotify.Dir)." 'WARN'; return }
        if (-not (Test-Path -LiteralPath $spotify.Prefs)) { $script:Pending = $true; Write-Note $state 'Spotify has not been opened yet; waiting for its first launch.'; return }
        $current = Get-SpicetifyVersion $exe
        if (-not $current) { Write-Note $state "Could not read a version number from $exe (development build?); leaving it alone." 'WARN'; return }

        if ($state.HeldSpotify -and $state.HeldSpotify -ne $spotify.Version -and -not $Preview) {
            Clear-SpotifyHold $state "it changed to $($spotify.Version) despite the pause."
            if (Test-SpotifyTooNew $state $spotify) { $state.SwitchBlockedFor = $spotify.Version }   # don't fight over it
        }

        # --- What needs doing? ---
        $update = Get-AvailableUpdate $state $current -Now:$Now
        if ($update -and (Test-PackageManaged $exe)) {
            Write-Note $state "Spicetify $update is out, but yours was installed by a package manager. Upgrade it there and it will be re-applied automatically."
            $update = $null
        }
        if (-not $settings.UpdateSpicetify) { $update = $null }
        $updateKey = "update|$update"
        if ($update -and -not $Now -and (Test-BackingOff $state $updateKey)) { $update = $null }

        $apps = Get-AppsState $spotify.Apps
        if ($Apply -and $apps -ne 'Applied') { $state.AppliedFingerprint = ''; $state.WaitForSupport = $false }   # undo a restore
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
        if ($state.TurnedOff) {
            if ('Applied', 'Mixed' -contains $apps) { $state.TurnedOff = $false }   # applied by hand since
            else { $leaveStock = $true; $patchReason = $null }
        }
        $tooNew = Test-SpotifyTooNew $state $spotify
        # Give the user a Spotify that Spicetify supports, unless they turned Spicetify off.
        $isOff = $leaveStock -or ($apps -eq 'Stock' -and $state.WaitForSupport)
        $wantSwitch = $settings.SpotifyVersion -eq 'Supported' -and -not $isOff -and ($tooNew -or $state.BetterSpotify) -and
            $state.SwitchBlockedFor -ne $spotify.Version
        if ($wantSwitch -and -not $update) {
            if ((Invoke-SupportedSpotify $state $spotify $exe $settings -Now:$Now) -ne 'skipped') { return }
            $wantSwitch = $false   # carry on with this Spotify
        }
        $limits = "Spotify $($spotify.Version) is newer than Spicetify supports (up to $($state.LatestMaxSpotify))"
        if ($tooNew -and -not $Apply -and $patchReason -and $apps -ne 'Applied' -and $state.WaitForSupport) {
            Write-Note $state "$limits. Leaving it unpatched until a release supports it."
            $leaveStock = $true
            $patchReason = $null
        } elseif ($tooNew -and -not $isOff -and -not $wantSwitch -and $state.WarnedFor -ne $limits) {
            Write-Log "$limits. If it looks broken, run: spicetify restore" 'WARN'
            $state.WarnedFor = $limits
        }
        $advice = if ($tooNew) { ' This Spotify is newer than Spicetify supports. If it looks wrong, you can put normal Spotify back.' } else { '' }

        $patchKey = "patch|$($spotify.Fingerprint)|$current"
        if ($patchReason -and -not $Now -and (Test-BackingOff $state $patchKey)) { $patchReason = $null }
        if (-not $update -and -not $patchReason) {
            if ($Now -or ($KeepTrying -and -not $script:Pending)) { Write-Log "Checked, nothing to do. Spicetify $current, Spotify $($spotify.Version) ($apps)." }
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
            if (-not $Now -and -not (Test-Due $state.PrefsWaitTicks ($PrefsGraceMin / 60))) {
                Write-Note $state "$patchReason. Waiting for its first launch to finish."
                $script:Pending = $true
                return
            }
        }
        if (-not (Test-SpotifySettled $spotify)) { $script:Pending = $true; Write-Note $state 'Spotify is being installed or updated; waiting.'; return }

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
            $what = if ($update) { "Spicetify $update is ready" } else { $patchReason }
            if (-not (Test-MayClose $state $spotify $settings $what)) { return }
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
                    if ($wantSwitch) { $script:Pending = $true }   # Spotify's version is next
                    Show-Notification "Spicetify updated to $update" $(if ($leaveStock) { 'Spotify was left unpatched.' } else { "Your customizations are applied.$advice" }) -OfferRestore:($tooNew -and -not $leaveStock)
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
                Show-Notification 'Spicetify is back' "Applied to Spotify $($spotify.Version).$advice" -OfferRestore:$tooNew
            } catch {
                Write-Log $_.Exception.Message 'ERROR'
                Restore-StockSpotify $state $spotify $exe
                Add-Failure $state $patchKey "Spicetify could not be applied to Spotify $($spotify.Version)."
            }
        } finally {
            if ($needsClose -and -not (Get-SpotifyProcess $spotify)) { Write-Log 'Starting Spotify.'; Start-Spotify $spotify }
        }
    } finally { if (-not $Preview) { Save-Seen $state } }
}

#region Restore

# The notification's button always asks: it works through a link type that a web page could also open.
function Confirm-Restore([string]$Text) {
    if ($Yes) { return $true }
    Add-Type -AssemblyName System.Windows.Forms
    $owner = New-Object Windows.Forms.Form -Property @{ TopMost = $true }
    try { [Windows.Forms.MessageBox]::Show($owner, $Text, $AppName, 'YesNo', 'Question') -eq 'Yes' } finally { $owner.Dispose() }
}

# -ForGood is the window's switch: off stays off until it is switched on again.
function Invoke-Restore([switch]$ForGood) {
    $state = Get-State
    try {
        if ($ForGood) {
            $state.TurnedOff = $true
            Clear-SpotifyHold $state 'Spicetify was turned off.'
            Write-Log 'Spicetify was turned off.'
        }
        $exe = Find-Spicetify
        $spotify = Get-Spotify
        if ($ForGood -and $spotify.Installed -and (Get-AppsState $spotify.Apps) -eq 'Stock') { return }
        if (-not $exe -or -not $spotify.Installed -or (Get-AppsState $spotify.Apps) -ne 'Applied') {
            Write-Log 'Restore: Spicetify is not applied, so there is nothing to undo.'
            Show-Notification 'Nothing to restore' 'Spicetify is not applied to Spotify right now.'
            return
        }
        $tooNew = Test-SpotifyTooNew $state $spotify
        $until = if ($tooNew) { "Spicetify supports Spotify $($spotify.Version)" } else { 'the next Spotify update' }
        if (-not $ForGood -and -not (Confirm-Restore "Put normal Spotify back?`n`nSpotify will close and reopen without your themes and extensions. They are kept, and StaySpicy will apply them again after $until.")) { return }

        $running = @(Get-SpotifyProcess $spotify).Count -gt 0
        try {
            Repair-BackupLabel $state $spotify
            if ($running) { Stop-Spotify $spotify }
            $r = Invoke-Spicetify $exe @('-n', 'restore')
            if ($r.ExitCode -ne 0 -or (Get-AppsState $spotify.Apps) -ne 'Stock') {
                $r.Lines | Select-Object -Last 15 | ForEach-Object { Write-Log "  spicetify: $_" 'WARN' }
                throw 'Spicetify could not restore Spotify. Reinstalling Spotify will fix it.'
            }
            $state.AppliedFingerprint = $spotify.Fingerprint   # so stock Spotify is left alone...
            if ($tooNew) { $state.AppliedFingerprint = ''; $state.WaitForSupport = $true }   # ...or only until it is supported
            if ($ForGood) { Write-Log 'Put normal Spotify back.'; return }
            Write-Log "Restored normal Spotify at your request, until $until."
            Show-Notification 'Normal Spotify is back' "StaySpicy will apply Spicetify again after $until."
        } catch {
            Write-Log "Restore failed: $($_.Exception.Message)" 'ERROR'
            Show-Notification 'Spotify was not restored' $_.Exception.Message
        } finally {
            if ($running -and -not (Get-SpotifyProcess $spotify)) { Start-Spotify $spotify }
        }
    } finally { Save-Seen $state }
}

#endregion

#region Keeping Spotify on a supported version

function Get-ShortVersion([string]$Version) { if ($Version -match '^\d+\.\d+\.\d+') { [version]$Matches[0] } }

# Spotify's Windows installers for this PC, newest first.
function Get-SpotifyReleases {
    $arch = switch ($env:PROCESSOR_ARCHITECTURE) { 'AMD64' { 'x64' } 'ARM64' { 'arm64' } default { 'x86' } }
    $list = Invoke-RestMethod -Uri "${SpotifyApi}?platform=windows&arch=$arch&limit=100" -Headers @{ 'User-Agent' = 'StaySpicy' } -TimeoutSec 30
    foreach ($r in $list.releases) {
        $file = $r.artifacts | Where-Object { $_.platform -eq 'windows' -and $_.arch -eq $arch -and $_.format -eq 'exe' } | Select-Object -First 1
        if (-not $file) { continue }
        $url = if ($file.download) { "$($file.download.url)" } else { '' }
        [pscustomobject]@{ Version = $r.version; FullVersion = $r.fullVersion; Url = $url; Sha256 = "$($file.sha256)"; SizeMB = [Math]::Round($file.size / 1MB) }
    }
}

function Select-SpotifyRelease($Releases, [string]$Max) {
    $Releases | Where-Object { $_ -and $_.Url -like 'https://*' -and (Get-ShortVersion $_.Version) -le [version]$Max } |
        Sort-Object { [version]$_.Version } -Descending | Select-Object -First 1
}

# The old installers come from a mirror, so this is what makes them safe to run: Windows confirms the
# file is unmodified since Spotify signed it. The number is Spotify AB's company registration.
function Test-SpotifySigned([string]$Path) {
    $s = Get-AuthenticodeSignature -LiteralPath $Path
    $s.Status -eq 'Valid' -and $s.SignerCertificate.Subject -match '(^|, )CN=Spotify AB(,|$)' -and $s.SignerCertificate.Subject -match 'SERIALNUMBER=556703-7485(,|$)'
}

# Unpacks without installing, so nothing changes until the result has been checked.
function Expand-SpotifyInstaller([string]$Installer, [string]$Dir) {
    $p = Start-Process -FilePath $Installer -ArgumentList "/extract `"$Dir`"" -PassThru
    if (-not $p.WaitForExit(180000)) { $p.Kill(); throw 'The Spotify installer did not finish unpacking.' }
}

function Get-StagedSpotify($Release, [string]$Dir) {
    # Already downloaded and checked, for instance while waiting for music to stop.
    if ((Test-Path -LiteralPath "$Dir\ready.txt") -and (Get-Content -LiteralPath "$Dir\ready.txt") -eq $Release.FullVersion -and (Test-SpotifySigned "$Dir\files\Spotify.exe")) { return "$Dir\files" }
    Remove-Item -LiteralPath $Dir -Recurse -Force -ErrorAction Ignore
    New-Item -ItemType Directory -Path "$Dir\files" -Force | Out-Null
    $setup = "$Dir\SpotifySetup.exe"
    Write-Log "Downloading Spotify $($Release.Version) ($($Release.SizeMB) MB)."
    Save-ReleaseAsset $Release.Url $setup
    if ($Release.Sha256 -and (Get-FileHash -LiteralPath $setup -Algorithm SHA256).Hash -ne $Release.Sha256) { throw 'The Spotify download is damaged (checksum mismatch).' }
    if (-not (Test-SpotifySigned $setup)) { throw 'The Spotify download is not signed by Spotify, so it was not used.' }
    Expand-SpotifyInstaller $setup "$Dir\files"
    $exe = "$Dir\files\Spotify.exe"
    if (-not (Test-Path -LiteralPath $exe) -or (Get-AppsState "$Dir\files\Apps") -ne 'Stock') { throw 'The Spotify installer did not unpack as expected.' }
    if (-not (Test-SpotifySigned $exe)) { throw 'The unpacked Spotify is not signed by Spotify, so it was not used.' }
    $got = (Get-Item -LiteralPath $exe).VersionInfo.FileVersion
    if ($got -ne $Release.Version) { throw "The download contains Spotify $got, expected $($Release.Version)." }
    Remove-Item -LiteralPath $setup -Force
    Set-Content -LiteralPath "$Dir\ready.txt" -Value $Release.FullVersion
    "$Dir\files"
}

# Swaps Spotify's program files and leaves the login, settings and anything unfamiliar alone.
# Moves only, so it can be undone if something is in the way.
function Switch-SpotifyFiles([string]$From, [string]$To, [string]$Aside) {
    New-Item -ItemType Directory -Path $Aside -Force | Out-Null
    $new = @(Get-ChildItem -LiteralPath $From -Force)
    $program = '.exe', '.dll', '.sig', '.pak', '.dat', '.bin', '.json', '.png', '.cfg'
    $old = @(Get-ChildItem -LiteralPath $To -Force | Where-Object {
        $new.Name -contains $_.Name -or 'Apps', 'locales' -contains $_.Name -or (-not $_.PSIsContainer -and $program -contains $_.Extension) })
    $done = New-Object Collections.Stack
    try {
        foreach ($i in $old) { Move-Item -LiteralPath $i.FullName -Destination "$Aside\$($i.Name)"; $done.Push(@("$Aside\$($i.Name)", $i.FullName)) }
        foreach ($i in $new) { Move-Item -LiteralPath $i.FullName -Destination "$To\$($i.Name)"; $done.Push(@("$To\$($i.Name)", $i.FullName)) }
    } catch {
        $why = $_.Exception.Message
        while ($done.Count) { $m = $done.Pop(); Move-Item -LiteralPath $m[0] -Destination $m[1] -Force }
        throw "Spotify's files could not be replaced, so nothing was changed. $why"
    }
}

# Spicetify picks its patches by the version Spotify last ran as.
function Set-PrefsVersion($Spotify, [string]$Version) {
    $line = "app.last-launched-version=`"$Version`""
    $lines = @([IO.File]::ReadAllLines($Spotify.Prefs) | Where-Object { $_ -notmatch '^\s*app\.last-launched-version\s*=' }) + $line
    [IO.File]::WriteAllLines($Spotify.Prefs, [string[]]$lines, (New-Object Text.UTF8Encoding $false))
}

# Spotify saves its updates in this folder before installing them. Locking it pauses updates
# without changing Spotify itself. (Spicetify's own "spotify-updates block" edits Spotify.exe,
# which no longer contains the update address in recent versions.)
function Set-SpotifyUpdatePause([bool]$Paused) {
    $parent = Join-Path $env:LOCALAPPDATA 'Spotify'
    $dir = Join-Path $parent 'Update'
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $icacls = "$env:WINDIR\System32\icacls.exe"
    $ok = $true
    if ($Paused) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        Get-ChildItem -LiteralPath $dir -Force | Remove-Item -Recurse -Force   # an update waiting to be installed
        # Nothing can be added, and the folder can't be deleted or renamed to make a new one. Windows
        # allows that through the parent as well, so it is refused there too; Spotify's other files
        # carry their own permission to be deleted and are not affected.
        $null = & $icacls $dir /deny "*${sid}:(WD,AD,DC,DE)"; $ok = $LASTEXITCODE -eq 0
        $null = & $icacls $parent /deny "*${sid}:(DC)"; $ok = $ok -and $LASTEXITCODE -eq 0
    } else {
        foreach ($path in $parent, $dir) {
            if (Test-Path -LiteralPath $path) { $null = & $icacls $path /remove:d "*$sid"; $ok = $ok -and $LASTEXITCODE -eq 0 }
        }
    }
    if (-not $ok) { throw 'Windows did not accept the change to the Spotify update folder.' }
}

function Clear-SpotifyHold($State, [string]$Why) {
    if (-not $State.HeldSpotify) { return }
    Set-SpotifyUpdatePause $false
    $State.HeldSpotify = $State.BetterSpotify = ''
    Write-Log "Spotify can update itself again: $Why"
}

# Pauses Spotify's updates while its newest version is too new for Spicetify, so a working Spotify
# isn't replaced by one that has to be switched back. Ends the pause once Spicetify has caught up.
function Update-SpotifyHold($State) {
    if ($Preview -or $State.TurnedOff -or -not $State.LatestMaxSpotify) { return }
    try {
        $spotify = Get-Spotify
        if (-not $State.HeldSpotify -and ((Get-Settings).SpotifyVersion -ne 'Supported' -or (Test-SpotifyTooNew $State $spotify))) { return }
        $releases = @(Get-SpotifyReleases)
        $newest = $releases | Select-Object -First 1
        if (-not $newest) { return }
        if ((Get-ShortVersion $newest.Version) -le [version]$State.LatestMaxSpotify) {
            if (-not $State.HeldSpotify) { return }
            Clear-SpotifyHold $State "Spicetify now supports $($newest.Version)."
            Show-Notification 'Spotify updates are back on' "Spicetify now supports the newest Spotify, $($newest.Version)."
            return
        }
        if (-not $State.HeldSpotify) {
            Set-SpotifyUpdatePause $true
            $State.HeldSpotify = $spotify.Version
            Write-Log "Paused Spotify's own updates: Spicetify does not support $($newest.Version) yet."
        }
        $best = Select-SpotifyRelease $releases $State.LatestMaxSpotify
        $State.BetterSpotify = if ($best -and [version]$best.Version -gt [version]$State.HeldSpotify) { $best.Version } else { '' }
    } catch { Write-Host "Could not check for a newer Spotify: $($_.Exception.Message)" }
}

# Closes Spotify if needed, swaps in the unpacked version, pauses updates and applies Spicetify.
function Switch-Spotify($State, $Spotify, [string]$Exe, $Release, [string]$Work) {
    $running = @(Get-SpotifyProcess $Spotify).Count -gt 0
    try {
        if ($running) { Write-Log 'Closing Spotify.'; Stop-Spotify $Spotify }
        Switch-SpotifyFiles "$Work\files" $Spotify.Dir "$Work\previous"
        Remove-Item -LiteralPath $Work -Recurse -Force -ErrorAction Ignore
        Set-PrefsVersion $Spotify $Release.FullVersion
        Write-Log "Switched Spotify from $($Spotify.Version) to $($Release.Version)."
        $State.HeldSpotify = $Release.Version
        $State.AppliedFingerprint = $State.BetterSpotify = $State.SwitchBlockedFor = $State.LastNote = ''
        $State.WaitForSupport = $false
        try { Set-SpotifyUpdatePause $true }
        catch { $State.HeldSpotify = ''; Write-Log "Spotify's updates could not be paused, so it may update itself again. $($_.Exception.Message)" 'WARN' }
        $Spotify = Get-Spotify
        try {
            Invoke-Patch $State $Spotify $Exe
            Show-Notification 'Spicetify is ready' "Spotify is now $(Get-ShortVersion $Release.Version), the newest version Spicetify supports."
        } catch {
            Write-Log $_.Exception.Message 'ERROR'
            Restore-StockSpotify $State $Spotify $Exe
            Show-Notification "Spotify is now $(Get-ShortVersion $Release.Version)" 'Spicetify could not be applied yet. StaySpicy will keep retrying.'
        }
    } finally {
        if ($running -and -not (Get-SpotifyProcess $Spotify)) { Write-Log 'Starting Spotify.'; Start-Spotify $Spotify }
    }
}

# The automatic switch. Returns 'done', 'waiting', or 'skipped' to carry on with the Spotify that is there.
function Invoke-SupportedSpotify($State, $Spotify, [string]$Exe, $Settings, [switch]$Now) {
    $max = $State.LatestMaxSpotify
    $key = "switch|$($Spotify.Version)|$max"
    if (-not $Now -and (Test-BackingOff $State $key)) { return 'skipped' }
    try {
        $release = Select-SpotifyRelease (Get-SpotifyReleases) $max
        if (-not $release -or $release.Version -eq $Spotify.Version) {
            $State.BetterSpotify = ''
            Write-Note $State "No download was found for Spotify $max or older."
            return 'skipped'
        }
        if ($Preview) { Write-Host "Would switch Spotify from $($Spotify.Version) to $($release.Version)."; return 'done' }
        if (-not (Test-SpotifySettled $Spotify)) { $script:Pending = $true; Write-Note $State 'Spotify is being installed or updated; waiting.'; return 'waiting' }
        $work = Join-Path $DataDir 'spotify-download'
        $null = Get-StagedSpotify $release $work   # everything slow happens while Spotify is still open
        if ((Get-SpotifyProcess $Spotify) -and -not (Test-MayClose $State $Spotify $Settings "Spotify $($release.Version) is ready")) { return 'waiting' }
        $null = Switch-Spotify $State $Spotify $Exe $release $work
        Clear-Failure $State $key
        'done'
    } catch {
        Write-Log "Could not switch Spotify: $($_.Exception.Message)" 'ERROR'
        Add-Failure $State $key 'Spotify could not be switched to a supported version.'
        'skipped'
    }
}

# The same, right now because the user asked.
function Invoke-Downgrade {
    $state = Get-State
    $work = Join-Path $DataDir 'spotify-download'
    try {
        $exe = Find-Spicetify
        $spotify = Get-Spotify
        if (-not $exe) { throw 'Spicetify is not installed.' }
        if ($spotify.IsStoreApp -or -not $spotify.Installed -or -not (Test-Path -LiteralPath $spotify.Prefs)) { throw 'This needs Spotify from spotify.com, opened at least once.' }
        Set-LatestRelease $state (Get-LatestRelease)
        $max = $state.LatestMaxSpotify
        if (-not $max) { throw 'Spicetify does not say which Spotify versions it supports.' }
        if (-not (Test-SpotifyTooNew $state $spotify)) {
            Write-Log "Spicetify already supports Spotify $($spotify.Version)."
            Show-Notification 'Nothing to switch' "Spicetify already supports your Spotify, $($spotify.Version)."
            return
        }
        $release = Select-SpotifyRelease (Get-SpotifyReleases) $max
        if (-not $release) { throw "No download was found for Spotify $max or older." }
        if (-not (Confirm-Restore ("Switch Spotify from $($spotify.Version) to $($release.Version)?`n`n" +
            "Spotify will close and reopen. Its own updates, including security fixes, are paused until Spicetify supports the newest version."))) { return }
        $settings = Get-Settings
        $settings.SpotifyVersion = 'Supported'
        Save-Settings $settings
        $null = Get-StagedSpotify $release $work
        $null = Switch-Spotify $state $spotify $exe $release $work
    } catch {
        Write-Log "Could not switch Spotify: $($_.Exception.Message)" 'ERROR'
        Show-Notification 'Spotify was not switched' $_.Exception.Message
    } finally {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction Ignore
        Save-Seen $state
    }
}

function Invoke-AllowSpotifyUpdates {
    $settings = Get-Settings
    $settings.SpotifyVersion = 'Newest'
    Save-Settings $settings
    Remove-Item -LiteralPath (Join-Path $DataDir 'spotify-download') -Recurse -Force -ErrorAction Ignore
    $state = Get-State
    try { Clear-SpotifyHold $state 'you chose the newest version.' } finally { Save-Seen $state }
}

#endregion

#region Updating StaySpicy itself

# The newest published release, or nothing if there is none.
function Get-LatestSelf {
    try { $list = Invoke-RestMethod -Uri $SelfApi -Headers @{ 'User-Agent' = 'StaySpicy' } -TimeoutSec 30 }
    catch [Net.WebException] {
        if ($_.Exception.Response -is [Net.HttpWebResponse] -and [int]$_.Exception.Response.StatusCode -eq 404) { return }
        throw
    }
    $release = $list | ForEach-Object { $_ } | Where-Object { $_.tag_name -match '^v\d+\.\d+\.\d+$' -and -not $_.draft } |
        Sort-Object { [version]$_.tag_name.Substring(1) } -Descending | Select-Object -First 1
    if (-not $release) { return }
    $new = $release.tag_name.Substring(1)
    $asset = $release.assets | Where-Object { $_.name -eq "StaySpicy-$new.zip" } | Select-Object -First 1
    if (-not $asset -or "$($asset.digest)" -notmatch '^sha256:([0-9a-f]{64})$') { throw "Release $new has no download with a checksum." }
    [pscustomobject]@{ Version = $new; Url = $asset.browser_download_url; Sha256 = $Matches[1] }
}

# Installs a newer StaySpicy, if there is one, and returns $true so that the new version takes over.
# The new version installs itself; if that fails, the files from before are put back.
function Update-Self([switch]$Now) {
    if ($SourceScript -ne $InstalledPath -or -not (Get-Settings).UpdateStaySpicy) { return $false }
    $state = Get-State
    if (-not $Now -and -not (Test-Due $state.SelfCheckTicks 1)) { return $false }
    try { $latest = Get-LatestSelf }
    catch { Write-Host "Could not check for a StaySpicy update: $($_.Exception.Message)"; return $false }
    if ($latest -and [version]$latest.Version -gt [version]$Version -and $Preview) { Write-Host "Would update StaySpicy $Version to $($latest.Version)." }
    if ($Preview) { return $false }

    $state.SelfCheckTicks = (Get-Date).AddHours(1).Ticks
    $state.LatestSelf = if ($latest) { $latest.Version } else { '' }
    $work = Join-Path $DataDir 'self-update'
    $key = "self|$($state.LatestSelf)"
    try {
        if (-not $latest -or [version]$latest.Version -le [version]$Version) { return $false }
        if (-not $Now -and (Test-BackingOff $state $key)) { return $false }

        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction Ignore
        New-Item -ItemType Directory -Path "$work\previous" -Force | Out-Null
        Save-ReleaseAsset $latest.Url "$work\StaySpicy.zip"
        if ((Get-FileHash -LiteralPath "$work\StaySpicy.zip" -Algorithm SHA256).Hash -ne $latest.Sha256) { throw 'The download is damaged (checksum mismatch).' }
        Expand-Archive -LiteralPath "$work\StaySpicy.zip" -DestinationPath "$work\new" -Force
        $new = "$work\new\StaySpicy.ps1"
        if (-not (Select-String -LiteralPath $new -Pattern "^\`$Version\s*=\s*'$([regex]::Escape($latest.Version))'" -Quiet)) { throw "The download is not version $($latest.Version)." }

        Write-Log "Updating StaySpicy $Version to $($latest.Version)."
        $files = @($InstalledPath, $WindowPath, (Join-Path $DataDir 'StaySpicy.ico') | Where-Object { Test-Path -LiteralPath $_ })
        Copy-Item -LiteralPath $files -Destination "$work\previous"
        $null = Invoke-Script $new '-Install', '-Updating'
        if ($LASTEXITCODE -ne 0 -or (Get-FileHash -LiteralPath $new).Hash -ne (Get-FileHash -LiteralPath $InstalledPath).Hash) {
            foreach ($f in Get-ChildItem -LiteralPath "$work\previous") {
                $to = Join-Path $DataDir $f.Name
                if ((Test-Path -LiteralPath $to) -and (Get-FileHash -LiteralPath $to).Hash -eq (Get-FileHash -LiteralPath $f.FullName).Hash) { continue }
                if ($to -eq $WindowPath) { Move-WindowAside }
                Copy-Item -LiteralPath $f.FullName -Destination $to -Force
            }
            throw 'The new version could not be installed, so the current one was kept.'
        }
        Clear-Failure $state $key
        return $true
    } catch {
        Write-Log "StaySpicy was not updated: $($_.Exception.Message)" 'ERROR'
        Add-Failure $state $key ''   # nothing the user has to know about
        return $false
    } finally {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction Ignore
        Save-State $state
    }
}

function Invoke-Script([string]$Path, [string[]]$Switches) {
    & "$env:WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $Path @Switches
}

#endregion

#region Install, uninstall, status

# conhost --headless keeps a console window from flashing up.
function Get-HeadlessArguments([string]$Script, [string]$Switch) {
    '--headless "{0}\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{1}" -{2}' -f $env:WINDIR, $Script, $Switch
}

function New-UpdaterTask([string]$Script, [int]$Minutes = 360) {
    $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $action = New-ScheduledTaskAction -Execute "$env:WINDIR\System32\conhost.exe" -Argument (Get-HeadlessArguments $Script 'KeepTrying')
    $atLogon = New-ScheduledTaskTrigger -AtLogOn -User $user
    $atLogon.Delay = 'PT1M'   # let the network and Spotify start first
    $repeat = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes $Minutes)
    $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
    $set = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
        -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Days 1)
    New-ScheduledTask -Action $action -Trigger $repeat, $atLogon -Principal $principal -Settings $set `
        -Description 'Updates Spicetify and re-applies it after Spotify updates.'
}

function Join-PathList([string]$List, [string]$Dir) {
    if (@($List -split ';' | ForEach-Object { $_.TrimEnd('\') }) -contains $Dir) { return $List }
    (@($List.TrimEnd(';'), $Dir) | Where-Object { $_ }) -join ';'
}

# Makes the "spicetify" command work in new terminals. Reads the raw value, so entries such as
# %USERPROFILE%\bin are kept as they are.
function Add-ToUserPath([string]$Dir) {
    $old = (Get-Item -LiteralPath 'HKCU:\Environment').GetValue('Path', '', 'DoNotExpandEnvironmentNames')
    $new = Join-PathList $old $Dir
    if ($new -eq $old) { return }
    Set-ItemProperty -LiteralPath 'HKCU:\Environment' -Name Path -Value $new -Type ExpandString
    [Environment]::SetEnvironmentVariable('StaySpicyRefresh', $null, 'User')   # tells Windows that variables changed
}

# Same place and layout as Spicetify's own installer.
function Install-Spicetify {
    Write-Log 'Spicetify is not installed; installing it.'
    $state = Get-State
    Set-LatestRelease $state (Get-LatestRelease)
    $staged = Get-StagedRelease $state
    $target = Join-Path $env:LOCALAPPDATA 'spicetify'
    New-Item -ItemType Directory -Path $target -Force | Out-Null
    # The exe goes last: without it, an interrupted copy still counts as "not installed".
    Copy-Item -Path (Join-Path $staged '*') -Destination $target -Recurse -Force -Exclude 'spicetify.exe'
    Copy-Item -LiteralPath (Join-Path $staged 'spicetify.exe') -Destination $target -Force
    Add-ToUserPath $target
    Remove-Item -LiteralPath (Join-Path $DataDir 'staging') -Recurse -Force -ErrorAction Ignore
    Save-State $state
    Write-Log "Installed Spicetify $($state.LatestVersion)."
}

# An open window can't be overwritten or deleted, but it can be moved aside.
function Move-WindowAside {
    Remove-Item -Path "$WindowPath.old*" -Force -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $WindowPath) { Move-Item -LiteralPath $WindowPath -Destination "$WindowPath.old$((Get-Date).Ticks)" }
}

# Copies the window next to the script and adds it to the Start menu.
function Install-Window([string]$From) {
    $exe = Join-Path $From 'StaySpicy.exe'
    if ($From -eq $DataDir -or -not (Test-Path -LiteralPath $exe)) { return }
    Move-WindowAside
    Copy-Item -LiteralPath $exe -Destination $WindowPath -Force
    Unblock-File -LiteralPath $WindowPath
    $icon = Join-Path $DataDir 'StaySpicy.ico'
    Copy-Item -LiteralPath (Join-Path $From 'StaySpicy.ico') -Destination $icon -Force
    New-Item -ItemType Directory -Path (Split-Path -Parent $ShortcutPath) -Force | Out-Null
    $link = (New-Object -ComObject WScript.Shell).CreateShortcut($ShortcutPath)
    $link.TargetPath = $WindowPath
    $link.IconLocation = $icon
    $link.Description = 'StaySpicy status and settings'
    $link.Save()
}

function Install-Updater {
    New-Item -ItemType Directory -Path $DataDir -Force | Out-Null
    if (-not (Find-Spicetify)) {
        try { Install-Spicetify } catch { throw "Spicetify could not be installed: $($_.Exception.Message)" }
    }
    $script = $InstalledPath
    # An older copy may be waiting to retry. During an update that copy is the one running this.
    if (-not $Updating) { Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue }
    if ($SourceScript -ne $script) { Copy-Item -LiteralPath $SourceScript -Destination $script -Force }
    Unblock-File -LiteralPath $script
    Install-Window (Split-Path -Parent $SourceScript)
    $settings = Get-Settings   # existing choices, plus defaults for anything new
    Save-Settings $settings
    $hours = [Math]::Max(0.25, [Math]::Min(24, [double]$settings.CheckEveryHours))
    New-Item -Path $ToastKey -Force | Out-Null   # gives notifications the right name
    Set-ItemProperty -LiteralPath $ToastKey -Name DisplayName -Value $AppName
    # Lets the notification's Restore button start this script. It never uses the link's contents.
    New-Item -Path "$ProtocolKey\shell\open\command" -Force | Out-Null
    Set-ItemProperty -LiteralPath $ProtocolKey -Name '(default)' -Value "URL:$AppName"
    Set-ItemProperty -LiteralPath $ProtocolKey -Name 'URL Protocol' -Value ''
    Set-ItemProperty -LiteralPath "$ProtocolKey\shell\open\command" -Name '(default)' -Value (
        "`"$env:WINDIR\System32\conhost.exe`" " + (Get-HeadlessArguments $script 'Restore'))
    Register-ScheduledTask -TaskName $TaskName -InputObject (New-UpdaterTask $script ($hours * 60)) -Force | Out-Null
    Write-Log "Installed version $Version. Checking at logon and every $hours hour(s)."
}

function Uninstall-Updater {
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    }
    Clear-SpotifyHold (Get-State) 'StaySpicy is being removed.'
    Get-Process StaySpicy -ErrorAction SilentlyContinue | Where-Object { $_.Path -like "$WindowPath*" } | ForEach-Object { $_.Kill(); $_.WaitForExit() }
    if (Test-Path -LiteralPath $ShortcutPath) { Remove-Item -LiteralPath $ShortcutPath -Force }
    foreach ($key in $ToastKey, $ProtocolKey) { if (Test-Path -LiteralPath $key) { Remove-Item -LiteralPath $key -Recurse -Force } }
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
        'Last check'     = $(if ($state.LastCheckTicks) { [datetime][long]$state.LastCheckTicks } else { 'never' })
        'Spicetify'      = $(if ($exe) { "$(Get-SpicetifyVersion $exe)  ($exe)" } else { 'not found' })
        'Latest release' = $(if ($state.LatestVersion) { $state.LatestVersion } else { 'not checked yet' })
        'Spotify'        = $(if ($spotify.Installed) { "$($spotify.Version), $(Get-AppsState $spotify.Apps)" } else { 'not found' })
        'Supported'      = $(if (-not $state.LatestMaxSpotify) { 'not checked yet' } elseif (Test-SpotifyTooNew $state $spotify) { "up to Spotify $($state.LatestMaxSpotify); yours is newer" } else { 'yes' })
        'Turned off'     = [bool]$state.TurnedOff
        'Spotify updates' = $(if ($state.HeldSpotify) { "paused at $($state.HeldSpotify)" } else { 'on' })
        'Log file'       = $LogPath
    } | Format-List | Out-Host
    if (Test-Path -LiteralPath $LogPath) { Get-Content -LiteralPath $LogPath -Tail 15 | Out-Host }
}

#endregion

function Test-Elevated {
    ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# Only one copy works at a time.
function Invoke-Locked([int]$WaitMs, [scriptblock]$Action) {
    $mutex = New-Object Threading.Mutex $false, "Local\$AppName"
    $owned = $false
    try { $owned = $mutex.WaitOne($WaitMs) } catch [Threading.AbandonedMutexException] { $owned = $true }
    if (-not $owned) {
        # A scheduled check looks again later, but someone who asked for something has to know.
        $script:Pending = $true
        if ($WaitMs) { throw 'StaySpicy is busy with something else. Try again in a few minutes.' }
        return
    }
    try { & $Action } finally { $mutex.ReleaseMutex() }
}

# A check someone asked for ends when its window closes, so if work is left waiting, let the
# scheduled task finish it.
function Start-WaitingWork {
    if ($script:Pending -and -not $Preview) { Start-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue }
}

function Wait-BeforeRetry { Start-Sleep -Seconds ($RetryMinutes * 60) }

# Checks are hours apart, so when something has to wait (music playing, no network yet) stay
# around until it is done. The lock is free in between, so other commands still work.
function Start-PatientCheck {
    while ($true) {
        $script:Pending = $false
        if ((Invoke-Locked 0 { Update-Self }) -eq $true) { $null = Invoke-Script $InstalledPath '-KeepTrying'; return }
        Invoke-Locked 0 { Invoke-Updater }
        if (-not $script:Pending) { return }
        Wait-BeforeRetry
        if (-not (Test-Path -LiteralPath $InstalledPath)) { return }   # uninstalled meanwhile
    }
}

# Dot-sourcing loads the functions without running anything (used by the tests).
if ($MyInvocation.InvocationName -eq '.') { return }

try {
    if ($Status) { Show-Status; exit 0 }
    # Spicetify refuses to run elevated: files it writes that way leave Spotify with a black window.
    if (Test-Elevated) { throw 'Do not run this as administrator. Use a normal PowerShell window.' }

    if ($Uninstall) { Invoke-Locked 120000 { Uninstall-Updater } }
    elseif ($Install -and $Updating) { Install-Updater }   # the version before this one holds the lock
    elseif ($Install) { Invoke-Locked 120000 { Install-Updater; Invoke-Updater -Now }; Start-WaitingWork }
    elseif ($Restore) { Invoke-Locked 120000 { Invoke-Restore } }
    elseif ($TurnOff) { Invoke-Locked 120000 { Invoke-Restore -ForGood } }
    elseif ($Apply) { Invoke-Locked 120000 { Invoke-Updater -Now -Apply }; Start-WaitingWork }
    elseif ($Downgrade) { Invoke-Locked 120000 { Invoke-Downgrade } }
    elseif ($AllowSpotifyUpdates) { Invoke-Locked 120000 { Invoke-AllowSpotifyUpdates } }
    elseif ($KeepTrying) { Start-PatientCheck }
    else {
        $wait = if ($Now) { 120000 } else { 0 }
        if (($Now -or $Preview) -and (Invoke-Locked $wait { Update-Self -Now }) -eq $true) {
            $null = Invoke-Script $InstalledPath (@('-Now') + @(if ($RestartNow) { '-RestartNow' }))
            exit $LASTEXITCODE
        }
        Invoke-Locked $wait { Invoke-Updater -Now:($Now -or $Preview) }
        if ($Now) { Start-WaitingWork }
    }
    exit 0
} catch {
    if ($Install -or $Uninstall) { Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red }
    else { Write-Log "$($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))" 'ERROR' }
    exit 1
}
