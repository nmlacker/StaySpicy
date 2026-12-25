# Builds dist\StaySpicy-<version>.zip and its .sha256 file.
#   -Exe  the window, built with 'cargo build --release' in app\. Without it the zip has no window.
#   -Tag v1.2.3  also checks that the tag matches $Version in the script (used by the release workflow).
param([string]$Tag, [string]$Exe)
$ErrorActionPreference = 'Stop'
$source = Get-Content -LiteralPath "$PSScriptRoot\StaySpicy.ps1" -Raw
if ($source -notmatch "(?m)^\`$Version\s*=\s*'(\d+\.\d+\.\d+)'") { throw 'No $Version found in StaySpicy.ps1.' }
$version = $Matches[1]
if ($Tag -and $Tag -ne "v$version") { throw "Tag $Tag does not match script version $version." }
if ((Get-Content -LiteralPath "$PSScriptRoot\app\Cargo.toml" -Raw) -notmatch "(?m)^version = `"$([regex]::Escape($version))`"") { throw "app\Cargo.toml does not have version $version." }
if ($Tag -and -not $Exe) { throw 'A release needs the window: pass -Exe.' }
if ($Tag -and (Select-String -Path "$PSScriptRoot\install.ps1", "$PSScriptRoot\README.md" -Pattern 'YOUR-GITHUB-NAME' -Quiet)) {
    throw 'Replace YOUR-GITHUB-NAME in install.ps1 and README.md before releasing.'
}

$dist = Join-Path $PSScriptRoot 'dist'
New-Item -ItemType Directory -Path $dist -Force | Out-Null
$zip = Join-Path $dist "StaySpicy-$version.zip"
$files = 'StaySpicy.ps1', 'Install.cmd', 'Uninstall.cmd', 'README.md', 'LICENSE' | ForEach-Object { Join-Path $PSScriptRoot $_ }
if ($Exe) {
    Copy-Item -LiteralPath $Exe -Destination "$dist\StaySpicy.exe" -Force
    $files += "$dist\StaySpicy.exe", "$PSScriptRoot\app\StaySpicy.ico"
}
Compress-Archive -LiteralPath $files -DestinationPath $zip -Force
if ($Exe) { Remove-Item -LiteralPath "$dist\StaySpicy.exe" -Force }   # only the zip is released
$hash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLower()
[IO.File]::WriteAllText("$zip.sha256", "$hash  $(Split-Path -Leaf $zip)`n")
"$zip`n$hash"
