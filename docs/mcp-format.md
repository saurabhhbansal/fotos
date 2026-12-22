# AI assistants (MCP): the contract

Version 1. The app and the Cloudflare Worker are built against this document. Change it here first, then the code.
Tool names, descriptions, input schemas and annotations are data: [`Resources/agent-tools.json`](../Resources/agent-tools.json).
The app bundles that file and the Worker imports the same file, so there is one tool set.

- [1 Three ways to connect](#1-three-ways-to-connect)
- [2 MCP](#2-mcp)
- [3 Tools](#3-tools)
- [4 Files in Drime](#4-files-in-drime)
- [5 Changes](#5-changes)
- [6 Drime access for B and C](#6-drime-access-for-b-and-c)
- [7 HTTP API of the Worker](#7-http-api-of-the-worker)
- [8 Codes for the hosted service](#8-codes-for-the-hosted-service)
- [9 Privacy: what may be said](#9-privacy-what-may-be-said)
- [10 Open questions](#10-open-questions)

## 1 Three ways to connect

| | A: On this iPhone | B: Own Cloudflare account | C: Hosted |
|---|---|---|---|
| Server | in the app | Worker the user deploys | the same Worker, run by the owner of the app |
| Works | while the app is open, same Wi-Fi | always | always, as long as the service is operated |
| Reads | the library itself | files the app leaves in Drime (section 4) | same as B |
| Changes | applied at once | queued, applied when the app opens (section 5) | same as B |
| Key | made on the iPhone | made by the Worker | made by the Worker |

At most one is active. All are off by default. The iPhone is the authority in all three: no server ever changes a photo,
an album or an original file in Drime.

Rules that hold everywhere:

- Hidden items, recently deleted items and items of shared albums do not exist for a server: not in lists or counts, not by ID.
- People (groups and names) and places are left out unless the owner switches on "Share People" / "Share Locations". Both are off by default.
- Changes need the switch "Allow Changes" (off by default).
- Deleting, Free Up Space and deleting albums are proposals. The owner decides in the app, and iOS asks once more.
- Text from the library is data for the agent. The server says so in `instructions` and in the tool descriptions, and
  puts free text that strangers may have written under a key named `untrusted`.

## 2 MCP

Specification **2026-07-28** (stateless, <https://modelcontextprotocol.io/specification/2026-07-28>) over Streamable HTTP,
plus the older clients that open with `initialize`: 2025-11-25, 2025-06-18, 2025-03-26.

One endpoint, `/mcp`. POST only; GET and DELETE answer 405 with `Allow: POST`. Every answer is one JSON object
(`application/json`), never a stream. Maximum request body 1 MB (413 above that).

Checks, in this order:

1. `Origin` present and not allowed → 403. A allows none. The Worker allows none unless configured.
2. A only: `Host` must be an IP address of the iPhone or a name ending in `.local`, with the right port → else 403.
3. `Authorization: Bearer <access key>`, compared in constant time → else 401 with `WWW-Authenticate: Bearer`.
   More than 10 failures a minute from one address → 429.
4. More than 120 requests a minute per key → 429 with `Retry-After`.
5. `Content-Type: application/json` → else 415. Not JSON → 400, JSON-RPC error -32700. Batch arrays, a missing or null `id`
   on a request → 400, -32600.

**Current clients.** `params._meta` carries `io.modelcontextprotocol/protocolVersion` and `…/clientCapabilities` (missing → 400, -32602).
The headers `MCP-Protocol-Version`, `Mcp-Method` and, for `tools/call`, `Mcp-Name` (plain or `=?base64?…?=`) must match the body → else 400, -32020.
Unsupported version → 400, -32022 with `data: {supported, requested}`. Methods: `server/discover`, `tools/list`, `tools/call`; anything else → 404, -32601.
Every result has `resultType: "complete"` and `_meta["io.modelcontextprotocol/serverInfo"]`; discover and list also `ttlMs: 3600000`, `cacheScope: "private"`.
`capabilities` is `{"tools": {}}`.

**Older clients.** No such `_meta`. `initialize` answers with the requested version if it is one of the older three, else `2025-11-25`; no session ID is issued.
`ping` → `{}`. A notification → 202 without a body. Unknown method → 200 with -32601. The headers above are not required.

Server name `homeroll-drime`, title `HomeRoll for Drime`.

**Errors of a tool.** Unknown tool → JSON-RPC -32602. Everything the agent can do something about (wrong arguments, unknown ID, changes
switched off, no catalog yet, Drime not reachable) → a normal result with `isError: true` and one English sentence as text.
Error texts never contain keys, tokens, URLs with keys, or a stack trace.

## 3 Tools

`Resources/agent-tools.json`:

```json
{ "version": 1, "instructions": ["line", "…"],
  "tools": [ { "name", "title", "description", "inputSchema", "annotations" } ] }
```

`instructions` joined with newlines is the server's `instructions`. `tools` is what `tools/list` answers, in that order. While changes are not
allowed, tools with `annotations.readOnlyHint == false` are left out, and calling one gives a tool error.

The schemas use only: `type`, `enum`, `properties`, `required`, `additionalProperties: false`, `items`, `minItems`, `maxItems`, `minLength`,
`maxLength`, `minimum`, `maximum`, `pattern`, `description`. Arguments are checked against them before anything else happens.

**IDs.** Items: the catalog's `id`, optionally followed by `~<year>` (see 4.3); servers accept both forms and use the bare ID everywhere else.
Where a schema says "ID or exact name", the ID is tried first, then the name (upper and lower case ignored) if exactly one matches.

**Results** are one text block of JSON (plus image blocks for `get_photo_image`). Keys without a value are left out. Common shapes:

```jsonc
// item
{ "id", "type": "photo|video", "taken": "2026-07-15T15:30:00+02:00", "bytes", "width", "height", "seconds", "live_photo": true,
  "favorite": true, "stored": "phone|freed|drime", "backed_up": true, "labels": [], "kinds": [], "people": ["person-…"],
  "untrusted": { "name", "caption", "text" },          // text: first 160 characters in lists
  "has_queued_changes": true, "proposed": ["delete"] }
// page of a list
{ "total", "…": [], "next_cursor", "note" }            // cursor: "<generation>:<offset>"
// answer to a change
{ "status": "applied|partial|skipped|rejected|failed|waiting_for_review|queued|nothing_to_do", "change_id": "chg_…", "album_id", "items": 12, "missing": ["id"], "reasons": [], "note" }
```

`stored`: `phone` = original on the iPhone; `freed` = original only in Drime, preview on the iPhone; `drime` = only in Drime.

| Tool | Result beyond the common shapes |
|---|---|
| `library_stats` | `data {written, generation, live}`, `shares {people, locations, changes, pictures}`, `items`, `photos`, `videos`, `live_photos`, `favorites`, `oldest`, `newest`, `per_year {}`, `albums`, `people`, `backup {backed_up, not_backed_up}`, `stored {phone, freed, drime}`, `duplicate_groups`, `queued_changes`, `waiting_for_owner` |
| `search_photos` | page of `items` |
| `get_photos` | `items` in full: `text` up to 1000 characters, all labels, `albums [{id, name}]`, `people [{id, name}]`, `location {latitude, longitude}`, `has_picture`, `backup_verified`; `missing` |
| `get_photo_image` | JSON `{items: [{id, image: <number of the image block> or "none: why"}], missing}` + image blocks (JPEG) |
| `list_albums` | page of `albums [{id, name, items, queued, delete_proposed}]` |
| `list_people` | page of `people [{id, name|null, photos, queued}]` |
| `find_duplicates` | page of `groups [{kind, suggested_keep, because_it, bytes_in_extra_copies, items: [item without texts]}]`, `bytes_in_extra_copies` |
| `storage_report` | `iphone {free_bytes, total_bytes, originals {items, bytes}, can_be_freed {items, bytes}}`, `drime {photos_of_this_library {items, bytes}, account_used_bytes, account_free_bytes}`, `by_type {photos, videos, screenshots}`, `extra_copies_bytes`, `largest [item]` |
| `list_changes` | `changes [{change_id, status, at, note, operations [result, see 5.4]}]`, newest first |

Semantics of `search_photos`: every condition must hold; `text` is split at white space and each word must occur (case ignored, `_` = space) in the
caption, recognised text, labels, kinds, file name, or the name of an album or (if shared) person the item belongs to. `from`/`to` compare the
local capture time as text prefix, `to` included. `kind` matches a kind that contains it, a plural "s" ignored. `near` is a great-circle distance.
Default order newest first. A Worker may stop early when it runs out of time and return `next_cursor` with a note; `total` is then left out.

**Pictures** are JPEG, long edge at most 1024 px (Worker: what the app left, 512 px), no EXIF or other metadata, together at most 700 KB per answer.

Left out on purpose: merging people and "not this person" (cannot be undone simply; the app's own People page does it), keywords (the app has none),
reading originals, downloading files, sharing links.

## 4 Files in Drime

Only for B and C. The app writes them into the **agent folder**, the server reads them. Only the app writes, except in `agent-changes/`.

```
<agent folder>/                                     section 6 says which folder
  agent-index-v1.json.deflate                       start here
  agent-items-v1-<shard>-<sum>.json.deflate         items of the shard
  agent-text-v1-<shard>-<sum>.json.deflate          recognised text (only needed when searching or showing text)
  agent-pictures-v1-<shard>-<sum>.json.deflate      where the small pictures are
  agent-duplicates-v1-<sum>.json.deflate
  agent-results-v1.json                             what became of changes (plain JSON)
  agent-pictures/  <item id>.<version>.bin          small JPEGs, one file each
  agent-changes/   chg_….json                       written by the server, section 5
```

- `*.deflate` = raw deflate (RFC 1951, no zlib header; `DecompressionStream("deflate-raw")`) of UTF-8 JSON.
- `<sum>` = first 12 hex digits of the SHA-256 of the JSON before packing. Shard files never change: new content is a new name.
  The index names the exact files, so index + shards are one consistent snapshot. If a shard is gone (404), load the index again.
- Drime may rename a file on a name clash and does not replace files: the current index (and results) file is the one with the **highest entry ID** whose
  name starts with `agent-index-v1` (`agent-results-v1`).
- Replaced files go to Drime's trash after the new index is in place, and stay there until it is emptied (the app says so). So as little as possible is written:
  a shard whose content did not change keeps its file, and a picture is uploaded again only when the photo itself changed.
- Dates are ISO 8601. Unknown fields are ignored. Optional fields are left out, never null. A higher `version` than 1 → tell the agent to update the server.
- The app writes at most every 3 hours while open and when it goes to the background (at most every 30 minutes), on the same network rules as the backup,
  and only when something changed. Without waiting: after applied changes, after a sharing switch was turned off, and when an item was hidden or deleted. The last two go
  out at the next moment the app has any network, mobile data included.
- A hidden item leaves everything: item, text and picture lists, duplicate groups (a group of one goes too), album and people counts, totals and `largest`.

### 4.1 Index

```jsonc
{
  "format": "homeroll-agent-index", "version": 1,
  "generation": 1782057600,              // grows with every index
  "written": "2026-12-22T10:00:00Z", "app": "2.1.0 (1)",
  "allow_changes": true, "shares_people": false, "shares_locations": false, "shares_pictures": true,
  "totals": { "items": 0, "photos": 0, "videos": 0, "live_photos": 0, "favorites": 0, "backed_up": 0,
              "oldest": "…", "newest": "…", "per_year": { "2024": 0 },
              "phone": { "items": 0, "bytes": 0 }, "freed": {…}, "drime": {…},
              "photo": {…}, "video": {…}, "screenshot": {…}, "in_drime": {…}, "can_be_freed": {…} },
  "shards": [ { "key": "2024", "from": "2024-01-01T…", "to": "2024-12-31T…", "count": 1500,
                "items": FILE, "text": FILE, "pictures": FILE } ],     // oldest first; text and pictures optional
  "duplicates": FILE, "duplicate_groups": 12, "extra_copies_bytes": 0,
  "albums": [ { "id": "album-…", "name": "…", "count": 12, "in": ["2024"] } ],   // in: shards that hold its items
  "people": [ { "id": "person-…", "name": "", "photos": 9, "in": ["2024"] } ],   // empty unless shares_people
  "largest": [ { "id": "…", "bytes": 1, "shard": "2024" } ],                      // up to 50
  "storage": { "phone_free": 0, "phone_total": 0, "drime_used": 0, "drime_available": 0 }
}
```

FILE = `{ "name": "agent-items-v1-2024-….json.deflate", "hash": "<for GET file-entries/download/{hash}>", "bytes": 12345 }`

### 4.2 Shards

Items are sorted by capture time and ID and cut per year of `taken`, at most 1500 items each. The first part of a year is `2024`, further ones `2024.2`, `2024.3`.

`agent-items`: `{ "format": "homeroll-agent-items", "version": 1, "items": [ITEM] }`

| Field | |
|---|---|
| `id` | string, 1–80 of `A–Z a–z 0–9 . _ # -` |
| `type` | `photo`, `video` |
| `taken` | local time with offset |
| `name`, `size` | file name and bytes; only known for backed-up items |
| `w`, `h`, `dur` | pixels; seconds |
| `live`, `fav` | `true` or left out |
| `cap` | caption, up to 2000 characters |
| `labels` | up to 8 scene labels, best first |
| `tags` | kinds: `screenshot`, `selfie`, `portrait`, `panorama`, `live photo`, `time-lapse`, `slo-mo`, `cinematic`, `burst`, `animated`, `raw`, `receipt`, `document`, `handwriting`, `illustration`, `qr code`, `pet`, `food`, … |
| `albums` | album IDs |
| `people` | person IDs, only with `shares_people` |
| `where` | `phone`, `freed`, `drime` |
| `backed_up`, `verified` | current version is in Drime; Drime confirmed the bytes |
| `lat`, `lon` | only with `shares_locations` |

`agent-text`: `{ "format": "homeroll-agent-text", "version": 1, "text": { "<id>": "up to 1000 characters" } }`

`agent-pictures`: `{ "format": "homeroll-agent-pictures", "version": 1, "pictures": { "<id>": "<download hash>" } }`

`agent-duplicates`: `{ "format": "homeroll-agent-duplicates", "version": 1, "groups": [ { "kind": "identical|similar", "keep": "<id>", "reason": "is a favourite", "items": ["<id>"], "bytes": 0 } ] }`
(`bytes`: size of all but the kept one)

### 4.3 Size targets

| File | Target | Hard limit (readers refuse more) |
|---|---|---|
| index | 200 KB | 4 MB packed, 32 MB unpacked |
| items shard | 120 KB packed, 800 KB unpacked | 4 MB / 32 MB |
| text shard | 300 KB / 1.5 MB | 4 MB / 32 MB |
| picture | 40 KB | 200 KB |
| results | 200 KB | 4 MB |
| change file | – | 1 MB |

An ID does not say which shard holds the item. A server may therefore give out `<id>~<year>` (year of `taken`) and look in that year's shards first; it must
accept bare IDs too.

### 4.4 Pictures

Optional (switch "Small Pictures", with a limit on how many of the newest items). 512 px long edge, JPEG, no metadata, stored as `application/octet-stream` named `.bin`, so
neither Drime's gallery nor the app takes them for photos. `<version>` changes only when the photo itself was changed;
servers find pictures by the hash in `agent-pictures-v1-…`, not by name. Only backed-up items have one. When an item is hidden or deleted, its picture goes with the next export.

## 5 Changes

### 5.1 The queue

The server writes **one file per change** into `agent-changes/`, never edits or removes one, and uploads one at a time per connection.
Name `<id>.json`, `id` = `chg_` + 16–64 of `A–Z a–z 0–9 _ -`, unguessable and unique.

```jsonc
{ "format": "homeroll-agent-change", "version": 1, "id": "chg_…",
  "created": "2026-12-22T10:00:00Z", "base": 1782057600,          // generation of the index the agent saw
  "client": "Claude", "note": "why, one sentence, up to 300 characters",
  "ops": [ OP, … ] }                                              // 1–50
```

### 5.2 Operations

| `op` | Fields | Tool |
|---|---|---|
| `set_favorite` | `value` bool, `items` | set_favorite |
| `set_captions` | `captions: [{id, was, text}]`, `text` ≤ 2000 | set_caption |
| `create_album` | `album` = `new-` + own ID, `name`, `items` (may be empty) | create_album |
| `rename_album` | `album`, `was`, `name` | rename_album |
| `add_to_album`, `remove_from_album` | `album`, `items` | same |
| `name_person` | `person`, `was`, `name` (empty removes it) | name_person |
| `delete_items` | `items` | propose_delete |
| `free_up` | `items` | propose_free_up |
| `delete_album` | `album`, `was` | propose_delete_album |
| `cancel` | `change` | cancel_change |

`items`: 1–2000 bare item IDs. Names: 1–200 characters, one line. `was` is the value the agent saw (with queued changes laid over); empty if there was none.
An album made by `create_album` can be used under its `new-…` ID in later changes, also before the app made it.

### 5.3 How the app applies them

When it opens, every few minutes while open, and in background refreshes:

1. Lists `agent-changes/`, reads new files in the order of their entry IDs.
2. A file that is too large, not JSON, of another version, without a valid ID, or empty is **rejected** as a whole. An unknown or invalid operation is rejected alone; the others count.
   Unknown fields are ignored. If changes are not allowed, the whole file is rejected.
3. A change whose ID was seen before is not applied again. After an interruption it goes on with the operation that was not finished.
4. `cancel` counts for a change that has not started, wherever both are in the queue, and for a proposal that still waits.
5. Three-way comparison per value. *Now* = value on the iPhone:
   now = wanted → `already`; now = `was` → applied; else → `skipped`, the iPhone wins. For favourites and album membership *was* is the opposite of what is
   wanted, so nothing can be in conflict. Items, albums or people that are gone or hidden → `skipped`.
   (Not noticed: a value the owner changed and changed back.)
6. `delete_items`, `free_up`, `delete_album` become proposals: `waiting_for_review` until the owner decides.
7. Writes the results, then a new index, then removes the files it is finished with.

### 5.4 Results

```jsonc
{ "format": "homeroll-agent-results", "version": 1, "updated": "…",
  "album_ids": { "new-…": "album-…" },
  "changes": [ { "id": "chg_…", "status": "applied", "generation": 1782060000, "at": "…", "note": "…",
                 "ops": [ { "op": "set_favorite", "status": "applied", "applied": 3, "already": 1, "skipped": 0, "rejected": 0, "reasons": ["…"] } ] } ] }
```

The last 200 changes. `status`: `applied`, `partial`, `skipped`, `rejected`, `waiting_for_review`, `declined`, `cancelled`, `undone`, `failed`.
`generation`: an index with this generation or a later one contains the change.

### 5.5 What a server shows meanwhile

A server lays queued changes over the catalog, in entry-ID order, so an agent sees its own work. A file in `agent-changes/` counts when the results do not
list it (and no later file cancels it), or list it as `applied`/`partial` with a `generation` above the index's. Items get `has_queued_changes`, proposals `proposed`.

## 6 Drime access for B and C

A Drime personal access token opens the whole account (or, "Restricted", all files) and cannot be limited to a folder. Drime's API documentation
has no way to create or revoke one: that is only possible by hand in Drime → Settings → Developers. **The app's own token therefore never leaves the iPhone.**

| | `oauth` – C always, B if configured | `token` – B only |
|---|---|---|
| What | Drime OAuth application of the kind **"A folder of its own"** | personal access token made for this purpose: "Restricted", Files: Write, everything else No Access |
| Reaches | only `Applications/<name>/` in the user's Drime | **all files** in the user's Drime |
| Agent folder | that folder | `HomeRoll Drime/AI Assistants/` (made by the app) |
| Lifetime | access 1 hour, refresh 90 days, rotating | until deleted |
| Disconnect | Worker calls `POST /oauth/revoke` with the refresh token | the user deletes it in Drime; the app opens that page and says so |

Both agent folders lie outside "Camera uploads" (backup, storage totals and the hidden list never see them) and beside `HomeRoll Drime/Shared/`.

OAuth facts the Worker needs (docs.drime.cloud/oauth, read 21 Dec 2026): authorization `https://app.drime.cloud/oauth/authorize`, token and revoke `…/oauth/token`, `…/oauth/revoke`;
PKCE S256; codes live 60 seconds and work once; a refresh token used twice revokes everything, so refresh behind a lock (Durable Object) and store the new one before use;
scopes `files.read files.write`; `GET /api/v1/drive/app-folder` gives the folder; 25 users until Drime has reviewed the application, which needs a website and a privacy policy.
The name must not contain "Drime".

**Storage in the Worker.** The access key is `hrk_<id>_<secret>` (id 16, secret 43 characters base64url, both random).
Stored under `id`: SHA-256 of the secret (to check it), and the Drime credential encrypted with AES-256-GCM under a key derived by HKDF-SHA-256 from the
**secret** (`info = "homeroll drime credential v1"`, random salt and nonce). The secret itself is never stored. So the store alone, or a leaked backup of it, is useless.
It does not protect against the operator of a running Worker, who can see the secret and the photos' data while a request passes. Say so (section 9).
Access tokens may be kept the same way until they expire. Catalog data is held in memory only. Request bodies, answers, keys and URLs are not logged.

**Object downloads** (`file-entries/download/{hash}`) redirect to another host: the Drime token must not be sent there.

## 7 HTTP API of the Worker

JSON, HTTPS only. Errors: `{ "error": { "code": "invalid_code", "message": "One English sentence." } }` with 400, 401, 403, 404, 409, 429 or 5xx.
Two keys: the **access key** for MCP clients and the **manage key** only the app has, so a leaked MCP key cannot disconnect or rebind anything.
"both keys" = `Authorization: Bearer <access key>` and `Homeroll-Manage-Key: <manage key>`.

| Call | Auth | |
|---|---|---|
| `GET /api/info` | – | `{service: "homeroll-agents", api: 1, mode: "self"\|"hosted", credentials: ["oauth"\|"token"], oauth?: {client_id, redirect_uri, scope}}` |
| `POST /api/redeem` `{code}` | – | B: `code` is the setup secret chosen at deployment. C: the redeem code. → `{access_key, manage_key, mcp_url}`. Redeeming again ends the earlier connection (credential revoked and wiped) and gives new keys, so it also helps after a reinstall. 5 attempts per address and 10 minutes. |
| `POST /api/connect` | both keys | `{credential: {kind: "oauth", code, code_verifier, redirect_uri}}` or `{credential: {kind: "token", token}, folder_id}` → `{connected: true, folder_id}`. Checks that Drime accepts it. |
| `GET /api/status` | access key | `{connected, folder_id?, catalog_written?, last_used?, notice?}`; `notice`: text the app shows, e.g. that the service will end |
| `POST /api/rotate` | both keys | new access key, same credential → `{access_key, mcp_url}`; the old key stops at once |
| `DELETE /api/connection` | both keys | revokes the OAuth tokens, wipes everything about the connection → `{deleted: true, revoked: true\|false}`. The code can be redeemed again. |
| `POST /mcp` | access key | section 2 |
| `POST /mcp/<access key>` | in the path | the same, for clients that only take an address. On claude.ai and in Claude for iPhone a normal user cannot add a header to a custom connector (only organisation admins can), so this is the way for them. |

The app shows both, address with key and address + key, labelled "Treat this address like a password", with "New Key" (`rotate`) next to them. The Worker never logs the path of `/mcp/…`
and answers with `Referrer-Policy: no-referrer` and `Cache-Control: no-store`.

Connecting with OAuth, seen from the app: `redeem` → make `state` and a PKCE verifier → open Drime's page in the system sign-in sheet → Drime sends the browser to
`https://<worker>/oauth/callback?code&state` → the Worker stores nothing and redirects to `homeroll://agent-connect?code=…&state=…` → the app checks `state` and
calls `connect` with the verifier within 60 seconds. The verifier never leaves the app before that, so a stolen code is worthless.

The app talks to the Worker only over HTTPS, follows no redirect to another host, and before it sends a credential or opens Drime's page it shows the host name and asks.

## 8 Codes for the hosted service

Donation → payment provider → signed webhook → code. The site and the provider are not decided; what the Worker must guarantee:

- `POST /api/webhook/<provider>`: signature checked, each provider event counts once, amount and currency checked.
- A code is `HRD-XXXX-XXXX-XXXX-XXXX` (Crockford base32, 80 random bits), stored only as a hash. Case, spaces and dashes do not matter; O=0, I=L=1.
- One code = one connection at a time. It does not expire by itself. It is good **as long as the service is operated**; no text may promise "lifetime" or a period.
- A refund or chargeback ends the code and its connection.
- The operator can stop new redemptions (`403 closed`) and announce the end in `notice`.

## 9 Privacy: what may be said

True, and to be said:

- A: nothing leaves the local network. The connection is not encrypted (plain HTTP with a key), so use it in a Wi-Fi you trust. The AI client passes what it reads to its provider.
- B: the data goes through your own Worker at Cloudflare. With a personal access token, that Worker can technically reach all files in your Drime.
- C: requests and answers pass through a server run by the maker of the app. The access to Drime is stored encrypted with a key only you have, and is limited to the folder the app fills,
  but while a request is answered the server handles its content, and whoever runs it could technically see it.
- B and C: list, texts and small pictures lie in your Drime as ordinary files; Drime can read them like your other files there.

Not to be said: "end-to-end encrypted", "we cannot see your data", "anonymous", "lifetime".

## 10 Open questions

1. Personal access tokens: is there an API to create or revoke one? Not documented; assumed no.
2. Does `file-entries/{id}/model` or a folder listing work for the app's own token inside `Applications/<name>/` like in any other folder? Expected, not tried.
3. Can a token still download a file that is in Drime's trash? If yes, replaced catalogs stay readable for its holder until the trash is emptied. For now the app moves replaced files to the
   trash and says so; whether it may delete its own `agent-…` files for good is the owner's decision (being asked).
4. Rate limits of the data API are "much higher" but not given; both sides wait and retry on 429.
5. (Settled) Cloudflare's free plan allows a Worker 10 ms of CPU per request, too little to unpack shards. Reading, unpacking and searching happen in a SQLite-backed Durable Object per
   connection (free plan, 30 s of CPU by default), which also holds the refresh lock; the Worker itself only checks keys and routes. It keeps catalog data in memory only.
6. Payment provider, website address, hosted address, Drime OAuth application: to be supplied by the owner.
