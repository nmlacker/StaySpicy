# Tests the StaySpicy window: how fast it opens, what it shows, and that its buttons and settings
# reach the script. Uses a temporary profile and a stand-in script, and stays off-screen.
#   cargo build --release --features test-window     (in app\, first)
param([Parameter(Mandatory)][string]$Exe, [string]$Screenshot)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Drawing
Add-Type @'
using System; using System.Runtime.InteropServices;
public class Win {
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr h, IntPtr dc, uint flags);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out R r);
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  [DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr h, int index);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr FindWindowEx(IntPtr parent, IntPtr after, string cls, string title);
  [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] static extern bool PostMessage(IntPtr h, uint msg, IntPtr w, IntPtr l);
  [DllImport("user32.dll")] static extern bool ScreenToClient(IntPtr h, ref P p);
  struct P { public int X, Y; }
  // A mouse click sent to the window itself, so the real pointer doesn't move.
  public static void Click(IntPtr h, int x, int y) {
    var p = new P { X = x, Y = y }; ScreenToClient(h, ref p); var at = (IntPtr)((p.Y << 16) | (p.X & 0xFFFF));
    // All at once: Windows soon notices that the real pointer is elsewhere.
    PostMessage(h, 0x200, IntPtr.Zero, at); PostMessage(h, 0x201, (IntPtr)1, at); PostMessage(h, 0x200, (IntPtr)1, at); PostMessage(h, 0x202, IntPtr.Zero, at);
  }
  public struct R { public int L, T, Rt, B; }
  // By title: the program also has hidden helper windows, which Process.MainWindowHandle can return.
  public static IntPtr Find(int pid) {
    IntPtr h = IntPtr.Zero;
    while ((h = FindWindowEx(IntPtr.Zero, h, null, "StaySpicy")) != IntPtr.Zero) {
      uint owner; GetWindowThreadProcessId(h, out owner);
      if (owner == pid && IsWindowVisible(h)) return h;
    }
    return IntPtr.Zero;
  }
}
'@
[void][Win]::SetProcessDPIAware()
$root = Join-Path ([IO.Path]::GetTempPath()) ('stayspicy-window-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
$dir = "$root\StaySpicy"; New-Item -ItemType Directory $dir | Out-Null
$old = $env:LOCALAPPDATA; $env:LOCALAPPDATA = $root
$failed = 0
function Check($Name, $Ok) { if ($Ok) { "  ok    $Name" } else { $script:failed++; "  FAIL  $Name" } }
function Wait-Until([scriptblock]$Test, [int]$Seconds = 8) {
    $end = (Get-Date).AddSeconds($Seconds)
    do { if (& $Test) { return $true }; Start-Sleep -Milliseconds 100 } while ((Get-Date) -lt $end)
    $false
}
function Save-Seen([hashtable]$Change = @{}, [string]$Note = '', [string]$LatestVersion = '2.46.7') {
    $seen = @{ StaySpicy = '0.9.0'; Spicetify = '2.46.7'; Spotify = '1.3.9.2055'; Applied = $true; Off = $false; TooNew = $false; Held = '1.3.9.2055'; Blocked = $false; Waiting = $false }
    foreach ($k in $Change.Keys) { $seen[$k] = $Change[$k] }
    @{ LastNote = $Note; LatestVersion = $LatestVersion; LatestSelf = '0.9.0'; Seen = $seen } | ConvertTo-Json | Set-Content "$dir\state.json" -Encoding UTF8
}
function Open-App {
    $script:clock = [Diagnostics.Stopwatch]::StartNew()
    $p = Start-Process $Exe -PassThru
    while ($script:clock.Elapsed.TotalSeconds -lt 15) {
        $p.Refresh()
        if ($p.HasExited) { throw "The window closed by itself, code $($p.ExitCode)." }
        $script:handle = [Win]::Find($p.Id)   # it stays hidden until its first picture is drawn
        if ($script:handle -ne [IntPtr]::Zero) { $script:clock.Stop(); return $p }
        Start-Sleep -Milliseconds 5
    }
    throw 'The window did not open.'
}
function Get-Element($Process, [string]$Name) {
    $window = [Windows.Automation.AutomationElement]::FromHandle($script:handle)
    $found = $window.FindFirst('Descendants', (New-Object Windows.Automation.PropertyCondition ([Windows.Automation.AutomationElement]::NameProperty), $Name))
    if (-not $found) { throw "No '$Name' in the window." }
    $found
}
function Test-Shown($Process, [string]$Pattern) {
    $window = [Windows.Automation.AutomationElement]::FromHandle($script:handle)
    @($window.FindAll('Descendants', [Windows.Automation.Condition]::TrueCondition) | Where-Object { $_.Current.Name -match $Pattern }).Count -gt 0
}
function Get-Switch([string]$Name) {
    $window = [Windows.Automation.AutomationElement]::FromHandle($script:handle)
    $named = New-Object Windows.Automation.PropertyCondition ([Windows.Automation.AutomationElement]::NameProperty), $Name
    $toggles = New-Object Windows.Automation.PropertyCondition ([Windows.Automation.AutomationElement]::IsTogglePatternAvailableProperty), $true
    $found = $window.FindFirst('Descendants', (New-Object Windows.Automation.AndCondition $named, $toggles))
    if (-not $found) { throw "No switch '$Name' in the window." }
    $found.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern)
}
function Save-Picture([string]$Path) {
    if (-not $Path) { return }
    Start-Sleep -Milliseconds 500
    $r = New-Object Win+R; [void][Win]::GetWindowRect($script:handle, [ref]$r)
    $bitmap = New-Object Drawing.Bitmap ($r.Rt - $r.L), ($r.B - $r.T)
    $graphics = [Drawing.Graphics]::FromImage($bitmap); $dc = $graphics.GetHdc()
    # Twice: the first picture of a window can come out blank while the graphics card is busy.
    [void][Win]::PrintWindow($script:handle, $dc, 2); Start-Sleep -Milliseconds 300
    [void][Win]::PrintWindow($script:handle, $dc, 2); $graphics.ReleaseHdc($dc); $bitmap.Save($Path); $graphics.Dispose(); $bitmap.Dispose()
}
function Push-Button($Process, [string]$Name) { (Get-Element $Process $Name).GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke() }

