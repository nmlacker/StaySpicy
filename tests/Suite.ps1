# Runs the numbered test groups given in -Group. Use Run-Tests.ps1 to run everything.
# Stand-in Spicetify and Spotify programs are compiled into a temporary profile, so the
# real ones are never touched.
param([Parameter(Mandatory)][string]$Script, [Parameter(Mandatory)][int[]]$Group)
$ErrorActionPreference = 'Stop'
$root = Join-Path ([IO.Path]::GetTempPath()) ("stayspicy-test-" + [guid]::NewGuid().ToString('N').Substring(0,6) + " spáce")
New-Item -ItemType Directory $root | Out-Null
$env:LOCALAPPDATA = "$root\Local"; $env:APPDATA = "$root\Roaming"
$env:SPICETIFY_CONFIG = $null; $env:SPICETIFY_STATE = $null
$env:PATH = "$env:WINDIR\System32;$env:WINDIR;$env:WINDIR\System32\WindowsPowerShell\v1.0"
$live = "$env:LOCALAPPDATA\spicetify"; $spot = "$env:APPDATA\Spotify"; $cfg = "$env:APPDATA\spicetify\config-xpui.ini"
$bin = "$root\bin"; New-Item -ItemType Directory $bin | Out-Null
$csc = "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\csc.exe"

$fake = @'
using System; using System.IO; using System.Linq; using System.Text;
class P {
  const string V = "@V@";
  static string A = Environment.GetEnvironmentVariable("APPDATA");
  static string Cfg = Path.Combine(A, @"spicetify\config-xpui.ini"), Bak = Path.Combine(A, @"spicetify\Backup"), Apps = Path.Combine(A, @"Spotify\Apps");
  static string Get(string k){ foreach (var l in File.ReadAllLines(Cfg)) { var i = l.IndexOf('='); if (i>0 && l.Substring(0,i).Trim()==k) return l.Substring(i+1).Trim(); } return ""; }
  static void Set(string k,string v){ var ls = File.ReadAllLines(Cfg).Select(l => { var i=l.IndexOf('='); return i>0 && l.Substring(0,i).Trim()==k ? k.PadRight(8)+"= "+v : l; }); File.WriteAllLines(Cfg, ls.ToArray(), new UTF8Encoding(false)); }
  static string Prefs(){ foreach (var l in File.ReadAllLines(Path.Combine(A,@"Spotify\prefs"))) if (l.StartsWith("app.last-launched-version=")) return l.Split('=')[1].Trim('"'); return ""; }
  static bool Spa(string d){ return Directory.GetFiles(d,"*.spa").Length>0; }
  static bool Backupable(){ return Spa(Apps); }
  static void Die(string m){ Console.WriteLine("\x1B[31merror\x1B[0m "+m); Environment.Exit(1); }
  static void CheckStates(){ if(!Spa(Bak)) Die("You haven't backed up"); if (Get("version")!=Prefs()) Die("Spotify version and backup version are mismatched."); }
  static void Main(string[] a) {
    if (a.Contains("-v")) { Console.WriteLine(V); return; }
    Directory.CreateDirectory(Bak);
    File.AppendAllText(Path.Combine(A,"calls.txt"), V+": "+string.Join(" ",a)+"\r\n");
    if (!a.Contains("-n")) Die("TEST: called without -n");
    string fail = Environment.GetEnvironmentVariable("FAKE_FAIL") ?? "";
    foreach (var c in a.Where(x=>x[0]!='-')) {
      Console.Error.Write("\r- Working on "+c);
      if (c=="restore") { CheckStates(); Directory.Delete(Apps,true); Directory.CreateDirectory(Apps); foreach (var f in Directory.GetFiles(Bak,"*.spa")) File.Copy(f, Path.Combine(Apps,Path.GetFileName(f))); }
      else if (c=="backup") { if (Spa(Bak) && !Backupable()) Die("cannot be backed up again"); foreach (var f in Directory.GetFiles(Bak)) File.Delete(f); if(!Backupable()) Die("Reinstall Spotify"); foreach (var f in Directory.GetFiles(Apps,"*.spa")) File.Copy(f, Path.Combine(Bak,Path.GetFileName(f))); Set("version",Prefs()); Set("with",V); }
      else if (c=="apply") { CheckStates(); if (Get("with")!=V) Die("Preprocessed data is outdated"); Directory.Delete(Apps,true); Directory.CreateDirectory(Apps); Directory.CreateDirectory(Path.Combine(Apps,"xpui")); if (fail==V||fail=="all") Die("Cannot find symbol"); File.WriteAllText(Path.Combine(Apps,@"xpui\patched.txt"),V); }
      else Die("bad command "+c);
    }
    Console.WriteLine("\x1B[32msuccess\x1B[0m done");
  }
}
'@
function Build-Spicetify($ver, $dir) {
  New-Item -ItemType Directory "$dir\Themes","$dir\jsHelper" -Force | Out-Null
  $src = "$bin\s.cs"; $fake.Replace('@V@',$ver) | Set-Content $src -Encoding UTF8
  & $csc /nologo "/out:$dir\spicetify.exe" $src | Out-Host
  Set-Content "$dir\jsHelper\wrapper.js" "wrapper $ver"
}
function Build-Spotify($ver, $out) {
  @"
using System; using System.IO; using System.Windows.Forms;
[assembly: System.Reflection.AssemblyFileVersion("$ver")]
// Off-screen and never activated, so running the tests doesn't disturb whoever is at the PC.
class W : Form { protected override bool ShowWithoutActivation { get { return true; } } protected override CreateParams CreateParams { get { var c = base.CreateParams; c.ExStyle |= 0x08000000; return c; } } }
class S { [STAThread] static void Main(){ var t = Path.Combine(AppDomain.CurrentDomain.BaseDirectory,"title.txt"); var f = new W(); f.StartPosition = FormStartPosition.Manual; f.Location = new System.Drawing.Point(-30000, -30000); f.Text = File.Exists(t) ? File.ReadAllText(t).Trim() : "Spotify Premium"; f.Width=260; f.Height=80; Application.Run(f);} }
"@ | Set-Content "$bin\p.cs" -Encoding UTF8
  & $csc /nologo /target:winexe "/out:$out" "$bin\p.cs" | Out-Host
}
Build-Spicetify '2.46.5' "$bin\old"; Build-Spicetify '2.46.7' "$bin\new"
Build-Spotify '1.3.8.100' "$bin\Spotify1.exe"; Build-Spotify '1.3.9.200' "$bin\Spotify2.exe"
Compress-Archive "$bin\new\*" "$bin\new.zip"
$goodHash = (Get-FileHash "$bin\new.zip").Hash.ToLower()

