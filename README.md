<img src="docs/icon.png" width="96" alt="">

# StaySpicy

**Spicetify that keeps working.** Spotify updates break [Spicetify](https://spicetify.app). StaySpicy fixes that by itself, so your themes and extensions stay.

<img src="docs/window.png" width="400" alt="The StaySpicy window: Everything is up to date, with the versions of Spotify, Spicetify and StaySpicy">

- **Spotify updated?** Spicetify is put back.
- **New Spicetify?** It is installed for you.
- **Spotify too new for Spicetify?** You get the newest version that works.
- **Listening to something?** It waits until your music stops.

It checks when you log on and every 6 hours, updates itself too, and doesn't run in between.

## Install

For Windows 10 and 11. You need Spotify from [spotify.com](https://www.spotify.com/download/windows/), opened at least once. The Microsoft Store version doesn't work. You don't need Spicetify: if it is missing, StaySpicy installs it.

Open PowerShell (not as administrator) and paste:

```powershell
irm https://raw.githubusercontent.com/nmlacker/StaySpicy/main/install.ps1 | iex
```

Or download the zip from [Releases](../../releases), extract it and double-click `Install.cmd`.

The program isn't code-signed, so Windows may warn you the first time.

New to Spicetify? Spotify will look the same until you add a theme. [Marketplace](https://github.com/spicetify/marketplace) is the easiest way to get one.

## Good to know

- **Spotify's own updates are paused** while its newest version is too new for Spicetify. That includes security fixes. They come back when Spicetify catches up, or when you choose **Always newest** in Settings.
- **Off means off.** If you switch Spicetify off in Settings, it stays off, and Spotify updates as usual.
- **Your things are kept:** login, settings, themes and extensions. Marketplace and add-ons from it aren't updated.

## If something looks wrong

Open **StaySpicy** from the Start menu. If there is something to fix, the green button does it. If that doesn't help, **Settings > Open log** shows what happened. Please include it when you [report a problem](../../issues).

- **"Reinstall Spotify" in the log:** Spicetify's copy of the original files is missing or belongs to another version. Install Spotify over the top.
- **Spicetify from winget, Scoop or Chocolatey:** update it there. StaySpicy still puts it back after Spotify updates.

## Uninstall

This leaves Spicetify as it is and lets Spotify update again. `Uninstall.cmd` in the zip does the same.

```powershell
powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\StaySpicy\StaySpicy.ps1" -Uninstall
```

---

<details>
<summary><b>How it works</b></summary>

A scheduled task runs one PowerShell script, without administrator rights. The window only shows what the script found and starts it for you.

- **Spicetify** comes from [its GitHub releases](https://github.com/spicetify/cli/releases) and must match the published SHA-256 checksum. If a new release can't patch your Spotify, the previous one is put back.
- **If nothing can patch your Spotify,** it is left unpatched but working, and tried again later, at most a day apart.
- **Supported Spotify versions** are read from Spicetify's release notes. Older installers are found through [versions-spotify.robyrew.com](https://versions-spotify.robyrew.com/versions) and usually come from a mirror, because Spotify doesn't offer them. They are only used if Windows confirms that they are unmodified and signed by Spotify AB.
- **Spotify's updates are paused** by locking the folder it saves them in. If one gets through anyway, StaySpicy applies Spicetify to it and offers to switch back.
- **StaySpicy's own updates** come from this repository's releases and must match their checksum. If a new version can't be installed, the current one is kept.
- **While something has to wait,** such as music playing or no internet, it looks again every 5 minutes.
- **If you run `spicetify restore` yourself,** Spotify is left alone until its next update.

</details>

<details>
<summary><b>All settings</b></summary>

The window has the ones most people need. All of them are in `%LOCALAPPDATA%\StaySpicy\settings.json` and apply from the next check.

| Setting | Values |
| --- | --- |
| `SpotifyVersion` | `Supported` (default), or `Newest` to let Spotify update as usual |
| `WhenSpotifyIsRunning` | `RestartIfIdle` (default), `WaitUntilClosed`, or `AlwaysRestart`, which also interrupts music |
| `CheckEveryHours` | 0.25 to 24 (default 6). Install again after changing it in the file |
| `Notifications` | `true` (default) or `false` |
| `UpdateSpicetify` | `true` (default), or `false` to keep the version you have |
| `UpdateStaySpicy` | `true` (default) or `false` |

</details>

<details>
<summary><b>Commands</b></summary>

```powershell
$s = "$env:LOCALAPPDATA\StaySpicy\StaySpicy.ps1"
powershell -ExecutionPolicy Bypass -File $s -Status               # what it sees, and the recent log
powershell -ExecutionPolicy Bypass -File $s -Now                  # check now (add -RestartNow to not wait for music)
powershell -ExecutionPolicy Bypass -File $s -Preview              # show what a check would do, change nothing
powershell -ExecutionPolicy Bypass -File $s -TurnOff              # normal Spotify, until you turn it on again
powershell -ExecutionPolicy Bypass -File $s -Apply                # turn Spicetify on and apply it
powershell -ExecutionPolicy Bypass -File $s -Downgrade            # switch to a supported Spotify now
powershell -ExecutionPolicy Bypass -File $s -AllowSpotifyUpdates  # use the newest Spotify instead
```

</details>

<details>
<summary><b>Privacy</b></summary>

StaySpicy contacts GitHub to look for new versions of Spicetify and itself. Unless you chose **Always newest**, it also asks versions-spotify.robyrew.com for the list of Spotify versions, and downloads from the address listed there when it has to switch. Spicetify makes its own requests when it runs. Nothing about you is collected.

</details>

<details>
<summary><b>Development</b></summary>

```powershell
powershell -ExecutionPolicy Bypass -File .\tests\Run-Tests.ps1   # about a minute; never touches your real Spotify
powershell -ExecutionPolicy Bypass -File .\build.ps1             # makes the zip in dist\, without the window
```

The window is a small Rust program in `app\`. Build it there with `cargo build --release` and pass the result to `build.ps1 -Exe`. `tests\Test-Window.ps1` tests it off-screen.

To release, update `$Version` in the script, `version` in `app\Cargo.toml` and [CHANGELOG.md](CHANGELOG.md), then push a matching tag such as `v0.9.0`. GitHub Actions tests it and drafts the release. Once you publish the draft, installed copies update themselves.

</details>

[MIT license](LICENSE). Unofficial, and not affiliated with Spotify or Spicetify. Modifying the Spotify client may go against Spotify's terms of use.