# Stand-in for the real script: notes which switch it got, and pretends to do the work.
Set-Content "$dir\StaySpicy.ps1" @'
param([switch]$Now, [switch]$Apply, [switch]$TurnOff, [switch]$Install, [switch]$Downgrade, [switch]$AllowSpotifyUpdates, [switch]$Yes, [switch]$RestartNow)
$name = ($PSBoundParameters.Keys | Sort-Object) -join ' '
Start-Sleep -Milliseconds 700
if ($Now -and (Test-Path "$PSScriptRoot\fail")) { Add-Content "$PSScriptRoot\updater.log" '2026-12-25 06:00:00 [ERROR] The disk is full.'; exit 1 }
$state = Get-Content "$PSScriptRoot\state.json" -Raw | ConvertFrom-Json
if ($TurnOff) { $state.Seen.Applied = $false; $state.Seen.Off = $true }
if ($Apply) { $state.Seen.Applied = $true; $state.Seen.Off = $false }
if ($RestartNow) { $state.Seen.Waiting = $false; $state.LastNote = '' }
if ($Downgrade) { $state.Seen.Spotify = '1.3.9.2055'; $state.Seen.TooNew = $false; $state.Seen.Held = '1.3.9.2055'; $state.Seen.Blocked = $false }
if ($AllowSpotifyUpdates) { $state.Seen.Held = '' }
$state | ConvertTo-Json | Set-Content "$PSScriptRoot\state.json" -Encoding UTF8
Add-Content "$PSScriptRoot\calls.txt" $name
'@
Set-Content "$dir\settings.json" '{"WhenSpotifyIsRunning":"RestartIfIdle","SpotifyVersion":"Supported","UpdateSpicetify":true,"CheckEveryHours":6,"Notifications":true,"FutureSetting":"keep me"}' -Encoding UTF8
Set-Content "$dir\updater.log" "2026-12-25 05:38:53 [INFO] Checked, nothing to do. Spicetify 2.46.7, Spotify 1.3.14.3042 (Applied).`r`n2026-12-25 05:43:08 [INFO] Applied Spicetify 2.46.7 to Spotify 1.3.14.3042." -Encoding UTF8
Save-Seen

