# Several devices, one Drime account, and more clouds: the shared files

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
| `Camera uploads/drime-photos-hidden.json` | the hidden list, version 2 (section 8) |
| `Camera uploads/fotos-android.json` | favorites, captions and albums, of all devices (section 7) |
| `Camera uploads/fotos-relied-<deviceId>.json` | the files in Drime one device can't do without (section 9) |
| `Camera uploads/<device>/…` | the photos of one device |
| `Fotos/analysis-v2-<deviceId>-<number>.deflate` | the analysis of one device, in parts (section 4) |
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
| `deviceId` | Required. A UUID in small letters, made once per device: a random one, or one derived from an ID the system gives this app on this device. It survives an update and, where the system allows it, a reinstall. It must not travel to another phone with a backup. |
| `platform` | `ios` or `android` |
| `displayName` | What people see. Can be changed at any time; the folder keeps its name. |
| `model` | The maker's name of the model, for people who can't tell two devices apart |
| `folderId`, `folderPath` | This device's backup folder. Both missing: it has none, because nothing was uploaded from it yet. The ID counts, the path is for people and for a folder that was made anew. The path starts at the top of the workspace. |
| `claimedAt` | When the device took this folder |
| `changedAt` | When this entry was changed last |
| `lastSeen` | When the device last looked at the library. Written at most once a day. |
| `replaces` | IDs of devices whose folder this one took over, because the owner said it takes their place |
| `workspaceId` | Only if the folder lies in another workspace than this file (installs from before section 1) |
| `earlierFolders` | IDs of folders this device backed up to before |

All times are seconds since 1970, in UTC, with fractions.

### Reading and writing

- A device changes only its own entry. It keeps the entries of all others, and every field it does not know, exactly as they are.
- What counts as a copy: `fotos-devices.json` and `fotos-devices (<n>).json`, without regard to capitals.
  (A number is written only where the plain name belongs to a file the device has not read or could not understand: uploading under that name would erase it.
  Older versions expected Drime to add one.)
- To write: read every copy of the file, combine them, change your own entry, upload the result as a new file, let Drime prove it
  (`verify-integrity`), then move the copies you have read to the trash. Never one you have not read, or could not understand, and never the ID
  the upload has just returned.
- **Drime does not number a name that is taken.** The file that had it is gone for good, not even in the trash (measured on 2 January 2027). So of two devices that
  write at the same moment, what one of them wrote is lost. Therefore every device looks at the file again the next time it uses the library, and writes again if its own
  part is missing or older than what it knows. Nothing that only this file knows may be needed to do that.
- Several copies can still be there (from older versions, or under another name). Combine: per `deviceId` the entry with the later `changedAt`.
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
  (`Camera uploads` itself is not made for that. Without it there is no library yet, and the entry waits for it.)
- Existing folders are never renamed.
- A device that was updated from an older version keeps the folder it has used, if its own backup has sent something there.

## 3. How a further device behaves

- Backup starts switched off, and the owner is asked. Everything else works at once and for all devices: hide, delete, edit, favorite, albums, search.
- Hiding a photo that is not in Drime yet uploads it, also with the backup off. The app says so before.
- The same content (SHA-256) counts as backed up wherever in the library's workspace it lies, without any other condition: nothing is uploaded twice.
- Without a proof of the content, photos on the device are compared with files in Drime by name and size. If the file lies in **another device's** folder, the capture time has to be the same as well.
  Files of another form (an edit, a JPEG of a HEIC) in another device's folder only count for a photo whose original was found in that same folder.
- An edit is saved beside the original only in this device's own folder. Else it goes into this device's folder.
- A replaced edit is moved to the trash only if no other device is known. Else it stays as a further version of the photo.
- An upload never takes a name that another file in the folder has, because that file would be gone for good:
  - in the device's own folder the plain name, or `name (1).ext`, `name (2).ext` …, chosen with a listing of the folder that is at most a quarter of an hour old, and with the
    names of uploads that are still under way, also after the app was ended;
  - wherever several people or programs write (shared albums, files shared to the app from other apps) `<name>-<first 8 digits of the SHA-256, small letters>.<ext>`. If a file of
    that name and content is there already, it is the same photo and is not sent again;
  - before Drime copies a file into a shared album (a copy keeps its name), a file of that name in the owner's own album is renamed first, to `<name>-<8 digits>.<ext>` or
    `<name>-<its ID>.<ext>`. In somebody else's album, or if Drime refuses, the photo is sent under the name of the point before.
