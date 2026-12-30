# Several devices, one Drime account: the shared files

Fotos for iPhone and Fotos for Android read and write the same files in Drime. This page is the agreement between both apps
(iPhone [#207](https://github.com/saurabhhbansal/fotos/issues/207), Android [#39](https://github.com/saurabhhbansal/fotos-android/issues/39)).
Change it first, then the code of both apps. The rules are in `App/Drime/DeviceList.swift` and `App/Intelligence/AnalysisParts.swift`, their tests in
`scripts/check-devices.swift` and `scripts/check-analysis-parts.swift`.

## 1. One workspace is one library

- A library lives in exactly one Drime workspace: `0` (personal) or the one chosen at setup. Every call names that workspace: the listing, the
  search by content, the trash, the hidden list, the analysis and the files below.
- The library is chosen before the first backup. To change it: sign out, sign in, choose again.
- Somebody who wants a library of their own on the same account takes another workspace. The apps only offer workspaces that exist (creating one
  needs a permission the apps don't ask for; it is done in Drime).
- Shared albums belong to the account, not to a library. They stay in the personal workspace.
- An install from before this rule, with backup folders in several workspaces, keeps showing all of them. Nothing may vanish with an update.

| In the workspace of the library | What |
|---|---|
| `Camera uploads/fotos-devices.json` | the devices (section 2) |
| `Camera uploads/drime-photos-folders.json` | every folder a backup ever went to outside `Camera uploads` (as before) |
| `Camera uploads/drime-photos-hidden.json` | the hidden list, version 2 (as before) |
| `Camera uploads/fotos-android.json` | Android's favorites, captions and albums (as before) |
| `Camera uploads/<device>/…` | the photos of one device |
| `Fotos/analysis-v2-<deviceId>-<number>.lzfse` | the analysis of one device, in parts (section 4) |
| `Fotos/analysis-v1.lzfse` | the analysis of versions before this one: read, never written or removed by newer versions |

`Fotos` can also be called `HomeRoll Drime` or `Fotos App` (`AppFolder`).

## 2. `fotos-devices.json`

```json
{
  "version": 1,
  "devices": [
    {
      "deviceId": "0b7c1c0e-6f0e-4a53-9a55-6c1f0e6f5a11",
      "platform": "ios",
      "displayName": "iPhone 17 Pro",
      "model": "iPhone18,1",
      "folderId": 123456,
      "folderPath": "Camera uploads/iPhone 17 Pro",
      "claimedAt": 1798650000.0,
      "changedAt": 1798650000.0,
      "lastSeen": 1798650000.0,
      "replaces": ["…"],
      "earlierFolders": [123455]
    }
  ]
}
```

| Field | |
|---|---|
| `deviceId` | Required. A random UUID in small letters, made once per device. It survives an update and, where the system allows it, a reinstall. It must not travel to another phone with a backup. |
| `platform` | `ios` or `android` |
| `displayName` | What people see. Can be changed at any time; the folder keeps its name. |
| `model` | The maker's name of the model, for people who can't tell two devices apart |
| `folderId`, `folderPath` | This device's backup folder. Both missing: it has none, because nothing was uploaded from it yet. The ID counts, the path is for people and for a folder that was made anew. The path starts at the top of the workspace. |
| `claimedAt` | When the device took this folder |
| `changedAt` | When this entry was changed last |
| `lastSeen` | When the device last looked at the library. Written at most once a day. |
| `replaces` | IDs of devices whose folder this one took over, because the owner said it takes their place |
| `earlierFolders` | IDs of folders this device backed up to before |

All times are seconds since 1970, in UTC, with fractions.

### Reading and writing

- A device changes only its own entry. It keeps the entries of all others, and every field it does not know, exactly as they are.
- To write: read every copy of the file, combine them, change your own entry, upload the result as a new file, let Drime prove it
  (`verify-integrity`), then move the copies you have read to the trash. Never one you have not read, or could not understand.
- Several copies are normal after two devices wrote at the same time. Combine: per `deviceId` the entry with the later `changedAt`.
- A file that can't be read is left alone and stops nothing: a device then works as if it were the only one it knows of, and takes no folder that is there already.
- An entry is never removed by another device.

### Whose folder is it

- Two entries want the same folder if they have the same `folderId`, or, where one has no ID, the same `folderPath` without regard to capitals.
- It belongs to the device that names the other in `replaces`, else to the earlier `claimedAt`, else to the smaller `deviceId`.
- Who does not get it makes a folder of its own and notes the old one in `earlierFolders`. Files stay where they are.
- A folder in `Camera uploads` that no entry names was made by an older version, by Drime's own app or by hand. No device takes it by itself. The setup page
  offers it ("this is my folder from before").

### A device's folder

- Every device has its own. The first one keeps the plain name (`iPhone 17 Pro`), a later one with a name that is taken gets ` (2)`, ` (3)` …
- It is made when the first file is uploaded, not before. The entry is written as soon as the device uses the library, without a folder.
- Existing folders are never renamed.
- A device that was updated from an older version keeps the folder it has used, if its own backup has sent something there.

## 3. How a further device behaves

- Backup starts switched off, and the owner is asked. Everything else works at once and for all devices: hide, delete, edit, favorite, albums, search.
- Hiding a photo that is not in Drime yet uploads it, also with the backup off. The app says so before.
- Photos on the device are compared with files in Drime by name and size. If the file lies in **another device's** folder, the capture time has to be the same as well.
  Files of another form (an edit, a JPEG of a HEIC) in another device's folder only count for a photo whose original was found in that same folder.
- An edit is saved beside the original only in this device's own folder. Else it goes into this device's folder.
- A replaced edit is moved to the trash only if no other device is known. Else it stays as a further version of the photo.
- Signing out ends only the sign-in of the device in hand (the **access** token is revoked; revoking the refresh token would end all of them).

## 4. The analysis: `analysis-v2-<deviceId>-<number>.lzfse`

Each device writes only its own parts, so two devices can never overwrite each other. The content of a part is that of `analysis-v1.lzfse` (JSON, compressed
with LZFSE), plus three fields:

```json
{
  "version": 2, "device": "0b7c…", "part": 7, "base": false,
  "items":  { "<sha256>": { … } },
  "faces":  { "<sha256>": [ … ] },
  "clip":   { "<sha256>": "<base64>" },
  "people": [ … ],
  "faceAlignment": 3
}
```

- `<number>` grows by one with each part and has at least four digits (`0007`). Drime may add ` (1)` to a name: what is **in** the part counts.
- A part holds only what is new or changed since the last one. `people` is always the whole list. Without a yes to people in Drime, `faces` and `people` are missing and
  the items say nothing about faces.
- Reading: from the newest part with `base: true` on, in the order of `part`; for each SHA-256 the later part counts. A part without `people` changes nothing about faces.
  A part that is missing or can't be read is left out.
- After 20 parts the device puts them together: it reads its own parts, adds what it knows, uploads one part with `base: true`, lets Drime prove it, and then
  moves the older ones to the trash. Nothing that only the parts know may get lost with that.
- Between devices, and with `analysis-v1.lzfse`: what this device found itself comes first. From the others it takes what it does not have.
- Deleting people in Drime goes through **all** files, `analysis-v1.lzfse` and the other devices' parts too. A device that finds its parts replaced writes a new `base`.

The name starts with `analysis-v` because older versions recognise the app's folder by that. `analysis-v1` stays what it is, so an older
version on another device goes on as before.
