# Changelog

## Build 111
- Vault Trash, the same as CryptoMako for Mac: Delete in the app and in the Files app moves the item into the encrypted folder `CryptoMako Trash` at the top of the vault instead of deleting it from the bucket. Name clashes there become `name 2.ext`, `name 3.ext`, … Deleting something already inside the trash, or the trash folder itself, is permanent; the app asks "Delete permanently?" first. New "Empty Trash" action with a confirmation. The trash is never emptied automatically.

## Build 110
- New per-vault setting "Leave no traces when locked": locking erases that vault's downloaded and cached files on this device. Manual Lock asks "Lock and Erase" and lists what will be erased; it waits up to 45 s for uploads, then offers Keep Waiting, Lock Without Erasing or Cancel. Vaults with the setting on also lock and erase when the app leaves the foreground, and are erased at launch; unsynced changes are kept and erased later. Wording follows Mac 1.2.10.
- Change-tracking snapshots store hashed folder names instead of cleartext names, for every vault; older snapshots are migrated at launch.
