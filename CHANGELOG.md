# Changelog

## 0.9.0

First public version.

- Re-applies Spicetify after Spotify updates.
- Installs new Spicetify releases after verifying their SHA-256 checksum, and goes back to the previous release if the new one can't patch Spotify.
- Waits for music to stop before restarting Spotify, even when it is in the tray.
- Warns when Spotify is newer than Spicetify supports, and can wait for support instead.
- Checks at logon and every 6 hours, and every 5 minutes while something is waiting.
- A Restore Spotify button when Spotify is newer than Spicetify supports.
- One-line install, which also installs Spicetify if it is missing.
- Windows notifications, a preview mode, and settings for each of these.
- Leaves Spotify alone after a deliberate `spicetify restore`.
- Repairs the stale backup label that makes Spicetify refuse to restore.