$app = $null
try {
    $times = foreach ($i in 1..5) { $app = Open-App; $script:clock.ElapsedMilliseconds; $app.Kill(); $app.WaitForExit() }
    $median = ($times | Sort-Object)[2]
    "opened in $($times -join ', ') ms"
    Check "opens in under a second (typically $median ms)" ($median -lt 1000)

    $front = [Win]::GetForegroundWindow()
    $app = Open-App
    function Get-LastCall { if (Test-Path "$dir\calls.txt") { Get-Content "$dir\calls.txt" -Tail 1 } }
    function Wait-Idle { [void](Wait-Until { -not (Test-Shown $app '\.\.\.$') }) }
    function Push-Mouse($Element) { $r = $Element.Current.BoundingRectangle; [Win]::Click($script:handle, $r.X + $r.Width / 2, $r.Y + $r.Height / 2); Start-Sleep -Milliseconds 300 }
    function Select-Option([string]$Current, [string]$New) {
        $window = [Windows.Automation.AutomationElement]::FromHandle($script:handle)
        $box = $window.FindAll('Descendants', [Windows.Automation.Condition]::TrueCondition) | Where-Object { $_.Current.ControlType -eq [Windows.Automation.ControlType]::ComboBox -and ($_.Current.Name -eq $Current -or $_.GetCurrentPropertyValue([Windows.Automation.ValuePattern]::ValueProperty) -eq $Current) } | Select-Object -First 1
        if (-not $box) { throw "No drop-down showing '$Current'." }
        Push-Mouse $box
        [void](Wait-Until { Test-Shown $app "^$New$" })
        Push-Mouse (Get-Element $app $New)
    }
    function Get-Setting([string]$Name) { (Get-Content "$dir\settings.json" -Raw | ConvertFrom-Json).$Name }
    # Shows a situation, checks what the window says, and that its button does the right thing.
    function Test-Case([string]$Name, [hashtable]$Seen, [string]$Title, [string]$Button, [string]$Call, [string]$Note = '', [string]$Latest = '2.46.7') {
        Save-Seen $Seen $Note $Latest
        $shown = (Wait-Until { Test-Shown $app $Title }) -and (Test-Shown $app "^$Button$")
        if ($Screenshot) { Save-Picture ($Screenshot -replace '\.png$', "-$($Name -replace '\W+', '-').png") }
        if ($Call) { Push-Button $app $Button; $shown = $shown -and (Wait-Until { (Get-LastCall) -eq $Call }); Wait-Idle }
        Check $Name $shown
    }
    Check 'does not take focus during the test' ([Win]::GetForegroundWindow() -ne $script:handle)
    Check 'cannot be resized or maximized' (([Win]::GetWindowLong($script:handle, -16) -band 0x00050000) -eq 0)
    Check 'says everything is up to date, with versions' ((Wait-Until { Test-Shown $app '^Everything is up to date$' }) -and (Test-Shown $app '^1\.3\.9$') -and (Test-Shown $app '^2\.46\.7$') -and (Test-Shown $app '^0\.9\.0$') -and (Test-Shown $app '^Newest that works$') -and (Test-Shown $app '^Checked '))
    Save-Picture $Screenshot
    Push-Button $app 'Check for updates'
    Check 'button is off while working' (Wait-Until { -not (Get-Element $app 'Check for updates').Current.IsEnabled } 3)
    Check 'checks for updates' (Wait-Until { (Get-LastCall) -eq 'Now' }); Wait-Idle

    Test-Case 'music playing' @{ Waiting = $true } '^Pause your music to finish$' 'Restart Spotify now' 'Now RestartNow' 'Spicetify 2.47.0 is ready. Waiting until Spotify is paused or closed.'
    Test-Case 'Spotify too new' @{ TooNew = $true; Blocked = $true; Held = ''; Spotify = '1.3.14.3042' } '^Spotify updated too soon$' 'Fix it' 'Downgrade Yes'
    Test-Case 'patch failed is not called off' @{ Applied = $false } "^Spicetify isn't working yet$" 'Try again' 'Now'
    Test-Case 'turned off' @{ Applied = $false; Off = $true } '^Spicetify is off$' 'Turn on' 'Apply'
    Test-Case 'Spicetify missing' @{ Applied = $false; Spicetify = '' } '^Spicetify is missing$' 'Install it' 'Install'
    Test-Case 'Spotify missing' @{ Applied = $false; Spotify = '' } '^Spotify is missing$' 'Get Spotify' ''
    Test-Case 'Spotify never opened' @{ Applied = $false; Waiting = $true } '^Open Spotify once$' 'Check again' 'Now' 'Spotify has not been opened yet; waiting for its first launch.'
    Test-Case 'offline' @{ Waiting = $true } "^Couldn't check for updates$" 'Try again' 'Now' 'Could not check for a Spicetify update; will try again. x'
    Test-Case 'update failed' @{} '^Spicetify is out of date$' 'Try again' 'Now' '' '2.47.0'
    Save-Seen; [void](Wait-Until { Test-Shown $app '^Everything is up to date$' })
    Set-Content "$dir\fail" ''; Push-Button $app 'Check for updates'
    Check 'a failure shows its reason' (Wait-Until { Test-Shown $app 'The disk is full' })
    if ($Screenshot) { Save-Picture ($Screenshot -replace '\.png$', '-failure.png') }
    Check 'and does not say all is well' (-not (Test-Shown $app 'up to date$' ) -or (Test-Shown $app "^That didn't work$"))
    Remove-Item "$dir\fail"; Push-Button $app 'Try again'; Wait-Idle
    Check 'until it works again' (Wait-Until { Test-Shown $app '^Everything is up to date$' })

    Push-Button $app 'Settings'; [void](Wait-Until { Test-Shown $app '^Back$' })
    if ($Screenshot) { Save-Picture ($Screenshot -replace '\.png$', '-settings.png') }
    (Get-Switch 'Notifications').Toggle()
    Check 'a setting is saved, unknown ones are kept' (Wait-Until { (Get-Setting 'Notifications') -eq $false -and (Get-Setting 'FutureSetting') -eq 'keep me' })
    Select-Option 'When music stops' 'When I close it'
    Check 'restart choice is saved' (Wait-Until { (Get-Setting 'WhenSpotifyIsRunning') -eq 'WaitUntilClosed' })
    Select-Option 'Newest that works' 'Always newest'
    Check 'picking the newest Spotify unpauses it' ((Wait-Until { (Get-LastCall) -eq 'AllowSpotifyUpdates' }) -and (Get-Setting 'SpotifyVersion') -eq 'Newest'); Wait-Idle
    Save-Seen @{ TooNew = $true; Held = ''; Spotify = '1.3.14.3042' }; Check 'which is then fine' (Wait-Until { (Test-Shown $app '^1\.3\.14$') -and (Test-Shown $app '^Everything is up to date$') })
    Push-Button $app 'Settings'; [void](Wait-Until { Test-Shown $app '^Back$' }); Select-Option 'Always newest' 'Newest that works'
    Check 'and picking supported switches back' ((Wait-Until { (Get-LastCall) -eq 'Downgrade Yes' }) -and (Get-Setting 'SpotifyVersion') -eq 'Supported'); Wait-Idle
    Push-Button $app 'Settings'; [void](Wait-Until { Test-Shown $app '^Back$' }); Select-Option 'Every 6 hours' 'Every 12 hours'
    Check 'a new schedule is saved and set up' ((Wait-Until { (Get-LastCall) -eq 'Install' }) -and (Get-Setting 'CheckEveryHours') -eq 12); Wait-Idle
    Push-Button $app 'Settings'; [void](Wait-Until { Test-Shown $app '^Back$' }); (Get-Switch 'Spicetify').Toggle()
    Check 'Spicetify can be switched off' ((Wait-Until { Test-Shown $app '^Spicetify is off$' }) -and (Get-LastCall) -eq 'TurnOff')
    Save-Seen; [void](Wait-Until { Test-Shown $app '^Everything is up to date$' })
    # Caught half-written, then finished within the same clock tick.
    Set-Content "$dir\state.json" '{"Seen":'; $stamp = (Get-Item "$dir\state.json").LastWriteTimeUtc; Start-Sleep -Seconds 3
    Check 'a half-written file does not blank the window' (Test-Shown $app '^Everything is up to date$')
    Save-Seen @{ Applied = $false; Off = $true }; (Get-Item "$dir\state.json").LastWriteTimeUtc = $stamp
    Check 'notices a background check by itself' (Wait-Until { Test-Shown $app 'Spicetify is off' })
    $app.Refresh(); $cpu = $app.TotalProcessorTime; Start-Sleep -Seconds 5; $app.Refresh()
    $used = ($app.TotalProcessorTime - $cpu).TotalMilliseconds / 50
    Check ('idle: {0:N1}% of one CPU core, {1:N0} MB memory' -f $used, ($app.PrivateMemorySize64 / 1MB)) ($used -lt 3)
    $app.Kill(); $app.WaitForExit()

    Set-Content "$dir\state.json" '{broken'; Set-Content "$dir\settings.json" ''
    $app = Open-App; Check 'damaged files: still opens' (Wait-Until { Test-Shown $app 'Not checked yet' }); $app.Kill(); $app.WaitForExit()
    Remove-Item "$dir\StaySpicy.ps1"
    $app = Open-App; Check 'not installed: says so' (Wait-Until { Test-Shown $app 'not installed' })
} finally {
    if ($app -and -not $app.HasExited) { $app.Kill(); $app.WaitForExit() }
    $env:LOCALAPPDATA = $old
    Start-Sleep -Milliseconds 300
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
"Failures: $failed"
exit $failed
