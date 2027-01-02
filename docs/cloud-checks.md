# Clouds: what still has to be checked with real accounts

The connections in `App/Cloud/` were written from each provider's documentation and client libraries and are tested against
stand-ins (`scripts/check-cloud-stores.swift`). **Nothing is released or switched on for people until it has passed here.**

## How to run the checks

1. Add the test accounts' values as repository secrets. The steps are in [fotos#233](https://github.com/saurabhhbansal/fotos/issues/233), "Step 2: exact steps
   for pCloud and Koofr": `TEST_KOOFR_EMAIL`, `TEST_KOOFR_APP_PASSWORD`, `TEST_TOKEN_PCLOUD`, `TEST_PCLOUD_HOST`.
2. Run the "Cloud live check" workflow. It uploads, downloads, trashes and removes its own files and prints yes or no only.

## Koofr

Checked by the workflow:
- [ ] Sign-in with email and app password; the account's primary storage is used.
- [ ] A taken name is never replaced: Koofr stores the new file under another name and says which (the app then removes its own upload).
- [ ] The checksum it tells (MD5) is the file's, also for a 30 MB file.
- [ ] Names with accents, emoji, `&` and `+` come back as sent.
- [ ] Download, move into `.fotos-trash` and back, remove.

To be looked at by hand:
- [ ] A move onto a file that is there: does Koofr refuse it? (The app looks first; another device could slip in between.)
- [ ] Listing a folder with many thousand files in one request (`files/tree`).
- [ ] A video of several GB in one upload.
- [ ] The answer when the storage is full (expected: 413 or 507).

## pCloud

Checked by the workflow:
- [ ] The token works in the `Authorization: Bearer` header, on the account's own server (Europe or US).
- [ ] **A taken name is never replaced** (`uploadfile` with `renameifexists`). Check this before anything else: pCloud replaces by default.
- [ ] The upload as `PUT` with the file as its body (as rclone does) works.
- [ ] `checksumfile` gives SHA-256 (Europe) or SHA-1 (US).
- [ ] `copyfile` with `noover` moves files into `.fotos-trash` and back.

To be looked at by hand:
- [ ] Registering the app: is there approval to wait for, is the redirect to `http://127.0.0.1` allowed, and can access be limited to the app's own folder?
- [ ] What `trash_list` and `trash_restore` allow with this token. If pCloud's own trash works (single restore, 30 days), use it instead of `.fotos-trash`.
- [ ] The result codes for a full account (expected 2008) and a revoked token (expected 2000 or 2094).
- [ ] Listing a folder with many thousand files (`listfolder`, recursive) and a video of several GB.

## OneDrive, Dropbox, Google Drive

No live check yet: these need a sign-in first. Each needs its app registered (a client ID; none of them needs a secret).

- [ ] Dropbox ("App folder" access): a taken name is refused (`strict_conflict`), a file above 48 MB goes up in parts, the checksum is `content_hash`.
- [ ] Dropbox: a folder's letter case in a listing (`path_display`) can differ from the one the file was made with. If it does, that file is taken for missing.
- [ ] OneDrive (`Files.ReadWrite.AppFolder`): an upload by path makes the missing folders; `quickXorHash` is told and equals the app's; a taken name
  is refused in both kinds of upload.
- [ ] OneDrive: a move with `conflictBehavior=fail` refuses a taken name.
- [ ] Google Drive (`drive.file`): a second device with the same sign-in sees the first one's files; `sha256Checksum` is told; the answer 308 between the
  parts of an upload arrives as it is.
- [ ] All three: the answer when the account is full, and when the app's access was taken back.

## Both

- [ ] Speed and rate limits of a first copy of a large library.
- [ ] A second device sharing the library: nothing is uploaded twice.