. $Script
if ((Get-Command Get-LatestRelease).ScriptBlock.File -ne $Script) { throw 'functions not loaded' }
$script:offer = '2.46.5'; $script:hash = $goodHash; $script:apiDown = $false; $script:downloads = 0
function Get-LatestRelease { if ($script:apiDown) { throw 'offline' }; [pscustomobject]@{Version=$script:offer;Url='x';Sha256=$script:hash;MaxSpotify=$script:max} }
# Never read the real media controls or pop up real notifications while testing.
function Get-MediaState { $script:media }
function Show-Notification($Title, $Text, [switch]$OfferRestore) { $script:toasts += "$Title | $Text$(if ($OfferRestore) { ' [Restore]' })" }
# Never show the real question either.
function Confirm-Restore($Text) { $script:asked = $Text; $script:answer }
$script:media = 'Unknown'; $script:max = ''; $script:toasts = @()
function Save-ReleaseAsset($Url,$OutFile) { $script:downloads++; Copy-Item "$bin\new.zip" $OutFile }

function Set-Prefs($v) { Set-Content "$spot\prefs" "language=`"en`"`r`napp.last-launched-version=`"$v`"" -Encoding ASCII }
function Stop-Fake { Get-Process Spotify -ea Ignore | ? { $_.Path -like "$root\*" } | Stop-Process -Force; Start-Sleep -Milliseconds 400 }
function Start-Fake($title) { Set-Content "$spot\title.txt" $title -Encoding UTF8; Start-Process "$spot\Spotify.exe"; Start-Sleep -Milliseconds 1500 }
function Reset {
  Stop-Fake; $env:FAKE_FAIL = $null
  Remove-Item $env:LOCALAPPDATA,$env:APPDATA -Recurse -Force -ea Ignore
  New-Item -ItemType Directory $live,"$spot\Apps","$env:APPDATA\spicetify\Backup" -Force | Out-Null
  Copy-Item "$bin\old\*" $live -Recurse; New-Item -ItemType Directory "$live\Themes\Mine" -Force | Out-Null; Set-Content "$live\Themes\Mine\user.css" 'mine'
  Copy-Item "$bin\Spotify1.exe" "$spot\Spotify.exe"; Set-Content "$spot\Apps\xpui.spa" 'v1'; Set-Prefs '1.3.8.100.gabc'
  [IO.File]::WriteAllLines($cfg, [string[]]@('[Setting]',"spotify_path = `$APPDATA\Spotify","prefs_path   = $spot\prefs",'current_theme = Mine','version = decoy','','; DO NOT CHANGE!','[Backup]','with    = ','version = '), (New-Object Text.UTF8Encoding $false))
  # decoy key must survive label edits; the fake reads the last section only
  (Get-Content $cfg) -ne 'version = decoy' | Set-Content $cfg -Encoding UTF8
  [IO.File]::WriteAllLines($cfg, [IO.File]::ReadAllLines($cfg), (New-Object Text.UTF8Encoding $false))
  $script:offer = '2.46.5'; $script:hash = $goodHash; $script:apiDown = $false; $script:downloads = 0; $script:media = 'Unknown'; $script:max = ''; $script:toasts = @()
}
function Update-SpotifyFake { Copy-Item "$bin\Spotify2.exe" "$spot\Spotify.exe" -Force; (Get-Item "$spot\Spotify.exe").LastWriteTime = Get-Date; Set-Content "$spot\Apps\xpui.spa" 'v2' }
function Run([switch]$Now) { Invoke-Updater -Now:$Now 6>$null }
function Skip-Hours($h) { $s = Get-State; $t=[TimeSpan]::FromHours($h).Ticks; $s.NextCheckTicks -= $t; $s.PrefsWaitTicks -= $t; foreach($f in $s.Failures){$f.RetryTicks -= $t}; Save-State $s }
function Calls { if (Test-Path "$env:APPDATA\calls.txt") { @(Get-Content "$env:APPDATA\calls.txt") } else { @() } }
function Patched { if (Test-Path "$spot\Apps\xpui\patched.txt") { Get-Content "$spot\Apps\xpui\patched.txt" } else { 'no' } }
$script:bad = 0
function Check($name,$cond) { if ($cond) { "  ok    $name" } else { $script:bad++; "  FAIL  $name"; if(Test-Path $LogPath){Get-Content $LogPath -Tail 8 | % {"          $_"}} } }
function Live { Get-SpicetifyVersion "$live\spicetify.exe" }

try {
if ($Group -contains 1) {
'1. First run on unpatched Spotify; then idle runs do nothing'
Reset; Run
Check 'patched' ((Patched) -eq '2.46.5'); $n=@(Calls).Count; $len=(Get-Item $LogPath).Length; Run; Run
Check 'no repeat work' (@(Calls).Count -eq $n)
Check 'no log noise' ((Get-Item $LogPath).Length -eq $len)
}

if ($Group -contains 2) {
'2. Spotify updates itself (prefs current)'
Update-SpotifyFake; Set-Prefs '1.3.9.200.gdef'; Run
Check 're-applied' ((Patched) -eq '2.46.5' -and (Get-AppsState "$spot\Apps") -eq 'Applied')
Check 'backup is new build' ((Get-Content "$env:APPDATA\spicetify\Backup\xpui.spa") -eq 'v2')
}

if ($Group -contains 3) {
'3. New Spicetify release'
$script:offer='2.46.7'; Run
Check 'respects check interval' ((Live) -eq '2.46.5'); Skip-Hours 7; Run
Check 'cli updated' ((Live) -eq '2.46.7')
Check 're-applied with new' ((Patched) -eq '2.46.7')
Check 'helper file updated' ((Get-Content "$live\jsHelper\wrapper.js") -eq 'wrapper 2.46.7')
Check 'user theme kept' ((Get-Content "$live\Themes\Mine\user.css") -eq 'mine')
Check 'temp files cleaned' (-not (Test-Path "$DataDir\staging") -and -not (Test-Path "$DataDir\rollback") -and -not (Test-Path "$live\spicetify.exe.new"))
}

if ($Group -contains 4) {
'4. Patched before first launch: prefs lag, then label repair on next update'
Reset; Run; Update-SpotifyFake; $n=@(Calls).Count; Run
Check 'waits for first launch' (@(Calls).Count -eq $n); Skip-Hours 1; Run
Check 'patches after grace period' ((Patched) -eq '2.46.5'); Set-Prefs '1.3.9.200.gdef'; $script:offer='2.46.7'; Skip-Hours 7; Run
Check 'update works despite stale label' ((Live) -eq '2.46.7' -and (Patched) -eq '2.46.7')
Check 'config still intact' ((Get-IniValue $cfg 'Setting' 'current_theme') -eq 'Mine' -and (Get-IniValue $cfg 'Backup' 'version') -eq '1.3.9.200.gdef')
}

if ($Group -contains 5) {
'5. Deliberate "spicetify restore" is respected'
Reset; Run; & "$live\spicetify.exe" -n restore | Out-Null; $n=@(Calls).Count; Run
Check 'left stock' ((Patched) -eq 'no' -and @(Calls).Count -eq $n)
$script:offer='2.46.7'; Skip-Hours 7; Run
Check 'cli still updated, Spotify left stock' ((Live) -eq '2.46.7' -and (Patched) -eq 'no')
Update-SpotifyFake
}

if ($Group -contains 6) {
'6. Bad checksum'
Reset; Run; $script:offer='2.46.7'; $script:hash='0'*64; Skip-Hours 7; Run
Check 'refused' ((Live) -eq '2.46.5' -and (Patched) -eq '2.46.5')
$d=$script:downloads; Run
Check 'backs off' ($script:downloads -eq $d); $script:hash=$goodHash; Skip-Hours 7; Run
Check 'recovers later' ((Live) -eq '2.46.7')
}

if ($Group -contains 7) {
'7. New release cannot patch: rolls back'
Reset; Run; $script:offer='2.46.7'; $env:FAKE_FAIL='2.46.7'; Skip-Hours 7; Run
Check 'old cli back' ((Live) -eq '2.46.5')
Check 'old helper back' ((Get-Content "$live\jsHelper\wrapper.js") -eq 'wrapper 2.46.5')
Check 'Spotify patched by old' ((Patched) -eq '2.46.5')
$n=@(Calls).Count; Run
Check 'no retry loop' (@(Calls).Count -eq $n); $env:FAKE_FAIL=$null; Skip-Hours 2; Run
Check 'succeeds on later retry' ((Live) -eq '2.46.7' -and (Patched) -eq '2.46.7')
}

if ($Group -contains 8) {
'8. New Spotify cannot be patched yet: left stock and usable, retried'
Reset; Run; Update-SpotifyFake; Set-Prefs '1.3.9.200.gdef'; $env:FAKE_FAIL='all'; Run
Check 'back to stock' ((Get-AppsState "$spot\Apps") -eq 'Stock')
$n=@(Calls).Count; Run
Check 'no retry loop' (@(Calls).Count -eq $n); $env:FAKE_FAIL=$null; Skip-Hours 2; Run
Check 'retried and patched' ((Patched) -eq '2.46.5')
Reset; Run; Update-SpotifyFake; Set-Prefs '1.3.9.200.gdef'; $env:FAKE_FAIL='2.46.5'; Run; $script:offer='2.46.7'; Skip-Hours 7; Run
Check 'newer Spicetify fixes it' ((Live) -eq '2.46.7' -and (Patched) -eq '2.46.7')
}

if ($Group -contains 9) {
'9. Offline'
Reset; $script:apiDown=$true; Run
Check 'still patches' ((Patched) -eq '2.46.5')
}

if ($Group -contains 10) {
'10. Spicetify upgraded by something else'
Reset; Run; Copy-Item "$bin\new\*" $live -Recurse -Force; $script:offer='2.46.7'; Run
Check 're-applied' ((Patched) -eq '2.46.7')
}

if ($Group -contains 11) {
'11. Real process: playing, tray, paused'
Reset; Run; Update-SpotifyFake; Set-Prefs '1.3.9.200.gdef'; Start-Fake 'Artist - Song'; $id=(Get-SpotifyProcess (Get-Spotify)).Id
Run
Check 'not interrupted while playing' ((Patched) -eq '2.46.5' -and (Get-AppsState "$spot\Apps") -eq 'Mixed' -and (Get-Process -Id $id -ea Ignore))
Stop-Fake; Start-Fake 'Spotify Premium'; $id=(Get-SpotifyProcess (Get-Spotify)).Id; Run; Start-Sleep 2
$p=@(Get-SpotifyProcess (Get-Spotify))
Check 'paused: patched' ((Get-AppsState "$spot\Apps") -eq 'Applied')
Check 'paused: restarted' ($p.Count -eq 1 -and $p[0].Id -ne $id)
Stop-Fake; Reset; Run; Update-SpotifyFake; Set-Prefs '1.3.9.200.gdef'; Set-Content $SettingsPath '{"WhenSpotifyIsRunning":"WaitUntilClosed"}'; Start-Fake 'Spotify Free'; Run
Check 'WaitUntilClosed honoured' ((Get-AppsState "$spot\Apps") -eq 'Mixed'); Stop-Fake; Run
Check 'patched once closed, not reopened' ((Get-AppsState "$spot\Apps") -eq 'Applied' -and -not (Get-SpotifyProcess (Get-Spotify)))
}

if ($Group -contains 12) {
'12. Damaged inputs'
Reset; Run; Set-Content $StatePath '{broken'; Run
Check 'corrupt state survives' ((Patched) -eq '2.46.5')
Check 'state rewritten' ([bool](Get-Content $StatePath -Raw | ConvertFrom-Json))
Remove-Item $live -Recurse -Force; Run
Check 'no Spicetify: quiet exit' $true
}

if ($Group -contains 13) {
'13. Task definition (validated by Task Scheduler, not registered)'
$svc = New-Object -ComObject Schedule.Service; $svc.Connect()
$task = New-UpdaterTask "$DataDir\StaySpicy.ps1"
$a=$task.Actions[0]; "  $($a.Execute) $($a.Arguments)"; "  repeat $($task.Triggers[0].Repetition.Interval) duration '$($task.Triggers[0].Repetition.Duration)'"
$x = @"
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task"><Triggers><TimeTrigger><Repetition><Interval>$($task.Triggers[0].Repetition.Interval)</Interval></Repetition><StartBoundary>$($task.Triggers[0].StartBoundary)</StartBoundary></TimeTrigger></Triggers><Principals><Principal id="Author"><UserId>$([Security.SecurityElement]::Escape($task.Principal.UserId))</UserId><LogonType>InteractiveToken</LogonType></Principal></Principals><Settings><MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy><ExecutionTimeLimit>$($task.Settings.ExecutionTimeLimit)</ExecutionTimeLimit></Settings><Actions><Exec><Command>$($a.Execute)</Command><Arguments>$([Security.SecurityElement]::Escape($a.Arguments))</Arguments></Exec></Actions></Task>
"@
$ok=$true; try { $null = $svc.GetFolder('\').RegisterTask('StaySpicy-validate', $x, 1, $null, $null, 3) } catch { $ok=$false; "  $_" }
Check 'accepted without admin' $ok
}

if ($Group -contains 14) {
'14. The exact scheduled command, run for real'
Reset; New-Item -ItemType Directory $DataDir -Force | Out-Null; Copy-Item $Script "$DataDir\StaySpicy.ps1"
$s=Get-State; $s.NextCheckTicks=(Get-Date).AddDays(1).Ticks; Save-State $s; Set-Content $SettingsPath '{"Notifications":false}'
$p=Start-Process $a.Execute $a.Arguments -PassThru; $null=$p.Handle; $done=$p.WaitForExit(60000); Start-Sleep 1
Check 'headless run patched Spotify' ($done -and (Patched) -eq '2.46.5'); "  exit code $($p.ExitCode)"
}
if ($Group -contains 15) {
'15. Spotify hidden in the tray'
Reset; Run; Update-SpotifyFake; Set-Prefs '1.3.9.200.gdef'; Start-Fake ''; Run
Check 'nothing to read: waits' ((Get-AppsState "$spot\Apps") -eq 'Mixed')
$script:media = 'Playing'; Run
Check 'playing in tray: waits' ((Get-AppsState "$spot\Apps") -eq 'Mixed')
$script:media = 'Paused'; Run
Check 'paused in tray: patched' ((Get-AppsState "$spot\Apps") -eq 'Applied')
Start-Sleep 2   # Explorer reopens it a moment later
Stop-Fake; Update-SpotifyFake; $script:media = 'Playing'; Start-Fake 'Spotify Premium'; Run
Check 'media controls overrule an idle title' ((Get-AppsState "$spot\Apps") -eq 'Mixed')
}

if ($Group -contains 16) {
'16. Spotify newer than Spicetify supports'
Reset; $script:max = '1.3.8'; Run
Check 'same version, extra build number: supported' ((Get-Content $LogPath -Raw) -notmatch 'newer than')
Update-SpotifyFake; Set-Prefs '1.3.9.200.gdef'; Run; Run
Check 'default: patched' ((Get-AppsState "$spot\Apps") -eq 'Applied')
Check 'warned once' (@(Select-String -Path $LogPath -Pattern 'newer than').Count -eq 1)
Check 'notification says how to undo' ($script:toasts[-1] -match '\[Restore\]')
Reset; Run; Set-Content $SettingsPath '{"WhenSpotifyIsTooNew":"WaitForSupport"}'; Update-SpotifyFake; Set-Prefs '1.3.9.200.gdef'; $script:max = '1.3.8'; Skip-Hours 7; Run; Run
Check 'WaitForSupport: left alone' ((Get-AppsState "$spot\Apps") -eq 'Mixed')
$script:offer = '2.46.7'; $script:max = '1.3.9'; Skip-Hours 7; Run
Check 'patched once supported' ((Live) -eq '2.46.7' -and (Patched) -eq '2.46.7')
}

if ($Group -contains 17) {
'17. Notifications, preview, update switch'
Reset; Run
Check 'notified once when applied' ($script:toasts.Count -eq 1)
Run; Check 'quiet when nothing happens' ($script:toasts.Count -eq 1)
$script:offer = '2.46.7'; $env:FAKE_FAIL = '2.46.7'; $script:toasts = @(); Skip-Hours 7; Run
$first = @($script:toasts -match 'did not work').Count; Skip-Hours 2; Run
Check 'failure notified once, not every retry' ($first -eq 1 -and @($script:toasts -match 'did not work').Count -eq 1)
Reset; Run; Set-Content $SettingsPath '{"UpdateSpicetify":false}'; $script:offer = '2.46.7'; Skip-Hours 7; Run
Check 'UpdateSpicetify off: not updated' ((Live) -eq '2.46.5')
Set-Content $SettingsPath '{}'; $state = Get-Content $StatePath -Raw; $log = Get-Content $LogPath -Raw; $calls = @(Calls).Count
$Preview = $true; $said = Invoke-Updater -Now 6>&1 | Out-String; $Preview = $false
Check 'preview says what it would do' ($said -match 'Would update Spicetify 2.46.5 to 2.46.7')
Check 'preview changes nothing' ((Live) -eq '2.46.5' -and @(Calls).Count -eq $calls -and $script:downloads -eq 0 -and (Get-Content $StatePath -Raw) -eq $state -and (Get-Content $LogPath -Raw) -eq $log)
}
if ($Group -contains 18) {
'18. One-line install, real scheduled task, uninstall (as "StaySpicyTest", with a temporary profile)'
Reset
$testTask = 'StaySpicyTest'; $home2 = "$env:LOCALAPPDATA\StaySpicyTest"; $key = 'HKCU:\Software\Classes\AppUserModelId\StaySpicyTest'
# Same script, but with its own names and locked to the temporary profile, offline.
$text = [IO.File]::ReadAllText($Script)
foreach ($pair in @(
  @("= 'StaySpicy'      #", "= 'StaySpicyTest' #"), @("`$TaskName       = 'StaySpicy'", "`$TaskName       = 'StaySpicyTest'"),
  @("'https://api.github.com/repos/spicetify/cli/releases/latest'", "'http://127.0.0.1:9/'"),
  @('Set-StrictMode -Version 2', "`$env:LOCALAPPDATA = '$env:LOCALAPPDATA'; `$env:APPDATA = '$env:APPDATA'`r`nSet-StrictMode -Version 2"))) {
  if (-not $text.Contains($pair[0])) { throw "test cannot find: $($pair[0])" }
  $text = $text.Replace($pair[0], $pair[1])
}
New-Item -ItemType Directory "$root\pkg", $home2 -Force | Out-Null
[IO.File]::WriteAllText("$root\pkg\StaySpicy.ps1", $text, (New-Object Text.UTF8Encoding $true))
Compress-Archive "$root\pkg\*" "$root\StaySpicy-0.0.1.zip" -Force
Set-Content "$home2\settings.json" '{"Notifications":false,"CheckEveryHours":7}'
$script:digest = 'sha256:' + ('0' * 64)
function Invoke-RestMethod { [pscustomobject]@{ assets = @([pscustomobject]@{ name = 'StaySpicy-0.0.1.zip'; digest = $script:digest; browser_download_url = 'x' }) } }
function Invoke-WebRequest($Uri, $OutFile, [switch]$UseBasicParsing, $Headers) { Copy-Item "$root\StaySpicy-0.0.1.zip" $OutFile }
$oneLine = Get-Content (Join-Path (Split-Path -Parent $Script) 'install.ps1') -Raw
try {
  $said = Invoke-Expression $oneLine 6>&1 | Out-String
  Check 'bad checksum: refused' ($said -match 'checksum mismatch' -and -not (Get-ScheduledTask -TaskName $testTask -ea Ignore))
  $script:digest = 'sha256:' + (Get-FileHash "$root\StaySpicy-0.0.1.zip").Hash.ToLower()
  Invoke-Expression $oneLine | Out-Null
  $task = Get-ScheduledTask -TaskName $testTask -ea Ignore
  Check 'task registered with chosen interval' ($task -and $task.Triggers[0].Repetition.Interval -eq 'PT7H')
Check 'also runs at logon' (@($task.Triggers | Where-Object { $_.CimClass.CimClassName -eq 'MSFT_TaskLogonTrigger' }).Count -eq 1)
$link = 'HKCU:\Software\Classes\stayspicytest'; $command = (Get-ItemProperty "$link\shell\open\command" -ea Ignore).'(default)'
Check 'restore button opens the installed script, ignoring the link text' ($command -like "*$home2\StaySpicy.ps1*-Restore" -and $command -notmatch '%')
  Check 'installed and patched straight away' ((Test-Path "$home2\StaySpicy.ps1") -and (Patched) -eq '2.46.5')
  Check 'existing settings kept, new ones added' ((Get-Content "$home2\settings.json" -Raw | ConvertFrom-Json).Notifications -eq $false -and (Get-Content "$home2\settings.json" -Raw) -match 'WhenSpotifyIsTooNew')
  Check 'notification name registered' ((Get-ItemProperty $key -ea Ignore).DisplayName -eq 'StaySpicyTest')
  Check 'download cleaned up' (-not (Get-ChildItem ([IO.Path]::GetTempPath()) -Filter 'stayspicy-install-*'))
  $s = Get-Content "$home2\state.json" -Raw | ConvertFrom-Json; $s.NextCheckTicks = (Get-Date).AddDays(1).Ticks; $s | ConvertTo-Json -Depth 4 | Set-Content "$home2\state.json" -Encoding UTF8
  Update-SpotifyFake; Set-Prefs '1.3.9.200.gdef'; Start-ScheduledTask -TaskName $testTask
  $end = (Get-Date).AddSeconds(40); do { Start-Sleep 1 } until ((Get-AppsState "$spot\Apps") -eq 'Applied' -or (Get-Date) -gt $end)
  Check 'Task Scheduler run re-applied after an update' ((Get-AppsState "$spot\Apps") -eq 'Applied')
  $end = (Get-Date).AddSeconds(15); while ((Get-ScheduledTask -TaskName $testTask).State -eq 'Running' -and (Get-Date) -lt $end) { Start-Sleep -Milliseconds 500 }
  Check 'task finished cleanly' ((Get-ScheduledTaskInfo -TaskName $testTask).LastTaskResult -eq 0)
  powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$home2\StaySpicy.ps1" -Uninstall | Out-Null
  Check 'uninstall removes task, files and name' (-not (Get-ScheduledTask -TaskName $testTask -ea Ignore) -and -not (Test-Path $home2) -and -not (Test-Path $key) -and -not (Test-Path $link))
  Check 'uninstall leaves Spicetify applied' ((Live) -eq '2.46.5' -and (Get-AppsState "$spot\Apps") -eq 'Applied')
} finally {
  if (Get-ScheduledTask -TaskName $testTask -ea Ignore) { Unregister-ScheduledTask -TaskName $testTask -Confirm:$false }
  foreach ($k in $key, 'HKCU:\Software\Classes\stayspicytest') { if (Test-Path $k) { Remove-Item $k -Recurse -Force } }
}
}

if ($Group -contains 19) {
'19. Restore prompt'
Reset; $script:max = '1.3.8'; Run; Update-SpotifyFake; Set-Prefs '1.3.9.200.gdef'; Run
$script:answer = $false; Invoke-Restore 6>$null
Check 'answering No changes nothing' ((Get-AppsState "$spot\Apps") -eq 'Applied' -and $script:asked -match 'supports Spotify 1.3.9')
$script:answer = $true; Invoke-Restore 6>$null
Check 'answering Yes restores' ((Get-AppsState "$spot\Apps") -eq 'Stock')
Run; Check 'stays restored while unsupported' ((Get-AppsState "$spot\Apps") -eq 'Stock')
$script:max = '1.3.9'; $script:offer = '2.46.7'; Skip-Hours 2; Run
Check 'comes back once supported' ((Patched) -eq '2.46.7')
Reset; Run; Invoke-Restore 6>$null; Run
Check 'supported Spotify: stays restored' ((Get-AppsState "$spot\Apps") -eq 'Stock')
Update-SpotifyFake; Set-Prefs '1.3.9.200.gdef'; Run
Check 'supported Spotify: back after its next update' ((Get-AppsState "$spot\Apps") -eq 'Applied')
Set-Prefs '1.3.9.200.other'; Invoke-Restore 6>$null
Check 'works despite a stale backup label' ((Get-AppsState "$spot\Apps") -eq 'Stock')
$script:asked = ''; Invoke-Restore 6>$null
Check 'nothing to restore: does not ask' ($script:asked -eq '' -and $script:toasts[-1] -match 'Nothing to restore')

'20. Keeps trying between the six-hourly checks'
Reset; Run; Copy-Item $Script $InstalledPath; $script:waits = 0
function Wait-BeforeRetry { $script:waits++; if ($script:waits -eq 2) { $script:apiDown = $false } }
Start-PatientCheck 6>$null; Check 'nothing to do: exits at once' ($script:waits -eq 0)
$script:apiDown = $true; $script:offer = '2.46.7'; Skip-Hours 2; Start-PatientCheck 6>$null
Check 'offline at logon: updates once online' ($script:waits -eq 2 -and (Live) -eq '2.46.7')
function Wait-BeforeRetry { $script:waits++; Remove-Item $InstalledPath }
$script:apiDown = $true; $script:waits = 0; Skip-Hours 2; Start-PatientCheck 6>$null
Check 'stops when uninstalled' ($script:waits -eq 1)
}

if ($Group -contains 21) {
'21. Keeps trying while music plays'
Reset; Run; Copy-Item $Script $InstalledPath; Update-SpotifyFake; Set-Prefs '1.3.9.200.gdef'
$script:media = 'Playing'; Start-Fake 'Artist - Song'; $script:waits = 0
function Wait-BeforeRetry { $script:waits++; if ($script:waits -eq 2) { Stop-Fake } }
Start-PatientCheck 6>$null
Check 'patched as soon as Spotify was free' ($script:waits -eq 2 -and (Get-AppsState "$spot\Apps") -eq 'Applied')
}

if ($Group -contains 22) {
'22. Installing when Spicetify is missing'
# Leave the real PATH, registry and Task Scheduler alone.
function Add-ToUserPath($Dir) { $script:pathAdded = $Dir }
function New-Item { if ("$args" -notmatch 'HKCU:') { Microsoft.PowerShell.Management\New-Item @args } }
function Set-ItemProperty {}
function Stop-ScheduledTask {}
function Register-ScheduledTask { $script:registered = $true }
$SourceScript = $Script; $script:pathAdded = ''; $script:registered = $false
Reset; Remove-Item $live -Recurse -Force; Remove-Item $DataDir -Recurse -Force -ea Ignore
$script:offer = '2.46.7'; $script:hash = '0' * 64; $failed = ''
try { Install-Updater 6>$null } catch { $failed = "$_" }
Check 'bad download: nothing installed' ($failed -match 'Checksum mismatch' -and -not (Test-Path "$live\spicetify.exe") -and -not $script:registered)
$script:hash = $goodHash; Install-Updater 6>$null
Check 'newest Spicetify installed' ((Live) -eq '2.46.7' -and (Test-Path "$live\jsHelper\wrapper.js"))
Check 'added to PATH, task registered' ($script:pathAdded -eq $live -and $script:registered)
Run -Now; Check 'Spotify patched' ((Patched) -eq '2.46.7')
$n = $script:downloads; Install-Updater 6>$null; Check 'already there: not downloaded again' ($script:downloads -eq $n)
Reset; $script:offer = '2.46.7'; Install-Updater 6>$null; Run -Now
Check 'old Spicetify: updated on install' ((Live) -eq '2.46.7' -and (Patched) -eq '2.46.7')
Check 'PATH entry added once, others untouched' ((Join-PathList '%USERPROFILE%\bin;C:\x;' 'C:\s') -eq '%USERPROFILE%\bin;C:\x;C:\s' -and (Join-PathList 'C:\a;C:\s\' 'C:\s') -eq 'C:\a;C:\s\' -and (Join-PathList '' 'C:\s') -eq 'C:\s')

'23. Undoing a restore'
Reset; $script:max = '1.3.7'; Run; $script:answer = $true; Invoke-Restore 6>$null; Run -Now
Check 'plain check respects the restore' ((Get-AppsState "$spot\Apps") -eq 'Stock')
Invoke-Updater -Now -Apply 6>$null; Check '-Apply brings Spicetify back' ((Patched) -eq '2.46.5')
$n = @(Calls).Count; Invoke-Updater -Now -Apply 6>$null; Check '-Apply when applied does nothing' (@(Calls).Count -eq $n)
}
} finally {
  Stop-Fake
  Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
"`nFailures: $script:bad"
exit $script:bad
