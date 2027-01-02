# Rules for this repository

Read HANDOVER.md first (state, architecture, open items).

## The owner's data must survive every update (hard rule)

The owner uses the app daily; an update must never lose backup progress, previews, analysis or people.

- Two app IDs (owner, 31 Dec 2026), built from the same code (`FOTOS_ID` in `project.yml`): `org.homeroll.drime` is the app people have, `dev.saurabhbansal.fotos` the new one for
  TestFlight and the App Store. Each with `.share`, `.widget` and `group.<ID>`. Never change either: the app container (ledger, previews, analysis) belongs to it, and an update
  must always have the ID of the app it updates. Data goes from the old app to the new one once, by the owner's hand (`MoveArchive`, `docs/new-app-id.md`).
- What is stored later has to move as well. `MoveBox` takes everything in Application Support and all settings, except what `MoveBox.goes` names; anything kept elsewhere must be added there.
- Persisted data lives in `Application Support/Drime/`: `library.sqlite` (Ledger: backup records, Drime listing,
  extras), `analysis.sqlite` (VisionStore), `faces.sqlite` (FaceStore), `video-copies/`, `ai-edits/` (pictures that saved edits need), the OfflineStore previews,
  plus UserDefaults keys (`backup.*`, `optimize.*`, `freeup.*`, `analysis.*`). Never move, rename or wipe them
  on upgrade, with two exceptions asked for by the owner (no double storage):
  1. a freed item's OfflineStore previews and `video-copies/` file are removed once its compressed copy is in Photos (`StandIn`);
  2. **large** previews (`offline/preview`) clean themselves up (`PreviewPolicy`, `OfflineStore.tidy`): removed when Photos
     has just confirmed that the item, or its compressed copy, is in the library; for items only in Drime they are a cache,
     longest unseen removed first beyond the owner's limit (`offline.previewGB`; the first limit after an update is one that
     holds everything already stored) unless "Keep Large Previews Offline" (`offline.keepLarge`) is on.
  Never removed: small previews, and the large preview of a freed or hidden item without a compressed copy (its only
  offline picture). `Ledger.reset()` only on an explicit Disconnect.
- The backup folder in Drime (`backup.location`, `backup.folders`) can be changed. Every folder a backup ever went to stays in the listing
  (`BackupPlace.known`, and for other devices and reinstalls `Camera uploads/drime-photos-folders.json`): never drop one from these lists.
- `album-sync.json` (same folder) holds which photos of iCloud Shared Albums the owner syncs to Drime, and which they left out;
  a copy lies in each album's folder in Drime. Never removed because an album or a photo is missing in iCloud.
- `restore.json` (same folder) holds how far Restore Originals is, and which hidden photos it put into Apple's Hidden album (else they would come twice).
- `file-marks.json` (same folder) holds which files were looked into for ProRes and Imports (`FileMarks`); it can be made again.
- Several devices (`docs/devices-format.md`, agreed with Fotos for Android: change it there first): `Camera uploads/fotos-devices.json` lists the devices and whose folder is
  whose. A device changes only its own entry, never renames a folder and never takes over one without the owner's word. This device's ID is in the Keychain (`device-id`) and in
  `devices.*` (UserDefaults): never make a new one on an update. One library is one Drime workspace; installs from before with folders in several keep showing all.
- `clouds/` (same folder, `Clouds`) holds the other clouds this phone copies to (`connections.json`), what each was proven to hold (`state-<id>.json`),
  this device's deletions (`deletions.json`) and the list of clouds last seen (`library.json`). Their keys are in the Keychain (`cloud-<id>`). Never lose the
  deletions: a deleted photo would stay on the other clouds. A lost state only makes the clouds be looked through again; originals stay until then.
- `analysis-sent.json` and `analysis-read.json` (same folder) hold which parts of the analysis were sent to Drime and read from it; they can be made again.
  In Drime, only a device's own parts (`analysis-v2-<device>-…`) may be put together and replaced; `analysis-v1.lzfse` is only read (people are erased from all of them when asked).
- `shared-hidden.json` (same folder; in Drime one file per device, `Fotos/Shared/shared-hidden-<device>.json`) holds whom the owner blocked, what they hid in shared albums and which
  albums of others they let in: never lose it, a blocked person would come back. `album-talk.json` (likes and comments) can be read from Drime again.
- `android-notes.json` (same folder) holds favorites, captions and albums shared with Fotos for Android (`AndroidNotes`), what both sides had when they last agreed, and changes not sent yet.
  In Drime it is `Camera uploads/fotos-android.json`: other devices' words, also those this app doesn't know, are always written back.
- `Application Support/move-in/` holds an import that waits for the next start: only `MoveArchive` and `MoveBox` touch it.
- `backup-issues.json` (same folder) holds why items are not backed up yet.
- People on iOS 27 started from zero with Apple's own grouping, as the owner asked (Dec 2026): no names or corrections taken over.
  They live in `faces-apple.sqlite` and `faces-apple/`; `faces.sqlite` (iOS 26) stays where it is and is not touched. Not a precedent:
  from here on names and corrections made with Apple's grouping are kept like everything else.
- Codable structs stored there (BackupRecord, CloudItem, ItemExtra, ItemSnapshot, ContentAnalysis, EditState, DetectedFace,
  FaceRecord, PersonRecord, AnalysisFile.*): **new fields must be Optional** (synthesized decoding ignores defaults
  of non-optional fields, and a row that fails to decode is silently skipped). Never rename or retype fields.
- SQLite: only `CREATE TABLE IF NOT EXISTS` / additive `ALTER TABLE … ADD COLUMN`; never drop tables or columns.
- Bump `VisionAnalyzer.version` only when re-analysis is really needed (it re-runs the whole library at night).
- Drime is the second safety net: reconcile matches by name+size, by SHA-256 (hash/check) and by stem+capture time,
  so a reinstall re-adopts everything without uploading again.

## Public repo

Live checks run against the owner's Drime account: print counts and yes/no only – never names, emails, file names,
hashes or tokens.
