# Changelog

## 0.9.0

First public version.

- Puts Spicetify back after Spotify updates.
- Installs new Spicetify releases after verifying their checksum, and goes back to the previous one if the new one can't patch Spotify.
- Keeps Spotify on the newest version Spicetify supports, and pauses Spotify's own updates until Spicetify catches up. You can choose the newest Spotify instead.
- Updates itself, and keeps the current version if an update can't be installed.
- Waits for music to stop before restarting Spotify, even when it is in the tray.
- Checks at logon and every 6 hours, and every 5 minutes while something is waiting.
- A window that says whether everything is up to date, with one button to fix whatever isn't.
- One-line install, which also installs Spicetify if it is missing.
- Leaves Spotify alone when you turn Spicetify off, or after a `spicetify restore`.
- Repairs the stale backup label that makes Spicetify refuse to restore.
