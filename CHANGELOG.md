# Changelog

## Build 110
- New per-vault setting "Leave no traces when locked": locking deletes that vault's downloaded and cached files on this device (Files copies, change-tracking listings, backup sync records, temp files, staged share imports). Manual Lock asks for confirmation; unsynced changes postpone the clear. Vaults with the setting on also lock and clear when the app leaves the foreground, and are cleared at launch.
