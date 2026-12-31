# From the old app ID to the new one

`org.homeroll.drime` is the app people have. `dev.saurabhbansal.fotos` is the new one, for TestFlight and the App Store (chosen by the owner on 31 December 2026; Fotos for Android has the
same). For iOS these are two apps. Both can be on an iPhone at the same time, and neither can read the other's data. So the old one writes everything into a file, once, and the new one takes it over.

## What people do

1. Install the new app beside the old one.
2. Old app: tap the picture, **Move to the New App**, Export Everything, and choose Fotos in the share sheet. The old app then rests.
3. The new app opens and takes everything over by itself. Close it and open it again.
4. Sign in to Drime, and delete the old app.

Who saves the export in Files instead chooses it in the new app under **Import from the Other Fotos App**; the app then offers to delete it. Two steps can't be saved: iOS lets no app read
another's data or its sign-in, and the settings and databases are only read when the app starts.

The page is in the menu of the old app only if the new one is installed, or once `AppInfo.newApp` has a link. The apps find each other by a URL scheme that is the app ID.

## What goes along

| | |
|---|---|
| Everything in Application Support | what is backed up and where, Drime's listing, hidden and freed photos, captions, analysis, people with names and corrections, previews, pictures behind AI edits, small videos |
| All settings | also the answers about backup and people, and the ID of the device: the new app goes on as the same device in the same folder |
| Shared items that wait to be sent | |
| **Not:** the Drime sign-in, keys of AI services, connections of assistants | they are in the Keychain and don't belong into a file. Connect again |
| **Not:** logs, caches | made again |

Nothing is uploaded or analyzed again. Large previews can be left out if space is short; they are then loaded from Drime when needed.

## How it stays safe

- The old app's data is only read. It keeps everything until the owner deletes it, and "Use This App Again" goes back.
- While the file is written, and after it was saved, the old app counts as not connected (`DrimeAPI.resting`): two apps must not back up, hide and delete as the same device.
- Databases are copied by SQLite itself (`VACUUM INTO`), so they are whole although the app has them open.
- The new app checks the whole file (SHA-256) before anything counts. It refuses a file from another iPhone or photo library (photos have other IDs there), of another Drime account, or from a
  newer version, and it takes nothing over once it is in use itself.
- The import waits in `Application Support/move-in` and is moved into place at the next start, before anything opens a database. Interrupted there, it goes on with the start after.
- The file is **not encrypted** and holds small pictures of hidden photos and the names of people. Both apps say so.

## Files

`MoveBox` (the file, what goes along), `MoveArchive` (both apps' side), `MovePage` (the pages). Tests: `scripts/check-move.swift`, `HiddenSelfTest.moving`, and
`scripts/check-move-apps.sh`, which installs both apps in a simulator and moves data between them (`.github/workflows/move.yml`).

## Building the new app

- `scripts/store-build.sh` always builds the new ID.
- For a signer app: `./build-ipa.sh --new-id`, or *Build IPA*, Run workflow, with "new ID" ticked. Nothing is published by that.

## To try on an iPhone before anybody is told to move

- [ ] both apps side by side, export and import with the real library: how long, how much space
- [ ] the backup says that nothing is left to upload, and Drime's space hasn't grown
- [ ] hidden, freed and edited photos, albums, captions, names of people, search, settings, pins
- [ ] widget and share menu of the new app
- [ ] the old app rests, also the next morning
