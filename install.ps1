# One-line installer. Downloads the newest StaySpicy release, verifies its checksum and installs it:
#   irm https://raw.githubusercontent.com/nmlacker/StaySpicy/main/install.ps1 | iex
& {
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $repo = 'nmlacker/StaySpicy'
    $headers = @{ 'User-Agent' = 'StaySpicy' }
    $temp = Join-Path ([IO.Path]::GetTempPath()) ('stayspicy-install-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    try {
        # Not /releases/latest: that skips pre-releases, which includes every 0.x version.
        $release = Invoke-RestMethod -Uri "https://api.github.com/repos/$repo/releases?per_page=1" -Headers $headers | Select-Object -First 1
        $asset = $release.assets | Where-Object { $_.name -like 'StaySpicy-*.zip' } | Select-Object -First 1
        if (-not $asset) { throw 'No StaySpicy release was found.' }
        if ("$($asset.digest)" -notmatch '^sha256:([0-9a-f]{64})$') { throw 'The release has no checksum to verify against.' }
        $expected = $Matches[1]

        Write-Host "Downloading $($asset.name)..."
        New-Item -ItemType Directory -Path $temp | Out-Null
        $zip = Join-Path $temp 'StaySpicy.zip'
        Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $zip -UseBasicParsing -Headers $headers
        if ((Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash -ne $expected) { throw 'The download is damaged or was changed (checksum mismatch). Nothing was installed.' }
        Expand-Archive -LiteralPath $zip -DestinationPath $temp

        # A separate process, so it works whatever this window's script policy or PowerShell version is.
        & "$env:WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File (Join-Path $temp 'StaySpicy.ps1') -Install
        if ($LASTEXITCODE -ne 0) { throw 'StaySpicy was not installed.' }
        $window = Join-Path $env:LOCALAPPDATA 'StaySpicy\StaySpicy.exe'
        if (Test-Path -LiteralPath $window) { Start-Process -FilePath $window }
    } catch {
        Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red   # no exit: that would close the user's window
    } finally {
        Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue
    }
}
