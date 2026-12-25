# StaySpicy

Spotify updates wipe out [Spicetify](https://spicetify.app). This puts it back automatically, and keeps Spicetify itself up to date. For Windows 10 and 11.

It is one PowerShell script run by a scheduled task when you log on and every 6 hours. There is no window and no tray icon, and it doesn't need administrator rights.

## Install

You need Spotify from [spotify.com](https://www.spotify.com/download/windows/) (the Microsoft Store version isn't supported), opened at least once. If Spicetify is missing, StaySpicy installs the newest version; if it is old, StaySpicy updates it.

Open PowerShell (not as administrator) and run:

```powershell
irm https://raw.githubusercontent.com/nmlacker/StaySpicy/main/install.ps1 | iex
```

Or install it by hand:

1. Download the zip from [Releases](../../releases) and extract it.
2. Double-click `Install.cmd`. Don't run it as administrator.

To update StaySpicy, install it again the same way; your settings are kept.

To remove it, run this, or double-click `Uninstall.cmd` if you have the zip. Spicetify stays.

```powershell
powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\StaySpicy\StaySpicy.ps1" -Uninstall
```

## What it does

- **Spotify updated itself:** re-applies Spicetify.
- **New Spicetify release:** downloads it from Spicetify's GitHub, verifies the SHA-256 checksum, installs and re-applies it.
- **Music is playing:** waits until you pause or close Spotify, then closes, patches and reopens it. It looks every 5 minutes while it is waiting. This works while Spotify is in the tray too; if Windows can't tell whether it is playing, it waits.
- **Spotify is newer than Spicetify supports:** warns you, and either tries anyway or waits for support, whichever you choose. The notification has a **Restore Spotify** button that puts normal Spotify back until Spicetify supports it.
- **The new Spicetify can't patch your Spotify:** goes back to the previous release.
- **Nothing can patch your Spotify yet:** leaves it unpatched but working, and tries again at later checks, at most a day apart.
- **You ran `spicetify restore` yourself:** leaves Spotify alone until its next update.

You get a Windows notification when something was applied, updated or failed.

Your themes, extensions and Spicetify settings are kept. Marketplace and the add-ons you got from it are not updated.

## Settings

Edit `%LOCALAPPDATA%\StaySpicy\settings.json`. Changes apply on the next check.

| Setting | Values |
| --- | --- |
| `WhenSpotifyIsRunning` | `RestartIfIdle` (default), `WaitUntilClosed`, or `AlwaysRestart`, which also interrupts music |
| `WhenSpotifyIsTooNew` | `TryAnyway` (default), or `WaitForSupport` to leave Spotify unpatched until a Spicetify release supports it |
| `UpdateSpicetify` | `true` (default), or `false` to only re-apply the version you have |
| `CheckEveryHours` | hours between checks (default 6, from 0.25 to 24); install again after changing it |
| `Notifications` | `true` (default) or `false` |

## If something looks wrong

`updater.log` in the same folder records everything it did. In PowerShell:

```powershell
powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\StaySpicy\StaySpicy.ps1" -Status   # current state and recent log
powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\StaySpicy\StaySpicy.ps1" -Now      # check right away
powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\StaySpicy\StaySpicy.ps1" -Preview  # show what a check would do, change nothing
powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\StaySpicy\StaySpicy.ps1" -Restore  # put normal Spotify back (asks first)
powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\StaySpicy\StaySpicy.ps1" -Apply    # apply Spicetify now, also after a restore
```

- **Spotify is blank or broken after an update:** Spotify is probably newer than Spicetify supports. Click **Restore Spotify** in the notification, or run the `-Restore` command above, to get normal Spotify back.
- **"Reinstall Spotify" in the log:** Spicetify's backup of the original files is missing or belongs to another version. Reinstall Spotify over the top.
- **Installed Spicetify with winget, Scoop or Chocolatey:** upgrade it there. This tool won't replace those files, but it still re-applies Spicetify afterwards.

## Privacy

It contacts only GitHub, to look up and download Spicetify releases. Spicetify makes its own requests when it runs. Nothing about you is collected.

## Development

```powershell
powershell -ExecutionPolicy Bypass -File .\tests\Run-Tests.ps1   # under a minute; never touches your real Spotify
powershell -ExecutionPolicy Bypass -File .\build.ps1             # makes the release zip in dist\
```

To release, update `$Version` in the script and [CHANGELOG.md](CHANGELOG.md), then push a matching tag such as `v0.9.0`. GitHub Actions tests it and drafts the release.

## License

[MIT](LICENSE). This is an unofficial project, not affiliated with Spotify or Spicetify. Modifying the Spotify client may go against Spotify's terms of use.