- Before a photo leaves the device (Free Up Space, Hide), Drime is asked once more about each of its files: it must be there, out of the trash, and so must every folder above it up
  to the top of the workspace. Nobody relies on Drime saying something about files inside a trashed folder.
- A backed-up photo whose file was deleted in Drime is not sent again by itself. Both apps list it as "Deleted in Drime" with a button. If the same content lies elsewhere in the
  library, that file takes its place.
- Signing out ends only the sign-in of the device in hand (the **access** token is revoked; revoking the refresh token would end all of them).

- Android writes `fotos-android.json` before its folder appears, as before: iPhone versions from before this page take over the only folder there is if that
  file is missing.

## 4. The analysis: `analysis-v2-<deviceId>-<number>.deflate`

Each device writes only its own parts, so two devices can never overwrite each other. A part is JSON, compressed as a raw deflate stream (RFC 1951, without
a zlib or gzip header: `.zlib` of Apple's Compression, `Inflater(true)` in Java and Kotlin, `ZLibDecoder(raw: true)` in Dart).

```json
{
  "version": 2, "device": "0b7c…", "part": 7, "base": false,
  "finds":  ["labels", "text", "faces"],
  "items":  { "<sha256>": { "labels": {"beach": 0.8}, "text": "", "categories": [], "faces": 0, "version": 1 } },
  "faces":  { "<sha256>": [ { "x": 0.3, "y": 0.2, "w": 0.2, "h": 0.25, "q": 0.9, "e": "<base64>", "p": "<person>" } ] },
  "clip":   { "<sha256>": "<base64>" },
  "clipModel": "mobileclip",
  "people": [ { "id": "…", "name": "", "hidden": false, "favorite": false, "created": 820000000.0 } ],
  "faceAlignment": 3
}
```

- `<number>` grows by one with each part and has at least four digits (`0007`). `device` and `part` **in** the file count, not its name.
- A part holds only what is new or changed since the last one. `people` is always the whole list. Without a yes to people in Drime, `faces` and `people` are missing and
  the items say nothing about faces.
- Reading: from the newest part with `base: true` on, in the order of `part`; for each SHA-256 the later part counts. A part without `people` changes nothing about faces.
  A part that is missing or can't be read is left out.
- After 20 parts the device puts them together: it reads its own parts, adds what it knows, uploads one part with `base: true`, lets Drime prove it, and then
  moves the older ones to the trash. Nothing that only the parts know may get lost with that.
- Between devices, and with `analysis-v1.lzfse`: what this device found itself comes first. From the others it takes what it does not have.
- Deleting people in Drime goes through **all** files, `analysis-v1.lzfse` and the other devices' parts too. A device that finds its parts replaced writes a new `base`.

The values:

- SHA-256 as 64 hexadecimal digits in small letters.
- In an item `labels`, `text`, `categories`, `faces` (a number) and `version` are required, in a face `x`, `y`, `w`, `h` and `q`, in a person `id`, `name`, `hidden`,
  `favorite` and `created`. One entry without them can make the whole part unreadable for the iPhone.
- `finds` says what the device looked for. Missing: all three. The iPhone takes items only from parts with `labels`: a photo without labels would else count as looked at.
- `created` is in seconds since **2001-01-01** UTC (978307200 less than since 1970). It is the only time in these files that is.
- Boxes of faces go from 0 to 1, from the top left corner of the picture as it is shown.
- Vectors, before base64: one signed byte per number, scaled so that the largest one is 127. A face's (`e`, `v`) is only that, and gets the length 1 again when read
  (`DetectedFace.pack`). A picture's (`clip`) has the scale in front, a 32-bit float, little-endian: number = byte × scale (`CLIPEncoder.pack`).
- `clipModel` names the model of the picture vectors. Missing: `mobileclip`. Android writes `clip-vit-b32-laion2b`. Vectors of another model than one's own are left out, they can't be compared.
- A face names its model in `k` (missing: the one iPhone used first). `faceAlignment` says how faces are cut out for the model. 3 is the iPhone's way. A device that cuts them
  out differently must not write 3, unless it was tested that the vectors match.

What Android does differently:

- It finds text and faces, no labels: its `finds` is `["text"]`, or `["text", "faces"]` with a yes to people in Drime. An iPhone takes the names, birthdays
  and who is on a photo from its parts, and looks at the photos itself.
- Its items have two more fields, which are optional and only Android reads. `boxes`: where each line of `text` is on the picture, one list per line of eight
  numbers for the corners and one for how sure it is, all from 0 to 10,000. `edge`: the longer side in pixels of the picture that was looked at.
- It names the model of its faces in `k` (`ghostface1`) and writes no `faceAlignment`.
- From an iPhone's parts it takes names, birthdays, who is on a photo and who is not, and gives them to the faces it finds itself in the same place.
- It has no way to unpack `analysis-v1.lzfse`. People in that file can only be deleted on an iPhone; Android says so where people are deleted.

The name starts with `analysis-v` because older versions recognise the app's folder by that. `analysis-v1` stays what it is, so an older
version on another device goes on as before.

## 5. Shared albums: likes, comments and what is hidden

### Likes and comments

Both apps use Drime's own comments, so they are the same in the apps and on Drime's website. The calls are in `App/Sharing/DrimeComments.swift` (Drime doesn't
document them; `LiveCheck` tests them).

- A **like** is a comment that is nothing but a 👍. A reader ignores the skin colour, U+FE0F and spaces around it, and counts each person once.
- To like: `POST comments/add` with `👍`. To take it back: delete all of one's own 👍 comments on that photo.
- A thumb for several photos that were added together goes to the first of them that is shown, once.
- Everything else is a comment. Answers to a comment are shown like comments.

### `Fotos/Shared/shared-hidden-<deviceId>.json`

Whom the owner blocked, what they hid, and which albums of other people they let in. In the personal workspace, like the shared albums.

```json
{ "version": 1, "entries": [
  { "kind": "person", "id": 12, "hidden": true, "at": 1798650000.0, "name": "…" },
  { "kind": "album", "id": 34, "hidden": false, "at": 1798650000.0 }
] }
```

- `kind`: `person` (Drime's number of the account), `album` (of the folder), `photo` (of the file), `comment`. Entries of an unknown kind are kept.
- `hidden`: `true` = not to be seen, `false` = let in, or let in again. `at`: seconds since 1970. `name`: only for the list of what is hidden.
- Each device writes one file with everything it knows and replaces only its own. Readers combine all files: for each `kind` and `id` the later `at` counts,
  at the same time `true`. A change gets an `at` later than the entry it replaces, also with a slow clock.
- A blocked person: their albums, and their photos, likes and comments in all albums, are not shown. Nothing changes in Drime and nobody is told.
- An album of somebody else without an entry is an invitation: only its name and its owner are shown until it is let in.

## 6. Moving to another app ID

Fotos for iPhone moves to a new app ID once, through a file on the iPhone and not through Drime ([new-app-id.md](new-app-id.md)). The new app keeps the `deviceId` and the folder
of the old one, so for all other devices nothing changes. The old app does nothing any more from then on.

## 7. Favorites, captions and albums: `fotos-android.json`

What people say about photos in the app. Fotos for Android made this file, so it has that name; it can't be changed any more. The iPhone reads and writes it as well
(fotos-android [#16](https://github.com/saurabhhbansal/fotos-android/issues/16)). The rules are in `App/Drime/LibraryNotes.swift`, tested by `scripts/check-notes.swift`.

```json
{
  "version": 1,
  "photos": { "<file>": { "hash": "<sha256>", "favorite": [true, 1798650000.5], "description": ["At the lake", 1798650000.5] } },
  "albums": { "<id>": { "name": ["Trip", 1798650000.5], "created": [1798650000000, 1798650000.5], "photos": { "<file>": [true, 1798650000.5] } } },
  "stacks": { }
}
```

- `<file>` is Drime's ID of the file, as text. A leaf is always `[value, time of the change]`, the time in seconds since 1970 with fractions. `hash` is no leaf: it is the SHA-256 of the file.
- **Photos:** `favorite` (true, false), `description` (text; `null` or empty: none). Android also has `rating`, `taken`, `place`, `archived` and `editedFile`.
- **Albums:** `<id>` is a UUID in small letters. `name`, `description`, `created` (here the value is in **milliseconds** since 1970), `order` (`desc` newest first, also if missing; `asc`), `cover` (ID of
  a file, a number), `apple` (true: an album of Apple's Photos on an iPhone), `excluded` (true: kept out of All Photos), `pinned`, `deleted` (true: gone; the entry stays, or an older copy would bring it back). In `photos`, `true` is in the album and
  `false` was taken out.
- **Combining** goes leaf by leaf: the later time counts, at the same time the value whose JSON text sorts later. A branch only one side has is taken over whole. If something is a leaf on one side
  and a branch on the other, everybody keeps their own.
- A change gets the time now, but always at least 0.001 later than the leaf it replaces.
- **Everything a device doesn't know stays as it is**, in every branch. If `version` is above 1, the file is only read.
- What counts as a copy, and how to write: as in section 2. `fotos-android (<n>).json` is a copy as well. Should the new file have got such a name, the
  iPhone leaves the copies before it: older versions for Android only find the plain name.

### Which photo is meant

- A photo is found by the ID of its file. If nothing is noted under that ID, notes with the same `hash` count.
- Who notes something under a new ID first copies what was noted for the same content, because from then on only the new entry counts.
- The iPhone shows several files as one photo (original, edited version, the same content twice). It reads what was said last about any of them, writes under the original, and changes the
  same leaf where another of these files has it.
- Hidden photos: the iPhone neither tells nor takes over anything about them until they are shown again.

### What the iPhone does differently

- **It never makes this file.** Without an Android phone in the library there is none, and nothing about favorites or captions leaves the iPhone. Android goes on writing it before its folder
  appears (section 3).
- Its favorites are those of Apple's Photos, its captions are its own or, since iOS 27, those of Photos. They have no time. So it remembers what both sides said when they last agreed: who moved
  away from that is the one that changed something. If they never met, a favorite on one side becomes one on both. If a caption was written on both sides, both stay, one below the other.
- Albums made on Android are shown in Albums beside those of Apple's Photos and can be changed there. They are not made in Photos, which can't hold photos that are only in Drime. A photo added
  before its backup is noted here as soon as it is in Drime.
- **Albums of Apple's Photos** get an entry each, with `apple`, once one of their photos is in Drime. Name and photos then go both ways, by what both sides had when they last agreed. What is only in
  Drime stays in this file and shows in the album in the app, not in Apple's Photos. Albums synced from a computer, shared and smart albums are not in it.
  After a reinstall and on another iPhone, an album takes the `apple` entry of the same name, and both have all photos.
- Deleted on another device: iOS asks before the album is deleted in Photos. After a no it stays on that iPhone only. Deleted in Photos: `deleted` is noted, unless all albums are gone at once.
- Order, key photo and `excluded` of these albums are not shared. `rating`, `archived`, `pinned`, `stacks` and an album's `description` are kept and not shown.
- `taken` (ISO 8601 with the zone) and `place` (`[latitude, longitude]`, `null`: none) are written when somebody corrects a photo on the iPhone whose original is only in Drime. Drime's
  own metadata of all its files gets the same. What another device says there is kept and not shown yet.

### What Android has to do

- Nothing more for the albums of Apple's Photos: they are albums like its own. `apple` has to stay in the entry.
- Expect leaves from an iPhone: also `description` with the value `null`, and whole seconds in a time.

## 8. The hidden list: `drime-photos-hidden.json`

```json
{
  "version": 2,
  "entries": [123456],
  "hashes": ["<sha256>"],
  "marks": [ { "e": 123456, "s": "<sha256>", "h": true, "t": 1798650000.5 } ],
  "contents": [ { "s": "<sha256>", "h": false, "t": 1798650000.5 } ]
}
```

- `marks`: one per file that was hidden (`h` true) or shown again (false), by Drime's ID (`e`), with the SHA-256 if it is known (`s`) and the time of the change (`t`, seconds since 1970).
- `entries` and `hashes`: what is hidden now, for versions that know nothing else.
- Copies: also `drime-photos-hidden (<n>).json`, written beside one that can't be read. The same goes for `drime-photos-folders.json`.
- `contents` (optional, since January 2027): the same as `marks` for a photo that is known by its content only, because no file in Drime is known for it. Left out if it would be empty.
- Combining: for each file, and for each content, the later `t` counts, at the same time hidden.
- A hash that is in `hashes` but neither in `marks` nor in `contents` comes from a list of version 1: hidden, with the time the file was written. Who writes the list gives it an
  entry in `contents` with that time, so it does not move any further.
- A device keeps and writes back what it reads, also about photos it does not know. Who writes combines with the list in Drime first.

## 9. Deleted in the phone's own gallery

A backed-up photo that its owner deletes in Apple's Photos or the Android gallery goes to Drime's trash as well (owner, 2 January 2027). Never for
good, and only when the app is sure that a person deleted it.

### What counts as deleted

- **iPhone**: Photos' history of changes names the photo as deleted, it is not in the library, and the app itself didn't remove it. The history is
  followed from the first start of a version that knows this rule. **Android**: the photo is in MediaStore's trash.
- The app notes what it removes itself (Free Up Space, hiding, merging, putting originals back) before the system asks. That never counts.
- Nothing counts without access to every photo, while the library can't be read completely, or after the history was lost (reinstall, another phone,
  another app ID): the app starts afresh then.
- A photo that is gone without that proof (deleted before the update, moved to a locked folder or a computer) is collected and offered with one
  tap (Android doesn't offer what vanished before the update). Nothing happens by itself.
- With the backup switched off the app asks as well.
- **Not visible is not deleted.** iOS gives no app the photos in Apple's Hidden album while it is locked. A photo that is merely not found stays in
  `uses`, and keeps files it shares with another photo. Offered with one tap it is apart from the ones known to be deleted, and the app says so.
- Two Fotos apps on one iPhone (the old and the new app ID) have the same device ID. The one the owner goes back to starts afresh, and what this
  device's own list calls `freed` while the app still takes it for a photo on the iPhone was removed by the other one: never a deletion.
- What is deleted in the app itself leaves the gallery, too: that is settled. Restored from Drime's trash, it is not deleted again.
- The small copy of a freed photo counts like the photo.
- If a photo of the same name and capture time is on the phone and not known to the backup yet, the app waits until it is.

### `fotos-relied-<deviceId>.json`

An iPhone and an iPad with iCloud Photos share one library: Free Up Space on one looks like a deletion on the other. So each device says what it needs.

```json
{ "version": 1, "deviceId": "0b7c…", "at": 1798650000.0, "freed": [123], "uses": [456], "unused": [{ "deviceId": "77aa…", "at": 1798650000.0 }] }
```

| Field | |
|---|---|
| `freed` | File entries whose only original is in Drime, because this device removed it: freed and hidden photos with all their files. **Written before the originals are removed**, taken out only once they are back on the device or deleted by the owner. After a reinstall, what was said before stays as long as the device knows nothing else about it. |
| `uses` | File entries outside this device's own folder that its photos rely on. As long as a device can't see all its photos (access to some only, a memory card that is out, not all read yet), it **takes nothing out**, also when it writes its list for another reason. |
| `unused` | Devices the owner says they no longer use, and when they said so. It ends when that device's `lastSeen` is later. |
| `at` | When this was written. At least once a week while the app is used. |

Only the device itself writes its file. Unknown fields are written back.

### Before a file goes to the trash

1. One hour has passed since the deletion was noticed, and the photo is still gone.
2. The lists of all other devices in `fotos-devices.json` were read just now. One without a list (an older version), or whose list can't be read: nothing
   happens by itself, the app offers it with one tap. Devices in `unused`, and those another device `replaces`, are left out. A list whose device is missing in `fotos-devices.json` still counts.
3. Files that lie in another device's folder stay: that device decides. Nobody is left to decide about the folder of a device in `unused`: its
   files are treated like those of no device. Files in a folder nobody has claimed (a phone with an
   older version) only go when the owner says so.
4. An original that is in another device's `freed` was not deleted but freed there: it is shown as only in Drime. If it is the small copy that was
   deleted, the app waits until the other device has noticed it too.
5. A file in another device's `uses` waits until it is gone from there. A list older than 30 days no longer counts for this, but its `freed` always does.
6. Files that another photo of this device needs stay.
7. More than 100 photos at once, or more than a quarter of the backed-up ones (and at least 10): the app asks once.

Recovered in the gallery within 60 days: its files come back from Drime's trash, or it is backed up again.

## 10. More than one cloud

Fotos can keep a library on several clouds and drives ([fotos#233](https://github.com/saurabhhbansal/fotos/issues/233)). Sections 1 to 7 stay as they are:
**Drime's files are not changed**, and they go on naming photos by Drime's own file IDs. What is not tied to Drime is in the new files below. The rules are
in `App/Cloud/`, tested by `scripts/check-clouds.swift`.

### On every cloud

- The paths are those of Drime: `Camera uploads/<device>/…` for photos, the shared files in `Camera uploads`. On a cloud other than Drime they start in
  Fotos' own folder there, and nothing outside it is read or touched.
- **A photo's file is never replaced.** It is created under a free name (`IMG_0001 (1).JPG`), also where the cloud would overwrite by itself, as Drime does
  with a name that is taken. A copy counts once the
  cloud has proven its SHA-256, by its own checksum or by reading the file back.
- A device changes only its own files. To know the whole, read every reachable cloud, combine, and write your own files to all of them. The lists of the
  main cloud are never copied over those of another.
- **Trash:** where a cloud's own trash can list, restore and delete single files and keeps them 30 days, it is used. Elsewhere a deleted file is moved to
  `.fotos-trash/<seconds since 1970 of the delete>/<path>`, and back to `<path>` to restore it (under a free name if that one is taken).
  The 30 days count for each copy from the day it went into the trash.
- Thumbnails: `Fotos/thumbs/<first two of the SHA-256>/<sha256>.jpg`, removed with the last copy of their photo.

### `Camera uploads/fotos-library.json`

Which library this is and where it is. It is **made when a second cloud is connected**: a library without it is on Drime only.

```json
{
  "version": 1,
  "libraryId": "5f0c…",
  "createdAt": 1798650000.0,
  "clouds": [
    { "cloudId": "9a1e…", "kind": "drime", "addedAt": 1798650000.0, "changedAt": 1798650000.0 },
    { "cloudId": "c44b…", "kind": "pCloud", "addedAt": 1798650000.0, "changedAt": 1798650000.0 },
    { "cloudId": "77d0…", "kind": "usb", "device": "0b7c…", "addedAt": 1798650000.0, "changedAt": 1798650000.0 }
  ],
  "main": { "cloudId": "9a1e…", "changedAt": 1798650000.0 }
}
```

- `libraryId`, `cloudId`: UUIDs in small letters. `kind`: `drime`, `pCloud`, `koofr`, `oneDrive`, `dropbox`, `googleDrive`, `s3`, `usb`.
- `device`: only that device uses this cloud (a USB drive). All others have nothing to do with it.
- A cloud that was removed keeps its entry, with `removedAt`. Its files stay where they are.
- What counts as a copy and how to write: as in section 2 (`fotos-library (<n>).json` too). In Drime the new file takes the old one's place, so of two
  devices writing at once one is lost: a device keeps the list it last knew, combines it with what it reads, and writes again when something is missing there.
  Combining: per `cloudId` the entry with the later `changedAt`, `main` the later one, `libraryId` the one with the earlier `createdAt`. Unknown fields
  are kept.
- **Every app from this version on reads it right before it takes originals off the phone** (Free Up Space, and hidden photos leaving the gallery).
  If it names a cloud that this app can't check, or `version` is above 1, or a copy can't be understood: **free nothing and finish no hide**, and say so.
  Backing up and hiding inside the app go on. Versions from before this page can't be changed.

### `Camera uploads/fotos-deletions-<deviceId>.json`

What was deleted, restored and added again, so that a cloud that was away is not mistaken for one that lost files, and deleted photos don't come back.

```json
{ "version": 1, "entries": [ { "photo": "<photo ID>", "action": "delete", "at": 1798650000.0 } ] }
```

- `action`: `delete` (into the trash), `restore` (out of it, and also: the same photo was added again), `purge` (gone for good).
- Each device keeps one file with its own actions, adds to it and never drops an entry. For each photo the later `at` counts; at the same time `restore`
  before `delete` before `purge`. An entry of an unknown action is kept and counts as `restore`: nothing is removed because of it.
- A file that is missing on a cloud and not deleted by this log **disappeared**: the other copies are kept, and the owner decides to restore or delete.

### `Camera uploads/fotos-index-<deviceId>-<number>.deflate`

What Drime or the phone knows about each photo, so that any cloud can stand alone. Parts as in section 4 (`base`, numbered, put together after 20).
It is written once a second cloud is connected.

```json
{
  "version": 1, "device": "0b7c…", "part": 1, "base": true,
  "photos": {
    "<photo ID>": {
      "sha256": "<sha256>", "path": "Camera uploads/iPhone/IMG_0001.HEIC", "size": 1234, "taken": 1798650000.0, "offset": 19800,
      "latitude": 0.0, "longitude": 0.0, "live": "<path of the motion>", "edited": "<path of the edit>",
      "favorite": [true, 1798650000.0], "description": ["At the lake", 1798650000.0], "hidden": [false, 1798650000.0],
      "albums": { "<album ID>": [true, 1798650000.0] }
    }
  },
  "albums": { "<album ID>": { "name": ["Trip", 1798650000.0] } }
}
```

- **Photo ID:** a text that never changes, not a cloud's file number. A photo keeps the ID the app already uses for it (a UUID, or `drime-<number>` for one
  that is only in Drime). Another device that has the same content under another ID matches it by SHA-256. The same content can be two photos.
- An entry stays after its photo was deleted: a cloud that was away still has to move its copy to the trash.
- Values written as `[value, time]` and the album entries combine as in section 7. For the other fields the later part of the latest writer counts.
  Unknown fields are kept.

### Freeing space with several clouds

- Backed up: on **none**, on **some** or on **all** of the library's clouds.
- Originals leave the phone only when every cloud has a proven copy. A cloud that has been full, signed out or unreachable for **3 days** is paused and no
  longer waited for, and it is filled again when it is back. Never without at least one proven copy.
- Waited for however long it takes: a cloud this phone never signed in to, and a drive set up on this phone (it must be plugged in).
- A cloud that suddenly misses much (at least 20 files and a fifth of what it held) or has another `libraryId` is **broken**, not a deletion: nothing is
  deleted or offered for deletion because of it.

### A cloud that already holds a library

- The same `libraryId`: ask once, then use it. Each device keeps its own folder.
- **Almost this device's:** a folder with this `deviceId`; or one of the same kind of device (iPhone, iPad, Android), whose device has not used it for
  30 days, and of which at least half of the smaller side is the same content as on this device (with fewer than 20 photos to compare: no). Offer to merge, never without a yes.
  Merging is noted in `replaces` and `earlierFolders`, and moves, renames and deletes nothing.
- Anything else is a **different** library: never merged. This library gets a folder of its own beside it, and the other is not shown, changed or deleted.
